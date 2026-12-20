import Foundation
import CSQLite

extension ESISDatabase {
    /// Applies pending schema gates v47–v69 in order, each in its own transaction.
    func migrateV47ThroughV69IfNeeded() throws {
        if try schemaVersion() < 47 {
            try transaction {
                for column in ESISDatabase.v47Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v47Indexes)
                try rawExec( ESISDatabase.v47Tables)
                try recordMigrationRow(47, "vericarry-mcp-client-identity-v47")
            }
        }
        if try schemaVersion() < 48 {
            try transaction {
                // Recover bearer ownership from the server-generated MCP session
                // prefix before assigning truly legacy/local rows to owner.
                try rawExec( """
                UPDATE information_demands
                   SET client_identity_id=lower(substr(session_id, 5, 64))
                 WHERE client_identity_id IS NULL
                   AND session_id LIKE 'mcp-%'
                   AND length(session_id) >= 69
                   AND substr(session_id, 69, 1) = '-'
                   AND substr(session_id, 5, 64) NOT GLOB '*[^0-9a-f]*';
                UPDATE execution_states
                   SET client_identity_id=(
                       SELECT d.client_identity_id FROM information_demands d
                        WHERE d.state_id=execution_states.state_id
                          AND d.client_identity_id IS NOT NULL
                        ORDER BY d.created_at DESC, d.demand_id DESC LIMIT 1)
                 WHERE client_identity_id IS NULL
                   AND EXISTS (
                       SELECT 1 FROM information_demands d
                        WHERE d.state_id=execution_states.state_id
                          AND d.client_identity_id IS NOT NULL);
                UPDATE execution_states
                   SET client_identity_id='owner'
                 WHERE client_identity_id IS NULL;
                UPDATE information_demands
                   SET client_identity_id='owner'
                 WHERE client_identity_id IS NULL;

                -- A historical bearer digest recovered from an MCP session is
                -- still the same client capability. Restore a missing registry
                -- row so its old token can reconnect. INSERT OR IGNORE preserves
                -- an explicit revoked_at value; migration must never reactivate
                -- a client that was deliberately revoked.
                INSERT OR IGNORE INTO mcp_client_identities(
                    client_identity_id, created_at, revoked_at)
                SELECT DISTINCT recovered.client_identity_id, CURRENT_TIMESTAMP, NULL
                  FROM (
                      SELECT client_identity_id FROM information_demands
                      UNION
                      SELECT client_identity_id FROM execution_states
                  ) AS recovered
                 WHERE recovered.client_identity_id IS NOT NULL
                   AND recovered.client_identity_id <> 'owner'
                   AND length(recovered.client_identity_id) = 64
                   AND lower(recovered.client_identity_id) = recovered.client_identity_id
                   AND recovered.client_identity_id NOT GLOB '*[^0-9a-f]*';
                """)
                // Project notes are append-only. Preserve every provider note and
                // create one owner-scoped projection from the latest local notes.
                for baseKind in ["brief", "digest"] {
                    let sourceKinds = [
                        baseKind, "\(baseKind)@codex",
                        "\(baseKind)@zcode", "\(baseKind)@qoder",
                    ]
                    var sections: [String] = []
                    for sourceKind in sourceKinds {
                        if let note = try currentProjectNote(kind: sourceKind),
                           !note.claim.isEmpty {
                            sections.append("[\(sourceKind)]\n\(note.claim)")
                        }
                    }
                    guard !sections.isEmpty else { continue }
                    let claim = sections.joined(separator: "\n\n")
                    let ownerKind = "\(baseKind)@owner"
                    let objectID = try ensureObject(Data(claim.utf8))
                    let current = try currentProjectNote(kind: ownerKind)
                    guard current?.objectID != objectID else { continue }
                    try execBinding("""
                    INSERT INTO project_notes(
                        note_id, kind, claim, supersedes, object_id, recorded_at)
                    VALUES(?,?,?,?,?,?);
                    """) { stmt in
                        try bind(stmt, 1, UUID().uuidString)
                        try bind(stmt, 2, ownerKind)
                        try bind(stmt, 3, claim)
                        try bind(stmt, 4, current?.noteID)
                        try bind(stmt, 5, objectID)
                        try bind(stmt, 6, Self.stamp(Date()))
                    }
                }
                try recordMigrationRow(48, "vericarry-local-agent-owner-namespace-v48")
            }
        }
        if try schemaVersion() < 49 {
            try transaction {
                // v49: two note namespaces remain — `@owner` for all first-party
                // local work, `@<64-hex bearer digest>` for an external MCP
                // client. Scope-less kinds and the per-provider twins are
                // pre-release development residue: fold each base kind's newest
                // judgement into @owner, then retire the legacy rows. Chat and
                // turn-digest history is deliberately left alone.
                let legacySuffixes = ["@codex", "@zcode", "@qoder"]
                var baseKinds = Set<String>()
                let kindsStmt = try prepare("SELECT DISTINCT kind FROM project_notes;")
                defer { sqlite3_finalize(kindsStmt) }
                while try stepRowOrDone(kindsStmt) {
                    let kind = String(cString: sqlite3_column_text(kindsStmt, 0))
                    if let at = kind.firstIndex(of: "@") {
                        if legacySuffixes.contains(String(kind[at...])) {
                            baseKinds.insert(String(kind[..<at]))
                        }
                    } else {
                        baseKinds.insert(kind)
                    }
                }
                for base in baseKinds.sorted() {
                    let ownerKind = "\(base)@owner"
                    var winner: ProjectNote?
                    for candidate in [base, ownerKind] + legacySuffixes.map({ base + $0 }) {
                        guard let note = try currentProjectNote(kind: candidate),
                              !note.claim.isEmpty,
                              let stamp = Double(note.recordedAt)
                        else { continue }
                        if let best = winner, (Double(best.recordedAt) ?? 0) >= stamp {
                            continue
                        }
                        winner = note
                    }
                    guard let winner, winner.kind != ownerKind else { continue }
                    let current = try currentProjectNote(kind: ownerKind)
                    let objectID = try ensureObject(Data(winner.claim.utf8))
                    guard current?.objectID != objectID else { continue }
                    try execBinding("""
                    INSERT INTO project_notes(
                        note_id, kind, claim, supersedes, object_id, recorded_at)
                    VALUES(?,?,?,?,?,?);
                    """) { stmt in
                        try bind(stmt, 1, UUID().uuidString)
                        try bind(stmt, 2, ownerKind)
                        try bind(stmt, 3, winner.claim)
                        try bind(stmt, 4, current?.noteID)
                        try bind(stmt, 5, objectID)
                        try bind(stmt, 6, Self.stamp(Date()))
                    }
                }
                try rawExec("""
                DELETE FROM project_notes
                 WHERE kind NOT LIKE '%@%'
                    OR kind LIKE '%@codex'
                    OR kind LIKE '%@zcode'
                    OR kind LIKE '%@qoder';
                """)
                try recordMigrationRow(49, "vericarry-owner-only-note-namespaces-v49")
            }
        }

        if try schemaVersion() < 50 {
            try transaction {
                try rawExec("""
                CREATE TABLE IF NOT EXISTS external_source_dependencies(
                    dependency_id TEXT PRIMARY KEY,
                    created_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS external_source_location_events(
                    event_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    dependency_id TEXT NOT NULL
                        REFERENCES external_source_dependencies(dependency_id),
                    root_id TEXT NOT NULL,
                    relative_path TEXT NOT NULL,
                    content_digest TEXT,
                    action TEXT NOT NULL CHECK(action IN ('attach','detach')),
                    reason TEXT NOT NULL,
                    recorded_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_external_source_location_path
                    ON external_source_location_events(root_id, relative_path, event_id DESC);
                CREATE INDEX IF NOT EXISTS idx_external_source_location_dependency
                    ON external_source_location_events(dependency_id, event_id DESC);
                CREATE TABLE IF NOT EXISTS external_source_items(
                    source_item_id TEXT PRIMARY KEY,
                    dependency_id TEXT NOT NULL
                        REFERENCES external_source_dependencies(dependency_id),
                    item_key TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    UNIQUE(dependency_id, item_key)
                );
                CREATE TABLE IF NOT EXISTS settlement_source_item_bindings(
                    binding_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    settlement_id TEXT NOT NULL REFERENCES settlements(settlement_id),
                    dependency_id TEXT NOT NULL
                        REFERENCES external_source_dependencies(dependency_id),
                    source_item_id TEXT NOT NULL REFERENCES external_source_items(source_item_id),
                    item_content_address TEXT NOT NULL REFERENCES is_objects(object_id),
                    item_digest TEXT NOT NULL,
                    item_keyword TEXT NOT NULL,
                    item_locator TEXT NOT NULL,
                    revision INTEGER NOT NULL CHECK(revision >= 1),
                    recorded_at TEXT NOT NULL,
                    UNIQUE(settlement_id, source_item_id)
                );
                CREATE INDEX IF NOT EXISTS idx_settlement_source_item_settlement
                    ON settlement_source_item_bindings(settlement_id);
                CREATE INDEX IF NOT EXISTS idx_settlement_source_item_dependency
                    ON settlement_source_item_bindings(dependency_id, source_item_id);
                CREATE TRIGGER IF NOT EXISTS external_source_dependencies_append_only_update
                    BEFORE UPDATE ON external_source_dependencies BEGIN
                        SELECT RAISE(ABORT, 'external source identity is immutable');
                    END;
                CREATE TRIGGER IF NOT EXISTS external_source_dependencies_append_only_delete
                    BEFORE DELETE ON external_source_dependencies BEGIN
                        SELECT RAISE(ABORT, 'external source identity is immutable');
                    END;
                CREATE TRIGGER IF NOT EXISTS external_source_location_events_append_only_update
                    BEFORE UPDATE ON external_source_location_events BEGIN
                        SELECT RAISE(ABORT, 'external source location history is append-only');
                    END;
                CREATE TRIGGER IF NOT EXISTS external_source_location_events_append_only_delete
                    BEFORE DELETE ON external_source_location_events BEGIN
                        SELECT RAISE(ABORT, 'external source location history is append-only');
                    END;
                CREATE TRIGGER IF NOT EXISTS external_source_items_append_only_update
                    BEFORE UPDATE ON external_source_items BEGIN
                        SELECT RAISE(ABORT, 'external source item identity is immutable');
                    END;
                CREATE TRIGGER IF NOT EXISTS external_source_items_append_only_delete
                    BEFORE DELETE ON external_source_items BEGIN
                        SELECT RAISE(ABORT, 'external source item identity is immutable');
                    END;
                CREATE TRIGGER IF NOT EXISTS settlement_source_item_bindings_append_only_update
                    BEFORE UPDATE ON settlement_source_item_bindings BEGIN
                        SELECT RAISE(ABORT, 'settlement source item bindings are append-only');
                    END;
                CREATE TRIGGER IF NOT EXISTS settlement_source_item_bindings_append_only_delete
                    BEFORE DELETE ON settlement_source_item_bindings BEGIN
                        SELECT RAISE(ABORT, 'settlement source item bindings are append-only');
                    END;
                """)
                try backfillExtSourceDepsV50()
                if try columnExists("settlement_bindings", "source_dependency_id") == false {
                    try rawExec("""
                    ALTER TABLE settlement_bindings
                        ADD COLUMN source_dependency_id TEXT
                        REFERENCES external_source_dependencies(dependency_id);
                    """)
                }
                try rawExec("""
                CREATE INDEX IF NOT EXISTS idx_settlement_bindings_source_dependency
                    ON settlement_bindings(source_dependency_id)
                    WHERE source_dependency_id IS NOT NULL;
                UPDATE settlement_bindings
                   SET source_dependency_id=(
                       SELECT l.dependency_id
                         FROM external_files f
                         JOIN external_source_location_events l
                           ON l.root_id=f.root_id AND l.relative_path=f.relative_path
                        WHERE f.file_id=settlement_bindings.source_file_id
                          AND l.action='attach'
                        ORDER BY l.event_id DESC LIMIT 1)
                 WHERE source_file_id IS NOT NULL;
                """)
                try recordMigrationRow(50, "vericarry-stable-external-source-dependencies-v50")
            }
        }

        if try schemaVersion() < 51 {
            try transaction {
                if try columnExists("execution_states", "branch_id") == false {
                    try rawExec("ALTER TABLE execution_states ADD COLUMN branch_id TEXT;")
                }
                try rawExec("""
                WITH RECURSIVE branch_members(state_id, branch_id) AS (
                    SELECT state_id, state_id
                      FROM execution_states
                     WHERE parent_id IS NULL
                    UNION
                    SELECT child.state_id, parent.branch_id
                      FROM execution_states child
                      JOIN branch_members parent ON child.parent_id=parent.state_id
                )
                UPDATE execution_states
                   SET branch_id=COALESCE(
                       (SELECT branch_members.branch_id FROM branch_members
                         WHERE branch_members.state_id=execution_states.state_id),
                       state_id)
                 WHERE branch_id IS NULL;
                """)
                if try columnExists("dependency_edges", "dependency_scope") == false {
                    try rawExec("""
                    ALTER TABLE dependency_edges
                        ADD COLUMN dependency_scope TEXT NOT NULL DEFAULT 'shared_base'
                        CHECK(dependency_scope IN ('shared_base','branch_local'));
                    """)
                }
                if try columnExists("dependency_edges", "branch_id") == false {
                    try rawExec("ALTER TABLE dependency_edges ADD COLUMN branch_id TEXT;")
                }
                try rawExec("""
                CREATE INDEX IF NOT EXISTS idx_dependency_edges_scope_branch
                    ON dependency_edges(dependency_scope, branch_id, to_settlement);
                """)
                try recordMigrationRow(51, "vericarry-es-branch-scoped-dependency-edges-v51")
            }
        }

        if try schemaVersion() < 52 {
            try transaction {
                try normalizeProjectNoteKindsV52()
                try recordMigrationRow(52, "vericarry-project-note-kind-normalization-v52")
            }
        }

        if try schemaVersion() < 53 {
            try transaction {
                // Retrieval settlements are echoes of search results, not
                // first-class settled objects. Stop registering them in the
                // search projection. Existing map rows and FTS postings are
                // left for the separately authorized rebuild + VACUUM.
                try rawExec( """
                DROP TRIGGER IF EXISTS is_fts_retrieval_ai;
                DROP TRIGGER IF EXISTS is_fts_retrieval_au;
                """)
                try recordMigrationRow(53, "vericarry-retrieval-echo-not-searchable-v53")
            }
        }

        if try schemaVersion() < 54 {
            try transaction {
                // An IS_RETRIEVAL settlement is the ES-visible mirror of a
                // search result; its payload is an echo, not a first-class
                // settled object. v53 stopped the retrieval triggers; this
                // stops the bridge settlement from registering the same echo
                // through the settlements triggers. Existing map rows and FTS
                // postings stay for the separately authorized rebuild + VACUUM.
                try rawExec( """
                DROP TRIGGER IF EXISTS is_fts_settlements_ai;
                DROP TRIGGER IF EXISTS is_fts_settlements_au;
                CREATE TRIGGER is_fts_settlements_ai
                AFTER INSERT ON settlements BEGIN
                    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
                    SELECT o.rowid, o.object_id FROM is_objects o
                     WHERE o.object_id = new.payload_object_id
                       AND ifnull(new.validation_status,'') <> 'IS_RETRIEVAL';
                END;
                CREATE TRIGGER is_fts_settlements_au
                AFTER UPDATE OF payload_object_id ON settlements BEGIN
                    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
                    SELECT o.rowid, o.object_id FROM is_objects o
                     WHERE o.object_id = new.payload_object_id
                       AND ifnull(new.validation_status,'') <> 'IS_RETRIEVAL';
                    DELETE FROM is_search_indexed
                     WHERE object_id = old.payload_object_id
                       AND old.payload_object_id IS NOT NULL
                       AND NOT EXISTS (SELECT 1 FROM settlements s
                                        WHERE s.payload_object_id = old.payload_object_id)
                       AND NOT EXISTS (SELECT 1 FROM settlement_summaries s
                                        WHERE s.summary_object_id = old.payload_object_id)
                       AND NOT EXISTS (SELECT 1 FROM retrieval_settlements r
                                        WHERE r.result_object_id = old.payload_object_id);
                END;
                """)
                try recordMigrationRow(54, "vericarry-is-retrieval-settlement-not-searchable-v54")
            }
        }

        if try schemaVersion() < 55 {
            try transaction {
                try rawExec("""
                CREATE TABLE IF NOT EXISTS topic_chains(
                    topic_id TEXT PRIMARY KEY,
                    scope TEXT NOT NULL,
                    client_identity_id TEXT NOT NULL,
                    genesis_key TEXT NOT NULL,
                    title TEXT NOT NULL,
                    defining_paragraph_object_id TEXT NOT NULL REFERENCES is_objects(object_id),
                    initial_question TEXT,
                    reconstructed INTEGER NOT NULL DEFAULT 0 CHECK(reconstructed IN (0,1)),
                    created_at TEXT NOT NULL,
                    UNIQUE(scope, client_identity_id, genesis_key)
                );
                CREATE TABLE IF NOT EXISTS topic_aliases(
                    alias_id TEXT PRIMARY KEY,
                    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
                    alias_key TEXT NOT NULL,
                    alias TEXT NOT NULL,
                    recorded_at TEXT NOT NULL,
                    UNIQUE(topic_id, alias_key)
                );
                CREATE TABLE IF NOT EXISTS topic_segments(
                    segment_id TEXT PRIMARY KEY,
                    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
                    parent_segment_id TEXT REFERENCES topic_segments(segment_id),
                    segment_ordinal INTEGER NOT NULL CHECK(segment_ordinal > 0),
                    opening_event_key TEXT NOT NULL,
                    opened_at TEXT NOT NULL,
                    UNIQUE(topic_id, segment_ordinal),
                    UNIQUE(topic_id, opening_event_key)
                );
                CREATE TABLE IF NOT EXISTS topic_events(
                    event_id TEXT PRIMARY KEY,
                    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
                    segment_id TEXT NOT NULL REFERENCES topic_segments(segment_id),
                    event_key TEXT NOT NULL,
                    kind TEXT NOT NULL CHECK(kind IN ('genesis','segment_opened','fork_point')),
                    payload_object_id TEXT REFERENCES is_objects(object_id),
                    recorded_at TEXT NOT NULL,
                    UNIQUE(topic_id, event_key)
                );
                CREATE TABLE IF NOT EXISTS topic_deltas(
                    delta_id TEXT PRIMARY KEY,
                    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
                    segment_id TEXT NOT NULL REFERENCES topic_segments(segment_id),
                    delta_key TEXT NOT NULL,
                    sequence INTEGER NOT NULL CHECK(sequence > 0),
                    kind TEXT NOT NULL,
                    payload_object_id TEXT NOT NULL REFERENCES is_objects(object_id),
                    source_refs_object_id TEXT REFERENCES is_objects(object_id),
                    semantics_object_id TEXT REFERENCES is_objects(object_id),
                    recorded_at TEXT NOT NULL,
                    UNIQUE(topic_id, delta_key),
                    UNIQUE(topic_id, sequence)
                );
                CREATE TABLE IF NOT EXISTS topic_assignments(
                    assignment_id TEXT PRIMARY KEY,
                    topic_id TEXT REFERENCES topic_chains(topic_id),
                    segment_id TEXT REFERENCES topic_segments(segment_id),
                    scope TEXT NOT NULL,
                    client_identity_id TEXT NOT NULL,
                    assignment_key TEXT NOT NULL,
                    session_id TEXT NOT NULL,
                    request_id TEXT,
                    state_id TEXT,
                    settlement_id TEXT,
                    window_id TEXT,
                    semantics_object_id TEXT NOT NULL REFERENCES is_objects(object_id),
                    assignment TEXT NOT NULL CHECK(assignment IN ('assigned','non-topic','unassigned','ambiguous')),
                    method TEXT NOT NULL,
                    source_refs_object_id TEXT REFERENCES is_objects(object_id),
                    recorded_at TEXT NOT NULL,
                    UNIQUE(scope, client_identity_id, assignment_key)
                );
                CREATE INDEX IF NOT EXISTS idx_topic_segments_tail
                    ON topic_segments(topic_id, segment_ordinal DESC);
                CREATE INDEX IF NOT EXISTS idx_topic_events_segment
                    ON topic_events(topic_id, segment_id, recorded_at);
                CREATE INDEX IF NOT EXISTS idx_topic_deltas_segment
                    ON topic_deltas(topic_id, segment_id, sequence);
                CREATE INDEX IF NOT EXISTS idx_topic_assignments_topic
                    ON topic_assignments(topic_id, recorded_at);
                CREATE TRIGGER IF NOT EXISTS topic_chains_no_update BEFORE UPDATE ON topic_chains BEGIN
                    SELECT RAISE(ABORT, 'topic genesis is immutable'); END;
                CREATE TRIGGER IF NOT EXISTS topic_chains_no_delete BEFORE DELETE ON topic_chains BEGIN
                    SELECT RAISE(ABORT, 'topic genesis is immutable'); END;
                CREATE TRIGGER IF NOT EXISTS topic_aliases_no_update BEFORE UPDATE ON topic_aliases BEGIN
                    SELECT RAISE(ABORT, 'topic aliases are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_aliases_no_delete BEFORE DELETE ON topic_aliases BEGIN
                    SELECT RAISE(ABORT, 'topic aliases are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_segments_no_update BEFORE UPDATE ON topic_segments BEGIN
                    SELECT RAISE(ABORT, 'topic segments are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_segments_no_delete BEFORE DELETE ON topic_segments BEGIN
                    SELECT RAISE(ABORT, 'topic segments are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_events_no_update BEFORE UPDATE ON topic_events BEGIN
                    SELECT RAISE(ABORT, 'topic events are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_events_no_delete BEFORE DELETE ON topic_events BEGIN
                    SELECT RAISE(ABORT, 'topic events are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_deltas_no_update BEFORE UPDATE ON topic_deltas BEGIN
                    SELECT RAISE(ABORT, 'topic deltas are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_deltas_no_delete BEFORE DELETE ON topic_deltas BEGIN
                    SELECT RAISE(ABORT, 'topic deltas are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_assignments_no_update BEFORE UPDATE ON topic_assignments BEGIN
                    SELECT RAISE(ABORT, 'topic assignments are append-only'); END;
                CREATE TRIGGER IF NOT EXISTS topic_assignments_no_delete BEFORE DELETE ON topic_assignments BEGIN
                    SELECT RAISE(ABORT, 'topic assignments are append-only'); END;
                """)
                try recordMigrationRow(55, "vericarry-topic-chain-v55")
            }
        }

        if try schemaVersion() < 56 {
            try transaction {
                // `lane` splits model and mechanical lanes: mechanical makes zero model
                // calls, so it cannot share one model value with the model lane.
                // `source_route` stores this answer's model id, copied from the session
                // row's model column. Rows without it stay NULL: do not fabricate
                // what cannot be recovered. No `local:` / `cloud:` prefix is added:
                // cloud is model name, local is org/name, and presence of `/` is the
                // routing criterion. Prefix rows stay as-is; append, never rewrite.
                if try !columnExists("turn_digests", "lane") {
                    try rawExec("ALTER TABLE turn_digests ADD COLUMN lane TEXT;")
                }
                if try !columnExists("turn_digests", "source_route") {
                    try rawExec("ALTER TABLE turn_digests ADD COLUMN source_route TEXT;")
                }
                try recordMigrationRow(56, "vericarry-turn-digest-attribution-v56")
            }
        }

        if try schemaVersion() < 57 {
            try transaction {
                if try !columnExists("chat_turn_ledger", "question_sha256") {
                    try rawExec("ALTER TABLE chat_turn_ledger ADD COLUMN question_sha256 TEXT;")
                }
                try rawExec("""
                    CREATE UNIQUE INDEX IF NOT EXISTS idx_chat_turn_ledger_request
                        ON chat_turn_ledger(session_id, request_id);
                    CREATE TABLE IF NOT EXISTS turn_dispositions (
                        session_id TEXT NOT NULL,
                        request_id TEXT NOT NULL,
                        source_turn_index INTEGER,
                        canonical_turn_index INTEGER,
                        disposition TEXT NOT NULL,
                        basis TEXT NOT NULL,
                        evidence TEXT,
                        created_at TEXT NOT NULL,
                        PRIMARY KEY(session_id, request_id)
                    );
                    """)
                let polluted: [(String, Int, Int)] = [
                    ("codex-01a1a22a-f985-7d20-b5ff-5df099f73d06", 31256, 31257),
                    ("codex-01a1b5b1-a9a6-75a1-b47f-091f8f6daa05", 1209617, 1209689),
                    ("codex-01a1dbc5-feb8-7851-b8b8-9ffff000d986", 20261116, 20261134),
                ]
                let timestamp = Self.stamp(Date())
                for (sessionID, first, last) in polluted {
                    try execBinding("""
                    INSERT OR IGNORE INTO turn_dispositions(
                        session_id, request_id, source_turn_index,
                        disposition, basis, evidence, created_at)
                    SELECT session_id, request_id, turn_index,
                           'legacy_turn_index', 'client_supplied_turn_index',
                           'v57 preserve history and exclude from active statistics',
                           ?
                      FROM chat_turn_ledger
                     WHERE session_id=? AND turn_index BETWEEN ? AND ?;
                    """) { stmt in
                        try bind(stmt, 1, timestamp)
                        try bind(stmt, 2, sessionID)
                        try bind(stmt, 3, Int64(first))
                        try bind(stmt, 4, Int64(last))
                    }
                }
                try recordMigrationRow(57, "vericarry-server-turn-settlement-v57")
            }
        }

        if try schemaVersion() < 58 {
            try transaction {
                // The settlement payload's JSON wrapper enters the search projection; the
                // same fact body, another content-addressed is_objects row, does not.
                // insertNativeSettleRows registers new settlements by same rule;
                // projection is derived; backfill adds and rewrites no object bytes.
                _ = try backfillSettlementFactBodies()
                try recordMigrationRow(58, "vericarry-settlement-fact-body-v58")
            }
        }

        if try schemaVersion() < 59 {
            try transaction {
                // `project_notes` body is absent from search projection, so a brief or
                // status write cannot be found in `is_search`: the judgment is written
                // but cannot be read back. Entries are backfilled; new ones register by
                // payload trigger; projection derived, changes no object bytes or note
                try rawExec(ESISDatabase.projectNoteSearchProjectionV59)
                try recordMigrationRow(59, "vericarry-project-note-search-v59")
            }
        }

        if try schemaVersion() < 60 {
            try transaction {
                // Element-key digest: one row per assistant/tool element, keyed by
                // sha256(role + 0x1e + sha256(text)). Identical element bytes on each
                // resend keeps key and digest unchanged; replacement rewrites no prefix
                //
                // Why not a question key: tool-leg bytes do not fold into a question, so
                // covered can never catch ledger. Element keys keep ledger and digest
                // one-to-one, so the gap is zero by construction.
                //
                // Only the digest is stored; source text remains in chat_messages and
                // client array. Dropping table rolls back all and leaves ES/IS intact.
                //
                // Retired at v69: the fold is a pure function of the request array,
                // so nothing reads or writes this table any more. This block stays
                // as migration history only; do not add writers back.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS element_digests(
                    session_id TEXT NOT NULL,
                    element_key TEXT NOT NULL,
                    role TEXT NOT NULL,
                    text_sha256 TEXT NOT NULL,
                    digest TEXT NOT NULL,
                    bytes_in INTEGER NOT NULL,
                    bytes_out INTEGER NOT NULL,
                    lane TEXT NOT NULL DEFAULT 'mechanical',
                    created_at TEXT NOT NULL,
                    PRIMARY KEY(session_id, element_key)
                );
                CREATE INDEX IF NOT EXISTS element_digests_text
                    ON element_digests(session_id, text_sha256);
                """)
                try recordMigrationRow(60, "vericarry-element-digests-v60")
            }
        }

        if try schemaVersion() < 61 {
            // Shape probe rows live in the database: the tool layer otherwise has no
            // home. Ledger, digest, and settlement have tables, but tool elements live
            // only in request arrays; `chat_messages` has only user/assistant roles.
            // A table beside other records makes evidence queryable with one SQL
            // statement, without a second tool.
            try transaction {
                try rawExec( """
                CREATE TABLE IF NOT EXISTS prompt_shapes(
                    shape_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id TEXT NOT NULL,
                    recorded_at TEXT NOT NULL,
                    model TEXT,
                    window_tokens INTEGER,
                    messages INTEGER NOT NULL,
                    chars INTEGER NOT NULL,
                    live_elements INTEGER NOT NULL,
                    known_elements INTEGER NOT NULL,
                    dropped INTEGER NOT NULL,
                    replaced INTEGER NOT NULL,
                    prev_missing INTEGER,
                    prev_live INTEGER,
                    reset INTEGER NOT NULL DEFAULT 0,
                    first_user TEXT,
                    window_start INTEGER,
                    window_end INTEGER,
                    items_json TEXT NOT NULL,
                    roles_json TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS prompt_shapes_session
                    ON prompt_shapes(session_id, recorded_at);
                """)
                try rawExec( """
                CREATE VIEW IF NOT EXISTS prompt_shape_view AS
                SELECT session_id, recorded_at, model, window_tokens, messages, chars,
                       CASE WHEN window_tokens > 0
                            THEN round(chars * 100.0 / (window_tokens * 2.0), 3)
                            ELSE NULL END AS fill_pct,
                       live_elements, replaced, dropped, prev_missing, reset, first_user
                FROM prompt_shapes ORDER BY recorded_at;
                """)
                try recordMigrationRow(61, "vericarry-prompt-shapes-v61")
            }
        }

        if try schemaVersion() < 62 {
            // A leg (tool call or tool result) needs identity in the volatile table.
            //
            // A table of folded items alone cannot answer which leg entered a request
            // or which call it belongs to. Leg identity is `call_id` + `name`: a
            // `tool_call` and its `tool_result` match by `call_id`, and the result
            // body's sha is the object the dependency edge points to. These columns
            // fit the same volatile table; dropping it remains a full rollback.
            try transaction {
                for (column, type) in [
                    ("call_id", "TEXT"), ("name", "TEXT"), ("kind", "TEXT"),
                ] where try !columnExists("element_digests", column) {
                    try rawExec(
                        "ALTER TABLE element_digests ADD COLUMN \(column) \(type);")
                }
                try recordMigrationRow(62, "vericarry-element-leg-identity-v62")
            }
        }

        if try schemaVersion() < 63 {
            // Two correlated subqueries in the search projection lack indexes.
            //
            // `forEachSearchableObjectRow`'s SELECT has two row-evaluated subqueries:
            // the object's latest judgment, `MAX(q.rowid) WHERE q.object_id=?`, and
            // whether it is superseded, `EXISTS(... WHERE q.supersedes=?)`. With only
            // `(kind, recorded_at)` on `project_notes`, both degrade to a full scan per
            // row. The planner then abandons FTS for `SCAN o`, so the same SQL reads
            // every object row instead of using the index. The indexes keep the output
            // identical while removing that scan.
            try transaction {
                try rawExec("""
                CREATE INDEX IF NOT EXISTS idx_project_notes_object
                    ON project_notes(object_id);
                CREATE INDEX IF NOT EXISTS idx_project_notes_supersedes
                    ON project_notes(supersedes);
                """)
                try recordMigrationRow(63, "vericarry-project-notes-lookup-indexes-v63")
            }
        }

        if try schemaVersion() < 64 {
            // Turn-semantics labels and topic-scope clarification do not get a separate
            // topic identity table: main's `topic_chains` is itself genesis, with
            // `defining_paragraph_object_id` is content-addressed, with an immutable
            // trigger. Topic chains receive genesis; attribution goes only through the
            // mainline `topic_assignments`. Two side tables attach to `topic_chains`.
            //
            // `suggested_topic_id` is the brief segmentation key: consecutive turns in
            // one topic forms one subitem; not every digest row creates a brief. It is
            // not attribution, hence no foreign key; `topic_assignments` decides that.
            try transaction {
                try rawExec("""
                CREATE TABLE IF NOT EXISTS topic_scope_clarification(
                    clarification_id TEXT PRIMARY KEY,
                    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
                    clarification TEXT NOT NULL,
                    source_refs_json TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS turn_semantics(
                    turn_ref TEXT PRIMARY KEY,
                    approximate_semantics TEXT NOT NULL,
                    context_refs_json TEXT NOT NULL,
                    suggested_topic_id TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_topic_scope_clarification_topic
                    ON topic_scope_clarification(topic_id, created_at, clarification_id);
                CREATE TRIGGER IF NOT EXISTS topic_scope_clarification_no_update
                BEFORE UPDATE ON topic_scope_clarification BEGIN
                    SELECT RAISE(ABORT, 'topic scope clarification is append-only');
                END;
                CREATE TRIGGER IF NOT EXISTS topic_scope_clarification_no_delete
                BEFORE DELETE ON topic_scope_clarification BEGIN
                    SELECT RAISE(ABORT, 'topic scope clarification is append-only');
                END;
                CREATE TRIGGER IF NOT EXISTS turn_semantics_no_update BEFORE UPDATE ON turn_semantics BEGIN
                    SELECT RAISE(ABORT, 'turn semantics are immutable');
                END;
                CREATE TRIGGER IF NOT EXISTS turn_semantics_no_delete BEFORE DELETE ON turn_semantics BEGIN
                    SELECT RAISE(ABORT, 'turn semantics are immutable');
                END;
                """)
                try recordMigrationRow(64, "vericarry-turn-semantics-v64")
            }
        }

        if try schemaVersion() < 65 {
            // Per-turn accounting of what a digest kept from the turn it replaced.
            //
            // This is VeriCarry's own ledger, not a prompt: the numbers come from bytes
            // the host already holds (the settled question+answer and the digest
            // text), so no model is asked to judge its own recall and the wire is
            // untouched. `anchor_*` counts verbatim fact tokens (codes, versions,
            // quantities) in the turn versus those the digest still says — the
            // density claim becomes a division instead of a belief.
            //
            // Keyed by (session_id, turn_index) like turn_digests, deliberately
            // WITHOUT model: cloud models must share one history, so a model name
            // may never segment the record. `model` stays provenance for cost.
            // No foreign key: this is derived, rebuildable, and must not block or
            // cascade with digest repair.
            try transaction {
                try rawExec("""
                CREATE TABLE IF NOT EXISTS turn_memory(
                    session_id TEXT NOT NULL,
                    turn_index INTEGER NOT NULL,
                    raw_chars INTEGER NOT NULL,
                    digest_chars INTEGER NOT NULL,
                    anchor_total INTEGER NOT NULL,
                    anchor_kept INTEGER NOT NULL,
                    lane TEXT,
                    model TEXT,
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY(session_id, turn_index)
                );
                """)
                try recordMigrationRow(65, "vericarry-turn-memory-v65")
            }
        }

        if try schemaVersion() < 66 {
            // A judgement is a base plus increments, not a new full text each time.
            //
            // `project_notes` already keeps every version, but a version that
            // restates the whole judgement makes the "increment" unknowable: the
            // store then holds N copies and no way to say what changed between
            // them. `append=1` marks a row whose claim is ONLY the increment; the
            // row it points at through `supersedes` is the previous state, and the
            // reader composes base + increments in order. Existing rows default to
            // 0 and therefore keep their meaning exactly.
            //
            // This is a description, not a gate: a full-text rewrite still writes,
            // it is only reported as a rewrite (increment share over one half).
            try transaction {
                // A replayed step (version register rolled back while the physical
                // schema survived) must not try to add the column twice.
                if try !columnExists("project_notes", "append") {
                    try rawExec("""
                    ALTER TABLE project_notes ADD COLUMN append INTEGER NOT NULL DEFAULT 0;
                    """)
                }
                try recordMigrationRow(66, "vericarry-project-note-append-v66")
            }
        }

        if try schemaVersion() < 67 {
            // A shape belongs to the agent, not to the request. The first request
            // from a new agent already carries sys/tools/user; every later request
            // re-serializes the same array, so the ledger grew with the square of
            // one session's length (2.2k rows = 96MB in four days). One row per
            // agent, written once at first contact, is the reading.
            //
            // Undeclared clients fall back to their session id in the same column
            // so they still get one shape each. Existing rows keep NULL and stay
            // readable; NULLs are distinct in a unique index, so they do not
            // collide with each other or with the new keys.
            try transaction {
                if try !columnExists("prompt_shapes", "agent_id") {
                    try rawExec("""
                    ALTER TABLE prompt_shapes ADD COLUMN agent_id TEXT;
                    """)
                }
                try rawExec("""
                CREATE UNIQUE INDEX IF NOT EXISTS prompt_shapes_agent
                    ON prompt_shapes(agent_id);
                """)
                try recordMigrationRow(67, "vericarry-prompt-shape-agent-v67")
            }
        }

        if try schemaVersion() < 68 {
            // The shape reading is one `[SHAPE]` trace line per request now. The
            // table held a second copy of the same numbers that only tests read,
            // and the first-contact write was the probe's only reason to walk and
            // serialize the client array.
            try transaction {
                try rawExec("DROP VIEW IF EXISTS prompt_shape_view;")
                try rawExec("DROP TABLE IF EXISTS prompt_shapes;")
                try recordMigrationRow(68, "vericarry-prompt-shape-retired-v68")
            }
        }

        if try schemaVersion() < 69 {
            // The element digest was a render cache of a pure function: the raw
            // text is read from the request array, folded, and never retained.
            // Keeping a table added a write, a delete policy, and a stale-state
            // class without changing a single rendered byte.
            try transaction {
                try rawExec("DROP TABLE IF EXISTS element_digests;")
                try recordMigrationRow(69, "vericarry-element-digest-cache-retired-v69")
            }
        }
    }
}
