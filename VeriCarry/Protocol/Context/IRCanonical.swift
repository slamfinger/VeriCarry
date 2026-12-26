import Foundation

/// The **minimal message layer** of the canonical context IR.
///
/// The semantic shapes of the ingresses (OpenAI Chat Completions / Responses)
/// converge here first, then the render layer consumes them; the wire form stays the de
/// facto standard (OpenAI-compatible) and is not reinvented. This layer carries only
/// semantic structure: role/text content/tool calls and declarations. Shapes outside
/// the minimal set — image and other non-text parts, reasoning items, non-function
/// tools, MCP isError — keep their slot as `opaque`: substitution is anchored by index,
/// so dropping or rejecting them would shift every later element.
///
/// Write scope: new files only; it does not attach to the existing parse paths in
/// HTTPServerChat/HTTPServerResponses/HTTPServerTools. Integration is separate work.
nonisolated public enum IRRole: String, Codable, Sendable, Equatable, CaseIterable {
    case system, developer, user, assistant, tool
    /// An item this layer does not model (reasoning, image part, …). It holds a
    /// position only: no content, not a substitutable element.
    case opaque
}

nonisolated public enum IRContentPart: Codable, Sendable, Equatable {
    case text(String)
    /// A part this layer does not model (image, audio, file, thinking, …), kept
    /// verbatim as canonical JSON text (sortedKeys, compact). It holds its own
    /// position so an index-anchored rewrite never shifts, the renderers put
    /// the original object back, and text-only consumers (messageText, digests)
    /// read the text parts and leave it alone.
    case opaque(String)
}

nonisolated public struct IRToolCall: Codable, Equatable, Sendable {
    public let callID: String
    public let name: String
    /// The JSON text form of arguments is preserved verbatim: no key reordering, no
    /// re-rendering. canonicalBytes is stable only because the input text is stable.
    public let argumentsJSON: String

    public init(callID: String, name: String, argumentsJSON: String) {
        self.callID = callID
        self.name = name
        self.argumentsJSON = argumentsJSON
    }

    private enum CodingKeys: String, CodingKey {
        case callID = "call_id"
        case name
        case argumentsJSON = "arguments_json"
    }
}

nonisolated public struct IRToolSpec: Codable, Equatable, Sendable {
    public let name: String
    public let description: String?
    /// The canonical JSON text form of the parameters schema; nil when absent.
    public let parametersJSON: String?
    /// Structured output enforcement requested by the caller, when supplied.
    public let strict: Bool?
    /// The Responses namespace group this tool was declared in, when it came
    /// from one. A call has to echo it back or the client resolves the name
    /// under the default namespace and finds nothing.
    public let namespace: String?
    /// The wire's own `type` when it was not `function` ("custom", "web_search",
    /// anything else). Kept because a chat engine has no such types: a freeform tool
    /// has to be declared to it as a one-string function and its reply turned back
    /// into the item the client declared, which is only possible if this survives
    /// the crossing. nil means an ordinary function.
    public let kind: String?

    public init(
        name: String, description: String?, parametersJSON: String?, strict: Bool? = nil,
        namespace: String? = nil, kind: String? = nil
    ) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
        self.strict = strict
        self.namespace = namespace
        self.kind = kind
    }

    private enum CodingKeys: String, CodingKey {
        case name, description, strict, namespace, kind
        case parametersJSON = "parameters_json"
    }

    /// The name a flat tool table advertises. A chat table has no groups, so a
    /// grouped member needs the group in front of it to stay unique; the wire
    /// keeps the two apart, and `IRToolAddress` carries both back.
    public var flatName: String { flatToolName(namespace: namespace, name) }

    func within(namespace: String) -> IRToolSpec {
        IRToolSpec(
            name: name,
            description: description,
            parametersJSON: parametersJSON,
            strict: strict,
            namespace: namespace,
            kind: kind)
    }

    /// A tool the client declared freeform (`type: "custom"`): its body is one
    /// string, not a JSON object.
    public var isFreeform: Bool { kind == "custom" }
}

/// One tool's wire address: the group it was declared in and the name it was
/// declared under. The client resolves a call by exactly this pair
/// (`ToolName { namespace, name }` — a plain key lookup, no fallback), so both
/// halves travel back on an echoed call.
nonisolated public struct IRToolAddress: Equatable, Sendable {
    public let namespace: String
    public let name: String
    public var flatName: String { flatToolName(namespace: namespace, name) }
}

/// Group prefix + member name, the spelling a flat table and the echoed call
/// share. Used in both directions so the table and the call cannot drift.
nonisolated func flatToolName(namespace: String?, _ name: String) -> String {
    guard let namespace, !namespace.isEmpty, !name.hasPrefix(namespace + "_")
    else { return name }
    return namespace + "_" + name
}

nonisolated public struct IRMessage: Codable, Equatable, Sendable {
    public let role: IRRole
    /// nil = no text surface (assistant with only tool_calls, or tool with only result).
    public let content: [IRContentPart]?
    public let toolCalls: [IRToolCall]?
    public let toolCallID: String?
    public let name: String?

    public init(
        role: IRRole, content: [IRContentPart]?, toolCalls: [IRToolCall]? = nil,
        toolCallID: String? = nil, name: String? = nil
    ) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.name = name
    }

    private enum CodingKeys: String, CodingKey {
        case role, content
        case toolCalls = "tool_calls"
        case toolCallID = "tool_call_id"
        case name
    }
}

nonisolated public struct IRConversation: Codable, Equatable, Sendable {
    public let messages: [IRMessage]
    /// Client-declared function tools; system/developer semantics are carried by role.
    public let tools: [IRToolSpec]

    public init(messages: [IRMessage], tools: [IRToolSpec] = []) {
        self.messages = messages
        self.tools = tools
    }

    /// Flat tool name → its wire address, for tools declared in a group. A call
    /// the engine makes comes back as the flat name; the address is what the
    /// client resolves.
    public var toolAddresses: [String: IRToolAddress] {
        tools.reduce(into: [:]) { table, spec in
            guard let namespace = spec.namespace else { return }
            let address = IRToolAddress(namespace: namespace, name: spec.name)
            table[address.flatName] = address
        }
    }

    /// Byte-stable: the same conversation always yields the same byte string (sortedKeys
    /// recursive sort, compact output, UTF-8). This grounds same-input/same-output
    /// self-tests and cross-adapter equivalence checks; callers must not assume key order.
    public func canonicalBytes() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}
