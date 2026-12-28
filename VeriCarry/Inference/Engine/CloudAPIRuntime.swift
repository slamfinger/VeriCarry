import Foundation
import Synchronization
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Outcome of asking the configured cloud providers about an unlisted model id.
///
/// A request may only distinguish "nobody called this name" from "the provider
/// could not be asked". The first is a stable 404; the second is transient and
/// must stay retryable instead of being remembered as a refusal.
nonisolated public enum CloudModelProbeOutcome: Sendable, Equatable {
    case listed
    case notListed
    case unavailable(reason: String)
}

/// One entry in the provider's `/models` list: `id` is the provider's own name,
/// and every other fact is only what the provider itself reports.
/// Absent means empty: a missing context length is not 128k, it is "unknown".
nonisolated struct ProbedCloudModel: Sendable, Equatable {
    let id: String
    var contextWindow: Int?
}

/// The provider's model list, read with the Key VeriCarry itself holds. Inference
/// no longer goes through this type: every declared wire is relayed verbatim by
/// the HTTP layer, so there is no request to rebuild and no stream to re-encode.
nonisolated final class OpenAICompatibleClient: @unchecked Sendable {
    enum Failure: LocalizedError, Sendable {
        case nonHTTPResponse
        case upstreamStatus(Int)
        case providerStreamError

        var errorDescription: String? {
            switch self {
            case .nonHTTPResponse:
                return "Cloud API returned a non-HTTP response"
            case .upstreamStatus(let status):
                return "Cloud API returned HTTP \(status)"
            case .providerStreamError:
                return "Cloud API reported an error inside the event stream"
            }
        }
    }

    /// Asks the provider which models it has, using the Key VeriCarry itself holds.
    /// The Agent never sees that Key or the provider; it only knows `/v1/models` ids.
    ///
    /// The remote list is what the provider says it has, not what this account
    /// can use. Probing stays here because the list belongs to the side holding
    /// the Key, but only provider-reported ids and provider-reported facts are
    /// accepted: anything missing stays empty rather than being guessed.
    static func probeModels(
        profile: CloudAPIProfile, apiKey: String
    ) async throws -> [ProbedCloudModel] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CloudAPIProfileError.missingRequiredField }

        var request = URLRequest(url: try profile.modelsURL())
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let (data, response) = try await URLSession(configuration: configuration)
            .data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw Failure.nonHTTPResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Failure.upstreamStatus(http.statusCode)
        }
        return parseModels(data)
    }

    /// Providers emit the list in an OpenAI-compatible shape:
    /// `{"data":[{"id":"…"}]}`. `{"models":[…]}` and a top-level array are also
    /// accepted, and an entry may be a string or an object with id/name —
    /// "compatible" is never one strict shape across real providers. Provider
    /// order is preserved and duplicate ids keep only their first occurrence.
    ///
    /// Also reads the facts real providers report in this same list. Context
    /// length matters most: a string-only id must not fall back to a 128k
    /// default. Field names differ per provider; absent means absent.
    static func parseModels(_ data: Data) -> [ProbedCloudModel] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let entries: [Any]
        if let object = root as? [String: Any] {
            entries = (object["data"] as? [Any])
                ?? (object["models"] as? [Any])
                ?? []
        } else if let array = root as? [Any] {
            entries = array
        } else {
            return []
        }

        var seen = Set<String>()
        var models: [ProbedCloudModel] = []
        for entry in entries {
            let id: String?
            let contextWindow: Int?
            if let text = entry as? String {
                id = text
                contextWindow = nil
            } else if let object = entry as? [String: Any] {
                id = (object["id"] as? String) ?? (object["name"] as? String)
                contextWindow = ["context_length", "context_window",
                                 "max_model_len", "max_context_length"]
                    .lazy
                    .compactMap { object[$0] as? Int }
                    .first
            } else {
                id = nil
                contextWindow = nil
            }
            guard let trimmedID = id?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmedID.isEmpty,
                  seen.insert(trimmedID).inserted
            else { continue }
            // Keep the reported window: occupancy must be measured against the
            // provider's own number, or a 1M-context model is scored against
            // 200K and reads as 5x over budget.
            ModelContextWindow.record(modelID: trimmedID, contextWindow: contextWindow)
            models.append(ProbedCloudModel(
                id: trimmedID,
                contextWindow: contextWindow))
        }
        return models
    }

    /// The ids-only view the panel and tests read; facts go through `parseModels`.
    static func parseModelIDs(_ data: Data) -> [String] {
        parseModels(data).map(\.id)
    }

}

/// A configured Cloud API generation target. The Agent-facing ID is the
/// provider's model name itself — no `cloud:` prefix. It cannot collide with
/// a local model ID by construction: every local ID is a HuggingFace
/// `org/name` path and thus contains `/`, which a provider model name never
/// does (`ModelRouteID`). Requests sent upstream use the provider's exact
/// configured model.
nonisolated final class CloudAPIGenerationProvider: @unchecked Sendable {
    let profile: CloudAPIProfile
    let routeModelID: String
    let providerModelID: String
    /// An empty `model` uses the one filled in by hand in the profile; every entry
    /// in the probed list becomes its own provider, routed by its original id.
    init(
        profile: CloudAPIProfile,
        apiKey: String,
        model: String? = nil,
        contextWindow: Int? = nil,
        routeID: String? = nil
    ) throws {
        _ = apiKey
        let trimmedModel = (model ?? profile.model)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw CloudAPIProfileError.missingRequiredField
        }
        let normalized = CloudAPIProfile(
            id: profile.id,
            name: profile.name,
            baseURL: profile.baseURL,
            model: trimmedModel,
            wire: profile.wire)
        try normalized.validate()
        self.profile = normalized
        // The name a client asks for (an alias) and the name the upstream reads
        // from `model` are two things; absent an alias they are the same string.
        let trimmedRoute = (routeID ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.routeModelID = trimmedRoute.isEmpty ? trimmedModel : trimmedRoute
        self.providerModelID = trimmedModel
        self.contextWindow = contextWindow
    }

    private let contextWindow: Int?

    /// Nothing is in flight here: generation is relayed by the HTTP layer, so
    /// this count is reported by that relay, not by a client owned here.
    var activeRequestCount: Int { 0 }

    var modelEntry: [String: Any] {
        var vericarry: [String: Any] = [
            "runtime": "cloud_api",
            // Which face carries this model: an agent must reach it on that wire,
            // and so must VeriCarry's own side calls.
            "wire": profile.wire.rawValue,
            "kv_representation": "unsupported",
            "local_kv_continuation": false,
        ]
        // Pass the context length through only when the provider reports it;
        // otherwise omit it so downstream never reads "unknown" as a number.
        if let contextWindow {
            vericarry["context_window"] = contextWindow
        }
        return [
            "id": routeModelID,
            "object": "model",
            "created": Int(Date().timeIntervalSince1970),
            "owned_by": "vericarry-cloud-api",
            "provider_model": providerModelID,
            "vericarry": vericarry,
        ]
    }

    /// A cloud model is answered on the wire it declares; a caller that reached
    /// the generation callback instead (the legacy text-completions endpoint had
    /// no passthrough) is told which endpoint carries it rather than being
    /// re-encoded into Chat Completions behind its back.
    func generate(
        requestId: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult {
        throw ServiceError.backendNotAvailable(
            "Cloud model \(routeModelID) is declared on the "
                + "\(profile.wire.rawValue) wire; this endpoint does not relay "
                + "cloud models. Call \(profile.wire.endpointPath).")
    }

    func cancel(requestId: String) {}
    func cancelAll() {}
}

/// One upstream VeriCarry can forward to verbatim: the declared wire plus the key to
/// present on it. Produced by a table lookup, never by probing the provider.
nonisolated public struct PassthroughRoute: Sendable {
    public let profile: CloudAPIProfile
    public let apiKey: String

    public init(profile: CloudAPIProfile, apiKey: String) {
        self.profile = profile
        self.apiKey = apiKey
    }
}

/// Thread-safe, replaceable Cloud API route table. Reconfiguring credentials
/// affects new requests immediately; in-flight requests retain the provider
/// instance that accepted them, so their cancellation still reaches the right
/// URLSession task after a profile change.
nonisolated public final class CloudAPIRouteRegistry: @unchecked Sendable {
    /// One route row: the wire a client reaches it on plus the name the client
    /// asks for. The same model id may be declared on two wires at once (one
    /// vendor's responses and anthropic endpoints), so the name alone is not
    /// the key.
    struct RouteKey: Hashable, Sendable {
        let wire: CloudAPIProfile.Wire
        let modelID: String
    }

    private struct State {
        /// The declarations actually in effect, keyed by wire and client-facing
        /// name. Each entry adds one row to `/v1/models`, so Agents can pick.
        var providers: [RouteKey: CloudAPIGenerationProvider] = [:]
        var active: [String: CloudAPIGenerationProvider] = [:]
    }

    private let state = Mutex(State())

    /// Where to look when a request names a model no route covers. The table
    /// holds only what each profile listed at startup, so a model the provider
    /// added since then has no route until it is probed again.
    var configuredProfiles: @Sendable () -> [CloudAPIProfile] = { [] }

    private let probes = Mutex<[String: Task<CloudModelProbeOutcome, Never>]>([:])

    /// A name nobody listed is remembered briefly: a client retrying a typo must
    /// not turn every turn into a fresh round of provider probes.
    private let refused = Mutex<[String: Date]>([:])
    private let refusalLifetime: TimeInterval = 60

    /// Seams for tests: the real provider list fetch and Keychain read are
    /// network / OS calls, while the admission rules above are pure. Replacing
    /// only the two I/O edges keeps the cached-refusal and retry semantics
    /// under test without a live provider.
    var profileModelLoader:
        @Sendable (CloudAPIProfile, String) async throws -> [ProbedCloudModel] = {
        profile, apiKey in
        try await OpenAICompatibleClient.probeModels(
            profile: profile, apiKey: apiKey)
    }

    var credentialReader:
        @Sendable (String) throws -> String? = { credentialID in
        try CloudAPIKeychainStore.shared.read(credentialID: credentialID)
    }

    public init() {}

    func install(_ provider: CloudAPIGenerationProvider?) {
        install(provider.map { [$0] } ?? [])
    }

    /// Replaces the whole declaration table. In-flight requests keep the provider
    /// they were accepted by in their `active` slot, so cancel still reaches it.
    func install(_ providers: [CloudAPIGenerationProvider]) {
        var table: [RouteKey: CloudAPIGenerationProvider] = [:]
        for provider in providers {
            Self.insert(provider, into: &table)
        }
        state.withLock { $0.providers = table }
        // A refresh is a new statement of what the host can reach; an earlier
        // "not listed" observation must not outlive it.
        refused.withLock { $0.removeAll() }
    }

    /// One row into a route table. Two declarations of the same `(wire, name)`
    /// — an alias colliding with another profile's model id, or two profiles
    /// listing the same name — resolve to the last one winning, and the swap is
    /// reported: silently it would hand the client to an upstream nobody chose.
    private static func insert(
        _ provider: CloudAPIGenerationProvider,
        into table: inout [RouteKey: CloudAPIGenerationProvider]
    ) {
        let key = RouteKey(
            wire: provider.profile.wire,
            modelID: provider.routeModelID)
        if let displaced = table[key],
           displaced.profile.id != provider.profile.id
               || displaced.providerModelID != provider.providerModelID {
            RuntimeTraceLogger.shared.trace(
                "[CLOUD_ROUTE] conflict wire=\(key.wire.rawValue) id=\(key.modelID) "
                    + "kept=\(provider.profile.name) displaced=\(displaced.profile.name)")
        }
        table[key] = provider
    }

    var modelEntries: [[String: Any]] {
        state.withLock { current in
            current.providers.keys
                .sorted { ($0.modelID, $0.wire.rawValue) < ($1.modelID, $1.wire.rawValue) }
                .compactMap { current.providers[$0]?.modelEntry }
        }
    }

    var modelIDs: [String] {
        state.withLock { Set($0.providers.keys.map(\.modelID)).sorted() }
    }

    /// Fallback when no model is specified: the lexicographically first name, so
    /// the default model never silently changes when the list is reordered.
    var defaultModelID: String? {
        modelIDs.first
    }

    var activeRequestCount: Int {
        state.withLock { $0.active.count }
    }

    func contains(modelID: String) -> Bool {
        state.withLock { current in
            CloudAPIProfile.Wire.allCases.contains { wire in
                current.providers[RouteKey(wire: wire, modelID: modelID)] != nil
            }
        }
    }

    /// Every wire a cloud model is declared on. Read only to explain a call on a
    /// wire that has no route for it, without hard-coding an endpoint list.
    func wires(forModelID modelID: String) -> [CloudAPIProfile.Wire] {
        state.withLock { current in
            CloudAPIProfile.Wire.allCases.filter { wire in
                current.providers[RouteKey(wire: wire, modelID: modelID)] != nil
            }
        }
    }

    /// Admits a name no configured list carried at startup. Only a provider's own
    /// `/models` answer turns it into a route: a name nobody lists stays unknown,
    /// so a typo is refused rather than answered under another model's name.
    /// Concurrent requests for the same new name share one probe.
    ///
    /// Only a completed list that does not contain the id is negative-cached.
    /// A failed connection, HTTP error, missing Key or invalid profile is
    /// `.unavailable`: it is not evidence about the model's existence, and
    /// caching it turned one transient probe failure into a minute of 404s.
    func probe(modelID: String) async -> CloudModelProbeOutcome {
        if contains(modelID: modelID) { return .listed }
        let recentlyRefused = refused.withLock { table -> Bool in
            guard let at = table[modelID] else { return false }
            if Date().timeIntervalSince(at) < refusalLifetime { return true }
            table[modelID] = nil
            return false
        }
        if recentlyRefused { return .notListed }
        let task = probes.withLock { table -> Task<CloudModelProbeOutcome, Never> in
            if let running = table[modelID] { return running }
            let task = Task { [self] in await probeAndInstall(modelID) }
            table[modelID] = task
            return task
        }
        let outcome = await task.value
        probes.withLock { $0[modelID] = nil }
        switch outcome {
        case .listed:
            refused.withLock { $0[modelID] = nil }
        case .notListed:
            // After the window the next request probes again, so a provider
            // that added the model later recovers on its own.
            refused.withLock { $0[modelID] = Date() }
        case .unavailable:
            // Never negative-cache an unanswered question; the next request
            // retries the provider immediately.
            break
        }
        return outcome
    }

    private func probeAndInstall(_ modelID: String) async -> CloudModelProbeOutcome {
        let profiles = configuredProfiles()
        guard !profiles.isEmpty else { return .notListed }
        var failures: [String] = []
        var probedEveryProfile = true
        var installedAny = false
        for profile in profiles {
            do {
                try profile.validate()
            } catch {
                probedEveryProfile = false
                failures.append("\(profile.name): \(error.localizedDescription)")
                continue
            }
            let apiKey: String
            do {
                guard let stored = try credentialReader(profile.credentialID) else {
                    probedEveryProfile = false
                    failures.append("\(profile.name): missing credential")
                    continue
                }
                apiKey = stored
            } catch {
                probedEveryProfile = false
                failures.append("\(profile.name): \(error.localizedDescription)")
                continue
            }
            let listed: [ProbedCloudModel]
            do {
                listed = try await profileModelLoader(profile, apiKey)
            } catch {
                probedEveryProfile = false
                failures.append("\(profile.name): \(error.localizedDescription)")
                continue
            }
            guard let model = listed.first(where: { $0.id == modelID }) else {
                continue
            }
            do {
                let provider = try CloudAPIGenerationProvider(
                    profile: profile, apiKey: apiKey, model: model.id,
                    contextWindow: model.contextWindow)
                state.withLock { current in
                    var table = current.providers
                    Self.insert(provider, into: &table)
                    current.providers = table
                }
                installedAny = true
                RuntimeTraceLogger.shared.trace(
                    "[CLOUD_ROUTE] probed id=\(modelID) "
                        + "wire=\(provider.profile.wire.rawValue) provider=\(profile.name)")
            } catch {
                probedEveryProfile = false
                failures.append("\(profile.name): \(error.localizedDescription)")
            }
        }
        // The same name can be declared on more than one wire (one vendor's
        // responses and anthropic endpoints): every profile that lists it gets
        // a route, not only the first one the loop met.
        if installedAny { return .listed }
        if probedEveryProfile { return .notListed }
        let reason = failures.isEmpty
            ? "provider probe failed" : failures.joined(separator: "; ")
        RuntimeTraceLogger.shared.trace(
            "[CLOUD_ROUTE] probe_unavailable id=\(modelID) reason=\(reason)")
        return .unavailable(reason: reason)
    }

    /// A same-wire upstream: the provider declared a protocol VeriCarry can forward
    /// verbatim instead of decoding to Chat Completions and re-encoding. Looked up
    /// per wire, so the same name may answer on several wires at once; nil means
    /// "no route for this name on this wire".
    func passthroughRoute(
        modelID: String, wire: CloudAPIProfile.Wire
    ) -> PassthroughRoute? {
        let profile = state.withLock {
            $0.providers[RouteKey(wire: wire, modelID: modelID)]?.profile
        }
        guard let profile else { return nil }
        guard let key = try? credentialReader(profile.credentialID) else { return nil }
        return PassthroughRoute(profile: profile, apiKey: key)
    }

    func generate(
        requestId: String,
        modelID: String,
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        onChunk: @escaping @Sendable (String) -> Void,
        onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult {
        let provider = state.withLock { current -> CloudAPIGenerationProvider? in
            for wire in CloudAPIProfile.Wire.allCases {
                if let provider = current.providers[
                    RouteKey(wire: wire, modelID: modelID)] {
                    current.active[requestId] = provider
                    return provider
                }
            }
            return nil
        }
        guard let provider else {
            // A local id that is on disk but not serving is a switch, not a
            // missing cloud route. Saying "cloud model is not configured" here
            // sent one operator looking at the wrong settings page.
            if modelID == ModelRouteID.localAlias
                || ModelHubCatalog.plan(for: modelID) != nil {
                switch ModelHubCatalog.localServe(modelID) {
                case .switching(let target):
                    throw ServiceError.backendNotAvailable(
                        "正在装载本地模型 \(target)（一次冷 prefill）；"
                            + "装好后重发这一轮即可，不需要再调 load 接口")
                case .serving(let id):
                    throw ServiceError.backendNotAvailable(
                        "\(id) 已在本机服务；当前监听者不是它的宿主，重发一次由它接手")
                case .nothingOnDisk:
                    break
                }
            }
            throw ServiceError.backendNotAvailable(
                "Cloud API model is not configured or no longer available: \(modelID)")
        }
        defer { state.withLock { $0.active[requestId] = nil } }
        return try await provider.generate(
            requestId: requestId,
            messages: messages,
            tools: tools,
            config: config,
            onChunk: onChunk,
            onToolCall: onToolCall,
            onReasoning: onReasoning)
    }

    /// Cancels only a request that this registry admitted to a Cloud provider.
    /// Local-runtime cancellation callbacks also visit this registry; falling
    /// back to the current provider would let an unrelated local request cancel
    /// a cloud request if their request IDs ever coincide.
    @discardableResult
    func cancel(requestId: String) -> Bool {
        let provider = state.withLock { current in
            current.active.removeValue(forKey: requestId)
        }
        guard let provider else { return false }
        provider.cancel(requestId: requestId)
        return true
    }

    func cancelAll() {
        let providers = state.withLock { current -> [CloudAPIGenerationProvider] in
            let candidates = Array(current.providers.values) + Array(current.active.values)
            current.active.removeAll()
            var seen = Set<ObjectIdentifier>()
            return candidates.filter { seen.insert(ObjectIdentifier($0)).inserted }
        }
        providers.forEach { $0.cancelAll() }
    }
}
