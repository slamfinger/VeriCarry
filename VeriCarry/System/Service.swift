import Foundation
import AppKit
import SwiftUI
import Combine
import Synchronization
import VeriCarryRuntimeContract

// MARK: - Local model switch entry

/// The one entry point to a local-model switch, callable from outside the main
/// actor (the HTTP door runs off it). It only forwards to the owner; the
/// arbitration itself stays in `Service.loadHubModel(id:)`.
@MainActor
public func loadLocalModel(id: String) async throws -> String {
    try await Service.shared.loadHubModel(id: id)
}

// MARK: - Backend Configuration

extension HostLogLevel {
    /// Bridge from the portable host seam onto this shell's log panel.
    var serviceLevel: LogLevel {
        switch self {
        case .debug: return .debug
        case .info: return .info
        case .warning: return .warning
        case .error: return .error
        }
    }
}



// MARK: - Service

/// Which listener this process is hosting. The ES/IS host serves `/mcp` and
/// the IS read routes without a model; it is not a model backend.
public enum HostMode: Equatable, Sendable {
    case idle
    case model
    case informationSpace
}

/// Local projection of a `/v1/models` entry. Settings picker and Agent share one
/// list: id is the only load entry; engine/state are display-only.
public struct ModelCatalogChoice: Identifiable, Hashable, Sendable {
    public let id: String
    public let engine: String
    public let state: String
    /// A declared wire never names an engine to load; a local entry always does.
    /// Asking the id whether it contains `/` would put a model chosen from an
    /// arbitrary directory in the cloud section.
    public var isCloud: Bool { engine.isEmpty }
    public var isLoaded: Bool { state == "loaded" }
}

public extension Service {
    /// Menus and panels list only real choices: detected cloud routes + local weights.
    /// Aliases `local` and engine names (mlx / llama / gguf…) are route labels, not
    /// models; listing them gives a click that does nothing.
    nonisolated static let pseudoModelIDs: Set<String> = [
        "local", "mlx", "llama", "llama.cpp", "gguf", "mlx-native",
    ]
}

@MainActor
public final class Service: ObservableObject {
    public static let shared = Service()

    @Published public var status = "已停止"
    @Published public var isRunning = false
    @Published public var modelPath = ""
    @Published public var mlxModelPath = ""
    @Published public var llamaModelPath = ""
    @Published public var backendSelection: BackendSelection {
        didSet { AppConfig.set(backendSelection.rawValue, for: .backendSelection) }
    }
    @Published public private(set) var hostMode: HostMode = .idle
    @Published public var config = ModelConfig()
    @Published public private(set) var inferenceNode = InferenceNodeConfiguration.shared
    /// Read-only engine projection for Execution State (nil = no in-process state).
    @Published public private(set) var executionState: EngineExecutionStateSnapshot?

    /// Directories to search for models (newline-separated absolute paths). Separate
    /// from model choice: changing this only rescans discovery, not the serving engine.
    @Published public internal(set) var modelRoots: [String] = []
    /// Local projection of `/v1/models`: cloud entries use the model name as id, local
    /// entries use `org/name`, split by `/` (`ModelRouteID`).
    @Published public internal(set) var modelChoices: [ModelCatalogChoice] = []
    @Published public var selectedModelChoiceID = ""
    /// Declared cloud upstreams (the panel column). Each is a `/v1/models` route
    /// with the model name as id; this is only an observable copy of the declarations.
    @Published public private(set) var cloudAPIProfiles: [CloudAPIProfile] = []
    /// Models selectable per declaration: the probed list; if probing fails, the manual
    /// fallback. Panel shows "detected N" from it; Agent trusts only route-table ids.
    @Published public private(set) var cloudAPIDiscoveredModels: [String: [String]] = [:]

    private let runtimeState = Mutex<Runtime?>(nil)
    /// Resident gateway: sole listener (/mcp, IS routes, cloud proxy, local engine).
    /// Local model switch swaps only backend; listener and connection table persist.
    private var hostRuntime: InformationSpaceRuntime?
    let cloudAPIRoutes = CloudAPIRouteRegistry()
    private var backendKind: ModelKind?
    private var isStarting = false
    private var isRestarting = false
    /// Increments per refresh. Probing is network I/O; config may change before return—
    /// stale results must be dropped, or a deleted panel entry reappears seconds later.
    private var cloudRouteGeneration = 0

    // MARK: Init

    public init() {
        // The portable trace logger cannot read config.json itself; the shell
        // owns the Settings toggle and hands it over once.
        RuntimeTraceLogger.settingsOverride = { AppConfig.traceDiagnosticsOverride }
        let savedPath = AppConfig.get(.modelPath) ?? ""
        self.modelPath = savedPath
        self.backendSelection = BackendSelection(rawValue: AppConfig.get(.backendSelection) ?? "") ?? .mlx
        self.mlxModelPath = AppConfig.get(.mlxModelPath) ?? ""
        self.llamaModelPath = AppConfig.get(.llamaModelPath) ?? ""

        if savedPath.isEmpty {
            switch backendSelection {
            case .mlx: modelPath = mlxModelPath
            case .llamaCpp: modelPath = llamaModelPath
            case .cloudAPI: modelPath = ""
            }
        } else if backendSelection == .cloudAPI {
            // Local model paths remain persisted independently so switching
            // back from Cloud API does not lose the selected local checkpoints.
            modelPath = ""
        }

        if !savedPath.isEmpty {
            self.config = resolveConfig(for: savedPath)
        }

        // Unified path resolution: when the persisted portable reference resolves to
        // a live model under the external cache, prefer it over any stale absolute
        // path (this survives a cache relocation) and refresh the runtime locators.
        if backendSelection != .cloudAPI, let url = AppConfig.resolvedSelectedModelURL {
            let resolved = url.path
            if resolved != modelPath, FileManager.default.fileExists(atPath: resolved),
               let info = ModelDetector.detect(path: resolved) {
                modelPath = resolved
                AppConfig.set(resolved, for: .modelPath)
                switch info.kind {
                case .mlx: mlxModelPath = resolved; AppConfig.set(resolved, for: .mlxModelPath)
                case .gguf: llamaModelPath = resolved; AppConfig.set(resolved, for: .llamaModelPath)
                }
                self.config = resolveConfig(for: resolved)
            }
        }

        let node = InferenceNodeConfiguration.fromEnvironment(defaultPort: AppConfig.apiPort)

        if let reason = InferenceNodeConfiguration.configure(
            bindHost: node.bindHost,
            advertisedHost: node.advertisedHost,
            port: node.configuredPort,
            bonjourEnabled: node.bonjourEnabled
        ) {
            Self.log("⚠️ \(reason)；未启用局域网监听", level: .warning)
        }

        inferenceNode = InferenceNodeConfiguration.shared
        cloudAPIProfiles = AppConfig.cloudAPIProfiles
        // A model the provider lists only after startup has no route yet; the
        // probe reads the current declaration list rather than a startup copy.
        cloudAPIRoutes.configuredProfiles = { AppConfig.cloudAPIProfiles }
        refreshCloudAPIProvider()
        modelRoots = AppConfig.localModelRoots
        // The protocol layer asks for a load by id and never learns what an
        // engine is; this closure is the whole of that knowledge it can reach.
        ModelArbitration.load = { id in
            try await loadLocalModel(id: id)
        }
    }

    /// Rebuild the Cloud API routes without replacing the active listener or
    /// unloading a local model. Runtime HTTPServers read this registry live.
    ///
    /// Each declaration in the list is a route with the model name as id; a missing Key
    /// skips and logs it; others go live—one unreadable Key must not empty all routes.
    public func refreshCloudAPIProvider() {
        cloudRouteGeneration += 1
        let generation = cloudRouteGeneration
        let profiles = AppConfig.cloudAPIProfiles
        guard !profiles.isEmpty else {
            publishCloudRoutes([])
            return
        }
        // Reading the Keychain can raise a system authorization dialog; on the
        // synchronous Service.init() path it stalls applicationDidFinishLaunching
        // until someone clicks Allow, so the HTTP server, database, and menu bar
        // never start and the log says nothing. Route assembly is lazy (HTTPServer
        // reads the registry live), so one runloop later gives the same result.
        var runnable: [CloudAPIProfile] = []
        for profile in profiles where (try? profile.validate()) != nil {
            runnable.append(profile)
        }
        if runnable.count != profiles.count {
            Self.log(
                "Cloud API: \(profiles.count - runnable.count) 条声明未通过校验，已跳过",
                level: .warning)
        }
        guard !runnable.isEmpty else {
            publishCloudRoutes([])
            return
        }
        Task.detached(priority: .utility) {
            var providers: [CloudAPIGenerationProvider] = []
            var missing: [String] = []
            for profile in runnable {
                let read = Result {
                    try CloudAPIKeychainStore.shared.read(
                        credentialID: profile.credentialID)
                }
                let apiKey: String
                switch read {
                case .success(let storedKey?):
                    apiKey = storedKey
                case .failure(let error):
                    missing.append("\(profile.name): \(error.localizedDescription)")
                    continue
                case .success(nil):
                    missing.append(profile.name)
                    continue
                }

                // VeriCarry asks the provider for its model list with its own key. The key
                // never leaves the Keychain; the Agent only knows ids from `/v1/models`.
                var models: [ProbedCloudModel] = []
                do {
                    models = try await OpenAICompatibleClient.probeModels(
                        profile: profile, apiKey: apiKey)
                } catch {
                    Self.log(
                        "Cloud API: \(profile.name) 探测模型清单失败"
                            + "（\(error.localizedDescription)）",
                        level: .warning)
                }
                if models.isEmpty {
                    let fallback = profile.model.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    guard !fallback.isEmpty else {
                        Self.log(
                            "Cloud API: \(profile.name) 没探测到模型，也没有"
                                + "手工兜底模型名，已跳过",
                            level: .warning)
                        missing.append("\(profile.name): 探测不到模型")
                        continue
                    }
                    Self.log(
                        "Cloud API: \(profile.name) 没探测到模型，退回手工兜底 "
                            + fallback,
                        level: .warning)
                    models = [ProbedCloudModel(id: fallback)]
                } else {
                    Self.log(
                        "Cloud API: \(profile.name) 探测到 \(models.count) 个模型")
                }
                for model in models {
                    if let provider = try? CloudAPIGenerationProvider(
                        profile: profile, apiKey: apiKey, model: model.id,
                        contextWindow: model.contextWindow) {
                        providers.append(provider)
                    }
                }
                // An alias names one more route onto the declared model: the
                // client asks for the alias, the upstream body still carries `model`.
                let alias = (profile.alias ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let upstream = profile.model.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                if !alias.isEmpty, !upstream.isEmpty,
                   let provider = try? CloudAPIGenerationProvider(
                       profile: profile, apiKey: apiKey, model: upstream,
                       routeID: alias) {
                    providers.append(provider)
                }
            }
            let resolvedProviders = providers
            let resolvedMissing = missing
            await MainActor.run {
                guard self.cloudRouteGeneration == generation else {
                    Self.log(
                        "Cloud API: 这一轮探测回来时配置已变，结果丢弃"
                            + "（generation \(generation)）")
                    return
                }
                self.publishCloudRoutes(resolvedProviders, missing: resolvedMissing)
            }
        }
    }

    /// Single write entry point for the route table: install routes, record them, then
    /// refresh the `/v1/models` projection so the panel picker never lags the routes.
    private func publishCloudRoutes(
        _ providers: [CloudAPIGenerationProvider], missing: [String] = []
    ) {
        cloudAPIRoutes.install(providers)
        var discovered: [String: [String]] = [:]
        for provider in providers {
            discovered[provider.profile.id, default: []]
                .append(provider.providerModelID)
            Self.log(
                "[CLOUD_ROUTE] enabled id=\(provider.routeModelID) "
                    + "provider=\(provider.providerModelID)")
        }
        cloudAPIDiscoveredModels = discovered.mapValues { Array(Set($0)).sorted() }
        if !missing.isEmpty {
            Self.log(
                "Cloud API: 未启用 \(missing.joined(separator: ", "))"
                    + "（缺 Keychain 凭据，或探测不到模型且无兜底）",
                level: .warning)
        }
        Task { await refreshModelChoices() }
    }

    /// Called after the declaration table changes: copy and routes update together.
    public func reloadCloudProfiles() {
        cloudAPIProfiles = AppConfig.cloudAPIProfiles
        refreshCloudAPIProvider()
    }

    public var hasStartTarget: Bool {
        switch backendSelection {
        case .mlx: return canStartLocal(.mlx)
        case .llamaCpp: return canStartLocal(.gguf)
        case .cloudAPI:
            return AppConfig.cloudAPIProfiles.contains { profile in
                (try? profile.validate()) != nil
                    && (try? CloudAPIKeychainStore.shared.read(
                        credentialID: profile.credentialID)) != nil
            }
        }
    }

    public func canStartLocal(_ expectedKind: ModelKind) -> Bool {
        let path = expectedKind == .gguf ? llamaModelPath : mlxModelPath
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return false }
        return ModelDetector.detect(path: path)?.kind == expectedKind
    }

    public var isInformationSpaceHostRunning: Bool {
        isRunning && hostMode == .informationSpace
    }

    public var backendDisplayName: String {
        switch backendSelection {
        case .mlx: return ModelKind.mlx.displayName
        case .llamaCpp: return ModelKind.gguf.displayName
        case .cloudAPI: return "Cloud API"
        }
    }

    public func selectModel(_ path: String) {
        guard FileManager.default.fileExists(atPath: path),
              let info = ModelDetector.detect(path: path) else { return }

        switch info.kind {
        case .mlx:
            mlxModelPath = path
            AppConfig.set(path, for: .mlxModelPath)
        case .gguf:
            llamaModelPath = path
            AppConfig.set(path, for: .llamaModelPath)
        }

        modelPath = path
        AppConfig.set(path, for: .modelPath)
        // Portable identity: persist (root_id + relative) when the model lives in an
        // external cache root; the absolute path remains only as a runtime locator.
        AppConfig.persistReference(forAbsolutePath: path)
    }

    public func start(_ selection: BackendSelection) async {
        if selection == .cloudAPI {
            // Enabling Cloud API adds a request route to the listener that is
            // already serving (or starts the model-free IS host if none is).
            // It must never load local weights: the button says "Cloud API",
            // and a click that cold-loads an 18 GB MLX model performs a different
            // action than the one the operator asked for.
            await startCloudAPI()
            return
        }
        backendSelection = selection
        await startSelected()
    }

    // MARK: Logging

    nonisolated public static func log(_ message: String, level: LogLevel = .info) {
        runtimeLog(message, level: level)
    }

    // MARK: Public Config

    public var currentConfig: ModelConfig {
        config
    }

    // MARK: Configuration Resolution

    nonisolated func resolveConfig(for path: String) -> ModelConfig {
        if let saved = AppConfig.savedConfig(for: path) {
            return saved
        }

        if let recommended = AppConfig.recommendedConfig(for: path) {
            return recommended
        }

        return ModelConfig.fromModel(path)
    }

    // MARK: Config Logging

    /// Startup configuration is one line: model/source/ctx/sampling switches together,
    /// with `source=` printed once per resolve — including the recovery path that loads
    /// no model — so every launch stays a single self-contained piece of evidence.
    private func logResolvedConfig(_ config: ModelConfig, path: String) {
        let source = AppConfig.savedConfig(for: path) != nil
            ? "saved"
            : (AppConfig.recommendedConfig(for: path) != nil ? "recommended" : "default")
        Self.log(
            "[CFG] source=\(source) model=\(modelName(from: path))"
            + " ctx=\(config.ctxSize) gpu=\(config.gpuLayers)" +
            " temp=\(config.temperature) topP=\(config.topP) topK=\(config.topK) minP=\(config.minP)" +
            " rep=\(config.repeatPenalty) pres=\(config.presencePenalty) flash=\(config.flashAttention)" +
            " jinja=\(config.jinja) codex=\(config.codexMode) mtp=\(config.useMTP)" +
            " draftN=\(config.specDraftNMax) thinkOff=\(config.disableThinking)"
        )
    }

    // MARK: Node Configuration

    public var inferenceBaseURL: String {
        inferenceNode.baseURLString
    }

    public var inferenceAPIBaseURL: String {
        inferenceNode.apiBaseURLString
    }

    public var isLANEnabled: Bool {
        inferenceNode.isLANEnabled
    }

    public func configureInferenceNode(bindHost: String, advertisedHost: String? = nil, port: Int = AppConfig.apiPort, bonjourEnabled: Bool = true) {
        guard !isRunning else {
            Self.log("⚠️ 服务运行中不能修改推理节点地址，请先停止服务。", level: .warning)
            return
        }

        if let reason = InferenceNodeConfiguration.configure(
            bindHost: bindHost,
            advertisedHost: advertisedHost,
            port: port,
            bonjourEnabled: bonjourEnabled
        ) {
            Self.log("⚠️ \(reason)", level: .warning)
            status = "⚠️ \(reason)"
            return
        }

        inferenceNode = InferenceNodeConfiguration.shared

        Self.log("🌐 推理节点配置: bind=\(inferenceNode.bindHost):\(inferenceNode.port), advertised=\(inferenceNode.advertisedHost):\(inferenceNode.port), LAN=\(inferenceNode.isLANEnabled)")
    }

    public func configureLocalNode(port: Int = AppConfig.apiPort) {
        configureInferenceNode(
            bindHost: InferenceNodeDefaults.defaultBindHost,
            advertisedHost: InferenceNodeDefaults.defaultBindHost,
            port: port,
            bonjourEnabled: false
        )
    }

    public func configureLANNode(advertisedHost: String = InferenceNodeDefaults.localAdvertisedHost, port: Int = AppConfig.apiPort, bonjourEnabled: Bool = true) {
        configureInferenceNode(
            bindHost: InferenceNodeDefaults.lanBindHost,
            advertisedHost: advertisedHost,
            port: port,
            bonjourEnabled: bonjourEnabled
        )
    }

    // MARK: Start

    public func start(path: String, loadingID: String? = nil) async {
        guard !isStarting, !isRestarting else {
            Self.log("⚠️ 服务正在启动或重启中，忽略重复启动请求", level: .warning)
            return
        }

        isStarting = true
        defer { isStarting = false }

        await internalStart(path: path, loadingID: loadingID)
    }

    /// Loads a local model by its id in `/v1/models` — select, unload the old, start
    /// the new; this is the only path. Arbitration is not left to callers: the engine
    /// follows the snapshot (GGUF only to llama.cpp, a quantized config only to MLX),
    /// the old engine stops fully before the new one starts, and the two are never
    /// live at once. Cost: one cold prefill (physical fact), booked by `[ENGINE]`.
    ///
    /// Idempotent: returns at once when it already serves, sparing a cold prefill.
    @discardableResult
    public func loadHubModel(id: String) async throws -> String {
        guard let plan = ModelHubCatalog.plan(for: id) else {
            throw ServiceError.backendNotAvailable(
                "\(id)：本机没发现这个可装载的模型"
                    + "（不在 Hugging Face 缓存里，也不在设置面板登记的模型目录里；"
                    + "或缺权重文件、无法判定该用哪个引擎）")
        }
        let kind: ModelKind = plan.engine == "llama" ? .gguf : .mlx
        if isRunning, hostMode == .model, !isStarting,
           modelPath == plan.path, ModelArbitration.current.loaded == id {
            return "loaded"
        }
        let from = hostMode == .model ? modelName(from: modelPath) : "none"
        Self.log(
            "[ENGINE] switch from=\(from) to=\(id) engine=\(plan.engine) "
                + "cold_prefill=required")
        backendSelection = kind == .gguf ? .llamaCpp : .mlx
        selectModel(plan.path)
        await start(path: plan.path, loadingID: id)
        // `start` refuses to run twice, so a second switch accepted while this
        // one is in flight comes back here with the *other* model serving (or
        // nothing serving). Reporting "loaded" then would be a lie; there is one
        // switch at a time, and the caller waits for `GET /v1/models`.
        guard isRunning, hostMode == .model, ModelArbitration.current.loaded == id else {
            throw ServiceError.backendNotAvailable(status)
        }
        return "loaded"
    }

    public func startSelected() async {
        switch backendSelection {
        case .mlx:
            await startLocal(expectedKind: .mlx)
        case .llamaCpp:
            await startLocal(expectedKind: .gguf)
        case .cloudAPI:
            await startCloudAPI()
        }
    }

    func startCloudAPI() async {
        guard !isStarting, !isRestarting else { return }
        if isRunning {
            // Refresh the live table in place; no listener changes.
            refreshCloudAPIProvider()
            if hostMode == .model {
                status = "● 运行中 (本地模型 + Cloud API)"
                return
            }
            status = "● 运行中 (信息空间 + Cloud API)"
            RuntimeStateReporter.shared.setContext(
                backend: "Cloud API",
                model: cloudAPIRoutes.defaultModelID ?? "cloud-api",
                enginePort: nil)
            return
        }

        isStarting = true
        defer { isStarting = false }
        // internalStartCloudAPI refreshes exactly once; calling it here too
        // issued two concurrent /models probes against the same provider.
        await internalStartCloudAPI()
    }

    private func internalStartCloudAPI() async {
        refreshCloudAPIProvider()
        // Cloud API is a request route on the shared product HTTPServer, not
        // a competing listener. The IS host keeps it available with no local weights.
        await startInfoSpaceService()
        if isRunning {
            RuntimeStateReporter.shared.setContext(
                backend: "Cloud API",
                model: cloudAPIRoutes.defaultModelID ?? "cloud-api",
                enginePort: nil)
        }
    }

    /// Starts the model-independent ES/IS host: it owns the HTTP listener, `/mcp`,
    /// and IS read routes, so MLX / llama.cpp need not load first.
    public func startInformationSpaceService() async {
        guard !isStarting, !isRestarting else {
            Self.log("⚠️ 服务正在启动或重启中，忽略重复启动请求", level: .warning)
            return
        }

        isStarting = true
        defer { isStarting = false }
        await startInfoSpaceService()
    }

    private func startLocal(expectedKind: ModelKind) async {
        let path = expectedKind == .gguf ? llamaModelPath : mlxModelPath
        backendSelection = expectedKind == .gguf ? .llamaCpp : .mlx

        guard !path.isEmpty else {
            status = "❌ 请先选择 \(expectedKind.displayName) 模型"
            return
        }

        modelPath = path
        await start(path: path)
    }

    /// Restart the selected backend without dropping the listener.
    ///
    /// A restart reloads a backend; the gateway owns the port and the accepted
    /// connections. `stop()` closes both, so restarting a local model cut an
    /// in-flight cloud stream — and the local branch then never came back,
    /// because `startSelected()` re-entered `start(path:)` under the same
    /// `isRestarting` flag that guards it. `internalStart*` unloads the engine
    /// and installs the new backend in place; a changed port still rebinds
    /// inside `ensureHostListening`.
    public func restartSelected() async {
        guard isRunning, !isRestarting, !isStarting else { return }

        isRestarting = true
        defer { isRestarting = false }

        if backendSelection == .cloudAPI {
            // A cloud selection has no local weights to reload: a restart re-probes
            // the provider and keeps serving its routes on the host.
            await internalStartCloudAPI()
        } else if hostMode == .informationSpace {
            await startInfoSpaceService()
        } else if hostMode == .model {
            await internalStart(path: modelPath)
        }
        // `.idle` cannot reach here: the guard above needs `isRunning`, and
        // `.idle` is only ever set together with `isRunning = false`.
    }

    /// The resident gateway listener starts once: model changes swap only its backend.
    /// If already running, return it as-is; never cancel it to "restart the service".
    private func ensureHostListening() async -> InformationSpaceRuntime? {
        let wantedPort = inferenceNode.port
        if let hostRuntime, hostRuntime.listeningPort == wantedPort { return hostRuntime }
        if let hostRuntime {
            await hostRuntime.stop()
            self.hostRuntime = nil
        }
        let node = inferenceNode
        let runtime = InformationSpaceRuntime(cloudAPIRoutes: cloudAPIRoutes)
        do {
            try await runtime.start(port: node.port)
            hostRuntime = runtime
            Self.log("[READY] \(node.apiBaseURLString) host=informationSpace")
            return runtime
        } catch {
            Self.log("❌ 信息空间服务启动失败: \(error.localizedDescription)", level: .error)
            await runtime.stop()
            return nil
        }
    }

    private func startInfoSpaceService() async {
        // Returning to the host backend unloads the local engine; the listener stays put.
        await stopLocalEngine()
        // The host serves no model, so discovery and the runtime state file must
        // stop naming one. A restart used to clear this inside `stop()`.
        ModelArbitration.fail()
        RuntimeStateReporter.shared.clearContext()
        guard let host = await ensureHostListening() else {
            status = "❌ 信息空间服务启动失败"
            isRunning = false
            hostMode = .idle
            return
        }
        // No local engine behind the gateway: the listener itself stays up.
        host.installLocalBackend(nil)
        runtimeState.withLock { $0 = nil }
        backendKind = nil
        isRunning = true
        hostMode = .informationSpace
        status = cloudAPIRoutes.modelEntries.isEmpty
            ? "● 运行中 (信息空间服务)"
            : "● 运行中 (信息空间 + Cloud API)"
        // No local engine behind the gateway: the probe would read a nil
        // runtime, fail, and restart the listener every 10 s.
        await refreshModelChoices()
        // Failed incremental attribution retries persist across restarts.
        TurnDigestScheduler.replayRoomAssignAtLaunch()
        // Summary backlog is memory-only: lost on exit, rebuilt from gaps in the store.
        TurnDigestScheduler.replayPendingDigestsAtLaunch()
        // Turn accounting and timing need no model: complete on open, no user Start.
        TurnDigestScheduler.backfillSourceTimesAtLaunch()
        // One-off: replay historical turns that have a digest and no semantics.
        TopicSemanticsBackfill.runIfRequested()
    }

    /// `loadingID` is the `/v1/models` id a switch was accepted for. It is the
    /// only thing that lets the discovery list say "loading" instead of
    /// "on_disk" while the engines hand over — see `ModelArbitration`.
    private func internalStart(path: String, loadingID: String? = nil) async {
        // Unload only the replaced engine; listener and in-flight cloud streams stay put.
        await stopLocalEngine()
        ModelArbitration.stopServing()
        // An engine that outlived its app is invisible to arbitration: the table
        // says nothing is loaded while the weights still hold memory. Clear those
        // before loading, or the new engine coexists with the orphan.
        await EngineOrphanSweep.sweep(
            executables: [BackendConfig.llama.executable],
            trace: RuntimeTraceLogger.shared.trace)

        guard !path.isEmpty else {
            ModelArbitration.fail()
            await fallBackToInfoSpaceHost(after: "路径为空")
            return
        }

        guard FileManager.default.fileExists(atPath: path) else {
            ModelArbitration.fail()
            await fallBackToInfoSpaceHost(after: "模型文件不存在：\(path)")
            return
        }

        guard let info = ModelDetector.detect(path: path) else {
            ModelArbitration.fail()
            await fallBackToInfoSpaceHost(after: "无法识别的模型目录：\(path)")
            return
        }

        modelPath = path

        let resolvedConfig = resolveConfig(for: path)
        applyConfig(resolvedConfig)
        logResolvedConfig(resolvedConfig, path: path)

        backendKind = info.kind

        // The switch was accepted for this id: from here on the list says
        // `loading` until the runtime is serving or the attempt is abandoned.
        if let loadingID {
            ModelArbitration.begin(
                loading: loadingID, engine: info.kind == .gguf ? "llama" : "mlx")
        }

        // The engine follows the weights: MLX directory → mlx, `.gguf` → llama.cpp.
        // A persisted engine choice must not block this; a wrong choice is auto-corrected.
        backendSelection = info.kind == .gguf ? .llamaCpp : .mlx

        let node = inferenceNode

        Self.log("[NODE] backend=\(info.backendName) bind=\(node.bindHost):\(node.port) advertised=\(node.advertisedHost):\(node.port) lan=\(node.isLANEnabled)")

        let runtime: Runtime

        switch info.kind {
        case .mlx:
            runtime = NativeMLX(
                info: info, config: currentConfig, cloudAPIRoutes: cloudAPIRoutes,
                servesHTTP: false)

        case .gguf:
            let backendConfig = BackendConfig.llama

            guard FileManager.default.fileExists(atPath: backendConfig.executable) else {
                let errorMessage = "❌ 未找到 llama-server 可执行文件"
                Self.log(errorMessage, level: .error)
                await fallBackToInfoSpaceHost(after: "未找到 llama-server 可执行文件")
                return
            }

            runtime = ManagedGGUFRuntime(
                config: resolvedConfig, backendConfig: backendConfig,
                cloudAPIRoutes: cloudAPIRoutes, servesHTTP: false)
        }

        runtimeState.withLock {
            $0 = runtime
        }

        do {
            // Listener first: it belongs to the information space, not to the model.
            // A cold load that hangs or dies must not take 8000 off the air — cloud
            // forwarding, IS read/write and /mcp stay reachable while the engine is
            // still loading (and after it fails).
            guard let gateway = await ensureHostListening() else {
                throw ServiceError.backendNotAvailable("信息空间网关没有起来")
            }
            try await runtime.start(info, port: node.port)
            // The engine serves: install its backend. The listener and its existing
            // connections are untouched by the swap.
            gateway.installLocalBackend(runtime.gatewayBackend)

            let statusLabel = info.backendName
            isRunning = true
            hostMode = .model
            status = "● 运行中 (\(statusLabel))"
            // Failed incremental attribution retries persist across restarts.
            TurnDigestScheduler.replayRoomAssignAtLaunch()
            // Summary backlog is memory-only: lost on exit, rebuilt from store gaps.
            TurnDigestScheduler.replayPendingDigestsAtLaunch()
            // Turn accounting and timing need no model: complete on open, no Start.
            TurnDigestScheduler.backfillSourceTimesAtLaunch()

            // State snapshot backend identity: external tools read the engine's
            // internal port from state/runtime.json, not inferred from trace text.
            RuntimeStateReporter.shared.setContext(
                backend: info.backendName,
                model: modelName(from: info.path),
                enginePort: (runtime as? ManagedGGUFRuntime)?.enginePort)
            Self.log("[READY] \(node.apiBaseURLString)")
            let servingEngine = info.kind == .gguf ? "llama" : "mlx"
            let servingID = loadingID ?? ModelHubCatalog.id(forPath: path)
                ?? modelName(from: info.path)
            ModelArbitration.settle(loaded: servingID, engine: servingEngine)
            // Next open restores from this: in-memory weights cannot survive a launch,
            // the selected engine must persist, else round one is "not loaded".
            AppConfig.lastLocalModelID = servingID
            // Switching model or engine costs one cold prefill: weights change, prefix
            // pool clears. Physics, not a defect; outside the digest folding account:
            // "cold this round" and "digest did not fold" stay separate facts.
            Self.log(
                "[ENGINE] ready engine=\(servingEngine) model=\(modelName(from: info.path)) "
                    + "exclusive=1 cold_prefill=paid")
            await refreshModelChoices()

            if info.kind == .gguf {
                let environment = ProcessInfo.processInfo.environment
                let configuredSlots = Int(environment["VERICARRY_LLAMA_PARALLEL"] ?? "1") ?? 1
                let slots = max(1, min(4, configuredSlots))
                let ngl = environment["VERICARRY_LLAMA_NGL"] ?? "\(resolvedConfig.gpuLayers)"
                let flashAttn = environment["VERICARRY_LLAMA_FLASH_ATTN"] ?? "on"
                let specNMax = environment["VERICARRY_LLAMA_SPEC_NMAX"] ?? "\(max(1, resolvedConfig.specDraftNMax))"
                Self.log("🧩 llama.cpp 性能配置: parallel=\(slots) | ngl=\(ngl) | specNMax=\(specNMax) | flash-attn=\(flashAttn)")
            }

        } catch {
            Self.log("❌ 启动失败: \(error.localizedDescription)", level: .error)
            status = "❌ \(error.localizedDescription)"
            isRunning = false
            await runtime.stop()

            runtimeState.withLock {
                $0 = nil
            }

            // Model load failure must not take the service down: the IS read/write
            // endpoints and `/mcp` belong to the information space host, independent of
            // model load success. Every failure path of `internalStart` must restore
            // that host to the port; stopping the host up front and never restoring it
            // leaves port 8000 with no listener and MCP gone.
            await fallBackToInfoSpaceHost(after: error.localizedDescription)
        }
    }

    /// Hand the same port back to the model-less information space host, per the
    /// `stopModelService()` contract: model absence (user stop, start failure) must
    /// not take MCP or IS read/write down; status keeps the failure reason visible.
    private func fallBackToInfoSpaceHost(after reason: String) async {
        // Nothing is serving after this point, and the discovery list must not
        // keep claiming one is.
        ModelArbitration.fail()
        Self.log("↩️ 模型未启动，回落到信息空间服务：\(reason)", level: .warning)
        await startInfoSpaceService()
        if hostMode == .informationSpace {
            status = "● 运行中 (信息空间服务) — 模型启动失败：\(reason)"
        } else {
            status = "❌ \(reason)"
        }
    }

    private func applyConfig(_ config: ModelConfig) {
        self.config = config
    }

    // MARK: Model Config Persistence

    public func saveConfigAsModelDefault() {
        guard !modelPath.isEmpty else {
            Self.log("⚠️ 当前没有模型，无法保存模型配置", level: .warning)
            return
        }

        AppConfig.save(currentConfig, for: modelPath)
        Self.log("💾 已保存模型配置: \(modelName(from: modelPath))")
    }

    public func clearModelConfig() {
        guard !modelPath.isEmpty else { return }

        AppConfig.remove(for: modelPath)

        let restored = resolveConfig(for: modelPath)
        applyConfig(restored)

        Self.log("🧹 已清除用户模型配置，恢复默认配置: \(modelName(from: modelPath))")
    }

    // MARK: Stop

    /// Stop the current listener (model or host) without automatic fallback: takeover,
    /// restart, network switch and quit use it; only an explicit model stop falls back.
    public func stop() async {

        // Record whether a live entity exists before zeroing it: a second stop (after
        // `stopModelService`) must not log "service stopped" again — no-op noise.
        let wasRunning = isRunning || runtimeState.withLock { $0 != nil }
        await stopLocalEngine()
        if backendKind == .gguf {
            let node = inferenceNode
            _ = await cleanupOwnedProcessesOnPort(
                node.configuredPort,
                executable: BackendConfig.llama.executable
            )
        }

        malloc_zone_pressure_relief(nil, 0)
        RuntimeTraceLogger.shared.flush()

        // Explicit stop stops the gateway too (user presses stop, quits, changes port).
        // Switching local models uses `internalStart`: unload engine, keep the listener.
        if let host = hostRuntime {
            hostRuntime = nil
            await host.stop()
        }
        isRunning = false
        hostMode = .idle
        backendKind = nil
        status = "已停止"
        // No engine is serving this listener any more; the list must say so.
        // A switch that is still in flight re-states `loading` right after this
        // call (internalStart begins it only once the old runtime is gone).
        ModelArbitration.forget()
        RuntimeStateReporter.shared.clearContext()

        if wasRunning {
            Self.log("✅ 服务已停止，显存/内存已清空", level: .info)
        }
    }

    /// Unload the local engine only. Listener and accepted connections belong to the
    /// gateway: model switch or unload must never cut an in-flight cloud stream.
    private func stopLocalEngine() async {
        // Point the gateway back at the host backend first: the engine's HTTPServer shell
        // shares the gateway's admission scheduler, so stopping it first closes both.
        hostRuntime?.installLocalBackend(nil)
        let runtime = runtimeState.withLock { state -> Runtime? in
            let runtime = state
            state = nil
            return runtime
        }
        if let runtime {
            await runtime.stop()
        }
    }

    /// User stops the model: unload it, then hand the same port back to the model-less
    /// information space host so MCP and IS read/write do not disappear with the model.
    public func stopModelService() async {
        guard hostMode == .model else { return }
        await stop()
        // User explicitly stopped the local model: do not auto-install it on next launch.
        AppConfig.lastLocalModelID = nil
        await startInformationSpaceService()
    }

    // MARK: Execution State projection

    /// Refresh the read-only engine execution-state projection (consumed by the
    /// Execution State window). Only the native runtime has a session graph; external
    /// processes and the host get nil — no fabricated state; lock-held snapshot, no IO.
    public func refreshExecutionState() {
        let runtime = runtimeState.withLock { $0 }
        guard let native = runtime as? NativeMLX else {
            if executionState != nil { executionState = nil }
            return
        }
        executionState = native.executionStateSnapshot()
    }

    // MARK: Restart

    public func restart(path: String) async {
        guard !path.isEmpty else { return }
        guard isRunning, !isRestarting, !isStarting else { return }

        isRestarting = true
        defer { isRestarting = false }

        await internalStart(path: path)
    }

    public func forceRestart() async {
        guard hasStartTarget || isInformationSpaceHostRunning else {
            Self.log("⚠️ 没有可启动的 backend，跳过重启", level: .warning)
            return
        }

        guard !isStarting, !isRestarting else { return }

        if isRunning {
            await restartSelected()
        } else {
            await startSelected()
        }
    }



}
