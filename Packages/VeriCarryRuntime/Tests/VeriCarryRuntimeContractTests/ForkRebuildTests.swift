import XCTest

@testable import VeriCarryRuntimeContract

/// Prefix rebuild: the fork point rebuilds context from settled turns. The renderer only ensures:
/// new turn first, old turns after, pointer alongside; it rewrites no row.
final class ForkRebuildTests: XCTestCase {
    private func rows(_ count: Int, digestChars: Int = 30) -> [(turn: Int, digest: String)] {
        (1...count).map { turn in
            let body = String(repeating: "字", count: digestChars)
            return (turn: turn, digest: "问题：t\(turn)。回答要点：\(body) {note\(turn)}")
        }
    }

    func testEmptyIsNil() {
        XCTAssertNil(ESISDatabase.renderForkRebuild([], maxChars: 1000))
    }

    func testHeaderCountsAndOldestFirst() {
        let report = ESISDatabase.renderForkRebuild(rows(3), maxChars: 4000)
        let lines = report!.block.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines[0], ESISDatabase.forkRebuildHeader)
        XCTAssertTrue(lines[1].hasPrefix("t1 "))
        XCTAssertTrue(lines[3].hasPrefix("t3 "))
        XCTAssertEqual(report!.turns, 3)
        XCTAssertEqual(report!.firstTurn, 1)
        XCTAssertEqual(report!.lastTurn, 3)
    }

    /// The first line is constant: on increment it attaches verbatim after the old block; a varying
    /// that varies with turns breaks the prefix inside the block.
    func testHeaderIsConstantAcrossBuilds() {
        let first = ESISDatabase.renderForkRebuild(rows(2), maxChars: 4000)!
        let later = ESISDatabase.renderForkRebuild(rows(5), maxChars: 4000)!
        XCTAssertEqual(
            first.block.split(separator: "\n").first,
            later.block.split(separator: "\n").first)
    }

    /// Status header (cwd / last step / running) follows the constant header; the tail drops.
    func testStateHeadRidesUnderHeader() {
        let report = ESISDatabase.renderForkRebuild(
            rows(2), maxChars: 4000,
            stateHead: ["cwd=/tmp/x", "在跑：exec_command"], coveredThrough: 9)!
        let lines = report.block.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines[0], ESISDatabase.forkRebuildHeader)
        XCTAssertEqual(lines[1], "cwd=/tmp/x")
        XCTAssertEqual(lines[2], "在跑：exec_command")
        XCTAssertTrue(lines[3].hasPrefix("t1 "))
        XCTAssertEqual(report.coveredThrough, 9)
    }

    /// With only a status header, no settled turns, the block still holds: fork keeps live facts.
    func testStateOnlyBlockIsValid() {
        let report = ESISDatabase.renderForkRebuild(
            [], maxChars: 4000, stateHead: ["cwd=/tmp/x"])!
        XCTAssertEqual(report.block, ESISDatabase.forkRebuildHeader + "\ncwd=/tmp/x")
        XCTAssertEqual(report.turns, 0)
    }

    func testBudgetDropsOldestKeepsNewest() {
        let report = ESISDatabase.renderForkRebuild(rows(5), maxChars: 120)
        let lines = report!.block.split(separator: "\n").map(String.init)
        XCTAssertGreaterThanOrEqual(report!.turns, 1)
        XCTAssertLessThan(report!.turns, 5)
        XCTAssertTrue(lines.last!.hasPrefix("t5 "), "最新一轮必须在")
        XCTAssertFalse(report!.block.contains("\nt1 "), "预算不够时最旧的先出")
    }

    func testOneOversizedLineStillRenders() {
        let report = ESISDatabase.renderForkRebuild(rows(1, digestChars: 400), maxChars: 80)
        XCTAssertEqual(report?.turns, 1)
        XCTAssertTrue(report!.block.contains("t1 "))
    }

    // Client compaction round-trips settle as ledger turns (the compaction call, plus the
    // continuation turn treating the summary as a question). Session 01a24438: 13/36 turns, 66%
    // of digest bytes were such artifacts. Rebuild user turns only, or 6,000 chars of budget leak.
    func testCompactionArtifactsAreNotRendered() {
        let rows: [(turn: Int, digest: String)] = [
            (1, "问题：问一。回答要点：答一。"),
            (2, "问题：You are performing a CONTEXT CHECKPOINT COMPACTION。回答要点：# 交接。"),
            (3, "问题：Another language model started to solve this problem。回答要点：续。"),
            (4, "问题：问二。回答要点：答二。"),
        ]
        let report = ESISDatabase.renderForkRebuild(rows, maxChars: 6000)!
        XCTAssertFalse(report.block.contains("CONTEXT CHECKPOINT"))
        XCTAssertFalse(report.block.contains("Another language model"))
        XCTAssertTrue(report.block.contains("问一") && report.block.contains("问二"))
        XCTAssertEqual(report.turns, 2)
        XCTAssertEqual(report.firstTurn, 1)
        XCTAssertEqual(report.lastTurn, 4)
    }

    /// Over `maxTurns`, settled turns keep the newest: the water mark moves to the latest
    /// digest, so turns not fetched this time never come back — a wrong pick loses history.
    func testOverLimitBuildKeepsTheNewestTurns() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-fork-rebuild-\(UUID().uuidString).sqlite3")
        let db = try ESISDatabase(url: url)
        defer {
            db.close()
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix)) }
        }
        try db.runMigrations()
        let session = "fork-over-limit"
        for turn in 1...5 {
            try db.recordTurnDigest(
                sessionID: session, turnIndex: turn,
                digest: "问题：问\(turn)。回答要点：答\(turn)。", keywords: "")
        }
        let report = try XCTUnwrap(try db.forkRebuildBlock(sessionID: session, maxTurns: 3))
        XCTAssertEqual(report.firstTurn, 3)
        XCTAssertEqual(report.lastTurn, 5)
        XCTAssertEqual(report.coveredThrough, 5)
        XCTAssertFalse(report.block.contains("答2"), "最旧的先出")
    }
}
