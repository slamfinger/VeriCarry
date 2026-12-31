import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - Transaction helpers

    func rawExec(_ sql: String) throws {
        try ensureHandleOpen()
        try Self.rawExec(handle, sql)
    }
    private func begin(_ mode: String) throws {
        try ensureHandleOpen()
        try rawExec( "BEGIN \(mode);")
    }

    private func commit() throws {
        try ensureHandleOpen()
        try rawExec( "COMMIT;")
    }

    /// Roll back only while SQLite still reports an active transaction. Some
    /// failures (notably RAISE(ROLLBACK) triggers) have already rolled it back;
    /// a second ROLLBACK would then obscure the original statement error.
    private func rollback(after originalError: Error) -> Error {
        guard sqlite3_get_autocommit(handle) == 0 else {
            return originalError
        }

        beforeRollbackForTesting?(handle)
        var sqliteMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, "ROLLBACK;", nil, nil, &sqliteMessage)
        guard result != SQLITE_OK else {
            if let sqliteMessage { sqlite3_free(sqliteMessage) }
            return originalError
        }

        let rollbackMessage = sqliteMessage.map { String(cString: $0) }
            ?? String(cString: sqlite3_errmsg(handle))
        if let sqliteMessage { sqlite3_free(sqliteMessage) }
        let originalMessage = String(reflecting: originalError)
        let failure = Self.sqliteFailure(
            handle,
            resultCode: result,
            message: "ROLLBACK failed after transaction error [\(originalMessage)]: \(rollbackMessage)")
        retireHandleAfterRollback()
        return failure
    }

    /// Run the body inside a transaction; roll back and rethrow on any error.
    public func transaction(_ body: () throws -> Void) throws {
        try begin("IMMEDIATE")
        do {
            try body()
            try commit()
        } catch {
            throw rollback(after: error)
        }
    }

    /// Value-returning variant. The value is only produced after COMMIT
    /// succeeds, so callers cannot observe a result whose writes rolled back.
    public func transactionResult<T>(_ body: () throws -> T) throws -> T {
        try begin("IMMEDIATE")
        do {
            let value = try body()
            try commit()
            return value
        } catch {
            throw rollback(after: error)
        }
    }

    public func count(_ table: String) throws -> Int {
        // Table names are internal constants only, never user input.
        let stmt = try prepare("SELECT COUNT(*) FROM \(table);")
        defer { sqlite3_finalize(stmt) }
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql("count: SELECT COUNT(*) returned no row")
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - Statement binding helpers

    private static let transient: sqlite3_destructor_type? = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Advance a SELECT statement without confusing SQLITE_DONE with an
    /// execution failure. All row collections must consume through SQLITE_DONE.
    func stepRowOrDone(_ stmt: OpaquePointer) throws -> Bool {
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        throw Self.sqliteFailure(handle, resultCode: rc)
    }

    /// Stop long InformationLoop SELECTs promptly when their caller is cancelled.
    /// The hook exists only to make the cancellation boundary deterministic in tests.
    func checkInfoScanCancellation() throws {
        beforeInformationScanRowForTesting?()
        if withUnsafeCurrentTask(body: { $0?.isCancelled ?? false }) {
            throw CancellationError()
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        try ensureHandleOpen()
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            let message = String(cString: sqlite3_errmsg(handle))
            if let stmt { sqlite3_finalize(stmt) }
            throw Self.sqliteFailure(handle, resultCode: rc, message: message)
        }
        return prepared
    }

    private func checkStatementResult(_ resultCode: Int32, stmt: OpaquePointer) throws {
        guard resultCode == SQLITE_OK else {
            throw Self.sqliteFailure(sqlite3_db_handle(stmt), resultCode: resultCode)
        }
    }

    func bind(_ stmt: OpaquePointer, _ i: Int32, _ text: String) throws {
        try checkStatementResult(
            sqlite3_bind_text(stmt, i, text, -1, Self.transient), stmt: stmt)
    }
    func bind(_ stmt: OpaquePointer, _ i: Int32, _ value: Int64) throws {
        try checkStatementResult(sqlite3_bind_int64(stmt, i, value), stmt: stmt)
    }
    func bindDouble(_ stmt: OpaquePointer, _ i: Int32, _ value: Double) throws {
        try checkStatementResult(sqlite3_bind_double(stmt, i, value), stmt: stmt)
    }
    func bind(_ stmt: OpaquePointer, _ i: Int32, _ blob: Data) throws {
        guard blob.count <= Int(Int32.max) else {
            throw DatabaseError.executionFailure(
                primary: SQLITE_TOOBIG, extended: SQLITE_TOOBIG,
                message: "SQLite blob binding exceeds the Int32 byte limit")
        }
        let resultCode: Int32
        if blob.isEmpty {
            // sqlite3_bind_blob(nil, 0) binds NULL; a zero blob must stay NOT NULL.
            resultCode = sqlite3_bind_zeroblob(stmt, i, 0)
        } else {
            resultCode = blob.withUnsafeBytes {
                sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32(blob.count), Self.transient)
            }
        }
        try checkStatementResult(resultCode, stmt: stmt)
    }
    func bindNull(_ stmt: OpaquePointer, _ i: Int32) throws {
        try checkStatementResult(sqlite3_bind_null(stmt, i), stmt: stmt)
    }
    func bind(_ stmt: OpaquePointer, _ i: Int32, _ optional: String?) throws {
        if let optional { try bind(stmt, i, optional) } else { try bindNull(stmt, i) }
    }
    func bind(_ stmt: OpaquePointer, _ i: Int32, _ optional: Int64?) throws {
        if let optional { try bind(stmt, i, optional) } else { try bindNull(stmt, i) }
    }
    func reset(_ stmt: OpaquePointer) throws {
        try checkStatementResult(sqlite3_reset(stmt), stmt: stmt)
    }

    /// Test seam for deterministic SQLite bind failures; not part of the public API.
    func setSQLiteLenLimitForTesting(_ limit: Int32) -> Int32 {
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, limit)
    }

    /// Number of prepared statements still owned by this connection.
    func preparedStmtCountForTesting() -> Int {
        var count = 0
        var statement = sqlite3_next_stmt(handle, nil)
        while let current = statement {
            count += 1
            statement = sqlite3_next_stmt(handle, current)
        }
        return count
    }

    /// Run a single write statement with bindings applied by `apply` before the step.
    @discardableResult
    func execBinding(_ sql: String, _ apply: (OpaquePointer) throws -> Void) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
try apply(stmt)
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE {
            let m = sqlite3_errmsg(handle).map { String(cString: $0) } ?? "step failed"
            throw Self.sqliteFailure(handle, resultCode: rc, message: m)
        }
        return Int(sqlite3_changes(handle))
    }

    // MARK: - Producer identity binding (settlement <-> engine identity)

    /// Persist the producer's identity digests alongside an existing settlement.
    /// Re-running replaces the same two rows instead of appending duplicates, and
    /// only digests are stored (never the model path or any weight bytes). This is
    /// a binding written by the producer itself; it is not an attestation.
    public func recordIdentityBindings(
        settlementID: String,
        identity: SettlementIdentityBinding.Identity
    ) throws {
        try transaction {
            try insertIdentityBindingRows(settlementID: settlementID, identity: identity)
        }
    }

    /// Caller owns the transaction. This helper is shared by the legacy binding
    /// update and the atomic settlement+identity commit.
    func insertIdentityBindingRows(
        settlementID: String,
        identity: SettlementIdentityBinding.Identity
    ) throws {
        try insertDerivedBindingRows(
            settlementID: settlementID,
            rows: SettlementIdentityBinding.bindings(for: identity))
    }

    /// Persist derived (producer-written) binding digests for one settlement,
    /// replacing any previous row with the same name. Shared by the producer
    /// identity binding and the prefix-representation binding so both use the
    /// same idempotent replace and the same digest-only storage rule.
    ///
    /// Names are the producer's own namespace keys (`producer.*`, `kv.*`); a
    /// name collision with a native gate constraint row would replace it, which
    /// is the same pre-existing tradeoff the identity binding already makes.
    func insertDerivedBindingRows(
        settlementID: String,
        rows: [String: String]
    ) throws {
        for name in rows.keys.sorted() {
            guard let digest = rows[name] else { continue }
            try execBinding("DELETE FROM settlement_bindings WHERE settlement_id=? AND name=?;") { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, name)
            }
            try execBinding("""
            INSERT INTO settlement_bindings(settlement_id, name, value_digest, source_root_id, source_file_id)
            VALUES(?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, name)
                try bind(stmt, 3, digest)
                try bind(stmt, 4, String?.none)
                try bind(stmt, 5, nil as Int64?)
            }
        }
    }

    // MARK: - As-of snapshot reference (v12)

    /// The immutable `final` snapshot object this settlement committed with, or
    /// nil when the row predates snapshot capture. The value is never backfilled,
    /// so an absent reference is reported as absent rather than synthesized.
    public func settleInputSnapshotObjectID(settlementID: String) throws -> String? {
        let stmt = try prepare("SELECT input_snapshot_object_id FROM settlements WHERE settlement_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }
}
