import Foundation
import Network
import XCTest

@testable import VeriCarry

/// LOCALB B3 product parser-boundary tests (product parser gate, step 1).
///
/// The parser must preserve the exact method token and the exact origin-form
/// request target, reject duplicate headers instead of overwriting them, and
/// accept Content-Length framing only. Pure-parser cases exercise the single
/// interpretation point directly; raw-socket cases prove the rejections
/// surface as real HTTP error responses from a real listener.
///
/// These cover the parser gate only. Query-bound signature mismatch, exact
/// body-byte dispatch, and trusted-TLS-context denial belong to the B3 wiring
/// gate and are intentionally NOT claimed here.
final class HTTPRequestBoundaryTests: XCTestCase {

    // MARK: - Helpers

    private func parse(
        _ head: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> HTTPServer.HTTPRequestHeadParser.Head {
        try HTTPServer.HTTPRequestHeadParser.parse(head)
    }

    private func assertBadRequest(
        _ head: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try HTTPServer.HTTPRequestHeadParser.parse(head),
            file: file,
            line: line
        ) { error in
            guard case HTTPServer.HTTPServerError.badRequest = error else {
                return XCTFail(
                    "expected badRequest, got \(error)",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - Method token preserved exactly

    func testCanonicalMethodIsPreservedVerbatim() throws {
        let head = try parse(
            "POST /v1/inference HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\n"
        )
        XCTAssertEqual(head.method, "POST")
    }

    func testLowercaseMethodIsRejectedNotUppercased() {
        assertBadRequest("get /health HTTP/1.1\r\nHost: 127.0.0.1\r\n")
    }

    func testMixedCaseMethodIsRejected() {
        assertBadRequest("Get /health HTTP/1.1\r\nHost: 127.0.0.1\r\n")
        assertBadRequest("gEt /health HTTP/1.1\r\nHost: 127.0.0.1\r\n")
    }

    func testMethodWithIllegalCharactersIsRejected() {
        assertBadRequest("GET;X /health HTTP/1.1\r\nHost: 127.0.0.1\r\n")
        assertBadRequest("GET\\x /health HTTP/1.1\r\nHost: 127.0.0.1\r\n")
    }

    func testOverlongMethodTokenIsRejected() {
        let longMethod = String(repeating: "A", count: 17)
        assertBadRequest(
            "\(longMethod) /health HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        )
    }

    // MARK: - Exact origin-form target preserved

    func testTargetWithQueryIsPreservedExactlyAndPathDerivedOnce() throws {
        let head = try parse(
            "GET /v1/inference?model=alpha&trace=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        )
        XCTAssertEqual(head.requestTarget, "/v1/inference?model=alpha&trace=1")
        XCTAssertEqual(head.path, "/v1/inference")
    }

    func testEmptyQueryIsDistinctFromAbsentQuery() throws {
        let emptyQuery = try parse(
            "GET /v1/inference? HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        )
        XCTAssertEqual(emptyQuery.requestTarget, "/v1/inference?")
        XCTAssertEqual(emptyQuery.path, "/v1/inference")

        let absentQuery = try parse(
            "GET /v1/inference HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        )
        XCTAssertEqual(absentQuery.requestTarget, "/v1/inference")
        XCTAssertEqual(absentQuery.path, "/v1/inference")

        // Same route path, different exact targets: the foundation for
        // query-bound request proofs in the B3 wiring gate.
        XCTAssertNotEqual(emptyQuery.requestTarget, absentQuery.requestTarget)
        XCTAssertEqual(emptyQuery.path, absentQuery.path)
    }

    func testAbsoluteFormTargetIsRejected() {
        assertBadRequest(
            "GET http://127.0.0.1/health HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        )
    }

    func testTargetWithFragmentIsRejected() {
        assertBadRequest("GET /health#frag HTTP/1.1\r\nHost: 127.0.0.1\r\n")
    }

    func testTargetWithControlCharacterIsRejected() {
        assertBadRequest(
            "GET /health?\ttrace=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        )
    }

    func testOversizedTargetIsRejected() {
        let longTarget = "/" + String(repeating: "a", count: 8_192)
        XCTAssertThrowsError(
            try parse(
                "GET \(longTarget) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
            )
        ) { error in
            guard case HTTPServer.HTTPServerError.payloadTooLarge = error
            else {
                return XCTFail("expected payloadTooLarge, got \(error)")
            }
        }
    }

    // MARK: - Duplicate headers rejected, never overwritten

    func testExactCaseDuplicateHeaderIsRejected() {
        assertBadRequest(
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                + "X-Trace: 1\r\nX-Trace: 2\r\n"
        )
    }

    func testCaseVariantDuplicateHeaderIsRejected() {
        assertBadRequest(
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                + "X-Trace: 1\r\nx-trace: 2\r\n"
        )
    }

    func testCaseVariantDuplicateHostIsRejected() {
        // Previously "host: b" silently overwrote "Host: a".
        assertBadRequest(
            "GET /health HTTP/1.1\r\nHost: a.example\r\nhost: b.example\r\n"
        )
    }

    func testConflictingDuplicateContentLengthIsRejected() {
        // Previously the last value (7) silently won.
        assertBadRequest(
            "POST /v1/inference HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                + "Content-Length: 5\r\nContent-Length: 7\r\n"
        )
    }

    func testMalformedHeaderNameIsRejected() {
        assertBadRequest(
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nBad Name: v\r\n"
        )
        assertBadRequest(
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n : v\r\n"
        )
    }

    func testControlCharacterInHeaderValueIsRejected() {
        assertBadRequest(
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                + "X-Trace: a\u{01}b\r\n"
        )
    }

    // MARK: - Body framing: Content-Length only

    func testTransferEncodingIsRejectedEvenWhenEmpty() {
        XCTAssertThrowsError(
            try parse(
                "POST /v1/inference HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                    + "Transfer-Encoding: \r\nContent-Length: 0\r\n"
            )
        ) { error in
            guard case HTTPServer.HTTPServerError.unsupportedTransferEncoding
            = error
            else {
                return XCTFail(
                    "expected unsupportedTransferEncoding, got \(error)"
                )
            }
            XCTAssertEqual(
                (error as? HTTPServer.HTTPServerError)?.statusCode,
                501
            )
        }
    }

    func testTransferEncodingChunkedIsRejected() {
        XCTAssertThrowsError(
            try parse(
                "POST /v1/inference HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                    + "Transfer-Encoding: chunked\r\n"
            )
        )
    }

    func testNonDecimalContentLengthIsRejected() {
        assertBadRequest(
            "POST /v1/inference HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                + "Content-Length: abc\r\n"
        )
        assertBadRequest(
            "POST /v1/inference HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                + "Content-Length: +5\r\n"
        )
        assertBadRequest(
            "POST /v1/inference HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                + "Content-Length: 5x\r\n"
        )
        assertBadRequest(
            "POST /v1/inference HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                + "Content-Length:\r\n"
        )
    }

    func testLeadingZeroContentLengthIsAccepted() throws {
        // RFC 7230 Content-Length is 1*DIGIT; "007" is legal and equals 7.
        // The authoritative length for signing is derived from the actual
        // body bytes, never from this spelling.
        let head = try parse(
            "POST /v1/inference HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                + "Content-Length: 007\r\n"
        )
        XCTAssertEqual(head.contentLength, 7)
    }

    // MARK: - Authority from the single Host

    func testAuthorityComesFromHost() throws {
        let head = try parse(
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1:8443\r\n"
        )
        XCTAssertEqual(head.authority, "127.0.0.1:8443")
    }

    func testHTTP11RequiresHost() {
        assertBadRequest("GET /health HTTP/1.1\r\n")
        assertBadRequest("GET /health HTTP/1.1\r\nHost: \r\n")
    }

    func testHTTP10WithoutHostIsAccepted() throws {
        let head = try parse("GET /health HTTP/1.0\r\n")
        XCTAssertEqual(head.authority, "")
        XCTAssertEqual(head.method, "GET")
        XCTAssertEqual(head.requestTarget, "/health")
    }

    // MARK: - Raw-socket cases (real listener, real responses)

    private func randomPort() -> UInt16 {
        UInt16.random(in: 42000...58000)
    }

    private func makeLegacyLoopbackServer() throws -> (HTTPServer, UInt16) {
        let port = randomPort()
        let server = HTTPServer(
            port: Int(port),
            modelId: "parser-boundary-test",
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                SessionCacheMetadata(
                    storageKey: "test/main",
                    modelId: "parser-boundary-test",
                    savedAt: Date(),
                    history: []
                )
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    remainingLiveBranches: [])
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true }
        )
        // Loopback plaintext compatibility mode is the only listener that
        // serves plaintext; B1 fail-closed behavior is exercised by the
        // LOCALBTransportWiringTests suite, not here.
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        addTeardownBlock { server.stop() }
        return (server, port)
    }

    /// Sends raw request bytes over plaintext TCP and returns the first
    /// chunk of the response (nil if the connection failed before any data).
    private func sendRawHTTP(
        port: UInt16,
        request: String,
        timeout: TimeInterval = 5
    ) -> Data? {
        let client = NWConnection(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        let done = expectation(description: "raw http done")
        var response: Data?
        var fulfilled = false
        let fulfilledLock = NSLock()
        func finish() {
            fulfilledLock.lock()
            let already = fulfilled
            fulfilled = true
            fulfilledLock.unlock()
            if !already { done.fulfill() }
        }
        client.stateUpdateHandler = { state in
            switch state {
            case .ready:
                client.send(
                    content: Data(request.utf8),
                    completion: .contentProcessed { _ in }
                )
                client.receive(
                    minimumIncompleteLength: 1,
                    maximumLength: 64 * 1024
                ) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        response = data
                        finish()
                    } else if isComplete || error != nil {
                        finish()
                    }
                }
            case .failed, .cancelled, .waiting:
                finish()
            default:
                break
            }
        }
        client.start(queue: DispatchQueue.global())
        wait(for: [done], timeout: timeout)
        client.cancel()
        return response
    }

    private func statusLine(of response: Data?) -> String? {
        response.flatMap { String(data: $0, encoding: .utf8) }?
            .components(separatedBy: "\r\n").first
    }

    func testLowercaseMethodRejectedOnTheWire() throws {
        let (_, port) = try makeLegacyLoopbackServer()
        let response = sendRawHTTP(
            port: port,
            request: "get /health HTTP/1.1\r\n"
                + "Host: 127.0.0.1\r\nConnection: close\r\n\r\n"
        )
        let status = try XCTUnwrap(statusLine(of: response))
        XCTAssertTrue(status.contains(" 400 "), "got: \(status)")
    }

    func testCaseVariantDuplicateHostRejectedOnTheWire() throws {
        let (_, port) = try makeLegacyLoopbackServer()
        let response = sendRawHTTP(
            port: port,
            request: "GET /health HTTP/1.1\r\n"
                + "Host: 127.0.0.1\r\nhost: evil.example\r\n"
                + "Connection: close\r\n\r\n"
        )
        let status = try XCTUnwrap(statusLine(of: response))
        XCTAssertTrue(status.contains(" 400 "), "got: \(status)")
    }

    func testTransferEncodingRejectedOnTheWire() throws {
        let (_, port) = try makeLegacyLoopbackServer()
        let response = sendRawHTTP(
            port: port,
            request: "POST /v1/chat/completions HTTP/1.1\r\n"
                + "Host: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n"
                + "Connection: close\r\n\r\n"
        )
        let status = try XCTUnwrap(statusLine(of: response))
        XCTAssertTrue(status.contains(" 501 "), "got: \(status)")
    }

    func testRouteStillServesPathWithQueryOnTheWire() throws {
        let (_, port) = try makeLegacyLoopbackServer()
        let response = sendRawHTTP(
            port: port,
            request: "GET /health?trace=1 HTTP/1.1\r\n"
                + "Host: 127.0.0.1\r\nConnection: close\r\n\r\n"
        )
        let status = try XCTUnwrap(statusLine(of: response))
        XCTAssertTrue(status.contains(" 200 "), "got: \(status)")
    }

    // MARK: - Field-name whitespace before the colon (RFC 9112 §5.1)

    /// Whitespace between a header field name and the colon MUST be
    /// rejected. The raw name is validated as a token before case
    /// normalization — illegal whitespace is never trimmed into acceptance.
    func testWhitespaceBeforeHeaderColonIsRejected() throws {
        assertBadRequest(
            "GET /health HTTP/1.1\r\n"
                + "Host : 127.0.0.1\r\nConnection: close\r\n\r\n"
        )
        assertBadRequest(
            "POST /v1/chat/completions HTTP/1.1\r\n"
                + "Host: 127.0.0.1\r\nContent-Length : 2\r\n"
                + "Connection: close\r\n\r\n{}"
        )
        assertBadRequest(
            "GET /health HTTP/1.1\r\n"
                + "Host\t: 127.0.0.1\r\nConnection: close\r\n\r\n"
        )
        // Sanity: the exact same heads WITHOUT the pre-colon whitespace
        // still parse, so the rejection is attributable to the whitespace.
        let head = try parse(
            "GET /health HTTP/1.1\r\n"
                + "Host: 127.0.0.1\r\nConnection: close\r\n\r\n"
        )
        XCTAssertEqual(head.headers["host"], "127.0.0.1")
    }

    func testWhitespaceBeforeHeaderColonRejectedOnTheWire() throws {
        let (_, port) = try makeLegacyLoopbackServer()
        let response = sendRawHTTP(
            port: port,
            request: "GET /health HTTP/1.1\r\n"
                + "Host : 127.0.0.1\r\nConnection: close\r\n\r\n"
        )
        let status = try XCTUnwrap(statusLine(of: response))
        XCTAssertTrue(status.contains(" 400 "), "got: \(status)")
    }

    // MARK: - Request-line whitespace (RFC 9112 §3)

    /// The request line is exactly `method SP request-target SP
    /// HTTP-version`. Leading, trailing, doubled, or tab separators are
    /// non-canonical and rejected — never collapsed.
    func testRequestLineWithNonCanonicalWhitespaceIsRejected() throws {
        assertBadRequest("GET  /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        assertBadRequest(" GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        assertBadRequest("GET /health HTTP/1.1 \r\nHost: 127.0.0.1\r\n\r\n")
        assertBadRequest("GET\t/health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        assertBadRequest("GET /health\tHTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        // Sanity: the canonical single-space form still parses.
        let head = try parse(
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        )
        XCTAssertEqual(head.method, "GET")
        XCTAssertEqual(head.requestTarget, "/health")
    }

    func testDoubledSpaceRequestLineRejectedOnTheWire() throws {
        let (_, port) = try makeLegacyLoopbackServer()
        let response = sendRawHTTP(
            port: port,
            request: "GET  /health HTTP/1.1\r\n"
                + "Host: 127.0.0.1\r\nConnection: close\r\n\r\n"
        )
        let status = try XCTUnwrap(statusLine(of: response))
        XCTAssertTrue(status.contains(" 400 "), "got: \(status)")
    }

    // MARK: - Header cap vs. body bytes in the read buffer
    //
    // `readRequest` bounds the HEAD, not the read buffer: the cap applies to
    // the bytes before the CRLFCRLF delimiter, the bytes behind it are body
    // and are bounded by Content-Length / maxBodyBytes. These cases pin the
    // read boundaries exactly, which a real socket cannot (the transport
    // decides how reads coalesce).

    /// Hands back a fixed script of chunks, one per `receive`, then reports a
    /// closed peer. Chunk sizes stay within the caller's `maximum`, so the
    /// script is a legal transport, only a deterministic one.
    private final class ScriptedWireConnection: WireConnection, @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [Data]
        private var sentChunks: [Data] = []

        init(chunks: [Data]) {
            self.chunks = chunks
        }

        var isLoopbackPeer: Bool { true }

        var sent: [Data] {
            lock.lock()
            defer { lock.unlock() }
            return sentChunks
        }

        func setWireStateUpdateHandler(
            _ handler: (@Sendable (WireConnectionState) -> Void)?
        ) {
            handler?(.ready)
        }

        func start(queue: DispatchQueue) {}

        func cancel() {
            lock.lock()
            chunks = []
            lock.unlock()
        }

        func send(
            _ data: Data,
            isComplete: Bool,
            completion: @escaping @Sendable (Error?) -> Void
        ) {
            lock.lock()
            sentChunks.append(data)
            lock.unlock()
            completion(nil)
        }

        func receive(
            minimum: Int,
            maximum: Int,
            completion: @escaping @Sendable (Data?, Bool, Error?) -> Void
        ) {
            lock.lock()
            let next: Data? = chunks.isEmpty ? nil : chunks.removeFirst()
            // A caller may ask for less than the scripted chunk holds; the
            // remainder stays queued so no byte is ever dropped.
            if let next, next.count > maximum {
                chunks.insert(next.dropFirst(maximum), at: 0)
            }
            lock.unlock()
            if let next {
                completion(next.prefix(maximum), false, nil)
            } else {
                completion(nil, true, nil)
            }
        }
    }

    /// A head whose text is exactly `totalBytes` bytes, carrying
    /// `Content-Length: bodyBytes` and only filler headers otherwise. Every
    /// line stays under `maxHeaderLineBytes` and the header count under
    /// `maxHeaderCount`.
    private func headText(exactly totalBytes: Int, bodyBytes: Int) -> String {
        var lines = [
            "POST /v1/inference HTTP/1.1",
            "Host: 127.0.0.1",
            "Content-Length: \(bodyBytes)"
        ]
        // Joined with CRLF between lines: the first line has no separator in
        // front of it, every later line costs one.
        var total = lines[0].utf8.count
        for line in lines.dropFirst() { total += 2 + line.utf8.count }
        var index = 0
        while total + 1_100 < totalBytes {
            index += 1
            let line = "X-Pad-\(index): " + String(repeating: "p", count: 1_000)
            lines.append(line)
            total += 2 + line.utf8.count
        }
        let valueBytes = totalBytes - total - "X-Last: ".utf8.count - 2
        lines.append("X-Last: " + String(repeating: "q", count: valueBytes))
        return lines.joined(separator: "\r\n")
    }

    /// Splits the bytes the way the transport does: no chunk larger than
    /// `HTTPServer.receiveChunkSize`.
    private func scriptedChunks(for bytes: Data) -> [Data] {
        var chunks: [Data] = []
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let end = min(offset + HTTPServer.receiveChunkSize, bytes.endIndex)
            chunks.append(bytes[offset..<end])
            offset = end
        }
        return chunks
    }

    private func bodyBytes(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 & 0x5F) })
    }

    /// The head is legal on its own (`maxHeaderBytes - 2` bytes), but the
    /// delimiter that ends it cannot fit under the cap: the last chunk carries
    /// the head's tail, the delimiter and part of the body, so the read
    /// buffer passes `maxHeaderBytes` while the head never did. Bounding the
    /// buffer instead of the delimiter position rejected this legal request
    /// with 413.
    func testHeadWhoseDelimiterStraddlesTheCapIsAccepted() async throws {
        let (server, _) = try makeLegacyLoopbackServer()
        let body = bodyBytes(128)
        let head = headText(
            exactly: HTTPServer.maxHeaderBytes - 2, bodyBytes: body.count)
        XCTAssertEqual(head.utf8.count, HTTPServer.maxHeaderBytes - 2)
        var raw = Data(head.utf8)
        raw.append(Data("\r\n\r\n".utf8))
        raw.append(body)
        XCTAssertGreaterThan(raw.count, HTTPServer.maxHeaderBytes)

        let connection = ScriptedWireConnection(
            chunks: scriptedChunks(for: raw))
        let request = try await server.readRequest(from: connection)

        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/v1/inference")
        XCTAssertEqual(request.body, body, "body bytes must survive the head cap")
    }

    /// A head of exactly `maxHeaderBytes` bytes is still within the cap (the
    /// cap bounds the head text, not the delimiter): accepted.
    func testHeadAtExactlyTheCapIsAccepted() async throws {
        let (server, _) = try makeLegacyLoopbackServer()
        let head = headText(exactly: HTTPServer.maxHeaderBytes, bodyBytes: 0)
        XCTAssertEqual(head.utf8.count, HTTPServer.maxHeaderBytes)
        let raw = Data(head.utf8) + Data("\r\n\r\n".utf8)

        let connection = ScriptedWireConnection(
            chunks: scriptedChunks(for: raw))
        let request = try await server.readRequest(from: connection)

        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.body.count, 0)
    }

    /// One byte past the cap with no delimiter in sight is still 413 — the
    /// fix moved the boundary, it did not remove it.
    func testHeadWithoutDelimiterPastTheCapIsRejected() async throws {
        let (server, _) = try makeLegacyLoopbackServer()
        let raw = Data(
            String(repeating: "a", count: HTTPServer.maxHeaderBytes + 1).utf8)
        let connection = ScriptedWireConnection(
            chunks: scriptedChunks(for: raw))

        do {
            _ = try await server.readRequest(from: connection)
            XCTFail("expected payloadTooLarge")
        } catch let error as HTTPServer.HTTPServerError {
            guard case .payloadTooLarge = error else {
                return XCTFail("expected payloadTooLarge, got \(error)")
            }
        }
    }

    /// A body larger than the header cap that arrives in the same read as the
    /// delimiter is bounded by Content-Length, not by the header cap.
    func testLargeBodyInTheSameReadAsTheHeadIsAccepted() async throws {
        let (server, _) = try makeLegacyLoopbackServer()
        let body = bodyBytes(HTTPServer.maxHeaderBytes + 4_096)
        let head = headText(exactly: 512, bodyBytes: body.count)
        XCTAssertEqual(head.utf8.count, 512)
        var raw = Data(head.utf8)
        raw.append(Data("\r\n\r\n".utf8))
        raw.append(body)
        XCTAssertGreaterThan(raw.count, HTTPServer.maxHeaderBytes)

        let connection = ScriptedWireConnection(
            chunks: scriptedChunks(for: raw))
        let request = try await server.readRequest(from: connection)

        XCTAssertEqual(request.body.count, body.count)
        XCTAssertEqual(request.body, body)
    }

    // MARK: - Structured error body with a kind but no reason code

    /// `ContinuationTerminal.settleWithoutAnchor` carries a kind with
    /// `reasonCode: nil`; the body must still be a valid JSON object with an
    /// explicit `null`, not a boxed Optional that some Foundations refuse.
    func testErrorBodyWithKindAndNilReasonCodeEncodes() throws {
        let (server, _) = try makeLegacyLoopbackServer()
        let body = server.errorBody(
            message: "continuation_settle requires previous_es_state_id",
            status: 400,
            errorKind: "SETTLEMENT_WITHOUT_ANCHOR",
            reasonCode: nil
        )
        let data = try JSONSerialization.data(withJSONObject: body)
        let decoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        let error = try XCTUnwrap(decoded["error"] as? [String: Any])
        XCTAssertEqual(
            error["error_kind"] as? String, "SETTLEMENT_WITHOUT_ANCHOR")
        XCTAssertTrue(
            error["reason_code"] is NSNull,
            "reason_code must be an explicit JSON null")
        XCTAssertTrue(error["param"] is NSNull)
        XCTAssertTrue(error["code"] is NSNull)
        XCTAssertEqual(error["type"] as? String, "invalid_request_error")

        // With a reason code the same slot is the plain string.
        let withCode = server.errorBody(
            message: "m", status: 400,
            errorKind: "INPUT_ADMISSION_REFUSED", reasonCode: "is_refusal")
        let withCodeError = try XCTUnwrap(
            withCode["error"] as? [String: Any])
        XCTAssertEqual(withCodeError["reason_code"] as? String, "is_refusal")

        // Legacy shape (no kind) keeps both keys absent.
        let legacy = server.errorBody(message: "m", status: 500)
        let legacyError = try XCTUnwrap(legacy["error"] as? [String: Any])
        XCTAssertNil(legacyError["error_kind"])
        XCTAssertNil(legacyError["reason_code"])
    }

    // MARK: - Response head is byte-stable

    /// One response must serialize to the same bytes every time: the head is
    /// built from a dictionary, whose iteration order is seeded per process.
    func testSerializeHeadIsByteStableAndKeySorted() {
        let headers = [
            "Content-Type": "text/event-stream",
            "Cache-Control": "no-cache",
            "X-Trace": "abc",
            "Access-Control-Allow-Origin": "*",
            "X-Keep-Alive": "timeout=5",
            "X-Request-Id": "r-1",
            "Transfer-Encoding-Alias": "identity"
        ]
        let first = HTTPServer.serializeHead(
            status: 200, reason: "OK", headers: headers, close: false)
        for _ in 0..<16 {
            XCTAssertEqual(
                HTTPServer.serializeHead(
                    status: 200, reason: "OK", headers: headers, close: false),
                first)
        }
        let keys = first.components(separatedBy: "\r\n").dropFirst()
            .compactMap { line -> String? in
                guard !line.isEmpty, let colon = line.firstIndex(of: ":")
                else { return nil }
                return String(line[..<colon])
            }
        XCTAssertEqual(keys, headers.keys.sorted())
        XCTAssertTrue(first.hasSuffix("\r\n\r\n"))

        let closed = HTTPServer.serializeHead(
            status: 400, reason: "Bad Request",
            headers: ["X-B": "2", "X-A": "1"], close: true)
        XCTAssertEqual(
            closed,
            "HTTP/1.1 400 Bad Request\r\nX-A: 1\r\nX-B: 2\r\n"
                + "Connection: close\r\n\r\n")
    }

    // MARK: - SSE heartbeat gate

    /// The stream gate is what the tick's send block and the terminal frame both
    /// take: a tick that already passed the silence check must not put a heartbeat
    /// behind the terminal frame (the Responses heartbeat takes its
    /// `sequence_number` at send time, and a chat/completions chunk behind `[DONE]`
    /// is a frame the client has stopped reading).
    func testSSEHeartbeatStopsAtTheStreamGate() async throws {
        let connection = ScriptedWireConnection(chunks: [])
        let context = HTTPServer.ConnectionContext(connection: connection)
        XCTAssertTrue(context.markGenerationStarted())
        let server = HTTPServer(
            port: 59_991,
            modelId: "sse-heartbeat-gate-test",
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, target in
                SessionCacheMetadata(
                    storageKey: "t/\(target)", modelId: "sse-heartbeat-gate-test",
                    savedAt: Date(), history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    remainingLiveBranches: [])
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true })
        let gate = SSEStreamGate()
        let sent = Locked(0)
        let heartbeat = server.startSSEHeartbeat(
            for: context,
            interval: 0.05,
            gate: gate,
            makeEvent: {
                sent.mutate { $0 += 1 }
                return Data("data: {\"type\":\"probe\"}\n\n".utf8)
            })
        defer {
            heartbeat.cancel()
            connection.cancel()
        }

        let landed = await CancelPathWait.until(timeout: 3) { sent.value > 0 }
        XCTAssertTrue(landed, "an active stream's heartbeat must still fire")

        // The terminal frame closes the gate; from then on a tick sends nothing,
        // including one that was already past its silence check.
        gate.end()
        let before = sent.value
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(
            sent.value, before, "a heartbeat tick must not send once the gate is closed")

        // Closed is final, and the gate reports it: the heartbeat's own send path
        // is the only thing that can be admitted, and it is refused.
        var ran = false
        XCTAssertFalse(
            gate.enqueueHeartbeat { ran = true },
            "a closed gate must refuse a tick")
        XCTAssertFalse(ran, "a refused tick must not run its send")
    }
}
