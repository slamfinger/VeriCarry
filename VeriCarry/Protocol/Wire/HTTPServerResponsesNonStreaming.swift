import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// VeriCarry local / LAN-shared OpenAI-compatible HTTP server
///
/// Design boundaries:
/// - Owns HTTP/TCP, OpenAI JSON, SSE, conn lifecycle, Responses state, cancellation.
/// - Does not own the generation queue / KV cache / prefix cache / tool execution.
/// - NativeMLX.generate(...) is the only inference entry point.
/// - NativeMLX.SessionGenerationGate enforces concurrency consistency in one Session.
///
/// Session / KV layering principles:
///
/// 1. HTTPServer only determines which logical Session a request belongs to.
/// 2. HTTPServer does not infer Session from messages.
/// 3. HTTPServer never compresses SessionId across requests to reuse KV.
/// 4. NativeMLX / KV Runtime decides physical KV reuse from the real token prefix,
///    tool fingerprint, runtime lineage, and other conditions.
///
/// OpenAI Chat / Completions:
///
///     explicit session
///             ↓
///     preserve client identity
///             ↓
///     no explicit session
///             ↓
///     request-scoped session
///
/// Forbidden:
///
///     messages
///        ↓
///     deriveStableSessionId()
///        ↓
///     forced Session merging
///
/// Responses:
///
/// previous_response_id
///         ↓
/// StoredResponse
///         ↓
/// parent.agentId / parent.sessionId / parent.logicalBranchId
///         ↓
/// canonicalMessages
///         ↓
/// NativeMLX.generate(...)
///         ↓
/// StoredResponse(newResponseId)
///
/// StoredResponse stores only protocol-level logical history, never Physical KV.
/// NativeMLX decides physical KV reuse from the real token prefix,
/// tool fingerprint, and runtime lineage.
extension HTTPServer {

    // MARK: - Responses / Non-Streaming

    func handleResponsesNonStreaming(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext
    ) async {
        if let refusal = await resolveRequestedModelRefusal(json) {
            sendError(
                refusal.message, status: refusal.status,
                on: context.connection, context: context)
            return
        }
        guard
            let parsed = parseResponsesParams(
                json,
                headers: headers
            )
        else {
            sendError(
                Self.responsesPayloadError(
                    in: json,
                    requestedModelID: requestedModelID(from: json),
                    primaryModelID: modelId),
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }

        // A same-wire upstream answers the whole body itself; the client's own
        // request goes up with the host's render written back onto its `input`
        // items (see `CloudOutbound`), and the provider's own body comes back
        // byte for byte.
        if let route = passthroughProfileProvider?(
            parsed.config.requestedModelID ?? modelId) {
            guard route.profile.wire == .responses else {
                let endpoint: String =
                    route.profile.wire == .anthropic
                    ? "/v1/messages" : "/v1/chat/completions"
                sendError(
                    "Model \"\(parsed.config.requestedModelID ?? modelId)\" is "
                        + "served by an \(route.profile.wire.rawValue) upstream; "
                        + "use \(endpoint)",
                    status: 400,
                    on: context.connection,
                    context: context)
                return
            }
            await withTurn(
                json: json, headers: headers, parsed: parsed,
                endpoint: "responses", context: context
            ) { sink in
                await forwardWholeBody(
                    route: route,
                    summarize: ResponsesPassthrough.summarizeResponsesBody,
                    style: .responses, context: context, sink: sink)
            }
            return
        }

        var pendingInformationTurn: InformationTurn?
        var chatTurnTerminal: ESISDatabase.ChatTurnTerminal?
        defer {
            terminalizePendingInfoTurn(
                pendingInformationTurn, terminal: chatTurnTerminal, context: context)
        }
        var isSuccess = false
        var failureReason: String?
        defer {
            context.markGenerationFinished()
            context.finishLifecycle(
                success: isSuccess,
                failureReason: failureReason
            )
        }

        guard let admissionTicket = await acquireGenerationAdmission(
            for: context,
            endpoint: "responses",
            modelID: parsed.config.requestedModelID ?? modelId
        ) else {
            failureReason = "concurrency_rejected"
            return
        }
        defer {
            releaseGenerationAdmission(
                admissionTicket,
                endpoint: "responses")
        }

        guard context.markGenerationStarted() else {
            return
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
            stream: false
        )

        await context.registerLifecycle()

        // Keepalive for long silent non-streaming windows; all three non-streaming
        // handlers share it (mechanism and measurements in startNonStreamingKeepalive).
        let keepalive = startNonStreamingKeepalive(
            context: context
        )
        defer { keepalive.settle() }

        let created =
            Int(Date().timeIntervalSince1970)

        let fullContent =
            Locked("")

        let toolCalls =
            Locked<[ParsedToolCall]>([])

        var warmDigestJob: LiveDigestJob?
        var modelCallAttempted = false
        do {
            try await context.transitionToQueued()

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            let continuationMessages = parsed.canonicalMessages

            // ES demand before generation: the demand is resolved against the
            // settled IS (physical index + stored chat) and the verified
            // context fragment is prepended; the SAME turn object later
            // settles the produced result and advances that demand.
            let information = try Self.prepareInfoTurnDegrading(continuationMessages) {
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
            pendingInformationTurn = information.turn
            let turnMessages = information.messages

            // "Reuse if possible, don't call the model": an exact repeat of an answered
            // question in this scope is served from the settled result.
            if !Self.isToolCont(parsed),
                let turn = information.turn, let reuse = try reusableAnswer(for: turn),
                recordReusedAnswer(reuse, turn: turn) {
                let output = buildResponsesOutput(content: reuse.text, calls: [])
                var response = makeResponseObject(
                    responseId: parsed.responseId,
                    created: created,
                    json: json,
                    output: output,
                    usage: nil,
                    completion: .complete)
                response["vericarry"] = answerReuseBlock(reuse)
                storeReusedResponsesAnswer(
                    reuse, parsed: parsed, json: json,
                    output: output, response: response)
                sendJSON(
                    response, status: 200, on: context.connection, context: context)
                isSuccess = true
                return
            }

            // Budget reading after IS injection, before any model work. The
            // reading only annotates and never refuses, so no turn is blocked
            // on budget alone.
            await observeRequestBudget(
                messages: turnMessages,
                tools: parsed.tools,
                config: parsed.config,
                agentId: parsed.agentId,
                sessionId: parsed.sessionId,
                logicalBranchId: parsed.logicalBranchId,
                headers: headers,
                context: context
            )

            let executionBranchID = parsed.logicalBranchId

            modelCallAttempted = true
            let result = try await generateHandler(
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

                    fullContent.mutate {
                        $0.append(text)
                    }
                },

                { call in
                    toolCalls.mutate {
                        $0.append(call)
                    }
                },

                // Response reasoning items are not part of this protocol
                // change; the channel is consumed nowhere here.
                { _ in }
            )

            keepalive.settle()

            guard !Task.isCancelled,
                  context.claimTurnSettle() else {
                return
            }

            let content =
                fullContent.value

            if let turn = information.turn {
                warmDigestJob = try settleResponsesInfoTurn(
                    turn,
                    assistantText: content,
                    settlementID: nil,
                    stateID: nil,
                    completion: result.completion,
                    producedToolCalls: !toolCalls.value.isEmpty)
            }

            let calls =
                toolCalls.value

            let output =
                buildResponsesOutput(
                    content: content,
                    calls: calls,
                    toolAddresses: parsed.toolAddresses
                )

            var response =
                makeResponseObject(
                    responseId: parsed.responseId,
                    created: created,
                    json: json,
                    output: output,
                    usage: result.usage,
                    completion: result.completion
                )

            let currentHistory =
                appendResponsesOutput(
                    historyMessages:
                        parsed.currentHistoryMessages,
                    content: content,
                    calls: calls
                )

            let finalHistory =
                appendParentHistory(
                    parent: parsed.parent,
                    currentHistory: currentHistory
                )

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
                    output: output,
                    response: response
                )
            }

            if keepalive.committed {
                sendDeferredJSONTerminal(
                    response,
                    context: context
                )
            } else {
                sendJSON(
                    response,
                    status: 200,
                    on: context.connection,
                    context: context
                )
            }

            isSuccess = true

            // Match Chat's settle-time warm digest: the ordinary answer is already
            // committed and delivered; summarize the in-memory turn before the
            // generation permit is released. The queued drain remains fail-open.
            if let job = warmDigestJob {
                await produceWarmDigest(job)
            }

        } catch is CancellationError {
            // Cancellation: if keepalive header is uncommitted, a connected client
            // must receive an HTTP terminal state; otherwise it waits forever.
            keepalive.settle()
            chatTurnTerminal = Self.chatTurnTerminalOnCancel(context)
            let terminal = context.cancellationFailureReason()
            failureReason = terminal
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.non_streaming",
                terminal: terminal,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else {
                return
            }

            sendNonStreamingError(
                "Generation cancelled",
                status: 503,
                context: context,
                headCommitted: keepalive.committed
            )
        } catch NativeMLXValidationError.contextDemandExceeded(let demand, let budget) {
            // CONTEXT SAFETY: headers uncommitted (fast-fail path) returns HTTP 400.
            keepalive.settle()
            failureReason = "context_demand_exceeded: \(demand)>\(budget)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.non_streaming",
                terminal: "context_demand_exceeded",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: ["demand_tokens": String(demand), "budget_tokens": String(budget)])
            guard !context.closed else {
                return
            }

            sendNonStreamingError(
                "context_length_exceeded: prompt content \(demand) tokens exceeds context budget \(budget); compact the conversation and retry",
                status: 400,
                context: context,
                headCommitted: keepalive.committed
            )
        } catch let error as RuntError where error.toolChoiceFailureCode != nil {
            keepalive.settle()
            let code = error.toolChoiceFailureCode ?? "tool_choice_not_satisfied"
            failureReason = "\(code): \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.non_streaming",
                terminal: code,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }
            sendNonStreamingError(
                error.localizedDescription,
                status: error.toolChoiceFailureStatus ?? 422,
                context: context,
                headCommitted: keepalive.committed
            )
        } catch {
            keepalive.settle()
            failureReason = "model_execution_error: \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "responses.non_streaming",
                terminal: "model_execution_error",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else {
                return
            }

            let failure = Self.clientFacingFailure(error)
            sendNonStreamingError(
                failure.message,
                status: failure.status,
                context: context,
                headCommitted: keepalive.committed
            )
        }
    }

}
