import Foundation
import CSQLite
import XCTest

@testable import VeriCarryRuntimeContract

final class ImportedTurnLedgerTests: XCTestCase {
    private func open(_ name: String) throws -> (URL, ESISDatabase) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vericarry-import-ledger-\(name)-\(UUID().uuidString).sqlite3")
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return (url, db)
    }

    private func cleanup(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    /// The writer knows when it happened: time lands with the write, no blank left for backfill.
    /// Pre-fix: t52–t58, seven rows, all source_time empty; the panel's "time" was short by 7.
    func testMcpRoundStampsItsOwnSourceTime() throws {
        let (url, db) = try open("source-time")
        defer { db.close(); cleanup(url) }

        // Live DB: column from the backfill tool, not migration; new DBs build it the same way.
        try db.backfillSourceTimes(codexSessionDirectories: [])

        let at = Date()
        try db.recordTurnIndex(
            sessionID: "codex-source-time", turnIndex: 1, requestID: "t1", at: at)

        XCTAssertEqual(
            try db.turnGapCounts().times, 0,
            "实时入账的轮自带时间，不该出现在「缺时间」这一格里")

        // Same as the backfill tool (UTC ISO); two spellings in a column make the next backfill
        // rewrites live rows into the other, and whoever parses one form cannot read half of them.
        let stamp = try firstValue(url, """
        SELECT source_time FROM chat_turn_ledger
         WHERE session_id='codex-source-time' AND turn_index=1;
        """)
        XCTAssertNotNil(stamp)
        XCTAssertNotNil(
            stamp?.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$"#,
                         options: .regularExpression),
            "source_time 应是 UTC ISO，实际：\(stamp ?? "nil")")

        // Replaying a turn is idempotent: no time regression, no extra ledger row.
        try db.recordTurnIndex(
            sessionID: "codex-source-time", turnIndex: 1, requestID: "t1", at: at)
        let ledger = try db.turnLedger(sessionID: "codex-source-time")
        XCTAssertEqual(ledger.highest, 1)
        XCTAssertEqual(try db.turnGapCounts().times, 0)
    }

    /// History normalisation stays off the write path: a turn writes only its own row, else each
    /// write scans the table, ever pricier. Old rows go to `backfillSourceTimes` (startup/manual).
    func testMcpWriteDoesNotSweepOtherSessions() throws {
        let (url, db) = try open("source-time-heal")
        defer { db.close(); cleanup(url) }

        try db.backfillSourceTimes(codexSessionDirectories: [])
        // A live row stuck in the old format (CF absolute seconds, no source_time).
        try execRaw(url, """
        INSERT INTO chat_turn_ledger(session_id, turn_index, request_id, seen_at, origin)
        VALUES('probe-old', 1, 't1', '816300000.5', 'mcp');
        INSERT INTO chat_turn_ledger(session_id, turn_index, request_id, seen_at, origin)
        VALUES('deepseek:old', 1, 't1', '816300000.5', 'import');
        """)

        try db.recordTurnIndex(
            sessionID: "codex-other", turnIndex: 1, requestID: "t1")

        XCTAssertNil(
            try firstValue(url, """
            SELECT source_time FROM chat_turn_ledger WHERE session_id='probe-old';
            """),
            "写一轮不该去扫别人的行：历史归一回填路径做")

        // Via backfill: live rows use seen_at; imported rows never claim import time as chat time.
        _ = try db.backfillSourceTimes(codexSessionDirectories: [])
        let healed = try firstValue(url, """
        SELECT source_time FROM chat_turn_ledger WHERE session_id='probe-old';
        """)
        XCTAssertNotNil(
            healed?.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$"#,
                          options: .regularExpression),
            "回填该按同一口径补上实时行，实际：\(healed ?? "nil")")

        let imported = try firstValue(url, """
        SELECT source_time FROM chat_turn_ledger WHERE session_id='deepseek:old';
        """)
        XCTAssertNil(imported, "导入批次的 seen_at 是导入时间，不该被当成对话时间")
    }

    // MARK: - Tests hit the DB directly (production only writes; to see results, ask here)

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

    private func execRaw(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            sqlite3_close(handle)
            throw ESISDatabase.DatabaseError.cannotOpen(url.path)
        }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw ESISDatabase.DatabaseError.sql("exec 失败：\(sql)")
        }
    }

    /// Imported history has no caller number, so numbers follow arrival order: 1..N contiguous,
    /// and marked import, not mixed into MCP's "gap = dropped write".
    func testImportedSessionsGetArrivalOrderedTurns() throws {
        let (url, db) = try open("arrival")
        defer { db.close(); cleanup(url) }

        let base = Date()
        // Deliberately out of order: round two arrives first, round one later.
        for (request, offset) in [("r2", 20.0), ("r1", 10.0)] {
            try db.recordExternalTurn(
                sessionID: "deepseek:abc", provider: "deepseek", requestID: request,
                userText: "问 \(request)", model: nil,
                createdAt: base.addingTimeInterval(offset))
            try db.recordExternalResponse(
                sessionID: "deepseek:abc", provider: "deepseek", requestID: request,
                assistantText: "答 \(request)", model: nil,
                createdAt: base.addingTimeInterval(offset + 1))
        }

        let report = try db.backfillImportedTurnLedger()
        XCTAssertEqual(report.sessionsFilled, 1)
        XCTAssertEqual(report.turnsInserted, 2)

        let ledger = try db.turnLedger(sessionID: "deepseek:abc")
        XCTAssertEqual(ledger.highest, 2)
        XCTAssertTrue(ledger.isContinuous, "导入轮按到达序排，不该有缺号：\(ledger)")

        // r1's time is earlier, so it gets number 1.
        XCTAssertEqual(
            try db.turnLedgerRequestID(sessionID: "deepseek:abc", turnIndex: 1), "r1")
        XCTAssertEqual(
            try db.turnLedgerRequestID(sessionID: "deepseek:abc", turnIndex: 2), "r2")

        // Running again is a no-op.
        let again = try db.backfillImportedTurnLedger()
        XCTAssertEqual(again.turnsInserted, 0)
        XCTAssertEqual(again.sessionsFilled, 0)
        XCTAssertEqual(again.importedTurnsTotal, 2)
    }

    /// A session that already has MCP turn numbers is skipped whole: with two numbering schemes in
    /// one session, "gap" no longer means "dropped write".
    func testSessionWithMCPTurnsIsLeftAlone() throws {
        let (url, db) = try open("mixed")
        defer { db.close(); cleanup(url) }

        let base = Date()
        for request in ["t1", "t3"] {
            try db.recordExternalTurn(
                sessionID: "codex-mixed", provider: "codex", requestID: request,
                userText: "问 \(request)", model: nil, createdAt: base)
            try db.recordExternalResponse(
                sessionID: "codex-mixed", provider: "codex", requestID: request,
                assistantText: "答 \(request)", model: nil, createdAt: base)
        }
        _ = try db.recordTurnIndex(sessionID: "codex-mixed", turnIndex: 1, requestID: "t1")
        _ = try db.recordTurnIndex(sessionID: "codex-mixed", turnIndex: 3, requestID: "t3")

        let report = try db.backfillImportedTurnLedger()
        XCTAssertEqual(report.sessionsKept, 1)
        XCTAssertEqual(report.turnsInserted, 0)
        XCTAssertEqual(report.sessionsFilled, 0)
        // MCP backfill must not fill number 2 — the caller dropped that number.
        XCTAssertEqual(try db.turnLedger(sessionID: "codex-mixed").missing, [2])
    }

    /// Messages without request_id cannot be numbered, only counted; no inventing a number.
    func testRowsWithoutRequestIDAreReportedNotInvented() throws {
        let (url, db) = try open("unkeyed")
        defer { db.close(); cleanup(url) }

        let userID = try db.appendChatMessage(
            sessionID: "info-unkeyed", role: "user", content: "问", model: nil,
            createdAt: Date())
        _ = try db.commitChatTurn(
            sessionID: "info-unkeyed", userMessageID: userID,
            assistantText: "答", model: nil, createdAt: Date())

        let report = try db.backfillImportedTurnLedger()
        XCTAssertEqual(report.sessionsUnkeyed, 1)
        XCTAssertEqual(report.messagesUnkeyed, 2)
        XCTAssertEqual(report.turnsInserted, 0)
        XCTAssertEqual(try db.turnLedger(sessionID: "info-unkeyed").highest, 0)
    }

    /// After a generation swap numbering continues from the high water: this ledger starts
    /// at 49 (1..48 belong to the last generation, no leading gap); gaps inside still report.
    func testLedgerNumberingContinuingTheHighWaterHasNoLeadingGap() throws {
        let (url, db) = try open("highwater")
        defer { db.close(); cleanup(url) }
        _ = try db.recordTurnIndex(
            sessionID: "codex-hw", turnIndex: 49, requestID: "t49")
        _ = try db.recordTurnIndex(
            sessionID: "codex-hw", turnIndex: 50, requestID: "t50")
        var report = try db.turnLedger(sessionID: "codex-hw")
        XCTAssertEqual(report.highest, 50)
        XCTAssertTrue(report.missing.isEmpty, "\(report.missing)")

        _ = try db.recordTurnIndex(
            sessionID: "codex-hw", turnIndex: 52, requestID: "t52")
        report = try db.turnLedger(sessionID: "codex-hw")
        XCTAssertEqual(report.missing, [51], "本代内部的缺号照旧要报")
    }

}
