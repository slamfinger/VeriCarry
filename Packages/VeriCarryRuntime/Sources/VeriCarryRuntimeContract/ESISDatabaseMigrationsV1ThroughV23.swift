import Foundation
import CSQLite

extension ESISDatabase {
    /// Applies pending schema gates v1–v23 in order, each in its own transaction.
    func migrateV1ThroughV23IfNeeded() throws {
        if try schemaVersion() < 1 {
            try transaction {
                try rawExec( ESISDatabase.v1)
                try recordMigrationRow(1, "vericarry-es-is-v1")
            }
        }
        if try schemaVersion() < 2 {
            try transaction {
                try rawExec( ESISDatabase.v2)
                try recordMigrationRow(2, "vericarry-es-is-v2")
            }
        }
        if try schemaVersion() < 3 {
            try transaction {
                try rawExec( ESISDatabase.v3)
                try recordMigrationRow(3, "vericarry-es-is-v3")
            }
        }
        if try schemaVersion() < 4 {
            try transaction {
                try rawExec( """
                CREATE TABLE chat_messages(
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    role TEXT NOT NULL,
                    content TEXT NOT NULL,
                    model TEXT,
                    content_sha256 TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );
                CREATE INDEX idx_chat_messages_session ON chat_messages(session_id, id);
                """)
                try recordMigrationRow(4, "vericarry-chat-persistence-v4")
            }
        }
        if try schemaVersion() < 5 {
            try transaction {
                try rawExec( """
                CREATE TABLE file_contents(
                    root_id TEXT NOT NULL REFERENCES roots(root_id) ON DELETE CASCADE,
                    relative_path TEXT NOT NULL,
                    content_sha256 TEXT NOT NULL,
                    content TEXT NOT NULL,
                    settled_at TEXT NOT NULL,
                    PRIMARY KEY(root_id, relative_path)
                );
                """)
                try recordMigrationRow(5, "vericarry-file-content-settle-v5")
            }
        }
        if try schemaVersion() < 6 {
            try transaction {
                try rawExec( """
                CREATE TABLE retrieval_settlements(
                    demand_id TEXT PRIMARY KEY,
                    query TEXT NOT NULL,
                    root_ids TEXT NOT NULL,
                    inputs_digest TEXT NOT NULL,
                    result_sha256 TEXT NOT NULL,
                    result_json TEXT NOT NULL,
                    hit_count INTEGER NOT NULL,
                    status TEXT NOT NULL,
                    settled_at TEXT NOT NULL
                );
                """)
                try recordMigrationRow(6, "vericarry-demand-retrieval-settlement-v6")
            }
        }
        // Repair pass: a build shipped with the v4/v5/v6 gates out of order, so
        // MAX(version) moved straight to 6 and skipped the table creation for
        // chat_messages and file_contents. Those databases report v6 while the
        // tables are absent. Re-assert every later table idempotently.
        if try schemaVersion() < 7 {
            try transaction {
                try rawExec( """
                CREATE TABLE IF NOT EXISTS chat_messages(
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    role TEXT NOT NULL,
                    content TEXT NOT NULL,
                    model TEXT,
                    content_sha256 TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_chat_messages_session
                    ON chat_messages(session_id, id);
                CREATE TABLE IF NOT EXISTS file_contents(
                    root_id TEXT NOT NULL REFERENCES roots(root_id) ON DELETE CASCADE,
                    relative_path TEXT NOT NULL,
                    content_sha256 TEXT NOT NULL,
                    content TEXT NOT NULL,
                    settled_at TEXT NOT NULL,
                    PRIMARY KEY(root_id, relative_path)
                );
                CREATE TABLE IF NOT EXISTS retrieval_settlements(
                    demand_id TEXT PRIMARY KEY,
                    query TEXT NOT NULL,
                    root_ids TEXT NOT NULL,
                    inputs_digest TEXT NOT NULL,
                    result_sha256 TEXT NOT NULL,
                    result_json TEXT NOT NULL,
                    hit_count INTEGER NOT NULL,
                    status TEXT NOT NULL,
                    settled_at TEXT NOT NULL
                );
                """)
                try recordMigrationRow(7, "vericarry-schema-repair-v7")
            }
        }
        if try schemaVersion() < 8 {
            try transaction {
                try rawExec( ESISDatabase.v8Tables)
                for column in ESISDatabase.v8Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v8Indexes)
                try backfillCarrierObjectsV8()
                try recordMigrationRow(8, "vericarry-is-carrier-v8")
            }
        }
        if try schemaVersion() < 9 {
            try transaction {
                try rawExec( ESISDatabase.v9)
                for column in ESISDatabase.v9Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try recordMigrationRow(9, "vericarry-es-is-loop-v9")
            }
        }
        if try schemaVersion() < 10 {
            try transaction {
                try rawExec( ESISDatabase.v10)
                _ = try backfillSettleSummariesTx()
                try recordMigrationRow(10, "vericarry-settlement-summaries-v10")
            }
        }
        if try schemaVersion() < 11 {
            try transaction {
                try rawExec( ESISDatabase.v11)
                for column in ESISDatabase.v11SummaryColumns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try recordMigrationRow(11, "vericarry-settlement-consumption-v11")
            }
        }
        if try schemaVersion() < 12 {
            try transaction {
                for column in ESISDatabase.v12Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v12Indexes)
                try recordMigrationRow(12, "vericarry-snapshot-reference-v12")
            }
        }
        if try schemaVersion() < 13 {
            try transaction {
                for column in ESISDatabase.v13Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v13Indexes)
                try recordMigrationRow(13, "vericarry-managed-idempotency-v13")
            }
        }
        if try schemaVersion() < 14 {
            try transaction {
                try rawExec( ESISDatabase.v14)
                try recordMigrationRow(14, "vericarry-information-reuse-v14")
            }
        }
        if try schemaVersion() < 15 {
            try transaction {
                for column in ESISDatabase.v15Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v15Indexes)
                try recordMigrationRow(15, "vericarry-chat-turn-eligibility-v15")
            }
        }
        if try schemaVersion() < 16 {
            try transaction {
                for column in ESISDatabase.v16Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v16Indexes)
                try recordMigrationRow(16, "vericarry-external-turn-provenance-v16")
            }
        }
        if try schemaVersion() < 17 {
            try transaction {
                try rawExec( ESISDatabase.v17Tables)
                for column in ESISDatabase.v17Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v17Indexes)
                try recordMigrationRow(17, "vericarry-settlement-source-identity-v17")
            }
        }
        if try schemaVersion() < 18 {
            try transaction {
                for column in ESISDatabase.v18Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try recordMigrationRow(18, "vericarry-es-tokenizer-identity-v18")
            }
        }
        if try schemaVersion() < 19 {
            try transaction {
                for column in ESISDatabase.v19Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try recordMigrationRow(19, "vericarry-es-graph-ownership-v19")
            }
        }
        if try schemaVersion() < 20 {
            try transaction {
                // Historical InformationLoop rows stored an opaque demand hash,
                // so their source paths cannot be identified selectively. Mark
                // those rows for conservative invalidation; v2 rows are explicit.
                try rawExec( """
                UPDATE retrieval_settlements
                SET inputs_digest='legacy-v1:' || inputs_digest
                WHERE inputs_digest NOT LIKE '{%'
                  AND inputs_digest NOT LIKE 'v2:%'
                  AND inputs_digest NOT LIKE 'legacy-v1:%';
                """)
                try recordMigrationRow(20, "vericarry-retrieval-input-basis-version-v20")
            }
        }
        if try schemaVersion() < 21 {
            try transaction {
                // v2 added these two columns with `ALTER TABLE ... ADD COLUMN` and
                // no DEFAULT, and `insertExecutionStateRow` never listed
                // checkpoint_ids_json, so a NULL here is a legacy write, not
                // corruption. readGraph() fails closed on NULL, so rewrite each
                // list from the authoritative `checkpoints` rows for that state and
                // fall back to the serialized empty collection. Blank or malformed
                // values are deliberately left alone: they stay corruption.
                // The ordering is explicit rather than left to the scan, so the
                // rebuilt list matches the `created_at` order readGraph() gives the
                // checkpoints it joins to, whatever physical order the rows live in.
                try rawExec( """
                UPDATE execution_states
                SET checkpoint_ids_json = COALESCE(
                        (SELECT json_group_array(ordered.checkpoint_id)
                           FROM (SELECT checkpoint_id, created_at
                                   FROM checkpoints
                                  WHERE checkpoints.state_id = execution_states.state_id
                                  ORDER BY created_at, checkpoint_id) AS ordered),
                        '[]')
                WHERE checkpoint_ids_json IS NULL;
                UPDATE execution_states
                SET prefix_json = '[]'
                WHERE prefix_json IS NULL;
                """)
                try recordMigrationRow(21, "vericarry-es-legacy-null-graph-columns-v21")
            }
        }
        if try schemaVersion() < 22 {
            try transaction {
                // The two producers of dependency_edges (advancement and
                // consumption) already guard with NOT EXISTS; the public
                // addDependency did not, so a caller repeating a pair could
                // inflate the graph. Collapse the historical duplicates first,
                // then let the constraint hold for every future writer.
                try rawExec( """
                DELETE FROM dependency_edges
                WHERE edge_id NOT IN (
                    SELECT MIN(edge_id) FROM dependency_edges
                    GROUP BY from_settlement, to_settlement, kind
                );
                CREATE UNIQUE INDEX IF NOT EXISTS idx_dependency_edges_unique
                    ON dependency_edges(from_settlement, to_settlement, kind);
                """)
                // Invalidation recorded when a row stopped being eligible but
                // never why. The cause is what makes "typed invalidation" a
                // statement about the data rather than about our intentions.
                if try !columnExists("settlements", "invalidated_cause") {
                    try rawExec( """
                    ALTER TABLE settlements ADD COLUMN invalidated_cause TEXT;
                    """)
                }
                try recordMigrationRow(22, "vericarry-dependency-edge-unique-v22")
            }
        }
        if try schemaVersion() < 23 {
            try transaction {
                // Sealed content and dynamic validity are two axes. A settlement
                // row carries only sealed content and provenance; validity is an
                // append-only event ledger, and the current value is derived from
                // it. Nothing rewrites a settlement to record that its evidence
                // moved, and a settlement that was never invalidated carries one
                // 'valid' event and no invalid one.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS settlement_validity_events(
                    event_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    settlement_id TEXT NOT NULL,
                    validity TEXT NOT NULL,
                    cause TEXT,
                    recorded_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_settlement_validity_events_settlement
                    ON settlement_validity_events(settlement_id, event_id);
                INSERT INTO settlement_validity_events(
                    settlement_id, validity, cause, recorded_at)
                SELECT settlement_id, 'valid', NULL, settled_at FROM settlements
                 WHERE NOT EXISTS (
                    SELECT 1 FROM settlement_validity_events e
                     WHERE e.settlement_id = settlements.settlement_id);
                """)
                // A database whose tables were rebuilt out of order may have
                // skipped v3 and never gained the columns at all; there is
                // nothing to migrate from in that case.
                if try columnExists("settlements", "validity") {
                    let hasAt = try columnExists("settlements", "invalidated_at")
                    let hasCause = try columnExists("settlements", "invalidated_cause")
                    let at = hasAt ? "ifnull(invalidated_at, settled_at)" : "settled_at"
                    let cause = hasCause ? "invalidated_cause" : "NULL"
                    try rawExec( """
                    INSERT INTO settlement_validity_events(
                        settlement_id, validity, cause, recorded_at)
                    SELECT settlement_id, 'invalid', \(cause), \(at)
                      FROM settlements WHERE validity = 'invalid';
                    """)
                }
                try rawExec( """
                CREATE VIEW IF NOT EXISTS settlement_current_validity AS
                SELECT s.settlement_id,
                       ifnull(v.validity, 'valid') AS validity,
                       CASE WHEN v.validity = 'invalid'
                            THEN v.recorded_at END AS invalidated_at,
                       CASE WHEN v.validity = 'invalid'
                            THEN v.cause END AS invalidated_cause
                  FROM settlements s
                  LEFT JOIN settlement_validity_events v
                    ON v.event_id = (
                        SELECT MAX(e.event_id) FROM settlement_validity_events e
                         WHERE e.settlement_id = s.settlement_id);
                """)
                // No second source of truth: the columns go away once their
                // contents live in the ledger. The old index references the
                // column, so it must be dropped first.
                try rawExec( "DROP INDEX IF EXISTS idx_settlements_validity;")
                for column in ["validity", "invalidated_at", "invalidated_cause"] {
                    if try columnExists("settlements", column) {
                        try Self.rawExec(
                            handle, "ALTER TABLE settlements DROP COLUMN \(column);")
                    }
                }
                try recordMigrationRow(23, "vericarry-settlement-validity-ledger-v23")
            }
        }
    }
}
