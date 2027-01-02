import Foundation
import CSQLite

/// v76: Knowledge Package support (KNOWLEDGE_IMPORT_CONTRACT §5, ledger erratum
/// `ERRATUM_LEDGER_V76_2027-01-02.md`). The design documents called this step
/// "v75"; the product had already shipped `vericarry-is-source-guardrails-v75`,
/// so the real schema ledger step is v76.
///
/// Two changes only:
///   1. rebuild `note_sources` so `source_kind` can be `package` (SQLite cannot
///      alter a CHECK in place);
///   2. add the `kp_*` tables (staging, decisions, taint, provenance, status)
///      plus the local publisher ledger `kp_publications` named by the
///      Publication Contract §10.
///
/// No existing table other than `note_sources` is touched. Foreign keys are
/// suspended outside the transaction (the pragma is a no-op inside one) and the
/// violation count must not grow, the same discipline as the v71 rebuild.
extension ESISDatabase {
    static let schemaV76NoteSourcesRebuild = """
CREATE TABLE note_sources_v75(
    note_id TEXT NOT NULL REFERENCES project_notes(note_id),
    source_kind TEXT NOT NULL CHECK(source_kind IN
        ('turn','digest','settlement','note','object','node','package')),
    source_ref TEXT NOT NULL,
    quote TEXT,
    source_sha256 TEXT,
    recorded_at TEXT,
    PRIMARY KEY(note_id, source_kind, source_ref)
);
INSERT INTO note_sources_v75 SELECT * FROM note_sources;
DROP TABLE note_sources;
ALTER TABLE note_sources_v75 RENAME TO note_sources;
CREATE INDEX idx_note_sources_ref ON note_sources(source_kind, source_ref);
"""

    static let schemaV76KnowledgePackageTables = """
CREATE TABLE kp_publishers(
    key_id TEXT PRIMARY KEY,
    public_key TEXT NOT NULL,
    display_name TEXT,
    trust_state TEXT NOT NULL CHECK(trust_state IN ('new_key','tofu_confirmed','pinned','revoked')), -- v0.3.2 I5b: observed but untrusted keys may be staged
    first_seen_at TEXT NOT NULL,
    updated_at TEXT NOT NULL);

CREATE TABLE kp_packages(
    package_id TEXT PRIMARY KEY,             -- kp:<digest>
    package_name TEXT NOT NULL,
    package_version TEXT NOT NULL,
    package_lineage_id TEXT NOT NULL,        -- 系列身份（R7）
    digest TEXT NOT NULL,
    publisher_key_id TEXT NOT NULL REFERENCES kp_publishers(key_id),
    manifest_json TEXT NOT NULL,
    archive_path TEXT,                        -- 最终目录路径（两阶段暂存就位后）
    availability TEXT NOT NULL DEFAULT 'available'
        CHECK(availability IN ('available','unavailable')),  -- 文件系统缺失/清单不符时 fail-closed
    installed_at TEXT NOT NULL,
    source_channel TEXT,                      -- file | registry
    lineage_continuity TEXT NOT NULL DEFAULT 'unverified'
        CHECK(lineage_continuity IN ('unverified','partial','verified')),   -- v0.3（Spec §4.6）
    lifecycle TEXT NOT NULL DEFAULT 'published',          -- published|superseded|withdrawn
    operator_governance TEXT NOT NULL DEFAULT 'active',   -- active|flagged|restricted
    authorization TEXT NOT NULL DEFAULT 'active',         -- active|expired|revoked
    status_as_of TEXT);

CREATE TABLE kp_nodes(
    package_id TEXT NOT NULL REFERENCES kp_packages(package_id),
    node_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    node_type TEXT NOT NULL,
    title TEXT NOT NULL,
    content TEXT NOT NULL,
    epistemic_status TEXT NOT NULL,
    applicability_json TEXT,
    keywords_json TEXT NOT NULL DEFAULT '[]',
    provenance_refs_json TEXT NOT NULL DEFAULT '[]',   -- v0.3：节点级来源引用（Spec §3.1）
    evidence_refs_json TEXT NOT NULL DEFAULT '[]',     -- v0.3：节点级证据引用
    conflict INTEGER NOT NULL DEFAULT 0,
    content_sha256 TEXT NOT NULL,
    parent_topic TEXT,
    withheld_basis INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(package_id, node_id),
    FOREIGN KEY(package_id, parent_topic) REFERENCES kp_nodes(package_id, node_id)
        DEFERRABLE INITIALLY DEFERRED);

CREATE TABLE kp_relations(
    package_id TEXT NOT NULL REFERENCES kp_packages(package_id),
    relation_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    from_node TEXT,                                   -- v0.3：可空（缺失端）
    to_node TEXT,
    external_role TEXT CHECK(external_role IN ('from','to')),    -- v0.3
    unresolved_role TEXT CHECK(unresolved_role IN ('from','to')),-- v0.3
    boundary TEXT NOT NULL,
    target_ref TEXT,
    evidence TEXT,
    materialized_in_note_edge INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(package_id, relation_id),
    FOREIGN KEY(package_id, from_node) REFERENCES kp_nodes(package_id, node_id),
    FOREIGN KEY(package_id, to_node)   REFERENCES kp_nodes(package_id, node_id));

CREATE TABLE kp_sources(
    package_id TEXT NOT NULL REFERENCES kp_packages(package_id),
    source_id TEXT NOT NULL,
    source_kind TEXT NOT NULL,
    title TEXT,
    locator TEXT,
    disclosure TEXT NOT NULL,
    attestation TEXT NOT NULL,
    observed_at TEXT,
    sha256 TEXT,
    note TEXT,
    PRIMARY KEY(package_id, source_id));

CREATE TABLE kp_evidence(
    package_id TEXT NOT NULL REFERENCES kp_packages(package_id),
    evidence_id TEXT NOT NULL,
    source_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    claim TEXT,
    quote TEXT,
    quote_sha256 TEXT,                                -- v0.3
    locator TEXT,
    recorded_at TEXT,
    method TEXT,
    attachment TEXT,
    attachment_scan TEXT CHECK(attachment_scan IN ('scanned','unscanned_waived')),  -- v0.3.1：附件扫描状态（签名包内字段）
    reviews_json TEXT NOT NULL DEFAULT '[]',
    PRIMARY KEY(package_id, evidence_id),
    FOREIGN KEY(package_id, source_id) REFERENCES kp_sources(package_id, source_id));

CREATE TABLE kp_policy(
    package_id TEXT PRIMARY KEY REFERENCES kp_packages(package_id),
    permissions_json TEXT NOT NULL,
    inherited_restrictions_json TEXT NOT NULL DEFAULT '[]',
    citation_required INTEGER NOT NULL DEFAULT 1,
    attribution_text TEXT,
    terms_text TEXT,
    expires_at TEXT);                                 -- v0.3：RFC3339 或 NULL

CREATE TABLE kp_decisions(
    decision_seq INTEGER PRIMARY KEY AUTOINCREMENT,
    package_id TEXT NOT NULL,
    node_id TEXT NOT NULL,
    decision TEXT NOT NULL CHECK(decision IN ('accept','reject','stage')),
    decided_at TEXT NOT NULL,
    rationale TEXT);

CREATE TABLE kp_links(
    package_id TEXT NOT NULL,
    node_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    local_node_id TEXT NOT NULL,              -- ext:<sha256 hex64>（I9.1）
    acceptance TEXT NOT NULL CHECK(acceptance IN ('accepted','rejected','staged')),
    decided_at TEXT NOT NULL,
    mirror_local_digest TEXT,                 -- v0.3：I9.2 的本地镜像投影哈希（与 content_sha256 无关）
    local_state TEXT NOT NULL DEFAULT 'mirrored'
        CHECK(local_state IN ('mirrored','locally_modified','forked')),
    PRIMARY KEY(package_id, node_id));

CREATE TABLE kp_taint(                        -- v0.3：权限 taint（I9b）
    local_node_id TEXT NOT NULL,
    package_id TEXT NOT NULL,                 -- 贡献 flag 的包；未知来源用保留值 'unknown'
    flag TEXT NOT NULL CHECK(flag IN ('no_external_model','no_use','no_derive','no_redistribute')),
    inherited_from TEXT,                      -- 上游 local_node_id；直接导入为 NULL
    created_at TEXT NOT NULL,
    PRIMARY KEY(local_node_id, package_id, flag));

-- v0.3.2：未知来源的独立持久化状态（I9c）；不写成四个 no_* flag
CREATE TABLE kp_provenance(
    local_node_id TEXT PRIMARY KEY,
    state TEXT NOT NULL CHECK(state IN ('unknown_provenance','declared_local')),
    origin_kind TEXT NOT NULL CHECK(origin_kind IN ('derived_fragment','unknown')),
    detail TEXT,                              -- 可追溯信息（父片段/来源节点 id 的 JSON 数组），无则 NULL
    declared_by TEXT,                         -- declared_local 时：执行「来源确认」的本地用户标识（可省）
    declared_at TEXT,                         -- RFC3339
    note TEXT);                               -- 用户「内容重新声明」的来源说明（可空）

-- v0.3.2：状态转换只增记录（before → after）
CREATE TABLE kp_provenance_events(
    event_seq INTEGER PRIMARY KEY AUTOINCREMENT,
    local_node_id TEXT NOT NULL,
    from_state TEXT NOT NULL,
    to_state TEXT NOT NULL,
    event TEXT NOT NULL CHECK(event IN ('created','source_declared')),
    actor TEXT,
    at TEXT NOT NULL,
    note TEXT);

CREATE TABLE kp_retractions(                  -- v0.3：tombstone（可未验证）
    package_id TEXT NOT NULL,
    node_id TEXT NOT NULL,
    last_revision INTEGER,
    reason TEXT,
    unverified INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY(package_id, node_id));

-- v0.3：争议 / 审查（与 Registry §3.3 对齐；均只增）
CREATE TABLE kp_reviews(
    package_id TEXT NOT NULL, review_id TEXT NOT NULL, node_id TEXT,
    reviewer_key_id TEXT NOT NULL, body TEXT,
    actor_seq INTEGER NOT NULL, received_seq INTEGER NOT NULL, received_at TEXT NOT NULL,
    PRIMARY KEY(package_id, review_id));
CREATE TABLE kp_disputes(
    package_id TEXT NOT NULL, dispute_id TEXT NOT NULL, node_id TEXT,
    actor_key_id TEXT NOT NULL, statement TEXT NOT NULL,
    actor_seq INTEGER NOT NULL, received_seq INTEGER NOT NULL,
    PRIMARY KEY(package_id, dispute_id));
CREATE TABLE kp_dispute_events(
    package_id TEXT NOT NULL, dispute_id TEXT NOT NULL, event_id TEXT NOT NULL,
    event_kind TEXT NOT NULL CHECK(event_kind IN ('withdraw','resolve')),
    actor_key_id TEXT NOT NULL, actor_seq INTEGER NOT NULL, received_seq INTEGER NOT NULL,
    body TEXT, PRIMARY KEY(package_id, event_id));

-- v0.3：轮换链（复合主键：seq 只在链内递增）
CREATE TABLE kp_key_rotations(
    lineage_root_key_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    old_key_id TEXT NOT NULL,
    new_key_id TEXT NOT NULL,
    rotation_json TEXT NOT NULL,
    verified INTEGER NOT NULL DEFAULT 0,
    fetched_at TEXT NOT NULL,
    PRIMARY KEY(lineage_root_key_id, seq));

CREATE TABLE kp_key_events(
    key_id TEXT NOT NULL,
    actor_seq INTEGER NOT NULL,
    event_kind TEXT NOT NULL CHECK(event_kind IN ('revoked','superseded_key')),
    signed_event_json TEXT NOT NULL,
    fetched_at TEXT NOT NULL,
    PRIMARY KEY(key_id, actor_seq));

CREATE TABLE kp_conflicts(
    conflict_id INTEGER PRIMARY KEY AUTOINCREMENT,
    package_id TEXT NOT NULL, node_id TEXT NOT NULL, local_node_id TEXT,
    class TEXT NOT NULL CHECK(class IN
        ('identical','possible_duplicate','possible_conflict','supplements','supersedes_candidate')),
    rationale_json TEXT NOT NULL, created_at TEXT NOT NULL);

-- v0.3：同时保存 received_seq（Registry 游标）与 actor_seq（签名内）
CREATE TABLE kp_status_events(
    package_id TEXT NOT NULL,
    received_seq INTEGER NOT NULL,
    actor_seq INTEGER NOT NULL,
    dimension TEXT NOT NULL CHECK(dimension IN ('lifecycle','operator','authorization')),
    event_kind TEXT NOT NULL,
    actor_key_id TEXT,
    signed_event_json TEXT NOT NULL,
    fetched_at TEXT NOT NULL,
    PRIMARY KEY(package_id, received_seq));

CREATE VIEW kp_package_status AS
SELECT p.package_id, p.package_name, p.package_version, p.package_lineage_id, p.lineage_continuity,
       COALESCE(lc.event_kind, 'published') AS lifecycle,
       CASE WHEN EXISTS (SELECT 1 FROM kp_disputes d
                          WHERE d.package_id=p.package_id
                            AND NOT EXISTS (SELECT 1 FROM kp_dispute_events de
                                             WHERE de.package_id=d.package_id
                                               AND de.dispute_id=d.dispute_id)) THEN 'disputed'
            WHEN EXISTS (SELECT 1 FROM kp_reviews v WHERE v.package_id=p.package_id) THEN 'reviewed'
            ELSE 'unreviewed' END AS review_state,
       COALESCE(op.event_kind, 'active') AS operator_governance,
       COALESCE(az.event_kind,
                CASE WHEN pol.expires_at IS NOT NULL
                      AND pol.expires_at <= strftime('%Y-%m-%dT%H:%M:%SZ','now')
                     THEN 'expired' ELSE 'active' END) AS authorization,
       p.status_as_of
  FROM kp_packages p
  LEFT JOIN kp_policy pol ON pol.package_id = p.package_id
  LEFT JOIN kp_status_events lc ON lc.package_id=p.package_id AND lc.dimension='lifecycle'
       AND lc.received_seq=(SELECT MAX(x.received_seq) FROM kp_status_events x
                             WHERE x.package_id=p.package_id AND x.dimension='lifecycle')
  LEFT JOIN kp_status_events op ON op.package_id=p.package_id AND op.dimension='operator'
       AND op.received_seq=(SELECT MAX(x.received_seq) FROM kp_status_events x
                             WHERE x.package_id=p.package_id AND x.dimension='operator')
  LEFT JOIN kp_status_events az ON az.package_id=p.package_id AND az.dimension='authorization'
       AND az.received_seq=(SELECT MAX(x.received_seq) FROM kp_status_events x
                             WHERE x.package_id=p.package_id AND x.dimension='authorization');

CREATE TABLE kp_publications(
    package_id TEXT PRIMARY KEY,
    package_digest TEXT NOT NULL,
    package_lineage_id TEXT NOT NULL,
    package_name TEXT NOT NULL,
    package_version TEXT NOT NULL,
    preview_digest TEXT NOT NULL,
    written_at TEXT NOT NULL,
    archive_path TEXT NOT NULL,
    options_json TEXT NOT NULL,
    waivers_json TEXT NOT NULL DEFAULT '[]');
CREATE INDEX idx_kp_publications_lineage ON kp_publications(package_lineage_id, written_at);
"""

    /// Views and triggers that name `note_sources`. The rebuild below drops the
    /// table inside its transaction and SQLite re-parses every view and trigger
    /// whenever a table is renamed; with `note_sources` momentarily absent that
    /// re-parse fails on SQLite 3.45 (the ubuntu-24.04 system copy) with
    /// `error in view note_inbox: no such table: main.note_sources` — the same
    /// 3.45 behaviour `spaceTurnsDDL` records for v71. Capture these objects
    /// first, drop them, rebuild, then restore them verbatim: the store keeps
    /// exactly the view SQL it had (no second copy to drift), and the rename
    /// never runs against a dangling reference.
    private func kpSchemaDependents(referencing table: String) throws
        -> [(type: String, name: String, sql: String)]
    {
        let stmt = try prepare("""
        SELECT type, name, sql FROM sqlite_master
         WHERE type IN ('view','trigger') AND sql IS NOT NULL
         ORDER BY rowid;
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [(type: String, name: String, sql: String)] = []
        while try stepRowOrDone(stmt) {
            let type = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let name = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let sql = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            if Self.schemaSQL(sql, mentions: table) {
                out.append((type: type, name: name, sql: sql))
            }
        }
        return out
    }

    /// Identifier-boundary match: `note_sources_v75` and `idx_note_sources_ref`
    /// are not `note_sources`.
    static func schemaSQL(_ sql: String, mentions table: String) -> Bool {
        func isWordCharacter(_ character: Character?) -> Bool {
            guard let character else { return false }
            return character.isLetter || character.isNumber || character == "_"
        }
        var searchRange = sql.startIndex..<sql.endIndex
        while let match = sql.range(of: table, range: searchRange) {
            let before = match.lowerBound == sql.startIndex
                ? nil : sql[sql.index(before: match.lowerBound)]
            let after = match.upperBound == sql.endIndex ? nil : sql[match.upperBound]
            if !isWordCharacter(before), !isWordCharacter(after) { return true }
            searchRange = match.upperBound..<sql.endIndex
        }
        return false
    }

    /// Apply the v76 Knowledge Package step to a v75 store.
    func applyKnowledgePackageSchemaV76() throws {
        let before = try kpForeignKeyViolationCount()
        try rawExec("PRAGMA foreign_keys=OFF;")
        do {
            try transaction {
                let dependents = try kpSchemaDependents(referencing: "note_sources")
                for dependent in dependents {
                    try rawExec("DROP \(dependent.type) IF EXISTS \"\(dependent.name)\";")
                }
                try rawExec(Self.schemaV76NoteSourcesRebuild)
                try rawExec(Self.schemaV76KnowledgePackageTables)
                for dependent in dependents {
                    try rawExec(dependent.sql + ";")
                }
                try rawExec("""
                INSERT INTO schema_migrations(version, applied_at, checksum)
                VALUES(76, datetime('now'), 'vericarry-is-knowledge-package-v76');
                """)
            }
        } catch {
            try? rawExec("PRAGMA foreign_keys=ON;")
            throw error
        }
        try rawExec("PRAGMA foreign_keys=ON;")
        let after = try kpForeignKeyViolationCount()
        if after > before {
            throw DatabaseError.migrationMismatch(
                "v76 knowledge-package rebuild added foreign-key violations \(before) → \(after)")
        }
    }

    private func kpForeignKeyViolationCount() throws -> Int {
        let stmt = try prepare("PRAGMA foreign_key_check;")
        defer { sqlite3_finalize(stmt) }
        var count = 0
        while try stepRowOrDone(stmt) { count += 1 }
        return count
    }
}
