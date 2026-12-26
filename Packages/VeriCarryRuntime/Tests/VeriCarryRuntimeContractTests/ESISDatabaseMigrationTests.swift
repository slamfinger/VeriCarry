import Dispatch
import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Schema and legacy-import suite: fresh one-shot create/integrity, project
/// notes and their supersede/append semantics, information-status preflight,
/// tokenizer identity rules and lossless legacy graph import. The historical
/// per-version upgrade tests retired with the 1–69 ladder (owner ruling
/// 2026-12-27); the baseline pin lives in SchemaBaselineEquivalenceTests.
final class ESISDatabaseMigrationTests: ESISDatabaseTestCase {

    func testFreshDatabaseMigratesAndPassesIntegrity() throws {
        let url = tempURL("fresh")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        XCTAssertEqual(try db.schemaVersion(), 0)
        try db.runMigrations()
        XCTAssertEqual(try db.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertTrue(try db.integrityCheck())
        XCTAssertEqual(try db.count("chat_messages"), 0)
        XCTAssertEqual(try db.count("file_contents"), 0)
        XCTAssertEqual(try db.count("retrieval_settlements"), 0)
        // Idempotent: re-running does not error or double-apply.
        try db.runMigrations()
        XCTAssertEqual(try db.schemaVersion(), ESISDatabase.currentSchemaVersion)
    }

    /// A project note is a judgement, not a document: the new note becomes
    /// current by being the one nothing supersedes, and the old wording stays
    /// readable. Re-recording the same claim adds no pointer.
    func testProjectNotesSupersedeWithoutRewriting() throws {
        let url = tempURL("project-notes")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()

        let first = try db.recordProjectNote(kind: "brief", claim: "v1")
        XCTAssertTrue(first.created)
        XCTAssertNil(first.superseded)
        XCTAssertEqual(try db.currentProjectNote(kind: "brief")?.claim, "v1")

        let second = try db.recordProjectNote(kind: "brief", claim: "v2")
        XCTAssertEqual(second.superseded, first.note.noteID)
        XCTAssertEqual(try db.currentProjectNote(kind: "brief")?.claim, "v2")
        XCTAssertEqual(
            try db.projectNoteHistory(kind: "brief").map(\.claim), ["v2", "v1"],
            "the superseded note is still there, in time order")

        let again = try db.recordProjectNote(kind: "brief", claim: "v2")
        XCTAssertFalse(again.created, "an identical claim is already current")
        XCTAssertEqual(try db.projectNoteCount(kind: "brief"), 2)

        try db.recordProjectNote(kind: "status", claim: "open")
        XCTAssertEqual(
            try db.currentProjectNote(kind: "brief")?.claim, "v2",
            "superseding one kind leaves the others alone")
    }

    /// A judgement grows by increments: the reader sees base + every appends in
    /// order, while history still shows each increment as its own row.
    func testProjectNoteAppendComposesBasePlusIncrements() throws {
        let url = tempURL("project-note-append")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()

        let base = try db.recordProjectNote(kind: "brief", claim: "主线不变。")
        XCTAssertEqual(try db.currentProjectNote(kind: "brief")?.claim, "主线不变。")

        let delta = try db.recordProjectNote(
            kind: "brief", claim: "增量一：fork 已实测。", append: true)
        XCTAssertEqual(delta.superseded, base.note.noteID)
        XCTAssertTrue(delta.note.appended)
        XCTAssertEqual(
            try db.currentProjectNote(kind: "brief")?.claim,
            "主线不变。\n\n增量一：fork 已实测。",
            "the reader gets the composed judgement, never a bare increment")

        try db.recordProjectNote(kind: "brief", claim: "增量二：材料账已量。", append: true)
        XCTAssertEqual(
            try db.currentProjectNote(kind: "brief")?.claim,
            "主线不变。\n\n增量一：fork 已实测。\n\n增量二：材料账已量。")
        XCTAssertEqual(
            try db.projectNoteHistory(kind: "brief").map(\.claim),
            ["增量二：材料账已量。", "增量一：fork 已实测。", "主线不变。"],
            "history keeps increments as increments")

        let composition = try db.projectNoteComposition(kind: "brief")
        XCTAssertEqual(composition?.baseChars, 5)
        XCTAssertEqual(composition?.appends, 2)
        XCTAssertEqual(
            composition?.assembledChars,
            try db.currentProjectNote(kind: "brief")?.claim.count)

        // A new base ends the chain: the composed text is the new base alone.
        try db.recordProjectNote(kind: "brief", claim: "新基线。")
        XCTAssertEqual(try db.currentProjectNote(kind: "brief")?.claim, "新基线。")
        XCTAssertEqual(try db.projectNoteComposition(kind: "brief")?.appends, 0)
    }

    /// An increment without a base is refused: writing it as a base would turn a
    /// delta into the whole judgement without anyone noticing.
    func testProjectNoteAppendRequiresBase() throws {
        let url = tempURL("project-note-append-orphan")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()

        XCTAssertThrowsError(
            try db.recordProjectNote(kind: "brief", claim: "只有增量", append: true))
        XCTAssertNil(try db.currentProjectNote(kind: "brief"))
    }

    func testInformationStatusPreflightPassesOnWritableDatabaseWithBrief() throws {
        let (url, db) = try open("status-preflight")
        defer { cleanup(url) }
        defer { db.close() }
        try db.recordProjectNote(kind: "brief@owner", claim: "preflight fixture")

        let preflight = db.informationStatusPreflight(databaseURL: url)
        XCTAssertEqual(preflight.declaredSchemaVersion, ESISDatabase.currentSchemaVersion)
        XCTAssertEqual(preflight.schemaVersion, ESISDatabase.currentSchemaVersion)
        XCTAssertTrue(preflight.schemaMatch)
        XCTAssertTrue(preflight.briefReadable)
        XCTAssertTrue(preflight.dbWritable)
        XCTAssertTrue(preflight.ok)
        XCTAssertEqual(preflight.items.map(\.id), [
            "declared_schema_version", "schema_match", "brief_readable", "db_writable",
        ])
        XCTAssertTrue(preflight.items.allSatisfy(\.ok))
    }

    func testInformationStatusPreflightReportsSchemaMismatchIndependently() throws {
        let (url, db) = try open("status-preflight-schema")
        defer { cleanup(url) }
        defer { db.close() }
        try db.recordProjectNote(kind: "brief@owner", claim: "schema fixture")

        let preflight = db.informationStatusPreflight(
            databaseURL: url,
            declaredSchemaVersion: ESISDatabase.currentSchemaVersion - 1)
        XCTAssertFalse(preflight.schemaMatch)
        XCTAssertTrue(preflight.briefReadable)
        XCTAssertTrue(preflight.dbWritable)
        XCTAssertFalse(preflight.ok)
        let schemaItem = try XCTUnwrap(
            preflight.items.first { $0.id == "schema_match" })
        XCTAssertFalse(schemaItem.ok)
        XCTAssertTrue(schemaItem.detail.contains("declared"))
    }

    func testInformationStatusPreflightReportsBrokenBriefObjectIndependently() throws {
        let (url, db) = try open("status-preflight-brief")
        defer { cleanup(url) }
        defer { db.close() }
        try db.recordProjectNote(kind: "brief@owner", claim: "brief fixture")
        try db.rawExec("""
            UPDATE project_notes SET object_id='missing-brief-object'
             WHERE kind='brief@owner';
            """)

        let preflight = db.informationStatusPreflight(databaseURL: url)
        XCTAssertTrue(preflight.schemaMatch)
        XCTAssertFalse(preflight.briefReadable)
        XCTAssertTrue(preflight.dbWritable)
        XCTAssertFalse(preflight.ok)
        let briefItem = try XCTUnwrap(
            preflight.items.first { $0.id == "brief_readable" })
        XCTAssertFalse(briefItem.ok)
        XCTAssertTrue(briefItem.detail.contains("missing-brief-object"))
    }

    func testInformationStatusPreflightReportsReadOnlyDatabaseIndependently() throws {
        let (url, db) = try open("status-preflight-readonly")
        defer { cleanup(url) }
        try db.recordProjectNote(kind: "brief@owner", claim: "readonly fixture")
        db.close()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o444], ofItemAtPath: url.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: url.path)
        }

        let readOnly = try ESISDatabase(
            url: url, createIfNeeded: false, readOnly: true)
        defer { readOnly.close() }
        let preflight = readOnly.informationStatusPreflight(databaseURL: url)
        XCTAssertTrue(preflight.schemaMatch)
        XCTAssertTrue(preflight.briefReadable)
        XCTAssertFalse(preflight.dbWritable)
        XCTAssertFalse(preflight.ok)
        let writableItem = try XCTUnwrap(
            preflight.items.first { $0.id == "db_writable" })
        XCTAssertFalse(writableItem.ok)
        XCTAssertFalse(writableItem.detail.isEmpty)
    }

    /// Re-running creation — including after reopening the store — must not
    /// duplicate version rows, and the current schema carries the tokenizer
    /// identity and graph-ownership columns.
    func testReopenIsIdempotentAndSchemaCarriesTokenizerColumns() throws {
        let url = tempURL("reopen-idempotent")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        try db.runMigrations()
        db.close()

        let reopened = try ESISDatabase(url: url, createIfNeeded: false)
        try reopened.runMigrations()
        XCTAssertEqual(try reopened.schemaVersion(), ESISDatabase.currentSchemaVersion)
        reopened.close()

        XCTAssertEqual(
            try rawText(url, "SELECT COUNT(*) FROM schema_migrations WHERE version = 19;"), "1")
        XCTAssertEqual(
            try rawText(url, """
            SELECT COUNT(*) FROM pragma_table_info('execution_states')
            WHERE name IN ('tokenizer_identity', 'graph_managed');
            """), "2")
    }

    /// The tokenizer is fixed by the insert that creates the state. A later
    /// upsert may refresh other fields but must not replace a recorded
    /// tokenizer, even with another non-empty value.
    func testExistingTokenizerIdentityCannotBeOverwrittenByUpsert() throws {
        let url = tempURL("tokenizer-immutable")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        try db.recordExecutionState(
            id: "tokenizer-state", parentID: nil, modelIdentity: "m",
            tokenizerIdentity: "tokenizer-a", position: 0,
            continuationID: "C-1", anchor: "a1",
            lifecycle: "active", createdAt: Date())
        try db.recordExecutionState(
            id: "tokenizer-state", parentID: nil, modelIdentity: "m",
            tokenizerIdentity: "tokenizer-b", position: 1,
            continuationID: "C-2", anchor: "a2",
            lifecycle: "active", createdAt: Date())
        XCTAssertEqual(
            try db.execStateTokenizerIdentity("tokenizer-state"), "tokenizer-a")
        XCTAssertEqual(
            try db.executionStatePosition("tokenizer-state"), 1,
            "the conflict update must still refresh non-identity fields")
    }

    /// A legacy row whose tokenizer is NULL must stay unbound: a later write
    /// cannot turn an unverifiable state into an apparently verified one.
    func testLegacyNullTokenizerIdentityIsNotBackfilledByUpsert() throws {
        let url = tempURL("tokenizer-null")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        try db.recordExecutionState(
            id: "legacy-null", parentID: nil, modelIdentity: "m",
            position: 0, continuationID: "C-1", anchor: "a1",
            lifecycle: "active", createdAt: Date())
        XCTAssertNil(try db.execStateTokenizerIdentity("legacy-null"))
        try db.recordExecutionState(
            id: "legacy-null", parentID: nil, modelIdentity: "m",
            tokenizerIdentity: "caller-asserted", position: 1,
            continuationID: "C-2", anchor: "a2",
            lifecycle: "active", createdAt: Date())
        XCTAssertNil(
            try db.execStateTokenizerIdentity("legacy-null"),
            "a NULL begin-time tokenizer is not a slot to backfill")
        XCTAssertEqual(
            try db.executionStatePosition("legacy-null"), 1,
            "the conflict update must still refresh non-identity fields")
    }

    func testLegacyImportWithReadBackAndReceipt() throws {
        let url = tempURL("import")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        let outcome = try db.importLegacyGraph(jsonData: legacyGraphJSON(), sourceLabel: "reference-graph-v1.json")
        XCTAssertEqual(outcome.statesImported, 1)
        XCTAssertEqual(outcome.settlementsImported, 1)
        XCTAssertEqual(try db.count("execution_states"), 1)
        XCTAssertEqual(try db.count("settlements"), 1)
        XCTAssertEqual(try rawText(url, "SELECT COUNT(*) FROM migration_receipts WHERE source_kind='legacy_execution_graph';"), "1")
    }

    /// A validated legacy import must be LOSS-FREE: rebuilding the graph from
    /// SQLite alone (the read authority used after JSON retirement) reproduces
    /// the full representation — nextInput, prefix, checkpoint links — not just
    /// the eight legacy columns. This is what makes retire-after-verify safe.
    func testLegacyImportIsLosslessForGraphRebuild() throws {
        let url = tempURL("import-lossless")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        _ = try db.importLegacyGraph(jsonData: legacyGraphJSON(), sourceLabel: "reference-graph-v1.json")
        XCTAssertEqual(try db.count("checkpoints"), 1)

        let g = try db.readGraph()
        XCTAssertEqual(g.states.count, 1)
        let st = g.states[0]
        XCTAssertEqual(st.id, "S-0001")
        XCTAssertEqual(st.nextInput, "hello")
        XCTAssertEqual(st.prefix, ["hello"])                                  // representation survived
        XCTAssertEqual(st.checkpointIDs, [UUID(uuidString: "11111111-1111-1111-1111-111111111111")!])
        XCTAssertEqual(st.lifecycle, "saved")
        XCTAssertEqual(g.checkpoints.count, 1)
        XCTAssertEqual(g.checkpoints[0].prefix, ["hello"])
        XCTAssertEqual(g.checkpoints[0].checksum, "sha256-abc")
        XCTAssertTrue(try db.integrityCheck())
    }

    func testContractVersionMismatchRollsBackEntirely() throws {
        let url = tempURL("ver")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        XCTAssertThrowsError(try db.importLegacyGraph(jsonData: legacyGraphJSON(contractVersion: "v9.9"), sourceLabel: "bad.json")) { e in
            XCTAssertEqual(e as? ESISDatabase.DatabaseError,
                           .contractVersionMismatch("v9.9"))
        }
        // No half-written authority survives the rollback.
        XCTAssertEqual(try db.count("execution_states"), 0)
        XCTAssertEqual(try db.count("settlements"), 0)
    }

    func testForeignKeyViolationRollsBackEntirely() throws {
        let url = tempURL("fk")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        // checkpoint references a state id that does not exist → FK violation → rollback.
        XCTAssertThrowsError(try db.importLegacyGraph(jsonData: legacyGraphJSON(checkpointStateID: "S-MISSING"), sourceLabel: "fk.json"))
        XCTAssertEqual(try db.count("execution_states"), 0)
        XCTAssertEqual(try db.count("settlements"), 0)
    }

    private func legacyState(_ id: String, checkpointIDs: [UUID] = []) -> ESISDatabase.GraphState {
        ESISDatabase.GraphState(
            id: id, parentID: nil, modelIdentity: "test-model",
            createdAt: Date(timeIntervalSince1970: 700000000), position: 1,
            continuationID: "C-\(id)", nextInput: "next", anchor: "a1",
            prefix: ["p1"], lifecycle: "active", checkpointIDs: checkpointIDs)
    }

    func testV21DoesNotWidenTheStrictReadForBlankOrLaterNullRows() throws {
        let url = tempURL("v21-strict")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        try db.writeGraph(
            states: [legacyState("v21-blank", checkpointIDs: [UUID()])],
            checkpoints: [])

        // v21 has already been recorded, so it rewrites nothing: these are not
        // the legacy shape but genuine corruption, and must stay fatal.
        try rawExec(url, "UPDATE execution_states SET checkpoint_ids_json='' WHERE state_id='v21-blank';")
        XCTAssertThrowsError(try db.readGraph(), "blank checkpoint_ids_json stays corruption after v21")
        try rawExec(url, "UPDATE execution_states SET checkpoint_ids_json='[\"not-a-uuid\"]' WHERE state_id='v21-blank';")
        XCTAssertThrowsError(try db.readGraph(), "a malformed UUID stays corruption after v21")
        try rawExec(url, "UPDATE execution_states SET checkpoint_ids_json=NULL WHERE state_id='v21-blank';")
        XCTAssertThrowsError(try db.readGraph(), "a NULL written after v21 must not be normalized away")
    }

    func testRecordExecutionStateSerializesCheckpointListInsteadOfNull() throws {
        let url = tempURL("v21-writer")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()

        try db.recordExecutionState(
            id: "mirror-state", parentID: nil, modelIdentity: "test-model",
            position: 0, continuationID: "C-1", anchor: "a1",
            lifecycle: "active", createdAt: Date())

        XCTAssertEqual(
            try rawText(url, "SELECT typeof(checkpoint_ids_json) FROM execution_states WHERE state_id='mirror-state';"),
            "text", "the mirroring writer must never leave the authoritative column NULL")
        XCTAssertEqual(
            try rawText(url, "SELECT checkpoint_ids_json FROM execution_states WHERE state_id='mirror-state';"),
            "[]")
        XCTAssertNoThrow(try db.readGraph())
    }

}
