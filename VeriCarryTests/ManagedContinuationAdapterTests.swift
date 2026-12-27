import Foundation
import SQLite3
import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

/// C-4b acceptance at the production adapter boundary: real work-root capture,
/// real P1 → S → G → P2 through `ManagedContinuation.run`, real settlement
/// gate, and a stub model call (a counter plus a fixed answer).
///
/// The adapter is exercised exactly as the runtime wires it, so these tests also
/// cover what the HTTP suite cannot see: the declared snapshot bytes, the `used`
/// evidence, and the row-level effects of each refusal.
///
/// Runs only with the three isolated roots injected (`VERICARRY_HOME`,
/// `VERICARRY_CACHE_ROOT`, `VERICARRY_STATE_GRAPH_STORE`); otherwise XCTSkip.
final class ManagedContinuationAdapterTests: XCTestCase {

    /// One new root id per case: the isolation DB is shared in this class, and rootID is the DB's
    /// primary key, while each case also creates its own temp work dir. A hard-coded id would make
    /// the second case start under the same root name with a different locator; P1 collection then
    /// fails — a fixture flaw, not product behavior (see this class's 4 "expected rejection"
    /// cases: they assert p1's generic rejection, so this flaw is invisible in them).
    private var rootID: String!
    private var isolationRoot: URL!
    private var modelPath: String!
    private var workRoot: URL!

    private final class Stub: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var messages: [[JSONValue]] = []
        private var text = ""

        func configure(text: String) { lock.withLock { self.text = text } }

        func record(_ sent: [JSONValue]) -> String {
            lock.withLock {
                count += 1
                messages.append(sent)
                return text
            }
        }

        var calls: Int { lock.withLock { count } }
        var lastMessages: [JSONValue] { lock.withLock { messages.last ?? [] } }
    }

    private struct Ledger: Equatable {
        let states: Int
        let settlements: Int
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
        isolationRoot = URL(
            fileURLWithPath: (home as NSString).standardizingPath, isDirectory: true)
        XCTAssertTrue(
            ManagedPaths.databaseURL.path.hasPrefix(isolationRoot.path),
            "authoritative store resolves outside the isolation root")

        let model = FileManager.default.temporaryDirectory
            .appendingPathComponent("VeriCarryManagedAdapterModel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data(#"{"model_type":"managed-adapter-stand-in"}"#.utf8)
            .write(to: model.appendingPathComponent("tokenizer.adapter.json"))
        modelPath = model.path

        workRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("VeriCarryManagedAdapterRoot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        try Data("alpha beta gamma".utf8)
            .write(to: workRoot.appendingPathComponent("notes.md"))
        rootID = "work-adapter-c4b-" + UUID().uuidString.lowercased()

        let db = try openDatabase()
        try db.upsertRoot(
            rootID: rootID, category: "work", displayName: workRoot.path,
            locatorType: "path", status: "registered")
        _ = try db.settleWorkRootContents(rootID: rootID, rootURL: workRoot)
    }

    override func tearDown() {
        // The corruption below is staged in the ABSOLUTE database every suite in
        // this process shares: left in place, the next store that loads the graph
        // fails on the damaged payload (`readObject` digest mismatch), which is a
        // property of this test leaking into unrelated ones. Put the row and the
        // append-only trigger back before leaving.
        if let undo = corruptUndo { try? restoreCorruptedObject(undo) }
        corruptUndo = nil
        // The root row outlives the directory it points at. A registered root
        // whose files are gone or rewritten makes EVERY later demand resolve in
        // this process degrade (IS_DEGRADED reason=demand sourceRevisionChanged),
        // and a degraded demand never reuses a settled answer: unrelated suites
        // then fail with "a reuse spends no model call". Remove the row with the
        // directory it names.
        if let rootID, let db = try? openDatabase() {
            try? db.removeRoot(rootID: rootID)
            db.close()
        }
        if let modelPath { try? FileManager.default.removeItem(atPath: modelPath) }
        if let workRoot { try? FileManager.default.removeItem(atPath: workRoot.path) }
        super.tearDown()
    }

    // MARK: - Helpers

    private struct CorruptUndo {
        let objectID: String
        let content: Data?
        let byteSize: Int64
        let triggerSQL: String?
    }
    private var corruptUndo: CorruptUndo?

    private func withHandle<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(
            ManagedPaths.databaseURL.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "ManagedContinuationAdapterTests", code: Int(openRC))
        }
        defer { sqlite3_close_v2(handle) }
        return try body(handle)
    }

    /// What the row and the trigger held before `corruptObject` edits them.
    private func captureCorruptionUndo(_ objectID: String) throws -> CorruptUndo {
        try withHandle { handle in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let rc = sqlite3_prepare_v2(
                handle,
                "SELECT byte_size, content FROM is_objects WHERE object_id=?;",
                -1, &stmt, nil)
            guard rc == SQLITE_OK, let stmt else {
                throw NSError(domain: "ManagedContinuationAdapterTests", code: Int(rc))
            }
            sqlite3_bind_text(
                stmt, 1, objectID, -1,
                unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(stmt) == SQLITE_ROW else {
                throw NSError(domain: "ManagedContinuationAdapterTests", code: 1)
            }
            let size = sqlite3_column_int64(stmt, 0)
            var content: Data?
            if let base = sqlite3_column_blob(stmt, 1) {
                let bytes = Int(sqlite3_column_bytes(stmt, 1))
                content = Data(bytes: base, count: bytes)
            }
            var trigger: OpaquePointer?
            defer { sqlite3_finalize(trigger) }
            let trc = sqlite3_prepare_v2(
                handle,
                "SELECT sql FROM sqlite_master WHERE type='trigger' AND name='is_objects_append_only_update';",
                -1, &trigger, nil)
            guard trc == SQLITE_OK, let trigger else {
                throw NSError(domain: "ManagedContinuationAdapterTests", code: Int(trc))
            }
            var triggerSQL: String?
            if sqlite3_step(trigger) == SQLITE_ROW,
               let text = sqlite3_column_text(trigger, 0) {
                triggerSQL = String(cString: text)
            }
            return CorruptUndo(
                objectID: objectID, content: content, byteSize: size, triggerSQL: triggerSQL)
        }
    }

    private func restoreCorruptedObject(_ undo: CorruptUndo) throws {
        try withHandle { handle in
            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(
                handle,
                "UPDATE is_objects SET content=?, byte_size=? WHERE object_id=?;",
                -1, &stmt, nil)
            guard rc == SQLITE_OK, let stmt else {
                throw NSError(domain: "ManagedContinuationAdapterTests", code: Int(rc))
            }
            defer { sqlite3_finalize(stmt) }
            if let content = undo.content {
                content.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(
                        stmt, 1, raw.baseAddress, Int32(raw.count),
                        unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
            } else {
                sqlite3_bind_null(stmt, 1)
            }
            sqlite3_bind_int64(stmt, 2, undo.byteSize)
            sqlite3_bind_text(
                stmt, 3, undo.objectID, -1,
                unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw NSError(domain: "ManagedContinuationAdapterTests", code: 2)
            }
            if let triggerSQL = undo.triggerSQL {
                var error: UnsafeMutablePointer<CChar>?
                let trc = sqlite3_exec(handle, triggerSQL, nil, nil, &error)
                if let error { sqlite3_free(error) }
                guard trc == SQLITE_OK else {
                    throw NSError(domain: "ManagedContinuationAdapterTests", code: Int(trc))
                }
            }
        }
    }

    private func corruptObject(_ objectID: String) throws {
        let undo = try captureCorruptionUndo(objectID)
        // The source object table is write-once (ABORT trigger): drop the trigger, change bytes,
        // matching real disk corruption that bypasses SQL; byte count unchanged, CHECK still holds.
        let sql = """
        DROP TRIGGER IF EXISTS is_objects_append_only_update;
        UPDATE is_objects SET content=x'00', byte_size=1 WHERE object_id='\(objectID)';
        """
        try withHandle { handle in
            var error: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(handle, sql, nil, nil, &error)
            guard rc == SQLITE_OK, sqlite3_changes(handle) == 1 else {
                let message = error.map { String(cString: $0) } ?? "sqlite rc=\(rc)"
                if let error { sqlite3_free(error) }
                throw NSError(
                    domain: "ManagedContinuationAdapterTests", code: Int(rc),
                    userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
        corruptUndo = undo
    }

    private func openDatabase() throws -> ESISDatabase {
        let db = try ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: true)
        try db.runMigrations()
        return db
    }

    private func ledger(_ db: ESISDatabase) throws -> Ledger {
        Ledger(
            states: try db.count("execution_states"),
            settlements: try db.count("settlements"))
    }

    private func stageAnchor(_ db: ESISDatabase) throws -> String {
        let settled = try SettlementAuthority.authorize(
            generatedText: "ANCHOR-STATE",
            contractJSON: InformationLoop.chatResultContractJSON,
            verifiedBindings: [:])
        let stateID = "es-anchor-" + UUID().uuidString.lowercased()
        try db.recordExecutionState(
            id: stateID, parentID: nil,
            modelIdentity: ProducerIdentity.identity(fromPath: modelPath).model,
            position: 1, continuationID: UUID().uuidString,
            anchor: settled.payloadDigest, lifecycle: "active", createdAt: Date())
        _ = try db.recordNativeSettlement(settled, stateID: stateID)
        return stateID
    }

    private func makeRequest(
        anchor: String,
        policy: RecomputePolicy = .never,
        key: String?,
        roots: [String]? = nil,
        userContent: JSONValue = .string("summarize the notes")
    ) -> ManagedContinuationRequest {
        ManagedContinuationRequest(
            requestId: "req-" + UUID().uuidString.lowercased(),
            agentId: nil,
            sessionId: "sess-managed-adapter",
            logicalBranchId: "main",
            anchorESStateID: anchor,
            policy: policy,
            idempotencyKey: key,
            consumerESStateID: nil,
            rootIDs: roots ?? [rootID],
            messages: [
                .object(["role": .string("system"), "content": .string("sys")]),
                .object([
                    "role": .string("user"),
                    "content": userContent,
                ]),
            ],
            tools: nil,
            config: ModelConfig())
    }

    private func generator(_ stub: Stub) -> ManagedContinuationGenerate {
        { _, messages in
            GenerationResult(text: stub.record(messages), usage: nil, completion: .complete)
        }
    }

    /// The same stand-in with a declared verdict, which is how a budget-capped or
    /// cancelled managed generation is reproduced without a model.
    private func generator(
        _ stub: Stub, completion: GenerationCompletion
    ) -> ManagedContinuationGenerate {
        { _, messages in
            GenerationResult(text: stub.record(messages), usage: nil, completion: completion)
        }
    }

    private func rewriteNotes(_ text: String) throws {
        try Data(text.utf8).write(to: workRoot.appendingPathComponent("notes.md"))
    }

    private func refusal(
        from request: ManagedContinuationRequest,
        stub: Stub,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> ManagedRefusal.Refusal? {
        await refusal(from: request, generate: generator(stub), file: file, line: line)
    }

    private func refusal(
        from request: ManagedContinuationRequest,
        generate: @escaping ManagedContinuationGenerate,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> ManagedRefusal.Refusal? {
        do {
            _ = try await runNativeManagedCont(
                request: request, modelPath: modelPath, generate: generate)
            XCTFail("expected a typed refusal", file: file, line: line)
            return nil
        } catch let failure as ManagedContinuationFailure {
            guard case .refused(let refusal) = failure else {
                XCTFail("unexpected failure \(failure)", file: file, line: line)
                return nil
            }
            return refusal
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
            return nil
        }
    }

    // MARK: - 1) Fresh run: declared sources, injection evidence, one commit

    func testFreshRunCapturesSourcesInjectsThemAndCommits() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let stub = Stub()
        stub.configure(text: "MANAGED-ANSWER-9001")

        let result = try await runNativeManagedCont(
            request: makeRequest(anchor: anchor, key: "fresh-9001"),
            modelPath: modelPath, generate: generator(stub))

        XCTAssertEqual(result.modelCalls, 1)
        XCTAssertEqual(result.settlementsWritten, 1)
        XCTAssertEqual(result.replayable, true, "embedded bytes make the run replayable")
        XCTAssertEqual(result.content, "MANAGED-ANSWER-9001")
        XCTAssertFalse(result.reusedExecution)
        XCTAssertFalse(result.recomputed)
        XCTAssertEqual(stub.calls, 1)

        // Injection: appended to the trailing user turn, leading prefix stable.
        let sent = stub.lastMessages
        XCTAssertEqual(sent.first?.object?["role"]?.string, "system")
        let user = try XCTUnwrap(sent.last?.object?["content"]?.string)
        XCTAssertTrue(user.hasPrefix("summarize the notes"))
        XCTAssertTrue(user.contains("<source root_id=\"\(rootID!)\" path=\"notes.md\""))
        XCTAssertTrue(user.contains("alpha beta gamma"))

        // Child state sits under the anchor.
        XCTAssertEqual(try db.executionStatePosition(result.childESStateID), 2)

        let finalID = try XCTUnwrap(
            db.settleInputSnapshotObjectID(settlementID: result.settlementID))
        let final = try SnapshotContract.Final.decode(try db.readObject(finalID))
        XCTAssertTrue(final.replayable)
        XCTAssertEqual(final.used.count, 1)
        XCTAssertEqual(final.used.first?.identity.identifier, "file:\(rootID!)/notes.md")
        XCTAssertEqual(final.used.first?.injectedAs, "context[0]")

        let declared = try SnapshotContract.Declared.decode(
            try db.readObject(final.declaredSnapshotID))
        XCTAssertEqual(declared.entries.count, 1)
        XCTAssertEqual(declared.request.rootIDs, [rootID])
        XCTAssertEqual(
            declared.entries.first?.digest,
            SnapshotContract.sha256Hex(Data("alpha beta gamma".utf8)))
        XCTAssertNoThrow(try final.verify(against: declared))
    }

    // MARK: - 1b) A content-part array keeps its parts when the sources go in

    /// The injected context lands as one more text part: the engine-visible
    /// text (messageText) is byte-identical to the string path, while the
    /// non-text parts stay where the client put them instead of being flattened
    /// away on the last user turn.
    func testInjectionKeepsContentPartsOnAMultimodalLastUserTurn() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let stub = Stub()
        stub.configure(text: "MANAGED-PARTS-9003")
        let image = JSONValue.object([
            "type": .string("image_url"),
            "image_url": .object(["url": .string("data:image/png;base64,AAAA")]),
        ])
        let request = makeRequest(
            anchor: anchor, key: "parts-9003",
            userContent: .array([
                .object(["type": .string("text"), "text": .string("summarize the notes")]),
                image,
            ]))

        let result = try await runNativeManagedCont(
            request: request, modelPath: modelPath, generate: generator(stub))
        XCTAssertEqual(result.content, "MANAGED-PARTS-9003")

        let sent = stub.lastMessages
        let content = try XCTUnwrap(sent.last?.object?["content"])
        guard case .array(let parts) = content else {
            XCTFail("the last user turn must stay a content-part array")
            return
        }
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[1], image, "the non-text part survives injection")
        let injected = try XCTUnwrap(parts.last?.object?["text"]?.string)
        XCTAssertTrue(injected.hasPrefix("\n\n<source root_id=\"\(rootID!)\" path=\"notes.md\""))
        XCTAssertTrue(injected.contains("alpha beta gamma"))
        XCTAssertEqual(
            content.messageText,
            "summarize the notes" + injected,
            "the flattened text the engine reads is the string-path text")
    }

    // MARK: - 2) Replay: settled value, zero model calls

    func testReplayServesSettledValueWithoutModelCall() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let stub = Stub()
        stub.configure(text: "REPLAY-VALUE-9002")

        _ = try await runNativeManagedCont(
            request: makeRequest(anchor: anchor, key: "replay-9002"),
            modelPath: modelPath, generate: generator(stub))
        XCTAssertEqual(stub.calls, 1)

        let replay = try await runNativeManagedCont(
            request: makeRequest(anchor: anchor, key: "replay-9002"),
            modelPath: modelPath, generate: generator(stub))

        XCTAssertTrue(replay.reusedExecution)
        XCTAssertEqual(replay.modelCalls, 0)
        XCTAssertEqual(replay.settlementsWritten, 0)
        XCTAssertEqual(replay.content, "REPLAY-VALUE-9002")
        XCTAssertEqual(stub.calls, 1, "a replay never calls the model")
    }

    func testCorruptCommittedReceiptCannotBecomeAnEmptyReplayAnswer() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let stub = Stub()
        stub.configure(text: "REPLAY-RECEIPT-INTEGRITY")
        let first = try await runNativeManagedCont(
            request: makeRequest(anchor: anchor, key: "corrupt-receipt-replay"),
            modelPath: modelPath, generate: generator(stub))
        XCTAssertEqual(first.content, "REPLAY-RECEIPT-INTEGRITY")

        let receipt = try XCTUnwrap(try db.settlementReceipt(first.settlementID))
        let payloadObjectID = try XCTUnwrap(receipt.payloadObjectID)
        try corruptObject(payloadObjectID)

        XCTAssertThrowsError(try replayContent(
            db: db, settlementID: first.settlementID,
            expectedStateID: first.childESStateID),
            "a damaged receipt must not be converted into an empty answer")
        let before = try ledger(db)
        do {
            _ = try await runNativeManagedCont(
                request: makeRequest(anchor: anchor, key: "corrupt-receipt-replay"),
                modelPath: modelPath, generate: generator(stub))
            XCTFail("a corrupt committed receipt must not be replayed")
        } catch {
            XCTAssertFalse(String(describing: error).isEmpty)
        }
        XCTAssertEqual(stub.calls, 1, "a damaged replay must not call the model")
        XCTAssertEqual(try ledger(db), before)
    }

    // MARK: - 3) Changed source under `never`: refused before generation

    func testChangedSourceRefusesUnderNeverPolicy() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let stub = Stub()
        stub.configure(text: "FIRST-9003")

        let first = try await runNativeManagedCont(
            request: makeRequest(anchor: anchor, key: "never-9003"),
            modelPath: modelPath, generate: generator(stub))
        try rewriteNotes("alpha beta gamma delta")

        let before = try ledger(db)
        let attempt = await refusal(
            from: makeRequest(anchor: first.childESStateID, key: nil), stub: stub)
        let refused = try XCTUnwrap(attempt)
        XCTAssertEqual(refused.cause, .snapshotInconsistent)
        XCTAssertEqual(refused.phase, .p1)
        XCTAssertEqual(stub.calls, 1, "refusal happens before any model call")
        XCTAssertEqual(try ledger(db), before, "a refusal writes no state or settlement")
    }

    // MARK: - 4) Changed source under `allow_safe_recompute`: one new commit

    func testChangedSourceRecomputesUnderAllowSafeRecompute() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let stub = Stub()
        stub.configure(text: "FIRST-9004")

        let first = try await runNativeManagedCont(
            request: makeRequest(anchor: anchor, key: "recompute-9004"),
            modelPath: modelPath, generate: generator(stub))
        try rewriteNotes("alpha beta gamma delta")
        stub.configure(text: "SECOND-9004")

        let second = try await runNativeManagedCont(
            request: makeRequest(
                anchor: first.childESStateID, policy: .allowSafeRecompute,
                key: "recompute-9004b"),
            modelPath: modelPath, generate: generator(stub))

        XCTAssertTrue(second.recomputed, "a permitted recompute is reported as such")
        XCTAssertFalse(second.reusedExecution)
        XCTAssertEqual(second.modelCalls, 1)
        XCTAssertEqual(second.settlementsWritten, 1)
        XCTAssertEqual(second.content, "SECOND-9004")
        XCTAssertEqual(stub.calls, 2)
        XCTAssertNotEqual(second.declaredSnapshotID, first.declaredSnapshotID)

        let finalID = try XCTUnwrap(
            db.settleInputSnapshotObjectID(settlementID: second.settlementID))
        let final = try SnapshotContract.Final.decode(try db.readObject(finalID))
        XCTAssertTrue(final.replayable)
    }

    // MARK: - 5) Same key, different inputs: conflict inside P2

    func testSameKeyWithChangedInputsConflictsInsideP2() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let stub = Stub()
        stub.configure(text: "KEYED-9005")

        _ = try await runNativeManagedCont(
            request: makeRequest(anchor: anchor, key: "conflict-9005"),
            modelPath: modelPath, generate: generator(stub))
        try rewriteNotes("alpha beta gamma epsilon")

        let before = try ledger(db)
        let attempt = await refusal(
            from: makeRequest(anchor: anchor, key: "conflict-9005"), stub: stub)
        let refused = try XCTUnwrap(attempt)

        XCTAssertEqual(refused.cause, .idempotencyConflict)
        XCTAssertEqual(refused.phase, .p2)
        XCTAssertEqual(stub.calls, 2, "the model ran before the conflict was detected")
        XCTAssertEqual(
            try ledger(db), before,
            "a P2 refusal writes no second state or settlement")
    }

    // MARK: - 6) Race: two lanes, one key -> exactly one commit

    /// Holds both lanes inside G so neither P2 can run before the other has read
    /// P1's (empty) idempotency lookup. Without the pair arriving the test would
    /// hang until xcodebuild's per-test timeout, which is the intended signal:
    /// a lane that refuses before G would make this assertion meaningless.
    private actor Rendezvous {
        private let expected: Int
        private var arrivals = 0
        private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var released = false

        init(_ expected: Int) { self.expected = expected }

        func arrive() {
            arrivals += 1
            guard arrivals >= expected else { return }
            let waiters = arrivalWaiters
            arrivalWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func waitForAll() async {
            if arrivals >= expected { return }
            await withCheckedContinuation { arrivalWaiters.append($0) }
        }

        func release() {
            released = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func waitForRelease() async {
            if released { return }
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
    }

    private struct RaceOutcome: Sendable {
        var committed = false
        var modelCalls = 0
        var settlementsWritten = 0
        var cause: ManagedRefusal.Cause?
        var phase: ManagedRefusal.Phase?
        var error: String?
    }

    private struct RaceLane: Sendable {
        let modelPath: String
        let generate: ManagedContinuationGenerate

        func run(_ request: ManagedContinuationRequest) async -> RaceOutcome {
            do {
                let result = try await runNativeManagedCont(
                    request: request, modelPath: modelPath, generate: generate)
                return RaceOutcome(
                    committed: true, modelCalls: result.modelCalls,
                    settlementsWritten: result.settlementsWritten)
            } catch let failure as ManagedContinuationFailure {
                if case .refused(let refusal) = failure {
                    return RaceOutcome(cause: refusal.cause, phase: refusal.phase)
                }
                return RaceOutcome(error: "\(failure)")
            } catch {
                return RaceOutcome(error: "\(error)")
            }
        }
    }

    func testConcurrentSameKeyCommitsExactlyOnce() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let stub = Stub()
        stub.configure(text: "RACE-9007")
        let rendezvous = Rendezvous(2)

        let lane = RaceLane(modelPath: modelPath, generate: { _, messages in
            let text = stub.record(messages)
            await rendezvous.arrive()
            await rendezvous.waitForRelease()
            return GenerationResult(text: text, usage: nil, completion: .complete)
        })

        let before = try ledger(db)
        let key = "race-9007"
        let requestA = makeRequest(anchor: anchor, key: key)
        let requestB = makeRequest(anchor: anchor, key: key)
        async let first = lane.run(requestA)
        async let second = lane.run(requestB)
        await rendezvous.waitForAll()
        await rendezvous.release()
        let outcomes = await [first, second]

        XCTAssertNil(outcomes.compactMap(\.error).first)
        XCTAssertEqual(stub.calls, 2, "both lanes reached the model before either committed")

        let committed = outcomes.filter(\.committed)
        let refused = outcomes.filter { !$0.committed && $0.error == nil }
        XCTAssertEqual(committed.count, 1, "one key owns exactly one execution")
        XCTAssertEqual(refused.count, 1)
        XCTAssertEqual(committed.first?.modelCalls, 1)
        XCTAssertEqual(committed.first?.settlementsWritten, 1)
        XCTAssertEqual(refused.first?.cause, .idempotencyConflict)
        XCTAssertEqual(refused.first?.phase, .p2)

        let after = try ledger(db)
        XCTAssertEqual(after.states, before.states + 1)
        XCTAssertEqual(after.settlements, before.settlements + 1)

        let replay = try await runNativeManagedCont(
            request: makeRequest(anchor: anchor, key: key),
            modelPath: modelPath, generate: generator(stub))
        XCTAssertTrue(replay.reusedExecution, "the committed lane is now the replay owner")
        XCTAssertEqual(replay.modelCalls, 0)
        XCTAssertEqual(stub.calls, 2)
    }

    // MARK: - 7) Unknown root: refused before generation

    func testUnknownRootIsRefusedBeforeGeneration() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let stub = Stub()
        stub.configure(text: "UNREACHABLE")

        let before = try ledger(db)
        let attempt = await refusal(
            from: makeRequest(anchor: anchor, key: nil, roots: ["work-missing"]),
            stub: stub)
        let refused = try XCTUnwrap(attempt)

        XCTAssertEqual(refused.cause, .snapshotSourceUnreadable)
        XCTAssertEqual(refused.phase, .p1)
        XCTAssertEqual(stub.calls, 0)
        XCTAssertEqual(try ledger(db), before)
    }

    // MARK: - Managed source capture path and inventory safety

    private func managedSnapshotRequest(roots: [String]) -> SnapshotContract.Request {
        SnapshotContract.Request(
            kind: "managed_continuation", rootIDs: roots,
            contractJSON: InformationLoop.chatResultContractJSON,
            recomputePolicy: RecomputePolicy.never.rawValue,
            idempotencyKey: nil)
    }

    func testManagedCaptureRejectsSamePathRootReplacementBeforeGeneration() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let before = try ledger(db)
        let moved = workRoot.deletingLastPathComponent()
            .appendingPathComponent("VeriCarryManagedAdapterMoved-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.moveItem(at: workRoot, to: moved)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        try Data("replacement bytes".utf8).write(to: workRoot.appendingPathComponent("replacement.md"))

        let stub = Stub()
        stub.configure(text: "must not run")
        let attempt = await refusal(
            from: makeRequest(anchor: anchor, key: nil, roots: [rootID]), stub: stub)
        let refused = try XCTUnwrap(attempt)
        XCTAssertEqual(refused.cause, .snapshotSourceUnreadable)
        XCTAssertEqual(refused.phase, .p1)
        XCTAssertEqual(stub.calls, 0)
        XCTAssertEqual(try ledger(db), before)
    }

    func testManagedCaptureRejectsSymlinkFileEscapeBeforeGeneration() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let before = try ledger(db)
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("VeriCarryManagedOutside-\(UUID().uuidString).txt")
        let link = workRoot.appendingPathComponent("outside-link.txt")
        try Data("outside secret".utf8).write(to: outside)
        defer {
            try? FileManager.default.removeItem(at: outside)
            try? FileManager.default.removeItem(at: link)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let stub = Stub()
        stub.configure(text: "must not run")
        let attempt = await refusal(
            from: makeRequest(anchor: anchor, key: nil, roots: [rootID]), stub: stub)
        let refused = try XCTUnwrap(attempt)
        XCTAssertEqual(refused.cause, .snapshotSourceUnreadable)
        XCTAssertEqual(refused.phase, .p1)
        XCTAssertEqual(stub.calls, 0)
        XCTAssertEqual(try ledger(db), before)
    }

    func testManagedCaptureRejectsSymlinkedRootAliasBeforeGeneration() async throws {
        let db = try openDatabase()
        let anchor = try stageAnchor(db)
        let before = try ledger(db)
        let moved = workRoot.deletingLastPathComponent()
            .appendingPathComponent(
                "VeriCarryManagedAdapterMovedRoot-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.moveItem(at: workRoot, to: moved)
        try FileManager.default.createSymbolicLink(
            at: workRoot, withDestinationURL: moved)

        let stub = Stub()
        stub.configure(text: "must not run")
        let attempt = await refusal(
            from: makeRequest(anchor: anchor, key: nil, roots: [rootID]), stub: stub)
        let refused = try XCTUnwrap(attempt)
        XCTAssertEqual(refused.cause, .snapshotSourceUnreadable)
        XCTAssertEqual(refused.phase, .p1)
        XCTAssertEqual(stub.calls, 0)
        XCTAssertEqual(try ledger(db), before)
    }

    func testManagedCaptureFailsOnIncompleteEnumerationAndEnforcesBounds() throws {
        let db = try openDatabase()
        let blocked = workRoot.appendingPathComponent("blocked", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("hidden behind permissions".utf8).write(to: blocked.appendingPathComponent("secret.md"))
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
            try? FileManager.default.removeItem(at: blocked)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        XCTAssertThrowsError(try ManagedSourceCapture.capture(
            managedSnapshotRequest(roots: [rootID]), database: db))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
        try FileManager.default.removeItem(at: blocked)
        try Data("second file".utf8).write(to: workRoot.appendingPathComponent("second.md"))
        XCTAssertThrowsError(try ManagedSourceCapture.capture(
            managedSnapshotRequest(roots: [rootID]), database: db,
            limits: .init(maxVisitedEntries: 1)))
        XCTAssertThrowsError(try ManagedSourceCapture.capture(
            managedSnapshotRequest(roots: [rootID]), database: db,
            limits: .init(maxTotalBytesRead: 1)))
    }

    // MARK: - 8) T-1: an unfinished generation cannot become a settlement

    /// The managed entry owns the only model call the pipeline makes, and it runs
    /// inside G — after the snapshot was declared, before P2 writes. So a capped,
    /// cancelled or unattested output has to be refused exactly there: the model
    /// cost is real and already spent, while the settlement that would have made
    /// it reusable never exists.
    func testUnfinishedGenerationIsRefusedBeforeAnyWrite() async throws {
        for verdict in [
            GenerationCompletion.capped, .cancelled, .unconfirmed,
        ] {
            let db = try openDatabase()
            let anchor = try stageAnchor(db)
            let stub = Stub()
            stub.configure(text: "MANAGED-PARTIAL")
            let before = try ledger(db)

            let attempt = await refusal(
                from: makeRequest(anchor: anchor, key: "t1-\(verdict.wireName)"),
                generate: generator(stub, completion: verdict))
            let refused = try XCTUnwrap(attempt, "\(verdict) produced no typed refusal")

            XCTAssertEqual(refused.cause, .generationIncomplete)
            XCTAssertEqual(refused.phase, .g, "the verdict is only knowable after the model ran")
            XCTAssertEqual(refused.evidence["completion"], verdict.wireName)
            XCTAssertEqual(stub.calls, 1)
            XCTAssertEqual(
                try ledger(db), before,
                "\(verdict) commits no state and no settlement, so it cannot be reused")

            // The refusal is not a cacheable terminal either: a second attempt with
            // a finished generation is an ordinary fresh run, not a replay of the
            // unfinished one.
            let fresh = try await runNativeManagedCont(
                request: makeRequest(anchor: anchor, key: "t1-\(verdict.wireName)-retry"),
                modelPath: modelPath, generate: generator(stub))
            XCTAssertFalse(fresh.reusedExecution)
            XCTAssertEqual(fresh.settlementsWritten, 1)
        }
    }
}
