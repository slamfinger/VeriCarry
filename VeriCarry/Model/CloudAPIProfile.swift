import Foundation

/// Non-secret Cloud API configuration. The actual provider credential is stored
/// separately in macOS Keychain (`CloudAPIKeychainStore.swift`) and addressed
/// by `credentialID`.
/// Persisted through `AppConfig.cloudAPIProfile`, whose property is public —
/// the type itself must therefore be public (same convention as
/// `ModelReference`); its members stay module-internal.
nonisolated public struct CloudAPIProfile: Codable, Equatable, Sendable {
    /// Which wire the upstream actually speaks. Declared by the operator, never
    /// probed: a provider that answers `/responses` natively must not be re-encoded
    /// through `/chat/completions` first. Absent or unknown means `chat`, which is
    /// what every profile written before this table existed used.
    public enum Wire: String, Codable, Sendable, CaseIterable {
        case chat
        case responses
        case anthropic

        var label: String {
            switch self {
            case .chat: return "Chat Completions"
            case .responses: return "Responses"
            case .anthropic: return "Anthropic Messages"
            }
        }

        /// Path this wire is served on. One table so refusals never spell an
        /// endpoint list of their own.
        var endpointPath: String {
            switch self {
            case .chat: return "/v1/chat/completions"
            case .responses: return "/v1/responses"
            case .anthropic: return "/v1/messages"
            }
        }
    }

    var id: String
    var name: String
    var baseURL: String
    var model: String
    /// Optional client-facing name: a client that can only be given a fixed model
    /// name (Claude Code's manually typed Model ID) sends this. The route answers
    /// under the alias and the upstream body still carries `model`.
    var alias: String?
    var wire: Wire

    var credentialID: String { id }

    init(
        id: String = UUID().uuidString.lowercased(),
        name: String = "Cloud API",
        baseURL: String = "https://api.openai.com/v1",
        model: String = "",
        alias: String? = nil,
        wire: Wire = .chat
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        let trimmedAlias = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.alias = (trimmedAlias?.isEmpty ?? true) ? nil : trimmedAlias
        self.wire = wire
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, model, alias, wire
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        baseURL = try container.decode(String.self, forKey: .baseURL)
        model = try container.decode(String.self, forKey: .model)
        let trimmedAlias = ((try? container.decodeIfPresent(String.self, forKey: .alias)) ?? nil)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        alias = trimmedAlias.isEmpty ? nil : trimmedAlias
        let declared = (try? container.decodeIfPresent(Wire.self, forKey: .wire)) ?? nil
        wire = declared ?? .chat
    }

    /// Validates the operator-supplied base URL and returns the Chat Completions
    /// endpoint. The base URL is expected to include the provider's API prefix
    /// (commonly `/v1`); VeriCarry appends only `/chat/completions`.
    func chatCompletionsURL() throws -> URL {
        try endpoint(appending: "/chat/completions")
    }

    /// Responses endpoint under the same prefix. The base URL is the compatible-mode
    /// prefix (for example `https://host/compatible-mode/v1`).
    func responsesURL() throws -> URL {
        try endpoint(appending: "/responses")
    }

    /// Anthropic Messages endpoint. The base URL is the app root (for example
    /// `https://host/apps/anthropic`), so `/v1/messages` is appended here.
    func anthropicMessagesURL() throws -> URL {
        try endpoint(appending: "/v1/messages")
    }

    /// The single endpoint this profile's declared wire uses. One lookup, no probing.
    func wireURL() throws -> URL {
        switch wire {
        case .chat: return try chatCompletionsURL()
        case .responses: return try responsesURL()
        case .anthropic: return try anthropicMessagesURL()
        }
    }

    /// The other endpoint under the same prefix. Both the probe and inference addresses
    /// come from one validated segment; hand concatenation yields `/v1/chat/models`.
    private func endpoint(appending suffix: String) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil
        else {
            throw CloudAPIProfileError.invalidBaseURL
        }

        let isLoopback = host == "localhost" || host == "127.0.0.1"
            || host == "::1" || host == "[::1]"
        guard scheme == "https" || (scheme == "http" && isLoopback) else {
            throw CloudAPIProfileError.insecureBaseURL
        }

        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path + suffix
        guard let endpoint = components.url else {
            throw CloudAPIProfileError.invalidBaseURL
        }
        return endpoint
    }

    func validate() throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw CloudAPIProfileError.missingRequiredField
        }
        _ = try wireURL()
    }

    /// Probe catalog address: `<base>/models`. The model name is not decided here; the
    /// provider's own list, and `model` is only a fallback when probing is unavailable.
    func modelsURL() throws -> URL {
        try endpoint(appending: "/models")
    }
}

nonisolated enum CloudAPIProfileError: LocalizedError, Equatable, Sendable {
    case invalidBaseURL
    case insecureBaseURL
    case missingRequiredField

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "API Base URL 无效；请输入完整的 HTTPS API 前缀（例如 https://api.example.com/v1）"
        case .insecureBaseURL:
            return "云端 API 必须使用 HTTPS；仅 localhost / 127.0.0.1 / ::1 允许 HTTP"
        case .missingRequiredField:
            return "请填写配置名称（模型名可留空，由探测决定；探测不可用时才需要手工兜底）"
        }
    }
}
