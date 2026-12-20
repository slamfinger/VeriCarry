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
    // MARK: - Request budget

    /// Post-render token count: using the same `processor.prepare` and same `tools/additionalContext`
    /// as the engine's `ChatSession`, the resulting token sequence is what will be pre-filled this turn.
    static func budgetRenderedTokens(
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
    func currentEngineIdentity() -> SettlementIdentityBinding.Identity {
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

    func budgetIdentity(thinkingDisabled: Bool) -> RequestBudgetIdentity? {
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

}
