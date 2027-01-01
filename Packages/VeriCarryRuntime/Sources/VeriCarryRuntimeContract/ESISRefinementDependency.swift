import Foundation
import CSQLite

extension ESISDatabase {

    // MARK: - Dependency recheck

    /// True when this store was produced by `buildKnowledgeGeneration`: it
    /// carries only the knowledge layer, so the raw records a turn anchor
    /// quotes are in the backup generation, not here. `refinementRecheck`
    /// must not read their absence as a lost source.
    public func isKnowledgeOnlyGeneration() -> Bool {
        let marks = try? prepare("""
            SELECT COUNT(*) FROM sqlite_master
             WHERE type='table' AND name='generation_marks';
            """)
        guard let marks else { return false }
        let step = (try? stepRowOrDone(marks)) ?? false
        let tables = step ? sqlite3_column_int64(marks, 0) : 0
        sqlite3_finalize(marks)
        guard tables > 0 else { return false }
        guard let stmt = try? prepare("""
            SELECT value FROM generation_marks WHERE name='kind' LIMIT 1;
            """) else { return false }
        defer { sqlite3_finalize(stmt) }
        guard (try? stepRowOrDone(stmt)) == true else { return false }
        let value = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        return value == "knowledge-only"
    }

    /// Seeds: current-version source is missing/invalid/changed. Taint walks
    /// basis edges only, so a digest sits between turns and claims and carries
    /// a turn change forward without re-reading the whole IS.
    public func refinementRecheck(roomID: String? = nil) throws -> [RefinementRecheck] {
        let nodes = try refinementCurrentNodes(roomID: roomID)
        // Knowledge-only generation: no raw turn record to re-resolve (see
        // `refinementDefects`). Turn anchors are frozen evidence here.
        let knowledgeOnly = isKnowledgeOnlyGeneration()
        var seedCause: [String: String] = [:]
        let roomTurns: Set<String>? = try {
            guard let roomID else { return nil }
            return Set(try refinementRoomTurns(roomID).compactMap(\.turnKey))
        }()

        for n in nodes {
            let sources = try refinementSources(versionID: n.versionID)
            for s in sources {
                if let cause = seedCause[n.nodeID] { _ = cause; continue }
                // Same rule as `refinementDefects`: only a turn anchor that is not
                // in this store at all is frozen evidence; a turn that resolves is
                // rechecked for drift/move/content.
                let resolved = try resolveRefinementSource(s.ref)
                if resolved == nil, knowledgeOnly, s.kind == "turn" { continue }
                guard let src = resolved else {
                    seedCause[n.nodeID] = s.kind == "turn" ? "turn_digest_missing" : "source_missing"
                    continue
                }
                if src.kind == "settlement" {
                    let id = src.ref.hasPrefix("settlement:")
                        ? String(src.ref.dropFirst("settlement:".count)) : src.ref
                    let stmt = try prepare("""
                    SELECT validity FROM settlement_current_validity WHERE settlement_id=? LIMIT 1;
                    """)
                    defer { sqlite3_finalize(stmt) }
                    try bind(stmt, 1, id)
                    if try stepRowOrDone(stmt) {
                        let v = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                        if v != "valid" { seedCause[n.nodeID] = "settlement_invalid"; continue }
                    }
                }
                if src.kind == "turn", let roomTurns, let tk = src.turnKey,
                   !roomTurns.contains(tk) {
                    seedCause[n.nodeID] = "turn_moved"
                    continue
                }
                if let stored = s.sha, refinementSourceFingerprint(src) != stored {
                    seedCause[n.nodeID] = "source_changed"
                    continue
                }
                if let quote = s.quote, !quote.isEmpty, !src.content.contains(quote) {
                    seedCause[n.nodeID] = "source_changed"
                    continue
                }
            }
        }
        // Build current basis edges for propagation.
        let edgeStmt = try prepare("""
        SELECT e.from_node, e.to_node, e.kind
          FROM note_edges e
          JOIN note_revisions f
            ON f.node_id = e.from_node AND f.revision = e.from_revision
          JOIN note_revisions t ON t.node_id = e.to_node
          WHERE f.revision = (SELECT MAX(q.revision) FROM note_revisions q
                               WHERE q.node_id = f.node_id)
            AND f.status = 'active'
            AND t.revision = (SELECT MAX(q.revision) FROM note_revisions q
                               WHERE q.node_id = t.node_id)
            AND t.status = 'active'
            \(roomID == nil ? "" : "AND f.room_id = ?");
        """)
        defer { sqlite3_finalize(edgeStmt) }
        if let roomID { try bind(edgeStmt, 1, roomID) }
        var basis: [(String, String, String)] = []
        while try stepRowOrDone(edgeStmt) {
            basis.append((
                sqlite3_column_text(edgeStmt, 0).map { String(cString: $0) } ?? "",
                sqlite3_column_text(edgeStmt, 1).map { String(cString: $0) } ?? "",
                sqlite3_column_text(edgeStmt, 2).map { String(cString: $0) } ?? ""))
        }
        var tainted = Set(seedCause.keys)
        var changed = true
        while changed {
            changed = false
            for (from, to, kind) in basis {
                switch kind {
                case "derived_from":
                    if tainted.contains(to), !tainted.contains(from) { tainted.insert(from); changed = true }
                case "supports", "qualifies":
                    if tainted.contains(from), !tainted.contains(to) { tainted.insert(to); changed = true }
                default: break
                }
            }
        }
        return tainted.sorted().map {
            RefinementRecheck(nodeID: $0, cause: seedCause[$0] ?? "basis")
        }
    }
}
