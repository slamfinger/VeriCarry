import Foundation
import XCTest

@testable import VeriCarry

/// The Messages surface is two translations in one place: a local answer written
/// in Anthropic's block vocabulary, and an upstream's own events read for the
/// ledger. Both are pinned here without a server or an engine.
final class AnthropicMessagesTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PassthroughStubURLProtocol.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        PassthroughStubURLProtocol.responder = nil
        session = nil
        super.tearDown()
    }

    // MARK: - Local encoder

    func testTextThenToolCallBecomesNumberedBlocks() throws {
        var encoder = AnthropicStreamEncoder(modelID: "local", messageID: "msg_1")
        var out = encoder.start()
        out.append(encoder.text("hello"))
        out.append(encoder.toolCall(ParsedToolCall(
            id: "toolu_1", name: "bash", arguments: ["cmd": .string("ls")])))
        out.append(encoder.finish(stopReason: nil, outputTokens: 7))

        let events = try decodeFrames(out)
        XCTAssertEqual(events.map { $0["type"] as? String }, [
            "message_start",
            "content_block_start", "content_block_delta",
            "content_block_stop",
            "content_block_start", "content_block_delta", "content_block_stop",
            "message_delta", "message_stop",
        ])

        XCTAssertEqual(events[1]["index"] as? Int, 0)
        XCTAssertEqual((events[1]["content_block"] as? [String: Any])?["type"] as? String, "text")
        XCTAssertEqual(
            (events[2]["delta"] as? [String: Any])?["text"] as? String, "hello")

        let toolBlock = events[4]["content_block"] as? [String: Any]
        XCTAssertEqual(events[4]["index"] as? Int, 1)
        XCTAssertEqual(toolBlock?["type"] as? String, "tool_use")
        XCTAssertEqual(toolBlock?["name"] as? String, "bash")

        let delta = events[5]["delta"] as? [String: Any]
        XCTAssertEqual(delta?["type"] as? String, "input_json_delta")
        let partial = try XCTUnwrap(delta?["partial_json"] as? String)
        let arguments = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(partial.utf8)) as? [String: Any])
        XCTAssertEqual(arguments["cmd"] as? String, "ls")

        let messageDelta = try XCTUnwrap(events[7]["delta"] as? [String: Any])
        XCTAssertEqual(messageDelta["stop_reason"] as? String, "tool_use")
        XCTAssertEqual(
            (events[7]["usage"] as? [String: Any])?["output_tokens"] as? Int, 7)
    }

    func testTextOnlyFinishesWithEndTurnAndClosesItsBlock() throws {
        var encoder = AnthropicStreamEncoder(modelID: "local", messageID: "msg_2")
        var out = encoder.start()
        out.append(encoder.text("a"))
        out.append(encoder.finish(stopReason: "end_turn", outputTokens: 1))

        let events = try decodeFrames(out)
        XCTAssertEqual(events.map { $0["type"] as? String }, [
            "message_start",
            "content_block_start", "content_block_delta", "content_block_stop",
            "message_delta", "message_stop",
        ])
        XCTAssertEqual(
            (events[4]["delta"] as? [String: Any])?["stop_reason"] as? String, "end_turn")
    }

    /// A zero-call reuse marks the stream the same way the body form does: the
    /// `message` object of `message_start` carries the `vericarry` block.
    func testStartCarriesExtraFieldsOnTheMessageObject() throws {
        var encoder = AnthropicStreamEncoder(modelID: "local", messageID: "msg_2b")
        var out = encoder.start(messageExtra: [
            "vericarry": ["answer_reuse": true, "model_calls": 0],
        ])
        out.append(encoder.text("reused"))
        out.append(encoder.finish(stopReason: "end_turn", outputTokens: 0))

        let events = try decodeFrames(out)
        let message = try XCTUnwrap(events[0]["message"] as? [String: Any])
        let block = try XCTUnwrap(message["vericarry"] as? [String: Any])
        XCTAssertEqual(block["answer_reuse"] as? Bool, true)
        XCTAssertEqual(block["model_calls"] as? Int, 0)
        XCTAssertEqual(message["role"] as? String, "assistant")
    }

    func testNonStreamingBodyCarriesTextAndToolUse() throws {
        let body = AnthropicMessageBody.message(
            modelID: "local",
            messageID: "msg_3",
            text: "done",
            toolCalls: [ParsedToolCall(id: "toolu_3", name: "grep", arguments: ["q": .string("x")])],
            stopReason: "tool_use",
            promptTokens: 11,
            outputTokens: 5)
        let content = try XCTUnwrap(body["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"] as? String, "text")
        XCTAssertEqual(content[1]["type"] as? String, "tool_use")
        XCTAssertEqual((content[1]["input"] as? [String: Any])?["q"] as? String, "x")
        XCTAssertEqual(body["stop_reason"] as? String, "tool_use")
        XCTAssertEqual((body["usage"] as? [String: Any])?["input_tokens"] as? Int, 11)
    }

    func testStopReasonFollowsTheCompletionVerdict() {
        XCTAssertEqual(AnthropicStopReason.normal(.complete), "end_turn")
        XCTAssertEqual(AnthropicStopReason.normal(.capped), "max_tokens")
        // No Anthropic code names a cancelled or unconfirmed generation; they
        // must not borrow end_turn or max_tokens.
        XCTAssertNil(AnthropicStopReason.normal(.cancelled))
        XCTAssertNil(AnthropicStopReason.normal(.unconfirmed))
        XCTAssertEqual(AnthropicStopReason.unnamed(.cancelled), "generation_cancelled")
        XCTAssertEqual(AnthropicStopReason.unnamed(.unconfirmed), "generation_unconfirmed")
    }

    func testNonStreamingBodyCarriesTheMappedStopReason() {
        let capped = AnthropicMessageBody.message(
            modelID: "local", messageID: "msg_5", text: "cut",
            toolCalls: [], stopReason: "max_tokens",
            promptTokens: 3, outputTokens: 2)
        XCTAssertEqual(capped["stop_reason"] as? String, "max_tokens")
        XCTAssertEqual((capped["usage"] as? [String: Any])?["output_tokens"] as? Int, 2)
    }

    // MARK: - Upstream relay

    func testRelayReadsAnthropicEventsAndForwardsBytesVerbatim() async throws {
        let body = """
            event: message_start
            data:{"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":3}}}

            event: content_block_start
            data:{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

            event: content_block_delta
            data:{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}

            event: content_block_stop
            data:{"type":"content_block_stop","index":0}

            event: content_block_start
            data:{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_9","name":"bash","input":{}}}

            event: content_block_delta
            data:{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"cmd\\":"}}

            event: content_block_delta
            data:{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\\"pwd\\"}"}}

            event: content_block_stop
            data:{"type":"content_block_stop","index":1}

            event: message_delta
            data:{"type":"message_delta","delta":{"stop_reason":"tool_use"}}

            event: message_stop
            data:{"type":"message_stop"}

            """
        PassthroughStubURLProtocol.responder = { _ in (200, Data(body.utf8)) }

        let forwarded = Locked(Data())
        var seen: ParsedToolCall?
        let summary = try await ResponsesPassthrough.relay(
            request: URLRequest(url: URL(string: "https://example.test/v1/messages")!),
            session: session,
            dialect: .anthropic,
            forward: { chunk in forwarded.mutate { $0.append(chunk) } },
            onToolCall: { seen = $0 })

        XCTAssertEqual(summary.text, "hi")
        XCTAssertTrue(summary.finished)
        XCTAssertEqual(summary.toolCalls.count, 1)
        XCTAssertEqual(seen?.id, "toolu_9")
        XCTAssertEqual(seen?.name, "bash")
        XCTAssertEqual(seen?.arguments["cmd"], .string("pwd"))
        XCTAssertEqual(String(decoding: forwarded.value, as: UTF8.self), body)
    }

    func testRelayTreatsTruncatedStreamAsUnfinished() async throws {
        let body = """
            data:{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"partial"}}

            """
        PassthroughStubURLProtocol.responder = { _ in (200, Data(body.utf8)) }
        let summary = try await ResponsesPassthrough.relay(
            request: URLRequest(url: URL(string: "https://example.test/v1/messages")!),
            session: session,
            dialect: .anthropic,
            forward: { _ in })
        XCTAssertEqual(summary.text, "partial")
        XCTAssertFalse(summary.finished)
    }

    func testNonStreamingBodySummary() {
        let body = Data("""
            {"id":"msg_4","type":"message","role":"assistant","stop_reason":"end_turn",
             "content":[{"type":"text","text":"ok"},
                        {"type":"tool_use","id":"toolu_4","name":"grep","input":{"q":"x"}}]}
            """.utf8)
        let summary = ResponsesPassthrough.summarizeAnthropicBody(body)
        XCTAssertEqual(summary.text, "ok")
        XCTAssertTrue(summary.finished)
        XCTAssertEqual(summary.toolCalls.first?.arguments["q"], .string("x"))
    }

    // MARK: - tool_choice mapping

    func testAnthropicToolChoiceMapping() {
        XCTAssertEqual(HTTPServer.anthropicToolChoice(nil)?.mode, .auto)
        XCTAssertEqual(
            HTTPServer.anthropicToolChoice(["type": "any"])?.mode, .required)
        XCTAssertEqual(
            HTTPServer.anthropicToolChoice(["type": "none"])?.mode, ToolChoiceMode.none)
        let forced = HTTPServer.anthropicToolChoice(["type": "tool", "name": "bash"])
        XCTAssertEqual(forced?.mode, .function)
        XCTAssertEqual(forced?.functionName, "bash")
        XCTAssertNil(HTTPServer.anthropicToolChoice(["type": "tool"]))
        XCTAssertNil(HTTPServer.anthropicToolChoice(["type": "surprise"]))
    }

    /// The shape reading has to call a Messages request "messages" even when the
    /// client carries its system prompt only as message entries (no top-level
    /// `system`): the wire's own `anthropic-version` header decides that case,
    /// and a chat client's identical body without the header stays "chat".
    func testShapeWireNameReadsAnthropicWithoutTopLevelSystem() {
        let body: [String: Any] = [
            "model": "claude-sonnet-5",
            "messages": [
                ["role": "user", "content": [["type": "text", "text": "hi"]]],
            ],
        ]
        XCTAssertEqual(HTTPServer.wireName(json: body), "chat")
        XCTAssertEqual(
            HTTPServer.wireName(json: body, headers: ["anthropic-version": "2023-06-01"]),
            "messages")
        XCTAssertEqual(
            HTTPServer.wireName(
                json: body, headers: ["content-type": "application/json"]),
            "chat")
        XCTAssertEqual(
            HTTPServer.wireName(
                json: body.merging(["system": "top-level"]) { _, new in new }),
            "messages")
    }

    /// Each SSE frame is `event: <type>` plus a `data:` JSON line.
    private func decodeFrames(_ data: Data) throws -> [[String: Any]] {
        let frames = String(decoding: data, as: UTF8.self)
            .components(separatedBy: "\n\n")
            .filter { !$0.isEmpty }
        return try frames.map { frame in
            let dataLine = frame
                .components(separatedBy: "\n")
                .first { $0.hasPrefix("data: ") }
            let json = dataLine.map { String($0.dropFirst("data: ".count)) } ?? "{}"
            return try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }
    }
}
