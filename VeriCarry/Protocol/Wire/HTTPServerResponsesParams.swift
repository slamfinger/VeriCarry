import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension HTTPServer {

    // MARK: - Responses Parameters

    // The pure rules live in `ResponsesRequestContract`; these wrappers keep
    // the existing `HTTPServer.*` entry points and emit the HTTP-layer traces.

    typealias ReasoningEffortDisposition = ResponsesRequestContract.ReasoningEffortDisposition

    static func unsupportedResponsesFields(in json: [String: Any]) -> [String] {
        ResponsesRequestContract.unsupportedFields(in: json)
    }

    static func responsesPayloadError(
        in json: [String: Any],
        requestedModelID: String?,
        primaryModelID: String
    ) -> String {
        // A single message for five different parse failures is anonymous. Log
        // the SHAPE (counts, item types, key names) never the content, so the
        // failing clause is recoverable without a rebuild.
        let items = (json["input"] as? [[String: Any]]) ?? []
        let types = Set(items.compactMap { $0["type"] as? String }).sorted()
        let roles = Set(items.compactMap { $0["role"] as? String }).sorted()
        let sample = items.prefix(4).map { $0.keys.sorted().joined(separator: "|") }
        let tools = (json["tools"] as? [[String: Any]]) ?? []
        let toolShapes = tools.map { tool -> String in
            let type = (tool["type"] as? String) ?? "function"
            let name = ((tool["function"] as? [String: Any])?["name"] as? String)
                ?? (tool["name"] as? String) ?? "-"
            return "\(type):\(name)"
        }
        // `route=-` says only that no model parsed, not which string the client sent,
        // discarding the only diagnostic clue; the log must preserve the raw slug
        // (e.g. a desktop sends a bailian slug to provider=vericarry and gets a 400).
        let rawModel = (json["model"] as? String) ?? "<non-string>"
        RuntimeTraceLogger.shared.trace(
            "[PROTOCOL] responses_reject input=\(items.count) types=\(types) "
                + "roles=\(roles) previous=\(json["previous_response_id"] != nil) "
                + "instructions=\(json["instructions"] != nil) "
                + "tools=\(toolShapes) sample=\(sample) route=\(requestedModelID ?? "-") "
                + "model_raw=\(rawModel)")
        guard let requestedModelID else {
            // "Unknown or missing model" is inaccurate: a missing field falls back
            // to the primary model; reaching here means the string is not in /v1/models
            // State the received string and valid-id source; clients need not guess.
            return "Unknown model \"\(rawModel)\"; expected an id from GET /v1/models"
        }
        if let violation = responsesAdvisoryViolation(
            in: json,
            requestedModelID: requestedModelID,
            primaryModelID: primaryModelID) {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] responses_advisory rejected=\(violation) "
                    + "route=\(requestedModelID)")
            if violation.hasPrefix("reasoning"),
               let effort = responsesReasoningEffort(in: json) {
                traceResponsesReasoning(
                    requested: effort,
                    applied: nil,
                    disposition: .unsupported,
                    route: requestedModelID)
            }
            return Self.advisoryFieldError(violation: violation)
        }
        return "Invalid input or previous_response_id payload"
    }

    static func responsesReasoningEffort(in json: [String: Any]) -> String? {
        ResponsesRequestContract.reasoningEffort(in: json)
    }

    static func responsesReasoningTraceLine(
        requested: String?,
        applied: String?,
        disposition: ReasoningEffortDisposition,
        route: String
    ) -> String {
        ResponsesRequestContract.reasoningTraceLine(
            requested: requested,
            applied: applied,
            disposition: disposition,
            route: route)
    }

    static func traceResponsesReasoning(
        requested: String?,
        applied: String?,
        disposition: ReasoningEffortDisposition,
        route: String
    ) {
        RuntimeTraceLogger.shared.trace(responsesReasoningTraceLine(
            requested: requested,
            applied: applied,
            disposition: disposition,
            route: route))
    }

    static func advisoryFieldError(violation: String) -> String {
        ResponsesRequestContract.advisoryFieldError(violation: violation)
    }

    /// What is refused here is a *contradiction*, not a value VeriCarry merely
    /// cannot honour. A tier, a summary request or an `include` list is
    /// advisory: the provider decides what to honour, and VeriCarry records what
    /// it actually did. Refusing those rejects real clients — codex sends
    /// `effort: high`, `summary: auto` and `include: reasoning.encrypted_content`
    /// on every turn, so each such rule is one more gate that makes a local
    /// model unusable.
    static func respAdvisoryFieldsSupported(
        in json: [String: Any],
        requestedModelID: String,
        primaryModelID: String
    ) -> Bool {
        responsesAdvisoryViolation(
            in: json, requestedModelID: requestedModelID, primaryModelID: primaryModelID
        ) == nil
    }

    /// Nil means the advisory fields are acceptable. Anything else names the
    /// clause that refused: a bare 400 leaves both the client and the operator
    /// to reconstruct "which advisory field was rejected" by hand.
    static func responsesAdvisoryViolation(
        in json: [String: Any],
        requestedModelID: String,
        primaryModelID: String
    ) -> String? {
        let check = ResponsesRequestContract.advisoryCheck(
            in: json, requestedModelID: requestedModelID)
        for line in check.traces {
            RuntimeTraceLogger.shared.trace(line)
        }
        return check.violation
    }

    func parseResponsesParams(
        _ json: [String: Any],
        headers: [String: String] = [:]
    ) -> ResponsesParsedRequest? {
        guard let selectedModelID = requestedModelID(from: json),
              Self.respAdvisoryFieldsSupported(
                in: json, requestedModelID: selectedModelID, primaryModelID: modelId),
              !usesLocalSnapshotFeatures(
                json, requestedModelID: selectedModelID) else {
            return nil
        }

        // Guardrail, not gate: unknown fields are reported, then ignored—not a 400.
        // This path renders the local chat form, so a Responses-only field like
        // `text` has no slot to forward and ignoring it is correct; it must still
        // be logged, otherwise it is silent parameter loss.
        let extraFields = Self.unsupportedResponsesFields(in: json)
        if !extraFields.isEmpty {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] responses_extra_fields ignored=\(extraFields) "
                    + "route=\(selectedModelID)")
        }

        let responseId =
            "resp-\(UUID().uuidString.lowercased())"

        let rawInput =
            json["input"]

        // IR is the parse of record for the Responses surface: the wire form is
        // produced from it, so there is one reading of a request, not two.
        let conversation: IRConversation
        do {
            conversation = try ResponsesIRAdapter().adapt(
                input: rawInput.map { JSONValue.any($0) } ?? .null,
                instructions: json["instructions"] as? String,
                tools: (json["tools"] as? [Any]).map { $0.map { JSONValue.any($0) } })
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] responses_ir_rejected error=\(error) route=\(selectedModelID)")
            return nil
        }
        IRTrace.emit("responses", .success(conversation))
        let currentInputMessages = conversation.renderResponsesMessages()
        guard !currentInputMessages.isEmpty else {
            return nil
        }
        // The host prepends the consumption protocol to `instructions` before
        // this parse (HTTPServer.carryingContract). That block is a system
        // message, so it must not make an `input` that produced no readable
        // message look like a turn: check the input on its own, or a malformed
        // request comes back 200 with nothing to answer.
        let inputOnly: IRConversation
        do {
            inputOnly = try ResponsesIRAdapter().adapt(
                input: rawInput.map { JSONValue.any($0) } ?? .null,
                instructions: nil, tools: nil)
        } catch {
            return nil
        }
        guard !inputOnly.renderResponsesMessages().isEmpty else {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] responses_input_unreadable route=\(selectedModelID)")
            return nil
        }

        // One reader: the IR above already read `tools`, flattening codex's
        // namespace groups into their members and keeping `custom` / host tools
        // as opaque specs. A second reader here used to drop every non-function
        // declaration — most of what codex sends — so the engine saw a turn with
        // almost no tools.
        let tools: [JSONValue]? =
            json.keys.contains("tools") && !(json["tools"] is NSNull)
            ? conversation.renderChatTools()
            : nil

        guard let toolChoice = ToolChoiceSelection.parse(json["tool_choice"]),
              isToolChoiceSelectionValid(toolChoice, tools: tools) else {
            return nil
        }
        var config = extractConfig(from: json)
        config.reasoningEffort = nil
        if let effort = Self.responsesReasoningEffort(in: json) {
            if !isCloudModel(selectedModelID) {
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "disableThinking=\(config.disableThinking)",
                    disposition: .coerced,
                    route: selectedModelID)
            } else {
                config.reasoningEffort = effort
                Self.traceResponsesReasoning(
                    requested: effort,
                    applied: "reasoning_effort=\(effort)",
                    disposition: .applied,
                    route: selectedModelID)
            }
        }
        config.toolChoice = toolChoice

        guard
            let identity =
                resolveResponsesIdentity(
                    from: json,
                    headers: headers,
                    responseId: responseId
                )
        else {
            print(
                "[VeriCarry Protocol] " +
                "[RESPONSES] identity resolution failed"
            )

            return nil
        }

        let ingress = IRNormalization(surface: .responses, conversation: conversation)

        let split =
            splitResponsesEnvelope(
                currentInputMessages
            )

        let effectivePreamble:
            [JSONValue]

        if let parent =
            identity.parentResponseId
                .flatMap({
                    responsesStore.get($0)
                }) {

            effectivePreamble =
                split.preambleMessages.isEmpty
                ? parent.preambleMessages
                : split.preambleMessages

        } else {
            effectivePreamble =
                split.preambleMessages
        }

        let parent =
            identity.parentResponseId.flatMap {
                responsesStore.get($0)
            }

        let canonicalMessages =
            mergeResponsesMessages(
                parent: parent,
                currentPreamble: effectivePreamble,
                currentHistory: split.historyMessages
            )

        let parentHistoryCount =
            parent?.historyMessages.count ?? 0

        print(
            "[VeriCarry Protocol] " +
            "[SESSION] " +
            "endpoint=responses " +
            "agent=\(identity.agentId ?? "default") " +
            "session=\(identity.sessionId) " +
            "branch=\(identity.logicalBranchId) " +
            "source=\(identity.source) " +
            "previous=\(identity.parentResponseId ?? "-") " +
            "input=\(currentInputMessages.count) " +
            "parentHistory=\(parentHistoryCount) " +
            "canonical=\(canonicalMessages.count)"
        )

        return ResponsesParsedRequest(
            agentId: identity.agentId,
            sessionId: identity.sessionId,
            logicalBranchId: identity.logicalBranchId,
            currentInputMessages: currentInputMessages,
            canonicalMessages: canonicalMessages,
            ingress: ingress,
            tools: tools,
            config: config,
            responseId: responseId,
            preambleMessages: effectivePreamble,
            currentHistoryMessages: split.historyMessages,
            parent: parent
        )
    }
}
