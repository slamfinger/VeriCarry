import Foundation

extension InformationLoop {
    /// Builds the immutable demand basis, consults the cache, and publishes
    /// one retrieval result together with its source bindings and citation
    /// edges in a single database transaction.
    struct ResolutionCommit {
        let loop: InformationLoop
        let context: ResolutionContext
        let query: String
        let keywords: [String]
        let unindexedTerms: [String]
        let requestedRootIDs: [String]
        let requestedChatSessionIDs: [String]
        let shouldReadChat: Bool
        let chatScopeIsIdentityWide: Bool
        let chatScopeCount: Int
        let requestIdentity: String
        let noteWatermark: (count: Int, maxRowID: Int64)
        let items: [Item]
        let emptyReason: String?
        let sourceItemScopes: [ESISDatabase.SourceItemScopeObservation]

        private var demand: Demand { context.demand }

        func run() throws -> Resolution {
            // Every component is represented as a JSON value, not interpolated into
            // a delimiter grammar. The stream digests below are independently
            // length-prefixed, so a newline or separator inside a path/session ID
            // cannot repartition two different source inventories into the same basis.
            // Indexed fact objects (`is_search_indexed`) do not enter the basis: they are derived
            // projections of counted sources; folding them into identity would let a retrieval-only
            // change alter the demand hash and break exact-repeat reuse after a settlement write.
            let chatScopeMode: String
            if !demand.includeChat {
                chatScopeMode = "disabled"
            } else if demand.clientIdentityID != nil {
                chatScopeMode = chatScopeIsIdentityWide ? "identity-wide" : "explicit-sessions"
            } else {
                chatScopeMode = requestedChatSessionIDs.isEmpty ? "legacy-all" : "explicit-sessions"
            }
            let canonicalObject: [String: Any] = [
                "schema": "vericarry.information-demand/basis-v10",
                // Evaluator identity is part of the basis. Folding the `result`/`ranking` versions into
                // the id makes any algorithm change a new id, so rows with the old id are never read
                // and need no explicit expiry. Otherwise `cachedResolution` sees cache and current
                // evaluation disagree, degrades every turn in that window, and never obtains context.
                "evaluator": [
                    "result": InformationLoop.resultSchema,
                    "ranking": InformationLoop.rankingSchema,
                ],
                "query": query,
                "request_identity": requestIdentity,
                "continuity_id": demand.continuityID ?? "",
                "client_identity_id": demand.clientIdentityID ?? "",
                "limit": context.limit,
                "root_scope": [
                    "included": demand.includeRoots,
                    "all_roots": demand.includeRoots && requestedRootIDs.isEmpty,
                    "root_ids": requestedRootIDs,
                ],
                "keywords": keywords.sorted(),
                // The path this query takes through the index is part of the basis:
                // it is compared against the stored result, so it must be able to
                // change the id when `isFTSEligible` changes.
                "unindexed_terms": unindexedTerms,
                "note_inputs": [
                    "count": noteWatermark.count,
                    "max_rowid": noteWatermark.maxRowID,
                ],
                "file_inputs": [
                    "count": context.fileInputs.count,
                    "sha256": context.fileInputs.finalizeHex(),
                ],
                "chat_scope": [
                    "included": demand.includeChat,
                    "mode": chatScopeMode,
                    // Identity-wide means all sessions owned by client_identity_id;
                    // concrete session IDs are represented by the content watermark,
                    // not by a volatile list of session IDs.
                    "session_ids": demand.includeChat && !chatScopeIsIdentityWide
                        ? requestedChatSessionIDs : [],
                    "count": shouldReadChat ? chatScopeCount : 0,
                    "sha256": context.chatScopeInputs.finalizeHex(),
                ],
                "turn_inputs": [
                    "count": context.turnInputs.count,
                    "sha256": context.turnInputs.finalizeHex(),
                ],
                "settlement_inputs": [
                    "count": context.settlementInputs.count,
                    "sha256": context.settlementInputs.finalizeHex(),
                ],
                "changed_inputs": [
                    "count": context.changedInputs.count,
                    "sha256": context.changedInputs.finalizeHex(),
                ],
            ]
            let canonicalData = try JSONSerialization.data(
                withJSONObject: canonicalObject,
                options: [.sortedKeys, .withoutEscapingSlashes])
            let demandID = NativeSHA256.hexDigest(canonicalData)

            // The cache is consulted only now, because `demandID` is derived from
            // what the evaluation read (`inputs`, `stale`). A hit therefore saves
            // the payload encode and the write, never the reads. By this point the
            // settled file bodies have been opened and digest-verified, the
            // candidate chat messages have been read and re-hashed against their
            // stored digest, and the turn digests and citable settlement summaries
            // have been read; the chat scope was measured on identity plus stored
            // digest, without opening the message bodies. Checking the cache earlier
            // would need a second, coarser key that cannot see content changes.
            try InformationLoop.checkCancellation()
            if let cached = try loop.cachedResolution(
                demandID: demandID, stateID: demand.stateID, sessionID: demand.sessionID,
                continuityID: demand.continuityID, clientIdentityID: demand.clientIdentityID,
                query: query, items: items,
                unavailableSourceIDs: context.unavailableSources.sorted(),
                changedSourceIDs: context.changedSources.sorted(),
                includeChat: demand.includeChat, unindexedTerms: unindexedTerms,
                emptyReason: emptyReason, candidatesExamined: context.candidatesExamined,
                echoExcluded: context.echoExcluded) {
                try loop.reinstateIfSuperseded(
                    demandID: demandID, demand: demand,
                    requestIdentity: requestIdentity, query: query)
                return cached
            }

            let evaluatedAt = InformationLoop.utcStamp(Date())
            let payload = try JSONEncoder.sorted.encode(InformationLoop.StoredResult(
                schema: InformationLoop.resultSchema, rankingSchema: InformationLoop.rankingSchema,
                query: query, inputDigest: demandID,
                hitCount: items.count, items: items, staleItemIDs: [],
                includeChat: demand.includeChat, evaluatedAtUTC: evaluatedAt,
                unindexedTerms: unindexedTerms, emptyReason: emptyReason,
                candidatesExamined: context.candidatesExamined, echoExcluded: context.echoExcluded))

            // Only a source that can change in place gets a binding. A demand
            // resolved from chat turns or from the collection bridge has nothing to
            // bind, and that absence is a property of the source, not a gap in the
            // evidence: chat rows are append-only and enter the basis through the
            // scope watermark, so a changed conversation produces a different demand
            // instead of a stale one. An information result and its settlement are
            // therefore independent of where they came from; identity is a separate
            // question, asked only where the artefact is model-specific.
            var sourceBindings: [ESISDatabase.SourceBinding] = []
            var boundLegacySources = Set<String>()
            for hit in items where hit.kind == "file" {
                guard let sourceRoot = hit.rootID, let sourcePath = hit.relativePath else {
                    throw ESISDatabase.DatabaseError.sql(
                        "information-loop: file hit without a locator: \(hit.itemID)")
                }
                if let itemKey = hit.sourceItemKey,
                   let itemKeyword = hit.sourceItemKeyword {
                    // One binding per actual snippet delivered to the model. The
                    // whole-file digest remains a commit-time race check only.
                    sourceBindings.append(.init(
                        rootID: sourceRoot, relativePath: sourcePath,
                        binding: "source-item", expectedDigest: hit.sourceSHA256,
                        itemKey: itemKey, itemKeyword: itemKeyword,
                        itemContent: hit.lineText,
                        itemLocator: "\(hit.locator)#line:\(hit.lineNo)"))
                } else {
                    // Older cached results have no item key. Keep their former
                    // one-binding-per-file semantics rather than inventing identity.
                    guard boundLegacySources.insert("\(sourceRoot)/\(sourcePath)").inserted
                    else { continue }
                    sourceBindings.append(.init(
                        rootID: sourceRoot, relativePath: sourcePath,
                        binding: "content", expectedDigest: hit.sourceSHA256))
                }
            }

            // A cited settlement is a dependency, not a source: it carries no bytes
            // to bind, but if the cited result stops being eligible then this answer
            // no longer follows from it. Without the edge a settlement-to-settlement
            // citation is invisible to the invalidation closure.
            var citedSettlements: [String] = []
            var seenCitations = Set<String>()
            for hit in items where hit.kind == "settlement" {
                // `sourceSettlementID` is only set for derived consumptions; a plain
                // summary leaves it empty, and an empty string would otherwise stop
                // the fallback below from ever running.
                let declared = hit.sourceSettlementID?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let cited = (declared?.isEmpty == false)
                    ? declared!
                    : String(hit.itemID.dropFirst("settlement:".count))
                guard !cited.isEmpty, seenCitations.insert(cited).inserted else { continue }
                citedSettlements.append(cited)
            }

            // One transaction records the result, every source binding and every
            // citation edge, re-verifying each source revision and each upstream
            // settlement under the same write lock. Splitting these three writes
            // left a window where a source update could invalidate an empty closure
            // and the bindings would land behind it.
            let commit: ESISDatabase.InformationRetrievalCommit
            context.markPhase("bindings")
            do {
                try InformationLoop.checkCancellation()
                commit = try loop.database.recordInformationRetrieval(
                    .init(
                        demandID: demandID, stateID: demand.stateID,
                        sessionID: demand.sessionID, continuityID: demand.continuityID,
                        clientIdentityID: demand.clientIdentityID,
                        requestIdentity: requestIdentity,
                        retainingDemandID: demand.retainingDemandID,
                        query: query,
                        rootIDs: demand.rootIDs, includeChat: demand.includeChat,
                        inputDigest: demandID, payload: payload,
                        hitCount: items.count, itemIDs: items.map(\.itemID),
                        inputs: [],
                        sourceBindings: sourceBindings,
                        sourceItemScopes: sourceItemScopes,
                        citedSettlements: citedSettlements))
            } catch let error as ESISDatabase.InformationDemandError {
                func cachedIfStillCurrent() throws -> Resolution? {
                    guard let cached = try loop.cachedResolution(
                        demandID: demandID, stateID: demand.stateID,
                        sessionID: demand.sessionID, continuityID: demand.continuityID,
                        clientIdentityID: demand.clientIdentityID,
                        query: query, items: items,
                        unavailableSourceIDs: context.unavailableSources.sorted(),
                        changedSourceIDs: context.changedSources.sorted(),
                        includeChat: demand.includeChat,
                        unindexedTerms: unindexedTerms,
                        emptyReason: emptyReason,
                        candidatesExamined: context.candidatesExamined,
                        echoExcluded: context.echoExcluded)
                    else { return nil }
                    try loop.reinstateIfSuperseded(
                        demandID: demandID, demand: demand,
                        requestIdentity: requestIdentity, query: query)
                    return cached
                }
                switch error {
                case .retrievalPayloadConflict:
                    // Two identical resolves can race after both miss the cache.
                    // The writer refuses to replace the stable demand identity; a
                    // loser may reuse the winner only when the stored result
                    // matches its own current evaluation field by field.
                    guard let cached = try cachedIfStillCurrent() else { throw error }
                    return cached
                case .invalidTransition(_, let from, _)
                    where from == "ADVANCED" || from == "SUPERSEDED":
                    // A demand advanced by an earlier answer stays resolvable: the
                    // retrieval settlement is immutable and another answer may
                    // advance from the same parent. Reuse it only when the current
                    // evaluation still matches; otherwise surface the refusal.
                    // A demand superseded by a stray evaluation whose basis has
                    // come back is the same case, and is reinstated there.
                    if let cached = try cachedIfStillCurrent() { return cached }
                    throw error
                default:
                    throw error
                }
            }

            context.markPhase("settle")
            return Resolution(
                demandID: demandID, stateID: demand.stateID, reused: false,
                hits: items, inputDigest: demandID,
                resultSHA256: commit.resultSHA256,
                retrievalSettlementID: commit.retrievalSettlementID,
                itemIDs: items.map(\.itemID),
                unavailableSourceIDs: context.unavailableSources.sorted(),
                changedSourceIDs: context.changedSources.sorted(),
                unindexedTerms: unindexedTerms,
                emptyReason: emptyReason,
                candidatesExamined: context.candidatesExamined,
                echoExcluded: context.echoExcluded)
        }
    }
}
