import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// v8 physical carrier: content-addressed objects, append-only identity and
/// dependency history, and the guarantee that every carried IS row points at
/// verified bytes instead of an inline copy.
final class ESISCarrierTests: XCTestCase {

    private final class DatabaseBox: @unchecked Sendable {
        let database: ESISDatabase
        init(_ database: ESISDatabase) { self.database = database }
    }

    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-carrier-\(UUID().uuidString)-\(name).sqlite3")
    }

    private func cleanup(_ url: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    private func makeWorkRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-carrier-work-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Enumerator URLs use the /private/var form; resolve the root so the
        // relative-path prefix check matches.
        return root.resolvingSymlinksInPath()
    }

    private func write(_ text: String, to root: URL, name: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(name))
    }

    private func open(_ name: String) throws -> (URL, ESISDatabase) {
        let url = tempURL(name)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return (url, db)
    }

    private static let contract =
        #"{"schema_version":"vericarry.result-contract/v1","fields":{"content":{"pattern":"^RESULT=(.+)$","capture_group":1,"type":"string","normalize":"trim","nonempty":true}},"constraints":[{"kind":"equals_binding","field":"content","binding":"next_input"}]}"#

    @discardableResult
    private func mkSettlement(_ db: ESISDatabase, stateID: String, value: String) throws -> String {
        try db.recordExecutionState(id: stateID, parentID: nil, modelIdentity: "m",
                                    position: 1, continuationID: "C", anchor: "a",
                                    lifecycle: "active", createdAt: Date())
        let settled = try SettlementAuthority.authorize(
            generatedText: "RESULT=\(value)", contractJSON: Data(Self.contract.utf8),
            verifiedBindings: ["next_input": .string(value)])
        return try db.recordNativeSettlement(settled, stateID: stateID)
    }

    func testCarrierTablesRejectUpdateAndDelete() throws {
        let (url, db) = try open("append-only")
        defer { db.close(); cleanup(url) }

        let id = try db.writeObject(Data("immutable".utf8))
        try db.appendIndexEntry(identity: "x", objectID: id)
        try db.appendDependency(dependencyID: "d", contentAddress: id, reason: "r")
        XCTAssertThrowsError(try rawExec(url, "UPDATE is_objects SET byte_size=0 WHERE object_id='\(id)';"))
        XCTAssertThrowsError(try rawExec(url, "DELETE FROM is_objects WHERE object_id='\(id)';"))
        XCTAssertThrowsError(try rawExec(url, "DELETE FROM is_index_entries;"))
        XCTAssertThrowsError(try rawExec(url, "UPDATE is_dependency_entries SET reason='x';"))
        XCTAssertEqual(try db.count("is_objects"), 1)
    }

    /// The test above uses a raw connection, so it only proves the triggers.
    /// A DROP makes SQLite authorize the DROP and an implicit DELETE of the
    /// table; the authorizer must deny it on the product connection.
    func testCarrierTablesRejectDropOnTheProductConnection() throws {
        let (url, db) = try open("drop-denied")
        defer { db.close(); cleanup(url) }
        for table in ["is_objects", "topic_chains"] {
            XCTAssertThrowsError(try db.rawExec("DROP TABLE \(table);"))
            XCTAssertEqual(try db.count(table), 0, "\(table) must survive")
        }
    }

    private func rawExec(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            sqlite3_close(handle)
            throw ESISDatabase.DatabaseError.cannotOpen(url.path)
        }
        defer { sqlite3_close(handle) }
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(message)
            throw ESISDatabase.DatabaseError.sql(detail)
        }
    }

    /// Read one column, one row. `space_turns` and `chat_turn_ledger.source_time` are both
    /// ownership ledgers; production only writes them; to see results, query the DB here.
    private func firstValue(_ url: URL, _ sql: String) throws -> String? {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            sqlite3_close(handle)
            throw ESISDatabase.DatabaseError.cannotOpen(url.path)
        }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            throw ESISDatabase.DatabaseError.sql("prepare 失败：\(sql)")
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private func rawText(_ url: URL, _ sql: String) throws -> String {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            sqlite3_close(handle)
            throw ESISDatabase.DatabaseError.cannotOpen(url.path)
        }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ESISDatabase.DatabaseError.sql(sql)
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return "" }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
    }

    // MARK: - Objects

    func testObjectStoreIsContentAddressedAndVerified() throws {
        let (url, db) = try open("objects")
        defer { db.close(); cleanup(url) }

        let data = Data("hello carrier".utf8)
        let id = try db.writeObject(data)
        XCTAssertEqual(id, NativeSHA256.hexDigest(data))
        XCTAssertEqual(try db.writeObject(data), id, "identical bytes must dedup")

        XCTAssertEqual(try db.readObject(id), data)
        let row = try db.objectRow(id)
        XCTAssertEqual(row?.objectID, id)
        XCTAssertEqual(row?.byteSize, data.count)
        XCTAssertEqual(row?.content, data)
        XCTAssertEqual(row?.createdOrder, 1)

        let report = try db.carrierReport(deepVerify: true)
        XCTAssertEqual(report.schemaVersion, ESISDatabase.currentSchemaVersion)
        XCTAssertEqual(report.objectCount, 1)
        XCTAssertEqual(report.objectBytes, Int64(data.count))
        XCTAssertEqual(report.corruptObjects, 0)
        XCTAssertEqual(report.deepVerified, true)
    }

    func testCorruptObjectFailsClosedAndIsReported() throws {
        let (url, db) = try open("corrupt")
        defer { db.close(); cleanup(url) }

        let id = try db.writeObject(Data("hello".utf8))
        // The carrier rejects UPDATE at the SQL layer; drop the guard to
        // simulate out-of-band corruption (bit rot) and prove reads still fail
        // closed. Same length, different bytes: the CHECK constraints also pass.
        try rawExec(url, """
        DROP TRIGGER is_objects_append_only_update;
        UPDATE is_objects SET content=CAST('HELLO' AS BLOB) WHERE object_id='\(id)';
        """)

        XCTAssertThrowsError(try db.readObject(id))
        XCTAssertEqual(try db.carrierReport().corruptObjects, 0,
                       "cheap report does not re-hash bytes")
        XCTAssertEqual(try db.carrierReport(deepVerify: true).corruptObjects, 1)
    }

    // MARK: - Work-root content settlement

    func testSettleWorkRootCarriesContentAndDeduplicates() throws {
        let (url, db) = try open("settle")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("alpha", to: root, name: "a.md")
        try write("alpha", to: root, name: "b.md")
        try write("beta", to: root, name: "c.md")

        let first = try db.settleWorkRootContents(rootID: "work", rootURL: root)
        XCTAssertEqual(first.scanned, 3)
        XCTAssertEqual(first.settled, 3)
        XCTAssertEqual(first.changed, 0, "first settlement has no prior version")
        XCTAssertEqual(first.objectsCreated, 2, "identical bytes stored once")
        XCTAssertEqual(first.deduplicated, 1)
        XCTAssertEqual(first.bytesAddressed, 14)

        let report = try db.carrierReport(deepVerify: true)
        XCTAssertEqual(report.unaddressedFileContents, 0)
        XCTAssertEqual(report.inlineLegacyPayloads, 0)
        XCTAssertEqual(report.danglingReferences, 0)
        XCTAssertEqual(report.corruptObjects, 0)

        let a = try XCTUnwrap(db.resolveIndexIdentity("file:work/a.md"))
        let b = try XCTUnwrap(db.resolveIndexIdentity("file:work/b.md"))
        XCTAssertEqual(a.objectID, b.objectID, "dedup keeps one content address")
        XCTAssertEqual(String(data: try db.readObject(a.objectID), encoding: .utf8), "alpha")

        let hits = try db.searchSettledContent(query: "alpha")
        XCTAssertEqual(Set(hits.map { $0.relativePath }), ["a.md", "b.md"])

        let second = try db.settleWorkRootContents(rootID: "work", rootURL: root)
        XCTAssertEqual(second.reused, 3)
        XCTAssertEqual(second.settled, 0)
        XCTAssertEqual(second.objectsCreated, 0)
        XCTAssertEqual(try db.carrierReport().indexEntries, 3,
                       "unchanged rescan appends nothing new")
    }

    func testChangedAndRemovedFilesInvalidateAndAppendHistory() throws {
        let (url, db) = try open("changes")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("keep", to: root, name: "keep.md")
        try write("v1", to: root, name: "change.md")
        try write("gone", to: root, name: "gone.md")
        let settle = try db.settleWorkRootContents(rootID: "work", rootURL: root)
        XCTAssertEqual(settle.settled, 3)

        let sChange = try mkSettlement(db, stateID: "S-CHANGE", value: "c")
        let sGone = try mkSettlement(db, stateID: "S-GONE", value: "g")
        try db.linkSettlementToExternalFile(settlementID: sChange, binding: "content",
                                            rootID: "work", relativePath: "change.md")
        try db.linkSettlementToExternalFile(settlementID: sGone, binding: "content",
                                            rootID: "work", relativePath: "gone.md")
        XCTAssertEqual(try db.currentDependency(
            try db.externalSourceDependencyID(
                rootID: "work", relativePath: "change.md"))?.reason,
            "content-settle",
            "the legacy binding rides the file's stable identity")

        let oldAddress = try XCTUnwrap(db.resolveIndexIdentity("file:work/change.md")).objectID
        try write("v2", to: root, name: "change.md")
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone.md"))

        let update = try db.settleWorkRootContents(rootID: "work", rootURL: root)
        XCTAssertEqual(update.removed, 0,
                       "absence from the enumeration is not an observed removal")
        XCTAssertEqual(update.changed, 1)
        XCTAssertEqual(update.invalidatedSettlements, 1,
                       "only the changed file's dependents flip; the vanished file's binding stays")
        XCTAssertEqual(try db.settlementValidity(sChange), "invalid")
        XCTAssertEqual(try db.settlementValidity(sGone), "valid",
                       "unavailability is resolved at read time, not at reconcile time")

        let newAddress = try XCTUnwrap(db.resolveIndexIdentity("file:work/change.md")).objectID
        XCTAssertNotEqual(newAddress, oldAddress)
        XCTAssertEqual(String(data: try db.readObject(newAddress), encoding: .utf8), "v2")
        XCTAssertEqual(String(data: try db.readObject(oldAddress), encoding: .utf8), "v1",
                       "write-once history keeps the superseded bytes addressable")

        let changeDependency = try db.externalSourceDependencyID(
            rootID: "work", relativePath: "change.md")
        let history = try db.dependencyHistory(changeDependency)
        XCTAssertEqual(history.map { $0.reason }, ["content-settle", "content-update"])
        XCTAssertEqual(history.map { $0.revision }, [1, 2])

        let files = try db.listExternalFiles(rootID: "work")
        XCTAssertEqual(Set(files.map { $0.relativePath }), ["keep.md", "change.md", "gone.md"])
        XCTAssertEqual(files.first { $0.relativePath == "gone.md" }?.status, "present",
                       "the vanished file keeps its locator projection")
        XCTAssertEqual(
            try db.count("file_contents"), 3,
            "removed content is kept: a vanished source is unreachable, not gone")

        let report = try db.carrierReport(deepVerify: true)
        XCTAssertEqual(report.unaddressedFileContents, 0)
        XCTAssertEqual(report.danglingReferences, 0)
        XCTAssertEqual(report.inlineLegacyPayloads, 0)
    }

    // MARK: - Chat and settlement payloads

    func testChatMessagesAreContentAddressed() throws {
        let (url, db) = try open("chat")
        defer { db.close(); cleanup(url) }

        try db.appendChatMessage(sessionID: "s", role: "user", content: "same",
                                 model: nil, createdAt: Date())
        try db.appendChatMessage(sessionID: "s", role: "assistant", content: "same",
                                 model: "m", createdAt: Date())

        let rows = try db.listChatMessages(sessionID: "s")
        XCTAssertEqual(rows.map { $0.content }, ["same", "same"])
        XCTAssertEqual(rows.map { $0.role }, ["user", "assistant"])

        let report = try db.carrierReport()
        XCTAssertEqual(report.objectCount, 1, "identical chat text dedups")
        XCTAssertEqual(report.unaddressedChatMessages, 0)
        XCTAssertEqual(report.inlineLegacyPayloads, 0)

        let first = try XCTUnwrap(db.resolveIndexIdentity("chat:s/1"))
        let second = try XCTUnwrap(db.resolveIndexIdentity("chat:s/2"))
        XCTAssertEqual(first.objectID, second.objectID)
    }

    func testSettlementPayloadsAndDependencyLedger() throws {
        let (url, db) = try open("settlements")
        defer { db.close(); cleanup(url) }

        let sa = try mkSettlement(db, stateID: "S-A", value: "a")
        let sb = try mkSettlement(db, stateID: "S-B", value: "b")
        let receipts = try db.readSettlementReceipts()
        XCTAssertEqual(receipts.count, 2)
        XCTAssertTrue(receipts.allSatisfy { !$0.payload.isEmpty })

        let payloadAddress = try XCTUnwrap(
            db.resolveIndexIdentity("settlement:\(sa)")).objectID
        try db.addDependency(fromSettlement: sb, toSettlement: sa)
        let dependency = try XCTUnwrap(
            db.currentDependency("settlement:\(sb) -> settlement:\(sa)"))
        XCTAssertEqual(dependency.contentAddress, payloadAddress)
        XCTAssertEqual(dependency.reason, "depends")
        XCTAssertEqual(dependency.revision, 1)

        let report = try db.carrierReport(deepVerify: true)
        XCTAssertEqual(report.unaddressedSettlements, 0)
        XCTAssertEqual(report.danglingReferences, 0)
        XCTAssertEqual(report.corruptObjects, 0)
    }

    // MARK: - Upgrade from a pre-carrier (v7) database

    // MARK: - Demand results

    func testDemandCacheDoesNotReuseAStalePhysicalLocatorResult() throws {
        let url = tempURL("stale-physical-cache")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-stale-physical-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            cleanup(url)
        }
        try Data("needle is initially here".utf8).write(
            to: root.appendingPathComponent("source.md"))
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(rootID: "stale-cache-root", rootURL: root, carryText: false)
        let first = try db.executeInformationDemand(
            query: "needle", rootID: "stale-cache-root", limit: 10)
        XCTAssertEqual(first.hits.count, 1)
        XCTAssertFalse(first.reused)

        // Change physical bytes without advancing the settled root revision.
        try Data("different content".utf8).write(
            to: root.appendingPathComponent("source.md"))
        XCTAssertThrowsError(
            try db.executeInformationDemand(
                query: "needle", rootID: "stale-cache-root", limit: 10),
            "a stale physical source must fail closed before publishing a new retrieval")
        XCTAssertEqual(
            try db.count("retrieval_settlements"), 1,
            "the stale demand must not append or replace a retrieval settlement")
    }

    func testDemandResultIsCarriedAndReused() throws {
        let (url, db) = try open("demand")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("needle body", to: root, name: "doc.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root)

        let first = try db.executeInformationDemand(query: "needle", rootID: "work")
        XCTAssertFalse(first.reused)
        XCTAssertEqual(first.hits.count, 1)
        XCTAssertEqual(first.status, "settled")

        let second = try db.executeInformationDemand(query: "needle", rootID: "work")
        XCTAssertTrue(second.reused)
        XCTAssertEqual(second.demandID, first.demandID)
        XCTAssertEqual(second.resultSHA256, first.resultSHA256)
        XCTAssertEqual(second.hits, first.hits)

        let entry = try XCTUnwrap(db.resolveIndexIdentity("demand:\(first.demandID)"))
        let resultData = try db.readObject(entry.objectID)
        XCTAssertEqual(NativeSHA256.hexDigest(resultData), first.resultSHA256)
        // Candidates do not write dependency rows: one demand's canonical input is the root's
        // whole file list (~700 measured); as edges, 99% of 184k rows would be candidate lists.
        XCTAssertNil(
            try db.currentDependency("demand:\(first.demandID) -> file:work/doc.md"))

        let report = try db.carrierReport(deepVerify: true)
        XCTAssertEqual(report.unaddressedRetrievalResults, 0)
        XCTAssertEqual(report.inlineLegacyPayloads, 0)

        try write("different body", to: root, name: "doc.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root)
        XCTAssertEqual(try rawText(url,
            "SELECT status FROM retrieval_settlements WHERE demand_id='\(first.demandID)';"),
            "invalidated")

        let third = try db.executeInformationDemand(query: "needle", rootID: "work")
        XCTAssertNotEqual(third.demandID, first.demandID)
        XCTAssertFalse(third.reused, "a changed input digest forces a new demand")
    }

    // MARK: - Read-back and reconciliation

    func testRegisteredRootPathAndScanEvidenceSurviveSettlement() throws {
        let (url, db) = try open("root-evidence")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("evidence", to: root, name: "a.md")
        try db.upsertRoot(rootID: "work", category: "work",
                          displayName: root.path, locatorType: "path", status: "present")
        try db.settleWorkRootContents(rootID: "work", rootURL: root)

        let row = try XCTUnwrap(db.listRoots(category: "work").first)
        XCTAssertEqual(row.displayName, root.path,
                       "settlement must not erase the registered locator")
        XCTAssertEqual(row.status, "present")
        XCTAssertFalse(try rawText(url,
            "SELECT last_scanned_at FROM roots WHERE root_id='work';").isEmpty)
        XCTAssertFalse(try rawText(url,
            "SELECT modified_at FROM external_files WHERE root_id='work' AND relative_path='a.md';").isEmpty,
            "source version evidence is recorded")
    }

    func testReconcileSkipsFreshRootsAndDetectsChanges() throws {
        let (url, db) = try open("reconcile")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("one", to: root, name: "a.md")
        try db.upsertRoot(rootID: "work", category: "work",
                          displayName: root.path, locatorType: "path", status: "present")
        try db.settleWorkRootContents(rootID: "work", rootURL: root)

        let fresh = try db.reconcileRegisteredRoots(minAgeSeconds: 600)
        XCTAssertEqual(fresh.freshRoots, 1)
        XCTAssertEqual(fresh.settledRoots, 0)

        try write("two", to: root, name: "a.md")
        let forced = try db.reconcileRegisteredRoots()
        XCTAssertEqual(forced.settledRoots, 1)
        XCTAssertEqual(forced.changed, 1)
        XCTAssertEqual(forced.scanned, 1)
    }

    func testReconcileConvertsCarriedRowsToIndexOnly() throws {
        let (url, db) = try open("reconcile-index-only")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("needle bytes", to: root, name: "a.md")
        try db.upsertRoot(rootID: "work", category: "work",
                          displayName: root.path, locatorType: "path", status: "present")
        let carried = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: true)
        XCTAssertGreaterThan(carried.bytesAddressed, 0)

        let report = try db.reconcileRegisteredRoots()
        XCTAssertEqual(report.settledRoots, 1)
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM file_contents WHERE object_id IS NOT NULL;"), "0",
            "reconcile settles index-only by default and drops the copied bytes")

        // The locator still answers: the digest is re-verified on every read.
        let hits = try db.searchSettledContent(query: "needle", rootID: "work")
        XCTAssertEqual(hits.map { $0.relativePath }, ["a.md"])
        XCTAssertEqual(try db.carrierReport().unaddressedFileContents, 0,
                       "index-only rows are addressed by their metadata record")
    }

    func testReconcileMarksMissingRootWithoutClearingContent() throws {
        let (url, db) = try open("missing-root")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("keep me", to: root, name: "a.md")
        try db.upsertRoot(rootID: "work", category: "work",
                          displayName: root.path, locatorType: "path", status: "present")
        try db.settleWorkRootContents(rootID: "work", rootURL: root)

        try FileManager.default.removeItem(at: root)
        let report = try db.reconcileRegisteredRoots()
        XCTAssertEqual(report.missingRoots, 1)
        XCTAssertEqual(report.settledRoots, 0)
        XCTAssertEqual(try db.listRoots(category: "work").first?.status, "present",
                       "unavailability is per-call; the registered root keeps its projection")

        // An unmounted root must not read as mass deletion: carried bytes stay.
        XCTAssertEqual(try db.carriedFileContent(rootID: "work", relativePath: "a.md")?
                        .content, Data("keep me".utf8))
        XCTAssertEqual(try db.count("file_contents"), 1)
    }

    func testSettlementReceiptReturnsVerifiedPayloadAndDependencies() throws {
        let (url, db) = try open("receipt")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("source body", to: root, name: "src.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root)

        let settlementID = try mkSettlement(db, stateID: "S-1", value: "answer")
        try db.linkSettlementToExternalFile(
            settlementID: settlementID, binding: "source",
            rootID: "work", relativePath: "src.md")

        let receipt = try XCTUnwrap(db.settlementReceipt(settlementID))
        let payloadJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: receipt.payload) as? [String: Any])
        XCTAssertEqual(payloadJSON["content"] as? String, "answer")
        XCTAssertEqual(receipt.payloadSHA256, NativeSHA256.hexDigest(receipt.payload))
        XCTAssertNotNil(receipt.payloadObjectID)
        XCTAssertEqual(receipt.validity, "valid")
        XCTAssertEqual(receipt.stateID, "S-1")
        XCTAssertEqual(receipt.bindings["source"], "source")
        let dependency = try XCTUnwrap(receipt.dependencies.first)
        XCTAssertEqual(dependency.dependencyID,
                       try db.externalSourceDependencyID(rootID: "work", relativePath: "src.md"),
                       "the receipt reports the file's stable dependency identity")
        XCTAssertEqual(dependency.revision, 1)

        XCTAssertNil(try db.settlementReceipt("no-such-settlement"))
    }

    func testSettlementReceiptFailsClosedWhenPayloadObjectIsCorrupt() throws {
        let (url, db) = try open("receipt-corrupt")
        defer { db.close(); cleanup(url) }

        let settlementID = try mkSettlement(db, stateID: "S-1", value: "answer")
        let receipt = try XCTUnwrap(db.settlementReceipt(settlementID))
        let objectID = try XCTUnwrap(receipt.payloadObjectID)
        // Same length as the stored payload so the CHECK constraints still pass
        // and only the address check can catch the tampering.
        let tamper = String(repeating: "X", count: receipt.payload.count)
        try rawExec(url, """
        DROP TRIGGER is_objects_append_only_update;
        UPDATE is_objects SET content=CAST('\(tamper)' AS BLOB) WHERE object_id='\(objectID)';
        """)
        XCTAssertThrowsError(try db.settlementReceipt(settlementID),
                             "a receipt must not carry bytes that fail hash verification")
        XCTAssertFalse(try db.verifyObject(objectID))
    }

    func testCarriedFileContentReadsBackAndVerifies() throws {
        let (url, db) = try open("file-readback")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("read me", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root)

        let content = try XCTUnwrap(
            db.carriedFileContent(rootID: "work", relativePath: "a.md"))
        XCTAssertEqual(String(data: content.content, encoding: .utf8), "read me")
        XCTAssertEqual(content.contentSHA256, NativeSHA256.hexDigest(content.content))
        XCTAssertEqual(content.status, "present")
        XCTAssertTrue(try db.verifyObject(try XCTUnwrap(content.objectID)))
        XCTAssertNil(try db.carriedFileContent(rootID: "work", relativePath: "missing.md"))
    }

    // MARK: - Goal step 4 / injection (a): dependency change is a LOCAL closure

    /// Append bytes to file A, re-settle, and prove the invalidation closure is
    /// exactly A's dependents: A's dependency revision for `file:<root>/A`
    /// increments (append-only history), only A-linked settlements flip to
    /// invalid, and the unchanged sibling B keeps revision 1, the same content
    /// address and the same verified settled bytes. The changed settlement is
    /// then refused (not reused) by the IS read paths.
    func testAppendToDependencyFileIncrementsRevisionAndLeavesUnchangedSiblingIntact() throws {
        let (url, db) = try open("append-sibling")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("A-v1", to: root, name: "A")
        try write("B-stable", to: root, name: "B")
        try db.upsertRoot(rootID: "workA", category: "work",
                          displayName: root.path, locatorType: "path", status: "present")
        _ = try db.settleWorkRootContents(rootID: "workA", rootURL: root)

        let sA = try mkSettlement(db, stateID: "S-APP-A", value: "a")
        let sB = try mkSettlement(db, stateID: "S-APP-B", value: "b")
        try db.linkSettlementToExternalFile(settlementID: sA, binding: "content",
                                            rootID: "workA", relativePath: "A")
        try db.linkSettlementToExternalFile(settlementID: sB, binding: "content",
                                            rootID: "workA", relativePath: "B")

        let depA = try db.externalSourceDependencyID(rootID: "workA", relativePath: "A")
        let depB = try db.externalSourceDependencyID(rootID: "workA", relativePath: "B")
        let identityA = "file:workA/A", identityB = "file:workA/B"
        XCTAssertEqual(try db.dependencyHistory(depA).map { $0.revision }, [1])
        XCTAssertEqual(try db.dependencyHistory(depA).first?.reason, "content-settle")
        let bHistoryBefore = try db.dependencyHistory(depB)
        XCTAssertEqual(bHistoryBefore.map { $0.revision }, [1])
        let bObjectBefore = try XCTUnwrap(db.resolveIndexIdentity(identityB)).objectID
        let oldAAddress = try XCTUnwrap(db.resolveIndexIdentity(identityA)).objectID

        // Dependency change: append bytes to A only.
        let aURL = root.appendingPathComponent("A")
        var appended = try Data(contentsOf: aURL)
        appended.append(Data("-appended".utf8))
        try appended.write(to: aURL)

        let update = try db.settleWorkRootContents(rootID: "workA", rootURL: root)
        XCTAssertEqual(update.changed, 1, "only A re-settled")
        XCTAssertEqual(update.reused, 1, "unchanged B is reused, never re-settled")
        XCTAssertEqual(update.invalidatedSettlements, 1,
                       "invalidation closure reports exactly the affected settlement")
        XCTAssertEqual(try db.settlementValidity(sA), "invalid")
        XCTAssertEqual(try db.settlementValidity(sB), "valid",
                       "B's settlement survives: the closure does not leak")

        // A: append-only history, revision incremented.
        let aHistory = try db.dependencyHistory(depA)
        XCTAssertEqual(aHistory.map { $0.revision }, [1, 2])
        XCTAssertEqual(aHistory.map { $0.reason }, ["content-settle", "content-update"])
        let newAAddress = try XCTUnwrap(db.resolveIndexIdentity(identityA)).objectID
        XCTAssertNotEqual(newAAddress, oldAAddress)

        // B: untouched dependency revision AND untouched settled content.
        XCTAssertEqual(try db.dependencyHistory(depB), bHistoryBefore,
                       "B's ledger row is byte-for-byte unchanged")
        XCTAssertEqual(try XCTUnwrap(db.resolveIndexIdentity(identityB)).objectID, bObjectBefore)
        let carriedB = try XCTUnwrap(
            db.carriedFileContent(rootID: "workA", relativePath: "B"))
        XCTAssertEqual(carriedB.content, Data("B-stable".utf8))
        XCTAssertEqual(carriedB.contentSHA256, NativeSHA256.hexDigest(carriedB.content))
        XCTAssertTrue(try db.verifyObject(bObjectBefore))

        // The stale result is refused, not reused: the retrieval settlement
        // citing the old A revision is invalidated and the demand re-executes.
        XCTAssertEqual(try rawText(url, """
        SELECT status FROM retrieval_settlements;
        """), "", "no retrieval settlement exists before any demand")
        let demand1 = try db.executeInformationDemand(query: "A-v1", rootID: "workA")
        XCTAssertEqual(demand1.hits.count, 1)
        XCTAssertEqual(try rawText(url, """
        SELECT status FROM retrieval_settlements WHERE demand_id='\(demand1.demandID)';
        """), "valid")

        // Re-settle with A unchanged again: no new revision, nothing invalidated;
        // the settled demand result is still reusable (valid revision).
        let repeat1 = try db.settleWorkRootContents(rootID: "workA", rootURL: root)
        XCTAssertEqual(repeat1.changed, 0)
        XCTAssertEqual(repeat1.invalidatedSettlements, 0)
        let demand2 = try db.executeInformationDemand(query: "A-v1", rootID: "workA")
        XCTAssertTrue(demand2.reused,
                      "a current-revision settlement is reused exactly once more")

        // Now change A again: the demand's dependency revision goes stale and
        // the retrieval settlement is invalidated, so the old result must NOT
        // be served as valid.
        try write("A-v3", to: root, name: "A")
        _ = try db.settleWorkRootContents(rootID: "workA", rootURL: root)
        XCTAssertEqual(try rawText(url, """
        SELECT status FROM retrieval_settlements WHERE demand_id='\(demand1.demandID)';
        """), "invalidated")
        let demand3 = try db.executeInformationDemand(query: "A-v1", rootID: "workA")
        XCTAssertFalse(demand3.reused,
                       "a stale-settlement result is never reused as valid")
        XCTAssertTrue(demand3.hits.isEmpty,
                      "the stale bytes are not cited as a valid settlement")

        XCTAssertTrue(try db.integrityCheck())
    }

    /// v30: the query column stores only the question's opening (200 chars); the full text
    /// lives in the digest object. Rows on disk get shorter; reads still return the full question.
    func testLongSummaryQueryIsShortenedOnDiskAndRestoredOnRead() throws {
        let (url, db) = try open("v30-query-excerpt")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)

        let longQuery = String(repeating: "合同额与考核管理要逐条核对，", count: 40)
        XCTAssertGreaterThan(longQuery.count, SettlementSummaryPolicy.queryExcerptCharacters)
        let turn = try loop.settleTurn(
            generatedText: "施工组织设计应覆盖关键线路与节点工期。",
            resolution: nil,
            stateID: "S-Q-1",
            parentStateID: nil,
            position: 0,
            modelIdentity: "model-a",
            identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-q",
            summaryQuery: longQuery,
            actions: ["chat.completion"])

        // On disk: 200 chars + a truncation marker.
        XCTAssertEqual(
            try rawText(url, "SELECT LENGTH(query) FROM settlement_summaries;"), "200")
        XCTAssertEqual(
            try rawText(url, "SELECT query_truncated FROM settlement_summaries;"), "1")
        XCTAssertEqual(
            try rawText(url, "SELECT substr(query,1,200) FROM settlement_summaries;"),
            String(longQuery.prefix(SettlementSummaryPolicy.queryExcerptCharacters)))

        // Read back: full text, and both read paths agree.
        let summary = try XCTUnwrap(
            try db.settlementSummary(settlementID: turn.settlementID))
        XCTAssertEqual(summary.query, longQuery)
        XCTAssertTrue(summary.queryTruncated)
        let cited = try db.citableSettlementSummaries(sessionID: "elsewhere")
        XCTAssertEqual(cited.first?.query, longQuery)
    }

    /// v31: one turn's digest writes one digest row + one word set; rewriting the same turn
    /// overwrites rather than adds; turns with a number but no digest are easy to count.
    func testRecordTurnDigestKeepsOneRowPerTurn() throws {
        let (url, db) = try open("turn-digest")
        defer { db.close(); cleanup(url) }

        let sourceTurns = [
            (1, "为什么前台没有输出？", "定位到工具调用死循环。"),
            (2, "第二轮问题", "第二轮回答。"),
            (3, "第三轮问题", "第三轮回答。"),
        ]
        var firstQuestionID: Int64?
        var firstAnswerID: Int64?
        var firstQuestion = ""
        var firstAnswer = ""
        for (turn, question, answer) in sourceTurns {
            let requestID = "t\(turn)"
            let questionID = try db.recordExternalTurn(
                sessionID: "s", provider: "local", requestID: requestID,
                userText: question, model: nil, createdAt: Date())
            let answerID = try db.recordExternalResponse(
                sessionID: "s", provider: "local", requestID: requestID,
                assistantText: answer, model: nil, createdAt: Date())
            try db.recordTurnIndex(
                sessionID: "s", turnIndex: turn, requestID: requestID, at: Date())
            if turn == 1 {
                firstQuestion = question
                firstAnswer = answer
                firstQuestionID = questionID
                firstAnswerID = answerID
            }
        }
        let questionID = try XCTUnwrap(firstQuestionID)
        let answerID = try XCTUnwrap(firstAnswerID)

        let first = try db.recordTurnDigest(
            sessionID: "s", turnIndex: 1,
            questionMessageID: questionID, answerMessageID: answerID,
            digest: "  用户问前台为什么没有输出，结论是模型卡在工具调用死循环  ",
            keywords: "日志分析 工具调用死循环 日志分析", model: "gemma-4-12b",
            expectedQuestionSHA256: TurnDigestText.sourceSHA256(firstQuestion),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256(firstAnswer))
        XCTAssertEqual(first.digest, "用户问前台为什么没有输出，结论是模型卡在工具调用死循环")
        XCTAssertEqual(first.keywords, ["日志分析", "工具调用死循环"], "同一轮重复的词只留一次")
        XCTAssertEqual(try db.count("keywords"), 2)
        XCTAssertEqual(try db.count("turn_keywords"), 2)

        // Rewriting the same turn: overwrite that row; this turn carries only current words,
        // old words unbind; the word table is shared DB-wide and never deleted.
        try db.recordTurnDigest(
            sessionID: "s", turnIndex: 1,
            questionMessageID: questionID, answerMessageID: answerID,
            digest: "用户问前台为什么没有输出，结论是工具调用死循环导致上下文膨胀。",
            keywords: "工具调用死循环 上下文膨胀",
            expectedQuestionSHA256: TurnDigestText.sourceSHA256(firstQuestion),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256(firstAnswer))
        XCTAssertEqual(try db.count("turn_digests"), 1)
        XCTAssertEqual(try db.count("keywords"), 3)
        XCTAssertEqual(try rawText(url, "SELECT COUNT(*) FROM turn_keywords;"), "2")

        let reread = try XCTUnwrap(try db.turnDigest(sessionID: "s", turnIndex: 1))
        XCTAssertEqual(reread.keywords, ["工具调用死循环", "上下文膨胀"])
        XCTAssertEqual(reread.model, "gemma-4-12b", "重写没带 model 时不把原来的擦掉")

        XCTAssertEqual(try db.turnsWithoutDigest(sessionID: "s"), [2, 3])
        XCTAssertEqual(try db.recentTurnDigests(sessionID: "s").count, 1)
        XCTAssertThrowsError(
            try db.recordTurnDigest(sessionID: "s", turnIndex: 2, digest: "   ", keywords: "x"),
            "空摘要不许落库")
    }

    /// v32: the same bytes settled under two spaces must have identical edge addresses, only
    /// labels differ. This assertion is "we depend on information, not on source" in code.
    func testSpaceNeverEntersDependencyAddress() throws {
        let (url, db) = try open("space-address")
        let rootA = try makeWorkRoot()
        let rootB = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        try write("同一份内容", to: rootA, name: "a.md")
        try write("同一份内容", to: rootB, name: "a.md")

        _ = try db.settleWorkRootContents(rootID: "rootA", rootURL: rootA)
        _ = try db.settleWorkRootContents(rootID: "rootB", rootURL: rootB)
        let spaceA = try db.createSpace(
            title: "项目甲", kind: "directory", titleSource: "human")
        let spaceB = try db.createSpace(
            title: "项目乙", kind: "directory", titleSource: "human")
        try db.setRootSpace(rootID: "rootA", spaceID: spaceA.spaceID)
        try db.setRootSpace(rootID: "rootB", spaceID: spaceB.spaceID)

        let depA = try XCTUnwrap(try db.currentDependency(
            try db.externalSourceDependencyID(rootID: "rootA", relativePath: "a.md")))
        let depB = try XCTUnwrap(try db.currentDependency(
            try db.externalSourceDependencyID(rootID: "rootB", relativePath: "a.md")))
        XCTAssertEqual(depA.contentAddress, depB.contentAddress,
                       "同一个字节串只有一个地址，跟它挂在哪个空间下无关")
        XCTAssertEqual(try db.count("is_objects"), 2,
                       "one content object plus one digest carrier object; identical bytes still dedupe within each")
        XCTAssertNotEqual(spaceA.spaceID, spaceB.spaceID)
        XCTAssertEqual(try db.space(forRoot: "rootA")?.title, "项目甲")
    }

    /// Room occupancy ledger: directory, turns, sessions — three sub-ledgers. Delete is only
    /// allowed at total 0; else throw with the counts — deleting a room is not deleting content.
    func testSpaceOccupancyGatesDeletionOnAllThreeLedgers() throws {
        let (url, db) = try open("space-occupancy")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("x", to: root, name: "a.md")
        _ = try db.settleWorkRootContents(rootID: "rootA", rootURL: root)

        let room = try db.createSpace(title: "待删", kind: "session", titleSource: "human")
        XCTAssertEqual(try db.spaceOccupancy(room.spaceID).total, 0)

        try db.setRootSpace(rootID: "rootA", spaceID: room.spaceID)
        try rawExec(url, """
        CREATE TABLE IF NOT EXISTS space_turns(
            session_id TEXT NOT NULL,
            turn_index INTEGER NOT NULL,
            space_id TEXT NOT NULL REFERENCES spaces(space_id),
            assigned_by TEXT NOT NULL,
            assigned_at TEXT NOT NULL,
            PRIMARY KEY(session_id, turn_index, space_id));
        INSERT INTO space_turns(session_id, turn_index, space_id, assigned_by, assigned_at)
            VALUES('s1', 1, '\(room.spaceID)', 'test', '2026-11-13T00:00:00Z'),
                  ('s1', 2, '\(room.spaceID)', 'test', '2026-11-13T00:00:00Z');
        """)

        let occupancy = try db.spaceOccupancy(room.spaceID)
        XCTAssertEqual(occupancy.roots, 1)
        XCTAssertEqual(occupancy.turns, 2)
        XCTAssertEqual(occupancy.sessions, 0)
        XCTAssertThrowsError(try db.deleteEmptySpace(room.spaceID)) { error in
            XCTAssertTrue("\(error)".contains("still holds"),
                          "拒绝要把占用说清楚，实际：\(error)")
        }
        XCTAssertNotNil(try db.space(id: room.spaceID), "拒绝之后房间必须还在")
    }

    /// Empty rooms can go: only ownership records are deleted, not turns, objects, settlements.
    func testDeleteEmptySpaceLeavesContentUntouched() throws {
        let (url, db) = try open("space-delete")
        defer { db.close(); cleanup(url) }

        let room = try db.createSpace(title: "空的", kind: "session", titleSource: "human")
        // A new DB has no space_turns (created by tools/assign_turn_spaces.py). Add an empty
        // table here so "deleting an empty room leaves turn ownership alone" can be proven.
        try rawExec(url, """
        CREATE TABLE IF NOT EXISTS space_turns(
            session_id TEXT NOT NULL,
            turn_index INTEGER NOT NULL,
            space_id TEXT NOT NULL REFERENCES spaces(space_id),
            assigned_by TEXT NOT NULL,
            assigned_at TEXT NOT NULL,
            PRIMARY KEY(session_id, turn_index, space_id));
        """)
        let objectsBefore = try db.count("is_objects")
        let turnsBefore = try db.count("space_turns")
        try db.deleteEmptySpace(room.spaceID)

        XCTAssertNil(try db.space(id: room.spaceID))
        XCTAssertEqual(try db.count("is_objects"), objectsBefore)
        XCTAssertEqual(try db.count("space_turns"), turnsBefore)
    }

    /// Merge = move ownership across, then delete the emptied source. Turns already in the
    /// target do not hit the PK (INSERT OR IGNORE); not moved, only listed in absorbed.
    func testMergeSpaceMovesMembershipAndAbsorbsSharedTurns() throws {
        let (url, db) = try open("space-merge")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("x", to: root, name: "a.md")
        _ = try db.settleWorkRootContents(rootID: "rootA", rootURL: root)

        let source = try db.createSpace(title: "源", kind: "session", titleSource: "human")
        let target = try db.createSpace(title: "目标", kind: "session", titleSource: "human")
        try db.setRootSpace(rootID: "rootA", spaceID: source.spaceID)
        try rawExec(url, """
        CREATE TABLE IF NOT EXISTS space_turns(
            session_id TEXT NOT NULL,
            turn_index INTEGER NOT NULL,
            space_id TEXT NOT NULL REFERENCES spaces(space_id),
            assigned_by TEXT NOT NULL,
            assigned_at TEXT NOT NULL,
            PRIMARY KEY(session_id, turn_index, space_id));
        INSERT INTO space_turns(session_id, turn_index, space_id, assigned_by, assigned_at)
            VALUES('s1', 1, '\(source.spaceID)', 'test', '2026-11-13T00:00:00Z'),
                  ('s1', 2, '\(source.spaceID)', 'test', '2026-11-13T00:00:00Z'),
                  ('s1', 2, '\(target.spaceID)', 'test', '2026-11-13T00:00:00Z');
        """)

        let report = try db.mergeSpace(source: source.spaceID, into: target.spaceID)
        XCTAssertEqual(report.movedRoots, 1)
        XCTAssertEqual(report.movedTurns, 1, "第 2 轮本来就在目标里，不重复插")
        XCTAssertEqual(report.absorbedTurns, 1)
        XCTAssertNil(try db.space(id: source.spaceID), "空掉的源房间要删掉")
        XCTAssertEqual(try db.space(forRoot: "rootA")?.spaceID, target.spaceID)
        XCTAssertEqual(try db.spaceOccupancy(target.spaceID).turns, 2,
                       "目标房间应有第 1、2 两轮，且第 2 轮只算一次")
        XCTAssertEqual(try db.spaceOccupancy(source.spaceID).total, 0)
    }

    /// Rename touches only `spaces.title`: ownership, turns, objects untouched; source marked
    /// human so later auto-naming will not overwrite it. Failure leaves nothing half-done.
    func testRenameSpaceKeepsMembershipAndMarksHuman() throws {
        let (url, db) = try open("space-rename")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("x", to: root, name: "a.md")
        _ = try db.settleWorkRootContents(rootID: "rootA", rootURL: root)

        let room = try db.createSpace(title: "旧名", kind: "session", titleSource: "auto")
        try db.setRootSpace(rootID: "rootA", spaceID: room.spaceID)
        let occupancyBefore = try db.spaceOccupancy(room.spaceID)
        let objectsBefore = try db.count("is_objects")

        try db.renameSpace(room.spaceID, title: "  新名  ")

        let renamed = try XCTUnwrap(try db.space(id: room.spaceID))
        XCTAssertEqual(renamed.title, "新名", "两侧空白要修掉")
        XCTAssertEqual(renamed.titleSource, "human")
        XCTAssertEqual(try db.spaceOccupancy(room.spaceID), occupancyBefore, "改名不动归属")
        XCTAssertEqual(try db.count("is_objects"), objectsBefore, "改名不碰对象")
        XCTAssertEqual(try db.space(forRoot: "rootA")?.spaceID, room.spaceID)

        XCTAssertThrowsError(try db.renameSpace(room.spaceID, title: "   "))
        XCTAssertThrowsError(try db.renameSpace("space-nope", title: "x"))
        XCTAssertEqual(try db.space(id: room.spaceID)?.title, "新名", "失败不能改掉已有的名字")
    }

    /// Before delete, find a taker: same axis first, then "Other", then earlier in the list;
    /// none left ⇒ nil — the UI offers "create" or "rename and keep", nothing left dangling.
    func testSpaceDeletionTargetPrefersAxisThenOther() throws {
        let (url, db) = try open("space-delete-target")
        defer { db.close(); cleanup(url) }

        let only = try db.createSpace(title: "唯一", kind: "session")
        XCTAssertNil(try db.spaceDeletionTarget(for: only.spaceID), "只剩一个房间就没有接管者")

        let dropped = try db.createSpace(title: "待删", kind: "session")
        XCTAssertEqual(try db.spaceDeletionTarget(for: dropped.spaceID)?.spaceID, only.spaceID)

        // axis is a column an external classifier adds. With it, same-axis must beat "Other".
        try rawExec(url, "ALTER TABLE spaces ADD COLUMN axis TEXT;")
        try rawExec(url, """
        UPDATE spaces SET axis='project' WHERE space_id='\(dropped.spaceID)';
        INSERT INTO spaces(space_id, title, title_source, kind, created_at)
            VALUES('space-room-other','其他','human','collection','2026-11-13T00:00:00Z');
        """)
        let sameAxis = try db.createSpace(title: "同轴", kind: "session")
        try rawExec(url, "UPDATE spaces SET axis='project' WHERE space_id='\(sameAxis.spaceID)';")
        XCTAssertEqual(try db.spaceDeletionTarget(for: dropped.spaceID)?.spaceID,
                       sameAxis.spaceID, "同轴的房间优先")

        // With no same-axis room to go to, fall back to "Other".
        try rawExec(url, "UPDATE spaces SET axis='nature' WHERE space_id='\(dropped.spaceID)';")
        XCTAssertEqual(try db.spaceDeletionTarget(for: dropped.spaceID)?.spaceID,
                       "space-room-other")
    }

    /// Turns enter rooms by **content**: the matching axis goes to its room; neither → "Other".
    /// Ownership adds one row in `space_turns`; turns and objects stay untouched.
    func testAssignTurnSpacesRoutesByKeywordContent() throws {
        let (url, db) = try open("space-assign")
        defer { db.close(); cleanup(url) }

        _ = try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 1, digest: "d1",
            keywords: "vericarry HTTPServer McpClient")
        _ = try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 2, digest: "d2",
            keywords: "信息空间 检索 拓扑 结算")
        _ = try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 3, digest: "d3", keywords: "天气")
        let digestsBefore = try db.count("turn_digests")

        let report = try db.assignTurnSpaces()
        XCTAssertEqual(report.turns, 3)
        XCTAssertEqual(report.rowsWritten, 3)
        XCTAssertEqual(report.bySource["content"], 2)
        XCTAssertEqual(report.bySource["other"], 1, "两轴都没命中的落「其他」")
        XCTAssertEqual(report.byRoom["VeriCarry"], 1)
        XCTAssertEqual(report.byRoom["信息空间"], 1)

        func room(_ turn: Int) throws -> String? {
            try firstValue(url, """
            SELECT space_id FROM space_turns
             WHERE session_id='s1' AND turn_index=\(turn);
            """)
        }
        XCTAssertEqual(try room(1), "space-room-vericarry")
        XCTAssertEqual(try room(2), "space-room-is")
        XCTAssertEqual(try room(3), "space-room-other")
        XCTAssertEqual(try db.count("turn_digests"), digestsBefore, "归属不动摘要")

        // Run again: clear first, rewrite by the same verdict; the result must not double.
        let again = try db.assignTurnSpaces()
        XCTAssertEqual(again.rowsWritten, 3)
        XCTAssertEqual(try db.count("space_turns"), 3)
    }

    /// Incremental and full share one threshold: a single chance hit must not pull a session in.
    func testAssignTurnSpaceUsesFullRebuildMajorityThreshold() throws {
        let (url, db) = try open("space-incremental-threshold")
        defer { db.close(); cleanup(url) }

        _ = try db.recordTurnDigest(
            sessionID: "s9", turnIndex: 1, digest: "d1",
            keywords: "vericarry HTTPServer McpClient")
        let first = try db.assignTurnSpace(sessionID: "s9", turnIndex: 1)
        XCTAssertEqual(first["project"], "space-room-vericarry")

        _ = try db.recordTurnDigest(
            sessionID: "s9", turnIndex: 2, digest: "d2", keywords: "天气")
        let second = try db.assignTurnSpace(sessionID: "s9", turnIndex: 2)
        XCTAssertEqual(second["fallback"], "space-room-other",
                       "one direct hit in a two-turn session is below the three-hit threshold")
        XCTAssertNil(second["project"])

        let incrementalRoom = try firstValue(url, """
        SELECT space_id FROM space_turns
         WHERE session_id='s9' AND turn_index=2;
        """)
        XCTAssertEqual(incrementalRoom, "space-room-other")

        let rebuilt = try db.assignTurnSpaces()
        XCTAssertEqual(rebuilt.rowsWritten, 2)
        let fullRoom = try firstValue(url, """
        SELECT space_id FROM space_turns
         WHERE session_id='s9' AND turn_index=2;
        """)
        XCTAssertEqual(fullRoom, incrementalRoom,
                       "full rebuild must preserve the incremental classification")
    }

    /// Three direct matches in four turns qualify the unmatched fourth turn
    /// for inheritance in both paths; inherited rows stay marked as inherited.
    func testIncrementalRoomInheritanceMatchesFullMajority() throws {
        let (url, db) = try open("space-incremental-majority")
        defer { db.close(); cleanup(url) }

        for turn in 1...3 {
            _ = try db.recordTurnDigest(
                sessionID: "s10", turnIndex: turn, digest: "d\(turn)",
                keywords: "vericarry HTTPServer")
            _ = try db.assignTurnSpace(sessionID: "s10", turnIndex: turn)
        }
        _ = try db.recordTurnDigest(
            sessionID: "s10", turnIndex: 4, digest: "d4", keywords: "天气")
        let incremental = try db.assignTurnSpace(sessionID: "s10", turnIndex: 4)
        XCTAssertEqual(incremental["project"], "space-room-vericarry")
        let byBeforeRebuild = try firstValue(url, """
        SELECT assigned_by FROM space_turns
         WHERE session_id='s10' AND turn_index=4 AND space_id='space-room-vericarry';
        """)
        XCTAssertEqual(byBeforeRebuild, "inherit")

        // The three direct hits remain the only evidence. Once they are below
        // 10% of the growing session, inherited rows must stop extending the room.
        var last: [String: String] = [:]
        for turn in 5...31 {
            _ = try db.recordTurnDigest(
                sessionID: "s10", turnIndex: turn, digest: "d\(turn)",
                keywords: "天气")
            last = try db.assignTurnSpace(sessionID: "s10", turnIndex: turn)
        }
        XCTAssertEqual(last["fallback"], "space-room-other",
                       "three inherited rows must not amplify three direct hits")

        _ = try db.assignTurnSpaces()
        let afterRebuild = try firstValue(url, """
        SELECT space_id FROM space_turns
         WHERE session_id='s10' AND turn_index=31;
        """)
        XCTAssertEqual(afterRebuild, "space-room-other")
    }

    /// One room per axis per turn: on re-run this turn is cleared first, then rewritten.
    /// Rows from the last verdict (even in another room) must not sit beside the new verdict —
    /// `assigned_by` records only how this row came about, not long-term authority to protect.
    func testRoomAssignmentReplacesStaleRowsOnEveryAxis() throws {
        let (url, db) = try open("space-replace")
        defer { db.close(); cleanup(url) }
        // Create space_turns and spaces.axis.
        _ = try db.assignTurnSpaces(dryRun: true)

        _ = try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 1, digest: "d1", keywords: "vericarry 检索")
        // Two rows from the last verdict: project axis → "Other", nature axis → "local inference".
        try rawExec(url, """
        INSERT INTO space_turns(session_id, turn_index, space_id, assigned_by, assigned_at)
        VALUES('s1', 1, 'space-room-other', 'other', '2026-11-13T00:00:00Z'),
               ('s1', 1, 'space-room-local-inference', 'content', '2026-11-13T00:00:00Z');
        """)

        func rows(_ spaceID: String) throws -> String? {
            try firstValue(url, """
            SELECT COUNT(*) FROM space_turns
             WHERE session_id='s1' AND turn_index=1 AND space_id='\(spaceID)';
            """)
        }

        let incremental = try db.assignTurnSpace(sessionID: "s1", turnIndex: 1)
        XCTAssertEqual(incremental["project"], "space-room-vericarry")
        XCTAssertEqual(incremental["nature"], "space-room-is")
        XCTAssertEqual(try rows("space-room-other"), "0", "旧的项目轴行被替换")
        XCTAssertEqual(try rows("space-room-local-inference"), "0", "旧的性质轴行被替换")
        XCTAssertEqual(try rows("space-room-vericarry"), "1")
        XCTAssertEqual(try rows("space-room-is"), "1")

        let report = try db.assignTurnSpaces()
        XCTAssertEqual(report.rowsWritten, 2)
        XCTAssertEqual(try rows("space-room-other"), "0")
        XCTAssertEqual(
            try firstValue(url, "SELECT COUNT(*) FROM space_turns WHERE session_id='s1';"),
            "2", "重跑不翻倍")
    }

    /// A full rebuild holds one SQLite write transaction from reading through
    /// replacement. An incremental writer waits, then applies after the rebuild.
    func testFullRoomRebuildSerializesAgainstIncrementalAssignment() async throws {
        let (url, db) = try open("space-rebuild-race")
        let writerDB = try ESISDatabase(url: url)
        defer {
            db.close()
            writerDB.close()
            cleanup(url)
        }

        _ = try db.recordTurnDigest(
            sessionID: "race", turnIndex: 1, digest: "d1",
            keywords: "vericarry HTTPServer")
        _ = try db.assignTurnSpace(sessionID: "race", turnIndex: 1)

        let rebuildEntered = DispatchSemaphore(value: 0)
        let allowRebuild = DispatchSemaphore(value: 0)
        db.beforeRoomRebuildWriteForTesting = {
            rebuildEntered.signal()
            _ = allowRebuild.wait(timeout: .now() + 5)
        }

        let rebuildBox = DatabaseBox(db)
        let writerBox = DatabaseBox(writerDB)
        let rebuild = Task.detached { try rebuildBox.database.assignTurnSpaces() }
        let rebuildPaused = rebuildEntered.wait(timeout: .now() + 5) == .success
        XCTAssertTrue(rebuildPaused, "the rebuild reaches its protected read/replace boundary")
        guard rebuildPaused else {
            allowRebuild.signal()
            _ = try? await rebuild.value
            return
        }

        let writerStarted = DispatchSemaphore(value: 0)
        let writerFinished = DispatchSemaphore(value: 0)
        let writer = Task.detached { () throws -> [String: String] in
            writerStarted.signal()
            defer { writerFinished.signal() }
            _ = try writerBox.database.recordTurnDigest(
                sessionID: "race", turnIndex: 2, digest: "d2",
                keywords: "vericarry HTTPServer")
            return try writerBox.database.assignTurnSpace(sessionID: "race", turnIndex: 2)
        }

        let didStart = writerStarted.wait(timeout: .now() + 5) == .success
        XCTAssertTrue(didStart)
        let completedBeforeRebuild = writerFinished.wait(timeout: .now() + 0.15) == .success
        XCTAssertFalse(completedBeforeRebuild,
                       "the incremental writer must not enter between rebuild read and delete")

        allowRebuild.signal()
        _ = try await rebuild.value
        let assigned = try await writer.value
        XCTAssertEqual(assigned["project"], "space-room-vericarry")

        XCTAssertEqual(
            try firstValue(url, """
            SELECT COUNT(*) FROM turn_digests
             WHERE session_id='race' AND turn_index=2;
            """),
            "1")
        XCTAssertEqual(
            try firstValue(url, """
            SELECT COUNT(*) FROM space_turns
             WHERE session_id='race' AND turn_index=2
               AND space_id='space-room-vericarry';
            """),
            "1", "the post-rebuild incremental turn remains assigned")
    }

    /// Room merge must hand the criteria words to the target: once the source is absorbed,
    /// the next verdict must not rebuild it; turns hitting source words go to the target.
    func testMergedRoomKeepsItsWordsOnTheTarget() throws {
        let (url, db) = try open("space-merge-alias")
        defer { db.close(); cleanup(url) }

        _ = try db.recordTurnDigest(sessionID: "s1", turnIndex: 1, digest: "d1",
                                    keywords: "vericarry 检索")
        _ = try db.assignTurnSpace(sessionID: "s1", turnIndex: 1)
        XCTAssertNotNil(try db.space(id: "space-room-is"))
        XCTAssertEqual(try db.count("space_turns"), 2, "两轴各一行")

        let report = try db.mergeSpace(
            source: "space-room-is", into: "space-room-vericarry")
        // This turn already has a row in VeriCarry; moving it over is "absorb", not a new row.
        XCTAssertEqual(report.absorbedTurns, 1)
        XCTAssertNil(try db.space(id: "space-room-is"), "源房间行删掉了")

        // A turn that hits only source criteria words: lands in the target, not a recreated source.
        _ = try db.recordTurnDigest(sessionID: "s2", turnIndex: 1, digest: "d2",
                                    keywords: "拓扑 结算")
        let picked = try db.assignTurnSpace(sessionID: "s2", turnIndex: 1)
        XCTAssertEqual(picked["nature"], "space-room-vericarry")
        XCTAssertNil(try db.space(id: "space-room-is"), "判据没有把房间造回来")

        // Full pass, same rule; the merged turn must not end up with two rows.
        let full = try db.assignTurnSpaces()
        XCTAssertNil(full.byRoom["信息空间"])
        XCTAssertEqual(full.rowsWritten, 2, "同一轮两条轴同房只算一行")
        XCTAssertEqual(
            try firstValue(url, """
            SELECT COUNT(*) FROM space_turns
             WHERE session_id='s1' AND turn_index=1;
            """),
            "1")

        // Merge again (chained): aliases must follow, never point at a room that no longer exists.
        _ = try db.mergeSpace(
            source: "space-room-vericarry", into: "space-room-local-inference")
        let again = try db.assignTurnSpace(sessionID: "s2", turnIndex: 1)
        XCTAssertEqual(again["nature"], "space-room-local-inference")
        XCTAssertNil(try db.space(id: "space-room-is"))
        XCTAssertNil(try db.space(id: "space-room-vericarry"))
    }

    /// Source time fills `source_time`: id-recognisable rows use id, else fall back to Core Data.
    func testBackfillSourceTimesFromSessionIdentity() throws {
        let (url, db) = try open("source-time")
        defer { db.close(); cleanup(url) }
        try rawExec(url, """
        INSERT INTO chat_turn_ledger(session_id, turn_index, request_id, seen_at, origin)
            VALUES('codex-2026-07-29-abc', 1, 't1', '0', 'import'),
                  ('flat-export:20260728_040110', 1, 't2', '0', 'import'),
                  ('qoder-abc-Qoder-2026-08-02-def', 1, 't3', '0', 'import'),
                  ('zcode:xyz', 1, 't4', '0', 'import');
        """)

        let report = try db.backfillSourceTimes(
            deepseekJSON: nil, aistudioDirectories: [], codexSessionDirectories: [])
        XCTAssertEqual(report.updated, 4)
        XCTAssertEqual(report.missing, 0)
        XCTAssertEqual(report.hitByPrefix["codex"], 1)
        XCTAssertEqual(report.hitByPrefix["flat-export"], 1)
        XCTAssertEqual(report.hitByPrefix["qoder"], 1)
        XCTAssertEqual(report.hitByPrefix["zcode"], 1)

        func stamp(_ session: String) throws -> String? {
            try firstValue(url, """
            SELECT source_time FROM chat_turn_ledger
             WHERE session_id='\(session)' AND turn_index=1;
            """)
        }
        XCTAssertEqual(try stamp("codex-2026-07-29-abc"), "2026-07-29")
        XCTAssertEqual(try stamp("flat-export:20260728_040110"), "2026-07-27T20:01:10Z",
                       "本地 04:01 折成 UTC 是前一天 20:01")
        XCTAssertEqual(try stamp("qoder-abc-Qoder-2026-08-02-def"), "2026-08-02")
        XCTAssertEqual(try stamp("zcode:xyz"), "2001-01-01T00:00:00Z",
                       "短 id 用 Core Data 时间兜底")
    }

    /// A ledger with one missing counterpart is not a digest-repair candidate.
    /// An actually empty assistant message is still a present, hashable source row.
    func testIncompleteTurnSourceIsNotActionableButEmptySourceIsValid() throws {
        let (url, db) = try open("incomplete-turn-source")
        defer { db.close(); cleanup(url) }

        let question = "只有问题、还没有回答"
        let requestID = "incomplete-1"
        let questionID = try db.recordExternalTurn(
            sessionID: "s1", provider: "local", requestID: requestID,
            userText: question, model: nil, createdAt: Date())
        try db.recordTurnIndex(
            sessionID: "s1", turnIndex: 1, requestID: requestID, at: Date())

        let questionHash = TurnDigestText.sourceSHA256(question)
        let emptyHash = TurnDigestText.sourceSHA256("")
        XCTAssertThrowsError(try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 1,
            questionMessageID: questionID,
            digest: "不应落库", keywords: "source completeness",
            expectedQuestionSHA256: questionHash,
            expectedAnswerSHA256: emptyHash))
        XCTAssertNil(try db.turnDigest(sessionID: "s1", turnIndex: 1))
        XCTAssertEqual(try db.turnGapCounts().digests, 0)
        XCTAssertEqual(try db.turnsWithoutDigest(sessionID: "s1"), [])
        XCTAssertTrue(try db.undigestedTurns().isEmpty)
        XCTAssertEqual(try db.carrierReport().turnsWithoutDigest, 0)

        let answer = try db.recordExternalResponse(
            sessionID: "s1", provider: "local", requestID: requestID,
            assistantText: "", model: nil, createdAt: Date())
        XCTAssertEqual(try db.turnGapCounts().digests, 1)
        XCTAssertEqual(try db.carrierReport().turnsWithoutDigest, 1)
        let candidate = try XCTUnwrap(try db.undigestedTurns().first)
        XCTAssertEqual(candidate.question, question)
        XCTAssertEqual(candidate.answer, "")
        XCTAssertEqual(candidate.questionMessageID, questionID)
        XCTAssertEqual(candidate.answerMessageID, answer)

        _ = try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 1,
            questionMessageID: questionID, answerMessageID: answer,
            digest: "空回答仍是完整来源", keywords: "空回答 完整来源",
            expectedQuestionSHA256: questionHash,
            expectedAnswerSHA256: emptyHash)
        XCTAssertEqual(try db.turnGapCounts().digests, 0)
        XCTAssertEqual(try db.turnsWithoutDigest(sessionID: "s1"), [])
        XCTAssertTrue(try db.undigestedTurns().isEmpty)
        XCTAssertEqual(try db.carrierReport().turnsWithoutDigest, 0)
    }

    /// The gap count drives the button: each counted item maps to one backfill; done, it is zero.
    func testTurnGapCountsCountsOnlyWhatCanBeFixed() throws {
        let (url, db) = try open("turn-gaps")
        defer { db.close(); cleanup(url) }
        XCTAssertEqual(try db.turnGapCounts().total, 0, "空库没有缺口")

        let question = "待补摘要的问题"
        let answer = "待补摘要的回答"
        _ = try db.recordExternalTurn(
            sessionID: "s1", provider: "local", requestID: "t1",
            userText: question, model: nil, createdAt: Date())
        _ = try db.recordExternalResponse(
            sessionID: "s1", provider: "local", requestID: "t1",
            assistantText: answer, model: nil, createdAt: Date())
        try rawExec(url, """
        INSERT INTO chat_turn_ledger(session_id, turn_index, request_id, seen_at, origin)
            VALUES('s1', 1, 't1', '0', 'import');
        """)
        let gaps = try db.turnGapCounts()
        XCTAssertEqual(gaps.digests, 1, "账上有、摘要没有")
        XCTAssertEqual(gaps.times, 1, "没有原始时间")
        XCTAssertEqual(gaps.ledgerSessions, 0, "有账的会话不算缺口")

        _ = try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 1, digest: "d",
            keywords: "一 二 三 四 五",
            expectedQuestionSHA256: TurnDigestText.sourceSHA256(question),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256(answer))
        let after = try db.turnGapCounts()
        XCTAssertEqual(after.digests, 0, "补完归零")
        XCTAssertEqual(after.keywords, 0)
    }

    /// The "fix keywords" count and pick versions must agree: count reads only the keywords
    /// column, pick joins the body too, but both boundaries must match or the button number lies.
    func testThinKeywordCountMatchesTheRepairSelector() throws {
        let (url, db) = try open("thin-keywords")
        defer { db.close(); cleanup(url) }

        let question = try db.appendChatMessage(
            sessionID: "s1", role: "user", content: "问到哪一步了", model: nil, createdAt: Date())
        let answer = try db.appendChatMessage(
            sessionID: "s1", role: "assistant", content: "答到这里", model: "test",
            createdAt: Date())
        try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 1,
            questionMessageID: question, answerMessageID: answer,
            digest: "有摘要", keywords: "a b c d e f", model: "test")
        try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 2,
            questionMessageID: question, answerMessageID: answer,
            digest: "词不够", keywords: "a b", model: "test")

        XCTAssertEqual(try db.turnsWithThinKeywordsCount(), 1)
        XCTAssertEqual(try db.turnsWithThinKeywords().count, 1)
        XCTAssertEqual(try db.turnsWithThinKeywords().first?.turnIndex, 2)
    }

    /// A: whoever adds the directory fixes the space identity; title defaults to folder name.
    func testImportDirectoryNamesCreatesSpaceFromFolderName() throws {
        let (url, db) = try open("space-import")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("x", to: root, name: "a.md")

        _ = try db.importDirectoryNames(rootID: "work-import", rootURL: root)
        let space = try XCTUnwrap(try db.space(forRoot: "work-import"))
        XCTAssertEqual(space.title, root.lastPathComponent)
        XCTAssertEqual(space.titleSource, "filename")
        XCTAssertEqual(space.kind, "directory")

        // Import again: no new space, and existing titles untouched.
        _ = try db.importDirectoryNames(rootID: "work-import", rootURL: root)
        XCTAssertEqual(try db.count("spaces"), 1)
        XCTAssertEqual(try db.space(forRoot: "work-import")?.spaceID, space.spaceID)
    }

    /// The same path swapped directories (mount replaced / bind mount / volume changed): files
    /// not visible is not deletion. No ledger wipe, no missing mark, no settlement voiding.
    func testReplacedDirectoryDoesNotInvalidateSources() throws {
        let (url, db) = try open("locator-inode")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("alpha", to: root, name: "a.md")
        let first = try db.settleWorkRootContents(rootID: "w", rootURL: root)
        XCTAssertEqual(first.settled, 1)
        XCTAssertFalse(first.locatorIdentityChanged)

        // The whole directory replaced: same path, different inode. The
        // replacement is allocated while the old directory still exists, so the
        // filesystem cannot hand back the inode it is about to free.
        let replacement = root.appendingPathExtension("replacement")
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: root)
        try FileManager.default.moveItem(at: replacement, to: root)
        try write("beta", to: root, name: "b.md")

        let second = try db.settleWorkRootContents(rootID: "w", rootURL: root)
        XCTAssertTrue(second.locatorIdentityChanged, "同路径换了 inode = 不是同一个目录")
        XCTAssertEqual(second.removed, 0, "不许把「看不到」当成删除")
        XCTAssertEqual(
            try rawText(url, "SELECT COALESCE(status,'-') FROM external_files WHERE relative_path='a.md';"),
            "present", "旧文件的行不许被标 missing")
        XCTAssertEqual(try db.count("settlement_validity_events"), 0,
                       "不许因此作废任何结算")

        // After a human confirms "same directory, just a different mount", reconnect.
        try db.adoptRootLocatorIdentity(rootID: "w")
        let third = try db.settleWorkRootContents(rootID: "w", rootURL: root)
        XCTAssertFalse(third.locatorIdentityChanged)
        XCTAssertEqual(third.removed, 0, "认了之后重新基线：缺席也不是删除")
    }

    /// v34: a dependency has two clocks. valid_from is this version's birth (the file's own
    /// time), valid_to the next version's birth; known_from / known_to are ES execution time.
    func testDependencyIntervalsSeparateWorldClockFromRecordClock() throws {
        let (url, db) = try open("dependency-intervals")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("a.md")
        let birth1 = Date(timeIntervalSince1970: 1_760_000_000)
        let birth2 = birth1.addingTimeInterval(3600)

        try write("第一版", to: root, name: "a.md")
        try FileManager.default.setAttributes(
            [.modificationDate: birth1], ofItemAtPath: file.path)
        _ = try db.settleWorkRootContents(rootID: "w", rootURL: root)

        try write("第二版", to: root, name: "a.md")
        try FileManager.default.setAttributes(
            [.modificationDate: birth2], ofItemAtPath: file.path)
        _ = try db.settleWorkRootContents(rootID: "w", rootURL: root)

        let dependencyID = try db.externalSourceDependencyID(
            rootID: "w", relativePath: "a.md")
        let intervals = try db.dependencyIntervals(dependencyID: dependencyID)
        XCTAssertEqual(intervals.count, 2)
        XCTAssertNotEqual(intervals[0].contentAddress, intervals[1].contentAddress)
        XCTAssertTrue(intervals[0].validFromIsSourceTime, "源时间在手就不用回落")
        XCTAssertEqual(intervals[1].validTo, nil, "最新那一版没有终点")
        XCTAssertEqual(intervals[0].validTo, intervals[1].validFrom,
                       "世界时间是连续区间：下一版的诞生就是上一版的终点")

        // World-time query: which version was true at that moment.
        XCTAssertEqual(
            try db.dependencyAddress(
                dependencyID: dependencyID, validAt: birth1.addingTimeInterval(60)),
            intervals[0].contentAddress)
        XCTAssertEqual(
            try db.dependencyAddress(
                dependencyID: dependencyID, validAt: birth2.addingTimeInterval(60)),
            intervals[1].contentAddress)
        XCTAssertNil(
            try db.dependencyAddress(
                dependencyID: dependencyID, validAt: birth1.addingTimeInterval(-60)),
            "还没出生那一刻，没有记录在案的版本")
    }

    /// Status panel numbers must be right: interval open/closed/breakpoints, digest coverage.
    func testCarrierReportCountsIntervalsAndDigestCoverage() throws {
        let (url, db) = try open("carrier-report-v34")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        let birth1 = Date(timeIntervalSince1970: 1_760_000_000)

        try write("第一版", to: root, name: "b.md")
        try FileManager.default.setAttributes(
            [.modificationDate: birth1], ofItemAtPath: root.appendingPathComponent("b.md").path)
        _ = try db.settleWorkRootContents(rootID: "w", rootURL: root)
        try write("第二版", to: root, name: "b.md")
        try FileManager.default.setAttributes(
            [.modificationDate: birth1.addingTimeInterval(60)],
            ofItemAtPath: root.appendingPathComponent("b.md").path)
        _ = try db.settleWorkRootContents(rootID: "w", rootURL: root)

        let report = try db.carrierReport()
        XCTAssertEqual(report.dependencyIntervalsClosed, 1, "两版之间那一段是闭合的")
        XCTAssertEqual(report.dependencyIntervalsOpen, 1, "最新一版没有终点")
        XCTAssertEqual(report.dependencyIntervalBreaks, 0, "世界时间轴上相邻两版必须首尾相接")
        XCTAssertEqual(report.turnDigests, 0)

        try db.recordTurnDigest(
            sessionID: "s", turnIndex: 1, digest: "这一轮做了什么", keywords: "区间 双时钟")
        XCTAssertEqual(try db.carrierReport().turnDigests, 1)
    }

    /// VACUUM failure must leave a trace: written to vericarry.maintenance.json next to the DB;
    /// carrierReport surfaces it, and the file disappears after a successful reclaim.
    func testVacuumFailureIsRecordedNextToStore() throws {
        let (url, db) = try open("vacuum-failure-note")
        defer { db.close(); cleanup(url) }
        let note = url.deletingLastPathComponent()
            .appendingPathComponent("vericarry.maintenance.json")
        defer { try? FileManager.default.removeItem(at: note) }

        XCTAssertNil(db.lastVacuumFailure, "没失败过就没这个文件")
        XCTAssertNil(try db.carrierReport().vacuumFailure)

        let payload: [String: Any] = [
            "at": "2026-11-11T07:41:00Z",
            "freedPages": 772,
            "reason": "database is locked",
        ]
        try JSONSerialization.data(withJSONObject: payload)
            .write(to: note, options: .atomic)

        let reported = try XCTUnwrap(db.lastVacuumFailure)
        XCTAssertTrue(reported.contains("772"), reported)
        XCTAssertTrue(reported.contains("database is locked"), reported)
        XCTAssertEqual(
            try db.carrierReport().vacuumFailure, reported,
            "状态接口要和文件说同一句话")
    }

    /// Product connections use NOFOLLOW, and on this system's SQLite VACUUM always returns
    /// CANTOPEN(14) on a NOFOLLOW connection: reclaim must use a maintenance connection
    /// without NOFOLLOW, else freelist never reclaimed; readOnly open neither reclaims nor logs.
    func testStartupVacuumReclaimsViaMaintenanceConnection() throws {
        let (url, db) = try open("vacuum-nofollow-reclaim")
        defer { cleanup(url) }
        let note = url.deletingLastPathComponent()
            .appendingPathComponent("vericarry.maintenance.json")
        defer { try? FileManager.default.removeItem(at: note) }

        func freelist() throws -> Int64 {
            var raw: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
            defer { sqlite3_close(raw) }
            var stmt: OpaquePointer?
            XCTAssertEqual(
                sqlite3_prepare_v2(raw, "PRAGMA freelist_count;", -1, &stmt, nil),
                SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            return sqlite3_column_int64(stmt, 0)
        }

        // Build a >400-page freelist: claim big, drop the table (project_notes is unprotected).
        let claim = String(repeating: "x", count: 4096)
        for i in 0..<600 {
            _ = try db.recordProjectNote(kind: "vacuum-probe-\(i)", claim: claim)
        }
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(raw, "DELETE FROM project_notes;", nil, nil, nil),
            SQLITE_OK)
        sqlite3_close(raw)
        db.close()
        XCTAssertGreaterThan(try freelist(), 400, "fixture must cross the reclaim threshold")

        // readOnly diagnostic open: no reclaim, no trace.
        let ro = try ESISDatabase(url: url, createIfNeeded: false, readOnly: true)
        try ro.runMigrations()
        XCTAssertNil(ro.lastVacuumFailure, "a diagnostic open must not record a maintenance verdict")
        ro.close()
        XCTAssertGreaterThan(try freelist(), 400, "readOnly must not touch the store")
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.path))

        // Writable open: maintenance connection reclaims; freelist zero, no failure note.
        let rw = try ESISDatabase(url: url, createIfNeeded: false)
        try rw.runMigrations()
        XCTAssertNil(rw.lastVacuumFailure, "the NOFOLLOW product connection should reclaim")
        rw.close()
        XCTAssertEqual(try freelist(), 0, "freelist must return to the filesystem")
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.path))
    }

}
