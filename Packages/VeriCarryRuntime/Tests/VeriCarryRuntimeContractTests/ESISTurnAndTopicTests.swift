import Dispatch
import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Turn ledger and topic suite: topic chain genesis/assignments/brief fold,
/// latest-question lookup, server settlement turn allocation, declared auxiliary
/// precedence, legacy client turn indexes and canonical demand-input encoding.
final class ESISTurnAndTopicTests: ESISDatabaseTestCase {

    func testTopicChainGenesisIsIdempotentAndConflictsFailClosed() throws {
        let (url, db) = try open("topic-genesis")
        defer { db.close(); cleanup(url) }
        XCTAssertEqual(try db.schemaVersion(), ESISDatabase.currentSchemaVersion)

        let genesis = try db.beginTopic(
            clientIdentityID: "owner", genesisKey: "topic-1",
            title: "Topic chain", definingParagraph: "Design append-only topic chains.",
            initialQuestion: "How do topics resume?")
        let replay = try db.beginTopic(
            clientIdentityID: "owner", genesisKey: "topic-1",
            title: "Topic chain", definingParagraph: "Design append-only topic chains.",
            initialQuestion: "How do topics resume?")
        XCTAssertEqual(replay, genesis)
        XCTAssertThrowsError(try db.beginTopic(
            clientIdentityID: "owner", genesisKey: "topic-1",
            title: "Different", definingParagraph: "Design append-only topic chains.",
            initialQuestion: "How do topics resume?"))
        XCTAssertThrowsError(try db.beginTopic(
            clientIdentityID: "owner", genesisKey: "empty",
            title: "Empty", definingParagraph: "   "))
        XCTAssertEqual(try db.count("topic_chains"), 1)
        let snapshot = try XCTUnwrap(db.topicSnapshot(topicID: genesis.topicID))
        XCTAssertEqual(snapshot.genesis, genesis)
        XCTAssertEqual(snapshot.segments.count, 1)
        XCTAssertNil(snapshot.segments.first?.parentSegmentID)
        XCTAssertEqual(snapshot.events.map(\.kind), ["genesis", "segment_opened"])
    }

    func testTopicChainLeaveReturnAndImmutability() throws {
        let (url, db) = try open("topic-lifecycle")
        defer { db.close(); cleanup(url) }
        let genesis = try db.beginTopic(
            clientIdentityID: "owner", genesisKey: "topic-1",
            title: "Topic chain", definingParagraph: "Append-only topic lifecycle.")
        let first = try XCTUnwrap(db.topicSnapshot(topicID: genesis.topicID)?.segments.first)
        _ = try db.assignTurnToTopic(
            topicID: genesis.topicID, segmentID: first.segmentID,
            clientIdentityID: "owner", assignmentKey: "session-a:request-1",
            sessionID: "session-a", requestID: "request-1",
            approximateSemantics: "First session opens the topic.",
            assignment: .assigned, method: "test")
        _ = try db.appendTopicDelta(
            topicID: genesis.topicID, segmentID: first.segmentID,
            deltaKey: "d1", payload: ["completed": "genesis model"])
        let fork = try db.leaveTopic(topicID: genesis.topicID, eventKey: "leave-1")
        XCTAssertEqual(fork.kind, "fork_point")
        XCTAssertEqual(try db.leaveTopic(topicID: genesis.topicID, eventKey: "leave-1"), fork)
        XCTAssertThrowsError(try db.rawExec("UPDATE topic_segments SET opened_at='x';"))
        XCTAssertThrowsError(try db.rawExec("DELETE FROM topic_events;"))

        let second = try db.returnToTopic(
            topicID: genesis.topicID, openingEventKey: "return-1")
        XCTAssertEqual(second.parentSegmentID, first.segmentID)
        XCTAssertEqual(second.segmentOrdinal, 2)
        _ = try db.assignTurnToTopic(
            topicID: genesis.topicID, segmentID: second.segmentID,
            clientIdentityID: "owner", assignmentKey: "session-b:request-1",
            sessionID: "session-b", requestID: "request-1",
            approximateSemantics: "A later session resumes the same topic.",
            assignment: .assigned, method: "test")
        XCTAssertEqual(
            try db.returnToTopic(topicID: genesis.topicID, openingEventKey: "return-1"),
            second)
        XCTAssertThrowsError(try db.returnToTopic(
            topicID: genesis.topicID, openingEventKey: "return-while-open"))
        let snapshot = try XCTUnwrap(db.topicSnapshot(topicID: genesis.topicID))
        XCTAssertEqual(snapshot.segments.map(\.segmentOrdinal), [1, 2])
        XCTAssertEqual(snapshot.events.filter { $0.kind == "fork_point" }.count, 1)
        XCTAssertEqual(snapshot.events.filter { $0.kind == "segment_opened" }.count, 2)
        XCTAssertEqual(snapshot.assignments.map(\.sessionID), ["session-a", "session-b"])
        XCTAssertEqual(snapshot.assignments.map(\.segmentID), [first.segmentID, second.segmentID])
    }

    func testTopicAssignmentsAreIdempotentAndKeepSemanticsSeparate() throws {
        let (url, db) = try open("topic-assignment")
        defer { db.close(); cleanup(url) }
        let genesis = try db.beginTopic(
            clientIdentityID: "owner", genesisKey: "topic-1",
            title: "Brief", definingParagraph: "Brief design and implementation discussion.")
        let segment = try XCTUnwrap(db.topicSnapshot(topicID: genesis.topicID)?.segments.first)
        let source = TopicSourceReference(
            kind: "turn_digest", identifier: "session-1:1", sha256: "abc")
        let assignment = try db.assignTurnToTopic(
            topicID: genesis.topicID, segmentID: segment.segmentID,
            clientIdentityID: "owner", assignmentKey: "session-1:request-1",
            sessionID: "session-1", requestID: "request-1",
            approximateSemantics: "A question about brief design.",
            assignment: .assigned, method: "defining-paragraph-semantic-match",
            sourceReferences: [source])
        XCTAssertEqual(try db.assignTurnToTopic(
            topicID: genesis.topicID, segmentID: segment.segmentID,
            clientIdentityID: "owner", assignmentKey: "session-1:request-1",
            sessionID: "session-1", requestID: "request-1",
            approximateSemantics: "A question about brief design.",
            assignment: .assigned, method: "defining-paragraph-semantic-match",
            sourceReferences: [source]), assignment)
        XCTAssertThrowsError(try db.assignTurnToTopic(
            topicID: genesis.topicID, segmentID: segment.segmentID,
            clientIdentityID: "owner", assignmentKey: "session-1:request-1",
            sessionID: "session-1", requestID: "request-1",
            approximateSemantics: "Changed semantics.",
            assignment: .assigned, method: "defining-paragraph-semantic-match",
            sourceReferences: [source]))
        XCTAssertThrowsError(try db.assignTurnToTopic(
            segmentID: segment.segmentID,
            clientIdentityID: "owner", assignmentKey: "session-1:request-2",
            sessionID: "session-1", requestID: "request-2",
            approximateSemantics: "Ambiguous segment without topic.",
            assignment: .ambiguous, method: "test"))
        let nonTopic = try db.assignTurnToTopic(
            clientIdentityID: "owner", assignmentKey: "session-1:request-2",
            sessionID: "session-1", requestID: "request-2",
            approximateSemantics: "Simple greeting with no work task.",
            assignment: .nonTopic, method: "defining-paragraph-semantic-match")
        XCTAssertNil(nonTopic.topicID)
        _ = try db.leaveTopic(topicID: genesis.topicID, eventKey: "leave-1")
        XCTAssertThrowsError(try db.assignTurnToTopic(
            topicID: genesis.topicID, segmentID: segment.segmentID,
            clientIdentityID: "owner", assignmentKey: "session-1:request-3",
            sessionID: "session-1", requestID: "request-3",
            approximateSemantics: "Late assignment.",
            assignment: .assigned, method: "test"))
        let snapshot = try XCTUnwrap(db.topicSnapshot(topicID: genesis.topicID))
        XCTAssertEqual(snapshot.assignments, [assignment])
        XCTAssertEqual(snapshot.assignments.first?.sourceReferences, [source])
    }

    func testTopicBriefFoldIsDeterministicAndNeverUsesFutureDeltaAtFork() throws {
        let (url, db) = try open("topic-brief")
        defer { db.close(); cleanup(url) }
        let genesis = try db.beginTopic(
            clientIdentityID: "owner", genesisKey: "topic-1",
            title: "Brief", definingParagraph: "Stable genesis paragraph.")
        let first = try XCTUnwrap(db.topicSnapshot(topicID: genesis.topicID)?.segments.first)
        _ = try db.appendTopicDelta(
            topicID: genesis.topicID, segmentID: first.segmentID,
            deltaKey: "d1", kind: "progress",
            payload: ["completed": "model", "achievements": "v55", "problems": "pending"],
            sourceReferences: [.init(kind: "digest", identifier: "d1", sha256: "sha")])
        let beforeFork = try db.renderTopicBrief(topicID: genesis.topicID)
        XCTAssertEqual(beforeFork, try db.renderTopicBrief(topicID: genesis.topicID))
        XCTAssertTrue(try XCTUnwrap(beforeFork).contains("Stable genesis paragraph."))
        XCTAssertTrue(try XCTUnwrap(beforeFork).contains("model"))
        _ = try db.leaveTopic(topicID: genesis.topicID, eventKey: "leave-1")
        let second = try db.returnToTopic(
            topicID: genesis.topicID, openingEventKey: "return-1")
        _ = try db.appendTopicDelta(
            topicID: genesis.topicID, segmentID: second.segmentID,
            deltaKey: "d2", kind: "scope_clarification",
            payload: ["completed": "model plus resume", "scope_clarification": "Cross-session topics."])
        let afterReturn = try db.renderTopicBrief(topicID: genesis.topicID)
        XCTAssertTrue(try XCTUnwrap(afterReturn).contains("model plus resume"))
        XCTAssertTrue(try XCTUnwrap(afterReturn).contains("Cross-session topics."))
        XCTAssertTrue(try XCTUnwrap(beforeFork).contains("model\n"))
        XCTAssertFalse(try XCTUnwrap(beforeFork).contains("model plus resume"))
    }
    /// The last stored question, read through the object the chat row points at.
    /// The side-call classifier compares against it: an empty chat row or an
    /// assistant row must never look like a question.
    func testLatestUserQuestionTextReadsTheStoredQuestion() throws {
        let (url, db) = try open("latest-question")
        defer { db.close(); cleanup(url) }
        XCTAssertNil(try db.latestUserQuestionText(sessionID: "s"))
        _ = try db.appendChatMessage(
            sessionID: "s", role: "user", content: "查看进展",
            model: nil, createdAt: Date(), requestID: "r1")
        XCTAssertEqual(try db.latestUserQuestionText(sessionID: "s"), "查看进展")
        _ = try db.appendChatMessage(
            sessionID: "s", role: "user", content: "新问题",
            model: nil, createdAt: Date(), requestID: "r2")
        XCTAssertEqual(try db.latestUserQuestionText(sessionID: "s"), "新问题")
        _ = try db.appendChatMessage(
            sessionID: "x", role: "assistant", content: "回答",
            model: nil, createdAt: Date(), requestID: "r3")
        XCTAssertNil(try db.latestUserQuestionText(sessionID: "x"),
                     "an assistant row is not a question")
        // This process's own digest prompt is stored as a local user row too.
        // It is bookkeeping, not something the client asked: a side call must
        // still compare against the real question behind it.
        _ = try db.appendChatMessage(
            sessionID: "s", role: "user", content: "你在给一个信息空间写轮次摘要",
            model: nil, createdAt: Date(), eligibility: .internalOperation,
            requestID: "r4")
        XCTAssertEqual(try db.latestUserQuestionText(sessionID: "s"), "新问题")
    }

    func testServerSettlementAllocatesOneTurnForSevenConcurrentDuplicates() throws {
        let (url, db) = try open("l63-concurrent-duplicates")
        defer { db.close(); cleanup(url) }
        let sessionID = "concurrent-session"
        let question = "同一个问题"
        let answer = "同一个回答"
        let requests = (0..<7).map { "request-\($0)" }
        for requestID in requests {
            let userID = try db.appendChatMessage(
                sessionID: sessionID, role: "user", content: question,
                model: nil, createdAt: Date(), requestID: requestID)
            _ = try db.commitChatTurn(
                sessionID: sessionID, userMessageID: userID,
                assistantText: answer, model: nil, createdAt: Date(),
                requestID: requestID)
        }

        let lock = NSLock()
        var decisions = [ESISDatabase.TurnSettlementDecision]()
        var failures = [Error]()
        DispatchQueue.concurrentPerform(iterations: requests.count) { index in
            do {
                let worker = try ESISDatabase(url: url, createIfNeeded: false)
                defer { worker.close() }
                let decision = try worker.settleLiveTurn(
                    sessionID: sessionID, requestID: requests[index],
                    question: question, answer: answer, declaredAux: false,
                    transcriptAuxiliary: false)
                lock.withLock { decisions.append(decision) }
            } catch {
                lock.withLock { failures.append(error) }
            }
        }
        XCTAssertTrue(failures.isEmpty, "\(failures)")
        XCTAssertEqual(decisions.filter { $0.disposition == "accepted" }.count, 1)
        XCTAssertEqual(decisions.filter { $0.disposition == "fingerprint" }.count, 6)
        XCTAssertEqual(decisions.compactMap(\.turnIndex), [1])
        XCTAssertEqual(try db.count("chat_turn_ledger"), 1)
        XCTAssertEqual(try db.count("turn_dispositions"), 6)
        XCTAssertEqual(try db.turnLedger(sessionID: sessionID).missing, [])
    }

    func testServerSettlementKeepsDifferentAnswersAndScopesSeparate() throws {
        let (url, db) = try open("l63-negative-controls")
        defer { db.close(); cleanup(url) }
        let first = try db.settleLiveTurn(
            sessionID: "scope-a", requestID: "first", question: "same question",
            answer: "answer A", declaredAux: false, transcriptAuxiliary: false)
        let differentAnswer = try db.settleLiveTurn(
            sessionID: "scope-a", requestID: "second", question: "same question",
            answer: "answer B", declaredAux: false, transcriptAuxiliary: false)
        let differentScope = try db.settleLiveTurn(
            sessionID: "scope-b", requestID: "first", question: "same question",
            answer: "answer A", declaredAux: false, transcriptAuxiliary: false)
        XCTAssertEqual(first.turnIndex, 1)
        XCTAssertEqual(differentAnswer.turnIndex, 2)
        XCTAssertEqual(differentScope.turnIndex, 1)
        XCTAssertEqual(try db.count("turn_dispositions"), 0)

        let expired = try db.settleLiveTurn(
            sessionID: "scope-a", requestID: "expired", question: "same question",
            answer: "answer A", declaredAux: false, transcriptAuxiliary: false,
            at: Date().addingTimeInterval(30))
        XCTAssertEqual(expired.turnIndex, 3)
    }

    func testDeclaredAuxiliaryWinsAndNoSuggestionTranscriptFoldsWithoutAnswerOverlap() throws {
        let (url, db) = try open("l63-auxiliary")
        defer { db.close(); cleanup(url) }
        _ = try db.settleLiveTurn(
            sessionID: "aux", requestID: "primary", question: "question",
            answer: "real answer", declaredAux: false, transcriptAuxiliary: false)
        let declared = try db.settleLiveTurn(
            sessionID: "aux", requestID: "declared", question: "question",
            answer: "different answer", declaredAux: true, transcriptAuxiliary: false)
        let fingerprint = try db.settleLiveTurn(
            sessionID: "aux", requestID: "fingerprint", question: "question",
            answer: "NO_SUGGESTION", declaredAux: false, transcriptAuxiliary: true)
        XCTAssertEqual(declared.disposition, "aux_header")
        XCTAssertEqual(declared.basis, "declared_auxiliary")
        XCTAssertEqual(fingerprint.disposition, "fingerprint")
        XCTAssertEqual(fingerprint.basis, "no_suggestion_transcript")
        XCTAssertEqual(try db.turnLedger(sessionID: "aux").highest, 1)
        XCTAssertEqual(try db.count("turn_dispositions"), 2)

        let earlyAux = try db.settleLiveTurn(
            sessionID: "early-aux", requestID: "aux-first", question: "early question",
            answer: "NO_SUGGESTION", declaredAux: false, transcriptAuxiliary: true)
        XCTAssertNil(earlyAux.turnIndex)
        let latePrimary = try db.settleLiveTurn(
            sessionID: "early-aux", requestID: "primary-later", question: "early question",
            answer: "primary answer", declaredAux: false, transcriptAuxiliary: false)
        XCTAssertEqual(latePrimary.turnIndex, 1)
        XCTAssertEqual(try db.turnDispositions(sessionID: "early-aux").first?.canonicalTurnIndex, 1)
    }

    func testLegacyClientTurnIndexesArePreservedButExcludedFromLedger() throws {
        let (url, db) = try open("l63-legacy")
        defer { db.close(); cleanup(url) }
        try db.rawExec("""
            INSERT INTO chat_turn_ledger(session_id, turn_index, request_id, seen_at)
            VALUES ('codex-01a1dbc5-feb8-7851-b8b8-9ffff000d986', 20261134,
                    'polluted-request', '2026-11-29T00:00:00Z');
            DELETE FROM schema_migrations WHERE version>=57;
            DROP TABLE turn_dispositions;
            """)
        try db.runMigrations()
        let ledger = try db.turnLedger(
            sessionID: "codex-01a1dbc5-feb8-7851-b8b8-9ffff000d986")
        XCTAssertEqual(ledger.highest, 0)
        XCTAssertEqual(ledger.entered, 0)
        XCTAssertEqual(ledger.missing, [])
        XCTAssertEqual(try db.count("chat_turn_ledger"), 1)
        let disposition = try db.scalarCount("""
            SELECT COUNT(*) FROM turn_dispositions
             WHERE disposition='legacy_turn_index'
               AND session_id='codex-01a1dbc5-feb8-7851-b8b8-9ffff000d986'
               AND source_turn_index=20261134;
            """)
        XCTAssertEqual(disposition, 1)
        let allocated = try db.settleLiveTurn(
            sessionID: "codex-01a1dbc5-feb8-7851-b8b8-9ffff000d986",
            requestID: "clean-request", question: "new question", answer: "new answer",
            declaredAux: false, transcriptAuxiliary: false)
        XCTAssertEqual(allocated.turnIndex, 1)
    }

    // MARK: - Canonical demand-input collision regressions
    func testCanonicalDemandInputSeparatesDelimiterCollisionAndPreservesLegacyEncoding() throws {
        let digestA = NativeSHA256.hexDigest(Data("alpha".utf8))
        let digestB = NativeSHA256.hexDigest(Data("beta".utf8))

        let singleRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-canonical-single-\(UUID().uuidString)", isDirectory: true)
        let splitRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-canonical-split-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: singleRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: splitRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: singleRoot)
            try? FileManager.default.removeItem(at: splitRoot)
        }

        // One path serializes to the same legacy bytes as two different paths:
        // r/a=<digestB>;r/foo=<digestA>.
        let ambiguousDirectory = singleRoot
            .appendingPathComponent("a=\(digestB);r", isDirectory: true)
        try FileManager.default.createDirectory(at: ambiguousDirectory, withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: ambiguousDirectory.appendingPathComponent("foo"))
        try Data("beta".utf8).write(to: splitRoot.appendingPathComponent("a"))
        try Data("alpha".utf8).write(to: splitRoot.appendingPathComponent("foo"))

        let singleURL = tempURL("canonical-demand-single")
        let splitURL = tempURL("canonical-demand-split")
        let singleDB = try ESISDatabase(url: singleURL)
        let splitDB = try ESISDatabase(url: splitURL)
        defer {
            singleDB.close()
            splitDB.close()
            cleanup(singleURL)
            cleanup(splitURL)
        }
        try singleDB.runMigrations()
        try splitDB.runMigrations()
        _ = try singleDB.settleWorkRootContents(
            rootID: "r", rootURL: singleRoot, carryText: false)
        _ = try splitDB.settleWorkRootContents(
            rootID: "r", rootURL: splitRoot, carryText: false)

        let single = try singleDB.canonicalDemandInput(query: "q", rootIDs: ["r"])
        let split = try splitDB.canonicalDemandInput(query: "q", rootIDs: ["r"])
        let collidingLegacy = "q|r/a=\(digestB);r/foo=\(digestA)"

        XCTAssertEqual(split.canonical, collidingLegacy,
                       "delimiter-free inputs retain the historical canonical bytes")
        XCTAssertTrue(single.canonical.hasPrefix("\u{001E}vericarry-demand-input-v2:"))
        XCTAssertNotEqual(single.canonical, split.canonical,
                          "one delimiter-bearing path must not alias two distinct source files")
        XCTAssertNotEqual(single.digest, split.digest,
                          "different source inventories must produce different demand digests")
    }

    func testCanonicalDemandInputRejectsReservedControlCharacter() throws {
        let reserved = "\u{001E}"
        let databaseURL = tempURL("canonical-demand-reserved")
        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()

        // Windows refuses a file name carrying a control character outright
        // (ERROR_INVALID_NAME), so a settled inventory cannot hold one there:
        // the platform already fails closed before the canonical form is built.
        #if !os(Windows)
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-canonical-reserved-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try Data("reserved source".utf8)
            .write(to: rootURL.appendingPathComponent("bad\(reserved)name.txt"))
        defer { try? FileManager.default.removeItem(at: rootURL) }
        _ = try db.settleWorkRootContents(
            rootID: "safe-root", rootURL: rootURL, carryText: false)
        #endif

        XCTAssertThrowsError(try db.canonicalDemandInput(
            query: "bad\(reserved)query", rootIDs: ["safe-root"]))
        XCTAssertThrowsError(try db.canonicalDemandInput(
            query: "ordinary query", rootIDs: ["bad\(reserved)root"]))
        #if !os(Windows)
        XCTAssertThrowsError(try db.canonicalDemandInput(
            query: "ordinary query", rootIDs: ["safe-root"]),
            "a source path containing the reserved control character must fail closed")
        #endif
    }
}
