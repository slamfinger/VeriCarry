# Digest 任务集 A/B 结果（2027-01-02，build 94，llama.cpp / LFM2.5-24B-A2B-GGUF）

**预注册**：[DIGEST_TASK_AB_PREREG_20270102.md](DIGEST_TASK_AB_PREREG_20270102.md)（任务集、判据、装置判据跑前写定；本文件不改判据，不改写任何一条记录）。
**逐条处置**：[MINIMAX_EVALUATION_20270102.md](MINIMAX_EVALUATION_20270102.md) 第 1 条与 §4「未做」第 1 项。
**原始记录**：`docs/acceptance/minimax_20270102/ab/`（48 个请求/响应 JSON + `summary.json`）。

**一句话**：装置判据全过（0 fail）；第 1 轮 24/24 全对；第 2 轮（带历史那轮）raw 6/12、digest 5/12 —— 两臂都被**同一类与臂无关的模型失败**（`finish_reason=length`、`completion_tokens=4096`、正文空，推理段 7.8k–13.9k 字符）拖住，所以本轮**没有**观察到预注册预期的「digest 在 C/D 族掉正确率」的方向；token 节省在两臂对比里也只有 −0.8%（系统前缀占 prompt 的大头）。

## 0. 运行身份与命令

- 产品：`main` @ `2765be56`（build 94；本轮只加验收文档与探针，产品代码未改）
- 安装件：`/Applications/VeriCarry.app/Contents/MacOS/VeriCarry`，sha256 `e0005f9a32c5c21aca8d35f7606966696a222b3a8d66c007c52a7d53fdef0ac7`（与 build 94 DMG 内可执行文件同一 hash；ad-hoc）
- 载体 / 模型：llama.cpp `~/.vericarry/bin/llama-server`（pid 97888，`--cache-prompt`）；`LiquidAI/LFM2.5-24B-A2B-GGUF` / `LFM2.5-24B-A2B-Q6_K.gguf`（HF cache）
- 实例：live `~/.vericarry`，`:8000`；运行窗口 **20:46:46 – 21:27:29 +0800**（~40.7 min，48 次请求）
- 采样：请求级 `temperature=0`、`disable_thinking=true`、`stream=false`，不设 `max_tokens`（宿主回显 `vericarry.generation.applied=true`）
- 命令：`python3 tools/digest_ab_eval.py --out docs/acceptance/minimax_20270102/ab`
- 判分与失败分类：见预注册 §3（归一化后子串匹配；`pass` / `empty` / `wrong_code` / `format` / `http_error`）

## 1. 装置判据（预注册 §3「装置成立判据」）

`summary.json` → `apparatus_ok: true`，**0 条失败**（共 26 条判据：12 条 digest 替换 + 12 条 raw 保留 + 2 条全局）：

| 判据 | 读数 | 结果 |
|---|---|---|
| 每个 digest 臂第 2 轮有 `[DIGEST_SPAN] … folded>=1` | 12/12 条都是 `folded=[1, 1]`（渲染两次） | PASS |
| 每个 raw 臂第 2 轮 `[DIGEST_PREFIX] gate=0 … action=keep_original` 且无 `[DIGEST_SPAN]` | 12/12 条都是 `gate=[(0,'keep_original'),(0,'keep_original')] spans=[]` | PASS |
| 两臂都没有 `answer_reuse=true` | `reuse_calls=0` | PASS |
| 全部请求 HTTP 200 | `non200=0`（48/48） | PASS |

所以两臂的「第 2 轮 prompt 里第 1 轮是被折叠替换（digest）还是原样保留（raw）」这一装置条件成立。
**注（与臂无关的观测）**：同一任务两臂第 1 轮的消息逐字相同，但 `prompt_tokens` 并不总相等（例如 B1：raw 2016 / digest 2255；D1：2207 / 2381）。宿主注入的检索摘要随会话与时间变化（IS brief 按查询注入），所以两臂的「系统前缀 + 注入材料」不是逐 token 相同的 —— 这一点在预注册里没有作为判据，如实记录。

## 2. 结果

### 2.1 第 1 轮（无历史）：24/24 全对

两臂各 12 条全部 `pass`（`by_arm_step1`：raw 12/12、digest 12/12）。这一轮两臂的 messages 完全相同（[u1]），只是会话名不同；用于确认任务本身可答、判分器工作正常。

### 2.2 第 2 轮（带历史那轮）逐任务

| 任务 | 族 | raw 第 2 轮 | digest 第 2 轮 | raw prompt/comp/墙钟(s) | digest prompt/comp/墙钟(s) |
|---|---|---|---|---|---|
| A1 | A_short_code | pass | pass | 3176 / 353 / 9.66 | 3025 / 1060 / 22.49 |
| A2 | A_short_code | pass | **empty** | 3123 / 1325 / 30.88 | 3197 / 4096 / 89.88 |
| A3 | A_short_code | **empty** | **wrong_code**（`VCAB-A1X7`） | 3197 / 4096 / 92.85 | 3134 / 2043 / 46.96 |
| B1 | B_list3 | pass | pass | 3123 / 3840 / 93.79 | 3150 / 3176 / 75.54 |
| B2 | B_list3 | **wrong_code**（`BL01-BBB2`） | **empty** | 3152 / 3500 / 84.89 | 3177 / 4096 / 102.79 |
| B3 | B_list3 | **empty** | **empty** | 3057 / 4096 / 102.32 | 2998 / 4096 / 103.05 |
| C1 | C_long_question_detail | pass | pass | 3305 / 312 / 12.03 | 3357 / 663 / 20.65 |
| C2 | C_long_question_detail | pass | pass | 3309 / 299 / 11.82 | 3361 / 997 / 28.98 |
| C3 | C_long_question_detail | pass | pass | 3309 / 695 / 23.48 | 3361 / 524 / 17.94 |
| D1 | D_long_answer_tail | **empty** | **empty** | 2480 / 4096 / 111.56 | 2418 / 4096 / 106.10 |
| D2 | D_long_answer_tail | **empty** | **wrong_code**（`VCAB-B2K9`） | 2875 / 4096 / 113.66 | 2680 / 3560 / 99.27 |
| D3 | D_long_answer_tail | **empty** | **empty** | 3005 / 4096 / 108.85 | 2947 / 4096 / 112.98 |

### 2.3 汇总（第 2 轮，n=12/臂）

| 臂 | pass | 失败分类 | prompt_tokens 均值 / 中位 | completion 均值 | cached 均值 | 墙钟中位 |
|---|---|---|---|---|---|---|
| raw | **6/12** | `empty` 5、`wrong_code` 1 | 3092.6 / 3137.5 | 2567.0 | 0.0 | 88.87 s |
| digest | **5/12** | `empty` 5、`wrong_code` 2 | 3067.1 / 3142.0 | 2708.6 | 0.0 | 82.71 s |

按族（第 2 轮 pass / prompt 均值）：

| 族 | raw | digest |
|---|---|---|
| A `short_code` | 2/3（3165.3） | 1/3（3118.7） |
| B `list3` | 1/3（3110.7） | 1/3（3108.3） |
| C `long_question_detail` | 3/3（3307.7） | 3/3（3359.7） |
| D `long_answer_tail` | 0/3（2786.7） | 0/3（2681.7） |

## 3. 与预注册预期的对照（跑前写定的方向）

预注册 §2 设计意图写了三条方向，实际都没有按该方向出现：

- **A/B 短答对照（预期两臂都对）**：第 2 轮 raw 3/6、digest 2/6。失败不是「编号被摘要吞掉」，而是 10/12 的两个臂各自撞上 `empty`（见 §4）与 2 条 `wrong_code`。
- **C 长问（预期 digest 丢「设备乙」、raw 对）**：两臂都 3/3 全对，digest 臂也答出了 `EQ01/02/03-BETA*`。原因可查：C 的第 1 轮答案（`EQ0x-ALFA*`）被折成摘要后，第 2 轮问的是「设备乙的编号」（在 u1 的材料里），而 digest 臂给出的答案与 raw 臂相同 —— 这一族上折叠后的摘要**没有**丢到设备乙的编号（或者模型从摘要里补出来了）。本轮**不能**区分这两种解释（装置只记了 token 数，没留渲染后的 digest 文本）。所以预注册的「C 会掉」**未复现**，不据此改判据。
- **D 长答（预期 raw 对、digest 丢尾部 TAIL 编号）**：两臂都 0/3。raw 臂 3 条全部 `empty`（`comp=4096`、`finish_reason=length`、推理段 10.3k–11.2k 字符），所以这一族没有给出可解释的终点正确率；digest 臂 2 条 `empty` + 1 条 `wrong_code`（`VCAB-B2K9`，是别的任务的编号）。
- **不设「准确率必须相等」的证伪**（预注册 §3）：只如实报告差异与失败分类。

## 4. 失败分类与根因（读响应 JSON 回填）

- **`empty`（每臂 5 条，第 2 轮共 10/24）**：`content=""`、`finish_reason="length"`、`completion_tokens=4096`、`vericarry.completion="capped"`、`vericarry.settlement_written=false`、`reasoning_len` 7773–13868 字符。这是模型在 `disable_thinking=true` 下仍然产出很长推理段并撞上 4096 的 completion 上限，与臂无关（raw 5 条 / digest 5 条）。与 X1 的 G5 同一现象（[MINIMAX_SUPPLEMENT_RESULTS_20270102.md](MINIMAX_SUPPLEMENT_RESULTS_20270102.md) §1.2）。
- **`wrong_code`（raw 1、digest 2）**：A3 digest 答 `VCAB-A1X7`（A1 的编号）；D2 digest 答 `VCAB-B2K9`（A2 的编号）；B2 raw 答 `BL01-BBB2`（B1 列表的第二个）。都是「有编号形状但不是期望值」，不是格式错。
- **`format` / `http_error`**：0 条。
- **`answer_reuse=true`**：0 条（装置判据）。

## 5. Token / 延迟 / 成本口径

- **第 2 轮 `prompt_tokens`**：raw 均值 3092.6 / 中位 3137.5；digest 均值 3067.1 / 中位 3142.0 → **均值差 −25.5 tokens（−0.8%）**，中位反而 +4.5。逐任务差从 −195（D2）到 +74（A2），12 条里 **6 条 digest prompt 更大**（A2 +74、B1 +27、B2 +25、C1/C2/C3 各 +52）。
- **为什么节省这么小**：这组任务的第 1 轮本身很短（几十到几百 token），而 VeriCarry 每次请求都注入约 2.0k–3.3k tokens 的系统前缀/检索材料，占了 prompt 的绝大部分；把一轮历史从原文换成 digest，差别只在几十到两百 token 的量级。
- **completion**：raw 均值 2567.0 vs digest 2708.6（+5.5%）——被 `empty` 的 4096 封顶响应主导，不是臂的性质。
- **墙钟**（单请求，秒）：raw 中位 88.87 vs digest 82.71；同一族内两边都被 `empty` 拖到 100 s 上下。
- **成本**：本地 GGUF，无货币账单；以 `prompt_tokens` / `completion_tokens` 为代理，不报金额（预注册 §3）。
- **`cached_tokens`**：两臂第 2 轮均值都是 0（每步新 session + 变长前缀，llen 前缀对不上），本轮不给物理前缀复用读数（那不是本实验的判据；见 [KV_INCREMENTAL_REUSE.md](KV_INCREMENTAL_REUSE.md) / [GGUF_CARRIER_RESULTS_20270101.md](GGUF_CARRIER_RESULTS_20270101.md)）。

## 6. 已证 / 未证

**已证（装置 + 本轮读数）**

- 装置成立：digest 臂第 2 轮确实把第 1 轮折成 digest（`folded=[1,1]`），raw 臂第 2 轮确实保留原文（`gate=0 keep_original`、无 `[DIGEST_SPAN]`），无 `answer_reuse`，48/48 HTTP 200。
- 12 条任务的第 1 轮在两臂都 12/12 正确（任务与判分器可用）。
- 第 2 轮两臂的正确率读数：raw 6/12、digest 5/12，失败分类如上；token / 墙钟读数如上。

**未证 / 不宣称**

- 不宣称「digest 与 raw 正确率相等」或「digest 更差/更好」：n=12、单模型、单载体、temperature=0 下仍有 10/24 的封顶空回复，样本量不足以把正确率差归因于 digest。
- 不宣称通用语义充分性：Open Problems #15 不据此关闭（预注册 §4）。
- 不宣称跨模型、跨载体、跨 tokenizer；tokenizer 版本未单列（模型文件名与 HF cache 见 §0），硬件只记到「本机 Apple Silicon macOS」。
- 不覆盖「换机 / 首次启动 / 第三方环境复验」与「升级后状态恢复」。
- 没有记录渲染后的 digest 文本本身（`tools/digest_ab_eval.py` 只读 trace 的 `[DIGEST_SPAN] folded=` 行），所以 §3 里「C 族为什么在 digest 臂也对」的两个解释不能区分。**这是下一轮若要复跑应补的字段**（不改本次记录）。

## 7. 文件清单

- `docs/acceptance/minimax_20270102/ab/<tid>_<arm>_<step>_req.json` / `_resp.json`：48 次请求的请求体与会话 id、响应的 `content` / `finish_reason` / `usage` / `vericarry`（12 任务 × 2 臂 × 2 步）。
- `docs/acceptance/minimax_20270102/ab/summary.json`：装置判据 26 条（`apparatus_ok=true`）、按臂/按族汇总、48 条调用的逐条记录（不含 content 全文，`content_head` 取前 120 字）。
- `tools/digest_ab_eval.py`：本实验的探针与判分器（任务表在 `build_tasks()` 里；预注册 §2 写作「`TASKS` 表」，指同一张表，措辞差）。
