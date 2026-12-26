import Foundation
import XCTest

@testable import VeriCarry

/// A chat-wire upstream is relayed, not translated: the client's own request is
/// the base and the response bytes are forwarded unchanged. These tests pin the
/// response side; `CloudOutboundTests` pin the request write-back.
final class ChatPassthroughTests: XCTestCase {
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

    func testRelayReadsChatEventsAndForwardsBytesVerbatim() async throws {
        let body = """
            data:{"id":"c1","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}

            data:{"id":"c1","choices":[{"index":0,"delta":{"content":"he"},"finish_reason":null}]}

            data:{"id":"c1","choices":[{"index":0,"delta":{"content":"llo"},"finish_reason":null}]}

            data:{"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"bash","arguments":"{\\"cmd\\":"}}]},"finish_reason":null}]}

            data:{"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"pwd\\"}"}}]},"finish_reason":null}]}

            data:{"id":"c1","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

            data:[DONE]

            """
        PassthroughStubURLProtocol.responder = { _ in (200, Data(body.utf8)) }

        let forwarded = Locked(Data())
        let deltas = Locked<[String]>([])
        var seen: ParsedToolCall?
        let summary = try await ResponsesPassthrough.relay(
            request: URLRequest(url: URL(string: "https://example.test/v1/chat/completions")!),
            session: session,
            dialect: .chat,
            forward: { chunk in forwarded.mutate { $0.append(chunk) } },
            onTextDelta: { delta in deltas.mutate { $0.append(delta) } },
            onToolCall: { seen = $0 })

        XCTAssertEqual(summary.text, "hello")
        XCTAssertTrue(summary.finished)
        XCTAssertEqual(summary.toolCalls.count, 1)
        XCTAssertEqual(seen?.id, "call_1")
        XCTAssertEqual(seen?.name, "bash")
        XCTAssertEqual(seen?.arguments["cmd"], .string("pwd"))
        XCTAssertEqual(String(decoding: forwarded.value, as: UTF8.self), body)
        XCTAssertEqual(deltas.value, ["he", "llo"])
    }

    func testRelayWithoutDoneOrFinishStaysUnfinished() async throws {
        let body = """
            data:{"id":"c2","choices":[{"index":0,"delta":{"content":"half"},"finish_reason":null}]}

            """
        PassthroughStubURLProtocol.responder = { _ in (200, Data(body.utf8)) }
        let summary = try await ResponsesPassthrough.relay(
            request: URLRequest(url: URL(string: "https://example.test/v1/chat/completions")!),
            session: session,
            dialect: .chat,
            forward: { _ in })
        XCTAssertEqual(summary.text, "half")
        XCTAssertFalse(summary.finished)
    }

    func testNonStreamingChatBodySummary() {
        let data = Data("""
            {"id":"c3","choices":[{"index":0,"finish_reason":"tool_calls",
              "message":{"role":"assistant","content":"ok",
                "tool_calls":[{"id":"call_9","type":"function",
                  "function":{"name":"grep","arguments":"{\\"q\\":\\"x\\"}"}}]}}]}
            """.utf8)
        let summary = ResponsesPassthrough.summarizeChatBody(data)
        XCTAssertEqual(summary.text, "ok")
        XCTAssertTrue(summary.finished)
        XCTAssertEqual(summary.toolCalls.first?.name, "grep")
        XCTAssertEqual(summary.toolCalls.first?.arguments["q"], .string("x"))
    }

    /// The forwarded body carries the provider's own model name, not the client's
    /// `cloud:` route id (the route is ours; the upstream would refuse it).
    func testPassthroughBodyCarriesTheProviderModel() throws {
        let profile = CloudAPIProfile(
            name: "bailian",
            baseURL: "https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
            model: "deepseek-v4.1-flash-1017",
            wire: .responses)
        let request = try HTTPServer.passthroughRequest(
            json: ["model": "cloud:deepseek-v4.1-flash-1017", "input": "hi"],
            profile: profile, apiKey: "key")
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["model"] as? String, "deepseek-v4.1-flash-1017")
        XCTAssertEqual(object["input"] as? String, "hi", "every other field is the client's")
    }
}
