import Foundation
import Darwin
import LOCALBCore
import Network
import XCTest

@testable import VeriCarry

/// LOCALB B1 transport wiring tests. These exercise the REAL transport path:
/// a real LOCALB transport identity from the Keychain, a real TLS listener
/// produced by HTTPServer.start(), real TLS clients with SPKI pinning, and
/// real HTTP responses. No mocks.
final class LOCALBTransportWiringTests: XCTestCase {
    private func randomPort(excluding: UInt16? = nil) -> UInt16 {
        for _ in 0..<32 {
            let candidate = UInt16.random(in: 42000...49151)
            if candidate != excluding, isBindable(candidate) { return candidate }
        }
        var fallback = UInt16.random(in: 42000...49151)
        while fallback == excluding {
            fallback = UInt16.random(in: 42000...49151)
        }
        return fallback
    }

    private func isBindable(_ port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = Darwin.inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        } == 0
    }

    private func makeServer(
        port: UInt16,
        bindHost: String = "127.0.0.1",
        generateHandler: HTTPServer.GenerateHandler? = nil
    ) -> HTTPServer {
        makeServer(port: Int(port), bindHost: bindHost, generateHandler: generateHandler)
    }

    private func makeServer(
        port: Int,
        bindHost: String = "127.0.0.1",
        generateHandler: HTTPServer.GenerateHandler? = nil
    ) -> HTTPServer {
        HTTPServer(
            port: port,
            modelId: "localb-wiring-test",
            bindHost: bindHost,
            generateHandler: generateHandler ?? { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                SessionCacheMetadata(
                    storageKey: "test/main",
                    modelId: "localb-wiring-test",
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
    }

    private func makeBlockingListener(port: UInt16) async throws -> NWListener {
        let tcpOptions = NWProtocolTCP.Options()
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        // Match the loopback-only interface used by both the compatibility
        // listener and a loopback-bound primary listener.
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(
            using: parameters,
            on: NWEndpoint.Port(rawValue: port)!
        )
        // Network.framework requires a connection handler before the listener
        // can become ready. Reject accepted peers; this fixture only reserves
        // the port so the server under test observes an address-in-use error.
        listener.newConnectionHandler = { connection in
            connection.cancel()
        }
        listener.start(queue: .global())

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            switch listener.state {
            case .ready:
                return listener
            case .failed(let error):
                listener.cancel()
                throw error
            case .cancelled:
                throw NSError(
                    domain: "LOCALBTransportWiringTests",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "blocking fixture was cancelled"]
                )
            default:
                try await Task.sleep(nanoseconds: 25_000_000)
            }
        }

        listener.cancel()
        throw NSError(
            domain: "LOCALBTransportWiringTests",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "blocking fixture did not become ready"]
        )
    }
    private func makeTransportStore() -> LOCALBTransportIdentityStore {
        let keychainDirectory = LOCALBTestIsolation.makeKeychainDirectory("wiring")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: keychainDirectory)
        }
        let store = LOCALBTransportIdentityStore(
            service: "com.vericarry.tests.localb-wiring.\(UUID().uuidString)",
            account: "tls",
            keychainPath: keychainDirectory
                .appendingPathComponent("transport-identity.keychain-db").path
        )
        addTeardownBlock { store.deleteAll() }
        return store
    }

    /// Sends a raw "GET /health" over the given parameters and returns the
    /// full response bytes (nil on connection failure before any data).
    private nonisolated static func rawHTTPGet(
        port: UInt16,
        tlsOptions: NWProtocolTLS.Options?,
        timeout: TimeInterval,
        origin: String? = nil
    ) -> Data? {
        let parameters: NWParameters
        if let tlsOptions {
            parameters = NWParameters(tls: tlsOptions)
        } else {
            parameters = NWParameters.tcp
        }
        let client = NWConnection(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: parameters
        )
        let done = XCTestExpectation(description: "http get done")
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
        let queue = DispatchQueue.global()
        client.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let originHeader = origin.map { "Origin: \($0)\r\n" } ?? ""
                let request = "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\(originHeader)Connection: close\r\n\r\n"
                client.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
                client.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                    data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        response = data
                        finish()
                    } else if isComplete || error != nil {
                        finish()
                    }
                }
            case .failed, .cancelled:
                finish()
            case .waiting:
                // A rejected TLS handshake surfaces as .waiting after the
                // verify block fails; the session is dead for our purposes.
                finish()
            default:
                break
            }
        }
        client.start(queue: queue)
        XCTWaiter.wait(for: [done], timeout: timeout)
        client.cancel()
        return response
    }

    /// Client TLS options pinning the given SPKI hex.
    private nonisolated static func pinnedClientOptions(spkiHex: String) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(
            options.securityProtocolOptions,
            { _, secTrust, complete in
                guard let trust = sec_trust_copy_ref(secTrust).takeRetainedValue() as SecTrust?,
                      let certificate = SecTrustGetCertificateAtIndex(trust, 0),
                      let hex = try? LOCALBTransportIdentityStore.spkiSHA256Hex(of: certificate) else {
                    complete(false)
                    return
                }
                complete(hex == spkiHex)
            },
            DispatchQueue.global()
        )
        return options
    }

    func testTransportSecurityAttributesNeverGrantPlaintextPairingEligibility() {
        XCTAssertFalse(
            HTTPServer.ConnectionContext.TransportSecurity.plainHTTP
                .eligibleForLOCALBPairingBinding
        )
        XCTAssertFalse(
            HTTPServer.ConnectionContext.TransportSecurity.plaintextCompatibility()
                .eligibleForLOCALBPairingBinding
        )
        XCTAssertTrue(
            HTTPServer.ConnectionContext.TransportSecurity
                .tls(spkiSHA256Hex: String(repeating: "a", count: 64))
                .eligibleForLOCALBPairingBinding
        )
        XCTAssertEqual(
            HTTPServer.ConnectionContext.TransportSecurity.plainHTTP.protectionHeader,
            "unprotected-by-LOCALB"
        )
        XCTAssertEqual(
            HTTPServer.ConnectionContext.TransportSecurity
                .tls(spkiSHA256Hex: "").protectionHeader,
            "localb-tls"
        )
    }

    func testSecureModeWithoutIdentityFailsClosedInsteadOfPlaintext() throws {
        let port = randomPort()
        let server = makeServer(port: port)
        // NO identity configured and NO legacy opt-in: default secure mode
        // must REFUSE to start — plaintext is never a silent fallback.
        XCTAssertThrowsError(try server.start()) { error in
            XCTAssertEqual(error as? LOCALBStatus, .transportIdentityMissing)
        }
        // A second call must behave identically (no state left behind).
        XCTAssertThrowsError(try server.start()) { error in
            XCTAssertEqual(error as? LOCALBStatus, .transportIdentityMissing)
        }
    }

    func testLegacyPlaintextCompatModeServesMarkedResponses() throws {
        let port = randomPort()
        let server = makeServer(port: port)
        // EXPLICIT legacy opt-in: plaintext allowed, every response marked.
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        defer { server.stop() }

        let response = Self.rawHTTPGet(port: port, tlsOptions: nil, timeout: 15)
        let text = String(data: try XCTUnwrap(response), encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("200"), "health must succeed, got: \(text.prefix(120))")
        XCTAssertTrue(
            text.contains("X-VeriCarry-Protection: unprotected-by-LOCALB"),
            "legacy plaintext responses must be explicitly marked"
        )
    }

    func testTransportPolicyDecisionMatrix() throws {
        // Loopback DEFAULT is plaintext (owner ruling 2026-10-26: the local
        // 127.0.0.1:8000 API is the product's developer/tool surface).
        XCTAssertEqual(
            LOCALBTransportPolicy.decide(
                bindHost: "127.0.0.1", environment: [:]
            ).securityMode,
            .legacyPlaintextCompat
        )
        XCTAssertEqual(
            LOCALBTransportPolicy.decide(
                bindHost: "127.0.0.1",
                environment: ["VERICARRY_TRANSPORT": "legacy-http"]
            ).securityMode,
            .legacyPlaintextCompat
        )
        // LAN bind ignores the legacy opt-in entirely (secure mandatory).
        let lanDecision = LOCALBTransportPolicy.decide(
            bindHost: "0.0.0.0",
            environment: ["VERICARRY_TRANSPORT": "legacy-http"]
        )
        XCTAssertEqual(lanDecision.securityMode, .secure)
        // Loopback CAN force TLS explicitly.
        let secureLoopback = LOCALBTransportPolicy.decide(
            bindHost: "127.0.0.1", environment: ["VERICARRY_TRANSPORT": "secure"]
        )
        XCTAssertEqual(secureLoopback.securityMode, .secure)

        // VERICARRY_TRANSPORT=secure on loopback with a REAL verified identity → TLS.
        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(store.keychainPath)
        if case .tls(let loaded) = LOCALBTransportPolicy.decide(
            bindHost: "127.0.0.1",
            environment: ["VERICARRY_TRANSPORT": "secure"],
            identityStore: store
        ) {
            XCTAssertEqual(loaded.spkiSHA256Hex, identity.spkiSHA256Hex)
        } else {
            XCTFail("VERICARRY_TRANSPORT=secure with a valid identity must decide TLS")
        }
    }

    func testConcreteInterfaceAddressKeepsLoopbackPlaintextOnConfiguredPort() {
        let snapshot = InferenceNodeConfiguration(
            bindHost: "192.168.1.20", port: 8000
        ).snapshot()
        XCTAssertTrue(snapshot.isLANEnabled)
        XCTAssertEqual(snapshot.listenerPort, 8001)
        XCTAssertEqual(snapshot.localCompatibilityPort, 8000)
        XCTAssertEqual(snapshot.internalHost, "127.0.0.1")

        XCTAssertTrue(InferenceNodeDefaults.isLANBindHost("2001:db8::20"))
        XCTAssertTrue(InferenceNodeDefaults.isLoopbackBindHost("127.0.0.2"))
        XCTAssertTrue(InferenceNodeDefaults.isLoopbackBindHost("::1"))
        XCTAssertFalse(InferenceNodeDefaults.isLANBindHost("localhost"))

        let store = makeTransportStore()
        let decision = LOCALBTransportPolicy.decide(
            bindHost: "192.168.1.20",
            environment: ["VERICARRY_TRANSPORT": "legacy-http"],
            identityStore: store)
        guard case .failClosed(.transportIdentityMissing) = decision else {
            return XCTFail("a concrete non-loopback address must require verified TLS identity")
        }
    }

    func testInvalidListenerPortsFailThroughThrowsInsteadOfTrapping() throws {
        for invalidPort in [-1, 0, 65536, Int.max] {
            let server = makeServer(port: invalidPort)
            XCTAssertThrowsError(try server.start(), "port=\(invalidPort)") { error in
                XCTAssertTrue(
                    error.localizedDescription.contains("Invalid listener port"),
                    "port=\(invalidPort), error=\(error)")
            }
            server.stop()
        }

        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        let server = makeServer(port: randomPort())
        server.configureLOCALBTransport(
            identity: identity, plaintextCompatibilityPort: 65536)
        XCTAssertThrowsError(try server.start()) { error in
            XCTAssertTrue(error.localizedDescription.contains("Invalid listener port"))
        }
        server.stop()
    }

    func testFailClosedPropagatesOriginalStatusThroughStart() throws {
        // Scenario 1: identity missing entirely → transportIdentityMissing.
        let missingKeychainDirectory =
            LOCALBTestIsolation.makeKeychainDirectory("wiring-missing")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: missingKeychainDirectory)
        }
        let emptyStore = LOCALBTransportIdentityStore(
            service: "com.vericarry.tests.localb-wiring.\(UUID().uuidString)",
            account: "tls",
            keychainPath: missingKeychainDirectory
                .appendingPathComponent("transport-identity.keychain-db").path
        )
        let missingServer = makeServer(port: randomPort())
        LOCALBTransportPolicy.apply(
            LOCALBTransportPolicy.decide(
                bindHost: "127.0.0.1",
                environment: ["VERICARRY_TRANSPORT": "secure"],
                identityStore: emptyStore
            ),
            to: missingServer
        )
        LOCALBTestIsolation.assertKeychainLanded(emptyStore.keychainPath)
        XCTAssertThrowsError(try missingServer.start()) { error in
            XCTAssertEqual(error as? LOCALBStatus, .transportIdentityMissing)
        }

        // Scenario 2: index corrupt → transportIdentityCorrupt (NOT the
        // flattened .missing).
        let corruptKeychainDirectory =
            LOCALBTestIsolation.makeKeychainDirectory("wiring-corrupt")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: corruptKeychainDirectory)
        }
        let corruptStore = LOCALBTransportIdentityStore(
            service: "com.vericarry.tests.localb-wiring.\(UUID().uuidString)",
            account: "tls",
            keychainPath: corruptKeychainDirectory
                .appendingPathComponent("transport-identity.keychain-db").path
        )
        _ = try corruptStore.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(corruptStore.keychainPath)
        let corruptIndex: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: corruptStore.service,
            kSecAttrAccount as String: corruptStore.account,
            kSecValueData as String: Data("not-a-valid-envelope".utf8)
        ]
        XCTAssertEqual(SecItemAdd(try corruptStore.scopedAdd(corruptIndex) as CFDictionary, nil),
                       errSecDuplicateItem)
        // Overwrite the existing index data with garbage.
        XCTAssertEqual(
            SecItemUpdate(
                try corruptStore.scopedQuery([
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: corruptStore.service,
                    kSecAttrAccount as String: corruptStore.account
                ]) as CFDictionary,
                [kSecValueData as String: Data("garbage".utf8)] as CFDictionary
            ),
            errSecSuccess
        )
        let corruptServer = makeServer(port: randomPort())
        LOCALBTransportPolicy.apply(
            LOCALBTransportPolicy.decide(
                bindHost: "127.0.0.1",
                environment: ["VERICARRY_TRANSPORT": "secure"],
                identityStore: corruptStore
            ),
            to: corruptServer
        )
        XCTAssertThrowsError(try corruptServer.start()) { error in
            XCTAssertEqual(error as? LOCALBStatus, .transportIdentityCorrupt)
        }
        corruptStore.deleteAll()

        // Scenario 3: identity mismatch (index points at a foreign key tag)
        // → transportIdentityMismatch.
        let mismatchKeychainDirectory =
            LOCALBTestIsolation.makeKeychainDirectory("wiring-mismatch")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: mismatchKeychainDirectory)
        }
        let mismatchStore = LOCALBTransportIdentityStore(
            service: "com.vericarry.tests.localb-wiring.\(UUID().uuidString)",
            account: "tls",
            keychainPath: mismatchKeychainDirectory
                .appendingPathComponent("transport-identity.keychain-db").path
        )
        _ = try mismatchStore.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(mismatchStore.keychainPath)
        // Rewrite ONLY the envelope's key_tag to a squatter key's tag.
        let squatterTag = Data("squatter-\(UUID().uuidString)".utf8)
        let squatterAttrs: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrApplicationTag as String: squatterTag,
            kSecAttrIsPermanent as String: true
        ]
        XCTAssertNotNil(SecKeyCreateRandomKey(
            try mismatchStore.scopedAdd(squatterAttrs) as CFDictionary, nil))
        let readQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: mismatchStore.service,
            kSecAttrAccount as String: mismatchStore.account,
            kSecReturnData as String: true
        ]
        var readResult: CFTypeRef?
        XCTAssertEqual(
            SecItemCopyMatching(try mismatchStore.scopedQuery(readQuery) as CFDictionary,
                                &readResult),
            errSecSuccess
        )
        let envelopeData = try XCTUnwrap(readResult as? Data)
        var envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: envelopeData) as? [String: Any]
        )
        envelope["key_tag"] = squatterTag.base64EncodedString()
        let rewritten = try JSONSerialization.data(withJSONObject: envelope)
        XCTAssertEqual(
            SecItemUpdate(
                try mismatchStore.scopedQuery([
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: mismatchStore.service,
                    kSecAttrAccount as String: mismatchStore.account
                ]) as CFDictionary,
                [kSecValueData as String: rewritten] as CFDictionary
            ),
            errSecSuccess
        )
        let mismatchServer = makeServer(port: randomPort())
        LOCALBTransportPolicy.apply(
            LOCALBTransportPolicy.decide(
                bindHost: "127.0.0.1",
                environment: ["VERICARRY_TRANSPORT": "secure"],
                identityStore: mismatchStore
            ),
            to: mismatchServer
        )
        XCTAssertThrowsError(try mismatchServer.start()) { error in
            XCTAssertEqual(error as? LOCALBStatus, .transportIdentityMismatch)
        }
        if let scopedSquatter = try? mismatchStore.scopedQuery([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: squatterTag
        ]) { SecItemDelete(scopedSquatter as CFDictionary) }
        mismatchStore.deleteAll()
    }

    func testLegacyModeRefusesLanBindAtListenerBoundary() throws {
        // Even a caller that BYPASSES LOCALBTransportPolicy and sets legacy
        // plaintext mode directly on a LAN bind is refused by start() itself
        // — the invariant lives at the actual listener boundary.
        let server = HTTPServer(
            port: Int(randomPort()),
            modelId: "localb-wiring-test",
            bindHost: "0.0.0.0",
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                SessionCacheMetadata(
                    storageKey: "test/main",
                    modelId: "localb-wiring-test",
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
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        XCTAssertThrowsError(try server.start()) { error in
            XCTAssertEqual(error as? LOCALBStatus, .plaintextNotAllowedOnLAN)
        }
        // Repeated attempts behave identically; nothing was started.
        XCTAssertThrowsError(try server.start()) { error in
            XCTAssertEqual(error as? LOCALBStatus, .plaintextNotAllowedOnLAN)
        }
    }

    func testFailClosedDecisionNotBypassedByPreviouslyCachedIdentity() throws {
        // Regression (same-instance reuse): a server first configured with a
        // REAL verified identity, then re-applied a .failClosed decision
        // after the identity store became corrupt, must REFUSE to start with
        // the ORIGINAL corrupt status — the stale cached identity may never
        // satisfy the latest decision. Exercises the REAL start() path.
        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(store.keychainPath)

        // Corrupt the store AFTER the identity was verified.
        XCTAssertEqual(
            SecItemUpdate(
                try store.scopedQuery([
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: store.service,
                    kSecAttrAccount as String: store.account
                ]) as CFDictionary,
                [kSecValueData as String: Data("corrupted".utf8)] as CFDictionary
            ),
            errSecSuccess
        )

        let server = makeServer(port: randomPort())
        // First round: valid identity configured (simulating earlier policy
        // application on this same instance).
        server.configureLOCALBTransport(identity: identity)
        // Second round: the policy now decides fail-closed on the SAME
        // server instance.
        LOCALBTransportPolicy.apply(
            .failClosed(.transportIdentityCorrupt),
            to: server
        )
        // start() must throw the ORIGINAL corrupt status — never start any
        // listener (neither TLS with the stale identity nor plaintext).
        XCTAssertThrowsError(try server.start()) { error in
            XCTAssertEqual(error as? LOCALBStatus, .transportIdentityCorrupt)
        }
        XCTAssertThrowsError(try server.start()) { error in
            XCTAssertEqual(error as? LOCALBStatus, .transportIdentityCorrupt)
        }

        // Recovery on the same instance: repairing the store and applying a
        // fresh valid decision clears the failure and starts TLS normally.
        store.deleteAll()
        let repaired = try store.loadOrCreate()
        LOCALBTransportPolicy.apply(
            LOCALBTransportPolicy.decide(
                bindHost: "127.0.0.1", environment: [:], identityStore: store
            ),
            to: server
        )
        XCTAssertNoThrow(try server.start())
        server.stop()
        _ = repaired
    }

    func testConfiguredTLSServerServesHealthWithPinnedSPKIAndProtectionHeader() throws {
        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(store.keychainPath)

        let port = randomPort()
        let server = makeServer(port: port)
        server.configureLOCALBTransport(identity: identity)
        try server.start()
        defer { server.stop() }

        let response = Self.rawHTTPGet(
            port: port,
            tlsOptions: Self.pinnedClientOptions(spkiHex: identity.spkiSHA256Hex),
            timeout: 15
        )
        let text = String(data: try XCTUnwrap(response), encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("200"), "health over pinned TLS must succeed")
        XCTAssertTrue(
            text.contains("X-VeriCarry-Protection: localb-tls"),
            "TLS responses must carry the localb-tls marking"
        )
    }

    func testBrowserOriginCannotReadEvenLoopbackHealthAndNoCORSIsAdvertised() throws {
        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        let port = randomPort()
        let server = makeServer(port: port)
        server.configureLOCALBTransport(identity: identity)
        try server.start()
        defer { server.stop() }

        let response = Self.rawHTTPGet(
            port: port,
            tlsOptions: Self.pinnedClientOptions(spkiHex: identity.spkiSHA256Hex),
            timeout: 15,
            origin: "https://attacker.example"
        )
        let responseText = String(
            data: try XCTUnwrap(response),
            encoding: .utf8
        ) ?? ""
        XCTAssertTrue(responseText.contains(" 403 "), responseText)
        XCTAssertFalse(
            responseText.localizedCaseInsensitiveContains("access-control-allow-origin"),
            "HTTP responses must not grant wildcard or reflected browser access"
        )
    }

    func testWrongPinYieldsNoHTTPResponse() throws {
        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(store.keychainPath)

        let port = randomPort()
        let server = makeServer(port: port)
        server.configureLOCALBTransport(identity: identity)
        try server.start()
        defer { server.stop() }

        let wrongPin = String(repeating: "0", count: 64)
        let response = Self.rawHTTPGet(
            port: port,
            tlsOptions: Self.pinnedClientOptions(spkiHex: wrongPin),
            timeout: 10
        )
        XCTAssertNil(
            response,
            "a wrong pin must never yield any HTTP response bytes"
        )
    }

    func testExplicitPlaintextCompatibilityListenerServesMarkedResponses() throws {
        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(store.keychainPath)

        let port = randomPort()
        let compatPort = randomPort()
        let server = makeServer(port: port)
        server.configureLOCALBTransport(
            identity: identity,
            plaintextCompatibilityPort: Int(compatPort)
        )
        try server.start()
        defer { server.stop() }

        // Main port: TLS with localb-tls marking.
        let tlsResponse = Self.rawHTTPGet(
            port: port,
            tlsOptions: Self.pinnedClientOptions(spkiHex: identity.spkiSHA256Hex),
            timeout: 15
        )
        let tlsText = String(data: try XCTUnwrap(tlsResponse), encoding: .utf8) ?? ""
        XCTAssertTrue(tlsText.contains("X-VeriCarry-Protection: localb-tls"))

        // Compatibility port: plaintext, explicitly marked unprotected.
        let plainResponse = Self.rawHTTPGet(port: compatPort, tlsOptions: nil, timeout: 15)
        let plainText = String(data: try XCTUnwrap(plainResponse), encoding: .utf8) ?? ""
        XCTAssertTrue(plainText.contains("200"))
        XCTAssertTrue(
            plainText.contains("X-VeriCarry-Protection: unprotected-by-LOCALB"),
            "compatibility plaintext must be explicitly marked"
        )
    }

    func testLANListenerKeepsLoopbackCompatibilityOnSeparatePlaintextPort() throws {
        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(store.keychainPath)

        let lanPort = randomPort()
        let compatibilityPort = randomPort(excluding: lanPort)

        let server = makeServer(port: lanPort, bindHost: "0.0.0.0")
        server.configureLOCALBTransport(
            identity: identity,
            plaintextCompatibilityPort: Int(compatibilityPort)
        )
        try server.start()
        defer { server.stop() }

        // LAN-facing main listener is TLS-only.
        let tlsResponse = Self.rawHTTPGet(
            port: lanPort,
            tlsOptions: Self.pinnedClientOptions(spkiHex: identity.spkiSHA256Hex),
            timeout: 15
        )
        let tlsText = String(data: try XCTUnwrap(tlsResponse), encoding: .utf8) ?? ""
        XCTAssertTrue(tlsText.contains("200"))
        XCTAssertTrue(tlsText.contains("X-VeriCarry-Protection: localb-tls"))
        let cleartextResponse = Self.rawHTTPGet(
            port: lanPort, tlsOptions: nil, timeout: 5)
        let cleartextText = cleartextResponse.flatMap {
            String(data: $0, encoding: .utf8)
        } ?? ""
        XCTAssertFalse(
            cleartextText.contains("HTTP/1.1 200"),
            "the LAN listener must not serve plaintext HTTP"
        )

        // The separate plaintext listener remains reachable only on loopback
        // and is explicitly marked; it preserves existing local API/MCP clients.
        let localResponse = Self.rawHTTPGet(
            port: compatibilityPort, tlsOptions: nil, timeout: 15)
        let localText = String(data: try XCTUnwrap(localResponse), encoding: .utf8) ?? ""
        XCTAssertTrue(localText.contains("200"))
        XCTAssertTrue(localText.contains(
            "X-VeriCarry-Protection: unprotected-by-LOCALB"))
    }
    @MainActor
    func testLANModeUsesSingleTLSPortForLoopbackAndLAN() async throws {
        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(store.keychainPath)

        let sharedPort = randomPort()
        let server = makeServer(port: sharedPort, bindHost: "0.0.0.0")
        server.configureLOCALBTransport(identity: identity)
        defer { server.stop() }

        // With no compatibility port configured, startup waits for the one TLS
        // listener. The wildcard-bound listener also accepts loopback peers.
        try await server.startAndWaitUntilReady(timeout: .seconds(5))

        let spkiHex = identity.spkiSHA256Hex
        let localTLSResponse = await Task.detached(priority: .userInitiated) {
            Self.rawHTTPGet(
                port: sharedPort,
                tlsOptions: Self.pinnedClientOptions(spkiHex: spkiHex),
                timeout: 15
            )
        }.value
        let tlsText = String(
            data: try XCTUnwrap(localTLSResponse),
            encoding: .utf8
        ) ?? ""
        XCTAssertTrue(tlsText.contains("200"), "loopback TLS on the shared port must succeed")
        XCTAssertTrue(tlsText.contains("X-VeriCarry-Protection: localb-tls"))

        let cleartextResponse = await Task.detached(priority: .userInitiated) {
            Self.rawHTTPGet(
                port: sharedPort, tlsOptions: nil, timeout: 5
            )
        }.value
        let cleartextText = cleartextResponse.flatMap {
            String(data: $0, encoding: .utf8)
        } ?? ""
        XCTAssertFalse(
            cleartextText.contains("HTTP/1.1 200"),
            "the shared LAN listener must not serve plaintext HTTP"
        )
    }

    @MainActor
    func testSecureLoopbackPrimaryListenerFailureAbortsRuntimeReadiness() async throws {
        let primaryPort = randomPort()
        let blocker = try await makeBlockingListener(port: primaryPort)
        defer { blocker.cancel() }

        let compatibilityPort = randomPort(excluding: primaryPort)
        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(store.keychainPath)

        let server = makeServer(port: primaryPort, bindHost: "127.0.0.1")
        server.configureLOCALBTransport(
            identity: identity,
            plaintextCompatibilityPort: Int(compatibilityPort)
        )
        defer { server.stop() }

        // The compatibility listener can become ready, but it must not mask
        // an asynchronously failed primary TLS listener on a secure loopback
        // bind. Runtime readiness belongs to the primary endpoint when it was
        // successfully constructed.
        do {
            try await server.startAndWaitUntilReady(timeout: .seconds(5))
            XCTFail("secure loopback startup must fail when its primary TLS listener cannot bind")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    @MainActor
    func testLoopbackCompatibilityBindFailureAbortsRuntimeReadiness() async throws {
        let compatibilityPort = randomPort()
        let blocker = try await makeBlockingListener(port: compatibilityPort)
        defer { blocker.cancel() }

        let store = makeTransportStore()
        let identity = try store.loadOrCreate()
        LOCALBTestIsolation.assertKeychainLanded(store.keychainPath)
        let lanPort = randomPort(excluding: compatibilityPort)
        let server = makeServer(port: lanPort, bindHost: "0.0.0.0")
        server.configureLOCALBTransport(
            identity: identity,
            plaintextCompatibilityPort: Int(compatibilityPort)
        )
        defer { server.stop() }

        // Port construction may succeed while Network.framework reports the
        // occupied loopback port asynchronously. Either failure must prevent
        // the Runtime from reporting itself ready.
        do {
            try await server.startAndWaitUntilReady(timeout: .seconds(5))
            XCTFail("a Runtime must not report ready without its local inference listener")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }
    func testLoopbackCompatibilitySurvivesMissingLANIdentity() throws {
        let lanPort = randomPort()
        let compatibilityPort = randomPort(excluding: lanPort)
        let server = makeServer(port: lanPort, bindHost: "0.0.0.0")
        server.configureLOCALBSecurityMode(.secure)
        server.recordLOCALBTransportFailure(
            .transportIdentityMissing,
            plaintextCompatibilityPort: Int(compatibilityPort)
        )

        // No TLS identity: the LAN port remains closed, while the explicitly
        // configured local API/MCP endpoint remains loopback-only and usable.
        try server.start()
        defer { server.stop() }

        let localResponse = Self.rawHTTPGet(
            port: compatibilityPort, tlsOptions: nil, timeout: 15)
        let localText = String(
            data: try XCTUnwrap(localResponse),
            encoding: .utf8
        ) ?? ""
        XCTAssertTrue(localText.contains("HTTP/1.1 200"))
        XCTAssertTrue(localText.contains(
            "X-VeriCarry-Protection: unprotected-by-LOCALB"))

        let lanPlaintextResponse = Self.rawHTTPGet(
            port: lanPort, tlsOptions: nil, timeout: 3)
        let lanPlaintextText = lanPlaintextResponse.flatMap {
            String(data: $0, encoding: .utf8)
        } ?? ""
        XCTAssertFalse(
            lanPlaintextText.contains("HTTP/1.1 200"),
            "missing LOCALB identity must never expose plaintext on the LAN port"
        )
    }

}
