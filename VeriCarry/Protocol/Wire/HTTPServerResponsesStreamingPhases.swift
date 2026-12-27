import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension HTTPServer {
    /// Mutable per-request control state for the streaming Responses path. The
    /// outer handler owns the defers; the phase helpers mutate these fields so
    /// terminalization, lifecycle finish and admission release keep their exact
    /// original order and see the latest values.
    final class ResponsesStreamTurnState {
        var pendingInformationTurn: InformationTurn?
        var chatTurnTerminal: ESISDatabase.ChatTurnTerminal?
        var isSuccess = false
        var failureReason: String?
        var modelCallAttempted = false
        var admissionTicket: GenerationAdmissionSlot?
        /// The SSE heartbeat takes its `response.in_progress` sequence number at
        /// send time. Once the terminal frame is numbered the heartbeat must stay
    /// silent, including a tick that already passed the silence check and is
    /// waiting in the serial send queue — the gate is what the tick's send
    /// block and the terminal frame both take.
    let gate = SSEStreamGate()
        var heartbeat: Task<Void, Never>?

        /// Stop the heartbeat before the terminal frame is enqueued: cancel the
    /// ticker, and close the gate so a tick already in flight cannot enqueue.
        func endHeartbeat() {
        gate.end()
            heartbeat?.cancel()
        }
    }

    struct ResponsesStreamPreparation {
        let hoistedContinuationMessages: [JSONValue]
        let hoistedInformation: (messages: [JSONValue], turn: InformationTurn?)?
        let hoistedReuse: ReusableAnswer?
    }

    /// Phase 1 of the streaming Responses path: admission, identity, lifecycle
    /// registration, continuation gate and (for non ES-anchored requests) IS
    /// context + budget preparation before the SSE head is written. Returns nil
    /// when the request already terminated (error sent or admission refused).
    func prepareResponsesStream(
        json: [String: Any],
        headers: [String: String],
        parsed: ResponsesParsedRequest,
        context: ConnectionContext,
        state: ResponsesStreamTurnState
    ) async -> ResponsesStreamPreparation? {
        guard let admissionTicket = await acquireGenerationAdmission(
            for: context,
            endpoint: "responses",
            modelID: parsed.config.requestedModelID ?? modelId
        ) else {
            state.failureReason = "concurrency_rejected"
            return nil
        }
        state.admissionTicket = admissionTicket

        guard context.markGenerationStarted() else {
            return nil
        }

        context.setIdentity(
            agentId: parsed.agentId,
            sessionId: parsed.sessionId,
            logicalBranchId: parsed.logicalBranchId,
            clientRequestId:
                resolveClientRequestId(
                    from: json,
                    headers: headers
                )
        )

        printExecutionIdentity(
            endpoint: "responses",
            context: context,
            stream: true
        )

        await context.registerLifecycle()

        guard let hoistedContinuationMessages = await streamingResponsesGate(
            parsed: parsed,
            context: context
        ) else {
            return nil
        }

        // Ordinary requests also prepare IS context and the budget verdict
        // before the SSE head, so no byte is emitted ahead of the verdict.
        // ES-anchored continuations keep their budget-gate-inactive policy;
        // only their admission is hoisted.
        var hoistedInformation: (messages: [JSONValue], turn: InformationTurn?)?
        var hoistedReuse: ReusableAnswer?
        if !parsed.esStateIDPresent {
            let information: (messages: [JSONValue], turn: InformationTurn?)
            do {
                information = try Self.prepareInfoTurnDegrading(
                    hoistedContinuationMessages
                ) {
                    try prepareInfoTurn(
                        json: json,
                        headers: headers,
                        agentId: parsed.agentId,
                        messages: hoistedContinuationMessages,
                        sessionID: responsesInfoScope(
                            parsed: parsed, json: json, headers: headers),
                        queryOverride: Self.lastGenuineUserText(parsed.currentInputMessages)
                            ?? Self.lastGenuineUserText(parsed.canonicalMessages),
                        clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace,
                        toolChoice: parsed.config.toolChoice, tools: parsed.tools,
                        toolCont: Self.isToolCont(parsed))
                }
            } catch {
                // Same reason as TurnLifecycle's failure line: the NSError bridge
                // keeps only the case index, so log the payload-bearing spelling.
                state.failureReason = "information_preparation_error: "
                    + ((error as? ESISDatabase.DatabaseError)?.diagnostic
                        ?? error.localizedDescription)
                let failure = Self.clientFacingFailure(error)
                sendError(
                    failure.message,
                    status: failure.status,
                    on: context.connection,
                    context: context
                )
                return nil
            }
            hoistedInformation = (information.messages, information.turn)
            state.pendingInformationTurn = information.turn
            // A settled answer never reaches the model, so it is never refused
            // Within the prefill budget, reuse wins over invoking the model.
            do {
                if !Self.isToolCont(parsed), let turn = information.turn {
                    hoistedReuse = try reusableAnswer(for: turn)
                }
            } catch {
                // Lookup failure means no reusable answer: generate this turn as usual.
                RuntimeTraceLogger.shared.trace(
                    "[IS_DEGRADED] reason=reuse_lookup detail=\(String(describing: error))"
                        + " action=generate")
            }
            let reuseWouldServe = hoistedReuse != nil
            if !reuseWouldServe {
                await observeRequestBudget(
                    messages: information.messages,
                    tools: parsed.tools,
                    config: parsed.config,
                    agentId: parsed.agentId,
                    sessionId: parsed.sessionId,
                    logicalBranchId: parsed.logicalBranchId,
                    headers: headers,
                    context: context
                )
            }
        } else {
            noteBudgetGateInactive(reason: "es_anchored_stream", context: context)
        }
        return ResponsesStreamPreparation(
            hoistedContinuationMessages: hoistedContinuationMessages,
            hoistedInformation: hoistedInformation,
            hoistedReuse: hoistedReuse)
    }

    /// Phase 2 of the streaming Responses path: queued transition, answer reuse,
    /// model execution, settlement and terminal event emission. Early returns
    /// only end this phase; the caller's defers still run in the original order.
    func executeResponsesStream(
        json: [String: Any],
        headers: [String: String],
        parsed: ResponsesParsedRequest,
        context: ConnectionContext,
        created: Int,
        streamState: ResponsesStreamState,
        toolCalls: Locked<[ParsedToolCall]>,
        preparation: ResponsesStreamPreparation,
        state: ResponsesStreamTurnState
    ) async {
        func closePendingTurn() {
            terminalizePendingInfoTurn(
                state.pendingInformationTurn, terminal: state.chatTurnTerminal, context: context)
        }

        var warmDigestJob: LiveDigestJob?
        do {
            try await context.transitionToQueued()

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            // Admission was completed before the SSE 200 head above.
            let continuationMessages = preparation.hoistedContinuationMessages

            // Streaming cannot hold a completed response back until settlement
            // is known: an explicit settle request on the stream path fails
            // closed BEFORE generation instead of producing unsettled output.
            if parsed.continuationSettle {
                state.endHeartbeat()
                sendTerminal(.settlementUnsupportedOnStream, context: context)
                return
            }

            // ES demand before generation (see the non-streaming path). The
            // ordinary path already prepared it above, before the SSE head.
            let information = try await resolveResponsesStreamInformation(
                json: json,
                headers: headers,
                parsed: parsed,
                context: context,
                continuationMessages: continuationMessages,
                preparation: preparation)
            state.pendingInformationTurn = information.turn
            let turnMessages = information.messages

            // Most Agents stream by default, so the zero-call reuse has to exist
            // on this wire too: the client receives the same event sequence a
            // generated turn produces, carrying the settled text and a `vericarry`
            // block that names the source settlement (see the non-streaming path
            // for the gate's contract).
            if try serveResponsesStreamReuse(
                json: json,
                parsed: parsed,
                context: context,
                created: created,
                streamState: streamState,
                information: information,
                preparation: preparation,
                state: state
            ) {
                state.isSuccess = true
                return
            }

            // A verified continuation executes under its child ES identity.
            let executionBranchID = await continuationExecutionBranch(
                parsed: parsed,
                context: context
            )

            state.modelCallAttempted = true
            let result = try await generateResponsesStream(
                parsed: parsed,
                context: context,
                turnMessages: turnMessages,
                streamState: streamState,
                toolCalls: toolCalls,
                executionBranchID: executionBranchID)

            warmDigestJob = try await finishResponsesStreamSuccess(
                json: json,
                headers: headers,
                parsed: parsed,
                context: context,
                created: created,
                streamState: streamState,
                information: information,
                result: result,
                toolCalls: toolCalls,
                state: state)

            // response.completed is enqueued before warm work; the network send
            // queue remains independent while the digest lane runs.
            if let job = warmDigestJob {
                await produceWarmDigest(job)
            }

        } catch is CancellationError {
            // Cancellation contract:
            // client disconnected (closed) → stay silent; client still connected →
            // must deliver a terminal event and close the stream,
            // otherwise the client waits forever for this response.
            state.endHeartbeat()
            state.chatTurnTerminal = Self.chatTurnTerminalOnCancel(context)
            let terminal = context.cancellationFailureReason()
            state.failureReason = terminal
            finishResponsesStreamFailure(
                context: context,
                responseId: parsed.responseId,
                streamState: streamState,
                terminal: terminal,
                evidence: [:],
                modelCallAttempted: state.modelCallAttempted,
                message: "Generation cancelled",
                errorType: "cancelled",
                closePendingTurn: closePendingTurn)
        } catch NativeMLXValidationError.contextDemandExceeded(let demand, let budget) {
            // CONTEXT SAFETY: SSE headers are sent; end with a recognizable error type
            // so clients (Codex etc.) compress context and retry, not wait forever.
            state.endHeartbeat()
            state.failureReason = "context_demand_exceeded: \(demand)>\(budget)"
            finishResponsesStreamFailure(
                context: context,
                responseId: parsed.responseId,
                streamState: streamState,
                terminal: "context_demand_exceeded",
                evidence: [
                    "demand_tokens": String(demand),
                    "budget_tokens": String(budget)
                ],
                modelCallAttempted: state.modelCallAttempted,
                message: "context_length_exceeded: prompt content \(demand) tokens exceeds context budget \(budget); compact the conversation and retry",
                errorType: "context_length_exceeded",
                closePendingTurn: closePendingTurn)
        } catch let error as RuntError where error.toolChoiceFailureCode != nil {
            state.endHeartbeat()
            let code = error.toolChoiceFailureCode ?? "tool_choice_not_satisfied"
            state.failureReason = "\(code): \(error.localizedDescription)"
            finishResponsesStreamFailure(
                context: context,
                responseId: parsed.responseId,
                streamState: streamState,
                terminal: code,
                evidence: [:],
                modelCallAttempted: state.modelCallAttempted,
                message: error.localizedDescription,
                errorType: code,
                closePendingTurn: closePendingTurn)
        } catch {
            state.endHeartbeat()
            state.failureReason = "model_execution_error: \(error.localizedDescription)"
            let failure = Self.clientFacingFailure(error)
            finishResponsesStreamFailure(
                context: context,
                responseId: parsed.responseId,
                streamState: streamState,
                terminal: "model_execution_error",
                evidence: [:],
                modelCallAttempted: state.modelCallAttempted,
                message: failure.message,
                errorType: failure.type,
                closePendingTurn: closePendingTurn)
        }
    }


    /// Phase 2a: ES demand / information turn lookup before generation. Reuses
    /// the preparation hoisted before the SSE head when present, otherwise
    /// prepares (and degrades on failure) exactly as the inline block did.
    private func resolveResponsesStreamInformation(
        json: [String: Any],
        headers: [String: String],
        parsed: ResponsesParsedRequest,
        context: ConnectionContext,
        continuationMessages: [JSONValue],
        preparation: ResponsesStreamPreparation
    ) async throws -> (messages: [JSONValue], turn: InformationTurn?) {
        if let hoistedInformation = preparation.hoistedInformation {
            return hoistedInformation
        }
        return try await Self.prepareInfoTurnDegrading(continuationMessages) {
            try prepareInfoTurn(
                json: json,
                headers: headers,
                agentId: parsed.agentId,
                messages: continuationMessages,
                sessionID: responsesInfoScope(
                    parsed: parsed, json: json, headers: headers),
                queryOverride: Self.lastGenuineUserText(parsed.currentInputMessages)
                    ?? Self.lastGenuineUserText(parsed.canonicalMessages),
                clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace,
                toolChoice: parsed.config.toolChoice, tools: parsed.tools,
                toolCont: Self.isToolCont(parsed))
        }
    }

    /// Phase 2b: zero-call answer reuse on the streaming wire. Returns true when
    /// the settled answer was recorded and its event sequence enqueued with
    /// `close: true`; the caller then marks success and stops.
    private func serveResponsesStreamReuse(
        json: [String: Any],
        parsed: ResponsesParsedRequest,
        context: ConnectionContext,
        created: Int,
        streamState: ResponsesStreamState,
        information: (messages: [JSONValue], turn: InformationTurn?),
        preparation: ResponsesStreamPreparation,
        state: ResponsesStreamTurnState
    ) throws -> Bool {
        let reuseCandidate: ReusableAnswer?
        if preparation.hoistedInformation != nil {
            reuseCandidate = preparation.hoistedReuse
        } else if !Self.isToolCont(parsed), let turn = information.turn {
            reuseCandidate = try reusableAnswer(for: turn)
        } else {
            reuseCandidate = nil
        }
        guard let turn = information.turn,
              let reuse = reuseCandidate,
              recordReusedAnswer(reuse, turn: turn) else {
            return false
        }
        var events = streamState.appendAssistantText(reuse.text)
        events.append(contentsOf: streamState.closeAssistantMessage())
        let output = streamState.snapshotOutputItems()
        var response = makeResponseObject(
            responseId: parsed.responseId,
            created: created,
            json: json,
            output: output,
            usage: nil,
            completion: .complete)
        response["vericarry"] = answerReuseBlock(reuse)
        addContAdmitMetadata(to: &response, context: context)
        storeReusedResponsesAnswer(
            reuse, parsed: parsed, json: json,
            output: output, response: response)
        events.append([
            "type": "response.completed",
            "sequence_number": streamState.nextSequence(),
            "response": response
        ])
        state.endHeartbeat()
        enqueueResponsesEvents(
            context: context,
            events: events,
            close: true
        )
        return true
    }

    /// Phase 2c: the model execution leg. Stream chunks and tool calls still
    /// accumulate after the peer closes; only outbound events stay blocked.
    private func generateResponsesStream(
        parsed: ResponsesParsedRequest,
        context: ConnectionContext,
        turnMessages: [JSONValue],
        streamState: ResponsesStreamState,
        toolCalls: Locked<[ParsedToolCall]>,
        executionBranchID: String
    ) async throws -> GenerationResult {
        try await generateHandler(
            context.requestId,
            parsed.agentId,
            parsed.sessionId,
            executionBranchID,
            turnMessages,
            parsed.tools,
            parsed.config,

            { [weak self, weak context] text in
                if let self, let context {
                    self.stopDetachedOrphanIfBusy(context)
                }

                guard
                    let self,
                    let context,
                    !text.isEmpty
                else {
                    return
                }

                // Accumulate the full answer for settlement even after the
                // peer closed; only the outbound events stay blocked.
                let events =
                    streamState
                        .appendAssistantText(text)

                guard !context.closed else { return }

                self.enqueueResponsesEvents(
                    context: context,
                    events: events,
                    close: false
                )
            },
            { [weak self, weak context] call in
                guard let self, let context else {
                    return
                }

                toolCalls.mutate {
                    $0.append(call)
                }

                let events =
                    streamState
                        .appendToolCall(call)

                guard !context.closed else { return }

                self.enqueueResponsesEvents(
                    context: context,
                    events: events,
                    close: false
                )
            },

            { _ in }
        )
    }

    /// Phase 2d: settlement claim, history append, response persistence and the
    /// completed/incomplete terminal event. Returns the warm digest job that the
    /// caller runs after the terminal event is enqueued; nil when the turn was
    /// cancelled or the settlement claim was refused.
    private func finishResponsesStreamSuccess(
        json: [String: Any],
        headers: [String: String],
        parsed: ResponsesParsedRequest,
        context: ConnectionContext,
        created: Int,
        streamState: ResponsesStreamState,
        information: (messages: [JSONValue], turn: InformationTurn?),
        result: GenerationResult,
        toolCalls: Locked<[ParsedToolCall]>,
        state: ResponsesStreamTurnState
    ) async throws -> LiveDigestJob? {
        guard !Task.isCancelled,
              context.claimTurnSettle() else {
            let refusal = Task.isCancelled
                ? "task_cancelled" : context.settlementClaimRefusal()
            let scope = RuntimeTraceLogger.short(information.turn?.sessionID ?? "-")
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_ABORT] wire=responses reason=\(refusal) "
                    + "turn=\(information.turn != nil) session=\(scope)")
            return nil
        }

        // Close the message (output_item.done + content filled) before snapshot —
        // else response.completed output carries stale in_progress/content=[] state.
        var completionEvents =
            streamState.closeAssistantMessage()

        let finalOutput =
            streamState.snapshotOutputItems()

        let finalContent =
            extractAssistantText(from: finalOutput)

        var warmDigestJob: LiveDigestJob?
        if let turn = information.turn {
            warmDigestJob = try settleResponsesInfoTurn(
                turn,
                assistantText: finalContent,
                settlementID: nil,
                stateID: nil,
                completion: result.completion,
                producedToolCalls: !toolCalls.value.isEmpty)
        } else {
            let scope = RuntimeTraceLogger.short(
                responsesInfoScope(parsed: parsed, json: json, headers: headers))
            RuntimeTraceLogger.shared.trace(
                "[SETTLE_ABORT] wire=responses reason=no_information_turn "
                    + "content=\(finalContent.count)B session=\(scope)")
        }

        let finalCalls =
            toolCalls.value

        let currentHistory =
            appendResponsesOutput(
                historyMessages:
                    parsed.currentHistoryMessages,
                content: finalContent,
                calls: finalCalls
            )

        let finalHistory =
            appendParentHistory(
                parent: parsed.parent,
                currentHistory: currentHistory
            )

        var completedResponse = makeResponseObject(
            responseId: parsed.responseId,
            created: created,
            json: json,
            output: finalOutput,
            usage: result.usage,
            completion: result.completion
        )
        addContAdmitMetadata(to: &completedResponse, context: context)

        if shouldStoreResponse(json) {
            storeResponse(
                responseId: parsed.responseId,
                agentId: parsed.agentId,
                sessionId: parsed.sessionId,
                logicalBranchId: parsed.logicalBranchId,
                preambleMessages:
                    parsed.preambleMessages,
                historyMessages:
                    finalHistory,
                output: finalOutput,
                response: completedResponse
            )
        }

        // Lifecycle success is a post-persistence fact. A failed ES/IS or
        // chat commit must continue through the failure path.
        state.isSuccess = true

        // An unfinished turn ends the event chain with the incomplete
        // terminal, so a stream client cannot read it as a finished answer.
        completionEvents.append([
            "type": result.completion == .complete
                ? "response.completed" : "response.incomplete",
            "sequence_number":
                streamState.nextSequence(),
            "response": completedResponse
        ])

        state.endHeartbeat()
        enqueueResponsesEvents(
            context: context,
            events: completionEvents,
            close: true
        )

        return warmDigestJob
    }
    /// Phase 3 of the streaming Responses path: one shared failure tail for the
    /// audit record, pending-turn close and `response.failed` terminal event.
    /// Callers keep their own terminal classification, evidence and error text.
    func finishResponsesStreamFailure(
        context: ConnectionContext,
        responseId: String,
        streamState: ResponsesStreamState,
        terminal: String,
        evidence: [String: String],
        modelCallAttempted: Bool,
        message: String,
        errorType: String,
        closePendingTurn: () -> Void
    ) {
        _ = HTTPServer.recordHTTPFailureAudit(
            executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
            requestID: context.requestId,
            wire: "responses.stream",
            terminal: terminal,
            modelCalls: modelCallAttempted ? 1 : 0,
            settlementsWritten: 0,
            evidence: evidence)
        guard !context.closed else {
            return
        }

        closePendingTurn()
        let failedResponse: [String: Any] = [
            "id": responseId,
            "object": "response",
            "status": "failed",
            "error": [
                "message": message,
                "type": errorType
            ]
        ]

        let event: [String: Any] = [
            "type": "response.failed",
            "sequence_number": streamState.nextSequence(),
            "response": failedResponse
        ]

        enqueueResponsesEvents(
            context: context,
            events: [event],
            close: true
        )
    }
}
