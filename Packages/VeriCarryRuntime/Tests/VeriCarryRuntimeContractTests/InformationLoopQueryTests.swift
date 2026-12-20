import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Retrieval query suite: client-envelope stripping, question keyword and
/// segmentation rules, envelope-independent demand identity and demand-basis
/// length-prefix encoding.
final class InformationLoopQueryTests: ESISDatabaseTestCase {

    // MARK: - The client envelope is not information (measured 2026-10-29)    /// The observed managed-request shape: a skills list, the memory index, the
    /// date, then the question on the last line. The envelope is client-side
    /// boilerplate that repeats on every turn; only the question is information.
    private static let clientEnvelope = """
        <system-reminder>
        The following skills are available with the Skill tool:

        - skill-creator: Guide for creating effective skills.
        - qoder-canvas:canvas: Create interactive visuals in conversation.

        # autoMemory
        - [代码修改须先获明确授权](user-behavior-4a1ca91f.md) — 准备修改实验脚本时

        # currentDate
        Today's date is 2026-10-29.

        IMPORTANT: this context may or may not be relevant to your tasks.
        </system-reminder>

        """

    func testRetrievalQueryDropsClientEnvelope() {
        let question = "查找跟“合同”相关的文件"
        XCTAssertEqual(
            InformationLoop.retrievalQuery(from: Self.clientEnvelope + question),
            question)
        XCTAssertEqual(
            InformationLoop.retrievalQuery(from: question + "\n" + Self.clientEnvelope),
            question,
            "removal is by block, not by position")
    }

    func testRetrievalQueryKeepsPlainQuestionAndDropsUnclosedTail() {
        XCTAssertEqual(
            InformationLoop.retrievalQuery(from: "  查看跟合同管理相关的资料 \n"),
            "查看跟合同管理相关的资料")
        XCTAssertEqual(
            InformationLoop.retrievalQuery(
                from: "查看合同资料\n<system-reminder>\nskills…"),
            "查看合同资料")
    }

    /// A pure continuation envelope carries no information need: `envelopeStripped`
    /// returns empty so `prepareInfoTurn` can retarget to the genuine
    /// question instead of fabricating a demand from the envelope. `retrievalQuery`
    /// keeps its historical fallback (unchanged); the retarget lives in the caller.
    /// See docs/decisions/ADR_IS_RENDERING_KV_DECOUPLING_20261121.md.
    func testEnvelopeStrippedDetectsPureContinuationEnvelope() {
        let reminder =
            "<system-reminder>\n<total_tokens>15000000 tokens left</total_tokens>\n</system-reminder>"
        XCTAssertEqual(
            InformationLoop.envelopeStripped(reminder), "",
            "a pure budget reminder carries no information need")
        XCTAssertEqual(
            InformationLoop.envelopeStripped(Self.clientEnvelope), "",
            "a pure skills/memory envelope carries no information need")
        let question = "查看参考文件"
        XCTAssertEqual(
            InformationLoop.envelopeStripped(reminder + "\n" + question), question,
            "a genuine question after the envelope survives")
        XCTAssertEqual(
            InformationLoop.envelopeStripped(question + "\n" + reminder), question,
            "removal is by block, not by position")
        XCTAssertEqual(
            InformationLoop.retrievalQuery(from: reminder),
            reminder.trimmingCharacters(in: .whitespacesAndNewlines),
            "retrievalQuery keeps its fallback for a pure envelope")
    }

    /// The body-wide chat scan must keep per-line semantics exactly: a CRLF
    /// grapheme cluster stays inside one line (`split(separator: "\n")` does not
    /// break it), a fallback term containing a bare newline never matches across
    /// the split boundary even when the SQL LIKE prefilter passes the row, and
    /// empty lines still advance the line number.
    func testBodyScanKeepsPerLineBoundarySemantics() throws {
        let (url, db) = try open("body-scan-boundaries")
        defer { db.close(); cleanup(url) }
        let stamp = Date(timeIntervalSince1970: 0)
        func committed(_ content: String) throws {
            let uid = try db.appendChatMessage(
                sessionID: "s", role: "user", content: content,
                model: nil, createdAt: stamp)
            try db.commitChatTurn(
                sessionID: "s", userMessageID: uid, assistantText: "ok",
                model: nil, createdAt: stamp)
        }
        func chatHits(_ query: String) throws -> [InformationLoop.Item] {
            try InformationLoop(database: db).resolve(.init(
                sessionID: "s", clientIdentityID: nil, query: query,
                includeRoots: false, includeChat: true, chatSessionIDs: []))
                .hits.filter { $0.kind == "chat" }
        }
        // "a\r\nb" is one line; the empty second line still counts.
        try committed("a\r\nb\n\nneedle here")
        let crlf = try chatHits("a\r\nb")
        XCTAssertTrue(crlf.contains { $0.lineNo == 1 && $0.lineText == "a\r\nb" },
            "a CRLF grapheme line is cited whole by the fallback CRLF term")
        let needle = try chatHits("needle")
        XCTAssertTrue(needle.contains { $0.lineNo == 3 },
            "the empty line between keeps its number")
        // The LIKE prefilter passes "xb\nny" for the term "b\nn", but no single
        // line contains it: the cross-boundary match must be rejected.
        try committed("xb\nny")
        XCTAssertTrue(try chatHits("b\nn").isEmpty,
            "a term spanning a bare-newline boundary never cites")
    }

    /// A wrapper the sanitizer does not know still must not own the term list:
    /// terms are read from the tail, where the question is.
    func testKeywordsComeFromTheQuestionNotTheEnvelope() {
        let noise = String(
            repeating: "system reminder following skills available ", count: 40)
        let keywords = InfoLoopTextMatcher.keywords(
            in: noise + "查找跟“合同”相关的文件")
        XCTAssertTrue(
            keywords.contains("合同"), "question term must survive: \(keywords)")
        XCTAssertTrue(keywords.contains("文件"))
    }

    /// Two turns whose envelopes differ but whose question is the same are one
    /// demand. That is what makes an exact repeat serveable from the IS instead
    /// of paying a model call.
    func testSameQuestionInDifferentEnvelopesIsOneDemand() throws {
        let (url, db) = try open("envelope-demand")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)
        let question = "查找跟“合同”相关的文件"
        let first = try loop.resolve(.init(
            sessionID: "s-env",
            query: InformationLoop.retrievalQuery(
                from: Self.clientEnvelope + question),
            includeChat: true, chatSessionIDs: ["s-env"], limit: 30))
        let second = try loop.resolve(.init(
            sessionID: "s-env",
            query: InformationLoop.retrievalQuery(
                from: "<system-reminder>\ndate 2026-10-30\n</system-reminder>\n"
                    + question),
            includeChat: true, chatSessionIDs: ["s-env"], limit: 30))
        XCTAssertFalse(first.demandID.isEmpty)
        XCTAssertEqual(first.demandID, second.demandID)
        XCTAssertTrue(second.reused)
    }

    /// A hyphenated identifier is one term. Splitting `ES-IS` on the hyphen used
    /// to leave `is` behind, and `is` is a substring of most English text — the
    /// demand then dragged almost the whole space into the line scan instead of
    /// the rows that share the identifier.
    func testHyphenatedIdentifierStaysOneTerm() throws {
        let terms = InfoLoopTextMatcher.keywords(in: "ES-IS 论文 实验")
        XCTAssertTrue(terms.contains("es-is"), "terms: \(terms)")
        XCTAssertFalse(terms.contains("is"), "terms: \(terms)")
        XCTAssertFalse(terms.contains("es"), "terms: \(terms)")
    }

    /// "Read the last three rounds" asks for rounds, not for a subject, so the
    /// usual term matching cannot answer it: the newest rounds have to be read
    /// by recency. Mentioning a conversation is not enough on its own — only a
    /// question that also points at recency is that kind of question.
    func testRoundAskingQuestionIsRecognised() throws {
        XCTAssertTrue(InformationLoop.asksForRecentTurns("读 is 最近 3 轮信息"))
        XCTAssertTrue(InformationLoop.asksForRecentTurns("最近3轮会话 turn session"))
        XCTAssertTrue(InformationLoop.asksForRecentTurns("show the last two rounds"))
        XCTAssertFalse(InformationLoop.asksForRecentTurns("qoder 会话为什么失败"))
        XCTAssertFalse(InformationLoop.asksForRecentTurns("最近的 trace 里有 swap 吗"))
    }

    /// A table that reads as empty is a packaging fault, and it is silent: no
    /// stop word is removed, no boundary cuts a run, no recency word matches.
    /// These are the counts as built; a zero names the file to look at.
    func testSegmentationTablesAreLoaded() {
        XCTAssertGreaterThan(SegmentationTables.stopwords.count, 0, "stopwords")
        XCTAssertGreaterThan(SegmentationTables.boundaries.count, 0, "boundaries")
        XCTAssertGreaterThan(SegmentationTables.turnSubjects.count, 0, "turn-subject")
        XCTAssertGreaterThan(SegmentationTables.turnRecency.count, 0, "turn-recency")
    }

    /// A checkout that writes CRLF must read the same table as one that writes
    /// LF: `\r\n` is one Character in Swift, so a table split on the "\n"
    /// character alone stays a single line and silently loses every entry.
    func testSegmentationTableReadsEitherLineEnding() {
        XCTAssertEqual(SegmentationTables.entries(in: "# c\n的\n了\n"), ["的", "了"])
        XCTAssertEqual(SegmentationTables.entries(in: "# c\r\n的\r\n了\r\n"), ["的", "了"])
        XCTAssertEqual(SegmentationTables.entries(in: "的\r了\r"), ["的", "了"])
    }
    /// Two different two-file inventories can serialize to the same newline-joined
    /// source stream when POSIX relative paths themselves contain LF. A stable
    /// matching file keeps the cached hit list identical, so the old basis would
    /// incorrectly reuse the previous empty-or-same-hit result.
    func testDemandBasisLengthPrefixesNewlineBearingFileIdentities() throws {
        #if os(Windows)
        // The collision needs a directory name holding a newline, and Windows
        // rejects control characters in names outright: the hazard cannot exist
        // there, so neither can the fixture that proves it is handled.
        throw XCTSkip("a file name cannot carry a newline on Windows")
        #endif
        let (url, db) = try open("stream-basis-newline-collision")
        let root = try makeWorkRoot()
        defer {
            db.close()
            cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }

        let digestA = NativeSHA256.hexDigest(Data("alpha".utf8))
        let digestB = NativeSHA256.hexDigest(Data("beta".utf8))
        let digestC = NativeSHA256.hexDigest(Data("gamma".utf8))

        // Inventory A:
        //   a=<digestB>\nfile:work/b  -> digestA
        //   c                         -> digestC
        let directoryA = root.appendingPathComponent(
            "a=\(digestB)\nfile:work", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directoryA, withIntermediateDirectories: true)
        try write("alpha", to: directoryA, name: "b")
        try write("gamma", to: root, name: "c")
        try write("needle stable match", to: root, name: "z.txt")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: true)

        let loop = InformationLoop(database: db)
        let demand = InformationLoop.Demand(
            sessionID: "s-stream",
            requestIdentity: "stable-request",
            query: "needle",
            rootIDs: ["work"],
            includeChat: false)
        let first = try loop.resolve(demand)
        XCTAssertEqual(first.hits.map(\.itemID), ["file:work/z.txt"])
        XCTAssertFalse(first.reused)

        // Inventory B:
        //   a                         -> digestB
        //   b=<digestA>\nfile:work/c  -> digestC
        // Together with the unchanged z.txt row, the old newline-joined stream
        // has the same bytes and the same record count as inventory A.
        try FileManager.default.removeItem(at: directoryA)
        try FileManager.default.removeItem(at: root.appendingPathComponent("c"))
        try write("beta", to: root, name: "a")
        let directoryB = root.appendingPathComponent(
            "b=\(digestA)\nfile:work", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directoryB, withIntermediateDirectories: true)
        try write("gamma", to: directoryB, name: "c")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: true)

        let second = try loop.resolve(demand)
        XCTAssertEqual(second.hits, first.hits)
        XCTAssertFalse(second.reused,
                       "a changed full source inventory must not alias the prior demand")
        XCTAssertNotEqual(second.demandID, first.demandID)
    }
}
