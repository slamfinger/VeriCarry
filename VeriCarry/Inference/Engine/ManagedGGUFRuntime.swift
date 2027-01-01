import Foundation
import VeriCarryRuntimeContract
import Synchronization
import VeriCarry2Experimental

/// llama.cpp as a managed backend.
///
/// The engine runs as a child process on a loopback-only internal port; the
/// client-facing listener is the product `HTTPServer`. Every GGUF turn
/// therefore passes the same ES/IS, answer-reuse and admission path as an
/// in-process MLX turn instead of reaching the engine directly.
final class ManagedGGUFRuntime: Runtime, @unchecked Sendable {
    /// MONITOR ONLY: classifies /slots samples into structured progress states —
    /// progressing / observing_no_progress / candidate_stall / baseline_reset /
    /// unobservable / phase_transition_or_unknown. It never restarts, never
    /// terminates a task and never touches the busy-protection policy; a
    /// candidate stall is labelled evidence only, and the window is a label
    /// threshold (default 30s), not a production restart threshold.
    let progressMonitor = SlotProgressMonitor.productionDefault()

    private struct State: @unchecked Sendable {
        var engine: ProcessRuntime?
        var server: HTTPServer?
        var client: GGUFEngineClient?
        var enginePort: Int?
        var running = false
    }

    private let config: ModelConfig
    private let backendConfig: BackendConfig
    private let cloudAPIRoutes: CloudAPIRouteRegistry
    /// False when the process-lifetime gateway owns the only listener.
    private let servesHTTP: Bool
    private let state = Mutex(State())

    /// start/stop as one transaction. The state Mutex guards fields only; a stop
    /// that lands between the engine's start and the state publication used to
    /// be overwritten by the start's tail, leaving a stopped engine running.
    private let lifecycleLock = AsyncLock()

    /// Backend view for the process-lifetime gateway: the same handler set this
    /// runtime would have served on its own listener, minus the listener.
    var gatewayBackend: HTTPServer.Backend? {
        state.withLock { $0.server?.backendSnapshot }
    }

    var isRunning: Bool { state.withLock { $0.running } }
    var isGenerating: Bool {
        state.withLock { $0.client?.activeRequestCount ?? 0 > 0 }
            || cloudAPIRoutes.activeRequestCount > 0
    }
    var isInProcess: Bool { false }
    /// The loopback port the engine was started on, kept only so slot probes
    /// can reach the engine directly instead of the product listener.
    var enginePort: Int? { state.withLock { $0.enginePort } }

    init(
        config: ModelConfig,
        backendConfig: BackendConfig,
        cloudAPIRoutes: CloudAPIRouteRegistry = CloudAPIRouteRegistry(),
        servesHTTP: Bool = true
    ) {
        self.config = config
        self.backendConfig = backendConfig
        self.cloudAPIRoutes = cloudAPIRoutes
        self.servesHTTP = servesHTTP
    }

    func start(_ info: ModelInfo, port: Int) async throws {
        await lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        let node = await MainActor.run {
            InferenceNodeConfiguration.shared.snapshot()
        }
        var reservedPorts: Set<Int> = [port, node.port, node.listenerPort]
        if let compatibilityPort = node.localCompatibilityPort {
            reservedPorts.insert(compatibilityPort)
        }
        guard let enginePort = Self.freeLoopbackPort(excluding: reservedPorts) else {
            throw ServiceError.backendNotAvailable("无法为 llama.cpp 分配不冲突的内部端口")
        }
        let slots = Self.engineSlots()
        let launchArgs = Self.pinningLoopbackHost(
            backendConfig.args(info, config, enginePort))
        let engine = ProcessRuntime(
            config: backendConfig,
            launchArgs: launchArgs,
            log: { message, level in Service.log(message, level: level.serviceLevel) },
            recordLaunch: { path, resolver, args in
                EngineIdentityLedger.record(
                    reason: EngineIdentityLedger.Reason.launch,
                    executablePath: path,
                    resolver: resolver,
                    engineID: "llama.cpp",
                    launchArgs: args)
            })
        let alias = modelName(from: info.path)

        Service.log(
            "🧩 llama.cpp 受管入口: public=\(port) engine=127.0.0.1:\(enginePort) parallel=\(slots)")

        try await engine.start(info, port: enginePort)

        do {
            let client = GGUFEngineClient(
                endpoint: .init(
                    baseURL: URL(string: "http://127.0.0.1:\(enginePort)")!,
                    model: alias))
            // The checkpoint's content digest now decides the producer identity
            // for the whole session, and every later admission, settlement and
            // consumption resolves the same value. Resolve it here, off the
            // cooperative pool: hashing is once per file stamp, but "once" is a
            // multi-GB read and must not happen inside a request.
            // One resolution, two renderings: see `ProducerIdentity.identities`.
            let seeds = await Task.detached(priority: .userInitiated) {
                ProducerIdentity.identities(fromPath: info.path)
            }.value
            let producer = InformationTurnProducer(
                modelIdentity: seeds.model, identity: seeds.producer)
            let admissionLimit = max(RuntimeTuning.requestConcurrencyLevel, slots)
            let baseConfig = config

            // The registry is independently thread-safe. Capture it directly
            // so HTTP callbacks do not retain the Runtime instance.
            let cloudRoutes = cloudAPIRoutes
            let server = await MainActor.run {
                HTTPServer(
                    port: port,
                    modelId: alias,
                    bindHost: node.bindHost,
                    bonjourEnabled: node.bonjourEnabled,
                    generateHandler: { requestId, _, _, _, messages, tools, requestConfig, onChunk, onToolCall, onReasoning in
                        // GGUF must mark RUNNING here, or a saturating request ends
                        // with `finish(from: QUEUED)`: no in-flight marker, and real
                        // occupancy disagrees with LC state. MLX sets it after the
                        // generation gate; GGUF holds the same admitted window, so
                        // the semantics match. A failed conversion does not block
                        // generation: client.cancel closes a cancelled request, and
                        // repeat calls are ignored. NativeMLX: one local slot; a
                        // hard-coded local name does not pick weights — VeriCarry does.
                        if let requestedModelID = requestConfig.requestedModelID,
                           cloudRoutes.contains(modelID: requestedModelID) {
                            return try await cloudRoutes.generate(
                                requestId: requestId,
                                modelID: requestedModelID,
                                messages: messages,
                                tools: tools,
                                config: requestConfig,
                                onChunk: onChunk,
                                onToolCall: onToolCall,
                                onReasoning: onReasoning)
                        }
                        _ = try? await RuntimeLifecycleCoordinator.shared.transition(
                            requestID: requestId,
                            to: .running)
                        RuntimeStateReporter.shared.beginLocalInference(requestId)
                        defer { RuntimeStateReporter.shared.endLocalInference(requestId) }
                        return try await client.generate(
                            requestId: requestId,
                            messages: messages,
                            tools: tools,
                            config: requestConfig,
                            onChunk: onChunk,
                            onToolCall: onToolCall,
                            onReasoning: onReasoning)
                    },
                    // The llama.cpp process holds no per-session KV snapshot;
                    // an honest refusal beats fabricated branch metadata.
                    forkBranchHandler: { _, _, _, _ in
                        throw RuntError.generationFailed("GGUF 后端不提供分支快照")
                    },
                    deleteBranchHandler: { _, _, _, _ in
                        throw RuntError.generationFailed("GGUF 后端不提供分支快照")
                    },
                    listBranchesHandler: { _, _ in [] },
                    checkHealthHandler: { [weak engine] in
                        await engine?.checkHealth() ?? false
                    },
                    additionalModelEntriesProvider: {
                        cloudRoutes.modelEntries
                    },
                    cancelGenerationHandler: { requestId in
                        cloudRoutes.cancel(requestId: requestId)
                        client.cancel(requestId: requestId)
                    },
                    baseConfigProvider: { baseConfig },
                    informationTurnProducer: { producer },
                    requestAdmission: RequestAdmissionScheduler(limit: admissionLimit)
                )
            }
            if servesHTTP {
                try LOCALBHostRuntime.applyDefault(
                    to: server,
                    bindHost: node.bindHost,
                    hostDirectory: nil,
                    plaintextCompatibilityPort: node.localCompatibilityPort
                )
                try await server.startAndWaitUntilReady()
            }

            state.withLock {
                $0.engine = engine
                $0.server = server
                $0.client = client
                $0.enginePort = enginePort
                $0.running = true
            }
        } catch {
            await engine.stop()
            throw error
        }
    }

    func stop() async {
        await lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        let (server, client, engine) = state.withLock {
            current -> (HTTPServer?, GGUFEngineClient?, ProcessRuntime?) in
            let snapshot = (current.server, current.client, current.engine)
            current.server = nil
            current.client = nil
            current.engine = nil
            current.enginePort = nil
            current.running = false
            return snapshot
        }
        let cancelled = client?.shutdown() ?? []
        // Cloud routes belong to the process-lifetime gateway; unloading this
        // engine must not cancel them.
        if let server {
            server.stop()
        }
        await engine?.stop()
        // Wait for the cancelled generations' finalizers to run, then record
        // what is still pending: those calls can no longer receive a late
        // client result, like the MLX lifecycle. The wait is bounded so a task
        // that never observes cancellation cannot hold the lifecycle lock for
        // the request timeout. Only a completed drain is safe to report from:
        // a task that outlived the deadline is still pending, so marking its
        // in-flight calls orphaned would call a call that can still finish an
        // orphan — the scan is skipped rather than misreported.
        if await Self.drainCancelled(cancelled) {
            client?.reportOrphans()
        }
    }

    /// Upper bound on how long `stop()` waits for cancelled generations to
    /// unwind. `shutdown()` cancels every task and invalidates the session, so
    /// the drain normally finishes at once; the deadline only covers a task
    /// that cannot be interrupted promptly (connection setup, DNS, a socket
    /// read that never reaches its checkpoint).
    static let cancelledDrainTimeoutSeconds: TimeInterval = 5

    /// Waits for every cancelled task's finalizer, or the deadline, whichever
    /// comes first. `Task.result` does not observe cancellation of the awaiting
    /// task, so the deadline races the completion signal instead of relying on
    /// a structured task group (which would still await the stuck child when
    /// leaving the group). Returns true when every cancelled task unwound
    /// before the deadline, false when at least one is still pending.
    @discardableResult
    private static func drainCancelled(
        _ cancelled: [Task<GenerationResult, Error>]
    ) async -> Bool {
        guard !cancelled.isEmpty else { return true }
        let gate = DrainGate()
        let pending = Locked(cancelled.count)
        for task in cancelled {
            Task.detached(priority: .utility) {
                _ = await task.result
                let remaining = pending.mutateReturning { count -> Int in
                    count -= 1
                    return count
                }
                if remaining == 0 {
                    gate.finish()
                }
            }
        }
        let deadline = Task.detached(priority: .utility) {
            try? await Task.sleep(
                nanoseconds: UInt64(Self.cancelledDrainTimeoutSeconds * 1_000_000_000))
            gate.finish()
        }
        await gate.wait()
        deadline.cancel()
        return pending.value == 0
    }

    func checkHealth() async -> Bool {
        let engine = state.withLock { $0.engine }
        guard let engine else { return false }
        return await engine.checkHealth()
    }

    private static func engineSlots() -> Int {
        let raw = ProcessInfo.processInfo.environment["VERICARRY_LLAMA_PARALLEL"] ?? "1"
        return max(1, min(4, Int(raw) ?? 1))
    }

    /// The launch args builder derives `--host` from the *public* node config,
    /// which may be 0.0.0.0 in LAN mode. The engine is now an internal detail
    /// behind the product listener and has no auth of its own, so it must never
    /// listen beyond loopback.
    static func pinningLoopbackHost(_ args: [String]) -> [String] {
        var args = args
        if let index = args.firstIndex(of: "--host"), index + 1 < args.count {
            args[index + 1] = "127.0.0.1"
        }
        return args
    }

    /// A kernel-selected loopback port that does not collide with any
    /// product-facing or local-compatibility listener. The socket is closed
    /// before llama.cpp binds it, so this remains a reservation by convention,
    /// not an inter-process lock.
    static func freeLoopbackPort(
        excluding reservedPorts: Set<Int> = [],
        candidateProvider: () -> Int? = { nextLoopbackPort() }
    ) -> Int? {
        // Port zero asks the kernel for an ephemeral port. Retry if that
        // ephemeral choice happens to equal a reserved product listener port.
        for _ in 0..<16 {
            guard let candidate = candidateProvider() else { return nil }
            if !reservedPorts.contains(candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func nextLoopbackPort() -> Int? {
        guard let descriptor = try? PlatformSockets.listen(port: 0) else { return nil }
        defer { PlatformSockets.close(descriptor) }
        return PlatformSockets.port(of: descriptor).map(Int.init)
    }
}

/// First-wins completion shared between the cancelled-generation drain and its
/// deadline: the runtime can stop waiting without cancelling the `Task.result`
/// awaits, which do not observe cancellation.
private final class DrainGate: @unchecked Sendable {
    private let state = Mutex<(waiters: [CheckedContinuation<Void, Never>], finished: Bool)>(
        ([], false))

    func finish() {
        let waiting = state.withLock {
            state -> [CheckedContinuation<Void, Never>] in
            guard !state.finished else { return [] }
            state.finished = true
            let waiters = state.waiters
            state.waiters = []
            return waiters
        }
        for waiter in waiting {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let finished = state.withLock { state -> Bool in
                guard !state.finished else { return true }
                state.waiters.append(continuation)
                return false
            }
            if finished {
                continuation.resume()
            }
        }
    }
}
