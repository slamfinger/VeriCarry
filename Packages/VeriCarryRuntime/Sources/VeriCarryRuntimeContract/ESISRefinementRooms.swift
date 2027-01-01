import Foundation
import CSQLite

extension ESISDatabase {

    // MARK: - Room boundary moves

    @discardableResult
    public func ensureRefinementRoom(
        id roomID: String, title: String, axis: String = "project"
    ) throws -> String {
        try ensureRoomSchema()
        return try resolveRoom(id: roomID, title: title, axis: axis)
    }

    /// Reopen a room for re-refinement: retire every active content node of
    /// the room so its turns fall back into `refine_inbox`. The room brief
    /// keeps its stable node id (the next pass rewrites it); nothing is
    /// deleted — retired versions stay reachable through `refine_lineage`.
    /// This is a maintenance action, not a knowledge edit: it exists for a
    /// room whose graph was built under an older contract and has to be
    /// rebuilt from its turns.
    @discardableResult
    public func reopenRefinementRoom(
        roomID: String, now: Date = Date()
    ) throws -> (retired: Int, inbox: Int) {
        try ensureRoomSchema()
        guard try space(id: roomID) != nil else {
            throw DatabaseError.sql("reopenRefinementRoom: room not found: \(roomID)")
        }
        return try transactionResult {
            let stmt = try prepare("""
            SELECT node_id, revision FROM note_revisions r
             WHERE room_id=? AND status='active' AND kind <> 'room_brief'
               AND revision=(SELECT MAX(q.revision) FROM note_revisions q
                              WHERE q.node_id=r.node_id)
             ORDER BY node_id;
            """)
            var doomed: [(String, Int)] = []
            try bind(stmt, 1, roomID)
            while try stepRowOrDone(stmt) {
                let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                let rev = Int(sqlite3_column_int64(stmt, 1))
                doomed.append((id, rev))
            }
            sqlite3_finalize(stmt)
            for (id, rev) in doomed {
                _ = try execBinding("""
                UPDATE note_revisions SET status='retired'
                 WHERE node_id=? AND revision=?;
                """) {
                    try bind($0, 1, id); try bind($0, 2, Int64(rev))
                }
                _ = try execBinding("""
                INSERT OR IGNORE INTO note_lineage(old_ref, new_ref, kind)
                VALUES(?, '', 'retire');
                """) {
                    try bind($0, 1, Self.refinementNodeVersionRef(nodeID: id, revision: rev))
                }
            }
            let inbox = try scalarInt("""
            SELECT COUNT(*) FROM note_inbox WHERE space_id=?;
            """, bind: { try self.bind($0, 1, roomID) })
            return (retired: doomed.count, inbox: inbox)
        }
    }

    @discardableResult
    public func reassignRefinementTurns(
        sessionID: String, turnIndices: [Int], fromRoomID: String, toRoomID: String,
        now: Date = Date()
    ) throws -> Int {
        try ensureRoomSchema()
        guard try space(id: toRoomID) != nil else {
            throw DatabaseError.sql("reassignRefinementTurns: destination room missing: \(toRoomID)")
        }
        guard fromRoomID != toRoomID else { return 0 }
        let stamp = Self.stamp(now)
        return try transactionResult {
            var written = 0
            for turn in turnIndices {
                _ = try execBinding("""
                DELETE FROM space_turns
                 WHERE session_id=? AND turn_index=? AND space_id=?;
                """) {
                    try bind($0, 1, sessionID); try bind($0, 2, Int64(turn)); try bind($0, 3, fromRoomID)
                }
                written += try execBinding("""
                INSERT OR IGNORE INTO space_turns(
                    session_id, turn_index, space_id, assigned_by, assigned_at)
                VALUES(?,?,?,?,?);
                """) {
                    try bind($0, 1, sessionID); try bind($0, 2, Int64(turn))
                    try bind($0, 3, toRoomID); try bind($0, 4, "refinement"); try bind($0, 5, stamp)
                }
                _ = try execBinding("""
                INSERT OR IGNORE INTO note_lineage(old_ref, new_ref, kind)
                VALUES(?,?, 'room_reassign');
                """) {
                    try bind($0, 1, "space_turn:\(fromRoomID):\(sessionID)#t\(turn)")
                    try bind($0, 2, "space_turn:\(toRoomID):\(sessionID)#t\(turn)")
                }
            }
            return written
        }
    }
}
