import Foundation
import CSQLite

extension ESISDatabase {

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
}
