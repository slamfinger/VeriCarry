import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// The product-side closed loop: ES defines a demand, IS resolves it against the
/// settled physical index and the chat store, the result is settled and bound,
/// and the advancing execution state records the settlement it was derived from.
///
/// This type composes the existing authorities; it does not add a second
/// validation path. Retrieval is digest-verified, settlement of model output
/// still goes through `SettlementAuthority`, and every write lands in the
/// same SQLite store the app already treats as authoritative.
public struct InformationLoop {

    public let database: ESISDatabase

    /// Out-of-band probe: called with (phase, elapsed ms since `resolveOnce`
    /// started) at each source boundary. It never reaches the settled payload —
    /// `Resolution` is the digest-bearing record, this is a stopwatch.
    public let phaseObserver: ((String, Int) -> Void)?

    public init(
        database: ESISDatabase,
        phaseObserver: ((String, Int) -> Void)? = nil
    ) {
        self.database = database
        self.phaseObserver = phaseObserver
    }

    // MARK: - Demand

    public struct Demand: Sendable {
        public var stateID: String?
        public var sessionID: String?
        /// Stable logical Agent thread/task identity. Unlike sessionID this
        /// survives reconnects and is supplied by legacy clients on each call.
        public var continuityID: String?
        /// Stable ES/IS namespace: owner for first-party paths, bearer digest for external MCP.
        public var clientIdentityID: String?
        /// The request this retrieval belongs to. It decides the demand's
        /// lifecycle, never what is retrievable: an identical question asked by
        /// two requests is two demands over the same shared knowledge.
        public var requestIdentity: String?
        public var query: String
        /// Empty means every registered root.
        public var rootIDs: [String]
        /// Host-file roots are owner-only unless an explicit future grant exists.
        public var includeRoots: Bool
        public var includeChat: Bool
        /// Empty means every eligible committed session in this personal space.
        public var chatSessionIDs: [String]
        /// Items that are already part of the live turn and must not be fed back
        /// as retrieved context (e.g. the user message being answered).
        public var excludeItemIDs: Set<String>
        /// Sessions whose chat rows are the live turn's own footprint. They are
        /// excluded by predicate, not by the identifier snapshot in
        /// `excludeItemIDs`: a row that commits between that snapshot and this
        /// read would otherwise enter the demand basis and make an exact repeat
        /// resolve to a different demand — the answer-reuse miss on loaded
        /// runners (P0/P1 2026-12-11).
        public var excludedChatSessionIDs: Set<String>
        public var limit: Int
        /// Retrieval ranks by how much of the question a line carries; injection
        /// ranks by what the source is. Same scan, two readers, two orders.
        public var rankByScore: Bool
        /// A demand this request has already RENDERED into a model input (the
        /// frozen injection for its occurrence). This resolve must never retire
        /// it: a tool loop re-sending one question can resolve a newer demand for
        /// the grown chat, and retiring the rendered one as SUPERSEDED would make
        /// the answer built from those bytes fail at settlement. Only a resolution
        /// no model ever saw may supersede one that was rendered.
        public var retainingDemandID: String?

        public init(stateID: String? = nil, sessionID: String? = nil,
                    continuityID: String? = nil,
                    clientIdentityID: String? = ESISDatabase.ownerNamespace,
                    requestIdentity: String? = nil, query: String,
                    rootIDs: [String] = [], includeRoots: Bool = true,
                    includeChat: Bool = true, chatSessionIDs: [String] = [],
                    excludeItemIDs: Set<String> = [],
                    excludedChatSessionIDs: Set<String> = [], limit: Int = 40,
                    rankByScore: Bool = false,
                    retainingDemandID: String? = nil) {
            self.stateID = stateID
            self.sessionID = sessionID
            self.continuityID = continuityID
            self.clientIdentityID = clientIdentityID
            self.requestIdentity = requestIdentity
            self.query = query
            self.rootIDs = rootIDs
            self.includeRoots = includeRoots
            self.includeChat = includeChat
            self.chatSessionIDs = chatSessionIDs
            self.excludeItemIDs = excludeItemIDs
            self.excludedChatSessionIDs = excludedChatSessionIDs
            self.limit = limit
            self.rankByScore = rankByScore
            self.retainingDemandID = retainingDemandID
        }
    }

    public struct Item: Codable, Equatable, Sendable {
        public let itemID: String
        public let kind: String
        public let locator: String
        public let lineNo: Int
        public let lineText: String
        public let sourceSHA256: String
        public let rootID: String?
        public let relativePath: String?
        public let sourceItemKey: String?
        public let sourceItemKeyword: String?
        /// When the underlying row was recorded, in the store's stamp form.
        /// Without it a reader cannot answer "which of these is the latest":
        /// ranking is keyword score only, so a stale line and a fresh one tie.
        public let recordedAt: String?
        /// Set only for a summary distilled from a derived consumption. The item
        /// is citable, but not as independent generation evidence.
        public let derivationType: String?
        public let sourceSettlementID: String?

        public init(itemID: String, kind: String, locator: String,
                    lineNo: Int, lineText: String, sourceSHA256: String,
                    rootID: String? = nil, relativePath: String? = nil,
                    sourceItemKey: String? = nil, sourceItemKeyword: String? = nil,
                    recordedAt: String? = nil,
                    derivationType: String? = nil,
                    sourceSettlementID: String? = nil) {
            self.itemID = itemID
            self.kind = kind
            self.locator = locator
            self.lineNo = lineNo
            self.lineText = lineText
            self.sourceSHA256 = sourceSHA256
            self.rootID = rootID
            self.relativePath = relativePath
            self.sourceItemKey = sourceItemKey
            self.sourceItemKeyword = sourceItemKeyword
            self.recordedAt = recordedAt
            self.derivationType = derivationType
            self.sourceSettlementID = sourceSettlementID
        }
    }

    /// Codable for the durable rendering-snapshot row: the
    /// frozen resolution travels with the frozen block so a warm-loaded replay
    /// settles against the retrieval the prompt was actually built from.
    public struct Resolution: Codable, Equatable, Sendable {
        public let demandID: String
        public let stateID: String?
        public let reused: Bool
        public let hits: [Item]
        public let inputDigest: String
        public let resultSHA256: String
        public let retrievalSettlementID: String
        public let itemIDs: [String]
        /// Sources that could not be opened for this call. This is transient:
        /// it is not part of the settled payload or dependency validity ledger.
        public let unavailableSourceIDs: [String]
        /// Sources whose current bytes no longer match the settled file revision.
        /// Their current value must be re-indexed/observed before being cited.
        public let changedSourceIDs: [String]
        /// Compatibility projection for callers that used the previous name.
        public var staleItemIDs: [String] { changedSourceIDs }
        /// Index miss: trigram needs 3 chars; 1–2-char terms use `LIKE` full scan.
        /// Empty = every keyword is indexed. It reports the query path, not hit quality.
        public let unindexedTerms: [String]
        /// Machine-readable reason for zero hits; empty whenever results are non-empty.
        /// Optional so decoding falls back to the reading from the current evaluation.
        public let emptyReason: String?
        public let candidatesExamined: Int?
        public let echoExcluded: Int?

        public var isEmpty: Bool { hits.isEmpty }

        public init(demandID: String, stateID: String?, reused: Bool,
                    hits: [Item], inputDigest: String, resultSHA256: String,
                    retrievalSettlementID: String, itemIDs: [String],
                    unavailableSourceIDs: [String] = [],
                    changedSourceIDs: [String] = [],
                    staleItemIDs: [String]? = nil,
                    unindexedTerms: [String] = [],
                    emptyReason: String? = nil,
                    candidatesExamined: Int? = nil,
                    echoExcluded: Int? = nil) {
            self.demandID = demandID
            self.stateID = stateID
            self.reused = reused
            self.hits = hits
            self.inputDigest = inputDigest
            self.resultSHA256 = resultSHA256
            self.retrievalSettlementID = retrievalSettlementID
            self.itemIDs = itemIDs
            self.unavailableSourceIDs = unavailableSourceIDs
            self.changedSourceIDs = staleItemIDs ?? changedSourceIDs
            self.unindexedTerms = unindexedTerms
            self.emptyReason = emptyReason
            self.candidatesExamined = candidatesExamined
            self.echoExcluded = echoExcluded
        }
    }

    private struct StoredResult: Codable {
        let schema: String
        let rankingSchema: String?
        let query: String
        let inputDigest: String
        let hitCount: Int
        let items: [Item]
        let staleItemIDs: [String]
        let includeChat: Bool
        let evaluatedAtUTC: String
        /// Optional: absent field decodes to nil; existing result digest unchanged.
        let unindexedTerms: [String]?
        let emptyReason: String?
        let candidatesExamined: Int?
        let echoExcluded: Int?
    }

    private static let resultSchema = "vericarry.information-demand/v3"
    /// v2 adds the two-term admission floor: a stored v1 result may hold a hit
    /// the current evaluator would refuse, so it must be re-evaluated, not
    /// served as a cache match.
    /// v3 serves the newest rounds first when the question asks for rounds
    /// instead of for content, so a stored v2 list can hold a different top-K.
    static let rankingSchema = "source-tier-v3"

    /// Resolve a demand against the current information space.
    ///
    /// A source can move between the read and the settlement commit. When that
    /// happens the database refuses the whole write (no result, no bindings),
    /// because a binding written after the invalidation pass would never be
    /// reached by it. The refusal is not repaired here by compensation: the
    /// request is simply re-executed against the revision that is now there.
    private static func checkCancellation() throws {
        if withUnsafeCurrentTask(body: { $0?.isCancelled ?? false }) {
            throw CancellationError()
        }
    }

    public func resolve(_ demand: Demand) throws -> Resolution {
        try Self.checkCancellation()
        var scopedDemand = demand
        // Empty means every session inside the authenticated identity space.
        // Keep that logical scope stable in the demand basis, while resolving
        // its currently authorized concrete sessions for the carrier reads.
        // Explicit session lists are intersected with the same owner boundary.
        let chatScopeIsIdentityWide =
            scopedDemand.includeChat
            && scopedDemand.clientIdentityID != nil
            && scopedDemand.chatSessionIDs.isEmpty
        if scopedDemand.includeChat, let identity = scopedDemand.clientIdentityID {
            let ownedSessions = Set(try database.chatSessionIDs(clientIdentityID: identity))
            scopedDemand.chatSessionIDs = chatScopeIsIdentityWide
                ? Array(ownedSessions)
                : scopedDemand.chatSessionIDs.filter { ownedSessions.contains($0) }
        }
        var attempt = 0
        while true {
            try Self.checkCancellation()
            do {
                return try resolveOnce(
                    scopedDemand, chatScopeIsIdentityWide: chatScopeIsIdentityWide)
            } catch let error as ESISDatabase.InformationDemandError {
                guard case .sourceRevisionChanged = error, attempt < 2 else { throw error }
                attempt += 1
            } catch let error as ESISDatabase.DatabaseError {
                // A source can be atomically replaced or edited while its bytes
                // are being read. The database refuses that read; replay the
                // complete demand against the new source, at most twice. If it
                // remains unstable, surface the typed error rather than serving
                // a partial or unverified result.
                guard case .sourceChangedWhileBeingRead = error, attempt < 2 else {
                    throw error
                }
                attempt += 1
            }
        }
    }

    private func resolveOnce(
        _ demand: Demand, chatScopeIsIdentityWide: Bool
    ) throws -> Resolution {
        try Self.checkCancellation()
        let query = demand.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = max(1, min(demand.limit, 200))
        guard !query.isEmpty else {
            return Resolution(
                demandID: "", stateID: demand.stateID, reused: false, hits: [],
                inputDigest: "", resultSHA256: "", retrievalSettlementID: "",
                itemIDs: [], staleItemIDs: [],
                emptyReason: "no_query_terms", candidatesExamined: 0, echoExcluded: 0)
        }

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

        // The stopwatch only answers which source the seconds went to; it feeds no predicate.
        let phaseClock = DispatchTime.now().uptimeNanoseconds
        func markPhase(_ name: String) {
            guard let phaseObserver else { return }
            let elapsed = DispatchTime.now().uptimeNanoseconds &- phaseClock
            phaseObserver(name, Int(elapsed / 1_000_000))
        }

        // A question can ask for rounds of a conversation rather than for a
        // fact ("read the last three rounds"). It names no content, so no term
        // of it can select a digest line; answering it means reading the newest
        // rounds in scope. Computed before the ordering below, because that
        // ordering has to know the question is not a content search.
        let asksForRecentTurns = Self.asksForRecentTurns(query)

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
                   let l = Self.stampSeconds(lhs.item.recordedAt),
                   let r = Self.stampSeconds(rhs.item.recordedAt), l != r {
                    return l > r
                }
            }
            let lhsTier = Self.sourceTier(lhs.item)
            let rhsTier = Self.sourceTier(rhs.item)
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
        let keywords = InfoLoopTextMatcher.keywords(in: query)
        // One shared term is a coincidence, not evidence of relevance. A
        // twelve-term question once injected 5.6 KB of a PDF object stream
        // because the page number `4021` matched `4021 0 obj`; the question
        // as a whole had nothing to do with it. A citation now has to carry
        // at least two of the question's terms. A one-term question keeps the
        // floor at one: there is nothing else to corroborate it with.
        //
        // The floor applies to raw line scans only. A settlement summary or a
        // project note is already a judgment; a line in a file, a chat body or
        // a turn digest is not, and one word in common there is a coincidence.
        let requiredCitationScore = keywords.count >= 2 ? 2 : 1
        var belowGateCandidates = 0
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
        // Fingerprint of this question: once the same question is stored as a chat
        // row it is an echo, not injectable external fact. Injection candidates are
        // dropped by content hash and turn ledger `question_sha256`; see chat loop below.
        let questionSHA256 = TurnDigestText.sourceSHA256(query)
        let echoMessageIDs = try database.chatEchoMessageIDs(
            questionSHA256: questionSHA256)
        // Query path: which keywords miss the trigram index (1–2 chars). It records only
        // this query's path, not demand identity; the same query's hits do not change.
        let unindexedTerms = keywords.filter { !ESISDatabase.isFTSEligible($0) }
        // Notes rank (see projectNotesMatchingAny below) and nothing else in the
        // basis observes them, so a note written between settling this demand and
        // retrying it used to leave the id unchanged while the ranking moved.
        let noteWatermark = try database.projectNoteRankingWatermark()
        // Every citation below is a line that must mention a keyword, and the
        // case-insensitive Unicode scan that decides it is the most expensive
        // thing in this function: a 38 MB chat body over 806k lines costs tens of
        // seconds with it and a fraction of a second behind the byte-level skip.
        // The skip folds ASCII only, so it is exact for
        // caseless scripts (CJK, the bulk here) and for ASCII text; the citation
        // itself is still sliced by `citationSnippet`.
        let foldedKeywords = keywords.map { Array($0.utf8).map(InfoLoopTextMatcher.foldedASCII) }
        // First-byte dispatch for the body-wide chat scan: one table lookup per
        // byte replaces a first-byte comparison per keyword per line.
        var firstByteBuckets = [[Int]](repeating: [], count: 256)
        for (i, kw) in foldedKeywords.enumerated() {
            if let first = kw.first { firstByteBuckets[Int(first)].append(i) }
        }
        let requestedRootIDs = demand.includeRoots
            ? Array(Set(demand.rootIDs)).sorted() : []
        let requestedChatSessionIDs = Array(Set(demand.chatSessionIDs)).sorted()
        // Empty arrays mean "all" to legacy carrier APIs. A scoped request with
        // no authorized sessions must therefore skip those APIs entirely.
        let shouldReadChat = demand.includeChat
            && (!requestedChatSessionIDs.isEmpty || demand.clientIdentityID == nil)
        // The demand's lifecycle identity. A retry of the same request must land
        // on the same demand; two unrelated requests without a session must not,
        // or one would supersede the other. Knowledge itself stays shared: this
        // only keys the demand row, never what is retrievable.
        let declaredRequest = demand.requestIdentity?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let requestIdentity: String
        if let declaredRequest, !declaredRequest.isEmpty {
            requestIdentity = "explicit:\(declaredRequest)"
        } else if let continuity = demand.continuityID, !continuity.isEmpty {
            requestIdentity = "continuity:\(continuity)"
        } else if let session = demand.sessionID, !session.isEmpty {
            requestIdentity = "session:\(session)"
        } else if let state = demand.stateID, !state.isEmpty {
            requestIdentity = "state:\(state)"
        } else {
            requestIdentity = "call:\(UUID().uuidString.lowercased())"
        }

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
        if demand.includeRoots {
            let adoptionMemo = ESISDatabase.RootAdoptionScanMemo()
            try database.forEachSettledFileRow(rootIDs: requestedRootIDs) { row in
                try Self.checkCancellation()
                let identity = "file:\(row.rootID)/\(row.relativePath)"
                guard !demand.excludeItemIDs.contains(identity) else { return }
                let text: String
                do {
                    text = try database.searchableFileText(row, adoptionMemo: adoptionMemo)
                } catch ESISDatabase.DatabaseError.sourceUnavailable {
                    unavailableSources.append(identity)
                    return
                } catch ESISDatabase.DatabaseError.staleExternalSource {
                    changedSources.append(identity)
                    changedInputs.appendRecord(identity)
                    return
                }
                fileInputs.appendRecord("\(identity)=\(row.digest)")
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
                        appendScored(Item(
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

        // Indexed fact bodies. `is_search_indexed` covers settlement payloads and
        // their summaries plus the same fact text (migration v58). These objects
        // rank above chat copies by source tier; closed outside identity scope.
        //
        // Judgments skip this projection: each brief generation is an object, so multi-term
        // queries evict the current one; fetch per kind, newest (`projectNotesMatchingAny`).
        markPhase("roots")
        try database.projectNotesMatchingAny(terms: keywords, limit: limit)
            .forEach { note in
                try Self.checkCancellation()
                let kind = note.kind.split(separator: "@").first.map(String.init)
                    ?? note.kind
                let locator = "note:\(kind):\(note.noteID)"
                guard !demand.excludeItemIDs.contains(locator) else { return }
                let lines = note.claim.split(
                    separator: "\n", omittingEmptySubsequences: false)
                let hits = InfoLoopTextMatcher.lineHits(
                    body: note.claim, lines: lines,
                    foldedKeywords: foldedKeywords, buckets: firstByteBuckets)
                var emitted = 0
                for (idx, line) in lines.enumerated() where !line.isEmpty {
                    guard emitted < 2, let byteHit = hits[idx] else { continue }
                    guard let snippet = InfoLoopTextMatcher.citationSnippet(
                        in: line, folded: foldedKeywords,
                        byteHit: byteHit)
                    else { continue }
                    emitted += 1
                    // A judgment is read by a person and then followed in full
                    // through `is/object`; the hit line alone usually says "是" or
                    // "不", so the line above and below ride along and `lineNo`
                    // marks where the quoted range starts.
                    let start = max(0, idx - 1)
                    let end = min(lines.count - 1, idx + 1)
                    let context = lines[start...end]
                        .filter { !$0.isEmpty }
                        .map { String($0.prefix(240)) }
                        .joined(separator: "\n")
                    appendScored(Item(
                        itemID: "object:\(note.objectID)", kind: "note",
                        locator: locator, lineNo: start + 1,
                        lineText: context.isEmpty ? snippet.text : context,
                        sourceSHA256: note.objectID,
                        recordedAt: note.recordedAt),
                                 score: snippet.score, judged: true)
                }
                // When a hit spans lines or sits in an overlong line, the quote window cannot be
                // extracted; the judgment is still emitted: it is a judgment, not an optional fact.
                if emitted == 0 {
                    let head = note.claim.split(separator: "\n")
                        .first.map(String.init) ?? note.claim
                    appendScored(Item(
                        itemID: "object:\(note.objectID)", kind: "note",
                        locator: locator, lineNo: 1,
                        lineText: String(head.prefix(240)),
                        sourceSHA256: note.objectID,
                        recordedAt: note.recordedAt), score: 1, judged: true)
                }
            }
        markPhase("notes")
        if demand.clientIdentityID == nil
            || demand.clientIdentityID == ESISDatabase.ownerNamespace {
            try database.forEachSearchableObjectRow(matchingAny: keywords) { row in
                try Self.checkCancellation()
                guard row.noteID == nil else { return }
                guard !demand.excludeItemIDs.contains("object:\(row.objectID)")
                else { return }
                candidatesExamined += 1
                // Project judgments (brief / contract / status …) are in this projection. They must
                // be cited as judgments: `kind` marks a judgment, not a plain fact; `locator`
                // gives `note_id` for `--open` back to the source; a superseded judgment is kept
                // but marked `note-superseded`, so a void judgment is not read as the current value.
                let noteKind = row.noteKind.map {
                    $0.split(separator: "@").first.map(String.init) ?? $0
                }
                let itemKind = row.noteID == nil
                    ? "object"
                    : (row.noteSuperseded ? "note-superseded" : "note")
                let itemLocator = row.noteID.map {
                    "note:\(noteKind ?? "note"):\($0)"
                } ?? "object:\(row.objectID)"
                // Line splitting is not the bottleneck: splitting 1.2k–1.5k candidates (15 MB) into
                // grapheme clusters costs ~0.1 s, while SQL accounts for 8.9 s of a 9 s query.
                // Byte-wise splitting adds a full copy and is slower, so grapheme splitting stays.
                let lines = row.content.split(
                    separator: "\n", omittingEmptySubsequences: false)
                let hits = InfoLoopTextMatcher.lineHits(
                    body: row.content, lines: lines,
                    foldedKeywords: foldedKeywords, buckets: firstByteBuckets)
                for (idx, line) in lines.enumerated() where !line.isEmpty {
                    guard let byteHit = hits[idx] else { continue }
                    guard let snippet = InfoLoopTextMatcher.citationSnippet(
                        in: line, folded: foldedKeywords,
                        byteHit: byteHit)
                    else { continue }
                    appendScored(Item(
                        itemID: "object:\(row.objectID)", kind: itemKind,
                        locator: itemLocator,
                        lineNo: idx + 1, lineText: snippet.text,
                        sourceSHA256: row.objectID,
                        recordedAt: row.createdAt),
                                score: snippet.score,
                                judged: itemKind != "object")
                }
            }
        }

        // Chat information: stored messages are entries in the same space. The
        // scope is represented by one watermark instead of one dependency per
        // row — the personal space holds thousands of committed rows, and a
        // per-row edge would append thousands of revisions on every new demand
        // while chat bytes themselves never change. The watermark still makes
        // a changed scope produce a different demand instead of a silent reuse.
        markPhase("objects")
        var chatScopeCount = 0
        if shouldReadChat {
            // Hash the complete eligible identity/digest scope one row at a time.
            // Session identifiers remain an array in the final structured basis;
            // they are never joined with a delimiter.
            try database.forEachChatScopeRow(sessionIDs: requestedChatSessionIDs) { row in
                try Self.checkCancellation()
                guard !demand.excludedChatSessionIDs.contains(row.sessionID) else { return }
                guard !demand.excludeItemIDs.contains(row.itemID) else { return }
                chatScopeCount += 1
                chatScopeInputs.appendRecord("\(row.itemID)=\(row.contentSHA256)")
            }

            // Candidate message bodies are materialized one at a time. The SQL
            // predicate is still only a prefilter; the byte-level scan decides
            // whether a line can be cited.
            try database.forEachChatIndexRow(
                sessionIDs: requestedChatSessionIDs, matchingAny: keywords)
            { row in
                try Self.checkCancellation()
                guard !demand.excludedChatSessionIDs.contains(row.sessionID) else { return }
                guard !demand.excludeItemIDs.contains(row.itemID) else { return }
                candidatesExamined += 1
                // Echo exclusion: this turn's question is already stored as a chat row; copies of the
                // same question (same content hash) and ledger rows for the same request are not facts.
                // With a current session, only same-question rows in this session are excluded—another
                // session's records of the same question remain valid material; only owner-wide search
                // (no session) excludes the question globally.
                let isEcho = row.contentSHA256 == questionSHA256
                    || echoMessageIDs.contains(row.messageID)
                if isEcho,
                   demand.sessionID == nil || row.sessionID == demand.sessionID {
                    echoExcluded += 1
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
                    appendScored(Item(
                        itemID: row.itemID, kind: "chat",
                        locator: "session:\(row.sessionID)#\(row.messageID)",
                        lineNo: lineNo, lineText: snippet.text,
                        sourceSHA256: row.contentSHA256,
                        recordedAt: row.createdAt), score: snippet.score)
                }
            }
        }

        // Turn digests: one line per round saying what the round was for. They
        // are an index over chat, so they follow the same switch: a caller that
        // asked for no chat does not get chat digests either. The cited bytes
        // stay the round's own text — the digest only decides that this round
        // is worth opening.
        markPhase("chat")
        var turnIdentities = Set<String>()
        if shouldReadChat {
            try database.forEachTurnDigestRow(
                matchingAny: keywords,
                sessionIDs: demand.clientIdentityID == nil ? nil : requestedChatSessionIDs) { row in
                try Self.checkCancellation()
                let identity = "turn:\(row.sessionID)/\(row.turnIndex)"
                guard !demand.excludedChatSessionIDs.contains(row.sessionID) else { return }
                guard !demand.excludeItemIDs.contains(identity) else { return }
                turnIdentities.insert(identity)
                let digestSHA = NativeSHA256.hexDigest(Data(row.digest.utf8))
                turnInputs.appendRecord("\(identity)=\(digestSHA)")
                if InfoLoopTextMatcher.firstMatch(in: row.digest[...], foldedKeywords) != nil {
                    candidatesExamined += 1
                }
                guard let snippet = InfoLoopTextMatcher.citationSnippet(
                    in: row.digest[...], folded: foldedKeywords)
                else { return }
                appendScored(Item(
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
                sessionIDs: demand.clientIdentityID == nil ? nil : requestedChatSessionIDs,
                newestFirst: true, limit: limit) { row in
                try Self.checkCancellation()
                let identity = "turn:\(row.sessionID)/\(row.turnIndex)"
                guard !demand.excludedChatSessionIDs.contains(row.sessionID) else { return }
                guard !demand.excludeItemIDs.contains(identity),
                      turnIdentities.insert(identity).inserted else { return }
                let digestSHA = NativeSHA256.hexDigest(Data(row.digest.utf8))
                turnInputs.appendRecord("\(identity)=\(digestSHA)")
                appendScored(Item(
                    itemID: identity, kind: "turn",
                    locator: "session:\(row.sessionID)#t\(row.turnIndex)",
                    lineNo: 1, lineText: row.digest,
                    sourceSHA256: digestSHA,
                    recordedAt: row.recordedAt),
                    score: 0, structural: true)
            }
        }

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
        markPhase("turns")
        let provenanceAffected = try database.provenanceMismatchSet()
        try database.forEachCitableSettleSummary(
            sessionID: demand.sessionID, clientIdentityID: demand.clientIdentityID) { row in
            try Self.checkCancellation()
            let identity = "settlement:\(row.settlementID)"
            guard !demand.excludeItemIDs.contains(identity) else { return }
            // A summary whose provenance no longer matches the observed bytes
            // is dropped here rather than refused at the citation edge: this
            // demand's own commit invalidates it, so citing it would turn the
            // evaluation into a self-refusal and serve a stale line besides.
            guard !provenanceAffected.contains(row.settlementID) else { return }
            settlementInputs.appendRecord("\(identity)=\(row.summarySHA256)")
            if InfoLoopTextMatcher.firstMatch(in: row.summary[...], foldedKeywords) != nil {
                candidatesExamined += 1
            }
            guard let snippet = InfoLoopTextMatcher.citationSnippet(
                in: row.summary[...], folded: foldedKeywords)
            else { return }
            appendScored(Item(
                itemID: identity, kind: "settlement",
                locator: "settlement:\(row.settlementID)#summary",
                lineNo: 1, lineText: snippet.text,
                sourceSHA256: row.summarySHA256,
                recordedAt: row.createdAt,
                derivationType: row.derivationType,
                sourceSettlementID: row.sourceSettlementID),
                        score: snippet.score, judged: true)
        }

        // Deterministic ranking: more distinct keywords first, then stable
        // identity order. The same inputs therefore always settle the same list.
        markPhase("settlements")
        scored.sort(by: outranks)
        let items = Array(scored.prefix(limit).map(\.item))
        let emptyReason = Self.emptyReason(
            hits: items, keywords: keywords,
            candidates: candidatesExamined + belowGateCandidates,
            echoExcluded: echoExcluded)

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
                "result": Self.resultSchema,
                "ranking": Self.rankingSchema,
            ],
            "query": query,
            "request_identity": requestIdentity,
            "continuity_id": demand.continuityID ?? "",
            "client_identity_id": demand.clientIdentityID ?? "",
            "limit": limit,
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
                "count": fileInputs.count,
                "sha256": fileInputs.finalizeHex(),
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
                "sha256": chatScopeInputs.finalizeHex(),
            ],
            "turn_inputs": [
                "count": turnInputs.count,
                "sha256": turnInputs.finalizeHex(),
            ],
            "settlement_inputs": [
                "count": settlementInputs.count,
                "sha256": settlementInputs.finalizeHex(),
            ],
            "changed_inputs": [
                "count": changedInputs.count,
                "sha256": changedInputs.finalizeHex(),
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
        try Self.checkCancellation()
        if let cached = try cachedResolution(
            demandID: demandID, stateID: demand.stateID, sessionID: demand.sessionID,
            continuityID: demand.continuityID, clientIdentityID: demand.clientIdentityID,
            query: query, items: items,
            unavailableSourceIDs: unavailableSources.sorted(),
            changedSourceIDs: changedSources.sorted(),
            includeChat: demand.includeChat, unindexedTerms: unindexedTerms,
            emptyReason: emptyReason, candidatesExamined: candidatesExamined,
            echoExcluded: echoExcluded) {
            try reinstateIfSuperseded(
                demandID: demandID, demand: demand,
                requestIdentity: requestIdentity, query: query)
            return cached
        }

        let evaluatedAt = Self.utcStamp(Date())
        let payload = try JSONEncoder.sorted.encode(StoredResult(
            schema: Self.resultSchema, rankingSchema: Self.rankingSchema,
            query: query, inputDigest: demandID,
            hitCount: items.count, items: items, staleItemIDs: [],
            includeChat: demand.includeChat, evaluatedAtUTC: evaluatedAt,
            unindexedTerms: unindexedTerms, emptyReason: emptyReason,
            candidatesExamined: candidatesExamined, echoExcluded: echoExcluded))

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
        markPhase("bindings")
        do {
            try Self.checkCancellation()
            commit = try database.recordInformationRetrieval(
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
                guard let cached = try cachedResolution(
                    demandID: demandID, stateID: demand.stateID,
                    sessionID: demand.sessionID, continuityID: demand.continuityID,
                    clientIdentityID: demand.clientIdentityID,
                    query: query, items: items,
                    unavailableSourceIDs: unavailableSources.sorted(),
                    changedSourceIDs: changedSources.sorted(),
                    includeChat: demand.includeChat,
                    unindexedTerms: unindexedTerms,
                    emptyReason: emptyReason,
                    candidatesExamined: candidatesExamined,
                    echoExcluded: echoExcluded)
                else { return nil }
                try reinstateIfSuperseded(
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

        markPhase("settle")
        return Resolution(
            demandID: demandID, stateID: demand.stateID, reused: false,
            hits: items, inputDigest: demandID,
            resultSHA256: commit.resultSHA256,
            retrievalSettlementID: commit.retrievalSettlementID,
            itemIDs: items.map(\.itemID),
            unavailableSourceIDs: unavailableSources.sorted(),
            changedSourceIDs: changedSources.sorted(),
            unindexedTerms: unindexedTerms,
            emptyReason: emptyReason,
            candidatesExamined: candidatesExamined,
            echoExcluded: echoExcluded)
    }

    /// The cache is only usable while it still stands for *this* evaluation.
    ///
    /// A demand id is a hash of the query basis, and the basis does not observe
    /// every way a stored result can stop being the truth — chat content can be
    /// rewritten out of band while the scope watermark stays put. Reusing on the
    /// id alone therefore answers with a result the current evaluation does not
    /// produce. The row is immutable by design (its settlement has dependants),
    /// so a divergence cannot be repaired here: it is refused, and the caller
    /// never receives the older answer.
    private func cachedResolution(
        demandID: String,
        stateID: String?,
        sessionID: String?,
        continuityID: String?,
        clientIdentityID: String?,
        query: String,
        items: [Item],
        unavailableSourceIDs: [String],
        changedSourceIDs: [String],
        includeChat: Bool,
        unindexedTerms: [String],
        emptyReason: String?,
        candidatesExamined: Int,
        echoExcluded: Int
    ) throws -> Resolution? {
        guard let row = try database.informationDemand(demandID: demandID),
              row.state == "RESOLVED" || row.state == "ADVANCED"
                || row.state == "SUPERSEDED" else {
            return nil
        }
        // SUPERSEDED is readable here too: a basis can move away and come back
        // (an external source unreadable for one evaluation, readable again the
        // next), and the row's retrieval is immutable. The caller reinstates
        // the row through `reinstateIfSuperseded` once this verification proves
        // the stored result is still what the current evaluation produces.
        // Until then it cannot be advanced: `recordInformationAdvancement`
        // refuses SUPERSEDED.
        // A row in a settled state whose payload is unreadable is not a cache
        // miss. The payload read joins `settlement_current_validity`, so it goes
        // nil both when nothing was ever settled under this id and when the
        // settlement was published and then invalidated — and invalidation does
        // not walk `information_demands.state` back from RESOLVED/ADVANCED.
        // Neither case can be settled again: the id is immutable, so the write
        // would refuse with the same error after the result had been encoded.
        // Raise it here instead, and never describe an invalidated settlement as
        // one that never existed. This does NOT avoid the evaluation: it runs
        // before this function is reached (see the note at the call site).
        guard let stored = try database.informationRetrievalPayload(demandID: demandID) else {
            if let settlementID = row.retrievalSettlementID {
                throw ESISDatabase.InformationDemandError.retrievalSettlementUnavailable(
                    settlementID)
            }
            // An advancement-only row (settlement consumption) has no retrieval
            // settlement at all; its state already forbids reopening it.
            throw ESISDatabase.InformationDemandError.invalidTransition(
                demandID: demandID, from: row.state, to: "RESOLVED")
        }
        guard row.query == query,
              row.continuityID == continuityID,
              row.clientIdentityID == clientIdentityID,
              clientIdentityID != nil || continuityID != nil || row.sessionID == sessionID,
              row.inputDigest == demandID,
              row.retrievalSettlementID == "is-retrieval:\(demandID)" else {
            throw ESISDatabase.DatabaseError.sql(
                "information-loop: cached demand metadata diverges for \(demandID)")
        }
        guard let decoded = try? JSONDecoder().decode(StoredResult.self, from: stored),
              decoded.schema == Self.resultSchema,
              decoded.inputDigest == demandID,
              decoded.query == query,
              decoded.staleItemIDs.isEmpty,
              decoded.includeChat == includeChat,
              (decoded.unindexedTerms ?? unindexedTerms) == unindexedTerms else {
            throw ESISDatabase.DatabaseError.sql(
                "information-loop: cached retrieval result diverges from current"
                    + " evaluation for demand \(demandID)")
        }
        guard Self.cachedRankingMatches(
            storedRankingSchema: decoded.rankingSchema,
            stored: decoded.items, evaluated: items),
            decoded.hitCount == decoded.items.count else {
            throw ESISDatabase.DatabaseError.sql(
                "information-loop: cached retrieval result diverges from current"
                    + " evaluation for demand \(demandID)")
        }
        return Resolution(
            demandID: demandID, stateID: stateID, reused: true,
            hits: decoded.items,
            inputDigest: demandID,
            resultSHA256: NativeSHA256.hexDigest(stored),
            retrievalSettlementID: row.retrievalSettlementID ?? "",
            itemIDs: decoded.items.map(\.itemID),
            unavailableSourceIDs: unavailableSourceIDs,
            changedSourceIDs: changedSourceIDs,
            unindexedTerms: decoded.unindexedTerms ?? unindexedTerms,
            emptyReason: decoded.emptyReason ?? emptyReason,
            candidatesExamined: decoded.candidatesExamined ?? candidatesExamined,
            echoExcluded: decoded.echoExcluded ?? echoExcluded)
    }

    /// A cached evaluation whose demand a later resolve superseded is still
    /// today's result when the basis hashes back to it. Putting the row back at
    /// the head of the question's demand chain keeps it advanceable, so the
    /// answer that will be generated from those bytes can still settle against
    /// the retrieval that produced them. Without this the turn is refused with
    /// `invalidTransition(SUPERSEDED → RESOLVED)` forever — the demand id
    /// hashes the basis, so a new request id cannot move it.
    private func reinstateIfSuperseded(
        demandID: String, demand: Demand, requestIdentity: String, query: String
    ) throws {
        guard try database.informationDemand(demandID: demandID)?.state == "SUPERSEDED"
        else { return }
        _ = try database.reinstateSupersededDemand(
            demandID: demandID, sessionID: demand.sessionID,
            continuityID: demand.continuityID,
            clientIdentityID: demand.clientIdentityID,
            requestIdentity: requestIdentity, query: query,
            retainingDemandID: demand.retainingDemandID)
    }

    /// A bounded, citable context block. Only verified line fragments are
    /// injected; source digests stay in the IS, not in the prompt.
    public func contextBlock(_ resolution: Resolution, maxCharacters: Int = 4000) -> String {
        guard !resolution.hits.isEmpty, maxCharacters > 0 else { return "" }
        var lines = [
            "[Information Space]",
            "已结算并逐条校验摘要的来源片段"
                + "（file = 注册目录定位符，object = 已索引事实本体，"
                + "chat = 已落库会话，settlement = 已结算结论）:",
        ]
        for hit in resolution.hits {
            let provenance = hit.derivationType == "DERIVED_CONSUMPTION"
                ? " [derived:"
                    + (hit.sourceSettlementID.map { "settlement:\($0)" } ?? "unknown")
                    + "]"
                : ""
            let line = "- \(hit.itemID)\(provenance):\(hit.lineNo): \(hit.lineText)"
            if lines.joined(separator: "\n").count + line.count > maxCharacters { break }
            lines.append(line)
        }
        return lines.count > 2 ? lines.joined(separator: "\n") : ""
    }

    // MARK: - Answer reuse gate

    public struct ReusableAnswer: Equatable, Sendable {
        public let text: String
        public let settlementID: String
        public let demandID: String
        public let sourceStateID: String
        public let sessionID: String
        public let query: String
        /// Payload/freshness/lineage findings that no longer block reuse. Empty
        /// when the whole settlement chain is intact. A missing record or empty
        /// content returns nil before an answer is built.
        public let riskNotices: [SettlementRiskNotice]
    }

    /// A demand is never information about itself. Exclude this question's own
    /// footprint in this session — every answered settlement summary, every
    /// matching user question row, and the assistant output produced under it —
    /// WHETHER OR NOT the turn was answered. Other sessions remain in the
    /// watermark, so genuine new information still moves the demand.
    ///
    /// The unanswered case is the tool loop: each continuation leg commits its
    /// question and narration without settling. If those rows re-entered the
    /// demand's own retrieval, every leg's candidate would drift, the frozen
    /// block would refresh and the KV prefix would cold-prefill — one frozen
    /// refresh per leg, a sub-kilobyte common prefix, and seconds of TTFT.
    /// Excluding the self-reference keeps the candidate byte-stable across legs,
    /// so the frozen block does not refresh mid-loop.
    public func answerReuseExclusions(sessionID: String, query: String) throws -> Set<String> {
        let answered = try database.answeredDemands(sessionID: sessionID, query: query)
        var excluded = Set(answered.map { "settlement:\($0.answerSettlementID)" })
        // Fail-closed integrity: an answered demand whose receipt is missing,
        // bound to another state, or carries no answer content must surface as a
        // persistence error, never silently re-enter chat rows.
        for row in answered {
            guard let receipt = try database.settlementReceipt(row.answerSettlementID) else {
                throw ESISDatabase.DatabaseError.sql(
                    "answerReuseExclusions: answered demand references a missing settlement receipt")
            }
            guard receipt.stateID == row.stateID else {
                throw ESISDatabase.DatabaseError.sql(
                    "answerReuseExclusions: demand \(row.demandID) and settlement are bound to different states")
            }
            let value = try JSONSerialization.jsonObject(with: receipt.payload)
            guard let object = value as? [String: Any],
                  let content = object["content"] as? String,
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ESISDatabase.DatabaseError.sql(
                    "answerReuseExclusions: settlement receipt has no non-empty answer content")
            }
        }

        // This session's conversation is already present in the model input.
        // Re-injecting any of its prior turns as external IS fragments creates
        // a self-retrieval loop: old Q&A and turn digests accumulate in later
        // prompts, can frame a new question as already answered, and make the
        // demand/KV prefix drift. Exclude the complete injecting-session
        // footprint; other sessions remain eligible and still move freshness.
        for row in try database.chatIndexRows(sessionIDs: [sessionID]) {
            excluded.insert(row.itemID)
        }
        // The body of these messages is also an object candidate in the retrieval
        // projection, so dropping only chat rows re-injects the same answer as object:.
        for objectID in try database.chatContentObjectIDs() {
            excluded.insert("object:\(objectID)")
        }
        try database.forEachTurnDigestRow(matchingAny: nil, sessionIDs: [sessionID]) { row in
            excluded.insert("turn:\(row.sessionID)/\(row.turnIndex)")
        }
        return excluded
    }
    /// Gate for serving a turn without a model call. A miss returns nil, which
    /// means "generate", never a fabricated answer:
    /// 1. this exact question was already ANSWERED in this information scope;
    /// 2. the answering settlement's own sealed object is intact — row present,
    ///    not MIGRATED_LEGACY, payload digest matching, answer content non-empty;
    /// 3. the retrieval settlement behind that demand is readable — its freshness
    ///    (validity, upstream closure, source movement) is reported as a risk
    ///    notice, not treated as a reason to deny a result that was produced.
    ///
    /// The retrieval demand id is deliberately NOT a condition. That id hashes
    /// the whole evaluation basis, including this session's own chat watermark
    /// and turn digests, so every turn of a live conversation computes a new one;
    /// requiring the settled answer to carry it was the KV-cache-era rule (it
    /// proved a result could leave the engine that produced it) and made reuse
    /// miss on every exact repeat of a settled question. At the IS level the
    /// answer is a semantic result: same question, same scope, preserved result.
    /// Freshness is carried by that closure — a changed source invalidates the
    /// settlement, and the reuse proceeds with the notice saying so. Invalidation
    /// flips a status; it never unsays a result (ruling A7195E7A).
    ///
    /// Producer identity is likewise NOT a condition. `producer.*` bindings are
    /// provenance, recorded for audit, and compared only when a task explicitly
    /// declares identity as a semantic dependency (P2 §5.32); the consuming
    /// model is recorded on the reuse row itself. `identity` stays in the
    /// signature because callers still carry it, not because this path reads it.
    ///
    /// `onMiss` is diagnostics only: it names the guard that returned nil so a
    /// live miss can be told apart from "nothing was ever answered". It never
    /// changes the verdict.
    public func reusableAnswer(
        sessionID: String,
        query: String,
        rootIDs: [String] = [],
        identity: SettlementIdentityBinding.Identity,
        onMiss: ((String) -> Void)? = nil
    ) throws -> ReusableAnswer? {
        guard let answered = try database.answeredDemand(
            sessionID: sessionID, query: query)
        else {
            onMiss?("no_answered_demand")
            return nil
        }
        // Root scope is part of the question, not part of the evaluation basis:
        // the same words resolved against a different root set are a different
        // question and must not borrow this answer.
        guard let answeredDemand = try database.informationDemand(
            demandID: answered.demandID)
        else {
            onMiss?("demand_row_missing")
            return nil
        }
        guard Set(answeredDemand.rootIDs ?? []) == Set(rootIDs) else {
            onMiss?("root_scope_mismatch")
            return nil
        }
        // A settled answer is a preserved result, not a status flag. The only hard
        // stops below are a missing record and empty content. Payload drift and
        // freshness are risks, not deletions: a revised payload, a changed source
        // or an invalid upstream never unsays the result, so reuse proceeds and
        // the notices ride along for the caller to report (R-42).
        guard let receipt = try database.settlementReceipt(answered.answerSettlementID)
        else {
            onMiss?("answer_settlement_missing")
            return nil
        }
        guard receipt.stateID == answered.stateID else {
            throw ESISDatabase.DatabaseError.sql(
                "reusableAnswer: demand \(answered.demandID) and settlement are bound to different states")
        }
        var riskNotices: [SettlementRiskNotice] = []
        let answerGate = try database.settlementFreshnessGate(
            settlementID: answered.answerSettlementID,
            notices: &riskNotices)
        if answerGate.refusal != nil {
            onMiss?("answer_settlement_missing")
            return nil
        }
        if let retrievalID = answered.retrievalSettlementID, !retrievalID.isEmpty {
            let retrievalGate = try database.settlementFreshnessGate(
                settlementID: retrievalID,
                notices: &riskNotices)
            if let refusal = retrievalGate.refusal {
                // The retrieval settlement is lineage, not the served result:
                // its absence is reported, never a reason to drop the answer
                // that was actually produced.
                switch refusal.kind {
                case .unknownSettlement:
                    riskNotices.append(SettlementRiskNotice(
                        code: SettlementRiskNotice.upstreamMissing,
                        settlementID: retrievalID))
                }
            }
        }
        // The answer's upstream closure already walks the retrieval settlement,
        // so the retrieval gate can report the same finding twice: once as the
        // relationship and once as the member's own state. Keep the relationship.
        riskNotices = riskNotices.reduce(into: []) { unique, notice in
            if unique.contains(notice) { return }
            let duplicate = unique.firstIndex {
                $0.settlementID == notice.settlementID && $0.detail == notice.detail
                    && $0.code != notice.code
                    && ($0.code == SettlementRiskNotice.upstreamInvalidated
                        || notice.code == SettlementRiskNotice.upstreamInvalidated)
            }
            if let duplicate {
                if notice.code == SettlementRiskNotice.upstreamInvalidated {
                    unique[duplicate] = notice
                }
                return
            }
            unique.append(notice)
        }
        guard let object = try? JSONSerialization.jsonObject(with: receipt.payload)
                as? [String: Any],
              let content = object["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            onMiss?("empty_content")
            return nil
        }
        return ReusableAnswer(
            text: content, settlementID: answered.answerSettlementID,
            demandID: answered.demandID, sourceStateID: answered.stateID,
            sessionID: sessionID, query: query, riskNotices: riskNotices)
    }

    /// Settlement binds to the demand whose Information-Space bytes were
    /// rendered into the model input. A retry of the SAME question in the SAME
    /// request can supersede that demand while the answer is still generating
    /// (the retry's retrieval commits a newer RESOLVED demand and marks the old
    /// one SUPERSEDED); the rendered demand then refuses to advance and the
    /// whole answer is discarded. When the current candidate is still RESOLVED
    /// and its retrieval content basis is byte-identical (`resultSHA256` match),
    /// re-bind the advancement to it: the answer's information basis is
    /// unchanged, only the demand row moved. Every divergence — candidate
    /// absent, also superseded, or a different result basis — fails closed to
    /// the rendered demand, preserving the historical reject. This is separate
    /// from answer reuse: reuse reads the latest published answer for the
    /// question, and its freshness is the settlement chain, not this candidate.
    /// `sameRenderedBytes` says today's retrieval renders the same block the
    /// model was given, which a replay freeze reports as "candidate unchanged".
    /// That matters because the retrieval *result* digest also carries how many
    /// candidates were examined and why the list is empty: one more chat row in
    /// scope changes it without changing a single rendered byte. Requiring the
    /// two digests to match would then keep the advancement on a demand the next
    /// exact repeat never computes, and every repeat would regenerate.
    public func settlementResolution(
        rendered: Resolution, candidate: Resolution?, sameRenderedBytes: Bool = false
    ) throws -> (resolution: Resolution, rebound: Bool) {
        guard !rendered.demandID.isEmpty, !rendered.retrievalSettlementID.isEmpty,
              let candidate, !candidate.demandID.isEmpty,
              candidate.demandID != rendered.demandID,
              try database.informationDemand(demandID: candidate.demandID)?.state == "RESOLVED"
        else { return (rendered, false) }
        let renderedState = try database.informationDemand(demandID: rendered.demandID)?.state
        // Two ways the rendered bytes are still today's bytes:
        // 1. the retry superseded the rendered demand and the result is identical;
        // 2. a replay freeze handed back an already-answered demand and the
        //    candidate renders the same block.
        let supersededRetry = renderedState == "SUPERSEDED"
            && !rendered.resultSHA256.isEmpty
            && candidate.resultSHA256 == rendered.resultSHA256
        let frozenReplay = renderedState == "ADVANCED" && sameRenderedBytes
        guard supersededRetry || frozenReplay else { return (rendered, false) }
        return (candidate, true)
    }

    // MARK: - Query terms

    /// The question carried inside an agent request.
    ///
    /// Agent clients prepend their own envelope to the user turn — skills list,
    /// memory index, date — inside tagged blocks. A real managed request carries
    /// a trailing user message of 16k+ bytes whose actual question is its last
    /// line; term extraction off the front reads the envelope's opening tokens
    /// ("system", "reminder", "following", "skills", …) and the question's own
    /// subject never contributes a term. The envelope is not information: it
    /// repeats on every turn of every session.
    ///
    /// Removal is by block, not by position, so a client that appends its
    /// envelope after the question is handled the same way. An unclosed block
    /// drops its tail, which is what the observed envelope does when truncated.
    public static func retrievalQuery(from text: String) -> String {
        let stripped = envelopeStripped(text)
        return stripped.isEmpty
            ? text.trimmingCharacters(in: .whitespacesAndNewlines) : stripped
    }

    /// The question left after stripping client envelope blocks, with NO fallback.
    /// Empty means the message is pure envelope — a tool-loop continuation reminder
    /// (system-reminder / user_info / environment_context), not an information need.
    /// Callers use this to retarget a continuation back to the genuine question
    /// instead of fabricating a demand from the envelope.
    /// See docs/decisions/ADR_IS_RENDERING_KV_DECOUPLING_20261121.md.
    public static func envelopeStripped(_ text: String) -> String {
        var out = text
        for tag in ["system-reminder", "user_info", "environment_context"] {
            out = removingBlock(tag: tag, from: out)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func removingBlock(tag: String, from text: String) -> String {
        var out = text
        while let open = out.range(of: "<\(tag)", options: .caseInsensitive) {
            guard
                let close = out.range(
                    of: "</\(tag)>", options: .caseInsensitive,
                    range: open.lowerBound..<out.endIndex)
            else {
                out.removeSubrange(open.lowerBound..<out.endIndex)
                break
            }
            out.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return out
    }

    /// True when the question asks which rounds are there, not what a round
    /// said. Both halves are needed: a subject word alone ("this session
    /// failed") is a content question that happens to mention a conversation.
    static func asksForRecentTurns(_ query: String) -> Bool {
        let folded = query.lowercased()
        return SegmentationTables.turnSubjects.contains { folded.contains($0) }
            && SegmentationTables.turnRecency.contains { folded.contains($0) }
    }

    /// The store's stamp is seconds since the reference date, written as text.
    /// Comparing those as strings is wrong across a digit count, so they are
    /// read as numbers; an unreadable stamp loses ties rather than ordering.
    static func stampSeconds(_ stamp: String?) -> Double? {
        stamp.flatMap(Double.init)
    }

    /// Fact bodies rank above settlement conclusions, conclusions above chat
    /// summaries. Negative settlements and their fact-body projections rank after
    /// positive facts but still above turn/chat: "it is indeed absent" is an
    /// authoritative conclusion, and sinking it below chat echo hides the answer.
    private static func sourceTier(_ item: Item) -> Int {
        if (item.kind == "settlement" || item.kind == "object"),
           isNegativeFinding(item.lineText) {
            return 2
        }
        switch item.kind {
        // A settled project decision ranks ahead of every raw fact.
        case "note", "note-superseded": return -1
        case "object", "file": return 0
        case "settlement": return 1
        case "turn": return 3
        default: return 4
        }
    }

    private static func isNegativeFinding(_ text: String) -> Bool {
        let folded = text.lowercased()
        return ["未提供", "未找到", "无法确认", "未在注入资料中给出", "没有给出"]
            .contains { folded.contains($0) }
    }

    // Ranking versions may change top-K membership; older immutable results stay authoritative.
    static func cachedRankingMatches(
        storedRankingSchema: String?, stored: [Item], evaluated: [Item]
    ) -> Bool {
        storedRankingSchema != Self.rankingSchema || stored == evaluated
    }

    /// Explainable cause of a zero-hit result; empty means hits (or no failure).
    /// - no_query_terms: the query left no usable terms.
    /// - all_candidates_were_echoes: every hit is a chat echo of this turn's query.
    /// - no_index: the scope holds no searchable source or candidate.
    /// - below_score_threshold: candidates exist but none clears the citation window.
    static func emptyReason(
        hits: [Item], keywords: [String], candidates: Int, echoExcluded: Int
    ) -> String? {
        guard hits.isEmpty else { return nil }
        guard !keywords.isEmpty else { return "no_query_terms" }
        if candidates > 0, candidates == echoExcluded {
            return "all_candidates_were_echoes"
        }
        if candidates == 0 { return "no_index" }
        return "below_score_threshold"
    }


    // MARK: - Advancement

    public struct TurnSettlement: Equatable, Sendable {
        public let settlementID: String
        /// The execution state the settlement belongs to. On an idempotent reuse
        /// this is the existing state: the requested state was never created,
        /// because a replay must not manufacture a second execution.
        public let stateID: String
        public let advancementID: String
        public let reused: Bool
    }

    /// The contract used for a chat turn: the whole generated message is the
    /// result. It declares structure, not semantics — the gate still normalizes
    /// and rejects empty output, and the payload is digest-sealed.
    public static let chatResultContractJSON = Data("""
    {"schema_version":"vericarry.result-contract/v1",\
    "fields":{"content":{"pattern":"(?s)^([\\\\s\\\\S]+)$","capture_group":1,\
    "type":"string","normalize":"trim","nonempty":true}},\
    "constraints":[]}
    """.utf8)

    /// Settle a model turn, create its execution state, and record the
    /// advancement — one authoritative transaction. `resolution` may be nil when
    /// the turn ran without retrieved information. `summaryQuery` is the demand
    /// text this turn answered: it is recorded with the post-settlement summary
    /// so a later demand can find the distilled conclusion.
    ///
    /// `sourceIdentity` and `operationKey` are forwarded to the common
    /// settlement entrance: a replay of the same declared submission returns the
    /// existing settlement instead of creating a second one, and no demand is
    /// advanced twice.
    @discardableResult
    public func settleTurn(
        generatedText: String,
        resolution: Resolution?,
        stateID: String,
        parentStateID: String?,
        position: Int,
        modelIdentity: String,
        identity: SettlementIdentityBinding.Identity,
        sessionID: String?,
        clientIdentityID: String? = ESISDatabase.ownerNamespace,
        summaryQuery: String? = nil,
        actions: [String] = ["generate"],
        contractJSON: Data? = nil,
        declaredDependencies: [ESISDatabase.DeclaredDependency] = [],
        sourceIdentity: ESISDatabase.DeclaredSourceIdentity? = nil,
        operationKey: String? = nil,
        settledAt: Date = Date(),
        chatTurn: ESISDatabase.ChatTurnCommit? = nil
    ) throws -> TurnSettlement {
        let settled = try SettlementAuthority.authorize(
            generatedText: generatedText,
            contractJSON: contractJSON ?? Self.chatResultContractJSON,
            verifiedBindings: [:],
            settledAt: settledAt)
        let content = Self.content(of: settled)

        let advanced = resolution.flatMap { res -> ESISDatabase.InformationAdvancementPlan? in
            guard !res.demandID.isEmpty, !res.retrievalSettlementID.isEmpty else { return nil }
            return .init(
                demandID: res.demandID, stateID: stateID,
                retrievalSettlementID: res.retrievalSettlementID,
                actions: actions, result: settled.validatedPayload)
        }
        let commit = try database.recordNativeSettleWithIDAndAdv(
            settled,
            stateID: stateID,
            identity: identity,
            childState: .init(
                id: stateID, parentID: parentStateID, modelIdentity: modelIdentity,
                position: position, continuationID: UUID().uuidString,
                anchor: settled.payloadDigest, createdAt: settledAt,
                nextInput: content),
            advancement: advanced,
            declaredDependencies: declaredDependencies,
            sourceIdentity: sourceIdentity,
            operationKey: operationKey,
            chatTurn: chatTurn,
            chatSessionID: sessionID,
            chatModelIdentity: modelIdentity,
            clientIdentityID: clientIdentityID)
        // Post-settlement distillation: a separate, additive write. The
        // settlement above is already durable, so a summary failure never
        // invalidates the settled result. A reused settlement already has its
        // summary from the original settle; it is healed only when missing, so
        // a replay never rewrites the original distillation.
        let settlementUUID = commit.settlementID.uuidString
        let hasSummary = (try? database.settlementSummary(settlementID: settlementUUID))
            .flatMap { $0 } != nil
        if !commit.reused || !hasSummary {
            _ = try? database.recordSettlementSummary(
                settlementID: settlementUUID,
                sessionID: sessionID,
                query: summaryQuery ?? "",
                settledAt: settledAt)
        }
        return TurnSettlement(
            settlementID: settlementUUID,
            stateID: commit.stateID,
            advancementID: commit.advancementID ?? "",
            reused: commit.reused)
    }

    static func content(of settled: SettlementAuthority.SettledResult) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: settled.validatedPayload)
            as? [String: Any] else { return "" }
        if let direct = obj["content"] as? String { return direct }
        return ""
    }

    private static func utcStamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

#if canImport(CryptoKit)
private struct StreamingSHA256 {
    private var hasher = SHA256()
    private(set) var count = 0

    /// Fixed-width big-endian byte length followed by the exact UTF-8 record.
    /// Unlike newline joining, this encoding is injective even when a source
    /// identity itself contains LF or other separator characters.
    mutating func appendRecord(_ value: String) {
        let bytes = Data(value.utf8)
        var byteCount = UInt64(bytes.count).bigEndian
        let lengthPrefix = withUnsafeBytes(of: &byteCount) { Data($0) }
        hasher.update(data: lengthPrefix)
        hasher.update(data: bytes)
        count += 1
    }

    mutating func finalizeHex() -> String {
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", Int($0)) }.joined()
    }
}
#endif

#if !canImport(CryptoKit)
// shortcut: records are buffered for the portable digest; replace if Windows profiling shows excess memory.
private struct StreamingSHA256 {
    private var data = Data()
    private(set) var count = 0

    mutating func appendRecord(_ value: String) {
        let bytes = Data(value.utf8)
        var byteCount = UInt64(bytes.count).bigEndian
        data.append(withUnsafeBytes(of: &byteCount) { Data($0) })
        data.append(bytes)
        count += 1
    }

    mutating func finalizeHex() -> String {
        NativeSHA256.hexDigest(data)
    }
}
#endif

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
