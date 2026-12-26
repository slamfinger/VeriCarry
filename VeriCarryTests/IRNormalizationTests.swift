import XCTest

@testable import VeriCarry

/// L41: acceptance self-test for three faces feeding one IR.
///
/// Three acceptances, three groups of cases:
/// ① three faces → one internal form + field completeness (role/parts/tool defs/attachments);
/// ② normalisation idempotence (normalise→render→normalise is byte-identical);
/// ③ 8 real-machine turns without regression = a real-machine item, not here (waits on :8000).
final class IRNormalizationTests: XCTestCase {

    // MARK: - Fixtures (three faces describing one session)

    private static let chatJSON = """
    [
      {"role": "system", "content": "你是仓库助理。"},
      {"role": "developer", "content": "先读再答。"},
      {"role": "user", "content": "读 build 目录"},
      {"role": "assistant", "content": null,
       "tool_calls": [{"id": "call_a", "type": "function",
                       "function": {"name": "read_file", "arguments": "{\\"path\\":\\"build\\"}"}}]},
      {"role": "tool", "tool_call_id": "call_a", "content": "3 files"},
      {"role": "user", "content": [{"type": "text", "text": "总结一下"}]}
    ]
    """

    private static let toolsJSON = """
    [{"type": "function", "function": {"name": "read_file", "description": "读一个文件",
      "parameters": {"type": "object", "properties": {"path": {"type": "string"}}}}}]
    """

    private static func decode<T: Decodable>(_ json: String, as type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private static func chatMessages() throws -> [JSONValue] {
        try decode(chatJSON, as: [JSONValue].self)
    }

    private static func tools() throws -> [JSONValue] {
        try decode(toolsJSON, as: [JSONValue].self)
    }

    // MARK: - ① one representation across three faces + field completeness

    func testChatAndResponsesConvergeOnOneCanonicalConversation() throws {
        let messages = try Self.chatMessages()
        let tools = try Self.tools()
        // The Responses parser lands items as chat-form, so both faces merge through one adapter.
        let chat = try XCTUnwrap(
            IRNormalization.chat(messages: messages, tools: tools))
        let responses = try XCTUnwrap(
            IRNormalization.responses(chatFormMessages: messages, tools: tools))

        XCTAssertEqual(chat.surface, .chatCompletions)
        XCTAssertEqual(responses.surface, .responses)
        XCTAssertEqual(try chat.canonicalBytes(), try responses.canonicalBytes())
    }

    func testFieldCompletenessAcrossRolesContentCallsAndTools() throws {
        let ingress = try XCTUnwrap(
            IRNormalization.chat(messages: try Self.chatMessages(), tools: try Self.tools()))
        let conversation = ingress.conversation

        XCTAssertEqual(
            conversation.messages.map(\.role),
            [.system, .developer, .user, .assistant, .tool, .user])
        // Content parts: the string and parts forms normalise to one text face.
        XCTAssertEqual(conversation.messages[2].content, [.text("读 build 目录")])
        XCTAssertEqual(conversation.messages[5].content, [.text("总结一下")])
        // assistant has no text face, only tool_calls (arguments kept verbatim).
        XCTAssertNil(conversation.messages[3].content)
        XCTAssertEqual(
            conversation.messages[3].toolCalls,
            [IRToolCall(callID: "call_a", name: "read_file", argumentsJSON: #"{"path":"build"}"#)])
        // tool result: role=.tool + toolCallID.
        XCTAssertEqual(conversation.messages[4].toolCallID, "call_a")
        // Tool definitions: name/description/parameters all present.
        XCTAssertEqual(conversation.tools.count, 1)
        XCTAssertEqual(conversation.tools[0].name, "read_file")
        XCTAssertEqual(conversation.tools[0].description, "读一个文件")
        XCTAssertNotNil(conversation.tools[0].parametersJSON)
    }

    /// Attachments (image part) are outside the minimal set but not a parse
    /// failure: the part keeps its slot as opaque content beside the text, so the
    /// request still has IR semantics and the attachment is never dropped.
    func testAttachmentPartBecomesOpaqueContentInsteadOfNoIR() throws {
        let messages = try Self.decode(
            """
            [{"role": "user", "content": [
              {"type": "text", "text": "看图"},
              {"type": "image_url", "image_url": {"url": "data:image/png;base64,AA"}}]}]
            """, as: [JSONValue].self)
        let chat = try XCTUnwrap(IRNormalization.chat(messages: messages, tools: nil))
        XCTAssertEqual(chat.conversation.messages[0].content?.first, .text("看图"))
        XCTAssertEqual(chat.conversation.messages[0].content?.count, 2)
        let responses = try XCTUnwrap(
            IRNormalization.responses(chatFormMessages: messages, tools: nil))
        XCTAssertEqual(responses.conversation.messages[0].content?.count, 2)
        // Render keeps the attachment and normalising again is byte-identical.
        let rendered = chat.conversation.renderChatMessages()
        let again = try XCTUnwrap(IRNormalization.chat(messages: rendered, tools: nil))
        XCTAssertEqual(try again.conversation.canonicalBytes(),
                       try chat.conversation.canonicalBytes())
    }

    // MARK: - ② normalisation idempotence

    func testNormalizationIsIdempotentThroughChatFormRendering() throws {
        let tools = try Self.tools()
        let first = try XCTUnwrap(
            IRNormalization.chat(messages: try Self.chatMessages(), tools: tools))
        let again = try XCTUnwrap(
            IRNormalization.chat(
                messages: first.conversation.renderChatMessages(),
                tools: first.conversation.renderChatTools()))

        XCTAssertEqual(first.conversation, again.conversation)
        XCTAssertEqual(try first.canonicalBytes(), try again.canonicalBytes())
        // The render result must be stable too: rendering again is byte-identical.
        XCTAssertEqual(
            first.conversation.renderChatMessages(), again.conversation.renderChatMessages())
    }

    // MARK: - tool continuation: IR verdict matches wire verdict (differential)

    func testIRToolContinuationMatchesWirePredicate() throws {
        let samples = [
            // tail has a tool result
            Self.chatJSON,
            // tail has only the assistant's tool_calls
            """
            [{"role": "user", "content": "读文件"},
             {"role": "assistant", "content": null,
              "tool_calls": [{"id": "c1", "type": "function",
                              "function": {"name": "read_file", "arguments": "{}"}}]}]
            """,
            // ordinary follow-up chat
            """
            [{"role": "user", "content": "你好"}, {"role": "assistant", "content": "在"}]
            """,
        ]
        for sample in samples {
            let messages = try Self.decode(sample, as: [JSONValue].self)
            let ingress = try XCTUnwrap(IRNormalization.chat(messages: messages, tools: nil))
            XCTAssertEqual(
                ingress.conversation.continuesToolExchange,
                HTTPServer.isCurrentToolCont(messages))
        }
    }

    func testResponsesTailToolResultMatchesWireTail() throws {
        let messages = try Self.chatMessages()
        let ingress = try XCTUnwrap(
            IRNormalization.responses(chatFormMessages: messages, tools: nil))
        let lastUser = messages.lastIndex { $0.object?["role"]?.string == "user" }
        let tail = lastUser.map { messages[($0 + 1)...] } ?? messages[...]
        XCTAssertEqual(
            ingress.conversation.tailHasToolResult,
            tail.contains { $0.object?["role"]?.string == "tool" })
    }

    func testStrictToolPolicySurvivesCanonicalIRAndBackendRendering() throws {
        let messages: [JSONValue] = [
            .object(["role": .string("user"), "content": .string("Search the brief")])
        ]
        let tools: [JSONValue] = [
            .object([
                "type": .string("function"),
                "function": .object([
                    "name": .string("vericarry_is_search"),
                    "description": .string("Search Information Space"),
                    "parameters": .object([
                        "type": .string("object"),
                        "properties": .object(["query": .object(["type": .string("string")])]),
                    ]),
                    "strict": .bool(true),
                ]),
            ])
        ]
        let chat = try XCTUnwrap(IRNormalization.chat(messages: messages, tools: tools))
        let responses = try XCTUnwrap(
            IRNormalization.responses(
                chatFormMessages: chat.conversation.renderChatMessages(),
                tools: chat.conversation.renderChatTools()))
        XCTAssertEqual(chat.conversation.tools.first?.strict, true)
        XCTAssertEqual(responses.conversation.tools.first?.strict, true)
        XCTAssertEqual(try chat.canonicalBytes(), try responses.canonicalBytes())
        XCTAssertEqual(
            responses.conversation.renderChatTools().first?.object?["function"]?.object?["strict"],
            .bool(true))
    }

}
