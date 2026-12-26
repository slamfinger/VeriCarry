import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sends the request body it is handed to an upstream that speaks the same wire
/// and writes the upstream's bytes back unchanged. The request body is the
/// client's own with the host's render written back onto it (`CloudOutbound`);
/// nothing of the response is re-encoded: the only things this layer reads are
/// the facts the ledger needs — which output items the model produced, and
/// whether the response reached a terminal state.
///
/// This exists because a provider that answers `/responses` natively must not be
/// decoded into an internal shape and re-encoded as Chat Completions first; every
/// re-encode is a place to lose a field (custom tools, advisory parameters).
nonisolated enum ResponsesPassthrough {
    /// Which SSE vocabulary the relay reads for its ledger. The bytes are always
    /// forwarded unchanged; the dialect only decides how a text delta and a tool
    /// call are recognised.
    enum Dialect: Sendable {
        case responses
        case anthropic
        case chat
    }

    struct Summary: Sendable {
        var text = ""
        var toolCalls: [ParsedToolCall] = []
        var finished = false
        var incompleteReason: String?
        /// Set when the upstream reported an in-stream error event.
        var errorMessage: String?

        // Anthropic tool_use blocks arrive as an id/name header followed by
        // partial JSON deltas, so they are assembled here until block_stop.
        fileprivate var pendingTools: [Int: (id: String, name: String, json: String)] = [:]
        // Chat tool calls are also fragmented: id/name first, argument text after.
        fileprivate var pendingChatTools: [Int: (id: String, name: String, json: String)] = [:]
    }

    enum Failure: Error, Equatable {
        /// The provider's own refusal, carried with its body: a rewritten status
        /// hides the field, model, or quota the provider named.
        case upstreamStatus(Int, Data)
    }

    /// Streams `request` upstream and hands every raw chunk to `forward`.
    /// `onTextDelta` / `onToolCall` fire from the same parsed events, so the caller
    /// can settle and write the ledger without holding the answer in the byte path.
    static func relay(
        request: URLRequest,
        session: URLSession = .shared,
        dialect: Dialect = .responses,
        forward: @escaping @Sendable (Data) -> Void,
        onTextDelta: @escaping @Sendable (String) -> Void = { _ in },
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void = { _ in }
    ) async throws -> Summary {
        #if canImport(Darwin)
        let (bytes, response) = try await session.bytes(for: request)
        return try await drain(
            bytes, response: response, dialect: dialect,
            forward: forward, onTextDelta: onTextDelta, onToolCall: onToolCall)
        #else
        // `URLSession.bytes(for:)` is Apple-only; the chunks arrive through a
        // delegate so the relay still forwards as it reads.
        let (chunks, response) = try await session.passthroughChunks(for: request)
        return try await drain(
            ByteChunks(chunks: chunks), response: response, dialect: dialect,
            forward: forward, onTextDelta: onTextDelta, onToolCall: onToolCall)
        #endif
    }

    private static func drain<S: AsyncSequence>(
        _ source: S,
        response: URLResponse,
        dialect: Dialect,
        forward: @escaping @Sendable (Data) -> Void,
        onTextDelta: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void
    ) async throws -> Summary where S.Element == UInt8 {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var body = Data()
            for try await byte in source {
                body.append(byte)
                if body.count >= 64 * 1024 { break }
            }
            throw Failure.upstreamStatus(http.statusCode, body)
        }

        var summary = Summary()
        var line = Data()
        for try await byte in source {
            line.append(byte)
            guard byte == 0x0A else { continue }
            forward(line)
            consume(
                line: line, dialect: dialect,
                into: &summary, onTextDelta: onTextDelta, onToolCall: onToolCall)
            line.removeAll(keepingCapacity: true)
        }
        // A stream that ends without its trailing newline still has one last line.
        if !line.isEmpty {
            forward(line)
            consume(
                line: line, dialect: dialect,
                into: &summary, onTextDelta: onTextDelta, onToolCall: onToolCall)
        }
        flushPendingTools(into: &summary, onToolCall: onToolCall)
        flushPendingChatTools(into: &summary, onToolCall: onToolCall)
        return summary
    }

    private static func consume(
        line: Data,
        dialect: Dialect,
        into summary: inout Summary,
        onTextDelta: @Sendable (String) -> Void,
        onToolCall: @Sendable (ParsedToolCall) -> Void
    ) {
        guard let text = String(data: line, encoding: .utf8) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // `event:` lines carry the same type as the payload; either is fine to skip.
        guard trimmed.hasPrefix("data:") else { return }
        let payload = trimmed.dropFirst("data:".count)
            .trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" {
            if dialect == .chat { summary.finished = true }
            return
        }
        guard let data = payload.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        // Chat events carry no `type` field; their dialect reads `choices` instead.
        if dialect == .chat {
            consumeChat(
                event: event,
                into: &summary, onTextDelta: onTextDelta, onToolCall: onToolCall)
            return
        }
        guard let type = event["type"] as? String else { return }
        if dialect == .anthropic {
            consumeAnthropic(
                type: type, event: event,
                into: &summary, onTextDelta: onTextDelta, onToolCall: onToolCall)
            return
        }

        switch type {
        case "response.output_text.delta":
            guard let delta = event["delta"] as? String, !delta.isEmpty else { return }
            summary.text += delta
            onTextDelta(delta)

        case "response.output_item.done":
            guard let item = event["item"] as? [String: Any],
                  let call = toolCall(from: item)
            else { return }
            summary.toolCalls.append(call)
            onToolCall(call)

        case "response.completed":
            summary.finished = true

        case "response.incomplete":
            summary.finished = true
            summary.incompleteReason = (event["response"] as? [String: Any])
                .flatMap { $0["incomplete_details"] as? [String: Any] }
                .flatMap { $0["reason"] as? String }

        default:
            break
        }
    }

    /// Chat Completions events: a delta carries text, tool calls arrive as
    /// fragments keyed by `index`, and `finish_reason` (or `[DONE]`) ends it.
    private static func consumeChat(
        event: [String: Any],
        into summary: inout Summary,
        onTextDelta: @Sendable (String) -> Void,
        onToolCall: @Sendable (ParsedToolCall) -> Void
    ) {
        if let error = event["error"] as? [String: Any] {
            summary.errorMessage = error["message"] as? String
            return
        }
        guard let choice = (event["choices"] as? [[String: Any]])?.first else { return }
        if let delta = choice["delta"] as? [String: Any] {
            if let content = delta["content"] as? String, !content.isEmpty {
                summary.text += content
                onTextDelta(content)
            }
            for raw in delta["tool_calls"] as? [[String: Any]] ?? [] {
                guard let index = raw["index"] as? Int else { continue }
                var pending = summary.pendingChatTools[index] ?? (id: "", name: "", json: "")
                if let id = raw["id"] as? String { pending.id = id }
                if let function = raw["function"] as? [String: Any] {
                    if let name = function["name"] as? String { pending.name = name }
                    if let arguments = function["arguments"] as? String {
                        pending.json += arguments
                    }
                }
                summary.pendingChatTools[index] = pending
            }
        }
        if choice["finish_reason"] is String {
            summary.finished = true
        }
    }

    /// Chat fragments end at the finish event, not at a per-call stop event, so
    /// every pending call is flushed once the stream ends.
    private static func flushPendingChatTools(
        into summary: inout Summary,
        onToolCall: @Sendable (ParsedToolCall) -> Void
    ) {
        for index in summary.pendingChatTools.keys.sorted() {
            guard let pending = summary.pendingChatTools[index], !pending.name.isEmpty
            else { continue }
            let call = toolCallFromFragments(id: pending.id, name: pending.name, json: pending.json)
            summary.toolCalls.append(call)
            onToolCall(call)
        }
        summary.pendingChatTools.removeAll()
    }

    /// Anthropic Messages events: text is a delta, a tool call is a header plus
    /// partial-JSON deltas, and `message_stop` is the only terminal signal.
    private static func consumeAnthropic(
        type: String,
        event: [String: Any],
        into summary: inout Summary,
        onTextDelta: @Sendable (String) -> Void,
        onToolCall: @Sendable (ParsedToolCall) -> Void
    ) {
        switch type {
        case "content_block_start":
            guard let index = event["index"] as? Int,
                  let block = event["content_block"] as? [String: Any],
                  block["type"] as? String == "tool_use",
                  let id = block["id"] as? String,
                  let name = block["name"] as? String
            else { return }
            summary.pendingTools[index] = (id, name, "")

        case "content_block_delta":
            guard let index = event["index"] as? Int,
                  let delta = event["delta"] as? [String: Any],
                  let deltaType = delta["type"] as? String
            else { return }
            switch deltaType {
            case "text_delta":
                guard let text = delta["text"] as? String, !text.isEmpty else { return }
                summary.text += text
                onTextDelta(text)
            case "input_json_delta":
                guard let partial = delta["partial_json"] as? String,
                      var pending = summary.pendingTools[index]
                else { return }
                pending.json += partial
                summary.pendingTools[index] = pending
            default:
                break
            }

        case "content_block_stop":
            guard let index = event["index"] as? Int,
                  let pending = summary.pendingTools.removeValue(forKey: index)
            else { return }
            let call = toolCallFromFragments(id: pending.id, name: pending.name, json: pending.json)
            summary.toolCalls.append(call)
            onToolCall(call)

        case "message_delta":
            if let delta = event["delta"] as? [String: Any],
               delta["stop_reason"] is String {
                summary.finished = true
            }

        case "message_stop":
            summary.finished = true

        case "error":
            summary.errorMessage =
                (event["error"] as? [String: Any])?["message"] as? String

        default:
            break
        }
    }

    /// A block whose stop event never arrived still names a call the model made;
    /// dropping it would settle a turn with fewer tools than it produced.
    private static func flushPendingTools(
        into summary: inout Summary,
        onToolCall: @Sendable (ParsedToolCall) -> Void
    ) {
        for index in summary.pendingTools.keys.sorted() {
            guard let pending = summary.pendingTools[index] else { continue }
            let call = toolCallFromFragments(id: pending.id, name: pending.name, json: pending.json)
            summary.toolCalls.append(call)
            onToolCall(call)
        }
        summary.pendingTools.removeAll()
    }

    private static func toolCallFromFragments(id: String, name: String, json: String) -> ParsedToolCall {
        let arguments =
            (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        return ParsedToolCall(
            id: id, name: name,
            arguments: (arguments ?? [:]).mapValues(JSONValue.any))
    }

    /// Non-streaming Anthropic body: the whole message is already JSON, so the
    /// same ledger facts are read from `content` instead of from events.
    static func summarizeAnthropicBody(_ data: Data) -> Summary {
        var summary = Summary()
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return summary }
        if let content = message["content"] as? [[String: Any]] {
            for block in content {
                switch block["type"] as? String {
                case "text":
                    summary.text += block["text"] as? String ?? ""
                case "tool_use":
                    guard let id = block["id"] as? String,
                          let name = block["name"] as? String
                    else { continue }
                    let json = (try? JSONSerialization.data(
                        withJSONObject: block["input"] ?? [:])) ?? Data("{}".utf8)
                    summary.toolCalls.append(toolCallFromFragments(
                        id: id, name: name,
                        json: String(decoding: json, as: UTF8.self)))
                default:
                    break
                }
            }
        }
        summary.finished = (message["stop_reason"] as? String) != nil
        return summary
    }

    /// Non-streaming chat body: text and tool calls in `choices[0].message`.
    static func summarizeChatBody(_ data: Data) -> Summary {
        var summary = Summary()
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choice = (root["choices"] as? [[String: Any]])?.first
        else { return summary }
        if let message = choice["message"] as? [String: Any] {
            summary.text = message["content"] as? String ?? ""
            for raw in message["tool_calls"] as? [[String: Any]] ?? [] {
                guard let id = raw["id"] as? String,
                      let function = raw["function"] as? [String: Any],
                      let name = function["name"] as? String
                else { continue }
                summary.toolCalls.append(toolCallFromFragments(
                    id: id, name: name,
                    json: function["arguments"] as? String ?? "{}"))
            }
        }
        summary.finished = (choice["finish_reason"] as? String) != nil
        return summary
    }

    /// Non-streaming Responses body: `output` already holds the same items the
    /// streaming events build, so the ledger reads them directly.
    static func summarizeResponsesBody(_ data: Data) -> Summary {
        var summary = Summary()
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return summary }
        for item in root["output"] as? [[String: Any]] ?? [] {
            if (item["type"] as? String) == "message" {
                for block in item["content"] as? [[String: Any]] ?? []
                where (block["type"] as? String) == "output_text" {
                    summary.text += block["text"] as? String ?? ""
                }
                continue
            }
            if let call = toolCall(from: item) {
                summary.toolCalls.append(call)
            }
        }
        switch root["status"] as? String {
        case "completed", "incomplete": summary.finished = true
        default: break
        }
        return summary
    }

    /// Both shapes share one ledger row: a freeform tool carries `input` text, a
    /// function tool carries `arguments` JSON. Neither is interpreted here.
    private static func toolCall(from item: [String: Any]) -> ParsedToolCall? {
        guard let type = item["type"] as? String else { return nil }
        let id = item["call_id"] as? String ?? item["id"] as? String ?? ""
        switch type {
        case "custom_tool_call":
            guard let name = item["name"] as? String else { return nil }
            return ParsedToolCall(
                id: id, name: name,
                arguments: ["input": .string(item["input"] as? String ?? "")])
        case "function_call":
            guard let name = item["name"] as? String else { return nil }
            let raw = item["arguments"] as? String ?? "{}"
            let parsed = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)))
                as? [String: Any] ?? [:]
            return ParsedToolCall(
                id: id, name: name,
                arguments: parsed.mapValues(JSONValue.any))
        default:
            return nil
        }
    }
}

#if !canImport(Darwin)
extension URLSession {
    /// `bytes(for:)` is absent outside Apple Foundation. The same chunks arrive
    /// through a delegate, so a passthrough relay still forwards as it reads.
    func passthroughChunks(for request: URLRequest) async throws
        -> (AsyncThrowingStream<Data, Error>, URLResponse) {
        let collector = PassthroughChunkCollector(configuration: configuration)
        let chunks = collector.start(request)
        do {
            return (chunks, try await collector.response())
        } catch {
            collector.cancel()
            throw error
        }
    }
}

/// Flattens the delegate's chunk stream into bytes without an async hop per
/// byte: the relay's line scanner is written against `S.Element == UInt8`.
struct ByteChunks: AsyncSequence {
    typealias Element = UInt8
    let chunks: AsyncThrowingStream<Data, Error>

    struct Iterator: AsyncIteratorProtocol {
        var inner: AsyncThrowingStream<Data, Error>.AsyncIterator
        var buffered = Data()
        var offset = 0

        mutating func next() async throws -> UInt8? {
            while offset >= buffered.count {
                guard let chunk = try await inner.next() else { return nil }
                buffered = chunk
                offset = 0
            }
            let byte = buffered[buffered.index(buffered.startIndex, offsetBy: offset)]
            offset += 1
            return byte
        }
    }

    func makeAsyncIterator() -> Iterator { Iterator(inner: chunks.makeAsyncIterator()) }
}

/// Turns a data task back into a chunk sequence: the response header is awaited
/// before the first chunk, because the relay decides from the status whether it
/// copies the body or turns it into a failure.
private final class PassthroughChunkCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var response: URLResponse?
    private var failure: Error?
    private var responseWaiter: CheckedContinuation<URLResponse, Error>?
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?

    init(configuration: URLSessionConfiguration) {
        super.init()
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func start(_ request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        let (chunks, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        self.continuation = continuation
        continuation.onTermination = { [weak self] _ in self?.cancel() }
        let task = session?.dataTask(with: request)
        self.task = task
        task?.resume()
        return chunks
    }

    func response() async throws -> URLResponse {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let response {
                lock.unlock()
                continuation.resume(returning: response)
            } else if let failure {
                lock.unlock()
                continuation.resume(throwing: failure)
            } else {
                responseWaiter = continuation
                lock.unlock()
            }
        }
    }

    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        self.response = response
        let waiter = responseWaiter
        responseWaiter = nil
        lock.unlock()
        waiter?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        continuation?.yield(data)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
    ) {
        lock.lock()
        let waiter = responseWaiter
        responseWaiter = nil
        if let error { failure = error }
        let continuation = self.continuation
        self.continuation = nil
        let session = self.session
        self.session = nil
        lock.unlock()
        if let waiter { waiter.resume(throwing: error ?? URLError(.badServerResponse)) }
        if let error {
            continuation?.finish(throwing: error)
        } else {
            continuation?.finish()
        }
        session?.finishTasksAndInvalidate()
    }
}
#endif
