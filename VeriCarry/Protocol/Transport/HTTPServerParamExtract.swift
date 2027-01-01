import Foundation
import LOCALBCore
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
import VeriCarrySocketTransport
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {
    // MARK: - Parameter Extraction

    /// Validate the protocol-level tool choice against the declarations that
    /// reached the runtime. Required/named choices without a matching function
    /// are rejected before any model work starts.
    func isToolChoiceSelectionValid(
        _ selection: ToolChoiceSelection,
        tools: [JSONValue]?
    ) -> Bool {
        switch selection.mode {
        case .auto:
            return true
        case .none:
            // Declared schemas are legal; the runtime enforces the prohibition.
            return true
        case .required, .function:
            let functionNames = (tools ?? []).compactMap { value -> String? in
                guard case .object(let tool) = value,
                      case .string(let type)? = tool["type"],
                      type == "function",
                      case .object(let function)? = tool["function"],
                      case .string(let name)? = function["name"],
                      !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                return name
            }
            guard !functionNames.isEmpty else { return false }
            if selection.mode == .required { return true }
            guard let requiredName = selection.functionName else { return false }
            return functionNames.contains(requiredName)
        }
    }


    /// IDs visible to Agents through /v1/models. Duplicate extra IDs are
    /// suppressed so a Cloud API default host cannot publish its model twice.
    var availableModelIDs: [String] {
        var seen: Set<String> = [modelId]
        return [modelId] + additionalModelEntriesProvider().compactMap { entry in
            guard let identifier = entry["id"] as? String,
                  !identifier.isEmpty,
                  seen.insert(identifier).inserted else { return nil }
            return identifier
        }
    }

    /// Missing model preserves the existing default (the primary/local model).
    ///
    /// A model id is a route, not a label: it is accepted only when this host can
    /// serve that exact name — a configured wire, a name on disk (the hardware
    /// serves one engine, so a name on disk IS a local switch), or the id serving
    /// now. A name none of those cover is not answered under some other model's
    /// name; `resolveRequestedModel` probes configured providers first, and a name
    /// nobody lists is refused.
    ///
    /// The id is taken as the route. A `cloud:` prefix left in an old config is
    /// stripped (`ModelRouteID.normalize`) so a rename never rejects a round;
    /// routing itself tests for `/`, not for a prefix.
    func requestedModelID(from json: [String: Any]) -> String? {
        guard json.keys.contains("model") else { return modelId }
        guard let raw = json["model"] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = ModelRouteID.normalize(trimmed)
        // Resolve `local` at entry to the serving model: downstream attribution,
        // summary, and branch checks see real ids; the alias never reaches the ledger.
        // `loaded` is the arbitration's view and can be nil in a runtime that was
        // started directly (tests, LOCALB); `modelId` is this server's own model and
        // is the honest fallback — falling back to the alias itself leaked `local`
        // into every downstream comparison (a `local` + `fork_from_branch`
        // request was refused as a cloud-style mix, which is the opposite of what
        // the alias means).
        let requested = normalized == ModelRouteID.localAlias
            ? (ModelArbitration.current.loaded ?? modelId)
            : normalized
        guard !requested.isEmpty else { return nil }
        if availableModelIDs.contains(requested) {
            // No per-resolution trace: this function is read several times per
            // request, and the resolved id is already on the response and in the
            // ledger. Only a name nobody serves is worth a line.
            return requested
        }
        if servableModelID(requested) { return requested }
        RuntimeTraceLogger.shared.trace("[PROTOCOL] unknown_model name=\(trimmed)")
        return nil
    }

    /// The id a client may store and send back on its next turn. The listener's
    /// own `modelId` is an internal pseudo-route ("vericarry-information-space"),
    /// not a model: echoing it teaches a client a name that no request can be
    /// routed to, and the next round is refused. Answer with what actually
    /// serves, or the `local` alias the host resolves at load.
    func reportedModelID(_ requested: String? = nil) -> String {
        guard let requested, requested != modelId else {
            return ModelArbitration.current.loaded ?? ModelRouteID.localAlias
        }
        return requested
    }

    /// One criterion for both readers of `model`: the request may name a wire
    /// this host configured, a name on disk (the hardware serves one engine, so a
    /// name on disk IS a local switch), the id serving now, or the `local` alias.
    private func servableModelID(_ id: String) -> Bool {
        if id == ModelRouteID.localAlias || availableModelIDs.contains(id) {
            return true
        }
        let arbitration = ModelArbitration.current
        return ModelHubCatalog.plan(for: id) != nil
            || arbitration.loaded == id
            || arbitration.loading == id
    }

    /// Cloud means "this host does not load it". `ModelRouteID.isCloud` can only
    /// test for the `/` of an `org/name`, so a model chosen from an arbitrary
    /// directory — a bare name this host has weights for — would read as cloud and
    /// lose the local engine's knobs. The catalogue answers that one question.
    func isCloudModel(_ id: String?) -> Bool {
        guard let raw = id else { return false }
        let normalized = ModelRouteID.normalize(raw)
        return ModelHubCatalog.plan(for: normalized) == nil
            && ModelRouteID.isCloud(normalized)
    }

    struct ModelResolutionRefusal: Sendable, Equatable {
        let message: String
        let status: Int
    }

    /// A request may name a model this host has never seen: a provider's list can
    /// change after startup, or the name may belong to a profile whose probe ran
    /// before that provider was configured. Before parsing, ask every configured
    /// provider whether it lists the id; only a provider's own list turns an
    /// unknown name into a route. A name nobody lists is refused — never served
    /// under the local model's name.
    ///
    /// The distinction between a completed list that omits the name (404) and a
    /// provider that could not be asked (503) is kept, so a transient network
    /// failure does not tell the client its model name is wrong.
    func resolveRequestedModelRefusal(
        _ json: [String: Any]
    ) async -> ModelResolutionRefusal? {
        guard json.keys.contains("model") else { return nil }
        guard let raw = json["model"] as? String else {
            return ModelResolutionRefusal(
                message: "model must be a string", status: 400)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ModelResolutionRefusal(
                message: "model must be a non-empty string", status: 400)
        }
        let normalized = ModelRouteID.normalize(trimmed)
        if servableModelID(normalized) { return nil }
        if let probe = unknownModelProbe {
            switch await probe(normalized) {
            case .listed:
                return nil
            case .notListed:
                break
            case .unavailable(let reason):
                RuntimeTraceLogger.shared.trace(
                    "[PROTOCOL] unknown_model name=\(trimmed) outcome=unavailable")
                return ModelResolutionRefusal(
                    message: "Cloud model \"\(trimmed)\" could not be verified: "
                        + "provider probe failed (\(reason)); retry shortly",
                    status: 503)
            }
        } else {
            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] unknown_model name=\(trimmed) outcome=no_probe")
        }
        return ModelResolutionRefusal(
            message: "Unknown model \"\(trimmed)\": not a local model, and no "
                + "configured cloud provider lists it",
            status: 404)
    }

    /// String-only view kept for callers and tests that do not need the status.
    func resolveRequestedModel(_ json: [String: Any]) async -> String? {
        await resolveRequestedModelRefusal(json)?.message
    }

    /// A model this endpoint's wire has no route for, but another wire declares.
    /// The refusal names the wires from the routing table itself; no endpoint
    /// list is spelled here. nil = not a cloud model on another wire, so the
    /// local path keeps the request.
    func cloudWireMismatchRefusal(
        _ requested: String, wire: CloudAPIProfile.Wire
    ) -> ModelResolutionRefusal? {
        let declared = (cloudModelWiresProvider?(requested) ?? [])
            .filter { $0 != wire }
        guard !declared.isEmpty else { return nil }
        let listed = declared
            .map { "\($0.rawValue) (\($0.endpointPath))" }
            .joined(separator: ", ")
        return ModelResolutionRefusal(
            message: "Model \"\(requested)\" is not declared on the "
                + "\(wire.rawValue) wire (\(wire.endpointPath)); it is declared on: "
                + listed + ". Add a profile with the \(wire.label) wire for this "
                + "model, or an alias, in the Cloud API settings.",
            status: 400)
    }

    /// `fork_from_branch` relies on a local runtime's branch authority. A request
    /// routed to a Cloud API model must not accidentally exercise that local
    /// authority under a different model identity.
    func usesLocalSnapshotFeatures(
        _ json: [String: Any],
        requestedModelID: String
    ) -> Bool {
        // Only a CLOUD route is the hazard named above. `isCloud` alone cannot
        // answer it (a bare name is "cloud" by shape), so the serving model is
        // exempted first — that is what kept a test harness whose `modelId` is a
        // bare name working — and a local `org/name` is local by the same
        // criterion the router uses.
        guard requestedModelID != modelId,
              isCloudModel(requestedModelID)
        else { return false }
        return json.keys.contains("fork_from_branch")
    }

    func extractConfig(
        from json: [String: Any]
    ) -> ModelConfig {

        // UI model settings are the fallback: fields the request leaves unset take
        // UI values, while explicit fields override them. Sampling parameters on the
        // model page apply to protocol requests rather than ModelConfig defaults.
        var config = baseConfigProvider()
        config.requestedModelID = requestedModelID(from: json) ?? modelId

        // Only an explicit client value counts: `requestedMaxTokens` is non-nil only
        // when set; cloud forwarding then sends `max_tokens`, else provider default.
        config.requestedMaxTokens = nil
        if let maxTokens =
            json["max_completion_tokens"] as? Int
            ?? json["max_output_tokens"] as? Int
            ?? json["max_tokens"] as? Int {

            // A non-positive budget is not a valid request: clamp it to one
            // token at the boundary so the local engine, the usage echo and
            // the cloud forwarder all see the same value instead of the local
            // path falling back to the model default while the provider gets
            // the raw number.
            let bounded = max(1, maxTokens)
            config.maxTokens = bounded
            config.requestedMaxTokens = bounded
        }

        // Sampling values are clamped to their documented domains: the local
        // samplers do not reject a negative temperature (it inverts the
        // distribution) and a non-finite value would poison every logit.
        if let value = Self.clampedSamplingValue(json["temperature"], 0...2) {
            config.temperature = value
        }

        if let value = Self.clampedSamplingValue(json["top_p"], 0...1) {
            config.topP = value
        }

        if let value =
            json["top_k"] as? Int {

            config.topK =
                max(0, value)
        }

        if let value = Self.clampedSamplingValue(json["min_p"], 0...1) {
            config.minP = value
        }

        if let value = Self.clampedSamplingValue(json["repeat_penalty"], 0...20) {
            config.repeatPenalty = value
        }

        if let value = Self.clampedSamplingValue(json["presence_penalty"], -2...2) {
            config.presencePenalty = value
        }

        if let disableThinking =
            json["disable_thinking"] as? Bool {

            config.disableThinking =
                disableThinking

        } else if let enableThinking =
                    json["enable_thinking"] as? Bool {

            config.disableThinking =
                !enableThinking
        }

        // Request-level KV config: a `kvFingerprint` change invalidates the old cache.
        if let kvObj = json["kvCache"] as? [String: Any] {
            var settings = KVCacheSettings()
            if let strategy = kvObj["strategy"] as? String {
                settings.strategy = strategy
            }
            if let maxTokens = kvObj["maxTokens"] as? Int {
                settings.maxTokens = maxTokens
            }
            if let preserved = kvObj["preservedPrefixTokens"] as? Int {
                settings.preservedPrefixTokens = preserved
            }
            config.kvCache = settings
        }

        return config
    }

    /// A finite client number, clamped to `range`. Non-numbers and non-finite
    /// values are ignored so the model's own configured value stays in force.
    static func clampedSamplingValue(
        _ raw: Any?, _ range: ClosedRange<Float>
    ) -> Float? {
        // JSON booleans bridge to NSNumber; `true` is not the number 1.
        guard let number = raw as? NSNumber, !JSONValue.isBoolean(number) else { return nil }
        let value = number.floatValue
        guard value.isFinite else { return nil }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}
