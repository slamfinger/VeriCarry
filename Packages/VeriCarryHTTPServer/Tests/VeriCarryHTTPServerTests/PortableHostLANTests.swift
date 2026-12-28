#if canImport(COpenSSL) || canImport(CSChannel)
import Foundation
import XCTest
import LOCALBCore
import VeriCarryPlatformSockets
import VeriCarryInferenceHost
@testable import VeriCarryHTTPServer

/// A LAN bind is TLS or nothing.
///
/// These cases go through `PortableHost` — the same configuration the shipped
/// `vericarry-server` reads — rather than constructing an `HTTPServer` by hand, so
/// what they pin is the host's own decision: loopback stays plaintext, a
/// routable bind gets an identity and a TLS listener, and the certificate on the
/// wire is the one stored in that host's managed root.
final class PortableHostLANTests: XCTestCase {
    func testLANBindServesOverTLSWithTheIdentityItStored() async throws {
        let root = try Self.makeRoot()
        let port = try TLSTestClient.reservePort()
        let built = try PortableHost.make(environment: [
            "VERICARRY_HOME": root.path,
            "VERICARRY_BIND": "0.0.0.0",
            "VERICARRY_HTTP_PORT": "\(port)",
            // One declared upstream is enough to make a valid host; the route is
            // never reached by `/health`.
            "VERICARRY_UPSTREAMS": """
            [{"base_url":"http://127.0.0.1:9/v1","model":"stub","api_key":"k"}]
            """,
        ])
        try built.server.start()
        defer { built.server.stop() }
        XCTAssertTrue(built.summary.contains("https://0.0.0.0:\(port)"), built.summary)

        let health = try TLSTestClient.httpGet(port: UInt16(port), path: "/health")
        XCTAssertTrue(health.response.hasPrefix("HTTP/1.1 200"), health.response)
        XCTAssertTrue(health.body.contains("\"status\":\"ok\""), health.body)

        // The pin the operator would pair against is the certificate this host
        // created under its own managed root — not one invented at start().
        let stored = try LOCALBTransportIdentityStore(rootDirectory: root).loadExisting()
        XCTAssertEqual(health.spkiSHA256Hex.lowercased(), stored.spkiSHA256Hex.lowercased())
    }

    /// The default is unchanged: no LAN bind, no TLS, plaintext on loopback.
    func testLoopbackBindStaysPlaintext() throws {
        let root = try Self.makeRoot()
        let built = try PortableHost.make(environment: [
            "VERICARRY_HOME": root.path,
            "VERICARRY_HTTP_PORT": "18765",
            "VERICARRY_UPSTREAMS": """
            [{"base_url":"http://127.0.0.1:9/v1","model":"stub","api_key":"k"}]
            """,
        ])
        XCTAssertTrue(built.summary.contains("http://127.0.0.1:18765"), built.summary)
        XCTAssertFalse(built.summary.contains("https://"), built.summary)
    }

    private static func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lan-host-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

#endif
