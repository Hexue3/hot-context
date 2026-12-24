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

- **运行时热改上下文**（本仓库主体）：`Engine::resize_context` / `Qwen4::resize_context` —— Qwen4 进程内 resize（pinned host KV 四表、QSA idx_pool、score、hk mark、QSA gather 原地重建；空闲时执行；失败自动回滚）；`CTX <tokens>` 与 `POST /v1/context`；256K↔512K 约 0.6–0.7 s
- **引擎内动态内存回收**：proactive 高水位 working-set trim（`maybe_shrink_host_ram`，`STRATA_POLY_SELF_TRIM_HEADROOM_MIB` 默认 1536、`STRATA_POLY_SELF_TRIM_INTERVAL_MS` 3000），替代原来到软下限才动的锯齿；trim 改 detached 后台线程（`Session::TrimJob`），不再阻塞 decode（实测同步版 1.1 s 顿卡）
- **自适应 cold-expert mirror**：上限由 context 与内存自动推导 —— `mirror = clamp(round(total×0.5 − host_kv_gib − max(3.0, total×0.18)), 2, 16)`（32G：256K→8 / 512K→5 / 1M→2 GiB；16G/64G 同理；显式 env 仍优先），config 里写死的值删掉
- **修 `kv_format` 被静默忽略的 bug**：`lowbit_engine.py` 的 `kv = "q8_0" if slots > 1 else kv_format(...)`（之前 slots>1 时永远走 q8_0）
- **上下文 256K → 512K**：`config/context.txt` = 524288，DSH `contextWindow` 524288（tests / lint 同步）
- **A/B 后落地的调优**：`tail_skip=3`、`STRATA_POLY_HC_FP8=1`、cold-expert mirror 4→8 GiB（冷 prefill −11%）、`expert-swaps=32` 精调、上游 INSTANT_SAM15 移植到 sm_120、CPU threads 12→8 / PLE 32→8 等
- **测过否决的**（避免重复踩）：nvfp4 KV（草稿接受率 81→65%）、`READ_MIB` 1024、`stage_next=1` / `stage_ahead=1024`、`window 12`（引擎上限 8）、单独 mirror 4→8 试 prefill

`engine/ctx-resize.patch` 是相对基线（PolyStrata 5d1dc8a0 + `qwen4-sm89.patch`）的增量；基线补丁在 `engine/qwen4-sm89.patch`（先打它、再打 `ctx-resize.patch`）。

## 包内容

| 路径 | 说明 |
|---|---|
| `engine/qwen4-sm89.patch` | **基线补丁**（上游 5d1dc8a0 → 打过补丁的树），从 Qwen4-8G-Turbo 的 `native/qwen4-sm89.patch` 带过来；先打它，再打 `ctx-resize.patch` |
| `LICENSE` | MIT（Hexue3，覆盖本仓的补丁/胶水/文档）；`PolyStrata-LICENSE` 是上游 PolyStrata 的 MIT |
| `engine/ctx-resize.patch` | 引擎改动（5 个文件，+/- 共 214 行）的 unified diff，相对打过基线补丁 `qwen4-sm89.patch` 的树（源码 diff，与架构无关） |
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

## 打补丁

```bash
# 1) 上游 PolyStrata 5d1dc8a0 上先打基线补丁（engine/ 目录里就有）：
git apply  engine/qwen4-sm89.patch
# 2) 再打热改上下文的引擎补丁（engine/src/poly 所在目录）：
git apply  engine/ctx-resize.patch     # 或：patch -p1 < engine/ctx-resize.patch
# 3) Python 侧（Qwen4-8G-Turbo 那条线，serve.py 所在目录）：
git apply  python/ctx-resize.patch
```

然后按那条线的构建脚本重编 `strata-poly`（本机是 `build-bellstride2.bat`：vcvars64 + `cmake --build build-sm120 --target strata-poly`）。
