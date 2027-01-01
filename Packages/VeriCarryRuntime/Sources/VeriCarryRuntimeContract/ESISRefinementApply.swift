import Foundation
import CSQLite

extension ESISDatabase {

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

            defects.append(contentsOf: refinementConflictVisibilityDefects(
                prepared: prepared, preparedEdges: preparedEdges, currentEdges: currentEdges,
                existingContentIDs: existingContentIDs, updatedIDs: updatedIDs,
                replacedIDs: replacedIDs, retiredSet: retiredSet,
                retiredOrReplaced: retiredOrReplaced))

            defects.append(contentsOf: try refinementTurnCoverageDefects(
                plan: plan, roomID: roomID, roomKeys: roomKeys, active: active,
                currentSources: currentSources, existingContentIDs: existingContentIDs,
                updatedIDs: updatedIDs, replacedIDs: replacedIDs, retiredSet: retiredSet,
                prepared: prepared, oldDropped: oldDropped))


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
}
