# hot-context — 8051 / PolyStrata 引擎「运行时热改上下文」

为 PolyStrata（Qwen4 后端）引擎加的 **进程内上下文 resize**：不用重启引擎（原来改 `config/context.txt` 要重启 8051，加载 27 s）。

> 这是从 `C:\Qwen4-8G-Turbo` 那条线拆出来的一份独立改动素材，可以放进新仓库。
> 引擎补丁的基线是「PolyStrata 5d1dc8a0 + Qwen4-8G-Turbo 那条线的基线补丁 `native/qwen4-sm89.patch`」。
> **注意：`qwen4-sm89.patch` 是历史文件名，与显卡无关**（源码 diff，不挑架构）。本机是 50 系 **sm_120** Blackwell：
> `build-info.target_arch = sm_120`，构建目录 `build-sm120`，产物 exe 是 `qwen4-sm120.exe`。

## 上游

- [appergb/Qwen4-8G-Turbo](https://github.com/appergb/Qwen4-8G-Turbo) — 本仓库基于它
- [simplexai-labs/PolyStrata](https://github.com/simplexai-labs/PolyStrata) — 最顶上游（MIT，见 `PolyStrata-LICENSE`）

## 我们在这条线上的优化

- **运行时热改上下文**（本仓库主体）：`Engine::resize_context` / `CTX` / `POST /v1/context`；256K↔512K 约 0.6–0.7 s，失败自动回滚
- **引擎内动态内存回收**：proactive 高水位 working-set trim + 改后台线程（不再卡 decode）
- **自适应 cold-expert mirror**：上限按 context 与内存自动推导
- 修了 `kv_format` 被静默忽略的 bug；上下文 256K → 512K
- 另有多项 A/B 调优（tail_skip、HC_FP8、mirror 4→8 GiB、expert-swaps、INSTANT_SAM15 移植、CPU 线程 / PLE 等）及若干否决项

完整台账见 [`TUNING.md`](TUNING.md)（§30–§38 是这一轮的自研优化）。
`engine/hot-context.patch` 是相对基线（PolyStrata 5d1dc8a0 + `qwen4-sm89.patch`）的增量（热改上下文 + 同线的 INSTANT_SAM15 移植 / working-set trim）；编译用 `engine/build-engine.ps1`（Windows，30/40/50 系都行）。

## 包内容

| 路径 | 说明 |
|---|---|
| `TUNING.md` | 这条线的优化台账（2026-12-23 起，§30–§38 是这一轮的自研优化） |
| `engine/qwen4-sm89.patch` | **基线补丁**（上游 5d1dc8a0 → 打过补丁的树），从 Qwen4-8G-Turbo 的 `native/qwen4-sm89.patch` 带过来；先打它，再打 `local-sm120-msvc-fix.patch`、`hot-context.patch` |
| `LICENSE` | MIT（Hexue3，覆盖本仓的补丁/胶水/文档）；`PolyStrata-LICENSE` 是上游 PolyStrata 的 MIT |
| `engine/local-sm120-msvc-fix.patch` | MSVC 编译修正（1 行：`__restrict` 声明对齐；只影响编译，不改行为） |
| `engine/hot-context.patch` | 引擎改动（5 个文件）的 unified diff：热改上下文 + INSTANT_SAM15 移植 + working-set trim；相对「PolyStrata 5d1dc8a0 + `qwen4-sm89.patch`」的树（LF 行尾） |
| `engine/build-engine.ps1` | Windows 编译脚本：架构自动探测 / `-Arch 86`\|`89`\|`120`；clone PolyStrata → 打 3 个补丁 → cmake/ninja → `lowbit\poly\qwen4-sm<arch>.exe` |
| `engine/*.cpp *.hpp` | 改后的完整文件（`qwen4.cpp qwen4.hpp engine.cpp engine.hpp main.cpp`），与补丁同一状态 |
| `python/ctx-resize.patch` | Python 侧改动（`serve.py`、`qwen_local/dispatch.py`、`qwen_local/session.py`） |
| `python/...` | 改后的完整文件 |
| `tools/set_context.ps1` | 双击菜单脚本（PowerShell，调 `POST /v1/context`） |
| `tools/改上下文.bat` | 双击启动器（`%~dp0set_context.ps1`，相对路径） |

## 用

```powershell
# 改上下文（只允许本机）：
Invoke-RestMethod http://127.0.0.1:8051/v1/context -Method Post -ContentType 'application/json' -Body '{"tokens":262144}'
# -> {was:524288, context:262144, changed:true, seconds:0.7}
```

- 引擎 stdin 命令（serve.py 内部用）：`CTX <tokens>` → 回 `CTX <was> <now> <ms>` / `CTXERR <why>`。
- 只在**空闲**时（无请求）生效：HTTP 侧 `409 A request is in progress`（`dispatch.maintenance()` 闸门），引擎侧 `writing()` 时拒绝。
- 服务器是 8051 的 `serve.py`：新增路由 `POST /v1/context`（`/context` 同），限定 127.0.0.1。
- 要么用桌面 `改上下文.bat` 菜单（262144 / 524288 / 1048576 / 手动。

## 引擎里改了什么

- `engine.hpp/cpp`：`virtual void resize_context(int)`（默认抛 `runtime_error`）、`int context_tokens()`、
  `void dfree(void*)`（dmalloc 的反操作：从 `dev_allocs_` 摘掉 + `cudaFree`）。
- `qwen4.hpp/cpp`：`Qwen4::resize_context(int)`（校验 + 失败回滚） + `resize_context_body(int)`：
  1. 空闲时 `drop_all_recordings()`（同步 + 销毁 CUDA 图记录）
  2. 释放并按新 context 重建**按 `max_context` 定的**缓冲：
     - 每个 attention 层 pinned host KV 四张表（q8_0：`h_k_codes/h_k_scales/h_v_codes/h_v_scales`；512K 5.3 GiB ↔ 256K 2.7 GiB）
     - QSA index pool（`seq_alloc`，`bufs_` **原位替换**，保持 `again_` 协议顺序）
     - `score_`（`chunk_ = clamp(kScoreFloats/(n_head*max_context),1,rows_)` 与 `score_floats_` 重算）
     - QSA gather 的 stamp/list + 借来的 VRAM（删掉，下次长读取懒重建）
     - host-KV 块缓存的 mark 表 + `hk_ids_`/`hk_at_off_` + `fdec_`/`fattn_` 重判 → `assign_scratch()`
  3. `opt_.max_context = tokens`
  4. `reset(); kv_rows_=kv_reach_=0; seqs 位置清零; cover(1)`
- **坑（一定要照做）**：`assign_scratch()` 必须按 `use_scratch()` 的协议调用：
  `scratch_at_ = 0; shared_scratch(); assign_scratch();`
  只调 `assign_scratch()` 时 `fbuf()` 从上次的 `scratch_at_` 继续往后分 → 指针越过 arena →
  之后第一次生成报 `router: an illegal memory access`（已用临时开关二分定位，开关已删）。
- **失败回滚**：`try { resize_context_body(tokens); } catch (...) { try { resize_context_body(was); } catch (...) {} throw; }`
  实测 CTX 1048576 在 32 GB 主机上 pinned host KV 申请失败（`out of memory`）→ 报错、引擎仍回到 524288 正常服务。
- `main.cpp`：stdin 命令 `CTX <tokens>`：`writing()` 拒；否则像 cvec 切换那样
  `ss.kept.drop_all()` + 每个序列 `bind/reset` → `engine.resize_context` → 打印 `CTX <was> <now> <ms>`。

## Python 里改了什么

- `dispatch.NativeBatch`：`set_context(tokens)` 写 `CTX <n>` 并等回执（`_route` 认 `CTX` / `CTXERR` 两个 opcode），成功后 `active_budget = context + 98304`。
- `session.LocalSession.set_context(context)`：校验、调 batch、更新 `capacity`（`/health` 的 context、`/v1/models` 的 context_window 都吃它）。
- `serve.py`：`POST /v1/context {"tokens": N}` → `maintenance()` 闸门 → `worker.set_context` → `{"was","context","changed","seconds"}`；401/409/400 走现有 `failure()`。

## 限制（本机实测）

- 仅 Qwen4 + `--kv q8_0` + `--kv-resident`（VRAM 环）+ 单序列（`--batch 0`）；`--basinkv`、`--kv-block-stage-above`、`--batch>0` 会明确 `CTXERR` 不支持。
- **1M 在 32 GB 主机装不下**：pinned host KV 需要 10.3 GiB（现在是 5.3），`CTX 1048576` 被拒并回滚（引擎保持原上下文）。
  自适应 mirror（`lowbit_engine.py::env()`：256K→8 / 512K→5 / 1M→2 GiB）只在启动时算，热改不改 mirror。
- CTX 是**运行时**的：`config/context.txt` 仍是启动默认值；重启回到文件值（想持久就改文件）。
- harness 的 contextWindow（DSH 是 `cordis.patch.yml`）要自己设成同一个数。

## 实测（2026-12-24，50 系 sm_120 8GB，32 GB 内存，ctx 默认 524288）

- `524288 → 262144`: 200, **0.7 s**；`/health` ctx 262144；chat 200
- `262144 → 524288`: 200, **0.6 s**；chat 200
- `CTX 1048576`: 400 `pinned RAM attention v_codes (536870912 bytes): out of memory`；health 仍 524288；chat 仍 200（回滚生效）
- lint 0、122 tests OK（Qwen4-8G-Turbo 那条线）；`quality89.py --limit 8` 8/8
- 装了这版的 exe sha256: `05b272b4b714f19dad0d9917d2bad9d5209e466bba3b88b5f2614785562aaf46`

## 编译（Windows · 任意架构：30 / 40 / 50 系）

上游只给了 Linux + 40 系（sm_89）的自动编译（`deploy/linux/build-engine.sh`）。这仓带一个 Windows 版：

```powershell
powershell -ExecutionPolicy Bypass -File engine\build-engine.ps1              # 自动探测本机架构（nvidia-smi compute_cap）
powershell -ExecutionPolicy Bypass -File engine\build-engine.ps1 -Arch 86    # 30 系 -> qwen4-sm86.exe
powershell -ExecutionPolicy Bypass -File engine\build-engine.ps1 -Arch 89    # 40 系 -> qwen4-sm89.exe
powershell -ExecutionPolicy Bypass -File engine\build-engine.ps1 -Arch 120   # 50 系 -> qwen4-sm120.exe
```

脚本做的事：`git clone` PolyStrata @ `5d1dc8a0` 到 `<仓库>\PolyStrata`（已有就跳过）→ 依次打 3 个补丁
（`qwen4-sm89.patch` → `local-sm120-msvc-fix.patch` → `hot-context.patch`）→
`cmake -G Ninja -DCMAKE_CUDA_ARCHITECTURES=<arch>-real` → 编译 `strata-poly` → 拷成 `lowbit\poly\qwen4-sm<arch>.exe` 并打印 sha256。

需要：VS 2022 Build Tools（MSVC 14.3x+ 的 C++ 生成工具）、CUDA Toolkit 12.8（nvcc）、CMake ≥ 3.24、Ninja、git。
可选参数：`-Source`（PolyStrata 源码目录）、`-BuildDir`、`-Jobs`、`-CudaPath`、`-ConfigureOnly`（只配置不编译）。

> sm_120 用 CUDA 12.8 编时 CMake 会警告「12.8 在 50 系长 prompt 上崩过，建议 13.0+」—— 本机在跑的 sm_120 exe 就是 12.8.93 编的，实测可用。

## 打补丁（手动）

```bash
git clone https://github.com/simplexai-labs/PolyStrata
cd PolyStrata && git checkout 5d1dc8a09b4fb8dacd18886c2c6e1a72d9dd0c30
git config core.autocrlf false            # 补丁是 LF 的，Windows 上要先关掉行尾转换
git apply ../hot-context/engine/qwen4-sm89.patch
git apply ../hot-context/engine/local-sm120-msvc-fix.patch
git apply ../hot-context/engine/hot-context.patch
# Python 侧（Qwen4-8G-Turbo 那条线，serve.py 所在目录）：
git apply ../hot-context/python/ctx-resize.patch
```

打完再跑 `engine\build-engine.ps1 -Source <PolyStrata 目录>`（脚本会看到补丁已打，直接编）。
