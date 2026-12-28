import XCTest
@testable import VeriCarry

/// Pure cloud-relay contract mounting, exercised without an HTTPServer.
final class ConsumptionContractRendererTests: XCTestCase {
    private let claim = "contract-body"

    func testResponsesRelayWritesInstructionsAndTrace() {
        let result = ConsumptionContractRenderer.relay(
            ["instructions": "client"],
            wire: .responses,
            claim: claim,
            noteID: "note-1")
        XCTAssertEqual(
            result.body["instructions"] as? String,
            "[VeriCarry IS 消费协议] note_id: note-1\n\(claim)\n\nclient")
        XCTAssertEqual(
            result.trace,
            "[CONTRACT] relay wire=responses slot=instructions bytes=\(claim.utf8.count)")
    }

    func testChatRelayInsertsSystemOnlyWhenMissing() {
        let inserted = ConsumptionContractRenderer.relay(
            ["messages": [["role": "user", "content": "hi"]]],
            wire: .chat,
            claim: claim,
            noteID: "note-1")
        let insertedMessages = inserted.body["messages"] as? [[String: Any]]
        XCTAssertEqual(insertedMessages?.count, 2)
        XCTAssertEqual(insertedMessages?.first?["role"] as? String, "system")
        XCTAssertEqual(
            inserted.trace,
            "[CONTRACT] relay wire=chat slot=messages[0] inserted=1")

        let replaced = ConsumptionContractRenderer.relay(
            ["messages": [
                ["role": "system", "content": "chat-system"],
                ["role": "user", "content": "hi"],
            ]],
            wire: .chat,
            claim: claim,
            noteID: "note-1")
        let replacedMessages = replaced.body["messages"] as? [[String: Any]]
        XCTAssertEqual(replacedMessages?.count, 2)
        XCTAssertEqual(
            replacedMessages?.first?["content"] as? String,
            "[VeriCarry IS 消费协议] note_id: note-1\n\(claim)\n\nchat-system")
        XCTAssertEqual(
            replaced.trace,
            "[CONTRACT] relay wire=chat slot=messages[0] inserted=0")
    }

    func testAnthropicRelayPrependsTextBlockAndTracesSlot() {
        let result = ConsumptionContractRenderer.relay(
            ["system": [["type": "text", "text": "client-block"]]],
            wire: .anthropic,
            claim: claim,
            noteID: "note-1")
        let blocks = result.body["system"] as? [[String: Any]]
        XCTAssertEqual(blocks?.count, 2)
        XCTAssertEqual(
            blocks?.first?["text"] as? String,
            "[VeriCarry IS 消费协议] note_id: note-1\n\(claim)")
        XCTAssertEqual(blocks?.last?["text"] as? String, "client-block")
        XCTAssertEqual(result.trace, "[CONTRACT] relay wire=anthropic slot=system")
    }

    func testExistingMarkerOrEmptyClaimReturnsUnchangedWithoutTrace() {
        let existing = [
            "instructions": "[VeriCarry IS 消费协议] note_id: old\nbody",
        ]
        let already = ConsumptionContractRenderer.relay(
            existing,
            wire: .responses,
            claim: claim,
            noteID: "note-1")
        XCTAssertEqual(already.body["instructions"] as? String, existing["instructions"])
        XCTAssertNil(already.trace)

        let emptyClaim = ConsumptionContractRenderer.relay(
            ["instructions": "client"],
            wire: .responses,
            claim: "",
            noteID: "note-1")
        XCTAssertEqual(emptyClaim.body["instructions"] as? String, "client")
        XCTAssertNil(emptyClaim.trace)
    }
}
