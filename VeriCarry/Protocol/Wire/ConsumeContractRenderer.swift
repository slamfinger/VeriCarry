import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

enum ConsumptionContractWire {
    case chat
    case responses
    case anthropic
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
    static let marker = "[VeriCarry IS 消费协议]"

    struct RelayResult {
        let body: [String: Any]
        let trace: String?
    }

    static func relay(
        _ json: [String: Any],
        wire: ConsumptionContractWire,
        claim: String,
        noteID: String
    ) -> RelayResult {
        guard !claim.isEmpty else { return RelayResult(body: json, trace: nil) }
        let block = marker + " note_id: " + noteID + "\n" + claim
        var body = json
        let trace: String
        switch wire {
        case .responses:
            let existing = body["instructions"] as? String ?? ""
            guard !existing.contains(marker) else {
                return RelayResult(body: json, trace: nil)
            }
            body["instructions"] = existing.isEmpty ? block : block + "\n\n" + existing
            trace = "[CONTRACT] relay wire=responses slot=instructions bytes="
                + "\(claim.utf8.count)"
        case .anthropic:
            switch body["system"] {
            case let text as String:
                guard !text.contains(marker) else {
                    return RelayResult(body: json, trace: nil)
                }
                body["system"] = block + "\n\n" + text
            case let blocks as [[String: Any]]:
                guard !blocks.contains(where: {
                    ($0["text"] as? String)?.contains(marker) == true
                }) else {
                    return RelayResult(body: json, trace: nil)
                }
                body["system"] = [["type": "text", "text": block]] + blocks
            default:
                body["system"] = block
            }
            trace = "[CONTRACT] relay wire=anthropic slot=system"
        case .chat:
            var messages = body["messages"] as? [[String: Any]] ?? []
            var inserted = 0
            if var first = messages.first, (first["role"] as? String) == "system" {
                if let text = first["content"] as? String {
                    guard !text.contains(marker) else {
                        return RelayResult(body: json, trace: nil)
                    }
                    first["content"] = block + "\n\n" + text
                } else if let parts = first["content"] as? [[String: Any]] {
                    guard !parts.contains(where: {
                        ($0["text"] as? String)?.contains(marker) == true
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
            trace = "[CONTRACT] relay wire=chat slot=messages[0] inserted=\(inserted)"
        }
        return RelayResult(body: body, trace: trace)
    }
}
