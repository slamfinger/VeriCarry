import Foundation
import VeriCarryRuntimeContract

/// Presentation-only filter for streamed text. Tool-call parsing and generation
/// remain entirely in mlx-swift-lm.
/// One instance per stream, fed by the one task that decodes it; the mutable
/// buffer is never shared, which is the only reason the unchecked conformance
/// is sound.
///
/// Removal is textual: a complete tag string that the answer quotes as content
/// (a code sample, an explanation) is removed too — a stream-level filter has no
/// way to tell a control marker from a quoted one.
nonisolated final class StreamTokenFilter: @unchecked Sendable {
    private static let tags = [
        "<think>", "</think>", "<thought>", "</thought>",
        "<|start_of_think|>", "<|end_of_think|>",
        "<|thought|>", "<|end_of_thought|>",
        "<|im_start|>", "<|im_end|>", "<|endoftext|>",
        "<|assistant|>", "<|user|>", "<|system|>", "<|tool|>",
        "<|eot_id|>", "<|eom_id|>", "<|begin_of_text|>", "<|end_of_text|>",
        "<|start_header_id|>", "<|end_header_id|>"
    ]

    private static let thinkStartTags = [
        "<think>", "<thought>", "<|start_of_think|>", "<|thought|>"
    ]

    private static let thinkEndTags = [
        "</think>", "</thought>", "<|end_of_think|>", "<|end_of_thought|>"
    ]

    private static let maxPendingCharacters = 48

    private var buffer = ""
    private var pendingText = ""
    private var inThinking = false
    /// The fast path's tail that may still turn into a control tag.
    private var fastTail = ""
    private let disableThinking: Bool

    nonisolated init(disableThinking: Bool = false) {
        self.disableThinking = disableThinking
    }

    nonisolated func feed(_ text: String, onChunk: (String) -> Void) {
        guard !text.isEmpty else { return }

        // Fast path: when thinking is disabled there is no reason to retain
        // stream text between model chunks. This keeps TTFT and live rendering
        // independent of the presentation filter's safety buffer — only a tail
        // that can still become a control tag (`<thi` + `nk>`) is held back, so
        // ordinary text still goes out on the chunk it arrived in.
        if disableThinking {
            fastTail.append(contentsOf: text)
            let hold = Self.trailingTagHold(fastTail)
            let emitPart = hold.isEmpty
                ? fastTail : String(fastTail.dropLast(hold.count))
            fastTail = hold
            let cleaned = Self.sanitize(emitPart)
            if !cleaned.isEmpty {
                onChunk(cleaned)
            }
            return
        }

        buffer.append(contentsOf: text)
        emitAvailable(onChunk: onChunk, flush: false)
    }

    nonisolated func flush(onChunk: (String) -> Void) {
        if disableThinking {
            let cleaned = Self.sanitize(fastTail)
            fastTail = ""
            if !cleaned.isEmpty { onChunk(cleaned) }
            return
        }
        emitAvailable(onChunk: onChunk, flush: true)
    }

    /// The tail of `text` that may still grow into a control tag: a suffix
    /// starting at the last `<` that is a proper prefix of some tag. A complete
    /// tag returns "" because `sanitize` will remove it whole.
    private static nonisolated func trailingTagHold(_ text: String) -> String {
        guard let lt = text.lastIndex(of: "<") else { return "" }
        let suffix = String(text[lt...])
        guard suffix.count < maxTagCount, !tags.contains(suffix) else { return "" }
        return tags.contains { $0.hasPrefix(suffix) } ? suffix : ""
    }

    private static let maxTagCount = tags.map(\.count).max() ?? 0

    private nonisolated func emitAvailable(
        onChunk: (String) -> Void,
        flush: Bool
    ) {
        while !buffer.isEmpty {
            if inThinking {
                guard let end = Self.firstRange(
                    in: buffer,
                    tags: Self.thinkEndTags
                ) else {
                    if flush {
                        buffer = ""
                        pendingText = ""
                    } else if buffer.count > Self.maxPendingCharacters {
                        buffer = String(buffer.suffix(Self.maxPendingCharacters))
                    }
                    return
                }

                buffer = String(buffer[end.upperBound...])
                inThinking = false
                continue
            }

            if let start = Self.firstRange(
                in: buffer,
                tags: Self.thinkStartTags
            ) {
                let before = String(buffer[..<start.lowerBound])
                if !before.isEmpty {
                    pendingText.append(contentsOf: Self.sanitize(before))
                    emitPending(onChunk: onChunk, force: true)
                }
                buffer = String(buffer[start.upperBound...])
                inThinking = true
                continue
            }

            let holdback =
                Self.thinkStartTags.map(\.count).max() ?? 0

            if flush {
                pendingText.append(contentsOf: Self.sanitize(buffer))
                buffer = ""
                emitPending(onChunk: onChunk, force: true)
                return
            }

            guard buffer.count > holdback else {
                return
            }

            let outputCount = buffer.count - holdback
            let splitIndex = buffer.index(
                buffer.startIndex,
                offsetBy: outputCount
            )
            let output = String(buffer[..<splitIndex])
            buffer = String(buffer[splitIndex...])
            pendingText.append(contentsOf: Self.sanitize(output))
            emitPending(onChunk: onChunk, force: false)
        }
    }

    private nonisolated func emitPending(
        onChunk: (String) -> Void,
        force: Bool
    ) {
        guard !pendingText.isEmpty else { return }

        if force || pendingText.count >= Self.maxPendingCharacters {
            let output = pendingText
            pendingText = ""
            onChunk(output)
        }
    }

    private static nonisolated func firstRange(
        in text: String,
        tags: [String]
    ) -> Range<String.Index>? {
        tags.compactMap { text.range(of: $0) }
            .min { $0.lowerBound < $1.lowerBound }
    }

    private static nonisolated func sanitize(_ text: String) -> String {
        var result = text
        for tag in Self.tags {
            result = result.replacingOccurrences(of: tag, with: "")
        }
        return result
    }
}

/// Presentation-only filter for the assistant's streamed answer: drops the
/// model's leading ellipsis placeholder (`...` / `…`) that a local model emits
/// before a tool call when it has no prose to say.
///
/// Measured on Ornith 2026-12-19 23:56:17/21/36: `rawB=3`/`emitB=3` for "..."
/// and `"...\n\nThe ..."` — the stub is the model's own text, not content the
/// client should see. Only a standalone ellipsis line/paragraph at the very
/// start is dropped: a sentence that merely begins with "..." inline
/// ("...but this is wrong") is kept, and every answer whose first text is
/// ordinary prose passes through immediately (no extra TTFT holdback).
nonisolated final class AnswerPlaceholderFilter: @unchecked Sendable {
    private var buffer = ""
    private var passthrough = false
    private var strippedPlaceholder = false

    nonisolated init() {}

    nonisolated func feed(_ text: String, onChunk: (String) -> Void) {
        guard !text.isEmpty else { return }
        if passthrough {
            onChunk(text)
            return
        }
        buffer.append(contentsOf: text)
        drain(onChunk: onChunk, flush: false)
    }

    nonisolated func flush(onChunk: (String) -> Void) {
        drain(onChunk: onChunk, flush: true)
    }

    private nonisolated func drain(
        onChunk: (String) -> Void, flush: Bool
    ) {
        guard !buffer.isEmpty else { return }
        while true {
            // Whitespace inside the placeholder region is dropped too; before
            // any placeholder is stripped the buffer is still emitted verbatim.
            var start = buffer.startIndex
            while start < buffer.endIndex, buffer[start].isWhitespace {
                start = buffer.index(after: start)
            }
            if start == buffer.endIndex {
                if strippedPlaceholder || flush { buffer = "" }
                return
            }
            let first = buffer[start]
            if first != "." && first != "…" {
                emit(strippedPlaceholder ? String(buffer[start...]) : buffer,
                     onChunk: onChunk)
                return
            }
            // Candidate placeholder line: scan to the end of this line.
            var cursor = start
            var lineHasRealCharacter = false
            while cursor < buffer.endIndex, buffer[cursor] != "\n" {
                let ch = buffer[cursor]
                if ch == "." || ch == "…" || ch == " " || ch == "\t" || ch == "\r" {
                    cursor = buffer.index(after: cursor)
                } else {
                    lineHasRealCharacter = true
                    break
                }
            }
            if lineHasRealCharacter {
                emit(strippedPlaceholder ? String(buffer[start...]) : buffer,
                     onChunk: onChunk)
                return
            }
            if cursor == buffer.endIndex {
                // The line is not complete yet: wait for more bytes unless the
                // stream has ended.
                if !flush { return }
                let line = String(buffer[start...]).trimmingCharacters(in: .whitespaces)
                if Self.isPlaceholderToken(line) {
                    buffer = ""
                    return
                }
                emit(strippedPlaceholder ? String(buffer[start...]) : buffer,
                     onChunk: onChunk)
                return
            }
            // Newline: the line is complete.
            let line = String(buffer[start..<cursor]).trimmingCharacters(in: .whitespaces)
            if Self.isPlaceholderToken(line) {
                buffer = String(buffer[buffer.index(after: cursor)...])
                strippedPlaceholder = true
                continue
            }
            emit(strippedPlaceholder ? String(buffer[start...]) : buffer,
                 onChunk: onChunk)
            return
        }
    }

    private nonisolated func emit(_ text: String, onChunk: (String) -> Void) {
        buffer = ""
        passthrough = true
        if !text.isEmpty { onChunk(text) }
    }

    /// A standalone ellipsis token: `…` or at least three dots, nothing else.
    private static nonisolated func isPlaceholderToken(_ line: String) -> Bool {
        guard !line.isEmpty else { return false }
        var dots = 0
        var hasEllipsis = false
        for ch in line {
            if ch == "." { dots += 1 }
            else if ch == "…" { hasEllipsis = true }
            else { return false }
        }
        return hasEllipsis || dots >= 3
    }
}

nonisolated struct AgentExecutionKey: Hashable, Sendable {
    let agentId: String
    let sessionId: String
    let logicalBranchId: String

    init(agentId: String?, sessionId: String, logicalBranchId: String) throws {
        self.agentId = Self.normalize(agentId) ?? "default"
        guard let session = Self.normalize(sessionId) else {
            throw NativeMLXValidationError.invalidExecutionKey("sessionId cannot be empty")
        }
        guard let branch = Self.normalize(logicalBranchId) else {
            throw NativeMLXValidationError.invalidExecutionKey("logicalBranchId cannot be empty")
        }
        self.sessionId = session
        self.logicalBranchId = branch
    }

    /// A ChatSession owns KV for exactly one logical branch.
    ///
    /// Each segment is escaped before joining: a `/` inside an id would
    /// otherwise let `(a/b, c, d)` and `(a, b/c, d)` share the key `a/b/c/d`,
    /// and with it one session's KV.
    var storageKey: String {
        [agentId, sessionId, logicalBranchId]
            .map {
                $0.replacingOccurrences(of: "%", with: "%25")
                    .replacingOccurrences(of: "/", with: "%2F")
            }
            .joined(separator: "/")
    }

    /// Request-scoped one-shot sessions: HTTPServer.makeRequestScopedSessionId mints
    /// `<ns>-request:<uuid>` (openai-request:…, etc.) when the client supplies no
    /// session; by design they do not participate in cross-request KV reuse
    /// (HTTPServer Identity Resolution). Their live session has no future reader,
    /// so a later request does not adopt it.
    static func isRequestScopedSession(_ storageKey: String) -> Bool {
        storageKey.contains("-request:")
    }

    /// Compact trace label: the default agent is omitted and long session ids
    /// collapse to their last block, e.g. `9dc810/main`.
    var traceKey: String {
        let agent = agentId == "default" ? "" : "\(agentId)/"
        let suffix = sessionId.split(separator: "-").last.map(String.init) ?? sessionId
        let session = suffix.count > 6 ? String(suffix.suffix(6)) : suffix
        return "\(agent)\(session)/\(logicalBranchId)"
    }

    private static func normalize(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= 128 { return trimmed }

        let prefix = String(trimmed.prefix(64))
        let digest = NativeSHA256.hexDigest(Data(trimmed.utf8))
        return "\(prefix)_\(digest.prefix(16))"
    }

    static func resolve(agentId: String?, sessionId: String, logicalBranchId: String) throws -> AgentExecutionKey {
        try AgentExecutionKey(agentId: agentId, sessionId: sessionId, logicalBranchId: logicalBranchId)
    }
}
