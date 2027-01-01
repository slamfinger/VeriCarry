import Foundation
import CSQLite

extension ESISDatabase {

    // MARK: - Read-side checks

    /// A node that absorbed the premise it rested on has its basis inside
    /// itself and therefore no basis edge left to point at. Read that back
    /// from lineage: an active node that replaced both endpoints of an old
    /// basis edge internalised that relation.
    func refinementInternalisedBasisNodeIDs(roomID: String) throws -> Set<String> {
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
}
