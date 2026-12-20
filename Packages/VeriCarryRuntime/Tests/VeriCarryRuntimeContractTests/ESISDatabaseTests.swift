import Dispatch
import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Core ESIS database semantics: open/close, symlink and read-only rules,
/// SQLite failure-code preservation, bind failure, corrupt-file fail-closed,
/// init-time lock contention and diagnostic spelling. Schema migrations live in
/// ESISDatabaseMigrationTests, graph authority in ESISGraphAuthorityTests,
/// answer reuse in ESISAnswerReuseTests, root/dependency semantics in
/// ESISRootDependencyTests, and turn/topic/demand rules in ESISTurnAndTopicTests.
final class ESISDatabaseTests: ESISDatabaseTestCase {

    func testOpenResolvesParentSymlinkAliasButStillRejectsSymlinkedLeaf() throws {
        let fm = FileManager.default
        let realParent = fm.temporaryDirectory
            .appendingPathComponent("vericarry-db-parent-\(UUID().uuidString)", isDirectory: true)
        let aliasParent = fm.temporaryDirectory
            .appendingPathComponent("vericarry-db-parent-alias-\(UUID().uuidString)", isDirectory: true)
        let databaseURL = aliasParent.appendingPathComponent("store.sqlite3")
        let targetURL = realParent.appendingPathComponent("target.sqlite3")
        let leafAlias = aliasParent.appendingPathComponent("leaf.sqlite3")
        defer {
            cleanup(databaseURL)
            cleanup(targetURL)
            cleanup(leafAlias)
            try? fm.removeItem(at: aliasParent)
            try? fm.removeItem(at: realParent)
        }

        try fm.createDirectory(at: realParent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: aliasParent, withDestinationURL: realParent)

        let database = try ESISDatabase(url: databaseURL)
        try database.runMigrations()
        database.close()
        XCTAssertTrue(fm.fileExists(atPath: databaseURL.path),
                      "a parent alias must resolve to its real directory")

        let target = try ESISDatabase(url: targetURL)
        target.close()
        try fm.createSymbolicLink(at: leafAlias, withDestinationURL: targetURL)
        XCTAssertThrowsError(
            try ESISDatabase(url: leafAlias, createIfNeeded: false),
            "NOFOLLOW must still reject a symlink at the database leaf")
        XCTAssertTrue(fm.fileExists(atPath: targetURL.path),
                      "the symlink target must remain directly openable")
    }

    func testOpenRefusesSymlinkedDatabaseLeafWithoutTouchingTarget() throws {
        let target = tempURL("symlink-target")
        let alias = target.deletingLastPathComponent()
            .appendingPathComponent("symlink-alias.sqlite3")
        defer {
            cleanup(alias)
            cleanup(target)
        }

        do {
            let database = try ESISDatabase(url: target)
            try database.runMigrations()
        }
        try FileManager.default.createSymbolicLink(
            at: alias, withDestinationURL: target)

        XCTAssertThrowsError(
            try ESISDatabase(url: alias, createIfNeeded: false)
        ) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .cannotOpen = databaseError else {
                return XCTFail("expected symlinked database open to fail closed, got \(error)")
            }
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: alias.path))
        do {
            let direct = try ESISDatabase(url: target, createIfNeeded: false)
            XCTAssertTrue(try direct.integrityCheck())
        }
    }

    func testCloseIsIdempotentAcrossConcurrentCallsAndDeinit() throws {
        let url = tempURL("close-once")
        do {
            let db = try ESISDatabase(url: url)
            try db.runMigrations()
            DispatchQueue.concurrentPerform(iterations: 16) { _ in
                db.close()
            }
            db.close()
        }

        // The prior instance has deinitialized after the concurrent explicit
        // closes. Reopening must recover the same persisted database cleanly.
        let reopened = try ESISDatabase(url: url, createIfNeeded: false)
        defer { reopened.close(); cleanup(url) }
        try reopened.runMigrations()
        XCTAssertTrue(try reopened.integrityCheck())
    }

    func testUnknownExecutionLifecycleIsRejectedByWriterAndDatabaseTrigger() throws {
        let (url, db) = try open("invalid-lifecycle")
        defer { db.close(); cleanup(url) }

        XCTAssertThrowsError(try db.recordExecutionState(
            id: "bad-api", parentID: nil, modelIdentity: "m",
            position: 1, continuationID: "C", anchor: "a",
            lifecycle: "quarantined", createdAt: Date()
        )) { error in
            XCTAssertEqual(error as? ESISDatabase.DatabaseError,
                           .invalidExecutionLifecycle("quarantined"))
        }

        XCTAssertThrowsError(try rawExec(url, """
            INSERT INTO execution_states(
                state_id, model_identity, position, continuation_id, anchor,
                lifecycle, created_at, next_input, prefix_json, checkpoint_ids_json,
                idempotency_key, graph_managed
            ) VALUES ('bad-sql','m',1,'C','a','quarantined','2026-11-17T00:00:00.000Z',
                      '', '[]', '[]', NULL, 1);
            """))
        XCTAssertEqual(try db.count("execution_states"), 0)
    }
    func testStatementFailurePreservesPrimaryAndExtendedSQLiteCodes() throws {
        let url = tempURL("statement-error")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()

        try rawExec(url, """
        CREATE TRIGGER reject_execution_state_insert
        BEFORE INSERT ON execution_states
        BEGIN
            SELECT RAISE(ABORT, 'forced statement failure');
        END;
        """)

        XCTAssertThrowsError(
            try db.recordExecutionState(
                id: "forced-failure", parentID: nil, modelIdentity: "test-model",
                position: 0, continuationID: "C-1", anchor: "a",
                lifecycle: "active", createdAt: Date())
        ) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .executionFailure(let primary, let extended, _) = databaseError else {
                return XCTFail("expected preserved SQLite execution failure, got \(error)")
            }
            XCTAssertEqual(primary, SQLITE_CONSTRAINT)
            // SQLITE_CONSTRAINT_TRIGGER is not exported by every system SQLite module map.
            XCTAssertEqual(extended, SQLITE_CONSTRAINT | (7 << 8))
        }
        XCTAssertEqual(try db.count("execution_states"), 0)
    }

    func testTransactionPreservesOriginalFailureWhenTriggerAlreadyRolledBack() throws {
        let (url, db) = try open("automatic-rollback")
        defer { db.close(); cleanup(url) }

        try rawExec(url, """
        CREATE TRIGGER rollback_execution_state_insert
        BEFORE INSERT ON execution_states
        BEGIN
            SELECT RAISE(ROLLBACK, 'forced automatic rollback');
        END;
        """)

        XCTAssertThrowsError(try db.transaction {
            try db.recordExecutionState(
                id: "automatic-rollback-state", parentID: nil,
                modelIdentity: "test-model", position: 1,
                continuationID: "C-auto-rollback", anchor: "a",
                lifecycle: "active", createdAt: Date())
        }) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .executionFailure(let primary, let extended, let message) = databaseError
            else {
                return XCTFail("expected the original trigger failure, got: \(error)")
            }
            XCTAssertEqual(primary, SQLITE_CONSTRAINT)
            XCTAssertEqual(extended, SQLITE_CONSTRAINT | (7 << 8))
            XCTAssertTrue(message.contains("forced automatic rollback"), message)
        }
        XCTAssertEqual(try db.count("execution_states"), 0,
                       "RAISE(ROLLBACK) must leave no partial state")
    }

    func testRollbackFailureIsReportedAndConnectionIsRetired() throws {
        let (url, db) = try open("rollback-failure")
        defer { db.close(); cleanup(url) }
        db.beforeRollbackForTesting = { handle in
            XCTAssertEqual(
                sqlite3_set_authorizer(handle, esisDenyRollbackForTesting, nil),
                SQLITE_OK)
        }

        XCTAssertThrowsError(try db.transaction {
            try db.recordExecutionState(
                id: "uncommitted-rollback-state", parentID: nil,
                modelIdentity: "test-model", position: 1,
                continuationID: "C-rollback-failure", anchor: "a",
                lifecycle: "active", createdAt: Date())
            throw NSError(
                domain: "ESISDatabaseTests", code: 91,
                userInfo: [NSLocalizedDescriptionKey: "original transaction body failure"])
        }) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .executionFailure(let primary, let extended, let message) = databaseError
            else {
                return XCTFail("expected the rollback failure with the original error, got: \(error)")
            }
            XCTAssertEqual(primary, SQLITE_AUTH)
            XCTAssertEqual(extended, SQLITE_AUTH)
            XCTAssertTrue(message.contains("ROLLBACK failed"), message)
            XCTAssertTrue(message.contains("original transaction body failure"), message)
        }

        db.beforeRollbackForTesting = nil
        XCTAssertThrowsError(try db.recordExecutionState(
            id: "must-not-write-after-rollback-failure", parentID: nil,
            modelIdentity: "test-model", position: 2,
            continuationID: "C-retired", anchor: "a",
            lifecycle: "active", createdAt: Date())) { error in
            XCTAssertEqual(error as? ESISDatabase.DatabaseError,
                           .sql("database connection is closed"))
        }
        XCTAssertEqual(try rawText(url, "SELECT COUNT(*) FROM execution_states;"), "0",
                       "closing the uncertain connection must discard its open transaction")
    }
    func testIntegrityCheckExecutionFailurePreservesSQLiteCodes() throws {
        let url = tempURL("integrity-execution-failure")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()

        // The schema's SQL and integrity_check result exceed this deliberately
        // tiny value, forcing SQLite to report SQLITE_TOOBIG while executing
        // PRAGMA integrity_check rather than returning a corruption row.
        let previousLimit = db.setSQLiteLenLimitForTesting(1)
        defer { _ = db.setSQLiteLenLimitForTesting(previousLimit) }

        XCTAssertThrowsError(try db.integrityCheck()) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .executionFailure(let primary, let extended, let message) = databaseError
            else {
                return XCTFail("expected a typed integrity-check execution failure, got: \(error)")
            }
            XCTAssertEqual(primary, SQLITE_TOOBIG)
            XCTAssertEqual(extended, SQLITE_TOOBIG)
            XCTAssertFalse(message.isEmpty)
        }
    }

    func testSettlementValidityLookupDistinguishesMissingFromSQLiteFailure() throws {
        let url = tempURL("settlement-validity-lookup")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()

        XCTAssertNil(try db.settlementValidityIfPresent("missing-settlement"))

        // Remove the derived view through a second SQLite connection. The next
        // lookup must preserve the prepare error instead of returning nil.
        try rawExec(url, "DROP VIEW settlement_current_validity;")
        XCTAssertThrowsError(try db.settlementValidityIfPresent("missing-settlement")) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .executionFailure(let primary, _, _) = databaseError else {
                return XCTFail("expected a typed SQLite execution failure, got: \(error)")
            }
            XCTAssertEqual(primary, SQLITE_ERROR)
        }
    }

    func testReadOnlyOpenDoesNotChangeJournalModeOrAllowWrites() throws {
        let url = tempURL("read-only-open")
        defer { cleanup(url) }

        do {
            let writable = try ESISDatabase(url: url)
            try writable.runMigrations()
        }
        try rawExec(url, "PRAGMA journal_mode=DELETE;")
        XCTAssertEqual(try rawText(url, "PRAGMA journal_mode;"), "delete")
        let databaseBytesBeforeReadOnly = try Data(contentsOf: url)

        do {
            let readOnly = try ESISDatabase(
                url: url, createIfNeeded: false, readOnly: true)
            XCTAssertEqual(
                try readOnly.schemaVersion(), ESISDatabase.currentSchemaVersion)
            XCTAssertThrowsError(
                try readOnly.upsertRoot(
                    rootID: "must-not-write", category: "work",
                    displayName: nil, locatorType: "path", status: "present")
            ) { error in
                guard let databaseError = error as? ESISDatabase.DatabaseError,
                      case .executionFailure(let primary, _, _) = databaseError else {
                    return XCTFail("expected a read-only SQLite failure, got: \(error)")
                }
                XCTAssertEqual(primary, SQLITE_READONLY)
            }
        }

        XCTAssertEqual(try rawText(url, "PRAGMA journal_mode;"), "delete")
        XCTAssertEqual(try rawText(url, "SELECT COUNT(*) FROM roots;"), "0")
        XCTAssertEqual(try Data(contentsOf: url), databaseBytesBeforeReadOnly,
                       "read-only diagnostics must not change the database file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + "-wal"))
        // SQLite may leave a transient -shm coordination file even after a
        // journal-mode transition; it is not persisted database content.
    }

    func testObjectVerificationPreservesSQLiteExecutionFailures() throws {
        let url = tempURL("object-verification-execution-failure")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()

        let objectID = try db.writeObject(Data(repeating: 0x41, count: 1_024))
        XCTAssertFalse(try db.verifyObject("missing-object"))

        // Keep the 64-byte object address readable, but make the 1 KiB content
        // row exceed SQLite's length limit when readObject steps its SELECT.
        let previousLimit = db.setSQLiteLenLimitForTesting(256)
        defer { _ = db.setSQLiteLenLimitForTesting(previousLimit) }

        let assertSQLiteTooBig: (Error) -> Void = { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .executionFailure(let primary, let extended, _) = databaseError else {
                return XCTFail("expected a typed SQLite execution failure, got: \(error)")
            }
            XCTAssertEqual(primary, SQLITE_TOOBIG)
            XCTAssertEqual(extended, SQLITE_TOOBIG)
        }

        XCTAssertThrowsError(try db.verifyObject(objectID)) { assertSQLiteTooBig($0) }
        XCTAssertThrowsError(try db.carrierReport(deepVerify: true)) { assertSQLiteTooBig($0) }
    }

    func testBindFailurePreservesSQLiteCodesAndDoesNotCommit() throws {
        let url = tempURL("bind-failure")
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        let previousLimit = db.setSQLiteLenLimitForTesting(64)
        defer {
            _ = db.setSQLiteLenLimitForTesting(previousLimit)
            db.close()
            cleanup(url)
        }
        XCTAssertGreaterThan(previousLimit, 64)

        var captured: Error?
        XCTAssertThrowsError(try db.recordExecutionState(
            id: "bind-failure-state", parentID: nil,
            modelIdentity: String(repeating: "m", count: 256),
            position: 1, continuationID: "C-bind-failure", anchor: "a",
            lifecycle: "active", createdAt: Date()
        )) { captured = $0 }

        guard let databaseError = captured as? ESISDatabase.DatabaseError else {
            XCTFail("expected a typed SQLite execution failure, got: \(String(describing: captured))")
            return
        }
        guard case .executionFailure(let primary, let extended, _) = databaseError else {
            XCTFail("expected executionFailure, got: \(databaseError)")
            return
        }
        XCTAssertEqual(primary, SQLITE_TOOBIG)
        XCTAssertEqual(extended, SQLITE_TOOBIG)
        XCTAssertEqual(
            try db.count("execution_states"), 0,
            "a failed bind must not reach sqlite3_step or commit a row")
    }

    func testCorruptFileFailsClosed() throws {
        let url = tempURL("corrupt")
        try Data("this is definitely not a sqlite database file".utf8).write(to: url)
        defer { cleanup(url) }
        XCTAssertThrowsError(try ESISDatabase(url: url)) { e in
            guard case ESISDatabase.DatabaseError.notADatabase = e as! ESISDatabase.DatabaseError else {
                return XCTFail("expected notADatabase, got \(e)")
            }
        }
    }

    // MARK: - Init-time lock contention is an execution condition, never a corruption diagnostic

    /// Races two real `ESISDatabase` opens on a closed WAL carrier.
    /// The first opener after "all connections closed" performs WAL recovery;
    /// a concurrent opener contends on that recovery and — without a busy
    /// handler — `PRAGMA integrity_check` fails with SQLITE_BUSY. The old
    /// init path misclassified that as `notADatabase` ("integrity_check
    /// failed"), a corruption diagnostic. Lock contention is an execution
    /// condition: every open must either succeed (busy handler waits) or
    /// surface a classified execution failure that preserves the SQLite
    /// result codes — never a code-less corruption verdict.
    func testInitUnderConcurrentReopenNeverMisclassifiesLockContention() throws {
        let url = tempURL("concurrent-reopen")
        defer { cleanup(url) }
        // Seed through the real init path so the file is a genuine WAL
        // carrier, then close every connection.
        do {
            let seed = try ESISDatabase(url: url)
            try seed.runMigrations()
            seed.close()
        }

        let outcomeLock = NSLock()
        var outcomes: [Result<ESISDatabase, Error>] = []
        var misclassifiedRounds = 0

        for round in 0..<40 {
            outcomes.removeAll(keepingCapacity: true)
            let gate = DispatchSemaphore(value: 0)
            let workers = DispatchGroup()
            for _ in 0..<2 {
                workers.enter()
                DispatchQueue.global().async {
                    gate.wait()
                    defer { workers.leave() }
                    do {
                        let db = try ESISDatabase(url: url, createIfNeeded: false)
                        outcomeLock.lock()
                        outcomes.append(.success(db))
                        outcomeLock.unlock()
                    } catch {
                        outcomeLock.lock()
                        outcomes.append(.failure(error))
                        outcomeLock.unlock()
                    }
                }
            }
            gate.signal()
            gate.signal()
            workers.wait()

            for outcome in outcomes {
                switch outcome {
                case .success(let db):
                    db.close()
                case .failure(let error):
                    guard let dbError = error as? ESISDatabase.DatabaseError else {
                        XCTFail("round \(round): unexpected error type: \(error)")
                        return
                    }
                    switch dbError {
                    case .notADatabase(let detail):
                        misclassifiedRounds += 1
                        if misclassifiedRounds == 1 {
                            XCTFail(
                                "round \(round): lock contention misclassified as corruption: \(detail)")
                        }
                    case .executionFailure(let primary, let extended, let message):
                        // Classified execution failure: the primary and
                        // extended SQLite result codes must be preserved.
                        XCTAssertTrue(
                            primary == SQLITE_BUSY || primary == SQLITE_LOCKED,
                            "round \(round): unexpected primary code \(primary) "
                                + "(extended \(extended)): \(message)")
                        XCTAssertNotEqual(
                            extended, 0,
                            "round \(round): extended result code lost: \(message)")
                    default:
                        XCTFail("round \(round): unexpected DatabaseError: \(dbError)")
                        return
                    }
                }
            }
        }
        XCTAssertEqual(
            misclassifiedRounds, 0,
            "\(misclassifiedRounds) of 40 rounds misclassified lock contention as corruption")

        // The carrier is still fully usable afterwards.
        let final = try ESISDatabase(url: url, createIfNeeded: false)
        XCTAssertTrue(try final.integrityCheck())
        final.close()
    }

    /// Captures the ACTUAL SQLite result codes through the real init path:
    /// a rollback-mode database held by an exclusive writer forces the init
    /// `integrity_check` to contend. The busy handler waits (observable as
    /// elapsed time — the wait/retry policy) and the surfaced failure must
    /// carry primary == SQLITE_BUSY with the extended code SQLite actually
    /// reports for this busy-timeout path (SQLITE_BUSY on this platform —
    /// see the assertion comment), never a code-less corruption verdict.
    func testInitBusyFailureCarriesPrimaryAndExtendedResultCodes() throws {
        let url = tempURL("busy-codes")
        defer { cleanup(url) }

        var blocker: OpaquePointer?
        guard sqlite3_open(url.path, &blocker) == SQLITE_OK, let blocker else {
            XCTFail("could not open blocker connection")
            return
        }
        defer {
            sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil)
            sqlite3_close(blocker)
        }
        func blockerExec(_ sql: String) throws {
            var message: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(blocker, sql, nil, nil, &message) == SQLITE_OK else {
                let detail = message.map { String(cString: $0) } ?? "unknown error"
                sqlite3_free(message)
                throw ESISDatabase.DatabaseError.sql(detail)
            }
        }
        try blockerExec("PRAGMA journal_mode = DELETE;")
        try blockerExec("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT);")
        try blockerExec("BEGIN EXCLUSIVE;")
        try blockerExec("INSERT INTO t(v) VALUES('held');")

        let start = Date()
        do {
            _ = try ESISDatabase(url: url, createIfNeeded: false)
            XCTFail("init should have failed while an exclusive writer held the database")
        } catch let error as ESISDatabase.DatabaseError {
            guard case .executionFailure(let primary, let extended, let message) = error else {
                XCTFail("expected a classified execution failure with codes, got \(error)")
                return
            }
            XCTAssertEqual(primary, SQLITE_BUSY, "primary code: \(message)")
            // Ground truth on this platform (system SQLite 3.54.0, probed
            // 2026-11-01 with raw sqlite3 on both the prepare and the step
            // path): a busy-timeout failure reports extended == primary ==
            // SQLITE_BUSY, not SQLITE_BUSY_TIMEOUT (773). The contract is
            // verbatim pass-through of sqlite3_extended_errcode; this pin
            // captures the actually-reported code, so a future SQLite that
            // starts reporting 773 here fails loudly and the capture above
            // must be re-verified.
            XCTAssertEqual(
                extended, SQLITE_BUSY,
                "extended code must match the platform capture (SQLITE_BUSY on "
                    + "this system SQLite), got \(extended) (\(message))")
            // The busy handler actually waited before giving up (the
            // wait/retry policy), instead of failing instantly.
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertGreaterThanOrEqual(
                elapsed, 4.0, "busy handler did not wait (elapsed \(elapsed)s)")
            XCTAssertLessThan(
                elapsed, 15.0, "busy wait exceeded expectations (elapsed \(elapsed)s)")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    // MARK: - Diagnostic spelling

    /// A turn's failure line is the only record left after a preparation error, and
    /// the NSError bridge reduces the enum to a case index. The diagnostic spelling
    /// must still name the statement and the result codes.
    func testDiagnosticKeepsAssociatedValues() {
        XCTAssertEqual(
            ESISDatabase.DatabaseError.sql("no such column: x").diagnostic,
            "sql: no such column: x")
        XCTAssertEqual(
            ESISDatabase.DatabaseError.executionFailure(
                primary: 5, extended: 517, message: "database is locked").diagnostic,
            "executionFailure(5/517): database is locked")
    }
}
