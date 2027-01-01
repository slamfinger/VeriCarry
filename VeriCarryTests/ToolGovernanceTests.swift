import XCTest
@testable import VeriCarry

/// P1-3 Tool Governance Contract v1 (docs/decisions/TOOL_GOVERNANCE_CONTRACT.md)
/// State machine contract tests: legal/illegal transitions, idempotence, one terminal state.
final class ToolGovernanceTests: XCTestCase {
    private final class LineRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) {
            lock.lock(); lines.append(line); lock.unlock()
        }
        var all: [String] {
            lock.lock(); defer { lock.unlock() }; return lines
        }
        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return lines.count
        }
        func contains(_ needle: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return lines.contains { $0.contains(needle) }
        }
    }

    private var recorder: LineRecorder!
    private var governance: ToolGovernance!

    override func setUp() {
        super.setUp()
        recorder = LineRecorder()
        governance = ToolGovernance { [recorder] line in
            recorder.append(line)
        }
    }

    // MARK: - Legal transitions

    func testResultObservedSilenceNonAwaitingObservationsIsSilentForNonPendingIds() {
        // Unknown id (replayed history from another process): silent.
        governance.resultObserved(
            requestId: "r1", generationId: "r1", toolCallId: "unknown",
            sizeBytes: nil, silenceNonAwaitingObservations: true)
        XCTAssertFalse(recorder.contains("anomaly="))

        // Requested but not yet validated: silent, state untouched.
        governance.requested(
            requestId: "r1", generationId: "r1", toolCallId: "c1",
            tool: "shell", argumentsRaw: "{}")
        governance.resultObserved(
            requestId: "r1", generationId: "r1", toolCallId: "c1",
            sizeBytes: nil, silenceNonAwaitingObservations: true)
        XCTAssertFalse(recorder.contains("anomaly="))
        XCTAssertEqual(governance.state(of: "c1"), .requested)

        // Validated: transitions to result as usual, then a second
        // observation is a silent no-op.
        governance.validated(requestId: "r1", generationId: "r1", toolCallId: "c1")
        governance.resultObserved(
            requestId: "r1", generationId: "r1", toolCallId: "c1",
            sizeBytes: nil, silenceNonAwaitingObservations: true)
        XCTAssertEqual(governance.state(of: "c1"), .result)
        let count = recorder.count
        governance.resultObserved(
            requestId: "r1", generationId: "r1", toolCallId: "c1",
            sizeBytes: nil, silenceNonAwaitingObservations: true)
        XCTAssertEqual(recorder.count, count)
    }

    func testValidatedPathRequestedValidatedDispatchedResult() {
        governance.requested(requestId: "r1", generationId: "r1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")
        governance.validated(requestId: "r1", generationId: "r1", toolCallId: "c1")
        governance.dispatched(requestId: "r1", generationId: "r1", toolCallId: "c1")
        governance.resultObserved(requestId: "r1", generationId: "r1", toolCallId: "c1", sizeBytes: nil)

        // v1.1 emission policy: the normal path emits one RESULT summary line (with durMs);
        // intermediate transitions are folded; fact checks go through state(of:).
        XCTAssertEqual(recorder.count, 1)
        XCTAssertTrue(recorder.contains("event=TOOL_RESULT"))
        XCTAssertTrue(recorder.contains("durMs="))
        XCTAssertFalse(recorder.contains("event=TOOL_REQUESTED"))
        XCTAssertFalse(recorder.contains("event=TOOL_VALIDATED"))
        XCTAssertFalse(recorder.contains("anomaly="))
        XCTAssertEqual(governance.state(of: "c1"), .result)
    }

    func testPreDispatchCancelRejectsWithCancelledCode() {
        governance.requested(requestId: "r1", generationId: "r1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")
        governance.validated(requestId: "r1", generationId: "r1", toolCallId: "c1")
        governance.rejected(requestId: "r1", generationId: "r1", toolCallId: "c1", code: .cancelled, message: "client abort")

        XCTAssertTrue(recorder.contains("event=TOOL_REJECTED"))
        XCTAssertTrue(recorder.contains("code=cancelled"))
        XCTAssertFalse(recorder.contains("event=TOOL_DISPATCHED"))
    }

    func testPostDispatchCancelFailsWithCancelledCode() {
        governance.requested(requestId: "r1", generationId: "r1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")
        governance.validated(requestId: "r1", generationId: "r1", toolCallId: "c1")
        governance.dispatched(requestId: "r1", generationId: "r1", toolCallId: "c1")
        governance.failed(requestId: "r1", generationId: "r1", toolCallId: "c1", code: .cancelled, message: "client abort")

        XCTAssertTrue(recorder.contains("event=TOOL_FAILED"))
        XCTAssertTrue(recorder.contains("code=cancelled"))
    }

    // MARK: - Illegal transitions (do not fabricate a terminal state)

    func testRequestedToResultIsIllegalAndStateUnchanged() {
        governance.requested(requestId: "r1", generationId: "r1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")
        governance.resultObserved(requestId: "r1", generationId: "r1", toolCallId: "c1", sizeBytes: nil)

        XCTAssertTrue(recorder.contains("anomaly=unexpected_state"))
        // State not fabricated: a later legal validated still passes (v1.1: no Validation line)
        governance.validated(requestId: "r1", generationId: "r1", toolCallId: "c1")
        XCTAssertEqual(governance.state(of: "c1"), .validated)
    }

    func testRequestedToFailedIsIllegal() {
        governance.requested(requestId: "r1", generationId: "r1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")
        governance.failed(requestId: "r1", generationId: "r1", toolCallId: "c1", code: .executionError, message: "x")

        XCTAssertTrue(recorder.contains("anomaly=illegal_transition"))
        XCTAssertFalse(recorder.contains("event=TOOL_FAILED"))
    }

    func testRejectedToDispatchedIsIllegal() {
        governance.requested(requestId: "r1", generationId: "r1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")
        governance.rejected(requestId: "r1", generationId: "r1", toolCallId: "c1", code: .policyDenied, message: "denied")
        governance.dispatched(requestId: "r1", generationId: "r1", toolCallId: "c1")

        XCTAssertTrue(recorder.contains("anomaly=illegal_transition from=rejected"))
        // Terminal state was not overturned
        XCTAssertTrue(recorder.contains("event=TOOL_REJECTED"))
        XCTAssertFalse(recorder.contains("event=TOOL_DISPATCHED"))
    }

    func testTerminalStatesAreSticky() {
        governance.requested(requestId: "r1", generationId: "r1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")
        governance.validated(requestId: "r1", generationId: "r1", toolCallId: "c1")
        governance.rejected(requestId: "r1", generationId: "r1", toolCallId: "c1", code: .policyDenied, message: "deny")
        // Any transition after a terminal state is rejected
        governance.validated(requestId: "r1", generationId: "r1", toolCallId: "c1")
        governance.resultObserved(requestId: "r1", generationId: "r1", toolCallId: "c1", sizeBytes: nil)

        XCTAssertTrue(recorder.contains("anomaly=illegal_transition from=rejected"))
    }

    // MARK: - Idempotence

    func testResultReobservationIsNoOp() {
        governance.requested(requestId: "r1", generationId: "r1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")
        governance.validated(requestId: "r1", generationId: "r1", toolCallId: "c1")
        governance.resultObserved(requestId: "r1", generationId: "r1", toolCallId: "c1", sizeBytes: nil)
        let countAfterFirst = recorderContainsCount("event=TOOL_RESULT")
        governance.resultObserved(requestId: "r1", generationId: "r1", toolCallId: "c1", sizeBytes: nil)

        XCTAssertEqual(countAfterFirst, 1, "重复 RESULT 观测不应产生新事件行")
    }

    private func recorderContainsCount(_ needle: String) -> Int {
        recorder.all.filter { $0.contains(needle) }.count
    }

    // MARK: - Unknown / duplicates

    func testUnknownToolCallIdResultIsAnomaly() {
        governance.resultObserved(requestId: "rX", generationId: "rX", toolCallId: "nope", sizeBytes: nil)
        XCTAssertTrue(recorder.contains("anomaly=unknown_tc"))
    }

    func testDuplicateRequestedIsAnomaly() {
        governance.requested(requestId: "r1", generationId: "r1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")
        governance.requested(requestId: "r1", generationId: "r1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")

        XCTAssertTrue(recorder.contains("anomaly=dup_tc"))
    }


    func testExpiredInvocationsArePruned() {
        let start = Date()
        let subject = ToolGovernance(
            emit: { _ in },
            retentionInterval: 10,
            maxRetainedInvocations: 10)
        subject.requested(
            requestId: "r-expired", generationId: "g-expired",
            toolCallId: "expired-call", tool: "shell", argumentsRaw: "{}")
        subject.validated(
            requestId: "r-expired", generationId: "g-expired",
            toolCallId: "expired-call")
        XCTAssertEqual(subject.state(of: "expired-call"), .validated)

        XCTAssertEqual(subject.pruneExpired(now: start.addingTimeInterval(11)), 1)
        XCTAssertNil(subject.state(of: "expired-call"))
        XCTAssertEqual(subject.retainedInvocationCount, 0)
    }

    func testRetentionBoundEvictsTerminalBeforePendingCalls() {
        let subject = ToolGovernance(
            emit: { _ in },
            retentionInterval: 3_600,
            maxRetainedInvocations: 2)

        subject.requested(
            requestId: "r1", generationId: "g1",
            toolCallId: "terminal", tool: "shell", argumentsRaw: "{}")
        subject.rejected(
            requestId: "r1", generationId: "g1", toolCallId: "terminal",
            code: .policyDenied, message: "denied")

        subject.requested(
            requestId: "r2", generationId: "g2",
            toolCallId: "pending-1", tool: "shell", argumentsRaw: "{}")
        subject.requested(
            requestId: "r3", generationId: "g3",
            toolCallId: "pending-2", tool: "shell", argumentsRaw: "{}")

        XCTAssertNil(subject.state(of: "terminal"),
                     "old terminal records are the first capacity eviction candidates")
        XCTAssertEqual(subject.state(of: "pending-1"), .requested)
        XCTAssertEqual(subject.state(of: "pending-2"), .requested)
        XCTAssertEqual(subject.retainedInvocationCount, 2)
    }


    // MARK: - Terminal classification and orphan reporting

    func testReportOrphansSkipsRejectedCallsAndNamesTheToolCall() {
        governance.requested(requestId: "r1", generationId: "g1", toolCallId: "c-rejected", tool: "shell", argumentsRaw: "{}")
        governance.rejected(requestId: "r1", generationId: "g1", toolCallId: "c-rejected", code: .policyDenied, message: "denied")
        governance.requested(requestId: "r2", generationId: "g2", toolCallId: "c-pending", tool: "shell", argumentsRaw: "{}")

        governance.reportOrphans(requestId: "finalize")

        XCTAssertFalse(recorder.contains("orphan(state=rejected)"),
                       "a rejected call is terminal by contract and must not be reported as an orphan")
        XCTAssertTrue(recorder.contains("anomaly=orphan(state=requested)"),
                      "a call that never reached a terminal state is an orphan")
        XCTAssertTrue(recorder.contains("tc=c-pending"),
                      "the orphan line must name the tool call it belongs to")
    }

    func testSecondRejectionIsAnIllegalTransitionWithoutASecondTerminalLine() {
        governance.requested(requestId: "r1", generationId: "g1", toolCallId: "c1", tool: "shell", argumentsRaw: "{}")
        governance.rejected(requestId: "r1", generationId: "g1", toolCallId: "c1", code: .policyDenied, message: "denied")
        governance.rejected(requestId: "r1", generationId: "g1", toolCallId: "c1", code: .policyDenied, message: "denied")

        XCTAssertEqual(recorderContainsCount("event=TOOL_REJECTED"), 1)
        XCTAssertTrue(recorder.contains("anomaly=illegal_transition from=rejected to=rejected"))
    }

    func testUnknownResultKeepsTheCallersGenerationIdInTheAnomalyLine() {
        governance.resultObserved(requestId: "rX", generationId: "gX", toolCallId: "nope", sizeBytes: nil)
        XCTAssertTrue(recorder.contains("gen=gX"))
    }

    /// RESULT and FAILED are terminal exactly like REJECTED: a later
    /// `validated` is an illegal transition and the recorded state is not
    /// overturned. `testTerminalStatesAreSticky` only covers the rejected edge.
    func testResultAndFailedTerminalStatesRefuseASecondValidated() {
        governance.requested(
            requestId: "r1", generationId: "g1", toolCallId: "c-result",
            tool: "shell", argumentsRaw: "{}")
        governance.validated(requestId: "r1", generationId: "g1", toolCallId: "c-result")
        governance.dispatched(requestId: "r1", generationId: "g1", toolCallId: "c-result")
        governance.resultObserved(
            requestId: "r1", generationId: "g1", toolCallId: "c-result", sizeBytes: nil)
        governance.validated(requestId: "r1", generationId: "g1", toolCallId: "c-result")

        XCTAssertTrue(recorder.contains("anomaly=illegal_transition from=result to=validated"))
        XCTAssertEqual(governance.state(of: "c-result"), .result)

        governance.requested(
            requestId: "r2", generationId: "g2", toolCallId: "c-failed",
            tool: "shell", argumentsRaw: "{}")
        governance.validated(requestId: "r2", generationId: "g2", toolCallId: "c-failed")
        governance.dispatched(requestId: "r2", generationId: "g2", toolCallId: "c-failed")
        governance.failed(
            requestId: "r2", generationId: "g2", toolCallId: "c-failed",
            code: .executionError, message: "boom")
        governance.validated(requestId: "r2", generationId: "g2", toolCallId: "c-failed")

        XCTAssertTrue(recorder.contains("anomaly=illegal_transition from=failed to=validated"))
        XCTAssertEqual(governance.state(of: "c-failed"), .failed)
    }

    /// The orphan line names the generation recorded at `requested()`, not the
    /// `requestId` the finalization scan runs under ("finalize"), so the line
    /// can be joined to its REQUESTED record on (generation_id, tool_call_id).
    func testOrphanLineKeepsTheCallsGenerationIdNotTheFinalizeRequest() {
        governance.requested(
            requestId: "r1", generationId: "g7", toolCallId: "c-orphan",
            tool: "shell", argumentsRaw: "{}")
        governance.reportOrphans(requestId: "finalize")

        XCTAssertTrue(recorder.contains("anomaly=orphan(state=requested)"))
        XCTAssertTrue(recorder.contains("gen=g7"), "the orphan line must carry the call-time generation")
        XCTAssertFalse(recorder.contains("gen=finalize"), "the scan request id is not the invocation's generation")
    }

}
