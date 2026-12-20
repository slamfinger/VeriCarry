import Foundation
import XCTest
import LOCALBCore
import VeriCarryRuntimeContract

@testable import VeriCarry

/// Determinism, truth-row immutability, convergence and live settlement anchors.
///
/// Behaviour-split from the former DigestPrefixSubstitutionTests monolith.
final class DigestSubstitutionLiveSettlementTests: DigestPrefixSubstitutionTestCase {

    /// Same stored state + same request shape renders byte-identical twice.
    /// `.capped` keeps the requests from settling, so the gate inputs do not move.
    func testSubstitutedRenderingIsDeterministic() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "det-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-DET")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-DET-ONE")
            self.stub.completion = .capped
            let history: [[String: Any]] = [
                self.system, self.user("Q1-DET"), self.assistant("A1-DET"), self.user("Q2-DET"),
            ]
            _ = try await self.dispatch(session: session, messages: history)
            let first = self.stub.messages
            _ = try await self.dispatch(session: session, messages: history)
            let second = self.stub.messages
            XCTAssertEqual(first, second)
            XCTAssertTrue(self.renderedTexts(first).contains { $0.contains("[Earlier turn t1 digest]") })
        }
    }

    /// Rendering never rewrites existing truth rows: chat_messages / is_objects
    /// rows present before the request are byte-identical after it, and the
    /// digest/ledger tables are untouched by a non-settling substituted request.
    func testSubstitutionDoesNotMutateExistingTruthRows() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "truth-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-TRUTH")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-TRUTH-ONE")
            let cutoff = try self.queryRows("SELECT COALESCE(MAX(id),0) FROM chat_messages;")[0][0]
            let objectCutoff = try self.queryRows("SELECT COALESCE(MAX(created_order),0) FROM is_objects;")[0][0]
            let messagesBefore = try self.queryRows("""
            SELECT id, session_id, role, content, content_object_id, turn_state
            FROM chat_messages WHERE id <= \(cutoff) ORDER BY id;
            """)
            let objectsBefore = try self.queryRows("""
            SELECT object_id, byte_size, length(content) FROM is_objects
            WHERE created_order <= \(objectCutoff) ORDER BY created_order;
            """)
            let digestsBefore = try self.queryRows(
                "SELECT session_id, turn_index, digest FROM turn_digests ORDER BY session_id, turn_index;")
            let ledgerBefore = try self.queryRows(
                "SELECT session_id, turn_index, request_id FROM chat_turn_ledger ORDER BY session_id, turn_index;")

            self.stub.completion = .capped
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-TRUTH"), self.assistant("A1-TRUTH"), self.user("Q2-TRUTH"),
            ])
            XCTAssertTrue(self.renderedTexts(self.stub.messages).contains { $0.contains("[Earlier turn") })

            XCTAssertEqual(try self.queryRows("""
            SELECT id, session_id, role, content, content_object_id, turn_state
            FROM chat_messages WHERE id <= \(cutoff) ORDER BY id;
            """), messagesBefore)
            XCTAssertEqual(try self.queryRows("""
            SELECT object_id, byte_size, length(content) FROM is_objects
            WHERE created_order <= \(objectCutoff) ORDER BY created_order;
            """), objectsBefore)
            XCTAssertEqual(try self.queryRows(
                "SELECT session_id, turn_index, digest FROM turn_digests ORDER BY session_id, turn_index;"),
                digestsBefore)
            XCTAssertEqual(try self.queryRows(
                "SELECT session_id, turn_index, request_id FROM chat_turn_ledger ORDER BY session_id, turn_index;"),
                ledgerBefore)
        }
    }

    /// Convergence: an answer settled under a substituted prefix stays reusable
    /// by a later request whose rendering fell back to the original history —
    /// the demand key never saw the rendering at all.
    func testConvergencePreservedUnderSubstitution() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "conv-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-CONV")])
            try await self.seedDigest(session: session, turn: 1, text: "DIGEST-CONV-ONE")
            let second = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-CONV"), self.assistant("A1-CONV"), self.user("Q2-CONV"),
            ])
            XCTAssertEqual(second.status, 200)
            XCTAssertTrue(self.renderedTexts(self.stub.messages).contains { $0.contains("[Earlier turn") })
            XCTAssertEqual(self.stub.generate, 2)

            let third = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-CONV"), self.assistant("A1-CONV"),
                self.user("Q2-CONV"), self.assistant(self.stub.text), self.user("Q2-CONV"),
            ])
            XCTAssertEqual(third.status, 200)
            XCTAssertEqual(self.stub.generate, 2, "the repeated demand must reuse, not generate")
            let choices = third.body["choices"] as? [[String: Any]]
            let message = choices?.first?["message"] as? [String: Any]
            XCTAssertEqual(message?["content"] as? String, self.stub.text)
        }
    }

    /// The live hook records one contiguous ledger turn per settled genuine
    /// question — not per request, not per tool-loop leg.
    func testLiveSettlementsRecordContiguousLedgerTurns() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "ledger-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-L")])
            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-L"), self.assistant("A1-L"), self.user("Q2-L"),
            ])
            let ledger = try self.queryRows("""
            SELECT turn_index FROM chat_turn_ledger
            WHERE session_id='\(session)' ORDER BY turn_index;
            """)
            XCTAssertEqual(ledger, [["1"], ["2"]])
        }
    }

    /// End-to-end production: a settled live turn is digested by the REAL
    /// scheduler (only the model transport is stubbed), the write passes the
    /// ledger source verification — which requires the user and assistant chat
    /// rows to be paired by the ledger's request_id — and the next request
    /// renders that produced digest. No raw-SQL digest seeding anywhere: this
    /// is the anchor that catches a live write path the seeded anchors cannot.
    func testLiveDigestProductionWritesThroughScheduler() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "e2e-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-E2E")])
            // The fix under test: both chat rows carry the ledger request_id.
            let pairs = try self.queryRows("""
            SELECT request_id, COUNT(*) FROM chat_messages
            WHERE session_id='\(session)' AND request_id IS NOT NULL
            GROUP BY request_id;
            """)
            XCTAssertEqual(pairs.count, 1, "one request_id pairs the turn's two rows")
            XCTAssertEqual(pairs[0][1], "2")
            XCTAssertTrue(pairs[0][0].hasPrefix("live-"))

            var produced: [[String]] = []
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                produced = try self.queryRows("""
                SELECT digest FROM turn_digests
                WHERE session_id='\(session)' AND turn_index=1;
                """)
                if !produced.isEmpty { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertEqual(
                produced,
                [[TurnDigestText.mechanical(
                    question: "Q1-E2E", answer: self.stub.text).digest]],
                "the producer must write through source verification, not be refused by unpaired rows")

            _ = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-E2E"), self.assistant("A1-E2E"), self.user("Q2-E2E"),
            ])
            let rendered = self.renderedTexts(self.stub.messages)
            XCTAssertTrue(
                rendered.contains {
                    $0.contains("[Earlier turn t1 digest] "
                        + TurnDigestText.mechanical(
                            question: "Q1-E2E", answer: self.stub.text).digest)
                },
                "the produced digest must render without any seeded rows")
            // Let the drain finish turn 2 before teardown so no job is in
            // flight when the class-level guards go up.
            let drained = await TurnDigestScheduler.waitForDrainIdleForTesting()
            XCTAssertTrue(drained, "the live drain must go idle before teardown")
        }
    }

    // MARK: - Q2 warm digest (settle-time write + instant substitution)





    /// Fix 1: the rendering gate freezes before admission, so a fast feed can
    /// freeze turn N+1's render before turn N's warm write lands (covered =
    /// anchored-1). The post-admission refresh re-runs the gate once the permit
    /// is held (warm write landed by then) so GENERATION uses covered==anchored,
    /// not a lagging raw tail. A warm delay widens the race window; the assertion
    /// holds whether prepare or refresh supplied the coverage.
    /// After digests went mechanical there is no "warm-up missed it" lagging turn: the digest
    /// lands at settle. This guards the other face of the same thing — round two's preparation
    /// still reads t1's digest from the DB and swaps it in, not refeeding last turn as raw text.
    func testSecondTurnSubstitutesTheDigestWrittenAtSettle() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "refresh-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(
                session: session, messages: [self.system, self.user("Q1-RF")])
            let second = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-RF"), self.assistant(self.stub.text),
                self.user("Q2-RF"),
            ])
            XCTAssertEqual(second.status, 200)
            let expected = TurnDigestText.mechanical(
                question: "Q1-RF", answer: self.stub.text).digest
            XCTAssertTrue(
                self.renderedTexts(self.stub.messages).contains {
                    $0.contains("[Earlier turn t1 digest] " + expected)
                },
                "generation must use the settled digest, not the raw turn")
        }
    }

    // MARK: - L63: duplicate reuse settlement

    /// A duplicate reuse request records its disposition but never creates a
    /// second ledger turn, digest, or digest source receipt.
    func testDuplicateReuseTurnDoesNotCreateSecondDigest() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "copy-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-C")])
            let expected = TurnDigestText.mechanical(
                question: "Q1-C", answer: self.stub.text).digest
            try await self.waitUntil("turn 1 digest at settle") {
                try self.queryRows("""
                SELECT digest FROM turn_digests WHERE session_id='\(session)' AND turn_index=1;
                """) == [[expected]]
            }
            XCTAssertEqual(self.stub.digestGenerate, 0, "摘要是机械档，不调模型")
            let second = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-C"), self.assistant(self.stub.text), self.user("Q1-C"),
            ])
            XCTAssertEqual(second.status, 200)
            XCTAssertEqual(self.stub.generate, 1, "the repeat reuses, not generates")
            XCTAssertEqual(try self.queryRows("""
            SELECT turn_index FROM chat_turn_ledger WHERE session_id='\(session)';
            """), [["1"]])
            XCTAssertEqual(try self.queryRows("""
            SELECT digest FROM turn_digests WHERE session_id='\(session)' ORDER BY turn_index;
            """), [[expected]])
            XCTAssertEqual(try self.queryRows("""
            SELECT COUNT(*) FROM turn_digest_sources WHERE session_id='\(session)';
            """), [["1"]])
            XCTAssertEqual(self.stub.digestGenerate, 0, "no digest generation at all")
        }
    }

    /// When the duplicate settles before the source digest lands, only the
    /// source turn is scheduled and the duplicate creates no pending digest.
    func testDuplicateReuseTurnDoesNotQueueDigestBeforeSourceLands() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        let session = "copyfwd-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(session: session, messages: [self.system, self.user("Q1-F")])
            let second = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q1-F"), self.assistant(self.stub.text), self.user("Q1-F"),
            ])
            XCTAssertEqual(second.status, 200)
            XCTAssertEqual(self.stub.generate, 1, "the repeat reuses, not generates")
            try await self.waitUntil("source turn digest") {
                try !self.queryRows("""
                SELECT digest FROM turn_digests WHERE session_id='\(session)' AND turn_index=1;
                """).isEmpty
            }
            XCTAssertEqual(try self.queryRows("""
            SELECT turn_index FROM chat_turn_ledger WHERE session_id='\(session)';
            """), [["1"]])
            XCTAssertEqual(try self.queryRows("""
            SELECT turn_index FROM turn_digests WHERE session_id='\(session)' ORDER BY turn_index;
            """), [["1"]])
            XCTAssertEqual(self.stub.digestGenerate, 0, "the duplicate schedules no digest")
        }
    }
}
