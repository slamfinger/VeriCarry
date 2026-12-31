import Foundation
import VeriCarryRuntimeContract

/// Form ② compactor producer — DECOUPLED from the rendering policy
/// (`HTTPServer.digestSubstitutedMessages`) and from the engine/KV handling.
/// Pure function: settled digests in, one bounded brief string out. Swap the
/// producer here for a model-synthesized judgment brief (quality upgrade)
/// without touching the rendering gate, the ledger, or KV handling.
/// ADR_TOKEN_PREFIX_REUSE_20261122 · model-agnostic · research arm.
enum DigestPrefixCompaction {
    enum TriggerPolicy: String, CaseIterable {
        case legacy
        case turnFirst = "turn-first"
        case charFloor3 = "char-floor-3"
    }

    /// The brief is the cold-rebuild point, so compaction happens at checkpoints,
    /// NOT every turn. The decision is a pure function of rendered turn sizes and
    /// thresholds, hence deterministic and cross-process reproducible (no mutable
    /// boundary state). A rendered turn is what remains after digest substitution
    /// and element folding: its question, one pointer per folded element, and the
    /// digest header — never the raw tool-leg bytes. It walks the eligible turns
    /// placing a checkpoint whenever accumulated rendered chars reach
    /// `triggerChars` OR turns reach `triggerTurns` (first to hit), and returns
    /// the LAST checkpoint index B (0 = none yet).
    /// Between checkpoints B is fixed and the raw tail appends, so the engine
    /// message-prefix gate passes (append-only reuse); at a checkpoint B jumps and
    /// the bounded brief prefix cold-rebuilds once, amortized over the interval.
    /// Checkpoint size is the turn/token choice that keeps the inter-checkpoint
    /// prefix's predicted cold prefill under a deadline; failure or a coverage gap
    /// stays fail-open. A threshold <= 0 disables that trigger; both <= 0 => never
    /// compact. `legacy` keeps first-to-hit behavior; opt-in policies can disable
    /// the char trigger or require a three-turn floor before it may fire.
    static func boundary(
        turnChars: [Int], triggerChars: Int, triggerTurns: Int,
        policy: TriggerPolicy = .legacy
    ) -> Int {
        guard triggerChars > 0 || triggerTurns > 0 else { return 0 }
        var last = 0, chars = 0, turns = 0
        for (i, size) in turnChars.enumerated() {
            chars += size
            turns += 1
            let charTrigger: Bool
            switch policy {
            case .legacy:
                charTrigger = triggerChars > 0 && chars >= triggerChars
            case .turnFirst:
                charTrigger = false
            case .charFloor3:
                charTrigger = triggerChars > 0 && chars >= triggerChars && turns >= 3
            }
            if charTrigger || (triggerTurns > 0 && turns >= triggerTurns) {
                last = i + 1
                chars = 0
                turns = 0
            }
        }
        return last
    }

    /// Deterministic extractive compactor — join digests, hard-cap to a char
    /// budget. Bounds the prefix regardless of depth.
    ///
    /// Key-anchored: prefix-only truncation keeps the first ~budget chars and drops
    /// later digests, so late-turn precise keys vanish from the rendered prefix.
    /// The digest chain carries those keys verbatim. When truncation would drop
    /// digests, the verbatim fact tokens (codes / grades / numbers+unit) of ALL
    /// digests are tried first as a key anchor, then the remaining budget is
    /// filled with the narrative prefix. The anchor is sealed at whole-token
    /// seams and its budget is finite (a grouped brief gives it half the total),
    /// so with more facts than fit the tail tokens are OMITTED whole, never cut
    /// mid-token. The label means "every token shown is verbatim", not "every
    /// fact was kept": how many of a turn's facts survived into its digest is
    /// measured by `TurnMemoryAccount` (anchorKept < anchorTotal), and what the
    /// digest dropped is still recoverable from IS. Only narrative prose is
    /// lossy in the brief. A model-synthesized judgment brief remains the
    /// quality upgrade arm.
    static func brief(
        _ digests: [(turnIndex: Int, digest: String)], budgetChars: Int
    ) -> String {
        brief(digests.map { (turnIndex: $0.turnIndex, digest: $0.digest, group: nil) },
              budgetChars: budgetChars)
    }

    /// Production entry point for the triage brief.
    ///
    /// Grouping: **never create one item per digest row**. Time-consecutive rounds
    /// with the same mid-screen landing point (`group`) merge into one sub-item
    /// `t3–t9: …`; nil-`group` rounds stand alone. The brief only indexes whether
    /// to dig further, so the budget is an evenly split hard cap, not summary length:
    /// heads, newlines and the anchor line are paid out of it before the item texts
    /// get their share, and a budget too small for that framing falls back to the
    /// ungrouped form instead of overrunning.
    ///
    /// With no grouping information (`turn_semantics` not yet written), fall back to
    /// one full concatenation + global fact anchor + narrative prefix; the result is
    /// deterministic and byte-identical, and the prefix is never recomputed.
    static func brief(
        _ digests: [(turnIndex: Int, digest: String, group: String?)], budgetChars: Int
    ) -> String {
        guard digests.contains(where: { $0.group != nil }) else {
            return legacyBrief(digests.map { (turnIndex: $0.turnIndex, digest: $0.digest) },
                               budgetChars: budgetChars)
        }
        guard budgetChars > 0 else {
            // Budget <= 0 means no cap; the grouping path preserves that meaning.
            return digests.map { "t\($0.turnIndex): \($0.digest)" }.joined(separator: "\n")
        }
        let items = subitems(digests)
        guard !items.isEmpty else { return "" }
        let anchor = factAnchor(digests.map(\.digest))
        let boundedAnchor = anchorLine(anchor, budget: budgetChars / 2)
        // The budget is a hard cap for the whole brief, so the heads and the
        // newlines pay out of it before the item texts get their even share.
        // (The old flat 60-Character floor ignored the total: enough groups
        // carried the brief past `budgetChars`.)
        let heads = items.map { item in
            item.first == item.last
                ? "t\(item.first): " : "t\(item.first)–t\(item.last): "
        }
        let overhead = heads.reduce(0) { $0 + $1.count } + max(0, items.count - 1)
        let share = (budgetChars - boundedAnchor.count - overhead) / items.count
        guard share >= 1 else {
            // Too tight for the grouped framing: the ungrouped form pays no
            // per-item head and still fits the budget.
            return legacyBrief(digests.map { (turnIndex: $0.turnIndex, digest: $0.digest) },
                               budgetChars: budgetChars)
        }
        let body = zip(items, heads).map { item, head in
            head + squeeze(deduped(item.digests), budget: share)
        }.joined(separator: "\n")
        return boundedAnchor + body
    }

    /// Exact repeats only. A round that adds nothing new (a bare "continue", a repeated
    /// receipt) must not spend the group's budget twice; near-duplicates need a
    /// similarity measure this layer does not have, and inventing one here would
    /// make the brief non-recomputable.
    private static func deduped(_ digests: [String]) -> String {
        var seen = Set<String>()
        var kept: [String] = []
        for digest in digests {
            let trimmed = digest.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            kept.append(trimmed)
        }
        return kept.joined(separator: " ")
    }

    private static func subitems(
        _ digests: [(turnIndex: Int, digest: String, group: String?)]
    ) -> [(first: Int, last: Int, digests: [String])] {
        var items: [(key: String?, first: Int, last: Int, digests: [String])] = []
        for entry in digests {
            // A turn without a digest is skipped by the caller, so the same
            // group can reappear after a gap; `t1–t3` must not claim t2.
            if let key = entry.group, let index = items.indices.last,
               items[index].key == key, entry.turnIndex == items[index].last + 1 {
                items[index].last = entry.turnIndex
                items[index].digests.append(entry.digest)
            } else {
                items.append((entry.group, entry.turnIndex, entry.turnIndex, [entry.digest]))
            }
        }
        return items.map { (first: $0.first, last: $0.last, digests: $0.digests) }
    }

    /// The anchor line, sealed to `budget` Characters at whole-token seams.
    /// Cutting inside a token printed a different fact (`155℃` → `15`) under a
    /// label that calls the tokens verbatim; a token that does not fit whole is
    /// left out whole — and so is every token after it, because the anchor is a
    /// prefix rather than a best-fit selection. A tight budget therefore drops
    /// facts; the per-turn count of what a digest kept vs. offered is
    /// `TurnMemoryAccount.Counts.anchorKept/anchorTotal`, not this line.
    private static func anchorLine(_ anchor: String, budget: Int) -> String {
        guard !anchor.isEmpty, budget > 0 else { return "" }
        let label = "事实锚点（逐字保留）："
        var line = label
        var room = budget - label.count - 1 // the trailing newline
        guard room >= 0 else { return "" }
        for token in anchor.split(separator: "、") {
            let spacing = line.count == label.count ? 0 : 1
            let width = token.count + spacing
            if width > room { break }
            if spacing == 1 { line += "、" }
            line += token
            room -= width
        }
        return line.count > label.count ? line + "\n" : ""
    }

    /// Per-item trim: keep both ends and mark the elision.
    ///
    /// A round's conclusion usually sits at its tail ("so change X to Y") and the
    /// next round cites it there, so a head-only cut drops the part the reader
    /// came for. The fact anchor still carries exact tokens; what this keeps is
    /// the sentence shape at both ends.
    private static func squeeze(_ text: String, budget: Int) -> String {
        guard budget > 0, text.count > budget else { return text }
        guard budget > 3 else { return String(text.prefix(max(0, budget - 1))) + "…" }
        let room = budget - 1
        let head = room * 2 / 3
        return String(text.prefix(head)) + "…" + String(text.suffix(room - head))
    }

    /// No-semantics fallback: deterministic, recomputable, byte-identical to ungrouped.
    private static func legacyBrief(
        _ digests: [(turnIndex: Int, digest: String)], budgetChars: Int
    ) -> String {
        let joined = digests
            .map { "t\($0.turnIndex): \($0.digest)" }
            .joined(separator: "\n")
        guard joined.count > budgetChars, budgetChars > 0 else { return joined }
        let anchor = factAnchor(digests.map { $0.digest })
        // Facts ride the anchor before any narrative, but the anchor itself
        // stays within budget so the prefix bound holds even in the degenerate
        // many-facts case — the tokens that no longer fit are omitted whole.
        let boundedAnchor = anchorLine(anchor, budget: budgetChars)
        let narrativeBudget = max(0, budgetChars - boundedAnchor.count)
        let narrative = narrativeBudget == 0
            ? "" : squeeze(joined, budget: narrativeBudget)
        return boundedAnchor + narrative
    }

    static func briefPreservingSources(
        _ digests: [(turnIndex: Int, digest: String, group: String?)],
        sourceBlocks: [String], budgetChars: Int
    ) -> String? {
        guard !sourceBlocks.isEmpty, budgetChars > 0 else { return nil }
        // Carry what fits instead of refusing the whole brief. Refusing sent the
        // longest sessions — the ones compaction exists for — back to the per-turn
        // chain, so the mechanism was off exactly when it mattered. Blocks fill
        // from the newest end: the compacted range is the far past, and the end of
        // it is what the next step is most likely to reopen. A block that does not
        // fit is squeezed, not dropped; a squeezed quote can lose the fact tokens
        // inside it, which the anchor line below re-carries verbatim while its
        // own budget allows (beyond that the token is omitted, as in every
        // anchor).
        var carried: [String] = []
        var carriedOriginals = Set<String>()
        var used = 0
        for block in sourceBlocks.reversed() {
            let separator = carried.isEmpty ? 0 : 1
            if used + separator + block.count <= budgetChars {
                carried.append(block)
                carriedOriginals.insert(block)
                used += separator + block.count
                continue
            }
            let room = budgetChars - used - separator
            if room > 8 {
                carried.append(squeeze(block, budget: room))
                carriedOriginals.insert(block)
            }
            break
        }
        guard !carried.isEmpty else { return nil }
        let preserved = carried.reversed().joined(separator: "\n")
        let remaining = budgetChars - preserved.count
        guard remaining > 0 else { return preserved }
        let narrativeDigests = digests.map { item -> (turnIndex: Int, digest: String, group: String?) in
            guard let source = sourceBlocks.first(where: {
                carriedOriginals.contains($0) && item.digest.hasSuffix($0)
            }) else {
                return item
            }
            var narrative = String(item.digest.dropLast(source.count))
            if narrative.hasSuffix("\n") { narrative.removeLast() }
            return (turnIndex: item.turnIndex, digest: narrative, group: item.group)
        }
        let narrative = remaining <= 2
            ? ""
            : brief(narrativeDigests, budgetChars: remaining - 2)
        return narrative.isEmpty ? preserved : preserved + "\n" + narrative
    }

    static func briefPreservingSources(
        _ digests: [(turnIndex: Int, digest: String)],
        sourceBlocks: [String], budgetChars: Int
    ) -> String? {
        briefPreservingSources(
            digests.map { (turnIndex: $0.turnIndex, digest: $0.digest, group: nil) },
            sourceBlocks: sourceBlocks, budgetChars: budgetChars)
    }

    /// Verbatim fact tokens from all digests, deduped, first-occurrence order.
    /// Semantic relations precede their components so a range, version or
    /// quantity is not split into misleading bare numbers.
    private static let factNumber = #"\d+(?:\.\d+)?"#
    private static let factVersion = #"\d+(?:\.\d+)*"#
    private static let factIdentifier = #"[A-Za-z0-9]+(?:-[A-Za-z0-9]+)+"#
    private static let factUnit = #"(?:m³/s|m³/h|kg/m³|km/h|m/s|kWh|MPa|kPa|kN|kW|MW|kVA|mA|kV|Hz|ms|min|km|cm|mm|µm|nm|kg|mL|m²|m³|km²|°C|℃|万元|亿元|公里|千米|厘米|毫米|分钟|小时|公斤|千克|吨|米|天|年|月|日|项|卷|次|个|台|座|处|人|元|度|%|‰|h|d|m|g|t|L|V)"#
    private static let factQuantity = factNumber + #"(?:\s*"# + factUnit + #")?"#
    private static let factPattern = try! NSRegularExpression(
        pattern: factIdentifier + #"\s*版本\s*"# + factVersion
            + "|" + #"版本\s*"# + factVersion
            + "|" + factQuantity + #"\s*(?:[–—~～]|至|到)\s*"# + factQuantity
            + "|" + #"[A-Za-z]+-[A-Za-z0-9][A-Za-z0-9-]*"#
            + "|" + #"[A-Za-z]+\d+[A-Za-z0-9-]*"#
            + "|" + factQuantity
            + "|" + factNumber)

    /// Verbatim fact tokens in first-occurrence order, one copy each. The brief and
    /// the memory accounting read this one list, so "facts kept" means the same thing
    /// in both places.
    static func facts(in text: String) -> [String] {
        var seen = Set<String>()
        var found: [String] = []
        let range = NSRange(text.startIndex..., in: text)
        for match in factPattern.matches(in: text, range: range) {
            guard let r = Range(match.range, in: text) else { continue }
            let token = String(text[r])
            if seen.insert(token).inserted { found.append(token) }
        }
        return found
    }

    private static func factAnchor(_ texts: [String]) -> String {
        var seen = Set<String>()
        var anchor: [String] = []
        for text in texts {
            for token in Self.facts(in: text) where seen.insert(token).inserted {
                anchor.append(token)
            }
        }
        return anchor.joined(separator: "、")
    }
}

/// Per-turn accounting of what a digest kept from the turn it replaced.
///
/// This is VeriCarry's own ledger, not prompt text: every number is computed from bytes
/// the host already holds (the settled question+answer and the digest), so no model is
/// asked to judge its own recall and nothing is added to the outbound request. It is
/// measurement, never a gate — a failed write is dropped and the turn is unaffected.
enum TurnMemoryAccount {
    struct Counts: Equatable {
        var rawChars = 0
        var digestChars = 0
        var anchorTotal = 0
        var anchorKept = 0
    }

    static func counts(question: String, answer: String, digest: String) -> Counts {
        let raw = question + "\n" + answer
        let facts = DigestPrefixCompaction.facts(in: raw)
        return Counts(
            rawChars: raw.count,
            digestChars: digest.count,
            anchorTotal: facts.count,
            anchorKept: facts.filter { digest.contains($0) }.count)
    }

    static func record(
        sessionID: String, turnIndex: Int,
        question: String, answer: String, digest: String,
        lane: String, model: String?, using db: ESISDatabase
    ) {
        let counts = counts(question: question, answer: answer, digest: digest)
        try? db.recordTurnMemory(
            sessionID: sessionID, turnIndex: turnIndex,
            rawChars: counts.rawChars, digestChars: counts.digestChars,
            anchorTotal: counts.anchorTotal, anchorKept: counts.anchorKept,
            lane: lane, model: model)
    }

    static func record(
        sessionID: String, turnIndex: Int,
        question: String, answer: String, digest: String,
        lane: String, model: String?
    ) {
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false) else { return }
        defer { db.close() }
        record(
            sessionID: sessionID, turnIndex: turnIndex,
            question: question, answer: answer, digest: digest,
            lane: lane, model: model, using: db)
    }
}
