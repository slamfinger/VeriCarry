import XCTest

@testable import VeriCarryRuntimeContract

/// L44 mechanical digest tier: deterministic, zero model calls, output is what lands in the DB.
/// Same in, same out — the byte-stable source for the render prefix and the retrieval word list.
final class TurnDigestMechanicalTests: XCTestCase {
    func testDeterministicSameInputSameOutput() {
        let q = "为什么压实边界移动会导致冷重建？"
        let a = "检查点处边界跳变，有界 brief 前缀冷重建一次，按间隔摊薄。其余轮次边界固定。"
        let first = TurnDigestText.mechanical(question: q, answer: a)
        let second = TurnDigestText.mechanical(question: q, answer: a)
        XCTAssertEqual(first.digest, second.digest)
        XCTAssertEqual(first.keywords, second.keywords)
        XCTAssertFalse(first.digest.isEmpty)
        XCTAssertTrue(first.digest.hasPrefix("问题："))
        XCTAssertTrue(first.digest.contains("回答要点"))
    }

    func testKeywordsBoundedAndStable() {
        let q = "信息空间的内容寻址结算怎么保证新鲜度"
        let a = "结算绑定 model 身份与 payload 摘要，源变更即失效。依赖闭包声明随之提交。"
        let keywords = TurnDigestText.mechanicalKeywords(question: q, answer: a)
        XCTAssertFalse(keywords.isEmpty)
        XCTAssertLessThanOrEqual(keywords.count, 8)
        XCTAssertEqual(Set(keywords).count, keywords.count, "关键词不得重复")
        for term in keywords {
            XCTAssertLessThanOrEqual(term.count, 8)
        }
        let again = TurnDigestText.mechanicalKeywords(question: q, answer: a)
        XCTAssertEqual(keywords, again)
    }

    func testKeywordExcludesStopwordFragments() {
        let keywords = TurnDigestText.mechanicalKeywords(
            question: "这个可以吗",
            answer: "没有其他需要。")
        XCTAssertFalse(keywords.contains("这个"))
        XCTAssertFalse(keywords.contains("没有"))
    }

    func testLatinTokensEnterKeywords() {
        let q = "How does RTK fix initialization work?"
        let a = "Carrier phase ambiguity resolution enables centimeter positioning with base rover correction."
        let keywords = TurnDigestText.mechanicalKeywords(question: q, answer: a)
        XCTAssertTrue(keywords.contains("carrier") || keywords.contains("ambiguity"),
                      "拉丁词应入关键词：\(keywords)")
    }

    func testLongAnswerTruncatedBounded() {
        let a = String(repeating: "这是一段很长的回答内容，用于验证截断有界。", count: 500)
        let out = TurnDigestText.mechanical(question: "长轮截断", answer: a)
        XCTAssertLessThan(out.digest.count, 500)
    }

    func testEmptyAnswerStillProducesQuestionDigest() {
        let out = TurnDigestText.mechanical(question: "只有问题的轮次", answer: "   ")
        XCTAssertFalse(out.digest.isEmpty)
        XCTAssertTrue(out.digest.contains("只有问题的轮次"))
    }

    func testPointersRankIdentifierOverPathAndKeepSourceOrderWithinKind() {
        let a = "见 /opt/demo/doc/plan.md，裁定 c7687e1d 与 8C3A8BD9-51CA-47AB-99C7-6E9E8FD1CAEA。"
        let pointers = TurnDigestText.evidencePointers(in: a)
        XCTAssertEqual(pointers.first, "8C3A8BD9-51CA-47AB-99C7-6E9E8FD1CAEA")
        XCTAssertTrue(pointers.contains("c7687e1d"))
        XCTAssertTrue(pointers.contains("/opt/demo/doc/plan.md"))
        XCTAssertEqual(Array(pointers.prefix(2)).count, 2)
        XCTAssertEqual(pointers[0], "8C3A8BD9-51CA-47AB-99C7-6E9E8FD1CAEA",
                       "UUID 先于 sha/路径，与正文出现顺序无关")
    }

    func testPointersDoNotSplitUUIDIntoShaFragments() {
        let a = "只给一个 id：8C3A8BD9-51CA-47AB-99C7-6E9E8FD1CAEA。"
        XCTAssertEqual(
            TurnDigestText.evidencePointers(in: a),
            ["8C3A8BD9-51CA-47AB-99C7-6E9E8FD1CAEA"])
    }

    func testPointersBoundedToFour() {
        let a = "a1b2c3d a2b3c4d a3b4c5d a4b5c6d a5b6c7d"
        let pointers = TurnDigestText.evidencePointers(in: a)
        XCTAssertEqual(pointers.count, 4)
        XCTAssertEqual(pointers, ["a1b2c3d", "a2b3c4d", "a3b4c5d", "a4b5c6d"])
    }

    func testDigestCarriesPointersAndNoBraceWhenAbsent() {
        let with = TurnDigestText.mechanical(
            question: "合并了吗", answer: "已合并 63fed90，见 /opt/demo/Settings.swift。")
        XCTAssertTrue(with.digest.contains("{63fed90 /opt/demo/Settings.swift}"),
                      with.digest)
        let without = TurnDigestText.mechanical(
            question: "结论如何", answer: "成立，先上。")
        XCTAssertFalse(without.digest.contains("{"))
    }

    /// Element digest: short ones unchanged, long ones bounded, same input same output.
    /// These three make the "element key ledger" hold: ledger = element count, prefix bytes stable.
    func testElementDigestIdentityForShortText() {
        let short = "完整性已确认——clone 完整：115 个 .bas 拆分文件。"
        XCTAssertEqual(TurnDigestText.elementDigest(role: "assistant", text: short), short)
        XCTAssertEqual(TurnDigestText.elementDigest(role: "tool", text: short), short)
    }

    /// Owner ruling 2026-12-04 (B): an assistant element folds by sentence
    /// selection at ~40% instead of being kept verbatim. The opening sentence
    /// always survives — that is where the reply states its conclusion — and no
    /// sentence is rewritten.
    func testAssistantFoldsBySelection() {
        let answer = "先给结论：替换成立，前缀稳定。" + String(repeating: "这一段是过程叙述，不含判定。", count: 90)  // ~1400 chars
        let folded = TurnDigestText.elementDigest(role: "assistant", text: answer)
        XCTAssertTrue(folded.hasPrefix("[元素摘要·assistant"), "it must fold")
        XCTAssertTrue(folded.contains("先给结论：替换成立"), "the conclusion sentence is always kept")
        XCTAssertLessThan(folded.count, answer.count * 3 / 5, "selection must actually save bytes")
        XCTAssertLessThan(folded.count, answer.count)
    }

    /// No size floor: an element between the old 800-character line and the
    /// budget still folds, because the digest is shorter than the source.
    func testAssistantFoldsBelowTheOldFloor() {
        let answer = "结论：门已拆。" + String(repeating: "这一段是补充说明。", count: 50)
        XCTAssertLessThan(answer.count, 800)
        let folded = TurnDigestText.elementDigest(role: "assistant", text: answer)
        XCTAssertTrue(folded.hasPrefix("[元素摘要·assistant"), folded)
        XCTAssertTrue(folded.contains("结论：门已拆"), folded)
        XCTAssertLessThan(folded.count, answer.count)
    }

    /// A conclusion stated deep in a long answer is selected, not cut away with
    /// the middle of the text.
    func testAssistantKeepsDeepConclusionSentence() {
        var lines: [String] = []
        for i in 0..<40 { lines.append("第\(i + 1)步继续核对预算表，与本轮判定无关。") }
        lines.insert("结论：根因在超时重发，落账必须为空。", at: 20)
        let text = lines.joined(separator: "\n")
        let folded = TurnDigestText.elementDigest(role: "assistant", text: text)
        XCTAssertTrue(folded.contains("根因在超时重发"), "a mid-text conclusion must survive selection")
        XCTAssertLessThan(folded.count, text.count * 3 / 5, "filler must not survive at full length")
        XCTAssertFalse(folded.contains("第25步"), "plain filler between cues is what selection drops")
    }

    /// Determinism is what makes the rendered prefix byte-stable; a digest that
    /// folds is also idempotent, so a stored digest fed back is never refolded.
    func testAssistantFoldIsDeterministicAndIdempotent() {
        let text = String(repeating: "核对第\(1)行单价差异，结论一致。", count: 120)
        let first = TurnDigestText.elementDigest(role: "assistant", text: text)
        let second = TurnDigestText.elementDigest(role: "assistant", text: text)
        XCTAssertEqual(first, second)
        XCTAssertEqual(TurnDigestText.elementDigest(role: "assistant", text: first), first)
    }

    func testElementDigestBoundedAndDeterministic() {
        let long = String(repeating: "drwxr-xr-x  27 user staff 864 Dec 2 02:47 .\n", count: 2000)
        let first = TurnDigestText.elementDigest(role: "tool", text: long)
        let second = TurnDigestText.elementDigest(role: "tool", text: long)
        XCTAssertEqual(first, second)
        XCTAssertLessThan(first.count, 2000, "工具读数必须被折掉才是摘要")
        // From 2026-12-03 the tool leg uses segmented digests: same-shaped repeated lines fold into
        // one with a size note, no longer relying on "head 900 + tail 240" for positions.
        XCTAssertTrue(first.contains("drwxr-xr-x"), "要留住这条腿吐了什么")
        XCTAssertTrue(first.contains("×2000"), "要说明重复规模")
    }

    // MARK: - Regressions for three measured defects of 2026-12-03

    /// Latin punctuation ends a sentence only before space/end: `127.0.0.1:8000`, `config.toml`
    /// must not be split into two sentences. Chinese full stops still break.
    func testLatinSentenceBoundaryNeedsWhitespace() {
        let out = TurnDigestText.mechanical(
            question: "看看 127.0.0.1:8000 和 config.toml 是不是同一处",
            answer: "是的。")
        XCTAssertTrue(out.digest.contains("127.0.0.1:8000"), "点不能切断地址：\(out.digest)")
        XCTAssertTrue(out.digest.contains("config.toml"), "点不能切断文件名：\(out.digest)")
        XCTAssertTrue(out.digest.hasSuffix("回答要点：是的。"), "中文句号仍然断句：\(out.digest)")
    }

    /// Keywords must be findable in the source: no joins across the Q/A seam or across punctuation.
    func testKeywordsAreSubstringsOfSource() {
        let q = "第一问：只回答两个字"
        let a = "收到。收到。"
        let keywords = TurnDigestText.mechanicalKeywords(question: q, answer: a)
        for term in keywords {
            let lower = term.lowercased()
            XCTAssertTrue(
                q.lowercased().contains(lower) || a.lowercased().contains(lower),
                "\(term) 不是原文子串：\(keywords)")
        }
        XCTAssertFalse(keywords.contains("问只"))
        XCTAssertFalse(keywords.contains("到收"))
    }

    /// "Briefing not injected" is our own echo too, and must not be written as the answer.
    func testMissingBriefReceiptStripped() {
        let out = TurnDigestText.mechanical(
            question: "cli", answer: "简报未注入\n真正的回答在这里。")
        XCTAssertFalse(out.digest.contains("简报未注入"))
        XCTAssertTrue(out.digest.contains("真正的回答"))
    }

    // MARK: - 2026-12-06 first real compression: no conclusion when the answer is a heading

    /// A real compression line once read "question: installed. Answer points: ## Conclusion." — the
    /// question present, conclusion absent. Headings are structure, so take the text after them.
    func testAnswerHeadingIsNotTheConclusion() {
        let out = TurnDigestText.mechanical(
            question: "装机了吗",
            answer: "## 结论\n\n已安装版本已核对通过；本地应答已跑通。\n\n| 项 | 读数 |")
        XCTAssertFalse(out.digest.contains("## 结论"), out.digest)
        XCTAssertTrue(
            out.digest.contains("已安装版本已核对通过；本地应答已跑通"), out.digest)
        XCTAssertFalse(out.digest.contains("\n"), "摘要必须是一行：\(out.digest)")
        XCTAssertTrue(out.digest.hasSuffix("。"), out.digest)
    }

    /// Table headers, rules and code fences are not sentences; skip them, take the first body line.
    func testStructuralLinesAreSkipped() {
        let out = TurnDigestText.mechanical(
            question: "读数",
            answer: "| 项 | 读数 |\n|---|---|\n\n结论是装载通过。")
        XCTAssertTrue(out.digest.contains("结论是装载通过"), out.digest)
        let fenced = TurnDigestText.mechanical(
            question: "命令", answer: "```\nswift test\n```\n测试全绿。")
        XCTAssertTrue(fenced.digest.contains("测试全绿"), fenced.digest)
    }

    /// With only structure lines, fall back to the source; never drop the answer whole.
    func testStructureOnlyAnswerFallsBackToText() {
        let out = TurnDigestText.mechanical(
            question: "表", answer: "| 甲 | 乙 |\n|---|---|")
        XCTAssertTrue(out.digest.contains("甲"), out.digest)
    }

    /// If the user message is a source header, keep "first line = identity": merging the whole
    /// header into the question drags fields like document_id in (2026-12-06 CI hit this on #457).
    func testStructuredQuestionKeepsItsFirstLine() {
        let q = "source_id: C60C1378\nversion: 2\ndocument_id: IS-NOTE\nvalue: x"
        let out = TurnDigestText.mechanical(question: q, answer: "收到。")
        XCTAssertTrue(out.digest.hasPrefix("问题：source_id: C60C1378。"), out.digest)
        XCTAssertFalse(out.digest.contains("document_id:"), out.digest)
    }
}
