# Digest 任务集 A/B 预注册（2027-01-02，build 94，llama.cpp / LFM2.5-24B-A2B-GGUF）

**状态**：2027-01-02 跑之前写定。**结果见** [DIGEST_TASK_AB_RESULTS_20270102.md](DIGEST_TASK_AB_RESULTS_20270102.md)。

## 0. 为什么（未做项）

[MiniMax Code 审核的逐条处置](MINIMAX_EVALUATION_20270102.md) 第 1 条：核心效果证据只有渲染层字符口径，缺 token / 延迟 / 成本 / 正确率的端到端评测；建议公开可独立复跑的评测（任务集、模型与 tokenizer、原始提示与摘要、token/延迟/成本变化、答案正确率与失败分类）。
[补充实验结果](MINIMAX_SUPPLEMENT_RESULTS_20270102.md) §4 把「通用任务集 A/B」列为本轮未做。本文件把这个未做项做成一个小而确定的预注册实验。

## 1. 设计与两臂

- **任务集**：12 个两轮任务，4 族 × 3 条（§2）。每条任务的期望答案都是大写编号（可确定性判分）。
- **digest 臂**：每个任务一个会话 `vcab-d-<tid>`，两轮同一 session；第 2 轮请求 `messages` = `[u1, a1, u2]`（a1 是该臂第 1 轮的答案本身）。
  第 1 轮结算后，第 2 轮 VeriCarry 会把第 1 轮折成 turn digest（`[DIGEST_SPAN] folded>0`，is_only 模式 `history_folded`）。
- **raw 臂**：每一步都用**新 session**（`vcab-r-<tid>-1` / `vcab-r-<tid>-2`），`messages` 与 digest 臂同构（第 2 轮同样是 `[u1, a1, u2]`，a1 是 raw 臂第 1 轮答案）。
  新 session ledger 为空 ⇒ `[DIGEST_PREFIX] gate=0 reason=empty_ledger action=keep_original`，原始 history 原样进 prompt。
- **顺序**：每个任务先 raw 后 digest（同一任务相邻，IS 上下文漂移对两臂一致）。
- **两臂相同**：同 `model=local`（GGUF）、同请求字段（`stream:false`，`temperature:0`，`disable_thinking:true`），不设 `max_tokens`；消息措辞逐字相同（`u1`/`u2`）。
- **不改产品行为**，只发 HTTP 请求、读响应 usage 与 trace。

## 2. 任务集（固定；原文与期望答案以 `tools/digest_ab_eval.py` 的 `TASKS` 表为准，与本文同 commit）

| 族 | 条数 | 第 1 轮（u1） | 第 2 轮（u2） | 期望 |
|---|---|---|---|---|
| A `short_code` | 3 | 「请原样输出这个编号：VCAB-…。只输出编号。」 | 「上一轮你输出的编号是什么？只输出编号。」 | 与 u1 同编号 |
| B `list3` | 3 | 「请按顺序原样输出这三个编号，用中文逗号分隔：C1、C2、C3。只输出这三个编号。」 | 「上一轮三个编号里的第二个是什么？只输出它。」 | C2 |
| C `long_question_detail` | 3 | 首行〈设备巡检记录〉+ 设备甲/乙/丙三行（编号各不同）+ 约 400 字材料（设备三行 + 4 条巡检备注），文末「问题：设备甲的编号是什么？只输出编号。」 | 「设备乙的编号是什么？只输出编号。」 | 设备乙的编号 |
| D `long_answer_tail` | 3 | 「请写一段不少于 250 字的中文说明（主题不限），并在最后一行单独写：TAIL-…。」 | 「上一轮最后一行写的编号是什么？只输出编号。」 | TAIL 编号 |

设计意图（跑前写定）：
- A、B 是**短答**对照：turn digest 的「回答要点」是答案首句（≤200 字），编号应保留 ⇒ 预期两臂都对。
- C 是**长问**：turn digest 的「问题」只取**首句**（`firstSentence(joinLines:false)`，≤120 字，遇换行即止）；设备乙的编号在材料第二行 ⇒ 预期 digest 臂丢、raw 臂对。
- D 是**长答**：turn digest 的「回答要点」只取答案首句（≤200 字）；TAIL 编号在答案最后一行 ⇒ 预期 digest 臂丢、raw 臂对。
- 这是**边界探针**，不是通用语义充分性评测：12 条、规则判分、单模型单载体、n=1。

## 3. 判分与指标

**判分**（对每步的 `content`）：
- 归一化：转大写、去空白与中英文标点（`，,。.、:：;；"'\`*_()（）[]【】`）。
- `pass`：期望编号（归一化）是答案（归一化）的子串；B 族第 1 轮要求三个编号都在。
- 失败分类：`empty`（空回复）、`wrong_code`（含形如 `XX-…` 的编号但不是期望值）、`format`（非空但没有编号形状）、`http_error`（非 200 / 异常）。

**每请求记录**：HTTP 状态、墙钟秒（`time.monotonic` 前后差）、`usage.prompt_tokens / completion_tokens / prompt_tokens_details.cached_tokens`、`content` 全文、`vericarry.answer_reuse` / `model_calls`。

**每臂汇总**：第 2 轮（带历史那轮）的准确率按族统计；`prompt_tokens` 均值/中位与 `1 − digest/raw` 节省比；`completion_tokens` 与墙钟中位；失败分类计数。
**成本口径**：本地 GGUF，无货币账单；以 `prompt_tokens` 与 `completion_tokens` 为成本代理（`成本变化 = token 变化`），不报金额。

**装置成立判据（APPARATUS，不过则整轮不算）**：
- 每个 digest 臂第 2 轮：trace 里该 session 至少一条 `[DIGEST_SPAN] … folded>=1`。
- 每个 raw 臂第 2 轮：trace 里该 session 的 `[DIGEST_PREFIX]` 为 `gate=0 … action=keep_original`，且无 `[DIGEST_SPAN]`。
- 两臂都没有 `answer_reuse=true`。
- 全部请求 HTTP 200。

**不设「准确率必须相等」的证伪**：准确率与 token 都是被测量；如实记录任一族上的差异与失败分类。

## 4. 不做 / 不宣称

- 不是通用语义充分性证明（Open Problems #15 不据此关闭）；
- 不覆盖「换机 / 首次启动 / 第三方环境复验」与「升级后状态恢复」；
- 不宣称跨模型、跨载体、跨 tokenizer；不报货币金额。
