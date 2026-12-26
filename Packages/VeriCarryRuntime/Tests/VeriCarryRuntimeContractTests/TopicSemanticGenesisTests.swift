import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// v64 contract: topic identity has a single store (`topic_chains`, itself the genesis);
/// turns only have mid-filter labels (`turn_semantics`); attribution is not written here
/// (owner 2026-12-03: topic chain gets genesis, attribution still goes through the mainline path).
final class TopicSemanticGenesisTests: XCTestCase {
    private func open() throws -> (URL, ESISDatabase) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-topic-semantics-\(UUID().uuidString).sqlite3")
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return (url, db)
    }

    private func cleanup(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
    }

    private func seedTurn(
        _ db: ESISDatabase,
        session: String,
        turn: Int,
        question: String,
        answer: String = "已记录",
        withDigest: Bool = true
    ) throws -> TopicSemanticSource {
        let request = "r\(turn)"
        try db.recordExternalTurn(
            sessionID: session, provider: "local", requestID: request,
            userText: question, model: nil, createdAt: Date())
        try db.recordExternalResponse(
            sessionID: session, provider: "local", requestID: request,
            assistantText: answer, model: nil, createdAt: Date())
        _ = try db.recordTurnIndex(sessionID: session, turnIndex: turn, requestID: request, at: Date())
        let source = try TopicSemanticSource(
            sessionID: session, turnIndex: turn,
            expectedQuestionSHA256: TurnDigestText.sourceSHA256(question),
            expectedAnswerSHA256: TurnDigestText.sourceSHA256(answer))
        if withDigest {
            _ = try db.recordTurnDigest(
                sessionID: session, turnIndex: turn,
                digest: "轮次摘要：\(question)", keywords: "semantic-test",
                expectedQuestionSHA256: source.expectedQuestionSHA256,
                expectedAnswerSHA256: source.expectedAnswerSHA256)
        }
        return source
    }

    private func publication(
        source: TopicSemanticSource,
        semantics: String,
        topicID: String? = nil,
        clarification: TopicScopeClarificationRecord? = nil,
        contextRefs: [String] = []
    ) throws -> TopicSemanticPublication {
        try TopicSemanticPublication(
            topicID: topicID,
            clarification: clarification,
            observation: TurnSemanticObservation(
                turnRef: source.turnRef,
                approximateSemantics: semantics,
                contextRefs: contextRefs,
                suggestedTopicID: topicID))
    }

    // MARK: - schema

    func testV64AddedOnlySemanticsAndClarification() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        // Pin the v64 row, not v64 being the head: a later migration must not
        // break this contract.
        XCTAssertEqual(try db.count("schema_migrations WHERE version=64"), 1)
        XCTAssertGreaterThanOrEqual(ESISDatabase.currentSchemaVersion, 64)
        XCTAssertEqual(try db.count("""
            sqlite_master WHERE type='table'
              AND name IN ('turn_semantics', 'topic_scope_clarification')
            """), 2)
        XCTAssertEqual(try db.count("""
            sqlite_master WHERE type='table' AND name IN ('topic_genesis', 'topic_assignment')
            """), 0, "话题身份只有 topic_chains 一处，不再有第二张 genesis 表")
        XCTAssertEqual(try db.count("""
            sqlite_master WHERE type='trigger'
              AND name IN (
                'topic_scope_clarification_no_update', 'topic_scope_clarification_no_delete',
                'turn_semantics_no_update', 'turn_semantics_no_delete')
            """), 4)
    }

    // MARK: - Mid-filter labels

    func testGreetingRecordsSemanticsWithoutCreatingATopic() async throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        let source = try seedTurn(db, session: "greetings", turn: 1, question: "你好")
        let result = try await ExplicitTopicReferenceRouter().interpret(TopicSemanticRequest(
            turnRef: source.turnRef, currentText: "你好", context: [], topics: []))
        XCTAssertEqual(result.route.status, .nonTopic)
        try db.publishTopicSemantics(
            try publication(source: source, semantics: result.approximateSemantics),
            source: source)
        XCTAssertTrue(try db.allTopicGenesisIDs().isEmpty)
        let observation = try XCTUnwrap(try db.turnSemanticObservation(turnRef: source.turnRef))
        XCTAssertNil(observation.suggestedTopicID)
        XCTAssertTrue(try db.turnSemanticGroups(sessionID: source.sessionID).isEmpty)
    }

    func testRewriteOfOneTurnIsIdempotentAndConflictsAreRefused() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        let source = try seedTurn(db, session: "idem", turn: 1, question: "brief")
        let first = try publication(source: source, semantics: "证据不足")
        try db.publishTopicSemantics(first, source: source)
        try db.publishTopicSemantics(first, source: source)
        XCTAssertEqual(try db.count("turn_semantics"), 1)
        XCTAssertThrowsError(
            try db.publishTopicSemantics(
                try publication(source: source, semantics: "换个说法"), source: source),
            "one turn keeps one immutable label") { error in
            XCTAssertEqual(
                error as? TopicSemanticPersistenceError,
                .immutableConflict(kind: "turn_semantics", id: source.turnRef))
        }
    }

    func testSemanticLabelsStayOutOfDigestKeywordsAndObjectStore() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        let source = try seedTurn(db, session: "separation", turn: 1, question: "你好")
        let objectsBefore = try db.count("is_objects")
        let label = "简单问候，没有具体任务"
        try db.publishTopicSemantics(
            try publication(source: source, semantics: label), source: source)
        let digest = try XCTUnwrap(try db.turnDigest(sessionID: source.sessionID, turnIndex: 1))
        XCTAssertFalse(digest.digest.contains(label))
        XCTAssertFalse(digest.keywords.contains(label))
        XCTAssertEqual(try db.count("is_objects"), objectsBefore)
        XCTAssertEqual(
            try db.turnSemanticObservation(turnRef: source.turnRef)?.approximateSemantics, label)
    }

    // MARK: - Topic identity = topic_chains

    func testGenesisIsTheTopicChainAndReuseIsByParagraphHash() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        let source = try seedTurn(db, session: "session-a", turn: 1, question: "brief 相关")
        let paragraph = "讨论 brief 的话题定义、话题开头与后续语义归类。"
        let key = "genesis-" + TurnDigestText.sourceSHA256(paragraph)
        let genesis = try db.beginTopic(
            clientIdentityID: ESISDatabase.ownerNamespace,
            genesisKey: key, title: "brief 话题设计",
            definingParagraph: paragraph, initialQuestion: "brief 相关")
        XCTAssertEqual(
            try db.topicGenesisID(
                clientIdentityID: ESISDatabase.ownerNamespace, genesisKey: key),
            genesis.topicID, "同一段落只长一条话题链")
        XCTAssertEqual(
            try db.topicGenesis(topicID: genesis.topicID)?.definingParagraph, paragraph)

        try db.publishTopicSemantics(
            try publication(source: source, semantics: "brief 话题身份", topicID: genesis.topicID),
            source: source)
        XCTAssertEqual(
            try db.turnSemanticGroups(sessionID: source.sessionID), [1: genesis.topicID])
        XCTAssertEqual(try db.count("topic_assignments"), 0, "发布不写归属")
    }

    func testClarificationAppendsAndGenesisStaysImmutable() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        let source = try seedTurn(db, session: "clarify", turn: 1, question: "brief 范围")
        let genesis = try db.beginTopic(
            clientIdentityID: ESISDatabase.ownerNamespace,
            genesisKey: "genesis-clarify", title: "brief 话题设计",
            definingParagraph: "讨论 brief 的话题定义。")
        let clarification = try TopicScopeClarificationRecord(
            clarificationID: "c-1", topicID: genesis.topicID,
            clarification: "范围不含 brief 的渲染实现。",
            sourceRefs: [source.turnRef], createdAt: "2026-12-03T12:00:00Z")
        try db.publishTopicSemantics(
            try publication(
                source: source, semantics: "范围澄清",
                topicID: genesis.topicID, clarification: clarification),
            source: source)
        let effective = try XCTUnwrap(
            try db.effectiveTopicDefinition(topicID: genesis.topicID))
        XCTAssertEqual(effective.clarifications.map(\.clarificationID), ["c-1"])
        XCTAssertEqual(
            effective.renderedParagraph,
            "讨论 brief 的话题定义。\n范围不含 brief 的渲染实现。")
        XCTAssertThrowsError(
            try db.rawExec("UPDATE topic_chains SET title='x';"),
            "genesis 段落不可改")
        XCTAssertEqual(try db.effectiveTopicDefinition(topicID: genesis.topicID)?.title,
                       "brief 话题设计")
    }

    // MARK: - Rejection paths

    func testStaleSourceRejectsWholePublication() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        let source = try seedTurn(db, session: "stale", turn: 1, question: "原始问句")
        let stale = try TopicSemanticSource(
            sessionID: source.sessionID, turnIndex: 1,
            expectedQuestionSHA256: TurnDigestText.sourceSHA256("被改过的问句"),
            expectedAnswerSHA256: source.expectedAnswerSHA256)
        XCTAssertThrowsError(
            try db.publishTopicSemantics(
                try publication(source: source, semantics: "标签"), source: stale))
        XCTAssertNil(try db.turnSemanticObservation(turnRef: source.turnRef))
        XCTAssertEqual(try db.count("turn_semantics"), 0)
    }

    func testFutureEvidenceIsRejected() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        let source = try seedTurn(db, session: "causal", turn: 1, question: "问题一")
        _ = try seedTurn(db, session: "causal", turn: 2, question: "问题二")
        XCTAssertThrowsError(
            try db.publishTopicSemantics(
                try publication(
                    source: source, semantics: "标签", contextRefs: ["causal#2"]),
                source: source)) { error in
            XCTAssertEqual(error as? TopicSemanticPersistenceError, .futureEvidence("causal#2"))
        }
        XCTAssertNil(try db.turnSemanticObservation(turnRef: source.turnRef))
    }

    func testPublicationRejectsSuggestedTopicOutsideItsOwnTopic() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        let source = try seedTurn(db, session: "mismatch", turn: 1, question: "q")
        XCTAssertThrowsError(
            try TopicSemanticPublication(
                topicID: "topic-a",
                observation: TurnSemanticObservation(
                    turnRef: source.turnRef, approximateSemantics: "标签",
                    contextRefs: [], suggestedTopicID: "topic-b"))) { error in
            XCTAssertEqual(error as? TopicSemanticError, .publicationTopicMismatch)
        }
        XCTAssertThrowsError(
            try db.publishTopicSemantics(
                try publication(source: source, semantics: "标签", topicID: "topic-missing"),
                source: source)) { error in
            XCTAssertEqual(
                error as? TopicSemanticPersistenceError, .missingTopic("topic-missing"))
        }
    }

    // MARK: - Todo and context

    func testPendingSemanticsIncludesFoldedReuseAndIsSessionScoped() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        let first = try seedTurn(db, session: "folded", turn: 1, question: "brief 设计")
        let folded = try seedTurn(
            db, session: "folded", turn: 2, question: "brief 设计", withDigest: false)
        _ = try seedTurn(db, session: "other", turn: 1, question: "你好")
        XCTAssertEqual(try db.fillFoldedReuseDigests(sessionID: "folded").map(\.turn), [2])

        let pending = try db.turnsNeedingTopicSemantics(sessionID: "folded")
        XCTAssertEqual(pending.map(\.turnIndex), [1, 2])
        XCTAssertEqual(try db.turnsNeedingTopicSemantics(limit: 1).first?.sessionID, "folded")
        XCTAssertNil(try db.turnsNeedingTopicSemantics(sessionID: "missing").first)

        try db.publishTopicSemantics(
            try publication(source: first, semantics: "brief 话题"), source: first)
        try db.publishTopicSemantics(
            try publication(source: folded, semantics: "brief 话题"), source: folded)
        XCTAssertTrue(try db.turnsNeedingTopicSemantics(sessionID: "folded").isEmpty)
        XCTAssertEqual(try db.turnsNeedingTopicSemantics(sessionID: "other").map(\.turnIndex), [1])
    }

    func testPriorContextIsChronologicalBoundedAndExcludesCurrentTurn() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        for turn in 1...3 {
            _ = try seedTurn(
                db, session: "history", turn: turn,
                question: "问题\(turn)", answer: "回答\(turn)")
        }
        _ = try seedTurn(db, session: "unrelated", turn: 1, question: "外来内容")
        let context = try db.topicSemanticContext(sessionID: "history", before: 3, limit: 2)
        XCTAssertEqual(context.map(\.turnRef), ["history#1", "history#2"])
        XCTAssertEqual(context.map(\.text), ["用户：问题1\n助手：回答1", "用户：问题2\n助手：回答2"])
        XCTAssertTrue(try db.topicSemanticContext(sessionID: "history", before: 1).isEmpty)
        XCTAssertTrue(try db.topicSemanticContext(sessionID: "history", before: 3, limit: 0).isEmpty)
    }

    // MARK: - Segment keys

    func testTurnSemanticGroupsNamesOnlyTurnsWithATopic() throws {
        let (url, db) = try open()
        defer { db.close(); cleanup(url) }
        let topicID = try db.beginTopic(
            clientIdentityID: ESISDatabase.ownerNamespace,
            genesisKey: "genesis-groups", title: "话题",
            definingParagraph: "话题定义。").topicID
        for turn in 1...3 {
            let source = try seedTurn(db, session: "groups", turn: turn, question: "问题\(turn)")
            try db.publishTopicSemantics(
                try publication(
                    source: source, semantics: "标签\(turn)",
                    topicID: turn == 3 ? nil : topicID),
                source: source)
        }
        XCTAssertEqual(try db.turnSemanticGroups(sessionID: "groups"), [1: topicID, 2: topicID])
        XCTAssertTrue(try db.turnSemanticGroups(sessionID: "other").isEmpty)
    }

    // MARK: - wire

    func testWireAcceptsBareJSONAndRejectsFencesAndUnknownTopics() throws {
        let (genesis, topicID) = try beginTopicForWire()
        let topics = [try EffectiveTopicDefinition(genesis: genesis, clarifications: [])]
        let bare = #"{"approximate_semantics":"在讨论构型","status":"assigned","topic_id":"\#(topicID)","candidate_topic_ids":[]}"#
        let parsed = try TopicSemanticWire.parse(bare, topics: topics)
        XCTAssertEqual(parsed.route.status, .assigned)
        XCTAssertEqual(parsed.route.topicID, topicID)

        XCTAssertThrowsError(try TopicSemanticWire.parse(
            "```json\n" + bare + "\n```", topics: topics)) { error in
            XCTAssertEqual(error as? TopicSemanticWireError, .malformedJSON)
        }
        XCTAssertThrowsError(try TopicSemanticWire.parse(
            #"{"approximate_semantics":"x","status":"assigned","topic_id":"nope","candidate_topic_ids":[]}"#,
            topics: topics)) { error in
            XCTAssertEqual(error as? TopicSemanticWireError, .unknownTopic("nope"))
        }
        XCTAssertThrowsError(try TopicSemanticWire.parse(
            #"{"approximate_semantics":"x","status":"new-topic","topic_id":null,"candidate_topic_ids":[]}"#,
            topics: topics)) { error in
            XCTAssertEqual(error as? TopicSemanticWireError, .missingNewTopicDefinition)
        }
    }

    func testWireCreatesGenesisDefinitionOnlyForNewTopic() throws {
        let parsed = try TopicSemanticWire.parse(
            #"{"approximate_semantics":"新话题","status":"new-topic","topic_id":null,"candidate_topic_ids":[],"title":"构型","defining_paragraph":"讨论 A 型构型的分界。"}"#,
            topics: [])
        XCTAssertEqual(parsed.route.status, .newTopic)
        XCTAssertEqual(parsed.newTopic?.title, "构型")
        XCTAssertEqual(parsed.newTopic?.definingParagraph, "讨论 A 型构型的分界。")

        let (genesis, topicID) = try beginTopicForWire()
        let assigned = try TopicSemanticWire.parse(
            #"{"approximate_semantics":"旧话题","status":"assigned","topic_id":"\#(topicID)","candidate_topic_ids":[]}"#,
            topics: [try EffectiveTopicDefinition(genesis: genesis, clarifications: [])])
        XCTAssertNil(assigned.newTopic, "assigned 不允许携带 genesis 定义")
        XCTAssertThrowsError(try TopicSemanticWire.parse(
            #"{"approximate_semantics":"旧话题","status":"assigned","topic_id":"\#(topicID)","candidate_topic_ids":[],"title":"多给了"}"#,
            topics: [try EffectiveTopicDefinition(genesis: genesis, clarifications: [])])) { error in
            XCTAssertEqual(error as? TopicSemanticWireError, .invalidRoute)
        }
    }

    private func beginTopicForWire() throws -> (TopicGenesis, String) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-wire-\(UUID().uuidString).sqlite3")
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        defer {
            db.close()
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
            }
        }
        let genesis = try db.beginTopic(
            clientIdentityID: ESISDatabase.ownerNamespace,
            genesisKey: "genesis-wire", title: "构型",
            definingParagraph: "讨论 A 型构型的分界。")
        return (genesis, genesis.topicID)
    }
}
