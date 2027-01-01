import Foundation
import CSQLite

extension ESISDatabase {

    // MARK: - Prepared types (plan proposals, after source resolution)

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

        struct PreparedEdge {
            let from: String
            let to: String
            let kind: String
            let evidence: [RefinementAnchor]
        }

    // MARK: - Apply-time validation helpers (extracted from applyRefinement)

    /// G5: conflict flag must be visible in the final graph (a conflicts_with
    /// edge incident to every conflict-flagged node, declared by this plan or
    /// still current from a retained node).
    func refinementConflictVisibilityDefects(
        prepared: [PreparedNode],
        preparedEdges: [PreparedEdge],
        currentEdges: [StoredRefinementEdge],
        existingContentIDs: Set<String>,
        updatedIDs: Set<String>,
        replacedIDs: Set<String>,
        retiredSet: Set<String>,
        retiredOrReplaced: Set<String>
    ) -> [RefinementDefect] {
        var out: [RefinementDefect] = []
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
            out.append(RefinementDefect(
                code: "G5", detail: "conflict node \(p.nodeID) has no conflicts_with edge"))
        }
        return out
    }

    /// Turn coverage: every room turn is anchored or explicitly dropped; a
    /// scoped (batch) plan answers only for the turns it was handed.
    func refinementTurnCoverageDefects(
        plan: RefinementPlan,
        roomID: String,
        roomKeys: Set<String>,
        active: [StoredRefinementNode],
        currentSources: [String: [StoredRefinementSource]],
        existingContentIDs: Set<String>,
        updatedIDs: Set<String>,
        replacedIDs: Set<String>,
        retiredSet: Set<String>,
        prepared: [PreparedNode],
        oldDropped: Set<String>
    ) throws -> [RefinementDefect] {
        var out: [RefinementDefect] = []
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
                out.append(RefinementDefect(
                    code: "G2", detail: "dropped turn is outside this room: \(ref)"))
                continue
            }
            guard let src, src.kind == "turn", let tk = src.turnKey else {
                out.append(RefinementDefect(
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
                    out.append(RefinementDefect(
                        code: "G1", detail: "scope turn does not resolve: \(ref)"))
                    continue
                }
                guard roomKeys.contains(tk) else {
                    out.append(RefinementDefect(
                        code: "G2", detail: "scope turn is outside this room: \(ref)"))
                    continue
                }
                scopeKeys.insert(tk)
            }
            requiredTurns = scopeKeys
        }
        for missing in requiredTurns.subtracting(covered).sorted() {
            out.append(RefinementDefect(
                code: "G2",
                detail: "scoped turn neither anchored nor dropped: \(refinementRefWithPreview(missing))"))
        }
        return out
    }
}
