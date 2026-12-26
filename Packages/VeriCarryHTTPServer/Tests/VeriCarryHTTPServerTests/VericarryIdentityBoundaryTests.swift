import Foundation
import XCTest
import VeriCarryRuntimeContract
@testable import VeriCarryHTTPServer

/// Round-15 test gap: the ingress identity matrix and the settlement visibility
/// rule had no direct tests. Both are pure decisions over the credential and
/// the stored identity, so they are pinned here without a listener.
final class VericarryIdentityBoundaryTests: XCTestCase {

    private var url: URL!
    private var db: ESISDatabase!
    private let token = String(repeating: "k", count: 43)
    private var clientID: String { SettlementIdentityBinding.digest(token) }

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-identity-\(UUID().uuidString).sqlite3")
        db = try ESISDatabase(url: url)
        try db.runMigrations()
        try db.registerClientIdentity(clientID)
        db.close()
    }

    override func tearDownWithError() throws {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: url.path + suffix))
        }
        db = nil; url = nil
    }

    private func resolve(
        authorization: String?, loopback: Bool, tls: Bool
    ) throws -> String {
        try HTTPServer.resolveHTTPClientIdentity(
            authorizationHeader: authorization,
            isLoopbackPeer: loopback, isTLS: tls, databaseURL: url)
    }

    func testLoopbackWithoutCredentialIsOwner() throws {
        XCTAssertEqual(
            try resolve(authorization: nil, loopback: true, tls: false),
            ESISDatabase.ownerNamespace)
    }

    func testLoopbackPlaceholderKeyStaysOwner() throws {
        XCTAssertEqual(
            try resolve(authorization: "Bearer nokey", loopback: true, tls: false),
            ESISDatabase.ownerNamespace)
    }

    func testLoopbackRegisteredTokenIsThatClientNotOwner() throws {
        XCTAssertEqual(
            try resolve(authorization: "Bearer \(token)", loopback: true, tls: false),
            clientID)
    }

    func testLoopbackUnregisteredTokenFailsClosed() {
        let stranger = String(repeating: "z", count: 43)
        XCTAssertThrowsError(
            try resolve(authorization: "Bearer \(stranger)", loopback: true, tls: false))
    }

    func testPlainRemoteTransportIsRefusedEvenWithAValidToken() {
        XCTAssertThrowsError(
            try resolve(authorization: "Bearer \(token)", loopback: false, tls: false)) { error in
            guard case HTTPServer.HTTPServerError.clientTransportNotTrusted = error else {
                return XCTFail("expected clientTransportNotTrusted, got \(error)")
            }
        }
    }

    func testTLSRemoteWithoutCredentialIsRefused() {
        XCTAssertThrowsError(
            try resolve(authorization: nil, loopback: false, tls: true)) { error in
            guard case HTTPServer.HTTPServerError.clientAuthenticationRequired = error else {
                return XCTFail("expected clientAuthenticationRequired, got \(error)")
            }
        }
    }

    func testTLSRemoteWithRegisteredBearerIsThatClient() throws {
        XCTAssertEqual(
            try resolve(authorization: "Bearer \(token)", loopback: false, tls: true),
            clientID)
    }

    func testTLSRemoteWithUnregisteredBearerFailsClosed() {
        let stranger = String(repeating: "z", count: 43)
        XCTAssertThrowsError(
            try resolve(authorization: "Bearer \(stranger)", loopback: false, tls: true)) { error in
            guard case HTTPServer.HTTPServerError.clientCredentialRejected = error else {
                return XCTFail("expected clientCredentialRejected, got \(error)")
            }
        }
    }

    // MARK: - Settlement visibility

    func testMissingSettlementIsNeverVisible() {
        // A missing id and an invisible id must give the same answer, or the
        // Owner's legacy exception becomes an existence oracle.
        XCTAssertFalse(HTTPServer.settlementIsVisible(
            to: ESISDatabase.ownerNamespace, storedClientIdentityID: nil, settlementExists: false))
        XCTAssertFalse(HTTPServer.settlementIsVisible(
            to: clientID, storedClientIdentityID: clientID, settlementExists: false))
    }

    func testOwnerReadsOwnAndLegacyNullIdentityOnly() {
        XCTAssertTrue(HTTPServer.settlementIsVisible(
            to: ESISDatabase.ownerNamespace, storedClientIdentityID: ESISDatabase.ownerNamespace,
            settlementExists: true))
        XCTAssertTrue(HTTPServer.settlementIsVisible(
            to: ESISDatabase.ownerNamespace, storedClientIdentityID: nil, settlementExists: true))
        XCTAssertFalse(HTTPServer.settlementIsVisible(
            to: ESISDatabase.ownerNamespace, storedClientIdentityID: clientID,
            settlementExists: true))
    }

    func testClientReadsOnlyItsOwnNamespace() {
        XCTAssertTrue(HTTPServer.settlementIsVisible(
            to: clientID, storedClientIdentityID: clientID, settlementExists: true))
        XCTAssertFalse(HTTPServer.settlementIsVisible(
            to: clientID, storedClientIdentityID: nil, settlementExists: true))
        XCTAssertFalse(HTTPServer.settlementIsVisible(
            to: clientID, storedClientIdentityID: ESISDatabase.ownerNamespace,
            settlementExists: true))
        XCTAssertFalse(HTTPServer.settlementIsVisible(
            to: clientID, storedClientIdentityID: String(repeating: "b", count: 64),
            settlementExists: true))
    }

    func testInternalNilRequesterKeepsHistoricalVisibility() {
        XCTAssertTrue(HTTPServer.settlementIsVisible(
            to: nil, storedClientIdentityID: clientID, settlementExists: true))
    }
}
