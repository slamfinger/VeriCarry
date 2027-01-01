# GGUF 载体链 · 运行结果（2027-01-01，build 93，llama.cpp / LFM2.5-24B-A2B-GGUF）

**预注册**：[GGUF_CARRIER_PREREG_20270101.md](GGUF_CARRIER_PREREG_20270101.md)（含 §9 Attempt 1 失败与跑前修订）。

**最终状态（2027-01-01 19:34，Attempt 2）**：**GGUF / llama.cpp 载体上三层链闭合，23/23 PASS。**
- L1：真实本地 GGUF 模型生成并结算（G1）；
- digest 替换发生在 G2（`[DIGEST_SPAN] … folded=1`），转换后的第一次是 cold（`cached_tokens=0`）；
- L3：同一 turn 的连续三次 tool 腿续接全部物理前缀复用（G3／G3.2／G3.3，`cached_tokens` 3107→3166→3224）；
- L2：SIGKILL 冷重启后同问句 `answer_reuse=true`、`model_calls=0`、答案相等、`[llama.cpp]` 零活动（G4）；
- 重启后同一条链再来一次：G6 cold（0）→ G7／G7.2／G7.3 三次复用（3104→3163→3222）。

## 0. 运行身份

- 产品：`main` @ `3f3d7597`（build 93）；`/Applications/VeriCarry.app/Contents/MacOS/VeriCarry`
  sha256 `303d436d63cb79ab273558726a48e666ce5b460e0cd53ac4f9d4adf51cf86034`（与 MLX 链同一个二进制）
- 载体：llama.cpp，`~/.vericarry/bin/llama-server` 子进程
- 模型：`LiquidAI/LFM2.5-24B-A2B-GGUF`，`LFM2.5-24B-A2B-Q6_K.gguf`（HF cache）
- 引擎启动参数（`attempt2/identity.json`）：`--parallel 1 --cache-prompt --slots --cache-type-k q4_0 --cache-type-v q4_0 -ngl 99 -b 1024 -ub 512 --ctx-size 131072 --flash-attn on --temp 1.0 --top-p 0.9 --top-k 20 --min-p 0.05 --repeat-penalty 1.05 --presence-penalty 0.0`
- 实例：live `~/.vericarry`，`:8000`；`local.state=loaded`、`local.engine=llama`、`local.serves=LiquidAI/LFM2.5-24B-A2B-GGUF`
- 请求采样（预注册 §9 装置）：`temperature=0` + `disable_thinking=true`（宿主回显 `vericarry.generation.temperature=0, applied=true`）
- 时间：2027-01-01 19:32:05 – 19:34:30（+0800）；会话 `vcgguf-g2`（负控 `vcgguf-g2n`）
- 脚本：`python3 tools/gguf_carrier_probe.py --session vcgguf-g2 --kill-restart --repeat-legs 2 --temperature 0 --disable-thinking --out docs/acceptance/gguf_carrier_20270101/attempt2`
- 证据：`gguf_carrier_20270101/attempt2/`（g1…g7_3 请求/响应 JSON、`summary.json`、`identity.json`、`trace_excerpt.log`、`exe_sha.txt`）

## 1. 读数装置（与 MLX 链的差别）

MLX 链的复用读数是 trace 的 `[MLX] … reuse= cacheHitTokens=` 行。llama.cpp 载体**不发该行**。
GGUF 链的**主读数**是每个响应的 `usage.prompt_tokens_details.cached_tokens`——宿主读 llama-server 的
`timings.cache_n`（`GGUFEngineClient.swift`）并写成 OpenAI 形状的 usage
（`HTTPServerChatNonStreaming.swift`）。旁证：trace `[RENDER_SHAPE] … action=append/lcp==prev`、
`[DIGEST_SPAN] … folded=`、子进程日志 `[llama.cpp]` 行数增减。

## 2. Attempt 1（FAIL，保留；2027-01-01 19:26–19:28，会话 `vcgguf-g1`）

`temperature=0`（无 `disable_thinking`）、G1 原措辞「请只回复下面这个编号本身…」：

| 步 | 读数 | 判定 |
|---|---|---|
| G0 ×2 | loaded / engine=llama / serves=GGUF；llama-server 45655 `--cache-prompt` | PASS |
| G1 | `finish_reason=length`、`completion_tokens=4096`（撞上限）、`content=""`、`settlement_written=false` | PASS（判据只要「真实生成」），但答案为空 |
| G2 | 模型把 echo 调用写成**正文 JSON 文本**（`tool_call=None`）；`cached_tokens=0`；trace 只有 `[DIGEST_PREFIX] mode=is_only … no_index=1`，**无 `[DIGEST_SPAN]`** | **FAIL** |

原因在装置/模型层，不是复用层：贪心解码在「编号是不是陷阱 / 查不到该不该答未查到」上绕到 4096 上限，
答案为空 ⇒ 无可锚定历史 ⇒ digest 转换没有发生（`no_anchorable_client_history`）。按预注册保留原记录，
修订见预注册 §9（措辞、`disable_thinking=true`、G1 的 `cached_tokens==0` 改记录）。

## 3. Attempt 2 逐条判据与读数（23/23 PASS）

| 步 | 进程 | 读数 | 判定 |
|---|---|---|---|
| G0 | P1 | `/v1/models` 200，`state=loaded engine=llama serves=LiquidAI/LFM2.5-24B-A2B-GGUF` | PASS |
| G0 | P1 | 恰一个 llama-server（pid 45655），命令行含 `--cache-prompt` 与 Q6_K GGUF | PASS |
| G1 | P1 | 答 `VCG-5A97`；`prompt=3177 cached=2660 comp=1541`（`cached` 为单槽残留前缀，见 §9.3 修订）；`[llama.cpp]` +9 | PASS |
| G2 | P1 | digest 转换：`[DIGEST_SPAN] folded=1`；tool_call `JzsSwE…`；`prompt=3111 cached=0 comp=226` | PASS |
| G3 | P1 | `cached=3107`（prompt 3170）；`RENDER_SHAPE 3→5 lcp=3 append` | PASS |
| G3.2 | P1 | `cached=3166`（prompt 3228）；`5→7 lcp=5 append` | PASS |
| G3.3 | P1 | `cached=3224`（prompt 3258）；`7→9 lcp=7 append` | PASS |
| G3a | P1 | kill 前唯一 PID `45645`；`kill -9` rc=0；旧 PID 消失；`GET /v1/models` 非 200 | PASS |
| G3b | P2 | 1.3 s 后 listener 回来；新 PID `46246` ≠ `45645`；exe sha256 相等；`models/load` 前 `state=on_disk` | PASS |
| G3c | P2 | `models/load` → `state=loaded`；`orphan_sweep found=1` 杀掉旧 llama-server 45655，新 llama-server 46257 ≠ 45655 | PASS |
| G4 | P2 | 重发 G1 同文：`answer_reuse=true`、`model_calls=0`、答案同 G1、`usage=null`、`[llama.cpp]` 零新增；settlement `58560D82-6DD7-422F-BCEE-BA2E6FB389EF` | PASS |
| G5 | P2 | 负控答 `VCG-D34A`；无 `answer_reuse`；`prompt=3176 cached=0 comp=688`；`[llama.cpp]` +6 | PASS |
| G6 | P2 | 重启后 digest 转换：`[DIGEST_SPAN] folded=1`；tool_call `7AGleB…`；`prompt=3108 cached=0 comp=39` | PASS |
| G7 | P2 | `cached=3104`（prompt 3167）；`3→5 lcp=3 append` | PASS |
| G7.2 | P2 | `cached=3163`（prompt 3226）；`5→7 lcp=5 append` | PASS |
| G7.3 | P2 | `cached=3222`（prompt 3256）；`7→9 lcp=7 append` | PASS |

（G3a／G3b／G3c 共 10 条断言，表内合并为行。）

## 4. 判读

**同一判据在第二载体上成立**：build 93 + llama.cpp + GGUF，一条预注册链上
「真实生成并结算 → digest 替换后第一次 cold（首次不一致）→ 同 turn 每次续接物理复用（cached_tokens 3107→3166→3224）
→ SIGKILL 冷重启（新进程、新 llama-server、冷启动）→ 同问句零调用语义取回 → 重启后同形再成立（3104→3163→3222）」。

与 MLX 链（[THREE_LAYER_RESULTS_20270101.md](THREE_LAYER_RESULTS_20270101.md) §13／§14）对照：
MLX 的复用读数是 trace `[MLX] reuse=true cacheHitTokens>0 mode=prefix`；GGUF 的读数是响应
`usage.prompt_tokens_details.cached_tokens>0` + `[RENDER_SHAPE] append`。两套读数各自绑定自己的载体与环境，
**不合并成一个 conformance 数字**。

## 5. 边界（不宣称）

- n=1 预注册链（Attempt 2）；Attempt 1 为同判据的失败记录；试跑 `ggufpil-1/2/3` 不入证据。
- 单模型（LFM2.5-24B-A2B Q6_K，KV cache q4_0 量化）、单 build 93、单二进制、单机（Apple Silicon macOS）。
- **不宣称跨进程 KV 持久化**：G4 的零调用是语义层；G3／G7 的复用来自同进程内已缓存的前缀
  （重启后先重新 prefill 建立新前缀，再在同一进程内复用）。
- **不宣称跨引擎 KV 表示可移植**：GGUF 与 MLX 的 KV 各自独立；本链只测 llama.cpp 一侧。
- 不宣称 GGUF 之外其它载体（Ollama、云端推理）同形；不宣称统计显著；不宣称第三方已在独立机器复跑。
- 追加腿的 tool 结果为探针写入的引导文本（`echo` 探针），不宣真实工具语义。

## 6. 产品侧观察（本轮新发现，未改产品）

**llama.cpp 路径不转发也不强制 `tool_choice`**：`GGUFEngineClient.requestBody` 的字段里没有
`tool_choice`，`toolChoiceNotSatisfied`（422）只在 MLX 路径（`NativeMLXFinalization.swift`）实现。
也就是说请求里的 `tool_choice: {"type":"function","function":{"name":"echo"}}` 在 GGUF 载体上没有约束力；
本链的 G2／G6 能拿到结构化 tool_call 全靠模型自己按 prompt 产生（Attempt 1 的 G2 就没有产生）。
这是**载体间行为不对称**，记在这里供后续产品裁定，本轮不改代码。

## 7. 证据

- `gguf_carrier_20270101/attempt2/`：`g1`…`g7_3` 的 15 对请求/响应 JSON、`summary.json`（23 条 check + `restart` 段：`pid_before/pid_after`、`llama_server_pid_before/after`、`kill_rc`、`seconds_kill_to_listener`、`exe_sha_before/after`、`state_before_load`）、`identity.json`（exe sha、llama-server pid 与完整命令行）、`trace_excerpt.log`（250 行：会话行 + 44 行 `[llama.cpp]` + `[ENGINE]` 4 行）、`exe_sha.txt`
- `gguf_carrier_20270101/attempt1/`：`g1`/`g2` 请求/响应 JSON、`identity.json`、`console.txt`（探针在无 tool_call 时退出，不写 `summary.json`）
- 脚本：`tools/gguf_carrier_probe.py`；预注册：[GGUF_CARRIER_PREREG_20270101.md](GGUF_CARRIER_PREREG_20270101.md)
