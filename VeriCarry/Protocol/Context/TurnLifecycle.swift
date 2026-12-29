import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// What one generation turn offers a wire adapter: the turn record, the host's
/// rendered message array, the body that goes upstream, the way bytes reach the
/// client, and the way the answer is settled.
///
/// An adapter that speaks a wire implements only the protocol — how the request is
/// formed and how the answer is read back. Admission, identity, IS preparation and
/// settlement belong to the host and are supplied here, so a second adapter (the
/// local chat translator) does not re-implement them.
struct TurnSink {
    let turn: HTTPServer.InformationTurn?
    /// The chat-form message array after the host's render: consumption contract,
    /// IS block, digest substitution and folded tool legs. A local adapter
    /// generates from this (it is what the engine must see); a cloud relay writes
    /// its text back onto the client's own request (see `CloudOutbound`).
    let rendered: [JSONValue]
    /// The request body for the upstream: the client's own request with that
    /// render written back onto its items, or the client's own body when the
    /// path has no cloud render.
    let outbound: [String: Any]
    /// Sends bytes to the client unchanged. `false` means the peer is gone; the
    /// adapter should stop but must keep settling what it already produced.
    let emit: (Data) -> Bool
    /// Writes the answer into the ledger. Call once, when the answer is final.
    let settle: (String, GenerationCompletion, Bool) -> Void
}

struct TurnOutcome {
    var success: Bool
    var reason: String?

    static let ok = TurnOutcome(success: true, reason: nil)
    static func failed(_ reason: String) -> TurnOutcome {
        TurnOutcome(success: false, reason: reason)
    }
}

extension HTTPServer {
    /// Runs the host half of one turn around `body`. The adapter never learns how
    /// admission, identity or settlement work; it only produces and reads bytes.
    func withTurn(
        json: [String: Any],
        headers: [String: String],
        parsed: ResponsesParsedRequest,
        endpoint: String,
        context: ConnectionContext,
        body: (TurnSink) async -> TurnOutcome
    ) async {
        await withHostTurn(
            json: json,
            headers: headers,
            modelID: parsed.config.requestedModelID ?? modelId,
            agentId: parsed.agentId,
            sessionId: parsed.sessionId,
            logicalBranchId: parsed.logicalBranchId,
            messages: parsed.canonicalMessages,
            currentInput: parsed.currentInputMessages,
            tools: parsed.tools,
            toolChoice: parsed.config.toolChoice,
            toolCont: Self.isToolCont(parsed),
            informationScope: responsesInfoScope(
                parsed: parsed, json: json, headers: headers),
            endpoint: endpoint,
            context: context,
            outbound: CloudOutbound.responses(json: json, parsed: parsed),
            reuse: { [self] reuse, _ in
                serveResponsesReuse(
                    reuse, parsed: parsed, json: json, context: context)
            },
            body: body)
    }

    /// The same host half, addressed by what the turn is rather than by which
    /// wire parsed it. A wire adapter supplies messages and tools; admission,
    /// identity, IS preparation and settlement stay here.
    func withHostTurn(
        json: [String: Any],
        headers: [String: String],
        modelID: String?,
        agentId: String?,
        sessionId: String?,
        logicalBranchId: String?,
        messages: [JSONValue],
        currentInput: [JSONValue],
        tools: [JSONValue]?,
        toolChoice: ToolChoiceSelection?,
        toolCont: Bool,
        informationScope: String?,
        endpoint: String,
        context: ConnectionContext,
        outbound: CloudOutbound? = nil,
        reuse: ((ReusableAnswer, InformationTurn) -> Bool)? = nil,
        body: (TurnSink) async -> TurnOutcome
    ) async {
        var pendingTurn: HTTPServer.InformationTurn?
        var outcome = TurnOutcome.failed("not_started")
        defer {
            terminalizePendingInfoTurn(pendingTurn, terminal: nil, context: context)
            context.markGenerationFinished()
            context.finishLifecycle(success: outcome.success, failureReason: outcome.reason)
        }

        guard let ticket = await acquireGenerationAdmission(
            for: context,
            endpoint: endpoint,
            modelID: modelID ?? modelId
        ) else {
            outcome = .failed("concurrency_rejected")
            return
        }
        defer { releaseGenerationAdmission(ticket, endpoint: endpoint) }

        guard context.markGenerationStarted() else {
            outcome = .failed("generation_not_started")
            return
        }
        context.setIdentity(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId,
            clientRequestId: resolveClientRequestId(from: json, headers: headers))
        await context.registerLifecycle()

        var prepared: (messages: [JSONValue], turn: HTTPServer.InformationTurn?)?
        do {
            // Same contract as every local generation path: a failed IS read
            // must not reject a turn that can still be generated. The relay
            // degrades to the client's own array and fills only the consumption
            // contract, so an unreadable IS means "this turn has no IS turn to
            // settle", not "this turn may not run". Without this wrapper a
            // demand refusal (invalidTransition /
            // retrievalSettlementUnavailable) would leave this path as the one
            // place where a 409 killed the whole turn.
            let input = outbound?.messages ?? messages
            let information = try Self.prepareInfoTurnDegrading(input) {
                try prepareInfoTurn(
                    json: json,
                    headers: headers,
                    agentId: agentId,
                    messages: input,
                    sessionID: informationScope,
                    queryOverride: Self.lastGenuineUserText(currentInput)
                        ?? Self.lastGenuineUserText(input),
                    clientIdentityID: context.clientIdentityID
                        ?? ESISDatabase.ownerNamespace,
                    toolChoice: toolChoice,
                    tools: tools,
                    toolCont: toolCont,
                    isTLS: context.transportSecurity.isTLS)
            }
            prepared = information
            pendingTurn = information.turn
        } catch {
            let failure = Self.clientFacingFailure(error)
            sendError(
                failure.message, status: failure.status,
                on: context.connection, context: context)
            // The bridge to NSError drops the associated values, so the failure line
            // would read "DatabaseError error 2" and name neither the statement nor
            // the result code. Keep the payload.
            outcome = .failed(
                "information_preparation_error: "
                    + ((error as? ESISDatabase.DatabaseError)?.diagnostic
                        ?? error.localizedDescription))
            return
        }

        let turn = pendingTurn
        // Zero-call answer reuse on the shared host half. The local chat and
        // Responses handlers check reuse themselves, but the Responses cloud
        // relay (through `withTurn`) and the whole Anthropic wire run only
        // through here — without this check a repeated question on a cloud
        // profile or on `/v1/messages` always reached the model.
        // `reusableAnswer(for:)` owns the gate (tool continuation, settled
        // answer, live settlement); the caller supplies only the bytes its wire
        // answers in, and no wire answers when it has no reuse renderer.
        if let turn, let reuse,
           let candidate = try? reusableAnswer(for: turn),
           recordReusedAnswer(candidate, turn: turn) {
            outcome = reuse(candidate, turn) ? .ok : .failed("reuse_send_failed")
            return
        }
        // The render reaches the upstream here: the client's own request with
        // the rendered message text written back onto its items. Local paths
        // pass no view and keep their own body.
        let rendered = prepared?.messages ?? messages
        let upstream = Self.cloudOutboundBody(
            outbound, rendered: rendered, clientBody: json,
            origin: ConsumptionContractAddress.origin(
                authority: headers["host"], isTLS: context.transportSecurity.isTLS))
        let sink = TurnSink(
            turn: turn,
            rendered: rendered,
            outbound: upstream,
            emit: { [context, self] data in
                guard !context.closed else { return false }
                // The transport's own raw writer, so this chunk cannot interleave
                // with the handler's queued writes.
                sendRaw(data, context: context, close: false)
                return true
            },
            settle: { [weak self] text, completion, hadTools in
                guard let self, let turn else { return }
                _ = try? self.settleResponsesInfoTurn(
                    turn,
                    assistantText: text,
                    settlementID: nil,
                    stateID: nil,
                    completion: completion,
                    producedToolCalls: hadTools,
                    wire: endpoint)
            })

        outcome = await body(sink)
    }
}
