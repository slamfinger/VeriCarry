import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// The managed llama.cpp engine speaks an OpenAI-compatible SSE wire. This
/// client is the single translation point between that wire and the contract
/// the protocol layer settles on (text, usage, termination), so a GGUF turn
/// runs through the same `HTTPServerChat` entry as an in-process MLX turn.
final class GGUFEngineClient: @unchecked Sendable {
    struct Endpoint: Sendable {
        let baseURL: URL
        let model: String
    }

    enum Failure: Error, LocalizedError {
        case nonHTTPResponse
        case upstream(status: Int, body: String)

        var errorDescription: String? {
            switch self {
            case .nonHTTPResponse:
                return "llama.cpp engine returned a non-HTTP response"
            case let .upstream(status, body):
                let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
                return "llama.cpp engine HTTP \(status)"
                    + (trimmed.isEmpty ? "" : ": \(trimmed.prefix(512))")
            }
        }
    }

    /// A fragmented tool call: id and name arrive once, arguments arrive in
    /// pieces. A tuple rather than a nested struct: Swift 6.1 on Windows and
    /// Linux asserts while walking a nested struct's implicit initializer in
    /// this async body.
    private typealias ToolDraft = (id: String, name: String, arguments: String)

    private let endpoint: Endpoint
    private let session: URLSession
    /// One in-flight generation. The dictionary key is a per-call token, not
    /// the request id: concurrent calls may carry the same client request id,
    /// and keying by it would let one call's `defer` remove the other's entry,
    /// so `cancelAll()` would never see (or drain) the overwritten one.
    private struct InFlight: Sendable {
        let requestId: String
        let task: Task<GenerationResult, Error>
    }

    private let tasks = Mutex<[UUID: InFlight]>([:])
    /// Same governance sink the MLX path records into: a tool call the named
    /// choice does not permit is rejected (and traced) instead of reaching the
    /// client.
    private let toolGovernance = ToolGovernance { line in
        RuntimeTraceLogger.shared.trace(line)
    }

    /// Requests currently streaming from the engine. The protocol layer's
    /// `isGenerating` signal — the health loop uses it to avoid probing a busy
    /// llama-server, whose `/health` answers 503 while a slot is active.
    var activeRequestCount: Int { tasks.withLock { $0.count } }

    init(endpoint: Endpoint) {
        self.endpoint = endpoint
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        // A cold prefill on a large GGUF can take minutes before the first
        // token; the client's own timeout is the cancel path, not this one.
        configuration.timeoutIntervalForRequest = 3600
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        session = URLSession(configuration: configuration)
    }

    func generate(
        requestId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult {
        // Tool-call echoes may arrive in later turns. Expire stale governance
        // observations before starting another generation, as the MLX path does.
        toolGovernance.pruneExpired()
        let task = Task<GenerationResult, Error> {
            try await self.stream(
                requestId: requestId, messages: messages, tools: tools, config: config,
                onChunk: onChunk, onToolCall: onToolCall, onReasoning: onReasoning)
        }
        let token = UUID()
        tasks.withLock { $0[token] = InFlight(requestId: requestId, task: task) }
        defer { tasks.withLock { $0[token] = nil } }

        do {
            // The protocol layer's own cancellation must also stop the engine
            // stream; `Task {}` does not inherit cancellation from its parent.
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            observeToolResults(messages: messages, requestId: requestId)
            return result
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
    }

    /// `function_call_output` ingestion for the tool messages of this request.
    /// The GGUF path is stateless and cannot tell a new tool result from a
    /// replayed history the way the MLX prefill boundary can, so it asks the
    /// governance to stay silent on ids that are not pending. The check and the
    /// transition happen under one lock inside `resultObserved`, so concurrent
    /// requests sharing the processor cannot interleave between them.
    private func observeToolResults(messages: [JSONValue], requestId: String) {
        for value in messages {
            guard case .object(let obj) = value,
                  (obj["role"]?.string ?? "").lowercased() == "tool",
                  let toolCallId = obj["tool_call_id"]?.string
            else { continue }
            let size = obj["content"]?.messageText.utf8.count
            toolGovernance.resultObserved(
                requestId: requestId,
                generationId: requestId,
                toolCallId: toolCallId,
                sizeBytes: size,
                silenceNonAwaitingObservations: true
            )
        }
    }

    /// Finalization scan, matching the MLX lifecycle: tool calls still pending
    /// when the runtime stops can no longer receive a late client result.
    func reportOrphans() {
        toolGovernance.reportOrphans(requestId: "finalize")
    }

    func cancel(requestId: String) {
        let matching = tasks.withLock { state -> [Task<GenerationResult, Error>] in
            let keys = state.filter { $0.value.requestId == requestId }.map(\.key)
            return keys.compactMap { state.removeValue(forKey: $0)?.task }
        }
        matching.forEach { $0.cancel() }
    }

    /// Cancels every in-flight generation and hands back the cancelled tasks so
    /// a finalizing caller can wait for their `defer` blocks before it reports
    /// orphans. The session stays usable: cancelling tasks is a per-request
    /// act and must not poison later requests. Teardown that will never reuse
    /// the client goes through `shutdown()`, which adds the invalidation.
    @discardableResult
    func cancelAll() -> [Task<GenerationResult, Error>] {
        let running = tasks.withLock { state -> [Task<GenerationResult, Error>] in
            let values = state.values.map(\.task)
            state.removeAll()
            return values
        }
        running.forEach { $0.cancel() }
        return running
    }

    /// Final teardown of the client: cancels every in-flight generation, hands
    /// back the cancelled tasks (so a finalizing caller can wait for their
    /// `defer` blocks before it reports orphans) and invalidates the session.
    /// Invalidation is what interrupts a request still waiting for connection
    /// setup or response headers — task cancellation alone is only observed at
    /// the stream's read checkpoint. After this call the client is spent; call
    /// `cancelAll()` instead when the client is meant to keep serving. (Off
    /// Apple the chunk collector owns its own session, so there the caller's
    /// deadline is what bounds the wait.)
    @discardableResult
    func shutdown() -> [Task<GenerationResult, Error>] {
        let running = cancelAll()
        session.invalidateAndCancel()
        return running
    }

    private func stream(
        requestId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult {
        var request = URLRequest(
            url: endpoint.baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 3600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try Self.requestBody(
            model: endpoint.model, messages: messages, tools: tools, config: config)

        let startedAt = Date()
        #if canImport(Darwin)
        let (bytes, response) = try await session.bytes(for: request)
        #else
        // `URLSession.bytes(for:)` is Apple-only; the chunks arrive through a
        // delegate and flatten to the same byte sequence the relay reads.
        let (chunks, response) = try await session.passthroughChunks(for: request)
        let bytes = ByteChunks(chunks: chunks)
        #endif
        guard let http = response as? HTTPURLResponse else {
            throw Failure.nonHTTPResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 4096 { break }
            }
            throw Failure.upstream(
                status: http.statusCode,
                body: String(decoding: body, as: UTF8.self))
        }

        var lineBuffer = Data()
        var text = ""
        var finishReason: String?
        var usage: (prompt: Int, generation: Int, cached: Int?)?
        var drafts: [Int: ToolDraft] = [:]
        var firstTokenAt: Date?

        for try await byte in bytes {
            if Task.isCancelled { throw CancellationError() }
            guard byte == UInt8(ascii: "\n") else {
                lineBuffer.append(byte)
                continue
            }
            let line = String(decoding: lineBuffer, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            lineBuffer.removeAll(keepingCapacity: true)
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst("data:".count)
                .trimmingCharacters(in: .whitespaces)
            if payload.isEmpty { continue }
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }

            if let rawUsage = event["usage"] as? [String: Any],
                let prompt = (rawUsage["prompt_tokens"] as? NSNumber)?.intValue,
                let generation = (rawUsage["completion_tokens"] as? NSNumber)?.intValue
            {
                let cachedDetails = rawUsage["prompt_tokens_details"] as? [String: Any]
                let cached = (cachedDetails?["cached_tokens"] as? NSNumber)?.intValue
                usage = (prompt, generation, cached)
            }

            guard let choice = (event["choices"] as? [[String: Any]])?.first else {
                continue
            }
            if let delta = choice["delta"] as? [String: Any] {
                if let content = delta["content"] as? String, !content.isEmpty {
                    if firstTokenAt == nil { firstTokenAt = Date() }
                    text += content
                    onChunk(content)
                }
                // llama.cpp surfaces preserved thinking on its own field. It
                // is forwarded as-is (the protocol layer decides retention);
                // it never becomes answer text here.
                if let reasoning = delta["reasoning_content"] as? String,
                    !reasoning.isEmpty {
                    onReasoning(reasoning)
                }
                if let calls = delta["tool_calls"] as? [[String: Any]] {
                    for call in calls {
                        let index = (call["index"] as? NSNumber)?.intValue ?? 0
                        var draft = drafts[index] ?? ("", "", "")
                        if let id = call["id"] as? String, !id.isEmpty {
                            draft.id = id
                        }
                        if let function = call["function"] as? [String: Any] {
                            if let name = function["name"] as? String, !name.isEmpty {
                                draft.name = name
                            }
                            if let arguments = function["arguments"] as? String {
                                draft.arguments += arguments
                            }
                        }
                        drafts[index] = draft
                    }
                }
            }
            if let reason = choice["finish_reason"] as? String {
                finishReason = reason
            }
        }
        if Task.isCancelled { throw CancellationError() }

        let ordered = drafts.sorted(by: { $0.key < $1.key })
        let emittedToolNames = ordered.map(\.value.name).filter { !$0.isEmpty }
        let toolChoice = config.toolChoice ?? ToolChoiceSelection(mode: .auto)
        guard toolChoice.isSatisfied(by: emittedToolNames) else {
            // llama.cpp enforces tool_choice in its tool grammar and prompt
            // hint; this is the same fail-closed contract the MLX path applies
            // in `NativeMLXFinalization`, so a template or parser that cannot
            // enforce it still never returns a contract-violating turn as an
            // ordinary answer.
            RuntimeTraceLogger.shared.trace(
                "[GGUF] toolChoiceNotSatisfied choice=\(toolChoice.wireName)"
                    + " toolCalls=\(emittedToolNames.count)")
            throw RuntError.toolChoiceNotSatisfied(
                "\(toolChoice.wireName) violated the tool-choice contract")
        }

        for (_, draft) in ordered where !draft.name.isEmpty {
            let callId = draft.id.isEmpty ? UUID().uuidString : draft.id
            toolGovernance.requested(
                requestId: requestId, generationId: requestId, toolCallId: callId,
                tool: draft.name, argumentsRaw: draft.arguments)
            guard toolChoice.deliversToolCall(named: draft.name) else {
                // `isSatisfied` above already refuses a call set outside the
                // choice; this applies the same delivery rule as the MLX path
                // and leaves a governance record.
                toolGovernance.rejected(
                    requestId: requestId, generationId: requestId, toolCallId: callId,
                    code: .policyDenied,
                    message: "tool_choice=\(toolChoice.wireName) does not permit this tool call")
                continue
            }
            toolGovernance.validated(
                requestId: requestId, generationId: requestId, toolCallId: callId)
            onToolCall(ParsedToolCall(
                id: callId,
                name: draft.name,
                arguments: Self.arguments(from: draft.arguments)))
        }

        let finishedAt = Date()
        let completion: GenerationCompletion
        switch finishReason {
        // "tool_calls" is a normal ending: the turn produced tool calls and the
        // protocol layer refuses settlement for it on that ground alone.
        case "stop", "tool_calls": completion = .complete
        case "length": completion = .capped
        default: completion = .unconfirmed
        }
        let usageReport: GenerationUsageReport? = usage.map { value in
            let seconds = finishedAt.timeIntervalSince(startedAt)
            let ttft = firstTokenAt.map { $0.timeIntervalSince(startedAt) }
            let decodeSeconds = max(0.001, seconds - (ttft ?? 0))
            return GenerationUsageReport(
                promptTokens: value.prompt,
                generationTokens: value.generation,
                cachedPromptTokens: value.cached,
                cacheEfficiency: value.prompt > 0
                    ? Double(value.cached ?? 0) / Double(value.prompt) : nil,
                ttftSeconds: ttft,
                tokensPerSecond: Double(value.generation) / decodeSeconds)
        }
        return GenerationResult(text: text, usage: usageReport, completion: completion)
    }

    private static func arguments(from raw: String) -> [String: JSONValue] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            let data = trimmed.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object.mapValues { JSONValue.any($0) }
    }

    private static func requestBody(
        model: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig
    ) throws -> Data {
        var body: [String: Any] = [
            "model": model,
            "messages": messages.map { $0.toAny() },
            "stream": true,
            "stream_options": ["include_usage": true],
            "cache_prompt": true,
            "temperature": config.temperature,
            "top_p": config.topP,
            "top_k": config.topK,
            "min_p": config.minP,
            "repeat_penalty": config.repeatPenalty,
            "presence_penalty": config.presencePenalty,
            "max_tokens": config.maxTokens,
        ]
        if let tools, !tools.isEmpty {
            body["tools"] = tools.map { $0.toAny() }
            // llama.cpp's OpenAI-compatible endpoint parses `tool_choice`
            // itself: the three string modes, and the Chat Completions named
            // form since ggml-org/llama.cpp#31564 (2026-11-25); #33394
            // (2026-12-22) added the prompt hint. Forwarding is all this client
            // does — the engine owns the enforcement (grammar + hint).
            if let selected = config.toolChoice,
                let wire = Self.toolChoiceWire(selected) {
                body["tool_choice"] = wire
            }
        }
        if config.disableThinking {
            body["chat_template_kwargs"] = ["enable_thinking": false]
        }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    /// The `tool_choice` payload llama.cpp's `/v1/chat/completions` accepts:
    /// the bare mode strings, or the OpenAI Chat Completions object form for
    /// a named function. Nil when the selection has no wire form (a named
    /// choice without a name), so the field is left out instead of sending a
    /// value the engine would reject with a 400.
    static func toolChoiceWire(_ selection: ToolChoiceSelection) -> Any? {
        switch selection.mode {
        case .auto, .none, .required:
            return selection.mode.rawValue
        case .function:
            guard let name = selection.functionName, !name.isEmpty else { return nil }
            return ["type": "function", "function": ["name": name]]
        }
    }
}
