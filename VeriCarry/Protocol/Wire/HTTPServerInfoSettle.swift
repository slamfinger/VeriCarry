import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {

    /// Shared settle gate for the chat and responses wires: decides whether a
    /// produced turn may take a turn number and write a settlement.
    ///
    /// Three shapes never settle, and all of them still commit their
    /// conversation row (so the pending turn does not terminalize as `failed`)
    /// without taking a turn number:
    ///   - a client compaction round trip (`reason=compaction_call`);
    ///   - a tool-only leg with empty text (`reason=tool_leg`) — the round's
    ///     answer arrives in a later leg;
    ///   - a non-ordinary (internal) operation, an unsettleable completion, or
    ///     a turn that produced tool calls.
    ///
    /// Returns true when the caller should go on to settle; false means this
    /// call already handled the turn (or there was nothing to commit) and the
    /// caller must stop. `wire` is the trace tag; `toolLegEchoSuffix` keeps the
    /// chat wire's existing ` echo=<n>` field on the tool-leg line.
    func settleGatePasses(
        wire: String,
        turn: InformationTurn,
        text: String,
        completion: GenerationCompletion,
        producedToolCalls: Bool,
        toolLegEchoSuffix: String = ""
    ) throws -> Bool {
        // The client's own compaction round trip is not a conversation turn: the
        // "question" is the compactor's instruction and the "answer" is the
        // summary that replaces the history. Serving it completes the request;
        // it must take no turn number and write no digest, or every compaction
        // lands two phantom turns in the ledger (13 of 36 on session 01a24438).
        // Commit the transcript row so the pending turn does not terminalize as
        // failed — same rule the tool-leg path below applies.
        if Self.isClientCompactionRequest(turn.query) {
            try commitNonSettledChatTurn(wire: wire, turn: turn, text: text)
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_SKIP] wire=\(wire) reason=compaction_call "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "settlement_written=0 turn_index=0")
            return false
        }
        // A leg that only asked for a tool answers the SAME question with a
        // tool request; the round's answer arrives in a later leg. It is not a
        // round: commit its rows so the pending turn does not terminalize as
        // `failed` and land a no-reply digest row, but never take a turn number.
        if text.isEmpty {
            guard producedToolCalls else { return false }
            try commitNonSettledChatTurn(wire: wire, turn: turn, text: "")
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_SKIP] wire=\(wire) reason=tool_leg\(toolLegEchoSuffix) "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "settlement_written=0 turn_index=0")
            return false
        }
        if turn.eligibility != .ordinary || !completion.isSettleable || producedToolCalls {
            try commitNonSettledChatTurn(wire: wire, turn: turn, text: text)
            if turn.eligibility != .ordinary {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=\(wire) reason=internal_operation "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            } else if !completion.isSettleable {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=\(wire) completion=\(completion.wireName) "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            } else {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=\(wire) reason=tool_calls "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            }
            return false
        }
        return true
    }

    /// Commits a turn that will not settle, and turns a commit failure into the
    /// existing `[CHAT_COMMIT_REJECT]` trace before rethrowing.
    private func commitNonSettledChatTurn(
        wire: String, turn: InformationTurn, text: String
    ) throws {
        do {
            _ = try turn.db.commitChatTurn(
                sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                assistantText: text, model: turn.modelID, createdAt: Date(),
                eligibility: turn.eligibility, requestID: turn.requestID)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[CHAT_COMMIT_REJECT] wire=\(wire) reason=\"\(error)\" "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) committed=0")
            throw error
        }
    }

    /// Settle the produced turn: chat text into the IS, then one authoritative
    /// transaction for ES state + settlement + producer identity + advancement.
    ///
    /// `completion` is the engine's verdict for THIS turn: a turn that did not
    /// finish stays in the conversation but registers no settlement, so it can
    /// never be served later as a settled, reusable answer.
    ///
    /// `producedToolCalls` marks an intermediate turn of a tool loop — narration
    /// the client is about to continue, not an answer. Settled with full producer
    /// bindings, a short progress line becomes a candidate reusable answer. The
    /// conversation line is still stored; only the claim that this text answers
    /// the demand is withheld.
    @discardableResult
    func settleInfoTurn(
        _ turn: InformationTurn,
        assistantText: String,
        completion: GenerationCompletion,
        producedToolCalls: Bool = false,
        toolCallArguments: [String] = []
    ) throws -> LiveDigestJob? {
        let text = assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        // A leg's text can be its own tool-argument JSON. qoder's first leg on
        // 0e124ca9 wrote {"title":"update the VeriCarry code graph"} as content plus a tool
        // call, and that JSON was booked as a turn, a digest and a settlement
        // summary. Text that only restates the call IS the call, not an answer.
        let echoesCall = producedToolCalls
            && Self.echoesToolCall(text, toolCallArguments)
        guard try settleGatePasses(
            wire: "chat",
            turn: turn,
            text: text,
            completion: completion,
            producedToolCalls: producedToolCalls,
            toolLegEchoSuffix: " echo=\(echoesCall ? 1 : 0)"
        ) else { return nil }
        do {
            // A retry of the same question may have superseded the rendered
            // demand mid-generation; re-bind to the current candidate only when
            // the retrieval basis is byte-identical, else fail closed (reject).
            let (settleResolution, rebound) = try turn.loop.settlementResolution(
                rendered: turn.renderedResolution, candidate: turn.candidateResolution,
                sameRenderedBytes: turn.renderedBlockMatchesCandidate)
            if rebound {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_REBIND] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                        + "from=\(RuntimeTraceLogger.short(turn.renderedResolution.demandID)) "
                        + "to=\(RuntimeTraceLogger.short(settleResolution.demandID)) basis=resultSHA256")
            }
            let committed = try turn.loop.settleTurn(
                generatedText: text,
                resolution: settleResolution,
                stateID: "chat-\(UUID().uuidString.lowercased())",
                parentStateID: turn.parentStateID,
                position: turn.position,
                modelIdentity: turn.modelIdentity,
                identity: turn.identity,
                sessionID: turn.sessionID,
                clientIdentityID: turn.clientIdentityID,
                summaryQuery: turn.query,
                actions: ["chat.completion"],
                sourceIdentity: turn.sourceIdentity.isAbsent ? nil : turn.sourceIdentity,
                operationKey: turn.operationKey,
                chatTurn: .init(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: text, model: turn.modelID, createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID))
            if committed.reused {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_REUSE] wire=chat settlement=\(RuntimeTraceLogger.short(committed.settlementID)) "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) reused=1 settlement_written=0")
            }
            if Self.digestPrefixSubstitutionEnabled {
                return scheduleLiveTurnDigest(turn: turn, answer: text)
            }
            return nil
        } catch ESISDatabase.InformationDemandError.invalidTransition(_, let from, _)
                    where from == "SUPERSEDED" {
            // A newer resolution of the same question retires the demand this
            // prompt was rendered from. The answer is real — it was generated
            // against the rendered bytes — but it can no longer be claimed as that
            // demand's settlement. That is a missing settlement, not a failed turn:
            // keep the conversation line and let the client see its answer. Never
            // turn a delivered answer into `reason=unknown`.
            try turn.db.commitChatTurn(
                sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                assistantText: text, model: turn.modelID, createdAt: Date(),
                eligibility: turn.eligibility, requestID: turn.requestID)
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_SKIP] wire=chat reason=demand_superseded "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0")
            return nil
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_REJECT] wire=chat reason=\"\(error)\" "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0 chat_committed=0")
            throw error
        }
    }

    /// Live HTTP turns never enter the MCP turn ledger, so the idle digest
    /// scheduler has no source for them. Record the settled genuine question as
    /// the next ledger turn and hand it to the scheduler: one digest per genuine
    /// question, never per tool-loop narration leg (those take the commit-only
    /// path). Derived work must never fail the settled turn.
    /// A lost in-flight job is recovered by the `undigestedTurns` backfill: the
    /// ledger row and the `request_id`-paired chat rows are durable, so the
    /// repairable-source predicate finds the turn again.
    /// Returns the queued job so the handler can also digest it warmly while the
    /// engine is still hot. The queue entry stays: it is the fail-open fallback,
    /// and the drain's source guard turns it into a cheap no-op once the warm
    /// write lands.
    @discardableResult
    func scheduleLiveTurnDigest(
        turn: InformationTurn, answer: String, reuseOnly: Bool = false
    ) -> LiveDigestJob? {
        do {
            // No paired rows, no ledger entry: a ledger turn whose request_id
            // joins nothing can never be digested (source verification refuses
            // it), so recording it would only wedge the coverage gate shut.
            guard let requestID = turn.requestID else { return nil }
            let decision = try turn.db.settleLiveTurn(
                sessionID: turn.sessionID, requestID: requestID,
                question: turn.query, answer: answer,
                declaredAux: turn.auxDeclared,
                transcriptAuxiliary: turn.transcriptAuxiliary
                    && answer.trimmingCharacters(in: .whitespacesAndNewlines) == "NO_SUGGESTION",
                reuseOnly: reuseOnly)
            guard decision.schedulesDigest, let next = decision.turnIndex else {
                RuntimeTraceLogger.shared.trace(
                    "[TURN_FOLDED] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                        + "request=\(RuntimeTraceLogger.short(requestID)) "
                        + "disposition=\(decision.disposition) basis=\(decision.basis) "
                        + "canonical=\(decision.turnIndex.map(String.init) ?? "none")")
                return nil
            }
            // Zero-call fold fill (backward): a reuse turn whose identical-source
            // sibling already has a digest inherits it verbatim at settle time,
            // so coverage lands now instead of after the async drain's lag
            // (build20 no_coverage root cause). The forward direction (reuse
            // settled before the source digest landed) is healed when that
            // digest is written — see TurnDigestScheduler.recordDigestAndAssign.
            // Fail-open: any fill error falls through to the schedule.
            let filled = (try? turn.db.fillFoldedReuseDigests(sessionID: turn.sessionID)) ?? []
            for copy in filled {
                ISContextLedger.shared.rememberDigest(
                    scope: turn.sessionID, turnIndex: copy.turn, digest: copy.digest)
            }
            if filled.contains(where: { $0.turn == next }) {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_COPY] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                        + "turn=\(next) model_calls=0")
                return nil
            }
            TurnDigestScheduler.schedule(
                sessionID: turn.sessionID, turnIndex: next,
                question: turn.query, answer: answer)
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "scheduled_turn=\(next)")
            return LiveDigestJob(
                sessionID: turn.sessionID, turnIndex: next,
                question: turn.query, answer: answer)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "schedule_failed=\"\(error)\"")
            return nil
        }
    }

    /// The settled turn's in-memory Q+A, handed from the settle site to the
    /// warm-digest site in the same handler (after [DONE], before the permit
    /// releases). Plain value: no hidden state, no second ledger read.
    struct LiveDigestJob {
        let sessionID: String
        let turnIndex: Int
        let question: String
        let answer: String
    }

    /// Diagnostic off-switch for the warm path only (substitution and the
    /// async fallback keep their own flag). Product default ON.
    static var digestWarmEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_DIGEST_WARM"] != "0"
    }

    /// Warm digest: the answer was just generated and the engine is still warm,
    /// so summarize the in-memory Q+A now instead of waiting for the idle async
    /// drain. The digest is a substitution artifact on the context-compression
    /// critical path, not a search-index side product, so the post-answer warm
    /// window belongs to it. recordDigestAndAssign writes the
    /// durable row AND feeds ISContextLedger.rememberDigest, so the very next
    /// turn substitutes with no raw-tail lag — settle-time write, instant
    /// substitution.
    ///
    /// Fail-open by contract: the fallback job is already queued; any failure
    /// here (format, write, timeout, engine) leaves it for the async drain.
    /// Bounded: the permit is held at most `warmDigestTimeout` seconds; on
    /// timeout the generation is cancelled (the engine checks cancellation per
    /// token) and the group waits for that cancellation before returning, so
    /// the next request never meets a half-stopped engine.
    func produceWarmDigest(_ job: LiveDigestJob) async {
        guard Self.digestWarmEnabled else { return }
        TurnDigestScheduler.warmDigestBegan()
        defer { TurnDigestScheduler.warmDigestEnded() }
        // The async drain and settle-time warm path share one durable winner.
        // If the fallback already wrote the digest, do not start another model call.
        if let db = try? ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: false) {
            defer { db.close() }
            if (try? db.turnDigest(sessionID: job.sessionID, turnIndex: job.turnIndex)) != nil {
                return
            }
        }
        // The summary is mechanical: zero model calls, millisecond latency, no backend
        // held, so it never competes with inference for the GPU; against a model-made
        // summary the only difference is polish, not correctness. Hence no mechanical-
        // first, model-upgrade-later path: the upgrade would break a folded prefix.
        //
        // A failed write stays in the IS gap; the async drain's fail-open path retries.
        let t0 = Date()
        do {
            let base = TurnDigestText.mechanical(
                question: job.question, answer: job.answer)
            let digest = try TurnDigestText.digestWithSourceCarrier(
                base.digest, turnIndex: job.turnIndex, question: job.question)
            try TurnDigestScheduler.recordDigestAndAssign(
                sessionID: job.sessionID, turnIndex: job.turnIndex,
                digest: digest, keywords: base.keywords,
                lane: "mechanical",
                expectedQuestionSHA256: TurnDigestText.sourceSHA256(job.question),
                expectedAnswerSHA256: TurnDigestText.sourceSHA256(job.answer),
                insertIfAbsent: true,
                memory: (job.question, job.answer), sourceModel: modelId)
            let elapsed = Int(Date().timeIntervalSince(t0) * 1000)
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_WARM] session=\(RuntimeTraceLogger.short(job.sessionID)) "
                    + "turn=\(job.turnIndex) mode=mechanical wrote=1 elapsed_ms=\(elapsed)")
        } catch {
            let elapsed = Int(Date().timeIntervalSince(t0) * 1000)
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_WARM] session=\(RuntimeTraceLogger.short(job.sessionID)) "
                    + "turn=\(job.turnIndex) mode=mechanical wrote=0 elapsed_ms=\(elapsed) "
                    + "fallback=queued reason=\"\(error)\"")
        }
    }

    /// The chat wire has no incomplete status, so `finish_reason: length` is all
    /// a client can be told there. This block carries what the wire cannot: the
    /// exact termination cause and the fact that nothing was settled. It appears
    /// only on a turn that did not finish, so a normal turn is unchanged.
    private func chatCompletionBlock(
        _ completion: GenerationCompletion
    ) -> [String: Any]? {
        guard !completion.isSettleable else { return nil }
        return [
            "completion": completion.wireName,
            "settlement_written": false,
        ]
    }

    /// The generation receipt is derived from the same `ModelConfig` passed to the backend.
    func chatVericarryBlock(
        completion: GenerationCompletion,
        reasoningTruncated: Bool,
        config: ModelConfig
    ) -> [String: Any] {
        func echo(_ value: Float) -> Decimal {
            Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX"))!
        }

        var block = chatCompletionBlock(completion) ?? [:]
        block["generation"] = [
            "applied": true,
            "temperature": echo(config.temperature),
            "top_p": echo(config.topP),
            "top_k": config.topK,
            "min_p": echo(config.minP),
            "presence_penalty": echo(config.presencePenalty),
            "repeat_penalty": echo(config.repeatPenalty),
        ] as [String: Any]
        if reasoningTruncated {
            block["reasoning"] = [
                "truncated": true,
                "limit_chars": Self.maxReasoningChars,
            ] as [String: Any]
        }
        return block
    }
}
