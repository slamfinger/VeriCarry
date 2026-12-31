import Foundation
import XCTest

@testable import VeriCarry

/// Cloud outbound write-back: the client's own request is the base and the
/// host's render (consumption contract, IS block, digest substitution, folded
/// tool legs) is written back onto its items. These tests pin that the text the
/// local engine would see is the text the upstream receives, while everything
/// the renderer does not model stays the client's.
final class CloudOutboundTests: XCTestCase {
    private let contract = "[VeriCarry IS 消费协议] note_id: n1\nclaim"
    private let isBlock = "[IS block]"

    // MARK: Chat

    func testChatWritesContractAndISBlockBackOntoClientMessages() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "messages": [
                ["role": "system", "content": "client-system"],
                ["role": "user", "content": "hi"],
            ],
            "temperature": 0.2,
        ]
        let base = Self.messages(of: json)
        let rendered: [JSONValue] = [
            .object([
                "role": .string("system"),
                "content": .string(contract + "\n\nclient-system"),
            ]),
            .object([
                "role": .string("user"),
                "content": .string(isBlock + "\n\nhi"),
            ]),
        ]
        let out = CloudOutbound.chat(json: json, messages: base)
        let applied = try XCTUnwrap(out.applying(rendered))
        let messages = try XCTUnwrap(applied.body["messages"] as? [[String: Any]])

        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(
            messages[0]["content"] as? String, contract + "\n\nclient-system")
        XCTAssertEqual(messages[1]["content"] as? String, isBlock + "\n\nhi")
        XCTAssertEqual(applied.body["temperature"] as? Double, 0.2)
        XCTAssertEqual(applied.trace, "[CLOUD_OUTBOUND] wire=chat changed=2/2")
    }

    func testChatAppendsAnElementTheRendererAdded() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "messages": [["role": "user", "content": "only system-ish turn"]],
        ]
        let base = Self.messages(of: json)
        var rendered = base
        rendered.append(.object([
            "role": .string("user"), "content": .string(isBlock),
        ]))
        let out = CloudOutbound.chat(json: json, messages: base)
        let applied = try XCTUnwrap(out.applying(rendered))
        let messages = try XCTUnwrap(applied.body["messages"] as? [[String: Any]])

        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["content"] as? String, "only system-ish turn")
        XCTAssertEqual(messages[1]["content"] as? String, isBlock)
    }

    func testChatKeepsMediaPartsAndPrependsThePrefixAsATextPart() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "text", "text": "look"],
                    ["type": "image_url", "image_url": ["url": "data:image/png;base64,AA"]],
                ],
            ]],
        ]
        let base = Self.messages(of: json)
        let rendered: [JSONValue] = [
            .object([
                "role": .string("user"),
                "content": .string(isBlock + "\n\nlook"),
            ]),
        ]
        let out = CloudOutbound.chat(json: json, messages: base)
        let applied = try XCTUnwrap(out.applying(rendered))
        let messages = try XCTUnwrap(applied.body["messages"] as? [[String: Any]])
        let parts = try XCTUnwrap(messages[0]["content"] as? [[String: Any]])

        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0]["type"] as? String, "text")
        XCTAssertEqual(parts[0]["text"] as? String, isBlock + "\n\n")
        XCTAssertEqual(parts[1]["text"] as? String, "look")
        XCTAssertEqual(parts[2]["type"] as? String, "image_url")
        XCTAssertEqual(
            (parts[2]["image_url"] as? [String: Any])?["url"] as? String,
            "data:image/png;base64,AA")
    }

    func testChatFoldsContentButNeverWritesNonJSONToolArguments() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "messages": [
                ["role": "user", "content": "hi"],
                [
                    "role": "assistant",
                    "content": "a long assistant reply",
                    "tool_calls": [[
                        "id": "call_1", "type": "function",
                        "function": ["name": "bash", "arguments": #"{"cmd":"ls -la"}"#],
                    ]],
                ],
                ["role": "tool", "tool_call_id": "call_1", "content": "raw tool output"],
            ],
        ]
        let base = Self.messages(of: json)
        var rendered = base
        rendered[1] = .object([
            "role": .string("assistant"),
            "content": .string("[元素摘要 assistant]"),
            "tool_calls": .array([.object([
                "id": .string("call_1"),
                "type": .string("function"),
                "function": .object([
                    "name": .string("bash"),
                    "arguments": .string("[leg 命令 10 字]\nls -la"),
                ]),
            ])]),
        ])
        rendered[2] = .object([
            "role": .string("tool"),
            "tool_call_id": .string("call_1"),
            "content": .string("[元素摘要 tool]"),
        ])
        let out = CloudOutbound.chat(json: json, messages: base)
        let applied = try XCTUnwrap(out.applying(rendered))
        let messages = try XCTUnwrap(applied.body["messages"] as? [[String: Any]])

        XCTAssertEqual(messages[1]["content"] as? String, "[元素摘要 assistant]")
        let call = try XCTUnwrap(
            (messages[1]["tool_calls"] as? [[String: Any]])?.first)
        let function = try XCTUnwrap(call["function"] as? [String: Any])
        XCTAssertEqual(
            function["arguments"] as? String, #"{"cmd":"ls -la"}"#,
            "a prose digest is not valid JSON arguments and must not be sent")
        XCTAssertEqual(messages[2]["content"] as? String, "[元素摘要 tool]")
        XCTAssertEqual(
            applied.trace,
            "[CLOUD_OUTBOUND] wire=chat changed=2/3 skipped=1:tool_arguments")
    }

    // MARK: Responses

    func testResponsesWritesBackIntoInputItemsAndKeepsOpaqueItems() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "instructions": "be brief",
            "input": [
                ["type": "reasoning", "id": "rs_1", "summary": [String]()],
                [
                    "type": "message", "role": "user",
                    "content": [["type": "input_text", "text": "hi"]],
                ],
                [
                    "type": "function_call", "call_id": "c1", "name": "bash",
                    "arguments": #"{"cmd":"pwd"}"#,
                ],
                ["type": "function_call_output", "call_id": "c1", "output": "/tmp"],
            ],
        ]
        let base: [JSONValue] = [
            .object(["role": .string("system"), "content": .string("be brief")]),
            .object(["role": .string("user"), "content": .string("hi")]),
            .object([
                "role": .string("assistant"), "content": .string(""),
                "tool_calls": .array([.object([
                    "id": .string("c1"), "type": .string("function"),
                    "function": .object([
                        "name": .string("bash"),
                        "arguments": .string(#"{"cmd":"pwd"}"#),
                    ]),
                ])]),
            ]),
            .object([
                "role": .string("tool"), "tool_call_id": .string("c1"),
                "content": .string("/tmp"),
            ]),
        ]
        let slots: [CloudOutboundSlot] = [
            .system, .message(1), .toolCall(2), .toolOutput(3),
        ]
        let out = CloudOutbound(
            body: json, messages: base, slots: slots, wire: .responses)
        let rendered: [JSONValue] = [
            .object([
                "role": .string("system"),
                "content": .string(contract + "\n\nbe brief"),
            ]),
            .object([
                "role": .string("user"), "content": .string(isBlock + "\n\nhi"),
            ]),
            .object([
                "role": .string("assistant"), "content": .string(""),
                "tool_calls": .array([.object([
                    "id": .string("c1"), "type": .string("function"),
                    "function": .object([
                        "name": .string("bash"),
                        "arguments": .string("[leg 命令 9 字]\npwd"),
                    ]),
                ])]),
            ]),
            .object([
                "role": .string("tool"), "tool_call_id": .string("c1"),
                "content": .string("[元素摘要 tool]"),
            ]),
        ]
        let applied = try XCTUnwrap(out.applying(rendered))
        let input = try XCTUnwrap(applied.body["input"] as? [[String: Any]])

        XCTAssertEqual(applied.body["instructions"] as? String, contract + "\n\nbe brief")
        XCTAssertEqual(input.count, 4, "opaque items keep their position")
        XCTAssertEqual(input[0]["type"] as? String, "reasoning")
        let content = try XCTUnwrap(input[1]["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["text"] as? String, isBlock + "\n\n")
        XCTAssertEqual(content[1]["text"] as? String, "hi")
        XCTAssertEqual(
            input[2]["arguments"] as? String, #"{"cmd":"pwd"}"#,
            "non-JSON folded arguments stay the client's")
        XCTAssertEqual(input[3]["output"] as? String, "[元素摘要 tool]")
        XCTAssertEqual(
            applied.trace,
            "[CLOUD_OUTBOUND] wire=responses changed=3/4"
                + " skipped=1:tool_arguments")
    }

    func testResponsesInputStringIsRewrittenInPlace() throws {
        let json: [String: Any] = ["model": "cloud:route", "input": "hi"]
        let base: [JSONValue] = [
            .object(["role": .string("user"), "content": .string("hi")]),
        ]
        let out = CloudOutbound(
            body: json, messages: base, slots: [.inputString], wire: .responses)
        let applied = try XCTUnwrap(out.applying([
            .object(["role": .string("user"), "content": .string(isBlock + "\n\nhi")]),
        ]))
        XCTAssertEqual(applied.body["input"] as? String, isBlock + "\n\nhi")
    }

    func testResponsesParentHistoryIsNotWrittenBack() {
        let json: [String: Any] = [
            "model": "cloud:route", "previous_response_id": "resp_1",
            "input": [["type": "message", "role": "user", "content": "hi"]],
        ]
        // `previous_response_id` resolved to a stored parent: the canonical
        // array carries the parent's history while `input` holds this turn only.
        let out = CloudOutbound(
            body: json,
            messages: [
                .object(["role": .string("user"), "content": .string("older")]),
                .object(["role": .string("user"), "content": .string("hi")]),
            ],
            slots: [],
            wire: .responses)
        XCTAssertNil(out.applying(out.messages),
                     "a merged render must not be written into this request")
        let body = HTTPServer.cloudOutboundBody(out, rendered: out.messages, clientBody: json)
        let input = body["input"] as? [[String: Any]]
        XCTAssertEqual(input?.count, 1)
        XCTAssertEqual(input?.first?["content"] as? String, "hi")
    }

    // MARK: Anthropic

    func testAnthropicWritesTextAndToolResultEditsTogetherOnTheOriginalBlocks() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "system": [
                ["type": "text", "text": "client-system", "cache_control": ["type": "ephemeral"]],
            ],
            "messages": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "tool_result", "tool_use_id": "t1",
                            "content": "raw tool output ...",
                        ],
                        ["type": "text", "text": "question"],
                    ],
                ],
                [
                    "role": "assistant",
                    "content": [
                        [
                            "type": "text", "text": "assistant prose",
                            "cache_control": ["type": "ephemeral"],
                        ],
                        ["type": "tool_use", "id": "t2", "name": "bash", "input": ["cmd": "ls"]],
                    ],
                ],
            ],
        ]
        // The chat form the adapter renders from that body: system, the user
        // text element, one tool element per tool_result, the assistant turn.
        let base: [JSONValue] = [
            .object(["role": .string("system"), "content": .string("client-system")]),
            .object(["role": .string("user"), "content": .string("question")]),
            .object([
                "role": .string("tool"), "tool_call_id": .string("t1"),
                "content": .string("raw tool output ..."),
            ]),
            .object([
                "role": .string("assistant"), "content": .string(""),
                "tool_calls": .array([.object([
                    "id": .string("t2"), "type": .string("function"),
                    "function": .object([
                        "name": .string("bash"), "arguments": .string(#"{"cmd":"ls"}"#),
                    ]),
                ])]),
            ]),
        ]
        let slots = CloudOutbound.anthropicSlots(
            system: json["system"], messages: json["messages"])
        XCTAssertEqual(slots, [
            .system, .message(0), .block(message: 0, block: 0), .message(1),
        ])
        let out = CloudOutbound.anthropic(json: json, messages: base)
        XCTAssertEqual(out.slots, slots)

        let rendered: [JSONValue] = [
            .object([
                "role": .string("system"),
                "content": .string(contract + "\n\nclient-system"),
            ]),
            .object([
                "role": .string("user"), "content": .string(isBlock + "\n\nquestion"),
            ]),
            .object([
                "role": .string("tool"), "tool_call_id": .string("t1"),
                "content": .string("[Earlier turn t1]"),
            ]),
            .object([
                "role": .string("assistant"),
                "content": .string("[Earlier turn t1]"),
                "tool_calls": .array([.object([
                    "id": .string("t2"), "type": .string("function"),
                    "function": .object([
                        "name": .string("bash"),
                        "arguments": .string("[leg 命令 8 字]\nls"),
                    ]),
                ])]),
            ]),
        ]
        let applied = try XCTUnwrap(out.applying(rendered))

        let system = try XCTUnwrap(applied.body["system"] as? [[String: Any]])
        XCTAssertEqual(system.count, 2)
        XCTAssertEqual(system[0]["text"] as? String, contract + "\n\n")
        XCTAssertEqual(system[1]["text"] as? String, "client-system")
        XCTAssertEqual(
            (system[1]["cache_control"] as? [String: Any])?["type"] as? String,
            "ephemeral")

        let messages = try XCTUnwrap(applied.body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        let userBlocks = try XCTUnwrap(messages[0]["content"] as? [[String: Any]])
        XCTAssertEqual(userBlocks.count, 3, "prefix block inserted after the tool_result")
        XCTAssertEqual(userBlocks[0]["type"] as? String, "tool_result")
        XCTAssertEqual(userBlocks[0]["content"] as? String, "[Earlier turn t1]")
        XCTAssertEqual(userBlocks[1]["type"] as? String, "text")
        XCTAssertEqual(userBlocks[1]["text"] as? String, isBlock + "\n\n")
        XCTAssertEqual(userBlocks[2]["text"] as? String, "question")

        let assistantBlocks = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertEqual(assistantBlocks.count, 2)
        XCTAssertEqual(assistantBlocks[0]["type"] as? String, "text")
        XCTAssertEqual(assistantBlocks[0]["text"] as? String, "[Earlier turn t1]")
        XCTAssertEqual(
            (assistantBlocks[0]["cache_control"] as? [String: Any])?["type"] as? String,
            "ephemeral")
        XCTAssertEqual(assistantBlocks[1]["type"] as? String, "tool_use")
        XCTAssertEqual(
            (assistantBlocks[1]["input"] as? [String: Any])?["cmd"] as? String,
            "ls",
            "a folded prose argument is not a JSON object and stays the client's")
        XCTAssertTrue(applied.trace?.contains("skipped=1:tool_arguments") == true)
    }

    func testAnthropicMisalignedSlotsFailClosed() {
        let json: [String: Any] = [
            "model": "cloud:route",
            "messages": [["role": "user", "content": "hi"]],
        ]
        let out = CloudOutbound(
            body: json,
            messages: [.object(["role": .string("user"), "content": .string("hi")])],
            slots: [],
            wire: .anthropic)
        XCTAssertNil(out.applying(out.messages))
    }

    /// An image block keeps its message rendered, so the slot mirrors the
    /// adapter (message 0) and the prefix write-back inserts one text block in
    /// front of the client's own blocks without touching the image.
    func testAnthropicImageMessageAlignsAndKeepsItsImageBlock() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "text", "text": "look"],
                    ["type": "image", "source": [
                        "type": "base64", "media_type": "image/png", "data": "AA",
                    ]],
                ],
            ]],
        ]
        XCTAssertEqual(
            CloudOutbound.anthropicSlots(system: nil, messages: json["messages"]),
            [.message(0)])
        let imageBlock: JSONValue = .object([
            "type": .string("image"),
            "source": .object([
                "type": .string("base64"), "media_type": .string("image/png"),
                "data": .string("AA"),
            ]),
        ])
        let content: JSONValue = .array([
            .object(["type": .string("text"), "text": .string("look")]),
            imageBlock,
        ])
        let base: [JSONValue] = [.object([
            "role": .string("user"), "content": content,
        ])]
        let rendered: [JSONValue] = [.object([
            "role": .string("user"),
            "content": TurnDigestRendering.prefixingContent(content, with: "block"),
        ])]
        let out = CloudOutbound.anthropic(json: json, messages: base)
        let applied = try XCTUnwrap(out.applying(rendered))
        let messages = try XCTUnwrap(applied.body["messages"] as? [[String: Any]])
        let blocks = try XCTUnwrap(messages[0]["content"] as? [[String: Any]])
        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks[0]["type"] as? String, "text")
        XCTAssertEqual(blocks[0]["text"] as? String, "block\n\n")
        XCTAssertEqual(blocks[1]["text"] as? String, "look")
        XCTAssertEqual(blocks[2]["type"] as? String, "image")
    }

    /// A Claude Code `role: "system"` entry riding inside `messages` keeps its
    /// own slot; a prefix written back to it inserts one text block and leaves
    /// the client's cached block byte-identical, like any other message.
    func testAnthropicRoleSystemMessageAlignsAndKeepsItsBlock() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "system": "client-system",
            "messages": [
                ["role": "user", "content": "question"],
                [
                    "role": "system",
                    "content": [[
                        "type": "text", "text": "ENV-BLOCK",
                        "cache_control": ["type": "ephemeral"],
                    ]],
                ],
            ],
        ]
        let messages: [JSONValue] = [
            .object(["role": .string("system"), "content": .string("client-system")]),
            .object(["role": .string("user"), "content": .string("question")]),
            .object(["role": .string("system"), "content": .string("ENV-BLOCK")]),
        ]
        XCTAssertEqual(
            CloudOutbound.anthropicSlots(system: json["system"], messages: json["messages"]),
            [.system, .message(0), .message(1)])
        let out = CloudOutbound.anthropic(json: json, messages: messages)
        XCTAssertTrue(out.aligned)
        let rendered: [JSONValue] = [
            .object(["role": .string("system"), "content": .string("client-system")]),
            .object(["role": .string("user"), "content": .string("question")]),
            .object([
                "role": .string("system"), "content": .string("prefix\n\nENV-BLOCK"),
            ]),
        ]
        let applied = try XCTUnwrap(out.applying(rendered))
        let rawMessages = try XCTUnwrap(applied.body["messages"] as? [[String: Any]])
        let blocks = try XCTUnwrap(rawMessages[1]["content"] as? [[String: Any]])
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks[0]["type"] as? String, "text")
        XCTAssertEqual(blocks[0]["text"] as? String, "prefix\n\n")
        XCTAssertEqual(blocks[1]["text"] as? String, "ENV-BLOCK")
        XCTAssertEqual(
            (blocks[1]["cache_control"] as? [String: Any])?["type"] as? String,
            "ephemeral")
    }

    /// `/v1/messages` writes the contract into `system` before the turn parses
    /// the body. The render sees that marker and leaves the block alone, and
    /// the write-back must not add a second copy.
    func testRouteLevelAnthropicContractIsNotDuplicated() {
        let json = HTTPServer.carryingContract(
            [
                "model": "cloud:route",
                "system": "client-system",
                "messages": [["role": "user", "content": "hi"]],
            ],
            wire: .anthropic, additions: [])
        let contracted = ISConsumptionProtocol.block() + "\n\nclient-system"
        let base: [JSONValue] = [
            .object(["role": .string("system"), "content": .string(contracted)]),
            .object(["role": .string("user"), "content": .string("hi")]),
        ]
        let out = CloudOutbound.anthropic(json: json, messages: base)
        XCTAssertEqual(out.slots, [.system, .message(0)])
        let body = HTTPServer.cloudOutboundBody(out, rendered: base, clientBody: json)

        XCTAssertEqual(body["system"] as? String, contracted)
        let messages = body["messages"] as? [[String: Any]]
        XCTAssertEqual(messages?.count, 1)
        XCTAssertEqual(messages?.first?["content"] as? String, "hi")
    }

    // MARK: Host integration

    /// The protocol is a code constant: a store with no contract@owner still
    /// gets the block, so no wire goes out without the consumption protocol.
    func testOutboundBodyCarriesBuiltInContractWhenRenderDidNotRun() {
        let json: [String: Any] = [
            "model": "cloud:route",
            "messages": [["role": "user", "content": "hi"]],
        ]
        let base = Self.messages(of: json)
        let out = CloudOutbound.chat(json: json, messages: base)
        // IS degraded: the render handed back the client's own array.
        let body = HTTPServer.cloudOutboundBody(out, rendered: base, clientBody: json)
        let messages = try? XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages?.count, 2, "the chat wire needs a system slot for the contract")
        XCTAssertEqual(messages?.first?["role"] as? String, "system")
        XCTAssertTrue(
            (messages?.first?["content"] as? String ?? "")
                .hasPrefix("[VeriCarry IS 消费协议] \(ISConsumptionProtocol.version)\n"))
        XCTAssertEqual(messages?.last?["content"] as? String, "hi")
    }

    func testOutboundBodyKeepsContractTheRendererWrote() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "messages": [["role": "user", "content": "hi"]],
        ]
        let base = Self.messages(of: json)
        let rendered: [JSONValue] = [
            .object(["role": .string("user"), "content": .string(contract + "\n\nhi")]),
        ]
        let out = CloudOutbound.chat(json: json, messages: base)
        let body = HTTPServer.cloudOutboundBody(out, rendered: rendered, clientBody: json)
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages[0]["content"] as? String, contract + "\n\nhi")
        XCTAssertFalse(
            (messages[0]["content"] as? String ?? "").hasPrefix("[VeriCarry IS 消费协议] note_id: n1\nclaim\n\n[VeriCarry"),
            "the contract is written once")
    }

    /// The body the write-back produces is the body `passthroughRequest`
    /// serializes: one upstream request carrying the client's wire, the
    /// provider's model name and the rendered text.
    func testAppliedChatBodyIsWhatTheUpstreamRequestSerializes() throws {
        let json: [String: Any] = [
            "model": "route",
            "messages": [["role": "user", "content": "hi"]],
        ]
        let base = Self.messages(of: json)
        let rendered: [JSONValue] = [
            .object(["role": .string("user"), "content": .string(isBlock + "\n\nhi")]),
        ]
        let out = CloudOutbound.chat(json: json, messages: base)
        let body = HTTPServer.cloudOutboundBody(out, rendered: rendered, clientBody: json)
        let profile = CloudAPIProfile(
            name: "bailian", baseURL: "https://example.test/v1",
            model: "provider-model", wire: .chat)
        let request = try HTTPServer.passthroughRequest(
            json: body, profile: profile, apiKey: "key")
        let data = try XCTUnwrap(request.httpBody)
        let decoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try XCTUnwrap(decoded["messages"] as? [[String: Any]])

        XCTAssertEqual(decoded["model"] as? String, "provider-model")
        // The rendered text is written back; the contract rides the system slot
        // in front of it, as a code constant with no note in the test store.
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first?["role"] as? String, "system")
        XCTAssertTrue(
            (messages.first?["content"] as? String ?? "")
                .hasPrefix("[VeriCarry IS 消费协议] \(ISConsumptionProtocol.version)\n"))
        XCTAssertEqual(messages.last?["content"] as? String, isBlock + "\n\nhi")
    }

    func testChatWritesJSONSafeArgumentsPerCallWithoutDroppingTheOther() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "messages": [
                ["role": "user", "content": "hi"],
                [
                    "role": "assistant", "content": "a long reply",
                    "tool_calls": [
                        [
                            "id": "c1", "type": "function",
                            "function": ["name": "bash", "arguments": #"{"cmd":"ls -la"}"#],
                        ],
                        [
                            "id": "c2", "type": "function",
                            "function": ["name": "read", "arguments": #"{"path":"a.swift"}"#],
                        ],
                    ],
                ],
            ],
        ]
        let base = Self.messages(of: json)
        var rendered = base
        rendered[1] = .object([
            "role": .string("assistant"),
            "content": .string("[元素摘要 assistant]"),
            "tool_calls": .array([
                .object([
                    "id": .string("c1"), "type": .string("function"),
                    "function": .object([
                        "name": .string("bash"),
                        "arguments": .string(#"{"cmd":"ls"}"#),
                    ]),
                ]),
                .object([
                    "id": .string("c2"), "type": .string("function"),
                    "function": .object([
                        "name": .string("read"),
                        "arguments": .string("[leg 命令 19 字]\nread a.swift"),
                    ]),
                ]),
            ]),
        ])
        let out = CloudOutbound.chat(json: json, messages: base)
        let applied = try XCTUnwrap(out.applying(rendered))
        let messages = try XCTUnwrap(applied.body["messages"] as? [[String: Any]])
        let calls = try XCTUnwrap(messages[1]["tool_calls"] as? [[String: Any]])

        XCTAssertEqual(messages[1]["content"] as? String, "[元素摘要 assistant]")
        XCTAssertEqual(
            (calls[0]["function"] as? [String: Any])?["arguments"] as? String,
            #"{"cmd":"ls"}"#)
        XCTAssertEqual(
            (calls[1]["function"] as? [String: Any])?["arguments"] as? String,
            #"{"path":"a.swift"}"#,
            "one prose argument must not roll back the other call's JSON rewrite")
        XCTAssertEqual(
            applied.trace,
            "[CLOUD_OUTBOUND] wire=chat changed=1/2 skipped=1:tool_arguments")
    }

    func testResponsesMessageWritesJSONSafeArgumentsPerCall() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "input": [[
                "type": "message", "role": "assistant", "content": "hello",
                "tool_calls": [
                    [
                        "id": "c1", "type": "function",
                        "function": ["name": "bash", "arguments": #"{"cmd":"ls -la"}"#],
                    ],
                    [
                        "id": "c2", "type": "function",
                        "function": ["name": "read", "arguments": #"{"path":"a.swift"}"#],
                    ],
                ],
            ]],
        ]
        let base: [JSONValue] = [
            .object([
                "role": .string("assistant"), "content": .string(""),
                "tool_calls": .array([
                    .object([
                        "id": .string("c1"), "type": .string("function"),
                        "function": .object([
                            "name": .string("bash"),
                            "arguments": .string(#"{"cmd":"ls -la"}"#),
                        ]),
                    ]),
                    .object([
                        "id": .string("c2"), "type": .string("function"),
                        "function": .object([
                            "name": .string("read"),
                            "arguments": .string(#"{"path":"a.swift"}"#),
                        ]),
                    ]),
                ]),
            ]),
        ]
        let rendered: [JSONValue] = [
            .object([
                "role": .string("assistant"),
                "content": .string("[元素摘要 assistant]"),
                "tool_calls": .array([
                    .object([
                        "id": .string("c1"), "type": .string("function"),
                        "function": .object([
                            "name": .string("bash"),
                            "arguments": .string(#"{"cmd":"ls"}"#),
                        ]),
                    ]),
                    .object([
                        "id": .string("c2"), "type": .string("function"),
                        "function": .object([
                            "name": .string("read"),
                            "arguments": .string("[leg 命令 19 字]\nread a.swift"),
                        ]),
                    ]),
                ]),
            ]),
        ]
        let slots = CloudOutbound.responsesSlots(input: json["input"], instructions: nil)
        XCTAssertEqual(slots, [.message(0)])
        let out = CloudOutbound(
            body: json, messages: base, slots: slots, wire: .responses)
        let applied = try XCTUnwrap(out.applying(rendered))
        let input = try XCTUnwrap(applied.body["input"] as? [[String: Any]])
        let calls = try XCTUnwrap(input[0]["tool_calls"] as? [[String: Any]])

        XCTAssertEqual(input[0]["content"] as? String, "[元素摘要 assistant]")
        XCTAssertEqual(
            (calls[0]["function"] as? [String: Any])?["arguments"] as? String,
            #"{"cmd":"ls"}"#)
        XCTAssertEqual(
            (calls[1]["function"] as? [String: Any])?["arguments"] as? String,
            #"{"path":"a.swift"}"#)
        XCTAssertEqual(
            applied.trace,
            "[CLOUD_OUTBOUND] wire=responses changed=1/1"
                + " skipped=1:tool_arguments")
    }

    func testResponsesCustomToolCallKeepsItsFreeformInput() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "input": [[
                "type": "custom_tool_call", "call_id": "c1",
                "name": "apply_patch", "input": "*** Begin Patch\nxxx",
            ]],
        ]
        let base: [JSONValue] = [
            .object([
                "role": .string("assistant"), "content": .string(""),
                "tool_calls": .array([.object([
                    "id": .string("c1"), "type": .string("function"),
                    "function": .object([
                        "name": .string("apply_patch"),
                        "arguments": .string(#"{"input":"*** Begin Patch\nxxx"}"#),
                    ]),
                ])]),
            ]),
        ]
        let rendered: [JSONValue] = [
            .object([
                "role": .string("assistant"), "content": .string(""),
                "tool_calls": .array([.object([
                    "id": .string("c1"), "type": .string("function"),
                    "function": .object([
                        "name": .string("apply_patch"),
                        "arguments": .string("[leg 命令 20 字]\napply_patch"),
                    ]),
                ])]),
            ]),
        ]
        let slots = CloudOutbound.responsesSlots(input: json["input"], instructions: nil)
        XCTAssertEqual(slots, [.toolCall(0)])
        let out = CloudOutbound(
            body: json, messages: base, slots: slots, wire: .responses)
        let applied = try XCTUnwrap(out.applying(rendered))
        let input = try XCTUnwrap(applied.body["input"] as? [[String: Any]])

        XCTAssertEqual(input[0]["input"] as? String, "*** Begin Patch\nxxx")
        XCTAssertNil(input[0]["arguments"])
        XCTAssertEqual(
            applied.trace,
            "[CLOUD_OUTBOUND] wire=responses changed=0/1"
                + " skipped=1:tool_arguments")
    }

    func testMediaOnlyMessageGetsTheISBlockAsANewTextPart() throws {
        let json: [String: Any] = [
            "model": "cloud:route",
            "messages": [[
                "role": "user",
                "content": [[
                    "type": "image_url",
                    "image_url": ["url": "data:image/png;base64,AA"],
                ]],
            ]],
        ]
        let base = Self.messages(of: json)
        let rendered: [JSONValue] = [
            .object(["role": .string("user"), "content": .string(isBlock)]),
        ]
        let out = CloudOutbound.chat(json: json, messages: base)
        let applied = try XCTUnwrap(out.applying(rendered))
        let messages = try XCTUnwrap(applied.body["messages"] as? [[String: Any]])
        let parts = try XCTUnwrap(messages[0]["content"] as? [[String: Any]])

        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts[0]["type"] as? String, "text")
        XCTAssertEqual(parts[0]["text"] as? String, isBlock)
        XCTAssertEqual(parts[1]["type"] as? String, "image_url")
    }

    private static func messages(of json: [String: Any]) -> [JSONValue] {
        (json["messages"] as? [Any])?.map { JSONValue.any($0) } ?? []
    }
}
