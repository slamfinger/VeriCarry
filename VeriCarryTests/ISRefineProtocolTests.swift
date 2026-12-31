import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

final class ISRefineProtocolTests: XCTestCase {
    // MARK: - Mode argument

    /// The raw command a client sends: bare = incremental; "full store" = whole store; any
    /// other word is the target's own name (a room or topic).
    func testModeArgumentParsesTheRawCommand() {
        XCTAssertEqual(ISRefineProtocol.modeArgument(from: "/is-refine"), "增量")
        XCTAssertEqual(ISRefineProtocol.modeArgument(from: "/is-refine 全库"), "全库")
        XCTAssertEqual(ISRefineProtocol.modeArgument(from: "/is-refine 鼠须管"), "鼠须管")
        XCTAssertNil(ISRefineProtocol.modeArgument(from: "/is-refinex"), "token must end")
        XCTAssertNil(ISRefineProtocol.modeArgument(from: "普通问题"))
    }

    /// The client's prompt expansion opens with `# is-refine <arguments>`; the
    /// arguments survive the expansion through $ARGUMENTS.
    func testModeArgumentParsesTheExpandedPromptHeading() {
        let expanded = "# is-refine 全库\n\n按 [VeriCarry IS 重构协议] 执行。"
        XCTAssertEqual(ISRefineProtocol.modeArgument(from: expanded), "全库")
        XCTAssertEqual(ISRefineProtocol.modeArgument(from: "# is-refine\n\ntext"), "增量")
        XCTAssertNil(ISRefineProtocol.modeArgument(from: "# is-refine-x\n\ntext"))
    }

    /// The command is read off the responses wire's `input` items too.
    func testCommandIsFoundInTheResponsesInputShape() {
        let json: [String: Any] = [
            "input": [[
                "role": "user",
                "content": [["type": "input_text", "text": "# is-refine 鼠须管"]],
            ]]
        ]
        XCTAssertEqual(ISRefineProtocol.command(in: json, wire: .responses), "鼠须管")
    }

    func testCommandIsFoundInAMessageArray() {
        let messages: [JSONValue] = [
            .object(["role": .string("developer"), "content": .string("codex")]),
            .object(["role": .string("user"), "content": .string("/is-refine 全库")]),
        ]
        XCTAssertEqual(ISRefineProtocol.command(in: messages), "全库")
    }

    /// Only the newest user message counts: a `/is-refine` quoted earlier in
    /// history (an older turn kept in the array, a compaction summary) must not
    /// latch an ordinary question into refine mode.
    func testCommandIgnoresAnEarlierUserMessage() {
        let messages: [JSONValue] = [
            .object(["role": .string("user"), "content": .string("# is-refine 全库")]),
            .object(["role": .string("assistant"), "content": .string("已换入 live")]),
            .object(["role": .string("user"), "content": .string("继续重构鼠须管")]),
        ]
        XCTAssertNil(ISRefineProtocol.command(in: messages))
        let json: [String: Any] = [
            "input": [
                ["role": "user", "content": "旧问题 /is-refine 全库"],
                ["role": "assistant", "content": "ok"],
                ["role": "user", "content": "普通提问"],
            ]
        ]
        XCTAssertNil(ISRefineProtocol.command(in: json, wire: .responses))
    }

    // MARK: - Prefix slot

    /// `/is-refine` gets the refinement protocol in the same anchor the
    /// consumption contract would use — right in front of the client's text.
    func testRefiningProtocolRidesTheFirstInstructionBlock() {
        let original: [JSONValue] = [
            .object([
                "role": .string("developer"),
                "content": .string("codex instructions"),
            ]),
            .object(["role": .string("user"), "content": .string("# is-refine 全库")]),
        ]
        let rendered = HTTPServer.refiningProtocolMessages(original, mode: "全库")
        let text = rendered[0].object?["content"]?.messageText ?? ""
        XCTAssertTrue(text.hasPrefix("[VeriCarry IS 重构协议] mode=全库"))
        XCTAssertTrue(text.hasSuffix("codex instructions"), "client text kept")
        XCTAssertEqual(rendered[1], original[1], "tail untouched")
        XCTAssertEqual(rendered.count, original.count, "no message added")
        // Re-attaching is a no-op, and the consumption contract is never added
        // on top of it.
        XCTAssertEqual(HTTPServer.refiningProtocolMessages(rendered, mode: "全库"), rendered)
        XCTAssertEqual(
            HTTPServer.consumingContractMessages(rendered, additions: ["claim"]),
            rendered,
            "a refine block is not a contract block")
    }

    /// The responses route fills its own system slot with the refinement
    /// block instead of the consumption contract.
    func testRelayRefineWritesTheProtocolIntoTheSystemSlot() {
        let responses: [String: Any] = [
            "input": [[
                "role": "user",
                "content": [["type": "input_text", "text": "# is-refine 鼠须管"]],
            ]],
            "instructions": "you are codex",
        ]
        let relayed = ConsumptionContractRenderer.relayRefine(
            responses, wire: .responses, mode: "鼠须管")
        let instructions = relayed.body["instructions"] as? String ?? ""
        XCTAssertTrue(instructions.hasPrefix("[VeriCarry IS 重构协议] mode=鼠须管"))
        XCTAssertTrue(instructions.hasSuffix("you are codex"))
        XCTAssertNotNil(relayed.trace)

        let chat: [String: Any] = [
            "messages": [
                ["role": "system", "content": "chat system"],
                ["role": "user", "content": "/is-refine 全库"],
            ]
        ]
        let chatBody = ConsumptionContractRenderer.relayRefine(
            chat, wire: .chat, mode: "全库").body
        let messages = chatBody["messages"] as? [[String: Any]] ?? []
        XCTAssertEqual(messages.count, 2, "no message added")
        XCTAssertTrue((messages[0]["content"] as? String ?? "")
            .hasPrefix("[VeriCarry IS 重构协议] mode=全库"))
    }

    /// The route-level attach switches on the command before it reads the
    /// stored consumption contract: a `/is-refine` request never gets the
    /// contract block.
    func testCarryingContractSwitchesToRefineForTheCommand() {
        let json: [String: Any] = [
            "input": [[
                "role": "user",
                "content": [["type": "input_text", "text": "# is-refine 全库"]],
            ]],
            "instructions": "you are codex",
        ]
        let body = HTTPServer.carryingContract(json, wire: .responses)
        let instructions = body["instructions"] as? String ?? ""
        XCTAssertTrue(instructions.hasPrefix("[VeriCarry IS 重构协议] mode=全库"))
        XCTAssertTrue(instructions.hasSuffix("you are codex"))
        XCTAssertFalse(instructions.contains("[VeriCarry IS 消费协议]"))
    }

    /// The block itself names the three scopes and the command order.
    func testBlockCarriesTheModeAndTheOrder() {
        let block = ISRefineProtocol.block(mode: "全库")
        XCTAssertTrue(block.contains("mode=全库"))
        XCTAssertTrue(block.contains("isrefine begin"))
        XCTAssertTrue(block.contains("isrefine finish"))
        XCTAssertTrue(block.contains("增量"))
        XCTAssertTrue(block.contains("全库"))
    }

    // MARK: - Session memory

    /// A session that saw the command keeps its mode on later turns that lost
    /// the command text (compaction, a bare "continue").
    func testRefineModeSticksToTheSession() {
        let scope = "isrefine-test-stick-\(UUID().uuidString)"
        XCTAssertNil(ISContextLedger.shared.refineMode(scope: scope))
        let first: [String: Any] = [
            "input": [[
                "role": "user",
                "content": [["type": "input_text", "text": "# is-refine 鼠须管"]],
            ]],
            "instructions": "you are codex",
        ]
        _ = HTTPServer.carryingContract(
            first, wire: .responses, refineScope: scope)
        XCTAssertEqual(ISContextLedger.shared.refineMode(scope: scope), "鼠须管")
        // The next turn is a bare "continue": no command text, same session.
        let next: [String: Any] = [
            "input": [[
                "role": "user",
                "content": [["type": "input_text", "text": "继续"]],
            ]],
            "instructions": "you are codex",
        ]
        let body = HTTPServer.carryingContract(
            next, wire: .responses, refineScope: scope)
        let instructions = body["instructions"] as? String ?? ""
        XCTAssertTrue(instructions.hasPrefix("[VeriCarry IS 重构协议] mode=鼠须管"))
        // A later command in the same session replaces the mode.
        let later: [String: Any] = [
            "input": [[
                "role": "user",
                "content": [["type": "input_text", "text": "/is-refine 全库"]],
            ]],
            "instructions": "you are codex",
        ]
        _ = HTTPServer.carryingContract(
            later, wire: .responses, refineScope: scope)
        XCTAssertEqual(ISContextLedger.shared.refineMode(scope: scope), "全库")
    }

    /// The scope is read the same way `prepareInfoTurn` reads a session:
    /// explicit session first, then thread id.
    func testRefineScopeReadsSessionThenThread() {
        XCTAssertEqual(
            HTTPServer.refineScope(json: ["session_id": "abc"], headers: [:]),
            "abc")
        XCTAssertEqual(
            HTTPServer.refineScope(
                json: ["thread_id": "th-1"], headers: [:]),
            "codex-thread:th-1")
        XCTAssertNil(HTTPServer.refineScope(json: [:], headers: [:]))
    }

    /// A Client token must not read or write the owner's refinement mark by
    /// naming the owner's session id: the scope carries the client identity.
    func testRefineScopeIsScopedByClientIdentity() {
        let owner = HTTPServer.refineScope(
            json: ["session_id": "abc"], headers: [:])
        let client = HTTPServer.refineScope(
            json: ["session_id": "abc"], headers: [:],
            clientIdentityID: "client-123")
        XCTAssertEqual(owner, "abc")
        XCTAssertEqual(client, "mcp-client-123-abc")
        XCTAssertNotEqual(owner, client)
        // Already-scoped sessions are not prefixed twice.
        XCTAssertEqual(
            HTTPServer.refineScope(
                json: ["session_id": "mcp-client-123-abc"], headers: [:],
                clientIdentityID: "client-123"),
            "mcp-client-123-abc")
    }

    /// `/is-refine off` is the way out: the persisted mark goes and the next
    /// turn is an ordinary consumption turn again.
    func testStopCommandClearsTheRefineMark() {
        let scope = "isrefine-test-stop-\(UUID().uuidString)"
        func body(_ text: String) -> [String: Any] {
            [
                "input": [[
                    "role": "user",
                    "content": [["type": "input_text", "text": text]],
                ]],
                "instructions": "you are codex",
            ]
        }
        _ = HTTPServer.carryingContract(
            body("# is-refine 鼠须管"), wire: .responses, refineScope: scope)
        XCTAssertEqual(ISContextLedger.shared.refineMode(scope: scope), "鼠须管")
        XCTAssertTrue(ISRefineProtocol.isStopCommand(
            ISRefineProtocol.modeArgument(from: "/is-refine off") ?? ""))
        let stopped = HTTPServer.carryingContract(
            body("/is-refine off"), wire: .responses, refineScope: scope)
        XCTAssertNil(ISContextLedger.shared.refineMode(scope: scope))
        let stoppedText = stopped["instructions"] as? String ?? ""
        XCTAssertFalse(stoppedText.contains(ISRefineProtocol.marker))
        XCTAssertEqual(stoppedText, "you are codex", "the exit turn mounts nothing")
        // The next turn is ordinary: the consumption contract comes back.
        let next = HTTPServer.carryingContract(
            body("普通提问"), wire: .responses, refineScope: scope)
        XCTAssertTrue((next["instructions"] as? String ?? "")
            .contains(ISConsumptionProtocol.marker))
    }

    /// A slot already carrying one protocol is never given the other on top:
    /// the two are alternatives in the same slot.
    func testRefineAndConsumptionNeverStackInOneSlot() {
        let refined: [String: Any] = [
            "instructions": "[VeriCarry IS 重构协议] mode=全库\nbody",
        ]
        let relayed = ConsumptionContractRenderer.relay(
            refined, wire: .responses, additions: [])
        XCTAssertEqual(
            relayed.body["instructions"] as? String,
            refined["instructions"] as? String)
        XCTAssertNil(relayed.trace)

        let contracted: [String: Any] = [
            "instructions": "[VeriCarry IS 消费协议] v19\nbody",
        ]
        let refineRelayed = ConsumptionContractRenderer.relayRefine(
            contracted, wire: .responses, mode: "全库")
        XCTAssertEqual(
            refineRelayed.body["instructions"] as? String,
            contracted["instructions"] as? String)
        XCTAssertNil(refineRelayed.trace)
    }
}
