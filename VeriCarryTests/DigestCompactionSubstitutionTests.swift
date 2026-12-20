import Foundation
import XCTest
import LOCALBCore
import VeriCarryRuntimeContract

@testable import VeriCarry

/// Digest compaction brief, trigger policy and checkpoint rendering anchors.
///
/// Behaviour-split from the former DigestPrefixSubstitutionTests monolith.
final class DigestCompactionSubstitutionTests: DigestPrefixSubstitutionTestCase {

    /// Form ② compactor pure function: bounded by char budget, deterministic,
    /// short input untouched. The decoupled producer swap point.
    func testCompactionBriefIsBoundedAndDeterministic() {
        let digests = (1...20).map {
            (turnIndex: $0, digest: String(repeating: "x", count: 100))
        }
        let a = DigestPrefixCompaction.brief(digests, budgetChars: 500)
        let b = DigestPrefixCompaction.brief(digests, budgetChars: 500)
        XCTAssertEqual(a, b, "deterministic")
        XCTAssertEqual(a.count, 500, "the budget is the whole text, ellipsis included")
        XCTAssertTrue(a.contains("…"), "the elision is marked")
        XCTAssertTrue(a.hasSuffix("x"), "the tail survives: the newest turn is the one opened")
        XCTAssertEqual(
            DigestPrefixCompaction.brief([(1, "short")], budgetChars: 500),
            "t1: short", "short input untouched")
    }

    func testCompactionPreservesWholeSourceCarriers() throws {
        let source = """
        [L3 source records t2]
        source_id: C60C1378-2740-4B57-9EB9-1F0F4E2AA306
        version: 2
        status: current
        supersedes: 91A72DB4-A5D9-415F-A238-9ABE1D12C8B2
        value: C fileScan 提效已实施提交 d664d12
        [/L3 source records t2]
        """
        let digests = [
            (turnIndex: 1, digest: String(repeating: "叙", count: 200)),
            (turnIndex: 2, digest: String(repeating: "叙", count: 200) + "\n" + source),
        ]
        let brief = DigestPrefixCompaction.briefPreservingSources(
            digests, sourceBlocks: [source], budgetChars: source.count + 100)
        XCTAssertTrue(brief?.hasPrefix(source) == true)
        XCTAssertTrue(brief?.contains("C60C1378-2740-4B57-9EB9-1F0F4E2AA306") == true)
        XCTAssertEqual(brief?.components(separatedBy: source).count ?? 0, 2,
                       "a digest that already carries the source must not duplicate it during compaction")
        XCTAssertLessThanOrEqual(brief?.count ?? Int.max, source.count + 100)
        let oneSpare = DigestPrefixCompaction.briefPreservingSources(
            digests, sourceBlocks: [source], budgetChars: source.count + 1)
        XCTAssertTrue(oneSpare?.hasPrefix(source) == true)
        XCTAssertLessThanOrEqual(oneSpare?.count ?? Int.max, source.count + 1,
                                 "a single spare character cannot overflow the budget")
        XCTAssertEqual(
            DigestPrefixCompaction.briefPreservingSources(
                digests, sourceBlocks: [source], budgetChars: source.count),
            source, "an exact budget keeps only the complete carrier")
        // Below one carrier the brief must still exist: refusing it handed the
        // longest sessions back to the per-turn chain. What is given up is the
        // middle of the quote, not the whole index — and the anchor line keeps
        // the facts either way.
        let tight = DigestPrefixCompaction.briefPreservingSources(
            digests, sourceBlocks: [source], budgetChars: source.count - 1)
        let tightText = try XCTUnwrap(tight)
        XCTAssertLessThanOrEqual(tightText.count, source.count - 1)
        XCTAssertTrue(tightText.hasPrefix("[L3 source records t2]"),
                      "the opening of the carrier survives")
        XCTAssertTrue(tightText.hasSuffix("t2]"),
                      "the closing marker sits at the tail and survives")
    }

    /// KEY-ANCHORED brief (owner 2026-11-23): when truncation would drop later
    /// digests, the verbatim fact tokens from ALL turns survive in the anchor
    /// (the old prefix-only cap dropped late-turn keys ⇒ perf-full normal 7/29).
    /// Narrative prose is the lossy part; precise codes/values are preserved.
    func testCompactionBriefPreservesLateTurnFacts() {
        let digests = [
            (turnIndex: 1, digest: String(repeating: "叙", count: 200)),
            (turnIndex: 2, digest: "结构混凝土强度等级 C45、沥青摊铺温度 155℃、路基压实度 98%"),
            (turnIndex: 3, digest: String(repeating: "叙", count: 200)),
            (turnIndex: 4, digest: "质保金预留比例 5.5%、缺陷责任期 850天、项目编号 X-9942、监理通知单 JL-3105"),
        ]
        let brief = DigestPrefixCompaction.brief(digests, budgetChars: 300)
        XCTAssertTrue(brief.hasPrefix("事实锚点"), "anchor leads when truncating")
        for key in ["C45", "155℃", "98%", "5.5%", "850", "X-9942", "JL-3105"] {
            XCTAssertTrue(brief.contains(key), "late-turn fact \(key) must survive truncation")
        }
        XCTAssertLessThanOrEqual(brief.count, 301, "prefix bound holds")
        XCTAssertEqual(brief, DigestPrefixCompaction.brief(digests, budgetChars: 300),
                       "deterministic")
        // No facts ⇒ anchor empty ⇒ the narrative is trimmed at both ends.
        let prose = DigestPrefixCompaction.brief(
            (1...10).map { (turnIndex: $0, digest: String(repeating: "x", count: 100)) },
            budgetChars: 200)
        XCTAssertFalse(prose.hasPrefix("事实锚点"), "no fact tokens ⇒ no anchor line")
        XCTAssertTrue(prose.contains("…"))
        XCTAssertEqual(prose.count, 200)
    }

    func testCompactionBriefKeepsRelationsAtomicAndDeduplicated() {
        let facts = "30 min、4–20 mA、2.40 MPa、WT-IF-004 版本 3、版本2、EN-DOC-003、C45"
        let digests = [
            (turnIndex: 1, digest: String(repeating: "叙", count: 2000)),
            (turnIndex: 2, digest: facts + "；4–20 mA 再次出现"),
        ]
        let brief = DigestPrefixCompaction.brief(digests, budgetChars: 500)
        XCTAssertTrue(brief.hasPrefix("事实锚点（逐字保留）：\(facts)\n"))
        // The anchor is the dedupe authority: every relation is listed there once.
        // The narrative now keeps both ends, so the newest turn's own prose — which
        // says 4–20 mA twice — may repeat a fact the anchor already carries. That is
        // quoted text, not a second index entry, so the assertion is scoped to the
        // anchor line instead of the whole brief.
        let anchorLine = brief.components(separatedBy: "\n")[0]
        XCTAssertEqual(anchorLine.components(separatedBy: "4–20 mA").count - 1, 1)
    }

    func testCompactionBriefGeneralizesEngineeringUnits() {
        let facts = "0.5 mm、12 min、8 mA、2.35 m、90 d、25 m³/h、70 km/h、3 kW、10 kg/m³、4 m/s、5 kWh、50 Hz、20 ℃、30%、850天"
        let digests = [
            (turnIndex: 1, digest: String(repeating: "叙", count: 2000)),
            (turnIndex: 2, digest: facts),
        ]
        let brief = DigestPrefixCompaction.brief(digests, budgetChars: 700)
        XCTAssertTrue(brief.hasPrefix("事实锚点（逐字保留）：\(facts)\n"))
    }

    func testCompactionBriefPreservesRangeSeparatorsVerbatim() {
        let facts = "1–2 m、3—4 MPa、5~6 kW、7～8 d、9至10 mA、11到12 m³/h"
        let digests = [
            (turnIndex: 1, digest: String(repeating: "叙", count: 2000)),
            (turnIndex: 2, digest: facts),
        ]
        let brief = DigestPrefixCompaction.brief(digests, budgetChars: 500)
        XCTAssertTrue(brief.hasPrefix("事实锚点（逐字保留）：\(facts)\n"))
    }

    /// Form ② TRIGGER policy pure function: the brief is the cold-rebuild point,
    /// so the boundary advances at checkpoints (turn/char, first to hit), NOT
    /// every turn. Between checkpoints B is stable (append-only raw => engine
    /// reuse); at a checkpoint B jumps (one bounded cold rebuild, amortized).
    func testCompactionBoundaryIsCheckpointedNotPerTurn() {
        // Turn checkpoint every 2 eligible turns.
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(turnChars: [100, 100], triggerChars: 0, triggerTurns: 2), 2)
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(turnChars: [100, 100, 100], triggerChars: 0, triggerTurns: 2),
            2, "stable between checkpoints => append-only reuse")
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(turnChars: [100, 100, 100, 100], triggerChars: 0, triggerTurns: 2),
            4, "jumps at the checkpoint => one cold rebuild")
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(turnChars: [100, 100, 100, 100, 100], triggerChars: 0, triggerTurns: 2), 4)
        // Char checkpoint (token proxy), every 2000 chars.
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(turnChars: [1000, 1000, 1000], triggerChars: 2000, triggerTurns: 0), 2)
        // First-to-hit: legacy lets a big turn cross the char budget before the turn cap.
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(turnChars: [3000], triggerChars: 2000, triggerTurns: 8), 1)
        // Opt-in policies: turn-first ignores chars; char-floor-3 waits for three turns.
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(
                turnChars: [3000, 100, 100], triggerChars: 2000, triggerTurns: 8,
                policy: .turnFirst), 0)
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(
                turnChars: [3000, 100, 100], triggerChars: 2000, triggerTurns: 8,
                policy: .charFloor3), 3)
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(
                turnChars: [3000, 100, 100, 100], triggerChars: 2000, triggerTurns: 8,
                policy: .charFloor3), 3)
        // Both disabled => never compact; empty => 0.
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(turnChars: [100, 100], triggerChars: 0, triggerTurns: 0), 0)
        XCTAssertEqual(
            DigestPrefixCompaction.boundary(turnChars: [], triggerChars: 2000, triggerTurns: 2), 0)
    }

    /// The checkpoint ruler is the rendered history; its default stays the
    /// historical 200K chars and the env override still wins.
    func testCompactionTriggerDefaultAndOverride() {
        unsetenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS")
        XCTAssertEqual(RuntimeTuning.digestCompactionTriggerChars, 200_000)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS", "50000", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionTriggerChars, 50_000)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS", "0", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionTriggerChars, 0)
        unsetenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS")
    }

    /// Keep resolution order (owner 2026-11-28, L31): the explicit env value
    /// wins; otherwise the backend's declared default (sparse/cloud = 2,
    /// trimmable = 0) applies; an undeclared backend keeps the historical 0.
    func testDigestCompactionKeepResolutionOrder() {
        setenv("VERICARRY_DIGEST_COMPACTION_KEEP", "5", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionKeepRecent(declared: 2), 5)
        XCTAssertEqual(RuntimeTuning.digestCompactionKeepRecent(declared: nil), 5)
        unsetenv("VERICARRY_DIGEST_COMPACTION_KEEP")
        XCTAssertEqual(RuntimeTuning.digestCompactionKeepRecent(declared: 2), 2)
        XCTAssertEqual(RuntimeTuning.digestCompactionKeepRecent(declared: 0), 0)
        XCTAssertEqual(RuntimeTuning.digestCompactionKeepRecent(declared: nil), 0)
        // Restore the suite's explicit OFF baseline.
        setenv("VERICARRY_DIGEST_COMPACTION_KEEP", "0", 1)
    }

    func testDigestCompactionTriggerPolicyResolutionDefaultsToLegacy() {
        unsetenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_POLICY")
        XCTAssertEqual(RuntimeTuning.digestCompactionTriggerPolicy, .legacy)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_POLICY", "turn-first", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionTriggerPolicy, .turnFirst)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_POLICY", "char-floor-3", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionTriggerPolicy, .charFloor3)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_POLICY", "invalid", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionTriggerPolicy, .legacy)
        unsetenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_POLICY")
    }

    /// Before the first checkpoint the rendering stays the ORIGINAL append-only
    /// raw history (OFF-arm shape) so the engine reuses its prefix — compaction
    /// is triggered, not per-turn. keep=2, turn checkpoint=8, 4 settled turns =>
    /// eligible=2 < 8 => no checkpoint => no brief/digest substitution.
    /// Owner 2026-12-01: gate removed. Before a checkpoint there is no brief to write,
    /// but the per-turn chain still folds in place — the old behaviour (render
    /// the raw history, substitute nothing) made digest replacement unreachable
    /// for any session shorter than one checkpoint.
    func testBeforeCheckpointFoldsInPlaceWithoutBrief() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_KEEP", "2", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_TURNS", "8", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS", "0", 1)
        let session = "compact-pre-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-K")])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-K"), self.assistant("A1-K"), self.user("Q2-K"),
            ])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-K"), self.assistant("A1-K"),
                self.user("Q2-K"), self.assistant("A2-K"), self.user("Q3-K"),
            ])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-K"), self.assistant("A1-K"),
                self.user("Q2-K"), self.assistant("A2-K"),
                self.user("Q3-K"), self.assistant("A3-K"), self.user("Q4-K"),
            ])
            for t in 1...4 {
                try await self.seedDigest(session: session, turn: t, text: "DIGEST-K-\(t)")
            }
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-K"), self.assistant("A1-K"),
                self.user("Q2-K"), self.assistant("A2-K"),
                self.user("Q3-K"), self.assistant("A3-K"),
                self.user("Q4-K"), self.assistant("A4-K"), self.user("Q5-K"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.first, "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(rendered.last?.hasSuffix("Q5-K") == true)
            // No checkpoint brief has been rendered yet; the per-turn digest
            // below is present only where the array actually folds that turn.
            XCTAssertFalse(
                rendered.contains { $0.hasPrefix("[Compacted turns") },
                "no checkpoint yet")
            XCTAssertEqual(rendered.count, 10, "the client's array keeps its shape")
            XCTAssertTrue(
                rendered.contains { $0.contains("[Earlier turn") },
                "below a checkpoint the per-turn chain still folds in place")
        }
    }

    /// No gate between a settled digest and the render: below the first
    /// checkpoint every covered turn folds, on every lane. The 50% leg gate was
    /// withdrawn (owner 2026-12-08) and the pre-checkpoint HOLD is gone
    /// (owner 2026-12-11: apply the rule, do not gate it), so the only thing
    /// that decides a fold is whether the turn has a digest.
    func testCoveredTurnFoldsOnEveryLaneBelowACheckpoint() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_KEEP", "2", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_TURNS", "8", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS", "0", 1)
        let toolCall: [String: Any] = [
            "role": "assistant", "content": "",
            "tool_calls": [[
                "id": "call_1", "type": "function",
                "function": ["name": "noop", "arguments": "{}"],
            ]],
        ]
        let toolResult: [String: Any] = [
            // Long enough that the mechanical digest is shorter than the body —
            // a short leg's "digest" IS its text, so it would never fold.
            "role": "tool", "tool_call_id": "call_1",
            "content": String(repeating: "TOOL-LEG-BODY ", count: 200),
        ]
        let legs = [self.system, self.user("Q1-L"), toolCall, toolResult]
        try await withServer {
            let session = "leg-lane-\(UUID().uuidString)"
            _ = try await self.dispatch(session: session, messages: legs)
            // Covered and digested, below the checkpoint: the turn folds.
            try await self.seedDigest(session: session, turn: 1, text: "LANE-DIGEST-ONE")
            _ = try await self.dispatch(
                session: session, messages: legs + [self.user("Q2-L")])
            let texts = self.renderedTexts(self.stub.messages)
            XCTAssertLessThan(
                texts[3].count, 2000,
                "the element fold is a pure function of the array")
            self.assertFolded(
                texts, at: 3, "[Earlier turn t1 digest] LANE-DIGEST-ONE")
        }
    }

    /// At a checkpoint the rendering collapses the older covered digests into ONE
    /// bounded brief, keeps the most recent `keep` digests full, and leaves the
    /// post-boundary turns RAW (append-only tail) + frontier intact. keep=1,
    /// turn checkpoint=2, 4 settled turns => eligible=3, boundary=2, split=1 =>
    /// brief(t1) + digest(t2) + raw(t3,t4) + frontier. Model-agnostic.
    func testCompactionAtCheckpointRendersBoundedPrefix() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_KEEP", "1", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_TURNS", "2", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS", "0", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_BUDGET_CHARS", "4000", 1)
        let session = "compact-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-K")])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-K"), self.assistant("A1-K"), self.user("Q2-K"),
            ])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-K"), self.assistant("A1-K"),
                self.user("Q2-K"), self.assistant("A2-K"), self.user("Q3-K"),
            ])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-K"), self.assistant("A1-K"),
                self.user("Q2-K"), self.assistant("A2-K"),
                self.user("Q3-K"), self.assistant("A3-K"), self.user("Q4-K"),
            ])
            for t in 1...4 {
                try await self.seedDigest(session: session, turn: t, text: "DIGEST-K-\(t)")
            }
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-K"), self.assistant("A1-K"),
                self.user("Q2-K"), self.assistant("A2-K"),
                self.user("Q3-K"), self.assistant("A3-K"),
                self.user("Q4-K"), self.assistant("A4-K"), self.user("Q5-K"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered[0], "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(rendered[1].hasSuffix("Q1-K"), "the question stays; only text folds")
            XCTAssertTrue(rendered[2].hasPrefix("[Compacted turns t1..t1 brief]"),
                          "the brief takes the last slot the compacted range owns")
            XCTAssertTrue(rendered[2].contains("DIGEST-K-1"))
            XCTAssertTrue(rendered[3].hasSuffix("Q2-K"))
            self.assertFolded(rendered, at: 4, "[Earlier turn t2 digest] DIGEST-K-2")
            XCTAssertTrue(rendered.contains { $0.hasSuffix("Q3-K") }, "post-boundary turn stays raw")
            XCTAssertTrue(rendered.contains { $0.hasSuffix("Q4-K") })
            XCTAssertTrue(rendered.last?.hasSuffix("Q5-K") == true)
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn t1 digest]") }, "t1 compacted")
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn t3 digest]") }, "t3 raw, not compacted")
        }
    }
}
