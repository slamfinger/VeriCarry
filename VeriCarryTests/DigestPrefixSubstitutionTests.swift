import Foundation
import XCTest
import LOCALBCore
import VeriCarryRuntimeContract

@testable import VeriCarry

/// Core digest-chain substitution anchors and fail-open gates.
///
/// Behaviour-split from the former monolith; every test still goes through the
/// real signed POST dispatch and inherits the shared fixture.
final class DigestPrefixSubstitutionTests: DigestPrefixSubstitutionTestCase {

    // MARK: - Anchors

    /// Default OFF: the rendered history keeps the original turn text and the
    /// live settlement writes no ledger row — zero behavior change.
    func testFlagOffKeepsOriginalHistoryAndLedger() async throws {
        let session = "off-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-OFF")])
            let history: [[String: Any]] = [
                self.system, self.user("Q1-OFF"), self.assistant("A1-OFF"), self.user("Q2-OFF"),
            ]
            _ = try await self.dispatch(session: session, messages: history)
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 4)
            XCTAssertEqual(rendered[0], "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(rendered[1].hasSuffix("Q1-OFF"))
            XCTAssertEqual(rendered[2], "A1-OFF")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-OFF"))
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn") })
            let ledger = try self.queryRows(
                "SELECT COUNT(*) FROM chat_turn_ledger WHERE session_id='\(session)';")
            XCTAssertEqual(ledger, [["0"]])
        }
    }

    /// ON: settled history renders as the ordered digest chain; trunk and
    /// frontier stay; the live settlement recorded ledger turn 1 and queued it.
    func testFlagOnSubstitutesSettledHistory() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "on-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-ON")])
            let ledger = try self.queryRows("""
            SELECT turn_index, request_id FROM chat_turn_ledger
            WHERE session_id='\(session)' ORDER BY turn_index;
            """)
            XCTAssertEqual(ledger.count, 1)
            XCTAssertEqual(ledger[0][0], "1")
            XCTAssertTrue(ledger[0][1].hasPrefix("live-"))
            // After digests went mechanical they are not queued: settle writes
            // them — after the response bytes, while the permit is still held.
            // A direct DB read here races that write, so wait for it.
            try await self.waitUntil("turn 1 digest written at settle") {
                try self.digestText(session: session, turn: 1) != nil
            }
            XCTAssertEqual(
                try self.queryRows("""
                SELECT COUNT(*) FROM turn_digests
                WHERE session_id='\(session)' AND turn_index=1;
                """).first?.first, "1")

            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-ONE-TEXT")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-ON"), self.assistant("A1-ON"), self.user("Q2-ON"),
            ])
            let rendered = self.stub.messages
            // In place: the client's own array keeps its shape — system, Q1, A1, Q2.
            XCTAssertEqual(rendered.count, 4)
            XCTAssertEqual(rendered[0].object?["content"]?.messageText, "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(
                (rendered[1].object?["content"]?.messageText ?? "").hasSuffix("Q1-ON"),
                "the client's own question is never rewritten")
            self.assertFolded(self.renderedTexts(rendered), at: 2,
                              "[Earlier turn t1 digest] DIGEST-ONE-TEXT")
            XCTAssertEqual(rendered[2].object?["role"]?.string, "assistant",
                           "a folded element keeps its role")
            XCTAssertTrue(
                (rendered[3].object?["content"]?.messageText ?? "").hasSuffix("Q2-ON"))
            XCTAssertFalse(self.renderedTexts(rendered).contains { $0 == "A1-ON" })
        }
    }

    /// The Anthropic Messages wire Claude Code speaks goes through the same
    /// substitution: settled history is folded in place on /v1/messages, the
    /// session is read from `metadata.user_id`, and the leading system entry
    /// the IR builds from the top-level `system` stays first and untracked.
    func testAnthropicWireSubstitutesSettledHistory() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "anthropic-on-\(UUID().uuidString)"
        try await withServer {
            let first = try await self.dispatchAnthropic(
                session: session, messages: [self.anthropicUser("Q1-ANTH")])
            XCTAssertEqual(first.status, 200, "\(first.body)")
            // The settle write can land after the body reaches the client.
            try await self.waitUntil("ledger row under metadata.user_id") {
                try self.queryRows("""
                SELECT COUNT(*) FROM chat_turn_ledger WHERE session_id='\(session)';
                """).first?.first == "1"
            }
            try await self.waitUntil("turn 1 digest written at settle") {
                try self.digestText(session: session, turn: 1) != nil
            }
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-ANTH-ONE")

            _ = try await self.dispatchAnthropic(session: session, messages: [
                self.anthropicUser("Q1-ANTH"),
                self.anthropicAssistant("A1-ANTH"),
                self.anthropicUser("Q2-ANTH"),
            ])
            let rendered = self.stub.messages
            // In place: system, Q1, A1, Q2 — the client's own shape survives.
            XCTAssertEqual(rendered.count, 4)
            XCTAssertEqual(
                rendered[0].object?["content"]?.messageText, "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(
                (rendered[1].object?["content"]?.messageText ?? "").hasSuffix("Q1-ANTH"),
                "the client's own question is never rewritten")
            self.assertFolded(self.renderedTexts(rendered), at: 2,
                              "[Earlier turn t1 digest] DIGEST-ANTH-ONE")
            XCTAssertEqual(rendered[2].object?["role"]?.string, "assistant",
                           "a folded element keeps its role")
            XCTAssertTrue(
                (rendered[3].object?["content"]?.messageText ?? "").hasSuffix("Q2-ANTH"))
            XCTAssertFalse(self.renderedTexts(rendered).contains { $0 == "A1-ANTH" })
            // This turn also settled (turn 2) after the body landed; let its
            // warm digest and any queued drain finish before tearDown, or the
            // next case's setUp sees a live digest worker.
            try await self.waitUntil("turn 2 digest written at settle") {
                try self.digestText(session: session, turn: 2) != nil
            }
            _ = await TurnDigestScheduler.waitForDrainIdleForTesting(
                timeout: 5, drainQueued: true)
        }
    }

    /// Claude Code's compaction call on the Messages wire is a compactor round
    /// trip, not a conversation turn: it takes no turn number in the ledger
    /// (and therefore leaves no phantom digest behind).
    func testAnthropicCompactionRequestTakesNoTurnNumber() async throws {
        let session = "anthropic-compact-\(UUID().uuidString)"
        try await withServer {
            let result = try await self.dispatchAnthropic(
                session: session,
                messages: [self.anthropicUser(
                    "Your task is to create a detailed summary of the conversation "
                        + "so far, paying close attention to the user's explicit requests.")])
            XCTAssertEqual(result.status, 200, "\(result.body)")
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(
                try self.queryRows("""
                SELECT COUNT(*) FROM chat_turn_ledger WHERE session_id='\(session)';
                """).first?.first, "0",
                "a compactor round trip is not a conversation turn")
        }
    }

    /// Claude Code's compaction call on the Messages wire is answered from IS —
    /// the same block the fork rebuild installs — instead of calling a model,
    /// and the reply is an ordinary Anthropic message body.
    func testAnthropicCompactionRequestIsAnsweredFromIS() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "anthropic-compact-answer-\(UUID().uuidString)"
        try await withServer {
            let first = try await self.dispatchAnthropic(
                session: session, messages: [self.anthropicUser("Q1-CANS")])
            XCTAssertEqual(first.status, 200, "\(first.body)")
            try await self.waitUntil("turn 1 digest written at settle") {
                try self.digestText(session: session, turn: 1) != nil
            }
            let calls = self.stub.generate
            let compact = try await self.dispatchAnthropic(
                session: session,
                messages: [
                    self.anthropicUser("Q1-CANS"),
                    self.anthropicAssistant("A1-CANS"),
                    self.anthropicUser(
                        "Your task is to create a detailed summary of the conversation "
                            + "so far, paying close attention to the user's explicit requests."),
                ])
            XCTAssertEqual(compact.status, 200, compact.raw)
            XCTAssertEqual(self.stub.generate, calls,
                           "the compaction request spends no model call")
            let blocks = compact.body["content"] as? [[String: Any]]
            let text = blocks?.first?["text"] as? String ?? ""
            XCTAssertTrue(text.hasPrefix("[VeriCarry rebuild]"), text)
            XCTAssertTrue(text.contains("Q1-CANS"), "the block carries the settled turn")
            XCTAssertEqual(compact.body["stop_reason"] as? String, "end_turn")
        }
    }

    /// Streaming form: the same answer in the event sequence Claude Code parses.
    func testAnthropicCompactionAnswerStreamsInTheClientVocabulary() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "anthropic-compact-stream-\(UUID().uuidString)"
        try await withServer {
            let first = try await self.dispatchAnthropic(
                session: session, messages: [self.anthropicUser("Q1-CASS")], stream: true)
            XCTAssertEqual(first.status, 200, first.raw)
            try await self.waitUntil("turn 1 digest written at settle") {
                try self.digestText(session: session, turn: 1) != nil
            }
            let calls = self.stub.generate
            let compact = try await self.dispatchAnthropic(
                session: session,
                messages: [
                    self.anthropicUser("Q1-CASS"),
                    self.anthropicAssistant("A1-CASS"),
                    self.anthropicUser(
                        "Your task is to create a detailed summary of the conversation "
                            + "so far, paying close attention to the user's explicit requests."),
                ],
                stream: true)
            XCTAssertEqual(compact.status, 200, compact.raw)
            XCTAssertEqual(self.stub.generate, calls,
                           "the streaming compaction request spends no model call")
            XCTAssertTrue(compact.raw.contains("event: message_start"))
            XCTAssertTrue(compact.raw.contains("[VeriCarry rebuild]"))
            XCTAssertTrue(compact.raw.contains("Q1-CASS"))
            XCTAssertTrue(compact.raw.contains("event: message_stop"))
        }
    }

    /// R-33: a covered turn folds on first arrival even when its digest is
    /// longer than the short answer it replaces. Rendering adds no separate,
    /// hardcoded VeriCarry-specific instruction block.
    func testFirstArrivalFoldsShortExchangeWithoutPayGate() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "first-arrival-short-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-GS")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-GS-TEXT")
            let history: [[String: Any]] = [
                self.system, self.user("Q1-GS"), self.assistant("READY."), self.user("Q2-GS"),
            ]
            _ = try await self.dispatch(session: session, messages: history)
            let rendered = self.stub.messages
            XCTAssertEqual(rendered.count, history.count)
            self.assertFolded(
                self.renderedTexts(rendered), at: 2, "[Earlier turn t1 digest] DIGEST-GS-TEXT")
            XCTAssertEqual(
                rendered[2].object?["content"]?.messageText,
                "[Earlier turn t1 digest] DIGEST-GS-TEXT",
                "folding must not prepend a second hardcoded instruction block")
            XCTAssertTrue(
                (rendered[3].object?["content"]?.messageText ?? "").hasSuffix("Q2-GS"),
                "the frontier question stays raw")
        }
    }

    /// A long covered answer folds through the same pure array path as a short
    /// one; only the latest question remains raw.
    func testFirstArrivalFoldsLargeCoveredAnswer() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "gate-long-\(UUID().uuidString)"
        let longAnswer = "LONG-ANSWER-" + String(repeating: "内容", count: 600)
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-GL")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-GL-TEXT")
            let history: [[String: Any]] = [
                self.system, self.user("Q1-GL"), self.assistant(longAnswer), self.user("Q2-GL"),
            ]
            _ = try await self.dispatch(session: session, messages: history)
            let rendered = self.stub.messages
            XCTAssertEqual(rendered.count, history.count)
            self.assertFolded(self.renderedTexts(rendered), at: 2,
                              "[Earlier turn t1 digest] DIGEST-GL-TEXT")
            XCTAssertFalse(self.renderedTexts(rendered).contains { $0 == longAnswer },
                           "the long settled answer folds away")
            XCTAssertTrue(
                (rendered[1].object?["content"]?.messageText ?? "").hasSuffix("Q1-GL"),
                "the client's own question is never rewritten")
        }
    }

    func testL3SourceCarrierRendersVerbatimBesideDigest() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "l3-source-\(UUID().uuidString)"
        let question = l3Question()
        let carrier = try TurnDigestText.sourceCarrier(
            turnIndex: 1, records: TurnDigestText.sourceRecords(in: question))
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user(question)])
            try await self.seedDigest(session: session, turn: 1, text: "收到源记录\n" + carrier!)
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user(question), self.assistant("已收到"), self.user("下一步"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            let expected = """
            [Earlier turn t1 digest] 收到源记录
            [L3 source records t1]
            source_id: C60C1378-2740-4B57-9EB9-1F0F4E2AA306
            version: 2
            status: current
            supersedes: 91A72DB4-A5D9-415F-A238-9ABE1D12C8B2
            value: C fileScan 提效已实施提交 d664d12
            [/L3 source records t1]
            """
            self.assertFolded(rendered, at: 2, expected.trimmingCharacters(in: .newlines))
            XCTAssertFalse(rendered[2].contains("document_id:"), "carrier只保留消费契约字段")
        }
    }

    func testMalformedL3SourceFallsBackToRawHistory() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "l3-bad-\(UUID().uuidString)"
        let question = l3Question(version: "two")
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user(question)])
            try await self.seedDigest(session: session, turn: 1, text: "收到源记录")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user(question), self.assistant("已收到"), self.user("下一步"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 4)
            XCTAssertTrue(rendered[1].hasSuffix(question), "结构件不可解析时保留逐字历史")
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn") })
        }
    }

    /// A digest brief that cannot be built at all (zero budget while source
    /// carriers must be preserved) closes the gate with `l3_source_budget`:
    /// the client's history stays raw, no compaction and no fold is rendered.
    func testL3SourceBudgetFailureKeepsRawHistory() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_KEEP", "1", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_TURNS", "2", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS", "0", 1)
        setenv("VERICARRY_DIGEST_COMPACTION_BUDGET_CHARS", "0", 1)
        let session = "l3budget-\(UUID().uuidString)"
        // Distinct leads keep the four questions four distinct runs; the record
        // block itself stays byte-identical so every question parses as a carrier.
        let q1 = l3Question(lead: "轮次一：请记住以下源记录，只回一句“已收到”：")
        let q2 = l3Question(lead: "轮次二：请记住以下源记录，只回一句“已收到”：")
        let q3 = l3Question(lead: "轮次三：请记住以下源记录，只回一句“已收到”：")
        let q4 = l3Question(lead: "轮次四：请记住以下源记录，只回一句“已收到”：")
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user(q1)])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user(q1), self.assistant("A1-K"), self.user(q2),
            ])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user(q1), self.assistant("A1-K"),
                self.user(q2), self.assistant("A2-K"), self.user(q3),
            ])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user(q1), self.assistant("A1-K"),
                self.user(q2), self.assistant("A2-K"),
                self.user(q3), self.assistant("A3-K"), self.user(q4),
            ])
            for t in 1...4 {
                try await self.seedDigest(session: session, turn: t, text: "DIGEST-KB-\(t)")
            }
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user(q1), self.assistant("A1-K"),
                self.user(q2), self.assistant("A2-K"),
                self.user(q3), self.assistant("A3-K"),
                self.user(q4), self.assistant("A4-K"), self.user("Q5-KB"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 10)
            XCTAssertTrue(rendered[1].hasSuffix(q1), "gate closed: first turn stays verbatim")
            XCTAssertFalse(rendered.contains { $0.contains("[Compacted") }, "no brief rendered")
            XCTAssertFalse(
                rendered.contains { $0.contains("[Earlier turn t1 digest]") },
                "no fold on the closed gate")
            XCTAssertTrue(rendered.last?.hasSuffix("Q5-KB") == true, "frontier intact")
        }
    }

    /// Product default (owner 2026-11-23): with the flag UNSET, substitution is
    /// ON — settled history renders as the digest chain without any env arming.
    /// Guards the default-ON correction against accidental reversion to OFF.
    func testSubstitutionDefaultOnWhenEnvUnset() async throws {
        unsetenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION")
        let session = "default-on-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-DEF")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-DEFAULT-TEXT")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-DEF"), self.assistant("A1-DEF"), self.user("Q2-DEF"),
            ])
            let rendered = self.stub.messages
            XCTAssertEqual(rendered.count, 4)
            XCTAssertEqual(rendered[0].object?["content"]?.messageText, "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(
                (rendered[1].object?["content"]?.messageText ?? "").hasSuffix("Q1-DEF"))
            self.assertFolded(self.renderedTexts(rendered), at: 2,
                              "[Earlier turn t1 digest] DIGEST-DEFAULT-TEXT")
            XCTAssertTrue(
                (rendered[3].object?["content"]?.messageText ?? "").hasSuffix("Q2-DEF"))
            XCTAssertFalse(self.renderedTexts(rendered).contains { $0 == "A1-DEF" })
        }
    }

    /// ON but the ledger turn has no digest yet: fail open to the original text.
    func testMissingDigestFallsBackToOriginal() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "gap-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-GAP")])
            // Digests now land at settle; removing t1's row is what really makes "no digest".
            try await self.forgetDigest(session: session, turn: 1)
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-GAP"), self.assistant("A1-GAP"), self.user("Q2-GAP"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 4)
            XCTAssertTrue(rendered[1].hasSuffix("Q1-GAP"))
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn") })
        }
    }

    /// A round the client asked for and got nothing back from carries an EMPTY
    /// digest row. It must not buy coverage: folding it would replace a whole
    /// agent turn (tool reads and all) with a pointer that summarises nothing.
    /// Measured on real codex traffic 2026-12-01 — every turn landed
    /// `[DIGEST_NOREPLY] digest=empty`, the first turn folded to a bare pointer,
    /// and no DIGEST_SPAN ever rendered.
    func testEmptyDigestDoesNotFoldTheTurn() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "empty-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-EMPTY")])
            try await self.seedDigest(session: session, turn: 1, text: "")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-EMPTY"), self.assistant("A1-EMPTY"), self.user("Q2-EMPTY"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 4)
            XCTAssertEqual(rendered[2], "A1-EMPTY")
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn") })
        }
    }

    /// ON and the ledger knows a turn the client history does not carry: that
    /// turn has no bytes on screen, so it folds nothing and blocks nothing. The
    /// run the client DOES show still substitutes. (2026-12-11: the old rule
    /// failed the whole chain shut on any such gap.)
    func testPhantomLedgerTurnDoesNotBlockTheVisibleRun() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "mismatch-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-MM")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-MM-ONE")
            try self.executeDatabaseSQL("""
            INSERT INTO chat_turn_ledger(session_id, turn_index, request_id, seen_at)
            VALUES('\(session)', 2, 'external-2', '816900000.0');
            """)
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-MM"), self.assistant("A1-MM"), self.user("Q2-MM"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 4)
            XCTAssertTrue(rendered[1].hasSuffix("Q1-MM"))
            self.assertFolded(rendered, at: 2, "[Earlier turn t1 digest] DIGEST-MM-ONE")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-MM"), "frontier intact")
        }
    }

    /// A real gap in the ledger (a turn index below `highest` is missing) is
    /// store inconsistency, not a phantom tail: the gate closes with
    /// `ledger_gap` and the client's array is kept verbatim.
    func testLedgerGapFailsGateWithoutFolding() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "ledgergap-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-LG")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-LG-ONE")
            // Turn 3 is present while turn 2 never landed: highest=3, missing=[2].
            try self.executeDatabaseSQL("""
            INSERT INTO chat_turn_ledger(session_id, turn_index, request_id, seen_at)
            VALUES('\(session)', 3, 'external-3', '816900000.0');
            """)
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-LG"), self.assistant("A1-LG"), self.user("Q2-LG"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 4)
            XCTAssertTrue(rendered[1].hasSuffix("Q1-LG"))
            XCTAssertEqual(rendered[2], "A1-LG", "gate closed: no fold")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-LG"))
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn") })
        }
    }

    /// High-water numbering after a generation swap (owner 2027-01-01): ledger numbers
    /// continue from the last generation's max (#t49 on); 1..48 belong to it and never
    /// come back. They are not missing-write gaps — the gate must not close the session.
    func testLedgerContinuingFromHighWaterStillFolds() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "highwater-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-HW")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-HW-ONE")
            // The generation switch makes this generation's first turn #49.
            try self.executeDatabaseSQL("""
            UPDATE chat_turn_ledger SET turn_index=49
             WHERE session_id='\(session)' AND turn_index=1;
            UPDATE turn_digests SET turn_index=49
             WHERE session_id='\(session)' AND turn_index=1;
            """)
            ISContextLedger.shared.rememberDigest(
                scope: session, turnIndex: 49, digest: "DIGEST-HW-ONE")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-HW"), self.assistant("A1-HW"), self.user("Q2-HW"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 4)
            XCTAssertTrue(rendered[1].hasSuffix("Q1-HW"))
            self.assertFolded(rendered, at: 2, "[Earlier turn t49 digest] DIGEST-HW-ONE")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-HW"), "frontier intact")
        }
    }

    /// Bounded fail-open (h100 E2): two settled turns, only turn 1 digested.
    /// The covered prefix renders as the chain; the lagging turn stays raw
    /// (with its frozen block); the frontier is intact. Cost is O(lag), not
    /// the O(depth) full-text re-render that hit the ctx wall at ~40 turns.
    func testPartialCoverageSubstitutesPrefixKeepsRawTail() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "partial-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-P")])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-P"), self.assistant("A1-P"), self.user("Q2-P"),
            ])
            // Turn 2's digest is lagging; only turn 1 is covered.
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-P-ONE")
            // Digests now land at settle; to create "t2 lagging" remove its row.
            try await self.forgetDigest(session: session, turn: 2)
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-P"), self.assistant("A1-P"),
                self.user("Q2-P"), self.assistant("A2-P"), self.user("Q3-P"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 6, "the client's array keeps its shape")
            XCTAssertEqual(rendered[0], "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(rendered[1].hasSuffix("Q1-P"))
            self.assertFolded(rendered, at: 2, "[Earlier turn t1 digest] DIGEST-P-ONE")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-P"), "lagging turn stays raw")
            XCTAssertEqual(rendered[4], "A2-P")
            XCTAssertTrue(rendered[5].hasSuffix("Q3-P"), "frontier intact")
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn t2") })
        }
    }

    /// One-turn settle lag (exp-2 2026-11-23): the immediately previous turn's
    /// ledger row has not landed yet (settle serializes behind the next turn's
    /// inference), so ledger.highest == pastGenuine - 1. The gate must still
    /// substitute the covered prefix and keep the lagging turn raw — a strict
    /// equality gate rendered RAW here and locked the session into a permanent
    /// one-behind RAW loop once a fork bloated the KV.
    func testLedgerOneTurnLagStillSubstitutesPrefix() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "lag1-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-L")])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-L"), self.assistant("A1-L"), self.user("Q2-L"),
            ])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-L-ONE")
            // Turn 2's settlement is still in flight: its ledger row is absent.
            try self.executeDatabaseSQL("""
            DELETE FROM chat_turn_ledger WHERE session_id='\(session)' AND turn_index=2;
            """)
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-L"), self.assistant("A1-L"),
                self.user("Q2-L"), self.assistant("A2-L"), self.user("Q3-L"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 6)
            XCTAssertTrue(rendered[1].hasSuffix("Q1-L"))
            self.assertFolded(rendered, at: 2, "[Earlier turn t1 digest] DIGEST-L-ONE")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-L"), "lagging turn stays raw")
            XCTAssertEqual(rendered[4], "A2-L")
            XCTAssertTrue(rendered[5].hasSuffix("Q3-L"), "frontier intact")
        }
    }

    /// Identity anchoring (owner 2026-11-23): a digest row alone never
    /// authorizes substitution. Turns 2/3 lose their ledger anchors while
    /// their digests linger in render-side memory: the anchored prefix (t1)
    /// still substitutes, the unanchored turns stay RAW — no data loss, no
    /// digest mapped onto a question the ledger cannot vouch for. Replaces
    /// the positional two-turn-lag fallback: under anchoring the lagging
    /// turns are simply unanchored, and the bounded fail-open keeps them
    /// verbatim. The memory preload is the artificial part (production
    /// digests never outrun the ledger); it exercises the covered<=anchored
    /// cap directly.
    func testUnanchoredTurnsStayRawEvenWhenDigestsExist() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "lag2-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-T")])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-T"), self.assistant("A1-T"), self.user("Q2-T"),
            ])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-T"), self.assistant("A1-T"),
                self.user("Q2-T"), self.assistant("A2-T"), self.user("Q3-T"),
            ])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-T-ONE")
            // Turns 2 and 3 lose their ledger anchors; their digests persist.
            try self.executeDatabaseSQL("""
            DELETE FROM chat_turn_ledger WHERE session_id='\(session)' AND turn_index>=2;
            """)
            ISContextLedger.shared.rememberDigest(
                scope: session, turnIndex: 2, digest: "DIGEST-T-TWO")
            ISContextLedger.shared.rememberDigest(
                scope: session, turnIndex: 3, digest: "DIGEST-T-THREE")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-T"), self.assistant("A1-T"),
                self.user("Q2-T"), self.assistant("A2-T"),
                self.user("Q3-T"), self.assistant("A3-T"), self.user("Q4-T"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 8)
            XCTAssertTrue(rendered[1].hasSuffix("Q1-T"))
            self.assertFolded(rendered, at: 2, "[Earlier turn t1 digest] DIGEST-T-ONE")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-T"), "unanchored turn stays raw")
            XCTAssertEqual(rendered[4], "A2-T")
            XCTAssertTrue(rendered[5].hasSuffix("Q3-T"), "unanchored turn stays raw")
            XCTAssertEqual(rendered[6], "A3-T")
            XCTAssertTrue(rendered[7].hasSuffix("Q4-T"), "frontier intact")
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn t2") })
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn t3") })
        }
    }

    /// Real-client recheck root cause (002e68, 21 turns zero substitution):
    /// the client injects noise user messages whose stripped text is non-empty
    /// but matches no settled question. Position counting inflated the genuine
    /// count and wedged the gate shut. Identity anchoring must ignore the noise
    /// for counting, substitute the anchored chain, and keep the frontier.
    /// Substitution rewrites element text in place, so a noise user message is
    /// never touched: it keeps its bytes and its position (owner 2026-12-01).
    func testNoiseUserMessagesDoNotWedgeTheGate() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "noise-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-N")])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-N"), self.assistant("A1-N"),
                self.user("CLIENT-NOISE-ONE"), self.user("Q2-N"),
            ])
            // Phase 1: only t1 digested — bounded fail-open with noise present.
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-N-ONE")
            // Digests now land at settle; removing t2's is what makes "only t1 has a digest".
            try await self.forgetDigest(session: session, turn: 2)
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-N"), self.assistant("A1-N"),
                self.user("CLIENT-NOISE-ONE"), self.user("Q2-N"), self.assistant("A2-N"),
                self.user("CLIENT-NOISE-TWO"), self.user("Q3-N"),
            ])
            let partial = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(partial.count, 8)
            XCTAssertTrue(partial[1].hasSuffix("Q1-N"))
            self.assertFolded(partial, at: 2, "[Earlier turn t1 digest] DIGEST-N-ONE")
            XCTAssertEqual(partial[3], "CLIENT-NOISE-ONE", "noise after the substituted prefix stays raw")
            XCTAssertTrue(partial[4].hasSuffix("Q2-N"), "lagging turn stays raw")
            XCTAssertEqual(partial[5], "A2-N")
            XCTAssertEqual(partial[6], "CLIENT-NOISE-TWO", "tail noise verbatim")
            XCTAssertTrue(partial[7].hasSuffix("Q3-N"), "frontier intact")
            // Phase 2: coverage completes — the full anchored chain renders
            // despite two noise messages the positional gate counted as turns.
            // The previous dispatch settled t3 (Q3-N); cover it too.
            try await self.seedDigest(session: session, turn: 2, text: "DIGEST-N-TWO")
            try await self.seedDigest(session: session, turn: 3, text: "DIGEST-N-THREE")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-N"), self.assistant("A1-N"),
                self.user("CLIENT-NOISE-ONE"), self.user("Q2-N"), self.assistant("A2-N"),
                self.user("CLIENT-NOISE-TWO"), self.user("Q3-N"), self.assistant("A3-N"),
                self.user("Q4-N"),
            ])
            let full = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(full.count, 10, "in place: nothing is inserted or cut")
            XCTAssertEqual(full[0], "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(full[1].hasSuffix("Q1-N"))
            self.assertFolded(full, at: 2, "[Earlier turn t1 digest] DIGEST-N-ONE")
            XCTAssertEqual(full[3], "CLIENT-NOISE-ONE",
                           "client noise is the client's text: it keeps its place")
            XCTAssertTrue(full[4].hasSuffix("Q2-N"))
            self.assertFolded(full, at: 5, "[Earlier turn t2 digest] DIGEST-N-TWO")
            XCTAssertEqual(full[6], "CLIENT-NOISE-TWO")
            XCTAssertTrue(full[7].hasSuffix("Q3-N"))
            self.assertFolded(full, at: 8, "[Earlier turn t3 digest] DIGEST-N-THREE")
            XCTAssertTrue(full[9].hasSuffix("Q4-N"), "frontier intact")
        }
    }

    /// `turn_index` is assigned when a round settles, so a round that settles
    /// late carries a high number while the client still shows it where it was
    /// asked. A question the client shows once is placed by its text; its number
    /// must not fail the whole chain (owner 2026-12-12: session 01a247b3 turn
    /// 254 was asked 12-09 and numbered 12-11, wedging every request shut).
    func testLateNumberedUniqueQuestionStillSubstitutes() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "late-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-L"),
            ])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-L"), self.assistant("A1-L"),
                self.user("Q2-L"),
            ])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-L"), self.assistant("A1-L"),
                self.user("Q2-L"), self.assistant("A2-L"), self.user("Q3-L"),
            ])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-L-ONE")
            try await self.seedDigest(session: session, turn: 2, text: "DIGEST-L-TWO")
            try await self.seedDigest(session: session, turn: 3, text: "DIGEST-L-THREE")
            // The client still shows t3 where it was asked: between t1 and t2,
            // while its ledger number (3) is higher than t2's (2).
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-L"), self.assistant("A1-L"),
                self.user("Q3-L"), self.assistant("A3-L"),
                self.user("Q2-L"), self.assistant("A2-L"), self.user("Q4-L"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 8)
            self.assertFolded(rendered, at: 2, "[Earlier turn t1 digest] DIGEST-L-ONE")
            self.assertFolded(rendered, at: 4, "[Earlier turn t3 digest] DIGEST-L-THREE")
            self.assertFolded(rendered, at: 6, "[Earlier turn t2 digest] DIGEST-L-TWO")
            XCTAssertTrue(rendered[7].hasSuffix("Q4-L"), "frontier intact")
        }
    }

    /// A retried question is served by ES zero-call reuse (`IS_REUSE model_calls=0`).
    /// L63 folds that duplicate into the original ledger turn while the client's
    /// deduped history shows the question only once. Substitution must still use
    /// the original digest without waiting for a second ledger turn.
    func testReusedDuplicateTurnFoldsAndSubstitutes() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "reuse-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-R")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-R-ONE")
            // Same question again as the frontier: ES reuse, no generation.
            let second = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-R"), self.assistant(self.stub.text), self.user("Q1-R"),
            ])
            XCTAssertEqual(second.status, 200)
            XCTAssertEqual(self.stub.generate, 1, "the repeat must reuse, not generate")
            let ledger = try self.queryRows("""
            SELECT turn_index FROM chat_turn_ledger
            WHERE session_id='\(session)' ORDER BY turn_index;
            """)
            XCTAssertEqual(ledger, [["1"]], "the duplicate reuse request folds into turn 1")
            let dispositions = try self.queryRows("""
            SELECT disposition FROM turn_dispositions WHERE session_id='\(session)';
            """)
            XCTAssertEqual(dispositions, [["fingerprint"]])
            // The retry remains absent from the server ledger, so the visible
            // lag stays aligned with the single server-owned turn index.
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-R"), self.assistant(self.stub.text), self.user("Q2-R"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 4)
            XCTAssertEqual(rendered[0], "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(rendered[1].hasSuffix("Q1-R"))
            self.assertFolded(rendered, at: 2, "[Earlier turn t1 digest] DIGEST-R-ONE")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-R"), "frontier intact")
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn t2") },
                           "the folded reuse turn renders no separate digest")
        }
    }

    /// A legit repeat the client shows TWICE (identical Q+A via reuse): the
    /// duplicate has one server ledger turn, and once the next distinct turn
    /// anchors past both copies the whole segment folds to one digest.
    func testRepeatedQuestionShownTwiceFoldsToOneDigest() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "reuse2-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-D")])
            // Identical repeat -> ES reuse folds into the existing server turn.
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-D"), self.assistant(self.stub.text), self.user("Q1-D"),
            ])
            XCTAssertEqual(self.stub.generate, 1, "second identical question reuses")
            // A distinct turn so the anchored prefix extends past BOTH Q1 copies.
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-D"), self.assistant(self.stub.text),
                self.user("Q1-D"), self.assistant(self.stub.text), self.user("Q2-D"),
            ])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-D-ONE")
            try await self.seedDigest(session: session, turn: 2, text: "DIGEST-D-TWO")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-D"), self.assistant(self.stub.text),
                self.user("Q1-D"), self.assistant(self.stub.text),
                self.user("Q2-D"), self.assistant(self.stub.text), self.user("Q3-D"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 8, "in place: nothing is inserted or cut")
            XCTAssertEqual(rendered[0], "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(rendered[1].hasSuffix("Q1-D"))
            self.assertFolded(rendered, at: 2, "[Earlier turn t1 digest] DIGEST-D-ONE")
            XCTAssertTrue(rendered[3].hasSuffix("Q1-D"),
                          "the second display of a folded question is the client's own text")
            XCTAssertTrue(rendered[5].hasSuffix("Q2-D"))
            self.assertFolded(rendered, at: 6, "[Earlier turn t2 digest] DIGEST-D-TWO")
            XCTAssertTrue(rendered[7].hasSuffix("Q3-D"), "frontier intact")
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn t3") },
                           "no digest exists beyond the two server-owned turns")
        }
    }

    /// A repeat with a DIFFERENT answer is NOT provably the same round: it stays
    /// a distinct run. The earliest anchors and substitutes; the later occurrence
    /// is unanchored and stays RAW (no information loss, no digest mis-mapped).
    func testRepeatWithDifferentAnswerStaysRaw() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "reuse3-\(UUID().uuidString)"
        let originalAnswer = self.stub.text
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-X")])
            // Force a fresh, DIFFERENT answer for the repeat (reuse off).
            setenv("VERICARRY_IS_ANSWER_REUSE", "0", 1)
            self.stub.text = "DIFFERENT-ANSWER-X"
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-X"), self.assistant(originalAnswer), self.user("Q1-X"),
            ])
            setenv("VERICARRY_IS_ANSWER_REUSE", "1", 1)
            self.stub.text = originalAnswer
            XCTAssertEqual(self.stub.generate, 2, "different answer must generate")
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-X-ONE")
            try await self.seedDigest(session: session, turn: 2, text: "DIGEST-X-TWO")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-X"), self.assistant(originalAnswer),
                self.user("Q1-X"), self.assistant("A2-X"), self.user("Q2-X"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 6)
            XCTAssertTrue(rendered[1].hasSuffix("Q1-X"))
            self.assertFolded(rendered, at: 2, "[Earlier turn t1 digest] DIGEST-X-ONE")
            XCTAssertTrue(rendered[3].hasSuffix("Q1-X"), "the different-answer repeat stays raw")
            XCTAssertEqual(rendered[4], "A2-X")
            XCTAssertTrue(rendered[5].hasSuffix("Q2-X"), "frontier intact")
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn t2") },
                           "a non-identical repeat is never folded into the head digest")
        }
    }

    /// A ledger run whose question the client no longer shows is not a mismatch.
    /// Only the legs that came back ride in the array, so the runs that did come
    /// back fold and the absent one has no bytes to fold. The count guard used to
    /// fail closed here (`anchor_count`), which shut the whole chain once a single
    /// question was compacted away.
    func testRunMissingFromTheClientDoesNotWedgeTheRest() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "gaprun-\(UUID().uuidString)"
        let firstAnswer = self.stub.text
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-G"),
            ])
            self.stub.text = "A2-G"
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-G"), self.assistant(firstAnswer),
                self.user("Q2-G"),
            ])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-G-ONE")
            try await self.seedDigest(session: session, turn: 2, text: "DIGEST-G-TWO")
            // The client compacted Q1 away: only Q2, its answer and the new
            // frontier question are in the array.
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q2-G"), self.assistant("A2-G"),
                self.user("Q3-G"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 4)
            XCTAssertEqual(rendered[0], "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(rendered[1].hasSuffix("Q2-G"), "question text stays")
            self.assertFolded(rendered, at: 2, "[Earlier turn t2 digest] DIGEST-G-TWO")
            XCTAssertTrue(rendered[3].hasSuffix("Q3-G"), "frontier intact")
        }
    }

    /// Deduped different-answer retry (qoder, real session c0d32c 2026-11-24):
    /// the client shows the retried question ONCE carrying the LATEST answer.
    /// The consecutive same-question runs collapse into the latest head, so the
    /// single display substitutes the latest answer's digest and the gate no
    /// longer wedges shut (gate=0 anchor_mismatch on every request before fix).
    func testDedupedDifferentAnswerRetryFoldsToLatest() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "dedup-\(UUID().uuidString)"
        let originalAnswer = self.stub.text
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-Y")])
            // Different-answer retry (reuse off): commits t2, same question.
            setenv("VERICARRY_IS_ANSWER_REUSE", "0", 1)
            self.stub.text = "DIFFERENT-ANSWER-Y"
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-Y"), self.assistant(originalAnswer), self.user("Q1-Y"),
            ])
            setenv("VERICARRY_IS_ANSWER_REUSE", "1", 1)
            self.stub.text = originalAnswer
            XCTAssertEqual(self.stub.generate, 2, "different answer must generate")
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-Y-ONE")
            try await self.seedDigest(session: session, turn: 2, text: "DIGEST-Y-TWO")
            // Client DEDUPS the retry: Q1-Y shown ONCE; a distinct frontier turn
            // extends the anchored prefix past the collapsed retry.
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-Y"), self.assistant("DIFFERENT-ANSWER-Y"), self.user("Q2-Y"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 4)
            XCTAssertEqual(rendered[0], "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(rendered[1].hasSuffix("Q1-Y"))
            self.assertFolded(rendered, at: 2, "[Earlier turn t2 digest] DIGEST-Y-TWO")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-Y"), "frontier intact")
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn t1") },
                           "the superseded earliest run renders no separate digest")
        }
    }

    /// The same question repeats as multiple turns in the ledger, interleaved with others (qoder
    /// timeout resends: ledger turn 1/2/4/6 same question, the client shows one). Anchoring must
    /// merge to the client's "latest", else always anchor_mismatch — that window never swaps.
    func testInterleavedDuplicateQuestionFoldsToLatestRun() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "interleaved-\(UUID().uuidString)"
        let firstAnswer = self.stub.text
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-I"),
            ])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-I"), self.assistant(firstAnswer),
                self.user("Q2-I"),
            ])
            let secondAnswer = self.stub.text
            // Q1 resent after another question: ledger t1=Q1, t2=Q2, t3=Q1.
            setenv("VERICARRY_IS_ANSWER_REUSE", "0", 1)
            self.stub.text = "RETRY-ANSWER-I"
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-I"), self.assistant(firstAnswer),
                self.user("Q2-I"), self.assistant(secondAnswer),
                self.user("Q1-I"),
            ])
            setenv("VERICARRY_IS_ANSWER_REUSE", "1", 1)
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-I-ONE")
            try await self.seedDigest(session: session, turn: 2, text: "DIGEST-I-TWO")
            // t3 is the turn the previous dispatch just settled, so the product
            // owns its digest (settle-time warm write). Wait for that write
            // before overriding it; seeding into the warm window is a race
            // (CI run 51048497795).
            try await self.waitForProductDigest(session: session, turn: 3)
            try await self.seedDigest(session: session, turn: 3, text: "DIGEST-I-THREE")
            // The client shows Q1 once (with the latest answer); add one unsettled new question.
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-I"), self.assistant("RETRY-ANSWER-I"),
                self.user("Q2-I"), self.assistant(secondAnswer),
                self.user("Q3-I"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 6)
            XCTAssertEqual(rendered[0], "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertTrue(rendered[1].hasSuffix("Q1-I"),
                          "question text stays; only the answer folds")
            self.assertFolded(rendered, at: 2, "[Earlier turn t3 digest] DIGEST-I-THREE")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-I"))
            self.assertFolded(rendered, at: 4, "[Earlier turn t2 digest] DIGEST-I-TWO")
            XCTAssertTrue(rendered[5].hasSuffix("Q3-I"), "frontier intact")
        }
    }

    /// Unsettled head (owner Q1: first compute stays unswapped): a briefing/task message that
    /// never settles has no ledger anchor. Substitution must start at the first
    /// ANCHORED turn, keeping the head's original text instead of deleting it
    /// with the trunk-to-chain slice.
    func testUnsettledHeadTurnKeepsOriginalText() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "head-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("TASK-BRIEFING-NEVER-SETTLES"), self.user("Q1-H"),
            ])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-H-ONE")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("TASK-BRIEFING-NEVER-SETTLES"),
                self.user("Q1-H"), self.assistant("A1-H"), self.user("Q2-H"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 5)
            XCTAssertEqual(rendered[0], "DIGEST-SPIKE-TRUNK-SYSTEM")
            XCTAssertEqual(rendered[1], "TASK-BRIEFING-NEVER-SETTLES", "head stays raw")
            XCTAssertTrue(rendered[2].hasSuffix("Q1-H"))
            self.assertFolded(rendered, at: 3, "[Earlier turn t1 digest] DIGEST-H-ONE")
            XCTAssertTrue(rendered[4].hasSuffix("Q2-H"), "frontier intact")
        }
    }

    /// Whole-turn substitution (owner Q2: tool sessions swap whole; tools are not conclusions):
    /// assistant tool_calls legs and tool results inside a settled turn are
    /// deleted with the turn segment; the digest chain carries the conclusion.
    func testToolLegsSubstituteWithTheirWholeTurn() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "tool-\(UUID().uuidString)"
        let toolCall: [String: Any] = [
            "role": "assistant", "content": "",
            "tool_calls": [[
                "id": "call_1", "type": "function",
                "function": ["name": "noop", "arguments": "{}"],
            ]],
        ]
        let toolResult: [String: Any] = [
            "role": "tool", "tool_call_id": "call_1", "content": "TOOL-OUTPUT-DETAIL",
        ]
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-W")])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-W"), toolCall, toolResult,
                self.assistant("A1-W"), self.user("Q2-W"),
            ])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-W-ONE")
            try await self.seedDigest(session: session, turn: 2, text: "DIGEST-W-TWO")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-W"), toolCall, toolResult,
                self.assistant("A1-W"), self.user("Q2-W"), self.assistant("A2-W"),
                self.user("Q3-W"),
            ])
            let rendered = self.stub.messages
            XCTAssertEqual(rendered.count, 8, "in place: nothing is inserted or cut")
            XCTAssertTrue((rendered[1].object?["content"]?.messageText ?? "").hasSuffix("Q1-W"))
            // The tool leg keeps its role and its tool_call id; only its text folds.
            XCTAssertEqual(rendered[2].object?["role"]?.string, "assistant")
            XCTAssertNotNil(rendered[2].object?["tool_calls"], "the leg keeps its tool_calls")
            XCTAssertEqual(rendered[3].object?["role"]?.string, "tool",
                           "a tool result keeps its role")
            XCTAssertEqual(rendered[3].object?["tool_call_id"]?.string, "call_1")
            self.assertFolded(self.renderedTexts(rendered), at: 4,
                              "[Earlier turn t1 digest] DIGEST-W-ONE")
            XCTAssertEqual(self.renderedTexts(rendered)[3], "[Earlier turn t1]",
                           "the tool reading folds to a pointer")
            XCTAssertTrue((rendered[5].object?["content"]?.messageText ?? "").hasSuffix("Q2-W"))
            self.assertFolded(self.renderedTexts(rendered), at: 6,
                              "[Earlier turn t2 digest] DIGEST-W-TWO")
            XCTAssertTrue((rendered[7].object?["content"]?.messageText ?? "").hasSuffix("Q3-W"))
            XCTAssertFalse(self.renderedTexts(rendered).contains { $0.contains("TOOL-OUTPUT-DETAIL") })
        }
    }

    /// The substitution contract is SHAPE PRESERVATION (owner 2026-12-01): the
    /// array the client sent comes back with the same count, the same roles in
    /// the same order, the same tool_call ids, and the client's own questions
    /// untouched — only covered TEXT shrinks. Deleting elements renumbers the
    /// array the client rebuilds next turn, so nothing after the splice point
    /// anchors and the prefix never matches.
    func testSubstitutionKeepsTheClientsArrayShape() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "shape-\(UUID().uuidString)"
        let toolCall: [String: Any] = [
            "role": "assistant", "content": "",
            "tool_calls": [[
                "id": "call_9", "type": "function",
                "function": ["name": "noop", "arguments": "{}"],
            ]],
        ]
        let toolResult: [String: Any] = [
            "role": "tool", "tool_call_id": "call_9", "content": "TOOL-SHAPE-DETAIL",
        ]
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-S")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-S-ONE")
            let history: [[String: Any]] = [
                self.system, self.user("Q1-S"), toolCall, toolResult,
                self.assistant("A1-S"), self.user("Q2-S"),
            ]
            self.stub.completion = .capped
            _ = try await self.dispatch(session: session, messages: history)
            let rendered = self.stub.messages
            XCTAssertEqual(rendered.count, history.count, "no element is inserted or cut")
            XCTAssertEqual(
                rendered.map { $0.object?["role"]?.string },
                history.map { $0["role"] as? String },
                "roles keep their order")
            XCTAssertNotNil(rendered[2].object?["tool_calls"],
                            "a tool-call leg keeps its tool_calls")
            XCTAssertEqual(rendered[3].object?["tool_call_id"]?.string, "call_9",
                           "a tool result keeps the id that binds it to its leg")
            XCTAssertTrue((rendered[1].object?["content"]?.messageText ?? "").hasSuffix("Q1-S"),
                          "the client's own question keeps its bytes")
            XCTAssertTrue((rendered[5].object?["content"]?.messageText ?? "").hasSuffix("Q2-S"),
                          "the frontier keeps its bytes")
            self.assertFolded(self.renderedTexts(rendered), at: 4,
                              "[Earlier turn t1 digest] DIGEST-S-ONE")
            XCTAssertFalse(self.renderedTexts(rendered).contains {
                $0.contains("TOOL-SHAPE-DETAIL")
            }, "the covered text does fold away")
        }
    }

    /// Contiguity: a digest for turn 2 with turn 1 missing cannot be substituted
    /// (the chain must be a contiguous prefix) — covered==0, full fail-open.
    func testNonContiguousCoverageFallsBackToOriginal() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "noncontig-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-NC")])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-NC"), self.assistant("A1-NC"), self.user("Q2-NC"),
            ])
            // t1's digest lands at settle; remove it so a gap exists between t1 and t2.
            try await self.forgetDigest(session: session, turn: 1)
            try await self.seedDigest(session: session, turn: 2, text: "DIGEST-NC-TWO")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-NC"), self.assistant("A1-NC"),
                self.user("Q2-NC"), self.assistant("A2-NC"), self.user("Q3-NC"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 6)
            XCTAssertFalse(rendered.contains { $0.contains("[Earlier turn") })
        }
    }

    /// Convergence: once the lagging digest lands, the next render is the full
    /// chain again — byte-identical to complete-coverage substitution.
    func testPartialConvergesToFullChainWhenCoverageCompletes() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "converge-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-C")])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-C"), self.assistant("A1-C"), self.user("Q2-C"),
            ])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-C-ONE")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-C"), self.assistant("A1-C"),
                self.user("Q2-C"), self.assistant("A2-C"), self.user("Q3-C"),
            ])
            XCTAssertEqual(self.renderedTexts(self.stub.messages).count, 6, "partial first")
            // The previous dispatch settled t3; coverage completes for every
            // settled turn. The frontier must ADVANCE (Q4): a byte-identical
            // re-dispatch hits demand-keyed answer reuse and never generates,
            // so the stub would still hold the partial render.
            try await self.seedDigest(session: session, turn: 2, text: "DIGEST-C-TWO")
            // t3 is the turn the previous dispatch just settled, so the product
            // owns its digest. Wait for that write before overriding it.
            try await self.waitForProductDigest(session: session, turn: 3)
            try await self.seedDigest(session: session, turn: 3, text: "DIGEST-C-THREE")
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-C"), self.assistant("A1-C"),
                self.user("Q2-C"), self.assistant("A2-C"),
                self.user("Q3-C"), self.assistant("A3-C"), self.user("Q4-C"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertEqual(rendered.count, 8, "full chain once coverage completes")
            XCTAssertTrue(rendered[1].hasSuffix("Q1-C"), "got: \(rendered)")
            self.assertFolded(rendered, at: 2, "[Earlier turn t1 digest] DIGEST-C-ONE")
            XCTAssertTrue(rendered[3].hasSuffix("Q2-C"), "got: \(rendered)")
            self.assertFolded(rendered, at: 4, "[Earlier turn t2 digest] DIGEST-C-TWO")
            XCTAssertTrue(rendered[5].hasSuffix("Q3-C"))
            self.assertFolded(rendered, at: 6, "[Earlier turn t3 digest] DIGEST-C-THREE")
            XCTAssertTrue(rendered[7].hasSuffix("Q4-C"))
        }
    }
}
