import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Pure element-level digest rendering rules, lifted out of the HTTPServer
/// extension so they can be read and tested without an HTTP connection.
///
/// Every function here is a function of the values it is handed: no HTTPServer
/// state, no ES/IS database, no ledger, no logger, no process-wide switch.
/// The renderer in `HTTPServerDigestRendering.swift` decides *which* messages
/// are rewritten; this type holds the mechanical rules that produce the bytes.
enum TurnDigestRendering {

    /// Longest common prefix of two rendered-sha arrays, and the verdict it
    /// supports: `append` only when every previous message kept its bytes and
    /// the array did not shrink.
    static func renderedShape(
        previous: [String]?, current: [String]
    ) -> (lcp: Int, action: String) {
        guard let previous else { return (0, "first") }
        var lcp = 0
        while lcp < min(previous.count, current.count), previous[lcp] == current[lcp] {
            lcp += 1
        }
        return (lcp, lcp == previous.count && current.count >= previous.count
            ? "append" : "diverged")
    }

    /// Content after placing `prefix` in front of the element's own text.
    ///
    /// Every reader downstream (engine prompt, digest keys, render-shape hashes)
    /// reads `messageText`, which joins text parts and skips the rest, so the
    /// two shapes say exactly the same thing:
    /// `.string(prefix + "\n\n" + body)` and a part array led by one text part
    /// `prefix + "\n\n"`. The array keeps the client's own parts — an image part
    /// stays where it was — and the string stays a string.
    static func prefixingContent(_ content: JSONValue, with prefix: String) -> JSONValue {
        guard case .array(let parts) = content else {
            return .string(prefix + "\n\n" + content.messageText)
        }
        var out: [JSONValue] = [
            .object([
                "type": .string(textPartType(in: parts)),
                "text": .string(prefix + "\n\n"),
            ])
        ]
        out.append(contentsOf: parts)
        return .array(out)
    }

    /// The text-part type an array's own text parts use ("text", "input_text",
    /// "output_text"); "text" when the array has none.
    static func textPartType(in parts: [JSONValue]) -> String {
        for part in parts {
            guard let type = part.object?["type"]?.string else { continue }
            if type == "text" || type == "input_text" || type == "output_text" {
                return type
            }
        }
        return "text"
    }

    /// Content with its text replaced by `digest`: a string stays a string; a
    /// part array rewrites its first text part in place, drops the extra text
    /// parts and keeps every non-text part (image, document, …) where it is.
    /// A part array with no text part gets the digest as a leading text part.
    /// Nil when the content is neither a string nor an object-part array.
    static func substitutingElementContent(
        _ content: JSONValue, with digest: String
    ) -> JSONValue? {
        switch content {
        case .string:
            return .string(digest)
        case .array(let parts):
            var out: [JSONValue] = []
            var wrote = false
            for part in parts {
                guard let item = part.object else { return nil }
                // The same text-part set `CloudOutbound.isTextPart` and
                // `messageText` use: "text" (or no type) plus the Responses
                // spellings "input_text"/"output_text". A narrower check would
                // see the raw text through `messageText` but not treat the
                // part as text, prepending the digest beside the raw text
                // instead of replacing it.
                let type = item["type"]?.string
                let isText = type == nil
                    ? item["text"]?.string != nil
                    : (type == "text" || type == "input_text" || type == "output_text")
                if isText {
                    guard item["text"]?.string != nil else { return nil }
                    if !wrote {
                        var first = item
                        first["text"] = .string(digest)
                        out.append(.object(first))
                        wrote = true
                    }
                } else {
                    out.append(part)
                }
            }
            if !wrote {
                out.insert(
                    .object(["type": .string(textPartType(in: parts)), "text": .string(digest)]),
                    at: 0)
            }
            return .array(out)
        default:
            return nil
        }
    }

    /// Element-level substitution: string content is replaced directly, a part
    /// array merges its text parts into one digest text part.
    /// Counts, role, tool_calls, positions fixed; non-text parts stay.
    static func substitutingElementText(
        _ message: JSONValue, with digest: String
    ) -> JSONValue? {
        guard var object = message.object, let content = object["content"] else {
            return nil
        }
        guard let replaced = substitutingElementContent(content, with: digest) else {
            return nil
        }
        object["content"] = replaced
        return .object(object)
    }

    /// Element-key replacement: one mechanical summary per assistant/tool element,
    /// keyed by `sha256(role + 0x1e + sha256(text))`: a byte-identical resend leaves
    /// key and summary unchanged, so replacement is prefix stability, not an exception.
    ///
    /// The question and system are never rewritten: they anchor the stable prefix.
    /// Every assistant/tool element folds on the request that carries it: the prompt
    /// gets the digest, not the raw leg. The raw text is read from this request's
    /// array and fed to the digest function; nothing is retained between requests.
    /// Short elements are identity, so element count == summary count.
    static func elementKey(role: String, textSHA256: String) -> String {
        TurnDigestText.sourceSHA256(
            role + "\u{1e}" + textSHA256 + "\u{1e}v\(MechanicalDigest.version)")
    }

    /// Element keys that are actually summary-eligible in this request: assistant/tool,
    /// non-empty text. Rendering uses the same keys, so the two cannot diverge.
    static func elementKeys(in messages: [JSONValue]) -> Set<String> {
        var keys: Set<String> = []
        for message in messages {
            guard let role = message.object?["role"]?.string,
                  role == "assistant" || role == "tool" else { continue }
            let text = message.object?["content"]?.messageText ?? ""
            guard !text.isEmpty else { continue }
            keys.insert(elementKey(
                role: role, textSHA256: TurnDigestText.sourceSHA256(text)))
        }
        return keys
    }

    /// Already a digest: the turn header / pointer / brief the decision layer
    /// writes, or a summary this layer produced. Never folded twice.
    static func carriesDigest(_ text: String) -> Bool {
        text.hasPrefix("[Earlier turn ") || text.hasPrefix("[Compacted turns ")
            || text.hasPrefix("[元素摘要") || text.hasPrefix("[leg v")
    }

    /// Text an assistant/tool element carries after this layer's element fold.
    ///
    /// One rule, two callers: the renderer applies it to the client's echo on
    /// every request, and the engine commit applies it to the assistant reply
    /// it just produced. The fold is a pure function of the element text, so
    /// both sides land on the same bytes; storing the raw reply while the next
    /// request renders its digest made the two disagree at that index, which
    /// failed the continuity prefix gate and forced a full cold prefill
    /// (measured 2026-12-19 23:56:37, index 21: stored 335 chars, incoming
    /// digest 272 chars → `reuseMiss prefix=false`, 18,628-token cold prefill).
    static func foldedElementText(
        role: String, text: String, op: MechanicalDigest.Operation = .unknown
    ) -> String {
        guard !text.isEmpty, !carriesDigest(text) else { return text }
        let computed = TurnDigestText.elementDigest(role: role, text: text, op: op)
        guard !computed.isEmpty, computed != text else { return text }
        return computed
    }

    /// Rewrites `tool_calls[].function.arguments` in place. Ids, names, types and
    /// positions stay; only the argument text shrinks, exactly like content.
    static func substitutingToolArgs(
        _ message: JSONValue, digests: [String]
    ) -> JSONValue? {
        guard var object = message.object,
              case .array(let calls)? = object["tool_calls"],
              calls.count == digests.count
        else { return nil }
        var rebuilt: [JSONValue] = []
        rebuilt.reserveCapacity(calls.count)
        var changed = false
        for (call, digest) in zip(calls, digests) {
            guard !digest.isEmpty,
                  var callObject = call.object,
                  var function = callObject["function"]?.object,
                  let arguments = function["arguments"]?.string,
                  arguments != digest
            else { rebuilt.append(call); continue }
            function["arguments"] = .string(digest)
            callObject["function"] = .object(function)
            rebuilt.append(.object(callObject))
            changed = true
        }
        guard changed else { return nil }
        object["tool_calls"] = .array(rebuilt)
        return .object(object)
    }

    /// True when every message in `[from, to)` is a user message whose text is a
    /// client-injected preamble — the only gap material stale enough to replace.
    /// "Preamble" is structural: the block has nothing left after its envelope tags
    /// are stripped. No client name, no prefix table.
    static func isStaleEnvironmentGap(
        _ messages: [JSONValue], from: Int, to: Int
    ) -> Bool {
        guard from < to, from >= 0, to <= messages.count else { return false }
        return messages[from..<to].allSatisfy { message in
            guard message.object?["role"]?.string == "user" else { return false }
            let body = (message.object?["content"]?.messageText ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return InformationLoop.envelopeStripped(body).isEmpty
        }
    }

    /// What a substitution changed, measured on the client's own array. The
    /// invariant prefix is `[0, prefixEnd)`: those elements are byte-identical
    /// to what the client sent, so consecutive requests must report the same
    /// `prefix_sha`. `folded` counts rewritten elements; `kept` must equal the
    /// message count, because substitution never adds or removes one.
    static func digestSpanTraceLine(
        session: String,
        prefixEnd: Int,
        folded: Int,
        kept: Int,
        needIndex: Int,
        messages: [JSONValue],
        rendered: [JSONValue]? = nil
    ) -> String {
        let prefix = messages[..<min(max(prefixEnd, 0), messages.count)]
            .compactMap { $0.object?["content"]?.messageText }
        let chars = prefix.reduce(0) { $0 + $1.count }
        let sha = TurnDigestText.sourceSHA256(prefix.joined(separator: "\u{1e}"))
        // `prefix_sha` covers only the head we never touch. Whatever this
        // rendering rewrites needs its own reading, or "the prefix is stable"
        // says nothing about the bytes that changed. That span is
        // `[prefixEnd, prefixEnd + folded)` — the elements the fold replaced.
        // It must hash the same on every request until a checkpoint re-cuts it.
        // Widening it to `needIndex` or to the whole array only re-measures the
        // verbatim tail, which grows every turn.
        let out = rendered ?? messages
        let lo = min(max(prefixEnd, 0), out.count)
        let hi = min(max(prefixEnd + folded, lo), out.count)
        let outSha = TurnDigestText.sourceSHA256(
            out[lo..<hi]
                .compactMap { $0.object?["content"]?.messageText }
                .joined(separator: "\u{1e}"))
        // `prefix_chars`/`out_sha` measure the fold, not the saving. A span line
        // that cannot be read against the client's own size answers "did the head
        // stay put" but not "was it worth folding": the two totals below are the
        // same array before and after the rewrite, so their difference is the
        // fold's net effect on this request.
        let inChars = messages.reduce(0) {
            $0 + ($1.object?["content"]?.messageText ?? "").count
        }
        let outChars = out.reduce(0) {
            $0 + ($1.object?["content"]?.messageText ?? "").count
        }
        return "[DIGEST_SPAN] session=\(session)"
            + " span=in_place folded=\(folded) kept=\(kept) need=\(needIndex)"
            + " prefix_messages=\(prefix.count) prefix_chars=\(chars)"
            + " decision_in=\(inChars) decision_out=\(outChars)"
            + " prefix_sha=\(sha.prefix(16)) out_sha=\(outSha.prefix(16))"
    }
}
