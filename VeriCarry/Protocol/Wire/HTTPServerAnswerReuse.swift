import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {

    // MARK: - Automatic Information-Space answer reuse (zero model call)

    /// A settled answer the Information Space can serve for this turn.
    struct ReusableAnswer {
        let text: String
        let settlementID: String
        let demandID: String
        let sourceStateID: String
        let riskNotices: [SettlementRiskNotice]
    }

    /// The `vericarry` block for a zero-call reuse. Payload/freshness findings ride
    /// with the result: the client sees that the basis moved without the text
    /// being regenerated. Only a missing record or empty value is not served.
    func reuseVericarryBlock(_ reuse: ReusableAnswer) -> [String: Any] {
        var block: [String: Any] = [
            "answer_reuse": true,
            "model_calls": 0,
            "settlement_id": reuse.settlementID,
            "demand_id": reuse.demandID,
            "source_state_id": reuse.sourceStateID,
        ]
        if !reuse.riskNotices.isEmpty {
            block["risk_notices"] = reuse.riskNotices.map {
                [
                    "code": $0.code,
                    "settlement_id": $0.settlementID,
                    "detail": $0.detail,
                ]
            }
        }
        return block
    }

    /// Reuse instead of calling the model is the product behaviour, so the switch
    /// is on by default. `VERICARRY_IS_ANSWER_REUSE=0` is the diagnostic
    /// off-switch: it proves a reading came from the model rather than from the
    /// Information Space.
    static var isAnswerReuseEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_IS_ANSWER_REUSE"] != "0"
    }

    /// Prefix-stable Information-Space injection is on by default.
    /// `VERICARRY_IS_CONTEXT_FREEZE=0` restores the per-turn fresh block, the
    /// diagnostic channel that proves a `mode=cold` reading came from the
    /// drifting block rather than from something else.
    static var contextFreezingEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_IS_CONTEXT_FREEZE"] != "0"
    }

    /// Render settled history as the stored digest chain instead of the original
    /// turn text, and schedule a digest for each settled live turn. On by
    /// default: digest-grounded rendering is the product direction, and the
    /// ledger gate plus bounded fail-open keep it safe — no settled digest
    /// falls back to raw rendering, byte-identical to the unsubstituted path.
    /// `VERICARRY_DIGEST_PREFIX_SUBSTITUTION=0` restores raw rendering for
    /// diagnostics. Compaction (`VERICARRY_DIGEST_COMPACTION_KEEP`) stays default
    /// 0 = full digest chain; the triggered-compaction path is research-gated
    /// pending the key-anchored-brief quality gate.
    static var digestPrefixSubstitutionEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_DIGEST_PREFIX_SUBSTITUTION"] != "0"
    }

    /// Rebuild the vanished history from IS at the fork the client creates when
    /// it compacts its own array, and replace the client's own prose summary
    /// with it. Built once per compaction and frozen, so every later request
    /// replays the same bytes: the digest substitution and the increment then
    /// carry it forward without moving the prefix. On by default;
    /// `VERICARRY_FORK_REBUILD=0` turns it off for an A/B on one session.
    static var forkRebuildEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_FORK_REBUILD"] != "0"
    }

    /// Answer the client's compaction request from IS instead of calling a model.
    /// On by default; `VERICARRY_COMPACT_ANSWER=0` restores forwarding the prompt
    /// upstream (and then the fork replaces the prose it comes back with).
    static var compactAnswerEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_COMPACT_ANSWER"] != "0"
    }

    /// Replace the client's own compaction prose with the rebuilt history.
    ///
    /// The client's compaction summary is recognised by its own fixed preamble
    /// ("Another language model started to solve this problem…"), not by a
    /// ledger lookup. The ledger is the wrong oracle: the summary is recorded as
    /// a turn (its sha is the answer of the compaction call and, on the resumed
    /// turn, the question), so "not settled" would skip it while a 1,000-character
    /// AGENTS.md instruction block — never a question — would be the first
    /// candidate and get overwritten instead (measured on session 01a24438,
    /// 2026-12-06 23:10 CST).
    ///
    /// Position: the client appends the summary AFTER the in-flight question, so
    /// at the fork it IS the last user message (index == needIndex). Later turns
    /// append behind it and the same occurrence (scope, index, text sha) replays
    /// the frozen bytes, so the prefix the engine committed never moves.
    // internal (not private): digestSubstitutedCore in HTTPServerDigestRendering.swift calls this.
    static func rebuildCompactedSummary(
        db: ESISDatabase, sessionID: String, original: [JSONValue],
        messages: inout [JSONValue], needIndex: Int, forked: Bool
    ) -> (index: Int, chars: Int, replay: Bool)? {
        guard needIndex >= 0, !original.isEmpty else { return nil }
        let scope = "is-rebuild:" + sessionID
        // The summary rides AFTER the genuine question, so at the fork it sits
        // past needIndex. Scan the whole array, keyed by the preamble; a real
        // question never carries it.
        for index in stride(from: original.count - 1, through: 0, by: -1) {
            guard original.indices.contains(index),
                original[index].object?["role"]?.string == "user"
            else { continue }
            let raw = original[index].object?["content"]?.questionText ?? ""
            // Our own block, written by the compaction answer: those bytes are
            // already what the engine committed, so the fork keeps them. A size
            // floor would drop a block that is only a state head, which is the
            // one case where the fork has nothing else to carry.
            if Self.isRebuildBlock(raw) { return nil }
            guard Self.isClientCompactionSummary(raw) else { continue }
            let sha = TurnDigestText.sourceSHA256(raw)
            if let hit = try? db.loadRenderSnapshot(
                scope: scope, index: index, userTextSHA256: sha)
            {
                if replaceContent(of: &messages, at: index, with: hit.block) {
                    return (index, hit.block.count, true)
                }
                return nil
            }
            guard forked else { continue }
            // First compaction: the whole settled history in one block. Later
            // ones: the previous block's bytes, untouched, plus the turns it did
            // not cover. Rewriting the earlier bytes would break the block's own
            // prefix, which is the only stability a rebuild can offer.
            let previous = try? db.latestRenderSnapshot(scope: scope)
            let after = previous.flatMap { Self.coveredThrough(in: $0.resolutionJSON) } ?? 0
            guard let step = try? db.forkRebuildBlock(
                sessionID: sessionID, afterTurn: after, maxChars: Self.forkRebuildMaxChars)
            else { continue }
            let block =
                after > 0 ? previous.map { $0.block + "\n" + Self.withoutHeader(step.block) }
                    ?? step.block : step.block
            guard !block.isEmpty else { continue }
            _ = try? db.saveRenderSnapshot(
                scope: scope, index: index, userTextSHA256: sha,
                block: block,
                resolutionJSON: "{\"covered_through\":\(step.coveredThrough)}")
            if replaceContent(of: &messages, at: index, with: block) {
                return (index, block.count, false)
            }
            return nil
        }
        return nil
    }

    static let forkRebuildMaxChars = 6000

    /// The watermark the previous block was built against. A missing or older
    /// row reads as zero, which rebuilds in full rather than appending twice.
    static func coveredThrough(in resolutionJSON: String) -> Int {
        guard
            let data = resolutionJSON.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let value = object["covered_through"] as? Int
        else { return 0 }
        return max(0, value)
    }

    /// A delta block keeps the fixed header so it can stand alone if it is the
    /// first one written for a scope; as an appendix the header is dropped.
    static func withoutHeader(_ block: String) -> String {
        guard block.hasPrefix(ESISDatabase.forkRebuildHeader) else { return block }
        return String(block.dropFirst(ESISDatabase.forkRebuildHeader.count))
            .trimmingCharacters(in: .newlines)
    }

    /// Our own rebuild block, as the client now carries it. Same scan as the
    /// client's prose: a user message that opens with this line is a carrier,
    /// never a question.
    static func isRebuildBlock(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .hasPrefix(ESISDatabase.forkRebuildHeader)
    }

    /// Where the compaction answer's own block is filed. It is not a client array
    /// position yet (the client decides that), so it cannot carry one: a negative
    /// index keeps it out of every per-position lookup while still letting the
    /// next answer read its watermark.
    static let compactionAnswerIndex = -1

    /// The answer to one client compaction request, composed from IS only.
    ///
    /// The client substitutes this text for its whole history, so it is the same
    /// carrier the fork would install — and the model call that used to write
    /// 4.5K of prose (14–46 s, 128–152K in tokens, nine times a day) disappears.
    /// Nothing here generates: digests are already settled, and the state head is
    /// read off the request's own tail.
    func compactionAnswerBlock(
        db: ESISDatabase, sessionID: String, messages: [JSONValue]
    ) -> String? {
        let scope = "is-rebuild:" + sessionID
        let state = Self.compactionStateLines(from: messages)
        let previous = try? db.latestRenderSnapshot(scope: scope)
        let after = previous.flatMap { Self.coveredThrough(in: $0.resolutionJSON) } ?? 0
        let step = try? db.forkRebuildBlock(
            sessionID: sessionID, afterTurn: after,
            maxChars: Self.forkRebuildMaxChars,
            stateHead: after == 0 ? state : [])
        let block: String?
        switch (after, previous, step) {
        case (0, _, let step?):
            block = step.block
        case (_, let previous?, let step?):
            let delta = Self.withoutHeader(step.block)
            block = ([previous.block, delta] + state.map { "状态: " + $0 })
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        case (_, let previous?, nil):
            block = previous.block + state.map { "\n状态: " + $0 }.joined()
        default:
            block = nil
        }
        guard let block, !block.isEmpty else { return nil }
        let covered =
            step?.coveredThrough
            ?? previous.flatMap { Self.coveredThrough(in: $0.resolutionJSON) } ?? 0
        _ = try? db.saveRenderSnapshot(
            scope: scope, index: Self.compactionAnswerIndex,
            userTextSHA256: TurnDigestText.sourceSHA256(block), block: block,
            resolutionJSON: "{\"covered_through\":\(covered),\"kind\":\"compact_answer\"}")
        RuntimeTraceLogger.shared.trace(
            "[COMPACT_ANSWER] session=\(RuntimeTraceLogger.short(sessionID))"
                + " chars=\(block.count) covered=t\(covered) after=t\(after)"
                + " state=\(state.count) model_calls=0")
        return block
    }

    /// The live facts the array tail is about to lose: where this window runs,
    /// what it did last, and which tool is in flight. Everything older is in the
    /// block's turn lines; these three are the only things IS does not hold.
    static func compactionStateLines(from messages: [JSONValue]) -> [String] {
        var lines: [String] = []
        if let cwd = messages.lazy.reversed()
            .compactMap({ tag("cwd", in: $0.object?["content"]?.messageText ?? "") }).first
        {
            lines.append("cwd=" + cwd)
        }
        if let last = messages.last(where: {
            $0.object?["role"]?.string == "assistant"
        })?.object?["content"]?.messageText, !last.isEmpty {
            lines.append("上一步：" + clip(last, 200))
        }
        var names: [String] = []
        for message in messages.suffix(8) {
            guard let object = message.object else { continue }
            for call in object["tool_calls"]?.array ?? [] {
                if let name = call.object?["function"]?.object?["name"]?.string {
                    names.append(name)
                }
            }
            if object["type"]?.string == "function_call", let name = object["name"]?.string {
                names.append(name)
            }
        }
        if !names.isEmpty {
            lines.append("在跑：" + Array(names.suffix(3)).joined(separator: ","))
        }
        return Array(lines.prefix(4))
    }

    static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
            let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        let value = text[open.upperBound..<close.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
    }


    /// Which wire this request arrived on, read off its own fields rather than off
    /// a header: `input` is Responses, `prompt` is Completions, a top-level
    /// `system` beside `messages` is Anthropic Messages, and `messages` alone is
    /// chat. A reading for the shape report; no code path branches on it.
    ///
    /// A Messages request without a top-level `system` (a client that carries
    /// its system prompt only as message entries) looks exactly like chat in the
    /// body, so the wire's own `anthropic-version` header decides that case: an
    /// Anthropic client always sends it, an OpenAI chat client never does.
    static func wireName(
        json: [String: Any],
        headers: [String: String] = [:]
    ) -> String {
        if json["input"] != nil { return "responses" }
        if json["prompt"] != nil { return "completions" }
        if json["system"] != nil, json["messages"] != nil { return "messages" }
        if json["messages"] != nil,
           headers["anthropic-version"] != nil {
            return "messages"
        }
        if json["messages"] != nil { return "chat" }
        return "unknown"
    }

    /// The client's own compaction summary: a user message that opens with this
    /// sentence is the carrier the fork must replace, never a real question. The
    /// opener is a registered shape, not a literal here.
    static func isClientCompactionSummary(_ text: String) -> Bool {
        AgentShapeTable.shared.isNonQuestion(text)
    }

    /// The client's own compaction request. It is served like any completion,
    /// but it is not a conversation turn: its "question" is the compactor's
    /// instruction and its "answer" is the summary that replaces the history.
    static func isClientCompactionRequest(_ text: String) -> Bool {
        AgentShapeTable.shared.opensCompactionRequest(text)
    }

    /// Why a `user` block is not the turn's question, or that it is.
    enum UserBlockKind: String {
        case question
        /// An earlier question the client re-sent with the history.
        case turn
        /// A client envelope block this build strips by tag.
        case carrierTag = "carrier_tag"
        /// A registered non-question opener: a client's compaction summary.
        case carrierPrefix = "carrier_prefix"
        /// Our own rebuilt prefix.
        case rebuildBlock = "rebuild_block"
        /// A summary-sized block behind the last candidate: the client compacted
        /// its own array and worded the summary with an opener the table does not
        /// know yet.
        case trailingSummary = "trailing_summary"
        /// A harness-injected runtime reminder for the turn that is already
        /// running (MiniMax's "[runaway guard]"). It rides as a `user` block but
        /// asks nothing, so the turn keeps the question it already has.
        case runtimeReminder = "runtime_reminder"
    }

    /// A block this big, appended directly behind the candidate it summarizes, is
    /// the client's own compaction summary. Size alone is not enough: a long
    /// pasted question is normally preceded by an assistant turn, and demoting on
    /// size alone settled that turn onto the previous question.
    static let trailingSummaryChars = 1500

    /// Classify every `user` block by the rule that claimed it, then pick the turn's
    /// question. One pass of rules, one answer, used by the render path and by the
    /// `[SHAPE]` line — no second opinion.
    ///
    /// Order is the contract:
    /// 1. a block that is nothing but envelope tags is a carrier, wherever it sits;
    /// 2. a registered opener is a carrier (a client's compaction summary, our block);
    /// 3. a block that declares itself a runtime reminder for the current turn is a
    ///    carrier, not a demand: the in-flight round keeps its own question;
    /// 4. of what is left, the last one is the question — unless it is summary-sized
    ///    and has an earlier candidate behind it, in which case it is a summary with
    ///    an unknown opener and is demoted. Demoting settles the turn onto the block
    ///    before it instead of onto the summary, which is the one mis-settle that
    ///    writes a garbage turn into the digest chain.
    nonisolated static func userBlockKinds(
        in messages: [JSONValue]
    ) -> (kinds: [Int: UserBlockKind], question: Int?) {
        let carriers = AgentShapeTable.shared.nonQuestionPrefixes
        var kinds: [Int: UserBlockKind] = [:]
        var candidates: [Int] = []
        for (index, message) in messages.enumerated() {
            guard message.object?["role"]?.string == "user" else { continue }
            let text = message.object?["content"]?.questionText ?? ""
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if InformationLoop.envelopeStripped(text).isEmpty {
                kinds[index] = .carrierTag
            } else if carriers.contains(where: { body.hasPrefix($0) }) {
                kinds[index] = .carrierPrefix
            } else if AgentShapeTable.shared.isRuntimeReminder(text) {
                kinds[index] = .runtimeReminder
            } else if isRebuildBlock(text) {
                kinds[index] = .rebuildBlock
            } else {
                candidates.append(index)
            }
        }
        while candidates.count > 1, let last = candidates.last {
            let size = (messages[last].object?["content"]?.questionText ?? "").count
            guard size >= trailingSummaryChars else { break }
            // The summary is appended right behind the question it replaces. Any
            // other predecessor (an assistant turn, an envelope block) means this
            // is a long question, which stays the question.
            guard last > 0, candidates.contains(last - 1) else { break }
            candidates.removeLast()
            kinds[last] = .trailingSummary
        }
        let question = candidates.last
        for index in candidates { kinds[index] = .turn }
        if let question { kinds[question] = .question }
        return (kinds, question)
    }

    /// Last user message that is a real demand: not an envelope-only block, not the
    /// client's compaction summary riding behind the question, and not a summary
    /// under an opener we do not know.
    static func lastGenuineQuestionIndex(in messages: [JSONValue]) -> Int? {
        userBlockKinds(in: messages).question
    }

    /// Characters of the client's array, counted the same way the
    /// `[DIGEST_BOUNDARY] raw_chars` reading does; tokens are this / 2.
    static func promptChars(of messages: [JSONValue]) -> Int {
        messages.reduce(0) {
            $0 + ($1.object?["content"]?.messageText.count ?? 0)
        }
    }

    private static func replaceContent(
        of messages: inout [JSONValue], at index: Int, with block: String
    ) -> Bool {
        guard messages.indices.contains(index),
            var object = messages[index].object,
            object["content"] != nil
        else { return false }
        object["content"] = .string(block)
        messages[index] = .object(object)
        return true
    }

    /// The gate lives in the loop so every entry point shares one fail-closed
    /// rule set and the rejection cases are testable without HTTP; this adds
    /// only the diagnostic off-switch, the tool-continuation guard, and the
    /// handler's own shape.
    ///
    /// A tool-continuation turn is the same user question followed by a tool
    /// result; it must reach the model, never be answered from the settled text
    /// of the question that led into it (D-1). That is a property of this
    /// request's shape, not of the retrieval demand, so it is checked here.
    /// Everything else the gate needs is in the loop: the answer's own
    /// settlement and its retrieval dependency staying valid.
    func reusableAnswer(for turn: InformationTurn) throws -> ReusableAnswer? {
        guard Self.isAnswerReuseEnabled else {
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE_SKIP] reason=disabled session=\(RuntimeTraceLogger.short(turn.sessionID))")
            return nil
        }
        guard !turn.toolCont else {
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE_SKIP] reason=tool_continuation session=\(RuntimeTraceLogger.short(turn.sessionID))")
            return nil
        }
        guard let reuse = try turn.loop.reusableAnswer(
            sessionID: turn.sessionID, query: turn.query,
            rootIDs: turn.rootIDs, identity: turn.identity,
            onMiss: { reason in
                // A fresh question legitimately has no answered demand; only
                // a refused guard is a miss. Keep the two readable apart.
                let tag = reason == "no_answered_demand"
                    ? "IS_REUSE_NONE" : "IS_REUSE_MISS"
                RuntimeTraceLogger.shared.trace(
                    "[\(tag)] reason=\(reason) roots=\(turn.rootIDs.count) "
                        + "session=\(RuntimeTraceLogger.short(turn.sessionID))")
            })
        else { return nil }
        if !reuse.riskNotices.isEmpty {
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE_RISK] notices="
                    + reuse.riskNotices.map {
                        "\($0.code)@\(RuntimeTraceLogger.short($0.settlementID))"
                    }.joined(separator: ",")
                    + " session=\(RuntimeTraceLogger.short(turn.sessionID))")
        }
        return ReusableAnswer(
            text: reuse.text, settlementID: reuse.settlementID,
            demandID: reuse.demandID, sourceStateID: reuse.sourceStateID,
            riskNotices: reuse.riskNotices)
    }

    /// Serving a reused answer is a read, not a new generation: no settlement is
    /// written (the original stays the single authoritative record of that text),
    /// and only the conversation line is stored so the next turn sees the same
    /// history the client sees. The reuse itself is a row, not just a trace line,
    /// so a later reader can verify the zero-model-call path from the database
    /// alone.
    /// The committed chat row + reuse event are the linearization point for
    /// serving a settled answer. A failed commit returns false so every wire
    /// falls through to ordinary generation instead of exposing stale text.
    @discardableResult
    func recordReusedAnswer(_ reuse: ReusableAnswer, turn: InformationTurn) -> Bool {
        let demandID = reuse.demandID
        do {
            _ = try turn.db.commitReusedChatTurn(
                .init(
                    sessionID: turn.sessionID, userMessageID: turn.userMessageID,
                    assistantText: reuse.text, model: turn.modelID, createdAt: Date(),
                    eligibility: turn.eligibility, requestID: turn.requestID),
                sourceSettlementID: reuse.settlementID,
                sourceStateID: reuse.sourceStateID,
                demandID: demandID,
                query: turn.query)
            // A reuse is not a new turn: same question already settled in this session,
            // byte-identical answer: the client or remote API is replaying one request,
            // not opening a turn. It already owns a ledger row and a summary; writing
            // another inserts a phantom row between real turns and desynchronizes
            // anchoring. Takes reuseOnly: settlement matches question and answer
            // across the whole table, not by time window, to detect replay; a replay
            // leaves one fingerprint audit row and allocates no ledger turn.
            if Self.digestPrefixSubstitutionEnabled {
                scheduleLiveTurnDigest(turn: turn, answer: reuse.text, reuseOnly: true)
            }
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE] settlement=\(RuntimeTraceLogger.short(reuse.settlementID))"
                    + " demand=\(RuntimeTraceLogger.short(demandID))"
                    + " state=\(RuntimeTraceLogger.short(reuse.sourceStateID)) model_calls=0"
                    + " candidate_demand="
                    + "\(RuntimeTraceLogger.short(turn.candidateResolution?.demandID ?? "none"))")
            return true
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE_REJECT] reason=\(error) "
                    + "session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                    + "chat_committed=0 reuse_recorded=0")
            return false
        }
    }
    /// The wire shape a stream client expects for a reused answer: one content
    /// chunk, one stop chunk, `[DONE]`. Most OpenAI-compatible agents stream by
    /// default, so a short-circuit that only existed on the non-streaming path
    /// would leave the zero-model-call behaviour invisible to them.
    // internal (not private): streaming/non-streaming in HTTPServerChat.swift call this.
    func serveReusedAnswerStream(
        _ reuse: ReusableAnswer,
        modelID: String,
        context: ConnectionContext
    ) -> Bool {
        var headers = corsHeaders()
        headers["Content-Type"] = "text/event-stream; charset=utf-8"
        headers["Cache-Control"] = "no-cache, no-store, must-revalidate"
        headers["X-Accel-Buffering"] = "no"
        headers["Connection"] = "keep-alive"
        headers["X-Request-Id"] = context.requestId
        if let clientRequestId = context.clientRequestId {
            headers["X-Client-Request-Id"] = clientRequestId
        }
        guard
            sendStreamingHeaders(
                status: 200, headers: headers, context: context)
        else { return false }

        let responseId = "chatcmpl-\(UUID().uuidString.lowercased())"
        let created = Int(Date().timeIntervalSince1970)

        sendImmediateSSEChunk(
            [
                "id": responseId,
                "object": "chat.completion.chunk",
                "created": created,
                "model": modelID,
                "choices": [[
                    "index": 0,
                    "delta": ["role": "assistant", "content": reuse.text],
                    "finish_reason": NSNull(),
                ]],
                "vericarry": reuseVericarryBlock(reuse),
            ],
            context: context)

        sendImmediateSSEChunk(
            [
                "id": responseId,
                "object": "chat.completion.chunk",
                "created": created,
                "model": modelID,
                "choices": [[
                    "index": 0,
                    "delta": [String: Any](),
                    "finish_reason": "stop",
                ]],
            ],
            context: context)

        sendImmediateSSERaw(
            Data("data: [DONE]\n\n".utf8), context: context, close: true)
        return true
    }

}
