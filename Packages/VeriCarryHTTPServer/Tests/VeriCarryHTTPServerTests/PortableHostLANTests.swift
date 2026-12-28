#if canImport(COpenSSL) || canImport(CSChannel)
import Foundation
#if canImport(Glibc)
import Glibc
#endif
import XCTest
import LOCALBCore
import VeriCarryRuntimeContract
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

    /// An activated LOCALB host on a LAN bind. `PortableHost.make` must resolve
    /// the trusted checkpoint with stores scoped to the same managed root it
    /// loaded the transport identity from (its `environment` argument), attach
    /// request authorization from the verified context, and then: a
    /// credential-less TLS peer is asked for a proof (401 — not the 503 of a
    /// transport-only host), and a registered Client Bearer is not an
    /// exemption — the protected route still demands the LOCALB proof (owner
    /// 2026-12-29: the TLS Client Bearer bypass was removed).
    func testActivatedLANHostAttachesRequestAuthFromItsOwnRoot() throws {
        let root = try Self.makeRoot()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let hostDirectory = root.appendingPathComponent("localb", isDirectory: true)
        let keychain = LOCALBKeychainSignerStore(
            keychainPath: hostDirectory.appendingPathComponent("production-signer.key").path)
        let transport = LOCALBTransportIdentityStore(rootDirectory: root)
        let pending = try LOCALBHostBootstrap.prepareFirstRun(
            rootURL: hostDirectory.appendingPathComponent("registry", isDirectory: true),
            keychainStore: keychain,
            transportIdentityStore: transport)
        try LOCALBHostRuntime.persistTrustedCheckpoint(pending.checkpoint, in: hostDirectory)

        let port = try TLSTestClient.reservePort()
        let built = try PortableHost.make(environment: [
            "VERICARRY_HOME": root.path,
            "VERICARRY_BIND": "0.0.0.0",
            "VERICARRY_HTTP_PORT": "\(port)",
            "VERICARRY_UPSTREAMS": """
            [{"base_url":"http://127.0.0.1:9/v1","model":"stub","api_key":"k"}]
            """,
        ])
        try built.server.start()
        defer { built.server.stop() }

        let anonymous = try TLSTestClient.httpGet(
            port: UInt16(port), path: "/v1/vericarry/search?q=lan-operational")
        XCTAssertTrue(anonymous.response.hasPrefix("HTTP/1.1 401"), anonymous.response)

        #if canImport(Glibc)
        // The request path opens ManagedPaths.databaseURL, which follows the
        // process environment: point it inside this test's root instead of the
        // invoking user's managed state.
        let previousHome = ProcessInfo.processInfo.environment["VERICARRY_HOME"]
        setenv("VERICARRY_HOME", root.path, 1)
        addTeardownBlock {
            if let previousHome {
                setenv("VERICARRY_HOME", previousHome, 1)
            } else {
                unsetenv("VERICARRY_HOME")
            }
        }
        let credential = try HTTPServer.issueClientCredential(
            databaseURL: ManagedPaths.databaseURL)
        let bearer = try TLSTestClient.httpGet(
            port: UInt16(port),
            path: "/v1/vericarry/search?q=lan-operational",
            headers: ["Authorization: Bearer \(credential.token)"])
        XCTAssertTrue(bearer.response.hasPrefix("HTTP/1.1 401"), bearer.response)
        XCTAssertTrue(
            bearer.body.contains("LOCALB_CLIENT_PROOF_MISSING"), bearer.body)
        #endif
    }

    private static func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lan-host-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

#endif
