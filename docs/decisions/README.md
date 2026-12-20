# 架构决策索引

本目录保存决策、合同、提案与历史方向登记。**文件位于本目录不代表它仍是当前开发计划**；正文中的日期、状态和证据范围优先于目录位置。本页负责区分状态，不重复正文。

## 当前仍需对照实现的决策 / 合同

- [IS 渲染与 KV 解耦：续轮信封豁免 demand / 注入（2026-11-21）](ADR_IS_RENDERING_KV_DECOUPLING_20261121.md)：已接受并实施。纠正服务「靠前缀复用摊销冷预填」方向时累积出的架构耦合：续轮信封不再要求 demand 身份，也不再注入检索块。语义准入与物理复用是两条判据，不互相代偿。
- [Digest 接地滚动压实与前缀复用：模型可行性裁定（2026-11-22）](ADR_TOKEN_PREFIX_REUSE_20261122.md)：已实施，但**其 §4 / §5 的质量门与触发标尺已被后续裁定取代**——L3 九格线判据闭合为不可用（R-25，「过门」提法随之失效）、检查点标尺改为渲染串 200K（R-40）、折叠改为操作分派与比较式折叠（R-43 / R-44）、磁盘 KV 整体退役（R-45）。**以该文 §0 更正块为准**，不要只读正文。
- [IS 渲染快照持久化（2026-11-22）](ADR_IS_RENDERING_SNAPSHOT_PERSISTENCE_20261122.md)：**已废止（2026-12-13）**。磁盘渲染快照与跨进程 `poolBind` 装置已移出产品；产品只留进程内 `ISContextLedger`，进程重启代价是一次重建，不构成连续性要求。`is_render_snapshots` 表仍在，但只服务摘要文本重建，不是 KV。
- [身份锚定替换门与活跃会话驱逐保护（2026-11-23）](ADR_ANCHORED_SUBSTITUTION_GATE_20261123.md)：已实施。替换门按问题正文 SHA-256 锚定到真实用户消息；未结算头轮与未锚定轮保持原文；每次门判定打 reason 日志，终结静默失败。
- [暖摘要：结算即落库与即时替换（2026-11-23）](ADR_WARM_DIGEST_SETTLE_TIME_20261123.md)：已实施。摘要不再等空窗异步排空——答案送达后、admission permit 释放前在暖阶段产出并落库，下一轮替换门立即放行，无 raw 尾滞后。
- [折叠复用轮摘要零调用复制与结算 demand 新鲜度改绑（2026-11-23）](ADR_FOLDED_DIGEST_COPY_SETTLE_REBIND_20261123.md)：已实施。复用轮按 `question|answer` 键零调用复制源摘要；结算腿按 `resultSHA256` 一致性改绑到当前 candidate，否则 fail-closed。
- [Ingress Canonical IR：语义适配层（2026-11-28）](ADR_INGRESS_CANONICAL_IR_20261128.md)：Accepted；**已接入**——Chat / Responses / Anthropic 入口的 IR 观测与规范化已落在 `IRAdapters.swift` / `IRNorm.swift`，trace 打 `[INGRESS_IR]`；MCP adapter 已随 MCP 退役移除。L1 wire 走事实标准、L2 语义结构自建 IR、L3 chat_template 不碰。
- [消费契约的归属与技能条款（2026-12-12）](ADR_CONTRACT_OWNERSHIP_20261212.md)：生效。全局消费契约的唯一副本是 IS 的 `contract@owner` note，产品侧只读、不硬编码、**不按客户端适配**；技能条款随契约进系统块，对所有 Agent 同一份。旧 V0 实验路径已删除（2026-12-15），本仓不含技能实现。

- [Digest 读数的来源与宣称口径（2026-12-14）](ADR_DIGEST_METRICS_20261214.md)：已执行。读数取自 `[ELEMENT_PREFIX]` trace（真实请求字节），`tools/digest_metrics.py` 复现；只宣称渲染层字节，不宣称 KV 命中、速度或成本。`element_digests` 已于 v69 退役，外部核查「建表未接写」不成立。
- [话题 Genesis 与近似语义归类（2026-11-28）](ADR_TOPIC_SEMANTIC_GENESIS_20261128.md)：Accepted。话题以不可变 defining paragraph 起始，轮次近似语义与四态归属独立落账；实现不宣称模型分类准确率。
- [本地离线 prefill 与取消语义（2026-10-30）](ADR_LOCAL_OFFLINE_PREFILL_AND_CANCEL_20261030.md)：当前相关取消 / detach 决策。安装版证据只覆盖正文列出的场景；真机已验证 detach / 孤儿让位，但让位后的前缀保留未成立，手动取消及其他 wire 尚未覆盖。
- [停止适配 Swift-1.5 模型](DECISION_SWIFT15_NO_ADAPT.md)：用户接受的模型适配终止决策；仅约束该模型方向，不是通用模型兼容政策。
- [Tool Governance Contract](TOOL_GOVERNANCE_CONTRACT.md)：2026-09-12 定稿的 v1 契约定义稿。它记录当时的协议目标；是否以及哪些部分已进入当前产品实现，必须对照源码与测试，不应把“契约定稿”读作当前端到端验收。
- [Branch-Fork Protocol](BRANCH_FORK_PROTOCOL_DRAFT.md)：v1 已实现并随 v1.4 发布；文件仍保留 v2 内存后端等未决设计，故标题中的 DRAFT 只适用于后续部分。
- [信任边界：单机可信 与 多人多权限（2026-11-12）](TRUST_BOUNDARY_SINGLE_USER_VS_MULTI_USER_20261112.md)：Owner 裁定。固定「单人本机 + 局域网 + 生产环境可信」为当前语义前提，`result_contract` 不承担防伪；多人多权限所需的是 VeriCarry 侧的认证与写闸，不属于 IS 语义，现状未做、未实现。

## 提案与待复核材料

- [信息空间缺口账：四项 → 五项（2026-11-13）](IS_GAP_LEDGER_20261113.md)：设置页缺口数的当前口径。第五项「有摘要、无归属」独立于其余四项，因为归属写入撞锁失败时摘要已经落库，前四项都看不见。
- [归属重试监视器：启动与终止（2026-11-13）](ROOM_ASSIGNMENT_RETRY_MONITOR_20261113.md)：退避到点由 VeriCarry 进程里的轮询叫醒，不是 IS 自主调度；欠账清空即停表，等下一次启动、摘要写入或手动重放再起。

- [RELEASE_NOTES_v2.2.7 修订提案（局域网 / API 段落，2026-11-13）](RELEASE_NOTES_v2.2.7_修订提案.md)：对 `docs/releases/RELEASE_NOTES_v2.2.7.md` 的四段修订提案（A 替换 §4.6「本地 HTTP」条、B 新增 §4.6.1 局域网模式与调用凭证、C §七 已知限制增补两条、D 一句话口径）。落位时抽验：A/B 的关键句在现行 release notes 中命中（含 `:134` 的 §4.6.1），C 的两条限制只见其一（`:203`），D 未见逐字命中；**逐段对账未做**，故此件按提案原件保留，不读作「已并入」。2026-11-16 归仓：此前只在 Codex 窗内 outputs 目录。
- [上游 llama.cpp PR #30970 评论本地修订稿（2026-11-13）](30970_COMMENT_REVISED_LOCAL.md)：就 `--slot-attach` 的后续方向提问——是否以 per-memory 能力查询（比照 `llama_memory_can_shift()` 经 memory 对象分派的形状，拆成 `can_share_cells` + `can_attach_at_checkpoint`）取代服务端架构名排除表。**本地稿：是否已发出未取证**，不构成上游立场，也不改变本仓实现。载体 fork 仓 `~/Documents/VeriCarry-llamacpp-fork-lab` 在 2026-11-16 归仓范围外（见研究仓 `REPATRIATION_RECORD_V0.1_20261116.md` §5.6）。
- [入站转录归一化提案](TRANSCRIPT_NORMALIZATION_PROPOSAL_20261016.md)：DRAFT；未获批不构成实施授权。
- [2.2.6(37) 发布自证记录（2026-11-10）](RELEASE_STAGING_20261110.md)：历史发版门禁处置登记，逐条分列「已证」与「未证」。对应历史构建，不代表当前发布状态；当前发布身份以根 [RELEASE.md](../../RELEASE.md) 为准。
- [Runtime Reliability Backlog](RUNTIME_RELIABILITY_BACKLOG.md)：2026-09-11 的历史优先级快照。P0 封口记录为 DONE / VERIFIED / DEFERRED；其余条目不能直接当作当前 backlog，须重新对照现行代码和产品问题索引。

## 历史方向与已替代基线

- [V1.5 终局决策](V15_ENDGAME_DECISION_20260919.md)：历史阶段决策。
- [V1.6 方向登记](V16_DIRECTION_REGISTRATION_20260919.md)：历史路线登记，不是当前实施计划。
- [V1.7 方向登记](V17_DIRECTION_REGISTRATION_20260919.md)：历史实验路线登记，不是当前实施计划。
- [v4.5 Stable Foundation 基线](V4_5_STABLE_FOUNDATION_BASELINE.md)：已由 v5.0 Core Architecture Baseline（`ES-IS-research:docs/research/archive/2026-09/CORE_ARCHITECTURE_BASELINE_V5_20260912.md`） 取代；仅保留溯源。

## 阅读规则

- 提案、实验结果、已接受决策和实现验收是不同状态。
- 被替代或过期的材料保留历史，不再作为当前实现指引。
- 当前产品问题统一见 [Open Problems](../knowledge/open-problems/README.md)；当前架构与能力须由源码和对应测试 / 实机证据确认。
- 当前代码与历史合同不一致时，先核查差异，不扩大旧文档结论，也不据此自动授权改动。
- 研究裁定（研究仓 `ES-IS-research` 的 R-ID）落在本仓何处，见 [裁定落点表](../knowledge/ruling-landings.tsv)；该表由 `tools/ruling_landings.py` 校验，锚点失效或裁定被引用却无处落地即判失败。**引用一个 R-ID 等于承诺本仓有一处落点。**
- 约束当前产品行为的结论，若不只落在源码里，应在 [Invariants](../knowledge/invariants/README.md) 里有一条可引用的当前件；历史件与当前件在该页分开标注。
