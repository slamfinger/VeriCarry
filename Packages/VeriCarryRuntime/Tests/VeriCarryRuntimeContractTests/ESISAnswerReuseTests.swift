import Dispatch
import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Answer-reuse settlement rows: zero-model-call recording, idempotence per
/// demand and invalidation binding.
final class ESISAnswerReuseTests: ESISDatabaseTestCase {

    private func settleSource(_ db: ESISDatabase, stateID: String) throws -> String {
        try db.recordExecutionState(
            id: stateID, parentID: nil, modelIdentity: "reference-model",
            position: 1, continuationID: "C-1", anchor: "a1",
            lifecycle: "saved", createdAt: Date())
        let route = #"{"schema_version":"vericarry.result-contract/v1","fields":{"secret":{"pattern":"^SECRET=(.+)$","type":"string"}},"constraints":[{"kind":"digest_equals_binding","field":"secret","binding":"secret_commitment"}]}"#
        let settled = try SettlementAuthority.authorize(
            generatedText: "SECRET=NORTH>EAST", contractJSON: Data(route.utf8),
            verifiedBindings: ["secret_commitment": .string("2b1a5d9f0a1183c966ce8325a252424579a625c1b2314654dd6aaebaf9c334a8")])
        return try db.recordNativeSettlement(settled, stateID: stateID)
    }

    /// Serving an already-settled answer must be verifiable from the database
    /// alone, not from trace text: the reuse row carries `model_calls=0`, the
    /// source settlement it consumed, and the digest of the exact lookup key.
    func testAnswerReuseIsRecordedAsZeroModelCallRow() throws {
        let url = tempURL("reuse-row")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        let source = try settleSource(db, stateID: "S-SRC")

        let stamped = try db.recordInformationReuse(
            sourceSettlementID: source, sourceStateID: "S-SRC",
            demandID: "D-1", sessionID: "info-a", query: "where is the exit",
            reusedAt: Date(timeIntervalSince1970: 700000010))

        let back = try XCTUnwrap(try db.informationReuseEvent(demandID: "D-1"))
        XCTAssertEqual(back, stamped)
        XCTAssertEqual(back.sourceSettlementID, source)
        XCTAssertEqual(back.sourceStateID, "S-SRC")
        XCTAssertEqual(back.sessionID, "info-a")
        XCTAssertEqual(back.modelCalls, 0)
        XCTAssertNil(back.consumerStateID, "a reuse creates no consumer ES state")
        XCTAssertEqual(
            back.canonicalDigest,
            NativeSHA256.hexDigest(Data("info-a|where is the exit".utf8)))
        XCTAssertEqual(try db.count("information_reuse_events"), 1)
        XCTAssertEqual(try db.count("settlements"), 1, "reuse reads the source, never rewrites it")
    }

    /// The demand id is content-addressed, so a repeated identical question is
    /// one consumption edge, not one row per request.
    func testAnswerReuseIsIdempotentPerDemand() throws {
        let url = tempURL("reuse-idem")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        let source = try settleSource(db, stateID: "S-SRC")

        let first = try db.recordInformationReuse(
            sourceSettlementID: source, sourceStateID: "S-SRC",
            demandID: "D-1", sessionID: "info-a", query: "q")
        let second = try db.recordInformationReuse(
            sourceSettlementID: source, sourceStateID: "S-SRC",
            demandID: "D-1", sessionID: "info-a", query: "q")

        XCTAssertEqual(second, first)
        XCTAssertEqual(try db.count("information_reuse_events"), 1)
    }

    /// The result still exists after invalidation, so the reuse record is
    /// written; staleness is carried by the notices read at lookup, not by
    /// refusing the write.
    func testAnswerReuseRecordsInvalidatedSource() throws {
        let url = tempURL("reuse-invalid")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        let source = try settleSource(db, stateID: "S-SRC")
        _ = try db.invalidateSettlement(source)

        _ = try db.recordInformationReuse(
            sourceSettlementID: source, sourceStateID: "S-SRC",
            demandID: "D-1", sessionID: "info-a", query: "q"
        )
        XCTAssertEqual(try db.count("information_reuse_events"), 1)

        XCTAssertThrowsError(try db.recordInformationReuse(
            sourceSettlementID: source, sourceStateID: "S-SRC",
            demandID: "", sessionID: "info-a", query: "q"
        )) { e in
            XCTAssertEqual(
                e as? ESISDatabase.InformationReuseError, .emptyField("demand_id"))
        }
    }
}
