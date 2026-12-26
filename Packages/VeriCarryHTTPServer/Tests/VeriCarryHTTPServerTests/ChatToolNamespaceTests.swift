import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import VeriCarryRuntimeContract
@testable import VeriCarryHTTPServer

/// Round-16 boundary: the deleted MCP facade used to namespace `session_id`
/// before tool dispatch (26ce7751); its removal (05e76772) left the HTTP door
/// passing caller-named sessions straight to the DB, so a Client could write
/// rounds into — and correct rows of — an Owner session. The tool entrance now
/// applies the same `scopedClientSessionID` rule the model API uses.
final class ChatToolNamespaceTests: XCTestCase {

    private var url: URL!
    private let clientID = String(repeating: "a", count: 64)
    private var scopedPrefix: String { "mcp-\(clientID)-" }

    /// The digest scheduler must never reach a live endpoint from a test.
    private final class NoNetworkProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-chat-ns-\(UUID().uuidString).sqlite3")
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        db.close()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoNetworkProtocol.self]
        TurnDigestScheduler.completeSession = URLSession(configuration: config)
    }

    override func tearDownWithError() throws {
        TurnDigestScheduler.completeSession = .shared
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: url.path + suffix))
        }
        url = nil
    }

    private func round(
        session: String?, request: String, as clientIdentityID: String?
    ) throws -> [String: Any] {
        var arguments: [String: Any] = [
            "request_id": request, "user": "question \(request)",
            "assistant": "answer \(request)",
        ]
        if let session { arguments["session_id"] = session }
        return try HTTPServer.runChatTool(
            name: "vericarry_chat_round", arguments: arguments,
            databaseURL: url, clientIdentityID: clientIdentityID)
    }

    private func correct(
        session: String?, request: String, as clientIdentityID: String?
    ) throws -> [String: Any] {
        var arguments: [String: Any] = [
            "request_id": request, "text": "corrected", "reason": "fix",
            "actor": "tester",
        ]
        if let session { arguments["session_id"] = session }
        return try HTTPServer.runChatTool(
            name: "vericarry_chat_correct", arguments: arguments,
            databaseURL: url, clientIdentityID: clientIdentityID)
    }

    private func provenance(session: String, request: String) throws -> Int {
        let db = try ESISDatabase(url: url, createIfNeeded: false)
        defer { db.close() }
        return try db.chatTurnProvenance(sessionID: session, requestID: request).count
    }

    func testClientRoundLandsInItsNamespaceAndKeepsProviderHint() throws {
        let reply = try round(session: "codex-test", request: "r1", as: clientID)
        XCTAssertEqual(reply["session_id"] as? String, scopedPrefix + "codex-test")
        XCTAssertEqual(reply["provider"] as? String, "codex")
        XCTAssertEqual(try provenance(session: scopedPrefix + "codex-test", request: "r1"), 2)
        XCTAssertEqual(try provenance(session: "codex-test", request: "r1"), 0)
    }

    func testOwnerRoundKeepsTheSessionUnscoped() throws {
        let reply = try round(session: "codex-test", request: "r2", as: nil)
        XCTAssertEqual(reply["session_id"] as? String, "codex-test")
        XCTAssertEqual(reply["provider"] as? String, "codex")
        XCTAssertEqual(try provenance(session: "codex-test", request: "r2"), 2)
    }

    func testClientRoundWithoutSessionUsesTheScopedDerivedName() throws {
        let reply = try round(session: nil, request: "r3", as: clientID)
        XCTAssertEqual(
            reply["session_id"] as? String,
            scopedPrefix + "rounds-" + clientID.prefix(8))
    }

    func testClientCannotCorrectAnOwnerRoundByName() throws {
        _ = try round(session: "codex-owner", request: "ro", as: nil)
        XCTAssertThrowsError(
            try correct(session: "codex-owner", request: "ro", as: clientID))
        // The Owner's rows are untouched: both sides still stand.
        XCTAssertEqual(try provenance(session: "codex-owner", request: "ro"), 2)
    }

    func testClientRequestIdLookupNeverCrossesIntoAnotherNamespace() throws {
        _ = try round(session: "codex-owner", request: "ro2", as: nil)
        // No session named: the lookup finds the Owner session, the namespace
        // rule re-scopes it, and no row exists there.
        XCTAssertThrowsError(try correct(session: nil, request: "ro2", as: clientID))
        XCTAssertEqual(try provenance(session: "codex-owner", request: "ro2"), 2)
    }

    func testClientCorrectsItsOwnRoundUnderTheUnscopedName() throws {
        _ = try round(session: "mine", request: "rc", as: clientID)
        let reply = try correct(session: "mine", request: "rc", as: clientID)
        XCTAssertEqual(reply["session_id"] as? String, scopedPrefix + "mine")
    }

    func testClientCorrectsItsOwnRoundByRequestId() throws {
        _ = try round(session: "mine", request: "rc2", as: clientID)
        let reply = try correct(session: nil, request: "rc2", as: clientID)
        XCTAssertEqual(reply["session_id"] as? String, scopedPrefix + "mine")
    }
}
