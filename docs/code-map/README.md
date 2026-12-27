# VeriCarry 代码骨架入口（CODE_MAP）

**快照**：`main` @ `d585b01b`，2026-12-27 现树。
**范围**：产品源码 336 个 Swift 文件 / 111,947 行（`git ls-files '*.swift'` 排除 `VeriCarryTests/`、`*/Tests/`、`tools/`、`build/` 与 `Package.swift`）。下方模块表与 [逐文件字典](FILES.md) 仍是 2026-12-21 `ab1cb253` 的逐模块读数（那一版 330 / 111,741 的筛选式当时未记录），未按新筛选式重算。
**用法**：先读本页建立模块与入口地图，再按任务进入 [逐文件字典](FILES.md)。
**边界**：本页是导航，不替代源码与测试；行为以当前源码为准。
**移植**：Windows / Linux 的目标与缺口见 [PORTABILITY.md](PORTABILITY.md)。

## 1. 模块规模

| 模块 | 文件 | 行数 | 角色 |
|---|---:|---:|---|
| VeriCarryRuntimeContract | 75 | 30,743 | ES/IS 语义核心（MLX-free，SQLite；libc 只经 `LibC.swift`） |
| VeriCarry2Experimental | 17 | 2,704 | MLX 载体（执行状态、分段引擎、内存前缀身份） |
| ExternalBrain | 2 | 278 | 网关后的可选外部网页来源 |
| VeriCarryCollection | 26 | 8,759 | 会话采集与独立导出 target |
| QoderTurns | 1 | 164 | 单文件轮次重建工具（`vericarry-qoder-turns`） |
| LOCALBCore | 12 | 6,447 | 局域网信任域（vendored，swift-crypto） |
| VeriCarryHeadless | 4 | 400 | 无头 OpenAI 兼容中继（loopback，零第三方依赖） |
| VeriCarryHeadlessEntry | 1 | 12 | `vericarry-headless` 入口 |
| VeriCarryServerEntry | 1 | 135 | `vericarry-server` 入口（宿主 / 安装 / 采集 / 凭据 CLI） |
| VeriCarryTray | 18 | 5,085 | Windows / Linux 便携托盘与原生设置窗 |
| VeriCarryTrayEntry | 1 | 27 | `vericarry-tray` 入口 |
| VeriCarry/Protocol/Transport | 12 | 5,466 | 传输接缝：socket 唯一持有层 |
| VeriCarry/Protocol/Wire | 44 | 16,979 | 四个 wire 面＋管理面 |
| VeriCarry/Protocol/Context | 7 | 1,771 | 规范消息层与摘要前缀压实 |
| VeriCarry/Protocol/Continuation | 9 | 1,583 | 准入、结算与分支 |
| VeriCarry/Inference/Engine | 21 | 7,108 | 推理载体（MLX / llama.cpp / 云端） |
| VeriCarry/Inference/Memory | 3 | 486 | 进程内前缀池与会话缓存元数据 |
| VeriCarry/Inference/Policy | 9 | 2,855 | 门、预算、治理与宿主接缝 |
| VeriCarry/Inference/Host | 1 | 220 | 无模型的 ES/IS 宿主 |
| VeriCarry/Inference/Observe | 3 | 845 | 执行状态投影与进度观测 |
| VeriCarry/App | 21 | 7,589 | macOS UI 壳 |
| VeriCarry/Headless | 7 | 1,888 | 无头宿主与安装/采集入口（产品引导、便携宿主与 LOCALB 管理） |
| VeriCarry/System | 19 | 4,935 | 系统集成、进程与端口共用层 |
| VeriCarry/Model | 11 | 3,502 | 模型身份、目录发现、配置与类型 |
| VeriCarry/Lifecycle | 2 | 1,276 | 运行时生命周期 |
| VeriCarry/Observability | 3 | 484 | 运行状态与 trace |
| **合计** | **330** | **111,741** | |

## 2. 模块依赖

`VeriCarryRuntimeContract` 被 103 个产品文件 import，覆盖 16 个模块：

- App 13 · Wire 36 · Continuation 8 · Context 4 · System 6 · Headless 6 · Engine 5 ·
  Model 5 · Policy 3 · Transport 2 · Memory 2 · Observability 2 · Host 1 · Lifecycle 1 ·
  Tray 3 · VeriCarry2Experimental 6。

其余跨模块 import（按 import 语句数计，同一文件的两个条件分支各计一次）：

```text
VeriCarryRuntimeContract ← 103（上列）
VeriCarryInferenceHost   ← 65（根包 target：Contract 之外的宿主接缝、策略与类型）
LOCALBCore               ← 17（Engine 4 · Wire 6 · Transport 2 · Headless 3 · Policy 1 · Host 1）
VeriCarry2Experimental   ← 7（Engine 4 · Memory 2 · Host 1）
VeriCarryHTTPServer      ← 5（ServerEntry 1 · Tray 4）
VeriCarryCollection      ← 4（App 3 · QoderTurns 1）
VeriCarryPlatformSockets ← 4（Transport 2 · Headless 1 · HeadlessRelay 1）
ExternalBrain            ← 1（Wire/ExternalResearch）
VeriCarryHeadless        ← 1（VeriCarryHeadlessEntry）
VeriCarryTray            ← 2（VeriCarryTrayEntry 2）
```

App 只 import Contract / Collection / InferenceHost，不 import Wire、Transport 与任何推理载体；
`VeriCarry2Experimental` 只被推理层（Engine / Memory / Host）import。

## 3. 入口索引

ES/IS 核心文件公共前缀：`Packages/VeriCarryRuntime/Sources/VeriCarryRuntimeContract/`。
采集文件公共前缀：`Packages/VeriCarryCollection/Sources/VeriCarryCollection/`。

| 任务 | 入口 | 继续读 |
|---|---|---|
| App 启动 | `VeriCarry/App/MenuApp.swift`（344） | `StatusBarCoordinator.swift`（310）→ `VeriCarry/System/Service.swift`（988） |
| 服务宿主 | `VeriCarry/System/Service.swift`（988，模型目录 `Service+ModelCatalog.swift` 99 / llama.cpp 参数 `BackendConfig+Llama.swift` 115） | `VeriCarry/Inference/Host/InfoSpaceRuntime.swift`（220，无模型）或 `Engine/NativeMLX.swift`（642）/ `ManagedGGUFRuntime.swift`（315） |
| HTTP | `VeriCarry/Protocol/Transport/HTTPServer.swift`（2,082，连接上下文 `HTTPServerConnectionContext.swift` 571 / LOCALB 授权 `HTTPServerLOCBAuthorization.swift` 359 / SSE `HTTPServerSSE.swift` 224 / 解析 `HTTPServerParsing.swift` 426 / 参数提取 `HTTPServerParamExtract.swift` 285 / 响应助手 `HTTPServerResponseHelpers.swift` 261） | `Wire/HTTPServerTools.swift`（267，子件 350 / 467 / 320 / 561 / 206 / 296）/ `HTTPServerChat.swift`（204，子件 1,170 / 945 / 736 / 1,089）/ `HTTPServerCompletions.swift`（792）/ `HTTPServerResponses.swift`（191，流式 528，阶段助手 `HTTPServerResponsesStreamingPhases.swift` 649 / 非流式 607）/ `HTTPServerMgmt.swift`（442，子件 646 / 146 / 347 / 148 / 195） |
| off-Apple 宿主 | `Packages/VeriCarryServerEntry/Sources/VeriCarryServerEntry/VeriCarryServerMain.swift`（135） | `VeriCarry/Headless/PortableHost.swift`（469）→ `PortableLocalEngine.swift`（72）/ `SocketTransport.swift`（281）/ `PlatformTLS.swift`（435） |
| 无头中继 | `Packages/VeriCarryHeadless/Sources/VeriCarryHeadless/HeadlessRunner.swift`（20） | `LoopbackHTTPServer.swift`（188）→ `OpenAIRelay.swift`（131） |
| ES/IS 启动 | `Bootstrap.swift`（205） | `ESISDatabase.swift`（693）＋ `ESISDatabaseCurrentSchema.swift`（843）＋ `ESISDatabaseAnswerReuse.swift`（1,140）＋ `ESISDatabaseCarrier.swift`（238）＋ `ESISDatabaseChatSession.swift`（351）＋ `ESISDatabaseCoreHelpers.swift`（259）＋ `ESISDatabaseDemandSettle.swift`（255）＋ `ESISDatabaseDependencies.swift`（1,143）＋ `ESISDatabaseExternalFiles.swift`（288）＋ `ESISDatabaseFailureAudit.swift`（506）＋ `ESISDatabaseGraphAuthority.swift`（364）＋ `ESISDatabaseLegacyGraph.swift`（234）＋ `ESISDatabaseManagedCont.swift`（328）＋ `ESISDatabaseRoomCloseout.swift`（602）＋ `ESISDatabaseRoots.swift`（277）＋ `ESISDatabaseSettleConsume.swift`（386）＋ `ESISDatabaseSettleSummary.swift`（560）＋ `ESISDatabaseSettleWrite.swift`（645）＋ `ESISDatabaseSourceIdentity.swift`（388）＋ `ESISDatabaseSourceTimeBackfill.swift`（313）＋ `ESISDatabaseSpaceAssignment.swift`（611）＋ `ESISDatabaseSpaces.swift`（323）＋ `ESISChatTurns.swift`（452）＋ `ESISTurnDigests.swift`（937）＋ `ESISExternalTurns.swift`（917）＋ `ESISMcpTurnLedger.swift`（466）＋ `ESISProjectNotes.swift`（1,240）＋ `ESISRenderingSnapshots.swift`（102）＋ `ESISRootContentSettlement.swift`（679）＋ `ESISDemandRetrieval.swift`（810）＋ `ESISRootSourceAccess.swift`（692） |
| 结算 / 消费 | `SettleConsume.swift`（483） | `DeclarativeResult.swift`（770）/ `SnapshotContract.swift`（920）/ `ManagedCont.swift`（576）/ `ISAdmission.swift`（259） |
| 检索 | `InfoLoop.swift`（1,105，文件来源扫描在 `InfoLoopFileScanner.swift`，索引来源扫描在 `InfoLoopIndexedSourceScanner.swift`，会话来源扫描在 `InfoLoopChatScanner.swift`，轮摘要扫描在 `InfoLoopTurnScanner.swift`，结算摘要扫描在 `InfoLoopSettlementScanner.swift`，解析状态在 `InfoLoopResolutionContext.swift`，提交在 `InfoLoopResolutionCommit.swift`，文本匹配在 `InfoLoopTextMatcher.swift`） | `ESISDemandRetrieval.swift`（810）/ `ESISRootContentSettlement.swift`（679）/ `ESISRootSourceAccess.swift`（692）/ `SegmentationTables.swift`（45） |
| 摘要前缀替换 / 压实 | `VeriCarry/Protocol/Context/DigestPrefixCompaction.swift`（334） | `ISContextLedger.swift`（314，内存摘要链＋进程内冻结渲染块）/ `HTTPServerDigestRendering.swift`（1,089，替换门）/ `VeriCarry/App/TurnDigestScheduler.swift`（1,431，话题队列 `TurnDigestTopicQueue.swift` 113） |
| 推理 | `VeriCarry/Inference/Engine/NativeMLX.swift`（642，生成主流程分阶段：`admitGenerationRequest` / `acquireGenerationSession` / `consumeGenerationStream` / `finalizeCancelledGeneration` / `finalizeCompletedGeneration`） | 生成编排在 `NativeMLXGeneration.swift`（1,041，generate 与分阶段助手）；生命周期在 `NativeMLXLifecycle.swift`（629，start/stop/加载/挂起）；请求预算在 `NativeMLXBudget.swift`（377，准入判定与预算 trace 行）；完成/取消收尾在 `NativeMLXFinalization.swift`（415）；会话池在 `NativeMLXSessionPool.swift`（803）；纯逻辑子件 `NativeMLXSessionSelection.swift`（87）/ `NativeMLXToolEchoNorm.swift`（143）/ `NativeMLXContinuity.swift`（105）/ `NativeMLXToolSpecs.swift`（66）/ `NativeMLXKVCacheConfig.swift`（60）/ `NativeMLXMessageProjection.swift`（67）/ `NativeMLXCompletion.swift`（137，完成判定表＋完成行）/ `MLXSessionOps.swift`（459）/ `NativeMLXPrefixPool.swift`（124）/ `PrefixMemoryPool.swift`（329）/ `LifecycleGates.swift`（676） |
| GGUF | `ManagedGGUFRuntime.swift`（315） | `GGUFEngineClient.swift`（292） |
| 采集 | `CollectionRunner.swift`（385） | `TranscriptSourceAdapter.swift`（83）→ `Adapters/*` → `TranscriptTailer.swift`（907，路径访问 `TranscriptPathAccess.swift` 190 / 游标 `TranscriptCursorStore.swift` 278 / 扫描 `TranscriptScanner.swift` 499）/ `TurnAccumulator.swift`（724）→ `CandidateInbox.swift`（263）/ `Core/CollectionCandidateInbox.swift`（930，SQLite 底层 `Core/CollectionSQLite.swift` 238） |
| Apple 侧无头 | `VeriCarry/Headless/EnvBootstrapEntry.swift`（144） | `LocalBMgmtEntry.swift`（686）/ `EngineInstaller.swift`（266）/ `ModelInstaller.swift`（226）/ `PortableCollection.swift`（25） |
| 便携托盘 | `Packages/VeriCarryTrayEntry/Sources/VeriCarryTrayEntry/main.swift`（27） | `TrayPlan.swift`（54）→ `Win32Tray.swift`（307）/ `LinuxTray.swift`（263）→ `Win32SettingsWindow.swift`（746）/ `LinuxSettingsWindow.swift`（833）→ `HostLauncher.swift`（156） |

## 4. 按任务阅读路径

- **协议 / API**：`MenuApp` → `Service` → `InformationSpaceRuntime` 或模型宿主 → `HTTPServer` → `HTTPServerTools` / Chat / Responses（纯规则在 `ChatInformationRules` / `RequestIdentityRules` / `ResponsesRequestContract` / `ResponsesHistory` / `ResponsesOutput` / `ResponsesContinuationPayloads`）→ continuation / settlement 入口 → 核心。
- **结算 / IS**：`Bootstrap` → `ESISDatabase` → `SettlementConsumption` → `DeclarativeResult` / `SnapshotContract` / `ManagedContinuation`。
- **采集**：`CollectionRunner` → `TranscriptSourceAdapter` → 各 adapter → `TranscriptTailer` / `TurnAccumulator` / `PlatformFile` → `CandidateInbox`。
- **推理 / KV**：`NativeMLX` → `NativeMLXPrefixPool` / `PrefixMemoryPool` / `MLXCompileCache` → `MLXSessionOps`；GGUF 走 `ManagedGGUFRuntime` → `GGUFEngineClient`。
- **摘要 / 前缀替换**：`TurnDigestScheduler`（生成＋有界重试）→ `ISContextLedger`（内存摘要链 / 进程内冻结渲染块）→ `DigestPrefixCompaction`（检查点边界＋有界 brief）→ `HTTPServerDigestRendering` 替换门（覆盖/连续性/轮账校验，bounded fail-open）、`TurnDigestRendering` 纯元素规则；阈值与开关在 `VeriCarry/Lifecycle/RuntimeTuning.swift`。
- **off-Apple 宿主**：`VeriCarryServerMain` → `PortableHost`（socket 监听＋可选平台 TLS＋子进程/云端）→ `HTTPServer` / Wire；`--install-engine` / `--install-model` / `--collect` 分别落到 `EngineInstaller` / `ModelInstaller` / `PortableCollection`。
- **无头中继**：`VeriCarryHeadlessMain` → `HeadlessRunner` → `LoopbackHTTPServer` → `OpenAIRelay`（只转发到上游，不含 ES/IS）。
- **便携托盘**：`vericarry-tray` → `TrayPlan` → `Win32Tray` / `LinuxTray` → 原生设置窗 → `HostLauncher` 按需拉起 `vericarry-server`；托盘只是启动器，不复制宿主规则。
- **UI**：`MenuApp` / `StatusBarCoordinator` → `Settings` / `ExecutionStateGraph` / `TurnDigestScheduler`。

## 5. 平台边界

- `VeriCarryRuntimeContract/LibC.swift` 是核心唯一的 C 库门；非 Apple 的文件调用由 `WindowsFileSystem.swift` 把合成 fd 映射到 `HANDLE`。
- `Network` 只出现在 `Protocol/Transport/NetworkTransport.swift`；`HTTPServer` 只认 `WireListener` / `WireConnection`（`WireTransport.swift`），由 `NetworkTransport` 或 `SocketTransport` 提供实现。
- `SocketTransport` 提供 loopback 明文监听；非 Apple 的 LAN TLS 由 `PlatformTLS.swift` 用系统 OpenSSL（Linux）或 SChannel（Windows）终止，`HTTPServer` 仍把客户端身份留给 LOCALB 挑战。
- `Security` 出现在 5 个文件：`LOCALBProductionSigner`、`LOCALBTransportIdentityStore`、`CloudAPIKeychainStore`、`NetworkTransport`（仅 Apple 编译）与 `HTTPServerTools`（`canImport` 守卫）。非 Apple 的密钥与传输身份走 `FileSecretStore` / `LOCALBTransportIdentityFile`。
- `CoreFoundation` 只出现在 3 个文件：`TypesBridge.swift`（`canImport` 守卫）、`ManagedGGUF+Slot.swift`（App 目标）与 `Core/SnapshotSupport.swift`；`CFGetTypeID` 判断共 5 处（另含 `SlotProgressMonitor` 2 处）。
- `CryptoKit` 仍写在 3 个产品文件：`InformationLoop` / `DeclarativeResult`（`canImport` 守卫）与 `VeriCarry2Experimental/PrefixIdentity`；其余加密走 swift-crypto 的 `Crypto`（17 个文件）。
- `VeriCarry2Experimental` 是 MLX 载体；Protocol 与 App 不 import 该载体。
- 便携 server/tray 入口不依赖 AppKit；`VeriCarryTray` 只按平台加载 Win32 / GTK3 / DBus，业务规则留在宿主。

## 6. 更新

本页与 [逐文件字典](FILES.md) 随 `main` @ `a56a699b`（2026-12-20）现树重算（330 文件 / 111,663 行；llama.cpp 在 Latest 之外新增 Rebuild Exact Revision：`EngineRecipe.isExactRevision`/`exactRevisionCloneCommands`/`exactRevisionCheckoutCommands`、`EngineIdentityLedger.latestExactRevision`、`EnvManager.rebuildLlamaCppExactRevision`、`LlamaCppInstaller.setupEnvironment(force:exactRevision:)`；本轮阶段拆分的 21 个助手收紧为 `private`）。
计数口径：`git ls-files` 中 `VeriCarry/` 与 `Packages/*/Sources/` 下的产品 Swift 文件，排除 `*Tests*`、`tools/` 与所有 `Package.swift`；
行数按 `wc -l`；`VeriCarryTests/` 不计入。代码变动后同步重算模块计数并重新生成 FILES.md，不要只改单条数字。
