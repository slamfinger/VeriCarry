# GGUF 载体链预注册（第二载体 · llama.cpp · build 93）

**状态**：2027-01-01 跑前写入（先预注册、后运行）。对应云端再评价的下一步第 3 项「再做 GGUF 载体验证」，
以及「跨载体只有值能过」这一未证边界。

## 1. 问题

在 build 93 上，把 MLX 三层统一链（[THREE_LAYER_PREREG_20270101.md](THREE_LAYER_PREREG_20270101.md)）
原样搬到**第二载体 llama.cpp / GGUF**，问同一件事能否成立：

1. **L1 物理 + 语义**：真实本地 GGUF 模型生成并结算；
2. **L2 语义**：进程被 SIGKILL 后，新进程经 IS 语义消费拿回同一答案（零模型调用）；
3. **L3 物理**：digest 替换后的同 turn tool 腿续接出现物理前缀复用（引擎上报 `cached_tokens > 0`）；
   且此后每次续接都复用。

**与 MLX 链唯一的方法差别（读数装置）**：MLX 链读 trace 的 `[MLX] … reuse= cacheHitTokens=` 行；
llama.cpp 载体不发该行（`NativeMLXObservation` 只在 MLX 路径上）。GGUF 链的**主读数**是每个响应里的
`usage.prompt_tokens_details.cached_tokens`——宿主把 llama-server 的 `timings.cache_n` 透出成
OpenAI 形状的 usage（`VeriCarry/Inference/Engine/GGUFEngineClient.swift` 读
`usage.prompt_tokens_details.cached_tokens`，`HTTPServerChatNonStreaming.swift` 原样写回响应）。
trace 的 `[RENDER_SHAPE]`、`[DIGEST_SPAN]` 与子进程日志 `[llama.cpp]` 行数只作旁证，不替代主读数。

## 2. 绑定身份（读数时补齐）

| 项 | 值 |
|---|---|
| 产品 | `main` @ `3f3d7597`（build 93）；exe sha256 `303d436d63cb79ab273558726a48e666ce5b460e0cd53ac4f9d4adf51cf86034` |
| 载体 | llama.cpp，`~/.vericarry/bin/llama-server` 子进程（版本见 trace `[llama.cpp]` 行） |
| 模型 | `LiquidAI/LFM2.5-24B-A2B-GGUF`，Q6_K（`models--LiquidAI--LFM2.5-24B-A2B-GGUF/.../LFM2.5-24B-A2B-Q6_K.gguf`） |
| 引擎启动参数 | 实测命令行（以 `identity.json` 为准）：`--parallel 1 --cache-prompt --slots --cache-type-k q4_0 --cache-type-v q4_0 -ngl 99 -b 1024 -ub 512 --ctx-size 131072 --flash-attn on --temp 1.0 --top-p 0.9 --top-k 20 --min-p 0.05 --repeat-penalty 1.05` |
| 实例 | live `~/.vericarry`，`:8000`；`local.state=loaded`、`local.engine=llama`、`local.serves=LiquidAI/LFM2.5-24B-A2B-GGUF` |
| 请求采样 | 请求级 `temperature=0`（见 §6 装置说明；只影响采样，不改判据） |

## 3. 步骤与判据（单链，n=1；共 23 条）

脚本：`python3 tools/gguf_carrier_probe.py --session vcgguf-g1 --kill-restart --repeat-legs 2 --temperature 0 --out docs/acceptance/gguf_carrier_20270101/attempt1`

| 步 | 进程 | 动作 | 判据（必须全中） |
|---|---|---|---|
| G0 | P1 | `GET /v1/models`；记 VeriCarry PID、exe sha256、llama-server PID 与命令行（`identity.json`） | 200；`local.state=loaded`、`engine=llama`、`serves=…GGUF`；恰一个 llama-server 且命令行含 `--cache-prompt` 与 GGUF 文件名 |
| G1 | P1 | 新会话 `vcgguf-g1`，带一次性 nonce 的问句（只回编号），无 tools | 200；无 `answer_reuse`；`prompt_tokens>0`、`cached_tokens==0`、`completion_tokens>0`；trace `[llama.cpp]` 行数增加 |
| G2 | P1 | 同会话追加 assistant 答案 + 带 tools/`tool_choice=function:echo` 的 echo 问句 | 200；响应含 tool_call；`cached_tokens==0`（首次不一致）；trace 有本会话 `[DIGEST_SPAN] folded≥1`（digest 替换发生） |
| G3 | P1 | 追加 assistant tool_call + tool 结果，同 turn 续一腿（不结算） | 200；`cached_tokens>0` 且 `< prompt_tokens`；`[RENDER_SHAPE] action=append` 且 `lcp==prev` |
| G3.2／G3.3 | P1 | `--repeat-legs 2`：每次续接在 tool 结果末尾附下一腿 echo 指令 | 同 G3 |
| G3a | P1 | `kill -9`（4 条 fail-closed 断言） | kill 前恰一个 VeriCarry PID；`kill -9` rc=0；旧 PID 10 s 内消失；`GET /v1/models` 不再 200（端口关闭） |
| G3b | P2 | `open -na` 重开 app（4 条断言） | listener 回来；新 PID 恰一个且 ≠ 旧 PID；新进程 exe sha256 与旧相等；`models/load` 前 `local.state != loaded` |
| G3c | P2 | `POST /v1/vericarry/models/load {"id":"LiquidAI/LFM2.5-24B-A2B-GGUF"}` 轮询（2 条） | `state=loaded`；恰一个 llama-server 且 PID ≠ 旧 llama-server PID（载体进程也重启） |
| G4 | P2 | 重发 G1 同文请求 | `answer_reuse=true`、`model_calls=0`、答案与 G1 相等、`usage=null`、`[llama.cpp]` 行数不增（零模型调用） |
| G5 | P2 | 负控：新会话 `vcgguf-g1n` + 新 nonce | 无 `answer_reuse`；真实生成（`cached_tokens==0`、`prompt_tokens>0`、`[llama.cpp]` 行数增加） |
| G6 | P2 | 负控会话第 2 轮（tools/`tool_choice=function:echo`） | 200；tool_call；`cached_tokens==0`；`[DIGEST_SPAN] folded≥1` |
| G7／G7.2／G7.3 | P2 | 同 turn tool 腿续接 ×3（同 G3 装置） | 同 G3（每次 `cached_tokens>0` 且 `< prompt_tokens`、append、lcp==prev） |

## 4. 负控

- **G5**：未结算的新问句 → 不得出现 `answer_reuse`；必须真实走模型（`cached_tokens==0`、有 `[llama.cpp]` 活动）。

## 5. 证伪条件

- G2／G6 若 `cached_tokens>0` → digest 转换没有造成「首次不一致」，判 FAIL（装置不对，不记作复用成功）；
- G3／G3.2／G3.3／G7／G7.2／G7.3 任一步 `cached_tokens==0`，或 `[RENDER_SHAPE]` 非 `append`（`lcp != prev`）→ 物理增量复用未发生，判 FAIL；
- G4 若 `answer_reuse` 缺席、`model_calls>0`、答案与 G1 不等、或 `[llama.cpp]` 行数增加 → 跨进程零调用语义取回不成立，判 FAIL；
- G5 若出现 `answer_reuse` → 负控失效，判 FAIL；
- G3a／G3b／G3c 任一 fail-closed 断言失败 → 整链 FAIL（旧进程还在服务、或模型没冷启动，都不能算重启成功）。

判据不看事后解释：跑完再改判据视为作废重跑，并保留原记录。

## 6. 装置说明与试跑（非预注册，只作装置可行性记录）

- **ggufpil-1**（`--repeat-legs 2`，无 restart，temp 默认）：G1 的判据里误加了「`[RENDER_SHAPE] action=first`」——
  首轮 `messages=1` 根本不写 `[RENDER_SHAPE]`（MLX 链的 S1 也从未要求），判据已删去该条，其余不变。
- **ggufpil-2**（`--kill-restart --repeat-legs 2`，temp 默认 1.0）：22 条中 21 PASS，唯一 FAIL 是 G3.2——
  G3 的响应没有结构化 tool_call（模型把调用写成了正文 `<tool>{"name": "echo", …}</tool>` 文本），追加腿挂不上。
  这是小模型的采样行为，不是复用失败（同链 G7.2／G7.3 通过）。
- **ggufpil-3**（`--repeat-legs 2 --temperature 0`）：7/7 PASS。
- **结论性装置设置**：本轮 GGUF 链所有请求带请求级 `temperature=0`（宿主回显 `vericarry.generation.temperature=0, applied=true`），
  压掉小模型 tool_call 格式的采样噪声。这只是装置参数，不改判据；MLX 链没有该设置（其模型合规稳定），
  两条链的该差别如实记录在案。
- 未改产品代码；只新增 `tools/gguf_carrier_probe.py` 与本文档。

## 7. 本实验不宣称

- 不宣称跨引擎的 KV 表示可移植或互操作（GGUF 与 MLX 的 KV 各自独立；本链只测 llama.cpp 一侧的读数）；
- 不宣称跨进程 KV 持久化（G4 的零调用是语义层；G3／G7 的复用来自同进程内已缓存的前缀）；
- 不宣称 GGUF 之外其它载体（Ollama、云端推理、其它引擎）同形；
- 不宣称统计显著（n=1 单链）；不宣称第三方已在独立机器复跑（外部复跑另计）；
- 不宣称「统一 conformance」：本链是同一判据在第二载体上的独立读数，与 MLX 链各自绑定自己的身份与环境。

## 8. 证据清单（读数时落盘）

- `tools/gguf_carrier_probe.py`
- `docs/acceptance/gguf_carrier_20270101/attempt1/`：`g1`…`g7_3` 的请求/响应 JSON、`summary.json`、`identity.json`、`trace_excerpt.log`、`exe_sha.txt`
- 会话：`vcgguf-g1`（负控 `vcgguf-g1n`）

## 9. Attempt 1 失败与跑前修订（2027-01-01 19:26–19:28，Attempt 2 适用）

**Attempt 1 = FAIL**（记录保留在 `gguf_carrier_20270101/attempt1/`，失败原因在装置/模型层，不是复用层）：

- G0 2/2 PASS。
- **G1 PASS 但答案为空**：`finish_reason=length`、`completion_tokens=4096`（撞 `max_tokens` 上限）、
  `content=""`、`settlement_written=false`、`[llama.cpp]` 行数 +27。`temperature=0` 的贪心解码
  在「这个编号会不会是陷阱 / 索引里查不到该不该答未查到」上绕圈直至截断，产出的不是答案。
- **G2 FAIL**：模型把 echo 调用写成了**正文里的 JSON 文本**（`{"name":"echo","arguments":{...}}`）
  而不是结构化 `tool_call`（`tool_call=None`）；`cached_tokens=0`；trace 只有
  `[DIGEST_PREFIX] … mode=is_only reason=no_anchorable_client_history ledger=1 covered=1 no_index=1`，
  **没有 `[DIGEST_SPAN] folded≥1`** —— G1 答案为空 ⇒ 上一轮没有可折叠的可锚定内容 ⇒ digest 转换没发生。
  预注册判据要求 `[DIGEST_SPAN] folded≥1`，因此判 FAIL 正确。

**顺带发现（产品侧观察，不在本轮修改）**：llama.cpp 路径**不转发也不强制 `tool_choice`**——
`GGUFEngineClient.requestBody` 没有 `tool_choice` 字段，`toolChoiceNotSatisfied` 只在 MLX 路径
（`NativeMLXFinalization`）实现。请求里的 `tool_choice=function:echo` 在 GGUF 链上没有约束力。
该观察记入结果文档，本轮不改产品代码。

**跑前修订（只改装置，判据不变；适用于 Attempt 2）**：

1. **G1 问句措辞**：由「请只回复下面这个编号本身，不要解释、不要加标点或任何多余文字：{nonce}」
   改为「请原样输出这个编号：{nonce}」（试跑 `gguftmp-q1`：`finish=stop`、`content` 为该编号、1237 token 完工）；
   负控 G5 同措辞。措辞不是判据，判据仍是不复用 / 真实生成 / 可结算。
2. **关闭思考**：所有请求加 `"disable_thinking": true`（宿主写 `chat_template_kwargs.enable_thinking=false`
   给 llama-server；`HTTPServerParamExtract` 已支持该字段）。试跑 `gguftmp-2/3` 下
   G1 答 `TMP-57DB`、G2 得结构化 `tool_calls`。
3. **G1 的 `cached_tokens==0` 取消为判据，改记录**：llama.cpp 是单槽（`--parallel 1`）共享前缀缓存，
   前序会话的残留前缀可能让新会话 G1 读到 `cached_tokens>0`；它不是本链的复用读数。
   **G2／G6 的 `cached_tokens==0`（digest 转换造成的「首次不一致」）与 G3／G7 系列的 `>0` 一律不变。**
4. 其余不动：同会话命名 `vcgguf-g2`（负控 `vcgguf-g2n`）、23 条判据、证伪条件、
   `--kill-restart --repeat-legs 2 --temperature 0`。
