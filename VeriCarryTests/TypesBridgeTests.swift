import XCTest
@testable import VeriCarry

/// #6 encode-once regression: ParsedToolCall.argumentsJSON changed from a computed property to a
/// cache rendered once at construction. Three things locked — rendered output equals on-demand
/// serialization (wire unchanged), empty args "{}", and Codable keeping id/name/arguments.
final class TypesBridgeTests: XCTestCase {
    func testArgumentsJSONMatchesOnDemandSerialization() {
        let call = ParsedToolCall(
            id: "call_1",
            name: "search",
            arguments: ["query": .string("swift concurrency"), "limit": .number(5)]
        )
        let dict = call.arguments.mapValues { $0.toAny() }
        let expected = String(
            data: try! JSONSerialization.data(withJSONObject: dict),
            encoding: .utf8
        )
        XCTAssertEqual(call.argumentsJSON, expected)
    }

    func testArgumentsJSONEmptyArgumentsRendersEmptyObject() {
        let call = ParsedToolCall(id: "call_2", name: "noop", arguments: [:])
        XCTAssertEqual(call.argumentsJSON, "{}")
    }

    func testArgumentsJSONStableAndRoundTrips() {
        let call = ParsedToolCall(
            id: "call_3",
            name: "write",
            arguments: [
                "text": .string("引号\"与\\反斜杠\n换行"),
                "中文键": .string("值"),
                "count": .number(3),
                "ok": .bool(true),
            ]
        )
        let first = call.argumentsJSON
        XCTAssertEqual(call.argumentsJSON, first)
        let decoded = try! JSONDecoder().decode(
            [String: JSONValue].self, from: first.data(using: .utf8)!)
        XCTAssertEqual(decoded, call.arguments)
    }

    func testCodableContractKeepsThreeFields() throws {
        let call = ParsedToolCall(id: "call_4", name: "run", arguments: ["a": .bool(true)])
        let data = try JSONEncoder().encode(call)
        let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(Set(obj.keys), ["id", "name", "arguments"])

        let back = try JSONDecoder().decode(ParsedToolCall.self, from: data)
        XCTAssertEqual(back, call)
        XCTAssertEqual(back.argumentsJSON, call.argumentsJSON)
    }

    /// Archived data from before argumentsJSON became stored (exactly three fields) must decode —
    /// the decode path derives argumentsJSON and relies on no unknown keys.
    func testDecodesLegacyThreeFieldPayload() throws {
        let legacy = #"{"id":"call_9","name":"echo","arguments":{"q":"v","n":2}}"#
        let call = try JSONDecoder().decode(
            ParsedToolCall.self, from: Data(legacy.utf8))
        XCTAssertEqual(call.id, "call_9")
        XCTAssertEqual(call.name, "echo")
        XCTAssertEqual(call.arguments["q"], .string("v"))
        // Rendered output must round-trip to the original arguments (key order is not contractual)
        let decoded = try JSONDecoder().decode(
            [String: JSONValue].self, from: Data(call.argumentsJSON.utf8))
        XCTAssertEqual(decoded, call.arguments)
    }

    // MARK: - messageText (W1: the single canonical text form of message content)

    /// Core invariant: two wire representations of the same semantics (string / parts array) must
    /// converge to the same bytes. If IS readout, prefill sizing, and KV prefix reconciliation
    /// see different forms, multipart ingress never enters governance (2026-10-28: est=0, IS exit).
    func testMessageTextCollapsesBothWireShapes() {
        let plain = JSONValue.string("你好，世界")
        let multipart = JSONValue.array([
            .object(["type": .string("text"), "text": .string("你好，")]),
            .object(["type": .string("text"), "text": .string("世界")]),
        ])
        XCTAssertEqual(plain.messageText, multipart.messageText)
        XCTAssertEqual(multipart.messageText, "你好，世界")
    }

    func testMessageTextSkipsPartsWithoutTextField() {
        let value = JSONValue.array([
            .object(["type": .string("text"), "text": .string("a")]),
            .object([
                "type": .string("image_url"),
                "image_url": .object(["url": .string("https://example.test/x.png")]),
            ]),
            .object(["type": .string("text"), "text": .string("b")]),
            .string("c"),
        ])
        XCTAssertEqual(value.messageText, "abc")
    }

    func testMessageTextScalarAndEmptyForms() {
        XCTAssertEqual(JSONValue.null.messageText, "")
        XCTAssertEqual(JSONValue.string("").messageText, "")
        XCTAssertEqual(JSONValue.bool(true).messageText, "true")
        XCTAssertEqual(JSONValue.number(5).messageText, String(5.0))
        XCTAssertEqual(
            JSONValue.object(["type": .string("text"), "text": .string("t")]).messageText, "t")
    }

    /// Question identity reads the same text-part set as `messageText`: a client
    /// that spells its text parts `input_text`/`output_text` still has a question.
    func testQuestionTextAcceptsResponsesTextPartSpellings() {
        let responses: JSONValue = .array([
            .object(["type": .string("input_text"), "text": .string("question")]),
            .object(["type": .string("output_text"), "text": .string(" tail")]),
            .object([
                "type": .string("input_image"),
                "image_url": .string("data:AA"),
            ]),
        ])
        XCTAssertEqual(responses.questionText, "question tail")
        XCTAssertEqual(responses.messageText, "question tail")
    }

    /// Both sides of the grouping key share one shape, else one session splits into two IS scopes.
    func testInformationScopeIsRepresentationInvariant() {
        let system: JSONValue = .object([
            "role": .string("system"), "content": .string("你是助手")
        ])
        let userPlain = JSONValue.object([
            "role": .string("user"), "content": .string("你好")
        ])
        let userMultipart = JSONValue.object([
            "role": .string("user"),
            "content": .array([
                .object(["type": .string("text"), "text": .string("你好")])
            ]),
        ])
        let plain = HTTPServer.informationScope(agentId: "a1", messages: [system, userPlain])
        let multipart = HTTPServer.informationScope(agentId: "a1", messages: [system, userMultipart])
        XCTAssertEqual(plain, multipart)
    }
}
