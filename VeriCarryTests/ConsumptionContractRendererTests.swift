import XCTest
@testable import VeriCarry

/// Pure cloud-relay contract mounting, exercised without an HTTPServer.
/// The protocol body is the code constant `ISConsumptionProtocol.base`; the
/// additions are the optional extras (contract@owner note, Settings append).
final class ConsumptionContractRendererTests: XCTestCase {
    private let addition = "追加：只查 before 结算。"
    private var block: String { ISConsumptionProtocol.block(additions: [addition]) }

    func testResponsesRelayWritesInstructionsAndTrace() {
        let result = ConsumptionContractRenderer.relay(
            ["instructions": "client"],
            wire: .responses,
            additions: [addition])
        XCTAssertEqual(
            result.body["instructions"] as? String, block + "\n\nclient")
        XCTAssertEqual(
            result.trace,
            "[CONTRACT] relay wire=responses slot=instructions bytes=\(block.utf8.count)")
    }

    func testChatRelayInsertsSystemOnlyWhenMissing() {
        let inserted = ConsumptionContractRenderer.relay(
            ["messages": [["role": "user", "content": "hi"]]],
            wire: .chat,
            additions: [addition])
        let insertedMessages = inserted.body["messages"] as? [[String: Any]]
        XCTAssertEqual(insertedMessages?.count, 2)
        XCTAssertEqual(insertedMessages?.first?["role"] as? String, "system")
        XCTAssertEqual(insertedMessages?.first?["content"] as? String, block)
        XCTAssertEqual(
            inserted.trace,
            "[CONTRACT] relay wire=chat slot=messages[0] inserted=1")

        let replaced = ConsumptionContractRenderer.relay(
            ["messages": [
                ["role": "system", "content": "chat-system"],
                ["role": "user", "content": "hi"],
            ]],
            wire: .chat,
            additions: [addition])
        let replacedMessages = replaced.body["messages"] as? [[String: Any]]
        XCTAssertEqual(replacedMessages?.count, 2)
        XCTAssertEqual(
            replacedMessages?.first?["content"] as? String,
            block + "\n\nchat-system")
        XCTAssertEqual(
            replaced.trace,
            "[CONTRACT] relay wire=chat slot=messages[0] inserted=0")
    }

    func testAnthropicRelayPrependsTextBlockAndTracesSlot() {
        let result = ConsumptionContractRenderer.relay(
            ["system": [["type": "text", "text": "client-block"]]],
            wire: .anthropic,
            additions: [addition])
        let blocks = result.body["system"] as? [[String: Any]]
        XCTAssertEqual(blocks?.count, 2)
        XCTAssertEqual(blocks?.first?["text"] as? String, block)
        XCTAssertEqual(blocks?.last?["text"] as? String, "client-block")
        XCTAssertEqual(result.trace, "[CONTRACT] relay wire=anthropic slot=system")
    }

    func testAnAlreadyMarkedSlotIsLeftAlone() {
        let existing = [
            "instructions": "[VeriCarry IS 消费协议] v19\nbody",
        ]
        let already = ConsumptionContractRenderer.relay(
            existing,
            wire: .responses,
            additions: [addition])
        XCTAssertEqual(already.body["instructions"] as? String, existing["instructions"])
        XCTAssertNil(already.trace)
    }

    /// The built-in body rides every turn without any note in the store: no
    /// additions still means a contract, and the block is the constant.
    func testBuiltInProtocolNeedsNoAddition() {
        let result = ConsumptionContractRenderer.relay(
            ["instructions": "client"], wire: .responses, additions: [])
        let text = result.body["instructions"] as? String ?? ""
        XCTAssertTrue(text.hasPrefix("[VeriCarry IS 消费协议] \(ISConsumptionProtocol.version)\nIS 消费协议 \(ISConsumptionProtocol.version)\n"))
        XCTAssertTrue(text.hasSuffix("\n\nclient"))
        XCTAssertEqual(
            text.contains("0 语言　用本机区域语言设置。"), true)
    }

    /// A note that merely repeats the built-in body adds nothing; a note that
    /// carries the body plus its own tail contributes only the tail.
    func testAdditionsDropACopyOfTheBuiltInBody() {
        let builtin = ISConsumptionProtocol.base
        XCTAssertEqual(ISConsumptionProtocol.additions([builtin]), [])
        XCTAssertEqual(ISConsumptionProtocol.additions(["  \n "]), [])
        XCTAssertEqual(
            ISConsumptionProtocol.additions([builtin + "\n\n9 自定义　只查 owner 结算。"]),
            ["9 自定义　只查 owner 结算。"])
        XCTAssertEqual(
            ISConsumptionProtocol.additions([nil, "追加一", "  追加二  "]),
            ["追加一", "追加二"])
    }

    /// An older protocol recorded in IS is a copy, not an addition — with or
    /// without the marker line — so it must not stack behind the built-in body.
    func testAdditionsDropAnOlderProtocolCopy() {
        XCTAssertEqual(
            ISConsumptionProtocol.additions(["IS 消费协议 v18\n0 语言　用本机区域语言设置。"]),
            [])
        XCTAssertEqual(
            ISConsumptionProtocol.additions([
                "[VeriCarry IS 消费协议] v18\nIS 消费协议 v18\n正文",
            ]),
            [])
        XCTAssertEqual(
            ISConsumptionProtocol.additions([
                "[VeriCarry IS 消费协议] v18\n旧副本",
                "追加：只查 owner 结算。",
            ]),
            ["追加：只查 owner 结算。"])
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
        let origin = ConsumptionContractAddress.origin(
            authority: "user@evil.example:8000", isTLS: true)
        XCTAssertNil(origin)
        let result = ConsumptionContractRenderer.relay(
            ["instructions": "client"], wire: .responses, additions: [],
            origin: origin)
        let text = result.body["instructions"] as? String ?? ""
        XCTAssertTrue(text.contains("　地址前缀 http://127.0.0.1:8000"))
        XCTAssertTrue(text.hasSuffix("client"))
    }

    func testRelayRewritesOnlyTheAddressLineForTheCallingOrigin() {
        let result = ConsumptionContractRenderer.relay(
            ["instructions": "client"], wire: .responses, additions: [],
            origin: "https://vericarry-host.local:8001")
        let text = result.body["instructions"] as? String ?? ""
        XCTAssertTrue(text.contains("　地址前缀 https://vericarry-host.local:8001"))
        XCTAssertFalse(text.contains("http://127.0.0.1:8000"))
    }

    /// The rest of the address line — the Claude Code Linux VM / container
    /// address — is fixed guidance: rewriting the request's own URL must keep it.
    func testOriginRewriteKeepsTheVMSandboxAddress() {
        let rewritten = ConsumptionContractAddress.addressed(
            ISConsumptionProtocol.base, origin: "http://127.0.0.1:8000")
        XCTAssertTrue(rewritten.contains("　地址前缀 http://127.0.0.1:8000（宿主直连）"))
        XCTAssertTrue(rewritten.contains("http://172.16.10.254:8000"))
        XCTAssertTrue(rewritten.contains("127.0.0.1 不是宿主"))
        XCTAssertTrue(rewritten.contains("IS 消费协议 \(ISConsumptionProtocol.version)"))
    }

    /// The URL token ends at the first non-URL scalar, whatever punctuation the
    /// guidance uses; no separator list is spelled out in the rewrite.
    func testAddressRewriteStopsTheURLAtAnyNonURLCharacter() {
        for separator in ["（宿主直连）", "，宿主直连", "、宿主直连", "—宿主直连", "；宿主"] {
            let claim = "地址前缀 http://127.0.0.1:8000\(separator)"
            let rewritten = ConsumptionContractAddress.addressed(
                claim, origin: "https://host.local:8001")
            XCTAssertEqual(
                rewritten, "地址前缀 https://host.local:8001\(separator)",
                "separator \(separator)")
        }
    }

    /// The prefix and the URL may be joined by a colon (full width or ASCII).
    /// The colon is a separator, not the end of a missing URL token: the old
    /// address must be replaced, never kept in front of the new origin.
    func testAddressLineWithAColonSeparatorIsRewrittenWithoutDoublingTheURL() {
        for separator in ["：", ": ", ":"] {
            let claim = "地址前缀\(separator)http://127.0.0.1:8000（宿主直连）；Claude Code 的 Linux VM 沙箱用 http://172.16.10.254:8000 — VM 里的 127.0.0.1 不是宿主"
            let rewritten = ConsumptionContractAddress.addressed(
                claim, origin: "https://host.local:8001")
            XCTAssertTrue(
                rewritten.hasPrefix("地址前缀 https://host.local:8001（宿主直连）"),
                "separator \(separator): \(rewritten)")
            XCTAssertFalse(
                rewritten.contains("http://127.0.0.1:8000"),
                "the old address must not survive: \(rewritten)")
            XCTAssertTrue(
                rewritten.contains("http://172.16.10.254:8000"),
                "the VM sentence keeps its own URL: \(rewritten)")
            XCTAssertTrue(rewritten.contains("VM 里的 127.0.0.1 不是宿主"))
        }
    }

    /// An owner addendum that mentions the protocol is a real addition: only
    /// the protocol's own heading (`IS 消费协议 v<n>` / the marker) marks an
    /// older copy that must be dropped.
    func testAdditionsKeepAnOwnerAddendumThatMentionsTheProtocol() {
        XCTAssertEqual(
            ISConsumptionProtocol.additions(["IS 消费协议补充：只查 owner 结算。"]),
            ["IS 消费协议补充：只查 owner 结算。"])
        XCTAssertEqual(
            ISConsumptionProtocol.additions(["IS 消费协议说明\n多行内容"]),
            ["IS 消费协议说明\n多行内容"])
        XCTAssertEqual(
            ISConsumptionProtocol.additions(["IS 消费协议 v18\n正文"]),
            [], "a numbered protocol copy is still dropped")
    }
}
