import Foundation
import CSQLite

/// Turn digests: what each turn asked and answered, readable later — records,
/// keywords, fork rebuild, undigested turns and gap counts. Split verbatim
/// from ESISInfoSpace.swift along its existing MARK sections; no logic change.

extension ESISDatabase {
    // MARK: - Turn Digests (what each turn asked and answered, readable later)

    /// Distilled result of one conversation turn. The body is not here: question and
    /// answer live in `is_objects`, fetched via `chat_messages.content_object_id`.
    public struct TurnDigestRecord: Equatable, Sendable {
        public let sessionID: String
        public let turnIndex: Int
        public let questionMessageID: Int64?
        public let answerMessageID: Int64?
        public let digest: String
        public let keywords: [String]
        public let model: String?
        /// `model` (model tier) or `mechanical` (mechanical tier); NULL when unset.
        public let lane: String?
        /// Model id that answered (cloud model name, `org/name` local); NULL when unset
        public let sourceRoute: String?
        public let createdAt: String
    }

    /// Writes a turn digest and splits its keywords into `keywords` / `turn_keywords`.
    ///
    /// Rewriting the same turn overwrites rather than inserts: a digest is derived and
    /// rerunning the model can differ, so one latest row matches `chat_turn_ledger`.
    /// Persist source fingerprints for newly-written turn digests. This
    /// idempotent DDL is independent of numbered migrations so this PR remains
    /// migration-order independent from the concurrent MCP identity change.
    /// Legacy digest rows have no receipt and are treated as stale on replay.
    func ensureTurnDigestSourceSchema() throws {
        try rawExec( """
        CREATE TABLE IF NOT EXISTS turn_digest_sources(
            session_id TEXT NOT NULL,
            turn_index INTEGER NOT NULL,
            question_sha256 TEXT NOT NULL,
            answer_sha256 TEXT NOT NULL,
            PRIMARY KEY(session_id, turn_index));
        """)
    }

    /// Write the per-turn memory accounting (see migration v65).
    ///
    /// Measurement only: no reader gates on this row, so a caller may ignore a
    /// failure. Upsert keeps the newest count for a turn; a re-digested turn
    /// simply replaces its own line.
    public func recordTurnMemory(
        sessionID: String, turnIndex: Int,
        rawChars: Int, digestChars: Int,
        anchorTotal: Int, anchorKept: Int,
        lane: String? = nil, model: String? = nil,
        updatedAt: Date = Date()
    ) throws {
        try execBinding("""
        INSERT INTO turn_memory(
            session_id, turn_index, raw_chars, digest_chars,
            anchor_total, anchor_kept, lane, model, updated_at)
        VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(session_id, turn_index) DO UPDATE SET
            raw_chars=excluded.raw_chars, digest_chars=excluded.digest_chars,
            anchor_total=excluded.anchor_total, anchor_kept=excluded.anchor_kept,
            lane=COALESCE(excluded.lane, turn_memory.lane),
            model=COALESCE(excluded.model, turn_memory.model),
            updated_at=excluded.updated_at;
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, Int64(turnIndex))
            try bind(stmt, 3, Int64(rawChars))
            try bind(stmt, 4, Int64(digestChars))
            try bind(stmt, 5, Int64(anchorTotal))
            try bind(stmt, 6, Int64(anchorKept))
            try bind(stmt, 7, lane)
            try bind(stmt, 8, model)
            try bind(stmt, 9, Self.stamp(updatedAt))
        }
    }

    @discardableResult
    public func recordTurnDigest(
        sessionID: String, turnIndex: Int,
        questionMessageID: Int64? = nil, answerMessageID: Int64? = nil,
        digest: String, keywords: String, model: String? = nil,
        lane: String? = nil, sourceRoute: String? = nil,
        createdAt: Date = Date(),
        requestSpaceAssignment: Bool = false,
        expectedQuestionSHA256: String? = nil,
        expectedAnswerSHA256: String? = nil,
        /// The empty digest is the honest stand-in for a round that got no
        /// reply (see `recordNoReplyTurn`); every other caller stays strict.
        allowEmptyDigest: Bool = false,
        /// First writer wins: a digest already on disk is returned untouched
        /// instead of being overwritten. The automatic producers (settle-time
        /// warm write, async drain, gap backfill) all emit the same mechanical
        /// text, so a second write is a no-op — but it must not clobber a row
        /// another writer put there (a correction's rewrite, a seeded row).
        insertIfAbsent: Bool = false
    ) throws -> TurnDigestRecord {
        let text = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowEmptyDigest || !text.isEmpty else {
            throw DatabaseError.sql("recordTurnDigest: digest is empty")
        }
        var seen = Set<String>()
        let terms = keywords.split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        let now = Self.stamp(createdAt)

        try ensureTurnDigestSourceSchema()

        // Table creation runs outside the transaction: a rolled-back DDL that is still
        // remembered as "created" makes every later room-table query on this connection
        // hit "no such table". This step is a no-op once the connection has created it.
        if requestSpaceAssignment { try ensureRoomSchema() }

        let stored: TurnDigestRecord = try transactionResult {
            if insertIfAbsent,
               let existing = try turnDigest(
                sessionID: sessionID, turnIndex: turnIndex) {
                return existing
            }
            // Validate the exact source snapshot in the same write transaction as
            // the UPSERT. A correction either commits first and makes this stale,
            // or runs after this write and deletes the derived digest itself.
            try verifyTurnDigestSource(
                sessionID: sessionID, turnIndex: turnIndex,
                expectedQuestionSHA256: expectedQuestionSHA256,
                expectedAnswerSHA256: expectedAnswerSHA256)
            try execBinding("""
            INSERT INTO turn_digests(
                session_id, turn_index, question_message_id, answer_message_id,
                digest, keywords, model, lane, source_route, created_at)
            VALUES(?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(session_id, turn_index) DO UPDATE SET
                question_message_id=excluded.question_message_id,
                answer_message_id=excluded.answer_message_id,
                digest=excluded.digest, keywords=excluded.keywords,
                model=COALESCE(excluded.model, turn_digests.model),
                lane=COALESCE(excluded.lane, turn_digests.lane),
                source_route=COALESCE(excluded.source_route, turn_digests.source_route),
                created_at=excluded.created_at;
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
                try bind(stmt, 3, questionMessageID)
                try bind(stmt, 4, answerMessageID)
                try bind(stmt, 5, text)
                try bind(stmt, 6, terms.joined(separator: " "))
                try bind(stmt, 7, model)
                try bind(stmt, 8, lane)
                try bind(stmt, 9, sourceRoute)
                try bind(stmt, 10, now)
            }
            try storeKeywordTerms(
                terms, sessionID: sessionID, turnIndex: turnIndex, now: now)
            // Replace the source-version receipt atomically with the derived digest.
            // A legacy standalone write without fingerprints must not inherit an
            // older row's source proof.
            try execBinding("""
            DELETE FROM turn_digest_sources WHERE session_id=? AND turn_index=?;
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
            }
            if let expectedQuestionSHA256, let expectedAnswerSHA256 {
                try execBinding("""
                INSERT INTO turn_digest_sources(
                    session_id, turn_index, question_sha256, answer_sha256)
                VALUES(?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, sessionID)
                    try bind(stmt, 2, Int64(turnIndex))
                    try bind(stmt, 3, expectedQuestionSHA256)
                    try bind(stmt, 4, expectedAnswerSHA256)
                }
            }
            if requestSpaceAssignment {
                // Pending disposition and digest must coexist: a digest without a
                // disposition is normal under lock contention, but a digest with no
                // pending item must not exist; no later path will judge that turn.
                try markSpaceAssignmentPending(
                    sessionID: sessionID, turnIndex: turnIndex, now: createdAt)
            }
            // Return persisted row, not the input: after an overwrite the caller must
            // see what the database now holds.
            guard let stored = try turnDigest(sessionID: sessionID, turnIndex: turnIndex)
            else { throw DatabaseError.sql("recordTurnDigest: row missing after write") }
            return stored
        }
        // Persisting a turn digest is the throttle point for "a message exists": the
        // dynamic handoff refreshes once behind its own time gate (default one version
        // per five minutes); it does not refresh twice per turn. Refresh failure must
        // not affect the digest itself; it is derived, and losing a digest is worse.
        if let scope = Self.clientScope(ofSession: sessionID) {
            // Local Agent sessions converge on owner; MCP sessions remain
            // isolated by the digest of their persisted bearer capability.
            _ = try? refreshRollingDigest(scope: scope)
        }
        return stored
    }

    /// Compare a captured digest job with the current message hashes owned by
    /// this turn. The missing-ledger case is retained for legacy/test callers
    /// that write standalone digests without a chat-turn ledger; all normal
    /// scheduled and backfill jobs originate from ledger rows.
    func verifyTurnDigestSource(
        sessionID: String, turnIndex: Int,
        expectedQuestionSHA256: String?,
        expectedAnswerSHA256: String?
    ) throws {
        guard (expectedQuestionSHA256 == nil) == (expectedAnswerSHA256 == nil) else {
            throw DatabaseError.sql(
                "recordTurnDigest: both expected source hashes must be supplied")
        }
        let stmt = try prepare("""
        SELECT
            (SELECT COUNT(*) FROM chat_messages m
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='user'),
            (SELECT m.content_sha256 FROM chat_messages m
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='user' ORDER BY m.id DESC LIMIT 1),
            (SELECT COUNT(*) FROM chat_messages m
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='assistant'),
            (SELECT m.content_sha256 FROM chat_messages m
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='assistant' ORDER BY m.id DESC LIMIT 1),
            (SELECT COUNT(*) FROM chat_messages m
               JOIN is_objects o ON o.object_id=m.content_object_id
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='user'),
            (SELECT COUNT(*) FROM chat_messages m
               JOIN is_objects o ON o.object_id=m.content_object_id
              WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                AND m.role='assistant')
          FROM chat_turn_ledger l
         WHERE l.session_id=? AND l.turn_index=?
         LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        // A standalone legacy digest may not have a ledger owner. Preserve its
        // historical API behavior; every ledger-backed digest must provide both
        // fingerprints so a caller cannot bypass the source-version contract.
        guard try stepRowOrDone(stmt) else { return }
        guard let expectedQuestionSHA256, let expectedAnswerSHA256 else {
            throw DatabaseError.sql(
                "recordTurnDigest: ledger-backed digest requires both expected source hashes")
        }

        let userRows = Int(sqlite3_column_int64(stmt, 0))
        let currentQuestion = sqlite3_column_text(stmt, 1)
            .map { String(cString: $0) }
        let assistantRows = Int(sqlite3_column_int64(stmt, 2))
        let currentAnswer = sqlite3_column_text(stmt, 3)
            .map { String(cString: $0) }
        let readableQuestionRows = Int(sqlite3_column_int64(stmt, 4))
        let readableAnswerRows = Int(sqlite3_column_int64(stmt, 5))

        // Exactly one row per role is required. A missing counterpart must not
        // be normalized to SHA256(empty): an actually empty message is valid
        // only when its row and content-addressed object both exist.
        guard userRows == 1, assistantRows == 1,
              readableQuestionRows == 1, readableAnswerRows == 1,
              let currentQuestion, let currentAnswer else {
            throw DatabaseError.sql(
                "recordTurnDigest: ledger-backed digest requires exactly one readable user and assistant source")
        }
        guard currentQuestion == expectedQuestionSHA256,
              currentAnswer == expectedAnswerSHA256 else {
            throw DatabaseError.staleTurnDigestSource(
                sessionID: sessionID, turnIndex: turnIndex)
        }
    }

    /// Persist turn keywords: detach old links, write `keywords`, and link them back.
    /// Words are add-only; a delete cascades to `turn_keywords` and affects other turns
    private func storeKeywordTerms(
        _ terms: [String], sessionID: String, turnIndex: Int, now: String
    ) throws {
        // If a turn's words changed, old associations must be removed: otherwise an
        // edited digest can still be retrieved by its previous words.
        try execBinding("""
        DELETE FROM turn_keywords WHERE session_id=? AND turn_index=?;
        """) { stmt in
            try bind(stmt, 1, sessionID)
            try bind(stmt, 2, Int64(turnIndex))
        }
        for term in terms {
            try execBinding("""
            INSERT INTO keywords(term, created_at) VALUES(?,?)
            ON CONFLICT(term) DO NOTHING;
            """) { stmt in
                try bind(stmt, 1, term)
                try bind(stmt, 2, now)
            }
            let keywordID: Int64 = try {
                let stmt = try prepare("SELECT keyword_id FROM keywords WHERE term=?;")
                defer { sqlite3_finalize(stmt) }
                try bind(stmt, 1, term)
                guard try stepRowOrDone(stmt) else {
                    throw DatabaseError.sql("recordTurnDigest: keyword row missing")
                }
                return sqlite3_column_int64(stmt, 0)
            }()
            try execBinding("""
            INSERT OR IGNORE INTO turn_keywords(session_id, turn_index, keyword_id)
            VALUES(?,?,?);
            """) { stmt in
                try bind(stmt, 1, sessionID)
                try bind(stmt, 2, Int64(turnIndex))
                try bind(stmt, 3, keywordID)
            }
        }
    }

    /// Replaces keywords only: `digest`, `model`, and `created_at` stay untouched.
    ///
    /// Does not reuse `recordTurnDigest`: that overwrites the whole turn and would
    /// also erase who wrote the digest and when, leaving no way to tell whether the
    /// words came from the original author or a later revision.
    @discardableResult
    public func replaceTurnKeywords(
        sessionID: String, turnIndex: Int, keywords: [String],
        createdAt: Date = Date()
    ) throws -> [String] {
        var seen = Set<String>()
        let terms = keywords
            .flatMap { $0.split(whereSeparator: { $0.isWhitespace }).map(String.init) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !terms.isEmpty else {
            throw DatabaseError.sql("replaceTurnKeywords: keywords is empty")
        }
        let now = Self.stamp(createdAt)
        return try transactionResult {
            guard try turnDigest(sessionID: sessionID, turnIndex: turnIndex) != nil else {
                throw DatabaseError.sql("replaceTurnKeywords: no digest row for this turn")
            }
            try execBinding("""
            UPDATE turn_digests SET keywords=? WHERE session_id=? AND turn_index=?;
            """) { stmt in
                try bind(stmt, 1, terms.joined(separator: " "))
                try bind(stmt, 2, sessionID)
                try bind(stmt, 3, Int64(turnIndex))
            }
            try storeKeywordTerms(
                terms, sessionID: sessionID, turnIndex: turnIndex, now: now)
            return terms
        }
    }

    /// Turns that already have a digest but too few words; carries only what the
    /// word-repair action needs.
    public struct DigestTurnText: Sendable {
        public let sessionID: String
        public let turnIndex: Int
        public let keywords: [String]
        public let question: String
        public let answer: String
    }

    /// Turns with too few words. `minimum` is the threshold below which a line needs
    /// repair; it is independent of the missing-digest ledger, which
    /// `undigestedTurns()` reports.
    ///
    /// Counting variant for status refresh. Its criteria must match the selection
    /// variant exactly, including ignoring empty bodies, or the button count will
    /// disagree with the number of turns actually needing repair; it therefore
    /// reuses the selection variant.
    public func turnsWithThinKeywordsCount(minimum: Int = 5) throws -> Int {
        try turnsWithThinKeywords(minimum: minimum).count
    }

    public func turnsWithThinKeywords(
        minimum: Int = 5, limit: Int? = nil
    ) throws -> [DigestTurnText] {
        let stmt = try prepare("""
        SELECT d.session_id, d.turn_index, d.keywords,
               (SELECT CAST(o.content AS TEXT) FROM chat_messages m
                  JOIN is_objects o ON o.object_id=m.content_object_id
                 WHERE m.id=d.question_message_id),
               (SELECT CAST(o.content AS TEXT) FROM chat_messages m
                  JOIN is_objects o ON o.object_id=m.content_object_id
                 WHERE m.id=d.answer_message_id)
          FROM turn_digests d
         WHERE \(Self.legacyDigestPredicate)
           AND d.digest <> ''
         ORDER BY d.session_id, d.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [DigestTurnText] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            let words = (text(2) ?? "").split(whereSeparator: { $0.isWhitespace })
            guard words.count < minimum else { continue }
            let question = text(3) ?? ""
            let answer = text(4) ?? ""
            if question.isEmpty && answer.isEmpty { continue }
            rows.append(DigestTurnText(
                sessionID: text(0) ?? "",
                turnIndex: Int(sqlite3_column_int64(stmt, 1)),
                keywords: words.map(String.init),
                question: question, answer: answer))
            if let limit, rows.count >= limit { break }
        }
        return rows
    }

    private static let turnDigestColumns = """
    session_id, turn_index, question_message_id, answer_message_id,
    digest, keywords, model, lane, source_route, created_at
    """

    private func turnDigestRecord(_ stmt: OpaquePointer) -> TurnDigestRecord {
        TurnDigestRecord(
            sessionID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            turnIndex: Int(sqlite3_column_int64(stmt, 1)),
            questionMessageID: sqlite3_column_type(stmt, 2) == SQLITE_NULL
                ? nil : sqlite3_column_int64(stmt, 2),
            answerMessageID: sqlite3_column_type(stmt, 3) == SQLITE_NULL
                ? nil : sqlite3_column_int64(stmt, 3),
            digest: sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? "",
            keywords: (sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? "")
                .split(whereSeparator: { $0.isWhitespace }).map(String.init),
            model: sqlite3_column_text(stmt, 6).map { String(cString: $0) },
            lane: sqlite3_column_text(stmt, 7).map { String(cString: $0) },
            sourceRoute: sqlite3_column_text(stmt, 8).map { String(cString: $0) },
            createdAt: sqlite3_column_text(stmt, 9).map { String(cString: $0) } ?? "")
    }

    public func turnDigest(sessionID: String, turnIndex: Int) throws -> TurnDigestRecord? {
        let stmt = try prepare("""
        SELECT \(Self.turnDigestColumns) FROM turn_digests
         WHERE session_id=? AND turn_index=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        guard try stepRowOrDone(stmt) else { return nil }
        return turnDigestRecord(stmt)
    }

    /// Model id that answered this turn. The session row's `model` holds the
    /// request's selected model id; ownership copies it verbatim and never
    /// synthesizes a `cloud:` / `local:` prefix: cloud is the model name and local
    /// is HF's `org/name`, so the presence of `/` already identifies the route
    /// (see `ModelRouteID`). A synthesized prefix would misattribute rows, since
    /// the route tag is less trustworthy than the model id. A residual `cloud:`
    /// prefix is stripped here so every row compares in one form. Returns nil when
    /// no model is recorded: an absent fact is not invented.
    public func turnDigestSourceRoute(
        sessionID: String, turnIndex: Int
    ) throws -> String? {
        guard try tableExists("chat_turn_ledger"),
              try tableExists("chat_messages") else { return nil }
        let stmt = try prepare("""
        SELECT m.model FROM chat_turn_ledger l
          JOIN chat_messages m
            ON m.session_id=l.session_id AND m.request_id=l.request_id
         WHERE l.session_id=? AND l.turn_index=?
           AND m.role='assistant' AND m.model IS NOT NULL AND m.model<>''
         ORDER BY m.id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turnIndex))
        guard try stepRowOrDone(stmt),
              let raw = sqlite3_column_text(stmt, 0) else { return nil }
        let model = ModelRouteID.normalize(String(cString: raw))
        return model.isEmpty ? nil : model
    }

    /// A prefix rebuilt from settled turns, for the request where the client
    /// compacted its own array (elements it showed last request vanished between
    /// two requests).
    ///
    /// Only immutable, already-settled rows enter: the stored turn digests, one
    /// line each, newest kept when the budget is tight. A line is "question +
    /// conclusion + up to four pointers"; the pointers are what let a later
    /// reader resolve a claim instead of trusting the prose. The block is built
    /// from storage and never rewrites a row.
    public struct ForkRebuild: Equatable, Sendable {
        public let block: String
        public let turns: Int
        public let firstTurn: Int
        public let lastTurn: Int
        /// Highest ledger turn the block's build considered. The next build asks
        /// for `turn_index > coveredThrough`, which is what makes the increment
        /// an increment rather than a re-derivation.
        public let coveredThrough: Int

        public init(
            block: String, turns: Int, firstTurn: Int, lastTurn: Int,
            coveredThrough: Int? = nil
        ) {
            self.block = block
            self.turns = turns
            self.firstTurn = firstTurn
            self.lastTurn = lastTurn
            self.coveredThrough = coveredThrough ?? lastTurn
        }
    }

    /// Settled turns after `afterTurn`, oldest first. `afterTurn = 0` is the
    /// first build; anything else returns only what the previous block did not
    /// cover, so the caller can append instead of rewriting bytes it already
    /// froze (an append keeps the block's own prefix stable). When more than
    /// `maxTurns` rows qualify the newest are kept: the watermark advances past
    /// all of them, so the older ones are not retried.
    public func forkRebuildBlock(
        sessionID: String, afterTurn: Int = 0, maxTurns: Int = 400,
        maxChars: Int = 6000, stateHead: [String] = []
    ) throws -> ForkRebuild? {
        guard maxTurns > 0, maxChars > 0 else { return nil }
        let stmt = try prepare("""
        SELECT turn_index, digest FROM turn_digests
         WHERE session_id=? AND turn_index>? ORDER BY turn_index DESC LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(afterTurn))
        try bind(stmt, 3, Int64(maxTurns))
        var rows: [(turn: Int, digest: String)] = []
        var covered = afterTurn
        while try stepRowOrDone(stmt) {
            let turn = Int(sqlite3_column_int64(stmt, 0))
            let digest = (sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            covered = max(covered, turn)
            if !digest.isEmpty { rows.append((turn, digest)) }
        }
        // The query returned the newest `maxTurns` rows; the renderer reads
        // them oldest first.
        rows.reverse()
        // The watermark passes every digest the query saw, so the rows the
        // limit dropped are not retried.
        covered = max(covered, try latestDigestTurn(sessionID: sessionID) ?? covered)
        return Self.renderForkRebuild(
            rows, maxChars: maxChars, stateHead: stateHead, coveredThrough: covered)
    }

    /// Highest turn with a digest row, regardless of the row being an artifact.
    public func latestDigestTurn(sessionID: String) throws -> Int? {
        let stmt = try prepare("""
        SELECT MAX(turn_index) FROM turn_digests WHERE session_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        guard try stepRowOrDone(stmt), sqlite3_column_type(stmt, 0) != SQLITE_NULL
        else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Pure renderer: one fixed header, optional state lines, one line per turn,
    /// oldest first, trimmed from the oldest end so the newest turns survive.
    ///
    /// The header is a constant on purpose. An append has to keep every byte the
    /// previous build froze, and a header carrying a turn range would change on
    /// the very first line at every rebuild — the prefix the engine committed
    /// would break inside the block, which is the one place a rebuild is allowed
    /// to be stable.
    static func renderForkRebuild(
        _ rows: [(turn: Int, digest: String)], maxChars: Int,
        stateHead: [String] = [], coveredThrough: Int? = nil
    ) -> ForkRebuild? {
        // The client's compaction round trip is not a conversation turn: vericarry
        // serves the compactor prompt ("You are performing a CONTEXT CHECKPOINT
        // COMPACTION") and then the resumed turn whose question is the summary
        // itself. Both settle into the ledger. Measured on session 01a24438:
        // 13 of 36 turns and 66% of the digest bytes were this artifact. Rendering
        // it would fill the rebuild budget with compaction noise.
        let rows = rows.filter { !isCompactionArtifact($0.digest) }
        let head = [Self.forkRebuildHeader] + stateHead
        guard let last = rows.last else {
            // Nothing settled inside this range: the state head is still a valid
            // block (the fork has to keep the live operational facts even when
            // there is no history line to carry).
            guard !stateHead.isEmpty else { return nil }
            return ForkRebuild(
                block: head.joined(separator: "\n"), turns: 0,
                firstTurn: 0, lastTurn: 0,
                coveredThrough: coveredThrough ?? 0)
        }
        let first = rows.first ?? last
        var kept: [String] = []
        var used = head.reduce(0) { $0 + $1.count + 1 }
        for row in rows.reversed() {
            let line = "t\(row.turn) \(row.digest)"
            guard used + line.count + 1 <= maxChars || kept.isEmpty else { break }
            kept.append(line)
            used += line.count + 1
        }
        guard !kept.isEmpty else { return nil }
        let block = (head + kept.reversed()).joined(separator: "\n")
        return ForkRebuild(
            block: block, turns: kept.count,
            firstTurn: first.turn, lastTurn: last.turn,
            coveredThrough: coveredThrough ?? last.turn)
    }

    /// Fixed first line of every rebuild block. It is also the marker the fork
    /// scan uses to tell our own block from the client's prose: a compaction
    /// answered from IS puts this text into the client's history, so the next
    /// fork must keep those bytes instead of replacing them again.
    public static let forkRebuildHeader = "[VeriCarry rebuild]"

    /// A digest carved from the client's own compaction machinery, not from a
    /// user turn. Mechanical digests start with "Question:" followed by the question,
    /// so the two client prompts are recognised by their opening words.
    static func isCompactionArtifact(_ digest: String) -> Bool {
        digest.hasPrefix("问题：You are performing a CONTEXT CHECKPOINT COMPACTION")
            || digest.hasPrefix("问题：Another language model started to solve this problem")
            // Claude Code's compaction prompt (auto-compact and /compact) and
            // the summary it leaves in place of the history, as they settled
            // before the shape table knew their openers.
            || digest.hasPrefix("问题：Your task is to create a detailed summary of the conversation so far")
            || digest.hasPrefix("问题：Your task is to create a detailed summary of this conversation")
            // Claude Code 2.1.358's /compact prompt ships the text-only
            // preamble first; that is the opener the shape table matches.
            || digest.hasPrefix("问题：CRITICAL: Respond with TEXT ONLY. Do NOT call any tools.")
            || digest.hasPrefix("问题：This session is being continued from a previous conversation")
            // Claude Code stands an authorship notice in front of the summary
            // when the compacted conversation read someone else's artifact.
            || digest.hasPrefix("问题：<artifact-content-authored-by-others/>")
    }

    /// Folded reuse turns (identical Q+A source) are one round seen twice; the
    /// coverage gate still requires a digest ROW per constituent ledger turn.
    /// A reuse turn has no generation leg to warm-digest, so its row is copied
    /// zero-call from the earliest digested turn with the same source. This
    /// heals BOTH orderings: a reuse turn that settled after its source digest
    /// (backward, called at settle) and one that settled before the source
    /// digest landed (forward, called when that digest is written). Idempotent:
    /// turns that already have a digest are skipped, and a different-answer
    /// repeat has a different source key so it is never folded. Returns the
    /// turns filled so the caller can feed render-side memory. Room assignment
    /// stays with the primary write path; a copied row exists for coverage and
    /// its search indexing heals via the normal pending/backfill route.
    @discardableResult
    public func fillFoldedReuseDigests(sessionID: String) throws -> [(turn: Int, digest: String)] {
        let hashes = try turnSourceHashes(sessionID: sessionID)
        var source: [String: TurnDigestRecord] = [:]   // question|answer -> earliest digested
        var filled: [(turn: Int, digest: String)] = []
        for (idx, hash) in hashes.sorted(by: { $0.key < $1.key }) {
            let key = hash.question + "|" + hash.answer
            if let existing = try turnDigest(sessionID: sessionID, turnIndex: idx) {
                if source[key] == nil { source[key] = existing }
                continue
            }
            guard let src = source[key] else { continue }
            _ = try recordTurnDigest(
                sessionID: sessionID, turnIndex: idx,
                digest: src.digest, keywords: src.keywords.joined(separator: " "),
                model: src.model, lane: src.lane, sourceRoute: src.sourceRoute,
                expectedQuestionSHA256: hash.question,
                expectedAnswerSHA256: hash.answer)
            filled.append((idx, src.digest))
        }
        return filled
    }

    /// Most recent digest; a nil `sessionID` means the whole database. Ordered by
    /// write time descending: retrieval wants the latest version of the account.
    public func recentTurnDigests(sessionID: String? = nil, limit: Int = 50)
        throws -> [TurnDigestRecord]
    {
        let stmt = try prepare("""
        SELECT \(Self.turnDigestColumns) FROM turn_digests
         WHERE (? IS NULL OR session_id = ?)
         ORDER BY created_at DESC, session_id DESC, turn_index DESC
         LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, sessionID)
        try bind(stmt, 3, Int64(limit))
        var rows: [TurnDigestRecord] = []
        while try stepRowOrDone(stmt) { rows.append(turnDigestRecord(stmt)) }
        return rows
    }

    /// Turns that have a turn number but no digest. Same ledger as the menu bar's
    /// turn-number gap: a missing write shows up in both places. Carries everything
    /// needed to backfill one digest: the turn number, the ids of the two message
    /// rows, and the question and answer bodies.
    public struct UndigestedTurn: Sendable {
        public let sessionID: String
        public let turnIndex: Int
        public let questionMessageID: Int64?
        public let answerMessageID: Int64?
        public let question: String
        public let answer: String
    }

    /// A repairable digest source has exactly one user row and one assistant
    /// row for this ledger request, with both content-addressed objects readable.
    /// Incomplete or ambiguous source pairs remain ledger evidence, not digest jobs.
    static let legacyTurnPredicate = """
        NOT EXISTS (
            SELECT 1 FROM turn_dispositions x
             WHERE x.session_id=l.session_id AND x.request_id=l.request_id
               AND x.disposition='legacy_turn_index')
        """

    static let legacyDigestPredicate = """
        NOT EXISTS (
            SELECT 1 FROM chat_turn_ledger l
              JOIN turn_dispositions x
                ON x.session_id=l.session_id AND x.request_id=l.request_id
               AND x.disposition='legacy_turn_index'
             WHERE l.session_id=d.session_id AND l.turn_index=d.turn_index)
        """

    static let digestableTurnSourcePredicate = """
        \(legacyTurnPredicate)
        AND (SELECT COUNT(*) FROM chat_messages m
          WHERE m.session_id=l.session_id AND m.request_id=l.request_id
            AND m.role='user') = 1
        AND EXISTS (
            SELECT 1 FROM chat_messages m
              JOIN is_objects o ON o.object_id=m.content_object_id
             WHERE m.session_id=l.session_id AND m.request_id=l.request_id
               AND m.role='user')
        AND (SELECT COUNT(*) FROM chat_messages m
          WHERE m.session_id=l.session_id AND m.request_id=l.request_id
            AND m.role='assistant') = 1
        AND EXISTS (
            SELECT 1 FROM chat_messages m
              JOIN is_objects o ON o.object_id=m.content_object_id
             WHERE m.session_id=l.session_id AND m.request_id=l.request_id
               AND m.role='assistant')
        """

    /// Database-wide scope for source complete, turn number present, digest absent.
    /// Digest backfill runs against this. Confirms
    /// `carrierReport().turnsWithoutDigest` reaches zero.
    public func undigestedTurns() throws -> [UndigestedTurn] {
        let stmt = try prepare("""
        SELECT l.session_id, l.turn_index,
               (SELECT m.id FROM chat_messages m
                 WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                   AND m.role='user' LIMIT 1),
               (SELECT m.id FROM chat_messages m
                 WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                   AND m.role='assistant' LIMIT 1),
               (SELECT CAST(o.content AS TEXT) FROM chat_messages m
                  JOIN is_objects o ON o.object_id=m.content_object_id
                 WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                   AND m.role='user' LIMIT 1),
               (SELECT CAST(o.content AS TEXT) FROM chat_messages m
                  JOIN is_objects o ON o.object_id=m.content_object_id
                 WHERE m.session_id=l.session_id AND m.request_id=l.request_id
                   AND m.role='assistant' LIMIT 1)
          FROM chat_turn_ledger l
         WHERE \(Self.digestableTurnSourcePredicate)
           AND NOT EXISTS (SELECT 1 FROM turn_digests d
                            WHERE d.session_id=l.session_id
                              AND d.turn_index=l.turn_index)
         ORDER BY l.session_id, l.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [UndigestedTurn] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            // Empty text is a valid source value. Completeness is determined
            // by the paired rows and readable objects in the SQL predicate above.
            let question = text(4) ?? ""
            let answer = text(5) ?? ""
            rows.append(UndigestedTurn(
                sessionID: text(0) ?? "",
                turnIndex: Int(sqlite3_column_int64(stmt, 1)),
                questionMessageID: sqlite3_column_type(stmt, 2) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(stmt, 2),
                answerMessageID: sqlite3_column_type(stmt, 3) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(stmt, 3),
                question: question, answer: answer))
        }
        return rows
    }

    public func turnsWithoutDigest(sessionID: String) throws -> [Int] {
        let stmt = try prepare("""
        SELECT l.turn_index FROM chat_turn_ledger l
         WHERE l.session_id=?
           AND \(Self.digestableTurnSourcePredicate)
           AND NOT EXISTS (SELECT 1 FROM turn_digests d
                            WHERE d.session_id=l.session_id
                              AND d.turn_index=l.turn_index)
         ORDER BY l.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        var rows: [Int] = []
        while try stepRowOrDone(stmt) { rows.append(Int(sqlite3_column_int64(stmt, 0))) }
        return rows
    }

    /// Question-hash ledger for the identity-anchor gate: turn number → SHA-256
    /// of the question body. The body is the canonical text settled into storage
    /// (chat_messages ⋈ is_objects, unique user row and readable object — the
    /// same criteria as digest backfill), hashed like TurnDigestScheduler's
    /// sourceSHA256. Turns with incomplete sources stay off the ledger: an
    /// unanchored turn is never replaced (fail-closed). The render gate anchors
    /// ledger turns to real user messages so client noise cannot inflate counts.
    /// Per-turn question AND answer content hashes for the substitution gate's
    /// identity anchoring. The answer hash lets the gate fold consecutive
    /// ledger turns that are provably the SAME round (identical question and
    /// answer — an ES zero-call reuse of a retried question, `IS_REUSE
    /// model_calls=0`) into one effective anchor, because the client may show
    /// that question only once while the ledger records both rounds. A repeat
    /// with a DIFFERENT answer is not foldable and stays a distinct turn.
    public struct TurnSourceHashes: Equatable, Sendable {
        public let question: String
        public let answer: String
        public init(question: String, answer: String) {
            self.question = question
            self.answer = answer
        }
    }

    public func turnSourceHashes(sessionID: String) throws -> [Int: TurnSourceHashes] {
        let stmt = try prepare("""
        SELECT l.turn_index, CAST(qo.content AS TEXT), CAST(ao.content AS TEXT)
          FROM chat_turn_ledger l
          JOIN chat_messages qm
            ON qm.session_id=l.session_id AND qm.request_id=l.request_id
           AND qm.role='user'
          JOIN is_objects qo ON qo.object_id=qm.content_object_id
          JOIN chat_messages am
            ON am.session_id=l.session_id AND am.request_id=l.request_id
           AND am.role='assistant'
          JOIN is_objects ao ON ao.object_id=am.content_object_id
         WHERE l.session_id=?
           AND \(Self.digestableTurnSourcePredicate)
         ORDER BY l.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        var hashes: [Int: TurnSourceHashes] = [:]
        while try stepRowOrDone(stmt) {
            let turnIndex = Int(sqlite3_column_int64(stmt, 0))
            let question = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let answer = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            hashes[turnIndex] = TurnSourceHashes(
                question: TurnDigestText.sourceSHA256(question),
                answer: TurnDigestText.sourceSHA256(answer))
        }
        return hashes
    }

    /// The five 'what is missing' counts. This is an **action entry point**, not a
    /// report: each count maps to one backfill and returns to zero once it completes.
    /// Counts with no matching action (object count, unaddressed, corrupt) do not
    /// belong here; query the agent for those, since placing them beside the button
    /// implies the button handles them.
    public struct TurnGapCounts: Equatable, Sendable {
        /// Sessions imported through the capture bridge that have no turn-ledger rows.
        public let ledgerSessions: Int
        /// Turns with complete sources (unique question and answer, both objects
        /// readable) that are on the ledger but have no digest.
        public let digests: Int
        /// Turns that have a digest but too few words.
        public let keywords: Int
        /// Turns on the ledger with an empty source timestamp.
        public let times: Int
        /// Turns with a digest but no room attribution. Attribution completeness is a
        /// separate gap: an incremental `assignTurnSpace` lock failure leaves the
        /// digest stored, and the four metrics cannot see it. Turns with neither
        /// digest nor attribution are out of scope; `digests` counts those.
        public let rooms: Int

        public var total: Int { ledgerSessions + digests + keywords + times + rooms }
    }

    func scalarCount(_ sql: String) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    public func turnGapCounts() throws -> TurnGapCounts {
        var ledgerSessions = 0
        var digests = 0
        var times = 0
        if try tableExists("chat_turn_ledger") {
            ledgerSessions = try scalarCount("""
            SELECT COUNT(DISTINCT session_id) FROM chat_messages
             WHERE request_id IS NOT NULL
               AND session_id NOT IN (SELECT session_id FROM chat_turn_ledger);
            """)
            digests = try scalarCount("""
            SELECT COUNT(*) FROM chat_turn_ledger l
             WHERE \(Self.digestableTurnSourcePredicate)
               AND NOT EXISTS (SELECT 1 FROM turn_digests d
                                WHERE d.session_id=l.session_id
                                  AND d.turn_index=l.turn_index);
            """)
            if try columnExists("chat_turn_ledger", "source_time") {
                times = try scalarCount("""
                SELECT COUNT(*) FROM chat_turn_ledger l
                 WHERE \(Self.legacyTurnPredicate) AND l.source_time IS NULL;
                """)
            } else {
                // No column means nothing was ever backfilled; that is the gap.
                times = try scalarCount("""
                SELECT COUNT(*) FROM chat_turn_ledger l
                 WHERE \(Self.legacyTurnPredicate);
                """)
            }
        }
        return TurnGapCounts(
            ledgerSessions: ledgerSessions, digests: digests,
            keywords: try turnsWithThinKeywordsCount(), times: times,
            rooms: try digestsWithoutRoomCount())
    }

    /// Count of turns with a digest but no room attribution.
    /// SQL excludes turns with neither digest nor attribution, matching manual check.
    private func digestsWithoutRoomCount() throws -> Int {
        // Without the digest table, no turn can have a digest without attribution.
        guard try tableExists("turn_digests") else { return 0 }
        // The room table is created lazily. Its absence does not mean attribution
        // is complete; every digest turn lacks it. Count all digest turns, never 0.
        guard try tableExists("space_turns") else {
            return try scalarCount("""
            SELECT COUNT(*) FROM turn_digests d
             WHERE \(Self.legacyDigestPredicate) AND d.digest <> '';
            """)
        }
        return try scalarCount("""
        SELECT COUNT(*) FROM turn_digests d
         WHERE \(Self.legacyDigestPredicate)
           AND d.digest <> ''
           AND NOT EXISTS (SELECT 1 FROM space_turns st
                            WHERE st.session_id=d.session_id
                              AND st.turn_index=d.turn_index);
        """)
    }
}
