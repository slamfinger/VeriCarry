import Foundation
import CSQLite

/// Project notes: note records, history, scoped kind matching, ranking
/// watermark and the chat-message listing/search helpers that read them. Split
/// verbatim from ESISInfoSpace.swift along its existing MARK sections; no
/// logic change.

extension ESISDatabase {
    // MARK: - Project notes

    public struct InformationStatusPreflight: Equatable, Sendable {
        public struct Item: Equatable, Sendable {
            public let id: String
            public let ok: Bool
            public let detail: String
        }

        public let declaredSchemaVersion: Int
        public let schemaVersion: Int
        public let schemaMatch: Bool
        public let briefReadable: Bool
        public let dbWritable: Bool
        public let items: [Item]

        public var ok: Bool { items.allSatisfy(\.ok) }
    }

    public func informationStatusPreflight(
        databaseURL: URL,
        declaredSchemaVersion: Int = currentSchemaVersion,
        busyTimeoutMS: Int32 = 250
    ) -> InformationStatusPreflight {
        let actualSchemaVersion: Int
        let schemaDetail: String
        do {
            actualSchemaVersion = try schemaVersion()
            schemaDetail = "database schema \(actualSchemaVersion), declared \(declaredSchemaVersion)"
        } catch {
            actualSchemaVersion = 0
            schemaDetail = "schema version read failed: \(error)"
        }
        let schemaMatch = actualSchemaVersion == declaredSchemaVersion

        let briefKind = Self.scopedKind("brief", scope: Self.ownerNamespace)
        let briefReadable: Bool
        let briefDetail: String
        do {
            if let brief = try currentProjectNote(kind: briefKind) {
                _ = try readObject(brief.objectID)
                briefReadable = true
                briefDetail = "\(briefKind) object is readable"
            } else {
                briefReadable = false
                briefDetail = "\(briefKind) is absent"
            }
        } catch {
            briefReadable = false
            briefDetail = "\(briefKind) read failed: \(error)"
        }

        let writable = Self.probeWritable(at: databaseURL, busyTimeoutMS: busyTimeoutMS)
        let items = [
            InformationStatusPreflight.Item(
                id: "declared_schema_version", ok: declaredSchemaVersion > 0,
                detail: "declared schema version \(declaredSchemaVersion)"),
            InformationStatusPreflight.Item(
                id: "schema_match", ok: schemaMatch, detail: schemaDetail),
            InformationStatusPreflight.Item(
                id: "brief_readable", ok: briefReadable, detail: briefDetail),
            InformationStatusPreflight.Item(
                id: "db_writable", ok: writable.ok, detail: writable.detail),
        ]
        return InformationStatusPreflight(
            declaredSchemaVersion: declaredSchemaVersion,
            schemaVersion: actualSchemaVersion,
            schemaMatch: schemaMatch,
            briefReadable: briefReadable,
            dbWritable: writable.ok,
            items: items)
    }

    /// One recorded judgement. The row is immutable: a later note may supersede
    /// it, but nothing edits it, so the claim that was believed at a time stays
    /// readable after that time has passed.
    public struct ProjectNote: Equatable, Sendable {
        public let noteID: String
        public let kind: String
        public let claim: String
        public let supersedes: String?
        public let objectID: String
        public let recordedAt: String
        /// True when `claim` is an increment on top of `supersedes` rather than a
        /// restatement of the whole judgement. Readers of the current judgement
        /// never see a bare increment: `currentProjectNote` composes the chain
        /// first, so an append row only ever reaches callers through history.
        public let appended: Bool

        public init(
            noteID: String, kind: String, claim: String, supersedes: String?,
            objectID: String, recordedAt: String, appended: Bool = false
        ) {
            self.noteID = noteID
            self.kind = kind
            self.claim = claim
            self.supersedes = supersedes
            self.objectID = objectID
            self.recordedAt = recordedAt
            self.appended = appended
        }
    }

    /// Append a judgement of `kind` and supersede the current one of the same
    /// kind. "Current" is derived from the supersede pointers, never stored as a
    /// flag: a status bit is a second place that can disagree with the history.
    ///
    /// Recording a byte-identical claim again is a no-op — the object is already
    /// the current answer, so a second pointer would add history without adding
    /// a claim.
    @discardableResult
    public func recordProjectNote(
        kind: String, claim: String, append: Bool = false, at: Date = Date()
    ) throws -> (note: ProjectNote, superseded: String?, created: Bool) {
        let text = claim.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw DatabaseError.sql("project note claim is empty")
        }
        let trimmedKind = kind.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKind.isEmpty else {
            throw DatabaseError.sql("project note kind is empty")
        }
        return try transactionResult {
            let current = try currentProjectNote(kind: trimmedKind)
            // An increment has nothing to increment without a base: writing it as
            // a base would silently turn a delta into the whole judgement.
            if append, current == nil {
                throw DatabaseError.sql(
                    "project note append requires a base note of kind \(trimmedKind)")
            }
            let objectID = try ensureObject(Data(text.utf8))
            if let current, current.objectID == objectID {
                return (current, nil, false)
            }
            let noteID = UUID().uuidString
            let recordedAt = Self.stamp(at)
            try execBinding("""
            INSERT INTO project_notes(
                note_id, kind, claim, supersedes, object_id, recorded_at, append)
            VALUES(?,?,?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, noteID)
                try bind(stmt, 2, trimmedKind)
                try bind(stmt, 3, text)
                try bind(stmt, 4, current?.noteID)
                try bind(stmt, 5, objectID)
                try bind(stmt, 6, recordedAt)
                try bind(stmt, 7, Int64(append ? 1 : 0))
            }
            let note = ProjectNote(
                noteID: noteID, kind: trimmedKind, claim: text,
                supersedes: current?.noteID, objectID: objectID,
                // The row keeps exactly what `stamp(at)` produced; the value
                // handed back obeys the same epoch contract every read does, so
                // a write and the read that follows cannot disagree.
                recordedAt: ProjectNoteEpoch.normalizedStamp(recordedAt),
                appended: append)
            return (note, current?.noteID, true)
        }
    }

    /// The note of `kind` that nothing later supersedes, if one was recorded.
    ///
    /// When the newest row is an increment, the chain behind it is composed here:
    /// the reader gets one judgement (base text followed by every increment in
    /// order), never a bare delta. Composition is a pure function of the stored
    /// rows, so the same history always renders the same bytes.
    public func currentProjectNote(kind: String) throws -> ProjectNote? {
        guard let head = try headProjectNote(kind: kind) else { return nil }
        guard head.appended else { return head }
        return try composedProjectNote(head: head)
    }

    /// The newest row of `kind`, exactly as stored. Composition starts here so a
    /// caller never walks a chain that was already composed.
    private func headProjectNote(kind: String) throws -> ProjectNote? {
        // Migrations that fold legacy kinds (v48/v49) read notes while the store
        // is still below v66, where `append` does not exist yet. Reading is a
        // pure observation either way; only the composition differs.
        guard try projectNotesHaveAppendColumn() else {
            let legacy = try prepare("""
            SELECT p.note_id, p.kind, p.claim, p.supersedes, p.object_id, p.recorded_at
              FROM project_notes p
             WHERE p.kind = ?
               AND NOT EXISTS (
                   SELECT 1 FROM project_notes q
                    WHERE q.supersedes = p.note_id AND q.kind = p.kind)
             ORDER BY p.rowid DESC LIMIT 1;
            """)
            defer { sqlite3_finalize(legacy) }
            try bind(legacy, 1, kind)
            guard try stepRowOrDone(legacy) else { return nil }
            return projectNote(from: legacy)
        }
        let stmt = try prepare("""
        SELECT p.note_id, p.kind, p.claim, p.supersedes, p.object_id, p.recorded_at, p.append
          FROM project_notes p
         WHERE p.kind = ?
           AND NOT EXISTS (
               SELECT 1 FROM project_notes q
                WHERE q.supersedes = p.note_id AND q.kind = p.kind)
         ORDER BY p.rowid DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, kind)
        guard try stepRowOrDone(stmt) else { return nil }
        return projectNote(from: stmt, appended: sqlite3_column_int64(stmt, 6) != 0)
    }

    private func projectNotesHaveAppendColumn() throws -> Bool {
        try columnExists("project_notes", "append")
    }

    /// Compose `base + increments`. Bounded: a corrupt or circular chain stops at
    /// `limit` rows instead of walking forever.
    private func composedProjectNote(
        head: ProjectNote, limit: Int = 512
    ) throws -> ProjectNote {
        var chain: [ProjectNote] = [head]
        var cursor = head
        var steps = 0
        while cursor.appended, let previousID = cursor.supersedes, steps < limit {
            steps += 1
            guard let previous = try projectNoteByID(previousID) else { break }
            chain.append(previous)
            cursor = previous
        }
        let claim = chain.reversed().map(\.claim).joined(separator: "\n\n")
        return ProjectNote(
            noteID: head.noteID, kind: head.kind, claim: claim,
            supersedes: nil, objectID: head.objectID,
            recordedAt: head.recordedAt, appended: true)
    }

    private func projectNoteByID(_ noteID: String) throws -> ProjectNote? {
        guard try projectNotesHaveAppendColumn() else { return nil }
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at, append
          FROM project_notes WHERE note_id = ? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, noteID)
        guard try stepRowOrDone(stmt) else { return nil }
        return projectNote(from: stmt, appended: sqlite3_column_int64(stmt, 6) != 0)
    }

    /// What the current judgement is made of: base characters, how many
    /// increments, and how large the last one was relative to the whole.
    /// Reported after a write so a rewrite is visible as a rewrite.
    public func projectNoteComposition(
        kind: String
    ) throws -> (baseChars: Int, appends: Int, assembledChars: Int, lastIncrementChars: Int)? {
        guard let head = try headProjectNote(kind: kind) else { return nil }
        var chain: [ProjectNote] = [head]
        var cursor = head
        var steps = 0
        while cursor.appended, let previousID = cursor.supersedes, steps < 512 {
            steps += 1
            guard let previous = try projectNoteByID(previousID) else { break }
            chain.append(previous)
            cursor = previous
        }
        let ordered = Array(chain.reversed())
        let baseChars = ordered.first?.claim.count ?? 0
        let appends = max(0, ordered.count - 1)
        let assembled = ordered.map(\.claim).joined(separator: "\n\n").count
        return (
            baseChars: baseChars,
            appends: appends,
            assembledChars: assembled,
            lastIncrementChars: appends > 0 ? (ordered.last?.claim.count ?? 0) : 0
        )
    }

    /// Newest first. The whole history of a kind is what makes a changed
    /// judgement visible as a change instead of as a fact that was always so.
    public func projectNoteHistory(
        kind: String, limit: Int = 20
    ) throws -> [ProjectNote] {
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at
          FROM project_notes WHERE kind = ? ORDER BY rowid DESC LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, kind)
        try bind(stmt, 2, Int64(max(limit, 1)))
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    /// Read judgements by note_id prefix (`GET /v1/vericarry/notes?note_id=…`). Prefix matching lets
    /// a caller open the original with only the first 8 chars; newest first.
    /// Notes are namespaced by `kind@scope`, so a prefix hit must also belong to the
    /// caller's scope; the Owner additionally keeps the legacy unscoped rows, the
    /// same compatibility rule settlement reads use.
    public func projectNotesMatching(
        prefix: String, scope: String, limit: Int = 5
    ) throws -> [ProjectNote] {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at
          FROM project_notes
         WHERE note_id LIKE ? ESCAPE '\\'
           AND (kind LIKE ? ESCAPE '\\' OR (? = ? AND instr(kind, '@') = 0))
         ORDER BY rowid DESC LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, Self.likeEscaped(trimmed.uppercased()) + "%")
        try bind(stmt, 2, "%@" + Self.likeEscaped(scope))
        try bind(stmt, 3, scope)
        try bind(stmt, 4, Self.ownerNamespace)
        try bind(stmt, 5, Int64(max(limit, 1)))
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    public func projectNoteCount(kind: String) throws -> Int {
        let stmt = try prepare("SELECT COUNT(*) FROM project_notes WHERE kind = ?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, kind)
        guard try stepRowOrDone(stmt) else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Append watermark of the notes that can rank, for the demand basis.
    ///
    /// Notes are a ranked source but no other basis component covers them: a
    /// new judgement changes what `projectNotesMatchingAny` returns while the
    /// chat and settlement watermarks stay put, which made an already settled
    /// demand refuse as "cached retrieval result diverges" until a different
    /// question was asked. `rowid` is append-only here and `COUNT(*)` also
    /// notices the one historical delete (v49).
    ///
    /// Rolling digests are excluded because ranking excludes them: rewriting a
    /// digest each few minutes must not mint a new demand id.
    public func projectNoteRankingWatermark() throws -> (count: Int, maxRowID: Int64) {
        let stmt = try prepare("""
        SELECT COUNT(*), COALESCE(MAX(rowid), 0) FROM project_notes
         WHERE substr(kind, 1, instr(kind || '@', '@') - 1) <> 'digest';
        """)
        defer { sqlite3_finalize(stmt) }
        guard try stepRowOrDone(stmt) else { return (0, 0) }
        return (Int(sqlite3_column_int64(stmt, 0)), sqlite3_column_int64(stmt, 1))
    }

    /// Read judgements by keyword; return only the newest row per kind.
    ///
    /// Judgements are excluded from object-projection ranking: one brief rewrite leaves
    /// several full-text generations, each taking a slot; a multi-word query can push
    /// every current judgement out of results. History stays; default is current-only.
    public func projectNotesMatchingAny(
        terms: [String], limit: Int = 6
    ) throws -> [ProjectNote] {
        let terms = terms.filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }
        var alternatives: [String] = []
        var binds: [String] = []
        for term in terms {
            alternatives.append("p.claim LIKE ? ESCAPE '\\'")
            binds.append("%" + Self.likeEscaped(term) + "%")
        }
        let sql = """
        SELECT p.note_id, p.kind, p.claim, p.supersedes, p.object_id, p.recorded_at
          FROM project_notes p
         WHERE (\(alternatives.joined(separator: " OR ")))
           -- digest 是机械滚动摘录，不是判断：它每轮重写一次，正文与轮次账本
           -- 重复。放进判断通道就会把真正的判断和事实挤下去（2026-12-01 实测：
           -- 一条滚动摘录排到了事实本体前面）。
           AND substr(p.kind, 1, instr(p.kind || '@', '@') - 1) <> 'digest'
           AND p.rowid = (
               SELECT MAX(q.rowid) FROM project_notes q
                WHERE substr(q.kind, 1, instr(q.kind || '@', '@') - 1)
                    = substr(p.kind, 1, instr(p.kind || '@', '@') - 1))
         ORDER BY p.rowid DESC
         LIMIT ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (idx, value) in binds.enumerated() {
            try bind(stmt, Int32(idx + 1), value)
        }
        try bind(stmt, Int32(binds.count + 1), Int64(max(limit, 1)))
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    /// Current entries for kinds starting with `prefix` (`brief`, `brief@codex`, …).
    /// Only all-kinds callers use this; default is per client; cross-client explicit.
    public func currentProjectNotes(kindPrefix: String) throws -> [ProjectNote] {
        // "Not superseded" is a relation between rows of the SAME kind: an
        // unrelated kind whose `supersedes` points at one of these rows must
        // not hide it. The prefix is anchored at a boundary — `brief` matches
        // `brief` and `brief@…`, not `briefcase@owner`.
        let stmt = try prepare("""
        SELECT p.note_id, p.kind, p.claim, p.supersedes, p.object_id, p.recorded_at
          FROM project_notes p
         WHERE (p.kind = ? OR p.kind LIKE ? || '@%')
           AND NOT EXISTS (
               SELECT 1 FROM project_notes q
                WHERE q.supersedes = p.note_id AND q.kind = p.kind)
         ORDER BY p.kind, p.recorded_at;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, kindPrefix)
        try bind(stmt, 2, kindPrefix)
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    /// Material recorded after the judgement was written, oldest first.
    ///
    /// Material a judgement has not accounted for yet. Any kind counts: handoff must
    /// answer what this judgement has not included, so decision, status, and window are
    /// all material. Excluding window would let decisions bypass handoff and leave
    /// readers on a stale list. Exclude rolling digests (`digest*`): they refresh each
    /// five minutes, are process noise, and would drown out new decisions.
    ///
    /// It is returned as a list and never merged into the judgement: the reader
    /// still has to decide what, if anything, the new material changes.
    /// `recorded_at` is Core Data seconds, so both sides are compared as REAL
    /// rather than as text — through `ProjectNoteEpoch.recordedAtSQL()`, because
    /// rows written out-of-band in Unix seconds would otherwise outrank every
    /// well-formed row forever and pin `stale` to true.
    public func projectNotesNewerThan(
        than recordedAt: String, scope: String
    ) throws -> [ProjectNote] {
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at
          FROM project_notes
         WHERE kind LIKE '%@' || ?
           AND kind NOT LIKE 'digest%'
           AND \(ProjectNoteEpoch.recordedAtSQL()) > CAST(? AS REAL)
         ORDER BY \(ProjectNoteEpoch.recordedAtSQL()) ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, scope)
        try bind(stmt, 2, ProjectNoteEpoch.normalizedStamp(recordedAt))
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    public func projectNotesNewerThan(than recordedAt: String) throws -> [ProjectNote] {
        let stmt = try prepare("""
        SELECT note_id, kind, claim, supersedes, object_id, recorded_at
          FROM project_notes
         WHERE kind NOT LIKE 'digest%'
           AND \(ProjectNoteEpoch.recordedAtSQL()) > CAST(? AS REAL)
         ORDER BY \(ProjectNoteEpoch.recordedAtSQL()) ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, ProjectNoteEpoch.normalizedStamp(recordedAt))
        var notes: [ProjectNote] = []
        while try stepRowOrDone(stmt) { notes.append(projectNote(from: stmt)) }
        return notes
    }

    /// Dynamic handoff: summaries of the most recent turns form a rolling excerpt.
    ///
    /// Not a judgment and no substitute for the brief: the brief states current
    /// state, this list states what happened recently, each entry timestamped,
    /// old ones rolling off. Source is IS's own `turn_digests`, already condensed.
    ///
    /// The time gate throttles, it does not sharpen: one round writes one digest per
    /// role; unchanged content is skipped so the supersede chain gains no empty row.
    @discardableResult
    public func refreshRollingDigest(
        scope: String? = nil, limit: Int = 10,
        minimumInterval: TimeInterval = 300, at now: Date = Date()
    ) throws -> ProjectNote? {
        let kind = Self.scopedKind("digest", scope: scope)
        let current = try currentProjectNote(kind: kind)
        if let current, let recorded = Double(current.recordedAt),
           now.timeIntervalSinceReferenceDate - recorded < minimumInterval {
            return nil
        }
        let rows = try recentDigests(limit: max(limit, 1), scope: scope)
        guard !rows.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        var lines = ["动态交接 · 最近 \(rows.count) 轮 · 自动摘录，含时刻，不得当现值"]
        for row in rows {
            let when = Double(row.createdAt).map {
                formatter.string(from: Date(timeIntervalSinceReferenceDate: $0))
            } ?? row.createdAt
            let head = String(
                (row.digest.split(separator: "\n").first.map(String.init) ?? "")
                    .prefix(120))
            lines.append("- \(when) \(row.sessionID) t\(row.turnIndex) · \(head)")
        }
        let claim = lines.joined(separator: "\n")
        if claim == current?.claim { return nil }
        return try recordProjectNote(kind: kind, claim: claim, at: now).note
    }

    /// Every note lives in a namespace: `owner` for all first-party/local work,
    /// the 64-hex bearer digest for an external MCP client. There is no
    /// scope-less shared note and no per-provider twin — an absent scope is the
    /// local owner, not a third place a judgement can hide.
    public static func scopedKind(_ kind: String, scope: String?) -> String {
        let effectiveScope: String
        if let scope, !scope.isEmpty, scope != "all" {
            effectiveScope = scope
        } else {
            effectiveScope = ownerNamespace
        }
        let baseKind = kind.split(separator: "@", maxSplits: 1).first.map(String.init) ?? kind
        return "\(baseKind)@\(effectiveScope)"
    }

    func normalizeProjectNoteKindsV52() throws {
        struct DirtyKind {
            let noteID: String
            let kind: String
            let normalizedKind: String
            let claimSHA256: String
            let objectID: String
            let supersedes: String?
            let recordedAt: String
        }

        let stmt = try prepare("""
        SELECT note_id, kind, claim, object_id, supersedes, recorded_at
          FROM project_notes
         WHERE length(kind) - length(replace(kind, '@', '')) > 1
         ORDER BY rowid;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [DirtyKind] = []
        while try stepRowOrDone(stmt) {
            let noteID = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let kind = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let claim = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let objectID = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            let supersedes = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
            let recordedAt = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
            let parts = kind.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[1] == parts[2], !parts[0].isEmpty,
                  !parts[1].isEmpty
            else {
                throw DatabaseError.migrationMismatch(
                    "unsupported project note kind shape: \(kind) (\(noteID))")
            }
            rows.append(DirtyKind(
                noteID: noteID, kind: kind,
                normalizedKind: "\(parts[0])@\(parts[1])",
                claimSHA256: NativeSHA256.hexDigest(Data(claim.utf8)),
                objectID: objectID, supersedes: supersedes,
                recordedAt: recordedAt))
        }

        let beforeJSON = try Self.canonicalJSON(rows.map {
            [
                "note_id": $0.noteID, "kind": $0.kind,
                "claim_sha256": $0.claimSHA256, "object_id": $0.objectID,
                "supersedes": $0.supersedes ?? "", "recorded_at": $0.recordedAt,
            ]
        })
        let bodyJSON = try Self.canonicalJSON(rows.map {
            [
                "note_id": $0.noteID, "claim_sha256": $0.claimSHA256,
                "object_id": $0.objectID, "supersedes": $0.supersedes ?? "",
                "recorded_at": $0.recordedAt,
            ]
        })
        let beforeSHA256 = NativeSHA256.hexDigest(Data(beforeJSON.utf8))
        let bodySHA256 = NativeSHA256.hexDigest(Data(bodyJSON.utf8))

        for row in rows {
            let changed = try execBinding(
                "UPDATE project_notes SET kind=? WHERE note_id=? AND kind=?;"
            ) { stmt in
                try bind(stmt, 1, row.normalizedKind)
                try bind(stmt, 2, row.noteID)
                try bind(stmt, 3, row.kind)
            }
            guard changed == 1 else {
                throw DatabaseError.migrationMismatch(
                    "project note kind update changed \(changed) rows: \(row.noteID)")
            }
        }

        let remaining = try prepare("""
        SELECT COUNT(*) FROM project_notes
         WHERE length(kind) - length(replace(kind, '@', '')) > 1;
        """)
        defer { sqlite3_finalize(remaining) }
        guard try stepRowOrDone(remaining) else {
            throw DatabaseError.migrationMismatch("project note kind count missing")
        }
        let afterCount = Int(sqlite3_column_int64(remaining, 0))
        guard afterCount == 0 else {
            throw DatabaseError.migrationMismatch(
                "project note kinds still contain multiple suffixes: \(afterCount)")
        }
        let result = try Self.canonicalJSON([
            "before_count": rows.count, "after_count": afterCount,
            "before_sha256": beforeSHA256, "body_sha256": bodySHA256,
        ])
        try execBinding("""
        INSERT INTO migration_receipts(
            source_kind, source_digest, result, rows_imported, completed_at)
        VALUES(?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, "project_note_kind_normalization_v52")
            try bind(stmt, 2, beforeSHA256)
            try bind(stmt, 3, result)
            try bind(stmt, 4, Int64(rows.count))
            try bind(stmt, 5, Self.stamp(Date()))
        }
    }

    /// MCP session resolves to its bearer digest; every first-party non-MCP session resolves to owner.
    public static func clientScope(ofSession sessionID: String) -> String? {
        // MCP sessions are namespaced as mcp-<64-char bearer digest>-<agent session>.
        if sessionID.hasPrefix("mcp-") {
            let remainder = sessionID.dropFirst("mcp-".count)
            guard let separator = remainder.firstIndex(of: "-") else { return nil }
            let identity = String(remainder[..<separator])
            guard identity.range(
                of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
            else { return nil }
            return identity
        }
        // Every non-MCP session is first-party/local and belongs to owner.
        // Agent product names are provenance, not identity boundaries.
        return Self.ownerNamespace
    }

    private struct RecentDigest {
        let sessionID: String
        let turnIndex: Int
        let digest: String
        let createdAt: String
    }

    private func recentDigests(
        limit: Int, scope: String?
    ) throws -> [RecentDigest] {
        let sessionPrefix: String?
        if let scope {
            if scope == Self.ownerNamespace {
                // Local owner includes all first-party sessions, never MCP.
                sessionPrefix = "__owner__"
            } else if scope.range(
                of: "^[0-9a-f]{64}$", options: .regularExpression) != nil {
                sessionPrefix = "mcp-\(scope)-%"
            } else {
                return []
            }
        } else {
            sessionPrefix = nil
        }
        let filtered = sessionPrefix == "__owner__"
            ? "WHERE session_id NOT LIKE 'mcp-%'"
            : (sessionPrefix == nil ? "" : "WHERE session_id LIKE ?")
        let stmt = try prepare("""
        SELECT session_id, turn_index, digest, created_at FROM turn_digests
         \(filtered)
         ORDER BY CAST(created_at AS REAL) DESC LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        var slot: Int32 = 1
        if let sessionPrefix, sessionPrefix != "__owner__" {
            try bind(stmt, slot, sessionPrefix)
            slot += 1
        }
        try bind(stmt, slot, Int64(limit))
        var rows: [RecentDigest] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            rows.append(RecentDigest(
                sessionID: text(0), turnIndex: Int(sqlite3_column_int64(stmt, 1)),
                digest: text(2), createdAt: text(3)))
        }
        return rows.reversed()
    }

    private func projectNote(
        from stmt: OpaquePointer, appended: Bool = false
    ) -> ProjectNote {
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        let supersedes = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
        return ProjectNote(
            noteID: text(0), kind: text(1), claim: text(2), supersedes: supersedes,
            // The one place a stored `recorded_at` becomes a `ProjectNote`:
            // normalizing here fixes every reader (display, `newer_notes`,
            // the digest throttle) without rewriting the append-only row.
            objectID: text(4),
            recordedAt: ProjectNoteEpoch.normalizedStamp(text(5)),
            appended: appended)
    }

    /// Most recent local user row of a session, if it has one. This is used
    /// only for identical internal-operation bookkeeping suppression; ordinary
    /// local turns never adopt a row created by another request.
    func lastUserMessage(
        sessionID: String
    ) throws -> (messageID: Int64, digest: String, state: String)? {
        let stmt = try prepare("""
        SELECT id, content_sha256, turn_state FROM chat_messages
        WHERE session_id=? AND role='user' AND source_kind='local'
        ORDER BY id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        guard try stepRowOrDone(stmt),
            let text = sqlite3_column_text(stmt, 1)
        else { return nil }
        let state = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
        return (sqlite3_column_int64(stmt, 0), String(cString: text), state)
    }

    public struct ChatMessageRow: Equatable, Sendable {
        public let sessionID: String
        public let role: String
        public let content: String
        public let model: String?
        public let contentSHA256: String
        public let createdAt: String
    }

    public func listChatMessages(sessionID: String? = nil, limit: Int = 500) throws -> [ChatMessageRow] {
        let base = """
        SELECT c.session_id, c.role,
               COALESCE(CAST(o.content AS TEXT), c.content),
               c.model, c.content_sha256, c.created_at
        FROM chat_messages c
        LEFT JOIN is_objects o ON o.object_id=c.content_object_id
        """
        let sql = sessionID == nil
            ? base + " ORDER BY c.id DESC LIMIT \(limit);"
            : base + " WHERE c.session_id="
                + Self.sqlQuotedLiteral(sessionID!)
                + " ORDER BY c.id ASC LIMIT \(limit);"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var rows: [ChatMessageRow] = []
        while try stepRowOrDone(stmt) {
            func col(_ i: Int32) -> String {
                guard let c = sqlite3_column_text(stmt, i) else { return "" }
                return String(cString: c)
            }
            rows.append(ChatMessageRow(
                sessionID: col(0), role: col(1), content: col(2),
                model: col(3).isEmpty ? nil : col(3),
                contentSHA256: col(4), createdAt: col(5)))
        }
        return rows
    }

    public struct ChatHit: Equatable, Sendable, Codable {
        public let sessionID: String
        public let messageID: Int64
        public let role: String
        public let lineNo: Int
        public let lineText: String
        public let contentSHA256: String
        public let createdAt: String
    }

    /// Conversation retrieval: chat messages belong to the information space once
    /// persisted; keyword hits feed a demand's inputs, and only stored rows are read.
    public func searchChatMessages(
        query: String, sessionID: String? = nil, limit: Int = 200
    ) throws -> [ChatHit] {
        guard !query.isEmpty, limit > 0 else { return [] }
        var sql = """
        SELECT c.session_id, c.id, c.role,
               COALESCE(CAST(o.content AS TEXT), c.content),
               c.content_sha256, c.created_at
        FROM chat_messages c
        LEFT JOIN is_objects o ON o.object_id=c.content_object_id
        WHERE c.turn_state='committed'
        """
        if let sessionID {
            sql += " AND c.session_id=" + Self.sqlQuotedLiteral(sessionID)
        }
        sql += " ORDER BY c.session_id, c.id;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var hits: [ChatHit] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            let session = text(0) ?? ""
            let messageID = sqlite3_column_int64(stmt, 1)
            let role = text(2) ?? ""
            guard let body = text(3),
                NativeSHA256.hexDigest(Data(body.utf8)) == (text(4) ?? "")
            else { continue }
            for (idx, line) in body.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.localizedCaseInsensitiveContains(query) {
                hits.append(ChatHit(
                    sessionID: session, messageID: messageID, role: role,
                    lineNo: idx + 1, lineText: String(line.prefix(200)),
                    contentSHA256: text(4) ?? "", createdAt: text(5) ?? ""))
                if hits.count >= limit { return hits }
            }
        }
        return hits
    }

    public struct ChatIndexRow: Equatable, Sendable {
        public let sessionID: String
        public let messageID: Int64
        public let role: String
        public let content: String
        public let contentSHA256: String
        public let createdAt: String
        public var itemID: String { "chat:\(sessionID)/\(messageID)" }
    }

    /// Session scoping shared by every chat projection below. Ids are inlined
    /// as quoted literals, matching the rest of this file.
    /// SQL string literal with the single quote doubled — the one escaping rule
    /// for the few dynamic fragments that bind() cannot express.
    static func sqlQuotedLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private func sessionClause(_ sessionIDs: [String]?) -> String {
        guard let sessionIDs, !sessionIDs.isEmpty else { return "" }
        let quoted = sessionIDs.map(Self.sqlQuotedLiteral)
        return " AND c.session_id IN (\(quoted.joined(separator: ",")))"
    }

    /// Eligible chat messages as demand inputs, with their settled digest.
    /// Eligibility is the turn's own completion (`commitChatTurn`), not mere
    /// presence in the live table: another request's in-flight user text and a
    /// cancelled turn's input are conversation lines without semantic standing.
    ///
    /// `matchingAny` is a prefilter, never a filter: it drops rows that cannot
    /// mention any term, so every row kept here still has to survive the
    /// per-line `citationSnippet` byte scan. SQLite's default LIKE folds
    /// exactly the ASCII bytes `foldedASCII` folds and leaves every other byte
    /// alone, so the dropped set is provably empty of citations. It stays in
    /// SQL because materializing the whole space into Swift strings to find a
    /// few hundred hits costs far more than evaluating the same predicate in C.
    ///
    /// Words of 3+ characters use the `is_objects_fts` trigram index; 1–2
    /// character words build no trigram fragment and fall back to the LIKE full
    /// scan. Both paths yield the same hit set: the index covers only rows
    /// attached to is_objects, objectless rows still take LIKE, and their union
    /// is the complete hit set. The 3-character floor comes from trigrams,
    /// counted in Characters.
    static func isFTSEligible(_ term: String) -> Bool {
        term.count >= 3
    }

    /// FTS5 string literal: double-quoting the whole string makes it a phrase, and
    /// inner double quotes are doubled. Quoted, `%`, `_`, parens and colons are plain.
    static func ftsPhrase(_ term: String) -> String {
        "\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// LIKE escaping, paired with `ESCAPE '\'`: wildcards are literal here.
    static func likeEscaped(_ term: String) -> String {
        term
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// Retrieval row for one round's digest. The digest is an index, not the source
    /// text: a hit locates the round by `sessionID + turnIndex`, the bytes cited stay
    /// that round's source object (`answerObjectID`), and the line shown to a human
    /// is the digest itself.
    struct TurnDigestIndexRow: Sendable {
        let sessionID: String
        let turnIndex: Int
        let digest: String
        let keywords: String
        let answerObjectID: String?
        /// The round's own stamp, so a reader can say which round is later.
        let recordedAt: String
    }

    /// Both the digest text and the keywords participate in matching. Row count is
    /// one person's turn volume (382 rows), so this uses LIKE with no extra index.
    func turnDigestRows(matchingAny: [String]?) throws -> [TurnDigestIndexRow] {
        var rows: [TurnDigestIndexRow] = []
        try forEachTurnDigestRow(matchingAny: matchingAny) { rows.append($0) }
        return rows
    }

    /// Visit matching turn digests one row at a time; SQL errors propagate at the
    /// exact cursor boundary instead of being converted into a partial result.
    func forEachTurnDigestRow(
        matchingAny: [String]?, sessionIDs: [String]? = nil,
        newestFirst: Bool = false, limit: Int? = nil,
        _ body: (TurnDigestIndexRow) throws -> Void
    ) throws {
        let terms = (matchingAny ?? []).filter { !$0.isEmpty }
        var sql = """
        SELECT d.session_id, d.turn_index, d.digest, d.keywords, c.content_object_id,
               d.created_at
        FROM turn_digests d
        LEFT JOIN chat_messages c ON c.id = d.answer_message_id
        """
        var binds: [String] = []
        if !terms.isEmpty {
            var alternatives: [String] = []
            for term in terms {
                alternatives.append(
                    "(d.digest LIKE ? ESCAPE '\\' OR d.keywords LIKE ? ESCAPE '\\')")
                binds.append("%" + Self.likeEscaped(term) + "%")
                binds.append("%" + Self.likeEscaped(term) + "%")
            }
            sql += " WHERE " + alternatives.joined(separator: " OR ")
        }
        if let sessionIDs, !sessionIDs.isEmpty {
            let quoted = sessionIDs.map(Self.sqlQuotedLiteral)
            sql += terms.isEmpty
                ? " WHERE d.session_id IN (\(quoted.joined(separator: ",")))"
                : " AND d.session_id IN (\(quoted.joined(separator: ",")))"
        }
        sql += newestFirst
            ? " ORDER BY d.created_at DESC, d.session_id COLLATE BINARY, d.turn_index DESC"
            : " ORDER BY d.session_id COLLATE BINARY, d.turn_index"
        if let limit, limit > 0 { sql += " LIMIT \(limit)" }
        sql += ";"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (idx, value) in binds.enumerated() {
            try bind(stmt, Int32(idx + 1), value)
        }
        while try stepRowOrDone(stmt) {
            try checkInfoScanCancellation()
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            try body(TurnDigestIndexRow(
                sessionID: text(0) ?? "",
                turnIndex: Int(sqlite3_column_int64(stmt, 1)),
                digest: text(2) ?? "",
                keywords: text(3) ?? "",
                answerObjectID: text(4),
                recordedAt: text(5) ?? ""))
        }
    }

    /// Committed chat rows, read-only. The App-side check that a failed
    /// settlement leaves no assistant row reads through this port; its return type
    /// is already public, so the method is public as well.
    public func chatIndexRows(
        sessionIDs: [String]?, matchingAny: [String]? = nil
    ) throws -> [ChatIndexRow] {
        var rows: [ChatIndexRow] = []
        try forEachChatIndexRow(sessionIDs: sessionIDs, matchingAny: matchingAny) {
            rows.append($0)
        }
        return rows
    }

    /// Visit committed chat candidates one at a time. The SQL predicate remains
    /// a prefilter only; callers still verify bytes and build citations in Swift.
    func forEachChatIndexRow(
        sessionIDs: [String]?, matchingAny: [String]? = nil,
        _ body: (ChatIndexRow) throws -> Void
    ) throws {
        var sql = """
        SELECT c.session_id, c.id, c.role,
               COALESCE(CAST(o.content AS TEXT), c.content),
               c.content_sha256, c.created_at
        FROM chat_messages c
        LEFT JOIN is_objects o ON o.object_id=c.content_object_id
        WHERE c.turn_state='committed'
        """
        sql += sessionClause(sessionIDs)
        let terms = (matchingAny ?? []).filter { !$0.isEmpty }
        var binds: [String] = []
        if !terms.isEmpty {
            var alternatives: [String] = []
            for term in terms {
                if Self.isFTSEligible(term) {
                    alternatives.append(
                        "(o.rowid IN (SELECT rowid FROM is_objects_fts"
                            + " WHERE is_objects_fts MATCH ?)"
                            + " OR ((o.rowid IS NULL"
                            + " OR o.rowid NOT IN (SELECT object_rowid FROM is_search_indexed))"
                            + " AND CAST(COALESCE(o.content, c.content) AS TEXT)"
                            + " LIKE ? ESCAPE '\\'))")
                    binds.append(Self.ftsPhrase(term))
                    binds.append("%" + Self.likeEscaped(term) + "%")
                } else {
                    alternatives.append(
                        "CAST(COALESCE(o.content, c.content) AS TEXT) LIKE ? ESCAPE '\\'")
                    binds.append("%" + Self.likeEscaped(term) + "%")
                }
            }
            sql += " AND (" + alternatives.joined(separator: " OR ") + ")"
        }
        sql += " ORDER BY c.session_id COLLATE BINARY, c.id;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (idx, value) in binds.enumerated() {
            try bind(stmt, Int32(idx + 1), value)
        }
        while try stepRowOrDone(stmt) {
            try checkInfoScanCancellation()
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            try body(ChatIndexRow(
                sessionID: text(0) ?? "", messageID: sqlite3_column_int64(stmt, 1),
                role: text(2) ?? "", content: text(3) ?? "",
                contentSHA256: text(4) ?? "", createdAt: text(5) ?? ""))
        }
    }

    public struct ChatScopeRow: Equatable, Sendable {
        public let sessionID: String
        public let messageID: Int64
        public let contentSHA256: String
        public var itemID: String { "chat:\(sessionID)/\(messageID)" }
    }

    public struct SearchableObjectRow: Equatable, Sendable {
        public let objectID: String
        public let content: String
        /// Recorded time of the object row (store stamp form); search items cite
        /// it so a reader can tell the latest claim from an older one.
        public let createdAt: String
        /// Non-empty marks this body as a project judgment (brief / contract / status …):
        /// citable, but the reader must see it is a judgment and whether it is superseded.
        public let noteID: String?
        public let noteKind: String?
        public let noteSuperseded: Bool
    }

    /// Fact objects registered in the retrieval projection. Each query term is one
    /// phrase and phrases OR together, so "007 segment" need not be contiguous: any
    /// phrase hit is a candidate; per-line citation stays InformationLoop's byte scan.
    func forEachSearchableObjectRow(
        matchingAny terms: [String], _ body: (SearchableObjectRow) throws -> Void
    ) throws {
        let terms = terms.filter { !$0.isEmpty }
        guard !terms.isEmpty else { return }
        var alternatives: [String] = []
        var binds: [String] = []
        for term in terms {
            if Self.isFTSEligible(term) {
                alternatives.append(
                    "o.rowid IN (SELECT rowid FROM is_objects_fts"
                        + " WHERE is_objects_fts MATCH ?)")
                binds.append(Self.ftsPhrase(term))
            } else {
                alternatives.append(
                    "CAST(o.content AS TEXT) LIKE ? ESCAPE '\\'")
                binds.append("%" + Self.likeEscaped(term) + "%")
            }
        }
        let sql = """
        SELECT o.object_id, CAST(o.content AS TEXT),
               o.created_at, p.note_id, p.kind,
               CASE WHEN p.note_id IS NOT NULL AND EXISTS (
                   SELECT 1 FROM project_notes q WHERE q.supersedes = p.note_id)
               THEN 1 ELSE 0 END
        FROM is_search_indexed s
        JOIN is_objects o ON o.rowid = s.object_rowid
        LEFT JOIN project_notes p ON p.object_id = o.object_id
                                 AND p.rowid = (
                                     SELECT MAX(q.rowid) FROM project_notes q
                                      WHERE q.object_id = o.object_id)
        WHERE (\(alternatives.joined(separator: " OR ")))
          -- 结算载荷/chat 索引这类 `{...}` JSON 文档只是包装，不是事实正文：
          -- 引用它们等于把题面回声当资料注入（L65 护栏 1）。
          AND ltrim(CAST(o.content AS TEXT)) NOT LIKE '{%'
        ORDER BY o.created_order;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (idx, value) in binds.enumerated() {
            try bind(stmt, Int32(idx + 1), value)
        }
        while try stepRowOrDone(stmt) {
            try checkInfoScanCancellation()
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            func optionalText(_ i: Int32) -> String? {
                guard sqlite3_column_type(stmt, i) != SQLITE_NULL,
                      let value = sqlite3_column_text(stmt, i)
                else { return nil }
                return String(cString: value)
            }
            try body(SearchableObjectRow(
                objectID: text(0), content: text(1),
                createdAt: text(2),
                noteID: optionalText(3), noteKind: optionalText(4),
                noteSuperseded: sqlite3_column_int(stmt, 5) != 0))
        }
    }

    /// When this round's question is already persisted as chat, its question_sha256
    /// in the turn ledger matches this round's. Returns those user message rowids so
    /// injection can drop the echo; rows without a ledger link fall back to a hash.
    func chatEchoMessageIDs(questionSHA256: String) throws -> Set<Int64> {
        let stmt = try prepare("""
        SELECT m.id
        FROM chat_messages m
        JOIN chat_turn_ledger l
          ON l.session_id = m.session_id AND l.request_id = m.request_id
        WHERE l.question_sha256 = ? AND m.role = 'user';
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, questionSHA256)
        var ids = Set<Int64>()
        while try stepRowOrDone(stmt) {
            ids.insert(sqlite3_column_int64(stmt, 0))
        }
        return ids
    }

    /// Body objects of persisted messages, across sessions. They are registered in
    /// the retrieval projection too, but must be excluded like chat rows inside
    /// `answerReuseExclusions`, or the same answer re-enters under an `object:` id.
    ///
    /// Deliberately **not filtered by session**: objects are content-addressed, so
    /// one body shares one id across sessions. A session-only filter would make a body
    /// already written elsewhere a candidate at first resolution, then exclude it once
    /// this session writes it, so one demand id's candidate set shrinks with history
    /// (`cachedResolution`'s per-item check 503s). Exclusion is a content property.
    func chatContentObjectIDs() throws -> Set<String> {
        let stmt = try prepare("""
        SELECT DISTINCT content_object_id FROM chat_messages
        WHERE content_object_id IS NOT NULL;
        """)
        defer { sqlite3_finalize(stmt) }
        var ids = Set<String>()
        while try stepRowOrDone(stmt) {
            if let raw = sqlite3_column_text(stmt, 0) {
                ids.insert(String(cString: raw))
            }
        }
        return ids
    }

    /// The settlement payload is a JSON wrapper `{"content": ...}`; the same fact body
    /// is content-addressed and has its own is_objects row. Registering it in the
    /// retrieval projection is what makes the fact itself directly searchable; the v58
    /// migration's trigger and backfill both follow this rule.
    @discardableResult
    public func registerSettlementFactBody(payloadObjectID: String) throws -> Bool {
        guard let payload = try objectRow(payloadObjectID),
              let object = try? JSONSerialization.jsonObject(with: payload.content)
                as? [String: Any],
              let content = object["content"] as? String,
              !content.isEmpty
        else { return false }
        let factObjectID = NativeSHA256.hexDigest(Data(content.utf8))
        guard try objectRow(factObjectID) != nil else { return false }
        try execBinding("""
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT rowid, object_id FROM is_objects WHERE object_id = ?;
        """) { stmt in
            try bind(stmt, 1, factObjectID)
        }
        return true
    }

    /// Backfills settlement payload fact bodies into the retrieval projection.
    /// Returns the count; registers only existing identical-byte objects, creates none.
    @discardableResult
    public func backfillSettlementFactBodies() throws -> Int {
        let stmt = try prepare("""
        SELECT payload_object_id FROM settlements
        WHERE payload_object_id IS NOT NULL
          AND ifnull(validation_status, '') <> 'IS_RETRIEVAL';
        """)
        var payloadIDs: [String] = []
        while try stepRowOrDone(stmt) {
            if let raw = sqlite3_column_text(stmt, 0) {
                payloadIDs.append(String(cString: raw))
            }
        }
        sqlite3_finalize(stmt)
        var count = 0
        for payloadID in payloadIDs {
            if try registerSettlementFactBody(payloadObjectID: payloadID) {
                count += 1
            }
        }
        return count
    }

    /// The same rows `chatIndexRows` selects, reduced to identity and digest.
    /// A demand fingerprint built from these is byte-identical to one built
    /// from the full rows — same WHERE, same ORDER BY, same digest column — so
    /// scoping still sees every committed line while the chat bytes stay in
    /// SQLite.
    func chatScopeRows(sessionIDs: [String]?) throws -> [ChatScopeRow] {
        var rows: [ChatScopeRow] = []
        try forEachChatScopeRow(sessionIDs: sessionIDs) { rows.append($0) }
        return rows
    }

    /// Visit every committed chat identity/digest pair in stable database order.
    /// The caller can fold this stream into a fingerprint without retaining the
    /// complete conversation scope in memory.
    func forEachChatScopeRow(
        sessionIDs: [String]?, _ body: (ChatScopeRow) throws -> Void
    ) throws {
        var sql = """
        SELECT c.session_id, c.id, c.content_sha256
        FROM chat_messages c
        WHERE c.turn_state='committed'
        """
        sql += sessionClause(sessionIDs)
        sql += " ORDER BY c.session_id COLLATE BINARY, c.id;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        while try stepRowOrDone(stmt) {
            try checkInfoScanCancellation()
            try body(ChatScopeRow(
                sessionID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
                messageID: sqlite3_column_int64(stmt, 1),
                contentSHA256: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""))
        }
    }

    /// The carrier object currently addressed by an index identity. Index-only
    /// file rows point here at their metadata record, not at file bytes.
    public func latestIndexObjectID(identity: String) throws -> String? {
        let stmt = try prepare("""
        SELECT record_object FROM is_index_entries
        WHERE srs_identity=? ORDER BY append_order DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, identity)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0)
        else { return nil }
        return String(cString: c)
    }
}
