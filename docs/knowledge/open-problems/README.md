# Open Problems

本页仅登记当前产品中有证据支持、尚未关闭的问题；关闭须有对应验收读数。证据原件保留在原位置，本页不复制内容。

**基线：2026-11-10（补登 2026-11-10 审核提出的采集侧四项与本地 GGUF 身份）。** 云端 provider 代理已于 2026-11-03 从产品源码移除。旧代理“外部转发真机 E2E 缺失”不再作为当前产品问题；其历史合同和证据继续保留供追溯。

第 8–14 条由 2026-11-10 云端审核提出，已在源码逐条核对确认。**第 8–14 条已全部处理**：第 8、9、10、11、12、13 条已修复，第 14 条已接线（回归用例见各自条目）；据此移出本表，证据原文见文末「已关闭（保留证据）」，编号不复用。

**2026-11-15 补登第 3 条**：断连路径的终止态（`ad63021` #94）与停机遗留的启动清扫（`close-stranded-turns`）均已落地，包测试 469/469；安装版强杀重启已实证（`pending` → `abandoned`，`closed=1`）；断连成对 trace 已于 2026-11-15 06:10 取得（真实客户端 Codex Desktop，行 8368 `detached`，`r=a5b38a` 全链可对号）；第 3 条据此移出本表，证据原文见文末「已关闭（保留证据）」，编号 3 不复用。

**2027-01-03 关闭第 15 条（命题撤回，不是修复）**：审核认定「Digest 自由文本摘要的通用语义充分性」本身不是 Digest 应承担的正确性命题——有损摘要不可能对任意任务 / 使用条件 / 尚未出现的未来问题充分，产品也从未承诺过这件事；研究侧据此把课题改问「有损 Digest 能否保持真实性（faithfulness）」，并保留「保留性 / 任务相关遗漏」作为单独一条观察线（`ES-IS-research:docs/research/records/REFRAME_20270103_DIGEST_FAITHFULNESS.md`，2027-01-03）。本条按「撤回该问题」关闭，**不是**「已证明充分」，也**不是**「已修复」；原证据原文移入文末「已关闭（保留证据）」，编号 15 不复用。产品侧 L3 来源载体门与失败回退原文策略不变、仍由原测试固定；研究侧在该课题下已记录 1 类真实性失真（`diffDigest` 把上下文行计为删除，`+4 -13` vs `+4 -6`，idx 101/104），属真实性问题、不属本条，另行处理。

| # | 问题 | 状态 | 证据 / 边界 |
|---|---|---|---|
| 1 | 自动答案复用的条件与冻结刷新成本 | **部分修复 · 残余只剩成本读数** | R-35（2026-12-12）撤销了「本轮 resolve 的 demandID 必须等于历史答案绑定的 demandID」：IS 结果复用不再以 demand identity 为门，`reusableAnswer` 只硬拒记录缺失与内容为空；上游失效、来源变化、内容改写按 R-42 随带风险提示（`settlementFreshnessGate` + `riskNotices`）复用，不再默认拒绝。2026-11-08 的冻结缺口（`ISContextLedger.stabilize` 与当前候选分叉时复用门读冻结快照）已由分叉时整轮刷新修复（`frozenRefresh=1`），同批留 Chat/Responses 隔离回归。**残余**：冻结刷新频率与前缀成本的时间读数仍无；字节读数已有（`tools/digest_metrics.py`，见 README「已测量的读数」），不替代时间读数。 |
| 4 | 本地路径缺少 `request_id` / `source_provider` | 未关闭 / 待裁定 | 同合同 §10；字段当前仅由历史外部数据合同路径使用 |
| 5 | Agent 类别（后台 rollout、内部记账等）的 `thread_source` 取证与检索资格 | 未关闭 | 同合同 §9；类别值及资格规则尚未完整取证 |
| 6 | W4 校准样本污染 | 独立问题未关闭 | prefill 时间门控路线已撤销；撤销不是修复，样本污染仍需独立处理 |
| 7 | 断连→重试的前缀保留 / 冷 prefill 不匹配 | 未关闭，待安装版验收 | [取消与 prefill ADR](../../decisions/ADR_LOCAL_OFFLINE_PREFILL_AND_CANCEL_20261030.md)：build 31 detach / bounded orphan 实现已落地；真机前缀保留路径未成立 |

## 使用规则

- 只有在修复前后证据满足对应范围时才关闭问题，并链接验收读数。
- 冻结证据（`docs/lessons/`、`ES-IS-research:docs/research/`）不因索引精简而删除或改写。
- 不将已撤销路线列为当前产品待办；不把测试层通过扩大为安装版或第三方 Agent 通过。

## 已关闭（保留证据）

本表只登记尚未关闭的问题。下面保留已关闭条目的证据原文，不再随表维护；编号不复用。

### 第 15 条 · Digest 自由文本摘要的通用语义充分性

**已关闭（2027-01-03）· 关闭类型：命题撤回（不是修复，不是已证明）。**

原证据原文（关闭前表格原文，保留）：

> 产品侧 L3 source carrier 已有自动门：`TurnDigestText.sourceCarrier` 逐字渲染，解析 / 预算失败回退原文（`HTTPServerDigestRendering` 的 `l3_source_parse` / `l3_source_budget`、`DigestPrefixCompaction.briefPreservingSources`），并由 `TurnDigestReceiptTests`、`DigestPrefixSubstitutionTests`（`testL3SourceCarrierRendersVerbatimBesideDigest`、`testMalformedL3SourceFallsBackToRawHistory`、`testL3SourceBudgetFailureKeepsRawHistory`）与 `DigestPrefixCompactionPureTests` 固定。机械摘要侧的失败策略同口径：未识别形态、提取为空、行数不足以分段一律完整回退原文（规则版本 v4，2026-12-21，`MechanicalDigestTests.testProseIsKeptVerbatim` / `testEmptyExtractionKeepsSourceVerbatim`）；这约束的是失败策略，不构成语义充分性判定。研究仓 R-25（2026-12-10）判的是旧 L3 九格线夹具逐字回灌被评字段、不能作为证据；它不代表产品 Digest 失败，扩样预注册作废。**仍未关闭的是自由文本摘要超出 carrier 的通用语义充分性自动判定**；本仓只宣称 L3 载体保真与渲染层字符读数（`tools/digest_metrics.py`），不宣称通用语义充分性。**2027-01-02 起研究侧单独立项**：`ES-IS-research:docs/research/digest-sufficiency/TOPIC_DIGEST_SEMANTIC_SUFFICIENCY_20270102.md`（Q0–Q5 研究问题、起点读数、可证伪假设、判定口径、下一步；不关闭本条、不改产品行为）。

**关闭理由**：本条问的是「Digest 对任意后续任务是否足够」——无界的全称命题，不是产品承诺，也不该由有损表示承担；继续作为 open problem 等于先加一项从未承诺的义务再要求证明。2027-01-03 研究侧把命题重定为**真实性（faithfulness）**（digest 只对自己实际写出的陈述负责）并保留**保留性 / 任务相关遗漏**作为单独观察线，见 `ES-IS-research:docs/research/records/REFRAME_20270103_DIGEST_FAITHFULNESS.md`。

**边界**：本关闭不表示「Digest 充分」，也不表示「已修复」；产品侧 L3 载体保真与失败回退原文仍由既有测试固定（见上原文）。研究侧在该课题下已记录 1 类真实性失真（`MechanicalDigest.diffDigest` trim 后把以 `- ` 开头的上下文行计为删除：`+4 -13`，源真值 `+4 -6`；idx 101/104），属真实性问题、**不属本条**，另行处理。历史记录（release notes、验收记录、ADR）里「第 15 条仍开 / 通用语义充分性未关闭」的表述以当时日期为界，不再是当前状态。

### 第 2 条 · 已结算答案在后续同 scope 请求中的消费资格与安装版 replay 证据

**已关闭（2026-12-21）**。

关闭读数：

- **安装版真实请求（build 42，`PACK_v2.2.8-build42_20261218.md`）**：对已结算问句再次 `POST /v1/chat/completions`（`model=local`）→ `answer_reuse=true`、`model_calls=0`、带 `settlement_id`。
- **本地真实流量 trace**：`~/.vericarry/logs/native_mlx_trace.log.2/.3` 在 2026-12-17 02:49–02:50 与 2026-12-18 14:23–14:25 记录 `[IS_REUSE] settlement=... demand=... model_calls=0 candidate_demand=...`；12-18 窗口对应安装版 build 42。
- **自动化回归**：`ChatAnswerReuseHTTPTests`（含流式 `testStreamingExactRepeatIsServedWithoutModelCall`、`testChangedCurrentDemandStillServesTheSettledAnswer`）、`ResponsesAnswerReuseHTTPTests`（含 `testExactRepeatIsServedWithoutModelCall`、`testStreamingRepeatIsServedWithoutModelCall`、`testDifferentProducerIdentityStillReusesSettledText`）与 `GenerationCompletionRealModelE2ETests.testNaturallyCompletedTurnSettlesAndReusesWithoutModelCall`（真实 MLX 模型，`answer_reuse=true` / `model_calls=0` / `settlement_id` 对齐）。
- **边界**：这些读数证明同 scope 已结算答案在后续请求中可复用且零模型调用；仍不把 `[COMPACT_ANSWER]`、后台标题复用或 Qoder 的 `memPoolHit` 混入这一结论。

**2026-12-15 原未关闭分析（保留）**：[IS 外部轮次合同](../../architecture/IS_EXTERNAL_TURN_CONTRACT_20261030.md) §10：该窗口未观测同 scope 后续消费。§11.1 的 `replay=1` 是检索上下文复用标记，不是答案结算消费；§11.3 的 `model_calls=0` 后台标题/建议复用是跨日、跨 scope 的历史观察，不能代替同 scope 受控验收。Qoder 的 24408-token `memPoolHit` 是物理前缀/KV 加速，也不是 IS 语义答案复用。**更正（2026-12-14 外部审核；2026-12-15 复核）**：本机账本这 82 条 `information_reuse_events` 的 76 个 `session_id` 中，带标签的来自测试与探针——`info-…` 出自 `ImportedTurnLedgerTests`，`t1-complete-…` / `t1-capped-…` 出自 `GenerationCompletionRealModelE2ETests`，其余为 `ab-on/off-…`、`lh-/h50-on/off-…`、`probe-shape-…`、`anchor-probe-…`、`pe-e1-…`、`qoder-e1-…`、`mcp-…` 等一次性探针；裸 UUID 不全是测试：17 个裸 UUID 中 14 个有聊天记录（其余 3 个 0 行），其中至少 10 条的来源结算是真实答复（如 `01a1f809` 2026-11-20 的“PR #295 的 CI 队列里，让我确认是否卡住。”），其余为探针/压力测试输出或上下文注记，因此这 82 条不能整体读作测试，也不能一概否认真实流量下的复用。**没有一条属于 2026-12-13/14 实际服务 Codex 的会话**（最晚复用事件 2026-12-12 23:35）；同一本机账本里该会话有 6,710 条 `chat_messages` 与 383 条轮摘要（2026-12-15 读取），却在复用表 **0 行**。同库 `settlement_consumptions` 仅 **7 行**，全部落在 2026-10-26 19:46–20:19 的同一段 A/B 实验里（`demand_class=exact-repeat`，`canonical_text` 为字面量 `b7 exact repeat…` / `c0 exact repeat…`）——该表为空不等于复用表没有真实事件。真实流量里确有零模型调用路径，但机制不同：`[COMPACT_ANSWER] … model_calls=0`（截至 2026-12-15 保留日志 40 次，全部来自主会话；12-13/14 两天 16 次）是 VeriCarry 用 IS 直接回答客户端的**压缩请求**，按实现「本地合成的答复不是模型回复，不进响应历史」，与答案复用短路（响应体 `vericarry.answer_reuse`）不是同一机制，不得合并计为同一证据。尚缺的是同 scope 的受控安装版 replay 验收；不得把不同层次的 replay / reuse 合并为同一证据。

### 第 3 条 · 客户端断连后本地轮仍停留在 `pending`，存储状态未表达请求已结束

**已修复（断连 2026-11-07 · 停机遗留 2026-11-15 安装版实证 · 断连成对 trace 2026-11-15 06:10）· 已关闭。**

原状（§10，2026-10-30）：取消的本地轮 id 244 停在 `pending`，行状态不反映「该请求已死」。修法一（`ad63021` #94）：chat/responses 四条处理器退出时按出路终止自己写的那条 `pending` 行——客户端断开 → `detached`、运行期取消 → `cancelled`、其它未完成 → `failed`，行仍不进 `committed`，检索口径不变（`chatIndexRows` 只读 `committed`）。修法二（本轮）：进程在轮次中途结束（退出/崩溃/挂起）时没有处理器能执行，行会永久 `pending`，且同文本重试会**复用**该行；launch bootstrap 新增第 3 步 `close-stranded-turns`，`closeStrandedPendingTurns(launchedAt:)` 把「创建时间早于本次启动」的本地 `pending` 行置 `abandoned`（不冒充 `failed`/`cancelled`，仍不可检索），只按时间界判定，因此碰不到本进程正在服务的轮。验收：`testStrandedPendingTurnsCloseAtLaunchAndLiveTurnsSurvive`（旧行→`abandoned`；启动后的行仍 `pending`；重复调用返回 0；`abandoned` 行不可检索；同文本重试新建行）；包测试 469/469。现库只读拷贝 dry-run：14 条历史 `pending`（11 条 2026-10-30、3 条 2026-11-09）全部转 `abandoned`，`committed` 7336 条不变。**边界**：2026-11-15 之前库里那 11 条 `detached` / 2 条 `cancelled` 仍只能证明「断连会落到终止态」，不能逐条对号到某一次断连（当时未开客户端头取证）；成对读数只有下面 2026-11-15 06:10 这一条。`abandoned` 已进安装版并实证（`e5378ca2`，2026-11-15）：生成中 `kill -9` → 行仍 `pending`，重启 1 s 内变 `abandoned`，bootstrap 报告 `close-stranded-turns closed=1`，其余 standing 计数不变；同文本重试新建行、不复用该行；清扫假设单写者（两进程共用库时，后启动者会放弃先启动者的在途行）；**断连成对验收（2026-11-15 06:10，真实客户端 Codex Desktop 0.169.0-alpha.11.1，`responses` 线）**：`[CLIENT] originator="Codex Desktop"`（06:09:59）→ `[PROTOCOL] peerClosed r=a5b38a`（06:10:16，客户端在预填中途被 `kill -9`）→ `[DETACH] stop=1 r=req-a5b38a7f reason=generation_contended`（06:10:19，重试进入准入，孤儿让位）→ `[LC] RELEASED r=a5b38a s=01a1dc reason=detached_by_client`（06:10:24）→ `[CHAT_TURN_TERMINAL] session=01a1dc state=detached committed=0` → `chat_messages` 行 8368 `turn_state='detached'`；`ES-IS-research:tools/trace_row_pair.py` 报 `paired=YES`。边界：只有客户端头、没有「哪条连接是哪个客户端」之外的额外取证；`[CLIENT]` 行不含 `r=`，与请求的关系靠同秒相邻（`ADMIT grant` 之后 0.4 s）判定。实证所用 `e5378ca2` 是工作区 WIP 快照包，不是发布版，v2.2.7-3 不因此成为正式发布；§10 的 id 244 未回写（历史缺口保留原值，不追溯改写）。

### 第 8 条 · 采集目录遍历先入内存再计费，上限约束不到读取与分配

**已修复（2026-11-10）**。

原状：root/项目/subagents 三层列举都走 `contentsOfDirectory`，在任何 `chargeEntry()` 之前就把整层读成数组（含逐项 stat），预算只约束其后的迭代。修法：三处换成私有 `DirectoryEntries`（`opendir`/`readdir` 惰性逐条产出，点开头条目跳过以对齐 `.skipsHiddenFiles`），预算触顶时迭代器不再被拉动，列举内存从 O(目录大小) 变 O(1)；readdir 中途失败记入 errors 使扫描变 partial（`isComplete == errors.isEmpty` 保证不退役 cursor）。验收：`testDirectoryListingStopsAtTheEntryBudgetMidDirectory`（8 文件目录、上限 3：恰 2 个入列即停）。**边界**：O(1) 内存是 readdir 流式的结构性质，行为断言只证明"列举被预算约束"，内存界靠代码评审；未在真实大目录上量过扫描耗时变化；listing 未换成 fd-based openat（独立加固项）。 

### 第 9 条 · subagent 文件不逐项计入 visitor 预算，也不复查文件上限

**已修复（2026-11-10）**。

原状：subagents 分支的 `for agent in agents` 循环既无 `chargeEntry()` 也无 `files.count < maxScannedFiles`，subagent 文件完全绕过两道预算。修法：agents 循环逐条 `chargeEntry()` + 文件上限复查（与主文件层同一套双预算，非 jsonl 条目同样计数），触发即 `break projectLoop` 置 budgetError → partial 不退役 cursor。验收：`testSubagentFilesShareTheScanFileBudget`（2 主 + 2 subagent、上限 3：恰 3 个入列且含 subagent）、`testSubagentEntriesShareTheScanEntryBudget`（上限 3 恰好卡在 subagents 分支：恰 1 个文件存活）；包测试 201/201。**边界**：语义变化是有意的——subagents 层的非 jsonl 条目现在也计入 entry 预算（旧代码完全不计数）。 

### 第 10 条 · 扫描触顶返回 partial，但不留续点，下一轮仍从根开始

**已修复（2026-11-10）**。

原状：`lastVisit` 只轮转已发现文件，预算触顶后未列出的条目下轮仍从根重走，大目录尾部 transcript 可能长期不被采集。修法：children/agents 两层留**续点水位**（按目录路径记**下一条待处理**条目名，存于 tailer 持有的 scanner，跨轮存活）；下轮对水位之前的条目**免计费跳过**（readdir 仍逐条看，内存 O(1)），**命中水位的条目本身照常处理**——所以被文件预算拒绝的条目、以及 subagents 中途触顶时所在的那个 session 目录，都不会被跳过（水位记"最后已处理"时这两处都会静默丢文件并误报 complete，已实测）；水位丢失即报 `scan resume entry not found`，该层诚实 partial 且下轮重走；完整走完即清水位，complete 扫描 prune 陈旧键。**关键配套**：跳过条目计入 `skippedLivePaths` 并入 live 集，且**跳过目录之下的 cursor 按祖先匹配保住**——否则"跳过目录 + 完整"会把目录内已有 cursor 误当删除退役，下轮再读即重复采集。验收：`testPartialScanLeavesAResumePointThatAdvancesAcrossPolls`（8 文件、预算限 3 文件/轮：三轮 3+3+2 零重复覆盖全树、第 3 轮 honest complete、cursor=8）、`testResumeWatermarkSelfHealsWhenItsEntryVanishes`（水位名丢失 → partial + 下轮重走，全删文件保证序无关）、`testNewFileCreatedUnderAWatermarkIsReadNoLaterThanFirstCompletePlusOne`（水位期新建文件延迟上界）、`testFileBudgetNeverLeavesTheWatermarkOnTheRefusedEntry`（4 文件/限 2：拒绝条目必须再被提供；旧写法丢 1 个文件并误报 complete，实测 3≠4）、`testBudgetStoppedInsideSubagentsResumesThatDirectory`（1 主 + 4 subagent/限 3，session 层 2 条、subagents 层 4 条，故预算**恒在 subagents 内触顶**、与 readdir 序无关：旧写法只 surface 4/5 且目录内 cursor 被退役到 1/5，实测 4≠5、1≠5——此用例同时锁定续点与祖先保活）；包测试 206/206（0 skipped）。**边界**：root 层不做项目级跳过（有意）——跳过整个项目会与子层未走完组合出假完整，代价是项目数超过 `maxVisitedEntries` 时仍会停滞（默认 16,384 下不现实）；**时间上界不是 O(1)，已实测**——内存 O(1) 成立，水位前缀每轮 readdir 重走（免计费但计时间）：10 万文件、4096/轮的追赶基准（一次性临时用例，读数记下后已删——CI 的 Transcript lane 要求 `skipped==0`，门控跳过的基准会让 gate 失败）测得 25 轮共 32.3s，单 poll 1117ms→1518ms 随已处理前缀单调增长（末段 +36% ≈ 9.6 万条前缀 readdir，约 4µs/条），稳态无水位整走 554ms/轮（2026-11-10，arm64/APFS tmpdir 实测读数）；**水位前的新文件延后**——持续 partial 期间，readdir 序落在水位之前的新文件每轮被跳过，直到首次 complete（清水位）后的下一轮才被读，无 cursor 副作用，延迟上界由 `testNewFileCreatedUnderAWatermarkIsReadNoLaterThanFirstCompletePlusOne` 锁定（最迟首次 complete 后一轮内被读，序无关）；续点只存内存，重启丢失退化为从头走（正确性不受影响）；`scan()` 改 `mutating` 是 source-breaking 变更（仓内唯一调用点已同步）；readdir 序任意，断言已按序无关写；祖先保活按路径逐级上溯（深度 ≤ 4），未在超深目录树或超大 cursor 集上量过耗时。 

### 第 11 条 · 超长行扫描按换行位置计费，实际磁盘读取大于预算

**已修复（2026-11-10）**。

原状：`findNewline` 一次 `pread` 最多 1 MiB，命中换行时只按 `scanned + found` 计费，`skipOversizedLine` 据此扣减 `budget`，剩余预算多于真实剩余磁盘量。修法：`findNewline` 额外返回 `charged`（实际读到的 `chunk.count` 累计），预算与 `readBytes` 一律按 `charged` 记，换行后的逻辑推进仍用 `scanned`。验收：`testOversizedLineChargesTheChunkItActuallyRead`（换行落在 1 MiB 块首，修复前 `readBytes` 报 1，修复后报整块）；包测试 197/197。**边界**：这是计费口径的修正，未在真实大目录上量过 poll 频率变化。 

### 第 12 条 · 文件身份重置未清理 `oversizedScan`，同路径换文件可能沿用旧偏移

**已修复（2026-11-10）**。

原状：`oversizedScan` 按路径保存，`baseline()` 只清 accumulator；`baseline()` 覆盖的 identity / truncation / fingerprint 三种重置、策略切换、resume 点损坏、读取后身份不符，这些路径都不清该表。修法：这四处一并清理。验收：`testReplacingAFileDropsThePendingOversizedScan`（旧文件留有未完成的超长行扫描 → 同路径换文件并追加 → 新内容必须被读出；修复前该文件永远读不出）。**边界**：只覆盖 identity reset 一条路径的行为，其余四处清理点没有各自的对应用例。 

### 第 13 条 · 单文件事件预算只在文件之间检查

**已修复（2026-11-10）**。

原状：`maxEventsPerPoll` 仅在循环头判定，单文件 `readAvailable()` 一次窗口可产出全部事件，`CollectionRunner` 的 staged 缓冲可被单文件洪峰撑破。修法：解析循环逐行检查 `deliveredEvents + 本文件已暂存事件数 >= maxEventsPerPoll`，触顶即停，游标停在最后解析完的行，余量下轮重读；`readBytes` 改按游标实际消费字节记。验收：`testEventBudgetStopsMidFileBeforeStagingASingleFileFlood`（6 回合单文件、上限 3：逐轮 ≤3、budgetExhausted 置位、跨轮事件总量与不设限读数一致）；包测试 198/198。**边界**：逐行检查跨线上限最多溢出一行的事件量；预算停在窗口中段时未解析字节下轮重读并重复计入字节预算（与 sink 失败重放同型）；未在真实大文件上量过轮次增加的影响。 

### 第 14 条 · 本地 GGUF producer 身份未按内容解析

**已接线（2026-11-10）**。

原状：`ProducerIdentity` 对非 HF blob 布局的 GGUF 只记 name+size，且 `identity.model` 对任意本地文件都是同一串全 null 绑定指纹，同名同尺寸不同字节得到同一 producer。修法：`identity(fromPath:)` / `canonicalModelIdentity(fromPath:)` 对单文件路径一律走 `GGUFModelIdentity`（按字节流式 SHA-256，HF blob 布局校验后走快路径，按 path+size+inode+mtime 缓存）；不可读文件用 `unreadable` 标记，绝不退回 name+size；`ManagedGGUFRuntime` 启动时解析一次并共享；headless G1/G3 的副本实现已删除改为委托，只剩一处公式。验收：`testProducerIdentityFollowsTheBytesOfALocalCheckpoint`、`testGGUFTokenizerIdentityIsTheContentDigestNotTheFilename`。**边界**：现行库里没有任何一条 producer 绑定使用过全 null 的本地绑定指纹（0 条），所以本次改身份没有让既有结算失效——这只说明该洞是潜在的、未被使用过，不代表旧值曾被验证正确；GGUF 的 settlement consumption 仍是 unsupported（`ManagedGGUFRuntime` 的 `settlementConsumption` 为 nil）；managed continuation 已接通，D6 四臂在真机上 4/4 通过（`346beda`，带模型调用、`cached_tokens=0`，单模型单构建）。 

### 第 16 条 · 增量重建的 rebase 边界上，块字节布局会变化

**已修复（2026-12-16，删除 8,000 字符尺寸门）· 已关闭。**

原状：增量形态的块是「固定块首 + 追加新结算轮 + 状态行在末尾」；块长达到 8,000 字符时 `forkRebuildRebaseChars` 触发整体重建，重建形态把状态行放在块首之后、并按 6,000 字符上限裁掉最旧轮次，两种形态在块首之后的字节不同。修法：删除 `HTTPServerChat.forkRebuildRebaseChars` 与 `compactionAnswerBlock()` 里的 `after = 0` 重基分支，块只追加不重建（`rebuildCompactedSummary()` 原本即无此分支）。验收：`ForkRebuildReplacementTests` 10/10，含追加与字节不变用例（`testCompactionAnswerIsBuiltAndThenAppended`、`testCompactionAnswerWithoutNewTurnsRepeatsBytes`）。边界：仅测试层通过，未在安装版真流量复验。
