import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - C-stage failure audit (append-only)

    /// Best-effort terminal audit write for one execution attempt.
    ///
    /// Never throws and never overwrites: owner audit keys retain the historical
    /// `c-failure-audit:<execution_id>` identity; external clients use a distinct
    /// top-level prefix plus their bearer digest. A duplicate or storage failure
    /// is reported without changing the caller's terminal result.
    public func recordFailureAudit(_ event: FailureAudit.Event) -> FailureAudit.WriteResult {
        let data: Data
        do {
            data = try FailureAudit.encoded(event)
        } catch {
            return FailureAudit.WriteResult(
                auditPersisted: false, objectID: nil, failureClass: "unrepresentable_event")
        }
        let identity = FailureAudit.identity(
            executionID: event.executionID,
            clientIdentityID: event.clientIdentityID)
        do {
            return try transactionResult {
                if try resolveIndexIdentity(identity, policy: .first) != nil {
                    return FailureAudit.WriteResult(
                        auditPersisted: false, objectID: nil, failureClass: "duplicate_execution_id")
                }
                let objectID = try ensureObject(data)
                _ = try appendIndexEntryTx(identity: identity, objectID: objectID)
                return FailureAudit.WriteResult(
                    auditPersisted: true, objectID: objectID, failureClass: nil)
            }
        } catch {
            return FailureAudit.WriteResult(
                auditPersisted: false, objectID: nil, failureClass: "storage_failure")
        }
    }

    /// Read back the audit record for an execution attempt, verifying both the
    /// stored bytes and the record's own schema.
    public func failureAudit(
        executionID: String,
        clientIdentityID: String = ESISDatabase.ownerNamespace
    ) -> FailureAudit.Event? {
        guard let entry = try? resolveIndexIdentity(
            FailureAudit.identity(
                executionID: executionID, clientIdentityID: clientIdentityID),
            policy: .first),
            let data = try? readObject(entry.objectID) else { return nil }
        return try? FailureAudit.decode(data)
    }

    /// Every audit entry ever appended for this execution id, oldest first.
    public func failureAuditHistory(
        executionID: String,
        clientIdentityID: String = ESISDatabase.ownerNamespace
    ) throws -> [IndexEntry] {
        let stmt = try prepare("""
        SELECT append_order, srs_identity, record_object, recorded_at
        FROM is_index_entries WHERE srs_identity=? ORDER BY append_order;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, FailureAudit.identity(
            executionID: executionID, clientIdentityID: clientIdentityID))
        var out: [IndexEntry] = []
        while try stepRowOrDone(stmt) {
            out.append(IndexEntry(
                appendOrder: Int(sqlite3_column_int64(stmt, 0)),
                identity: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                objectID: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
                recordedAt: sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""))
        }
        return out
    }

    /// Append the next explicit revision for a dependency identity.
    @discardableResult
    public func appendDependency(
        dependencyID: String, contentAddress: String, reason: String
    ) throws -> Int {
        var revision = 0
        try transaction {
            revision = try appendDependencyTx(
                dependencyID: dependencyID, contentAddress: contentAddress, reason: reason)
        }
        return revision
    }

    /// Current dependency by LAST entry per dependency_id.
    public func currentDependency(_ dependencyID: String) throws -> DependencyEntry? {
        let history = try dependencyHistory(dependencyID)
        return history.last
    }

    /// Full append-only history for a dependency identity.
    public func dependencyHistory(_ dependencyID: String) throws -> [DependencyEntry] {
        let stmt = try prepare("""
        SELECT append_order, dependency_id, content_address, revision, reason, recorded_at
        FROM is_dependency_entries WHERE dependency_id=? ORDER BY append_order;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        var out: [DependencyEntry] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            out.append(DependencyEntry(
                appendOrder: Int(sqlite3_column_int64(stmt, 0)),
                dependencyID: text(1), contentAddress: text(2),
                revision: Int(sqlite3_column_int64(stmt, 3)),
                reason: text(4), recordedAt: text(5)))
        }
        return out
    }

    /// Carrier health. `deepVerify` re-hashes every object; the cheap form only
    /// checks structural links and legacy inline residue.
    public func carrierReport(deepVerify: Bool = false) throws -> CarrierReport {
        var objectCount = 0, objectBytes: Int64 = 0
        let obj = try prepare("SELECT COUNT(*), COALESCE(SUM(byte_size),0) FROM is_objects;")
        defer { sqlite3_finalize(obj) }
        if try stepRowOrDone(obj) {
            objectCount = Int(sqlite3_column_int64(obj, 0))
            objectBytes = sqlite3_column_int64(obj, 1)
        }
        try reset(obj)

        var corrupt = 0
        if deepVerify {
            let all = try prepare("SELECT object_id FROM is_objects;")
            defer { sqlite3_finalize(all) }
            var ids: [String] = []
            while try stepRowOrDone(all) {
                guard let c = sqlite3_column_text(all, 0) else {
                    throw DatabaseError.sql("carrierReport: NULL object_id in object inventory")
                }
                ids.append(String(cString: c))
            }
            for id in ids {
                do {
                    _ = try readObject(id)
                } catch let error as DatabaseError {
                    if case .executionFailure = error { throw error }
                    corrupt += 1
                } catch {
                    corrupt += 1
                }
            }
        }

        func scalar(_ sql: String) throws -> Int {
            let stmt = try prepare(sql)
            defer { sqlite3_finalize(stmt) }
            return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }

        return CarrierReport(
            schemaVersion: try schemaVersion(),
            objectCount: objectCount,
            objectBytes: objectBytes,
            indexEntries: try scalar("SELECT COUNT(*) FROM is_index_entries;"),
            dependencyEntries: try scalar("SELECT COUNT(*) FROM is_dependency_entries;"),
            unaddressedFileContents: try scalar("""
                SELECT COUNT(*) FROM file_contents f
                WHERE f.object_id IS NULL
                  AND NOT EXISTS (
                    SELECT 1 FROM is_index_entries e
                    WHERE e.srs_identity =
                      'file:' || f.root_id || '/' || f.relative_path);
                """),
            unaddressedChatMessages: try scalar(
                "SELECT COUNT(*) FROM chat_messages WHERE content_object_id IS NULL;"),
            unaddressedRetrievalResults: try scalar(
                "SELECT COUNT(*) FROM retrieval_settlements WHERE result_object_id IS NULL;"),
            unaddressedSettlements: try scalar(
                "SELECT COUNT(*) FROM settlements WHERE payload_object_id IS NULL;"),
            settlementSummaries: try scalar(
                "SELECT COUNT(*) FROM settlement_summaries;"),
            danglingReferences: try scalar("""
                SELECT
                  (SELECT COUNT(*) FROM file_contents f LEFT JOIN is_objects o
                     ON o.object_id=f.object_id WHERE f.object_id IS NOT NULL AND o.object_id IS NULL)
                + (SELECT COUNT(*) FROM chat_messages c LEFT JOIN is_objects o
                     ON o.object_id=c.content_object_id
                   WHERE c.content_object_id IS NOT NULL AND o.object_id IS NULL)
                + (SELECT COUNT(*) FROM retrieval_settlements r LEFT JOIN is_objects o
                     ON o.object_id=r.result_object_id
                   WHERE r.result_object_id IS NOT NULL AND o.object_id IS NULL)
                + (SELECT COUNT(*) FROM settlements s LEFT JOIN is_objects o
                     ON o.object_id=s.payload_object_id
                   WHERE s.payload_object_id IS NOT NULL AND o.object_id IS NULL);
                """),
            corruptObjects: corrupt,
            inlineLegacyPayloads: try scalar("""
                SELECT (SELECT COUNT(*) FROM file_contents WHERE length(content)>0)
                     + (SELECT COUNT(*) FROM chat_messages WHERE length(content)>0)
                     + (SELECT COUNT(*) FROM retrieval_settlements WHERE length(result_json)>0)
                     + (SELECT COUNT(*) FROM settlements WHERE length(payload)>0);
                """),
            deepVerified: deepVerify,
            spaces: try scalar("SELECT COUNT(*) FROM spaces;"),
            dependencyIntervalsClosed: try scalar(
                "SELECT COUNT(*) FROM is_dependency_intervals WHERE valid_to IS NOT NULL;"),
            dependencyIntervalsOpen: try scalar(
                "SELECT COUNT(*) FROM is_dependency_intervals WHERE valid_to IS NULL;"),
            dependencyIntervalBreaks: try scalar("""
                SELECT COUNT(*) FROM is_dependency_intervals a
                  JOIN is_dependency_intervals b
                    ON b.dependency_id=a.dependency_id AND b.revision=a.revision+1
                 WHERE a.valid_to IS NOT b.valid_from;
                """),
            turnDigests: try scalar("SELECT COUNT(*) FROM turn_digests;"),
            turnsWithoutDigest: try scalar("""
                SELECT COUNT(*) FROM chat_turn_ledger l
                 WHERE \(Self.digestableTurnSourcePredicate)
                   AND NOT EXISTS (SELECT 1 FROM turn_digests d
                                    WHERE d.session_id=l.session_id
                                      AND d.turn_index=l.turn_index);
                """),
            vacuumFailure: lastVacuumFailure)
    }

    func ensureObject(_ data: Data) throws -> String {
        try ensureObjectWithStatus(data).id
    }

    func ensureObjectWithStatus(_ data: Data) throws -> (id: String, created: Bool) {
        let objectID = NativeSHA256.hexDigest(data)
        let existing = try prepare("SELECT byte_size, content FROM is_objects WHERE object_id=?;")
        defer { sqlite3_finalize(existing) }
        try bind(existing, 1, objectID)
        if try stepRowOrDone(existing) {
            let bytes = Int(sqlite3_column_bytes(existing, 1))
            let stored: Data
            if let base = sqlite3_column_blob(existing, 1), bytes > 0 {
                stored = Data(bytes: base, count: bytes)
            } else {
                stored = Data()
            }
            // The identity is the sha256 of the bytes themselves: compare the
            // stored content, not the size column. Legacy rows were written as
            // TEXT with byte_size = SQLite length() (characters, not bytes);
            // their content is still exactly the bytes the id hashes.
            guard stored == data else {
                throw DatabaseError.sql("object \(objectID) already exists with different bytes")
            }
            return (objectID, false)
        }
        let orderStmt = try prepare("SELECT COALESCE(MAX(created_order),0)+1 FROM is_objects;")
        defer { sqlite3_finalize(orderStmt) }
        let nextOrder: Int
        if try stepRowOrDone(orderStmt) {
            nextOrder = Int(sqlite3_column_int64(orderStmt, 0))
        } else {
            nextOrder = 1
        }
        try reset(orderStmt)
        try execBinding("""
        INSERT INTO is_objects(object_id, byte_size, content, created_order, created_at)
        VALUES(?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, objectID)
            try bind(stmt, 2, Int64(data.count))
            try bind(stmt, 3, data)
            try bind(stmt, 4, Int64(nextOrder))
            try bind(stmt, 5, Self.stamp(Date()))
        }
        return (objectID, true)
    }

    func appendIndexEntryTx(identity: String, objectID: String) throws -> Int {
        try execBinding("""
        INSERT INTO is_index_entries(srs_identity, record_object, recorded_at)
        VALUES(?,?,?);
        """) { stmt in
            try bind(stmt, 1, identity)
            try bind(stmt, 2, objectID)
            try bind(stmt, 3, Self.stamp(Date()))
        }
        return Int(sqlite3_last_insert_rowid(handle))
    }

    func appendDependencyTx(
        dependencyID: String, contentAddress: String, reason: String,
        sourceTime: String? = nil
    ) throws -> Int {
        let revisionStmt = try prepare("""
        SELECT COALESCE(MAX(revision),0)+1 FROM is_dependency_entries WHERE dependency_id=?;
        """)
        defer { sqlite3_finalize(revisionStmt) }
        try bind(revisionStmt, 1, dependencyID)
        let revision: Int
        if try stepRowOrDone(revisionStmt) {
            revision = Int(sqlite3_column_int64(revisionStmt, 0))
        } else {
            revision = 1
        }
        try reset(revisionStmt)
        try execBinding("""
        INSERT INTO is_dependency_entries(
            dependency_id, content_address, revision, reason, recorded_at, source_time)
        VALUES(?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, dependencyID)
            try bind(stmt, 2, contentAddress)
            try bind(stmt, 3, Int64(revision))
            try bind(stmt, 4, reason)
            try bind(stmt, 5, Self.stamp(Date()))
            try bind(stmt, 6, sourceTime)
        }
        return revision
    }

    /// Append a revision only when the value address differs from LAST.
    /// Re-observing an unchanged source item is a no-op, not a new revision.
    func appendDepIfChangedTx(
        dependencyID: String, contentAddress: String, reason: String,
        sourceTime: String? = nil
    ) throws -> (revision: Int, changed: Bool) {
        if let current = try currentDependency(dependencyID),
           current.contentAddress == contentAddress {
            return (current.revision, false)
        }
        return (try appendDependencyTx(
            dependencyID: dependencyID, contentAddress: contentAddress,
            reason: reason, sourceTime: sourceTime), true)
    }

    /// Record one real source-byte observation against the stable dependency.
    /// A changed address advances the dependency revision and updates its latest
    /// location snapshot; the old location/revision rows remain in history.
    func recordExtSourceContentObsTx(
        dependencyID: String, rootID: String, relativePath: String,
        contentAddress: String, sourceDigest: String, reason: String,
        sourceTime: String? = nil
    ) throws -> (revision: Int, changed: Bool) {
        guard let current = try latestExtSourceLocForDep(
            dependencyID: dependencyID),
              current.action == "attach",
              current.rootID == rootID,
              current.relativePath == relativePath else {
            throw DatabaseError.sql(
                "source observation does not match the dependency's current location")
        }
        if current.contentDigest == Optional(sourceDigest),
           let existing = try currentDependency(dependencyID) {
            return (existing.revision, false)
        }
        let result = try appendDepIfChangedTx(
            dependencyID: dependencyID, contentAddress: contentAddress,
            reason: reason, sourceTime: sourceTime)
        if current.contentDigest != Optional(sourceDigest) {
            try appendExtSourceLocEventTx(
                dependencyID: dependencyID, rootID: rootID,
                relativePath: relativePath, contentDigest: sourceDigest,
                action: "attach", reason: reason)
        }
        return result
    }

    /// One-time v8 backfill: move every inline IS payload into the object store,
    /// append its identity, and empty the legacy inline column. Runs inside the
    /// migration transaction; a failure rolls the whole v8 step back.
    func backfillCarrierObjectsV8() throws {
        struct InlineFile {
            let root: String; let path: String; let content: String
        }
        var files: [InlineFile] = []
        let fileStmt = try prepare("""
        SELECT root_id, relative_path, content FROM file_contents WHERE object_id IS NULL;
        """)
        defer { sqlite3_finalize(fileStmt) }
        while try stepRowOrDone(fileStmt) {
            files.append(InlineFile(
                root: sqlite3_column_text(fileStmt, 0).map { String(cString: $0) } ?? "",
                path: sqlite3_column_text(fileStmt, 1).map { String(cString: $0) } ?? "",
                content: sqlite3_column_text(fileStmt, 2).map { String(cString: $0) } ?? ""))
        }
        try reset(fileStmt)
        for file in files {
            let objectID = try ensureObject(Data(file.content.utf8))
            try execBinding("""
            UPDATE file_contents SET object_id=?, content_sha256=?, content=''
            WHERE root_id=? AND relative_path=?;
            """) { stmt in
                try bind(stmt, 1, objectID)
                try bind(stmt, 2, objectID)
                try bind(stmt, 3, file.root)
                try bind(stmt, 4, file.path)
            }
            _ = try appendIndexEntryTx(
                identity: "file:\(file.root)/\(file.path)", objectID: objectID)
            _ = try appendDependencyTx(
                dependencyID: "file:\(file.root)/\(file.path)",
                contentAddress: objectID, reason: "v8-backfill")
            try execBinding("""
            UPDATE external_files SET content_digest=?
            WHERE root_id=? AND relative_path=?;
            """) { stmt in
                try bind(stmt, 1, objectID)
                try bind(stmt, 2, file.root)
                try bind(stmt, 3, file.path)
            }
        }

        struct InlineChat {
            let id: Int64; let session: String; let content: String
        }
        var chats: [InlineChat] = []
        let chatStmt = try prepare("""
        SELECT id, session_id, content FROM chat_messages WHERE content_object_id IS NULL;
        """)
        defer { sqlite3_finalize(chatStmt) }
        while try stepRowOrDone(chatStmt) {
            chats.append(InlineChat(
                id: sqlite3_column_int64(chatStmt, 0),
                session: sqlite3_column_text(chatStmt, 1).map { String(cString: $0) } ?? "",
                content: sqlite3_column_text(chatStmt, 2).map { String(cString: $0) } ?? ""))
        }
        try reset(chatStmt)
        for chat in chats {
            let objectID = try ensureObject(Data(chat.content.utf8))
            try execBinding("""
            UPDATE chat_messages SET content_object_id=?, content_sha256=?, content=''
            WHERE id=?;
            """) { stmt in
                try bind(stmt, 1, objectID)
                try bind(stmt, 2, objectID)
                try bind(stmt, 3, chat.id)
            }
            _ = try appendIndexEntryTx(
                identity: "chat:\(chat.session)/\(chat.id)", objectID: objectID)
        }

        struct InlineRetrieval {
            let demandID: String; let resultJSON: String
        }
        var retrievals: [InlineRetrieval] = []
        let retrievalStmt = try prepare("""
        SELECT demand_id, result_json FROM retrieval_settlements WHERE result_object_id IS NULL;
        """)
        defer { sqlite3_finalize(retrievalStmt) }
        while try stepRowOrDone(retrievalStmt) {
            retrievals.append(InlineRetrieval(
                demandID: sqlite3_column_text(retrievalStmt, 0).map { String(cString: $0) } ?? "",
                resultJSON: sqlite3_column_text(retrievalStmt, 1).map { String(cString: $0) } ?? ""))
        }
        try reset(retrievalStmt)
        for retrieval in retrievals {
            let objectID = try ensureObject(Data(retrieval.resultJSON.utf8))
            try execBinding("""
            UPDATE retrieval_settlements SET result_object_id=?, result_sha256=?, result_json=''
            WHERE demand_id=?;
            """) { stmt in
                try bind(stmt, 1, objectID)
                try bind(stmt, 2, objectID)
                try bind(stmt, 3, retrieval.demandID)
            }
            _ = try appendIndexEntryTx(
                identity: "demand:\(retrieval.demandID)", objectID: objectID)
        }

        struct InlineSettlement {
            let id: String; let payload: Data
        }
        var settlements: [InlineSettlement] = []
        let settlementStmt = try prepare("""
        SELECT settlement_id, payload FROM settlements WHERE payload_object_id IS NULL;
        """)
        defer { sqlite3_finalize(settlementStmt) }
        while try stepRowOrDone(settlementStmt) {
            let bytes = Int(sqlite3_column_bytes(settlementStmt, 1))
            let payload: Data
            if let base = sqlite3_column_blob(settlementStmt, 1), bytes > 0 {
                payload = Data(bytes: base, count: bytes)
            } else {
                payload = Data()
            }
            settlements.append(InlineSettlement(
                id: sqlite3_column_text(settlementStmt, 0).map { String(cString: $0) } ?? "",
                payload: payload))
        }
        try reset(settlementStmt)
        for settlement in settlements {
            let objectID = try ensureObject(settlement.payload)
            try execBinding("""
            UPDATE settlements SET payload_object_id=?, payload_digest=?, payload=X''
            WHERE settlement_id=?;
            """) { stmt in
                try bind(stmt, 1, objectID)
                try bind(stmt, 2, objectID)
                try bind(stmt, 3, settlement.id)
            }
            _ = try appendIndexEntryTx(
                identity: "settlement:\(settlement.id)", objectID: objectID)
        }
    }

    func recordMigrationRow(_ version: Int, _ checksum: String) throws {
        try execBinding("INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(?,?,?);") { stmt in
            try bind(stmt, 1, Int64(version))
            try bind(stmt, 2, Self.stamp( Date()))
            try bind(stmt, 3, checksum)
        }
    }
}
