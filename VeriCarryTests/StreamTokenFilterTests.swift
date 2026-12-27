import XCTest
@testable import VeriCarry

/// The presentation filter that drops control tags from streamed text. Its two
/// modes are pinned here: the buffered path (thinking allowed, tags may span
/// chunks) and the fast path (thinking disabled, which may only hold back a
/// tail that can still become a tag).
final class StreamTokenFilterTests: XCTestCase {
    private func run(
        _ chunks: [String], disableThinking: Bool
    ) -> String {
        let filter = StreamTokenFilter(disableThinking: disableThinking)
        var out = ""
        for chunk in chunks {
            filter.feed(chunk) { out += $0 }
        }
        filter.flush { out += $0 }
        return out
    }

    func testThinkingBlockIsRemovedAndAnswerKept() {
        let out = run(
            ["<think>", "why", "</think>\n", "hello"],
            disableThinking: false)
        // The newline that followed the closing tag is ordinary text.
        XCTAssertEqual(out, "\nhello")
    }

    func testOrdinaryTextStreamsBeforeTheStreamEnds() {
        let filter = StreamTokenFilter(disableThinking: false)
        var out = ""
        // Long ordinary text may not wait for flush.
        filter.feed(String(repeating: "a", count: 100)) { out += $0 }
        XCTAssertFalse(out.isEmpty, "text must reach the client before flush")
    }

    func testShortAnswerStreamsBeforeTheStreamEnds() {
        let filter = StreamTokenFilter(disableThinking: false)
        var out = ""
        // Two characters are shorter than any tag prefix: nothing to withhold.
        filter.feed("hi") { out += $0 }
        XCTAssertEqual(out, "hi", "a short answer must not wait for flush")
        filter.flush { out += $0 }
        XCTAssertEqual(out, "hi")
    }

    func testOrdinaryTextGoesOutChunkByChunk() {
        let filter = StreamTokenFilter(disableThinking: false)
        var out = ""
        filter.feed("he") { out += $0 }
        XCTAssertEqual(out, "he")
        filter.feed("llo") { out += $0 }
        XCTAssertEqual(out, "hello")
    }

    func testBufferedPathDropsTagsSplitAcrossCharacterChunks() {
        let filter = StreamTokenFilter(disableThinking: false)
        var out = ""
        for ch in "<think>why</think>hello" {
            filter.feed(String(ch)) { out += $0 }
        }
        filter.flush { out += $0 }
        XCTAssertEqual(out, "hello")
    }

    func testAnswerAfterTheClosingTagStreamsImmediately() {
        let filter = StreamTokenFilter(disableThinking: false)
        var out = ""
        filter.feed("<think>why</think>hi") { out += $0 }
        XCTAssertEqual(out, "hi")
    }

    func testLongThinkingBlockStaysBoundedAndKeepsASplitEndTag() {
        let filter = StreamTokenFilter(disableThinking: false)
        var out = ""
        filter.feed("<think>" + String(repeating: "t", count: 10_000)) { out += $0 }
        XCTAssertTrue(out.isEmpty, "thinking content must not leak")
        filter.feed("</thi") { out += $0 }
        filter.feed("nk>done") { out += $0 }
        XCTAssertEqual(out, "done")
    }

    func testDisabledThinkingFastPathEmitsOrdinaryTextImmediately() {
        let filter = StreamTokenFilter(disableThinking: true)
        var out = ""
        filter.feed("hi") { out += $0 }
        XCTAssertEqual(out, "hi")
    }

    func testDisabledThinkingFastPathDoesNotLeakASplitTag() {
        let out = run(
            ["<thi", "nk>", "hello"], disableThinking: true)
        XCTAssertEqual(out, "hello")
        XCTAssertFalse(out.contains("<think>"))
    }

    func testDisabledThinkingFastPathDropsAWholeTag() {
        let out = run(["<|im_start|>", "hi", "<|im_end|>"], disableThinking: true)
        XCTAssertEqual(out, "hi")
    }

    func testStorageKeyCannotBeAmbiguousAcrossSegments() throws {
        let one = try AgentExecutionKey(
            agentId: "a/b", sessionId: "c", logicalBranchId: "d")
        let two = try AgentExecutionKey(
            agentId: "a", sessionId: "b/c", logicalBranchId: "d")
        XCTAssertNotEqual(one.storageKey, two.storageKey)
    }

    func testStorageKeyLeavesOrdinaryIdsUnchanged() throws {
        let key = try AgentExecutionKey(
            agentId: nil, sessionId: "sess-1", logicalBranchId: "main")
        XCTAssertEqual(key.storageKey, "default/sess-1/main")
    }
}
