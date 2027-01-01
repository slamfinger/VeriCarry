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
            // Same effective-max-tokens rule as the MLX decode path below:
            // a missing or non-positive request value falls back to the model
            // configuration, and the decode loop needs a positive bound.
            let requested = config.maxTokens > 0 ? config.maxTokens : baseConfig.maxTokens
            return try await oversized.handleGenerate(
                messages: messages, maxTokens: max(1, requested), onChunk: onChunk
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

    func generateUsingChatSession(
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

        // Stage: Prefill Preparation. Cache/prefill measurement, prefill trace,
        // B5 diagnostics and prompt-digest backfill touch no session state; they
        // yield the parameters and measurements the rest of the turn consumes.
        let prefill = await prepareGenerationPrefill(
            GenerationPrefillInput(
                container: container,
                requestId: requestId,
                executionKey: executionKey,
                messages: messages,
                tools: tools,
                incoming: incoming,
                params: params,
                managed: managed,
                reusedSession: reusedSession,
                adoptedForeignShard: adoptedForeignShard,
                thinkingDisabled: thinkingDisabled,
                existing: existing,
                kvFingerprint: kvFingerprint,
                toolSpecs: toolSpecs,
                currentToolSchemaFingerprint: currentToolSchemaFingerprint,
                additionalContext: additionalContext,
                diagnosticSourceMessages: diagnosticSourceMessages))
        params = prefill.params
        let newMessageStart = prefill.newMessageStart
        let cacheTokensBefore = prefill.cacheTokensBefore
        let incomingBytes = prefill.incomingBytes
        diagnosticReachedB5 = prefill.reachedB5

        managed.session.generateParameters = params
        managed.session.tools = toolSpecs
        managed.session.additionalContext = additionalContext

        observeGenerationToolResults(
            messages: messages, newMessageStart: newMessageStart, requestId: requestId)

        let streamStart = beginGenerationStreamAttempt(
            mapKey: mapKey,
            managed: managed,
            executionKey: executionKey,
            currentToolSchemaFingerprint: currentToolSchemaFingerprint)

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

    // MARK: - Stage: Prefill Preparation

    /// Inputs for the prefill estimation/diagnostics stage. Values snapshot the
    /// state already resolved by admission, acquisition and claim; the helper
    /// neither commits nor mutates the live session.
    private struct GenerationPrefillInput {
        let container: ModelContainer
        let requestId: String
        let executionKey: AgentExecutionKey
        let messages: [JSONValue]
        let tools: [JSONValue]?
        let incoming: [Chat.Message]
        let params: GenerateParameters
        let managed: ManagedSession
        let reusedSession: Bool
        let adoptedForeignShard: Bool
        let thinkingDisabled: Bool
        let existing: ExistingSessionSnapshot?
        let kvFingerprint: String?
        let toolSpecs: [ToolSpec]?
        let currentToolSchemaFingerprint: String
        let additionalContext: [String: any Sendable]?
        let diagnosticSourceMessages: [JSONValue]?
    }

    private struct GenerationPrefillPreparation {
        /// GenerateParameters is a value type; the prefill step size set here
        /// must reach the session with the rest of the admitted parameters.
        let params: GenerateParameters
        let newMessageStart: Int
        let cacheTokensBefore: Int?
        let incomingBytes: Int
        /// Whether the B5 normalized-diagnostics stage ran for this request.
        let reachedB5: Bool
    }

    /// Stage: Prefill Preparation.
    ///
    /// Computes the delta start and cache-token reading, estimates incoming and
    /// prefill token demand, sets the prefill step size, emits the prefill and
    /// prompt-composition traces, records B5 normalized diagnostics when enabled
    /// and backfills the request prompt digest when the probe did not. Statement
    /// order and trace emission match the former inline block exactly.
    private func prepareGenerationPrefill(
        _ input: GenerationPrefillInput
    ) async -> GenerationPrefillPreparation {
        let container = input.container
        let requestId = input.requestId
        let executionKey = input.executionKey
        let messages = input.messages
        let tools = input.tools
        let incoming = input.incoming
        let managed = input.managed
        let reusedSession = input.reusedSession
        let adoptedForeignShard = input.adoptedForeignShard
        let thinkingDisabled = input.thinkingDisabled
        let existing = input.existing
        let kvFingerprint = input.kvFingerprint
        let toolSpecs = input.toolSpecs
        let currentToolSchemaFingerprint = input.currentToolSchemaFingerprint
        let additionalContext = input.additionalContext
        let diagnosticSourceMessages = input.diagnosticSourceMessages
        var params = input.params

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
        var reachedB5 = false
        if MessageSignatureDiagnostics.enabled,
           MessageSignatureDiagnostics.isCurrentChatRequest(requestId) {
            reachedB5 = true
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

        return GenerationPrefillPreparation(
            params: params,
            newMessageStart: newMessageStart,
            cacheTokensBefore: cacheTokensBefore,
            incomingBytes: incomingBytes,
            reachedB5: reachedB5)
    }

    /// function_call_output ingestion for the new messages of this turn.
    ///
    /// Only new tool messages from the current turn are observed. Historical
    /// results were already observed on first arrival; replaying them would
    /// flood the trace with unknown_tc noise. New messages matching a dispatched
    /// invocation become TOOL_RESULT (observed external execution result);
    /// misses, duplicates, or invalid states become anomaly (never fake success).
    private func observeGenerationToolResults(
        messages: [JSONValue], newMessageStart: Int, requestId: String
    ) {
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
    }

    /// Stage: Stream Entry.
    ///
    /// Captures the stream start timestamp, hands the adopted memory-prefix
    /// identity to the prefix pool, then invalidates the prior tool-schema proof
    /// on the claimed live session before the stream can mutate the vendor KV.
    /// Cancellation/error paths may retain a proven prefix, but must never leave
    /// the old schema identity on it.
    private func beginGenerationStreamAttempt(
        mapKey: String,
        managed: ManagedSession,
        executionKey: AgentExecutionKey,
        currentToolSchemaFingerprint: String
    ) -> Date {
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
        return streamStart
    }

    /// When memory is tight, return idle memory this process holds; when not, do nothing,
    /// leaving buffers for next turn's reuse. Decision based on footprint, not "looks big":
    /// the model itself occupies 20 GB; only when footprint exceeds 3/5 of physical memory does it indicate the process is squeezing the machine.
    nonisolated func releaseIdleMemoryIfTight(trigger: String) {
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

    struct AdmittedGenerationRequest {
        let thinkingDisabled: Bool
        let kvSettings: KVCacheSettings?
        let params: GenerateParameters
        let prefillProgress: Locked<(processed: Int, total: Int, startedAt: Date?)>
        let toolSpecs: [ToolSpec]?
        let currentToolSchemaFingerprint: String
        let additionalContext: [String: any Sendable]?
    }

    struct GenerationStreamOutcome {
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
    func admitGenerationRequest(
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
    func consumeGenerationStream(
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

            if !toolChoice.deliversToolCall(named: normalizedCall.function.name) {
                toolGovernance.rejected(
                    requestId: requestId,
                    generationId: requestId,
                    toolCallId: callId,
                    code: .policyDenied,
                    message: "tool_choice=\(toolChoice.wireName) does not permit this tool call"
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

}
