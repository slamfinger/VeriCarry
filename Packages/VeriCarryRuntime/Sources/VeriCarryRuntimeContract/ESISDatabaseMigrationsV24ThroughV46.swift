import Foundation
import CSQLite

extension ESISDatabase {
    /// Applies pending schema gates v24–v46 in order, each in its own transaction.
    func migrateV24ThroughV46IfNeeded() throws {
        if try schemaVersion() < 24 {
            try transaction {
                // MCP rounds arrive one call at a time and nothing in the
                // protocol forces every round to arrive: the caller decides.
                // A ledger of "which round numbers were seen" turns that from
                // an assumption into a reading — a gap is a number missing from
                // this table, not a fact nobody recorded.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS chat_turn_ledger(
                    session_id TEXT NOT NULL,
                    turn_index INTEGER NOT NULL,
                    request_id TEXT NOT NULL,
                    seen_at TEXT NOT NULL,
                    PRIMARY KEY(session_id, turn_index)
                );
                CREATE INDEX IF NOT EXISTS idx_chat_turn_ledger_session
                    ON chat_turn_ledger(session_id, turn_index);
                """)
                try recordMigrationRow(24, "vericarry-chat-turn-ledger-v24")
            }
        }
        if try schemaVersion() < 25 {
            try transaction {
                // A project brief is a judgement, not a document. Documents are
                // appended and then superseded by newer documents of the same
                // name; a judgement that is rewritten in place loses the record
                // of what was believed before. So each note is immutable, and
                // "current" is derived: the note of a kind that nothing later
                // supersedes. Nothing is overwritten and nothing is deleted.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS project_notes(
                    note_id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    claim TEXT NOT NULL,
                    supersedes TEXT,
                    object_id TEXT NOT NULL,
                    recorded_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_project_notes_kind
                    ON project_notes(kind, recorded_at);
                """)
                try recordMigrationRow(25, "vericarry-project-notes-v25")
            }
        }

        if try schemaVersion() < 26 {
            try transaction {
                // Title is only a human-readable name, not part of the unique key (key is root_id + relative_path).
                // Default value is derived from the file name; after a human edit, re-import does not overwrite it.
                if try !columnExists("external_files", "title") {
                    try rawExec( "ALTER TABLE external_files ADD COLUMN title TEXT;")
                }
                try recordMigrationRow(26, "vericarry-external-file-title-v26")
            }
        }

        if try schemaVersion() < 27 {
            try transaction {
                // Search index. Text is stored once in is_objects (47 MB, max single entry 1.6 MB).
                // A full LIKE scan takes 0.21 s, growing linearly with more keywords; trigram queries stay below 0.01 s.
                // trigram is the only tokenizer that handles Chinese substrings — unicode61 on Chinese returns
                // zero hits silently, so the default tokenizer cannot be used.
                //
                // Using external content: the index stores only 3-character fragments, not a copy of the text (a duplicated
                // text copy would nearly double the store). is_objects is an append-only content-addressable table:
                // the whole store has no UPDATE / DELETE, so only one INSERT trigger is needed.
                try rawExec( """
                CREATE VIRTUAL TABLE IF NOT EXISTS is_objects_fts USING fts5(
                    content,
                    content='is_objects',
                    content_rowid='rowid',
                    tokenize='trigram'
                );
                CREATE TRIGGER IF NOT EXISTS is_objects_fts_ai
                AFTER INSERT ON is_objects BEGIN
                    INSERT INTO is_objects_fts(rowid, content)
                    VALUES (new.rowid, CAST(new.content AS TEXT));
                END;
                """)
                // Existing objects are indexed once (the INSERT trigger is not yet present when the table is created).
                try rawExec(
                    "INSERT INTO is_objects_fts(is_objects_fts) VALUES('rebuild');")
                try recordMigrationRow(27, "vericarry-object-fts-trigram-v27")
            }
        }

        if try schemaVersion() < 28 {
            try transaction {
                // Index covers settlement artifacts/summaries only, not all body text.
                //
                // A trigram index over all is_objects rows costs 88 MB for 45 MB of
                // body text; most of that text belongs to sessions that never settle.
                // Settlement references only 714 objects / 9 MB.
                // The index is derived, so rebuilding it erases no records.
                //
                // Rows outside the index are not lost: retrieval SQL falls back to LIKE
                // for rows not indexed; the union of both paths is the full hit set.
                try rawExec( ESISDatabase.settledObjectFTSSchemaV43)
                try recordMigrationRow(28, "vericarry-object-fts-settled-only-v28")
            }
        }

        if try schemaVersion() < 29 {
            // Cleanup bypasses two protections: append-only triggers and authorizer DELETE
            // denial on protected tables; dropped for this migration, restored.
            _ = sqlite3_set_authorizer(handle, nil, nil)
            do {
                try transaction {
                // Delete demand-input rows: disposable copies, not source records.
                //
                // These rows are not source facts: query, time, and status live in
                // information_demands; dependency rows duplicate the retrieval process.
                // 184,512 rows cover 388 demands (~475 candidates each), repeating one
                // candidate list.
                //
                // Append-only triggers guard normal writes; explicit maintenance drops
                // it, deletes, then restores it and logs the deleted row count.
                let candidates: Int = try {
                    let stmt = try prepare(
                        "SELECT COUNT(*) FROM is_dependency_entries WHERE reason='demand-input';")
                    defer { sqlite3_finalize(stmt) }
                    return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
                }()
                try rawExec( """
                DROP TRIGGER IF EXISTS is_dependency_entries_append_only_update;
                DROP TRIGGER IF EXISTS is_dependency_entries_append_only_delete;
                DELETE FROM is_dependency_entries WHERE reason='demand-input';
                CREATE TRIGGER is_dependency_entries_append_only_update
                    BEFORE UPDATE ON is_dependency_entries BEGIN
                        SELECT RAISE(ABORT, 'is_dependency_entries is append-only');
                    END;
                CREATE TRIGGER is_dependency_entries_append_only_delete
                    BEFORE DELETE ON is_dependency_entries BEGIN
                        SELECT RAISE(ABORT, 'is_dependency_entries is append-only');
                    END;
                """)
                    try recordMigrationRow(
                        29, "vericarry-drop-demand-input-candidates-v29: deleted \(candidates) rows")
                }
            } catch {
                _ = sqlite3_set_authorizer(handle, vericarryCarrierAuthorizer, nil)
                throw error
            }
            _ = sqlite3_set_authorizer(handle, vericarryCarrierAuthorizer, nil)
        }

        if try schemaVersion() < 30 {
            try transaction {
                // settlement_summaries.query stores a prefix; full text in the object.
                //
                // This column is a second full-text copy: 184 rows / 3.2 MB; a 96k
                // stress case stores the same 384 KB text in the object, this column,
                // and FTS. The summary object is authoritative, and every read decodes
                // it and calls verified(_:), so this column must not store full text.
                //
                // query_truncated records whether the row holds a prefix or the full
                // text: a full-text read must compare exactly; a prefix read must use
                // hasPrefix; after verification, return the full text from the object.
                // Callers get the complete question; only the stored row is shorter.
                if try !columnExists("settlement_summaries", "query_truncated") {
                    try Self.rawExec(
                        handle,
                        """
                        ALTER TABLE settlement_summaries
                        ADD COLUMN query_truncated INTEGER NOT NULL DEFAULT 0;
                        """)
                }
                let limit = Int64(SettlementSummaryPolicy.queryExcerptCharacters)
                let shortened: Int = try {
                    let stmt = try prepare("""
                    SELECT COUNT(*) FROM settlement_summaries WHERE LENGTH(query) > ?;
                    """)
                    defer { sqlite3_finalize(stmt) }
                    try bind(stmt, 1, limit)
                    return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
                }()
                try execBinding("""
                UPDATE settlement_summaries
                   SET query = substr(query, 1, ?), query_truncated = 1
                 WHERE LENGTH(query) > ?;
                """) { stmt in
                    try bind(stmt, 1, limit)
                    try bind(stmt, 2, limit)
                }
                try recordMigrationRow(
                    30,
                    "vericarry-settlement-query-excerpt-v30: shortened \(shortened) rows "
                        + "to \(limit) chars")
            }
        }

        if try schemaVersion() < 31 {
            try transaction {
                // Turn summaries/keyword indexes: auxiliary; title_source tracks origin
                //
                // All three tables are auxiliary: dropping them leaves ES/IS working;
                // summary question and answer text live in is_objects, reached via
                // chat_messages.content_object_id. This table stores no second pointer,
                // avoiding a second copy of the same fact.
                //
                // The primary key is (session_id, turn_index), not answer_message_id:
                // turn_index is the chat_turn_ledger number, so 'which turn lacks a
                // summary' and 'turn-number gap' are one check. Re-summarizing a
                // turn overwrites (derived content is rebuildable), not a second
                // row.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS turn_digests(
                    session_id TEXT NOT NULL,
                    turn_index INTEGER NOT NULL,
                    question_message_id INTEGER REFERENCES chat_messages(id) ON DELETE SET NULL,
                    answer_message_id INTEGER REFERENCES chat_messages(id) ON DELETE SET NULL,
                    digest TEXT NOT NULL,
                    keywords TEXT NOT NULL,
                    model TEXT,
                    created_at TEXT NOT NULL,
                    PRIMARY KEY(session_id, turn_index)
                );
                CREATE INDEX IF NOT EXISTS turn_digests_answer
                    ON turn_digests(answer_message_id);
                CREATE TABLE IF NOT EXISTS keywords(
                    keyword_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    term TEXT NOT NULL UNIQUE,
                    created_at TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS turn_keywords(
                    session_id TEXT NOT NULL,
                    turn_index INTEGER NOT NULL,
                    keyword_id INTEGER NOT NULL
                        REFERENCES keywords(keyword_id) ON DELETE CASCADE,
                    PRIMARY KEY(session_id, turn_index, keyword_id),
                    FOREIGN KEY(session_id, turn_index)
                        REFERENCES turn_digests(session_id, turn_index) ON DELETE CASCADE
                );
                """)
                // Title source: when a person organizes files, the filename often is
                // the title, so such rows mark 'filename'; a title read from the
                // document is 'document'; a human edit is 'human'. This column
                // separates placeholder from real title: when a document title becomes
                // available, only 'filename' rows are replaced; human-set titles are
                // never overwritten.
                //
                // No separate node table for directories: category folders establish
                // coarse identity in the relative_path prefix; derive reconstructs it.
                if try !columnExists("external_files", "title_source") {
                    try rawExec( """
                    ALTER TABLE external_files ADD COLUMN title_source TEXT;
                    UPDATE external_files SET title_source='filename'
                     WHERE title IS NOT NULL AND title<>'';
                    """)
                }
                try recordMigrationRow(31, "vericarry-turn-digests-v31")
            }
        }

        if try schemaVersion() < 32 {
            try transaction {
                // Space is the aggregation key; it narrows retrieval scope first.
                //
                // Identity and location are separate: space_id=identity, root=location.
                // Space only aggregates and narrows retrieval scope; it never enters
                // object_id, canonical_digest, dependency_id, reuse criteria—otherwise
                // the same content in two spaces becomes two dependencies; reuse fails.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS spaces(
                    space_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    title_source TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    parent_space_id TEXT REFERENCES spaces(space_id),
                    created_at TEXT NOT NULL
                );
                """)
                if try !columnExists("roots", "space_id") {
                    try rawExec( """
                    ALTER TABLE roots ADD COLUMN space_id TEXT REFERENCES spaces(space_id);
                    ALTER TABLE agent_sessions ADD COLUMN space_id TEXT REFERENCES spaces(space_id);
                    CREATE INDEX IF NOT EXISTS roots_space ON roots(space_id);
                    CREATE INDEX IF NOT EXISTS agent_sessions_space
                        ON agent_sessions(space_id);
                    """)
                }
                // Backfill: one space per root; title=last path segment ('filename', or
                // 'human' if edited). space_id is not path-derived: created, not tied
                // to the current directory; it stays stable when the space moves.
                var pending: [(rootID: String, title: String, kind: String)] = []
                let listing = try prepare("""
                SELECT root_id, COALESCE(display_name,''), COALESCE(locator_type,'')
                  FROM roots WHERE space_id IS NULL ORDER BY root_id;
                """)
                defer { sqlite3_finalize(listing) }
                while try stepRowOrDone(listing) {
                    let rootID = sqlite3_column_text(listing, 0).map { String(cString: $0) } ?? ""
                    let display = sqlite3_column_text(listing, 1).map { String(cString: $0) } ?? ""
                    let locator = sqlite3_column_text(listing, 2).map { String(cString: $0) } ?? ""
                    let last = (display as NSString).lastPathComponent
                    pending.append((
                        rootID,
                        last.isEmpty ? rootID : last,
                        locator == "path" ? "directory" : "collection"))
                }
                let now = Self.stamp(Date())
                for entry in pending {
                    let spaceID = "space-" + UUID().uuidString.lowercased()
                    try execBinding("""
                    INSERT INTO spaces(space_id, title, title_source, kind,
                                       parent_space_id, created_at)
                    VALUES(?,?,'filename',?,NULL,?);
                    """) { stmt in
                        try bind(stmt, 1, spaceID)
                        try bind(stmt, 2, entry.title)
                        try bind(stmt, 3, entry.kind)
                        try bind(stmt, 4, now)
                    }
                    try execBinding("UPDATE roots SET space_id=? WHERE root_id=?;") { stmt in
                        try bind(stmt, 1, spaceID)
                        try bind(stmt, 2, entry.rootID)
                    }
                }
                try recordMigrationRow(
                    32, "vericarry-spaces-v32: \(pending.count) spaces")
            }
        }

        if try schemaVersion() < 33 {
            try transaction {
                // Root's directory inode: filesystem-level identity for that directory.
                //
                // A path is only a name; same name can be another directory: replaced
                // mount, bind mount, or volume swap. "no file visible" is not
                // deletion. MemPalace's source_identity.py documents these shapes; why
                // directory's own inode works: st_dev cannot separate bind mounts (same
                // device on both sides), while a directory inode belongs to filesystem
                // structure. If unavailable, store NULL; never treat it as changed.
                if try !columnExists("roots", "locator_inode") {
                    try Self.rawExec(
                        handle, "ALTER TABLE roots ADD COLUMN locator_inode INTEGER;")
                }
                try recordMigrationRow(33, "vericarry-root-locator-inode-v33")
            }
        }

        if try schemaVersion() < 34 {
            // ALTER on protected is_dependency_entries is rejected by authorizer;
            // remove the guard for this migration only, then restore it immediately.
            //
            // Dependencies carry two clocks: world time for bytes, record time for ES.
            //
            //   valid_from / valid_to  world time: when these bytes are true
            //   known_from / known_to  record time: when ES believes it
            //
            // One clock fails: prior ES time as valid_to with valid_from from file
            // mtime makes versions overlap: content changes long before we notice.
            // Two clocks keep intervals disjoint and still answer what the file was
            // on that day.
            _ = sqlite3_set_authorizer(handle, nil, nil)
            do {
                try transaction {
                    if try !columnExists("is_dependency_entries", "source_time") {
                        try rawExec( """
                        ALTER TABLE is_dependency_entries ADD COLUMN source_time TEXT;
                        """)
                    }
                    try rawExec( """
                    DROP VIEW IF EXISTS is_dependency_intervals;
                    CREATE VIEW is_dependency_intervals AS
                    SELECT dependency_id,
                           content_address,
                           revision,
                           recorded_at AS known_from,
                           LEAD(recorded_at) OVER (
                               PARTITION BY dependency_id ORDER BY revision) AS known_to,
                           COALESCE(source_time, recorded_at) AS valid_from,
                           LEAD(COALESCE(source_time, recorded_at)) OVER (
                               PARTITION BY dependency_id ORDER BY revision) AS valid_to,
                           CASE WHEN source_time IS NULL THEN 'es-time'
                                ELSE 'source-time' END AS valid_from_source
                      FROM is_dependency_entries;
                    """)
                    try recordMigrationRow(34, "vericarry-dependency-intervals-v34")
                }
            } catch {
                _ = sqlite3_set_authorizer(handle, vericarryCarrierAuthorizer, nil)
                throw error
            }
            _ = sqlite3_set_authorizer(handle, vericarryCarrierAuthorizer, nil)
        }

        if try schemaVersion() < 35 {
            try transaction {
                // The turn ledger must name the producer of each turn number.
                //
                // chat_turn_ledger records MCP chat_round: caller picks turn number,
                // so a gap means a missed write—valid only for caller-numbered rows.
                //
                // Bridge-imported history has no caller-assigned number; its order is
                // determined by arrival. Such rows are contiguous, so gap is not
                // a missed write. Mixed rows make gaps look like missing writes, origin
                // is stored per row, never inferred from the session prefix.
                if try !columnExists("chat_turn_ledger", "origin") {
                    try rawExec( """
                    ALTER TABLE chat_turn_ledger
                      ADD COLUMN origin TEXT NOT NULL DEFAULT 'mcp';
                    """)
                }
                try recordMigrationRow(35, "vericarry-turn-ledger-origin-v35")
            }
        }

        if try schemaVersion() < 36 {
            try transaction {
                // Settlement rows store the task-contract version that authorized them.
                //
                // Derived outputs let one input settle differently under different task
                // contract. A payload digest alone cannot tell restatement from derived
                // output, nor audit its contract version. Store contract id and
                // contract digest per row: id names contract, digest pins exact bytes
                // of that version. Missing columns stay NULL; never backfill or guess.
                if try !columnExists("settlements", "result_contract_id") {
                    try rawExec( """
                    ALTER TABLE settlements ADD COLUMN result_contract_id TEXT;
                    """)
                }
                if try !columnExists("settlements", "result_contract_digest") {
                    try rawExec( """
                    ALTER TABLE settlements ADD COLUMN result_contract_digest TEXT;
                    """)
                }
                try recordMigrationRow(36, "vericarry-result-contract-identity-v36")
            }
        }

        if try schemaVersion() < 37 {
            try transaction {
                // Correction channel: new rows only; settled rows are never edited.
                //
                // The other half: reject-on-conflict stops silent overwrite by a later
                // body, but bad content needs a legal exit; every resubmit under the
                // same idempotency key is rejected, so the correct text cannot enter.
                //
                // Correction events only: the original row stays and original object
                // is immutable; old and new digests remain with reason, actor, time.
                // Audit reconstructs who corrected which text and when; error remains
                // recorded; pointer moves to new object, so reads/search see the fix.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS chat_message_corrections(
                    correction_id TEXT PRIMARY KEY,
                    message_id INTEGER NOT NULL REFERENCES chat_messages(id),
                    previous_object_id TEXT,
                    previous_sha256 TEXT NOT NULL,
                    corrected_object_id TEXT NOT NULL REFERENCES is_objects(object_id),
                    corrected_sha256 TEXT NOT NULL,
                    reason TEXT NOT NULL,
                    actor TEXT NOT NULL,
                    corrected_at TEXT NOT NULL,
                    CHECK(length(correction_id)=64)
                );
                CREATE INDEX IF NOT EXISTS idx_chat_message_corrections_message
                    ON chat_message_corrections(message_id, corrected_at);
                """)
                try recordMigrationRow(37, "vericarry-chat-message-corrections-v37")
            }
        }

        if try schemaVersion() < 38 {
            try transaction {
                if try !columnExists("roots", "locator_device") {
                    try rawExec( "ALTER TABLE roots ADD COLUMN locator_device INTEGER;")
                }
                // v33 stored only st_ino. There is no historical st_dev to recover.
                // The v39 migration below marks every incomplete legacy pair as
                // requiring explicit adoption; this migration only adds the column.
                try recordMigrationRow(38, "vericarry-root-device-inode-v38")
            }
        }

        if try schemaVersion() < 39 {
            try transaction {
                if try !columnExists("roots", "locator_identity_unverified") {
                    try rawExec( """
                    ALTER TABLE roots
                      ADD COLUMN locator_identity_unverified INTEGER NOT NULL DEFAULT 0;
                    """)
                }
                // A NULL device OR inode means the old database cannot prove which
                // physical directory its inventory described. This includes v33
                // rows whose filesystem reported inode 0. Never bless today's path
                // as their historical identity; explicit adoption is required.
                try rawExec( """
                UPDATE roots SET locator_identity_unverified=1
                 WHERE locator_device IS NULL OR locator_inode IS NULL;
                """)
                try recordMigrationRow(39, "vericarry-root-identity-adoption-v39")
            }
        }
        if try schemaVersion() < 40 {
            try transaction {
                // Append-only audit of risk-accepted settlement writes. A row
                // exists only when a caller explicitly accepted an invalidated or
                // missing dependency; the notice annotates the preserved result,
                // never rewrites it.
                try rawExec( """
                CREATE TABLE IF NOT EXISTS settlement_risk_notices(
                    settlement_id TEXT NOT NULL,
                    code TEXT NOT NULL,
                    target_settlement_id TEXT NOT NULL,
                    detail TEXT NOT NULL DEFAULT '',
                    recorded_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_settlement_risk_notices_settlement
                    ON settlement_risk_notices(settlement_id);
                """)
                try recordMigrationRow(40, "vericarry-settlement-risk-notices-v40")
            }
        }

        if try schemaVersion() < 41 {
            try transaction {
                // Keep the persisted lifecycle domain closed even for direct SQL writers.
                // Unknown historical values are not rewritten; admission/read paths fail closed.
                try rawExec( """
                CREATE TRIGGER IF NOT EXISTS execution_states_lifecycle_insert_guard
                BEFORE INSERT ON execution_states
                WHEN NEW.lifecycle IS NULL OR NEW.lifecycle NOT IN ('active','saved','restored','discarded')
                BEGIN SELECT RAISE(ABORT, 'invalid execution state lifecycle'); END;
                CREATE TRIGGER IF NOT EXISTS execution_states_lifecycle_update_guard
                BEFORE UPDATE OF lifecycle ON execution_states
                WHEN NEW.lifecycle IS NULL OR NEW.lifecycle NOT IN ('active','saved','restored','discarded')
                BEGIN SELECT RAISE(ABORT, 'invalid execution state lifecycle'); END;
                """)
                try recordMigrationRow(41, "vericarry-execution-state-lifecycle-enum-v41")
            }
        }

        if try schemaVersion() < 42 {
            try transaction {
                // Root identifiers are opaque strings. A textual version prefix
                // can collide with a legacy root ID, so persist the new JSON scope
                // in its own column; NULL means the historical CSV representation.
                if try !columnExists("retrieval_settlements", "root_ids_json") {
                    try rawExec( """
                    ALTER TABLE retrieval_settlements ADD COLUMN root_ids_json TEXT;
                    """)
                }

                // Rows written by v41 may be either new JSON scopes or old opaque
                // IDs that happen to look like JSON. Their meaning cannot be
                // recovered losslessly. Invalidate these cached retrievals and
                // their bridged settlement closure rather than guessing.
                let ambiguousRows = try prepare("""
                SELECT DISTINCT bridged_settlement_id
                  FROM retrieval_settlements
                 WHERE status='valid'
                   AND root_ids LIKE 'json-v1:%'
                   AND bridged_settlement_id IS NOT NULL;
                """)
                defer { sqlite3_finalize(ambiguousRows) }
                var ambiguousSettlementIDs: [String] = []
                while try stepRowOrDone(ambiguousRows) {
                    guard let value = sqlite3_column_text(ambiguousRows, 0) else {
                        throw DatabaseError.sql("root-scope migration: NULL bridged settlement id")
                    }
                    ambiguousSettlementIDs.append(String(cString: value))
                }
                let affected = try transitiveDependents(seeds: ambiguousSettlementIDs)
                try markSettlesInvalidTx(
                    affected, cause: "root-scope-format-migration-v42")
                try rawExec( """
                UPDATE retrieval_settlements SET status='invalidated'
                 WHERE status='valid' AND root_ids LIKE 'json-v1:%';
                """)
                try recordMigrationRow(42, "vericarry-retrieval-root-scope-column-v42")
            }
        }

        if try schemaVersion() < 43 {
            try transaction {
                // Reassert the v28 settled-only FTS projection for databases whose
                // migration head advanced while an older full-object FTS survived.
                // The projection is derived: rebuilding it never deletes payloads,
                // settlements, provenance, dependencies, or chat history.
                // v44 immediately installs the self-bounded projection. Recording
                // this superseded intermediate version avoids building an FTS index
                // that would be discarded again in the same database open.
                try recordMigrationRow(43, "vericarry-object-fts-scope-reassert-v43")
            }
        }

        if try schemaVersion() < 44 {
            try transaction {
                // Rebuild FTS over a view whose rows are exactly the registered
                // search projection. Future FTS5 rebuilds therefore preserve scope.
                try rawExec( ESISDatabase.settledObjectFTSSchema)
                try recordMigrationRow(44, "vericarry-object-fts-self-bounded-v44")
            }
        }

        if try schemaVersion() < 45 {
            try transaction {
                // v45: keep the rebuildable FTS projection aligned with current
                // references. Historical object bytes and source rows are untouched.
                try rawExec( """
                DROP TRIGGER IF EXISTS is_fts_search_indexed_ad;
                DROP TRIGGER IF EXISTS is_fts_settlements_au;
                DROP TRIGGER IF EXISTS is_fts_summaries_au;
                DROP TRIGGER IF EXISTS is_fts_retrieval_au;

                -- The retirement triggers probe this reference family on every
                -- settlement/retrieval replacement; keep those checks indexed.
                CREATE INDEX IF NOT EXISTS idx_settlement_summaries_object
                    ON settlement_summaries(summary_object_id);
                CREATE INDEX IF NOT EXISTS idx_is_search_indexed_object_id
                    ON is_search_indexed(object_id);

                CREATE TRIGGER is_fts_search_indexed_ad
                AFTER DELETE ON is_search_indexed BEGIN
                    INSERT INTO is_objects_fts(is_objects_fts, rowid, content)
                    SELECT 'delete', old.object_rowid, CAST(o.content AS TEXT)
                      FROM is_objects o WHERE o.rowid = old.object_rowid;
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

                CREATE TRIGGER is_fts_summaries_au
                AFTER UPDATE OF summary_object_id ON settlement_summaries BEGIN
                    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
                    SELECT o.rowid, o.object_id FROM is_objects o
                     WHERE o.object_id = new.summary_object_id;
                    DELETE FROM is_search_indexed
                     WHERE object_id = old.summary_object_id
                       AND old.summary_object_id IS NOT NULL
                       AND NOT EXISTS (SELECT 1 FROM settlements s
                                        WHERE s.payload_object_id = old.summary_object_id)
                       AND NOT EXISTS (SELECT 1 FROM settlement_summaries s
                                        WHERE s.summary_object_id = old.summary_object_id)
                       AND NOT EXISTS (SELECT 1 FROM retrieval_settlements r
                                        WHERE r.result_object_id = old.summary_object_id);
                END;

                CREATE TRIGGER is_fts_retrieval_au
                AFTER UPDATE OF result_object_id ON retrieval_settlements BEGIN
                    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
                    SELECT o.rowid, o.object_id FROM is_objects o
                     WHERE o.object_id = new.result_object_id;
                    DELETE FROM is_search_indexed
                     WHERE object_id = old.result_object_id
                       AND old.result_object_id IS NOT NULL
                       AND NOT EXISTS (SELECT 1 FROM settlements s
                                        WHERE s.payload_object_id = old.result_object_id)
                       AND NOT EXISTS (SELECT 1 FROM settlement_summaries s
                                        WHERE s.summary_object_id = old.result_object_id)
                       AND NOT EXISTS (SELECT 1 FROM retrieval_settlements r
                                        WHERE r.result_object_id = old.result_object_id);
                END;

                -- Repair stale rows created by v44 update triggers.
                DELETE FROM is_search_indexed
                 WHERE NOT EXISTS (
                     SELECT 1 FROM is_objects o
                      WHERE o.rowid = is_search_indexed.object_rowid
                        AND (
                            EXISTS (SELECT 1 FROM settlements s
                                     WHERE s.payload_object_id = o.object_id)
                            OR EXISTS (SELECT 1 FROM settlement_summaries s
                                        WHERE s.summary_object_id = o.object_id)
                            OR EXISTS (SELECT 1 FROM retrieval_settlements r
                                        WHERE r.result_object_id = o.object_id)
                        )
                 );
                """)
                try recordMigrationRow(45, "vericarry-object-fts-current-reference-projection-v45")
            }
        }

        if try schemaVersion() < 46 {
            try transaction {
                for column in ESISDatabase.v46Columns
                where try !columnExists(column.table, column.column) {
                    try rawExec( column.sql)
                }
                try rawExec( ESISDatabase.v46Indexes)
                try recordMigrationRow(46, "vericarry-logical-agent-continuity-v46")
            }
        }
    }
}
