import Foundation
import CSQLite

/// IS refinement — versioned, room-scoped knowledge reconstruction (v72).
///
/// A room is a content boundary, not a tag. Refinement reads the room's
/// current knowledge plus its unprocessed turns and produces a knowledge
/// graph: a room brief, process digests, typed claims (question/fact/
/// explanation/conclusion/condition), topics that only organise claims, and
/// typed relations. Every version is anchored to exact quoted spans of its
/// sources; a conclusion cannot float free of a grounded chain; and a later
/// refinement must dispose of every previous node (retain/update/merge/split/
/// retire) instead of deleting and rebuilding the room.
///
/// The model proposes; the guardrail resolves sources, verifies quotes and
/// graph integrity, and writes one transaction. No generation, model name or
/// run log is stored: only knowledge, its sources and its history.
extension ESISDatabase {

    // MARK: - Vocabulary

    /// Kinds a plan may propose. `room_brief` is written by the guardrail.
    /// `topic` is structural: it organises claims and is never itself a claim.
    public static let refinementNodeKinds: Set<String> = [
        "topic", "digest", "question", "fact", "explanation", "conclusion", "condition"
    ]

    /// Kinds that carry knowledge (not structure). Every one needs a grounded
    /// chain to real source records.
    public static let refinementKnowledgeKinds: Set<String> = [
        "digest", "question", "fact", "explanation", "conclusion", "condition"
    ]

    /// Claims that need at least one explicit basis relation to another node.
    public static let refinementReasoningKinds: Set<String> = [
        "explanation", "conclusion", "condition"
    ]

    /// Edge kinds a plan may propose. `part_of` is written from the node's
    /// `parent` and is not accepted from the plan.
    public static let refinementEdgeKinds: Set<String> = [
        "supports", "derived_from", "supersedes", "conflicts_with",
        "supplements", "same_topic", "qualifies"
    ]

    /// Basis relations: the only edges that propagate a recheck.
    public static let refinementBasisEdgeKinds: Set<String> = [
        "derived_from", "supports", "qualifies"
    ]

    /// Relations that assert something about knowledge and therefore need a
    /// verifiable quoted evidence span. `same_topic` is pure association.
    public static let refinementEvidenceEdgeKinds: Set<String> = [
        "derived_from", "supports", "qualifies", "supersedes",
        "conflicts_with", "supplements"
    ]

    /// Advisory defects: reported, never blocking a write / swap. G13 (a claim with no
    /// basis edge) is content-level advice — knowledge still lands; edges come next round.
    public static let refinementAdvisoryDefectCodes: Set<String> = ["G13"]

    // MARK: - Plan (the model's proposal)

    /// A source reference plus the exact text quoted from that source. The
    /// guardrail resolves the source and requires `quote` to be a substring of
    /// the resolved content; this is what makes "the model cited A" checkable.
    public struct RefinementAnchor: Equatable, Sendable {
        public let ref: String
        public let quote: String

        public init(ref: String, quote: String) {
            self.ref = ref
            self.quote = quote
        }
    }

    public struct RefinementNode: Equatable, Sendable {
        public let key: String
        public let kind: String
        public let title: String
        public let claim: String
        public let sources: [RefinementAnchor]
        public let keywords: [String]
        public let conflict: Bool
        /// Key or node id of a `topic` in this room; nil means directly under
        /// the room brief. Topics themselves always attach to the brief.
        public let parent: String?
        /// Existing node ids this new node replaces (merge/split/rename).
        public let replaces: [String]

        public init(
            key: String, kind: String, title: String, claim: String,
            sources: [RefinementAnchor] = [], keywords: [String] = [],
            conflict: Bool = false, parent: String? = nil,
            replaces: [String] = []
        ) {
            self.key = key
            self.kind = kind
            self.title = title
            self.claim = claim
            self.sources = sources
            self.keywords = keywords
            self.conflict = conflict
            self.parent = parent
            self.replaces = replaces
        }
    }

    /// `from` must be a node of this plan (a new or updated node). `to` may be
    /// another plan node or an existing active node that is not being retired.
    public struct RefinementEdge: Equatable, Sendable {
        public let from: String
        public let to: String
        public let kind: String
        public let evidence: [RefinementAnchor]

        public init(
            from: String, to: String, kind: String,
            evidence: [RefinementAnchor] = []
        ) {
            self.from = from
            self.to = to
            self.kind = kind
            self.evidence = evidence
        }
    }

    public struct RefinementPlan: Equatable, Sendable {
        public let roomID: String
        public let brief: String
        public let briefKeywords: [String]
        public let nodes: [RefinementNode]
        public let edges: [RefinementEdge]
        /// Existing active node ids kept unchanged by this refinement.
        public let retained: [String]
        /// Existing active node ids retired with no replacement.
        public let retired: [String]
        /// Turns judged not worth retaining as knowledge; kept in the archive
        /// and recorded as `not_retained` lineage.
        public let dropped: [String]
        /// Turns this plan is accountable for. `nil` means "the whole room"
        /// (a full-room refinement). A batch refinement names only the turns
        /// handed to the model; the rest stay in `note_inbox`.
        public let scopeTurns: [String]?
        /// Nodes a recompose pass is accountable for: every id named here
        /// must be rewritten in place, folded back as retained, replaced
        /// (merge / split) or retired. `nil` means an ordinary refinement,
        /// where omitting an old node means "leave it as it is".
        public let scopeNodes: [String]?

        public init(
            roomID: String, brief: String, briefKeywords: [String] = [],
            nodes: [RefinementNode], edges: [RefinementEdge] = [],
            retained: [String] = [], retired: [String] = [],
            dropped: [String] = [], scopeTurns: [String]? = nil,
            scopeNodes: [String]? = nil
        ) {
            self.roomID = roomID
            self.brief = brief
            self.briefKeywords = briefKeywords
            self.nodes = nodes
            self.edges = edges
            self.retained = retained
            self.retired = retired
            self.dropped = dropped
            self.scopeTurns = scopeTurns
            self.scopeNodes = scopeNodes
        }

        /// Same plan, accountable for a specific batch of turns.
        public func withScopeTurns(_ refs: [String]) -> RefinementPlan {
            RefinementPlan(
                roomID: roomID, brief: brief, briefKeywords: briefKeywords,
                nodes: nodes, edges: edges, retained: retained, retired: retired,
                dropped: dropped, scopeTurns: refs, scopeNodes: scopeNodes)
        }

        /// Same plan, accountable for one topic subtree (a recompose pass).
        public func withScopeNodes(_ ids: [String]) -> RefinementPlan {
            RefinementPlan(
                roomID: roomID, brief: brief, briefKeywords: briefKeywords,
                nodes: nodes, edges: edges, retained: retained, retired: retired,
                dropped: dropped, scopeTurns: scopeTurns, scopeNodes: ids)
        }
    }

    public struct RefinementDefect: Equatable, Sendable {
        public let code: String
        public let detail: String

        public init(code: String, detail: String) {
            self.code = code
            self.detail = detail
        }
    }

    public struct RefinementReport: Equatable, Sendable {
        public let roomID: String
        public let nodeCount: Int
        public let sourceCount: Int
        public let edgeCount: Int
        public let defects: [RefinementDefect]

        /// Blocking defects (everything except advisory codes).
        public var blockingDefects: [RefinementDefect] {
            defects.filter { !ESISDatabase.refinementAdvisoryDefectCodes.contains($0.code) }
        }

        /// Advisory defects: reported, not blocking.
        public var hints: [RefinementDefect] {
            defects.filter { ESISDatabase.refinementAdvisoryDefectCodes.contains($0.code) }
        }

        public var ok: Bool { blockingDefects.isEmpty }
    }

    public struct RefinementInboxTurn: Equatable, Sendable {
        public let sessionID: String
        public let turnIndex: Int
        public let spaceID: String
    }

    public struct RefinementRoomStatus: Equatable, Sendable {
        public let spaceID: String
        public let title: String
        public let turns: Int
        public let unrefined: Int
        public let lastTurnAt: Date?
        public let due: Bool
    }

    /// Read-only room-attribution audit: a routine check, not a gate. Reports
    /// turns that fall outside "one room per axis per turn" so they can be
    /// fixed with `reassignRefinementTurns` / `assignTurnSpaces`. Cross-room
    /// knowledge is never merged; only the boundary is corrected.
    public struct RefinementRoomAudit: Equatable, Sendable {
        /// A sample that can be read on its own: the ref alone would force a
        /// second lookup to learn what the turn is about.
        public struct Sample: Equatable, Sendable {
            public let ref: String
            public let preview: String
            public let recordedAt: String?
            public let axis: String?
            public let rooms: [String]

            public init(
                ref: String, preview: String, recordedAt: String?,
                axis: String? = nil, rooms: [String] = []
            ) {
                self.ref = ref
                self.preview = preview
                self.recordedAt = recordedAt
                self.axis = axis
                self.rooms = rooms
            }
        }
        public let turnsWithDigest: Int
        public let unassigned: Int
        public let unassignedSamples: [Sample]
        public let sameAxisConflicts: Int
        public let sameAxisConflictSamples: [Sample]
        public let overTwoRooms: Int
        public let orphanAssignments: Int
        public let roomsWithoutAxis: [String]
    }

    public struct RefinementRecheck: Equatable, Sendable {
        public let nodeID: String
        public let cause: String

        public init(nodeID: String, cause: String) {
            self.nodeID = nodeID
            self.cause = cause
        }
    }

    /// The input a model should read for a room: current knowledge slices
    /// (versioned nodes, exact sources, current edges) plus only the turns not
    /// yet accounted for. This is how re-refinement integrates prior knowledge
    /// with new information instead of re-reading every turn.
    public struct RefinementInput: Equatable, Sendable {
        public struct Source: Equatable, Sendable {
            public let kind: String
            public let ref: String
            public let quote: String?
            public let recordedAt: String?
        }
        public struct Node: Equatable, Sendable {
            public let nodeID: String
            public let revision: Int
            public let kind: String
            public let title: String
            public let body: String
            public let keywords: [String]
            public let conflict: Bool
            /// Current `part_of` parent (a topic node id), nil when attached
            /// directly to the room brief. Without this an update cannot tell
            /// where the node already belongs.
            public let parent: String?
            public let sources: [Source]
        }
        public struct Edge: Equatable, Sendable {
            public let fromNode: String
            public let toNode: String
            public let kind: String
            public let evidence: [RefinementAnchor]
        }
        public struct Turn: Equatable, Sendable {
            public let ref: String
            public let sessionID: String
            public let turnIndex: Int
            public let digest: String
            public let recordedAt: String?
            /// A bare "continue"-style question: the answer belongs to the turn it
            /// continues, so this turn may be dropped but never be a source.
            public let continuation: Bool

            public init(
                ref: String, sessionID: String, turnIndex: Int,
                digest: String, recordedAt: String?,
                continuation: Bool = false
            ) {
                self.ref = ref
                self.sessionID = sessionID
                self.turnIndex = turnIndex
                self.digest = digest
                self.recordedAt = recordedAt
                self.continuation = continuation
            }
        }

        public let roomID: String
        public let roomTitle: String
        public let brief: String
        public let briefKeywords: [String]
        public let nodes: [Node]
        public let edges: [Edge]
        public let newTurns: [Turn]
        /// Turn refs the next plan is asked to account for (a batch of
        /// `refine_inbox`); empty when the room has no pending turns.
        public let scopeTurns: [String]
    }

    /// One recompose unit: a topic subtree (a topic and its children, or the
    /// nodes hanging directly off the room brief when `topicID` is nil) with
    /// its edges and every source turn it anchors. Recompose reads the whole
    /// unit at once and asks for it to be rebuilt — split, merged, dropped —
    /// instead of patched node by node.
    public struct RefinementRecomposition: Equatable, Sendable {
        public struct TopicRef: Equatable, Sendable {
            public let nodeID: String
            public let title: String
        }

        public let roomID: String
        /// The topic that roots this unit; nil = nodes attached to the brief.
        public let topicID: String?
        public let topicTitle: String
        /// Every active node in the unit — all of them must be disposed by
        /// the plan (rewritten, folded back, replaced, or retired).
        public let scopeNodeIDs: [String]
        /// True when this pass covers a slice of a topic subtree rather than
        /// the whole subtree: the other children of the topic stay outside
        /// the scope (a large subtree is recomposed in several passes).
        public let isSlice: Bool
        public let input: RefinementInput
        /// Other topics of the room: boundary context only, never edited.
        public let otherTopics: [TopicRef]
    }

    // MARK: - Identity

    /// `space-room-shusuguan` → `shusuguan`: the room slug used in node ids.
    public static func refinementSlug(_ roomID: String) -> String {
        roomID.hasPrefix("space-room-")
            ? String(roomID.dropFirst("space-room-".count)) : roomID
    }

    /// Node identity is stable across refinements: one kind + key is one node.
    public static func refinementNodeID(roomID: String, kind: String, key: String) -> String {
        "kn:\(refinementSlug(roomID)):\(kind):\(key)"
    }

    public static func refinementBriefNodeID(roomID: String) -> String {
        "kn:\(refinementSlug(roomID)):room_brief"
    }

    public static func refinementVersionID(nodeID: String, revision: Int) -> String {
        "\(nodeID)@\(revision)"
    }

    public static func refinementNodeVersionRef(nodeID: String, revision: Int) -> String {
        "node:\(nodeID)@\(revision)"
    }

    /// `project_notes.kind` for a knowledge note. Every refined claim must be reachable
    /// on the "latest row per kind" lane (`projectNotesMatchingAny` keeps one row per
    /// kind), so the kind carries room and key: `<kind>:<slug>[:<key>]`.
    static func knowledgeNoteKind(nodeID: String, fallback: String) -> String {
        let parts = nodeID.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, parts[0] == "kn" else { return fallback }
        let slug = parts[1]
        if parts.count == 3 { return "\(parts[2]):\(slug)" }
        let key = parts.dropFirst(3).joined(separator: ":")
        return "\(parts[2]):\(slug):\(key)"
    }

    struct RefinementSpaceTurnRef {
        let room: String
        let session: String
        let turn: Int
    }

    static func parseRefinementSpaceTurn(_ ref: String) -> RefinementSpaceTurnRef? {
        guard ref.hasPrefix("space_turn:") else { return nil }
        let rest = String(ref.dropFirst("space_turn:".count))
        guard let colon = rest.firstIndex(of: ":"),
              let hash = rest.range(of: "#t", options: .backwards),
              let turn = Int(rest[hash.upperBound...]), turn > 0 else { return nil }
        let room = String(rest[rest.startIndex..<colon])
        let session = String(rest[rest.index(after: colon)..<hash.lowerBound])
        guard !room.isEmpty, !session.isEmpty else { return nil }
        return RefinementSpaceTurnRef(room: room, session: session, turn: turn)
    }

    // MARK: - Source resolution

    struct RefinementSource {
        let kind: String
        let ref: String
        let content: String
        let recordedAt: String?
        let turnKey: String?
        let nodeRoomID: String?
        let nodeID: String?
        let versionID: String?
        /// The text a change is measured against (`source_sha256`). A turn's
        /// `content` may carry the digests of the "continue" turns that follow
        /// it; its own digest is what identifies the source, so a later
        /// "continue" appended to the session must not look like the source of
        /// every claim anchored on that turn changed.
        var shaBasis: String? = nil
    }

    private func refinementDigestExists(sessionID: String, turn: Int) throws -> Bool {
        let stmt = try prepare(
            "SELECT 1 FROM turn_digests WHERE session_id=? AND turn_index=? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turn))
        return try stepRowOrDone(stmt)
    }

    /// Resolve `node:<id>@<rev>` (or `node:<id>`, the current active version).
    private func resolveRefinementNodeRef(_ raw: String) throws -> RefinementSource? {
        let body = String(raw.dropFirst("node:".count))
        guard !body.isEmpty else { return nil }
        var nodeID = body
        var requestedRevision: Int?
        if let at = body.lastIndex(of: "@") {
            let suffix = String(body[body.index(after: at)...])
            if let rev = Int(suffix), rev > 0 {
                nodeID = String(body[body.startIndex..<at])
                requestedRevision = rev
            }
        }
        guard !nodeID.isEmpty else { return nil }
        let sql: String
        if requestedRevision != nil {
            sql = """
            SELECT r.note_id, r.revision, r.title, p.claim, r.created_at,
                   r.room_id
              FROM note_revisions r
              JOIN project_notes p ON p.note_id = r.note_id
             WHERE r.node_id = ? AND r.revision = ? LIMIT 1;
            """
        } else {
            sql = """
            SELECT r.note_id, r.revision, r.title, p.claim, r.created_at,
                   r.room_id
              FROM note_revisions r
              JOIN project_notes p ON p.note_id = r.note_id
             WHERE r.node_id = ?
               AND r.revision = (SELECT MAX(q.revision) FROM note_revisions q
                                  WHERE q.node_id = r.node_id)
               AND r.status = 'active' LIMIT 1;
            """
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, nodeID)
        if let rev = requestedRevision { try bind(stmt, 2, Int64(rev)) }
        guard try stepRowOrDone(stmt) else { return nil }
        let versionID = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        let revision = Int(sqlite3_column_int64(stmt, 1))
        let title = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
        let bodyText = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
        let recorded = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
        let roomID = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
        return RefinementSource(
            kind: "node", ref: Self.refinementNodeVersionRef(nodeID: nodeID, revision: revision),
            content: title + "\n" + bodyText, recordedAt: recorded,
            turnKey: nil, nodeRoomID: roomID, nodeID: nodeID, versionID: versionID)
    }

    /// Resolve one source ref to its current content and recorded time.
    private func resolveRefinementSource(_ rawRef: String) throws -> RefinementSource? {
        let text = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("node:") { return try resolveRefinementNodeRef(text) }

        if text.hasPrefix("settlement:") {
            let id = String(text.dropFirst("settlement:".count))
            guard !id.isEmpty else { return nil }
            let stmt = try prepare("""
            SELECT s.settled_at,
                   COALESCE(
                     (SELECT summary FROM settlement_summaries ss WHERE ss.settlement_id = s.settlement_id),
                     (SELECT CAST(o.content AS TEXT) FROM is_objects o WHERE o.object_id = s.payload_object_id),
                     CAST(s.payload AS TEXT),
                     '')
              FROM settlements s WHERE s.settlement_id=? LIMIT 1;
            """)
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, id)
            guard try stepRowOrDone(stmt) else { return nil }
            let recorded = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
            let content = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            return RefinementSource(
                kind: "settlement", ref: "settlement:\(id)", content: content,
                recordedAt: recorded, turnKey: nil, nodeRoomID: nil,
                nodeID: nil, versionID: nil)
        }
        if text.hasPrefix("note:") {
            let id = String(text.dropFirst("note:".count))
            guard !id.isEmpty else { return nil }
            let stmt = try prepare(
                "SELECT claim, recorded_at FROM project_notes WHERE note_id=? LIMIT 1;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, id)
            guard try stepRowOrDone(stmt) else { return nil }
            let content = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let recorded = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            return RefinementSource(
                kind: "note", ref: "note:\(id)", content: content,
                recordedAt: recorded, turnKey: nil, nodeRoomID: nil,
                nodeID: nil, versionID: nil)
        }
        if text.hasPrefix("object:") {
            let id = String(text.dropFirst("object:".count))
            guard !id.isEmpty else { return nil }
            let stmt = try prepare(
                "SELECT CAST(content AS TEXT), created_at FROM is_objects WHERE object_id=? LIMIT 1;")
            defer { sqlite3_finalize(stmt) }
            try bind(stmt, 1, id)
            guard try stepRowOrDone(stmt) else { return nil }
            let content = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let recorded = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            return RefinementSource(
                kind: "object", ref: "object:\(id)", content: content,
                recordedAt: recorded, turnKey: nil, nodeRoomID: nil,
                nodeID: nil, versionID: nil)
        }

        // Turn source: `session:<id>#t<n>` or an unambiguous `<id-prefix>#t<n>`.
        var turnText = text
        if turnText.hasPrefix("session:") {
            turnText.removeFirst("session:".count)
        }
        guard let hash = turnText.lastIndex(of: "#") else { return nil }
        let prefix = String(turnText[turnText.startIndex..<hash])
        let turnPart = String(turnText[turnText.index(after: hash)...])
        guard !prefix.isEmpty, turnPart.hasPrefix("t"),
              let turn = Int(turnPart.dropFirst()), turn > 0 else { return nil }

        var sessionID = prefix
        if try !refinementDigestExists(sessionID: sessionID, turn: turn) {
            let match = try prepare("""
            SELECT DISTINCT session_id FROM turn_digests
             WHERE substr(session_id, 1, length(?)) = ?;
            """)
            defer { sqlite3_finalize(match) }
            try bind(match, 1, prefix)
            try bind(match, 2, prefix)
            var matches: [String] = []
            while try stepRowOrDone(match) {
                if let c = sqlite3_column_text(match, 0) { matches.append(String(cString: c)) }
            }
            guard matches.count == 1 else { return nil }
            sessionID = matches[0]
        }

        let stmt = try prepare(
            "SELECT digest, created_at FROM turn_digests WHERE session_id=? AND turn_index=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turn))
        guard try stepRowOrDone(stmt) else { return nil }
        let digest = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
        let recorded = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
        let canonical = "session:\(sessionID)#t\(turn)"
        // A human "continue" is not a turn of its own: the answer after it belongs
        // to the turn it continues. Its digest rides along in this turn's source
        // text (a "continue" turn is never an anchor — G21), so merging loses
        // nothing. The fingerprint stays the turn's own digest.
        let tail = try refinementContinuationTail(sessionID: sessionID, after: turn)
        return RefinementSource(
            kind: "turn", ref: canonical, content: tail.isEmpty ? digest : digest + "\n" + tail,
            recordedAt: recorded, turnKey: canonical, nodeRoomID: nil,
            nodeID: nil, versionID: nil, shaBasis: digest)
    }

    /// Digests of the "continue" turns that immediately follow `turn` in the
    /// same session, joined on their own lines; empty when none.
    private func refinementContinuationTail(sessionID: String, after turn: Int) throws -> String {
        var parts: [String] = []
        var next = turn + 1
        while true {
            guard let digest = try refinementTurnDigest(sessionID: sessionID, turn: next),
                  try refinementTurnIsContinuation("session:\(sessionID)#t\(next)") else { break }
            parts.append(digest)
            next += 1
        }
        return parts.joined(separator: "\n")
    }

    private func refinementTurnDigest(sessionID: String, turn: Int) throws -> String? {
        let stmt = try prepare(
            "SELECT digest FROM turn_digests WHERE session_id=? AND turn_index=? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sessionID)
        try bind(stmt, 2, Int64(turn))
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// The fingerprint a source is tracked by: its `shaBasis` when set (a
    /// turn's own digest), otherwise its whole content.
    private func refinementSourceFingerprint(_ src: RefinementSource) -> String {
        sha256Hex(src.shaBasis ?? src.content)
    }

    private func refinementRoomTurns(_ roomID: String) throws -> [RefinementSource] {
        let stmt = try prepare("""
        SELECT st.session_id, st.turn_index, td.digest, td.created_at
          FROM space_turns st
          LEFT JOIN turn_digests td
                 ON td.session_id = st.session_id AND td.turn_index = st.turn_index
         WHERE st.space_id = ?
         ORDER BY st.session_id, st.turn_index;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, roomID)
        var out: [RefinementSource] = []
        while try stepRowOrDone(stmt) {
            let sid = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let turn = Int(sqlite3_column_int64(stmt, 1))
            let digest = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let rec = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            let canonical = "session:\(sid)#t\(turn)"
            out.append(RefinementSource(
                kind: "turn", ref: canonical, content: digest,
                recordedAt: rec, turnKey: canonical, nodeRoomID: nil,
                nodeID: nil, versionID: nil))
        }
        return out
    }

    enum RefinementAnchorFailure {
        case unresolved, outsideRoom, emptyQuote, quoteMismatch, continuationTurn

        var code: String {
            switch self {
            case .unresolved: return "G1"
            case .outsideRoom: return "G2"
            case .emptyQuote, .quoteMismatch: return "G4"
            case .continuationTurn: return "G21"
            }
        }
    }

    /// A human "continue" is not a question: the answer after it belongs to
    /// the turn it continues. Such a turn may be dropped, but it must not
    /// become a source/dependency of a claim.
    ///
    /// Only a bare carry-on counts: a question with an instruction
    /// ("continue, change X to Y") is an ordinary turn and stays a usable source.
    static let refinementContinuationQuestions: [String] = [
        "继续", "继续吧", "继续啊", "继续呀", "继续下去", "继续做", "继续跑",
        "继续处理", "继续执行", "继续推进", "继续开始", "请继续", "请继续吧",
        "接着", "接着吧", "接着说", "接着来", "往下", "往下说",
        "continue", "go on", "keep going", "carry on", "resume", "go ahead",
    ]

    static func refinementIsContinuationQuestion(_ text: String) -> Bool {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while let last = t.last, "。.!！?？~～ ".contains(last) { t.removeLast() }
        guard !t.isEmpty else { return false }
        return refinementContinuationQuestions.contains(t)
    }

    /// Where a "continue" turn's content went: its digest is merged into the
    /// turn it continues, so the text is quoted through that turn's ref.
    static func refinementContinuationMergeNote(_ ref: String) -> String {
        guard let (session, turn) = refinementTurnIdentity(ref), turn > 1 else { return "" }
        return "（它的 digest 已并入上一轮 session:\(session)#t\(turn - 1) 的原文，可从那里引）"
    }

    /// The same questions as `chat_turn_ledger.question_sha256` stores them,
    /// so a turn whose question message row is gone is still recognisable.
    private static let refinementContinuationQuestionHashes: Set<String> = {
        var out = Set<String>()
        for base in refinementContinuationQuestions {
            for text in [base, base.capitalized] {
                for suffix in ["", "。", "！", "!", ".", "~", "～", "…", " "] {
                    out.insert(NativeSHA256.hexDigest(Data((text + suffix).utf8)))
                }
            }
        }
        return out
    }()

    /// The user question recorded for a turn (`session:<id>#t<n>`).
    private func refinementTurnQuestion(turnKey: String) throws -> String? {
        guard let (session, turn) = Self.refinementTurnIdentity(turnKey) else { return nil }
        let stmt = try prepare("""
        SELECT coalesce(nullif(m.content, ''), o.content)
          FROM turn_digests td
          LEFT JOIN chat_messages m ON m.id = td.question_message_id
          LEFT JOIN is_objects o ON o.object_id = m.content_object_id
         WHERE td.session_id = ? AND td.turn_index = ? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, session)
        try bind(stmt, 2, Int64(turn))
        guard try stepRowOrDone(stmt), sqlite3_column_type(stmt, 0) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// `chat_turn_ledger.question_sha256` for a turn, when the ledger kept one.
    private func refinementTurnQuestionHash(turnKey: String) throws -> String? {
        guard let (session, turn) = Self.refinementTurnIdentity(turnKey) else { return nil }
        let stmt = try prepare("""
        SELECT question_sha256 FROM chat_turn_ledger
         WHERE session_id = ? AND turn_index = ? LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, session)
        try bind(stmt, 2, Int64(turn))
        guard try stepRowOrDone(stmt), sqlite3_column_type(stmt, 0) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private func refinementTurnIsContinuation(_ turnKey: String?) throws -> Bool {
        guard let turnKey else { return false }
        if let question = try refinementTurnQuestion(turnKey: turnKey) {
            return Self.refinementIsContinuationQuestion(question)
        }
        guard let hash = try refinementTurnQuestionHash(turnKey: turnKey) else { return false }
        return Self.refinementContinuationQuestionHashes.contains(hash)
    }

    /// For a rejected quote, the closest verbatim span in the source. A model
    /// that paraphrased a digest should be told what to quote instead of
    /// re-reading the source turn by turn.
    static func refinementNearestSpan(
        _ quote: String, in content: String, limit: Int = 120
    ) -> String? {
        let q = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 4, !content.isEmpty else { return nil }
        let qTokens = refinementTokens(q)
        guard !qTokens.isEmpty else { return nil }
        let chars = Array(content)
        let win = min(max(q.count, 8), min(chars.count, limit))
        guard chars.count >= win, win > 0 else { return nil }
        var best = 0.0
        var bestStart = 0
        let step = max(1, win / 4)
        var i = 0
        while i + win <= chars.count {
            let window = String(chars[i..<(i + win)])
            let score = Double(qTokens.intersection(refinementTokens(window)).count)
                / Double(qTokens.count)
            if score > best {
                best = score
                bestStart = i
            }
            i += step
        }
        guard best >= 0.3 else { return nil }
        return String(chars[bestStart..<(bestStart + win)])
    }

    private static func refinementQuoteOverlap(_ quote: String, _ content: String) -> Double {
        let q = ESISDatabase.refinementTokens(quote)
        guard !q.isEmpty else { return 0 }
        let c = ESISDatabase.refinementTokens(content)
        return Double(q.intersection(c).count) / Double(q.count)
    }

    /// A defect detail has to be readable on its own: a bare `session:…#tN` is
    /// a pointer, so pair it with what the source or the quote actually says.
    static func refinementClipped(_ text: String, limit: Int = 48) -> String {
        let flat = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if flat.count <= limit { return flat }
        return String(flat.prefix(limit)) + "…"
    }

    private func refinementRefWithPreview(_ ref: String) -> String {
        guard let src = try? resolveRefinementSource(ref) else { return ref }
        let clip = Self.refinementClipped(src.content)
        return clip.isEmpty ? ref : "\(ref) · \(clip)"
    }

    /// Resolve an anchor and require its quote to occur verbatim in the source.
    /// A model sometimes paraphrases a turn digest while still naming the exact
    /// ref. If the paraphrase clearly overlaps the digest, re-anchor it to the
    /// whole digest (a verbatim source span) instead of rejecting the plan.
    private func resolveRefinementAnchor(
        _ anchor: RefinementAnchor, roomID: String, roomKeys: Set<String>
    ) throws -> (RefinementSource?, String?, RefinementAnchorFailure?) {
        guard let src = try resolveRefinementSource(anchor.ref) else {
            return (nil, nil, .unresolved)
        }
        if src.kind == "turn" {
            guard let tk = src.turnKey, roomKeys.contains(tk) else {
                return (nil, nil, .outsideRoom)
            }
        }
        if src.kind == "node" {
            guard src.nodeRoomID == roomID else { return (nil, nil, .outsideRoom) }
        }
        let quote = anchor.quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return (src, nil, .emptyQuote) }
        if src.kind == "turn", try refinementTurnIsContinuation(src.turnKey) {
            return (src, nil, .continuationTurn)
        }
        if src.content.contains(quote) { return (src, quote, nil) }
        if src.kind == "turn", quote.count >= 6,
           Self.refinementQuoteOverlap(quote, src.content) >= 0.35 {
            return (src, src.content, nil)
        }
        return (src, nil, .quoteMismatch)
    }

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

    private func refinementCurrentNodes(roomID: String?) throws -> [StoredRefinementNode] {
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

    private func refinementNodeStatus(_ nodeID: String) throws -> String? {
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

    private func refinementSources(versionID: String) throws -> [StoredRefinementSource] {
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

    private func refinementCurrentEdges(roomID: String) throws -> [StoredRefinementEdge] {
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

    private func refinementNotRetainedTurnRefs() throws -> Set<String> {
        let stmt = try prepare(
            "SELECT old_ref FROM note_lineage WHERE kind='not_retained';")
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while try stepRowOrDone(stmt) {
            if let c = sqlite3_column_text(stmt, 0) { out.insert(String(cString: c)) }
        }
        return out
    }

    private func sha256Hex(_ text: String) -> String {
        NativeSHA256.hexDigest(Data(text.utf8))
    }

    // MARK: - Apply

    /// Validate a model proposal and append its knowledge versions in one
    /// `BEGIN IMMEDIATE` transaction. Any defect returns before the first write.
    ///
    /// Guardrail codes:
    ///  G1 source/evidence does not resolve
    ///  G2 room/domain/schema/coverage failure
    ///  G4 quote mismatch or missing/unanchored evidence
    ///  G5 conflict flag without a conflicts_with edge
    ///  G7 bad edge endpoint/kind or self edge
    ///  G8 lineage target malformed/missing
            ///  G11 invalid disposition conflict (omitted nodes stay retained)
    ///  G12 ungrounded knowledge node / digest without source
    ///  G13 reasoning claim without a basis relation
    ///  G15 retained node still depends on a retired/replaced node
    @discardableResult
    public func applyRefinement(
        _ plan: RefinementPlan, now: Date = Date()
    ) throws -> RefinementReport {
        try ensureRoomSchema()
        return try transactionResult { () -> RefinementReport in
            var defects: [RefinementDefect] = []
            guard let room = try resolveSpace(plan.roomID) else {
                return RefinementReport(
                    roomID: plan.roomID, nodeCount: 0, sourceCount: 0, edgeCount: 0,
                    defects: [RefinementDefect(code: "G2", detail: "room not found: \(plan.roomID)")])
            }
            let roomID = room.spaceID
            let roomTurns = try refinementRoomTurns(roomID)
            let roomKeys = Set(roomTurns.compactMap(\.turnKey))
            if roomTurns.isEmpty {
                defects.append(RefinementDefect(code: "G2", detail: "room has no turns: \(roomID)"))
            }
            if plan.brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                defects.append(RefinementDefect(code: "G2", detail: "brief is empty"))
            }
            let briefKeywords = Self.normalizedRefinementKeywords(plan.briefKeywords)
            if briefKeywords.isEmpty {
                defects.append(RefinementDefect(code: "G2", detail: "brief has no keywords"))
            }

            let active = try refinementCurrentNodes(roomID: roomID)
            let activeByID = Dictionary(uniqueKeysWithValues: active.map { ($0.nodeID, $0) })
            let existingBrief = active.first { $0.kind == "room_brief" }
            let existingContent = active.filter { $0.kind != "room_brief" }
            let existingContentIDs = Set(existingContent.map(\.nodeID))
            let currentEdges = try refinementCurrentEdges(roomID: roomID)
            var currentSources: [String: [StoredRefinementSource]] = [:]
            for node in active {
                currentSources[node.nodeID] = try refinementSources(versionID: node.versionID)
            }
            let oldDropped = try refinementNotRetainedTurnRefs()

            // Prepare nodes: identity, sources, quotes, updates.
            struct PreparedNode {
                let key: String
                let kind: String
                let nodeID: String
                let versionID: String
                let revision: Int
                let title: String
                let body: String
                let keywords: [String]
                let conflict: Bool
                let anchors: [(source: RefinementSource, quote: String)]
                let parentRef: String?
                let replaces: [String]
                let isUpdate: Bool
                let oldRevision: Int?
            }

            // An empty plan is only valid when it explicitly drops every turn
            // it was given (a batch of chatter changes no knowledge).
            if plan.nodes.isEmpty && plan.dropped.isEmpty {
                defects.append(RefinementDefect(code: "G2", detail: "no nodes"))
            }

            // How many new nodes claim each old node. A split (two or more
            // heirs) must give each heir its own sources; the source
            // auto-inheritance below is for the single-heir case (merge,
            // replace, rewrite) only — otherwise every piece of a split would
            // inherit the old node's whole source list.
            var heirCount: [String: Int] = [:]
            for node in plan.nodes {
                for r in Set(node.replaces) { heirCount[r, default: 0] += 1 }
            }

            var seenKeys = Set<String>()
            var seenNodeIDs = Set<String>()
            var prepared: [PreparedNode] = []
            var planKeyToNode: [String: Int] = [:]
            var preparedByID: [String: PreparedNode] = [:]
            var preparedKeyRaw: [String: RefinementNode] = [:]
            var updatedIDs = Set<String>()
            var replacedIDs = Set<String>()
            var allAnchorsByNode: [String: Set<String>] = [:]

            for (index, node) in plan.nodes.enumerated() {
                let key = node.key.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = "node[\(index)] \(key.isEmpty ? "(no key)" : key)"
                // A key is a slug inside `kn:<room>:<kind>:<key>`; a model that
                // echoes a whole node id back as a key would nest ids forever.
                if key.isEmpty || key.contains(where: { $0.isWhitespace || $0 == "@" || $0 == ":" })
                    || key.hasPrefix("kn:") || key.hasPrefix("node:") {
                    defects.append(RefinementDefect(
                        code: "G2",
                        detail: "\(label): key must be a bare slug without whitespace, @ or : (not a node id)"))
                    continue
                }
                if !seenKeys.insert(key).inserted {
                    defects.append(RefinementDefect(code: "G2", detail: "\(label): duplicate key"))
                    continue
                }
                if !Self.refinementNodeKinds.contains(node.kind) {
                    defects.append(RefinementDefect(
                        code: "G2", detail: "\(label): unknown kind '\(node.kind)'"))
                    continue
                }
                let isTopic = node.kind == "topic"
                if node.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    defects.append(RefinementDefect(code: "G2", detail: "\(label): empty title"))
                }
                if !isTopic && node.claim.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    defects.append(RefinementDefect(code: "G2", detail: "\(label): empty claim"))
                }
                let keywords = Self.normalizedRefinementKeywords(node.keywords)
                if keywords.isEmpty {
                    defects.append(RefinementDefect(code: "G2", detail: "\(label): no keywords"))
                }

                let nodeID = Self.refinementNodeID(roomID: roomID, kind: node.kind, key: key)
                if !seenNodeIDs.insert(nodeID).inserted {
                    defects.append(RefinementDefect(
                        code: "G2", detail: "\(label): duplicate node id \(nodeID)"))
                    continue
                }
                let existing = activeByID[nodeID]
                if existing == nil, let status = try refinementNodeStatus(nodeID) {
                    defects.append(RefinementDefect(
                        code: "G11", detail: "\(label): node id exists in status \(status) — a retired id cannot be reused; pick a fresh key for the new node"))
                    continue
                }
                if existing != nil, !node.replaces.isEmpty {
                    defects.append(RefinementDefect(
                        code: "G11", detail: "\(label): an updated node cannot also replace other nodes; merge into a new node"))
                    continue
                }

                // One version carries one quote per source ref (the sources
                // table is keyed by (version, kind, ref)). A node that merges
                // several old nodes can name the same ref twice with two
                // different quotes; instead of silently keeping the first and
                // dropping the other, carry a quote that contains both — the
                // longer one when it covers, otherwise the whole source text.
                var anchorByRef: [String: (RefinementSource, String)] = [:]
                var anchorOrder: [String] = []
                for anchor in node.sources {
                    let (src, resolvedQuote, failure) = try resolveRefinementAnchor(
                        anchor, roomID: roomID, roomKeys: roomKeys)
                    if let failure {
                        let code = failure.code
                        var detail: String
                        switch failure {
                        case .unresolved: detail = "\(label): unresolved source \(anchor.ref)"
                        case .outsideRoom: detail = "\(label): source outside room \(anchor.ref)"
                        case .emptyQuote: detail = "\(label): empty quote for \(anchor.ref)"
                        case .quoteMismatch:
                            detail = "\(label): quote not found in \(anchor.ref)"
                                + " · quote=\"\(Self.refinementClipped(anchor.quote))\""
                                + " · source=\"\(Self.refinementClipped(src?.content ?? ""))\""
                            if let near = Self.refinementNearestSpan(
                                anchor.quote, in: src?.content ?? "") {
                                detail += " · nearest=\"\(near)\""
                            }
                        case .continuationTurn:
                            detail = "\(label): \(anchor.ref) 是人机交互「继续」轮"
                                + "——继续轮不得作为来源/依赖；请把它放进 dropped"
                                + Self.refinementContinuationMergeNote(anchor.ref)
                        }
                        defects.append(RefinementDefect(code: code, detail: detail))
                        continue
                    }
                    guard let src, let resolvedQuote else { continue }
                    if let kept = anchorByRef[src.ref] {
                        let oldQuote = kept.1
                        if oldQuote == resolvedQuote || oldQuote.contains(resolvedQuote) {
                            continue
                        }
                        if resolvedQuote.contains(oldQuote) {
                            anchorByRef[src.ref] = (src, resolvedQuote)
                        } else {
                            anchorByRef[src.ref] = (src, src.content)
                        }
                    } else {
                        anchorByRef[src.ref] = (src, resolvedQuote)
                        anchorOrder.append(src.ref)
                    }
                }
                // Merging a node moves its claim into the new node, so its
                // evidence follows: every source quoted by a replaced node is
                // inherited here (same ref, the old quote when it still
                // matches the source text, otherwise the whole source text).
                // The model does not have to copy dozens of refs/quotes; if it
                // already named the same ref, keep whichever quote covers the
                // other (or the whole source text when neither does).
                for old in node.replaces where (heirCount[old] ?? 0) <= 1 {
                    guard let oldNode = activeByID[old] else { continue }
                    _ = oldNode
                    for s in currentSources[old] ?? [] {
                        guard let src = try resolveRefinementSource(s.ref) else { continue }
                        // A "continue" turn is not a source: an old anchor on one
                        // is not inherited into the rewritten node.
                        if src.kind == "turn", try refinementTurnIsContinuation(src.turnKey) {
                            continue
                        }
                        let oldQuote = s.quote ?? ""
                        let inherited = !oldQuote.isEmpty && src.content.contains(oldQuote)
                            ? oldQuote : src.content
                        if let kept = anchorByRef[s.ref] {
                            if kept.1.contains(inherited) { continue }
                            if inherited.contains(kept.1) {
                                anchorByRef[s.ref] = (kept.0, inherited)
                            } else {
                                anchorByRef[s.ref] = (kept.0, src.content)
                            }
                        } else {
                            anchorByRef[s.ref] = (src, inherited)
                            anchorOrder.append(s.ref)
                        }
                    }
                }

                let anchors: [(RefinementSource, String)] = anchorOrder.compactMap { anchorByRef[$0] }
                let anchorRefs = Set(anchorOrder)

                let revision = (existing?.revision ?? 0) + 1
                let versionID = Self.refinementVersionID(nodeID: nodeID, revision: revision)
                let preparedNode = PreparedNode(
                    key: key, kind: node.kind, nodeID: nodeID, versionID: versionID,
                    revision: revision, title: node.title, body: node.claim,
                    keywords: keywords, conflict: node.conflict,
                    anchors: anchors, parentRef: node.parent, replaces: node.replaces,
                    isUpdate: existing != nil, oldRevision: existing?.revision)
                prepared.append(preparedNode)
                planKeyToNode[key] = prepared.count - 1
                preparedByID[nodeID] = preparedNode
                preparedKeyRaw[key] = node
                allAnchorsByNode[nodeID] = anchorRefs
                if existing != nil { updatedIDs.insert(nodeID) }
                for r in node.replaces { replacedIDs.insert(r) }
            }

            // Dispositions of prior nodes (validated further down, once a
            // re-declaration identical to the current version has been folded
            // back into `retained`).
            var retainedSet = Set(plan.retained.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            var retiredSet = Set(plan.retired.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            let briefID = Self.refinementBriefNodeID(roomID: roomID)

            // Brief identity: never delete; create/update a version only.
            var briefNeedsWrite = false
            var briefRevision = existingBrief?.revision ?? 0
            if existingBrief == nil {
                if let status = try refinementNodeStatus(briefID) {
                    defects.append(RefinementDefect(
                        code: "G11", detail: "room brief node exists in status \(status)"))
                }
                briefNeedsWrite = true
                briefRevision = 1
            } else if existingBrief?.body != plan.brief
                        || existingBrief?.keywords != briefKeywords
                        || existingBrief?.title != room.title {
                briefNeedsWrite = true
                briefRevision = (existingBrief?.revision ?? 0) + 1
            }

            // Resolve parents and check topic structure.
            let retiredOrReplaced = replacedIDs.union(retiredSet)
            var currentParent: [String: String] = [:]
            for edge in currentEdges where edge.kind == "part_of" {
                currentParent[edge.fromNode] = edge.toNode
            }
            var parentIDByNode: [String: String] = [:]
            for p in prepared {
                if p.kind == "topic" {
                    if p.parentRef != nil {
                        defects.append(RefinementDefect(
                            code: "G2", detail: "topic \(p.key) cannot have a parent; topics attach to the brief"))
                    }
                    parentIDByNode[p.nodeID] = briefID
                    continue
                }
                guard let rawParent = p.parentRef, !rawParent.isEmpty else {
                    // Omitting parent keeps an updated node where it already
                    // is; only a new node defaults to the room brief. Moving
                    // an existing node to the brief must say so explicitly.
                    if let existingParent = currentParent[p.nodeID],
                       activeByID[existingParent]?.kind == "topic",
                       !retiredOrReplaced.contains(existingParent) {
                        parentIDByNode[p.nodeID] = existingParent
                    } else {
                        parentIDByNode[p.nodeID] = briefID
                    }
                    continue
                }
                if rawParent == "room_brief" || rawParent == briefID {
                    parentIDByNode[p.nodeID] = briefID
                } else if let idx = planKeyToNode[rawParent] {
                    let candidate = prepared[idx]
                    if candidate.kind == "topic" {
                        parentIDByNode[p.nodeID] = candidate.nodeID
                    } else {
                        defects.append(RefinementDefect(
                            code: "G2", detail: "node \(p.key): parent \(rawParent) is not a topic"))
                    }
                } else if let existing = activeByID[rawParent], existing.kind == "topic",
                          !retiredOrReplaced.contains(rawParent) {
                    parentIDByNode[p.nodeID] = rawParent
                } else if let candidate = preparedByID[rawParent], candidate.kind == "topic" {
                    parentIDByNode[p.nodeID] = candidate.nodeID
                } else if let existing = activeByID[
                              Self.refinementNodeID(roomID: roomID, kind: "topic", key: rawParent)],
                          existing.kind == "topic",
                          !retiredOrReplaced.contains(existing.nodeID) {
                    // A retained topic may be named by its bare key (`input`),
                    // not only by its full node id.
                    parentIDByNode[p.nodeID] = existing.nodeID
                } else {
                    defects.append(RefinementDefect(
                        code: "G2", detail: "node \(p.key): parent \(rawParent) is not an active topic in this room"))
                }
            }

            // `part_of` is structural and normally auto-written from `parent`.
            // A plan may still restate it (same target) or use it to declare a
            // parent the node left unset; a conflicting declaration is a defect.
            var partOfTargets: [String: String] = [:]
            for edge in plan.edges where edge.kind == "part_of" {
                let fromRaw = edge.from.trimmingCharacters(in: .whitespacesAndNewlines)
                let toRaw = edge.to.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let fromID = planKeyToNode[fromRaw].map({ prepared[$0].nodeID })
                        ?? (preparedByID[fromRaw] != nil ? fromRaw : nil) else {
                    defects.append(RefinementDefect(
                        code: "G7",
                        detail: "part_of \(fromRaw) -> \(toRaw): from is not a new/updated node of this plan"))
                    continue
                }
                var target: String?
                if let idx = planKeyToNode[toRaw], prepared[idx].kind == "topic" {
                    target = prepared[idx].nodeID
                } else if toRaw == "room_brief" || toRaw == briefID {
                    target = briefID
                } else if let candidate = preparedByID[toRaw], candidate.kind == "topic" {
                    target = candidate.nodeID
                } else if let existing = activeByID[toRaw], existing.kind == "topic",
                          !retiredOrReplaced.contains(toRaw) {
                    target = toRaw
                } else if let existing = activeByID[
                            Self.refinementNodeID(roomID: roomID, kind: "topic", key: toRaw)],
                          existing.kind == "topic",
                          !retiredOrReplaced.contains(existing.nodeID) {
                    target = existing.nodeID
                }
                guard let targetID = target else {
                    defects.append(RefinementDefect(
                        code: "G7",
                        detail: "part_of \(fromRaw) -> \(toRaw): to is not a topic or the room brief"))
                    continue
                }
                if let previous = partOfTargets[fromID], previous != targetID {
                    defects.append(RefinementDefect(
                        code: "G7", detail: "part_of \(fromRaw): conflicting targets"))
                    continue
                }
                partOfTargets[fromID] = targetID
            }
            for (nodeID, targetID) in partOfTargets {
                guard let current = parentIDByNode[nodeID] else { continue }
                if current == targetID { continue }
                let declared = preparedByID[nodeID]?.parentRef?.trimmingCharacters(
                    in: .whitespacesAndNewlines) ?? ""
                if declared.isEmpty, preparedByID[nodeID]?.kind != "topic" {
                    parentIDByNode[nodeID] = targetID
                } else {
                    defects.append(RefinementDefect(
                        code: "G7",
                        detail: "part_of \(nodeID) -> \(targetID) conflicts with the node's parent"))
                }
            }

            // A re-declaration that reproduces the current version exactly is
            // not a change: fold it back into `retained` so a repeated pass
            // cannot churn identical revisions (same title, claim, keywords,
            // conflict flag, quoted sources and parent).
            func anchorSet(_ pairs: [(kind: String, ref: String, quote: String)]) -> Set<String> {
                Set(pairs.map { "\($0.kind)\u{1f}\(($0.ref))\u{1f}\(($0.quote))" })
            }
            var unchangedIDs = Set<String>()
            for p in prepared where p.isUpdate {
                guard let existing = activeByID[p.nodeID] else { continue }
                guard p.title == existing.title, p.body == existing.body,
                      p.keywords == existing.keywords, p.conflict == existing.conflict,
                      parentIDByNode[p.nodeID] == currentParent[p.nodeID] else { continue }
                let stored = anchorSet((currentSources[p.nodeID] ?? []).map {
                    (kind: $0.kind, ref: $0.ref, quote: $0.quote ?? "")
                })
                let proposed = anchorSet(p.anchors.map {
                    (kind: $0.source.kind, ref: $0.source.ref, quote: $0.quote)
                })
                if stored == proposed { unchangedIDs.insert(p.nodeID) }
            }
            if !unchangedIDs.isEmpty {
                updatedIDs.subtract(unchangedIDs)
                retainedSet.formUnion(unchangedIDs)
            }
            // A node rewritten in place (same key, changed content) is an
            // update; naming it in `retained` as well is redundant, not a
            // second disposition. Let the update win instead of rejecting.
            retainedSet.subtract(updatedIDs)

            // Validate replacement targets and dispositions of prior nodes.
            for old in plan.retained {
                let id = old.trimmingCharacters(in: .whitespacesAndNewlines)
                if id == briefID || !existingContentIDs.contains(id) {
                    defects.append(RefinementDefect(
                        code: "G11", detail: "retained node is not an active content node of this room: \(id)"))
                }
            }
            for old in plan.retired {
                let id = old.trimmingCharacters(in: .whitespacesAndNewlines)
                if id == briefID || !existingContentIDs.contains(id) {
                    defects.append(RefinementDefect(
                        code: "G11", detail: "retired node is not an active content node of this room: \(id)"))
                }
            }
            for r in replacedIDs where !existingContentIDs.contains(r) {
                defects.append(RefinementDefect(
                    code: "G11", detail: "replace target is not an active content node of this room: \(r)"))
            }
            for id in updatedIDs where replacedIDs.contains(id) || retainedSet.contains(id) || retiredSet.contains(id) {
                defects.append(RefinementDefect(
                    code: "G11", detail: "node is both updated and disposed another way: \(id)"))
            }
            for id in retainedSet where updatedIDs.contains(id) || replacedIDs.contains(id) || retiredSet.contains(id) {
                defects.append(RefinementDefect(
                    code: "G11", detail: "node is both retained and changed/retired: \(id)"))
            }
            // A replaced node is already retired by the replacement; listing
            // it in `retired` too is redundant, not a second operation.
            for id in Array(retiredSet) where replacedIDs.contains(id) {
                retiredSet.remove(id)
            }
            for id in retiredSet where updatedIDs.contains(id) {
                defects.append(RefinementDefect(
                    code: "G11", detail: "node is both retired and updated/replaced: \(id)"))
            }
            // Recompose accounting. A recompose pass names one topic subtree
            // and must dispose of every node in it: rewrite in place (same
            // key, new version), fold back unchanged (restated identical), be
            // replaced by a new node (merge / split), or be retired. Omission
            // — the ordinary refinement default "leave it as it is" — is not
            // a disposition here: the subtree is exactly what the pass was
            // asked to reconstruct.
            if let scopeNodes = plan.scopeNodes {
                for raw in scopeNodes {
                    let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if id == briefID || !existingContentIDs.contains(id) {
                        defects.append(RefinementDefect(
                            code: "G11",
                            detail: "scope node is not an active content node of this room: \(id)"))
                        continue
                    }
                    let disposed = updatedIDs.contains(id) || retainedSet.contains(id)
                        || replacedIDs.contains(id) || retiredSet.contains(id)
                    if !disposed {
                        defects.append(RefinementDefect(
                            code: "G16",
                            detail: "recompose left a scope node undisposed — rewrite it, fold it back, replace it, or retire it: \(id) · \(Self.refinementClipped(activeByID[id]?.title ?? ""))"))
                    }
                }
            }
            // Omitted active nodes are retained unchanged. A batch prompt may
            // show only the relevant slice of a large room; forcing the model
            // to echo every old id would grow the request quadratically and
            // make long rooms impossible. Explicit retirement/merge still has
            // to name the node, so no node can disappear by implication.

            // Active topics need at least one child content node — as far as
            // this plan is accountable for. A topic the plan created or
            // rewrote, or one whose children this plan retired / replaced /
            // re-parented and left empty, is refused. A legacy topic that was
            // already empty before the plan (a v71/v0.2 room) is a
            // pre-existing room defect reported by refinementDefects(roomID:),
            // not a reason to refuse an unrelated topic's reconstruction.
            let retainedContentIDs = existingContentIDs
                .subtracting(updatedIDs).subtracting(replacedIDs).subtracting(retiredSet)
            let finalTopicIDs = Set(
                prepared.filter { $0.kind == "topic" }.map(\.nodeID)
                + active.filter { $0.kind == "topic" && !retiredOrReplaced.contains($0.nodeID) }.map(\.nodeID)
            )
            for topicID in finalTopicIDs {
                var childCount = 0
                for p in prepared where p.kind != "topic" && parentIDByNode[p.nodeID] == topicID {
                    childCount += 1
                }
                for child in retainedContentIDs {
                    if currentEdges.contains(where: {
                        $0.fromNode == child && $0.toNode == topicID && $0.kind == "part_of"
                    }) { childCount += 1 }
                }
                let touchedByPlan = preparedByID[topicID]?.kind == "topic"
                    || currentEdges.contains {
                        $0.kind == "part_of" && $0.toNode == topicID
                            && (retiredOrReplaced.contains($0.fromNode) || updatedIDs.contains($0.fromNode))
                    }
                if childCount == 0 && touchedByPlan {
                    defects.append(RefinementDefect(
                        code: "G2", detail: "topic has no child content node: \(topicID)"))
                }
            }

            // Resolve edges and evidence.
            struct PreparedEdge {
                let from: String
                let to: String
                let kind: String
                let evidence: [RefinementAnchor]
            }
            var preparedEdges: [PreparedEdge] = []
            var seenEdgeKeys = Set<String>()
            // `supersedes` pointing at a node retired in the same plan is the
            // model's natural way to say "this replaces that". Treat it as a
            // replacement lineage instead of rejecting an edge to an already
            // retired endpoint.
            var implicitReplaces: [String: [String]] = [:]

            func nodeKindForEndpoint(_ nodeID: String) -> String? {
                preparedByID[nodeID]?.kind ?? activeByID[nodeID]?.kind
            }
            func existingID(_ raw: String) -> String? {
                let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if activeByID[s] != nil { return s }
                // The prompt lets edges name a node by its bare key. Node ids
                // end in `:<key>`; only resolve when that key is unambiguous.
                let suffix = ":" + s
                let matches = activeByID.keys.filter { $0.hasSuffix(suffix) }
                return matches.count == 1 ? matches[0] : nil
            }
            func resolveEndpoint(_ raw: String, allowExisting: Bool) -> String? {
                let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if let idx = planKeyToNode[s] { return prepared[idx].nodeID }
                if preparedByID[s] != nil { return s }
                if allowExisting, let id = existingID(s), let existing = activeByID[id],
                   existing.kind != "room_brief", !retiredOrReplaced.contains(id) {
                    return id
                }
                return nil
            }
            func allowedAnchorRefs(_ nodeID: String) -> Set<String> {
                if preparedByID[nodeID] != nil, !unchangedIDs.contains(nodeID) {
                    return allAnchorsByNode[nodeID] ?? []
                }
                var refs = allAnchorsByNode[nodeID] ?? []
                if let existing = activeByID[nodeID] {
                    refs.insert(Self.refinementNodeVersionRef(nodeID: nodeID, revision: existing.revision))
                    for s in currentSources[nodeID] ?? [] { refs.insert(s.ref) }
                }
                return refs
            }

            for (index, edge) in plan.edges.enumerated() {
                if edge.kind == "part_of" { continue }   // handled with parent above
                let label = "edge[\(index)] \(edge.from) -\(edge.kind)-> \(edge.to)"
                if !Self.refinementEdgeKinds.contains(edge.kind) {
                    defects.append(RefinementDefect(
                        code: "G7", detail: "\(label): unknown kind \(edge.kind)"))
                    continue
                }
                guard let fromID = resolveEndpoint(edge.from, allowExisting: false)
                    ?? resolveEndpoint(edge.from, allowExisting: true) else {
                    defects.append(RefinementDefect(
                        code: "G7", detail: "\(label): from is not an active node of this room"))
                    continue
                }
                let toRaw = edge.to.trimmingCharacters(in: .whitespacesAndNewlines)
                let toExistingID = existingID(toRaw)
                if edge.kind == "supersedes", let oldID = toExistingID,
                   retiredSet.contains(oldID), preparedByID[fromID] != nil,
                   !replacedIDs.contains(oldID) {
                    retiredSet.remove(oldID)
                    replacedIDs.insert(oldID)
                    implicitReplaces[fromID, default: []].append(oldID)
                    continue
                }
                if edge.kind == "supersedes", let oldID = toExistingID,
                   retiredOrReplaced.contains(oldID),
                   preparedByID[fromID]?.replaces.contains(oldID) == true {
                    // The same replacement is already recorded by `replaces`.
                    continue
                }
                guard let toID = resolveEndpoint(edge.to, allowExisting: true) else {
                    defects.append(RefinementDefect(
                        code: "G7", detail: "\(label): to is not an active node of this room"))
                    continue
                }
                if fromID == toID {
                    defects.append(RefinementDefect(code: "G7", detail: "\(label): self edge"))
                    continue
                }
                if nodeKindForEndpoint(fromID) == "topic" || nodeKindForEndpoint(toID) == "topic" {
                    defects.append(RefinementDefect(
                        code: "G7", detail: "\(label): topic nodes only connect via part_of"))
                    continue
                }
                let fromWasRewritten = preparedByID[fromID] != nil
                    && !unchangedIDs.contains(fromID)
                if !fromWasRewritten {
                    // Retained nodes keep their existing relations, which are
                    // carried into finalEdges automatically. Skip a restated
                    // current edge; a genuinely new relation is allowed.
                    let exists = currentEdges.contains {
                        $0.fromNode == fromID && $0.toNode == toID && $0.kind == edge.kind
                    }
                    if exists { continue }
                }
                let edgeKey = "\(fromID)|\(edge.kind)|\(toID)"
                if !seenEdgeKeys.insert(edgeKey).inserted {
                    defects.append(RefinementDefect(code: "G7", detail: "\(label): duplicate edge"))
                    continue
                }

                let fromAllowed = allowedAnchorRefs(fromID)
                let toAllowed = allowedAnchorRefs(toID)
                let unionAllowed = fromAllowed.union(toAllowed)
                var validEvidence: [RefinementAnchor] = []
                var fromCovered = false
                var toCovered = false
                var evidenceRefs = Set<String>()
                for anchor in edge.evidence {
                    let (src, resolvedQuote, failure) = try resolveRefinementAnchor(
                        anchor, roomID: roomID, roomKeys: roomKeys)
                    if let failure {
                        var detail: String
                        switch failure {
                        case .unresolved: detail = "\(label): unresolved evidence \(anchor.ref)"
                        case .outsideRoom: detail = "\(label): evidence outside room \(anchor.ref)"
                        case .emptyQuote: detail = "\(label): empty evidence quote \(anchor.ref)"
                        case .quoteMismatch:
                            detail = "\(label): evidence quote not found in \(anchor.ref)"
                                + " · quote=\"\(Self.refinementClipped(anchor.quote))\""
                                + " · source=\"\(Self.refinementClipped(src?.content ?? ""))\""
                            if let near = Self.refinementNearestSpan(
                                anchor.quote, in: src?.content ?? "") {
                                detail += " · nearest=\"\(near)\""
                            }
                        case .continuationTurn:
                            detail = "\(label): evidence \(anchor.ref) 是人机交互「继续」轮"
                                + "——继续轮不得作为来源/依赖；请把它放进 dropped"
                                + Self.refinementContinuationMergeNote(anchor.ref)
                        }
                        defects.append(RefinementDefect(code: failure.code, detail: detail))
                        continue
                    }
                    guard let src, let resolvedQuote else { continue }
                    let inRoomTurn = src.kind == "turn"
                        && (src.turnKey.map { roomKeys.contains($0) } ?? false)
                    let inRoomNode = src.kind == "node" && src.nodeRoomID == roomID
                    if !unionAllowed.contains(src.ref) && !inRoomTurn && !inRoomNode {
                        defects.append(RefinementDefect(
                            code: "G4",
                            detail: "\(label): evidence \(src.ref) is not grounded in this room"))
                        continue
                    }
                    evidenceRefs.insert(src.ref)
                    if fromAllowed.contains(src.ref) { fromCovered = true }
                    if toAllowed.contains(src.ref) { toCovered = true }
                    validEvidence.append(RefinementAnchor(ref: src.ref, quote: resolvedQuote))
                }

                if Self.refinementEvidenceEdgeKinds.contains(edge.kind) {
                    if edge.evidence.isEmpty {
                        defects.append(RefinementDefect(
                            code: "G4", detail: "\(label): relation needs quoted evidence"))
                    } else if validEvidence.isEmpty {
                        defects.append(RefinementDefect(
                            code: "G4", detail: "\(label): no valid evidence"))
                    } else if edge.kind == "conflicts_with" {
                        // Evidence anchored to either node's declared sources
                        // covers that side. A retained node keeps its current
                        // sources, so its side is covered when the anchor
                        // resolves to a ref that node already carries.
                        let fromSettled = fromCovered
                            || ((preparedByID[fromID] == nil || unchangedIDs.contains(fromID))
                                && (currentSources[fromID] ?? []).contains { evidenceRefs.contains($0.ref) })
                        let toSettled = toCovered
                            || ((preparedByID[toID] == nil || unchangedIDs.contains(toID))
                                && (currentSources[toID] ?? []).contains { evidenceRefs.contains($0.ref) })
                        if !(fromSettled && toSettled) {
                            defects.append(RefinementDefect(
                                code: "G4", detail: "\(label): conflict needs evidence anchored to both claims"))
                        }
                    }
                } else if !edge.evidence.isEmpty && validEvidence.isEmpty {
                    defects.append(RefinementDefect(
                        code: "G4", detail: "\(label): supplied evidence did not resolve"))
                }
                preparedEdges.append(PreparedEdge(
                    from: fromID, to: toID, kind: edge.kind, evidence: validEvidence))
            }

            // Conflict flag must be visible in the final graph.
            var conflictIncident = Set<String>()
            for e in preparedEdges where e.kind == "conflicts_with" {
                conflictIncident.insert(e.from)
                conflictIncident.insert(e.to)
            }
            for e in currentEdges where e.kind == "conflicts_with" {
                // Existing edges stay only when their source node is retained.
                if existingContentIDs.contains(e.fromNode), !updatedIDs.contains(e.fromNode),
                   !replacedIDs.contains(e.fromNode), !retiredSet.contains(e.fromNode),
                   !retiredOrReplaced.contains(e.toNode) {
                    conflictIncident.insert(e.fromNode)
                    conflictIncident.insert(e.toNode)
                }
            }
            for p in prepared where p.conflict && !conflictIncident.contains(p.nodeID) {
                defects.append(RefinementDefect(
                    code: "G5", detail: "conflict node \(p.nodeID) has no conflicts_with edge"))
            }

            // Turn coverage: every room turn is anchored or explicitly dropped.
            var covered = Set<String>()
            for node in active {
                let isKept = existingContentIDs.contains(node.nodeID)
                    && !updatedIDs.contains(node.nodeID)
                    && !replacedIDs.contains(node.nodeID)
                    && !retiredSet.contains(node.nodeID)
                guard isKept else { continue }
                for s in currentSources[node.nodeID] ?? [] where s.kind == "turn" {
                    covered.insert(s.ref)
                }
            }
            for p in prepared {
                for (src, _) in p.anchors where src.kind == "turn" {
                    covered.insert(src.ref)
                }
            }
            for ref in plan.dropped {
                let (src, _, failure) = try resolveRefinementAnchor(
                    RefinementAnchor(ref: ref, quote: ""), roomID: roomID, roomKeys: roomKeys)
                if failure == .outsideRoom {
                    defects.append(RefinementDefect(
                        code: "G2", detail: "dropped turn is outside this room: \(ref)"))
                    continue
                }
                guard let src, src.kind == "turn", let tk = src.turnKey else {
                    defects.append(RefinementDefect(
                        code: "G1", detail: "dropped turn does not resolve: \(ref)"))
                    continue
                }
                covered.insert(tk)
            }
            for ref in oldDropped where roomKeys.contains(ref) { covered.insert(ref) }
            // Scope: a batch plan answers only for the turns it was handed; a
            // full-room plan (no scope) answers for every turn of the room.
            var requiredTurns = roomKeys
            if let scope = plan.scopeTurns {
                var scopeKeys = Set<String>()
                for ref in scope {
                    guard let src = try resolveRefinementSource(ref), src.kind == "turn",
                          let tk = src.turnKey else {
                        defects.append(RefinementDefect(
                            code: "G1", detail: "scope turn does not resolve: \(ref)"))
                        continue
                    }
                    guard roomKeys.contains(tk) else {
                        defects.append(RefinementDefect(
                            code: "G2", detail: "scope turn is outside this room: \(ref)"))
                        continue
                    }
                    scopeKeys.insert(tk)
                }
                requiredTurns = scopeKeys
            }
            for missing in requiredTurns.subtracting(covered).sorted() {
                defects.append(RefinementDefect(
                    code: "G2",
                    detail: "scoped turn neither anchored nor dropped: \(refinementRefWithPreview(missing))"))
            }

            // Final active graph for grounding / basis checks.
            var finalNodeKind: [String: String] = [:]
            var finalSources: [String: Int] = [:]
            for id in retainedContentIDs {
                if let n = activeByID[id] {
                    finalNodeKind[id] = n.kind
                    finalSources[id] = (currentSources[id] ?? []).count
                }
            }
            if existingBrief != nil || briefNeedsWrite { finalNodeKind[briefID] = "room_brief" }
            for p in prepared {
                finalNodeKind[p.nodeID] = p.kind
                finalSources[p.nodeID] = p.anchors.count
            }

            // Dependency re-anchoring: when a merge/replace moves a premise
            // into one replacement node, a retained dependent's basis edge
            // follows the premise onto the node that now carries it (same
            // relation, same quoted evidence). A split into several
            // replacements is ambiguous and stays a G17 refusal.
            var replacementTargets: [String: [String]] = [:]
            for p in prepared {
                for old in p.replaces {
                    replacementTargets[old, default: []].append(p.nodeID)
                }
            }
            var reanchored: Set<String> = []
            var reanchoredEdges: [PreparedEdge] = []
            let preparedEdgeKeys = Set(preparedEdges.map { "\($0.from)|\($0.kind)|\($0.to)" })
            let currentEdgeKeys = Set(currentEdges.map { "\($0.fromNode)|\($0.kind)|\($0.toNode)" })
            for e in currentEdges where Self.refinementBasisEdgeKinds.contains(e.kind) {
                let premise: String
                let dependent: String
                switch e.kind {
                case "derived_from":
                    premise = e.toNode
                    dependent = e.fromNode
                case "supports", "qualifies":
                    premise = e.fromNode
                    dependent = e.toNode
                default:
                    continue
                }
                guard retiredOrReplaced.contains(premise),
                      retainedContentIDs.contains(dependent) else { continue }
                let targets = replacementTargets[premise] ?? []
                guard targets.count == 1 else { continue }
                let target = targets[0]
                let from = e.kind == "derived_from" ? dependent : target
                let to = e.kind == "derived_from" ? target : dependent
                reanchored.insert("\(dependent)|\(e.kind)|\(premise)")
                let key = "\(from)|\(e.kind)|\(to)"
                if preparedEdgeKeys.contains(key) || currentEdgeKeys.contains(key) { continue }
                reanchoredEdges.append(PreparedEdge(
                    from: from, to: to, kind: e.kind,
                    evidence: Self.decodeRefinementEvidence(e.evidenceRaw)))
            }
            if !reanchoredEdges.isEmpty {
                preparedEdges.append(contentsOf: reanchoredEdges)
            }

            var finalEdges: [(String, String, String)] = []
            for e in currentEdges where e.kind != "part_of" {
                if retainedContentIDs.contains(e.fromNode), finalNodeKind[e.toNode] != nil {
                    finalEdges.append((e.fromNode, e.toNode, e.kind))
                }
            }
            for e in preparedEdges { finalEdges.append((e.from, e.to, e.kind)) }

            // G17: a surviving node cannot silently lose a basis premise.
            // If a retired/replaced old node is still the premise of a basis
            // edge held by a retained node (derived_from: to→from;
            // supports / qualifies: from→to), the plan must either rewrite
            // that dependent as well, or keep the old node alive and mark the
            // change with `supersedes` (invalid, still reusable). Dropping
            // the premise would break the grounding chain without a trace.
            for e in currentEdges where Self.refinementBasisEdgeKinds.contains(e.kind) {
                let premise: String
                let dependent: String
                switch e.kind {
                case "derived_from":
                    premise = e.toNode
                    dependent = e.fromNode
                case "supports", "qualifies":
                    premise = e.fromNode
                    dependent = e.toNode
                default:
                    continue
                }
                guard retiredOrReplaced.contains(premise),
                      retainedContentIDs.contains(dependent) else { continue }
                if reanchored.contains("\(dependent)|\(e.kind)|\(premise)") { continue }
                defects.append(RefinementDefect(
                    code: "G17",
                    detail: "\(dependent) still rests on retired/replaced \(premise) (\(e.kind)): merge the premise into a new node with replaces (the dependent's edge then follows the replacement automatically), or rewrite the dependent too, or keep the premise alive with a supersedes edge instead of retiring it"))
            }

            // G18: integration may merge a premise with its conclusion, but it
            // may not quietly drop the evidence. Every source quote of an old
            // node that is replaced must be carried into the node(s) that
            // replace it: same ref, and a quote that contains the old quote.
            var replacementAnchors: [String: [(ref: String, quote: String)]] = [:]
            for p in prepared {
                for old in p.replaces {
                    replacementAnchors[old, default: []].append(
                        contentsOf: p.anchors.map { (ref: $0.source.ref, quote: $0.quote) })
                }
            }
            for old in replacedIDs.sorted() {
                guard let oldNode = activeByID[old] else { continue }
                let cover = replacementAnchors[old] ?? []
                for s in currentSources[old] ?? [] {
                    // A "continue" turn is not evidence a rewrite must carry:
                    // G21 forbids anchoring one at all, so requiring it here
                    // would make a node with such an old anchor unmergeable.
                    if s.kind == "turn", try refinementTurnIsContinuation(s.ref) { continue }
                    let oldQuote = s.quote ?? ""
                    let carried: Bool
                    if oldQuote.isEmpty {
                        // A stored source row may carry no quote (older rows,
                        // structured sources). Only a non-empty quote from the
                        // replacement can vouch for it; an empty quote on
                        // both sides proves nothing.
                        carried = cover.contains { $0.ref == s.ref && !$0.quote.isEmpty }
                    } else {
                        carried = cover.contains { $0.ref == s.ref && $0.quote.contains(oldQuote) }
                    }
                    if !carried {
                        let to = prepared.filter { $0.replaces.contains(old) }
                            .map(\.nodeID).joined(separator: ", ")
                        defects.append(RefinementDefect(
                            code: "G18",
                            detail: "\(old) source is not carried into its replacement \(to): \(s.ref)"
                                + " · quote=\"\(Self.refinementClipped(oldQuote))\""
                                + " — list the ref in the new node's sources with a quote that contains"
                                + " the old quote (when one ref carried several quotes, quote the whole digest)"
                                + " · old=\"\(Self.refinementClipped(oldNode.title))\" · kind=\(oldNode.kind)"))
                    }
                }
            }

            // G19: a conflict cannot be dissolved by merging its two sides
            // into one claim. Conflicting knowledge stays separate, joined by
            // `conflicts_with`; a conflict-flagged node cannot be folded into
            // a plain claim either.
            for e in currentEdges where e.kind == "conflicts_with" {
                for p in prepared where p.replaces.contains(e.fromNode)
                    && p.replaces.contains(e.toNode) {
                    defects.append(RefinementDefect(
                        code: "G19",
                        detail: "\(p.nodeID) merges both sides of a conflict (\(e.fromNode) ↔ \(e.toNode)); keep the conflicting claims separate with conflicts_with"))
                }
            }
            for p in prepared where !p.conflict {
                for old in p.replaces {
                    guard let oldNode = activeByID[old], oldNode.conflict else { continue }
                    defects.append(RefinementDefect(
                        code: "G19",
                        detail: "\(p.nodeID) folds conflict-flagged \(old) into a single claim: keep the conflict explicit (conflict=true + conflicts_with) instead of merging it away"))
                }
            }

            // A knowledge node that absorbs the premise it rested on has its
            // basis inside itself; there is no edge left to point at. Read
            // that as a legitimate basis: a node that replaces both endpoints
            // of an existing basis edge internalised that relation.
            // A basis internalised in an *earlier* committed plan stays
            // internalised: the node has no basis edge to point at, so the
            // room-wide recheck accepts it (refinementInternalisedBasisNodeIDs)
            // and a later plan from any other scope must accept it too.
            var internalisedBasis = try refinementInternalisedBasisNodeIDs(roomID: roomID)
            for e in currentEdges where Self.refinementBasisEdgeKinds.contains(e.kind) {
                for p in prepared where p.replaces.contains(e.fromNode)
                    && p.replaces.contains(e.toNode) {
                    internalisedBasis.insert(p.nodeID)
                }
            }
            // Basis and conclusion merged: a reasoning claim that absorbs premise
            // nodes (fact / condition) holds its basis inside itself, even with
            // no prior basis edge.
            for p in prepared where Self.refinementReasoningKinds.contains(p.kind) {
                for old in p.replaces {
                    guard let oldKind = activeByID[old]?.kind else { continue }
                    if oldKind == "fact" || oldKind == "condition" {
                        internalisedBasis.insert(p.nodeID)
                        break
                    }
                }
            }
            // A rewrite of a node whose basis is already internalised keeps
            // that basis (the claim's premise stays inside the claim).
            var internalisedGrew = true
            while internalisedGrew {
                internalisedGrew = false
                for p in prepared where !internalisedBasis.contains(p.nodeID) {
                    if p.replaces.contains(where: { internalisedBasis.contains($0) }) {
                        internalisedBasis.insert(p.nodeID)
                        internalisedGrew = true
                    }
                }
            }

            var grounded = Set<String>()
            for (id, count) in finalSources where count > 0 { grounded.insert(id) }
            var changed = true
            while changed {
                changed = false
                for (from, to, kind) in finalEdges {
                    switch kind {
                    case "derived_from":
                        if grounded.contains(to), !grounded.contains(from) {
                            grounded.insert(from); changed = true
                        }
                    case "supports", "qualifies":
                        if grounded.contains(from), !grounded.contains(to) {
                            grounded.insert(to); changed = true
                        }
                    default: break
                    }
                }
            }
            var basisIncident = Set<String>()
            for (from, to, kind) in finalEdges where Self.refinementBasisEdgeKinds.contains(kind) {
                basisIncident.insert(from); basisIncident.insert(to)
            }
            var finalClaimCount = 0
            for (id, kind) in finalNodeKind {
                if kind == "room_brief" || kind == "topic" { continue }
                if kind == "digest" {
                    if (finalSources[id] ?? 0) == 0 {
                        defects.append(RefinementDefect(
                            code: "G12", detail: "digest has no direct source: \(id)"))
                    }
                } else {
                    finalClaimCount += 1
                }
                if !grounded.contains(id) {
                    defects.append(RefinementDefect(
                        code: "G12", detail: "knowledge node has no grounded source chain: \(id)"))
                }
                if Self.refinementReasoningKinds.contains(kind) && !basisIncident.contains(id)
                    && !internalisedBasis.contains(id) {
                    var detail = "\(kind) node has no basis relation: \(id)"
                    // Common cause: this plan rewrote (updated) one of the
                    // node's premise nodes. Edges carry the premise's
                    // revision, so updating a node drops its old outgoing
                    // basis edge from the current graph — say so, and name
                    // the edges to restate.
                    let lost = currentEdges.filter {
                        Self.refinementBasisEdgeKinds.contains($0.kind)
                            && ($0.fromNode == id || $0.toNode == id)
                            && (updatedIDs.contains($0.fromNode) || updatedIDs.contains($0.toNode))
                    }
                    if !lost.isEmpty {
                        let names = lost.prefix(3)
                            .map { "\($0.fromNode) -\($0.kind)-> \($0.toNode)" }
                            .joined(separator: "；")
                        detail += "（本次 plan 改写了它的依据节点；节点升版后旧版的边退出当前图 —— 请在 edges 里重声明：\(names)）"
                    }
                    defects.append(RefinementDefect(
                        code: "G13", detail: detail))
                }
            }
            if finalClaimCount == 0 {
                defects.append(RefinementDefect(
                    code: "G2", detail: "room has no knowledge claim (facts/questions/conclusions)"))
            }

            let blocking = defects.filter {
                !Self.refinementAdvisoryDefectCodes.contains($0.code)
            }
            if !blocking.isEmpty {
                return RefinementReport(
                    roomID: roomID, nodeCount: 0, sourceCount: 0, edgeCount: 0,
                    defects: defects)
            }

            // MARK: write (all validation already passed)

            let stamp = Self.stamp(now)
            var sourcesWritten = 0
            var edgesWritten = 0

            // v74: claim lands in project_notes (one row per version, supersedes chains
            // them) + is_objects; revisions in note_revisions, anchors in note_sources,
            // edges in note_edges, mapping in note_lineage.
            let insertRevision = try prepare("""
            INSERT INTO note_revisions(
                node_id, revision, note_id, room_id, kind, title, keywords,
                conflict, status, created_at)
            VALUES(?,?,?,?,?,?,?,?,'active',?);
            """)
            defer { sqlite3_finalize(insertRevision) }
            let retireNode = try prepare("""
            UPDATE note_revisions SET status='retired'
             WHERE node_id=?
               AND revision=(SELECT MAX(q.revision) FROM note_revisions q
                              WHERE q.node_id=note_revisions.node_id);
            """)
            defer { sqlite3_finalize(retireNode) }
            let insertNote = try prepare("""
            INSERT INTO project_notes(
                note_id, kind, claim, supersedes, object_id, recorded_at, append)
            VALUES(?,?,?,?,?,?,0);
            """)
            defer { sqlite3_finalize(insertNote) }
            let insertSource = try prepare("""
            INSERT OR IGNORE INTO note_sources(
                note_id, source_kind, source_ref, quote, source_sha256, recorded_at)
            VALUES(?,?,?,?,?,?);
            """)
            defer { sqlite3_finalize(insertSource) }
            let insertEdge = try prepare("""
            INSERT OR IGNORE INTO note_edges(
                from_node, from_revision, to_node, kind, evidence, created_at)
            VALUES(?,?,?,?,?,?);
            """)
            defer { sqlite3_finalize(insertEdge) }
            let insertLineage = try prepare("""
            INSERT OR IGNORE INTO note_lineage(old_ref, new_ref, kind) VALUES(?,?,?);
            """)
            defer { sqlite3_finalize(insertLineage) }

            func keywordsJSON(_ words: [String]) -> String {
                let data = (try? JSONSerialization.data(withJSONObject: words)) ?? Data("[]".utf8)
                return String(data: data, encoding: .utf8) ?? "[]"
            }
            func bindVersion(
                _ versionID: String, _ nodeID: String, _ kind: String, _ revision: Int,
                _ title: String, _ body: String, _ keywords: [String], _ conflict: Bool
            ) throws {
                let objectID = try ensureObject(Data(body.utf8))
                try bind(insertNote, 1, versionID)
                try bind(insertNote, 2, Self.knowledgeNoteKind(nodeID: nodeID, fallback: kind))
                try bind(insertNote, 3, body)
                if revision > 1 {
                    try bind(insertNote, 4,
                             Self.refinementVersionID(nodeID: nodeID, revision: revision - 1))
                } else {
                    try bindNull(insertNote, 4)
                }
                try bind(insertNote, 5, objectID)
                try bind(insertNote, 6, stamp)
                guard sqlite3_step(insertNote) == SQLITE_DONE else {
                    throw Self.sqliteFailure(handle, resultCode: sqlite3_errcode(handle))
                }
                sqlite3_reset(insertNote)
                sqlite3_clear_bindings(insertNote)

                try bind(insertRevision, 1, nodeID)
                try bind(insertRevision, 2, Int64(revision))
                try bind(insertRevision, 3, versionID)
                try bind(insertRevision, 4, roomID)
                try bind(insertRevision, 5, kind)
                try bind(insertRevision, 6, title)
                try bind(insertRevision, 7, keywordsJSON(keywords))
                try bind(insertRevision, 8, Int64(conflict ? 1 : 0))
                try bind(insertRevision, 9, stamp)
                guard sqlite3_step(insertRevision) == SQLITE_DONE else {
                    throw Self.sqliteFailure(handle, resultCode: sqlite3_errcode(handle))
                }
                sqlite3_reset(insertRevision)
                sqlite3_clear_bindings(insertRevision)
            }
            func writeSources(_ versionID: String, _ anchors: [(RefinementSource, String)]) throws {
                for (src, quote) in anchors {
                    try bind(insertSource, 1, versionID)
                    try bind(insertSource, 2, src.kind)
                    try bind(insertSource, 3, src.ref)
                    try bind(insertSource, 4, quote)
                    try bind(insertSource, 5, refinementSourceFingerprint(src))
                    if let rec = src.recordedAt { try bind(insertSource, 6, rec) }
                    else { try bindNull(insertSource, 6) }
                    guard sqlite3_step(insertSource) == SQLITE_DONE else {
                        throw Self.sqliteFailure(handle, resultCode: sqlite3_errcode(handle))
                    }
                    sqlite3_reset(insertSource)
                    sqlite3_clear_bindings(insertSource)
                    sourcesWritten += 1
                }
            }
            var writtenEdgeKeys = Set<String>()
            func writeEdge(
                _ from: String, _ fromRev: Int, _ to: String, _ kind: String,
                _ evidence: [RefinementAnchor]
            ) throws {
                // Validation has already rejected dangling endpoints and
                // duplicate edges. This is the last line of defence: a plan
                // that reaches the write phase must never let a dangling
                // endpoint or duplicate row abort the transaction mid-way.
                // The room brief is written by its own version row (not a
                // prepared node), so it is a known endpoint too.
                func knownEndpoint(_ id: String) -> Bool {
                    activeByID[id] != nil || preparedByID[id] != nil || id == briefID
                }
                guard knownEndpoint(from), knownEndpoint(to) else {
                    throw DatabaseError.sql("refine edge \(from) -\(kind)-> \(to): dangling endpoint")
                }
                let key = "\(from)|\(kind)|\(to)"
                if !writtenEdgeKeys.insert(key).inserted { return }
                try bind(insertEdge, 1, from)
                try bind(insertEdge, 2, Int64(fromRev))
                try bind(insertEdge, 3, to)
                try bind(insertEdge, 4, kind)
                if let raw = Self.encodeRefinementEvidence(evidence) { try bind(insertEdge, 5, raw) }
                else { try bindNull(insertEdge, 5) }
                try bind(insertEdge, 6, stamp)
                guard sqlite3_step(insertEdge) == SQLITE_DONE else {
                    throw Self.sqliteFailure(handle, resultCode: sqlite3_errcode(handle))
                }
                sqlite3_reset(insertEdge)
                sqlite3_clear_bindings(insertEdge)
                edgesWritten += 1
            }
            func writeLineage(_ old: String, _ new: String, _ kind: String) throws {
                try bind(insertLineage, 1, old)
                try bind(insertLineage, 2, new)
                try bind(insertLineage, 3, kind)
                guard sqlite3_step(insertLineage) == SQLITE_DONE else {
                    throw Self.sqliteFailure(handle, resultCode: sqlite3_errcode(handle))
                }
                sqlite3_reset(insertLineage)
                sqlite3_clear_bindings(insertLineage)
            }

            // Brief: one stable id, append a version only when it changed.
            if briefNeedsWrite {
                try bindVersion(
                    Self.refinementVersionID(nodeID: briefID, revision: briefRevision),
                    briefID, "room_brief", briefRevision, room.title, plan.brief,
                    briefKeywords, false)
            }

            // New and updated nodes (append versions; never delete).
            for p in prepared where !unchangedIDs.contains(p.nodeID) {
                try bindVersion(
                    p.versionID, p.nodeID, p.kind, p.revision, p.title, p.body,
                    p.keywords, p.conflict)
                try writeSources(p.versionID, p.anchors)
            }

            // Retire replaced and explicitly retired nodes after new versions exist.
            for id in retiredOrReplaced.sorted() {
                try bind(retireNode, 1, id)
                guard sqlite3_step(retireNode) == SQLITE_DONE else {
                    throw Self.sqliteFailure(handle, resultCode: sqlite3_errcode(handle))
                }
                sqlite3_reset(retireNode)
                sqlite3_clear_bindings(retireNode)
            }

            // Lineage: old version -> new version, including many-to-many maps.
            var newCountPerOld: [String: Int] = [:]
            for p in prepared {
                for old in p.replaces { newCountPerOld[old, default: 0] += 1 }
            }
            for p in prepared {
                if let oldRev = p.oldRevision, !unchangedIDs.contains(p.nodeID) {
                    try writeLineage(
                        Self.refinementNodeVersionRef(nodeID: p.nodeID, revision: oldRev),
                        Self.refinementNodeVersionRef(nodeID: p.nodeID, revision: p.revision),
                        "update")
                }
                for old in p.replaces {
                    let kind: String
                    if (newCountPerOld[old] ?? 0) > 1 { kind = "split" }
                    else if p.replaces.count > 1 { kind = "merge" }
                    else { kind = "replace" }
                    let oldRev = activeByID[old]?.revision ?? 1
                    try writeLineage(
                        Self.refinementNodeVersionRef(nodeID: old, revision: oldRev),
                        Self.refinementNodeVersionRef(nodeID: p.nodeID, revision: p.revision),
                        kind)
                }
                for old in implicitReplaces[p.nodeID] ?? [] {
                    let oldRev = activeByID[old]?.revision ?? 1
                    try writeLineage(
                        Self.refinementNodeVersionRef(nodeID: old, revision: oldRev),
                        Self.refinementNodeVersionRef(nodeID: p.nodeID, revision: p.revision),
                        "replace")
                }
            }
            for id in retiredSet {
                let rev = activeByID[id]?.revision ?? 1
                try writeLineage(
                    Self.refinementNodeVersionRef(nodeID: id, revision: rev), "", "retire")
            }
            for ref in plan.dropped {
                guard let src = try resolveRefinementSource(ref), let tk = src.turnKey else { continue }
                try writeLineage(tk, "", "not_retained")
            }

            // Plan edges.
            for e in preparedEdges {
                let fromRevision: Int?
                if let p = preparedByID[e.from], !unchangedIDs.contains(e.from) {
                    fromRevision = p.revision
                } else {
                    fromRevision = activeByID[e.from]?.revision
                }
                guard let fromRevision else { continue }
                try writeEdge(e.from, fromRevision, e.to, e.kind, e.evidence)
            }
            // Structural edges: node -> topic (or brief), topic -> brief.
            for p in prepared where !unchangedIDs.contains(p.nodeID) {
                guard let parent = parentIDByNode[p.nodeID] else { continue }
                try writeEdge(p.nodeID, p.revision, parent, "part_of", [])
            }

            let finalCount = try scalarInt("""
            SELECT COUNT(*) FROM note_revisions r
             WHERE r.room_id=? AND r.status='active'
               AND r.revision=(SELECT MAX(q.revision) FROM note_revisions q
                                WHERE q.node_id=r.node_id);
            """, bind: { stmt in
                try self.bind(stmt, 1, roomID)
            })
            return RefinementReport(
                roomID: roomID, nodeCount: finalCount,
                sourceCount: sourcesWritten, edgeCount: edgesWritten,
                defects: defects)
        }
    }

    static func normalizedRefinementKeywords(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for word in raw {
            let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted { out.append(trimmed) }
        }
        return out
    }

    // MARK: - Read-side checks

    /// A node that absorbed the premise it rested on has its basis inside
    /// itself and therefore no basis edge left to point at. Read that back
    /// from lineage: an active node that replaced both endpoints of an old
    /// basis edge internalised that relation.
    private func refinementInternalisedBasisNodeIDs(roomID: String) throws -> Set<String> {
        let activeIDs = Set(try refinementCurrentNodes(roomID: roomID).map(\.nodeID))
        func nodeID(fromVersionRef ref: String) -> String? {
            guard ref.hasPrefix("node:") else { return nil }
            let body = String(ref.dropFirst("node:".count))
            guard let at = body.lastIndex(of: "@") else { return body }
            return String(body[body.startIndex..<at])
        }
        var oldsByNew: [String: Set<String>] = [:]
        let lineage = try prepare("""
        SELECT old_ref, new_ref FROM note_lineage
         WHERE kind IN ('merge','replace','split','update');
        """)
        defer { sqlite3_finalize(lineage) }
        while try stepRowOrDone(lineage) {
            let oldRef = sqlite3_column_text(lineage, 0).map { String(cString: $0) } ?? ""
            let newRef = sqlite3_column_text(lineage, 1).map { String(cString: $0) } ?? ""
            guard let oldID = nodeID(fromVersionRef: oldRef),
                  let newID = nodeID(fromVersionRef: newRef) else { continue }
            oldsByNew[newID, default: []].insert(oldID)
        }
        var out = Set<String>()
        let edgeStmt = try prepare("""
        SELECT from_node, to_node FROM note_edges
         WHERE kind IN ('derived_from','supports','qualifies');
        """)
        defer { sqlite3_finalize(edgeStmt) }
        while try stepRowOrDone(edgeStmt) {
            let from = sqlite3_column_text(edgeStmt, 0).map { String(cString: $0) } ?? ""
            let to = sqlite3_column_text(edgeStmt, 1).map { String(cString: $0) } ?? ""
            for (newID, olds) in oldsByNew
            where olds.contains(from) && olds.contains(to) {
                out.insert(newID)
            }
        }
        // Basis and conclusion merged: a reasoning node that absorbed the fact /
        // condition nodes it was drawn from also holds its basis inside.
        var kindByID: [String: String] = [:]
        let kindStmt = try prepare("""
        SELECT node_id, kind FROM note_revisions
         WHERE revision=(SELECT MAX(q.revision) FROM note_revisions q
                          WHERE q.node_id=note_revisions.node_id);
        """)
        defer { sqlite3_finalize(kindStmt) }
        while try stepRowOrDone(kindStmt) {
            let id = sqlite3_column_text(kindStmt, 0).map { String(cString: $0) } ?? ""
            let k = sqlite3_column_text(kindStmt, 1).map { String(cString: $0) } ?? ""
            kindByID[id] = k
        }
        for (newID, olds) in oldsByNew {
            if Self.refinementReasoningKinds.contains(kindByID[newID] ?? ""),
               olds.contains(where: { kindByID[$0] == "fact" || kindByID[$0] == "condition" }) {
                out.insert(newID)
            }
        }
        // Internalisation carries through rewrites: a node that replaces (or
        // updates) an internalised-basis node keeps its basis inside.
        var grew = true
        while grew {
            grew = false
            for (newID, olds) in oldsByNew where !out.contains(newID) {
                if olds.contains(where: { out.contains($0) }) {
                    out.insert(newID); grew = true
                }
            }
        }
        // Internalisation is a property of the lineage, not of a node's
        // liveness: a chain that ran through a node which a later plan
        // replaced must still read as internalised for the active endpoint.
        return out.intersection(activeIDs)
    }

    /// Re-check what is stored for a room against the same invariants.
    public func refinementDefects(roomID: String) throws -> [RefinementDefect] {
        // A knowledge-only generation carries the knowledge layer only: the raw
        // turn a claim quotes stays in the backup generation, so its anchor can
        // no longer be re-resolved (or re-verified verbatim) here. Its quote and
        // sha256 were verified when it was written and they ride along in
        // note_sources — reading that absence as lost evidence would report
        // every turn anchor in the store as a defect forever.
        let knowledgeOnly = isKnowledgeOnlyGeneration()
        var defects: [RefinementDefect] = []
        let roomTurns = try refinementRoomTurns(roomID)
        let roomKeys = Set(roomTurns.compactMap(\.turnKey))
        let nodes = try refinementCurrentNodes(roomID: roomID)
        let briefs = nodes.filter { $0.kind == "room_brief" }
        if briefs.count != 1 {
            defects.append(RefinementDefect(
                code: "G2", detail: "room \(roomID) has \(briefs.count) active room_brief nodes"))
        }
        let content = nodes.filter { $0.kind != "room_brief" }
        if content.isEmpty {
            defects.append(RefinementDefect(
                code: "G2", detail: "room \(roomID) has no active knowledge nodes"))
        }
        let nodeByID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.nodeID, $0) })
        var sourcesByNode: [String: [StoredRefinementSource]] = [:]
        for n in nodes {
            let sources = try refinementSources(versionID: n.versionID)
            sourcesByNode[n.nodeID] = sources
            for s in sources {
                // A knowledge-only generation dropped the raw records: an old turn
                // anchor cannot be re-resolved here (its digest stays in the
                // backup), so an unresolved one is frozen evidence, not a defect.
                // A turn that IS in this store — recorded after the generation was
                // swapped in — resolves and is validated like any other source:
                // the mark must not switch every turn check off.
                let resolved = try resolveRefinementSource(s.ref)
                if resolved == nil, knowledgeOnly, s.kind == "turn" { continue }
                guard let src = resolved else {
                    defects.append(RefinementDefect(
                        code: "G1", detail: "\(n.nodeID): unresolved source \(s.ref)"))
                    continue
                }
                if src.kind == "turn" {
                    guard let tk = src.turnKey, roomKeys.contains(tk) else {
                        defects.append(RefinementDefect(
                            code: "G2", detail: "\(n.nodeID): turn source outside room \(s.ref)"))
                        continue
                    }
                }
                if src.kind == "node", src.nodeRoomID != roomID {
                    defects.append(RefinementDefect(
                        code: "G2", detail: "\(n.nodeID): node source outside room \(s.ref)"))
                    continue
                }
                if let quote = s.quote, !quote.isEmpty, !src.content.contains(quote) {
                    defects.append(RefinementDefect(
                        code: "G4",
                        detail: "\(n.nodeID): stored quote not found in \(s.ref)"
                            + " · quote=\"\(Self.refinementClipped(quote))\""
                            + " · source=\"\(Self.refinementClipped(src.content))\""))
                } else if s.quote == nil || s.quote == "" {
                    // Legacy v71 rows have no quote; they are not treated as a
                    // fresh violation, only as unverifiable evidence.
                    if n.kind != "room_brief" { /* allowed for migrated rows */ }
                }
            }
        }
        // Uncovered room turns are *pending input*, not a defect: `refine_inbox`
        // lists them for the next refinement. Coverage is enforced at apply time,
        // where the plan must account for every turn of the room.

        let edges = try refinementCurrentEdges(roomID: roomID)
        var basisIncident = Set<String>()
        for e in edges {
            if !Self.refinementEdgeKinds.contains(e.kind) && e.kind != "part_of" {
                defects.append(RefinementDefect(
                    code: "G7", detail: "edge has unknown kind \(e.kind)"))
            }
            if nodeByID[e.fromNode] == nil || nodeByID[e.toNode] == nil
                || nodeByID[e.fromNode]?.roomID != roomID
                || nodeByID[e.toNode]?.roomID != roomID {
                defects.append(RefinementDefect(
                    code: "G7", detail: "edge endpoint missing/outside room: \(e.fromNode) -> \(e.toNode)"))
                continue
            }
            if e.fromNode == e.toNode {
                defects.append(RefinementDefect(code: "G7", detail: "self edge \(e.fromNode)"))
            }
            let evidence = Self.decodeRefinementEvidence(e.evidenceRaw)
            if Self.refinementEvidenceEdgeKinds.contains(e.kind) {
                if evidence.isEmpty {
                    defects.append(RefinementDefect(
                        code: "G4", detail: "\(e.fromNode) -\(e.kind)-> \(e.toNode): no evidence"))
                }
                let allowed = Set((sourcesByNode[e.fromNode] ?? []).map(\.ref))
                    .union((sourcesByNode[e.toNode] ?? []).map(\.ref))
                    .union([Self.refinementNodeVersionRef(nodeID: e.fromNode, revision: nodeByID[e.fromNode]?.revision ?? 1),
                            Self.refinementNodeVersionRef(nodeID: e.toNode, revision: nodeByID[e.toNode]?.revision ?? 1)])
                for anchor in evidence {
                    // Same rule as a node source: only a turn anchor that is not
                    // in this store at all is frozen evidence; one that resolves
                    // (a turn recorded after the knowledge-only swap) is checked.
                    let resolvedAnchor = try resolveRefinementSource(anchor.ref)
                    if resolvedAnchor == nil, knowledgeOnly,
                       anchor.ref.hasPrefix("session:") { continue }
                    guard let src = resolvedAnchor else {
                        defects.append(RefinementDefect(
                            code: "G1", detail: "\(e.fromNode) -\(e.kind)-> \(e.toNode): unresolved evidence \(anchor.ref)"))
                        continue
                    }
                    if src.kind == "turn" {
                        guard let tk = src.turnKey, roomKeys.contains(tk) else {
                            defects.append(RefinementDefect(
                                code: "G2", detail: "\(e.fromNode) -\(e.kind)-> \(e.toNode): evidence outside room \(anchor.ref)"))
                            continue
                        }
                    }
                    let inRoomTurn = src.kind == "turn"
                        && (src.turnKey.map { roomKeys.contains($0) } ?? false)
                    let inRoomNode = src.kind == "node" && src.nodeRoomID == roomID
                    if !anchor.quote.isEmpty && !src.content.contains(anchor.quote) {
                        defects.append(RefinementDefect(
                            code: "G4",
                            detail: "\(e.fromNode) -\(e.kind)-> \(e.toNode): evidence quote not found in \(anchor.ref)"
                                + " · quote=\"\(Self.refinementClipped(anchor.quote))\""
                                + " · source=\"\(Self.refinementClipped(src.content))\""))
                    }
                    if !allowed.contains(src.ref) && !inRoomTurn && !inRoomNode {
                        defects.append(RefinementDefect(
                            code: "G4", detail: "\(e.fromNode) -\(e.kind)-> \(e.toNode): evidence not grounded in room \(src.ref)"))
                    }
                }
            }
            if Self.refinementBasisEdgeKinds.contains(e.kind) {
                basisIncident.insert(e.fromNode); basisIncident.insert(e.toNode)
            }
        }

        // Grounding against current sources and current edges.
        var grounded = Set<String>()
        for (id, sources) in sourcesByNode where !sources.isEmpty { grounded.insert(id) }
        var changed = true
        while changed {
            changed = false
            for e in edges {
                switch e.kind {
                case "derived_from":
                    if grounded.contains(e.toNode), !grounded.contains(e.fromNode) {
                        grounded.insert(e.fromNode); changed = true
                    }
                case "supports", "qualifies":
                    if grounded.contains(e.fromNode), !grounded.contains(e.toNode) {
                        grounded.insert(e.toNode); changed = true
                    }
                default: break
                }
            }
        }
        let internalisedBasis = try refinementInternalisedBasisNodeIDs(roomID: roomID)
        for n in content {
            if n.kind == "topic" { continue }
            if !grounded.contains(n.nodeID) {
                defects.append(RefinementDefect(
                    code: "G12", detail: "knowledge node has no grounded source chain: \(n.nodeID)"))
            }
            if Self.refinementReasoningKinds.contains(n.kind) && !basisIncident.contains(n.nodeID)
                && !internalisedBasis.contains(n.nodeID) {
                defects.append(RefinementDefect(
                    code: "G13", detail: "\(n.kind) node has no basis relation: \(n.nodeID)"))
            }
            if n.kind == "digest" && (sourcesByNode[n.nodeID] ?? []).isEmpty {
                defects.append(RefinementDefect(
                    code: "G12", detail: "digest has no direct source: \(n.nodeID)"))
            }
        }
        // Topic children.
        for topic in content where topic.kind == "topic" {
            let hasChild = edges.contains { $0.kind == "part_of" && $0.toNode == topic.nodeID }
            if !hasChild {
                defects.append(RefinementDefect(
                    code: "G2", detail: "topic has no child content node: \(topic.nodeID)"))
            }
        }
        if !content.contains(where: { $0.kind != "topic" && $0.kind != "digest" }) {
            defects.append(RefinementDefect(
                code: "G2", detail: "room has no knowledge claim"))
        }

        // room_reassign lineage targets must exist. A store that does not
        // carry the session's raw turns (a knowledge-only generation) has no
        // `space_turns` row to look up: the reassignment is history kept in
        // the backup, not a defect of this store.
        let stmt = try prepare("SELECT new_ref FROM note_lineage WHERE kind='room_reassign';")
        defer { sqlite3_finalize(stmt) }
        while try stepRowOrDone(stmt) {
            let new = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            guard let target = Self.parseRefinementSpaceTurn(new) else {
                defects.append(RefinementDefect(
                    code: "G8", detail: "lineage target malformed: \(new)"))
                continue
            }
            let check = try prepare("""
            SELECT 1 FROM space_turns
             WHERE space_id=? AND session_id=? AND turn_index=? LIMIT 1;
            """)
            defer { sqlite3_finalize(check) }
            try bind(check, 1, target.room)
            try bind(check, 2, target.session)
            try bind(check, 3, Int64(target.turn))
            if try !stepRowOrDone(check) {
                // A reassignment made before the knowledge-only swap points at a
                // `space_turns` row that now lives in the backup: missing there is
                // history, not a defect. A target that IS present is checked.
                if knowledgeOnly { continue }
                defects.append(RefinementDefect(
                    code: "G8", detail: "lineage target missing: \(new)"))
            }
        }
        return defects
    }

    func scalarInt(_ sql: String, bind: ((OpaquePointer) throws -> Void)? = nil) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let bind { try bind(stmt) }
        guard try stepRowOrDone(stmt) else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - Prompt batch guardrail

    /// A prompt carries the room's whole scope-node list however many turns
    /// it adds, so the turns are the marginal cost. Without `--turns` the
    /// input used to take the whole inbox (2858 turns → minutes of JSON, the
    /// model never gets to the rules), and a tiny batch (3/10 turns) turns a
    /// 4000-turn inbox into hundreds of rounds. Hence: no `--turns` = 120,
    /// anything requested is clamped to 20…120.
    public static let refinementPromptBatchDefault = 120
    public static let refinementPromptBatchMin = 20
    public static let refinementPromptBatchMax = 120

    /// The effective turn count for one prompt.
    public static func refinementPromptBatchTurns(_ requested: Int?) -> Int {
        guard let requested, requested > 0 else { return refinementPromptBatchDefault }
        return min(max(requested, refinementPromptBatchMin), refinementPromptBatchMax)
    }

    // MARK: - Input snapshot for the next refinement

    /// The model's input for one refinement step. `turnLimit` takes the first
    /// N pending turns (a batch) instead of the whole inbox; the returned
    /// `scopeTurns` is what the plan must account for.
    public func refinementInput(
        roomID: String, turnLimit: Int? = nil
    ) throws -> RefinementInput {
        guard let room = try resolveSpace(roomID) else {
            throw DatabaseError.sql("refinementInput: room not found: \(roomID)")
        }
        let rid = room.spaceID
        let nodes = try refinementCurrentNodes(roomID: rid)
        let brief = nodes.first { $0.kind == "room_brief" }
        let currentEdges = try refinementCurrentEdges(roomID: rid)
        var parentByNode: [String: String] = [:]
        for edge in currentEdges where edge.kind == "part_of" {
            parentByNode[edge.fromNode] = edge.toNode
        }
        var inputNodes: [RefinementInput.Node] = []
        for n in nodes where n.kind != "room_brief" {
            let sources = try refinementSources(versionID: n.versionID).map {
                RefinementInput.Source(kind: $0.kind, ref: $0.ref, quote: $0.quote, recordedAt: $0.recordedAt)
            }
            // A topic always attaches to the brief; exposing that as its
            // `parent` would push the model to echo a parent on a topic, which
            // the guardrail correctly rejects. Same for a claim already on the
            // brief: nil means "already attached to the brief".
            let parent = (n.kind == "topic" || parentByNode[n.nodeID] == brief?.nodeID)
                ? nil : parentByNode[n.nodeID]
            inputNodes.append(RefinementInput.Node(
                nodeID: n.nodeID, revision: n.revision, kind: n.kind, title: n.title,
                body: n.body, keywords: n.keywords, conflict: n.conflict,
                parent: parent, sources: sources))
        }
        let inputEdges = currentEdges.filter { $0.kind != "part_of" }.map {
            RefinementInput.Edge(
                fromNode: $0.fromNode, toNode: $0.toNode, kind: $0.kind,
                evidence: Self.decodeRefinementEvidence($0.evidenceRaw))
        }
        var inbox = try refinementInbox(roomID: rid)
        if let turnLimit, turnLimit > 0, inbox.count > turnLimit {
            inbox = Array(inbox.prefix(turnLimit))
        }
        let scopeTurns = inbox.map { "session:\($0.sessionID)#t\($0.turnIndex)" }
        var turns: [RefinementInput.Turn] = []
        for item in inbox {
            let ref = "session:\(item.sessionID)#t\(item.turnIndex)"
            guard let src = try resolveRefinementSource(ref) else { continue }
            turns.append(RefinementInput.Turn(
                ref: src.ref, sessionID: item.sessionID, turnIndex: item.turnIndex,
                digest: src.content, recordedAt: src.recordedAt,
                continuation: try refinementTurnIsContinuation(src.turnKey)))
        }
        return RefinementInput(
            roomID: rid, roomTitle: room.title,
            brief: brief?.body ?? "", briefKeywords: brief?.keywords ?? [],
            nodes: inputNodes, edges: inputEdges, newTurns: turns,
            scopeTurns: scopeTurns)
    }

    // MARK: - Recompose (rebuild one topic subtree)

    static func refinementTurnIdentity(_ ref: String) -> (session: String, turn: Int)? {
        let body = ref.hasPrefix("session:") ? String(ref.dropFirst("session:".count)) : ref
        guard let hash = body.lastIndex(of: "#") else { return nil }
        let session = String(body[body.startIndex..<hash])
        let tail = body[body.index(after: hash)...]
        guard !session.isEmpty, tail.hasPrefix("t"),
              let turn = Int(tail.dropFirst()), turn > 0 else { return nil }
        return (session, turn)
    }

    /// Build the recompose input for one topic subtree.
    ///
    /// `topic` accepts a full topic node id, its bare key, or "brief"/nil for
    /// the nodes hanging directly off the room brief. The returned input
    /// carries the whole subtree (every node, its quotes), the edges touching
    /// it, and the source turns those nodes anchor (their digest text), so a
    /// single pass can split, merge, re-anchor and drop the unit as a whole.
    public func refinementRecomposition(
        roomID: String, topic: String? = nil, sliceNodeIDs: [String]? = nil
    ) throws -> RefinementRecomposition {
        guard let room = try resolveSpace(roomID) else {
            throw DatabaseError.sql("refinementRecomposition: room not found: \(roomID)")
        }
        let rid = room.spaceID
        let all = try refinementCurrentNodes(roomID: rid)
        let brief = all.first { $0.kind == "room_brief" }
        let briefID = brief?.nodeID ?? Self.refinementBriefNodeID(roomID: rid)
        let currentEdges = try refinementCurrentEdges(roomID: rid)
        var parentByNode: [String: String] = [:]
        for edge in currentEdges where edge.kind == "part_of" {
            parentByNode[edge.fromNode] = edge.toNode
        }

        let wanted = (topic ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var rootID: String?
        if !wanted.isEmpty, wanted != "brief", wanted != briefID {
            if all.contains(where: { $0.kind == "topic" && $0.nodeID == wanted }) {
                rootID = wanted
            } else {
                let matches = all.filter { $0.kind == "topic" && $0.nodeID.hasSuffix(":" + wanted) }
                if matches.count == 1 { rootID = matches[0].nodeID }
                else if matches.count > 1 {
                    throw DatabaseError.sql(
                        "refinementRecomposition: ambiguous topic '\(wanted)': "
                            + matches.map(\.nodeID).joined(separator: ", "))
                } else {
                    throw DatabaseError.sql("refinementRecomposition: topic not found: \(wanted)")
                }
            }
        }

        // A slice: an explicit subset of one topic's children. Used when the
        // subtree is too large for one model call; the rest of the children
        // stay outside the scope (already acceptable to the guardrail, which
        // only demands disposal of `scopeNodeIDs`).
        var isSlice = false
        var explicitScope: [StoredRefinementNode] = []
        if let sliceNodeIDs, !sliceNodeIDs.isEmpty {
            isSlice = true
            let wantedIDs = Set(sliceNodeIDs)
            explicitScope = all.filter { wantedIDs.contains($0.nodeID) }
            let found = Set(explicitScope.map(\.nodeID))
            if found != wantedIDs {
                let missing = wantedIDs.subtracting(found).sorted().joined(separator: ", ")
                throw DatabaseError.sql(
                    "refinementRecomposition: slice nodes are not active in the room: \(missing)")
            }
            if explicitScope.contains(where: { $0.kind == "topic" || $0.kind == "room_brief" }) {
                throw DatabaseError.sql(
                    "refinementRecomposition: a slice cannot include a topic or the room brief")
            }
            let parents = Set(explicitScope.map { parentByNode[$0.nodeID] ?? briefID })
            if rootID == nil {
                // No topic named: take it from the slice's common parent.
                if parents.count == 1, let p = parents.first, p != briefID { rootID = p }
            } else if let rootID {
                let strays = explicitScope.filter { parentByNode[$0.nodeID] != rootID }
                if !strays.isEmpty {
                    throw DatabaseError.sql(
                        "refinementRecomposition: slice node outside the topic: "
                            + strays.map(\.nodeID).joined(separator: ", "))
                }
            }
        }

        var scope: [StoredRefinementNode] = []
        if isSlice {
            scope = explicitScope
        } else if let rootID {
            scope = all.filter { $0.nodeID == rootID }
            scope += all.filter {
                $0.kind != "topic" && $0.kind != "room_brief" && parentByNode[$0.nodeID] == rootID
            }
        } else {
            scope = all.filter {
                $0.kind != "topic" && $0.kind != "room_brief"
                    && (parentByNode[$0.nodeID] ?? briefID) == briefID
            }
        }
        if scope.isEmpty {
            throw DatabaseError.sql(
                "refinementRecomposition: topic subtree is empty: \(rootID ?? "brief")")
        }

        var scopeIDs = Set<String>()
        var turnRefs: [String] = []
        var seenTurn = Set<String>()
        var inputNodes: [RefinementInput.Node] = []
        for n in scope {
            scopeIDs.insert(n.nodeID)
            let sources = try refinementSources(versionID: n.versionID).map {
                RefinementInput.Source(
                    kind: $0.kind, ref: $0.ref, quote: $0.quote, recordedAt: $0.recordedAt)
            }
            for s in sources where s.kind == "turn" {
                if seenTurn.insert(s.ref).inserted { turnRefs.append(s.ref) }
            }
            let parent = (n.kind == "topic" || parentByNode[n.nodeID] == briefID)
                ? nil : parentByNode[n.nodeID]
            inputNodes.append(RefinementInput.Node(
                nodeID: n.nodeID, revision: n.revision, kind: n.kind, title: n.title,
                body: n.body, keywords: n.keywords, conflict: n.conflict,
                parent: parent, sources: sources))
        }
        let inputEdges = currentEdges.filter {
            $0.kind != "part_of"
                && (scopeIDs.contains($0.fromNode) || scopeIDs.contains($0.toNode))
        }.map {
            RefinementInput.Edge(
                fromNode: $0.fromNode, toNode: $0.toNode, kind: $0.kind,
                evidence: Self.decodeRefinementEvidence($0.evidenceRaw))
        }
        var turns: [RefinementInput.Turn] = []
        for ref in turnRefs {
            guard let src = try resolveRefinementSource(ref) else { continue }
            let identity = Self.refinementTurnIdentity(src.ref)
            turns.append(RefinementInput.Turn(
                ref: src.ref, sessionID: identity?.session ?? "",
                turnIndex: identity?.turn ?? 0, digest: src.content,
                recordedAt: src.recordedAt,
                continuation: try refinementTurnIsContinuation(src.turnKey)))
        }
        let otherTopics = all
            .filter { $0.kind == "topic" && $0.nodeID != rootID }
            .map { RefinementRecomposition.TopicRef(nodeID: $0.nodeID, title: $0.title) }
        let title = rootID.flatMap { id in all.first { $0.nodeID == id }?.title }
            ?? "（brief 直属节点）"
        return RefinementRecomposition(
            roomID: rid, topicID: rootID, topicTitle: title,
            scopeNodeIDs: scope.map(\.nodeID), isSlice: isSlice,
            input: RefinementInput(
                roomID: rid, roomTitle: room.title,
                brief: brief?.body ?? "", briefKeywords: brief?.keywords ?? [],
                nodes: inputNodes, edges: inputEdges, newTurns: turns,
                scopeTurns: turnRefs),
            otherTopics: otherTopics)
    }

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
