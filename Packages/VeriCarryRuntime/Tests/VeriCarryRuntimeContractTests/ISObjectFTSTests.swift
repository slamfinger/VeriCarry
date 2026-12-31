import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Retrieval plan A: the trigram index on `is_objects`.
///
/// Three things measured:
/// 1. 3+ chars use the index, 1-2 chars fall back to LIKE; both routes **hit the same set**;
/// 2. FTS postings join/leave with reference mapping; object bytes only grow; index is projection;
/// 3. The receipt can say whether the index was used (`unindexedTerms`).
final class ISObjectFTSTests: XCTestCase {

    private var scratch: [URL] = []

    override func tearDown() {
        for url in scratch {
            try? FileManager.default.removeItem(at: url)
        }
        scratch = []
        super.tearDown()
    }

    private func open() throws -> ESISDatabase {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-fts-\(UUID().uuidString).sqlite3")
        scratch.append(url)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return db
    }


    private func executeRawSQLite(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            throw NSError(domain: "raw", code: 1)
        }
        defer { sqlite3_close_v2(handle) }
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? "unknown SQLite error"
            sqlite3_free(message)
            throw NSError(domain: "raw", code: 2, userInfo: [
                NSLocalizedDescriptionKey: detail,
            ])
        }
    }

    private func rawSQLiteScalar(_ url: URL, _ sql: String) throws -> Int {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let handle else {
            throw NSError(domain: "raw", code: 3)
        }
        defer { sqlite3_close_v2(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt else {
            throw NSError(domain: "raw", code: 4, userInfo: [
                NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle)),
            ])
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw NSError(domain: "raw", code: 5, userInfo: [
                NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle)),
            ])
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func commit(_ db: ESISDatabase, session: String, _ text: String) throws {
        let userID = try db.appendChatMessage(
            sessionID: session, role: "user", content: "问：\(session)",
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: session, userMessageID: userID, assistantText: text,
            model: nil, createdAt: Date())
    }

    func testSchemaHeadMatchesDeclaredVersion() throws {
        let db = try open()
        XCTAssertEqual(try db.schemaVersion(), ESISDatabase.currentSchemaVersion)
    }

    func testThreeCharacterTermFindsSubstringThroughIndex() throws {
        let db = try open()
        try commit(db, session: "s1", "本合同额为一千万元，含税。")
        try commit(db, session: "s1", "另一段毫不相干的文字。")

        let hits = try db.chatIndexRows(sessionIDs: nil, matchingAny: ["合同额"])
        XCTAssertEqual(hits.compactMap(\.sessionID), ["s1"])
        XCTAssertTrue(hits.contains { $0.content.contains("合同额") })
        XCTAssertTrue(ESISDatabase.isFTSEligible("合同额"))
    }

    func testTwoCharacterTermIsNotEligibleButStillMatches() throws {
        let db = try open()
        try commit(db, session: "s1", "本合同额为一千万元。")

        XCTAssertFalse(ESISDatabase.isFTSEligible("合同"))
        let hits = try db.chatIndexRows(sessionIDs: nil, matchingAny: ["合同"])
        XCTAssertEqual(hits.count, 1, "1–2 字回落 LIKE，仍然命中")
    }

    func testIndexedAndLinearPathsAgreeRowForRow() throws {
        let db = try open()
        try commit(db, session: "s1", "合同额 10000000 元，含税。")
        try commit(db, session: "s1", "折扣后金额 9000000 元。")
        try commit(db, session: "s2", "合同金额与合同额不是同一个写法。")
        try commit(db, session: "s2", "完全无关的一段。")

        let all = try db.chatIndexRows(sessionIDs: nil, matchingAny: nil)
        for term in ["合同额", "金额", "元", "合同", "折扣后金额"] {
            let indexed = try db.chatIndexRows(sessionIDs: nil, matchingAny: [term])
                .map(\.messageID).sorted()
            let linear = all.filter { $0.content.contains(term) }
                .map(\.messageID).sorted()
            XCTAssertEqual(indexed, linear, "「\(term)」两条路的命中集合必须逐个相同")
        }
    }

    func testQueryTextWithFTSSyntaxCharactersStaysLiteral() throws {
        let db = try open()
        try commit(db, session: "s1", "括号 (a\"b) 与百分号 5% 都在这一行。")
        // If these chars were read as query syntax, FTS would error, not return 0 hits.
        for term in ["(a\"b)", "5%", "a\"b"] {
            let hits = try db.chatIndexRows(sessionIDs: nil, matchingAny: [term])
            XCTAssertEqual(hits.count, 1, "「\(term)」应作为字面量命中")
        }
    }

    func testResolutionReportsWhichTermsMissedTheIndex() throws {
        let db = try open()
        try commit(db, session: "s1", "本合同额为一千万元。")
        let loop = InformationLoop(database: db)

        let short = try loop.resolve(.init(sessionID: "r1", query: "合同", limit: 5))
        XCTAssertEqual(short.unindexedTerms, ["合同"])

        // A three-character word is exactly one trigram term, so the index answers
        // it whole. The bigram split that used to run here reported "contract"/"amount"
        // as index misses for a word the index had, and cut across words besides.
        let long = try loop.resolve(.init(sessionID: "r2", query: "合同额", limit: 5))
        XCTAssertTrue(long.unindexedTerms.isEmpty)
        XCTAssertTrue(ESISDatabase.isFTSEligible("合同额"))

        // All-ASCII words are not split; the whole word uses the index.
        let ascii = try loop.resolve(.init(sessionID: "r3", query: "contract", limit: 5))
        XCTAssertTrue(ascii.unindexedTerms.isEmpty)
    }

    /// v28: the index covers only objects referenced by settlements; other rows fall back to LIKE.
    /// Create two messages, settle-reference only one, see whether the index has just that one.
    func testOnlySettledObjectsEnterTheIndex() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-fts-\(UUID().uuidString).sqlite3")
        scratch.append(url)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        db.close()

        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        func exec(_ sql: String) throws {
            var message: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
                throw NSError(domain: "raw", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: message.map { String(cString: $0) } ?? "?",
                ])
            }
        }
        func scalar(_ sql: String) throws -> Int {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK,
                let stmt
            else { throw NSError(domain: "raw", code: 2) }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else {
                throw NSError(domain: "raw", code: 3)
            }
            return Int(sqlite3_column_int64(stmt, 0))
        }

        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM is_search_indexed;"), 0,
                       "没进过结算的对象不该在索引里")
        // Two content objects: only the first is referenced by the settlement digest.
        try exec("""
        INSERT INTO is_objects(object_id, byte_size, content, created_order, created_at)
        SELECT 'aaaa000000000000000000000000000000000000000000000000000000000001',
               length('本合同额为一千万元。'),
               '本合同额为一千万元。', 900001, '2026-11-11T00:00:00Z';
        INSERT INTO is_objects(object_id, byte_size, content, created_order, created_at)
        SELECT 'aaaa000000000000000000000000000000000000000000000000000000000002',
               length('另一段毫不相干的话。'),
               '另一段毫不相干的话。', 900002, '2026-11-11T00:00:00Z';
        """)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM is_search_indexed;"), 0,
                       "对象进库本身不等于进索引")
        try exec("""
        INSERT INTO settlement_summaries(
            settlement_id, session_id, query, summary, summary_sha256,
            summary_object_id, source_payload_digest, created_at)
        VALUES('S1', 's1', 'q', '摘要：本合同额', 'x',
               'aaaa000000000000000000000000000000000000000000000000000000000001',
               'x', '2026-11-11T00:00:00Z');
        """)
        XCTAssertEqual(try scalar("SELECT COUNT(*) FROM is_search_indexed;"), 1,
                       "结算摘要引用的对象应被触发器放进索引")
        XCTAssertEqual(
            try scalar("SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH '合同额';"),
            1)
    }

    func testReferenceUpdatesRemoveOnlyObjectsWithNoRemainingReferences() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-fts-reference-lifecycle-\(UUID().uuidString).sqlite3")
        scratch.append(url)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        db.close()

        let shared = String(repeating: "a", count: 64)
        let moved = String(repeating: "b", count: 64)
        let replacement = String(repeating: "c", count: 64)
        try executeRawSQLite(url, """
        INSERT INTO is_objects(object_id, byte_size, content, created_order, created_at) VALUES
          ('\(shared)', length('SHAREDREFERENCEOLDTOKEN'), 'SHAREDREFERENCEOLDTOKEN', 920001, '2026-11-18T00:00:00Z'),
          ('\(moved)', length('MOVEDREFERENCEOLDTOKEN'), 'MOVEDREFERENCEOLDTOKEN', 920002, '2026-11-18T00:00:00Z'),
          ('\(replacement)', length('NEWREFERENCEOBJECTTOKEN'), 'NEWREFERENCEOBJECTTOKEN', 920003, '2026-11-18T00:00:00Z');
        INSERT INTO settlements(settlement_id, payload_object_id)
        VALUES ('S-FTS-SHARED', '\(shared)');
        INSERT INTO settlement_summaries(
            settlement_id, session_id, query, summary, summary_sha256,
            summary_object_id, source_payload_digest, created_at
        ) VALUES (
            'S-FTS-SHARED', 's-fts-shared', 'q', 'summary', 'sha',
            '\(shared)', 'source', '2026-11-18T00:00:00Z'
        );
        """)
        XCTAssertEqual(try rawSQLiteScalar(url, "SELECT COUNT(*) FROM is_search_indexed;"), 1)

        try executeRawSQLite(url, """
        UPDATE settlement_summaries
           SET summary_object_id='\(replacement)'
         WHERE settlement_id='S-FTS-SHARED';
        """)
        XCTAssertEqual(try rawSQLiteScalar(url, "SELECT COUNT(*) FROM is_search_indexed;"), 2)
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'SHAREDREFERENCEOLDTOKEN';"
        ), 1, "the old object stays indexed while the settlement still references it")
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'NEWREFERENCEOBJECTTOKEN';"
        ), 1, "the replacement is registered before the old reference is retired")

        try executeRawSQLite(url, """
        UPDATE settlements SET payload_object_id='\(replacement)'
         WHERE settlement_id='S-FTS-SHARED';
        """)
        XCTAssertEqual(try rawSQLiteScalar(url, "SELECT COUNT(*) FROM is_search_indexed;"), 1)
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'SHAREDREFERENCEOLDTOKEN';"
        ), 0, "the old object leaves only after its final reference moves")
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'NEWREFERENCEOBJECTTOKEN';"
        ), 1)

        try executeRawSQLite(url, """
        INSERT INTO is_objects_fts(is_objects_fts) VALUES('rebuild');
        INSERT INTO is_objects_fts(is_objects_fts, rank) VALUES('integrity-check', 1);
        """)
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'SHAREDREFERENCEOLDTOKEN';"
        ), 0, "rebuild preserves current-reference membership")
    }

    /// All reference families register through the same map-triggered FTS write;
    /// the public chat search then combines indexed matches with LIKE fallback.
    func testBoundedProjectionIndexesFirstClassReferencePathsAndPublicSearchFallback() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-fts-paths-\(UUID().uuidString).sqlite3")
        scratch.append(url)

        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        try commit(db, session: "indexed-session", "SETTLEDCHATSEARCHTOKEN in committed chat")
        try commit(db, session: "fallback-session", "UNSETTLEDCHATSEARCHTOKEN in committed chat")
        db.close()

        let settlementInsertID = String(repeating: "c", count: 64)
        let settlementUpdateID = String(repeating: "d", count: 64)
        try executeRawSQLite(url, """
        INSERT INTO is_objects(object_id, byte_size, content, created_order, created_at) VALUES
          ('\(settlementInsertID)', length('SETTLEMENTINSERTTOKEN'), 'SETTLEMENTINSERTTOKEN', 910001, '2026-11-18T00:00:00Z'),
          ('\(settlementUpdateID)', length('SETTLEMENTUPDATETOKEN'), 'SETTLEMENTUPDATETOKEN', 910002, '2026-11-18T00:00:00Z'),
          ('\(String(repeating: "7", count: 64))', length('SUMMARYINSERTTOKEN'), 'SUMMARYINSERTTOKEN', 910005, '2026-11-18T00:00:00Z'),
          ('\(String(repeating: "8", count: 64))', length('SUMMARYUPDATETOKEN'), 'SUMMARYUPDATETOKEN', 910006, '2026-11-18T00:00:00Z');

        -- Summary insertion registers the object already owned by a committed chat row.
        INSERT INTO settlement_summaries(
            settlement_id, session_id, query, summary, summary_sha256,
            summary_object_id, source_payload_digest, created_at
        )
        SELECT 'S-FTS-CHAT', 'indexed-session', 'query', 'summary', 'summary-sha',
               content_object_id, 'source-sha', '2026-11-18T00:00:00Z'
          FROM chat_messages
         WHERE session_id='indexed-session' AND role='assistant';

        -- Exercise summary INSERT and UPDATE triggers independently.
        INSERT INTO settlement_summaries(
            settlement_id, session_id, query, summary, summary_sha256,
            summary_object_id, source_payload_digest, created_at
        ) VALUES(
            'S-FTS-SUMMARY-UPDATE', 'summary-session', 'query', 'summary',
            'summary-sha', '\(String(repeating: "7", count: 64))',
            'source-sha', '2026-11-18T00:00:00Z'
        );
        UPDATE settlement_summaries
           SET summary_object_id='\(String(repeating: "8", count: 64))'
         WHERE settlement_id='S-FTS-SUMMARY-UPDATE';

        -- Exercise settlement INSERT and UPDATE triggers independently.
        INSERT INTO settlements(settlement_id, payload_object_id)
        VALUES('S-FTS-INSERT', '\(settlementInsertID)');
        INSERT INTO settlements(settlement_id) VALUES('S-FTS-UPDATE');
        UPDATE settlements SET payload_object_id='\(settlementUpdateID)'
         WHERE settlement_id='S-FTS-UPDATE';

        """)
        XCTAssertEqual(try rawSQLiteScalar(url, "SELECT COUNT(*) FROM is_search_indexed;"), 4, "updated-away objects leave the projection when no reference remains")
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'SUMMARYINSERTTOKEN';"
        ), 0, "the old summary object leaves FTS after its final reference moves")
        try executeRawSQLite(url, """
        INSERT INTO is_objects_fts(is_objects_fts) VALUES('rebuild');
        INSERT INTO is_objects_fts(is_objects_fts, rank) VALUES('integrity-check', 1);
        """)
        for token in [
            "SETTLEDCHATSEARCHTOKEN", "SETTLEMENTINSERTTOKEN",
            "SETTLEMENTUPDATETOKEN", "SUMMARYUPDATETOKEN",
        ] {
            XCTAssertEqual(try rawSQLiteScalar(
                url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH '\(token)';"
            ), 1, "reference path must index \(token)")
        }
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'UNSETTLEDCHATSEARCHTOKEN';"
        ), 0, "unreferenced chat objects must stay outside FTS postings")

        let searched = try ESISDatabase(url: url, createIfNeeded: false)
        let indexedHits = try searched.chatIndexRows(
            sessionIDs: ["indexed-session"], matchingAny: ["SETTLEDCHATSEARCHTOKEN"])
        XCTAssertEqual(indexedHits.map(\.sessionID), ["indexed-session"])
        XCTAssertTrue(indexedHits.contains { $0.content.contains("SETTLEDCHATSEARCHTOKEN") })

        let fallbackHits = try searched.chatIndexRows(
            sessionIDs: ["fallback-session"], matchingAny: ["UNSETTLEDCHATSEARCHTOKEN"])
        XCTAssertEqual(fallbackHits.map(\.sessionID), ["fallback-session"])
        XCTAssertTrue(fallbackHits.contains { $0.content.contains("UNSETTLEDCHATSEARCHTOKEN") })
        searched.close()
    }

    /// v53: retrieval settlements are echoes of search results. Their result
    /// objects stay in is_objects for provenance but never enter the search
    /// projection, and updating one cannot retire a first-class object.
    func testRetrievalSettlementsNeverRegisterOrRetireSearchObjects() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-fts-retrieval-echo-\(UUID().uuidString).sqlite3")
        scratch.append(url)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        db.close()

        let echoID = String(repeating: "e", count: 64)
        let nextEchoID = String(repeating: "f", count: 64)
        let settledID = String(repeating: "c", count: 64)
        try executeRawSQLite(url, """
        INSERT INTO is_objects(object_id, byte_size, content, created_order, created_at) VALUES
          ('\(echoID)', length('RETRIEVALECHOONETOKEN'), 'RETRIEVALECHOONETOKEN', 940001, '2026-11-27T00:00:00Z'),
          ('\(nextEchoID)', length('RETRIEVALECHOTWOTOKEN'), 'RETRIEVALECHOTWOTOKEN', 940002, '2026-11-27T00:00:00Z'),
          ('\(settledID)', length('FIRSTCLASSSETTLEDTOKEN'), 'FIRSTCLASSSETTLEDTOKEN', 940003, '2026-11-27T00:00:00Z');
        INSERT INTO retrieval_settlements(
            demand_id, query, root_ids, inputs_digest, result_sha256, result_json,
            hit_count, status, settled_at, result_object_id
        ) VALUES(
            'R-ECHO-ONE', 'query', '[]', 'inputs', 'result', '{}',
            0, 'valid', '2026-11-27T00:00:00Z', '\(echoID)'
        );
        """)
        XCTAssertEqual(try rawSQLiteScalar(url, "SELECT COUNT(*) FROM is_search_indexed;"), 0,
                       "retrieval echo results must not enter the search projection")
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'RETRIEVALECHOONETOKEN';"
        ), 0, "retrieval echo results must not enter FTS postings")

        try executeRawSQLite(url, """
        UPDATE retrieval_settlements SET result_object_id='\(nextEchoID)'
         WHERE demand_id='R-ECHO-ONE';
        """)
        XCTAssertEqual(try rawSQLiteScalar(url, "SELECT COUNT(*) FROM is_search_indexed;"), 0,
                       "updating a retrieval result must not register the new echo")
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'RETRIEVALECHOTWOTOKEN';"
        ), 0)

        try executeRawSQLite(url, """
        INSERT INTO settlements(settlement_id, payload_object_id, validation_status)
        VALUES('is-retrieval:R-ECHO-ONE', '\(echoID)', 'IS_RETRIEVAL');
        """)
        XCTAssertEqual(try rawSQLiteScalar(url, "SELECT COUNT(*) FROM is_search_indexed;"), 0,
                       "the ES-visible IS_RETRIEVAL mirror of a search result must not register either")

        try executeRawSQLite(url, """
        UPDATE settlements SET payload_object_id='\(nextEchoID)'
         WHERE settlement_id='is-retrieval:R-ECHO-ONE';
        """)
        XCTAssertEqual(try rawSQLiteScalar(url, "SELECT COUNT(*) FROM is_search_indexed;"), 0,
                       "updating an IS_RETRIEVAL settlement must not register the new echo")

        try executeRawSQLite(url, """
        INSERT INTO settlements(settlement_id, payload_object_id)
        VALUES('S-ECHO-CONTROL', '\(settledID)');
        """)
        XCTAssertEqual(try rawSQLiteScalar(url, "SELECT COUNT(*) FROM is_search_indexed;"), 1,
                       "first-class settlements still register normally")
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'FIRSTCLASSSETTLEDTOKEN';"
        ), 1)

        try executeRawSQLite(url, """
        UPDATE retrieval_settlements SET result_object_id='\(echoID)'
         WHERE demand_id='R-ECHO-ONE';
        """)
        XCTAssertEqual(try rawSQLiteScalar(url, "SELECT COUNT(*) FROM is_search_indexed;"), 1,
                       "retrieval updates must not retire first-class objects")
        XCTAssertEqual(try rawSQLiteScalar(
            url, "SELECT COUNT(*) FROM is_objects_fts WHERE is_objects_fts MATCH 'FIRSTCLASSSETTLEDTOKEN';"
        ), 1)
        XCTAssertEqual(try rawSQLiteScalar(url, """
        SELECT COUNT(*) FROM sqlite_master
         WHERE type='trigger' AND name IN ('is_fts_retrieval_ai','is_fts_retrieval_au');
        """), 0, "v53 removes both retrieval registration triggers")
    }

}
