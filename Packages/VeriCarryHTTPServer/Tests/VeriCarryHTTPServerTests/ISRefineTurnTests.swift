import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#endif
import XCTest
import VeriCarryInferenceHost
import VeriCarryRuntimeContract
@testable import VeriCarryHTTPServer

/// r2-C: a `/is-refine` round runs the same `prepareInfoTurn → adoptInformationTurn
/// → renderInformationTurn → settleInfoTurn` chain as an ordinary chat turn, but
/// with an empty resolution (no retrieval, no demand).
///
/// The chain was only covered at `InformationLoop.settleTurn` before, so the
/// question "does the empty demand id become a ledger key in adopt/render" had
/// no test answering it. These assertions pin: the refine protocol replaces the
/// consumption contract, no `[Information Space]` block is injected, both
/// resolutions carry an empty demand id, and the settled round adds no
/// `information_demands` / `information_advancements` row while the turn ledger
/// still takes the round.
final class ISRefineTurnTests: XCTestCase {

    private static let sessionPrefix = "is-refine-turn-"

    private var root: URL!
    private var previousTopicSemantics: (@Sendable (String) async throws -> Bool)?

    override func setUpWithError() throws {
#if os(Windows)
        throw XCTSkip(
            "VERICARRY_HOME is a POSIX env override; covered on the macOS and Linux lanes")
#else
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "vericarry-\(Self.sessionPrefix)\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // ManagedPaths resolves per call; point this process's store at the temp root.
        let previousHome = ProcessInfo.processInfo.environment["VERICARRY_HOME"]
        setenv("VERICARRY_HOME", root.path, 1)
        addTeardownBlock {
            if let previousHome {
                setenv("VERICARRY_HOME", previousHome, 1)
            } else {
                unsetenv("VERICARRY_HOME")
            }
            try? FileManager.default.removeItem(at: self.root)
        }

        // The settled round hands itself to the digest drain and the topic queue.
        // Keep both off the network and off any other root.
        guard TurnDigestScheduler.resetQueueForTesting() else {
            throw XCTSkip("a previous test left a live digest worker")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefusingURLProtocol.self]
        TurnDigestScheduler.completeSession = URLSession(configuration: configuration)
        TurnDigestScheduler.idleQuietPeriodForTesting = 0
        TurnDigestScheduler.admissionLivenessForTesting = nil
        previousTopicSemantics = TurnDigestScheduler.processTopicSemantics
        TurnDigestScheduler.processTopicSemantics = { _ in false }
        addTeardownBlock { [previousTopicSemantics] in
            TurnDigestScheduler.processTopicSemantics = previousTopicSemantics ?? { _ in false }
            TurnDigestScheduler.completeSession = .shared
        }
#endif
    }

    private final class RefusingURLProtocol: URLProtocol {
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

    private func makeServer() -> HTTPServer {
        HTTPServer(
            port: 0,
            modelId: "is-refine-turn-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "refine reply", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage in this test")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage in this test")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true })
    }

    func testRefineRoundPreparesAndSettlesWithoutADemand() async throws {
        let server = makeServer()
        let session = "\(Self.sessionPrefix)\(UUID().uuidString)"
        let command = "/is-refine 全库"
        let messages: [JSONValue] = [
            .object(["role": .string("user"), "content": .string(command)])
        ]
        let json: [String: Any] = [
            "model": "is-refine-turn-test-model",
            "messages": [["role": "user", "content": command]],
            "session_id": session,
        ]

        let prepared = try server.prepareInfoTurn(
            json: json, headers: [:], agentId: nil, messages: messages, sessionID: session)

        let turn = try XCTUnwrap(prepared.turn, "a refine round is still an ordinary turn")
        let opening = prepared.messages.first?.object?["content"]?.messageText ?? ""
        XCTAssertTrue(opening.hasPrefix(ISRefineProtocol.marker), opening)
        XCTAssertTrue(opening.contains("mode=全库"), opening)
        XCTAssertFalse(opening.contains(ISConsumptionProtocol.marker), opening)
        XCTAssertFalse(
            prepared.messages.contains {
                ($0.object?["content"]?.messageText ?? "").contains("[Information Space]")
            },
            "a refine round does not consume the old store: no block is injected")

        // refinementResolution(): both sides of the settle rebind are the empty resolution.
        XCTAssertEqual(turn.renderedResolution.demandID, "")
        XCTAssertEqual(turn.renderedResolution.retrievalSettlementID, "")
        XCTAssertEqual(turn.candidateResolution?.demandID ?? "", "")
        XCTAssertEqual(turn.candidateResolution?.resultSHA256 ?? "", "")

        let db = try ESISDatabase(url: ManagedPaths.databaseURL)
        defer { db.close() }
        XCTAssertEqual(try db.count("information_demands"), 0, "adopt minted no demand")
        XCTAssertEqual(
            try db.count("chat_messages"), 1, "adopt appended the pending user row")

        let job = try server.settleInfoTurn(
            turn, assistantText: "已读取规则块，准备写 plan。", completion: .complete)
        XCTAssertNotNil(job, "the settled refine round is handed to the digest drain")
        let drained = await TurnDigestScheduler.waitForDrainIdleForTesting(timeout: 10)
        XCTAssertTrue(drained, "digest drain finished")
        let topicsIdle = await TurnDigestScheduler.waitForTopicsIdleForTesting(timeout: 10)
        XCTAssertTrue(topicsIdle, "topic queue finished")

        XCTAssertEqual(try db.count("information_demands"), 0, "a refine round mints no demand")
        XCTAssertEqual(
            try db.count("information_advancements"), 0,
            "an empty demand id advances nothing")
        XCTAssertEqual(try db.count("retrieval_settlements"), 0)
        XCTAssertEqual(try db.count("settlements"), 1, "the answer is still settled")
        XCTAssertEqual(
            try db.count("chat_messages"), 2, "user + assistant rows, nothing else")
        let ledger = try db.turnLedger(sessionID: session)
        XCTAssertEqual(ledger.entered, 1, "the round took turn 1")
        XCTAssertEqual(ledger.highest, 1)
        XCTAssertEqual(ledger.missing, [])
        XCTAssertEqual(try db.count("session_turn_highwater"), 1, "the mark follows the ledger")
        XCTAssertEqual(try db.count("turn_digests"), 1, "the digest still lands")
    }
}
