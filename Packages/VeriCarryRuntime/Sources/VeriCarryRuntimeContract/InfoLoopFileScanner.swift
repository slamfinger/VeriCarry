import Foundation

extension InformationLoop {
    /// Physical information: read one settled locator at a time, verify its
    /// digest, and fold the complete source basis without retaining all rows.
    func scanFileSources(
        context: ResolutionContext,
        keywords: [String],
        foldedKeywords: [[UInt8]],
        requestedRootIDs: [String]
    ) throws -> [ESISDatabase.SourceItemScopeObservation] {
        // Item identity is scoped to this complete query keyword set, not
        // to the subset that happens to survive in an individual snippet. That
        // lets a verified re-read observe when an earlier item is no longer present.
        let sourceItemKeywordData = try JSONSerialization.data(
            withJSONObject: keywords.sorted(),
            options: [.sortedKeys, .withoutEscapingSlashes])
        let sourceItemKeywordJSON = String(
            decoding: sourceItemKeywordData, as: UTF8.self)
        let sourceItemKeywordIdentity = NativeSHA256.hexDigest(sourceItemKeywordData)
        // Ordinals disambiguate repeated matches for the same keyword scope in one source.
        var sourceItemOccurrences: [String: Int] = [:]
        var sourceItemScopes: [ESISDatabase.SourceItemScopeObservation] = []

        // Physical information: read one settled locator at a time, verify its
        // digest, and fold the complete source basis without retaining all rows.
        if context.demand.includeRoots {
            let adoptionMemo = ESISDatabase.RootAdoptionScanMemo()
            try database.forEachSettledFileRow(rootIDs: requestedRootIDs) { row in
                try InformationLoop.checkCancellation()
                let identity = "file:\(row.rootID)/\(row.relativePath)"
                guard !context.demand.excludeItemIDs.contains(identity) else { return }
                let text: String
                do {
                    text = try database.searchableFileText(row, adoptionMemo: adoptionMemo)
                } catch ESISDatabase.DatabaseError.sourceUnavailable {
                    context.unavailableSources.append(identity)
                    return
                } catch ESISDatabase.DatabaseError.staleExternalSource {
                    context.changedSources.append(identity)
                    context.changedInputs.appendRecord(identity)
                    return
                }
                context.fileInputs.appendRecord("\(identity)=\(row.digest)")
                var presentItemKeys: [String] = []
                // One byte scan over the whole file decides whether any item in
                // this keyword scope is present. A successful read with zero
                // matches is meaningful; unlike a missing/unavailable read it
                // can establish item absence in the write transaction.
                if InfoLoopTextMatcher.firstMatch(in: text[...], foldedKeywords) != nil {
                    for (idx, line) in text.split(
                        separator: "\n", omittingEmptySubsequences: false)
                        .enumerated()
                    where !line.isEmpty {
                        guard let snippet = InfoLoopTextMatcher.citationSnippet(
                            in: line, folded: foldedKeywords)
                        else { continue }
                        let occurrenceScope = NativeSHA256.hexDigest(Data(
                            "\(row.rootID)\n\(row.relativePath)\n\(sourceItemKeywordIdentity)".utf8))
                        let occurrence = sourceItemOccurrences[occurrenceScope, default: 0]
                        sourceItemOccurrences[occurrenceScope] = occurrence + 1
                        let itemKey = "scope-v2:\(sourceItemKeywordIdentity):\(occurrence)"
                        presentItemKeys.append(itemKey)
                        context.appendScored(Item(
                            itemID: identity, kind: "file", locator: identity,
                            lineNo: idx + 1, lineText: snippet.text,
                            sourceSHA256: row.digest,
                            rootID: row.rootID, relativePath: row.relativePath,
                            sourceItemKey: itemKey,
                            sourceItemKeyword: sourceItemKeywordJSON), score: snippet.score)
                    }
                }
                sourceItemScopes.append(.init(
                    rootID: row.rootID, relativePath: row.relativePath,
                    expectedDigest: row.digest,
                    keywordIdentity: sourceItemKeywordIdentity,
                    itemKeyword: sourceItemKeywordJSON,
                    presentItemKeys: presentItemKeys))
            }
        }
        return sourceItemScopes
    }
}
