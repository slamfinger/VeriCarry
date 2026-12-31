import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

enum ConsumptionContractWire {
    case chat
    case responses
    case anthropic
}

/// The contract's address line is written for a loopback reader
/// (`http://127.0.0.1:8000`). A client that reached this server on a different
/// origin — the LAN TLS listener, a host alias, a port that is not the default
/// — must be given the origin it actually used. The note stays the single
/// source of the agreement; only this one request-scoped line is rewritten.
enum ConsumptionContractAddress {
    static let linePrefix = "地址前缀"

    /// Origin for an HTTP `Host` authority. `isTLS` comes from the accepting
    /// listener when the caller has a connection; render paths that only
    /// carry request headers derive it structurally: a loopback authority is
    /// the plaintext owner surface, every other authority is the TLS LAN
    /// surface (non-loopback HTTP is refused at the listener).
    static func origin(authority: String?, isTLS: Bool?) -> String? {
        guard let authority, isAuthority(authority) else { return nil }
        let secure = isTLS ?? !isLoopbackAuthority(authority)
        return (secure ? "https://" : "http://") + authority
    }

    /// `authority = host [ ":" port ]` per RFC 3986, IPv6 literals bracketed.
    /// The value came from the request's Host header, which the HTTP parser only
    /// requires to be non-empty. This is a guardrail for the one contract line,
    /// not a host validator: refuse what could break the line or the URL
    /// (whitespace, control characters, userinfo `@`, a path, an unbracketed
    /// colon, a broken bracket pair, a port outside 1...65535). The host itself
    /// is not parsed — a bracketed literal is checked for its brackets, not for
    /// eight IPv6 groups — and a refused authority leaves the line unchanged.
    static func isAuthority(_ authority: String) -> Bool {
        guard !authority.isEmpty, authority.count <= 255 else { return false }
        guard !authority.contains(where: { ch in
            ch == " " || ch == "\t" || ch == "@" || ch == "/" || ch == "?"
                || ch == "#" || ch == "\\" || ch.isNewline
                || ch.asciiValue.map { $0 < 0x21 || $0 == 0x7F } == true
        }) else { return false }
        var hostEnd = authority.endIndex
        var portPart: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return false }
            hostEnd = authority.index(after: close)
            let rest = authority[hostEnd...]
            guard rest.isEmpty || rest.hasPrefix(":") else { return false }
            if !rest.isEmpty { portPart = rest.dropFirst() }
        } else if let colon = authority.lastIndex(of: ":") {
            hostEnd = colon
            portPart = authority[authority.index(after: colon)...]
        }
        let host = authority[..<hostEnd]
        guard !host.isEmpty else { return false }
        let allowed: CharacterSet
        if host.hasPrefix("[") {
            guard host.count > 2, host.hasSuffix("]"),
                  !host.dropFirst().dropLast().contains(where: { $0 == "[" || $0 == "]" })
            else { return false }
            allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF:.[]")
        } else {
            guard !host.contains(":") else { return false }
            // ASCII only: `CharacterSet.alphanumerics` also carries non-Latin
            // letters, and a homoglyph host must not become the contract origin.
            allowed = CharacterSet(charactersIn:
                "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        }
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return false
        }
        if let portPart {
            guard !portPart.isEmpty, portPart.count <= 5,
                  portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(portPart), (1...65535).contains(value)
            else { return false }
        }
        return true
    }

    static func isLoopbackAuthority(_ authority: String) -> Bool {
        var host = authority
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            host = String(host[...close])
        } else if let colon = host.lastIndex(of: ":") {
            host = String(host[..<colon])
        }
        return InferenceNodeDefaults.isLoopbackBindHost(host)
    }

    /// Rewrite the single address-prefix line to `origin`. A claim without the
    /// line, or a call without a resolved origin, passes through unchanged.
    static func addressed(_ claim: String, origin: String?) -> String {
        guard let origin, !origin.isEmpty, claim.contains(linePrefix) else { return claim }
        var lines = claim.components(separatedBy: "\n")
        for index in lines.indices {
            let line = lines[index]
            guard let range = line.range(of: linePrefix) else { continue }
            // Only the URL token is request-scoped. The rest of the line — the
            // Claude Code VM / container address — is fixed guidance and must
            // survive the rewrite.
            // Skip the separator too: the line may read `地址前缀：<url>` (full
            // width or ASCII colon) as well as `地址前缀 <url>`. Without this
            // the colon is taken for the end of the URL token and the origin is
            // inserted in front of the old address, leaving two URLs.
            let tail = line[range.upperBound...].drop(while: {
                $0 == " " || $0 == "\u{3000}" || $0 == ":" || $0 == "："
            })
            let urlEnd = tail.firstIndex(where: { character in
                character.unicodeScalars.contains { !urlScalars.contains($0) }
            }) ?? tail.endIndex
            lines[index] = String(line[..<range.upperBound]) + " " + origin
                + String(tail[urlEnd...])
            break
        }
        return lines.joined(separator: "\n")
    }

    /// The scalar set a URL token may contain (RFC 3986 unreserved + reserved +
    /// percent escape). The token ends at the first scalar outside it, so the
    /// guidance text that follows (CJK punctuation, a dash, a space) is kept
    /// without naming each separator.
    private static let urlScalars = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        + "-._~:/?#[]@!$&'()*+,;=%")
}

/// Pure cloud-relay contract mounting, lifted out of the HTTPServer extension.
///
/// Writes the contract into the wire's own system slot: `instructions`
/// (responses), `system` (anthropic), or the leading `system` message (chat).
/// The slot's text is replaced with contract + original, and the client's own
/// request stays as it was on its side.
///
/// The slot filler is the fallback for a cloud turn whose render did not carry
/// the contract itself (see `HTTPServer.carryingContract`); the render's own
/// attach plus `CloudOutbound`'s write-back is what put it on the request the
/// upstream normally receives.
enum ConsumptionContractRenderer {
    static let marker = ISConsumptionProtocol.marker

    struct RelayResult {
        let body: [String: Any]
        let trace: String?
    }

    /// The consumption protocol is a code constant (`ISConsumptionProtocol`);
    /// `additions` are the optional extras (`contract@owner`, the Settings
    /// append field). The block is written into the wire's own system slot.
    static func relay(
        _ json: [String: Any],
        wire: ConsumptionContractWire,
        additions: [String],
        origin: String? = nil
    ) -> RelayResult {
        let block = ISConsumptionProtocol.block(additions: additions, origin: origin)
        return relayBlock(
            json, wire: wire, block: block, marker: marker,
            tag: "CONTRACT", bytes: block.utf8.count, note: "")
    }

    /// `/is-refine`: the same slot, the IS refinement protocol instead of the
    /// consumption contract.
    static func relayRefine(
        _ json: [String: Any], wire: ConsumptionContractWire, mode: String
    ) -> RelayResult {
        let block = ISRefineProtocol.block(mode: mode)
        return relayBlock(
            json, wire: wire, block: block, marker: ISRefineProtocol.marker,
            tag: "REFINE", bytes: block.utf8.count, note: " mode=\(mode)")
    }

    /// Writes `block` into the wire's own system slot. The marker is what an
    /// already-prefixed slot is recognised by; `note` is the extra trace text
    /// (the contract has none — its trace line is a fixed shape).
    /// The other protocol's marker counts too: consumption and refinement share
    /// this slot and are alternatives, never stacked — a slot carrying one must
    /// not get the other written on top of it.
    private static func slotCarriesProtocol(_ text: String, marker: String) -> Bool {
        let other = marker == ISConsumptionProtocol.marker
            ? ISRefineProtocol.marker : ISConsumptionProtocol.marker
        return text.contains(marker) || text.contains(other)
    }

    private static func relayBlock(
        _ json: [String: Any],
        wire: ConsumptionContractWire,
        block: String,
        marker: String,
        tag: String,
        bytes: Int,
        note: String
    ) -> RelayResult {
        var body = json
        let trace: String
        switch wire {
        case .responses:
            let existing = body["instructions"] as? String ?? ""
            guard !slotCarriesProtocol(existing, marker: marker) else {
                return RelayResult(body: json, trace: nil)
            }
            body["instructions"] = existing.isEmpty ? block : block + "\n\n" + existing
            trace = "[\(tag)] relay wire=responses slot=instructions bytes=\(bytes)\(note)"
        case .anthropic:
            switch body["system"] {
            case let text as String:
                guard !slotCarriesProtocol(text, marker: marker) else {
                    return RelayResult(body: json, trace: nil)
                }
                body["system"] = block + "\n\n" + text
            case let blocks as [[String: Any]]:
                guard !blocks.contains(where: {
                    ($0["text"] as? String).map { slotCarriesProtocol($0, marker: marker) } ?? false
                }) else {
                    return RelayResult(body: json, trace: nil)
                }
                body["system"] = [["type": "text", "text": block]] + blocks
            default:
                body["system"] = block
            }
            trace = "[\(tag)] relay wire=anthropic slot=system"
                + (note.isEmpty ? "" : " bytes=\(bytes)\(note)")
        case .chat:
            var messages = body["messages"] as? [[String: Any]] ?? []
            var inserted = 0
            if var first = messages.first, (first["role"] as? String) == "system" {
                if let text = first["content"] as? String {
                    guard !slotCarriesProtocol(text, marker: marker) else {
                        return RelayResult(body: json, trace: nil)
                    }
                    first["content"] = block + "\n\n" + text
                } else if let parts = first["content"] as? [[String: Any]] {
                    guard !parts.contains(where: {
                        ($0["text"] as? String).map {
                            slotCarriesProtocol($0, marker: marker)
                        } ?? false
                    }) else {
                        return RelayResult(body: json, trace: nil)
                    }
                    first["content"] = [["type": "text", "text": block]] + parts
                } else {
                    first["content"] = block
                }
                messages[0] = first
            } else {
                messages.insert(["role": "system", "content": block], at: 0)
                inserted = 1
            }
            body["messages"] = messages
            trace = "[\(tag)] relay wire=chat slot=messages[0] inserted=\(inserted)"
                + (note.isEmpty ? "" : " bytes=\(bytes)\(note)")
        }
        return RelayResult(body: body, trace: trace)
    }
}
