import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Stage B matrix: a settled result is consumed into a NEW execution state with
/// zero model calls, or it is refused. Every case runs on a real SQLite store so
/// the transactional boundary, provenance rows and directory isolation are
/// exercised rather than simulated.
final class SettlementConsumptionTests: XCTestCase {

    private let identity = SettlementIdentityBinding.Identity(
        model: "model-a", tokenizer: "tokenizer-a")
    private let otherIdentity = SettlementIdentityBinding.Identity(
        model: "model-b", tokenizer: "tokenizer-b")

    private struct Fixture {
        let directory: URL
        let dbURL: URL
        let rootURL: URL
        let db: ESISDatabase
    }

    private func makeFixture(_ name: String, files: [String: String] = ["notes.md": "alpha beta gamma"]) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-consumption-\(UUID().uuidString)-\(name)")
        let rootURL = directory.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        for (path, content) in files {
            try Data(content.utf8).write(to: rootURL.appendingPathComponent(path))
        }
        let dbURL = directory.appendingPathComponent("esis.sqlite3")
        let db = try ESISDatabase(url: dbURL)
        try db.runMigrations()
        try db.settleWorkRootContents(rootID: "work", rootURL: rootURL)
        return Fixture(directory: directory, dbURL: dbURL, rootURL: rootURL, db: db)
    }

    private func cleanup(_ fixture: Fixture) {
        fixture.db.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    /// A model-produced settlement that declares the exact-repeat reuse contract
    /// for `query` over the current root contents.
    @discardableResult
    private func makeSource(
        _ fixture: Fixture,
        value: String = "alpha beta gamma",
        query: String = "alpha facts",
        linkFile: Bool = false,
        bindIdentity: Bool = true,
        stateID: String = UUID().uuidString
    ) throws -> String {
        let now = Date()
        try fixture.db.recordExecutionState(
            id: stateID, parentID: nil, modelIdentity: identity.model,
            position: 0, continuationID: UUID().uuidString,
            anchor: "source-anchor", lifecycle: "active", createdAt: now)
        let settled = try SettlementAuthority.authorize(
            generatedText: value,
            contractJSON: InformationLoop.chatResultContractJSON,
            verifiedBindings: [:], settledAt: now)
        let settlementID: String
        if bindIdentity {
            settlementID = try fixture.db.recordNativeSettleWithID(
                settled, stateID: stateID, identity: identity).uuidString
        } else {
            settlementID = try fixture.db.recordNativeSettlement(
                settled, stateID: stateID)
        }
        if linkFile {
            try fixture.db.linkSettlementToExternalFile(
                settlementID: settlementID, binding: "content",
                rootID: "work", relativePath: "notes.md")
        }
        try fixture.db.declareSettlementReuseContract(
            settlementID: settlementID,
            contractID: SettlementConsumption.Contract.contractID,
            demandClass: SettlementConsumption.Contract.demandClass,
            contractVersion: SettlementConsumption.Contract.version,
            query: query,
            rootIDs: ["work"],
            extractField: SettlementConsumption.Contract.defaultExtractField)
        return settlementID
    }

    private func request(
        source: String,
        consumer: String = UUID().uuidString,
        query: String = "alpha facts",
        roots: [String] = ["work"],
        contractVersion: String = SettlementConsumption.Contract.version,
        contractID: String = SettlementConsumption.Contract.contractID,
        demandClass: String = SettlementConsumption.Contract.demandClass,
        allowRecompute: Bool = false,
        identity: SettlementIdentityBinding.Identity? = nil,
        currentDemandID: String? = nil
    ) -> SettlementConsumption.Request {
        return .init(
            sourceSettlementID: source,
            consumerStateID: consumer,
            currentDemandID: currentDemandID,
            contractID: contractID,
            demandClass: demandClass,
            contractVersion: contractVersion,
            query: query,
            rootIDs: roots,
            allowRecompute: allowRecompute)
    }

    private func rawExec(_ url: URL, _ sql: String) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            sqlite3_close(handle)
            throw ESISDatabase.DatabaseError.cannotOpen(url.path)
        }
        defer { sqlite3_close(handle) }
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
            let detail = message.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(message)
            throw ESISDatabase.DatabaseError.sql(detail)
        }
    }

    /// Attempt a write from a separate connection with no busy wait. While the
    /// consumption transaction holds `BEGIN IMMEDIATE`, this must fail BUSY.
    private func attemptImmediateWrite(_ url: URL, _ sql: String) -> Int32 {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK
        else { sqlite3_close(handle); return -1 }
        defer { sqlite3_close(handle) }
        sqlite3_exec(handle, "PRAGMA busy_timeout=0;", nil, nil, nil)
        return sqlite3_exec(handle, sql, nil, nil, nil)
    }

    private func consumed(_ outcome: SettlementConsumption.Outcome) throws -> SettlementConsumption.Consumed {
        guard case .consumed(let value) = outcome else {
            XCTFail("expected a consumption, got \(outcome)")
            throw SettlementConsumption.Refusal.missingField("outcome")
        }
        return value
    }

    // MARK: - 1. exact match, zero model calls

    func testExactMatchConsumesWithZeroModelCalls() throws {
        let fixture = try makeFixture("match")
        defer { cleanup(fixture) }
        let source = try makeSource(fixture)

        let consumer = "consumer-1"
        let result = try consumed(SettlementConsumption.consume(
            db: fixture.db, request: request(source: source, consumer: consumer)))

        XCTAssertFalse(result.reusedExisting)
        XCTAssertEqual(result.modelCalls, 0)
        XCTAssertEqual(result.sourceSettlementID, source)

        // The consumer ES carries the consumed value as its next input.
        let row = try XCTUnwrap(
            fixture.db.settlementAdmissionRow(settlementID: result.consumerSettlementID))
        XCTAssertEqual(row.stateID, consumer)
        XCTAssertEqual(row.validationStatus, "DERIVED_CONSUMPTION")
        XCTAssertEqual(row.validity, "valid")

        let receipt = try XCTUnwrap(
            fixture.db.settlementReceipt(result.consumerSettlementID))
        XCTAssertEqual(receipt.validationStatus, "DERIVED_CONSUMPTION")
        // A consumed unit names no engine: IS records the value, not the model
        // that read it back.
        XCTAssertTrue(receipt.bindings.isEmpty)
        XCTAssertNil(receipt.bindings[SettlementIdentityBinding.modelKey])
        XCTAssertNil(receipt.bindings[KVBindingKey.poolKey])
        XCTAssertNil(receipt.bindings[KVBindingKey.fingerprintKey])

        // Consumption is data, not log text.
        let stored = try XCTUnwrap(fixture.db.settlementConsumption(
            sourceSettlementID: source, consumerStateID: consumer,
            demandID: result.demandID))
        XCTAssertEqual(stored.modelCalls, 0)
        XCTAssertEqual(stored.consumerSettlementID, result.consumerSettlementID)
        XCTAssertEqual(try fixture.db.count("settlement_consumptions"), 1)

        // Dependency edge: the derived row's upstream closure contains the source.
        XCTAssertTrue(try fixture.db
            .upstreamDependencyClosure(ofSettlement: result.consumerSettlementID)
            .contains(source))
        XCTAssertEqual(try fixture.db.count("information_advancements"), 1)

        // Derived rows are valid but are excluded from model-output statistics.
        XCTAssertEqual(try fixture.db.validSettlementCount(), 1)
        XCTAssertEqual(try fixture.db.count("settlements"), 2)
    }

    // MARK: - 2. idempotent repeat

    /// R-39: the demand handle is lineage, not a gate. A handle that names no
    /// resolved demand is recorded and never refuses the consume.
    func testUnknownCurrentDemandHandleDoesNotRefuseConsumption() throws {
        let fixture = try makeFixture("unknown-demand")
        defer { cleanup(fixture) }
        let source = try makeSource(fixture)

        let result = try consumed(SettlementConsumption.consume(
            db: fixture.db,
            request: request(
                source: source, consumer: "consumer-unknown-demand",
                currentDemandID: "not-a-resolved-demand")))

        XCTAssertEqual(result.modelCalls, 0)
        XCTAssertEqual(result.sourceSettlementID, source)
    }

    func testRepeatedConsumptionIsIdempotent() throws {
        let fixture = try makeFixture("idempotent")
        defer { cleanup(fixture) }
        let source = try makeSource(fixture)
        let consumer = "consumer-repeat"
        let req = request(source: source, consumer: consumer)

        let first = try consumed(SettlementConsumption.consume(db: fixture.db, request: req))
        let second = try consumed(SettlementConsumption.consume(db: fixture.db, request: req))

        XCTAssertEqual(first.consumptionID, second.consumptionID)
        XCTAssertEqual(first.consumerSettlementID, second.consumerSettlementID)
        XCTAssertFalse(first.reusedExisting)
        XCTAssertTrue(second.reusedExisting)
        XCTAssertEqual(try fixture.db.count("settlement_consumptions"), 1)
        XCTAssertEqual(try fixture.db.count("settlements"), 2)
        XCTAssertEqual(try fixture.db.count("execution_states"), 2)
    }

    // MARK: - 3. query / roots / content change

    func testChangedQueryOrRootsOrContentDoesNotReuse() throws {
        let fixture = try makeFixture("changed")
        defer { cleanup(fixture) }
        let source = try makeSource(fixture)

        // Query change: the canonical basis changes with it.
        XCTAssertThrowsError(try SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: source, query: "different question")))
        // Explicit recompute is allowed to proceed without writing a consumption.
        let queryOutcome = try SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: source, query: "different question", allowRecompute: true))
        guard case .recompute = queryOutcome else {
            return XCTFail("expected recompute for changed query, got \(queryOutcome)")
        }

        // An extra (empty) root is a different demand even though it carries no files.
        XCTAssertThrowsError(try SettlementConsumption.consume(
            db: fixture.db, request: request(source: source, roots: ["work", "other"])))

        // Content change: same query and root, different real digest.
        try Data("alpha beta gamma delta".utf8)
            .write(to: fixture.rootURL.appendingPathComponent("notes.md"))
        try fixture.db.settleWorkRootContents(rootID: "work", rootURL: fixture.rootURL)
        XCTAssertThrowsError(try SettlementConsumption.consume(
            db: fixture.db, request: request(source: source)))
        let contentOutcome = try SettlementConsumption.consume(
            db: fixture.db, request: request(source: source, allowRecompute: true))
        guard case .recompute = contentOutcome else {
            return XCTFail("expected recompute for changed content, got \(contentOutcome)")
        }

        XCTAssertEqual(try fixture.db.count("settlement_consumptions"), 0)
        XCTAssertEqual(try fixture.db.count("execution_states"), 1)
    }

    func testMalformedStoredReuseRootScopeFailsClosed() throws {
        let fixture = try makeFixture("malformed-reuse-root-scope")
        defer { cleanup(fixture) }
        let source = try makeSource(fixture)

        try rawExec(
            fixture.dbURL,
            "UPDATE settlement_reuse_contracts SET root_ids_json='not-json' WHERE settlement_id='\(source)';")

        XCTAssertThrowsError(
            try fixture.db.settlementReuseContract(settlementID: source),
            "malformed root scope must not be treated as an empty-root declaration")
        XCTAssertThrowsError(
            try SettlementConsumption.consume(
                db: fixture.db, request: request(source: source)),
            "a corrupt reuse declaration must not admit consumption")
        XCTAssertEqual(try fixture.db.count("settlement_consumptions"), 0)
    }

    // MARK: - 4. missing / tampered / invalid source

    func testUnknownSourceIsRefusedAndTamperedSourceIsConsumedWithRisk() throws {
        let fixture = try makeFixture("refuse-source")
        defer { cleanup(fixture) }

        // Ownership is checked before contract lookup so unknown/foreign
        // settlement identifiers do not reveal whether a declaration exists.
        let unknown = UUID().uuidString
        XCTAssertThrowsError(try SettlementConsumption.consume(
            db: fixture.db, request: request(source: unknown))) { error in
            XCTAssertEqual(
                error as? SettlementConsumption.Refusal,
                .sourceOwnershipMismatch(unknown))
        }
        XCTAssertThrowsError(try fixture.db.declareSettlementReuseContract(
            settlementID: unknown,
            contractID: SettlementConsumption.Contract.contractID,
            demandClass: SettlementConsumption.Contract.demandClass,
            contractVersion: SettlementConsumption.Contract.version,
            query: "alpha facts", rootIDs: ["work"]))

        // Tampered recorded digest: the payload is still served, with a notice
        // (R-42 — revised data is readable, not missing).
        let tampered = try makeSource(fixture)
        try rawExec(fixture.dbURL,
            "UPDATE settlements SET payload_digest='deadbeef' WHERE settlement_id='\(tampered)';")
        let tamperedOutcome = try SettlementConsumption.consume(
            db: fixture.db, request: request(source: tampered))
        guard case .consumed(let consumed) = tamperedOutcome else {
            return XCTFail("expected consumption, got \(tamperedOutcome)")
        }
        XCTAssertEqual(consumed.value, "alpha beta gamma")
        XCTAssertTrue(
            consumed.riskNotices.contains {
                $0.code == SettlementRiskNotice.payloadDigestMismatch
                    && $0.settlementID == tampered
            })

        XCTAssertEqual(try fixture.db.count("settlement_consumptions"), 1)
    }

    /// R-37: an invalidated source is consumed with a risk notice.
    func testInvalidatedSourceIsConsumedWithRiskByDefault() throws {
        let fixture = try makeFixture("default-accept")
        defer { cleanup(fixture) }
        let invalidated = try makeSource(fixture)
        _ = try fixture.db.invalidateSettlement(invalidated)

        let outcome = try SettlementConsumption.consume(
            db: fixture.db,
            request: .init(
                sourceSettlementID: invalidated,
                consumerStateID: UUID().uuidString,
                query: "alpha facts", rootIDs: ["work"]))
        guard case .consumed(let consumed) = outcome else {
            return XCTFail("expected consumption, got \(outcome)")
        }
        XCTAssertEqual(consumed.value, "alpha beta gamma")
        XCTAssertEqual(consumed.riskNotices.first?.code, SettlementRiskNotice.invalidated)
        XCTAssertEqual(consumed.riskNotices.first?.settlementID, invalidated)
    }

    // MARK: - 5. invalid upstream dependency

    func testInvalidOrMissingUpstreamDependencyIsConsumedWithRisk() throws {
        let fixture = try makeFixture("refuse-dependency")
        defer { cleanup(fixture) }
        let upstream = try makeSource(fixture)
        let downstream = try makeSource(fixture)
        try fixture.db.addDependency(
            fromSettlement: downstream, toSettlement: upstream, kind: "depends")

        // Invalidate the dependency WITHOUT cascading, so the downstream row is
        // still locally valid: only the closure re-check can catch this.
        try rawExec(fixture.dbURL,
            "INSERT INTO settlement_validity_events(settlement_id, validity, cause, recorded_at) VALUES('\(upstream)','invalid','test',datetime('now'));")
        XCTAssertEqual(try fixture.db.settlementValidity(downstream), "valid")

        let staleOutcome = try SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: downstream, consumer: UUID().uuidString))
        guard case .consumed(let stale) = staleOutcome else {
            return XCTFail("expected consumption, got \(staleOutcome)")
        }
        XCTAssertTrue(
            stale.riskNotices.contains {
                $0.code == SettlementRiskNotice.upstreamInvalidated && $0.settlementID == upstream
            })

        // A dependency edge to a settlement that does not exist is a risk too.
        let orphan = try makeSource(fixture)
        let missing = UUID().uuidString
        try fixture.db.addDependency(
            fromSettlement: orphan, toSettlement: missing, kind: "depends")
        let orphanOutcome = try SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: orphan, consumer: UUID().uuidString))
        guard case .consumed(let orphanConsumed) = orphanOutcome else {
            return XCTFail("expected consumption, got \(orphanOutcome)")
        }
        XCTAssertTrue(
            orphanConsumed.riskNotices.contains {
                $0.code == SettlementRiskNotice.upstreamMissing && $0.settlementID == missing
            })
    }

    // MARK: - 6. no engine is named / contract mismatch

    func testCrossModelConsumptionIsAllowed() throws {
        let fixture = try makeFixture("identity-contract")
        defer { cleanup(fixture) }
        let source = try makeSource(fixture)

        // Consumption names no engine at all, so a different model on the other
        // side of the same settled value changes nothing.
        let crossModel = try consumed(SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: source, identity: otherIdentity)))
        XCTAssertEqual(crossModel.value, "alpha beta gamma")
        let childBindings = try fixture.db.settlementBindings(
            settlementID: crossModel.consumerSettlementID)
        XCTAssertTrue(childBindings.isEmpty)

        // Unsupported contract version is a refusal, not a recompute.
        XCTAssertThrowsError(try SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: source, contractVersion: "v99"))) { error in
            XCTAssertEqual(
                error as? SettlementConsumption.Refusal,
                .contractMismatch(
                    field: "contract_version", expected: "v1", actual: "v99"))
        }

        // A demand class outside the contract is refused unless recompute is allowed.
        XCTAssertThrowsError(try SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: source, demandClass: "similar-text"))) { error in
            XCTAssertEqual(
                error as? SettlementConsumption.Refusal,
                .contractNotCovered(demandClass: "similar-text", allowed: "exact-repeat"))
        }
        let recompute = try SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: source, demandClass: "similar-text", allowRecompute: true))
        guard case .recompute = recompute else {
            return XCTFail("expected recompute for uncovered demand class")
        }

        // Missing typed field.
        XCTAssertThrowsError(try SettlementConsumption.consume(
            db: fixture.db, request: request(source: source, query: "  "))) { error in
            XCTAssertEqual(
                error as? SettlementConsumption.Refusal,
                .missingField("query"))
        }

        XCTAssertEqual(try fixture.db.count("settlement_consumptions"), 1)
    }

    func testSettlementWithoutProducerIdentityCanDeclareAndBeConsumed() throws {
        let fixture = try makeFixture("identity-absent")
        defer { cleanup(fixture) }
        let source = try makeSource(
            fixture, bindIdentity: false, stateID: "no-producer-identity")
        let result = try consumed(SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: source, identity: otherIdentity)))
        XCTAssertEqual(result.value, "alpha beta gamma")
        XCTAssertEqual(try fixture.db.count("settlement_consumptions"), 1)
    }

    // MARK: - 7. race: invalidation cannot interleave; failure rolls back

    func testInvalidationCannotInterleaveAndRollbackLeavesNoRows() throws {
        let fixture = try makeFixture("race")
        defer { cleanup(fixture) }
        let source = try makeSource(fixture)

        var writeRC: Int32 = -1
        let consumer = "consumer-race"
        let result = try consumed(SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: source, consumer: consumer),
            afterAdmission: {
                // The consumption transaction already holds BEGIN IMMEDIATE. An
                // external invalidator must not be able to land between the
                // re-admission and the commit.
                writeRC = self.attemptImmediateWrite(
                    fixture.dbURL,
                    "INSERT INTO settlement_validity_events(settlement_id, validity, cause, recorded_at) VALUES('\(source)','invalid','test',datetime('now'));")
            }))

        XCTAssertEqual(writeRC, SQLITE_BUSY)
        XCTAssertEqual(try fixture.db.settlementValidity(source), "valid")
        XCTAssertEqual(result.modelCalls, 0)
        XCTAssertEqual(try fixture.db.count("settlement_consumptions"), 1)

        // After commit the same external write succeeds — the lock, not a
        // permission rule, is what blocked it above.
        try rawExec(fixture.dbURL,
            "INSERT INTO settlement_validity_events(settlement_id, validity, cause, recorded_at) VALUES('\(source)','invalid','test',datetime('now'));")
        XCTAssertEqual(try fixture.db.settlementValidity(source), "invalid")

        // A failure after admission rolls back every write.
        let secondSource = try makeSource(fixture)
        let failingConsumer = "consumer-rollback"
        struct InjectedFailure: Error {}
        XCTAssertThrowsError(try SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: secondSource, consumer: failingConsumer),
            afterAdmission: { throw InjectedFailure() }))
        XCTAssertEqual(try fixture.db.count("settlement_consumptions"), 1)
        XCTAssertNil(try fixture.db.latestSettlementID(forStateID: failingConsumer))
        XCTAssertEqual(
            try fixture.db.count("execution_states")
                - (try fixture.db.readGraph().states.count), 0)
    }

    // MARK: - 8. two directories stay isolated and create no KV files

    func testTwoDirectoriesStayIsolatedAndCreateNoKVFiles() throws {
        let first = try makeFixture("dir-a")
        let second = try makeFixture("dir-b")
        defer { cleanup(first); cleanup(second) }

        let filesBefore = directoryFiles(first.directory)
            .union(directoryFiles(second.directory))

        let sourceA = try makeSource(first)
        let sourceB = try makeSource(second)
        let consumerA = "consumer-a"
        let consumerB = "consumer-b"
        let resultA = try consumed(SettlementConsumption.consume(
            db: first.db, request: request(source: sourceA, consumer: consumerA)))
        let resultB = try consumed(SettlementConsumption.consume(
            db: second.db, request: request(source: sourceB, consumer: consumerB)))

        XCTAssertNotEqual(resultA.consumptionID, resultB.consumptionID)
        XCTAssertEqual(try first.db.count("settlement_consumptions"), 1)
        XCTAssertEqual(try second.db.count("settlement_consumptions"), 1)
        XCTAssertEqual(try first.db.settlementConsumptions(consumerStateID: consumerB).count, 0)
        XCTAssertEqual(try second.db.settlementConsumptions(consumerStateID: consumerA).count, 0)
        XCTAssertNil(try first.db.latestSettlementID(forStateID: consumerB))
        XCTAssertNil(try second.db.latestSettlementID(forStateID: consumerA))
        XCTAssertEqual(try first.db.upstreamDependencyClosure(
            ofSettlement: resultA.consumerSettlementID), [sourceA])
        XCTAssertEqual(try second.db.upstreamDependencyClosure(
            ofSettlement: resultB.consumerSettlementID), [sourceB])

        // Consumption writes rows only: neither directory gained a file.
        let filesAfter = directoryFiles(first.directory)
            .union(directoryFiles(second.directory))
        XCTAssertEqual(filesAfter, filesBefore)
        XCTAssertFalse(filesAfter.contains { $0.hasSuffix(".safetensors") })
    }

    private func directoryFiles(_ directory: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(
            atPath: directory.path)) ?? []
        return Set(names.filter {
            !$0.hasSuffix(".sqlite3") && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm")
        })
    }

    // MARK: - 9. file-driven demand uses the real content digest

    func testFileDrivenDemandUsesRealContentDigest() throws {
        let fixture = try makeFixture("digest")
        defer { cleanup(fixture) }
        let content = "alpha beta gamma"
        let expected = "alpha facts|work/notes.md="
            + NativeSHA256.hexDigest(Data(content.utf8))
        let expectedDigest = NativeSHA256.hexDigest(Data(expected.utf8))

        let canonical = try fixture.db.canonicalDemandInput(
            query: "alpha facts", rootIDs: ["work"])
        XCTAssertEqual(canonical.canonical, expected)
        XCTAssertEqual(canonical.digest, expectedDigest)
        XCTAssertNotEqual(
            canonical.digest,
            NativeSHA256.hexDigest(Data("alpha facts".utf8)))

        let source = try makeSource(fixture)
        _ = try consumed(SettlementConsumption.consume(
            db: fixture.db, request: request(source: source)))

        // Same path and query, different bytes: a path-only or fixed-id key
        // would still match; the real content digest does not.
        try Data("alpha beta gamma epsilon".utf8)
            .write(to: fixture.rootURL.appendingPathComponent("notes.md"))
        try fixture.db.settleWorkRootContents(rootID: "work", rootURL: fixture.rootURL)
        let changed = try fixture.db.canonicalDemandInput(
            query: "alpha facts", rootIDs: ["work"])
        XCTAssertNotEqual(changed.digest, expectedDigest)

        XCTAssertThrowsError(try SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: source, consumer: "consumer-changed"))) { error in
            XCTAssertEqual(
                error as? SettlementConsumption.Refusal,
                .canonicalInputMismatch(
                    expected: expectedDigest, actual: changed.digest))
        }
    }

    // MARK: - 10. derived rows are chainable, not generation

    func testDerivedSettlementIsChainableWithoutMasqueradingAsGeneration() throws {
        let fixture = try makeFixture("chain")
        defer { cleanup(fixture) }
        let source = try makeSource(fixture)

        let first = try consumed(SettlementConsumption.consume(
            db: fixture.db, request: request(source: source, consumer: "consumer-2")))
        // Chain: the derived row itself declares exact-repeat for the same basis.
        try fixture.db.declareSettlementReuseContract(
            settlementID: first.consumerSettlementID,
            contractID: SettlementConsumption.Contract.contractID,
            demandClass: SettlementConsumption.Contract.demandClass,
            contractVersion: SettlementConsumption.Contract.version,
            query: "alpha facts",
            rootIDs: ["work"])
        let second = try consumed(SettlementConsumption.consume(
            db: fixture.db,
            request: request(source: first.consumerSettlementID, consumer: "consumer-3")))

        XCTAssertEqual(second.modelCalls, 0)
        let derived = try XCTUnwrap(
            fixture.db.settlementReceipt(second.consumerSettlementID))
        XCTAssertEqual(derived.validationStatus, "DERIVED_CONSUMPTION")
        XCTAssertFalse(derived.bindings.keys.contains(SettlementIdentityBinding.modelKey))
        XCTAssertTrue(derived.bindings.isEmpty)

        // One model generation, two consumptions.
        XCTAssertEqual(try fixture.db.validSettlementCount(), 1)
        XCTAssertEqual(try fixture.db.count("settlement_consumptions"), 2)

        // The derived summaries keep their provenance chain.
        let summaries = try fixture.db.citableSettlementSummaries(sessionID: nil)
        let firstSummary = try XCTUnwrap(
            summaries.first { $0.settlementID == first.consumerSettlementID })
        XCTAssertEqual(firstSummary.derivationType, "DERIVED_CONSUMPTION")
        XCTAssertEqual(firstSummary.sourceSettlementID, source)
        let secondSummary = try XCTUnwrap(
            summaries.first { $0.settlementID == second.consumerSettlementID })
        XCTAssertEqual(secondSummary.sourceSettlementID, first.consumerSettlementID)

        // A derived summary is still citable, but marked derived in the context
        // a later turn would see.
        let loop = InformationLoop(database: fixture.db)
        let resolution = try loop.resolve(.init(query: "alpha facts"))
        let derivedItems = resolution.hits.filter { $0.derivationType == "DERIVED_CONSUMPTION" }
        XCTAssertFalse(derivedItems.isEmpty)
        XCTAssertTrue(derivedItems.allSatisfy { $0.sourceSettlementID != nil })
        XCTAssertTrue(loop.contextBlock(resolution).contains("[derived:settlement:"))
    }

    // MARK: - 11. dependency reads: ordered, character-exact, bounded

    /// The upstream closure feeds risk recomputation and invalidation, so its
    /// order may not depend on the query plan: sorted ascending by settlement id.
    func testUpstreamClosureAndInvalidationReturnSortedIDs() throws {
        let fixture = try makeFixture("closure-order")
        defer { cleanup(fixture) }
        let a = try makeSource(fixture, value: "alpha one", stateID: "A")
        let b = try makeSource(fixture, value: "alpha two", stateID: "B")
        let c = try makeSource(fixture, value: "alpha three", stateID: "C")
        let consumer = try makeSource(fixture, value: "alpha four", stateID: "D")
        for upstream in [c, a, b] {
            try fixture.db.addDependency(
                fromSettlement: consumer, toSettlement: upstream)
        }

        let closure = try fixture.db.upstreamDependencyClosure(ofSettlement: consumer)
        XCTAssertEqual(closure, [a, b, c].sorted())
        XCTAssertEqual(
            try fixture.db.upstreamDependencyClosure(ofSettlement: consumer), closure,
            "the same graph must read back in the same order")

        let invalidated = try fixture.db.invalidateSettlement(c)
        XCTAssertEqual(invalidated, invalidated.sorted())
        XCTAssertTrue(invalidated.contains(consumer))
    }

    /// SQLite's substr/length count characters, never UTF-8 bytes. A multi-byte
    /// settlement id must find its own dependency rows, and an id that merely
    /// shares leading characters must not be pulled in.
    func testDependencyPrefixMatchesNonASCIISettlementIDsByCharacter() throws {
        let fixture = try makeFixture("non-ascii-deps")
        defer { cleanup(fixture) }
        let address = try fixture.db.ensureObject(Data("ledger value".utf8))
        let target = "结算-1"  // 4 characters, 8 UTF-8 bytes
        try fixture.db.transaction {
            _ = try fixture.db.appendDependencyTx(
                dependencyID: "settlement:\(target) -> notes.md",
                contentAddress: address, reason: "declared")
            _ = try fixture.db.appendDependencyTx(
                dependencyID: "settlement:\(target) -> 附件.md",
                contentAddress: address, reason: "declared")
            _ = try fixture.db.appendDependencyTx(
                dependencyID: "settlement:结算-10 -> notes.md",
                contentAddress: address, reason: "declared")
        }

        let rows = try fixture.db.settlementDependencies(settlementID: target)
        XCTAssertEqual(
            rows.map(\.dependencyID),
            ["settlement:结算-1 -> notes.md", "settlement:结算-1 -> 附件.md"],
            "oldest first, and only rows that start with settlement:结算-1 -> ")
    }

    /// Declared dependencies become one ledger revision each inside the write
    /// transaction; the count is bounded and an over-cap submission is refused
    /// whole rather than truncated.
    func testDeclaredDependenciesAreBoundedAndRefusedNotTruncated() throws {
        let fixture = try makeFixture("dep-bound")
        defer { cleanup(fixture) }
        let now = Date()
        let address = try fixture.db.ensureObject(Data("sealed dependency".utf8))

        try fixture.db.recordExecutionState(
            id: "S-bound", parentID: nil, modelIdentity: identity.model,
            position: 0, continuationID: UUID().uuidString,
            anchor: "bound-anchor", lifecycle: "active", createdAt: now)
        let atCap = (0..<ESISDatabase.maximumSettlementDependencies).map {
            ESISDatabase.DeclaredDependency(
                dependencyID: "dep-\($0)", contentAddress: address, reason: "declared")
        }
        let accepted = try fixture.db.recordNativeSettleWithIDAndAdv(
            try SettlementAuthority.authorize(
                generatedText: "alpha beta gamma",
                contractJSON: InformationLoop.chatResultContractJSON,
                verifiedBindings: [:], settledAt: now),
            stateID: "S-bound", identity: identity, advancement: nil,
            declaredDependencies: atCap)
        XCTAssertEqual(
            try fixture.db.settlementDependencies(
                settlementID: accepted.settlementID.uuidString).count,
            ESISDatabase.maximumSettlementDependencies)

        let settlementsBefore = try fixture.db.count("settlements")
        let ledgerBefore = try fixture.db.count("is_dependency_entries")
        try fixture.db.recordExecutionState(
            id: "S-over", parentID: nil, modelIdentity: identity.model,
            position: 0, continuationID: UUID().uuidString,
            anchor: "over-anchor", lifecycle: "active", createdAt: now)
        let overCap = (0...ESISDatabase.maximumSettlementDependencies).map {
            ESISDatabase.DeclaredDependency(
                dependencyID: "dep-\($0)", contentAddress: address, reason: "declared")
        }
        XCTAssertThrowsError(try fixture.db.recordNativeSettleWithIDAndAdv(
            try SettlementAuthority.authorize(
                generatedText: "alpha beta gamma delta",
                contractJSON: InformationLoop.chatResultContractJSON,
                verifiedBindings: [:], settledAt: now),
            stateID: "S-over", identity: identity, advancement: nil,
            declaredDependencies: overCap))
        XCTAssertEqual(try fixture.db.count("settlements"), settlementsBefore)
        XCTAssertEqual(try fixture.db.count("is_dependency_entries"), ledgerBefore)
    }
}

/// The retired KV-binding key names, used only to assert a derived consumption
/// carries no representation binding at all.
private enum KVBindingKey {
    static let poolKey = "kv.pool_key"
    static let fingerprintKey = "kv.cache_fingerprint"
}
