import XCTest

@testable import VeriCarry

/// `DigestPrefixCompaction` is a pure enum: no isolation roots, no model, no
/// server. Kept out of `DigestPrefixSubstitutionTests` because that class
/// XCTSkips without the three isolated roots — these must run anywhere.
final class DigestPrefixCompactionPureTests: XCTestCase {
    /// Grouped brief (owner 2026-12-03): not one entry per digest line. Consecutive turns in
    /// the same mid-filter topic merge into one sub-item; details stay in digest and IS text.
    func testCompactionBriefGroupsConsecutiveTurnsOfOneTopic() {
        let entries: [(turnIndex: Int, digest: String, group: String?)] = [
            (1, "看了构建脚本", "a"), (2, "跑了 dmg 打包", "a"), (3, "检查钩子", "a"),
            (4, "换了话题：检索排序", "b"),
            (5, "单独一轮", nil),
        ]
        let brief = DigestPrefixCompaction.brief(entries, budgetChars: 800)
        XCTAssertTrue(brief.contains("t1–t3: "), "同话题连续三轮合成一个子项")
        XCTAssertTrue(brief.contains("t4: "), "单轮子项不成区间")
        XCTAssertTrue(brief.contains("t5: "), "无分段键的轮次仍各自成项")
        XCTAssertFalse(brief.contains("t2: "), "子项内不再逐轮出行")
        XCTAssertEqual(brief, DigestPrefixCompaction.brief(entries, budgetChars: 800),
                       "deterministic")
        XCTAssertLessThanOrEqual(brief.count, 820, "预算仍是硬上限")
    }

    /// With no semantic layer (no segment keys) a session falls back verbatim; prefixes unchanged.
    func testCompactionBriefWithoutGroupsKeepsTheOldShape() {
        let digests = (1...3).map { (turnIndex: $0, digest: "第\($0)轮结论") }
        XCTAssertEqual(
            DigestPrefixCompaction.brief(digests, budgetChars: 500),
            "t1: 第1轮结论\nt2: 第2轮结论\nt3: 第3轮结论")
    }

    /// Budget <=0 meant "uncapped" before: the grouped path must not turn it into an empty string.
    func testCompactionBriefBudgetZeroNeverTruncates() {
        let long = String(repeating: "x", count: 100)
        let brief = DigestPrefixCompaction.brief(
            [(turnIndex: 1, digest: long, group: "a"),
             (turnIndex: 2, digest: long, group: "a")],
            budgetChars: 0)
        XCTAssertEqual(brief.components(separatedBy: long).count - 1, 2)
        XCTAssertFalse(brief.hasSuffix("…"))
    }

    /// A round that adds nothing new must not spend the group budget twice.
    func testCompactionBriefDoesNotRepeatARoundThatSaidNothingNew() {
        let same = "已发完，等回复"
        let entries: [(turnIndex: Int, digest: String, group: String?)] = [
            (1, same, "a"), (2, same, "a"), (3, "换了方向：改 brief", "a"),
        ]
        let brief = DigestPrefixCompaction.brief(entries, budgetChars: 800)
        XCTAssertEqual(brief.components(separatedBy: same).count - 1, 1)
        XCTAssertTrue(brief.contains("改 brief"), "the round that did say something stays")
    }

    /// The budget is a hard cap for the whole brief, not a per-item target:
    /// enough groups used to overrun it through the flat 60-Character floor.
    func testCompactionBriefHoldsTheBudgetWithManyGroups() {
        let entries: [(turnIndex: Int, digest: String, group: String?)] = (1...60).map {
            ($0, "第\($0)轮结论" + String(repeating: "文", count: 30), "g\($0)")
        }
        for budget in [1, 50, 400, 800] {
            let brief = DigestPrefixCompaction.brief(entries, budgetChars: budget)
            XCTAssertLessThanOrEqual(brief.count, budget, "budget=\(budget): \(brief)")
        }
    }

    /// A skipped turn (no digest) breaks the run: a group must not print
    /// `t1–t3` when t2 is not part of it.
    func testCompactionBriefGroupRangeRequiresConsecutiveTurns() {
        let entries: [(turnIndex: Int, digest: String, group: String?)] = [
            (1, "第一轮结论", "a"), (3, "第三轮结论", "a"),
        ]
        let brief = DigestPrefixCompaction.brief(entries, budgetChars: 800)
        XCTAssertTrue(brief.contains("t1: "), brief)
        XCTAssertTrue(brief.contains("t3: "), brief)
        XCTAssertFalse(brief.contains("t1–t3"), brief)
    }

    /// The anchor line is cut at `、` seams, never inside a token: a half
    /// `X-1001` would be a different fact under a verbatim label.
    func testCompactionBriefAnchorStopsAtATokenSeam() {
        let facts = (1...40).map { "X-\(1000 + $0)" }
        let brief = DigestPrefixCompaction.brief(
            [(turnIndex: 1, digest: facts.joined(separator: "、"), group: "a")],
            budgetChars: 120)
        let line = brief.components(separatedBy: "\n")[0]
        let label = "事实锚点（逐字保留）："
        XCTAssertTrue(line.hasPrefix(label), line)
        let shown = String(line.dropFirst(label.count)).components(separatedBy: "、")
        XCTAssertFalse(shown.isEmpty, "some facts still lead the brief")
        for token in shown {
            XCTAssertTrue(facts.contains(token), "partial fact \(token)")
        }
        XCTAssertLessThanOrEqual(brief.count, 120)
    }

    /// The accounting is mechanical and uses the same fact list as the brief, so
    /// "kept" cannot quietly come to mean something different from "anchored".
    func testTurnMemoryCountsWhatTheDigestKept() {
        let question = "现场摊铺温度和项目编号是什么？"
        let answer = "摊铺温度 155℃，项目编号 X-9942，监理通知单 JL-3105，质保金 5.5%。"
        let digest = "回答要点：摊铺温度 155℃，项目编号 X-9942。"
        let counts = TurnMemoryAccount.counts(
            question: question, answer: answer, digest: digest)
        XCTAssertEqual(counts.rawChars, question.count + 1 + answer.count)
        XCTAssertEqual(counts.digestChars, digest.count)
        XCTAssertEqual(counts.anchorTotal, 4, "155℃ / X-9942 / JL-3105 / 5.5%")
        XCTAssertEqual(counts.anchorKept, 2, "the notice and the rate were dropped")
    }

    /// Trimming keeps both ends: the conclusion of a round sits at its tail, and
    /// a head-only cut drops the sentence the next round cites.
    func testCompactionBriefKeepsBothEndsWhenATurnOverflowsItsShare() {
        let opening = "开头：先看 release_manifest"
        let closing = "结论：把两处都登记"
        let entries: [(turnIndex: Int, digest: String, group: String?)] = [
            (1, opening + String(repeating: "中", count: 600) + closing, "a"),
            (2, "第二轮", "a"),
        ]
        let brief = DigestPrefixCompaction.brief(entries, budgetChars: 300)
        XCTAssertTrue(brief.contains(opening))
        XCTAssertTrue(brief.contains(closing))
        XCTAssertTrue(brief.contains("…"))
        XCTAssertLessThanOrEqual(brief.count, 320)
    }

    /// A carrier larger than the budget must still produce a brief. Refusing it
    /// sent the longest sessions back to the per-turn chain — off exactly when
    /// compaction mattered — so what is given up is the middle of the quote.
    func testCompactionCarrierBriefSurvivesATightBudget() {
        let source = """
        [L3 source records t2]
        source_id: C60C1378-2740-4B57-9EB9-1F0F4E2AA306
        version: 2
        [/L3 source records t2]
        """
        let digests = [
            (turnIndex: 1, digest: "叙述一"),
            (turnIndex: 2, digest: "叙述二\n" + source),
        ]
        XCTAssertEqual(
            DigestPrefixCompaction.briefPreservingSources(
                digests, sourceBlocks: [source], budgetChars: source.count),
            source, "an exact budget keeps only the complete carrier")

        guard let tight = DigestPrefixCompaction.briefPreservingSources(
            digests, sourceBlocks: [source], budgetChars: source.count - 1)
        else { return XCTFail("one character short must not drop the brief") }
        XCTAssertLessThanOrEqual(tight.count, source.count - 1)
        XCTAssertTrue(tight.hasPrefix("[L3 source records t2]"))
        XCTAssertTrue(tight.hasSuffix("t2]"), "the closing marker sits at the tail")
        XCTAssertTrue(tight.contains("…"))
    }

    /// Two carriers, two digests: each quote lands under its own digest's
    /// turn and the narrative does not repeat the quote it already carries.
    func testCompactionCarrierBriefAlignsEachDigestWithItsOwnSource() {
        let s1 = "[L3 source records t1]\nsource_id: A1\n[/L3 source records t1]"
        let s2 = "[L3 source records t2]\nsource_id: B2\n[/L3 source records t2]"
        let digests = [
            (turnIndex: 1, digest: "叙述一\n" + s1),
            (turnIndex: 2, digest: "叙述二\n" + s2),
        ]
        guard let brief = DigestPrefixCompaction.briefPreservingSources(
            digests, sourceBlocks: [s1, s2], budgetChars: 500)
        else { return XCTFail("both carriers fit the budget") }
        XCTAssertTrue(brief.hasPrefix(s1 + "\n" + s2), brief)
        XCTAssertEqual(brief.components(separatedBy: "source_id: A1").count - 1, 1)
        XCTAssertEqual(brief.components(separatedBy: "source_id: B2").count - 1, 1)
        XCTAssertTrue(brief.contains("t1: 叙述一"), brief)
        XCTAssertTrue(brief.contains("t2: 叙述二"), brief)
        XCTAssertLessThanOrEqual(brief.count, 500)
    }

    /// The three inputs that make `briefPreservingSources` refuse the brief
    /// (the render gate's `l3_source_budget` condition): no carrier block at
    /// all, a non-positive budget, or a budget below the smallest squeeze
    /// (`room > 8`). A workable budget always produces one.
    func testCompactionCarrierBriefRefusesOnlyWithoutCarryableBlock() {
        let source = "[L3 source records t1]\nsource_id: X\n[/L3 source records t1]"
        let digests = [(turnIndex: 1, digest: "叙述一")]
        XCTAssertNil(
            DigestPrefixCompaction.briefPreservingSources(
                digests, sourceBlocks: [], budgetChars: 800))
        XCTAssertNil(
            DigestPrefixCompaction.briefPreservingSources(
                digests, sourceBlocks: [source], budgetChars: 0))
        XCTAssertNil(
            DigestPrefixCompaction.briefPreservingSources(
                digests, sourceBlocks: [source], budgetChars: 1),
            "no room for even a squeezed block")
        XCTAssertNotNil(
            DigestPrefixCompaction.briefPreservingSources(
                digests, sourceBlocks: [source], budgetChars: 800))
    }
}
