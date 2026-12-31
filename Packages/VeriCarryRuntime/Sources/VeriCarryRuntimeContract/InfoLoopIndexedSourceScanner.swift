import Foundation

extension InformationLoop {
    /// Project judgments and indexed fact bodies. `is_search_indexed` covers
    /// settlement payloads and their summaries plus the same fact text; these
    /// objects rank above chat copies by source tier and are closed outside
    /// identity scope.
    func scanIndexedSources(
        context: ResolutionContext,
        keywords: [String],
        foldedKeywords: [[UInt8]],
        firstByteBuckets: [[Int]]
    ) throws {
        // Indexed fact bodies. `is_search_indexed` covers settlement payloads and
        // their summaries plus the same fact text (migration v58). These objects
        // rank above chat copies by source tier; closed outside identity scope.
        //
        // Judgments skip this projection: each brief generation is an object, so multi-term
        // queries evict the current one; fetch per kind, newest (`projectNotesMatchingAny`).
        context.markPhase("roots")
        try database.projectNotesMatchingAny(terms: keywords, limit: context.limit)
            .forEach { note in
                try InformationLoop.checkCancellation()
                let kind = note.kind.split(separator: "@").first.map(String.init)
                    ?? note.kind
                let locator = "note:\(kind):\(note.noteID)"
                guard !context.demand.excludeItemIDs.contains(locator) else { return }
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
                    // through `is/object`; the hit line alone usually says "yes" or
                    // "no", so the line above and below ride along and `lineNo`
                    // marks where the quoted range starts.
                    let start = max(0, idx - 1)
                    let end = min(lines.count - 1, idx + 1)
                    let quoteContext = lines[start...end]
                        .filter { !$0.isEmpty }
                        .map { String($0.prefix(240)) }
                        .joined(separator: "\n")
                    context.appendScored(Item(
                        itemID: "object:\(note.objectID)", kind: "note",
                        locator: locator, lineNo: start + 1,
                        lineText: quoteContext.isEmpty ? snippet.text : quoteContext,
                        sourceSHA256: note.objectID,
                        recordedAt: note.recordedAt),
                                 score: snippet.score, judged: true)
                }
                // When a hit spans lines or sits in an overlong line, the quote window cannot be
                // extracted; the judgment is still emitted: it is a judgment, not an optional fact.
                if emitted == 0 {
                    let head = note.claim.split(separator: "\n")
                        .first.map(String.init) ?? note.claim
                    context.appendScored(Item(
                        itemID: "object:\(note.objectID)", kind: "note",
                        locator: locator, lineNo: 1,
                        lineText: String(head.prefix(240)),
                        sourceSHA256: note.objectID,
                        recordedAt: note.recordedAt), score: 1, judged: true)
                }
            }
        context.markPhase("notes")
        if context.demand.clientIdentityID == nil
            || context.demand.clientIdentityID == ESISDatabase.ownerNamespace {
            try database.forEachSearchableObjectRow(matchingAny: keywords) { row in
                try InformationLoop.checkCancellation()
                guard row.noteID == nil else { return }
                guard !context.demand.excludeItemIDs.contains("object:\(row.objectID)")
                else { return }
                context.candidatesExamined += 1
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
                    context.appendScored(Item(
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
    }
}
