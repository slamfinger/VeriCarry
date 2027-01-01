# 三层统一实验 · 运行结果（2027-01-01，build 93）

**预注册**：[THREE_LAYER_PREREG_20270101.md](THREE_LAYER_PREREG_20270101.md)（含 §8 跑前修订、§9 Attempt 1 作废、§10–§12 追加复跑）。

**最终状态（2027-01-01 18:31，Attempt 10）**：**三层链闭合，且 digest 转换后的「首次不一致、之后每次可复用」在预注册复跑中成立**。
- L1：真实本地模型生成并结算；
- L2：SIGKILL 冷重启后同问句 `answer_reuse=true`、`model_calls=0`、答案相等、无新 `[MLX]` 行；
- L3：digest 转换点先出现一次 cold，随后同一 turn 的连续三次 tool 腿续接全部 `reuse=true`、`mode=prefix`、`[RENDER_SHAPE] action=append`，`cacheHitTokens` 递增（`3328→3410→3493`；重启后 `3334→3418→3502`）。

**补充（2027-01-01 19:06，Attempt 11）**：同一条链在补强 fail-closed 重启断言（kill rc / 旧 PID 消失 / 端口关闭 / 新 PID ≠ 旧 PID / 同一二进制 sha256 / 冷启动）后复跑，21/21 PASS，见 §14。

**历史（Attempt 2，原装置）**：下面 §1 记录的是「每请求一个 turn」装置，S2/S6 必然 raw↔digest 改写而 cold，**装置错，不是物理层不会复用**；§7–§9 改用同 turn tool 腿续接后闭合，§13 为重复续接的最终预注册复跑。

## 0. 运行身份

- 产品：`main` @ `3f3d7597`（build 93），`/Applications/VeriCarry.app/Contents/MacOS/VeriCarry` sha256 `303d436d63cb79ab273558726a48e666ce5b460e0cd53ac4f9d4adf51cf86034`
- 运行环境：live 实例（`~/.vericarry`，`:8000`，进程 P1 pid 36762；§8 修订）
- 模型：`local` → `ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`（MLX Native，loaded）
- 时间：2027-01-01 17:12:44 – 17:19:06（+0800）；Attempt 1（作废）17:08–17:10
- 证据：`docs/acceptance/three_layer_20270101/attempt2/`（响应 JSON、trace 摘录）

## 1. 逐条判据与读数

| 步 | 判据 | 实际读数 | 判定 |
|---|---|---|---|
| S0 | `/v1/models` 200 且 `local.state=loaded` | 200，`local` = ornith…，state=loaded | PASS |
| S1 | HTTP 200；答案含 `VC93-4M8P`；trace 有本轮 `[MLX]` 行 | HTTP 200（6.6 s）；答 `VC93-4M8P`；usage `prompt_tokens=1035 completion_tokens=8 cached_tokens=0`；`[MLX] session=a1/main messages=1 … reuse=false ttft=2467ms cacheHitTokens=0 cacheEff=0.00 mode=cold promptTokens=1035` | PASS |
| S2 | trace `[ELEMENT_PREFIX] replaced>0` 或 `DIGEST_*` 替换 + 随后 `[MLX] reuse=true cacheHitTokens>0 mode=prefix` | `[MLX] session=a1/main messages=3 … reuse=false ttft=2513ms cacheHitTokens=0 cacheEff=0.00 mode=cold promptTokens=3181`（usage `prompt_tokens=3181`）；`[DIGEST_PREFIX] gate=1 anchored=1 covered=1 ledger=1`；`[DIGEST_SPAN] span=in_place folded=1 kept=3 need=2 prefix_messages=0 prefix_chars=0`；`[ELEMENT_PREFIX] elements=0 replaced=0 bytes_in=0 bytes_out=0 total_in=9478 total_out=9478`；`[RENDER_SHAPE] prev=0 cur=3 lcp=0 action=first`；`[IS] contextInject … bytes=909 → 6909` | **FAIL** |
| S3 | `kill -9` 后端口不再监听、进程消失 | 17:15:18 `kill -9 36762`；`PORT CLOSED`；pgrep 空 | PASS |
| S4 | 重启后同问句 `answer_reuse=true`、`model_calls=0`、答案与 S1 相等；trace 无本轮 `[MLX]` 生成行 | P2 pid 37687；`POST /v1/vericarry/models/load` → 202 → 12.0 s 后 `state=loaded`；同问句 HTTP 200（0.04 s）；答 `VC93-4M8P`；`vericarry={answer_reuse:true, model_calls:0, settlement_id:"D8001776-A724-470E-A64F-FFF807AE387B", source_state_id:"chat-a22cfdad-e210-4211-8526-eebb15772be9", demand_id:"c8d2ffe7f677318a795eef7a9172503c20464b1e50af020269f21b19516ce578"}`；trace `[TURN_FOLDED] … disposition=fingerprint basis=same_question_answer`、`[IS_REUSE] settlement=D8001776-A72 demand=c8d2ffe7f677 state=chat-a22cfda model_calls=0`；无 `[MLX]` 生成行 | PASS |
| S5 | 负控：新问句不得 `answer_reuse`；真实生成、含 `VC93-6B2D` | HTTP 200（8.1 s）；答 `VC93-6B2D`；usage `prompt_tokens=1178`；无 `answer_reuse` 字段；`[MLX] session=n1/main messages=1 … reuse=false cacheHitTokens=0 mode=cold promptTokens=1178` | PASS |
| S6 | 重启后同会话第 2 轮 `reuse=true cacheHitTokens>0` | usage `prompt_tokens=3309`；`[MLX] session=n1/main messages=3 … reuse=false cacheHitTokens=0 mode=cold promptTokens=3309`；`[ELEMENT_PREFIX] elements=0 replaced=0`；`[RENDER_SHAPE] prev=0 cur=3 lcp=0 action=first` | **FAIL** |
| 附加 R1/R2 | （非预注册判据）`/v1/responses` 通道同 session `vc3l-r1` 两轮 | R1：`input_tokens=1282`，`[MLX] session=r1/main mode=cold promptTokens=1282`；R2：`input_tokens=3884`，`[MLX] … reuse=false cacheHitTokens=0 mode=cold promptTokens=3884`，`[ELEMENT_PREFIX] elements=0`，`[RENDER_SHAPE] prev=0 cur=4 lcp=0 action=first` | FAIL（同形） |

## 2. 结论（只写预注册允许说的）

1. **语义层（L2）在 build 93 上是通的**：进程被 SIGKILL、冷重启后，同问句由 IS 语义复用路径零模型调用取回**同一答案**（S4：`answer_reuse=true`、`model_calls=0`、0.04 s、`settlement_id` 与 S1 同源；trace 无模型生成行），且负控（S5）证明零调用不是「什么都复用」。
2. **物理层（L3）在本装置上没通过**：无论 `/v1/chat/completions`（S2、S6）还是 `/v1/responses`（R2），第二轮都是 `reuse=false cacheHitTokens=0 mode=cold`。trace 给出的线索一致：
   - `[RENDER_SHAPE] prev=0 … lcp=0 action=first`（会话没有可接续的 render ledger；与 build 47 Codex CLI 读数的 `prev=630 cur=632 lcp=630 action=append` 不同）；
   - `[ELEMENT_PREFIX] elements=0 replaced=0`（助手文本没有被元素折叠成 prefix 替换）；
   - `[IS] contextInject` 在第 2 轮从 909 B 变为 6909 B（注入块随首轮结算增长，前缀内容改变）。
   这三者任一都足以让原生前缀门判 cold；本次未进一步定位到单一根因，**不把「装置/场景不匹配」写成「产品不会复用」**——build 47/49 的旧读数在它们自己的场景里仍然成立，但不在本实验的判据之内。
3. 按预注册 §5：**三层统一链未闭合**。结论是「在 build 93 + 本机 MLX + 无工具调用短会话的装置下，物理增量前缀复用未复现」。

## 3. 预注册之外的观察（不改判据）

- S1 的 `usage.cached_tokens=0`；S4 的 `usage` 字段为空（零调用无 usage）。
- S4 的复用在**换进程后**成立；S5/S6 负控在同进程内两次冷 prefilling（`reuse=false`）。
- build 93 模型装载耗时 12.0 s（35B MLX，重启后 `state=on_disk` → load → loaded）。

## 4. 下一步（未做）

- 找「可被复用」的前缀形态：例如带工具调用轮 / 更长多轮 / 与 build 47 同构的会话，使 `[RENDER_SHAPE]` 出现 `action=append` 且 `[ELEMENT_PREFIX] replaced>0`；或先查 render ledger 的 `prev` 为何是 0（什么时候落账）。
- 若要在公开装置上通过，需把「会话形态、模型、build、二进制 hash、判据、负控、作废记录」一同写进预注册，再跑新 attempt；不改本次结果文档。

## 5. 证据清单

| 文件 | 内容 |
|---|---|
| `three_layer_20270101/attempt2/s1_resp.json` `s2_resp.json` `s4_resp.json` `s4_load_resp.json` `s5_resp.json` `s6_resp.json` `r1_resp.json` `r2_resp.json` | 各步 HTTP 响应体原样 |
| `three_layer_20270101/attempt2/trace_excerpt.log` | 2027-01-01 17:12:40–17:19:20 之间 `vc3l-*` 会话与对应 `[MLX]` 行（143 行，过滤后） |
| `three_layer_20270101/attempt2/s0_exe_sha.txt` | 装机二进制 sha256（与 §0 一致） |
| 工作区（不入仓）：`attempt1_void/`、`attempt2/s3_kill_time.txt` 等 | Attempt 1 作废快照；kill 时刻 |

## 6. Attempt 3（诊断补跑，2027-01-01 17:57–17:58，非预注册判据）

为了看 `[RENDER_SHAPE]` 何时能从 `action=first` 变成 `append`，在同一 build 93 / live 实例上做了一组带
「会话形态」的诊断（session `vc3l-b1`，3 条消息起：`u0` 算术题、`a0` 答案、`u1` 带 nonce 的问题）：

- T1：`messages=3`，`[MLX] session=b1/main … reuse=false cacheHitTokens=0 mode=cold promptTokens=1407`；
  `[ELEMENT_PREFIX] elements=1 replaced=0`（助手短文本未被元素折叠改写）。
- T2：`messages=5`（把 T1 的回答原样回传 + 追问），
  `[RENDER_SHAPE] session=vc3l-b1 prev=3 cur=5 lcp=3 action=append` —— **append 出现了**；
  但 `[MLX] reuseMiss count=true fp=true prefix=false`、
  `[MLX] prefixMismatch index=3 role=assistant`、
  `prefixDiff index=3 … stored(role=assistant,len=192) incoming(role=assistant,len=98) stored='根据协议第6条…' incoming='[Earlier turn t1 digest]'`；
  结果仍是 `reuse=false cacheHitTokens=0 mode=cold promptTokens=4018`。
- 读法：进程内已有同 session 的历史（`history=4 incoming=5`），匹配卡在 index 3 —— 引擎里存的是
  T1 的**原文**回答，而本轮 digest 把回传的 assistant 消息**折叠成了 digest**，两者字节不等 → 前缀门判 false。
  也就是说：要复用需要「上一轮 assistant 的入账字节」与「本轮渲染后的字节」一致；本装置的 digest 折叠
  改变了它（build 47 的读数里 `[ELEMENT_PREFIX] replaced=1` 之后仍 `reuse=true`，差别在 fold 的时机/条件）。
- 判据未变：物理层仍未通过。证据：`three_layer_20270101/attempt3/`（2 个响应 + 50 行 trace 摘录）。


## 7. Attempt 4（2027-01-01 18:16，修正装置：同一 turn 内的工具腿续接）

**为什么 Attempt 2 / 3 的装置永远无法通过**：build 93 在 settle 时立刻写 digest（`[DIGEST_WARM] … wrote=1`），
下一个请求就把上一 turn 折成 `[Earlier turn tN digest] …`（或非末元素的 `[Earlier turn tN]` 指针），
同时 IS 上下文块跟着「当前问题」那条 user 消息走（消息 0 → 新问题位置）。因此「一个请求走完一个 turn」
的装置下，每次请求的渲染字节都和上一次引擎入账的历史不同 —— 每次都是一次 raw↔digest 转换。
代码注释写明这种转换「rewires committed bytes once per transition (engine message-prefix reuse miss)」
（`VeriCarry/Protocol/Wire/HTTPServerDigestRendering.swift`），转换之后同 turn 的续接才是 append-only 复用。
所以本文件 §1／§6 以及 Attempt 3、Attempt 5（`vc3l-c1`）的失败是**装置形态**决定的，不是产品不复用。

**修正装置**：同一个 turn 内、不产生新 digest 的续接 —— 工具腿（assistant `tool_calls` → `tool` 回执）。
`[SETTLE_SKIP] wire=chat reason=tool_leg … settlement_written=0 turn_index=0` → 不结算、不写 digest；
渲染 = 上一轮渲染 + 追加（`[RENDER_SHAPE] action=append lcp=prev`）→ 引擎 prefix gate 通过。

**身份**：同 build 93 / 同装机二进制 `303d436d…` / live 实例 `:8000` / `model=local`（`ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`）/
session `vc3l-f1`（新会话，含 `tools=[echo]` 与 `tool_choice` 强制）；6 次 `POST /v1/chat/completions`，18:16:06–18:16:57。

| 步 | messages | 渲染（trace） | 引擎读数（`[MLX] session=f1/main` 行） |
|---|---|---|---|
| S1 | 1 | `action=first`（无 digest） | `reuse=false cold promptTokens=918 ttft=1788ms cacheHitTokens=0` |
| S2 | 3 | `DIGEST_SPAN folded=1`（turn 1 → `[Earlier turn t1 digest] …`）；IS 注入从消息 0 移到消息 2；`RENDER_SHAPE prev=0 cur=3 action=first` | `reuseMiss prefix=false index=0`：stored len 1704 `[Information Space] 已结算并…` vs incoming len 1348 `[VeriCarry IS 消费协议] v20 …` → `reuse=false cold promptTokens=3258 ttft=3136ms` |
| S3 | 5 | `RENDER_SHAPE prev=3 cur=5 lcp=3 action=append`；`[ELEMENT_PREFIX] legs=1 replaced=0` | **`reuse=true ttft=150ms cacheHitTokens=3289 cacheEff=0.99 mode=prefix promptTokens=24`**（usage `cached_tokens=3289`） |
| S4 | 7 | `DIGEST_SPAN folded=4`（turn 2 → `[Earlier turn t2]` 指针）；`RENDER_SHAPE prev=5 cur=7 lcp=3 action=diverged` | `reuseMiss prefix=false index=3`：stored assistant toolcall len 0 vs incoming `[Earlier turn t2]` len 17 → `reuse=false cold promptTokens=5688 ttft=4754ms` |
| S5 | 9 | `RENDER_SHAPE prev=7 cur=9 lcp=7 action=append` | **`reuse=true ttft=349ms cacheHitTokens=5758 cacheEff=1.00 mode=prefix promptTokens=24`**（usage `cached_tokens=5758`） |
| S6 | 11 | `RENDER_SHAPE prev=9 cur=11 lcp=9 action=append` | **`reuse=true ttft=529ms cacheHitTokens=5882 cacheEff=1.00 mode=prefix promptTokens=18`**（usage `cached_tokens=5882`） |

**读法（只写本链读数）**：build 93 + 本机 MLX 上，digest 替换之后**首次请求不一致**（raw↔digest 转换，prefix 门 false，整段冷 prefill），
**转换之后同一 turn 内的续接请求连续命中物理前缀**（`reuse=true`、`mode=prefix`、`cacheEff≈1.0`、`promptTokens=24/18` = 只算增量）。
S4→S5→S6 说明命中不是一次性的：S5、S6 连续两次命中（第二次命中在 S5 的渲染之上继续 append）。

**边界（不宣称）**：
- 本链没做 SIGKILL／跨进程那一段（L2 的 `answer_reuse=true model_calls=0` 见 §1 S4，未在本链重跑）；
- n=1 会话、6 请求、单模型（本机 MLX）、单 build（93）；
- 「每次」的范围是「一次 raw↔digest 转换之后、下一个 turn 的 digest 落地之前」的续接；新 turn 的 digest 落地后会有一次新的转换 miss（S4 即此形）；
- 仍不宣称 token 节省比例/时延收益的统计口径，只报引擎上报的 `cacheHitTokens` 与 usage `cached_tokens`。

**证据**：`three_layer_20270101/attempt4/`（f1_s1…f1_s6 的请求/响应 JSON + 138 行 trace 摘录，含 6 条 `[MLX] session=f1/main` 行、2 条 `reuseMiss`/`prefixDiff`、渲染形状与 digest 行）。


## 8. Attempt 5（2027-01-01 18:21–18:22，修正装置下的三层统一链，build 93 live）

**身份**：build 93，`/Applications/VeriCarry.app` sha256 `303d436d63cb79ab273558726a48e666ce5b460e0cd53ac4f9d4adf51cf86034`；
live 实例（`~/.vericarry`，`:8000`）；模型 `local` = `ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`；
进程 P1 pid 37687 →（18:21:28 `kill -9`）→ 18:21:40 重开 P2 pid 40970 → 18:21:45 `POST /v1/vericarry/models/load` → 18:21:57 `state=loaded`；
会话 `vc3l-g1`（G1–G4）与 `vc3l-g1n`（负控 + 重启后 L3）。

| 步 | 进程 | 请求 | 读数（trace `[MLX]` 行 / 响应） |
|---|---|---|---|
| G1 | P1 | `vc3l-g1` 1 msg，nonce `VC93-G1Q7` | `reuse=false ttft=6174ms cacheHitTokens=0 mode=cold promptTokens=2715`；答 `VC93-G1Q7` |
| G2 | P1 | 3 msgs（+q2，带 `tools=[echo]`、`tool_choice=echo`） | digest 转换（`DIGEST_SPAN folded=1`，turn 1 → `[Earlier turn t1 digest]`）→ `reuse=false ttft=3333ms promptTokens=3300`；返回 tool_call `call_0a66a64d78644f069041e959e14cdf01` |
| G3 | P1 | 5 msgs（+assistant tool_call + `tool` 回执） | `RENDER_SHAPE append lcp=3` → **`reuse=true ttft=152ms cacheHitTokens=3331 cacheEff=0.99 mode=prefix promptTokens=24`**（usage `cached_tokens=3331`） |
| G4 | P2 | 重发 G1 的同一请求（完全同文） | `answer_reuse=true`、`model_calls=0`、`settlement_id=4C732212-75CB-4609-841B-19176C458202`、`demand_id=93083d4e…`，答案 `VC93-G1Q7`（与 G1 相等，0.04 s）；trace `[TURN_FOLDED] disposition=fingerprint` + `[IS_REUSE] … model_calls=0`；该时刻**无 `[MLX]` 行** |
| G5 | P2 | 负控 `vc3l-g1n` 新问句 nonce `VC93-G1Z3` | 无 `answer_reuse`；`reuse=false ttft=6376ms promptTokens=2711`；答 `VC93-G1Z3` |
| G6 | P2 | 3 msgs + tools（`tool_choice=echo`） | digest 转换 → `reuse=false ttft=3311ms promptTokens=3300`；返回 tool_call `call_ed4f4cbe8f5941c3a5ba6716edbeaa16` |
| G7 | P2 | 5 msgs（+tool_call + `tool` 回执） | **`reuse=true ttft=152ms cacheHitTokens=3331 cacheEff=0.99 mode=prefix promptTokens=24`**（usage `cached_tokens=3331`） |

**判读**：
1. **L1** 真实本地模型生成并结算（G1–G3；G4 的 `settlement_id` 4C732212 消费同一 `demand_id` 93083d4e…）。
2. **L2** SIGKILL → 冷重启 → 重新载权重之后，同问句 `answer_reuse=true`、`model_calls=0`、答案与 G1 相等、trace 无模型行（G4）；负控 G5 不得复用、真实生成。
3. **L3** digest 替换后的物理前缀复用：G2（digest 转换，首次不一致，cold 3300）→ G3 `reuse=true cacheHitTokens=3331`；重启后再一次 G6（cold 3300）→ G7 `reuse=true cacheHitTokens=3331`。

**边界**：n=1 链；单模型（本机 MLX）、单 build 93、单二进制 hash；G3/G7 的命中发生在同一 turn 的 tool 续接（无新 settle、无新 digest），新 turn digest 落地仍会有一次转换 miss（§7 S4）；重启后的 G7 命中来自同进程内 G6 的 prefill，**不宣称跨进程 KV 持久化**；不宣称统计显著。

**证据**：`three_layer_20270101/attempt5/`（g1_s1…g1_s7 的 14 个请求/响应 JSON、kill/restart/load 时刻、exe sha、138 行 trace 摘录）。


## 9. Attempt 6（2027-01-01 18:23–18:24，脚本复跑 n=2：`tools/three_layer_probe.py`）

仓内脚本 `python3 tools/three_layer_probe.py --session vc3l-h1 --kill-restart --out <dir>` 在同一 build 93 / live 实例上复跑 §8 的链
（新会话 `vc3l-h1`、负控 `vc3l-h1n`、nonce 随机）。10 条判据全部 PASS，脚本退出码 0。

| 步 | 判据 | 读数 | 判定 |
|---|---|---|---|
| S0 | `/v1/models` 200，`local.state=loaded` | 200，loaded | PASS |
| S1 | 真实生成、无 `answer_reuse`、答含 nonce | `reuse=false cold promptTokens=2701`，答 `VC93-78CF` | PASS |
| S2 | digest 转换（首次不一致） | `reuse=false cold promptTokens=3300`，tool_call `call_f499602727b14f20a2adcc30f20cd15f` | PASS |
| S3 | tool 续接复用 | `reuse=true cacheHitTokens=3331 cacheEff=0.99 mode=prefix promptTokens=24`（usage cached 3331） | PASS |
| S3b/c | SIGKILL → 重开 → 载权重 | 监听 200；`local.state=loaded` | PASS |
| S4 | 重发 S1：`answer_reuse=true`、`model_calls=0`、答案同 S1、无 `[MLX]` 行 | settlement `ECDF31D6-F07C-4909-AEE4-66F027F2793B`，same_answer=true，mlx_lines 3→3 | PASS |
| S5 | 负控：无 `answer_reuse`、真实生成 | `reuse=false cold promptTokens=2724`，答 `VC93-C1CF` | PASS |
| S6 | 重启后 digest 转换 | `reuse=false cold promptTokens=3297` | PASS |
| S7 | 重启后 tool 续接复用 | `reuse=true cacheHitTokens=3328 cacheEff=0.99 mode=prefix promptTokens=24` | PASS |

这是 §8 的第二次独立会话复跑（n=2）：同形读数（3331 / 3328 的差来自随机 nonce 的分词长度）。
证据：`three_layer_20270101/attempt6/`（14 个请求/响应 JSON、`summary.json`、135 行 trace 摘录）。

## 10. Attempt 7（工作 attempt9，作废：探针装置缺陷）

时间 18:26，会话 `vc3l-k1`，`--repeat-legs 2`（无引导文本、无强制 `tool_choice`）。
**作废原因（不记作产品失败）**：

1. S3 的模型响应只返回文本 `VC93-258A`、没有 `tool_calls`，追加腿无法挂接，S3.2 未发出请求（`http=None`）；
2. S6 的 assistant 输出为 `content="echo\n\n"` + tool_call，但旧脚本硬编码 `content=""` 组装 S7，导致 S7 前缀在 assistant 处不匹配，`[MLX]` 读成 cold `promptTokens=3355`、`cacheHitTokens=0`。

原样保留在 `work` 工作区（不入仓主证据）；后续脚本已改为保留模型返回的原始 `content`。

## 11. Attempt 8（工作 attempt10，无效：tool_choice 合同拒绝）

时间 18:27–18:28，会话 `vc3l-m1`，尝试用 `tool_choice=function:echo` 强制下一腿。
产品按 tool-choice 合同在模型未调用 echo 时返回 422 `tool_choice_not_satisfied`（S3、S7.2），trace 有
`[MLX] toolChoiceNotSatisfied choice=function:echo toolCalls=0`。**这是产品合同行为，不是物理复用失败**；
该轮同样不作主证据。其中 S7（未强制、保留 content 后）已读到 `reuse=true cacheHitTokens=3333`。

## 12. Attempt 9（工作 attempt11，探索性，未预注册）

时间 18:29–18:30，会话 `vc3l-n1`。在 tool 结果末尾附下一腿 echo 指令（请求尾部文本，不改缓存前缀），
`--repeat-legs 2`、不带 `tool_choice`。14/14 PASS：
`S2 cold 3304 → S3 3336 → S3.2 3423 → S3.3 3508`；重启后 `S6 cold 3304 → S7 3336 → S7.2 3423 → S7.3 3506`。
S4 `answer_reuse=true`、`model_calls=0`、settlement `AC103E7D-649C-46E8-AC76-02350AD747AE`。
因未先写入预注册，只作装置可行性读数；正式复跑见 §13。

## 13. Attempt 10（预注册复跑，正式证据；证据目录 `attempt10/`）

时间 18:30:37–18:31:37，会话 `vc3l-p1`（负控 `vc3l-p1n`），build 93，二进制 sha256
`303d436d63cb79ab273558726a48e666ce5b460e0cd53ac4f9d4adf51cf86034`；
`python3 tools/three_layer_probe.py --session vc3l-p1 --kill-restart --repeat-legs 2 --out <dir>`，
不含 `--force-tool-choice`。**14 条判据全部 PASS，退出码 0。**

| 步 | 进程 | 读数 | 判定 |
|---|---|---|---|
| S0 | P1 | `/v1/models` 200，`local.state=loaded` | PASS |
| S1 | P1 | 答 `VC93-DCBD`；`reuse=false cold promptTokens=2814` | PASS |
| S2 | P1 | digest 转换，tool_call `call_df34b5…`；`reuse=false cold promptTokens=3297` | PASS |
| S3 | P1 | `reuse=true cacheHitTokens=3328 mode=prefix`；`RENDER_SHAPE 3→5 lcp=3 append` | PASS |
| S3.2 | P1 | `reuse=true cacheHitTokens=3410 mode=prefix`；`RENDER_SHAPE 5→7 lcp=5 append` | PASS |
| S3.3 | P1 | `reuse=true cacheHitTokens=3493 mode=prefix`；`RENDER_SHAPE 7→9 lcp=7 append` | PASS |
| S3b/c | P2 | SIGKILL → 重开 → `models/load` → `state=loaded` | PASS |
| S4 | P2 | 重发 S1：`answer_reuse=true`、`model_calls=0`、答案同 S1、`mlx_lines 5→5`；settlement `07BF1723-0E57-4ABD-8A27-A5E7E8334E1F` | PASS |
| S5 | P2 | 负控答 `VC93-8D5F`；无 `answer_reuse`；`reuse=false cold promptTokens=2826` | PASS |
| S6 | P2 | 重启后 digest 转换：`reuse=false cold promptTokens=3303` | PASS |
| S7 | P2 | `reuse=true cacheHitTokens=3334 mode=prefix`；`RENDER_SHAPE 3→5 lcp=3 append` | PASS |
| S7.2 | P2 | `reuse=true cacheHitTokens=3418 mode=prefix`；`RENDER_SHAPE 5→7 lcp=5 append` | PASS |
| S7.3 | P2 | `reuse=true cacheHitTokens=3502 mode=prefix`；`RENDER_SHAPE 7→9 lcp=7 append` | PASS |

**判读**：digest 转换（S2/S6）各产生一次 cold 是预期的「首次不一致」；转换完成后，同一 turn 内的
每一次 tool 腿续接都命中已缓存前缀（`action=append`，`cacheEff=0.98–0.99`），并且在 SIGKILL 冷重启
之后重新成立。三层（真实生成与结算 → 跨进程零调用语义取回 → 物理前缀增量复用）在同一条预注册链上闭合。

**边界**：仍为本机 MLX、单 build 93、单二进制、单模型；n=1 预注册链（§12 为未预注册的同类复跑）；
追加腿的 tool 结果为探针写入的引导文本；不宣称跨进程 KV 持久化（重启后由重新 prefill 建立新前缀，
之后在同一进程内复用）；不宣称统计显著。

**证据**：`three_layer_20270101/attempt10/`（s1…s7_3 请求/响应 JSON、`summary.json`、169 行 trace 摘录、exe sha）。

## 14. Attempt 11（预注册复跑，补强重启断言；证据目录 `attempt11/`）

时间 19:05:44–19:06:43，会话 `vc3l-q1`（负控 `vc3l-q1n`），build 93，二进制 sha256
`303d436d63cb79ab273558726a48e666ce5b460e0cd53ac4f9d4adf51cf86034`；
`python3 tools/three_layer_probe.py --session vc3l-q1 --kill-restart --repeat-legs 2 --out docs/acceptance/three_layer_20270101/attempt11`；
预注册见 [PREREG §13](THREE_LAYER_PREREG_20270101.md)（**只加断言，不改判据**）。**21 条判据全部 PASS，退出码 0。**

| 步 | 进程 | 读数 | 判定 |
|---|---|---|---|
| S0 | P1 | `/v1/models` 200，`local.state=loaded` | PASS |
| S1 | P1 | 答 `VC93-315A`；`reuse=false cold promptTokens=2841` | PASS |
| S2 | P1 | digest 转换，tool_call `call_3d47c2…`；`reuse=false cold promptTokens=3304` | PASS |
| S3 | P1 | `reuse=true cacheHitTokens=3336 mode=prefix`；`RENDER_SHAPE 3→5 lcp=3 append` | PASS |
| S3.2 | P1 | `reuse=true cacheHitTokens=3423`；`5→7 lcp=5 append` | PASS |
| S3.3 | P1 | `reuse=true cacheHitTokens=3510`；`7→9 lcp=7 append` | PASS |
| S3a | P1 | kill 前唯一 PID `41901`；`kill -9` rc=0；旧 PID 消失；`GET /v1/models` 非 200（端口已释放） | PASS |
| S3b | P2 | 1.3 s 后 listener 回来；新 PID `44534` ≠ `41901`；exe sha 同上；`models/load` 前 `state=on_disk` | PASS |
| S3c | P2 | `models/load` → `state=loaded` | PASS |
| S4 | P2 | 重发 S1：`answer_reuse=true`、`model_calls=0`、答案同 S1、`mlx_lines 5→5`；settlement `93430FE6-3437-4466-9288-918469CB2C39` | PASS |
| S5 | P2 | 负控答 `VC93-793E`；无 `answer_reuse`；`reuse=false cold promptTokens=2831` | PASS |
| S6 | P2 | 重启后 digest 转换：`reuse=false cold promptTokens=3304` | PASS |
| S7 | P2 | `reuse=true cacheHitTokens=3336`；`RENDER_SHAPE 3→5 append` | PASS |
| S7.2 | P2 | `reuse=true cacheHitTokens=3421`；`5→7 append` | PASS |
| S7.3 | P2 | `reuse=true cacheHitTokens=3505`；`7→9 append` | PASS |

**判读**：与 §13 同一结论；新增的 fail-closed 重启断言全部通过——旧进程确实消失、端口确实关闭、
新进程 PID 不同且跑的是同一二进制提交的同一文件（sha256 相等）、重启后模型确为冷启动
（`state=on_disk` 之后才 `models/load`）。「旧进程还在→服务仍 200→被判成重启成功」的假阳性路径，
现在会被 4 条 S3a 断言加上 S3b 的 PID/sha/冷启动断言判 FAIL。

**边界**：同 §13（本机 MLX、单 build 93、单二进制、单模型、n=1 预注册链）。本次 S1 前模型处于
30 s idle 挂起态，先 `resume_started→resume_done`（4.2 s）再 prefill；只记读数，不改判据。

**证据**：`three_layer_20270101/attempt11/`（s1…s7_3 请求/响应 JSON、`summary.json`（新增 `restart`
段：`pid_before`/`pid_after`/`kill_rc`/`seconds_kill_to_listener`/`exe_sha_before`/`exe_sha_after`/
`state_before_load`）、225 行 trace 摘录、exe sha）。
