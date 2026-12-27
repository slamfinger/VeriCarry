import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Pure Responses request-contract rules, lifted out of the HTTPServer
/// extension so they can be read and tested without an HTTP connection.
///
/// Nothing here reads HTTPServer state, the Responses store, the ES/IS
/// database or a process-wide switch. Trace lines the HTTP layer emits are
/// returned to the caller instead of being logged here.
enum ResponsesRequestContract {

    /// Fields the *local* path reads or maps. This is NOT an admission list:
    /// anything outside it is traced and ignored (see `parseResponsesParams`),
    /// never refused. A cloud profile on the Responses wire never reaches this
    /// code — its body is relayed verbatim. On the local path a Responses-only
    /// field like `text` has nowhere to go, so dropping it is correct and
    /// dropping it silently is not; a hard 400 kills a real codex turn.
    private static let supportedFields: Set<String> = [
        "model", "input", "instructions", "previous_response_id",
        "tools", "tool_choice", "parallel_tool_calls", "store", "stream",
        "temperature", "top_p", "max_output_tokens", "max_completion_tokens", "max_tokens",
        "reasoning", "include", "prompt_cache_key",
        "top_k", "min_p", "repeat_penalty", "presence_penalty",
        "disable_thinking", "enable_thinking", "kvCache",
        "agent_id", "agent", "session_id", "conversation_id", "thread_id", "threadId",
        "branch_id", "logical_branch_id", "request_id", "metadata", "client_metadata",
        "fork_from_branch", "root_id", "root_ids",
    ]

    static func unsupportedFields(in json: [String: Any]) -> [String] {
        json.keys.filter { !supportedFields.contains($0) }.sorted()
    }

    static func reasoningEffort(in json: [String: Any]) -> String? {
        (json["reasoning"] as? [String: Any])?["effort"] as? String
    }

    static func reasoningTraceLine(
        requested: String?,
        applied: String?,
        disposition: ReasoningEffortDisposition,
        route: String
    ) -> String {
        "[PROTOCOL] responses_reasoning"
            + " requested=\(requested ?? "-")"
            + " applied=\(applied ?? "-")"
            + " disposition=\(disposition.rawValue)"
            + " route=\(route)"
    }

    enum ReasoningEffortDisposition: String {
        case applied
        /// Accepted, but not honourable as asked: the local engine has a
        /// two-state thinking switch, so every tier lands on the same one. Said
        /// out loud rather than reported as `applied`, which would read as if the
        /// requested tier had been honoured.
        case coerced
        case unsupported
        case failed
    }

    /// Names the clause that failed the advisory gate; a generic message makes
    /// a fail-closed 400 impossible to act on. It must report the violation
    /// itself: naming `reasoning effort` for a rejection that came from
    /// `summary` or `include` sends the operator to the wrong field.
    static func advisoryFieldError(violation: String) -> String {
        "Unsupported Responses advisory field: \(violation)"
    }

    /// The pure advisory verdict plus the trace lines the HTTP layer should
    /// emit for accepted advisory fields it ignored.
    struct AdvisoryCheck: Equatable {
        let violation: String?
        let traces: [String]
    }

    /// What is refused here is a *contradiction*, not a value VeriCarry merely
    /// cannot honour. A tier, a summary request or an `include` list is
    /// advisory: the provider decides what to honour, and VeriCarry records what
    /// it actually did. Refusing those rejects real clients — codex sends
    /// `effort: high`, `summary: auto` and `include: reasoning.encrypted_content`
    /// on every turn, so each such rule is one more gate that makes a local
    /// model unusable.
    ///
    /// Nil violation means the advisory fields are acceptable. Anything else
    /// names the clause that refused: a bare 400 leaves both the client and the
    /// operator to reconstruct "which advisory field was rejected" by hand.
    static func advisoryCheck(
        in json: [String: Any],
        requestedModelID: String
    ) -> AdvisoryCheck {
        var traces: [String] = []
        if let raw = json["reasoning"] {
            guard let reasoning = raw as? [String: Any],
                  let effort = reasoning["effort"] as? String
            else { return AdvisoryCheck(violation: "reasoning shape", traces: traces) }
            let extra = reasoning.keys
                .filter { $0 != "effort" && $0 != "summary" }.sorted()
            if !extra.isEmpty {
                return AdvisoryCheck(violation: "reasoning.keys=\(extra)", traces: traces)
            }
            // `summary` asks the provider to report its reasoning back. It is
            // not a switch; the response simply carries no summary field here.
            if let rawSummary = reasoning["summary"] {
                guard rawSummary is String else {
                    return AdvisoryCheck(
                        violation: "reasoning.summary shape", traces: traces)
                }
            }
            if effort == "none" {
                if json["enable_thinking"] as? Bool == true
                    || json["disable_thinking"] as? Bool == false {
                    return AdvisoryCheck(
                        violation: "effort=none with explicit thinking switch", traces: traces)
                }
            }
            // Every other tier is accepted on both routes. On a forwarded route
            // the provider decides what it can honour; on a local route the
            // engine has only an on/off thinking switch, so the tier is coerced
            // and recorded (`disposition=coerced`) rather than refused. Refusing
            // it makes every client that sends `high` by default unusable
            // against a local model.
        }
        if let include = json["include"] {
            guard let list = include as? [String] else {
                return AdvisoryCheck(violation: "include shape", traces: traces)
            }
            // `include` lists response fields the provider should add. VeriCarry
            // adds none of them, and every client must tolerate their absence;
            // refusing the turn over a field VeriCarry does nothing with rejects
            // clients that always send `reasoning.encrypted_content`.
            if !list.isEmpty {
                traces.append(
                    "[PROTOCOL] responses_include ignored=\(list) "
                        + "route=\(requestedModelID)")
            }
        }
        // Cache keys are advisory; VeriCarry's identity-bound prefix keys stay
        // authoritative, so an empty or odd key is ignored rather than refused.
        if let key = json["prompt_cache_key"], !(key is String) {
            traces.append(
                "[PROTOCOL] prompt_cache_key ignored route=\(requestedModelID)")
        }
        return AdvisoryCheck(violation: nil, traces: traces)
    }

}
