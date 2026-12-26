import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Round-14 boundaries of the IS retrieval write path: which rows a resolution
/// may retire or reinstate, which state may advance a demand, what a replay
/// must match, and what an incomplete source-item claim does.
final class InformationDemandChainBoundaryTests: ESISDatabaseTestCase {

    private func recordRetrieval(
        _ db: ESISDatabase, id: String,
        sessionID: String? = "s-a", continuityID: String? = nil,
        clientIdentityID: String? = ESISDatabase.ownerNamespace,
        requestIdentity: String? = "req-a", query: String = "same question",
        stateID: String? = nil, rootIDs: [String] = [], includeChat: Bool = false,
        payload: String? = nil,
        sourceBindings: [ESISDatabase.SourceBinding] = [],
        sourceItemScopes: [ESISDatabase.SourceItemScopeObservation] = []
    ) throws -> ESISDatabase.InformationRetrievalCommit {
        try db.recordInformationRetrieval(.init(
            demandID: id, stateID: stateID, sessionID: sessionID,
            continuityID: continuityID, clientIdentityID: clientIdentityID,
            requestIdentity: requestIdentity, query: query,
            rootIDs: rootIDs, includeChat: includeChat, inputDigest: id,
            payload: Data((payload ?? "{\"result\":\"\(id)\"}").utf8),
            hitCount: 0, itemIDs: [], inputs: [],
            sourceBindings: sourceBindings, sourceItemScopes: sourceItemScopes))
    }

    /// Two calls that carry no request identity cannot be attributed to one
    /// request, so neither may retire the other. `request_identity IS ?` with
    /// NULL on both sides used to match every identity-less row.
    func testTwoIdentityLessRequestsDoNotSupersedeEachOther() throws {
        let (url, db) = try open("demand-no-request-identity")
        defer { db.close(); cleanup(url) }

        try recordRetrieval(db, id: "demand-one", requestIdentity: nil)
        try recordRetrieval(db, id: "demand-two", requestIdentity: nil)
        XCTAssertEqual(try db.informationDemand(demandID: "demand-one")?.state, "RESOLVED")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-two")?.state, "RESOLVED")

        // With an identity the supersede rule still retires the older row.
        try recordRetrieval(db, id: "demand-three", requestIdentity: "req-x")
        try recordRetrieval(db, id: "demand-four", requestIdentity: "req-x")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-three")?.state, "SUPERSEDED")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-four")?.state, "RESOLVED")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-one")?.state, "RESOLVED")
    }

    /// A demand id is content-addressed and guessable. Reinstating another
    /// scope's row used to flip its state and then supersede the caller's own
    /// chain: refused now, with nothing written.
    func testReinstateRefusesAnotherRequestScopeAndLeavesTheChainAlone() throws {
        let (url, db) = try open("demand-reinstate-scope")
        defer { db.close(); cleanup(url) }

        try recordRetrieval(db, id: "demand-a1", sessionID: "s-a", requestIdentity: "req-a")
        try recordRetrieval(db, id: "demand-a2", sessionID: "s-a", requestIdentity: "req-a")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-a1")?.state, "SUPERSEDED")
        try recordRetrieval(db, id: "demand-b1", sessionID: "s-b", requestIdentity: "req-b")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-b1")?.state, "RESOLVED")

        let refused = try db.reinstateSupersededDemand(
            demandID: "demand-a1", sessionID: "s-b",
            clientIdentityID: ESISDatabase.ownerNamespace,
            requestIdentity: "req-b", query: "same question")
        XCTAssertFalse(refused)
        XCTAssertEqual(try db.informationDemand(demandID: "demand-a1")?.state, "SUPERSEDED")
        XCTAssertEqual(
            try db.informationDemand(demandID: "demand-b1")?.state, "RESOLVED",
            "a refused reinstate must not retire the caller's own head")

        // The owning scope may reinstate it; the head it displaced retires.
        let reinstated = try db.reinstateSupersededDemand(
            demandID: "demand-a1", sessionID: "s-a",
            clientIdentityID: ESISDatabase.ownerNamespace,
            requestIdentity: "req-a", query: "same question")
        XCTAssertTrue(reinstated)
        XCTAssertEqual(try db.informationDemand(demandID: "demand-a1")?.state, "RESOLVED")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-a2")?.state, "SUPERSEDED")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-b1")?.state, "RESOLVED")
    }

    /// Same rule one level down: a row keyed by continuity belongs to that
    /// continuity, not to another one that happens to reuse the session id.
    func testReinstateRefusesAnotherContinuityScope() throws {
        let (url, db) = try open("demand-reinstate-continuity")
        defer { db.close(); cleanup(url) }

        try recordRetrieval(db, id: "demand-c1", sessionID: "s-1",
                            continuityID: "C-1", clientIdentityID: nil,
                            requestIdentity: "req-c")
        try recordRetrieval(db, id: "demand-c2", sessionID: "s-1",
                            continuityID: "C-1", clientIdentityID: nil,
                            requestIdentity: "req-c")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-c1")?.state, "SUPERSEDED")

        let refused = try db.reinstateSupersededDemand(
            demandID: "demand-c1", sessionID: "s-1", continuityID: "C-2",
            clientIdentityID: nil, requestIdentity: "req-c", query: "same question")
        XCTAssertFalse(refused)
        XCTAssertEqual(try db.informationDemand(demandID: "demand-c1")?.state, "SUPERSEDED")
    }

    /// A demand written for one state is not advanced by a settlement of
    /// another state; the advancement row stays unwritten.
    func testAdvancementRefusesADemandBoundToAnotherState() throws {
        let (url, db) = try open("advance-state-binding")
        defer { db.close(); cleanup(url) }

        let retrieval = try recordRetrieval(
            db, id: "demand-state", sessionID: "s-state",
            requestIdentity: "req-state", stateID: "S-A")
        try db.recordExecutionState(
            id: "S-B", parentID: nil, modelIdentity: "reference-model",
            position: 1, continuationID: "C-1", anchor: "a1",
            lifecycle: "saved", createdAt: Date())
        let settled = try SettlementAuthority.authorize(
            generatedText: "the exit is north",
            contractJSON: InformationLoop.chatResultContractJSON,
            verifiedBindings: [:])
        let producer = try db.recordNativeSettlement(settled, stateID: "S-B")

        XCTAssertThrowsError(try db.recordInformationAdvancement(.init(
            demandID: "demand-state", stateID: "S-B", settlementID: producer,
            retrievalSettlementID: retrieval.retrievalSettlementID,
            actions: ["test"], result: Data("{}".utf8)))) { error in
            XCTAssertEqual(
                error as? ESISDatabase.InformationDemandError,
                .demandStateMismatch(
                    demandID: "demand-state", demandStateID: "S-A",
                    settlementStateID: "S-B"))
        }
        XCTAssertEqual(try db.count("information_advancements"), 0)
        XCTAssertEqual(try db.informationDemand(demandID: "demand-state")?.state, "RESOLVED")
    }

    /// One demand id names one immutable evaluation, scope included: a replay
    /// that changed the root set or the chat flag is a conflict, not a no-op.
    func testReplayWithAnotherRootOrChatScopeIsRefused() throws {
        let (url, db) = try open("retrieval-replay-scope")
        defer { db.close(); cleanup(url) }

        let first = try recordRetrieval(
            db, id: "demand-replay", rootIDs: ["work"], includeChat: false)
        let exact = try recordRetrieval(
            db, id: "demand-replay", rootIDs: ["work", "work"], includeChat: false)
        XCTAssertEqual(exact, first, "an exact replay is still a write-free no-op")

        let conflicts: [(String, [String], Bool)] = [
            ("wider roots", ["work", "other"], false),
            ("narrower roots", [], false),
            ("chat scope", ["work"], true),
        ]
        for (label, roots, includeChat) in conflicts {
            XCTAssertThrowsError(try recordRetrieval(
                db, id: "demand-replay", rootIDs: roots, includeChat: includeChat)) { error in
                XCTAssertEqual(
                    error as? ESISDatabase.InformationDemandError,
                    .retrievalPayloadConflict(
                        demandID: "demand-replay",
                        existingSHA256: first.resultSHA256,
                        requestedSHA256: first.resultSHA256),
                    label)
            }
        }
        XCTAssertEqual(
            try db.informationDemand(demandID: "demand-replay")?.rootIDs, ["work"],
            "the stored scope is unchanged by the refused replays")
    }

    /// Naming an item but leaving one of its fields out is refused rather than
    /// silently recorded as a weaker file-level binding.
    func testIncompleteItemMetadataIsRefusedInsteadOfDowngraded() throws {
        let (url, db) = try open("binding-partial-item")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("contract amount 100\n", to: root, name: "contract.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        let digest = try XCTUnwrap(
            try db.settledFileRows(rootID: "work").first?.digest)

        let partials: [ESISDatabase.SourceBinding] = [
            .init(rootID: "work", relativePath: "contract.md",
                  expectedDigest: digest, itemKey: "scope-v2:k:0"),
            .init(rootID: "work", relativePath: "contract.md",
                  expectedDigest: digest, itemKey: "scope-v2:k:0",
                  itemKeyword: "[\"contract\"]", itemContent: "contract amount 100"),
            .init(rootID: "work", relativePath: "contract.md",
                  expectedDigest: digest, itemKey: "scope-v2:k:0",
                  itemKeyword: "[\"contract\"]", itemContent: "",
                  itemLocator: "file:work/contract.md#line:1"),
            .init(rootID: "work", relativePath: "contract.md",
                  expectedDigest: digest, itemLocator: "file:work/contract.md#line:1"),
        ]
        for (index, partial) in partials.enumerated() {
            XCTAssertThrowsError(try recordRetrieval(
                db, id: "demand-partial-\(index)", sourceBindings: [partial])) { error in
                guard let databaseError = error as? ESISDatabase.DatabaseError,
                      case .sql(let detail) = databaseError else {
                    return XCTFail("expected a refusal, got: \(error)")
                }
                XCTAssertTrue(detail.contains("incomplete source item metadata"), detail)
            }
        }
        XCTAssertEqual(try db.count("settlement_bindings"), 0,
                       "a refused retrieval leaves no binding behind")
        XCTAssertEqual(try db.count("information_demands"), 0)

        // A complete item claim and the legacy no-item claim both still work.
        let complete = try recordRetrieval(
            db, id: "demand-partial-complete",
            sourceBindings: [.init(
                rootID: "work", relativePath: "contract.md", expectedDigest: digest,
                itemKey: "scope-v2:k:0", itemKeyword: "[\"contract\"]",
                itemContent: "contract amount 100",
                itemLocator: "file:work/contract.md#line:1")])
        XCTAssertEqual(
            try db.settlementSourceItemBindings(
                settlementID: complete.retrievalSettlementID).count, 1)
        let legacy = try recordRetrieval(
            db, id: "demand-partial-legacy",
            sourceBindings: [.init(
                rootID: "work", relativePath: "contract.md",
                binding: "content", expectedDigest: digest)])
        XCTAssertEqual(
            try db.settlementSourceItemBindings(
                settlementID: legacy.retrievalSettlementID).count, 0)
        XCTAssertEqual(try rawText(url, """
        SELECT COUNT(*) FROM settlement_bindings
         WHERE settlement_id='\(legacy.retrievalSettlementID)';
        """), "1")
    }

    /// Absent items are retired in one reproducible order — by source item id —
    /// not in whatever order the query plan handed back.
    func testAbsentItemsAreRetiredInSourceItemIDOrder() throws {
        let (url, db) = try open("scope-absent-order")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("contract amount 100\n", to: root, name: "contract.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        let digest = try XCTUnwrap(
            try db.settledFileRows(rootID: "work").first?.digest)
        let dependencyID = try db.externalSourceDependencyID(
            rootID: "work", relativePath: "contract.md")
        let keywordIdentity = String(repeating: "ab", count: 32)
        // Insertion order and item-key order both differ from source-item-id
        // order, so only an explicit ORDER BY produces the sorted sequence.
        try rawExec(url, """
        INSERT INTO external_source_items(
            source_item_id, dependency_id, item_key, created_at)
        VALUES('si-b', '\(dependencyID)', 'scope-v2:\(keywordIdentity):0', '2026-01-01T00:00:00Z'),
              ('si-a', '\(dependencyID)', 'scope-v2:\(keywordIdentity):1', '2026-01-01T00:00:00Z');
        """)

        _ = try recordRetrieval(
            db, id: "demand-absent-order", query: "contract",
            sourceItemScopes: [.init(
                rootID: "work", relativePath: "contract.md", expectedDigest: digest,
                keywordIdentity: keywordIdentity, itemKeyword: "[\"contract\"]",
                presentItemKeys: [])])

        let order = try rawText(url, """
        SELECT group_concat(dependency_id, '|') FROM (
            SELECT dependency_id FROM is_dependency_entries
             WHERE reason='source-item-absent' ORDER BY append_order);
        """)
        XCTAssertEqual(order, "source-item:si-a|source-item:si-b")
    }
}
