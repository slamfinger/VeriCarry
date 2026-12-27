import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {

    // MARK: - Digest rendering (settled digest substitution, element fold, render traces)

    /// The rendering gate runs BEFORE admission, so it freezes roughly one
    /// warm write early: the previous turn's digest lands while this request
    /// waits for the permit, leaving a one-turn raw tail (covered = anchored-1).
    /// That raw→digest flip one turn late rewires the committed prefix and
    /// forces a cold rebuild, so re-run the SAME gate once the permit is held,
    /// when the previous warm write has landed, reading fresh coverage from
    /// ISContextLedger memory. Fail-open: any gate failure keeps the frozen
    /// render. No re-render: the pre-substitution snapshot (IS blocks already
    /// attached) rides on the turn.
    func refreshedDigestMessages(
        _ turn: InformationTurn, fallback: [JSONValue]
    ) -> [JSONValue] {
        guard Self.digestPrefixSubstitutionEnabled,
              let presub = turn.presubstitution else { return fallback }
        guard let refreshed = try? digestSubstitutedMessages(
            db: turn.db, sessionID: turn.sessionID,
            original: presub.original, messages: presub.augmented,
            needIndex: presub.needIndex,
            declaredDefaultKeep: turn.modelID == modelId
                ? digestCompactionDefaultKeep : 2,
            // Post-admission recompute is not a new request: the client array is
            // byte-identical; the shape line is emitted once, or the counts double.
            recordShape: false,
            windowTokens: ModelContextWindow.tokens(for: turn.modelID)) else { return fallback }
        RuntimeTraceLogger.shared.trace(
            "[DIGEST_REFRESH] session=\(RuntimeTraceLogger.short(turn.sessionID)) "
                + "messages=\(fallback.count)->\(refreshed.count)")
        // A refresh is the same request rendered again: record what it produced
        // (that is what gets sent) but do not emit a second reading for one
        // request. A refresh that moved bytes shows up as `diverged` next turn.
        Self.traceRenderedShape(
            sessionID: turn.sessionID, rendered: refreshed, emit: false)
        return refreshed
    }

    /// Did this render keep the previous one's bytes and only append a tail?
    ///
    /// `[ELEMENT_SPAN]` answers a different question. Its prefix segment is the
    /// bytes before the fold interval, so once the interval starts at the first
    /// message (start=0) that segment is empty and its hash is the empty-string
    /// hash on every request. The span hash then changes both when a turn is
    /// folded in and when the whole array is rewritten, which cannot tell the
    /// two apart.
    ///
    /// This compares per-message shas of the array the engine actually receives:
    /// `lcp` is the longest common prefix with the previous render, so
    /// `lcp == prev` is an append and anything shorter names the first index
    /// that moved. `head` is self-contained and survives a restart (where the
    /// previous render is unknown): two consecutive lines with the same head and
    /// a growing `cur` are the same reading.
    ///
    /// A request with no assistant/tool element is not a step of the
    /// conversation: titles and suggestions arrive exactly like that. Recording
    /// one would make the next real turn compare against a three-message prompt
    /// and read as a rewrite, so the same rule as `VolatileElementSessions.note`
    /// applies here — observe nothing, record nothing.
    static func traceRenderedShape(
        sessionID: String, rendered: [JSONValue], emit: Bool
    ) {
        guard carriesConversation(rendered) else { return }
        let shas = rendered.map {
            String(
                TurnDigestText.sourceSHA256(
                    $0.object?["content"]?.messageText ?? "").prefix(8))
        }
        let previous = VolatileElementSessions.renderedSHAs(session: sessionID)
        VolatileElementSessions.recordRenderedSHAs(session: sessionID, shas: shas)
        guard emit else { return }
        let shape = TurnDigestRendering.renderedShape(previous: previous, current: shas)
        let head = String(
            TurnDigestText.sourceSHA256(
                shas.prefix(32).joined(separator: "\u{1e}")).prefix(16))
        RuntimeTraceLogger.shared.trace(
            "[RENDER_SHAPE] session=\(RuntimeTraceLogger.short(sessionID))"
                + " prev=\(previous?.count ?? 0) cur=\(shas.count)"
                + " lcp=\(shape.lcp) head=\(head) action=\(shape.action)")
    }

    /// Build the machine transcript from IS rather than trusting the Agent's
    /// mutable history carrier. This path is used when the client transcript can
    /// no longer be anchored (for example after Agent-side compaction). Settled
    /// history is reconstructed exclusively from the IS ledger; the client's
    /// array keeps its own shape — the index rides on the current question and
    /// the unanchorable history is folded to a pointer in place, never deleted
    /// or joined by inserted messages.
    ///
    /// The dense chain is accepted only as a contiguous prefix whose turns still
    /// have readable source rows and durable digest rows. Older covered digests
    /// become one bounded sparse Brief; the most recent turns remain dense.
    /// Missing/invalid IS coverage never falls back to the Agent's old history:
    /// it returns the current request without unverified historical text.
    private func digestISOnlyBaseline(
        db: ESISDatabase,
        sessionID: String,
        messages: [JSONValue],
        needIndex: Int,
        reason: String,
        occurrenceText: String
    ) -> [JSONValue] {
        guard messages.indices.contains(needIndex) else { return messages }

        // Count-preserving. Emitting `preamble + indexMessages + currentTail`
        // renumbers the client's own array whenever history is dropped or an
        // index message is added (`messages=4->5`), and `kept` would be the
        // renderer's count, not the client's. The array keeps its shape: the
        // index rides on the current question, and history this path cannot
        // anchor is folded to a one-line pointer in place instead of deleted.
        func foldedInPlace(_ indexText: String) -> [JSONValue] {
            var out = messages
            if !indexText.isEmpty, var need = out[needIndex].object,
               need["role"]?.string == "user" {
                // The question's own text is `messageText`: a multipart content
                // (text + image) is not a string, and reading it as one read ""
                // and replaced the whole question with the index.
                let content = need["content"] ?? .string("")
                need["content"] = TurnDigestRendering.prefixingContent(
                    content, with: indexText)
                out[needIndex] = .object(need)
            }
            for index in 0..<needIndex {
                guard var element = out[index].object else { continue }
                let role = element["role"]?.string
                guard role != "system", role != "developer" else { continue }
                element["content"] = .string("[History folded into the IS index]")
                out[index] = .object(element)
            }
            return out
        }

        do {
            let ledger = try db.turnLedger(sessionID: sessionID)
            guard ledger.highest > 0 else {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                        + "mode=is_only reason=\(reason) ledger=0 covered=0 history_kept=1")
                return messages
            }

            // turnSourceHashes is read from IS-owned chat rows and content-addressed
            // objects. It is deliberately NOT compared with the Agent's messages.
            let sourceHashes = try db.turnSourceHashes(sessionID: sessionID)
            let rows = try db.recentTurnDigests(
                sessionID: sessionID, limit: ledger.highest)
            let digestByIndex = Dictionary(
                uniqueKeysWithValues: rows.map { ($0.turnIndex, $0) })

            var covered = 0
            for index in 1...ledger.highest {
                // A no-reply round's digest is empty on purpose and still
                // covers its turn; only a missing digest row ends the
                // contiguous prefix.
                guard sourceHashes[index] != nil, digestByIndex[index] != nil
                else { break }
                covered = index
            }

            let ordered: [(turnIndex: Int, digest: String)] = covered > 0
                ? (1...covered).map { index in
                    (turnIndex: index, digest: digestByIndex[index]!.digest)
                }
                : []

            // Keep a small dense window of turns; everything older is represented
            // by the bounded sparse Brief. The window is its own knob now — the
            // checkpoint interval follows the model's context, not this display
            // Choice: no 8-turn or 6000-character gate applies here.
            let denseKeep = min(
                covered, max(1, RuntimeTuning.digestCompactionDenseRecent))
            let briefCount = max(0, covered - denseKeep)
            var indexMessages: [JSONValue] = []

            if briefCount > 0 {
                let older = Array(ordered.prefix(briefCount)).filter {
                    !$0.digest.isEmpty
                }
                if !older.isEmpty {
                    let brief = DigestPrefixCompaction.brief(
                        older,
                        budgetChars: max(256, RuntimeTuning.digestCompactionBudgetChars))
                    indexMessages.append(.object([
                        "role": .string("user"),
                        "content": .string(
                            "[IS Brief sparse index t1..t\(briefCount)] \(brief)")
                    ]))
                }
            }

            if covered > briefCount {
                for item in ordered.dropFirst(briefCount) where !item.digest.isEmpty {
                    indexMessages.append(.object([
                        "role": .string("user"),
                        "content": .string(
                            "[IS Digest t\(item.turnIndex) dense index] \(item.digest)")
                    ]))
                }
            }

            for item in ordered {
                ISContextLedger.shared.rememberDigest(
                    scope: sessionID, turnIndex: item.turnIndex, digest: item.digest)
            }

            // Count the folds instead of asserting one: a transcript of a single
            // user turn followed by tool legs has only system in its foldable
            // range, so the real count is zero. A reading is only evidence if it
            // is measured.
            let foldableCount = (0..<needIndex).filter { index in
                guard let role = messages[index].object?["role"]?.string else {
                    return false
                }
                return role != "system" && role != "developer"
            }.count
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                    + "mode=is_only reason=\(reason) ledger=\(ledger.highest) "
                    + "covered=\(covered) brief=\(briefCount) dense=\(max(0, covered - briefCount)) "
                    + "history_folded=\(foldableCount)")

            // Do not copy Agent user/assistant/tool history into the machine prompt.
            // The current user input (including its freshly rendered IS context)
            // and any immediately following tool-loop tail remain intact.
            let computedIndexText = indexMessages
                .compactMap { $0.object?["content"]?.string }
                .joined(separator: "\n\n")
            // Freeze the index on the occurrence that first rendered it, exactly
            // like the IS block. The chain grows whenever a round settles — an
            // agent's own `chats/rounds` write lands mid-tool-loop (qoder,
            // 2026-12-11 16:45:18) — and re-rendering the index there rewrites
            // the question message and re-prefills every message after it
            // (lcp=2, 70 of 72). A new digest belongs to the NEXT question.
            let indexText = ISContextLedger.shared.stabilizedIndexText(
                scope: sessionID, userText: occurrenceText,
                index: needIndex, candidate: computedIndexText)
            // Empty summaries cannot overwrite: a round with no reply has no
            // summary and carries the empty digest on purpose, so a ledger made
            // only of such rounds yields no index text at all. Folding the
            // client's history to a bare pointer then deletes the only thing
            // left — every message becomes "[History folded into the IS
            // index]" and the next round answers from nothing. With no index to
            // substitute there is nothing to substitute *with*: hand the array
            // back untouched (fail-open, never delete).
            guard !indexText.isEmpty else {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                        + "mode=is_only reason=\(reason) ledger=\(ledger.highest) "
                        + "covered=\(covered) no_index=1 history_kept=1")
                return messages
            }
            return foldedInPlace(indexText)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                    + "mode=is_only reason=\(reason) read_failed=1 "
                    + "history_kept=1 error=\(error)")
            return messages
        }
    }

    /// One mechanical digest per assistant/tool element and per tool-call argument,
    /// in the client's order. This is the rendering layer, not a criterion.
    ///
    /// It is a pure function of the array: the same element yields the same bytes
    /// every round. Nothing is retained between requests; the raw text is read
    /// from this request's array and fed to the digest function. Nothing here
    /// looks at positions, lanes, or which elements arrived last round: those
    /// made the render depend on history, and a render that depends on history
    /// cannot hold a prefix.
    ///
    /// An element that already carries a digest (an earlier turn's header, a
    /// compacted brief, a leg summary) is left alone: folding a digest again would
    /// put two levels of summary in one message and change it every round.
    func elementFoldedMessages(
        sessionID: String,
        original: [JSONValue], array: [JSONValue], needIndex: Int,
        recordShape: Bool, wire: String?, windowTokens: Int?
    ) -> [JSONValue] {
        var out = array
        var elements = 0
        var legs = 0
        var legsReplaced = 0
        var replaced = 0
        var bytesIn = 0
        var bytesOut = 0
        // A tool result carries only its call id; the operation it belongs to is
        // named on the assistant element that issued it. One pass, no lookup cost.
        var callNames: [String: String] = [:]
        for message in array {
            guard case .array(let calls)? = message.object?["tool_calls"] else { continue }
            for call in calls {
                guard let id = call.object?["id"]?.string,
                      let name = call.object?["function"]?.object?["name"]?.string
                else { continue }
                callNames[id] = name
            }
        }
        func digest(
            role: String, text: String, op: MechanicalDigest.Operation
        ) -> String? {
            let computed = TurnDigestRendering.foldedElementText(
                role: role, text: text, op: op)
            return computed == text ? nil : computed
        }
        for index in array.indices where index < out.count {
            guard let role = array[index].object?["role"]?.string,
                  role == "assistant" || role == "tool" else { continue }
            let text = array[index].object?["content"]?.messageText ?? ""
            if !text.isEmpty, !TurnDigestRendering.carriesDigest(text) {
                elements += 1
                let op = role == "tool"
                    ? MechanicalDigest.Operation.named(
                        callNames[array[index].object?["tool_call_id"]?.string ?? ""])
                    : .unknown
                if let computed = digest(role: role, text: text, op: op),
                   computed != text,
                   let rewritten = TurnDigestRendering.substitutingElementText(out[index], with: computed) {
                    out[index] = rewritten
                    replaced += 1
                    bytesIn += text.utf8.count
                    bytesOut += computed.utf8.count
                }
            }
            guard case .array(let calls)? = array[index].object?["tool_calls"],
                  !calls.isEmpty else { continue }
            var digests: [String] = []
            digests.reserveCapacity(calls.count)
            var changed = false
            for call in calls {
                let arguments = call.object?["function"]?.object?["arguments"]?.string ?? ""
                guard !arguments.isEmpty, !TurnDigestRendering.carriesDigest(arguments) else {
                    digests.append("")
                    continue
                }
                legs += 1
                // Arguments are a command line, not prose: the assistant rule
                // would cut it mid-flag at 800 characters and lose the target.
                let command = MechanicalDigest.commandDigest(arguments)
                let computed: String? = command == arguments ? nil : command
                if let computed {
                    changed = true
                    legsReplaced += 1
                    bytesIn += arguments.utf8.count
                    bytesOut += computed.utf8.count
                }
                digests.append(computed ?? "")
            }
            if changed,
               let rewritten = TurnDigestRendering.substitutingToolArgs(out[index], digests: digests) {
                out[index] = rewritten
                replaced += 1
            }
        }
        // `bytes_in`/`bytes_out` count the elements this pass folded; they are not
        // the prompt. These two totals are the whole array either side of the
        // fold, so a reader can see what the request actually costs after the
        // decision and the element fold have both been applied.
        //
        // The unit is UTF-8 bytes, and the field names say so. The earlier
        // build counted Swift Characters under these names, which understated
        // the magnitude by the ratio between the two units -- and the digests
        // are Chinese, so that ratio is not near one. The trace line carries
        // an explicit `unit=` marker so a reader never has to infer it, and
        // readers of lines written before this change must treat them as
        // characters, not bytes.
        let totalIn = array.reduce(0) {
            $0 + ($1.object?["content"]?.messageText ?? "").utf8.count
        }
        let totalOut = out.reduce(0) {
            $0 + ($1.object?["content"]?.messageText ?? "").utf8.count
        }
        RuntimeTraceLogger.shared.trace(
            "[ELEMENT_PREFIX] session=\(RuntimeTraceLogger.short(sessionID))"
                + " elements=\(elements) replaced=\(replaced)"
                + " legs=\(legs) legs_replaced=\(legsReplaced)"
                + " bytes_in=\(bytesIn) bytes_out=\(bytesOut)"
                + " total_in=\(totalIn) total_out=\(totalOut)"
                + " unit=bytes"
                + " rule=v\(MechanicalDigest.version)")
        if recordShape, needIndex > 0, needIndex <= out.count {
            let kinds = Self.userBlockKinds(in: original)
            let carriers = kinds.kinds.values.filter {
                $0 != .question && $0 != .turn
            }.count
            let demoted = kinds.kinds.values.filter { $0 == .trailingSummary }.count
            let reminders = kinds.kinds.values.filter { $0 == .runtimeReminder }.count
            var injectIndex = -1
            var injectBytes = 0
            for index in original.indices where index < out.count {
                guard original[index].object?["role"]?.string == "user",
                      let before = original[index].object?["content"]?.messageText,
                      let after = out[index].object?["content"]?.messageText,
                      after.utf8.count > before.utf8.count
                else { continue }
                // The field is `…B`: measure the same unit the rest of the
                // line does (bytes), not Characters — an injected Chinese
                // contract line was reporting a third of its width.
                let delta = after.utf8.count - before.utf8.count
                if delta >= injectBytes { injectBytes = delta; injectIndex = index }
            }
            RuntimeTraceLogger.shared.trace(
                "[SHAPE] session=\(RuntimeTraceLogger.short(sessionID))"
                    + " wire=\(wire ?? "unknown") users=\(kinds.kinds.count)"
                    + " carriers=\(carriers) demoted=\(demoted)"
                    + " reminders=\(reminders)"
                    + " question=\(needIndex) inject=\(injectIndex)+\(injectBytes)B"
                    + " folded=\(replaced) legs=\(legs)")
        }
        return out
    }

    /// Question-less continuation: nothing anchors an interval, so the fold is the
    /// whole job. Nil when nothing changed.
    func elementOnlySubMessages(
        sessionID: String,
        original: [JSONValue], messages: [JSONValue]? = nil,
        windowTokens: Int? = nil, wire: String? = nil
    ) -> [JSONValue]? {
        let base = messages ?? original
        let folded = elementFoldedMessages(
            sessionID: sessionID, original: original, array: base,
            needIndex: original.count, recordShape: true,
            wire: wire, windowTokens: windowTokens)
        return folded == base ? nil : folded
    }

    /// Render the history segment (between the leading trunk and the current
    /// genuine question) as the session's settled digest chain, one user message
    /// per turn in turn_index order. Storage rows are never touched — this only
    /// rebuilds the rendered array the engine prefills.
    ///
    /// Identity-anchored gate: each settled ledger turn is anchored to its real
    /// user message by the question-text SHA-256 — the same canonical text settle
    /// stored (retrievalQuery == envelopeStripped for a genuine question) and the
    /// scheduler hashes. Position counting lets client noise user messages inflate
    /// the genuine count and wedges the gate shut even with a complete ledger and
    /// a digest for every turn. Anchored turns must form exactly t1..tk in array
    /// order; unmatched messages (client noise, an unsettled head turn, a settle
    /// still in flight) are not counted. They ride along inside their turn
    /// segment when it is substituted (whole turn substitution: tools are not
    /// conclusions) or stay raw in the kept tail / head. Substitution starts at
    /// the first ANCHORED turn, so an unsettled head (e.g. a task briefing that
    /// never settles) keeps its original text. Every gate decision traces its
    /// reason — no silent nil.
    ///
    /// Reuse-run folding: a zero-call reuse of a retried question commits a second
    /// ledger turn with the SAME question and answer while the client shows the
    /// question once. Consecutive identical-Q+A turns collapse to one effective
    /// run so the anchor sequence stays contiguous; the run renders its head's
    /// digest and needs every constituent's digest row to count as covered. A
    /// repeat with a different answer is a distinct run (stays raw when
    /// unanchored); a non-consecutive repeat still fails closed (anti-masquerade).
    ///
    /// Count guard: k == runCount, or k == runCount - 1 with the lagging genuine
    /// turn VISIBLE after the anchored prefix (the immediately previous settle
    /// still in flight). A run with no question in the array and no visible
    /// lagging turn (truncated/mixed/external history) fails closed: digests
    /// never map onto the wrong questions.
    ///
    /// Bounded fail-open: substitute the longest CONTIGUOUS covered prefix t1..tk
    /// (capped at the anchored count) and keep the remaining turns raw. A digest
    /// coverage lag then costs O(lag window), not the O(depth) full-text re-render
    /// that hits the ctx wall around 40 turns (36.6k→129.9k tok, tps 5.7).
    /// k==0 = full fail-open (original text);
    /// k==N = byte-identical full substitution. Kept turns retain their frozen
    /// IS blocks; occurrence keys are pre-substitution indices, so partial keeps
    /// do not shift them. The raw↔digest boundary still rewires committed bytes
    /// once per transition (engine message-prefix reuse miss) — bounding THAT
    /// cost belongs to the token-level prefix-reuse policy, not this rendering
    /// gate.
    // internal (not private): tests must feed a request with no history in the
    // array to prove this path reclaims digests by array, not only per element.
    /// Decision, then rendering.
    ///
    /// The decision below answers one question — which stretches of history are
    /// replaced by settled digests — and returns the array it decided on. The
    /// renderer then folds every assistant/tool element of that array. Neither
    /// is a precondition for the other: uncovered history still folds, and a
    /// folded element never authorizes a substitution.
    func digestSubstitutedMessages(
        db: ESISDatabase, sessionID: String,
        original: [JSONValue], messages: [JSONValue], needIndex: Int,
        declaredDefaultKeep: Int? = nil, recordShape: Bool = true,
        windowTokens: Int? = nil,
        wire: String? = nil
    ) throws -> [JSONValue]? {
        let decided = try digestSubstitutedCore(
            db: db, sessionID: sessionID,
            original: original, messages: messages, needIndex: needIndex,
            declaredDefaultKeep: declaredDefaultKeep,
            windowTokens: windowTokens, wire: wire)
        let base = decided ?? messages
        return elementFoldedMessages(
            sessionID: sessionID,
            original: original, array: base, needIndex: needIndex,
            recordShape: recordShape, wire: wire, windowTokens: windowTokens)
    }

    func digestSubstitutedCore(
        db: ESISDatabase, sessionID: String,
        original: [JSONValue], messages: [JSONValue], needIndex: Int,
        declaredDefaultKeep: Int? = nil,
        windowTokens: Int? = nil,
        wire: String? = nil
    ) throws -> [JSONValue]? {
        // Anchoring reads the ORIGINAL client array: settle stored the question
        // from that same pre-injection text, while `messages` (the rendering
        // array) carries attached IS blocks whose bytes are not part of the
        // question hash. Indices below trunkEnd..<needIndex are identical in
        // both arrays — attach only rewrites user content in place.
        let trunkEnd = original.indices.first {
            original[$0].object?["role"]?.string == "user"
        } ?? needIndex
        // One reading decides whether the client started another conversation:
        // does the first user question match. No window ID: the window is ours,
        // the first question is what the client sent.
        let firstUserSHA = VolatileElementSessions.firstUserSHA(in: original)
        let liveKeys = TurnDigestRendering.elementKeys(in: original)
        let promptChars = Self.promptChars(of: original)
        let observation = VolatileElementSessions.note(
            session: sessionID, firstUserSHA: firstUserSHA,
            liveKeys: liveKeys, promptChars: promptChars)
        // A client whose compaction REPLACES the whole array (Claude Code: one
        // summary message becomes the first user entry) changes the first user
        // by construction, so the shift rule would read it as another
        // conversation under the same key. A registered summary opener on a
        // session this process already observed is the server-side continuity
        // the shift rule is asking for: the same conversation, compacted in
        // place.
        let firstUserText = original.first {
            $0.object?["role"]?.string == "user"
        }?.object?["content"]?.questionText ?? ""
        let compactedInPlace = observation.previousKeys != nil
            && Self.isClientCompactionSummary(firstUserText)
        // Readings of the decision layer's inputs. They never decide anything:
        // the fold is the same whatever they say.
        RuntimeTraceLogger.shared.trace(
            "[PROMPT_SHAPE] session=\(RuntimeTraceLogger.short(sessionID))"
                + " messages=\(original.count) live_elements=\(liveKeys.count)")
        if let windowTokens {
            let chars = original.reduce(0) {
                $0 + ($1.object?["content"]?.messageText.count ?? 0)
            }
            let percent = Double(chars) / (Double(windowTokens) * 2.0) * 100
            let vanished = observation.previousKeys
                .map { $0.subtracting(liveKeys).count } ?? 0
            let agentCompacted = vanished > 0
                && (!observation.firstUserChanged || compactedInPlace)
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_BOUNDARY] session=\(RuntimeTraceLogger.short(sessionID))"
                    + " raw_chars=\(chars) window=\(windowTokens)"
                    + String(format: " raw_pct=%.2f", percent)
                    + " agent_compacted=\(agentCompacted ? 1 : 0)"
                    + " elem_dropped=\(vanished)")
        }
        // The client compacted its own array: elements it showed last request are
        // gone, and its own prose summary is the only thing that carried them.
        // Replace that prose with the history IS still holds (settled turns, one
        // line each, pointers included), then let the ordinary digest substitution
        // carry on: the rebuilt text becomes part of the prefix every later turn
        // re-renders, byte-identical because it is frozen at the fork that built
        // it. One build per compaction, carried on every request after it.
        var messages = messages
        var rebuiltElement = false
        if Self.forkRebuildEnabled {
            let vanished = (observation.previousKeys ?? []).subtracting(liveKeys).count
            let forked = vanished > 0
                && (!observation.firstUserChanged || compactedInPlace)
            let forkTokens = (observation.previousPromptChars ?? 0) / 2
            // One clock, the client's (owner 2026-12-06): a rebuild is needed
            // only where the array already broke, because that is the one place
            // a prefix is going to be re-read anyway. Everywhere else the
            // in-place fold is what keeps the prefix stable, and rebuilding on a
            // size threshold of our own would break a prefix that never broke.
            if let applied = Self.rebuildCompactedSummary(
                db: db, sessionID: sessionID, original: original,
                messages: &messages, needIndex: needIndex,
                forked: forked)
            {
                rebuiltElement = true
                RuntimeTraceLogger.shared.trace(
                    "[REBUILD] session=\(RuntimeTraceLogger.short(sessionID))"
                        + " vanished=\(vanished) index=\(applied.index)"
                        + " chars=\(applied.chars) replay=\(applied.replay ? 1 : 0)"
                        + " action=\(applied.replay ? "replay" : "replace")"
                        + " fork_tokens=\(forkTokens)")
            } else if forked {
                RuntimeTraceLogger.shared.trace(
                    "[REBUILD_SKIP] session=\(RuntimeTraceLogger.short(sessionID))"
                        + " reason=no_candidate fork_tokens=\(forkTokens)"
                        + " action=keep_client_bytes")
            }
        }
        // This function only decides. Folding elements is the rendering layer and
        // runs after it, on whatever array this returns: a fold must never be the
        // reason the decision is skipped, and the decision must never be the
        // reason an element stays raw.
        guard trunkEnd < needIndex else {
            // The rebuild is the one sanctioned change to the client's shape; a
            // history path with nothing to anchor must not discard it.
            if rebuiltElement { return messages }
            return digestISOnlyBaseline(
                db: db, sessionID: sessionID, messages: messages,
                needIndex: needIndex, reason: "no_anchorable_client_history",
                occurrenceText: original.indices.contains(needIndex)
                    ? original[needIndex].object?["content"]?.messageText ?? "" : "")
        }
        let ledger = try db.turnLedger(sessionID: sessionID)
        func gateFail(_ reason: String) -> [JSONValue]? {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                    + "gate=0 reason=\(reason) ledger=\(ledger.highest) "
                    + (rebuiltElement ? "action=keep_rebuild" : "action=keep_original"))
            return rebuiltElement ? messages : nil
        }
        guard ledger.highest > 0 else { return gateFail("empty_ledger") }
        guard ledger.missing.isEmpty else { return gateFail("ledger_gap") }
        // Anchor table over EFFECTIVE runs. Consecutive ledger turns with an
        // identical question AND answer are one round seen twice: an ES
        // zero-call reuse of a retried question (`IS_REUSE model_calls=0`)
        // commits a second ledger turn while the client may show the question
        // only once (client retry dedup). Folding provably identical rounds
        // loses no information and un-wedges the gate; a repeat with a
        // DIFFERENT answer is a distinct run (handled by the dedup merge below
        // when the client collapses it). A NON-consecutive repeat keeps its
        // earliest run so a later repeat cannot masquerade as an earlier one —
        // the sequence guard below still fails closed on that duplicate.
        var turnByHash: [String: Int] = [:]   // question hash -> earliest run head
        var runHeads: [Int] = []              // run head ledger indices, in order
        var runMembers: [Int: [Int]] = [:]    // run head -> constituent ledger turns
        var runQuestion: [Int: String] = [:]  // run head -> question hash
        var prevQuestion: String?
        var prevAnswer: String?
        // A round that got no reply is not a run. There is nothing to absorb
        // into a digest and nothing the client can anchor: it exists only as a
        // slot that renders as nothing. Counting it as a run would demand an
        // anchor for a reply that never existed, and wedge the gate shut for
        // the whole session the moment a generation was cancelled.
        let noReplyAnswer = TurnDigestText.sourceSHA256("")
        var noReplyTurns = 0
        for (turnIndex, hash) in try db.turnSourceHashes(sessionID: sessionID)
            .sorted(by: { $0.key < $1.key }) {
            if hash.answer == noReplyAnswer {
                noReplyTurns += 1
                continue
            }
            if hash.question == prevQuestion && hash.answer == prevAnswer,
               let head = runHeads.last {
                runMembers[head]!.append(turnIndex)
            } else {
                runHeads.append(turnIndex)
                runMembers[turnIndex] = [turnIndex]
                runQuestion[turnIndex] = hash.question
                if turnByHash[hash.question] == nil { turnByHash[hash.question] = turnIndex }
            }
            prevQuestion = hash.question
            prevAnswer = hash.answer
        }
        // A retried question can share question_sha256 with an earlier run while
        // carrying a different answer. The client shows that question once, with
        // the latest answer, but a different-answer retry is a distinct ledger run.
        // turnByHash keeps the earliest head, so the single display anchors the
        // earliest run and later retry runs stay unanchored; the sequence guard
        // then stays shut for the session (gate=0 anchor_mismatch on every request).
        // When the client shows a question exactly once and the ledger has several
        // CONSECUTIVE runs for it, collapse those runs into the latest head (the
        // answer the client displays); earlier runs are superseded. A question
        // shown TWICE is not deduped and keeps the conservative distinct-run
        // behavior (earliest anchors, later occurrence stays raw). A non-consecutive
        // question folds to the latest run when the client shows it once; phantom
        // turns are in no run (count guard).
        var clientQCount: [String: Int] = [:]
        for index in trunkEnd..<needIndex {
            guard original[index].object?["role"]?.string == "user" else { continue }
            let text = InformationLoop.envelopeStripped(
                original[index].object?["content"]?.messageText ?? "")
            guard !text.isEmpty else { continue }
            clientQCount[TurnDigestText.sourceSHA256(text), default: 0] += 1
        }
        var mergedHeads: [Int] = []
        // One question can occupy several ledger turns while the client shows one: a
        // timeout resend yields seven turns for a single client entry. The merge
        // condition is that the client shows it once, not that turns are adjacent:
        // resends interleave with other questions (ledger 1/2/4/6 vs 3/5), so
        // anchoring to [1,3,5] is a permanent anchor_mismatch. Merge into the turn the
        // client displays, the latest; a question shown twice keeps separate turns.
        var runsByQuestion: [String: [Int]] = [:]
        var questionOrder: [String] = []
        for head in runHeads {
            let question = runQuestion[head]!
            if runsByQuestion[question] == nil { questionOrder.append(question) }
            runsByQuestion[question, default: []].append(head)
        }
        for question in questionOrder {
            let heads = runsByQuestion[question]!
            if heads.count > 1, clientQCount[question] == 1 {
                let latest = heads[heads.count - 1]
                var members: [Int] = []
                for head in heads {
                    members += runMembers[head]!
                    runMembers.removeValue(forKey: head)
                }
                runMembers[latest] = members
                turnByHash[question] = latest
                mergedHeads.append(latest)
            } else {
                mergedHeads.append(contentsOf: heads)
            }
        }
        runHeads = mergedHeads
        // genuineStarts: anchored runs only (run r starts at genuineStarts[r-1]).
        // allGenuineStarts: every genuine-looking user message, anchored or not —
        // the raw-tail boundary must keep unanchored genuine turns (settle lag,
        // edited question, a deduped repeat) verbatim, never delete them with a
        // substituted segment. Each run anchors at most once (consumed set), so a
        // second array occurrence of a folded question rides inside its run.
        var genuineStarts: [Int] = []
        var matchedRuns: [Int] = []
        var allGenuineStarts: [Int] = []
        var consumed: Set<Int> = []
        for index in trunkEnd..<needIndex {
            guard original[index].object?["role"]?.string == "user" else { continue }
            let text = InformationLoop.envelopeStripped(
                original[index].object?["content"]?.messageText ?? "")
            guard !text.isEmpty else { continue }
            allGenuineStarts.append(index)
            if let head = turnByHash[TurnDigestText.sourceSHA256(text)],
               !consumed.contains(head) {
                consumed.insert(head)
                genuineStarts.append(index)
                matchedRuns.append(head)
            }
        }
        let pastGenuine = genuineStarts.count
        guard pastGenuine > 0 else {
            return digestISOnlyBaseline(
                db: db, sessionID: sessionID, messages: messages,
                needIndex: needIndex, reason: "no_anchorable_client_history",
                occurrenceText: original.indices.contains(needIndex)
                    ? original[needIndex].object?["content"]?.messageText ?? "" : "")
        }
        // Gaps are NOT a mismatch: only the runs the client still shows have bytes
        // on screen to fold, so a ledger run with no client row — a round the
        // client has compacted away, a phantom row from an import — stays raw and
        // does not block its neighbours.
        //
        // Order is a duplicate-question rule, not a session gate. `turn_index` is
        // assigned when a round SETTLES, so a round that settles late (a retry or
        // a requeued settle) carries a high number while the client still shows it
        // where it was asked. Comparing numbers across the whole session read that
        // as reordered history and failed every request of the session shut
        // (owner 2026-12-12: session 01a247b3 turn 254 was asked 12-09 and
        // numbered 12-11, wedging 1360+ requests).
        //
        // A question with one client occurrence is placed by its text alone: the
        // hash is the proof and the fold rewrites that element in place, so its
        // number cannot matter. Only a question the client shows more than once is
        // ambiguous; there a head that steps back belongs to another occurrence,
        // so that element stays raw instead of failing the whole chain.
        var keptStarts: [Int] = []
        var keptRuns: [Int] = []
        var lastRepeatedHead = 0
        for (offset, head) in matchedRuns.enumerated() {
            let question = runQuestion[head]
            let repeated = question.map { (clientQCount[$0] ?? 0) > 1 } ?? true
            if repeated, head <= lastRepeatedHead { continue }
            if repeated { lastRepeatedHead = head }
            keptStarts.append(genuineStarts[offset])
            keptRuns.append(head)
        }
        genuineStarts = keptStarts
        matchedRuns = keptRuns
        let anchoredCount = genuineStarts.count
        guard anchoredCount > 0 else { return gateFail("anchor_order") }
        let contentLedger = ledger.highest - noReplyTurns
        // Render-side memory first (ISContextLedger), self-healing from the
        // durable rows on any gap; the ledger aggregate stays coverage authority.
        // Segment key: consecutive turns under the same mid-filter topic merge into
        // one brief sub-item; empty table = one item per turn, prefix not recomputed.
        let semanticGroups = (try? db.turnSemanticGroups(sessionID: sessionID)) ?? [:]
        // A run is covered only when EVERY constituent ledger turn has a digest,
        // so a folded reuse turn still needs its own digest row. Longest
        // CONTIGUOUS covered run prefix bounds the fail-open cost (see above).
        var byIndex = ISContextLedger.shared.digestChain(scope: sessionID)
        func runCovered() -> Int {
            var count = 0
            while count < matchedRuns.count,
                  runMembers[matchedRuns[count]]!.allSatisfy({ byIndex[$0] != nil }) {
                count += 1
            }
            return count
        }
        var covered = runCovered()
        if covered < runHeads.count {
            let rows = try db.recentTurnDigests(
                sessionID: sessionID, limit: ledger.highest)
            for row in rows {
                byIndex[row.turnIndex] = row.digest
                ISContextLedger.shared.rememberDigest(
                    scope: sessionID, turnIndex: row.turnIndex, digest: row.digest)
            }
            covered = runCovered()
        }
        // A digest row alone never authorizes substitution: the chain is capped
        // at the anchored count, so a run whose ledger anchor is absent stays
        // raw even when its digest exists.
        covered = min(covered, anchoredCount)
        guard covered > 0 else { return gateFail("no_coverage") }
        var sourceBlocks: [Int: String] = [:]
        var l3Trimmed = false
        for run in 1...covered {
            let head = matchedRuns[run - 1]
            let text = InformationLoop.envelopeStripped(
                original[genuineStarts[run - 1]].object?["content"]?.messageText ?? "")
            do {
                let records = try TurnDigestText.sourceRecords(in: text)
                if let carrier = TurnDigestText.sourceCarrier(turnIndex: head, records: records) {
                    sourceBlocks[head] = carrier
                }
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                        + "gate=0 reason=l3_source_parse turn=\(head) error=\(error)")
                covered = run - 1
                l3Trimmed = true
                break
            }
        }
        // Reaching here with no coverage means the source-record loop cut the
        // prefix to zero right above: the only writer of `covered` between the
        // earlier `no_coverage` gate and this point is the parse-failure catch.
        guard covered > 0 else { return gateFail("l3_source_parse") }
        // The rendered array keeps the client's own shape: same count, same order,
        // same roles, same tool_call ids. Only the TEXT of covered elements shrinks.
        // Dropping messages and inserting digest rows renumbers everything after the
        // splice and can turn an assistant reply into a user message, so the client's
        // next request — rebuilt from its own array — matches no element.
        //
        // The client's own questions are never touched: they are the anchors. A
        // turn's digest rides on that turn's LAST element; every other element of the
        // turn becomes a one-line pointer, so a tool leg keeps its role, its
        // tool_call_id and its position while its bytes fold away.
        //
        // The gap before the first anchor (trunk noise, the client's own
        // <environment_context> / <system-reminder> blocks, an unsettled briefing
        // turn) keeps its bytes. Swapping that gap for the consumption contract
        // discards SessionStart context while buying no stability the client does not
        // already give: the client sends byte-identical gap blocks. The contract
        // rides on the first folded element instead: it costs no element and is
        // present exactly when digests are.
        func spanEnd(after turn: Int) -> Int {
            let lastStart = genuineStarts[turn - 1]
            return allGenuineStarts.first { $0 > lastStart } ?? needIndex
        }
        func digestHeader(_ turn: Int) -> String? {
            let head = matchedRuns[turn - 1]
            guard let text = byIndex[head], !text.isEmpty else { return nil }
            let carrier = sourceBlocks[head].flatMap { text.hasSuffix($0) ? nil : "\n" + $0 } ?? ""
            return "[Earlier turn t\(head) digest] \(text)\(carrier)"
        }
        func turnPointer(_ turn: Int) -> String {
            "[Earlier turn t\(matchedRuns[turn - 1])]"
        }
        var replacements: [Int: String] = [:]
        // A `system` / `developer` entry inside a turn is the client's own
        // standing material (Claude Code's environment block and runtime
        // reminders), not a settled leg of the turn: folding it into a
        // pointer would rewrite bytes the client rescans and drop content the
        // digest never stood in for. It keeps its bytes and its index; the
        // pointer and the header go to the foldable elements around it.
        func isFoldable(_ index: Int) -> Bool {
            let role = original[index].object?["role"]?.string
            return role != "system" && role != "developer"
        }
        // Fold one turn in place: the question stays, everything after it up to
        // the next question becomes a pointer, and the last element carries the
        // digest. A round with no reply has no digest, so it is NOT folded: its
        // tool bytes stay raw. Folding it would replace a whole agent turn with
        // a pointer that summarises nothing, which is deletion, not compaction.
        func foldTurn(_ turn: Int, header: String?) {
            let start = genuineStarts[turn - 1]
            let end = spanEnd(after: turn)
            let foldable = ((start + 1)..<end).filter(isFoldable)
            guard let last = foldable.last else { return }
            let pointer = turnPointer(turn)
            for index in foldable {
                if index == last, let header {
                    replacements[index] = header
                } else {
                    replacements[index] = pointer
                }
            }
        }
        /// Empty digest = nothing to stand in for the turn. Keep it raw.
        func hasDigest(_ turn: Int) -> Bool {
            guard let text = byIndex[matchedRuns[turn - 1]] else { return false }
            return !text.isEmpty
        }
        RuntimeTraceLogger.shared.trace(
            "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                + "gate=1 anchored=\(anchoredCount) covered=\(covered) ledger=\(ledger.highest)"
                + (noReplyTurns > 0 ? " no_reply=\(noReplyTurns)" : "")
                + (runHeads.count != contentLedger ? " runs=\(runHeads.count)" : "")
                + (l3Trimmed ? " l3_raw_tail=1" : ""))
        // Form ② TRIGGERED compaction (model-agnostic, rendering-only, zero engine
        // change): the brief is the cold-rebuild point, so compact at turn/char
        // checkpoints derived from the minimum cold-fill rate — NOT every turn.
        // Between checkpoints the boundary B is fixed and the raw tail appends, so
        // the engine's message-prefix gate passes (append-only reuse); at a
        // checkpoint B jumps and the bounded brief prefix cold-rebuilds once,
        // amortized over the interval. keep==0 => per-turn full chain (B).
        // Default: explicit env wins; otherwise the backend's declared default
        // (sparse/cloud = 2, trimmable = 0); a backend that cannot answer keeps 0
        // and records it.
        let resolvedDefaultKeep = declaredDefaultKeep ?? digestCompactionDefaultKeep
        let keep = RuntimeTuning.digestCompactionKeepRecent(declared: resolvedDefaultKeep)
        if RuntimeTuning.digestCompactionKeepRecentOverride == nil,
           resolvedDefaultKeep == nil {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_COMPACTION] default=keep0 note=no-backend-declaration "
                    + "session=\(RuntimeTraceLogger.short(sessionID))")
        }
        /// Why the raw tail starts where it does: the first run whose digest is
        /// not fully present. Without this the trace only says how many runs
        /// folded, and everything after it reads as policy instead of lag.
        func partialLine() -> String {
            guard covered < matchedRuns.count else { return "" }
            let head = matchedRuns[covered]
            let missing = (runMembers[head] ?? []).filter { byIndex[$0] == nil }
            return "partial covered=\(covered)/\(runHeads.count)"
                + " frontier=t\(head) no_digest=\(missing)"
        }
        if keep > 0 {
            let eligible = max(0, covered - keep)
            // Ruler is the rendered turn, not the client's raw bytes: a folded
            // turn keeps its question, one pointer per folded element, and the
            // digest header. Tool-leg originals never reach the prompt, so they
            // must not advance the checkpoint.
            func renderedTurnSize(_ turn: Int) -> Int {
                let start = genuineStarts[turn - 1]
                let end = spanEnd(after: turn)
                guard end > start + 1, let header = digestHeader(turn) else {
                    return messages[start..<end].reduce(0) {
                        $0 + (($1.object?["content"]?.messageText ?? "").count)
                    }
                }
                let question = messages[start].object?["content"]?.messageText.count ?? 0
                return question
                    + max(0, end - start - 2) * turnPointer(turn).count
                    + header.count
            }
            var renderedTurnChars: [Int] = []
            if eligible > 0 {
                for t in 1...eligible {
                    renderedTurnChars.append(renderedTurnSize(t))
                }
            }
            let triggerPolicy = RuntimeTuning.digestCompactionTriggerPolicy
            let triggerChars = RuntimeTuning.digestCompactionTriggerChars
            let triggerTurns = RuntimeTuning.digestCompactionTriggerTurns
            let renderedChars = renderedTurnChars.reduce(0, +)
            let renderedPct = windowTokens.map {
                String(format: "%.2f", Double(renderedChars) / (Double($0) * 2.0) * 100)
            }
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_COMPACTION] session=\(RuntimeTraceLogger.short(sessionID)) "
                + "policy=\(triggerPolicy.rawValue) trigger_chars=\(triggerChars) "
                + "trigger_turns=\(triggerTurns) eligible=\(eligible) "
                + "rendered_chars=\(renderedChars)"
                + (renderedPct.map { " rendered_pct=\($0)" } ?? ""))
            let boundary = DigestPrefixCompaction.boundary(
                turnChars: renderedTurnChars,
                triggerChars: triggerChars,
                triggerTurns: triggerTurns,
                policy: triggerPolicy)
            // Checkpoint interval: t1..B fold to pointers plus one brief and
            // B+1..B+keep keep per-turn headers, so the head changes only when B
            // advances. Below the first checkpoint (B == 0) there is no interval to
            // amortise, so the per-turn chain below does the same job turn by turn:
            // every covered turn folds, the rewrite stays at the fold boundary, and
            // nothing is withheld waiting for a checkpoint.
            let split = max(0, boundary - keep)
            if split > 0 {
                // Only rounds that produced something are worth a brief; a
                // no-reply round contributes an empty line to it otherwise.
                let old: [(turnIndex: Int, digest: String, group: String?)] =
                    (1...split).compactMap { run in
                        let head = matchedRuns[run - 1]
                        guard let digest = byIndex[head], !digest.isEmpty else { return nil }
                        return (turnIndex: head, digest: digest, group: semanticGroups[head])
                    }
                let blocks = (1...split).compactMap { sourceBlocks[matchedRuns[$0 - 1]] }
                let budget = RuntimeTuning.digestCompactionBudgetChars
                var brief: String?
                if !old.isEmpty {
                    brief = blocks.isEmpty
                        ? DigestPrefixCompaction.brief(old, budgetChars: budget)
                        : DigestPrefixCompaction.briefPreservingSources(
                            old, sourceBlocks: blocks, budgetChars: budget)
                    guard brief != nil else { return gateFail("l3_source_budget") }
                }
                // The compacted range folds to pointers and its brief takes the
                // last slot that range owns, so nothing is inserted or cut: the
                // array the client sent keeps its shape at every depth.
                for turn in 1...split where hasDigest(turn) {
                    foldTurn(turn, header: nil)
                }
                let end = spanEnd(after: split)
                if let brief, end > genuineStarts[split - 1] + 1,
                   let last = ((genuineStarts[split - 1] + 1)..<end)
                    .reversed().first(where: isFoldable) {
                    replacements[last] = "[Compacted turns t1..t\(split) brief] \(brief)"
                }
            }
            if boundary > split {
                for turn in (split + 1)...boundary {
                    guard let header = digestHeader(turn) else { continue }
                    foldTurn(turn, header: header)
                }
            }
            if boundary > 0 {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                        + "compacted t1..t\(boundary) keep=\(keep) covered=\(covered)")
            }
            let partial = partialLine()
            if !partial.isEmpty {
                RuntimeTraceLogger.shared.trace(
                    "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                        + partial)
            }
            // checkpoint renders here; before one exists we fall through to
            // the per-turn chain instead of returning the untouched history.
            if boundary > 0 {
                return renderedInPlace(
                    sessionID: sessionID, prefixEnd: genuineStarts[0],
                    replacements: replacements,
                    needIndex: needIndex, messages: messages)
            }
        }
        // keep==0: per-turn full digest chain (B bounded fail-open).
        for turn in 1...covered {
            guard let header = digestHeader(turn) else { continue }
            foldTurn(turn, header: header)
        }
        let partial = partialLine()
        if !partial.isEmpty {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_PREFIX] session=\(RuntimeTraceLogger.short(sessionID)) "
                    + partial)
        }
        return renderedInPlace(
            sessionID: sessionID, prefixEnd: genuineStarts[0],
            replacements: replacements,
            needIndex: needIndex, messages: messages)
    }

    /// Rewrite element TEXT in place. Nothing is inserted, deleted, reordered or
    /// re-roled — `out.count == messages.count` and every role/tool_call id is
    /// the client's own — which is what lets the next request anchor on the same
    /// prefix. A part array (multimodal content) is rewritten too: its text
    /// part takes the replacement and every non-text part stays in place.
    /// Fail-open: an element whose content is neither (a number, a bare object)
    /// keeps its bytes rather than having its shape replaced.
    private func renderedInPlace(
        sessionID: String,
        prefixEnd: Int,
        replacements: [Int: String],
        needIndex: Int,
        messages: [JSONValue]
    ) -> [JSONValue] {
        let applied = replacements
        var out = messages
        for (index, text) in applied where index >= 0 && index < out.count {
            guard var object = out[index].object else { continue }
            guard let content = object["content"] else {
                object["content"] = .string(text)
                out[index] = .object(object)
                continue
            }
            guard let replaced = TurnDigestRendering.substitutingElementContent(
                content, with: text) else { continue }
            object["content"] = replaced
            out[index] = .object(object)
        }
        RuntimeTraceLogger.shared.trace(TurnDigestRendering.digestSpanTraceLine(
            session: RuntimeTraceLogger.short(sessionID),
            prefixEnd: prefixEnd, folded: applied.count, kept: out.count,
            needIndex: needIndex, messages: messages, rendered: out))
        return out
    }

    // MARK: - Pure rendering rule forwarders

    // The rules live in `TurnDigestRendering`; these forwarders keep the
    // existing `HTTPServer.*` entry points that tests and callers use.

    static func renderedShape(
        previous: [String]?, current: [String]
    ) -> (lcp: Int, action: String) {
        TurnDigestRendering.renderedShape(previous: previous, current: current)
    }

    static func isStaleEnvironmentGap(
        _ messages: [JSONValue], from: Int, to: Int
    ) -> Bool {
        TurnDigestRendering.isStaleEnvironmentGap(messages, from: from, to: to)
    }

    static func digestSpanTraceLine(
        session: String,
        prefixEnd: Int,
        folded: Int,
        kept: Int,
        needIndex: Int,
        messages: [JSONValue],
        rendered: [JSONValue]? = nil
    ) -> String {
        TurnDigestRendering.digestSpanTraceLine(
            session: session, prefixEnd: prefixEnd, folded: folded,
            kept: kept, needIndex: needIndex, messages: messages,
            rendered: rendered)
    }

}
