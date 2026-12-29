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

    func testAddressLineIsRewrittenToTheCallingOrigin() {
        let claim = "IS 消费协议 v17\n\n1 命令\n　地址前缀 http://127.0.0.1:8000\n2 走法"
        let lan = ConsumptionContractAddress.addressed(
            claim, origin: "https://vericarry-host.local:8001")
        XCTAssertTrue(lan.contains("　地址前缀 https://vericarry-host.local:8001\n"))
        XCTAssertFalse(lan.contains("127.0.0.1:8000"))
        XCTAssertTrue(lan.contains("2 走法"), "其余行保持原样")
        XCTAssertEqual(ConsumptionContractAddress.addressed(claim, origin: nil), claim)
        XCTAssertEqual(
            ConsumptionContractAddress.addressed("no address line", origin: "http://x"),
            "no address line")
    }

    func testOriginFromAuthorityDistinguishesLoopbackFromLAN() {
        XCTAssertEqual(
            ConsumptionContractAddress.origin(authority: "127.0.0.1:8000", isTLS: nil),
            "http://127.0.0.1:8000")
        XCTAssertEqual(
            ConsumptionContractAddress.origin(authority: "[::1]:8000", isTLS: nil),
            "http://[::1]:8000")
        XCTAssertEqual(
            ConsumptionContractAddress.origin(authority: "[2001:db8::1]:8001", isTLS: true),
            "https://[2001:db8::1]:8001")
        XCTAssertEqual(
            ConsumptionContractAddress.origin(
                authority: "[::ffff:127.0.0.1]:8000", isTLS: nil),
            "http://[::ffff:127.0.0.1]:8000")
        XCTAssertEqual(
            ConsumptionContractAddress.origin(
                authority: "vericarry-host.local:8001", isTLS: nil),
            "https://vericarry-host.local:8001")
        XCTAssertEqual(
            ConsumptionContractAddress.origin(
                authority: "vericarry-host.local:8001", isTLS: true),
            "https://vericarry-host.local:8001")
        XCTAssertNil(ConsumptionContractAddress.origin(authority: "  ", isTLS: true))
        XCTAssertNil(ConsumptionContractAddress.origin(authority: nil, isTLS: true))
        for hostile in [
            "user@evil.example:8000", "evil.example:8000/path", "evil.example:80:80",
            "evil.example:99999", "evil example:8000", "evil.example\n",
            "[::1]evil", "[[::1]:8000", "[]:8000", ":8000", "evil.example:",
            "evil.example:0", "\tevil.example", "еvil.example",
        ] {
            XCTAssertNil(
                ConsumptionContractAddress.origin(authority: hostile, isTLS: false),
                "Host authority \(hostile) must not become a contract origin")
        }
        // The guardrail checks the bracket pair, not IPv6 grammar: a malformed
        // but shape-safe literal passes through unchanged.
        XCTAssertEqual(
            ConsumptionContractAddress.origin(authority: "[:::]", isTLS: true),
            "https://[:::]")
        XCTAssertEqual(
            ConsumptionContractAddress.origin(authority: "[1:2:3:4:5:6:7:8:9]", isTLS: true),
            "https://[1:2:3:4:5:6:7:8:9]")
    }

    func testRefusedAuthorityLeavesTheAddressLineAndTheRequestIntact() {
        let claim = "契约\n　地址前缀 http://127.0.0.1:8000\n尾行"
        let origin = ConsumptionContractAddress.origin(
            authority: "user@evil.example:8000", isTLS: true)
        XCTAssertNil(origin)
        let result = ConsumptionContractRenderer.relay(
            ["instructions": "client"], wire: .responses, claim: claim, noteID: "note-1",
            origin: origin)
        let text = result.body["instructions"] as? String ?? ""
        XCTAssertTrue(text.contains("　地址前缀 http://127.0.0.1:8000"))
        XCTAssertTrue(text.hasSuffix("client"))
    }

    func testRelayRewritesOnlyTheAddressLineForTheCallingOrigin() {
        let claim = "契约\n　地址前缀 http://127.0.0.1:8000\n尾行"
        let result = ConsumptionContractRenderer.relay(
            ["instructions": "client"], wire: .responses, claim: claim, noteID: "note-1",
            origin: "https://vericarry-host.local:8001")
        let text = result.body["instructions"] as? String ?? ""
        XCTAssertTrue(text.contains("　地址前缀 https://vericarry-host.local:8001"))
        XCTAssertFalse(text.contains("http://127.0.0.1:8000"))
    }
}
