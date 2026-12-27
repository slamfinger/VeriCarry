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
        // Enough text to fill the safety buffer and the emit threshold.
        filter.feed(String(repeating: "a", count: 100)) { out += $0 }
        XCTAssertFalse(out.isEmpty, "text must reach the client before flush")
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
