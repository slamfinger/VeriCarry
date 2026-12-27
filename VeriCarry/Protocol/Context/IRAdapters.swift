import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Explicit rejection of ingress shapes outside the canonical IR minimal set.
/// Fail-closed: every branch is fixture-reproducible, with no silent degradation.
nonisolated public enum IRAdapterError: Error, Equatable, Sendable, CustomStringConvertible {
    case unsupportedRole(String)
    case unsupportedContentPart(String)
    case unsupportedInputItem(String)
    case missingField(String)
    case malformedMessage(String)

    public var description: String {
        switch self {
        case .unsupportedRole(let role): return "unsupported role: \(role)"
        case .unsupportedContentPart(let type): return "unsupported content part type: \(type)"
        case .unsupportedInputItem(let type): return "unsupported input item type: \(type)"
        case .missingField(let field): return "missing required field: \(field)"
        case .malformedMessage(let detail): return "malformed message: \(detail)"
        }
    }
}

/// Tools that are not functions are accepted verbatim, not rejected.
///
/// IR is an observation surface, not an admission gate: it reports only what a
/// request declares. Failing the whole face on an unrecognized type blinds it.
/// Unrecognized types enter the digest structurally: name from `name` →
/// `function.name` → type name; body = remainder after type/name/description.
nonisolated private func opaqueToolSpec(
    _ object: [String: JSONValue], type: String
) -> IRToolSpec {
    let name = object["name"]?.string
        ?? object["function"]?.object?["name"]?.string
        ?? type
    var rest = object
    rest.removeValue(forKey: "type")
    rest.removeValue(forKey: "name")
    rest.removeValue(forKey: "description")
    return IRToolSpec(
        name: name,
        description: object["description"]?.string,
        parametersJSON: rest.isEmpty
            ? nil
            : ChatIRAdapter.canonicalJSON(.object(rest)))
}

/// Read the optional OpenAI function strict flag without confusing the
/// JSONValue.bool enum case with a computed Bool property. A present value of
/// the wrong JSON type is malformed and must not be silently ignored.
nonisolated private func strictFlag(_ value: JSONValue?, field: String) throws -> Bool? {
    guard let value else { return nil }
    guard case .bool(let flag) = value else {
        throw IRAdapterError.malformedMessage("\(field) must be a boolean")
    }
    return flag
}

/// The raw text of a custom tool's `input`. A string is itself; anything else is
/// its JSON text, which is what the wire parser already sends upstream.
nonisolated private func inputText(_ value: JSONValue?) -> String {
    guard let value else { return "" }
    if case .string(let text) = value { return text }
    return ChatIRAdapter.canonicalJSON(value) ?? ""
}

nonisolated private func isJSONObject(_ text: String) -> Bool {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) is [String: Any]
}

/// Text surface of a Responses content value: a string, one text part, or a list
/// of text parts joined. Nil when the value carries a non-text part.
nonisolated private func contentText(_ value: JSONValue) -> String? {
    switch value {
    case .null:
        return ""
    case .string(let text):
        return text
    case .object(let object):
        if let type = object["type"]?.string,
           type != "input_text", type != "output_text", type != "text" {
            return nil
        }
        return object["text"]?.string
    case .array(let parts):
        var text: [String] = []
        for part in parts {
            guard let piece = contentText(part) else { return nil }
            text.append(piece)
        }
        return text.joined()
    case .bool, .number:
        return nil
    }
}

/// A tool output as text: its text surface when it has one, otherwise its JSON
/// text. The upstream receives text either way, so the ledger must see the same.
/// An empty text surface is still a text surface: a part that says
/// `{"type":"input_text","text":""}` reads as "", not as its own JSON.
nonisolated private func outputText(_ value: JSONValue?) -> String {
    guard let value else { return "" }
    if case .string(let text) = value { return text }
    if let text = contentText(value) { return text }
    switch value {
    case .null:
        return ""
    case .bool(let flag):
        return flag ? "true" : "false"
    case .number(let number):
        // `Int(number)` traps once the JSON number leaves Int's range (1e100 is
        // legal JSON and a legal Double); convert only when it fits exactly.
        if let integer = Int(exactly: number) { return String(integer) }
        return String(number)
    case .object, .array, .string:
        return ChatIRAdapter.canonicalJSON(value) ?? ""
    }
}

/// OpenAI Chat Completions ingress → IR; qoder, zcode, and owner scripts use this line.
nonisolated public struct ChatIRAdapter: Sendable {
    public init() {}

    public func adapt(messages: [JSONValue], tools: [JSONValue]? = nil) throws -> IRConversation {
        let adapted = try messages.map { try adaptMessage($0) }
        let specs = try tools.map { try adaptTools($0) } ?? []
        return IRConversation(messages: adapted, tools: specs)
    }

    private func adaptMessage(_ value: JSONValue) throws -> IRMessage {
        guard let object = value.object else {
            throw IRAdapterError.malformedMessage("chat message is not an object")
        }
        guard let roleRaw = object["role"]?.string else {
            throw IRAdapterError.missingField("role")
        }
        guard let role = IRRole(rawValue: roleRaw) else {
            throw IRAdapterError.unsupportedRole(roleRaw)
        }
        let content = try adaptContent(object["content"])
        var toolCalls: [IRToolCall]?
        if let rawCalls = object["tool_calls"] {
            guard case .array(let calls) = rawCalls else {
                throw IRAdapterError.malformedMessage("tool_calls is not an array")
            }
            toolCalls = try calls.map { try adaptToolCall($0) }
        }
        let toolCallID = object["tool_call_id"]?.string
        if role == .tool && toolCallID == nil {
            throw IRAdapterError.missingField("tool_call_id")
        }
        return IRMessage(
            role: role, content: content, toolCalls: toolCalls,
            toolCallID: toolCallID, name: object["name"]?.string)
    }

    private func adaptContent(_ value: JSONValue?) throws -> [IRContentPart]? {
        switch value {
        case .none, .some(.null):
            return nil
        case .some(.string(let text)):
            return [.text(text)]
        case .some(.array(let parts)):
            return try parts.map { part in
                guard let object = part.object, let type = object["type"]?.string else {
                    throw IRAdapterError.malformedMessage("content part is not an object")
                }
                if type == "text" {
                    guard let text = object["text"]?.string else {
                        throw IRAdapterError.missingField("content part text")
                    }
                    return .text(text)
                }
                // A part with no consumer here (image_url, input_audio, file, …)
                // keeps its own slot verbatim: refusing it would 400 a legal
                // request, dropping it would shift every later element.
                guard let encoded = Self.canonicalJSON(part) else {
                    throw IRAdapterError.malformedMessage("content part is not encodable")
                }
                return .opaque(encoded)
            }
        case .some:
            throw IRAdapterError.malformedMessage("content is neither string nor array")
        }
    }

    private func adaptToolCall(_ value: JSONValue) throws -> IRToolCall {
        guard let object = value.object else {
            throw IRAdapterError.malformedMessage("tool_calls entry is not an object")
        }
        guard let id = object["id"]?.string else {
            throw IRAdapterError.missingField("tool_calls.id")
        }
        guard let function = object["function"]?.object else {
            throw IRAdapterError.missingField("tool_calls.function")
        }
        guard let name = function["name"]?.string else {
            throw IRAdapterError.missingField("tool_calls.function.name")
        }
        guard let arguments = function["arguments"]?.string else {
            throw IRAdapterError.missingField("tool_calls.function.arguments")
        }
        return IRToolCall(callID: id, name: name, argumentsJSON: arguments)
    }

    private func adaptTools(_ value: [JSONValue]) throws -> [IRToolSpec] {
        try value.map { tool in
            guard let object = tool.object else {
                throw IRAdapterError.malformedMessage("tools entry is not an object")
            }
            let type = object["type"]?.string ?? "function"
            // Non-function chat tools are likewise accepted verbatim (see opaqueToolSpec).
            guard type == "function" else { return opaqueToolSpec(object, type: type) }
            guard let function = object["function"]?.object else {
                throw IRAdapterError.missingField("tools.function")
            }
            guard let name = function["name"]?.string else {
                throw IRAdapterError.missingField("tools.function.name")
            }
            return IRToolSpec(
                name: name,
                description: function["description"]?.string,
                parametersJSON: Self.canonicalJSON(function["parameters"]),
                strict: try strictFlag(function["strict"], field: "tools.function.strict"))
        }
    }

    /// JSONValue → canonical JSON text (sortedKeys, compact). nil → nil.
    static func canonicalJSON(_ value: JSONValue?) -> String? {
        guard let value, value != .null else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Responses ingress → IR; codex uses this line. `instructions` maps to system,
/// input items to message/function_call/function_call_output; the rest is rejected explicitly.
nonisolated public struct ResponsesIRAdapter: Sendable {
    public init() {}

    public func adapt(
        input: JSONValue, instructions: String? = nil, tools: [JSONValue]? = nil
    ) throws -> IRConversation {
        var messages: [IRMessage] = []
        if let instructions, !instructions.isEmpty {
            messages.append(IRMessage(role: .system, content: [.text(instructions)]))
        }
        var seenCallInputs = Set<String>()
        var seenCallOutputs = Set<String>()
        switch input {
        case .string(let text):
            messages.append(IRMessage(role: .user, content: [.text(text)]))
        case .array(let items):
            for item in items {
                messages.append(try adaptItem(
                    item, seenCallInputs: &seenCallInputs, seenCallOutputs: &seenCallOutputs))
            }
        case .null:
            throw IRAdapterError.missingField("input")
        case .object, .bool, .number:
            throw IRAdapterError.malformedMessage("input is neither string nor array")
        }
        let specs = try tools.map { try adaptTools($0) } ?? []
        return IRConversation(messages: messages, tools: specs)
    }

    /// A call id or output id repeated inside one input array is a malformed
    /// round, not a second element: it is refused here, in one place, for
    /// function calls, custom calls and outputs alike. Silently dropping the
    /// repeat would shift the slots every later element is anchored by.
    private func adaptItem(
        _ value: JSONValue,
        seenCallInputs: inout Set<String>,
        seenCallOutputs: inout Set<String>
    ) throws -> IRMessage {
        guard let object = value.object else {
            throw IRAdapterError.malformedMessage("input item is not an object")
        }
        switch object["type"]?.string ?? "message" {
        case "message":
            // A message item without a role is a user message, which is how the
            // Responses wire has always read it.
            let roleRaw = object["role"]?.string ?? "user"
            guard let role = IRRole(rawValue: roleRaw) else {
                throw IRAdapterError.unsupportedRole(roleRaw)
            }
            return IRMessage(
                role: role,
                content: try adaptContent(object["content"]),
                toolCalls: adaptToolCalls(object))
        case "function_call":
            guard let callID = object["call_id"]?.string,
                  !callID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw IRAdapterError.missingField("function_call.call_id")
            }
            guard let name = object["name"]?.string,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw IRAdapterError.missingField("function_call.name")
            }
            guard let arguments = object["arguments"]?.string else {
                throw IRAdapterError.missingField("function_call.arguments")
            }
            guard isJSONObject(arguments) else {
                throw IRAdapterError.malformedMessage(
                    "function_call.arguments is not a JSON object")
            }
            guard seenCallInputs.insert(callID).inserted else {
                throw IRAdapterError.malformedMessage(
                    "duplicate function_call for \(callID)")
            }
            return IRMessage(
                role: .assistant,
                content: nil,
                toolCalls: [IRToolCall(
                    callID: callID,
                    // A grouped tool comes back as (group, member); the flat tool
                    // table spells it with the group in front, so replay matches.
                    name: flatToolName(namespace: object["namespace"]?.string, name),
                    argumentsJSON: arguments)])
        case "custom_tool_call":
            // A free-form tool leg: same shape as function_call, with `input` in
            // place of `arguments`. The wire folds it into a function call, and
            // so does this layer; a non-object body is carried as {"input": …}.
            guard let callID = object["call_id"]?.string,
                  !callID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw IRAdapterError.missingField("custom_tool_call.call_id")
            }
            guard let name = object["name"]?.string,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw IRAdapterError.missingField("custom_tool_call.name")
            }
            let raw = inputText(object["input"])
            let arguments = isJSONObject(raw)
                ? raw : (ChatIRAdapter.canonicalJSON(
                    .object(["input": .string(raw)])) ?? "{\"input\":\"\"}")
            guard seenCallInputs.insert(callID).inserted else {
                throw IRAdapterError.malformedMessage(
                    "duplicate custom_tool_call for \(callID)")
            }
            return IRMessage(
                role: .assistant,
                content: nil,
                toolCalls: [IRToolCall(
                    callID: callID,
                    name: flatToolName(namespace: object["namespace"]?.string, name),
                    argumentsJSON: arguments)])
        case "custom_tool_call_output":
            return try adaptOutput(object, kind: "custom_tool_call_output",
                                   seenCallOutputs: &seenCallOutputs)
        case "function_call_output":
            return try adaptOutput(object, kind: "function_call_output",
                                   seenCallOutputs: &seenCallOutputs)
        case let type:
            // Keep the slot: index-anchored substitution must not shift because a
            // shape has no consumer here. The type name rides in `name` for logs.
            return IRMessage(role: .opaque, content: nil, name: type)
        }
    }

    private func adaptOutput(
        _ object: [String: JSONValue], kind: String, seenCallOutputs: inout Set<String>
    ) throws -> IRMessage {
        guard let callID = object["call_id"]?.string,
              !callID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw IRAdapterError.missingField("\(kind).call_id")
        }
        // Tool output travels as a string or as content parts (structured MCP
        // results arrive as `input_text` arrays); outputText reads both.
        // A missing `output` key is empty output, not a malformed round: refusing
        // it would drop a tool leg the client already ran. The key set rides the
        // trace so an unseen shape is learned from the payload instead of guessed.
        if object["output"] == nil {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] tool_output_without_output kind=\(kind) "
                    + "keys=\(object.keys.sorted())")
        }
        guard seenCallOutputs.insert(callID).inserted else {
            throw IRAdapterError.malformedMessage("duplicate \(kind) for \(callID)")
        }
        return IRMessage(
            role: .tool,
            content: [.text(outputText(object["output"]))],
            toolCallID: callID)
    }

    /// `tool_calls` / `calls` on a message item are the client's own declarations;
    /// only well-formed entries enter IR, and malformed ones are left to the wire.
    private func adaptToolCalls(_ object: [String: JSONValue]) -> [IRToolCall]? {
        let raw = arrayValue(object["tool_calls"]) ?? arrayValue(object["calls"])
        guard let raw else { return nil }
        let calls: [IRToolCall] = raw.compactMap { entry in
            guard let call = entry.object,
                  let callID = call["id"]?.string,
                  let function = call["function"]?.object,
                  let name = function["name"]?.string,
                  let arguments = function["arguments"]?.string
            else { return nil }
            return IRToolCall(callID: callID, name: name, argumentsJSON: arguments)
        }
        return calls.isEmpty ? nil : calls
    }

    private func arrayValue(_ value: JSONValue?) -> [JSONValue]? {
        guard case .array(let items)? = value else { return nil }
        return items
    }

    private func adaptContent(_ value: JSONValue?) throws -> [IRContentPart]? {
        switch value {
        case .none, .some(.null):
            return nil
        case .some(.string(let text)):
            return [.text(text)]
        case .some(.object(let object)):
            if let text = textPart(object) { return [.text(text)] }
            if let type = object["type"]?.string, !Self.isTextType(type) {
                guard let encoded = ChatIRAdapter.canonicalJSON(.object(object)) else {
                    throw IRAdapterError.malformedMessage("content part is not encodable")
                }
                return [.opaque(encoded)]
            }
            throw IRAdapterError.malformedMessage("content part is not text")
        case .some(.array(let parts)):
            return try parts.map { part in
                guard let object = part.object else {
                    throw IRAdapterError.malformedMessage("content part is not an object")
                }
                if let text = textPart(object) { return .text(text) }
                if let type = object["type"]?.string, !Self.isTextType(type) {
                    // Image, file, audio, … : kept verbatim in its own slot.
                    guard let encoded = ChatIRAdapter.canonicalJSON(part) else {
                        throw IRAdapterError.malformedMessage("content part is not encodable")
                    }
                    return .opaque(encoded)
                }
                throw IRAdapterError.malformedMessage("content part has no text")
            }
        case .some:
            throw IRAdapterError.malformedMessage("content is neither string nor array")
        }
    }

    private static func isTextType(_ type: String) -> Bool {
        type == "input_text" || type == "output_text" || type == "text"
    }

    /// Text parts in Responses take three type names, and a part with no type is
    /// read as text. Nil means this part is not a text part.
    private func textPart(_ object: [String: JSONValue]) -> String? {
        if object.keys.contains("type") {
            guard let type = object["type"]?.string,
                  type == "input_text" || type == "output_text" || type == "text"
            else { return nil }
        }
        return object["text"]?.string
    }

    private func adaptTools(_ value: [JSONValue]) throws -> [IRToolSpec] {
        try value.flatMap { try adaptTool($0) }
    }

    /// One declaration → the specs an engine can actually call. A namespace
    /// group is the only declaration that expands: its members are flattened
    /// out and carry the group name, because a chat tool table has no groups,
    /// and a call to the group itself names something nobody registered.
    private func adaptTool(_ tool: JSONValue, namespace: String? = nil) throws -> [IRToolSpec] {
        let specs = try adaptDeclaredTool(tool)
        guard let namespace else { return specs }
        return specs.map { $0.within(namespace: namespace) }
    }

    private func adaptDeclaredTool(_ tool: JSONValue) throws -> [IRToolSpec] {
        guard let object = tool.object else {
            throw IRAdapterError.malformedMessage("tools entry is not an object")
        }
        // `type` is a tag, not free text: a non-string here is a malformed
        // declaration, and reading it as "function" would hand the engine a
        // schema-less tool nobody asked for.
        if object.keys.contains("type"), object["type"]?.string == nil {
            throw IRAdapterError.malformedMessage("tools.type is not a string")
        }
        let type = object["type"]?.string ?? "function"
        switch type {
        case "function":
            // The Responses wire accepts both the flattened declaration and the
            // chat-style nested `function` object; read whichever is present.
            let function = object["function"]?.object ?? object
            guard let name = function["name"]?.string,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw IRAdapterError.missingField("tools.name")
            }
            if let parameters = function["parameters"],
               parameters != .null, parameters.object == nil {
                throw IRAdapterError.malformedMessage(
                    "tools.parameters is not an object")
            }
            if let description = function["description"], description != .null,
               description.string == nil {
                throw IRAdapterError.malformedMessage(
                    "tools.description is not a string")
            }
            return [IRToolSpec(
                name: name,
                description: function["description"]?.string,
                parametersJSON: ChatIRAdapter.canonicalJSON(
                    function["parameters"]),
                strict: try strictFlag(function["strict"], field: "tools.strict"))]
        case "custom":
            // codex apply_patch is a custom tool: name/description plus a
            // format grammar, no JSON schema. Recorded as-is: the format's
            // canonical JSON goes into parametersJSON, not posing as a schema,
            // and `kind` keeps it recognisable so a chat engine can be given the
            // one-string shape it can actually call.
            guard let name = object["name"]?.string else {
                throw IRAdapterError.missingField("tools.name")
            }
            return [IRToolSpec(
                name: name,
                description: object["description"]?.string,
                parametersJSON: ChatIRAdapter.canonicalJSON(
                    object["format"]),
                kind: "custom")]
        case "web_search":
            // Host built-in tool with no schema; the name itself is the shape to record.
            return [IRToolSpec(
                name: object["name"]?.string ?? "web_search",
                description: object["description"]?.string,
                parametersJSON: nil)]
        case "namespace":
            // codex declares MCP tools in groups: type=namespace, group name,
            // description, and `tools` — the group's members, each with the
            // same function/custom shape as a top-level tool. The key is read
            // from codex's own `ResponsesApiNamespace` (`tools`); a payload
            // without that array falls back to the opaque record rather than
            // pretending to know where the members are.
            guard let groupName = object["name"]?.string,
                  let members = object["tools"]?.array
            else {
                return [opaqueToolSpec(object, type: type)]
            }
            return try members.flatMap { try adaptTool($0, namespace: groupName) }
        default:
            // Unrecognized types are accepted verbatim, not rejected; see opaqueToolSpec.
            return [opaqueToolSpec(object, type: type)]
        }
    }
}

/// Anthropic Messages ingress → IR. A tool result arrives as a *user* message
/// block, not as a message of its own; it becomes a tool message so the three
/// wires agree on what a tool leg is. Blocks this layer does not model (images,
/// thinking) keep their message's slot by turning it opaque when nothing else
/// occupies it.
nonisolated public struct AnthropicIRAdapter: Sendable {
    public init() {}

    public func adapt(
        system: JSONValue?, messages: [JSONValue], tools: [JSONValue]? = nil
    ) throws -> IRConversation {
        var adapted: [IRMessage] = []
        if let text = systemText(system), !text.isEmpty {
            adapted.append(IRMessage(role: .system, content: [.text(text)]))
        }
        for message in messages {
            adapted += try adaptMessage(message)
        }
        let specs = try tools.map { try adaptTools($0) } ?? []
        return IRConversation(messages: adapted, tools: specs)
    }

    private func adaptMessage(_ value: JSONValue) throws -> [IRMessage] {
        guard let object = value.object else {
            throw IRAdapterError.malformedMessage("anthropic message is not an object")
        }
        guard let roleRaw = object["role"]?.string else {
            throw IRAdapterError.missingField("message.role")
        }
        // Claude Code sends its environment block and runtime reminders as
        // `role: "system"` entries inside `messages` (an extension of the
        // Messages wire, not a separate top-level `system`). Refusing the role
        // failed the whole IR for every real Claude Code request, which left the
        // host with an empty history: no IS block, no digest, no fold.
        let role: IRRole
        switch roleRaw {
        case "user": role = .user
        case "assistant": role = .assistant
        case "system": role = .system
        case "developer": role = .developer
        default:
            throw IRAdapterError.unsupportedRole(roleRaw)
        }
        let isAssistant = role == .assistant
        let isUser = role == .user

        // A plain string carries text. Blocks split one message into text, tool
        // use (assistant) and tool result (user) legs.
        if let text = object["content"]?.string {
            return [IRMessage(role: role, content: [.text(text)])]
        }
        guard case .array(let blocks)? = object["content"] else {
            throw IRAdapterError.malformedMessage(
                "anthropic message content is neither string nor array")
        }

        var text: [String] = []
        var calls: [IRToolCall] = []
        var results: [(callID: String, text: String)] = []
        var opaque: [IRContentPart] = []
        for block in blocks {
            guard let part = block.object, let type = part["type"]?.string else {
                throw IRAdapterError.malformedMessage("content block is not an object")
            }
            switch type {
            case "text":
                guard let value = part["text"]?.string else {
                    throw IRAdapterError.missingField("text block text")
                }
                text.append(value)
            case "tool_use" where isAssistant:
                guard let callID = part["id"]?.string,
                      let name = part["name"]?.string
                else {
                    throw IRAdapterError.missingField("tool_use id/name")
                }
                calls.append(IRToolCall(
                    callID: callID, name: name,
                    argumentsJSON: ChatIRAdapter.canonicalJSON(
                        part["input"] ?? .object([:])) ?? "{}"))
            case "tool_result" where isUser:
                guard let callID = part["tool_use_id"]?.string else {
                    throw IRAdapterError.missingField("tool_result.tool_use_id")
                }
                results.append((callID, outputText(part["content"])))
            default:
                // Images, thinking and provider-specific blocks have no message
                // layer here: each keeps its place in the content as a verbatim
                // opaque part instead of being dropped with its text.
                guard let encoded = ChatIRAdapter.canonicalJSON(block) else {
                    throw IRAdapterError.malformedMessage("content block is not encodable")
                }
                opaque.append(.opaque(encoded))
            }
        }

        var adapted: [IRMessage] = []
        let joined = text.joined()
        if isAssistant {
            if !calls.isEmpty || !joined.isEmpty || !opaque.isEmpty {
                adapted.append(IRMessage(
                    role: .assistant,
                    content: Self.parts(joined: joined, opaque: opaque),
                    toolCalls: calls.isEmpty ? nil : calls))
            }
        } else if isUser {
            if let content = Self.parts(joined: joined, opaque: opaque) {
                adapted.append(IRMessage(role: .user, content: content))
            }
            for result in results {
                adapted.append(IRMessage(
                    role: .tool, content: [.text(result.text)], toolCallID: result.callID))
            }
        } else if let content = Self.parts(joined: joined, opaque: opaque) {
            // A `system` / `developer` entry keeps its place in the array: the
            // host renders it in place and `CloudOutbound` writes back to the
            // same entry, never merged into the top-level `system` (Claude
            // Code's cache_control breakpoints sit on these entries).
            adapted.append(IRMessage(role: role, content: content))
        }
        return adapted
    }

    /// Message content from the text blocks and the verbatim opaque blocks: the
    /// text first (one part), then each opaque part in its own order. nil when
    /// there is neither (an assistant message that only calls tools).
    private static func parts(joined: String, opaque: [IRContentPart]) -> [IRContentPart]? {
        var content: [IRContentPart] = []
        if !joined.isEmpty { content.append(.text(joined)) }
        content.append(contentsOf: opaque)
        return content.isEmpty ? nil : content
    }

    /// `system` is a string or a list of text blocks.
    private func systemText(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        if let text = value.string { return text }
        guard case .array(let blocks) = value else { return nil }
        let parts = blocks.compactMap { block -> String? in
            guard let part = block.object, part["type"]?.string == "text" else { return nil }
            return part["text"]?.string
        }
        return parts.isEmpty ? nil : parts.joined()
    }

    private func adaptTools(_ value: [JSONValue]) throws -> [IRToolSpec] {
        try value.map { tool in
            guard let object = tool.object else {
                throw IRAdapterError.malformedMessage("tool is not an object")
            }
            guard let name = object["name"]?.string else {
                throw IRAdapterError.missingField("tools.name")
            }
            return IRToolSpec(
                name: name,
                description: object["description"]?.string,
                parametersJSON: ChatIRAdapter.canonicalJSON(
                    object["input_schema"]))
        }
    }
}

/// Shared observation surface over the chat and responses ingresses:
/// request entry records IR convergence into trace (face, ok, first 16 hex of
/// sha256(canonicalBytes), message/tool counts) for the digest chain and
/// fork-point consumers. Observation is fail-open: a parse failure only records
/// an event, leaving the request unchanged; fail-closed is for explicit adapter calls.
nonisolated public enum IRTrace {
    #if DEBUG
    /// Test seam: injected emit writes to the sink, not a file (MessageSignatureDiagnostics.sink shape).
    nonisolated(unsafe) public static var sink: ((String) -> Void)?
    #endif

    public static func emit(_ face: String, _ outcome: Result<IRConversation, Error>) {
        var payload: [String: Any] = ["stage": "ingress_ir", "face": face]
        switch outcome {
        case .success(let conversation):
            let bytes = (try? conversation.canonicalBytes()) ?? Data()
            payload["ok"] = true
            payload["ir_sha256_16"] = String(NativeSHA256.hexDigest(bytes).prefix(16))
            payload["messages"] = conversation.messages.count
            payload["tools"] = conversation.tools.count
        case .failure(let error):
            payload["ok"] = false
            payload["error"] = String(describing: error)
        }
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(
                withJSONObject: payload, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        let text = "[INGRESS_IR] \(line)"
        #if DEBUG
        if let sink { sink(text); return }
        #endif
        RuntimeTraceLogger.shared.trace(text)
    }
}
