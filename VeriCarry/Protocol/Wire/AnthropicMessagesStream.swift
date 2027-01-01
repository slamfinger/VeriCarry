import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Writes one local answer back in the Anthropic Messages SSE vocabulary.
///
/// The engine produces chat-shaped deltas (text now, a complete tool call when it
/// decides to call one). Anthropic wants numbered content blocks: a text block is
/// opened on the first delta and closed before a tool block, and every tool block
/// carries its whole JSON input as one `input_json_delta`. This type owns only that
/// ordering; it does not generate, settle or touch the connection.
nonisolated struct AnthropicStreamEncoder {
    let modelID: String
    let messageID: String

    private var started = false
    private var nextIndex = 0
    private var openBlock: OpenBlock?
    private(set) var hadToolCall = false
    /// Set when a frame could not be encoded. The stream has already been sent
    /// an error event by then; no further frames may be written.
    private(set) var encodeFailed = false
    #if DEBUG
    /// Test hook: frame contents are plain strings, so a real encode failure
    /// cannot be produced; tests use this to take the failure path.
    private var failNextFrame = false

    mutating func failNextFrameForTesting() {
        failNextFrame = true
    }

    /// Test hook for the host's failure branch: the streaming answer path
    /// builds its own encoder, so a test cannot reach the instance hook. Set
    /// before the request; the next encoder created consumes it.
    private static let nextCreatedEncoderFails = Locked(false)

    static func failNextCreatedEncoderFrameForTesting() {
        nextCreatedEncoderFails.set(true)
    }

    /// Clears a pending failure (a test whose request never built an encoder
    /// leaves the flag set, which would hit the next test's first encoder).
    static func resetCreatedEncoderFrameFailureForTesting() {
        nextCreatedEncoderFails.set(false)
    }

    private static func consumeNextCreatedEncoderFailure() -> Bool {
        nextCreatedEncoderFails.mutateReturning { pending in
            defer { pending = false }
            return pending
        }
    }
    #endif

    private enum OpenBlock {
        case text(Int)
    }

    init(modelID: String, messageID: String) {
        self.modelID = modelID
        self.messageID = messageID
        #if DEBUG
        if Self.consumeNextCreatedEncoderFailure() {
            failNextFrame = true
        }
        #endif
    }

    /// `inputTokens` is the prompt count. A local generation reports it only
    /// when it ends, so the streaming local path can only say 0 here; the
    /// whole-body path carries the real count (`AnthropicMessageBody`).
    ///
    /// `messageExtra` rides on the `message` object itself — the zero-call
    /// reuse puts its `vericarry` block there, the same place the non-streaming
    /// body carries it.
    mutating func start(
        inputTokens: Int = 0, messageExtra: [String: Any] = [:]
    ) -> Data {
        guard !started else { return Data() }
        started = true
        var message: [String: Any] = [
            "id": messageID,
            "type": "message",
            "role": "assistant",
            "model": modelID,
            "content": [],
            "stop_reason": NSNull(),
            "stop_sequence": NSNull(),
            "usage": ["input_tokens": inputTokens, "output_tokens": 0],
        ]
        for (key, value) in messageExtra { message[key] = value }
        return frame("message_start", [
            "type": "message_start",
            "message": message,
        ])
    }

    mutating func text(_ delta: String) -> Data {
        guard !delta.isEmpty else { return Data() }
        var out = openingIfNeeded()
        if openBlock == nil {
            let index = nextIndex
            nextIndex += 1
            openBlock = .text(index)
            out.append(frame("content_block_start", [
                "type": "content_block_start",
                "index": index,
                "content_block": ["type": "text", "text": ""],
            ]))
        }
        guard case .text(let index)? = openBlock else { return out }
        out.append(frame("content_block_delta", [
            "type": "content_block_delta",
            "index": index,
            "delta": ["type": "text_delta", "text": delta],
        ]))
        return out
    }

    mutating func toolCall(_ call: ParsedToolCall) -> Data {
        var out = openingIfNeeded()
        out.append(closeOpenBlock())
        let index = nextIndex
        nextIndex += 1
        out.append(frame("content_block_start", [
            "type": "content_block_start",
            "index": index,
            "content_block": [
                "type": "tool_use",
                "id": call.id,
                "name": call.name,
                "input": [:],
            ],
        ]))
        out.append(frame("content_block_delta", [
            "type": "content_block_delta",
            "index": index,
            "delta": ["type": "input_json_delta", "partial_json": call.argumentsJSON],
        ]))
        out.append(frame("content_block_stop", [
            "type": "content_block_stop",
            "index": index,
        ]))
        hadToolCall = true
        return out
    }

    mutating func finish(stopReason: String?, outputTokens: Int) -> Data {
        var out = openingIfNeeded()
        out.append(closeOpenBlock())
        out.append(frame("message_delta", [
            "type": "message_delta",
            "delta": [
                "stop_reason": stopReason ?? (hadToolCall ? "tool_use" : "end_turn"),
                "stop_sequence": NSNull(),
            ],
            "usage": ["output_tokens": outputTokens],
        ]))
        out.append(frame("message_stop", ["type": "message_stop"]))
        return out
    }

    /// A watchdog that counts event silence needs a real protocol event.
    static func pingEvent() -> Data {
        anthropicFrame("ping", ["type": "ping"]) ?? Data()
    }

    static func errorEvent(_ type: String, _ message: String) -> Data {
        anthropicFrame("error", [
            "type": "error",
            "error": ["type": type, "message": message],
        ]) ?? Data(
            "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"error frame encode failed\"}}\n\n"
                .utf8)
    }

    private mutating func openingIfNeeded() -> Data {
        started ? Data() : start()
    }

    private mutating func closeOpenBlock() -> Data {
        guard case .text(let index)? = openBlock else { return Data() }
        openBlock = nil
        return frame("content_block_stop", [
            "type": "content_block_stop",
            "index": index,
        ])
    }

    /// One frame for this encoder. A frame that cannot be encoded is never
    /// dropped silently: the client gets an Anthropic error event and the
    /// encoder refuses to write anything after it.
    private mutating func frame(_ type: String, _ object: [String: Any]) -> Data {
        guard !encodeFailed else { return Data() }
        #if DEBUG
        if failNextFrame {
            failNextFrame = false
            encodeFailed = true
            RuntimeTraceLogger.shared.trace(
                "[ANTHROPIC_FRAME_ENCODE_FAILED] event=\(type) injected")
            return Self.errorEvent("api_error", "frame encode failed")
        }
        #endif
        guard let out = anthropicFrame(type, object) else {
            encodeFailed = true
            return Self.errorEvent("api_error", "frame encode failed")
        }
        return out
    }
}

nonisolated private func anthropicFrame(_ type: String, _ object: [String: Any]) -> Data? {
    let data: Data
    do {
        data = try JSONSerialization.data(withJSONObject: object)
    } catch {
        RuntimeTraceLogger.shared.trace(
            "[ANTHROPIC_FRAME_ENCODE_FAILED] event=\(type) \(error)")
        return nil
    }
    var out = Data("event: \(type)\ndata: ".utf8)
    out.append(data)
    out.append(contentsOf: "\n\n".utf8)
    return out
}

/// Anthropic's own word for how a turn ended, from the completion verdict.
///
/// Only `.complete` may say `end_turn`; a budget-capped answer says
/// `max_tokens` (Anthropic's code for "did not finish"). Anthropic has no code
/// for a cancelled or unconfirmed generation, and neither may borrow
/// `end_turn` (a client would read the answer as complete) or `max_tokens` (a
/// cause that did not happen): `normal` returns nil there and the caller ends
/// with an error event / an api_error instead of a finished message.
nonisolated enum AnthropicStopReason {
    static func normal(_ completion: GenerationCompletion) -> String? {
        switch completion {
        case .complete: return "end_turn"
        case .capped: return "max_tokens"
        case .cancelled, .unconfirmed: return nil
        }
    }

    /// The name an unfinished turn carries in the error it ends with.
    static func unnamed(_ completion: GenerationCompletion) -> String {
        completion.incompleteReason ?? "generation_incomplete"
    }
}

/// The non-streaming counterpart: one message object built from the same facts.
nonisolated enum AnthropicMessageBody {
    static func message(
        modelID: String,
        messageID: String,
        text: String,
        toolCalls: [ParsedToolCall],
        stopReason: String,
        promptTokens: Int?,
        outputTokens: Int?
    ) -> [String: Any] {
        var content: [[String: Any]] = []
        if !text.isEmpty {
            content.append(["type": "text", "text": text])
        }
        for call in toolCalls {
            let input =
                (try? JSONSerialization.jsonObject(
                    with: Data(call.argumentsJSON.utf8))) ?? [:]
            content.append([
                "type": "tool_use",
                "id": call.id,
                "name": call.name,
                "input": input,
            ])
        }
        return [
            "id": messageID,
            "type": "message",
            "role": "assistant",
            "model": modelID,
            "content": content,
            "stop_reason": stopReason,
            "stop_sequence": NSNull(),
            "usage": [
                "input_tokens": promptTokens ?? 0,
                "output_tokens": outputTokens ?? 0,
            ],
        ]
    }
}
