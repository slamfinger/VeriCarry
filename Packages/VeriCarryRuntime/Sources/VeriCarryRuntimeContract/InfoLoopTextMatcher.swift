import Foundation

/// Pure text matching and scoring for information retrieval: query term
/// extraction, ASCII-only byte folding, the earliest-hit byte scan, hit-line
/// and citation slicing, and keyword scoring. Split verbatim from
/// `InfoLoop.swift` along its existing helper block: term weights, thresholds,
/// hit order and tie-breaking are unchanged.
enum InfoLoopTextMatcher {

    /// Terms used for line matching. A whole user question rarely appears
    /// verbatim in a document, so ASCII tokens are kept and CJK runs are
    /// expanded into overlapping bigrams. Ranking uses the number of distinct
    /// terms a line contains, which stays deterministic for settlement.
    ///
    /// The question sits at the END of a client envelope (a 16k+ byte user turn
    /// with the question on its last line), so terms are taken from the tail
    /// first. A wrapper that survives `retrievalQuery` then
    /// cannot own the term list. Ordering only decides which terms survive the
    /// limit — the canonical demand string sorts them, so settlement stays
    /// deterministic.
    static func keywords(in query: String, limit: Int = 12) -> [String] {
        // Both lists are bundled data, not constants here: see
        // `Resources/segmentation`. The scanner owns the rule, not the words.
        let stop = SegmentationTables.stopwords
        var identifiers: [String] = []
        var terms: [String] = []
        func accept(_ value: String) -> Bool {
            !value.isEmpty && !stop.contains(value)
                && !identifiers.contains(value) && !terms.contains(value)
        }
        // Function characters mark where a word ends but carry no meaning:
        // without them "related files" stays one run and "files"
        // never becomes a term of its own.
        let boundaries = SegmentationTables.boundaries
        // Cut a run at every boundary character and stop word. What is left is a
        // candidate word; the 2-character window this replaces turned one
        // question into twelve overlapping fragments ("in f", "n fi"), which
        // matched everything and meant nothing.
        func words(_ part: String) -> [String] {
            var pieces: [String] = []
            for chunk in part.split(whereSeparator: { boundaries.contains($0) }) {
                var cuts = [String(chunk)]
                for word in stop where !word.isEmpty {
                    cuts = cuts.flatMap { $0.components(separatedBy: word) }
                }
                pieces.append(contentsOf: cuts.filter { !$0.isEmpty })
            }
            return pieces
        }
        // Terms break on punctuation, except the three separators that make a
        // written identifier one word: `ES-IS`, `PAPER_V1`, `a/b`. Splitting on
        // them yields fragments like `es` and `is`, and `is` matches most English
        // in the space — a six-term demand then drags tens of megabytes of chat
        // into the line scan and hundreds of thousands of lines into the snippet
        // builder, while the same term set over the same query stays under 10 MB.
        var separators = CharacterSet.whitespacesAndNewlines
        separators.formUnion(.punctuationCharacters)
        separators.remove(charactersIn: "-_/")
        for part in query.lowercased()
            .components(separatedBy: separators)
            .reversed()
        where !part.isEmpty {
            let chars = Array(part)
            if part.unicodeScalars.allSatisfy({ $0.isASCII }) {
                if chars.count >= 2, accept(part) { identifiers.append(part) }
                continue
            }
            for word in words(part) where accept(word) {
                let wordChars = Array(word)
                guard wordChars.count >= 2 else { continue }
                if wordChars.count == 2 {
                    // A two-character word has no trigram to fall back on: it is
                    // its own term and the scan uses LIKE for it.
                    terms.append(word)
                } else {
                    // The trigram index is what the space stores, so a word is
                    // read as its 3-grams. The 2-character window this replaces
                    // cut across words ("amount" out of "contract amount"), and the whole
                    // word matched nothing the index had.
                    var start = 0
                    while start + 3 <= wordChars.count,
                          identifiers.count + terms.count < limit {
                        let gram = String(wordChars[start..<(start + 3)])
                        if accept(gram) { terms.append(gram) }
                        start += 1
                    }
                }
            }
        }
        let out = identifiers + terms
        if out.isEmpty, !query.isEmpty {
            return [query.trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        return Array(out.prefix(limit))
    }

    /// ASCII-only case fold over raw UTF-8 bytes. Byte folding never inserts or
    /// removes a byte, so a match found here has the same offsets as the text
    /// the citation is sliced from.
    @inline(__always)
    static func foldedASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? byte &+ 0x20 : byte
    }

    /// Byte offset of the earliest position where any keyword can match, or nil
    /// when the line mentions none. This is the only scan a line pays before the
    /// citation is built: 806k chat lines over 38 MB cost under a second here
    /// and tens of seconds when the same question is asked of ICU per line.
    ///
    /// Boundary: this folds ASCII case and nothing else. A non-ASCII character
    /// that case-folds onto an ASCII letter (Kelvin sign onto `k`, long s onto
    /// `s`) is not found here, so a line whose only match would be such a
    /// character yields no citation. The failure mode is a missing citation,
    /// never a fabricated one.
    static func firstMatch(in line: Substring, _ foldedKeywords: [[UInt8]]) -> Int? {
        line.utf8.withContiguousStorageIfAvailable {
            Self.firstMatch($0, foldedKeywords)
        } ?? Self.firstMatch(Array(line.utf8), foldedKeywords)
    }

    /// The byte scan itself. `C.Index == Int` keeps the inner arithmetic free of
    /// collection index overhead on both the contiguous view and the fallback.
    private static func firstMatch<C: RandomAccessCollection>(
        _ bytes: C, _ foldedKeywords: [[UInt8]]
    ) -> Int? where C.Element == UInt8, C.Index == Int {
        let start = bytes.startIndex
        var best: Int?
        for keyword in foldedKeywords {
            guard let first = keyword.first, keyword.count <= bytes.count else { continue }
            let last = start + bytes.count - keyword.count
            var cursor = start
            while cursor <= last {
                // Already have an earlier match: nothing to the right can win.
                if let best, cursor >= best { break }
                if Self.foldedASCII(bytes[cursor]) == first {
                    var probe = cursor + 1
                    var matched = 1
                    while matched < keyword.count,
                        Self.foldedASCII(bytes[probe]) == keyword[matched] {
                        probe += 1
                        matched += 1
                    }
                    if matched == keyword.count {
                        best = cursor
                        break
                    }
                }
                cursor += 1
            }
        }
        return best
    }

    /// The same scan over the contiguous buffer, indexing `baseAddress` directly.
    ///
    /// Why this is not just the generic overload: `bytes[i]` on a generic
    /// `RandomAccessCollection` is a `subscript.read` accessor dispatched through
    /// the protocol witness table, and that accessor allocates a yield buffer per
    /// element. With a settled-file basis of 40 MB, `resolve` costs ~20 s per turn
    /// and ~40 s on retry, with the profile dominated by
    /// `_xzm_xzone_malloc_tiny` / `_xzm_free_main` under
    /// `Collection.subscript.read`. The byte semantics below are identical to the
    /// generic form — same folding, same earliest-offset rule, same nil on miss.
    private static func firstMatch(
        _ bytes: UnsafeBufferPointer<UInt8>, _ foldedKeywords: [[UInt8]]
    ) -> Int? {
        guard let base = bytes.baseAddress else { return nil }
        let count = bytes.count
        var best: Int?
        for keyword in foldedKeywords {
            guard let first = keyword.first, keyword.count <= count else { continue }
            let last = count - keyword.count
            var cursor = 0
            while cursor <= last {
                if let best, cursor >= best { break }
                if Self.foldedASCII(base[cursor]) == first {
                    var matched = 1
                    while matched < keyword.count,
                        Self.foldedASCII(base[cursor + matched]) == keyword[matched] {
                        matched += 1
                    }
                    if matched == keyword.count {
                        best = cursor
                        break
                    }
                }
                cursor += 1
            }
        }
        return best
    }

    /// Slices only hit lines from one binary pass; misses produce no Substring.
    ///
    /// `lineHits` requires the caller to `split` all lines first: on a 42.5 MB /
    /// 1.21M-line candidate, splitting takes 1.17 s while 3% of lines hit. Line
    /// boundaries are ASCII '\n', so a byte cut is always valid UTF-8 and only hit
    /// spans need slicing; numbering matches `split` and hits are the earliest match.
    static func hitLines(
        body: String, foldedKeywords: [[UInt8]], buckets: [[Int]]
    ) -> [(lineNo: Int, line: Substring, hit: Int)] {
        guard !foldedKeywords.isEmpty else { return [] }
        var out: [(lineNo: Int, line: Substring, hit: Int)] = []
        body.utf8.withContiguousStorageIfAvailable { buffer in
            guard let base = buffer.baseAddress else { return }
            let n = buffer.count
            // First pass: byte offset of each line end, excluding '\n'.
            var ends: [Int] = []
            ends.reserveCapacity(n / 40 + 1)
            var i = 0
            while i < n {
                // `\r\n` is a single Character in Swift, so `split(separator: "\n")` never
                // breaks inside it; a line boundary is a '\n' whose preceding byte is not
                // '\r'.
                if base[i] == 10, i == 0 || base[i - 1] != 13 {
                    ends.append(i)
                }
                i += 1
            }
            ends.append(n)
            // Second pass: stop at each line's first hit and slice only that line.
            var lineStart = 0
            for (lineIdx, lineEnd) in ends.enumerated() {
                var hit: Int? = nil
                var offset = lineStart
                while offset < lineEnd, hit == nil {
                    for ki in buckets[Int(foldedASCII(base[offset]))] {
                        let kw = foldedKeywords[ki]
                        guard offset + kw.count <= lineEnd else { continue }
                        var matched = 1
                        while matched < kw.count,
                            foldedASCII(base[offset + matched]) == kw[matched] {
                            matched += 1
                        }
                        if matched == kw.count {
                            hit = offset - lineStart
                            break
                        }
                    }
                    offset += 1
                }
                if let hit, lineEnd > lineStart {
                    let text = String(
                        decoding: UnsafeBufferPointer(
                            start: base + lineStart, count: lineEnd - lineStart),
                        as: UTF8.self)
                    out.append((lineIdx + 1, Substring(text), hit))
                }
                lineStart = lineEnd + 1
            }
        }
        return out
    }

    /// One byte walk over the whole body replaces a `firstMatch` call per line.
    /// On the live space only ~1% of candidate lines mention any keyword; the
    /// other 99% must pay nothing. Line byte ranges come from
    /// the same `split` output the citation loop iterates, so CRLF grapheme
    /// clusters (which `split(separator: "\n")` keeps inside a line) and empty
    /// lines keep their exact numbering. A keyword that would cross a line
    /// boundary is rejected here exactly as a per-line scan would never see it;
    /// this matters for the fallback whole-query term, which can contain
    /// newlines. Returns line index → earliest match byte offset within line.
    static func lineHits(
        body: String, lines: [Substring], foldedKeywords: [[UInt8]],
        buckets: [[Int]]
    ) -> [Int: Int] {
        var hits: [Int: Int] = [:]
        guard !foldedKeywords.isEmpty, !lines.isEmpty else { return hits }
        var lineEnds = [Int]()
        lineEnds.reserveCapacity(lines.count)
        var end = 0
        for line in lines {
            end += line.utf8.count
            lineEnds.append(end)
            end += 1  // the "\n" separator split dropped
        }
        // Indexing `baseAddress` rather than a generic collection subscript: see
        // `firstMatch(_:_:)` — the generic form allocates per byte.
        func walk(_ buffer: UnsafeBufferPointer<UInt8>) {
            guard let base = buffer.baseAddress else { return }
            let n = buffer.count
            var lineIdx = 0
            var lineStart = 0
            var lineEnd = lineEnds[0]
            var lineHasHit = false
            var offset = 0
            while offset < n {
                if offset == lineEnd {
                    // Separator byte: step over it into the next line.
                    lineIdx += 1
                    lineStart = offset + 1
                    lineHasHit = false
                    lineEnd = lineIdx < lineEnds.count ? lineEnds[lineIdx] : n
                    offset += 1
                    continue
                }
                if !lineHasHit {
                    for ki in buckets[Int(foldedASCII(base[offset]))] {
                        let kw = foldedKeywords[ki]
                        guard offset + kw.count <= lineEnd else { continue }
                        var matched = 1
                        while matched < kw.count,
                            foldedASCII(base[offset + matched]) == kw[matched] {
                            matched += 1
                        }
                        if matched == kw.count {
                            hits[lineIdx] = offset - lineStart
                            lineHasHit = true
                            break
                        }
                    }
                }
                offset += 1
            }
        }
        if body.utf8.withContiguousStorageIfAvailable({ walk($0); return true }) == nil {
            let fallback = Array(body.utf8)
            fallback.withUnsafeBufferPointer { walk($0) }
        }
        return hits
    }

    /// A citation must contain the match that justified it, so scoring and the
    /// quoted text come from the same bounded window: the snippet is centred on
    /// the first keyword occurrence and every counted keyword is visible in it.
    /// Matching a whole 2,400-character rollout line and quoting its 240-character
    /// prefix would inject text that never contains the query term at all.
    static func citationSnippet(
        in line: Substring, folded: [[UInt8]], maxLength: Int = 240,
        byteHit: Int? = nil
    ) -> (text: String, score: Int)? {
        let text = String(line)
        // A line that fits the window whole collapses the clamp math to
        // startOffset=0 / endOffset=total: the snippet is the line itself, no
        // ellipses, no Character-offset arithmetic. Taken only when the caller's
        // scan already proved a match exists — unguarded callers (turn digests,
        // settlement summaries) still get nil-on-no-match below.
        if byteHit != nil, text.utf8.count <= maxLength {
            return (text, Self.keywordScore(Substring(text), folded: folded))
        }
        // The match is located on UTF-8 bytes and only then mapped back to a
        // character offset: asking ICU for it cost 1.68 s on 405 surviving file
        // lines (2.25 MB) where the byte scan costs nothing next to the slicing.
        guard let byteHit = byteHit ?? Self.firstMatch(in: line, folded),
            let utf8Index = text.utf8.index(
                text.utf8.startIndex, offsetBy: byteHit, limitedBy: text.utf8.endIndex),
            let hit = String.Index(utf8Index, within: text)
        else { return nil }
        let total = text.count
        let hitOffset = text.distance(from: text.startIndex, to: hit)
        // Context before the match, clamped so the window never runs past the end.
        let startOffset = max(0, min(hitOffset - 80, max(0, total - maxLength)))
        let endOffset = min(total, startOffset + maxLength)
        var snippet = String(text[
            text.index(text.startIndex, offsetBy: startOffset)
                ..< text.index(text.startIndex, offsetBy: endOffset)])
        if startOffset > 0 { snippet = "…" + snippet }
        if endOffset < total { snippet += "…" }
        return (snippet, Self.keywordScore(Substring(snippet), folded: folded))
    }

    /// Keyword hit count: counted on folded bytes without consulting ICU.
    ///
    /// `localizedCaseInsensitiveContains` takes 360 ms over 405 lines / 2.25 MB;
    /// the same folded-byte scan takes 7 ms (51x faster). The citation window is
    /// ≤240 characters, so byte slicing is negligible; ASCII folding matches ICU,
    /// and non-ASCII compares by bytes — Chinese has no case for ICU to fold.
    static func keywordScore(_ text: Substring, folded: [[UInt8]]) -> Int {
        guard !folded.isEmpty else { return 0 }
        let bytes = Array(text.utf8)
        var score = 0
        for keyword in folded where Self.foldedContains(bytes, keyword) {
            score += 1
        }
        return score
    }

    private static func foldedContains(_ bytes: [UInt8], _ keyword: [UInt8]) -> Bool {
        guard !keyword.isEmpty, keyword.count <= bytes.count else { return false }
        let last = bytes.count - keyword.count
        var start = 0
        while start <= last {
            if foldedASCII(bytes[start]) == keyword[0] {
                var matched = 1
                while matched < keyword.count,
                    foldedASCII(bytes[start + matched]) == keyword[matched] {
                    matched += 1
                }
                if matched == keyword.count { return true }
            }
            start += 1
        }
        return false
    }
}
