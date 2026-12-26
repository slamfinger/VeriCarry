import Foundation
import XCTest
@testable import VeriCarryHTTPServer

/// Round-16 boundary: the chat wire's multipart system branch mounted the
/// contract without checking whether a text part already carried the marker,
/// so a relayed request could accumulate duplicate contracts. Every wire and
/// content shape must be idempotent under the marker.
final class ConsumeContractRelayTests: XCTestCase {

    private let claim = "contract body"
    private let noteID = "ABCD1234"
    private var marker: String { ConsumptionContractRenderer.marker }

    private func relay(
        _ json: [String: Any], wire: ConsumptionContractWire
    ) -> ConsumptionContractRenderer.RelayResult {
        ConsumptionContractRenderer.relay(json, wire: wire, claim: claim, noteID: noteID)
    }

    private func chatBody(content: Any) -> [String: Any] {
        ["messages": [["role": "system", "content": content],
                      ["role": "user", "content": "question"]]]
    }

    func testChatMultipartWithMarkerIsNotMountedAgain() {
        let existing = marker + " note_id: " + noteID + "\n" + claim
        let json = chatBody(content: [["type": "text", "text": existing]])
        let result = relay(json, wire: .chat)
        XCTAssertNil(result.trace)
        let messages = result.body["messages"] as? [[String: Any]]
        let parts = messages?.first?["content"] as? [[String: Any]]
        XCTAssertEqual(parts?.count, 1)
        XCTAssertEqual(parts?.first?["text"] as? String, existing)
    }

    func testChatMultipartWithoutMarkerMountsOnce() {
        let json = chatBody(content: [["type": "text", "text": "client system"]])
        let first = relay(json, wire: .chat)
        let messages = first.body["messages"] as? [[String: Any]]
        let parts = messages?.first?["content"] as? [[String: Any]]
        XCTAssertEqual(parts?.count, 2)
        XCTAssertTrue((parts?.first?["text"] as? String)?.contains(marker) == true)
        // Second relay over the mounted body is a no-op.
        let second = relay(first.body, wire: .chat)
        XCTAssertNil(second.trace)
        let secondParts = (second.body["messages"] as? [[String: Any]])?
            .first?["content"] as? [[String: Any]]
        XCTAssertEqual(secondParts?.count, parts?.count)
        XCTAssertEqual(
            secondParts?.map { $0["text"] as? String ?? "" },
            parts?.map { $0["text"] as? String ?? "" })
    }

    func testChatStringWithMarkerIsNotMountedAgain() {
        let existing = marker + " note_id: " + noteID + "\n" + claim
        let result = relay(chatBody(content: existing), wire: .chat)
        XCTAssertNil(result.trace)
        XCTAssertEqual(
            (result.body["messages"] as? [[String: Any]])?.first?["content"] as? String,
            existing)
    }

    func testResponsesInstructionsWithMarkerAreNotMountedAgain() {
        let existing = marker + " note_id: " + noteID + "\n" + claim
        let result = relay(["instructions": existing], wire: .responses)
        XCTAssertNil(result.trace)
        XCTAssertEqual(result.body["instructions"] as? String, existing)
    }

    func testAnthropicMultipartWithMarkerIsNotMountedAgain() {
        let existing = marker + " note_id: " + noteID + "\n" + claim
        let result = relay(
            ["system": [["type": "text", "text": existing]]], wire: .anthropic)
        XCTAssertNil(result.trace)
        XCTAssertEqual((result.body["system"] as? [[String: Any]])?.count, 1)
    }
}
