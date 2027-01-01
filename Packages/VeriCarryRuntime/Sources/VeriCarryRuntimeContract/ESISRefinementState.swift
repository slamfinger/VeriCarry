import Foundation
import CSQLite

extension ESISDatabase {

    // MARK: - Stored state

    struct StoredRefinementNode {
        let nodeID: String
        let roomID: String
        let kind: String
        let revision: Int
        let versionID: String
        let title: String
        let body: String
        let keywords: [String]
        let conflict: Bool
    }

    struct StoredRefinementSource {
        let versionID: String
        let kind: String
        let ref: String
        let quote: String?
        let sha: String?
        let recordedAt: String?
    }

    struct StoredRefinementEdge {
        let fromNode: String
        let fromRevision: Int
        let toNode: String
        let kind: String
        let evidenceRaw: String?
    }

    static func decodeRefinementKeywords(_ raw: String?) -> [String] {
        guard let raw, let data = raw.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String]
        else { return [] }
        return value
    }

    static func decodeRefinementEvidence(_ raw: String?) -> [RefinementAnchor] {
        guard let raw, let data = raw.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) else { return [] }
        if let objects = value as? [[String: Any]] {
            return objects.compactMap { item in
                guard let ref = item["ref"] as? String else { return nil }
                return RefinementAnchor(ref: ref, quote: (item["quote"] as? String) ?? "")
            }
        }
        if let strings = value as? [String] {
            return strings.map { RefinementAnchor(ref: $0, quote: "") }
        }
        return []
    }

    static func encodeRefinementEvidence(_ anchors: [RefinementAnchor]) -> String? {
        guard !anchors.isEmpty else { return nil }
        let payload = anchors.map { ["ref": $0.ref, "quote": $0.quote] }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    func refinementCurrentNodes(roomID: String?) throws -> [StoredRefinementNode] {
        let sql = roomID == nil
            ? "SELECT node_id, room_id, kind, revision, version_id, title, body, keywords, conflict FROM note_current WHERE status='active' ORDER BY node_id;"
            : "SELECT node_id, room_id, kind, revision, version_id, title, body, keywords, conflict FROM note_current WHERE status='active' AND room_id=? ORDER BY node_id;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let roomID { try bind(stmt, 1, roomID) }
        var out: [StoredRefinementNode] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            out.append(StoredRefinementNode(
                nodeID: text(0), roomID: text(1), kind: text(2),
                revision: Int(sqlite3_column_int64(stmt, 3)),
                versionID: text(4), title: text(5), body: text(6),
                keywords: Self.decodeRefinementKeywords(text(7)),
                conflict: sqlite3_column_int64(stmt, 8) != 0))
        }
        return out
    }

    func refinementNodeStatus(_ nodeID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT status FROM note_revisions
         WHERE node_id=?
           AND revision=(SELECT MAX(q.revision) FROM note_revisions q WHERE q.node_id=?)
         LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, nodeID)
        try bind(stmt, 2, nodeID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Node ids that exist in the room but are retired. A plan that reuses
    /// one of their keys collides with the old identity (G11); the prompt
    /// lists them so the model can pick a fresh key instead.
    public func refinementRetiredNodeIDs(roomID: String) throws -> [String] {
        let stmt = try prepare("""
        SELECT node_id FROM note_revisions r
         WHERE room_id=? AND status='retired'
           AND revision=(SELECT MAX(q.revision) FROM note_revisions q
                          WHERE q.node_id=r.node_id)
         ORDER BY node_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, roomID)
        var out: [String] = []
        while try stepRowOrDone(stmt) {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    }

    func refinementSources(versionID: String) throws -> [StoredRefinementSource] {
        let stmt = try prepare("""
        SELECT note_id, source_kind, source_ref, quote, source_sha256, recorded_at
          FROM note_sources WHERE note_id=? ORDER BY source_kind, source_ref;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, versionID)
        var out: [StoredRefinementSource] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            out.append(StoredRefinementSource(
                versionID: text(0) ?? "", kind: text(1) ?? "", ref: text(2) ?? "",
                quote: text(3), sha: text(4), recordedAt: text(5)))
        }
        return out
    }

    func refinementCurrentEdges(roomID: String) throws -> [StoredRefinementEdge] {
        let stmt = try prepare("""
        SELECT e.from_node, e.from_revision, e.to_node, e.kind, e.evidence
          FROM note_edges e
          JOIN note_revisions f
            ON f.node_id = e.from_node AND f.revision = e.from_revision
          JOIN note_revisions t ON t.node_id = e.to_node
         WHERE f.room_id = ?
           AND f.revision = (SELECT MAX(q.revision) FROM note_revisions q
                              WHERE q.node_id = f.node_id)
           AND f.status = 'active'
           AND t.revision = (SELECT MAX(q.revision) FROM note_revisions q
                              WHERE q.node_id = t.node_id)
           AND t.status = 'active'
         ORDER BY e.from_node, e.from_revision, e.kind, e.to_node;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, roomID)
        var out: [StoredRefinementEdge] = []
        while try stepRowOrDone(stmt) {
            out.append(StoredRefinementEdge(
                fromNode: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
                fromRevision: Int(sqlite3_column_int64(stmt, 1)),
                toNode: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
                kind: sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "",
                evidenceRaw: sqlite3_column_text(stmt, 4).map { String(cString: $0) }))
        }
        return out
    }

    func refinementNotRetainedTurnRefs() throws -> Set<String> {
        let stmt = try prepare(
            "SELECT old_ref FROM note_lineage WHERE kind='not_retained';")
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while try stepRowOrDone(stmt) {
            if let c = sqlite3_column_text(stmt, 0) { out.insert(String(cString: c)) }
        }
        return out
    }

    func sha256Hex(_ text: String) -> String {
        NativeSHA256.hexDigest(Data(text.utf8))
    }
}
