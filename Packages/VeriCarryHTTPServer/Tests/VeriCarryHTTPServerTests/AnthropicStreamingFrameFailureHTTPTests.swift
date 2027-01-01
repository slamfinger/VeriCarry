import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import VeriCarryInferenceHost
import VeriCarryPlatformSockets
@testable import VeriCarryHTTPServer

/// The Messages streaming answer path's encoder-failure outcome, driven
/// through the wire: a frame that cannot be encoded ends the turn as
/// `.failed("anthropic_frame_encode_failed")` — the client receives the
/// Anthropic error frame, no terminal message frames are written, and the turn
/// is not settled as a success.
final class AnthropicStreamingFrameFailureHTTPTests: XCTestCase {
    private func reservePort() throws -> Int {
        let reservation = try PlatformSockets.listen(port: 0)
        guard let port = PlatformSockets.port(of: reservation) else {
            PlatformSockets.close(reservation)
            throw XCTSkip("could not reserve a local port")
        }
        PlatformSockets.close(reservation)
        return Int(port)
    }

    func testFrameEncodeFailureEndsStreamingAnthropicTurnWithErrorFrame() async throws {
        let port = try reservePort()
        let generated = Locked(0)
        let server = HTTPServer(
            port: port,
            modelId: "anthropic-frame-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, onChunk, _, _ in
                generated.mutate { $0 += 1 }
                onChunk("hello")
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
        defer { server.stop() }

        // Only the encoder built for the streaming answer consumes this.
        AnthropicStreamEncoder.failNextCreatedEncoderFrameForTesting()
        defer { AnthropicStreamEncoder.resetCreatedEncoderFrameFailureForTesting() }

        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "local",
            "max_tokens": 32,
            "stream": true,
            "messages": [["role": "user", "content": "hello \(UUID().uuidString)"]],
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        let body = String(decoding: data, as: UTF8.self)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, body)
        XCTAssertTrue(body.contains("event: error"), body)
        XCTAssertTrue(body.contains("frame encode failed"), body)
        XCTAssertFalse(
            body.contains("event: message_stop"),
            "a failed turn must not end with message_stop: \(body)")
        XCTAssertFalse(
            body.contains("event: message_delta"),
            "a failed turn must not report a stop reason: \(body)")
        XCTAssertEqual(generated.value, 1, "the generation ran once")
    }
}
