#!/usr/bin/env python3
"""KP schema step migration audit (KNOWLEDGE_IMPORT_CONTRACT §7, M1–M15).

The Knowledge Package design adds one change to the existing IS schema: the
`note_sources.source_kind` CHECK gains `'package'` (the table is rebuilt,
because SQLite cannot alter a CHECK) and a family of `kp_*` tables is added.
The import contract says this change may not land until its effect on a real
personal store has been audited (M1–M15) on a **copy** of a real database.

This script is that audit. It never opens the live store read-write:

  * the source store is read through a read-only connection and copied with
    `VACUUM INTO`;
  * every step after that runs on scratch copies under `--work`;
  * M11 (the consumption protocol) is exercised against a scratch copy with a
    throwaway `VERICARRY_HOME`.

Version numbering note. The design documents call this step "v75" because they
were written when the product's schema head was v74. The product has since
shipped `vericarry-is-source-guardrails-v75`, so in the real ledger this step
is v76. The script accepts a real v74 store (it first applies the product's
own v75 step, text taken from ESISDatabaseCurrentSchema.swift) or a real v75
store, and records the step as v76.

Usage:
  python3 tools/kp_migration_audit.py \
      --source ~/.vericarry/generations/20261231-225001/backup-vericarry-preB.sqlite3 \
      --work /tmp/kp-audit \
      --report docs/acceptance/kp_migration_audit_20270102/report.json \
      --server .build/release/vericarry-server
      [--older-sample ~/path/to/real-v73-store.sqlite3]

Exit code 0 only when no item FAILed. Unexecuted items are reported as
UNEXECUTED, never as PASS: M9 (older-store upgrade path) needs a real
v73-or-older store, so it stays UNEXECUTED unless `--older-sample` is given.
"""

from __future__ import annotations

import argparse
import contextlib
import datetime as _dt
import hashlib
import json
import os
import re
import shutil
import socket
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

# --------------------------------------------------------------------------
# Schema step identity
# --------------------------------------------------------------------------

VERSION_BEFORE = 75          # the product's current head (source-guardrails)
VERSION_STEP = 76            # the KP step, "v75" in the design documents
STEP_CHECKSUM = "vericarry-is-knowledge-package-v76"
PRODUCT_V75_CHECKSUM = "vericarry-is-source-guardrails-v75"

# --------------------------------------------------------------------------
# SQL: the product's own shipped v74 step (text copied from
# ESISDatabaseCurrentSchema.swift, `schemaV74KnowledgeStructure`).
# Used only by M9 (older-store upgrade path): a v73 sample is brought
# forward to v75 by the product's own steps before the KP step runs.
# --------------------------------------------------------------------------

SQL_PRODUCT_V74 = r'''CREATE TABLE note_sources(
    note_id TEXT NOT NULL REFERENCES project_notes(note_id),
    source_kind TEXT NOT NULL CHECK(source_kind IN ('turn','digest','settlement','note','object','node')),
    source_ref TEXT NOT NULL,
    quote TEXT,
    source_sha256 TEXT,
    recorded_at TEXT,
    PRIMARY KEY(note_id, source_kind, source_ref)
);
CREATE INDEX idx_note_sources_ref ON note_sources(source_kind, source_ref);

CREATE TABLE note_edges(
    edge_seq INTEGER PRIMARY KEY AUTOINCREMENT,
    from_node TEXT NOT NULL,
    from_revision INTEGER NOT NULL CHECK(from_revision>0),
    to_node TEXT NOT NULL,
    kind TEXT NOT NULL CHECK(kind IN (
        'part_of','supports','derived_from','supersedes','conflicts_with',
        'supplements','same_topic','qualifies')),
    evidence TEXT,
    created_at TEXT NOT NULL,
    UNIQUE(from_node, from_revision, to_node, kind)
);
CREATE INDEX idx_note_edges_from ON note_edges(from_node, from_revision);
CREATE INDEX idx_note_edges_to ON note_edges(to_node);

CREATE TABLE note_revisions(
    node_id TEXT NOT NULL,
    revision INTEGER NOT NULL CHECK(revision>0),
    note_id TEXT NOT NULL UNIQUE REFERENCES project_notes(note_id),
    room_id TEXT REFERENCES spaces(space_id),
    kind TEXT NOT NULL CHECK(kind IN (
        'room_brief','digest','topic','question','fact','explanation','conclusion','condition')),
    title TEXT NOT NULL,
    keywords TEXT NOT NULL DEFAULT '[]',
    conflict INTEGER NOT NULL DEFAULT 0 CHECK(conflict IN (0,1)),
    status TEXT NOT NULL DEFAULT 'active' CHECK(status IN ('active','retired')),
    created_at TEXT NOT NULL,
    PRIMARY KEY(node_id, revision)
);
CREATE INDEX idx_note_revisions_room ON note_revisions(room_id, status, kind);
CREATE INDEX idx_note_revisions_note ON note_revisions(note_id);

CREATE TABLE note_lineage(
    old_ref TEXT NOT NULL,
    new_ref TEXT NOT NULL,
    kind TEXT NOT NULL,
    PRIMARY KEY(old_ref, new_ref, kind)
);

CREATE TABLE note_keywords(
    note_id TEXT NOT NULL REFERENCES project_notes(note_id),
    keyword_id INTEGER NOT NULL REFERENCES keywords(keyword_id) ON DELETE CASCADE,
    PRIMARY KEY(note_id, keyword_id)
);

CREATE VIEW note_current AS
SELECT r.node_id, r.room_id, r.kind, r.revision, r.note_id AS version_id,
       r.title, p.claim AS body, r.keywords, r.conflict, r.status, r.created_at
  FROM note_revisions r
  JOIN project_notes p ON p.note_id = r.note_id
 WHERE r.revision = (SELECT MAX(q.revision) FROM note_revisions q
                      WHERE q.node_id = r.node_id);

CREATE VIEW note_current_edges AS
SELECT e.edge_seq, e.from_node, e.from_revision, e.to_node, e.kind,
       e.evidence, e.created_at
  FROM note_edges e
 WHERE e.from_revision = (SELECT MAX(q.revision) FROM note_revisions q
                           WHERE q.node_id = e.from_node)
   AND EXISTS (SELECT 1 FROM note_revisions f
                WHERE f.node_id = e.from_node
                  AND f.revision = e.from_revision
                  AND f.status = 'active'
                  AND f.revision = (SELECT MAX(q.revision) FROM note_revisions q
                                     WHERE q.node_id = f.node_id))
   AND EXISTS (SELECT 1 FROM note_revisions t
                WHERE t.node_id = e.to_node
                  AND t.status = 'active'
                  AND t.revision = (SELECT MAX(q.revision) FROM note_revisions q
                                     WHERE q.node_id = t.node_id));

CREATE VIEW note_inbox AS
SELECT st.session_id, st.turn_index, st.space_id, td.created_at AS digest_created_at
  FROM space_turns st
  LEFT JOIN turn_digests td
         ON td.session_id = st.session_id AND td.turn_index = st.turn_index
 WHERE NOT EXISTS (
       SELECT 1 FROM note_revisions r
         JOIN note_sources ns ON ns.note_id = r.note_id
        WHERE r.revision = (SELECT MAX(q.revision) FROM note_revisions q
                             WHERE q.node_id = r.node_id)
          AND r.status = 'active'
          AND r.kind <> 'room_brief'
          AND ns.source_kind = 'turn'
          AND ns.source_ref = 'session:' || st.session_id || '#t' || st.turn_index
 )
   AND NOT EXISTS (
       SELECT 1 FROM note_lineage l
        WHERE l.kind = 'not_retained'
          AND l.old_ref = 'session:' || st.session_id || '#t' || st.turn_index
 );

INSERT INTO schema_migrations(version, applied_at, checksum)
VALUES(74, datetime('now'), 'vericarry-is-knowledge-structure-v74');
'''

# --------------------------------------------------------------------------
# SQL: the product's own shipped v75 step (text copied from
# ESISDatabaseCurrentSchema.swift, `schemaV75SourceGuard`).
# --------------------------------------------------------------------------

SQL_PRODUCT_V75 = r'''DROP INDEX IF EXISTS idx_information_demands_client_identity;
DROP INDEX IF EXISTS idx_information_demands_continuity;
DROP INDEX IF EXISTS idx_information_demands_request;
CREATE INDEX idx_information_demands_client_identity
    ON information_demands(client_identity_id, state)
    WHERE client_identity_id IS NOT NULL;
CREATE INDEX idx_information_demands_continuity
    ON information_demands(continuity_id, state) WHERE continuity_id IS NOT NULL;
CREATE INDEX idx_information_demands_request
    ON information_demands(session_id, request_identity, state);

CREATE TABLE IF NOT EXISTS session_turn_highwater(
    session_id TEXT PRIMARY KEY,
    max_turn_index INTEGER NOT NULL CHECK(max_turn_index>0)
);
INSERT OR IGNORE INTO session_turn_highwater(session_id, max_turn_index)
SELECT session_id, MAX(turn_index) FROM (
    SELECT substr(source_ref, 9, instr(source_ref, '#t') - 9) AS session_id,
           CAST(substr(source_ref, instr(source_ref, '#t') + 2) AS INTEGER) AS turn_index
      FROM note_sources
     WHERE source_ref LIKE 'session:%#t%'
    UNION ALL
    SELECT session_id, turn_index FROM turn_digests
    UNION ALL
    SELECT session_id, turn_index FROM chat_turn_ledger
) GROUP BY session_id HAVING MAX(turn_index) > 0;
INSERT INTO schema_migrations(version, applied_at, checksum)
VALUES(75, datetime('now'), 'vericarry-is-source-guardrails-v75');'''

# --------------------------------------------------------------------------
# SQL: the KP step. Block 0 is Import Contract §5.1 (rebuild note_sources),
# block 1 is §5.2 (kp_* tables + kp_package_status view). Copied verbatim from
# `docs/research/knowledge-package/KNOWLEDGE_IMPORT_CONTRACT.md` (v0.3.2).
# --------------------------------------------------------------------------

SQL_KP_REBUILD = r'''-- SQLite 不能修改 CHECK：重建 note_sources，加入 'package'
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
'''

SQL_KP_NEW_TABLES = r'''CREATE TABLE kp_publishers(
    key_id TEXT PRIMARY KEY,
    public_key TEXT NOT NULL,
    display_name TEXT,
    trust_state TEXT NOT NULL CHECK(trust_state IN ('tofu_confirmed','pinned','revoked')),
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
'''

SQL_KP_STEP = SQL_KP_REBUILD + "\n" + SQL_KP_NEW_TABLES + "\n" + (
    "INSERT INTO schema_migrations(version, applied_at, checksum)\n"
    f"VALUES({VERSION_STEP}, datetime('now'), '{STEP_CHECKSUM}');\n"
)


# --------------------------------------------------------------------------
# Small helpers
# --------------------------------------------------------------------------

def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def display_path(path: Path) -> str:
    """`~`-relative label so a committed report never carries a user name."""
    try:
        return "~/" + str(path.relative_to(Path.home()))
    except ValueError:
        return str(path)


def ro(path: Path) -> sqlite3.Connection:
    """Read-only connection (never writes, never migrates)."""
    return sqlite3.connect(f"file:{path}?mode=ro", uri=True)


def rw(path: Path) -> sqlite3.Connection:
    """Autocommit connection: the caller owns BEGIN/COMMIT explicitly."""
    con = sqlite3.connect(str(path), isolation_level=None)
    con.execute("PRAGMA busy_timeout=10000")
    return con


def scalar(con: sqlite3.Connection, sql: str, args: tuple = ()):
    row = con.execute(sql, args).fetchone()
    return row[0] if row else None


def schema_head(con: sqlite3.Connection) -> int:
    v = scalar(con, "SELECT MAX(version) FROM schema_migrations")
    return int(v) if v is not None else 0


def _cell(v) -> str:
    if v is None:
        return "\x00"
    if isinstance(v, (bytes, bytearray, memoryview)):
        return "x'" + bytes(v).hex() + "'"
    return str(v)


def rows_digest(con: sqlite3.Connection, table: str, cols=None) -> str:
    """sha256 over the whole table (or a column list), row order independent."""
    if cols is None:
        cols = [r[1] for r in con.execute(f"PRAGMA table_info({table})")]
    qcols = ",".join(cols)
    lines = []
    for row in con.execute(f"SELECT {qcols} FROM {table}"):
        lines.append("\x1f".join(_cell(v) for v in row))
    body = "\n".join(sorted(lines))
    return hashlib.sha256(body.encode("utf-8", "surrogateescape")).hexdigest()


def table_counts(con: sqlite3.Connection) -> dict:
    out = {}
    names = [r[0] for r in con.execute(
        "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
    for n in names:
        try:
            out[n] = con.execute(f'SELECT COUNT(*) FROM "{n}"').fetchone()[0]
        except sqlite3.Error:
            out[n] = None
    return out


def master_sql(con: sqlite3.Connection) -> dict:
    """(type, name) -> sql, for every schema object (autoindex sql is NULL)."""
    out = {}
    for t, n, s in con.execute(
            "SELECT type, name, sql FROM sqlite_master ORDER BY type, name"):
        if s is None:
            continue
        out[(t, n)] = s
    return out


def query_plan(con: sqlite3.Connection, sql: str, args: tuple = ()):
    try:
        rows = con.execute("EXPLAIN QUERY PLAN " + sql, args).fetchall()
    except sqlite3.Error as e:
        return ["ERROR " + str(e)]
    return [r[-1] for r in rows]


@contextlib.contextmanager
def rolled_back(con: sqlite3.Connection):
    """Run statements in a transaction that is always rolled back."""
    con.execute("BEGIN")
    try:
        yield con
    finally:
        con.execute("ROLLBACK")


# --------------------------------------------------------------------------
# Migration steps
# --------------------------------------------------------------------------

def apply_product_v75(con: sqlite3.Connection) -> None:
    """The product's own v74→v75 step, verbatim from the Swift source."""
    head = schema_head(con)
    if head == VERSION_BEFORE:
        return
    if head != 74:
        raise RuntimeError(f"expected a v74 or v75 store, got v{head}")
    con.executescript("BEGIN IMMEDIATE;\n" + SQL_PRODUCT_V75 + "\nCOMMIT;")
    if schema_head(con) != VERSION_BEFORE:
        raise RuntimeError("product v75 step did not reach v75")


def apply_product_v74(con: sqlite3.Connection) -> None:
    """The product's own v73→v74 step, verbatim from the Swift source.

    Mirrors `applyKnowledgeStructureSchemaV74`: the knowledge-structure SQL
    runs in one transaction, and a store whose legacy refinement graph is
    empty drops the `refine_*` objects (a store that still carries a
    non-empty refinement graph keeps them untouched).
    """
    head = schema_head(con)
    if head >= 74:
        return
    if head != 73:
        raise RuntimeError(f"expected a v73 store for the v74 step, got v{head}")
    con.executescript("BEGIN IMMEDIATE;\n" + SQL_PRODUCT_V74 + "\nCOMMIT;")
    if schema_head(con) != 74:
        raise RuntimeError("product v74 step did not reach v74")
    if scalar(con, "SELECT COUNT(*) FROM refine_nodes") == 0:
        con.execute("BEGIN IMMEDIATE")
        try:
            for view in ("refine_inbox", "refine_recheck",
                         "refine_current_nodes", "refine_current_edges"):
                con.execute(f"DROP VIEW IF EXISTS {view}")
            for table in ("refine_edges", "refine_node_sources",
                          "refine_node_versions", "refine_nodes", "refine_lineage"):
                con.execute(f"DROP TABLE IF EXISTS {table}")
            con.execute("COMMIT")
        except sqlite3.Error:
            with contextlib.suppress(sqlite3.Error):
                con.execute("ROLLBACK")
            raise


def apply_kp_step(con: sqlite3.Connection, interrupt_after=None):
    """Apply the KP schema step (v76) in one transaction.

    `interrupt_after`: None → run to COMMIT.
    `"rebuild"` → run the note_sources rebuild part then ROLLBACK.
    `"all"` → run the full step then ROLLBACK.
    Returns True when the step was applied, False when already at v76.
    """
    head = schema_head(con)
    if head == VERSION_STEP and interrupt_after is None:
        return False
    if head != VERSION_BEFORE:
        raise RuntimeError(f"expected v{VERSION_BEFORE} store, got v{head}")
    con.execute("PRAGMA foreign_keys=OFF")
    try:
        if interrupt_after == "rebuild":
            script = ("BEGIN IMMEDIATE;\n" + SQL_KP_REBUILD + "\nROLLBACK;")
        elif interrupt_after == "all":
            script = ("BEGIN IMMEDIATE;\n" + SQL_KP_STEP + "\nROLLBACK;")
        else:
            script = ("BEGIN IMMEDIATE;\n" + SQL_KP_STEP + "\nCOMMIT;")
        try:
            con.executescript(script)
        except sqlite3.Error:
            with contextlib.suppress(sqlite3.Error):
                con.execute("ROLLBACK")
            raise
    finally:
        con.execute("PRAGMA foreign_keys=ON")
    if interrupt_after is None:
        if schema_head(con) != VERSION_STEP:
            raise RuntimeError("KP step committed but version is not 76")
        return True
    return False


# --------------------------------------------------------------------------
# M11: the consumption protocol against a scratch home
# --------------------------------------------------------------------------

UUID_RE = re.compile(
    r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")
TS_RE = re.compile(r"^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}")


# Per-request identity, not result content: the search response's demand id is
# a sha256 over the retrieval input (which carries a fresh timestamp), so two
# identical searches on the same store already disagree on it. Verified in the
# audit: two runs against two copies of the *same* v75 baseline returned the
# same `items` but a different `demand_id` / `result_sha256` /
# `retrieval_settlement_id`. They are masked; everything else is compared.
VOLATILE_KEYS = {"demand_id", "result_sha256", "retrieval_settlement_id"}


def normalise(obj):
    """Mask values that are fresh per run (UUIDs, timestamps, demand identity)."""
    if isinstance(obj, dict):
        return {k: ("<MASKED:" + k + ">" if k in VOLATILE_KEYS else normalise(v))
                for k, v in obj.items()}
    if isinstance(obj, list):
        return [normalise(v) for v in obj]
    if isinstance(obj, str):
        if UUID_RE.match(obj):
            return "<UUID>"
        if TS_RE.match(obj):
            return "<TS>"
    return obj


def _free_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def _http(method: str, url: str, body=None, timeout=30):
    data = None
    headers = {}
    if body is not None:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def run_protocol(server: Path, home: Path, db: Path):
    """Copy `db` into `home` as vericarry.sqlite3, start the server against it
    and run the five v20 protocol requests in order."""
    home.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(db, home / "vericarry.sqlite3")
    port = _free_port()
    env = dict(os.environ)
    env["VERICARRY_HOME"] = str(home)
    env["VERICARRY_HTTP_PORT"] = str(port)
    proc = subprocess.Popen([str(server)], env=env,
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL)
    base = f"http://127.0.0.1:{port}"
    try:
        up = False
        for _ in range(100):
            if proc.poll() is not None:
                break
            try:
                st, _ = _http("GET", base + "/health", timeout=1)
                if st == 200:
                    up = True
                    break
            except Exception:
                pass
            time.sleep(0.2)
        if not up:
            raise RuntimeError("vericarry-server did not come up (no /health)")

        out = []
        st, raw = _http("POST", base + "/v1/vericarry/search",
                        {"query": "VeriCarry", "limit": 3})
        out.append(("search", st, raw))
        search_body = json.loads(raw) if st == 200 else {}
        items = search_body.get("items") or []
        item_id = items[0]["item_id"] if items else ""
        demand_id = search_body.get("demand_id", "")

        st, raw = _http("GET", base + "/v1/vericarry/is/object?id=" +
                        urllib.parse.quote(item_id))
        out.append(("is/object", st, raw))

        st, raw = _http("POST", base + "/v1/vericarry/es/consume",
                        {"request_id": "kp-audit-consume",
                         "current_demand_id": demand_id,
                         "query": "VeriCarry"})
        out.append(("es/consume", st, raw))

        st, raw = _http("POST", base + "/v1/vericarry/chats/rounds",
                        {"request_id": "kp-audit-round",
                         "user": "KP migration audit probe question",
                         "assistant": "KP migration audit probe answer",
                         "session_id": "kp-migration-audit"})
        out.append(("chats/rounds", st, raw))

        st, raw = _http("POST", base + "/v1/vericarry/es/settle",
                        {"query": "KP migration audit probe",
                         "output": "KP migration audit probe output",
                         "dependencies": []})
        out.append(("es/settle", st, raw))
        return out
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def canon_response(status: int, raw: bytes):
    if status != 200:
        return {"status": status, "text": raw.decode("utf-8", "replace")[:400]}
    try:
        return {"status": status, "json": normalise(json.loads(raw))}
    except Exception:
        return {"status": status, "text": raw.decode("utf-8", "replace")[:400]}


# --------------------------------------------------------------------------
# The audit
# --------------------------------------------------------------------------

class Audit:
    def __init__(self):
        self.results = []

    def record(self, item: str, name: str, ok, detail: str, unexecuted=False):
        if unexecuted:
            status = "UNEXECUTED"
        else:
            status = "PASS" if ok else "FAIL"
        self.results.append({"item": item, "name": name,
                             "status": status, "detail": detail})
        print(f"{status:11s} {item:4s} {name}: {detail}", flush=True)
        return ok

    def failed(self) -> bool:
        return any(r["status"] == "FAIL" for r in self.results)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(
        description="KP schema step migration audit (M1–M15)")
    ap.add_argument("--source", required=True,
                    help="real v74 or v75 store (opened read-only)")
    ap.add_argument("--work", required=True, help="scratch directory (recreated)")
    ap.add_argument("--report", help="write the JSON report here")
    ap.add_argument("--server", help="vericarry-server binary for M11")
    ap.add_argument("--older-sample",
                    help="real v73 store for M9 (older-store upgrade path)")
    args = ap.parse_args(argv)

    source = Path(os.path.expanduser(args.source)).resolve()
    work = Path(os.path.expanduser(args.work)).resolve()
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)

    audit = Audit()

    # ---------------------------------------------------------------- M1
    snap = work / "m1-snapshot.sqlite3"
    with contextlib.closing(ro(source)) as c:
        c.execute("VACUUM INTO ?", (str(snap),))
    src_sha = sha256_file(source)
    snap_sha = sha256_file(snap)
    with contextlib.closing(ro(snap)) as c:
        src_head = schema_head(c)
        snap_count = scalar(c, "SELECT COUNT(*) FROM note_sources")
        snap_counts = table_counts(c)
    with contextlib.closing(ro(source)) as c:
        src_count = scalar(c, "SELECT COUNT(*) FROM note_sources")
    ok = (snap.exists() and snap_count == src_count and src_head in (74, 75))
    audit.record("M1", "snapshot", ok,
                 f"source v{src_head} sha256={src_sha[:16]}… "
                 f"note_sources={snap_count}; snapshot sha256={snap_sha[:16]}… "
                 f"tables={len(snap_counts)}")

    # ---------------------------------------------------------------- baseline
    base = work / "base-v75.sqlite3"
    shutil.copyfile(snap, base)
    with contextlib.closing(rw(base)) as c:
        before = schema_head(c)
        apply_product_v75(c)
        after = schema_head(c)
    prep_note = ("v74->v75 applied with the product's own schemaV75SourceGuard text"
                 if before == 74 else f"source already at v{after}; no prep step")
    print(f"INFO  prep   baseline v{before}->v{after}: {prep_note}", flush=True)

    # ---------------------------------------------------------------- migrate
    migrated = work / "migrated-v76.sqlite3"
    shutil.copyfile(base, migrated)
    with contextlib.closing(rw(migrated)) as c:
        applied = apply_kp_step(c)
    if not applied:
        audit.record("M?", "migrate", False, "step was not applied")
        return 2

    con_base = rw(base)
    con_mig = rw(migrated)
    try:
        # ------------------------------------------------------------ M2
        cols_pre = [r[1] for r in con_base.execute("PRAGMA table_info(note_sources)")]
        cols_post = [r[1] for r in con_mig.execute("PRAGMA table_info(note_sources)")]
        n_pre = scalar(con_base, "SELECT COUNT(*) FROM note_sources")
        n_post = scalar(con_mig, "SELECT COUNT(*) FROM note_sources")
        d_pre = rows_digest(con_base, "note_sources")
        d_post = rows_digest(con_mig, "note_sources")
        ok = (n_pre == n_post and d_pre == d_post and cols_pre == cols_post)
        audit.record("M2", "note_sources rows preserved", ok,
                     f"rows {n_pre}->{n_post}; hash {d_pre[:16]}..->{d_post[:16]}..; "
                     f"columns {'equal' if cols_pre == cols_post else 'DIFFER'}")

        # ------------------------------------------------------------ M3
        tbl_sql = scalar(con_mig,
                         "SELECT sql FROM sqlite_master WHERE name='note_sources'")
        has_pkg = "'package'" in tbl_sql
        some_note = scalar(con_mig, "SELECT note_id FROM project_notes LIMIT 1")
        pkg_ok = unknown_failed = dup_failed = False
        if some_note is not None:
            with rolled_back(con_mig):
                con_mig.execute(
                    "INSERT INTO note_sources(note_id, source_kind, source_ref,"
                    " quote, source_sha256, recorded_at) VALUES(?,?,?,?,?,?)",
                    (some_note, "package", "pkg:audit#n@1", None, "x",
                     "2027-01-02T00:00:00Z"))
                pkg_ok = True
            try:
                with rolled_back(con_mig):
                    con_mig.execute(
                        "INSERT INTO note_sources(note_id, source_kind, source_ref)"
                        " VALUES(?,?,?)", (some_note, "bogus-kind", "audit:x"))
            except sqlite3.IntegrityError:
                unknown_failed = True
            try:
                with rolled_back(con_mig):
                    con_mig.execute(
                        "INSERT INTO note_sources(note_id, source_kind, source_ref)"
                        " VALUES(?,?,?)", (some_note, "package", "pkg:audit#n@1"))
                    con_mig.execute(
                        "INSERT INTO note_sources(note_id, source_kind, source_ref)"
                        " VALUES(?,?,?)", (some_note, "package", "pkg:audit#n@1"))
            except sqlite3.IntegrityError:
                dup_failed = True
        ok = has_pkg and pkg_ok and unknown_failed and dup_failed
        audit.record("M3", "constraints restored", ok,
                     f"CHECK has 'package'={has_pkg}; insert package ok={pkg_ok}; "
                     f"unknown kind rejected={unknown_failed}; "
                     f"PK duplicate rejected={dup_failed}")

        # ------------------------------------------------------------ M4
        idx_pre = con_base.execute(
            "SELECT name, sql FROM sqlite_master WHERE type='index' AND tbl_name='note_sources'"
            " ORDER BY name").fetchall()
        idx_post = con_mig.execute(
            "SELECT name, sql FROM sqlite_master WHERE type='index' AND tbl_name='note_sources'"
            " ORDER BY name").fetchall()
        q1 = "SELECT COUNT(*) FROM note_sources WHERE note_id = ?"
        q2 = "SELECT COUNT(*) FROM note_sources WHERE source_kind = ? AND source_ref = ?"
        p1_pre = query_plan(con_base, q1, ("a",))
        p1_post = query_plan(con_mig, q1, ("a",))
        p2_pre = query_plan(con_base, q2, ("turn", "a"))
        p2_post = query_plan(con_mig, q2, ("turn", "a"))
        ok = (idx_pre == idx_post and p1_pre == p1_post and p2_pre == p2_post)
        audit.record("M4", "indexes restored", ok,
                     f"indexes {[r[0] for r in idx_post]}; "
                     f"plan(note_id) {p1_pre} == {p1_post}; "
                     f"plan(kind,ref) {p2_pre} == {p2_post}")

        # ------------------------------------------------------------ M5
        trg_pre = con_base.execute(
            "SELECT name, sql FROM sqlite_master WHERE type='trigger' AND tbl_name='note_sources'"
            " ORDER BY name").fetchall()
        trg_post = con_mig.execute(
            "SELECT name, sql FROM sqlite_master WHERE type='trigger' AND tbl_name='note_sources'"
            " ORDER BY name").fetchall()
        trg_ref_pre = con_base.execute(
            "SELECT name, sql FROM sqlite_master WHERE type='trigger' AND sql LIKE '%note_sources%'"
            " ORDER BY name").fetchall()
        trg_ref_post = con_mig.execute(
            "SELECT name, sql FROM sqlite_master WHERE type='trigger' AND sql LIKE '%note_sources%'"
            " ORDER BY name").fetchall()
        ok = trg_pre == trg_post and trg_ref_pre == trg_ref_post
        audit.record("M5", "triggers restored", ok,
                     f"triggers on note_sources: {len(trg_pre)}->{len(trg_post)} "
                     f"(none in the real store); triggers mentioning note_sources: "
                     f"{len(trg_ref_pre)}->{len(trg_ref_post)}")

        # ------------------------------------------------------------ M6
        fk_rows = con_mig.execute("PRAGMA foreign_key_check").fetchall()
        integrity = scalar(con_mig, "PRAGMA integrity_check")
        ok = len(fk_rows) == 0 and integrity == "ok"
        audit.record("M6", "foreign_key_check + integrity_check", ok,
                     f"foreign_key_check rows={len(fk_rows)}; integrity_check={integrity}")

        # ------------------------------------------------------------ M7
        refq = ("SELECT name, sql FROM sqlite_master WHERE type='table'"
                " AND sql LIKE '%REFERENCES note_sources%' ORDER BY name")
        ref_pre = con_base.execute(refq).fetchall()
        ref_post = con_mig.execute(refq).fetchall()
        ok = ref_pre == ref_post
        audit.record("M7", "foreign-key referencing tables", ok,
                     f"tables referencing note_sources: {len(ref_pre)}->{len(ref_post)} "
                     f"(none in the real store)")

        # ------------------------------------------------------------ M15
        objq = ("SELECT type, name, sql FROM sqlite_master"
                " WHERE sql LIKE '%note_sources%' AND name <> 'note_sources'"
                " ORDER BY type, name")
        obj_pre = con_base.execute(objq).fetchall()
        obj_post = con_mig.execute(objq).fetchall()
        inbox_pre = rows_digest(con_base, "note_inbox")
        inbox_post = rows_digest(con_mig, "note_inbox")
        # Deterministic pseudo-random sample: note_ids ordered by their own
        # sha256 (not by rowid / sort order).
        all_ids = [r[0] for r in con_base.execute(
            "SELECT DISTINCT note_id FROM note_sources")]
        sample = sorted(all_ids, key=lambda x: hashlib.sha256(
            x.encode("utf-8", "surrogateescape")).hexdigest())[:10]
        samples_equal = True
        join_equal = True
        join_rows = [0, 0]
        join_q = ("SELECT COUNT(*) FROM note_sources ns JOIN note_inbox ni"
                  " ON ns.source_ref = 'session:' || ni.session_id || '#t'"
                  " || ni.turn_index WHERE ns.note_id = ?")
        for nid in sample:
            a = scalar(con_base, "SELECT COUNT(*) FROM note_sources WHERE note_id=?", (nid,))
            b = scalar(con_mig, "SELECT COUNT(*) FROM note_sources WHERE note_id=?", (nid,))
            samples_equal = samples_equal and a == b
            ja = scalar(con_base, join_q, (nid,))
            jb = scalar(con_mig, join_q, (nid,))
            join_equal = join_equal and ja == jb
            join_rows[0] += ja
            join_rows[1] += jb
        ok = (obj_pre == obj_post and inbox_pre == inbox_post
              and samples_equal and join_equal)
        audit.record("M15", "objects referencing note_sources", ok,
                     f"objects={[(t, n) for t, n, _ in obj_post]}; "
                     f"referencing tables={len(ref_pre)} (the join-count clause has"
                     " no table to join against; joining the one referencing view"
                     f" note_inbox: {len(sample)} sampled note_ids rows "
                     f"{join_rows[0]}->{join_rows[1]} equal={join_equal}); "
                     f"note_inbox hash {inbox_pre[:12]}..->{inbox_post[:12]}..; "
                     f"{len(sample)} sampled note_ids counts equal={samples_equal}")

        # ------------------------------------------------------------ M8
        before_hash = rows_digest(con_mig, "note_sources")
        again = apply_kp_step(con_mig)   # must be a no-op
        ok_again = (again is False
                    and schema_head(con_mig) == VERSION_STEP
                    and rows_digest(con_mig, "note_sources") == before_hash)
        ok_if = True
        if_detail = []
        base_sql = scalar(con_base,
                          "SELECT sql FROM sqlite_master WHERE name='note_sources'")
        for mode in ("rebuild", "all"):
            w = work / f"m8-interrupt-{mode}.sqlite3"
            shutil.copyfile(base, w)
            with contextlib.closing(rw(w)) as c:
                apply_kp_step(c, interrupt_after=mode)
            with contextlib.closing(ro(w)) as c:
                head = schema_head(c)
                s = scalar(c, "SELECT sql FROM sqlite_master WHERE name='note_sources'")
                leftover = [r[0] for r in c.execute(
                    "SELECT name FROM sqlite_master WHERE name LIKE 'note_sources_v75%'"
                    " OR name LIKE 'kp_%'")]
                h = rows_digest(c, "note_sources")
                n = scalar(c, "SELECT COUNT(*) FROM note_sources")
            ok_mode = (head == VERSION_BEFORE and s == base_sql
                       and not leftover and n == n_pre and h == d_pre)
            if_detail.append(
                f"{mode}: head=v{head} leftover={len(leftover)} rolled-back={ok_mode}")
            ok_if = ok_if and ok_mode
            with contextlib.closing(rw(w)) as c:
                applied_after = apply_kp_step(c)
                done = schema_head(c) == VERSION_STEP and applied_after
            ok_if = ok_if and done
            if_detail.append(f"{mode}: resume={'ok' if done else 'FAIL'}")
        # A real process abort (not an explicit ROLLBACK): a child connection
        # opens the transaction, runs the statements, then exits with the
        # transaction still open. The next open must roll it back; the step
        # must then re-run cleanly.
        crash_detail = []
        for mode in ("rebuild", "all"):
            w = work / f"m8-crash-{mode}.sqlite3"
            shutil.copyfile(base, w)
            sqlfile = work / f"m8-crash-{mode}.sql"
            sqlfile.write_text(SQL_KP_REBUILD if mode == "rebuild" else SQL_KP_STEP)
            child = (
                "import os, sqlite3, sys\n"
                "db, sqlfile = sys.argv[1], sys.argv[2]\n"
                "con = sqlite3.connect(db, isolation_level=None)\n"
                "con.execute('PRAGMA foreign_keys=OFF')\n"
                "con.execute('BEGIN IMMEDIATE')\n"
                "for s in open(sqlfile).read().split(';'):\n"
                "    if s.strip():\n"
                "        con.execute(s)\n"
                "os._exit(9)\n"
            )
            r = subprocess.run([sys.executable, "-c", child, str(w), str(sqlfile)])
            with contextlib.closing(ro(w)) as c:
                head = schema_head(c)
                s = scalar(c, "SELECT sql FROM sqlite_master WHERE name='note_sources'")
                leftover = [x[0] for x in c.execute(
                    "SELECT name FROM sqlite_master WHERE name LIKE 'note_sources_v75%'"
                    " OR name LIKE 'kp_%'")]
                h = rows_digest(c, "note_sources")
                n = scalar(c, "SELECT COUNT(*) FROM note_sources")
            ok_mode = (r.returncode == 9 and head == VERSION_BEFORE and s == base_sql
                       and not leftover and n == n_pre and h == d_pre)
            ok_if = ok_if and ok_mode
            crash_detail.append(
                f"crash-{mode}: exit={r.returncode} head=v{head}"
                f" leftover={len(leftover)} rolled-back={ok_mode}")
            with contextlib.closing(rw(w)) as c:
                applied_after = apply_kp_step(c)
                done = schema_head(c) == VERSION_STEP and applied_after
            ok_if = ok_if and done
            crash_detail.append(f"crash-{mode}: resume={'ok' if done else 'FAIL'}")
        ok = ok_again and ok_if
        audit.record("M8", "re-entrant / rollback / process-abort recoverable", ok,
                     f"rerun no-op={ok_again}; " + "; ".join(if_detail)
                     + "; " + "; ".join(crash_detail))

        # ------------------------------------------------------------ M9
        if args.older_sample and Path(args.older_sample).expanduser().exists():
            try:
                older = Path(args.older_sample).expanduser().resolve()
                w = work / "m9-older.sqlite3"
                with contextlib.closing(ro(older)) as c:
                    old_head = schema_head(c)
                    old_ledger = [r[0] for r in c.execute(
                        "SELECT version FROM schema_migrations ORDER BY version")]
                    fk_before = len(c.execute("PRAGMA foreign_key_check").fetchall())
                    has_refine = scalar(
                        c, "SELECT COUNT(*) FROM sqlite_master WHERE type='table'"
                           " AND name='refine_nodes'") or 0
                    refine_before = (scalar(c, "SELECT COUNT(*) FROM refine_nodes")
                                     if has_refine else 0)
                    refine_tables = [r[0] for r in c.execute(
                        "SELECT name FROM sqlite_master WHERE type='table'"
                        " AND name LIKE 'refine_%' ORDER BY name")]
                    refine_digests_pre = {t: rows_digest(c, t) for t in refine_tables}
                    refine_objs_pre = c.execute(
                        "SELECT type, name, sql FROM sqlite_master"
                        " WHERE name LIKE 'refine_%' ORDER BY type, name").fetchall()
                if old_head != 73:
                    raise RuntimeError(f"older sample is v{old_head}, expected v73")
                shutil.copyfile(older, w)
                with contextlib.closing(rw(w)) as c:
                    c.execute("PRAGMA foreign_keys=OFF")
                    try:
                        apply_product_v74(c)
                        apply_product_v75(c)
                        apply_kp_step(c)
                    finally:
                        c.execute("PRAGMA foreign_keys=ON")
                with contextlib.closing(ro(w)) as c:
                    new_ledger = [r[0] for r in c.execute(
                        "SELECT version FROM schema_migrations ORDER BY version")]
                    new_head = schema_head(c)
                    fk_after = len(c.execute("PRAGMA foreign_key_check").fetchall())
                    integ = scalar(c, "PRAGMA integrity_check")
                    has_ns = scalar(
                        c, "SELECT COUNT(*) FROM sqlite_master WHERE type='table'"
                           " AND name='note_sources'") or 0
                    ns_sql = scalar(
                        c, "SELECT sql FROM sqlite_master WHERE name='note_sources'") or ""
                    refine_after = (scalar(c, "SELECT COUNT(*) FROM refine_nodes")
                                    if scalar(c, "SELECT COUNT(*) FROM sqlite_master"
                                                 " WHERE type='table' AND name='refine_nodes'")
                                    else None)
                    kp_tables = scalar(
                        c, "SELECT COUNT(*) FROM sqlite_master WHERE type='table'"
                           " AND name LIKE 'kp_%'")
                    refine_digests_post = {t: rows_digest(c, t) for t in [r[0] for r in c.execute(
                        "SELECT name FROM sqlite_master WHERE type='table'"
                        " AND name LIKE 'refine_%' ORDER BY name")]}
                    refine_objs_post = c.execute(
                        "SELECT type, name, sql FROM sqlite_master"
                        " WHERE name LIKE 'refine_%' ORDER BY type, name").fetchall()
                appended = new_ledger[len(old_ledger):]
                ok = (new_head == VERSION_STEP
                      and old_ledger == list(range(1, 74))
                      and new_ledger[:len(old_ledger)] == old_ledger
                      and appended == [74, 75, 76]
                      and integ == "ok"
                      and fk_after <= fk_before
                      and has_ns == 1 and "'package'" in ns_sql
                      and kp_tables > 0
                      and refine_after == refine_before      # non-empty graph kept as-is
                      and refine_digests_pre == refine_digests_post
                      and refine_objs_pre == refine_objs_post)
                audit.record("M9", "older-store upgrade path (v73 -> v74 -> v75 -> v76)", ok,
                             f"sample {older.name} sha256={sha256_file(older)[:16]}…"
                             f" v{old_head} ledger {len(old_ledger)} rows"
                             f" (1..{old_ledger[-1]}); appended={appended}; head=v{new_head};"
                             f" integrity={integ}; fk {fk_before}->{fk_after};"
                             f" note_sources check='package'={'package' in ns_sql};"
                             f" kp_tables={kp_tables};"
                             f" refine_nodes {refine_before}->{refine_after};"
                             f" {len(refine_digests_pre)} refine_* tables +"
                             f" {len(refine_objs_pre)} refine_* objects unchanged"
                             f" (digests_equal={refine_digests_pre == refine_digests_post},"
                             f" objects_equal={refine_objs_pre == refine_objs_post})")
            except Exception as e:  # recorded, not raised
                audit.record("M9", "older-store upgrade path", False,
                             f"older-sample upgrade failed: {e}")
        else:
            audit.record("M9", "older-store upgrade path", None,
                         "no --older-sample given; a v73-or-older store is required "
                         "for this item (pass --older-sample <path>)",
                         unexecuted=True)

        # ------------------------------------------------------------ M10
        def tbl_digest(con, t):
            return (scalar(con, f"SELECT COUNT(*) FROM {t}"), rows_digest(con, t))
        m10_ok = True
        m10_bits = []
        for t in ("settlements", "settlement_validity_events"):
            a = tbl_digest(con_base, t)
            b = tbl_digest(con_mig, t)
            m10_ok = m10_ok and a == b
            m10_bits.append(f"{t} {a[0]}->{b[0]} hash {a[1][:12]}..->{b[1][:12]}..")
        v_pre = rows_digest(con_base, "settlement_current_validity")
        v_post = rows_digest(con_mig, "settlement_current_validity")
        m10_ok = m10_ok and v_pre == v_post
        audit.record("M10", "ES settlement views unchanged", m10_ok,
                     "; ".join(m10_bits) +
                     f"; settlement_current_validity {v_pre[:12]}..->{v_post[:12]}..")

        # ------------------------------------------------------------ M12
        m12_ok = True
        m12_bits = []
        for t in ("note_revisions", "project_notes", "note_edges"):
            a = tbl_digest(con_base, t)
            b = tbl_digest(con_mig, t)
            m12_ok = m12_ok and a == b
            m12_bits.append(f"{t} {a[0]}")
        v_pre = rows_digest(con_base, "note_current")
        v_post = rows_digest(con_mig, "note_current")
        m12_ok = m12_ok and v_pre == v_post
        write_ok = False
        try:
            with rolled_back(con_mig):
                con_mig.execute(
                    "INSERT INTO project_notes(note_id, kind, claim, supersedes,"
                    " object_id, recorded_at, append) VALUES(?,?,?,?,?,?,?)",
                    ("audit-note-1", "fact", "audit claim", None,
                     "audit-object-1", "2027-01-02T00:00:00Z", 0))
                con_mig.execute(
                    "INSERT INTO note_revisions(node_id, revision, note_id, room_id,"
                    " kind, title, keywords, conflict, status, created_at)"
                    " VALUES(?,?,?,?,?,?,?,?,?,?)",
                    ("audit-node-1", 1, "audit-note-1", None, "fact",
                     "audit title", "[]", 0, "active", "2027-01-02T00:00:00Z"))
                con_mig.execute(
                    "INSERT INTO note_sources(note_id, source_kind, source_ref, quote,"
                    " source_sha256, recorded_at) VALUES(?,?,?,?,?,?)",
                    ("audit-note-1", "package", "pkg:audit#n1@1", None, "x",
                     "2027-01-02T00:00:00Z"))
                con_mig.execute(
                    "INSERT INTO note_edges(from_node, from_revision, to_node, kind,"
                    " evidence, created_at) VALUES(?,?,?,?,?,?)",
                    ("audit-node-1", 1, "audit-node-1", "supports", None,
                     "2027-01-02T00:00:00Z"))
                write_ok = scalar(
                    con_mig,
                    "SELECT COUNT(*) FROM note_current WHERE node_id='audit-node-1'") == 1
        except sqlite3.Error as e:  # recorded, not raised
            write_ok = False
            m12_bits.append(f"write smoke error: {e}")
        m12_ok = m12_ok and write_ok
        audit.record("M12", "IS write path unchanged", m12_ok,
                     "; ".join(m12_bits) +
                     f"; note_current {v_pre[:12]}..->{v_post[:12]}..; "
                     f"rollback write smoke={write_ok}")

        # ------------------------------------------------------------ M13
        pre_m = master_sql(con_base)
        post_m = master_sql(con_mig)
        changed = sorted(k for k in set(pre_m) | set(post_m)
                         if pre_m.get(k) != post_m.get(k))
        unexpected = [k for k in changed
                      if not (k[1] == "note_sources" or k[1].startswith("kp_"))]
        ok = not unexpected
        audit.record("M13", "only note_sources + kp_* changed", ok,
                     f"changed objects={len(changed)} "
                     f"(note_sources + {sum(1 for k in changed if k[1].startswith('kp_'))} kp_*); "
                     f"unexpected={unexpected}")

        # ------------------------------------------------------------ M14
        restore = work / "m14-restore.sqlite3"
        shutil.copyfile(snap, restore)
        with contextlib.closing(ro(restore)) as c:
            r_head = schema_head(c)
            r_int = scalar(c, "PRAGMA integrity_check")
            r_fk = len(c.execute("PRAGMA foreign_key_check").fetchall())
            r_n = scalar(c, "SELECT COUNT(*) FROM note_sources")
            r_counts = table_counts(c)
            r_digest = rows_digest(c, "note_sources")
        counts_equal = (r_counts == snap_counts)
        ok = (r_head == src_head and r_int == "ok" and r_fk == 0 and r_n == n_pre
              and counts_equal and r_digest == d_pre)
        audit.record("M14", "rollback from snapshot", ok,
                     f"restored v{r_head}, integrity={r_int}, fk={r_fk}, "
                     f"note_sources={r_n}, all {len(r_counts)} table counts equal="
                     f"{counts_equal}, note_sources digest equal={r_digest == d_pre}"
                     " (snapshot file copy, not the app's restore flow)")

        # ------------------------------------------------------------ M11
        if args.server and Path(args.server).exists():
            try:
                server = Path(args.server).resolve()
                pre = run_protocol(server, work / "m11-home-pre", base)
                # Same store, same requests, run twice: whatever differs here is
                # per-run identity, not a migration effect.
                pre2 = run_protocol(server, work / "m11-home-pre2", base)
                post = run_protocol(server, work / "m11-home-post", migrated)
                rv_bits = []
                rv_same = True
                for (n1, s1, r1), (_, s1b, r1b) in zip(pre, pre2):
                    eq = (canon_response(s1, r1) == canon_response(s1b, r1b))
                    rv_same = rv_same and eq
                    keys = set()
                    if s1 == 200 and s1b == 200:
                        try:
                            a, b = json.loads(r1), json.loads(r1b)
                            if isinstance(a, dict) and isinstance(b, dict):
                                keys = {k for k in set(a) | set(b) if a.get(k) != b.get(k)}
                        except Exception:
                            keys = {"<unparsed>"}
                    rv_bits.append(f"{n1}:" + (",".join(sorted(keys)) or "-"))
                same = True
                detail_bits = []
                for (n1, s1, r1), (n2, s2, r2) in zip(pre, post):
                    a = canon_response(s1, r1)
                    b = canon_response(s2, r2)
                    eq = (n1 == n2 and a == b)
                    same = same and eq and s1 == 200 and s2 == 200
                    detail_bits.append(f"{n1} {s1}/{s2} {'==' if eq else 'DIFF'}")
                audit.record("M11", "consumption protocol v20 on migrated copy", same and rv_same,
                             "; ".join(detail_bits) +
                             f"; same-v75 rerun normalised-equal={rv_same}"
                             f" (raw per-run differing keys: {'; '.join(rv_bits)})")
            except Exception as e:  # runtime failure is recorded, not raised
                audit.record("M11", "consumption protocol v20 on migrated copy",
                             False, f"runtime error: {e}")
        else:
            audit.record("M11", "consumption protocol v20 on migrated copy", None,
                         "no --server given; runtime protocol comparison not run",
                         unexecuted=True)

    finally:
        con_base.close()
        con_mig.close()

    # ---------------------------------------------------------------- report
    summary = {
        "pass": sum(1 for r in audit.results if r["status"] == "PASS"),
        "fail": sum(1 for r in audit.results if r["status"] == "FAIL"),
        "unexecuted": sum(1 for r in audit.results if r["status"] == "UNEXECUTED"),
    }
    verdict = "PASS" if summary["fail"] == 0 else "FAIL"
    report = {
        "generated_at": _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "source": display_path(source),
        "source_sha256": src_sha,
        "snapshot_sha256": snap_sha,
        "schema_step_version": VERSION_STEP,
        "schema_step_checksum": STEP_CHECKSUM,
        "server_sha256": (sha256_file(Path(args.server).expanduser().resolve())
                          if args.server and Path(args.server).exists() else None),
        "older_sample_sha256": (sha256_file(Path(args.older_sample).expanduser().resolve())
                                if args.older_sample
                                and Path(args.older_sample).expanduser().exists() else None),
        "summary": summary,
        "verdict": verdict,
        "results": audit.results,
    }
    text = json.dumps(report, ensure_ascii=False, indent=2)
    if args.report:
        rp = Path(args.report)
        rp.parent.mkdir(parents=True, exist_ok=True)
        rp.write_text(text + "\n")
    print("SUMMARY", json.dumps(summary), verdict)
    return 0 if verdict == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
