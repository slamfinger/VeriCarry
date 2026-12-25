import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// The gate that decides whether a turn may be served from an already-settled
/// answer instead of a model call. Integrity failures reject (generate); a
/// stale freshness/lineage still serves the produced answer, with risk notices.
final class InformationReuseTests: XCTestCase {

    private var url: URL!
    private var db: ESISDatabase!
    private var loop: InformationLoop!

    private let identity = SettlementIdentityBinding.Identity(
        model: "reference-model", tokenizer: "reference-tokenizer")
    private let query = "where is the exit"

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-reuse-\(UUID().uuidString).sqlite3")
        db = try ESISDatabase(url: url)
        loop = InformationLoop(database: db)
        try db.runMigrations()
    }

    override func tearDownWithError() throws {
        db?.close()
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: url.path + suffix))
        }
        db = nil; loop = nil; url = nil
    }

    /// One answered turn, exactly as the chat path settles it: resolve creates
    /// the demand and retrieval settlement, settleTurn records the answer and the
    /// advancement that ties the two together.
    @discardableResult
    private func settleAnsweredTurn(
        sessionID: String = "info-a", stateID: String = "S-1",
        answer: String = "the exit is north"
    ) throws -> InformationLoop.Resolution {
        let exclusions = try loop.answerReuseExclusions(
            sessionID: sessionID, query: query)
        let resolution = try loop.resolve(.init(
            sessionID: sessionID, query: query, includeChat: true,
            chatSessionIDs: [], excludeItemIDs: exclusions,
            excludedChatSessionIDs: [sessionID], limit: 5))
        XCTAssertFalse(resolution.demandID.isEmpty)
        XCTAssertFalse(resolution.retrievalSettlementID.isEmpty)
        // Match the product order: resolve first, then commit the user/assistant
        // chat rows and settle the generated answer against that exact demand.
        let userID = try db.appendChatMessage(
            sessionID: sessionID, role: "user", content: query,
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: sessionID, userMessageID: userID, assistantText: answer,
            model: nil, createdAt: Date())
        _ = try loop.settleTurn(
            generatedText: answer, resolution: resolution,
            stateID: stateID, parentStateID: nil, position: 1,
            modelIdentity: identity.model, identity: identity,
            sessionID: sessionID, summaryQuery: query)
        return resolution
    }

    private func currentReuseResolution(
        sessionID: String = "info-a"
    ) throws -> InformationLoop.Resolution {
        let exclusions = try loop.answerReuseExclusions(
            sessionID: sessionID, query: query)
        return try loop.resolve(.init(
            sessionID: sessionID, query: query, includeChat: true,
            chatSessionIDs: [], excludeItemIDs: exclusions,
            excludedChatSessionIDs: [sessionID], limit: 5))
    }

    private func corruptObject(_ objectID: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "InformationReuseTests", code: Int(openRC))
        }
        defer { sqlite3_close_v2(handle) }
        // The source object table is write-once (ABORT trigger): drop the trigger, change bytes,
        // matching real disk corruption that bypasses SQL; byte count unchanged, CHECK still holds.
        let sql = """
        DROP TRIGGER IF EXISTS is_objects_append_only_update;
        UPDATE is_objects SET content=x'00', byte_size=1 WHERE object_id='\(objectID)';
        """
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        guard rc == SQLITE_OK, sqlite3_changes(handle) == 1 else {
            let message = error.map { String(cString: $0) } ?? "sqlite rc=\(rc)"
            if let error { sqlite3_free(error) }
            throw NSError(
                domain: "InformationReuseTests", code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func replaceSettlementPayloadObject(
        settlementID: String, objectID: String
    ) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "InformationReuseTests", code: Int(openRC))
        }
        defer { sqlite3_close_v2(handle) }
        let sql = """
        UPDATE settlements SET payload_object_id='\(objectID)'
         WHERE settlement_id='\(settlementID)';
        """
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        guard rc == SQLITE_OK, sqlite3_changes(handle) == 1 else {
            let message = error.map { String(cString: $0) } ?? "sqlite rc=\(rc)"
            if let error { sqlite3_free(error) }
            throw NSError(
                domain: "InformationReuseTests", code: Int(rc),
                userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    func testInformationRetrievalPayloadPropagatesCorruptObjectRead() throws {
        let resolution = try loop.resolve(.init(
            sessionID: "info-a", query: query, includeChat: false, limit: 5))
        let receipt = try XCTUnwrap(try db.settlementReceipt(resolution.retrievalSettlementID))
        let objectID = try XCTUnwrap(receipt.payloadObjectID)
        try corruptObject(objectID)

        XCTAssertThrowsError(try db.informationRetrievalPayload(demandID: resolution.demandID),
                             "a corrupt retrieval object is a persistence failure, not a cache miss")
    }


    func testReusableAnswerPropagatesCorruptSettlementObjectRead() throws {
        let resolution = try settleAnsweredTurn()
        let answer = try XCTUnwrap(try db.answeredDemand(sessionID: "info-a", query: query))
        let receipt = try XCTUnwrap(try db.settlementReceipt(answer.answerSettlementID))
        let objectID = try XCTUnwrap(receipt.payloadObjectID)
        try corruptObject(objectID)

        XCTAssertThrowsError(try loop.reusableAnswer(
            sessionID: "info-a",
            query: query,
            identity: identity),
            "a corrupt answer receipt is a persistence error, not a cache miss")
    }

    func testAnswerReuseExclusionsRejectReceiptWithoutAnswerContent() throws {
        _ = try settleAnsweredTurn()
        let answer = try XCTUnwrap(try db.answeredDemand(sessionID: "info-a", query: query))
        let malformedObjectID = try db.writeObject(Data("{}".utf8))
        try replaceSettlementPayloadObject(
            settlementID: answer.answerSettlementID, objectID: malformedObjectID)

        XCTAssertThrowsError(try loop.answerReuseExclusions(
            sessionID: "info-a", query: query),
            "an answered demand with an unreadable receipt shape must not silently re-enter chat rows")
    }

    /// t9 option 3 (self-reference exclusion): a tool loop commits its question
    /// and narration mid-demand without settling. Those rows are the demand's own
    /// output, not new knowledge — excluding them keeps the candidate (and thus the
    /// frozen KV prefix) byte-stable across continuation legs. Before this fix the
    /// unanswered early-return left them in, every leg's retrieval drifted, refresh
    /// rewrote the frozen block, and the prefix cold-prefilled (accept11:
    /// frozenRefresh=1 per leg, commonPrefix 681B, ttft 2.4-3.1s). External
    /// information must still move the demand so the reuse gate stays fail-closed.
    func testUnansweredOwnQuestionAndNarrationAreExcludedAndDoNotDriftTheDemand() throws {
        let session = "info-loop"
        let before = try loop.resolve(.init(
            sessionID: session, query: query, includeChat: true,
            chatSessionIDs: [], excludeItemIDs: [], limit: 5))

        // The turn commits its own question + tool-loop narration but settles
        // nothing (the producedToolCalls path): no answered demand exists.
        let userID = try db.appendChatMessage(
            sessionID: session, role: "user", content: query,
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: session, userMessageID: userID,
            assistantText: "I will look for the exit now.", model: nil, createdAt: Date())
        XCTAssertNil(try db.answeredDemand(sessionID: session, query: query),
                     "the tool loop has not settled an answer")

        let exclusions = try loop.answerReuseExclusions(sessionID: session, query: query)
        for row in try db.chatIndexRows(sessionIDs: [session]) {
            XCTAssertTrue(exclusions.contains(row.itemID),
                          "the demand's own \(row.role) row must be excluded even unanswered: \(row.itemID)")
        }
        let after = try loop.resolve(.init(
            sessionID: session, query: query, includeChat: true,
            chatSessionIDs: [], excludeItemIDs: exclusions, limit: 5))
        XCTAssertEqual(after.demandID, before.demandID,
                       "own question + narration must not drift the demand (KV prefix stability)")

        // Genuine external information still moves the demand (#7 freshness).
        let externalUser = try db.appendChatMessage(
            sessionID: "info-loop-external", role: "user",
            content: "The exit location changed", model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: "info-loop-external", userMessageID: externalUser,
            assistantText: "The exit is now in the east wing.", model: nil, createdAt: Date())
        let moved = try loop.resolve(.init(
            sessionID: session, query: query, includeChat: true,
            chatSessionIDs: [], excludeItemIDs: exclusions, limit: 5))
        XCTAssertNotEqual(moved.demandID, before.demandID,
                          "external information must still change the demand")
    }

    /// build21 acceptance (session 95841d, 2026-11-23): prior turns from the
    /// injecting session were re-injected as external settled fragments. By
    /// turns 7/8, 11-12 of 30 fragments were the session's own Q&A/digests,
    /// framing a new question as already answered. Exclude the whole session;
    /// external sessions must still affect the demand freshness basis.
    func testPriorTurnsOfInjectingSessionAreExcludedFromInjection() throws {
        let session = "info-self"
        let priorUser = try db.appendChatMessage(
            sessionID: session, role: "user", content: "where is the exit in the old wing",
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: session, userMessageID: priorUser,
            assistantText: "the exit in the old wing is north", model: nil, createdAt: Date())
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 1,
            digest: "where is the exit in the old wing — the exit is north", keywords: "exit north")

        let exclusions = try loop.answerReuseExclusions(sessionID: session, query: query)
        for row in try db.chatIndexRows(sessionIDs: [session]) {
            XCTAssertTrue(exclusions.contains(row.itemID),
                          "own prior chat row must be excluded: \(row.itemID)")
        }
        XCTAssertTrue(exclusions.contains("turn:\(session)/1"),
                      "own prior turn digest must be excluded")

        let resolution = try loop.resolve(.init(
            sessionID: session, query: query, includeChat: true,
            chatSessionIDs: [], excludeItemIDs: exclusions, limit: 30))
        for hit in resolution.hits {
            XCTAssertFalse(hit.itemID.hasPrefix("chat:\(session)/"),
                           "self chat fragment leaked into injection: \(hit.itemID)")
            XCTAssertFalse(hit.itemID.hasPrefix("turn:\(session)/"),
                           "self turn digest leaked into injection: \(hit.itemID)")
        }

        // Additional turns from this session do not drift the demand. A new
        // external session still must change it (the preceding test covers that).
        let secondUser = try db.appendChatMessage(
            sessionID: session, role: "user", content: "where is the exit in the new wing",
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: session, userMessageID: secondUser,
            assistantText: "the exit in the new wing is east", model: nil, createdAt: Date())
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 2,
            digest: "where is the exit in the new wing — the exit is east", keywords: "exit east")
        let grownExclusions = try loop.answerReuseExclusions(sessionID: session, query: query)
        let grown = try loop.resolve(.init(
            sessionID: session, query: query, includeChat: true,
            chatSessionIDs: [], excludeItemIDs: grownExclusions, limit: 30))
        XCTAssertEqual(grown.demandID, resolution.demandID,
                       "more self turns must not drift the demand (KV prefix stability)")
    }

    func testExactRepeatInSameScopeIsServableWithoutWritingASettlement() throws {
        let source = try settleAnsweredTurn()
        let current = try currentReuseResolution()
        XCTAssertEqual(current.demandID, source.demandID,
                       "the source answer’s question, answer, and summary do not change its exact-repeat demand")
        let settlementsBefore = try db.count("settlements")

        let reuse = try XCTUnwrap(try loop.reusableAnswer(
            sessionID: "info-a", query: query, identity: identity))
        XCTAssertEqual(reuse.text, "the exit is north")
        XCTAssertEqual(reuse.sessionID, "info-a")
        XCTAssertEqual(reuse.query, query)
        XCTAssertFalse(reuse.settlementID.isEmpty)
        XCTAssertFalse(reuse.demandID.isEmpty)
        XCTAssertEqual(reuse.sourceStateID, "S-1")
        // Serving a reuse is a read: it never adds a settlement of its own.
        XCTAssertEqual(try db.count("settlements"), settlementsBefore)
    }

    /// The handler takes the exclusion snapshot first and reads the demand basis
    /// a moment later. The answer's own chat rows and turn digest commit in that
    /// window on a loaded runner; if they are only excluded by the snapshot they
    /// enter the basis, the exact repeat resolves to a new demand, and the reuse
    /// gate returns "generate" (P0/P1 answer-reuse misses, 2026-12-11). Excluding
    /// the session by predicate must keep the demand identical.
    func testRowCommittedAfterTheExclusionSnapshotDoesNotDriftTheDemand() throws {
        let session = "info-race"
        let snapshot = try loop.answerReuseExclusions(
            sessionID: session, query: query)
        let before = try loop.resolve(.init(
            sessionID: session, query: query, includeChat: true,
            chatSessionIDs: [], excludeItemIDs: snapshot,
            excludedChatSessionIDs: [session], limit: 5))
        XCTAssertFalse(before.demandID.isEmpty)

        let userID = try db.appendChatMessage(
            sessionID: session, role: "user", content: query,
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: session, userMessageID: userID,
            assistantText: "the exit is north", model: nil, createdAt: Date())
        try db.recordTurnDigest(
            sessionID: session, turnIndex: 1,
            digest: "where is the exit — the exit is north", keywords: "exit north")

        let raced = try loop.resolve(.init(
            sessionID: session, query: query, includeChat: true,
            chatSessionIDs: [], excludeItemIDs: snapshot,
            excludedChatSessionIDs: [session], limit: 5))
        XCTAssertEqual(
            raced.demandID, before.demandID,
            "a row of this session committed after the exclusion snapshot must not drift the demand")
        // Negative control: without the predicate the same rows do drift it,
        // so the assertion above is sensitive to the fix rather than vacuous.
        let drifted = try loop.resolve(.init(
            sessionID: session, query: query, includeChat: true,
            chatSessionIDs: [], excludeItemIDs: snapshot, limit: 5))
        XCTAssertNotEqual(
            drifted.demandID, before.demandID,
            "the snapshot alone cannot cover a row that commits after it")
    }


    /// The retrieval demand id hashes this session's own chat watermark, so it
    /// changes on every turn of a live conversation. Reuse is a semantic read of
    /// a settled answer: the question is the same and the settlement chain is
    /// still valid, so the answer stands even though today's basis differs.
    func testChangedCurrentDemandStillServesTheSettledAnswer() throws {
        let original = try settleAnsweredTurn()
        let changed = try loop.resolve(.init(
            sessionID: "info-a",
            requestIdentity: "new-turn-after-scope-change",
            query: query, includeChat: false, limit: 5))

        XCTAssertNotEqual(changed.demandID, original.demandID)
        let reuse = try XCTUnwrap(try loop.reusableAnswer(
            sessionID: "info-a", query: query, identity: identity))
        XCTAssertEqual(reuse.text, "the exit is north")
        XCTAssertEqual(reuse.demandID, original.demandID,
                       "the served answer keeps the demand it was settled under")
    }

    /// New chat rows in another session move the shared-space demand. They are
    /// not a source of the settled answer, so the answer stays servable; a
    /// later settlement for the same question is the one that wins, because the
    /// lookup reads the latest published answer.
    func testSharedChatGrowthKeepsTheAnswerAndReplacementStaysLatest() throws {
        let original = try settleAnsweredTurn()
        XCTAssertEqual(try currentReuseResolution().demandID, original.demandID)

        let externalSession = "new-information-\(UUID().uuidString)"
        let externalUser = try db.appendChatMessage(
            sessionID: externalSession, role: "user",
            content: "The exit location changed", model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: externalSession, userMessageID: externalUser,
            assistantText: "The exit is now in the east wing.",
            model: nil, createdAt: Date())

        let changed = try currentReuseResolution()
        XCTAssertNotEqual(changed.demandID, original.demandID,
                          "new committed information in another session changes shared-space demand")
        let stillServed = try XCTUnwrap(try loop.reusableAnswer(
            sessionID: "info-a", query: query, identity: identity))
        XCTAssertEqual(stillServed.sourceStateID, "S-1",
                       "the older answer is not revoked by unrelated chat growth")

        let replacement = try settleAnsweredTurn(
            sessionID: "info-a", stateID: "S-2",
            answer: "the exit moved to the east wing")
        let stableRepeat = try currentReuseResolution()
        XCTAssertEqual(stableRepeat.demandID, replacement.demandID,
                       "all prior exact answers stay excluded after a replacement is settled")
        let latest = try XCTUnwrap(try loop.reusableAnswer(
            sessionID: "info-a", query: query, identity: identity))
        XCTAssertEqual(latest.sourceStateID, "S-2")
        XCTAssertEqual(latest.text, "the exit moved to the east wing")
    }

    /// Rule 1: nothing was ever answered for this question.
    func testUnansweredDemandIsNotServable() throws {
        try db.recordExecutionState(
            id: "S-1", parentID: nil, modelIdentity: identity.model,
            position: 1, continuationID: "C-1", anchor: "a1",
            lifecycle: "active", createdAt: Date())
        // A demand resolved but never settled: retrieval alone is not an answer.
        let resolution = try loop.resolve(.init(
            sessionID: "info-a", query: query, includeChat: false, limit: 5))

        XCTAssertNil(try loop.reusableAnswer(
            sessionID: "info-a", query: query,
            identity: identity))
    }

    /// Rule 2, revised 2026-12-12: invalidation cascades along the recorded
    /// dependency edge, but a stale chain is a risk, not a deletion. The answer
    /// that was produced still exists and is still served; the notices name the
    /// invalidated upstream so the caller can say the basis moved.
    func testInvalidatedSettlementChainIsStillServedWithRisk() throws {
        let resolution = try settleAnsweredTurn()
        let answer = try XCTUnwrap(
            try db.answeredDemand(sessionID: "info-a", query: query))
        _ = try db.invalidateSettlement(resolution.retrievalSettlementID)
        XCTAssertEqual(
            try db.settlementValidity(answer.answerSettlementID), "invalid")

        let reuse = try XCTUnwrap(try loop.reusableAnswer(
            sessionID: "info-a", query: query,
            identity: identity))
        XCTAssertEqual(reuse.text, "the exit is north")
        XCTAssertFalse(
            reuse.riskNotices.isEmpty,
            "a stale chain must be reported, not silently served as fresh")
        XCTAssertTrue(
            reuse.riskNotices.contains {
                $0.settlementID == resolution.retrievalSettlementID
            },
            "the notice must name the invalidated upstream")
    }

    /// A settlement whose payload no longer matches its digest is a revised
    /// result, not a missing one (R-42): it is reused with a notice.
    func testTamperedAnswerPayloadIsReusedWithNotice() throws {
        _ = try settleAnsweredTurn()
        let answer = try XCTUnwrap(
            try db.answeredDemand(sessionID: "info-a", query: query))
        let zeros = String(repeating: "0", count: 64)
        try execSQL(
            "UPDATE settlements SET payload_digest='\(zeros)' "
                + "WHERE settlement_id='\(answer.answerSettlementID)';")

        let reuse = try XCTUnwrap(try loop.reusableAnswer(
            sessionID: "info-a", query: query,
            identity: identity))
        XCTAssertTrue(
            reuse.riskNotices.contains {
                $0.code == SettlementRiskNotice.payloadDigestMismatch
                    && $0.settlementID == answer.answerSettlementID
            })
    }

    func testAnsweredDemandRechecksSettlementValidityInsideTransaction() throws {
        let turn = try loop.settleTurn(
            generatedText: "the exit is north",
            resolution: nil,
            stateID: "S-ANSWERED-RACE",
            parentStateID: nil,
            position: 1,
            modelIdentity: identity.model,
            identity: identity,
            sessionID: nil,
            summaryQuery: nil)

        // Force the race window: the settlement is valid when the caller starts
        // publishing, but source invalidation commits before the write transaction
        // acquires its lock. Publication must re-read validity under that lock.
        let database = try XCTUnwrap(db)
        database.beforeAnsweredDemandTransactionForTesting = { [weak database] in
            _ = try? database?.invalidateSettlement(turn.settlementID)
        }

        XCTAssertThrowsError(try db.recordAnsweredDemand(
            stateID: turn.stateID,
            sessionID: "info-a",
            query: query,
            settlementID: turn.settlementID,
            actions: ["test"]
        )) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .sql(let detail) = databaseError else {
                return XCTFail("expected invalid-settlement refusal, got: \(error)")
            }
            XCTAssertTrue(detail.contains("not valid"), detail)
        }
        XCTAssertEqual(try db.settlementValidity(turn.settlementID), "invalid")
        XCTAssertNil(try db.answeredDemand(sessionID: "info-a", query: query))
        XCTAssertEqual(try db.count("information_demands"), 0)
    }


    func testAnsweredDemandRejectsSettlementBoundToDifferentState() throws {
        _ = try settleAnsweredTurn()
        let answer = try XCTUnwrap(try db.answeredDemand(sessionID: "info-a", query: query))

        XCTAssertThrowsError(try db.recordAnsweredDemand(
            stateID: "S-WRONG",
            sessionID: "info-other",
            query: query,
            settlementID: answer.answerSettlementID,
            actions: ["test"]
        )) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .sql(let detail) = databaseError else {
                return XCTFail("expected settlement/state mismatch, got: \(error)")
            }
            XCTAssertTrue(detail.contains("bound to state"), detail)
        }
        XCTAssertNil(try db.answeredDemand(sessionID: "info-other", query: query))
    }

    /// A settled answer is a semantic result, not a KV state: producer identity
    /// is provenance, never a reuse condition (P2 §5.32). A different engine —
    /// named differently, differently tokenized, or unnamed — reads the same
    /// settled text, and the consuming model is recorded on the reuse row.
    func testDifferentEngineIdentityStillServesSettledText() throws {
        let source = try settleAnsweredTurn()
        let engines: [(String, SettlementIdentityBinding.Identity)] = [
            ("other model", .init(model: "other-model", tokenizer: identity.tokenizer)),
            ("other tokenizer", .init(model: identity.model, tokenizer: "other-tokenizer")),
            ("unspecified", .init(model: "unspecified", tokenizer: "unspecified")),
            ("absent", .absent),
        ]
        for (label, engine) in engines {
            let reuse = try loop.reusableAnswer(
                sessionID: "info-a", query: query, identity: engine)
            XCTAssertEqual(reuse?.text, "the exit is north", label)
        }
    }

    /// Scope isolation: the same wording in a different information scope is a
    /// different demand and must not be answered from another scope's settlement.
    func testSameQuestionInAnotherScopeIsNotServable() throws {
        let source = try settleAnsweredTurn()

        XCTAssertNil(try loop.reusableAnswer(
            sessionID: "info-b", query: query,
            identity: identity))
        // Case and whitespace are NOT normalized away — only exact repeats reuse.
        XCTAssertNil(try loop.reusableAnswer(
            sessionID: "info-a", query: "Where is the exit?",
            identity: identity))
    }

    /// Root scope is part of the question: the same words resolved against a
    /// different root set must not borrow an answer settled under another set.
    func testSameQuestionUnderAnotherRootScopeIsNotServable() throws {
        _ = try settleAnsweredTurn()
        XCTAssertNotNil(try loop.reusableAnswer(
            sessionID: "info-a", query: query, identity: identity))
        XCTAssertNil(try loop.reusableAnswer(
            sessionID: "info-a", query: query, rootIDs: ["root-other"],
            identity: identity))
    }

    /// A producer that recorded no identity leaves no claim to compare — but it
    /// still leaves a settled result, and that result stays rereadable. The
    /// comparison itself is unchanged; this path simply no longer consults it.
    func testAbsentProducerIdentityStillServesWhileEvaluateBlocks() throws {
        let resolution = try loop.resolve(.init(
            sessionID: "info-a", query: query, includeChat: false, limit: 5))
        _ = try loop.settleTurn(
            generatedText: "the exit is in the east wing", resolution: resolution,
            stateID: "S-absent", parentStateID: nil, position: 1,
            modelIdentity: "unresolved", identity: .absent,
            sessionID: "info-a", summaryQuery: query)

        XCTAssertEqual(try loop.reusableAnswer(
            sessionID: "info-a", query: query,
            identity: .absent)?.text, "the exit is in the east wing")
        XCTAssertEqual(try loop.reusableAnswer(
            sessionID: "info-a", query: query,
            identity: identity)?.text, "the exit is in the east wing")

        // evaluate() still refuses: it remains the comparison a task opts into
        // when it declares identity to be a semantic dependency.
        let absentOnly = SettlementIdentityBinding.evaluate(
            recorded: SettlementIdentityBinding.bindings(for: .absent),
            consumer: .absent)
        XCTAssertEqual(absentOnly.status, .blocked)
        XCTAssertEqual(
            absentOnly.code,
            SettlementIdentityBinding.Refusal.consumerAbsent.rawValue)
        let emptyRecorded = SettlementIdentityBinding.evaluate(
            recorded: [:], consumer: identity)
        XCTAssertEqual(emptyRecorded.status, .blocked)
        XCTAssertEqual(
            emptyRecorded.code,
            SettlementIdentityBinding.Refusal.modelAbsent.rawValue)
    }
    
    func testReuseEventRetryIsIdempotentOnlyForTheSameSourceAndScope() throws {
        let resolution = try settleAnsweredTurn()
        let answer = try XCTUnwrap(try db.answeredDemand(sessionID: "info-a", query: query))
        let first = try db.recordInformationReuse(
            sourceSettlementID: answer.answerSettlementID,
            sourceStateID: "S-1",
            demandID: resolution.demandID,
            sessionID: "info-a",
            query: query)
        let exactRetry = try db.recordInformationReuse(
            sourceSettlementID: answer.answerSettlementID,
            sourceStateID: "S-1",
            demandID: resolution.demandID,
            sessionID: "info-a",
            query: query)
        XCTAssertEqual(exactRetry, first, "an exact retry remains idempotent")

        let other = try loop.settleTurn(
            generatedText: "a different settled value",
            resolution: nil,
            stateID: "S-OTHER",
            parentStateID: nil,
            position: 1,
            modelIdentity: identity.model,
            identity: identity,
            sessionID: nil,
            summaryQuery: nil)
        XCTAssertThrowsError(try db.recordInformationReuse(
            sourceSettlementID: other.settlementID,
            sourceStateID: other.stateID,
            demandID: resolution.demandID,
            sessionID: "info-a",
            query: query)) { error in
                XCTAssertEqual(
                    error as? ESISDatabase.InformationReuseError,
                    .idempotencyConflict(resolution.demandID))
            }

        XCTAssertThrowsError(try db.recordInformationReuse(
            sourceSettlementID: answer.answerSettlementID,
            sourceStateID: "S-1",
            demandID: resolution.demandID,
            sessionID: "different-session",
            query: query)) { error in
                XCTAssertEqual(
                    error as? ESISDatabase.InformationReuseError,
                    .idempotencyConflict(resolution.demandID))
            }
        XCTAssertEqual(try db.informationReuseEvent(demandID: resolution.demandID), first)
    }


    func testReuseEventRejectsSourceStateThatDoesNotOwnSettlement() throws {
        let resolution = try settleAnsweredTurn()
        let answer = try XCTUnwrap(try db.answeredDemand(sessionID: "info-a", query: query))

        XCTAssertThrowsError(try db.recordInformationReuse(
            sourceSettlementID: answer.answerSettlementID,
            sourceStateID: "S-WRONG",
            demandID: resolution.demandID,
            sessionID: "info-a",
            query: query)) { error in
                XCTAssertEqual(
                    error as? ESISDatabase.InformationReuseError,
                    .sourceStateMismatch(answer.answerSettlementID))
            }
        XCTAssertNil(try db.informationReuseEvent(demandID: resolution.demandID))
    }

    /// An invalidated source no longer blocks the reuse record: the answer was
    /// produced and the retry is the same event. Integrity (row exists, state
    /// matches) is still re-checked; freshness is reported, not enforced.
    func testIdempotentReuseRetrySurvivesSourceInvalidation() throws {
        let resolution = try settleAnsweredTurn()
        let answer = try XCTUnwrap(try db.answeredDemand(sessionID: "info-a", query: query))
        let first = try db.recordInformationReuse(
            sourceSettlementID: answer.answerSettlementID,
            sourceStateID: "S-1",
            demandID: resolution.demandID,
            sessionID: "info-a",
            query: query)

        _ = try db.invalidateSettlement(answer.answerSettlementID)
        let retried = try db.recordInformationReuse(
            sourceSettlementID: answer.answerSettlementID,
            sourceStateID: "S-1",
            demandID: resolution.demandID,
            sessionID: "info-a",
            query: query)
        XCTAssertEqual(retried, first)
        XCTAssertEqual(try db.informationReuseEvent(demandID: resolution.demandID), first)
    }

    /// The commit is the linearization point of a served reuse: the source is
    /// re-read under that write transaction. Invalidation is a status flip,
    /// not a deletion (R-42 / A7195E7A) — the row still exists and owns its
    /// state — so the transcript and the reuse event commit together and the
    /// settled text is served with the risk it carries.
    func testReusedChatTurnCommitsAfterSourceInvalidation() throws {
        let resolution = try settleAnsweredTurn()
        let answer = try XCTUnwrap(try db.answeredDemand(sessionID: "info-a", query: query))
        _ = try db.invalidateSettlement(answer.answerSettlementID)
        XCTAssertEqual(try db.settlementValidity(answer.answerSettlementID), "invalid")

        let userID = try db.appendChatMessage(
            sessionID: "info-a", role: "user", content: query,
            model: nil, createdAt: Date())
        let chatTurn = ESISDatabase.ChatTurnCommit(
            sessionID: "info-a", userMessageID: userID,
            assistantText: "the exit is north", model: "model-a", createdAt: Date())
        _ = try db.commitReusedChatTurn(
            chatTurn, sourceSettlementID: answer.answerSettlementID,
            sourceStateID: "S-1", demandID: resolution.demandID, query: query)

        let transcript = try db.listChatMessages(sessionID: "info-a")
        // The settling turn left its own user + assistant rows; the reuse adds
        // this turn's user row and one assistant row after them.
        XCTAssertEqual(transcript.count, 4)
        XCTAssertEqual(transcript.last?.role, "assistant")
        XCTAssertEqual(transcript.last?.content, "the exit is north")
        let event = try XCTUnwrap(
            try db.informationReuseEvent(demandID: resolution.demandID))
        XCTAssertEqual(event.sourceSettlementID, answer.answerSettlementID)
        XCTAssertEqual(event.modelCalls, 0)
    }

    /// A source settlement that is GONE at commit time is different from a
    /// stale one: the reuse event would name a row that does not exist. The
    /// whole commit rolls back — the assistant row is not written and the
    /// user row stays pending — so the wire falls through to generation
    /// instead of serving text whose source record vanished.
    func testReusedChatTurnRejectsMissingSourceSettlementAtomically() throws {
        let resolution = try settleAnsweredTurn()
        let answer = try XCTUnwrap(try db.answeredDemand(sessionID: "info-a", query: query))
        let userID = try db.appendChatMessage(
            sessionID: "info-a", role: "user", content: query,
            model: nil, createdAt: Date())
        // DB surgery, not an ES operation: no API path deletes a settlement.
        try execSQL(
            "DELETE FROM settlements WHERE settlement_id='\(answer.answerSettlementID)';")
        XCTAssertNil(try db.settlementReceipt(answer.answerSettlementID))
        let transcriptBefore = try db.listChatMessages(sessionID: "info-a").count

        let chatTurn = ESISDatabase.ChatTurnCommit(
            sessionID: "info-a", userMessageID: userID,
            assistantText: "REUSED-TEXT-MUST-NOT-COMMIT", model: "model-a", createdAt: Date())
        XCTAssertThrowsError(try db.commitReusedChatTurn(
            chatTurn, sourceSettlementID: answer.answerSettlementID,
            sourceStateID: "S-1", demandID: resolution.demandID, query: query)
        ) { error in
            XCTAssertEqual(
                error as? ESISDatabase.InformationReuseError,
                .sourceNotValid(answer.answerSettlementID))
        }

        let transcript = try db.listChatMessages(sessionID: "info-a")
        XCTAssertEqual(transcript.count, transcriptBefore,
                       "no assistant row survives the rollback")
        XCTAssertFalse(transcript.contains { $0.content == "REUSED-TEXT-MUST-NOT-COMMIT" })
        XCTAssertNil(try db.informationReuseEvent(demandID: resolution.demandID))
    }

    /// A settlement whose content is empty or whitespace-only is not a
    /// servable answer: the gate reports `empty_content` and the turn
    /// generates. Both shapes are locked because "non-empty" is decided on
    /// the trimmed string.
    func testReusableAnswerRefusesEmptyAndWhitespaceContent() throws {
        _ = try settleAnsweredTurn()
        let answer = try XCTUnwrap(try db.answeredDemand(sessionID: "info-a", query: query))
        for (label, content) in [("empty", ""), ("whitespace", " \n\t ")] {
            let objectID = try db.writeObject(
                try JSONSerialization.data(withJSONObject: ["content": content]))
            try replaceSettlementPayloadObject(
                settlementID: answer.answerSettlementID, objectID: objectID)

            var misses: [String] = []
            let reuse = try loop.reusableAnswer(
                sessionID: "info-a", query: query, identity: identity,
                onMiss: { misses.append($0) })
            XCTAssertNil(reuse, label)
            XCTAssertEqual(misses, ["empty_content"], label)
        }
    }

    // MARK: - Settlement demand rebind (build21 fix B)

    private func execSQL(_ sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "InformationReuseTests", code: Int(openRC))
        }
        defer { sqlite3_close_v2(handle) }
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "sqlite rc=\(rc)"
            if let error { sqlite3_free(error) }
            throw NSError(domain: "InformationReuseTests", code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    /// A newer RESOLVED demand for the same question, as a retry's retrieval
    /// would commit. The rebind guard reads only the demand state, so the row
    /// needs no retrieval settlement linkage here.
    private func makeCandidateDemand(
        sessionID: String, like rendered: InformationLoop.Resolution
    ) throws -> String {
        let d2 = "rebind-\(UUID().uuidString)"
        try execSQL("""
        INSERT INTO information_demands(
            demand_id, session_id, continuation_point, query,
            required_item_ids_json, pending_obligations_json, continuation_conditions_json,
            input_digest, state, created_at)
        VALUES('\(d2)', '\(sessionID)', 'information-retrieval', 'where is the exit',
            '[]', '[]', '[]', '\(rendered.inputDigest)', 'RESOLVED', '0');
        """)
        return d2
    }

    private func candidate(
        _ d2: String, like rendered: InformationLoop.Resolution,
        resultSHA256: String? = nil
    ) -> InformationLoop.Resolution {
        InformationLoop.Resolution(
            demandID: d2, stateID: rendered.stateID, reused: false, hits: rendered.hits,
            inputDigest: rendered.inputDigest,
            resultSHA256: resultSHA256 ?? rendered.resultSHA256,
            retrievalSettlementID: rendered.retrievalSettlementID, itemIDs: rendered.itemIDs)
    }

    /// The mid-generation race: a retry supersedes the rendered demand; the
    /// current candidate is still RESOLVED on a byte-identical retrieval basis,
    /// so settlement re-binds to it instead of discarding the answer.
    func testSettlementRebindsSupersededRenderedDemand() throws {
        let session = "info-rebind"
        let rendered = try currentReuseResolution(sessionID: session)
        let d2 = try makeCandidateDemand(sessionID: session, like: rendered)
        try execSQL("UPDATE information_demands SET state='SUPERSEDED' WHERE demand_id='\(rendered.demandID)';")
        let (res, rebound) = try loop.settlementResolution(
            rendered: rendered, candidate: candidate(d2, like: rendered))
        XCTAssertTrue(rebound, "superseded rendered + RESOLVED candidate on same basis must rebind")
        XCTAssertEqual(res.demandID, d2)
    }

    /// No supersede (rendered still RESOLVED, no candidate) → keep rendered.
    func testSettlementKeepsRenderedWhenNotSuperseded() throws {
        let rendered = try currentReuseResolution(sessionID: "info-keep")
        let (res, rebound) = try loop.settlementResolution(rendered: rendered, candidate: nil)
        XCTAssertFalse(rebound)
        XCTAssertEqual(res.demandID, rendered.demandID)
    }

    /// Candidate also superseded → fail closed to the rendered demand.
    func testSettlementFailsClosedWhenCandidateAlsoSuperseded() throws {
        let session = "info-fc"
        let rendered = try currentReuseResolution(sessionID: session)
        let d2 = try makeCandidateDemand(sessionID: session, like: rendered)
        try execSQL("UPDATE information_demands SET state='SUPERSEDED' WHERE demand_id='\(d2)';")
        let (res, rebound) = try loop.settlementResolution(
            rendered: rendered, candidate: candidate(d2, like: rendered))
        XCTAssertFalse(rebound, "a superseded candidate must fail closed")
        XCTAssertEqual(res.demandID, rendered.demandID)
    }

    /// A different retrieval content basis must never rebind.
    func testSettlementFailsClosedOnDifferentBasis() throws {
        let session = "info-basis"
        let rendered = try currentReuseResolution(sessionID: session)
        let d2 = try makeCandidateDemand(sessionID: session, like: rendered)
        try execSQL("UPDATE information_demands SET state='SUPERSEDED' WHERE demand_id='\(rendered.demandID)';")
        let (res, rebound) = try loop.settlementResolution(
            rendered: rendered, candidate: candidate(d2, like: rendered, resultSHA256: "divergent-basis"))
        XCTAssertFalse(rebound, "a different retrieval basis must fail closed")
        XCTAssertEqual(res.demandID, rendered.demandID)
    }
}
