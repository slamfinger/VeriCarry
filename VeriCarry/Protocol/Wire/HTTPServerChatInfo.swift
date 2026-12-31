import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {

    // MARK: - Information turn (ES demand → IS → settlement)

    /// The pre-substitution rendering snapshot (IS blocks already attached),
    /// carried so the handler can re-run the substitution gate AFTER admission
    /// without re-rendering. See `refreshedDigestMessages`.
    struct PresubstitutionRender {
        let original: [JSONValue]
        let augmented: [JSONValue]
        let needIndex: Int
    }

    struct InformationTurn {
        let db: ESISDatabase
        let loop: InformationLoop
        let sessionID: String
        let clientIdentityID: String
        let query: String
        let modelID: String
        let userMessageID: Int64
        /// Latest retrieval candidate for this request. It may differ from the
        /// frozen snapshot while an engine prefix must remain byte-identical.
        let candidateResolution: InformationLoop.Resolution?
        /// The demand represented by the exact Information-Space bytes rendered
        /// into the model input. Reuse and settlement must bind to this demand.
        let renderedResolution: InformationLoop.Resolution
        let modelIdentity: String
        let identity: SettlementIdentityBinding.Identity
        let parentStateID: String?
        let position: Int
        let eligibility: ESISDatabase.ChatTurnEligibility
        let sourceIdentity: ESISDatabase.DeclaredSourceIdentity
        let operationKey: String?
        /// Ledger request id pairing this turn's chat rows for the digest
        /// scheduler's source verification. nil whenever substitution is OFF
        /// (or the turn is internal bookkeeping), keeping the OFF path
        /// byte-identical to the historical write shape.
        let requestID: String?
        let auxDeclared: Bool
        let transcriptAuxiliary: Bool
        /// Root scope this turn resolved against. Reuse serves an answer only
        /// within the scope it was settled under.
        let rootIDs: [String]
        /// This request continues a tool exchange: the tail after the last user
        /// message carries a tool result. Such a turn must generate; it is never
        /// served from the settled answer of the question that led into it.
        let toolCont: Bool
        /// Fix 1: pre-substitution snapshot for the post-admission coverage
        /// refresh. nil when substitution is OFF or there is no genuine need.
        var presubstitution: PresubstitutionRender?
        /// A replay freeze handed back an earlier demand, and today's retrieval
        /// renders the same block. Settlement then binds the candidate demand so
        /// the next exact repeat finds the answer it just produced.
        var renderedBlockMatchesCandidate = false
    }

    /// The IS consumption contract rewrites the text of the first block:
    /// `contract + "\n\n" + original`. The element keeps its role and index and
    /// no message is added; an inserted message would move every following byte
    /// and force a cold prefill. Contract first, client text behind it, so the
    /// block still reads as a system instruction and its bytes are stable.
    ///
    /// Mount target: `system`/`developer` when the client sends one. qoder, zcode
    /// and the desktop codex client send none and open with their own `user`
    /// block (environment, AGENTS.md, first question), so the contract rides that
    /// first block — a compatibility path, not a second ruling: the first block
    /// is what these clients resend byte-identically every turn.
    ///
    /// The body is the code constant `ISConsumptionProtocol.base`; the optional
    /// `contract@owner` note and the Settings append field ride after it as
    /// additions. A turn never depends on the store still holding a policy row.
    nonisolated static func consumingContractMessages(
        _ messages: [JSONValue],
        additions: [String],
        origin: String? = nil
    ) -> [JSONValue] {
        let marker = ConsumptionContractRenderer.marker
        let block = ISConsumptionProtocol.block(additions: additions, origin: origin)
        guard var first = messages.first?.object,
              let role = first["role"]?.string,
              role == "developer" || role == "system" || role == "user",
              let content = first["content"]
        else {
            let role = messages.first?.object?["role"]?.string ?? "none"
            RuntimeTraceLogger.shared.trace(
                "[CONTRACT] skipped reason=no_instruction_block role=\(role)")
            return messages
        }
        let body = content.messageText
        // A refine block already in the slot is not a contract: the two are
        // alternatives, never stacked.
        guard !body.contains(marker),
              !body.contains(ISRefineProtocol.marker) else { return messages }
        // Contract first, the client's own text behind it. A part array keeps its
        // parts (image, file, …) after the leading contract text part; messageText
        // is byte-for-byte the string form this used to write.
        first["content"] = TurnDigestRendering.prefixingContent(
            content, with: block)
        // The anchor is a position, and the log must say what sits there: a
        // system/developer block (the client sent `instructions`), or one of the
        // client's own user blocks — and if it is a user block, whether the
        // classifier calls it a turn (a compaction can drop it) or a carrier.
        let shape = Self.userBlockKinds(in: messages)
        let anchorKind = shape.kinds[0]?.rawValue ?? "-"
        // Where the client's own envelope blocks sit, and where the question is.
        // A carrier is the only user block besides the question that the client
        // keeps re-sending; whether it can serve as the anchor depends on whether
        // its index stays put between turns.
        let carrier = shape.kinds
            .filter { $0.key > 0 && ($0.value == .carrierTag || $0.value == .carrierPrefix) }
            .min { $0.key < $1.key }
            .map { "\($0.key):\($0.value.rawValue)" } ?? "-"
        RuntimeTraceLogger.shared.trace(
            "[CONTRACT] applied additions=\(additions.count) "
                + "bytes=\(block.utf8.count) mode=replace anchor=\(role)/\(anchorKind)"
                + " carrier=\(carrier) question=\(shape.question.map(String.init) ?? "-")")
        var rendered = messages
        rendered[0] = .object(first)
        return rendered
    }

    /// `/is-refine`: the same anchor as `consumingContractMessages` (the first
    /// instruction block), the IS refinement protocol instead of the
    /// consumption contract. The marker check makes a replay — or a slot the
    /// route already filled (Responses `instructions`) — a no-op.
    nonisolated static func refiningProtocolMessages(
        _ messages: [JSONValue], mode: String
    ) -> [JSONValue] {
        let marker = ISRefineProtocol.marker
        guard var first = messages.first?.object,
              let role = first["role"]?.string,
              role == "developer" || role == "system" || role == "user",
              let content = first["content"]
        else {
            RuntimeTraceLogger.shared.trace(
                "[REFINE] skipped reason=no_instruction_block")
            return messages
        }
        let body = content.messageText
        guard !body.contains(marker),
              !body.contains(ConsumptionContractRenderer.marker) else { return messages }
        let block = ISRefineProtocol.block(mode: mode)
        first["content"] = TurnDigestRendering.prefixingContent(content, with: block)
        RuntimeTraceLogger.shared.trace(
            "[REFINE] applied mode=\(mode) bytes=\(block.utf8.count) anchor=\(role)")
        var rendered = messages
        rendered[0] = .object(first)
        return rendered
    }

    /// Optional additions to the built-in consumption protocol
    /// (`ISConsumptionProtocol`): the `contract@owner` note and the Settings
    /// append field. An absent or unreadable note is not an error — the
    /// protocol itself is in code, so there is nothing to miss
    /// (ADR_CONTRACT_OWNERSHIP 4).
    static func ownerContractAdditions(_ db: ESISDatabase) -> [String] {
        let note = try? db.currentProjectNote(
            kind: ESISDatabase.scopedKind("contract", scope: ESISDatabase.ownerNamespace))
        return ISConsumptionProtocol.additions([note?.claim, AppConfig.isContractAddendum])
    }

    typealias ContractRelayWire = ConsumptionContractWire

    /// The session key a request is scoped under before its message array is
    /// parsed: the same two readings `prepareInfoTurn` uses (explicit session,
    /// then thread id), under the same client-identity scoping: a Client token
    /// must not read or write the owner's refinement mark by naming the owner's
    /// session id. Nil when the request names neither.
    static func refineScope(
        json: [String: Any], headers: [String: String],
        clientIdentityID: String = ESISDatabase.ownerNamespace
    ) -> String? {
        if let explicit = RequestIdentityRules.resolveExplicitSession(
            from: json, headers: headers) {
            return Self.scopedClientSessionID(
                explicit, clientIdentityID: clientIdentityID)
        }
        if let thread = RequestIdentityRules.resolveThreadId(
            from: json, headers: headers) {
            return Self.scopedClientSessionID(
                "codex-thread:\(thread)", clientIdentityID: clientIdentityID)
        }
        return nil
    }

    /// Writes the contract into the wire's own system slot: `instructions`
    /// (responses), `system` (anthropic), or the leading `system` message
    /// (chat). The slot's text is replaced with contract + original; the
    /// client's own request stays as it was on its side.
    ///
    /// This is the path a cloud turn takes when the host's render did not carry
    /// the contract itself: the render (see `renderInformationTurn` →
    /// `consumingContractMessages`) normally attaches it to the client's first
    /// instruction block and `CloudOutbound` writes that back, so the contract
    /// rides the same text the local engine sees. This slot filler stays for
    /// the turns where the render never ran — IS degraded to the client's own
    /// array, a side call, write-back switched off or misaligned — and for the
    /// route-level attach on `/v1/responses` and `/v1/messages` that gives the
    /// adapter a system block at index 0.
    static func carryingContract(
        _ json: [String: Any], wire: ContractRelayWire, origin: String? = nil,
        refineScope: String? = nil
    ) -> [String: Any] {
        // `/is-refine`: the same slot, the refinement protocol instead of the
        // consumption contract (see ISRefineProtocol). The command also marks
        // the session (ISContextLedger) so a later turn that lost the command
        // text — compaction, "continue" — keeps the refinement block.
        let commandMode = ISRefineProtocol.command(in: json, wire: wire)
        if let commandMode, ISRefineProtocol.isStopCommand(commandMode) {
            // `/is-refine off`: end the session's refined mode. The mark is
            // persisted, so the exit turn clears it instead of mounting a block.
            if let refineScope {
                ISContextLedger.shared.forgetRefine(scope: refineScope)
            }
            return json
        }
        if let commandMode, let refineScope {
            ISContextLedger.shared.rememberRefine(scope: refineScope, mode: commandMode)
        }
        let refineMode = commandMode
            ?? refineScope.flatMap { ISContextLedger.shared.refineMode(scope: $0) }
        if let mode = refineMode {
            let result = ConsumptionContractRenderer.relayRefine(
                json, wire: wire, mode: mode)
            if let trace = result.trace {
                RuntimeTraceLogger.shared.trace(trace)
            }
            return result.body
        }
        return carryingContract(
            json, wire: wire, additions: Self.ownerContractAdditionsFromStore(),
            origin: origin)
    }

    static func carryingContract(
        _ json: [String: Any], wire: ContractRelayWire, additions: [String],
        origin: String? = nil
    ) -> [String: Any] {
        let result = ConsumptionContractRenderer.relay(
            json, wire: wire, additions: additions, origin: origin)
        if let trace = result.trace {
            RuntimeTraceLogger.shared.trace(trace)
        }
        return result.body
    }

    private static func ownerContractAdditionsFromStore() -> [String] {
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false)
        else { return ISConsumptionProtocol.additions([AppConfig.isContractAddendum]) }
        return Self.ownerContractAdditions(db)
    }

    /// Close only an uncompleted local user row. Successful settlement, reuse,
    /// incomplete and tool-loop chat writes have already moved the row out of
    /// pending, so this terminalization is intentionally idempotent.
    func terminalizePendingInfoTurn(
        _ turn: InformationTurn?,
        terminal: ESISDatabase.ChatTurnTerminal?,
        context: ConnectionContext
    ) {
        guard let turn else { return }
        let reason = terminal ?? (
            context.detachedByClient ? .detached : (context.closed ? .cancelled : .failed))
        do {
            guard try turn.db.closePendingChatTurn(
                sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                terminal: reason) else { return }
            RuntimeTraceLogger.shared.trace(
                "[CHAT_TURN_TERMINAL] session="
                    + RuntimeTraceLogger.short(turn.sessionID)
                    + " state=" + reason.rawValue + " committed=0")
            recordNoReplyTurn(turn)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[CHAT_TURN_TERMINAL] session="
                    + RuntimeTraceLogger.short(turn.sessionID)
                    + " state=" + reason.rawValue + " persisted=0")
        }
    }

    /// A closed pending row is a round the client asked for and got nothing
    /// back from. It is recorded NOW, not whenever a retry happens to arrive:
    /// the ledger must never lag the client's own history, or the digest
    /// substitution is one round behind. What stands in for the round is the
    /// empty digest — the cause is not distinguished, because a skipped retry,
    /// a cancelled generation and a detached client all mean the same thing.
    /// Nothing is settled, so a repeat of that question is inferred again.
    func recordNoReplyTurn(_ turn: InformationTurn) {
        guard Self.digestPrefixSubstitutionEnabled,
              turn.eligibility == .ordinary,
              let requestID = turn.requestID else { return }
        let scope = RuntimeTraceLogger.short(turn.sessionID)
        do {
            guard let index = try turn.db.recordNoReplyTurn(
                sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                requestID: requestID, question: turn.query, model: turn.modelID)
            else { return }
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_NOREPLY] session=\(scope) turn=\(index) digest=empty")
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_NOREPLY] session=\(scope) recorded=0 error=\"\(error)\"")
        }
    }

    /// Preserve the terminal distinction for a detached generation that is later
    /// cancelled by orphan-yield. Runtime shutdown and ordinary/manual cancellation
    /// still take the cancelled standing.
    static func chatTurnTerminalOnCancel(
        _ context: ConnectionContext
    ) -> ESISDatabase.ChatTurnTerminal {
        context.cancellationFailureReason() == "detached_by_client" ? .detached : .cancelled
    }

    /// Cross-path source identity: every wire accepts the same declaration, so
    /// a result submitted through the model API and the same result submitted
    /// through MCP resolve to one settlement. A partial declaration is passed
    /// through unchanged and refused by the common settlement entrance — the
    /// protocol layer never decides on its own which fields it has.
    static func auxiliaryDeclared(
        json: [String: Any], headers: [String: String]
    ) throws -> Bool {
        let header = headers.first { $0.key.lowercased() == "x-vericarry-aux" }?.value
        let candidates: [Any?] = [
            header,
            (json["metadata"] as? [String: Any])?["vericarry_aux"],
            (json["client_metadata"] as? [String: Any])?["vericarry_aux"],
        ]
        for candidate in candidates {
            guard let candidate else { continue }
            if let value = candidate as? Bool { return value }
            if let value = candidate as? String {
                switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "1", "true", "yes": return true
                case "0", "false", "no": return false
                default:
                    throw InformationToolError.invalidArguments("x-vericarry-aux must be a boolean")
                }
            }
            throw InformationToolError.invalidArguments("x-vericarry-aux must be a boolean")
        }
        return false
    }

    /// True when the assistant text is one of the tool calls' arguments, so it answers
    /// nothing on its own. Compared as JSON, not bytes: the same object can be rendered
    /// with different whitespace or key order.
    static func echoesToolCall(_ text: String, _ arguments: [String]) -> Bool {
        ChatInformationRules.echoesToolCall(text, arguments)
    }

    static func embeddedPrimaryQuestion(_ text: String) -> String? {
        ChatInformationRules.embeddedPrimaryQuestion(text)
    }

    /// Does this user block carry a conversation instead of asking one question?
    /// A title/suggestion call hands over the history it wants summarised inside
    /// a single user message. Two envelopes are in use: `User:`/`Assistant:`
    /// lines (the shape `embeddedPrimaryQuestion` already reads) and a
    /// `<conversation>` block with `<user>`/`<assistant>` tags (minimax
    /// 2026-12-11 17:28:25). This is a shape reading, not a keyword match: the
    /// tags only count when both ends of the envelope are present, and a lone
    /// `User:` line is a user speaking ("User: hello" as a first question), not a
    /// transcript.
    nonisolated static func textHasTranscript(_ text: String) -> Bool {
        ChatInformationRules.textHasTranscript(text)
    }

    static func settlementDeclaration(
        from json: [String: Any], headers: [String: String]
    ) -> (identity: ESISDatabase.DeclaredSourceIdentity, key: String?) {
        ChatInformationRules.settlementDeclaration(from: json, headers: headers)
    }

    /// Semantic eligibility is declared by the client, never inferred from the
    /// wire, the session, or the content. `metadata.vericarry_request_scope` (or
    /// the `X-VeriCarry-Request-Scope` header) set to `internal` marks a client
    /// bookkeeping call — rollout analysis, title generation, memory extraction
    /// — which never becomes ordinary conversation memory or a settled result.
    /// Such a call is not recorded as a turn at all: it is not a conversation,
    /// and storing it produced fake question/answer pairs in the space.
    /// Anything else stays an ordinary turn.
    static func turnEligibility(
        from json: [String: Any], headers: [String: String]
    ) -> ESISDatabase.ChatTurnEligibility {
        ChatInformationRules.turnEligibility(from: json, headers: headers)
    }

    /// Env-gated provenance capture for a client's per-request declaration
    /// channel. Default off. Header names are safe to record; values are
    /// limited to a non-sensitive allowlist and never include credentials,
    /// cookies, or arbitrary client metadata.
    static func traceClientProvenance(headers: [String: String]) {
        guard ProcessInfo.processInfo.environment["VERICARRY_TRACE_CLIENT_HEADERS"] == "1"
        else { return }
        func clean(_ raw: String) -> String {
            let flattened = raw
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\"", with: "'")
            return flattened.count <= 160
                ? flattened : String(flattened.prefix(160)) + "…"
        }
        let names = headers.keys.sorted().joined(separator: ",")
        let picked = ["originator", "user-agent", "x-codex-turn-metadata",
                      "x-vericarry-request-scope"]
            .compactMap { name -> String? in
                guard let value = headers[name] else { return nil }
                return "\(name)=\"\(clean(value))\""
            }
            .joined(separator: " ")
        RuntimeTraceLogger.shared.trace(
            "[CLIENT] headers=\(names)" + (picked.isEmpty ? "" : " " + picked))
    }

    func recordReuseStageGaps(
        requestID: String,
        turn: InformationTurn,
        admissionCompleted: Bool
    ) {
        guard MessageSignatureDiagnostics.enabled else { return }
        let diagnosticSessionID = MessageSignatureDiagnostics.diagnosticSessionID(turn.sessionID)
        if !admissionCompleted {
            MessageSignatureDiagnostics.recordMissing(
                stage: "B4", requestID: requestID,
                sessionID: diagnosticSessionID, reason: "answer_reuse", previousStage: "B3")
        }
        MessageSignatureDiagnostics.recordMissing(
            stage: "B5", requestID: requestID,
            sessionID: diagnosticSessionID, reason: "answer_reuse", previousStage: "B4")
        MessageSignatureDiagnostics.recordMissing(
            stage: "B6", requestID: requestID,
            sessionID: diagnosticSessionID, reason: "answer_reuse", previousStage: "B5")
    }

    static func isCurrentToolCont(_ messages: [JSONValue]) -> Bool {
        ChatInformationRules.isCurrentToolCont(messages)
    }

    /// Tool continuation check prefers ingress-normalized semantic surface (shared by
    /// all three); falls back to wire only when outside the IR (`ingress == nil`).
    static func toolCont(
        _ messages: [JSONValue], ingress: IRNormalization?
    ) -> Bool {
        ChatInformationRules.toolCont(messages, ingress: ingress)
    }

    /// Resolve the turn's information demand BEFORE generation and persist the
    /// user message. The returned messages may carry a bounded, digest-verified
    /// Information-Space context block. A stable information scope is used when
    /// the client supplies no session: it groups stored chat only and never
    /// changes the protocol execution session feeding the model runtime.
    /// A failed pre-generation IS read does not reject the turn.
    ///
    /// Nothing readable means nothing to inject: fall back to the client's array
    /// and generate with full context. Swallow only carrier/requirement errors; invalid
    /// root_ids and other argument errors still throw because the client must fix them.
    ///
    /// detail uses `String(describing:)`, not `localizedDescription`: it compresses
    /// `.sql("FOREIGN KEY constraint failed")` into `DatabaseError error 2`, leaving only
    /// an error number at the 503 site with no way to identify the failing statement.
    nonisolated static func prepareInfoTurnDegrading(
        _ fallback: [JSONValue],
        _ prepare: () throws -> (messages: [JSONValue], turn: InformationTurn?)
    ) throws -> (messages: [JSONValue], turn: InformationTurn?) {
        do {
            return try prepare()
        } catch let error as ESISDatabase.DatabaseError {
            RuntimeTraceLogger.shared.trace(
                "[IS_DEGRADED] reason=carrier detail=\(String(describing: error))"
                    + " action=forward_without_block")
            return (fallback, nil)
        } catch let error as ESISDatabase.InformationDemandError {
            RuntimeTraceLogger.shared.trace(
                "[IS_DEGRADED] reason=demand detail=\(String(describing: error))"
                    + " action=forward_without_block")
            return (fallback, nil)
        }
    }

    /// An empty resolution for a turn that can only be served from an answered
    /// demand. The fallback is taken only when the reuse gate would accept this
    /// exact question; every guard stays in `InformationLoop.reusableAnswer`.
    private static func reuseOnlyResolution(
        loop: InformationLoop,
        after error: Error,
        sessionID: String,
        query: String,
        rootIDs: [String],
        identity: SettlementIdentityBinding.Identity
    ) throws -> InformationLoop.Resolution {
        guard (try? loop.reusableAnswer(
            sessionID: sessionID, query: query, rootIDs: rootIDs,
            identity: identity)) != nil
        else { throw error }
        RuntimeTraceLogger.shared.trace(
            "[IS_REUSE_FALLBACK] reason=resolve_failed"
                + " session=\(RuntimeTraceLogger.short(sessionID))"
                + " detail=\(String(describing: error))")
        return InformationLoop.Resolution(
            demandID: "", stateID: nil, reused: false, hits: [],
            inputDigest: "", resultSHA256: "", retrievalSettlementID: "",
            itemIDs: [])
    }

    func prepareInfoTurn(
        json: [String: Any],
        headers: [String: String],
        agentId: String?,
        messages: [JSONValue],
        sessionID: String? = nil,
        queryOverride: String? = nil,
        clientIdentityID: String = ESISDatabase.ownerNamespace,
        diagnosticRequestID: String? = nil,
        toolChoice: ToolChoiceSelection? = nil,
        tools: [JSONValue]? = nil,
        toolCont: Bool = false,
        isTLS: Bool? = nil
    ) throws -> (messages: [JSONValue], turn: InformationTurn?) {
        // Stage timing for the pre-generation half of a turn. Without it a slow
        // turn is indistinguishable from slow inference: the trace only records
        // the moment the context is finally injected.
        let perfT0 = DispatchTime.now()
        var perfMarks: [String] = []
        func perfMark(_ label: String) {
            let ms = DispatchTime.now().uptimeNanoseconds &- perfT0.uptimeNanoseconds
            perfMarks.append("\(label)=\(ms / 1_000_000)ms")
        }
        // The wire the client spoke, carried into the shape reading: the same array
        // arrives as chat, Responses or Anthropic messages, and the report has to
        // say which one it read.
        let wire = Self.wireName(json: json, headers: headers)
        // The contract's address line names the origin this caller actually
        // reached: loopback keeps http://127.0.0.1:<port>; a LAN TLS client
        // is told its own https://<host>:<port>. Derived from the accepted
        // Host header, never from a client-supplied address field.
        let contractOrigin = ConsumptionContractAddress.origin(
            authority: headers["host"], isTLS: isTLS)
        if json["turn_index"] != nil {
            throw InformationToolError.invalidArguments(
                "turn_index is server-owned and must not be supplied by the client")
        }
        let selectedModelID = requestedModelID(from: json) ?? modelId
        // The information need is the genuine user question, never a continuation
        // envelope. A trailing user message that is pure envelope (system-reminder
        // / user_info / environment_context with no question left after stripping)
        // is a tool-loop continuation: it carries no new demand and must not be
        // rendered into the KV prefix at the advancing tail. Retarget retrieval and
        // injection to the last genuine question, whose frozen block replays
        // byte-identical at a stable mid-chain index; the envelope stays
        // un-augmented and the prefix holds.
        // See docs/decisions/ADR_IS_RENDERING_KV_DECOUPLING_20261121.md.
        // The client's compaction summary is appended AFTER the in-flight
        // question, so it is the last user message but it is not a demand: it
        // carries the history the client just dropped. Settling onto it would
        // record the summary as this turn's question (and the next turn's
        // question too), while the real question one slot earlier loses its
        // answer. The genuine question is the last user message that is neither
        // an envelope nor that summary.
        let needIndex = Self.lastGenuineQuestionIndex(in: messages)
        let lastUser = needIndex.flatMap {
            messages[$0].object?["content"]?.questionText
        }
        let querySource = queryOverride ?? lastUser
        let rawQuery = querySource?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if MessageSignatureDiagnostics.enabled, let diagnosticRequestID, rawQuery.isEmpty {
            MessageSignatureDiagnostics.record(
                stage: "B1", requestID: diagnosticRequestID,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(sessionID), messages: messages, previousMessages: messages,
                fields: [
                    "applied": false,
                    "reason": "no_genuine_question",
                    "need_index": needIndex.map { $0 as Any } ?? NSNull(),
                ])
        }
        // Session identity is question-independent, and the question-less exit below needs it.
        let requestedInfoSession = sessionID
            ?? resolveExplicitSession(from: json, headers: headers)
            ?? resolveThreadId(from: json, headers: headers).map { "codex-thread:\($0)" }
            ?? Self.informationScope(agentId: agentId, messages: messages)
        let infoSession = Self.scopedClientSessionID(
            requestedInfoSession, clientIdentityID: clientIdentityID)
        // `/is-refine`: the command marks the session. The mark outlives the
        // text (a client compaction drops the command; a later turn is just
        // "continue"), so the session keeps rendering the refinement protocol
        // instead of falling back to the consumption contract.
        // `/is-refine off` is the way out: it clears the persisted mark and the
        // turn renders the consumption contract again.
        let refineCommand = ISRefineProtocol.command(in: messages)
        let refineStop = refineCommand.map(ISRefineProtocol.isStopCommand) ?? false
        if let refineCommand {
            if refineStop {
                ISContextLedger.shared.forgetRefine(scope: infoSession)
                if requestedInfoSession != infoSession {
                    ISContextLedger.shared.forgetRefine(scope: requestedInfoSession)
                }
            } else {
                // Two scope forms exist: the raw session the route-level
                // `refineScope(json:headers:)` remembers, and this scoped one
                // (client-identity prefix for non-owner clients). Remember both and
                // look up both, or the refinement mark would be invisible to one side.
                ISContextLedger.shared.rememberRefine(scope: infoSession, mode: refineCommand)
                if requestedInfoSession != infoSession {
                    ISContextLedger.shared.rememberRefine(
                        scope: requestedInfoSession, mode: refineCommand)
                }
            }
        }
        let refineMode: String?
        if refineStop {
            refineMode = nil
        } else if let refineCommand {
            refineMode = refineCommand
        } else {
            refineMode = ISContextLedger.shared.refineMode(scope: infoSession)
                ?? (requestedInfoSession != infoSession
                    ? ISContextLedger.shared.refineMode(scope: requestedInfoSession) : nil)
        }
        // Fingerprint the leading system/developer block against the session's
        // first-seen one. A client's side call (qoder title/suggestion)
        // re-sends the question with a different system prompt; the
        // conversation turn keeps it byte-identical. The reading is also the
        // side-call classifier below.
        var sideCallSurface: (matches: Bool, firstSighting: Bool, fingerprint: String)?
        if !rawQuery.isEmpty, let needIndex {
            let surface = Self.leadingSurfaceFingerprint(messages, before: needIndex)
            if surface.roles > 0 {
                // Read the baseline, do not write it here: this request may turn
                // out to be a side call, and a side call opens no occurrence —
                // not the session surface, not a turn, not the block or index.
                let baseline = ISContextLedger.shared.surfaceBaseline(scope: infoSession)
                let firstSighting = baseline == nil
                let matches = baseline.map { $0 == surface.fingerprint } ?? true
                sideCallSurface = (matches, firstSighting, surface.fingerprint)
                RuntimeTraceLogger.shared.trace(
                    "[PREFIX_SHAPE] session=\(RuntimeTraceLogger.short(infoSession))"
                        + " base=" + String((baseline ?? "").prefix(8))
                        + " fp=" + String(surface.fingerprint.prefix(8))
                        + " match=\(matches ? 1 : 0)"
                        + " roles=\(surface.roles)"
                        + " tools=\(tools?.count ?? 0)")
            }
        }
        // No question = tool-loop continuation: nothing anchors an interval, but the legs carry the bytes.
        guard !rawQuery.isEmpty else {
            guard let db = try? ESISDatabase(
                url: ManagedPaths.databaseURL, createIfNeeded: true),
                  (try? db.runMigrations()) != nil
            else { return (messages, nil) }
            // The continuation request resends the same instruction block as the
            // turn that started the loop: the contract must ride both, or the
            // first tool leg lands on a prefix that lost ~700 bytes at index 0.
            var contracted = messages
            if let refineMode {
                contracted = Self.refiningProtocolMessages(messages, mode: refineMode)
            } else {
                contracted = Self.consumingContractMessages(
                    messages, additions: Self.ownerContractAdditions(db),
                    origin: contractOrigin)
            }
            guard Self.digestPrefixSubstitutionEnabled else { return (contracted, nil) }
            let folded = elementOnlySubMessages(
                sessionID: infoSession, original: messages, messages: contracted,
                windowTokens: ModelContextWindow.tokens(for: selectedModelID),
                wire: wire)
            return (folded ?? contracted, nil)
        }
        // Retrieval, the demand row and the reuse key are keyed on the question,
        // not the client's per-turn envelope: envelope terms pollute the
        // extracted terms with greetings and code, so the answer ignores the
        // information space it just searched.
        let embeddedQuestion = Self.embeddedPrimaryQuestion(rawQuery)
        let query = InformationLoop.retrievalQuery(from: embeddedQuestion ?? rawQuery)
        let auxDeclared = try Self.auxiliaryDeclared(json: json, headers: headers)
        let db = try ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        perfMark("db")

        // A side call is the client asking one question beside the conversation.
        // Three structural readings decide it: no tool list, no assistant/tool
        // element, and a leading surface that differs from the session's. The
        // question text is not one of them — a client that changes its system
        // prompt and asks something new is still a side call when the request
        // has no real-turn shape (ruling 2026-12-12).
        //
        // It returns here, before the IS block and before the digest baseline:
        // the pass-through is the whole treatment. Booking it would leave an
        // empty-answer turn whose text anchors nothing (qoder 2026-12-11
        // 16:53:51 / 16:54:54; the same event at 21:12:12 booked turn 254 and
        // wedged the session on anchor_order for 1,420 requests).
        if let surface = sideCallSurface {
            // The supplements are read only where the structural readings cannot
            // decide on their own: a first sighting has no baseline to compare.
            let repeats = surface.firstSighting
                && ((try? db.latestUserQuestionText(sessionID: infoSession)) ?? nil) == query
            if Self.isSideCall(
                messages: messages, tools: tools, surfaceMatches: surface.matches,
                firstSighting: surface.firstSighting,
                carriesTranscript: Self.textHasTranscript(rawQuery),
                repeatsStoredQuestion: repeats) {
                RuntimeTraceLogger.shared.trace(
                    "[SIDE_CALL] session=\(RuntimeTraceLogger.short(infoSession))"
                        + " fp=" + String(surface.fingerprint.prefix(8))
                        + " tools=\(tools?.count ?? 0)"
                        + " action=pass_without_block_or_turn")
                return (messages, nil)
            }
            if surface.firstSighting || !surface.matches {
                RuntimeTraceLogger.shared.trace(
                    "[PREFIX_SHAPE] session=\(RuntimeTraceLogger.short(infoSession))"
                        + " action=keep_turn reason="
                        + (surface.firstSighting ? "first_sighting" : "surface_changed"))
                // A kept turn establishes or moves the session's surface (a
                // model switch, an edited system prompt); the side call may not.
                // Re-baselining here is what keeps the next comparison honest
                // instead of reporting the same mismatch for the rest of the
                // session (gpt-6 audit 2026-12-11).
                ISContextLedger.shared.adoptSurface(
                    scope: infoSession, fingerprint: surface.fingerprint)
            }
        }

        let eligibility = Self.turnEligibility(from: json, headers: headers)
        if MessageSignatureDiagnostics.enabled, let diagnosticRequestID {
            let envelopeIndices = messages.indices.filter { index in
                messages[index].object?["role"]?.string == "user"
                    &&
                InformationLoop.envelopeStripped(
                    messages[index].object?["content"]?.messageText ?? "").isEmpty
            }
            MessageSignatureDiagnostics.record(
                stage: "B1", requestID: diagnosticRequestID,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(infoSession), messages: messages, previousMessages: messages,
                fields: [
                    "applied": !eligibility.skipsContextAssembly,
                    "eligibility": String(describing: eligibility),
                    "information_session_fingerprint": MessageSignatureDiagnostics.fingerprint(infoSession) ?? "none",
                    "need_index": needIndex.map { $0 as Any } ?? NSNull(),
                    "envelope_indices": envelopeIndices,
                    "query_bytes": query.utf8.count,
                ])
        }
        // Internal actions do not retrieve and do not become sessions.
        //
        // Turn summaries, titles, and memory extraction ask not "what is in the space"
        // but "what does this text say". Injecting 7,550 B of context (~2,500 tokens,
        // about 7 s cold prefill) plus 2 s retrieval adds nothing to a summary;
        // recording it as a session would also leave a fake Q&A pair per summary
        // (394 lines of info-* sessions).
        //
        // The decision lives in `ChatTurnEligibility.skipsContextAssembly`; do not
        // infer it here. On the import path, standing is audit-only.
        if eligibility.skipsContextAssembly { return (messages, nil) }
        let declaration = Self.settlementDeclaration(from: json, headers: headers)
        Self.traceClientProvenance(headers: headers)
        // Timing: one `[IS_PHASE]` line attributes the turn's resolve time to a source.
        let phaseMarks = ISPhaseMarks()
        let loop = InformationLoop(database: db) { phase, ms in
            phaseMarks.items.append("\(phase)=\(ms)ms")
        }
        let producer = selectedModelID == modelId ? informationTurnProducer?() : nil
        let rootIDs = try ChatInformationRules.requestedRootIDs(
            from: json, clientIdentityID: clientIdentityID)
        // The turn this block is attached to: the genuine information need, never the
        // trailing block. A client that appends its own compaction summary after the
        // question leaves the summary as the last `user` message; attaching there
        // writes the IS context into the very block the client is about to replace.
        // The need index is also the stable mid-chain position the engine already
        // committed, so the frozen block replays byte-identical and the prefix holds.
        // Falling back to the trailing user covers only an array with no question.
        let target = needIndex
            ?? messages.lastIndex(where: { $0.object?["role"]?.string == "user" })
        let turnText = target.flatMap { messages[$0].object?["content"]?.messageText } ?? query
        // The occurrence the block is rendered into. A nil target appends a new
        // message at the end, so its index is the original message count.
        let contextIndex = target ?? messages.count
        // Stage: Information Resolution + Context Freeze (retrieval, frozen
        // block validation/refresh, and the per-turn [IS] trace).
        let resolved: InformationResolution
        if refineMode != nil {
            resolved = Self.refinementResolution(
                infoSession: infoSession, perfMark: perfMark)
        } else {
            resolved = try resolveInformationContext(
                db: db, loop: loop, phaseMarks: phaseMarks,
                infoSession: infoSession, clientIdentityID: clientIdentityID,
                query: query, rootIDs: rootIDs, eligibility: eligibility,
                producerIdentity: producer?.identity ?? .absent,
                turnText: turnText, contextIndex: contextIndex, target: target,
                perfMark: perfMark)
        }
        let candidateResolution = resolved.candidateResolution
        let snapshot = resolved.snapshot
        let context = resolved.context
        let refreshedFrozen = resolved.refreshedFrozen
        RuntimeTraceLogger.shared.trace("[PERF] prepare " + perfMarks.joined(separator: " "))

        // Stage: Turn Adoption (lineage, chat row, ledger identity).
        var turn = try adoptInformationTurn(
            db: db, loop: loop, infoSession: infoSession,
            clientIdentityID: clientIdentityID, query: query,
            selectedModelID: selectedModelID, producer: producer,
            candidateResolution: candidateResolution, snapshot: snapshot,
            eligibility: eligibility, declaration: declaration,
            auxDeclared: auxDeclared, transcriptAuxiliary: embeddedQuestion != nil,
            rootIDs: rootIDs, toolCont: toolCont)
        // Stage: Rendering & Substitution (contract, IS block injection, digest chain).
        let augmented = renderInformationTurn(
            db: db, messages: messages, infoSession: infoSession,
            context: context, target: target, contextIndex: contextIndex,
            needIndex: needIndex, snapshot: snapshot,
            candidateResolution: candidateResolution,
            refreshedFrozen: refreshedFrozen, selectedModelID: selectedModelID,
            wire: wire, contractOrigin: contractOrigin,
            refineMode: refineMode,
            diagnosticRequestID: diagnosticRequestID, turn: &turn)
        return (augmented, turn)
    }

    /// Retrieval plus the frozen-occurrence decision for one turn.
    private struct InformationResolution {
        let candidateResolution: InformationLoop.Resolution
        let snapshot: ISContextLedger.Snapshot
        let context: String
        let refreshedFrozen: Bool
    }

    /// `/is-refine` turns do not consume the old store: the context block is
    /// never injected (see `renderInformationTurn`), so the retrieval scan
    /// (measured [IS_PHASE] roots→settlements ≈ 2 s per call) and the frozen
    /// snapshot it feeds are unused work. Hand the turn the same empty
    /// resolution the reuse-only fallback uses — adoption and the digest
    /// chain still run, which is what the refinement session needs.
    private static func refinementResolution(
        infoSession: String, perfMark: (String) -> Void
    ) -> InformationResolution {
        perfMark("resolve")
        perfMark("render")
        perfMark("freeze")
        let empty = InformationLoop.Resolution(
            demandID: "", stateID: nil, reused: false, hits: [],
            inputDigest: "", resultSHA256: "", retrievalSettlementID: "",
            itemIDs: [])
        RuntimeTraceLogger.shared.trace(
            "[IS] contextInject scope=\(RuntimeTraceLogger.short(infoSession))"
                + " index=tail block_index=0 bytes=0 candidateBytes=0 replay=0 reason=refine")
        return InformationResolution(
            candidateResolution: empty,
            snapshot: ISContextLedger.Snapshot(
                block: "", resolution: empty, isReplay: false, candidateChanged: false),
            context: "", refreshedFrozen: false)
    }

    /// Stage: Information Resolution + Context Freeze.
    ///
    /// Resolves the demand against the IS (or degrades to reuse-only when the
    /// resolve fails on an already-answered question), then decides what bytes
    /// this occurrence renders: a replay of its frozen block, today's candidate,
    /// or a refresh when the frozen demand can no longer settle. All trace lines
    /// and perf marks of this stage are emitted here in their original order.
    private func resolveInformationContext(
        db: ESISDatabase,
        loop: InformationLoop,
        phaseMarks: ISPhaseMarks,
        infoSession: String,
        clientIdentityID: String,
        query: String,
        rootIDs: [String],
        eligibility: ESISDatabase.ChatTurnEligibility,
        producerIdentity: SettlementIdentityBinding.Identity,
        turnText: String,
        contextIndex: Int,
        target: Int?,
        perfMark: (String) -> Void
    ) throws -> InformationResolution {
        // The bytes this occurrence already committed, if any. Retrieval still
        // runs: a repeated question must reach generation when the space moved on
        // (ResponsesAnswerReuseHTTPTests pins that). What must NOT happen is this
        // resolve retiring the demand those committed bytes settle against.
        let held = Self.contextFreezingEnabled
            ? ISContextLedger.shared.frozenSnapshot(
                scope: infoSession, userText: turnText, index: contextIndex)
            : nil
        // A freeze may only be replayed while its demand can still be advanced.
        // A row another request retired (or one the durable store handed back
        // after it was superseded) would replay bytes that can never settle, so
        // it is dropped here and the occurrence re-earned below.
        let retained = held.flatMap { frozen -> String? in
            guard let row = try? db.informationDemand(demandID: frozen.resolution.demandID),
                  row.state == "RESOLVED" || row.state == "ADVANCED"
            else { return nil }
            return frozen.resolution.demandID
        }
        // A settled answer is served from the IS, not from this retrieval. If
        // the resolve fails while the exact question already has a valid
        // answered demand, keep the turn so the reuse gate can still serve it.
        // Degrading to turn=nil here used to skip the gate and regenerate on a
        // loaded runner (#506); the fallback reads only the answer's own
        // settlement chain and never relaxes a reuse guard.
        var reuseOnlyFallback = false
        let candidateResolution: InformationLoop.Resolution
        do {
            // Exclude this demand's own footprint from the freshness snapshot:
            // its answered settlement summaries plus its own question rows and
            // the assistant output under them, answered or not (a tool loop's
            // narration is its own output, not new knowledge). New information
            // in any other session, file, or settlement remains part of the
            // demand, so the reuse gate still sees a genuinely changed scope.
            let reuseExclusions = try loop.answerReuseExclusions(
                sessionID: infoSession, query: query)
            perfMark("excl")
            candidateResolution = try loop.resolve(.init(
                sessionID: infoSession, clientIdentityID: clientIdentityID,
                query: query, rootIDs: rootIDs,
                includeRoots: clientIdentityID == ESISDatabase.ownerNamespace,
                includeChat: true,
                chatSessionIDs: [], excludeItemIDs: reuseExclusions,
                excludedChatSessionIDs: [infoSession], limit: 30,
                retainingDemandID: retained))
        } catch let error as ESISDatabase.DatabaseError {
            candidateResolution = try Self.reuseOnlyResolution(
                loop: loop, after: error, sessionID: infoSession, query: query,
                rootIDs: rootIDs, identity: producerIdentity)
            reuseOnlyFallback = true
        } catch let error as ESISDatabase.InformationDemandError {
            candidateResolution = try Self.reuseOnlyResolution(
                loop: loop, after: error, sessionID: infoSession, query: query,
                rootIDs: rootIDs, identity: producerIdentity)
            reuseOnlyFallback = true
        }
        perfMark("resolve")
        RuntimeTraceLogger.shared.trace(
            "[IS_PHASE] scope=\(RuntimeTraceLogger.short(infoSession)) "
                + phaseMarks.items.joined(separator: " "))
        let candidate = loop.contextBlock(candidateResolution)
        // The prompt carries the consumption contract and this turn's retrieval,
        // nothing else from the IS. The project brief is a retrieval source — one
        // of the layers keyword search reads (brief paragraph, digest, full text,
        // keys) — not a preamble every request has to pay for. An index of it here
        // is IS content the model cannot use without asking anyway, and it shifts
        // the prefix whenever the brief is re-recorded.
        perfMark("render")
        var snapshot = reuseOnlyFallback
            ? ISContextLedger.Snapshot(
                block: "", resolution: candidateResolution,
                isReplay: false, candidateChanged: false)
            : (Self.contextFreezingEnabled
                ? ISContextLedger.shared.stabilize(
                    scope: infoSession, userText: turnText, index: contextIndex,
                    block: candidate, resolution: candidateResolution)
                : ISContextLedger.Snapshot(
                    block: candidate, resolution: candidateResolution,
                    isReplay: false, candidateChanged: false))
        var refreshedFrozen = false
        // Owner ruling 2026-12-11: a frozen block is replaced at a question
        // boundary, never mid-loop. A new question is a new occurrence (new key),
        // so it freezes from today's retrieval anyway; the same question replays
        // the bytes it was rendered with even when the space has moved, because
        // the model already read them and the demand they settle against is the
        // one they were rendered for. Rewriting there re-prefills every message
        // after the question — 82 of 93 in a live zcode loop (lcp=10) for a
        // +362 B edit. The one remaining reason to refresh is a demand that can
        // no longer settle: those bytes would bind a settlement to a dead demand.
        if !reuseOnlyFallback, held != nil, retained == nil {
            snapshot = ISContextLedger.shared.refresh(
                scope: infoSession, userText: turnText, index: contextIndex,
                block: candidate, resolution: candidateResolution)
            refreshedFrozen = true
        }
        perfMark("freeze")
        let context = snapshot.block
        // One readable line per turn: the landed index is the fact that decides
        // whether the committed prefix drifts — a mid-chain index sits inside
        // what the engine already rendered, `tail` does not.
        let targetIndex = target.map { String($0) } ?? "tail"
        let candidateDemandID = candidateResolution.demandID.isEmpty ? "none" : candidateResolution.demandID
        let renderedDemandID = snapshot.resolution.demandID.isEmpty
            ? "none" : snapshot.resolution.demandID
        let demandOrigin = Self.contextFreezingEnabled
            ? "rendered_snapshot" : "current_candidate"
        // Six-character compression: scope and demand are 32/64-bit hex, so the
        // full form only lengthens the line; when equal, keep one copy.
        let shortRenderedDemand = RuntimeTraceLogger.short(renderedDemandID)
        let shortCandidateDemand = RuntimeTraceLogger.short(candidateDemandID)
        var traceFields = [
            "[IS] contextInject scope=\(RuntimeTraceLogger.short(infoSession))",
            "index=\(targetIndex)",
            "block_index=\(contextIndex)",
            "bytes=\(context.utf8.count)",
            "candidateBytes=\(candidate.utf8.count)",
            "replay=\(snapshot.isReplay ? 1 : 0)",
            "demand=\(shortRenderedDemand)",
            "demand_origin=\(demandOrigin)"
        ]
        if refreshedFrozen { traceFields.append("frozenRefresh=1") }
        if shortCandidateDemand != shortRenderedDemand {
            traceFields.append("candidate_demand=\(shortCandidateDemand)")
        }
        if snapshot.candidateChanged { traceFields.append("frozenStale=1") }
        // A source that dropped out of the retrieval (unreadable, or its bytes
        // no longer match the index) moves the demand basis and silently
        // changes the block. Without these two counts the only trace of that
        // was the candidate demand id changing on the next line.
        if !candidateResolution.unavailableSourceIDs.isEmpty {
            traceFields.append(
                "sources_unavailable=\(candidateResolution.unavailableSourceIDs.count)")
        }
        if !candidateResolution.changedSourceIDs.isEmpty {
            traceFields.append(
                "sources_changed=\(candidateResolution.changedSourceIDs.count)")
        }
        if eligibility == .internalOperation { traceFields.append("eligibility=internal") }
        RuntimeTraceLogger.shared.trace(traceFields.joined(separator: " "))

        return InformationResolution(
            candidateResolution: candidateResolution, snapshot: snapshot,
            context: context, refreshedFrozen: refreshedFrozen)
    }

    /// Stage: Turn Adoption.
    ///
    /// Resolves lineage before creating the pending chat row (a failed
    /// state/position read must not fork a new root or strand a row), adopts an
    /// open round's row when one exists, appends the user row otherwise, and
    /// binds the ledger identity this turn settles under.
    private func adoptInformationTurn(
        db: ESISDatabase,
        loop: InformationLoop,
        infoSession: String,
        clientIdentityID: String,
        query: String,
        selectedModelID: String,
        producer: InformationTurnProducer?,
        candidateResolution: InformationLoop.Resolution,
        snapshot: ISContextLedger.Snapshot,
        eligibility: ESISDatabase.ChatTurnEligibility,
        declaration: (identity: ESISDatabase.DeclaredSourceIdentity, key: String?),
        auxDeclared: Bool,
        transcriptAuxiliary: Bool,
        rootIDs: [String],
        toolCont: Bool
    ) throws -> InformationTurn {
        // Persist only this turn's user text, not the whole request envelope:
        // re-storing the accumulated history would make every later retrieval
        // return the same duplicated block. The row starts ineligible and is
        // promoted only when this turn's reply is committed; a declared
        // internal operation never becomes eligible at all.
        // Resolve lineage before creating the pending chat row. A failed
        // state/position read must not silently fork a new root or strand a row.
        let parent = try db.currentChatStateID(sessionID: infoSession)
        let position: Int
        if let parent {
            guard let parentPosition = try db.executionStatePosition(parent) else {
                throw ESISDatabase.DatabaseError.sql(
                    "prepareInfoTurn: parent state has no position")
            }
            let (nextPosition, overflow) = parentPosition.addingReportingOverflow(1)
            guard !overflow else {
                throw ESISDatabase.DatabaseError.sql(
                    "prepareInfoTurn: parent position overflow")
            }
            position = nextPosition
        } else {
            position = 0
        }

        // Every turn gets its own row, except when the round is still open: a leg
        // re-sends the round's question, and a client that does not mark its leg
        // as a continuation re-sends it too. Both adopt that round's row and
        // request id instead of appending a second question. One round keeps one
        // question/answer pair, which is what the digest ledger counts.
        //
        // A live turn that may later be digested needs its user and assistant
        // rows joined by the ledger's request_id — the scheduler's source
        // verification refuses unpaired rows. Only ordinary turns can reach the
        // ledger, so internal bookkeeping keeps request_id NULL.
        var adopted: (userMessageID: Int64, requestID: String?)?
        if eligibility == .ordinary {
            adopted = try db.openRoundRow(sessionID: infoSession, question: query)
        }
        let liveRequestID: String? = adopted?.requestID ?? (
            Self.digestPrefixSubstitutionEnabled && eligibility == .ordinary
                ? "live-\(UUID().uuidString.lowercased())" : nil)
        let userMessageID: Int64
        if let adopted {
            userMessageID = adopted.userMessageID
            RuntimeTraceLogger.shared.trace(
                "[ROUND_ADOPT] session=\(RuntimeTraceLogger.short(infoSession)) "
                    + "user_row=\(adopted.userMessageID) action=same_pair")
        } else {
            userMessageID = try db.appendChatMessage(
                sessionID: infoSession, role: "user", content: query,
                model: selectedModelID, createdAt: Date(), eligibility: eligibility,
                requestID: liveRequestID)
        }
        guard userMessageID > 0 else {
            throw ESISDatabase.DatabaseError.sql(
                "prepareInfoTurn: appendChatMessage returned an invalid row ID")
        }
        // The producer fingerprint can be absent while the turn still runs
        // (e.g. an MLX snapshot whose weight identity cannot be resolved).
        // `producer?.modelIdentity ?? modelId` then recorded an EMPTY model,
        // which is why chat settlements and failed begins described the same
        // engine with different identities. Fall back to the protocol model id.
        let producerModelIdentity = producer?.modelIdentity ?? ""
        var turn = InformationTurn(
            db: db, loop: loop, sessionID: infoSession,
            clientIdentityID: clientIdentityID, query: query,
            modelID: selectedModelID,
            userMessageID: userMessageID,
            candidateResolution: candidateResolution,
            renderedResolution: snapshot.resolution,
            modelIdentity: producerModelIdentity.isEmpty ? selectedModelID : producerModelIdentity,
            identity: producer?.identity ?? .absent,
            parentStateID: parent, position: position,
            eligibility: eligibility,
            sourceIdentity: declaration.identity,
            operationKey: declaration.key,
            requestID: liveRequestID,
            auxDeclared: auxDeclared,
            transcriptAuxiliary: transcriptAuxiliary,
            rootIDs: rootIDs,
            toolCont: toolCont)
        turn.renderedBlockMatchesCandidate = !snapshot.candidateChanged

        return turn
    }

    /// Stage: Rendering & Substitution.
    ///
    /// Attaches the owner consumption contract, injects the IS block at the
    /// turn's target index, records the pre-substitution snapshot on the turn,
    /// then runs the digest-prefix substitution gate (fail-open). Returns the
    /// message array the engine sees.
    private func renderInformationTurn(
        db: ESISDatabase,
        messages: [JSONValue],
        infoSession: String,
        context: String,
        target: Int?,
        contextIndex: Int,
        needIndex: Int?,
        snapshot: ISContextLedger.Snapshot,
        candidateResolution: InformationLoop.Resolution,
        refreshedFrozen: Bool,
        selectedModelID: String,
        wire: String,
        contractOrigin: String?,
        refineMode: String?,
        diagnosticRequestID: String?,
        turn: inout InformationTurn
    ) -> [JSONValue] {
        // Rendering array only: `original` keeps the client bytes for anchoring,
        // `augmented` is what the engine sees. The contract is attached before the
        // pre-substitution snapshot so a post-admission re-render reproduces it.
        // A `/is-refine` turn gets the refinement protocol in the same slot.
        let contracted: [JSONValue]
        if let refineMode {
            contracted = Self.refiningProtocolMessages(messages, mode: refineMode)
        } else {
            contracted = Self.consumingContractMessages(
                messages, additions: Self.ownerContractAdditions(db),
                origin: contractOrigin)
        }
        // A refinement turn does not consume the old store: the retrieval the
        // `/is-refine` text pulled out of the IS is not material for it, so no
        // IS context block is injected. Digest substitution and tool-leg
        // folding below stay as they are.
        var augmented = refineMode == nil
            ? Self.injectingContextBlock(
                context, at: target, into: contracted, sessionID: infoSession)
            : contracted
        if MessageSignatureDiagnostics.enabled, let diagnosticRequestID {
            MessageSignatureDiagnostics.record(
                stage: "B2", requestID: diagnosticRequestID,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(infoSession), messages: augmented, previousMessages: messages,
                fields: [
                    "information_session_fingerprint": MessageSignatureDiagnostics.fingerprint(infoSession) ?? "none",
                    "applied": !context.isEmpty,
                    "target_index": target.map { $0 as Any } ?? NSNull(),
                    "context_index": contextIndex,
                    "context_bytes": context.utf8.count,
                    "replay": snapshot.isReplay,
                    "frozen_refresh": refreshedFrozen,
                    "demand_fingerprint": MessageSignatureDiagnostics.fingerprint(
                        snapshot.resolution.demandID) ?? "none",
                    "candidate_demand_fingerprint": MessageSignatureDiagnostics.fingerprint(
                        candidateResolution.demandID) ?? "none",
                ])
        }
        // The digest chain replaces the settled history only after the ordinary
        // rendering is complete, so every existing attachment (frozen replay,
        // current context block) is either kept in the frontier slice or
        // deliberately discarded with the history it belonged to.
        let diagnosticsEnabled = MessageSignatureDiagnostics.enabled
            && diagnosticRequestID != nil
        let diagnosticPreSubstitution = diagnosticsEnabled ? augmented : nil
        var substitutionAttempted = false
        var substitutionReturned = false
        var substitutionChanged = false
        var substitutionFailed = false
        if Self.digestPrefixSubstitutionEnabled, let needIndex {
            // Carry the pre-substitution snapshot so the handler can refresh
            // coverage after admission (the previous turn's warm digest lands
            // while this request waits for the permit).
            turn.presubstitution = PresubstitutionRender(
                original: messages, augmented: augmented, needIndex: needIndex)
            if diagnosticsEnabled { substitutionAttempted = true }
            do {
                let rendered = try digestSubstitutedMessages(
                    db: db, sessionID: infoSession,
                    original: messages, messages: augmented, needIndex: needIndex,
                    declaredDefaultKeep: selectedModelID == modelId
                        ? digestCompactionDefaultKeep : 2,
                    windowTokens: ModelContextWindow.tokens(for: selectedModelID),
                    wire: wire)
                if let substituted = rendered {
                    RuntimeTraceLogger.shared.trace(
                        "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(infoSession)) "
                            + "substituted=1 messages=\(substituted.count)")
                    Self.traceRenderedShape(
                        sessionID: infoSession, rendered: substituted, emit: true)
                    if diagnosticsEnabled {
                        substitutionReturned = true
                        substitutionChanged = substituted != augmented
                    }
                    augmented = substituted
                }
            } catch {
                if diagnosticsEnabled { substitutionFailed = true }
            }
        }
        if diagnosticsEnabled, let diagnosticRequestID,
           let diagnosticPreSubstitution {
            MessageSignatureDiagnostics.record(
                stage: "B3", requestID: diagnosticRequestID,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(infoSession), messages: augmented,
                previousMessages: diagnosticPreSubstitution,
                fields: [
                    "enabled": Self.digestPrefixSubstitutionEnabled,
                    "attempted": substitutionAttempted,
                    "render_returned": substitutionReturned,
                    "applied": substitutionChanged,
                    "render_error": substitutionFailed,
                    "need_index": needIndex.map { $0 as Any } ?? NSNull(),
                ])
        }

        return augmented
    }



    /// Mounts the rendered IS block at the turn's target index and replays every
    /// other committed frozen block byte-identically. Composition only: the
    /// element count changes only when there is no target and the block is
    /// non-empty (append), exactly as before.
    ///
    /// The block goes IN FRONT of the question, not behind it. Behind it, the
    /// last bytes the model reads are protocol prose rather than a request:
    /// a 35B with thinking forced off answered exactly that way — "No response
    /// requested." after an 82 s prefill (01a25630, 2026-12-08 23:05), while
    /// the same prompt shape produced 24 tool calls two hours earlier. The
    /// ledger key is the raw user text, so this is composition only: the frozen
    /// block, its replay and the prefix stay as they were.
    ///
    /// The block must not be re-retrieved per turn into a committed message:
    /// the engine reuses its prefix only while every rendered message stays
    /// byte-identical, and a fresh block forces a full cold prefill
    /// (mode=cold, cacheHitTokens=0). Older user turns already carry their
    /// frozen block in the engine's ledger, so replay exactly what was
    /// committed for them.
    static func injectingContextBlock(
        _ block: String,
        at target: Int?,
        into messages: [JSONValue],
        sessionID: String
    ) -> [JSONValue] {
        var augmented = messages
        func attach(_ text: String, at index: Int) {
            guard !text.isEmpty, var object = augmented[index].object,
                let content = object["content"]
            else { return }
            // The block goes in front of the message's own text in whatever form
            // the content already has: a string stays a string, a part array gets
            // one leading text part and keeps its other parts. Both sides of the
            // injection point read `messageText`, which is the same bytes either
            // way (IS frozen key / engine prefix).
            object["content"] = TurnDigestRendering.prefixingContent(content, with: text)
            augmented[index] = .object(object)
        }
        if contextFreezingEnabled {
            let ledger = ISContextLedger.shared
            for index in augmented.indices {
                guard index != target,
                    augmented[index].object?["role"]?.string == "user",
                    let text = augmented[index].object?["content"]?.messageText,
                    let replay = ledger.frozenBlock(
                        scope: sessionID, userText: text, index: index)
                else { continue }
                attach(replay, at: index)
            }
        }
        if let target {
            attach(block, at: target)
        } else if !block.isEmpty {
            augmented.append(
                .object(["role": .string("user"), "content": .string(block)]))
        }
        return augmented
    }

    /// Does the array carry a conversation element — an assistant or tool message
    /// with text? A title/suggestion request is system + question only; a real
    /// turn (including a tool-loop continuation) always carries one.
    nonisolated static func carriesConversation(_ messages: [JSONValue]) -> Bool {
        ChatInformationRules.carriesConversation(messages)
    }

    /// A one-shot question asked beside the conversation: the client's title or
    /// suggestion call. Three structural readings decide it on their own — no
    /// tool list, no conversation element, and a leading surface that differs
    /// from the session's. The tool list and the conversation element are what
    /// separate it from a real turn that follows a client-side compaction: the
    /// compacted prompt also has a different surface and few messages, but an
    /// agent's turn still carries one of the two.
    ///
    /// A session's first request has no surface to compare against, so a
    /// suggestion call that opens its own session matches its own baseline. The
    /// transcript it carries — or a repeat of the question the session just
    /// stored, when a bounded baseline was evicted — is the supplement there: a
    /// message that hands over the history (`User:`/`Assistant:` lines or a
    /// `<conversation>` block) is not a user question, and it keeps neither the
    /// IS block nor a turn (minimax 2026-12-11 17:28:25 booked one as turn 1).
    /// Neither supplement is an entry on its own, and the question text is never
    /// a substitute for the structural readings.
    nonisolated static func isSideCall(
        messages: [JSONValue], tools: [JSONValue]?, surfaceMatches: Bool,
        firstSighting: Bool = false, carriesTranscript: Bool = false,
        repeatsStoredQuestion: Bool = false
    ) -> Bool {
        ChatInformationRules.isSideCall(
            messages: messages,
            tools: tools,
            surfaceMatches: surfaceMatches,
            firstSighting: firstSighting,
            carriesTranscript: carriesTranscript,
            repeatsStoredQuestion: repeatsStoredQuestion)
    }
}
