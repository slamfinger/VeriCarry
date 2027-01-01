import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {

    // MARK: - Chat Completions / Streaming

    /// A chat-wire cloud model is relayed, not translated: the client's own
    /// request is the base, the host renders its message array (consumption
    /// contract, IS block, digest substitution, folded tool legs) and
    /// `CloudOutbound` writes that text back onto the client's items, and the
    /// provider's own events come back. Returns true when the request was a
    /// cloud route (relayed or refused); false means the local engine still owns
    /// the turn.
    func dispatchChatPassthrough(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext
    ) async -> Bool {
        let requested = requestedModelID(from: json) ?? modelId
        // The body speaks Chat Completions, so only a route declared on this wire
        // can answer it; a model declared on another wire alone is told which one.
        guard let route = passthroughProfileProvider?(requested, .chat) else {
            if let refusal = cloudWireMismatchRefusal(requested, wire: .chat) {
                sendError(
                    refusal.message, status: refusal.status,
                    on: context.connection, context: context)
                return true
            }
            return false
        }
        guard !usesLocalSnapshotFeatures(
            json, requestedModelID: requested) else {
            sendError(
                "Cloud API models cannot use local ES/KV continuation fields",
                status: 400, on: context.connection, context: context)
            return true
        }
        guard let turn = chatWireTurn(json, headers: headers) else {
            sendError(
                Self.chatPayloadError(in: json, providerRoute: true),
                status: 400, on: context.connection, context: context)
            return true
        }
        let outbound = CloudOutbound.chat(json: json, messages: turn.messages)
        if (json["stream"] as? Bool) == true {
            await relayStreamingTurn(
                outbound, route: route, dialect: .chat, style: .chat,
                turn: turn, headers: headers, context: context)
        } else {
            await relayWholeBodyTurn(
                outbound, route: route,
                summarize: ResponsesPassthrough.summarizeChatBody,
                style: .chat,
                turn: turn, headers: headers, context: context)
        }
        return true
    }

    private func chatWireTurn(
        _ json: [String: Any],
        headers: [String: String]
    ) -> WireTurn? {
        guard let rawMessages = json["messages"] as? [Any], !rawMessages.isEmpty
        else { return nil }
        let messages = rawMessages.map { JSONValue.any($0) }
        let tools = (json["tools"] as? [Any])?.map { JSONValue.any($0) }
        let ir = IRNormalization.chat(messages: messages, tools: tools)
        let identity = resolveExecutionIdentity(from: json, headers: headers)
        var config = extractConfig(from: json)
        config.toolChoice = ToolChoiceSelection.parse(json["tool_choice"])
        return WireTurn(
            modelID: requestedModelID(from: json) ?? modelId,
            agentId: identity.agentId,
            sessionId: identity.sessionId,
            logicalBranchId: identity.logicalBranchId,
            messages: messages,
            tools: tools,
            toolChoice: config.toolChoice,
            toolCont: ir?.conversation.continuesToolExchange ?? false,
            config: config)
    }

    func handleStreaming(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext,
        resolvedIdentity: ResolvedExecutionIdentity? = nil
    ) async {
        if let refusal = await resolveRequestedModelRefusal(json) {
            sendError(
                refusal.message, status: refusal.status,
                on: context.connection, context: context)
            return
        }
        if await dispatchChatPassthrough(
            json, headers: headers, context: context) {
            return
        }
        guard
            let parsed = parseChatParams(
                json,
                headers: headers,
                resolvedIdentity: resolvedIdentity
            )
        else {
            MessageSignatureDiagnostics.setTerminalReason("invalid_chat_payload")
            sendError(
                Self.chatPayloadError(
                    in: json,
                    providerRoute:
                        isCloudModel(requestedModelID(from: json) ?? modelId)),
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }

        let (
            agentId,
            sessionId,
            logicalBranchId,
            messages,
            tools,
            config,
            ingress
        ) = parsed
        
        let requestModelID = config.requestedModelID ?? modelId
        // One spelling for every chunk of this stream. `requestModelID` can be
        // the listener's own pseudo-route (`modelId`) when the request named no
        // model; echoing it teaches the client a name no round can route to.
        // `reportedModelID` answers with what actually serves (or `local`), and
        // keeps a client-named model as asked.
        let reportedModel = reportedModelID(requestModelID)
        guard !usesLocalSnapshotFeatures(
            json, requestedModelID: requestModelID) else {
            sendError(
                "Cloud API models cannot use local ES/KV continuation fields",
                status: 400, on: context.connection, context: context)
            return
        }

        let information: (messages: [JSONValue], turn: InformationTurn?)
        do {
            information = try Self.prepareInfoTurnDegrading(messages) {
                try prepareInfoTurn(
                    json: json, headers: headers, agentId: agentId, messages: messages,
                    clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace,
                    diagnosticRequestID: context.requestId,
                    toolChoice: config.toolChoice, tools: tools,
                    toolCont: Self.toolCont(messages, ingress: ingress),
                    isTLS: context.transportSecurity.isTLS)
            }
        } catch {
            MessageSignatureDiagnostics.setTerminalReason("prepare_information_turn_failed")
            let failure = Self.clientFacingFailure(error)
            sendError(
                failure.message,
                status: failure.status, on: context.connection, context: context)
            return
        }
        var chatTurnTerminal: ESISDatabase.ChatTurnTerminal?
        defer {
            terminalizePendingInfoTurn(
                information.turn, terminal: chatTurnTerminal, context: context)
        }
        // A failed round must be on the ledger before the client can read the
        // terminal event: the defer above runs after the stream is already
        // closed, so a client that retries on EOF would otherwise find the
        // ledger one round behind. Idempotent — the defer finds nothing left.
        func closePendingTurn() {
            terminalizePendingInfoTurn(
                information.turn, terminal: chatTurnTerminal, context: context)
        }
        var turnMessages = information.messages

        if let forkFrom =
            normalizeIdentifier(
                json["fork_from_branch"] as? String
            )
        {
            do {
                _ = try await forkBranchHandler(
                    agentId,
                    sessionId,
                    forkFrom,
                    logicalBranchId
                )
            } catch {
                MessageSignatureDiagnostics.setTerminalReason("branch_fork_failed")
                sendError(
                    "fork_from_branch failed: \(error.localizedDescription)",
                    status: 400,
                    on: context.connection,
                    context: context
                )
                return
            }
        }

        // Commit validity + the zero-call event before the first reused bytes.
        // A failed commit falls through to generation on this same connection.
        if (tools ?? []).isEmpty, let turn = information.turn {
            do {
                if let reuse = try reusableAnswer(for: turn),
                   recordReusedAnswer(reuse, turn: turn) {
                    recordReuseStageGaps(
                        requestID: context.requestId, turn: turn, admissionCompleted: false)
                    _ = serveReusedAnswerStream(reuse, modelID: turn.modelID, context: context)
                    return
                }
            } catch {
                // A failed reuse lookup means no reusable answer: this turn generates normally.
                RuntimeTraceLogger.shared.trace(
                    "[IS_DEGRADED] reason=reuse_lookup detail=\(String(describing: error))"
                        + " action=generate")
            }
        }

        // The budget verdict is an OBSERVATION taken AFTER IS injection and
        // BEFORE the SSE head or any model work. Nothing can refuse here.
        await observeRequestBudget(
            messages: turnMessages,
            tools: tools,
            config: config,
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId,
            headers: headers,
            context: context
        )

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
            endpoint: "chat.completions",
            modelID: requestModelID
        ) else {
            failureReason = "concurrency_rejected"
            MessageSignatureDiagnostics.setTerminalReason("generation_admission_rejected")
            return
        }
        defer {
            releaseGenerationAdmission(
                admissionTicket,
                endpoint: "chat.completions")
        }

        guard context.markGenerationStarted() else {
            MessageSignatureDiagnostics.setTerminalReason("generation_cancelled_before_start")
            return
        }

        context.setIdentity(
            agentId: agentId,
            sessionId: sessionId,
            logicalBranchId: logicalBranchId,
            clientRequestId:
                resolveClientRequestId(
                    from: json,
                    headers: headers
                )
        )

        // Fix 1: the permit is held now — the previous turn's warm digest landed
        // during the admission wait. Refresh substitution coverage so this turn
        // renders covered==anchored (no one-turn raw tail flipping the prefix).
        if let turn = information.turn {
            turnMessages = refreshedDigestMessages(turn, fallback: turnMessages)
            MessageSignatureDiagnostics.record(
                stage: "B4", requestID: context.requestId,
                sessionID: MessageSignatureDiagnostics.diagnosticSessionID(turn.sessionID), messages: turnMessages,
                previousMessages: information.messages,
                fields: ["applied": true, "digest_prefix_enabled": Self.digestPrefixSubstitutionEnabled])
        } else {
            MessageSignatureDiagnostics.recordMissing(
                stage: "B4", requestID: context.requestId,
                sessionID: sessionId, reason: "no_information_turn", previousStage: "B3")
        }

        // Post-admission reuse recheck: the pre-admission check runs before the
        // admission wait, so a same-question orphan that settles during the
        // wait (a timeout retry) is reusable only if checked again. Without
        // this recheck the retry regenerates a fresh answer that can diverge
        // from the settled one. Same tools-empty gate; fail-open to generation
        // on any miss/error. The defer releases the permit and finishes the
        // lifecycle as completed.
        if (tools ?? []).isEmpty, let turn = information.turn {
            if let reuse = try? reusableAnswer(for: turn),
               recordReusedAnswer(reuse, turn: turn) {
                recordReuseStageGaps(
                    requestID: context.requestId, turn: turn, admissionCompleted: true)
                isSuccess = true
                _ = serveReusedAnswerStream(reuse, modelID: turn.modelID, context: context)
                return
            }
        }

        printExecutionIdentity(
            endpoint: "chat.completions",
            context: context,
            stream: true
        )

        await context.registerLifecycle()

        let responseId =
            "chatcmpl-\(UUID().uuidString.lowercased())"

        let created =
            Int(Date().timeIntervalSince1970)

        let hasToolCalls =
            Locked(false)

        let streamedContent =
            Locked("")

        let reasoning =
            ReasoningBuffer()

        let toolCallIndexCounter =
            Locked(0)

        var responseHeaders =
            corsHeaders()

        responseHeaders["Content-Type"] =
            "text/event-stream; charset=utf-8"

        responseHeaders["Cache-Control"] =
            "no-cache, no-store, must-revalidate"

        responseHeaders["X-Accel-Buffering"] =
            "no"

        responseHeaders["Connection"] =
            "keep-alive"

        responseHeaders["X-Request-Id"] =
            context.requestId

        if let clientRequestId =
            context.clientRequestId {
            responseHeaders["X-Client-Request-Id"] =
                clientRequestId
        }

        guard sendStreamingHeaders(
            status: 200,
            headers: responseHeaders,
            context: context
        ) else {
            MessageSignatureDiagnostics.setTerminalReason("stream_headers_failed")
            return
        }

        // makeEvent keeps the cold-prefill window alive and satisfies the frontend
        // watchdog, which counts event silence; cancelled when the handler closes.
        // qoder's first-payload watchdog waits 60s for a content token; a role-only
        // delta does not reset it: lower TTFT (KV reuse) or a client timeout helps.
        // The gate is closed before the terminal chunk: a tick that already
        // passed its silence check must not put an empty delta behind it.
        let heartbeatGate = SSEStreamGate()
        let heartbeat = startSSEHeartbeat(
            for: context,
            gate: heartbeatGate,
            makeEvent: { [weak self] in
            guard self != nil else { return nil }
            let chunk: [String: Any] = [
                "id": responseId,
                "object": "chat.completion.chunk",
                "created": created,
                "model": reportedModel,
                "choices": [[
                    "index": 0,
                    "delta": [String: Any](),
                    "finish_reason": NSNull()
                ]]
            ]
            let data: Data
            do {
                data = try JSONSerialization.data(withJSONObject: chunk)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[CHAT_KEEPALIVE_ENCODE_FAILED] \(error)")
                return nil
            }
            return Data("data: ".utf8) + data + Data("\n\n".utf8)
        })
        defer { heartbeat.cancel() }

        var modelCallAttempted = false
        do {
            // RUNNING is set by inference gate closure; CREATED→QUEUED must complete
            // first, or the closure hits an illegal transition and drops the request.
            try await context.transitionToQueued()

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            modelCallAttempted = true
            let result = try await MessageSignatureDiagnostics.$chatRequestID.withValue(context.requestId) {
                try await generateHandler(
                context.requestId,
                agentId,
                sessionId,
                logicalBranchId,
                turnMessages,
                tools,
                config,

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

                    // Keep accumulating the answer after a client disconnect:
                    // a detached completion settles the full generation, while
                    // outbound events stay fail-closed.
                    streamedContent.mutate { $0.append(text) }

                    guard !context.closed else { return }

                    self.sendImmediateSSEChunk(
                        [
                            "id": responseId,
                            "object":
                                "chat.completion.chunk",
                            "created": created,
                            "model": reportedModel,
                            "choices": [[
                                "index": 0,
                                "delta": [
                                    "content": text
                                ],
                                "finish_reason": NSNull()
                            ]]
                        ],
                        context: context
                    )
                },

                { [weak self, weak context] call in
                    guard let self, let context else {
                        return
                    }

                    // A post-disconnect tool call still marks the turn as a tool
                    // round, so a detached completion cannot settle as an answer.
                    hasToolCalls.set(true)

                    guard !context.closed else { return }

                    let toolIndex =
                        toolCallIndexCounter
                            .mutateReturning { index in
                                let current = index
                                index += 1
                                return current
                            }

                    self.sendImmediateSSEChunk(
                        [
                            "id": responseId,
                            "object":
                                "chat.completion.chunk",
                            "created": created,
                            "model": reportedModel,
                            "choices": [[
                                "index": 0,
                                "delta": [
                                    "tool_calls": [[
                                        "index": toolIndex,
                                        "id": call.id,
                                        "type": "function",
                                        "function": [
                                            "name": call.name,
                                            "arguments":
                                                call.argumentsJSON
                                        ]
                                    ]]
                                ],
                                "finish_reason":
                                    NSNull()
                            ]]
                        ],
                        context: context
                    )
                },

                // Model-provided reasoning rides its own delta field, never
                // `content`. Only what the engine sent is forwarded, in order,
                // and only up to the independent retention bound.
                { [weak self, weak context] text in
                    guard
                        let self,
                        let context,
                        !context.closed,
                        let accepted = reasoning.accept(text)
                    else {
                        return
                    }

                    self.sendImmediateSSEChunk(
                        [
                            "id": responseId,
                            "object":
                                "chat.completion.chunk",
                            "created": created,
                            "model": reportedModel,
                            "choices": [[
                                "index": 0,
                                "delta": [
                                    "reasoning_content": accepted
                                ],
                                "finish_reason": NSNull()
                            ]]
                        ],
                        context: context
                    )
                }
            )
            }

            // A granted detach slot lets a naturally completed generation
            // retain its answer after the client watchdog closes the socket.
            // The settlement claim is atomic with ConnectionContext cancellation
            // state; manual/runtime cancellation and orphan-yield cannot pass it.
            guard !Task.isCancelled,
                  context.claimTurnSettle() else {
                return
            }

            var warmDigestJob: LiveDigestJob?
            if let turn = information.turn {
                if context.closed {
                    // Provenance: this attempt never reached the client — a watchdog timeout,
                    // not user cancellation; reuse of the same query must trace here.
                    RuntimeTraceLogger.shared.trace(
                        "[IS] settleAfterDetach r=\(RuntimeTraceLogger.short(context.requestId))"
                            + " session=\(RuntimeTraceLogger.short(turn.sessionID))"
                            + " reason=client_watchdog_not_user_cancel")
                }
                warmDigestJob = try settleInfoTurn(
                    turn,
                    assistantText: streamedContent.value,
                    completion: result.completion,
                    producedToolCalls: hasToolCalls.value)
            }

            var terminalChunk: [String: Any] = [
                "id": responseId,
                "object":
                    "chat.completion.chunk",
                "created": created,
                "model": reportedModel,
                "choices": [[
                    "index": 0,
                    "delta": [String: Any](),
                    "finish_reason":
                        hasToolCalls.value
                        ? "tool_calls"
                        : result.completion.finishReason
                ]]
            ]
            terminalChunk["vericarry"] = chatVericarryBlock(
                completion: result.completion,
                reasoningTruncated: reasoning.truncated,
                config: config
            )

            heartbeatGate.end()
            sendImmediateSSEChunk(
                terminalChunk,
                context: context
            )

            if (json["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true,
               let usage = result.usage {
                sendImmediateSSEChunk(
                    [
                        "id": responseId,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": reportedModel,
                        "choices": [],
                        "usage": Self.chatUsagePayload(usage),
                    ],
                    context: context)
            }

            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8),
                context: context,
                close: true
            )

            isSuccess = true

            // Q2: the client has its full answer; the engine is still warm and
            // the permit is still held. Digest the in-memory turn now so the
            // next request substitutes immediately. Fail-open to the queue.
            if let job = warmDigestJob {
                await produceWarmDigest(job)
            }

        } catch is CancellationError {
            // Cancellation contract: SSE headers sent, client still connected, must end
            // with error chunk + [DONE] + close; otherwise the client waits forever.
            chatTurnTerminal = Self.chatTurnTerminalOnCancel(context)
            let terminal = context.cancellationFailureReason()
            failureReason = terminal
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.stream",
                terminal: terminal,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }

            closePendingTurn()
            heartbeatGate.end()
            sendImmediateSSEChunk(
                [
                    "error": [
                        "message": "Generation cancelled",
                        "type": "cancelled"
                    ]
                ],
                context: context
            )

            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8),
                context: context,
                close: true
            )

        } catch NativeMLXValidationError.contextDemandExceeded(let demand, let budget) {
            // CONTEXT SAFETY: SSE headers sent; end with a recognizable error type so
            // the client (Codex etc.) compresses context and retries, not wait forever.
            failureReason = "context_demand_exceeded: \(demand)>\(budget)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.stream",
                terminal: "context_demand_exceeded",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: ["demand_tokens": String(demand), "budget_tokens": String(budget)])
            guard !context.closed else { return }

            closePendingTurn()
            heartbeatGate.end()
            sendImmediateSSEChunk(
                [
                    "error": [
                        "message":
                            "context_length_exceeded: prompt content \(demand) tokens exceeds context budget \(budget); compact the conversation and retry",
                        "type":
                            "context_length_exceeded"
                    ]
                ],
                context: context
            )

            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8),
                context: context,
                close: true
            )

        } catch let error as RuntError where error.toolChoiceFailureCode != nil {
            let code = error.toolChoiceFailureCode ?? "tool_choice_not_satisfied"
            failureReason = "\(code): \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.stream",
                terminal: code,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }
            closePendingTurn()
            heartbeatGate.end()
            sendImmediateSSEChunk(
                ["error": ["message": error.localizedDescription, "type": code]],
                context: context)
            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8), context: context, close: true)
        } catch {
            failureReason = "model_execution_error: \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.stream",
                terminal: "model_execution_error",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else {
                return
            }

            closePendingTurn()
            let failure = Self.clientFacingFailure(error)
            heartbeatGate.end()
            sendImmediateSSEChunk(
                [
                    "error": [
                        "message": failure.message,
                        "type": failure.type
                    ]
                ],
                context: context
            )

            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8),
                context: context,
                close: true
            )
        }
    }
}
