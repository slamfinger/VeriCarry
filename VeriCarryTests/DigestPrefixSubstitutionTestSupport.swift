import Foundation
import SQLite3
import Network
import XCTest
import LOCALBCore
import VeriCarryRuntimeContract

@testable import VeriCarry

/// Shared fixture for the digest prefix substitution suites.
///
/// Holds the isolated server host, HTTP stub, database helpers and the
/// class-level scheduler/URLProtocol guards that every behaviour-split suite
/// needs. Each test keeps its own setUp/tearDown and body unchanged.
class DigestPrefixSubstitutionTestCase: XCTestCase {

    let port = 59_383

    var isolationRoot: URL!
    var modelPath: String!
    var host: LOCALBAuthorizedE2E.Host!
    var stub: Stub!
    var requestAdmission: RequestAdmissionScheduler?

    /// Intercepts the digest scheduler's model transport. Installed for the
    /// whole class and NEVER restored to .shared: a drain task that outlives a
    /// test must not be able to reach the real engine at 127.0.0.1:8000. After
    /// the last test the responder is a refusing guard, so any waking drain
    /// fails transiently against the stub instead of touching real state.
    final class DigestStubURLProtocol: URLProtocol {
        nonisolated(unsafe) static var responder: ((URLRequest) -> (Int, String))?
        override class func canInit(with request: URLRequest) -> Bool { responder != nil }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let responder = Self.responder, let url = request.url else { return }
            let (status, body) = responder(request)
            let http = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    final class Stub: @unchecked Sendable {
        private let lock = NSLock()
        private var _generate = 0
        private var _messages: [JSONValue] = []
        private var _digestGenerate = 0
        private var _digestMessages: [JSONValue] = []
        private var _holdNextGeneration = false
        private var _generationHeld = false
        private var _heldContinuation: CheckedContinuation<Void, Never>?
        nonisolated(unsafe) var text = "DIGEST-SPIKE-SETTLED-ANSWER"
        nonisolated(unsafe) var completion: GenerationCompletion = .complete
        /// Warm-digest lane output. Default is NOT digest format, so the
        /// existing anchors keep exercising the fail-open fallback path;
        /// warm-success tests arm a producing value.
        nonisolated(unsafe) var digestText = "DIGEST-SPIKE-SETTLED-ANSWER"
        nonisolated(unsafe) var digestDelay: TimeInterval = 0
        func bump(_ messages: [JSONValue]) {
            lock.withLock { _generate += 1; _messages = messages }
        }
        func bumpDigest(_ messages: [JSONValue]) {
            lock.withLock { _digestGenerate += 1; _digestMessages = messages }
        }
        var generate: Int { lock.withLock { _generate } }
        var messages: [JSONValue] { lock.withLock { _messages } }
        var digestGenerate: Int { lock.withLock { _digestGenerate } }
        var digestMessages: [JSONValue] { lock.withLock { _digestMessages } }
        func holdNextGeneration() { lock.withLock { _holdNextGeneration = true } }
        var generationHeld: Bool { lock.withLock { _generationHeld } }
        func holdGeneration() async {
            let shouldHold = lock.withLock { () -> Bool in
                guard _holdNextGeneration else { return false }
                _holdNextGeneration = false
                return true
            }
            guard shouldHold else { return }
            await withCheckedContinuation { continuation in
                lock.withLock {
                    _heldContinuation = continuation
                    _generationHeld = true
                }
            }
        }
        func releaseHeldGeneration() {
            lock.withLock {
                _heldContinuation?.resume()
                _heldContinuation = nil
                _generationHeld = false
            }
        }
    }

    final class DiagnosticCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ line: String) {
            lock.withLock { storage.append(line) }
        }
        var lines: [String] { lock.withLock { storage } }
    }

    override func setUpWithError() throws {
        guard TurnDigestScheduler.resetQueueForTesting() else {
            throw NSError(
                domain: "DigestPrefixSubstitutionTests", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "previous test left a live digest worker"])
        }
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

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VeriCarryDigestPrefix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"model_type":"digest-prefix-http-model-free-stand-in"}"#.utf8)
            .write(to: dir.appendingPathComponent("tokenizer.adapter.json"))
        modelPath = dir.path

        host = try LOCALBAuthorizedE2E.makeHost()
        stub = Stub()
        // The HTTP server below stands in for a loaded local runtime. Declare
        // that simulated backend explicitly; production eligibility remains live.
        // No real engine contact, ever: the stub session refuses every digest
        // request unless a test arms a producing responder. A refused job fails
        // transiently and stays in the queue (observable), and the drain exits
        // instead of parking — a drain parked in waitForIdle captures the quiet
        // period at entry and would hold the single generation permit forever.
        TurnDigestScheduler.idleQuietPeriodForTesting = 0
        TurnDigestScheduler.admissionLivenessForTesting = nil
        // Explicit OFF baseline for tests (product default is ON since owner
        // 2026-11-23 ruling); ON-arm tests setenv "1" below. Decouples the
        // test baseline from the product default so both stay testable.
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "0", 1)
        unsetenv("VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS")
        MessageSignatureDiagnostics.sink = nil
        // Compaction baseline is explicit too (owner 2026-11-28, L31): the
        // product default is architecture-dependent (sparse/cloud = 2,
        // trimmable = 0, undeclared = 0), so a bare unsetenv would silently
        // couple these tests to whichever backend declared itself.
        setenv("VERICARRY_DIGEST_COMPACTION_KEEP", "0", 1)
        unsetenv("VERICARRY_DIGEST_COMPACTION_BUDGET_CHARS")
        unsetenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_TURNS")
        unsetenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS")
        DigestStubURLProtocol.responder = { _ in (503, "digest-stub-unarmed") }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DigestStubURLProtocol.self]
        TurnDigestScheduler.completeSession = URLSession(configuration: config)
    }

    override func tearDown() async throws {
        MessageSignatureDiagnostics.sink = nil
        requestAdmission = nil
        TurnDigestScheduler.idleQuietPeriodForTesting = 0
        TurnDigestScheduler.admissionLivenessForTesting = nil
        DigestStubURLProtocol.responder = { _ in (503, "digest-stub-teardown-guard") }
        let drained = await TurnDigestScheduler.waitForDrainIdleForTesting()
        // Digest handoff moved topic semantics onto its own queue (2026-12-04). A
        // pass still in flight would write into the next test's VERICARRY_HOME.
        _ = await TurnDigestScheduler.waitForTopicsIdleForTesting()
        guard drained else {
            XCTFail("digest drain must release its worker ownership")
            throw NSError(
                domain: "DigestPrefixSubstitutionTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "digest drain timed out; cleanup parked"])
        }
        XCTAssertTrue(TurnDigestScheduler.resetQueueForTesting())

        unsetenv("VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS")
        unsetenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION")
        unsetenv("VERICARRY_DIGEST_COMPACTION_KEEP")
        unsetenv("VERICARRY_DIGEST_COMPACTION_BUDGET_CHARS")
        unsetenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_TURNS")
        unsetenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS")
        // Keep the refusing stub and real admission reporting installed: a late
        // drain must fail against the stub, never reach 127.0.0.1:8000 or park
        // on a synthetic busy admission.
        TurnDigestScheduler.admissionLivenessForTesting = nil
        TurnDigestScheduler.idleQuietPeriodForTesting = 0
        if let modelPath { try? FileManager.default.removeItem(atPath: modelPath) }
        stub = nil
        host = nil
        try await super.tearDown()
    }

    // MARK: - Server + real authorized request

    @MainActor
    func withServer(
        _ run: () async throws -> Void
    ) async throws {
        let stub = self.stub!
        let identity = ProducerIdentity.identity(fromPath: modelPath)
        let server = HTTPServer(
            port: port,
            modelId: "digest-prefix-http-test",
            generateHandler: { _, _, sessionId, _, messages, _, _, onChunk, _, _ in
                // The warm-digest lane is a separate engine session: count it
                // separately so chat-generation anchors stay exact, and never
                // let its prompt overwrite the captured chat rendering.
                if sessionId == "vericarry-turn-digest" {
                    stub.bumpDigest(messages)
                    if stub.digestDelay > 0 {
                        try? await Task.sleep(
                            nanoseconds: UInt64(stub.digestDelay * 1_000_000_000))
                    }
                    onChunk(stub.digestText)
                    return GenerationResult(
                        text: stub.digestText, usage: nil, completion: .complete)
                }
                stub.bump(messages)
                await stub.holdGeneration()
                onChunk(stub.text)
                return GenerationResult(text: stub.text, usage: nil, completion: stub.completion)
            },
            forkBranchHandler: { _, _, _, target in
                SessionCacheMetadata(
                    storageKey: "t/\(target)", modelId: "digest-prefix-http-test",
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
            },
            requestAdmission: requestAdmission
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

    func executeDatabaseSQL(_ sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(
            ManagedPaths.databaseURL.path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "DigestPrefixSubstitutionTests", code: Int(openRC))
        }
        defer { sqlite3_close_v2(handle) }
        // The live app and the digest drain write concurrently; the product's
        // own connections wait on locks (busy_timeout=5000), so must these.
        sqlite3_busy_timeout(handle, 5000)
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &error)
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
            sqlite3_free(error)
            throw NSError(domain: "DigestPrefixSubstitutionTests", code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    func queryRows(_ sql: String) throws -> [[String]] {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(
            ManagedPaths.databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "DigestPrefixSubstitutionTests", code: Int(openRC))
        }
        defer { sqlite3_close_v2(handle) }
        sqlite3_busy_timeout(handle, 5000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "DigestPrefixSubstitutionTests", code: -1)
        }
        defer { sqlite3_finalize(stmt) }
        var rows: [[String]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String] = []
            for i in 0..<sqlite3_column_count(stmt) {
                row.append(sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "NULL")
            }
            rows.append(row)
        }
        return rows
    }

    @MainActor
    func dispatch(
        session: String, messages: [[String: Any]], tools: [[String: Any]]? = nil,
        toolChoice: Any? = nil, metadata: [String: Any]? = nil,
        turnIndex: Int? = nil, auxiliaryHeader: String? = nil
    ) async throws -> (status: Int, body: [String: Any]) {
        var body: [String: Any] = [
            "model": "digest-prefix-http-test",
            "messages": messages,
            "session_id": session,
            "stream": false,
        ]
        if let tools { body["tools"] = tools }
        if let toolChoice { body["tool_choice"] = toolChoice }
        if let metadata { body["metadata"] = metadata }
        if let turnIndex { body["turn_index"] = turnIndex }
        let payload = try JSONSerialization.data(withJSONObject: body)
        let result = try await LOCALBAuthorizedE2E.send(
            host: host, port: port, method: "POST",
            path: "/v1/chat/completions",
            contentType: "application/json",
            body: payload,
            additionalHeaders: auxiliaryHeader.map { ["X-VeriCarry-Aux": $0] } ?? [:])
        let object = (try? JSONSerialization.jsonObject(with: result.0)) as? [String: Any] ?? [:]
        return (result.1.statusCode, object)
    }

    func user(_ text: String) -> [String: Any] {
        ["role": "user", "content": text]
    }

    func assistant(_ text: String) -> [String: Any] {
        ["role": "assistant", "content": text]
    }

    /// The same signed dispatch on the Anthropic Messages wire Claude Code
    /// speaks: top-level `system`, content blocks, and the conversation id in
    /// `metadata.user_id` (a JSON string) instead of a body field.
    @MainActor
    func dispatchAnthropic(
        session: String,
        messages: [[String: Any]],
        system: String = "DIGEST-SPIKE-TRUNK-SYSTEM",
        stream: Bool = false
    ) async throws -> (status: Int, body: [String: Any], raw: String) {
        let body: [String: Any] = [
            "model": "digest-prefix-http-test",
            "max_tokens": 64,
            "system": system,
            "messages": messages,
            "stream": stream,
            "metadata": ["user_id": "{\"session_id\":\"\(session)\"}"],
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        let result = try await LOCALBAuthorizedE2E.send(
            host: host, port: port, method: "POST",
            path: "/v1/messages",
            contentType: "application/json",
            body: payload,
            additionalHeaders: ["anthropic-version": "2023-06-01"])
        let raw = String(decoding: result.0, as: UTF8.self)
        let object = (try? JSONSerialization.jsonObject(with: result.0)) as? [String: Any] ?? [:]
        return (result.1.statusCode, object, raw)
    }

    func anthropicUser(_ text: String) -> [String: Any] {
        ["role": "user", "content": [["type": "text", "text": text]]]
    }

    func anthropicAssistant(_ text: String) -> [String: Any] {
        ["role": "assistant", "content": [["type": "text", "text": text]]]
    }

    let system: [String: Any] = [
        "role": "system", "content": "DIGEST-SPIKE-TRUNK-SYSTEM",
    ]

    static func modelBody(_ content: String) -> String {
        let object: [String: Any] = [
            "choices": [["message": ["role": "assistant", "content": content]]]
        ]
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(data: data, encoding: .utf8)!
    }

    func seedDigest(session: String, turn: Int, text: String) async throws {
        // `drainQueued`: a job admitted but not started yet leaves `working`
        // false, so the old check read "idle" with durable work still owed and
        // the drain overwrote the seed afterwards (the CI failure this issue
        // names). The drain is insert-first-writer-wins, so waiting for an
        // empty queue keeps it from rewriting the seeded row.
        _ = await TurnDigestScheduler.waitForDrainIdleForTesting(
            timeout: 5, drainQueued: true)
        // The settle-time WARM writer is not a scheduler job (it runs on the
        // request path after the response bytes reach the client), so an empty
        // drain queue does not cover it. Its sequence — check the row, insert
        // if absent, remember in memory — can straddle this seed: the row keeps
        // the seed (insertIfAbsent returns the existing row), but a warm writer
        // already past its existence check remembers its mechanical text after
        // the seed's remember, and memory is last-write-wins (CI run
        // 51048497795, build 54). Wait for it instead of polling for stability.
        _ = await TurnDigestScheduler.waitForWarmDigestIdleForTesting(timeout: 5)
        // UPSERT: a folded reuse turn may already have inherited a digest
        // zero-call (fix A); seeding overrides it rather than colliding.
        try executeDatabaseSQL("""
        INSERT INTO turn_digests(session_id, turn_index, digest, keywords, model, created_at)
        VALUES('\(session)', \(turn), '\(text)', 'kw', 'test', '816900000.0')
        ON CONFLICT(session_id, turn_index) DO UPDATE SET
            digest=excluded.digest, keywords=excluded.keywords,
            model=excluded.model, created_at=excluded.created_at;
        """)
        // Render reads in-process memory (ISContextLedger) first, then self-heals to the DB. After
        // digests went mechanical, settle writes one and remembers it, so a DB-written seed must
        // sync memory too, else it is shadowed — a fixture bypass of the product write path.
        ISContextLedger.shared.rememberDigest(
            scope: session, turnIndex: turn, digest: text)
        // A warm writer that started before this UPSERT committed may still
        // land its remember after ours; wait it out and re-assert the seed. Any
        // warm writer that starts later sees the seeded row and returns early.
        _ = await TurnDigestScheduler.waitForWarmDigestIdleForTesting(timeout: 5)
        if ISContextLedger.shared.digestChain(scope: session)[turn] != text {
            ISContextLedger.shared.rememberDigest(
                scope: session, turnIndex: turn, digest: text)
        }
    }

    /// Wait until the product's own digest for this turn is durably written.
    ///
    /// A dispatch returning does not mean its digest write landed: the warm
    /// path runs after the response bytes, and the drain may still be queued.
    /// A test that seeds this turn must see the product's row first, otherwise
    /// it seeds into a race and CI picks the winner (run 48704315508).
    func waitForProductDigest(
        session: String, turn: Int, timeout: TimeInterval = 10
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try digestText(session: session, turn: turn) != nil {
                _ = await TurnDigestScheduler.waitForDrainIdleForTesting(
                    timeout: 5, drainQueued: true)
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("\(session)#\(turn): the product never wrote its digest")
    }

    /// Create a state where "the turn exists, the digest does not".
    ///
    /// After digests went mechanical the gap **self-heals**: the settle-time warm write and the
    /// background drain write the same mechanical text, and the latter re-queues by gap on finish.
    /// So the delete must happen after both writers go quiet, else the deleted row comes back — CI
    /// only drags the writers out longer and exposes this race (locally they land first). So we
    /// wait for the row to really arrive (proof settle wrote), then for an empty queue and an idle
    func forgetDigest(session: String, turn: Int) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, try digestText(session: session, turn: turn) == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        for _ in 0..<50 {
            _ = await TurnDigestScheduler.waitForDrainIdleForTesting()
            guard TurnDigestScheduler.pendingDepth == 0 else {
                try await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
            try executeDatabaseSQL("""
            DELETE FROM turn_digests
             WHERE session_id='\(session)' AND turn_index=\(turn);
            """)
            ISContextLedger.shared.forgetDigest(scope: session, turnIndex: turn)
            // If the worker finishes at delete time it re-queues the turn and rewrites the gap;
            // clearing the queue is an existing test-only hook, perfect for cutting that off.
            guard TurnDigestScheduler.resetQueueForTesting() else { continue }
            try await Task.sleep(nanoseconds: 30_000_000)
            _ = await TurnDigestScheduler.waitForDrainIdleForTesting()
            if TurnDigestScheduler.pendingDepth == 0,
               try digestText(session: session, turn: turn) == nil {
                return
            }
        }
        XCTFail("\(session)#\(turn) 的摘要删不掉：写者一直把它补回来")
    }

    func digestText(session: String, turn: Int) throws -> String? {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(
            ManagedPaths.databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let handle else {
            throw NSError(domain: "DigestPrefixSubstitutionTests", code: Int(openRC))
        }
        defer { sqlite3_close_v2(handle) }
        sqlite3_busy_timeout(handle, 5000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, """
            SELECT digest FROM turn_digests
             WHERE session_id=? AND turn_index=?;
            """, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, session, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_int64(stmt, 2, Int64(turn))
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let raw = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: raw)
    }

    func renderedTexts(_ messages: [JSONValue]) -> [String] {
        messages.map { $0.object?["content"]?.messageText ?? "" }
    }

    /// A substitution rewrites element TEXT in place, so the client's array keeps
    /// its count, order, roles and tool_call ids. A folded element therefore ends
    /// with the digest header, and its neighbours keep their bytes.
    func assertFolded(
        _ rendered: [String], at index: Int, _ header: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        guard rendered.indices.contains(index) else {
            XCTFail("no element \(index) in \(rendered.count)", file: file, line: line)
            return
        }
        XCTAssertTrue(
            rendered[index].hasSuffix(header),
            "element \(index) does not end with the digest header.\n  got: \(rendered[index])",
            file: file, line: line)
    }

    /// The first instruction block opens with the built-in IS consumption
    /// protocol (`ISConsumptionProtocol.base`) ahead of the client's own text,
    /// so the trunk is the block's tail and the block starts at the marker.
    func assertTrunk(
        _ rendered: String, _ expected: String = "DIGEST-SPIKE-TRUNK-SYSTEM",
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(
            rendered.hasPrefix(ConsumptionContractRenderer.marker),
            "element does not open with the IS consumption protocol.\n  got: \(rendered.prefix(80))",
            file: file, line: line)
        XCTAssertTrue(
            rendered.hasSuffix(expected),
            "element does not end with the client's own text.\n  got: \(rendered.suffix(80))",
            file: file, line: line)
    }

    /// The warm digest runs AFTER the response bytes reach the client (the
    /// handler holds the permit until it finishes), so a dispatch returning
    /// does not mean the warm write landed. Poll instead of racing it.
    func waitUntil(
        _ what: String, timeout: TimeInterval = 5,
        _ predicate: () throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try predicate() { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    func diagnosticPayloads(_ lines: [String]) -> [[String: Any]] {
        lines.compactMap { line in
            guard line.hasPrefix("[MSG_SIG] ") else { return nil }
            let json = String(line.dropFirst("[MSG_SIG] ".count))
            return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        }
    }

    func l3Question(version: String = "2", lead: String? = nil) -> String {
        """
        \(lead ?? "请记住以下源记录，只回一句“已收到”：")

        source_id: C60C1378-2740-4B57-9EB9-1F0F4E2AA306
        version: \(version)
        document_id: IS-NOTE-C60C1378
        value: C fileScan 提效已实施提交 d664d12
        note_kind: status@owner
        status: current
        representation: verbatim
        supersedes: 91A72DB4-A5D9-415F-A238-9ABE1D12C8B2
        recorded_at: 816971551.91812599
        content:
        C fileScan 提效已实施提交 d664d12。
        """
    }
}
