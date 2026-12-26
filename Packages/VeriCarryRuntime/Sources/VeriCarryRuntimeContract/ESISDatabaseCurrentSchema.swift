import Foundation
import CSQLite

extension ESISDatabase {
    /// The complete current schema (v69), captured verbatim from the migration
    /// ladder's final state on an empty database and pinned here as the single
    /// authority for fresh creation. Owner ruling 2026-12-27: only the local
    /// store exists (already at 69), no external pre-69 stores to upgrade, so
    /// the historical 1–69 gate ladder is retired in favour of one-shot create.
    ///
    /// Tables are listed alphabetically, not in FK dependency order; creation
    /// runs with `foreign_keys=OFF` so forward references are legal, then the
    /// connection restores `foreign_keys=ON` and `integrity_check` must pass.
    /// The 69 `schema_migrations` rows are reproduced so `schemaVersion()`
    /// (MAX(version)) and the migration ledger convention stay identical to
    /// what the ladder stamped.
    static let currentSchemaV69 = """
CREATE TABLE agent_sessions(session_id TEXT PRIMARY KEY, adapter_id TEXT,
                   source_root_id TEXT REFERENCES roots(root_id), parent_session_id TEXT,
                   source_cursor TEXT, metadata_digest TEXT, sync_status TEXT, created_at TEXT, space_id TEXT REFERENCES spaces(space_id));
CREATE TABLE bootstrap_runs(run_id INTEGER PRIMARY KEY AUTOINCREMENT,
                   step_id TEXT, status TEXT, fingerprint TEXT, detail TEXT, at TEXT);
CREATE TABLE chat_execution_links(
    session_id TEXT PRIMARY KEY,
    current_state_id TEXT NOT NULL,
    model_identity TEXT NOT NULL,
    updated_at TEXT NOT NULL
);
CREATE TABLE chat_message_corrections(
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
CREATE TABLE chat_messages(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id TEXT NOT NULL,
    role TEXT NOT NULL,
    content TEXT NOT NULL,
    model TEXT,
    content_sha256 TEXT NOT NULL,
    created_at TEXT NOT NULL
, content_object_id TEXT REFERENCES is_objects(object_id), turn_state TEXT NOT NULL DEFAULT 'committed', source_kind TEXT NOT NULL DEFAULT 'local', source_provider TEXT, request_id TEXT, verified_at TEXT);
CREATE TABLE chat_turn_ledger(
    session_id TEXT NOT NULL,
    turn_index INTEGER NOT NULL,
    request_id TEXT NOT NULL,
    seen_at TEXT NOT NULL, origin TEXT NOT NULL DEFAULT 'mcp', question_sha256 TEXT,
    PRIMARY KEY(session_id, turn_index)
);
CREATE TABLE checkpoints(checkpoint_id TEXT PRIMARY KEY, state_id TEXT, model_identity TEXT,
                   position INTEGER, continuation_id TEXT, next_input TEXT, anchor TEXT,
                   prefix_json TEXT, created_at TEXT, checksum TEXT);
CREATE TABLE dependency_edges(edge_id INTEGER PRIMARY KEY AUTOINCREMENT,
                   from_settlement TEXT, to_settlement TEXT, kind TEXT, dependency_scope TEXT NOT NULL DEFAULT 'shared_base'
    CHECK(dependency_scope IN ('shared_base','branch_local')), branch_id TEXT);
CREATE TABLE execution_states(state_id TEXT PRIMARY KEY, parent_id TEXT, model_identity TEXT,
                   position INTEGER, continuation_id TEXT, anchor TEXT, lifecycle TEXT, created_at TEXT, next_input TEXT, prefix_json TEXT, checkpoint_ids_json TEXT, idempotency_key TEXT, tokenizer_identity TEXT, graph_managed INTEGER NOT NULL DEFAULT 1, continuity_id TEXT, client_identity_id TEXT, branch_id TEXT);
CREATE TABLE external_files(file_id INTEGER PRIMARY KEY AUTOINCREMENT,
                   root_id TEXT NOT NULL REFERENCES roots(root_id) ON DELETE CASCADE,
                   relative_path TEXT NOT NULL, kind TEXT, size INTEGER, modified_at TEXT,
                   content_digest TEXT, indexed_at TEXT, last_seen_at TEXT, status TEXT, title TEXT, title_source TEXT,
                   UNIQUE(root_id, relative_path));
CREATE TABLE external_source_dependencies(
    dependency_id TEXT PRIMARY KEY,
    created_at TEXT NOT NULL
);
CREATE TABLE external_source_items(
    source_item_id TEXT PRIMARY KEY,
    dependency_id TEXT NOT NULL
        REFERENCES external_source_dependencies(dependency_id),
    item_key TEXT NOT NULL,
    created_at TEXT NOT NULL,
    UNIQUE(dependency_id, item_key)
);
CREATE TABLE external_source_location_events(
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
CREATE TABLE file_contents(
    root_id TEXT NOT NULL REFERENCES roots(root_id) ON DELETE CASCADE,
    relative_path TEXT NOT NULL,
    content_sha256 TEXT NOT NULL,
    content TEXT NOT NULL,
    settled_at TEXT NOT NULL, object_id TEXT REFERENCES is_objects(object_id),
    PRIMARY KEY(root_id, relative_path)
);
CREATE TABLE information_advancements(
    advancement_id TEXT PRIMARY KEY,
    demand_id TEXT NOT NULL,
    state_id TEXT NOT NULL,
    settlement_id TEXT NOT NULL,
    retrieval_settlement_id TEXT,
    actions_json TEXT NOT NULL,
    result_json TEXT NOT NULL,
    advanced_at TEXT NOT NULL
);
CREATE TABLE information_demands(
    demand_id TEXT PRIMARY KEY,
    state_id TEXT,
    session_id TEXT,
    continuation_point TEXT NOT NULL,
    query TEXT NOT NULL,
    required_item_ids_json TEXT NOT NULL,
    pending_obligations_json TEXT NOT NULL,
    continuation_conditions_json TEXT NOT NULL,
    input_digest TEXT NOT NULL,
    retrieval_demand_id TEXT,
    retrieval_settlement_id TEXT,
    state TEXT NOT NULL,
    created_at TEXT NOT NULL
, request_identity TEXT, continuity_id TEXT, client_identity_id TEXT);
CREATE TABLE information_items(
    item_id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    locator TEXT NOT NULL,
    source_version TEXT NOT NULL,
    source_payload_sha256 TEXT NOT NULL,
    state TEXT NOT NULL,
    updated_at TEXT NOT NULL
);
CREATE TABLE information_reuse_events(
    reuse_id TEXT PRIMARY KEY,
    source_settlement_id TEXT NOT NULL,
    source_state_id TEXT NOT NULL,
    demand_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    consumer_state_id TEXT,
    canonical_digest TEXT NOT NULL,
    model_calls INTEGER NOT NULL CHECK(model_calls=0),
    reused_at TEXT NOT NULL
);
CREATE TABLE install_receipts(receipt_id INTEGER PRIMARY KEY AUTOINCREMENT,
                   step_id TEXT, recipe_id TEXT, revision TEXT, output_digest TEXT,
                   status TEXT, started_at TEXT, finished_at TEXT, error_class TEXT);
CREATE TABLE is_dependency_entries(
    append_order INTEGER PRIMARY KEY AUTOINCREMENT,
    dependency_id TEXT NOT NULL,
    content_address TEXT NOT NULL REFERENCES is_objects(object_id),
    revision INTEGER NOT NULL CHECK(revision>0),
    reason TEXT NOT NULL,
    recorded_at TEXT NOT NULL
, source_time TEXT);
CREATE TABLE is_index_entries(
    append_order INTEGER PRIMARY KEY AUTOINCREMENT,
    srs_identity TEXT NOT NULL,
    record_object TEXT NOT NULL REFERENCES is_objects(object_id),
    recorded_at TEXT NOT NULL
);
CREATE TABLE is_objects(
    object_id TEXT PRIMARY KEY,
    byte_size INTEGER NOT NULL,
    content BLOB NOT NULL,
    created_order INTEGER NOT NULL UNIQUE,
    created_at TEXT NOT NULL,
    CHECK(length(object_id)=64),
    CHECK(object_id=lower(object_id)),
    CHECK(byte_size>=0),
    CHECK(byte_size=length(content)),
    CHECK(created_order>0)
);
CREATE VIRTUAL TABLE is_objects_fts USING fts5(
    content,
    content='is_searchable_objects',
    content_rowid='object_rowid',
    tokenize='trigram'
);
CREATE TABLE is_search_indexed(
    object_rowid INTEGER PRIMARY KEY,
    object_id TEXT NOT NULL
);
CREATE TABLE keywords(
    keyword_id INTEGER PRIMARY KEY AUTOINCREMENT,
    term TEXT NOT NULL UNIQUE,
    created_at TEXT NOT NULL
);
CREATE TABLE mcp_client_identities(
    client_identity_id TEXT PRIMARY KEY, created_at TEXT NOT NULL, revoked_at TEXT);
CREATE TABLE migration_receipts(receipt_id INTEGER PRIMARY KEY AUTOINCREMENT,
                   source_kind TEXT, source_digest TEXT, result TEXT,
                   rows_imported INTEGER, completed_at TEXT);
CREATE TABLE project_notes(
    note_id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    claim TEXT NOT NULL,
    supersedes TEXT,
    object_id TEXT NOT NULL,
    recorded_at TEXT NOT NULL
, append INTEGER NOT NULL DEFAULT 0);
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
, result_object_id TEXT REFERENCES is_objects(object_id), include_chat INTEGER NOT NULL DEFAULT 0, bridged_settlement_id TEXT, root_ids_json TEXT);
CREATE TABLE roots(root_id TEXT PRIMARY KEY, category TEXT NOT NULL, display_name TEXT,
                   locator_type TEXT, status TEXT NOT NULL DEFAULT 'present',
                   created_at TEXT, last_scanned_at TEXT, space_id TEXT REFERENCES spaces(space_id), locator_inode INTEGER, locator_device INTEGER, locator_identity_unverified INTEGER NOT NULL DEFAULT 0);
CREATE TABLE schema_migrations(version INTEGER PRIMARY KEY, applied_at TEXT NOT NULL, checksum TEXT);
CREATE TABLE settlement_bindings(binding_id INTEGER PRIMARY KEY AUTOINCREMENT,
                   settlement_id TEXT REFERENCES settlements(settlement_id) ON DELETE CASCADE,
                   name TEXT, value_digest TEXT, source_root_id TEXT, source_file_id INTEGER, source_dependency_id TEXT
    REFERENCES external_source_dependencies(dependency_id));
CREATE TABLE settlement_consumptions(
    consumption_id TEXT PRIMARY KEY,
    source_settlement_id TEXT NOT NULL,
    consumer_state_id TEXT NOT NULL,
    consumer_settlement_id TEXT NOT NULL,
    demand_id TEXT NOT NULL,
    contract_id TEXT NOT NULL,
    demand_class TEXT NOT NULL,
    contract_version TEXT NOT NULL,
    canonical_digest TEXT NOT NULL,
    basis_json TEXT NOT NULL,
    model_calls INTEGER NOT NULL CHECK(model_calls=0),
    created_at TEXT NOT NULL,
    UNIQUE(source_settlement_id, consumer_state_id, demand_id)
);
CREATE TABLE settlement_operation_keys(
    operation_key TEXT PRIMARY KEY,
    payload_digest TEXT NOT NULL,
    settlement_id TEXT NOT NULL REFERENCES settlements(settlement_id),
    created_at TEXT NOT NULL
);
CREATE TABLE settlement_reuse_contracts(
    settlement_id TEXT PRIMARY KEY,
    contract_id TEXT NOT NULL,
    demand_class TEXT NOT NULL,
    contract_version TEXT NOT NULL,
    query TEXT NOT NULL,
    root_ids_json TEXT NOT NULL,
    canonical_text TEXT NOT NULL,
    canonical_digest TEXT NOT NULL,
    required_identity_json TEXT NOT NULL,
    extract_field TEXT NOT NULL,
    declared_at TEXT NOT NULL
);
CREATE TABLE settlement_risk_notices(
    settlement_id TEXT NOT NULL,
    code TEXT NOT NULL,
    target_settlement_id TEXT NOT NULL,
    detail TEXT NOT NULL DEFAULT '',
    recorded_at TEXT NOT NULL
);
CREATE TABLE settlement_source_identities(
    identity_id TEXT PRIMARY KEY,
    source_type TEXT NOT NULL,
    source_session_id TEXT NOT NULL,
    source_turn_id TEXT NOT NULL,
    source_message_id TEXT NOT NULL,
    source_revision INTEGER NOT NULL CHECK(source_revision>=1),
    payload_digest TEXT NOT NULL,
    settlement_id TEXT NOT NULL UNIQUE REFERENCES settlements(settlement_id),
    previous_settlement_id TEXT REFERENCES settlements(settlement_id),
    created_at TEXT NOT NULL,
    UNIQUE(source_type, source_session_id, source_turn_id, source_message_id, source_revision)
);
CREATE TABLE settlement_source_item_bindings(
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
CREATE TABLE settlement_summaries(
    settlement_id TEXT PRIMARY KEY,
    session_id TEXT,
    query TEXT NOT NULL,
    summary TEXT NOT NULL,
    summary_sha256 TEXT NOT NULL,
    summary_object_id TEXT NOT NULL,
    source_payload_digest TEXT NOT NULL,
    created_at TEXT NOT NULL
, derivation_type TEXT, provenance_settlement_id TEXT, query_truncated INTEGER NOT NULL DEFAULT 0);
CREATE TABLE settlement_validity_events(
    event_id INTEGER PRIMARY KEY AUTOINCREMENT,
    settlement_id TEXT NOT NULL,
    validity TEXT NOT NULL,
    cause TEXT,
    recorded_at TEXT NOT NULL
);
CREATE TABLE settlements(settlement_id TEXT PRIMARY KEY, state_id TEXT REFERENCES execution_states(state_id),
                   schema_version TEXT, payload BLOB, payload_digest TEXT, signature TEXT,
                   contract_version TEXT, settled_at TEXT, validation_status TEXT, payload_object_id TEXT REFERENCES is_objects(object_id), input_snapshot_object_id TEXT REFERENCES is_objects(object_id), result_contract_id TEXT, result_contract_digest TEXT);
CREATE TABLE spaces(
    space_id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    title_source TEXT NOT NULL,
    kind TEXT NOT NULL,
    parent_space_id TEXT REFERENCES spaces(space_id),
    created_at TEXT NOT NULL
);
CREATE TABLE topic_aliases(
    alias_id TEXT PRIMARY KEY,
    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
    alias_key TEXT NOT NULL,
    alias TEXT NOT NULL,
    recorded_at TEXT NOT NULL,
    UNIQUE(topic_id, alias_key)
);
CREATE TABLE topic_assignments(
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
CREATE TABLE topic_chains(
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
CREATE TABLE topic_deltas(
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
CREATE TABLE topic_events(
    event_id TEXT PRIMARY KEY,
    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
    segment_id TEXT NOT NULL REFERENCES topic_segments(segment_id),
    event_key TEXT NOT NULL,
    kind TEXT NOT NULL CHECK(kind IN ('genesis','segment_opened','fork_point')),
    payload_object_id TEXT REFERENCES is_objects(object_id),
    recorded_at TEXT NOT NULL,
    UNIQUE(topic_id, event_key)
);
CREATE TABLE topic_scope_clarification(
    clarification_id TEXT PRIMARY KEY,
    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
    clarification TEXT NOT NULL,
    source_refs_json TEXT NOT NULL,
    created_at TEXT NOT NULL
);
CREATE TABLE topic_segments(
    segment_id TEXT PRIMARY KEY,
    topic_id TEXT NOT NULL REFERENCES topic_chains(topic_id),
    parent_segment_id TEXT REFERENCES topic_segments(segment_id),
    segment_ordinal INTEGER NOT NULL CHECK(segment_ordinal > 0),
    opening_event_key TEXT NOT NULL,
    opened_at TEXT NOT NULL,
    UNIQUE(topic_id, segment_ordinal),
    UNIQUE(topic_id, opening_event_key)
);
CREATE TABLE turn_digests(
    session_id TEXT NOT NULL,
    turn_index INTEGER NOT NULL,
    question_message_id INTEGER REFERENCES chat_messages(id) ON DELETE SET NULL,
    answer_message_id INTEGER REFERENCES chat_messages(id) ON DELETE SET NULL,
    digest TEXT NOT NULL,
    keywords TEXT NOT NULL,
    model TEXT,
    created_at TEXT NOT NULL, lane TEXT, source_route TEXT,
    PRIMARY KEY(session_id, turn_index)
);
CREATE TABLE turn_dispositions (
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
CREATE TABLE turn_keywords(
    session_id TEXT NOT NULL,
    turn_index INTEGER NOT NULL,
    keyword_id INTEGER NOT NULL
        REFERENCES keywords(keyword_id) ON DELETE CASCADE,
    PRIMARY KEY(session_id, turn_index, keyword_id),
    FOREIGN KEY(session_id, turn_index)
        REFERENCES turn_digests(session_id, turn_index) ON DELETE CASCADE
);
CREATE TABLE turn_memory(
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
CREATE TABLE turn_semantics(
    turn_ref TEXT PRIMARY KEY,
    approximate_semantics TEXT NOT NULL,
    context_refs_json TEXT NOT NULL,
    suggested_topic_id TEXT
);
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
CREATE VIEW is_searchable_objects AS
SELECT o.rowid AS object_rowid, CAST(o.content AS TEXT) AS content
FROM is_search_indexed s
JOIN is_objects o ON o.rowid = s.object_rowid;
CREATE VIEW settlement_current_validity AS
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
CREATE INDEX agent_sessions_space
    ON agent_sessions(space_id);
CREATE INDEX idx_chat_message_corrections_message
    ON chat_message_corrections(message_id, corrected_at);
CREATE INDEX idx_chat_messages_eligible
    ON chat_messages(session_id, turn_state, id);
CREATE INDEX idx_chat_messages_object ON chat_messages(content_object_id);
CREATE INDEX idx_chat_messages_request
    ON chat_messages(session_id, request_id);
CREATE INDEX idx_chat_messages_session ON chat_messages(session_id, id);
CREATE INDEX idx_chat_messages_source
    ON chat_messages(source_kind, turn_state, id);
CREATE UNIQUE INDEX idx_chat_turn_ledger_request
    ON chat_turn_ledger(session_id, request_id);
CREATE INDEX idx_chat_turn_ledger_session
    ON chat_turn_ledger(session_id, turn_index);
CREATE INDEX idx_dependency_edges_scope_branch
    ON dependency_edges(dependency_scope, branch_id, to_settlement);
CREATE UNIQUE INDEX idx_dependency_edges_unique
    ON dependency_edges(from_settlement, to_settlement, kind);
CREATE INDEX idx_execution_states_client_identity
    ON execution_states(client_identity_id) WHERE client_identity_id IS NOT NULL;
CREATE INDEX idx_execution_states_continuity
    ON execution_states(continuity_id) WHERE continuity_id IS NOT NULL;
CREATE UNIQUE INDEX idx_execution_states_idempotency
    ON execution_states(idempotency_key) WHERE idempotency_key IS NOT NULL;
CREATE INDEX idx_external_source_location_dependency
    ON external_source_location_events(dependency_id, event_id DESC);
CREATE INDEX idx_external_source_location_path
    ON external_source_location_events(root_id, relative_path, event_id DESC);
CREATE INDEX idx_file_contents_object ON file_contents(object_id);
CREATE INDEX idx_information_advancements_demand
    ON information_advancements(demand_id);
CREATE INDEX idx_information_demands_client_identity
    ON information_demands(client_identity_id, query, state)
    WHERE client_identity_id IS NOT NULL;
CREATE INDEX idx_information_demands_continuity
    ON information_demands(continuity_id, query, state) WHERE continuity_id IS NOT NULL;
CREATE INDEX idx_information_demands_request
    ON information_demands(session_id, request_identity, query, state);
CREATE INDEX idx_information_demands_state
    ON information_demands(state_id, created_at);
CREATE INDEX idx_information_items_kind
    ON information_items(kind, state);
CREATE UNIQUE INDEX idx_information_reuse_demand
    ON information_reuse_events(demand_id);
CREATE INDEX idx_information_reuse_source
    ON information_reuse_events(source_settlement_id);
CREATE INDEX idx_is_dependency_current
    ON is_dependency_entries(dependency_id, append_order);
CREATE INDEX idx_is_index_identity ON is_index_entries(srs_identity, append_order);
CREATE INDEX idx_is_objects_created ON is_objects(created_order);
CREATE INDEX idx_is_search_indexed_object_id
    ON is_search_indexed(object_id);
CREATE INDEX idx_project_notes_kind
    ON project_notes(kind, recorded_at);
CREATE INDEX idx_project_notes_object
    ON project_notes(object_id);
CREATE INDEX idx_project_notes_supersedes
    ON project_notes(supersedes);
CREATE INDEX idx_retrieval_settlements_object ON retrieval_settlements(result_object_id);
CREATE INDEX idx_settlement_bindings_source_dependency
    ON settlement_bindings(source_dependency_id)
    WHERE source_dependency_id IS NOT NULL;
CREATE INDEX idx_settlement_consumptions_consumer
    ON settlement_consumptions(consumer_settlement_id);
CREATE INDEX idx_settlement_consumptions_source
    ON settlement_consumptions(source_settlement_id);
CREATE INDEX idx_settlement_operation_keys_settlement
    ON settlement_operation_keys(settlement_id);
CREATE INDEX idx_settlement_risk_notices_settlement
    ON settlement_risk_notices(settlement_id);
CREATE INDEX idx_settlement_source_chain
    ON settlement_source_identities(
        source_type, source_session_id, source_turn_id, source_message_id,
        source_revision DESC);
CREATE INDEX idx_settlement_source_item_dependency
    ON settlement_source_item_bindings(dependency_id, source_item_id);
CREATE INDEX idx_settlement_source_item_settlement
    ON settlement_source_item_bindings(settlement_id);
CREATE INDEX idx_settlement_summaries_created
    ON settlement_summaries(created_at, settlement_id);
CREATE INDEX idx_settlement_summaries_object
    ON settlement_summaries(summary_object_id);
CREATE INDEX idx_settlement_validity_events_settlement
    ON settlement_validity_events(settlement_id, event_id);
CREATE INDEX idx_settlements_input_snapshot
    ON settlements(input_snapshot_object_id);
CREATE INDEX idx_settlements_object ON settlements(payload_object_id);
CREATE INDEX idx_topic_assignments_topic
    ON topic_assignments(topic_id, recorded_at);
CREATE INDEX idx_topic_deltas_segment
    ON topic_deltas(topic_id, segment_id, sequence);
CREATE INDEX idx_topic_events_segment
    ON topic_events(topic_id, segment_id, recorded_at);
CREATE INDEX idx_topic_scope_clarification_topic
    ON topic_scope_clarification(topic_id, created_at, clarification_id);
CREATE INDEX idx_topic_segments_tail
    ON topic_segments(topic_id, segment_ordinal DESC);
CREATE INDEX roots_space ON roots(space_id);
CREATE INDEX turn_digests_answer
    ON turn_digests(answer_message_id);
CREATE TRIGGER execution_states_lifecycle_insert_guard
BEFORE INSERT ON execution_states
WHEN NEW.lifecycle IS NULL OR NEW.lifecycle NOT IN ('active','saved','restored','discarded')
BEGIN SELECT RAISE(ABORT, 'invalid execution state lifecycle'); END;
CREATE TRIGGER execution_states_lifecycle_update_guard
BEFORE UPDATE OF lifecycle ON execution_states
WHEN NEW.lifecycle IS NULL OR NEW.lifecycle NOT IN ('active','saved','restored','discarded')
BEGIN SELECT RAISE(ABORT, 'invalid execution state lifecycle'); END;
CREATE TRIGGER external_source_dependencies_append_only_delete
    BEFORE DELETE ON external_source_dependencies BEGIN
        SELECT RAISE(ABORT, 'external source identity is immutable');
    END;
CREATE TRIGGER external_source_dependencies_append_only_update
    BEFORE UPDATE ON external_source_dependencies BEGIN
        SELECT RAISE(ABORT, 'external source identity is immutable');
    END;
CREATE TRIGGER external_source_items_append_only_delete
    BEFORE DELETE ON external_source_items BEGIN
        SELECT RAISE(ABORT, 'external source item identity is immutable');
    END;
CREATE TRIGGER external_source_items_append_only_update
    BEFORE UPDATE ON external_source_items BEGIN
        SELECT RAISE(ABORT, 'external source item identity is immutable');
    END;
CREATE TRIGGER external_source_location_events_append_only_delete
    BEFORE DELETE ON external_source_location_events BEGIN
        SELECT RAISE(ABORT, 'external source location history is append-only');
    END;
CREATE TRIGGER external_source_location_events_append_only_update
    BEFORE UPDATE ON external_source_location_events BEGIN
        SELECT RAISE(ABORT, 'external source location history is append-only');
    END;
CREATE TRIGGER is_dependency_entries_append_only_delete
    BEFORE DELETE ON is_dependency_entries BEGIN
        SELECT RAISE(ABORT, 'is_dependency_entries is append-only');
    END;
CREATE TRIGGER is_dependency_entries_append_only_update
    BEFORE UPDATE ON is_dependency_entries BEGIN
        SELECT RAISE(ABORT, 'is_dependency_entries is append-only');
    END;
CREATE TRIGGER is_fts_notes_ai
AFTER INSERT ON project_notes BEGIN
    INSERT INTO is_objects_fts(rowid, content)
    SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
     WHERE o.object_id = new.object_id
       AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
    SELECT o.rowid, o.object_id FROM is_objects o
     WHERE o.object_id = new.object_id;
END;
CREATE TRIGGER is_fts_search_indexed_ad
AFTER DELETE ON is_search_indexed BEGIN
    INSERT INTO is_objects_fts(is_objects_fts, rowid, content)
    SELECT 'delete', old.object_rowid, CAST(o.content AS TEXT)
      FROM is_objects o WHERE o.rowid = old.object_rowid;
END;
CREATE TRIGGER is_fts_search_indexed_ai
AFTER INSERT ON is_search_indexed BEGIN
    INSERT INTO is_objects_fts(rowid, content)
    SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
     WHERE o.rowid = new.object_rowid;
END;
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
CREATE TRIGGER is_fts_summaries_ai
AFTER INSERT ON settlement_summaries BEGIN
    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
    SELECT o.rowid, o.object_id FROM is_objects o
     WHERE o.object_id = new.summary_object_id;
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
CREATE TRIGGER is_index_entries_append_only_delete
    BEFORE DELETE ON is_index_entries BEGIN
        SELECT RAISE(ABORT, 'is_index_entries is append-only');
    END;
CREATE TRIGGER is_index_entries_append_only_update
    BEFORE UPDATE ON is_index_entries BEGIN
        SELECT RAISE(ABORT, 'is_index_entries is append-only');
    END;
CREATE TRIGGER is_objects_append_only_delete
    BEFORE DELETE ON is_objects BEGIN
        SELECT RAISE(ABORT, 'is_objects is write-once');
    END;
CREATE TRIGGER is_objects_append_only_update
    BEFORE UPDATE ON is_objects BEGIN
        SELECT RAISE(ABORT, 'is_objects is write-once');
    END;
CREATE TRIGGER settlement_source_item_bindings_append_only_delete
    BEFORE DELETE ON settlement_source_item_bindings BEGIN
        SELECT RAISE(ABORT, 'settlement source item bindings are append-only');
    END;
CREATE TRIGGER settlement_source_item_bindings_append_only_update
    BEFORE UPDATE ON settlement_source_item_bindings BEGIN
        SELECT RAISE(ABORT, 'settlement source item bindings are append-only');
    END;
CREATE TRIGGER topic_aliases_no_delete BEFORE DELETE ON topic_aliases BEGIN
    SELECT RAISE(ABORT, 'topic aliases are append-only'); END;
CREATE TRIGGER topic_aliases_no_update BEFORE UPDATE ON topic_aliases BEGIN
    SELECT RAISE(ABORT, 'topic aliases are append-only'); END;
CREATE TRIGGER topic_assignments_no_delete BEFORE DELETE ON topic_assignments BEGIN
    SELECT RAISE(ABORT, 'topic assignments are append-only'); END;
CREATE TRIGGER topic_assignments_no_update BEFORE UPDATE ON topic_assignments BEGIN
    SELECT RAISE(ABORT, 'topic assignments are append-only'); END;
CREATE TRIGGER topic_chains_no_delete BEFORE DELETE ON topic_chains BEGIN
    SELECT RAISE(ABORT, 'topic genesis is immutable'); END;
CREATE TRIGGER topic_chains_no_update BEFORE UPDATE ON topic_chains BEGIN
    SELECT RAISE(ABORT, 'topic genesis is immutable'); END;
CREATE TRIGGER topic_deltas_no_delete BEFORE DELETE ON topic_deltas BEGIN
    SELECT RAISE(ABORT, 'topic deltas are append-only'); END;
CREATE TRIGGER topic_deltas_no_update BEFORE UPDATE ON topic_deltas BEGIN
    SELECT RAISE(ABORT, 'topic deltas are append-only'); END;
CREATE TRIGGER topic_events_no_delete BEFORE DELETE ON topic_events BEGIN
    SELECT RAISE(ABORT, 'topic events are append-only'); END;
CREATE TRIGGER topic_events_no_update BEFORE UPDATE ON topic_events BEGIN
    SELECT RAISE(ABORT, 'topic events are append-only'); END;
CREATE TRIGGER topic_scope_clarification_no_delete
BEFORE DELETE ON topic_scope_clarification BEGIN
    SELECT RAISE(ABORT, 'topic scope clarification is append-only');
END;
CREATE TRIGGER topic_scope_clarification_no_update
BEFORE UPDATE ON topic_scope_clarification BEGIN
    SELECT RAISE(ABORT, 'topic scope clarification is append-only');
END;
CREATE TRIGGER topic_segments_no_delete BEFORE DELETE ON topic_segments BEGIN
    SELECT RAISE(ABORT, 'topic segments are append-only'); END;
CREATE TRIGGER topic_segments_no_update BEFORE UPDATE ON topic_segments BEGIN
    SELECT RAISE(ABORT, 'topic segments are append-only'); END;
CREATE TRIGGER turn_semantics_no_delete BEFORE DELETE ON turn_semantics BEGIN
    SELECT RAISE(ABORT, 'turn semantics are immutable');
END;
CREATE TRIGGER turn_semantics_no_update BEFORE UPDATE ON turn_semantics BEGIN
    SELECT RAISE(ABORT, 'turn semantics are immutable');
END;
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(1, datetime('now'), 'vericarry-es-is-v1');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(2, datetime('now'), 'vericarry-es-is-v2');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(3, datetime('now'), 'vericarry-es-is-v3');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(4, datetime('now'), 'vericarry-chat-persistence-v4');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(5, datetime('now'), 'vericarry-file-content-settle-v5');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(6, datetime('now'), 'vericarry-demand-retrieval-settlement-v6');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(7, datetime('now'), 'vericarry-schema-repair-v7');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(8, datetime('now'), 'vericarry-is-carrier-v8');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(9, datetime('now'), 'vericarry-es-is-loop-v9');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(10, datetime('now'), 'vericarry-settlement-summaries-v10');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(11, datetime('now'), 'vericarry-settlement-consumption-v11');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(12, datetime('now'), 'vericarry-snapshot-reference-v12');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(13, datetime('now'), 'vericarry-managed-idempotency-v13');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(14, datetime('now'), 'vericarry-information-reuse-v14');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(15, datetime('now'), 'vericarry-chat-turn-eligibility-v15');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(16, datetime('now'), 'vericarry-external-turn-provenance-v16');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(17, datetime('now'), 'vericarry-settlement-source-identity-v17');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(18, datetime('now'), 'vericarry-es-tokenizer-identity-v18');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(19, datetime('now'), 'vericarry-es-graph-ownership-v19');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(20, datetime('now'), 'vericarry-retrieval-input-basis-version-v20');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(21, datetime('now'), 'vericarry-es-legacy-null-graph-columns-v21');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(22, datetime('now'), 'vericarry-dependency-edge-unique-v22');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(23, datetime('now'), 'vericarry-settlement-validity-ledger-v23');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(24, datetime('now'), 'vericarry-chat-turn-ledger-v24');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(25, datetime('now'), 'vericarry-project-notes-v25');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(26, datetime('now'), 'vericarry-external-file-title-v26');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(27, datetime('now'), 'vericarry-object-fts-trigram-v27');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(28, datetime('now'), 'vericarry-object-fts-settled-only-v28');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(29, datetime('now'), 'vericarry-drop-demand-input-candidates-v29: deleted 0 rows');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(30, datetime('now'), 'vericarry-settlement-query-excerpt-v30: shortened 0 rows to 200 chars');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(31, datetime('now'), 'vericarry-turn-digests-v31');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(32, datetime('now'), 'vericarry-spaces-v32: 0 spaces');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(33, datetime('now'), 'vericarry-root-locator-inode-v33');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(34, datetime('now'), 'vericarry-dependency-intervals-v34');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(35, datetime('now'), 'vericarry-turn-ledger-origin-v35');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(36, datetime('now'), 'vericarry-result-contract-identity-v36');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(37, datetime('now'), 'vericarry-chat-message-corrections-v37');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(38, datetime('now'), 'vericarry-root-device-inode-v38');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(39, datetime('now'), 'vericarry-root-identity-adoption-v39');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(40, datetime('now'), 'vericarry-settlement-risk-notices-v40');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(41, datetime('now'), 'vericarry-execution-state-lifecycle-enum-v41');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(42, datetime('now'), 'vericarry-retrieval-root-scope-column-v42');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(43, datetime('now'), 'vericarry-object-fts-scope-reassert-v43');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(44, datetime('now'), 'vericarry-object-fts-self-bounded-v44');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(45, datetime('now'), 'vericarry-object-fts-current-reference-projection-v45');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(46, datetime('now'), 'vericarry-logical-agent-continuity-v46');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(47, datetime('now'), 'vericarry-mcp-client-identity-v47');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(48, datetime('now'), 'vericarry-local-agent-owner-namespace-v48');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(49, datetime('now'), 'vericarry-owner-only-note-namespaces-v49');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(50, datetime('now'), 'vericarry-stable-external-source-dependencies-v50');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(51, datetime('now'), 'vericarry-es-branch-scoped-dependency-edges-v51');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(52, datetime('now'), 'vericarry-project-note-kind-normalization-v52');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(53, datetime('now'), 'vericarry-retrieval-echo-not-searchable-v53');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(54, datetime('now'), 'vericarry-is-retrieval-settlement-not-searchable-v54');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(55, datetime('now'), 'vericarry-topic-chain-v55');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(56, datetime('now'), 'vericarry-turn-digest-attribution-v56');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(57, datetime('now'), 'vericarry-server-turn-settlement-v57');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(58, datetime('now'), 'vericarry-settlement-fact-body-v58');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(59, datetime('now'), 'vericarry-project-note-search-v59');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(60, datetime('now'), 'vericarry-element-digests-v60');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(61, datetime('now'), 'vericarry-prompt-shapes-v61');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(62, datetime('now'), 'vericarry-element-leg-identity-v62');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(63, datetime('now'), 'vericarry-project-notes-lookup-indexes-v63');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(64, datetime('now'), 'vericarry-turn-semantics-v64');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(65, datetime('now'), 'vericarry-turn-memory-v65');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(66, datetime('now'), 'vericarry-project-note-append-v66');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(67, datetime('now'), 'vericarry-prompt-shape-agent-v67');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(68, datetime('now'), 'vericarry-prompt-shape-retired-v68');
INSERT INTO schema_migrations(version, applied_at, checksum) VALUES(69, datetime('now'), 'vericarry-element-digest-cache-retired-v69');
"""

    /// Build a fresh store at the current schema in a single transaction.
    /// Only called when `schemaVersion() == 0` (a brand-new empty database);
    /// the data-backfill gates of the retired ladder were no-ops on an empty
    /// store, so the captured schema is the whole of what a fresh store needs.
    func createCurrentSchemaV69() throws {
        try rawExec("PRAGMA foreign_keys=OFF;")
        do {
            try transaction {
                try rawExec(Self.currentSchemaV69)
            }
        } catch {
            try? rawExec("PRAGMA foreign_keys=ON;")
            throw error
        }
        try rawExec("PRAGMA foreign_keys=ON;")
        // Creation ran with FK enforcement off (alphabetical table order has
        // forward references). Prove the committed schema is FK-clean before
        // declaring success; on an empty store this is trivially empty, and it
        // stays loud if a future edit introduces a dangling reference.
        let fk = try prepare("PRAGMA foreign_key_check;")
        defer { sqlite3_finalize(fk) }
        if try stepRowOrDone(fk) {
            throw DatabaseError.migrationMismatch(
                "one-shot v\(Self.currentSchemaVersion) create left foreign-key violations")
        }
    }
}
