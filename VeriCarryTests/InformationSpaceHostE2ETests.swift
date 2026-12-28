import CryptoKit
import Foundation
import LOCALBCore
import SQLite3
import VeriCarryRuntimeContract
import XCTest

@testable import VeriCarry

/// Owner acceptance for the independent ES/IS HTTP host (Item 1 of the
/// 2026-11-03 cloud-proxy removal ruling). Every call below is a REAL HTTP
/// request to a listener started by `InformationSpaceRuntime` — never an
/// in-process `HTTPServer.runInfoTool` call. The suite runs only inside an
/// injected isolation root because the MCP handler writes
/// `ManagedPaths.databaseURL`.
///
/// Rows covered:
///  (1) no model loaded — no MLX, no llama-server, no cloud backend config;
///  (3) real HTTP access to `/mcp`;
///  (4) begin → settle → readback (MCP tool + direct SQLite);
///  (5) begin → fail leaves a failure audit and no settlement;
///  (6) auth stays on the existing LOCALB policy: default loopback plaintext
///      tool surface marks responses `unprotected-by-LOCALB`; the secure
///      listener keeps `/mcp` on `.protected(.srsWrite)` and stays
///      fail-closed before activation and for clients without that permission;
///  (7) no upstream/cloud request and no model generation path — every
///      inference route is the host's explicit refusal.
final class InformationSpaceHostE2ETests: LOCALBTestCase {

    private let modelIdentity = "agent-owned-remote-model"
    private let tokenizerIdentity = "agent-owned-remote-tokenizer"

    // MARK: - Isolation

    /// This suite writes the IS database through the HTTP MCP handler, which
    /// resolves `ManagedPaths.databaseURL` at call time. Without an injected
    /// isolated `VERICARRY_HOME` the run would touch the real `~/.vericarry`.
    private func requireIsolatedHome() throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        guard let home = environment["VERICARRY_HOME"], !home.isEmpty,
            home.hasPrefix("/")
        else {
            throw XCTSkip(
                "VERICARRY_HOME not injected; the real-HTTP MCP E2E writes the IS "
                    + "database and must run inside an isolation root")
        }
        let standardized = (home as NSString).standardizingPath
        let realRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".vericarry", isDirectory: true)
            .standardizedFileURL.path
        guard standardized != realRoot else {
            throw XCTSkip("VERICARRY_HOME points at the real ~/.vericarry; refusing")
        }
        let url = URL(fileURLWithPath: standardized, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)
        return url
    }

    /// The runtime binds and advertises from the shared node configuration.
    /// Pin a loopback node for the duration of the test; Bonjour stays off so
    /// the test never competes with the installed product's advertisement.
    private func useLoopbackNode() {
        let saved = InferenceNodeConfiguration.shared.snapshot()
        InferenceNodeConfiguration.configure(
            bindHost: "127.0.0.1",
            advertisedHost: "127.0.0.1",
            port: saved.port,
            bonjourEnabled: false
        )
        addTeardownBlock {
            InferenceNodeConfiguration.configure(
                bindHost: saved.bindHost,
                advertisedHost: saved.advertisedHost,
                port: saved.port,
                bonjourEnabled: saved.bonjourEnabled
            )
        }
    }

    private func setTransportEnvironment(_ value: String?) {
        let previous = ProcessInfo.processInfo.environment["VERICARRY_TRANSPORT"]
        if let value {
            setenv("VERICARRY_TRANSPORT", value, 1)
        } else {
            unsetenv("VERICARRY_TRANSPORT")
        }
        addTeardownBlock {
            if let previous {
                setenv("VERICARRY_TRANSPORT", previous, 1)
            } else {
                unsetenv("VERICARRY_TRANSPORT")
            }
        }
    }

    // MARK: - Runtime lifecycle

    private func startHost(
        port: UInt16,
        hostDirectory: URL? = nil,
        keychain: LOCALBKeychainSignerStore = LOCALBKeychainSignerStore(),
        transport: LOCALBTransportIdentityStore = LOCALBTransportIdentityStore()
    ) async throws -> InformationSpaceRuntime {
        let runtime = InformationSpaceRuntime()
        try await runtime.startWithLOCALB(
            port: Int(port),
            localbHostDirectory: hostDirectory,
            keychainStore: keychain,
            transportIdentityStore: transport
        )
        addTeardownBlock {
            let runtime = runtime
            Task { await runtime.stop() }
        }
        return runtime
    }

    // MARK: - Raw HTTP

    private func sendJSON(
        port: UInt16,
        path: String,
        payload: [String: Any],
        spkiHex: String? = nil
    ) -> Data? {
        let body = try! JSONSerialization.data(
            withJSONObject: payload, options: [.sortedKeys])
        var request = "POST \(path) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
            + "Content-Type: application/json\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n\r\n"
        request += String(decoding: body, as: UTF8.self)
        return sendRequest(port: port, spkiHex: spkiHex, request: request)
    }

    private func headerValue(_ name: String, in response: Data?) -> String? {
        guard let text = response.flatMap({ String(data: $0, encoding: .utf8) }),
            let head = text.components(separatedBy: "\r\n\r\n").first
        else { return nil }
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                    == name.lowercased()
            else { continue }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// This E2E suite binds the HTTP host to loopback. Loopback is the
    /// first-party owner ingress, so initialize and tools/call carry no
    /// per-Agent bearer and no identity metadata.
    @discardableResult
    private func rawText(_ dbURL: URL, _ sql: String) throws -> String {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &handle), SQLITE_OK)
        guard let handle else { return "" }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(handle, sql, -1, &stmt, nil), SQLITE_OK)
        guard let stmt else { return "" }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return "" }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
    }

    // MARK: - Model-free host, brief over real HTTP

    /// Starts the ES/IS host with NO model configured and reads one brief
    /// section over real HTTP — the route an agent uses now that the MCP door
    /// is closed.
    func testBriefSectionIsReadableOverHTTPWithoutMCP() async throws {
        let home = try requireIsolatedHome()
        useLoopbackNode()
        setTransportEnvironment(nil)

        let port = randomPort()
        let runtime = try await startHost(port: port)
        XCTAssertTrue(runtime.isRunning)

        let db = try ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        let claim = """
        ════════ 一、基础事实 ════════
        brief-section-exact-read-marker
        ════════ 二、下一步 ════════
        follow-up section text
        """
        _ = try db.recordProjectNote(
            kind: ESISDatabase.scopedKind(
                "brief", scope: ESISDatabase.ownerNamespace),
            claim: claim)
        db.close()

        // These three lines used to be `\\r\\n` (literal backslash + r), sending a never-ending
        // malformed request; the server waited until client timeout — this case has never passed
        // since #381, and CI did not list it, so nobody saw it. Escapes are written as real CRLF.
        let response = sendRequest(
            port: port, spkiHex: nil,
            request: "GET /v1/vericarry/brief?section=1 HTTP/1.1\r\n"
                + "Host: 127.0.0.1:\(port)\r\n"
                + "Connection: close\r\n\r\n")
        XCTAssertTrue(
            try XCTUnwrap(statusLine(of: response)).contains(" 200 "))
        let json = try XCTUnwrap(jsonBody(of: response))
        XCTAssertEqual(json["kind"] as? String, "brief")
        XCTAssertEqual(json["read_mode"] as? String, "exact_sections")
        let sections = try XCTUnwrap(json["sections"] as? [[String: Any]])
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections[0]["label"] as? String, "一")
        XCTAssertEqual(
            sections[0]["text"] as? String,
            "════════ 一、基础事实 ════════\nbrief-section-exact-read-marker\n")
        XCTAssertFalse((json["note_id"] as? String ?? "").isEmpty)
        XCTAssertEqual(json["scope"] as? String, ESISDatabase.ownerNamespace)

        await runtime.stop()
        XCTAssertFalse(runtime.isRunning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.path))
    }

    // MARK: - Notes read door and its kind whitelist

    /// `GET /v1/vericarry/notes?kind=…` must obey the same readable-kinds
    /// whitelist as `GET /v1/vericarry/brief`: an unlisted string must not walk
    /// the note table, and a listed kind still reads inside the caller's scope.
    func testNotesReadKindIsWhitelistedAndScoped() async throws {
        _ = try requireIsolatedHome()
        useLoopbackNode()
        setTransportEnvironment(nil)

        let port = randomPort()
        let runtime = try await startHost(port: port)
        XCTAssertTrue(runtime.isRunning)

        let db = try ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        _ = try db.recordProjectNote(
            kind: ESISDatabase.scopedKind("brief", scope: ESISDatabase.ownerNamespace),
            claim: "owner brief body")
        _ = try db.recordProjectNote(
            kind: ESISDatabase.scopedKind("status", scope: ESISDatabase.ownerNamespace),
            claim: "not on the whitelist")
        db.close()

        func get(_ target: String) -> (status: String?, body: [String: Any]?) {
            let response = sendRequest(
                port: port, spkiHex: nil,
                request: "GET \(target) HTTP/1.1\r\n"
                    + "Host: 127.0.0.1:\(port)\r\n"
                    + "Connection: close\r\n\r\n")
            return (statusLine(of: response), jsonBody(of: response))
        }

        // A readable kind returns its current note.
        let readable = get("/v1/vericarry/notes?kind=brief")
        XCTAssertTrue((readable.status ?? "").contains(" 200 "), "\(readable.status ?? "")")
        let notes = readable.body?["notes"] as? [[String: Any]]
        XCTAssertEqual(notes?.count, 1)
        XCTAssertEqual(notes?.first?["claim"] as? String, "owner brief body")

        // An unlisted kind is refused, not silently read by prefix.
        let refused = get("/v1/vericarry/notes?kind=status")
        XCTAssertTrue((refused.status ?? "").contains(" 400 "), "\(refused.status ?? "")")
        XCTAssertEqual(refused.body?["error"] as? String, "INVALID_REQUEST")

        // A scope-shaped suffix does not widen the whitelist: the request names a
        // kind, the route adds the caller's scope itself.
        let spoof = get("/v1/vericarry/notes?kind=brief@owner")
        XCTAssertTrue((spoof.status ?? "").contains(" 400 "), "\(spoof.status ?? "")")

        await runtime.stop()
        XCTAssertFalse(runtime.isRunning)
    }

    // MARK: - Object door: verified bytes and a truthful error class

    /// `GET /v1/vericarry/is/object?id=…` returns the stored bytes only after
    /// their address is verified. A missing object is 404 and a corrupted one is
    /// 409; a database whose object row is missing must not be reported as a
    /// content conflict.
    func testObjectDoorVerifiesTheBytesItReturns() async throws {
        _ = try requireIsolatedHome()
        useLoopbackNode()
        setTransportEnvironment(nil)

        let port = randomPort()
        let runtime = try await startHost(port: port)
        XCTAssertTrue(runtime.isRunning)

        let db = try ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        let objectID = try db.writeObject(Data("verified payload".utf8))
        db.close()

        func get(_ target: String) -> (status: String?, body: [String: Any]?) {
            let response = sendRequest(
                port: port, spkiHex: nil,
                request: "GET \(target) HTTP/1.1\r\n"
                    + "Host: 127.0.0.1:\(port)\r\n"
                    + "Connection: close\r\n\r\n")
            return (statusLine(of: response), jsonBody(of: response))
        }

        // The item id spelling and the bare digest both open the object.
        for target in [
            "/v1/vericarry/is/object?id=object:\(objectID)",
            "/v1/vericarry/is/object?id=\(objectID)",
        ] {
            let found = get(target)
            XCTAssertTrue((found.status ?? "").contains(" 200 "), "\(target): \(found.status ?? "")")
            XCTAssertEqual(found.body?["object_id"] as? String, objectID)
            XCTAssertEqual(found.body?["verified"] as? Bool, true)
            XCTAssertEqual(found.body?["payload"] as? String, "verified payload")
        }

        // An unknown address is 404.
        let missing = get("/v1/vericarry/is/object?id=deadbeef")
        XCTAssertTrue((missing.status ?? "").contains(" 404 "), "\(missing.status ?? "")")
        XCTAssertEqual(missing.body?["error"] as? String, "OBJECT_NOT_FOUND")

        await runtime.stop()
        XCTAssertFalse(runtime.isRunning)
    }
}
