import XCTest
@testable import VeriCarryRuntimeContract

/// Mechanical digest v2 invariants: pure, idempotent, citations reconcile, bounded, may be empty.
final class MechanicalDigestTests: XCTestCase {

    // MARK: - Fixtures

    private func buildLog() -> String {
        var lines: [String] = []
        lines.append("Building for debugging...")
        lines.append("[1/37] Compiling VeriCarryRuntimeContract TurnDigest.swift")
        for i in 1...20 {
            lines.append("[\(i + 1)/37] Compiling VeriCarryRuntimeContract File\(i).swift")
        }
        lines.append("")
        lines.append("/work/repo/Packages/Runtime/Sources/TurnDigest.swift:41:12: error: cannot find 'fooo' in scope")
        lines.append("        let x = fooo(1)")
        lines.append("                   ^~~~")
        lines.append("")
        for i in 1...30 {
            lines.append("note: candidate \(i) did not match the expected type")
        }
        lines.append("")
        lines.append("error: fatal error: build stopped")
        lines.append("BUILD FAILED in 12.4s")
        return lines.joined(separator: "\n")
    }

    private func dirListing() -> String {
        (0..<2000).map { _ in "drwxr-xr-x  27 user staff 864 Dec 2 02:47 ." }
            .joined(separator: "\n")
    }

    private func progressLog() -> String {
        (0..<400).map { i in "Downloading model-\(i).safetensors: \(i % 100)%" }
            .joined(separator: "\n")
    }

    // MARK: - Parsing

    private struct Entry {
        let kind: String
        let start: Int
        let end: Int
        let body: String
    }

    private func entries(_ digest: String) -> [Entry] {
        var out: [Entry] = []
        for raw in digest.split(separator: "\n") {
            let line = String(raw)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let head = line[line.index(after: line.startIndex)..<close]
            let parts = head.split(separator: " ")
            guard parts.count == 2, parts[1].hasPrefix("L") else { continue }
            let span = parts[1].dropFirst()
            let bounds = span.split(separator: "-")
            guard let start = Int(bounds[0]) else { continue }
            let end = bounds.count > 1 ? (Int(bounds[1]) ?? start) : start
            var body = String(line[line.index(after: close)...])
                .trimmingCharacters(in: .whitespaces)
            if let mark = body.range(of: " ×", options: .backwards) {
                body = String(body[..<mark.lowerBound])
            }
            out.append(Entry(kind: String(parts[0]), start: start, end: end, body: body))
        }
        return out
    }

    // MARK: - Invariants

    func testDeterministic() {
        let log = buildLog()
        XCTAssertEqual(MechanicalDigest.toolDigest(log), MechanicalDigest.toolDigest(log))
        let dir = dirListing()
        XCTAssertEqual(MechanicalDigest.toolDigest(dir), MechanicalDigest.toolDigest(dir))
    }

    func testIdempotent() {
        let once = MechanicalDigest.toolDigest(buildLog())
        XCTAssertEqual(MechanicalDigest.toolDigest(once), once)
    }

    func testShortTextUnchanged() {
        let short = "ok: 3 files"
        XCTAssertEqual(MechanicalDigest.toolDigest(short), short)
    }

    /// Render width is configuration; the fold decision is not. The defaults
    /// keep the historical numbers, and a narrower budget narrows the cut of
    /// the one shape that still takes a head/tail cut: a command line.
    func testBudgetsDriveTheCutWidth() {
        XCTAssertEqual(
            MechanicalDigest.Budgets(),
            MechanicalDigest.Budgets(
                headChars: 900, tailChars: 240, totalBudget: 1200, lineCap: 160))
        let saved = MechanicalDigest.budgets
        defer { MechanicalDigest.budgets = saved }
        let text = String(repeating: "x", count: 3000)
        MechanicalDigest.budgets = MechanicalDigest.Budgets(
            headChars: 200, tailChars: 60, totalBudget: 1200, lineCap: 160)
        let narrow = MechanicalDigest.commandDigest(text)
        XCTAssertTrue(narrow.contains("头 200 尾 60"), narrow)
        XCTAssertLessThan(narrow.count, 400)
        MechanicalDigest.budgets = saved
        XCTAssertTrue(MechanicalDigest.commandDigest(text).contains("头 900 尾 240"))
    }

    /// Size is not a criterion: a short leg folds when its shape extraction is
    /// shorter than the source, and stays verbatim when it is not.
    func testShortSearchLegFoldsWhenTheExtractionPays() {
        let text = (1...20)
            .map { "/repo/Sources/File\($0).swift:\($0 * 7): let needle = \($0)" }
            .joined(separator: "\n")
        XCTAssertLessThan(text.count, MechanicalDigest.headChars + MechanicalDigest.tailChars)
        let digest = MechanicalDigest.toolDigest(text, op: .search)
        XCTAssertLessThan(digest.count, text.count, "20 处命中必须折得动")
        XCTAssertTrue(digest.contains("20 处命中"), digest)
        XCTAssertEqual(MechanicalDigest.toolDigest(digest, op: .search), digest)
    }

    /// Every coordinate must land inside a source line, and the body must be findable on that line.
    /// This decides whether a "citation" is a real coordinate or decoration.
    func testCitationsAreRealCoordinates() {
        let log = buildLog()
        let source = log.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let digest = MechanicalDigest.toolDigest(log)
        let parsed = entries(digest)
        XCTAssertFalse(parsed.isEmpty)
        for entry in parsed {
            XCTAssertGreaterThanOrEqual(entry.start, 1, "行号从 1 起：\(entry)")
            XCTAssertLessThanOrEqual(entry.end, source.count, "行号越界：\(entry)")
            XCTAssertLessThanOrEqual(entry.start, entry.end)
            let original = source[entry.start - 1]
            let probe = String(entry.body.trimmingCharacters(in: .whitespaces).prefix(12))
            if !probe.isEmpty, !probe.hasSuffix("…") {
                XCTAssertTrue(original.contains(probe),
                              "摘要正文必须是原文片段：\(probe) ∉ \(original)")
            }
        }
    }

    func testEvidenceKept() {
        let digest = MechanicalDigest.toolDigest(buildLog())
        XCTAssertTrue(digest.contains("TurnDigest.swift:41"), digest)
        XCTAssertTrue(digest.contains("cannot find 'fooo'"), digest)
    }

    func testConclusionKept() {
        let digest = MechanicalDigest.toolDigest(buildLog())
        XCTAssertTrue(digest.contains("BUILD FAILED"), digest)
    }

    /// Pure repetition: 2000 same-shaped directory entries fold into one, stating the repeat scale.
    func testRepeatedLinesCollapse() {
        let digest = MechanicalDigest.toolDigest(dirListing())
        XCTAssertLessThan(digest.count, 400, digest)
        XCTAssertTrue(digest.contains("drwxr-xr-x"), digest)
        XCTAssertTrue(digest.contains("×2000"), digest)
    }

    /// A progress-only leg: empty allowed. A thousand characters that take no prefix.
    func testProgressOnlyBecomesEmpty() {
        let digest = MechanicalDigest.toolDigest(progressLog())
        XCTAssertLessThan(digest.count, 120, digest)
        XCTAssertTrue(digest.contains("无结论"), digest)
    }

    /// Prose/docs are not logs: no repeats, no bracketed prefixes, no leading path:line.
    /// No extractor recognises this shape, so the leg is kept verbatim — a cut
    /// would be presented as a selection, and a doc squeezed into "done" lines
    /// misleads rather than compresses.
    func testProseIsKeptVerbatim() {
        let topics = ["延迟", "内存", "复用", "压实", "锚定", "结算", "依赖", "回退"]
        var lines = [String]()
        for i in 1...60 {
            lines.append("第 \(i) 段：\(topics[i % topics.count]) 仍是一个开放问题，需要继续验证。")
        }
        let doc = lines.joined(separator: "\n")
        let digest = MechanicalDigest.toolDigest(doc)
        XCTAssertEqual(digest, doc, "未识别的形态必须完整回退原文")
    }

    /// An extractor that recognises the shape but yields nothing leaves the
    /// payload unrecognised: the source is returned verbatim, never truncated
    /// and never dressed up as "0 hits".
    func testEmptyExtractionKeepsSourceVerbatim() {
        // Named search, but no line carries a `path:line` coordinate.
        let notSearch = (1...40)
            .map { "note \($0): nothing here looks like a search hit and this line is long enough to lose real information if it were cut" }
            .joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(notSearch, op: .search), notSearch)
        // Numbered lines with no structural line at all: code shape, empty table.
        let notCode = (1...40)
            .map { "\($0)\t        let x\($0) = compute(\($0), seed: \($0 * 7))" }
            .joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(notCode), notCode)
        // Too few lines for segmentation: no shape evidence, keep the source.
        let short = (1...3)
            .map { "line \($0) of a very short leg" }
            .joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(short), short)
    }

    /// A named search keeps its coordinates even when the hit count is too low
    /// for the shape heuristic: the name is evidence, the ratio is only a guess.
    func testNamedSearchKeepsFewHits() {
        var lines = ["Scanning 200 files..."]
        lines.append(contentsOf: (1...40).map { "  note \($0) unrelated padding line" })
        lines.append("/repo/a.swift:12: needle")
        lines.append("/repo/b.swift:7: needle")
        lines.append("/repo/b.swift:9: needle")
        let text = lines.joined(separator: "\n")
        let digest = MechanicalDigest.toolDigest(text, op: .search)
        XCTAssertTrue(digest.contains("3 处命中"), digest)
        XCTAssertTrue(digest.contains("a.swift:12"), digest)
        XCTAssertNotEqual(digest, MechanicalDigest.toolDigest(text),
                          "shape alone must not pick a search here")
    }

    /// Arguments are a command, not prose: both ends survive, the middle does not.
    func testCommandKeepsBothEnds() {
        let command = "curl -s https://api.example.com/v1/x \\\n"
            + String(repeating: "  -d 'k=v' \\\n", count: 200)
            + "  | jq .status"
        let digest = MechanicalDigest.commandDigest(command)
        XCTAssertTrue(digest.hasPrefix("[leg 命令"), digest)
        XCTAssertTrue(digest.contains("curl -s"), digest)
        XCTAssertTrue(digest.hasSuffix("| jq .status"), digest)
        XCTAssertLessThan(digest.count, command.count)
    }

    /// The head cut backs up to a space: half a flag is not a command.
    func testCommandCutsBetweenTokens() {
        let token = String(repeating: "x", count: 500)
        let command = token + " " + String(repeating: "y", count: 2000)
        let digest = MechanicalDigest.commandDigest(command)
        XCTAssertTrue(digest.contains(token + "\n…"), digest)
        XCTAssertFalse(digest.contains(String(repeating: "y", count: 300)), "the long token is not in the head")
        XCTAssertLessThan(digest.count, command.count)
    }

    func testBoundedAndProfitable() {
        let log = buildLog()
        let digest = MechanicalDigest.toolDigest(log)
        XCTAssertLessThanOrEqual(digest.count, MechanicalDigest.totalBudget, "总预算")
        XCTAssertLessThan(digest.count, log.count, "必须真的更短")
    }

    func testLongLineCappedAtWordBoundary() {
        var lines = [String]()
        for i in 1...40 {
            lines.append("2026-12-03T05:07:1\(i % 10)Z verylongwordwithoutspaces\(i)")
        }
        lines.append("BUILD FAILED")
        let digest = MechanicalDigest.toolDigest(lines.joined(separator: "\n"))
        for entry in entries(digest) {
            XCTAssertLessThanOrEqual(entry.body.count, MechanicalDigest.lineCap + 2)
        }
    }

    // MARK: - Shape-specific extraction

    /// Fixtures carry enough lines for their shape; size is not what decides a fold.
    private func diffText() -> String {
        var lines = ["diff --git a/Foo.swift b/Foo.swift",
                     "index 1a2b3c4..5d6e7f8 100644",
                     "--- a/Foo.swift", "+++ b/Foo.swift"]
        for i in 1...3 {
            lines.append("@@ -\(i),12 +\(i),13 @@ func f\(i)()")
            for j in 1...9 {
                lines.append("     context line \(j) of section \(i): let value = compute(\(j), \(i))")
            }
            lines.append("-    old line \(i): return legacy(\(i))")
            lines.append("+    new line \(i): return modern(\(i))")
            lines.append("+    extra line \(i): log(\(i))")
        }
        return lines.joined(separator: "\n")
    }

    /// diff reports only scale, file markers and hunk headers, never body text.
    func testDiffKeepsScaleAndHunks() {
        let text = diffText()
        let digest = MechanicalDigest.toolDigest(text)
        XCTAssertTrue(digest.contains("+6 -3"), digest)
        XCTAssertTrue(digest.contains("3 个 hunk"), digest)
        XCTAssertTrue(digest.contains("@@ -1,12 +1,13 @@ func f1()"), digest)
        XCTAssertFalse(digest.contains("+    new line 1"), digest)
        XCTAssertLessThan(digest.count, text.count)
    }

    private func searchText() -> String {
        var lines = [String]()
        for file in ["Sources/A.swift", "Sources/B.swift", "Sources/C.swift"] {
            for i in 1...4 {
                lines.append("\(file):\(i * 10):    let value\(i) = computeSomethingLongEnoughToBeRealistic(\(i), extra: true, note: \"padding to push this leg past the short-leg identity guard\") // 命中 \(i)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Search hits: keep the source line for each, at most two per file, scale first.
    func testSearchHitsKeepOriginalLines() {
        let text = searchText()
        let digest = MechanicalDigest.toolDigest(text)
        XCTAssertTrue(digest.contains("12 处命中，3 个文件"), digest)
        XCTAssertTrue(digest.contains("Sources/A.swift:10:    let value1 = computeSomethingLongEnoughToBeRealistic(1, extra: true"), digest)
        XCTAssertEqual(digest.components(separatedBy: "Sources/A.swift").count - 1, 2,
                       "每文件最多两条：\(digest)")
    }

    private func codeWindow() -> String {
        var lines = ["1\tfunc f() {"]
        for i in 2...80 {
            lines.append("\(i)\t        let x\(i) = compute(\(i), seed: \(i * 7))")
        }
        lines.append("81\t}")
        return lines.joined(separator: "\n")
    }

    /// Read file: structure lines keep source numbers; body assignments are not structure lines.
    func testCodeWindowKeepsBoundariesAndOriginalNumbers() {
        let text = codeWindow()
        let digest = MechanicalDigest.toolDigest(text)
        XCTAssertTrue(digest.contains("[声明 L1] func f() {"), digest)
        XCTAssertFalse(digest.contains("let x40"), digest)
        XCTAssertTrue(digest.contains("1 条结构行"), digest)
        XCTAssertTrue(digest.contains("[边界 L81] }"), digest)
        XCTAssertLessThan(digest.count, 400, digest)
    }

    /// Numbered Markdown: judged a doc, not code; gives contents + each section's first line.
    func testMarkdownKeepsOutlineAndFirstBodyLine() {
        var lines = ["1\t# 标题", "2\t这一段是引言，讲清楚为什么要写这份文档以及它覆盖的范围，长度要够，否则短腿会原样返回。"]
        for i in 1...5 {
            lines.append("\(i * 4)\t## 第 \(i) 节")
            lines.append("\(i * 4 + 1)\t这一节讲的是第 \(i) 件事。")
            for j in 1...6 {
                lines.append("\(i * 4 + 2)\t更多细节在下面第 \(j) 条：摘要不该把它们全带上，但原文必须足够长以越过兜底线。")
            }
        }
        let text = lines.joined(separator: "\n")
        let digest = MechanicalDigest.toolDigest(text)
        XCTAssertTrue(digest.contains("[标题 L1] # 标题"), digest)
        XCTAssertTrue(digest.contains("· 这一节讲的是第 3 件事。"), digest)
        XCTAssertFalse(digest.contains("更多细节"), digest)
        XCTAssertTrue(digest.contains("6 个标题"), digest)
    }

    /// Line numbers: `123:` needs a trailing space; a timestamp must not be eaten as one.
    func testSplitLineNumberRejectsTimestamp() {
        XCTAssertNil(MechanicalDigest.splitLineNumber("05:07:16 开始构建"))
        XCTAssertNil(MechanicalDigest.splitLineNumber("2026-12-03T05:07:16Z"))
        XCTAssertEqual(MechanicalDigest.splitLineNumber("123\tbody")?.0, 123)
        XCTAssertEqual(MechanicalDigest.splitLineNumber("123: body")?.1, "body")
        XCTAssertEqual(MechanicalDigest.splitLineNumber("  123|   body")?.1, "   body")
    }

    /// `#include` / `#import` / `#!/` are not Markdown headings.
    func testHashDirectivesAreNotHeadings() {
        XCTAssertFalse(MechanicalDigest.isHeading("#include <stdio.h>"))
        XCTAssertFalse(MechanicalDigest.isHeading("#import Foundation"))
        XCTAssertFalse(MechanicalDigest.isHeading("#!/bin/sh"))
        XCTAssertTrue(MechanicalDigest.isHeading("## 2. 裁定"))
    }

    // MARK: - 2026-12-22 review fixes

    /// A config file full of `[section]` headers is not a log: section lines end
    /// at the bracket, so they must not be folded away as process noise.
    func testConfigSectionsAreNotLogShaped() {
        var lines = [String]()
        for i in 1...6 {
            lines.append("[profile.section\(i)]")
            lines.append("opt\(i) = \"value\(i)\"")
            lines.append("lto = true")
        }
        let toml = lines.joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(toml), toml)
        XCTAssertFalse(MechanicalDigest.bracketPrefix("[profile.release]"))
        XCTAssertFalse(MechanicalDigest.bracketPrefix("[[bin]]"))
        XCTAssertTrue(MechanicalDigest.bracketPrefix("[INFO] started"))
        XCTAssertTrue(MechanicalDigest.bracketPrefix("[1/37] Compiling Foo.swift"))
    }

    /// A single quoted `path:line` in prose is one vote out of many, not a
    /// verdict: the leg stays verbatim.
    func testSingleCoordinateDoesNotFoldProse() {
        let topics = ["延迟", "内存", "复用", "压实", "锚定", "结算", "依赖", "回退"]
        var lines = (1...60).map {
            "第 \($0) 段：\(topics[$0 % topics.count]) 仍是一个开放问题，需要继续验证。"
        }
        lines.insert("/repo/Sources/Foo.swift:41: error: quoted in prose", at: 30)
        let doc = lines.joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(doc), doc, "一条坐标不足以把散文判成日志")
    }

    /// A bullet list repeats its shape on purpose: document formatting is not
    /// log evidence.
    func testBulletListDocumentIsNotLogShaped() {
        let list = (1...30)
            .map { "- v2.1.\($0) release notes: see docs for details" }
            .joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(list), list, "列表型文档不得折成过程行")
    }

    /// A log keeps folding when the evidence is a majority of its lines, even
    /// without bracket tags or coordinates: adjacent identical templates.
    func testDenseRepeatedShapeStillFolds() {
        let log = (1...24)
            .map { "step \($0): finished in \($0 * 3) ms" }
            .joined(separator: "\n")
        let digest = MechanicalDigest.toolDigest(log)
        XCTAssertLessThan(digest.count, log.count, "24 行同形步骤仍应折")
        XCTAssertTrue(digest.hasPrefix("[leg v"), digest)
    }

    /// Markdown honours the shared budget and never under-reports the heading count.
    func testMarkdownBudgetAndScale() {
        var md = [String]()
        for i in 1...60 {
            md.append("# Heading \(i)")
            md.append(String(repeating: "body text for section \(i) ", count: 12))
        }
        let text = md.joined(separator: "\n")
        let digest = MechanicalDigest.toolDigest(text)
        XCTAssertLessThanOrEqual(digest.count, MechanicalDigest.totalBudget, digest)
        XCTAssertTrue(digest.contains("/60 个标题"), digest)
        let listed = digest.split(separator: "\n").filter { $0.contains("[标题") }.count
        XCTAssertTrue(digest.contains("列出 \(listed)/60"), digest)
    }

    /// A read window that starts at line 500 reports 500-521, not 1-521.
    func testCodeWindowReportsSourceLineRange() {
        var lines = [String]()
        for i in 500...520 {
            lines.append("\(i)\t    let v\(i) = compute(\(i))")
            if i % 5 == 0 { lines.append("\(i + 1)\tfunc f\(i)() -> Int { return v\(i) }") }
        }
        let digest = MechanicalDigest.toolDigest(lines.joined(separator: "\n"))
        XCTAssertTrue(digest.contains("行号 500-521，"), digest)
        XCTAssertFalse(digest.contains("行号 1-521"), digest)
    }

    /// A render that cannot fit the budget keeps the source; it is never cut.
    func testOverBudgetRenderKeepsSource() {
        let saved = MechanicalDigest.budgets
        defer { MechanicalDigest.budgets = saved }
        MechanicalDigest.budgets = MechanicalDigest.Budgets(
            headChars: 900, tailChars: 240, totalBudget: 400, lineCap: 2000)
        let text = (1...20).map { _ in String(repeating: "y", count: 700) }.joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(text), text)
    }

    /// The progress-only header is only used when it beats the source.
    func testProgressOnlyNeverLongerThanSource() {
        let noise = (1...12).map { _ in "--" }.joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(noise), noise)
    }

    /// An unfolded leg comes back byte-identical, edge whitespace included.
    func testUnfoldedToolLegKeepsOriginalBytes() {
        let topics = ["延迟", "内存", "复用", "压实", "锚定", "结算", "依赖", "回退"]
        var lines = [String]()
        for i in 1...60 {
            lines.append("第 \(i) 段：\(topics[i % topics.count]) 仍是一个开放问题，需要继续验证。")
        }
        let text = "\n  " + lines.joined(separator: "\n") + "\n\n"
        XCTAssertEqual(TurnDigestText.elementDigest(role: "tool", text: text), text)
        XCTAssertEqual(MechanicalDigest.toolDigest(text), text)
        let command = "  echo hi  \n"
        XCTAssertEqual(MechanicalDigest.commandDigest(command), command)
    }

    /// `path:line` and `path:line: message` are coordinates; timestamps are not.
    func testSingleCoordinateIsFileLine() {
        XCTAssertTrue(MechanicalDigest.fileLine("Foo.swift:41"))
        XCTAssertTrue(MechanicalDigest.fileLine("Foo.swift:41: error: nope"))
        XCTAssertTrue(MechanicalDigest.fileLine("/repo/Sources/Foo.swift:41:12"))
        XCTAssertFalse(MechanicalDigest.fileLine("05:07:16 开始构建"))
        XCTAssertTrue(MechanicalDigest.strictFileLine("Sources/A.swift:12: error: x"))
        XCTAssertTrue(MechanicalDigest.strictFileLine("/repo/Sources/Foo.swift:41:12"))
        XCTAssertFalse(MechanicalDigest.strictFileLine("    at /repo/A.swift:41"))
    }

    // MARK: - 2026-12-22 second-round review fixes

    /// A blank line breaks a repeated run just as it does for the renderer: a
    /// document whose paragraphs are spaced apart is not a machine stream.
    func testBlankLinesBreakRepeatedRun() {
        let spaced = (1...12).map { "step \($0) completed" }.joined(separator: "\n\n")
        XCTAssertFalse(MechanicalDigest.logShaped(lines: spaced.components(separatedBy: "\n")))
        XCTAssertEqual(MechanicalDigest.toolDigest(spaced), spaced)
    }

    /// A bracketed prose label is not a log tag: `[background] …` heads a document
    /// paragraph, `[INFO] …` heads a log line.
    func testBracketedProseLabelsAreNotLogEvidence() {
        XCTAssertFalse(MechanicalDigest.bracketPrefix("[背景] 这一段说明约束"))
        XCTAssertFalse(MechanicalDigest.bracketPrefix("[链接](https://example.com)"))
        XCTAssertTrue(MechanicalDigest.bracketPrefix("[INFO] started"))
        XCTAssertTrue(MechanicalDigest.bracketPrefix("[2026-12-22 10:00:00] start"))
        let labels = ["背景", "方案", "约束", "风险", "成本", "期限", "验收", "里程碑",
                      "依赖", "回滚", "监控", "归档", "复盘", "附录"]
        let doc = labels
            .map { "[\($0)] 这一段说明\($0)相关的取舍，句子里没有机器坐标。" }
            .joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(doc), doc, "带方括号标签的文档段落不得折")
    }

    /// Budgets clamp to their floors, so the extractors' `totalBudget - 200`
    /// never overflows, a negative cap never traps, and a floor budget still
    /// lists hits instead of claiming them with none shown.
    func testBudgetsClampToFloors() {
        let floors = MechanicalDigest.Budgets(
            headChars: 200, tailChars: 60, totalBudget: 400, lineCap: 40)
        XCTAssertEqual(
            MechanicalDigest.Budgets(headChars: -1, tailChars: 0, totalBudget: Int.min, lineCap: -5),
            floors)
        let saved = MechanicalDigest.budgets
        defer { MechanicalDigest.budgets = saved }
        MechanicalDigest.budgets = MechanicalDigest.Budgets(
            headChars: -1, tailChars: -1, totalBudget: 1, lineCap: -1)
        let hits = (1...20)
            .map { "Sources/File\($0).swift:\($0 * 3): let value = computeSomething(\($0))" }
            .joined(separator: "\n")
        let search = MechanicalDigest.toolDigest(hits, op: .search)
        XCTAssertTrue(search.contains("[命中 L1]"), search)
        XCTAssertLessThanOrEqual(search.count, MechanicalDigest.totalBudget, search)
        let md = (1...30)
            .map { "## 标题\($0)并带一段比较长的标题文字用于撑开预算\n正文\($0)一些正文内容一些正文内容" }
            .joined(separator: "\n")
        let doc = MechanicalDigest.toolDigest(md)
        XCTAssertLessThanOrEqual(doc.count, MechanicalDigest.totalBudget, doc)
        XCTAssertFalse(MechanicalDigest.commandDigest(String(repeating: "a ", count: 2000)).isEmpty)
    }

    /// `C:\…:41:` is a coordinate: the drive prefix is part of the path.
    func testWindowsPathsAreCoordinates() {
        XCTAssertTrue(MechanicalDigest.strictFileLine("C:\\repo\\Foo.swift:41: error: nope"))
        XCTAssertTrue(MechanicalDigest.strictFileLine("C:/repo/Foo.swift:41:12"))
        XCTAssertTrue(MechanicalDigest.fileLine("C:\\repo\\Foo.swift:41: error"))
        let hit = MechanicalDigest.searchHit("C:\\repo\\Foo.swift:41: error: nope")
        XCTAssertEqual(hit?.path, "C:\\repo\\Foo.swift")
        XCTAssertEqual(hit?.line, 41)
    }

    /// A line number is a coordinate into a text file; a longer digit run is payload.
    func testHugeLineNumbersAreNotCoordinates() {
        XCTAssertNil(MechanicalDigest.splitLineNumber("999999999999999999\tbody"))
        XCTAssertEqual(MechanicalDigest.splitLineNumber("9999999\tbody")?.0, 9_999_999)
        XCTAssertNil(MechanicalDigest.splitLineNumber("10000000\tbody"))
        XCTAssertFalse(MechanicalDigest.strictFileLine("/repo/Foo.swift:999999999999999999: error"))
        XCTAssertNil(MechanicalDigest.searchHit("/repo/Foo.swift:999999999999999999: error"))
    }

    // MARK: - 2026-12-22 third-round review fixes

    /// A leading blank line is a source line: coordinates count the caller's
    /// text from its line 1, not from the first non-blank line.
    func testLeadingBlankLineDoesNotShiftCoordinates() {
        let log = "\n" + (1...14).map { "[INFO] step \($0) done" }.joined(separator: "\n")
        let digest = MechanicalDigest.toolDigest(log)
        XCTAssertTrue(digest.contains("lines=15"), digest)
        XCTAssertTrue(digest.contains("[过程 L2-15]"), digest)
        let hits = "\n" + (1...20)
            .map { "/repo/Sources/File\($0).swift:\($0 * 7): let needle = \($0)" }
            .joined(separator: "\n")
        let search = MechanicalDigest.toolDigest(hits, op: .search)
        XCTAssertTrue(search.contains("[命中 L2] /repo/Sources/File1.swift:7"), search)
    }

    /// A coordinate is a run of ASCII digits: no sign, no over-long padding.
    func testLineNumberRejectsSignsAndPadding() {
        XCTAssertNil(MechanicalDigest.searchHit("/repo/Foo.swift:+1: body"))
        XCTAssertNil(MechanicalDigest.searchHit("/repo/Foo.swift:0000000000000001: body"))
        XCTAssertFalse(MechanicalDigest.strictFileLine("/repo/Foo.swift:+1: error"))
        XCTAssertFalse(MechanicalDigest.fileLine("/repo/Foo.swift:+1: error"))
        XCTAssertNil(MechanicalDigest.splitLineNumber("0000000000000001\tbody"))
        XCTAssertEqual(MechanicalDigest.splitLineNumber("0000001\tbody")?.0, 1)
    }

    /// The tail starts at a token boundary: a flag is not cut in half.
    func testCommandTailStartsAtAToken() {
        let flags = (1...200).map { "--exclude=dir\($0)" }.joined(separator: " ")
        let command = "rsync -a " + flags + " dest"
        let digest = MechanicalDigest.commandDigest(command)
        guard let mark = digest.range(of: "\n…\n") else {
            return XCTFail("expected a folded command: \(digest.prefix(60))")
        }
        let tail = String(digest[mark.upperBound...])
        XCTAssertTrue(tail.hasPrefix("--exclude=dir"), tail)
        XCTAssertTrue(digest.hasSuffix("dest"), String(digest.suffix(40)))
        XCTAssertLessThanOrEqual(tail.count, MechanicalDigest.tailChars)
        // A single token longer than the budget has no boundary to back up to.
        XCTAssertTrue(MechanicalDigest.commandDigest(String(repeating: "x", count: 3000))
            .contains("尾 \(MechanicalDigest.tailChars)]"))
    }

    /// The fold gate compares the candidate with the source itself, not with
    /// its trimmed core: blank-space padding must not keep a foldable payload
    /// verbatim. (Fourth-round review: best() and commandDigest used trimmed.)
    func testBlankPaddedSourceStillFolds() {
        let pad = String(repeating: " ", count: 10_000)
        let hit = pad + "/repo/Foo.swift:12: let needle = 1" + pad
        let search = MechanicalDigest.toolDigest(hit, op: .search)
        XCTAssertLessThan(search.count, hit.count)
        XCTAssertTrue(search.hasPrefix("[leg v"), search)
        XCTAssertTrue(search.contains("/repo/Foo.swift:12"), search)
        let command = pad + "rsync -a " + (1...200).map { "--exclude=dir\($0)" }.joined(separator: " ")
            + " dest" + pad
        let folded = MechanicalDigest.commandDigest(command)
        XCTAssertTrue(folded.hasPrefix("[leg 命令"), String(folded.prefix(40)))
    }

    /// Head and tail share no characters: a padded command that fits both
    /// budgets together is kept whole instead of showing its middle twice
    /// under a cut marker. (Fifth-round review finding 2.)
    func testCommandHeadAndTailDoNotOverlap() {
        let pad = String(repeating: " ", count: 10_000)
        let command = pad + String(repeating: "x", count: 1000) + pad
        let digest = MechanicalDigest.commandDigest(command)
        XCTAssertTrue(digest.hasPrefix("[leg 命令 1000 字]"), String(digest.prefix(40)))
        XCTAssertFalse(digest.contains("…"), digest)
        XCTAssertEqual(digest.filter { $0 == "x" }.count, 1000, "no character is shown twice")
    }

    /// The budget holds for the shape extractors too: a `lineCap` wider than
    /// the budget cannot push a digest past it — the source is kept instead.
    /// (Fifth-round review finding 3.)
    func testOverBudgetShapeDigestKeepsSource() {
        let saved = MechanicalDigest.budgets
        defer { MechanicalDigest.budgets = saved }
        MechanicalDigest.budgets = MechanicalDigest.Budgets(
            headChars: 900, tailChars: 240, totalBudget: 400, lineCap: 2000)
        let long = String(repeating: "a", count: 2000)
        let code = (1...10).map { "\($0)\tfunc f\($0)() { \(long) }" }.joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(code), code)
        let diff = (["--- a/old", "+++ b/new"]
            + (1...5).map { "@@ -\($0),1 +\($0),1 @@ \(long)" } + ["+x"])
            .joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(diff), diff)
        let search = (1...5).map { "/repo/F\($0).swift:\($0): \(long)" }.joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(search, op: .search), search)
        // Markdown: a heading too wide for the outline budget is not rendered;
        // the source is what comes back.
        let heading = String(repeating: "h", count: 400)
        let markdown = (1...5).map { "# \(heading) \($0)" }.joined(separator: "\n")
        XCTAssertEqual(MechanicalDigest.toolDigest(markdown), markdown)
    }

    /// The total budget is inclusive: a candidate exactly at it is used, one
    /// Character past it falls back to the source, and an equal-length
    /// candidate buys nothing so the source stays.
    func testBudgetBoundaryIsInclusive() {
        let saved = MechanicalDigest.budgets
        defer { MechanicalDigest.budgets = saved }
        MechanicalDigest.budgets = MechanicalDigest.Budgets(
            headChars: 900, tailChars: 240, totalBudget: 400, lineCap: 160)
        let source = String(repeating: "s", count: 1000)
        let exact = String(repeating: "d", count: 400)
        XCTAssertEqual(MechanicalDigest.preferred(exact, over: source), exact)
        XCTAssertEqual(
            MechanicalDigest.preferred(String(repeating: "d", count: 401), over: source),
            source)
        XCTAssertEqual(MechanicalDigest.preferred(source, over: source), source)
    }
}
