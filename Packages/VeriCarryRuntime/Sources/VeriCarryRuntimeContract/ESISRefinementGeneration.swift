import Foundation
import CSQLite

/// IS refinement generation.
///
/// A generation is a NEW database, not the old file with more rows in it:
///   1. `copyRefinementGeneration` takes a consistent snapshot of the live
///      store (SQLite online backup) — the working copy the model refines.
///   2. The refinement writes the knowledge graph into that working copy.
///   3. `buildKnowledgeGeneration` creates the new store as an EMPTY database
///      (current schema) and moves only the reconstructed knowledge into it:
///      rooms, the active claims (`project_notes` + `is_objects`), their
///      current revisions, quote anchors, current edges, keywords and the
///      lineage to the old generation. No raw records — turns, chats,
///      objects, digests, settlements — come along.
///   4. `swapRefinementGeneration` puts the new store at the live path and
///      moves the old live file to the backup. The old generation (with every
///      old version and every raw record) is kept there, not inside the new
///      store.
///
/// The copy is made with SQLite's online backup API, so it is a consistent
/// snapshot even while the live store is in use. The swap is the only step
/// that touches the live path, and it never deletes the old file.
extension ESISDatabase {

    public struct RefinementGenerationCopy: Sendable {
        public let source: String
        public let target: String
        public let pages: Int
        public let bytes: Int64
    }

    public struct RefinementGenerationSwap: Sendable {
        public let generation: String
        public let live: String
        public let backup: String
    }

    public struct RefinementGenerationBuild: Sendable {
        public let source: String
        public let target: String
        public let rooms: Int
        public let nodes: Int
        public let versions: Int
        public let sources: Int
        public let edges: Int
        public let lineage: Int
    }

    private static func sqliteMessage(_ db: OpaquePointer?) -> String {
        guard let db, let text = sqlite3_errmsg(db) else { return "sqlite error" }
        return String(cString: text)
    }

    private static func pragmaInt(_ db: OpaquePointer?, _ sql: String) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    /// Row-count identity of a store, taken by `begin` and re-read by `finish`.
    ///
    /// `markKnowledgeOnlyGeneration` writes the same mark
    /// `buildKnowledgeGeneration` writes, for a store that was already built
    /// before the mark existed. It records a fact about the store (the
    /// knowledge layer was swapped in and the raw records stay in the backup);
    /// it does not change any knowledge.
    public func markKnowledgeOnlyGeneration() throws {
        try transaction {
            try rawExec("""
                CREATE TABLE IF NOT EXISTS generation_marks(
                    name TEXT PRIMARY KEY, value TEXT NOT NULL);
                """)
            try rawExec("""
                INSERT OR REPLACE INTO generation_marks(name, value)
                VALUES('kind', 'knowledge-only');
                """)
        }
    }

    ///
    /// A generation is refined against a COPY of the live store. Anything the
    /// live store records after that copy is not in the working copy, and a
    /// `finish` that swaps a knowledge-only generation would leave those rows
    /// behind in the backup only — the active store would simply not have them.
    /// Comparing this fingerprint is the deterministic check that the source
    /// did not move under the generation. It is an integrity check, not a
    /// quality gate: nothing about the refined content is judged here.
    public static func refinementStoreFingerprint(at url: URL) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        func count(_ sql: String) -> Int {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
            return Int(sqlite3_column_int64(stmt, 0))
        }
        let exists = count(
            "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='is_objects';")
        guard exists > 0 else { return nil }
        let objects = count("SELECT COUNT(*) FROM is_objects;")
        let order = count("SELECT COALESCE(MAX(created_order), 0) FROM is_objects;")
        let chats = count("SELECT COUNT(*) FROM chat_messages;")
        let digests = count("SELECT COUNT(*) FROM turn_digests;")
        // The turn high-water mark is what the next generation continues
        // numbering from. A turn the live store accepts advances it even when
        // no chat row lands with it (the ledger row is written on its own),
        // so counting the mark is what makes that write visible to `finish`.
        // Stores below v75 have no such table: the counter is 0 there.
        let highwater: Int = count(
            "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='session_turn_highwater';") > 0
            ? count("SELECT COALESCE(SUM(max_turn_index), 0) FROM session_turn_highwater;")
            : 0
        return "objects=\(objects);order=\(order);chats=\(chats);digests=\(digests)"
            + ";highwater=\(highwater)"
    }

    /// Counters of a fingerprint string, or nil when it does not parse.
    static func refinementFingerprintCounters(_ fingerprint: String) -> [String: Int]? {
        var out: [String: Int] = [:]
        for part in fingerprint.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2, let value = Int(kv[1]) else { return nil }
            out[String(kv[0])] = value
        }
        return out.isEmpty ? nil : out
    }

    /// How much each counter grew when `live` only appended since `begin`.
    /// Nil means the source moved under the generation (a counter shrank, or a
    /// fingerprint no longer parses) — the caller refuses the swap.
    ///
    /// Both shapes of the new store (`buildKnowledgeGeneration` and the slice
    /// copy of the working copy) carry only what was in the working copy at
    /// `begin`. Rows the live store recorded after that copy would end up in
    /// the backup only, so `finish` refuses a grown live as well as a drifted
    /// one (see `is-refine/main.swift finish`): a fresh `begin` picks them up.
    /// Refusing is the deliberate trade: no silent loss at the price of a
    /// round wasted by traffic that overlapped it.
    public static func refinementFingerprintGrowth(
        recorded: String, live: String
    ) -> [String: Int]? {
        guard let before = refinementFingerprintCounters(recorded),
              let after = refinementFingerprintCounters(live) else { return nil }
        var delta: [String: Int] = [:]
        for (key, value) in before {
            guard let now = after[key], now >= value else { return nil }
            if now > value { delta[key] = now - value }
        }
        return delta
    }

    /// Copy `source` to `target` with SQLite's online backup API. An existing
    /// `target` file is replaced; `source` is opened read-only.
    public static func copyRefinementGeneration(
        from source: URL, to target: URL
    ) throws -> RefinementGenerationCopy {
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        for suffix in ["-wal", "-shm"] {
            let sidecar = target.path + suffix
            if FileManager.default.fileExists(atPath: sidecar) {
                try FileManager.default.removeItem(atPath: sidecar)
            }
        }
        var src: OpaquePointer?
        var dst: OpaquePointer?
        // READWRITE, not READONLY: SQLite refuses to read a WAL-mode database
        // through a read-only connection when the -shm index is absent
        // (SQLITE_CANTOPEN at backup_step). This connection never writes.
        guard sqlite3_open_v2(source.path, &src, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            let message = Self.sqliteMessage(src)
            if let src { sqlite3_close(src) }
            throw NSError(domain: "refinement.generation", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "open source failed: \(message)",
            ])
        }
        defer { sqlite3_close(src) }
        guard sqlite3_open_v2(
            target.path, &dst, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil
        ) == SQLITE_OK else {
            let message = Self.sqliteMessage(dst)
            if let dst { sqlite3_close(dst) }
            throw NSError(domain: "refinement.generation", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "open target failed: \(message)",
            ])
        }
        defer { sqlite3_close(dst) }
        guard let backup = sqlite3_backup_init(dst, "main", src, "main") else {
            throw NSError(domain: "refinement.generation", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "backup init failed: \(Self.sqliteMessage(dst))",
            ])
        }
        let rc = sqlite3_backup_step(backup, -1)
        let finished = sqlite3_backup_finish(backup)
        guard rc == SQLITE_DONE, finished == SQLITE_OK else {
            throw NSError(domain: "refinement.generation", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "backup failed: rc=\(rc) \(Self.sqliteMessage(dst))",
            ])
        }
        sqlite3_exec(dst, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        let pages = Self.pragmaInt(dst, "PRAGMA page_count;")
        let pageSize = Self.pragmaInt(dst, "PRAGMA page_size;")
        let attrs = try? FileManager.default.attributesOfItem(atPath: target.path)
        let bytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return RefinementGenerationCopy(
            source: source.path, target: target.path,
            pages: pages, bytes: max(bytes, Int64(pages) * Int64(pageSize)))
    }

    /// Replace the live store with the refined generation. The live file and
    /// its `-wal`/`-shm` sidecars move to `backup` (plus the same suffixes),
    /// then the generation takes the live path. The old file is never deleted;
    /// an existing `backup` path is refused rather than overwritten.
    @discardableResult
    public static func swapRefinementGeneration(
        generation: URL, live: URL, backup: URL
    ) throws -> RefinementGenerationSwap {
        let fm = FileManager.default
        guard fm.fileExists(atPath: generation.path) else {
            throw NSError(domain: "refinement.generation", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "generation file does not exist: \(generation.path)",
            ])
        }
        guard !fm.fileExists(atPath: backup.path) else {
            throw NSError(domain: "refinement.generation", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "backup path already exists: \(backup.path)",
            ])
        }
        if fm.fileExists(atPath: live.path) {
            try fm.moveItem(at: live, to: backup)
        }
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: live.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try fm.moveItem(
                    at: sidecar, to: URL(fileURLWithPath: backup.path + suffix))
            }
        }
        try fm.moveItem(at: generation, to: live)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: generation.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try fm.moveItem(
                    at: sidecar, to: URL(fileURLWithPath: live.path + suffix))
            }
        }
        return RefinementGenerationSwap(
            generation: generation.path, live: live.path, backup: backup.path)
    }

    // MARK: - Generation from the original structure

    /// Build the NEW generation store from a v74 store whose knowledge lives in
    /// the original structure: rooms (`spaces`), active claims (`project_notes`
    /// + `is_objects`), their current revisions (`note_revisions`), quote
    /// anchors (`note_sources`), current edges (`note_edges`), lineage
    /// (`note_lineage`) and keywords (`keywords` / `note_keywords`).
    ///
    /// No raw records (turns, chats, settlements, digests) and no superseded
    /// revisions come along: those stay in the old generation / backup.
    public static func buildKnowledgeGeneration(
        from source: URL, to target: URL
    ) throws -> RefinementGenerationBuild {
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        for suffix in ["-wal", "-shm"] {
            let sidecar = target.path + suffix
            if fm.fileExists(atPath: sidecar) { try fm.removeItem(atPath: sidecar) }
        }
        let out = try ESISDatabase(url: target)
        defer { out.close() }
        try out.runMigrations()
        try out.ensureRoomSchema()
        let sourceParent = LibC.realpath(source.deletingLastPathComponent().path)
            ?? source.deletingLastPathComponent().path
        let sourcePath = URL(fileURLWithPath: sourceParent, isDirectory: true)
            .appendingPathComponent(source.lastPathComponent).path
        try out.execBinding("ATTACH DATABASE ? AS old") { st in
            try out.bind(st, 1, sourcePath)
        }
        defer { _ = try? out.execBinding("DETACH DATABASE old") { _ in } }

        try out.transaction {
            _ = try out.execBinding("PRAGMA defer_foreign_keys = ON") { _ in }

            _ = try out.execBinding("""
                INSERT INTO main.spaces(
                    space_id, title, title_source, kind, parent_space_id, created_at, axis)
                SELECT space_id, title, title_source, kind, parent_space_id, created_at, axis
                  FROM old.spaces;
                """) { _ in }
            _ = try out.execBinding("""
                INSERT INTO main.space_room_aliases(
                    source_id, target_space_id, axis, pattern, merged_at)
                SELECT source_id, target_space_id, axis, pattern, merged_at
                  FROM old.space_room_aliases;
                """) { _ in }

            // The latest revision of every active node is the knowledge the
            // new generation keeps; older revisions stay in the old store.
            _ = try out.execBinding("""
                INSERT INTO main.note_revisions(
                    node_id, revision, note_id, room_id, kind, title, keywords,
                    conflict, status, created_at)
                SELECT r.node_id, r.revision, r.note_id, r.room_id, r.kind, r.title,
                       r.keywords, r.conflict, 'active', r.created_at
                  FROM old.note_revisions r
                 WHERE r.revision = (SELECT MAX(q.revision) FROM old.note_revisions q
                                      WHERE q.node_id = r.node_id)
                   AND r.status = 'active';
                """) { _ in }
            _ = try out.execBinding("""
                INSERT INTO main.project_notes(
                    note_id, kind, claim, supersedes, object_id, recorded_at, append)
                SELECT p.note_id, p.kind, p.claim, NULL, p.object_id, p.recorded_at, p.append
                  FROM old.project_notes p
                 WHERE p.note_id IN (SELECT note_id FROM main.note_revisions);
                """) { _ in }
            _ = try out.execBinding("""
                INSERT INTO main.is_objects(
                    object_id, byte_size, content, created_order, created_at)
                SELECT o.object_id, o.byte_size, o.content, o.created_order, o.created_at
                  FROM old.is_objects o
                 WHERE o.object_id IN (SELECT object_id FROM main.project_notes);
                """) { _ in }
            _ = try out.execBinding("""
                INSERT INTO main.note_sources(
                    note_id, source_kind, source_ref, quote, source_sha256, recorded_at)
                SELECT s.note_id, s.source_kind, s.source_ref, s.quote,
                       s.source_sha256, s.recorded_at
                  FROM old.note_sources s
                 WHERE s.note_id IN (SELECT note_id FROM main.note_revisions);
                """) { _ in }
            _ = try out.execBinding("""
                INSERT INTO main.note_edges(
                    from_node, from_revision, to_node, kind, evidence, created_at)
                SELECT e.from_node, e.from_revision, e.to_node, e.kind,
                       e.evidence, e.created_at
                  FROM old.note_edges e
                  JOIN old.note_revisions f
                    ON f.node_id = e.from_node AND f.revision = e.from_revision
                  JOIN old.note_revisions t
                    ON t.node_id = e.to_node
                 WHERE f.revision = (SELECT MAX(q.revision) FROM old.note_revisions q
                                      WHERE q.node_id = f.node_id)
                   AND f.status = 'active'
                   AND t.revision = (SELECT MAX(q.revision) FROM old.note_revisions q
                                      WHERE q.node_id = t.node_id)
                   AND t.status = 'active';
                """) { _ in }
            _ = try out.execBinding("""
                INSERT INTO main.note_lineage(old_ref, new_ref, kind)
                SELECT old_ref, new_ref, kind FROM old.note_lineage;
                """) { _ in }
            _ = try out.execBinding("""
                INSERT INTO main.keywords(keyword_id, term, created_at)
                SELECT k.keyword_id, k.term, k.created_at
                  FROM old.keywords k
                 WHERE k.keyword_id IN (
                       SELECT nk.keyword_id FROM old.note_keywords nk
                        WHERE nk.note_id IN (SELECT note_id FROM main.note_revisions));
                """) { _ in }
            _ = try out.execBinding("""
                INSERT INTO main.note_keywords(note_id, keyword_id)
                SELECT nk.note_id, nk.keyword_id
                  FROM old.note_keywords nk
                 WHERE nk.note_id IN (SELECT note_id FROM main.note_revisions);
                """) { _ in }
            // Owner policy is not knowledge the model may drop. `contract@owner`
            // is the IS consumption contract the prefix injection reads
            // (ADR_CONTRACT_OWNERSHIP: the sole copy lives in IS); the refined
            // graph has no node for it — it is not something to summarise, and
            // no room owns it — so it is carried over verbatim, chain included.
            // Without it the next generation boots with no contract at all and
            // every turn goes out without the IS consumption block.
            _ = try out.execBinding("""
                INSERT OR IGNORE INTO main.project_notes(
                    note_id, kind, claim, supersedes, object_id, recorded_at, append)
                SELECT p.note_id, p.kind, p.claim, p.supersedes, p.object_id,
                       p.recorded_at, p.append
                  FROM old.project_notes p
                 WHERE p.kind = 'contract@owner'
                   AND p.note_id NOT IN (SELECT note_id FROM main.project_notes);
                """) { _ in }
            _ = try out.execBinding("""
                WITH base AS (SELECT COALESCE(MAX(created_order), 0) AS m
                                FROM main.is_objects)
                INSERT INTO main.is_objects(
                    object_id, byte_size, content, created_order, created_at)
                SELECT o.object_id, o.byte_size, o.content,
                       base.m + ROW_NUMBER() OVER (ORDER BY o.created_order),
                       o.created_at
                  FROM old.is_objects o, base
                 WHERE o.object_id IN (SELECT object_id FROM main.project_notes)
                   AND o.object_id NOT IN (SELECT object_id FROM main.is_objects);
                """) { _ in }
            // The is_fts_notes_ai trigger indexes a note's object when the note
            // is inserted; it fired before the object existed (object copy runs
            // after note copy). Re-index once both sides are in place.
            _ = try out.execBinding("""
                INSERT OR IGNORE INTO main.is_search_indexed(object_rowid, object_id)
                SELECT o.rowid, o.object_id FROM main.is_objects o
                 WHERE o.object_id IN (SELECT object_id FROM main.project_notes);
                """) { _ in }
            // This store carries the knowledge layer only: the raw records a
            // turn anchor points at stay in the backup generation. Mark it so
            // `refinementRecheck` can tell "the digest is one memory away" from
            // "the digest was lost" — without the mark the pure knowledge store
            // reports every turn anchor as turn_digest_missing forever.
            _ = try out.execBinding("""
                CREATE TABLE IF NOT EXISTS main.generation_marks(
                    name TEXT PRIMARY KEY, value TEXT NOT NULL);
                """) { _ in }
            _ = try out.execBinding("""
                INSERT OR REPLACE INTO main.generation_marks(name, value)
                VALUES('kind', 'knowledge-only');
                """) { _ in }
            // High water mark across generations: the new store has no
            // turn_digests / chat_turn_ledger, so new turn indices restart at #t1
            // while note_sources still holds last generation's `session:<id>#tN`
            // — one ref, two meanings. Carry forward "how many turns this session
            // has used" (`nextLiveTurnIndex` reads it to continue numbering).
            var highwater = ["""
                SELECT substr(source_ref, 9, instr(source_ref, '#t') - 9) AS session_id,
                       CAST(substr(source_ref, instr(source_ref, '#t') + 2) AS INTEGER) AS turn_index
                  FROM main.note_sources
                 WHERE source_ref LIKE 'session:%#t%'
                """]
            for table in ["turn_digests", "chat_turn_ledger", "space_turns"] {
                let present = try out.scalarInt(
                    "SELECT COUNT(*) FROM old.sqlite_master WHERE type='table' AND name='\(table)';")
                if present > 0 {
                    highwater.append(
                        "SELECT session_id, turn_index FROM old.\(table)")
                }
            }
            if try out.scalarInt("""
                SELECT COUNT(*) FROM old.sqlite_master
                 WHERE type='table' AND name='session_turn_highwater';
                """) > 0 {
                highwater.append(
                    "SELECT session_id, max_turn_index AS turn_index FROM old.session_turn_highwater")
            }
            _ = try out.execBinding("""
                INSERT INTO main.session_turn_highwater(session_id, max_turn_index)
                SELECT session_id, MAX(turn_index) FROM (
                    \(highwater.joined(separator: "\n    UNION ALL\n    "))
                ) GROUP BY session_id HAVING MAX(turn_index) > 0
                ON CONFLICT(session_id) DO UPDATE SET max_turn_index =
                    MAX(main.session_turn_highwater.max_turn_index, excluded.max_turn_index);
                """) { _ in }
        }

        return try RefinementGenerationBuild(
            source: source.path, target: target.path,
            rooms: out.scalarInt("SELECT COUNT(*) FROM main.spaces;"),
            nodes: out.scalarInt("SELECT COUNT(*) FROM main.note_revisions;"),
            versions: out.scalarInt("SELECT COUNT(*) FROM main.project_notes;"),
            sources: out.scalarInt("SELECT COUNT(*) FROM main.note_sources;"),
            edges: out.scalarInt("SELECT COUNT(*) FROM main.note_edges;"),
            lineage: out.scalarInt("SELECT COUNT(*) FROM main.note_lineage;"))
    }
}
