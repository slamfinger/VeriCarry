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
import VeriCarry2Experimental
import VeriCarryRuntimeContract

extension NativeMLX {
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

    func ensureLoaded() async throws {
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

}
