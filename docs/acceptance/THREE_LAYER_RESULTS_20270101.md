# 三层统一实验 · 运行结果（2027-01-01，build 93，Attempt 2）

**预注册**：[THREE_LAYER_PREREG_20270101.md](THREE_LAYER_PREREG_20270101.md)（含 §8 跑前修订、§9 Attempt 1 作废）。
**结论（按预注册 §5 判据）**：**链在 S2 / S6 失败——三层未闭合**。
其中 **S4（SIGKILL 后同问句零模型调用取回同答案）通过**、负控 S5 通过；**物理增量前缀复用（S2 / S6）未出现**。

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
