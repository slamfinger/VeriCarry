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

    // MARK: - Responses / Streaming

    /// Same-wire relay. The client's own request is the base: the host renders
    /// its message array (consumption contract, IS block, digest substitution,
    /// folded tool legs) and `CloudOutbound` writes that text back onto the
    /// client's `input` items, so the upstream sees the client's wire and the
    /// host's render. The upstream's own events come back byte for byte and the
    /// turn is settled from a read-only tap on those events. Nothing is decoded
    /// into another protocol and re-encoded.
    func handleResponsesPassthrough(
        _ json: [String: Any],
        route: PassthroughRoute,
        headers: [String: String],
        context: ConnectionContext
    ) async {
        guard let parsed = parseResponsesParams(json, headers: headers) else {
            sendError(
                Self.responsesPayloadError(
                    in: json,
                    requestedModelID: requestedModelID(from: json),
                    primaryModelID: modelId),
                status: 400,
                on: context.connection,
                context: context)
            return
        }

        await withTurn(
            json: json, headers: headers, parsed: parsed,
            endpoint: "responses", context: context
        ) { sink in
            var responseHeaders = corsHeaders()
            responseHeaders["Content-Type"] = "text/event-stream; charset=utf-8"
            responseHeaders["Cache-Control"] = "no-cache, no-store, must-revalidate"
            responseHeaders["X-Accel-Buffering"] = "no"
            responseHeaders["X-Request-Id"] = context.requestId
            guard sendResponse(
                status: 200,
                headers: responseHeaders,
                body: Data(),
                on: context.connection,
                context: context,
                close: false
            ) else { return .failed("stream_head_refused") }

            // The client's compaction request is answered from IS, not forwarded:
            // the client substitutes this text for its whole history, and the
            // settled digests already hold what the prompt was about to
            // summarise. Serving it locally removes the 14–46 s / 128–152K-token
            // summarisation call and installs the rebuild block at the same fork
            // the caller would otherwise have to replace prose in.
            if HTTPServer.compactAnswerEnabled,
                !parsed.sessionId.isEmpty,
                HTTPServer.isClientCompactionRequest(
                    Self.lastUserText(parsed.canonicalMessages) ?? ""),
                let turn = sink.turn,
                let block = compactionAnswerBlock(
                    db: turn.db, sessionID: parsed.sessionId,
                    messages: parsed.canonicalMessages)
            {
                emitCompactionAnswer(block, parsed: parsed, json: json, context: context)
                sink.settle(block, .complete, false)
                return TurnOutcome(success: true, reason: nil)
            }

            guard var request = try? Self.passthroughRequest(
                json: sink.outbound, profile: route.profile, apiKey: route.apiKey)
            else {
                sendPassthroughFailure(context: context, message: "云端凭证不可用")
                closeStream(context)
                return .failed("credential_unavailable")
            }
            request.timeoutInterval = 3600

            do {
                let summary = try await ResponsesPassthrough.relay(
                    request: request,
                    forward: { chunk in _ = sink.emit(chunk) })
                sink.settle(
                    summary.text,
                    summary.finished && summary.incompleteReason == nil
                        ? .complete : .unconfirmed,
                    !summary.toolCalls.isEmpty)
                RuntimeTraceLogger.shared.trace(
                    "[PASSTHROUGH] wire=\(route.profile.wire.rawValue) "
                        + "finish=\(summary.finished ? 1 : 0) "
                        + "text=\(summary.text.count)B tools=\(summary.toolCalls.count) "
                        + "session=\(RuntimeTraceLogger.short(parsed.sessionId))")
                closeStream(context)
                return TurnOutcome(success: summary.finished, reason: nil)
            } catch {
                sendPassthroughFailure(context: context, message: "上游流中断：\(error)")
                closeStream(context)
                return .failed("passthrough_failed: \(error)")
            }
        }
    }

    /// Ends an SSE stream the way every other path does: a final empty send, then
    /// close the connection. Shared so a new adapter cannot invent its own ending.
    func closeStream(_ context: ConnectionContext) {
        context.sendWireChunk(Data(), isComplete: true) { [weak self, weak context] error in
            guard let self, let context else { return }
            if error != nil {
                self.terminateForClientGone(context)
            } else {
                self.finish(context)
                context.cancelWireConnection()
            }
        }
    }

    /// The body arrives as the client's own object with the host's render already
    /// written back onto its message items (`CloudOutbound`), so it is
    /// re-serialized rather than rebuilt: field-by-field rebuilding is what lost
    /// `custom`. `model` is the one field rewritten here: the client names a
    /// VeriCarry route, the upstream knows only its own name, so forwarding the
    /// route verbatim asked a provider for a model it never published.
    static func passthroughRequest(
        json: [String: Any],
        profile: CloudAPIProfile,
        apiKey: String
    ) throws -> URLRequest {
        var request = URLRequest(url: try profile.wireURL())
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        switch profile.wire {
        case .anthropic:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .responses, .chat:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        var body = json
        body["model"] = profile.model
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// One failed-event frame, so a client waiting on the stream is not left silent.
    func sendPassthroughFailure(context: ConnectionContext, message: String) {
        guard !context.closed else { return }
        let event: [String: Any] = [
            "type": "response.failed",
            "response": ["status": "failed", "error": ["message": message]]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: event) else { return }
        var payload = Data("event:response.failed\ndata: ".utf8)
        payload.append(data)
        payload.append(contentsOf: "\n\n".utf8)
        context.sendWireChunk(payload, isComplete: false) { _ in }
    }

    /// A complete Responses stream for text vericarry composed itself: created,
    /// in_progress, the assistant message through `ResponsesStreamState`, then
    /// completed. It reuses the same state machine the ordinary streaming path
    /// uses, so the event order is the one the client already parses. The item
    /// is the part that matters: a client reads the assistant message from
    /// `output_item.done` and treats deltas as display only, so a stream
    /// carrying deltas alone would arrive as an empty answer.
    func emitCompactionAnswer(
        _ text: String, parsed: ResponsesParsedRequest, json: [String: Any],
        context: ConnectionContext
    ) {
        let created = Int(Date().timeIntervalSince1970)
        let state = ResponsesStreamState()
        let initial = makeInProgressResponse(
            responseId: parsed.responseId, created: created, json: json)
        var events: [[String: Any]] = [
            [
                "type": "response.created",
                "sequence_number": state.nextSequence(),
                "response": initial,
            ],
            [
                "type": "response.in_progress",
                "sequence_number": state.nextSequence(),
                "response": initial,
            ],
        ]
        events += state.appendAssistantText(text)
        events += state.closeAssistantMessage()
        var response = makeResponseObject(
            responseId: parsed.responseId, created: created, json: json,
            output: state.snapshotOutputItems(), usage: nil, completion: .complete)
        // A locally composed answer is not a model response; it must not enter
        // response history as one.
        response["store"] = false
        events.append([
            "type": "response.completed",
            "sequence_number": state.nextSequence(),
            "response": response,
        ])
        // The terminal frame must ride the same serial send queue as the events
        // before it. A separate close sent from the caller overtakes the queued
        // batch, and the client then reads a body that ended before
        // `response.completed` arrived — the compaction turn is retried for it.
        enqueueResponsesEvents(context: context, events: events, close: true)
        RuntimeTraceLogger.shared.trace(
            "[COMPACT_ANSWER] wire=responses sent=1 chars=\(text.count) model_calls=0")
    }

    /// Pre-head gates of a streaming Responses turn. Every refusal is decided
    /// and answered BEFORE the SSE `200 text/event-stream` head is committed,
    /// in this order:
    ///
    /// 1. C-scope managed continuation shape/policy (refused before any 200).
    /// 2. `continuation_settle` — unsupported on the streaming path; a real
    ///    client observes HTTP 501, never a 200 that carries a mid-stream 501.
    /// 3. settlement consumption — zero-call, no SSE semantics; refused before
    ///    the 200 head.
    /// 4. the continuation gate — every request, including an ES-anchored
    ///    continuation, must finish admission before the 200 head, so a
    ///    rejected anchor or unavailable admission engine is reported as a
    ///    status line and never inside an already-started stream.
    ///
    /// Returns nil when the request was refused (the refusal has been sent);
    /// otherwise the continuation-hoisted messages that the rest of the handler
    /// prepares IS context from.
    func streamingResponsesGate(
        parsed: ResponsesParsedRequest,
        context: ConnectionContext
    ) async -> [JSONValue]? {
        // C-scope managed continuation is not available on the streaming path
        // in v1. Shape/policy refusals keep their precise terminal; a
        // well-formed C request is refused BEFORE the SSE 200 head, so a real
        // client never sees a 200 that carries a mid-stream refusal.
        switch managedContPreflight(parsed: parsed, context: context) {
        case .refused:
            return nil
        case .inert:
            break
        case .managed:
            sendTerminal(
                ManagedContinuationFailure.unsupportedOnStream.terminal,
                context: context)
            return nil
        }

        // Contract fix A: `continuation_settle` is an unsupported combination on
        // the streaming Responses path. Reject it at the TRANSPORT level BEFORE
        // committing the SSE `200 text/event-stream` header, so a real client
        // observes HTTP 501 (never a 200 that carries a mid-stream 501). This
        // refuses before any generation and before any settlement authority runs.
        if parsed.continuationSettle {
            sendTerminal(.settlementUnsupportedOnStream, context: context)
            return nil
        }
        // Consumption is a zero-call, completed-response operation; the SSE
        // contract has no semantics for it. Refuse BEFORE the 200 stream head.
        if parsed.settlementConsumptionPresent {
            sendTerminal(.consumptionUnsupportedOnStream, context: context)
            return nil
        }

        // Every request, including an ES-anchored continuation, must finish
        // admission before the SSE 200 head is committed. Otherwise a rejected
        // anchor or unavailable admission engine can only be reported as a
        // second HTTP status line inside an already-started 200 stream.
        guard let hoistedContinuationMessages = await continuationGate(
            parsed: parsed,
            context: context
        ) else {
            return nil
        }
        return hoistedContinuationMessages
    }

    func handleResponsesStreaming(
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

        // A same-wire upstream receives the client's own request with the host's
        // render written back onto its items (`CloudOutbound`) and returns its own
        // events. VeriCarry writes those response bytes through untouched and reads
        // only what the ledger needs, so no field can be lost by decoding the
        // response into another shape.
        // The resolved id, not the raw field: `cloud:` prefixed names and the
        // `local` alias reach the route table under their normalized form.
        if let requested = requestedModelID(from: json),
           let route = passthroughProfileProvider?(requested) {
            // The body speaks Responses; an Anthropic upstream cannot read it.
            // Refusing here is the difference between a wrong-body forward and a
            // 400 that names the right endpoint.
            guard route.profile.wire == .responses else {
                let endpoint: String =
                    route.profile.wire == .anthropic
                    ? "/v1/messages" : "/v1/chat/completions"
                sendError(
                    "Model \"\(requested)\" is served by an "
                        + "\(route.profile.wire.rawValue) upstream; use \(endpoint)",
                    status: 400,
                    on: context.connection,
                    context: context)
                return
            }
            await handleResponsesPassthrough(
                json,
                route: route,
                headers: headers,
                context: context)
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

        let state = ResponsesStreamTurnState()
        defer {
            terminalizePendingInfoTurn(
                state.pendingInformationTurn, terminal: state.chatTurnTerminal, context: context)
        }
        defer {
            context.markGenerationFinished()
            context.finishLifecycle(
                success: state.isSuccess,
                failureReason: state.failureReason
            )
        }
        defer {
            if let ticket = state.admissionTicket {
                releaseGenerationAdmission(
                    ticket,
                    endpoint: "responses")
            }
        }

        guard
            let preparation = await prepareResponsesStream(
                json: json,
                headers: headers,
                parsed: parsed,
                context: context,
                state: state)
        else { return }

        let created =
            Int(Date().timeIntervalSince1970)

        let streamState =
            ResponsesStreamState(
                toolAddresses: parsed.toolAddresses,
                freeformNames: parsed.freeformToolNames)

        let toolCalls =
            Locked<[ParsedToolCall]>([])

        var responseHeaders =
            corsHeaders()

        responseHeaders["Content-Type"] =
            "text/event-stream; charset=utf-8"

        responseHeaders["Cache-Control"] =
            "no-cache, no-store, must-revalidate"

        responseHeaders["X-Accel-Buffering"] =
            "no"

        responseHeaders["X-Request-Id"] =
            context.requestId

        if let clientRequestId =
            context.clientRequestId {
            responseHeaders["X-Client-Request-Id"] =
                clientRequestId
        }

        guard sendResponse(
            status: 200,
            headers: responseHeaders,
            body: Data(),
            on: context.connection,
            context: context,
            close: false
        ) else {
            return
        }

        // Keeps the cold-prefill silent window alive; canceled when the handler closes.
        // makeEvent re-emits response.in_progress during silence: a real protocol event
        // with monotonic sequence and request snapshot; watchdog counts event silence.
        let progressResponseData = try? JSONSerialization.data(
            withJSONObject: makeInProgressResponse(
                responseId: parsed.responseId,
                created: created,
                json: json
            )
        )
        let heartbeat = startSSEHeartbeat(
            for: context,
            isActive: { !state.terminalNumbered.value },
            makeEvent: {
            guard
                let responseData = progressResponseData,
                !responseData.isEmpty
            else {
                return nil
            }
            let event =
                "{\"type\":\"response.in_progress\",\"sequence_number\":"
                + String(streamState.nextSequence())
                + ",\"response\":"
                + String(decoding: responseData, as: UTF8.self)
                + "}"
            return Data("data: ".utf8) + Data(event.utf8) + Data("\n\n".utf8)
        })
        state.heartbeat = heartbeat
        defer { heartbeat.cancel() }

        let initialResponse =
            makeInProgressResponse(
                responseId: parsed.responseId,
                created: created,
                json: json
            )

        let createdEvent: [String: Any] = [
            "type": "response.created",
            "sequence_number":
                streamState.nextSequence(),
            "response": initialResponse
        ]

        let progressEvent: [String: Any] = [
            "type": "response.in_progress",
            "sequence_number":
                streamState.nextSequence(),
            "response": initialResponse
        ]

        enqueueResponsesEvents(
            context: context,
            events: [
                createdEvent,
                progressEvent
            ],
            close: false
        )

        await executeResponsesStream(
            json: json,
            headers: headers,
            parsed: parsed,
            context: context,
            created: created,
            streamState: streamState,
            toolCalls: toolCalls,
            preparation: preparation,
            state: state)
    }

}
