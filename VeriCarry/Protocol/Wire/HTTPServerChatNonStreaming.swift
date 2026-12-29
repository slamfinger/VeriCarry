import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {

    // MARK: - Chat Completions / Non-Streaming

    func handleNonStreaming(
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
        // A failed round is on the ledger before the client can read its
        // terminal event, on this wire too: the defer runs after the response
        // bytes, so a retry on the error would otherwise find the ledger one
        // round behind. Idempotent — the defer finds nothing left.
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

        // Automatic governance, before any model work: a turn whose question was
        // already answered in this information scope is served from the
        // Information Space. Tool-calling turns never reuse — a settled text
        // cannot satisfy a tool-call contract. Placed after the fork so an
        // explicit branch request still takes effect on a reused turn.
        if (tools ?? []).isEmpty, let turn = information.turn {
            do {
                if let reuse = try reusableAnswer(for: turn),
                   recordReusedAnswer(reuse, turn: turn) {
                    recordReuseStageGaps(
                        requestID: context.requestId, turn: turn, admissionCompleted: false)
                    sendJSON(
                        [
                            "id": "chatcmpl-\(UUID().uuidString.lowercased())",
                            "object": "chat.completion",
                            "created": Int(Date().timeIntervalSince1970),
                            "model": turn.modelID,
                            "choices": [[
                                "index": 0,
                                "message": ["role": "assistant", "content": reuse.text],
                                "finish_reason": "stop",
                            ]],
                            "vericarry": reuseVericarryBlock(reuse),
                        ],
                        status: 200,
                        on: context.connection,
                        context: context
                    )
                    return
                }
            } catch {
                // No reusable answer found: generate this turn normally.
                RuntimeTraceLogger.shared.trace(
                    "[IS_DEGRADED] reason=reuse_lookup detail=\(String(describing: error))"
                        + " action=generate")
            }
        }

        // Same observation as the streaming path; a reused/tool turn already
        // returned above and never reaches it.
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

        // Fix 1: post-admission coverage refresh (see the streaming wire).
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

        // Lever A (post-admission reuse recheck): see the streaming wire.
        if (tools ?? []).isEmpty, let turn = information.turn {
            if let reuse = try? reusableAnswer(for: turn),
               recordReusedAnswer(reuse, turn: turn) {
                recordReuseStageGaps(
                    requestID: context.requestId, turn: turn, admissionCompleted: true)
                isSuccess = true
                sendJSON(
                    [
                        "id": "chatcmpl-\(UUID().uuidString.lowercased())",
                        "object": "chat.completion",
                        "created": Int(Date().timeIntervalSince1970),
                        "model": requestModelID,
                        "choices": [[
                            "index": 0,
                            "message": ["role": "assistant", "content": reuse.text],
                            "finish_reason": "stop",
                        ]],
                        "vericarry": reuseVericarryBlock(reuse),
                    ],
                    status: 200,
                    on: context.connection,
                    context: context
                )
                return
            }
        }

        printExecutionIdentity(
            endpoint: "chat.completions",
            context: context,
            stream: false
        )

        await context.registerLifecycle()

        // Non-streaming long-silence keepalive: see startNonStreamingKeepalive,
        // shared by the three non-streaming handlers.
        let keepalive = startNonStreamingKeepalive(
            context: context
        )
        defer { keepalive.settle() }

        let fullContent =
            Locked("")

        let toolCalls =
            Locked<[ParsedToolCall]>([])

        let reasoning =
            ReasoningBuffer()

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

                    fullContent.mutate {
                        $0.append(text)
                    }
                },

                { call in
                    toolCalls.mutate {
                        $0.append(call)
                    }
                },

                // Retained for this response only; it is never settled,
                // indexed or written to the conversation ledger.
                { text in
                    _ = reasoning.accept(text)
                }
            )
            }

            keepalive.settle()

            guard !Task.isCancelled,
                  context.claimTurnSettle() else {
                return
            }

            let calls =
                toolCalls.value

            let content =
                fullContent.value

            let message: [String: Any]

            var warmDigestJob: LiveDigestJob?
            if let turn = information.turn {
                warmDigestJob = try settleInfoTurn(
                    turn,
                    assistantText: content,
                    completion: result.completion,
                    producedToolCalls: !calls.isEmpty,
                    toolCallArguments: calls.map(\.argumentsJSON))
            }
            if calls.isEmpty {
                message = [
                    "role": "assistant",
                    "content": content
                ]
            } else {
                message = [
                    "role": "assistant",
                    "content": content,
                    "tool_calls": calls.map { call in
                        [
                            "id": call.id,
                            "type": "function",
                            "function": [
                                "name": call.name,
                                "arguments":
                                    call.argumentsJSON
                            ]
                        ]
                    }
                ]
            }

            // The field exists only when the engine actually produced
            // reasoning. An ordinary turn keeps its previous shape, and
            // `content` never borrows the reasoning text.
            var responseMessage = message
            let reasoningText = reasoning.text
            if !reasoningText.isEmpty {
                responseMessage["reasoning_content"] = reasoningText
            }

            var responseBody: [String: Any] = [
                "id":
                    "chatcmpl-\(UUID().uuidString.lowercased())",
                "object":
                    "chat.completion",
                "created":
                    Int(
                        Date()
                            .timeIntervalSince1970
                    ),
                "model": requestModelID,
                "choices": [[
                    "index": 0,
                    "message": responseMessage,
                    "finish_reason":
                        calls.isEmpty
                            ? result.completion.finishReason
                            : "tool_calls"
                ]]
            ]
            responseBody["vericarry"] = chatVericarryBlock(
                completion: result.completion,
                reasoningTruncated: reasoning.truncated,
                config: config
            )
            // OpenAI's chat.completion always carries usage; the streaming wire
            // only sends it on include_usage, which is why only that wire had it.
            // Absent when the engine reported no counts (a stub or a cancelled report).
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

            // Q2 warm digest: same contract as the streaming wire — answer
            // delivered, engine warm, permit held; fail-open to the queue.
            if let job = warmDigestJob {
                await produceWarmDigest(job)
            }

        } catch is CancellationError {
            // Cancellation contract: no non-streaming bytes sent and keepalive headers
            // not committed: a connected client must receive an HTTP terminal state.
            keepalive.settle()
            chatTurnTerminal = Self.chatTurnTerminalOnCancel(context)
            let terminal = context.cancellationFailureReason()
            failureReason = terminal
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.non_streaming",
                terminal: terminal,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }

            closePendingTurn()
            sendNonStreamingError(
                "Generation cancelled",
                status: 503,
                context: context,
                headCommitted: keepalive.committed
            )

        } catch NativeMLXValidationError.contextDemandExceeded(let demand, let budget) {
            // Headers not committed (fast-fail path): return HTTP 400 terminal state.
            keepalive.settle()
            failureReason = "context_demand_exceeded: \(demand)>\(budget)"
            _ = HTTPServer.recordHTTPFailureAudit(
                executionID: "http:\(context.requestId):\(UUID().uuidString.lowercased())",
                requestID: context.requestId,
                wire: "chat.completions.non_streaming",
                terminal: "context_demand_exceeded",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: ["demand_tokens": String(demand), "budget_tokens": String(budget)])
            guard !context.closed else { return }

            closePendingTurn()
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
                wire: "chat.completions.non_streaming",
                terminal: code,
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else { return }
            closePendingTurn()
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
                wire: "chat.completions.non_streaming",
                terminal: "model_execution_error",
                modelCalls: modelCallAttempted ? 1 : 0,
                settlementsWritten: 0,
                evidence: [:])
            guard !context.closed else {
                return
            }

            closePendingTurn()
            let failure = Self.clientFacingFailure(error)
            sendNonStreamingError(
                failure.message,
                status: failure.status,
                context: context,
                headCommitted: keepalive.committed
            )
        }
    }

    /// Non-streaming long-silence keepalive handle shared by three handlers: the
    /// generation finisher calls settle() (idempotent); final send reads committed to
    /// choose normal path (error status preserved) or bare JSON after 200 headers.
    ///
    /// One lock owns the choice between "the handler writes the whole response"
    /// and "the timer committed the 200 head first": the timer claims the head
    /// AND enqueues it in the same critical section `settle()` reads, and both
    /// head and terminal ride the connection's serial send queue. Otherwise a
    /// generation finishing at the 240 s boundary could let the handler enqueue
    /// its full response before the timer's head was enqueued (head printed
    /// after the body), or after the timer's guard but before its commit (two
    /// heads on one response).
    final class NonStreamingKeepalive {

        /// 0 waiting · 1 head committed by the timer · 2 settled by the handler first
        private let state: Locked<Int>

        private let task: Task<Void, Never>

        init(
            state: Locked<Int>,
            task: Task<Void, Never>
        ) {
            self.state = state
            self.task = task
        }

        var committed: Bool {
            state.value == 1
        }

        func settle() {
            state.mutate { if $0 == 0 { $0 = 2 } }
            task.cancel()
        }
    }

    /// Non-streaming long-silence keepalive starter shared by three endpoints.
    ///
    /// Non-streaming contract: zero outbound bytes until generation completes.
    /// Node/undici default headersTimeout=300s and bodyTimeout=300s: if no
    /// response byte arrives for 300s, the connection is torn down. A long
    /// prefill therefore loses rendering progress and blind client retries
    /// waste GPU time. Streaming already has immediate headers plus empty
    /// delta events as dual keepalive; non-streaming has no such armor.
    ///
    /// Design: a 240s timer (60s margin under the 300s deadline) races generation.
    /// Requests inside the window keep identical bytes (error status preserved);
    /// only over-window requests commit 200 headers first (no Content-Length, close-
    /// delimited), then drip one JSON-legal leading whitespace byte every 5s (RFC 8259
    /// ws) to feed both timeouts, and send the full JSON body at finalization. Status
    /// code is irreversible (always 200); errors use an isomorphic error body. Without
    /// keepalive the client dies on disconnect; any parseable terminal state is better.
    func startNonStreamingKeepalive(
        context: ConnectionContext
    ) -> NonStreamingKeepalive {

        let state = Locked(0)

        let task = Task { [weak self, weak context] in
            try? await Task.sleep(
                nanoseconds: 240 * 1_000_000_000
            )

            guard
                !Task.isCancelled,
                let self,
                let context,
                !context.closed
            else {
                return
            }

            // Claim and enqueue the head under the handle's lock (sendQueue.async
            // never blocks): a handler settling concurrently either sees
            // committed and queues its terminal behind this head on the same
            // serial queue, or settles first and this claim fails.
            let claimed = state.mutateReturning { value -> Bool in
                guard value == 0 else { return false }
                value = 1
                self.sendDeferredJSONHead(context: context)
                return true
            }
            guard claimed else { return }

            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: 5 * 1_000_000_000
                )

                guard
                    !Task.isCancelled,
                    !context.closed,
                    state.value == 1
                else {
                    return
                }

                self.sendRaw(
                    Data("\n".utf8),
                    context: context,
                    close: false
                )
            }
        }

        return NonStreamingKeepalive(
            state: state,
            task: task
        )
    }

    /// keepalive-mode error finalization: headers not committed use the normal
    /// path (status semantics unchanged); 200 headers mean same-shape error + close.
    func sendNonStreamingError(
        _ message: String,
        status: Int,
        context: ConnectionContext,
        headCommitted: Bool
    ) {
        if !headCommitted {
            sendError(
                message,
                status: status,
                on: context.connection,
                context: context
            )
            return
        }

        sendDeferredJSONTerminal(
            errorBody(message: message, status: status),
            context: context
        )
    }

    /// keepalive header commit (mirrors raw write in sendStreamingHeaders):
    /// 200 + JSON headers, no Content-Length (close-delimited body), Connection: close.
    func sendDeferredJSONHead(
        context: ConnectionContext
    ) {
        guard !context.closed else {
            return
        }

        context.touchOutboundActivity()

        var headers = corsHeaders()

        headers["Content-Type"] =
            "application/json; charset=utf-8"

        headers["Connection"] = "close"

        headers["X-Request-Id"] =
            context.requestId

        if let clientRequestId =
            context.clientRequestId {

            headers["X-Client-Request-Id"] =
                clientRequestId
        }

        let head = Self.serializeHead(
            status: 200, reason: "OK", headers: headers, close: false)

        // Same serial send queue as the terminal body (sendRaw → enqueueSend),
        // so a claimed head can never be overtaken by the JSON body.
        sendRaw(
            Data(head.utf8),
            context: context,
            close: false
        )
    }

    /// keepalive-mode final send: headers committed, full JSON body sent directly
    /// + close (enqueueSend owns error→terminate / close→finish close semantics).
    /// Leading whitespace (RFC 8259 ws) may precede the body; parsing is unaffected.
    func sendDeferredJSONTerminal(
        _ body: [String: Any],
        context: ConnectionContext
    ) {
        guard
            !context.closed,
            let data =
                try? JSONSerialization.data(
                    withJSONObject: body
                )
        else {
            return
        }

        sendRaw(
            data,
            context: context,
            close: true
        )
    }

    /// Fields VeriCarry actually reads or maps — not an admission list. Anything
    /// outside it is traced and ignored, never refused: an unknown field such as
    /// `text` must not reject a request, including provider-specific extras on
    /// the chat wire.
    private static let supportedChatFields: Set<String> = [
        "model", "messages", "tools", "tool_choice", "stream", "stream_options",
        "agent_id", "agent", "session_id", "conversation_id", "thread_id", "threadId",
        "branch_id", "logical_branch_id", "request_id", "metadata", "client_metadata",
        "fork_from_branch", "root_id", "root_ids",
        "max_completion_tokens", "max_tokens", "temperature", "top_p", "top_k", "min_p",
        "repeat_penalty", "presence_penalty", "disable_thinking", "enable_thinking", "kvCache",
        "reasoning", "reasoning_effort", "thinking",
    ]

    static func unsupportedChatFields(in json: [String: Any]) -> [String] {
        json.keys.filter { !supportedChatFields.contains($0) }.sorted()
    }

    static func chatPayloadError(
        in json: [String: Any], providerRoute: Bool = false
    ) -> String {
        if !chatAdvisoryFieldsSupported(in: json, providerRoute: providerRoute) {
            return "Unsupported chat advisory field values"
        }
        return "Invalid messages payload"
    }

    /// Advisory fields (`reasoning`, `reasoning_effort`, `thinking`) describe
    /// effort to the engine that runs the tokens. A cloud route forwards the
    /// effort it is given and answers for it upstream; only the local managed
    /// engine, which has no such knob, is allowed to judge the values.
    static func chatAdvisoryFieldsSupported(
        in json: [String: Any], providerRoute: Bool = false
    ) -> Bool {
        if providerRoute {
            if let effort = json["reasoning_effort"], !(effort is String) {
                return false
            }
            if let reasoning = json["reasoning"], !(reasoning is [String: Any]) {
                return false
            }
            return true
        }
        // The local managed engine has one on/off thinking switch and no effort
        // tier, so any tier is coerced to the model's configured switch
        // (disposition=coerced), never refused: nothing downstream reads the
        // tier, and refusing a value such as `reasoning_effort:"max"` would fail
        // the request before generation. Responses and chat share this
        // behavior; only shapes that cannot be read at all are refused.
        for field in ["enable_thinking", "disable_thinking"] {
            if let flag = json[field], !(flag is Bool) {
                return false
            }
        }
        if let effort = json["reasoning_effort"], !(effort is String) {
            return false
        }
        if let reasoning = json["reasoning"], !(reasoning is [String: Any]) {
            return false
        }
        if let thinking = json["thinking"], !(thinking is [String: Any]) {
            return false
        }
        // One pair is a contradiction rather than a value judgement: "no effort"
        // and "think anyway" at the same time. Refuse it instead of silently
        // picking a winner downstream.
        let effortTier = (json["reasoning_effort"] as? String)
            ?? ((json["reasoning"] as? [String: Any])?["effort"] as? String)
        if effortTier == "none", json["enable_thinking"] as? Bool == true {
            return false
        }
        return true
    }

    static func chatUsagePayload(_ usage: GenerationUsageReport) -> [String: Any] {
        var payload: [String: Any] = [
            "prompt_tokens": usage.promptTokens,
            "completion_tokens": usage.generationTokens,
            "total_tokens": usage.totalTokens,
        ]
        if let cached = usage.cachedPromptTokens {
            payload["prompt_tokens_details"] = ["cached_tokens": cached]
        }
        return payload
    }

    func parseChatParams(
        _ json: [String: Any],
        headers: [String: String] = [:],
        resolvedIdentity: ResolvedExecutionIdentity? = nil
    ) -> (
        String?,
        String,
        String,
        [JSONValue],
        [JSONValue]?,
        ModelConfig,
        IRNormalization?
    )? {
        let providerRoute = isCloudModel(requestedModelID(from: json) ?? modelId)
        guard Self.chatAdvisoryFieldsSupported(
            in: json, providerRoute: providerRoute) else { return nil }
        // Guardrail, not a gate: report unknown fields, then ignore (as Responses).
        let extraChatFields = Self.unsupportedChatFields(in: json)
        if !extraChatFields.isEmpty {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] chat_extra_fields ignored=\(extraChatFields) "
                    + "route=\(requestedModelID(from: json) ?? modelId)")
        }
        if json["stream_options"] != nil {
            guard json["stream"] as? Bool == true,
                  let options = json["stream_options"] as? [String: Any],
                  options.count == 1,
                  options["include_usage"] is Bool else { return nil }
        }
        guard requestedModelID(from: json) != nil else { return nil }
        // Zero-serialization conversion matching the Responses input:
        // TypesBridge.JSONValue.any. The request body is fully parsed, so the messages
        // subtree skips a full data → JSONDecoder round-trip. Per-element any
        // conversion covers every JSON type (string/bool/number/null/object/array,
        // non-object elements, empty arrays, non-array messages) consistently.
        guard
            let rawMessages = json["messages"] as? [Any],
            !rawMessages.isEmpty
        else {
            return nil
        }

        let messages = rawMessages.map { JSONValue.any($0) }

        var tools:
            [JSONValue]?

        // OpenAI clients commonly send `"tools": null`. JSONSerialization
        // throws an ObjC exception for that Any, which `try?` cannot catch.
        if let rawTools =
            json["tools"] as? [[String: Any]],
           !rawTools.isEmpty,
           let toolData =
            try? JSONSerialization.data(
                withJSONObject:
                    rawTools
            ) {

            tools =
                try? JSONDecoder()
                    .decode(
                        [JSONValue].self,
                        from: toolData
                    )
        }

        // Chat IR: three surfaces, one internal representation (fail-open; ledger only).
        IRTrace.emit("chat", Result {
            try ChatIRAdapter().adapt(messages: messages, tools: tools)
        })

        guard let toolChoice = ToolChoiceSelection.parse(json["tool_choice"]),
              isToolChoiceSelectionValid(toolChoice, tools: tools) else {
            return nil
        }

        let identity = resolvedIdentity
            ?? resolveExecutionIdentity(
                from: json,
                headers: headers
            )

        var config = extractConfig(from: json)
        config.toolChoice = toolChoice

        // A cloud route owns its own effort knob; the local managed engine has
        // none, so chat must not reject the whole request over that difference.
        // Responses draws this line (HTTPServerResponses). ZCode sends
        // `reasoning_effort: "max"` + `thinking` on every turn, and refusing
        // them would return a 400 before any generation.
        let effort = (json["reasoning_effort"] as? String)
            ?? ((json["reasoning"] as? [String: Any])?["effort"] as? String)
        config.reasoningEffort = nil
        // A `thinking` hint the local engine can honour directly: one switch,
        // so "disabled" means the same thing there.
        if !isCloudModel(config.requestedModelID),
           let thinking = json["thinking"] as? [String: Any],
           thinking["type"] as? String == "disabled" {
            config.disableThinking = true
        }
        if let effort {
            if isCloudModel(config.requestedModelID) {
                config.reasoningEffort = effort
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "reasoning_effort=\(effort)",
                    disposition: .applied,
                    route: config.requestedModelID ?? "-")
            } else if config.requestedModelID != nil {
                // The local engine has no effort tier; the model's thinking
                // switch decides, and the trace reports the value it will use.
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "disableThinking=\(config.disableThinking)",
                    disposition: .coerced,
                    route: config.requestedModelID ?? "-")
            }
        }

        // `thinking` is a provider-shaped hint (`{"type":"enabled"}`). A cloud
        // route forwards `reasoning_effort`, never `thinking`, so an arriving
        // hint is not honoured and must be traced rather than dropped in
        // silence. This is deliberately NOT a rejection: ZCode sends it every
        // turn and the local managed engine has its own two-state switch, so
        // refusing it in admission would fail the request before generation.
        if json["thinking"] != nil,
           isCloudModel(config.requestedModelID) {
            Self.traceResponsesReasoning(
                requested: "thinking",
                applied: nil,
                disposition: .unsupported,
                route: config.requestedModelID ?? "-")
        }

        return (
            identity.agentId,
            identity.sessionId,
            identity.logicalBranchId,
            messages,
            tools,
            config,
            // Same IR on 3 surfaces; shape nil outside minimal set (acceptance unaffected).
            IRNormalization.chat(messages: messages, tools: tools)
        )
    }
}
