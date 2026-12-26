import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

final class ConsumptionContractAttachTests: XCTestCase {
    private let claim = "1 发现　判断项目状态之前，先查 IS。"

    private func messages(_ roles: [String]) -> [JSONValue] {
        roles.enumerated().map { index, role in
            .object([
                "role": .string(role),
                "content": .string("block-\(index)"),
            ])
        }
    }

    private func text(_ value: JSONValue) -> String {
        value.object?["content"]?.messageText ?? ""
    }

    /// A client that sends `instructions` gets a system block at index 0; the block
    /// is rewritten in place — contract first, client text behind it — so nothing
    /// else in the array moves.
    func testContractReplacesInstructionBlockWithoutMovingTheArray() {
        for role in ["developer", "system"] {
            let original = messages([role, "user", "assistant", "tool"])
            let rendered = HTTPServer.consumingContractMessages(
                original, claim: claim, noteID: "B3986D96-6DC3-4080-96EB-A102A9D07BA4")
            XCTAssertEqual(rendered.count, original.count, "\(role): shape unchanged")
            XCTAssertEqual(rendered[0].object?["role"]?.string, role)
            XCTAssertTrue(text(rendered[0]).hasPrefix("[VeriCarry IS 消费协议] note_id: "))
            XCTAssertTrue(text(rendered[0]).hasSuffix("block-0"), "\(role): client text kept")
            XCTAssertTrue(text(rendered[0]).contains("B3986D96-6DC3-4080-96EB-A102A9D07BA4"))
            for index in 1..<original.count {
                XCTAssertEqual(rendered[index], original[index], "\(role): tail untouched")
            }
        }
    }

    /// The attach is a render, not a write: the client array is re-read every
    /// request, so re-attaching must be byte-identical, not doubled.
    func testContractAttachIsIdempotent() {
        let once = HTTPServer.consumingContractMessages(
            messages(["developer", "user"]), claim: claim, noteID: "note-1")
        let twice = HTTPServer.consumingContractMessages(
            once, claim: claim, noteID: "note-1")
        XCTAssertEqual(once, twice)
        XCTAssertEqual(
            text(twice[0]).components(separatedBy: "[VeriCarry IS 消费协议]").count, 2,
            "one marker, one contract")
    }

    /// qoder, zcode and the desktop codex client send no `instructions`: their
    /// first element is their own `user` block. That block is resent
    /// byte-identically every turn, so it is the anchor they have; the contract
    /// rides it rather than inserting a message the agent never sent.
    func testContractRidesALeadingUserBlock() {
        let original = messages(["user", "assistant"])
        let rendered = HTTPServer.consumingContractMessages(
            original, claim: claim, noteID: "note-1")
        XCTAssertEqual(rendered.count, original.count, "shape unchanged")
        XCTAssertTrue(text(rendered[0]).hasPrefix("[VeriCarry IS 消费协议] note_id: "))
        XCTAssertTrue(text(rendered[0]).hasSuffix("block-0"))
        XCTAssertEqual(rendered[1], original[1], "tail untouched")
    }

    /// A first element with no text surface cannot carry the block.
    func testContractIsSkippedWithoutAContentBlock() {
        let original: [JSONValue] = [.object(["role": .string("assistant")])]
        XCTAssertEqual(
            HTTPServer.consumingContractMessages(original, claim: claim, noteID: "note-1"),
            original)
    }

    func testContractIsSkippedWithoutAClaim() {
        let original = messages(["system", "user"])
        XCTAssertEqual(
            HTTPServer.consumingContractMessages(original, claim: "", noteID: "note-1"),
            original)
    }

    /// The MCP/hook path renders multipart content; the chat path sends a plain
    /// string. Both say the same thing on `messageText` (the engine and digest
    /// view), and a multipart content keeps its parts: the contract is one text
    /// part in front, not a flattening of the array.
    func testContractPrefixesMultipartContentAndKeepsItsParts() {
        let original: [JSONValue] = [
            .object([
                "role": .string("system"),
                "content": .array([
                    .object(["type": .string("text"), "text": .string("a")]),
                    .object(["type": .string("text"), "text": .string("b")]),
                ]),
            ])
        ]
        let rendered = HTTPServer.consumingContractMessages(
            original, claim: claim, noteID: "note-1")
        XCTAssertTrue(text(rendered[0]).hasPrefix("[VeriCarry IS 消费协议] note_id: "))
        XCTAssertTrue(text(rendered[0]).hasSuffix("\n\nab"))
        let parts = rendered[0].object?["content"]?.array
        XCTAssertEqual(parts?.count, 3, "contract part in front, client parts behind")
        XCTAssertEqual(parts?[1].object?["text"]?.string, "a")
        XCTAssertEqual(parts?[2].object?["text"]?.string, "b")
        // Same text as the string form would produce.
        let asString = HTTPServer.consumingContractMessages(
            [.object(["role": .string("system"), "content": .string("ab")])],
            claim: claim, noteID: "note-1")
        XCTAssertEqual(text(rendered[0]), text(asString[0]))
    }

    /// An image part beside the text survives the contract attach.
    func testContractKeepsAnImagePart() {
        let original: [JSONValue] = [
            .object([
                "role": .string("user"),
                "content": .array([
                    .object(["type": .string("text"), "text": .string("看图")]),
                    .object(["type": .string("image_url"), "image_url": .object([
                        "url": .string("data:image/png;base64,AA"),
                    ])]),
                ]),
            ])
        ]
        let rendered = HTTPServer.consumingContractMessages(
            original, claim: claim, noteID: "note-1")
        let parts = rendered[0].object?["content"]?.array
        XCTAssertEqual(parts?.count, 3)
        XCTAssertEqual(parts?[2].object?["type"]?.string, "image_url")
        XCTAssertTrue(text(rendered[0]).hasSuffix("\n\n看图"))
    }

    // MARK: - Cloud relay slot filler

    /// The slot filler a cloud turn falls back to when the host's render did not
    /// carry the contract itself (IS degraded, write-back switched off or
    /// misaligned): the contract goes into the wire's own system slot, the
    /// client's text stays behind it and no message is added.
    func testRelayContractGoesToTheWireSystemSlot() {
        let responses: [String: Any] = [
            "input": [["role": "user", "content": "hi"]],
            "instructions": "you are codex",
        ]
        let body = HTTPServer.carryingContract(
            responses, wire: .responses, claim: claim, noteID: "note-1")
        XCTAssertEqual(
            body["instructions"] as? String,
            "[VeriCarry IS 消费协议] note_id: note-1\n\(claim)\n\nyou are codex")

        let anthropic: [String: Any] = ["system": "claude system", "messages": []]
        let claude = HTTPServer.carryingContract(
            anthropic, wire: .anthropic, claim: claim, noteID: "note-1")
        XCTAssertEqual(
            claude["system"] as? String,
            "[VeriCarry IS 消费协议] note_id: note-1\n\(claim)\n\nclaude system")

        let chat: [String: Any] = [
            "messages": [
                ["role": "system", "content": "chat system"],
                ["role": "user", "content": "hi"],
            ]
        ]
        let chatBody = HTTPServer.carryingContract(
            chat, wire: .chat, claim: claim, noteID: "note-1")
        let messages = chatBody["messages"] as? [[String: Any]] ?? []
        XCTAssertEqual(messages.count, 2, "no message added")
        XCTAssertEqual(
            messages[0]["content"] as? String,
            "[VeriCarry IS 消费协议] note_id: note-1\n\(claim)\n\nchat system")
    }

    /// The chat filler inserts a system message only when the client sent none,
    /// because the wire has no other slot the upstream model reads as
    /// instructions.
    func testRelayContractInsertsASystemMessageOnlyWhenChatHasNone() {
        let chat: [String: Any] = ["messages": [["role": "user", "content": "hi"]]]
        let body = HTTPServer.carryingContract(
            chat, wire: .chat, claim: claim, noteID: "note-1")
        let messages = body["messages"] as? [[String: Any]] ?? []
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"] as? String, "system")
    }
}
