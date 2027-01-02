import Foundation

/// The JSON data model of the package format.
///
/// There is deliberately no floating-point case: `vkpkg/0.1` defines no float
/// field, and RFC 8785 canonicalisation of a float that a schema does not
/// define is exactly the place where two implementations would disagree. A
/// float literal in the wire bytes is rejected by `StrictJSON`, never parsed.
public indirect enum JSONValue: Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

extension JSONValue {
    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// Object member lookup; `nil` when the receiver is not an object or the
    /// key is absent. A present-but-null member returns `.null`, matching the
    /// spec's distinction between "absent" and "explicitly null".
    public subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    /// True when the member exists and is not JSON null.
    func hasValue(_ key: String) -> Bool {
        guard let member = self[key] else { return false }
        if case .null = member { return false }
        return true
    }

    public var isObject: Bool {
        if case .object = self { return true }
        return false
    }
}

/// Strict JSON parser for the wire format (KNOWLEDGE_PACKAGE_SPEC §2
/// "JSON 解析规则"):
///  - strict UTF-8, no BOM;
///  - top-level value must be an object (when `requireObject`);
///  - duplicate keys rejected (`KP-JSON-001`);
///  - `NaN` / `Infinity` rejected, and every float literal rejected;
///  - trailing data rejected.
///
/// Every failure is `KnowledgePackageError` with code `KP-JSON-001`. Callers
/// that read NDJSON map that code to `KP-SCHEMA-001`, as the spec's table
/// does (a malformed line of an NDJSON file is a schema fault, a malformed
/// JSON document is a JSON fault).
public enum StrictJSON {
    public static let maxDepth = 512

    public static func parse(_ data: Data, requireObject: Bool = true) throws -> JSONValue {
        let bytes = [UInt8](data)
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            throw KnowledgePackageError(KPCode.jsonMalformed, "UTF-8 BOM")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw KnowledgePackageError(KPCode.jsonMalformed, "invalid UTF-8")
        }
        var parser = Parser(bytes: bytes)
        let value = try parser.parseValue(depth: 0)
        parser.skipWhitespace()
        if parser.index != parser.bytes.count {
            throw KnowledgePackageError(KPCode.jsonMalformed, "trailing data")
        }
        if requireObject && !value.isObject {
            throw KnowledgePackageError(KPCode.jsonMalformed, "top-level value must be an object")
        }
        _ = text // decoded only to validate the byte sequence
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func skipWhitespace() {
            while index < bytes.count {
                switch bytes[index] {
                case 0x20, 0x09, 0x0A, 0x0D: index += 1
                default: return
                }
            }
        }

        mutating func parseValue(depth: Int) throws -> JSONValue {
            if depth > StrictJSON.maxDepth {
                throw KnowledgePackageError(KPCode.jsonMalformed, "nesting deeper than \(StrictJSON.maxDepth)")
            }
            skipWhitespace()
            guard index < bytes.count else {
                throw KnowledgePackageError(KPCode.jsonMalformed, "unexpected end of input")
            }
            switch bytes[index] {
            case 0x7B: return try parseObject(depth: depth)
            case 0x5B: return try parseArray(depth: depth)
            case 0x22: return .string(try parseString())
            case 0x74: try expectLiteral("true"); return .bool(true)
            case 0x66: try expectLiteral("false"); return .bool(false)
            case 0x6E: try expectLiteral("null"); return .null
            case 0x2D, 0x30...0x39: return .int(try parseInteger())
            default:
                throw KnowledgePackageError(KPCode.jsonMalformed, "unexpected byte 0x\(String(bytes[index], radix: 16))")
            }
        }

        mutating func expectLiteral(_ literal: String) throws {
            let expected = Array(literal.utf8)
            guard index + expected.count <= bytes.count,
                  Array(bytes[index..<(index + expected.count)]) == expected else {
                throw KnowledgePackageError(KPCode.jsonMalformed, "invalid literal at offset \(index)")
            }
            index += expected.count
            if index < bytes.count {
                let next = bytes[index]
                let delimiter = next == 0x20 || next == 0x09 || next == 0x0A || next == 0x0D
                    || next == 0x2C || next == 0x7D || next == 0x5D || next == 0x3A
                if !delimiter {
                    throw KnowledgePackageError(KPCode.jsonMalformed, "invalid literal at offset \(index)")
                }
            }
        }

        mutating func parseObject(depth: Int) throws -> JSONValue {
            index += 1 // {
            var members: [String: JSONValue] = [:]
            skipWhitespace()
            if index < bytes.count && bytes[index] == 0x7D {
                index += 1
                return .object(members)
            }
            while true {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == 0x22 else {
                    throw KnowledgePackageError(KPCode.jsonMalformed, "object key must be a string")
                }
                let key = try parseString()
                if members[key] != nil {
                    throw KnowledgePackageError(KPCode.jsonMalformed, "duplicate object key \(key)")
                }
                skipWhitespace()
                guard index < bytes.count, bytes[index] == 0x3A else {
                    throw KnowledgePackageError(KPCode.jsonMalformed, "expected ':' after object key")
                }
                index += 1
                let value = try parseValue(depth: depth + 1)
                members[key] = value
                skipWhitespace()
                guard index < bytes.count else {
                    throw KnowledgePackageError(KPCode.jsonMalformed, "unterminated object")
                }
                if bytes[index] == 0x2C {
                    index += 1
                    continue
                }
                if bytes[index] == 0x7D {
                    index += 1
                    return .object(members)
                }
                throw KnowledgePackageError(KPCode.jsonMalformed, "expected ',' or '}' in object")
            }
        }

        mutating func parseArray(depth: Int) throws -> JSONValue {
            index += 1 // [
            var items: [JSONValue] = []
            skipWhitespace()
            if index < bytes.count && bytes[index] == 0x5D {
                index += 1
                return .array(items)
            }
            while true {
                items.append(try parseValue(depth: depth + 1))
                skipWhitespace()
                guard index < bytes.count else {
                    throw KnowledgePackageError(KPCode.jsonMalformed, "unterminated array")
                }
                if bytes[index] == 0x2C {
                    index += 1
                    continue
                }
                if bytes[index] == 0x5D {
                    index += 1
                    return .array(items)
                }
                throw KnowledgePackageError(KPCode.jsonMalformed, "expected ',' or ']' in array")
            }
        }

        mutating func parseString() throws -> String {
            index += 1 // opening quote
            var out: [UInt8] = []
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x22 {
                    index += 1
                    guard let text = String(bytes: out, encoding: .utf8) else {
                        throw KnowledgePackageError(KPCode.jsonMalformed, "string is not valid UTF-8")
                    }
                    return text
                }
                if byte == 0x5C {
                    index += 1
                    guard index < bytes.count else {
                        throw KnowledgePackageError(KPCode.jsonMalformed, "unterminated escape")
                    }
                    let escaped = bytes[index]
                    index += 1
                    switch escaped {
                    case 0x22: out.append(0x22)
                    case 0x5C: out.append(0x5C)
                    case 0x2F: out.append(0x2F)
                    case 0x62: out.append(0x08)
                    case 0x66: out.append(0x0C)
                    case 0x6E: out.append(0x0A)
                    case 0x72: out.append(0x0D)
                    case 0x74: out.append(0x09)
                    case 0x75:
                        let unit = try parseHex4()
                        if unit >= 0xD800 && unit <= 0xDBFF {
                            guard index + 1 < bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 else {
                                throw KnowledgePackageError(KPCode.jsonMalformed, "lone high surrogate")
                            }
                            index += 2
                            let low = try parseHex4()
                            guard low >= 0xDC00 && low <= 0xDFFF else {
                                throw KnowledgePackageError(KPCode.jsonMalformed, "invalid surrogate pair")
                            }
                            let scalar = 0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)
                            guard let unicode = Unicode.Scalar(scalar) else {
                                throw KnowledgePackageError(KPCode.jsonMalformed, "invalid scalar")
                            }
                            out.append(contentsOf: Array(String(Character(unicode)).utf8))
                        } else if unit >= 0xDC00 && unit <= 0xDFFF {
                            throw KnowledgePackageError(KPCode.jsonMalformed, "lone low surrogate")
                        } else {
                            guard let unicode = Unicode.Scalar(UInt32(unit)) else {
                                throw KnowledgePackageError(KPCode.jsonMalformed, "invalid scalar")
                            }
                            out.append(contentsOf: Array(String(Character(unicode)).utf8))
                        }
                    default:
                        throw KnowledgePackageError(KPCode.jsonMalformed, "invalid escape \\\(String(UnicodeScalar(escaped)))")
                    }
                    continue
                }
                if byte < 0x20 {
                    throw KnowledgePackageError(KPCode.jsonMalformed, "unescaped control character in string")
                }
                out.append(byte)
                index += 1
            }
            throw KnowledgePackageError(KPCode.jsonMalformed, "unterminated string")
        }

        mutating func parseHex4() throws -> UInt16 {
            guard index + 4 <= bytes.count else {
                throw KnowledgePackageError(KPCode.jsonMalformed, "truncated \\u escape")
            }
            var value: UInt16 = 0
            for _ in 0..<4 {
                let byte = bytes[index]
                let digit: UInt16
                switch byte {
                case 0x30...0x39: digit = UInt16(byte - 0x30)
                case 0x41...0x46: digit = UInt16(byte - 0x41 + 10)
                case 0x61...0x66: digit = UInt16(byte - 0x61 + 10)
                default:
                    throw KnowledgePackageError(KPCode.jsonMalformed, "invalid \\u escape digit")
                }
                value = value << 4 | digit
                index += 1
            }
            return value
        }

        mutating func parseInteger() throws -> Int64 {
            let start = index
            if bytes[index] == 0x2D { index += 1 }
            guard index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 else {
                throw KnowledgePackageError(KPCode.jsonMalformed, "malformed number")
            }
            if bytes[index] == 0x30 {
                index += 1
                if index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                    throw KnowledgePackageError(KPCode.jsonMalformed, "leading zero in number")
                }
            } else {
                while index < bytes.count, bytes[index] >= 0x30, bytes[index] <= 0x39 { index += 1 }
            }
            if index < bytes.count {
                let next = bytes[index]
                if next == 0x2E || next == 0x65 || next == 0x45 {
                    throw KnowledgePackageError(KPCode.jsonMalformed, "floating point number in a schema that defines no float")
                }
            }
            let text = String(decoding: bytes[start..<index], as: UTF8.self)
            guard let value = Int64(text) else {
                throw KnowledgePackageError(KPCode.jsonMalformed, "integer out of range: \(text)")
            }
            return value
        }
    }
}
