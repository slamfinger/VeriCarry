import Foundation
import XCTest
import LOCALBCore
import VeriCarryRuntimeContract

@testable import VeriCarry

/// Message-signature diagnostics, reuse marks and admission ordering anchors.
///
/// Behaviour-split from the former DigestPrefixSubstitutionTests monolith.
final class DigestMessageSignatureDiagnosticsTests: DigestPrefixSubstitutionTestCase {

    func testMessageSignatureDiagnosticsOffEmitsNothing() async throws {
        let collector = DiagnosticCollector()
        MessageSignatureDiagnostics.sink = { collector.append($0) }
        unsetenv("VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS")
        let session = "msg-sig-off-\(UUID().uuidString)"
        try await withServer {
            let response = try await self.dispatch(
                session: session, messages: [self.system, self.user("Q-MSG-SIG-OFF")])
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(self.renderedTexts(self.stub.messages).count, 2)
        }
        XCTAssertTrue(collector.lines.isEmpty)
    }

    func testMessageSignatureDiagnosticsHTTPStagesArePrivateAndCorrelated() async throws {
        let collector = DiagnosticCollector()
        MessageSignatureDiagnostics.sink = { collector.append($0) }
        setenv("VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS", "1", 1)
        let session = "msg-sig-http-\(UUID().uuidString)"
        let tools: [[String: Any]] = [[
            "type": "function",
            "function": [
                "name": "private_tool",
                "description": "PRIVATE-TOOL-SCHEMA",
                "parameters": [
                    "type": "object",
                    "properties": ["token": ["type": "string", "description": "PRIVATE-TOOL-ARG"]],
                ],
            ],
        ]]
        try await withServer {
            let response = try await self.dispatch(
                session: session,
                messages: [
                    self.system,
                    self.user("PRIVATE-OLD-QUESTION"),
                    [
                        "role": "assistant",
                        "content": "PRIVATE-ASSISTANT",
                        "tool_calls": [[
                            "id": "call-private",
                            "type": "function",
                            "function": ["name": "private_tool", "arguments": "{\"token\":\"PRIVATE-TOOL-ARG\"}"],
                        ]],
                    ],
                    ["role": "tool", "tool_call_id": "call-private", "content": "PRIVATE-TOOL-RESULT"],
                    self.user("PRIVATE-CURRENT-QUESTION"),
                ],
                tools: tools)
            XCTAssertEqual(response.status, 200)
        }
        // The request's diagnostics scope closes after the response is flushed,
        // so the terminal-gap stages (B5/B6) land just after dispatch returns.
        // Poll for them instead of racing the scope exit.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, diagnosticPayloads(collector.lines).count < 7 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let payloads = diagnosticPayloads(collector.lines)
        XCTAssertEqual(payloads.compactMap { $0["stage"] as? String }, [
            "B0", "B1", "B2", "B3", "B4", "B5", "B6",
        ])
        let requestIDs = Set(payloads.compactMap { $0["request_id"] as? String })
        XCTAssertEqual(requestIDs.count, 1)
        let sessionFingerprints = Set(payloads.compactMap { $0["session_fingerprint"] as? String })
        XCTAssertEqual(sessionFingerprints.count, 1)
        XCTAssertEqual(sessionFingerprints.first?.count, 12)
        let logged = collector.lines.joined(separator: "\n")
        for marker in [
            "PRIVATE-OLD-QUESTION", "PRIVATE-ASSISTANT", "PRIVATE-TOOL-RESULT",
            "PRIVATE-CURRENT-QUESTION", "PRIVATE-TOOL-SCHEMA", "PRIVATE-TOOL-ARG", "call-private",
        ] {
            XCTAssertFalse(logged.contains(marker), "diagnostic leaked \(marker)")
        }
        let b0 = try XCTUnwrap(payloads.first)
        XCTAssertEqual((b0["tool_schema_sha256"] as? String)?.count, 64)
        let b0Messages = b0["messages"] as? [[String: Any]] ?? []
        let assistantSignature = try XCTUnwrap(b0Messages.first { $0["role"] as? String == "assistant" })
        XCTAssertEqual((assistantSignature["tool_identity_sha256"] as? String)?.count, 64)
        let b3 = try XCTUnwrap(payloads.first { $0["stage"] as? String == "B3" })
        XCTAssertEqual(b3["applied"] as? Bool, false)
        let b4 = try XCTUnwrap(payloads.first { $0["stage"] as? String == "B4" })
        XCTAssertEqual(b4["missing"] as? Bool, nil)
    }

    func testMessageSignatureDiagnosticsStabilityNormalizationAndMetrics() async throws {
        XCTAssertFalse(MessageSignatureDiagnostics.isCurrentChatRequest("req-outside"))
        await MessageSignatureDiagnostics.$chatRequestID.withValue("req-scoped") {
            XCTAssertTrue(MessageSignatureDiagnostics.isCurrentChatRequest("req-scoped"))
            XCTAssertFalse(MessageSignatureDiagnostics.isCurrentChatRequest("req-other"))
        }
        XCTAssertFalse(MessageSignatureDiagnostics.isCurrentChatRequest("req-scoped"))
        let collector = DiagnosticCollector()
        MessageSignatureDiagnostics.sink = { collector.append($0) }
        setenv("VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS", "1", 1)
        let messages: [JSONValue] = [
            .object(["role": .string("user"), "content": .array([
                .object(["type": .string("text"), "text": .string("PRIVATE-MULTIPART")])
            ])]),
            .object(["role": .string("assistant"), "content": .string("PRIVATE-ANSWER")]),
        ]
        MessageSignatureDiagnostics.record(
            stage: "B0", requestID: "req-stable", messages: messages)
        MessageSignatureDiagnostics.record(
            stage: "B0", requestID: "req-stable", messages: messages)
        var changed = messages
        changed[1] = .object(["role": .string("assistant"), "content": .string("PRIVATE-CHANGED")])
        MessageSignatureDiagnostics.record(
            stage: "B1", requestID: "req-stable", messages: changed, previousMessages: messages)
        MessageSignatureDiagnostics.recordNormalized(
            requestID: "req-stable", sessionID: "session-private",
            messages: [.init(role: "user", content: "PRIVATE-MULTIPART", hasTool: false)],
            previousMessages: [messages[0]], fields: ["route": "cold_rebuild"])
        MessageSignatureDiagnostics.recordMetrics(
            requestID: "req-stable", sessionID: "session-private",
            promptTokens: 123, cacheHitTokens: 45, generationTokens: 6,
            cacheTokensBefore: 40, cacheEfficiency: 0.36, reuseMode: "rebuild",
            ttftSeconds: 1.2, promptSeconds: 0.8, deltaMessages: 1,
            reused: false, completion: "complete", forkCommonTokens: 12,
            forkLedgerTokens: 20, route: "prefix_extend", kvStrategy: "affine4")
        MessageSignatureDiagnostics.recordMissing(
            stage: "B6", requestID: "req-reuse", sessionID: "session-private",
            reason: "answer_reuse", previousStage: "B5")

        let payloads = diagnosticPayloads(collector.lines)
        let first = try XCTUnwrap(payloads.first)
        let second = try XCTUnwrap(payloads.dropFirst().first)
        XCTAssertEqual(
            first["message_sequence_sha256"] as? String,
            second["message_sequence_sha256"] as? String)
        let b1 = try XCTUnwrap(payloads.first { $0["stage"] as? String == "B1" })
        XCTAssertEqual(b1["first_difference_index"] as? Int, 1)
        let b5 = try XCTUnwrap(payloads.first { $0["stage"] as? String == "B5" })
        XCTAssertTrue(b5["first_content_difference_index"] is NSNull)
        let b6 = try XCTUnwrap(payloads.first {
            $0["stage"] as? String == "B6" && $0["request_id"] as? String == "req-stable"
        })
        XCTAssertEqual(b6["cache_hit_tokens"] as? Int, 45)
        XCTAssertEqual(b6["route"] as? String, "prefix_extend")
        let missing = try XCTUnwrap(payloads.first { $0["request_id"] as? String == "req-reuse" })
        XCTAssertEqual(missing["missing"] as? Bool, true)
        let logged = collector.lines.joined(separator: "\n")
        for marker in ["PRIVATE-MULTIPART", "PRIVATE-ANSWER", "PRIVATE-CHANGED", "session-private"] {
            XCTAssertFalse(logged.contains(marker), "diagnostic leaked \(marker)")
        }
    }

    func testMessageSignatureDiagnosticsNormalizedSourceDetectsToolMutation() throws {
        let collector = DiagnosticCollector()
        MessageSignatureDiagnostics.sink = { collector.append($0) }
        setenv("VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS", "1", 1)
        func source(_ arguments: String) -> JSONValue {
            .object([
                "role": .string("assistant"),
                "content": .string("PRIVATE-TOOL-NARRATION"),
                "tool_calls": .array([.object([
                    "id": .string("PRIVATE-CALL-ID"),
                    "function": .object([
                        "name": .string("private_tool"),
                        "arguments": .string(arguments),
                    ]),
                ])]),
            ])
        }
        let original = source("{\"token\":\"PRIVATE-ARG-A\"}")
        let mutated = source("{\"token\":\"PRIVATE-ARG-B\"}")
        let originalIncoming = NativeMLX.makeChatMessages([original])
        let echo = NativeMLX.normalizeToolEcho([mutated], against: [original])
        XCTAssertEqual(echo.replacedCalls, 1)
        XCTAssertEqual(echo.messages, [original])
        let normalizedIncoming = NativeMLX.makeChatMessages(echo.messages)
        let normalized = NativeMLX.diagnosticNormalizedMessages(
            sourceMessages: [original], incoming: originalIncoming)
        let mutatedNormalized = NativeMLX.diagnosticNormalizedMessages(
            sourceMessages: [mutated], incoming: normalizedIncoming)
        XCTAssertEqual(normalized.first?.content, mutatedNormalized.first?.content)
        XCTAssertEqual(normalized.first?.hasTool, mutatedNormalized.first?.hasTool)
        MessageSignatureDiagnostics.recordNormalized(
            requestID: "req-tool-a", sessionID: "session-private",
            messages: normalized, previousMessages: [original])
        MessageSignatureDiagnostics.recordNormalized(
            requestID: "req-tool-b", sessionID: "session-private",
            messages: mutatedNormalized, previousMessages: [original])
        let payloads = diagnosticPayloads(collector.lines)
        let first = try XCTUnwrap(payloads.first)
        let second = try XCTUnwrap(payloads.dropFirst().first)
        XCTAssertTrue(first["first_content_difference_index"] is NSNull)
        XCTAssertTrue(second["first_content_difference_index"] is NSNull)
        XCTAssertEqual(second["first_source_difference_index"] as? Int, 0)
        let firstMessage = try XCTUnwrap((first["messages"] as? [[String: Any]])?.first)
        let secondMessage = try XCTUnwrap((second["messages"] as? [[String: Any]])?.first)
        XCTAssertEqual(secondMessage["changed"] as? Bool, true)
        XCTAssertNotEqual(
            firstMessage["source_structure_sha256"] as? String,
            secondMessage["source_structure_sha256"] as? String)
        XCTAssertNotEqual(
            first["message_sequence_sha256"] as? String,
            second["message_sequence_sha256"] as? String)
        let logged = collector.lines.joined(separator: "\n")
        for marker in ["PRIVATE-ARG-A", "PRIVATE-ARG-B", "PRIVATE-CALL-ID", "PRIVATE-TOOL-NARRATION"] {
            XCTAssertFalse(logged.contains(marker), "diagnostic leaked \(marker)")
        }
    }

    func testMessageSignatureDiagnosticsEarlyExitUsesCanonicalSessionFingerprint() async throws {
        let collector = DiagnosticCollector()
        MessageSignatureDiagnostics.sink = { collector.append($0) }
        setenv("VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS", "1", 1)
        let canonicalSession = "canonical-early-exit-session"
        let engineSession = "codex-thread:" + String(repeating: "x", count: 116)
        await MessageSignatureDiagnostics.scoped(
            requestID: "req-canonical-exit", sessionID: canonicalSession
        ) {
            MessageSignatureDiagnostics.recordMissing(
                stage: "B5", requestID: "req-canonical-exit", sessionID: engineSession,
                reason: "generation_exited_before_incoming", previousStage: "B4")
            MessageSignatureDiagnostics.recordMetrics(
                requestID: "req-canonical-exit", sessionID: engineSession,
                promptTokens: nil, cacheHitTokens: nil, generationTokens: nil,
                cacheTokensBefore: nil, cacheEfficiency: nil, reuseMode: nil,
                ttftSeconds: nil, promptSeconds: nil, deltaMessages: 0,
                reused: false, completion: "unconfirmed", forkCommonTokens: nil,
                forkLedgerTokens: nil, route: "cold_rebuild", kvStrategy: nil)
        }
        let payloads = diagnosticPayloads(collector.lines).filter {
            $0["request_id"] as? String == "req-canonical-exit"
        }
        let expected = try XCTUnwrap(MessageSignatureDiagnostics.fingerprint(canonicalSession))
        XCTAssertEqual(expected.count, 12)
        XCTAssertFalse(payloads.isEmpty)
        for payload in payloads {
            XCTAssertEqual(payload["session_fingerprint"] as? String, expected)
        }
        let logged = collector.lines.joined(separator: "\n")
        XCTAssertFalse(logged.contains(canonicalSession))
        XCTAssertFalse(logged.contains(engineSession))
    }

    func testMessageSignatureDiagnosticsEarlyExitRecordsMissingStages() async throws {
        let collector = DiagnosticCollector()
        MessageSignatureDiagnostics.sink = { collector.append($0) }
        setenv("VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS", "1", 1)
        try await withServer {
            let payload = try JSONSerialization.data(withJSONObject: [
                "model": "digest-prefix-http-test", "messages": [], "stream": false,
            ])
            let result = try await LOCALBAuthorizedE2E.send(
                host: host, port: port, method: "POST",
                path: "/v1/chat/completions",
                contentType: "application/json", body: payload)
            XCTAssertEqual(result.1.statusCode, 400)
        }
        // The request's diagnostics scope closes after the response is flushed,
        // so the terminal-gap stages land just after send returns (same as the
        // HTTP-correlation test above). Poll instead of racing the scope exit.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, diagnosticPayloads(collector.lines).count < 7 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let payloads = diagnosticPayloads(collector.lines)
        XCTAssertEqual(payloads.compactMap { $0["stage"] as? String }, [
            "B0", "B1", "B2", "B3", "B4", "B5", "B6",
        ])
        XCTAssertEqual(Set(payloads.compactMap { $0["session_fingerprint"] as? String }).count, 1)
        for payload in payloads.dropFirst() {
            XCTAssertEqual(payload["missing"] as? Bool, true)
            XCTAssertEqual(payload["reason"] as? String, "invalid_chat_payload")
        }
        XCTAssertEqual(self.stub.generate, 0)
    }

    func testMessageSignatureDiagnosticsReuseMarksMissingEngineStages() async throws {
        let collector = DiagnosticCollector()
        MessageSignatureDiagnostics.sink = { collector.append($0) }
        setenv("VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS", "1", 1)
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        stub.digestText = "摘要：诊断复用轮。\n关键词：诊断 复用"
        let session = "msg-sig-reuse-\(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(
                session: session, messages: [self.system, self.user("Q-MSG-SIG-REUSE")])
            let firstLineCount = collector.lines.count
            let second = try await self.dispatch(session: session, messages: [
                self.system, self.user("Q-MSG-SIG-REUSE"),
                self.assistant(self.stub.text), self.user("Q-MSG-SIG-REUSE"),
            ])
            XCTAssertEqual(second.status, 200)
            XCTAssertEqual(self.stub.generate, 1, "the repeat must reuse without a model call")
            let allPayloads = diagnosticPayloads(Array(collector.lines.dropFirst(firstLineCount)))
            let secondRequestID = try XCTUnwrap(allPayloads.first { $0["stage"] as? String == "B0" }?["request_id"] as? String)
            let payloads = allPayloads.filter { $0["request_id"] as? String == secondRequestID }
            XCTAssertEqual(payloads.compactMap { $0["stage"] as? String }, [
                "B0", "B1", "B2", "B3", "B4", "B5", "B6",
            ])
            for stage in ["B4", "B5", "B6"] {
                let payload = try XCTUnwrap(payloads.first { $0["stage"] as? String == stage })
                XCTAssertEqual(payload["missing"] as? Bool, true)
                XCTAssertEqual(payload["reason"] as? String, "answer_reuse")
            }
        }
    }

    func testClientTurnIndexIsRejectedAndSevenConcurrentDuplicatesSettleOnce() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        setenv("VERICARRY_IS_ANSWER_REUSE", "0", 1)
        stub.digestText = "摘要：L63 并发重复请求只结算一次。\n关键词：L63 并发 重复"
        let rejectedSession = "l63-rejected-\(UUID().uuidString)"
        try await withServer {
            let rejected = try await self.dispatch(
                session: rejectedSession, messages: [self.user("must not settle")],
                turnIndex: 20261134)
            XCTAssertEqual(rejected.status, 400)
            XCTAssertTrue("\(rejected.body)".contains("turn_index"))
            XCTAssertEqual(self.stub.generate, 0)
            XCTAssertEqual(
                try self.queryRows("SELECT COUNT(*) FROM chat_turn_ledger WHERE session_id='\(rejectedSession)';"),
                [["0"]])

            let session = "l63-concurrent-\(UUID().uuidString)"
            let question = "L63 concurrent same canonical question \(UUID().uuidString)"
            try await withThrowingTaskGroup(of: (Int, [String: Any]).self) { group in
                for _ in 0..<7 {
                    group.addTask {
                        // Concurrency 1 + queue 4 holds only 5 in-flight requests; 7 concurrent
                        // identical questions make the 6th and 7th get admission's 503
                        // "retry shortly" (RequestAdmissionScheduler.queueFull). That rejection
                        // happens before dedup, and a retry re-enters the dedup path; this does
                        // not loosen the gate — the gate is "settled once, six fingerprints" —
                        // the rejected request must be resent before it can be deduped.
                        var attempt = 0
                        while true {
                            let result = try await self.dispatch(
                                session: session, messages: [self.user(question)])
                            let text = "\(result.body)"
                            guard result.status == 503,
                                  text.contains("concurrency queue is full"),
                                  attempt < 5 else {
                                return (result.status, result.body)
                            }
                            attempt += 1
                            try await Task.sleep(nanoseconds: 100_000_000)
                        }
                    }
                }
                for try await (status, _) in group {
                    XCTAssertEqual(status, 200)
                }
            }
            try await self.waitUntil("one concurrent duplicate digest") {
                try self.queryRows("SELECT COUNT(*) FROM turn_digests WHERE session_id='\(session)';") == [["1"]]
            }
            XCTAssertEqual(
                try self.queryRows("SELECT COUNT(*) FROM chat_turn_ledger WHERE session_id='\(session)';"),
                [["1"]])
            // The disposition audit is keyed (session, request_id). Duplicates
            // that land after the first leg wrote an answer adopt that round's
            // request id (`openRoundRow`) and cannot each add a row, so the
            // count is not one per duplicate; what must hold is that no
            // duplicate was accepted as a turn of its own.
            XCTAssertEqual(
                try self.queryRows(
                    "SELECT COUNT(*) FROM turn_dispositions WHERE session_id='\(session)' AND disposition<>'fingerprint';"),
                [["0"]])
            let fingerprints = Int(
                try self.queryRows(
                    "SELECT COUNT(*) FROM turn_dispositions WHERE session_id='\(session)' AND disposition='fingerprint';"
                )[0][0]) ?? 0
            XCTAssertGreaterThanOrEqual(fingerprints, 1)
            XCTAssertLessThanOrEqual(fingerprints, 6)
        }
        unsetenv("VERICARRY_IS_ANSWER_REUSE")
    }

    func testAuxiliaryDeclarationTakesPriorityOverFingerprint() async throws {
        setenv("VERICARRY_DIGEST_PREFIX_SUBSTITUTION", "1", 1)
        setenv("VERICARRY_IS_ANSWER_REUSE", "0", 1)
        let session = "l63-aux-header-\(UUID().uuidString)"
        let question = "L63 auxiliary header question \(UUID().uuidString)"
        try await withServer {
            _ = try await self.dispatch(
                session: session, messages: [self.user(question)])
            stub.text = "DIFFERENT-ANSWER-L63-AUX"
            _ = try await self.dispatch(
                session: session, messages: [self.user(question)],
                metadata: ["vericarry_aux": true])
            XCTAssertEqual(
                try self.queryRows("SELECT COUNT(*) FROM chat_turn_ledger WHERE session_id='\(session)';"),
                [["1"]])
            XCTAssertEqual(
                try self.queryRows("SELECT disposition||':'||basis FROM turn_dispositions WHERE session_id='\(session)';"),
                [["aux_header:declared_auxiliary"]])
        }
        unsetenv("VERICARRY_IS_ANSWER_REUSE")
    }

    func testMessageSignatureDiagnosticsPostAdmissionReuseKeepsSingleB4() async throws {
        let collector = DiagnosticCollector()
        MessageSignatureDiagnostics.sink = { collector.append($0) }
        setenv("VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS", "1", 1)
        let admission = RequestAdmissionScheduler(limit: 1)
        requestAdmission = admission
        stub.holdNextGeneration()
        let session = "msg-sig-post-admission-\(UUID().uuidString)"
        try await withServer {
            async let firstResponse = self.dispatch(
                session: session, messages: [self.system, self.user("Q-MSG-SIG-POST-ADMISSION")])
            try await self.waitUntil("first generation to hold") {
                self.stub.generationHeld
            }
            let secondLineStart = collector.lines.count
            async let secondResponse = self.dispatch(
                session: session, messages: [self.system, self.user("Q-MSG-SIG-POST-ADMISSION")])
            try await self.waitUntil("repeat to enter the admission queue") {
                admission.waitingRequestIDs().count == 1
            }
            self.stub.releaseHeldGeneration()
            let first = try await firstResponse
            let second = try await secondResponse
            XCTAssertEqual(first.status, 200)
            XCTAssertEqual(second.status, 200)
            XCTAssertEqual(
                (second.body["vericarry"] as? [String: Any])?["answer_reuse"] as? Bool, true)
            XCTAssertEqual(self.stub.generate, 1)

            let allPayloads = diagnosticPayloads(Array(collector.lines.dropFirst(secondLineStart)))
            let secondRequestID = try XCTUnwrap(allPayloads.first { $0["stage"] as? String == "B0" }?["request_id"] as? String)
            let payloads = allPayloads.filter { $0["request_id"] as? String == secondRequestID }
            let stages = payloads.compactMap { $0["stage"] as? String }
            XCTAssertEqual(stages, ["B0", "B1", "B2", "B3", "B4", "B5", "B6"])
            XCTAssertEqual(Set(stages).count, stages.count)
            let b4 = try XCTUnwrap(payloads.first { $0["stage"] as? String == "B4" })
            XCTAssertNil(b4["missing"] as? Bool)
            for stage in ["B5", "B6"] {
                let payload = try XCTUnwrap(payloads.first { $0["stage"] as? String == stage })
                XCTAssertEqual(payload["missing"] as? Bool, true)
                XCTAssertEqual(payload["reason"] as? String, "answer_reuse")
            }
        }
    }
}
