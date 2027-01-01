# Digest 证据边界（字符压缩 · Token · 召回 · 语义充分性 · 失败回退）

**性质**：证据桥摘要。数字全部来自产品仓既有记录（[README](../../README.md)「证据边界」、[ADR_DIGEST_METRICS_20261214.md](../decisions/ADR_DIGEST_METRICS_20261214.md)、[ACCEPTANCE_EVIDENCE.md](../ACCEPTANCE_EVIDENCE.md) §5）与研究仓的 100 轮实验；本文不新增读数。

**它回答**：Digest 的压缩、召回和回退各层分别证明了什么，哪些话不能说。

**一句话**：字符口径的压缩率已测；L3 来源载体保真由自动门与测试固定；**自由文本摘要的通用语义充分性仍无自动判定，本仓不宣称**。

## 1. 口径分层（引用必须带层与时刻）

| 层 | 读数 | 口径 | 不是 |
|---|---|---|---|
| 渲染层字符 | 2026-12-14 23:58 复算：历史 **−49.4%**、被替换元素 **−64.3%**（22:11 快照：19.0 亿 → 9.6 亿字符，−49.5%；16.0 亿 → 5.6 亿字符，−64.4%）；逐日 −45.5% ~ −54.8%；单请求中位 −48.1%（p10 −19.0%，p90 −61.1%） | 元素折叠前后，不含轮级替换自身节省与 `tool_calls.arguments` | token 节省、KV 命中、TTFT、速度、成本 |
| 窗口 | 8,253 行（23:31 复算为 −49.4% / −64.3%，中位 −47.8%） | 日志窗口随轮转滚动，数值会变；**引用必须带快照时刻** | 固定基准 |
| 上游 usage | 96,061 input tokens / 渲染 23,430 字符（≈4.0 tokens/字符） | 2026-12-12 100 轮实验第 101 轮 needle 请求 | 压缩比 |
| 语义召回 | 字面键覆盖 27/29；needle 裁定后 29/29 | 同上，deepseek-v4.1-flash-1017 臂 | 通用语义充分性 |

- 复现字符读数：`python3 tools/digest_metrics.py`；完整口径见 [ADR_DIGEST_METRICS_20261214.md](../decisions/ADR_DIGEST_METRICS_20261214.md) 与 [裁定落点表](../knowledge/ruling-landings.tsv) 的 R-46（「读数只宣称渲染层的量，不宣称 KV 命中、TTFT、速度或成本」）。
- 折叠量还取决于当时生效的 `tuning.digest*Chars` 预算（默认 900 / 240 / 1200 / 160，启动时读一次），不是产品常量。

## 2. 机制与失败策略（规则版本 v4，2026-12-21）

- **未识别＝回退原文**：`MechanicalDigest` 对没有提取器匹配的形态、提取为空的形态（命名检索零坐标、代码无结构行、文档标题不足 4 个）与行数不足以分段（`minLines`）的腿一律**完整返回源字节**；head/tail 截断兜底（`headTailDigest`，表头 `[leg 未识别 …]`）已删除。`commandDigest` 的命令行头/尾切分不是兜底，保留。
- 测试：`MechanicalDigestTests.testProseIsKeptVerbatim`、`testEmptyExtractionKeepsSourceVerbatim`（`VeriCarryRuntimeContractTests`，23/23 通过）。
- 与裁定的关系：研究仓 R-43（2026-12-12）写的是 head/tail 兜底并加 `[leg 未识别 …]` 标注，旧实现遵守 R-43；v4 是产品侧把失败策略**收紧**为「不能可靠处理就保留原文」，裁定未改，差异记在 [渲染是纯函数](../knowledge/invariants/INVARIANT_RENDER_IS_A_PURE_FUNCTION.md) 当前性。
- **L3 来源载体自动门**：`HTTPServerDigestRendering` 的 `l3_source_parse` / `l3_source_budget`；`TurnDigestText.sourceCarrier` 逐字渲染，解析或预算失败回退原文；`DigestPrefixCompaction.briefPreservingSources` 只保留可携带的载体块。测试：`testL3SourceCarrierRendersVerbatimBesideDigest`、`testMalformedL3SourceFallsBackToRawHistory`、`testL3SourceBudgetFailureKeepsRawHistory`、`testCompactionCarrierBriefSurvivesATightBudget`、`testCompactionCarrierBriefRefusesOnlyWithoutCarryableBlock`。
- **构造不变量**：同输入同输出、重复处理幂等、引用坐标与原文对应、未识别保留原文、摘要必须比原文短（`MechanicalDigest.swift`）。

## 3. 100 轮真实模型实验（2026-12-12，研究仓状态：未裁定）

原始记录：`ES-IS-research:docs/research/prefix/DIGEST_SUFFICIENCY_100TURN_20261212.md`；证据 `ES-IS-research:evidence/digest-sufficiency-20261212/`。

### 3.1 装置

- 安装版 VeriCarry **2.2.8 (28)**，独立 `VERICARRY_HOME`（`runs/digest-sufficiency-20261212/home2`）、独立端口 8010、独立 SQLite。
- 语料：Spike A h100 的 100 轮 TURNS 与 29 键 needle（`turns.json` / `needle.json` / `keys.tsv`，从 `evidence/spike-a-h100-deeppress-20261122` 原样提取）。
- 100 轮 warm 用真实云端 `qwen3.6-flash`，每轮全量历史回传；第 101 轮 needle 在同一 session 内提问。
- **无 IS 块注入**（trace `contextInject bytes=0`）——这是**纯 digest 历史**读数，比生产 normal 路径更严格，不含检索块反馈。

### 3.2 读数

- 折叠链：`turn 100/100`，`digests=100`，`DIGEST_PREFIX gate=1 anchored=100 covered=100 ledger=100`；needle 请求 `raw_chars=156,464` → `decision_out=24,218`；`DIGEST_COMPACTION rendered_chars=23,430`。
- 上游 usage：`input_tokens=96,061`、`output_tokens=987`、`reasoning=654`；≈4.0 tokens/字符（deepseek tokenizer，按字节级中文计）。
- digest 字面键覆盖 **27/29**；缺的两个键（QC-2027-103、RJ-2027-203）都能由问题里的编号规则推出（101 起连续→104；201 起连续→203）。
- needle 召回：第 1 次 `qwen3.6-flash`（83,491 input tokens）退化成重复标题、0 键 → 无效；第 2 次 `deepseek-v4.1-flash-1017`（96,061 input tokens）原始键 27/29，按 nth-match 外部裁定后 **29/29**。

### 3.3 实验自己写明的缺口（不得略去）

1. **答案体 / 工具腿独有且不可推导的事实**没有测到：本语料的生成键都能由问题里的编号规则推出（digest 第一段是问题原文，上限 120 字）。
2. **token 墙**：100 轮已 96,061 tokens；128k 上下文约 130 轮先撞墙，容量与降级要按渲染后 token 数设计，不是字符数。
3. **生产 normal 路径的 IS 块**：本轮为纯 digest（块 0B）；IS 检索块的召回贡献需独立隔离库另测。
4. **模型准入**：同一份 prompt 换模型即退化（qwen3.6-flash 83k 已不稳定），产品不能假定任何模型都能吃折叠后的 prompt。

## 4. L3 九格线（R-25）与已撤销的说法

- 研究仓 R-25（2026-12-10）判旧 L3 九格线夹具（逐字回灌被评字段）**不能作为证据**；扩样预注册作废。R-25 裁定的是**夹具不可用**，不代表产品 Digest 路径失败；该 9/9 读数不作为当前产品证据。
- 随之失效的提法：L3 的「27/29 门」质量门提法已作废（见 [ADR_TOKEN_PREFIX_REUSE_20261122.md](../decisions/ADR_TOKEN_PREFIX_REUSE_20261122.md)）；产品侧只剩源头载体自动门与失败回退（§2）。
- 旧 perf-full-on 的「有界 brief」7/29 是历史压实实验，前提不适用于当前路径，已作废；brief 是项目级自然段，不是长上下文的压缩层。

## 5. 已证 / 未证

| 命题 | 结论 | 依据 |
|---|---|---|
| 字符口径：Digest 把历史文本压掉约一半（2026-12-14 窗口） | 已证（带时刻的渲染层读数） | §1 |
| 未识别 / 空提取的腿回退原文，不截断 | 已证（规则 v4 + 单测） | §2 |
| L3 来源载体的保真：解析 / 预算失败回退原文 | 已证（自动门 + 单测） | §2 |
| 100 轮时 digest 保留问题原文与规则可推的键（27/29 字面，29/29 裁定后） | 已证（该语料、该模型臂；未裁定） | §3 |
| Token 节省比例 / 速度 / KV 命中 | **未证，不宣称** | §1、R-46 |
| 答案体或工具返回里独有、不可推导的事实能否保留 | **未测** | §3.3 |
| 自由文本摘要的通用语义充分性 | **未关闭**（[Open Problems](../knowledge/open-problems/README.md) 第 15 条：部分闭合，通用语义判定未关闭） | — |
| 生产 normal 路径（带 IS 块）的召回 | 未测 | §3.3 |
| 128k 以上的降级 / 模型准入门 | 未定（策略问题） | §3.3 |

## 6. 原始记录

- [README](../../README.md)「证据边界」；[ADR_DIGEST_METRICS_20261214.md](../decisions/ADR_DIGEST_METRICS_20261214.md)；[ACCEPTANCE_EVIDENCE.md](../ACCEPTANCE_EVIDENCE.md) §5；[Open Problems](../knowledge/open-problems/README.md) 第 15 条；[INVARIANT_RENDER_IS_A_PURE_FUNCTION.md](../knowledge/invariants/INVARIANT_RENDER_IS_A_PURE_FUNCTION.md)。
- 研究仓：`ES-IS-research:docs/research/prefix/DIGEST_SUFFICIENCY_100TURN_20261212.md`；`ES-IS-research:docs/research/records/CORRECTIONS_20261210_L3_NINE_CELL.md`；`ES-IS-research:evidence/digest-sufficiency-20261212/`。
