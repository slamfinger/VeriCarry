import XCTest

@testable import VeriCarryRuntimeContract

/// The "cut only hit lines" scan of chat candidates (owner 2026-12-03).
///
/// Replaces "split all lines first, then scan each": measured candidate 42.5 MB / 1.21M lines,
/// split 1.17 s, hits only 3%. Numbering, blank lines taking a number, earliest hit in a line,
/// keywords not spanning lines — all four must match split verbatim, or line numbers shift.
final class InformationLoopHitLinesTests: XCTestCase {
    private func fold(_ text: String) -> [UInt8] {
        Array(text.utf8).map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }
    }

    private func buckets(_ keywords: [[UInt8]]) -> [[Int]] {
        var out = [[Int]](repeating: [], count: 256)
        for (index, keyword) in keywords.enumerated() {
            if let first = keyword.first { out[Int(first)].append(index) }
        }
        return out
    }

    func testOnlyHitLinesAreSlicedWithSplitNumbering() {
        let body = "alpha\n\nbeta line\n\ngamma 关键词 here\n"
        let keywords = [fold("关键词")]
        let hits = InfoLoopTextMatcher.hitLines(
            body: body, foldedKeywords: keywords, buckets: buckets(keywords))
        XCTAssertEqual(hits.count, 1, "只有一行命中")
        XCTAssertEqual(hits.first?.lineNo, 5, "空行也占号，与 split 口径一致")
        XCTAssertEqual(hits.first?.line, "gamma 关键词 here")
        XCTAssertEqual(hits.first?.hit, 6, "行内字节偏移：\"gamma \" 六字节")
    }

    func testKeywordCannotCrossLineBoundary() {
        let body = "ab\ncd\n"
        let keywords = [fold("bc")]
        XCTAssertTrue(
            InfoLoopTextMatcher.hitLines(
                body: body, foldedKeywords: keywords, buckets: buckets(keywords)
            ).isEmpty,
            "跨行的字面量不是这一行里的命中")
    }

    func testLastLineWithoutTrailingNewlineIsScanned() {
        let body = "one\ntwo xyz"
        let keywords = [fold("xyz")]
        let hits = InfoLoopTextMatcher.hitLines(
            body: body, foldedKeywords: keywords, buckets: buckets(keywords))
        XCTAssertEqual(hits.map(\.lineNo), [2])
        XCTAssertEqual(hits.first?.line, "two xyz")
        XCTAssertEqual(hits.first?.hit, 4)
    }

    func testFirstHitInLineWinsAndCaseIsFolded() {
        let body = "x\nFoo foo FOO\n"
        let keywords = [fold("foo")]
        let hits = InfoLoopTextMatcher.hitLines(
            body: body, foldedKeywords: keywords, buckets: buckets(keywords))
        XCTAssertEqual(hits.map(\.lineNo), [2])
        XCTAssertEqual(hits.first?.hit, 0, "行里最早的那次命中")
        XCTAssertEqual(hits.first?.line, "Foo foo FOO")
    }

    /// CRLF is one Character: `split(separator: "\n")` does not break inside it, and the byte
    /// walk must not either. Line numbers and "blank lines take a number" still match split.
    func testCRLFNeverEndsALine() {
        let body = "a\r\nb\n\nneedle here\n"
        let crlf = [fold("a\r\nb")]
        let whole = InfoLoopTextMatcher.hitLines(
            body: body, foldedKeywords: crlf, buckets: buckets(crlf))
        XCTAssertEqual(whole.map(\.lineNo), [1], "a\\r\\nb 整行都被 CRLF 词命中")
        XCTAssertEqual(whole.first?.line, "a\r\nb")

        let needle = [fold("needle")]
        let tail = InfoLoopTextMatcher.hitLines(
            body: body, foldedKeywords: needle, buckets: buckets(needle))
        XCTAssertEqual(tail.map(\.lineNo), [3], "中间空行占号")
        XCTAssertEqual(tail.first?.line, "needle here")
    }

    /// Scoring counts only "which keywords appeared", as ICU's `localizedCaseInsensitiveContains`:
    /// ASCII case folding, repeated occurrences of one keyword count once.
    func testKeywordScoreCountsDistinctPresentKeywords() {
        let text = Substring("Foo 中文 foo2 bar")
        XCTAssertEqual(
            InfoLoopTextMatcher.keywordScore(text, folded: [fold("foo")]), 1,
            "同一个词出现两次只算一分")
        XCTAssertEqual(
            InfoLoopTextMatcher.keywordScore(
                text, folded: [fold("FOO"), fold("中文"), fold("BAR"), fold("absent")]),
            3)
        XCTAssertEqual(InfoLoopTextMatcher.keywordScore(text, folded: []), 0)
        XCTAssertEqual(
            InfoLoopTextMatcher.keywordScore(Substring("ab"), folded: [fold("abc")]), 0,
            "比正文长的词不命中")
    }
}
