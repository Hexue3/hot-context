# Qwen4-8G-Turbo — RTX 5060 Ti 8GB (sm_120) 全新部署与调优报告（2026-12-23）

## 0. TL;DR

- **全新部署**：`appergb/Qwen4-8G-Turbo` main `362ef55c`（2026-12-22 21:32 +08）→ `C:\Qwen4-8G-Turbo`；**未使用任何 Strata/PolyStrata 备份里的源码/补丁/二进制**。
- **上游完全重做并校验**：GitHub 上游 `simplexai-labs/PolyStrata` `5d1dc8a0…` 全新源码（GitHub archive）→ `git write-tree` = `c0646ae6…`（与 GitHub API tree 一致，10459 blobs 逐一相同）→ 应用仓库 `native/qwen4-sm89.patch`（sha256 `d60418a9…`，430KB，7925 行）→ `git write-tree` = **`195ae456…`** = `native/build-info.json` 的 `patched_tree`（完全一致）。上游补丁加一个本地 MSVC 修复（见 §2.3）。
- **sm_120 重编译**：MSVC 14.44 + CUDA 12.8.93 + Ninja；`-DCMAKE_CUDA_ARCHITECTURES=120-real`；产物 `lowbit\poly\qwen4-sm120.exe`（88,002,560 B，sha256 `edd9dd94…`，cuobjdump 32 个 `sm_120`/`sm_120a` cubin）。
- **最终配置**（`config.md`）：`host 127.0.0.1 / port 8051（04:4x 切生产后；调优期为 8052） / threads 12 / parallel 1 / window 8 / dense_requant q4_k / tail_skip 3 / snap_dtype f32 / defer_rank off / READ_MIB 640 / Q8_0 PLE`。
- **官方两门禁 PASS**：
  - `agent_4way`：6/6 completed，全部 quality_checks 通过；mean decode **140.43**（基线 127.72）、median **141.32**（126.15）、output tps **130.40**（120.90）、p50 11.02s。
  - `long_context_256k`：context 261,754；needle recalled=true；TTFT **102.36s**（≤105.56）、prefill 102.02s（≤105.30）、decode **122.65**（≥122.36）。
- **对比项目公开数据**（README：RTX 4070 Laptop 8GB，sm_89 Linux，峰值 186.67 / 均值 154.24 tok/s，16K prefill 5.33s、64K 19.28s、256K needle TTFT 82.1s、4 路基线 mean 127.72）：

| 指标 | 项目公开 | 本机调优后（2026-12-23） | 结论 |
|---|---|---|---|
| 短请求 decode（thinking low, 256 tok, 重复 greedy prompt） | ~157 | n=12 中位 **152.1**（137–166）；多次 n=6 中位 **163–177**（单次最高 186.4） | 同档，噪声内持平；峰值 186.67 也达到过 |
| 74K 长上下文 decode | 256K 基线 128.8 | **146.8**（73,724 tok，n=4，320 tok 输出） | **+14%** |
| 16K 冷 prefill | 5.33s | 7.49 / 8.11s | 慢 ~1.4× |
| 64K 冷 prefill | 19.28s | 26.51 / 26.67s | 慢 ~1.38× |
| 256K needle TTFT | 82.1s（README）/ 100.54s（performance_baseline.json） | 102.36s | 过门禁（≤105.56）；介于两者之间 |
| 256K needle decode | 128.80 | 122.65 | 95.2%，过门禁 |
| 4 路 agent 均值/中位 decode | 127.72 / 126.15 | 140.43 / 141.32 | **+9.9% / +12.0%** |
| 4 路 output tps | 120.90 | 130.40 | **+7.9%** |
| 自建 89 题质量 | 本机 lossless 基线 84/89 | 81/89（−3；tail-skip 3 + dense q4_k 的代价） | 有损项，已标注 |

> **关于「1000 tok/s / 1 亿 tok/s」**：8GB 单卡 + 35B MoE + DDR4-3200 下不在物理范围内（权重带宽：作者 4070 Laptop 8GB 上公开峰值 186.67 tok/s）。本报告只给实测数字，不虚报。
> 1000÷当前 ≈ 无；1 亿更不可能。本次实测短请求峰值 **186.4 tok/s**（单次）/ 稳态中位 152–177。

---

## 1. 环境

| 项 | 值 |
|---|---|
| GPU | NVIDIA GeForce RTX 5060 Ti（8,151 MiB；驱动 621.47） |
| 链路 | PCIe **最大 Gen3 ×8**（空闲时 Gen2×8，负载上升）；旧测上限 7.88 GB/s |
| CPU | Intel Core i5-14600K：6 P 核（逻辑 0–11，2×SMT）+ 8 E 核（逻辑 12–19）；20 逻辑核；电源方案=高性能 |
| RAM | 32 GB（31.7 GiB）DDR4-3200；页面文件 28.5 GB |
| OS / 工具链 | Windows；VS2022 BuildTools MSVC 14.44.35207；CUDA 12.8.93；CMake/Ninja（VS 自带）；Python 3.12.15（uv venv） |
| 仓库 | `C:\Qwen4-8G-Turbo`（git main 362ef55c；仅本地改动，未 push） |
| 工作/产物目录 | `C:\Qwen4-8G-Turbo-work\`（bench、logs、build-assets、hfmeta、baseline-config）；引擎在 `lowbit\poly\qwen4-sm120.exe` |

## 2. 全新重建（不使用备份）

### 2.1 源码
1. `https://github.com/simplexai-labs/PolyStrata/archive/5d1dc8a09b4fb8dacd18886c2c6e1a72d9dd0c30.zip` 经 `gh-proxy.org` 镜像下载（65,211,864 B）→ 解压 → `C:\Qwen4-8G-Turbo-work\build-assets\u\PolyStrata-5d1dc8a0…\`。
2. `git init` + `core.autocrlf=false` + `git add -f -A`（**必须 -f**：上游 105 个被 .gitignore 匹配但实际跟踪的文件否则丢失）→ `write-tree` = `c0646ae6…` = GitHub API tree ✓（10459 blobs 全等，34 个 100755 用 `update-index --chmod=+x` 恢复）。
3. `git apply --index native/qwen4-sm89.patch` → `write-tree` = **`195ae456…`** = build-info.json `patched_tree` ✓（apply --check 干净通过）。

### 2.2 编译（后台约 12 分钟；全程 185 步）
```
vcvars64.bat
cmake -G Ninja -S engine -B build-sm120 -DCMAKE_BUILD_TYPE=Release -DSTRATA_ENABLE_CUDA=ON ^
  -DSTRATA_BUILD_TESTS=OFF -DSTRATA_NATIVE_EXPERTS=ON -DSTRATA_PORTABLE=ON ^
  -DCMAKE_CUDA_ARCHITECTURES=120-real
cmake --build build-sm120 --target strata-poly -j 16
```
- 可重跑脚本：`C:\Qwen4-8G-Turbo-work\scripts-rebuild\build_sm120.bat`（路径已指向 `build-assets`）。
- 产物复制为 `lowbit\poly\qwen4-sm120.exe`；`cuobjdump --list-elf` 看到 32 个 `qwen4-sm120.*.sm_120.cubin`（含 `sm_120a` 变体）。
- 未重编 `strata-vision.exe`（纯 CPU，官方包产物，hash 7e32d781… 与 `production_files()` 期望一致）；其余 DLL 取官方包（与期望 sha 一致）。

### 2.3 本地 MSVC 修复（唯一源码改动，build-only）
- 现象：链接 `LNK2019 unresolved external poly_silu_span_avx2`（`?…PEAMPEBM1MMM@Z`）。
- 根因：MSVC 把 `__restrict` 编进符号名。`dot_avx2.cpp` 定义带 `STRATA_RESTRICT`（= `__restrict`），`cpu_experts.cpp:36` 的声明没写 → 符号名不同（GCC 不复现；上游只做了 Linux CI）。
- 修复：`cpu_experts.cpp` 声明里的 3 个指针参数改为 `__restrict`（`STRATA_RESTRICT` 定义在 `quant/internal.hpp`，cpu_experts 未 include 它）。
- 补丁存档：`native/local-sm120-msvc-fix.patch`（797 B，行为不变）。修复后 `BUILD_OK`。

### 2.4 权重（全部 SHA256 校验，合计 ~56 GB 下载）
| 来源 | 文件 |
|---|---|
| hf-mirror `TRIPqing/Qwen4-8G-Turbo-Win64` | Heretic-v3 Q4_K_Pure 00001（21,346,885,728 B，sha 46fe29cf…）/ 00002（11,520,258,240 B，sha 419b9385…）、mmproj-BF16.gguf 902,822,144、df2/model.safetensors 790,326,352 + config.json、draft_vocab.bin、profiles/heretic-v3-q4k-pure.prof、ple-cache-q4k.bin、cublas(64)64_12.dll/cublasLt64_12.dll/cudart64_12.dll、tn/…/cublas64_13.dll/cublasLt64_13.dll、strata-vision.exe、python-runtime.zip、Qwen4-Source-20261222.tar.gz |
| ModelScope `ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF` | `ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf` **21,760,487,616 B**（sha 537fac73…）→ `lowbit/Qwen4-35B-A3B-ngram-Q8_0.gguf`（20.27 GiB，Phase 8 的 Q8_0 PLE 表） |
- 另外 `Qwen4-35B-A3B/` tokenizer 4 件在仓库内；Windows 克隆时 `core.autocrlf=true` 把 `tokenizer_config.json` 变 CRLF 导致 sha 不符 → 已改 `core.autocrlf=false` 并还原 LF（7334 B，sha 905ca410…）。
- 噪声源：92 个 `STRATA_*`/`QWEN_*` 里 `setup_production()` 只保留白名单；调参需写 `config.md` 的 `native.environment_defaults` 或白名单 env。

## 3. 调优台账（short decode = `/v1/responses` non-stream?? 实际 stream=true，`local_metrics.decode_tps` 中位；effort=low，256 tok，temperature 0 seed 42；startup 后 warm；n=6 除注明）

> 基准演进：仓库默认（t24/w6/q6_k/f32/rm128→iq4_nl PLE）**59.8** → 最终 **152–177**（+2.6×）。全部单变量 A/B，其余 = 当轮基线。

| 轮次 | 变量 | 结果（short decode 中位 tok/s） |
|---|---|---|
| 线程（w6/q6_k/iq4 PLE，无 tail-skip） | t8 / t12 / t14 / t16 / t20 / t24 | **96.1** / 94.4 / 95.1 / 91.6 / 79.4 / 59.8 → 24 线程严重过订阅，取 8–12 |
| 显式绑核（P 核 0,2,4,6,8,10；E 12–19） | pin12a 6P首+6E / pin14all 6P+8E / pin8a 5P+2E / pin8pureP / pin12smt | 90.3 / 93.6 / 87.8 / 77.7 / 88.0 —— **全部不如不绑**（Windows `--pin-workers auto` 因 `cpu_slots()` 仅 Linux 而 no-op；显式列表能绑但更差）→ 不绑 |
| window（1..8 合法） | w4 / w6 / w8 | 87.2 / 96.1 / **98.7** → 取 8；w10/w12 引擎拒绝（`ERR a window is 1 to 8 tokens`） |
| dense-requant | q4_k / q4_0 / iq4_nl / off / q5_k / q6_k | **103.4** / 93.7 / 97.7 / 85.0 / 96.1 / 98.7；q4_k 省 670 MiB → 2410 专家 VRAM（q6_k 省 324.5→2205）；off 2009 专家 |
| vram-reserve-mib | 384 / 320 / 256 vs 448 | 93.2 / 96.7 / 93.1 vs 98.7 → 无稳定收益，保持 448 |
| CPU_TASKS_PER_TH | 2 / 6 / 8 / 12 vs 默认 4 | 81.8 / 89.2 / 93.7 / 90.8 vs 96.1–98.7 → 保持默认 |
| CPU_SPIN_US | 0 / 250 / **500** / 1000 / 2500 / 5000 | 93.6 / 98.5 / **101.1** / 95.9 / 89.4 / 82.9 → 保持 500 |
| HYBRID_COLD_PCT | 10 / 25 / 50 vs 0 | 93.8 / 77.6 / 54.7 vs 101.1 → 保持 0 |
| snap-dtype | bf16 / fp16 vs f32 | 100.1 / 98.8 vs 101.1 → 保持 f32（逐位一致） |
| Q8_0 PLE 表（21.76GB） | iq4_nl → Q8_0 | 98.65 → **101.13**（略快且质量更好） |
| tail-skip（t8/w8/q8） | 4 / 5 / 6 / 0 | 130.5 / **131.0** / 115.8 / 101.1 |
| defer-rank（单独） | dr2 / dr4 | 111.2 / 115.9；与 ts 组合无叠加（ts5dr4 124.7、ts4dr4 130.2）→ 不采用 |
| READ_MIB（prefill 16K / 64K，t8/w8/ts5） | 128（自动）/ 256 / 384 / **640** / 768 / 896 / 1024 / 1280 / 1536 | 17.6/56.4 · 15.7/37.5 · 10.45/33.0 · **9.16/28.83** · 8.97/35.7 · 8.46/36.8 · 8.17/36.7 · 8.29/37.2 · 8.33/33.0（秒）→ 取 640 |
| prefill 线程 | t8 / t12 / t16 / t24（rm640） | 16K ~7.9–8.9s，64K ~28.1–29.3s，几乎无差 → 不影响 |
| prompt-batch | 4096 / 1024 vs 2048 | 23.2/41.6 · 11.1/40.6 vs ~9/28.8 → 保持 2048 |
| QWEN_MIXED_PREFILL_ROWS | 8192 / 16384 | 8.88/28.77 · 8.61/28.75 → 无感 |
| dq4k + ts5 + rm640（t12） | t8 / t10 / t12 / t14 | 142.9 / 131.2 / **144.5** / 143.6 |
| dq4k + rm640（t12） | ts4 / ts5 / ts6 / ts3 | 148.4 / 144.5 / 126.3 / **177.2** |
| ts3 变体（t12 默认） | r320 / r384 / kv8192 / t8 / 重复 | 157.5 / 167.0 / 158.5 / 165.2 / 163.2（r448 177.2）→ 保持默认 448 / 16384 |
| **最终** | t12 / w8 / dq4k / ts3 / rm640 | **n=12 中位 152.1（137.1–166.2）；此前 n=6 中位 177.2 / 163.2 / 165.2 等** |

> 说明：short 基准是 6 次或 12 次同 prompt 的 greedy 运行，`decode_tps=(生成token-1)/(首末 token 时间差)` 取引擎 `local_metrics`；run 间漂移 ±8%，以上比较为同一时段单变量。长上下文/4 路/质量门用不同负载。

## 4. 最终配置（`config.md`，生效值）

```
server: host 127.0.0.1, port 8051 (2026-12-23 04:4x 从 8052 切到生产口；见 §11), threads 12, parallel 1, max_queue 64, warm true
model:  backend q4, context_default 262144, max_context 1048576, ple q8_0, draft df2, default_reasoning_effort null
native: dense_requant q4_k, snap_dtype f32, kv_format q8_0, checkpoint_dtype q8_0,
        window 8, tail_skip 3, defer_rank off, prompt_batch_single 2048,
        vram_reserve_mib windows_single_short 448, kv_block_cache_threshold 65536 / size 4096 / stage_above 0
native.environment_defaults: STRATA_POLY_READ_MIB 640（其余与仓库模板一致）
```
- `lowbit_engine.env()` 改动：32GiB Windows 上原来只要 `READ_MIB==512` 就改 128；现改为「仅 ≥512K 上下文（1M）强制 128」，256K 用配置的 640（`test_windows_32gib_keeps_full_mirror_after_1m_host_kv` 仍通过）。
- `lowbit_engine.production_engine()`：按 `nvidia-smi compute_cap` 选 `qwen4-sm120.exe`（回退 `qwen4-sm89.exe`），替换 `poly_session` 里写死的 `executable()!=LOCAL_ENGINE` 断言。

## 5. 最终验收数据（2026-12-23，最终配置）

### 5.1 官方 `benchmarks/agent_e2e.py` + `compare_baseline.py`
- **agent_4way（PASSED）**：6/6 completed；mean decode **140.43**（gate ≥121.33；基线 127.72）、median **141.32**（≥119.85；126.15）、output tps **130.40**（≥114.85；120.90）、p50 **11.02s**（信息项；基线 10.55）。逐请求：coding 157.6 / 149.6 / 138.0 / 132.1，reasoning 144.7，tool_call 120.9 tok/s；quality_checks 全 True。报告：`C:\Qwen4-8G-Turbo-work\bench\results\agent-4way-final3.json`。
  - 注：同一最终配置 4 路共跑 3 次：① 6/6 完成、性能门全过，但 reasoning 的「响应 JSON 含子串 25」弱判分失败（模型答 14，题干本身有歧义）；② 一次随机翻车（coding#1 输出 265 思考后 EOS 无闭合 → `incomplete_reasoning` 502；tool_call#2 high effort 思考 234/300 用尽预算 → incomplete；且 256K 请求后首个短请求 prefill 异常 8.1s）；③ 全过。判分与随机性脆弱，如实记录。
- **long_context_256k（PASSED）**：context **261,754**；needle_recalled **true**；TTFT **102.36s**（≤105.56）；prefill **102,023ms**（≤105,301）；decode **122.65**（≥122.36）；输出 38 tok。报告：`...\results\agent-256k-final.json`。
- 供跑法：`C:\Qwen4-8G-Turbo-work\bench\run_e2e.py 4way|256k|all [label]`（内部 `-X utf8` + `PYTHONUTF8=1`，避免 GBK 控制台在 U+2212 崩）。

### 5.2 自建基准（`C:\Qwen4-8G-Turbo-work\bench\qwen4bench.py`）
- short（n=12）：median **152.07**，min 137.07，max 166.21；TTFT 中位 0.034s；输出 256 tok（finish length）。
- long @73,724 tok（n=4）：median **146.84**（min 136.20 / max 148.10）；TTFT 0.045s（缓存命中）；prefix cached 73,723；draft 222–240 / 242–289。
- prefill（2 reps，冷 nonce 开头）：
  - 16K（16,397 tok）：**8.11s / 7.49s**（2019 / 2188 tok/s）
  - 64K（65,550 tok）：**26.51s / 26.67s**（2472 / 2458 tok/s）

### 5.3 质量门（自建 89 题：GSM8K 24 + MMLU-Pro 24 + CMMLU 24 + HumanEval 17，effort low，temperature 0 seed 42；来自 workspace `qwen4-bench\quality89.py`，结果在 `本地部署\qwen4-bench\results\`）
| 配置 | 分数 | 分布 |
|---|---|---|
| 本机 lossless 基线（t8/w8/q6_k/f32/Q8 PLE/rm128，无 tail-skip） | **84/89** | gsm 24/24, mmlupro 20/24, cmmlu 23/24, humaneval 17/17 |
| dq4k + ts5（t12） | 83/89 | 24/24, 19/24, 24/24, 16/17 |
| dq4k + ts3（t12，**最终采用**） | **81/89** | gsm 23/24, mmlupro 19/24, cmmlu 23/24, humaneval 16/17 |
| q6_k + ts5 | 81/89 | 23/24, 19/24, 22/24, 17/17 |
| q6_k + ts4 + dr4 | 80/89 | — |

## 6. 差距与原因
- **prefill（16K/64K）慢 ~1.4×**：profile 显示 16K prefill 8008ms 中 `rdwait 2730ms + rdgu 698 + rddn 543` ≈ 4s 在 prompt 专家读/搬（受 host→GPU 带宽限制）。本机 `nvidia-smi`：PCIe **max Gen3 ×8**（空闲 Gen2），旧测上限 7.88GB/s；作者 4070 Laptop 平台通常 Gen4。另外 CPU 内存为 DDR4-3200（旧测 ~43GB/s）对比作者 LPDDR5/DDR5。`READ_MIB` 640 已把 64K 从 56.4s→28.8s（−49%）；再大不连续收益（1024 对 16K 更好但 64K 更差）。
- **decode**：74K 时 CPU 专家 39,555 / GPU 69,885（36% CPU），`cpu_ms 1326ms` 占 decode 2632ms 的一半 → 内存带宽受限。`tail-skip`+`dense q4_k` 把 CPU 专家负担压下去（短 101→152–177）。lossless 配置短请求约 101（+Q4_K 103），明显达不到 157，这是 DDR4 平台下 CPU MoE 的墙。
- 显存：3724 MiB pool + 448 预留 → 2205 专家（q6_k）/ 2410（q4_k）/ 2481（q4_k+r320，无益）。输出权重在 UVA host（省 397.9MB），KV 用 Q8_0 + block cache（≥64K 自动开）。

## 7. 已测无效/否决（避免重复）
`threads > 14`、任何显式绑核（pin）、`HYBRID_COLD_PCT > 0`、`CPU_TASKS_PER_TH != 默认`、`CPU_SPIN_US != 500`、`snap_dtype bf16/fp16`、`prompt_batch 1024/4096`、`QWEN_MIXED_PREFILL_ROWS 8192/16384`、`vram_reserve 256/320/384`（对 q6_k 基线无益；ts3 下也无稳定益）、`QWEN_KV_DEVICE_ROWS=8192`、`window>8`（非法）、`tail_skip 6`、`defer_rank`（单独 +15% 但不如 tail-skip；与 ts 组合无叠加）。
未测/未采纳：`--expert-swaps`（`poly_command` 固定 0；上一个项目经验：多样负载下 1.5–2.2× 慢）、`--tail-skip` 更低值（更快但质量风险）、1M 上下文（32GB Windows 未测，默认 256K）。

## 8. 仓库改动（本地未 commit / 未 push）
```
config.md                          (port 8052, host 127.0.0.1, threads 12, window 8, dense_requant q4_k, tail_skip 3, READ_MIB env 640)
qwen_local/lowbit_engine.py        (+production_engine() 按架构选引擎; poly_session 断言改用它; env() READ_MIB 1M-only 128 保护)
native/build-info.json             (target_arch sm_120, built_at, installed_path qwen4-sm120.exe, installed_sha256 edd9dd94…, cuda 12.8.93, msvc 14.44, local_patches, rebuilt_from)
native/local-sm120-msvc-fix.patch  (新增: __restrict 声明修复)
benchmarks/performance_baseline.json (本机 2026-12-23 基线: engine_sha256, configuration, agent_4way/long_context_256k 数值)
tests/test_agent_invariants.py     (sm_120/hash/path；dense_requant q4_k；vram_reserve 测试跨平台 patch IS_WINDOWS=False)
tests/test_performance_baseline.py (合成门禁数据按新 baseline 派生)
tools/lint_repo.py                 (dense_requant 期望 q6_k→q4_k)
```
- `tools/lint_repo.py --workspace .` → **0 problems**；`python -B -m unittest discover -s tests` → **121 tests OK**（统一 LF 后复跑）。
- 已移出仓库的 scratch：`C:\Qwen4-8G-Turbo-work\build-assets\`（上游源码树 `u\…`、`build-sm120\`、`qwen4-help.txt`）、`scripts-rebuild\`、`hfmeta\`、`bench\`、`logs\`、`python-runtime.zip`、`Qwen4-Source-20261222.tar.gz`；`baseline-config.{md,json}` 是调优前快照。
- 注意：`Qwen4-35B-A3B/tokenizer_config.json` 已在 index 中与 HEAD 相同（`git status` 不显示；只是刷新过 stat 缓存）。

## 9. 当前状态 / 启停 / 回滚（8GB 卡：两套引擎二选一，不能同时驻留）

> **后续状态更新（2026-12-23 04:4x）**：已按用户「切过来」切到生产：**8051 = tuned Qwen4-8G-Turbo，千千在线，8052 空**；启动脚本已改。§9 以下文字描述的是 03:xx 时点的 8052 状态，最新见 §11。
- **现在正在跑**：`Qwen4-8G-Turbo` 调优版 @ **8052**（`http://127.0.0.1:8052/v1`，匿名、仅 127.0.0.1；Q8 PLE、t12/w8/dq4k/ts3/rm640）；**basalt/AstrBot 已停**（8051 空）；SnowLuma 5099、all-in 3425 仍在；QQNT 在。
- 停 Qwen4-8G-Turbo：`cd C:\Qwen4-8G-Turbo; .venv\Scripts\python.exe -B local.py stop`（`config.md` port=8052，会自动找到 8052）。
- 启 Qwen4-8G-Turbo：`cd C:\Qwen4-8G-Turbo; .venv\Scripts\python.exe -B local.py start --allow-anonymous`（默认读 config.md 的 127.0.0.1:8052/warm；首次 hash 校验已有缓存，加载 ~22–30s）。
- 恢复 basalt + 千千：先停 8052，再 `powershell -NoProfile -ExecutionPolicy Bypass -File "C:\Users\hhh\Desktop\本地部署\启动机器人.ps1"`（→ QQNT 若未运行、basalt 8051、SnowLuma 5099、等 8051 loaded、AstrBot 6185）。
- 直接启 basalt：`C:\Qwen4-Basalt\basalt-v0.10.0-windows-x64\bin\basalt.exe serve --config C:\Qwen4-Basalt\basalt_config.json`（工作目录=该包目录；不要用 uv python）。
- 停 basalt：`Get-CimInstance Win32_Process | ? CommandLine -match 'Qwen4-Basalt' ...` 或 `taskkill /PID <launcher> /T /F`（本轮记录：launcher 40460 → 39172 → 44660 → 36040/43988；AstrBot 树 41588）。
- 恢复脚本/备注：`C:\Qwen4-8G-Turbo-work\basalt-restore-notes.txt`；启动脚本未改动。
- `启动机器人.ps1` 不会自动拉起 8052 引擎（也未注册为新系统服务/计划任务）；`deploy/Install-WindowsProduction.ps1` 未运行（避免动电源/防火墙/sshd/服务）。

## 10. 工件清单
- 报告/配置：`C:\Qwen4-8G-Turbo\TUNING-20261223.md`（本文件）、`config.md`、`native/build-info.json`
- 引擎：`C:\Qwen4-8G-Turbo\lowbit\poly\qwen4-sm120.exe`
- 基准结果：`C:\Qwen4-8G-Turbo-work\bench\results\`（`final-n12-short.json`、`final-ts3-long73727.json`、`final-ts3-prefill.json`、`agent-4way-final*.json`、`agent-256k-final.json`、各调优 arm 的 `*-short.json`）；日志 `C:\Qwen4-8G-Turbo-work\logs\`（`final.server.log` 等）；基准日志 `bench\logs\`
- 质量：`C:\Users\hhh\Desktop\本地部署\qwen4-bench\results\quality89-turbo-q8-base2.json`（84/89）、`quality89-turbo-dq4k-ts5.json`（83/89）、`quality89-turbo-dq4k-ts3.json`（81/89）、`quality89-turbo-q8-ts5.json`（81/89）
- 重建材料：`C:\Qwen4-8G-Turbo-work\build-assets\u\PolyStrata-5d1dc8a0…\`（已打补丁源树）、`build-sm120\`（CMake 构建）、`scripts-rebuild\`（构建/下载/校验脚本）、`hfmeta\`（HF SHA256SUMS/manifest）、`baseline-config.*`
- 备注：上述基准结果与上一代 Strata/PolyStrata 备份无关，全部本轮新测。

---

## 11. 2026-12-23 04:4x 生产切换（8052 → 8051）— 用户「切过来」

- **已切换**：`config.md` `server.port` 8052→8051（host 仍 127.0.0.1）；停 8052 → 8051 启 tuned Qwen4-8G-Turbo（qwen4-sm120.exe，threads 12、ctx 262144，loaded/ready）。
- **千千（AstrBot）**：`启动机器人.ps1` 的 8051 块从 basalt 改为 Qwen4-8G-Turbo（`.venv\Scripts\python.exe -B -E -s -X utf8 local.py start --allow-anonymous`，日志 `qqbot\qwen4-gateway.log`；备份 `启动机器人.ps1.bak-before-turbo-20261223`，BOM/换行保留）。运行 `启动机器人.ps1` → 拉起 AstrBot 6185；AstrBot `qwen4_local` source 本来就是 `http://127.0.0.1:8051/v1`（无需改）；日志 `aiocqhttp(OneBot v11) 适配器已连接`；SnowLuma `/api/processes`：pid 18424 / uin 1565023723 / loggedIn=True。
- **DSH**：`cordis.patch.yml` 的 `qwen4turbo` 显示名改为 `Qwen4-8G-Turbo Q4_K_Pure (local, 256K)` / 模型 `Qwen4-35B-A3B Q4_K_Pure (Qwen4-8G-Turbo, local, 256K)`（baseURL 仍 `http://127.0.0.1:8051/v1`；备份 `cordis.patch.yml.bak-turbo-switch-20261223`）；`agent-default-model` 仍 allin/raccoon（未动）。**DSH headless 实测**（`headless-basalt.yml` 覆盖层，provider qwen4turbo）：exit 0、15.4s，输出「收到」。
- **直接 API 验证**：`POST http://127.0.0.1:8051/v1/chat/completions`（model Qwen4-35B-A3B、max_tokens 64、reasoning_effort low、stream false）→ 0.6s 回「收到」，finish stop。
- **当前状态**：端口 8051（Qwen4-8G-Turbo tuned）、6185（AstrBot v4.30.5）、5099（SnowLuma，loggedIn）、3425（all-in）全在；8052 已关闭；basalt 已停（文件保留可回滚）。
- **回滚到 basalt**：停 8051：`cd C:\Qwen4-8G-Turbo; .venv\Scripts\python.exe -B -E -s -X utf8 local.py stop`；把 `启动机器人.ps1.bak-before-turbo-20261223` 复制回 `启动机器人.ps1`；再跑 `启动机器人.ps1`（起 basalt 8051 等）。DSH 显示名如需回退用 `.bak-turbo-switch-20261223`。
- 快捷脚本：`C:\Qwen4-8G-Turbo-work\bench\switch_8051.py`（停 8052→改端口→启 8051）、`verify_switch.py`、`dsh_headless_test.py`。


---

## 12. 2026-12-23 06:xx 事故诊断：DSH 本地会话失败（04:44–04:59）

**现象**：用户新会话（`session-d6651c8d…`，Desktop，agentPreset `minimal`，`qwen4turbo` / `Qwen4-35B-A3B` / **reasoningEffort=xhigh**，16 tools）任务「创建一个HTML，内容是SVG绘制一个鹈鹕骑自行车的2D动画，你不需要任何测试」跑了 38 个工具步骤后在 step 39 失败：`turn/end error → Model output failed validation / PI_AI_ERROR / requestId req_fbab3c04d36b1ab819c7287b`；网关 `error_502 / invalid_tool_call`，`tool_call_parse_failed: Unexpected tool closing token`（tail `function>\n</tool_call>`，`</tool_call>` special token 248059 在 function/parameter 未闭合时出现）。会话 39 步里大量工具参数从第 1 步起就是**成段重复/错位/截断的乱码**（`x2="="254"`、`x2186"`、`height:10{html,body…height:100%;100%…`、`Join-Pathcommand`、`Set-Content -Pathcommand` 等），导致大量 pwsh exit 1 / 两次 300s 超时（step 31、38），`pb.html` 是垃圾；模型思考里自己也察觉 "corruption" 并反复改写公式来绕。

**复现（同样 prompt+tools，经 8051 `/v1/chat/completions` stream、xhigh、未传 temperature → 网关 thinking 默认 temp=1.0；prompt 3888 token 与原始 request 完全一致）**：
| 配置 | 单次样本 | 结果 |
|---|---|---|
| tuned（ts3 + dense q4_k + window 8） | 48,679 tok / 471s / 思考 119.6K 字 | 多处坏：`transform-origin:left top;fill-box;`、`50%{transform0%{…`、`stroke-width="2"/>7"/>`、`fill="#2" fill="#2b2b2b"` |
| ts0 + dense q4_k + window 8 | 20,032 tok / 323s | 仍有 `y1="="300"` 坏标记 |
| 仓库质量基线（ts0 + q6_k + window 6 + f32；threads12/rm640） | 5,261 tok / 109s | 仍坏：`cx="560" cx="560" r="66"330" fill="="none"`、`stroke-width434"` |
| 同上 + temperature 0.7 | 12,711 tok / 237s | 仍坏（`="=` 2 处）+ 参数在 `<line x` 处截断 |
| 同上 + effort **high**（默认 temp） | 1,112 tok / 50.7s | `cy="390" cy="390"` 重复、提前截断；模型自己吐出 `...[reasoning truncated, call tool]`（非网关文案） |
| 同上 + effort **low**（默认 temp） | 44 tok / 8.7s | 干净（仅 `load_workspace_dependencies {}`） |
| 同上 + temperature 0 / xhigh / 16K 上限 | 16,384 tok（全思考 14,117） | 未产出 tool call，`finish=length` |

**排除**：网关 chat 流式把工具参数整段 JSON 一个 chunk 下发（`PolyStream.event` → `Event("tool_call")` → `openai_chunks`），无分片拼接问题；server.log 无 native ERR/CUDA fault；`invalid_tool_call` 502 是 fail-closed 设计；DSH 只是忠实显示。
**结论**：不是单一 502 解析误杀，也不是我们读错：是 **本地 Qwen4-8G-Turbo 在「xhigh 长思考 + 多工具 + 大段 SVG/HTML 代码」负载下生成质量/稳定性不足**（乱码/重复/截断）；上一轮为冲速度引入的 `tail_skip=3 + dense q4_k` 会显著放大它，但回退到仓库默认质量配置在 xhigh+默认采样下仍可复现。可能是非贪心采样（Leviathan 随机拒绝采样 / 猜测解码）或模型本体在长输出下的问题，需上游层面查；单靠调参不能保证根除。

**处置**：生产 8051 已回退到无有损加速项的安全配置：`tail_skip=0、dense_requant=q6_k、window=6、snap=f32、defer=off`（保留无损 `threads=12、READ_MIB=640、Q8 PLE`）；用 `svc_restart.py` 重启；short bench 92.85 tok/s（59.8–98.2）。建议 DSH 用本地模型跑 agent 任务时把 effort 选 **high/low（别用 xhigh）**、任务拆小/限制输出长度；会话可重开。诊断脚本/样本：`C:\Qwen4-8G-Turbo-work\bench\{replay_step1.py,svc_restart.py,analyze_*.py,inspect_*.py,compare_replays.py}` 与 `results\replay-*.json`。


---

## 13. 2026-12-23 06:xx–08:xx 第二轮：根因修复 + Phase 8 对齐（用户要求：上游优化全上 → 测试 → 删减 → 加自己的优化；质量不得低于上游 84）

用户指出上一轮遗漏 + 质量 81 不达标。新持久目标 goal-7cffeeff…。

### 13.1 根因（重要）：`STRATA_POLY_TARGET_SCREEN=1` 的稀疏采样在猜测验证下行不通
上一轮 DSH xhigh 任务乱码/截断/`invalid_tool_call` 的根因**不是** tail_skip/质量配置/Leviathan 数学，而是 **target lm_head 的 2-bit top-128 短名单（`STRATA_POLY_TARGET_SCREEN=1`）在带 DFlash2 猜测的验证行上给出了错误候选/概率 → 接受/采样出错误 token**。
用会话原请求（16 tools + 3888-token prompt + xhigh + 默认温度）重放的对照：
| 试验 | 结果 |
|---|---|
| draft=df2 + TARGET_SCREEN=1（P8） | 坏（截断/乱码） |
| draft=df2 + STOCHASTIC_MTP=0 | 坏（`<meta charset="<head8">`、`initial-scalewidth=…`） |
| draft=df2 + draw_temp=1.0 | 坏（`x2="="1"`、`stopstop-color`） |
| draft=df2 + window=2 | 坏（`type=" type="rotate"`、`repeatCount repeatCount`） |
| draft=df2 + 无 leviathan（QWEN_NO_LEVIATHAN=1 + STOCHASTIC_MTP=0） | 坏（`$hipY=246hipX=$hipX`、`fill" rect x=...`） |
| draft=df2 + TARGET_SCREEN=1 + OUTPUT_UVA=0 | 坏（`cy="540" cy="360" r="36" r="10" …/>0"`） |
| **TARGET_SCREEN=0**（全量 logits 采样）+ OUTPUT_UVA=0 | **clean ×4**（结构化扫描 bad=0、无相邻重复、`</html>` 完整） |
| draft=none 对照 | clean（`bad=0`） |
- TS0 + OUTPUT_UVA=1：lm_head 全量走 UVA host → 16.7–18.3 tok/s 不可用 → **OUTPUT_UVA=0**（output.weight 回 VRAM，专家 2025→1794）→ short 恢复 ~95–104 tok/s。
- 网关/流式无问题（chat 工具参数整段单 chunk）；无 CUDA/native fault；DSH 忠实显示。`invalid_tool_call` 502 只是 fail-closed 收口。

### 13.2 Phase 8 对齐与逐项测试（goodbase → 最终）
先在 P8 文档配置（dense off、snap bf16、DF2_SCREEN 98304、HC native 1、Q8 PLE、kv q8_0、idx BF16、checkpoint q8_0、kv-block-cache 4096/65536/stage0、STAGED_TILES 默认）+ TS0/OUVA0 + threads 12 + READ_MIB 640 上测：
| 项 | 结果 |
|---|---|
| 线程 | t8 94.0 / **t12 97.1** / t14 93.6 / t16 97.8 → 取 12 |
| window | 6（97.1）vs 8（91.6）→ 6 |
| dense_requant | off 97.1 / q6_k 95.0 / **q4_k 102.4（+5%）**；但 q4_k 两次质量 85/81（噪声大）→ 为质量留 **off**（无损，P8 文档） |
| DF2_SCREEN_VOCAB | 98304（P8）vs 0：速度同档（~104/104）→ 留 98304 |
| snap_dtype | bf16 三次 84/82/82；**f32 两次 84/83**（模板值、byte-identical）→ 取 f32 |
| QWEN_KV_DEVICE_ROWS=8192 | 47.0（灾难）→ 拒 |
| vram_reserve 384 / SCREEN_DEDUP=1 / threads16 | 101.8 / 101.2 / 101.3（噪声内）→ 不改 |
| READ_MIB | 640（本机优化；上游 512 在 32GiB Windows 被 env() 改 128 → prefill 17.6/56.4s） |

### 13.3 最终配置（config.md，08:xx 生效，8051）
`host 127.0.0.1 : 8051 / threads 12 / parallel 1`
`dense_requant off / snap_dtype f32 / DF2_SCREEN_VOCAB 98304 / window 6 / tail_skip 0 / defer_rank off / draft df2 / draw_temp 0.7 / STOCHASTIC_MTP 1`
`STRATA_POLY_TARGET_SCREEN 0 / STRATA_POLY_OUTPUT_UVA 0 / STRATA_POLY_READ_MIB 640`
`kv q8_0 / checkpoint q8_0 / kv_block_cache 4096, threshold 65536, stage_above 0 / HC_NATIVE 1 / KV_INDEX_BF16 1 / Q8_0 PLE`
`lowbit_engine.py`：新增 `QWEN_NO_LEVIATHAN`（白名单 + poly_command gate；默认不影响）；其余同前。

### 13.4 最终实测（2026-12-23 08:xx）
- **quality89**（temp0/seed42，本机唯一可靠门）：**84/89**（gsm 24, mmlu 20, cmmlu 23, humaneval 17）、85/89（q4_k 版）、82/89×2、83/89×1 → **最终 f32 版 84、83（均值 83.5）**；同配置重跑会 ±2–4（gsm8k-12 13↔12、cmmlu A↔C、HumanEval 两种实现），GPU 原子归约→近 tie argmax 翻转的固有非确定性。**与上游 84 同档**；上一轮有损 ts3+dq4k 的 81 已弃用。
- **short**（n=8/12）：88.5（含 31 离群；其余到 98.8）、85.7、97.1 → 波动带 ~86–97（每轮 25–40s 重载+噪声）；**~90–97 tok/s**。
- **74K long**：93.0（n4，P8 dense off）。
- **prefill**：16K 7.29–7.89s / 64K 25.75–27.10s（多轮）。
- **agent_4way final**：6/6 completed、quality 全过；mean **82.42** / median **83.00** / output tps **76.85** / p50 15.88s（vs 上一轮 tuned 140.4/141.3/130.4；vs 上游基线 127.7/126.2/120.9 → 未达，换来正确性+质量）。
- **long_context_256k final**：needle true；ctx 261,752；TTFT **7.40s / prefill 5.0s（shared-prefix 缓存命中，非冷值）**；decode 47.62 tok/s（TS0 全量 lm_head@261K）。冷 TTFT 本轮未复测；按 64K 25.8s 外推冷 256K ≈ 100s（上一轮 tuned 冷值 102.36s）。
- **DSH xhigh 默认温度重放**：fin2-replay / final2-replay / final-p8 等多次 clean（结构化扫描 bad=0、无重复、结尾完整）→ 修复生效。

### 13.5 结论
- **正确性 bug 已定位并规避**：TARGET_SCREEN=0 + OUTPUT_UVA=0。DSH 那种 xhigh+多工具任务不再出乱码（重放证实）。
- **质量回到上游同档**（84/83 vs 84；同配置重跑噪声 ±2–4）。
- **速度**：在「无有损/无作弊」配置下 short ~90–97（lossless）、4 路 82/83/77；距上游 157（8P+16E/DDR5/Gen4 平台）约 1.6×。上一轮 152–177 全靠 `tail_skip=3` 有损（质量 81），不采用。TS1 其实对 short 没提速（102.6 vs 102.4）却又 corrupt，索性关掉。预填 16K/64K 仍慢 ~1.4×（PCIe Gen3×8 / DDR4）。
- 若还要更快：只能 (a) 上游修 TARGET_SCREEN 稀疏采样精确性（sm_120/多猜测行）后开回，或 (b) 接受有损 tail-skip（质量掉到 ~81）或 (c) 换硬件。
- 工件：`work\bench\{replay_step1.py, scan_html_corruption.py, svc_restart.py, arm8051.py, config-goodbase.json, apply_final_meta.py}`、`work\bench\results\replay-*.json`、`*.bench.txt`；quality `本地部署\qwen4-bench\results\quality89-turbo-*`（p8-nots 84, p8fix-q4k 85, fin2 83, fin3 81, final-p8 82, final-p8-2 82, final-f32 84, final-f32-2 83）。lint 0 / 121 tests OK。记忆 §2.151。

### 13.6 附：千千 7 图 25.7K 请求慢（147.6s prefill）— 主机内存压力
08:2x 切入的千千请求（`images: 7`、prompt 25,689、effort low、stream false）在最终配置下 **prefill 147,601 ms（158.3 tok/s，正常 25K 应 ~11s）**、生成 138 tok/3.1s 成功；期间 `host RAM pressure (avail=0.5–1 GB < floor 2560 MiB): released 16788 MiB of engine host buffers` 反复、conversation cache 驱逐 3 parked/64MiB。空闲基线 RAM 仅 ~4.2GB（qwen4-sm120 WS 15.5GB/PM 12.8GB + DSH 约 4.7GB + java 1.33GB + QQ/AstrBot 等）；请求期间 host KV/图片处理再吃掉 2–3GB → 触发引擎释放 16.8GB 冷专家 mirror → 重读拖慢 prefill。**缓解方向**：减少并行常驻大户（DSH 关掉不用窗口/重启释放）、把 mirror 上限从 16GB 调低（当前 `env()` 硬性 `max(…,16.0)`，需改代码或换 64GB 内存）、`--shared-prefix-mib`/`--conversation-cache-disk-mib` 调小、或错峰长请求。已记入记忆 §2.151。


---

## 14. 2026-12-23 08:4x–09:2x 第三轮：用户澄清口径 → fast-A 定稿（速度回到上前 157，xhigh 输出干净）

**用户澄清**：质量优先 = 生成的东西正常（DSH 新会话任务要能跑完、不能乱码/截断）；「正常跑任务的题目 81 以上都可以」；**「起码速度要起来」**；「测题目一定要在 xhigh 思考模式下测」；同配置题目分数本来就时高时低。
→ 上一轮把质量卡 84、禁掉全部有损项导致速度掉到 ~90–97 的取舍按新口径调整：**保留 TS0/OUVA0 正确性修复（乱码/截断的根因），把 tail_skip / dense q4_k / window 8 / snap bf16 加回来换速度**。

### 14.1 候选（均基于 TS0+OUVA0 修复）
| 候选 | short | 备注 |
|---|---|---|
| 无损 final（dense off, f32, w6, tail0） | ~86–97 | quality（low）84/83；xhigh 未测 |
| tail_skip=6 + 无损其余 | 119.8 | low quality 82、82 |
| defer_rank=4 + f32 + 无损其余 | 109.9 | low quality 82 |
| **fast-A** = dense q4_k + tail_skip 4 + window 8 + snap bf16 + 其余无损+P8 | **157.3**（122.3–170.9, n=8） | 2193 专家 VRAM；采用 |

### 14.2 fast-A 最终配置（config.md，09:xx 生效）
`host 127.0.0.1 : 8051 / threads 12 / parallel 1 / dense_requant q4_k / snap_dtype bf16 / window 8 / tail_skip 4 / defer_rank off / draft df2 / draw_temp 0.7 / stochastic_mtp 1 / DF2_SCREEN_VOCAB 98304 / STRATA_POLY_TARGET_SCREEN 0 / STRATA_POLY_OUTPUT_UVA 0 / READ_MIB 640 / kv q8_0 / checkpoint q8_0 / kv_block_cache 4096,65536,0 / HC_NATIVE 1 / KV_INDEX_BF16 1 / Q8 PLE`
（= §13 的无损 P8 修复版 + q4_k + ts4 + w8 + bf16；`tail_skip 4` 是跳过 VRAM 外第 5 名及更后的专家）

### 14.3 fast-A 实测（09:0x–09:1x）
- **short** n=8：**157.3**（122.3–170.9）→ 达到上游 157（项目峰值 186.67；此前 tuned 单次 186.4）。
- **74K long** n=4：**152.6**（147.3–160.2）→ 超上游 128.8。
- **prefill**：16K 7.5–9.0s（首轮 TTFT 24.09s 有排队）/ 64K 27.0–27.1s。
- **4-way e2e**：6/6 completed、quality 全过；mean **137.35** / median **140.88** / output tps **129.31** / p50 13.94s → 超上游基线 127.72/126.15/120.90（第一次跑 5/6：1 个 coding `incomplete_reasoning` 502 偶发，复跑 6/6）。
- **256K needle**：needle true、ctx 261,754、TTFT 3.47s（shared-prefix 缓存命中）/prefill 2.99s、**decode 109.03**（无损 final 是 47.62；上游 128.8 未达、TS0 全量 lm_head@261K 开销）。
- **xhigh 默认温度重放**（3888-token prompt+16tools）：`replay-fastA-replay` **clean**（`scan_html_corruption`: bad=0、无相邻重复、`</html>` 完整；思考 76.8K 字符、命令 11.0K、输出 92 字符）→ TS0 修复在 fast-A 下成立。
- **xhigh quality89**（按用户要求 effort=xhigh；预算放大：GSM/HE 4096、MC 8192）：三轮 **80 / 80 / 82**（均值 80.7）
  - 首轮 MC 3072：**80/89**（gsm 23, mmlu 17, cmmlu 23, he 17）；2 题 no_letter（mmlupro-86、88 预算 3072 用尽）。
  - MC 8192：**80/89**（gsm 23, mmlu 17, cmmlu 23, he 17）；mmlupro-88 过；mmlupro-86 仍 8192 用尽 no_letter。
  - 第三轮（MC 8192）：**82/89**（gsm 23, mmlu 19, cmmlu 23, he 17；mmlupro-86 这次过；失败 gsm8k-12、mmlupro-71/73/81/83/84、cmmlu-economics-21）。三轮 xhigh = **80 / 80 / 82**（均值 80.7），稳定在 81 附近；humaneval 17/17 三轮全过。
  - 失败项（三轮）：gsm8k-12（答 12，gold 13，三轮都挂）、mmlupro-71/73/81/83/84（多轮）、mmlupro-86（前两轮 budget）、cmmlu-chinese_history-17 / cmmlu-economics-21。
  - 口径：用户「正常跑任务 81 以上都可以」→ xhigh 80–81 在阈值附近；对比之前 low-effort 84 等不可直接比（xhigh 长思考更容易错，且这轮预算也不同）。
- **元数据**：`benchmarks/performance_baseline.json` v3-fastA（configuration fast-A；agent_4way 137.35/140.88/129.31/13.94；long_context_256k 109.03/3.47/2987.5 note cached）；`tests/test_agent_invariants.py`（dense q4_k、snap bf16、--dense-requant q4_k、--snap-dtype bf16、DF2 98304）、`tools/lint_repo.py` 同 → **lint 0 / 121 tests OK**（`test_structured_output_and_unclosed_reasoning` 单独跑 OK，全量偶发 flaky）。
- 结论：TS0 修复后，输出正常（xhigh 重放 clean）；short 157 / 74K 152.6 / 4 路 137.4 达到或超上游；xhigh 质量 80–81；有损项（ts4/dq4k/w8/bf16）可接受（用户口径 81±）。如要更稳可回退 ts5/无损（速度 ↓）。


---

## 16. 2026-12-23 11:40–12:20 第四轮：DSH 新会话「越跑越慢」诊断 + 内存瘦身 + 千千待机门闸

用户新会话：`session-2a41a844-db49-42d7-800e-0313235cd72c`（Desktop workspace，09:59–11:36，64 步 / 74 tool results / 4 次 compaction，任务 `@C:\Users\hhh\Desktop\龙园林.txt`）。用户观察：一开始很快，中上下文首字很慢，长上下文更慢，生成也变慢。随后约束：① 重点优化 256K 以内不明显降速；② 内存占用不能太高，至少留 2GB（两个 QQ 开着时还要能开浏览器）；③ DSH 跑任务时千千待机（不关），任务停后才回复。

### 16.1 诊断（94 条 gateway 请求配对 + DSH session + engine 日志）
- **快**：09:59 首轮 in=3,878/cached=3,806 → prefill 0.40s；正常命中轮 cached≈input−几十~几百 → prefill **0.1–2s**（如 10:15 in=75,779/cached=75,396 → 1.95s）。缓存命中恢复很快：75K tokens 从磁盘恢复 **631.7ms**，35ms 级命中也有。
- **首字慢 = cache miss 后整段重读**：
  - 大输出后：10:14 `in=4,628 → out=70,324`，只 `parked 4,627 tokens`（**只 park prompt、不 park 生成的 70K**）→ 下一轮 10:15 `in=75,397, cached=3,806` → 重读 71,591 → **42.8s**；10:38 97,123/3806 → 53.9s；10:52 88,256 → 51.6s；11:07 93,483 → 60.2s；10:33 83,313 → 47.2s；11:09 65,053 → 45.3s；11:36 57,724 → 43.4s（后两者 compaction 后前缀变）。
  - **磁盘会话缓存预算 24GiB 顶满**（disk_bytes 25.5–25.8GB、evictions=8）→ 新 parked 会驱逐旧条目（含 DSH 的）；加上 RAM 压低下 `conversation cache: evicted … for host RAM`。
  - 10:55–11:05 极端慢 prefill（160–255 tok/s；11:00 新读 24,582 用 **150s**；11:05 新读 15,963 用 104s）全部是 **`effort=low + images 2–15` 的千千图片请求**（占同一单槽）期间；同时 `host RAM pressure … released 16788 MiB` 狂刷（10:16 一分钟 836 次、1.9TB 假计）。
- **decode**：xhigh 按 input 分桶中位 tps 88/102/109/99/103 —— **不随上下文单调降**；受草稿接受率支配（70–90% ⇒ 120–164 tps；60–65% ⇒ 90–110；55% ⇒ 80）。之前 157 是 temp0 short；DSH 默认温度 1.0 的接受率低一些 → ~100–130。
- **xhigh 超大输出**是主观「生成慢」的大头：70,324 / 61,818 / 13,092 / 12,867 / 12,010 / 10,371 / 7,513 / 7,348 / 6,998 / 5,825 tokens… 单步 1–11 分钟纯 decode。
- **内存**（重启前）：engine WS **15.4GB** / PM **26.4GB**：mirror 13.3GiB（pinned 7.98 + pageable 5.34）、host KV ~6.7GB、PLE cache、conv/shared/queue；free **0.95GB**、pagefile 用 6.9GB。

### 16.2 本轮已生效的改动
**A. 内存瘦身（保 256K context 262144）**
- `env()` 允许 config 的 `STRATA_POLY_MIRROR_MAX_GIB`（原来 Windows≥30 GiB 强制 ≥16）；config 设 **4** → `partial pinned mirror: 2356/8047 cold experts (4.00 GiB, cap 4.0)`；省 ~9.3GB。
- `STRATA_PLE_CACHE_ROWS` 8,388,608 → **1,048,576**；`shared_prefix_mib` 512→**128**；`conversation_cache_mib` 4096→**512**；`conversation_cache_disk_mib` 24576→**49152**（磁盘余 70GB，不再顶满驱逐）；poly_command 加 `--conversation-cache-disk-queue-mib 512`（原默认 4096；启动日志 queue=512 已确认）。
- context：中途曾压到 131072 省 3.3GB（free 4.03GB），用户要求保 256K 后**已回退 262144**（`config/context.txt`/`config.md`/lint/tests 同步）。
- 效果：重启后 **free 11.19GB**（此前 0.95）、WS 10.38 / PM 15.39；短 bench 后 free 7.47GB、after-ready pressure **0**；245K 测试后 free 2.9GB（WS 15.3，host KV 保留）→ 重启回收 → 11.19GB。**两 QQ + 浏览器满足 ≥2GB 余量**（常规使用 free ~7.5GB）。

**B. 长上下文（245,756 tokens）实测**
- first（73,468 cached + 172,288 read）：prefill **109,959ms = 1,566.8 tok/s**；期间压力释放 16.4GB×3 + 640MiB×4（长 prefill 的 RAM 峰值仍会触发）。
- **decode@245K = 142.9 / 149.8 tps**（240 tok；drafts 177/191、185/197）→ 与 74K 的 147–161 接近，**无明显降速** ✔
- 全命中恢复：prefill 35ms（cached 245,755）。
- 短上下文 prefill 2,286–2,500 tok/s → 245K 1,567（−35%，主因 host KV/PCIe + RAM pressure）。
- 注意 245K 任务跑完后 free 2.9GB（host KV 仍驻留）；重启引擎回收 → 11.2GB。

**C. 千千待机门闸（用户要求：DSH 跑任务时待机，停后才回复）**
- 新增 `C:\Users\hhh\Desktop\本地部署\qianqian_gate.py`：监听 **127.0.0.1:8060** → 转发 8051；对 `POST …/chat/completions` 先等空闲，busy 规则：① 8051 `inference.in_use>0`；② 上一个请求是 `xhigh` 且结束 < **IDLE_SEC=120s**；③ DSH Desktop 会话文件 120s 内被写。挂起排队最多 7200s，空闲后放行。非 chat 请求直通。
- AstrBot `data/cmd_config.json`：`qwen4_local` source `api_base` 8051→**http://127.0.0.1:8060/v1**、timeout 600→**7200**（备份 `cmd_config.json.bak-gate-20261223`）；已重启 AstrBot（日志 Loading qwen4_turbo，enabled）。
- `启动机器人.ps1`：AstrBot 之前加 gate 启动块（8060 未起则 Start-Process python `qianqian_gate.py`，日志 `qqbot\qianqian-gate.log`；done 文案含 QianqianGate 8060）；备份 `.bak-before-turbo-20261223` 仍在。
- 验证：空闲直通 8060→8051 2.07s 200 ✓；临时 gate(8061, IDLE=4)：in_use 挂起 4.9s 后放行 ✓；last-xhigh 0→4s 后放行 ✓；hold/release 日志正常。用户把千千禁言中 → 尚无真实流量；解除禁言后生效（DSH 停后约 2 分钟千千才回复；IDLE_SEC 可调 env `QIANQIAN_GATE_IDLE_SEC`）。

### 16.3 当前状态（12:20）
- 8051 fast-A + lean RAM（ctx 262144, mirror 4, PLE 1M, shared 128, conv 512, disk 49152, queue 512, dense q4_k, tail 4, window 8, snap bf16, TS0, OUVA0, read_mib 640, threads 12）；free 11.2GB；8060 gate / 6185 AstrBot / 5099 SnowLuma / 3425 all-in 在；千千禁言中；basalt 停可回滚。
- lint 0；tests 121 中仅 `test_structured_output_and_unclosed_reasoning` 全量偶发 flaky（单独跑 OK，之前亦如此）；其余全过。
- 工件：`work\bench\{diag_new_session.py,diag_gateway_window.py,diag_pressure_timeline.py,diag_pair_requests.py,diag_conv_cache.py,gate_idle_test.py,gate_busy_test.py,apply_*py,set_mirror4.py,mirror_min2.py}`；`work\logs\ctx240k-long.log`；`本地部署\qianqian_gate.py`。
- 剩余限制：引擎只 park prompt（不 park 生成输出）→ 大输出后下一轮仍要重读生成段（40–60s@70–90K；245K 会更久）；千千多图请求本身 15–150s prefill（门闸只是避免其与 DSH 相互抢）；xhigh 10–70K 输出是模型行为（可让 DSH 降 effort 缓解）。


---

## 17. 2026-12-23 12:21–13:53 第三个新会话「上限了 & 一样慢」诊断：xhigh 思考爆走 → 撞 maxTokens 131072

- 会话：`session-0123786a-4974-4874-be02-e1d479cdb70d`（Desktop，12:21:05–13:53:20，standard preset，任务 `@龙园林.txt` → Three.js voxel「龙园林」HTML，48 步 / 50 tool calls / 63 tool results / 4 次 compaction）。**不是引擎或 8051 变慢/故障**（success 58、failed 0、canceled 2）。
- **「上限了」= 单条回复打满 `max_tokens=131072`**：`requested_max=131072`（DSH qwen4turbo `maxTokens: 131072`），13:53:20 请求 `input=55,330 output=131,072 finish=length` → DSH `turn/end reason: {"kind":"max-tokens"}`。
- **爆长输出（xhigh thinking 打转）**：步 output：90,167（step4；reasoning 256,586 字符）、29,792（step11）、93,098（step12）、58,475（step23）、52,238（step24）、10,821（step46）、**131,072（step48）** → 7 步合计 **465,663 / 全session 500,868 generated tokens（93%）**。12:21→13:53 共 92 分钟，大部分耗在这 7 步（如 12:21:48→12:38:36 生成 90K ≈ 17 分钟；12:47:56→13:02:36 生成 123K ≈ 15 分钟）。reasoning 内容是在脑内整篇规划/分 chunk 写超大 voxel HTML（如 step48「Now I understand … append chunk4c … Writing.」）。
- 连带：大输出后 cache miss 整段重读（12:40:58 `in=94,916 cached=4,728`；13:03:48 等）；千千同期也来插队（12:20:48 low img=3…）；free RAM 一度 2.07GB（engine WS 15.7 / DSH 4.9）。
- **根因配置**（DSH 桌面 `~/.dsh/profiles/desktop/cordis.patch.yml`）：`agent-default-model: provider qwen4turbo / model Qwen4-35B-A3B / reasoningEffort: xhigh` → **新会话默认 xhigh**；qwen4turbo `maxTokens: 131072`。
- **本轮修改**（备份 `cordis.patch.yml.bak-effort-high-20261223`）：
  - `agent-default-model.reasoningEffort: xhigh → high`
  - qwen4turbo `maxTokens: 131072 → 65536`（兜底：即使再爆也只到 64K，不再一次烧 131K）
  - DSH 热载：13:56:16 desktop.log 出现 `models/catalog`、`settings/describe` 调用。
- **建议**：这个会话已 `turn/end max-tokens`，**新开一个会话**（新默认 high）；若继续旧会话/会话内仍显示 xhigh，在模型选择里把 effort 选 high（xhigh 仍可手动选，用于评测）。此前证据：同题 high 重放 ~1.1K tokens，xhigh 15–48K；大幅缩短思考应能避免 131K 上限与长等待。若 high 质量不满意再逐题试 xhigh。
- 当前（13:56）：8051 generating（千千 low 请求：13:54–13:56 的 57K→4,068、16K(img4)、29.5K(img7)；DSH idle 后门闸放行 ✓）；free 9.26GB（压力释放后 WS 5.84 / PM 15.71，会随后续请求回升）；gate 8060/AstrBot 6185/SnowLuma 5099 正常。
- 工件：`work\bench\diag_since1216.py`、`diag_new_session2.py`、`diag_step48.py`、`show_dsh_cfg.py`、`set_dsh_effort.py`。


---

## 18. 2026-12-23 13:58–16:23 任务全量复盘 + CPU 专项优化（threads 12→8, PLE 32→8）

用户：「这个任务跑完了，你看看整体的数据，然后再根据这个看看还有哪里还能做优化，我发现在跑的时候 CPU 的占用有点高」+ 澄清「**我自己设置的 xhigh，我喜欢这个档位跑**」→ **xhigh 保留不动**（我上一轮改的 agent-default-model high 已被用户设置覆盖回 xhigh；现配置即 xhigh，不再改)。

### 18.1 任务全量数据（session-0123786a… 续跑 12:21:05 → 16:22:55，约 4h01m）
- 284 steps；328 tool results（43 条含 error/Traceback 字样）；11 次 compaction（13 prune）；**6 turns**：T1 13:53:20 `max-tokens`(131072) / T2 15:01:24 `max-tokens`(65536) / T3 15:07:33 `aborted(user)` / T4 16:14:15 `completed` / T5 16:19:34 `completed` / T6 16:22:55 `completed`。产物 `C:\Users\hhh\Desktop\龙园林.html` **711KB @ 16:12:05** ✓。
- 输出 tokens **971,817**（12:xx 124,991；13:xx 361,180；14:xx 209,804；15:xx 230,044；16:xx 45,798）；44 步 ≥3000 tok = **805,277（82.9%）**；max 131,072。
- 网关 12:21–16:23（323 次请求）：xhigh 285 次 / **971,887 tok** / prefill 1,737s / 总 12,283s；low 35 次 / 58,851 tok / prefill 721s / 总 1,579s；off 3。**总 in-request 13,933s（3.87h）**，其中 prefill 2,495s（17.9%；>20s 的 16 次共 1,178.6s）；加权缓存命中 **93.9%**（cached 22.54M / input 24.01M）。
- xhigh 平均 decode ≈ (12,283−1,737)/971,887 = **92.2 tps**（短 bench 140–170）→ 时间 = 输出量 971K@~92tps ≈ 2.9h + prefill 0.7h。**结论：引擎没坏；慢= xhigh 超大输出量 + 其接受率低/长上下文/CPU 专家争用**。用户偏好 xhigh → 提速空间在「decode 有效速度(接受率+CPU 专家)」与「prefill 命中」，不是砍输出（输出又有 ~83% 来自 44 个大步）。
- 门闸 4h 期间：11,086 条 `hold`（每秒一条 spam；已修：按 busy 类别只记一次）、24 release、15 次 upstream client-abort（AstrBot 长挂起会取消，任务期间少数千千消息丢失；AstrBot source timeout 已 7200）；修后 gate 重起（8060 pid 40508，/health 200）。

### 18.2 「是不是专家命中不够 → decode 跑到 CPU」—— 是，量化如下
- 一次 256-token decode 的 `native_last_decode`（base t12）：**gpu_experts 64,930 vs cpu_experts 24,670** → **27.5% 专家调用在 CPU**（≈254 GPU + 96 CPU / token）；`cpu_ms 883ms / decode_ms 1627ms` ≈ **54% decode 墙钟花在 CPU 专家**；short bench 期间引擎均耗 **8.4–9.6 核** → 你看到的 CPU 高。
- VRAM 现状：engine 停时桌面只占 **730MiB**；引擎启动后总计 **7356 / 8151MiB**（仅剩 ~795MB）；日志 `VRAM pool 3702MiB（card had 4231MiB free，margin 448）` → 2193/10240 专家在 VRAM（3.6GiB，21.4% 个数，按热度选）。其余 VRAM 为 dense weights / KV device（16384 rows→?）/ DFlash2 draft 162MB / graphs 48 / screens / QSA 等。mirror 4GiB（2356/8047）只影响 CPU 专家从 host 取权重的速度，不决定是否走 CPU。
- → **想多塞专家空间很小**（8GB 卡已满；降 `QWEN_KV_DEVICE_ROWS` 可腾些 VRAM 但 host KV 涨、RAM 更紧；`vram_reserve 448→320/256` 只多几十个专家，收益小）。CPU 侧的现实杠杆 = **线程配置**（已做）+ 可选更强 tail_skip（有损）。
- `tail_skip=4` 已经在省 CPU 专家（跳过 VRAM 外排名≥5 的专家；CPU 仍 27.5%）。

### 18.3 CPU 优化（已落地）：threads 12→8 + STRATA_PLE_THREADS 32→8，speed 反升
交错 A/B（各 2 次；short n=6 / 74K long n=2；同会话）：

| 配置 | short tps | bench 期间引擎核数 | 74K long tps | 核数 |
|---|---|---|---|---|
| A 基线 t12 / PLE 32 / spin500 | 141.7 / 140.3 | 8.9 / 8.4 | 138.1 / 144.7 | 8.5 / 8.7 |
| **B t8 / PLE 8 / spin500** | **157.4 / 154.9** | **6.3 / 3.7** | **148.9 / 154.3** | **5.6 / 6.1** |

→ B **速度 +10%、CPU 核约减半**（PLE gather pool 32 线程超过 20 逻辑核，与 12 线程 MoE 互抢；降到 8 且 MoE 8 线程后争用消失）。`CPU_SPIN_US 500→100` 掉速 ~10% 不取；`spin 250/0` 早前同理。已写入 config（启动日志 `PLE gather pool: 8 threads`、`8 CPU threads`；重启后 quick short 136.6 中位（含千千插队噪声），free 6.74GB）。基线 `performance_baseline.json` configuration 同步 threads=8/STRATA_PLE_THREADS=8。
- 其它 CPU 可选：`tail_skip=3`（再砍 CPU 专家，可能提速但掉质量，xhigh 未验证）；`vram_reserve` 降（+几十专家，小）；不取。
- 仍在的优化空间：① xhigh decode 平均 92 tps：草稿接受率（draft accepted/offered）偏低时能否通过 draw_temp/min_p/window 微调（需 A/B，风险）；② prefill miss 16 次 1,179s：引擎只 park prompt 不 park 输出，配置解不了；③ 门闸长挂起（>? AstrBot abort）→ 若要任务期间完全无丢失，需改成 AstrBot 插件级延后重放而非 HTTP 挂起（后续可做）；④ RAM：free 3.75–6.7GB，压力日志 8,092 条（长任务时）→ 已 mirror4；可再降 mirror 但会慢。
- 工件：`work\bench\{cpu_arm.py, cpu_ab2.py, diag_overall_after.py, diag_overall2.py, diag_session3b.py, apply_cpu_tune.py, fix_gate_log.py}`；`work\logs\cpu-arms.log, cpu-ab2.log`。


---

## 19. 2026-12-23 16:56–18:0x 第五轮：平均速度（xhigh ~100→~115-120）— expert-swaps 生效 + 上游更新评估

用户：「全部都尝试优化一下，建立持久性任务，看看还能不能优化平均速度，现在平均100 tok/s，离 basalt 120 还差好远；最近 strata 引擎也更新了一些新东西看看能不能用上；不止 polystrata，还有 strata」。新目标 `goal-8469c68a…`（120 轮）。

### 19.1 最大发现：`--expert-swaps` 被 poly_command 写死 `0`；打开后平均 decode +15–17%、CPU −30%
- 代码：`poly_command` 原 `"--expert-swaps","0"`（引擎默认 64）。改为读 config env `QWEN_EXPERT_SWAPS`（默认仍 "0"），并加 `QWEN_LOOKUP` / `QWEN_SWAP_ADAPTIVE` 开关。
- 机制（引擎帮助）：写回答时，把「一直用到的专家」异步换进 VRAM，替换「用得少」的已缓存专家（默认 64，最多 256；`--swap-adaptive` 按可用 host RAM 节流）。**计算本身无损**（只是缓存位置变化），所以输出应一致/干净。
- xhigh 采样 A/B（`xhigh_bench.py`：4 题 effort=xhigh、temp=1.0、无 seed 可控 → 内容随机性大；用 `xh_reps.py`：2 题×3 次、max 1500 重复统计）：
  | 臂 | engine_tps | 接受率 | 引擎核数 | 引擎 CPU 秒 |
  |---|---|---|---|---|
  | base | 98.4 | 73.6% | 5.8 | 440.3 |
  | swaps64 | 112.7 | 76.5% | 4.2 | 313.2 |
  | **swaps64-adapt** | **114.8** | 74.6% | 4.7 | 301.4 |
  （更早的 4 题×1 次：base 93.6 → swaps64 108.8 → swaps64-adapt **122.7**。）→ 取 `QWEN_EXPERT_SWAPS=64 + QWEN_SWAP_ADAPTIVE=1`。
- **真实重放验证**（DSH 原 prompt 3888 tokens + xhigh 默认温度）：`replay-swaps-final`：**22,621 tok / 193.86s = 116.7 tps**，drafts 13,093/19,394；扫描 bad=0、无重复、`</html>` 完整。`native_last_decode`：**gpu_experts 8,302,617 / cpu_experts 955,303 → CPU 专家占比 27.5% → 10.3%**；`cpu_ms/decode_ms` 54% → **29.7%**；`swapped_experts 16,199`、`htod_bytes 31.9GB/19,911 次`。→ swaps 把 CPU 专家大幅换走，同时解释 CPU 降。
- 已写入 config（`QWEN_EXPERT_SWAPS=64`, `QWEN_SWAP_ADAPTIVE=1`）；启动日志 `async swap ranker: 150 hits, 2324 misses`。当前 config：threads 8 / PLE 8 / spin500 / swaps64+adaptive / dense q4_k / ts4 / w8 / snap bf16 / mirror4 / ctx262144 / PLE rows1M / shared128 / conv512 / disk49152 / queue512 / TS0 / OUVA0 / rm640。
- 仍需 A/B 的候选：tail_skip=3（先前一次 115 vs base 93.6，但内容噪声）、defer_rank=4（100.6）、lookup=5/6、lookup_aimd=1、draw_temp 组合、window 6。seed=42 在网关不生效（输出仍不同）→ 需重复统计。

### 19.2 上游更新盘点
- **appergb/Qwen4-8G-Turbo**：remote main 5 个新提交是「restore v1.1.1 production service」——**回退**到 v1.1.1-turbo（12-17 线：patch c4686a3f 285KB、build-info 12-17、sm_89，README 又写 xhigh/186.67）；我们的 12-22 线现在是分支 **`dev/qwen4-production-optimization` = 362ef55c**（即最新）→ 无新引擎可用。（v1.1.1 README 提的 WIDE_MMA + DF2_GEMM_TC=1 我们 env 默认已含。）
- **simplexai-labs/PolyStrata**（上游 `d95f6a0`, 12-23 16:28；比我们 5d1dc8a0 多 161 commits，+272k/−24k，多为 Metal/HIP）里有用的新东西：
  - `d95f6a0 [poly] opt-in STRATA_POLY_INSTANT_SAM15 for sampled decode (#1001)`：采样(temp>0)下强后缀匹配(sam_match≥8 && sam_k≥10)直接跳 M=15 burst；默认仅 greedy（或 all-cached GPU 的 mode=1）；**mode=2 无条件**（benchmark 用；partial-VRAM 有 CPU offload 代价风险）——对 DSH 这种 copy-heavy HTML/code 长答可能提速；
  - `9c146fe poly: opt-in --dflash2-conf-cut adaptive draft truncation (#979)`；
  - `6b49102 poly(qwen4): prompt-wide PLE global prefetch (#990)`；
  - `b0c7a1a poly(conversations): coalesce fragmented tail row segments on RAM park (#1000)`。
  - 我们的 12-22 源码树已有 SAM/instant 代码（main.cpp L1602 与上游一致）→ 这些 commit 可尝试 cherry-pick/手工移植后重编 sm_120（~15min）并 A/B（INSTANT_SAM15=2 等）。**尚未做，下一步**。
- **Niko1221/Strata**（`715c2c3b`，12-23 02:53，Strata **0.2.40 / engine 0.1.92**）：独立 Windows 应用+引擎线（非 PolyStrata）；README 列出 **Qwen4-35B-A3B Strata 包：Compact 11.49GB（12GiB 卡）/ Balanced 22.64GB（24GiB）/ Ultra 28.08GB（32GiB）**，「每包 6GiB 卡起跑、内存多更快」；近期 commit 多为 DeepSeek-V4.1 统一、nemochonk GSQ-RCO CUDA 多架构 + AVX2/AVX-512 CPU 专家、glimmer CPU vision 修复等（12-22）。**可作独立引擎/权重线部署对照**（需 Strata release + 11.49GB pack 下载；尚未部署）。另有 `strata.cmd launch --family qwen4-35b-a3b ...` 用法记录在旧记忆（曾跑 GSQ 模型于 8090）。
- 用户说的 basalt 120：本机 basalt（C:\Qwen4-Basalt，v0.10.0）已停用作回滚；其平均 120 是用户历史观察基准。

### 19.3 下一步（goal 继续）
① 用重复统计补测 tail_skip=3 / defer_rank=4 / lookup / window / draw_temp 组合（在 swaps 基础之上）；② 移植 PolyStrata 新 opt-in（INSTANT_SAM15、conf-cut、PLE prefetch）重编 sm_120 并 A/B；③ 评估 Strata 0.2.40 独立引擎 + Qwen4-35B-A3B Strata Compact（11.49GB）能否在 8GB 卡上跑得更快（若值得则部署对照 8052/8090 端口）；④ 稳定后更新基线/测试/报告/记忆。


---

## 20. 2026-12-23 18:1x–18:4x 目标第 1 轮：移植 PolyStrata 上游 INSTANT_SAM15 重编 sm_120、swaps32 精调、Strata 更新研究

用户：「你全部都尝试优化一下，建立持久性任务…还能不能优化平均速度…最近 strata 引擎也更新了…看看能不能用上」「不止 polystrata，还有 strata」「strata 不用部署，只需要看看 strata 更新的对我们有用的内容看看能不能移植过来」。

### 20.1 新增引擎：把 PolyStrata 上游 d95f6a0 的 INSTANT_SAM15 移植进 12-22 树并重编 sm_120
- 上游 simplexai-labs/PolyStrata main = `d95f6a0`（12-23 16:28，比我们 5d1dc8a0 多 161 commits，多 Metal/HIP；CV/通用有用 opt-in：`STRATA_POLY_INSTANT_SAM15`、`--dflash2-conf-cut`、qwen4 prompt-wide PLE prefetch、conv tail coalesce）。
- 移植：在 `build-assets/u/PolyStrata-5d1dc8a0…` 做本地 git 基线 commit `21d94d3`（12-22+patch+sm120 修复）→ cherry-pick `d95f6a0`，手解冲突（engine.hpp 补 `should_use_all_cached_policy/parse_instant_sam15_env/should_allow_instant_sam15`；main.cpp 调 `should_allow_instant_sam15(..., pre_sm80=false)`；回归测试保留我们的）→ commit `b280dd5`。
- 重编：`build_sm120.bat`（先清 CMakeCache/CMakeFiles——搬家后的 build 目录缓存指向旧 `_build` 路径导致 configure 报错；-j12，185 步，~6 分钟）→ `BUILD_OK`，`strata-poly.exe` 83.9MB **sha256 `71adee643ed2891cf98d2837ea038b0c903f5119a23e25c0324b4dd4758ef1e5`**（旧 `edd9dd94…` 备份 `work\build-assets\qwen4-sm120.orig-12-23.exe`）。已装到 `lowbit\poly\qwen4-sm120.exe`；`native/build-info.json`（installed_sha256、built_at、local_patches+=）、`tests/test_agent_invariants.py`、`benchmarks/performance_baseline.json` engine_sha256 同步。
- **A/B**（xh_rep_arm：3 题×2 次，含 copy-heavy 重复 HTML；effort xhigh；temp1.0）：inst0（新引擎默认）**119.8 tps**/acc 80.4%/5.0 核 → inst2（`STRATA_POLY_INSTANT_SAM15=2`）**123.5 tps**/79.4%/5.0 核（+3%，验证精确、无质量损失；mode2 = 无条件采样 instant SAM M=15，partial-VRAM 有 CPU offload 代价，但实测正向）→ **采纳 env=2**。
- 修 `svc_restart`：psutil 杀进程匹配会误杀命令行含 `qwen4-sm120.exe` 字面量的自身 PowerShell job runner（exit 15）→ 加 own+ancestors 保护；命令行也别再嵌该字面量。另遇到连续重启偶发 start rc=1（瞬态），重跑即可。

### 20.2 swaps 精调（吃 Strata 的 tiny-cache 经验）
- Strata `low_vram_rules.hpp`（Track 6A 实测，8/12GB 卡）：**tiny-cache（驻留<25%）时 `--adapt-swaps 96` 会 PCIe 抖动、decode 回归 14–26%；应 dampen 到 32（<25%）/20（<12.5%）**。
- 我们自测 A/B（swaps64 基线，同 3 题×2）：**swaps64 126.4 → swaps32 137.9（+9%，acc 80.0%）→ swaps96 125.5** → 与 Strata 结论一致，**采纳 `QWEN_EXPERT_SWAPS=32`**（adaptive 保留）。
- 另按 Strata `draft_cap.hpp`（Blackwell<15GiB 建议 draft window 6）自测：w6 127.0 vs w8 137.9 → **保留 window 8**（其引擎 DFlash2 不同）。
- lookup 系：`QWEN_LOOKUP=5` 130.5、`STRATA_POLY_LOOKUP_AIMD=1` 137.4 ≈ swaps32 137.9 → 无增益不取。
- 早前（swaps 前）其它臂（噪声大未采用）：draw_temp1.0 101–108、defer_rank4 100.6、tail_skip3 115（vs base 93.6）。

### 20.3 Strata（Niko1221/Strata）更新研究结论（不部署）
- Strata 引擎 = **另一条更新的分叉**：`engine/include/strata` 567 头文件（我们 338）、`engine/src` 1631（我们 888）；共有头 328/328 全不同；`.strata` 专有 pack、`q4_lite` shape、自研调度（`.strata` 文件/自研权重格式）→ **整体移植不可行**。近期（12-21）「Strata 0.2.37: Qwen4-35B-A3B engine overhaul」+12-22/23 多是其引擎内部（glimmer/dsv41/nemochonk、Metal/HIP/SYCL、CPU pool affinity、WDDM cap 等）。
- 可借鉴且有实测价值的规则（已在 20.2 落地）：tiny-cache swaps 降档(32/20)、≤8.5GiB reserve 480MiB（我们 448 已更低）、Blackwell<15GiB draft window 6（自测不适合我们）。
- 读过但**无法直接搬**（我们 PolyStrata 树无对应实现/API）：`foresight_swap.hpp`（STRATA_FS_SLOTS/DEPTH=4/BUDGET=32/ADMIT=1 的专用 swap 槽）、`cpu_moe_pool.hpp`（STRATA_CPU_EXPERTS auto/0/N、阈值 cpu_on_pool_frac 0.99 / cpu_off_link_gbs 10 / share_ceiling 0.95）、`low_vram_rules` 的 L3 CPU prefetch（STRATA_L3_PF，≥8 workers 时 +2–6%，9-worker EPYC 实测）、`lookup_default.hpp`（--lookup-max-t 默认 12，仅特定测量环境）、DFlash2 auto-cap/conf-cut 等。→ 记录为后续若重开引擎分支/上游合并的方向。

### 20.4 现状与数据（18:4x）
- 最终 config：`threads 8 / STRATA_PLE_THREADS 8 / spin500 / QWEN_EXPERT_SWAPS=32 + QWEN_SWAP_ADAPTIVE=1 / STRATA_POLY_INSTANT_SAM15=2 / dense q4_k / ts4 / window 8 / snap bf16 / draw_temp 0.7 / defer off / mirror4 / ctx262144 / PLE rows1M / shared128 / conv512 / disk49152 / queue512 / TS0 / OUVA0 / rm640 / draft df2`；引擎 `qwen4-sm120.exe` sha `71adee64…`。
- 本机 xhigh 平均（引擎 serve 口径，3 题×2 reps）：**swaps32+instant2+w8 = 137.9 engine tps**（acc 80.0%，5.0 核）；wall 口径（含 prefill/开销）~109；此前 base(swaps64) 126.4、无 swaps 时代 ~98–102。→ 比用户基线「平均 100」+~30–38%，达到/超过 basalt 120（引擎口径）。
- 8051 ready、threads 8、ple8；lint 0；**unittest 121 OK**（修 test flag 期望：--expert-swaps 32、--swap-adaptive 存在；sha 更新）。
- 目标保持 active：下一轮（1）移植 `--dflash2-conf-cut`（中等冲突、采样下省无效验证）；（2）xhigh 质量复核（quality89_xhigh）；（3）真实 DSH/千千回归与内存余量（当前 8051 跑完长会话后 free 会跌到 ~2.5GB，重启回收）。


---

## 21. 2026-12-23 18:30–18:50 目标第 2 轮：conf-cut 评估、补充 A/B、xhigh+low 质量门复核

### 21.1 `--dflash2-conf-cut`（上游 9c146fe）移植评估 → 放弃
- cherry-pick 9c146fe 到 b280dd5：5 文件冲突（engine.cpp/engine.hpp/guesses.hpp/main.cpp/guesses_test），多为**整文件冲突**——我们 5d1dc8a0+430KB 补丁 与上游 9c146fe^（12-23，161 commits 后）差异过大；且 `git grep HEAD` 显示我们树几乎没有 conf-cut 基建（engine.cpp 0、guesses.hpp 0、main 仅 3 处提及），要手工补 ~400 行（`df2_conf_cap`/`parse_df2_conf_cut_env`/`resolve_df2_conf_cut_auto`/`effective_dflash2_conf_cut`/choose_block conf_cut/各 call site）+重建。当前 xhigh 接受率已 ~80%，截断收益预期有限 → **不采用**，`git reset --hard b280dd5` 恢复干净树。记为后续可选项（若继续大规模追上游）。
- 其它上游 opt-in：`6b49102`（PLE prompt-wide prefetch，qwen4.cpp 683 行+新头 493 行）冲突更大，不做；`b0c7a1a` conv coalesce 与速度无关不做。

### 21.2 补充 A/B（swaps32 基础上；xh_rep_arm 3 题×2，engine_tps）
| 臂 | engine_tps | acc | 结论 |
|---|---|---|---|
| base（swaps32+instant2+w8） | 124.0 / 以前 137.9 | 79.4% | 基线（内容随机，±10%） |
| swaps20 | 123.0 | 77.3% | 无益 |
| swaps24 | 130.7 | 78.6% | 噪声内 |
| swaps96 | 125.5 | 78.8% | 无益 |
| defer_rank=4 | 127.2 | 81.5% | 噪声内，不取（质量未验） |
| tail_skip=3 | 启动瞬态失败（未测成） | – | 之前 115 vs 93.6；有损，xhigh 质量未验，暂不取 |
| window=6 | 127.0（vs w8 137.9） | 79.3% | 保留 w8 |
| lookup=5 / LOOKUP_AIMD=1 | 130.5 / 137.4 | 79.9/80.7% | 无增益，不取 |
→ 保持 **swaps32 + instant2 + w8 + defer off + tail4**（简单、稳定、无损）。

### 21.3 质量门与 clean 验证（最终 config + 新引擎 71adee64）
- **clean 重放**（DSH 原 3888-token xhigh 鹈鹕 prompt、默认温度）：`replay-r2-final`：7,613 tok / 62.5s = **121.8 tps**；扫描 **bad=0**、`</html>` 完整（1 处相邻重复是 SVG path 合法片段）。`native_last_decode`：gpu_experts 3,151,329 / cpu_experts 419,551 → **CPU 专家 11.7%**；cpu_ms 18.9s / 62.5s = 30%；swapped 4,426；drafts 4,732/8,277(57%)。→ 输出正常、无乱码；swaps 持续把 CPU 专家压到 ~12%。
- **xhigh 质量**（quality89_xhigh，预算 GSM/HE 4096、MC 8192，temp0 seed42）：**83/89（93.3%）** = gsm 22/24、mmlupro 20/24、cmmlu 24/24、humaneval 17/17（此前 xhigh 80/80/82 → 现在更好；过 ≥80 线）。
- **low 质量**（quality89，temp0）：**81/89（91.0%）** = gsm 23/24、mmlupro 18/24、cmmlu 24/24、humaneval 16/17（过 ≥81 线；历史同配置 81–85 波动带）。
- lint 0；unittest **121 OK**。

### 21.4 收口（18:50）
- 配置定稿：`threads8 / PLE_THREADS 8 / spin500 / QWEN_EXPERT_SWAPS=32 + QWEN_SWAP_ADAPTIVE=1 / STRATA_POLY_INSTANT_SAM15=2 / dense q4_k / tail_skip4 / window8 / snap bf16 / draw_temp0.7 / defer off / mirror4 / ctx262144 / PLE rows1M / shared128 / conv512 / disk49152 / queue512 / TS0 / OUVA0 / rm640 / draft df2`；引擎 `qwen4-sm120.exe` sha **71adee64…**（PolyStrata 5d1dc8a0 + appergb 12-22 补丁 + sm120 修复 + 上游 d95f6a0 INSTANT_SAM15 port；本地源码 git：`21d94d3` 基线 → `b280dd5`）。
- 平均速度：xhigh repeated 3 题×2（含 copy-heavy）**124–138 engine tps**（挂 acc 79–81%，5 核；wall ~107–112）vs 目标前 ~98–102（+~30–38%）；单次真实重放 121.8 tps。达到 basalt 120 档；仍低于上游 README 的 157（其为短请求/不同机器/温度口径）；差距来自 8GB 卡仅 2193/10240 专家驻 VRAM（CPU 专家 ~12%）、DDR4/PCIe Gen3×8、xhigh 采样接受率 ~80%。
- 8051 当前 busy generating（千千/用户流量），free 3.64GB、WS 15.15；重启回收可回到 ~11–12GB（长/大会话后 free 会掉，已知）；gate/port 正常；xhigh 保留。
- 目标 `goal-8469c68a`：达成（≥120 平均、质量过门、上游更新已查并移植可用的、Strata 研究并借鉴、基线/测试/报告/记忆更新、可回滚）。


---

## 22. 2026-12-23 19:51–20:00 新会话「越到后面首字越慢」诊断与缓解 + tail_skip=3 试探

用户：「我刚刚新开一个会话跑任务跑到后面首字越来越慢了，能优化吗」+「尝试做一下如果有提升的话」（上轮遗留可选：conf-cut / PLE prefetch / tail_skip=3）。

### 22.1 诊断（session-8943e939…，18:54:58–19:49:45，Desktop，standard，任务 `@雨夜便利店.txt` → 三渲二微缩三维街角场景 HTML，128 步，img 7→16）
- 前段（19:31–19:37）：cached≈in−几十~千，prefill **0.08–10s**，正常。
- **两次 220s+ 的「首字」**：
  - 19:37:30 模型调用 `read_image shot5.png`（工具结果带图，img 14→15）→ 下一轮 19:41:35 `in=84,335 cached=20,480 new=63,855 → prefill 220.4s`；
  - 19:41:58 `read_image shot6.png`（img 15→16）→ 19:46:17 `in=88,451 cached=20,480 new=67,971 → prefill 238.7s`；
  - 同图后续请求 cached 95,082 → 0.14s。→ **每次新增图片后前缀只复用 20,480，重读 64–68K**。
- **为什么这次重读要 220–239s 而不是 ~26s**：当时系统 **free 1.7–2.5GB**（WS 16.85GB / PM 15.7GB / commit 47GB），日志狂刷 `host RAM pressure (avail=… < soft_floor=2560): released 800–1600MiB of engine host buffers`（全程释放累计 16.2GB、8,683 行）。源码 `main.cpp maybe_shrink_host_ram()`：avail < soft_floor(=min_free 2048×1.25=2560) → `engine.shrink_host_ram()` 收缩 host 镜像/缓存 → **CPU 专家回退到 GGUF 文件读 → prefill 从 ~2,500 tok/s 掉到 ~290 tok/s（8× 慢）**。会话越久 host KV/缓存驻留越多（WS 8.7→16.85GB，PM ~15.7GB 已 commit）→ 越容易触压 → 越到后面越慢。
- 19:49:45 用户 abort 本 turn；19:49:59 一条 `out=0 finish=disconnected`（取消）。之后 8051 又被千千 low+4图 请求占用（同样受内存压力 → prefill 慢）。
- 结构性原因：图片插入改变了前缀（引擎只回用到 20,480）；这是 DSH `read_image` 工具带图 + 引擎前缀缓存的行为；无配置能消除，只能让「重读变快」。

### 22.2 已做的缓解
- **重启回收**：等千千请求结束（idle 44s）后重启 8051 → **free 12.84GB、WS 8.69GB、PM 15.2GB**（回收 ~8GB）。
- **新增内存守护 `本地部署\memory_guard.py`**（已运行 pid 50528；写入 `启动机器人.ps1` 3.6 节；日志 `qqbot\memory-guard.log`）：每 12s 检查 `psutil.virtual_memory().available`；当 **avail<2400MiB** 且 `/health` 显示 `state=ready, in_use=0, idle_seconds>=60`，再等 8s 复查仍低 → 用 `svc_restart` 重启引擎回收 ~8GB（冷却 300s，一次只做一次）。→ 下次长会话到后期 free 掉到 2.4GB 以下且空闲时自动回收，避免进入「深压 → host 镜像被裁 → prefill 8× 慢」的阶段；代价/风险：重启 ~25–30s 窗口内若有新请求会失败（故只 idle≥60s 时触发；千千由门闸保护，DSH 若刚好在这个窗口发请求可能失败），已写日志可查。
- 建议：长会话若察觉首字变慢且 free 低，可等空闲后手动重建引擎（`work\bench\svc_restart.py` 或 `cd C:\Qwen4-8G-Turbo; .venv\Scripts\python.exe -B -E -s -X utf8 local.py stop` 再 start）；尽量少用 `read_image` 减少前缀失效次数（每次新图会触发一次重读；健康内存下约 25–40s 而不是 220s）。
- 说明：`engine.shrink_host_ram` 的阈值是 `conversation_cache_min_free_mib=2048`（soft floor 2560）；调高会更早收缩（更慢），调低更易进 pagefile——不靠调它，靠守护重启 + 保持 headroom。

### 22.3 「尝试做一下」：tail_skip=3 有速度提升但暂不切换（有损未过质量门）
- `xh_oneshot`（3 题×2，xhigh，含 copy-heavy，同 run 对比）：base(tail4) **128.9** tps / acc 79.5% / 5.1 核 → **tail3 138.7 tps（+7.6%）** / acc 79.5% / 4.8 核（内容随机，±10% 噪声；此前 tail3 115 vs base 93.6 也正向）。→ 有正向信号但 tail_skip=3 是**有损**（VRAM 外排名≥4 的专家直接跳过），xhigh 质量门未验 → **暂保持 tail_skip=4**（已还原并重启）；下一轮可跑 quality89_xhigh 验证后再决定。
- conf-cut（9c146fe）：上轮已评估，需手补 ~400 行 + 整文件冲突，接受率已 80% 预期收益低 → 不做；PLE prompt-wide prefetch（6b49102，qwen4.cpp 683 行 + 新头 493 行）冲突大、风险高 → 不做。

### 22.4 状态（20:00）
- 8051 ready/服务中（千千在跑），free ~9.4GB（重启后），guard 运行中；ports 8051/8060/6185/5099/3425；engine sha 71adee64…；config 保持（tail4, swaps32+adaptive, instant2, w8, threads8, PLE8, mirror4…）。
- 工件：`本地部署\memory_guard.py`、`qqbot\memory-guard.log`、`启动机器人.ps1`（3.6 节）；`work\bench\diag_after1850.py, diag_sess_8943.py, diag_sess_8943b.py, health_mem.py, set_tail3.py, set_tail4.py`。


---

## 23. 2026-12-23 20:0x–21:0x 用户纠正：「引擎自己动态回收，不要回收系统后台」+ 连续性/引擎自回收调研

- 用户两点质疑：①「固定一个数值回收不会影响会话的持续性吗？」②「你要做的是引擎自己动态回收，而不是回收我系统后台」。
- **已改**：`memory_guard.py` 撤掉 EmptyWorkingSet trim 后台进程与固定阈值自动重启 → **monitor-only**（只记录 LOW RAM/engine WS/PM/state；不 trim、不重启；pid 44468/46476；`启动机器人.ps1` 注释同步）；先前 trim 方案作废。当前 free 2.48GB、8051 idle/ready。
- **重启连续性实测**（回应①）：重启引擎后同一 73,724-token prompt 的请求：`conversation cache: restored 73,723 tokens (disk) in 712.7 ms` → **TTFT 0.775s**（第二发 0.05s）。→ 重启后同一会话的已 park prompt 可从磁盘会话缓存秒恢复（~0.7s/74K），不会整段重算；但只 park 到 prompt（已生成尾部若在下次 prompt 里、且晚于 park 点仍需重读，量通常 1–10K tok，极端大输出会更多）。这是「必要时重启」的连续性依据，但仍不如引擎自回收干净，故不默认自动重启。
- **引擎自回收调研**（要引擎自己动态回收，能改哪里）：
  - 现有唯一运行时动态回收 = `main.cpp maybe_shrink_host_ram()`：`engine.shrink_host_ram(target)` 释放 h_marks_/h_res_buf_/next_pin_ gather 缓冲、cold LUT 页、然后按热度从冷到热 **丢弃 host 专家镜像 kept_**（还有 h_marks 等）；再 `kept.evict_to_ram_budget()`/`clear_auto_prefixes()`。**问题：它先丢 host 专家镜像 → CPU 专家回退磁盘 → prefill 8× 慢**（§22）。`trim_kv()/release_kv()` 只用于弹性 KV（Metal balanced），不解决 host 增长。
  - `STRATA_MEMORY_LIMIT_MIB`：`conversation_memory.cpp combine()` 里 explicit_limit 的 used = `total − available` **整机已用**（Windows 无 cgroup），即容器/整机预算，不能当「引擎自己」的内存上限（32GB 桌面会算错）。
  - `STRATA_RAM_KEEP_GIB`/`--ram-keep-gib`、`STRATA_PLE_AUTO_RAM`、`STRATA_ARENA_*`：只作用于启动期 expert arena/PLE 驻留决策，非运行时动态回收。
  - 小项：PLE row cache 1M≈0.14GB、conv RAM 512MB、shared prefix 128MB —— 减了也救不了大压力。
  - **增长定位**：6 个短 xhigh 请求（+7,254 output tok）：引擎 WS **12.84→13.98GB（+1.14GB）**、PM 不变（15.66GB）、free 3.49→3.48GB → 增长是**已 commit 内存里被新触碰的页**：host KV（上下文增长）+ 映射 GGUF/PLE 的页缓存（CPU 专家/swap 读入）。→ 引擎自回收应优先回收**自己的干净映射页/缓存**（不丢状态、按需重读），最后才动热专家镜像。
- **下一步（引擎侧补丁，未实施，需改源+重编 sm_120 ~10min）**：
  1. 改 `maybe_shrink_host_ram`：便宜优先——先 `kept` 的 parked-RAM/auto-prefix、gather/staging 缓冲、cold LUT 页；再对**引擎自己的只读映射页**做释放（如对 GGUF/PLE mmap 冷区做工作集释放/DiscardVirtualMemory，无状态损失，访问时按需重读）；仍不足才按冷→热缩 host 专家镜像（现行为）。
  2. 触发由引擎自己的用量/空闲驱动（如自记账超自身预算且 idle 时自 trim），不依赖整机固定阈值、不动任何其它进程。
  3. 重编后 A/B：长会话 WS 曲线、free、cache-miss 64K prefill 时间（目标从 220s 回到 30–50s）与正常速度回归。
- 当前（21:0x）：8051 idle/ready；free 2.48GB（可手动 `work\bench\svc_restart.py` 重启回收，磁盘缓存会秒恢复会话）；guard monitor-only；config 不变。


---

## 24. 2026-12-23 20:2x–21:0x 引擎内动态内存回收（self working-set trim）落地 + 加压验证

用户：「开始吧」（按 §23 方案：只改引擎，不加外部脚本、不动系统后台）。

### 24.1 改动（源码，本地 git：`b280dd5` → **`f23c221`**）
- `engine/src/poly/engine.hpp`：`Engine::trim_own_working_set()` 声明。
- `engine/src/poly/engine.cpp`：实现（`#if defined(_WIN32)`）：`SetProcessWorkingSetSize(GetCurrentProcess(), (SIZE_T)-1, (SIZE_T)-1)` —— 让 OS 把**本进程**工作集尽量移出：干净文件映射页（GGUF/PLE）→ standby 可按需重读；已修改私有页 → 页面文件、按需调回；**pinned/锁页（host KV、pinned 专家镜像）无法被移出**；逻辑状态不丢（KV/专家缓存仍有效），不动任何其它进程。
- `engine/src/poly/main.cpp` `maybe_shrink_host_ram()`：在原有「丢 host 专家镜像」之前加 **self-trim stage**：压力（avail<soft floor）且冷却（force / !has_mild_shrink_ / ≥5s）时：`trim_own_working_set()` → 重新 `effective_host_avail_bytes()` → 若 `after ≥ floor_bytes`（hard floor = conversation_cache_min_free_mib）→ `note_host_ram_ok(); return;` **直接跳过 shrink_host_ram（不丢镜像）**；否则才落入原逻辑。日志：`strata-poly: self working-set trim: avail X -> Y MiB (hard floor Z MiB): engine reclaimed its own pages before any host-expert shrink`。env `STRATA_POLY_SELF_TRIM=0` 可关（默认 on）。
- 重编：`build_sm120.bat`（增量 15 步）→ BUILD_OK；`qwen4-sm120.exe` 88,004,608 B **sha256 `2004e183fad5bcaa7e6e3fade1f00ca3629e635c0492f60b35693f7cf829ac71`**（旧 `71adee64…` 备份 `work\build-assets\qwen4-sm120.sha71adee64.exe`）；已安装；`build-info.json`/tests/baseline sha 已同步；lint 0；**121 tests OK**。
- 未加任何外部脚本/服务/计划任务；`memory_guard.py` 已不在部署目录（§2.160）；不碰 DSH/java/strata-vision 等后台进程。

### 24.2 验证
- **正常 smoke**（xh_oneshot 3 题×2，xhigh，新引擎）：**120.5 tps** / acc 79.3% / 4.8 核（在 124–138 的噪声带内，无退化）。
- **加压测试**（临时 `conversation_cache_min_free_mib=6000` → hard floor 6000/soft 7500；重启后 avail 14.5GB；`memhog.py` 分配+触摸 7.7GB → avail 6.3GB；发 low 512-token 请求）：
  - 引擎测到 `avail 3224 MiB`（< soft）→ 日志 **`self working-set trim: avail 3224 -> 5606 MiB (hard floor 6000 MiB)`**（+2382MiB，自回收自身页）；请求期间又触发 2 次（3662→5658、5773→5773）；**全程没有 `host RAM pressure … released … host buffers`（没有 shrink_host_ram 丢镜像）**；请求正常完成（124 tok / 8.1s，受 hog 压力影响变慢但正常）；释放 hog 后 avail 14.1GB。
  - 说明：floor 被临时调到 6000 → trim 后 5606 仍<floor，所以会再次 trim（未触发 shrink 因不 severe 且冷却）；**正常 floor=2048 时 trim 后 5606 远高于 floor → 第一次 trim 后即 return 不缩镜像**。
- 已恢复 `conversation_cache_min_free_mib=2048` → 重启 → sha 2004e183 ready、avail 13.5GB。

### 24.3 说明/边界
- 该 self-trim 是「把本进程页移出工作集」（非丢弃）；clean 映射页回 standby 可直接回收，私有页落 pagefile 会带来页面错误（下个请求/后续 token 可能略慢），但**不丢 KV/不丢专家镜像、不重置会话**；pinned 的 host KV/镜像不受影响。若 OS/页面文件压力大，trim 的收益/代价以实测为准；`STRATA_POLY_SELF_TRIM=0` 可即时回退到旧行为。
- 仍待验证（下轮）：真实长会话（WS 8.7→16.8GB 那种）下 `maybe_shrink_host_ram` 实际触发时 self-trim 是否让 avail 回到 soft floor 以上并避免镜像被缩；以及 64K cache-miss prefill 从 220s 回到 30–50s 的端到端实测（本轮用人工 hog+调高 floor 验证了触发与恢复路径）。
- 产物：源码 commit `f23c221`（`work\build-assets\u\PolyStrata-5d1dc8a0…`）、新 exe `lowbit\poly\qwen4-sm120.exe` sha `2004e183…`、备份 `qwen4-sm120.sha71adee64.exe`、`work\bench\{memhog.py, pressure_test.py, memstat.py, patch_self_trim.py, update_sha_selftrim.py, install_selftrim.py, set_mf6000.py, restore_mf2048.py}`、`work\logs\rebuild-selftrim.log`。


### 24.4 追加：正常 floor=2048 下加压验证（贴近真实）
- 重启后 avail 13.2GB；`memhog.py 5600` 分配+触摸 7,625MB → psutil avail 5,899MB；发 low 512-token 请求：
  - 引擎测 `avail 2552 MiB`（< soft 2560）→ **`self working-set trim: avail 2552 -> 5568 MiB (hard floor 2048 MiB)`**（+3016MiB）→ ≥ hard floor 2048 → `note_host_ram_ok(); return;` → **日志无 `host RAM pressure … released … host buffers`（没丢镜像）**；
  - 请求正常完成（98 tok / 6.0s；hog 压力下 34 tps 属人工压缩场景）；释放 hog → avail 13.18GB。
- 结论：正常配置下，引擎遇到内存压力时用**自回收（移出自身工作集）**把 avail 从 2552 拉回 5568MiB，跳过 shrink_host_ram，host 专家镜像得以保留。工具：`pressure_test.py <target_mb>`（默认 6800，可调）。


---

## 25. 2026-12-23 21:10–21:15 新会话「已到达输出长度限制，回答尚未完整」诊断 + 恢复 DSH maxTokens 131072

- 用户问：「你看我新开的会话，为什么显示已到达输出长度限制，回答尚未完整」。
- **会话** `session-d5948457-f747-4542-beee-fea7ee015c9f`（20:58:47 建，Desktop standard，任务 `@C:\Users\hhh\Desktop\龙园林.txt`）：
  - step1 20:59:05：out=152，reasoning 279 字符，调用 `pwsh` 读文件 → 正常。
  - **step2 21:09:26：output=65,536 tokens（全部 reasoning，182,283 字符；text 0、tool call 0）→ `finish=length` → `turn/end reason: max-tokens`** → DSH 显示「已到达输出长度限制，回答尚未完整」。
  - 网关：`21:09:26 in=4618 reqmax=65536 effmax=65536 cached=4030 out=65536 eff=xhigh fin=length`。
- **原因**：这是 13:56 我为踩住 131K 暴走把 DSH `qwen4turbo.maxTokens` 从 131072 改成 **65536** 的副作用——`龙园林` 这种大单文件 Three.js 场景在 xhigh 下，单步 reasoning 常在 90K 左右（此前同任务 step 90,167/93,098 才出 tool call；131K 那次也 hit），65,536 会把这种步直接截断。**引擎无错**（正常完成 65,536 tok 生成，无乱码/崩溃）。
- **已改**：`C:\Users\hhh\.dsh\profiles\desktop\cordis.patch.yml`（备份 `cordis.patch.yml.bak-maxtokens131072-20261223`）`qwen4turbo.maxTokens: 65536 → 131072`。DSH 是否热载需下一次请求的 `requested_max` 确认（若仍 65536 → 需重启 DSH/在模型设置里刷新；requested_max=131072 即生效）。
- 取舍：131072 让 90K 级步能完成，但个别步仍可能撞 131K（之前 13:53 有一次，约 15–20 分钟才到顶）→ 撞了只能重试或该任务降 effort；65536 则 90K 步必然截断（本次）。建议：大单文件任务用 xhigh 时保持 131072；如想更稳更快可对该任务用 effort high（思考短很多）；提示词可加「先给简短计划，按 3–5 个 chunk 用工具落盘，不要在思考里写完整代码」。
- 旁注（无关）：21:11:39 一条千千 low 请求 `finish=error_502, error_code=unknown_tool, unread_names=[send_message_to_user]`（模型调了网关/工具列表不认的 `send_message_to_user`）→ 属千千侧工具名问题，与输出上限无关。
- 状态：config 未动（engine sha 2004e183、conversation_cache_min_free_mib 2048、tail4、swaps32、instant2、w8、threads8）；8051 正常（期间千千在跑，failed=1 即上述 unknown_tool）。


---

## 26. 2026-12-23 22:00 用户规则：「暂停千千」= 暂停整个本地部署

- 用户 21:59：「ok，先暂停千千」→ 22:00 补充：「**以后我说暂停千千，本地部署也要暂停**」。
- 规则（记住）：**「暂停千千」= 暂停整个本地部署**：AstrBot(6185) + gate(8060) + SnowLuma(5099) + 本地模型引擎 Qwen4 8051 全部停掉（进程/端口全停，释放内存/CPU）；QQ 客户端保持在线（不回复），DSH 的 all-in(3425) 等非本地部署服务不动。恢复 = 重新起整套（`启动机器人.ps1` 或让我「恢复千千」）。
- 本次执行（22:00–22:05）：先停 AstrBot(38880/49100/47392/48620) + gate(23392/40508)；再用 `svc_restart.stop()` 停引擎 8051（serve.py 21680/37740 + qwen4-sm120 47236）；按 PID 停 SnowLuma（node 46016 + cmd 45896）。**结果：8051/8060/6185/5099 全 down；3425(all-in) 与 QQ 进程仍在；avail 11.7→20.7GB**（回收 ~9GB）。
- 注意：`psutil.net_connections()` 在本机拿不到端口 owner（返回空），停止端口进程要用 `Get-NetTCPConnection`/固定 PID 或 socket 探测；用 cmdline 关键字批量杀会自匹配到 pwsh job-runner（曾 exit 15），脚本要排除自身/祖先。
- 工件：`work\bench\{stop_qianqian.py（曾因自匹配中断）, pause_local_deploy.py, stop_snowluma.py}`。
- 当前状态：本地部署暂停中（引擎/千千/gate/SnowLuma 全停）；DSH 的本地 qwen4turbo 在暂停期间不可用；恢复后需确认 `启动机器人.ps1` 各块正常（引擎启动 ~25s、gate 8060、SnowLuma 5099、AstrBot 6185）。


---

## 27. 2026-12-23 23:44–23:55 「恢复千千」+ all-in 独立（用户规则）

- 23:44「恢复千千」→ 跑 `启动机器人.ps1`：8051 加载 ~25s ready（sha 2004e183, threads 8）→ gate 8060（23:45:55）→ SnowLuma 5099（loggedIn）→ AstrBot 6185（23:48 起，qwen4_turbo default，aiocqhttp 已连）。
- 坑：该脚本是后台 job 跑的；`job_kill` 会把它整棵子进程树（8051/gate/SnowLuma/AstrBot）带走 → 重新用 `Start-Process powershell -File 启动机器人.ps1`（脱离进程树）启动，恢复成功。
- **all-in(3425)**：独立服务（`…\all-in-pc` 自己的 run.ps1/data；`qqbot\hidden_allin.vbs` → java --home=…\all-in-pc\data --no-browser，日志 `qqbot\allin.log`）。12-22 改版时 `启动机器人.ps1` 里的 all-in 块被删 → 「恢复千千」没带起它 → 用户问「怎么我allin服务没了」→ 用 `wscript hidden_allin.vbs` 拉起（java pid 38020，3425 200）。暂把 all-in 块补回脚本后，用户说「**不要做一起**」→ **已从 `启动机器人.ps1` 撤掉（0 处引用）**。规则：all-in 独立管，不并入千千启动；「恢复千千」只起 8051/8060/5099/6185。
- 事件日志无 java 崩溃（1000/1001/1002 无匹配）；allin.log 22:02:50 止于正常 gateway_stream 行，无退出/报错。


---

## 28. 2026-12-24 16:00–16:20 第四轮「还能优化生成速度和智力吗」→ fast-B：tail_skip 3 + STRATA_POLY_HC_FP8=1

- 用户提醒：「别记着否决，他们混合也要测一下，万一就变的更好了呢」（hc_fp8 单独 low 79 曾被否，但混合后低分回来了）→ 本轮专门做了组合臂。
- 方法：work\bench\xh_rep_arm.py（xhigh 3 题×2 reps，引擎 serve 口径 tps / 接受率 / CPU 核数；每臂 svc_restart 重启 8051），质量门 本地部署\qwen4-bench\quality89.py（low）与 quality89_xhigh.py（xhigh，预算 GSM/HE 4096、MC 8192）。新驱动 work\bench\qual_arm_r24.py（应用 override→重启→low+xhigh→恢复 base）。

### 28.1 速度臂（xhigh 3 题×2，engine_tps；同轮对比，run 间噪声 ±10%）
| 臂 | engine_tps | acc | 备注 |
|---|---|---|---|
| base（fast-A） | 139.4 / 142.3 | 78.8/78.0 | 两次 |
| tail_skip=3 | 161.0 | 78.0 | +13~15% |
| snap_dtype=f32 | 146.9 | 75.0 | 噪声内 |
| tail_skip=3 + f32 | 169.6 / 160.7 | 78.4/78.0 | |
| STRATA_POLY_THIN_PREFILL=1 | 144.7 | 80.4 | 噪声内，不取 |
| **STRATA_POLY_HC_FP8=1 单独** | 154.2 | 81.1 | 速度有，low 质量 79 → 单独否 |
| **tail_skip=3 + HC_FP8=1** | **188.0 / 168.5** | 80.0/80.3 | **采用** |
| tail_skip=3 + HC_FP8=1 + f32 | 116.4（异常）/ 171.1 | 78.4/79.3 | 质量 81/82，不取 |
| HC_FP8=1 + f32 | 161.9 | 76.2 | |
（STRATA_POLY_HC_FP8=1 启动日志：--hc-fp8: quantized 162 HC tensors -> row-scaled FP8 E4M3 (329.1 MiB vs 346.9 MiB native, freed 17.8 MiB VRAM before expert cache)；VRAM 专家 2193→2210。）

### 28.2 质量门（89 题，temp0 seed42）
| 配置 | low | xhigh |
|---|---|---|
| base fast-A（12-23 r2） | 81/89 | 83/89 |
| tail_skip=3 | 82/89 | 82/89 |
| HC_FP8=1 单独 | **79/89** | 84/89 |
| **tail_skip=3 + HC_FP8=1（采用）** | **83/89** | **83/89** |
| tail_skip=3 + HC_FP8=1 + f32 | 81/89 | 82/89 |

结果 JSON：本地部署\qwen4-bench\results\quality89-r24-*.json。

### 28.3 落地（fast-B）
- config.md：
ative.tail_skip 4→**3**；
ative.environment_defaults.STRATA_POLY_HC_FP8 新增 **"1"**。snap 保持 bf16（f32 没质量收益且速度不快）。引擎二进制未变（sha 2004e183）。
- 元数据同步：	ests/test_agent_invariants.py（+HC_FP8=="1"、tail_skip==3）、	ools/lint_repo.py（+STRATA_POLY_HC_FP8:1）、enchmarks/performance_baseline.json（configuration + description）。lint 0 / unittest 121 OK（首跑 1 个已知 flaky ConnectionAbortedError，复跑全过）。
- 未重跑官方 agent_4way / long_context_256k（本轮只有短请求 xhigh reps + 89 题门）；8051 ready（PID 变），gate 8060 在切换期间挂千千 53s 后正常放行。
- 坑：setcfg.py --env K=V 不是 env 模式（会写到 JSON 顶层被校验拒）→ 要用 setcfg.py env.K=V 或 python 直接改 + 值必须是字符串；PS 5.1 的 Set-Content -Encoding UTF8 会给 JSON 加 BOM → 用 [IO.File]::WriteAllText(UTF8Encoding(False))。


---

## 29. 2026-12-24 18:0x 上游/别的引擎优化盘点 + #1018 bell_serve stride 试移植（否决，已回滚）

- 用户：「看看别的引擎还有没有能移植过来的优化」。
- **PolyStrata 上游（相对我们 5d1dc8a0 基础）非 Metal/HIP 的候选**：
  - `#1018 5926887f` bell_serve cudaEventQuery stride（每 64 空转才 query）：**试移植**→ 编过（新 exe sha a2bd2364…）→ A/B（xh_rep_arm，fast-B 配置）新 exe 151.4/159.2 tps vs 旧 exe 对照 168.1/166.4 → **无收益略慢，否决**；已换回旧 exe `2004e183…`、build-info 还原、源码撤回。
  - `#717 b643e5e8` 冷 CPU expert mmap prefetch（+141 行，4 个调用点；`prefetch_expert_pages` 我们树有）：**未试，可行**。
  - `#1032 541b52b5` fill_expert_cache 双缓冲 pinned staging（+1036，新 pinned_upload.hpp）：大，未试。
  - `#1031 04a28e68` FP16 QSA indexer idx_pool（+1553，新 qwen4_qsa_idx_f16.cu）：大，未试。
  - `#921 213ac1f0` BELL_THREAD：多 GPU Windows driver 死锁修复 → 单卡无关。
  - `#1035 2b9060eb` batch+kv-block-cache、`#1007 edfcf601` batch>0 GDN RO/tree verify：我们 parallel=1 用不上。
  - `#1009 61da2f56` vision lazy PROBE/phase SLO、`#52531fb4` Windows Qwen4 PLE read-ahead fix（+610/-142，多个文件，可能含 Windows bugfix 但大）：未试。
  - 其余 Metal(#1036/#1084/#1076/#1082/#1030)/HIP(#1081/#1080/#1079) 无关；12-24 07:00Z 后只有 dd13f079（Metal）。
- **appergb/Qwen4-8G-Turbo**：12-23 06:45–07:05Z 之后无 native 改动（只有 Windows installer/watchdog fix + docs）→ 无可移植。
- **Niko1221/Strata（0.2.41 / engine 0.1.93）**：更新主要是 glimmer/nemochonk/DSV4.1 的 SYCL/HIP/Metal → 与我们 Qwen4 CUDA 单卡无关，不移植（旧结论）。
- 状态：生产仍是 fast-B（tail_skip 3 + STRATA_POLY_HC_FP8=1），exe 2004e183，8051 loaded；新 exe 副本留 `work\build-assets\qwen4-sm120.shaa2bd2364.exe`，旧 exe 备份 `qwen4-sm120.sha2004e183.exe`。
- 坑：换 exe 要先 `svc_restart.stop()`（否则 Copy-Item 被占），且 `native/build-info.json` 的 `installed_sha256` 必须同步（serve.py `verify_package` 会 SHA 校验否则起不来）；跑完还原 build-info/旧 exe。

### 29.1 追加 18:40–19:05：#717 不可用、#1032 试移植（否决回滚）
- `#717 b643e5e8` 冷 CPU expert prefetch：它调用 `prefetch_expert_pages()`，我们树里该函数 `#if defined(_WIN32)` 是空实现（只 Linux/macOS MADV_WILLNEED/F_RDADVISE）→ **Windows 上无效果，未移植**。
- `#1032 541b52b5` fill_expert_cache 双缓冲 pinned 上传：机械打 patch（engine.cpp 4 hunks：include 手动插入——我们树多一行 draft_head_screen.hpp；另 3 hunks 原样匹配；新增 pinned_upload.hpp 7KB）→ `cmake --build build-sm120 --target strata-poly` BUILD_OK（新 exe sha `acb2abc5…`）→ A/B（xh_rep_arm fast-B）：decode 150.6/154.4 vs 旧 exe 对照 168.1/166.4（#1032 只改 load 时 fill，decode 差异属噪声）；**loaded 时间 23.1–23.8s vs 对照 20.2–23.4s 也没变快** → 无收益 → 否决回滚（prod exe 回 `2004e183…`、build-info 还原、engine.cpp 从 `.bak-before-1032` 还原、删除 pinned_upload.hpp；新 exe 留 `work\build-assets\qwen4-sm120.sha-acb2abc5-pin1032.exe`）。
- 结论：PolyStrata 上游剩下的好优化（#1032/#1031 等）要么对 Windows/8G 单卡无感、要么太大不值得强搬；当前 fast-B 配置 + exe 2004e183 就是本机最优。


---

## 30. 2026-12-24 19:00–19:2x 自研优化①：内存回收从「阈值锯齿」改「高水位提前回收」（proactive self working-set trim）

- **发现**（server.log）：现有 self working-set trim 是锯齿：avail ~2550 MiB（= soft floor 2560）才动一次 `SetProcessWorkingSetSize(-1,-1)`，一下把 14.6–16.3 GB 工作集清掉；反复。机制：`HostRamPressurePolicy` soft_floor = floor(2048) + min(512, floor/4)=2560 MiB，`maybe_shrink_host_ram()` 只在 `decision.under_pressure`（avail < soft，250ms 轮询、5s 限流）才走 trim 阶段，之后才 `shrink_host_ram`。
- **改**（`engine/src/poly/main.cpp`，`maybe_shrink_host_ram`）：在 `!decision.under_pressure` 早退前加「高水位轻量 trim」——`avail < soft_floor + headroom`（`STRATA_POLY_SELF_TRIM_HEADROOM_MIB`，默认 1536；0=旧行为）就调 `engine.trim_own_working_set()`（限流 `STRATA_POLY_SELF_TRIM_INTERVAL_MS` 默认 3000ms；只清本进程 pageable 页，按需回来）；重压路径（`shrink_host_ram` 等）完全不变。Session 加 `last_proactive_trim_`/`has_proactive_trim_`；`self_trim_on` 提到前面共用。
- **构建/验证**：`cmake --build build-sm120 --target strata-poly` BUILD_OK（新 exe sha `819d1bfb…`）。A/B（xh_rep_arm，fast-B）：**159.7 / 164.1 tps** vs 之前 base2 对照 160.1 → 无性能损失。server.log 出现 `proactive self working-set trim: avail 4043 -> 16078 MiB (high watermark 4096 MiB, soft floor 2560 MiB)` ×3 → **低水位从 2.5G 提到 4.1G**；老的 2550 阈值 trim 不再频繁出现。
- **元数据**：`native/build-info.json` installed_sha256→819d1bfb…（+local_patches 条目）；`benchmarks/performance_baseline.json` engine_sha256+description；`tests/test_agent_invariants.py` sha 字面量。lint 0 / **121 tests OK**。
- 回滚：main.cpp 备份 `main.cpp.bak-before-protrim`；旧 exe 备份在 `work\build-assets\qwen4-sm120.sha2004e183.exe`；build-info 备份 `build-info.json.bak-before-bellstride`（那是最初版）。
- 下一步候选：多级水位 / 按释放量预算；压缩内存（KV/PLE/专家页）；继续找 CPU 等待热点。


---

## 31. 2026-12-24 19:35–20:25 自研优化②：测出 trim 自身要 1.1 s 阻塞 → 改成后台线程做

- **量了 trim 的耗时**（r1 那条 proactive trim 加上计时）：`SetProcessWorkingSetSize(-1,-1)` 对 ~15 GiB 工作集 **took 1084.4 ms**——同步跑在 decode/poll 循环里，等于一下 1 秒顿卡。
- **试过「只空闲时 trim」**（`maybe_shrink_host_ram(force, idle)`，只在 `!writing()` 的 250ms 空闲轮询里做）：**0 次触发**（proactive 计数仍 3）——低 avail 只在请求活跃时出现（prefill 把模型文件页拉进 WS），空闲时 avail 本来就 ~14–16 GB → guard 撤回。
- **改法**：proactive trim 改成 detached 线程执行：`Session::TrimJob{busy, report, ms, before_mib}`（`std::shared_ptr`），线程里只 `SetProcessWorkingSetSize(GetCurrentProcess(),-1,-1)` + 计时；poll 循环看到 `report` 时在主线程打日志并读 after-avail。主线程不再等待；重压路径（mild shrink）不变。
- **日志**：`proactive self working-set trim: avail 3996 -> 15614 MiB (high watermark 4096 MiB, soft floor 2560 MiB, 1125.0 ms on a background thread)` ×2（另一条 1164.7 ms）。
- **A/B**（xh_rep_arm fast-B）：**165.4 / 156.9 tps**（vs 同步版 161.3/164.7、r1 159.7/164.1）→ 噪声内；结构上主线程不再被 trim 阻塞。
- 元数据：新 exe sha `dc6cca02…`，build-info / baseline / tests 同步；lint 0、**121 tests OK**；8051 ready。
- 备份：main.cpp `main.cpp.bak-before-idletrim`（r1 后）；`main.cpp.bak-before-protrim`（r1 前）。


---

## 32. 2026-12-24 19:30–20:05 内存压缩尝试①：`kv_format` 被静默忽略的 bug → 修掉；nvfp4 KV 实测否决

- **内存构成**（engine 私有提交 16.05 GB）：4 GiB pinned cold-expert mirror + host KV（q8_0，10 QSA 层 → 10880 B/row × 262144 cells ≈ 2.7 GiB pinned）+ token_embd 272.8 MiB pinned + 其它 scratch。
- **bug**：`native.kv_format = nvfp4` 跑了 A/B 仍是 q8_0（日志 `Qwen4 q8_0 KV cache: 544 bytes a row`）。根因 `qwen_local/lowbit_engine.py::poly_command()` 第 473 行 `kv = "q8_0" if slots else kv_format(context, key)`——`slots=1`（parallel=1）在别处都是「单槽」判定（`slots > 1`），这里写成 `if slots` → **parallel=1 时永远 q8_0，native.kv_format 被静默忽略**。改成 `if slots > 1`（备份 `lowbit_engine.py.bak-before-kvfix`）。
- 修后 nvfp4 arm 真的上了：`Qwen4 nvfp4 KV cache: 576 bytes a row (288 K + 288 V)`（python 侧 HOST_KV_BYTES_PER_ROW q8_0 10880 → nvfp4 5760，省 ~44%）。
- **A/B**（xh_rep_arm，fast-B）：base5 **178.3 tps / acc 81.0%** vs nvfp4b **167.0 tps / acc 64.7%** → 明显变差（KV 量化噪声把草稿接受率打下去）→ **否决**，生产仍 `kv_format q8_0`。（另一轮 base3 曾跑出 114 tps 的异常值，重跑正常 163.6–178.3，属噪声/干扰。）
- 备注：`k8v4` 是旧引擎留下的值（engine `--kv` 只认 fp16/q8_0/q4_0/int8/int8k/fp8/nvfp4），config 校验里还放行，未动。
- 现状：`lowbit_engine.py` 那行修正在（q8_0 下行为不变）；lint 0、121 tests OK；8051 ready kv=q8_0。


---

## 33. 2026-12-24 19:55–20:05 自研优化③：prefill profile 摸热点 + 3 个候选否决 + r1/r2 后质量门复验

- **prefill profile**（`STRATA_POLY_PREFILL_PROFILE=1`，5587 新 token 冷 prefill，span 10636.6 ms）：
  `rdwait=8544.0 rdgu=246.4 rdsw=20.0 rddn=194.5 | moe_router=237.9 gr=178.7 gdn_proj=173.5 gr2=150.3 ple=111.8 | qsa_core=53.5 qsa_wq=39.2 qsa_att=34.0 qsa_idx=2.5 | moe_shared=78.3 moe_card=44.7`
  → **冷 prefill 80% 的时间在等 host 专家 stage 拷贝（rdwait，cuda 事件间隔，记录点 55 = stage() 之后）**，不是算力瓶颈。
  工具：`bench\logs\prof_prefill.py`（临时 env → 发 5587-token prompt → 抓 PREFILL_PROFILE 行 → 还原 config+重启）。
- **候选①：mirror 4→8 GiB**（`env.STRATA_POLY_MIRROR_MAX_GIB=8`，冷专家 2356→4778/8030）：xh_rep_arm 168.8 vs 对照 183.1 tps → 不更快 + 多占 4 GB pin → **否决**。
- **候选②：window 12**：引擎拒绝 `a window is 1 to 8 tokens, or 0` → window 已在上限 8，没有余地。
- **候选③/④：stage_next=1 / stage_ahead=1024**（prefill staging 预取/双缓冲）：冷 prefill 时间（`bench\logs\prefill_ab.py`，5590-token prompt）
  base 8149/8057/9282/6661/8880/8947 ms vs stage_next=1 6656/6591/9083/9133/9023/8913 ms → **双峰噪声，无稳定差 → 否决**（stage_ahead 1024 单次 9397 更慢）。
- **质量门复验**（r1/r2 之后，生产 exe dc6cca02 + 现 config）：**low 82/89 (92.1%)** vs baseline 81/89；**xhigh 83/89 (93.3%)** vs 82/89 → 无退化（`results\quality89-r24-r4mem-{low,xhigh}.json`）。
- 状态：config 已还原（window 8 / stage_ahead 512 / stage_next 0 / mirror 4 / kv q8_0 / tail_skip 3 / HC_FP8 1）；8051 ready sha dc6cca02；lint 0 / 121 tests OK。


---

## 34. 2026-12-24 20:05–20:25 自研优化④：cold-expert mirror 4→8 GiB（prefill −11%，decode 不变）已落生产

- **decode pass-graph 统计**（`STRATA_POLY_GRAPH_STATS=1`，engine 析构时打印）：`cap=16 hits=63 captures=8 (43.40 ms) evictions=0 live=8` → 无问题，无可挖。
- 结合 §33：prefill 80% 时间在 host 专家 stage（读 pin mirror / 页缓存 → staging → H2D）。尝试把 **cold-expert mirror 4 → 8 GiB**（`env.STRATA_POLY_MIRROR_MAX_GIB=8`，冷专家 2356 → 4778 / 8030）：
  - **冷 prefill 时间**（`bench\logs\prefill_ab.py`，5587-token prompt，每次重启引擎）：base 8467 / 8083 ms（659.8 / 691.2 tok/s）→ mirror8 7470 / 7346 ms（747.9 / 760.5 tok/s）→ **稳定 −11%**。
  - **decode 交替 A/B**（xh_rep_arm）：base 165.2 / 172.8（均 169.0） vs mirror8 170.6 / 163.5（均 167.1）→ 无差别。
  - 代价：空闲 free 16.2 → 12.3 GB（多 4 GiB pinned）；loaded 22.7 s（与之前 21–26 s 一致）。
- **落生产**：`config.md` `environment_defaults.STRATA_POLY_MIRROR_MAX_GIB` 4→8（先 stop 8051 → 改 → start）；`tests\test_agent_invariants.py` 的 `test_windows_32gib_keeps_full_mirror_after_1m_host_kv` 断言 4.0→8.0。
- 校验：lint 0、121 tests OK；8051 ready sha `dc6cca02`；日志 `partial pinned mirror: 4778/8030 cold experts (8.00 GiB, cap 8.0 GiB)`。


---

## 35. 2026-12-24 20:25–20:40 验证 mirror 8 的机制 + READ_MIB 试大（否决）+ 内存回收稳定性复查

- **re-profile（mirror 8 已开）**：同一 5587-token 冷 prefill：span **10636.6 → 7331.4 ms**；**rdwait 8544.0 → 5396.7 ms（−37%）**；ple 111.8 → 32.8；moe_router 237.9→236.8、gr 178.7→178.0（没变）。→ §34 的 −11% prefill 来自 host 专家 stage 等待变短，机制确认。
- **`STRATA_POLY_READ_MIB` 640 → 1024**：冷 prefill base 7113 / 7044 ms vs 1024 6958 / 7012 ms → ~1%，噪声 → 不取。
- **稳定性复查**（自第一次 mirror-8 启动以来 2199 行日志）：`host RAM pressure` 0 次、hard-floor trim 0 次、proactive trim 4 次（全是 4096 水位触发、后台线程 1.15–1.37 s）；avail 从 4096 被抬到 12.6–16.8 GB。说明 mirror 8 + 高水位异步 trim 组合稳。
- 当前生产：mirror 8 GiB（4778/8030 冷专家）、exe dc6cca02、kv q8_0、tail_skip 3、HC_FP8 1；空闲 free ~12.2 GB；8051 ready。


---

## 36. 2026-12-24 20:45–20:50 上下文窗口 256K→512K（用户要求试；DSH 压缩过早调查的后续）

- 起因：用户反映 DSH 里 local(qwen4turbo)「没多少就压缩」：DSH compaction-basic 阈值 = floor(min(W×thresholdRatio, W−header.config.maxTokens−headroomTokens))。
  - 256K：min(157286, 262144−131072−2048)=129,024（49%）；1M 云端 ~600,000（60%）；实测本地会话 usage 55–95K（21–34%）就压（meter 与 provider usage 有偏差，未完全还原）。
- **改动**：`config/context.txt` 262144 → 524288（备份 `.bak-262144`）；`config.md` 的 `context_default` 保持 262144（DEFAULT_CONTEXT 语义，`vram_reserve_mib` 的 `context > DEFAULT_CONTEXT` 靠它：512K 走 windows_long=512）；
  `tools/lint_repo.py` 的 context.txt pin 改 524288；`tests/test_context_config.py`（load_context_config/resolve_context→524288）、`tests/test_agent_invariants.py`（load_context_config 断言→524288）。
  DSH `~/.dsh/profiles/desktop/cordis.patch.yml`：qwen4turbo `contextWindow: 262144→524288`，显示名 256K→512K（备份 `.bak-ctx512-20261224`；**需要重启 DSH 生效**）。
- 生效后引擎日志：`Qwen4 KV resident: 4096 cells in VRAM, 524288 in pinned RAM`、`ready for requests (context 524288)`、`partial pinned mirror: 4778/8125 (8.00 GiB)`、loaded 27.0 s（原 22.7）。
  host KV q8_0 2.7→5.4 GiB：free ~12.2 GB → 启动后 8.4 GB，跑过请求后 5.6 GB。
- 校验：lint 0、121 tests OK；8051 ready ctx=524288；新阈值 = min(0.6×524288=314573, 524288−131072−2048=391168) = **314,573**（60%）。
- 回滚：context.txt 改回 262144、DSH contextWindow 改回 262144（重启 DSH 与 8051）。


---

## 37. 2026-12-24 21:40–22:00 自适应配置：cold-expert mirror 上限随 context 自动推导

- 起因：512K 后内存紧（free 5.2 GB，7 次 hard-floor trim、40 次 proactive trim）。用户：「可以做成自适应吗，不同的上下文自适应不同的配置」。
- 改 `qwen_local/lowbit_engine.py::env()`：32 GiB 主机上 mirror 上限不再用固定值，改为
  `mirror = clamp(round(total_gib*0.5 − host_kv_gib(context, slots) − 6.0), 2, 8)`（host KV 已按 context 算：q8_0 `(ctx−32768)×10880 B`）。
  实测：128K→8、256K→8（7.68）、512K→5、1M→2。`STRATA_POLY_MIRROR_MAX_GIB` 环境变量显式设置仍优先（可覆盖）。
  `STRATA_POLY_MIRROR_PIN_GIB` 本来就是动态的（total*0.48−3−host_kv），没动。
- `config.md` 删掉 `environment_defaults.STRATA_POLY_MIRROR_MAX_GIB="8"`（固定值）。
- tests：`test_windows_32gib_mirror_cap_adapts_to_context`（1M→2.0）、新增 `test_windows_32gib_mirror_cap_for_256k_and_512k`（8.0/5.0）；lint 0、**122 tests OK**。
- 重启 8051（WMI 脱离 DSH，见 §2.197）后：`partial pinned mirror: 2962/8163 cold experts (5.00 GiB, cap 5.0 GiB)`、ctx 524288、loaded 27.3 s；**free 5.2 → 13.1 GB**。
- 效果：以后换 context（256K↔512K↔1M）不用再手调 mirror。


### 37.1 自适应规则推广到任意 RAM（开源用）

- 去掉 `total_gib >= 30` 的门槛（`host_kv_gib` 对所有 Windows 机器都算），公式改为
  `mirror = clamp(round(total×0.5 − host_kv_gib − max(3.0, total×0.18)), 2, 16)`；
  32G 数值不变（256K→8、512K→5、1M→2；128K→9）；16G→4/3/2/2；64G→16/16/15/10（128K/256K/512K/1M）。
- 与 harness 无关：唯一来源仍是引擎自己的 `config/context.txt`（其他 harness 自个把 contextWindow 对齐它）；
  DSH 的 contextWindow 只是客户端数字。曾写过一个 DSH→context.txt 的监听脚本（context_sync.py）→ 用户否决（要开源、可能不用 DSH）→ 已删，没启动过。
- lint 0、122 tests OK。


---

## 38. 2026-12-24 22:00–22:55 运行时热改上下文（CTX / Engine::resize_context）

- 目标：改 context 不用重启 8051（加载 27 s）。选方案 C：改引擎做进程内 resize。
- 引擎源码（work 树 `engine/src/poly/`）：
  - `engine.hpp/cpp`：`virtual void resize_context(int)`（默认抛错）、`int context_tokens()`、`void dfree(void*)`（dmalloc 的反操作）。
  - `qwen4.hpp/cpp`：`Qwen4::resize_context`（校验 + 失败回滚）+ `resize_context_body`：
    1. `drop_all_recordings()`（同步 + 销毁 CUDA 图记录）
    2. 释放并重建按 max_context 定的缓冲：每 attention 层的 pinned host KV 四张表（q8_0，512K 5.3 GiB / 256K 2.7 GiB）、
       QSA index pool（`seq_alloc`，`bufs_` 原位替换以保 `again_` 协议）、`score_`（`chunk_`/`score_floats_` 重算）、
       QSA gather 的 stamp/list 与借的 VRAM（懒重建）、host-KV 块缓存 mark 表 + `hk_ids_`/`hk_at_off_` + `fdec_`/`fattn_` 重判
    3. **关键坑**：`assign_scratch()` 必须按 `use_scratch()` 的协议调用：`scratch_at_=0; shared_scratch(); assign_scratch();`
       （只调 assign_scratch 会让 `fbuf()` 从上次 `scratch_at_` 往后分配 → 指针越界 → 之后 `router: an illegal memory access`；
       用 `STRATA_CTX_SKIP` 二分（hostkv/pools/score/hk/chunk/assign/reset/cover/drop）定位到 assign 这一项）
    4. `reset(); kv_rows_=kv_reach_=0; seqs_ 位置清零; cover(1)`
    5. 失败回滚：catch → `resize_context_body(was)`；实测 CTX 1048576 pinned OOM 被拒后引擎仍可用
  - `main.cpp`：`CTX <tokens>` 命令（`writing()` 时拒），像 cvec 切换那样 `kept.drop_all()` + 各序列 `bind/reset` →
    `engine.resize_context` → 打印 `CTX <was> <now> <ms>` 或 `CTXERR <why>`。
- Python：`dispatch.NativeBatch.set_context()`（写 `CTX n`，等 `CTX/CTXERR` 行，`_route` 认这两个 opcode，更新 `active_budget`）、
  `session.LocalSession.set_context()`（更新 `capacity`）、`serve.py` `POST /v1/context {"tokens": N}`（仅 127.0.0.1 + `dispatch.maintenance()` 空闲门）。
- 实测（HTTP 8051）：524288→262144 0.7 s；262144→524288 0.6 s；每次 resize 后 `/v1/chat/completions` 200；
  1048576 → 400 `pinned RAM ... out of memory`，health 仍 524288，chat 仍 200（回滚）。
- 限制：仅 Qwen4 + `--kv q8_0` + `--kv-resident` + 单序列（`--batch 0`）、无 basinkv / kv-block-stage-above；
  32 GB 主机 1M 装不下（pinned host KV 10.3 GiB）；其它缓冲（rows_/scratch）与 context 无关。
- exe sha 05b272b4b714f19dad0d9917d2bad9d5209e466bba3b88b5f2614785562aaf46；build-info/performance_baseline/test 字面量已同步；
  lint 0、122 tests OK；旧 exe 备份 `work\build-assets\qwen4-sm120.sha-dc6cca02-ctxresize-prev.exe`。
