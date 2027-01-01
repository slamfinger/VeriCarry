import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension HTTPServer {
    /// One turn, described by what it is rather than by which wire parsed it.
    /// A relay needs model, identity, history, tools and settlement facts only.
    struct WireTurn {
        let modelID: String
        let agentId: String?
        let sessionId: String
        let logicalBranchId: String
        let messages: [JSONValue]
        let tools: [JSONValue]?
        let toolChoice: ToolChoiceSelection?
        let toolCont: Bool
        let config: ModelConfig
    }

    /// An error inside a relayed stream still has to speak the client's wire.
    /// Everything else about a relay — admission, identity, IS, settlement,
    /// byte forwarding — is shared across wires.
    enum RelayStyle {
        case chat
        case responses
        case anthropic

        func streamError(_ message: String) -> Data {
            switch self {
            case .anthropic:
                return AnthropicStreamEncoder.errorEvent("api_error", message)
            case .chat, .responses:
                let body: [String: Any] = [
                    "error": ["message": message, "type": "server_error"],
                ]
                do {
                    let data = try JSONSerialization.data(withJSONObject: body)
                    return Data("data: ".utf8) + data + Data("\n\n".utf8)
                } catch {
                    RuntimeTraceLogger.shared.trace(
                        "[STREAM_ERROR_ENCODE_FAILED] \(error)")
                    return Data()
                }
            }
        }
    }

    /// Same-wire relay. The client's own request is the base: the host renders
    /// its message array (consumption contract, IS block, digest substitution,
    /// folded tool legs) and `CloudOutbound` writes that text back onto the
    /// client's items, so the upstream sees the client's wire and the host's
    /// render. The upstream's events come back byte for byte and the turn is
    /// settled from a read-only tap on those events.
    func relayStreamingTurn(
        _ outbound: CloudOutbound,
        route: PassthroughRoute,
        dialect: ResponsesPassthrough.Dialect,
        style: RelayStyle,
        turn: WireTurn,
        headers: [String: String],
        context: ConnectionContext,
        informationScope: String? = nil,
        reuse: ((ReusableAnswer, InformationTurn) -> Bool)? = nil,
        compactionAnswer: ((TurnSink) -> TurnOutcome?)? = nil
    ) async {
        await withHostTurn(
            json: outbound.body, headers: headers,
            modelID: turn.modelID,
            agentId: turn.agentId,
            sessionId: turn.sessionId,
            logicalBranchId: turn.logicalBranchId,
            messages: outbound.messages,
            currentInput: turn.messages,
            tools: turn.tools,
            toolChoice: turn.toolChoice,
            toolCont: turn.toolCont,
            informationScope: informationScope ?? Self.informationScope(
                agentId: turn.agentId, messages: outbound.messages),
            endpoint: endpointName(for: style), context: context,
            outbound: outbound,
            reuse: reuse
        ) { sink in
            // A wire that can answer its own compaction request from IS (the
            // Messages wire does) says so here; nil leaves the relay as it was.
            if let answered = compactionAnswer?(sink) { return answered }
            var responseHeaders = corsHeaders()
            responseHeaders["Content-Type"] = "text/event-stream; charset=utf-8"
            responseHeaders["Cache-Control"] = "no-cache, no-store, must-revalidate"
            responseHeaders["X-Accel-Buffering"] = "no"
            responseHeaders["X-Request-Id"] = context.requestId
            guard sendResponse(
                status: 200, headers: responseHeaders, body: Data(),
                on: context.connection, context: context, close: false)
            else { return .failed("stream_head_refused") }

            guard var request = try? Self.passthroughRequest(
                json: sink.outbound, profile: route.profile, apiKey: route.apiKey,
                headers: headers)
            else {
                _ = sink.emit(style.streamError("云端凭证不可用"))
                closeStream(context)
                return .failed("credential_unavailable")
            }
            request.timeoutInterval = RuntimeConfig.tuning.upstreamStreamTimeoutSeconds

            do {
                let summary = try await ResponsesPassthrough.relay(
                    request: request,
                    dialect: dialect,
                    forward: { chunk in _ = sink.emit(chunk) })
                let done = summary.finished && summary.errorMessage == nil
                sink.settle(
                    summary.text, done ? .complete : .unconfirmed,
                    !summary.toolCalls.isEmpty)
                closeStream(context)
                return TurnOutcome(success: done, reason: nil)
            } catch let ResponsesPassthrough.Failure.upstreamStatus(status, body) {
                // The head is already on the wire, so the provider's own words go
                // out as this wire's error event instead of a status line.
                let detail = String(decoding: body.prefix(2000), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                _ = sink.emit(style.streamError(
                    detail.isEmpty ? "上游返回 \(status)" : "上游返回 \(status)：\(detail)"))
                closeStream(context)
                return .failed("upstream_status_\(status)")
            } catch {
                _ = sink.emit(style.streamError("上游流中断：\(error)"))
                closeStream(context)
                return .failed("passthrough_failed: \(error)")
            }
        }
    }

    /// Non-streaming relay: one upstream body — the client's own request with
    /// the host's render written back onto it — then summarized from the
    /// message object it already is.
    func relayWholeBodyTurn(
        _ outbound: CloudOutbound,
        route: PassthroughRoute,
        summarize: (Data) -> ResponsesPassthrough.Summary,
        style: RelayStyle,
        turn: WireTurn,
        headers: [String: String],
        context: ConnectionContext,
        informationScope: String? = nil,
        reuse: ((ReusableAnswer, InformationTurn) -> Bool)? = nil,
        compactionAnswer: ((TurnSink) -> TurnOutcome?)? = nil
    ) async {
        await withHostTurn(
            json: outbound.body, headers: headers,
            modelID: turn.modelID,
            agentId: turn.agentId,
            sessionId: turn.sessionId,
            logicalBranchId: turn.logicalBranchId,
            messages: outbound.messages,
            currentInput: turn.messages,
            tools: turn.tools,
            toolChoice: turn.toolChoice,
            toolCont: turn.toolCont,
            informationScope: informationScope ?? Self.informationScope(
                agentId: turn.agentId, messages: outbound.messages),
            endpoint: endpointName(for: style), context: context,
            outbound: outbound,
            reuse: reuse
        ) { sink in
            if let answered = compactionAnswer?(sink) { return answered }
            return await forwardWholeBody(
                route: route, summarize: summarize,
                style: style, headers: headers, context: context, sink: sink)
        }
    }

    /// One upstream body — the client's request with the host's render written
    /// back onto it — then summarized from the message object it already is.
    /// Shared by every wire that answers in one body.
    func forwardWholeBody(
        route: PassthroughRoute,
        summarize: (Data) -> ResponsesPassthrough.Summary,
        style: RelayStyle,
        headers: [String: String] = [:],
        context: ConnectionContext,
        sink: TurnSink
    ) async -> TurnOutcome {
        guard var request = try? Self.passthroughRequest(
            json: sink.outbound, profile: route.profile, apiKey: route.apiKey,
            headers: headers)
        else {
            sendRelayError(
                style: style, message: "云端凭证不可用",
                status: 500, context: context)
            return .failed("credential_unavailable")
        }
        request.timeoutInterval = RuntimeConfig.tuning.upstreamStreamTimeoutSeconds

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                // A whole body has not been written yet, so the provider's refusal
                // goes back exactly as it came: same status, same body.
                var refusalHeaders = corsHeaders()
                refusalHeaders["Content-Type"] =
                    (response as? HTTPURLResponse)?
                        .value(forHTTPHeaderField: "Content-Type")
                    ?? "application/json; charset=utf-8"
                refusalHeaders["X-Request-Id"] = context.requestId
                _ = sendResponse(
                    status: status, headers: refusalHeaders, body: data,
                    on: context.connection, context: context, close: true)
                return .failed("upstream_status_\(status)")
            }
            let summary = summarize(data)
            guard !context.closed else { return .failed("client_gone") }
            var responseHeaders = corsHeaders()
            responseHeaders["Content-Type"] = "application/json; charset=utf-8"
            responseHeaders["X-Request-Id"] = context.requestId
            guard sendResponse(
                status: 200, headers: responseHeaders, body: data,
                on: context.connection, context: context, close: true)
            else { return .failed("head_refused") }
            sink.settle(
                summary.text,
                summary.finished ? .complete : .unconfirmed,
                !summary.toolCalls.isEmpty)
            return TurnOutcome(success: summary.finished, reason: nil)
        } catch {
            sendRelayError(
                style: style, message: "上游请求失败：\(error)",
                status: 502, context: context)
            return .failed("passthrough_failed: \(error)")
        }
    }

    /// Admission/audit label for a wire: one word, no per-request detail.
    private func endpointName(for style: RelayStyle) -> String {
        switch style {
        case .chat: return "chat"
        case .responses: return "responses"
        case .anthropic: return "anthropic"
        }
    }

    private func sendRelayError(
        style: RelayStyle,
        message: String,
        status: Int,
        context: ConnectionContext
    ) {
        switch style {
        case .chat, .responses:
            sendError(
                message, status: status,
                on: context.connection, context: context)
        case .anthropic:
            sendAnthropicError(
                "api_error", message, status: status, context: context)
        }
    }
}
