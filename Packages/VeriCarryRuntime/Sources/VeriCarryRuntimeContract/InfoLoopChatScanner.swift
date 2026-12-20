import Foundation

extension InformationLoop {
    /// Chat information: stored messages are entries in the same space. The
    /// scope is represented by one watermark instead of one dependency per
    /// row, so a changed scope produces a different demand instead of a silent
    /// reuse. Returns the number of hashed chat scope rows.
    func scanChatSources(
        context: ResolutionContext,
        keywords: [String],
        foldedKeywords: [[UInt8]],
        firstByteBuckets: [[Int]],
        shouldReadChat: Bool,
        requestedChatSessionIDs: [String],
        questionSHA256: String,
        echoMessageIDs: Set<Int64>
    ) throws -> Int {
        context.markPhase("objects")
        var chatScopeCount = 0
        if shouldReadChat {
            // Hash the complete eligible identity/digest scope one row at a time.
            // Session identifiers remain an array in the final structured basis;
            // they are never joined with a delimiter.
            try database.forEachChatScopeRow(sessionIDs: requestedChatSessionIDs) { row in
                try InformationLoop.checkCancellation()
                guard !context.demand.excludedChatSessionIDs.contains(row.sessionID) else { return }
                guard !context.demand.excludeItemIDs.contains(row.itemID) else { return }
                chatScopeCount += 1
                context.chatScopeInputs.appendRecord("\(row.itemID)=\(row.contentSHA256)")
            }

            // Candidate message bodies are materialized one at a time. The SQL
            // predicate is still only a prefilter; the byte-level scan decides
            // whether a line can be cited.
            try database.forEachChatIndexRow(
                sessionIDs: requestedChatSessionIDs, matchingAny: keywords)
            { row in
                try InformationLoop.checkCancellation()
                guard !context.demand.excludedChatSessionIDs.contains(row.sessionID) else { return }
                guard !context.demand.excludeItemIDs.contains(row.itemID) else { return }
                context.candidatesExamined += 1
                // Echo exclusion: this turn's question is already stored as a chat row; copies of the
                // same question (same content hash) and ledger rows for the same request are not facts.
                // With a current session, only same-question rows in this session are excluded—another
                // session's records of the same question remain valid material; only owner-wide search
                // (no session) excludes the question globally.
                let isEcho = row.contentSHA256 == questionSHA256
                    || echoMessageIDs.contains(row.messageID)
                if isEcho,
                   context.demand.sessionID == nil || row.sessionID == context.demand.sessionID {
                    context.echoExcluded += 1
                    return
                }
                guard NativeSHA256.hexDigest(Data(row.content.utf8)) == row.contentSHA256
                else {
                    // A candidate whose bytes disagree with its stored digest is
                    // not an ordinary non-match. Dropping it could preserve an
                    // old empty cache result when out-of-band bytes now contain
                    // the query but the scope watermark still carries the old hash.
                    throw ESISDatabase.DatabaseError.sourceChangedWhileBeingRead(
                        path: row.itemID)
                }
                // Only matching lines are split. Splitting all candidates costs 1.17 s for 42.5 MB /
                // 1.21M lines while only 3% match, so splitting is deferred to the matched lines.
                // Line boundaries are ASCII '\n', and a cut at a boundary is always valid UTF-8,
                // so a matched line can be split afterwards without re-scanning the whole buffer.
                for (lineNo, line, byteHit) in InfoLoopTextMatcher.hitLines(
                    body: row.content, foldedKeywords: foldedKeywords,
                    buckets: firstByteBuckets) {
                    guard let snippet = InfoLoopTextMatcher.citationSnippet(
                        in: line, folded: foldedKeywords,
                        byteHit: byteHit)
                    else { continue }
                    context.appendScored(Item(
                        itemID: row.itemID, kind: "chat",
                        locator: "session:\(row.sessionID)#\(row.messageID)",
                        lineNo: lineNo, lineText: snippet.text,
                        sourceSHA256: row.contentSHA256,
                        recordedAt: row.createdAt), score: snippet.score)
                }
            }
        }

        return chatScopeCount
    }
}
