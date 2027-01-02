import Foundation

/// RFC 8785 (JSON Canonicalization Scheme) over the package's JSON model.
///
/// The schema defines no float field, so the parts of JCS that concern
/// ECMAScript number serialisation only apply to integers here: an integer is
/// written as its shortest decimal form without a fraction or exponent. What
/// JCS does fix and what this implementation follows verbatim:
///  - object members sorted by their UTF-16 code unit sequence;
///  - strings escaped the JCS way (only `"` `\` and C0 controls; no `\/`,
///    no non-ASCII escaping);
///  - no whitespace between tokens.
public enum CanonicalJSON {
    public static func encode(_ value: JSONValue) -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let flag):
            return flag ? "true" : "false"
        case .int(let number):
            return String(number)
        case .string(let text):
            return quote(text)
        case .array(let items):
            return "[" + items.map(encode).joined(separator: ",") + "]"
        case .object(let members):
            let keys = members.keys.sorted(by: utf16Less)
            let body = keys.map { quote($0) + ":" + encode(members[$0]!) }.joined(separator: ",")
            return "{" + body + "}"
        }
    }

    public static func encodeBytes(_ value: JSONValue) -> Data {
        Data(encode(value).utf8)
    }

    /// UTF-16 code unit order, the ordering RFC 8785 §3.2.3 specifies. Swift's
    /// `String` comparison is Unicode canonical ordering, which puts some
    /// astral characters on the other side of BMP ones; the vectors file pins
    /// the difference.
    public static func utf16Less(_ a: String, _ b: String) -> Bool {
        let left = Array(a.utf16)
        let right = Array(b.utf16)
        let shared = min(left.count, right.count)
        for i in 0..<shared where left[i] != right[i] {
            return left[i] < right[i]
        }
        return left.count < right.count
    }

    public static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            case 0x00..<0x20:
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }
}
