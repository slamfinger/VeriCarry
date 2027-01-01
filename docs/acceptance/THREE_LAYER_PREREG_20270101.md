# 三层统一实验预注册（当前基线 · build 93）

**状态**：2027-01-01 预注册；同日**跑前修订**（见 §8）、Attempt 1 作废（§9）、原装置 Attempt 2（§1–§6 的初版判据未通过，装置缺陷见结果文档 §7）；改用同 turn tool 腿续接后，Attempt 5／6 闭合；**预注册重复续接复跑 Attempt 10（§12）14/14 PASS**。完整结果见 [THREE_LAYER_RESULTS_20270101.md](THREE_LAYER_RESULTS_20270101.md)。

## 1. 问题

在**当前产品基线**（不用 2026-12-27 已撤除的 `/v1/responses` 续接扩展字段）上，三层能否在同一条链里闭合：

1. **L1 物理 + 语义**：真实本地模型生成并结算；
2. **L2 语义**：进程被 SIGKILL 后，新进程经 IS 语义消费拿回同一答案（零模型调用）；
3. **L3 物理**：随后的一次续接请求里，Digest 替换发生且推理后端上报物理前缀复用（`cacheHitTokens`）。

对应云端再评价「当前代码基线的完整三层实验」。

## 2. 绑定身份（读数时补齐）

| 项 | 值 |
|---|---|
| 产品提交 | `main` @ `3f3d7597`（bump build to 93；父 `5009e8ca`） |
| build | 93（`CURRENT_PROJECT_VERSION = 93`，`MARKETING_VERSION = 2.2.8`） |
| DMG | `VeriCarry-v2.2.8-93-303d436d.dmg`，23,943,094 bytes，sha256 `9253be8d28704506f57ffe36586f7e478292b69b71f7b0e4eda114e8d873bb39` |
| 安装件 | `/Applications/VeriCarry.app/Contents/MacOS/VeriCarry`，sha256 `303d436d63cb79ab273558726a48e666ce5b460e0cd53ac4f9d4adf51cf86034`（与 DMG 内同一 hash；ad-hoc 签名） |
| 载体 / 模型 | 本机 MLX Native，`ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`（HF cache 已有） |
| 装置 | 隔离 `VERICARRY_HOME=/tmp/vc3l/home`（独立 sqlite / 日志），独立端口 8321（不碰 live `~/.vericarry` 与 8000） |

## 3. 步骤（单链，n=1；跑前修订版，见 §8）

运行环境：**live 实例**（`~/.vericarry`，`:8000`，模型 `local` 已 loaded，见 §8）。请求的 `user` 字段统一带 `vc3l-` 前缀便于回查。

| 步 | 动作 | 判据（必须全中） |
|---|---|---|
| S0 | 记录 `GET /v1/models`（`local` state=loaded）、`/v1/vericarry/env`、进程 PID 与二进制 sha256 | `/v1/models` 200 且 `local.state=loaded` |
| S1 | A（进程 P1）：`POST /v1/chat/completions`（`model=local`）发带一次性 nonce `VC93-7F3A` 的问句，要求只回编号 | HTTP 200；回答含 `VC93-7F3A`；trace 出现本轮 `[MLX]` 行（`cacheHitTokens=0`，`reuse=false` 或首轮无复用） |
| S2 | A：同会话第 2 轮（`messages` = 问 1 + 答 1 + 追问） | trace：`[ELEMENT_PREFIX]`（`replaced>0`）或 `DIGEST_*` 替换记录出现，且紧随的 `[MLX]` 行 `reuse=true` 且 `cacheHitTokens>0`（`mode=prefix`） |
| S3 | `kill -9` P1，确认端口释放、进程消失 | 端口 8000 不再监听 |
| S4 | 重开 `/Applications/VeriCarry.app`（进程 P2，冷启动）；如模型未 loaded，先 `POST /v1/vericarry/models/load {"id":"ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit"}` 等 `state=loaded`（只载权重，不生成）；再发**与 S1 完全同文**的问句（`model=local`） | 响应 `answer_reuse=true`、`model_calls=0`、答案含 `VC93-7F3A` 且与 S1 相等；trace 无本轮 `[MLX]` 生成行 |
| S5 | P2：**负控 N1** —— 发一个未结算的新问句（`vc3l-n1`，nonce `VC93-9D41`） | 响应**不得**出现 `answer_reuse=true`；真实生成（trace 有非零 `promptTokens` 的 `[MLX]` 行），回答含 `VC93-9D41` |
| S6 | P2：N1 同会话第 2 轮（追问） | trace `reuse=true` 且 `cacheHitTokens>0`（`mode=prefix`）——重启之后物理增量复用仍成立 |

## 4. 负控（至少 1 条，防「服务器给啥都叫复用」）

- **N1**：进程 B 上发一个**未结算的新问句**（同 session 或新 session）→ 不得出现 `answer_reuse=true`；必须真实走模型（trace 有非零 `promptTokens`）。

## 5. 证伪条件

- S2 或 S6 若 `reuse=false` / `cacheHitTokens=0` → **失败**（物理增量复用未发生）；
- S4 若 `answer_reuse=true` 但 `model_calls>0`，或返回答案与 S1 不等 → **失败**；
- S4 若 `answer_reuse` 缺席（发生了模型调用）→ **失败**（说明零调用消费未跨进程成立）；
- S5 若出现 `answer_reuse=true` → **失败**（负控）。

判据不看事后解释：跑完再改判据视为作废重跑，并保留原记录。

## 6. 装置与证据清单（读数时落盘）

- `home/logs/native_mlx_trace.log`（L1/L3 的 `[MLX]`、`[ELEMENT_PREFIX]`、`[DIGEST_*]` 行，截取关键行入仓并给 sha256）
- S1 / S4 的 HTTP 响应体（脱敏后入仓；带 `answer_reuse` / `model_calls` / `settlement_id` 字段）
- 进程 A/B 的 PID、启动参数与环境（`VERICARRY_HOME`、端口）、二进制 sha256
- 一份 `receipt.json`：时间、命令、判据逐条 true/false、结论

## 7. 本实验不宣称

- 不宣称跨载体（GGUF）或跨引擎的普遍支持（只在本机 MLX 一条载体上）；
- 不宣称 KV 持久化（`NativeMLXPrefixPool` 是进程内前缀表示池，进程死即失；本实验测的是「语义跨进程存活 + 之后重建出的新前缀复用」）；
- 不宣称统计显著（n=1 单链）；不宣称 `es/consume` 路由路径（本轮走 `model=local` 自动答案复用；若顺手也测 `es/consume`，另记，不替换主判据）；
- 不宣称 build 91/92 的读数；只绑定 build 93 及其二进制 hash。

## 8. 跑前修订（2027-01-01，未运行前）

1. **运行环境**：用户已在**本机 live 实例**启动本地 MLX 模型（`GET /v1/models`：`local` → `ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`，`state=loaded`），模型 35B 重复装载不划算。本轮用 live 实例（`~/.vericarry`，`:8000`）做实验，不另起隔离 home。隔离 home（`:8321`）方案留给公开复现装置，本轮不跑。**live 库会写入带 `vc3l-` 前缀的实验轮次**，其余数据不动。
2. **步骤重排**：原 S4 是 `answer_reuse` 零调用轮，不产生新的 KV（无模型调用就没有经过模型的前缀）；在原 S5 直接续接不可能命中物理前缀。故把**物理复用轮移到同一进程的相邻两轮**（S2：S1 后同会话第 2 轮；S6：S5 负控后同会话第 2 轮），并保留 S4 的零调用跨进程判据与 S5 负控。判据本身不变（`reuse=true` + `cacheHitTokens>0`；`answer_reuse=true` + `model_calls=0`；负控不得 reuse）。
3. **模型装载**：S4 允许在发问前先 load 模型权重（不生成、不计 `model_calls`）——重启后进程内模型未加载，不 load 则请求无法到达 IS 复用判定。

## 9. Attempt 1 作废与跑中修订（2027-01-01 17:08–17:10，作废重跑）

**Attempt 1 = 作废**（装置缺陷，不是产品失败）：S1／S2 的 `/v1/chat/completions` 未带 `session_id`。
HTTPServer Identity Resolution（`HTTPServer.swift` `resolveExecutionIdentity` 规则 5）对没有显式 Session
的请求 mint `openai-request:<uuid>` 请求级身份，按设计不参与跨请求 KV 复用。读数为：
S1 `[MLX] session=8dfa39/main … mode=cold cacheHitTokens=0 promptTokens=887`；
S2 `[MLX] session=41a1ea/main … reuse=false cacheHitTokens=0 mode=cold promptTokens=2916`；
两次 `[ELEMENT_PREFIX] elements=0 replaced=0`。两轮落在不同 request-scoped 会话里，物理复用判据无法评估。
原样保留响应与 trace 快照（工作区 `attempt1_void/`）。

**修订（只改装置，不改判据）**：本实验所有 chat 请求体都带显式 `"session_id": "vc3l-…"`
（`RequestIdentityRules.resolveExplicitSession` 读 `session_id`；S2／S6 的第二轮与第一轮共用同一
`session_id`）。重跑完整链 S0–S6，记作 Attempt 2；Attempt 2 换用新 nonce `VC93-4M8P`
（负控 `VC93-6B2D`），避免命中 Attempt 1 已结算的问句。

## 10. 追加复跑（Attempt 7，跑前）：重复续接臂

**目的**：在已经闭合的 Attempt 5／6 装置上，补验「Digest 转换后首次不一致、之后**每次都**一致可复用」，
避免一次命中被误读为单次偶然。原 S0–S7 判据不变；只增加同 turn 内的 tool 腿续接次数。

**装置**：与 §8／Attempt 6 相同（build 93 live 实例、本机 MLX、`--kill-restart`）。
脚本加 `--repeat-legs 2`：S3 之后在同一 turn 追加两次 tool 腿（S3.2／S3.3），
S7 之后在同一 turn 追加两次 tool 腿（S7.2／S7.3）。每个追加请求都追加「模型刚返回的
assistant tool_call + 对应 tool 结果」，不开启新 turn、不结算、不写新 digest。

**追加判据（每次续接都必须全中）**：

1. 请求 HTTP 200，且 trace 出现且仅出现一条新的 `[MLX]` 行；
2. `reuse=true`、`cacheHitTokens>0`、`mode=prefix`；
3. 响应 `usage.prompt_tokens_details.cached_tokens>0`；
4. 该步对应的 `[RENDER_SHAPE]` 为 `action=append`（`lcp=prev`）。

**边界**：仍为 n=1 链（Attempt 7 单独记 n=1，不以次数冒充统计显著）；仍是同进程内的
tool 腿续接；不改变「重启后首个 digest 转换是一次 miss」的结论，也不宣称跨进程 KV 持久化。

## 11. 追加复跑（Attempt 8，跑前）：修正装置 + 强制 tool_choice

**前一轮（工作目录 attempt9）作废**：该次 S3 后模型返回纯文本而非 tool_call，追加臂无法挂接；
S6 的 assistant 输出含 `echo\n\n`，原脚本在组装 S7 历史时硬编码了 `content=""`，导致 S7 的前缀
在 assistant 处与缓存不符而冷 prefill。两处都是**探针装置缺陷**，不记作产品失败。

**修正**：

1. 历史拼接保留模型返回的原始 assistant `content` 与 `tool_calls`（不再硬编码空串）；
2. `--force-tool-choice` 对 S3／S7 及追加续接请求施加 `tool_choice=echo`，确保每次续接都有
   tool_call 供下一腿挂接；`tool_choice` 是解码约束，不进入消息正文。

**判据**：与 §10 相同；另要求 S3／S7／追加续接的响应带 tool_call（否则无法构成 tool 腿）。
其余身份、边界与 §10 相同。

## 12. 追加复跑（Attempt 10，跑前）：用 tool 结果引导下一腿

**Attempt 9（工作目录 attempt11，探索性，未按本节预注册）** 先试了「在 tool 结果末尾附下一腿
echo 指令」，14/14 PASS（S3／S3.2／S3.3 与 S7／S7.2／S7.3 均 reuse=true，命中 3336→3423→3508
与 3336→3423→3506）。因未预先写入本节，只作为装置可行性的探索读数，不替代预注册复跑。

**本轮（Attempt 10）预注册**：

- 装置：build 93 live 实例、本机 MLX、`--kill-restart --repeat-legs 2`；**不使用**
  `--force-tool-choice`（上轮 `function:echo` 被模型违反时产品按合同返回 422，见 §11）。
- 引导：在 S2 的 tool 结果、S3 的 tool 结果、S6 的 tool 结果、S7 的 tool 结果末尾附
  「请立即再次调用 echo，参数 text 取下一 nonce」；这是请求尾部新增的 tool 结果文本，
  不改写已缓存前缀，也不新增 user turn / 结算 / digest。
- 判据：§10 四条（每次续接 HTTP 200、且仅一条新 `[MLX]`、`reuse=true`、`cacheHitTokens>0`、
  `mode=prefix`、`usage.cached_tokens>0`、`[RENDER_SHAPE] action=append`）。
- 预期：S2／S6 仍为 digest 转换后的首次 cold；S3／S3.2／S3.3 与 S7／S7.2／S7.3 为逐次 append 命中。
- 边界：n=1 预注册链；tool 结果为探针装置文本，不宣称真实工具语义；不宣称跨进程 KV。

## 13. 追加复跑（Attempt 11，跑前）：重启断言补强（fail-closed）

**触发**：云端再评价指出探针 `--kill-restart` 有缺口——未检查 `kill -9` 返回值，未断言旧 PID
消失、端口关闭，也未断言新 PID ≠ 旧 PID（旧进程仍在时服务照样 200，会把「没重启」判成 PASS）。

**装置变更（只加断言，不改判据）**：`tools/three_layer_probe.py` 的 `--kill-restart` 块增加：

- S3a（4 条）：kill 前 `pgrep -x VeriCarry` 恰一个 PID；`kill -9` 返回码 0；旧 PID 在 10 s 内消失
  （`ps -o stat=` 非 `Z` 视为存活）；`GET /v1/models` 在 10 s 内不再 200（端口 8000 已释放）。
- S3b（3 条新增）：重开后 `GET /v1/models` 200 时 `pgrep` 恰一个新 PID 且 `!=` 旧 PID；新进程
  `ps -o comm=` 指向的二进制 sha256 与旧进程相等；`models/load` 之前 `local.state != loaded`（冷启动）。
- S3c 与 S4–S7 判据与 §10/§12 相同。

**判据**：§12 的 14 条 + 本节新增 7 条（S3a 4 条 + S3b 3 条）= 21 条全部 PASS；任一新断言失败即整链 FAIL（fail-closed）。

**边界**：同 §12（build 93 live、本机 MLX、n=1 预注册链）；只加断言，不改变装置行为
（仍 SIGKILL → 重开 → `models/load` → S4…S7）。
