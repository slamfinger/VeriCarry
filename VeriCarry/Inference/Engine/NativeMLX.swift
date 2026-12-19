import Foundation
import Crypto
import LOCALBCore
import Synchronization
import MLX
import MLXLMCommon
import MLXLLM
import MLXHuggingFace
import MLXVLM
import Tokenizers
import LOCALBCore
import VeriCarry2Experimental
import VeriCarryRuntimeContract

/// Native MLX runtime. Inference state is owned by the official ChatSession API.
/// VeriCarry retains only service state around that API.
public final class NativeMLX: Runtime, @unchecked Sendable {
    /// Semantic KV-cache identity for THIS in-process runtime instance (owns one
    /// ModelContainer / KV set). Instance-scoped and meaningful, NOT a raw memory
    /// address, so cross-process cache non-sharing can be audited by comparing it.
    public let cacheIdentity: String = "cache-" + UUID().uuidString.lowercased()
    nonisolated final class ManagedSession: @unchecked Sendable {
        let session: ChatSession
        var history: [Chat.Message]
        /// Message-level transcript in VeriCarry JSON form (client echo form for
        /// assistant turns). Persisted next to an official cache snapshot so a
        /// reloaded session continues the delta contract; NOT a token ledger.
        var historyJSON: [JSONValue]
        var lastActivity = Date()
        /// KV configuration fingerprint at session creation. Configuration change
        /// forbids reuse of old cache.
        let kvFingerprint: String?
        /// Tool schema used by the last successfully completed generation.
        /// Nil means the cache's tool-template prefix is unknown (e.g. restored
        /// checkpoint or a generation interrupted before completion).
        var toolSchemaFingerprint: String?
        /// The gate identity of the live execution. It is assigned when a
        /// generation uses the session.
        var executionKey: AgentExecutionKey?
        /// Thinking configuration at creation. nil means not recorded; cross-request
        /// adoption must reject because unknown is not compatible. Same-key reuse
        /// uses the existing kvFingerprint gate; this field adds a criterion for
        /// adopting an unfamiliar shard under a different request-level sessionId.
        let thinkingDisabled: Bool?
        /// Active generation or lifecycle-operation owner. The eviction planner
        /// treats every non-nil owner as protected; fork/save use operation-scoped ids.
        var inFlightRequestId: String?

        init(
            session: ChatSession,
            history: [Chat.Message],
            historyJSON: [JSONValue] = [],
            kvFingerprint: String? = nil,
            thinkingDisabled: Bool? = nil
        ) {
            self.session = session
            self.history = history
            self.historyJSON = historyJSON
            self.kvFingerprint = kvFingerprint
            self.thinkingDisabled = thinkingDisabled
        }
    }

    /// Eviction report from evictSessionsIfNeeded, consumed by admission observation
    /// for row-level accounting.
    private struct SessionEvictionReport {
        var evicted = 0
        var evictedTokens = 0
        var warmSessions = 0
        var warmTokens = 0
        /// Residency byte dimension reading; all zero when residency is unknown,
        /// so the dimension does not trigger eviction.
        var warmBytes = 0
        var evictedBytes = 0
        var byteBudget = 0
    }

    struct State {
        var modelContainer: ModelContainer?
        /// Oversized models are served by the segmented runtime
        /// instead of the container path; nil for fitting models.
        var oversized: OversizedRuntime?
        var httpServer: HTTPServer?
        var isRunning = false
        var lifecycle: Lifecycle = .stopped
        var lastActivity = Date()
        var sessions: [String: ManagedSession] = [:]
        var modelCapabilityContract: ModelCapabilityContract?
        var activeRequestTasks: [String: Task<GenerationResult, Error>] = [:]
        /// Request intent survives the async ensureLoaded → task-registration
        /// gap. Suspend must not unload the runtime while this is non-empty.
        var pendingRequestIds: Set<String> = []
        /// The first completion after load includes kernel first-compile and weight
        /// residency costs. These costs may only be consumed once and must not be
        /// used as throughput evidence; they are reset on load or restore completion.
        var postLoadWarmup = PostLoadWarmupTracker()
    }

    nonisolated enum Lifecycle: Equatable {
        case stopped
        case loading
        case running
        case suspending
        case suspended
        case resuming
    }

    let state = Mutex(State())
    let modelPath: String
    let baseConfig: ModelConfig
    /// Active session byte residency metric derived from model config.json geometry.
    /// nil when geometry unreadable → byte dimension disabled: it is better not to
    /// evict than to evict warm sessions with a guessed constant.
    private let residency: LiveSessionResidency?
    private let lifecycleGate = RuntimeLifecycleGate()
    let gateHolder = Mutex(SessionGenerationGate())
    /// Execution lineage log bounded to 128 entries; records queries only and does
    /// not influence decisions.
    let lineage = ExecutionLineage()
    /// Read-only observability recorder. It never participates in
    /// cache-hit decisions or the inference lifecycle — each hook is a single
    /// increment beside an existing trace/engine value. See NativeMLXObservation.
    public let observation = NativeMLXObservation()
    let traceLogger = RuntimeTraceLogger.shared
    private let toolGovernance = ToolGovernance { line in
        RuntimeTraceLogger.shared.trace(line)
    }
    private let cloudAPIRoutes: CloudAPIRouteRegistry
    /// False when the process-lifetime gateway owns the only listener: the
    /// engine builds its backend but never binds a port, so a model switch
    /// cannot cancel a live cloud stream.
    private let servesHTTP: Bool
    /// Budget identity (model + tokenizer content fingerprint + template format)
    /// cached once per model path. The tokenizer fingerprint is a content hash of
    /// tokenizer files; recomputing per request would turn the gate itself into a
    /// new overhead source.
    private let budgetIdentityCache =
        Locked<(path: String, model: String, tokenizer: String)?>(nil)
    /// Idle-unload clock. Owned by the engine, started with the model and
    /// cancelled when it stops; nothing outside may drive `suspendIfIdle`.
    private let idleTicker = Locked<Task<Void, Never>?>(nil)

    public var isInProcess: Bool { true }
    /// Backend view for the process-lifetime gateway. Present whenever this
    /// engine loaded with `servesHTTP: false`: the exact same handler set it
    /// would have served on its own listener, minus the listener.
    public var gatewayBackend: HTTPServer.Backend? {
        state.withLock { $0.httpServer?.backendSnapshot }
    }
    public var isGenerating: Bool {
        state.withLock { !$0.activeRequestTasks.isEmpty || !$0.pendingRequestIds.isEmpty }
            || cloudAPIRoutes.activeRequestCount > 0
    }
    public var isRunning: Bool { state.withLock { $0.isRunning } }

    public init(
        info: ModelInfo,
        config: ModelConfig,
        cloudAPIRoutes: CloudAPIRouteRegistry = CloudAPIRouteRegistry(),
        servesHTTP: Bool = true
    ) {
        self.modelPath = info.path
        self.baseConfig = config
        self.cloudAPIRoutes = cloudAPIRoutes
        self.servesHTTP = servesHTTP
        self.residency = LiveSessionResidency.resolve(modelPath: info.path)
        state.withLock {
            $0.modelCapabilityContract = Self.buildCapabilityContract(
                modelPath: info.path, config: config
            )
        }
        Memory.memoryLimit = RuntimeTuning.mlxMemoryLimitBytes
        Memory.cacheLimit = RuntimeTuning.mlxCacheLimitBytes
    }

    /// Declared model_type and context length read from the model repository's
    /// config.json.
    private nonisolated static func readDeclaredCapabilities(
        modelPath: String
    ) -> (modelType: String?, contextLength: Int?) {
        guard
            let data = try? Data(
                contentsOf: URL(fileURLWithPath: modelPath)
                    .appendingPathComponent("config.json")
            ),
            let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        else { return (nil, nil) }
        let modelType = obj["model_type"] as? String
        // Composite checkpoints (e.g. Qwen3.5 MoE VLM) keep the text-model
        // geometry under `text_config`; the top level then has no
        // max_position_embeddings and the old parser declared no window at all.
        let textConfig = obj["text_config"] as? [String: Any]
        let contextLength = (obj["max_position_embeddings"] as? Int)
            ?? (obj["ctxSize"] as? Int)
            ?? (textConfig?["max_position_embeddings"] as? Int)
            ?? (textConfig?["ctxSize"] as? Int)
        return (modelType, contextLength)
    }

    /// Source-separated parser combining declared, measured, and config data into
    /// a three-state contract. Architectures not measured remain unverified and do
    /// not drive runtime behavior.
    private nonisolated static func buildCapabilityContract(
        modelPath: String, config: ModelConfig
    ) -> ModelCapabilityContract {
        let declared = readDeclaredCapabilities(modelPath: modelPath)
        var contract = ModelCapabilityContract.resolve(
            backend: "NativeMLX",
            modelType: declared.modelType,
            contextLength: declared.contextLength,
            serializeGeneration: RuntimeTuning.serializeGeneration,
            maxKVSize: RuntimeTuning.maxKVSize
        )
        // The safety gate admits min(configured ctxSize, declared window).
        // Publish that same value so a client cannot configure a prompt the
        // gate will refuse.
        contract.effectiveContextLength = Self.contextSafetyBudget(
            config: config, base: config, contract: contract)
        return contract
    }

    /// Public query entry consumed by HTTPServer's capabilitiesProvider.
    public func capabilityContract() -> ModelCapabilityContract? {
        state.withLock { $0.modelCapabilityContract }
    }

    // MARK: - Context Safety Gate

    /// Effective context budget: the tighter of request/base ctx config and the
    /// model's declared length. If both are invalid, the gate is closed (nil).
    private nonisolated static func contextSafetyBudget(
        config: ModelConfig,
        base: ModelConfig,
        contract: ModelCapabilityContract?
    ) -> Int? {
        let configured = config.ctxSize > 0 ? config.ctxSize : base.ctxSize
        guard configured > 0 else { return nil }

        if let declared = contract?.contextLength, declared > 0, declared < configured {
            return declared
        }
        return configured
    }

    /// Exact content token count via tokenizer verification. Only string content
    /// is counted, not rendered templates. Content tokens form a strict lower
    /// bound of rendered prompt tokens; if this lower bound exceeds the budget,
    /// the actual prompt definitely exceeds it, ensuring no false positives.
    /// Tools text is included in the count.
    private nonisolated static func contentTokenDemand(
        messages: [JSONValue],
        tools: [JSONValue]?,
        container: ModelContainer
    ) async -> Int {
        var leaves: [String] = []
        collectStringLeaves(messages, into: &leaves)
        if let tools {
            collectStringLeaves(tools, into: &leaves)
        }
        guard !leaves.isEmpty else { return 0 }

        let text = leaves.joined(separator: "\n")
        let tokenizer = await container.tokenizer
        return tokenizer.encode(text: text, addSpecialTokens: false).count
    }

    /// The step tiers are keyed on tokens, but the cheap work estimate is
    /// measured bytes-per-token (`RuntimeTuning.TokenRatio`): CJK runs ~3 bytes
    /// per character at ~1 token each, so a 64k-token prompt can estimate 48k
    /// and never downshift. Tokenize only when the byte upper bound could move
    /// this turn into another tier.
    nonisolated static func shouldTokenizePrefillWork(
        roughPrefillTokens: Int,
        maximumPrefillTokens: Int
    ) -> Bool {
        guard maximumPrefillTokens > roughPrefillTokens else { return false }
        return RuntimeTuning.prefillStepTier(prefillTokens: roughPrefillTokens)
            != RuntimeTuning.prefillStepTier(prefillTokens: maximumPrefillTokens)
    }

    /// A tool-schema identity is reusable only after a generation using that
    /// schema completes. Interrupted/failed attempts may have changed the live
    /// ChatSession prefix without committing the corresponding history ledger.
    nonisolated static func toolSchemaFPAfterGenAttempt(
        currentFingerprint: String,
        completed: Bool
    ) -> String? {
        completed ? currentFingerprint : nil
    }

    /// Stable identity for the ordered tool declaration list. Object keys
    /// are sorted; array order and scalar types are preserved.
    nonisolated static func toolSchemaFingerprint(_ tools: [JSONValue]?) -> String {
        guard let tools, !tools.isEmpty else { return "none" }
        var canonical = ""
        for tool in tools {
            appendCanonicalToolValue(tool, into: &canonical)
        }
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func appendCanonicalToolValue(
        _ value: JSONValue,
        into sink: inout String
    ) {
        func appendField(_ tag: String, _ text: String, to sink: inout String) {
            sink.append(tag)
            sink.append(String(text.utf8.count))
            sink.append(":")
            sink.append(text)
        }
        switch value {
        case .string(let text):
            appendField("s", text, to: &sink)
        case .number(let number):
            appendField("n", String(describing: number), to: &sink)
        case .bool(let flag):
            sink.append(flag ? "b1" : "b0")
        case .null:
            sink.append("z")
        case .array(let values):
            sink.append("a")
            sink.append(String(values.count))
            sink.append("[")
            for item in values {
                appendCanonicalToolValue(item, into: &sink)
            }
            sink.append("]")
        case .object(let object):
            let keys = object.keys.sorted()
            sink.append("o")
            sink.append(String(keys.count))
            sink.append("{")
            for key in keys {
                appendField("k", key, to: &sink)
                if let item = object[key] {
                    appendCanonicalToolValue(item, into: &sink)
                }
            }
            sink.append("}")
        }
    }

    /// Content byte size. Since token count ≤ byte count, a byte budget check
    /// allows requests to pass without tokenization. Regular requests have zero
    /// tokenization cost; only giant payloads incur a single exact tokenization
    /// verification.
    private nonisolated static func contentByteDemand(
        messages: [JSONValue],
        tools: [JSONValue]?
    ) -> Int {
        var total = 0
        for value in messages {
            accumulateStringBytes(in: value, into: &total)
        }
        if let tools {
            for value in tools {
                accumulateStringBytes(in: value, into: &total)
            }
        }
        return total
    }

    private nonisolated static func accumulateStringBytes(
        in value: JSONValue,
        into total: inout Int
    ) {
        switch value {
        case .string(let string):
            total += string.utf8.count
        case .array(let items):
            for item in items {
                accumulateStringBytes(in: item, into: &total)
            }
        case .object(let object):
            for item in object.values {
                accumulateStringBytes(in: item, into: &total)
            }
        default:
            break
        }
    }

    /// Per-request prompt component measurement (bytes, no tokenization, pure
    /// telemetry, no behavior change). Because client agent prefix, tool schemas,
    /// and skills vary with client and config, prompt composition must be measured
    /// per request; no hardcoded assumption like 'total minus injected blocks =
    /// client overhead' is allowed (zcode/qoder/codex differ). `estTok` divides
    /// by the measured B/token ratio and prints that ratio beside it, so the
    /// reading says both what it guessed and what it guessed with.
    /// system=client prefix, tools=tool schemas,
    /// user/assistant/tool=conversation history (including IS injected blocks
    /// and the current query).
    private nonisolated static func tracePromptComposition(
        messages: [JSONValue], tools: [JSONValue]?, requestId: String
    ) {
        var byRole: [String: Int] = [:]
        for m in messages {
            var role = "?"
            if case .object(let obj) = m { role = obj["role"]?.string ?? "?" }
            var b = 0
            accumulateStringBytes(in: m, into: &b)
            byRole[role, default: 0] += b
        }
        var toolBytes = 0
        if let tools { for t in tools { accumulateStringBytes(in: t, into: &toolBytes) } }
        let total = byRole.values.reduce(0, +) + toolBytes
        RuntimeTraceLogger.shared.trace(
            "[PROMPT_COMPOSE] r=\(RuntimeTraceLogger.short(requestId)) msgs=\(messages.count)"
                + " systemB=\(byRole["system"] ?? 0) userB=\(byRole["user"] ?? 0)"
                + " assistantB=\(byRole["assistant"] ?? 0) toolB=\(byRole["tool"] ?? 0)"
                + " toolsB=\(toolBytes) totalB=\(total)"
                + " estTok=\(RuntimeTuning.TokenRatio.estimate(bytes: total))"
                + String(format: " bpt=%.2f", RuntimeTuning.TokenRatio.ratio))
    }

    private nonisolated static func collectStringLeaves(
        _ values: [JSONValue],
        into sink: inout [String]
    ) {
        for value in values {
            switch value {
            case .string(let string):
                sink.append(string)
            case .array(let items):
                collectStringLeaves(items, into: &sink)
            case .object(let object):
                // Key names (role/tool names, etc.) are template structure constants
                // and are not counted.
                collectStringLeaves(Array(object.values), into: &sink)
            default:
                break
            }
        }
    }

    // MARK: - Session Client Split

    /// In-memory session table key: Base64URL encode the full storageKey, then
    /// optionally append a system-prompt shard fingerprint. The encoded body does
    /// not contain '#', so no legitimate user branch name can cause a string alias
    /// with another branch's shard key. Checkpoint, prefix pool, fork lineage, and
    /// disk naming still use the original storageKey. When there is no system first
    /// message, the key is unchanged, ensuring full backward compatibility. The
    /// determination uses the first Chat.Message after flattening via
    /// makeChatMessages, which unifies both string and array forms of raw content.
    /// Encode the complete storage identity before appending a client shard.
    /// Base64URL has no '#', so a user-supplied branch containing the old
    /// '#sp-' marker cannot collide with a system-prompt shard belonging to a
    /// different logical branch.
    nonisolated static func baseSessionMapKey(storageKey: String) -> String {
        let encoded = Data(storageKey.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "vericarry-session-v2:" + encoded
    }

    nonisolated static func sessionMapKey(
        storageKey: String, firstMessage: (role: String, content: String)?
    ) -> String {
        let base = baseSessionMapKey(storageKey: storageKey)
        guard let firstMessage,
              firstMessage.role == "system",
              !firstMessage.content.isEmpty else {
            return base
        }
        return base + "#sp-" + ExecutionPolicy.fingerprint(firstMessage.content)
    }

    /// Key-external operations (save/load/fork) resolve the session table key:
    /// the encoded exact base key is tried first; on miss, only the shard prefix
    /// of that base key is scanned to find the most recently active shard.
    /// nonisolated because it is called from within a withExclusive @Sendable
    /// closure; the state lock itself is thread-safe.
    nonisolated func resolveSessionMapKey(for storageKey: String) -> String {
        state.withLock { state in
            let base = Self.baseSessionMapKey(storageKey: storageKey)
            guard state.sessions[base] == nil else { return base }
            let prefix = base + "#sp-"
            return state.sessions
                .filter { $0.key.hasPrefix(prefix) }
                .sorted { $0.value.lastActivity > $1.value.lastActivity }
                .first?.key ?? base
        }
    }

    // MARK: - Composite VLM checkpoint routing

    /// Compound VLM checkpoint determination (e.g., ukisai/Swift-1.5-4bit-MLX,
    /// mavis Gemma4-26B-MoE): The same model_type (qwen3_5 / gemma4) is
    /// registered in both text and VLM factories, but the text model cannot consume
    /// weight layouts with `language_model.*` / `visual.*` prefixes. The criterion
    /// uses **weight key layout**, not architectures, because some models (e.g.,
    /// mavis dense QAT Q5) share the architecture name but have unprefixed weights
    /// and must be routed through the text factory, not misrouted.
    nonisolated static func isCompositeVLMCheckpoint(path: String) -> Bool {
        let prefixes = [
            "language_model.", "visual.", "vision_tower.", "multi_modal_projector.",
        ]
        func hasCompositeKey(_ keys: some Sequence<String>) -> Bool {
            keys.contains { key in
                prefixes.contains { key.hasPrefix($0) }
            }
        }
        let fm = FileManager.default
        let indexURL = URL(fileURLWithPath: path + "/model.safetensors.index.json")
        if let data = fm.contents(atPath: indexURL.path),
           let index = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let weightMap = index["weight_map"] as? [String: Any]
        {
            return hasCompositeKey(weightMap.keys)
        }
        // Single-file layout: safetensors header = 8 bytes LE header length + JSON metadata.
        let singleURL = URL(fileURLWithPath: path + "/model.safetensors")
        guard
            let handle = try? FileHandle(forReadingFrom: singleURL),
            let lenData = try? handle.read(upToCount: 8),
            lenData.count == 8,
            let headerData = try? handle.read(
                upToCount: Int(lenData.withUnsafeBytes { $0.load(as: UInt64.self) })),
            let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any]
        else { return false }
        defer { try? handle.close() }
        return hasCompositeKey(header.keys.filter { $0 != "__metadata__" })
    }

    /// Unified model loading entry: text pipeline first, fallback to VLM factory for composite layouts.
    ///
    /// The text factory recognizes known model types (e.g., qwen3_5_moe, gemma4 dense) and
    /// always tries the text path first—this stack is validated. Only when loading fails and the
    /// checkpoint is a composite VLM layout (language/vision weights with prefixes the text stack
    /// cannot consume, such as expert keys of Gemma4-MoE, or purely VLM-only types) does
    /// it fall back to VLMModelFactory.
    nonisolated static func loadModelContainer(path: String) async throws -> ModelContainer {
        do {
            return try await LLMModelFactory.shared.loadContainer(
                from: URL(fileURLWithPath: path),
                using: #huggingFaceTokenizerLoader())
        } catch let textError {
            guard isCompositeVLMCheckpoint(path: path) else { throw textError }
            // Release transient weights from the text attempt before retrying, to avoid ~20 GB double memory pressure.
            Memory.clearCache()
            do {
                return try await VLMModelFactory.shared.loadContainer(
                    from: URL(fileURLWithPath: path),
                    using: #huggingFaceTokenizerLoader())
            } catch {
                // Log failure reasons from both paths to avoid losing half the clues in later diagnostics.
                throw RuntError.loadFailed(
                    "text path: \(textError.localizedDescription)"
                        + "; vlm fallback: \(error.localizedDescription)")
            }
        }
    }

    /// Protocol witness (Runtime). Defaults to the shared transport-policy
    /// decision with no caller-supplied LOCALB configuration.
    @MainActor
    public func start(_ info: ModelInfo, port: Int) async throws {
        try await startWithLOCALB(
            info, port: port,
            localbTransportIdentity: nil,
            localbRequestAuthorization: nil
        )
    }

    /// Start with an EXPLICIT caller-supplied LOCALB configuration
    /// (test/management-plane injection). Never a fallback and never a
    /// default open rule: when both arguments are nil this is exactly the
    /// default-resolution path, which opens the operational LOCALB host
    /// (transport identity + request authorization from one verified
    /// context) or stays transport-only fail-closed before activation.
    @MainActor
    public func startWithLOCALB(
        _ info: ModelInfo,
        port: Int,
        localbTransportIdentity: LOCALBTransportIdentityHandle?,
        localbRequestAuthorization: (coordinator: LOCALBPairingCoordinator,
                                     trustedCheckpoint: () throws -> LOCALBRegistryCheckpoint)?,
        localbHostDirectory: URL? = nil,
        keychainStore: LOCALBKeychainSignerStore = LOCALBKeychainSignerStore(),
        transportIdentityStore: LOCALBTransportIdentityStore =
            LOCALBTransportIdentityStore()
    ) async throws {
        try await lifecycleGate.withLock { [weak self] in
            guard let self else { throw RuntError.notLoaded }
            guard !self.state.withLock({ $0.isRunning }) else { return }

            logMemory("beforeLoad")
            self.state.withLock { $0.lifecycle = .loading }
            // Oversized models route to the segmented engine
            // (controller-driven segment residency + strict Execution State
            // sessions); every other model loads through the unchanged
            // container path below.
            var container: ModelContainer?
            if OversizedRuntime.supports(path: info.path) {
                let oversized = OversizedRuntime(info: info)
                try await oversized.startWithLOCALB(
                    info,
                    port: port,
                    localbTransportIdentity: localbTransportIdentity,
                    localbRequestAuthorization: localbRequestAuthorization,
                    localbHostDirectory: localbHostDirectory,
                    keychainStore: keychainStore,
                    transportIdentityStore: transportIdentityStore,
                    startsHTTPServer: false
                )
                self.state.withLock { $0.oversized = oversized }
            } else {
                container = try await Self.loadModelContainer(path: info.path)
                MLXCompileCache.captureCurrentThread()
                traceLogger.trace(
                    "[MLX] loadRoute text-first composite=\(Self.isCompositeVLMCheckpoint(path: info.path)) model=\(modelName(from: info.path))")
            }
            let modelId = modelName(from: info.path)
            let nodeConfiguration = await MainActor.run {
                let current = InferenceNodeConfiguration.shared.snapshot()
                if current.listenerPort != port {
                    let configuredPort = InferenceNodeDefaults.listenerPort(
                        forConfiguredPort: port)
                    InferenceNodeConfiguration.configure(
                        bindHost: current.bindHost,
                        advertisedHost: current.advertisedHost,
                        port: configuredPort,
                        bonjourEnabled: current.bonjourEnabled
                    )
                }
                return InferenceNodeConfiguration.shared.snapshot()
            }
            // Resolved once at load time (not per request): the IS producer
            // identity is a pure re-derivation from the snapshot on disk. One
            // resolution feeds both values, so they cannot describe different
            // files (see `ProducerIdentity.identities`).
            let informationSeeds = ProducerIdentity.identities(fromPath: info.path)
            // The semantic producer binding and both physical-KV paths share
            // this one load-time resolution. Re-hashing the same directory later
            // could make an already-loaded engine use a different namespace if
            // local weight files are replaced while it remains resident.
            budgetIdentityCache.set((
                path: info.path,
                model: informationSeeds.producer.model,
                tokenizer: informationSeeds.producer.tokenizer))
            let informationProducer = InformationTurnProducer(
                modelIdentity: informationSeeds.model,
                identity: informationSeeds.producer)

            // Digest-compaction default declared off the engine itself (owner
            // The loaded model's own KV cache factory is the
            // sole authority — no model-family hardcoding here. All layers
            // trimmable ⇒ trimmable engine ⇒ declare 0 (compaction would
            // shorten the reusable prefix, opposite of arm-A semantics); any
            // non-trimmable layer (GDN, maxTrimCount≡0) ⇒ sparse ⇒ declare 2.
            // No answer (factory failure, empty cache set) ⇒ nil ⇒ the renderer
            // keeps the historical 0 and records it. Boundary: a runtime draft
            // cache that is non-trimmable would make the live session untrimmable
            // while this main-layer probe says trimmable — that combination then
            // defaults OFF, which is the conservative side (compacting when the
            // engine could have reused is the riskier error).
            let engineCompactionDefaultKeep: Int?
            if let container {
                engineCompactionDefaultKeep = await container.perform { context in
                    guard let caches = try? context.model.newCache(parameters: nil),
                          !caches.isEmpty
                    else { return nil as Int? }
                    return caches.allSatisfy { $0.isTrimmable } ? 0 : 2
                }
            } else {
                engineCompactionDefaultKeep = nil
            }

            // Capture the independent, thread-safe registry rather than the
            // NativeMLX runtime in the server's long-lived callbacks.
            let cloudRoutes = cloudAPIRoutes
            let server = await MainActor.run {
                HTTPServer(
                    port: nodeConfiguration.listenerPort,
                    modelId: modelId,
                    bindHost: nodeConfiguration.bindHost,
                    bonjourEnabled: nodeConfiguration.bonjourEnabled,
                    digestCompactionDefaultKeep: engineCompactionDefaultKeep,
                    generateHandler: { [weak self] requestId, agentId, sessionId, branchId, messages, tools, config, onChunk, onToolCall, onReasoning in
                        // Routing criterion: is this name a cloud route? Not whether it matches the local weight name.
                        // There is only one local slot; what occupies it is determined by VeriCarry's choice (load on click).
                        // The client's hardcoded local name must never evict it.
                        if let requestedModelID = config.requestedModelID,
                           cloudRoutes.contains(modelID: requestedModelID) {
                            return try await cloudRoutes.generate(
                                requestId: requestId,
                                modelID: requestedModelID,
                                messages: messages,
                                tools: tools,
                                config: config,
                                onChunk: onChunk,
                                onToolCall: onToolCall,
                                onReasoning: onReasoning)
                        }
                        guard let self else { throw RuntError.notLoaded }
                        return try await self.generate(
                            requestId: requestId,
                            agentId: agentId,
                            sessionId: sessionId,
                            logicalBranchId: branchId,
                            messages: messages,
                            tools: tools,
                            config: config,
                            onChunk: onChunk,
                            onToolCall: onToolCall
                        )
                    },
                    forkBranchHandler: { [weak self] agentId, sessionId, sourceBranch, targetBranch in
                        guard let self else { throw RuntError.notLoaded }
                        return try await self.forkSessionBranch(
                            agentId: agentId,
                            sessionId: sessionId,
                            sourceBranch: sourceBranch,
                            targetBranch: targetBranch
                        )
                    },
                    deleteBranchHandler: { [weak self] agentId, sessionId, branchId, _ in
                        guard let self else {
                            throw BranchLifecycleError.branchUnknown(
                                sessionId: sessionId, branchId: branchId)
                        }
                        return try await self.deleteSessionBranch(
                            agentId: agentId,
                            sessionId: sessionId,
                            logicalBranchId: branchId
                        )
                    },
                    listBranchesHandler: { [weak self] agentId, sessionId in
                        guard let self else { return [] }
                        return self.listSessionBranches(
                            agentId: agentId,
                            sessionId: sessionId
                        )
                    },
                    checkHealthHandler: { [weak self] in
                        await self?.checkHealth() ?? false
                    },
                    additionalModelEntriesProvider: {
                        cloudRoutes.modelEntries
                    },
                    cancelGenerationHandler: { [weak self] requestId in
                        cloudRoutes.cancel(requestId: requestId)
                        self?.cancelGeneration(requestId: requestId)
                    },
                    capabilitiesProvider: { [weak self] in
                        self?.capabilityContract()
                    },
                    baseConfigProvider: { [weak self] in
                        self?.baseConfig ?? ModelConfig()
                    },
                    continuationAdmission: { [weak self] esStateID in
                        guard let self else { throw ContinuationAdmissionFailure.unavailable }
                        let modelPath = self.modelPath
                        // The admission's verified bindings are carried forward:
                        // the settlement gate binds THIS request's result against
                        // exactly what this admission verified.
                        let admitted = try await MainActor.run {
                            try ProducerIdentity.recoverForCont(
                                stateID: esStateID, modelPath: modelPath)
                        }
                        return ContinuationAdmissionOutcome(
                            esStateID: esStateID,
                            settlementID: admitted.settlementID,
                            recoveredValue: admitted.recoveredValue,
                            verifiedBindings: admitted.verifiedBindings,
                            producerBindings: admitted.producerBindings,
                            riskNotices: admitted.riskNotices)
                    },
                    continuationSettlement: makeMLXContSettleHandler(
                        modelPath: self.modelPath
                    ),
                    settlementConsumption: makeSettleConsumeHandler(),
                    managedContinuation: makeMLXManagedContHandler(
                        modelPath: self.modelPath,
                        generate: { [weak self] request, messages in
                            guard let self else { throw RuntError.notLoaded }
                            return try await self.generate(
                                requestId: request.requestId,
                                agentId: request.agentId,
                                sessionId: request.sessionId,
                                logicalBranchId: request.logicalBranchId,
                                messages: messages,
                                tools: request.tools,
                                config: request.config,
                                onChunk: { _ in },
                                onToolCall: { _ in }
                            )
                        }
                    ),
                    informationTurnProducer: { informationProducer },
                    requestBudget: { [weak self] requestId, agentId, sessionId,
                        branchId, messages, tools, config, budgetHeaderMs in
                        guard let self else {
                            return RequestBudgetVerdict.unavailable()
                        }
                        return await self.requestBudgetVerdict(
                            requestId: requestId,
                            agentId: agentId,
                            sessionId: sessionId,
                            logicalBranchId: branchId,
                            messages: messages,
                            tools: tools,
                            config: config,
                            budgetHeaderMs: budgetHeaderMs)
                    }
                )
            }

            // One shared transport-policy decision for every
            // listener site. Secure by default; LAN binds can never fall
            // back to plaintext; legacy plaintext only via explicit loopback
            // opt-in (VERICARRY_TRANSPORT=legacy-http). Fail-closed decisions
            // surface as typed start() errors.
            if servesHTTP, let localbTransportIdentity {
                // Explicit caller-supplied configuration (test/management-
                // plane injection): a fully verified transport identity
                // plus, optionally, the LOCALB request-authorization host.
                // Explicit configuration — never a fallback and never a
                // default open rule; the policy path stays the default.
                server.configureLOCALBTransport(
                    identity: localbTransportIdentity,
                    plaintextCompatibilityPort: nodeConfiguration.localCompatibilityPort
                )
                if let localbRequestAuthorization {
                    server.configureLOCALBRequestAuth(
                        coordinator: localbRequestAuthorization.coordinator,
                        trustedCheckpoint: localbRequestAuthorization
                            .trustedCheckpoint
                    )
                }
            } else if servesHTTP {
                // Default resolution: an activated LOCALB host supplies
                // BOTH the transport identity and request authorization
                // from one verified context; before activation this stays
                // transport-only and protected routes remain fail-closed.
                // Verification failures propagate as typed start() errors.
                try LOCALBHostRuntime.applyDefault(
                    to: server,
                    bindHost: nodeConfiguration.bindHost,
                    hostDirectory: localbHostDirectory,
                    keychainStore: keychainStore,
                    transportIdentityStore: transportIdentityStore,
                    plaintextCompatibilityPort: nodeConfiguration.localCompatibilityPort
                )
            }
            if servesHTTP {
                try await server.startAndWaitUntilReady()
            }

            self.state.withLock {
                $0.modelContainer = container
                $0.httpServer = server
                $0.isRunning = true
                $0.lifecycle = .running
                $0.lastActivity = Date()
                $0.sessions.removeAll()
                $0.postLoadWarmup.modelLoaded()
            }

            // B-6: Cross-session token prefix pool hook (base configuration namespace).
            NativeMLXPrefixPool.shared.installHook(
                modelID: modelName(from: info.path),
                kvFingerprint: baseConfig.kvCache.map { String(describing: $0) },
                thinkingDisabled: baseConfig.disableThinking,
                engineIdentity: informationSeeds.producer
            )

            self.traceLogger.trace("NativeMLX ready: model=\(modelId) port=\(nodeConfiguration.port)")
            logMemory("afterLoad")
            startIdleTicker()
        }
    }

    /// The engine owns the idle clock.
    ///
    /// The health watchdog was deleted on 12-04 and it was the only caller of
    /// `suspendIfIdle`, so from then on a loaded model stayed resident until the
    /// process quit: 20 GB of weights, yellow pressure, and no 30 s unload even
    /// under swap pressure. One tick every 10 s keeps that window observable
    /// without re-introducing the probe (which also restarted the listener).
    /// Suspended/resuming turns are skipped; the ticker lives and dies with the
    /// model, so a resume needs no re-arm.
    private func startIdleTicker() {
        idleTicker.value?.cancel()
        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled, let self else { return }
                let (running, lifecycle) = self.state.withLock {
                    ($0.isRunning, $0.lifecycle)
                }
                guard running, lifecycle == .running else { continue }
                _ = await self.suspendIfIdle()
            }
        }
        idleTicker.set(ticker)
    }

    @MainActor
    public func stop() async {
        idleTicker.value?.cancel()
        idleTicker.set(nil)
        await lifecycleGate.withLockVoid { [weak self] in
            guard let self else { return }
            logMemory("beforeUnload")

            // Close runtime admission first, but retain the model and session
            // table until all operations admitted through the shared gate drain.
            let (server, tasks, gate) = self.state.withLock { state in
                let server = state.httpServer
                let tasks = Array(state.activeRequestTasks.values)
                let gate = self.gateHolder.withLock { $0 }
                state.httpServer = nil
                state.isRunning = false
                state.lifecycle = .stopped
                return (server, tasks, gate)
            }

            // Close the shared operation gate before awaiting MainActor shutdown.
            // This prevents queued keyed/unkeyed work from entering during server teardown.
            await gate.beginShutdown()
            // Cloud routes are process-level and the gateway keeps serving them:
            // unloading this engine is not a reason to cancel a cloud stream.

            if let server {
                server.stop()
            }
            for task in tasks { task.cancel() }
            for task in tasks { _ = try? await task.value }
            await gate.awaitDrain()

            // No fork/load/save/generation/prompt-preparation operation can
            // publish or use a session after this point.
            let oversized = self.state.withLock { state -> OversizedRuntime? in
                let oversized = state.oversized
                state.oversized = nil
                state.sessions.removeAll()
                state.modelContainer = nil
                state.activeRequestTasks.removeAll()
                state.pendingRequestIds.removeAll()
                state.lifecycle = .stopped
                return oversized
            }

            _ = PrefixMemoryPool.shared.purge(reason: "shutdown")
            if let oversized {
                await oversized.stop()
            }

            let clearedCompileCaches = MLXCompileCache.clearAll()
            if clearedCompileCaches > 0 {
                traceLogger.trace(
                    "[LIFECYCLE] compile_cache_cleared threads=\(clearedCompileCaches)")
            }
            await settleReleasedMemory(phase: "settled")

            // Finalization scan: calls still pending here can no longer receive a
            // late client result, so record them as anomalies before teardown.
            toolGovernance.reportOrphans(requestId: "finalize")

            // The previous gate is terminal after beginShutdown(). A stopped
            // NativeMLX instance may be started again, so publish a fresh gate
            // only after every old operation and resource release has drained.
            self.gateHolder.withLock { $0 = SessionGenerationGate() }

            self.traceLogger.trace("NativeMLX stopped")
            self.traceLogger.flush()
        }
    }

    /// Return the pages freed with the weights to the OS.
    ///
    /// Both unload paths drop the model at once, but malloc keeps the freed
    /// pages until they are pressed out: footprint sits around 360 MB instead
    /// of the 93–149 MB `stop()` measures. Four unchanged 250 ms rounds mean it
    /// settled. `isDone` lets the idle path abandon the loop the moment a
    /// resume takes the lifecycle out of `.suspended`, so it never holds a
    /// request behind a measurement that no longer applies.
    nonisolated private func settleReleasedMemory(
        phase: String, isDone: @escaping @Sendable () -> Bool = { false }
    ) async {
        Memory.clearCache()
        malloc_zone_pressure_relief(nil, 0)
        let deadline = Date().addingTimeInterval(RuntimeTuning.memorySettleTimeoutSeconds)
        var lastFootprint = RuntimeTuning.footprintBytes()
        var stableRounds = 0
        while Date() < deadline, stableRounds < 4 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled || isDone() { return }
            let footprint = RuntimeTuning.footprintBytes()
            if footprint != lastFootprint {
                stableRounds = 0
                lastFootprint = footprint
            } else {
                stableRounds += 1
                malloc_zone_pressure_relief(nil, 0)
            }
        }
        logMemory(phase)
    }

    public func checkHealth() async -> Bool {
        state.withLock { $0.isRunning && $0.httpServer != nil }
    }

    private func ensureLoaded() async throws {
            if state.withLock({ $0.oversized }) != nil { return }

        let needsResume = state.withLock { $0.isRunning && $0.modelContainer == nil }
        guard needsResume else { return }

        try await lifecycleGate.withLock { [weak self] in
            guard let self else { throw RuntError.notLoaded }
            guard self.state.withLock({ $0.isRunning && $0.modelContainer == nil }) else { return }

            self.state.withLock { $0.lifecycle = .resuming }
            traceLogger.trace("[LIFECYCLE] resume_started")
            let resumeBegan = Date()
            do {
                let container = try await Self.loadModelContainer(path: self.modelPath)
                self.state.withLock {
                    $0.modelContainer = container
                    $0.lifecycle = .running
                    $0.lastActivity = Date()
                    $0.postLoadWarmup.modelLoaded()
                }
                let elapsedMs = Int(Date().timeIntervalSince(resumeBegan) * 1000)
                traceLogger.trace("[LIFECYCLE] resume_done ms=\(elapsedMs)")
                observation.noteResume()
            } catch {
                self.state.withLock {
                    $0.lifecycle = .suspended
                    $0.modelContainer = nil
                }
                traceLogger.trace("[LIFECYCLE] resume_failed err=\(error.localizedDescription)")
                throw RuntError.loadFailed(error.localizedDescription)
            }
        }
    }

    /// The idle window that applies right now: one number for every state.
    ///
    /// It is read twice per suspend — before closing admission and again after
    /// the operation gate drained — so both reads must return the same value or
    /// the barrier would be opened for a shorter window and reverted moments
    /// later, rejecting whatever request landed in between as "not loaded".
    nonisolated private static var idleUnloadSeconds: TimeInterval {
        #if DEBUG
        if let override = RuntimeTuning.suspendIdleTimeoutOverrideSeconds {
            return override
        }
        #endif
        return RuntimeTuning.idleUnloadSeconds
    }

    @MainActor
    public func suspendIfIdle() async -> Bool {
        do {
            return try await lifecycleGate.withLock { [weak self] in
                guard let self else { return false }
                // First reject new generation admission without reading any
                // ChatSession state. Save/Fork/Load/Delete are not reflected in
                // activeRequestTasks, so their gate activity must drain before
                // the idle window is re-checked against the session table.
                let idleSeconds = Self.idleUnloadSeconds
                let shouldSuspend = self.state.withLock { state -> Bool in
                    guard state.isRunning,
                          state.lifecycle == .running,
                          state.modelContainer != nil,
                          state.activeRequestTasks.isEmpty,
                          state.pendingRequestIds.isEmpty,
                          Date().timeIntervalSince(state.lastActivity)
                            >= idleSeconds else {
                        return false
                    }
                    state.lifecycle = .suspending
                    return true
                }
                guard shouldSuspend else { return false }

                let gate = self.gateHolder.withLock { $0 }
                do {
                    return try await gate.withQuiescence { [weak self] in
                        guard let self else { return false }
                        // The operation gate is now closed and drained. Only now
                        // re-check the window against a stable session snapshot.
                        let stillEligible = self.state.withLock { state in
                            state.isRunning &&
                            state.lifecycle == .suspending &&
                            state.modelContainer != nil &&
                            state.activeRequestTasks.isEmpty &&
                            state.pendingRequestIds.isEmpty &&
                            Date().timeIntervalSince(state.lastActivity) >= Self.idleUnloadSeconds
                        }
                        guard stillEligible else {
                            self.state.withLock {
                                if $0.lifecycle == .suspending { $0.lifecycle = .running }
                            }
                            return false
                        }

                        // Admission remains closed while old model/session
                        // references are removed, preventing concurrent republish.
                        var sessionsBefore = 0
                        var containerPresentBefore = false
                        var sessionsAfter = -1
                        var containerAbsentAfter = false
                        let releasedCount = self.state.withLock { state -> Int in
                            sessionsBefore = state.sessions.count
                            containerPresentBefore = state.modelContainer != nil
                            state.lifecycle = .suspended
                            state.modelContainer = nil
                            state.sessions.removeAll()
                            state.lastActivity = Date()
                            sessionsAfter = state.sessions.count
                            containerAbsentAfter = state.modelContainer == nil
                            return sessionsBefore
                        }
                        self.observation.noteReferenceRelease(
                            sessionsReleased: releasedCount,
                            sessionsAfter: sessionsAfter,
                            containerPresentBefore: containerPresentBefore,
                            containerAbsentAfter: containerAbsentAfter)
                        _ = PrefixMemoryPool.shared.purge(reason: "suspend")
                        // Traced graphs live in per-thread MLX compile caches,
                        // not in the Metal buffer cache Memory.clearCache()
                        // drains. The gate is drained here, so no compile is
                        // in flight; press them out with the model weights.
                        let clearedCompileCaches = MLXCompileCache.clearAll()
                        if clearedCompileCaches > 0 {
                            self.traceLogger.trace(
                                "[LIFECYCLE] compile_cache_cleared"
                                    + " threads=\(clearedCompileCaches)")
                        }
                        Memory.clearCache()
                        self.observation.noteResourceReclaim()
                        malloc_zone_pressure_relief(nil, 0)
                        self.traceLogger.trace(
                            "[LIFECYCLE] suspend_done released_sessions=\(releasedCount)"
                                + " idle=\(Int(Self.idleUnloadSeconds))s")
                        self.observation.noteSuspend()
                        // The allocator still holds the pages the weights were
                        // using. Press them out beside the lifecycle lock, and
                        // stop as soon as a resume leaves `.suspended`, so the
                        // finish never delays the next request.
                        Task.detached(priority: .utility) { [weak self] in
                            guard let self else { return }
                            await self.settleReleasedMemory(phase: "settled_idle") {
                                self.state.withLock { $0.lifecycle != .suspended }
                            }
                        }
                        return true
                    }
                } catch {
                    self.state.withLock {
                        if $0.lifecycle == .suspending { $0.lifecycle = .running }
                    }
                    throw error
                }
            }
        } catch {
            traceLogger.trace(
                "[LIFECYCLE] suspend_failed err=\(error.localizedDescription)")
            return false
        }
    }

    nonisolated func generationGateKey(
        for executionKey: AgentExecutionKey
    ) throws -> AgentExecutionKey {
        guard RuntimeTuning.serializeGeneration else { return executionKey }
        // One key for every agent and every branch, not just every session.
        // MLX holds a single eval path: a second generation that enters
        // first-compilation beside a running one blocks on mlx-swift's
        // evalLock/CompiledFunction lock and both sit at zero output (the
        // 1/2/4/8 request probe behind RuntimeTuning.serializeGeneration).
        // `agent/__global_generation__/branch` left two clients on two agents,
        // or one client on two branches, free to enter together; only main-actor
        // isolation used to hide that. The leading underscores also sort this
        // key before any session key, so fork's ordered acquisition takes it
        // first and cannot hold a session while waiting for this.
        return try AgentExecutionKey(
            agentId: "__global__",
            sessionId: "__global_generation__",
            logicalBranchId: "main"
        )
    }

    /// Claim a session-table object for a lifecycle operation that may suspend.
    /// Identity and lease ownership are checked under the same state lock used by LRU.
    func claimSessionOperation(
        _ managed: ManagedSession,
        mapKey: String,
        operationID: String
    ) throws {
        try state.withLock { state in
            guard let live = state.sessions[mapKey], live === managed else {
                throw RuntError.generationFailed(
                    "session changed before lifecycle operation claim")
            }
            guard SessionOperationLease.canAcquire(currentOwner: live.inFlightRequestId) else {
                throw RuntError.generationFailed(
                    "session is already in use by another operation")
            }
            live.inFlightRequestId = operationID
        }
    }

    /// Release only this operation's marker and only while the same object is live.
    func releaseSessionOperation(
        _ managed: ManagedSession,
        mapKey: String,
        operationID: String
    ) {
        state.withLock { state in
            guard let live = state.sessions[mapKey], live === managed else { return }
            live.inFlightRequestId = SessionOperationLease.releasing(
                currentOwner: live.inFlightRequestId,
                operationID: operationID)
        }
    }

    // MARK: - Request budget

    /// Post-render token count: using the same `processor.prepare` and same `tools/additionalContext`
    /// as the engine's `ChatSession`, the resulting token sequence is what will be pre-filled this turn.
    private static func budgetRenderedTokens(
        chat: [Chat.Message],
        tools: [ToolSpec]?,
        additionalContext: [String: any Sendable]?,
        container: ModelContainer
    ) async -> [Int]? {
        do {
            let input = try await container.prepare(
                input: UserInput(
                    chat: chat,
                    tools: tools,
                    additionalContext: additionalContext))
            return input.text.tokens.asArray(Int.self)
        } catch {
            return nil
        }
    }

    /// Identity of the model actually resident in this NativeMLX instance.
    /// The cache is seeded from the load-time resolution and is deliberately not
    /// re-derived per request: changing files under the same path does not change
    /// the weights already loaded into the engine.
    private func currentEngineIdentity() -> SettlementIdentityBinding.Identity {
        let path = modelPath
        var cached = budgetIdentityCache.value
        if cached?.path != path {
            let identity = ProducerIdentity.identity(fromPath: path)
            let entry = (
                path: path,
                model: identity.model,
                tokenizer: identity.tokenizer
            )
            budgetIdentityCache.set(entry)
            cached = entry
        }
        guard let cached, !cached.model.isEmpty, !cached.tokenizer.isEmpty else {
            return .absent
        }
        return SettlementIdentityBinding.Identity(
            model: cached.model, tokenizer: cached.tokenizer)
    }

    private func budgetIdentity(thinkingDisabled: Bool) -> RequestBudgetIdentity? {
        let identity = currentEngineIdentity()
        // Template identity: tokenizer fingerprint covers tokenizer_config.json (including raw chat_template)
        // and vocab files. The only per-request switch that alters template behavior is thinking, which
        // is part of the identity—samples with thinking disabled must not be fed to requests with thinking enabled.
        return RequestBudgetIdentity(
            model: identity.model,
            tokenizer: identity.tokenizer,
            template: "thinking=\(thinkingDisabled ? "disabled" : "enabled")")
    }

    nonisolated private static func budgetInactiveVerdict(
        _ kind: RequestBudgetVerdictKind,
        bucket: String,
        budgetMs: Int,
        maxTokens: Int,
        tokens: Int = 0,
        digest: String = ""
    ) -> RequestBudgetVerdict {
        RequestBudgetVerdict(
            kind: kind,
            promptTokens: tokens,
            estimatedPrefillMs: 0,
            budgetMs: budgetMs,
            prefillBudgetMs: RequestBudgetController.prefillBudgetMs(
                budgetMs: budgetMs, maxTokens: maxTokens),
            samples: 0,
            bucket: bucket,
            promptDigest: digest,
            rateTokPerSecond: nil,
            priorProcessed: nil,
            priorTotal: nil,
            priorElapsedMs: nil,
            priorRequestID: nil,
            cached: false,
            memoryMatchedTokens: 0)
    }

    /// Called after IS injection preparation completes, before any SSE header and generation start.
    ///
    /// The decision input must be the rendered prompt tokens (template + tools + thinking context fully applied),
    /// not byte estimates or lower bounds. Cold turns count the full render; hot turns with same-key session
    /// and prefix match only count delta (hot bucket). The gate does not participate in KV reuse decisions;
    /// it only rejects when estimates/observations indicate the budget would be exceeded, preventing repeated pre-fill of the same input.
    public func requestBudgetVerdict(
        requestId: String,
        agentId: String?,
        sessionId: String,
        logicalBranchId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        budgetHeaderMs: Int? = nil
    ) async -> RequestBudgetVerdict {
        let budgetMs = budgetHeaderMs.flatMap { $0 > 0 ? $0 : nil }
            ?? RuntimeTuning.requestBudgetMs
        let maxTokens = config.maxTokens > 0 ? config.maxTokens : baseConfig.maxTokens
        let gate = gateHolder.withLock { $0 }
        do {
            return try await gate.withUnkeyedOperation { [weak self] in
                guard let self else {
                    return Self.budgetInactiveVerdict(
                        .estimateUnavailable, bucket: "unknown",
                        budgetMs: budgetMs, maxTokens: maxTokens)
                }
                return await self.requestBudgetVerdictAdmitted(
                    requestId: requestId,
                    agentId: agentId,
                    sessionId: sessionId,
                    logicalBranchId: logicalBranchId,
                    messages: messages,
                    tools: tools,
                    config: config,
                    budgetHeaderMs: budgetHeaderMs)
            }
        } catch {
            return Self.budgetInactiveVerdict(
                .estimateUnavailable, bucket: "unknown",
                budgetMs: budgetMs, maxTokens: maxTokens)
        }
    }

    /// Prompt preparation runs under a drainable unkeyed permit. Read-only
    /// preparation remains concurrent with other requests.
    private func requestBudgetVerdictAdmitted(
        requestId: String,
        agentId: String?,
        sessionId: String,
        logicalBranchId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        budgetHeaderMs: Int? = nil
    ) async -> RequestBudgetVerdict {
        let budgetMs =
            budgetHeaderMs.flatMap { $0 > 0 ? $0 : nil } ?? RuntimeTuning.requestBudgetMs
        let maxTokens = config.maxTokens > 0 ? config.maxTokens : baseConfig.maxTokens
        RequestBudgetController.shared.prepare()

        guard budgetMs > 0 else {
            let verdict = Self.budgetInactiveVerdict(
                .disabled, bucket: "unknown", budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace("[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=disabled gate=inactive")
            return verdict
        }
        guard let container = state.withLock({ $0.modelContainer }) else {
            let verdict = Self.budgetInactiveVerdict(
                .estimateUnavailable, bucket: "unknown",
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=estimate_unavailable gate=inactive reason=model_not_loaded")
            return verdict
        }
        guard
            let executionKey = try? AgentExecutionKey.resolve(
                agentId: agentId,
                sessionId: sessionId,
                logicalBranchId: logicalBranchId)
        else {
            let verdict = Self.budgetInactiveVerdict(
                .estimateUnavailable, bucket: "unknown",
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=estimate_unavailable gate=inactive reason=identity_unresolved")
            return verdict
        }

        let thinkingDisabled = config.disableThinking
        let toolChoice = config.toolChoice ?? ToolChoiceSelection(mode: .auto)
        let effectiveTools = Self.toolsForChoice(tools, selection: toolChoice)
        let kvSettings = config.kvCache ?? baseConfig.kvCache
        let kvFingerprint = kvSettings.map { String(describing: $0) }
        let toolSpecs = Self.makeToolSpecs(effectiveTools)
        let additionalContext: [String: any Sendable]? =
            thinkingDisabled ? ["enable_thinking": false] : nil

        var incoming = Self.makeChatMessages(messages)
        if incoming.isEmpty {
            let verdict = Self.budgetInactiveVerdict(
                .emptyTranscript, bucket: "unknown",
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=empty_transcript gate=inactive")
            return verdict
        }

        guard let identity = budgetIdentity(thinkingDisabled: thinkingDisabled)
        else {
            let verdict = Self.budgetInactiveVerdict(
                .estimateUnavailable, bucket: "unknown",
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=estimate_unavailable gate=inactive reason=identity_unavailable")
            return verdict
        }

        // Hot/cold determination uses the same criteria as the generation path (mapKey + KV fingerprint + message prefix);
        // the only difference is purpose: here, no session migration occurs, only counting strategy is chosen.
        let mapKey = Self.sessionMapKey(
            storageKey: executionKey.storageKey,
            firstMessage: incoming.first.map { (role: $0.role.rawValue, content: $0.content) }
        )
        let existing = state.withLock { state -> (
            history: [Chat.Message],
            historyJSON: [JSONValue],
            kvFingerprint: String?
        )? in
            guard let managed = state.sessions[mapKey] else { return nil }
            return (
                history: managed.history,
                historyJSON: managed.historyJSON,
                kvFingerprint: managed.kvFingerprint
            )
        }
        var bucket = "cold"
        var cachedPrefixTokens = 0
        if let existing,
            incoming.count > existing.history.count,
            existing.kvFingerprint == kvFingerprint {
            let echoNormalization = Self.normalizeToolEcho(
                messages, against: existing.historyJSON)
            let candidate = echoNormalization.changed
                ? Self.makeChatMessages(echoNormalization.messages) : incoming
            if Self.isPrefix(existing.history, of: candidate) {
                bucket = "hot"
                incoming = candidate
                if let historyTokens = await Self.budgetRenderedTokens(
                    chat: existing.history,
                    tools: toolSpecs,
                    additionalContext: additionalContext,
                    container: container
                ) {
                    cachedPrefixTokens = historyTokens.count
                }
            }
        }

        guard
            let fullTokens = await Self.budgetRenderedTokens(
                chat: incoming,
                tools: toolSpecs,
                additionalContext: additionalContext,
                container: container)
        else {
            let verdict = Self.budgetInactiveVerdict(
                .estimateUnavailable, bucket: bucket,
                budgetMs: budgetMs, maxTokens: maxTokens)
            traceLogger.trace(
                "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=estimate_unavailable gate=inactive reason=render_failed bucket=\(bucket)")
            return verdict
        }

        // Cold reconstruction turns consult the memory pool first; only boundaries that pass the adoption
        // gate (same namespace, ES identity word-for-word equality, chain hash reconciliation, bind authority)
        // count. Matched tokens reduce prefill proportionally; none found means 0, estimating full cold prefill.
        // Hot bucket does not stack: that prefix was already paid for by the live session; subtracting again
        // would double-deduct.
        let memoryMatched = bucket == "hot" ? 0 : memoryPoolCreditTokens(
            promptTokens: fullTokens,
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            executionIdentity: executionKey.storageKey)
        // Counting: cold = full rendered tokens, hot = delta not covered by live session. Memory pool deduction
        // is performed by the decision itself (the only subtraction in `decide`); here only the base is reported,
        // preventing mismatches where one estimate uses post-deduction and another pre-deduction.
        let tokens = bucket == "hot"
            ? max(1, fullTokens.count - cachedPrefixTokens)
            : fullTokens.count
        let digest = RequestBudgetDigest.of(
            tokens: fullTokens.map { Int32(truncatingIfNeeded: $0) },
            model: identity.model)
        let controller = RequestBudgetController.shared
        controller.rememberPromptDigest(requestID: requestId, digest: digest)
        let verdict = controller.decide(
            identity: identity,
            bucket: bucket,
            promptDigest: digest,
            tokens: tokens,
            budgetMs: budgetMs,
            maxTokens: maxTokens,
            memoryMatchedTokens: memoryMatched)
        // Structured record: the log line is for humans; the decision is for in-process consumers (acceptance/calibration).
        controller.recordVerdict(
            requestID: requestId, verdict: verdict,
            fullTokens: fullTokens.count, deltaTokens: tokens)
        // Routine admits are one line per request forever; anything else keeps the
        // default level. Verbose still restores every admit line verbatim.
        let budgetLine = budgetLogLine(
            requestId: requestId, verdict: verdict, fullTokens: fullTokens.count,
            deltaTokens: tokens)
        if verdict.kind == .admitWithinBudget {
            traceLogger.traceVerbose(budgetLine)
        } else {
            traceLogger.trace(budgetLine)
        }
        return verdict
    }

    /// Read-only pre-probe of the memory prefix pool: namespace, ES identity
    /// word-for-word equality and chain-hash reconciliation must all pass. It does
    /// not clone or refresh `lastUsedAt`. Returns 0 if nothing found.
    private func memoryPoolCreditTokens(
        promptTokens: [Int],
        kvFingerprint: String?,
        thinkingDisabled: Bool,
        executionIdentity: String
    ) -> Int {
        guard RuntimeTuning.prefixMemoryPoolEnabled, promptTokens.count > 1 else { return 0 }
        guard let namespace = NativeMLXPrefixPool.namespace(
            modelID: modelName(from: modelPath),
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            engineIdentity: currentEngineIdentity())
        else { return 0 }
        return PrefixMemoryPool.shared.provenMatchTokenCount(
            promptTokenIds: promptTokens,
            namespace: namespace,
            esStateID: executionIdentity
        ) ?? 0
    }

    private func budgetLogLine(
        requestId: String,
        verdict: RequestBudgetVerdict,
        fullTokens: Int,
        deltaTokens: Int
    ) -> String {
        var line =
            "[BUDGET] r=\(RuntimeTraceLogger.short(requestId)) verdict=\(verdict.kind.wireName)" +
            " gate=\(verdict.gateWasActive ? "active" : "inactive")" +
            " bucket=\(verdict.bucket)" +
            " promptTokens=\(verdict.promptTokens)" +
            " renderedTokens=\(fullTokens) deltaTokens=\(deltaTokens)" +
            " budget=\(verdict.budgetMs)" +
            " prefillBudget=\(verdict.prefillBudgetMs)" +
            " estMs=\(verdict.estimatedPrefillMs)" +
            " samples=\(verdict.samples)"
        if let rate = verdict.rateTokPerSecond {
            line += String(format: " rate=%.1f", rate)
        }
        if !verdict.promptDigest.isEmpty {
            line += " digest=\(verdict.promptDigest.prefix(6))"
        }
        if verdict.cached {
            line += " cached=1"
        }
        if verdict.memoryMatchedTokens > 0 {
            line += " memMatched=\(verdict.memoryMatchedTokens)"
        }
        if let processed = verdict.priorProcessed, let total = verdict.priorTotal,
            let elapsed = verdict.priorElapsedMs {
            line += " priorAttempt=\(processed)/\(total)@\(elapsed)ms"
        }
        return line
    }

    public func generate(
        requestId: String = "internal-\(UUID().uuidString.prefix(8).lowercased())",
        agentId: String? = nil,
        sessionId: String = "default",
        logicalBranchId: String = "main",
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void = { _ in }
    ) async throws -> GenerationResult {
        state.withLock { $0.lastActivity = Date() }
        // Prefill runs compiled model functions before the token stream yields
        // its first event; capture this thread's MLX compile cache here too.
        MLXCompileCache.captureCurrentThread()
        // Tool-call echoes may arrive in later turns. Expire stale governance
        // observations before starting another generation, without clearing
        // still-live calls that are awaiting their external result.
        toolGovernance.pruneExpired()
        let toolChoice = config.toolChoice ?? ToolChoiceSelection(mode: .auto)
        let generationTools = Self.toolsForChoice(tools, selection: toolChoice)
        guard !toolChoice.requiresToolCall || !(generationTools?.isEmpty ?? true) else {
            throw RuntError.toolChoiceNotSatisfied(
                "\(toolChoice.wireName) requires a declared function tool")
        }
        // A request that lands inside the idle-suspend quiescence window
        // (.suspending) would be rejected as "not loaded" even though the
        // runtime resumes automatically a moment later. Wait out that short
        // window instead of failing the caller; a stopped runtime still fails
        // fast because its lifecycle never passes through .suspending.
        let suspendWaitDeadline = Date().addingTimeInterval(3)
        while state.withLock({ $0.lifecycle == .suspending }),
              Date() < suspendWaitDeadline {
            if Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        var reservationError: RuntError?
        state.withLock { state in
            guard SessionGenerationAdmission.allows(
                isRunning: state.isRunning,
                isSuspending: state.lifecycle == .suspending
            ) else {
                reservationError = .notLoaded
                return
            }
            guard state.activeRequestTasks[requestId] == nil,
                  !state.pendingRequestIds.contains(requestId) else {
                reservationError = .generationFailed("Duplicate request ID: \(requestId)")
                return
            }
            state.pendingRequestIds.insert(requestId)
        }
        if let reservationError {
            // Preserve the existing lineage contract: admission-time
            // notLoaded/duplicate failures are still failed executions.
            _ = try AgentExecutionKey.resolve(
                agentId: agentId,
                sessionId: sessionId,
                logicalBranchId: logicalBranchId
            )
            let executionId = UUID().uuidString.lowercased()
            lineage.begin(ExecutionRecord(
                executionId: String(executionId), requestId: requestId,
                agentId: agentId, sessionId: sessionId,
                logicalBranchId: logicalBranchId, status: .running,
                startedAt: Date()))
            lineage.end(executionId: String(executionId), status: .failed)
            throw reservationError
        }
        RuntimeStateReporter.shared.beginLocalInference(requestId)
        defer {
            RuntimeStateReporter.shared.endLocalInference(requestId)
            state.withLock {
                $0.pendingRequestIds.remove(requestId)
                $0.activeRequestTasks.removeValue(forKey: requestId)
                $0.lastActivity = Date()
            }
        }

        if let oversized = state.withLock({ $0.oversized }) {
            try OversizedRuntime.validateToolChoiceSupport(toolChoice, tools: generationTools)
            return try await oversized.handleGenerate(
                messages: messages, maxTokens: config.maxTokens, onChunk: onChunk
            )
        }
        // Loading weights and building kernels evaluates MLX work too: a device
        // or Metal failure here is the same class of fault as one during
        // generation.
        try await MLXErrorBoundary.run { try await ensureLoaded() }

        let executionKey = try AgentExecutionKey.resolve(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId
        )
        // executionId keys Lineage and lifecycle terminal state; it emits no
        // [EXEC] begin tracepoint.
        let executionId = UUID().uuidString.lowercased()
        lineage.begin(ExecutionRecord(
            executionId: String(executionId), requestId: requestId,
            agentId: agentId, sessionId: sessionId,
            logicalBranchId: logicalBranchId, status: .running,
            startedAt: Date()))

        var taskRegistered = false
        do {
        // Global generation serialization: constant gate key makes all generations across sessions single-threaded,
        // avoiding mlx lock contention during concurrent first compilation of qwen3_5_moe's dynamic compilation
        // architecture (sessions storage still uses real executionKey, only the mutex token is constant).
        let gateExecutionKey = try self.generationGateKey(for: executionKey)

        let gate = gateHolder.withLock { $0 }
        let task = Task<GenerationResult, Error> { [weak self] in
            guard let self else { throw RuntError.notLoaded }
            return try await gate.withExclusive(gateExecutionKey) {
                // QUEUED→RUNNING is set by the inference layer only after acquiring the generation gate,
                // keeping lifecycle status consistent with actual execution—requests in queue remain QUEUED.
                do {
                    try await RuntimeLifecycleCoordinator.shared.transition(
                        requestID: requestId,
                        to: .running
                    )
                } catch {
                    // If cancelled during queuing, conversion is invalid; treat as cancellation.
                    throw CancellationError()
                }
                return try await MLXErrorBoundary.run {
                    try await self.generateUsingChatSession(
                        requestId: requestId,
                        executionKey: executionKey,
                        executionId: executionId,
                        messages: messages,
                        tools: generationTools,
                        config: config,
                        onChunk: onChunk,
                        onToolCall: onToolCall
                    )
                }
            }
        }

        var registrationError: RuntError?
        state.withLock { state in
            guard state.isRunning else {
                registrationError = .notLoaded
                return
            }
            guard state.activeRequestTasks[requestId] == nil,
                  state.pendingRequestIds.contains(requestId) else {
                registrationError = .generationFailed("Duplicate request ID: \(requestId)")
                return
            }
            state.activeRequestTasks[requestId] = task
            state.pendingRequestIds.remove(requestId)
        }

        if let registrationError {
            task.cancel()
            throw registrationError
        }
        taskRegistered = true

        let result = try await withTaskCancellationHandler(
            operation: { try await task.value },
            onCancel: { task.cancel() }
        )
        lineage.end(executionId: String(executionId), status: .completed)
        // The task is registered, so every exit from here is its teardown: note the
        // end before returning, after RELEASED on a cancel (traced as an invariant).
        await RuntimeLifecycleCoordinator.shared.noteRequestTaskEnded(requestID: requestId)
        return result
        } catch {
            let status: ExecutionStatus = error is CancellationError
                ? .cancelled : .failed
            lineage.end(executionId: String(executionId), status: status)
            if taskRegistered {
                await RuntimeLifecycleCoordinator.shared.noteRequestTaskEnded(requestID: requestId)
            }
            throw error
        }
    }

    private func generateUsingChatSession(
        requestId: String,
        executionKey: AgentExecutionKey,
        executionId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void
    ) async throws -> GenerationResult {
        let diagnosticSourceMessages =
            MessageSignatureDiagnostics.enabled
            && MessageSignatureDiagnostics.isCurrentChatRequest(requestId)
            ? messages : nil
        var diagnosticReachedB5 = false
        var diagnosticRecordedB6 = false
        defer {
            if MessageSignatureDiagnostics.enabled,
               MessageSignatureDiagnostics.isCurrentChatRequest(requestId) {
                if !diagnosticReachedB5 {
                    MessageSignatureDiagnostics.recordMissing(
                        stage: "B5", requestID: requestId,
                        sessionID: MessageSignatureDiagnostics.diagnosticSessionID(executionKey.sessionId),
                        reason: "generation_exited_before_incoming", previousStage: "B4")
                }
                if !diagnosticRecordedB6 {
                    MessageSignatureDiagnostics.recordMissing(
                        stage: "B6", requestID: requestId,
                        sessionID: MessageSignatureDiagnostics.diagnosticSessionID(executionKey.sessionId),
                        reason: "generation_exited_before_metrics",
                        previousStage: diagnosticReachedB5 ? "B5" : "B4")
                }
            }
        }
        guard let container = state.withLock({ $0.modelContainer }) else {
            throw RuntError.notLoaded
        }
        let toolChoice = config.toolChoice ?? ToolChoiceSelection(mode: .auto)

        // Inbound transcript normalization may rewrite the return shape; after that, it flows as var.
        var messages = messages
        var incoming = Self.makeChatMessages(messages)
        guard !incoming.isEmpty else {
            // Nothing was generated, so nothing can be attested as finished.
            return GenerationResult(text: "", usage: nil, completion: .unconfirmed)
        }

        let admitted = try await admitGenerationRequest(
            container: container, executionKey: executionKey, requestId: requestId,
            messages: messages, tools: tools, config: config)
        let thinkingDisabled = admitted.thinkingDisabled
        let kvSettings = admitted.kvSettings
        var params = admitted.params
        let prefillProgress = admitted.prefillProgress
        let toolSpecs = admitted.toolSpecs
        let currentToolSchemaFingerprint = admitted.currentToolSchemaFingerprint
        let additionalContext = admitted.additionalContext

        // Stage: Session Acquisition. Looks up the stored session, normalises a
        // tool-echo continuation before the continuity gate, then extends,
        // adopts, or cold-builds the session and returns it with the pre-gate
        // snapshot that later diagnostics report against.
        let acquired = acquireGenerationSession(
            container: container, messages: messages, incoming: incoming,
            executionKey: executionKey, requestId: requestId,
            kvSettings: kvSettings, thinkingDisabled: thinkingDisabled,
            params: params, additionalContext: additionalContext,
            toolSpecs: toolSpecs)
        let mapKey = acquired.mapKey
        let managed = acquired.managed
        let reusedSession = acquired.reusedSession
        let adoptedForeignShard = acquired.adoptedForeignShard
        messages = acquired.messages
        incoming = acquired.incoming
        let kvFingerprint = acquired.kvFingerprint
        let existing = acquired.existing

        // Claim the selected live session BEFORE Phase B, LRU/admission work, and
        // any generation-side cache access. New and pool-restored sessions are marked
        // before insertion; adopted sessions are marked during their atomic transfer.
        // Existing sessions are claimed under the same lock used by final eviction.
        // If this request lost the race and the map no longer points to this object,
        // fail closed instead of continuing on a detached ChatSession.
        let sessionClaimed = state.withLock { state -> Bool in
            guard let live = state.sessions[mapKey], live === managed else { return false }
            guard live.inFlightRequestId == nil || live.inFlightRequestId == requestId else {
                return false
            }
            live.inFlightRequestId = requestId
            return true
        }
        guard sessionClaimed else {
            throw RuntError.generationFailed(
                "session changed or is already in flight before generation claim")
        }
        defer {
            state.withLock { state in
                if let current = state.sessions[mapKey],
                   current.inFlightRequestId == requestId {
                    current.inFlightRequestId = nil
                }
            }
        }

        // Session LRU eviction on count and memory dimensions, followed by
        // warm‑session snapshot recording (calibration observation for
        // warmTokenBudget). Production noise reduction: admission rows are
        // emitted only on eviction turns.
        let admission = await evictSessionsIfNeeded(keeping: mapKey)
        if admission.evicted > 0 {
            traceLogger.trace(
                "[MLX] admission warmSessions=\(admission.warmSessions)" +
                " warmTokens=\(admission.warmTokens)" +
                " swap=" + (RuntimeTuning.swapUsedBytes()
                    .map { String(format: "%.1fGB", Double($0) / Double(RuntimeTuning.gibibyte)) } ?? "n/a") +
                " evicted=\(admission.evicted) freedTokens=\(admission.evictedTokens)"
            )
        }

        let delta: [Chat.Message]
        if reusedSession {
            delta = Array(incoming.dropFirst(managed.history.count))
        } else {
            delta = incoming.last.map { [$0] } ?? []
        }

        guard !delta.isEmpty else {
            return GenerationResult(text: "", usage: nil, completion: .unconfirmed)
        }

        // Identity of the adopted turn is rebound inside the transfer
        // critical section of adoptLiveSession; lineage and durable writes
        // continue to use per‑request executionId, keeping identities
        // separate.
        state.withLock { state in
            if let current = state.sessions[mapKey], current === managed {
                current.executionKey = executionKey
            }
        }

        // function_call_output ingestion: only new tool messages from the
        // current turn are observed. Historical results were already observed
        // on first arrival; replaying them would flood the trace with
        // unknown_tc noise. New messages matching a dispatched invocation
        // become TOOL_RESULT (observed external execution result); misses,
        // duplicates, or invalid states become anomaly (never fake success).
        let newMessageStart = reusedSession
            ? managed.historyJSON.count
            : max(messages.count - 1, 0)

        let cacheTokensBefore = await managed.session.cacheProgress()?.main

        // GenerateParameters is a value type: stepSize must be set before the
        // session takes it. For warm sessions the cache prefix length is the
        // engine-measured token count; for cold sessions it is estimated from
        // the full message body.
        let incomingDeltaMessages = Array(messages.dropFirst(newMessageStart))
        let usesMeasuredCachedPrefix =
            reusedSession
            && cacheTokensBefore != nil
            && managed.toolSchemaFingerprint == currentToolSchemaFingerprint
        let estimateMessages = usesMeasuredCachedPrefix ? incomingDeltaMessages : messages
        let estimateTools = usesMeasuredCachedPrefix ? nil : tools
        let incomingBytes = Self.contentByteDemand(
            messages: estimateMessages, tools: estimateTools)
        let cachedPrefixTokens = usesMeasuredCachedPrefix
            ? max(0, cacheTokensBefore ?? 0) : 0
        // A warm session already holds `cachedPrefixTokens` in KV; only the
        // remainder is prefilled, so the step follows that work (see
        // RuntimeTuning) rather than the session's depth.
        let roughPrefillTokens = RuntimeTuning.TokenRatio.estimate(bytes: incomingBytes)
        var prefillTokens = roughPrefillTokens
        if Self.shouldTokenizePrefillWork(
            roughPrefillTokens: roughPrefillTokens,
            maximumPrefillTokens: incomingBytes
        ) {
            prefillTokens = await Self.contentTokenDemand(
                messages: estimateMessages, tools: estimateTools, container: container)
        }
        let contextEstimate = cachedPrefixTokens + prefillTokens
        params.prefill.stepSize = RuntimeTuning.prefillStepSize(prefillTokens: prefillTokens)
        traceLogger.trace(
            "[MLX] prefillStep=\(params.prefill.stepSize.map(String.init) ?? "default")"
                + " work=\(prefillTokens) est=\(contextEstimate)"
                + " reuse=\(reusedSession)"
        )
        Self.tracePromptComposition(messages: messages, tools: tools, requestId: requestId)
        if MessageSignatureDiagnostics.enabled,
           MessageSignatureDiagnostics.isCurrentChatRequest(requestId) {
            diagnosticReachedB5 = true
            let route = adoptedForeignShard ? "session_adopt"
                : reusedSession ? "prefix_extend" : "cold_rebuild"
            let mismatchIndex = existing.flatMap {
                Self.firstPrefixMismatch($0.history, of: incoming)
            }
            let sourceMessages = diagnosticSourceMessages ?? messages
            let normalized = Self.diagnosticNormalizedMessages(
                sourceMessages: sourceMessages, incoming: incoming)
            var fields: [String: Any] = [
                "route": route,
                "reused_session": reusedSession,
                "history_message_count": existing?.history.count as Any? ?? NSNull(),
                "input_message_count": sourceMessages.count,
                "normalization_dropped_count": sourceMessages.count - incoming.count,
                "prefix_mismatch_index": mismatchIndex as Any? ?? NSNull(),
                "tool_schema_sha256": currentToolSchemaFingerprint,
                "tool_count": tools?.count ?? 0,
                "cache_tokens_before": cacheTokensBefore as Any? ?? NSNull(),
            ]
            if let existing {
                fields["kv_fingerprint_match"] = existing.kvFingerprint == kvFingerprint
            } else {
                fields["kv_fingerprint_match"] = NSNull()
            }
            MessageSignatureDiagnostics.recordNormalized(
                requestID: requestId,
                sessionID: executionKey.sessionId,
                messages: normalized,
                previousMessages: sourceMessages,
                fields: fields)
        }
        // The probe may skip recording during suspend/resume windows
        // (early return on model_not_loaded). The generate side backfills
        // the recording so that orphan displacement has a comparison basis.
        // Only recorded when missing; normal turns (probe already recorded)
        // skip. Without this, warm‑orphan digest is always nil, and same‑
        // question retries are killed immediately by the fail‑safe. The
        // fingerprint matches the probe exactly: same render function +
        // same model identity → identical retry digest.
        if RequestBudgetController.shared.promptDigest(requestID: requestId) == nil,
           let identity = budgetIdentity(thinkingDisabled: thinkingDisabled),
           let renderedTokens = await Self.budgetRenderedTokens(
                chat: incoming, tools: toolSpecs,
                additionalContext: additionalContext, container: container) {
            RequestBudgetController.shared.rememberPromptDigest(
                requestID: requestId,
                digest: RequestBudgetDigest.of(
                    tokens: renderedTokens.map { Int32(truncatingIfNeeded: $0) },
                    model: identity.model))
        }

        managed.session.generateParameters = params
        managed.session.tools = toolSpecs
        managed.session.additionalContext = additionalContext

        for value in messages.dropFirst(newMessageStart) {
            guard case .object(let obj) = value,
                  (obj["role"]?.string ?? "").lowercased() == "tool",
                  let toolCallId = obj["tool_call_id"]?.string else { continue }
            let size = obj["content"]?.messageText.utf8.count
            toolGovernance.resultObserved(
                requestId: requestId,
                generationId: requestId,
                toolCallId: toolCallId,
                sizeBytes: size
            )
        }

        let streamStart = Date()
        // ES continuation identity for the memory prefix representation adopted
        // this turn. The entry is adopted only when the ES identity matches exactly.
        PrefixMemoryPool.shared.setAdoptionContext(executionKey.storageKey)

        // The stream can mutate the vendor KV before it completes. Invalidate
        // the prior schema proof before entering it; cancellation/error paths may
        // retain a proven prefix, but must never leave the old schema identity on it.
        state.withLock {
            if let current = $0.sessions[mapKey], current === managed {
                current.toolSchemaFingerprint = Self.toolSchemaFPAfterGenAttempt(
                    currentFingerprint: currentToolSchemaFingerprint, completed: false)
            }
        }

        let outcome = try await consumeGenerationStream(
            session: managed.session,
            delta: delta,
            requestId: requestId,
            streamStart: streamStart,
            thinkingDisabled: thinkingDisabled,
            toolChoice: toolChoice,
            onChunk: onChunk,
            onToolCall: onToolCall)
        let rawEventCount = outcome.rawEventCount
        let rawChunkBytes = outcome.rawChunkBytes
        let emittedChunkBytes = outcome.emittedChunkBytes

        // Invariant: cancellation must not produce a valid commit.
        // When the mlx‑swift‑lm stream's task is cancelled, the stream
        // ends normally instead of throwing CancellationError. If we
        // commit, incoming + empty assistant is written to managed.history,
        // causing every subsequent retry to count=false → reuse failure →
        // paying the full cold prefill each time.
        // Residual race: the stream may naturally end just before the
        // cancel takes effect. This cannot be eliminated at the session
        // layer; the window has been narrowed as much as possible.
        if Task.isCancelled {
            await finalizeCancelledGeneration(
                managed: managed,
                executionKey: executionKey,
                requestId: requestId,
                thinkingDisabled: thinkingDisabled,
                kvFingerprint: kvFingerprint,
                reusedSession: reusedSession,
                adoptedForeignShard: adoptedForeignShard,
                prefillProgress: prefillProgress,
                rawEventCount: rawEventCount,
                rawChunkBytes: rawChunkBytes,
                emittedChunkBytes: emittedChunkBytes)
            throw CancellationError()
        }

        let finalized = try await finalizeCompletedGeneration(
            GenerationFinalizationInput(
                requestId: requestId,
                executionKey: executionKey,
                executionId: executionId,
                mapKey: mapKey,
                managed: managed,
                reusedSession: reusedSession,
                adoptedForeignShard: adoptedForeignShard,
                currentToolSchemaFingerprint: currentToolSchemaFingerprint,
                kvSettings: kvSettings,
                thinkingDisabled: thinkingDisabled,
                toolChoice: toolChoice,
                tools: tools,
                messages: messages,
                incoming: incoming,
                delta: delta,
                incomingBytes: incomingBytes,
                cacheTokensBefore: cacheTokensBefore,
                params: params,
                outcome: outcome))
        diagnosticRecordedB6 = finalized.diagnosticRecordedB6
        return finalized.result
    }

    /// When memory is tight, return idle memory this process holds; when not, do nothing,
    /// leaving buffers for next turn's reuse. Decision based on footprint, not "looks big":
    /// the model itself occupies 20 GB; only when footprint exceeds 3/5 of physical memory does it indicate the process is squeezing the machine.
    private nonisolated func releaseIdleMemoryIfTight(trigger: String) {
        // Release toggle: default is not to release (to keep KV reuse), `1` forces,
        // `auto` restores old footprint criterion. See RuntimeTuning.turnEndReleaseMode.
        let mode = RuntimeTuning.turnEndReleaseMode()
        let tight = mode == "force"
            || (mode == "auto"
                && RuntimeTuning.footprintBytes() > RuntimeTuning.idleReleaseFootprintBytes)
        if tight {
            Memory.clearCache()
            malloc_zone_pressure_relief(nil, 0)
        }
        // One line per turn: reading when not tight is also useful — it proves "did not cross the line", not "not measured".
        logMemory(tight ? "idle-release:\(trigger)" : "turn:\(trigger) mode=\(mode)")
    }

    private struct AdmittedGenerationRequest {
        let thinkingDisabled: Bool
        let kvSettings: KVCacheSettings?
        let params: GenerateParameters
        let prefillProgress: Locked<(processed: Int, total: Int, startedAt: Date?)>
        let toolSpecs: [ToolSpec]?
        let currentToolSchemaFingerprint: String
        let additionalContext: [String: any Sendable]?
    }

    private struct GenerationStreamOutcome {
        let ttft: TimeInterval?
        let completedText: String
        let toolCalls: [ToolCall]
        let tokensPerSecond: Double?
        let promptTokens: Int?
        let generationTokens: Int?
        let promptSeconds: Double?
        let cachedPromptTokens: Int?
        let cacheEfficiency: Double?
        let cacheReuseMode: String?
        let cacheForkCommon: Int?
        let cacheForkLedger: Int?
        let rawEventCount: Int
        let rawChunkBytes: Int
        let emittedChunkBytes: Int
        let stopReason: GenerateStopReason?
    }

    /// Stage: Request Admission.
    ///
    /// Builds the per-turn generate parameters and prefill progress hooks,
    /// resolves tool specs and thinking context, and applies the context
    /// safety gate. A rejected request records the burst member and throws
    /// before any session is acquired; an admitted request flushes the
    /// aggregated reject tail for the same key.
    private func admitGenerationRequest(
        container: ModelContainer,
        executionKey: AgentExecutionKey,
        requestId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig
    ) async throws -> AdmittedGenerationRequest {
        let thinkingDisabled = config.disableThinking
        let kvSettings = config.kvCache ?? baseConfig.kvCache
        let kvConfiguration = try Self.makeKVCacheConfig(kvSettings)
        var params = GenerateParameters(
            maxTokens: config.maxTokens > 0 ? config.maxTokens : baseConfig.maxTokens,
            maxKVSize: RuntimeTuning.maxKVSize,
            temperature: config.temperature,
            topP: config.topP,
            topK: config.topK,
            minP: config.minP,
            repetitionPenalty: config.repeatPenalty,
            presencePenalty: config.presencePenalty
        )
        params.kvCache = kvConfiguration
        // Prefill progress visibility: a trace line every ≥16k tokens (engine pipeline via asyncEval,
        // value slightly ahead of GPU completion).
        let prefillLogged = Locked(0)
        // Actual prefill progress of a cancelled round: retry of the same payload uses this to judge that
        // this input cannot complete a run on this machine, rather than paying the cost anew each time.
        // startedAt records the time of the first progress callback: prefill duration must exclude
        // queuing/loading time, otherwise the projection of an unfinished round would count queue seconds
        // as prefill speed.
        let prefillProgress =
            Locked((processed: 0, total: 0, startedAt: Date?.none))
            params.prefill.progress = { processed, total in
                let startedAt = prefillProgress.value.startedAt ?? Date()
                prefillProgress.set((processed, total, startedAt))
                // 4096: with roll-forward delta approximately 12k, a mid-sequence zero heartbeat
                // can be misread as a hang; the threshold must be below the single-round delta magnitude.
                if processed == total || processed - prefillLogged.value >= 4096 {
                prefillLogged.set(processed)
                if processed >= total {
                    RuntimeTraceLogger.shared.trace("[MLX] prefill \(processed)/\(total)")
                } else {
                    RuntimeTraceLogger.shared.traceVerbose("[MLX] prefill \(processed)/\(total)")
                }
                if processed == total { self.observation.notePrefillTotal(total) }
            }
        }
        let toolSpecs = Self.makeToolSpecs(tools)
        let currentToolSchemaFingerprint = Self.toolSchemaFingerprint(tools)
        let additionalContext: [String: any Sendable]? = thinkingDisabled ? ["enable_thinking": false] : nil

        // CONTEXT SAFETY gate: byte shutter admits normal requests;
        // giant payloads are precisely checked via tokenizer—if lower bound exceeds context limit,
        // they are rejected. Otherwise, an over-context prompt enters doomed prefill,
        // leading to monotonic throughput degradation as KV grows.
        if let budget = Self.contextSafetyBudget(
            config: config,
            base: baseConfig,
            contract: state.withLock({ $0.modelCapabilityContract })
        ) {
            let contentBytes = Self.contentByteDemand(messages: messages, tools: tools)
            if contentBytes > budget {
                let demand = await Self.contentTokenDemand(
                    messages: messages,
                    tools: tools,
                    container: container
                )
                if demand > budget {
                    // Storm first record keeps a full REJECT line;
                    // subsequent member records are suppressed, aggregated tail line from burstSuppressed closes out.
                    let burstMember = RejectBurstTracker.shared.noteReject(
                        key: executionKey.storageKey,
                        requestID: requestId,
                        demand: demand
                    )
                    if !burstMember {
                        traceLogger.trace(
                            "[CONTEXT SAFETY REJECT] demand=\(demand) budget=\(budget)" +
                            " contentBytes=\(contentBytes) action=require_L1_compaction"
                        )
                    }
                    throw NativeMLXValidationError.contextDemandExceeded(demand, budget)
                }
            }
        }

        // Immediately upon gate pass, flush any aggregated tail line of the reject storm for the same key, if present.
        RejectBurstTracker.shared.noteAdmitted(
            key: executionKey.storageKey
        )

        return AdmittedGenerationRequest(
            thinkingDisabled: thinkingDisabled,
            kvSettings: kvSettings,
            params: params,
            prefillProgress: prefillProgress,
            toolSpecs: toolSpecs,
            currentToolSchemaFingerprint: currentToolSchemaFingerprint,
            additionalContext: additionalContext)
    }

    /// Stage: Generation Stream Consumer.
    ///
    /// Consumes the engine's event stream for this turn and collects answer
    /// text, tool calls, engine metrics, raw/emitted byte counters and the
    /// vendor stop reason. Stream event order, token filtering, tool-call
    /// governance and the end-of-stream flush are unchanged.
    private func consumeGenerationStream(
        session: ChatSession,
        delta: [Chat.Message],
        requestId: String,
        streamStart: Date,
        thinkingDisabled: Bool,
        toolChoice: ToolChoiceSelection,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void
    ) async throws -> GenerationStreamOutcome {
        var ttft: TimeInterval?

        var completedText = ""
        var toolCalls: [ToolCall] = []
        let filter = StreamTokenFilter(disableThinking: thinkingDisabled)
        // The model's leading "..." stub before a tool call is its own text,
        // not an answer: drop it before it reaches the client or the ledger.
        let placeholderFilter = AnswerPlaceholderFilter()
        var tokensPerSecond: Double?
        var promptTokens: Int?
        var generationTokens: Int?
        var promptSeconds: Double?
        var cachedPromptTokens: Int?
        var cacheEfficiency: Double?
        // The physical reuse path the engine actually executed this turn
        // (extend / extend‑main / exact‑n1 / rewind / fork‑no‑rewind /
        // rebuild / cold). Together with cacheHitTokens/promptTokens and
        // mode, this expresses the continuous hit‑rate semantics.
        var cacheReuseMode: String?
        // In fork‑no‑rewind, the fork point expressed as the longest common
        // prefix between the rendered prompt and the ledger, divided by
        // ledger length (in engine token space). It pinpoints the GDN
        // rebuild location.
        var cacheForkCommon: Int?
        var cacheForkLedger: Int?
        // Decoding visibility diagnostics: raw stream output vs. filtered
        // output. When rawB is large but emitB=0, the model is in long
        // thinking mode and the output is swallowed entirely—clients
        // experience hundreds of seconds of zero‑event silence.
        var rawEventCount = 0
        var rawChunkBytes = 0
        var emittedChunkBytes = 0
        func emitAnswer(_ chunk: String) {
            emittedChunkBytes += chunk.utf8.count
            completedText.append(chunk)
            onChunk(chunk)
        }
        // T‑1 is the engine's only witness of termination. The vendor
        // provides it only in info events; absence of the event means
        // absence of evidence—must not assume natural end, otherwise a
        // partial answer cut by budget would be declared complete.
        var stopReason: GenerateStopReason?

        // One tool call reaches the client the same way whether the engine
        // produced it for a declared name or declined a name it was never told
        // about: which names exist belongs to the agent client, not here.
        func emitToolCall(_ normalizedCall: ToolCall) {
            rawEventCount += 1
            ttft = ttft ?? Date().timeIntervalSince(streamStart)
            toolCalls.append(normalizedCall)

            let callId = normalizedCall.id ?? ""
            // encode‑once: a single JSONEncoder call per arguments.
            // The string form is used for the governance ledger; the
            // Data form is used for structured decoding. Deterministic
            // encoding ensures the two derivation paths produce
            // byte‑identical output.
            let argumentsData = try? JSONEncoder().encode(normalizedCall.function.arguments)
            let argumentsRaw = argumentsData.flatMap { String(data: $0, encoding: .utf8) }
            let decodedArguments = Self.decodeToolArguments(argumentsData)
            let arguments = decodedArguments ?? [:]

            // P1-3 ①: REQUESTED → VALIDATED; invalid → REJECTED(invalid_arguments).
            // Empty JSON objects are valid argument objects; only a failed
            // object decode is rejected. An empty dictionary is not failure.
            toolGovernance.requested(
                requestId: requestId,
                generationId: requestId,
                toolCallId: callId,
                tool: normalizedCall.function.name,
                argumentsRaw: argumentsRaw
            )
            let argumentsValid = decodedArguments != nil
            if argumentsValid {
                toolGovernance.validated(
                    requestId: requestId,
                    generationId: requestId,
                    toolCallId: callId
                )
            } else {
                toolGovernance.rejected(
                    requestId: requestId,
                    generationId: requestId,
                    toolCallId: callId,
                    code: .invalidArguments,
                    message: "arguments is not a JSON object"
                )
            }

            if !toolChoice.permitsToolCall {
                toolGovernance.rejected(
                    requestId: requestId,
                    generationId: requestId,
                    toolCallId: callId,
                    code: .policyDenied,
                    message: "tool_choice=none forbids tool calls"
                )
            } else if argumentsValid {
                onToolCall(
                    ParsedToolCall(
                        id: normalizedCall.id ?? "",
                        name: normalizedCall.function.name,
                        arguments: arguments
                    )
                )
            }
        }

        for try await generation in session.streamDetails(to: delta) {
            // Swift concurrency may move this task between threads across
            // awaits; every thread that runs a compiled model function keeps
            // its own MLX compile cache. Record each one so unload can drop
            // them all instead of leaving traced graphs behind.
            MLXCompileCache.captureCurrentThread()
            switch generation {
            case .chunk(let text):
                rawEventCount += 1
                rawChunkBytes += text.utf8.count
                ttft = ttft ?? Date().timeIntervalSince(streamStart)
                filter.feed(text) { chunk in
                    placeholderFilter.feed(chunk, onChunk: emitAnswer)
                }
            case .toolCall(let call):
                emitToolCall(
                    ToolCall(function: call.function, id: call.id ?? UUID().uuidString))
            case .rejectedToolCall(let rejection):
                // A call the engine declined because the name was not declared
                // is still a call: forward it and let the agent client answer
                // for its own tools. The remaining reasons are payloads that
                // never became a call, so there is no call to record — only a
                // trace line saying the model emitted one and nothing ran.
                if rejection.reason == .undeclaredTool,
                    let forwarded = Self.forwardedUndeclaredCall(rejection) {
                    traceLogger.trace(
                        "[MLX] undeclaredToolPassedThrough tool=\(forwarded.function.name)")
                    emitToolCall(forwarded)
                    break
                }
                rawEventCount += 1
                traceLogger.trace(
                    "[MLX] rejectedToolCall reason=\(rejection.reason.rawValue) tool=\(rejection.toolName ?? "-")"
                )
            case .reasoning:
                // The upstream separates the thinking channel from chunks
                // and delivers it as a distinct event. VeriCarry's answer
                // bytes never contained thinking content. This turn only
                // counts the events but does not forward them: forwarding
                // would alter answer bytes and thus change ES settlement
                // identity—whether to include reasoning in the answer is
                // an experimental decision, not a side‑effect of dependency
                // upgrade.
                rawEventCount += 1
            case .steering:
                // VeriCarry has no wire‑up for the steering channel (the host
                // entry of SessionSteering has no callers). Upstream events
                // are discarded as telemetry; they do not participate in
                // any settlement decision.
                rawEventCount += 1
            case .info(let info):
                tokensPerSecond = info.tokensPerSecond
                promptTokens = info.promptTokenCount
                promptSeconds = info.promptTime
                generationTokens = info.generationTokenCount
                cachedPromptTokens = info.cachedPromptTokenCount
                cacheEfficiency = info.cacheEfficiency
                // The upstream reports neither reuse mode strings nor fork
                // divergence points, so the categories are derived from the
                // official readings: cold, exact, prefix. fork-common and
                // fork-ledger have no upstream equivalent; those two fields stay
                // nil — an observation gap that is never fabricated.
                if info.cachedPromptTokenCount <= 0 {
                    cacheReuseMode = "cold"
                } else if info.cachedPromptTokenCount >= info.totalPromptTokenCount {
                    cacheReuseMode = "exact"
                } else {
                    cacheReuseMode = "prefix"
                }
                cacheForkCommon = nil
                cacheForkLedger = nil
                stopReason = info.stopReason
            }
        }

        filter.flush { chunk in
            placeholderFilter.feed(chunk, onChunk: emitAnswer)
        }
        placeholderFilter.flush(onChunk: emitAnswer)

        return GenerationStreamOutcome(
            ttft: ttft,
            completedText: completedText,
            toolCalls: toolCalls,
            tokensPerSecond: tokensPerSecond,
            promptTokens: promptTokens,
            generationTokens: generationTokens,
            promptSeconds: promptSeconds,
            cachedPromptTokens: cachedPromptTokens,
            cacheEfficiency: cacheEfficiency,
            cacheReuseMode: cacheReuseMode,
            cacheForkCommon: cacheForkCommon,
            cacheForkLedger: cacheForkLedger,
            rawEventCount: rawEventCount,
            rawChunkBytes: rawChunkBytes,
            emittedChunkBytes: emittedChunkBytes,
            stopReason: stopReason)
    }

    /// Stage: Cancelled Generation Finalization.
    ///
    /// Cancellation never commits history. This stage records the budget
    /// observation for the partial prefill, captures a provable prefix before
    /// eviction, and applies the CancelEviction decision. The caller throws
    /// CancellationError after it returns.
    private func finalizeCancelledGeneration(
        managed: ManagedSession,
        executionKey: AgentExecutionKey,
        requestId: String,
        thinkingDisabled: Bool,
        kvFingerprint: String?,
        reusedSession: Bool,
        adoptedForeignShard: Bool,
        prefillProgress: Locked<(processed: Int, total: Int, startedAt: Date?)>,
        rawEventCount: Int,
        rawChunkBytes: Int,
        emittedChunkBytes: Int
    ) async {
        observation.noteCancelCommitSkip()
        traceLogger.trace(
            "[MLX] cancelCommitSkip session=\(executionKey.traceKey)" +
            " history=\(managed.history.count)" +
            " rawEv=\(rawEventCount) rawB=\(rawChunkBytes) emitB=\(emittedChunkBytes)"
        )
        // Budget observation for cancelled turns: record the actual
        // prefill progress and duration so the next retry of the same
        // payload can use it (this turn did not complete prefill, so
        // no speed sample is produced).
        // The first prefill after model load is also not steady‑state
        // evidence. When prefill completes, the warm‑up flag is consumed;
        // if not, it stays pending so the next turn still gets warm‑up
        // exemption.
        let prefill = prefillProgress.value
        let postLoadWarmupTurn = state.withLock { state -> Bool in
            if prefill.total > 0, prefill.processed >= prefill.total {
                return state.postLoadWarmup.consumeCompletedPrefill()
            }
            return state.postLoadWarmup.isWarmupTurn
        }
        if prefill.total > 0, prefill.processed > 0,
            let startedAt = prefill.startedAt,
            !postLoadWarmupTurn,
            let digest = RequestBudgetController.shared.promptDigest(requestID: requestId),
            let identity = budgetIdentity(thinkingDisabled: thinkingDisabled)
        {
            RequestBudgetController.shared.recordObservedAttempt(
                identity: identity,
                bucket: reusedSession ? "hot" : "cold",
                promptDigest: digest,
                processed: prefill.processed,
                total: prefill.total,
                elapsed: Date().timeIntervalSince(startedAt),
                requestID: requestId,
                completed: prefill.processed >= prefill.total)
        } else if postLoadWarmupTurn, prefill.processed > 0 {
            traceLogger.trace(
                "[BUDGET] skip_record reason=model_warmup cancelled=1" +
                " processed=\(prefill.processed)/\(prefill.total)")
        }
        // Cancel‑cleanup invariant: a poisoned fragment left in the
        // table can cause subsequent prefix‑hit requests to hang with
        // zero output. Eviction forces the next request to create a
        // healthy session. The criteria live in `CancelEviction` (pure
        // function, testable). New fragments are evicted if they show
        // zero events and no reuse; fragments adopted from another
        // session are not evaluated on event count.
        // For zero‑event branches, upstream evidence (ledger vs physical
        // cache) is consulted first; only a proven consistent usable
        // prefix avoids eviction. Explicit readiness status is deferred
        // to the session lifecycle protocol.
        // Memory‑prefix capture for cancelled turns must happen before
        // eviction (session.clear()) and accepts only the engine's own
        // proof (`interruptedPrefixBoundary()`: consistent attention‑
        // layer offsets, verified against line count, token prefix, and
        // GDN recurrence state). If proof fails, only a rejection
        // reason is logged.
        // The snapshot is an independent representation of the session,
        // so `poisonedSessionEvict` semantics are unchanged: the
        // poisoned fragment is evicted, while provable prefix remains
        // in the pool so retries do not repay the same prefill.
        let capturedPrefixTokens = await NativeMLXPrefixPool.shared.captureInterruptedPrefix(
            managed.session,
            modelID: modelName(from: modelPath),
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            engineIdentity: currentEngineIdentity(),
            esStateID: executionKey.storageKey,
            traceKey: executionKey.traceKey
        )
        let retention = await cancelledPrefixRetention(managed.session)
        switch CancelEviction.decide(
            rawEventCount: rawEventCount,
            reusedSameSession: reusedSession,
            adoptedForeignShard: adoptedForeignShard,
            retainedLedgerTokens: retention.ledgerTokens,
            cacheProcessedTokens: retention.processedTokens
        ) {
        case .keepResident:
            break
        case .retainProvenPrefix:
            // Observation on its own line: keep is not eviction — must not reuse eviction markers for keep.
            traceLogger.trace(
                "[MLX] cancelPrefixRetain session=\(executionKey.traceKey)" +
                " retainedTokens=\(retention.ledgerTokens)" +
                " captured=\(capturedPrefixTokens)" +
                " rawEv=\(rawEventCount)"
            )
        case .evictFreshShard:
            // Refusal reason on its own line: production forensics must distinguish
            // "ledger empty" from "ledger not empty but inconsistent with physical cache"
            // — both are evictions with different evidence. When `captured > 0` eviction
            // still occurs (poisoned shard not retained), but the engine-proven prefix enters the memory pool as independent representation; retry does not re-pay.
            traceLogger.trace(
                "[MLX] cancelPrefixUnproven session=\(executionKey.traceKey)" +
                " ledgerTokens=\(retention.ledgerTokens)" +
                " processedTokens=\(retention.processedTokens)" +
                " captured=\(capturedPrefixTokens)" +
                " rawEv=\(rawEventCount)"
            )
            await evictInterruptedExecution(
                managed: managed,
                marker: CancelEviction.freshShardMarker,
                sessionLabel: executionKey.traceKey
            )
        case .evictAdoptedShard:
            await evictInterruptedExecution(
                managed: managed,
                marker: CancelEviction.adoptedShardMarker,
                sessionLabel: executionKey.traceKey
            )
        }
    }

    private struct GenerationFinalizationInput {
        let requestId: String
        let executionKey: AgentExecutionKey
        let executionId: String
        let mapKey: String
        let managed: ManagedSession
        let reusedSession: Bool
        let adoptedForeignShard: Bool
        let currentToolSchemaFingerprint: String
        let kvSettings: KVCacheSettings?
        let thinkingDisabled: Bool
        let toolChoice: ToolChoiceSelection
        let tools: [JSONValue]?
        let messages: [JSONValue]
        let incoming: [Chat.Message]
        let delta: [Chat.Message]
        let incomingBytes: Int
        let cacheTokensBefore: Int?
        let params: GenerateParameters
        let outcome: GenerationStreamOutcome
    }

    private struct GenerationFinalizationResult {
        let result: GenerationResult
        let diagnosticRecordedB6: Bool
    }

    /// Stage: Generation Finalization.
    ///
    /// Enforces the tool-choice contract, commits the assistant turn to the
    /// live session, runs post-completion LRU eviction, then records token
    /// ratio, structured observation, diagnostics, the per-turn log line and
    /// prefill budget samples before returning usage and completion. Ordering,
    /// log format and the fail-closed stop-reason mapping are unchanged.
    private func finalizeCompletedGeneration(
        _ input: GenerationFinalizationInput
    ) async throws -> GenerationFinalizationResult {
        let requestId = input.requestId
        let executionKey = input.executionKey
        let executionId = input.executionId
        let mapKey = input.mapKey
        let managed = input.managed
        let reusedSession = input.reusedSession
        let adoptedForeignShard = input.adoptedForeignShard
        let currentToolSchemaFingerprint = input.currentToolSchemaFingerprint
        let kvSettings = input.kvSettings
        let thinkingDisabled = input.thinkingDisabled
        let toolChoice = input.toolChoice
        let tools = input.tools
        let messages = input.messages
        let incoming = input.incoming
        let delta = input.delta
        let incomingBytes = input.incomingBytes
        let cacheTokensBefore = input.cacheTokensBefore
        let params = input.params
        let outcome = input.outcome
        let ttft = outcome.ttft
        let completedText = outcome.completedText
        let toolCalls = outcome.toolCalls
        let tokensPerSecond = outcome.tokensPerSecond
        let promptTokens = outcome.promptTokens
        let generationTokens = outcome.generationTokens
        let promptSeconds = outcome.promptSeconds
        let cachedPromptTokens = outcome.cachedPromptTokens
        let cacheEfficiency = outcome.cacheEfficiency
        let cacheReuseMode = outcome.cacheReuseMode
        let cacheForkCommon = outcome.cacheForkCommon
        let cacheForkLedger = outcome.cacheForkLedger
        let rawEventCount = outcome.rawEventCount
        let rawChunkBytes = outcome.rawChunkBytes
        let emittedChunkBytes = outcome.emittedChunkBytes
        let stopReason = outcome.stopReason
        var diagnosticRecordedB6 = false
        let emittedToolNames = toolCalls.map { $0.function.name }
        guard toolChoice.isSatisfied(by: emittedToolNames) else {
            // A turn that violated its tool-choice contract is not a usable
            // continuation. Drop this live shard before surfacing the failure so
            // rejected text cannot become history or a warm KV prefix.
            let hadLiveShard = state.withLock { liveState in
                liveState.sessions.values.contains { entry in
                    entry === managed || entry.session === managed.session
                }
            }
            await evictInterruptedExecution(
                managed: managed,
                marker: "toolChoiceRejected",
                sessionLabel: executionKey.traceKey
            )
            traceLogger.trace(
                "[MLX] toolChoiceNotSatisfied choice=\(toolChoice.wireName)" +
                " toolCalls=\(toolCalls.count) session=\(executionKey.traceKey)" +
                " discardedSession=\(hadLiveShard ? 1 : 0)")
            throw RuntError.toolChoiceNotSatisfied(
                "\(toolChoice.wireName) violated the tool-choice contract")
        }

        // The transcript ledger stores the reply in the same rendered form the
        // next request's element fold will produce from the client's echo. A
        // raw reply stored here and folded to `[元素摘要…]` on the next request
        // is a false prefix fork at this exact index (reuseMiss prefix=false,
        // full cold prefill). Same pure rule, both sides.
        let committedText = TurnDigestRendering.foldedElementText(
            role: "assistant", text: completedText)
        let assistant = Chat.Message.assistant(
            committedText,
            toolCalls: toolCalls.isEmpty ? nil : toolCalls
        )
        let completedHistory = incoming + [assistant]
        let completedHistoryJSON = messages + [
            Self.assistantToJSON(content: committedText, toolCalls: toolCalls)
        ]
        state.withLock { state in
            if let current = state.sessions[mapKey], current === managed {
                current.history = completedHistory
                current.historyJSON = completedHistoryJSON
                current.toolSchemaFingerprint = Self.toolSchemaFPAfterGenAttempt(
                    currentFingerprint: currentToolSchemaFingerprint, completed: true)
                current.lastActivity = Date()
            }
            state.lastActivity = Date()
        }

        // P1 session LRU scan: drive eviction after completion to reclaim memory.
        await evictSessionsIfNeeded(keeping: mapKey)

        let reportedCacheHit = cachedPromptTokens
        let reportedCacheEff = cacheEfficiency
        let reportedMode = cacheReuseMode
        // The only place both halves of a real ratio exist at once: the bytes
        // this turn counted and the tokens the engine says it read. Warm turns
        // measure their own delta, which is the same set the next estimate
        // covers, so the pair stays consistent.
        if let promptTokens {
            RuntimeTuning.TokenRatio.observe(bytes: incomingBytes, tokens: promptTokens)
        }
        // Ordering critical: structured observation must see the completed value.
        // Logging after fill-in avoids a mismatch where log shows 9748 and
        // `cache_hit_tokens_engine_reported` shows 0, which would misclassify restore as cold start.
        observation.noteEngineTokens(prompt: promptTokens, cacheHit: reportedCacheHit,
                                     generation: generationTokens, mode: reportedMode,
                                     reused: reusedSession)
        // T-1: termination reason is only given by vendor's info event; without it
        // there is no evidence. Treat as `unconfirmed`. Both protocol layer and
        // settlement gate share this decision; missing signal must never equal natural end.
        let completion: GenerationCompletion
        switch stopReason {
        case .some(.stop): completion = .complete
        case .some(.length): completion = .capped
        case .some(.cancelled): completion = .cancelled
        // mlx-swift-lm 3.33.0 adds .interrupted for a generation that stopped
        // before a normal terminal reason. It is not a confirmed completion
        // and is not the same as an explicit cancellation; keep it fail-closed.
        case .some(.interrupted): completion = .unconfirmed
        // Official .steered: generation was redirected by steering, not ended naturally;
        // classify as `unconfirmed` (fail-closed, same as missing info event). Must not be presented as complete answer.
        case .some(.steered): completion = .unconfirmed
        case .none: completion = .unconfirmed
        }

        // End-of-turn completion line: per-turn true values for mode, reuse, cacheEff, ttft
        // captured via positional matrix. Pure telemetry, no behavior change; one line per turn.
        // Same values duplicated into structured observation — acceptance reads the observation,
        // no longer parses this text line.
        observation.noteEngineTiming(
            ttftSeconds: ttft, promptSeconds: promptSeconds,
            deltaMessages: delta.count, reused: reusedSession,
            cacheEfficiency: reportedCacheEff, reportedReuseMode: reportedMode)
        if MessageSignatureDiagnostics.enabled,
           MessageSignatureDiagnostics.isCurrentChatRequest(requestId) {
            diagnosticRecordedB6 = true
            let diagnosticRoute = adoptedForeignShard ? "session_adopt"
                : reusedSession ? "prefix_extend" : "cold_rebuild"
            MessageSignatureDiagnostics.recordMetrics(
                requestID: requestId,
                sessionID: executionKey.sessionId,
                promptTokens: promptTokens,
                cacheHitTokens: reportedCacheHit,
                generationTokens: generationTokens,
                cacheTokensBefore: cacheTokensBefore,
                cacheEfficiency: reportedCacheEff,
                reuseMode: reportedMode,
                ttftSeconds: ttft,
                promptSeconds: promptSeconds,
                deltaMessages: delta.count,
                reused: reusedSession,
                completion: String(describing: completion),
                forkCommonTokens: cacheForkCommon,
                forkLedgerTokens: cacheForkLedger,
                route: diagnosticRoute,
                kvStrategy: kvSettings?.strategy ?? "fullPrecision")
        }
        var log =
            "[MLX] session=\(executionKey.traceKey) messages=\(incoming.count)" +
            " exec=\(executionId.prefix(6))" +
            " history=\(managed.history.count) delta=\(delta.count) reuse=\(reusedSession)"
        if let kvSettings {
            log += " kv=\(kvSettings.strategy ?? "fullPrecision")"
        }
        if let ttft {
            log += String(format: " ttft=%dms", Int(ttft * 1000))
        }
        if let cacheTokensBefore {
            log += " cacheTokens=\(cacheTokensBefore)"
        }
        if let reportedCacheHit {
            log += " cacheHitTokens=\(reportedCacheHit)"
        }
        if let reportedCacheEff {
            log += String(format: " cacheEff=%.2f", reportedCacheEff)
        }
        if let reportedMode {
            log += " mode=\(reportedMode)"
        }
        if let c = cacheForkCommon, let l = cacheForkLedger {
            log += " fork@common=\(c)/\(l)"
        }
        if let promptTokens {
            log += " promptTokens=\(promptTokens)"
        }
        if let promptSeconds {
            log += String(format: " promptTime=%.1fs", promptSeconds)
        }
        if let tokensPerSecond {
            log += String(format: " tps=%.1f", tokensPerSecond)
        }
        // Keep the tool-decision inputs and outcome on every generation line.
        // This distinguishes auto-with-no-call from required-with-no-call without
        // logging tool schemas or arguments.
        log += " toolChoice=\(toolChoice.wireName)"
        log += " toolSchemas=\(tools?.count ?? 0)"
        log += " toolCalls=\(toolCalls.count)"
        if adoptedForeignShard {
            // Adoption means ownership transfer. `session=` is always this
            // turn's own request-scoped identity; `adopt=1` declares this turn took over
            // the live shard from another request key (ownership transfer), not a shared alias.
            log += " adopt=1"
        }
        log += " rawEv=\(rawEventCount) rawB=\(rawChunkBytes) emitB=\(emittedChunkBytes)"
        // Append at end without disturbing existing positional capture (mode/reuse/cacheEff/ttft
        // before it). genTokens/maxTokens allow direct determination of hitting ceiling without reverse-calculating tps.
        log += " stop=\(completion.wireName)" +
            " genTokens=\(generationTokens.map(String.init) ?? "nil")" +
            // `Optional(8)` is Swift debug interpolation, not a human-readable number.
            " maxTokens=\(params.maxTokens.map(String.init) ?? "-")"

        // Real prefill samples (cold/warm bucketing) plus same-payload completion
        // observations. info.promptTokenCount is the actual delta prefill for this turn,
        // promptTime is engine prefill wall time.
        //
        // The first completion turn after load pays kernel first-compile and weight
        // residency cost; its timing is not steady-state throughput. It only consumes
        // the warmup marker: not added to P10 rate window (otherwise cold-start floor
        // would persistently low-ball estimates), and not create a "completed" observation
        // for the same payload (otherwise retry would be rejected by this underestimated rate).
        // Only turns that actually ran prefill may consume the warmup marker.
        let prefillRecordable = (promptTokens ?? 0) > 0 && (promptSeconds ?? 0) > 0
        let postLoadWarmupTurn = prefillRecordable
            ? state.withLock { $0.postLoadWarmup.consumeCompletedPrefill() }
            : false
        if prefillRecordable,
            let prefillTokens = promptTokens,
            let prefillSeconds = promptSeconds,
            let identity = budgetIdentity(thinkingDisabled: thinkingDisabled)
        {
            let bucket = reusedSession ? "hot" : "cold"
            if postLoadWarmupTurn {
                traceLogger.trace(
                    "[BUDGET] skip_record reason=model_warmup bucket=\(bucket)" +
                    " tokens=\(prefillTokens)" +
                    String(format: " seconds=%.1f", prefillSeconds))
            } else {
                RequestBudgetController.shared.recordPrefillSample(
                    identity: identity, bucket: bucket,
                    tokens: prefillTokens, seconds: prefillSeconds, source: "engine")
                if let digest = RequestBudgetController.shared.promptDigest(requestID: requestId) {
                    RequestBudgetController.shared.recordObservedAttempt(
                        identity: identity, bucket: bucket, promptDigest: digest,
                        processed: prefillTokens, total: prefillTokens,
                        elapsed: prefillSeconds, requestID: requestId, completed: true)
                }
            }
        }
        traceLogger.trace(log)

        // Turn-end return: between turns the process holds unused MLX cache buffers and
        // released malloc arenas; they are only useful for the next allocation, but
        // on a 20.6 GB model with 32 GB RAM, this pushes macOS into memory pressure and
        // makes the next reuse-prefill hit page faults. Observed: afterLoad cache=1621 MB,
        // before-shutdown cache=860 MB; single session swapUsed climbed from 5.6 GB to
        // 25.5 GB; a reuse-prefill of 1731 tokens inflated to 28 s.
        releaseIdleMemoryIfTight(trigger: "turn")

        // `usage` passes through vendor value as-is (including restore path attribution gaps):
        // P1-2 contract is official counts, no estimation; restore attribution fill-in belongs only to the runtime telemetry line above.
        let usage: GenerationUsageReport? = (promptTokens != nil && generationTokens != nil)
            ? GenerationUsageReport(
                promptTokens: promptTokens!,
                generationTokens: generationTokens!,
                cachedPromptTokens: cachedPromptTokens,
                cacheEfficiency: cacheEfficiency,
                ttftSeconds: ttft,
                tokensPerSecond: tokensPerSecond
            )
            : nil
        return GenerationFinalizationResult(
            result: GenerationResult(
                text: completedText, usage: usage, completion: completion),
            diagnosticRecordedB6: diagnosticRecordedB6)
    }

    /// Pre-gate snapshot of the stored session under this request's map key.
    /// Only these two fields are read after acquisition (diagnostics); the
    /// `ManagedSession` itself travels in `AcquiredGenerationSession.managed`.
    private struct ExistingSessionSnapshot {
        let history: [Chat.Message]
        let kvFingerprint: String?
    }

    private struct AcquiredGenerationSession {
        let mapKey: String
        let managed: ManagedSession
        let reusedSession: Bool
        let adoptedForeignShard: Bool
        let messages: [JSONValue]
        let incoming: [Chat.Message]
        let kvFingerprint: String?
        let existing: ExistingSessionSnapshot?
    }

    /// Stage: Session Acquisition.
    ///
    /// Resolves the map key and the stored session under the state lock,
    /// normalises a tool-echo continuation before the continuity gate, then
    /// picks the path: extend the stored session on a strict prefix hit, adopt
    /// a live shard from another request-scoped key (ownership transfer), or
    /// cold-build a new session and register it. Returns the acquired session
    /// and the messages/incoming that the rest of the turn must use.
    private func acquireGenerationSession(
        container: ModelContainer,
        messages: [JSONValue],
        incoming: [Chat.Message],
        executionKey: AgentExecutionKey,
        requestId: String,
        kvSettings: KVCacheSettings?,
        thinkingDisabled: Bool,
        params: GenerateParameters,
        additionalContext: [String: any Sendable]?,
        toolSpecs: [ToolSpec]?
    ) -> AcquiredGenerationSession {
        var messages = messages
        var incoming = incoming
        // Ownership transfer completes inside adoptLiveSession's critical section; this key is not subsequently rewritten.
        let mapKey = Self.sessionMapKey(
            storageKey: executionKey.storageKey,
            firstMessage: incoming.first.map { (role: $0.role.rawValue, content: $0.content) }
        )
        let existing = state.withLock { state -> (
            managed: ManagedSession,
            history: [Chat.Message],
            historyJSON: [JSONValue],
            kvFingerprint: String?
        )? in
            guard let managed = state.sessions[mapKey] else { return nil }
            return (
                managed: managed,
                history: managed.history,
                historyJSON: managed.historyJSON,
                kvFingerprint: managed.kvFingerprint
            )
        }
        var managed: ManagedSession
        var reusedSession = false
        // Route B prefix pool hit round: this session's representation comes from the shared pool snapshot (already reconciled),
        // so roll-forward does not need to perform conditional restore on it.
        /// Ownership transfer: this round took over a live shard from another request-level identity key (transfer, not shared alias).
        /// On cancel, evict this round's shard together with same-origin aliases.
        var adoptedForeignShard = false

        let kvFingerprint = kvSettings.map { String(describing: $0) }

        // The client re-renders assistant tool turns, so its echo may arrive split
        // into text + call positions or with re-serialised parameters. That is the
        // same turn, not a fork: normalise it BEFORE the continuity gate, exactly
        // as the budget path above already does. Reading the raw echo as the gate
        // input forked a session the engine already held at index 40 and rebuilt
        // 87k tokens six times on 2026-12-08.
        var echoMerged: (json: [JSONValue], messages: [Chat.Message])?
        if let existing,
           incoming.count > existing.history.count,
           existing.kvFingerprint == kvFingerprint {
            let normalization = Self.normalizeToolEcho(
                messages, against: existing.historyJSON)
            if normalization.changed {
                echoMerged = (
                    normalization.messages,
                    Self.makeChatMessages(normalization.messages))
                traceLogger.trace(
                    "[MLX] toolEchoNormalize key=\(executionKey.traceKey)" +
                    " merged=\(normalization.mergedPairs)" +
                    " replaced=\(normalization.replacedCalls) gate=pre")
            }
        }
        let gateIncoming = echoMerged?.messages ?? incoming

        if let existing,
           gateIncoming.count > existing.history.count,
           existing.kvFingerprint == kvFingerprint,
           Self.isPrefix(existing.history, of: gateIncoming) {
            managed = existing.managed
            state.withLock { state in
                if let current = state.sessions[mapKey], current === existing.managed {
                    current.lastActivity = Date()
                }
            }
            reusedSession = true
            if let echoMerged {
                messages = echoMerged.json
                incoming = echoMerged.messages
            }
        } else {
            // Reuse failure criteria: when prefix=false, the prefixMismatch above provides details;
            // count or fingerprint failures would otherwise be silent, but retry cold prefill timing (~600s)
            // sits just above the client reconnect threshold and must be observable.
            if let existing {
                let countOk = gateIncoming.count > existing.history.count
                let fpOk = existing.kvFingerprint == kvFingerprint
                let prefixOk = Self.isPrefix(existing.history, of: gateIncoming)
                if !countOk || !fpOk || !prefixOk {
                    traceLogger.trace(
                        "[MLX] reuseMiss count=\(countOk) fp=\(fpOk) prefix=\(prefixOk)" +
                        " history=\(existing.history.count) incoming=\(gateIncoming.count)" +
                        " fpHistory=\(existing.kvFingerprint ?? "-") fpIncoming=\(kvFingerprint ?? "-")"
                    )
                    observation.noteReuseMiss()
                }
            }
            if let existing,
               gateIncoming.count > existing.history.count,
               let mismatch = Self.firstPrefixMismatch(existing.history, of: gateIncoming) {
                let historyMessage = existing.history[mismatch]
                let incomingMessage = gateIncoming[mismatch]
                traceLogger.trace(
                    "[MLX] prefixMismatch index=\(mismatch) role=\(incomingMessage.role.rawValue)" +
                    " historyTool=\(historyMessage.tool != nil) incomingTool=\(incomingMessage.tool != nil)" +
                    " history=\(existing.history.count) incoming=\(incoming.count)"
                )
                traceLogger.trace(
                    Self.prefixDiffLine(
                        index: mismatch,
                        stored: historyMessage,
                        incoming: incomingMessage
                    )
                )
                observation.notePrefixMismatch()
            }
            if existing == nil,
                      AgentExecutionKey.isRequestScopedSession(executionKey.storageKey),
                      let adopted = adoptLiveSession(
                        incoming: incoming,
                        kvFingerprint: kvFingerprint,
                        thinkingDisabled: thinkingDisabled,
                        owner: executionKey,
                        ownerKey: mapKey,
                        requestId: requestId) {
                // Cross-request live session continuation: when the client carries a new
                // request-level sessionId each round and the transcript appends
                // incrementally, a compatible shard from another request within the same
                // process can be adopted — this round pays only the delta instead of a
                // repeated cold prefill. Compatibility criteria live entirely in
                // SessionAdoption (same agent scope, strict prefix, kv fingerprint,
                // thinking config, not in-flight, request-level shard only); any failure
                // falls to the cold path below. Placed after the pool query: the pool is
                // off by default and never decides product behaviour, and when it is
                // enabled its precedence is preserved rather than shadowed here.
                //
                // Claim completes the ownership transfer (inside adoptLiveSession's lock):
                // the shard is detached from the original request key and registered under
                // this round's mapKey; the execution identity is rebound to this round's
                // request. Thereafter write-back, in-flight marking and cancel eviction all
                // hit this key. An original request replaying a shorter transcript fails
                // `historyCount < incomingCount`, so it is not adopted and falls to the
                // cold path — the branch advanced here never writes back into the original
                // request's mapping.
                managed = adopted.session
                reusedSession = true
                adoptedForeignShard = true
                let fromTail = adopted.fromKey.split(separator: "#").first?
                    .split(separator: "-").last.map { String($0.suffix(6)) }
                    ?? String(adopted.fromKey.suffix(6))
                traceLogger.trace(
                    "[MLX] sessionAdopt key=\(executionKey.traceKey)" +
                    " from=\(fromTail) own=transfer" +
                    " history=\(adopted.session.history.count)" +
                    " incoming=\(incoming.count)" +
                    " delta=\(incoming.count - adopted.session.history.count)"
                )
                observation.noteSessionAdopt()
            } else {
                let history = Array(incoming.dropLast())
                let session = ChatSession(
                    container,
                    history: history,
                    generateParameters: params,
                    additionalContext: additionalContext,
                    tools: toolSpecs
                )
                managed = ManagedSession(
                    session: session,
                    history: history,
                    historyJSON: Array(messages.dropLast()),
                    kvFingerprint: kvFingerprint,
                    thinkingDisabled: thinkingDisabled
                )
                managed.executionKey = executionKey
                managed.inFlightRequestId = requestId
                reusedSession = false
                observation.noteColdRebuild()
                state.withLock { $0.sessions[mapKey] = managed }
                let baseMapKey = Self.baseSessionMapKey(
                    storageKey: executionKey.storageKey)
                if mapKey != baseMapKey {
                    // Display only the shard marker/fingerprint, never the
                    // encoded internal map-key body or the full storage key.
                    traceLogger.trace(
                        "[MLX] sessionClientSplit key=\(executionKey.traceKey)" +
                        "\(String(mapKey.dropFirst(baseMapKey.count)))" +
                        " note=system-prompt client shard"
                    )
                }
            }
        }

        return AcquiredGenerationSession(
            mapKey: mapKey,
            managed: managed,
            reusedSession: reusedSession,
            adoptedForeignShard: adoptedForeignShard,
            messages: messages,
            incoming: incoming,
            kvFingerprint: kvFingerprint,
            existing: existing.map {
                ExistingSessionSnapshot(history: $0.history, kvFingerprint: $0.kvFingerprint)
            })
    }

    /// Cross-request adoption of a live session shard. The criterion is a pure
    /// function (`SessionAdoption`, testably falsifiable); this function only takes a
    /// table snapshot, reconciles the prefix out of lock, and transfers atomically
    /// under lock.
    ///
    /// Adoption means ownership transfer, not a shared alias: within one critical
    /// section the shard is detached from the original request key, registered under
    /// `ownerKey`, and its execution identity rebound. At any moment only this turn
    /// holds the mutable session, and subsequent writes go only to this turn's
    /// mapping. The original key stops pointing at it, so a replay there (shorter
    /// history) misses the length criterion and goes cold.
    ///
    /// Adoption domain: one agent scope, request-scoped (`*-request:`) identities only.
    /// Two boundaries must not be crossed: requests from different agents must not
    /// borrow (isolation outranks the reuse benefit); real sessions with a stable
    /// sessionId must not borrow — that is cross-session sharing, which stays off.
    private func adoptLiveSession(
        incoming: [Chat.Message],
        kvFingerprint: String?,
        thinkingDisabled: Bool,
        owner: AgentExecutionKey,
        ownerKey: String,
        requestId: String
    ) -> (session: ManagedSession, fromKey: String)? {
        let table: [(
            key: String,
            entry: ManagedSession,
            history: [Chat.Message],
            kvFingerprint: String?,
            thinkingDisabled: Bool?,
            inFlightRequestId: String?,
            agentId: String?,
            lastActivity: Date,
            traceKey: String?
        )] = state.withLock { state in
            state.sessions.compactMap { key, entry in
                guard key != ownerKey else { return nil }
                guard AgentExecutionKey.isRequestScopedSession(
                    entry.executionKey?.storageKey ?? key
                ) else { return nil }
                return (
                    key: key,
                    entry: entry,
                    history: entry.history,
                    kvFingerprint: entry.kvFingerprint,
                    thinkingDisabled: entry.thinkingDisabled,
                    inFlightRequestId: entry.inFlightRequestId,
                    agentId: entry.executionKey?.agentId,
                    lastActivity: entry.lastActivity,
                    traceKey: entry.executionKey?.traceKey
                )
            }
        }
        guard !table.isEmpty else { return nil }
        // Prefix reconciliation runs outside the lock to avoid keeping the lock during O(history) comparisons.
        // During adoption, identity, in-flight state, and length are rechecked under the lock.
        // When serializeGeneration is true, no concurrent writer exists; the recheck is a defensive backstop.
        let request = SessionAdoption.Request(
            incomingCount: incoming.count,
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            agentId: owner.agentId
        )
        let candidates = table.map { item in
            // Run cheap metadata/length gates first. Only candidates whose first
            // rejection is .notStrictPrefix pay for the full transcript walk.
            let metadataCandidate = SessionAdoption.Candidate(
                key: item.key,
                historyCount: item.history.count,
                historyIsStrictPrefixOfIncoming: false,
                kvFingerprint: item.kvFingerprint,
                thinkingDisabled: item.thinkingDisabled,
                inFlightRequestId: item.inFlightRequestId,
                agentId: item.agentId,
                lastActivity: item.lastActivity
            )
            let isStrictPrefix = SessionAdoptionPrefixCheck.isStrictPrefixRequired(
                metadataCandidate, for: request
            ) {
                Self.isPrefix(item.history, of: incoming)
            }
            return SessionAdoption.Candidate(
                key: item.key,
                historyCount: item.history.count,
                historyIsStrictPrefixOfIncoming: isStrictPrefix,
                kvFingerprint: item.kvFingerprint,
                thinkingDisabled: item.thinkingDisabled,
                inFlightRequestId: item.inFlightRequestId,
                agentId: item.agentId,
                lastActivity: item.lastActivity
            )
        }
        // Diagnostic short names: candidate rejection reasons must match the session= label in the trace.
        let candidateLabels = Dictionary(
            uniqueKeysWithValues: table.map {
                ($0.key,
                 $0.traceKey ?? "shard-" + String($0.key.suffix(6)))
            })
        guard let chosen = SessionAdoption.choose(candidates, for: request),
              let record = table.first(where: { $0.key == chosen.key })
        else {
            // The verification must distinguish “not inspected” from “inspected but no qualified candidate”:
            // output candidate count and per-candidate rejection reasons (short tag and reason code only, no content).
            let eligible = SessionAdoption.eligibleCandidates(candidates, for: request).count
            let reasons = candidates.map { candidate in
                "\(candidateLabels[candidate.key] ?? "?"):"
                    + (SessionAdoption.eligibility(candidate, for: request).reason ?? "eligible")
            }.joined(separator: ",")
            traceLogger.trace(
                "[MLX] sessionAdoptMiss key=\(owner.traceKey)"
                    + " candidates=\(candidates.count) eligible=\(eligible)"
                    + " reasons=\(reasons)"
            )
            // A reason code says only WHICH candidate lost, never at which message
            // or in what way — and "notPrefix" is exactly the verdict that needs a
            // content-level diff (representation drift vs a genuinely different
            // transcript). Diagnostics only; nothing below changes a decision.
            if let divergence = table.lazy.compactMap({ item -> (Int, Chat.Message, Chat.Message)? in
                guard let index = Self.firstPrefixMismatch(item.history, of: incoming),
                      index < item.history.count, index < incoming.count
                else { return nil }
                return (index, item.history[index], incoming[index])
            }).first {
                traceLogger.trace(
                    Self.prefixDiffLine(
                        index: divergence.0, stored: divergence.1, incoming: divergence.2))
            }
            return nil
        }
        let claimed: ManagedSession? = state.withLock { state in
            guard let entry = state.sessions[chosen.key],
                  entry === record.entry,
                  entry.inFlightRequestId == nil,
                  entry.history.count < incoming.count,
                  // The owner key must be idle: this branch is taken when the key has no live session.
                  // This is a recheck under the lock after the table snapshot may have been altered by another writer that claimed the same key.
                  state.sessions[ownerKey] == nil else { return nil }
            // Ownership transfer: detach the original key, rebind the execution identity, register under the current key,
            // all within a single critical section. After this, the round is the sole owner and writer of the mutable session,
            // and it accepts in-flight marking and eviction cancellation under the round’s key.
            state.sessions.removeValue(forKey: chosen.key)
            entry.inFlightRequestId = requestId
            entry.executionKey = owner
            entry.lastActivity = Date()
            state.sessions[ownerKey] = entry
            return entry
        }
        guard let claimed else {
            traceLogger.trace(
                "[MLX] sessionAdoptClaimLost key=\(owner.traceKey)"
                    + " from=\(candidateLabels[chosen.key] ?? "?") note=state-changed"
            )
            return nil
        }
        return (claimed, chosen.key)
    }

    /// Cancel-round prefix evidence probe: read-only, no inference.
    ///
    /// `cachedTokenIds()` is the session ledger: upstream `ChatSession.record()` re-bases it to this prefix segment only
    /// when all conditions hold — cancelled + physical cache progress proven + that cache can be trimmed layer by layer
    /// + post-trim count equals retainedTokenCount; otherwise it is empty. `cacheStatus().processedTokenCount`
    /// is the physical cache’s real progress. When both are non-empty and equal, this representation has already
    /// been proven by upstream, and this layer must not erase it with `clear()`. A read failure records -1
    /// (which can never equal the ledger) ⇒ no evidence, proceed with existing eviction. On production models
    /// (30× GDN recursive layers), `isTrimmable` is false and the ledger has been cleared by upstream ⇒ returns 0,
    /// word-for-word identical to pre-change behavior.
    private func cancelledPrefixRetention(
        _ session: ChatSession
    ) async -> (ledgerTokens: Int, processedTokens: Int) {
        let ledgerTokens = await session.cachedTokenIds().count
        let processedTokens = (try? await session.cacheStatus())?.processedTokenCount ?? -1
        return (ledgerTokens, processedTokens)
    }

    /// Evict an interrupted live execution: remove every entry pointing to the same ManagedSession
    /// or ChatSession from the pool (aliases), then release KV with the canonical `clear()`. Removals perform
    /// identity confirmation under the lock; only successfully removed entries proceed to the clear phase.
    private func evictInterruptedExecution(
        managed: ManagedSession,
        marker: String,
        sessionLabel: String
    ) async {
        let removedKeys: [String] = state.withLock { state in
            let matches = state.sessions.filter { _, entry in
                entry === managed || entry.session === managed.session
            }.map { $0.key }
            for key in matches { state.sessions.removeValue(forKey: key) }
            return matches
        }
        guard !removedKeys.isEmpty else { return }
        await managed.session.clear()
        traceLogger.trace(
            "[MLX] \(marker) session=\(sessionLabel)" +
            " history=\(managed.history.count)" +
            " aliases=\(removedKeys.count)" +
            " keys=" + removedKeys.map { String($0.suffix(6)) }.joined(separator: ",")
        )
    }

    /// P1 session LRU (count dimension) + P2 Admission (memory dimension): when count is over limit or under swap
    /// pressure, the least recently used sessions first have their KV released by the canonical `clear()`
    /// (outside the lock), then their buffers are reclaimed. The memory dimension pushes the sum of warm session
    /// KV tokens back under warmTokenBudget — parallel sessions pushing prefill into the swap ramp is a direct
    /// multiplier for the “rebuild × timeout” loop. A swap read of nil (unknown) does not trigger the memory dimension:
    /// unknown must not masquerade as pressure.
    @discardableResult
    private func evictSessionsIfNeeded(keeping currentKey: String) async -> SessionEvictionReport {
        // Only snapshots are taken inside the lock; token counting runs outside the lock. Between the snapshot
        // and removal, the dictionary may be mutated by deleteSessionBranch (which does not go through the gate),
        // so final removals perform identity confirmation under the lock
        // (see the atomic removal section below).
        let snapshot: [(key: String, session: ChatSession, inFlight: Bool, protected: Bool)] = state.withLock { state in
            // Active protection: see SessionEvictionSelection.activeProtectedKey. When over limit, first evict other
            // idle sessions; soft-tolerate when there is nothing else to evict, never self-evict.
            let activeKey = SessionEvictionSelection.activeProtectedKey(
                state.sessions.map { (key: $0.key, lastActivity: $0.value.lastActivity) },
                keeping: currentKey)
            return state.sessions
                .filter { $0.key != currentKey }
                .sorted { $0.value.lastActivity < $1.value.lastActivity }
                .map {
                    (key: $0.key, session: $0.value.session,
                     inFlight: $0.value.inFlightRequestId != nil,
                     protected: $0.key == activeKey)
                }
        }
        let totalCount = state.withLock { $0.sessions.count }
        let currentSession = state.withLock { $0.sessions[currentKey]?.session }
        let swap = RuntimeTuning.swapUsedBytes()
        let swapPressure = (swap ?? 0) > RuntimeTuning.swapPressureThresholdBytes

        let currentTokens = await sessionTokens(currentSession)
        var lru: [(key: String, session: ChatSession, tokens: Int, inFlight: Bool, protected: Bool)] = []
        lru.reserveCapacity(snapshot.count)
        for candidate in snapshot {
            lru.append((
                candidate.key, candidate.session,
                await sessionTokens(candidate.session), candidate.inFlight,
                candidate.protected
            ))
        }
        var warmTokens = currentTokens + lru.reduce(0) { $0 + $1.tokens }

        var victims: [(key: String, session: ChatSession, tokens: Int)] = []
        // Count dimension (P1 original semantics): the overflow beyond sessionLimit.
        var overflow = max(0, totalCount - RuntimeTuning.sessionLimit)
        while overflow > 0,
              let candidate = SessionEvictionSelection.takeNextUnprotected(
                &lru, isInFlight: { $0.inFlight || $0.protected }) {
            overflow -= 1
            warmTokens -= candidate.tokens
            victims.append((candidate.key, candidate.session, candidate.tokens))
        }
        // Memory dimension (P2): under swap pressure, push the sum of warm tokens back under the budget.
        if swapPressure {
            while warmTokens > RuntimeTuning.warmTokenBudget,
                  let candidate = SessionEvictionSelection.takeNextUnprotected(
                    &lru, isInFlight: { $0.inFlight || $0.protected }) {
                warmTokens -= candidate.tokens
                victims.append((candidate.key, candidate.session, candidate.tokens))
            }
            // Soft-tolerance trace: protected session remains in pool while budget is still exceeded — this is by design
            // (first-pass calculation does not evict), not an eviction failure. Capacity leverage belongs to KV quantization
            // (P3); do not adjust the budget.
            if warmTokens > RuntimeTuning.warmTokenBudget,
               let active = lru.first(where: { $0.protected }) {
                traceLogger.trace(
                    "[MLX] evictProtectActive key=\(String(active.key.suffix(6)))" +
                    " tokens=\(active.tokens)" +
                    " overBudget=\(warmTokens - RuntimeTuning.warmTokenBudget)" +
                    " note=most-recent-other-session soft-tolerated"
                )
            }
        }
        // Residency byte dimension, not gated by swap: when cross-request adoption makes live session reuse
        // the norm, warm sessions must have a physical upper bound. Bound = model geometry × the two existing budgets
        // (sessionLimit copies of fixed state + warmTokenBudget tokens), introducing no new constant. Selection of
        // in-flight isolation + LRU is determined by ResidencyGovernor (proven in tests); the current shard is protected
        // by keeping and not included in the residents input. When residency is nil (geometry unavailable),
        // the entire dimension is disabled: unknown must not masquerade as pressure.
        var warmBytes = 0
        var ceilingBytes = 0
        var residencyFired = false
        if let residency {
            ceilingBytes = LiveSessionResidency.byteBudget(residency: residency)
            let residents = lru.map {
                ResidencyGovernor.Resident(
                    key: $0.key,
                    bytes: residency.estimatedBytes(processedTokens: $0.tokens),
                    isInFlight: $0.inFlight || $0.protected
                )
            }
            let plan = ResidencyGovernor.evictionPlan(
                residents,
                protectedBytes: residency.estimatedBytes(processedTokens: currentTokens),
                ceiling: ceilingBytes
            )
            warmBytes = plan.warmBytesAfter
            residencyFired = plan.fired
            if plan.fired {
                let victimKeys = Set(plan.victims)
                var kept: [(key: String, session: ChatSession, tokens: Int, inFlight: Bool, protected: Bool)] = []
                kept.reserveCapacity(lru.count)
                for candidate in lru {
                    if victimKeys.contains(candidate.key) {
                        warmTokens -= candidate.tokens
                        victims.append((candidate.key, candidate.session, candidate.tokens))
                    } else {
                        kept.append(candidate)
                    }
                }
                lru = kept
            }
        }

        // Memory-pool prefixes are optional cancelled-turn accelerators, not live
        // session state. Release them as soon as measured memory pressure is
        // present, before deciding whether any live session can be evicted.
        // This keeps the two independent residency pools from competing for
        // memory while preserving ordinary no-pressure cache reuse.
        let pressureReason = SessionEvictionCacheReclaim.pressureReason(
            swapPressure: swapPressure,
            residencyPressure: residencyFired
        )
        if let pressureReason {
            _ = PrefixMemoryPool.shared.purge(reason: pressureReason)
        }
        let purgeGlobalCache = pressureReason != nil

        var report = SessionEvictionReport()
        report.warmSessions = 1 + lru.count
        report.warmTokens = warmTokens
        report.warmBytes = warmBytes
        report.byteBudget = ceilingBytes
        // Residency curve: one line of pure telemetry per round, with no behaviour change. The metric is
        // geometry-estimated bytes; physical footprint lives elsewhere ([MEM] line and test-side footprint sampling) —
        // budget estimation precision does not imply an RSS/MLX hard limit at the same byte count. When geometry
        // cannot be parsed, record -1 (NOT_INSTRUMENTED); do not pass 0 as a fake metric.
        traceLogger.traceVerbose(
            "[MLX] residencyLedger sessions=\(report.warmSessions)"
                + " warmTokens=\(report.warmTokens)"
                + " ledgerBytes=\(residency == nil ? -1 : report.warmBytes)"
                + " ceilingBytes=\(residency == nil ? -1 : report.byteBudget)"
                + " plannedEvictions=\(victims.count)"
        )
        guard !victims.isEmpty else {
            if purgeGlobalCache {
                Memory.clearCache()
                malloc_zone_pressure_relief(nil, 0)
            }
            return report
        }

        // Atomic removal: under the lock, confirm identity for each entry (?.session === victim.session) before
        // removing from the pool; only successfully removed entries are allowed to proceed to the clear() phase.
        // Between the snapshot and removal, the dictionary may be mutated by deleteSessionBranch —
        // clearing without removal would leave a session with emptied KV in the pool for reuse, and the count dimension
        // would repeatedly select the same victims on every request, causing clear-thrashing.
        var removed: [(key: String, session: ChatSession, tokens: Int)] = []
        var skippedReplaced = 0
        var skippedInFlight = 0
        var skippedInFlightTokens = 0
        state.withLock { state in
            for victim in victims {
                guard let live = state.sessions[victim.key], live.session === victim.session else {
                    skippedReplaced += 1
                    continue
                }
                // Snapshot eligibility is advisory. A request may claim this session
                // while token counts / residency are being planned, so re-check the
                // live marker in the same critical section as removal.
                guard SessionEvictionSelection.isEvictable(
                    inFlightRequestId: live.inFlightRequestId) else {
                    skippedInFlight += 1
                    skippedInFlightTokens += victim.tokens
                    continue
                }
                state.sessions.removeValue(forKey: victim.key)
                removed.append(victim)
            }
        }
        if skippedReplaced > 0 {
            traceLogger.trace(
                "[MLX] evictSkipReplaced n=\(skippedReplaced)" +
                " (session replaced concurrently)"
            )
        }
        if skippedInFlight > 0 {
            traceLogger.trace(
                "[MLX] evictSkipInFlight n=\(skippedInFlight)" +
                " tokens=\(skippedInFlightTokens) note=claimed-after-snapshot"
            )
        }
        guard !removed.isEmpty else {
            report.warmSessions = state.withLock { $0.sessions.count }
            report.warmTokens = warmTokens + skippedInFlightTokens
            if purgeGlobalCache {
                Memory.clearCache()
                malloc_zone_pressure_relief(nil, 0)
            }
            return report
        }

        let freedTokens = removed.reduce(0) { $0 + $1.tokens }
        for (_, session, _) in removed { await session.clear() }

        // Clearing the individual victim sessions is always required. The
        // global MLX buffer cache is different: flushing it after count-only
        // eviction discards reusable allocations needed by every surviving
        // session and can turn an ordinary LRU event into a cold allocation
        // penalty. Reclaim the global cache only when swap or the residency
        // budget says the process is actually under memory pressure.
        if purgeGlobalCache {
            Memory.clearCache()
            malloc_zone_pressure_relief(nil, 0)
        } else {
            traceLogger.trace(
                "[MLX] evictionCacheRetained reason=count_only evicted=\(removed.count)"
            )
        }
        report.evicted = removed.count
        report.evictedTokens = freedTokens
        report.warmSessions = state.withLock { $0.sessions.count }
        // Token sum is a governance estimate, not a bound: sessions that fail
        // identity confirmation (already replaced) are not counted, and their
        // replacements' tokens were not in the snapshot.
        // warmTokens already subtracts every planned victim. Add back only same-object
        // victims retained because a request claimed them after the snapshot; do not
        // subtract actually freed tokens a second time.
        report.warmTokens = warmTokens + skippedInFlightTokens
        if let residency {
            // Victims that failed identity confirmation remain in the pool; their bytes must be added back to the residency total.
            let removedKeys = Set(removed.map { $0.key })
            let stillResident = victims
                .filter { !removedKeys.contains($0.key) }
                .reduce(0) { $0 + residency.estimatedBytes(processedTokens: $1.tokens) }
            report.warmBytes = warmBytes + stillResident
            report.evictedBytes = removed.reduce(0) {
                $0 + residency.estimatedBytes(processedTokens: $1.tokens)
            }
        }
        if residencyFired, let residency {
            traceLogger.trace(
                "[MLX] residencyCeiling evicted=\(removed.count)" +
                " freedBytes=\(report.evictedBytes)" +
                " warmBytesNow=\(report.warmBytes)" +
                " ceilingBytes=\(report.byteBudget)" +
                " overCeiling=\(max(0, report.warmBytes - report.byteBudget))" +
                " bytesPerToken=\(residency.bytesPerToken)" +
                " fixedPerSession=\(residency.fixedBytesPerSession)"
            )
            observation.noteResidencyEviction(removed.count)
        }
        traceLogger.trace(
            "[MEM] session LRU evicted=\(removed.count)" +
            " keys=" + removed.map { String($0.key.suffix(6)) }.joined(separator: ",") +
            " limit=\(RuntimeTuning.sessionLimit) budget=\(RuntimeTuning.warmTokenBudget)" +
            " freedTokens=\(freedTokens) warmTokensNow=\(report.warmTokens)" +
            " overBudget=\(max(0, report.warmTokens - RuntimeTuning.warmTokenBudget))" +
            " warmBytesNow=\(report.warmBytes) ceilingBytes=\(report.byteBudget)" +
            " freedBytes=\(report.evictedBytes)" +
            " swap=" + (swap.map { String(format: "%.1fGB", Double($0) / Double(RuntimeTuning.gibibyte)) } ?? "n/a")
        )
        logMemory("afterEvict")
        return report
    }

    /// Canonical session ledger token count; when there is no session or the read fails, record 0 — the budget
    /// is a governance estimate; do not abandon an entire eviction round due to a single read failure.
    private func sessionTokens(_ session: ChatSession?) async -> Int {
        guard let session else { return 0 }
        return await session.cacheProgress()?.main ?? 0
    }

    /// P1 Unified Memory telemetry: MLX counters + footprint + swap.
    private nonisolated func logMemory(_ phase: String) {
        let active = max(0, Memory.activeMemory)
        let cache = max(0, Memory.cacheMemory)
        let peak = max(0, Memory.peakMemory)
        let line = RuntimeTuning.memorySnapshotLine(
            activeBytes: active,
            cacheBytes: cache,
            peakBytes: peak
        )
        traceLogger.trace("[MEM] \(phase) " + line)
    }

    public func cancelGeneration(requestId: String) {
        state.withLock { $0.activeRequestTasks[requestId] }?.cancel()
        traceLogger.trace("[CANCEL] r=\(requestId)")
    }

}

/// MLX reports errors through a process-wide handler whose default body is
/// `fatalError`. Every path that evaluates MLX work runs inside this scope, so
/// a device or kernel fault surfaces as a Swift error the turn can fail on
/// instead of terminating the app: a Metal library that
/// failed to build killed the process mid-prefill and the client saw no error
/// at all).
///
/// The scope is a task-local stack: nested work created inside it inherits the
/// handler, work already running outside it does not.
enum MLXErrorBoundary {
    static func run<T>(_ body: () async throws -> T) async throws -> T {
        try await MLX.withError { (_: MLX.ErrorBox) async throws -> T in
            try await body()
        }
    }
}
