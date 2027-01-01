# 三层统一实验预注册（当前基线 · build 93）

**状态**：2027-01-01 预注册，**尚未运行**。读数后补（只追加，不改判据）。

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

## 3. 步骤（单链，n=1）

| 步 | 动作 | 判据（必须全中） |
|---|---|---|
| S0 | 写隔离 home 的 `config.json`（APIPort=8321、mlx、本机模型），起进程 A，等 `[READY]` | 端口 8321 `/v1/models` 200 |
| S1 | A：`POST /v1/chat/completions`（`model=local`）发一个带一次性 nonce 的问句，让模型原样回 nonce | HTTP 200；回答含 nonce（不要求逐字相等）；库里落下结算 |
| S2 | 读 trace / 回执取 `settlement_id`（或本轮结算标识） | 能定位一条已结算对象 |
| S3 | `kill -9` A，确认端口释放、进程消失 | 端口不再监听 |
| S4 | 在同一 `VERICARRY_HOME` 起进程 B（冷启动，等 `[READY]`），再发同一问句（`model=local`） | 响应 `answer_reuse=true`、`model_calls=0`、答案与 S1 相等 |
| S5 | 同 session 发一轮续接（追问、让模型继续答） | trace 中 `reuse=true` 且 `cacheHitTokens>0`（`mode=prefix`）；同一窗口可见 `[ELEMENT_PREFIX]` 或 `DIGEST_*` 的替换记录 |

## 4. 负控（至少 1 条，防「服务器给啥都叫复用」）

- **N1**：进程 B 上发一个**未结算的新问句**（同 session 或新 session）→ 不得出现 `answer_reuse=true`；必须真实走模型（trace 有非零 `promptTokens`）。

## 5. 证伪条件

- S4 若 `answer_reuse=true` 但 `model_calls>0`，或返回答案与 S1 不等 → **失败**；
- S4 若 `answer_reuse` 缺席（发生了模型调用）→ **失败**（说明零调用消费未跨进程成立）；
- S5 若 `cacheHitTokens=0` / `reuse=false` → **失败**（说明物理增量复用未发生）；
- 任一负控出现 `answer_reuse=true` → **失败**。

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
