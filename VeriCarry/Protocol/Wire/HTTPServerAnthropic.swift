import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// The Anthropic Messages surface.
///
/// It is a wire, not a second server: a request is read once through the IR (the
/// same adapters the chat and Responses surfaces use), the host half runs through
/// `withHostTurn`, and only the bytes change. A cloud profile that declares the
/// `anthropic` wire receives the client's own request with the host's render
/// written back onto its content blocks (`CloudOutbound`), and returns its own
/// events untouched; a local model answers in the same vocabulary from
/// chat-shaped output.
extension HTTPServer {
    func handleAnthropicMessages(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext
    ) async {
        if let refusal = await resolveRequestedModelRefusal(json) {
            let kind: String
            switch refusal.status {
            case 404: kind = "not_found_error"
            case 400: kind = "invalid_request_error"
            default: kind = "api_error"
            }
            sendAnthropicError(
                kind, refusal.message, status: refusal.status, context: context)
            return
        }
        guard json["messages"] is [Any] else {
            sendAnthropicError(
                "invalid_request_error", "messages must be an array",
                status: 400, context: context)
            return
        }
        let requested = requestedModelID(from: json) ?? modelId
        if let route = passthroughProfileProvider?(requested) {
            // The body speaks Anthropic; another wire cannot read it. Refusing here
            // names the endpoint that can instead of forwarding a wrong body.
            guard route.profile.wire == .anthropic else {
                sendAnthropicError(
                    "invalid_request_error",
                    "Model \"\(requested)\" is served by a "
                        + "\(route.profile.wire.rawValue) upstream; "
                        + "use /v1/responses or /v1/chat/completions",
                    status: 400, context: context)
                return
            }
            let turn = anthropicHostTurn(json, headers: headers, context: context)
            let outbound = CloudOutbound.anthropic(json: json, messages: turn.messages)
            if (json["stream"] as? Bool) == true {
                await relayStreamingTurn(
                    outbound, route: route, dialect: .anthropic, style: .anthropic,
                    turn: turn, headers: headers, context: context)
            } else {
                await relayWholeBodyTurn(
                    outbound, route: route,
                    summarize: ResponsesPassthrough.summarizeAnthropicBody,
                    style: .anthropic,
                    turn: turn, headers: headers, context: context)
            }
            return
        }
        await handleAnthropicLocal(
            json, headers: headers, requested: requested, context: context)
    }

    // MARK: - Cloud relay

    // MARK: - Local answer

    /// The local engine speaks chat. The request is read into IR, rendered down to
    /// the chat form the engine already accepts, and the produced deltas are
    /// written back in the Anthropic vocabulary.
    private func handleAnthropicLocal(
        _ json: [String: Any],
        headers: [String: String],
        requested: String,
        context: ConnectionContext
    ) async {
        guard let turn = anthropicLocalTurn(
            json, headers: headers, requested: requested, context: context)
        else { return }
        let streaming = (json["stream"] as? Bool) == true

        await withHostTurn(
            json: json, headers: headers,
            modelID: turn.modelID,
            agentId: turn.agentId,
            sessionId: turn.sessionId,
            logicalBranchId: turn.logicalBranchId,
            messages: turn.messages,
            currentInput: turn.messages,
            tools: turn.tools,
            toolChoice: turn.toolChoice,
            toolCont: turn.toolCont,
            informationScope: Self.informationScope(
                agentId: turn.agentId, messages: turn.messages),
            endpoint: "anthropic", context: context
        ) { sink in
            if streaming {
                return await self.answerAnthropicStreaming(
                    turn: turn, messages: sink.rendered, context: context, sink: sink)
            }
            return await self.answerAnthropicWhole(
                turn: turn, messages: sink.rendered, context: context, sink: sink)
        }
    }

    private func answerAnthropicStreaming(
        turn: WireTurn,
        messages: [JSONValue],
        context: ConnectionContext,
        sink: TurnSink
    ) async -> TurnOutcome {
        guard sendAnthropicStreamHead(context: context) else {
            return .failed("stream_head_refused")
        }
        let encoder = Locked(AnthropicStreamEncoder(
            modelID: turn.modelID,
            messageID: "msg_" + UUID().uuidString.lowercased()))
        _ = sink.emit(encoder.mutateReturning { $0.start() })

        // A ping behind `message_stop` would be a frame the client's terminal
        // reader has already stopped reading for; the gate closes first.
        let heartbeatGate = SSEStreamGate()
        let heartbeat = startSSEHeartbeat(
            for: context,
            gate: heartbeatGate,
            makeEvent: {
                AnthropicStreamEncoder.pingEvent()
            })
        defer { heartbeat.cancel() }

        let hadTools = Locked(false)
        do {
            try await context.transitionToQueued()
            guard !context.closed, !Task.isCancelled else {
                return .failed("client_gone")
            }
            let result = try await generateHandler(
                context.requestId,
                turn.agentId,
                turn.sessionId,
                turn.logicalBranchId,
                messages,
                turn.tools,
                turn.config,
                { text in
                    _ = sink.emit(encoder.mutateReturning { $0.text(text) })
                },
                { call in
                    hadTools.set(true)
                    _ = sink.emit(encoder.mutateReturning { $0.toolCall(call) })
                },
                { _ in })
            let stopReason = hadTools.value
                ? "tool_use" : AnthropicStopReason.normal(result.completion)
            guard let stopReason else {
                // Cancelled / unconfirmed: no Anthropic stop_reason names this,
                // so the stream ends with an error event instead of a
                // message_delta that would read as a finished answer.
                heartbeatGate.end()
                _ = sink.emit(AnthropicStreamEncoder.errorEvent(
                    "api_error", AnthropicStopReason.unnamed(result.completion)))
                sink.settle(result.text, result.completion, hadTools.value)
                closeStream(context)
                return .failed(
                    "generation_" + AnthropicStopReason.unnamed(result.completion))
            }
            heartbeatGate.end()
            _ = sink.emit(encoder.mutateReturning {
                $0.finish(
                    stopReason: stopReason,
                    outputTokens: result.usage?.generationTokens ?? 0)
            })
            sink.settle(result.text, result.completion, hadTools.value)
            closeStream(context)
            return TurnOutcome(success: true, reason: nil)
        } catch {
            heartbeatGate.end()
            _ = sink.emit(AnthropicStreamEncoder.errorEvent(
                "api_error", Self.clientFacingFailure(error).message))
            closeStream(context)
            return .failed("generation_failed: \(error)")
        }
    }

    private func answerAnthropicWhole(
        turn: WireTurn,
        messages: [JSONValue],
        context: ConnectionContext,
        sink: TurnSink
    ) async -> TurnOutcome {
        let toolCalls = Locked<[ParsedToolCall]>([])
        do {
            try await context.transitionToQueued()
            guard !context.closed, !Task.isCancelled else {
                return .failed("client_gone")
            }
            let result = try await generateHandler(
                context.requestId,
                turn.agentId,
                turn.sessionId,
                turn.logicalBranchId,
                messages,
                turn.tools,
                turn.config,
                { _ in },
                { call in toolCalls.mutate { $0.append(call) } },
                { _ in })
            let stopReason = toolCalls.value.isEmpty
                ? AnthropicStopReason.normal(result.completion) : "tool_use"
            guard let stopReason else {
                sink.settle(result.text, result.completion, !toolCalls.value.isEmpty)
                sendAnthropicError(
                    "api_error", AnthropicStopReason.unnamed(result.completion),
                    status: 502, context: context)
                return .failed(
                    "generation_" + AnthropicStopReason.unnamed(result.completion))
            }
            let body = AnthropicMessageBody.message(
                modelID: turn.modelID,
                messageID: "msg_" + UUID().uuidString.lowercased(),
                text: result.text,
                toolCalls: toolCalls.value,
                stopReason: stopReason,
                promptTokens: result.usage?.promptTokens,
                outputTokens: result.usage?.generationTokens)
            guard !context.closed,
                  let data = try? JSONSerialization.data(withJSONObject: body)
            else { return .failed("client_gone") }
            var responseHeaders = corsHeaders()
            responseHeaders["Content-Type"] = "application/json; charset=utf-8"
            responseHeaders["X-Request-Id"] = context.requestId
            guard sendResponse(
                status: 200, headers: responseHeaders, body: data,
                on: context.connection, context: context, close: true)
            else { return .failed("head_refused") }
            sink.settle(result.text, result.completion, !toolCalls.value.isEmpty)
            return TurnOutcome(success: true, reason: nil)
        } catch {
            sendAnthropicError(
                "api_error", Self.clientFacingFailure(error).message,
                status: Self.clientFacingFailure(error).status, context: context)
            return .failed("generation_failed: \(error)")
        }
    }
}

// MARK: - Request reading

extension HTTPServer {
    /// Cloud relay admits the client's own body and sends the host's render
    /// written back onto its blocks (`CloudOutbound`); reading it through IR is
    /// both the render's input and a ledger convenience, so an unreadable shape
    /// falls back to an empty history instead of refusing a request the
    /// upstream may still accept.
    func anthropicHostTurn(
        _ json: [String: Any],
        headers: [String: String],
        context: ConnectionContext
    ) -> WireTurn {
        let rawMessages = json["messages"] as? [Any] ?? []
        let ir = IRNormalization.anthropic(
            system: json["system"].map { JSONValue.any($0) },
            messages: rawMessages.map { JSONValue.any($0) },
            tools: (json["tools"] as? [Any])?.map { JSONValue.any($0) })
        let identity = resolveExecutionIdentity(from: json, headers: headers)
        let tools: [JSONValue]?
        if let ir, !ir.conversation.tools.isEmpty {
            tools = ir.conversation.renderChatTools()
        } else {
            tools = nil
        }
        return WireTurn(
            modelID: requestedModelID(from: json) ?? modelId,
            agentId: identity.agentId,
            sessionId: identity.sessionId,
            logicalBranchId: identity.logicalBranchId,
            messages: ir?.conversation.renderResponsesMessages() ?? [],
            tools: tools,
            toolChoice: Self.anthropicToolChoice(json["tool_choice"]),
            toolCont: ir?.conversation.continuesToolExchange ?? false,
            config: extractConfig(from: json))
    }

    /// The local engine reads chat-form material, so the same IR is rendered down
    /// instead of relayed; a shape IR cannot model is a request this engine cannot
    /// run, and it says so.
    private func anthropicLocalTurn(
        _ json: [String: Any],
        headers: [String: String],
        requested: String,
        context: ConnectionContext
    ) -> WireTurn? {
        let rawMessages = json["messages"] as? [Any] ?? []
        guard let ir = IRNormalization.anthropic(
            system: json["system"].map { JSONValue.any($0) },
            messages: rawMessages.map { JSONValue.any($0) },
            tools: (json["tools"] as? [Any])?.map { JSONValue.any($0) })
        else {
            sendAnthropicError(
                "invalid_request_error", "invalid messages payload",
                status: 400, context: context)
            return nil
        }
        let messages = ir.conversation.renderResponsesMessages()
        guard !messages.isEmpty else {
            sendAnthropicError(
                "invalid_request_error", "messages must not be empty",
                status: 400, context: context)
            return nil
        }
        let tools = ir.conversation.tools.isEmpty
            ? nil : ir.conversation.renderChatTools()
        guard let toolChoice = Self.anthropicToolChoice(json["tool_choice"]) else {
            sendAnthropicError(
                "invalid_request_error",
                "tool_choice must be an object with a known type",
                status: 400, context: context)
            return nil
        }
        guard isToolChoiceSelectionValid(toolChoice, tools: tools) else {
            sendAnthropicError(
                "invalid_request_error", "tool_choice does not match tools",
                status: 400, context: context)
            return nil
        }
        var config = extractConfig(from: json)
        config.toolChoice = toolChoice
        config.reasoningEffort = nil
        if (json["thinking"] as? [String: Any])?["type"] as? String == "disabled" {
            config.disableThinking = true
        }
        let identity = resolveExecutionIdentity(from: json, headers: headers)
        return WireTurn(
            modelID: requested,
            agentId: identity.agentId,
            sessionId: identity.sessionId,
            logicalBranchId: identity.logicalBranchId,
            messages: messages,
            tools: tools,
            toolChoice: toolChoice,
            toolCont: ir.conversation.continuesToolExchange,
            config: config)
    }

    /// `auto` / `any` / `tool` / `none`; nil keeps the OpenAI default, an unknown
    /// shape is refused by the caller rather than silently coerced.
    static func anthropicToolChoice(_ raw: Any?) -> ToolChoiceSelection? {
        guard let raw, !(raw is NSNull) else {
            return ToolChoiceSelection(mode: .auto)
        }
        guard let object = raw as? [String: Any],
              let type = object["type"] as? String
        else { return nil }
        switch type {
        case "auto": return ToolChoiceSelection(mode: .auto)
        case "any": return ToolChoiceSelection(mode: .required)
        case "none": return ToolChoiceSelection(mode: .none)
        case "tool":
            guard let name = object["name"] as? String,
                  !name.isEmpty
            else { return nil }
            return ToolChoiceSelection(mode: .function, functionName: name)
        default:
            return nil
        }
    }

    private func sendAnthropicStreamHead(context: ConnectionContext) -> Bool {
        var headers = corsHeaders()
        headers["Content-Type"] = "text/event-stream; charset=utf-8"
        headers["Cache-Control"] = "no-cache, no-store, must-revalidate"
        headers["X-Accel-Buffering"] = "no"
        headers["X-Request-Id"] = context.requestId
        return sendResponse(
            status: 200, headers: headers, body: Data(),
            on: context.connection, context: context, close: false)
    }

    func sendAnthropicError(
        _ type: String,
        _ message: String,
        status: Int,
        context: ConnectionContext
    ) {
        let body: [String: Any] = [
            "type": "error",
            "error": ["type": type, "message": message],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var headers = corsHeaders()
        headers["Content-Type"] = "application/json; charset=utf-8"
        _ = sendResponse(
            status: status, headers: headers, body: data,
            on: context.connection, context: context, close: true)
    }
}
