import Foundation

extension InformationLoop {
    /// Mutable evaluation scratch state for one `resolveOnce` pass.
    ///
    /// This is a reference type so the source scanners keep the original
    /// closure semantics: every scanner appends to the same scorer, input hash
    /// streams and counters. It lives for one resolution only and is not part
    /// of the public API.
    final class ResolutionContext {
        let demand: Demand
        let limit: Int
        let asksForRecentTurns: Bool
        let requiredCitationScore: Int
        let phaseObserver: ((String, Int) -> Void)?
        let phaseClock: UInt64

        var fileInputs = StreamingSHA256()
        var chatScopeInputs = StreamingSHA256()
        var turnInputs = StreamingSHA256()
        var settlementInputs = StreamingSHA256()
        var changedInputs = StreamingSHA256()
        var unavailableSources: [String] = []
        var changedSources: [String] = []
        var scored: [(item: Item, score: Int)] = []
        var candidatesExamined = 0
        var echoExcluded = 0
        var belowGateCandidates = 0

        init(
            demand: Demand, limit: Int, asksForRecentTurns: Bool,
            requiredCitationScore: Int,
            phaseObserver: ((String, Int) -> Void)?,
            phaseClock: UInt64
        ) {
            self.demand = demand
            self.limit = limit
            self.asksForRecentTurns = asksForRecentTurns
            self.requiredCitationScore = requiredCitationScore
            self.phaseObserver = phaseObserver
            self.phaseClock = phaseClock
        }

        // The stopwatch only answers which source the seconds went to; it feeds no predicate.
        func markPhase(_ name: String) {
            guard let phaseObserver else { return }
            let elapsed = DispatchTime.now().uptimeNanoseconds &- phaseClock
            phaseObserver(name, Int(elapsed / 1_000_000))
        }

        // Retain only a bounded top-K set while still scanning every source for
        // the complete demand/dependency basis. Sorting the whole candidate
        // population before prefix(limit) made a single match-heavy file able
        // to allocate millions of Item values even though at most 200 escape.
        func outranks(
            _ lhs: (item: Item, score: Int),
            _ rhs: (item: Item, score: Int)
        ) -> Bool {
            // A round-asking question wants the turns themselves; the note tier
            // below is a reading of "a judgment leads", which is the wrong
            // leader when the question never asked about a subject.
            if asksForRecentTurns {
                let lhsTurn = lhs.item.kind == "turn"
                let rhsTurn = rhs.item.kind == "turn"
                if lhsTurn != rhsTurn { return lhsTurn }
                if lhsTurn,
                   let l = InformationLoop.stampSeconds(lhs.item.recordedAt),
                   let r = InformationLoop.stampSeconds(rhs.item.recordedAt), l != r {
                    return l > r
                }
            }
            let lhsTier = InformationLoop.sourceTier(lhs.item)
            let rhsTier = InformationLoop.sourceTier(rhs.item)
            // A retrieval reader asked "what does the space say about this", so
            // among raw sources the line's own relevance decides: tier is a
            // reading of what the source *is*, and it used to bury every chat
            // line below any settlement, whatever the line said. A judgment
            // still leads — it is the space's own answer, not a candidate line.
            if demand.rankByScore {
                let lhsJudged = lhsTier < 0
                let rhsJudged = rhsTier < 0
                if lhsJudged != rhsJudged { return lhsJudged }
                if lhs.score != rhs.score { return lhs.score > rhs.score }
            }
            if lhsTier != rhsTier { return lhsTier < rhsTier }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.item.itemID != rhs.item.itemID {
                return lhs.item.itemID < rhs.item.itemID
            }
            return lhs.item.lineNo < rhs.item.lineNo
        }

        // `structural` is a different admission than `judged`: the item is not a
        // judgment, it is what the question structurally asked for (the newest
        // rounds), and its score still says how much of the question it repeats.
        func appendScored(
            _ item: Item, score: Int, judged: Bool = false, structural: Bool = false
        ) {
            guard judged || structural || score >= requiredCitationScore else {
                belowGateCandidates += 1
                return
            }
            scored.append((item, score))
            // Compact in batches to keep append overhead low. The retained
            // population never exceeds 2 * limit + 1, and final ordering is
            // identical to sorting the complete population.
            if scored.count > limit * 2 {
                scored.sort(by: outranks)
                if scored.count > limit {
                    scored.removeLast(scored.count - limit)
                }
            }
        }

        func sortScored() {
            scored.sort(by: outranks)
        }
    }
}
