import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Settlement suite: atomic chat/ES/IS settlement commits, rollback on chat
/// ownership failures, reused turns, settlement summaries, provenance matching
/// and summary backfill.
final class InformationLoopSettlementTests: ESISDatabaseTestCase {


    func testSettleTurnCommitsChatAndESISAtomically() throws {
        let (url, db) = try open("atomic-chat-settlement")
        let root = try makeWorkRoot()
        defer { db.close(); cleanup(url); try? FileManager.default.removeItem(at: root) }
        try write("needle", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        let userID = try db.appendChatMessage(
            sessionID: "s-atomic", role: "user", content: "needle?", model: nil, createdAt: Date())
        let loop = InformationLoop(database: db)
        let resolution = try loop.resolve(.init(
            sessionID: "s-atomic", query: "needle", includeChat: false))
        let turn = try loop.settleTurn(
            generatedText: "the answer", resolution: resolution,
            stateID: "S-atomic", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-atomic",
            chatTurn: .init(
                sessionID: "s-atomic", userMessageID: userID,
                assistantText: "the answer", model: "model-a", createdAt: Date()))
        XCTAssertEqual(try rawText(url,
            "SELECT turn_state FROM chat_messages WHERE id=" + String(userID) + ";"), "committed")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM settlements WHERE settlement_id='" + turn.settlementID + "';"), "1")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM information_advancements WHERE settlement_id='" + turn.settlementID + "';"), "1")
        XCTAssertEqual(try db.currentChatStateID(sessionID: "s-atomic"), "S-atomic")
    }

    func testSettlementRefusesChatCommitWhenUserRowIsNotOwnedBySession() throws {
        let (url, db) = try open("atomic-chat-user-row-mismatch")
        let root = try makeWorkRoot()
        defer { db.close(); cleanup(url); try? FileManager.default.removeItem(at: root) }
        try write("needle", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        let foreignUserID = try db.appendChatMessage(
            sessionID: "s-foreign", role: "user", content: "needle?",
            model: nil, createdAt: Date())
        let resolution = try InformationLoop(database: db).resolve(
            .init(sessionID: "s-atomic", query: "needle", includeChat: false))

        XCTAssertThrowsError(try InformationLoop(database: db).settleTurn(
            generatedText: "the answer", resolution: resolution,
            stateID: "S-atomic-user-row-mismatch", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-atomic",
            chatTurn: .init(
                sessionID: "s-atomic", userMessageID: foreignUserID,
                assistantText: "the answer", model: "model-a", createdAt: Date())))

        XCTAssertEqual(try rawText(url,
            "SELECT turn_state FROM chat_messages WHERE id=" + String(foreignUserID) + ";"),
            "pending")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM chat_messages WHERE session_id='s-atomic' AND role='assistant';"),
            "0")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM execution_states WHERE state_id='S-atomic-user-row-mismatch';"),
            "0")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM settlements WHERE state_id='S-atomic-user-row-mismatch';"),
            "0")
    }

    func testSettlementRefusesChatCommitWhenPendingUserRowIsMissing() throws {
        let (url, db) = try open("atomic-chat-user-row-missing")
        let root = try makeWorkRoot()
        defer { db.close(); cleanup(url); try? FileManager.default.removeItem(at: root) }
        try write("needle", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        let resolution = try InformationLoop(database: db).resolve(
            .init(sessionID: "s-missing", query: "needle", includeChat: false))

        XCTAssertThrowsError(try InformationLoop(database: db).settleTurn(
            generatedText: "the answer", resolution: resolution,
            stateID: "S-atomic-user-row-missing", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-missing",
            chatTurn: .init(
                sessionID: "s-missing", userMessageID: -1,
                assistantText: "the answer", model: "model-a", createdAt: Date())))

        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM chat_messages WHERE session_id='s-missing' AND role='assistant';"),
            "0")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM execution_states WHERE state_id='S-atomic-user-row-missing';"),
            "0")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM settlements WHERE state_id='S-atomic-user-row-missing';"),
            "0")
    }

    func testReusedChatTurnAndReuseEventCommitAtomically() throws {
        let (url, db) = try open("atomic-chat-reuse")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)
        let source = try loop.settleTurn(
            generatedText: "previous settled answer", resolution: nil,
            stateID: "S-reuse-source", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: nil)
        let userID = try db.appendChatMessage(
            sessionID: "s-reuse", role: "user", content: "repeat question",
            model: nil, createdAt: Date())

        var handle: OpaquePointer?
        let openRC = sqlite3_open(url.path, &handle)
        XCTAssertEqual(openRC, SQLITE_OK)
        let sqlite = try XCTUnwrap(handle)
        defer { sqlite3_close(sqlite) }
        let trigger = """
        CREATE TRIGGER abort_atomic_reuse_event
        BEFORE INSERT ON information_reuse_events
        BEGIN SELECT RAISE(ABORT, 'injected reuse event failure'); END;
        """
        XCTAssertEqual(sqlite3_exec(sqlite, trigger, nil, nil, nil), SQLITE_OK)

        let chatTurn = ESISDatabase.ChatTurnCommit(
            sessionID: "s-reuse", userMessageID: userID,
            assistantText: "previous settled answer", model: "model-a",
            createdAt: Date())
        XCTAssertThrowsError(try db.commitReusedChatTurn(
            chatTurn, sourceSettlementID: source.settlementID,
            sourceStateID: "S-reuse-source", demandID: "D-reuse",
            query: "repeat question"))
        XCTAssertEqual(try rawText(url,
            "SELECT turn_state FROM chat_messages WHERE id=" + String(userID) + ";"),
            "pending")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM chat_messages WHERE session_id='s-reuse' AND role='assistant';"),
            "0")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM information_reuse_events WHERE demand_id='D-reuse';"),
            "0")

        XCTAssertEqual(sqlite3_exec(sqlite, "DROP TRIGGER abort_atomic_reuse_event;", nil, nil, nil), SQLITE_OK)
        _ = try db.commitReusedChatTurn(
            chatTurn, sourceSettlementID: source.settlementID,
            sourceStateID: "S-reuse-source", demandID: "D-reuse",
            query: "repeat question")
        let transcript = try db.listChatMessages(sessionID: "s-reuse")
        XCTAssertEqual(transcript.count, 2)
        XCTAssertEqual(transcript[0].content, "repeat question")
        XCTAssertEqual(try rawText(url,
            "SELECT turn_state FROM chat_messages WHERE id=" + String(userID) + ";"),
            "committed")
        XCTAssertEqual(transcript[1].content, "previous settled answer")
        XCTAssertEqual(try db.informationReuseEvent(demandID: "D-reuse")?.sourceSettlementID,
                       source.settlementID)
    }

    func testSettlementFailureRollsBackChatPromotionAndAssistantRow() throws {
        let (url, db) = try open("atomic-chat-rollback")
        let root = try makeWorkRoot()
        defer { db.close(); cleanup(url); try? FileManager.default.removeItem(at: root) }
        try write("needle", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        let userID = try db.appendChatMessage(
            sessionID: "s-rollback", role: "user", content: "needle?", model: nil, createdAt: Date())
        let resolution = try InformationLoop(database: db).resolve(
            .init(sessionID: "s-rollback", query: "needle", includeChat: false))
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let trigger = """
        CREATE TRIGGER abort_atomic_settlement_binding
        BEFORE INSERT ON settlement_bindings
        BEGIN SELECT RAISE(ABORT, 'injected settlement binding failure'); END;
        """
        XCTAssertEqual(sqlite3_exec(handle, trigger, nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try InformationLoop(database: db).settleTurn(
            generatedText: "the answer", resolution: resolution,
            stateID: "S-rollback", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-rollback",
            chatTurn: .init(
                sessionID: "s-rollback", userMessageID: userID,
                assistantText: "the answer", model: "model-a", createdAt: Date())))
        XCTAssertEqual(try rawText(url,
            "SELECT turn_state FROM chat_messages WHERE id=" + String(userID) + ";"), "pending")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM chat_messages WHERE session_id='s-rollback' AND role='assistant';"), "0")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM execution_states WHERE state_id='S-rollback';"), "0")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM settlements WHERE state_id='S-rollback';"), "0")
    }

    func testExistingContinuationSettlementCommitsResponsesChatAndAdvancementAtomically() throws {
        let (url, db) = try open("atomic-existing-settlement")
        let root = try makeWorkRoot()
        defer { db.close(); cleanup(url); try? FileManager.default.removeItem(at: root) }
        try write("needle", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        let loop = InformationLoop(database: db)
        let resolution = try loop.resolve(.init(
            sessionID: "s-existing", query: "needle", includeChat: false))
        let producer = try loop.settleTurn(
            generatedText: "continuation result", resolution: nil,
            stateID: "S-existing", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: nil, summaryQuery: "continuation result")
        let userID = try db.appendChatMessage(
            sessionID: "s-existing", role: "user", content: "needle?", model: nil, createdAt: Date())
        _ = try db.commitChatTurnWithSettle(
            .init(
                sessionID: "s-existing", userMessageID: userID,
                assistantText: "continuation result", model: "model-a", createdAt: Date()),
            settlementID: producer.settlementID, stateID: "S-existing",
            modelIdentity: "model-a", demandID: resolution.demandID,
            retrievalSettlementID: resolution.retrievalSettlementID,
            actions: ["responses.completion"], query: "needle")
        XCTAssertEqual(try rawText(url,
            "SELECT turn_state FROM chat_messages WHERE id=" + String(userID) + ";"), "committed")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM information_advancements WHERE settlement_id='" + producer.settlementID + "';"), "1")
        XCTAssertEqual(try db.currentChatStateID(sessionID: "s-existing"), "S-existing")
        XCTAssertNotNil(try db.settlementSummary(settlementID: producer.settlementID))
    }

    func testSettlementSummaryIsRecordedAndCitedByLaterDemand() throws {
        let (url, db) = try open("summary-cite")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)

        let turn = try loop.settleTurn(
            generatedText: "跨江大桥项目的施工组织设计应覆盖关键线路与节点工期，并配置相应生产资源。",
            resolution: nil,
            stateID: "S-SUM-1",
            parentStateID: nil,
            position: 0,
            modelIdentity: "model-a",
            identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-alpha",
            summaryQuery: "施工组织设计要求",
            actions: ["chat.completion"])

        let summary = try XCTUnwrap(
            try db.settlementSummary(settlementID: turn.settlementID))
        XCTAssertEqual(summary.query, "施工组织设计要求")
        XCTAssertEqual(summary.sessionID, "s-alpha")
        XCTAssertTrue(summary.summary.contains("关键线路"))
        XCTAssertEqual(
            summary.summarySHA256, NativeSHA256.hexDigest(Data(summary.summary.utf8)))
        XCTAssertEqual(try rawText(url, "SELECT COUNT(*) FROM settlement_summaries;"), "1")
        XCTAssertEqual(
            try rawText(url, "SELECT source_payload_digest FROM settlement_summaries;"),
            try rawText(url, "SELECT payload_digest FROM settlements;"))

        // A demand raised in a different conversation cites the distilled
        // conclusion without touching the sources it came from.
        let other = try loop.resolve(.init(
            sessionID: "s-beta", query: "关键线路 节点工期", includeChat: false))
        let hit = try XCTUnwrap(other.hits.first { $0.kind == "settlement" })
        XCTAssertEqual(hit.itemID, "settlement:\(turn.settlementID)")
        XCTAssertEqual(hit.locator, "settlement:\(turn.settlementID)#summary")
        XCTAssertEqual(hit.lineText, String(summary.summary.prefix(240)))
        XCTAssertEqual(hit.sourceSHA256, summary.summarySHA256)
        XCTAssertTrue(other.itemIDs.contains("settlement:\(turn.settlementID)"))

        // The settlement's own conversation already carries the turn as chat;
        // repeating it as a settlement hit would echo the live thread.
        let own = try loop.resolve(.init(
            sessionID: "s-alpha", query: "关键线路 节点工期", includeChat: false))
        XCTAssertTrue(own.hits.allSatisfy { $0.kind != "settlement" })
    }

    func testCitableSettlementSummariesPropagatesSQLiteObjectReadFailure() throws {
        let (url, db) = try open("summary-object-read-failure")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)
        let longQuery = String(repeating: "q", count: 4_096)

        let turn = try loop.settleTurn(
            generatedText: "A settled conclusion with enough detail to be summarized.",
            resolution: nil,
            stateID: "S-SUM-READ-FAILURE",
            parentStateID: nil,
            position: 0,
            modelIdentity: "model-a",
            identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-alpha",
            summaryQuery: longQuery,
            actions: ["chat.completion"])
        XCTAssertNotNil(try db.settlementSummary(settlementID: turn.settlementID))

        // The table stores only a 200-character query excerpt, while the sealed
        // content-addressed object retains the full query. Keep the summary row
        // readable but make its object exceed SQLite's configured value limit.
        let previousLimit = db.setSQLiteLenLimitForTesting(1_024)
        defer { _ = db.setSQLiteLenLimitForTesting(previousLimit) }

        XCTAssertThrowsError(
            try db.citableSettlementSummaries(sessionID: "s-beta")
        ) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .executionFailure(let primary, let extended, _) = databaseError
            else {
                return XCTFail("expected a typed SQLite object-read failure, got: \(error)")
            }
            XCTAssertEqual(primary, SQLITE_TOOBIG)
            XCTAssertEqual(extended, SQLITE_TOOBIG)
        }
    }

    func testInvalidatedSettlementSummaryIsNotCited() throws {
        let (url, db) = try open("summary-invalid")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)

        let turn = try loop.settleTurn(
            generatedText: "关键线路应作为节点工期考核依据。",
            resolution: nil, stateID: "S-SUM-2", parentStateID: nil, position: 0,
            modelIdentity: "model-a",
            identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-alpha", summaryQuery: "节点工期",
            actions: ["chat.completion"])
        XCTAssertNotNil(try db.citableSettlementSummaries(sessionID: "s-beta").first)

        _ = try db.invalidateSettlement(turn.settlementID)

        XCTAssertTrue(
            try db.citableSettlementSummaries(sessionID: "s-beta").isEmpty)
        // Invalidation changes citation eligibility, not the stored record.
        XCTAssertNotNil(try db.settlementSummary(settlementID: turn.settlementID))
        let after = try loop.resolve(.init(
            sessionID: "s-beta", query: "关键线路 节点工期", includeChat: false))
        XCTAssertTrue(after.hits.allSatisfy { $0.kind != "settlement" })
    }

    /// t12 equivalence anchor: the batch provenance set must agree member-for-
    /// member with the per-summary check it replaces in resolve. Covers empty
    /// seeds, a direct mismatch, upstream propagation through shared_base AND
    /// branch_local edges (the upstream closure has no scope filter, so the
    /// batch reverse closure must not grow one), a dependency cycle, and
    /// latest-event semantics (detach supersedes attach; re-attach restores).
    func testProvenanceAffectedSetMatchesPerSummaryCheck() throws {
        let (url, db) = try open("provenance-batch")
        defer { db.close(); cleanup(url) }

        let ids = ["A", "B", "C", "D", "E", "F", "G"]
        try rawExec(url, """
        INSERT INTO settlements(settlement_id) VALUES('A'),('B'),('C'),('D'),('E'),('F'),('G');
        """)
        // No bindings yet: the affected set is empty and every settlement's
        // provenance stands.
        XCTAssertEqual(try db.provenanceMismatchSet(), [])
        for id in ids {
            XCTAssertTrue(try db.summaryProvenanceMatches(settlementID: id))
        }

        let addrA = String(repeating: "a", count: 64)
        let addrB = String(repeating: "b", count: 64)
        try rawExec(url, """
        INSERT INTO roots(root_id, category, display_name, locator_type, status, created_at, last_scanned_at)
        VALUES('r1','work','r1','path','present','t','t');
        INSERT INTO file_contents(root_id, relative_path, content_sha256, content, settled_at)
        VALUES('r1','a.txt','current-a','','t'),('r1','b.txt','\(addrB)','','t');
        INSERT INTO is_objects(object_id, byte_size, content, created_order, created_at)
        VALUES('\(addrA)',1,X'61',1,'t'),('\(addrB)',1,X'62',2,'t');
        INSERT INTO external_source_dependencies(dependency_id, created_at)
        VALUES('dep-a','t'),('dep-b','t'),('dep-moved','t'),('dep-reattach','t');
        INSERT INTO external_source_items(source_item_id, dependency_id, item_key, created_at)
        VALUES('item-a','dep-a','k','t'),('item-b','dep-b','k','t'),
              ('item-moved','dep-moved','k','t'),('item-reattach','dep-reattach','k','t');
        INSERT INTO settlement_source_item_bindings(
            settlement_id, dependency_id, source_item_id, item_content_address,
            item_digest, item_keyword, item_locator, revision, recorded_at)
        VALUES('A','dep-a','item-a','\(addrA)','d','k','loc',1,'t'),
              ('F','dep-b','item-b','\(addrB)','d','k','loc',1,'t'),
              ('D','dep-moved','item-moved','\(addrA)','d','k','loc',1,'t'),
              ('E','dep-reattach','item-reattach','\(addrA)','d','k','loc',1,'t');
        INSERT INTO external_source_location_events(
            dependency_id, root_id, relative_path, content_digest, action, reason, recorded_at)
        VALUES('dep-a','r1','a.txt',NULL,'attach','t','t'),
              ('dep-b','r1','b.txt',NULL,'attach','t','t'),
              ('dep-moved','r1','a.txt',NULL,'attach','t','t'),
              ('dep-moved','r1','a.txt',NULL,'detach','t','t'),
              ('dep-reattach','r1','a.txt',NULL,'attach','t','t'),
              ('dep-reattach','r1','a.txt',NULL,'detach','t','t'),
              ('dep-reattach','r1','a.txt',NULL,'attach','t','t');
        INSERT INTO dependency_edges(from_settlement, to_settlement, kind, dependency_scope, branch_id)
        VALUES('B','A','depends','shared_base',NULL),
              ('C','B','depends','branch_local','br-phantom'),
              ('E','C','depends','shared_base',NULL),
              ('A','E','depends','shared_base',NULL);
        """)

        // A: pinned address no longer matches a.txt's indexed digest (seed).
        // B, C: upstream of A through shared_base then branch_local edges.
        // E: re-attached source is a fresh seed; also closes the cycle A→E→C→B→A.
        // D: latest event is detach, so its stale pin is not observed.
        // F: pin still matches. G: no bindings at all.
        let affected = try db.provenanceMismatchSet()
        XCTAssertEqual(affected, Set(["A", "B", "C", "E"]))
        for id in ids {
            XCTAssertEqual(
                affected.contains(id),
                try !db.summaryProvenanceMatches(settlementID: id),
                "batch membership must equal the per-summary check for \(id)")
        }
    }

    func testSettlementSummaryDistillationIsDeterministicAndBounded() throws {
        let long = String(repeating: "施工组织设计覆盖关键线路。", count: 60)
        let first = SettlementSummaryPolicy.distill(long)
        XCTAssertEqual(first, SettlementSummaryPolicy.distill(long))
        XCTAssertLessThanOrEqual(first.count, SettlementSummaryPolicy.maxCharacters)
        XCTAssertTrue(first.hasSuffix("。"))
        XCTAssertEqual(
            SettlementSummaryPolicy.distill("  \n\n "), "",
            "an empty payload must not settle an empty summary")

        // Structured results distill through their scalar fields, keys sorted.
        let payload = try JSONSerialization.data(
            withJSONObject: ["route_key": "NORTH>EAST", "priority": 5],
            options: [.sortedKeys])
        XCTAssertEqual(
            SettlementSummaryPolicy.text(fromPayload: payload),
            "priority=5；route_key=NORTH>EAST")
        let chat = try JSONSerialization.data(withJSONObject: ["content": "已结算结论"])
        XCTAssertEqual(SettlementSummaryPolicy.text(fromPayload: chat), "已结算结论")
    }

    func testBackfillRestoresMissingSettlementSummary() throws {
        let (url, db) = try open("summary-backfill")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)

        let turn = try loop.settleTurn(
            generatedText: "结算结论：以实施性施工组织设计为纲。",
            resolution: nil, stateID: "S-SUM-3", parentStateID: nil, position: 0,
            modelIdentity: "model-a",
            identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-alpha", summaryQuery: "施工组织设计",
            actions: ["chat.completion"])

        // Simulate a settlement written before v10.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(
            sqlite3_exec(handle, "DELETE FROM settlement_summaries;", nil, nil, nil),
            SQLITE_OK)
        XCTAssertNil(try db.settlementSummary(settlementID: turn.settlementID))

        XCTAssertEqual(try db.backfillSettlementSummaries(), 1)

        let restored = try XCTUnwrap(
            try db.settlementSummary(settlementID: turn.settlementID))
        XCTAssertTrue(restored.summary.contains("实施性施工组织设计"))
        // The query is recovered from the advancement that consumed this
        // settlement; without one (as here) the summary carries none rather
        // than inventing a question.
        XCTAssertEqual(restored.query, "")
        XCTAssertEqual(try db.backfillSettlementSummaries(), 0, "backfill is idempotent")
    }
}
