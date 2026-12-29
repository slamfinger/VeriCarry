import XCTest
import VeriCarryRuntimeContract
@testable import VeriCarry

final class HTTPServerLOCALBRoutePolicyTests: XCTestCase {
    func testVericarryDatabaseDiagnosticsDistinguishMissingAndUnreadable() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-db-status-\\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let missingURL = directory.appendingPathComponent("missing.sqlite3")
        let missing = HTTPServer.vericarryDatabaseStatus(at: missingURL)
        XCTAssertFalse(missing.exists)
        XCTAssertFalse(missing.available)
        XCTAssertNil(missing.error)

        let incompleteURL = directory.appendingPathComponent("incomplete.sqlite3")
        let incomplete = try ESISDatabase(url: incompleteURL, createIfNeeded: true)
        incomplete.close()
        let unreadable = HTTPServer.vericarryDatabaseStatus(at: incompleteURL)
        XCTAssertTrue(unreadable.exists)
        XCTAssertFalse(unreadable.available)
        XCTAssertNotNil(unreadable.error)
        XCTAssertThrowsError(try HTTPServer.vericarryRegisteredRoots(at: incompleteURL))
    }

    func testVericarryDatabaseDiagnosticsReturnsRegisteredRoots() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-db-roots-\\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("vericarry.sqlite3")

        let database = try ESISDatabase(url: databaseURL, createIfNeeded: true)
        try database.runMigrations()
        try database.upsertRoot(
            rootID: "work-test", category: "work",
            displayName: "/tmp/work-test", locatorType: "path", status: "registered")
        database.close()

        let status = HTTPServer.vericarryDatabaseStatus(at: databaseURL)
        XCTAssertTrue(status.exists)
        XCTAssertTrue(status.available)
        XCTAssertNotNil(status.schemaVersion)
        XCTAssertEqual(status.roots, ["work-test"])
        XCTAssertNil(status.error)
        XCTAssertEqual(
            try HTTPServer.vericarryRegisteredRoots(at: databaseURL).map(\.rootID),
            ["work-test"])
    }

    func testInformationReadRoutesRequireInformationReadPermission() {
        let routes = [
            ("GET", "/v1/vericarry/env"),
            ("GET", "/v1/vericarry/brief"),
            ("GET", "/v1/vericarry/roots"),
            ("GET", "/v1/vericarry/is/status"),
            ("GET", "/v1/models"),
            ("GET", "/models"),
            ("GET", "/v1/vericarry/is/settlement"),
            ("GET", "/v1/vericarry/is/dependency"),
            ("GET", "/v1/vericarry/is/file"),
            ("GET", "/v1/vericarry/is/object"),
        ]
        for (method, path) in routes {
            XCTAssertEqual(
                HTTPServer.localbRoutePolicy(forMethod: method, routePath: path),
                .protected(permission: .informationRead),
                "\(method) \(path) must require P-INFO-READ")
        }
    }

    func testSearchMutationAndRootMutationRequireSRSWritePermission() {
        let routes = [
            ("GET", "/v1/vericarry/search"),
            ("POST", "/v1/vericarry/search"),
            ("PUT", "/v1/vericarry/roots"),
            ("POST", "/v1/vericarry/roots"),
            ("POST", "/v1/vericarry/is/reconcile"),
            ("POST", "/v1/vericarry/is/declare-reuse"),
            ("POST", "/mcp"),
            ("GET", "/mcp"),
        ]
        for (method, path) in routes {
            XCTAssertEqual(
                HTTPServer.localbRoutePolicy(forMethod: method, routePath: path),
                .protected(permission: .srsWrite),
                "\(method) \(path) must require P-SRS-WRITE")
        }
    }

    func testOnlyHealthPreflightAndChallengeRemainOpen() {
        XCTAssertEqual(
            HTTPServer.localbRoutePolicy(forMethod: "OPTIONS", routePath: "/v1/vericarry/roots"),
            .open)
        XCTAssertEqual(
            HTTPServer.localbRoutePolicy(forMethod: "GET", routePath: "/health"),
            .open)
        XCTAssertEqual(
            HTTPServer.localbRoutePolicy(forMethod: "HEAD", routePath: "/health"),
            .open)
        XCTAssertEqual(
            HTTPServer.localbRoutePolicy(forMethod: "POST", routePath: "/localb/auth/challenge"),
            .open)
        for (method, path) in [
            ("GET", "/v1/vericarry/env"),
            ("GET", "/v1/vericarry/roots"),
            ("GET", "/v1/vericarry/is/status"),
            ("GET", "/v1/vericarry/search"),
            ("POST", "/v1/vericarry/search"),
            ("PUT", "/v1/vericarry/roots"),
            ("POST", "/v1/vericarry/roots"),
        ] {
            XCTAssertNotEqual(
                HTTPServer.localbRoutePolicy(forMethod: method, routePath: path),
                .open,
                "\(method) \(path) must not be open")
        }
    }

    func testPlaintextLoopbackCompatibilityKeepsExplicitPermissionsOnly() {
        let allowed = HTTPServer.localbPlaintextLoopbackPermissions
        XCTAssertTrue(allowed.contains(.inference))
        XCTAssertTrue(allowed.contains(.informationRead))
        XCTAssertTrue(allowed.contains(.srsWrite))
        XCTAssertFalse(allowed.contains(.branchControl))
    }

    func testUnknownRouteRemainsDenied() {
        XCTAssertEqual(
            HTTPServer.localbRoutePolicy(forMethod: "GET", routePath: "/v1/vericarry/not-a-route"),
            .denied(reason: "LOCALB_ROUTE_UNKNOWN"))
    }

    /// MCP client OAuth discovery probes (RFC 9728 / RFC 8414). These paths do not
    /// exist and should get 404; a 403 LOCALB_ROUTE_UNKNOWN is read by clients as "auth
    /// failure", which starts the authorize/retry loop — measured 2026-12-02 20:38:54, 7 in a row.
    /// Let them through to the route switch; it answers 404 truthfully.
    func testDiscoveryProbesReachTheRouterInsteadOfBeingDenied() {
        for path in [
            "/.well-known/oauth-protected-resource",
            "/.well-known/oauth-authorization-server",
            "/mcp/.well-known/openid-configuration",
        ] {
            XCTAssertEqual(
                HTTPServer.localbRoutePolicy(forMethod: "GET", routePath: path),
                .open, "GET \(path) 必须走到路由开关，由它答 404")
            XCTAssertFalse(
                HTTPServer.requiresClientIdentity(method: "GET", routePath: path),
                "GET \(path) 不该被拉进 Client 身份边界")
        }
        // Only GET discovery probes pass: other unknown paths stay fail-closed.
        XCTAssertEqual(
            HTTPServer.localbRoutePolicy(
                forMethod: "POST", routePath: "/.well-known/oauth-protected-resource"),
            .denied(reason: "LOCALB_ROUTE_UNKNOWN"))
        XCTAssertEqual(
            HTTPServer.localbRoutePolicy(forMethod: "GET", routePath: "/.well-known"),
            .denied(reason: "LOCALB_ROUTE_UNKNOWN"))
        XCTAssertEqual(
            HTTPServer.localbRoutePolicy(forMethod: "GET", routePath: "/v1/vericarry/not-a-route"),
            .denied(reason: "LOCALB_ROUTE_UNKNOWN"))
    }

    func testLANModePutsTLSOnAdjacentPortAndLoopbackPlaintextOnConfiguredPort() {
        let node = InferenceNodeConfiguration(
            bindHost: "0.0.0.0",
            advertisedHost: "vericarry-host.local",
            port: 8000
        ).snapshot()

        let configuration = InferenceNodeConfiguration(
            bindHost: "0.0.0.0",
            advertisedHost: "vericarry-host.local",
            port: 8000
        )
        XCTAssertEqual(configuration.configuredPort, 8000)
        XCTAssertEqual(configuration.port, 8001)
        XCTAssertTrue(node.isLANEnabled)
        XCTAssertEqual(node.scheme, "https")
        XCTAssertEqual(node.listenerPort, 8001)
        XCTAssertEqual(node.localCompatibilityPort, 8000)
        XCTAssertEqual(node.baseURLString, "https://vericarry-host.local:8001")
        XCTAssertEqual(node.apiBaseURLString, "https://vericarry-host.local:8001/v1")
        XCTAssertEqual(node.internalBaseURLString, "http://127.0.0.1:8000")
        XCTAssertEqual(node.healthURLString, "http://127.0.0.1:8000/health")
    }

    func testLANAdvertisedHostUsesMachineMDNSNameNotBonjourServiceLabel() {
        XCTAssertEqual(
            InferenceNodeDefaults.mdnsHost(from: "MrSimideMacBook-Air-5"),
            "MrSimideMacBook-Air-5.local"
        )
        XCTAssertEqual(
            InferenceNodeDefaults.mdnsHost(from: "MrSimideMacBook-Air-5.local."),
            "MrSimideMacBook-Air-5.local"
        )
        XCTAssertEqual(
            InferenceNodeDefaults.advertisedMDNSHost(
                systemLocalHostName: "MrSimideMacBook-Air-5",
                fallbackHostName: "mrsimidemacbook-air-5.local"
            ),
            "MrSimideMacBook-Air-5.local",
            "macOS LocalHostName must win over the dynamic gethostname fallback"
        )
        XCTAssertEqual(
            InferenceNodeDefaults.advertisedMDNSHost(
                systemLocalHostName: nil,
                fallbackHostName: "fallback-host.local"
            ),
            "fallback-host.local"
        )

        let node = InferenceNodeConfiguration(
            bindHost: "0.0.0.0", port: 8000
        ).snapshot()
        XCTAssertEqual(node.advertisedHost, InferenceNodeDefaults.localAdvertisedHost)
        XCTAssertNotEqual(node.advertisedHost, "VeriCarry")
        XCTAssertNotEqual(node.advertisedHost, "0.0.0.0")
    }

    func testLANListenerUsesAdjacentPortAndLocalhostStaysOnConfiguredPort() {
        XCTAssertEqual(InferenceNodeDefaults.lanListenerPort(forConfiguredPort: 8000), 8001)
        XCTAssertEqual(InferenceNodeDefaults.lanListenerPort(forConfiguredPort: 65535), 0)
        XCTAssertEqual(InferenceNodeDefaults.lanListenerPort(forConfiguredPort: 0), 0)
        XCTAssertEqual(InferenceNodeDefaults.listenerPort(forConfiguredPort: 8000), 8000)
    }

    func testLANConfigurationRejectsConfiguredPort65535WithAReason() {
        XCTAssertNil(InferenceNodeDefaults.lanPortRejection(forConfiguredPort: 8000))
        XCTAssertNil(InferenceNodeDefaults.lanPortRejection(forConfiguredPort: 65534))
        let refusal = InferenceNodeDefaults.lanPortRejection(forConfiguredPort: 65535)
        XCTAssertNotNil(refusal)
        XCTAssertTrue(refusal?.contains("65534") == true)
        XCTAssertNotNil(InferenceNodeDefaults.lanPortRejection(forConfiguredPort: 0))
        XCTAssertNotNil(InferenceNodeDefaults.lanPortRejection(forConfiguredPort: 65536))
    }

    func testLANConfigurationBoundaryRefusesPort65535AndKeepsThePreviousNode() {
        let saved = InferenceNodeConfiguration.shared.snapshot()
        addTeardownBlock {
            InferenceNodeConfiguration.configure(
                bindHost: saved.bindHost,
                advertisedHost: saved.advertisedHost,
                port: saved.port,
                bonjourEnabled: saved.bonjourEnabled)
        }

        XCTAssertNil(InferenceNodeConfiguration.configure(bindHost: "0.0.0.0", port: 8000))
        XCTAssertEqual(InferenceNodeConfiguration.shared.port, 8001)

        let refusal = InferenceNodeConfiguration.configure(bindHost: "0.0.0.0", port: 65535)
        XCTAssertNotNil(refusal)
        XCTAssertTrue(refusal?.contains("65534") == true)
        XCTAssertEqual(
            InferenceNodeConfiguration.shared.port, 8001,
            "a refused LAN configuration must leave the previous node in place")

        XCTAssertNil(InferenceNodeConfiguration.configure(bindHost: "0.0.0.0", port: 65534))
        XCTAssertEqual(InferenceNodeConfiguration.shared.port, 65535)

        XCTAssertNil(
            InferenceNodeConfiguration.configure(bindHost: "127.0.0.1", port: 65535),
            "localhost-only mode still accepts 65535")
        XCTAssertFalse(InferenceNodeConfiguration.shared.isLANEnabled)
        XCTAssertEqual(InferenceNodeConfiguration.shared.port, 65535)
    }

    @MainActor
    func testServiceLANSwitchRefusesPort65535AndShowsTheReason() async {
        let saved = InferenceNodeConfiguration.shared.snapshot()
        let service = Service.shared
        let savedStatus = service.status
        defer {
            service.status = savedStatus
            InferenceNodeConfiguration.configure(
                bindHost: saved.bindHost,
                advertisedHost: saved.advertisedHost,
                port: saved.port,
                bonjourEnabled: saved.bonjourEnabled)
        }

        service.configureLocalNode(port: 8000)
        service.configureLANNode(port: 65535)

        XCTAssertFalse(service.inferenceNode.isLANEnabled)
        XCTAssertEqual(service.inferenceNode.port, 8000)
        XCTAssertTrue(
            service.status.contains("65534"),
            "the refused LAN switch must say why; got: \(service.status)")
    }

    func testBrowserOriginHeaderIsDetectedCaseInsensitively() {
        XCTAssertTrue(HTTPServer.hasBrowserOriginHeader([
            "origin": "https://attacker.example"
        ]))
        XCTAssertTrue(HTTPServer.hasBrowserOriginHeader([
            "Origin": "https://attacker.example"
        ]))
        XCTAssertFalse(HTTPServer.hasBrowserOriginHeader([
            "authorization": "Bearer token"
        ]))
    }
}
