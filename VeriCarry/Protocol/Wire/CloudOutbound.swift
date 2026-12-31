import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Which wire a cloud request speaks.
enum CloudOutboundWire: Equatable {
    case chat
    case responses
    case anthropic

    var name: String {
        switch self {
        case .chat: return "chat"
        case .responses: return "responses"
        case .anthropic: return "anthropic"
        }
    }

    /// The wire's system slot, for the consumption contract.
    var contractWire: ConsumptionContractWire {
        switch self {
        case .chat: return .chat
        case .responses: return .responses
        case .anthropic: return .anthropic
        }
    }
}

/// Where one element of the rendered chat-form array lives in the client's own
/// request.
///
/// The renderer (`HTTPServer.renderInformationTurn`) rewrites the TEXT of the
/// elements it covers (contract, IS block, digest substitution, folded tool
/// legs) and never deletes, re-roles or reorders one; the only structural
/// change it can make is appending the IS block when the conversation has no
/// user element to carry it. That is what makes a slot list enough to write the
/// rendered text back onto the client's own items without rebuilding their wire
/// shape.
enum CloudOutboundSlot: Equatable {
    /// The wire's top-level system text: Responses `instructions`, Anthropic
    /// `system`.
    case system
    /// The whole `input` when a Responses body sends it as a plain string.
    case inputString
    /// The j-th entry of the client's own message array.
    case message(Int)
    /// A Responses tool-call item (`function_call`, `custom_tool_call`): its text
    /// is the arguments string, never `content`.
    case toolCall(Int)
    /// A Responses tool-output item (`function_call_output`,
    /// `custom_tool_call_output`): its text is `output`.
    case toolOutput(Int)
    /// The b-th content block of the client's j-th Anthropic message — the
    /// `tool_result` leg the adapter folds into a chat-form tool message.
    case block(message: Int, block: Int)
}

/// What the host's render wrote onto the client's request: the body to send
/// upstream and one trace line describing it (`nil` when nothing changed).
struct CloudOutboundApplied {
    let body: [String: Any]
    let trace: String?
}

/// The client's cloud request plus the chat-form message array the host renders.
///
/// The client's request is the base — its wire, message order, tool types and
/// provider fields are the client's own. The wire that parsed the request hands
/// the host the same message list its adapter read; the host renders that list
/// in place (consumption contract, IS block, digest substitution, folded tool
/// legs); `applying` then writes the rendered text back onto the client's own
/// items, touching only the fields whose text actually changed. Everything the
/// renderer does not model — a reasoning item, an Anthropic `cache_control` or
/// `thinking` block, a multimodal part, a tool call's arguments that are still
/// JSON — stays exactly as the client sent it.
struct CloudOutbound {
    /// The client's request as it arrived at VeriCarry.
    let body: [String: Any]
    /// Chat-form array handed to the host renderer; one element per slot.
    let messages: [JSONValue]
    /// Which client item each element of `messages` came from.
    let slots: [CloudOutboundSlot]
    /// Which wire this body speaks.
    let wire: CloudOutboundWire
}

// MARK: - Builders

extension CloudOutbound {
    /// Chat Completions: the wire message array is already the chat form, so the
    /// rendered array maps back one to one.
    static func chat(json: [String: Any], messages: [JSONValue]) -> CloudOutbound {
        let slots = messages.indices.map { CloudOutboundSlot.message($0) }
        return CloudOutbound(body: json, messages: messages, slots: slots, wire: .chat)
    }

    /// Responses: `instructions` is the leading system slot (when the adapter
    /// built one from it), then one slot per `input` item the adapter models.
    /// An opaque item (reasoning payload, host tool call, …) holds a position in
    /// the IR but is not rendered, so it carries no slot.
    ///
    /// A request whose `previous_response_id` resolved to a stored parent carries
    /// the parent's history in `canonicalMessages` while the client's `input`
    /// holds only this turn's items; the upstream appends the parent itself. The
    /// slot list then names fewer slots than the render has elements, and
    /// `applying` fails closed instead of writing a merged render into this
    /// request.
    static func responses(json: [String: Any], parsed: ResponsesParsedRequest) -> CloudOutbound {
        let slots = parsed.parent == nil
            ? Self.responsesSlots(
                input: json["input"],
                instructions: json["instructions"] as? String)
            : []
        return CloudOutbound(
            body: json, messages: parsed.canonicalMessages,
            slots: slots, wire: .responses)
    }

    /// Anthropic Messages: `system` is the leading slot (when the adapter read a
    /// text surface from it), then the per-message slots the adapter produced.
    /// One client message can produce several chat-form elements — a user turn
    /// with text and tool results becomes a user message plus one tool message
    /// per `tool_result` block — so each element names its own block.
    static func anthropic(json: [String: Any], messages: [JSONValue]) -> CloudOutbound {
        let slots = Self.anthropicSlots(
            system: json["system"], messages: json["messages"])
        return CloudOutbound(body: json, messages: messages, slots: slots, wire: .anthropic)
    }

    /// The slot list names every rendered element one to one.
    var aligned: Bool { slots.count == messages.count }
}

// MARK: - Write-back

extension CloudOutbound {
    /// Writes the host's rendered array back onto the client's own request.
    ///
    /// `nil` means the render does not line up with the client's items — count
    /// drift (a merged parent history) or a shape the wire cannot carry. The
    /// caller then sends the client's own body and attaches only the consumption
    /// contract instead of writing a partial or misdirected render.
    ///
    /// Chat is the one wire whose array can grow: the renderer appends the IS
    /// block as a new element when the conversation has no user message to
    /// carry it. Every other wire writes back into existing items only.
    func applying(_ rendered: [JSONValue]) -> CloudOutboundApplied? {
        let fits = wire == .chat
            ? rendered.count >= messages.count
            : rendered.count == messages.count
        guard aligned, fits else { return nil }
        let result: WriteBack?
        switch wire {
        case .chat: result = Self.chat(self, rendered: rendered)
        case .responses: result = Self.responses(self, rendered: rendered)
        case .anthropic: result = Self.anthropic(self, rendered: rendered)
        }
        guard let result else { return nil }
        guard result.changed > 0 || !result.skipped.isEmpty else {
            return CloudOutboundApplied(body: body, trace: nil)
        }
        var line = "[CLOUD_OUTBOUND] wire=\(wire.name)"
            + " changed=\(result.changed)/\(messages.count)"
        if !result.skipped.isEmpty {
            line += " skipped=\(result.skipped.count):"
                + Array(Set(result.skipped)).sorted().joined(separator: ",")
        }
        return CloudOutboundApplied(body: result.body, trace: line)
    }
}

// MARK: - Write-back internals

/// One Anthropic text write: the element's base text and the rendered text.
private struct AnthropicTextEdit {
    let base: String
    let new: String
}

/// One Anthropic `tool_result` block rewrite, addressed by its original index
/// in the client's block array.
private struct AnthropicBlockEdit {
    let index: Int
    let base: String
    let new: String
}

extension CloudOutbound {
    /// One write-back: the request to send and what it could not write.
    private struct WriteBack {
        var body: [String: Any]
        var changed: Int
        var skipped: [String]
    }

    // MARK: Chat

    private static func chat(_ out: CloudOutbound, rendered: [JSONValue]) -> WriteBack? {
        guard let raw = out.body["messages"] as? [Any], raw.count == out.messages.count,
              rendered.count >= out.messages.count
        else { return nil }
        var items = raw
        var changed = 0
        var skipped: [String] = []
        for index in out.messages.indices where rendered[index] != out.messages[index] {
            guard let base = out.messages[index].object,
                  let new = rendered[index].object
            else { skipped.append("shape"); continue }
            // Start from the client's own object: only the fields the renderer
            // rewrote are touched, so provider fields the chat form does not
            // model (`reasoning_content`, `name`, `audio`, …) stay as sent.
            var patched = base
            var touched = false
            let baseText = base["content"]?.messageText ?? ""
            let newText = new["content"]?.messageText ?? ""
            if newText != baseText {
                if let value = rewrittenContent(
                    newText, baseText: baseText, original: base["content"],
                    fallbackType: "text") {
                    patched["content"] = value
                    touched = true
                } else {
                    skipped.append("media")
                }
            }
            if let newCalls = new["tool_calls"]?.array,
               newCalls != base["tool_calls"]?.array {
                let baseCalls = base["tool_calls"]?.array ?? []
                let write = applyToolCallArguments(
                    &patched, base: baseCalls, new: newCalls)
                if write.changed { touched = true }
                if write.skipped { skipped.append("tool_arguments") }
            }
            if touched {
                items[index] = JSONValue.object(patched).toAny()
                changed += 1
            }
        }
        // A render with no user target appends the IS block as one new element;
        // the chat wire is the one wire whose array can simply grow.
        if rendered.count > out.messages.count {
            items.append(contentsOf: rendered[out.messages.count...].map { $0.toAny() })
            changed += rendered.count - out.messages.count
        }
        guard changed > 0 else {
            return WriteBack(body: out.body, changed: 0, skipped: skipped)
        }
        var body = out.body
        body["messages"] = items
        return WriteBack(body: body, changed: changed, skipped: skipped)
    }

    // MARK: Responses

    private static func responses(_ out: CloudOutbound, rendered: [JSONValue]) -> WriteBack? {
        var body = out.body
        var items: [JSONValue]? = (body["input"] as? [Any])?.map { JSONValue.any($0) }
        var itemsDirty = false
        var instructions = body["instructions"] as? String
        var instructionsDirty = false
        var inputText = body["input"] as? String
        var inputTextDirty = false
        var changed = 0
        var skipped: [String] = []

        for index in out.messages.indices where rendered[index] != out.messages[index] {
            let baseObject = out.messages[index].object
            let newObject = rendered[index].object
            let baseText = baseObject?["content"]?.messageText ?? ""
            let newText = newObject?["content"]?.messageText ?? ""
            switch out.slots[index] {
            case .system:
                guard newText != baseText else { continue }
                instructions = newText
                instructionsDirty = true
                changed += 1

            case .inputString:
                guard newText != baseText else { continue }
                inputText = newText
                inputTextDirty = true
                changed += 1

            case .message(let j):
                guard let count = items?.count, j >= 0, j < count,
                      var item = items?[j].object
                else { skipped.append("shape"); continue }
                var touched = false
                if newText != baseText {
                    let role = item["role"]?.string
                    if let value = rewrittenContent(
                        newText, baseText: baseText, original: item["content"],
                        fallbackType: role == "assistant" ? "output_text" : "input_text") {
                        item["content"] = value
                        touched = true
                    } else {
                        skipped.append("media")
                    }
                }
                // A message item may also declare its own `tool_calls` / `calls`
                // (the adapter reads them); their folded arguments are written
                // only when still JSON, and a text skip never drops that write.
                if let newCalls = newObject?["tool_calls"]?.array,
                   newCalls != baseObject?["tool_calls"]?.array {
                    let baseCalls = baseObject?["tool_calls"]?.array ?? []
                    let write = applyToolCallArguments(
                        &item, base: baseCalls, new: newCalls)
                    if write.changed { touched = true }
                    if write.skipped { skipped.append("tool_arguments") }
                }
                if touched {
                    items?[j] = .object(item)
                    itemsDirty = true
                    changed += 1
                }

            case .toolCall(let j):
                guard let count = items?.count, j >= 0, j < count,
                      var item = items?[j].object
                else { skipped.append("shape"); continue }
                let baseArgs = baseObject?["tool_calls"]?.array?.first?
                    .object?["function"]?.object?["arguments"]?.string
                let newArgs = newObject?["tool_calls"]?.array?.first?
                    .object?["function"]?.object?["arguments"]?.string
                guard let newArgs, newArgs != baseArgs else { continue }
                // The provider parses `function_call.arguments` as JSON. A folded
                // command digest is prose, not JSON, so it is not written; the
                // custom tool's `input` is wrapped by the adapter and is not
                // unwrapped back here either.
                guard item["type"]?.string == "function_call", isJSONObject(newArgs) else {
                    skipped.append("tool_arguments")
                    continue
                }
                item["arguments"] = .string(newArgs)
                items?[j] = .object(item)
                itemsDirty = true
                changed += 1

            case .toolOutput(let j):
                guard let count = items?.count, j >= 0, j < count,
                      var item = items?[j].object
                else { skipped.append("shape"); continue }
                guard newText != baseText else { continue }
                if let value = rewrittenContent(
                    newText, baseText: baseText, original: item["output"],
                    fallbackType: "input_text") {
                    item["output"] = value
                    items?[j] = .object(item)
                    itemsDirty = true
                    changed += 1
                } else {
                    skipped.append("media")
                }

            case .block:
                skipped.append("shape")
            }
        }

        if instructionsDirty { body["instructions"] = instructions ?? "" }
        if inputTextDirty { body["input"] = inputText ?? "" }
        if itemsDirty, let items {
            body["input"] = items.map { $0.toAny() }
        }
        return WriteBack(body: body, changed: changed, skipped: skipped)
    }

    /// `instructions` + `input` slots of a Responses body, mirroring what
    /// `ResponsesIRAdapter` turns into IR messages (one per item, plus the
    /// leading system when `instructions` is non-empty; opaque items unchanged).
    static func responsesSlots(
        input: Any?, instructions: String?
    ) -> [CloudOutboundSlot] {
        var slots: [CloudOutboundSlot] = []
        if let instructions, !instructions.isEmpty { slots.append(.system) }
        guard let input else { return slots }
        if input is String {
            slots.append(.inputString)
            return slots
        }
        guard let items = input as? [Any] else { return [] }
        for (j, raw) in items.enumerated() {
            guard let item = raw as? [String: Any] else { return [] }
            switch item["type"] as? String ?? "message" {
            case "message": slots.append(.message(j))
            case "function_call", "custom_tool_call": slots.append(.toolCall(j))
            case "function_call_output", "custom_tool_call_output":
                slots.append(.toolOutput(j))
            default:
                // Opaque item: kept in `input`, never rendered, no slot.
                continue
            }
        }
        return slots
    }

    // MARK: Anthropic

    private static func anthropic(_ out: CloudOutbound, rendered: [JSONValue]) -> WriteBack? {
        var body = out.body
        guard let rawMessages = body["messages"] as? [Any] else { return nil }
        var messages: [JSONValue] = rawMessages.map { JSONValue.any($0) }
        var messagesDirty = false
        var system: JSONValue? = body["system"].map { JSONValue.any($0) }
        var systemDirty = false
        var changed = 0
        var skipped: [String] = []

        // One client message can carry several slots (its text element and one
        // element per `tool_result` block), and both can change in the same
        // render. Edits are collected per message first and applied together
        // against the message's ORIGINAL block array, so a text prefix inserted
        // in front of a block cannot shift the index a `tool_result` write
        // addresses.
        var textEdits: [Int: AnthropicTextEdit] = [:]
        var blockEdits: [Int: [AnthropicBlockEdit]] = [:]
        var callSkips: Set<Int> = []

        for index in out.messages.indices where rendered[index] != out.messages[index] {
            let baseObject = out.messages[index].object
            let newObject = rendered[index].object
            let baseText = baseObject?["content"]?.messageText ?? ""
            let newText = newObject?["content"]?.messageText ?? ""
            switch out.slots[index] {
            case .system:
                guard newText != baseText,
                      let written = anthropicSystemValue(
                        AnthropicTextEdit(base: baseText, new: newText),
                        original: system)
                else { skipped.append("system"); continue }
                system = written
                systemDirty = true
                changed += 1

            case .message(let j):
                guard j >= 0, j < messages.count, messages[j].object != nil else {
                    skipped.append("shape"); continue
                }
                if newText != baseText {
                    textEdits[j] = AnthropicTextEdit(base: baseText, new: newText)
                }
                // The chat form carries a tool call as `tool_calls`; the wire
                // keeps it as a `tool_use` block whose `input` is a JSON object.
                // A folded command digest is prose, not an object, so it is not
                // written into `input` — the client's arguments stay.
                if let newCalls = newObject?["tool_calls"],
                   newCalls != baseObject?["tool_calls"] {
                    callSkips.insert(j)
                }

            case .block(let j, let b):
                guard j >= 0, j < messages.count, messages[j].object != nil else {
                    skipped.append("shape"); continue
                }
                guard newText != baseText else { continue }
                blockEdits[j, default: []].append(
                    AnthropicBlockEdit(index: b, base: baseText, new: newText))

            case .inputString, .toolCall, .toolOutput:
                skipped.append("shape")
            }
        }

        for j in Set(textEdits.keys).union(blockEdits.keys).union(callSkips).sorted() {
            if callSkips.contains(j) { skipped.append("tool_arguments") }
            guard let message = messages[j].object, let content = message["content"]
            else { skipped.append("shape"); continue }
            guard let written = anthropicContent(
                content, text: textEdits[j], blocks: blockEdits[j] ?? [])
            else { skipped.append("media"); continue }
            guard written != content else { continue }
            var updated = message
            updated["content"] = written
            messages[j] = .object(updated)
            messagesDirty = true
            changed += 1
        }

        if systemDirty { body["system"] = system?.toAny() ?? "" }
        if messagesDirty {
            body["messages"] = messages.map { $0.toAny() }
        }
        return WriteBack(body: body, changed: changed, skipped: skipped)
    }

    /// `system` + `messages` slots of an Anthropic body, mirroring what
    /// `AnthropicIRAdapter` folds into chat-form messages: a leading system when
    /// `system` has a text surface, then per message either one element (string
    /// content, or the message's text/blocks when it carries text or tool use)
    /// or one element per `tool_result` block.
    static func anthropicSlots(system: Any?, messages: Any?) -> [CloudOutboundSlot] {
        var slots: [CloudOutboundSlot] = []
        if anthropicSystemText(system) != nil { slots.append(.system) }
        let raw = messages as? [Any] ?? []
        for (j, entry) in raw.enumerated() {
            guard let object = entry as? [String: Any],
                  let role = object["role"] as? String,
                  role == "user" || role == "assistant"
                    || role == "system" || role == "developer"
            else {
                // The adapter refuses the whole request on this shape, so its
                // rendered array is empty and no slot may claim an element.
                return []
            }
            let isAssistant = role == "assistant"
            let isUser = role == "user"
            if object["content"] is String {
                slots.append(.message(j))
                continue
            }
            guard let blocks = object["content"] as? [Any] else { return [] }
            var text = ""
            var calls = 0
            var results: [Int] = []
            // Blocks the adapter does not model (image, document, thinking, …)
            // keep the message itself rendered — as one message whose content
            // holds them verbatim — so the slot mirrors the adapter there too.
            var hasOpaque = false
            for (b, rawBlock) in blocks.enumerated() {
                guard let block = rawBlock as? [String: Any],
                      let type = block["type"] as? String
                else { return [] }
                switch type {
                case "text":
                    guard let value = block["text"] as? String else { return [] }
                    text += value
                case "tool_use" where isAssistant:
                    guard block["id"] is String, block["name"] is String else { return [] }
                    calls += 1
                case "tool_result" where isUser:
                    guard block["tool_use_id"] is String else { return [] }
                    results.append(b)
                default:
                    hasOpaque = true
                }
            }
            if isAssistant {
                if calls > 0 || !text.isEmpty || hasOpaque { slots.append(.message(j)) }
            } else if isUser {
                if !text.isEmpty || hasOpaque { slots.append(.message(j)) }
                for b in results { slots.append(.block(message: j, block: b)) }
            } else if !text.isEmpty || hasOpaque {
                // A `system` / `developer` entry is one rendered message, like
                // the adapter builds it: its text (and any opaque blocks) keeps
                // its own slot, never folded into the top-level `system`.
                slots.append(.message(j))
            }
        }
        return slots
    }

    /// The text surface of an Anthropic `system` value: a string, or the joined
    /// text blocks of an array (nil when no block carries text).
    static func anthropicSystemText(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let text = value as? String { return text }
        guard let blocks = value as? [Any] else { return nil }
        var joined = ""
        var any = false
        for raw in blocks {
            guard let block = raw as? [String: Any],
                  block["type"] as? String == "text",
                  let text = block["text"] as? String
            else { continue }
            joined += text
            any = true
        }
        return any ? joined : nil
    }

    // MARK: Anthropic content rewriting

    /// The `system` value to send for `edit`, or nil when the client's value is
    /// a shape a text rewrite cannot preserve.
    private static func anthropicSystemValue(
        _ edit: AnthropicTextEdit, original: JSONValue?
    ) -> JSONValue? {
        guard let original else { return .string(edit.new) }
        switch original {
        case .null:
            return .string(edit.new)
        case .string(let text):
            guard text != edit.new else { return original }
            return .string(edit.new)
        case .array(let blocks):
            guard let written = anthropicApplyingText(edit, to: blocks) else { return nil }
            return .array(written)
        default:
            return nil
        }
    }

    /// The content value of a client message after the render's edits, or nil
    /// when a block shape cannot carry the rewrite without dropping something.
    ///
    /// `blocks` addresses `tool_result` blocks by their ORIGINAL index; they are
    /// written into `content` first. The message's own text edit then:
    ///
    /// - inserts one text block when the render only prefixed text (contract,
    ///   IS block), so the client's blocks stay byte-identical and keep their
    ///   `cache_control` / `thinking` fields;
    /// - otherwise rewrites the first text block in place and drops the extra
    ///   text blocks, the same collapse the renderer applies (`substitutingElementText`).
    ///   Non-text blocks (`tool_use`, `tool_result`, `image`, …) keep their
    ///   place.
    private static func anthropicContent(
        _ content: JSONValue,
        text: AnthropicTextEdit?,
        blocks edits: [AnthropicBlockEdit]
    ) -> JSONValue? {
        switch content {
        case .string:
            guard edits.isEmpty else { return nil }
            guard let text else { return content }
            return .string(text.new)
        case .array(let blocks):
            guard !blocks.isEmpty else {
                guard let text else { return content }
                return .array([textBlock(text.new)])
            }
            guard blocks.allSatisfy({ $0.object != nil }) else { return nil }
            var out = blocks
            for edit in edits {
                guard edit.index >= 0, edit.index < out.count,
                      var block = out[edit.index].object,
                      block["type"]?.string == "tool_result"
                else { return nil }
                guard let value = anthropicBlockText(
                    AnthropicTextEdit(base: edit.base, new: edit.new),
                    original: block["content"])
                else { return nil }
                block["content"] = value
                out[edit.index] = .object(block)
            }
            guard let text else { return .array(out) }
            guard let updated = anthropicApplyingText(text, to: out) else { return nil }
            return .array(updated)
        default:
            return nil
        }
    }

    /// `tool_result.content`: a string or a block array (text, image, …).
    private static func anthropicBlockText(
        _ edit: AnthropicTextEdit, original: JSONValue?
    ) -> JSONValue? {
        guard let original else { return .string(edit.new) }
        switch original {
        case .null:
            return .string(edit.new)
        case .string:
            return .string(edit.new)
        case .array(let blocks):
            guard blocks.allSatisfy({ $0.object != nil }) else { return nil }
            guard let written = anthropicApplyingText(edit, to: blocks) else { return nil }
            return .array(written)
        default:
            return nil
        }
    }

    /// Applies a text edit to a block array, keeping every block the renderer
    /// does not model. Returns nil only when a block is not an object.
    private static func anthropicApplyingText(
        _ edit: AnthropicTextEdit, to blocks: [JSONValue]
    ) -> [JSONValue]? {
        guard blocks.allSatisfy({ $0.object != nil }) else { return nil }
        guard edit.new != edit.base else { return blocks }
        if isPrefix(edit.new, edit.base) {
            let prefix = String(edit.new.dropLast(edit.base.count))
            guard !prefix.isEmpty else { return blocks }
            var out = blocks
            out.insert(textBlock(prefix), at: anthropicTextInsertion(blocks))
            return out
        }
        let textIndices = blocks.indices.filter { isAnthropicTextBlock(blocks[$0]) }
        guard let firstText = textIndices.first else {
            var out = blocks
            out.insert(textBlock(edit.new), at: anthropicTextInsertion(blocks))
            return out
        }
        var out = blocks
        for index in textIndices.dropFirst().reversed() {
            out.remove(at: index)
        }
        guard var block = out[firstText].object else { return nil }
        block["text"] = .string(edit.new)
        out[firstText] = .object(block)
        return out
    }

    private static func textBlock(_ text: String) -> JSONValue {
        .object(["type": .string("text"), "text": .string(text)])
    }

    /// Where a new text block goes in an Anthropic content array: after the
    /// leading `tool_result` blocks, because the wire requires tool results to
    /// come first in a user message.
    private static func anthropicTextInsertion(_ blocks: [JSONValue]) -> Int {
        var index = 0
        while index < blocks.count,
              blocks[index].object?["type"]?.string == "tool_result" {
            index += 1
        }
        return index
    }

    private static func isAnthropicTextBlock(_ value: JSONValue) -> Bool {
        guard let object = value.object,
              object["type"]?.string == "text",
              object["text"] != nil
        else { return false }
        return true
    }

    // MARK: Shared text and tool-call helpers

    /// True when the render only added text in front of the element's own text
    /// (consumption contract, IS block). A replacement is never a prefix, and an
    /// empty base text is never treated as a prefix: that is how a digest
    /// pointer written over an element the chat form textually emptied (an
    /// assistant turn that only calls tools) stays a replacement.
    private static func isPrefix(_ newText: String, _ baseText: String) -> Bool {
        guard !baseText.isEmpty, newText.count > baseText.count,
              newText.hasSuffix(baseText)
        else { return false }
        // A rendered replacement is a digest/pointer, not a prefix, even when
        // its text happens to end with the element's own text. Everything the
        // digest layers write starts with one of their own markers.
        if TurnDigestRendering.carriesDigest(newText) || newText.hasPrefix("[leg ") {
            return false
        }
        return true
    }

    /// The content value to write for `newText` on a wire whose content is a
    /// string or a list of content parts.
    ///
    /// - a pure prefix lands as one new text part in front of the client's own
    ///   parts, so a part's own fields survive and non-text parts (images) stay
    ///   where they are;
    /// - a replacement rewrites the first text part, drops the extra text parts
    ///   and keeps every non-text part (image, document, …) where it is,
    ///   mirroring `TurnDigestRendering.substitutingElementContent`; nil when
    ///   the array has no text part to replace and no leading text is meant.
    private static func rewrittenContent(
        _ newText: String, baseText: String, original: JSONValue?, fallbackType: String
    ) -> JSONValue? {
        guard let original else { return .string(newText) }
        switch original {
        case .null:
            return .string(newText)
        case .string:
            return .string(newText)
        case .object:
            guard isTextPart(original), var object = original.object else { return nil }
            object["text"] = .string(newText)
            return .object(object)
        case .array(let parts):
            if isPrefix(newText, baseText) {
                let prefix = String(newText.dropLast(baseText.count))
                var out: [JSONValue] = [
                    .object([
                        "type": .string(textPartType(in: parts, fallback: fallbackType)),
                        "text": .string(prefix),
                    ])
                ]
                out.append(contentsOf: parts)
                return .array(out)
            }
            // Replacement: the first text part takes the new text, extra text
            // parts fold into it, and every non-text part (image, document, …)
            // stays where it was — the same collapse `substitutingElementContent`
            // applies on the render side.
            var out: [JSONValue] = []
            var wrote = false
            for part in parts {
                guard var item = part.object else { return nil }
                if isTextPart(part) {
                    if !wrote {
                        item["text"] = .string(newText)
                        out.append(.object(item))
                        wrote = true
                    }
                } else {
                    out.append(part)
                }
            }
            if !wrote {
                // The chat form had no text to replace (a media-only element)
                // and the render still wrote something — only a prefix can be
                // meant there, so it lands as one new text part in front.
                guard baseText.isEmpty, !newText.isEmpty else { return nil }
                out.insert(
                    .object([
                        "type": .string(textPartType(in: parts, fallback: fallbackType)),
                        "text": .string(newText),
                    ]), at: 0)
            }
            return .array(out)
        case .number, .bool:
            return nil
        }
    }

    private static func textPartType(in parts: [JSONValue], fallback: String) -> String {
        for part in parts {
            guard let type = part.object?["type"]?.string,
                  type == "text" || type == "input_text" || type == "output_text"
            else { continue }
            return type
        }
        return fallback
    }

    private static func isTextPart(_ value: JSONValue) -> Bool {
        guard let object = value.object else { return false }
        if let type = object["type"]?.string,
           type != "text", type != "input_text", type != "output_text" {
            return false
        }
        return object["text"] != nil
    }

    private static func isJSONObject(_ text: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) is [String: Any]
    }

    /// One tool-call argument write-back: what was written and whether a changed
    /// call had to be left alone.
    private struct ToolCallWrite {
        var changed = false
        var skipped = false
    }

    /// Rewrites `tool_calls[].function.arguments` for the calls the render
    /// folded. Ids, names, types and order are the client's; only the argument
    /// text that changed is written, and only when it is still a JSON object
    /// string — every cloud provider parses those arguments as JSON, and a
    /// folded command digest is prose. Each call is decided on its own: a prose
    /// argument in one call does not roll back a JSON-safe rewrite in another,
    /// it is reported in `skipped` so the caller can trace it.
    private static func applyToolCallArguments(
        _ item: inout [String: JSONValue], base: [JSONValue], new: [JSONValue]
    ) -> ToolCallWrite {
        var result = ToolCallWrite()
        guard let key = item["tool_calls"] != nil ? "tool_calls" : "calls",
              let raw = item[key]?.array,
              raw.count == base.count, new.count == base.count
        else {
            result.skipped = true
            return result
        }
        var calls = raw
        for k in base.indices where new[k] != base[k] {
            let baseFunction = base[k].object?["function"]?.object
            let newFunction = new[k].object?["function"]?.object
            guard let newArgs = newFunction?["arguments"]?.string,
                  newArgs != baseFunction?["arguments"]?.string,
                  isJSONObject(newArgs),
                  var call = calls[k].object,
                  var function = call["function"]?.object,
                  call["id"] == base[k].object?["id"],
                  function["name"] == baseFunction?["name"]
            else {
                result.skipped = true
                continue
            }
            function["arguments"] = .string(newArgs)
            call["function"] = .object(function)
            calls[k] = .object(call)
            result.changed = true
        }
        if result.changed { item[key] = .array(calls) }
        return result
    }
}

// MARK: - Host integration

extension HTTPServer {
    /// Write the host's rendered message text back onto the client's cloud
    /// request. On by default; `VERICARRY_CLOUD_OUTBOUND_RENDER=0` restores the
    /// old pass-the-client-body-with-contract-only behaviour for one session.
    static var cloudOutboundRenderEnabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_CLOUD_OUTBOUND_RENDER"] != "0"
    }

    /// The request body the relay sends upstream.
    ///
    /// The client's request is the base; the host's render (consumption
    /// contract, IS block, digest substitution, folded tool legs) is written
    /// back onto its items by `CloudOutbound.applying`. A view that does not
    /// line up — a parent history merged in, a shape the adapter refused, an
    /// appended block on a wire that cannot grow — or a render that never ran
    /// (IS degraded to the client's own array) keeps the client's body and fills
    /// only the wire's consumption-contract slot, the way every cloud lane
    /// worked before the write-back.
    static func cloudOutboundBody(
        _ outbound: CloudOutbound?,
        rendered: [JSONValue],
        clientBody: [String: Any],
        origin: String? = nil
    ) -> [String: Any] {
        guard let outbound else { return clientBody }
        guard cloudOutboundRenderEnabled else {
            RuntimeTraceLogger.shared.trace(
                "[CLOUD_OUTBOUND] wire=\(outbound.wire.name) applied=0 reason=switch_off")
            if bodyCarriesRefine(clientBody, wire: outbound.wire) { return clientBody }
            return carryingContract(clientBody, wire: outbound.wire.contractWire, origin: origin)
        }
        guard let applied = outbound.applying(rendered) else {
            RuntimeTraceLogger.shared.trace(
                "[CLOUD_OUTBOUND] wire=\(outbound.wire.name) applied=0 reason=misaligned"
                    + " slots=\(outbound.slots.count) messages=\(outbound.messages.count)"
                    + " rendered=\(rendered.count)")
            if bodyCarriesRefine(clientBody, wire: outbound.wire) { return clientBody }
            return carryingContract(clientBody, wire: outbound.wire.contractWire, origin: origin)
        }
        if let trace = applied.trace { RuntimeTraceLogger.shared.trace(trace) }
        // The render carries the contract itself (`consumingContractMessages`).
        // A path that returned before rendering it — IS degraded, a side call —
        // or a slot the write-back had to skip (a media-only first block) still
        // gets the wire's own system slot filled, so the contract can never be
        // lost between the render and the request.
        if bodyCarriesContract(applied.body, wire: outbound.wire) { return applied.body }
        // The `/is-refine` block takes the same slot and is the alternative
        // to the contract: a turn that already carries it must not get the
        // contract stacked on top (that would defeat the session's mode).
        if bodyCarriesRefine(applied.body, wire: outbound.wire) { return applied.body }
        return carryingContract(applied.body, wire: outbound.wire.contractWire, origin: origin)
    }

    /// True when the rendered array already carries the consumption contract.
    static func contractMarkerPresent(in messages: [JSONValue]) -> Bool {
        markerPresent(ConsumptionContractRenderer.marker, in: messages)
    }

    static func markerPresent(_ marker: String, in messages: [JSONValue]) -> Bool {
        messages.contains {
            ($0.object?["content"]?.messageText ?? "").contains(marker)
        }
    }

    /// True when the outgoing body carries the consumption contract in one of
    /// the wire's own text surfaces. Read back from the body rather than from
    /// the render so a skipped write-back slot cannot silently drop it.
    static func bodyCarriesContract(
        _ body: [String: Any], wire: CloudOutboundWire
    ) -> Bool {
        bodyCarries(marker: ConsumptionContractRenderer.marker, body, wire: wire)
    }

    /// The same reading for the IS refinement protocol block — the slot a
    /// `/is-refine` turn carries instead of the consumption contract.
    static func bodyCarriesRefine(
        _ body: [String: Any], wire: CloudOutboundWire
    ) -> Bool {
        bodyCarries(marker: ISRefineProtocol.marker, body, wire: wire)
    }

    private static func bodyCarries(
        marker: String, _ body: [String: Any], wire: CloudOutboundWire
    ) -> Bool {
        switch wire {
        case .chat:
            let messages = (body["messages"] as? [Any])?.map { JSONValue.any($0) } ?? []
            return markerPresent(marker, in: messages)
        case .responses:
            if let instructions = body["instructions"] as? String,
               instructions.contains(marker) { return true }
            if let input = body["input"] as? String, input.contains(marker) { return true }
            let items = (body["input"] as? [Any])?.map { JSONValue.any($0) } ?? []
            return items.contains { item in
                (item.object?["content"]?.messageText ?? "").contains(marker)
                    || (item.object?["output"]?.messageText ?? "").contains(marker)
            }
        case .anthropic:
            if CloudOutbound.anthropicSystemText(body["system"])?.contains(marker) == true {
                return true
            }
            let messages = (body["messages"] as? [Any])?.map { JSONValue.any($0) } ?? []
            return markerPresent(marker, in: messages)
        }
    }
}
