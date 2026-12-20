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
    struct SessionEvictionReport {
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
    let residency: LiveSessionResidency?
    let lifecycleGate = RuntimeLifecycleGate()
    let gateHolder = Mutex(SessionGenerationGate())
    /// Execution lineage log bounded to 128 entries; records queries only and does
    /// not influence decisions.
    let lineage = ExecutionLineage()
    /// Read-only observability recorder. It never participates in
    /// cache-hit decisions or the inference lifecycle — each hook is a single
    /// increment beside an existing trace/engine value. See NativeMLXObservation.
    public let observation = NativeMLXObservation()
    let traceLogger = RuntimeTraceLogger.shared
    let toolGovernance = ToolGovernance { line in
        RuntimeTraceLogger.shared.trace(line)
    }
    let cloudAPIRoutes: CloudAPIRouteRegistry
    /// False when the process-lifetime gateway owns the only listener: the
    /// engine builds its backend but never binds a port, so a model switch
    /// cannot cancel a live cloud stream.
    let servesHTTP: Bool
    /// Budget identity (model + tokenizer content fingerprint + template format)
    /// cached once per model path. The tokenizer fingerprint is a content hash of
    /// tokenizer files; recomputing per request would turn the gate itself into a
    /// new overhead source.
    let budgetIdentityCache =
        Locked<(path: String, model: String, tokenizer: String)?>(nil)
    /// Idle-unload clock. Owned by the engine, started with the model and
    /// cancelled when it stops; nothing outside may drive `suspendIfIdle`.
    let idleTicker = Locked<Task<Void, Never>?>(nil)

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
    nonisolated static func contextSafetyBudget(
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
    nonisolated static func contentTokenDemand(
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
    nonisolated static func contentByteDemand(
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
    nonisolated static func tracePromptComposition(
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

    /// Stage: Cancelled Generation Finalization.
    ///
    /// Cancellation never commits history. This stage records the budget
    /// observation for the partial prefill, captures a provable prefix before
    /// eviction, and applies the CancelEviction decision. The caller throws
    /// CancellationError after it returns.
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
