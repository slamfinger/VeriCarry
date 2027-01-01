import Foundation
import CSQLite

extension ESISDatabase {

    // MARK: - Inbox and due rooms

    public func refinementInbox(roomID: String? = nil) throws -> [RefinementInboxTurn] {
        let sql = roomID == nil
            ? "SELECT session_id, turn_index, space_id FROM note_inbox ORDER BY space_id, session_id, turn_index;"
            : "SELECT session_id, turn_index, space_id FROM note_inbox WHERE space_id=? ORDER BY session_id, turn_index;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let roomID { try bind(stmt, 1, roomID) }
        var out: [RefinementInboxTurn] = []
        while try stepRowOrDone(stmt) {
            out.append(RefinementInboxTurn(
                sessionID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
                turnIndex: Int(sqlite3_column_int64(stmt, 1)),
                spaceID: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""))
        }
        return out
    }

    public func refinementRooms(
        quietDays: Double = 7, now: Date = Date()
    ) throws -> [RefinementRoomStatus] {
        let stmt = try prepare("""
        SELECT s.space_id, s.title,
               (SELECT COUNT(*) FROM space_turns st WHERE st.space_id = s.space_id),
               (SELECT COUNT(*) FROM note_inbox i WHERE i.space_id = s.space_id),
               (SELECT MAX(CAST(td.created_at AS REAL))
                  FROM space_turns st
                  JOIN turn_digests td
                    ON td.session_id = st.session_id AND td.turn_index = st.turn_index
                 WHERE st.space_id = s.space_id)
          FROM spaces s ORDER BY s.space_id;
        """)
        defer { sqlite3_finalize(stmt) }
        let cutoff = now.addingTimeInterval(-quietDays * 86400)
        var out: [RefinementRoomStatus] = []
        while try stepRowOrDone(stmt) {
            let spaceID = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let turns = Int(sqlite3_column_int64(stmt, 2))
            let unrefined = Int(sqlite3_column_int64(stmt, 3))
            let last: Date? = sqlite3_column_type(stmt, 4) == SQLITE_NULL
                ? nil : Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 4))
            out.append(RefinementRoomStatus(
                spaceID: spaceID, title: title, turns: turns, unrefined: unrefined,
                lastTurnAt: last, due: unrefined > 0 && (last.map { $0 <= cutoff } ?? false)))
        }
        return out
    }

    /// Room ids that already hold active knowledge in this store — the rooms
    /// this generation has refined. `finish` validates these rooms only; a
    /// room without any knowledge was not part of this round and is carried
    /// over untouched.
    public func refinementRefinedRoomIDs() throws -> [String] {
        let stmt = try prepare("""
        SELECT DISTINCT room_id FROM note_current
         WHERE status = 'active' AND room_id IS NOT NULL
         ORDER BY room_id;
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while try stepRowOrDone(stmt) {
            if let text = sqlite3_column_text(stmt, 0) {
                out.append(String(cString: text))
            }
        }
        return out
    }

    /// One room's active topics, for the work list the operator / scheduler
    /// reads before handing a unit to the model. Read-only, no state.
    public struct RefinementTopicSummary: Equatable, Sendable {
        public let nodeID: String
        public let title: String
        public let children: Int
    }

    public func refinementTopicSummaries(roomID: String) throws -> [RefinementTopicSummary] {
        let stmt = try prepare("""
        SELECT t.node_id, t.title,
               (SELECT COUNT(*) FROM note_edges e
                  JOIN note_current c ON c.node_id = e.from_node
                 WHERE e.kind = 'part_of' AND e.to_node = t.node_id
                   AND c.status = 'active')
          FROM note_current t
         WHERE t.room_id = ? AND t.kind = 'topic' AND t.status = 'active'
         ORDER BY t.node_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, roomID)
        var out: [RefinementTopicSummary] = []
        while try stepRowOrDone(stmt) {
            let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let children = Int(sqlite3_column_int64(stmt, 2))
            out.append(RefinementTopicSummary(nodeID: id, title: title, children: children))
        }
        return out
    }

    /// One-room-per-axis-per-turn audit. Cheap enough to run at the start of
    /// every daily tick. It only reports; it never rewrites or merges rooms.
    public func refinementRoomAudit(sampleLimit: Int = 12) throws -> RefinementRoomAudit {
        func scalar(_ sql: String) throws -> Int {
            let stmt = try prepare(sql)
            defer { sqlite3_finalize(stmt) }
            return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }
        func text(_ stmt: OpaquePointer, _ column: Int32) -> String {
            sqlite3_column_text(stmt, column).map { String(cString: $0) } ?? ""
        }
        let limit = Int64(max(0, sampleLimit))
        let iso = ISO8601DateFormatter()
        func recordedAt(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let seconds = Double(trimmed) {
                return iso.string(from: Date(timeIntervalSinceReferenceDate: seconds))
            }
            return trimmed
        }
        func preview(_ raw: String) -> String {
            let flat = raw.split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            if flat.count <= 90 { return flat }
            return String(flat.prefix(90)) + "…"
        }

        let turnsWithDigest = try scalar("SELECT COUNT(*) FROM turn_digests;")
        let unassigned = try scalar("""
        SELECT COUNT(*) FROM turn_digests td
         WHERE NOT EXISTS (SELECT 1 FROM space_turns st
                            WHERE st.session_id = td.session_id
                              AND st.turn_index = td.turn_index);
        """)
        var unassignedSamples: [RefinementRoomAudit.Sample] = []
        let unassignedStmt = try prepare("""
        SELECT td.session_id, td.turn_index, td.digest, td.created_at
          FROM turn_digests td
         WHERE NOT EXISTS (SELECT 1 FROM space_turns st
                            WHERE st.session_id = td.session_id
                              AND st.turn_index = td.turn_index)
         ORDER BY CAST(td.created_at AS REAL) DESC, td.session_id, td.turn_index
         LIMIT ?;
        """)
        defer { sqlite3_finalize(unassignedStmt) }
        try bind(unassignedStmt, 1, limit)
        while try stepRowOrDone(unassignedStmt) {
            unassignedSamples.append(RefinementRoomAudit.Sample(
                ref: "session:\(text(unassignedStmt, 0))#t\(Int(sqlite3_column_int64(unassignedStmt, 1)))",
                preview: preview(text(unassignedStmt, 2)),
                recordedAt: recordedAt(text(unassignedStmt, 3))))
        }

        let sameAxisConflicts = try scalar("""
        SELECT COUNT(*) FROM (
            SELECT st.session_id, st.turn_index, COALESCE(sp.axis, '') AS axis
              FROM space_turns st JOIN spaces sp ON sp.space_id = st.space_id
             GROUP BY 1, 2, 3 HAVING COUNT(*) > 1);
        """)
        var sameAxisConflictSamples: [RefinementRoomAudit.Sample] = []
        let conflictStmt = try prepare("""
        SELECT st.session_id, st.turn_index, COALESCE(sp.axis, ''),
               GROUP_CONCAT(sp.space_id, ','),
               COALESCE(td.digest, ''), COALESCE(td.created_at, '')
          FROM space_turns st JOIN spaces sp ON sp.space_id = st.space_id
          LEFT JOIN turn_digests td
            ON td.session_id = st.session_id AND td.turn_index = st.turn_index
         GROUP BY 1, 2, 3 HAVING COUNT(*) > 1
         ORDER BY 1, 2 LIMIT ?;
        """)
        defer { sqlite3_finalize(conflictStmt) }
        try bind(conflictStmt, 1, limit)
        while try stepRowOrDone(conflictStmt) {
            let rooms = text(conflictStmt, 3)
                .split(separator: ",").map(String.init).sorted()
            sameAxisConflictSamples.append(RefinementRoomAudit.Sample(
                ref: "session:\(text(conflictStmt, 0))#t\(Int(sqlite3_column_int64(conflictStmt, 1)))",
                preview: preview(text(conflictStmt, 4)),
                recordedAt: recordedAt(text(conflictStmt, 5)),
                axis: text(conflictStmt, 2), rooms: rooms))
        }

        let overTwoRooms = try scalar("""
        SELECT COUNT(*) FROM (
            SELECT session_id, turn_index FROM space_turns
             GROUP BY 1, 2 HAVING COUNT(*) > 2);
        """)
        let orphanAssignments = try scalar("""
        SELECT COUNT(*) FROM space_turns st
         WHERE NOT EXISTS (SELECT 1 FROM turn_digests td
                            WHERE td.session_id = st.session_id
                              AND td.turn_index = st.turn_index);
        """)
        var roomsWithoutAxis: [String] = []
        let noAxisStmt = try prepare("""
        SELECT s.space_id FROM spaces s
         WHERE COALESCE(s.axis, '') = ''
           AND EXISTS (SELECT 1 FROM space_turns st WHERE st.space_id = s.space_id)
         ORDER BY 1;
        """)
        defer { sqlite3_finalize(noAxisStmt) }
        while try stepRowOrDone(noAxisStmt) {
            roomsWithoutAxis.append(text(noAxisStmt, 0))
        }

        return RefinementRoomAudit(
            turnsWithDigest: turnsWithDigest,
            unassigned: unassigned,
            unassignedSamples: unassignedSamples,
            sameAxisConflicts: sameAxisConflicts,
            sameAxisConflictSamples: sameAxisConflictSamples,
            overTwoRooms: overTwoRooms,
            orphanAssignments: orphanAssignments,
            roomsWithoutAxis: roomsWithoutAxis)
    }
}
