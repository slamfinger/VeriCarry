import Foundation

/// P1-3 Tool Governance Contract v1
/// Governed by docs/decisions/TOOL_GOVERNANCE_CONTRACT.md (frozen).
///
/// Runtime tool governance: the backend only reports that the model emitted a tool call;
/// allow/validate/reject/dispatch/result/failure decisions and records live here,
/// decoupled from any specific backend.
///
/// Layer boundary: backend observation ≠ runtime governance fact ≠ tool execution fact.
///
/// Emission policy: the happy path emits one TOOL_RESULT summary line;
/// (durMs=REQUESTED→RESULT observed wall time); REQUESTED/VALIDATED/DISPATCHED
/// intermediate lines fold; REJECTED/FAILED/anomaly always expand.

nonisolated public enum ToolGovernanceEvent: String, Sendable {
    case requested = "TOOL_REQUESTED"
    case validated = "TOOL_VALIDATED"
    case rejected = "TOOL_REJECTED"
    case dispatched = "TOOL_DISPATCHED"
    case result = "TOOL_RESULT"
    case failed = "TOOL_FAILED"
}

nonisolated public enum ToolGovernanceState: String, Sendable {
    case requested
    case validated
    case dispatched
    case rejected   // terminal: governance rejection
    case result     // terminal: succeeded
    case failed     // terminal: execution failed
}

nonisolated public enum ToolGovernanceCode: String, Sendable {
    // REJECTED (governance phase)
    case invalidArguments = "invalid_arguments"
    case capabilityNotAllowed = "capability_not_allowed"
    case policyDenied = "policy_denied"
    case runtimeBusy = "runtime_busy"
    // FAILED (execution phase)
    case executionError = "execution_error"
    // cross-phase; events are attributed by lifecycle position
    case cancelled
    case timeout
}

/// Lifecycle record of a single tool call.
nonisolated public struct ToolInvocation: Sendable {
    public let generationId: String
    public let tool: String
    public var state: ToolGovernanceState
    public var argumentsRaw: String?
    /// Tool runs outside VeriCarry (e.g. a Codex client) → observed result;
    /// a runtime-internal executor would give executed; none exists, so observed.
    public var resultObserved: Bool
    /// The REQUESTED instant: REQUESTED/VALIDATED intermediate lines fold into
    /// the TOOL_RESULT summary (durMs), the only timing anchor for duration.
    public var requestedAt: Date

    public init(
        generationId: String,
        tool: String,
        state: ToolGovernanceState,
        argumentsRaw: String?,
        resultObserved: Bool = false,
        requestedAt: Date = Date()
    ) {
        self.generationId = generationId
        self.tool = tool
        self.state = state
        self.argumentsRaw = argumentsRaw
        self.resultObserved = resultObserved
        self.requestedAt = requestedAt
    }
}

/// Runtime tool governance state machine.
/// Illegal transitions are never faked into another terminal state: they are
/// recorded as an anomaly with the state left unchanged, keeping diagnosis.
nonisolated public final class ToolGovernance: @unchecked Sendable {
    private let lock = NSLock()
    private var invocations: [String: ToolInvocation] = [:]
    private let emit: (String) -> Void
    private let retentionInterval: TimeInterval
    private let maxRetainedInvocations: Int

    public init(
        emit: @escaping (String) -> Void,
        retentionInterval: TimeInterval = 24 * 60 * 60,
        maxRetainedInvocations: Int = 4_096
    ) {
        precondition(retentionInterval > 0, "retentionInterval must be positive")
        precondition(maxRetainedInvocations > 0, "maxRetainedInvocations must be positive")
        self.emit = emit
        self.retentionInterval = retentionInterval
        self.maxRetainedInvocations = maxRetainedInvocations
    }

    /// Remove expired observations and enforce a hard memory bound. Terminal
    /// entries are evicted before pending calls, which remain available for a
    /// late client function_call_output until their retention window expires.
    /// Only when terminal evictions cannot bring the store back under
    /// `maxRetainedInvocations` does the last-chance pass evict oldest-first
    /// without state preference — the hard cap is a memory bound, and a pending
    /// call may be sacrificed to keep it.
    @discardableResult
    public func pruneExpired(now: Date = Date()) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return pruneExpiredLocked(now: now)
    }

    var retainedInvocationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        _ = pruneExpiredLocked(now: Date())
        return invocations.count
    }

    private func pruneExpiredLocked(now: Date) -> Int {
        let cutoff = now.addingTimeInterval(-retentionInterval)
        let expiredKeys = invocations.compactMap { key, invocation in
            invocation.requestedAt < cutoff ? key : nil
        }
        for key in expiredKeys {
            invocations.removeValue(forKey: key)
        }

        var removed = expiredKeys.count
        let overflow = max(0, invocations.count - maxRetainedInvocations)
        if overflow > 0 {
            let terminalKeys = invocations
                .filter { _, invocation in
                    isTerminal(invocation.state)
                }
                .sorted { ($0.value.requestedAt, $0.key) < ($1.value.requestedAt, $1.key) }
                .prefix(overflow)
                .map { $0.key }
            for key in terminalKeys {
                invocations.removeValue(forKey: key)
            }
            removed += terminalKeys.count
        }

        let remainingOverflow = max(0, invocations.count - maxRetainedInvocations)
        if remainingOverflow > 0 {
            let oldestKeys = invocations
                .sorted { ($0.value.requestedAt, $0.key) < ($1.value.requestedAt, $1.key) }
                .prefix(remainingOverflow)
                .map { $0.key }
            for key in oldestKeys {
                invocations.removeValue(forKey: key)
            }
            removed += oldestKeys.count
        }
        return removed
    }

    private func isTerminal(_ state: ToolGovernanceState) -> Bool {
        state == .result || state == .failed || state == .rejected
    }

    // MARK: - ① REQUESTED (backend observation → Runtime invocation)

    public func requested(
        requestId: String,
        generationId: String,
        toolCallId: String,
        tool: String,
        argumentsRaw: String?
    ) {
        lock.lock()
        _ = pruneExpiredLocked(now: Date())
        if invocations[toolCallId] != nil {
            lock.unlock()
            emitLine(
                event: ToolGovernanceEvent.requested,
                requestId: requestId, generationId: generationId,
                toolCallId: toolCallId, tool: tool,
                state: nil, code: nil,
                anomaly: "dup_tc"
            )
            return
        }
        invocations[toolCallId] = ToolInvocation(
            generationId: generationId,
            tool: tool,
            state: .requested,
            argumentsRaw: argumentsRaw
        )
        _ = pruneExpiredLocked(now: Date())
        lock.unlock()
        // A fresh REQUESTED emits no line of its own: the state machine fixes
        // the transition sequence, so the terminal summary replays it losslessly
        // (durMs carries timing); a repeated REQUESTED (dup_tc) still expands.
    }

    // MARK: - ② VALIDATED / REJECTED / DISPATCHED

    public func validated(requestId: String, generationId: String, toolCallId: String) {
        transition(
            requestId: requestId, generationId: generationId, toolCallId: toolCallId,
            to: .validated, event: .validated, code: nil, message: nil
        )
    }

    public func rejected(
        requestId: String,
        generationId: String,
        toolCallId: String,
        code: ToolGovernanceCode,
        message: String
    ) {
        transition(
            requestId: requestId, generationId: generationId, toolCallId: toolCallId,
            to: .rejected, event: .rejected, code: code, message: message
        )
    }

    /// Reserved for an internal tool executor; VeriCarry has none, so this never
    /// occurs. An internal executor, when present, is invoked after handoff.
    public func dispatched(requestId: String, generationId: String, toolCallId: String) {
        transition(
            requestId: requestId, generationId: generationId, toolCallId: toolCallId,
            to: .dispatched, event: .dispatched, code: nil, message: nil
        )
    }

    // MARK: - ③ RESULT / FAILED (terminal states)

    /// External execution observation: the client returns the tool result (function_call_output).
    ///
    /// `silenceNonAwaitingObservations` is for a stateless backend (GGUF) that
    /// replays its whole history every turn and cannot tell a fresh result from
    /// an old one: an id the governance does not hold, or one that is not in
    /// `validated`/`dispatched`, is ignored without the `unknown_tc` /
    /// `unexpected_state` anomaly lines. The check and the transition run under
    /// the same lock.
    public func resultObserved(
        requestId: String,
        generationId: String,
        toolCallId: String,
        sizeBytes: Int?,
        silenceNonAwaitingObservations: Bool = false
    ) {
        lock.lock()
        _ = pruneExpiredLocked(now: Date())
        guard var invocation = invocations[toolCallId] else {
            lock.unlock()
            if silenceNonAwaitingObservations { return }
            emitLine(
                event: .result,
                requestId: requestId, generationId: generationId,
                toolCallId: toolCallId, tool: "-",
                state: nil, code: nil,
                anomaly: "unknown_tc"
            )
            return
        }
        // P1-3 idempotency (contract invariant 6): the accumulated conversation resends the historical function_call_output,
        // and repeated observation of the same invocation is a no-op, without generating anomaly noise.
        if invocation.state == .result {
            lock.unlock()
            return
        }
        guard invocation.state == .validated || invocation.state == .dispatched else {
            lock.unlock()
            if silenceNonAwaitingObservations { return }
            emitLine(
                event: .result,
                requestId: requestId,
                generationId: invocation.generationId,
                toolCallId: toolCallId, tool: invocation.tool,
                state: invocation.state, code: nil,
                anomaly: "unexpected_state"
            )
            return
        }
        invocation.state = .result
        invocation.resultObserved = true
        invocations[toolCallId] = invocation
        lock.unlock()
        // The only timing anchor on the normal path: durMs is the wall time from
        // REQUESTED to observed RESULT, covering external execution and client return.
        emitLine(
            event: .result,
            requestId: requestId,
            generationId: invocation.generationId,
            toolCallId: toolCallId, tool: invocation.tool,
            state: .result, code: nil,
            anomaly: nil,
            durMs: max(0, Int(Date().timeIntervalSince(invocation.requestedAt) * 1000))
        )
    }

    /// Runtime internal executor failure; reserved, as no internal executor exists.
    /// Execution-phase failure (DISPATCHED → FAILED); governance rejection → rejected().
    public func failed(
        requestId: String,
        generationId: String,
        toolCallId: String,
        code: ToolGovernanceCode,
        message: String
    ) {
        transition(
            requestId: requestId, generationId: generationId, toolCallId: toolCallId,
            to: .failed, event: .failed, code: code, message: message
        )
    }

    // MARK: - Anomalies (orphan / unknown / duplicate)

    /// Finalization scan: an invocation without a terminal state is recorded as an
    /// orphan anomaly, never as FAILED — "no terminal state" is not "tool failure".
    public func reportOrphans(requestId: String) {
        lock.lock()
        _ = pruneExpiredLocked(now: Date())
        let orphans: [(toolCallId: String, invocation: ToolInvocation)] = invocations
            .filter { _, invocation in !isTerminal(invocation.state) }
            .map { ($0.key, $0.value) }
            .sorted { ($0.1.requestedAt, $0.0) < ($1.1.requestedAt, $1.0) }
        lock.unlock()
        // A rejected call is terminal by contract (rule 1: REJECTED / RESULT /
        // FAILED are the three terminal states), so only a call that never
        // reached any of them is an orphan. `tc` names the call so the anomaly
        // line can be joined to its REQUESTED record.
        for orphan in orphans {
            emitLine(
                event: nil,
                requestId: requestId, generationId: orphan.invocation.generationId,
                toolCallId: orphan.toolCallId, tool: orphan.invocation.tool,
                state: orphan.invocation.state, code: nil,
                anomaly: "orphan(state=\(orphan.invocation.state.rawValue))"
            )
        }
    }

    public func anomaly(requestId: String, message: String) {
        emitLine(
            event: nil,
            requestId: requestId, generationId: requestId,
            toolCallId: "-", tool: "-",
            state: nil, code: nil,
            anomaly: message
        )
    }

    // MARK: - Internal

    /// Compact id for human scanning: this line's own prefix is stripped here, and
    /// width is left to `RuntimeTraceLogger.short` so ids line up with [LC] /
    /// [PROTOCOL] rows; the full id appears on the associated request.
    private nonisolated static func short(_ id: String) -> String {
        if id.isEmpty { return "-" }
        var value = id
        for prefix in ["call_", "rtc-rejected-"] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
        }
        return RuntimeTraceLogger.short(value)
    }

    private func transition(
        requestId: String,
        generationId: String,
        toolCallId: String,
        to target: ToolGovernanceState,
        event: ToolGovernanceEvent,
        code: ToolGovernanceCode?,
        message: String?
    ) {
        lock.lock()
        _ = pruneExpiredLocked(now: Date())
        guard var invocation = invocations[toolCallId] else {
            lock.unlock()
            emitLine(
                event: event,
                requestId: requestId, generationId: generationId,
                toolCallId: toolCallId, tool: "-",
                state: nil, code: code,
                anomaly: "unknown_tc"
            )
            return
        }
        guard isLegalTransition(from: invocation.state, to: target) else {
            lock.unlock()
            emitLine(
                event: nil,
                requestId: requestId, generationId: generationId,
                toolCallId: toolCallId, tool: invocation.tool,
                state: invocation.state, code: code,
                anomaly: "illegal_transition from=\(invocation.state.rawValue) to=\(target.rawValue)"
            )
            return
        }
        invocation.state = target
        invocations[toolCallId] = invocation
        lock.unlock()
        // Noise reduction: validated and dispatched are ordinary intermediate
        // transitions, folded and never emitted; rejected/failed and anomalies expand.
        emitLine(
            event: event,
            requestId: requestId, generationId: generationId,
            toolCallId: toolCallId, tool: invocation.tool,
            state: target, code: code,
            anomaly: nil,
            quiet: target == .validated || target == .dispatched
        )
    }

    private func emitLine(
        event: ToolGovernanceEvent?,
        requestId: String,
        generationId: String,
        toolCallId: String,
        tool: String,
        state: ToolGovernanceState?,
        code: ToolGovernanceCode?,
        anomaly: String?,
        durMs: Int? = nil,
        quiet: Bool = false
    ) {
        guard !quiet else { return }
        let toolShort = tool.count > 32 ? String(tool.prefix(32)) + "…" : tool
        var line = "[TOOL]"
        if let event { line += " event=\(event.rawValue)" }
        line += " r=\(Self.short(requestId)) gen=\(Self.short(generationId))"
        line += " tc=\(Self.short(toolCallId)) tool=\(toolShort)"
        if let state { line += " state=\(state.rawValue)" }
        if let code { line += " code=\(code.rawValue)" }
        if let durMs { line += " durMs=\(durMs)" }
        if let anomaly { line += " anomaly=\(anomaly)" }
        emit(line)
    }

    /// State introspection: since intermediate transitions are folded, their facts are
    /// verified by state query instead of trace lines (contract tests, diagnostics).
    public func state(of toolCallId: String) -> ToolGovernanceState? {
        lock.lock()
        defer { lock.unlock() }
        _ = pruneExpiredLocked(now: Date())
        return invocations[toolCallId]?.state
    }

    private func isLegalTransition(
        from: ToolGovernanceState,
        to targetState: ToolGovernanceState
    ) -> Bool {
        switch (from, targetState) {
        case (.requested, .validated),
             (.validated, .dispatched),
             (.validated, .rejected),
             (.requested, .rejected),      // cancelled before dispatch (rule 4)
             (.dispatched, .result),
             (.dispatched, .failed):
            return true
        default:
            return false
        }
    }
}
