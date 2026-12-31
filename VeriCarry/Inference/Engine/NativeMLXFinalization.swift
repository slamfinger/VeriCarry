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
    func finalizeCancelledGeneration(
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

    struct GenerationFinalizationInput {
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

    struct GenerationFinalizationResult {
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
    func finalizeCompletedGeneration(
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
        // raw reply stored here and folded to the element-summary placeholder on the next request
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
        // T-1 fail-closed stop-reason table (see NativeMLXCompletion.swift).
        let completion = Self.completion(for: stopReason)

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
            let diagnosticRoute = Self.completionDiagnosticRoute(
                adoptedForeignShard: adoptedForeignShard,
                reusedSession: reusedSession)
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
        let log = Self.completionTraceLine(
            Self.CompletionTraceValues(
                sessionTraceKey: executionKey.traceKey,
                messagesCount: incoming.count,
                executionId: executionId,
                historyCount: managed.history.count,
                deltaCount: delta.count,
                reusedSession: reusedSession,
                kvStrategy: kvSettings.map { $0.strategy ?? "fullPrecision" },
                ttft: ttft,
                cacheTokensBefore: cacheTokensBefore,
                reportedCacheHit: reportedCacheHit,
                reportedCacheEff: reportedCacheEff,
                reportedMode: reportedMode,
                cacheForkCommon: cacheForkCommon,
                cacheForkLedger: cacheForkLedger,
                promptTokens: promptTokens,
                promptSeconds: promptSeconds,
                tokensPerSecond: tokensPerSecond,
                toolChoiceWireName: toolChoice.wireName,
                toolSchemasCount: tools?.count ?? 0,
                toolCallsCount: toolCalls.count,
                adoptedForeignShard: adoptedForeignShard,
                rawEventCount: rawEventCount,
                rawChunkBytes: rawChunkBytes,
                emittedChunkBytes: emittedChunkBytes,
                completionWireName: completion.wireName,
                generationTokens: generationTokens,
                maxTokens: params.maxTokens))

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

}
