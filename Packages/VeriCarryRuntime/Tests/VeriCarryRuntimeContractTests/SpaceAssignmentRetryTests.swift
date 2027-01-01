import Foundation
import CSQLite
import XCTest

@testable import VeriCarryRuntimeContract

/// Contract-level regression for #187 / #188.
///
/// Three independent things, all to be proven:
/// 1 the fifth count recognises "has digest, no ownership", and "room table not created yet";
/// 2 ownership failure leaves something behind — todo and digest commit in the same transaction;
/// 3 retry has a count cap **and** time backoff; a given-up turn can be re-armed via "replay".
///
/// Forcing SQLITE_BUSY: a second bare sqlite3 connection holds `BEGIN IMMEDIATE`; the connection
/// under test uses a 100ms `busy_timeout` (product default 5000 yields to the test parameter).
final class SpaceAssignmentRetryTests: XCTestCase {
    private func tempURL(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vericarry-space-retry-\(name)-\(UUID().uuidString).sqlite3")
    }

    private func cleanup(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    private func open(_ name: String, busyTimeoutMS: Int32 = 5000) throws
        -> (URL, ESISDatabase) {
        let url = tempURL(name)
        let db = try ESISDatabase(url: url, busyTimeoutMS: busyTimeoutMS)
        try db.runMigrations()
        return (url, db)
    }

    /// Build a turn with "ledger, digest, words, no ownership".
    private func seedTurn(_ db: ESISDatabase, session: String, turn: Int) throws {
        let question = "问：\(session) 第 \(turn) 轮"
        let answer = "答：VeriCarry HTTPServer"
        try db.recordExternalTurn(
            sessionID: session, provider: "local", requestID: "r\(turn)",
            userText: question, model: nil, createdAt: Date())
        try db.recordExternalResponse(
            sessionID: session, provider: "local", requestID: "r\(turn)",
            assistantText: answer, model: nil, createdAt: Date())
        try db.recordTurnIndex(sessionID: session, turnIndex: turn,
                               requestID: "r\(turn)", at: Date())
        try db.recordTurnDigest(
            sessionID: session, turnIndex: turn, digest: "d\(turn)",
            keywords: "vericarry HTTPServer",
            expectedQuestionSHA256: TurnDigestText.sourceSHA256(question),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256(answer))
    }

    /// Take the write lock. The handle must be explicitly `release`d (or ROLLBACK before close).
    private func holdWriteLock(_ url: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &handle,
                                       SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil),
                       SQLITE_OK)
        var err: UnsafeMutablePointer<CChar>?
        XCTAssertEqual(sqlite3_exec(handle, "BEGIN IMMEDIATE;", nil, nil, &err), SQLITE_OK,
                       err.map { String(cString: $0) } ?? "BEGIN 应当成功")
        return handle!
    }

    private func releaseLock(_ handle: OpaquePointer) {
        sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
        sqlite3_close_v2(handle)
    }

    // MARK: - #188 fifth item

    func testTurnGapCountsRoomsWithoutAssignment() throws {
        let (url, db) = try open("gap-rooms")
        defer { db.close(); cleanup(url) }
        // The room table is created lazily (first touch of room functions); dryRun only builds the
        // schema, writes no rows, clears no retry queue.
        _ = try db.assignTurnSpaces(dryRun: true)

        try seedTurn(db, session: "s1", turn: 1)
        // A turn with neither digest nor ownership: not in rooms (that is digests' business).
        try db.recordExternalTurn(
            sessionID: "s1", provider: "local", requestID: "r2",
            userText: "问：还没摘要", model: nil, createdAt: Date())
        try db.recordExternalResponse(
            sessionID: "s1", provider: "local", requestID: "r2",
            assistantText: "答：也没有", model: nil, createdAt: Date())
        try db.recordTurnIndex(sessionID: "s1", turnIndex: 2,
                               requestID: "r2", at: Date())

        var gaps = try db.turnGapCounts()
        XCTAssertEqual(gaps.rooms, 1, "有摘要、无归属的轮正好一条")
        XCTAssertEqual(gaps.digests, 1, "没摘要的轮仍在原有账上")
        XCTAssertTrue(gaps.total > 0)

        _ = try db.assignTurnSpaces()
        gaps = try db.turnGapCounts()
        XCTAssertEqual(gaps.rooms, 0, "全量归属之后房间缺口归零")
    }

    /// No room table yet is not "all ownership present": every turn with a digest has none.
    /// An old DB's first gap count takes this path; counting 0 looks fine but is not (#188 review).
    func testRoomGapCountsAllDigestsWhenRoomTableMissing() throws {
        let (url, db) = try open("gap-no-room-table")
        defer { db.close(); cleanup(url) }
        try seedTurn(db, session: "s1", turn: 1)
        try seedTurn(db, session: "s1", turn: 2)
        // The v70 refinement layer now defines space_turns itself (its inbox
        // view reads it), so a fresh store has the table; an older store whose
        // room assignment never ran has none. Drop it to stand in for that store.
        try db.rawExec("DROP TABLE space_turns;")
        XCTAssertFalse(tableExists(url, "space_turns"), "这条用例的前提就是房间表还没建")

        let gaps = try db.turnGapCounts()
        XCTAssertEqual(gaps.rooms, 2, "没有房间表时，两条带摘要的轮都算缺口")
    }

    // MARK: - #187 digest and todo live and die together

    /// Two replay paths may claim the same row: the first claims and clears the debt; the later
    /// one stays in its failure branch. If it writes the debt back anyway, the turn is "claimed
    /// but still owing" and the queue never drains. Claimed: no debt. Unclaimed: still owed.
    func testFailureRecordIsDroppedOnceTheTurnIsAssigned() throws {
        let (url, db) = try open("assigned-no-debt")
        defer { db.close(); cleanup(url) }
        try seedTurn(db, session: "s1", turn: 1)
        _ = try db.assignTurnSpace(sessionID: "s1", turnIndex: 1)
        XCTAssertEqual(try db.count("space_turns"), 1)

        try db.recordSpaceAssignmentFailure(
            sessionID: "s1", turnIndex: 1,
            error: NSError(domain: "test", code: 1))
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0,
                       "判上之后不许把欠账写回来")

        try seedTurn(db, session: "s2", turn: 1)
        try db.recordSpaceAssignmentFailure(
            sessionID: "s2", turnIndex: 1,
            error: NSError(domain: "test", code: 1))
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 1,
                       "有摘要但还没判上的轮照旧记欠账")
    }

    /// On lock contention the digest cannot be written, so the todo must not remain alone — no
    /// half state of "debt, no digest". After the lock frees, the same call writes both.
    func testDigestAndIntentLiveOrDieTogether() throws {
        let (url, db) = try open("intent-atomic", busyTimeoutMS: 100)
        defer { db.close(); cleanup(url) }
        _ = try db.assignTurnSpaces(dryRun: true)
        try seedTurn(db, session: "s1", turn: 1)

        let lock = try holdWriteLock(url)
        var caught: Error?
        do {
            _ = try db.recordTurnDigest(
                sessionID: "s1", turnIndex: 2, digest: "抢不到锁的一轮",
                keywords: "vericarry HTTPServer", requestSpaceAssignment: true)
        } catch {
            caught = error
        }
        XCTAssertNotNil(caught, "持锁期间摘要写入必须失败")
        XCTAssertEqual(try db.count("turn_digests"), 1, "第二条摘要没有落库")
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0, "也没有留下孤零零的待办")

        releaseLock(lock)

        _ = try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 2, digest: "放开锁之后的一轮",
            keywords: "vericarry HTTPServer", requestSpaceAssignment: true)
        XCTAssertEqual(try db.count("turn_digests"), 2)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 1, "摘要落了，待办同时落了")
    }

    // MARK: - #187 backoff and recovery

    /// While someone else holds the lock, replay may try but **must not burn the quota**: a failure
    /// not recorded is not an attempt (#187 review: burning the 5-cap quickly is a real risk).
    func testLockHeldDoesNotBurnAttempts() throws {
        let (url, db) = try open("lock-no-burn", busyTimeoutMS: 100)
        defer { db.close(); cleanup(url) }
        _ = try db.assignTurnSpaces(dryRun: true)
        try seedTurn(db, session: "s1", turn: 1)
        _ = try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 1, digest: "d1", keywords: "vericarry HTTPServer",
            requestSpaceAssignment: true,
            expectedQuestionSHA256: TurnDigestText.sourceSHA256("问：s1 第 1 轮"),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256("答：VeriCarry HTTPServer"))

        let lock = try holdWriteLock(url)
        let blocked = try db.retryPendingSpaceAssignments()
        XCTAssertEqual(blocked.retried, 1, "试过")
        XCTAssertEqual(blocked.stillPending, 1)
        XCTAssertEqual(blocked.succeeded, 0)
        XCTAssertEqual(blocked.abandoned, 0)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 1, "行还在")
        // An unrecorded failure does not count: attempts stays 0, quota untouched.
        let status = try db.spaceAssignmentRetryStatus()
        XCTAssertEqual(status.abandoned, 0)
        let attempts = try firstValue(url,
            "SELECT attempts FROM space_assignment_retry WHERE session_id='s1' AND turn_index=1;")
        XCTAssertEqual(attempts, "0", "锁在手上时记不下失败，这次尝试不该计入次数")

        releaseLock(lock)

        let ok = try db.retryPendingSpaceAssignments()
        XCTAssertEqual(ok.succeeded, 1, "锁放开后一次就补上")
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0)
        XCTAssertEqual(try db.turnGapCounts().rooms, 0)
    }

    /// Only a recorded failure backs off: no retry for 30s; once the time passes, a retry works.
    func testRecordedFailureBacksOffThenSucceeds() throws {
        let (url, db) = try open("backoff")
        defer { db.close(); cleanup(url) }
        _ = try db.assignTurnSpaces(dryRun: true)
        try seedTurn(db, session: "s1", turn: 1)
        _ = try db.recordTurnDigest(
            sessionID: "s1", turnIndex: 1, digest: "d1", keywords: "vericarry HTTPServer",
            requestSpaceAssignment: true,
            expectedQuestionSHA256: TurnDigestText.sourceSHA256("问：s1 第 1 轮"),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256("答：VeriCarry HTTPServer"))

        let start = Date()
        try db.recordSpaceAssignmentFailure(
            sessionID: "s1", turnIndex: 1,
            error: ESISDatabase.DatabaseError.sql("模拟 BUSY"), now: start)

        let tooSoon = try db.retryPendingSpaceAssignments(now: start.addingTimeInterval(1))
        XCTAssertEqual(tooSoon.retried, 0)
        XCTAssertEqual(tooSoon.deferred, 1, "第一次失败后 30 秒内不再试")
        XCTAssertEqual(tooSoon.abandoned, 0, "退避不等于放弃")

        let later = start.addingTimeInterval(
            ESISDatabase.assignmentRetryDelay(attempts: 1) + 1)
        let ok = try db.retryPendingSpaceAssignments(now: later)
        XCTAssertEqual(ok.retried, 1)
        XCTAssertEqual(ok.succeeded, 1)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0)
        XCTAssertEqual(try db.turnGapCounts().rooms, 0)
    }

    /// Backoff grows, with a 30-minute ceiling — not "wait 30s and loop" forever.
    func testBackoffGrowsAndIsCapped() {
        let delays = (1...8).map { ESISDatabase.assignmentRetryDelay(attempts: $0) }
        XCTAssertEqual(delays.first, 30)
        XCTAssertEqual(delays[1], 60)
        XCTAssertEqual(delays[2], 120)
        XCTAssertEqual(delays.last, 1800, "封顶 30 分钟")
        for (lhs, rhs) in zip(delays, delays.dropFirst()) where rhs < 1800 {
            XCTAssertGreaterThan(rhs, lhs)
        }
    }

    /// At the cap it stops; the row stays; after a human "replay" re-arms it, it can be filled.
    func testAttemptsCapThenManualRearm() throws {
        let (url, db) = try open("retry-cap")
        defer { db.close(); cleanup(url) }
        try seedTurn(db, session: "s1", turn: 1)

        // Repeated failure on the same turn only accumulates attempts, not rows.
        for i in 0..<5 {
            try db.recordSpaceAssignmentFailure(
                sessionID: "s1", turnIndex: 1,
                error: ESISDatabase.DatabaseError.sql("模拟 BUSY #\(i)"))
        }
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 1)

        let report = try db.retryPendingSpaceAssignments(maxAttempts: 5)
        XCTAssertEqual(report.abandoned, 1)
        XCTAssertEqual(report.retried, 0)
        XCTAssertEqual(try db.count("space_turns"), 0, "放弃之后不会自己再判")

        let status = try db.spaceAssignmentRetryStatus(maxAttempts: 5)
        XCTAssertEqual(status.pending, 1)
        XCTAssertEqual(status.abandoned, 1, "放弃的轮要能在界面上数出来")
        XCTAssertTrue(status.lastError?.contains("模拟 BUSY") == true)

        // Human "replay": count to zero, backoff cleared, so the backfill finally happens.
        XCTAssertEqual(try db.resetSpaceAssignmentRetries(), 1)
        let retried = try db.retryPendingSpaceAssignments()
        XCTAssertEqual(retried.succeeded, 1)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0)
        XCTAssertEqual(try db.turnGapCounts().rooms, 0)
    }

    /// A full rebuild covers every turn with a digest and clears the queue too.
    ///
    /// The other half: **orphans outside the queue** (digest, no ownership, not queued) cannot be
    /// reached by queue replay alone; queue them first (tool digests, power-loss rows).
    func testOrphanDigestIsEnqueuedThenAssigned() throws {
        let (url, db) = try open("orphan")
        defer { db.close(); cleanup(url) }
        // seedTurn writes only the digest, no todo: exactly the "orphan" shape.
        try seedTurn(db, session: "s1", turn: 1)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0, "队列里本来没有它")
        XCTAssertEqual(try db.turnGapCounts().rooms, 1, "但第五项看得见它")

        XCTAssertEqual(try db.enqueueDigestsWithoutRoom(), 1)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 1)
        // Idempotent: adding again does not create a second row.
        XCTAssertEqual(try db.enqueueDigestsWithoutRoom(), 0)

        let report = try db.retryPendingSpaceAssignments()
        XCTAssertEqual(report.succeeded, 1)
        XCTAssertEqual(try db.turnGapCounts().rooms, 0)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0)
    }

    /// LIMIT must apply to orphans "not yet queued", not take the first N then ignore conflicts.
    /// Otherwise the first N queue rows get re-picked every call and later orphans never get in.
    func testOrphanEnqueueSkipsAlreadyQueuedRowsBeforeLimit() throws {
        let (url, db) = try open("orphan-enqueue-page")
        defer { db.close(); cleanup(url) }
        for turn in 1...4 {
            try seedTurn(db, session: "s1", turn: turn)
        }
        for turn in 1...2 {
            try db.recordSpaceAssignmentFailure(
                sessionID: "s1", turnIndex: turn,
                error: ESISDatabase.DatabaseError.sql("已有待办"))
        }

        XCTAssertEqual(try db.enqueueDigestsWithoutRoom(limit: 2), 2)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 4)
        XCTAssertEqual(
            try firstValue(url, """
            SELECT COUNT(*) FROM space_assignment_retry
             WHERE session_id='s1' AND turn_index IN (3,4);
            """),
            "2", "LIMIT 窗口应越过已入队的 1、2，继续捞取 3、4")

        XCTAssertEqual(try db.enqueueDigestsWithoutRoom(limit: 2), 0,
                       "所有孤儿已入队后，重复扫描必须幂等")
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 4)
    }

    /// The retry queue can build up across many turns; each heartbeat handles a bounded batch.
    /// Given-up and not-yet-due rows must be excluded before LIMIT, not block later due turns.
    func testRetryBatchIsBoundedAndMakesProgressPastAbandonedRows() throws {
        let (url, db) = try open("retry-batch")
        defer { db.close(); cleanup(url) }
        let start = Date()

        for turn in 1...10 {
            try seedTurn(db, session: "s1", turn: turn)
            let failures = turn <= 2 ? 5 : 1
            for _ in 0..<failures {
                try db.recordSpaceAssignmentFailure(
                    sessionID: "s1", turnIndex: turn,
                    error: ESISDatabase.DatabaseError.sql("批次测试失败"),
                    now: start)
            }
        }

        let due = start.addingTimeInterval(3600)
        let first = try db.retryPendingSpaceAssignments(
            maxAttempts: 5, maxRows: 3, now: due)
        XCTAssertEqual(first.abandoned, 2)
        XCTAssertEqual(first.deferred, 0)
        XCTAssertEqual(first.retried, 3, "单次调用不能超过 maxRows")
        XCTAssertEqual(first.succeeded, 3)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 7)

        let second = try db.retryPendingSpaceAssignments(
            maxAttempts: 5, maxRows: 3, now: due)
        XCTAssertEqual(second.retried, 3, "下一批应继续向后推进")
        XCTAssertEqual(second.succeeded, 3)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 4)

        let third = try db.retryPendingSpaceAssignments(
            maxAttempts: 5, maxRows: 3, now: due)
        XCTAssertEqual(third.retried, 2)
        XCTAssertEqual(third.succeeded, 2)
        XCTAssertEqual(third.abandoned, 2)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 2)
    }

    func testOrphanEnqueueRejectsNegativeLimit() throws {
        let (url, db) = try open("orphan-negative-limit")
        defer { db.close(); cleanup(url) }
        try seedTurn(db, session: "s1", turn: 1)

        XCTAssertThrowsError(try db.enqueueDigestsWithoutRoom(limit: -1))
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0,
                       "a negative SQLite LIMIT must not turn the bounded enqueue into an unbounded one")
    }

    func testOrphanEnqueueCapsVeryLargeLimit() throws {
        let (url, db) = try open("orphan-large-limit")
        defer { db.close(); cleanup(url) }
        _ = try db.assignTurnSpaces(dryRun: true)
        try seedTurn(db, session: "bulk", turn: 1)

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        guard let handle else { XCTFail("database handle"); return }
        defer { sqlite3_close_v2(handle) }
        let sql = """
        WITH RECURSIVE seq(n) AS (
            SELECT 2 UNION ALL SELECT n + 1 FROM seq WHERE n < 4097
        )
        INSERT INTO turn_digests(session_id, turn_index, digest, keywords, created_at)
        SELECT 'bulk', n, 'digest', 'vericarry', '2026-11-13T00:00:00Z' FROM seq;
        """
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "sqlite rc=\\(rc)"
            sqlite3_free(error)
            XCTFail("bulk seed failed: \\(message)")
            return
        }

        XCTAssertEqual(try db.enqueueDigestsWithoutRoom(limit: Int.max), 4_096)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 4_096)
    }

    func testRetryReportCountsRowsThatReachAttemptCapDuringThisBatch() throws {
        let (url, db) = try open("retry-report-final-attempt")
        defer { db.close(); cleanup(url) }
        _ = try db.assignTurnSpaces(dryRun: true)
        try seedTurn(db, session: "s1", turn: 1)
        let start = Date()
        for _ in 0..<4 {
            try db.recordSpaceAssignmentFailure(
                sessionID: "s1", turnIndex: 1,
                error: ESISDatabase.DatabaseError.sql("pre-final failure"), now: start)
        }

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        guard let handle else { XCTFail("database handle"); return }
        defer { sqlite3_close_v2(handle) }
        let trigger = """
        CREATE TRIGGER fail_space_turn_insert
        BEFORE INSERT ON space_turns
        BEGIN
            SELECT RAISE(ABORT, 'injected assignment failure');
        END;
        """
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, trigger, nil, nil, &error)
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "sqlite rc=\\(rc)"
            sqlite3_free(error)
            XCTFail("trigger setup failed: \\(message)")
            return
        }

        let report = try db.retryPendingSpaceAssignments(
            maxAttempts: 5, now: start.addingTimeInterval(3_600))
        XCTAssertEqual(report.retried, 1)
        XCTAssertEqual(report.stillPending, 1)
        XCTAssertEqual(report.abandoned, 1,
                       "the final failed attempt reaches the cap in this call")
        XCTAssertEqual(try db.spaceAssignmentRetryStatus().abandoned, 1)
    }

    func testFullRebuildClearsQueue() throws {
        let (url, db) = try open("rebuild-clears")
        defer { db.close(); cleanup(url) }
        try seedTurn(db, session: "s1", turn: 1)
        try db.recordSpaceAssignmentFailure(
            sessionID: "s1", turnIndex: 1,
            error: ESISDatabase.DatabaseError.sql("模拟 BUSY"))

        let rebuild = try db.assignTurnSpaces()
        XCTAssertEqual(rebuild.rowsWritten, 1)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0)
        XCTAssertEqual(try db.turnGapCounts().rooms, 0)
    }


    func testCorrectionClearsAssignedRoomAndPendingRetryArtifacts() throws {
        let (url, db) = try open("correction-clears-room-state")
        defer { db.close(); cleanup(url) }
        _ = try db.assignTurnSpaces(dryRun: true)
        try seedTurn(db, session: "s1", turn: 1)
        try seedTurn(db, session: "s1", turn: 2)

        _ = try db.assignTurnSpace(sessionID: "s1", turnIndex: 1)
        try db.recordSpaceAssignmentFailure(
            sessionID: "s1", turnIndex: 2,
            error: ESISDatabase.DatabaseError.sql("pending before correction"))
        XCTAssertEqual(try db.count("space_turns"), 1)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 1)

        let first = try db.correctChatMessage(
            sessionID: "s1", requestID: "r1", role: "user",
            correctedText: "更正后的第一轮问题", reason: "source correction",
            actor: "test")
        let second = try db.correctChatMessage(
            sessionID: "s1", requestID: "r2", role: "user",
            correctedText: "更正后的第二轮问题", reason: "source correction",
            actor: "test")

        XCTAssertEqual(first.invalidatedTurnIndex, 1)
        XCTAssertEqual(second.invalidatedTurnIndex, 2)
        XCTAssertEqual(try db.count("turn_digests"), 0)
        XCTAssertEqual(try db.count("turn_keywords"), 0)
        XCTAssertEqual(try db.count("space_turns"), 0,
                       "a corrected source must not retain its former room")
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0,
                       "a corrected source must not retain a retry intent")
    }

    func testFetchedRetryCannotRestoreRoomAfterConcurrentCorrection() throws {
        let (url, db) = try open("correction-after-retry-fetch")
        defer { db.close(); cleanup(url) }
        _ = try db.assignTurnSpaces(dryRun: true)
        try seedTurn(db, session: "s1", turn: 1)
        let earlier = Date().addingTimeInterval(-3_600)
        try db.recordSpaceAssignmentFailure(
            sessionID: "s1", turnIndex: 1,
            error: ESISDatabase.DatabaseError.sql("pending before retry"),
            now: earlier)

        db.beforeSpaceAssignmentRetryAttemptForTesting = { session, turn in
            XCTAssertEqual(session, "s1")
            XCTAssertEqual(turn, 1)
            _ = try? db.correctChatMessage(
                sessionID: session, requestID: "r\(turn)", role: "user",
                correctedText: "重试批次读取后发生的更正", reason: "concurrent correction",
                actor: "test")
            // A late failure callback from that same worker must not re-enqueue
            // a turn whose digest was removed by the correction transaction.
            try? db.recordSpaceAssignmentFailure(
                sessionID: session, turnIndex: turn,
                error: ESISDatabase.DatabaseError.sql("late retry failure"))
        }

        let report = try db.retryPendingSpaceAssignments(now: Date())
        db.beforeSpaceAssignmentRetryAttemptForTesting = nil

        XCTAssertEqual(report.retried, 1)
        XCTAssertEqual(report.succeeded, 0,
                       "a stale source is not a successful room assignment")
        XCTAssertEqual(report.staleDiscarded, 1)
        XCTAssertEqual(report.stillPending, 0)
        XCTAssertEqual(try db.count("turn_digests"), 0)
        XCTAssertEqual(try db.count("space_turns"), 0)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0,
                       "the worker must not resurrect a retry row after correction")
    }

    func testCorrectionBetweenAssignmentFailureAndRetryReceiptIsReportedAsStale() throws {
        let (url, db) = try open("correction-during-retry-failure")
        defer { db.close(); cleanup(url) }
        _ = try db.assignTurnSpaces(dryRun: true)
        try seedTurn(db, session: "s1", turn: 1)
        let earlier = Date().addingTimeInterval(-3_600)
        try db.recordSpaceAssignmentFailure(
            sessionID: "s1", turnIndex: 1,
            error: ESISDatabase.DatabaseError.sql("pending before retry"),
            now: earlier)

        try runRawSQL(url, """
        CREATE TRIGGER fail_retry_assignment_insert
        BEFORE INSERT ON space_turns
        BEGIN
            SELECT RAISE(ABORT, 'injected retry assignment failure');
        END;
        """)

        db.beforeSpaceAssignmentFailureRecordForTesting = { session, turn in
            let concurrentDB: ESISDatabase
            do {
                concurrentDB = try ESISDatabase(url: url)
            } catch {
                XCTFail("could not open correction connection: \(error)")
                return
            }
            defer { concurrentDB.close() }
            do {
                _ = try concurrentDB.correctChatMessage(
                    sessionID: session, requestID: "r\(turn)", role: "user",
                    correctedText: "分配失败后、回执写入前完成更正",
                    reason: "retry race", actor: "concurrent-correction")
            } catch {
                XCTFail("concurrent correction failed: \(error)")
            }
        }

        let report = try db.retryPendingSpaceAssignments(now: Date())
        db.beforeSpaceAssignmentFailureRecordForTesting = nil

        XCTAssertEqual(report.retried, 1)
        XCTAssertEqual(report.succeeded, 0)
        XCTAssertEqual(report.staleDiscarded, 1,
                       "a correction in the failure/receipt gap discards the retry")
        XCTAssertEqual(report.stillPending, 0,
                       "stale work must not be reported as pending")
        XCTAssertEqual(try db.count("turn_digests"), 0)
        XCTAssertEqual(try db.count("space_turns"), 0)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0)
    }

    func testFullRebuildRemovesDigestlessLegacyRoomAssignments() throws {
        let (url, db) = try open("rebuild-removes-digestless-assignment")
        defer { db.close(); cleanup(url) }
        try seedTurn(db, session: "s1", turn: 1)
        _ = try db.assignTurnSpace(sessionID: "s1", turnIndex: 1)
        XCTAssertEqual(try db.count("space_turns"), 1)

        // Simulate residue written by an older build before digest invalidation
        // began cleaning space assignments and retry rows together.
        try runRawSQL(url, """
        DELETE FROM turn_digests WHERE session_id='s1' AND turn_index=1;
        INSERT INTO space_assignment_retry(
            session_id, turn_index, attempts, last_error, failed_at, next_attempt_at)
        VALUES('s1', 1, 1, 'legacy stale retry', '0', '0');
        """)
        XCTAssertEqual(try db.count("space_turns"), 1)
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 1)

        let report = try db.assignTurnSpaces()
        XCTAssertEqual(report.turns, 0)
        XCTAssertEqual(try db.count("space_turns"), 0,
                       "a full rebuild must discard assignments with no source digest")
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 0)
    }

    // MARK: - #189 failure reason classification (classifier in contract pkg, asserted directly)

    func testFailureReasonVocabulary() {
        XCTAssertEqual(
            DigestRepairReceipt.FailureReason.describe(
                DigestRepairReceipt.DigestionError.badFormat),
            "格式不合")
        XCTAssertEqual(
            DigestRepairReceipt.FailureReason.describe(
                NSError(domain: "TurnDigest", code: 1)),
            "HTTP：模型返回非 200")
        XCTAssertEqual(
            DigestRepairReceipt.FailureReason.describe(
                NSError(domain: "TurnDigest", code: 2)),
            "HTTP：模型返回里没有 content")
        XCTAssertTrue(
            DigestRepairReceipt.FailureReason.describe(
                URLError(.cannotConnectToHost)).hasPrefix("HTTP："),
            "其余错误保底归 HTTP，不吞原因；stopped/yielded 不走这里，"
                + "由回执的 stoppedAt/yielded 单独表达")
    }

    // MARK: - helpers

    /// Run deliberately raw SQL to construct legacy/corrupt rows outside product APIs.
    private func runRawSQL(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "SpaceAssignmentRetryTests", code: Int(openRC))
        }
        defer { sqlite3_close_v2(handle) }
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "sqlite rc=\(rc)"
            sqlite3_free(error)
            throw NSError(
                domain: "SpaceAssignmentRetryTests", code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    /// Read a string over a bare connection to assert columns the test must not know via the API.
    private func firstValue(_ url: URL, _ sql: String) throws -> String? {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close_v2(handle) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, sql, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Whether `sqlite_master` has the table. Ask on a bare connection, not the object under test.
    private func tableExists(_ url: URL, _ name: String) -> Bool {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK
        else { return false }
        defer { sqlite3_close_v2(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(
            handle,
            "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name=?;",
            -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, nil)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
        return sqlite3_column_int64(stmt, 0) > 0
    }
}

final class SpaceManagementErrorPropagationTests: XCTestCase {
    private func tempURL(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vericarry-space-errors-\(name)-\(UUID().uuidString).sqlite3")
    }

    private func open(_ name: String) throws -> (URL, ESISDatabase) {
        let url = tempURL(name)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        // Create the lazily-owned room schema, including spaces.axis and space_turns.
        _ = try db.assignTurnSpaces(dryRun: true)
        return (url, db)
    }

    private func cleanup(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    private func setAxis(_ url: URL, spaceID: String, axis: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let handle else {
            throw NSError(domain: "SpaceManagementErrorPropagationTests", code: 1)
        }
        defer { sqlite3_close_v2(handle) }
        let sql = "UPDATE spaces SET axis='\(axis)' WHERE space_id='\(spaceID)';"
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        if rc != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "sqlite rc=\(rc)"
            sqlite3_free(error)
            throw NSError(
                domain: "SpaceManagementErrorPropagationTests", code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    func testSpaceDeletionTargetPropagatesCandidateAxisReadFailure() throws {
        let (url, db) = try open("delete-target")
        defer { db.close(); cleanup(url) }
        let source = try db.createSpace(title: "source")
        let target = try db.createSpace(title: "same-axis target")
        try setAxis(url, spaceID: source.spaceID, axis: "project")
        try setAxis(url, spaceID: target.spaceID, axis: "project")

        db.beforeSpaceAxisLookupForTesting = { candidateID in
            if candidateID == target.spaceID {
                throw ESISDatabase.DatabaseError.sql("injected candidate-axis read failure")
            }
        }
        XCTAssertThrowsError(try db.spaceDeletionTarget(for: source.spaceID),
                             "A failed axis read must not silently choose a fallback target")
    }

    func testMergeSpacePropagatesAbsorbedTurnCountFailureAndRollsBack() throws {
        let (url, db) = try open("merge-count")
        defer { db.close(); cleanup(url) }
        let source = try db.createSpace(title: "source")
        let target = try db.createSpace(title: "target")
        db.beforeMergeSpaceAbsorbedCountForTesting = {
            throw ESISDatabase.DatabaseError.sql("injected absorbed-count failure")
        }

        XCTAssertThrowsError(try db.mergeSpace(source: source.spaceID, into: target.spaceID))
        XCTAssertNotNil(try db.space(id: source.spaceID),
                        "The failed transaction must leave the source room intact")
        XCTAssertNotNil(try db.space(id: target.spaceID))
    }
}


// MARK: - SQLite result-code preservation for assignment writes

final class SpaceAssignmentSQLiteErrorPropagationTests: XCTestCase {
    private func tempURL(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vericarry-space-sqlite-errors-\(name)-\(UUID().uuidString).sqlite3")
    }

    private func open(_ name: String) throws -> (URL, ESISDatabase) {
        let url = tempURL(name)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        _ = try db.assignTurnSpaces(dryRun: true)
        return (url, db)
    }

    private func cleanup(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    private func seedTurn(_ db: ESISDatabase, session: String = "s1") throws {
        let question = "assignment source"
        let answer = "VeriCarry HTTPServer"
        try db.recordExternalTurn(
            sessionID: session, provider: "local", requestID: "r1",
            userText: question, model: nil, createdAt: Date())
        try db.recordExternalResponse(
            sessionID: session, provider: "local", requestID: "r1",
            assistantText: answer, model: nil, createdAt: Date())
        try db.recordTurnIndex(sessionID: session, turnIndex: 1,
                               requestID: "r1", at: Date())
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 1, digest: "assignment digest",
            keywords: "vericarry HTTPServer",
            expectedQuestionSHA256: TurnDigestText.sourceSHA256(question),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256(answer))
    }

    private func installTrigger(_ url: URL, sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(
                domain: "SpaceAssignmentSQLiteErrorPropagationTests",
                code: Int(openRC),
                userInfo: [NSLocalizedDescriptionKey: "trigger database open failed"])
        }
        defer { sqlite3_close_v2(handle) }
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        if rc != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "sqlite rc=\(rc)"
            sqlite3_free(error)
            throw NSError(
                domain: "SpaceAssignmentSQLiteErrorPropagationTests",
                code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func assertConstraintFailure(
        _ error: Error, file: StaticString = #file, line: UInt = #line
    ) {
        guard let databaseError = error as? ESISDatabase.DatabaseError,
              case let .executionFailure(primary, extended, message) = databaseError else {
            XCTFail("expected typed SQLite execution failure, got \(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(primary, SQLITE_CONSTRAINT, file: file, line: line)
        // SQLITE_CONSTRAINT_TRIGGER is the C macro expansion
        // (SQLITE_CONSTRAINT | (7 << 8)); Swift's importer does not expose it.
        XCTAssertEqual(extended, Int32(1811), file: file, line: line)
        XCTAssertTrue(message.contains("injected"), message, file: file, line: line)
    }

    func testAssignTurnSpaceInsertPreservesSQLiteConstraintCodes() throws {
        let (url, db) = try open("single-insert")
        defer { db.close(); cleanup(url) }
        try seedTurn(db)
        _ = try db.assignTurnSpace(sessionID: "s1", turnIndex: 1)
        let previousAssignmentCount = try db.count("space_turns")
        XCTAssertGreaterThan(previousAssignmentCount, 0,
                             "the rollback regression needs an existing assignment")
        try installTrigger(url, sql: """
        CREATE TRIGGER fail_single_space_turn_insert
        BEFORE INSERT ON space_turns
        BEGIN
            SELECT RAISE(ABORT, 'injected single assignment insert');
        END;
        """)

        XCTAssertThrowsError(try db.assignTurnSpace(sessionID: "s1", turnIndex: 1)) {
            assertConstraintFailure($0)
        }
        XCTAssertEqual(
            try db.count("space_turns"), previousAssignmentCount,
            "the failed single-turn replacement must restore the previous assignment")
    }

    func testAssignTurnSpacesInsertPreservesSQLiteConstraintCodes() throws {
        let (url, db) = try open("bulk-insert")
        defer { db.close(); cleanup(url) }
        try seedTurn(db)
        _ = try db.assignTurnSpaces()
        let previousAssignmentCount = try db.count("space_turns")
        XCTAssertGreaterThan(previousAssignmentCount, 0,
                             "the rollback regression needs an existing assignment")
        try installTrigger(url, sql: """
        CREATE TRIGGER fail_bulk_space_turn_insert
        BEFORE INSERT ON space_turns
        BEGIN
            SELECT RAISE(ABORT, 'injected bulk assignment insert');
        END;
        """)

        XCTAssertThrowsError(try db.assignTurnSpaces()) {
            assertConstraintFailure($0)
        }
        XCTAssertEqual(
            try db.count("space_turns"), previousAssignmentCount,
            "the failed full rebuild must restore its previous assignments")
    }

    func testAssignTurnSpacesRetryDeletePreservesSQLiteCodesAndRollsBack() throws {
        let (url, db) = try open("retry-delete")
        defer { db.close(); cleanup(url) }
        try seedTurn(db)
        try db.recordSpaceAssignmentFailure(
            sessionID: "s1", turnIndex: 1,
            error: NSError(domain: "injected", code: 1))
        try installTrigger(url, sql: """
        CREATE TRIGGER fail_retry_queue_delete
        BEFORE DELETE ON space_assignment_retry
        BEGIN
            SELECT RAISE(ABORT, 'injected retry queue delete');
        END;
        """)

        XCTAssertThrowsError(try db.assignTurnSpaces()) {
            assertConstraintFailure($0)
        }
        XCTAssertEqual(try db.count("space_turns"), 0,
                       "the failed final queue clear must roll back the preceding rebuild")
        XCTAssertEqual(try db.pendingSpaceAssignmentRetries(), 1,
                       "the retry intent must survive the failed rebuild")
    }
    private func assertTooBigBindingFailure(
        _ error: Error, file: StaticString = #file, line: UInt = #line
    ) {
        guard let databaseError = error as? ESISDatabase.DatabaseError,
              case let .executionFailure(primary, extended, _) = databaseError else {
            XCTFail("expected typed SQLite binding failure, got \(error)", file: file, line: line)
            return
        }
        XCTAssertEqual(primary, SQLITE_TOOBIG, file: file, line: line)
        XCTAssertEqual(extended, SQLITE_TOOBIG, file: file, line: line)
    }

    func testAssignTurnSpaceBindingFailureFinalizesStatementAndRollsBack() throws {
        let (url, db) = try open("single-bind-cleanup")
        defer { db.close(); cleanup(url) }
        try seedTurn(db)
        _ = try db.assignTurnSpace(sessionID: "s1", turnIndex: 1)
        let previousAssignments = try db.count("space_turns")
        let baselineStatements = db.preparedStmtCountForTesting()

        var previousLimit: Int32?
        db.beforeSpaceAssignmentInsertBindingsForTesting = {
            previousLimit = db.setSQLiteLenLimitForTesting(1)
        }
        XCTAssertThrowsError(
            try db.assignTurnSpace(sessionID: "s1", turnIndex: 1)
        ) {
            assertTooBigBindingFailure($0)
        }
        db.beforeSpaceAssignmentInsertBindingsForTesting = nil
        if let previousLimit { _ = db.setSQLiteLenLimitForTesting(previousLimit) }

        XCTAssertNotNil(previousLimit, "the binding failure hook must run")
        XCTAssertEqual(db.preparedStmtCountForTesting(), baselineStatements,
                       "the INSERT statement must be finalized after bind failure")
        XCTAssertEqual(try db.count("space_turns"), previousAssignments,
                       "failed replacement must roll back to the prior assignment")
    }

    func testAssignTurnSpacesBindingFailureFinalizesStatementAndRollsBack() throws {
        let (url, db) = try open("bulk-bind-cleanup")
        defer { db.close(); cleanup(url) }
        try seedTurn(db)
        _ = try db.assignTurnSpaces()
        let previousAssignments = try db.count("space_turns")
        let baselineStatements = db.preparedStmtCountForTesting()

        var previousLimit: Int32?
        db.beforeSpaceAssignmentInsertBindingsForTesting = {
            previousLimit = db.setSQLiteLenLimitForTesting(1)
        }
        XCTAssertThrowsError(try db.assignTurnSpaces()) {
            assertTooBigBindingFailure($0)
        }
        db.beforeSpaceAssignmentInsertBindingsForTesting = nil
        if let previousLimit { _ = db.setSQLiteLenLimitForTesting(previousLimit) }

        XCTAssertNotNil(previousLimit, "the binding failure hook must run")
        XCTAssertEqual(db.preparedStmtCountForTesting(), baselineStatements,
                       "the bulk INSERT statement must be finalized after bind failure")
        XCTAssertEqual(try db.count("space_turns"), previousAssignments,
                       "failed rebuild must roll back to the prior assignments")
    }

}
