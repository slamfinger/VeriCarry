import Foundation
import VeriCarryRuntimeContract
import VeriCarryInferenceHost
import VeriCarryHTTPServer

/// The portable host's settings as the shell edits them.
///
/// There is one file — `~/.vericarry/config.json` — and one owner of each key.
/// This type reads and writes only the keys `PortableHost.Configuration`
/// and the macOS shell write (`APIPort`, `APIListenMode`, `LLaMAModelPath`,
/// `LlamaServerBin`, `CloudAPIProfiles`, `vericarry.traceDiagnostics`) inside the
/// file's `settings` block; `models`, `tuning`, `version` and every other key
/// are carried through untouched. A file that does not parse is never
/// overwritten: the shell reports it and leaves the bytes for the operator.
public struct ShellSettings: Equatable, Sendable {
    public enum ListenMode: String, CaseIterable, Sendable {
        case localhost
        case lan

        public var label: String {
            switch self {
            case .localhost: return "仅本机"
            case .lan: return "局域网"
            }
        }
    }

    /// One cloud upstream as the settings window edits it. The JSON shape is
    /// the one `CloudAPIProfile` encodes, so the same `CloudAPIProfiles` key
    /// is read and written by both shells. The API key is not here: it lives
    /// in the credential store addressed by `id`.
    public struct CloudProfile: Codable, Equatable, Sendable {
        public enum Wire: String, CaseIterable, Codable, Sendable {
            case chat
            case responses
            case anthropic

            public var label: String {
                switch self {
                case .chat: return "Chat Completions"
                case .responses: return "Responses"
                case .anthropic: return "Anthropic Messages"
                }
            }
        }

        public var id: String
        public var name: String
        public var baseURL: String
        public var model: String
        /// Optional client-facing name (`CloudAPIProfile.alias`); carried through
        /// so a tray save does not drop a field the app wrote.
        public var alias: String?
        public var wire: Wire

        private enum CodingKeys: String, CodingKey {
            case id, name, baseURL, model, alias, wire
        }

        public init(
            id: String = UUID().uuidString.lowercased(),
            name: String = "",
            baseURL: String = "",
            model: String = "",
            alias: String? = nil,
            wire: Wire = .chat
        ) {
            self.id = id
            self.name = name
            self.baseURL = baseURL
            self.model = model
            self.alias = alias
            self.wire = wire
        }

        /// Older profiles predate the wire field; absent or unknown means
        /// `chat`, matching `CloudAPIProfile.init(from:)` in the app.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            name = try container.decode(String.self, forKey: .name)
            baseURL = try container.decode(String.self, forKey: .baseURL)
            model = try container.decode(String.self, forKey: .model)
            let decodedAlias = (try? container.decodeIfPresent(String.self, forKey: .alias)) ?? nil
            let trimmedAlias = decodedAlias?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            alias = trimmedAlias.isEmpty ? nil : trimmedAlias
            let declared = (try? container.decodeIfPresent(Wire.self, forKey: .wire)) ?? nil
            wire = declared ?? .chat
        }

        public func validate() throws {
            guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw ShellSettingsError.invalidCloudProfile("名称与模型都必须填写")
            }
            let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let components = URLComponents(string: trimmed),
                  let scheme = components.scheme?.lowercased(),
                  let host = components.host?.lowercased(),
                  !host.isEmpty,
                  components.user == nil,
                  components.password == nil,
                  components.query == nil,
                  components.fragment == nil
            else {
                throw ShellSettingsError.invalidCloudProfile(
                    "API Base URL 无效；请输入完整的 HTTPS API 前缀（例如 https://api.example.com/v1）")
            }
            let isLoopback = host == "localhost" || host == "127.0.0.1"
                || host == "::1" || host == "[::1]"
            guard scheme == "https" || (scheme == "http" && isLoopback) else {
                throw ShellSettingsError.invalidCloudProfile(
                    "云端 API 必须使用 HTTPS；仅 localhost / 127.0.0.1 / ::1 允许 HTTP")
            }
        }
    }

    public var port: Int
    public var listenMode: ListenMode
    public var modelPath: String
    public var engineBinary: String
    /// `vericarry.traceDiagnostics`; nil means unset (follow the host's build default).
    public var diagnostics: Bool?
    public var cloudProfiles: [CloudProfile]

    public init(
        port: Int = InferenceNodeDefaults.apiPort,
        listenMode: ListenMode = .localhost,
        modelPath: String = "",
        engineBinary: String = "",
        diagnostics: Bool? = nil,
        cloudProfiles: [CloudProfile] = []
    ) {
        self.port = port
        self.listenMode = listenMode
        self.modelPath = modelPath
        self.engineBinary = engineBinary
        self.diagnostics = diagnostics
        self.cloudProfiles = cloudProfiles
    }

    /// The one config file, resolved by the same managed root the host uses.
    public static func configURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        ManagedPaths.managedRoot(env: environment)
            .appendingPathComponent("config.json")
    }

    /// The host keys as saved. An absent or unreadable file yields the values
    /// the host itself falls back to, so the settings window still opens on a
    /// machine that has never been configured or whose file was damaged.
    public static func load(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ShellSettings {
        let defaults = ShellSettings()
        guard let data = try? Data(contentsOf: configURL(environment: environment)),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let document = parsed as? [String: Any],
              let settings = document["settings"] as? [String: Any]
        else { return defaults }

        func text(_ key: String) -> String {
            if let value = settings[key] as? String { return value }
            if let number = settings[key] as? NSNumber { return number.stringValue }
            return ""
        }

        let rawPort = text("APIPort")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let port = rawPort.isEmpty ? defaults.port : (Int(rawPort) ?? defaults.port)
        let listenMode = ListenMode(rawValue: text("APIListenMode").lowercased())
            ?? defaults.listenMode
        let diagnostics: Bool?
        switch text("vericarry.traceDiagnostics").lowercased() {
        case "1", "true": diagnostics = true
        case "0", "false": diagnostics = false
        default: diagnostics = nil
        }
        let rawProfiles = text("CloudAPIProfiles")
        let rawSingle = text("CloudAPIProfile")
        let decoder = JSONDecoder()
        var profiles: [CloudProfile] = []
        if let data = rawProfiles.data(using: .utf8),
           let decoded = try? decoder.decode([CloudProfile].self, from: data) {
            profiles = decoded
        } else if let data = rawSingle.data(using: .utf8),
                  let decoded = try? decoder.decode(CloudProfile.self, from: data) {
            profiles = [decoded]
        }
        return ShellSettings(
            port: port,
            listenMode: listenMode,
            modelPath: text("LLaMAModelPath")
                .trimmingCharacters(in: .whitespacesAndNewlines),
            engineBinary: text("LlamaServerBin")
                .trimmingCharacters(in: .whitespacesAndNewlines),
            diagnostics: diagnostics,
            cloudProfiles: profiles)
    }

    /// Writes the host keys back into the same `config.json`. Every other block
    /// and key is preserved; a file that is not a JSON object is refused rather
    /// than replaced.
    public func save(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        guard (1...65535).contains(port) else {
            throw ShellSettingsError.invalidPort(port)
        }
        for profile in cloudProfiles {
            try profile.validate()
        }
        let url = Self.configURL(environment: environment)
        var document: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: url.path) {
            guard let parsed = try? JSONSerialization.jsonObject(with: data),
                  let existing = parsed as? [String: Any]
            else {
                throw ShellSettingsError.unreadableConfig(url.path)
            }
            document = existing
        }
        var settings = document["settings"] as? [String: Any] ?? [:]
        settings["APIPort"] = String(port)
        settings["APIListenMode"] = listenMode.rawValue
        let model = modelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.isEmpty {
            settings.removeValue(forKey: "LLaMAModelPath")
        } else {
            settings["LLaMAModelPath"] = model
        }
        let engine = engineBinary.trimmingCharacters(in: .whitespacesAndNewlines)
        if engine.isEmpty {
            settings.removeValue(forKey: "LlamaServerBin")
        } else {
            settings["LlamaServerBin"] = engine
        }
        if let diagnostics {
            settings["vericarry.traceDiagnostics"] = diagnostics ? "1" : "0"
        } else {
            settings.removeValue(forKey: "vericarry.traceDiagnostics")
        }
        if cloudProfiles.isEmpty {
            settings.removeValue(forKey: "CloudAPIProfiles")
            settings.removeValue(forKey: "CloudAPIProfile")
        } else {
            let normalized = cloudProfiles.map { profile -> CloudProfile in
                var copy = profile
                copy.id = profile.id.trimmingCharacters(in: .whitespacesAndNewlines)
                copy.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
                copy.baseURL = profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                copy.model = profile.model.trimmingCharacters(in: .whitespacesAndNewlines)
                let alias = profile.alias?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                copy.alias = alias.isEmpty ? nil : alias
                return copy
            }
            let encoder = JSONEncoder()
            if let data = try? encoder.encode(normalized),
               let raw = String(data: data, encoding: .utf8) {
                settings["CloudAPIProfiles"] = raw
            }
            // Same mirror the app writes: a reader of the singular key still gets
            // the last profile instead of a ghost left behind after deletion.
            if let data = try? encoder.encode(normalized.last),
               let raw = String(data: data, encoding: .utf8) {
                settings["CloudAPIProfile"] = raw
            }
        }
        document["settings"] = settings
        if document["version"] == nil { document["version"] = 3 }

        let data = try JSONSerialization.data(
            withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }

    // MARK: - Cloud API keys

    /// The API key for a declared profile. Keys live in the credential store,
    /// never in `config.json` — same boundary the macOS Keychain keeps.
    public static func apiKey(
        forProfileID id: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        try? PlatformSecretStore.defaultStore(environment: environment).read(id)
    }

    public static func saveAPIKey(
        _ key: String,
        forProfileID id: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw ShellSettingsError.emptyAPIKey }
        try PlatformSecretStore.defaultStore(environment: environment).save(value, as: id)
    }

    public static func deleteAPIKey(
        forProfileID id: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        try PlatformSecretStore.defaultStore(environment: environment).delete(id)
    }

    public static func hasAPIKey(
        forProfileID id: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let key = apiKey(forProfileID: id, environment: environment) else {
            return false
        }
        return !key.isEmpty
    }

    /// The two addresses shown in the settings window. The LAN one uses the
    /// same `https` scheme the host serves in LAN mode; it is informational.
    public var localAPIAddress: String {
        "http://127.0.0.1:\(port)/v1"
    }

    public var lanAPIAddress: String {
        let host = InferenceNodeDefaults.advertisedMDNSHost(
            systemLocalHostName: nil,
            fallbackHostName: ProcessInfo.processInfo.hostName)
        return "https://\(host):\(port)/v1"
    }
}

public enum ShellSettingsError: Error, LocalizedError, Equatable {
    case invalidPort(Int)
    case unreadableConfig(String)
    case invalidCloudProfile(String)
    case emptyAPIKey

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "端口 \(port) 不在 1...65535 内"
        case .unreadableConfig(let path):
            return "\(path) 不是可解析的 JSON，未覆盖原文件"
        case .invalidCloudProfile(let reason):
            return reason
        case .emptyAPIKey:
            return "API Key 为空"
        }
    }
}
