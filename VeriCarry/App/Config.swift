import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

public enum AppKey: String, CaseIterable, Sendable {
    case modelPath = "SelectedModelPath"
    case modelReference = "SelectedModelReference"
    case mlxModelPath = "MLXModelPath"
    case llamaModelPath = "LLaMAModelPath"
    case backendSelection = "BackendSelection"
    case cloudAPIProfile = "CloudAPIProfile"
    /// Declared cloud upstreams: one cloud route per entry, with the provider's
    /// model name as the id itself (no `cloud:` prefix). The singular `cloudAPIProfile`
    /// key remains readable for compatibility; new writes go only here.
    case cloudAPIProfiles = "CloudAPIProfiles"
    case selectedEngine = "SelectedEngine"
    case llamaCppRoot = "LlamaCppRoot"
    case llamaServerBin = "LlamaServerBin"
    case apiListenMode = "APIListenMode"
    case apiPort = "APIPort"
    case bonjourName = "BonjourName"
    case qoderCollectionEnabled = "QoderCollectionEnabled"
    case qoderScanRoot = "QoderScanRoot"
    /// Operator-selected model directories (newline-separated absolute paths). Empty
    /// means scan only Hugging Face cache candidate roots. This stores where to look,
    /// not which model; loading still switches the engine once by `/v1/models` id.
    case localModelRoots = "LocalModelRoots"
    /// Last successfully loaded local model id. A restart drops weights from memory
    /// but keeps which model was last used; startup restores it to avoid "not loaded".
    case lastLocalModelID = "LastLocalModelID"
    case sourceTimeExportDirectory = "vericarry.sourceTimeExportDirectory"
    /// User addendum to the IS consumption contract: delivered with the contract but not
    /// written back to the note; an editable body is no longer the same contract.
    case isContractAddendum = "vericarry.isContractAddendum"
    /// Diagnostic log master switch. Unset follows build default: on in Debug, off in
    /// Release. When set, it wins; installed Release can enable logs without a rebuild.
    case traceDiagnostics = "vericarry.traceDiagnostics"

    nonisolated public var defaultValue: String? {
        switch self {
        case .selectedEngine:
            return "mlx-native"
        case .llamaCppRoot:
            return "\(NSHomeDirectory())/llama.cpp"
        case .llamaServerBin:
            return "\(NSHomeDirectory())/llama.cpp/build/bin/llama-server"
        case .cloudAPIProfile:
            return nil
        case .cloudAPIProfiles:
            return nil
        case .modelPath:
            return nil
        case .modelReference:
            return nil
        case .mlxModelPath:
            return nil
        case .llamaModelPath:
            return nil
        case .backendSelection:
            return BackendSelection.mlx.rawValue
        case .apiListenMode:
            return "localhost"
        case .apiPort:
            return "\(InferenceNodeDefaults.apiPort)"
        case .bonjourName:
            return "VeriCarry"
        case .qoderCollectionEnabled:
            // Off unless the operator turns it on: the collector reads a live
            // third-party transcript tree, so it must never start implicitly.
            return "0"
        case .qoderScanRoot:
            // nil means Qoder's default root (~/.qoder-cn/projects). Only a directory
            // chosen in the collection bridge window is persisted.
            return nil
        case .localModelRoots:
            return nil
        case .lastLocalModelID:
            return nil
        case .sourceTimeExportDirectory:
            return nil
        case .isContractAddendum:
            return nil
        case .traceDiagnostics:
            // nil means unset: follow the build default (on in Debug, off in Release).
            return nil
        }
    }
}

/// Time backfill source: the collection directory (one-time import, not a watcher).
/// Settings manual backfill and startup auto-backfill resolve that path only once.
public enum SourceTimeExport {
    public static var directory: URL? {
        guard let path = AppConfig.get(.sourceTimeExportDirectory), !path.isEmpty
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// Export dirs often have one more level: `deepseek_data-*/conversations.json`
    /// and `<dir>/Google AI Studio/<title>`. Only one level inspected; deeper guesses.
    public static func subdirectories(_ dir: URL) -> [URL] {
        let entries =
            (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return [dir]
            + entries.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
    }

    public static func deepseekFile(_ dir: URL) -> URL? {
        for candidate in subdirectories(dir) {
            let file = candidate.appendingPathComponent("conversations.json")
            if FileManager.default.fileExists(atPath: file.path) { return file }
        }
        return nil
    }
}

public enum APIListenMode: String, CaseIterable, Codable, Sendable {
    case localhost
    case lan

    nonisolated public var host: String {
        switch self {
        case .localhost:
            return InferenceNodeDefaults.defaultBindHost
        case .lan:
            return InferenceNodeDefaults.lanBindHost
        }
    }

    nonisolated public var displayName: String {
        switch self {
        case .localhost:
            return "仅本机"
        case .lan:
            return "局域网"
        }
    }
}

/// The one owner of every persisted parameter.
///
/// Before this, three stores held the same class of thing: `UserDefaults` (an
/// opaque plist) for settings, one `Data` blob per model inside that plist, and
/// plain code constants for the runtime knobs. All three now live in
/// `<managed root>/config.json`:
///
/// - `settings` — the `AppKey` surface (ports, roots, contract addendum, …);
/// - `models`   — the per-model generation parameters;
/// - `tuning`   — values that used to be literals in the code (`Tuning`).
///
/// Secrets stay out: cloud keys remain Keychain items addressed by
/// `credentialID`, and the contract body remains the IS note. Learned state
/// (`budget-calibration.json`, `model-content-digests.json`) is also not here:
/// it is a measurement, and a hand-editable measurement is an assertion.
///
/// On first launch every legacy value is copied in and then removed from
/// `UserDefaults`, so there is exactly one owner and no stale copy to disagree
/// with.
final class ConfigStore: @unchecked Sendable {
    struct Document: Codable {
        /// Bumped when a new block of defaults is added: an older file is
        /// re-written once so the knobs appear in it with their code defaults
        /// instead of staying invisible until somebody changes them.
        static let currentVersion = 3

        var version: Int
        var settings: [String: String]
        var models: [String: ModelConfig]
        var tuning: Tuning

        init(
            version: Int = Document.currentVersion,
            settings: [String: String] = [:],
            models: [String: ModelConfig] = [:],
            tuning: Tuning = Tuning()
        ) {
            self.version = version
            self.settings = settings
            self.models = models
            self.tuning = tuning
        }

        /// Every block is optional: an older file, or one trimmed by hand to just
        /// `{"tuning": {...}}`, still loads instead of being renamed as corrupt.
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            // A hand-edited port typed as 8000 instead of "8000" is what the
            // portable host already accepts; rejecting the whole file here
            // would rename it as corrupt and reset the operator's settings.
            let rawSettings = try container.decodeIfPresent(
                [String: SettingText].self, forKey: .settings)
            settings = rawSettings?.mapValues(\.text) ?? [:]
            models =
                try container.decodeIfPresent([String: ModelConfig].self, forKey: .models) ?? [:]
            tuning = try container.decodeIfPresent(Tuning.self, forKey: .tuning) ?? Tuning()
        }

        private struct SettingText: Decodable {
            let text: String

            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let string = try? container.decode(String.self) {
                    text = string
                } else if let integer = try? container.decode(Int.self) {
                    text = String(integer)
                } else if let double = try? container.decode(Double.self) {
                    text = String(double)
                } else if let boolean = try? container.decode(Bool.self) {
                    text = boolean ? "1" : "0"
                } else {
                    throw DecodingError.typeMismatch(
                        String.self,
                        .init(
                            codingPath: decoder.codingPath,
                            debugDescription: "a setting is a string or a number"))
                }
            }
        }
    }

    /// Cheap identity for "did somebody edit the file behind our back". The file
    /// is meant to be hand-editable, so a stale in-memory copy is a bug.
    private struct Stamp: Equatable {
        let modified: Date
        let size: Int
    }

    static let shared = ConfigStore(root: ManagedPaths.managedRoot())

    let fileURL: URL
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var document = Document()
    private var loaded = false
    private var stamp: Stamp?

    init(root: URL, defaults: UserDefaults = .standard) {
        fileURL = root.appendingPathComponent("config.json")
        self.defaults = defaults
        Self.moveLegacyFileIfNeeded(from: root, to: fileURL)
    }

    /// 2.2.7 kept the file one level down (`config/config.json`). The move is a
    /// rename, not a copy, so there is never a second file that could disagree.
    private static func moveLegacyFileIfNeeded(from root: URL, to fileURL: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: fileURL.path) else { return }
        let legacyDir = root.appendingPathComponent("config", isDirectory: true)
        let legacy = legacyDir.appendingPathComponent("config.json")
        guard fm.fileExists(atPath: legacy.path) else { return }
        do {
            try fm.moveItem(at: legacy, to: fileURL)
            // Only removes the directory when nothing else was left in it.
            try? fm.removeItem(at: legacyDir)
        } catch {
            NSLog("VeriCarry config move from legacy path failed: %@",
                  String(describing: error))
        }
    }

    // MARK: - Reading

    func string(for key: AppKey) -> String? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        let value = document.settings[key.rawValue]
        return (value?.isEmpty ?? true) ? key.defaultValue : value
    }

    func modelConfig(named name: String) -> ModelConfig? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        return document.models[name]
    }

    var tuning: Tuning {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        return document.tuning
    }

    // MARK: - Writing

    func set(_ value: String?, for key: AppKey) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        if let value, !value.isEmpty {
            document.settings[key.rawValue] = value
        } else {
            document.settings.removeValue(forKey: key.rawValue)
        }
        persist()
    }

    func setModelConfig(_ config: ModelConfig?, named name: String) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        if let config {
            document.models[name] = config
        } else {
            document.models.removeValue(forKey: name)
        }
        persist()
    }

    func resetAll() {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        document.settings.removeAll()
        persist()
    }

    // MARK: - File

    /// Lock held by every caller.
    private func loadIfNeeded() {
        let current = currentStamp()
        if loaded, current == stamp { return }
        loaded = true
        stamp = current
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode(Document.self, from: data) {
            document = stored
            if stored.version < Document.currentVersion {
                document.version = Document.currentVersion
                persist()
            }
            return
        }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            // A hand-edited file that no longer parses must not be overwritten
            // silently: keep the bytes, start from the legacy values.
            let backup = fileURL.deletingPathExtension()
                .appendingPathExtension("corrupt-\(UUID().uuidString.prefix(8)).json")
            do {
                try FileManager.default.moveItem(at: fileURL, to: backup)
                NSLog("VeriCarry config unreadable; kept at %@", backup.path)
            } catch {
                // The bytes could not be preserved, so nothing may overwrite them.
                NSLog("VeriCarry config unreadable and could not be preserved: %@",
                      String(describing: error))
                document = Document()
                return
            }
        }
        let (migrated, legacyKeys) = migratedDocument()
        document = migrated
        // The plist copy is the only remaining copy until the write succeeds.
        if persist() {
            for key in legacyKeys { defaults.removeObject(forKey: key) }
        }
    }

    private func currentStamp() -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let modified = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? Int
        else { return nil }
        return Stamp(modified: modified, size: size)
    }

    /// The one-time copy out of the legacy plist. Numbers are read as numbers:
    /// `@AppStorage` Bool and the old Int writes do not come back from
    /// `string(forKey:)`, and dropping them here would reset a live install.
    ///
    /// Migrated keys are deleted from the plist afterwards — a second owner is
    /// exactly what this change removes. Anything that fails to decode stays
    /// where it is rather than being destroyed.
    private func migratedDocument() -> (Document, [String]) {
        var document = Document()
        var migratedKeys: [String] = []
        for key in AppKey.allCases {
            guard let value = defaults.object(forKey: key.rawValue) else { continue }
            if let text = value as? String {
                guard !text.isEmpty else { continue }
                document.settings[key.rawValue] = text
                migratedKeys.append(key.rawValue)
            } else if let number = value as? NSNumber {
                document.settings[key.rawValue] = number.stringValue
                migratedKeys.append(key.rawValue)
            }
        }
        for (key, value) in defaults.dictionaryRepresentation()
        where key.hasPrefix(Self.modelPrefix) {
            guard let data = value as? Data,
                  let config = try? JSONDecoder().decode(ModelConfig.self, from: data)
            else { continue }
            document.models[String(key.dropFirst(Self.modelPrefix.count))] = config
            migratedKeys.append(key)
        }
        return (document, migratedKeys)
    }

    /// Lock held by every caller.
    @discardableResult
    private func persist() -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(document) else { return false }
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try data.write(to: fileURL, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            stamp = currentStamp()
            return true
        } catch {
            NSLog("VeriCarry config write failed: %@", String(describing: error))
            return false
        }
    }

    static let modelPrefix = "model_cfg_"
}

/// Runtime knobs that used to be code constants. Same file as the settings, so
/// a window (30 s residency, 2048-token prefill chunk) is a file edit.
public struct Tuning: Codable, Equatable, Sendable {
    /// Idle time before a resident model is unloaded. Cold prefill of this
    /// library measures under a minute; 30 s is the whole trade.
    public var idleUnloadSeconds: Double = 30
    /// Upper bound on the wait for memory to settle after an unload.
    public var memorySettleTimeoutSeconds: Double = 10
    /// SSE keep-alive interval: an in-protocol comment line during silence.
    public var sseHeartbeatSeconds: Double = 5
    /// Deadline for reading a request body (headers are separate).
    public var requestBodyTimeoutSeconds: Double = 60
    /// Deadline for reading request headers.
    public var requestHeaderTimeoutSeconds: Double = 10
    /// Concurrent incomplete HTTP connections.
    public var maxConnections: Int = 64
    /// Prefill chunk size per tier; index 0 is the shallow tier.
    public var prefillStepChunks: [Int] = [2048, 1024, 512]
    /// Upper bound of tiers 0 and 1, in tokens this turn actually prefills.
    public var prefillStepTierBounds: [Int] = [64_000, 96_000]
    /// Cadence of the turn-digest room-assignment retry sweep.
    public var digestRetryMonitorSeconds: Double = 30
    /// How long a budget observation stays usable (covers the 0.2 s retry cadence).
    public var budgetObservationTTLSeconds: Double = 1800
    /// How long a repeated rejection is answered from cache.
    public var budgetRejectCacheTTLSeconds: Double = 600
    /// How long measured prefill rates in `budget-calibration.json` stay usable.
    public var budgetCalibrationMaxAgeDays: Double = 30
    /// Samples younger than this keep their measured rate as-is.
    public var budgetFreshSampleAgeSeconds: Double = 2 * 3600
    /// Older samples are dropped: paging and thermal drift make them stale.
    public var budgetMaxSampleAgeSeconds: Double = 7 * 24 * 3600
    /// Multiplier applied to a sample older than `budgetFreshSampleAgeSeconds`.
    public var budgetStaleSamplePenalty: Double = 1.25
    /// Below this many samples the safety margin widens instead of trusting p10.
    public var budgetFewSampleCount: Int = 3
    /// Margin used while the sample count is still under
    /// `budgetFewSampleCount`.
    public var budgetFewSampleMargin: Double = 1.5
    /// `/v1/responses` store: retained responses, and how long each is retained.
    public var responsesStoreMaxCount: Int = 64
    public var responsesStoreTTLSeconds: Double = 1800
    /// `/v1/models` discovery cache: a directory walk per request would be a
    /// syscall storm on a hot endpoint.
    public var modelCatalogTTLSeconds: Double = 15
    /// Upstream deadline for one streamed cloud relay (seconds).
    public var upstreamStreamTimeoutSeconds: Double = 3600
    /// Requests allowed in flight into the generation window (1 = strict serial).
    public var requestConcurrencyLevel: Int = 1
    /// Digest render budgets: how wide one folded leg may be rendered, not
    /// whether it folds. Read once at startup — a change re-renders the fold
    /// span and costs one cold prefill.
    public var digestHeadChars: Int = 900
    public var digestTailChars: Int = 240
    public var digestTotalBudgetChars: Int = 1200
    public var digestLineCapChars: Int = 160

    public init() {}

    /// Missing keys keep their code default.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let base = Tuning()
        idleUnloadSeconds =
            try container.decodeIfPresent(Double.self, forKey: .idleUnloadSeconds)
            ?? base.idleUnloadSeconds
        memorySettleTimeoutSeconds =
            try container.decodeIfPresent(Double.self, forKey: .memorySettleTimeoutSeconds)
            ?? base.memorySettleTimeoutSeconds
        sseHeartbeatSeconds =
            try container.decodeIfPresent(Double.self, forKey: .sseHeartbeatSeconds)
            ?? base.sseHeartbeatSeconds
        requestBodyTimeoutSeconds =
            try container.decodeIfPresent(Double.self, forKey: .requestBodyTimeoutSeconds)
            ?? base.requestBodyTimeoutSeconds
        requestHeaderTimeoutSeconds =
            try container.decodeIfPresent(Double.self, forKey: .requestHeaderTimeoutSeconds)
            ?? base.requestHeaderTimeoutSeconds
        maxConnections =
            try container.decodeIfPresent(Int.self, forKey: .maxConnections)
            ?? base.maxConnections
        prefillStepChunks =
            try container.decodeIfPresent([Int].self, forKey: .prefillStepChunks)
            ?? base.prefillStepChunks
        prefillStepTierBounds =
            try container.decodeIfPresent([Int].self, forKey: .prefillStepTierBounds)
            ?? base.prefillStepTierBounds
        digestRetryMonitorSeconds =
            try container.decodeIfPresent(Double.self, forKey: .digestRetryMonitorSeconds)
            ?? base.digestRetryMonitorSeconds
        budgetObservationTTLSeconds =
            try container.decodeIfPresent(Double.self, forKey: .budgetObservationTTLSeconds)
            ?? base.budgetObservationTTLSeconds
        budgetRejectCacheTTLSeconds =
            try container.decodeIfPresent(Double.self, forKey: .budgetRejectCacheTTLSeconds)
            ?? base.budgetRejectCacheTTLSeconds
        budgetCalibrationMaxAgeDays =
            try container.decodeIfPresent(Double.self, forKey: .budgetCalibrationMaxAgeDays)
            ?? base.budgetCalibrationMaxAgeDays
        budgetFreshSampleAgeSeconds =
            try container.decodeIfPresent(Double.self, forKey: .budgetFreshSampleAgeSeconds)
            ?? base.budgetFreshSampleAgeSeconds
        budgetMaxSampleAgeSeconds =
            try container.decodeIfPresent(Double.self, forKey: .budgetMaxSampleAgeSeconds)
            ?? base.budgetMaxSampleAgeSeconds
        budgetStaleSamplePenalty =
            try container.decodeIfPresent(Double.self, forKey: .budgetStaleSamplePenalty)
            ?? base.budgetStaleSamplePenalty
        budgetFewSampleCount =
            try container.decodeIfPresent(Int.self, forKey: .budgetFewSampleCount)
            ?? base.budgetFewSampleCount
        budgetFewSampleMargin =
            try container.decodeIfPresent(Double.self, forKey: .budgetFewSampleMargin)
            ?? base.budgetFewSampleMargin
        responsesStoreMaxCount =
            try container.decodeIfPresent(Int.self, forKey: .responsesStoreMaxCount)
            ?? base.responsesStoreMaxCount
        responsesStoreTTLSeconds =
            try container.decodeIfPresent(Double.self, forKey: .responsesStoreTTLSeconds)
            ?? base.responsesStoreTTLSeconds
        modelCatalogTTLSeconds =
            try container.decodeIfPresent(Double.self, forKey: .modelCatalogTTLSeconds)
            ?? base.modelCatalogTTLSeconds
        upstreamStreamTimeoutSeconds =
            try container.decodeIfPresent(Double.self, forKey: .upstreamStreamTimeoutSeconds)
            ?? base.upstreamStreamTimeoutSeconds
        requestConcurrencyLevel =
            try container.decodeIfPresent(Int.self, forKey: .requestConcurrencyLevel)
            ?? base.requestConcurrencyLevel
        digestHeadChars =
            try container.decodeIfPresent(Int.self, forKey: .digestHeadChars)
            ?? base.digestHeadChars
        digestTailChars =
            try container.decodeIfPresent(Int.self, forKey: .digestTailChars)
            ?? base.digestTailChars
        digestTotalBudgetChars =
            try container.decodeIfPresent(Int.self, forKey: .digestTotalBudgetChars)
            ?? base.digestTotalBudgetChars
        digestLineCapChars =
            try container.decodeIfPresent(Int.self, forKey: .digestLineCapChars)
            ?? base.digestLineCapChars
        // `config.json` is a hand-editable surface: a non-positive value here
        // reaches HTTPServer.RequestLimits' preconditions and traps the process.
        // Non-finite (NaN) fails the `> 0` test too and falls back to the default.
        maxConnections = max(1, maxConnections)
        if !(requestHeaderTimeoutSeconds > 0) {
            requestHeaderTimeoutSeconds = base.requestHeaderTimeoutSeconds
        }
        if !(requestBodyTimeoutSeconds > 0) {
            requestBodyTimeoutSeconds = base.requestBodyTimeoutSeconds
        }
    }
}

/// Read side of the `tuning` block. Re-read when the file changes, so an edit
/// applies to the next turn rather than the next launch. The one exception is
/// the digest render budgets: they are captured once at launch because a change
/// re-renders the folded prefix mid-conversation.
public enum RuntimeConfig {
    public static var tuning: Tuning { ConfigStore.shared.tuning }
}

public struct AppConfig: Sendable {
    nonisolated static let modelPrefix = ConfigStore.modelPrefix
    nonisolated private static var store: ConfigStore { .shared }

    nonisolated public static func set(_ val: String?, for key: AppKey) {
        store.set(val, for: key)
    }

    nonisolated public static func get(_ key: AppKey) -> String? {
        store.string(for: key)
    }

    nonisolated public static func reset(_ key: AppKey) {
        store.set(nil, for: key)
    }

    nonisolated public static func resetAll() {
        store.resetAll()
    }

    /// Nil means "no preference": the build default decides (on in Debug, off
    /// in Release). Stored as "1"/"0" like every other value.
    nonisolated public static var traceDiagnosticsOverride: Bool? {
        switch get(.traceDiagnostics) {
        case "1", "true": return true
        case "0", "false": return false
        default: return nil
        }
    }

    /// Served with the contract, never written back into the note.
    nonisolated public static var isContractAddendum: String {
        return get(.isContractAddendum) ?? ""
    }

    // MARK: - Cloud API profile (non-secret settings only)

    nonisolated public static var cloudAPIProfile: CloudAPIProfile? {
        get {
            guard let raw = get(.cloudAPIProfile),
                  let data = raw.data(using: .utf8)
            else { return nil }
            return try? JSONDecoder().decode(CloudAPIProfile.self, from: data)
        }
        set {
            if let newValue,
               let data = try? JSONEncoder().encode(newValue),
               let raw = String(data: data, encoding: .utf8) {
                set(raw, for: .cloudAPIProfile)
            } else {
                set(nil, for: .cloudAPIProfile)
            }
        }
    }

    /// Cloud upstreams declared to agents: each entry is one route in `/v1/models` with
    /// the model name as id; different agents on one VeriCarry can pick different routes.
    ///
    /// The singular `cloudAPIProfile` key is read only when the list key is absent;
    /// once list exists, read/write use only it; deleting last entry cannot revive it.
    nonisolated public static var cloudAPIProfiles: [CloudAPIProfile] {
        get {
            if let raw = get(.cloudAPIProfiles),
               let data = raw.data(using: .utf8),
               let list = try? JSONDecoder().decode([CloudAPIProfile].self, from: data) {
                return list
            }
            return cloudAPIProfile.map { [$0] } ?? []
        }
        set {
            if newValue.isEmpty {
                set(nil, for: .cloudAPIProfiles)
                set(nil, for: .cloudAPIProfile)
                return
            }
            if let data = try? JSONEncoder().encode(newValue),
               let raw = String(data: data, encoding: .utf8) {
                set(raw, for: .cloudAPIProfiles)
            }
            // The singular key mirrors the last entry: a reader of the key still gets a
            // usable configuration, not a ghost left behind after deletion.
            cloudAPIProfile = newValue.last
        }
    }

    // MARK: - API Network Configuration

    nonisolated public static var apiListenMode: APIListenMode {
        get {
            APIListenMode(rawValue: get(.apiListenMode) ?? "localhost") ?? .localhost
        }
        set {
            set(newValue.rawValue, for: .apiListenMode)
        }
    }

    nonisolated public static var isLANEnabled: Bool {
        get {
            apiListenMode == .lan
        }
        set {
            apiListenMode = newValue ? .lan : .localhost
        }
    }

    nonisolated public static func setLANEnabled(_ enabled: Bool) {
        apiListenMode = enabled ? .lan : .localhost
    }

    nonisolated public static var apiHost: String {
        switch apiListenMode {
        case .localhost:
            return InferenceNodeDefaults.defaultBindHost
        case .lan:
            return InferenceNodeDefaults.localAdvertisedHost
        }
    }

    nonisolated public static var apiPort: Int {
        get {
            let value = Int(get(.apiPort) ?? "\(InferenceNodeDefaults.apiPort)") ?? InferenceNodeDefaults.apiPort
            return max(1, min(value, 65535))
        }
        set {
            set(String(max(1, min(newValue, 65535))), for: .apiPort)
        }
    }

    nonisolated public static var apiListenPort: Int {
        isLANEnabled
            ? InferenceNodeDefaults.lanListenerPort(forConfiguredPort: apiPort)
            : apiPort
    }

    nonisolated public static var apiListenAddress: String {
        "\(apiHost):\(apiListenPort)"
    }

    nonisolated public static var localAPIBaseURL: URL {
        URL(string: "http://\(InferenceNodeDefaults.defaultBindHost):\(apiPort)/v1")!
    }

    /// LAN's TLS address; nil when the configured port has no adjacent port
    /// (65535, which the LAN configuration boundary refuses).
    nonisolated public static var lanAPIBaseURL: URL? {
        guard InferenceNodeDefaults.lanPortRejection(forConfiguredPort: apiPort) == nil
        else { return nil }
        return URL(string: "https://\(InferenceNodeDefaults.localAdvertisedHost):\(InferenceNodeDefaults.lanListenerPort(forConfiguredPort: apiPort))/v1")
    }

    nonisolated public static var currentAPIBaseURL: URL? {
        switch apiListenMode {
        case .localhost:
            return localAPIBaseURL
        case .lan:
            return lanAPIBaseURL
        }
    }

    nonisolated public static var localAPIAddress: String {
        "http://\(InferenceNodeDefaults.defaultBindHost):\(apiPort)/v1"
    }

    /// The LAN row in Settings: a refused port is shown as the reason instead
    /// of a `:0` URL.
    nonisolated public static var lanAPIAddress: String {
        if let reason = InferenceNodeDefaults.lanPortRejection(forConfiguredPort: apiPort) {
            return reason
        }
        return "https://\(InferenceNodeDefaults.localAdvertisedHost):\(InferenceNodeDefaults.lanListenerPort(forConfiguredPort: apiPort))/v1"
    }

    nonisolated public static var currentAPIAddress: String {
        switch apiListenMode {
        case .localhost:
            return localAPIAddress
        case .lan:
            return lanAPIAddress
        }
    }

    // MARK: - Bonjour

    nonisolated public static var bonjourName: String {
        get {
            let value = get(.bonjourName) ?? "VeriCarry"
            return value.isEmpty ? "VeriCarry" : value
        }
        set {
            let value = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            set(value.isEmpty ? "VeriCarry" : value, for: .bonjourName)
        }
    }

    // MARK: - Qoder collection (opt-in, read-only)

    nonisolated public static var qoderCollectionEnabled: Bool {
        get {
            get(.qoderCollectionEnabled) == "1"
        }
        set {
            set(newValue ? "1" : "0", for: .qoderCollectionEnabled)
        }
    }

    /// Collection bridge scan root. nil means Qoder's default `~/.qoder-cn/projects`.
    nonisolated public static var qoderScanRootPath: String? {
        get {
            guard let raw = get(.qoderScanRoot) else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        set {
            set(newValue, for: .qoderScanRoot)
        }
    }

    // MARK: - Local model roots

    /// Last successfully loaded local model (`/v1/models` id). Used only for startup
    /// restore; loading itself still switches the engine once by id.
    nonisolated public static var lastLocalModelID: String? {
        get {
            let value = (get(.lastLocalModelID) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        set { set(newValue, for: .lastLocalModelID) }
    }

    /// Model discovery directories. Order is scan order; empty means scan only HF cache.
    nonisolated public static var localModelRoots: [String] {
        get {
            (get(.localModelRoots) ?? "")
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        set {
            let cleaned = newValue
                .map { ($0 as NSString).expandingTildeInPath }
                .filter { !$0.isEmpty }
            set(cleaned.isEmpty ? nil : cleaned.joined(separator: "\n"),
                for: .localModelRoots)
        }
    }

    // MARK: - Portable model reference (root_id + relative identity)

    /// The durable, portable identity of the selected model. VeriCarry persists
    /// (root_id + relative_path), never an absolute local path as the authority;
    /// the machine locator is resolved from the external Hugging Face cache at
    /// runtime, and a model is never copied into `.vericarry`.
    nonisolated public static var selectedModelReference: ModelReference? {
        get {
            guard let raw = get(.modelReference), let data = raw.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(ModelReference.self, from: data)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue),
               let str = String(data: data, encoding: .utf8) {
                set(str, for: .modelReference)
            } else {
                set(nil, for: .modelReference)
            }
        }
    }

    /// Resolve the persisted reference to a current-machine file URL, or nil when
    /// it is absent under every external cache root (fail-closed, never invents).
    nonisolated public static var resolvedSelectedModelURL: URL? {
        guard let ref = selectedModelReference else { return nil }
        return ModelDiscovery.resolve(ref)
    }

    /// Persist a portable reference derived from a selected absolute path when the
    /// path lives under an external cache root; clears it otherwise.
    nonisolated public static func persistReference(forAbsolutePath path: String) {
        if let ref = ModelDiscovery.reference(forAbsolutePath: path) {
            selectedModelReference = ref
        } else {
            selectedModelReference = nil
        }
    }

    // MARK: - Model Config

    nonisolated public static func savedConfig(for path: String) -> ModelConfig? {
        store.modelConfig(named: modelName(from: path))
    }

    nonisolated public static func save(_ config: ModelConfig, for path: String) {
        store.setModelConfig(config, named: modelName(from: path))
    }

    nonisolated public static func recommendedConfig(for path: String) -> ModelConfig? {
        ModelConfig.fromModel(path)
    }

    nonisolated public static func remove(for path: String) {
        store.setModelConfig(nil, named: modelName(from: path))
    }

    // MARK: - LLaMA.cpp

    nonisolated public static var llamaCppRoot: URL? {
        url(for: .llamaCppRoot, exec: false)
    }

    nonisolated public static var llamaServerBin: URL? {
        url(for: .llamaServerBin, exec: true)
    }

    private nonisolated static func url(for key: AppKey, exec: Bool) -> URL? {
        guard let path = get(key) else { return nil }
        let url = URL(fileURLWithPath: path)
        let reachable = (try? url.checkResourceIsReachable()) == true
        let executable = !exec || FileManager.default.isExecutableFile(atPath: path)
        return reachable && executable ? url : nil
    }

    nonisolated public static var defaultLlamaCppPath: String {
        "\(NSHomeDirectory())/llama.cpp"
    }

    nonisolated public static var defaultLlamaServerBinPath: String {
        "\(defaultLlamaCppPath)/build/bin/llama-server"
    }

    // MARK: - Reset Network Settings

    nonisolated public static func resetAPISettings() {
        reset(.apiListenMode)
        reset(.apiPort)
        reset(.bonjourName)
    }
}
