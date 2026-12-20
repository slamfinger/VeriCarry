import Foundation
import Network
import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

// MARK: - Stub engine

/// A loopback HTTP server that answers one request with a llama.cpp shaped
/// body. Only the engine is a stand-in; every other link is production code.
final class GGUFEngineStub: @unchecked Sendable {
    enum Behavior {
        /// SSE payload lines, then `[DONE]`, then end of body.
        case sse([String])
        /// One SSE payload line, then the connection stays open (for cancel).
        case sseStall(first: String)
        /// HTTP error status with a JSON body.
        case status(Int, String)
    }

    private let listener: NWListener
    private let behavior: Behavior
    private(set) var port: UInt16 = 0

    private let lock = NSLock()
    private var _requestBody: String?
    private var _sentFirstChunk = false
    private var _enginePosts = 0

    var requestBody: String? {
        lock.lock()
        defer { lock.unlock() }
        return _requestBody
    }

    /// POSTs that reached the engine socket. Generation is the only thing
    /// this client POSTs, so "zero engine work" is counted here rather than
    /// inferred from a response field.
    var enginePosts: Int {
        lock.lock()
        defer { lock.unlock() }
        return _enginePosts
    }

    var sentFirstChunk: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _sentFirstChunk
    }

    private init(listener: NWListener, behavior: Behavior) {
        self.listener = listener
        self.behavior = behavior
    }

    /// Binds the kernel-assigned loopback port instead of a picked one. Asking
    /// for a port and closing the probe socket leaves a window in which the
    /// kernel can hand that same port to an outgoing connection; a listener
    /// created without an explicit port is bound by the kernel itself, so
    /// there is nothing to race. `listener.port` reports the port it holds.
    static func start(_ behavior: Behavior) throws -> GGUFEngineStub {
        let listener = try NWListener(using: .tcp)
        let stub = GGUFEngineStub(listener: listener, behavior: behavior)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            stub.serve(connection)
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success,
            case .ready = listener.state,
            let assigned = listener.port
        else {
            listener.cancel()
            throw NSError(
                domain: "GGUFEngineStub", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "stub engine did not become ready"])
        }
        stub.port = assigned.rawValue
        return stub
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        var buffer = Data()
        var responded = false

        func respondIfComplete() {
            guard !responded,
                let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8))
            else { return }
            let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
            // CRLF is one grapheme in Swift, so `split(separator: "\n")` would
            // not split these lines at all.
            let contentLength = head
                .components(separatedBy: "\r\n")
                .compactMap { line -> Int? in
                    let trimmed = line
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    guard trimmed.hasPrefix("content-length:") else { return nil }
                    return Int(
                        trimmed.dropFirst("content-length:".count)
                            .trimmingCharacters(in: .whitespaces))
                }
                .first ?? 0
            guard buffer.count - headerEnd.upperBound >= contentLength else { return }
            responded = true
            lock.lock()
            let body = String(decoding: buffer[headerEnd.upperBound...], as: UTF8.self)
            if !body.isEmpty { _requestBody = body }
            if head.hasPrefix("POST ") { _enginePosts += 1 }
            lock.unlock()
            respond(on: connection)
        }

        func receiveMore() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
                data, _, isComplete, error in
                if let data { buffer.append(data) }
                respondIfComplete()
                if isComplete || error != nil { return }
                receiveMore()
            }
        }
        receiveMore()
    }

    private func respond(on connection: NWConnection) {
        switch behavior {
        case let .status(code, body):
            let bytes = Data(body.utf8)
            var head = "HTTP/1.1 \(code) Error\r\nContent-Type: application/json\r\n"
            head += "Content-Length: \(bytes.count)\r\nConnection: close\r\n\r\n"
            connection.send(
                content: Data(head.utf8) + bytes,
                completion: .contentProcessed { _ in connection.cancel() })

        case let .sse(payloads):
            let lines = payloads.map { "data: \($0)\n\n" }.joined()
                + "data: [DONE]\n\n"
            var head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
            head += "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            connection.send(
                content: Self.chunked(head: head, body: lines, endOfBody: true),
                completion: .contentProcessed { _ in connection.cancel() })

        case let .sseStall(first):
            var head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
            head += "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            let body = "data: \(first)\n\n"
            connection.send(
                content: Self.chunked(head: head, body: body),
                completion: .contentProcessed { _ in
                    self.lock.lock()
                    self._sentFirstChunk = true
                    self.lock.unlock()
                })
            // The body never terminates, mirroring a long cold prefill.
        }
    }

    private static func chunked(head: String, body: String, endOfBody: Bool = false) -> Data {
        var data = Data(head.utf8)
        let payload = Data(body.utf8)
        data.append(Data("\(String(payload.count, radix: 16))\r\n".utf8))
        data.append(payload)
        data.append(Data("\r\n".utf8))
        if endOfBody {
            data.append(Data("0\r\n\r\n".utf8))
        }
        return data
    }
}

// MARK: - Helpers shared by both suites

enum GGUFRestFixture {
    /// Matches the production `ManagedGGUFRuntime.freeLoopbackPort()` contract:
    /// the kernel confirms the port is bindable before the listener takes it.
    ///
    /// The draw stays below the macOS ephemeral range (49152+), matching
    /// `LOCALBTestSupport.randomPort`: an outgoing connection cannot be handed
    /// a candidate as its source port between this probe and the listener's
    /// own bind (CI run 50647503257 lost exactly that race on 51835). The
    /// window is narrowed, not closed — callers still wait for listener
    /// readiness and redraw on a bind failure.
    static func freePort() throws -> UInt16 {
        for _ in 0..<20 {
            let candidate = UInt16.random(in: 42000...49151)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { break }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = candidate.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            close(fd)
            if bound == 0 { return candidate }
        }
        throw NSError(
            domain: "GGUFRestFixture", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "could not reserve a local port"])
    }

    // A loaded CI runner can take longer than 5 s to bring the listener up
    // (observed once in 20 local iterations, #506). The bound stays finite:
    // a listener that never accepts still fails the case.
    static func waitUntilListening(port: Int, timeout: TimeInterval = 15) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if probeOnce(port: port) { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw NSError(
            domain: "GGUFRestFixture", code: 2,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "HTTPServer never accepted on 127.0.0.1:\(port)"
            ])
    }

    private static func probeOnce(port: Int) -> Bool {
        // A raw `connect()`: the kernel assigns a fresh ephemeral source port
        // and a port with no listener refuses immediately on loopback.
        // `NWConnection` was measured binding one explicit local port
        // (127.0.0.1:56550) on every retry after an earlier socket in the
        // process had held it, so each attempt failed with
        // `connectx ... [48: Address already in use]` even though the listener
        // was up (build 47 isolated run, 2026-12-20 01:02:16–31, port 52057,
        // `HTTPServer never accepted` after the 15 s timeout).
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(truncatingIfNeeded: port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}

// MARK: - 1) The engine client on its own

/// The single translation point between llama.cpp's SSE wire and the protocol
/// contract. These tests pin the mapping the settlement gate depends on:
/// text assembly, usage, tool-call fragments, termination reason and cancel.
final class GGUFEngineClientTests: XCTestCase {

    private var identityRoot: URL!

    override func setUpWithError() throws {
        identityRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "GGUFIdentityLedger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: identityRoot, withIntermediateDirectories: true)
        GGUFModelIdentity.blobLedgerURLOverride =
            identityRoot.appendingPathComponent("model-content-digests.json")
    }

    override func tearDown() {
        GGUFModelIdentity.blobLedgerURLOverride = nil
        if let identityRoot { try? FileManager.default.removeItem(at: identityRoot) }
        super.tearDown()
    }

    private func makeClient(port: UInt16, model: String = "stub-gguf-model") -> GGUFEngineClient {
        GGUFEngineClient(
            endpoint: .init(
                baseURL: URL(string: "http://127.0.0.1:\(port)")!, model: model))
    }

    private func hostMessage(_ text: String) -> [JSONValue] {
        [JSONValue.any(["role": "user", "content": text])]
    }

    func testClientAssemblesSSEUsageAndCompletion() async throws {
        let stub = try GGUFEngineStub.start(
            .sse([
                #"{"choices":[{"delta":{"content":"节点"},"finish_reason":null}]}"#,
                #"{"choices":[{"delta":{"content":"工期 42 天"},"finish_reason":"stop"}]}"#,
                #"{"choices":[],"usage":{"prompt_tokens":21,"completion_tokens":7,"prompt_tokens_details":{"cached_tokens":5}}}"#,
            ]))
        defer { stub.stop() }
        let client = makeClient(port: stub.port)

        let lock = NSLock()
        var chunks: [String] = []
        let result = try await client.generate(
            requestId: "assemble-\(UUID().uuidString)",
            messages: hostMessage("关键线路 节点工期"),
            tools: nil,
            config: ModelConfig(),
            onChunk: { chunk in
                lock.lock()
                chunks.append(chunk)
                lock.unlock()
            },
            onToolCall: { _ in },
            onReasoning: { _ in })

        XCTAssertEqual(result.text, "节点工期 42 天")
        XCTAssertEqual(result.completion, .complete)
        lock.lock()
        let received = chunks
        lock.unlock()
        XCTAssertEqual(received, ["节点", "工期 42 天"])
        let usage = try XCTUnwrap(result.usage, "usage must survive the SSE mapping")
        XCTAssertEqual(usage.promptTokens, 21)
        XCTAssertEqual(usage.generationTokens, 7)
        XCTAssertEqual(usage.cachedPromptTokens, 5)
        XCTAssertEqual(try XCTUnwrap(usage.cacheEfficiency), 5.0 / 21.0, accuracy: 1e-9)
        XCTAssertNotNil(usage.ttftSeconds)
        XCTAssertGreaterThan(try XCTUnwrap(usage.tokensPerSecond), 0)

        // The engine must be asked for the part of the wire this mapping reads.
        let body = try XCTUnwrap(stub.requestBody)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "stub-gguf-model")
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual(json["cache_prompt"] as? Bool, true)
        XCTAssertEqual(
            (json["stream_options"] as? [String: Any])?["include_usage"] as? Bool, true)
    }

    func testClientKeepsReasoningOffTheAnswerChannel() async throws {
        let stub = try GGUFEngineStub.start(
            .sse([
                #"{"choices":[{"delta":{"reasoning_content":"先核对约束。"},"finish_reason":null}]}"#,
                #"{"choices":[{"delta":{"reasoning_content":"再给出结论。"},"finish_reason":null}]}"#,
                #"{"choices":[{"delta":{"content":"答案。"},"finish_reason":"stop"}]}"#,
                #"{"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":6}}"#,
            ]))
        defer { stub.stop() }
        let client = makeClient(port: stub.port)

        let lock = NSLock()
        var content: [String] = []
        var reasoning: [String] = []
        let result = try await client.generate(
            requestId: "reasoning-\(UUID().uuidString)",
            messages: hostMessage("解释一下"),
            tools: nil,
            config: ModelConfig(),
            onChunk: { chunk in
                lock.lock()
                content.append(chunk)
                lock.unlock()
            },
            onToolCall: { _ in },
            onReasoning: { text in
                lock.lock()
                reasoning.append(text)
                lock.unlock()
            })

        lock.lock()
        let receivedContent = content
        let receivedReasoning = reasoning
        lock.unlock()
        XCTAssertEqual(receivedContent, ["答案。"], "reasoning must never ride content")
        XCTAssertEqual(
            receivedReasoning, ["先核对约束。", "再给出结论。"],
            "the engine's own reasoning is forwarded in order on its own channel")
        XCTAssertEqual(result.text, "答案。")
        XCTAssertEqual(result.completion, .complete)
    }

    func testClientAccumulatesFragmentedToolCalls() async throws {
        let stub = try GGUFEngineStub.start(
            .sse([
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_abc","type":"function","function":{"name":"get_weather","arguments":""}}]},"finish_reason":null}]}"#,
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"city\":"}}]},"finish_reason":null}]}"#,
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"Paris\"}"}}]},"finish_reason":null}]}"#,
                #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
                #"{"choices":[],"usage":{"prompt_tokens":9,"completion_tokens":5}}"#,
            ]))
        defer { stub.stop() }
        let client = makeClient(port: stub.port)

        let lock = NSLock()
        var calls: [ParsedToolCall] = []
        let result = try await client.generate(
            requestId: "tools-\(UUID().uuidString)",
            messages: hostMessage("what is the weather"),
            tools: [JSONValue.any([
                "type": "function",
                "function": [
                    "name": "get_weather",
                    "parameters": ["type": "object", "properties": [String: Any]()],
                ],
            ])],
            config: ModelConfig(),
            onChunk: { _ in },
            onToolCall: { call in
                lock.lock()
                calls.append(call)
                lock.unlock()
            },
            onReasoning: { _ in })

        XCTAssertEqual(result.text, "")
        XCTAssertEqual(
            result.completion, .complete,
            "a tool_calls ending is a normal ending; settlement is blocked on the tool-call ground")
        lock.lock()
        let received = calls
        lock.unlock()
        let call = try XCTUnwrap(received.first)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(call.id, "call_abc")
        XCTAssertEqual(call.name, "get_weather")
        XCTAssertEqual(call.arguments["city"]?.string, "Paris")
    }

    func testClientMapsLengthToCapped() async throws {
        let stub = try GGUFEngineStub.start(
            .sse([
                #"{"choices":[{"delta":{"content":"TRUNC"},"finish_reason":"length"}]}"#,
                #"{"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":1}}"#,
            ]))
        defer { stub.stop() }
        let client = makeClient(port: stub.port)
        let result = try await client.generate(
            requestId: "capped-\(UUID().uuidString)",
            messages: hostMessage("long answer"),
            tools: nil,
            config: ModelConfig(),
            onChunk: { _ in },
            onToolCall: { _ in },
            onReasoning: { _ in })
        XCTAssertEqual(result.completion, .capped)
        XCTAssertEqual(result.text, "TRUNC")
    }

    func testClientSurfacesEngineHTTPErrorAsTypedFailure() async throws {
        let stub = try GGUFEngineStub.start(
            .status(503, #"{"error":"model loading"}"#))
        defer { stub.stop() }
        let client = makeClient(port: stub.port)

        do {
            _ = try await client.generate(
                requestId: "error-\(UUID().uuidString)",
                messages: hostMessage("hello"),
                tools: nil,
                config: ModelConfig(),
                onChunk: { _ in },
                onToolCall: { _ in },
            onReasoning: { _ in })
            XCTFail("an engine HTTP failure must not become a generation result")
        } catch let failure as GGUFEngineClient.Failure {
            guard case let .upstream(status, body) = failure else {
                return XCTFail("unexpected failure shape: \(failure)")
            }
            XCTAssertEqual(status, 503)
            XCTAssertTrue(body.contains("model loading"))
        }
    }

    func testClientCancellationStopsTheStream() async throws {
        let stub = try GGUFEngineStub.start(
            .sseStall(first: #"{"choices":[{"delta":{"content":"partial"},"finish_reason":null}]}"#))
        defer { stub.stop() }
        let client = makeClient(port: stub.port)
        let requestID = "cancel-\(UUID().uuidString)"

        let task = Task {
            try await client.generate(
                requestId: requestID,
                messages: hostMessage("cancel me"),
                tools: nil,
                config: ModelConfig(),
                onChunk: { _ in },
                onToolCall: { _ in },
            onReasoning: { _ in })
        }

        let deadline = Date().addingTimeInterval(5)
        while !stub.sentFirstChunk, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(stub.sentFirstChunk, "the engine never started streaming")

        client.cancel(requestId: requestID)
        let cancelledAt = Date()
        do {
            _ = try await task.value
            XCTFail("a cancelled generation must not return a result")
        } catch is CancellationError {
            // expected
        }
        XCTAssertLessThan(
            Date().timeIntervalSince(cancelledAt), 3,
            "cancellation must not wait for the engine to finish")
    }

    /// A checkpoint's tokenizer identity is the digest of its bytes. The HF hub
    /// names blobs by their own SHA-256, and that name is accepted only inside
    /// the hub layout it describes — a bare 64-hex filename proves nothing.
    func testGGUFTokenizerIdentityIsTheContentDigestNotTheFilename() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GGUFIdentity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hub = root.appendingPathComponent("hub", isDirectory: true)
        let blobs = hub.appendingPathComponent(
            "models--org--demo/blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let bytes = Data("gguf-blob-through-the-hub".utf8)
        let blobName = SettlementAuthority.payloadDigest(bytes)
        try bytes.write(to: blobs.appendingPathComponent(blobName))
        let addressed = ProducerIdentity.tokenizerIdentity(
            fromPath: blobs.appendingPathComponent(blobName).path)
        XCTAssertEqual(addressed.count, 1)
        XCTAssertEqual(addressed.first?["file"] as? String, blobName)
        XCTAssertEqual(
            addressed.first?["sha256"] as? String, blobName,
            "inside models--*/blobs/, the filename IS the SHA-256")
        XCTAssertEqual(addressed.first?["size"] as? Int64, Int64(bytes.count))

        // A local checkpoint: the digest comes from the bytes, not from the name.
        let plain = root.appendingPathComponent("model.gguf")
        let localBytes = Data(repeating: 0xCD, count: 7)
        try localBytes.write(to: plain)
        let local = ProducerIdentity.tokenizerIdentity(fromPath: plain.path)
        XCTAssertEqual(local.count, 1)
        XCTAssertEqual(local.first?["file"] as? String, "model.gguf")
        XCTAssertEqual(local.first?["size"] as? Int64, 7)
        XCTAssertEqual(
            local.first?["sha256"] as? String,
            SettlementAuthority.payloadDigest(localBytes),
            "the digest is the checkpoint's content, never the filename")

        // A 64-hex name outside the hub layout is not a content address.
        let fakeName = String(repeating: "a", count: 64)
        let fake = root.appendingPathComponent(fakeName)
        try localBytes.write(to: fake)
        let notTrusted = ProducerIdentity.tokenizerIdentity(fromPath: fake.path)
        XCTAssertEqual(
            notTrusted.first?["sha256"] as? String,
            SettlementAuthority.payloadDigest(localBytes),
            "an ordinary file cannot claim a digest by naming itself like one")
    }

    func testEnginePortAllocationRetriesWhenEphemeralPortIsReserved() throws {
        let reserved: Set<Int> = [8000, 8001]
        var candidates = [8001, 8000, 43210]
        let enginePort = try XCTUnwrap(
            ManagedGGUFRuntime.freeLoopbackPort(excluding: reserved) {
                candidates.isEmpty ? nil : candidates.removeFirst()
            })
        XCTAssertEqual(enginePort, 43210)
        XCTAssertTrue(candidates.isEmpty)
    }

    func testEnginePortAllocationUsesKernelPortWhenItIsNotReserved() throws {
        let enginePort = try XCTUnwrap(
            ManagedGGUFRuntime.freeLoopbackPort(excluding: [8000, 8001]))
        XCTAssertGreaterThan(enginePort, 0)
        XCTAssertLessThanOrEqual(enginePort, 65535)
        XCTAssertFalse([8000, 8001].contains(enginePort))
    }

    func testManagedLaunchArgsPinTheEngineToLoopback() {
        let args = ManagedGGUFRuntime.pinningLoopbackHost([
            "--model", "/tmp/model.gguf", "--port", "43210",
            "--host", "0.0.0.0", "--parallel", "2",
        ])
        let hostIndex = args.firstIndex(of: "--host")!
        XCTAssertEqual(
            args[hostIndex + 1], "127.0.0.1",
            "LAN mode publishes through the product listener; the internal engine has no auth")
        XCTAssertEqual(args[args.firstIndex(of: "--port")! + 1], "43210")
    }
}

// MARK: - 2) The managed entry end to end

/// GGUF turns through the product entry: the same HTTPServer, the same
/// HTTPServerChat preparation/settlement path and the same store as an MLX
/// turn. Runs only with the three isolated roots injected; otherwise XCTSkip.
final class GGUFManagedEntryHTTPTests: XCTestCase {

    private var isolationRoot: URL!
    private var modelPath: String!

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["VERICARRY_HOME"], !home.isEmpty, home.hasPrefix("/"),
            let graphStore = env["VERICARRY_STATE_GRAPH_STORE"], !graphStore.isEmpty,
            let cache = env["VERICARRY_CACHE_ROOT"], !cache.isEmpty
        else {
            throw XCTSkip(
                "isolated roots not injected: run through tools/make_isolated_xctestrun.py "
                + "so no real user state is touched")
        }
        isolationRoot = URL(
            fileURLWithPath: (home as NSString).standardizingPath, isDirectory: true)
        XCTAssertTrue(
            ManagedPaths.databaseURL.path.hasPrefix(isolationRoot.path),
            "authoritative store resolves outside the isolation root")
        try DigestSchedulerTestGuard.install()

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GGUFManagedEntry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"model_type":"gguf-managed-entry-stand-in"}"#.utf8)
            .write(to: dir.appendingPathComponent("tokenizer.adapter.json"))
        modelPath = dir.path
    }

    override func tearDown() async throws {
        try await DigestSchedulerTestGuard.tearDown()
        if let modelPath { try? FileManager.default.removeItem(atPath: modelPath) }
        try await super.tearDown()
    }

    // MARK: Fixture

    /// The production wiring of `ManagedGGUFRuntime.start`, with the engine
    /// process replaced by the SSE stub. Everything above the client is real.
    @MainActor
    private func withManagedEntry(
        _ behavior: GGUFEngineStub.Behavior,
        modelPathOverride: String? = nil,
        run: (Int, GGUFEngineStub, GGUFEngineClient) async throws -> Void
    ) async throws {
        // Default: fixture dir with only tokenizer.adapter.json; identity shape matches existing
        // cases verbatim; only the consumption arm needs a selectable identity, via override.
        let effectiveModelPath: String = modelPathOverride ?? modelPath
        let stub = try GGUFEngineStub.start(behavior)
        let client = GGUFEngineClient(
            endpoint: .init(
                baseURL: URL(string: "http://127.0.0.1:\(stub.port)")!,
                model: "stub-gguf-model"))
        let identity = ProducerIdentity.identity(fromPath: effectiveModelPath)
        // `freePort()` confirms a port is bindable and releases it; the listener
        // binds later, so another socket can claim the port in that window
        // (CI run 50647503257: NWError 48 Address already in use on
        // 127.0.0.1:51835, then the 15 s readiness wait expired). Waiting for
        // the listener state surfaces a bind failure immediately, so a lost
        // race redraws a port instead of failing the case.
        var started: (server: HTTPServer, port: Int)?
        var lastStartupError: Error?
        for _ in 0..<4 {
            let port = Int(try GGUFRestFixture.freePort())
            let server = HTTPServer(
                port: port,
                modelId: "gguf-managed-entry-test",
                bonjourEnabled: false,
                generateHandler: { requestId, _, _, _, messages, tools, config, onChunk, onToolCall, onReasoning in
                    try await client.generate(
                        requestId: requestId,
                        messages: messages,
                        tools: tools,
                        config: config,
                        onChunk: onChunk,
                        onToolCall: onToolCall,
                        onReasoning: onReasoning)
                },
                forkBranchHandler: { _, _, _, _ in
                    throw RuntError.generationFailed("GGUF 后端不提供分支快照")
                },
                deleteBranchHandler: { _, _, _, _ in
                    BranchDeletionOutcome(
                        deletedBranch: "", hadLiveSession: false,
                        remainingLiveBranches: [])
                },
                listBranchesHandler: { _, _ in [] },
                checkHealthHandler: { true },
                cancelGenerationHandler: { requestId in
                    client.cancel(requestId: requestId)
                },
                // Wiring identical to `ManagedGGUFRuntime.start`: the carrier-neutral single
                // consumption authority. With nil here, the same opt-in is answered
                // `.consumptionAuthorityUnavailable`, which from outside looks like a llama.cpp
                // backend property — exactly the shape visible in CI before R-16.
                settlementConsumption: makeSettleConsumeHandler(),
                informationTurnProducer: {
                    InformationTurnProducer(modelIdentity: identity.model, identity: identity)
                },
                requestAdmission: RequestAdmissionScheduler(limit: 4)
            )
            server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
            do {
                try await server.startAndWaitUntilReady(timeout: .seconds(5))
                started = (server, port)
                break
            } catch {
                lastStartupError = error
                server.stop()
            }
        }
        guard let started else {
            stub.stop()
            throw lastStartupError ?? NSError(
                domain: "GGUFRestFixture", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "HTTPServer never became ready after 4 port draws"])
        }
        defer {
            started.server.stop()
            stub.stop()
        }
        try await run(started.port, stub, client)
    }

    private func sendChatRaw(
        to port: Int,
        session: String,
        query: String,
        stream: Bool = false,
        maxTokens: Int? = nil
    ) async throws -> (status: Int, data: Data) {
        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        var payload: [String: Any] = [
            "model": "gguf-managed-entry-test",
            "session_id": session,
            "messages": [["role": "user", "content": query]],
        ]
        if stream { payload["stream"] = true }
        if let maxTokens { payload["max_tokens"] = maxTokens }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, data)
    }

    private func sendChat(
        to port: Int, session: String, query: String
    ) async throws -> (status: Int, body: [String: Any]) {
        let (status, data) = try await sendChatRaw(
            to: port, session: session, query: query)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return (status, json)
    }

    /// The replay is served only when the first turn's settlement is already
    /// durable. The two requests go back to back, and on a loaded runner the
    /// second request's read can land before that commit is visible (CI runs
    /// 48572826044 / 48704315508: `answer_reuse` nil and the engine answered
    /// again). Poll the rows the reuse gate reads instead of trusting wall
    /// clock ordering. A healthy local run sees them on the first probe.
    private func waitUntilAnswerIsReusable(
        session: String, query: String, timeout: TimeInterval = 5
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let db = try ESISDatabase(
                url: ManagedPaths.databaseURL, createIfNeeded: false)
            defer { db.close() }
            if let answered = try db.answeredDemand(sessionID: session, query: query),
               let receipt = try db.settlementReceipt(answered.answerSettlementID),
               receipt.validity == "valid",
               let object = try? JSONSerialization.jsonObject(with: receipt.payload)
                   as? [String: Any],
               let content = object["content"] as? String,
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("\(session): the first answer never became reusable")
    }

    private func assistantMessage(_ body: [String: Any]) -> [String: Any]? {
        (body["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
    }

    private func assistantContent(_ body: [String: Any]) -> String? {
        assistantMessage(body)?["content"] as? String
    }

    /// The turn's answer becomes retrievable through its digest, and the digest
    /// runs AFTER the response bytes reach the client (the handler holds the
    /// permit until it finishes). A dispatch returning does not mean the warm
    /// write landed, so poll the claim instead of racing it — CI failed exactly
    /// here at `testGGUFReasoningRidesItsOwnFieldAndIsNeverSettled`
    /// (run 48214511862).
    @MainActor
    private func waitUntilRetrievable(
        _ loop: InformationLoop, _ demand: InformationLoop.Demand,
        timeout: TimeInterval = 5,
        _ predicate: ([InformationLoop.Item]) -> Bool
    ) async throws -> [InformationLoop.Item] {
        let deadline = Date().addingTimeInterval(timeout)
        var hits: [InformationLoop.Item] = []
        while Date() < deadline {
            hits = try loop.resolve(demand).hits
            if predicate(hits) { return hits }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("timed out waiting for the turn to become retrievable")
        return hits
    }

    /// Parsed `delta` objects of a chat SSE body, in wire order.
    private func streamDeltas(_ data: Data) -> [[String: Any]] {
        String(decoding: data, as: UTF8.self)
            .components(separatedBy: "\n")
            .compactMap { line -> [String: Any]? in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("data:") else { return nil }
                let payload = trimmed.dropFirst("data:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard payload != "[DONE]" else { return nil }
                guard let json = try? JSONSerialization.jsonObject(
                    with: Data(payload.utf8)) as? [String: Any]
                else { return nil }
                return ((json["choices"] as? [[String: Any]])?.first?["delta"])
                    as? [String: Any]
            }
    }

    // MARK: Tests

    /// A complete GGUF turn is recorded, settled and retrievable — the same
    /// three states an in-process turn reaches. This is the whole point of
    /// fronting the engine with the product entry.
    @MainActor
    func testGGUFTurnIsRecordedSettledAndRetrievable() async throws {
        let session = "gguf-managed-\(UUID().uuidString)"
        let query = "关键线路 节点工期"
        let answer = "节点工期 42 天"
        let stream: [String] = [
            #"{"choices":[{"delta":{"content":"节点"},"finish_reason":null}]}"#,
            #"{"choices":[{"delta":{"content":"工期 42 天"},"finish_reason":"stop"}]}"#,
            #"{"choices":[],"usage":{"prompt_tokens":21,"completion_tokens":7,"prompt_tokens_details":{"cached_tokens":5}}}"#,
        ]
        try await withManagedEntry(.sse(stream)) { port, stub, _ in
            let outcome = try await sendChat(to: port, session: session, query: query)
            XCTAssertEqual(outcome.status, 200)
            let choices = outcome.body["choices"] as? [[String: Any]]
            XCTAssertEqual(choices?.first?["finish_reason"] as? String, "stop")
            XCTAssertEqual(assistantContent(outcome.body), answer)
            XCTAssertNil(
                assistantMessage(outcome.body)?["reasoning_content"],
                "a turn the engine did not reason through carries no reasoning field")
            let vericarry = try XCTUnwrap(outcome.body["vericarry"] as? [String: Any])
            let generation = try XCTUnwrap(vericarry["generation"] as? [String: Any])
            XCTAssertEqual(generation["applied"] as? Bool, true)
            XCTAssertNil(vericarry["completion"], "a finished turn carries no incomplete block")

            XCTAssertNotNil(stub.requestBody)
        }

        let db = try ESISDatabase(url: ManagedPaths.databaseURL)
        let messages = try db.listChatMessages(sessionID: session)
        XCTAssertEqual(messages.map(\.role), ["user", "assistant"])
        XCTAssertEqual(messages.last?.content, answer)

        let answered = try XCTUnwrap(
            db.answeredDemand(sessionID: session, query: query),
            "a complete GGUF turn settles its demand")
        XCTAssertEqual(
            try db.settlementReceipt(answered.answerSettlementID)?.validity, "valid")
        XCTAssertNotNil(try db.currentChatStateID(sessionID: session))

        let loop = InformationLoop(database: db)
        // Scoped to this session's own chat rows: the claim is that the answer is
        // retrievable, not that it outranks every other settled turn in the shared
        // test database — the corpus grows with each test that now settles.
        let resolution = try loop.resolve(
            .init(
                sessionID: session, query: query,
                includeRoots: false, includeChat: true,
                chatSessionIDs: [session], limit: 200))
        XCTAssertTrue(
            resolution.hits.contains { $0.itemID.hasPrefix("chat:\(session)/") },
            "the settled GGUF answer becomes retrievable history")
    }

    /// A truncated GGUF answer is served and recorded but never settled: the
    /// termination signal travels engine → client → protocol layer.
    @MainActor
    func testTruncatedGGUFTurnIsRecordedButNotSettled() async throws {
        let session = "gguf-managed-capped-\(UUID().uuidString)"
        let query = "需要很长的回答"
        let stream: [String] = [
            #"{"choices":[{"delta":{"content":"TRUNCATED-MID-SENTENCE"},"finish_reason":"length"}]}"#,
            #"{"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":2}}"#,
        ]
        try await withManagedEntry(.sse(stream)) { port, _, _ in
            let outcome = try await sendChat(to: port, session: session, query: query)
            XCTAssertEqual(outcome.status, 200)
            let choices = outcome.body["choices"] as? [[String: Any]]
            XCTAssertEqual(choices?.first?["finish_reason"] as? String, "length")
            XCTAssertEqual(assistantContent(outcome.body), "TRUNCATED-MID-SENTENCE")
            let vericarry = outcome.body["vericarry"] as? [String: Any]
            XCTAssertEqual(vericarry?["completion"] as? String, "capped")
            XCTAssertEqual(vericarry?["settlement_written"] as? Bool, false)
        }

        let db = try ESISDatabase(url: ManagedPaths.databaseURL)
        let messages = try db.listChatMessages(sessionID: session)
        XCTAssertEqual(
            messages.last?.content, "TRUNCATED-MID-SENTENCE",
            "the partial text is kept for audit")
        XCTAssertNil(
            try db.answeredDemand(sessionID: session, query: query),
            "a capped GGUF turn must not become knowledge")
        XCTAssertNil(try db.currentChatStateID(sessionID: session))
    }

    /// A second identical question is served by the settlement, with zero
    /// engine calls — the reuse contract also holds for GGUF.
    @MainActor
    func testSettledGGUFTurnIsReusedWithoutEngineCall() async throws {
        let session = "gguf-managed-reuse-\(UUID().uuidString)"
        let query = "关键线路 节点工期"
        let stream: [String] = [
            #"{"choices":[{"delta":{"content":"节点工期 42 天"},"finish_reason":"stop"}]}"#,
            #"{"choices":[],"usage":{"prompt_tokens":21,"completion_tokens":7}}"#,
        ]
        try await withManagedEntry(.sse(stream)) { port, stub, _ in
            let first = try await sendChat(to: port, session: session, query: query)
            XCTAssertEqual(first.status, 200)
            XCTAssertEqual(assistantContent(first.body), "节点工期 42 天")
            XCTAssertNotNil(stub.requestBody, "the first turn must reach the engine")

            // The commit is visible to the reuse gate only after the settle
            // lands; a request sent straight away can miss it under load.
            try await self.waitUntilAnswerIsReusable(session: session, query: query)
            let second = try await sendChat(to: port, session: session, query: query)
            XCTAssertEqual(second.status, 200)
            XCTAssertEqual(assistantContent(second.body), "节点工期 42 天")
            let vericarry = second.body["vericarry"] as? [String: Any]
            XCTAssertEqual(vericarry?["answer_reuse"] as? Bool, true)
            XCTAssertEqual(vericarry?["model_calls"] as? Int, 0)
        }
    }

    // MARK: - #148 reasoning exposure

    /// Reasoning is served on its own field, and only there: the answer keeps
    /// its previous shape, and nothing derived from reasoning reaches the
    /// conversation ledger, the settlement or the retrieval index.
    @MainActor
    func testGGUFReasoningRidesItsOwnFieldAndIsNeverSettled() async throws {
        let session = "gguf-managed-reasoning-\(UUID().uuidString)"
        let query = "为什么 reasoning 不进入结算"
        let reasoningText = "先核对隔离边界，再决定字段归属。"
        let answer = "因为结算只承认答案内容。"
        let stream: [String] = [
            #"{"choices":[{"delta":{"reasoning_content":"先核对隔离边界，"}}]}"#,
            #"{"choices":[{"delta":{"reasoning_content":"再决定字段归属。"}}]}"#,
            #"{"choices":[{"delta":{"content":"因为结算只承认答案内容。"},"finish_reason":"stop"}]}"#,
            #"{"choices":[],"usage":{"prompt_tokens":8,"completion_tokens":9}}"#,
        ]
        try await withManagedEntry(.sse(stream)) { port, _, _ in
            let outcome = try await sendChat(to: port, session: session, query: query)
            XCTAssertEqual(outcome.status, 200)
            let message = try XCTUnwrap(assistantMessage(outcome.body))
            XCTAssertEqual(message["content"] as? String, answer)
            XCTAssertEqual(
                message["reasoning_content"] as? String, reasoningText,
                "the engine's reasoning is exposed verbatim on its own field")
            let vericarry = try XCTUnwrap(outcome.body["vericarry"] as? [String: Any])
            let generation = try XCTUnwrap(vericarry["generation"] as? [String: Any])
            XCTAssertEqual(generation["applied"] as? Bool, true)
            XCTAssertNil(vericarry["completion"])
        }

        let db = try ESISDatabase(url: ManagedPaths.databaseURL)
        let messages = try db.listChatMessages(sessionID: session)
        XCTAssertEqual(messages.map(\.role), ["user", "assistant"])
        XCTAssertEqual(
            messages.last?.content, answer,
            "the ledger stores the answer, never the reasoning")
        XCTAssertFalse(
            messages.contains { $0.content.contains(reasoningText) },
            "reasoning text must not reach the conversation ledger")

        let answered = try XCTUnwrap(
            db.answeredDemand(sessionID: session, query: query),
            "a complete answer still settles; only the reasoning is withheld")
        XCTAssertEqual(
            try db.settlementReceipt(answered.answerSettlementID)?.validity, "valid")

        let loop = InformationLoop(database: db)
        // Same scope as above: the claim is that the answer stays retrievable, not
        // that it outranks every other settled turn in the shared test database.
        let hits = try await waitUntilRetrievable(
            loop,
            .init(
                sessionID: session, query: query,
                includeRoots: false, includeChat: true,
                chatSessionIDs: [session], limit: 200)
        ) { $0.map(\.lineText).joined(separator: "\n").contains(answer) }
        let retrieved = hits.map(\.lineText).joined(separator: "\n")
        XCTAssertTrue(retrieved.contains(answer), "the answer stays retrievable")
        XCTAssertFalse(
            retrieved.contains(reasoningText),
            "reasoning must not enter the retrieval index")
    }

    /// Streaming carries reasoning as its own delta field, interleaved in wire
    /// order and disjoint from every `content` delta.
    @MainActor
    func testGGUFStreamingReasoningIsAnIndependentDeltaField() async throws {
        let session = "gguf-managed-reasoning-stream-\(UUID().uuidString)"
        let query = "流式下 reasoning 走哪里"
        let reasoningText = "先想一步。再想一步。"
        let answer = "走独立的 delta 字段。"
        let stream: [String] = [
            #"{"choices":[{"delta":{"reasoning_content":"先想一步。"},"finish_reason":null}]}"#,
            #"{"choices":[{"delta":{"reasoning_content":"再想一步。"},"finish_reason":null}]}"#,
            #"{"choices":[{"delta":{"content":"走独立的 delta 字段。"},"finish_reason":"stop"}]}"#,
            #"{"choices":[],"usage":{"prompt_tokens":6,"completion_tokens":8}}"#,
        ]
        try await withManagedEntry(.sse(stream)) { port, _, _ in
            let (status, data) = try await sendChatRaw(
                to: port, session: session, query: query, stream: true)
            XCTAssertEqual(status, 200)
            let deltas = streamDeltas(data)
            let reasoning = deltas.compactMap { $0["reasoning_content"] as? String }
                .joined()
            let content = deltas.compactMap { $0["content"] as? String }.joined()
            XCTAssertEqual(reasoning, reasoningText)
            XCTAssertEqual(content, answer)
            for delta in deltas where delta["reasoning_content"] != nil {
                XCTAssertNil(
                    delta["content"],
                    "a reasoning delta must not also carry answer text")
            }
            XCTAssertTrue(
                String(decoding: data, as: UTF8.self).contains("data: [DONE]"))
        }
    }

    /// The retention bound is independent of the answer: past 64K characters
    /// the stream keeps a prefix, marks the field truncated, and leaves the
    /// answer and its termination verdict untouched.
    @MainActor
    func testGGUFReasoningOverflowIsTruncatedAndMarked() async throws {
        let session = "gguf-managed-reasoning-cap-\(UUID().uuidString)"
        let query = "很长的思考"
        let reasoning = String(repeating: "想", count: 70_000)
        let answer = "简短答案。"
        let reasoningLine = try XCTUnwrap(String(
            data: JSONSerialization.data(withJSONObject: [
                "choices": [["delta": ["reasoning_content": reasoning]]],
            ]),
            encoding: .utf8))
        let answerLine = #"{"choices":[{"delta":{"content":"简短答案。"},"finish_reason":"stop"}]}"#
        try await withManagedEntry(.sse([reasoningLine, answerLine])) { port, _, _ in
            let outcome = try await sendChat(to: port, session: session, query: query)
            XCTAssertEqual(outcome.status, 200)
            let message = try XCTUnwrap(assistantMessage(outcome.body))
            XCTAssertEqual(message["content"] as? String, answer)
            XCTAssertEqual(
                (message["reasoning_content"] as? String)?.count,
                HTTPServer.maxReasoningChars,
                "only the declared bound is retained")
            let vericarry = try XCTUnwrap(outcome.body["vericarry"] as? [String: Any])
            let marker = try XCTUnwrap(vericarry["reasoning"] as? [String: Any])
            XCTAssertEqual(marker["truncated"] as? Bool, true)
            XCTAssertEqual(
                marker["limit_chars"] as? Int, HTTPServer.maxReasoningChars)
            XCTAssertEqual(
                ((outcome.body["choices"] as? [[String: Any]])?.first)?["finish_reason"]
                    as? String,
                "stop",
                "the answer's own verdict is not rewritten by reasoning retention")
        }
    }

    /// A reused answer is stored without its reasoning, so the replay must not
    /// invent a field for it.
    @MainActor
    func testReusedAnswerDoesNotFabricateReasoning() async throws {
        let session = "gguf-managed-reasoning-reuse-\(UUID().uuidString)"
        let query = "复用的时候还带 reasoning 吗"
        let stream: [String] = [
            #"{"choices":[{"delta":{"reasoning_content":"这是一次性的推理。"}}]}"#,
            #"{"choices":[{"delta":{"content":"不带。"},"finish_reason":"stop"}]}"#,
            #"{"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":3}}"#,
        ]
        try await withManagedEntry(.sse(stream)) { port, _, _ in
            let first = try await sendChat(to: port, session: session, query: query)
            XCTAssertEqual(first.status, 200)
            XCTAssertEqual(
                assistantMessage(first.body)?["reasoning_content"] as? String,
                "这是一次性的推理。")

            try await self.waitUntilAnswerIsReusable(session: session, query: query)
            let second = try await sendChat(to: port, session: session, query: query)
            XCTAssertEqual(second.status, 200)
            XCTAssertEqual(assistantContent(second.body), "不带。")
            let vericarry = try XCTUnwrap(second.body["vericarry"] as? [String: Any])
            XCTAssertEqual(vericarry["answer_reuse"] as? Bool, true)
            XCTAssertNil(
                assistantMessage(second.body)?["reasoning_content"],
                "the replay has no engine reasoning and must not fabricate one")
        }
    }

    // MARK: - Zero-call settlement consumption at the GGUF entry

    /// Stage one consumable settled unit in the authoritative store.
    ///
    /// The reuse contract is declared HERE, by the test. That is a faithful
    /// picture of today's product, not a shortcut: `declareSettlementReuseContract`
    /// has no non-test caller, so nothing in a production turn path declares a
    /// settlement reusable. This arm therefore proves the GGUF entry SERVES a
    /// declared contract with zero engine work — it does not claim an ordinary
    /// chat turn is consumable on its own.
    @MainActor
    private func stageConsumableSource(
        value: String, query: String, rootID: String, rootURL: URL, modelPath: String
    ) throws -> String {
        let store = ExecutionStateGraphStore()
        let db = try XCTUnwrap(store.esis)
        let producer = ProducerIdentity.identity(fromPath: modelPath)
        _ = try db.settleWorkRootContents(rootID: rootID, rootURL: rootURL)
        let settled = try SettlementAuthority.authorize(
            generatedText: value,
            contractJSON: InformationLoop.chatResultContractJSON,
            verifiedBindings: [:])
        let stateID = "es-gguf-source-" + UUID().uuidString.lowercased()
        try db.recordExecutionState(
            id: stateID, parentID: nil, modelIdentity: producer.model,
            position: 1, continuationID: UUID().uuidString,
            anchor: settled.payloadDigest, lifecycle: "active", createdAt: Date())
        let settlementID = try db.recordNativeSettlement(settled, stateID: stateID)
        try db.recordIdentityBindings(settlementID: settlementID, identity: producer)
        _ = try db.declareSettlementReuseContract(
            settlementID: settlementID,
            contractID: SettlementConsumption.Contract.contractID,
            demandClass: SettlementConsumption.Contract.demandClass,
            contractVersion: SettlementConsumption.Contract.version,
            query: query,
            rootIDs: [rootID])
        return settlementID
    }

    private func postResponses(
        to port: Int, body: [String: Any]
    ) async throws -> (status: Int, body: [String: Any], raw: Data) {
        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)/v1/responses")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, json, data)
    }

    private func responsesOutputText(_ body: [String: Any]) -> String? {
        guard let output = body["output"] as? [[String: Any]],
            let content = output.first?["content"] as? [[String: Any]]
        else { return nil }
        return content.first?["text"] as? String
    }

    /// An explicit `settlement_consumption` opt-in on the GGUF product entry
    /// returns the settled value with ZERO engine work. The engine is the stub,
    /// so the zero is counted at the engine's own socket.
    @MainActor
    func testGGUFZeroCallSettlementConsumptionServesSettledValue() async throws {
        let modelDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "GGUFConsumptionModel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: modelDir, withIntermediateDirectories: true)
        try Data(#"{"model_type":"gguf-consumption-stand-in"}"#.utf8)
            .write(to: modelDir.appendingPathComponent("tokenizer.adapter.json"))
        // Consumer identity is no dummy: for a hub-unnamable directory, `ProducerIdentity` falls
        // back to the weight file digest. With no weight file it is `.absent`, so the request hits
        // `missing_field` first, never reaching the contract decision this case checks.
        try Data("weights:gguf-consumption-stand-in".utf8)
            .write(to: modelDir.appendingPathComponent("weights.safetensors"))
        defer { try? FileManager.default.removeItem(at: modelDir) }

        let workRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "GGUFConsumptionRoot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: workRoot, withIntermediateDirectories: true)
        try Data("alpha beta gamma".utf8)
            .write(to: workRoot.appendingPathComponent("notes.md"))
        defer { try? FileManager.default.removeItem(at: workRoot) }
        let rootID = "gguf-work-" + UUID().uuidString.lowercased()

        let value = "CONSUMED-GGUF-4201"
        let query = "alpha facts"
        let source = try stageConsumableSource(
            value: value, query: query, rootID: rootID,
            rootURL: workRoot, modelPath: modelDir.path)

        var served: (status: Int, body: [String: Any], raw: Data)?
        var enginePosts = -1
        try await withManagedEntry(
            .sse([]), modelPathOverride: modelDir.path
        ) { port, stub, _ in
            served = try await postResponses(
                to: port,
                body: [
                    "model": "gguf-managed-entry-test",
                    "input": "consume",
                    "settlement_consumption": [
                        "source_settlement_id": source,
                        "contract": [
                            "id": SettlementConsumption.Contract.contractID,
                            "demand_class": SettlementConsumption.Contract.demandClass,
                            "version": SettlementConsumption.Contract.version,
                            "extract": SettlementConsumption.Contract.defaultExtractField,
                        ],
                        "query": query,
                        "root_ids": [rootID],
                    ],
                ])
            enginePosts = stub.enginePosts
        }

        let o = try XCTUnwrap(served)
        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(enginePosts, 0, "consumption must never reach the engine")

        let payload = try XCTUnwrap(o.body["settlement_consumption"] as? [String: Any])
        XCTAssertEqual(payload["outcome"] as? String, "consumed")
        XCTAssertEqual(payload["model_calls"] as? Int, 0)
        XCTAssertEqual(payload["source_settlement_id"] as? String, source)
        XCTAssertEqual(payload["derived_settlement"] as? Bool, true)
        XCTAssertEqual(
            o.body["store"] as? Bool, false,
            "a consumed unit is not stored as generated response history")
        XCTAssertEqual(responsesOutputText(o.body), value, "the served text is the settled value")
        let consumerSettlement = try XCTUnwrap(payload["consumer_settlement_id"] as? String)
        XCTAssertNotEqual(payload["consumer_es_state_id"] as? String, consumerSettlement)

        // A consumed unit names no engine and no representation: no producer
        // claim, no consumer claim, no `kv.*`.
        let db = try ESISDatabase(url: ManagedPaths.databaseURL)
        let bindings = try db.settlementBindings(settlementID: consumerSettlement)
        XCTAssertTrue(bindings.isEmpty)
    }
}
