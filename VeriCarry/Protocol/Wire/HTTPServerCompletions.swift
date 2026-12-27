import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// VeriCarry OpenAI-compatible HTTP server shared on localhost / LAN
///
/// Design boundaries:
/// - Owns HTTP/TCP, OpenAI JSON, SSE, connections, Responses state, cancellation.
/// - Does not own the generation queue / KV cache / prefix cache / tool execution.
/// - NativeMLX.generate(...) is the only inference entry point.
/// - NativeMLX.SessionGenerationGate enforces concurrency consistency per Session.
///
/// Session / KV layering principles:
///
/// 1. HTTPServer only determines which logical Session a request belongs to.
/// 2. HTTPServer does not infer the Session from messages.
/// 3. HTTPServer does not collapse SessionIds across requests to enable KV reuse.
/// 4. NativeMLX / KV Runtime decides whether Physical KV is reused based on the actual
///    token prefix, tool fingerprint, runtime lineage, and related conditions.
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
/// Prohibited:
///
///     messages
///        ↓
///     deriveStableSessionId()
///        ↓
///      Forced Session merging.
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
/// NativeMLX decides whether to reuse Physical KV from the actual token prefix /
/// tool fingerprint / runtime lineage.

extension HTTPServer {
    /// `/v1/completions` is a declared compatibility passthrough, not a managed
    /// turn: its prompt is continuation text rather than an Information-Space
    /// demand, so it runs no ES preparation, no IS reuse check and no
    /// settlement. The wire marker keeps that boundary checkable from outside,
    /// so a completion can never be read as an information-continuity result.
    /// The managed entries are `/v1/chat/completions` and `/v1/responses`.
    static var unmanagedCompletionsBlock: [String: Any] {
        ["managed": false, "reason": "legacy_text_completions"]
    }

    /// The text-completions marker, extended with the engine's verdict whenever
    /// the turn did not finish. A completed turn keeps the block byte-identical
    /// to `unmanagedCompletionsBlock`; only an unfinished one carries the cause,
    /// because `finish_reason` alone cannot distinguish cap from cancellation.
    static func completionsBlock(
        _ completion: GenerationCompletion
    ) -> [String: Any] {
        var block = unmanagedCompletionsBlock
        guard !completion.isSettleable else { return block }
        block["completion"] = completion.wireName
        if let reason = completion.incompleteReason {
            block["incomplete_reason"] = reason
        }
        return block
    }

    // MARK: - Text Completions / Streaming

    func handleCompletionsStream(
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
        if let refusal = Self.completionsShapeRefusal(json) {
            sendError(
                refusal,
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }
        guard
            let parsed = parseCompletionParams(
                json,
                headers: headers
            )
        else {
            sendError(
                "Invalid prompt payload",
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
            config
        ) = parsed
        let requestModelID = config.requestedModelID ?? modelId
        // One spelling for every chunk of this stream. `requestModelID` can be the
        // listener's own pseudo-route (`modelId`) when the request named no model;
        // echoing it teaches the client a name no round can route to, and chat's
        // streaming wire already answers with `reportedModelID`.
        let reportedModel = reportedModelID(requestModelID)

        // Text completions carry no information turn, so the observation runs
        // straight after parsing and before any SSE head or model work.
        await observeRequestBudget(
            messages: messages,
            tools: nil,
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
            endpoint: "completions",
            modelID: requestModelID
        ) else {
            failureReason = "concurrency_rejected"
            return
        }
        defer {
            releaseGenerationAdmission(
                admissionTicket,
                endpoint: "completions")
        }

        guard context.markGenerationStarted() else {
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

        printExecutionIdentity(
            endpoint: "completions",
            context: context,
            stream: true
        )

        await context.registerLifecycle()

        let responseId =
            "cmpl-\(UUID().uuidString.lowercased())"

        let created =
            Int(Date().timeIntervalSince1970)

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

        guard sendStreamingHeaders(
            status: 200,
            headers: responseHeaders,
            context: context
        ) else {
            return
        }

        // Keeps the cold-prefill silence window alive; cancelled on handler close.
        // makeEvent: emits a real in-protocol event (empty text delta) during silence.
        // The gate closes before the finish_reason chunk: a tick that already
        // passed its silence check must not put an empty delta behind it (or
        // behind `[DONE]`).
        let heartbeatGate = SSEStreamGate()
        let heartbeat = startSSEHeartbeat(
            for: context,
            gate: heartbeatGate,
            makeEvent: { [weak self] in
            guard self != nil else { return nil }
            let chunk: [String: Any] = [
                "id": responseId,
                "object": "text_completion",
                "created": created,
                "model": reportedModel,
                "choices": [[
                    "text": "",
                    "index": 0,
                    "logprobs": NSNull(),
                    "finish_reason": NSNull()
                ]]
            ]
            guard
                let data = try? JSONSerialization.data(
                    withJSONObject: chunk
                )
            else {
                return nil
            }
            return Data("data: ".utf8) + data + Data("\n\n".utf8)
        })
        defer { heartbeat.cancel() }

        var modelCallAttempted = false
        do {
            // RUNNING is set by the inference gate closure; protocol layer must first
            // complete CREATED→QUEUED; an illegal transition silently drops the call.
            try await context.transitionToQueued()

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            modelCallAttempted = true
            let result = try await generateHandler(
                context.requestId,
                agentId,
                sessionId,
                logicalBranchId,
                messages,
                nil,
                config,

                { [weak self, weak context] text in
                    if let self, let context {
                        self.stopDetachedOrphanIfBusy(context)
                    }

                    guard
                        let self,
                        let context,
                        !text.isEmpty,
                        !context.closed
                    else {
                        return
                    }

                    self.sendImmediateSSEChunk(
                        [
                            "id": responseId,
                            "object": "text_completion",
                            "created": created,
                            "model": reportedModel,
                            "choices": [[
                                "text": text,
                                "index": 0,
                                "logprobs": NSNull(),
                                "finish_reason": NSNull()
                            ]]
                        ],
                        context: context
                    )
                },

                { _ in },

                // Text completions is the declared legacy bypass; reasoning
                // has no field on this wire and is not retained.
                { _ in }
            )

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            heartbeatGate.end()
            sendImmediateSSEChunk(
                [
                    "id": responseId,
                    "object": "text_completion",
                    "created": created,
                    "model": reportedModel,
                    "choices": [[
                        "text": "",
                        "index": 0,
                        "logprobs": NSNull(),
                        "finish_reason": result.completion.finishReason
                    ]],
                    "vericarry": Self.completionsBlock(result.completion)
                ],
                context: context
            )

            sendImmediateSSERaw(
                Data("data: [DONE]\n\n".utf8),
                context: context,
                close: true
            )

            isSuccess = true

        } catch is CancellationError {
            // Cancellation contract: once SSE headers are sent and the client remains
            // connected, send error chunk + [DONE] + close, or client waits forever.
            let terminal = context.cancellationFailureReason()
            failureReason = terminal
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "completions.stream",
                terminal: terminal,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }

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
            // CONTEXT SAFETY: SSE headers are sent; finish with a recognizable error.
            failureReason = "context_demand_exceeded: \(demand)>\(budget)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "completions.stream",
                terminal: "context_demand_exceeded",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: ["demand_tokens": String(demand), "budget_tokens": String(budget)])
            guard !context.closed else {
                return
            }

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
        } catch {
            failureReason = "model_execution_error: \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "completions.stream",
                terminal: "model_execution_error",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else {
                return
            }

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

    // MARK: - Text Completions / Non-Streaming

    func handleTextCompsNonStreaming(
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
        if let refusal = Self.completionsShapeRefusal(json) {
            sendError(
                refusal,
                status: 400,
                on: context.connection,
                context: context
            )
            return
        }
        guard
            let parsed = parseCompletionParams(
                json,
                headers: headers
            )
        else {
            sendError(
                "Invalid prompt payload",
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
            config
        ) = parsed
        let requestModelID = config.requestedModelID ?? modelId
        // Same one spelling as the streaming path: the body must not echo the
        // listener's pseudo-route as if it were a model a client could send back.
        let reportedModel = reportedModelID(requestModelID)

        // Same observation as the streaming path, before lifecycle/generation.
        await observeRequestBudget(
            messages: messages,
            tools: nil,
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
            endpoint: "completions",
            modelID: requestModelID
        ) else {
            failureReason = "concurrency_rejected"
            return
        }
        defer {
            releaseGenerationAdmission(
                admissionTicket,
                endpoint: "completions")
        }

        guard context.markGenerationStarted() else {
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

        printExecutionIdentity(
            endpoint: "completions",
            context: context,
            stream: false
        )

        await context.registerLifecycle()

        // Non-streaming long-silence keepalive; shared by three non-streaming handlers
        // via startNonStreamingKeepalive.
        let keepalive = startNonStreamingKeepalive(
            context: context
        )
        defer { keepalive.settle() }

        let fullContent =
            Locked("")

        var modelCallAttempted = false
        do {
            try await context.transitionToQueued()

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            modelCallAttempted = true
            let result = try await generateHandler(
                context.requestId,
                agentId,
                sessionId,
                logicalBranchId,
                messages,
                nil,
                config,

                { [weak self, weak context] text in
                    if let self, let context {
                        self.stopDetachedOrphanIfBusy(context)
                    }

                    fullContent.mutate {
                        $0.append(text)
                    }
                },

                { _ in },

                { _ in }
            )

            keepalive.settle()

            guard
                !context.closed,
                !Task.isCancelled
            else {
                return
            }

            var responseBody: [String: Any] = [
                "id":
                    "cmpl-\(UUID().uuidString.lowercased())",
                "object":
                    "text_completion",
                "created":
                    Int(
                        Date()
                            .timeIntervalSince1970
                    ),
                "model": reportedModel,
                "vericarry": Self.completionsBlock(result.completion),
                "choices": [[
                    "text": fullContent.value,
                    "index": 0,
                    "logprobs": NSNull(),
                    "finish_reason": result.completion.finishReason
                ]],
            ]
            // The engine's own counts. A constant zero triple was invented
            // accounting; chat's non-streaming wire already answers the same way
            // — real counts when the engine reported them, no `usage` key when
            // not.
            if let usage = result.usage {
                responseBody["usage"] = Self.chatUsagePayload(usage)
            }

            if keepalive.committed {
                sendDeferredJSONTerminal(
                    responseBody,
                    context: context
                )
            } else {
                sendJSON(
                    responseBody,
                    status: 200,
                    on: context.connection,
                    context: context
                )
            }

            isSuccess = true

        } catch is CancellationError {
            // Cancel contract: uncommitted keepalive headers need HTTP terminal state.
            keepalive.settle()
            let terminal = context.cancellationFailureReason()
            failureReason = terminal
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "completions.non_streaming",
                terminal: terminal,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }

            sendNonStreamingError(
                "Generation cancelled",
                status: 503,
                context: context,
                headCommitted: keepalive.committed
            )

        } catch NativeMLXValidationError.contextDemandExceeded(let demand, let budget) {
            // CONTEXT SAFETY: uncommitted headers (fast-fail) end with HTTP 400.
            keepalive.settle()
            failureReason = "context_demand_exceeded: \(demand)>\(budget)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "completions.non_streaming",
                terminal: "context_demand_exceeded",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: ["demand_tokens": String(demand), "budget_tokens": String(budget)])
            guard !context.closed else { return }

            sendNonStreamingError(
                "context_length_exceeded: prompt content \(demand) tokens exceeds context budget \(budget); compact the conversation and retry",
                status: 400,
                context: context,
                headCommitted: keepalive.committed
            )
        } catch {
            keepalive.settle()
            failureReason = "model_execution_error: \(error.localizedDescription)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "completions.non_streaming",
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

    /// Requests this wire cannot answer as asked, refused with the reason
    /// instead of silently turned into a different question.
    ///
    /// - `suffix` is infill: the completion belongs BETWEEN prompt and suffix.
    ///   The host runs the prompt as one chat turn, so `prompt + suffix` asked
    ///   the model to continue past the suffix rather than to fill before it.
    /// - an array of prompts asks for one choice per prompt. The host runs one
    ///   generation per request; joining the prompts with newlines answered a
    ///   single merged question nobody asked. A one-element array is the prompt.
    nonisolated static func completionsShapeRefusal(
        _ json: [String: Any]
    ) -> String? {
        if let prompts = json["prompt"] as? [String] {
            if prompts.isEmpty {
                return "prompt array is empty: /v1/completions runs one prompt per request"
            }
            if prompts.count > 1 {
                return "multiple prompts per request are not supported on /v1/completions; send one prompt"
            }
        }
        if let suffix = json["suffix"] as? String, !suffix.isEmpty {
            return "suffix (infill) is not supported on /v1/completions; the prompt is continued forward only"
        }
        return nil
    }

    func parseCompletionParams(
        _ json: [String: Any],
        headers: [String: String] = [:]
    ) -> (
        String?,
        String,
        String,
        [JSONValue],
        ModelConfig
    )? {

        guard let selectedModelID = requestedModelID(from: json),
              !usesLocalSnapshotFeatures(json, requestedModelID: selectedModelID) else {
            return nil
        }
        let promptText: String

        if let prompt = json["prompt"] as? String {
            // `suffix` is refused before parsing (completionsShapeRefusal): it
            // is infill, not extra prompt text appended to the question.
            promptText = prompt
        } else if let promptArray =
                    json["prompt"] as? [String] {

            // More than one prompt is refused before parsing; one element is
            // the prompt.
            promptText =
                promptArray.joined(
                    separator: "\n"
                )

        } else {
            return nil
        }

        let userMessage: [String: Any] = [
            "role": "user",
            "content": promptText
        ]

        guard
            let messageData =
                try? JSONSerialization.data(
                    withJSONObject:
                        [userMessage]
                ),

            let messages =
                try? JSONDecoder()
                    .decode(
                        [JSONValue].self,
                        from: messageData
                    )
        else {
            return nil
        }

        let identity =
            resolveExecutionIdentity(
                from: json,
                headers: headers
            )

        return (
            identity.agentId,
            identity.sessionId,
            identity.logicalBranchId,
            messages,
            extractConfig(
                from: json
            )
        )
    }

    // MARK: - HTTP Output

    func corsHeaders(
        extra: [String: String] = [:]
    ) -> [String: String] {

        // This is a native/local Agent API, not a browser-facing web API.
        // Never grant arbitrary websites readable access to loopback Owner/IS
        // endpoints. route() rejects any request carrying an Origin header.
        var headers: [String: String] = [
            "Connection": "close"
        ]

        for (key, value) in extra {
            headers[key] = value
        }

        return headers
    }

}
