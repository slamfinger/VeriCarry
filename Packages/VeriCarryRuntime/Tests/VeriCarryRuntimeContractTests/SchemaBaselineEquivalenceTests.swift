import Foundation
import XCTest
import CSQLite
@testable import VeriCarryRuntimeContract

/// Pins the one-shot fresh-create baseline to exactly what the historical
/// migration ladder produced. The ladder is retired (owner ruling 2026-12-27:
/// only the local store exists, already at 69), so the pin is a golden
/// fingerprint captured on 2026-12-27 by running the HEAD ladder
/// (6d8866c1) and the one-shot baseline side by side on macOS system SQLite
/// 3.54.0: their normalized `sqlite_master` dumps and 69-row migration ledgers
/// were byte-identical, full-dump SHA256
/// `a3f2281313f539179e55a2d89d0b893a893c139f6371ad856182405f8405bad4`.
/// The pinned fingerprint below excludes the four FTS5 shadow tables
/// (`is_objects_fts_config/_data/_docsize/_idx`): their SQL is engine-generated
/// and may vary across SQLite versions, so pinning it would report engine
/// upgrades as product drift. The product-defined virtual table itself stays
/// pinned. Product-only SHA256 (same capture, both sides identical):
/// `5c1382e23c935242d60352a49d9c273bc5fa461637d86617c38d6455835b1ef2`.
/// Any drift in `currentSchemaV69` — a lost trigger, a changed column, a
/// renamed ledger checksum — breaks this test. FTS behaviour itself is covered
/// by ISObjectFTSTests, not by this textual pin.
final class SchemaBaselineEquivalenceTests: XCTestCase {

    private func tempURL(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-baseline-\(tag)-\(UUID().uuidString).sqlite3")
    }
    private func cleanup(_ url: URL) {
        for s in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + s))
        }
    }

    /// (type, name, sql) for every permanent object, normalized for comparison.
    private func schemaObjects(_ db: ESISDatabase) throws -> [String] {
        let stmt = try db.prepare("""
            SELECT type, name, sql FROM sqlite_master
            WHERE sql NOT NULL AND name NOT LIKE 'sqlite_%'
            ORDER BY type, name;
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while try db.stepRowOrDone(stmt) {
            let t = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let n = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let s = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            // Engine-generated FTS5 shadow tables are not product schema.
            if t == "table" && n.hasPrefix("is_objects_fts_") { continue }
            // Collapse whitespace so formatting differences do not mask equality.
            let normalized = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            out.append("\(t)|\(n)|\(normalized)")
        }
        return out
    }

    private func migrationLedger(_ db: ESISDatabase) throws -> [String] {
        let stmt = try db.prepare(
            "SELECT version, checksum FROM schema_migrations ORDER BY version;")
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while try db.stepRowOrDone(stmt) {
            let v = sqlite3_column_int64(stmt, 0)
            let c = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            out.append("\(v)|\(c)")
        }
        return out
    }

    /// SHA256 of the normalized dump (schema objects, then ledger rows, each
    /// line `type|name|sql-with-collapsed-whitespace`, joined by \n with a
    /// trailing \n), captured from the retired ladder's fresh-store output.
    private let goldenDumpSHA256 =
        "5c1382e23c935242d60352a49d9c273bc5fa461637d86617c38d6455835b1ef2"

    func testOneShotBaselineMatchesGoldenLadderFingerprint() throws {
        let url = tempURL("golden")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        // Pinned to the v69 baseline itself: v70 (the IS refinement layer) is
        // applied on top by runMigrations and is not part of this fingerprint.
        try db.createCurrentSchemaV69()
        defer { db.close() }

        XCTAssertEqual(try db.schemaVersion(), 69)
        XCTAssertTrue(try db.integrityCheck())

        let objects = try schemaObjects(db)
        let ledger = try migrationLedger(db)
        XCTAssertEqual(objects.filter { $0.hasPrefix("table|") }.count, 54)
        XCTAssertEqual(objects.filter { $0.hasPrefix("index|") }.count, 53)
        XCTAssertEqual(objects.filter { $0.hasPrefix("trigger|") }.count, 39)
        XCTAssertEqual(objects.filter { $0.hasPrefix("view|") }.count, 3)
        XCTAssertEqual(ledger.count, 69)
        XCTAssertEqual(ledger.first, "1|vericarry-es-is-v1")
        XCTAssertEqual(ledger.last, "69|vericarry-element-digest-cache-retired-v69")

        let dump = (objects + ledger.map { "ledger|\($0)" })
            .joined(separator: "\n").appending("\n")
        XCTAssertEqual(
            SnapshotContract.sha256Hex(Data(dump.utf8)), goldenDumpSHA256,
            "one-shot baseline diverges from the retired ladder's captured output")
    }

    /// A non-empty store behind the baseline must be refused loudly, never
    /// silently treated as fresh or partially upgraded.
    func testPreBaselineStoreIsRefusedNotUpgraded() throws {
        let url = tempURL("pre-baseline")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.rawExec("""
            CREATE TABLE schema_migrations(version INTEGER PRIMARY KEY,
                applied_at TEXT, checksum TEXT);
            INSERT INTO schema_migrations VALUES(68, datetime('now'), 'old-v68');
            """)
        XCTAssertEqual(try db.schemaVersion(), 68)
        XCTAssertThrowsError(try db.runMigrations()) { error in
            guard case ESISDatabase.DatabaseError.migrationMismatch(let message) = error else {
                return XCTFail("expected migrationMismatch, got \(error)")
            }
            XCTAssertTrue(message.contains("predates the one-shot v69 baseline"),
                          "unexpected refusal message: \(message)")
        }
        // Refusal must not have created anything or stamped the ledger.
        XCTAssertEqual(try db.schemaVersion(), 68)
        let stmt = try db.prepare("""
            SELECT COUNT(*) FROM sqlite_master
            WHERE type='table' AND name='chat_messages';
            """)
        defer { sqlite3_finalize(stmt) }
        XCTAssertTrue(try db.stepRowOrDone(stmt))
        XCTAssertEqual(sqlite3_column_int64(stmt, 0), 0,
                       "refusal must not create any baseline table")
    }

    /// A failed one-shot create must roll back wholly: no half-built schema,
    /// no ledger stamp. A pre-existing conflicting object forces the failure
    /// mid-script (tables are created alphabetically, `roots` comes late).
    func testFailedCreateRollsBackWithoutPartialSchema() throws {
        let url = tempURL("atomic")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.rawExec("CREATE TABLE roots(unrelated_column TEXT);")
        XCTAssertEqual(try db.schemaVersion(), 0)
        XCTAssertThrowsError(try db.runMigrations())
        XCTAssertEqual(try db.schemaVersion(), 0,
                       "a failed create must not stamp the migration ledger")
        let stmt = try db.prepare("""
            SELECT COUNT(*) FROM sqlite_master
            WHERE type='table' AND name IN ('chat_messages','agent_sessions','schema_migrations');
            """)
        defer { sqlite3_finalize(stmt) }
        XCTAssertTrue(try db.stepRowOrDone(stmt))
        XCTAssertEqual(sqlite3_column_int64(stmt, 0), 0,
                       "a failed create must leave no partial tables behind")
    }

    func testOneShotBaselineIsIdempotentThroughRunMigrations() throws {
        let url = tempURL("idempotent")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        XCTAssertEqual(try db.schemaVersion(), 0)
        try db.runMigrations()
        XCTAssertEqual(try db.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertTrue(try db.integrityCheck())
        // Re-opening and re-running must be a no-op, not a re-create.
        try db.runMigrations()
        XCTAssertEqual(try db.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertEqual(try db.count("chat_messages"), 0)
    }
}
