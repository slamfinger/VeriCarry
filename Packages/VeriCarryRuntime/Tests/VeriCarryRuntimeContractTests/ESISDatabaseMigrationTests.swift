import Dispatch
import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Schema migration and legacy-import suite: fresh migrate/integrity, repair of
/// out-of-order gates, project notes and their kind migration, information-status
/// preflight, v17/v19/v21/v23/v39/v50/v54 upgrades, tokenizer identity rules and
/// lossless legacy graph import.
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

    /// A database stamped v6 by the old out-of-order gates reports the head
    /// version while `chat_messages` and `file_contents` are absent. The v7
    /// repair pass must recreate them without touching existing rows.
    func testRepairsTablesSkippedByOutOfOrderGates() throws {
        let url = tempURL("repair")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        XCTAssertEqual(try db.schemaVersion(), ESISDatabase.currentSchemaVersion)
        db.close()

        try rawExec(url, """
        DROP TABLE file_contents;
        DROP TABLE chat_messages;
        DROP TABLE retrieval_settlements;
        DELETE FROM schema_migrations WHERE version >= 4;
        INSERT INTO schema_migrations(version, applied_at, checksum)
            VALUES(6, '2026-10-26T00:00:00Z', 'vericarry-demand-retrieval-settlement-v6');
        """)

        let repaired = try ESISDatabase(url: url)
        defer { repaired.close() }
        XCTAssertEqual(try repaired.schemaVersion(), 6)
        try repaired.runMigrations()
        XCTAssertEqual(try repaired.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertEqual(try repaired.count("chat_messages"), 0)
        XCTAssertEqual(try repaired.count("file_contents"), 0)
        XCTAssertEqual(try repaired.count("retrieval_settlements"), 0)
        try repaired.runMigrations()
        XCTAssertEqual(try repaired.schemaVersion(), ESISDatabase.currentSchemaVersion)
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

    func testProjectNoteKindMigrationNormalizesWithoutRewritingBodies() throws {
        let url = tempURL("project-note-kind-v52")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        let first = try db.recordProjectNote(kind: "status@owner@owner", claim: "old")
        let second = try db.recordProjectNote(kind: "status@owner@owner", claim: "middle")
        let newest = try db.recordProjectNote(kind: "status@owner", claim: "new")
        db.close()

        try rawExec(url, "DELETE FROM schema_migrations WHERE version>=52;")
        let upgraded = try ESISDatabase(url: url, createIfNeeded: false)
        defer { upgraded.close() }
        try upgraded.runMigrations()

        XCTAssertEqual(try upgraded.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertEqual(
            try rawText(url, """
            SELECT COUNT(*) FROM project_notes
             WHERE length(kind) - length(replace(kind, '@', '')) > 1;
            """), "0")
        let history = try upgraded.projectNoteHistory(kind: "status@owner")
        XCTAssertEqual(history.map(\.claim), ["new", "middle", "old"])
        XCTAssertEqual(history[1].supersedes, first.note.noteID)
        XCTAssertEqual(history[1].objectID, second.note.objectID)
        XCTAssertEqual(try upgraded.currentProjectNote(kind: "status@owner")?.noteID,
                       newest.note.noteID)
        XCTAssertEqual(
            try rawText(url, """
            SELECT COUNT(*) FROM migration_receipts
             WHERE source_kind='project_note_kind_normalization_v52'
               AND rows_imported=2;
            """), "1")
        let receipt = try rawText(url, """
        SELECT result FROM migration_receipts
         WHERE source_kind='project_note_kind_normalization_v52'
         ORDER BY receipt_id DESC LIMIT 1;
        """)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(receipt.utf8)) as? [String: Any])
        XCTAssertEqual(object["before_count"] as? Int, 2)
        XCTAssertEqual(object["after_count"] as? Int, 0)
        XCTAssertEqual((object["before_sha256"] as? String)?.count, 64)
        XCTAssertEqual((object["body_sha256"] as? String)?.count, 64)
        XCTAssertEqual(
            ESISDatabase.scopedKind("status@owner@owner", scope: "owner"),
            "status@owner")
    }

    func testProjectNoteKindMigrationRejectsUnexpectedShapeAtomically() throws {
        let url = tempURL("project-note-kind-v52-reject")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        try db.recordProjectNote(kind: "status@owner@other", claim: "keep")
        db.close()

        try rawExec(url, "DELETE FROM schema_migrations WHERE version>=52;")
        let upgraded = try ESISDatabase(url: url, createIfNeeded: false)
        defer { upgraded.close() }
        XCTAssertThrowsError(try upgraded.runMigrations())
        XCTAssertEqual(try upgraded.schemaVersion(), 51)
        XCTAssertEqual(
            try rawText(url, """
            SELECT kind FROM project_notes WHERE claim='keep';
            """), "status@owner@other")
        XCTAssertEqual(
            try rawText(url, """
            SELECT COUNT(*) FROM migration_receipts
             WHERE source_kind='project_note_kind_normalization_v52'
               AND rows_imported>0;
            """), "0")
    }

    /// An existing v17 store must upgrade in place through v20: tokenizer
    /// identity remains NULL for historical states, graph ownership defaults
    /// to native-managed, and both migration rows land exactly once.
    func testV17UpgradeAddsTokenizerIdentityAndGraphOwnership() throws {
        let url = tempURL("v17-upgrade")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        try db.recordExecutionState(
            id: "legacy-state", parentID: nil, modelIdentity: "m",
            position: 1, continuationID: "C-1", anchor: "a1",
            lifecycle: "active", createdAt: Date())
        db.close()

        // Roll the store back to the exact v17 shape this change upgrades from.
        try rawExec(url, """
        ALTER TABLE execution_states DROP COLUMN graph_managed;
        ALTER TABLE execution_states DROP COLUMN tokenizer_identity;
        DELETE FROM schema_migrations WHERE version >= 18;
        """)

        let upgraded = try ESISDatabase(url: url, createIfNeeded: false)
        defer { upgraded.close() }
        XCTAssertEqual(try upgraded.schemaVersion(), 17)
        try upgraded.runMigrations()
        XCTAssertEqual(try upgraded.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertNil(
            try upgraded.execStateTokenizerIdentity("legacy-state"),
            "a pre-v18 state carries no claim and must keep failing closed")
        XCTAssertEqual(
            try rawText(url, "SELECT graph_managed FROM execution_states WHERE state_id='legacy-state';"),
            "1", "legacy rows default to native graph ownership")
        // One migration row per version from 18 to the declared head — derived,
        // so adding a migration does not turn this into a stale literal.
        XCTAssertEqual(
            try rawText(url, "SELECT COUNT(*) FROM schema_migrations WHERE version >= 18;"),
            "\(ESISDatabase.currentSchemaVersion - 17)")
    }

    /// v23 split the three validity columns on settlement rows into an append-only ledger. Rows
    /// invalidated in a v22 DB must migrate with their reason, not as "never invalidated"; rows no
    /// longer keep a second copy of validity.
    func testV23MovesRowValidityIntoAppendOnlyLedger() throws {
        let url = tempURL("v23-validity-ledger")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        let id = UUID().uuidString
        try rawExec(url, """
        INSERT INTO settlements(settlement_id, state_id, schema_version, payload,
            payload_digest, signature, contract_version, settled_at, validation_status)
        VALUES('\(id)', NULL, 's', X'', 'd', NULL, 'c', '2026-01-01T00:00:00Z', 'MODEL');
        """)
        db.close()

        // Back to the v22 shape: three columns on the row, no ledger.
        try rawExec(url, """
        DROP VIEW settlement_current_validity;
        DROP TABLE settlement_validity_events;
        ALTER TABLE settlements ADD COLUMN validity TEXT NOT NULL DEFAULT 'valid';
        ALTER TABLE settlements ADD COLUMN invalidated_at TEXT;
        ALTER TABLE settlements ADD COLUMN invalidated_cause TEXT;
        UPDATE settlements SET validity='invalid',
               invalidated_at='2026-01-02T00:00:00Z',
               invalidated_cause='source-changed:work'
         WHERE settlement_id='\(id)';
        DELETE FROM schema_migrations WHERE version >= 23;
        """)

        let upgraded = try ESISDatabase(url: url, createIfNeeded: false)
        defer { upgraded.close() }
        XCTAssertEqual(try upgraded.schemaVersion(), 22)
        try upgraded.runMigrations()
        XCTAssertEqual(try upgraded.schemaVersion(), ESISDatabase.currentSchemaVersion)

        XCTAssertEqual(try upgraded.settlementValidity(id), "invalid")
        XCTAssertEqual(try rawText(url, """
        SELECT cause FROM settlement_validity_events
         WHERE settlement_id='\(id)' AND validity='invalid';
        """), "source-changed:work")
        XCTAssertEqual(try rawText(url, """
        SELECT COUNT(*) FROM pragma_table_info('settlements')
         WHERE name IN ('validity','invalidated_at','invalidated_cause');
        """), "0", "the row keeps no second copy of the validity axis")
    }

    /// Re-running the v19 migration — including after reopening the store —
    /// must not duplicate version rows or re-add either column.
    func testV19MigrationIsIdempotentAcrossReopens() throws {
        let url = tempURL("v18-idempotent")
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

    private func legacyCheckpoint(_ id: String, stateID: String,
                                  createdAt: TimeInterval) -> ESISDatabase.GraphCheckpoint {
        ESISDatabase.GraphCheckpoint(
            id: UUID(uuidString: id)!, stateID: stateID, modelIdentity: "test-model",
            position: 1, continuationID: "C-\(stateID)", nextInput: "next", anchor: "a1",
            prefix: ["p1"], createdAt: Date(timeIntervalSince1970: createdAt),
            checksum: "sha256-abc")
    }

    /// Put the store back into the shape a pre-v21 build leaves behind: the two
    /// v2 `ALTER TABLE ADD COLUMN` columns are NULL while the rows are live.
    private func makeLegacyNullRows(_ url: URL, _ stateID: String) throws {
        try rawExec(url, """
        UPDATE execution_states SET checkpoint_ids_json=NULL, prefix_json=NULL WHERE state_id='\(stateID)';
        DELETE FROM schema_migrations WHERE version >= 21;
        """)
    }

    func testV21RebuildsLegacyNullCheckpointListFromCheckpoints() throws {
        let url = tempURL("v21-rebuild")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()

        // The rows are deliberately handed to the writer newest-first, so the
        // rebuilt list can only come out right if it is ordered by creation time
        // rather than by whatever the table scan happens to return.
        let earlier = "11111111-1111-1111-1111-111111111111"
        let later = "22222222-2222-2222-2222-222222222222"
        try db.writeGraph(
            states: [legacyState("v21-state", checkpointIDs: [UUID(uuidString: earlier)!, UUID(uuidString: later)!])],
            checkpoints: [
                legacyCheckpoint(later, stateID: "v21-state", createdAt: 1_800_000_100),
                legacyCheckpoint(earlier, stateID: "v21-state", createdAt: 1_800_000_000),
            ])
        try makeLegacyNullRows(url, "v21-state")
        XCTAssertEqual(
            try rawText(url, "SELECT typeof(checkpoint_ids_json) FROM execution_states WHERE state_id='v21-state';"),
            "null")

        let migrated = try ESISDatabase(url: url, createIfNeeded: false)
        defer { migrated.close() }
        try migrated.runMigrations()

        XCTAssertEqual(
            try rawText(url, "SELECT checkpoint_ids_json FROM execution_states WHERE state_id='v21-state';"),
            "[\"\(earlier)\",\"\(later)\"]",
            "the backfilled list is the state's authoritative checkpoint rows in creation order")
        XCTAssertEqual(
            try rawText(url, "SELECT prefix_json FROM execution_states WHERE state_id='v21-state';"),
            "[]", "a legacy NULL prefix is the serialized empty list")
        let graph = try migrated.readGraph()
        XCTAssertEqual(
            graph.states.first(where: { $0.id == "v21-state" })?.checkpointIDs,
            [UUID(uuidString: earlier)!, UUID(uuidString: later)!])
        // The two views of the same authority must agree, row for row.
        XCTAssertEqual(
            graph.states.first(where: { $0.id == "v21-state" })?.checkpointIDs,
            graph.checkpoints.filter { $0.stateID == "v21-state" }.map(\.id))
        XCTAssertEqual(
            try rawText(url, "SELECT COUNT(*) FROM execution_states WHERE checkpoint_ids_json IS NULL;"), "0")
    }

    func testV21BackfillsLegacyNullWithoutCheckpointsToEmptyList() throws {
        let url = tempURL("v21-empty")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        try db.writeGraph(states: [legacyState("v21-orphan")], checkpoints: [])
        try makeLegacyNullRows(url, "v21-orphan")

        let migrated = try ESISDatabase(url: url, createIfNeeded: false)
        defer { migrated.close() }
        try migrated.runMigrations()

        XCTAssertEqual(
            try rawText(url, "SELECT checkpoint_ids_json FROM execution_states WHERE state_id='v21-orphan';"),
            "[]")
        XCTAssertEqual(try migrated.readGraph().states.first?.checkpointIDs, [])
        XCTAssertEqual(try migrated.readGraph().states.count, 1)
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

    func testV21MigrationIsIdempotentAndLeavesNoNullRows() throws {
        let url = tempURL("v21-idempotent")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        try db.writeGraph(states: [legacyState("v21-twice")], checkpoints: [])
        try makeLegacyNullRows(url, "v21-twice")

        let migrated = try ESISDatabase(url: url, createIfNeeded: false)
        defer { migrated.close() }
        try migrated.runMigrations()
        try migrated.runMigrations()

        XCTAssertEqual(
            try rawText(url, "SELECT COUNT(*) FROM schema_migrations WHERE version = 21;"), "1")
        XCTAssertEqual(
            try rawText(url, "SELECT COUNT(*) FROM execution_states WHERE checkpoint_ids_json IS NULL OR prefix_json IS NULL;"), "0")
    }

    /// v33 had only locator_inode. A NULL inode was possible on filesystems
    /// that did not expose one; v38 added locator_device but cannot reconstruct
    /// either half of that historical identity. v39 must keep both shapes
    /// unverified until explicit adoption instead of blessing today's path.
    func testV39MigrationRequiresAdoptionForLegacyRootsWithAndWithoutInode() throws {
        let url = tempURL("v39-legacy-root-identity")
        let rootWithInode = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-legacy-root-with-inode-\(UUID().uuidString)",
                                   isDirectory: true)
        let rootWithoutInode = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-legacy-root-without-inode-\(UUID().uuidString)",
                                   isDirectory: true)
        defer {
            cleanup(url)
            try? FileManager.default.removeItem(at: rootWithInode)
            try? FileManager.default.removeItem(at: rootWithoutInode)
        }
        try FileManager.default.createDirectory(
            at: rootWithInode, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: rootWithoutInode, withIntermediateDirectories: true)
        try Data("legacy-a".utf8).write(to: rootWithInode.appendingPathComponent("source.txt"))
        try Data("legacy-b".utf8).write(to: rootWithoutInode.appendingPathComponent("source.txt"))

        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        _ = try db.settleWorkRootContents(
            rootID: "legacy-with-inode", rootURL: rootWithInode, carryText: false)
        _ = try db.settleWorkRootContents(
            rootID: "legacy-without-inode", rootURL: rootWithoutInode, carryText: false)
        let beforeWithInode = try db.listExternalFiles(rootID: "legacy-with-inode")
        let beforeWithoutInode = try db.listExternalFiles(rootID: "legacy-without-inode")
        db.close()

        // Recreate the two v37 states: a known inode without its device, and a
        // filesystem that never supplied an inode. Both lack a provable pair.
        try rawExec(url, """
        UPDATE roots SET locator_device=NULL
         WHERE root_id='legacy-with-inode';
        UPDATE roots SET locator_device=NULL, locator_inode=NULL
         WHERE root_id='legacy-without-inode';
        DELETE FROM schema_migrations WHERE version >= 39;
        """)

        let migrated = try ESISDatabase(url: url, createIfNeeded: false)
        defer { migrated.close() }
        try migrated.runMigrations()
        XCTAssertEqual(try migrated.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertEqual(
            try rawText(url, """
            SELECT locator_identity_unverified FROM roots
             WHERE root_id='legacy-with-inode';
            """), "1")
        XCTAssertEqual(
            try rawText(url, """
            SELECT locator_identity_unverified FROM roots
             WHERE root_id='legacy-without-inode';
            """), "1")

        for (rootID, rootURL, baseline) in [
            ("legacy-with-inode", rootWithInode, beforeWithInode),
            ("legacy-without-inode", rootWithoutInode, beforeWithoutInode),
        ] {
            let refused = try migrated.settleWorkRootContents(
                rootID: rootID, rootURL: rootURL, carryText: false)
            XCTAssertTrue(refused.locatorIdentityChanged, rootID)
            XCTAssertEqual(refused.scanned, 0, rootID)
            XCTAssertEqual(refused.removed, 0, rootID)
            XCTAssertEqual(try migrated.listExternalFiles(rootID: rootID), baseline, rootID)
            XCTAssertThrowsError(try migrated.rootLocatorSnapshot(rootID: rootID), rootID)
            XCTAssertThrowsError(
                try migrated.importDirectoryNames(rootID: rootID, rootURL: rootURL), rootID)

            try migrated.adoptRootLocatorIdentity(rootID: rootID)
            let adopted = try migrated.settleWorkRootContents(
                rootID: rootID, rootURL: rootURL, carryText: false)
            XCTAssertFalse(adopted.locatorIdentityChanged, rootID)
            XCTAssertEqual(
                try rawText(url, """
                SELECT locator_identity_unverified FROM roots WHERE root_id='\(rootID)';
                """), "0", rootID)
            XCTAssertNoThrow(try migrated.rootLocatorSnapshot(rootID: rootID), rootID)
        }
    }

    func testV54UpgradesToTopicChainV55AndDigestAttributionV56() throws {
        let (url, db) = try open("topic-v54-upgrade")
        db.close()
        try rawExec(url, """
        DROP TRIGGER topic_assignments_no_update;
        DROP TRIGGER topic_assignments_no_delete;
        DROP TRIGGER topic_deltas_no_update;
        DROP TRIGGER topic_deltas_no_delete;
        DROP TRIGGER topic_events_no_update;
        DROP TRIGGER topic_events_no_delete;
        DROP TRIGGER topic_segments_no_update;
        DROP TRIGGER topic_segments_no_delete;
        DROP TRIGGER topic_aliases_no_update;
        DROP TRIGGER topic_aliases_no_delete;
        DROP TRIGGER topic_chains_no_update;
        DROP TRIGGER topic_chains_no_delete;
        DROP TABLE topic_assignments;
        DROP TABLE topic_deltas;
        DROP TABLE topic_events;
        DROP TABLE topic_segments;
        DROP TABLE topic_aliases;
        DROP TABLE topic_chains;
        DELETE FROM schema_migrations WHERE version>=55;
        """)
        let migrated = try ESISDatabase(url: url, createIfNeeded: false)
        defer { migrated.close(); cleanup(url) }
        XCTAssertEqual(try migrated.schemaVersion(), 54)
        try migrated.runMigrations()
        XCTAssertEqual(try migrated.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertEqual(try migrated.count("topic_chains"), 0)
        try migrated.runMigrations()
        XCTAssertEqual(try migrated.schemaVersion(), ESISDatabase.currentSchemaVersion)
    }
    func testV50MigrationBackfillsStableSourceIDsOnLegacySettlementBindings() throws {
        let (url, db) = try open("v50-source-id-backfill")
        defer { cleanup(url) }
        let bytes = Data("legacy source bytes".utf8)
        let digest = NativeSHA256.hexDigest(bytes)
        try db.indexExternalFile(
            rootID: "legacy-work", relativePath: "legacy.md", kind: "md",
            size: Int64(bytes.count), modifiedAt: nil,
            contentDigest: digest, status: "present")
        let settlementID = "legacy-source-settlement"
        try rawExec(url, """
        INSERT INTO settlements(settlement_id) VALUES('\(settlementID)');
        """)
        try db.linkSettlementToExternalFile(
            settlementID: settlementID, binding: "source",
            rootID: "legacy-work", relativePath: "legacy.md")
        XCTAssertFalse(try rawText(url, """
        SELECT source_dependency_id FROM settlement_bindings
         WHERE settlement_id='\(settlementID)';
        """).isEmpty)

        // Simulate a v49 database: remove only the additive v50 structures and
        // schema markers from v50 onward. All old file rows and settlement_bindings remain intact.
        db.close()
        try rawExec(url, """
        DROP INDEX IF EXISTS idx_settlement_bindings_source_dependency;
        ALTER TABLE settlement_bindings DROP COLUMN source_dependency_id;
        DROP TABLE settlement_source_item_bindings;
        DROP TABLE external_source_items;
        DROP TABLE external_source_location_events;
        DROP TABLE external_source_dependencies;
        DELETE FROM schema_migrations WHERE version>=50;
        """)

        let migrated = try ESISDatabase(url: url, createIfNeeded: false)
        defer { migrated.close() }
        try migrated.runMigrations()
        XCTAssertEqual(try migrated.schemaVersion(), ESISDatabase.currentSchemaVersion)

        let stableID = try rawText(url, """
        SELECT source_dependency_id FROM settlement_bindings
         WHERE settlement_id='\(settlementID)';
        """)
        XCTAssertFalse(stableID.isEmpty, "legacy source binding gets a stable identity")
        XCTAssertEqual(
            try rawText(url, """
            SELECT COUNT(*) FROM settlement_bindings
             WHERE settlement_id='\(settlementID)' AND source_file_id IS NOT NULL;
            """), "1", "legacy path/file locator is preserved")
        let history = try migrated.externalSourceLocationHistory(dependencyID: stableID)
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history.first?.rootID, "legacy-work")
        XCTAssertEqual(history.first?.relativePath, "legacy.md")
        XCTAssertEqual(history.first?.action, "attach")
    }
}
