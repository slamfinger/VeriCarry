import Foundation
import CSQLite

extension ESISDatabase {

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
}
