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
}
