import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import VeriCarryInferenceHost
import VeriCarryPlatformSockets
@testable import VeriCarryHTTPServer

/// The GGUF client's in-flight table is keyed per call, not by the client's
/// request id: two concurrent calls may carry the same id, and `cancelAll()`
/// must see (and hand back) both instead of only the last one registered.
final class GGUFEngineClientCancelTests: XCTestCase {
    private func reservePort() throws -> Int {
        let reservation = try PlatformSockets.listen(port: 0)
        guard let port = PlatformSockets.port(of: reservation) else {
            PlatformSockets.close(reservation)
            throw XCTSkip("could not reserve a local port")
        }
        PlatformSockets.close(reservation)
        return Int(port)
    }

    func testCancelAllCoversConcurrentCallsSharingOneRequestId() async throws {
        let port = try reservePort()
        let holdOpen = OneShotGate()
        let server = HTTPServer(
            port: port,
            modelId: "gguf-cancel-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, onChunk, _, _ in
                onChunk("hello")
                await holdOpen.wait()
                return GenerationResult(text: "hello", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage in this test")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage in this test")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true })
        server.listenerBackend = .socket
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        defer {
            holdOpen.finish()
            server.stop()
        }

        let client = GGUFEngineClient(
            endpoint: .init(
                baseURL: URL(string: "http://127.0.0.1:\(port)")!, model: "local"))
        let config = ModelConfig()
        let messages: [JSONValue] = [
            .object(["role": .string("user"), "content": .string("hi \(UUID().uuidString)")])
        ]
        func call() -> Task<GenerationResult, Error> {
            Task {
                try await client.generate(
                    requestId: "same-request-id",
                    messages: messages,
                    tools: nil,
                    config: config,
                    onChunk: { _ in },
                    onToolCall: { _ in },
                    onReasoning: { _ in })
            }
        }
        let first = call()
        let second = call()

        let deadline = Date().addingTimeInterval(5)
        while client.activeRequestCount < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(
            client.activeRequestCount, 2,
            "two concurrent calls sharing one request id must both stay in flight")
        XCTAssertEqual(client.cancelAll().count, 2)
        XCTAssertEqual(client.activeRequestCount, 0)

        holdOpen.finish()
        for task in [first, second] {
            do {
                _ = try await task.value
                XCTFail("a cancelled generation must not report a result")
            } catch {
                // CancellationError, or the transport's own cancellation error.
            }
        }
    }

    /// `cancelAll()` cancels the in-flight generations only; it must leave the
    /// session usable so the client can still serve the next request. Session
    /// invalidation belongs to `shutdown()`, the runtime's unload path.
    func testCancelAllLeavesTheSessionUsableForTheNextCall() async throws {
        let port = try reservePort()
        let server = HTTPServer(
            port: port,
            modelId: "gguf-cancel-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, onChunk, _, _ in
                onChunk("ok")
                return GenerationResult(text: "ok", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage in this test")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage in this test")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true })
        server.listenerBackend = .socket
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        defer { server.stop() }

        let client = GGUFEngineClient(
            endpoint: .init(
                baseURL: URL(string: "http://127.0.0.1:\(port)")!, model: "local"))
        func call() async throws -> GenerationResult {
            try await client.generate(
                requestId: "next-request-id",
                messages: [
                    .object([
                        "role": .string("user"),
                        "content": .string("hi \(UUID().uuidString)"),
                    ])
                ],
                tools: nil,
                config: ModelConfig(),
                onChunk: { _ in },
                onToolCall: { _ in },
                onReasoning: { _ in })
        }

        let first = try await call()
        XCTAssertEqual(first.text, "ok")
        XCTAssertEqual(
            client.cancelAll().count, 0, "nothing was in flight to cancel")

        let second = try await call()
        XCTAssertEqual(
            second.text, "ok",
            "cancelAll() must not invalidate the session the next call needs")
    }
}

/// One-shot completion signal a stub handler can wait on and the test can fire.
private final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let waiting = waiters
        waiters = []
        lock.unlock()
        for waiter in waiting {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }
}
