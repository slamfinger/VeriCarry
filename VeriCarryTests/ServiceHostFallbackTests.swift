import XCTest
import Network
@testable import VeriCarry

/// Gap measured 2026-11-10: after llama.cpp fails to start (`llama.cpp exited abnormally (Exit Code: 6)`
/// → `startup failed: service start timed out`) there is no listener on port 8000 — `/mcp` disappears
/// entirely until the app restarts.
///
/// The cause is not "the model did not start": `internalStart` calls `stop()` on the information
/// space host on entry (the model wants that port), and the failure path never puts it back.
/// With no model, `/mcp` and IS read/write should stay available — as `stopModelService()` does.
final class ServiceHostFallbackTests: XCTestCase {

    /// Covers "the first failing leg hit" (path missing). The engine-start catch leg uses the
    /// same fallback, but making the engine fail really needs a runnable engine or a broken model —
    /// for the regular suite; that leg's evidence is the 15:28 field log, not this test.
    @MainActor
    func testFailedModelStartLeavesTheInformationSpaceHostServing() async throws {
        let service = Service.shared
        let port = Int(try GGUFRestFixture.freePort())
        service.configureLocalNode(port: port)
        addTeardownBlock { @MainActor in await service.stop() }

        await service.startInformationSpaceService()
        XCTAssertEqual(
            service.hostMode, .informationSpace,
            "precondition: the information-space host owns the port")
        try GGUFRestFixture.waitUntilListening(port: port)

        await service.start(path: "/tmp/absent-\(UUID().uuidString).gguf")

        XCTAssertEqual(
            service.hostMode, .informationSpace,
            "a failed model start must leave the host on port \(port), not an empty port")
        XCTAssertNoThrow(
            try GGUFRestFixture.waitUntilListening(port: port),
            "the MCP/IS surface must survive a failed model load")
        XCTAssertTrue(
            service.status.contains("信息空间"),
            "status must still name what is actually serving; got: \(service.status)")
        XCTAssertTrue(
            service.status.contains("模型启动失败"),
            "status must keep the failure reason instead of hiding it; got: \(service.status)")
    }

    /// A restart reloads a backend; the listener and the connections it accepted
    /// belong to the gateway. `restartSelected()` used to call `stop()`, which
    /// cancelled the listener and terminated every connection — restarting a
    /// local model cut an in-flight cloud stream. A half-sent request is the
    /// smallest real client: it is accepted, parked, and only the listener's
    /// owner can close it.
    @MainActor
    func testRestartKeepsAnAcceptedConnectionAlive() async throws {
        let service = Service.shared
        let port = Int(try GGUFRestFixture.freePort())
        service.configureLocalNode(port: port)
        addTeardownBlock { @MainActor in await service.stop() }

        await service.startInformationSpaceService()
        XCTAssertEqual(service.hostMode, .informationSpace)
        try GGUFRestFixture.waitUntilListening(port: port)

        let client = try await RawHTTPProbe(port: port)
        addTeardownBlock { client.close() }
        try await client.send("GET /v1/models HTTP/1.1\r\n")

        await service.restartSelected()

        XCTAssertEqual(
            service.hostMode, .informationSpace,
            "restart must land on the same backend, not stop the service")
        XCTAssertNoThrow(
            try GGUFRestFixture.waitUntilListening(port: port),
            "the listener must still be bound after a restart")
        try await client.send(
            "Host: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        let response = String(decoding: try await client.receive(), as: UTF8.self)
        XCTAssertTrue(
            response.contains("200"),
            "the accepted connection must survive the restart; got: \(response.prefix(120))")
    }
}

/// Minimal raw HTTP client. The connection is owned by the test, so "the server
/// kept it" is observable without a model in the loop.
private final class RawHTTPProbe: @unchecked Sendable {
    private let connection: NWConnection

    init(port: Int) async throws {
        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw NSError(domain: "RawHTTPProbe", code: 1)
        }
        connection = NWConnection(host: "127.0.0.1", port: endpointPort, using: .tcp)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = ResumeOnce()
            connection.stateUpdateHandler = { state in
                guard resumed.claim() else { return }
                switch state {
                case .ready:
                    continuation.resume()
                case .failed(let error):
                    continuation.resume(throwing: error)
                case .cancelled:
                    continuation.resume(
                        throwing: NSError(domain: "RawHTTPProbe", code: 2))
                default:
                    resumed.release()
                }
            }
            connection.start(queue: .global())
        }
    }

    func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: Data(text.utf8),
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                })
        }
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: data ?? Data())
                }
            }
        }
    }

    func close() {
        connection.cancel()
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return false }
        done = true
        return true
    }

    func release() {
        lock.lock()
        done = false
        lock.unlock()
    }
}
