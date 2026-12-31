import Foundation
import XCTest
@testable import VeriCarryRuntimeContract

/// Invalidation propagation in multi-level derived settlements. Review listed this as "to verify":
/// recursive closure and edges are readable in code, but no test built A → B → C to touch the top.
///
/// Here the two kinds of invalidation are tested separately because their semantics differ:
///   * change the source: the whole chain (intermediate settlements too) invalidates; others stay;
///   * invalidate only the middle derived settlement: downstream follows, upstream stays valid.
final class SettlementDependencyChainTests: XCTestCase {

    private let identity = SettlementIdentityBinding.Identity(
        model: "chain-model", tokenizer: "chain-tokenizer")
    private let query = "alpha facts"

    private struct Fixture {
        let directory: URL
        let rootURL: URL
        let db: ESISDatabase
    }

    private func makeFixture(_ name: String) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-chain-\(UUID().uuidString)-\(name)")
        let rootURL = directory.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(
            at: rootURL, withIntermediateDirectories: true)
        try Data("alpha beta gamma".utf8)
            .write(to: rootURL.appendingPathComponent("notes.md"))
        let db = try ESISDatabase(url: directory.appendingPathComponent("esis.sqlite3"))
        try db.runMigrations()
        try db.settleWorkRootContents(rootID: "work", rootURL: rootURL)
        return Fixture(directory: directory, rootURL: rootURL, db: db)
    }

    private func cleanup(_ fixture: Fixture) {
        fixture.db.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    /// A model-produced settlement. `linkFile` true binds it to the source file; it is the root.
    @discardableResult
    private func makeSource(_ f: Fixture, linkFile: Bool, state: String) throws -> String {
        try f.db.recordExecutionState(
            id: state, parentID: nil, modelIdentity: identity.model, position: 0,
            continuationID: UUID().uuidString, anchor: "anchor-\(state)",
            lifecycle: "active", createdAt: Date())
        let settled = try SettlementAuthority.authorize(
            generatedText: "alpha beta gamma",
            contractJSON: InformationLoop.chatResultContractJSON,
            verifiedBindings: [:])
        let settlement = try f.db.recordNativeSettlement(settled, stateID: state)
        if linkFile {
            try f.db.linkSettlementToExternalFile(
                settlementID: settlement, binding: "content",
                rootID: "work", relativePath: "notes.md")
        }
        try declare(f, settlement: settlement)
        return settlement
    }

    private func declare(_ f: Fixture, settlement: String) throws {
        try f.db.declareSettlementReuseContract(
            settlementID: settlement,
            contractID: SettlementConsumption.Contract.contractID,
            demandClass: SettlementConsumption.Contract.demandClass,
            contractVersion: SettlementConsumption.Contract.version,
            query: query,
            rootIDs: ["work"],
            extractField: SettlementConsumption.Contract.defaultExtractField)
    }

    /// Consume upstream with zero model calls, return the derived settlement id (downstream edges).
    private func consume(_ f: Fixture, source: String, state: String) throws -> String {
        let outcome = try SettlementConsumption.consume(db: f.db, request: .init(
            sourceSettlementID: source,
            consumerStateID: state,
            query: query,
            rootIDs: ["work"]))
        guard case .consumed(let value) = outcome else {
            XCTFail("expected a consumption, got \(outcome)")
            throw SettlementConsumption.Refusal.missingField("outcome")
        }
        return value.consumerSettlementID
    }

    /// A binds to the file, B consumes A, C consumes B. Change file → all three invalid; rest stay.
    func testSourceChangeInvalidatesEveryDerivedLevel() throws {
        let f = try makeFixture("source")
        defer { cleanup(f) }

        let a = try makeSource(f, linkFile: true, state: "A")
        let b = try consume(f, source: a, state: "B")
        try declare(f, settlement: b)
        let c = try consume(f, source: b, state: "C")
        let unrelated = try makeSource(f, linkFile: false, state: "U")

        let invalidated = Set(try f.db.invalidateSourceFile(
            rootID: "work", relativePath: "notes.md"))
        XCTAssertTrue(invalidated.isSuperset(of: [a, b, c]),
                      "最上游文件变了，中间的派生结算也要跟着失效")
        XCTAssertFalse(invalidated.contains(unrelated), "没依赖这个文件的不能误伤")

        XCTAssertEqual(try f.db.settlementValidity(a), "invalid")
        XCTAssertEqual(try f.db.settlementValidity(b), "invalid")
        XCTAssertEqual(try f.db.settlementValidity(c), "invalid")
        XCTAssertEqual(try f.db.settlementValidity(unrelated), "valid")

        // Invalidation only flips the state ledger; the dependency graph itself remains.
        XCTAssertTrue(Set(try f.db.upstreamDependencyClosure(ofSettlement: c))
            .isSuperset(of: [a, b]))
    }

    /// Invalidate only the middle layer: downstream follows, upstream stays valid history.
    func testInvalidatingMiddleDerivedSettlementLeavesUpstreamValid() throws {
        let f = try makeFixture("middle")
        defer { cleanup(f) }

        let a = try makeSource(f, linkFile: true, state: "A")
        let b = try consume(f, source: a, state: "B")
        try declare(f, settlement: b)
        let c = try consume(f, source: b, state: "C")

        let invalidated = Set(try f.db.invalidateSettlement(b))
        XCTAssertEqual(invalidated, [b, c])
        XCTAssertEqual(try f.db.settlementValidity(a), "valid", "上游不受下游失效牵连")
        XCTAssertEqual(try f.db.settlementValidity(b), "invalid")
        XCTAssertEqual(try f.db.settlementValidity(c), "invalid")
    }

    /// A closure larger than the bound is refused, not truncated, and the refusal
    /// leaves no partial invalidation behind: B owns S0..S4 (5 members), so the
    /// closure of S0 is exactly 5.
    func testClosureAboveTheBoundIsRefusedWithoutPartialInvalidation() throws {
        let f = try makeFixture("bound")
        defer { cleanup(f) }

        let ids = try (0..<5).map { try makeSource(f, linkFile: false, state: "B\($0)") }
        for i in 1..<ids.count {
            try f.db.addDependency(fromSettlement: ids[i], toSettlement: ids[i - 1])
        }

        XCTAssertEqual(try f.db.transitiveDependents(seeds: [ids[0]], limit: 5).count, 5,
                       "闭包含种子自身：刚好等于上限要受理")
        XCTAssertThrowsError(try f.db.transitiveDependents(seeds: [ids[0]], limit: 4)) { error in
            XCTAssertTrue("\(error)".contains("dependency closure exceeds 4"), "\(error)")
        }
        XCTAssertEqual(
            try f.db.transitiveDependents(seeds: [ids[0]]).count, 5,
            "默认上限之内的链不受影响")

        // Rejection happens before writing invalidity: closure over limit in one transaction → full rollback, no row invalid.
        XCTAssertThrowsError(try f.db.transactionResult {
            let closure = try f.db.transitiveDependents(seeds: [ids[0]], limit: 2)
            try f.db.markSettlesInvalidTx(closure, cause: "test-bound")
        })
        for id in ids {
            XCTAssertEqual(try f.db.settlementValidity(id), "valid")
        }
    }
}
