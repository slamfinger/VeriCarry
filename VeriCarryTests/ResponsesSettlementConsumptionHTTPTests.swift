import Foundation
import Network
import XCTest
import LOCALBCore
import VeriCarryRuntimeContract

@testable import VeriCarry

/// Stage B end-to-end proof at the REAL product HTTP entry: `/v1/responses`
/// with the typed `settlement_consumption` opt-in must return the settled value
/// with ZERO generation calls, while the same endpoint without the field keeps
/// its ordinary semantics.
///
/// Every assertion goes through the real dispatch:
///
///   signed HTTPS POST /v1/responses
///     -> HTTPServer.route -> handleResponsesNonStreaming
///     -> settleConsumeStep -> the REAL adapter
///        (`makeSettleConsumeHandler`, the carrier-neutral factory both
///         MLX and llama.cpp wire ->
///         `ProducerIdentity.consumeSettle` ->
///         `ExecutionStateGraphStore.consumeSettle` ->
///         `SettlementConsumption.consume`, one BEGIN IMMEDIATE)
///     -> completed 200 / typed refusal
///
/// The only substituted component is generation (a counter, never a model).
/// The consuming identity is the runtime's own model-path-derived identity, so
/// the source settlement is staged with that same identity.
///
/// Runs only with the three isolated roots injected (`VERICARRY_HOME`,
/// `VERICARRY_CACHE_ROOT`, `VERICARRY_STATE_GRAPH_STORE`); otherwise XCTSkip.
final class ResponsesSettlementConsumptionHTTPTests: XCTestCase {

    private var allocatedPorts = Set<Int>()

    /// A fixed port is not a test-isolation boundary: another suite in this test
    /// host asks the kernel for a bindable port, and the kernel's ephemeral range
    /// (49152–65535) includes a fixed 59358 — the listener then dies with
    /// "Address already in use" and every request is refused (CI run 51071469914,
    /// macOS P0/P1). Ask the kernel for a bindable port per dispatch (the same
    /// fixture the GGUF / continuation suites use), never reuse one inside this
    /// case, and retry the listener on a fresh port if the race is still lost.
    private func nextListenerPort() throws -> Int {
        for _ in 0..<128 {
            let candidate = Int(try GGUFRestFixture.freePort())
            if allocatedPorts.insert(candidate).inserted { return candidate }
        }
        XCTFail("could not allocate a unique loopback test port")
        return Int(try GGUFRestFixture.freePort())
    }

    private var isolationRoot: URL!
    private var modelPath: String!
    private var host: LOCALBAuthorizedE2E.Host!
    private var workRoot: URL!
    /// One new root id per case: the authoritative DB is shared in this class (same isolation DB),
    /// and rootID is its primary key. Hard-coding "work" makes later cases hit "registered root
    /// locator changed" — a fixture flaw, not product behavior.
    private var workRootID: String!

    private final class Stub: @unchecked Sendable {
        private let lock = NSLock()
        private var _generate = 0
        nonisolated(unsafe) var text = ""
        func bump() { lock.withLock { _generate += 1 } }
        var generate: Int { lock.withLock { _generate } }
    }

    private struct Outcome {
        let status: Int
        let body: [String: Any]
        let raw: Data
        let generate: Int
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

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VeriCarryConsumptionModelFree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"model_type":"consumption-http-model-free-stand-in"}"#.utf8)
            .write(to: dir.appendingPathComponent("tokenizer.adapter.json"))
        // Consumer identity is not a dummy: for a hub-unnamable directory, `ProducerIdentity` falls
        // back to the weight file digest. With no weight file it is `.absent`, so the request hits
        // hits `missing_field` first, never reaching the contract decision the case checks.
        try Data("weights:consumption-http-model-free-stand-in".utf8)
            .write(to: dir.appendingPathComponent("weights.safetensors"))
        modelPath = dir.path

        workRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("VeriCarryConsumptionRoot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        workRootID = "work-" + UUID().uuidString.lowercased()
        try Data("alpha beta gamma".utf8)
            .write(to: workRoot.appendingPathComponent("notes.md"))

        host = try LOCALBAuthorizedE2E.makeHost()
    }

    override func tearDown() {
        if let modelPath { try? FileManager.default.removeItem(atPath: modelPath) }
        if let workRoot { try? FileManager.default.removeItem(at: workRoot) }
        host = nil
        super.tearDown()
    }

    // MARK: - Staging a consumable settled result in the authoritative store

    @MainActor
    private func stageConsumableSource(
        value: String,
        query: String,
        rootID: String? = nil,
        declare: Bool = true
    ) throws -> String {
        let store = ExecutionStateGraphStore()
        let db = try XCTUnwrap(store.esis)
        let rootID = rootID ?? workRootID!
        let producer = ProducerIdentity.identity(fromPath: modelPath)
        _ = try db.settleWorkRootContents(rootID: rootID, rootURL: workRoot)

        let settled = try SettlementAuthority.authorize(
            generatedText: value,
            contractJSON: InformationLoop.chatResultContractJSON,
            verifiedBindings: [:])
        let stateID = "es-source-" + UUID().uuidString.lowercased()
        try db.recordExecutionState(
            id: stateID, parentID: nil, modelIdentity: producer.model,
            position: 1, continuationID: UUID().uuidString,
            anchor: settled.payloadDigest, lifecycle: "active", createdAt: Date())
        let settlementID = try db.recordNativeSettlement(settled, stateID: stateID)
        try db.recordIdentityBindings(settlementID: settlementID, identity: producer)
        // `declare: false` stages the half the declaration-entry test needs: a
        // perfectly valid settlement that consumption must still refuse, because
        // nobody has declared its reuse terms yet.
        guard declare else { return settlementID }
        _ = try db.declareSettlementReuseContract(
            settlementID: settlementID,
            contractID: SettlementConsumption.Contract.contractID,
            demandClass: SettlementConsumption.Contract.demandClass,
            contractVersion: SettlementConsumption.Contract.version,
            query: query,
            rootIDs: [rootID])
        return settlementID
    }

    private func consumptionBody(
        settlementID: String,
        query: String = "alpha facts",
        rootIDs: [String]? = nil,
        allowRecompute: Bool = false,
        contractID: String = SettlementConsumption.Contract.contractID,
        demandClass: String = SettlementConsumption.Contract.demandClass,
        version: String = SettlementConsumption.Contract.version,
        extract: String = SettlementConsumption.Contract.defaultExtractField,
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        let rootIDs = rootIDs ?? [workRootID!]
        var json: [String: Any] = [
            "model": "http-consumption-test",
            "input": "consume",
            "settlement_consumption": [
                "source_settlement_id": settlementID,
                "contract": [
                    "id": contractID,
                    "demand_class": demandClass,
                    "version": version,
                    "extract": extract,
                ],
                "query": query,
                "root_ids": rootIDs,
                "allow_recompute": allowRecompute,
            ],
        ]
        for (k, v) in extra { json[k] = v }
        return json
    }

    // MARK: - Server + one real authorized request

    @MainActor
    private func dispatch(
        body: [String: Any],
        emit text: String = "RESULT=generated",
        wireConsumption: Bool = true
    ) async throws -> Outcome {
        let stub = Stub()
        stub.text = text
        var consumption: SettlementConsumptionHandler?
        if wireConsumption {
            let inner = makeSettleConsumeHandler()
            consumption = { entry in
                try await inner(entry)
            }
        }
        func makeServer(_ port: Int) -> HTTPServer {
            HTTPServer(
                port: port,
                modelId: "http-consumption-test",
                generateHandler: { _, _, _, _, _, _, _, onChunk, _, _ in
                    stub.bump()
                    onChunk(stub.text)
                    return GenerationResult(text: stub.text, usage: nil, completion: .complete)
                },
                forkBranchHandler: { _, _, _, target in
                    SessionCacheMetadata(
                        storageKey: "t/\(target)", modelId: "http-consumption-test",
                        savedAt: Date(), history: [])
                },
                deleteBranchHandler: { _, _, _, _ in
                    BranchDeletionOutcome(
                        deletedBranch: "", hadLiveSession: false,
                        remainingLiveBranches: [])
                },
                listBranchesHandler: { _, _ in [] },
                checkHealthHandler: { true },
                settlementConsumption: consumption
            )
        }
        var started: (server: HTTPServer, port: Int)?
        var lastStartFailure = "never attempted"
        for _ in 0..<3 {
            let candidate = try nextListenerPort()
            let candidateServer = makeServer(candidate)
            candidateServer.configureLOCALBTransport(identity: host.identity)
            candidateServer.configureLOCALBRequestAuth(
                coordinator: host.coordinator,
                trustedCheckpoint: host.checkpointProvider)
            do {
                try await candidateServer.startAndWaitUntilReady(timeout: .seconds(10))
                started = (candidateServer, candidate)
                break
            } catch {
                lastStartFailure = "\(error)"
                candidateServer.stop()
            }
        }
        guard let (server, port) = started else {
            XCTFail("listener never started: \(lastStartFailure)")
            let data = Data()
            return Outcome(status: 0, body: [:], raw: data, generate: stub.generate)
        }
        defer { server.stop() }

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
            "authorized request never reached the server: \(String(describing: lastError))")
        let data = responseData ?? Data()
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return Outcome(status: sent.statusCode, body: json, raw: data, generate: stub.generate)
    }

    private func errorInfo(_ o: Outcome) -> [String: Any]? {
        o.body["error"] as? [String: Any]
    }

    private func outputText(_ o: Outcome) -> String? {
        guard let output = o.body["output"] as? [[String: Any]],
              let content = output.first?["content"] as? [[String: Any]]
        else { return nil }
        return content.first?["text"] as? String
    }

    // MARK: - 1) Explicit consumption: settled value, zero generation

    @MainActor
    func testExplicitConsumptionServesSettledValueWithZeroGeneration() async throws {
        let value = "CONSUMED-8801"
        let source = try stageConsumableSource(value: value, query: "alpha facts")
        let identity = ProducerIdentity.identity(fromPath: modelPath)

        let o = try await dispatch(
            body: consumptionBody(
                settlementID: source,
                extra: ["settlement_consumption": [
                    "source_settlement_id": source,
                    "contract": [
                        "id": SettlementConsumption.Contract.contractID,
                        "demand_class": SettlementConsumption.Contract.demandClass,
                        "version": SettlementConsumption.Contract.version,
                        "extract": SettlementConsumption.Contract.defaultExtractField,
                    ],
                    "query": "alpha facts",
                    "root_ids": [workRootID!],
                    "identity": [
                        "model_identity": identity.model,
                        "tokenizer_identity": identity.tokenizer,
                    ],
                ]]))

        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(o.generate, 0, "consumption must not call the model")
        XCTAssertEqual(outputText(o), value, "the served text is the settled value")

        let payload = try XCTUnwrap(o.body["settlement_consumption"] as? [String: Any])
        XCTAssertEqual(payload["outcome"] as? String, "consumed")
        XCTAssertEqual(payload["model_calls"] as? Int, 0)
        XCTAssertEqual(payload["source_settlement_id"] as? String, source)
        XCTAssertEqual(payload["derived_settlement"] as? Bool, true)
        XCTAssertEqual(o.body["store"] as? Bool, false,
                       "a consumed unit is not stored as generated response history")

        let consumerES = try XCTUnwrap(payload["consumer_es_state_id"] as? String)
        let consumerSettlement = try XCTUnwrap(payload["consumer_settlement_id"] as? String)
        XCTAssertNotEqual(consumerES, consumerSettlement)

        // The consumer settlement exists in the authoritative store, is marked
        // derived, names no engine (producer or consumer), and carries no KV
        // representation.
        let store = ExecutionStateGraphStore()
        let db = try XCTUnwrap(store.esis)
        let receipts = try db.readSettlementReceipts()
        XCTAssertTrue(receipts.contains { $0.id.uuidString == consumerSettlement && $0.stateID == consumerES })
        let rows = try db.settlementConsumptions(consumerStateID: consumerES)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.modelCalls, 0)
        XCTAssertEqual(rows.first?.sourceSettlementID, source)
        let bindings = try db.settlementBindings(settlementID: consumerSettlement)
        XCTAssertTrue(bindings.isEmpty)

        // Chainable: the derived settlement admits as a continuation anchor.
        let chained = try store.admitCont(stateID: consumerES, consumer: identity)
        XCTAssertEqual(chained.recoveredValue, value)
    }

    // MARK: - 2) Absent field: ordinary generation unchanged

    @MainActor
    func testAbsentFieldKeepsOrdinaryGeneration() async throws {
        let o = try await dispatch(body: [
            "model": "http-consumption-test",
            "input": "hello",
        ])
        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(o.generate, 1, "no opt-in means the ordinary path runs")
        XCTAssertNil(o.body["settlement_consumption"])
    }

    // MARK: - 3) Refusals never generate, never fall back

    @MainActor
    func testMalformedAndUnknownSourceAreRefusedWithoutGeneration() async throws {
        let malformed = try await dispatch(body: [
            "model": "http-consumption-test",
            "input": "consume",
            "settlement_consumption": ["query": "alpha facts"],
        ])
        XCTAssertEqual(malformed.status, 422, String(decoding: malformed.raw, as: UTF8.self))
        XCTAssertEqual(errorInfo(malformed)?["reason_code"] as? String, "invalid_entry")
        XCTAssertEqual(malformed.generate, 0)
        XCTAssertFalse(String(decoding: malformed.raw, as: UTF8.self).contains("CONSUMED-"))

        let unknown = try await dispatch(body: consumptionBody(settlementID: "no-such-settlement"))
        XCTAssertEqual(unknown.status, 422, String(decoding: unknown.raw, as: UTF8.self))
        // The ownership check runs before the contract lookup on purpose: an
        // unknown id must be refused the same way a foreign one is, so the
        // refusal cannot tell a caller whether a declaration exists
        // (SettlementConsumptionTests.testMissingTamperedOrInvalidSourceIsRefused).
        XCTAssertEqual(
            errorInfo(unknown)?["reason_code"] as? String, "source_ownership_mismatch")
        XCTAssertEqual(unknown.generate, 0)
    }

    @MainActor
    func testConsumptionConflictsAndMalformedSettleFlagRefuseBeforeGeneration() async throws {
        let source = try stageConsumableSource(
            value: "PREFLIGHT-8830", query: "alpha facts")
        let before = try ledger()

        var conflicting = consumptionBody(settlementID: source)
        conflicting["previous_es_state_id"] = "es-parent"
        conflicting["continuation_settle"] = true
        let conflict = try await dispatch(body: conflicting)
        XCTAssertEqual(conflict.status, 400, String(decoding: conflict.raw, as: UTF8.self))
        XCTAssertEqual(errorInfo(conflict)?["reason_code"] as? String, "request_operation_conflict")
        XCTAssertEqual(conflict.generate, 0)
        XCTAssertEqual(try ledger(), before,
                       "a conflicting request must not consume or create an ES/settlement")

        let malformed = try await dispatch(body: [
            "model": "http-consumption-test",
            "input": "continue",
            "previous_es_state_id": "es-parent",
            "continuation_settle": "true",
        ])
        XCTAssertEqual(malformed.status, 400, String(decoding: malformed.raw, as: UTF8.self))
        XCTAssertEqual(
            errorInfo(malformed)?["reason_code"] as? String,
            "invalid_continuation_settle")
        XCTAssertEqual(malformed.generate, 0,
                       "a mistyped opt-in must not degrade to ordinary generation")
        XCTAssertEqual(try ledger(), before)
    }

    /// An `identity` block is not a term of the consumption contract. It is not
    /// parsed and not compared: a settled IS value is reusable whatever engine
    /// the caller claims, so the request is served, not refused.
    @MainActor
    func testIdentityBlockInPayloadIsNotATerm() async throws {
        let source = try stageConsumableSource(value: "IDENTITY-8822", query: "alpha facts")
        var body = consumptionBody(settlementID: source)
        body["settlement_consumption"] = [
            "source_settlement_id": source,
            "contract": [
                "id": SettlementConsumption.Contract.contractID,
                "demand_class": SettlementConsumption.Contract.demandClass,
                "version": SettlementConsumption.Contract.version,
                "extract": SettlementConsumption.Contract.defaultExtractField,
            ],
            "query": "alpha facts",
            "root_ids": [workRootID!],
            "identity": [
                "model_identity": "not-this-model",
                "tokenizer_identity": "not-this-tokenizer",
            ],
        ]
        let o = try await dispatch(body: body)
        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        let served = try JSONSerialization.jsonObject(with: o.raw) as? [String: Any]
        let consumption = served?["settlement_consumption"] as? [String: Any]
        XCTAssertEqual(consumption?["outcome"] as? String, "consumed")
        XCTAssertEqual(o.generate, 0)
    }

    // MARK: - 3b) Native admission denials are business refusals (422)

    /// Row counts the refusal path must leave untouched. A refusal is a read-only
    /// verdict: no consumption row, no derived settlement, no consumer state.
    private struct Ledger: Equatable {
        let settlements: Int
        let states: Int
        let consumptions: Int
        let edges: Int
    }

    @MainActor
    private func ledger() throws -> Ledger {
        let db = try XCTUnwrap(ExecutionStateGraphStore().esis)
        return Ledger(
            settlements: try db.count("settlements"),
            states: try db.count("execution_states"),
            consumptions: try db.count("settlement_consumptions"),
            edges: try db.count("dependency_edges"))
    }

    @MainActor
    func testInvalidatedSourceIsConsumedWithRiskNotice() async throws {
        let value = "INVALIDATED-8877"
        let source = try stageConsumableSource(value: value, query: "alpha facts")
        let db = try XCTUnwrap(ExecutionStateGraphStore().esis)
        let invalidated = try db.invalidateSettlement(source)
        XCTAssertTrue(invalidated.contains(source), "the source itself must be invalid")
        XCTAssertEqual(try db.settlementValidity(source), "invalid")

        let before = try ledger()
        let o = try await dispatch(body: consumptionBody(settlementID: source))

        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(o.generate, 0, "consumption must not call the model")
        XCTAssertEqual(outputText(o), value, "the settled value is preserved")
        let payload = try XCTUnwrap(
            o.body["settlement_consumption"] as? [String: Any])
        XCTAssertEqual(payload["outcome"] as? String, "consumed")
        XCTAssertEqual(payload["model_calls"] as? Int, 0)
        XCTAssertEqual(payload["source_settlement_id"] as? String, source)
        let notices = try XCTUnwrap(
            payload["risk_notices"] as? [[String: Any]])
        XCTAssertTrue(
            notices.contains {
                $0["code"] as? String == SettlementRiskNotice.invalidated
                    && $0["settlement_id"] as? String == source
            },
            "an invalidated source is consumed with an invalidated notice, not refused")
        let after = try ledger()
        XCTAssertEqual(after.settlements, before.settlements + 1,
                       "consumption commits a derived settlement")
        XCTAssertEqual(after.states, before.states + 1,
                       "consumption commits a consumer state")
        XCTAssertEqual(after.consumptions, before.consumptions + 1,
                       "consumption commits one consumption row")
        XCTAssertEqual(after.edges, before.edges + 1,
                       "consumption records the dependency edge")
    }

    @MainActor
    func testUpstreamDependencyInvalidIsConsumedWithRiskNotice() async throws {
        let dependency = try stageConsumableSource(value: "DEPENDENCY-8888", query: "beta facts")
        let value = "DEPENDENT-8899"
        let source = try stageConsumableSource(value: value, query: "alpha facts")
        let db = try XCTUnwrap(ExecutionStateGraphStore().esis)

        // The dependency is invalidated BEFORE the edge is recorded, so the
        // source's own validity row stays "valid": admission has to report the
        // upstream closure finding, not the named source, in its notice.
        try db.invalidateSettlement(dependency)
        try db.addDependency(fromSettlement: source, toSettlement: dependency)
        XCTAssertEqual(try db.settlementValidity(source), "valid")
        XCTAssertTrue(
            try db.upstreamDependencyClosure(ofSettlement: source).contains(dependency),
            "the invalid dependency must be in the upstream closure")

        let before = try ledger()
        let o = try await dispatch(body: consumptionBody(settlementID: source))

        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(o.generate, 0, "consumption must not call the model")
        XCTAssertEqual(outputText(o), value, "the settled value is preserved")
        let payload = try XCTUnwrap(
            o.body["settlement_consumption"] as? [String: Any])
        XCTAssertEqual(payload["outcome"] as? String, "consumed")
        XCTAssertEqual(payload["model_calls"] as? Int, 0)
        XCTAssertEqual(payload["source_settlement_id"] as? String, source)
        let notices = try XCTUnwrap(
            payload["risk_notices"] as? [[String: Any]])
        XCTAssertTrue(
            notices.contains {
                $0["code"] as? String == SettlementRiskNotice.upstreamInvalidated
                    && $0["settlement_id"] as? String == dependency
            },
            "an invalid upstream dependency is consumed with an upstream notice")
        let after = try ledger()
        XCTAssertEqual(after.settlements, before.settlements + 1,
                       "consumption commits a derived settlement")
        XCTAssertEqual(after.states, before.states + 1,
                       "consumption commits a consumer state")
        XCTAssertEqual(after.consumptions, before.consumptions + 1,
                       "consumption commits one consumption row")
        XCTAssertEqual(after.edges, before.edges + 1,
                       "consumption records the dependency edge")
    }

    @MainActor
    func testChangedDemandRefusesWithoutExplicitRecompute() async throws {
        let source = try stageConsumableSource(value: "CHANGED-8833", query: "alpha facts")
        let o = try await dispatch(
            body: consumptionBody(settlementID: source, query: "beta facts"))
        XCTAssertEqual(o.status, 422, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(errorInfo(o)?["reason_code"] as? String, "canonical_input_mismatch")
        XCTAssertEqual(o.generate, 0, "an unpermitted mismatch is a refusal, not a fallback")
    }

    @MainActor
    func testExplicitRecomputeRunsGenerationAndReportsReason() async throws {
        let source = try stageConsumableSource(value: "RECOMPUTE-8844", query: "alpha facts")
        let o = try await dispatch(
            body: consumptionBody(
                settlementID: source, query: "beta facts", allowRecompute: true),
            emit: "FRESH-GENERATION")
        XCTAssertEqual(o.status, 200, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(o.generate, 1, "explicit recompute runs the normal generation path")
        XCTAssertEqual(outputText(o), "FRESH-GENERATION")
        let payload = try XCTUnwrap(o.body["settlement_consumption"] as? [String: Any])
        XCTAssertEqual(payload["outcome"] as? String, "recompute")
        XCTAssertFalse((payload["reason"] as? String ?? "").isEmpty,
                       "a recompute must name why reuse did not apply")
        XCTAssertNil(payload["consumption_id"])
    }

    // MARK: - 4) Streaming path refuses before any SSE head

    @MainActor
    func testStreamingConsumptionIsRefusedBeforeSse() async throws {
        let source = try stageConsumableSource(value: "STREAM-8855", query: "alpha facts")
        var body = consumptionBody(settlementID: source)
        body["stream"] = true
        let o = try await dispatch(body: body)
        XCTAssertEqual(o.status, 501, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(
            errorInfo(o)?["error_kind"] as? String,
            "SETTLEMENT_CONSUMPTION_UNSUPPORTED_ON_STREAM")
        XCTAssertEqual(o.generate, 0)
    }

    // MARK: - 5) Unwired authority fails closed

    @MainActor
    func testUnwiredConsumptionAuthorityRefuses() async throws {
        let source = try stageConsumableSource(value: "UNWIRED-8866", query: "alpha facts")
        let o = try await dispatch(
            body: consumptionBody(settlementID: source),
            wireConsumption: false)
        XCTAssertEqual(o.status, 503, String(decoding: o.raw, as: UTF8.self))
        XCTAssertEqual(
            errorInfo(o)?["error_kind"] as? String,
            "SETTLEMENT_CONSUMPTION_AUTHORITY_UNAVAILABLE")
        XCTAssertEqual(o.generate, 0)
    }
    // MARK: - 6) The product-side declaration entry (owner ruling 2026-11-16)

    /// Until this door existed, `declareSettlementReuseContract` had no product
    /// entrance: only tests, experiment rig CLIs and hand-written SQL could write
    /// the row consumption reads first, so zero-call consumption was unreachable
    /// end to end even with the consumption authority wired. This walks the real
    /// signed `/v1/responses` consumption path on both sides of ONE declaration
    /// made through `HTTPServer.declareReuseContract` — the single function the
    /// MCP tool and the HTTP route both call, so there is no second declaration
    /// authority. The HTTP route itself runs over real loopback HTTP in
    /// `InformationSpaceHostE2ETests`, and its permission is asserted in
    /// `HTTPServerLOCALBRoutePolicyTests`: declaring is an IS mutation
    /// (P-SRS-WRITE), which is host-exclusive — a paired read client must not be
    /// able to sign it, so this test does not try to.
    @MainActor
    func testProductDeclarationEntryMakesConsumptionReachable() async throws {
        let value = "DECLARED-8877"
        let source = try stageConsumableSource(
            value: value, query: "alpha facts", declare: false)
        let identity = ProducerIdentity.identity(fromPath: modelPath)
        let body = consumptionBody(
            settlementID: source,
            extra: ["settlement_consumption": [
                "source_settlement_id": source,
                "contract": [
                    "id": SettlementConsumption.Contract.contractID,
                    "demand_class": SettlementConsumption.Contract.demandClass,
                    "version": SettlementConsumption.Contract.version,
                    "extract": SettlementConsumption.Contract.defaultExtractField,
                ],
                "query": "alpha facts",
                "root_ids": [workRootID!],
                "identity": [
                    "model_identity": identity.model,
                    "tokenizer_identity": identity.tokenizer,
                ],
            ]])

        // Undeclared: typed refusal, zero generation, no silent fallback.
        let before = try await dispatch(body: body)
        XCTAssertEqual(
            before.status, 422, String(decoding: before.raw, as: UTF8.self))
        XCTAssertEqual(
            errorInfo(before)?["reason_code"] as? String, "contract_undeclared")
        XCTAssertEqual(before.generate, 0)

        // One declaration, through the product door, from TERMS (not a library
        // call): this is exactly what both entrances hand to the same function.
        let store = ExecutionStateGraphStore()
        let db = try XCTUnwrap(store.esis)
        let declared = HTTPServer.reuseContractReply(
            try HTTPServer.declareReuseContract(db, from: [
                "settlement_id": source,
                "contract_id": SettlementConsumption.Contract.contractID,
                "demand_class": SettlementConsumption.Contract.demandClass,
                "contract_version": SettlementConsumption.Contract.version,
                "query": "alpha facts",
                "root_ids": [workRootID!],
            ]))
        XCTAssertEqual(declared["settlement_id"] as? String, source)
        XCTAssertFalse(
            (declared["canonical_digest"] as? String ?? "").isEmpty)

        // The identical request is now served from the settled value.
        let after = try await dispatch(body: body)
        XCTAssertEqual(
            after.status, 200, String(decoding: after.raw, as: UTF8.self))
        XCTAssertEqual(after.generate, 0, "consumption must not call the model")
        XCTAssertEqual(outputText(after), value, "the served text is the settled value")
        let payload = try XCTUnwrap(
            after.body["settlement_consumption"] as? [String: Any])
        XCTAssertEqual(payload["outcome"] as? String, "consumed")
        XCTAssertEqual(payload["model_calls"] as? Int, 0)
        XCTAssertEqual(payload["source_settlement_id"] as? String, source)

        // A second declaration with DIFFERENT terms is refused and leaves the
        // terms the consumption above relied on alone.
        XCTAssertThrowsError(
            try HTTPServer.declareReuseContract(db, from: [
                "settlement_id": source,
                "contract_id": SettlementConsumption.Contract.contractID,
                "demand_class": SettlementConsumption.Contract.demandClass,
                "contract_version": "v2-other-terms",
                "query": "alpha facts",
                "root_ids": [workRootID!],
            ]))
        let row = try XCTUnwrap(
            try db.settlementReuseContract(settlementID: source))
        XCTAssertEqual(
            row.contractVersion, SettlementConsumption.Contract.version,
            "a refused re-declaration does not rewrite committed terms")
    }
}


/// Parser-only coverage: no runtime roots, server, or model are required.
final class SettlementConsumptionEntryParsingTests: XCTestCase {
    private func payload(allowRecompute: Any) -> [String: Any] {
        [
            "source_settlement_id": "source-1",
            "contract": [
                "id": SettlementConsumption.Contract.contractID,
                "demand_class": SettlementConsumption.Contract.demandClass,
                "version": SettlementConsumption.Contract.version,
                "extract": SettlementConsumption.Contract.defaultExtractField,
            ],
            "query": "repeat question",
            "root_ids": [],
            "allow_recompute": allowRecompute,
        ]
    }

    func testAllowRecomputeRequiresJSONBooleanNotNumericNSNumber() throws {
        XCTAssertTrue(try SettlementConsumptionEntry.parse(
            payload(allowRecompute: true)).allowRecompute)
        XCTAssertFalse(try SettlementConsumptionEntry.parse(
            payload(allowRecompute: false)).allowRecompute)

        for numeric in [NSNumber(value: 1), NSNumber(value: 0),
                        NSNumber(value: 1.0), NSNumber(value: 0.0)] {
            XCTAssertThrowsError(
                try SettlementConsumptionEntry.parse(payload(allowRecompute: numeric)),
                "numeric value \(numeric) must not opt in to recomputation")
        }
        XCTAssertThrowsError(
            try SettlementConsumptionEntry.parse(payload(allowRecompute: "true")))
    }
}
