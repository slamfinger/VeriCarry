# MiniMax Code 审核建议 · 补充实验预注册（build 94）

**状态**：2027-01-02 预注册（跑之前写定）。**结果见** [MINIMAX_SUPPLEMENT_RESULTS_20270102.md](MINIMAX_SUPPLEMENT_RESULTS_20270102.md)、处置记录见 [MINIMAX_EVALUATION_20270102.md](MINIMAX_EVALUATION_20270102.md)。

## 1. 来源与问题

2027-01-01 22:48 的 MiniMax Code 会话（`mvs_5f1c4fd04dfe45dbb47603c7851ebd08`）抓取 GitHub API / README / SECURITY.md / CONTRIBUTING.md / ci.yml 后，经外部咨询 gpt-6-luna（high）得到审核结论并结算：

- 核心效果证据只有**渲染层字符口径**（Digest −49.5% / 被替换元素 −64.4% / 单请求中位 −48.1%），缺 **token / 延迟 / 成本 / 正确率**端到端评测；
- build 91 未在装机件发真模型请求、未换机首启复验；ad-hoc 签名未公证；
- `SECURITY.md` 仍写最新版 v2.2.8 (33)（文档漂移）；`CONTRIBUTING.md` 称 macOS targeted-test job 允许失败，但 `ci.yml` 无 `continue-on-error`（文档漂移）；
- 自动答案复用需要**失效传播**证据；Digest 自由文本语义充分性、断连重试前缀保留仍在 Open Problems。

本轮按它的建议补三项**能在本机实证**的实验：
X1 = build 94 装机件真模型请求 + 冷重启 + 零调用复用 + digest 后前缀复用；
X2 = 断连 → 重试的物理前缀保留（Open Problems 第 7 条）；
X3 = 源文件变更 → 失效传播 → 自动答案复用携带机器可读风险提示。
Docs drift 两条直接修文档（不改产品行为）；许可/边界类做静态审计，不当作实验。

## 2. 绑定身份（读数时补齐）

| 项 | 值 |
|---|---|
| 产品 | `main` @ `2765be56` + 本轮验收文档分支（产品代码与 build 94 相同） |
| build | 94（`CFBundleVersion 94`，`CFBundleShortVersionString 2.2.8`） |
| 安装件 | `/Applications/VeriCarry.app/Contents/MacOS/VeriCarry`，sha256 `e0005f9a32c5c21aca8d35f7606966696a222b3a8d66c007c52a7d53fdef0ac7`（与 build 94 DMG 内同一 hash；ad-hoc） |
| 载体 / 模型 | llama.cpp（`llama-server` 子进程），`LiquidAI/LFM2.5-24B-A2B-GGUF`（`LFM2.5-24B-A2B-Q6_K.gguf`，HF cache） |
| 实例 | live `~/.vericarry`，`:8000`（实验会话统一 `vcmm-` 前缀）；`model=local` 已 loaded |
| 采样 | 请求级 `temperature=0` + `disable_thinking=true`（与 GGUF 链 Attempt 2 同装置） |

## 3. X1 · build 94 装机件真模型请求 + 冷重启 + 零调用复用 + 前缀复用

**装置**：直接跑既有 [gguf_carrier_probe.py](../../tools/gguf_carrier_probe.py)（判据与 [GGUF_CARRIER_PREREG_20270101.md](GGUF_CARRIER_PREREG_20270101.md) 相同，不含新增判据）：
`--session vcmm-x1 --kill-restart --repeat-legs 2 --temperature 0 --disable-thinking --out docs/acceptance/minimax_20270102/x1`

| 步 | 判据 |
|---|---|
| G0 | `/v1/models` 200 且 `local.state=loaded, engine=llama, serves=LiquidAI/LFM2.5-24B-A2B-GGUF`；恰好一个 VeriCarry pid、一个 `llama-server` 子进程（含 `--cache-prompt`）；记录 exe sha256 = build 94 |
| G1 | 新会话真实生成：HTTP 200、答含 nonce、`prompt_tokens>0`、`completion_tokens>0`、有 llama.cpp 活动、无 `answer_reuse` |
| G2 | 带 tools/tool_choice 的下一轮：digest 转换（`[DIGEST_SPAN] folded>0`）、首次不一致 `cached_tokens=0`、模型发出 tool_call |
| G3 / G3.2 / G3.3 | 同 turn tool 腿连续三次续接：`cached_tokens>0` 且 `< prompt_tokens`、`[RENDER_SHAPE] action=append` 且 `lcp==prev` |
| G3a | `kill -9` 被接受（rc=0）；旧 pid 消失；端口关闭 |
| G3b | 重开 app 后端口恢复；恰一个新 pid ≠ 旧 pid；同一二进制 sha256；`local.state != loaded`（冷启动） |
| G3c | `POST /v1/vericarry/models/load` 后 `local.state=loaded` |
| G4 | 重发 G1 原问句：`answer_reuse=true`、`model_calls=0`、答案与 G1 相等、无新 `[llama.cpp]` 活动 |
| G5 | 负控：新会话新 nonce → 不得 `answer_reuse`，真实生成 |
| G6 / G7 / G7.2 / G7.3 | 重启后同一条链再来一次：digest 转换 cold → 连续三次续接 `cached_tokens>0` + append |

**证伪**：G0/G1/G2/G3*/G4/G5/G6/G7* 任一不中即该条 FAIL；FAIL 原样保留，不改判据。判据全部来自既有预注册，本轮不新增。

## 4. X2 · 断连 → 重试的前缀保留（Open Problems #7）

**脚本**：`tools/disconnect_retry_probe.py`（新）。两条同形会话、两种断连时机：

| 步 | 动作 | 判据 |
|---|---|---|
| D0 | 身份：`/v1/models`（loaded/llama/serves）、一个 VeriCarry pid、一个 `llama-server` 子进程（`--cache-prompt`）、exe sha256 | 全部成立 |
| D1 | 会话 `vcmm-dc1` / `vcmm-dc2`：新会话真实生成（nonce） | HTTP 200、答含 nonce、`prompt_tokens>0`、`completion_tokens>0`、有 llama 活动、无 `answer_reuse` |
| D2 | 两会话各一轮 tools/tool_choice：digest 转换并拿到 tool_call | 200、tool_call 存在、`cached_tokens=0`、`folded>0` |
| D3a | `vcmm-dc1`：把 D2 后同 turn 的 tool 腿续接请求以 `stream:true` 发出，**0.25 s 后直接关闭 TCP**（预期在 prefill 中） | 无异常；进程存活 |
| D3b | `vcmm-dc2`：同请求 `stream:true`，**读到第一个 SSE `data:` 块后立刻关闭 TCP**（prefill 已提交、生成中） | 无异常；进程存活 |
| D4a / D4b | 各自断连 ~1 s 后**原样重发**同一条非流式续接请求（同 session、同 messages） | HTTP 200；`usage.prompt_tokens_details.cached_tokens > 0` 且 `< prompt_tokens`；`[RENDER_SHAPE] action=append` 且 `lcp==prev`；响应有 tool_call 或非空 content |
| N1 | 负控：全新 session `vcmm-dc3n` 一次性发送同样的 messages 数组（无 ledger → 无 digest 替换） | `cached_tokens == 0`（证明 D4 的 cached>0 只能来自此前已 prefill 的前缀） |

**证伪**：D1/D2 任一不中 → 装置不成立（记录并停止）；D4a 或 D4b 若 `cached_tokens==0` → 该条 FAIL，按原样记录（即 Open Problem #7 仍复现）；N1 若 cached>0 → 负控失败。
**不宣称**：不宣称测了所有断连时机；不宣称跨引擎；n=1 每条。

## 5. X3 · 源文件变更 → 失效传播 → 复用风险提示

**脚本**：`tools/source_invalidation_probe.py`（新）。临时 work root `/tmp/vcmm-src-20270102/plan.md`（文件内容含编号 `VCMM-B8F2`）。

| 步 | 动作 | 判据 |
|---|---|---|
| I0 | 身份同 D0；写临时目录与 `plan.md` | 成立 |
| I1 | `PUT /v1/vericarry/roots {"path":"/tmp/vcmm-src-20270102"}` | 200、返回 `root_id`；`content_settle.settled > 0` |
| I2 | `POST /v1/vericarry/search {"query":"VCMM-B8F2","limit":5}` | 200；命中含 `VCMM-B8F2` 的条目（`kind` ∈ file/note/settlement 之一） |
| I3 | 会话 `vcmm-inv1`，带 `root_ids:[root_id]` 问「Q4 计划里的预算上限编号是什么？只输出编号。」 | 200、答含 `VCMM-B8F2`、无 `answer_reuse`、有 llama 活动 |
| I4 | 同会话原样重发同一问句 | 200、`vericarry.answer_reuse=true`、`model_calls=0`、答案与 I3 相等、无 `risk_notices` |
| I5 | 改 `plan.md`：`VCMM-B8F2` → `VCMM-C4A9`；`POST /v1/vericarry/is/reconcile {"category":"work","max_age_seconds":0}` | 200；`changed ≥ 1`；`invalidated_settlements ≥ 1` |
| I6 | 再原样重发同一问句 | 200、`answer_reuse=true`、`model_calls=0`、答案仍等于 I3（R-42：失效不撤销结果）、`vericarry.risk_notices` 非空且至少一条 `code ∈ {invalidated, upstream_invalidated}`、`detail` 提到 `plan.md` |

**证伪**：I3 答不含编号 → FAIL（模型/检索没把文件带进上下文，装置不成立，照实记录）；I4 无 `answer_reuse` → FAIL；I5 `invalidated_settlements==0` → FAIL（失效未传播）；I6 无 risk_notice 或答案变了 → FAIL。
**不宣称**：不宣称新问句会自动用新值作答（不设该判据）；不宣称跨 root 类别。

## 6. 本轮不做的

- 通用任务集上的 token / 延迟 / 成本 / 正确率端到端 A/B（需要原始 vs digest 两臂和判分规则；本轮 X1/X2/X3 只记录各自请求的 `prompt_tokens` / `cached_tokens` / 墙钟时间与 nonce 正确性，不冒充通用评测）——**另立预注册补做**，见 [DIGEST_TASK_AB_PREREG_20270102.md](DIGEST_TASK_AB_PREREG_20270102.md) / [DIGEST_TASK_AB_RESULTS_20270102.md](DIGEST_TASK_AB_RESULTS_20270102.md)；
- 「换机」真机复验（本轮以 build 94 装机件 + `kill -9` 冷启动 + 既有迁移演练为限）；
- 语义充分性（Open Problems #15 未关闭，本轮不宣称）。
