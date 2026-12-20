import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// ES -> IS -> ES seam, core retrieval and demand state machine: index without
/// entity copies, demand over physical and chat information, chat turn terminal
/// standing, advancement/reuse/supersede rules and chat/information indexing.
/// Dependencies live in InformationLoopDependencyTests, settlement atomicity in
/// InformationLoopSettlementTests, query/envelope rules in
/// InformationLoopQueryTests, and commit/concurrency in
/// InformationLoopCommitConcurrencyTests.
final class InformationLoopTests: ESISDatabaseTestCase {

    override var tempDatabasePrefix: String { "loop" }

    // MARK: - Index without entity copies

    /// The chat keyword prefilter is a necessary condition, never a filter: a
    /// row it drops could not have produced a citation, and the scope
    /// projection must keep seeing every committed line digest for digest.
    func testChatPrefilterDropsOnlyRowsThatCannotBeCited() throws {
        let (url, db) = try open("chat-prefilter")
        defer { cleanup(url) }
        let turns: [(String, String)] = [
            ("MLX prefill 度量", "MLX 预填 1731 token"),
            ("内存压力", "黄色持续 28 s"),
            ("50% 命中率", "a_b 变量名"),
            ("nothing here", "also nothing"),
        ]
        for (index, turn) in turns.enumerated() {
            let stamp = Date(timeIntervalSince1970: Double(index))
            let userID = try db.appendChatMessage(
                sessionID: "s", role: "user", content: turn.0,
                model: nil, createdAt: stamp)
            try db.commitChatTurn(
                sessionID: "s", userMessageID: userID, assistantText: turn.1,
                model: nil, createdAt: stamp)
        }
        let all = try db.chatIndexRows(sessionIDs: ["s"])
        XCTAssertEqual(all.count, 8)

        let scope = try db.chatScopeRows(sessionIDs: ["s"])
        XCTAssertEqual(scope.map(\.messageID), all.map(\.messageID))
        XCTAssertEqual(scope.map(\.contentSHA256), all.map(\.contentSHA256))

        // Case, CJK and LIKE metacharacters: the prefilter keeps exactly the
        // rows a case-insensitive substring scan would keep.
        for term in ["mlx", "MLX", "预填", "50%", "a_b", "zzz"] {
            let kept = try db.chatIndexRows(sessionIDs: ["s"], matchingAny: [term])
            let expected = all.filter {
                $0.content.lowercased().contains(term.lowercased())
            }
            XCTAssertEqual(kept.map(\.itemID), expected.map(\.itemID), "term \(term)")
        }
    }

    func testIndexOnlySettlementReadsVerifiedBytesFromLocator() throws {
        let (url, db) = try open("index-only")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("line one\nneedle body\n", to: root, name: "doc.md")

        let report = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        XCTAssertTrue(report.indexOnly)
        XCTAssertEqual(report.bytesAddressed, 0, "entity bytes must not be copied")
        XCTAssertGreaterThan(report.entityBytesRead, 0)
        XCTAssertEqual(
            try rawText(url, "SELECT COUNT(*) FROM file_contents WHERE object_id IS NOT NULL;"),
            "0")

        let hits = try db.searchSettledContent(query: "needle", rootID: "work")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.lineNo, 2)

        let carried = try db.carriedFileContent(rootID: "work", relativePath: "doc.md")
        XCTAssertEqual(carried?.content, Data("line one\nneedle body\n".utf8))

        // A changed file no longer matches the settled digest and is not a hit.
        try write("different\n", to: root, name: "doc.md")
        XCTAssertTrue(try db.searchSettledContent(query: "needle", rootID: "work").isEmpty)
        XCTAssertThrowsError(
            try db.carriedFileContent(rootID: "work", relativePath: "doc.md")
        ) { error in
            guard case .staleExternalSource(let rootID, let relativePath)? =
                    error as? ESISDatabase.DatabaseError else {
                return XCTFail("expected staleExternalSource, got: \(error)")
            }
            XCTAssertEqual(rootID, "work")
            XCTAssertEqual(relativePath, "doc.md")
        }
    }

    func testSettledFileRowsAppliesMultiRootScopeBeforeMaterializingRows() throws {
        let (url, db) = try open("settled-file-root-scope")
        let rootA = try makeWorkRoot()
        let rootB = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }

        try write("alpha needle", to: rootA, name: "a.md")
        try write("beta needle", to: rootB, name: "b.md")
        _ = try db.settleWorkRootContents(
            rootID: "root-a", rootURL: rootA, carryText: true)
        _ = try db.settleWorkRootContents(
            rootID: "root-b", rootURL: rootB, carryText: true)

        let scoped = try db.settledFileRows(rootIDs: ["root-b", "root-a", "root-b"])
        XCTAssertEqual(scoped.map(\.rootID), ["root-a", "root-b"])
        XCTAssertEqual(scoped.map(\.relativePath), ["a.md", "b.md"])
        var streamedPaths: [String] = []
        try db.forEachSettledFileRow(rootIDs: ["root-b", "root-a", "root-b"]) { row in
            streamedPaths.append("\(row.rootID)/\(row.relativePath)")
        }
        XCTAssertEqual(streamedPaths, ["root-a/a.md", "root-b/b.md"])

        // Empty scope remains the established all-roots contract.
        let all = try db.settledFileRows(rootIDs: [])
        XCTAssertEqual(Set(all.map(\.rootID)), Set(["root-a", "root-b"]))
        XCTAssertTrue(try db.settledFileRows(rootIDs: ["not-registered"]).isEmpty)
    }

    // MARK: - Demand over physical and chat information

    func testDemandResolvesFilesAndChatThenReusesSettlement() throws {
        let (url, db) = try open("demand")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("needle in file", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        let chatUserID = try db.appendChatMessage(
            sessionID: "s1", role: "user", content: "needle in chat",
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: "s1", userMessageID: chatUserID,
            assistantText: "记下了", model: nil, createdAt: Date())

        let loop = InformationLoop(database: db)
        let first = try loop.resolve(.init(
            sessionID: "s1", query: "needle", includeChat: true,
            chatSessionIDs: ["s1"]))
        XCTAssertFalse(first.reused)
        XCTAssertEqual(Set(first.hits.map(\.kind)), ["file", "chat"])
        XCTAssertEqual(try rawText(url,
            "SELECT state FROM information_demands WHERE demand_id='\(first.demandID)';"),
            "RESOLVED")
        XCTAssertFalse(first.retrievalSettlementID.isEmpty)
        XCTAssertEqual(try rawText(url,
            "SELECT validation_status FROM settlements WHERE settlement_id='\(first.retrievalSettlementID)';"),
            "IS_RETRIEVAL")
        XCTAssertEqual(try rawText(url,
            "SELECT COUNT(*) FROM information_advancements;"), "0")

        let second = try loop.resolve(.init(
            sessionID: "s1", query: "needle", includeChat: true,
            chatSessionIDs: ["s1"]))
        XCTAssertTrue(second.reused)
        XCTAssertEqual(second.demandID, first.demandID)
        XCTAssertEqual(second.resultSHA256, first.resultSHA256)
        XCTAssertEqual(second.hits, first.hits)

        let payload = try XCTUnwrap(
            try db.informationRetrievalPayload(demandID: first.demandID))
        XCTAssertEqual(NativeSHA256.hexDigest(payload), first.resultSHA256)
    }

    func testExternalClientDemandReadsOwnChatButNotHostFileRoots() throws {
        let (url, db) = try open("external-client-root-isolation")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("private host file secret needle", to: root, name: "private.md")
        _ = try db.settleWorkRootContents(
            rootID: "owner-work", rootURL: root, carryText: true)

        let clientID = String(repeating: "a", count: 64)
        let sessionID = "mcp-\(clientID)-agent-session"
        let userID = try db.appendChatMessage(
            sessionID: sessionID, role: "user", content: "client needle",
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: sessionID, userMessageID: userID,
            assistantText: "client-owned result", model: nil, createdAt: Date())

        let result = try InformationLoop(database: db).resolve(.init(
            sessionID: sessionID,
            clientIdentityID: clientID,
            query: "needle",
            includeRoots: false,
            includeChat: true,
            chatSessionIDs: []))
        XCTAssertTrue(result.hits.contains { $0.kind == "chat" })
        XCTAssertFalse(result.hits.contains { $0.kind == "file" })
        XCTAssertFalse(result.hits.contains {
            $0.lineText.contains("private host file secret")
        })
    }

    func testDemandCacheIdentityIncludesEffectiveLimitAndExplicitRootScope() throws {
        let (url, db) = try open("demand-cache-limit-scope")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("needle alpha", to: root, name: "a.md")
        try write("needle beta", to: root, name: "b.md")
        _ = try db.settleWorkRootContents(
            rootID: "limit-root", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        let one = try loop.resolve(.init(
            sessionID: "s-limit", requestIdentity: "request-limit",
            query: "needle", rootIDs: ["limit-root"],
            includeChat: false, limit: 1))
        XCTAssertEqual(one.hits.count, 1)
        XCTAssertFalse(one.reused)

        let two = try loop.resolve(.init(
            sessionID: "s-limit", requestIdentity: "request-limit",
            query: "needle", rootIDs: ["limit-root"],
            includeChat: false, limit: 2))
        XCTAssertEqual(two.hits.count, 2)
        XCTAssertNotEqual(two.demandID, one.demandID)
        XCTAssertFalse(two.reused)

        let twoAgain = try loop.resolve(.init(
            sessionID: "s-limit", requestIdentity: "request-limit",
            query: "needle", rootIDs: ["limit-root"],
            includeChat: false, limit: 2))
        XCTAssertTrue(twoAgain.reused)
        XCTAssertEqual(twoAgain.hits, two.hits)

        // Explicit root scopes with no current file rows still differ. The
        // current source inventory cannot erase the scope the caller named.
        let emptyA = try loop.resolve(.init(
            sessionID: "s-scope", requestIdentity: "request-scope",
            query: "needle", rootIDs: ["empty-a"],
            includeChat: false, limit: 1))
        let emptyB = try loop.resolve(.init(
            sessionID: "s-scope", requestIdentity: "request-scope",
            query: "needle", rootIDs: ["empty-b"],
            includeChat: false, limit: 1))
        XCTAssertTrue(emptyA.hits.isEmpty)
        XCTAssertTrue(emptyB.hits.isEmpty)
        XCTAssertFalse(emptyA.reused)
        XCTAssertFalse(emptyB.reused)
        XCTAssertNotEqual(emptyA.demandID, emptyB.demandID)
    }

    func testResolveBoundsTopKAndKeepsLateHigherScoreCandidate() throws {
        let (url, db) = try open("retrieval-bounded-top-k")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }

        // Every line clears the two-term admission floor; the last one carries
        // one term more, so it must still displace the earlier matches.
        let lowScoreLines = (0..<1_200).map { "needle alpha filler-\($0)" }
        try write((lowScoreLines + ["needle alpha beta"]).joined(separator: "\n"),
                  to: root, name: "many-matches.md")
        _ = try db.settleWorkRootContents(
            rootID: "top-k-root", rootURL: root, carryText: true)

        let resolution = try InformationLoop(database: db).resolve(.init(
            sessionID: "top-k-session", requestIdentity: "top-k-request",
            query: "needle alpha beta", rootIDs: ["top-k-root"],
            includeChat: false, limit: 3))

        XCTAssertEqual(resolution.hits.count, 3)
        XCTAssertEqual(resolution.hits.map(\.lineNo), [1_201, 1, 2])
        XCTAssertTrue(resolution.hits[0].lineText.contains("beta"),
                      "the higher-scoring late candidate must displace earlier lower-scoring matches")
    }

    func testExcludedChatRowsChangeDemandBasisAndReuseOnlyWithinSameScope() throws {
        let (url, db) = try open("chat-exclusion-basis")
        defer { db.close(); cleanup(url) }

        let firstMessageID = try db.appendChatMessage(
            sessionID: "source-chat", role: "assistant",
            content: "needle first row", model: nil, createdAt: Date())
        let secondMessageID = try db.appendChatMessage(
            sessionID: "source-chat", role: "assistant",
            content: "needle second row", model: nil, createdAt: Date())
        let rows = try db.chatIndexRows(sessionIDs: ["source-chat"])
        let first = try XCTUnwrap(rows.first { $0.messageID == firstMessageID })
        let second = try XCTUnwrap(rows.first { $0.messageID == secondMessageID })

        let loop = InformationLoop(database: db)
        let all = try loop.resolve(.init(
            sessionID: "consumer", requestIdentity: "same-request",
            query: "needle", chatSessionIDs: ["source-chat"], limit: 10))
        XCTAssertEqual(Set(all.hits.map(\.itemID)), Set([first.itemID, second.itemID]))

        let filtered = try loop.resolve(.init(
            sessionID: "consumer", requestIdentity: "same-request",
            query: "needle", chatSessionIDs: ["source-chat"],
            excludeItemIDs: [first.itemID], limit: 10))
        XCTAssertNotEqual(filtered.demandID, all.demandID)
        XCTAssertEqual(filtered.hits.map(\.itemID), [second.itemID])
        XCTAssertFalse(filtered.reused)

        let repeated = try loop.resolve(.init(
            sessionID: "consumer", requestIdentity: "same-request",
            query: "needle", chatSessionIDs: ["source-chat"],
            excludeItemIDs: [first.itemID], limit: 10))
        XCTAssertTrue(repeated.reused)
        XCTAssertEqual(repeated.hits, filtered.hits)
    }

    // MARK: - P1/P2: retrieval boundary (measured 2026-10-30)

    // MARK: - Chat turn terminal standing

    func testFailedAndCancelledTurnsAreTerminalAndSameTextRetriesCreateNewRows() throws {
        let (url, db) = try open("chat-turn-terminal-standing")
        defer { db.close(); cleanup(url) }

        let failedText = "terminal-marker-failed-" + UUID().uuidString
        let failedID = try db.appendChatMessage(
            sessionID: "terminal-session", role: "user",
            content: failedText, model: nil, createdAt: Date())
        XCTAssertTrue(
            try db.searchChatMessages(query: "terminal-marker-failed").isEmpty,
            "pending input must never be searchable before the request completes")
        XCTAssertTrue(try db.closePendingChatTurn(
            sessionID: "terminal-session", userMessageID: failedID, terminal: .failed))
        XCTAssertEqual(
            try rawText(url, "SELECT turn_state FROM chat_messages WHERE id=" + String(failedID) + ";"),
            "failed")
        XCTAssertTrue(
            try db.searchChatMessages(query: "terminal-marker-failed").isEmpty,
            "failed user input must not be offered as completed conversation history")

        let failedRetryID = try db.appendChatMessage(
            sessionID: "terminal-session", role: "user",
            content: failedText, model: nil, createdAt: Date())
        XCTAssertNotEqual(failedRetryID, failedID,
                          "a retry after failure needs a fresh pending user row")
        XCTAssertEqual(
            try rawText(url, "SELECT turn_state FROM chat_messages WHERE id=" + String(failedRetryID) + ";"),
            "pending")

        let cancelledText = "terminal-marker-cancelled-" + UUID().uuidString
        let cancelledID = try db.appendChatMessage(
            sessionID: "terminal-session", role: "user",
            content: cancelledText, model: nil, createdAt: Date())
        XCTAssertTrue(try db.closePendingChatTurn(
            sessionID: "terminal-session", userMessageID: cancelledID, terminal: .cancelled))
        XCTAssertEqual(
            try rawText(url, "SELECT turn_state FROM chat_messages WHERE id=" + String(cancelledID) + ";"),
            "cancelled")
        XCTAssertTrue(
            try db.searchChatMessages(query: "terminal-marker-cancelled").isEmpty,
            "cancelled user input must not be offered as completed conversation history")
        XCTAssertFalse(try db.closePendingChatTurn(
            sessionID: "terminal-session", userMessageID: failedID, terminal: .cancelled),
            "a terminal row cannot be rewritten by a later cleanup pass")

        let detachedText = "terminal-marker-detached-" + UUID().uuidString
        let detachedID = try db.appendChatMessage(
            sessionID: "terminal-session", role: "user",
            content: detachedText, model: nil, createdAt: Date())
        XCTAssertTrue(try db.closePendingChatTurn(
            sessionID: "terminal-session", userMessageID: detachedID, terminal: .detached))
        XCTAssertEqual(
            try rawText(url, "SELECT turn_state FROM chat_messages WHERE id=" + String(detachedID) + ";"),
            "detached")
        XCTAssertTrue(
            try db.searchChatMessages(query: "terminal-marker-detached").isEmpty,
            "detached generation input is preserved as non-retrievable history")
        let detachedRetryID = try db.appendChatMessage(
            sessionID: "terminal-session", role: "user",
            content: detachedText, model: nil, createdAt: Date())
        XCTAssertNotEqual(detachedRetryID, detachedID,
                          "a retry after detach starts a new semantic turn")
        XCTAssertEqual(
            try rawText(url, "SELECT turn_state FROM chat_messages WHERE id=" + String(detachedRetryID) + ";"),
            "pending")
    }

    /// A turn whose process ended mid-request leaves a `pending` row that says
    /// "still in flight" forever. The launch sweep is the only thing that can
    /// close it, and it must not reach a row this process is serving.
    func testStrandedPendingTurnsCloseAtLaunchAndLiveTurnsSurvive() throws {
        let (url, db) = try open("chat-turn-stranded")
        defer { db.close(); cleanup(url) }

        let launchedAt = Date()
        let strandedID = try db.appendChatMessage(
            sessionID: "stranded-session", role: "user",
            content: "question from the killed process", model: nil,
            createdAt: launchedAt.addingTimeInterval(-600))
        let liveID = try db.appendChatMessage(
            sessionID: "live-session", role: "user",
            content: "question this process is still answering", model: nil,
            createdAt: launchedAt.addingTimeInterval(60))

        XCTAssertEqual(try db.closeStrandedPendingTurns(launchedAt: launchedAt), 1)
        XCTAssertEqual(
            try rawText(url, "SELECT turn_state FROM chat_messages WHERE id=" + String(strandedID) + ";"),
            "abandoned")
        XCTAssertEqual(
            try rawText(url, "SELECT turn_state FROM chat_messages WHERE id=" + String(liveID) + ";"),
            "pending", "a row written after launch belongs to a live request")
        XCTAssertEqual(try db.closeStrandedPendingTurns(launchedAt: launchedAt), 0,
                       "the sweep is idempotent")

        XCTAssertTrue(
            try db.searchChatMessages(query: "question from the killed process").isEmpty,
            "an abandoned question is not completed conversation history")
        let retryID = try db.appendChatMessage(
            sessionID: "stranded-session", role: "user",
            content: "question from the killed process", model: nil, createdAt: Date())
        XCTAssertNotEqual(retryID, strandedID,
                          "a retry must not adopt a row whose request already ended")
    }

    func testCommittedTurnWithSameTextStartsANewSemanticTurn() throws {
        let (url, db) = try open("chat-turn-committed-dedupe")
        defer { db.close(); cleanup(url) }
        let text = "same words after a completed answer"
        let firstID = try db.appendChatMessage(
            sessionID: "completed-session", role: "user",
            content: text, model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: "completed-session", userMessageID: firstID,
            assistantText: "first answer", model: nil, createdAt: Date())
        let secondID = try db.appendChatMessage(
            sessionID: "completed-session", role: "user",
            content: text, model: nil, createdAt: Date())
        XCTAssertNotEqual(secondID, firstID,
                          "completed turns are history, not pending retry rows")
        XCTAssertEqual(
            try rawText(url, "SELECT turn_state FROM chat_messages WHERE id=" + String(firstID) + ";"),
            "committed")
        XCTAssertEqual(
            try rawText(url, "SELECT turn_state FROM chat_messages WHERE id=" + String(secondID) + ";"),
            "pending")
    }

    /// A cited fragment must contain the match that produced it. Measured
    /// 2026-10-30: a 2,447-character rollout line matched on a term at
    /// character 566 while the injected citation was that line's first 240
    /// characters — text that never contained the query at all.

    func testCitationWindowContainsTheMatchThatSelectedIt() throws {
        let (url, db) = try open("snippet")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        let preamble = String(repeating: "background line ", count: 70)
        try write(preamble + " needle-tail", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        let resolution = try loop.resolve(.init(query: "needle-tail", includeChat: false))
        let hit = try XCTUnwrap(resolution.hits.first { $0.itemID == "file:work/a.md" })
        XCTAssertTrue(hit.lineText.contains("needle-tail"))
        XCTAssertLessThanOrEqual(hit.lineText.count, 242)
        XCTAssertTrue(
            hit.lineText.hasPrefix("…"),
            "the window starts near the match, not at the line's beginning")
    }

    /// A settled source that disappears must be reported stale, not abort the
    /// retrieval. Measured 2026-11-10 on the live space: one deleted Codex
    /// rollout made every `vericarry_is_search` call fail with the raw open error,
    /// so no local agent could read the space at all — while the code already
    /// carried a stale list that nothing could reach.
    ///
    /// A path that now leads elsewhere is a different statement: it stays a
    /// loud refusal, because silently reading the new target is exactly the
    /// redirection the no-follow reader exists to stop.
    func testUnavailableSettledSourceIsTransientNotFatal() throws {
        let (url, db) = try open("stale-source")
        let root = try makeWorkRoot()
        defer {
            db.close()
            cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("needle survives in this file", to: root, name: "a.md")
        try write("this file is about to vanish", to: root, name: "b.md")
        try write("this file is about to be redirected", to: root, name: "c.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        try FileManager.default.removeItem(at: root.appendingPathComponent("b.md"))
        let resolution = try loop.resolve(.init(
            sessionID: "s", query: "needle", includeChat: false))
        XCTAssertTrue(resolution.unavailableSourceIDs.contains("file:work/b.md"))
        XCTAssertFalse(resolution.changedSourceIDs.contains("file:work/b.md"))
        XCTAssertEqual(
            try rawText(url, """
            SELECT status FROM external_files
             WHERE root_id='work' AND relative_path='b.md';
            """), "present", "unavailability is not persisted as a source status")
        let stored = try XCTUnwrap(
            db.informationRetrievalPayload(demandID: resolution.demandID))
        let storedJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: stored) as? [String: Any])
        XCTAssertEqual(storedJSON["staleItemIDs"] as? [String], [])
        XCTAssertNil(storedJSON["unavailableSourceIDs"],
                     "the unavailable verdict belongs to this call only")
        let repeated = try loop.resolve(.init(
            sessionID: "s", query: "needle", includeChat: false))
        XCTAssertTrue(repeated.reused)
        XCTAssertEqual(repeated.unavailableSourceIDs, ["file:work/b.md"])
        XCTAssertTrue(
            resolution.hits.contains { $0.itemID == "file:work/a.md" },
            "the readable source still answers")

        // Redirected, not gone: still refused.
        try FileManager.default.removeItem(at: root.appendingPathComponent("c.md"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("c.md"),
            withDestinationURL: root.appendingPathComponent("a.md"))
        XCTAssertThrowsError(
            try loop.resolve(.init(
                sessionID: "s", query: "needle again", includeChat: false)),
            "a symlinked source must refuse rather than follow")

        // The whole root going away is the same statement, one level up.
        try FileManager.default.removeItem(at: root)
        let gone = try loop.resolve(.init(
            sessionID: "s", query: "needle a third time", includeChat: false))
        XCTAssertTrue(gone.hits.isEmpty)
        XCTAssertEqual(
            gone.unavailableSourceIDs.sorted(),
            ["file:work/a.md", "file:work/b.md", "file:work/c.md"])
        XCTAssertTrue(gone.changedSourceIDs.isEmpty)
    }

    /// A user line whose own request has not completed is not history. Measured
    /// 2026-10-30: four Codex requests shared one session and the greeting
    /// retrieved a background rollout prompt that was still in flight.
    func testInFlightUserTextIsNotRetrievable() throws {
        let (url, db) = try open("in-flight")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)

        let inFlight = try db.appendChatMessage(
            sessionID: "s", role: "user",
            content: "Analyze this rollout and produce rollout_summary",
            model: nil, createdAt: Date())
        let greeting = try loop.resolve(.init(
            sessionID: "s", query: "你好", includeChat: true, chatSessionIDs: ["s"]))
        XCTAssertTrue(greeting.hits.isEmpty)
        XCTAssertEqual(loop.contextBlock(greeting), "")

        // Completion — not arrival order — is what makes the line history.
        try db.commitChatTurn(
            sessionID: "s", userMessageID: inFlight,
            assistantText: "已完成后台分析", model: nil, createdAt: Date())
        let later = try loop.resolve(.init(
            sessionID: "s", query: "rollout", includeChat: true, chatSessionIDs: ["s"]))
        XCTAssertEqual(later.hits.map(\.itemID), ["chat:s/\(inFlight)"])
        XCTAssertTrue(try XCTUnwrap(later.hits.first).lineText.contains("rollout_summary"))
    }

    /// Four concurrent requests on one session, the Codex shape: the visible
    /// turn plus background rollout analysis, title generation and memory
    /// extraction. None of them may read another's in-flight input, and a
    /// request that never commits never becomes ordinary memory.
    func testFourConcurrentTurnsNeverSeeEachOthersInFlightInput() throws {
        let (url, db) = try open("concurrent")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)

        let greetingID = try db.appendChatMessage(
            sessionID: "s", role: "user", content: "你好",
            model: nil, createdAt: Date())
        let rolloutID = try db.appendChatMessage(
            sessionID: "s", role: "user",
            content: "Analyze this rollout and produce JSON with rollout_summary",
            model: nil, createdAt: Date(), eligibility: .internalOperation)
        let titleID = try db.appendChatMessage(
            sessionID: "s", role: "user",
            content: "Generate a concise title for this conversation",
            model: nil, createdAt: Date(), eligibility: .internalOperation)
        let memoryID = try db.appendChatMessage(
            sessionID: "s", role: "user",
            content: "raw_memory extraction for the previous rollout",
            model: nil, createdAt: Date(), eligibility: .internalOperation)

        // Every request resolves while all four turns are still in flight.
        for query in ["你好", "rollout", "title", "raw_memory"] {
            let resolution = try loop.resolve(.init(
                sessionID: "s", query: query, includeChat: true,
                chatSessionIDs: ["s"]))
            XCTAssertTrue(
                resolution.hits.isEmpty,
                "query \(query) retrieved another request's in-flight line")
            XCTAssertEqual(loop.contextBlock(resolution), "")
        }

        // Only the greeting completes. Its turn becomes history; the three
        // background requests stay pending and stay invisible.
        try db.commitChatTurn(
            sessionID: "s", userMessageID: greetingID,
            assistantText: "你好！有什么可以帮你？", model: nil, createdAt: Date())
        let afterGreeting = try loop.resolve(.init(
            sessionID: "s", query: "rollout", includeChat: true,
            chatSessionIDs: ["s"]))
        XCTAssertTrue(afterGreeting.hits.isEmpty)

        // A background request that completes is still not ordinary memory:
        // provenance decides eligibility, not completion.
        try db.commitChatTurn(
            sessionID: "s", userMessageID: rolloutID,
            assistantText: "{\"rollout_summary\":\"background analysis\"}",
            model: nil, createdAt: Date(), eligibility: .internalOperation)
        let afterInternal = try loop.resolve(.init(
            sessionID: "s", query: "rollout", includeChat: true,
            chatSessionIDs: ["s"]))
        XCTAssertTrue(afterInternal.hits.isEmpty)

        let visible = try db.chatIndexRows(sessionIDs: ["s"])
        XCTAssertEqual(visible.map(\.role), ["user", "assistant"])
        XCTAssertEqual(visible.map(\.content), ["你好", "你好！有什么可以帮你？"])
        XCTAssertFalse(visible.contains { $0.messageID == rolloutID })
        XCTAssertFalse(visible.contains { $0.messageID == titleID })
        XCTAssertFalse(visible.contains { $0.messageID == memoryID })
    }

    /// A request that declares itself an internal operation is kept as a record
    /// but never gains ordinary semantic standing, even after it completes:
    /// passing through the API is not what makes text conversation memory.
    func testInternalOperationIsRecordedButNeverRetrievable() throws {
        let (url, db) = try open("internal-op")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)

        let rollout = try db.appendChatMessage(
            sessionID: "s-op", role: "user",
            content: "Analyze this rollout and produce rollout_summary for 关键线路",
            model: nil, createdAt: Date(), eligibility: .internalOperation)
        try db.commitChatTurn(
            sessionID: "s-op", userMessageID: rollout,
            assistantText: "{\"rollout_summary\":\"关键线路 节点工期\"}",
            model: nil, createdAt: Date(), eligibility: .internalOperation)

        // Kept for audit ...
        XCTAssertEqual(try db.listChatMessages(sessionID: "s-op").count, 2)
        // ... with no ordinary standing.
        XCTAssertTrue(try db.chatIndexRows(sessionIDs: ["s-op"]).isEmpty)
        let resolution = try loop.resolve(.init(
            sessionID: "s-op", query: "关键线路 节点工期", includeChat: true,
            chatSessionIDs: ["s-op"]))
        XCTAssertTrue(resolution.hits.isEmpty)
        XCTAssertEqual(loop.contextBlock(resolution), "")

        // An ordinary turn with the same text must not adopt the internal row:
        // that would promote client bookkeeping into conversation memory.
        let ordinary = try db.appendChatMessage(
            sessionID: "s-op", role: "user",
            content: "Analyze this rollout and produce rollout_summary for 关键线路",
            model: nil, createdAt: Date())
        XCTAssertNotEqual(ordinary, rollout)
        try db.commitChatTurn(
            sessionID: "s-op", userMessageID: ordinary,
            assistantText: "已收到", model: nil, createdAt: Date())

        let later = try loop.resolve(.init(
            sessionID: "s-op", query: "关键线路 节点工期", includeChat: true,
            chatSessionIDs: ["s-op"]))
        XCTAssertEqual(later.hits.map(\.itemID), ["chat:s-op/\(ordinary)"])
        XCTAssertTrue(try XCTUnwrap(later.hits.first).lineText.contains("关键线路"))
    }

    // MARK: - Advancement

    func testSettleTurnLinksSettlementAndAdvancesDemand() throws {
        let (url, db) = try open("advance")
        let root = try makeWorkRoot()
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("needle", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: db)
        let resolution = try loop.resolve(.init(
            sessionID: "s1", query: "needle", includeChat: false))

        let turn = try loop.settleTurn(
            generatedText: "the answer",
            resolution: resolution,
            stateID: "S-2",
            parentStateID: nil,
            position: 0,
            modelIdentity: "model-a",
            identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s1")

        XCTAssertFalse(turn.advancementID.isEmpty)
        XCTAssertEqual(try rawText(url,
            "SELECT next_input FROM execution_states WHERE state_id='S-2';"), "the answer")
        XCTAssertEqual(try rawText(url,
            "SELECT validation_status FROM settlements WHERE settlement_id='\(turn.settlementID)';"),
            "VALID")

        let edge = try rawText(url, """
        SELECT from_settlement || '>' || to_settlement || ':' || kind
        FROM dependency_edges;
        """)
        XCTAssertEqual(edge, "\(turn.settlementID)>\(resolution.retrievalSettlementID):information-demand")
        XCTAssertEqual(try rawText(url,
            "SELECT state FROM information_demands WHERE demand_id='\(resolution.demandID)';"),
            "ADVANCED")
        XCTAssertEqual(try db.currentChatStateID(sessionID: "s1"), "S-2")

        let bindings = try db.settlementBindings(settlementID: turn.settlementID)
        let expected = SettlementIdentityBinding.bindings(
            for: .init(model: "m", tokenizer: "t"))
        XCTAssertEqual(
            bindings[SettlementIdentityBinding.modelKey],
            expected[SettlementIdentityBinding.modelKey])
        XCTAssertEqual(
            bindings[SettlementIdentityBinding.tokenizerKey],
            expected[SettlementIdentityBinding.tokenizerKey])
    }


    func testInformationRetrievalReplayIsIdempotentAndCannotReplacePayload() throws {
        let (url, db) = try open("retrieval-payload-identity")
        defer { db.close(); cleanup(url) }

        let write = ESISDatabase.InformationRetrievalWrite(
            demandID: "demand-retrieval-identity",
            stateID: nil,
            sessionID: "s-retrieval-identity",
            requestIdentity: "request-retrieval-identity",
            query: "same question",
            rootIDs: [],
            includeChat: false,
            inputDigest: "basis-v1",
            payload: Data("original retrieval result".utf8),
            hitCount: 1,
            itemIDs: ["settlement:source"],
            inputs: [])
        let first = try db.recordInformationRetrieval(write)

        func persistedCounts() throws -> [String: Int] {
            let tables = [
                "settlements", "retrieval_settlements", "information_demands",
                "settlement_validity_events", "is_objects", "is_index_entries",
            ]
            return try Dictionary(uniqueKeysWithValues: tables.map { ($0, try db.count($0)) })
        }
        let countsAfterFirstWrite = try persistedCounts()

        // An exact retry returns the original commit and is a write-free no-op.
        let replay = try db.recordInformationRetrieval(write)
        XCTAssertEqual(replay, first)
        XCTAssertEqual(try persistedCounts(), countsAfterFirstWrite)

        // The same demand ID cannot acquire a different settled result: downstream
        // settlement dependencies point at this stable retrieval settlement ID.
        let replacement = ESISDatabase.InformationRetrievalWrite(
            demandID: write.demandID,
            stateID: write.stateID,
            sessionID: write.sessionID,
            requestIdentity: write.requestIdentity,
            query: write.query,
            rootIDs: write.rootIDs,
            includeChat: write.includeChat,
            inputDigest: write.inputDigest,
            payload: Data("replacement retrieval result".utf8),
            hitCount: write.hitCount,
            itemIDs: write.itemIDs,
            inputs: write.inputs)
        XCTAssertThrowsError(try db.recordInformationRetrieval(replacement)) { error in
            XCTAssertEqual(
                error as? ESISDatabase.InformationDemandError,
                .retrievalPayloadConflict(
                    demandID: write.demandID,
                    existingSHA256: first.resultSHA256,
                    requestedSHA256: NativeSHA256.hexDigest(replacement.payload)))
        }
        XCTAssertEqual(
            try db.informationRetrievalPayload(demandID: write.demandID), write.payload)
        XCTAssertEqual(
            try db.settlementReceipt(first.retrievalSettlementID)?.payloadObjectID,
            first.resultObjectID)
        XCTAssertEqual(try persistedCounts(), countsAfterFirstWrite)
    }

    /// Invalidation closes the payload's validity window but does not walk
    /// `information_demands.state` back, so a settled demand can keep its
    /// RESOLVED row and still have no readable payload. That is not a cache
    /// miss: the id is immutable, so the write would refuse anyway. The refusal
    /// must name the settlement, not claim the demand was never settled.
    ///
    /// Boundary: this pins the error identity and the state invariant only. The
    /// evaluation still runs first — the demand id is derived from it — so the
    /// test says nothing about scan cost.
    func testInvalidatedRetrievalSettlementIsRefusedWithSettlementIdentity() throws {
        let (url, db) = try open("retrieval-invalidated-cache")
        defer { db.close(); cleanup(url) }
        _ = try db.appendChatMessage(
            sessionID: "source-chat", role: "assistant",
            content: "needle survives only while the settlement does",
            model: nil, createdAt: Date())
        let loop = InformationLoop(database: db)
        let demand = InformationLoop.Demand(
            sessionID: "consumer-invalidated",
            requestIdentity: "request-invalidated",
            query: "needle",
            includeChat: true,
            chatSessionIDs: ["source-chat"])
        let first = try loop.resolve(demand)
        XCTAssertFalse(first.reused)

        _ = try db.invalidateSettlement(first.retrievalSettlementID)
        XCTAssertNil(try db.informationRetrievalPayload(demandID: first.demandID))
        XCTAssertEqual(
            try db.informationDemand(demandID: first.demandID)?.state, "RESOLVED",
            "invalidation must not rewrite the demand row, which is why the state"
                + " alone cannot tell a lost payload from a never-settled demand")

        XCTAssertThrowsError(try loop.resolve(demand)) { error in
            guard let demandError = error as? ESISDatabase.InformationDemandError,
                  case .retrievalSettlementUnavailable(let settlementID) = demandError
            else {
                return XCTFail("expected settlement-unavailable refusal, got: \(error)")
            }
            XCTAssertEqual(settlementID, first.retrievalSettlementID)
        }
    }

    /// A demand id only says "same query basis", and the basis does not observe
    /// every way a stored result can stop being the truth. Rewriting chat bytes
    /// out of band leaves the scope watermark and the demand id untouched, so
    /// reuse keyed on the id alone would answer with a result the current
    /// evaluation no longer produces. The cache must be refused, not served,
    /// and the settled payload stays exactly as it was.
    func testCachedRetrievalDoesNotSurviveChatContentDigestMismatch() throws {
        let (url, db) = try open("chat-cache-digest-mismatch")
        defer { db.close(); cleanup(url) }
        let messageID = try db.appendChatMessage(
            sessionID: "source-chat", role: "assistant",
            content: "needle is in the original note",
            model: nil, createdAt: Date())
        let loop = InformationLoop(database: db)
        let demand = InformationLoop.Demand(
            sessionID: "consumer",
            requestIdentity: "request-chat-cache",
            query: "needle",
            includeChat: true,
            chatSessionIDs: ["source-chat"])
        let first = try loop.resolve(demand)
        XCTAssertEqual(first.hits.map(\.itemID), ["chat:source-chat/\(messageID)"])
        XCTAssertFalse(first.reused)
        let originalPayload = try XCTUnwrap(
            try db.informationRetrievalPayload(demandID: first.demandID))

        // The mutation keeps the row's identity and stored digest and only moves
        // the bytes the result cited.
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        let mutation = "UPDATE chat_messages SET content_object_id=NULL, "
            + "content='changed bytes' WHERE id=\(messageID);"
        XCTAssertEqual(sqlite3_exec(raw, mutation, nil, nil, nil), SQLITE_OK)

        XCTAssertThrowsError(try loop.resolve(demand)) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .sql(let detail) = databaseError else {
                return XCTFail("expected cached-result divergence refusal, got: \(error)")
            }
            XCTAssertTrue(detail.contains("cached retrieval result diverges"), detail)
        }
        XCTAssertEqual(
            try db.informationRetrievalPayload(demandID: first.demandID),
            originalPayload,
            "a refused cache read must not rewrite the settled retrieval")
    }

    /// Notes rank, and no other basis component observed them: writing one
    /// between settling this demand and asking the same question again kept the
    /// id and then refused the read as divergent, which failed the whole turn.
    /// The id must move with the ranking so the retry recomputes.
    func testNoteRecordedAfterSettlementMintsANewDemandInsteadOfRefusing() throws {
        let (url, db) = try open("note-watermark")
        defer { db.close(); cleanup(url) }
        _ = try db.appendChatMessage(
            sessionID: "source-chat", role: "assistant",
            content: "needle lives here",
            model: nil, createdAt: Date())
        let loop = InformationLoop(database: db)
        let demand = InformationLoop.Demand(
            sessionID: "consumer-note",
            requestIdentity: "request-note-watermark",
            query: "needle",
            includeChat: true,
            chatSessionIDs: ["source-chat"])
        let first = try loop.resolve(demand)
        XCTAssertFalse(first.reused)

        _ = try db.recordProjectNote(
            kind: "status", claim: "needle is now judged by this note")

        let second = try loop.resolve(demand)
        XCTAssertNotEqual(second.demandID, first.demandID)
        XCTAssertFalse(second.reused)
        XCTAssertTrue(
            second.hits.contains { $0.kind == "note" },
            "the note that moved the basis must be in the recomputed result")
    }

    func testAdvancedDemandCannotBeReopenedAsResolved() throws {
        let (url, db) = try open("demand-no-regression")
        let root = try makeWorkRoot()
        defer { db.close(); cleanup(url); try? FileManager.default.removeItem(at: root) }
        try write("needle", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        let loop = InformationLoop(database: db)
        let resolution = try loop.resolve(.init(
            sessionID: "s-demand", requestIdentity: "request-1",
            query: "needle", includeChat: false))
        let settled = try loop.settleTurn(
            generatedText: "answer", resolution: resolution,
            stateID: "S-demand", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-demand")
        XCTAssertEqual(try db.informationDemand(demandID: resolution.demandID)?.state, "ADVANCED")

        let replay = ESISDatabase.InformationRetrievalWrite(
            demandID: resolution.demandID, stateID: nil,
            sessionID: "s-demand", requestIdentity: "request-1",
            query: "needle", rootIDs: ["work"], includeChat: false,
            inputDigest: resolution.inputDigest,
            payload: Data("replacement retrieval".utf8),
            hitCount: 0, itemIDs: [], inputs: [])
        XCTAssertThrowsError(try db.recordInformationRetrieval(replay)) { error in
            XCTAssertEqual(
                error as? ESISDatabase.InformationDemandError,
                .invalidTransition(
                    demandID: resolution.demandID, from: "ADVANCED", to: "RESOLVED"))
        }
        XCTAssertEqual(try db.informationDemand(demandID: resolution.demandID)?.state, "ADVANCED")
        XCTAssertEqual(try db.count("information_advancements"), 1)
        XCTAssertEqual(try db.settlementValidity(settled.settlementID), "valid")
    }

    /// A repeated turn in the same request identity re-resolves a demand its
/// earlier answer already advanced. The retrieval settlement is immutable, so
/// the loop reuses it instead of failing the whole turn with invalidTransition.
func testResolveOfAdvancedDemandReusesImmutableRetrieval() throws {
        let (url, db) = try open("demand-advanced-reuse")
        let root = try makeWorkRoot()
        defer { db.close(); cleanup(url); try? FileManager.default.removeItem(at: root) }
        try write("needle", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        let loop = InformationLoop(database: db)
        let demand = InformationLoop.Demand(
            sessionID: "s-demand", requestIdentity: "request-1",
            query: "needle", includeChat: false)
        let first = try loop.resolve(demand)
        _ = try loop.settleTurn(
            generatedText: "answer", resolution: first,
            stateID: "S-demand", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-demand")
        XCTAssertEqual(
            try db.informationDemand(demandID: first.demandID)?.state, "ADVANCED")

        let again = try loop.resolve(demand)
        XCTAssertEqual(again.demandID, first.demandID)
        XCTAssertEqual(again.retrievalSettlementID, first.retrievalSettlementID)
        XCTAssertEqual(again.itemIDs, first.itemIDs)
        XCTAssertTrue(again.reused)
        XCTAssertEqual(
            try db.informationDemand(demandID: first.demandID)?.state, "ADVANCED",
            "reusing the immutable retrieval must not reopen the demand")
        XCTAssertEqual(try db.count("information_advancements"), 1)
    }

    /// A basis can move away and come back: an external source unreadable for
    /// one evaluation drops out of `file_inputs`, the stray evaluation hashes
    /// to its own demand id and retires the earlier one as SUPERSEDED, and when
    /// the source is readable again the returning basis hashes to the retired
    /// id. That must reuse the immutable retrieval — reinstated as the head of
    /// the question's demand chain — not refuse the turn forever with
    /// invalidTransition (measured 2026-12-18 22:09:57, six retries, six 409s:
    /// a new request id cannot move a demand id that hashes the basis).
    func testResolveReinstatesSupersededDemandWhenBasisReturns() throws {
        let (url, db) = try open("demand-superseded-return")
        let root = try makeWorkRoot()
        defer { db.close(); cleanup(url); try? FileManager.default.removeItem(at: root) }
        try write("needle lives here", to: root, name: "a.md")
        try db.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        let loop = InformationLoop(database: db)
        let demand = InformationLoop.Demand(
            sessionID: "s-flap", requestIdentity: "request-flap",
            query: "needle", includeChat: false)
        let first = try loop.resolve(demand)
        XCTAssertFalse(first.reused)

        // The stray evaluation of another basis for the same question, in the
        // same request chain, retires the earlier resolution.
        _ = try db.recordInformationRetrieval(.init(
            demandID: "demand-stray", stateID: nil, sessionID: "s-flap",
            requestIdentity: "explicit:request-flap", query: "needle",
            rootIDs: [], includeChat: false, inputDigest: "demand-stray",
            payload: Data("{\"stray\":true}".utf8), hitCount: 0, itemIDs: [], inputs: []))
        XCTAssertEqual(
            try db.informationDemand(demandID: first.demandID)?.state, "SUPERSEDED",
            "the stray evaluation retires the earlier resolution of the question")

        // The basis is back: reuse the immutable retrieval instead of refusing.
        let again = try loop.resolve(demand)
        XCTAssertEqual(again.demandID, first.demandID)
        XCTAssertTrue(again.reused)
        XCTAssertEqual(again.retrievalSettlementID, first.retrievalSettlementID)
        XCTAssertEqual(again.itemIDs, first.itemIDs)
        XCTAssertEqual(
            try db.informationDemand(demandID: first.demandID)?.state, "RESOLVED",
            "the returning resolution is the head of the demand chain again")
        XCTAssertEqual(
            try db.informationDemand(demandID: "demand-stray")?.state, "SUPERSEDED",
            "the stray resolution is retired in its turn")

        // Reinstated, the demand is advanceable again: an answer settles on it.
        _ = try loop.settleTurn(
            generatedText: "answer", resolution: again,
            stateID: "S-flap", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: "s-flap")
        XCTAssertEqual(
            try db.informationDemand(demandID: first.demandID)?.state, "ADVANCED")
        XCTAssertEqual(try db.count("information_advancements"), 1)
    }

    /// Reinstating is not a licence to serve a superseded payload blindly: the
    /// stored result must still be what the current evaluation produces. A
    /// divergence leaves the row SUPERSEDED and refuses the read as before.
    func testSupersededDemandWithDivergentPayloadIsNotReinstated() throws {
        let (url, db) = try open("demand-superseded-diverge")
        defer { db.close(); cleanup(url) }
        let messageID = try db.appendChatMessage(
            sessionID: "source-chat", role: "assistant",
            content: "needle is in the original note",
            model: nil, createdAt: Date())
        let loop = InformationLoop(database: db)
        let demand = InformationLoop.Demand(
            sessionID: "consumer-superseded",
            requestIdentity: "request-superseded-diverge",
            query: "needle", includeChat: true,
            chatSessionIDs: ["source-chat"])
        let first = try loop.resolve(demand)
        XCTAssertEqual(first.hits.map(\.itemID), ["chat:source-chat/\(messageID)"])
        _ = try db.recordInformationRetrieval(.init(
            demandID: "demand-stray-diverge", stateID: nil,
            sessionID: "consumer-superseded",
            requestIdentity: "explicit:request-superseded-diverge", query: "needle",
            rootIDs: [], includeChat: true, inputDigest: "demand-stray-diverge",
            payload: Data("{\"stray\":true}".utf8), hitCount: 0, itemIDs: [], inputs: []))
        XCTAssertEqual(
            try db.informationDemand(demandID: first.demandID)?.state, "SUPERSEDED")

        // Out-of-band bytes drift keeps the row's identity and stored digest.
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        let mutation = "UPDATE chat_messages SET content_object_id=NULL, "
            + "content='changed bytes' WHERE id=\(messageID);"
        XCTAssertEqual(sqlite3_exec(raw, mutation, nil, nil, nil), SQLITE_OK)

        XCTAssertThrowsError(try loop.resolve(demand)) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .sql(let detail) = databaseError else {
                return XCTFail("expected cached-result divergence refusal, got: \(error)")
            }
            XCTAssertTrue(detail.contains("cached retrieval result diverges"), detail)
        }
        XCTAssertEqual(
            try db.informationDemand(demandID: first.demandID)?.state, "SUPERSEDED",
            "a divergent superseded row must not be reinstated")
    }

    func testSupersededOrMissingDemandCannotBeAdvanced() throws {
        let (url, db) = try open("demand-advance-guards")
        defer { db.close(); cleanup(url) }
        func retrieval(_ id: String) throws {
            _ = try db.recordInformationRetrieval(.init(
                demandID: id, stateID: nil, sessionID: "s-supersede",
                requestIdentity: "request-shared", query: "same question",
                rootIDs: [], includeChat: false, inputDigest: id,
                payload: Data("{\"result\":\"ok\"}".utf8),
                hitCount: 0, itemIDs: [], inputs: []))
        }
        try retrieval("demand-old")
        try retrieval("demand-new")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-old")?.state, "SUPERSEDED")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-new")?.state, "RESOLVED")

        let producer = try InformationLoop(database: db).settleTurn(
            generatedText: "answer", resolution: nil,
            stateID: "S-advance-guard", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: nil)
        let oldWrite = ESISDatabase.InformationAdvancementWrite(
            demandID: "demand-old", stateID: "S-advance-guard",
            settlementID: producer.settlementID,
            retrievalSettlementID: "is-retrieval:demand-old",
            actions: ["chat.completion"], result: Data("answer".utf8))
        XCTAssertThrowsError(try db.recordInformationAdvancement(oldWrite)) { error in
            XCTAssertEqual(
                error as? ESISDatabase.InformationDemandError,
                .invalidTransition(
                    demandID: "demand-old", from: "SUPERSEDED", to: "ADVANCED"))
        }
        let missingWrite = ESISDatabase.InformationAdvancementWrite(
            demandID: "does-not-exist", stateID: "S-advance-guard",
            settlementID: producer.settlementID,
            retrievalSettlementID: "is-retrieval:does-not-exist",
            actions: ["chat.completion"], result: Data("answer".utf8))
        XCTAssertThrowsError(try db.recordInformationAdvancement(missingWrite)) { error in
            XCTAssertEqual(
                error as? ESISDatabase.InformationDemandError,
                .missingDemand("does-not-exist"))
        }
        XCTAssertEqual(try db.count("information_advancements"), 0)

        let newWrite = ESISDatabase.InformationAdvancementWrite(
            demandID: "demand-new", stateID: "S-advance-guard",
            settlementID: producer.settlementID,
            retrievalSettlementID: "is-retrieval:demand-new",
            actions: ["chat.completion"], result: Data("answer".utf8))
        _ = try db.recordInformationAdvancement(newWrite)
        XCTAssertEqual(try db.informationDemand(demandID: "demand-new")?.state, "ADVANCED")
    }

    /// A resolve must never retire the demand whose bytes this request already
    /// rendered. Measured on real zcode traffic 2026-12-02: a tool loop
    /// re-sending one question resolved a newer demand for the grown chat,
    /// retired the rendered one, and the answer built from those bytes was
    /// refused at settlement (`reason=unknown` at the client).
    func testRetainedDemandSurvivesANewerResolve() throws {
        let (url, db) = try open("demand-retained")
        defer { db.close(); cleanup(url) }
        func write(_ id: String, retaining: String? = nil) throws {
            _ = try db.recordInformationRetrieval(.init(
                demandID: id, stateID: nil, sessionID: "s-retain",
                requestIdentity: "request-shared", retainingDemandID: retaining,
                query: "same question",
                rootIDs: [], includeChat: false, inputDigest: id,
                payload: Data("{\"result\":\"\(id)\"}".utf8),
                hitCount: 0, itemIDs: [], inputs: []))
        }
        try write("demand-rendered")
        // The same request resolves the same question over a grown chat: without
        // the retention the older row is retired here.
        try write("demand-later", retaining: "demand-rendered")
        XCTAssertEqual(
            try db.informationDemand(demandID: "demand-rendered")?.state, "RESOLVED",
            "the rendered demand must stay advanceable")
        XCTAssertEqual(try db.informationDemand(demandID: "demand-later")?.state, "RESOLVED")
        // A resolve that retains nothing keeps the historical rule.
        try write("demand-other")
        XCTAssertEqual(
            try db.informationDemand(demandID: "demand-later")?.state, "SUPERSEDED")
    }

    func testChatMessageIsIndexedAsInformationItem() throws {
        let (url, db) = try open("chat-item")
        defer { db.close(); cleanup(url) }
        try db.appendChatMessage(
            sessionID: "s9", role: "assistant", content: "remember this",
            model: "m", createdAt: Date())

        let itemID = try rawText(url, """
        SELECT item_id || '|' || kind || '|' || state FROM information_items;
        """)
        XCTAssertTrue(itemID.hasPrefix("chat:s9/"))
        XCTAssertTrue(itemID.hasSuffix("|chat|AVAILABLE"))
        XCTAssertEqual(try db.searchChatMessages(query: "remember").count, 1)
    }

    /// Identical text is not a request identity. A retry is a distinct request
    /// and must receive its own pending row so another request cannot terminalize it.
    func testRepeatedOrdinaryUserTurnsRemainRequestScoped() throws {
        let (url, db) = try open("chat-request-scoped")
        defer { db.close(); cleanup(url) }
        let question = "查找跟“合同”相关的文件"
        try db.appendChatMessage(
            sessionID: "s10", role: "user", content: question, model: "m", createdAt: Date())
        try db.appendChatMessage(
            sessionID: "s10", role: "assistant", content: "…", model: "m", createdAt: Date())
        try db.appendChatMessage(
            sessionID: "s10", role: "user", content: question, model: "m", createdAt: Date())
        XCTAssertEqual(
            try db.listChatMessages(sessionID: "s10").filter { $0.role == "user" }.count, 2)

        // A later identical question is another request as well.
        try db.appendChatMessage(
            sessionID: "s10", role: "user", content: "另一个问题", model: "m", createdAt: Date())
        try db.appendChatMessage(
            sessionID: "s10", role: "user", content: question, model: "m", createdAt: Date())
        XCTAssertEqual(
            try db.listChatMessages(sessionID: "s10").filter { $0.role == "user" }.count, 4)
    }

    func testIdenticalInternalOperationRowsRemainDeduplicated() throws {
        let (url, db) = try open("internal-dedupe")
        defer { db.close(); cleanup(url) }
        let content = "Generate a concise title for this conversation"
        let first = try db.appendChatMessage(
            sessionID: "s-internal", role: "user", content: content,
            model: nil, createdAt: Date(), eligibility: .internalOperation)
        let duplicate = try db.appendChatMessage(
            sessionID: "s-internal", role: "user", content: content,
            model: nil, createdAt: Date(), eligibility: .internalOperation)
        XCTAssertEqual(first, duplicate,
                       "identical internal bookkeeping rows retain their suppression")

        let ordinary = try db.appendChatMessage(
            sessionID: "s-internal", role: "user", content: content,
            model: nil, createdAt: Date())
        XCTAssertNotEqual(ordinary, first,
                          "an ordinary request must never adopt an internal row")
        XCTAssertEqual(try db.listChatMessages(sessionID: "s-internal").filter {
            $0.role == "user"
        }.count, 2)
    }
}
