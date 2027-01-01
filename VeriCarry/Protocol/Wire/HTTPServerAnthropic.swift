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
        // The body speaks Anthropic, so only a route declared on this wire can
        // answer it. A model declared on another wire alone is told which one.
        if let route = passthroughProfileProvider?(requested, .anthropic) {
            let turn = anthropicHostTurn(json, headers: headers, context: context)
            let outbound = CloudOutbound.anthropic(json: json, messages: turn.messages)
            if (json["stream"] as? Bool) == true {
                await relayStreamingTurn(
                    outbound, route: route, dialect: .anthropic, style: .anthropic,
                    turn: turn, headers: headers, context: context,
                    informationScope: resolveExplicitSession(
                        from: json, headers: headers),
                    reuse: { [self] reuse, _ in
                        serveAnthropicReuse(
                            reuse, modelID: requested, streaming: true, context: context)
                    },
                    compactionAnswer: { [self] sink in
                        guard let block = anthropicCompactionAnswerBlock(
                            turn: turn, sink: sink)
                        else { return nil }
                        return serveAnthropicCompactionAnswer(
                            block, turn: turn, streaming: true, context: context,
                            sink: sink)
                    })
            } else {
                await relayWholeBodyTurn(
                    outbound, route: route,
                    summarize: ResponsesPassthrough.summarizeAnthropicBody,
                    style: .anthropic,
                    turn: turn, headers: headers, context: context,
                    informationScope: resolveExplicitSession(
                        from: json, headers: headers),
                    reuse: { [self] reuse, _ in
                        serveAnthropicReuse(
                            reuse, modelID: requested, streaming: false, context: context)
                    },
                    compactionAnswer: { [self] sink in
                        guard let block = anthropicCompactionAnswerBlock(
                            turn: turn, sink: sink)
                        else { return nil }
                        return serveAnthropicCompactionAnswer(
                            block, turn: turn, streaming: false, context: context,
                            sink: sink)
                    })
            }
            return
        }
        if let refusal = cloudWireMismatchRefusal(requested, wire: .anthropic) {
            sendAnthropicError(
                "invalid_request_error", refusal.message, status: refusal.status,
                context: context)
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
            // Exactly like the other wires: an explicit session (Claude Code
            // carries its conversation id in `metadata.user_id`) names the
            // information scope; without one the opening-text hash is used.
            informationScope: resolveExplicitSession(from: json, headers: headers),
            endpoint: "anthropic", context: context,
            reuse: { [self] reuse, _ in
                serveAnthropicReuse(
                    reuse, modelID: turn.modelID, streaming: streaming, context: context)
            }
        ) { sink in
            if let block = self.anthropicCompactionAnswerBlock(turn: turn, sink: sink) {
                return self.serveAnthropicCompactionAnswer(
                    block, turn: turn, streaming: streaming, context: context, sink: sink)
            }
            if streaming {
                return await self.answerAnthropicStreaming(
                    turn: turn, messages: sink.rendered, context: context, sink: sink)
            }
            return await self.answerAnthropicWhole(
                turn: turn, messages: sink.rendered, context: context, sink: sink)
        }
    }

    /// A settled answer served on the Anthropic wire without a model call: the
    /// same message body / event stream a generated answer uses, so no client
    /// can tell the difference except by `vericarry.model_calls = 0`.
    @discardableResult
    func serveAnthropicReuse(
        _ reuse: ReusableAnswer,
        modelID: String,
        streaming: Bool,
        context: ConnectionContext
    ) -> Bool {
        let messageID = "msg_" + UUID().uuidString.lowercased()
        if streaming {
            guard sendAnthropicStreamHead(context: context) else { return false }
            var encoder = AnthropicStreamEncoder(modelID: modelID, messageID: messageID)
            // The source settlement rides the message object, exactly as the
            // body form carries it; without it a streaming client cannot tell
            // a zero-call reuse from a generated answer.
            var out = encoder.start(
                messageExtra: ["vericarry": reuseVericarryBlock(reuse)])
            out.append(encoder.text(reuse.text))
            out.append(encoder.finish(stopReason: "end_turn", outputTokens: 0))
            guard !encoder.encodeFailed else {
                // The stream head is already on the wire; the error event the
                // encoder emitted is all that is left to say.
                sendRaw(out, context: context, close: false)
                closeStream(context)
                return true
            }
            sendRaw(out, context: context, close: false)
            closeStream(context)
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE_SERVE] wire=anthropic mode=stream model_calls=0")
            return true
        }
        var body = AnthropicMessageBody.message(
            modelID: modelID,
            messageID: messageID,
            text: reuse.text,
            toolCalls: [],
            stopReason: "end_turn",
            promptTokens: nil,
            outputTokens: nil)
        body["vericarry"] = reuseVericarryBlock(reuse)
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: body)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[IS_REUSE_SERVE] json encode failed: \(error)")
            return false
        }
        var responseHeaders = corsHeaders()
        responseHeaders["Content-Type"] = "application/json; charset=utf-8"
        responseHeaders["X-Request-Id"] = context.requestId
        guard sendResponse(
            status: 200, headers: responseHeaders, body: data,
            on: context.connection, context: context, close: true)
        else { return false }
        RuntimeTraceLogger.shared.trace(
            "[IS_REUSE_SERVE] wire=anthropic mode=body model_calls=0")
        return true
    }

    // MARK: - Compaction answer

    /// The block that answers a compaction request, if this request is one and
    /// the session has settled turns to build it from. Same rule and same block
    /// as the Responses wire: the client substitutes the reply for its whole
    /// history, and the settled digests already hold what the prompt was about
    /// to summarise.
    func anthropicCompactionAnswerBlock(
        turn: WireTurn, sink: TurnSink
    ) -> String? {
        guard Self.compactAnswerEnabled,
              !turn.sessionId.isEmpty,
              HTTPServer.isClientCompactionRequest(
                  Self.lastUserText(turn.messages) ?? ""),
              let info = sink.turn
        else { return nil }
        return compactionAnswerBlock(
            db: info.db, sessionID: turn.sessionId, messages: turn.messages)
    }

    /// Writes the block in the Messages vocabulary the client parses: one
    /// message body, or the ordinary stream sequence ending in `message_stop`.
    func serveAnthropicCompactionAnswer(
        _ block: String, turn: WireTurn, streaming: Bool,
        context: ConnectionContext, sink: TurnSink
    ) -> TurnOutcome {
        let messageID = "msg_" + UUID().uuidString.lowercased()
        if streaming {
            guard sendAnthropicStreamHead(context: context) else {
                return .failed("stream_head_refused")
            }
            var encoder = AnthropicStreamEncoder(modelID: turn.modelID, messageID: messageID)
            var out = encoder.start()
            out.append(encoder.text(block))
            out.append(encoder.finish(stopReason: "end_turn", outputTokens: 0))
            guard !encoder.encodeFailed else {
                sendRaw(out, context: context, close: false)
                closeStream(context)
                return .failed("anthropic_frame_encode_failed")
            }
            sendRaw(out, context: context, close: false)
            sink.settle(block, .complete, false)
            closeStream(context)
            RuntimeTraceLogger.shared.trace(
                "[COMPACT_ANSWER] wire=anthropic mode=stream chars=\(block.count) model_calls=0")
            return TurnOutcome(success: true, reason: nil)
        }
        let body = AnthropicMessageBody.message(
            modelID: turn.modelID,
            messageID: messageID,
            text: block,
            toolCalls: [],
            stopReason: "end_turn",
            promptTokens: nil,
            outputTokens: nil)
        guard !context.closed else { return .failed("client_gone") }
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: body)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[COMPACT_ANSWER] json encode failed: \(error)")
            return .failed("client_gone")
        }
        var responseHeaders = corsHeaders()
        responseHeaders["Content-Type"] = "application/json; charset=utf-8"
        responseHeaders["X-Request-Id"] = context.requestId
        guard sendResponse(
            status: 200, headers: responseHeaders, body: data,
            on: context.connection, context: context, close: true)
        else { return .failed("head_refused") }
        sink.settle(block, .complete, false)
        RuntimeTraceLogger.shared.trace(
            "[COMPACT_ANSWER] wire=anthropic mode=body chars=\(block.count) model_calls=0")
        return TurnOutcome(success: true, reason: nil)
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
                    guard !encoder.value.encodeFailed else { return }
                    _ = sink.emit(encoder.mutateReturning { $0.text(text) })
                },
                { call in
                    guard !encoder.value.encodeFailed else { return }
                    hadTools.set(true)
                    _ = sink.emit(encoder.mutateReturning { $0.toolCall(call) })
                },
                { _ in })
            // A frame that could not be encoded has already been replaced by an
            // Anthropic error event, and the encoder refuses to write anything
            // after it. The turn produced no deliverable answer, so it must not
            // be settled as a success.
            if encoder.value.encodeFailed {
                heartbeatGate.end()
                closeStream(context)
                return .failed("anthropic_frame_encode_failed")
            }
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
            if encoder.value.encodeFailed {
                closeStream(context)
                return .failed("anthropic_frame_encode_failed")
            }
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
            guard !context.closed else { return .failed("client_gone") }
            let data: Data
            do {
                data = try JSONSerialization.data(withJSONObject: body)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[ANTHROPIC_BODY_ENCODE_FAILED] json encode failed: \(error)")
                return .failed("client_gone")
            }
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
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: body)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[ANTHROPIC_ERROR_ENCODE_FAILED] \(error)")
            return
        }
        var headers = corsHeaders()
        headers["Content-Type"] = "application/json; charset=utf-8"
        _ = sendResponse(
            status: status, headers: headers, body: data,
            on: context.connection, context: context, close: true)
    }
}
