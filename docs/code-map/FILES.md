# VeriCarry 代码文件说明（FILES）

**性质**：产品源码文件的逐文件说明（每条一行「这是什么」）。只描述当前快照，不含过程记录或变更建议。

**快照**：`main` @ `d0f5b45c`（2027-01-02 现树）。

**口径**：产品源码 337 个 Swift 文件 / 117,285 行（排除 `*Tests*`、`tools/` 与 `Package.swift`）；行数按 `wc -l` 实测。按模块分节。

**范围**：`VeriCarry/` 与 `Packages/*/Sources`；`Packages/VeriCarryCollection/Sources/QoderTurns/main.swift`（QoderTurns）与 `Packages/VeriCarryRuntime/Sources/is-refine/main.swift`（IsRefineEntry）单独成节。


## VeriCarryRuntimeContract（87 文件 / 34,572 行）— ES/IS 语义核心（MLX-free，SQLite；libc 只经 `LibC.swift`）

- **AsyncLock.swift**（52）— 异步锁：FIFO 交接，允许跨 await 持有。
- **Bootstrap.swift**（205）— 启动预检：fail-closed 报告＋launchedAt 贯通。
- **ChatRoundText.swift**（31）— 会话轮文本小件。
- **ContinuityContract.swift**（165）— 续接契约类型。
- **DeclarativeResult.swift**（770）— 原生结果契约：SettlementAuthority 验证＋NativeSHA256（canImport fallback）。
- **DirectoryManifestExport.swift**（258）— 目录清单导出。
- **ESISDatabase.swift**（743）— ES/IS 主库：schema 常量与建库协调器 `runMigrations`（migrationLock、v69 一次性建库后 69→75 知识重构升级阶梯、pre-69 拒收、ahead 只读兼容、freelist/VACUUM 维护、迁移头校验）；`storeFileIdentity(at:)` 用 device+inode 识别换代换名；其余领域写读已在独立扩展。
- **ESISDatabaseAnswerReuse.swift**（1,239）— 信息复用与检索记录扩展：InformationReuseEvent/Error、commitReusedChatTurn、recordInformationReuse、recordInformationRetrieval、informationRetrievalPayload、recordInformationAdvancement、reinstateSupersededDemand 与 commitChatTurnWithSettle（来源护栏 1：检索快照不进消费索引）。
- **ESISDatabaseCarrier.swift**（238）— IS 物理载体与依赖区间扩展：CarrierReport、IndexEntry/DependencyEntry、readObject、resolveIndexIdentity 及双时钟依赖区间。
- **ESISDatabaseChatSession.swift**（351）— 会话链接与客户端身份扩展：insertChatSessionLink、currentChatStateID、latestUserQuestionText、执行状态身份查询、MCP/客户端身份注册与撤销、ClientExecutionState(s)、chatSessionIDs、结算身份查询、连续性绑定与 discardExecutionState。
- **ESISDatabaseCoreHelpers.swift**（262）— 事务/语句/绑定助手扩展：rawExec、begin/commit/rollback、transaction/transactionResult、count、prepare/bind/execBinding/reset/stepRowOrDone、生产者身份绑定与 as-of 快照引用。
- **ESISDatabaseCurrentSchema.swift**（1,423）— 现行 schema v75 唯一权威：`currentSchemaV69` 一次性建库（全部表/索引/触发器/视图＋69 行迁移账）与 `createCurrentSchemaV69`（单事务、FK OFF 建表、恢复 FK ON、foreign_key_check 收口），其上 v70 重构层 / v71 知识结构 / v72 版本化知识与证据 / v73 inbox / v74 知识结构 / v75 source guard（session_turn_highwater 等）升级步；v70/v71 自带 `spaceTurnsDDL`（`space_turns` 表＋索引），空库未分房时 inbox 视图不再悬空（旧 SQLite 3.45 上 v71 迁移不再被 foreign_key_check 中断）。
- **ESISDatabaseDemandSettle.swift**（259）— ES demand / IS 结算缝扩展：InformationDemandRow、demand 生命周期读取与状态推进。
- **ESISDatabaseDependencies.swift**（1,173）— 双源依赖与本地失效：外部来源位置事件、来源依赖链接、依赖边、失效闭包、有效性事件、风险提示与结算风险报告。
- **ESISDatabaseExternalFiles.swift**（288）— 外部根/文件索引扩展：upsertRoot、markRootScanned、indexExternalFile、importDirectoryNames、ensureSpaceForRoot、外部文件标题读写、indexAgentSession、ExternalFileRow 与 listExternalFiles。
- **ESISDatabaseFailureAudit.swift**（509）— C-stage 失败审计扩展：append-only 审计记录、ensureObject、appendIndexEntryTx、appendDependencyTx、backfillCarrierObjectsV8 与 recordMigrationRow。
- **ESISDatabaseGraphAuthority.swift**（364）— 图读写权威扩展：GraphState 等读权威形状、readGraph/writeGraph 往返。
- **ESISDatabaseLegacyGraph.swift**（234）— 旧 JSON 图导入扩展：LegacyGraphDocument、LegacyImportOutcome、importLegacyGraph 与 verifyReadBack。
- **ESISDatabaseManagedCont.swift**（328）— 受管续接扩展：payload digest、幂等键、ManagedContinuationPlan/Commit、commitManagedContinuation、续接依赖/文件绑定/结算边、settlementBindings 与 latestSettlementID。
- **ESISDatabaseRoomCloseout.swift**（602）— 一次性房间关闭与回填：RoomRule/TurnKey/TurnSpaceReport、房间规则编译匹配、resolveRoom、ensureRoomSchema、turn 证据与 digest 助手、assignTurnSpace 与 reconcileSessionAssignments。
- **ESISDatabaseRoots.swift**（277）— 外部根扩展：removeRoot（含 detach 快照与失效闭包）、检索范围匹配 retrievalScopeIncludesRoot、listRoots、rootLocatorSnapshot 与 captureRootFiles。
- **ESISDatabaseSettleConsume.swift**（386）— 结算消费扩展：SettlementConsumptionPlan、recordSettleConsume、复用声明、settlementConsumption(s) 读取与 SettlementConsumptionRow。
- **ESISDatabaseSettleSummary.swift**（564）— 结算摘要扩展：摘要记录/读取/回填、可引用摘要遍历、settlementDependencies、carriedFileContent、upstreamDependencyClosure。
- **ESISDatabaseSettleWrite.swift**（660）— 执行状态写扩展：ChildExecutionState、recordExecutionState、insertExecutionStateRow、settleExecStateBranchID 及结算期执行状态写入助手。
- **ESISDatabaseSourceIdentity.swift**（388）— 源身份解析扩展：结算源身份行、复用查找、修订转移、操作键、结算/状态/推进查询与 insertNativeSettleRows。
- **ESISDatabaseSourceTimeBackfill.swift**（313）— 源时间回填扩展：SourceTimeReport、源时间回填查询/更新与诊断。
- **ESISDatabaseSpaces.swift**（342）— spaces/房间维护扩展：SpaceRow/listSpaces/resolveSpace（房名或 space-id 选房）、SpaceMergeReport/mergeSpace、房间元数据与人工维护操作。
- **ESISDatabaseSpaceAssignment.swift**（611）— 空间分配重试队列：重试报告/状态、退避延迟、pending 标记、失败记录与尝试计数、enqueueDigestsWithoutRoom、resetSpaceAssignmentRetries、retryPendingSpaceAssignments 与 assignTurnSpaces。
- **ESISDatabaseTopicChain.swift**（875）— 主题链存储：topic_chains / genesis / alias / segment / event / delta / assignment 的 append-only 记录与读模型。
- **ESISRootContentSettlement.swift**（679）— 工作目录内容结算：reconcileRegisteredRoots / settleWorkRootContents，root 扫描、Δ 变更检测与索引结果落库复用。
- **ESISDemandRetrieval.swift**（810）— 需求驱动检索（execute_demand 语义）：canonicalDemandInput、executeInformationDemand、content hits、settled 文件搜索与 index-only 源读（indexOnlySourceData）。
- **ESISRootSourceAccess.swift**（692）— 根源文件访问：no-follow 读取（readRootFileNoFollow）、描述符/身份校验、变更检测、sourceFilesystemError 分类与 locator adoption。
- **ESISChatTurns.swift**（452）— 会话轮持久化：ChatTurnEligibility/Source/State/Terminal/Commit 类型，appendChatMessage / commitChatTurn / openRoundRow / closePendingChatTurn / recordNoReplyTurn / closeStrandedPendingTurns 与 insertChatMessage。
- **ESISTurnDigests.swift**（949）— 轮摘要：TurnDigestRecord / recordTurnMemory / recordTurnDigest、关键词、forkRebuild、未摘要轮与缺口计数。
- **ESISExternalTurns.swift**（917）— 外部提供方轮次（recorded → verified → retrievable）：recordExternalTurn / recordExternalResponse / verifyExternalTurn、更正与 provenance；末尾为 external-web 素材的 `ExternalMaterialSource` 与 `recordExternalMaterial`。
- **ESISMcpTurnLedger.swift**（534）— MCP 轮次账本：turnDispositions / settleLiveTurn / recordTurnIndex / turnLedger 与导入账本回填；每个被接受的 live turn 同事务推进 session_turn_highwater（recordTurnHighwater）。
- **ESISProjectNotes.swift**（1,255）— 项目笔记：ProjectNote 记录/历史/组合、kind 归一与分期匹配、水印；同节为 chat 消息列举、搜索与索引行读取。
- **ESISRenderingSnapshots.swift**（102）— 渲染快照持久化：schema、saveRenderSnapshot / loadRenderSnapshot / latestRenderSnapshot。
- **ESISTopics.swift**（330）— 主题语义持久化：待打标轮查询、打标前上下文、语义结果发布、有效主题定义读取。
- **EngineRecipe.swift**（313）— 引擎配方描述：锁定检出、上游最新克隆/更新与精确提交重建（`isExactRevision` / `exactRevisionCloneCommands` / `exactRevisionCheckoutCommands`）命令构造、缓存清理与阶段解析。
- **ExecStateContract.swift**（72）— 执行状态后端契约。
- **ISAdmission.swift**（259）— IS 准入（读端）：缺记录与空值才硬拒；freshness / payload 漂移以 `SettlementRiskNotice` 附着返回，不再走 Refusal（#529）。
- **ISContextLedger.swift**（425）— IS 上下文台账：冻结渲染块 LRU（仅进程内存）＋已结算摘要内存链（FIFO 64，喂推理不走 IS 读）＋会话级 refineMode 标记（/is-refine 粘性、off 清除）。
- **InfoLoop.swift**（1,105）— 产品侧闭环：ES 定 demand → IS 对已结算索引与 chat store 解析 → 结算绑定 → 执行状态记账；检索按 digest 验证，不新增第二条校验路径。被后续评估取代的 demand 在依据回来、且存储结果复核一致时复位为 RESOLVED。文件来源扫描在 `InfoLoopFileScanner.swift`，索引来源扫描在 `InfoLoopIndexedSourceScanner.swift`，会话来源扫描在 `InfoLoopChatScanner.swift`，轮摘要扫描在 `InfoLoopTurnScanner.swift`，结算摘要扫描在 `InfoLoopSettlementScanner.swift`，一次解析状态与排序规则在 `InfoLoopResolutionContext.swift`，提交路径在 `InfoLoopResolutionCommit.swift`，文本匹配/评分在 `InfoLoopTextMatcher.swift`。
- **InfoLoopFileScanner.swift**（83）— 物理文件来源 scanner：按完整关键词集合构建 source-item 身份，逐文件读取、hash 折叠 file inputs、记录 unavailable/changed 来源，生成已评分 item 与 `SourceItemScopeObservation`。
- **InfoLoopChatScanner.swift**（86）— 会话来源 scanner：按 watermark 哈希 chat scope 行＋候选消息体字节扫描（echo 排除、digest 不一致抛 `sourceChangedWhileBeingRead`）并评分。
- **InfoLoopIndexedSourceScanner.swift**（120）— 索引来源 scanner：`projectNotesMatchingAny` 判定（含上下文窗口与兜底行）＋ identity 范围内的已结算索引对象行；按命中行评分并收集候选。
- **InfoLoopResolutionCommit.swift**（275）— `resolveOnce` post-ranking 提交：demand basis JSON、缓存校验、payload 编码、source bindings、cited settlement 边、单事务 `recordInformationRetrieval` 及冲突/越级重读缓存与复位分支。
- **InfoLoopResolutionContext.swift**（119）— `resolveOnce` 单次求值状态：`scored` 有界 top-K、五路 `StreamingSHA256` 输入流、来源列表、计数、phase 计时，以及 `outranks` / `appendScored` / `sortScored` 规则。
- **InfoLoopTurnScanner.swift**（71）— 轮摘要 scanner：关键词命中轮摘要评分＋轮次追问（newest-first、limit）structural 轮项；共享 identity 集合，写入 `turnInputs`。
- **InfoLoopSettlementScanner.swift**（53）— 结算摘要 scanner：provenance mismatch 快照＋可引用 settlement summary 遍历（summary SHA 记录、命中计数、judged 评分）。
- **InfoLoopTextMatcher.swift**（396）— 检索纯文本算法：查询词、ASCII 折叠、最早命中扫描、命中行与引用片段、关键词打分（权重/阈值/命中顺序不变）。
- **LibC.swift**（311）— 唯一的平台 C 库门：`open` / `openat` / `close` / `read` / `pread` / `lseek` / `stat` / `lstat` / `fstat` / `realpath` / `dup` 包装＋errno 分类＋`FileStat` 时间戳的 Darwin/Glibc/Windows 分支。
- **ManagedCont.swift**（576）— 受管续接：pinAnchor 依赖闭包校验（TOCTOU 收口）＋sourceDependencies 声明。
- **ManagedPaths.swift**（128）— 受管路径（databaseURL 等）。
- **ManagedRefusal.swift**（301）— 失败记录：身份双前缀拒绝分类。
- **MechanicalDigest.swift**（817）— 工具腿的机械摘要（version 4）：工具名决定类别（leg 是操作不是文本），切段/选句/引用坐标渲染；未识别或提取为空完整回退原文（无 head/tail 兜底）。
- **ModelDiscovery.swift**（206）— 模型目录发现（无缓存，逐次扫）。
- **ModelRouteID.swift**（46）— 模型 id 的路由判据（协议解析、设置面板、引擎选择、IS 归属同读一处）
- **ProjectNoteEpoch.swift**（73）— project_notes.recorded_at 的 epoch 归一（与 ESISDatabase.stamp 同口径）
- **RuntimeBackendContract.swift**（67）— 运行时后端契约。
- **SegmentationTables.swift**（45）— 查询分词读的打包词表（停用词 / 边界字符 / 轮主题 / 轮新近度）；缺表视为打包故障，退化为空表即失败。
- **SettleIDBinding.swift**（133）— 生产者身份绑定（model+tokenizer 内容摘要行）。
- **SettleAuthority.swift**（98）— 结算权威（payload digest 验证）。
- **SettleConsume.swift**（483）— 零模型消费：单事务内重取来源、复用合同、输入摘要、幂等与消费 ES；payload 漂移与 freshness 记通知，不拒绝（R-42）。
- **SettleRiskNotice.swift**（72）— 风险通知码（payload_digest_mismatch / invalidated / upstream_invalidated / upstream_missing）：只标注、不删不改结果，与结果一起返回。
- **SettleSummaryPolicy.swift**（100）— 摘要策略。
- **SnapshotContract.swift**（920）— 快照契约：requireCovered 去重校验＋settled 对象契约。
- **TopicSemanticGenesis.swift**（161）— 主题范围的 append-only 澄清：身份在 topic_chains，按 genesis 段内容寻址。
- **TopicSemanticRouter.swift**（165）— 显式主题引用解析；未命中/多命中保持 ambiguous，不臆造相似度。
- **TopicSemanticWire.swift**（133）— 主题语义的模型线格式：prompt 组装＋严格 JSON 解析（malformed / unknown topic 拒绝）
- **TurnDigest.swift**（937）— 轮摘要：prompt/parse/sourceSHA256/staleSource 分类。
- **WindowsFileSystem.swift**（309）— Windows 上的 fd→HANDLE 映射与 POSIX 形状的文件调用（`LibC` 门的非 Apple 实现）。
- **ESISRefinement.swift**（425）— IS 知识重构守卫（schema v72 层）的词汇与身份：节点/边类型常量、`RefinementPlan` / `RefinementReport` / `RefinementInput` 等公开类型、节点与版本 id 规则（`refinementNodeID` / `refinementVersionID`）。
- **ESISRefinementSource.swift**（428）— 源解析：把 plan 的 ref（turn / 会话 / 引文锚）解析为真实来源并校验引文、题面预览与续接判定。
- **ESISRefinementState.swift**（186）— 守卫存储视图：`StoredRefinementNode` / `StoredRefinementSource` / `StoredRefinementEdge` 与当前节点、边、来源、状态读取。
- **ESISRefinementApply.swift**（1,242）— `applyRefinement` 单事务写入（模型提案，守卫校验后写工作副本）：节点准备、处置校验、边与证据解析、接地与基础链检查（G2…G19）、写 `note_*` 表。
- **ESISRefinementApplyChecks.swift**（147）— apply 的校验辅助：`PreparedNode` / `PreparedEdge` 与 G5 冲突可见性、轮次覆盖（turn coverage）两块检查。
- **ESISRefinementChecks.swift**（312）— 读侧检查：`refinementDefects`（缺陷回读）与内部化依据集合（`refinementInternalisedBasisNodeIDs`）。
- **ESISRefinementInput.swift**（84）— 下次重构输入快照（`refinementInput`）与批提示回合上限（`refinementPromptBatchTurns`）。
- **ESISRefinementRecompose.swift**（165）— 重组：`refinementRecomposition` 重建一个 topic 子树所需的节点、回执与范围。
- **ESISRefinementInbox.swift**（223）— 收件箱与到期房间：`refinementInbox` / `refinementRooms` / `refinementRefinedRoomIDs` / `refinementTopicSummaries` / `refinementRoomAudit`。
- **ESISRefinementDependency.swift**（128）— 依赖复查：`refinementRecheck`（被取代/退休节点的下游依赖重查与重锚）与 `isKnowledgeOnlyGeneration`。
- **ESISRefinementRooms.swift**（107）— 房间边界移动：`ensureRefinementRoom` / `reopenRefinementRoom` / `reassignRefinementTurns`。
- **ESISRefinementEngine.swift**（465）— IS 重构引擎编排：围绕 applyRefinement 构建模型材料、RefinementPlanCodec 计划 JSON 编解码、缺陷回填与有界重试（refinementDefects / refinementRecheck），并报告本轮读数（不落库）。
- **ESISRefinementGeneration.swift**（472）— IS 换代：copyRefinementGeneration（SQLite 在线备份）→ buildKnowledgeGeneration（新空库只带知识节点/修订/引文/边/关键词与旧代血缘）→ swapRefinementGeneration（换入 live，旧库留备份）；含 refinementStoreFingerprint（计数＋highwater）与 live 增长拒绝。
- **ESISRefinementSweep.swift**（100）— 同代保留窗清理（来源护栏 3）：按 7 天保留期删除 per-request 行（demand / retrieval_settlements / settlements 等），不碰知识节点与 append-only 表。

## IsRefineEntry（1 文件 / 714 行）— isrefine 入口（与宿主同一次构建）

- **main.swift**（714）— `isrefine` CLI 入口（与宿主同一次构建）：begin/rooms/prompt/apply/finish 换代链，stats/audit/snapshot 只读诊断，reopen/mark/sweep/gen-* 维护；只带规则与校验，不调模型；非 Apple 平台按 `canImport(Glibc)` / `canImport(WinSDK)` 分支，Windows 上用 `WinSDK` 补 `stderr` / `exit` 垫片。

## VeriCarry2Experimental（17 文件 / 2,704 行）— MLX 载体（执行状态、分段引擎、内存前缀身份）

- **ChatTemplateGeneration.swift**（104）— 用 checkpoint 自带 chat 模板（tokenizer_config / chat_template.jinja）构造生成提示。
- **ContinuityCoordinator.swift**（271）— 续接协调器：E1 生命周期语义＋后端表示绑定。
- **ExecutionBindingRegistry.swift**（158）— 表示绑定登记：Gate A/B 契约的运行时类型（RepresentationRef＋绑定量具，零 MLX）。
- **ExecutionState.swift**（40）— 执行状态的工作负载标签（非 ES handle）。
- **LayerGroup.swift**（85）— 层分组模型。
- **O6OversizedState.swift**（162）— O6 超大模型执行状态后端：releaseRepresentation 即分段释放，逻辑记录存活。
- **OversizedSegmentedEngine.swift**（825）— 面向应用的分段引擎：超大上下文推理（常驻/MLX 缓存双 <16 GiB 预算）。
- **OversizedTokenLedger.swift**（100）— token 台账：逐条核对后端绑定记录与位置序，不存副本。
- **PhysicalUseRegistry.swift**（54）— 在飞物理操作计数＋计数归零时执行延迟删除。
- **PrefixIdentity.swift**（57）— 内存前缀身份：模型/KV 布局命名空间＋token 链哈希与内容摘要（不落盘）。
- **ResidencyController.swift**（228）— 驻留控制器：只依赖 Runtime Contract，经 ResidencyMaterializer 边界，不含 MLX。
- **ResidencyPlanner.swift**（51）— 驻留规划（纯函数层，不加载张量、不触 MLX）。
- **ResidencyStateMachine.swift**（157）— 驻留契约的纯状态/事件模型（仅验证骨架，不执行物化）。
- **SafetensorsInventory.swift**（222）— safetensors 清单与层分组目录。
- **SafetensorsReader.swift**（139）— 逐张量 safetensors 读取：每分片头只索引一次。
- **SegmentMaterializer.swift**（43）— 分段物化器：控制器 groupID ↔ 引擎逐单位 materialize/release。
- **UnsafeSendableBox.swift**（8）— Sendable 装箱小件：MLX 已求值结果一次一个跨边界。

## ExternalBrain（2 文件 / 278 行）— 网关后的可选外部网页来源

- **ExternalBrain.swift**（77）— 外部引用与来源证明的值类型：记录网关「何时打开过该 URL」的声明，不重新抓取或校验页面。
- **GatewayExternalSource.swift**（201）— 网关 `POST /v1/research` 的零依赖客户端（请求固定带 `X-VeriCarry-Request-Scope: internal`，外部检索不落成本产品会话轮）。

## VeriCarryCollection（26 文件 / 8,759 行）— 会话采集与独立导出 target

- **AIStudioSource.swift**（305）— AI Studio 会话目录适配器：定位/解析/判卷（TranscriptSource 实现）。
- **ChatGPTSource.swift**（226）— ChatGPT 导出目录适配器。
- **DeepSeekSource.swift**（343）— DeepSeek 会话目录适配器。
- **FlatMessageExportSource.swift**（305）— 扁平消息导出格式适配器。
- **MarkdownSessionSource.swift**（326）— Markdown 会话文件适配器。
- **OpenCodeSource.swift**（211）— OpenCode SQLite 库适配器（不 conform TranscriptSource，定位符写死 opencode.db）。
- **RolloutSource.swift**（162）— rollout JSONL 会话适配器。
- **CandidateInbox.swift**（263）— 候选入库包装：cursor＋legacy 迁移，委托中立存储。
- **CollectionLease.swift**（151）— 采集租约：目录级 lstat 身份＋持有判定（硬化读）。
- **CollectionRunner.swift**（385）— 采集运行器：DispatchSourceTimer 轮询租约、调度各 adapter 扫描。
- **CollectionTypes.swift**（321）— 采集类型与 operationKey（共享 sortedKeys 规范化）。
- **CollectionCandidateInbox.swift**（930）— 源中立候选存储：事务＋digest 校验＋quarantine 两阶段（intent→RENAME_EXCL→unlink，全 `*at()` POSIX＋目录 fsync）＋中断恢复（作为一整条流程留在同一文件）。
- **CollectionSQLite.swift**（238）— SQLite 底层：`CollectionSQLiteConnection`（open/close/execute/prepare/事务回滚）与 `CollectionSQLiteStatement`（bind/step/列读取）。
- **CollectionTurn.swift**（147）— 采集轮次行类型（CollectionTurn/Dependency）。
- **SnapshotReimport.swift**（390）— 快照重导入：基线对账与重扫入口。
- **SnapshotSupport.swift**（237）— 快照支持：定位符/JSON/timestamp 公共管道（adapter 共享）。
- **TranscriptSource.swift**（120）— 采集协议：identity/grading/diagnostic 共享扩展（CO1 收敛点）。
- **PlatformFile.swift**（682）— 跨平台文件门（POSIX fd / Windows HANDLE）：硬化打开、inode/句柄身份、目录遍历与 rename/unlink 共用（替代旧 RootFileIdentity）。
- **Transcript.swift**（182）— 会话/轮次/消息解析类型（ContentBlock 等）。
- **TranscriptClassifier.swift**（154）— 转写行分类器（会话边界判定）。
- **TranscriptSourceAdapter.swift**（83）— 适配器统一入口（源类型→adapter 绑定）。
- **TranscriptCursorStore.swift**（278）— FileCursor / TranscriptScanRootIdentity / CursorState 与 `FileCursorStore` 游标持久化（save-verify 不变）。
- **TranscriptPathAccess.swift**（190）— 安全文件访问：`TranscriptPathAccess` 硬化读（O_NOFOLLOW/openat/inode 身份校验）。
- **TranscriptScanner.swift**（499）— 目录扫描：`TranscriptFile` / `TranscriptScanResult` / `TranscriptScanner`。
- **TranscriptTailer.swift**（907）— 尾随采集机：`PollReport` / `BaselinePolicy` / `TranscriptTailer`（增量读取、OversizedScan 大文件窗口、轮次交付）。
- **TurnAccumulator.swift**（724）— 增量轮重建：6 项 fail-closed RetentionLimits＋compaction 断链降级。

## QoderTurns（1 文件 / 164 行）— 单文件轮次重建工具（vericarry-qoder-turns）

- **main.swift**（164）— 一次性轮次重建：读单个 Qoder 转写文件到 EOF，flush 未闭合轮并输出采集器会发出的 JSON 事件（含轮内 `vericarry_chat_round` 调用的行区间归属）。

## LOCALBCore（12 文件 / 6,532 行）— 局域网信任域（vendored，swift-crypto）

- **LOCALBFileHost.swift**（414）— 唯一的文件门：POSIX `flock` / `openat(O_NOFOLLOW)` / 模式位，Windows `LockFileEx` / `CreateFileW(OPEN_REPARSE_POINT)` / `CREATE_NEW`；所有权在 Windows 上是配置文件 ACL。
- **LOCALBHostBootstrap.swift**（208）— 局域网主机侧引导：配对所需的本机身份与端点装配入口。
- **LOCALBI0Support.swift**（1,094）— I0 冻结支持层：SRS 表示/信封编解码（RFC 8785 JCS numeric-free 闭模型），自 frozen blob verbatim 提取、测试强制字节 parity，禁重构。
- **LOCALBPairingCodec.swift**（642）— 配对 wire 编解码：字段/事件编解码（长度前缀、type 标签）＋状态视图/提交载荷＋`LOCALBHTTPRequestV1` 与 `LOCALBAuthorizedRequest` 请求帧。
- **LOCALBPairingCoordinator.swift**（288）— 配对协议状态机：challenge 防重放（ledger）＋一次性 secret＋授权与撤销流程；类型/编解码/证明已拆到独立文件。
- **LOCALBPairingProof.swift**（191）— 配对证明：`LOCALBPairingProofV1`、`LOCALBClientRequestProofV2` 签名输入与签名/校验、challenge 账本。
- **LOCALBPairingTypes.swift**（233）— 配对值类型：权限/状态枚举、凭据与客户端注册条目、提交/批准请求、凭据摘要与展示。
- **LOCALBProductionSigner.swift**（1,038）— 生产签名器：请求签名/证明生成；无 `Security` 时密钥存取落在托管根下的私有文件。
- **LOCALBRegistryStore.swift**（1,083）— append-only 事件日志：hash 链（headHash/sequence/lineage fail-closed）＋durable append＋loadVerified；根身份复核经 `LOCALBFileHost`。
- **LOCALBSigningKeyFile.swift**（141）— 无 Keychain 时的记录签名密钥文件：32 字节、单独创建（并发首用只有一个赢家）、每次读复核。
- **LOCALBTransportIdentityFile.swift**（254）— 无 Keychain 时的 LOCALB 传输身份文件：自签 P-256 证书与私钥，私有文件边界与签名密钥相同。
- **LOCALBTransportIdentityStore.swift**（946）— 传输身份存取：Keychain 作用域（scoped query/add/delete）＋isolatedDefault 兼容别名。

## VeriCarryHeadless（4 文件 / 400 行）— 无头 OpenAI 兼容中继（loopback，零第三方依赖）

- **HeadlessConfig.swift**（61）— `vericarry-headless` 的环境配置解析（上游 base URL / key / model / 端口）与错误类型。
- **HeadlessRunner.swift**（20）— 中继主体：装配配置与 loopback 服务器并运行；可执行 target 只留 `main`。
- **LoopbackHTTPServer.swift**（188）— 无平台依赖的 loopback HTTP/1.1 服务器：手写请求解析与响应写出，socket 只经 `PlatformSockets`。
- **OpenAIRelay.swift**（131）— `/v1/models`、`chat/completions`、`responses`、`messages` 到上游的 OpenAI 兼容转发。

## VeriCarryHeadlessEntry（1 文件 / 12 行）— vericarry-headless 入口

- **VeriCarryHeadlessMain.swift**（12）— `vericarry-headless` 的 @main 入口。

## VeriCarryServerEntry（1 文件 / 135 行）— vericarry-server 入口

- **VeriCarryServerMain.swift**（135）— `vericarry-server` 的 @main 入口：`--install-engine` / `--install-model` / `--collect` / 凭据命令，默认调用 `PortableHost.run`。

## VeriCarryTray（18 文件 / 5,097 行）— Windows / Linux 便携托盘与原生设置窗

- **Autostart.swift**（262）— 开机自启：Windows Run 注册表键 / Linux XDG autostart，系统注册状态为真源。
- **CollectionBootstrap.swift**（54）— 设置窗“采集”动作：调用同目录 `vericarry-server --collect <dir>`，规则只在宿主一份。
- **DBusConnection.swift**（420）— Linux 会话总线连接：解析 `DBUS_SESSION_BUS_ADDRESS` unix 传输与 systemd runtime fallback。
- **DBusWire.swift**（677）— D-Bus wire 编解码子集：hello / 名称 / Properties / DBusMenu，纯字节编解码、无平台依赖。
- **EngineBootstrap.swift**（72）— 设置窗“安装引擎”：调用 `vericarry-server --install-engine`，版本 pin 与摘要校验留在 EngineInstaller。
- **HostCommand.swift**（46）— 运行同目录 `vericarry-server` 子命令并返回合并输出，供设置按钮复用宿主规则。
- **HostLauncher.swift**（156）— 托盘宿主启动：仅当 `/health` 无响应时拉起同目录 host，绝不杀非自己启动的进程。
- **LinuxSettingsWindow.swift**（833）— Linux GTK3 原生设置窗：运行时加载 libgtk-3，编辑同一 config.json 的网络/模型/引擎/云端/诊断。
- **LinuxTray.swift**（263）— Linux 托盘：会话总线 StatusNotifierItem + DBusMenu，负责开始/打开设置/退出。
- **ModelBootstrap.swift**（58）— 设置窗“下载模型”：调用 `vericarry-server --install-model <url>`，GGUF 规则留在 ModelInstaller。
- **ShellSettings.swift**（354）— 便携 shell 的设置模型：读写 `~/.vericarry/config.json` 中与宿主共享的键，不形成第二配置面。
- **SingleInstance.swift**（80）— 每用户会话单实例：命名锁/互斥，避免登录自启与手动启动重复。
- **StatusNotifier.swift**（424）— 托盘菜单动作与状态模型：与 macOS/Windows 同形，仅平台绘制适配器不同。
- **TrayPlan.swift**（54）— 托盘菜单数据定义：状态/复制地址/重启/设置/退出，无浏览器页面。
- **TrayResponder.swift**（275）— StatusNotifier 方法调用回答：把 DBus 请求映射为纯数据响应。
- **Win32SettingsWindow.swift**（746）— Windows 原生 Win32 设置窗：读写同一 config.json 键，匹配 macOS 便携设置页。
- **Win32Support.swift**（16）— Win32 字符串桥：作用域 UTF-16 NUL 终止缓冲。
- **Win32Tray.swift**（307）— Windows 通知区托盘：菜单（地址/复制/重启/设置/退出）与设置窗启动。

## VeriCarryTrayEntry（1 文件 / 27 行）— vericarry-tray 入口

- **main.swift**（27）— 便携托盘 @main：Windows 消息循环 / Linux StatusNotifier 运行。

## VeriCarry/Protocol/Transport（12 文件 / 5,536 行）— 传输接缝：socket 唯一持有层

- **HTTPServer.swift**（2,056）— HTTP 服务器主件（双监听器/就绪门/连接生命周期/连接与请求准入/执行身份/请求预算）；只听 `WireListener` / `WireConnection`，不 import Network。
- **HTTPServerLOCBAuthorization.swift**（359）— LOCALB B3 路由权限表与请求证明验证的唯一权威入口：`LOCALBRoutePolicy` / `localbRoutePolicy` / 身份头边界 / dispatch 头白名单 / `verifyLOCALBProtectedRequest`。
- **HTTPServerConnectionContext.swift**（554）— 嵌套 `ConnectionContext`（连接句柄、sendQueue、身份/会话/续接绑定、断开与取消状态、`TransportSecurity`）；`extension HTTPServer` 里保持 `HTTPServer.ConnectionContext` 名字。
- **HTTPServerParamExtract.swift**（335）— 请求参数提取：从 JSON 体/查询串取值的纯读取助手。
- **HTTPServerParsing.swift**（446）— 纯请求解析：JSON 体解码、请求头解析与 `readRequest`（请求行/头/长度守卫/分块读）。
- **HTTPServerResponseHelpers.swift**（276）— 响应写出助手（状态行、头、JSON/错误体与发送小件）。
- **HTTPServerSSE.swift**（262）— SSE 心跳（`startSSEHeartbeat`）与直写 SSE 传输（`sendStreamingHeaders` / `serializeHead` / `sendImmediateSSEChunk` / `sendImmediateSSERaw`）。
- **HTTPServerWireRelay.swift**（263）— 同线格式转发：WireTurn 描述一轮，上游字节原样回写。
- **NetworkTransport.swift**（210）— Network 适配：`NWConnection` / `NWListener` 适配器与 `NetworkTransport.makeListener(Configuration)`；`NW*` 与 `sec_identity_create` 只在这里，`WireConnection` / `WireListener` 协议在 `WireTransport`。
- **PlatformTLS.swift**（435）— 非 Apple socket 监听器的平台 OpenSSL TLS 终止：自签身份、证书固定，客户端身份仍交给 LOCALB 挑战。
- **SocketTransport.swift**（281）— 无 Network 的 socket 传输：`SocketWireListener` / `SocketWireConnection`，loopback 明文或非 Apple 平台 OpenSSL TLS。
- **WireTransport.swift**（59）— `WireConnection` / `WireListener` 协议与状态枚举：传输层对 `HTTPServer` 暴露的唯一接缝。

## VeriCarry/Protocol/Wire（45 文件 / 18,270 行）— 四个 wire 面＋管理面

- **AnthropicMessagesStream.swift**（291）— 把本地答案写成 Anthropic Messages SSE 词表。
- **ChatInfoRules.swift**（198）— 纯 Chat 信息规则：助手回显、主问题提取、会话转写/结算声明分类、工具续接判断与 owner 根的 `root_id(s)` 校验；无 HTTP/DB 依赖。
- **CloudOutbound.swift**（987）— 云端出站写回：CloudOutboundWire（chat/responses/anthropic）与 CloudOutboundSlot 槽位定位，把宿主渲染（契约、IS 块、digest 替换、工具腿折叠）写回客户端自己的请求体而不重建 wire 形状；refine 块与消费契约互斥（bodyCarriesRefine）。
- **ConsumeContractRenderer.swift**（259）— 纯云端 relay 合同注入：Responses `instructions` / Anthropic `system` / Chat 首条 system 槽位写入与 trace 文本；含 `relayRefine`（同一槽写入 /is-refine 重构协议）与消费协议块构造（代码常量＋可选追加）。
- **ExternalResearch.swift**（121）— 外部信息来源（#389）的产品接线：没有网关配置就不列这个工具。
- **HTTPServerAnswerReuse.swift**（594）— Chat 自动答案复用：zero-model 消费、commit-first 四路与随结果返回的风险提示。
- **HTTPServerAnthropic.swift**（605）— Anthropic Messages 入口面（/v1/messages）。
- **HTTPServerBranchRoutes.swift**（195）— 分支路由：/v1/branches 的 fork / delete / list。
- **HTTPServerChat.swift**（204）— Chat 调度入口与共享小件（Reasoning 暴露、身份 helper、失败面）；信息轮/流式/非流式/复用/Digest 渲染已拆到独立文件。
- **HTTPServerChatInfo.swift**（1,362）— Chat 信息轮编排：分类+早期门（side-call / eligibility / 无问题续接）后分三阶段助手——`resolveInformationContext`（检索+冻结）、`adoptInformationTurn`（落轮/身份绑定）、`renderInformationTurn`（契约注入+Digest 替换）；含 turn eligibility、契约 relay、IS 块挂载/冻结回放（`injectingContextBlock`）、降级包装（prepareInfoTurnDegrading）与 terminal 处理；/is-refine 轮换用重构协议且不注入 [Information Space]，普通轮用代码常量 ISConsumptionProtocol。
- **HTTPServerChatNonStreaming.swift**（964）— Chat Completions 非流式端点：参数解析、keepalive、错误面与终端记账。
- **HTTPServerChatStreaming.swift**（758）— Chat Completions 流式端点与 cloud relay 分派：SSE 事件、取消与 terminal 语义。
- **HTTPServerChatTools.swift**（221）— IS/ES 工具分件：chat_round / chat_correct 工具入口与 provider 提示。
- **HTTPServerCompletions.swift**（848）— Completions 端点（复用共享 SSE 发送器）。
- **HTTPServerDigestRendering.swift**（1,136）— Digest 渲染门：已结算 digest 替换、元素折叠、锚点/连续性检查与 render trace。
- **HTTPServerInfoReadTools.swift**（363）— IS/ES 工具分件：is_search / external_research / is_status / roots / reconcile / settlement 读取。
- **HTTPServerInfoSettle.swift**（390）— 信息轮结算与 Live Digest 调度：chat/responses 共享结算门（compaction/tool_leg/非可结算判定与 commit）、ES/IS 事务、warm digest 与 completion block。
- **HTTPServerInfoSettleTools.swift**（467）— IS/ES 工具分件：declare_reuse / es_consume / es_settle。
- **HTTPServerMgmt.swift**（474）— 中央路由与 LOCALB 权限门：route() 的权限判定与唯一路由 switch；域处理在 *Routes 子件；/v1 请求记 ActivityClock 活动戳，responses/anthropic 按 refineScope 选重构协议或消费契约。
- **HTTPServerMgmtReadRoutes.swift**（681）— 管理读路由：search / brief / notes 读 / env / roots / carrier status / settlement / dependency / file / object 与响应 helper。
- **HTTPServerMgmtWriteRoutes.swift**（146）— 管理写路由：客户端凭据签发与吊销、notes 写、chat rounds、roots 注册。
- **HTTPServerModelMgmtRoutes.swift**（330）— 模型路由：模型加载、/v1/models 列表与单项、bootstrap 文档。
- **HTTPServerProjectNoteTools.swift**（566）— IS/ES 工具分件：project_brief / topic / project_note 与 brief 分页；契约状态返回内置协议版本与正文（builtin_version / builtin）。
- **HTTPServerResponses.swift**（190）— Responses 公共入口与 Helpers（输出体/响应对象/事件入队）；流式与非流式路径已拆到独立文件。
- **HTTPServerResponsesHistory.swift**（103）— Responses 历史包装层：保留原入口，委托 `ResponsesHistory` 纯规则。
- **HTTPServerResponsesIdentity.swift**（231）— Responses 身份/会话优先级解析：显式 parent、thread/session、agent/branch。
- **HTTPServerResponsesInfo.swift**（318）— Responses 信息轮：ES demand → IS 检索与注入；不结算分支经共享结算门判定。
- **HTTPServerResponsesNonStreaming.swift**（476）— Responses 非流式端点：解析、复用/消费、生成、结算与错误。
- **HTTPServerResponsesParams.swift**（331）— Responses 参数解析包装：委托 `ResponsesRequestContract` 并记录浅层 trace；先单独解析 input，无可读消息即拒（避免宿主契约块让空 input 返回 200）。
- **HTTPServerResponsesState.swift**（474）— Responses 流式状态机：事件序列、工具调用/URL 引用、取消与完成。
- **HTTPServerResponsesStreaming.swift**（499）— Responses 流式端点入口：预处理与 SSE 头、defer 编排与三阶段调用；阶段助手在 `HTTPServerResponsesStreamingPhases.swift`。
- **HTTPServerResponsesStreamingPhases.swift**（646）— Responses 流式三阶段：`prepareResponsesStream`（准入/身份/续接门/IS 上下文与预算）、`executeResponsesStream`（排队/复用/生成/结算/终止事件；助手 `resolveResponsesStreamInformation` / `serveResponsesStreamReuse` / `generateResponsesStream` / `finishResponsesStreamSuccess`）、`finishResponsesStreamFailure`（审计＋关轮＋`response.failed` 公共尾部）。
- **HTTPServerSettleRoutes.swift**（176）— 结算/复用写路由：es settle/consume 工具桥、declare-reuse、reconcile。
- **HTTPServerToolArguments.swift**（296）— IS/ES 工具分件：传输参数解析与严格工具参数校验。
- **HTTPServerTools.swift**（352）— IS/ES 工具层的公共件：客户端凭据/身份、runInfoTool 路由、复用声明与库打开；按域分件见上（MCP 门 2026-12-12 关闭后不再含 JSON-RPC）。
- **InformationTurnProducer.swift**（17）— chat/Responses 轮次结算用的生产者身份（modelIdentity + SettlementIdentityBinding.Identity），由解析模型快照的运行时注入。
- **ISConsumptionProtocol.swift**（84）— IS 消费协议正文（代码常量，v20）：随包发布、每轮进前缀，不依赖库中 note；`contract@owner` 与设置追加字段只作可选追加（additions），地址前缀行按请求改写。
- **ISRefineProtocol.swift**（139）— `/is-refine` 重构协议（代码常量）：命令解析（裸命令=增量、全库、房名；off/退出等停止）、`[VeriCarry IS 重构协议]` 块文本，以及与消费契约互斥的槽位选择（会话级 refineMode 存 ISContextLedger）。
- **RequestIdentityRules.swift**（179）— 纯请求身份规范化：identifier、显式 agent/session/branch/thread 与拓扑优先级。
- **ResponsesHistory.swift**（125）— 纯 Responses 历史拼装规则（parent history → canonical messages）。
- **ResponsesOutput.swift**（142）— 纯 Responses 输出体构造：output items、in-progress/completed/failed 与 usage。
- **ResponsesPassthrough.swift**（555）— 同 wire 上游透传：只读不重编码。
- **ResponsesRequestContract.swift**（150）— 纯 Responses 请求合同：参数解析、message shape 与错误分类。
- **StreamTokenFilter.swift**（348）— 流式 token 过滤（`NativeSHA256.hexDigest` 指纹，单流单任务）与 `AnswerPlaceholderFilter`：丢弃答案开头模型自发的 `...` / `…` 占位 stub。
- **TurnDigestRendering.swift**（279）— 纯 Digest 元素渲染规则：shape、元素键/文本替换、工具参数替换、`foldedElementText`（渲染与引擎入账共用的同一折叠规则）、freshness gap 与 trace 行。

## VeriCarry/Protocol/Context（7 文件 / 1,987 行）— 规范消息层与摘要前缀压实

- **AgentShapeProfile.swift**（96）— 不是提问的开场白：按来源分类，供替换门判断。
- **DigestPrefixCompaction.swift**（380）— 形态②压实生产者（纯函数）：按渲染后轮大小累计触发检查点＋关键锚（数字/单位）＋有界 brief，与渲染门/引擎/KV 解耦。
- **IRAdapters.swift**（756）— 入口到 canonical IR 的适配；越界形状显式拒绝（fail-closed）。
- **IRCanonical.swift**（181）— canonical context IR 的最小消息层。
- **IRNorm.swift**（236）— 唯一的归一化入口。
- **TurnLifecycle.swift**（221）— 一轮生成给线适配器的接口：轮记录、字节出口、结算方式；IS 读失败时降级转发而不是拒绝整轮。
- **VolatileElementSessions.swift**（117）— 易失元素会话记忆：首用户指纹＋元素键。

## VeriCarry/Protocol/Continuation（1 文件 / 50 行）— 准入、结算与分支

- **BranchLifecycle.swift**（50）— 分支生命周期小件。

## VeriCarry/Inference/Engine（21 文件 / 7,328 行）— 推理载体（MLX / llama.cpp / 云端）

- **CloudAPIRuntime.swift**（586）— 云端 /models 目录与云路由运行时；缺失即未知，不补默认上下文长度。
- **GGUFEngineClient.swift**（425）— GGUF 引擎客户端（llama-server 交互）。
- **MLXCompileCache.swift**（58）— MLX 线程本地编译缓存清理：卸载后释放 traced graph 的 `ArrayDesc` 节点，压低闲置足迹。
- **MLXSessionOps.swift**（459）— 会话操作扩展（ES 投影/内存分支 fork）。
- **ManagedGGUF+Slot.swift**（182）— GGUF 槽位活动扩展。
- **ManagedGGUFRuntime.swift**（371）— GGUF 运行时（settlementConsumption 接线；SlotActivity 扩展）。
- **NativeMLX.swift**（642）— MLX 运行时主件（generate 流/内存池 capture/purge；生成主流程按 `admitGenerationRequest` / `acquireGenerationSession` / `consumeGenerationStream` / `finalizeCancelledGeneration` / `finalizeCompletedGeneration` 分阶段；加载期身份种子教义所在；quiescence/lease 消费方）。请求预算在 `NativeMLXBudget.swift`，完成/取消收尾在 `NativeMLXFinalization.swift`，会话池在 `NativeMLXSessionPool.swift`，生命周期在 `NativeMLXLifecycle.swift`，生成编排在 `NativeMLXGeneration.swift`。
- **NativeMLXBudget.swift**（377）— 请求预算：`budgetRenderedTokens` 渲染计数、`currentEngineIdentity`/`budgetIdentity`、`requestBudgetVerdict` 准入与 `requestBudgetVerdictAdmitted`、内存前缀池抵扣与 `budgetLogLine`。
- **NativeMLXCompletion.swift**（137）— 完成判定与完成行纯逻辑：fail-closed 停因表 `completion(for:)`、诊断路由标签 `completionDiagnosticRoute` 与每轮完成 trace 行 `completionTraceLine`（位置顺序只追加）。
- **NativeMLXContinuity.swift**（105）— 会话续接签名纯逻辑：`isPrefix`、`firstPrefixMismatch`、`messagesMatchForReuse`、`continuityText`、`prefixDiffLine`（角色＋去尾空白文本＋工具存在性）。
- **NativeMLXFinalization.swift**（415）— 生成收尾：`finalizeCancelledGeneration`（取消时预算观测、前缀保留与中断驱逐）与 `finalizeCompletedGeneration`（完成行、session 落账与驱逐触发），含 `GenerationFinalizationInput`/`GenerationFinalizationResult`。
- **NativeMLXGeneration.swift**（1,045）— 生成编排：`generate`、`generateUsingChatSession`、`admitGenerationRequest`、`prepareGenerationPrefill`（`GenerationPrefillInput`/`GenerationPrefillPreparation`）、`observeGenerationToolResults`、`beginGenerationStreamAttempt`、`consumeGenerationStream`、`releaseIdleMemoryIfTight` 与 `AdmittedGenerationRequest`/`GenerationStreamOutcome`。
- **NativeMLXKVCacheConfig.swift**（60）— KV 缓存设置映射：`KVCacheSettings` → 官方 `KVCacheConfiguration`（策略预设/容量，非法值 fail-fast）。
- **NativeMLXLifecycle.swift**（590）— 生命周期：`start` / `startWithLOCALB` 启动与 LOCALB 装配、`stop`、`checkHealth`、`ensureLoaded`、`suspendIfIdle`、空闲计时器与释放内存回收。
- **NativeMLXMessageProjection.swift**（67）— 消息形态投影：`diagnosticNormalizedMessages`（消息签名诊断投影）与 `assistantToJSON`（助手回显 JSON 形，`makeChatMessages` 的逆）。
- **NativeMLXResidency.swift**（311）— MLX 驻留（驻留后端实现）。
- **NativeMLXSessionSelection.swift**（87）— 会话选择纯逻辑：LRU 可驱逐选取与在飞保护、准入前缀比较门、换页/驻留压力原因码、操作租约。
- **NativeMLXSessionPool.swift**（803）— 会话池：`acquireGenerationSession` / `adoptLiveSession` 获取与收养、`cancelledPrefixRetention`、`evictInterruptedExecution`、`evictSessionsIfNeeded` LRU 驱逐（`planSessionEviction` 决策 / `removeEvictedSessions` 原子回收，`SessionEvictionPlan`/`SessionEvictionRemoval`）、`sessionTokens` 与 `logMemory`。
- **NativeMLXToolEchoNorm.swift**（143）— 入站转写工具回显归一化：同位置/拆分的 `tool_calls` 对齐到账本规范形（`ToolEchoNormalization`、`normalizeToolEcho`）。
- **NativeMLXToolSpecs.swift**（66）— 工具 schema 成形：`toolsForChoice`（仅具名 function 选择收窄声明）、`makeToolSpecs` 与 `toSendable`（JSON 工具转官方 `ToolSpec`）。
- **OversizedRuntime.swift**（399）— 超大上下文运行时（stopGeneration 单调意图＋双 stall 重检）。

## VeriCarry/Inference/Memory（3 文件 / 486 行）— 进程内前缀池与会话缓存元数据

- **NativeMLXPrefixPool.swift**（124）— 内存前缀池协调（进程内捕获；不落盘）。
- **PrefixMemoryPool.swift**（329）— 内存前缀池（boundaryHash 快查＋contentDigest 全验双层）。
- **SessionCacheMetadata.swift**（33）— 会话 KV 指纹的转写元数据（进程内，跨 wire 边界传值）。

## VeriCarry/Inference/Policy（9 文件 / 2,934 行）— 门、预算、治理与宿主接缝

- **ExecutionControlling.swift**（100）— 执行控制面。
- **ExecutionLineage.swift**（84）— 执行谱系。
- **ExecutionPolicy.swift**（25）— 执行策略（进程内容量仲裁）。
- **LOCALBHostRuntime.swift**（225）— LOCALB 宿主运行时（双监听器装配）。
- **LOCALBTransportPolicy.swift**（95）— 传输策略（loopback 明文/LAN TLS 判定）。
- **LifecycleGates.swift**（676）— 生命周期门（quiescence/operation gate/drain 纯函数＋计数）。
- **RequestBudget.swift**（819）— 请求预算（只读读数，不做准入）。
- **RuntimeHost.swift**（450）— 宿主接缝：`ServiceError` ＋ `protocol Runtime` ＋ `ProcessRuntime` ＋ 五个子进程 helper；不 import AppKit。
- **ToolGovernance.swift**（460）— 工具调用治理（状态机＋retention/hard cap＋事件发射）。

## VeriCarry/Inference/Host（1 文件 / 223 行）— 无模型的 ES/IS 宿主

- **InfoSpaceRuntime.swift**（223）— IS 运行时装配。

## VeriCarry/Inference/Observe（3 文件 / 845 行）— 执行状态投影与进度观测

- **ExecutionStateProjection.swift**（84）— 执行状态投影。
- **NativeMLXObservation.swift**（193）— MLX 观测（observation 结构）。
- **SlotProgressMonitor.swift**（568）— 槽位进度监视。

## VeriCarry/App（22 文件 / 8,043 行）— macOS UI 壳

- **BackendSelection.swift**（17）— 后端选择小件。
- **BootstrapRunner.swift**（70）— 启动引导跑器（loadLegacyGraph 用 lstat 区分 ENOENT 与 I/O 错）。
- **CollectionLifecycle.swift**（178）— 采集生命周期装配。
- **Config.swift**（930）— 配置读写与 `ConfigStore`（文件/戳/迁移）＋`Tuning` 校准值＋`APIListenMode` 与 `SourceTimeExport`。
- **ExecutionStateGraph.swift**（953）— 执行状态图数据层（单 SQLite 权威＋JSON 迁移/投影；fork 经 mutate 权威面）；ESIS 句柄按 storeFileIdentity 识别换代换名并重开（旧句柄指向备份 inode）；SwiftUI 视图已拆到 `ExecutionStateGraphView.swift`。
- **ExecutionStateGraphView.swift**（430）— 执行状态图 SwiftUI 视图（ExecutionStateGraphView / StateNodeView / LiveExecutionStateView）。
- **ExternalTurnSink.swift**（120）— 外部轮次汇入；ESIS 句柄按 storeFileIdentity 识别换代换名并重开（身份为 nil 的换名窗口保留旧句柄）。
- **FirstRunWizard.swift**（477）— 首启向导（不自动弹面板、alreadyInstalled 自动收尾）。
- **ISRefineDaily.swift**（323）— 每日增量重构调度与触发：22:00 开窗（VERICARRY_IS_REFINE_DAILY_HOUR 可覆盖）、每半小时检查、仅在空闲（近半小时无请求/推理，ActivityClock）时发起 /is-refine 增量；窗口保留到被处理，状态落 ~/.vericarry/state/is-refine-daily.json，日志只写文件。
- **MenuApp.swift**（354）— 菜单栏 App 入口（NSApplication 装配）。
- **MultiFormatCollection.swift**（306）— 多格式采集入口（codex- 前缀剥离等）；ESIS 句柄按 storeFileIdentity 识别换代换名并重开。
- **Settings+CloudAPI.swift**（132）— 云端上游表单：读取已有声明进入编辑、复位/保存（Key 入 Keychain 并启用）、探测标签、删除声明与 Key。
- **Settings+InformationSpace.swift**（360）— 信息空间页：合约框（内置协议版本只读＋可选 contract@owner 追加＋自定义追加）、缺口行、回填修复运行与收尾、归属重试行。
- **Settings+ModelCatalog.swift**（172）— 模型目录：模型/引擎列表、引擎参数编辑器（按参数显示）、草稿配置加载与保存、权重根目录选择。
- **Settings+Rooms.swift**（535）— 房间与工作根目录：根目录增删、房间新建/改名/合并/删除与接手、目录采集回执与归属。
- **Settings.swift**（464）— 设置界面主件（约 30 项 @State；三页 body、设置/版本页、统一命令控制台与小组件；房间/信息空间/云端/模型目录已按领域拆到 `Settings+*.swift`）。
- **SettingsStatusViews.swift**（111）— 只读状态视图（D7：版本脚注/缺口计数/ownership-retry 三段逐字提取）。
- **StatusBarCoordinator.swift**（311）— 状态栏协调（菜单装配、processLaunchStartedAt 采样）；启动每日增量重构调度 ISRefineDaily.start()。
- **TopicSemanticCoordinator.swift**（164）— 摘要落库后给这一轮打标、必要时开新 genesis 段；不写归属。
- **TopicSemanticsBackfill.swift**（42）— `--backfill-topic-semantics` 一次性回放：给已有摘要但无语义的历史轮补打标；新轮由 `TopicSemanticCoordinator` 在摘要时写。
- **TurnDigestScheduler.swift**（1,481）— 摘要调度器：repairLoop 共享骨架＋DigestGenerationGate(limit:1)＋durable ledger refill＋重试分类（有界 badFormat 重试×3＋repeat_penalty）；话题语义队列已拆到 `TurnDigestTopicQueue.swift`（入口保留转发）；文件尾为 ActivityClock（HTTP /v1 活动时间戳，供每日重构判空闲）。
- **TurnDigestTopicQueue.swift**（113）— 话题语义队列：交接列表、空闲探测、重入与重试、测试等待/复位；持久账本仍是权威来源。

## VeriCarry/Headless（7 文件 / 1,978 行）— 无头宿主与安装/采集入口（产品引导、便携宿主与 LOCALB 管理）

- **EngineInstaller.swift**（292）— 跨平台固定版本 llama.cpp 安装器：固定 URL / SHA-256，校验不通过即拒绝，落位托管根 `bin/`。
- **EnvBootstrapEntry.swift**（144）— 环境引导无头入口。
- **LocalBMgmtEntry.swift**（686）— LOCALB 管理无头入口。
- **ModelInstaller.swift**（252）— GGUF 模型下载器：要求 `.gguf` URL，写隐藏 `.partial`，curl 成功后再改名，支持断点续传。
- **PortableCollection.swift**（25）— 便携宿主采集入口：把 `MultiFormatCollection` 的一次性结果暴露给 `--collect` 与托盘设置窗。
- **PortableHost.swift**（507）— 非 Apple 宿主：socket 监听＋可选平台 TLS＋可选 llama.cpp 子进程＋云端模型；读取 config.json 的便携键，无路由或无引擎即拒绝。
- **PortableLocalEngine.swift**（72）— 无头宿主的 llama.cpp 子进程：loopback、单模型单槽；不做孤进程清扫与健康重启（归 App 壳）。

## VeriCarry/System（19 文件 / 4,975 行）— 系统集成、进程与端口共用层

- **BackendConfig+Llama.swift**（115）— llama.cpp 启动参数构建：chat template/jinja、投机采样、flash-attn、mmproj、采样参数与 shell 查找链。
- **BackendConfig.swift**（60）— 本地引擎启动配置（可移植）：可执行文件四级解析（custom/shell/managed bin）＋解析来源，供 `ProcessRuntime` 与引擎身份账本使用。
- **Detector.swift**（344）— 探测器。
- **EngineIdentityLedger.swift**（357）— 引擎身份账本（只记不判；probeVersion 单探测；行带 `engine_id` / `upstream_url`，`latestExactRevision(engineID:upstreamURL:)` 只取该引擎/上游的最新 `install-verify` 40 位 `pinned_ref` 供精确重建；append 无 O_APPEND 为已知 P3）。
- **EngineOrphanSweep.swift**（111）— 引擎孤进程清扫（llama-server 是普通子进程，不随 App 退出）。
- **BinaryDownloader.swift**（254）— 外部二进制下载器：staging 下载、取消、大小上限、URLSession delegate 单次结算与 `installAtomically` 原子安装（含 `BinaryDownloaderError`）。
- **EnvManager.swift**（779）— 环境管理（bootstrap/安装校验/工作目录/trace；`upgradeLlamaCpp` 跟随上游最新，`rebuildLlamaCppExactRevision` 按账本记录 commit 精确重建）；下载器在 `BinaryDownloader.swift`，进程执行在 `EnvironmentProcessRunner.swift`，HF 自举在 `HuggingFaceBootstrapper.swift`，llama.cpp 构建/安装与探测在 `LlamaCppInstaller.swift`，模型下载命令在 `ModelDownloadCommand.swift`。
- **EnvironmentProcessRunner.swift**（121）— EnvManager 进程执行与输出采集：`captureCommand` 取 stdout、`runProcess` 单流式核、`runCommand` 日志回灌、`runCommandWithEnv` 环境内 shell 执行。
- **HuggingFaceBootstrapper.swift**（272）— HF CLI 自举：受管 `hf` 检测、钉版本 uv 下载/校验/解包、Homebrew 与 python3 venv 回退安装。
- **LlamaCppInstaller.swift**（537）— llama.cpp 构建/安装/校验：`setupEnvironment(force:exactRevision:)` 编排 `syncLlamaCppSource`（默认跟随上游最新；给定 40 位 commit 时按精确提交强制检出并清理工作树，检出后校验 HEAD 与 `status --porcelain` 为空；精确重建先清旧构建目录）/ `buildLlamaCppServer`（Metal 构建）/ `installLlamaServer`（二进制与动态库落地）/ `verifyAndRecordLlamaInstall`（`--version` 单探测，账本行记 engine_id 与上游）/ `finishLlamaCppInstall`（安装后清理与收尾）；含 `probeLlamaServerVersion`、`llamaServerRuns`、`findSystemLlamaServer`。
- **ModelDownloadCommand.swift**（157）— HF 下载命令：`formatDownloadCommand` 归一化（仓库/子路径/URL/hf:// → `hf download`）、`buildHfDownload` 子路径与 include 规则、`downloadModel` 下载执行与进度/日志状态。
- **EnvPathHelpers.swift**（30）— HTTP 层从 `EnvManager` 取用的两件路径 helper：稳定 root id（FNV-1a）与已安装工具定位。
- **FileSHA256.swift**（30）— 流式 SHA-256 文件摘要 helper。
- **PlatformSockets.swift**（315）— Windows Winsock / POSIX 的 socket 共用层：listen/accept/connect/read/write/close、启动与错误映射。
- **ProcessInspection.swift**（174）— 进程表读取（`ps` / Windows 快照）与端口归属查询。
- **ProcessRunner.swift**（78）— 进程小件（仅 env/hfEndpoint 存活）。
- **ProcessTermination.swift**（126）— 单进程与进程树终止共用层（含 Linux 僵尸态判定）。
- **Service+ModelCatalog.swift**（102）— 模型目录投影：根目录重扫、`/v1/models` 列表刷新、顶层选择加载、按模型编辑/保存参数草稿。
- **Service.swift**（1,013）— macOS 装配壳（启动路径/端口/清理）；模型目录已拆到 `Service+ModelCatalog.swift`，llama.cpp 参数构建在 `BackendConfig+Llama.swift`；宿主接缝已移到 RuntimeHost.swift。

## VeriCarry/Model（11 文件 / 3,427 行）— 模型身份、目录发现、配置与类型

- **CloudAPIKeychainStore.swift**（225）— 云 API 凭据存取：Apple Keychain 或非 Apple `FileSecretStore`；secret 不进 UserDefaults、profile JSON 与日志。
- **CloudAPIProfile.swift**（174）— 非机密云 API 配置；凭据在 Keychain，按 credentialID 引用。
- **FileSecretStore.swift**（514）— 非 Apple 文件凭据存储：托管根下单 secret 单文件、0600、每次读复核；云 API key 与 LOCALB 身份共用。
- **GGUFModelIdentity.swift**（521）— GGUF 身份：resolve（stamp 缓存）＋streamingSHA256＋FileIdentityParts。
- **InferenceNodeCfg.swift**（249）— 节点配置（单端口：listenerPort/apiPort/localCompatibilityPort 恒 nil；isLoopbackBindHost inet_pton）。
- **InferenceNodeCore.swift**（122）— 跨平台节点常量与纯主机名规则（apiPort / 绑定地址 / mDNS 名）；Bonjour 与 LAN 检测留在 `InferenceNodeCfg`。
- **ModelContextWindow.swift**（60）— 模型上下文窗口的已知事实（云端 200K 基准；本地按实际加载值）
- **ModelHubCatalog.swift**（518）— 本地 checkpoint 发现目录（只读）
- **ModelTypes.swift**（513）— 模型类型（tool-choice schema 校验类型）。
- **ProducerIdentity.swift**（290）— 生产者身份（weights/tokenizer identity；digest 与 byteCount 同描述符版本）。
- **TypesBridge.swift**（241）— 类型桥（JSONValue.messageText/argumentsJSON/CFBoolean 守卫）。

## VeriCarry/Lifecycle（2 文件 / 1,325 行）— 运行时生命周期

- **RuntimeLifecycle.swift**（520）— 运行时生命周期。
- **RuntimeTuning.swift**（805）— 运行时调参门（配置读取＋DEBUG override）。

## VeriCarry/Observability（3 文件 / 484 行）— 运行状态与 trace

- **RuntimeLog.swift**（45）— 运行时日志行与级别；wire 层经此记录，不必命名 AppKit 的 `Service`。
- **RuntimeStateReporter.swift**（172）— 运行时状态报告（可判定快照，日志-状态分离）。
- **TraceLogger.swift**（267）— trace 日志（8MB×5 代轮转＋verbose 分档）。
