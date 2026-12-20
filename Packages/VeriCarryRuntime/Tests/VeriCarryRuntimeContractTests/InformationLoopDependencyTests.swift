import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Settled-demand dependency suite: invalidation by cited files and transitive
/// closures, stale physical input, stable external source identity, independent
/// consumed-item revisions, and source re-read/absence semantics.
final class InformationLoopDependencyTests: ESISDatabaseTestCase {

    // MARK: - Goal step 4: a settled demand's file dependency is real

    /// The demand that cited a physical file must carry a source binding, so a
    /// later content change of that file invalidates exactly that demand's
    /// settlement — and nothing a sibling file produced.
    func testSettledDemandIsInvalidatedOnlyByTheFileItCited() throws {
        let (url, db) = try open("demand-closure")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("omega appears here", to: root, name: "a.md")
        try write("zeta appears here", to: root, name: "b.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        // The request identity is the demand's lifecycle: without one, each
        // call is its own request even though the knowledge stays shared.
        let omega = try loop.resolve(.init(
            requestIdentity: "omega-request", query: "omega", includeChat: false))
        let zeta = try loop.resolve(.init(
            requestIdentity: "zeta-request", query: "zeta", includeChat: false))
        XCTAssertEqual(omega.hits.map(\.itemID), ["file:work/a.md"])
        XCTAssertEqual(zeta.hits.map(\.itemID), ["file:work/b.md"])

        func bindings(_ settlementID: String, _ file: String) -> String {
            (try? rawText(url, """
            SELECT COUNT(*) FROM settlement_bindings b \
            JOIN external_files f ON f.file_id=b.source_file_id AND f.root_id=b.source_root_id \
            WHERE b.settlement_id='\(settlementID)' AND f.relative_path='\(file)';
            """)) ?? "ERR"
        }
        // The edge exists, and it is local: omega cites a.md only.
        XCTAssertEqual(bindings(omega.retrievalSettlementID, "a.md"), "1")
        XCTAssertEqual(bindings(omega.retrievalSettlementID, "b.md"), "0")

        // Dependency unchanged → the settled retrieval is legitimately reused.
        let again = try loop.resolve(.init(
            requestIdentity: "omega-request", query: "omega", includeChat: false))
        XCTAssertTrue(again.reused)
        XCTAssertEqual(again.demandID, omega.demandID)

        // A root scan observes changed file bytes, but item validity is not
        // guessed from the whole-file digest. The old result remains available
        // until the agent re-reads the query scope and compares the consumed item.
        try write("omega appears here, revised", to: root, name: "a.md")
        let report = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        XCTAssertEqual(report.invalidatedSettlements, 0)
        XCTAssertEqual(try rawText(url, """
        SELECT validity FROM settlement_current_validity WHERE settlement_id='\(omega.retrievalSettlementID)';
        """), "valid")
        XCTAssertNotNil(try db.informationRetrievalPayload(demandID: omega.demandID))

        let after = try loop.resolve(.init(
            requestIdentity: "omega-request", query: "omega", includeChat: false))
        XCTAssertFalse(after.reused)
        XCTAssertNotEqual(after.demandID, omega.demandID)
        XCTAssertEqual(after.hits.first?.lineText, "omega appears here, revised")
        XCTAssertEqual(try rawText(url, """
        SELECT validity FROM settlement_current_validity WHERE settlement_id='\(omega.retrievalSettlementID)';
        """), "invalid", "only the item re-observation invalidates the pinned result")
        XCTAssertEqual(try rawText(url, """
        SELECT validity FROM settlement_current_validity WHERE settlement_id='\(zeta.retrievalSettlementID)';
        """), "valid", "an unrelated item remains valid")
        XCTAssertNil(try db.informationRetrievalPayload(demandID: omega.demandID))
    }

    /// A model turn that consumed a settled retrieval is downstream of that
    /// retrieval, so a source-file change must invalidate the turn's own
    /// settlement too — otherwise the next ES would restore a conclusion whose
    /// evidence no longer exists.
    func testModelTurnDerivedFromCitedFileIsInvalidatedByTransitiveClosure() throws {
        let (url, db) = try open("closure-transitive")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("omega distance 5.6m", to: root, name: "a.md")
        try write("zeta distance 9.1m", to: root, name: "b.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        func turn(query: String, text: String, state: String) throws -> (String, String) {
            let resolution = try loop.resolve(.init(query: query, includeChat: false))
            let id = try loop.settleTurn(
                generatedText: text, resolution: resolution, stateID: state,
                parentStateID: nil, position: 0, modelIdentity: "model-a",
                identity: .init(model: "m", tokenizer: "t"), sessionID: "s1",
                summaryQuery: query).settlementID
            return (id, resolution.demandID)
        }
        let (omegaTurn, omegaDemand) = try turn(
            query: "omega", text: "omega is 5.6m", state: "S-omega")
        let (zetaTurn, zetaDemand) = try turn(
            query: "zeta", text: "zeta is 9.1m", state: "S-zeta")
        let omegaRetrieval = try rawText(url, """
        SELECT retrieval_settlement_id FROM information_advancements \
        WHERE settlement_id='\(omegaTurn)';
        """)
        XCTAssertFalse(omegaRetrieval.isEmpty)

        XCTAssertEqual(
            try db.citableSettlementSummaries(sessionID: nil).map(\.settlementID)
                .filter { $0 == omegaTurn || $0 == zetaTurn }.count, 2)
        XCTAssertNotNil(try db.informationRetrievalPayload(demandID: omegaDemand))
        XCTAssertNotNil(try db.informationRetrievalPayload(demandID: zetaDemand))

        try write("omega distance 7.2m", to: root, name: "a.md")
        let report = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)

        // Root scan only observed file-level bytes; it did not re-extract the
        // consumed keyword item, so it cannot yet classify the item as changed.
        XCTAssertEqual(report.invalidatedSettlements, 0)
        XCTAssertEqual(try rawText(url, """
        SELECT validity FROM settlement_current_validity WHERE settlement_id='\(omegaRetrieval)';
        """), "valid")
        XCTAssertEqual(try rawText(url, """
        SELECT validity FROM settlement_current_validity WHERE settlement_id='\(omegaTurn)';
        """), "valid")
        XCTAssertNotNil(try db.informationRetrievalPayload(demandID: omegaDemand))

        // A successful re-read of that keyword scope observes the changed item
        // and invalidates its retrieval plus the model turn that consumed it.
        let omegaReobserved = try loop.resolve(.init(
            requestIdentity: "omega-after-source-update",
            query: "omega", includeChat: false))
        XCTAssertEqual(omegaReobserved.hits.first?.lineText, "omega distance 7.2m")
        XCTAssertEqual(try rawText(url, """
        SELECT validity FROM settlement_current_validity WHERE settlement_id='\(omegaRetrieval)';
        """), "invalid")
        XCTAssertEqual(try rawText(url, """
        SELECT validity FROM settlement_current_validity WHERE settlement_id='\(omegaTurn)';
        """), "invalid", "a conclusion built from changed evidence does not stay citable")
        XCTAssertEqual(try rawText(url, """
        SELECT validity FROM settlement_current_validity WHERE settlement_id='\(zetaTurn)';
        """), "valid", "an unrelated turn keeps its validity")

        // The demand-side view has to flip with the authoritative row: readers
        // that key on retrieval_settlements.status alone must not keep
        // advertising the invalidated demand as reusable.
        XCTAssertEqual(try rawText(url, """
        SELECT status FROM retrieval_settlements \
        WHERE bridged_settlement_id='\(omegaRetrieval)';
        """), "invalidated")
        let zetaRetrieval = try rawText(url, """
        SELECT retrieval_settlement_id FROM information_advancements \
        WHERE settlement_id='\(zetaTurn)';
        """)
        XCTAssertEqual(try rawText(url, """
        SELECT status FROM retrieval_settlements \
        WHERE bridged_settlement_id='\(zetaRetrieval)';
        """), "valid", "an unrelated demand stays reusable")

        XCTAssertNil(
            try db.informationRetrievalPayload(demandID: omegaDemand),
            "an invalidated demand must not hand its payload to a reuser")
        XCTAssertNotNil(try db.informationRetrievalPayload(demandID: zetaDemand))

        XCTAssertFalse(
            try db.citableSettlementSummaries(sessionID: nil).map(\.settlementID)
                .contains(omegaTurn))
        XCTAssertTrue(
            try db.citableSettlementSummaries(sessionID: nil).map(\.settlementID)
                .contains(zetaTurn))
    }

    func testStalePhysicalInputForcesNewDemandAndIsNotCited() throws {
        let (url, db) = try open("stale")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("needle", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        let first = try loop.resolve(.init(query: "needle", includeChat: false))
        XCTAssertEqual(first.hits.count, 1)

        try write("needle changed but unsettled", to: root, name: "a.md")
        let second = try loop.resolve(.init(query: "needle", includeChat: false))
        XCTAssertNotEqual(second.demandID, first.demandID)
        XCTAssertEqual(second.staleItemIDs, ["file:work/a.md"])
        XCTAssertTrue(second.hits.isEmpty, "stale bytes must never be cited")
        XCTAssertFalse(second.reused)
    }
    func testStableExternalSourceIDSurvivesExplicitMoveAndCopyGetsNewID() throws {
        let (url, db) = try open("stable-source-move-copy")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("same bytes", to: root, name: "old.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)

        let originalID = try db.externalSourceDependencyID(
            rootID: "work", relativePath: "old.md")

        // Same bytes at a new path are a copy unless the agent explicitly
        // declares the existing identity to have moved there.
        try write("same bytes", to: root, name: "copy.md")
        try write("same bytes", to: root, name: "renamed.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        let copyID = try db.externalSourceDependencyID(
            rootID: "work", relativePath: "copy.md")
        let provisionalRenameID = try db.externalSourceDependencyID(
            rootID: "work", relativePath: "renamed.md")
        XCTAssertNotEqual(copyID, originalID,
                          "a byte-identical copy must not inherit source identity")
        XCTAssertNotEqual(provisionalRenameID, originalID,
                          "a newly observed path starts with its own provisional identity")

        try db.moveExternalSourceDependency(
            dependencyID: originalID,
            toRootID: "work",
            toRelativePath: "renamed.md",
            reason: "agent-confirmed-rename")
        XCTAssertEqual(
            try db.externalSourceDependencyID(
                rootID: "work", relativePath: "renamed.md"),
            originalID,
            "an explicitly confirmed move preserves dependency identity")

        let history = try db.externalSourceLocationHistory(dependencyID: originalID)
        XCTAssertEqual(history.map(\.action), ["attach", "detach", "attach"])
        XCTAssertEqual(history.last?.relativePath, "renamed.md")
        XCTAssertEqual(history.last?.reason, "agent-confirmed-rename")
        let provisionalHistory = try db.externalSourceLocationHistory(
            dependencyID: provisionalRenameID)
        XCTAssertEqual(provisionalHistory.map(\.action), ["attach", "detach"])
        XCTAssertTrue(provisionalHistory.last?.reason.contains("superseded-by-explicit-move") == true)

        // Root removal records a detach snapshot, but does not delete source
        // identity/location history. Re-registering that path is a new source;
        // only an explicit move can carry the previous dependency ID forward.
        try db.removeRoot(rootID: "work")
        let afterRemoval = try db.externalSourceLocationHistory(dependencyID: originalID)
        XCTAssertEqual(afterRemoval.last?.action, "detach")
        XCTAssertEqual(afterRemoval.last?.relativePath, "renamed.md")
        try db.indexExternalFile(
            rootID: "work", relativePath: "renamed.md", kind: "md",
            size: 10, modifiedAt: nil,
            contentDigest: NativeSHA256.hexDigest(Data("same bytes".utf8)))
        let reintroducedID = try db.externalSourceDependencyID(
            rootID: "work", relativePath: "renamed.md")
        XCTAssertNotEqual(reintroducedID, originalID)
        XCTAssertEqual(
            try db.externalSourceLocationHistory(dependencyID: originalID).count, 4,
            "the removed root must not erase the previous location history")
    }

    func testInformationRetrievalRecordsIndependentConsumedItemRevisions() throws {
        let (url, db) = try open("source-item-revisions")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write(
            "contract amount 100\ncontract term 12 months\n",
            to: root, name: "contract.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        let fileDependencyID = try db.externalSourceDependencyID(
            rootID: "work", relativePath: "contract.md")
        XCTAssertEqual(try db.dependencyHistory(fileDependencyID).count, 1)
        XCTAssertEqual(
            try db.dependencyHistory("file:work/contract.md"), [],
            "new file observations must not append path-derived dependency IDs")
        let loop = InformationLoop(database: db)

        let first = try loop.resolve(.init(
            requestIdentity: "source-item-first",
            query: "contract",
            includeChat: false))
        XCTAssertEqual(first.hits.count, 2)
        let firstBindings = try db.settlementSourceItemBindings(
            settlementID: first.retrievalSettlementID)
        XCTAssertEqual(firstBindings.count, 2)
        XCTAssertEqual(Set(firstBindings.map(\.dependencyID)), Set([fileDependencyID]))
        XCTAssertEqual(Set(firstBindings.map(\.sourceItemID)).count, 2)
        XCTAssertEqual(Set(firstBindings.map(\.itemKeyword)), Set(["[\"contract\"]"]))
        XCTAssertEqual(try rawText(url, """
        SELECT COUNT(*) FROM settlement_bindings
         WHERE settlement_id='\(first.retrievalSettlementID)'
           AND source_dependency_id='\(fileDependencyID)';
        """), "2", "each consumed item binding must retain the stable file dependency ID")
        let firstHitByDigest = Dictionary(
            uniqueKeysWithValues: first.hits.map {
                (NativeSHA256.hexDigest(Data($0.lineText.utf8)), $0.lineText)
            })
        for binding in firstBindings {
            let consumedText = try XCTUnwrap(firstHitByDigest[binding.itemDigest])
            XCTAssertEqual(try db.readObject(binding.itemContentAddress), Data(consumedText.utf8))
            XCTAssertEqual(binding.revision, 1)
            XCTAssertEqual(
                try db.dependencyHistory("source-item:\(binding.sourceItemID)").count, 1)
        }

        // A second, independent retrieval of the same item content reuses the
        // source_item_id and does not append a redundant dependency revision.
        let repeated = try loop.resolve(.init(
            requestIdentity: "source-item-repeat",
            query: "contract",
            includeChat: false))
        let repeatedBindings = try db.settlementSourceItemBindings(
            settlementID: repeated.retrievalSettlementID)
        XCTAssertEqual(Set(repeatedBindings.map(\.sourceItemID)),
                       Set(firstBindings.map(\.sourceItemID)))
        for binding in firstBindings {
            XCTAssertEqual(
                try db.dependencyHistory("source-item:\(binding.sourceItemID)").count, 1)
        }

        // Only the second consumed item changes. Its stable item identity advances
        // to revision 2; the first item's identical snippet remains revision 1.
        try write(
            "contract amount 100\ncontract term 18 months\n",
            to: root, name: "contract.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        let changed = try loop.resolve(.init(
            requestIdentity: "source-item-changed",
            query: "contract",
            includeChat: false))
        let changedBindings = try db.settlementSourceItemBindings(
            settlementID: changed.retrievalSettlementID)
        XCTAssertEqual(try db.dependencyHistory(fileDependencyID).count, 2,
                       "the file-level dependency revision remains path-independent")
        XCTAssertEqual(Set(changedBindings.map(\.sourceItemID)),
                       Set(firstBindings.map(\.sourceItemID)))
        for binding in changedBindings {
            let history = try db.dependencyHistory("source-item:\(binding.sourceItemID)")
            let firstBinding = try XCTUnwrap(
                firstBindings.first { $0.sourceItemID == binding.sourceItemID })
            let expectedCount = binding.itemDigest == firstBinding.itemDigest ? 1 : 2
            XCTAssertEqual(history.count, expectedCount)
            XCTAssertEqual(binding.revision, expectedCount)
        }
    }
    func testChangedConsumedItemInvalidatesOnlyItsOwnSettlementClosure() throws {
        let (url, db) = try open("source-item-local-invalidation")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write(
            "contract amount 100\ncontract term 12 months\n",
            to: root, name: "contract.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        let loop = InformationLoop(database: db)

        let amount = try loop.resolve(.init(
            requestIdentity: "amount-reference", query: "amount", includeChat: false))
        let term = try loop.resolve(.init(
            requestIdentity: "term-reference", query: "term", includeChat: false))
        XCTAssertEqual(amount.hits.count, 1)
        XCTAssertEqual(term.hits.count, 1)
        let amountItem = try XCTUnwrap(
            db.settlementSourceItemBindings(settlementID: amount.retrievalSettlementID).first)
        let termItem = try XCTUnwrap(
            db.settlementSourceItemBindings(settlementID: term.retrievalSettlementID).first)
        XCTAssertNotEqual(amountItem.sourceItemID, termItem.sourceItemID)
        XCTAssertEqual(
            try rawText(url, """
            SELECT validity FROM settlement_current_validity
             WHERE settlement_id='\(amount.retrievalSettlementID)';
            """), "valid")
        XCTAssertEqual(
            try rawText(url, """
            SELECT validity FROM settlement_current_validity
             WHERE settlement_id='\(term.retrievalSettlementID)';
            """), "valid")

        // The file bytes changed, but the amount item did not. File-level
        // reconciliation must not invalidate either new item-scoped binding.
        try write(
            "contract amount 100\ncontract term 18 months\n",
            to: root, name: "contract.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        XCTAssertEqual(
            try rawText(url, """
            SELECT validity FROM settlement_current_validity
             WHERE settlement_id='\(amount.retrievalSettlementID)';
            """), "valid")
        XCTAssertEqual(
            try rawText(url, """
            SELECT validity FROM settlement_current_validity
             WHERE settlement_id='\(term.retrievalSettlementID)';
            """), "valid")

        // The actual retrieval observes the changed term item. Only the
        // term-pinned settlement and its dependents are invalidated.
        let termUpdated = try loop.resolve(.init(
            requestIdentity: "term-reference-updated", query: "term", includeChat: false))
        let updatedItem = try XCTUnwrap(
            db.settlementSourceItemBindings(settlementID: termUpdated.retrievalSettlementID).first)
        XCTAssertEqual(updatedItem.sourceItemID, termItem.sourceItemID)
        XCTAssertEqual(updatedItem.revision, 2)
        XCTAssertEqual(
            try rawText(url, """
            SELECT validity FROM settlement_current_validity
             WHERE settlement_id='\(term.retrievalSettlementID)';
            """), "invalid")
        XCTAssertEqual(
            try rawText(url, """
            SELECT validity FROM settlement_current_validity
             WHERE settlement_id='\(amount.retrievalSettlementID)';
            """), "valid")
    }
    func testVerifiedSourceReReadMarksPreviouslyConsumedItemAbsent() throws {
        let (url, db) = try open("source-item-absent")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("contract term 12 months\n", to: root, name: "contract.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        let loop = InformationLoop(database: db)

        let first = try loop.resolve(.init(
            requestIdentity: "term-consumer-first",
            query: "term",
            includeChat: false))
        XCTAssertEqual(first.hits.count, 1)
        let firstBinding = try XCTUnwrap(
            db.settlementSourceItemBindings(settlementID: first.retrievalSettlementID).first)
        let itemDependencyID = "source-item:\(firstBinding.sourceItemID)"
        XCTAssertEqual(try db.dependencyHistory(itemDependencyID).count, 1)
        XCTAssertEqual(
            try db.settlementValidity(first.retrievalSettlementID), "valid")

        // The file is readable and its changed bytes are explicitly observed.
        // The next query scope contains no matching item, so only the old item
        // receives an ABSENT revision and its settlement closure is revoked.
        try write("contract amount 100\n", to: root, name: "contract.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        let second = try loop.resolve(.init(
            requestIdentity: "term-consumer-after-absence",
            query: "term",
            includeChat: false))
        XCTAssertTrue(second.hits.isEmpty)
        XCTAssertEqual(second.changedSourceIDs, [])
        XCTAssertEqual(second.unavailableSourceIDs, [])

        let history = try db.dependencyHistory(itemDependencyID)
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(history.last?.reason, "source-item-absent")
        XCTAssertEqual(try db.settlementValidity(first.retrievalSettlementID), "invalid")
        XCTAssertEqual(try db.settlementValidity(second.retrievalSettlementID), "valid")
        XCTAssertNotNil(try db.informationRetrievalPayload(demandID: second.demandID))
    }

    func testUnavailableSourceDoesNotCreateItemAbsentRevision() throws {
        let (url, db) = try open("source-item-unavailable-no-absence")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("contract.md")
        try write("contract term 12 months\n", to: root, name: "contract.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        let loop = InformationLoop(database: db)
        let first = try loop.resolve(.init(
            requestIdentity: "term-before-unavailable",
            query: "term", includeChat: false))
        let firstBinding = try XCTUnwrap(
            db.settlementSourceItemBindings(settlementID: first.retrievalSettlementID).first)
        let itemDependencyID = "source-item:\(firstBinding.sourceItemID)"

        try FileManager.default.removeItem(at: file)
        let unavailable = try loop.resolve(.init(
            requestIdentity: "term-during-unavailable",
            query: "term", includeChat: false))
        XCTAssertTrue(unavailable.hits.isEmpty)
        XCTAssertEqual(unavailable.unavailableSourceIDs, ["file:work/contract.md"])
        XCTAssertTrue(unavailable.changedSourceIDs.isEmpty)
        XCTAssertEqual(try db.dependencyHistory(itemDependencyID).count, 1)
        XCTAssertEqual(try db.settlementValidity(first.retrievalSettlementID), "valid")
    }
    func testReadableNonTextReplacementMarksPriorTextItemsAbsent() throws {
        let (url, db) = try open("source-became-binary")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("contract.md")
        try write("contract term 12 months\n", to: root, name: "contract.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        let first = try loop.resolve(.init(
            requestIdentity: "term-before-binary",
            query: "term", includeChat: false))
        XCTAssertEqual(first.hits.count, 1)
        let itemBinding = try XCTUnwrap(
            db.settlementSourceItemBindings(settlementID: first.retrievalSettlementID).first)
        let sourceDependencyID = itemBinding.dependencyID
        let itemDependencyID = "source-item:\(itemBinding.sourceItemID)"
        XCTAssertEqual(try db.dependencyHistory(itemDependencyID).count, 1)

        // This is a successful full-file read, but the new bytes are no longer
        // UTF-8 text. Every previously consumed textual item from this source is
        // therefore absent; this is not the same as a missing/unavailable file.
        try Data([0xFF, 0xFE, 0x00, 0x7F]).write(to: file)
        let report = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        XCTAssertEqual(report.invalidatedSettlements, 1)
        XCTAssertEqual(try db.settlementValidity(first.retrievalSettlementID), "invalid")

        let fileHistory = try db.dependencyHistory(sourceDependencyID)
        XCTAssertEqual(fileHistory.count, 2)
        let itemHistory = try db.dependencyHistory(itemDependencyID)
        XCTAssertEqual(itemHistory.count, 2)
        XCTAssertEqual(itemHistory.last?.reason, "source-became-non-text")
    }
}
