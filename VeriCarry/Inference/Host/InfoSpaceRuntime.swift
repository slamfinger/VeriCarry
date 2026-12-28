import Foundation
import LOCALBCore
import VeriCarryRuntimeContract
import Synchronization
import VeriCarry2Experimental

/// The ES/IS service host: an HTTP listener with no model, no upstream
/// provider, and no inference path.
///
/// It exists because the MCP settlement surface (`/mcp`) and the IS read
/// routes are consumers in their own right: an external agent that runs its
/// own model must be able to reach them without VeriCarry loading MLX or
/// llama.cpp. It is deliberately NOT a provider proxy — every inference route
/// refuses with `backendNotAvailable`, and there is no upstream client to
/// reach. The listener resolves LOCALB through the same default path as every
/// other site, so protected routes stay fail-closed until the host is
/// activated.
public final class InformationSpaceRuntime: Runtime, @unchecked Sendable {
    private struct State {
        var httpServer: HTTPServer?
        /// Gateway's own (no-engine) backend, restored when a local engine is
        /// unloaded. The listener and its live connections are never touched.
        var hostBackend: HTTPServer.Backend?
        var port: Int?
        var running = false
    }

    private let state = Mutex(State())
    private let cloudAPIRoutes: CloudAPIRouteRegistry

    /// start/stop as one transaction. The state Mutex guards fields only; a stop
    /// landing while the listener is still starting saw no server to stop, and
    /// the start then published a listener that stop had already returned from.
    private let lifecycleLock = AsyncLock()

    public var isRunning: Bool { state.withLock { $0.running } }
    public var isGenerating: Bool { cloudAPIRoutes.activeRequestCount > 0 }
    public var isInProcess: Bool { true }

    public init(cloudAPIRoutes: CloudAPIRouteRegistry = CloudAPIRouteRegistry()) {
        self.cloudAPIRoutes = cloudAPIRoutes
    }

    /// `Runtime` conformance. The information-space host has no model, so the
    /// descriptor is not consulted; callers that already hold one may use it.
    public func start(_ info: ModelInfo, port: Int) async throws {
        try await start(port: port)
    }

    public func start(port: Int) async throws {
        try await startWithLOCALB(port: port, localbHostDirectory: nil)
    }

    /// Same default host resolution as the managed inference entries: an
    /// activated host supplies transport identity AND request authorization
    /// from one verified context; before activation the listener stays
    /// transport-only and protected routes remain fail-closed (503).
    public func startWithLOCALB(
        port: Int,
        localbHostDirectory: URL?,
        keychainStore: LOCALBKeychainSignerStore = LOCALBKeychainSignerStore(),
        transportIdentityStore: LOCALBTransportIdentityStore =
            LOCALBTransportIdentityStore()
    ) async throws {
        await lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        let node = await MainActor.run {
            InferenceNodeConfiguration.shared.snapshot()
        }
        // Capture the thread-safe route registry, not the Runtime instance,
        // in HTTPServer's long-lived Sendable callbacks.
        let cloudRoutes = cloudAPIRoutes
        let server = HTTPServer(
            port: port,
            modelId: "vericarry-information-space",
            bindHost: node.bindHost,
            bonjourEnabled: node.bonjourEnabled,
            generateHandler: { requestId, _, _, _, messages, tools, config, onChunk, onToolCall, onReasoning in
                guard let requestedModelID = config.requestedModelID,
                      cloudRoutes.contains(modelID: requestedModelID) else {
                    // Local model name/alias: the host has no engine, but VeriCarry
                    // performs the switch itself. POST-then-poll is not a client
                    // duty; that gate makes codex fail the whole turn.
                    if let requestedModelID = config.requestedModelID,
                       requestedModelID == ModelRouteID.localAlias
                        || ModelHubCatalog.plan(for: requestedModelID) != nil {
                        switch ModelHubCatalog.localServe(requestedModelID) {
                        case .switching(let target):
                            throw ServiceError.backendNotAvailable(
                                "正在装载本地模型 \(target)（一次冷 prefill）；"
                                    + "装好后重发这一轮即可，不需要再调 load 接口")
                        case .nothingOnDisk:
                            throw ServiceError.backendNotAvailable(
                                "本机没有可装载的模型：设置面板里选一个本地模型，"
                                    + "或确认权重在模型目录/ Hugging Face 缓存里")
                        case .serving(let id):
                            throw ServiceError.backendNotAvailable(
                                "\(id) 已在本机的模型宿主里服务；"
                                    + "当前监听者是信息空间宿主，不能替它推理")
                        }
                    }
                    return try await Self.unsupportedGenerate(
                        requestId: requestId, agentId: nil, sessionId: "",
                        logicalBranchId: "main", messages: messages, tools: tools,
                        config: config, onChunk: onChunk, onToolCall: onToolCall,
                        onReasoning: onReasoning)
                }
                return try await cloudRoutes.generate(
                    requestId: requestId, modelID: requestedModelID,
                    messages: messages, tools: tools, config: config,
                    onChunk: onChunk, onToolCall: onToolCall, onReasoning: onReasoning)
            },
            forkBranchHandler: { _, _, _, _ in
                throw RuntError.generationFailed("信息空间服务宿主不提供模型分支")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw RuntError.generationFailed("信息空间服务宿主不提供模型分支")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { [weak self] in
                await self?.checkHealth() ?? false
            },
            additionalModelEntriesProvider: {
                cloudRoutes.modelEntries
            },
            cancelGenerationHandler: { requestId in
                cloudRoutes.cancel(requestId: requestId)
            },
            passthroughProfileProvider: { modelID, wire in
                cloudRoutes.passthroughRoute(modelID: modelID, wire: wire)
            },
            cloudModelWiresProvider: { modelID in
                cloudRoutes.wires(forModelID: modelID)
            },
            unknownModelProbe: { modelID in
                await cloudRoutes.probe(modelID: modelID)
            }
        )

        try LOCALBHostRuntime.applyDefault(
            to: server,
            bindHost: node.bindHost,
            hostDirectory: localbHostDirectory,
            keychainStore: keychainStore,
            transportIdentityStore: transportIdentityStore,
            plaintextCompatibilityPort: node.localCompatibilityPort
        )
        try await server.startAndWaitUntilReady()
        state.withLock {
            $0.hostBackend = server.backendSnapshot
            $0.httpServer = server
            $0.port = port
            $0.running = true
        }
    }

    /// Actual listen port (`nil` = not listening); gateway rebuilds on port change.
    var listeningPort: Int? { state.withLock { $0.running ? $0.port : nil } }

    /// Installs local engine backend on resident listener; nil restores host.
    /// Changes only who answers; no listener cancel, no connection-table change.
    func installLocalBackend(_ backend: HTTPServer.Backend?) {
        let (server, hostBackend) = state.withLock {
            ($0.httpServer, $0.hostBackend)
        }
        guard let server, let resolved = backend ?? hostBackend else { return }
        server.install(resolved)
    }

    public func stop() async {
        await lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        cloudAPIRoutes.cancelAll()
        let server = state.withLock { currentState -> HTTPServer? in
            let server = currentState.httpServer
            currentState.httpServer = nil
            currentState.hostBackend = nil
            currentState.port = nil
            currentState.running = false
            return server
        }

        server?.stop()
    }

    public func checkHealth() async -> Bool {
        isRunning
    }

    /// Reached only when the requested model has no route on this host (loadable but
    /// unloaded local models are reported at the call site). The host forwards
    /// cloud routes, so the cause is a name absent from cloud declarations and not a
    /// catalog local model. List both exits so clients need not guess.
    private static func unsupportedGenerate(
        requestId: String,
        agentId: String?,
        sessionId: String,
        logicalBranchId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult {
        let requested = (config.requestedModelID ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let asked: String
        if requested.isEmpty {
            asked = "请求没有带模型名，本宿主没有路由可走"
        } else if requested == ModelRouteID.informationSpace {
            // Any unrecognized name falls back to the host pseudo id
            // (HTTPServer.requestedModelID): this branch is unnamed or an unknown name.
            asked = "请求点名的模型本宿主不认，没有路由可走"
        } else {
            asked = "模型 \(requested) 在本宿主没有路由"
        }
        throw ServiceError.backendNotAvailable(
            asked + "。云端：填 GET /v1/models 里列出的模型名（设置面板没配 Key 就没有云端条目）；"
                + "本地：填 local；本机加载哪个权重由操作者在设置面板选，VeriCarry 自己切换，"
                + "切好后重发这一轮。")
    }
}
