import Foundation

/// Mechanical digest for tool legs: segment, classify, select, render with
/// citation coordinates.
///
/// The goal is not to say the same thing in fewer words but to preserve the same
/// decisions in fewer words. A tool leg can carry a closed set of five facts:
/// status, error, scale, location, conclusion. A closed set can be enumerated,
/// so no general-purpose text compressor and no model call is needed here.
///
/// Three invariants are held by tests:
/// 1. Pure — the same input always yields the same output, and ordering never
///    depends on hash traversal order.
/// 2. Idempotent — digesting a digest returns it unchanged.
/// 3. Citations reconcile — every line coordinate falls inside the source's line
///    range and the body is a fragment of that source line.
///
/// An unrecognised payload — a shape no extractor handles, or an extractor
/// that produced nothing — is returned verbatim. There is no truncating
/// fallback: a cut is never presented as a selection, so when the digest
/// cannot be trusted the original bytes are kept.
public enum MechanicalDigest {
    public static let version = 4

    /// How wide a folded leg may be rendered. These decide the shape of a fold,
    /// never whether it happens — the shortest candidate wins either way. Set
    /// once at startup from `config.json`; a change re-renders the fold span, so
    /// it must not be applied mid-conversation.
    public struct Budgets: Sendable, Equatable {
        /// Floors, not defaults: `config.json` is a hand-edited trust boundary,
        /// and the extractors subtract from `totalBudget` (`- 200`, `- 160`), so
        /// a value below these makes a digest cut entries or overflow.
        public static let minHeadChars = 200
        public static let minTailChars = 60
        public static let minTotalBudget = 400
        public static let minLineCap = 40

        public private(set) var headChars: Int
        public private(set) var tailChars: Int
        public private(set) var totalBudget: Int
        public private(set) var lineCap: Int

        public init(
            headChars: Int = 900, tailChars: Int = 240,
            totalBudget: Int = 1200, lineCap: Int = 160
        ) {
            self.headChars = max(Self.minHeadChars, headChars)
            self.tailChars = max(Self.minTailChars, tailChars)
            self.totalBudget = max(Self.minTotalBudget, totalBudget)
            self.lineCap = max(Self.minLineCap, lineCap)
        }
    }

    nonisolated(unsafe) public static var budgets = Budgets()

    static var totalBudget: Int { budgets.totalBudget }

    /// A candidate stands in for the source only when it fits the total budget
    /// and is strictly shorter than the source. The bound is inclusive: a
    /// candidate exactly at `totalBudget` still fits, one Character past it is
    /// an over-budget render and the source bytes are kept instead.
    static func preferred(_ candidate: String, over source: String) -> String {
        candidate.count <= totalBudget && candidate.count < source.count
            ? candidate : source
    }

    /// What a leg actually did. The tool name is the one piece of evidence that
    /// cannot be wrong about the operation, while `Shape` only measures features
    /// of the output — a three-hit grep looks like no search at all, and a build
    /// log full of `file:line` looks like a source file.
    ///
    /// Only the two classes where the name beats the measurement get an entry:
    /// listing, edit, read and fetch are already routed correctly by `shape()`,
    /// and a class that changes nothing is a place to get it wrong later.
    public enum Operation: String {
        case search, exec, unknown

        public static func named(_ name: String?) -> Operation {
            guard let name, !name.isEmpty else { return .unknown }
            let lower = name.lowercased()
            let searchKeys = ["grep", "search", "rg", "find", "query"]
            if searchKeys.contains(where: lower.contains) { return .search }
            let execKeys = ["bash", "shell", "exec", "command", "run", "terminal"]
            if execKeys.contains(where: lower.contains) { return .exec }
            return .unknown
        }
    }
    static var lineCap: Int { budgets.lineCap }
    /// A form rule, not a budget: fewer lines leave no repeated shape to segment.
    static let minLines = 12
    static var headChars: Int { budgets.headChars }
    static var tailChars: Int { budgets.tailChars }

    enum Kind: String {
        case conclusion = "结论"
        case evidence = "证据"
        case citation = "引用"
        case process = "过程"
        case noise = "噪音"
    }

    struct Run {
        var template: String
        var sample: String
        var firstLine: Int
        var lastLine: Int
        var count: Int
        var kind: Kind
        var merged = false
    }

    // MARK: - Entry

    public static func toolDigest(
        _ text: String, op: Operation = .unknown
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Idempotent: an existing digest is returned as is, never folded twice.
        guard !trimmed.hasPrefix("[leg ") else { return text }

        // Line coordinates are coordinates into the caller's text: the grid is
        // the source's lines, so a leading blank line is line 1 and is not
        // trimmed away. A trailing newline only terminates the last line.
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        // No size gate: a candidate is used only when it is shorter than the
        // source. When no extractor recognises the payload the source itself is
        // returned verbatim — there is no truncating fallback. The fallback is
        // the caller's own `text`: trimming only feeds the parsers, it must not
        // rewrite bytes that were not folded. The size comparison is against
        // the source itself, not its trimmed core: a payload padded with blank
        // space still folds when the candidate is shorter than what it replaces.
        // The budget is a ceiling for every shape, not only for the log
        // renderer: a hand-edited `lineCap` can push a shape extractor past it,
        // and an over-budget render is never used — the source bytes are kept.
        func best(_ candidate: String) -> String {
            preferred(candidate, over: text)
        }

        // The operation decides when the name knows it; the line shape decides
        // only for names this table does not know. An extractor that produces
        // nothing leaves the payload unrecognised: the source is kept verbatim,
        // so a misclassification costs nothing.
        let form: Shape
        switch op {
        case .search:
            form = .search
        case .exec:
            // `git diff` run through a shell is still a diff; everything else a
            // shell leg emits is a log, even when its lines carry numbers.
            form = shape(lines) == .diff ? .diff : .log
        case .unknown:
            form = shape(lines)
        }

        switch form {
        case .diff:
            return best(diffDigest(lines, bytes: text.utf8.count))
        case .search:
            // A named search with no `path:line` hit is not a search result;
            // an empty extraction keeps the source verbatim instead of
            // claiming "0 hits" about a payload it did not parse.
            let digest = searchDigest(lines, bytes: text.utf8.count)
            return digest.isEmpty ? text : best(digest)
        case .markdown:
            let digest = markdownDigest(lines, bytes: text.utf8.count)
            return digest.isEmpty ? text : best(digest)
        case .code:
            let digest = codeDigest(lines, bytes: text.utf8.count)
            // A code fragment with no structural lines would yield an empty
            // structure table; the source is kept verbatim.
            return digest.isEmpty ? text : best(digest)
        case .log, .prose: break
        }

        // Segmentation needs enough lines for a repeated shape to mean anything;
        // the shape extractors above do not. Line count is a form rule, size is
        // never a criterion: every candidate is compared with the source.
        guard lines.count >= minLines else { return text }

        var runs: [Run] = []
        var index = 0
        while index < lines.count {
            let shape = template(lines[index])
            var end = index
            while end + 1 < lines.count, template(lines[end + 1]) == shape { end += 1 }
            runs.append(Run(template: shape, sample: lines[index],
                            firstLine: index + 1, lastLine: end + 1,
                            count: end - index + 1, kind: classify(lines[index])))
            index = end + 1
        }
        // Non-contiguous runs of the same template fold into the first
        // occurrence; later ones only add to its count instead of taking a
        // line.
        var firstByTemplate: [String: Int] = [:]
        for i in runs.indices {
            if let first = firstByTemplate[runs[i].template] {
                runs[first].count += runs[i].count
                runs[i].merged = true
            } else {
                firstByTemplate[runs[i].template] = i
            }
        }

        // Segmentation applies only to log-shaped legs, where repetition,
        // bracket prefixes and leading path:line are measurable shape evidence.
        // "Log-shaped" is a vote of the lines, not a count on one of them: at
        // least half the non-empty lines must carry a machine feature.
        // Prose (documents, ADRs, explanations) has none of the three and does
        // not fold: compressing a document into a few "done/passed" lines
        // misleads rather than compresses, so the source is kept verbatim.
        guard logShaped(lines: lines) else { return text }
        let meaningful = runs.indices.filter { !runs[$0].merged && runs[$0].kind != .noise }
        // Emptiness is allowed: a leg of progress output alone should not
        // consume a thousand characters of the prefix.
        guard !meaningful.isEmpty else {
            return best("[leg v\(version) lines=\(lines.count) bytes=\(text.utf8.count)] 无结论（仅进度输出）")
        }

        var picked = Set<Int>()
        func take(_ kind: Kind, _ limit: Int) {
            var taken = 0
            for i in runs.indices where !runs[i].merged && runs[i].kind == kind {
                if taken == limit { break }
                picked.insert(i)
                taken += 1
            }
        }
        take(.conclusion, 3)
        take(.evidence, 6)
        take(.citation, 3)
        // What this leg did: one line of context first.
        if let first = meaningful.first { picked.insert(first) }
        // Pure repetition (directory listings, build streams) carries neither a
        // conclusion nor evidence: keep the most frequent line shapes so the
        // model can still tell what the leg emitted.
        if picked.count < 3 {
            let byCount = meaningful.sorted { lhs, rhs in
                if runs[lhs].count != runs[rhs].count { return runs[lhs].count > runs[rhs].count }
                return lhs < rhs
            }
            for i in byCount.prefix(4) where picked.count < 6 { picked.insert(i) }
        }

        var order = picked.sorted()
        func dropOne() -> Bool {
            if let i = order.last(where: { runs[$0].kind == .citation }) {
                order.removeAll { $0 == i }
                return true
            }
            let processes = order.filter { runs[$0].kind == .process }
            if processes.count > 1, let i = processes.last {
                order.removeAll { $0 == i }
                return true
            }
            let evidence = order.filter { runs[$0].kind == .evidence }
            if evidence.count > 3, let i = evidence.last {
                order.removeAll { $0 == i }
                return true
            }
            if order.count > 1 {
                order.removeLast()
                return true
            }
            return false
        }

        var rendered = render(order: order, runs: runs,
                              lineCount: lines.count, bytes: text.utf8.count)
        while rendered.count > totalBudget, dropOne() {
            rendered = render(order: order, runs: runs,
                              lineCount: lines.count, bytes: text.utf8.count)
        }
        // If it will not fold, do not fold: an over-budget render is never cut,
        // the source bytes are kept (rule v4: a cut is not a selection).
        return rendered.count > totalBudget ? text : best(rendered)
    }

    enum Shape { case code, search, diff, markdown, log, prose }

    /// Shape detection counts measurable features only, never what the content
    /// resembles: diff by `@@` and `+++`, search by leading `path:line:`, code by
    /// a line-number prefix, log by repetition, bracket prefixes or leading
    /// path:line. Everything else is treated as prose.
    static func shape(_ lines: [String]) -> Shape {
        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !nonEmpty.isEmpty else { return .prose }
        var hunks = 0, fileHeaders = 0, hits = 0, numbered = 0, headings = 0
        for line in nonEmpty {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("@@") { hunks += 1 }
            if s.hasPrefix("+++ ") || s.hasPrefix("--- ") { fileHeaders += 1 }
            if searchHit(line) != nil { hits += 1 }
            if splitLineNumber(line) != nil { numbered += 1 }
            if isHeading(body(of: line)) { headings += 1 }
        }
        if hunks >= 3 || (hunks >= 1 && fileHeaders >= 2) { return .diff }
        if hits >= 5, hits * 10 >= nonEmpty.count * 3 { return .search }
        // Documents are tested before code: numbered Markdown also satisfies
        // "numbered lines >= 8", but its value is the table of contents, not the
        // declaration lines.
        if headings >= 4 { return .markdown }
        // Gaps in line numbers are normal because read tools number only the
        // matched lines, so only the count is required, not a ratio. With no
        // structural line, `codeDigest` returns empty and the source is kept.
        if numbered >= 8 { return .code }
        return .log
    }

    static func body(of line: String) -> String {
        if let (_, rest) = splitLineNumber(line) { return rest }
        return line
    }

    /// A `#`/`##` heading. `#include`, `#import` and `#!/` do not count.
    static func isHeading(_ body: String) -> Bool {
        let s = body.trimmingCharacters(in: .whitespaces)
        guard s.hasPrefix("#") else { return false }
        let hashes = s.prefix(while: { $0 == "#" }).count
        guard hashes <= 6 else { return false }
        guard s.count > hashes else { return false }
        let next = s[s.index(s.startIndex, offsetBy: hashes)]
        if next == "!" || s.dropFirst(hashes).hasPrefix("include")
            || s.dropFirst(hashes).hasPrefix("import") { return false }
        return next == " " || next == "#"
    }

    // MARK: - Rendering

    // MARK: Shape-specific extraction

    /// Read-file legs: keep structural lines only (assertions, types, functions,
    /// headings), with the source's own line numbers rather than array indices.
    static func codeDigest(_ lines: [String], bytes: Int) -> String {
        var minNumber = Int.max
        var maxNumber = 0
        var numbered = 0
        for raw in lines {
            if let (n, _) = splitLineNumber(raw) {
                minNumber = min(minNumber, n)
                maxNumber = max(maxNumber, n)
                numbered += 1
            }
        }
        var decls: [(Int, String)] = []
        for (i, raw) in lines.enumerated() {
            if let (n, body) = splitLineNumber(raw) {
                if isDeclaration(body) { decls.append((n, body)) }
            } else if numbered == 0 {
                // Array index is a readable coordinate only when the whole leg
                // is unnumbered; mixed with source numbers it collides with them.
                guard !raw.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                if isDeclaration(raw) { decls.append((i + 1, raw)) }
            }
        }
        guard !decls.isEmpty else { return "" }
        var out = header(lineCount: lines.count, bytes: bytes)
        let span = numbered > 0 ? "行号 \(minNumber)-\(maxNumber)，" : ""
        out += "\n[规模] \(span)\(decls.count) 条结构行"
        // Too few structural lines means a function body or window slice: pin
        // both ends, otherwise the digest says only "no declarations here".
        if decls.count <= 2 {
            let filled = lines.indices.filter {
                !body(of: lines[$0]).trimmingCharacters(in: .whitespaces).isEmpty
            }
            for i in [filled.first, filled.last].compactMap({ $0 }) where i >= 0 {
                let text = body(of: lines[i]).trimmingCharacters(in: .whitespaces)
                // Pure tags such as `</system-reminder>` locate nothing.
                guard !text.isEmpty, !(text.hasPrefix("<") && text.hasSuffix(">")) else { continue }
                let n = number(at: i, in: lines)
                // Lines already in the declaration table are not repeated.
                guard !decls.contains(where: { $0.0 == n }) else { continue }
                out += "\n[边界 L\(n)] \(cap(text))"
            }
        }
        var shown = 0
        for (n, body) in decls {
            if shown >= 16 { break }
            if out.count > totalBudget - 200 { break }
            out += "\n[声明 L\(n)] \(cap(body.trimmingCharacters(in: .whitespaces)))"
            shown += 1
        }
        if decls.count > shown { out += "\n[规模] 另有 \(decls.count - shown) 条未列" }
        return out
    }

    /// Documents: table of contents plus the first substantive line of each
    /// section. Headings are structure the author wrote, not a guess.
    static func markdownDigest(_ lines: [String], bytes: Int) -> String {
        let total = lines.filter { isHeading(body(of: $0)) }.count
        guard total >= 4 else { return "" }
        // The closing scale line is inside the budget, not on top of it.
        let budget = max(200, totalBudget - 48)
        var out = header(lineCount: lines.count, bytes: bytes)
        var listed = 0
        var index = 0
        while index < lines.count {
            let b = body(of: lines[index])
            guard isHeading(b) else { index += 1; continue }
            var line = "\n[标题 L\(number(at: index, in: lines))] "
                + cap(b.trimmingCharacters(in: .whitespaces))
            var j = index + 1
            while j < lines.count {
                let inner = body(of: lines[j])
                let s = inner.trimmingCharacters(in: .whitespaces)
                if !s.isEmpty, !isHeading(inner),
                   !s.allSatisfy({ $0 == "-" || $0 == "=" }) {
                    line += "\n  · " + cap(String(s.prefix(200)))
                    break
                }
                j += 1
            }
            if out.count + line.count > budget { break }
            out += line
            listed += 1
            index += 1
        }
        guard listed > 0 else { return "" }
        let scale = listed == total
            ? "\(total) 个标题"
            : "列出 \(listed)/\(total) 个标题"
        return out + "\n[规模] \(scale)"
    }

    /// Use the source's line number when present, otherwise the array index,
    /// which is the line a reader can count to.
    static func number(at index: Int, in lines: [String]) -> Int {
        splitLineNumber(lines[index])?.0 ?? (index + 1)
    }

    /// Search hits: keep the original `path:line: body` lines, at most two per
    /// file, with the scale stated first.
    static func searchDigest(_ lines: [String], bytes: Int) -> String {
        var hits: [(at: Int, path: String, line: Int, raw: String)] = []
        var order: [String] = []
        var counts: [String: Int] = [:]
        for (i, raw) in lines.enumerated() {
            guard let hit = searchHit(raw) else { continue }
            hits.append((i + 1, hit.path, hit.line, raw))
            if counts[hit.path] == nil { order.append(hit.path) }
            counts[hit.path, default: 0] += 1
        }
        guard !hits.isEmpty else { return "" }
        var out = header(lineCount: lines.count, bytes: bytes)
        out += "\n[规模] \(hits.count) 处命中，\(order.count) 个文件"
        var perFile: [String: Int] = [:]
        var shown = 0
        for hit in hits {
            if perFile[hit.path, default: 0] >= 2 { continue }
            perFile[hit.path, default: 0] += 1
            if shown >= 10 || out.count > totalBudget - 200 { break }
            out += "\n[命中 L\(hit.at)] \(cap(hit.raw.trimmingCharacters(in: .whitespaces)))"
            shown += 1
        }
        return out
    }

    /// Diff: scale (additions, deletions, hunk count), file markers and each
    /// hunk header; the bodies are not pasted.
    static func diffDigest(_ lines: [String], bytes: Int) -> String {
        var added = 0
        var removed = 0
        var hunks: [(Int, String)] = []
        var files: [(Int, String)] = []
        for (i, raw) in lines.enumerated() {
            let s = raw.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("@@") { hunks.append((i + 1, s)) }
            else if s.hasPrefix("+++ ") || s.hasPrefix("--- ") { files.append((i + 1, s)) }
            else if s.hasPrefix("+") { added += 1 }
            else if s.hasPrefix("-") { removed += 1 }
        }
        var out = header(lineCount: lines.count, bytes: bytes)
        out += "\n[规模] +\(added) -\(removed)，\(hunks.count) 个 hunk，\(files.count) 个文件标记"
        for (n, body) in files.prefix(2) {
            out += "\n[引用 L\(n)] \(cap(body))"
        }
        var shown = 0
        for (n, body) in hunks {
            if shown >= 8 { break }
            if out.count > totalBudget - 160 { break }
            out += "\n[范围 L\(n)] \(cap(body))"
            shown += 1
        }
        return out
    }

    static func header(lineCount: Int, bytes: Int) -> String {
        "[leg v\(version) lines=\(lineCount) bytes=\(bytes)]"
    }

    /// A line number is a coordinate into a text file: up to seven ASCII
    /// digits, positive. A longer digit run is payload (an id, a hash, a
    /// timestamp), and a sign or padding (`+1`, `0000000001`) is not a digit
    /// run at all.
    static let maxLineDigits = 7

    static func lineNumber(_ text: some StringProtocol) -> Int? {
        guard !text.isEmpty, text.count <= maxLineDigits,
              text.allSatisfy({ $0.isASCII && $0.isNumber }),
              let n = Int(text), n > 0
        else { return nil }
        return n
    }

    /// `C:\` / `C:/` is part of the path, not a `path:line` separator.
    static func strippingDrive(_ s: String) -> (drive: String, rest: String) {
        guard s.count >= 3, let drive = s.first, drive.isLetter,
              s[s.index(after: s.startIndex)] == ":",
              let slash = s.dropFirst(2).first, slash == "\\" || slash == "/"
        else { return ("", s) }
        return (String(s.prefix(2)), String(s.dropFirst(2)))
    }

    /// `path:line:body` as printed by grep -n or ripgrep. The path must look like
    /// a path and the line number must be numeric.
    static func searchHit(_ line: String) -> (path: String, line: Int)? {
        let split = strippingDrive(line)
        let parts = split.rest.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let number = lineNumber(parts[1]) else { return nil }
        let path = split.drive + String(parts[0])
        guard !path.isEmpty,
              path.contains("/") || path.contains("\\") || path.contains(".")
        else { return nil }
        guard path.contains(where: { $0.isLetter }) else { return nil }
        return (path, number)
    }

    /// A leading line-number prefix of `123<tab>`, `123: ` or `123| `. A
    /// timestamp such as `12:30` does not match.
    static func splitLineNumber(_ line: String) -> (Int, String)? {
        var i = line.startIndex
        while i < line.endIndex, line[i] == " " { i = line.index(after: i) }
        var j = i
        var digits = 0
        while j < line.endIndex, line[j].isNumber {
            digits += 1
            j = line.index(after: j)
        }
        guard digits > 0, j < line.endIndex else { return nil }
        let separator = line[j]
        guard separator == "\t" || separator == ":" || separator == "|" else { return nil }
        if separator == ":" {
            let next = line.index(after: j)
            guard next < line.endIndex, line[next] == " " else { return nil }
        }
        guard let number = lineNumber(line[i..<j]) else { return nil }
        // Indentation is preserved because structural detection needs it:
        // `let`/`var` count only at column zero.
        var rest = String(line[line.index(after: j)...])
        if separator == ":", rest.hasPrefix(" ") { rest.removeFirst() }
        return (number, rest)
    }

    static let declarationPrefixes = [
        "class ", "struct ", "enum ", "protocol ", "extension ", "actor ",
        "func ", "def ", "function ", "typealias ", "interface ", "impl ", "trait ",
        "export ", "import ", "from ", "#include", "#import", "typedef ",
        "public ", "private ", "internal ", "open ", "static ", "final ",
        "module ", "namespace ", "package ", "fn ",
        "func(", "sub ", "property ", "case ",
    ]
    /// Weak declarations that count only at column zero; function bodies are
    /// full of them.
    static let weakDeclarationPrefixes = ["let ", "var ", "const "]

    /// A structural line is a Markdown heading or a declaration indented at most
    /// four spaces. Deeper indentation does not count: assignments inside a
    /// function body do not belong in a structure table.
    static func isDeclaration(_ body: String) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count > 2 else { return false }
        if trimmed.hasPrefix("#") { return true }
        let indent = body.prefix(while: { $0 == " " }).count
        guard indent <= 4 else { return false }
        if declarationPrefixes.contains(where: trimmed.hasPrefix) { return true }
        return indent == 0 && weakDeclarationPrefixes.contains(where: trimmed.hasPrefix)
    }

    static func render(order: [Int], runs: [Run], lineCount: Int, bytes: Int) -> String {
        var out = "[leg v\(version) lines=\(lineCount) bytes=\(bytes)]"
        for i in order {
            let run = runs[i]
            let span = run.lastLine > run.firstLine
                ? "L\(run.firstLine)-\(run.lastLine)" : "L\(run.firstLine)"
            let body = cap(run.sample.trimmingCharacters(in: .whitespaces))
            let suffix = run.count > 1 ? " ×\(run.count)" : ""
            out += "\n[\(run.kind.rawValue) \(span)] \(body)\(suffix)"
        }
        return out
    }

    /// Over-long lines are cut at word boundaries, never inside an identifier.
    static func cap(_ text: String) -> String {
        guard text.count > lineCap else { return text }
        let cut = text.index(text.startIndex, offsetBy: lineCap)
        let head = text[..<cut]
        if let space = head.lastIndex(of: " "),
           head.distance(from: head.startIndex, to: space) > lineCap / 2 {
            return String(head[..<space]) + " …"
        }
        return String(head) + "…"
    }

    /// A tool call's arguments are a command or a query, not prose: sentence
    /// selection would cut it mid-flag and lose the target. The head is cut at a
    /// token boundary — the head names what runs, the tail carries the last
    /// flags — and the result is used only when shorter than the source.
    public static func commandDigest(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("[leg ") else { return text }
        // Head and tail must not overlap: a command that fits both budgets
        // together is kept whole, never shown twice over the same middle.
        if trimmed.count <= headChars + tailChars {
            let whole = "[leg 命令 \(trimmed.count) 字]\n" + trimmed
            return whole.count < text.count ? whole : text
        }
        let head = tokenBoundaryPrefix(trimmed, budget: headChars)
        let tail = tokenBoundarySuffix(trimmed, budget: tailChars)
        let digest = "[leg 命令 \(trimmed.count) 字，头 \(head.count) 尾 \(tail.count)]\n"
            + head + "\n…\n" + tail
        return digest.count < text.count ? digest : text
    }

    /// `budget` characters, backed up to the last space so a flag is never split
    /// in half. shortcut: a quoted argument, or a first token longer than the
    /// budget, is cut by characters; upgrade to quote-aware scanning if a leg
    /// ever needs one verbatim.
    static func tokenBoundaryPrefix(_ text: String, budget: Int) -> String {
        let head = String(text.prefix(budget))
        guard text.count > budget, !head.hasSuffix(" "),
              let space = head.lastIndex(of: " "), space > head.startIndex
        else { return head }
        return String(head[..<space])
    }

    /// The same for the tail: `budget` characters from the end, starting at the
    /// next space so the tail begins at a flag instead of inside one. A last
    /// token longer than the budget has no boundary to back up to.
    static func tokenBoundarySuffix(_ text: String, budget: Int) -> String {
        guard text.count > budget else { return text }
        let tail = String(text.suffix(budget))
        guard let cut = tail.firstIndex(where: { $0.isWhitespace }) else { return tail }
        let rest = tail[tail.index(after: cut)...]
        return rest.isEmpty ? tail : String(rest)
    }

    // MARK: - Classification

    /// Log shape is a vote of the lines: at least half the non-empty lines must
    /// carry a measurable machine feature — a template that runs together
    /// (adjacent lines of the same shape), a bracket tag, or a leading
    /// `path:line`.
    ///
    /// Shares, not counts: `≥6` and `≥5` are absolute numbers, so adding filler
    /// lines silently flips the verdict, and an existence test (`∃ one
    /// path:line`) is worse — a single quoted coordinate folds a whole
    /// document. A template that repeats without being adjacent (a cyclic list,
    /// a config section pattern) is not evidence: machine output emits blocks
    /// of one shape, documents cycle. Document-structure lines (bullet, table
    /// row, heading, quote) do not take the repetition vote either: a list
    /// repeats its shape on purpose.
    static func logShaped(lines: [String]) -> Bool {
        // Runs are cut on the source lines, so a blank line breaks a run just
        // as it does for the renderer; only the vote skips blanks.
        var total = 0
        var evidence = 0
        var index = 0
        while index < lines.count {
            let shape = template(lines[index])
            var end = index
            while end + 1 < lines.count, template(lines[end + 1]) == shape { end += 1 }
            let repeated = end > index
            for i in index...end where !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                total += 1
                let line = lines[i]
                if bracketPrefix(line) || strictFileLine(line)
                    || (repeated && !isDocumentStructure(line)) {
                    evidence += 1
                }
            }
            index = end + 1
        }
        return total > 0 && evidence * 2 >= total
    }

    /// A bullet, table row, heading or quote repeats its shape on purpose; a
    /// run of those lines is document formatting, not machine output.
    static func isDocumentStructure(_ line: String) -> Bool {
        let s = line.trimmingCharacters(in: .whitespaces)
        return s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("|")
            || s.hasPrefix("#") || s.hasPrefix(">")
    }

    /// A log line may start with a bracketed tag and continue (`[INFO] ...`,
    /// `[1/37] Compiling`); a config section header (`[profile.release]`, `[[bin]]`)
    /// ends at the bracket and is not log evidence.
    ///
    /// The tag must be an ASCII token, not a prose label: `[background] ...` heads a
    /// document paragraph, `[INFO] ...` heads a log line. A Markdown link
    /// (`[text](url)`) continues with `(` and is not a tag either.
    static func bracketPrefix(_ line: String) -> Bool {
        let s = line.trimmingCharacters(in: .whitespaces)
        guard s.hasPrefix("["), let close = s.firstIndex(of: "]") else { return false }
        let tag = s[s.index(after: s.startIndex)..<close]
        let rest = s[s.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard let first = rest.first else { return false }
        guard first != "]" && first != ";" && first != "#" && first != "(" else { return false }
        guard !tag.isEmpty, tag.allSatisfy({ $0.isASCII }),
              tag.contains(where: { $0.isLetter || $0.isNumber })
        else { return false }
        return true
    }

    /// The line starts with `path:line` and the path holds no space. Every error
    /// line in a log looks like this; prose mentioning `Foo.swift:41` has a
    /// sentence in front of it and does not match.
    static func strictFileLine(_ line: String) -> Bool {
        let s = line.trimmingCharacters(in: .whitespaces)
        guard !s.hasPrefix("[") else { return false }
        let parts = strippingDrive(s).rest.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        let head = String(parts[0])
        guard head.contains("/") || head.contains("\\") || head.contains("."),
              head.contains(where: { $0.isLetter }), !head.contains(" ")
        else { return false }
        return lineNumber(parts[1]) != nil
    }

    static func template(_ line: String) -> String {
        var out = ""
        out.reserveCapacity(line.count)
        var lastWasSpace = false
        var inDigits = false
        for ch in line {
            if ch.isNumber {
                if !inDigits { out.append("#") }
                inDigits = true
                lastWasSpace = false
                continue
            }
            inDigits = false
            if ch == " " || ch == "\t" {
                if !lastWasSpace { out.append(" ") }
                lastWasSpace = true
                continue
            }
            lastWasSpace = false
            out.append(ch)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    static func classify(_ line: String) -> Kind {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.isEmpty || s.count < 3 { return .noise }
        if isNoise(s) { return .noise }
        if isStrongConclusion(s) { return .conclusion }
        if isEvidence(s) { return .evidence }
        if isWeakConclusion(s) { return .conclusion }
        if isCitation(s) { return .citation }
        return .process
    }

    static func isNoise(_ s: String) -> Bool {
        let markers = ["Downloading", "Resolving", "Fetching", "Installing",
                       "npm WARN", "Compiling ", "Building for ", "▸", "⠋", "⠙", "⠹"]
        if markers.contains(where: s.contains) { return true }
        if s.hasSuffix("%"), s.contains(where: { $0.isNumber }) { return true }
        if s.allSatisfy({ $0 == "-" || $0 == "=" || $0 == "." || $0 == " " }) { return true }
        return false
    }

    static func isStrongConclusion(_ s: String) -> Bool {
        let markers = ["BUILD SUCCEEDED", "BUILD FAILED", "Test Suite",
                       "passed", "failed", " tests", "成功", "失败", "完成", "通过", "总计", "合计"]
        return markers.contains(where: s.contains)
    }

    static func isWeakConclusion(_ s: String) -> Bool {
        let markers = ["PASS", "OK", "Done", "ERROR", "exit code", "exit status"]
        return markers.contains(where: s.contains)
    }

    static func isEvidence(_ s: String) -> Bool {
        if fileLine(s) { return true }
        let markers = ["Traceback", "AssertionError", "Exception", "panic:",
                       "fatal error", "error:", "Error:", "error TS", "❌", "✗"]
        return markers.contains(where: s.contains)
    }

    /// A token before `:123` (or `:123:45`) has path shape — a `/` or `.` plus
    /// letters, no space — and the number is positive. A message after the
    /// coordinate does not matter; a timestamp such as `05:07:16` has no path
    /// shape and is rejected.
    static func fileLine(_ s: String) -> Bool {
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        for i in 1..<parts.count {
            let head = parts[i - 1]
            guard !head.isEmpty, !head.contains(" "),
                  head.contains("/") || head.contains("\\") || head.contains("."),
                  head.contains(where: { $0.isLetter })
            else { continue }
            if lineNumber(parts[i]) != nil { return true }
        }
        return false
    }

    static func isCitation(_ s: String) -> Bool {
        if s.hasPrefix("/") || s.hasPrefix("~/") { return true }
        if s.contains("http://") || s.contains("https://") { return true }
        if s.contains("note_id") || s.contains("sha256") { return true }
        if s.range(of: "[0-9A-Fa-f]{40,}", options: .regularExpression) != nil { return true }
        return false
    }
}
