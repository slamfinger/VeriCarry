import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - Settlement summaries (post-settlement distillation)

    /// One distilled settlement. `summarySHA256` is the digest of `summary`
    /// itself, and `summaryObjectID` carries the sealed `Summary` JSON. Reads
    /// re-verify object bytes against that address, so a summary is only ever
    /// handed out with the bytes it was sealed with.
    public struct SettlementSummaryRecord: Equatable, Sendable {
        public let settlementID: String
        public let sessionID: String?
        /// Only the head of the question (see
        /// `SettlementSummaryPolicy.queryExcerptCharacters`); the full text is
        /// in the summary object and is restored by `verified(_:)`.
        public let query: String
        /// True when `query` is an excerpt. A non-excerpt row must match the
        /// object byte for byte; an excerpt must be a prefix of it.
        public let queryTruncated: Bool
        public let summary: String
        public let summarySHA256: String
        public let summaryObjectID: String
        public let sourcePayloadDigest: String
        public let createdAt: String
        /// `DERIVED_CONSUMPTION` when the summary describes a consumed value
        /// rather than model output; nil for a model-produced settlement.
        public let derivationType: String?
        /// The settlement this derived summary ultimately came from.
        public let sourceSettlementID: String?
    }

    /// Distill the settlement's own sealed payload and record the result. The
    /// caller passes only the settlement identity plus the query it answered;
    /// text always comes from the stored payload, never from a second copy.
    /// Returns nil when the settlement is unknown or has nothing to distill.
    @discardableResult
    public func recordSettlementSummary(
        settlementID: String,
        sessionID: String?,
        query: String,
        settledAt: Date = Date()
    ) throws -> SettlementSummaryRecord? {
        var record: SettlementSummaryRecord?
        try transaction {
            record = try recordSettleSummaryTx(
                settlementID: settlementID, sessionID: sessionID,
                query: query, settledAt: settledAt)
        }
        return record
    }

    /// Caller owns the transaction.
    func recordSettleSummaryTx(
        settlementID: String,
        sessionID: String?,
        query: String,
        settledAt: Date
    ) throws -> SettlementSummaryRecord? {
        var payloadDigest = ""
        var payload = Data()
        var validationStatus: String?
        let stmt = try prepare("""
        SELECT payload_digest, payload, payload_object_id, validation_status
        FROM settlements WHERE settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        if let c = sqlite3_column_text(stmt, 0) { payloadDigest = String(cString: c) }
        if let object = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }),
            !object.isEmpty {
            payload = try readObject(object)
        } else {
            let bytes = Int(sqlite3_column_bytes(stmt, 1))
            if let base = sqlite3_column_blob(stmt, 1), bytes > 0 {
                payload = Data(bytes: base, count: bytes)
            }
        }
        validationStatus = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
        guard !payloadDigest.isEmpty else { return nil }

        let text = SettlementSummaryPolicy.distill(
            SettlementSummaryPolicy.text(fromPayload: payload))
        guard !text.isEmpty else { return nil }

        let derived = validationStatus == "DERIVED_CONSUMPTION"
        let provenance = derived ? try consumptionSource(
            consumerSettlementID: settlementID) : nil
        let sealed = SettlementSummaryPolicy.Summary(
            settlementID: settlementID, sessionID: sessionID,
            query: query, text: text, sourcePayloadDigest: payloadDigest,
            derivationType: derived ? "DERIVED_CONSUMPTION" : nil,
            sourceSettlementID: provenance)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(sealed)
        let objectID = try ensureObject(bytes)
        let summarySHA = NativeSHA256.hexDigest(Data(text.utf8))
        let stamp = Self.stamp(settledAt)
        let storedQuery = SettlementSummaryPolicy.queryExcerpt(query)
        let queryTruncated = storedQuery != query

        try execBinding("""
        INSERT INTO settlement_summaries(
            settlement_id, session_id, query, query_truncated, summary, summary_sha256,
            summary_object_id, source_payload_digest, created_at,
            derivation_type, provenance_settlement_id)
        VALUES(?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(settlement_id) DO UPDATE SET
            session_id=excluded.session_id, query=excluded.query,
            query_truncated=excluded.query_truncated,
            summary=excluded.summary, summary_sha256=excluded.summary_sha256,
            summary_object_id=excluded.summary_object_id,
            source_payload_digest=excluded.source_payload_digest,
            created_at=excluded.created_at,
            derivation_type=excluded.derivation_type,
            provenance_settlement_id=excluded.provenance_settlement_id;
        """) { stmt in
            try bind(stmt, 1, settlementID)
            try bind(stmt, 2, sessionID)
            try bind(stmt, 3, storedQuery)
            try bind(stmt, 4, queryTruncated ? 1 : 0)
            try bind(stmt, 5, text)
            try bind(stmt, 6, summarySHA)
            try bind(stmt, 7, objectID)
            try bind(stmt, 8, payloadDigest)
            try bind(stmt, 9, stamp)
            try bind(stmt, 10, derived ? "DERIVED_CONSUMPTION" : nil)
            try bind(stmt, 11, provenance)
        }
        _ = try appendIndexEntryTx(
            identity: "settlement-summary:\(settlementID)", objectID: objectID)

        return SettlementSummaryRecord(
            settlementID: settlementID, sessionID: sessionID, query: query,
            queryTruncated: queryTruncated, summary: text, summarySHA256: summarySHA,
            summaryObjectID: objectID, sourcePayloadDigest: payloadDigest,
            createdAt: stamp,
            derivationType: derived ? "DERIVED_CONSUMPTION" : nil,
            sourceSettlementID: provenance)
    }

    /// Read one summary back with its object bytes verified against the address.
    public func settlementSummary(settlementID: String) throws -> SettlementSummaryRecord? {
        let stmt = try prepare("""
        SELECT settlement_id, session_id, query, query_truncated, summary, summary_sha256,
               summary_object_id, source_payload_digest, created_at,
               derivation_type, provenance_settlement_id
        FROM settlement_summaries WHERE settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        let record = SettlementSummaryRecord(
            settlementID: text(0),
            sessionID: sqlite3_column_text(stmt, 1).map { String(cString: $0) },
            query: text(2), queryTruncated: sqlite3_column_int(stmt, 3) != 0,
            summary: text(4), summarySHA256: text(5),
            summaryObjectID: text(6), sourcePayloadDigest: text(7),
            createdAt: text(8),
            derivationType: sqlite3_column_text(stmt, 9).map { String(cString: $0) },
            sourceSettlementID: sqlite3_column_text(stmt, 10).map { String(cString: $0) })
        return try verified(record)
    }

    /// Summaries a later demand may cite: still valid, never a retrieval result
    /// or a migrated legacy row, and not the demand's own conversation. A
    /// `DERIVED_CONSUMPTION` summary IS citable, but it carries its derivation
    /// type and source settlement so a consumer cannot present it as independent
    /// generation evidence. Newest first.
    /// Every valid, model-produced settlement summary in scope. There is no
    /// per-question dedup: two mutually exclusive answers to the same question
    /// are returned side by side, each under its own `settlement:<id>`. Picking
    /// one would be a truth judgement, which the IS does not make.
    /// Stream every valid, model-produced summary in the requested scope. Unlike
    /// the bounded snapshot API below, this path has no recency cap: a matching
    /// older conclusion remains part of InformationLoop's complete input basis.
    func forEachCitableSettleSummary(
        sessionID: String?, clientIdentityID: String? = nil,
        _ body: (SettlementSummaryRecord) throws -> Void
    ) throws {
        let stmt = try prepare("""
        SELECT m.settlement_id, m.session_id, m.query, m.query_truncated,
               m.summary, m.summary_sha256,
               m.summary_object_id, m.source_payload_digest, m.created_at,
               m.derivation_type, m.provenance_settlement_id
        FROM settlement_summaries m
        JOIN settlements s ON s.settlement_id=m.settlement_id
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE v.validity='valid' AND v.invalidated_at IS NULL
          AND ifnull(s.validation_status,'') NOT IN ('IS_RETRIEVAL','MIGRATED_LEGACY')
          AND (m.session_id IS NULL OR m.session_id<>?)
          AND (? IS NULL OR EXISTS (
              SELECT 1 FROM execution_states owner
              WHERE owner.state_id=s.state_id
                AND owner.client_identity_id=?))
        ORDER BY m.settlement_id COLLATE BINARY;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID ?? "")
        try bind(stmt, 2, clientIdentityID)
        try bind(stmt, 3, clientIdentityID)
        while try stepRowOrDone(stmt) {
            try checkInfoScanCancellation()
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            let record = SettlementSummaryRecord(
                settlementID: text(0),
                sessionID: sqlite3_column_text(stmt, 1).map { String(cString: $0) },
                query: text(2), queryTruncated: sqlite3_column_int(stmt, 3) != 0,
                summary: text(4), summarySHA256: text(5),
                summaryObjectID: text(6), sourcePayloadDigest: text(7),
                createdAt: text(8),
                derivationType: sqlite3_column_text(stmt, 9).map { String(cString: $0) },
                sourceSettlementID: sqlite3_column_text(stmt, 10).map { String(cString: $0) })
            if let verified = try verified(record) {
                try body(verified)
            }
        }
    }

    public func citableSettlementSummaries(
        sessionID: String?, limit: Int = 200
    ) throws -> [SettlementSummaryRecord] {
        let stmt = try prepare("""
        SELECT m.settlement_id, m.session_id, m.query, m.query_truncated,
               m.summary, m.summary_sha256,
               m.summary_object_id, m.source_payload_digest, m.created_at,
               m.derivation_type, m.provenance_settlement_id
        FROM settlement_summaries m
        JOIN settlements s ON s.settlement_id=m.settlement_id
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE v.validity='valid' AND v.invalidated_at IS NULL
          AND ifnull(s.validation_status,'') NOT IN ('IS_RETRIEVAL','MIGRATED_LEGACY')
          AND (m.session_id IS NULL OR m.session_id<>?)
        -- created_at 是 %.17g 的 date.timeIntervalSinceReferenceDate，文本序
        -- 在 2001 年之前（负值）和跨位数时与数值序不一致，这里按数值排。
        ORDER BY CAST(m.created_at AS REAL) DESC, m.settlement_id
        LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID ?? "")
        try bind(stmt, 2, Int64(max(1, min(limit, 2000))))
        var out: [SettlementSummaryRecord] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            let record = SettlementSummaryRecord(
                settlementID: text(0),
                sessionID: sqlite3_column_text(stmt, 1).map { String(cString: $0) },
                query: text(2), queryTruncated: sqlite3_column_int(stmt, 3) != 0,
                summary: text(4), summarySHA256: text(5),
                summaryObjectID: text(6), sourcePayloadDigest: text(7),
                createdAt: text(8),
                derivationType: sqlite3_column_text(stmt, 9).map { String(cString: $0) },
                sourceSettlementID: sqlite3_column_text(stmt, 10).map { String(cString: $0) })
            if let verified = try verified(record) { out.append(verified) }
        }
        return out
    }

    /// A summary is usable only when its text still hashes to the recorded
    /// digest, its object decodes, and it names the settlement it is filed
    /// under. Any drift disqualifies it instead of being cited.
    private func verified(
        _ record: SettlementSummaryRecord
    ) throws -> SettlementSummaryRecord? {
        guard NativeSHA256.hexDigest(Data(record.summary.utf8)) == record.summarySHA256
        else { return nil }
        let data = try readObject(record.summaryObjectID)
        guard let sealed = try? JSONDecoder().decode(
            SettlementSummaryPolicy.Summary.self, from: data)
        else { return nil }
        // The column holds either the whole question or its head. Both are
        // checked against the object, so a rewritten or swapped excerpt is
        // refused instead of being cited as the question that was asked.
        let queryIntact = record.queryTruncated
            ? sealed.query.hasPrefix(record.query)
            : sealed.query == record.query
        guard queryIntact,
            sealed.settlementID == record.settlementID,
            sealed.text == record.summary,
            sealed.sourcePayloadDigest == record.sourcePayloadDigest,
            sealed.derivationType == record.derivationType,
            sealed.sourceSettlementID == record.sourceSettlementID
        else { return nil }
        // Callers get the question in full; only the stored row is shortened.
        guard record.queryTruncated else { return record }
        return SettlementSummaryRecord(
            settlementID: record.settlementID, sessionID: record.sessionID,
            query: sealed.query, queryTruncated: true, summary: record.summary,
            summarySHA256: record.summarySHA256,
            summaryObjectID: record.summaryObjectID,
            sourcePayloadDigest: record.sourcePayloadDigest,
            createdAt: record.createdAt, derivationType: record.derivationType,
            sourceSettlementID: record.sourceSettlementID)
    }

    /// The settlement a derived consumption record consumed. Stamp the summary's
    /// provenance chain in the SAME transaction as the consumption so neither
    /// record can exist without the other.
    private func consumptionSource(consumerSettlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT source_settlement_id FROM settlement_consumptions
        WHERE consumer_settlement_id=? ORDER BY created_at LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, consumerSettlementID)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: c)
    }

    /// Summarize model-produced settlements that predate v10 (or that were
    /// written by a path which had no query to record). Idempotent.
    @discardableResult
    public func backfillSettlementSummaries() throws -> Int {
        var count = 0
        try transaction {
            count = try backfillSettleSummariesTx()
        }
        return count
    }

    /// Caller owns the transaction.
    func backfillSettleSummariesTx() throws -> Int {
        let stmt = try prepare("""
        SELECT s.settlement_id, s.settled_at, s.validation_status
        FROM settlements s
        LEFT JOIN settlement_summaries m ON m.settlement_id=s.settlement_id
        WHERE m.settlement_id IS NULL
          AND ifnull(s.validation_status,'') NOT IN ('IS_RETRIEVAL','MIGRATED_LEGACY')
        ORDER BY s.settled_at, s.settlement_id;
        """)
        defer { sqlite3_finalize(stmt) }
        var pending: [(id: String, settledAt: String, status: String?)] = []
        while try stepRowOrDone(stmt) {
            let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let settledAt = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let status = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            if !id.isEmpty { pending.append((id, settledAt, status)) }
        }
        try reset(stmt)

        var written = 0
        for row in pending {
            var query = ""
            var sessionID: String?
            let ctx = try prepare("""
            SELECT d.query, d.session_id
            FROM information_advancements a
            JOIN information_demands d ON d.demand_id=a.demand_id
            WHERE a.settlement_id=?
            ORDER BY a.advanced_at DESC LIMIT 1;
            """)
            defer { sqlite3_finalize(ctx) }
            try bind(ctx, 1, row.id)
            if try stepRowOrDone(ctx) {
                query = sqlite3_column_text(ctx, 0).map { String(cString: $0) } ?? ""
                sessionID = sqlite3_column_text(ctx, 1).map { String(cString: $0) }
            }
            try reset(ctx)
            if let record = try recordSettleSummaryTx(
                settlementID: row.id, sessionID: sessionID, query: query,
                settledAt: parseISO8601(row.settledAt) ?? Date()),
                record.summary.isEmpty == false {
                written += 1
            }
        }
        return written
    }

    /// Every dependency revision whose identity starts with
    /// `settlement:<id> -> ` (sources and downstream results), oldest first.
    public func settlementDependencies(settlementID: String) throws -> [DependencyEntry] {
        let prefix = "settlement:\(settlementID) -> "
        // SQLite's substr() and length() both count CHARACTERS (Unicode code
        // points), never UTF-8 bytes. Binding `prefix.utf8.count` as the substr
        // length over-reads every multi-byte prefix (e.g. "settlement-1"), so the
        // prefix never matches and the settlement's dependencies read back
        // empty. Take the length in the same unit the comparison uses.
        let stmt = try prepare("""
        SELECT append_order, dependency_id, content_address, revision, reason, recorded_at
        FROM is_dependency_entries
        WHERE substr(dependency_id, 1, length(?1)) = ?1
        ORDER BY append_order ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, prefix)
        var out: [DependencyEntry] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            out.append(DependencyEntry(
                appendOrder: Int(sqlite3_column_int64(stmt, 0)),
                dependencyID: text(1),
                contentAddress: text(2),
                revision: Int(sqlite3_column_int64(stmt, 3)),
                reason: text(4),
                recordedAt: text(5)))
        }
        // v50 moved source observations under each file's stable dependency
        // identity. Surface the current entry of every dependency the
        // settlement is bound to (legacy file bindings and item bindings) so a
        // receipt keeps reporting what the settlement consumed.
        let boundStmt = try prepare("""
        SELECT DISTINCT dependency_id FROM (
            SELECT b.source_dependency_id AS dependency_id
              FROM settlement_bindings b
             WHERE b.settlement_id=? AND b.source_dependency_id IS NOT NULL
            UNION
            SELECT sb.dependency_id AS dependency_id
              FROM settlement_source_item_bindings sb
             WHERE sb.settlement_id=?
        ) ORDER BY dependency_id;
        """)
        defer { sqlite3_finalize(boundStmt) }
        try bind(boundStmt, 1, settlementID)
        try bind(boundStmt, 2, settlementID)
        var boundIDs: [String] = []
        while try stepRowOrDone(boundStmt) {
            guard let c = sqlite3_column_text(boundStmt, 0) else { continue }
            boundIDs.append(String(cString: c))
        }
        for dependencyID in boundIDs
        where !out.contains(where: { $0.dependencyID == dependencyID }) {
            guard let entry = try currentDependency(dependencyID) else { continue }
            out.append(DependencyEntry(
                appendOrder: (out.map { $0.appendOrder }.max() ?? 0) + 1,
                dependencyID: entry.dependencyID,
                contentAddress: entry.contentAddress,
                revision: entry.revision,
                reason: entry.reason,
                recordedAt: entry.recordedAt))
        }
        return out
    }

    /// A settled file's carried bytes, read back and verified through its
    /// object. Legacy rows without an object fall back to their inline text.
    public struct CarriedFileContent: Equatable, Sendable {
        public let rootID: String
        public let relativePath: String
        public let contentSHA256: String
        public let objectID: String?
        public let settledAt: String
        public let content: Data
        public let status: String?
    }

    public func carriedFileContent(
        rootID: String, relativePath: String
    ) throws -> CarriedFileContent? {
        var digest = ""
        var objectID: String?
        var settledAt = ""
        var legacy = Data()
        var status: String?
        var indexedSize: Int64?
        var found = false

        let stmt = try prepare("""
        SELECT f.content_sha256, f.object_id, f.settled_at, f.content, e.status, e.size
        FROM file_contents f
        LEFT JOIN external_files e
          ON e.root_id=f.root_id AND e.relative_path=f.relative_path
        WHERE f.root_id=? AND f.relative_path=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        if try stepRowOrDone(stmt) {
            found = true
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            digest = text(0) ?? ""
            objectID = text(1)
            settledAt = text(2) ?? ""
            let bytes = Int(sqlite3_column_bytes(stmt, 3))
            if let base = sqlite3_column_blob(stmt, 3), bytes > 0 {
                legacy = Data(bytes: base, count: bytes)
            }
            status = text(4)
            indexedSize = sqlite3_column_type(stmt, 5) == SQLITE_NULL
                ? nil : sqlite3_column_int64(stmt, 5)
        }
        try reset(stmt)
        guard found else { return nil }

        func matchesIndexedDigest(_ data: Data) -> Bool {
            if NativeSHA256.hexDigest(data) == digest { return true }
            guard let indexedSize, indexedSize >= 0 else { return false }
            return NativeSHA256.hexDigest(
                Data("tail:\(indexedSize):".utf8) + data) == digest
        }

        let content: Data
        if let objectID, !objectID.isEmpty {
            content = try readObject(objectID)
            guard matchesIndexedDigest(content) else {
                throw DatabaseError.sql(
                    "carriedFileContent: stored object digest mismatch for \(rootID)/\(relativePath)")
            }
        } else if !legacy.isEmpty {
            content = legacy
            guard matchesIndexedDigest(content) else {
                throw DatabaseError.sql(
                    "carriedFileContent: legacy content digest mismatch for \(rootID)/\(relativePath)")
            }
        } else {
            // Index-only rows carry a metadata object describing whether the
            // digest covers the whole file or a bounded tail window. Never read
            // an arbitrarily large source merely to answer this content query.
            guard let indexedContent = try indexOnlySourceData(
                rootID: rootID, relativePath: relativePath,
                digest: digest, indexedSize: indexedSize,
                context: .contentQuery)
            else { return nil }
            content = indexedContent
        }
        return CarriedFileContent(
            rootID: rootID, relativePath: relativePath,
            contentSHA256: digest, objectID: objectID,
            settledAt: settledAt, content: content, status: status)
    }

    /// The transitive UPSTREAM dependency closure of a settlement: every
    /// settlement it depends on, directly (dependency_edges.from_settlement =
    /// seed) or through the chain, excluding the seed itself.
    ///
    /// `affectedClosure` and `transitiveDependents` only walk the DOWNSTREAM
    /// (dependents) direction, so this is the missing half required by IS
    /// admission: before a consumer trusts a settled value it must confirm the
    /// whole closure the value was derived from is still present and valid.
    /// Returns an empty array when the settlement has no dependencies.
    public func upstreamDependencyClosure(ofSettlement settlementID: String) throws -> [String] {
        let stmt = try prepare("""
        WITH RECURSIVE upstream(id) AS (
            SELECT d.to_settlement FROM dependency_edges d WHERE d.from_settlement=?
            UNION
            SELECT d.to_settlement FROM dependency_edges d JOIN upstream u ON d.from_settlement=u.id
        )
        SELECT id FROM upstream ORDER BY id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        var out: [String] = []
        while try stepRowOrDone(stmt) {
            guard let c = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("upstreamDependencyClosure: NULL identifier")
            }
            out.append(String(cString: c))
        }
        return out
    }
}
