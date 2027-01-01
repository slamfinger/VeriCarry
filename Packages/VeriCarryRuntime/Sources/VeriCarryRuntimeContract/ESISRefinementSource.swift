import Foundation
import CSQLite

extension ESISDatabase {

    // MARK: - Source resolution

    struct RefinementSource {
        let kind: String
        let ref: String
        let content: String
        let recordedAt: String?
        let turnKey: String?
        let nodeRoomID: String?
        let nodeID: String?
        let versionID: String?
        /// The text a change is measured against (`source_sha256`). A turn's
        /// `content` may carry the digests of the "continue" turns that follow
        /// it; its own digest is what identifies the source, so a later
        /// "continue" appended to the session must not look like the source of
        /// every claim anchored on that turn changed.
        var shaBasis: String? = nil
    }

    func refinementDigestExists(sessionID: String, turn: Int) throws -> Bool {
        let stmt = try prepare(
            "SELECT 1 FROM turn_digests WHERE session_id=? AND turn_index=? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turn))
        return try stepRowOrDone(stmt)
    }

    /// Resolve `node:<id>@<rev>` (or `node:<id>`, the current active version).
    func resolveRefinementNodeRef(_ raw: String) throws -> RefinementSource? {
        let body = String(raw.dropFirst("node:".count))
        guard !body.isEmpty else { return nil }
        var nodeID = body
        var requestedRevision: Int?
        if let at = body.lastIndex(of: "@") {
            let suffix = String(body[body.index(after: at)...])
            if let rev = Int(suffix), rev > 0 {
                nodeID = String(body[body.startIndex..<at])
                requestedRevision = rev
            }
        }
        guard !nodeID.isEmpty else { return nil }
        let sql: String
        if requestedRevision != nil {
            sql = """
            SELECT r.note_id, r.revision, r.title, p.claim, r.created_at,
                   r.room_id
              FROM note_revisions r
              JOIN project_notes p ON p.note_id = r.note_id
             WHERE r.node_id = ? AND r.revision = ? LIMIT 1;
            """
        } else {
            sql = """
            SELECT r.note_id, r.revision, r.title, p.claim, r.created_at,
                   r.room_id
              FROM note_revisions r
              JOIN project_notes p ON p.note_id = r.note_id
             WHERE r.node_id = ?
               AND r.revision = (SELECT MAX(q.revision) FROM note_revisions q
                                  WHERE q.node_id = r.node_id)
               AND r.status = 'active' LIMIT 1;
            """
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, nodeID)
        if let rev = requestedRevision { try bind(stmt, 2, Int64(rev)) }
        guard try stepRowOrDone(stmt) else { return nil }
        let versionID = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        let revision = Int(sqlite3_column_int64(stmt, 1))
        let title = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
        let bodyText = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
        let recorded = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
        let roomID = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
        return RefinementSource(
            kind: "node", ref: Self.refinementNodeVersionRef(nodeID: nodeID, revision: revision),
            content: title + "\n" + bodyText, recordedAt: recorded,
            turnKey: nil, nodeRoomID: roomID, nodeID: nodeID, versionID: versionID)
    }

    /// Resolve one source ref to its current content and recorded time.
    func resolveRefinementSource(_ rawRef: String) throws -> RefinementSource? {
        let text = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("node:") { return try resolveRefinementNodeRef(text) }

        if text.hasPrefix("settlement:") {
            let id = String(text.dropFirst("settlement:".count))
            guard !id.isEmpty else { return nil }
            let stmt = try prepare("""
            SELECT s.settled_at,
                   COALESCE(
                     (SELECT summary FROM settlement_summaries ss WHERE ss.settlement_id = s.settlement_id),
                     (SELECT CAST(o.content AS TEXT) FROM is_objects o WHERE o.object_id = s.payload_object_id),
                     CAST(s.payload AS TEXT),
                     '')
              FROM settlements s WHERE s.settlement_id=? LIMIT 1;
            """)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, id)
            guard try stepRowOrDone(stmt) else { return nil }
            let recorded = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
            let content = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            return RefinementSource(
                kind: "settlement", ref: "settlement:\(id)", content: content,
                recordedAt: recorded, turnKey: nil, nodeRoomID: nil,
                nodeID: nil, versionID: nil)
        }
        if text.hasPrefix("note:") {
            let id = String(text.dropFirst("note:".count))
            guard !id.isEmpty else { return nil }
            let stmt = try prepare(
                "SELECT claim, recorded_at FROM project_notes WHERE note_id=? LIMIT 1;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, id)
            guard try stepRowOrDone(stmt) else { return nil }
            let content = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let recorded = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            return RefinementSource(
                kind: "note", ref: "note:\(id)", content: content,
                recordedAt: recorded, turnKey: nil, nodeRoomID: nil,
                nodeID: nil, versionID: nil)
        }
        if text.hasPrefix("object:") {
            let id = String(text.dropFirst("object:".count))
            guard !id.isEmpty else { return nil }
            let stmt = try prepare(
                "SELECT CAST(content AS TEXT), created_at FROM is_objects WHERE object_id=? LIMIT 1;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, id)
            guard try stepRowOrDone(stmt) else { return nil }
            let content = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let recorded = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            return RefinementSource(
                kind: "object", ref: "object:\(id)", content: content,
                recordedAt: recorded, turnKey: nil, nodeRoomID: nil,
                nodeID: nil, versionID: nil)
        }

        // Turn source: `session:<id>#t<n>` or an unambiguous `<id-prefix>#t<n>`.
        var turnText = text
        if turnText.hasPrefix("session:") {
            turnText.removeFirst("session:".count)
        }
        guard let hash = turnText.lastIndex(of: "#") else { return nil }
        let prefix = String(turnText[turnText.startIndex..<hash])
        let turnPart = String(turnText[turnText.index(after: hash)...])
        guard !prefix.isEmpty, turnPart.hasPrefix("t"),
              let turn = Int(turnPart.dropFirst()), turn > 0 else { return nil }

        var sessionID = prefix
        if try !refinementDigestExists(sessionID: sessionID, turn: turn) {
            let match = try prepare("""
            SELECT DISTINCT session_id FROM turn_digests
             WHERE substr(session_id, 1, length(?)) = ?;
            """)
            defer { sqlite3_finalize(match) }
            try bind(match, 1, prefix)
            try bind(match, 2, prefix)
            var matches: [String] = []
            while try stepRowOrDone(match) {
                if let c = sqlite3_column_text(match, 0) { matches.append(String(cString: c)) }
            }
            guard matches.count == 1 else { return nil }
            sessionID = matches[0]
        }

        let stmt = try prepare(
            "SELECT digest, created_at FROM turn_digests WHERE session_id=? AND turn_index=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turn))
        guard try stepRowOrDone(stmt) else { return nil }
        let digest = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        let recorded = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
        let canonical = "session:\(sessionID)#t\(turn)"
        // A human "continue" is not a turn of its own: the answer after it belongs
        // to the turn it continues. Its digest rides along in this turn's source
        // text (a "continue" turn is never an anchor — G21), so merging loses
        // nothing. The fingerprint stays the turn's own digest.
        let tail = try refinementContinuationTail(sessionID: sessionID, after: turn)
        return RefinementSource(
            kind: "turn", ref: canonical, content: tail.isEmpty ? digest : digest + "\n" + tail,
            recordedAt: recorded, turnKey: canonical, nodeRoomID: nil,
            nodeID: nil, versionID: nil, shaBasis: digest)
    }

    /// Digests of the "continue" turns that immediately follow `turn` in the
    /// same session, joined on their own lines; empty when none.
    func refinementContinuationTail(sessionID: String, after turn: Int) throws -> String {
        var parts: [String] = []
        var next = turn + 1
        while true {
            guard let digest = try refinementTurnDigest(sessionID: sessionID, turn: next),
                  try refinementTurnIsContinuation("session:\(sessionID)#t\(next)") else { break }
            parts.append(digest)
            next += 1
        }
        return parts.joined(separator: "\n")
    }

    func refinementTurnDigest(sessionID: String, turn: Int) throws -> String? {
        let stmt = try prepare(
            "SELECT digest FROM turn_digests WHERE session_id=? AND turn_index=? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turn))
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// The fingerprint a source is tracked by: its `shaBasis` when set (a
    /// turn's own digest), otherwise its whole content.
    func refinementSourceFingerprint(_ src: RefinementSource) -> String {
        sha256Hex(src.shaBasis ?? src.content)
    }

    func refinementRoomTurns(_ roomID: String) throws -> [RefinementSource] {
        let stmt = try prepare("""
        SELECT st.session_id, st.turn_index, td.digest, td.created_at
          FROM space_turns st
          LEFT JOIN turn_digests td
                 ON td.session_id = st.session_id AND td.turn_index = st.turn_index
         WHERE st.space_id = ?
         ORDER BY st.session_id, st.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, roomID)
        var out: [RefinementSource] = []
        while try stepRowOrDone(stmt) {
            let sid = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let turn = Int(sqlite3_column_int64(stmt, 1))
            let digest = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let rec = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            let canonical = "session:\(sid)#t\(turn)"
            out.append(RefinementSource(
                kind: "turn", ref: canonical, content: digest,
                recordedAt: rec, turnKey: canonical, nodeRoomID: nil,
                nodeID: nil, versionID: nil))
        }
        return out
    }

    enum RefinementAnchorFailure {
        case unresolved, outsideRoom, emptyQuote, quoteMismatch, continuationTurn

        var code: String {
            switch self {
            case .unresolved: return "G1"
            case .outsideRoom: return "G2"
            case .emptyQuote, .quoteMismatch: return "G4"
            case .continuationTurn: return "G21"
            }
        }
    }

    /// A human "continue" is not a question: the answer after it belongs to
    /// the turn it continues. Such a turn may be dropped, but it must not
    /// become a source/dependency of a claim.
    ///
    /// Only a bare carry-on counts: a question with an instruction
    /// ("continue, change X to Y") is an ordinary turn and stays a usable source.
    static let refinementContinuationQuestions: [String] = [
        "继续", "继续吧", "继续啊", "继续呀", "继续下去", "继续做", "继续跑",
        "继续处理", "继续执行", "继续推进", "继续开始", "请继续", "请继续吧",
        "接着", "接着吧", "接着说", "接着来", "往下", "往下说",
        "continue", "go on", "keep going", "carry on", "resume", "go ahead",
    ]

    static func refinementIsContinuationQuestion(_ text: String) -> Bool {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while let last = t.last, "。.!！?？~～ ".contains(last) { t.removeLast() }
        guard !t.isEmpty else { return false }
        return refinementContinuationQuestions.contains(t)
    }

    /// Where a "continue" turn's content went: its digest is merged into the
    /// turn it continues, so the text is quoted through that turn's ref.
    static func refinementContinuationMergeNote(_ ref: String) -> String {
        guard let (session, turn) = refinementTurnIdentity(ref), turn > 1 else { return "" }
        return "（它的 digest 已并入上一轮 session:\(session)#t\(turn - 1) 的原文，可从那里引）"
    }

    /// The same questions as `chat_turn_ledger.question_sha256` stores them,
    /// so a turn whose question message row is gone is still recognisable.
    static let refinementContinuationQuestionHashes: Set<String> = {
        var out = Set<String>()
        for base in refinementContinuationQuestions {
            for text in [base, base.capitalized] {
                for suffix in ["", "。", "！", "!", ".", "~", "～", "…", " "] {
                    out.insert(NativeSHA256.hexDigest(Data((text + suffix).utf8)))
                }
            }
        }
        return out
    }()

    /// The user question recorded for a turn (`session:<id>#t<n>`).
    func refinementTurnQuestion(turnKey: String) throws -> String? {
        guard let (session, turn) = Self.refinementTurnIdentity(turnKey) else { return nil }
        let stmt = try prepare("""
        SELECT coalesce(nullif(m.content, ''), o.content)
          FROM turn_digests td
          LEFT JOIN chat_messages m ON m.id = td.question_message_id
          LEFT JOIN is_objects o ON o.object_id = m.content_object_id
         WHERE td.session_id = ? AND td.turn_index = ? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, session)
        try bind(stmt, 2, Int64(turn))
        guard try stepRowOrDone(stmt), sqlite3_column_type(stmt, 0) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// `chat_turn_ledger.question_sha256` for a turn, when the ledger kept one.
    func refinementTurnQuestionHash(turnKey: String) throws -> String? {
        guard let (session, turn) = Self.refinementTurnIdentity(turnKey) else { return nil }
        let stmt = try prepare("""
        SELECT question_sha256 FROM chat_turn_ledger
         WHERE session_id = ? AND turn_index = ? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, session)
        try bind(stmt, 2, Int64(turn))
        guard try stepRowOrDone(stmt), sqlite3_column_type(stmt, 0) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    func refinementTurnIsContinuation(_ turnKey: String?) throws -> Bool {
        guard let turnKey else { return false }
        if let question = try refinementTurnQuestion(turnKey: turnKey) {
            return Self.refinementIsContinuationQuestion(question)
        }
        guard let hash = try refinementTurnQuestionHash(turnKey: turnKey) else { return false }
        return Self.refinementContinuationQuestionHashes.contains(hash)
    }

    /// For a rejected quote, the closest verbatim span in the source. A model
    /// that paraphrased a digest should be told what to quote instead of
    /// re-reading the source turn by turn.
    static func refinementNearestSpan(
        _ quote: String, in content: String, limit: Int = 120
    ) -> String? {
        let q = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 4, !content.isEmpty else { return nil }
        let qTokens = refinementTokens(q)
        guard !qTokens.isEmpty else { return nil }
        let chars = Array(content)
        let win = min(max(q.count, 8), min(chars.count, limit))
        guard chars.count >= win, win > 0 else { return nil }
        var best = 0.0
        var bestStart = 0
        let step = max(1, win / 4)
        var i = 0
        while i + win <= chars.count {
            let window = String(chars[i..<(i + win)])
            let score = Double(qTokens.intersection(refinementTokens(window)).count)
                / Double(qTokens.count)
            if score > best {
                best = score
                bestStart = i
            }
            i += step
        }
        guard best >= 0.3 else { return nil }
        return String(chars[bestStart..<(bestStart + win)])
    }

    static func refinementQuoteOverlap(_ quote: String, _ content: String) -> Double {
        let q = ESISDatabase.refinementTokens(quote)
        guard !q.isEmpty else { return 0 }
        let c = ESISDatabase.refinementTokens(content)
        return Double(q.intersection(c).count) / Double(q.count)
    }

    /// A defect detail has to be readable on its own: a bare `session:…#tN` is
    /// a pointer, so pair it with what the source or the quote actually says.
    static func refinementClipped(_ text: String, limit: Int = 48) -> String {
        let flat = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if flat.count <= limit { return flat }
        return String(flat.prefix(limit)) + "…"
    }

    func refinementRefWithPreview(_ ref: String) -> String {
        guard let src = try? resolveRefinementSource(ref) else { return ref }
        let clip = Self.refinementClipped(src.content)
        return clip.isEmpty ? ref : "\(ref) · \(clip)"
    }

    /// Resolve an anchor and require its quote to occur verbatim in the source.
    /// A model sometimes paraphrases a turn digest while still naming the exact
    /// ref. If the paraphrase clearly overlaps the digest, re-anchor it to the
    /// whole digest (a verbatim source span) instead of rejecting the plan.
    func resolveRefinementAnchor(
        _ anchor: RefinementAnchor, roomID: String, roomKeys: Set<String>
    ) throws -> (RefinementSource?, String?, RefinementAnchorFailure?) {
        guard let src = try resolveRefinementSource(anchor.ref) else {
            return (nil, nil, .unresolved)
        }
        if src.kind == "turn" {
            guard let tk = src.turnKey, roomKeys.contains(tk) else {
                return (nil, nil, .outsideRoom)
            }
        }
        if src.kind == "node" {
            guard src.nodeRoomID == roomID else { return (nil, nil, .outsideRoom) }
        }
        let quote = anchor.quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return (src, nil, .emptyQuote) }
        if src.kind == "turn", try refinementTurnIsContinuation(src.turnKey) {
            return (src, nil, .continuationTurn)
        }
        if src.content.contains(quote) { return (src, quote, nil) }
        if src.kind == "turn", quote.count >= 6,
           Self.refinementQuoteOverlap(quote, src.content) >= 0.35 {
            return (src, src.content, nil)
        }
        return (src, nil, .quoteMismatch)
    }
}
