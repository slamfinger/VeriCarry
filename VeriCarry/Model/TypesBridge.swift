import Foundation
// The boolean check in `JSONValue.any` is CoreFoundation's. The module is
// its own on macOS and Linux; Windows has none, and the same functions come
// with Foundation there.
#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// Minimal JSON value type: models arbitrary JSON without Foundation bridging.
nonisolated public enum JSONValue: Codable, Equatable, Sendable, CustomStringConvertible {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self = .null
        } else if let val = try? single.decode(Bool.self) {
            self = .bool(val)
        } else if let val = try? single.decode(Double.self) {
            self = .number(val)
        } else if let val = try? single.decode(String.self) {
            self = .string(val)
        } else if let val = try? single.decode([String: JSONValue].self) {
            self = .object(val)
        } else if let val = try? single.decode([JSONValue].self) {
            self = .array(val)
        } else {
            self = .null
        }
    }

    public func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        switch self {
        case .string(let v): try single.encode(v)
        case .number(let v): try single.encode(v)
        case .bool(let v): try single.encode(v)
        case .object(let v): try single.encode(v)
        case .array(let v): try single.encode(v)
        case .null: try single.encodeNil()
        }
    }

    public var description: String {
        switch self {
        case .string(let v): return v
        case .number(let v): return v.description
        case .bool(let v): return v.description
        case .object(let v): return v.description
        case .array(let v): return v.description
        case .null: return "null"
        }
    }

    public var object: [String: JSONValue]? {
        guard case .object(let dict) = self else { return nil }
        return dict
    }

    public var string: String? {
        guard case .string(let s) = self else { return nil }
        return s
    }

    public var array: [JSONValue]? {
        guard case .array(let values) = self else { return nil }
        return values
    }

    /// Canonical text form of a chat message `content`; the single source of truth.
    ///
    /// OpenAI wire permits two representations of the same content semantics:
    /// `"text"` and `[{"type":"text",…}]`. The engine side flattens both via
    /// `makeChatMessages`, so pre-engine readers must use this accessor rather than
    /// `["content"]?.string`: multipart content is not a string, and reading it as
    /// one yields nil/0, which bypasses IS governance and empties the `prefillStep`
    /// size estimate. New code that reads content text uses this accessor and adds
    /// no form branches.
    ///
    /// Non-text parts (`image_url`) have no consumer; missing `text` is skipped,
    /// matching visibility after flattening into the engine. Rejection is separate.
    public var messageText: String {
        switch self {
        case .string(let value): return value
        case .number(let value): return String(value)
        case .bool(let value): return String(value)
        case .null: return ""
        case .array(let values):
            return values.compactMap { item in
                if case .object(let object) = item { return object["text"]?.string }
                return item.string
            }.joined()
        case .object(let object):
            return object["text"]?.string ?? object.description
        }
    }

    /// Question text: text blocks only; tool calls and results are not the question.
    ///
    /// `messageText` is the canonical engine view: non-text parts are included when
    /// they carry `text`, because that is what the model sees. Question identity is
    /// not the same: tool calls and results are autonomous model or remote-API
    /// behavior, not the client's question. Including them gives the same question
    /// a second hash when the tool tail changes, e.g. a `Tool Bash:` suffix.
    /// Rendering keeps using `messageText`, byte for byte; only the question side
    /// uses this accessor, so the prefix is unaffected.
    public var questionText: String {
        guard case .array(let values) = self else { return messageText }
        return values.compactMap { item -> String? in
            guard case .object(let object) = item else { return item.string }
            // Text parts may spell their type "text" (chat, Messages) or
            // "input_text"/"output_text" (Responses); anything else (image,
            // document, …) is not the question.
            if let type = object["type"]?.string,
               type != "text", type != "input_text", type != "output_text" { return nil }
            return object["text"]?.string
        }.joined()
    }

    /// Normalizes a Foundation `Any` from JSON deserialization into `JSONValue`.
    public static func any(_ value: Any?) -> JSONValue {
        guard let value else { return .null }
        switch value {
        case let s as String:
            return .string(s)
        case let n as NSNumber:
            if isBoolean(n) {
                return .bool(n.boolValue)
            }
            return .number(n.doubleValue)
        case let d as Double:
            return .number(d)
        case let i as Int:
            return .number(Double(i))
        case let dict as [String: Any]:
            return .object(dict.mapValues { any($0) })
        case let arr as [Any]:
            return .array(arr.map { any($0) })
        default:
            return .null
        }
    }

    /// Whether an `NSNumber` that came out of `JSONSerialization` was `true` / `false`.
    ///
    /// Do not use `as? Bool`: that conditional cast also succeeds for numeric
    /// `NSNumber(0/1)` and would fold client JSON numbers into booleans.
    /// `JSONSerialization` represents booleans as CFBoolean and numbers as CFNumber,
    /// so the CoreFoundation type-ID check is exact for both sources. Windows has no
    /// `CoreFoundation` module and `Foundation` does not hand these functions over,
    /// so there the number is written back out instead: `JSONSerialization` emits a
    /// boolean as `true` / `false` and a number as digits.
    ///
    /// ponytail: one small serialization per number on Windows. An identity check
    /// against `NSNumber(value: true)` is the O(1) form once a Windows lane has shown
    /// that JSON booleans and it share one object.
    nonisolated public static func isBoolean(_ number: NSNumber) -> Bool {
        #if canImport(CoreFoundation)
        return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        guard let data = try? JSONSerialization.data(withJSONObject: [number]),
              let text = String(data: data, encoding: .utf8)
        else { return false }
        return text == "[true]" || text == "[false]"
        #endif
    }

    public func toAny() -> Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .null: return NSNull()
        case .object(let dict): return dict.mapValues { $0.toAny() }
        case .array(let arr): return arr.map { $0.toAny() }
        }
    }
}

/// Parsed tool-call structure.
nonisolated public struct ParsedToolCall: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let arguments: [String: JSONValue]
    /// JSON string form of `arguments`, rendered once at construction; reserializing
    /// on every access is costly because the Responses streaming path reads it 3 times.
    public let argumentsJSON: String

    public init(id: String, name: String, arguments: [String: JSONValue]) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.argumentsJSON = ParsedToolCall.renderArgumentsJSON(arguments)
    }

    private static func renderArgumentsJSON(
        _ arguments: [String: JSONValue]
    ) -> String {
        guard !arguments.isEmpty else { return "{}" }
        let dict = arguments.mapValues { $0.toAny() }
        if let data = try? JSONSerialization.data(withJSONObject: dict),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }

    /// `argumentsJSON` is derived and excluded from the Codable wire: the contract
    /// keeps exactly `id`, `name`, `arguments`, so encoded bytes stay unchanged.
    private enum CodingKeys: String, CodingKey {
        case id, name, arguments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        arguments = try container.decode([String: JSONValue].self, forKey: .arguments)
        argumentsJSON = ParsedToolCall.renderArgumentsJSON(arguments)
    }
}

/// GFTokenizer compatibility namespace.
nonisolated public enum GFTokenizer {
    nonisolated public struct FunctionDefinition: Codable, Equatable, Sendable {
        public let name: String
        public let description: String
        public let parameters: [String: JSONValue]

        public init(name: String, description: String, parameters: [String: JSONValue]) {
            self.name = name
            self.description = description
            self.parameters = parameters
        }
    }
}
