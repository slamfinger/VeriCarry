import XCTest
@testable import VeriCarry

/// The local model emits a leading `...` stub before a tool call when it has
/// no prose (measured 2026-12-19 23:56:17/21/36). The filter drops that stub
/// from the streamed answer, and leaves ordinary prose untouched.
final class AnswerPlaceholderFilterTests: XCTestCase {
    private func run(_ chunks: [String]) -> String {
        let filter = AnswerPlaceholderFilter()
        var out = ""
        for chunk in chunks {
            filter.feed(chunk) { out += $0 }
        }
        filter.flush { out += $0 }
        return out
    }

    func testStandaloneEllipsisStubIsDropped() {
        XCTAssertEqual(run(["..."]), "")
        XCTAssertEqual(run([".", ".", ".", "\n", "\n"]), "")
        XCTAssertEqual(run(["...\n\n"]), "")
        XCTAssertEqual(run(["…"]), "")
        XCTAssertEqual(run(["…\n"]), "")
    }

    func testLeadingEllipsisParagraphIsDroppedAndRealAnswerKept() {
        XCTAssertEqual(
            run(["...\n\nThe `/tmp/model-roots/SimiGo/` directory doesn't exist"]),
            "The `/tmp/model-roots/SimiGo/` directory doesn't exist")
        XCTAssertEqual(run(["..", ".\n\n", "The"]), "The")
        XCTAssertEqual(run(["…\n\n结论：可以"]), "结论：可以")
        XCTAssertEqual(run(["\n\n...\n\n", "The"]), "The")
    }

    func testOrdinaryAnswerPassesThroughWithoutHoldback() {
        let filter = AnswerPlaceholderFilter()
        var first = ""
        filter.feed("I'll examine the code") { first += $0 }
        XCTAssertEqual(first, "I'll examine the code",
                       "first chunk must not be withheld")
        var out = ""
        filter.feed(" now.") { out += $0 }
        filter.flush { out += $0 }
        XCTAssertEqual(first + out, "I'll examine the code now.")
    }

    func testInlineEllipsisIsNotAPlaceholder() {
        XCTAssertEqual(run(["...but this is wrong"]), "...but this is wrong")
        XCTAssertEqual(run(["..."]), "")
        // Two dots are not the stub token; real content is preserved.
        XCTAssertEqual(run([".."]), "..")
    }

    func testPlaceholderChunkBoundaryDoesNotLeakOrLoseText() {
        let filter = AnswerPlaceholderFilter()
        var out = ""
        filter.feed("..") { out += $0 }
        XCTAssertEqual(out, "")
        filter.feed(".\n") { out += $0 }
        XCTAssertEqual(out, "")
        filter.feed("\nThe result") { out += $0 }
        filter.flush { out += $0 }
        XCTAssertEqual(out, "The result")
    }
}
