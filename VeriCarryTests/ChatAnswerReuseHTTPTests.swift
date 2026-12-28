import Foundation
import SQLite3
import Network
import XCTest
import LOCALBCore
import VeriCarryRuntimeContract

@testable import VeriCarry

/// "Reuse when possible, don't call the model" at the OpenAI-compatible CHAT wire, streaming form.
/// Most agents stream by default, so the short-circuit only being proven on the
/// non-streaming chat path would leave the zero-model-call behaviour unverified
/// for the shape those agents actually use.
///
/// Every assertion goes through the real dispatch:
///
///   signed HTTPS POST /v1/chat/completions (stream: true)
///     -> HTTPServer.route -> handleChatCompletionsStreaming
///     -> prepareInfoTurn (real ES demand + IS resolve)
///     -> reusableAnswer gate (same question + live settlement/dependency; identity is provenance)
///     -> serveReusedAnswerStream (one content chunk + stop + [DONE])
///
/// The only substituted component is generation (a counter, never a model).
///
/// Runs only with the three isolated roots injected (`VERICARRY_HOME`,
/// `VERICARRY_CACHE_ROOT`, `VERICARRY_STATE_GRAPH_STORE`); otherwise XCTSkip.
final class ChatAnswerReuseHTTPTests: XCTestCase {

    private let port = 59_374

    private var isolationRoot: URL!
    private var modelPath: String!
    private var host: LOCALBAuthorizedE2E.Host!
    private var stub: Stub!

    private final class Stub: @unchecked Sendable {
        private let lock = NSLock()
        private var _generate = 0
        private var _lastMessages: [JSONValue] = []
        nonisolated(unsafe) var text = ""
        func bump() { lock.withLock { _generate += 1 } }
        func capture(_ messages: [JSONValue]) { lock.withLock { _lastMessages = messages } }
        var generate: Int { lock.withLock { _generate } }
        var lastMessages: [JSONValue] { lock.withLock { _lastMessages } }
    }

    private struct Outcome {
        let status: Int
        let raw: Data
        let generate: Int

        var sse: String { String(decoding: raw, as: UTF8.self) }

        /// The `vericarry` block that marks a reused answer, if the stream carried one.
        var reuse: [String: Any]? {
            for line in sse.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("data:") else { continue }
                let payload = String(trimmed.dropFirst("data:".count))
                    .trimmingCharacters(in: .whitespaces)
                guard payload.hasPrefix("{"),
                      let data = payload.data(using: .utf8),
                      let object = (try? JSONSerialization.jsonObject(with: data))
                        as? [String: Any],
                      let block = object["vericarry"] as? [String: Any],
                      block["answer_reuse"] != nil
                else { continue }
                return block
            }
            return nil
        }
    }

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["VERICARRY_HOME"], !home.isEmpty,
              let graphStore = env["VERICARRY_STATE_GRAPH_STORE"], !graphStore.isEmpty,
              let cache = env["VERICARRY_CACHE_ROOT"], !cache.isEmpty,
              home.hasPrefix("/"), graphStore.hasPrefix("/"), cache.hasPrefix("/") else {
            throw XCTSkip(
                "isolated roots not injected: run through tools/make_isolated_xctestrun.py "
                + "so no real model or user state is touched")
        }
        isolationRoot = URL(fileURLWithPath: (home as NSString).standardizingPath, isDirectory: true)
        XCTAssertTrue(
            ManagedPaths.databaseURL.path.hasPrefix(isolationRoot.path),
            "authoritative store resolves outside the isolation root")
        try DigestSchedulerTestGuard.install()

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VeriCarryChatAnswerReuse-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"model_type":"chat-answer-reuse-http-model-free-stand-in"}"#.utf8)
            .write(to: dir.appendingPathComponent("tokenizer.adapter.json"))
        modelPath = dir.path

        host = try LOCALBAuthorizedE2E.makeHost()

        let stub = Stub()
        stub.text = "CHAT-SETTLED-ANSWER-91C"
        self.stub = stub
    }

    override func tearDown() async throws {
        try await DigestSchedulerTestGuard.tearDown()
        if let modelPath { try? FileManager.default.removeItem(atPath: modelPath) }
        stub = nil
        host = nil
        try await super.tearDown()
    }

    // MARK: - Server + real authorized request

    @MainActor
    private func withServer(_ run: () async throws -> Void) async throws {
        let stub = self.stub!
        let identity = ProducerIdentity.identity(fromPath: modelPath)
        let server = HTTPServer(
            port: port,
            modelId: "chat-answer-reuse-http-test",
            generateHandler: { _, _, sessionId, _, messages, _, _, onChunk, _, _ in
                // Q2 warm digest runs on its own constant lane after the answer
                // settles; these reuse tests count answer-generation calls only.
                if sessionId != "vericarry-turn-digest" {
                    stub.bump()
                    stub.capture(messages)
                }
                onChunk(stub.text)
                return GenerationResult(text: stub.text, usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, target in
                SessionCacheMetadata(
                    storageKey: "t/\(target)", modelId: "chat-answer-reuse-http-test",
                    savedAt: Date(), history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    remainingLiveBranches: [])
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true },
            informationTurnProducer: {
                InformationTurnProducer(
                    modelIdentity: identity.model, identity: identity)
            }
        )
        server.configureLOCALBTransport(identity: host.identity)
        server.configureLOCALBRequestAuth(
            coordinator: host.coordinator,
            trustedCheckpoint: host.checkpointProvider)
        try server.start()
        try? await Task.sleep(nanoseconds: 200_000_000)
        defer { server.stop() }
        try await run()
    }

    private func executeDatabaseSQL(_ sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(
            ManagedPaths.databaseURL.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "ChatAnswerReuseHTTPTests", code: Int(openRC))
        }
        // Q2 warm digest writes the ledger asynchronously after the answer
        // settles; wait out its brief write lock instead of failing the read.
        sqlite3_busy_timeout(handle, 5000)
        defer { sqlite3_close_v2(handle) }
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(error)
            throw NSError(domain: "ChatAnswerReuseHTTPTests", code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    /// One integer from one statement, read over its own connection.
    ///
    /// Counts scoped to a session must not ride the whole-table `db.count`:
    /// another test's handler can land a delayed no-reply row after its own
    /// case finished, and a global count would then read that row as this
    /// case's extra one (CI 37-vs-38, 2026-12-11). Reading one session keeps
    /// the assertion about this round only.
    private func scalar(_ sql: String) throws -> Int {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(
            ManagedPaths.databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "ChatAnswerReuseHTTPTests", code: Int(openRC))
        }
        sqlite3_busy_timeout(handle, 5000)
        defer { sqlite3_close_v2(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt else {
            throw NSError(
                domain: "ChatAnswerReuseHTTPTests", code: Int(sqlite3_errcode(handle)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw NSError(domain: "ChatAnswerReuseHTTPTests", code: 0)
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Demand rows minted for ONE session. Never compare a whole-table
    /// `db.count("information_demands")` across two reads: a delayed writer
    /// from another case can land in the window (the same 37-vs-38 CI reading
    /// that `scalar` was introduced for), and the extra row would be read as a
    /// demand this round minted. Scoped to the session, the number is only
    /// about this round's question.
    private func demandRows(inSession session: String) throws -> Int {
        try scalar(
            "SELECT COUNT(*) FROM information_demands WHERE session_id='\(session)';")
    }

    @MainActor
    private func dispatch(
        session: String, input: String, stream: Bool = true,
        messages: [[String: Any]]? = nil
    ) async throws -> Outcome {
        let stub = self.stub!
        let body: [String: Any] = [
            "model": "chat-answer-reuse-http-test",
            "messages": messages ?? [["role": "user", "content": input]],
            "session_id": session,
            "stream": stream,
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        var lastError: Error?
        var responseData: Data?
        var httpResponse: HTTPURLResponse?
        for _ in 0..<3 {
            do {
                let result = try await LOCALBAuthorizedE2E.send(
                    host: host, port: port, method: "POST",
                    path: "/v1/chat/completions",
                    contentType: "application/json", body: payload)
                responseData = result.0
                httpResponse = result.1
                break
            } catch let error as URLError
            where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
                lastError = error
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        let sent = try XCTUnwrap(
            httpResponse,
            "authorized request never reached the server: \(String(describing: lastError))")
        return Outcome(
            status: sent.statusCode, raw: responseData ?? Data(), generate: stub.generate)
    }

    @MainActor
    private func dispatchResponses(session: String, input: Any) async throws -> Outcome {
        let stub = self.stub!
        let body: [String: Any] = [
            "model": "chat-answer-reuse-http-test",
            "input": input,
            "session_id": session,
            "stream": true,
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        var lastError: Error?
        var responseData: Data?
        var httpResponse: HTTPURLResponse?
        for _ in 0..<3 {
            do {
                let result = try await LOCALBAuthorizedE2E.send(
                    host: host, port: port, method: "POST",
                    path: "/v1/responses",
                    contentType: "application/json", body: payload)
                responseData = result.0
                httpResponse = result.1
                break
            } catch let error as URLError
            where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
                lastError = error
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        let sent = try XCTUnwrap(
            httpResponse,
            "authorized Responses request never reached the server: \(String(describing: lastError))")
        return Outcome(
            status: sent.statusCode, raw: responseData ?? Data(), generate: stub.generate)
    }

    /// The Anthropic Messages wire Claude Code speaks: `messages` carries
    /// Claude Code's `role:"system"` entries and the conversation id rides in
    /// `metadata.user_id`, so both the wire adaptation and the reuse gate are
    /// exercised in the shape the client actually sends.
    @MainActor
    private func dispatchAnthropic(
        session: String, input: String, stream: Bool
    ) async throws -> Outcome {
        let stub = self.stub!
        let body: [String: Any] = [
            "model": "chat-answer-reuse-http-test",
            "max_tokens": 64,
            "system": "You are Claude Code.",
            "stream": stream,
            "messages": [
                ["role": "user", "content": [["type": "text", "text": input]]],
                ["role": "system", "content": [["type": "text", "text": "<env>cwd=/tmp</env>"]]],
            ],
            "metadata": ["user_id": "{\"session_id\":\"\(session)\"}"],
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        var lastError: Error?
        var responseData: Data?
        var httpResponse: HTTPURLResponse?
        for _ in 0..<3 {
            do {
                let result = try await LOCALBAuthorizedE2E.send(
                    host: host, port: port, method: "POST",
                    path: "/v1/messages",
                    contentType: "application/json", body: payload,
                    additionalHeaders: [
                        "anthropic-version": "2023-06-01",
                        "anthropic-beta": "claude-code-20250219",
                    ])
                responseData = result.0
                httpResponse = result.1
                break
            } catch let error as URLError
            where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
                lastError = error
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        let sent = try XCTUnwrap(
            httpResponse,
            "authorized Anthropic request never reached the server: \(String(describing: lastError))")
        return Outcome(
            status: sent.statusCode, raw: responseData ?? Data(), generate: stub.generate)
    }

    /// The `vericarry` block of an Anthropic body (non-streaming).
    private func anthropicReuseBlock(_ raw: Data) -> [String: Any]? {
        guard let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let block = object["vericarry"] as? [String: Any],
              block["answer_reuse"] != nil
        else { return nil }
        return block
    }

    /// The same block in the streaming form: it rides the `message` object of
    /// `message_start`, the place the body form carries it.
    private func anthropicStreamReuseBlock(_ raw: Data) -> [String: Any]? {
        for line in String(decoding: raw, as: UTF8.self).split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { continue }
            let payload = String(trimmed.dropFirst("data:".count))
                .trimmingCharacters(in: .whitespaces)
            guard payload.hasPrefix("{"),
                  let object = (try? JSONSerialization.jsonObject(
                      with: Data(payload.utf8))) as? [String: Any],
                  object["type"] as? String == "message_start",
                  let message = object["message"] as? [String: Any],
                  let block = message["vericarry"] as? [String: Any],
                  block["answer_reuse"] != nil
            else { continue }
            return block
        }
        return nil
    }

    /// The Anthropic body path hands the response to the client BEFORE it
    /// settles (`answerAnthropicWhole` sends, then calls `sink.settle`), so a
    /// repeat dispatched the instant the body lands can still reach the model
    /// and flake. Wait for the settlement row that authorizes the reuse.
    private func waitForSettlement(session: String) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if try scalar(
                "SELECT COUNT(*) FROM settlement_summaries WHERE session_id='\(session)';"
            ) > 0 { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("no settlement landed for \(session) before the repeat")
    }

    /// Zero-call repeat on the Anthropic wire: body form. Claude Code sends a
    /// `role:"system"` entry inside `messages`; the repeat of an already
    /// answered question must reach no model at all.
    @MainActor
    func testAnthropicRepeatIsServedWithoutModelCall() async throws {
        let session = "anthropic-reuse-\(UUID().uuidString)"
        let question = "where is the anthropic vault"
        try await withServer {
            let first = try await dispatchAnthropic(
                session: session, input: question, stream: false)
            XCTAssertEqual(first.status, 200, first.sse)
            XCTAssertEqual(first.generate, 1, "the first turn generates")
            XCTAssertTrue(first.sse.contains("CHAT-SETTLED-ANSWER-91C"))
            XCTAssertNil(anthropicReuseBlock(first.raw),
                         "a generated answer is not a reuse")
            try await waitForSettlement(session: session)

            let repeatOutcome = try await dispatchAnthropic(
                session: session, input: question, stream: false)
            XCTAssertEqual(repeatOutcome.status, 200, repeatOutcome.sse)
            XCTAssertEqual(repeatOutcome.generate, 1,
                           "the repeat spends no model call on /v1/messages")
            let block = try XCTUnwrap(
                anthropicReuseBlock(repeatOutcome.raw),
                "reuse is reported on the Anthropic body")
            XCTAssertEqual(block["model_calls"] as? Int, 0)
            XCTAssertEqual(block["answer_reuse"] as? Bool, true)
            XCTAssertTrue(repeatOutcome.sse.contains("CHAT-SETTLED-ANSWER-91C"))
        }
    }

    /// Zero-call repeat on the Anthropic wire: SSE form, which is what Claude
    /// Code sends. The reuse is answered in the same event sequence as a
    /// generated turn so the client's parser cannot tell the difference.
    @MainActor
    func testAnthropicStreamingRepeatIsServedWithoutModelCall() async throws {
        let session = "anthropic-reuse-stream-\(UUID().uuidString)"
        let question = "where is the streaming anthropic vault"
        try await withServer {
            let first = try await dispatchAnthropic(
                session: session, input: question, stream: true)
            XCTAssertEqual(first.status, 200, first.sse)
            XCTAssertEqual(first.generate, 1, "the first turn generates")
            XCTAssertTrue(first.sse.contains("CHAT-SETTLED-ANSWER-91C"))
            try await waitForSettlement(session: session)

            let repeatOutcome = try await dispatchAnthropic(
                session: session, input: question, stream: true)
            XCTAssertEqual(repeatOutcome.status, 200, repeatOutcome.sse)
            XCTAssertEqual(repeatOutcome.generate, 1,
                           "the streaming repeat spends no model call on /v1/messages")
            XCTAssertTrue(repeatOutcome.sse.contains("event: message_start"))
            XCTAssertTrue(repeatOutcome.sse.contains("CHAT-SETTLED-ANSWER-91C"))
            XCTAssertTrue(repeatOutcome.sse.contains("event: message_stop"))
            let block = try XCTUnwrap(
                anthropicStreamReuseBlock(repeatOutcome.raw),
                "streaming reuse reports its source on message_start")
            XCTAssertEqual(block["answer_reuse"] as? Bool, true)
            XCTAssertEqual(block["model_calls"] as? Int, 0)
            XCTAssertFalse(repeatOutcome.sse.contains("event: error"),
                           "a reused answer never ends in an error event")
        }
    }

    /// Seed digest rows against the exact IS-owned question/answer source hashes.
    /// This avoids relying on the model-free digest producer in a protocol test.
    private func seedDenseDigests(sessionID: String) throws {
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
        defer { db.close() }
        try db.runMigrations()
        let ledger = try db.turnLedger(sessionID: sessionID)
        guard ledger.highest > 0 else { return }
        let hashes = try db.turnSourceHashes(sessionID: sessionID)
        for turnIndex in 1...ledger.highest {
            guard let source = hashes[turnIndex] else {
                XCTFail("missing IS source hashes for settled turn t\(turnIndex)")
                continue
            }
            _ = try db.recordTurnDigest(
                sessionID: sessionID,
                turnIndex: turnIndex,
                digest: "IS-DENSE-DIGEST-\(turnIndex)",
                keywords: "is-dense digest",
                expectedQuestionSHA256: source.question,
                expectedAnswerSHA256: source.answer)
        }
    }

    // MARK: - IS preparation failures

    /// Failing to read the IS is no longer a gate (owner 2026-12-03). This case used to pin 503:
    /// "Retrieval settlement unwritable → no generation, no chat". On a real machine this gate
    /// reconnects into whole-window termination (session 01a23851), so the contract changed to:
    /// **degrade and forward** — generate as usual, with no injectable blocks and no settlement.
    @MainActor
    func testInformationSettlementFailureDegradesToGenerationWithoutSettlement() async throws {
        let session = "is-failure-\(UUID().uuidString)"
        try await withServer {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            try db.runMigrations()
            let statesBefore = try db.count("execution_states")
            let settlementsBefore = try db.count("settlements")
            let trigger = "fail_is_settlement_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            try executeDatabaseSQL("""
            CREATE TRIGGER \(trigger)
            BEFORE INSERT ON settlements
            BEGIN
                SELECT RAISE(ABORT, 'injected IS settlement persistence failure');
            END;
            """)
            defer { try? executeDatabaseSQL("DROP TRIGGER IF EXISTS \(trigger)") }

            let outcome = try await dispatch(
                session: session,
                input: "Summarize the current registered workspace and its settled state.")
            XCTAssertEqual(outcome.status, 200,
                           "读不出 IS 不该拒绝这一轮：降级转发，不是 503")
            XCTAssertEqual(outcome.generate, 1,
                           "降级后仍然生成——只是这一轮没有可注入的块")
            XCTAssertEqual(
                try scalar(
                    "SELECT COUNT(*) FROM chat_messages WHERE session_id='\(session)';"),
                0,
                           "prepare 失败时用户消息没有落库，这一轮在 IS 里就是缺一轮")
            XCTAssertEqual(try db.count("execution_states"), statesBefore)
            XCTAssertEqual(try db.count("settlements"), settlementsBefore,
                           "降级不写结算：没有 turn 就没有可结算的东西")
        }
    }

    @MainActor
    func testResponsesStreamingPreparationFailureStillStreamsWithoutBlock() async throws {
        let session = "responses-is-failure-\(UUID().uuidString)"
        try await withServer {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            try db.runMigrations()
            let statesBefore = try db.count("execution_states")
            let settlementsBefore = try db.count("settlements")
            let trigger = "fail_responses_is_settlement_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            try executeDatabaseSQL("""
            CREATE TRIGGER \(trigger)
            BEFORE INSERT ON settlements
            BEGIN
                SELECT RAISE(ABORT, 'injected Responses IS settlement persistence failure');
            END;
            """)
            defer { try? executeDatabaseSQL("DROP TRIGGER IF EXISTS \(trigger)") }

            let outcome = try await dispatchResponses(
                session: session,
                input: "Summarize the current registered workspace and its settled state.")
            XCTAssertEqual(outcome.status, 200, "降级转发：SSE 照开，不是 503")
            let body = String(decoding: outcome.raw, as: UTF8.self)
            XCTAssertTrue(body.contains("response.created"),
                          "这一轮照常进入生成阶段")
            XCTAssertEqual(outcome.generate, 1)
            // Scoped to this session: a stale handler from an earlier case can
            // land its no-reply row after that case ended, and a global count
            // would read it as this case's extra one (#506, 37-vs-38).
            XCTAssertEqual(
                try scalar(
                    "SELECT COUNT(*) FROM chat_messages WHERE session_id='\(session)';"),
                0)
            XCTAssertEqual(try db.count("execution_states"), statesBefore)
            XCTAssertEqual(try db.count("settlements"), settlementsBefore)
        }
    }

    @MainActor
    func testNonStreamingChatSettlementFailureReturnsErrorInsteadOfSuccess() async throws {
        // This case checks non-streaming: status semantics only matter before head commit.
        // Streaming covers the same failure via Responses' failed-event case (the 200 head is out,
        // so only an in-band error is possible); this request must really send stream: false.
        let session = "chat-settle-failure-\(UUID().uuidString)"
        try await withServer {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            try db.runMigrations()
            let trigger = "fail_chat_answer_advancement_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            try executeDatabaseSQL("""
            CREATE TRIGGER \(trigger)
            BEFORE INSERT ON information_advancements
            BEGIN
                SELECT RAISE(ABORT, 'injected answer advancement persistence failure');
            END;
            """)
            defer { try? executeDatabaseSQL("DROP TRIGGER IF EXISTS \(trigger)") }

            let outcome = try await dispatch(
                session: session,
                input: "Summarize the current registered workspace and its settled state.",
                stream: false)
            XCTAssertEqual(outcome.status, 500,
                           "a generated answer without its ES/IS commit must not return success")
            XCTAssertEqual(outcome.generate, 1)
            // The round is recorded now, not whenever a retry happens to arrive:
            // the empty assistant row pairs the question and the ledger advances
            // (owner 2026-12-01: no-reply turn still recorded; digest is empty). What must not
            // be there is the generated answer — nothing settled it.
            XCTAssertEqual(
                try scalar(
                    "SELECT COUNT(*) FROM chat_messages WHERE session_id='\(session)';"),
                2,
                "the user row plus the empty no-reply row, and nothing else")
            // Scope the ES/IS counts to this session too: a lingering handler
            // from another case writes the same tables on the shared store.
            XCTAssertEqual(
                try scalar("""
                SELECT COUNT(*) FROM retrieval_settlements rs
                JOIN information_demands d ON d.demand_id=rs.demand_id
                WHERE d.session_id='\(session)';
                """),
                1, "only the IS retrieval settlement may remain")
            XCTAssertEqual(
                try scalar("""
                SELECT COUNT(*) FROM information_advancements a
                JOIN information_demands d ON d.demand_id=a.demand_id
                WHERE d.session_id='\(session)';
                """),
                0, "the failed answer advanced nothing")
            XCTAssertEqual(
                try scalar("""
                SELECT COUNT(*) FROM execution_states e
                JOIN information_demands d ON d.state_id=e.state_id
                WHERE d.session_id='\(session)';
                """),
                0, "no execution state for a turn that never settled")
            let assistantRows = try db.chatIndexRows(sessionIDs: [session])
                .filter { $0.role == "assistant" }
            XCTAssertEqual(assistantRows.count, 1, "the no-reply round is one row")
            XCTAssertTrue(assistantRows.allSatisfy { $0.content.isEmpty },
                          "the generated answer must not be persisted without its ES/IS commit")
        }
    }

    @MainActor
    func testResponsesStreamingSettlementFailureEndsWithFailedEvent() async throws {
        let session = "responses-settle-failure-\(UUID().uuidString)"
        try await withServer {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            try db.runMigrations()
            let statesBefore = try db.count("execution_states")
            let settlementsBefore = try db.count("settlements")
            let advancementsBefore = try db.count("information_advancements")
            let trigger = "fail_responses_answer_advancement_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            try executeDatabaseSQL("""
            CREATE TRIGGER \(trigger)
            BEFORE INSERT ON information_advancements
            BEGIN
                SELECT RAISE(ABORT, 'injected Responses answer advancement persistence failure');
            END;
            """)
            defer { try? executeDatabaseSQL("DROP TRIGGER IF EXISTS \(trigger)") }

            let outcome = try await dispatchResponses(
                session: session,
                input: "Summarize the current registered workspace and its settled state.")
            XCTAssertEqual(outcome.status, 200, "SSE headers are already committed")
            let body = String(decoding: outcome.raw, as: UTF8.self)
            XCTAssertTrue(body.contains("response.failed"),
                          "a post-generation settlement failure must produce a terminal failed event")
            XCTAssertFalse(body.contains("response.completed"),
                           "a result without its ES/IS commit must not be reported as completed")
            XCTAssertEqual(outcome.generate, 1)
            // Same rule as the chat twin above: the round is recorded with an
            // empty answer, and the generated text is not persisted.
            XCTAssertEqual(
                try scalar(
                    "SELECT COUNT(*) FROM chat_messages WHERE session_id='\(session)';"),
                2)
            XCTAssertEqual(try db.count("execution_states"), statesBefore)
            XCTAssertEqual(try db.count("settlements"), settlementsBefore + 1)
            XCTAssertEqual(try db.count("information_advancements"), advancementsBefore)
            let assistantRows = try db.chatIndexRows(sessionIDs: [session])
                .filter { $0.role == "assistant" }
            XCTAssertEqual(assistantRows.count, 1, "the no-reply round is one row")
            XCTAssertTrue(assistantRows.allSatisfy { $0.content.isEmpty },
                          "the generated answer must not be persisted without its ES/IS commit")
        }
    }

    // MARK: - Exact repeat is served with zero model calls on the event wire

    @MainActor
    func testStreamingExactRepeatIsServedWithoutModelCall() async throws {
        let session = "chat-reuse-stream-\(UUID().uuidString)"
        let previousFreeze = ProcessInfo.processInfo.environment["VERICARRY_IS_CONTEXT_FREEZE"]
        let previousReuse = ProcessInfo.processInfo.environment["VERICARRY_IS_ANSWER_REUSE"]
        setenv("VERICARRY_IS_CONTEXT_FREEZE", "1", 1)
        setenv("VERICARRY_IS_ANSWER_REUSE", "1", 1)
        defer {
            if let previousFreeze {
                setenv("VERICARRY_IS_CONTEXT_FREEZE", previousFreeze, 1)
            } else {
                unsetenv("VERICARRY_IS_CONTEXT_FREEZE")
            }
            if let previousReuse {
                setenv("VERICARRY_IS_ANSWER_REUSE", previousReuse, 1)
            } else {
                unsetenv("VERICARRY_IS_ANSWER_REUSE")
            }
        }

        try await withServer {
            let first = try await dispatch(session: session, input: "where is the vault")
            XCTAssertEqual(first.status, 200, first.sse)
            XCTAssertEqual(first.generate, 1, "the first turn generates")
            XCTAssertTrue(first.sse.contains("CHAT-SETTLED-ANSWER-91C"),
                          "the generated text reaches the client as a delta")
            XCTAssertTrue(first.sse.contains("data: [DONE]"), "the stream terminates")
            XCTAssertNil(first.reuse, "a generated turn is not a reuse")

            let store = ExecutionStateGraphStore()
            let db = try XCTUnwrap(store.esis)
            let stateAfterFirst = try db.currentChatStateID(sessionID: session)
            let settlementsAfterFirst = try db.readSettlementReceipts().count
            let answeredBeforeRepeat = try XCTUnwrap(
                db.answeredDemand(sessionID: session, query: "where is the vault"))
            let demandsBeforeRepeat = try demandRows(inSession: session)

            let second = try await dispatch(session: session, input: "where is the vault")
            XCTAssertEqual(second.status, 200, second.sse)
            XCTAssertEqual(second.generate, 1, "a streaming exact repeat must not call the model")
            XCTAssertEqual(
                try demandRows(inSession: session), demandsBeforeRepeat,
                "the exact repeat resolves the already answered demand, so it mints no new demand row")

            let block = try XCTUnwrap(second.reuse, "reuse is reported on the stream")
            XCTAssertEqual(block["answer_reuse"] as? Bool, true)
            XCTAssertEqual(block["model_calls"] as? Int, 0)
            let demandID = try XCTUnwrap(block["demand_id"] as? String)
            XCTAssertEqual(
                demandID, answeredBeforeRepeat.demandID,
                "reuse is authorized by the frozen demand actually rendered, not the newer retrieval candidate")
            let settlementID = try XCTUnwrap(block["settlement_id"] as? String)
            XCTAssertEqual(block["source_state_id"] as? String, stateAfterFirst,
                           "the source is the state that produced the answer")
            XCTAssertTrue(second.sse.contains("CHAT-SETTLED-ANSWER-91C"),
                          "the settled text is streamed to the client")
            XCTAssertTrue(second.sse.contains("\"finish_reason\":\"stop\""),
                          "a reuse terminates with a stop chunk")
            XCTAssertTrue(second.sse.contains("data: [DONE]"), "the reuse stream closes")

            XCTAssertEqual(try db.currentChatStateID(sessionID: session), stateAfterFirst,
                           "serving a reused answer is a read: it creates no ES state")
            XCTAssertEqual(try db.readSettlementReceipts().count, settlementsAfterFirst,
                           "serving a reused answer writes no new settlement")

            let event = try XCTUnwrap(db.informationReuseEvent(demandID: demandID))
            XCTAssertEqual(event.sourceSettlementID, settlementID)
            XCTAssertEqual(event.modelCalls, 0)
            let answeredAfterRepeat = try XCTUnwrap(
                db.answeredDemand(sessionID: session, query: "where is the vault"))
            XCTAssertEqual(
                answeredAfterRepeat.demandID, answeredBeforeRepeat.demandID,
                "the answer remains published against the rendered demand")

            // A different question is not an exact repeat and still generates.
            let third = try await dispatch(session: session, input: "where is the anvil")
            XCTAssertEqual(third.status, 200, third.sse)
            XCTAssertEqual(third.generate, 2, "a different question runs the ordinary path")
            XCTAssertNil(third.reuse)
        }
    }

    // MARK: - The diagnostic off-switch and the served-text boundary

    /// `VERICARRY_IS_ANSWER_REUSE=0` is the diagnostic off-switch: the same
    /// settled question must reach the model again on BOTH wires, and neither
    /// response may carry an `answer_reuse` block or the old settled text.
    /// Until this case, every reuse HTTP test ran with the switch explicitly
    /// on, so "reuse is on by default" was the only exercised direction.
    @MainActor
    func testAnswerReuseOffSwitchGeneratesOnBothWires() async throws {
        let chatSession = "chat-reuse-off-\(UUID().uuidString)"
        let responsesSession = "responses-reuse-off-\(UUID().uuidString)"
        let previous = ProcessInfo.processInfo.environment["VERICARRY_IS_ANSWER_REUSE"]
        setenv("VERICARRY_IS_ANSWER_REUSE", "0", 1)
        defer {
            if let previous {
                setenv("VERICARRY_IS_ANSWER_REUSE", previous, 1)
            } else {
                unsetenv("VERICARRY_IS_ANSWER_REUSE")
            }
        }

        try await withServer {
            let question = "where is the vault"

            // Chat wire: the repeat regenerates instead of reading the settlement.
            let chatFirst = try await dispatch(session: chatSession, input: question)
            XCTAssertEqual(chatFirst.status, 200, chatFirst.sse)
            XCTAssertEqual(chatFirst.generate, 1, "the first turn generates")
            XCTAssertTrue(chatFirst.sse.contains("CHAT-SETTLED-ANSWER-91C"))
            XCTAssertNil(chatFirst.reuse)

            stub.text = "CHAT-OFF-SWITCH-FRESH-24D"
            let chatRepeat = try await dispatch(session: chatSession, input: question)
            XCTAssertEqual(chatRepeat.status, 200, chatRepeat.sse)
            XCTAssertEqual(
                chatRepeat.generate, 2,
                "with reuse switched off the settled question reaches the model again")
            XCTAssertNil(chatRepeat.reuse, "no reuse block while reuse is switched off")
            XCTAssertTrue(chatRepeat.sse.contains("CHAT-OFF-SWITCH-FRESH-24D"),
                          "the freshly generated text is what the client receives")
            XCTAssertFalse(chatRepeat.sse.contains("CHAT-SETTLED-ANSWER-91C"),
                           "the settled text must not be served while reuse is off")

            // Responses wire: same rule through the real dispatch.
            stub.text = "RESPONSES-OFF-SWITCH-FIRST-58A"
            let responsesFirst = try await dispatchResponses(
                session: responsesSession, input: question)
            XCTAssertEqual(responsesFirst.status, 200, responsesFirst.sse)
            XCTAssertEqual(responsesFirst.generate, 3, "the first turn generates")

            stub.text = "RESPONSES-OFF-SWITCH-FRESH-58B"
            let responsesRepeat = try await dispatchResponses(
                session: responsesSession, input: question)
            XCTAssertEqual(responsesRepeat.status, 200, responsesRepeat.sse)
            XCTAssertEqual(
                responsesRepeat.generate, 4,
                "responses: with reuse off the same question reaches the model again")
            XCTAssertTrue(responsesRepeat.sse.contains("RESPONSES-OFF-SWITCH-FRESH-58B"))
            XCTAssertFalse(responsesRepeat.sse.contains("RESPONSES-OFF-SWITCH-FIRST-58A"))
            XCTAssertFalse(responsesRepeat.sse.contains("answer_reuse"),
                           "responses: no reuse block while reuse is switched off")
        }
    }

    /// A large multi-byte settled answer is served BYTE-FOR-BYTE: the reuse
    /// path writes the whole settled text as one content chunk, so this locks
    /// that it is neither truncated nor re-encoded on the way out. Length is
    /// counted in characters; the wire carries UTF-8 bytes (~3 per character
    /// here), which is the unit the chunk is cut in.
    @MainActor
    func testReusedAnswerKeepsLargeMultibyteTextIntact() async throws {
        let session = "chat-reuse-large-\(UUID().uuidString)"
        let question = "where is the vault"
        let answer = String(repeating: "信息空间答案校验。", count: 4_000)
        XCTAssertEqual(answer.count, 36_000)
        XCTAssertEqual(answer.utf8.count, 108_000)

        try await withServer {
            stub.text = answer
            let first = try await dispatch(session: session, input: question)
            XCTAssertEqual(first.status, 200, first.sse)
            XCTAssertEqual(first.generate, 1, "the first turn generates")

            let second = try await dispatch(session: session, input: question)
            XCTAssertEqual(second.status, 200, second.sse)
            XCTAssertEqual(second.generate, 1, "the repeat spends no model call")
            XCTAssertNotNil(second.reuse, "the large answer is served by reuse")
            XCTAssertTrue(second.sse.contains(answer),
                          "the whole settled text arrives, not a truncated or escaped copy")
            XCTAssertTrue(second.sse.contains("\"finish_reason\":\"stop\""))
            XCTAssertTrue(second.sse.contains("data: [DONE]"))
        }
    }

    /// Invalidation flips a status; it never unsays the result. The repeat is
    /// still served from the preserved answer with no model call, and the
    /// `vericarry` block names the stale upstream so the client can see the basis
    /// moved instead of receiving a silently regenerated or hidden answer.
    @MainActor
    func testInvalidatedUpstreamIsStillServedWithRiskNotice() async throws {
        let session = "chat-reuse-stale-\(UUID().uuidString)"
        let question = "where is the vault"
        try await withServer {
            let first = try await dispatch(session: session, input: question)
            XCTAssertEqual(first.status, 200, first.sse)
            XCTAssertEqual(first.generate, 1, "the first turn generates")

            let store = ExecutionStateGraphStore()
            let db = try XCTUnwrap(store.esis)
            let answered = try XCTUnwrap(
                db.answeredDemand(sessionID: session, query: question))
            let retrievalID = try XCTUnwrap(answered.retrievalSettlementID)
            XCTAssertFalse(retrievalID.isEmpty)
            _ = try db.invalidateSettlement(retrievalID)

            let second = try await dispatch(session: session, input: question)
            XCTAssertEqual(second.status, 200, second.sse)
            XCTAssertEqual(second.generate, 1, "a stale chain is served, not regenerated")
            XCTAssertTrue(second.sse.contains("CHAT-SETTLED-ANSWER-91C"),
                          "the preserved answer reaches the client")

            let block = try XCTUnwrap(second.reuse, "reuse is reported on the stream")
            XCTAssertEqual(block["answer_reuse"] as? Bool, true)
            let notices = try XCTUnwrap(
                block["risk_notices"] as? [[String: Any]],
                "a stale chain must carry its freshness findings")
            XCTAssertTrue(
                notices.contains {
                    ($0["settlement_id"] as? String) == retrievalID
                },
                "the notice must name the invalidated upstream")
        }
    }

    /// Disconnect after generation start may detach only when an orphan slot
    /// is granted; manual cancellation and Runtime shutdown still win. Once a
    /// completed turn claims finalization, later disconnects cannot orphan-yield it.
    @MainActor
    func testCompletedTurnClaimAllowsGrantedDetachButRejectsCancellation() throws {
        func makeContext(_ label: String) -> (HTTPServer.ConnectionContext, NWConnection) {
            let connection = NWConnection(
                to: .hostPort(
                    host: NWEndpoint.Host("127.0.0.1"),
                    port: NWEndpoint.Port(rawValue: 9)!),
                using: .tcp)
            connection.start(queue: DispatchQueue(label: "detach-policy-" + label + "-" + UUID().uuidString))
            return (HTTPServer.ConnectionContext(connection: connection), connection)
        }

        // An acquired orphan slot preserves a naturally completed generation.
        let (detached, detachedConnection) = makeContext("detached")
        defer { detachedConnection.cancel() }
        XCTAssertTrue(detached.markGenerationStarted())
        let detachedClose = detached.closeAndTakeRequestTask(
            cancelGeneration: true, detach: true, claimDetachSlot: { true })
        XCTAssertTrue(detachedClose.detached)
        XCTAssertFalse(detachedClose.shouldCancelGeneration)
        XCTAssertTrue(detached.claimTurnSettle())

        // A normal cancellation sets the cancellation latch and cannot claim.
        let (cancelled, cancelledConnection) = makeContext("cancelled")
        defer { cancelledConnection.cancel() }
        XCTAssertTrue(cancelled.markGenerationStarted())
        let cancelledClose = cancelled.closeAndTakeRequestTask(
            cancelGeneration: true, detach: false)
        XCTAssertTrue(cancelledClose.shouldCancelGeneration)
        XCTAssertFalse(cancelled.claimTurnSettle())

        // A later client close cannot cancel a generation already finalizing.
        let (claimed, claimedConnection) = makeContext("claimed")
        defer { claimedConnection.cancel() }
        XCTAssertTrue(claimed.markGenerationStarted())
        XCTAssertTrue(claimed.claimTurnSettle())
        var lateSlotClaimed = false
        let lateClose = claimed.closeAndTakeRequestTask(
            cancelGeneration: true, detach: true, claimDetachSlot: {
                lateSlotClaimed = true
                return true
            })
        XCTAssertFalse(lateClose.shouldCancelGeneration)
        XCTAssertFalse(lateClose.detached)
        XCTAssertFalse(lateSlotClaimed,
                       "completed finalization is no longer an inference orphan")
        
        // Runtime shutdown still overrides a previously claimed finalization.
        let (runtimeCancelled, runtimeConnection) = makeContext("runtime-cancelled")
        defer { runtimeConnection.cancel() }
        XCTAssertTrue(runtimeCancelled.markGenerationStarted())
        XCTAssertTrue(runtimeCancelled.claimTurnSettle())
        runtimeCancelled.markCancelledByRuntime()
        let runtimeClose = runtimeCancelled.closeAndTakeRequestTask(
            cancelGeneration: true, detach: false)
        XCTAssertTrue(runtimeClose.shouldCancelGeneration)
    }

    /// An orphan-yield pass that already took the detached task wins over a
    /// later completion claim, and a claimed finalization can no longer be
    /// taken for yield. Both decisions share one lock, so the loser must
    /// observe the winner's result instead of both proceeding.
    @MainActor
    func testOrphanYieldAndSettlementClaimAreMutuallyExclusive() throws {
        func makeContext(_ label: String) -> (HTTPServer.ConnectionContext, NWConnection) {
            let connection = NWConnection(
                to: .hostPort(
                    host: NWEndpoint.Host("127.0.0.1"),
                    port: NWEndpoint.Port(rawValue: 9)!),
                using: .tcp)
            connection.start(queue: DispatchQueue(label: "detach-race-" + label + "-" + UUID().uuidString))
            return (HTTPServer.ConnectionContext(connection: connection), connection)
        }
        func sleepingTask() -> Task<Void, Never> {
            Task {
                do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch {}
            }
        }

        // Yield wins: its task was taken, so the completed turn must not settle.
        let (yielded, yieldedConnection) = makeContext("yielded")
        defer { yieldedConnection.cancel() }
        let yieldedTask = sleepingTask()
        XCTAssertTrue(yielded.setRequestTask(yieldedTask))
        XCTAssertTrue(yielded.markGenerationStarted())
        let yieldedClose = yielded.closeAndTakeRequestTask(
            cancelGeneration: true, detach: true, claimDetachSlot: { true })
        XCTAssertTrue(yieldedClose.detached)
        XCTAssertNotNil(yielded.takeDetachedRequestTask())
        yieldedTask.cancel()
        XCTAssertFalse(
            yielded.claimTurnSettle(),
            "a yielded orphan must not settle after its task was taken")

        // Claim wins over yield: the finalization is no longer a candidate.
        let (claimed, claimedConnection) = makeContext("claimed-before-yield")
        defer { claimedConnection.cancel() }
        let claimedTask = sleepingTask()
        XCTAssertTrue(claimed.setRequestTask(claimedTask))
        XCTAssertTrue(claimed.markGenerationStarted())
        let claimedClose = claimed.closeAndTakeRequestTask(
            cancelGeneration: true, detach: true, claimDetachSlot: { true })
        XCTAssertTrue(claimedClose.detached)
        XCTAssertTrue(claimed.claimTurnSettle())
        XCTAssertNil(
            claimed.takeDetachedRequestTask(),
            "a claimed finalization is no longer an orphan candidate")
        XCTAssertFalse(
            claimed.claimTurnSettle(),
            "the finalization claim is one-shot")
        claimedTask.cancel()

        // A close that arrives after the claim (client was still connected when
        // the claim was taken) must neither cancel the generation nor hand its
        // task back for cancellation; only Runtime shutdown may override.
        let (late, lateConnection) = makeContext("late-close-after-claim")
        defer { lateConnection.cancel() }
        let lateTask = sleepingTask()
        XCTAssertTrue(late.setRequestTask(lateTask))
        XCTAssertTrue(late.markGenerationStarted())
        XCTAssertTrue(late.claimTurnSettle())
        var lateSlotClaimed = false
        let lateClose = late.closeAndTakeRequestTask(
            cancelGeneration: true, detach: true, claimDetachSlot: {
                lateSlotClaimed = true
                return true
            })
        XCTAssertFalse(lateClose.shouldCancelGeneration)
        XCTAssertFalse(lateClose.detached)
        XCTAssertFalse(lateSlotClaimed)
        XCTAssertNil(
            lateClose.requestTask,
            "a late close must not hand a claimed finalization to cancellation")
        lateTask.cancel()

        // A claimed detached finalization retains its task for Runtime shutdown.
        let (claimedDetached, claimedDetachedConnection) = makeContext("claimed-detached")
        defer { claimedDetachedConnection.cancel() }
        let detachedTask = sleepingTask()
        XCTAssertTrue(claimedDetached.setRequestTask(detachedTask))
        XCTAssertTrue(claimedDetached.markGenerationStarted())
        let detachedClose = claimedDetached.closeAndTakeRequestTask(
            cancelGeneration: true, detach: true, claimDetachSlot: { true })
        XCTAssertTrue(detachedClose.detached)
        XCTAssertTrue(claimedDetached.claimTurnSettle())
        let ordinaryLateClose = claimedDetached.closeAndTakeRequestTask(
            cancelGeneration: true, detach: true, claimDetachSlot: { true })
        XCTAssertNil(
            ordinaryLateClose.requestTask,
            "an ordinary late close must not receive a claimed finalization task")
        claimedDetached.markCancelledByRuntime()
        let runtimeClose = claimedDetached.closeAndTakeRequestTask(
            cancelGeneration: true, detach: false)
        XCTAssertNotNil(
            runtimeClose.requestTask,
            "Runtime shutdown must still receive the retained detached task")
        runtimeClose.requestTask?.cancel()
        detachedTask.cancel()
    }

    func testHTTPFailureAuditPersistsSafeAppendOnlyTerminalFact() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-http-failure-audit-\(UUID().uuidString).sqlite3")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
            }
        }

        let executionID = "http-failure-audit-test-\(UUID().uuidString)"
        let first = try XCTUnwrap(HTTPServer.recordHTTPFailureAudit(
            executionID: executionID,
            requestID: "req-test-1234",
            wire: "chat.completions.stream",
            terminal: "cancelled_by_client",
            modelCalls: 1,
            settlementsWritten: 0,
            evidence: ["safe_marker": "test-only"],
            databaseURL: url))
        XCTAssertTrue(first.auditPersisted)

        let db = try ESISDatabase(url: url, createIfNeeded: false)
        defer { db.close() }
        try db.runMigrations()
        let event = try XCTUnwrap(db.failureAudit(executionID: executionID))
        XCTAssertEqual(event.executionID, executionID)
        XCTAssertEqual(event.phase, .g)
        XCTAssertNil(event.cause)
        XCTAssertEqual(event.origin, .request)
        XCTAssertEqual(event.modelCalls, 1)
        XCTAssertEqual(event.settlementsWritten, 0)
        XCTAssertEqual(event.evidence["request_id"], "req-test-1234")
        XCTAssertEqual(event.evidence["wire"], "chat.completions.stream")
        XCTAssertEqual(event.evidence["terminal"], "cancelled_by_client")
        XCTAssertEqual(event.evidence["safe_marker"], "test-only")
        XCTAssertEqual(event.detail, "wire=chat.completions.stream terminal=cancelled_by_client")
        XCTAssertEqual(try db.failureAuditHistory(executionID: executionID).count, 1)

        let duplicate = try XCTUnwrap(HTTPServer.recordHTTPFailureAudit(
            executionID: executionID,
            requestID: "req-test-1234",
            wire: "chat.completions.stream",
            terminal: "model_execution_error",
            modelCalls: 1,
            settlementsWritten: 0,
            databaseURL: url))
        XCTAssertFalse(duplicate.auditPersisted)
        XCTAssertEqual(duplicate.failureClass, "duplicate_execution_id")
        XCTAssertEqual(try XCTUnwrap(db.failureAudit(executionID: executionID)), event)
        XCTAssertEqual(try db.failureAuditHistory(executionID: executionID).count, 1)
    }

    /// Exact wording is not enough: reuse is bound to the demand resolved for
    /// THIS turn. An answer's own question and answer rows are excluded from
    /// that basis, so only information the turn did not itself publish moves it.
    /// Committing a turn in another session moves today's demand. The settled
    /// answer is still served for the same words: reuse reads the answer's own
    /// settlement and dependency closure, not the demand id. The demand count
    /// proves the basis did move, so this is not a "nothing changed" pass.
    @MainActor
    func testChangedCurrentDemandStillServesTheSettledAnswer() async throws {
        let session = "chat-demand-change-\(UUID().uuidString)"
        let previous = ProcessInfo.processInfo.environment["VERICARRY_IS_CONTEXT_FREEZE"]
        setenv("VERICARRY_IS_CONTEXT_FREEZE", "0", 1)
        defer {
            if let previous {
                setenv("VERICARRY_IS_CONTEXT_FREEZE", previous, 1)
            } else {
                unsetenv("VERICARRY_IS_CONTEXT_FREEZE")
            }
        }

        try await withServer {
            let first = try await dispatch(session: session, input: "where is the vault")
            XCTAssertEqual(first.status, 200, first.sse)
            XCTAssertEqual(first.generate, 1, "the first turn generates")
            XCTAssertNil(first.reuse)

            let store = ExecutionStateGraphStore()
            let db = try XCTUnwrap(store.esis)
            let demandsAfterFirst = try demandRows(inSession: session)

            // New information this answer did not produce: a committed turn in a
            // different session, inside the same shared personal space.
            let external = "chat-demand-change-external-\(UUID().uuidString)"
            let externalUser = try db.appendChatMessage(
                sessionID: external, role: "user",
                content: "the vault moved to the north shelf",
                model: nil, createdAt: Date())
            try db.commitChatTurn(
                sessionID: external, userMessageID: externalUser,
                assistantText: "CHAT-EXTERNAL-DEMAND-SOURCE-73B",
                model: nil, createdAt: Date())
            XCTAssertEqual(
                try demandRows(inSession: session), demandsAfterFirst,
                "committing chat rows resolves no demand of its own")

            let second = try await dispatch(session: session, input: "where is the vault")
            XCTAssertEqual(second.status, 200, second.sse)
            XCTAssertEqual(
                second.generate, 1,
                "the settled answer is served with no model call")
            XCTAssertNotNil(second.reuse, "the settled answer stands while its chain is valid")
            XCTAssertEqual(
                try demandRows(inSession: session), demandsAfterFirst + 1,
                "the second turn did resolve a NEW demand — the basis moved, the answer still serves")
        }
    }

    /// A failed resolve must not turn an exact repeat into a model call. The
    /// answered demand is a semantic result with its own settlement chain; it
    /// does not need today's retrieval to be readable. #506: the gate was
    /// skipped entirely because prepare degraded to `turn == nil`.
    @MainActor
    func testResolveFailureStillServesTheSettledAnswer() async throws {
        let session = "chat-reuse-resolve-failure-\(UUID().uuidString)"
        // Unique to this case: the trigger below matches on it, so no other
        // session's retrieval can be failed by this test.
        let query = "where is the reserve vault"
        let previous = ProcessInfo.processInfo.environment["VERICARRY_IS_CONTEXT_FREEZE"]
        setenv("VERICARRY_IS_CONTEXT_FREEZE", "0", 1)
        defer {
            if let previous {
                setenv("VERICARRY_IS_CONTEXT_FREEZE", previous, 1)
            } else {
                unsetenv("VERICARRY_IS_CONTEXT_FREEZE")
            }
        }

        try await withServer {
            let first = try await dispatch(session: session, input: query)
            XCTAssertEqual(first.status, 200, first.sse)
            XCTAssertEqual(first.generate, 1, "the first turn generates")
            XCTAssertNil(first.reuse)

            let store = ExecutionStateGraphStore()
            let db = try XCTUnwrap(store.esis)
            XCTAssertNotNil(
                try db.answeredDemand(sessionID: session, query: query),
                "the first answer must be published before the repeat")

            // Move the retrieval basis so the repeat resolves a new demand and
            // actually writes a retrieval settlement, not a cached one.
            let external = "chat-reuse-resolve-external-\(UUID().uuidString)"
            let externalUser = try db.appendChatMessage(
                sessionID: external, role: "user",
                content: "the vault moved to the north shelf",
                model: nil, createdAt: Date())
            try db.commitChatTurn(
                sessionID: external, userMessageID: externalUser,
                assistantText: "CHAT-EXTERNAL-RESOLVE-SOURCE-52F",
                model: nil, createdAt: Date())

            let trigger = "fail_retrieval_settlement_"
                + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            try executeDatabaseSQL("""
            CREATE TRIGGER \(trigger)
            BEFORE INSERT ON retrieval_settlements
            WHEN NEW.query = '\(query)'
            BEGIN
                SELECT RAISE(ABORT, 'injected retrieval settlement failure');
            END;
            """)
            defer { try? executeDatabaseSQL("DROP TRIGGER IF EXISTS \(trigger)") }

            let second = try await dispatch(session: session, input: query)
            XCTAssertEqual(second.status, 200, second.sse)
            XCTAssertEqual(
                second.generate, 1,
                "a failed resolve must not turn the exact repeat into a model call")
            let block = try XCTUnwrap(
                second.reuse, "the settled answer is served without today's retrieval")
            XCTAssertEqual(block["answer_reuse"] as? Bool, true)
            XCTAssertEqual(block["model_calls"] as? Int, 0)
            XCTAssertTrue(second.sse.contains("CHAT-SETTLED-ANSWER-91C"))
        }
    }
    
    func testDetachedCancellationKeepsDetachedTerminalStandingUnlessRuntimeShutdownWins() {
        func makeContext(_ label: String) -> (HTTPServer.ConnectionContext, NWConnection) {
            let connection = NWConnection(
                to: .hostPort(
                    host: NWEndpoint.Host("127.0.0.1"),
                    port: NWEndpoint.Port(rawValue: 9)!),
                using: .tcp)
            connection.start(queue: DispatchQueue(label: "terminal-standing-" + label + "-" + UUID().uuidString))
            return (HTTPServer.ConnectionContext(connection: connection), connection)
        }

        let (detached, detachedConnection) = makeContext("detached-yield")
        defer { detachedConnection.cancel() }
        XCTAssertTrue(detached.markGenerationStarted())
        let detachedClose = detached.closeAndTakeRequestTask(
            cancelGeneration: true, detach: true, claimDetachSlot: { true })
        XCTAssertTrue(detachedClose.detached)
        XCTAssertEqual(
            HTTPServer.chatTurnTerminalOnCancel(detached).rawValue,
            "detached",
            "an orphan-yield cancellation retains the client-detached standing")

        let (runtime, runtimeConnection) = makeContext("runtime-shutdown")
        defer { runtimeConnection.cancel() }
        XCTAssertTrue(runtime.markGenerationStarted())
        let runtimeClose = runtime.closeAndTakeRequestTask(
            cancelGeneration: true, detach: true, claimDetachSlot: { true })
        XCTAssertTrue(runtimeClose.detached)
        runtime.markCancelledByRuntime()
        XCTAssertEqual(
            HTTPServer.chatTurnTerminalOnCancel(runtime).rawValue,
            "cancelled",
            "Runtime shutdown overrides the earlier client detach")

        let (manual, manualConnection) = makeContext("manual-cancel")
        defer { manualConnection.cancel() }
        XCTAssertTrue(manual.markGenerationStarted())
        _ = manual.closeAndTakeRequestTask(cancelGeneration: true, detach: false)
        XCTAssertEqual(
            HTTPServer.chatTurnTerminalOnCancel(manual).rawValue,
            "cancelled",
            "ordinary cancellation remains cancelled")
    }

    /// A candidate is not served unless the transcript + reuse event commit.
    /// Injecting a transaction failure must make both wire modes run generation
    /// and return the newly generated value, never the stale settled candidate.
    @MainActor
    func testReuseCommitFailureFallsThroughToGenerationOnBothWireModes() async throws {
        let nonStreamingSession = "chat-reuse-commit-failure-\(UUID().uuidString)"
        let streamingSession = "chat-reuse-stream-commit-failure-\(UUID().uuidString)"

        try await withServer {
            let first = try await dispatch(
                session: nonStreamingSession, input: "where is the vault", stream: false)
            XCTAssertEqual(first.status, 200, first.sse)
            XCTAssertEqual(first.generate, 1)
            XCTAssertTrue(first.sse.contains("CHAT-SETTLED-ANSWER-91C"))

            let trigger = "fail_chat_reuse_event_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            try executeDatabaseSQL("""
            CREATE TRIGGER \(trigger)
            BEFORE INSERT ON information_reuse_events
            BEGIN
                SELECT RAISE(ABORT, 'injected answer reuse event failure');
            END;
            """)
            defer { try? executeDatabaseSQL("DROP TRIGGER IF EXISTS \(trigger)") }

            let fresh = "CHAT-FRESH-AFTER-REUSE-COMMIT-FAIL"
            stub.text = fresh
            let nonStreaming = try await dispatch(
                session: nonStreamingSession, input: "where is the vault", stream: false)
            XCTAssertEqual(nonStreaming.status, 200, nonStreaming.sse)
            XCTAssertEqual(nonStreaming.generate, 2,
                           "a failed reuse commit must invoke ordinary generation")
            XCTAssertTrue(nonStreaming.sse.contains(fresh))
            XCTAssertFalse(nonStreaming.sse.contains("CHAT-SETTLED-ANSWER-91C"),
                            "the failed candidate must never reach the client")
            let json = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: nonStreaming.raw) as? [String: Any])
            let vericarry = try XCTUnwrap(json["vericarry"] as? [String: Any])
            XCTAssertNotNil(vericarry["generation"], "a generated turn carries its applied sampling receipt")
            XCTAssertNil(vericarry["answer_reuse"], "the generated response is not reported as a reuse")

            let streamFirst = try await dispatch(
                session: streamingSession, input: "where is the vault", stream: true)
            XCTAssertEqual(streamFirst.status, 200, streamFirst.sse)
            XCTAssertEqual(streamFirst.generate, 3)
            let streaming = try await dispatch(
                session: streamingSession, input: "where is the vault", stream: true)
            XCTAssertEqual(streaming.status, 200, streaming.sse)
            XCTAssertEqual(streaming.generate, 4,
                           "a failed streaming reuse commit must fall through to generation")
            XCTAssertTrue(streaming.sse.contains(fresh))
            XCTAssertFalse(streaming.sse.contains("CHAT-SETTLED-ANSWER-91C"))
            XCTAssertFalse(streaming.sse.contains("answer_reuse"))
        }
    }



    @MainActor
    func testCompactedAgentHistoryIsDiscardedForISBriefAndDenseDigestOnBothWires() async throws {
        let chatSession = "is-only-chat-\(UUID().uuidString)"
        let responsesSession = "is-only-responses-\(UUID().uuidString)"
        let previousSubstitution = ProcessInfo.processInfo.environment["VERICARRY_DIGEST_PREFIX_SUBSTITUTION"]
        // The dense window used to borrow the checkpoint interval. Since owner
        // 2026-12-03 the checkpoint follows the model's context (200K) and this
        // display window is its own knob, so the test sets that knob directly.
        let previousDense = ProcessInfo.processInfo.environment["VERICARRY_DIGEST_COMPACTION_DENSE_RECENT"]
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_DENSE_RECENT", "1", 1)
        defer {
            if let previousSubstitution {
                setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", previousSubstitution, 1)
            } else {
                unsetenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION")
            }
            if let previousDense {
                setenv("VERICARRY_DIGEST_COMPACTION_DENSE_RECENT", previousDense, 1)
            } else {
                unsetenv("VERICARRY_DIGEST_COMPACTION_DENSE_RECENT")
            }
        }

        try await withServer {
            for question in ["CHAT-OLD-QUESTION-1", "CHAT-OLD-QUESTION-2"] {
                let outcome = try await dispatch(session: chatSession, input: question)
                XCTAssertEqual(outcome.status, 200, outcome.sse)
                try seedDenseDigests(sessionID: chatSession)
            }

            let chatCompressed = try await dispatch(
                session: chatSession,
                input: "CHAT-CURRENT-INCREMENT",
                messages: [
                    ["role": "system", "content": "SYSTEM-PREAMBLE-CHAT"],
                    ["role": "user", "content": "AGENT-COMPACTED-HISTORY-CHAT"],
                    ["role": "assistant", "content": "OLD-ASSISTANT-HISTORY-CHAT"],
                    ["role": "user", "content": "CHAT-CURRENT-INCREMENT"],
                ])
            XCTAssertEqual(chatCompressed.status, 200, chatCompressed.sse)
            let chatPrompt = stub!.lastMessages
                .compactMap { $0.object?["content"]?.messageText }
                .joined(separator: "\n")
            XCTAssertTrue(chatPrompt.contains("SYSTEM-PREAMBLE-CHAT"), chatPrompt)
            XCTAssertTrue(chatPrompt.contains("[IS Brief sparse index t1..t1]"), chatPrompt)
            XCTAssertTrue(chatPrompt.contains("[IS Digest t2 dense index] IS-DENSE-DIGEST-2"), chatPrompt)
            XCTAssertTrue(chatPrompt.contains("CHAT-CURRENT-INCREMENT"), chatPrompt)
            XCTAssertFalse(chatPrompt.contains("AGENT-COMPACTED-HISTORY-CHAT"), chatPrompt)
            XCTAssertFalse(chatPrompt.contains("OLD-ASSISTANT-HISTORY-CHAT"), chatPrompt)
            XCTAssertFalse(chatPrompt.contains("CHAT-OLD-QUESTION-1"), chatPrompt)
            XCTAssertFalse(chatPrompt.contains("CHAT-OLD-QUESTION-2"), chatPrompt)
            XCTAssertEqual(
                stub!.lastMessages.count, 4,
                "the IS-only render must keep the client's element count")

            for question in ["RESPONSES-OLD-QUESTION-1", "RESPONSES-OLD-QUESTION-2"] {
                let outcome = try await dispatchResponses(
                    session: responsesSession, input: question)
                XCTAssertEqual(outcome.status, 200, String(decoding: outcome.raw, as: UTF8.self))
                try seedDenseDigests(sessionID: responsesSession)
            }

            let responsesCompressed = try await dispatchResponses(
                session: responsesSession,
                input: [
                    ["role": "system", "content": "SYSTEM-PREAMBLE-RESPONSES"],
                    ["role": "user", "content": "AGENT-COMPACTED-HISTORY-RESPONSES"],
                    ["role": "assistant", "content": "OLD-ASSISTANT-HISTORY-RESPONSES"],
                    ["role": "user", "content": "RESPONSES-CURRENT-INCREMENT"],
                ] as [[String: Any]])
            XCTAssertEqual(
                responsesCompressed.status, 200,
                String(decoding: responsesCompressed.raw, as: UTF8.self))
            let responsesPrompt = stub!.lastMessages
                .compactMap { $0.object?["content"]?.messageText }
                .joined(separator: "\n")
            XCTAssertTrue(responsesPrompt.contains("SYSTEM-PREAMBLE-RESPONSES"), responsesPrompt)
            XCTAssertTrue(responsesPrompt.contains("[IS Brief sparse index t1..t1]"), responsesPrompt)
            XCTAssertTrue(
                responsesPrompt.contains("[IS Digest t2 dense index] IS-DENSE-DIGEST-2"),
                responsesPrompt)
            XCTAssertTrue(responsesPrompt.contains("RESPONSES-CURRENT-INCREMENT"), responsesPrompt)
            XCTAssertFalse(responsesPrompt.contains("AGENT-COMPACTED-HISTORY-RESPONSES"), responsesPrompt)
            XCTAssertFalse(responsesPrompt.contains("OLD-ASSISTANT-HISTORY-RESPONSES"), responsesPrompt)
            XCTAssertFalse(responsesPrompt.contains("RESPONSES-OLD-QUESTION-1"), responsesPrompt)
            XCTAssertFalse(responsesPrompt.contains("RESPONSES-OLD-QUESTION-2"), responsesPrompt)
        }
    }

}
