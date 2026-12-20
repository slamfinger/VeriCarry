import Foundation

extension InformationLoop {
    func scanTurnSources(
        context: ResolutionContext,
        keywords: [String],
        foldedKeywords: [[UInt8]],
        shouldReadChat: Bool,
        asksForRecentTurns: Bool,
        requestedChatSessionIDs: [String],
        limit: Int
    ) throws {
        // Turn digests: one line per round saying what the round was for. They
        // are an index over chat, so they follow the same switch: a caller that
        // asked for no chat does not get chat digests either. The cited bytes
        // stay the round's own text — the digest only decides that this round
        // is worth opening.
        context.markPhase("chat")
        var turnIdentities = Set<String>()
        if shouldReadChat {
            try database.forEachTurnDigestRow(
                matchingAny: keywords,
                sessionIDs: context.demand.clientIdentityID == nil ? nil : requestedChatSessionIDs) { row in
                try InformationLoop.checkCancellation()
                let identity = "turn:\(row.sessionID)/\(row.turnIndex)"
                guard !context.demand.excludedChatSessionIDs.contains(row.sessionID) else { return }
                guard !context.demand.excludeItemIDs.contains(identity) else { return }
                turnIdentities.insert(identity)
                let digestSHA = NativeSHA256.hexDigest(Data(row.digest.utf8))
                context.turnInputs.appendRecord("\(identity)=\(digestSHA)")
                if InfoLoopTextMatcher.firstMatch(in: row.digest[...], foldedKeywords) != nil {
                    context.candidatesExamined += 1
                }
                guard let snippet = InfoLoopTextMatcher.citationSnippet(
                    in: row.digest[...], folded: foldedKeywords)
                else { return }
                context.appendScored(Item(
                    itemID: identity, kind: "turn",
                    locator: "session:\(row.sessionID)#t\(row.turnIndex)",
                    lineNo: 1, lineText: snippet.text,
                    sourceSHA256: digestSHA,
                    recordedAt: row.recordedAt), score: snippet.score)
            }
        }
        // The rounds a round-asking question asked for. Nothing in the digest
        // had to match the question: the question said "the last rounds", and
        // these are them. They enter the basis through `turnInputs` like every
        // other turn, so a newly recorded round makes a new demand.
        if asksForRecentTurns, shouldReadChat {
            try database.forEachTurnDigestRow(
                matchingAny: nil,
                sessionIDs: context.demand.clientIdentityID == nil ? nil : requestedChatSessionIDs,
                newestFirst: true, limit: limit) { row in
                try InformationLoop.checkCancellation()
                let identity = "turn:\(row.sessionID)/\(row.turnIndex)"
                guard !context.demand.excludedChatSessionIDs.contains(row.sessionID) else { return }
                guard !context.demand.excludeItemIDs.contains(identity),
                      turnIdentities.insert(identity).inserted else { return }
                let digestSHA = NativeSHA256.hexDigest(Data(row.digest.utf8))
                context.turnInputs.appendRecord("\(identity)=\(digestSHA)")
                context.appendScored(Item(
                    itemID: identity, kind: "turn",
                    locator: "session:\(row.sessionID)#t\(row.turnIndex)",
                    lineNo: 1, lineText: row.digest,
                    sourceSHA256: digestSHA,
                    recordedAt: row.recordedAt),
                    score: 0, structural: true)
            }
        }
    }
}
