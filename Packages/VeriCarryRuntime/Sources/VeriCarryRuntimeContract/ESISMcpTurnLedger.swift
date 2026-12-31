import Foundation
import CSQLite

/// MCP turn ledger: dispositions, live-turn settling, turn index, imported
/// ledger backfill. Split verbatim from ESISInfoSpace.swift along its existing
/// MARK sections; no logic change.

extension ESISDatabase {
    // MARK: - MCP turn ledger

    /// The next turn index.
    ///
    /// It once only looked at the max of `chat_turn_ledger` — a knowledge-only
    /// generation has that table empty, so new turns restarted at `#t1` while
    /// `note_sources` still held last generation's `session:<id>#t1`: one ref, two
    /// meanings (both the old digest anchor and the new turn anchor). The high water
    /// mark (`session_turn_highwater`, written by the generation copy and by every
    /// accepted live turn — a refused conflicting slot reads the ledger back and
    /// writes nothing) makes indices continue across generations.
    func nextLiveTurnIndex(sessionID: String) throws -> Int {
        var highest = 0
        let ledger = try prepare("""
        SELECT COALESCE(MAX(l.turn_index), 0) FROM chat_turn_ledger l
         WHERE l.session_id=? AND \(Self.legacyTurnPredicate);
        """)
        defer { sqlite3_finalize(ledger) }
        try bind(ledger, 1, sessionID)
        if try stepRowOrDone(ledger) {
            highest = max(highest, Int(sqlite3_column_int64(ledger, 0)))
        }
        if try tableExists("turn_digests") {
            let digests = try prepare("""
            SELECT COALESCE(MAX(turn_index), 0) FROM turn_digests WHERE session_id=?;
            """)
            defer { sqlite3_finalize(digests) }
            try bind(digests, 1, sessionID)
            if try stepRowOrDone(digests) {
                highest = max(highest, Int(sqlite3_column_int64(digests, 0)))
            }
        }
        if try tableExists("session_turn_highwater") {
            let mark = try prepare("""
            SELECT max_turn_index FROM session_turn_highwater WHERE session_id=?;
            """)
            defer { sqlite3_finalize(mark) }
            try bind(mark, 1, sessionID)
            if try stepRowOrDone(mark) {
                highest = max(highest, Int(sqlite3_column_int64(mark, 0)))
            }
        }
        return highest + 1
    }

    /// Record that `sessionID` has now used up to `turnIndex`.
    ///
    /// `nextLiveTurnIndex` reads this table to continue numbering across a
    /// generation switch, so the live path writes it in the same transaction
    /// as the ledger row it just allocated. A knowledge-only generation has no
    /// `chat_turn_ledger` to fall back on: if the mark were only inherited
    /// from `buildKnowledgeGeneration`, the live store's copy would stay at
    /// whatever the previous generation handed over.
    private func recordTurnHighwater(sessionID: String, turnIndex: Int) throws {
        guard try tableExists("session_turn_highwater") else { return }
        try execBinding("""
        INSERT INTO session_turn_highwater(session_id, max_turn_index) VALUES(?,?)
        ON CONFLICT(session_id) DO UPDATE SET max_turn_index =
            MAX(session_turn_highwater.max_turn_index, excluded.max_turn_index);
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, Int64(turnIndex))
        }
    }

    /// What the ledger knows after recording one round number.
    ///
    /// `missing` are the round indices between the first recorded turn and the
    /// highest seen index that never arrived. It is a fact about calls, not
    /// about the agent's internals: a gap means the caller skipped a number it
    /// itself chose. Numbers below the first recorded turn are not counted:
    /// after a generation switch the ledger continues the previous
    /// generation's high-water, so a session's numbering can begin at 49 with
    /// 1..48 belonging to the old generation rather than to lost writes.
    public struct TurnLedgerReport: Sendable, Equatable {
        public let sessionID: String
        public let turnIndex: Int
        public let entered: Int
        public let highest: Int
        public let missing: [Int]
        /// Set when this round number already belongs to a different request.
        /// The ledger keeps the first owner; the second one is not silently
        /// merged, because two agents sharing a session id would otherwise
        /// lose a round each time their numbers collided.
        public let conflict: String?

        public var isContinuous: Bool { missing.isEmpty }

        func withConflict(_ owner: String) -> TurnLedgerReport {
            TurnLedgerReport(
                sessionID: sessionID, turnIndex: turnIndex, entered: entered,
                highest: highest, missing: missing, conflict: owner)
        }
    }

    public struct TurnSettlementDecision: Sendable, Equatable {
        public let turnIndex: Int?
        public let disposition: String
        public let basis: String
        public let evidence: String?

        public init(
            turnIndex: Int?, disposition: String, basis: String, evidence: String?
        ) {
            self.turnIndex = turnIndex
            self.disposition = disposition
            self.basis = basis
            self.evidence = evidence
        }

        public var schedulesDigest: Bool { turnIndex != nil && disposition == "accepted" }
    }

    public struct TurnDispositionRecord: Sendable, Equatable {
        public let requestID: String
        public let sourceTurnIndex: Int?
        public let canonicalTurnIndex: Int?
        public let disposition: String
        public let basis: String
        public let evidence: String?
    }

    public func turnDispositions(sessionID: String) throws -> [TurnDispositionRecord] {
        let stmt = try prepare("""
        SELECT request_id, source_turn_index, canonical_turn_index,
               disposition, basis, evidence
          FROM turn_dispositions WHERE session_id=? ORDER BY created_at, request_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        var rows: [TurnDispositionRecord] = []
        while try stepRowOrDone(stmt) {
            func optionalInt(_ index: Int32) -> Int? {
                sqlite3_column_type(stmt, index) == SQLITE_NULL
                    ? nil : Int(sqlite3_column_int64(stmt, index))
            }
            func optionalText(_ index: Int32) -> String? {
                sqlite3_column_text(stmt, index).map { String(cString: $0) }
            }
            rows.append(TurnDispositionRecord(
                requestID: optionalText(0) ?? "", sourceTurnIndex: optionalInt(1),
                canonicalTurnIndex: optionalInt(2), disposition: optionalText(3) ?? "",
                basis: optionalText(4) ?? "", evidence: optionalText(5)))
        }
        return rows
    }

    /// Settle identity, auxiliary folding and index allocation under one write lock.
    public func settleLiveTurn(
        sessionID: String,
        requestID: String,
        question: String,
        answer: String,
        declaredAux: Bool,
        transcriptAuxiliary: Bool,
        at: Date = Date(),
        window: TimeInterval = 15,
        reuseOnly: Bool = false
    ) throws -> TurnSettlementDecision {
        try transactionResult {
            let existing = try prepare("""
            SELECT turn_index FROM chat_turn_ledger
             WHERE session_id=? AND request_id=? LIMIT 1;
            """)
            defer { sqlite3_finalize(existing) }
            try bind(existing, 1, sessionID)
            try bind(existing, 2, requestID)
            if try stepRowOrDone(existing) {
                return TurnSettlementDecision(
                    turnIndex: Int(sqlite3_column_int64(existing, 0)),
                    disposition: "accepted", basis: "idempotent_ledger", evidence: nil)
            }

            let prior = try prepare("""
            SELECT source_turn_index, canonical_turn_index, disposition, basis, evidence
              FROM turn_dispositions WHERE session_id=? AND request_id=? LIMIT 1;
            """)
            defer { sqlite3_finalize(prior) }
            try bind(prior, 1, sessionID)
            try bind(prior, 2, requestID)
            if try stepRowOrDone(prior) {
                func optionalInt(_ index: Int32) -> Int? {
                    sqlite3_column_type(prior, index) == SQLITE_NULL
                        ? nil : Int(sqlite3_column_int64(prior, index))
                }
                func optionalText(_ index: Int32) -> String? {
                    sqlite3_column_text(prior, index).map { String(cString: $0) }
                }
                let storedDisposition = optionalText(2) ?? ""
                return TurnSettlementDecision(
                    turnIndex: storedDisposition == "accepted" ? optionalInt(1) : nil,
                    disposition: storedDisposition,
                    basis: optionalText(3) ?? "", evidence: optionalText(4))
            }

            let questionHash = TurnDigestText.sourceSHA256(question)
            let answerHash = TurnDigestText.sourceSHA256(answer)
            let candidate = try prepare("""
            SELECT l.turn_index, CAST(o.content AS TEXT)
              FROM chat_turn_ledger l
              JOIN chat_messages m
                ON m.session_id=l.session_id AND m.request_id=l.request_id
               AND m.role='assistant'
              JOIN is_objects o ON o.object_id=m.content_object_id
             WHERE l.session_id=? AND l.question_sha256=?
               AND \(Self.legacyTurnPredicate)
               AND l.seen_at>=?
             ORDER BY l.seen_at DESC, l.turn_index DESC LIMIT 1;
            """)
            defer { sqlite3_finalize(candidate) }
            try bind(candidate, 1, sessionID)
            try bind(candidate, 2, questionHash)
            // Zero-call reuse has no old/new distinction: nothing was generated this turn,
            // so nobody did new work. The time window applies only to retries of real
            // generation (same question and answer within 15 s count as one). Judging
            // reuse by that window would turn a replay outside it into a new turn, so
            // reuse matches the whole table: question and answer already on record is a replay.
            try bind(candidate, 3, Self.stamp(
                reuseOnly ? Date(timeIntervalSinceReferenceDate: 0)
                    : at.addingTimeInterval(-window)))
            var source: Int?
            if try stepRowOrDone(candidate) {
                source = Int(sqlite3_column_int64(candidate, 0))
                let candidateAnswer = sqlite3_column_text(candidate, 1)
                    .map { String(cString: $0) } ?? ""
                if !declaredAux && !transcriptAuxiliary,
                   TurnDigestText.sourceSHA256(candidateAnswer) != answerHash
                {
                    source = nil
                }
            } else if declaredAux || transcriptAuxiliary {
                try writeTurnDisposition(
                    sessionID: sessionID, requestID: requestID, sourceTurnIndex: nil,
                    canonicalTurnIndex: nil,
                    disposition: declaredAux ? "aux_header" : "fingerprint",
                    basis: declaredAux ? "declared_auxiliary" : "no_suggestion_transcript",
                    evidence: "canonical_question_sha256=\(questionHash);unmatched=1",
                    at: at)
                return TurnSettlementDecision(
                    turnIndex: nil,
                    disposition: declaredAux ? "aux_header" : "fingerprint",
                    basis: declaredAux ? "declared_auxiliary" : "no_suggestion_transcript",
                    evidence: "canonical_question_sha256=\(questionHash);unmatched=1")
            }

            if let source {
                let disposition = declaredAux ? "aux_header" : "fingerprint"
                let basis = declaredAux
                    ? "declared_auxiliary"
                    : (transcriptAuxiliary ? "no_suggestion_transcript" : "same_question_answer")
                let evidence =
                    "canonical_question_sha256=\(questionHash);answer_sha256=\(answerHash)"
                    + ";window_seconds=\(Int(window))"
                try writeTurnDisposition(
                    sessionID: sessionID, requestID: requestID, sourceTurnIndex: source,
                    canonicalTurnIndex: source, disposition: disposition, basis: basis,
                    evidence: evidence, at: at)
                return TurnSettlementDecision(
                    turnIndex: nil, disposition: disposition, basis: basis, evidence: evidence)
            }

            let turnIndex = try nextLiveTurnIndex(sessionID: sessionID)
            let sourceTimeColumn = try columnExists("chat_turn_ledger", "source_time")
                ? "source_time" : "seen_at"
            try execBinding("""
            INSERT INTO chat_turn_ledger(
                session_id, turn_index, request_id, seen_at, question_sha256, \(sourceTimeColumn)
            ) VALUES(?,?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
                try bind(stmt, 3, requestID)
                try bind(stmt, 4, Self.stamp(at))
                try bind(stmt, 5, questionHash)
                try bind(stmt, 6, Self.isoUTC(at))
            }
            // The round is used: the high-water mark says so while this
            // generation is still the live store (see `nextLiveTurnIndex`).
            try recordTurnHighwater(sessionID: sessionID, turnIndex: turnIndex)
            try execBinding("""
            UPDATE turn_dispositions
               SET source_turn_index=?, canonical_turn_index=?,
                   evidence='canonical_question_sha256=' || ? || ';canonical_turn_index=' || ?
             WHERE session_id=? AND source_turn_index IS NULL
               AND disposition IN ('aux_header', 'fingerprint')
               AND evidence LIKE ? AND created_at>=?;
            """) { stmt in
                try bind(stmt, 1, Int64(turnIndex))
                try bind(stmt, 2, Int64(turnIndex))
                try bind(stmt, 3, questionHash)
                try bind(stmt, 4, String(turnIndex))
                try bind(stmt, 5, sessionID)
                try bind(stmt, 6, "%canonical_question_sha256=\(questionHash);unmatched=1")
                try bind(stmt, 7, Self.stamp(at.addingTimeInterval(-window)))
            }
            return TurnSettlementDecision(
                turnIndex: turnIndex, disposition: "accepted",
                basis: "server_allocated", evidence: "canonical_question_sha256=\(questionHash)")
        }
    }

    private func writeTurnDisposition(
        sessionID: String, requestID: String, sourceTurnIndex: Int?,
        canonicalTurnIndex: Int?, disposition: String, basis: String,
        evidence: String?, at: Date
    ) throws {
        try execBinding("""
        INSERT INTO turn_dispositions(
            session_id, request_id, source_turn_index, canonical_turn_index,
            disposition, basis, evidence, created_at)
        VALUES(?,?,?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, requestID)
            if let sourceTurnIndex { try bind(stmt, 3, Int64(sourceTurnIndex)) }
            else { try bindNull(stmt, 3) }
            if let canonicalTurnIndex { try bind(stmt, 4, Int64(canonicalTurnIndex)) }
            else { try bindNull(stmt, 4) }
            try bind(stmt, 5, disposition)
            try bind(stmt, 6, basis)
            try bind(stmt, 7, evidence)
            try bind(stmt, 8, Self.stamp(at))
        }
    }

    /// Record that `turnIndex` arrived for `sessionID`, then report the ledger.
    /// Re-recording the same index is a no-op; the request id is kept from the
    /// first arrival so a retry cannot rewrite the round it named.
    public func recordTurnIndex(
        sessionID: String, turnIndex: Int, requestID: String, at: Date = Date()
    ) throws -> TurnLedgerReport {
        try transactionResult {
            if let owner = try turnLedgerOwner(sessionID: sessionID, turnIndex: turnIndex),
                owner != requestID
            {
                // Same slot, different owner. Refusing is the only honest
                // outcome: overwriting would rewrite history, and ignoring
                // would drop a round while the count still looked right.
                return try turnLedger(sessionID: sessionID, turnIndex: turnIndex)
                    .withConflict(owner)
            }
            // source_time is a backfill-tool column, not a migration one, so a new database
            // may lack it: write it when present, else fall back to four columns.
            if try columnExists("chat_turn_ledger", "source_time") {
                try execBinding("""
                INSERT OR IGNORE INTO chat_turn_ledger(
                    session_id, turn_index, request_id, seen_at, source_time
                ) VALUES(?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, sessionID)
                    try bind(stmt, 2, Int64(turnIndex))
                    try bind(stmt, 3, requestID)
                    try bind(stmt, 4, Self.stamp(at))
                    // Whoever records a turn knows when it happened: the timestamp lands with the write,
                    // no later recovery from source files. Format matches the backfill tool: UTC ISO,
                    // seen_at bit-exact for graph rebuilds, source_time human-readable. Two formats
                    // in one column would make the next backfill rewrite live rows.
                    try bind(stmt, 5, Self.isoUTC(at))
                }
                // History normalization does not happen here. A write writes only its own row:
                // scanning the whole table on every write pays history's debt on the normal path,
                // and that cost grows with history. That debt belongs to `backfillSourceTimes`
                // (once at startup or on demand), which already rewrites live rows per their seen_at.
            } else {
                try execBinding("""
                INSERT OR IGNORE INTO chat_turn_ledger(
                    session_id, turn_index, request_id, seen_at) VALUES(?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, sessionID)
                    try bind(stmt, 2, Int64(turnIndex))
                    try bind(stmt, 3, requestID)
                    try bind(stmt, 4, Self.stamp(at))
                }
            }
            try recordTurnHighwater(sessionID: sessionID, turnIndex: turnIndex)
            return try turnLedger(sessionID: sessionID, turnIndex: turnIndex)
        }
    }

    private func turnLedgerOwner(sessionID: String, turnIndex: Int) throws -> String? {
        let stmt = try prepare("""
        SELECT request_id FROM chat_turn_ledger
        WHERE session_id=? AND turn_index=? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        guard try stepRowOrDone(stmt), let text = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: text)
    }

    /// Read-only ledger state for one session and the round just recorded.
    public func turnLedger(
        sessionID: String, turnIndex: Int = 0
    ) throws -> TurnLedgerReport {
        let stmt = try prepare("""
        SELECT l.turn_index FROM chat_turn_ledger l
         WHERE l.session_id=? AND \(Self.legacyTurnPredicate)
         ORDER BY l.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        var seen: [Int] = []
        while try stepRowOrDone(stmt) {
            seen.append(Int(sqlite3_column_int64(stmt, 0)))
        }
        let highest = seen.last ?? 0
        let present = Set(seen)
        // A generation switch copies the old high-water so this generation's
        // numbering continues it (`#t49` after `#t48`) instead of reusing the
        // refs the knowledge-only DB still anchors. Those earlier numbers have
        // no rows here and never will: a gap is a hole inside what this ledger
        // recorded, not the numbering it started from.
        let floor = seen.first ?? 1
        let missing = highest > 0 ? (floor...highest).filter { !present.contains($0) } : []
        return TurnLedgerReport(
            sessionID: sessionID, turnIndex: turnIndex, entered: seen.count,
            highest: highest, missing: missing, conflict: nil)
    }

    /// Result of backfilling the turn ledger for an imported session.
    public struct ImportedLedgerReport: Sendable, Equatable {
        /// Number of sessions backfilled this run (had candidates, no ledger rows before).
        public let sessionsFilled: Int
        /// Turns written by this backfill run, not the cumulative total.
        public let turnsInserted: Int
        /// External sessions skipped entirely because they already have turn numbers.
        public let sessionsKept: Int
        /// Sessions and messages this run cannot backfill because they lack request_id.
        public let sessionsUnkeyed: Int
        public let messagesUnkeyed: Int
        /// Total imported turns after backfill, including turns from earlier runs.
        public let importedTurnsTotal: Int
    }

    /// Backfill a turn ledger for bridge-imported historical sessions in arrival order.
    ///
    /// Backfill only external sessions with no ledger rows; skip sessions that already
    /// have turn numbers. MCP numbers are caller-chosen, imported numbers are derived;
    /// mixing both makes gaps no longer mean missing writes. Use origin, not prefix.
    ///
    /// Turn number is each request_id's first message rank ordered by (time, id).
    /// Write in one transaction; repeated calls are no-ops.
    @discardableResult
    public func backfillImportedTurnLedger() throws -> ImportedLedgerReport {
        try transactionResult {
            func count(_ sql: String) throws -> Int {
                let stmt = try prepare(sql)
                defer { sqlite3_finalize(stmt) }
                return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
            }
            let kept = try count("""
            SELECT COUNT(DISTINCT m.session_id) FROM chat_messages m
             WHERE m.source_kind='external'
               AND EXISTS (SELECT 1 FROM chat_turn_ledger l
                            WHERE l.session_id=m.session_id);
            """)
            let unkeyedSessions = try count("""
            SELECT COUNT(DISTINCT session_id) FROM chat_messages
             WHERE request_id IS NULL
               AND session_id NOT IN (SELECT session_id FROM chat_turn_ledger);
            """)
            let unkeyedMessages = try count("""
            SELECT COUNT(*) FROM chat_messages
             WHERE request_id IS NULL
               AND session_id NOT IN (SELECT session_id FROM chat_turn_ledger);
            """)
            let fillable = try count("""
            SELECT COUNT(DISTINCT session_id) FROM chat_messages
             WHERE source_kind='external' AND request_id IS NOT NULL
               AND session_id NOT IN (SELECT session_id FROM chat_turn_ledger);
            """)
            try rawExec( """
            INSERT INTO chat_turn_ledger(
                session_id, turn_index, request_id, seen_at, origin)
            SELECT b.session_id,
                   ROW_NUMBER() OVER (
                       PARTITION BY b.session_id ORDER BY b.first_at, b.first_id),
                   b.request_id,
                   (SELECT m.created_at FROM chat_messages m WHERE m.id=b.first_id),
                   'import'
              FROM (SELECT session_id, request_id,
                           MIN(CAST(created_at AS REAL)) AS first_at,
                           MIN(id) AS first_id
                      FROM chat_messages
                     WHERE source_kind='external' AND request_id IS NOT NULL
                       AND session_id NOT IN (SELECT session_id FROM chat_turn_ledger)
                     GROUP BY session_id, request_id) b;
            """)
            return ImportedLedgerReport(
                sessionsFilled: fillable,
                turnsInserted: Int(sqlite3_changes(handle)),
                sessionsKept: kept,
                sessionsUnkeyed: unkeyedSessions,
                messagesUnkeyed: unkeyedMessages,
                importedTurnsTotal: try count(
                    "SELECT COUNT(*) FROM chat_turn_ledger WHERE origin='import';"))
        }
    }

    /// Request id recorded for a turn in the ledger. Both imported and MCP turns read
    /// it here, so callers need not know how it is derived.
    public func turnLedgerRequestID(sessionID: String, turnIndex: Int) throws -> String? {
        let stmt = try prepare("""
        SELECT request_id FROM chat_turn_ledger
         WHERE session_id=? AND turn_index=? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: c)
    }

    /// The session whose round arrived most recently, for a status display.
    public func latestTurnLedgerSessionID() throws -> String? {
        let stmt = try prepare("""
        SELECT session_id FROM chat_turn_ledger ORDER BY seen_at DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        guard try stepRowOrDone(stmt), let text = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: text)
    }
}
