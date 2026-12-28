import XCTest

@testable import VeriCarry

/// L35: unit tests for three ingress shapes → canonical IR, plus a "same input, same output"
/// byte-stability self-test. Fixtures come from real client shapes (00142793 sample evidence;
/// DB keeps user/assistant only, tools are wire-only; codex uses responses items + developer role).
final class IRTests: XCTestCase {

    // MARK: - Fixtures

    private static let chatWireJSON = """
    {
      "messages": [
        {"role": "system", "content": "你是仓库助理。"},
        {"role": "user", "content": "读 build 目录"},
        {"role": "assistant", "content": null,
         "tool_calls": [{"id": "call_a", "type": "function",
                         "function": {"name": "read_file", "arguments": "{\\"path\\":\\"build\\"}"}}]},
        {"role": "tool", "tool_call_id": "call_a", "content": "3 files"},
        {"role": "user", "content": [{"type": "text", "text": "总结一下"}]}
      ],
      "tools": [{"type": "function", "function": {"name": "read_file",
                 "description": "读一个文件",
                 "parameters": {"type": "object", "properties": {"path": {"type": "string"}}}}}]
    }
    """

    /// Responses shape **of the same session** as chatWireJSON: instructions + items.
    private static let responsesWireJSON = """
    {
      "instructions": "你是仓库助理。",
      "input": [
        {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "读 build 目录"}]},
        {"type": "function_call", "call_id": "call_a", "name": "read_file", "arguments": "{\\"path\\":\\"build\\"}"},
        {"type": "function_call_output", "call_id": "call_a", "output": "3 files"},
        {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "总结一下"}]}
      ],
      "tools": [{"type": "function", "name": "read_file", "description": "读一个文件",
                 "parameters": {"type": "object", "properties": {"path": {"type": "string"}}}}]
    }
    """

    private static func decode(_ json: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    private static func arrayOrNil(_ value: JSONValue?) -> [JSONValue]? {
        guard case .array(let items)? = value else { return nil }
        return items
    }

    private static func array(_ value: JSONValue?) throws -> [JSONValue] {
        guard case .array(let items)? = value else {
            XCTFail("expected array in wire fixture")
            return []
        }
        return items
    }

    private static func chatConversation() throws -> IRConversation {
        let object = try XCTUnwrap(try decode(chatWireJSON).object)
        return try ChatIRAdapter().adapt(
            messages: try array(object["messages"]),
            tools: Self.arrayOrNil(object["tools"]))
    }

    private static func responsesConversation() throws -> IRConversation {
        let object = try XCTUnwrap(try decode(responsesWireJSON).object)
        return try ResponsesIRAdapter().adapt(
            input: object["input"] ?? .null,
            instructions: object["instructions"]?.string,
            tools: Self.arrayOrNil(object["tools"]))
    }

    // MARK: - Chat Completions adapter

    func testChatAdapterCoversFullShape() throws {
        let conversation = try Self.chatConversation()
        XCTAssertEqual(conversation.messages.count, 5)
        XCTAssertEqual(conversation.messages[0].role, .system)
        XCTAssertEqual(conversation.messages[2].toolCalls?.count, 1)
        XCTAssertEqual(conversation.messages[2].toolCalls?.first?.name, "read_file")
        XCTAssertEqual(conversation.messages[2].toolCalls?.first?.argumentsJSON, "{\"path\":\"build\"}")
        XCTAssertNil(conversation.messages[2].content)
        XCTAssertEqual(conversation.messages[3].role, .tool)
        XCTAssertEqual(conversation.messages[3].toolCallID, "call_a")
        XCTAssertEqual(conversation.messages[4].content, [.text("总结一下")])
        XCTAssertEqual(conversation.tools.count, 1)
        XCTAssertEqual(conversation.tools[0].name, "read_file")
        XCTAssertTrue(conversation.tools[0].parametersJSON?.contains("\"path\"") == true)
    }

    // MARK: - Responses adapter

    func testResponsesAdapterCoversCodexShape() throws {
        let conversation = try Self.responsesConversation()
        XCTAssertEqual(conversation.messages.count, 5)
        XCTAssertEqual(conversation.messages[0].role, .system)
        XCTAssertEqual(conversation.messages[0].content, [.text("你是仓库助理。")])
        XCTAssertEqual(conversation.messages[2].toolCalls?.first?.callID, "call_a")
        XCTAssertEqual(conversation.messages[3].role, .tool)
        XCTAssertEqual(conversation.messages[3].content, [.text("3 files")])
        XCTAssertEqual(conversation.tools[0].name, "read_file")
    }

    /// Cross-adapter: one session's chat and responses forms normalise to the **same bytes**.
    /// This is the positive control for canonical IR "same semantics ⇒ same bytes".
    func testCrossAdapterCanonicalEquivalence() throws {
        let chat = try Self.chatConversation()
        let responses = try Self.responsesConversation()
        XCTAssertEqual(chat, responses)
        XCTAssertEqual(try chat.canonicalBytes(), try responses.canonicalBytes())
    }

    // MARK: - Byte stability (same input, same output)

    func testCanonicalBytesAreStableAcrossRuns() throws {
        let conversation = try Self.chatConversation()
        let first = try conversation.canonicalBytes()
        for _ in 0..<3 {
            XCTAssertEqual(try conversation.canonicalBytes(), first)
        }
        // Byte surface is valid UTF-8 JSON with deterministic top-level key order (sortedKeys).
        let text = String(data: first, encoding: .utf8) ?? ""
        XCTAssertTrue(text.hasPrefix("{\"messages\":["))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: first, options: [.fragmentsAllowed]) as? [String: Any] != nil, true)
    }

    /// Same session, different key insertion order — canonical output must match byte for byte.
    func testCanonicalBytesIgnoreWireKeyOrder() throws {
        let reordered = """
        {
          "tools": [{"function": {"parameters": {"properties": {"path": {"type": "string"}}, "type": "object"},
                     "description": "读一个文件", "name": "read_file"}, "type": "function"}],
          "messages": [
            {"content": "你是仓库助理。", "role": "system"},
            {"content": "读 build 目录", "role": "user"},
            {"tool_calls": [{"function": {"arguments": "{\\"path\\":\\"build\\"}", "name": "read_file"},
                             "id": "call_a", "type": "function"}],
             "content": null, "role": "assistant"},
            {"content": "3 files", "tool_call_id": "call_a", "role": "tool"},
            {"content": [{"text": "总结一下", "type": "text"}], "role": "user"}
          ]
        }
        """
        let object = try XCTUnwrap(try Self.decode(reordered).object)
        let conversation = try ChatIRAdapter().adapt(
            messages: try Self.array(object["messages"]),
            tools: Self.arrayOrNil(object["tools"]))
        XCTAssertEqual(try conversation.canonicalBytes(), try Self.chatConversation().canonicalBytes())
    }

    // MARK: - fail-closed rejection surface

    func testChatAdapterRejectsOutOfRangeShapes() {
        let adapter = ChatIRAdapter()
        XCTAssertThrowsError(try adapter.adapt(
            messages: [.object(["role": .string("engine"), "content": .string("x")])])) { error in
            XCTAssertEqual(error as? IRAdapterError, .unsupportedRole("engine"))
        }
        XCTAssertThrowsError(try adapter.adapt(messages: [.object([
            "role": .string("user"),
            "content": .array([.object(["type": .string("text"), "text": .number(42)])]),
        ])])) { error in
            XCTAssertEqual(error as? IRAdapterError, .missingField("content part text"))
        }
        XCTAssertThrowsError(try adapter.adapt(
            messages: [.object(["role": .string("tool"), "content": .string("r")])])) { error in
            XCTAssertEqual(error as? IRAdapterError, .missingField("tool_call_id"))
        }
    }

    /// An image part is legal input, not a rejection: it keeps its own slot as a
    /// verbatim opaque part, the text beside it stays text, and rendering puts the
    /// original object back so normalize → render → normalize is the same bytes.
    func testImagePartKeepsItsSlotAsOpaqueAndRoundTrips() throws {
        let messages = try XCTUnwrap(try Self.decode(
            """
            [{"role": "user", "content": [
              {"type": "text", "text": "看图"},
              {"type": "image_url", "image_url": {"url": "data:image/png;base64,AA"}}]}]
            """).array ?? [])
        let conversation = try ChatIRAdapter().adapt(messages: messages)
        XCTAssertEqual(conversation.messages.count, 1)
        XCTAssertEqual(conversation.messages[0].content?.count, 2)
        XCTAssertEqual(conversation.messages[0].content?.first, .text("看图"))
        let rendered = conversation.renderChatMessages()
        XCTAssertEqual(rendered[0].object?["content"]?.array?.count, 2)
        XCTAssertEqual(
            rendered[0].object?["content"]?.array?[1].object?["type"]?.string, "image_url")
        XCTAssertEqual(
            rendered[0].object?["content"]?.messageText, "看图",
            "the image part carries no engine text")
        let again = try ChatIRAdapter().adapt(messages: rendered)
        XCTAssertEqual(try again.canonicalBytes(), try conversation.canonicalBytes())
        // IRNormalization no longer fails the whole request over an attachment.
        XCTAssertNotNil(IRNormalization.chat(messages: messages, tools: nil))
    }

    /// Responses: input_image inside a message content array is kept verbatim on
    /// the rendered chat-form array; text-only messages still render a string.
    func testResponsesImagePartSurvivesRendering() throws {
        let input = try Self.decode(
            """
            [{"type": "message", "role": "user", "content": [
               {"type": "input_text", "text": "看图"},
               {"type": "input_image", "image_url": "data:image/png;base64,AA"}]},
             {"type": "message", "role": "user", "content": [
               {"type": "input_text", "text": "纯文本"}]}]
            """)
        let conversation = try ResponsesIRAdapter().adapt(input: input)
        let rendered = conversation.renderResponsesMessages()
        XCTAssertEqual(rendered.count, 2)
        XCTAssertEqual(rendered[0].object?["content"]?.array?.count, 2)
        XCTAssertEqual(
            rendered[0].object?["content"]?.array?[1].object?["type"]?.string, "input_image")
        XCTAssertEqual(rendered[0].object?["content"]?.messageText, "看图")
        XCTAssertEqual(rendered[1].object?["content"]?.string, "纯文本")
        // A message that carries both text and tool calls keeps its content.
        let both = try XCTUnwrap(try Self.decode(
            """
            [{"type": "message", "role": "assistant", "content": [
               {"type": "output_text", "text": "看图结果"}],
              "tool_calls": [{"id": "call_1", "type": "function",
                "function": {"name": "lookup", "arguments": "{}"}}]}]
            """))
        let withCalls = try ResponsesIRAdapter().adapt(input: both).renderResponsesMessages()
        XCTAssertEqual(withCalls[0].object?["content"]?.string, "看图结果")
        XCTAssertEqual(withCalls[0].object?["tool_calls"]?.array?.count, 1)
    }

    /// Anthropic: an image block next to text is kept as an opaque part rather
    /// than only flagging the message; a message of image blocks only keeps its slot.
    func testAnthropicImageBlocksSurvive() throws {
        let messages = try XCTUnwrap(try Self.decode(
            """
            [{"role": "user", "content": [
               {"type": "text", "text": "看图"},
               {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "AA"}}]}]
            """).array)
        let conversation = try AnthropicIRAdapter().adapt(system: nil, messages: messages)
        XCTAssertEqual(conversation.messages.count, 1)
        XCTAssertEqual(conversation.messages[0].content?.count, 2)
        let rendered = conversation.renderResponsesMessages()
        XCTAssertEqual(
            rendered[0].object?["content"]?.array?[1].object?["type"]?.string, "image")
        let imagesOnly = try XCTUnwrap(try Self.decode(
            """
            [{"role": "user", "content": [
               {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "AA"}}]}]
            """).array)
        let only = try AnthropicIRAdapter().adapt(system: nil, messages: imagesOnly)
        XCTAssertEqual(only.messages.count, 1)
        XCTAssertEqual(only.messages[0].role, .user)
        XCTAssertEqual(only.renderResponsesMessages().count, 1)
    }

    func testResponsesAdapterKeepsUnknownItemsAsOpaqueSlots() throws {
        let adapter = ResponsesIRAdapter()
        let conversation = try adapter.adapt(
            input: .array([.object(["type": .string("reasoning")])]))
        XCTAssertEqual(conversation.messages.count, 1)
        XCTAssertEqual(conversation.messages[0].role, .opaque)
        XCTAssertEqual(conversation.messages[0].name, "reasoning")
    }

    /// Unseen tool types no longer blind the whole IR. IR only answers "what did this request
    /// declare"; unknown types enter the digest as-is, name from name → function.name → type name.
    func testResponsesAdapterPassesThroughUnknownToolTypes() throws {
        let conversation = try ResponsesIRAdapter().adapt(
            input: .string("q"),
            tools: [
                .object(["type": .string("local_shell")]),
                .object([
                    "type": .string("local_shell_call"),
                    "name": .string("run"),
                    "description": .string("run a command"),
                    "env": .object(["cwd": .string("/tmp")]),
                ]),
            ])
        XCTAssertEqual(conversation.tools.map(\.name), ["local_shell", "run"])
        XCTAssertNil(conversation.tools[0].parametersJSON, "只有 type 的类型没有正文可收")
        // canonicalJSON uses JSONEncoder defaults, so `/` is escaped as `\/`.
        XCTAssertEqual(
            conversation.tools[1].parametersJSON,
            "{\"env\":{\"cwd\":\"\\/tmp\"}}")
        XCTAssertEqual(conversation.tools[1].description, "run a command")
    }

    /// Same on the chat side: non-function chat tools are also taken as-is, no longer thrown.
    func testChatAdapterPassesThroughUnknownToolTypes() throws {
        let conversation = try ChatIRAdapter().adapt(
            messages: [.object(["role": .string("user"), "content": .string("q")])],
            tools: [
                .object(["type": .string("web_search")]),
                .object([
                    "type": .string("custom"),
                    "function": .object(["name": .string("apply_patch")]),
                    "format": .object(["syntax": .string("lark")]),
                ]),
            ])
        XCTAssertEqual(conversation.tools.map(\.name), ["web_search", "apply_patch"])
        XCTAssertNil(conversation.tools[0].parametersJSON)
        // Strip only type/name/description; the `function` shell is none of them, keep it as-is.
        XCTAssertEqual(
            conversation.tools[1].parametersJSON,
            "{\"format\":{\"syntax\":\"lark\"},\"function\":{\"name\":\"apply_patch\"}}")
    }

    /// The two non-function tools codex actually sends: custom (apply_patch, with format, no
    /// schema) and built-in web_search. These used to make the whole IR record ok=false, so the
    /// observation point was effectively unwired (measured 2026-12-04 on every request:
    /// `unsupported tool type: custom`).
    func testResponsesAdapterAcceptsCustomAndBuiltinTools() throws {
        let conversation = try ResponsesIRAdapter().adapt(
            input: .string("q"),
            tools: [
                .object([
                    "type": .string("custom"),
                    "name": .string("apply_patch"),
                    "description": .string("Apply a patch to files"),
                    "format": .object([
                        "type": .string("grammar"),
                        "syntax": .string("lark"),
                        "definition": .string("start: begin_patch hunk+ end_patch"),
                    ]),
                ]),
                .object([
                    "type": .string("web_search"),
                ]),
            ])
        XCTAssertEqual(conversation.tools.map(\.name), ["apply_patch", "web_search"])
        XCTAssertTrue(
            conversation.tools[0].parametersJSON?.contains("\"syntax\":\"lark\"") == true,
            "custom 的 format 照实收，不当成 JSON schema")
        XCTAssertNil(conversation.tools[1].parametersJSON, "内置工具没有 schema")
    }

    /// Tool surface of one real codex request: 1 custom (apply_patch) + 10 namespace groups
    /// (MCP tools declared by group) + 1 web_search. Groups must be flattened into each member:
    /// a group is not a callable tool, and when the engine calls the group name as a function the
    /// client looks it up in the default namespace, finding nothing. The flattened member name =
    /// group name + "_" + member name (that is how codex's ToolName is built), carrying the group
    /// name too, since the return function_call must carry it back. DB-wide: 10 812, 1 130, 1 117.
    func testResponsesAdapterAcceptsCodexNamespaceGroups() throws {
        var tools: [JSONValue] = [
            .object([
                "type": .string("custom"),
                "name": .string("apply_patch"),
                "description": .string("Apply a patch to files"),
                "format": .object([
                    "type": .string("grammar"),
                    "syntax": .string("lark"),
                    "definition": .string("start: begin_patch hunk+ end_patch"),
                ]),
            ])
        ]
        for group in ["mcp__vericarry", "mcp__codex_app", "mcp__node_repl"] {
            tools.append(.object([
                "type": .string("namespace"),
                "name": .string(group),
                "description": .string("MCP tools for \(group)"),
                "tools": .array([.object([
                    "name": .string("search"),
                    "description": .string("search the space"),
                ])]),
            ]))
        }
        tools.append(.object(["type": .string("web_search")]))

        let conversation = try ResponsesIRAdapter().adapt(
            input: .string("q"), tools: tools)

        XCTAssertEqual(
            conversation.tools.map(\.flatName),
            [
                "apply_patch", "mcp__vericarry_search", "mcp__codex_app_search",
                "mcp__node_repl_search", "web_search",
            ])
        let member = conversation.tools[1]
        XCTAssertEqual(member.name, "search", "IR 里存客户端声明的成员名，不存拼好的名字")
        XCTAssertEqual(member.namespace, "mcp__vericarry")
        XCTAssertEqual(member.description, "search the space")
        XCTAssertNil(member.parametersJSON, "成员没有 schema 就不造 schema")
        XCTAssertNil(conversation.tools[0].namespace, "顶层工具不属于任何组")
        XCTAssertEqual(
            conversation.toolAddresses,
            [
                "mcp__vericarry_search": IRToolAddress(namespace: "mcp__vericarry", name: "search"),
                "mcp__codex_app_search": IRToolAddress(
                    namespace: "mcp__codex_app", name: "search"),
                "mcp__node_repl_search": IRToolAddress(
                    namespace: "mcp__node_repl", name: "search"),
            ])

        // The table the engine gets has no groups, only members; shape is chat's nested function.
        let rendered = conversation.renderChatTools()
        XCTAssertEqual(rendered.count, 5)
        XCTAssertEqual(
            rendered[1].object?["function"]?.object?["name"]?.string, "mcp__vericarry_search")
    }

    /// A freeform tool (codex's apply_patch) is declared to a chat engine as the one
    /// string the model can fill. Declaring its format grammar as `parameters` hands
    /// the engine a schema nothing can satisfy, so the tool goes unused.
    func testFreeformToolRendersAsOneStringToAChatEngine() throws {
        let conversation = try ResponsesIRAdapter().adapt(
            input: .string("q"),
            tools: [.object([
                "type": .string("custom"),
                "name": .string("apply_patch"),
                "description": .string("apply a patch"),
                "format": .object([
                    "type": .string("grammar"),
                    "syntax": .string("lark"),
                    "definition": .string("start: begin_patch"),
                ]),
            ])])
        let spec = try XCTUnwrap(conversation.tools.first)
        XCTAssertTrue(spec.isFreeform, "the declared type survives the crossing")
        let rendered = conversation.renderChatTools()
        XCTAssertEqual(
            rendered.first?.object?["function"]?.object?["name"]?.string, "apply_patch")
        let parameters = rendered.first?.object?["function"]?.object?["parameters"]?.object
        XCTAssertEqual(parameters?["type"]?.string, "object")
        XCTAssertEqual(
            parameters?["properties"]?.object?["input"]?.object?["type"]?.string, "string")
        XCTAssertEqual(parameters?["required"]?.array?.compactMap(\.string), ["input"])
    }

    /// The reply to that declaration comes back chat-shaped; it is turned into the
    /// item the client declared, because a `function_call` for apply_patch is not
    /// something codex can execute.
    func testFreeformCallComesBackAsCustomToolCall() {
        let state = ResponsesStreamState(freeformNames: ["apply_patch"])
        let events = state.appendToolCall(
            ParsedToolCall(
                id: "call-1", name: "apply_patch",
                arguments: ["input": .string("*** Begin Patch")]))
        let types = events.compactMap { $0["type"] as? String }
        XCTAssertTrue(types.contains("response.custom_tool_call_input.done"))
        let done = events.first { ($0["type"] as? String) == "response.output_item.done" }
        let item = done?["item"] as? [String: Any]
        XCTAssertEqual(item?["type"] as? String, "custom_tool_call")
        XCTAssertEqual(item?["input"] as? String, "*** Begin Patch")
    }

    /// A namespace group without a `tools` array falls back to being recorded as-is: we do not
    /// guess where its members are. This is the flattening fallback, not the main path.
    func testResponsesAdapterNamespaceWithoutBodyHasNoSchema() throws {
        let conversation = try ResponsesIRAdapter().adapt(
            input: .string("q"),
            tools: [.object([
                "type": .string("namespace"), "name": .string("mcp__vericarry"),
            ])])
        XCTAssertEqual(conversation.tools.map(\.name), ["mcp__vericarry"])
        XCTAssertNil(conversation.tools[0].parametersJSON)
        XCTAssertNil(conversation.tools[0].namespace, "兜底记录没有组名可带")
    }

    /// Replaying a namespace function_call: in the flat table it is "group_member", and in
    /// history it must be named the same, or the model sees itself calling a nonexistent tool.
    func testFunctionCallWithNamespaceReplaysUnderItsFlatName() throws {
        let conversation = try ResponsesIRAdapter().adapt(
            input: .array([.object([
                "type": .string("function_call"),
                "call_id": .string("call-1"),
                "namespace": .string("mcp__vericarry"),
                "name": .string("search"),
                "arguments": .string("{}"),
            ])]),
            tools: nil)
        XCTAssertEqual(
            conversation.messages.last?.toolCalls?.first?.name, "mcp__vericarry_search")
    }

    // MARK: - canonical key order for parameters schema

    func testParametersJSONIsCanonical() {
        let a = ChatIRAdapter.canonicalJSON(
            .object(["type": .string("object"), "properties": .object(["path": .object(["type": .string("string")])])]))
        let b = ChatIRAdapter.canonicalJSON(
            .object(["properties": .object(["path": .object(["type": .string("string")])]), "type": .string("object")]))
        XCTAssertEqual(a, b)
        XCTAssertTrue(a?.hasPrefix("{\"properties\":") == true)
    }

    // MARK: - L41 observation surface of the three faces (fail-open, accounting only)

    /// Accounting success path: one `[INGRESS_IR]` line with face, ok, 16-char ir sha and counts.
    func testIRTraceRecordsConvergedRequest() throws {
        var lines: [String] = []
        IRTrace.sink = { lines.append($0) }
        defer { IRTrace.sink = nil }

        IRTrace.emit("chat", Result { try Self.chatConversation() })

        let line = try XCTUnwrap(lines.first)
        XCTAssertTrue(line.hasPrefix("[INGRESS_IR] "), line)
        XCTAssertTrue(line.contains("\"face\":\"chat\""), line)
        XCTAssertTrue(line.contains("\"ok\":true"), line)
        XCTAssertTrue(line.contains("\"messages\":5"), line)
        XCTAssertTrue(line.contains("\"tools\":1"), line)
        let marker = try XCTUnwrap(line.range(of: "\"ir_sha256_16\":\""))
        XCTAssertEqual(line[marker.upperBound...].prefix(16).count, 16)
    }

    /// Trace failure path: when the adapter really rejects a shape (unknown role),
    /// the trace records ok=false and the request still proceeds.
    func testIRTraceIsFailOpen() {
        var lines: [String] = []
        IRTrace.sink = { lines.append($0) }
        defer { IRTrace.sink = nil }

        IRTrace.emit("responses", Result {
            try ResponsesIRAdapter().adapt(
                input: .array([.object(["role": .string("wizard"), "content": .string("x")])]),
                tools: [])
        })

        let line = lines.first ?? ""
        XCTAssertTrue(line.contains("\"ok\":false"), line)
        XCTAssertTrue(line.contains("\"face\":\"responses\""), line)
    }

    // MARK: - Responses wire parity

    /// A freeform tool leg is folded exactly as the wire parser folds it: the call
    /// becomes a function call whose arguments are `{"input": …}`, and its output
    /// becomes a tool message.
    func testResponsesAdapterFoldsFreeformToolLeg() throws {
        let conversation = try ResponsesIRAdapter().adapt(
            input: .array([
                .object([
                    "type": .string("custom_tool_call"),
                    "call_id": .string("c1"),
                    "name": .string("apply_patch"),
                    "input": .string("*** Begin Patch"),
                ]),
                .object([
                    "type": .string("custom_tool_call_output"),
                    "call_id": .string("c1"),
                    "output": .string("Done"),
                ]),
            ]))

        XCTAssertEqual(conversation.messages.count, 2)
        XCTAssertEqual(conversation.messages[0].role, .assistant)
        XCTAssertEqual(conversation.messages[0].toolCalls?.first?.name, "apply_patch")
        XCTAssertEqual(
            conversation.messages[0].toolCalls?.first?.argumentsJSON,
            "{\"input\":\"*** Begin Patch\"}")
        XCTAssertEqual(conversation.messages[1].role, .tool)
        XCTAssertEqual(conversation.messages[1].content, [.text("Done")])
        XCTAssertEqual(conversation.messages[1].toolCallID, "c1")
    }

    /// The Responses wire has always read a message without `role` as user input.
    func testResponsesMessageWithoutRoleIsUser() throws {
        let conversation = try ResponsesIRAdapter().adapt(
            input: .array([.object(["content": .string("hello")])]))
        XCTAssertEqual(conversation.messages.first?.role, .user)
        XCTAssertEqual(conversation.messages.first?.content, [.text("hello")])
    }

    /// A repeated call id is a malformed request on the wire, not a second element.
    func testResponsesAdapterRejectsDuplicateCall() {
        let item = JSONValue.object([
            "type": .string("function_call"),
            "call_id": .string("call_a"),
            "name": .string("read_file"),
            "arguments": .string("{}"),
        ])
        XCTAssertThrowsError(
            try ResponsesIRAdapter().adapt(input: .array([item, item])))
    }

    /// The duplicate rule is the same for a freeform call: a repeated
    /// `custom_tool_call` id is refused, not folded away into one slot.
    func testResponsesAdapterRejectsDuplicateCustomCall() {
        let item = JSONValue.object([
            "type": .string("custom_tool_call"),
            "call_id": .string("call_p"),
            "name": .string("apply_patch"),
            "input": .string("*** Begin Patch"),
        ])
        XCTAssertThrowsError(
            try ResponsesIRAdapter().adapt(input: .array([item, item])))
    }

    /// A tool output that is a JSON number reads as its integer form when it
    /// fits and as its own decimal text when it does not: `Int(1e100)` is a
    /// runtime trap, not a reading.
    func testResponsesAdapterReadsNumericToolOutputWithoutTrapping() throws {
        func toolContent(_ output: JSONValue) throws -> [IRContentPart]? {
            let conversation = try ResponsesIRAdapter().adapt(
                input: .array([
                    .object([
                        "type": .string("function_call"),
                        "call_id": .string("call_a"),
                        "name": .string("counter"),
                        "arguments": .string("{}"),
                    ]),
                    .object([
                        "type": .string("function_call_output"),
                        "call_id": .string("call_a"),
                        "output": output,
                    ]),
                ]))
            return conversation.messages[1].content
        }
        XCTAssertEqual(try toolContent(.number(3.0)), [.text("3")])
        XCTAssertEqual(try toolContent(.number(-2.5)), [.text("-2.5")])
        XCTAssertEqual(try toolContent(.number(1e100)), [.text("1e+100")])
        XCTAssertEqual(try toolContent(.number(-1e100)), [.text("-1e+100")])
        XCTAssertEqual(try toolContent(.bool(true)), [.text("true")])
    }

    /// A text part whose text is the empty string still has a text surface —
    /// the empty one. It must not fall through to the part's own JSON.
    func testResponsesAdapterReadsEmptyTextOutputSurface() throws {
        func toolContent(_ output: JSONValue) throws -> [IRContentPart]? {
            let conversation = try ResponsesIRAdapter().adapt(
                input: .array([
                    .object([
                        "type": .string("function_call"),
                        "call_id": .string("call_a"),
                        "name": .string("read_file"),
                        "arguments": .string("{}"),
                    ]),
                    .object([
                        "type": .string("function_call_output"),
                        "call_id": .string("call_a"),
                        "output": output,
                    ]),
                ]))
            return conversation.messages[1].content
        }
        let emptyTextPart = JSONValue.object([
            "type": .string("input_text"), "text": .string(""),
        ])
        XCTAssertEqual(try toolContent(emptyTextPart), [.text("")])
        XCTAssertEqual(try toolContent(.array([emptyTextPart])), [.text("")])
        // A part with no text surface at all still falls back to its JSON.
        XCTAssertEqual(
            try toolContent(.object(["type": .string("image")])),
            [.text("{\"type\":\"image\"}")])
    }

    /// An output item with no `output` key keeps its slot as empty output;
    /// failing the whole turn would drop a tool leg the client already ran.
    func testResponsesAdapterReadsMissingToolOutputAsEmpty() throws {
        let conversation = try ResponsesIRAdapter().adapt(
            input: .array([
                .object([
                    "type": .string("function_call"),
                    "call_id": .string("call_a"),
                    "name": .string("read_file"),
                    "arguments": .string("{}"),
                ]),
                .object([
                    "type": .string("function_call_output"),
                    "call_id": .string("call_a"),
                ]),
            ]))

        XCTAssertEqual(conversation.messages.count, 2)
        XCTAssertEqual(conversation.messages[1].role, .tool)
        XCTAssertEqual(conversation.messages[1].content, [.text("")])
        XCTAssertEqual(conversation.messages[1].toolCallID, "call_a")
    }

    /// Structured MCP results arrive as content parts, not a string; the parts'
    /// text joins into one tool message so the leg stays readable downstream.
    func testResponsesAdapterReadsContentPartsOutput() throws {
        let conversation = try ResponsesIRAdapter().adapt(
            input: .array([
                .object([
                    "type": .string("function_call"),
                    "call_id": .string("call_a"),
                    "name": .string("vericarry_is_search"),
                    "arguments": .string("{}"),
                ]),
                .object([
                    "type": .string("function_call_output"),
                    "call_id": .string("call_a"),
                    "output": .array([
                        .object([
                            "type": .string("input_text"),
                            "text": .string("Wall time: 0.02 seconds\nOutput:"),
                        ]),
                        .object([
                            "type": .string("input_text"),
                            "text": .string("{\"items\":[]}"),
                        ]),
                    ]),
                ]),
            ]))

        XCTAssertEqual(conversation.messages.count, 2)
        XCTAssertEqual(conversation.messages[1].role, .tool)
        XCTAssertEqual(
            conversation.messages[1].content,
            [.text("Wall time: 0.02 seconds\nOutput:{\"items\":[]}")])
        XCTAssertEqual(conversation.messages[1].toolCallID, "call_a")
    }

    /// The rendered wire form is the chat-form array the parser used to build by
    /// hand: string content, empty content for tool-call turns, tool id preserved.
    func testResponsesRenderMatchesWireShape() throws {
        let conversation = try Self.responsesConversation()
        let rendered = conversation.renderResponsesMessages()

        XCTAssertEqual(rendered, [
            .object(["role": .string("system"), "content": .string("你是仓库助理。")]),
            .object(["role": .string("user"), "content": .string("读 build 目录")]),
            .object([
                "role": .string("assistant"),
                "content": .string(""),
                "tool_calls": .array([.object([
                    "id": .string("call_a"),
                    "type": .string("function"),
                    "function": .object([
                        "name": .string("read_file"),
                        "arguments": .string("{\"path\":\"build\"}"),
                    ]),
                ])]),
            ]),
            .object([
                "role": .string("tool"),
                "tool_call_id": .string("call_a"),
                "content": .string("3 files"),
            ]),
            .object(["role": .string("user"), "content": .string("总结一下")]),
        ])
    }

    // MARK: - Anthropic adapter

    /// One Anthropic turn: the tool result rides inside a user message, but IR
    /// keeps it as its own tool message so all three wires share one shape.
    func testAnthropicAdapterFoldsToolUseAndResult() throws {
        let conversation = try AnthropicIRAdapter().adapt(
            system: .string("你是仓库助理。"),
            messages: [
                .object([
                    "role": .string("user"),
                    "content": .array([
                        .object(["type": .string("text"), "text": .string("读 build 目录")]),
                    ]),
                ]),
                .object([
                    "role": .string("assistant"),
                    "content": .array([
                        .object([
                            "type": .string("tool_use"),
                            "id": .string("toolu_1"),
                            "name": .string("read_file"),
                            "input": .object(["path": .string("build")]),
                        ]),
                    ]),
                ]),
                .object([
                    "role": .string("user"),
                    "content": .array([
                        .object([
                            "type": .string("tool_result"),
                            "tool_use_id": .string("toolu_1"),
                            "content": .string("3 files"),
                        ]),
                    ]),
                ]),
                .object([
                    "role": .string("assistant"),
                    "content": .string("完成"),
                ]),
            ],
            tools: [.object([
                "name": .string("read_file"),
                "description": .string("读一个文件"),
                "input_schema": .object(["type": .string("object")]),
            ])])

        XCTAssertEqual(conversation.messages.map(\.role), [
            .system, .user, .assistant, .tool, .assistant,
        ])
        XCTAssertEqual(conversation.messages[2].toolCalls?.first?.callID, "toolu_1")
        XCTAssertEqual(
            conversation.messages[2].toolCalls?.first?.argumentsJSON, "{\"path\":\"build\"}")
        XCTAssertEqual(conversation.messages[3].toolCallID, "toolu_1")
        XCTAssertEqual(conversation.messages[3].content, [.text("3 files")])
        XCTAssertEqual(conversation.tools.first?.name, "read_file")
        XCTAssertEqual(conversation.tools.first?.parametersJSON, "{\"type\":\"object\"}")
    }

    /// An image-only message has no text surface; it keeps its slot — now as a
    /// user message whose content is the verbatim opaque image part — rather
    /// than shifting every later element index.
    func testAnthropicAdapterKeepsImageOnlyMessageAsOpaque() throws {
        let conversation = try AnthropicIRAdapter().adapt(
            system: nil,
            messages: [.object([
                "role": .string("user"),
                "content": .array([
                    .object([
                        "type": .string("image"),
                        "source": .object(["type": .string("base64")]),
                    ]),
                ]),
            ])])
        XCTAssertEqual(conversation.messages.map(\.role), [.user])
        XCTAssertEqual(conversation.messages[0].content?.count, 1)
        XCTAssertEqual(
            conversation.renderResponsesMessages().first?.object?["content"]?
                .array?.first?.object?["type"]?.string, "image")
    }

    /// Claude Code puts its environment block and runtime token reminder inside
    /// `messages` as `role: "system"` entries. The adapter has to keep them in
    /// place (same slot, same order) instead of refusing the whole request —
    /// one such entry used to fail the IR and leave the host with no history.
    func testAnthropicAdapterKeepsRoleSystemMessagesInPlace() throws {
        let conversation = try AnthropicIRAdapter().adapt(
            system: .string("main system"),
            messages: [
                .object([
                    "role": .string("user"),
                    "content": .array([
                        .object(["type": .string("text"), "text": .string("question")]),
                    ]),
                ]),
                .object([
                    "role": .string("system"),
                    "content": .array([
                        .object(["type": .string("text"), "text": .string("ENV-BLOCK")]),
                    ]),
                ]),
                .object([
                    "role": .string("assistant"),
                    "content": .array([
                        .object([
                            "type": .string("tool_use"), "id": .string("toolu_1"),
                            "name": .string("bash"),
                            "input": .object(["cmd": .string("ls")]),
                        ]),
                    ]),
                ]),
                .object([
                    "role": .string("user"),
                    "content": .array([
                        .object([
                            "type": .string("tool_result"),
                            "tool_use_id": .string("toolu_1"),
                            "content": .string("ok"),
                        ]),
                    ]),
                ]),
                .object([
                    "role": .string("system"),
                    "content": .array([
                        .object(["type": .string("text"), "text": .string("TOTAL-TOKENS")]),
                    ]),
                ]),
            ])

        XCTAssertEqual(conversation.messages.map(\.role), [
            .system, .user, .system, .assistant, .tool, .system,
        ])
        XCTAssertEqual(conversation.messages[2].content, [.text("ENV-BLOCK")])
        XCTAssertEqual(conversation.messages[5].content, [.text("TOTAL-TOKENS")])
        let rendered = conversation.renderResponsesMessages()
        XCTAssertEqual(rendered.map { $0.object?["role"]?.string }, [
            "system", "user", "system", "assistant", "tool", "system",
        ])
        XCTAssertEqual(rendered[2].object?["content"]?.string, "ENV-BLOCK")
        XCTAssertEqual(rendered[5].object?["content"]?.string, "TOTAL-TOKENS")
    }
}
