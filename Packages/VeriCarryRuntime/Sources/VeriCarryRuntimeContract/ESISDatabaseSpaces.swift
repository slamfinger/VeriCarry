import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - Spaces (grouping key: narrows scope only, never part of identity).

    public struct SpaceRow: Equatable, Sendable {
        public let spaceID: String
        public let title: String
        public let titleSource: String
        public let kind: String
        public let parentSpaceID: String?
        public let createdAt: String
    }

    private static let spaceColumns =
        "space_id, title, title_source, kind, parent_space_id, created_at"

    private func spaceRow(_ stmt: OpaquePointer) -> SpaceRow {
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        return SpaceRow(
            spaceID: text(0), title: text(1), titleSource: text(2), kind: text(3),
            parentSpaceID: sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : text(4),
            createdAt: text(5))
    }

    /// Creates a space. `title` is the identity; `titleSource` records its origin:
    /// folder name ('filename'), in-document title ('document'), or human ('human').
    @discardableResult
    public func createSpace(
        title: String, kind: String = "collection", titleSource: String = "human",
        parentSpaceID: String? = nil
    ) throws -> SpaceRow {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw DatabaseError.sql("createSpace: empty title")
        }
        let spaceID = "space-" + UUID().uuidString.lowercased()
        try execBinding("""
        INSERT INTO spaces(space_id, title, title_source, kind, parent_space_id, created_at)
        VALUES(?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, spaceID)
            try bind(stmt, 2, name)
            try bind(stmt, 3, titleSource)
            try bind(stmt, 4, kind)
            try bind(stmt, 5, parentSpaceID)
            try bind(stmt, 6, Self.stamp(Date()))
        }
        guard let row = try space(id: spaceID) else {
            throw DatabaseError.sql("createSpace: row missing after write")
        }
        return row
    }

    public func space(id spaceID: String) throws -> SpaceRow? {
        let stmt = try prepare("SELECT \(Self.spaceColumns) FROM spaces WHERE space_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, spaceID)
        guard try stepRowOrDone(stmt) else { return nil }
        return spaceRow(stmt)
    }

    /// Resolve a room selector to its space row. A room is named by its title
    /// (Chinese/English — what `isrefine rooms` prints as `room`); a space id is
    /// still accepted as the identity fallback. `space(id:)` stays the pure
    /// identity lookup.
    public func resolveSpace(_ selector: String) throws -> SpaceRow? {
        let name = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if let byID = try space(id: name) { return byID }
        let stmt = try prepare("""
        SELECT \(Self.spaceColumns) FROM spaces
         WHERE title = ? COLLATE NOCASE
         ORDER BY created_at, space_id LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, name)
        guard try stepRowOrDone(stmt) else { return nil }
        return spaceRow(stmt)
    }

    /// Which space a root is currently attached to.
    public func space(forRoot rootID: String) throws -> SpaceRow? {
        let stmt = try prepare("""
        SELECT s.space_id, s.title, s.title_source, s.kind,
               s.parent_space_id, s.created_at
          FROM roots r JOIN spaces s ON s.space_id = r.space_id
         WHERE r.root_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        guard try stepRowOrDone(stmt) else { return nil }
        return spaceRow(stmt)
    }

    /// Attaches a root to a space. Used when the user confirms a move: same space,
    /// new directory; identity, title, and history stay in place.
    public func setRootSpace(rootID: String, spaceID: String?) throws {
        let changed = try execBinding("UPDATE roots SET space_id=? WHERE root_id=?;") { stmt in
            try bind(stmt, 1, spaceID)
            try bind(stmt, 2, rootID)
        }
        guard changed == 1 else {
            throw DatabaseError.sql("setRootSpace: no root \(rootID)")
        }
    }

    public func listSpaces() throws -> [SpaceRow] {
        let stmt = try prepare(
            "SELECT \(Self.spaceColumns) FROM spaces ORDER BY title, space_id;")
        defer { sqlite3_finalize(stmt) }
        var rows: [SpaceRow] = []
        while try stepRowOrDone(stmt) { rows.append(spaceRow(stmt)) }
        return rows
    }

    // MARK: - Room maintenance (manual operations)

    /// What a room holds: external directories, turn ownership, session ownership.
    /// Checked first: a room is ownership, not content, so delete never cascades.
    public struct SpaceOccupancy: Equatable, Sendable {
        public let roots: Int
        public let turns: Int
        public let sessions: Int
        public var total: Int { roots + turns + sessions }
    }

    public func spaceOccupancy(_ spaceID: String) throws -> SpaceOccupancy {
        func count(_ sql: String) throws -> Int {
            let stmt = try prepare(sql)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, spaceID)
            guard try stepRowOrDone(stmt) else {
                throw DatabaseError.sql("spaceOccupancy: SELECT COUNT(*) returned no row")
            }
            return Int(sqlite3_column_int64(stmt, 0))
        }
        // `space_turns` is not created here — tools/assign_turn_spaces.py owns it.
        // On a database where that tool has not run the table is absent; turn
        // ownership then reads as 0, and must not fail status reads or room deletes.
        let hasTurnLedger = try tableExists("space_turns")
        return SpaceOccupancy(
            roots: try count("SELECT COUNT(*) FROM roots WHERE space_id=?;"),
            turns: hasTurnLedger
                ? try count("SELECT COUNT(*) FROM space_turns WHERE space_id=?;") : 0,
            sessions: try count("SELECT COUNT(*) FROM agent_sessions WHERE space_id=?;"))
    }

    /// Deletes empty rooms only; a non-empty room throws its occupancy count for the UI.
    /// No cascade: reading "delete room" as "delete content" is an irreversible leap.
    public func deleteEmptySpace(_ spaceID: String) throws {
        try transaction {
            let occupancy = try spaceOccupancy(spaceID)
            guard occupancy.total == 0 else {
                throw DatabaseError.sql(
                    "deleteEmptySpace: \(spaceID) still holds roots=\(occupancy.roots) "
                        + "turns=\(occupancy.turns) sessions=\(occupancy.sessions)")
            }
            let changed = try execBinding("DELETE FROM spaces WHERE space_id=?;") {
                try bind($0, 1, spaceID)
            }
            guard changed == 1 else {
                throw DatabaseError.sql("deleteEmptySpace: no space \(spaceID)")
            }
        }
    }

    /// Renames a room. A room is a label; renaming relabels it.
    /// `titleSource` becomes human so later automatic naming cannot overwrite it.
    public func renameSpace(_ spaceID: String, title: String, titleSource: String = "human")
        throws
    {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw DatabaseError.sql("renameSpace: empty title")
        }
        let changed = try execBinding(
            "UPDATE spaces SET title=?, title_source=? WHERE space_id=?;"
        ) {
            try bind($0, 1, name)
            try bind($0, 2, titleSource)
            try bind($0, 3, spaceID)
        }
        guard changed == 1 else {
            throw DatabaseError.sql("renameSpace: no space \(spaceID)")
        }
    }

    /// Who takes over a room's ownership before that room name is deleted.
    ///
    /// Existing names win, in order: same-axis room (when the database carries an axis
    /// column) → "Other" → the room with most members. Nil when none fits, so the UI
    /// can offer "create a room" or "rename this name" rather than dangling ownership.
    public func spaceDeletionTarget(for spaceID: String) throws -> SpaceRow? {
        let others = try listSpaces().filter { $0.spaceID != spaceID }
        guard !others.isEmpty else { return nil }

        // Same axis: `axis` comes from an external tool; absent, this step is skipped.
        if try columnExists("spaces", "axis"), let axis = try spaceAxis(spaceID),
            !axis.isEmpty
        {
            for candidate in others {
                if try spaceAxis(candidate.spaceID) == axis {
                    return candidate
                }
            }
        }
        if let fallback = others.first(where: { $0.spaceID == "space-room-other" }) {
            return fallback
        }
        var best: (row: SpaceRow, total: Int)?
        for candidate in others {
            let total = try spaceOccupancy(candidate.spaceID).total
            if best == nil || total > best!.total {
                best = (candidate, total)
            }
        }
        // All empty still returns one: a name must land on a room, so pick the first.
        return best?.row ?? others.first
    }

    /// Current `spaces.axis` value, nil when an external tool has not added the column.
    public func spaceAxis(_ spaceID: String) throws -> String? {
        try beforeSpaceAxisLookupForTesting?(spaceID)
        guard try columnExists("spaces", "axis") else { return nil }
        let stmt = try prepare("SELECT axis FROM spaces WHERE space_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, spaceID)
        guard try stepRowOrDone(stmt) else { return nil }
        guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return String(cString: sqlite3_column_text(stmt, 0))
    }

    public struct SpaceMergeReport: Equatable, Sendable {
        public let movedRoots: Int
        public let movedTurns: Int
        public let movedSessions: Int
        /// Turns already attached to the target room that need no move.
        public let absorbedTurns: Int
    }

    /// Moves all of source's ownership to target, then deletes the now-empty source.
    /// `space_turns`' key includes `space_id`, so a turn can belong to two rooms at once:
    /// `INSERT OR IGNORE` before `DELETE` avoids key collisions without dropping ownership.
    /// Source occupancy must re-read zero afterwards, else the transaction rolls back.
    @discardableResult
    public func mergeSpace(source sourceID: String, into targetID: String) throws
        -> SpaceMergeReport
    {
        guard sourceID != targetID else {
            throw DatabaseError.sql("mergeSpace: source and target are the same space")
        }
        guard try space(id: sourceID) != nil else {
            throw DatabaseError.sql("mergeSpace: no source \(sourceID)")
        }
        guard try space(id: targetID) != nil else {
            throw DatabaseError.sql("mergeSpace: no target \(targetID)")
        }
        try ensureRoomSchema()
        return try transactionResult {
            try beforeMergeSpaceAbsorbedCountForTesting?()
            let absorbed: Int
            do {
                let stmt = try prepare("""
                SELECT COUNT(*) FROM space_turns s
                 WHERE s.space_id=?
                   AND EXISTS (SELECT 1 FROM space_turns t
                                WHERE t.space_id=?
                                  AND t.session_id=s.session_id
                                  AND t.turn_index=s.turn_index);
                """)
                defer { sqlite3_finalize(stmt) }
                try bind(stmt, 1, sourceID)
                try bind(stmt, 2, targetID)
                absorbed = try stepRowOrDone(stmt)
                    ? Int(sqlite3_column_int64(stmt, 0)) : 0
            }
            let copied = try execBinding("""
                INSERT OR IGNORE INTO space_turns(
                    session_id, turn_index, space_id, assigned_by, assigned_at)
                SELECT session_id, turn_index, ?, assigned_by, assigned_at
                  FROM space_turns WHERE space_id=?;
                """) {
                    try bind($0, 1, targetID)
                    try bind($0, 2, sourceID)
            }
            _ = try execBinding("DELETE FROM space_turns WHERE space_id=?;") {
                try bind($0, 1, sourceID)
            }
            let roots = try execBinding("UPDATE roots SET space_id=? WHERE space_id=?;") {
                try bind($0, 1, targetID)
                try bind($0, 2, sourceID)
            }
            let sessions = try execBinding(
                "UPDATE agent_sessions SET space_id=? WHERE space_id=?;"
            ) {
                try bind($0, 1, targetID)
                try bind($0, 2, sourceID)
            }
            let leftover = try spaceOccupancy(sourceID)
            guard leftover.total == 0 else {
                throw DatabaseError.sql(
                    "mergeSpace: source still holds \(leftover.total) after move")
            }
            // Hand the name and criteria to the target. Without an alias, the next full
            // pass recreates the source room from its criteria—merged, then regrown.
            // Existing aliases to the source follow; no merge chain dangles.
            _ = try execBinding("""
            UPDATE space_room_aliases SET target_space_id=? WHERE target_space_id=?;
            """) {
                try bind($0, 1, targetID)
                try bind($0, 2, sourceID)
            }
            if let rule = try roomRulePattern(forSpaceID: sourceID) {
                try execBinding("""
                INSERT INTO space_room_aliases(
                    source_id, target_space_id, axis, pattern, merged_at)
                VALUES(?,?,?,?,?)
                ON CONFLICT(source_id) DO UPDATE SET
                    target_space_id=excluded.target_space_id,
                    axis=excluded.axis, pattern=excluded.pattern,
                    merged_at=excluded.merged_at;
                """) {
                    try bind($0, 1, sourceID)
                    try bind($0, 2, targetID)
                    try bind($0, 3, rule.axis)
                    try bind($0, 4, rule.pattern)
                    try bind($0, 5, Self.stamp(Date()))
                }
            }
            _ = try execBinding("DELETE FROM spaces WHERE space_id=?;") {
                try bind($0, 1, sourceID)
            }
            return SpaceMergeReport(
                movedRoots: roots, movedTurns: copied, movedSessions: sessions,
                absorbedTurns: absorbed)
        }
    }
}
