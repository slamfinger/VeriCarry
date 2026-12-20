import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// SQLite authorizer for the rollback-failure regression: refuses the ROLLBACK
/// statement so the transaction's error path can be observed.
func esisDenyRollbackForTesting(
    _ userData: UnsafeMutableRawPointer?,
    _ action: Int32,
    _ firstArgument: UnsafePointer<CChar>?,
    _ secondArgument: UnsafePointer<CChar>?,
    _ databaseName: UnsafePointer<CChar>?,
    _ triggerName: UnsafePointer<CChar>?
) -> Int32 {
    guard action == SQLITE_TRANSACTION,
          let firstArgument,
          String(cString: firstArgument).uppercased() == "ROLLBACK"
    else { return SQLITE_OK }
    return SQLITE_DENY
}

/// Shared fixture for the ESIS / information-loop database suites.
///
/// Every helper is stateless and mints a fresh UUID-named database under the
/// temporary directory, so behaviour-split suites that inherit from this class
/// never share a file, a connection or an execution order. `tempDatabasePrefix`
/// keeps the temp artifact names of each suite distinguishable.
class ESISDatabaseTestCase: XCTestCase {

    var tempDatabasePrefix: String { "esis" }

    func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-\(tempDatabasePrefix)-\(UUID().uuidString)-\(name).sqlite3")
    }

    func cleanup(_ url: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    func open(_ name: String) throws -> (URL, ESISDatabase) {
        let url = tempURL(name)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return (url, db)
    }

    func makeWorkRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-\(tempDatabasePrefix)-work-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    func write(_ text: String, to root: URL, name: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(name))
    }

    func rawExec(_ url: URL, _ sql: String) throws {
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

    func rawText(_ url: URL, _ sql: String) throws -> String {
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

    func legacyGraphJSON(contractVersion: String = "v1.0-amended", checkpointStateID: String = "S-0001") -> Data {
        let json = """
        {
          "contractVersion":"\(contractVersion)",
          "representationID":"R_Reference_v1",
          "states":[
            {"id":"S-0001","parentID":null,"modelIdentity":"reference-model","createdAt":700000000,
             "position":1,"continuationID":"C-1","nextInput":"hello","anchor":"a1","prefix":["hello"],
             "lifecycle":"saved","checkpointIDs":["11111111-1111-1111-1111-111111111111"]}
          ],
          "checkpoints":[
            {"id":"11111111-1111-1111-1111-111111111111","stateID":"\(checkpointStateID)","modelIdentity":"reference-model",
             "position":1,"continuationID":"C-1","nextInput":"hello","anchor":"a1","prefix":["hello"],
             "createdAt":700000000,"checksum":"sha256-abc"}
          ]
        }
        """
        return Data(json.utf8)
    }
}
