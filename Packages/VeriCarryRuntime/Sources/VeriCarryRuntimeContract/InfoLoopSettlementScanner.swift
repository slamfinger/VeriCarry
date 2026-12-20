import Foundation

extension InformationLoop {
    func scanSettlementSources(
        context: ResolutionContext,
        keywords: [String],
        foldedKeywords: [[UInt8]]
    ) throws {
        // Settled conclusions: the distilled summary of a still-valid settlement
        // is information in its own right. This is how a later execution state
        // reuses an earlier result without re-reading the sources it came from;
        // invalidated or retrieval-only settlements are never citable here.
        // Every valid model-produced summary participates in the basis. Stream
        // without the legacy 200-row snapshot cap so an older matching conclusion
        // cannot disappear merely because newer summaries were added.
        // Provenance is one snapshot for the whole stream, not one upstream
        // closure + latest-event aggregation per summary: the affected set is
        // the exact complement of the per-summary check (contract anchor
        // testProvenanceAffectedSetMatchesPerSummaryCheck). The snapshot is
        // taken just before the stream; a source that changes while the stream
        // is read still surfaces through the demand's sourceRevisionChanged /
        // sourceChangedWhileBeingRead retries.
        context.markPhase("turns")
        let provenanceAffected = try database.provenanceMismatchSet()
        try database.forEachCitableSettleSummary(
            sessionID: context.demand.sessionID, clientIdentityID: context.demand.clientIdentityID) { row in
            try InformationLoop.checkCancellation()
            let identity = "settlement:\(row.settlementID)"
            guard !context.demand.excludeItemIDs.contains(identity) else { return }
            // A summary whose provenance no longer matches the observed bytes
            // is dropped here rather than refused at the citation edge: this
            // demand's own commit invalidates it, so citing it would turn the
            // evaluation into a self-refusal and serve a stale line besides.
            guard !provenanceAffected.contains(row.settlementID) else { return }
            context.settlementInputs.appendRecord("\(identity)=\(row.summarySHA256)")
            if InfoLoopTextMatcher.firstMatch(in: row.summary[...], foldedKeywords) != nil {
                context.candidatesExamined += 1
            }
            guard let snippet = InfoLoopTextMatcher.citationSnippet(
                in: row.summary[...], folded: foldedKeywords)
            else { return }
            context.appendScored(Item(
                itemID: identity, kind: "settlement",
                locator: "settlement:\(row.settlementID)#summary",
                lineNo: 1, lineText: snippet.text,
                sourceSHA256: row.summarySHA256,
                recordedAt: row.createdAt,
                derivationType: row.derivationType,
                sourceSettlementID: row.sourceSettlementID),
                        score: snippet.score, judged: true)
        }
    }
}
