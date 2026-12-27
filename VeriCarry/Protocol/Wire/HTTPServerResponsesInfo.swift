import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension HTTPServer {

    // MARK: - Responses information turn (ES demand → IS → settlement)

    static func lastUserText(_ messages: [JSONValue]) -> String? {
        messages.reversed().first {
            $0.object?["role"]?.string == "user"
        }?.object?["content"]?.messageText
    }

    /// The last user message that is a real demand. A client that appends its own
    /// compaction summary behind the in-flight question makes the tail message the
    /// summary; anchoring retrieval on it records the summary as this turn's
    /// question and drops the real one. Carriers come from the shape table, so a
    /// client whose tail is always the question reads exactly as before.
    static func lastGenuineUserText(_ messages: [JSONValue]) -> String? {
        guard let index = lastGenuineQuestionIndex(in: messages) else { return nil }
        return messages[index].object?["content"]?.messageText
    }

    /// A tool-continuation turn must not be short-circuited by an answer settled
    /// for the user message that led into it. `currentInputMessages` is in chat
    /// form, where a Responses `function_call_output` item arrives as `role:
    /// "tool"`; only the tail after the last user message counts, so a long
    /// session that used tools earlier still reuses ordinary repeats.
    static func isToolCont(_ parsed: ResponsesParsedRequest) -> Bool {
        let tailContinues: Bool
        if let ingress = parsed.ingress {
            // Tail check uses three-surface semantics (chat toolCont).
            tailContinues = ingress.conversation.tailHasToolResult
        } else {
            let items = parsed.currentInputMessages
            let lastUser = items.lastIndex { $0.object?["role"]?.string == "user" }
            let tail = lastUser.map { items[($0 + 1)...] } ?? items[...]
            tailContinues = tail.contains { $0.object?["role"]?.string == "tool" }
        }
        if tailContinues { return true }
        // Whether parent's last output is function_call is local to Responses, not IR.
        return (parsed.parent?.output ?? []).contains {
            ($0["type"] as? String) == "function_call"
        }
    }

    /// IS grouping key for a Responses conversation. An explicit session or a
    /// Codex thread is the client's declared conversation; without one the
    /// execution session is request-scoped (a new id every turn), so the key is
    /// derived from the opening messages instead. This never changes the
    /// execution session feeding the runtime.
    func responsesInfoScope(
        parsed: ResponsesParsedRequest,
        json: [String: Any],
        headers: [String: String]
    ) -> String {
        if let explicit = resolveExplicitSession(from: json, headers: headers) {
            return explicit
        }
        if let thread = resolveThreadId(from: json, headers: headers) {
            return "codex-thread:\(thread)"
        }
        return Self.informationScope(
            agentId: parsed.agentId, messages: parsed.canonicalMessages)
    }

    /// Settle a Responses turn into ES/IS. When the continuation path already
    /// committed the authoritative settlement for this turn, only the demand
    /// advancement is still missing: it is linked to that exact settlement row
    /// instead of creating a second one.
    ///
    /// `completion` is the engine's verdict for THIS turn. A turn that did not
    /// finish stays in the conversation but is never registered as a settled
    /// result, so an unfinished answer can never be consumed or reused later.
    func settleResponsesInfoTurn(
        _ turn: InformationTurn,
        assistantText: String,
        settlementID: String?,
        stateID: String?,
        completion: GenerationCompletion,
        producedToolCalls: Bool = false,
        wire: String = "responses"
    ) throws -> LiveDigestJob? {
        let text = assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        // The client's compaction round trip is not a conversation turn on this
        // wire either: vericarry answers it from IS, so there is no generation to
        // settle and the answer must not become a ledger row (it would be the
        // "question" of the resumed turn and a digest of compaction noise).
        guard try settleGatePasses(
            wire: wire,
            turn: turn,
            text: text,
            completion: completion,
            producedToolCalls: producedToolCalls
        ) else { return nil }

        // The frozen snapshot may replay a demand whose retrieval bytes are the
        // same but whose basis moved (a client commit between turns). Settling
        // that older demand records the advancement under a demand id the next
        // exact repeat will never compute, so every repeat regenerates. Same
        // re-bind rule as the chat wire: only when the retrieval result is
        // byte-identical, and only onto a demand that can still be advanced.
        let (settleResolution, rebound) = try turn.loop.settlementResolution(
            rendered: turn.renderedResolution, candidate: turn.candidateResolution,
            sameRenderedBytes: turn.renderedBlockMatchesCandidate)
        if rebound {
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_REBIND] wire=\(wire) session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "from=\(RuntimeTraceLogger.short(turn.renderedResolution.demandID)) "
                    + "to=\(RuntimeTraceLogger.short(settleResolution.demandID)) basis=resultSHA256")
        }

        if let settlementID {
            guard !settleResolution.demandID.isEmpty,
                !settleResolution.retrievalSettlementID.isEmpty,
                let linkedStateID = stateID ?? settleResolution.stateID,
                !linkedStateID.isEmpty else {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_SKIP] wire=\(wire) reason=incomplete_continuation_identity "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0 chat_committed=0")
                throw ESISDatabase.DatabaseError.sql(
                    "Responses settlement: continuation identity is incomplete")
            }
            do {
                _ = try turn.db.commitChatTurnWithSettle(
                    .init(
                        sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                        assistantText: text, model: turn.modelID, createdAt: Date(),
                        eligibility: turn.eligibility, requestID: turn.requestID),
                    settlementID: settlementID, stateID: linkedStateID,
                    modelIdentity: turn.modelIdentity,
                    demandID: settleResolution.demandID,
                    retrievalSettlementID: settleResolution.retrievalSettlementID,
                    actions: ["responses.completion"], query: turn.query)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_REJECT] wire=\(wire) reason=\"\(error)\" "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0 chat_committed=0")
                throw error
            }
            if Self.digestPrefixSubstitutionEnabled {
                return scheduleLiveTurnDigest(turn: turn, answer: text)
            }
            return nil
        }

        do {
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
                actions: ["responses.completion"],
                sourceIdentity: turn.sourceIdentity.isAbsent ? nil : turn.sourceIdentity,
                operationKey: turn.operationKey,
                chatTurn: .init(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: text, model: turn.modelID, createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID))
            if committed.reused {
                RuntimeTraceLogger.shared.trace(
                    "[SETTLE_REUSE] wire=\(wire) settlement=\(committed.settlementID) "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID)) reused=1 settlement_written=0")
            }
            if Self.digestPrefixSubstitutionEnabled {
                return scheduleLiveTurnDigest(turn: turn, answer: text)
            }
            return nil
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_REJECT] wire=\(wire) reason=\"\(error)\" "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) settlement_written=0 chat_committed=0")
            throw error
        }
    }

    // MARK: - Automatic IS answer reuse (zero model call)

    /// The wire block for a served answer that was READ from a settled result
    /// rather than generated. `model_calls: 0` describes this turn; the source
    /// settlement stays the only authoritative record of that text, so a reuse
    /// writes no settlement of its own.
    func answerReuseBlock(_ reuse: ReusableAnswer) -> [String: Any] {
        reuseVericarryBlock(reuse)
    }

    /// A reused answer is protocol history for this conversation, so it is
    /// stored when the client asked for storage — a `previous_response_id`
    /// chain that continues from it would otherwise 400. The stored body keeps
    /// the `vericarry` block, so the reuse is never presented as a generation.
    func storeReusedResponsesAnswer(
        _ reuse: ReusableAnswer,
        parsed: ResponsesParsedRequest,
        json: [String: Any],
        output: [[String: Any]],
        response: [String: Any]
    ) {
        guard shouldStoreResponse(json) else { return }
        storeResponse(
            responseId: parsed.responseId,
            agentId: parsed.agentId,
            sessionId: parsed.sessionId,
            logicalBranchId: parsed.logicalBranchId,
            preambleMessages: parsed.preambleMessages,
            historyMessages: appendParentHistory(
                parent: parsed.parent,
                currentHistory: appendResponsesOutput(
                    historyMessages: parsed.currentHistoryMessages,
                    content: reuse.text, calls: [])),
            output: output,
            response: response)
    }

    /// Serve a settled answer on a Responses request that bypassed the local
    /// engine — the cloud passthrough relay runs the shared host half but has
    /// no local handler to short-circuit, so the zero-call answer has to be
    /// rendered here in the client's own wire form (body or SSE).
    @discardableResult
    func serveResponsesReuse(
        _ reuse: ReusableAnswer,
        parsed: ResponsesParsedRequest,
        json: [String: Any],
        context: ConnectionContext
    ) -> Bool {
        if (json["stream"] as? Bool) == true {
            return emitResponsesReuseStream(
                reuse, parsed: parsed, json: json, context: context)
        }
        let created = Int(Date().timeIntervalSince1970)
        let output = buildResponsesOutput(content: reuse.text, calls: [])
        var response = makeResponseObject(
            responseId: parsed.responseId,
            created: created,
            json: json,
            output: output,
            usage: nil,
            completion: .complete)
        response["vericarry"] = answerReuseBlock(reuse)
        storeReusedResponsesAnswer(
            reuse, parsed: parsed, json: json, output: output, response: response)
        guard !context.closed else { return false }
        sendJSON(response, status: 200, on: context.connection, context: context)
        RuntimeTraceLogger.shared.trace(
            "[IS_REUSE_SERVE] wire=responses mode=body model_calls=0 "
                + "session=\(RuntimeTraceLogger.short(parsed.sessionId))")
        return true
    }

    /// The streaming counterpart: `created` / `in_progress` / the assistant
    /// message / `completed`, the same event sequence `emitCompactionAnswer`
    /// emits, so a client reads the reused text through the machine it already
    /// parses.
    private func emitResponsesReuseStream(
        _ reuse: ReusableAnswer,
        parsed: ResponsesParsedRequest,
        json: [String: Any],
        context: ConnectionContext
    ) -> Bool {
        var headers = corsHeaders()
        headers["Content-Type"] = "text/event-stream; charset=utf-8"
        headers["Cache-Control"] = "no-cache, no-store, must-revalidate"
        headers["X-Accel-Buffering"] = "no"
        headers["X-Request-Id"] = context.requestId
        guard sendResponse(
            status: 200, headers: headers, body: Data(),
            on: context.connection, context: context, close: false)
        else { return false }
        let created = Int(Date().timeIntervalSince1970)
        let state = ResponsesStreamState()
        let initial = makeInProgressResponse(
            responseId: parsed.responseId, created: created, json: json)
        var events: [[String: Any]] = [
            [
                "type": "response.created",
                "sequence_number": state.nextSequence(),
                "response": initial,
            ],
            [
                "type": "response.in_progress",
                "sequence_number": state.nextSequence(),
                "response": initial,
            ],
        ]
        events += state.appendAssistantText(reuse.text)
        events += state.closeAssistantMessage()
        let output = state.snapshotOutputItems()
        var response = makeResponseObject(
            responseId: parsed.responseId, created: created, json: json,
            output: output, usage: nil, completion: .complete)
        response["vericarry"] = answerReuseBlock(reuse)
        storeReusedResponsesAnswer(
            reuse, parsed: parsed, json: json, output: output, response: response)
        events.append([
            "type": "response.completed",
            "sequence_number": state.nextSequence(),
            "response": response,
        ])
        enqueueResponsesEvents(context: context, events: events, close: true)
        RuntimeTraceLogger.shared.trace(
            "[IS_REUSE_SERVE] wire=responses mode=stream model_calls=0 "
                + "session=\(RuntimeTraceLogger.short(parsed.sessionId))")
        return true
    }


}
