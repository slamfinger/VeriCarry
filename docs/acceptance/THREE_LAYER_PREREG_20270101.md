# 三层统一实验预注册（当前基线 · build 93）

**状态**：2027-01-01 预注册；同日**跑前修订**（见 §8）并运行 Attempt 1（作废，§9）、Attempt 2。**结果见 [THREE_LAYER_RESULTS_20270101.md](THREE_LAYER_RESULTS_20270101.md)**（链在 S2/S6 失败；S4/S5 通过）。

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
