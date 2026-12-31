import Foundation

/// A turn digest's input/output contract. A digest is an edited account, not an
/// excerpt: what the turn set out to solve, what it concluded, what it
/// explicitly did not do. Tone follows the source — a proposal stays a
/// proposal, and nothing unaccepted is written as a decision.
public enum TurnDigestText {
    public struct SourceRecord: Equatable, Sendable {
        public let sourceID: String
        public let version: Int
        public let status: String
        public let supersedes: String
        public let value: String

        public init(sourceID: String, version: Int, status: String,
                    supersedes: String, value: String) {
            self.sourceID = sourceID
            self.version = version
            self.status = status
            self.supersedes = supersedes
            self.value = value
        }
    }

    public enum SourceRecordError: Error, Equatable, Sendable {
        case malformed(String)
        case ambiguous(String)
    }

    private static let sourceHeaderFields = [
        "source_id", "version", "document_id", "value", "note_kind", "status",
        "representation", "supersedes", "recorded_at", "content",
    ]

    private static func sourceHeaderKey(_ line: String) -> String? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let key = String(line[..<colon])
        return sourceHeaderFields.contains(key) ? key : nil
    }

    private static func sourceIDHeaderValue(_ line: String) -> String? {
        guard line.hasPrefix("source_id:") else { return nil }
        let raw = String(line.dropFirst("source_id:".count))
        return raw.hasPrefix(" ") ? String(raw.dropFirst()) : raw
    }

    public static func sourceRecords(in text: String) throws -> [SourceRecord] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        let sourceMarkers: Set<String> = [
            "document_id", "note_kind", "representation", "recorded_at",
        ]
        var records: [SourceRecord] = []
        var seen = Set<String>()
        var cursor = 0
        while cursor < lines.count {
            let start = cursor
            var headerLines: [String] = []
            while cursor < lines.count {
                guard let key = sourceHeaderKey(lines[cursor]) else { break }
                headerLines.append(lines[cursor])
                cursor += 1
                if key == "content" { break }
            }
            let keys = headerLines.compactMap(sourceHeaderKey)
            let uniqueKeys = Set(keys)
            let hasStrongMarker = !uniqueKeys.filter({ sourceMarkers.contains($0) }).isEmpty
            let hasSourceID = headerLines.contains {
                guard let sourceID = sourceIDHeaderValue($0) else { return false }
                return UUID(uuidString: sourceID) != nil
            }
            let hasRecordCore = ["version", "value", "status", "supersedes"]
                .allSatisfy { uniqueKeys.contains($0) }
            let hasMetadataRecord = hasStrongMarker && hasRecordCore
            // Marker-only prose is not a record, but a valid source identity or
            // complete core metadata makes a truncated header a hard failure.
            let looksLikeSource = hasSourceID || hasMetadataRecord
            guard looksLikeSource else {
                if cursor == start { cursor += 1 }
                continue
            }

            var fields: [String: String] = [:]
            for (offset, line) in headerLines.enumerated() {
                guard let colon = line.firstIndex(of: ":") else {
                    throw SourceRecordError.malformed("header line \(start + offset + 1)")
                }
                let key = String(line[..<colon])
                guard sourceHeaderFields.contains(key), fields[key] == nil else {
                    throw SourceRecordError.ambiguous("header field \(key)")
                }
                var value = String(line[line.index(after: colon)...])
                if value.hasPrefix(" ") { value.removeFirst() }
                fields[key] = value
            }
            guard fields.count == sourceHeaderFields.count else {
                throw SourceRecordError.malformed("incomplete source header")
            }
            let sourceID = fields["source_id"]!
            guard UUID(uuidString: sourceID) != nil, sourceID == sourceID.uppercased(),
                  seen.insert(sourceID).inserted else {
                throw SourceRecordError.ambiguous("source_id \(sourceID)")
            }
            let rawVersion = fields["version"]!
            guard let version = Int(rawVersion), version > 0,
                  String(version) == rawVersion else {
                throw SourceRecordError.malformed("version \(rawVersion)")
            }
            let value = fields["value"]!
            let status = fields["status"]!
            guard !value.isEmpty, !status.isEmpty else {
                throw SourceRecordError.malformed("empty value or status")
            }
            records.append(SourceRecord(
                sourceID: sourceID, version: version, status: status,
                supersedes: fields["supersedes"]!, value: value))
        }
        return records
    }

    public static func sourceCarrier(turnIndex: Int, records: [SourceRecord]) -> String? {
        guard !records.isEmpty else { return nil }
        let body = records.map {
            "source_id: \($0.sourceID)\nversion: \($0.version)\nstatus: \($0.status)\n"
                + "supersedes: \($0.supersedes)\nvalue: \($0.value)"
        }.joined(separator: "\n\n")
        return "[L3 source records t\(turnIndex)]\n\(body)\n[/L3 source records t\(turnIndex)]"
    }

    public static func digestWithSourceCarrier(
        _ digest: String, turnIndex: Int, question: String
    ) throws -> String {
        let records = try sourceRecords(in: question)
        guard let carrier = sourceCarrier(turnIndex: turnIndex, records: records) else {
            return digest
        }
        guard !digest.hasSuffix(carrier) else { return digest }
        return digest + "\n" + carrier
    }

    /// SHA-256 of the exact source text used to generate a turn digest.
    /// Shared with the App target so snapshot fingerprints use the carrier's
    /// canonical digest implementation without exposing its internal hasher.
    public static func sourceSHA256(_ text: String) -> String {
        NativeSHA256.hexDigest(Data(text.utf8))
    }

    // MARK: - Mechanical digest (no model call, millisecond cost)

    /// Stopwords for the mechanical digest: function words and punctuation-like
    /// forms never become keywords.
    private static let mechanicalStopwords: Set<String> = [
        "什么", "这个", "那个", "哪些", "还是", "以及", "或者", "然后", "因此",
        "所以", "但是", "如果", "需要", "可以", "一个", "一些", "一下", "这个",
        "没有", "不是", "应该", "已经", "就是", "而且", "其中", "每个", "是否",
        "the", "and", "for", "with", "that", "this", "from", "into", "your",
    ]

    /// Mechanical digest: deterministic extraction, zero model calls, emitted in
    /// the form it is stored in.
    ///
    /// The digest is the question's first sentence plus the answer's first prose
    /// sentence — a mechanical approximation of "what this turn addressed and
    /// what it concluded". Whether something was explicitly skipped is not
    /// mechanically decidable, so it is never invented. Keywords are Q+A term
    /// frequencies (2–8 characters, stable first-seen order). The same input
    /// always yields the same output, which makes this the byte-stable source
    /// for both the rendered prefix and the retrieval vocabulary.
    ///
    /// Up to four evidence pointers ride after the sentence (`{…}`): the
    /// identifiers a later reader can resolve instead of trusting the prose —
    /// a note/state id first, then a commit sha, then a file path. They are
    /// extracted from the answer only, ordered by that priority (text order
    /// breaks ties inside one kind), deduplicated, and never invented. This is
    /// the material a rebuilt prefix reads: one line per turn that can be
    /// checked, not a paraphrase nobody can follow. Stored rows are immutable,
    /// so this only changes digests written from now on.
    /// A one-word acknowledgement ("accepted.") is a sentence, not a conclusion:
    /// keep taking sentences until the line carries this much substance. The
    /// caller's `limit` still bounds the result.
    static let digestMinimumSentenceChars = 80

    public static func mechanical(
        question: String, answer: String
    ) -> (digest: String, keywords: [String]) {
        /// The injected briefing arrives as context and agents routinely echo it
        /// back at the head of their answer. Taking "the first sentence" then
        /// summarises the receipt instead of the answer, and the answer itself
        /// is cut. These lines are ours, not the model's, so dropping them is
        /// exact.
        func stripInjectionReceipts(_ text: String) -> String {
            let markers = [
                "简报已注入", "简报未注入", "协议已注入", "brief 原文", "[VeriCarry",
            ]
            let kept = text.components(separatedBy: .newlines).filter { line in
                let head = line.trimmingCharacters(in: .whitespaces)
                return !markers.contains { head.hasPrefix($0) }
            }
            return kept.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func firstSentence(_ text: String, limit: Int, joinLines: Bool) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "" }
            // Structure is not prose. A reply that opens with "## conclusion" or a
            // table row used to make every digest read "Answer: ## conclusion.":
            // the rebuilt prefix then carried question text and a heading,
            // no conclusion. Skip leading structural lines and take the first
            // prose sentence; a structural-only answer keeps the old text.
            var body = trimmed
            while !body.isEmpty {
                let head = body.prefix(while: { $0 != "\n" })
                    .trimmingCharacters(in: .whitespaces)
                let structural = head.isEmpty || head.hasPrefix("#")
                    || head.hasPrefix("|") || head.hasPrefix("```")
                guard structural else { break }
                guard let cut = body.firstIndex(of: "\n") else {
                    body = ""
                    break
                }
                body = String(body[body.index(after: cut)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if body.isEmpty { body = trimmed }
            // Sentence boundary: CJK terminators end a sentence outright, Latin
            // terminators only when followed by whitespace or end of text. The
            // dots in `127.0.0.1:8000` and `config.toml` stay inside the
            // sentence, so the subject is never truncated away.
            //
            // A clause separator ("；", ";") and a newline do not end it: cutting
            // at a semicolon is the heading problem one level down, and the line
            // has to stay one line once it is rendered into the block.
            let cjkEnders: Set<Character> = ["。", "！", "？"]
            let latinEnders: Set<Character> = [".", "!", "?"]
            let chars = Array(body)
            var sentence = ""
            for i in chars.indices {
                let ch = chars[i]
                if cjkEnders.contains(ch) {
                    sentence.append(ch)
                    if sentence.count >= Self.digestMinimumSentenceChars { break }
                    continue
                }
                if latinEnders.contains(ch) {
                    let next = i + 1 < chars.count ? chars[i + 1] : nil
                    if next == nil || next!.isWhitespace {
                        sentence.append(ch)
                        if next == nil
                            || sentence.count >= Self.digestMinimumSentenceChars
                        {
                            break
                        }
                        continue
                    }
                }
                if ch == "\n" {
                    // A question is often a structured block (a source-record
                    // header, a checklist): its first line is the identity, and
                    // joining lines would fold the whole header into the digest.
                    // An answer is prose; the heading is skipped above, so the
                    // rest reads as one paragraph.
                    guard joinLines else { break }
                    // A blank line ends the paragraph: what follows is a table,
                    // a fence, or a new section — structure, not the sentence.
                    var ahead = i + 1
                    while ahead < chars.count, chars[ahead] == " " { ahead += 1 }
                    if ahead >= chars.count || chars[ahead] == "\n" { break }
                    sentence.append(" ")
                    continue
                }
                sentence.append(ch)
                if sentence.count >= limit { break }
            }
            sentence = sentence.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "。；：，、,;.!?！？"))
            if sentence.count > limit {
                sentence = String(sentence.prefix(limit))
            }
            return sentence
        }
        let cleanQuestion = stripInjectionReceipts(question)
        let cleanAnswer = stripInjectionReceipts(answer)
        let q = firstSentence(cleanQuestion, limit: 120, joinLines: false)
        let a = firstSentence(cleanAnswer, limit: 200, joinLines: true)
        var digest = "问题：\(q)。回答要点：\(a)。"
        if a.isEmpty { digest = "问题：\(q)。" }
        let pointers = evidencePointers(in: cleanAnswer)
        if !pointers.isEmpty {
            digest += " {\(pointers.joined(separator: " "))}"
        }
        // Keywords come from the same cleaned text: otherwise the receipt's own
        // n-grams enter the index as if they were content.
        let keywords = mechanicalKeywords(question: cleanQuestion, answer: cleanAnswer)
        return (digest, keywords)
    }

    /// Resolvable identifiers found in an answer, in the order a reader can act
    /// on them: note/state UUID, then commit sha, then absolute file path.
    ///
    /// Deterministic: kind priority first, source position second. A sha-shaped
    /// run inside a UUID is that UUID's own bytes, not a second pointer, so
    /// anything overlapping a UUID match is dropped.
    public static func evidencePointers(in text: String, limit: Int = 4) -> [String] {
        guard !text.isEmpty, limit > 0 else { return [] }
        let ns = text as NSString
        let uuidPattern =
            "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-"
            + "[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
        let patterns: [(rank: Int, pattern: String)] = [
            (0, uuidPattern),
            (1, "(?<![0-9A-Za-z])[0-9a-f]{7,40}(?![0-9A-Za-z])"),
            (2, "(?<![\\w])/(?:[A-Za-z0-9._-]+/)*[A-Za-z0-9._-]+\\.[A-Za-z0-9]{1,6}"),
        ]
        var found: [(rank: Int, location: Int, text: String)] = []
        var uuidRanges: [NSRange] = []
        for (rank, pattern) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(
                in: text, range: NSRange(location: 0, length: ns.length))
            {
                if rank == 0 { uuidRanges.append(match.range) }
                let overlapsUUID = rank != 0 && uuidRanges.contains {
                    NSIntersectionRange($0, match.range).length > 0
                }
                guard !overlapsUUID else { continue }
                var piece = ns.substring(with: match.range)
                if rank == 2, piece.count > 80 { piece = String(piece.prefix(80)) }
                found.append((rank, match.range.location, piece))
            }
        }
        found.sort { lhs, rhs in
            lhs.rank != rhs.rank ? lhs.rank < rhs.rank : lhs.location < rhs.location
        }
        var seen = Set<String>()
        var out: [String] = []
        for item in found where seen.insert(item.text).inserted {
            out.append(item.text)
            if out.count == limit { break }
        }
        return out
    }

    /// Element digest: one row per assistant/tool element, mechanical,
    /// deterministic, zero model calls. A tool reading is not "the turn's
    /// answer", so folding by question cannot represent it — folding by element
    /// keeps the ledger and the digests in one-to-one correspondence.
    ///
    /// An element is returned verbatim when its digest would not be shorter. The
    /// same input always yields the same output, which is what keeps the
    /// rendered prefix byte-stable.
    ///
    /// Tool legs go through `MechanicalDigest`: segmented, classified, and cut by
    /// evidence and conclusion, carrying source line coordinates. A leg whose
    /// shape no extractor recognises (or whose extraction is empty) is kept
    /// verbatim — there is no truncating fallback. The rule that conclusions
    /// never enter a digest is unchanged.
    ///
    /// Assistant elements fold by selection, not by truncation. Sentences are
    /// scored (conclusion cues, an explicit digit, a path, position) and kept in
    /// source order until ~40% of the original length is used, so the middle of
    /// an answer is never cut out wholesale. The opening sentence is always
    /// kept: it is where a reply states what it concluded. There is no size
    /// floor — the comparison against the source decides whether folding pays.
    ///
    /// Elements are recomputed from the client's own bytes on every request, not
    /// read back from a ledger, so a rule change re-renders the fold span once
    /// and is byte-stable from the next request on.
    public static func elementDigest(
        role: String, text: String, op: MechanicalDigest.Operation = .unknown
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if role == "tool" {
            // toolDigest already accepts a digest only when it beats `trimmed`
            // and otherwise returns `text` itself (rule v4: source bytes kept,
            // trimming only feeds the parsers).
            return MechanicalDigest.toolDigest(text, op: op)
        }
        // Idempotent: a digest already in the array is never folded twice.
        guard !trimmed.hasPrefix("[元素摘要") else { return trimmed }
        // No size floor: the budget decides how much to keep, and the comparison
        // below decides whether folding pays. A single-sentence element is
        // returned whole by `assistantExtract` and stays verbatim.
        let budget = max(320, trimmed.count * 2 / 5)
        let digest = assistantExtract(trimmed, budget: budget)
        return digest.count < trimmed.count ? digest : trimmed
    }

    /// Markers that make a sentence worth keeping: a stated conclusion, a
    /// decision, or the next step. They only rank selection; no sentence is ever
    /// rewritten, so nothing here can turn a proposal into a decision.
    private static let assistantCues = [
        "结论", "综上", "因此", "所以", "已完成", "已修复", "已合并", "已装机",
        "建议", "下一步", "注意", "风险", "根因", "原因", "方案", "决定", "裁定",
        "失败", "报错", "未验证", "未点验",
    ]

    /// Sentence units under the same boundary rule the turn digest uses, but
    /// keeping the terminator: the element digest quotes sentences, so the
    /// punctuation is part of what it carries. Kept separate from
    /// `firstSentence` because that text is already stored and must not change.
    static func sentenceUnits(_ text: String) -> [String] {
        let cjkEnders: Set<Character> = ["。", "！", "？", "；", "\n"]
        let latinEnders: Set<Character> = [".", "!", "?", ";"]
        let chars = Array(text)
        var units: [String] = []
        var current = ""
        for i in chars.indices {
            let ch = chars[i]
            if cjkEnders.contains(ch) {
                current.append(ch == "\n" ? " " : ch)
                units.append(current)
                current = ""
                continue
            }
            if latinEnders.contains(ch) {
                let next = i + 1 < chars.count ? chars[i + 1] : nil
                if next == nil || next!.isWhitespace {
                    current.append(ch)
                    units.append(current)
                    current = ""
                    continue
                }
            }
            current.append(ch)
        }
        units.append(current)
        return units
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Selects sentences until `budget` characters are used, then restores source
    /// order: a digest reads as the original argument with the connective tissue
    /// removed, not as a re-ordered list.
    static func assistantExtract(_ text: String, budget: Int) -> String {
        let units = sentenceUnits(text)
        guard units.count > 1 else { return text }
        var scores = [Int](repeating: 0, count: units.count)
        for (i, unit) in units.enumerated() {
            if i == 0 { scores[i] += 3 }
            if i == units.count - 1 { scores[i] += 1 }
            if assistantCues.contains(where: { unit.contains($0) }) { scores[i] += 3 }
            if unit.contains(where: { $0.isNumber }) { scores[i] += 1 }
            if unit.contains("/") { scores[i] += 1 }
        }
        var kept: Set<Int> = [0]
        var used = units[0].count
        for i in units.indices.dropFirst().sorted(by: { lhs, rhs in
            scores[lhs] != scores[rhs] ? scores[lhs] > scores[rhs] : lhs < rhs
        }) {
            guard used + units[i].count <= budget else { continue }
            kept.insert(i)
            used += units[i].count
        }
        let body = kept.sorted().map { units[$0] }.joined(separator: "\n")
        guard !body.isEmpty else { return text }
        return "[元素摘要·assistant 原文 \(text.count) 字，保留 \(kept.count)/\(units.count) 句]\n"
            + body
    }

    /// Keyword extraction: CJK terms (2–8 characters, by character n-gram
    /// frequency) plus Latin words (3+ letters), ordered by frequency then
    /// first appearance, 5–8 of them (fewer when the corpus is thin, at least
    /// one).
    public static func mechanicalKeywords(
        question: String, answer: String
    ) -> [String] {
        let full = question + "\n" + answer
        var counts: [String: Int] = [:]
        var firstSeen: [String: Int] = [:]
        var order = 0
        func note(_ term: String) {
            guard term.count >= 2, term.count <= 8,
                  !mechanicalStopwords.contains(term.lowercased()) else { return }
            counts[term, default: 0] += 1
            if firstSeen[term] == nil { firstSeen[term] = order; order += 1 }
        }
        // Slide a 2–4 character window inside CJK runs; frequency makes a
        // candidate. Punctuation, Latin words and newlines all bound a term:
        // sliding across them would spell words the source never contains.
        var cjkRuns: [String] = []
        var run = ""
        for scalar in full.unicodeScalars {
            if scalar.value >= 0x4E00 && scalar.value <= 0x9FFF {
                run.unicodeScalars.append(scalar)
            } else if !run.isEmpty {
                cjkRuns.append(run)
                run = ""
            }
        }
        if !run.isEmpty { cjkRuns.append(run) }
        for cjk in cjkRuns {
            for size in 2...4 {
                guard cjk.count >= size else { continue }
                var start = cjk.startIndex
                while cjk.distance(from: start, to: cjk.endIndex) >= size {
                    let end = cjk.index(start, offsetBy: size)
                    note(String(cjk[start..<end]))
                    start = cjk.index(after: start)
                }
            }
        }
        // Latin and numeric words.
        for token in full.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let word = String(token).lowercased()
            if word.count >= 3, word.range(of: "^[a-z0-9]+$", options: .regularExpression) != nil {
                note(word)
            }
        }
        // A 2-character window shatters real 3–4 character terms and inflates
        // their counts, so short windows contained in a longer high-frequency
        // term are dropped. At equal frequency the longer term wins: first-seen
        // order depends on enumeration order, length does not.
        let ranked = counts
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                if lhs.key.count != rhs.key.count { return lhs.key.count > rhs.key.count }
                return (firstSeen[lhs.key] ?? 0) < (firstSeen[rhs.key] ?? 0)
            }
            .map(\.key)
        var picked: [String] = []
        for term in ranked {
            if picked.contains(where: { $0.contains(term) || term.contains($0) }) { continue }
            picked.append(term)
            if picked.count == 8 { break }
        }
        return picked
    }

    /// Feed limit. Over-long turns are summarised from what was fed: say less
    /// rather than invent.
    ///
    /// Layered feed: prose lines are kept whole, code blocks reduced to their
    /// opening lines, declarations and error lines. In long answers code is
    /// 86–97% of the bytes while the meaning sits in the prose, and a head/tail
    /// cut spends most of its budget on code tails.
    public static let maxQuestion = 1_200
    public static let maxFeed = 1_800
    public static let maxDigest = 300
    public static let maxKeywords = 8
    private static let headLines = 6
    private static let maxDeclLines = 12
    private static let maxErrorLines = 8
    private static let maxHeadLines = 10
    private static let maxDeclChars = 60

    private static let modifiers: Set<String> = [
        "public", "private", "internal", "fileprivate", "open", "static",
        "final", "override", "mutating", "nonisolated", "async", "lazy",
        "weak", "unowned", "convenience", "required",
    ]
    private static let declKeywords: Set<String> = [
        "func", "class", "struct", "enum", "protocol", "extension", "actor",
        "let", "var", "init", "deinit", "case", "import", "subscript",
        "def", "function", "export", "interface", "type",
    ]
    private static let errorMarks = [
        "error", "错误", "报错", "失败", "warning", "警告",
        "exception", "traceback", "fatal", "panic",
    ]

    private static func isDecl(_ line: String) -> Bool {
        let tokens = line.split { $0 == " " || $0 == "\t" }.map(String.init)
        for token in tokens {
            if token.hasPrefix("@") || token.hasPrefix("//") { continue }
            if modifiers.contains(token) { continue }
            return declKeywords.contains(token)
        }
        return false
    }

    private static func isError(_ line: String) -> Bool {
        let lower = line.lowercased()
        return errorMarks.contains { lower.contains($0) }
    }

    private static func isFence(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).hasPrefix("```")
    }

    /// Prose lines, the first 6 lines of each block, declaration lines and error
    /// lines. Code bodies never reach the prompt: they are decoration rather
    /// than subject and predicate, and keeping them consumes the whole budget.
    /// The second return value says whether any code line was hidden — only then
    /// does the model need to be told.
    static func feed(_ answer: String) -> (text: String, layered: Bool) {
        var prose: [String] = [], heads: [String] = []
        var errors: [String] = [], decls: [String] = []
        var inside = false, firstN = 0, hidden = 0
        for raw in answer.split(
            separator: "\n", omittingEmptySubsequences: false) {
            if isFence(String(raw)) {
                inside.toggle()
                firstN = 0
                continue
            }
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if !inside {
                prose.append(line)
                continue
            }
            if firstN < headLines {
                heads.append(line)
                firstN += 1
            } else {
                hidden += 1
            }
            if isError(line) { errors.append(line) }
            if isDecl(line) { decls.append(line) }
        }
        var parts = prose + decls.prefix(maxDeclLines)
        var seen = Set(parts)
        for line in heads.prefix(maxHeadLines) where seen.insert(line).inserted {
            parts.append(line)
        }
        for line in errors.prefix(maxErrorLines) where seen.insert(line).inserted {
            parts.append(line)
        }
        let shaped = parts.joined(separator: "\n")
        guard shaped.count > maxFeed else { return (shaped, hidden > 0) }
        let half = maxFeed / 2
        return (String(shaped.prefix(half)) + "\n……\n" + String(shaped.suffix(half)),
                true)
    }

    /// Code overview: how many blocks, how many lines, which declarations. Given
    /// prose alone the model reads the turn as "no code" or "only a fragment";
    /// this line tells it what was supplied without showing the bodies.
    static func codeMeta(_ answer: String) -> String {
        var blocks = 0, lines = 0, inside = false
        var decls: [String] = []
        for raw in answer.split(
            separator: "\n", omittingEmptySubsequences: false) {
            if isFence(String(raw)) {
                inside.toggle()
                if inside { blocks += 1 }
                continue
            }
            guard inside else { continue }
            lines += 1
            let line = raw.trimmingCharacters(in: .whitespaces)
            if decls.count < maxDeclLines && isDecl(line) {
                decls.append(String(line.prefix(maxDeclChars)))
            }
        }
        guard blocks > 0 else { return "" }
        return "【代码概况】\(blocks) 个代码块，共 \(lines) 行；"
            + "声明：\(decls.joined(separator: "；"))"
    }

    /// Upper bound for the briefing background. The briefing is project-level
    /// judgement, the digest a single-turn edit — background only disambiguates
    /// terminology and context, and is never copied into the digest body.
    public static let maxBackground = 1_200

    private static func backgroundSection(_ background: String?) -> String {
        guard let background else { return "" }
        let trimmed = background.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return """
        【项目简报背景（仅供理解术语与上下文；摘要只写本轮：不得抄简报内容，\
        不得把简报里的事写成本轮的结论）】
        \(String(trimmed.prefix(maxBackground)))

        """
    }

    public static func prompt(
        question: String, answer: String, background: String? = nil
    ) -> String {
        let (fed, layered) = feed(answer)
        var body = fed
        let meta = codeMeta(answer)
        if !meta.isEmpty { body += "\n\n" + meta }
        // Stating that this layer is invisible works where a bare "don't
        // mention it" does not: told only to stay quiet, the model still
        // reports the code as incomplete.
        let note = layered ? """
        注意：回答里的代码体已略去，只留下散文、声明行与报错行。所以你**看不到**\
        代码是否完整，这一层也不在摘要范围内——不要评价代码完不完整、有没有给全、\
        是否只是片段。原文只要出现代码块，就说明这一轮把代码给出了，\
        不要写「只给了片段」「未提供完整代码」。\
        摘要只写：这一轮要解决什么、结论是什么、哪件事明确没做。

        """
        : ""
        return """
        你在给一个信息空间写轮次摘要。下面是一轮会话的问题和回答。

        只输出两行，不要任何解释：
        摘要：<两到三句。这一轮要解决什么、最后的结论是什么、哪件事明确没做。\
        措辞必须跟原文一致：原文是提议就写提议，原文是用户裁定才写已定/裁定。\
        不要写「用户说/助手回答」这类套话，不要抄原句>
        关键词：<5 到 8 个词，空格分隔。每个词 2 到 8 个字，尽量用原文里出现过的词，\
        因为以后要拿它去查原文。不要标点，不要整句>

        \(backgroundSection(background))\(note)问题：
        \(String(question.prefix(maxQuestion)))

        回答：
        \(body)
        """
    }

    /// Parse the model's two-line output. Explicit labels always win; only when
    /// there are no labels at all and exactly two non-empty lines does it fall
    /// back to "summary first, keywords last" for models that drop labels. Any
    /// other shape returns nil — explanation text is never guessed into a
    /// summary.
    public static func parse(
        _ raw: String,
        onReject: ((String) -> Void)? = nil
    ) -> (digest: String, keywords: [String])? {
        let lines = raw.split(
            separator: "\n", omittingEmptySubsequences: false
        ).map { stripNoise(String($0)) }.filter { !$0.isEmpty }

        var digest: String?
        var keywordLine: String?
        for trimmed in lines {
            if trimmed.hasPrefix("摘要：") || trimmed.hasPrefix("摘要:") {
                digest = stripNoise(String(trimmed.dropFirst(3)))
            } else if trimmed.hasPrefix("关键词：") || trimmed.hasPrefix("关键词:") {
                keywordLine = stripNoise(String(trimmed.dropFirst(4)))
            }
        }

        // Only the exact two-line, fully unlabelled shape gets positional fallback.
        // A partially labelled or explanatory multi-line response remains invalid.
        if digest == nil && keywordLine == nil {
            guard lines.count == 2 else {
                onReject?("unlabelled_line_count")
                return nil
            }
            let fallbackTerms = splitTerms(lines[1])
            guard fallbackTerms.count >= 2 else {
                onReject?("unlabelled_keyword_count")
                return nil
            }
            digest = lines[0]
            keywordLine = lines[1]
        }

        guard let digest, !digest.isEmpty, let keywordLine else {
            onReject?(digest?.isEmpty == true ? "empty_digest" : "missing_keywords")
            return nil
        }
        let terms = splitTerms(keywordLine)
        guard !terms.isEmpty else {
            onReject?("empty_keywords")
            return nil
        }
        return (String(digest.prefix(maxDigest)), terms)
    }

    /// Keywords only. The digest body is left alone: a turn that already has a
    /// digest is missing retrieval entries, not another rewrite.
    ///
    /// Same yardstick as the full-turn digest: prefer wording that appears in
    /// the source, fall back to a synonym only when needed.
    ///
    /// "Prefer" is a bias, not a gate. Retrieval runs `digest LIKE ? OR keywords
    /// LIKE ?`, so the digest already covers literal matches; the entries a
    /// keyword list adds beyond it are exactly the phrasings the source does not
    /// contain but which name the same thing. `mergeKeywords` therefore does not
    /// filter against the source, so alias terms survive.
    public static func keywordPrompt(question: String, answer: String) -> String {
        let (fed, _) = feed(answer)
        return """
        下面是一轮会话的问题和回答。只给这一轮的关键词，不要摘要。

        只输出一行词，不要标签、不要解释：
        <5 到 8 个词，空格分隔，每个词 2 到 8 个字。尽量用原文里出现过的字面，\
        必要时才用同义说法（术语、换个说法）。这些词以后就是检索入口。\
        不要标点，不要整句>

        问题：
        \(String(question.prefix(maxQuestion)))

        回答：
        \(fed)
        """
    }

    /// Keywords only. A label wins when present; without one the last line is
    /// taken, because the request asked for a single line of words and a missing
    /// "keywords" prefix is not a failure. Anything else returns nil — the
    /// caller does not guess.
    public static func parseKeywords(_ raw: String) -> [String]? {
        var lines: [String] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = stripNoise(String(line))
            if !trimmed.isEmpty { lines.append(trimmed) }
        }
        for line in lines {
            guard let label = ["关键词：", "关键词:"].first(where: { line.hasPrefix($0) })
            else { continue }
            let terms = splitTerms(String(line.dropFirst(label.count)))
            if !terms.isEmpty { return terms }
        }
        // The fallback accepts a whole line of words only: a line with a colon
        // is some other field (summary or explanation) and is not guessed at.
        guard let last = lines.last, !last.contains("："), !last.contains(":") else { return nil }
        let terms = splitTerms(last)
        return terms.isEmpty ? nil : terms
    }

    /// Merge the existing words with new ones: existing order is preserved, new
    /// entries are deduplicated and truncated at the cap.
    ///
    /// Nothing is filtered by "appears in the source". A literal the source lacks
    /// is precisely the entry the keyword layer adds beyond the digest; filtering
    /// it out would degrade the vocabulary into a copy of the digest.
    public static func mergeKeywords(_ existing: [String], _ proposed: [String]) -> [String] {
        var seen = Set(existing)
        var out = existing
        for term in proposed where seen.insert(term).inserted {
            out.append(term)
            if out.count == maxKeywords { break }
        }
        return out
    }

    /// Models decorate line heads and tails with asterisks and bullets: strip
    /// before reading a label, and strip again on the value.
    private static func stripNoise(_ text: String) -> String {
        var out = Substring(text)
        let noise = CharacterSet(charactersIn: "*-• \t")
        while let f = out.first, f.unicodeScalars.allSatisfy(noise.contains) {
            out = out.dropFirst()
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Vocabulary splitting and cap: both paths (full-turn digest, keyword-only
    /// repair) share one yardstick, otherwise the same words would split
    /// differently depending on the route.
    private static func splitTerms(_ keywordLine: String) -> [String] {
        var seen = Set<String>()
        var terms: [String] = []
        let separators = CharacterSet.whitespaces
            .union(CharacterSet(charactersIn: "，、,;；:：()（）[]【】。.\"'“”*"))
        for raw in keywordLine.components(separatedBy: separators) where !raw.isEmpty {
            if seen.insert(raw).inserted { terms.append(raw) }
            if terms.count == maxKeywords { break }
        }
        return terms
    }
}

/// Receipt for one digest/keyword repair pass. A bare "N done, M failed" cannot
/// say why, so each turn's failure reason is retained. Yielding and stopping are
/// not this turn's fault and do not count as `failed`, but the receipt still
/// records how often the run yielded and which turn it stopped at.
public struct DigestRepairReceipt: Equatable, Sendable {
    public struct Failure: Equatable, Sendable {
        /// `sessionID#turnIndex`.
        public let key: String
        /// One human-readable line: bad format / HTTP: … / database: …
        public let reason: String

        public init(key: String, reason: String) {
            self.key = key
            self.reason = reason
        }
    }

    /// Turns actually filled.
    public let done: Int
    /// Turns that genuinely failed (format, HTTP, database), excluding yield and
    /// stop.
    public let failed: Int
    /// Per-turn failure detail, one entry per count in `failed`.
    public let failures: [Failure]
    /// How often the run yielded because the engine was busy.
    public let yielded: Int
    /// The turn the operator stopped at (`sessionID#turnIndex`), nil if never
    /// stopped.
    public let stoppedAt: String?

    public init(done: Int, failed: Int, failures: [Failure],
                yielded: Int, stoppedAt: String?) {
        self.done = done
        self.failed = failed
        self.failures = failures
        self.yielded = yielded
        self.stoppedAt = stoppedAt
    }

    public static let empty = DigestRepairReceipt(
        done: 0, failed: 0, failures: [], yielded: 0, stoppedAt: nil)

    /// Failure wording. The classes stay distinguishable: bad format (model
    /// output failed parsing), HTTP (request layer failed), database (generated
    /// but not persisted). Yield and stop are not failures and are reported
    /// separately.
    public enum FailureReason {
        public static let badFormat = "格式不合"
        public static let noContent = "HTTP：模型返回里没有 content"
        public static let notOK = "HTTP：模型返回非 200"

        public static func describe(_ error: Error) -> String {
            switch error {
            case DigestionError.badFormat:
                return badFormat
            case let ns as NSError where ns.domain == "TurnDigest":
                switch ns.code {
                case 1: return notOK
                case 2: return noContent
                default: return "HTTP：\(ns.localizedDescription)"
                }
            default:
                return "HTTP：\(error.localizedDescription)"
            }
        }
    }

    /// Digestion errors raised inside the scheduler. They live in the contract
    /// package so contract tests can assert the failure classification directly;
    /// the scheduler itself sits in the App target, out of reach of package
    /// tests.
    public enum DigestionError: Error, Equatable, Sendable {
        /// The operator pressed stop.
        case stopped
        /// The engine is needed elsewhere; this turn yields.
        case yielded
        /// Model output failed parsing.
        case badFormat
        /// Persisting failed.
        case database(String)
        /// The turn changed while this snapshot was being summarized; discard
        /// this output and enqueue the current message version.
        case staleSource
    }
}
