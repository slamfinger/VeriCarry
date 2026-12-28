#if VERICARRY_CORE_PACKAGE
import Foundation
#if canImport(Darwin) || os(Linux)
import Dispatch
#endif
import VeriCarryRuntimeContract
import VeriCarryInferenceHost
import VeriCarryProcessSupport
import LOCALBCore
import VeriCarrySocketTransport

/// The off-Apple host: the wire layer on the socket listener, plaintext on
/// loopback, one optional llama.cpp child and the cloud models the operator
/// declared.
///
/// A model this host cannot serve is refused instead of answered under another
/// model's name: no route and no engine is a refusal, not a degradation.
public enum PortableHost {
    public static func run(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws {
        let configuration = try Configuration(environment: environment)
        // One read per launch, matching the app: the digest/render budgets
        // are launch-time too. The shell restarts the host after a settings save.
        RuntimeTraceLogger.settingsOverride = { configuration.diagnostics }
        let (server, engine, summary) = try make(
            configuration: configuration, environment: environment)
        // A host killed without the chance to stop its child leaves
        // llama-server holding the weights; the next start would run beside it.
        // Clear those before this host's own engine exists.
        if let engine {
            await EngineOrphanSweep.sweep(
                executables: [engine.binary],
                trace: { RuntimeTraceLogger.shared.trace($0) })
        }
        // The local lane is a child process, not a lazy connect: a host that
        // never starts it answers `local` with a refused socket. Start it
        // first, and stop it if the listener cannot come up.
        try await engine?.start()
        do {
            try server.start()
        } catch {
            await engine?.stop()
            throw error
        }
        print(summary)
        // `engine` stays alive through the closures the server holds.
        _ = engine
        #if canImport(Darwin) || os(Linux)
        // No shell above this host: SIGINT/SIGTERM must take the child with
        // it, or the next start finds a llama-server still holding the RAM.
        let (stop, signalSources) = stopSignals()
        for await _ in stop { break }
        _ = signalSources
        await engine?.stop()
        server.stop()
        #else
        while true {
            try await Task.sleep(for: .seconds(3600))
        }
        #endif
    }

    #if canImport(Darwin) || os(Linux)
    /// SIGINT and SIGTERM end the host. The sources are returned so the caller
    /// keeps them alive; a released signal source stops delivering.
    private static func stopSignals() -> (AsyncStream<Void>, [DispatchSourceSignal]) {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        var sources: [DispatchSourceSignal] = []
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { continuation.yield() }
            source.resume()
            sources.append(source)
        }
        return (stream, sources)
    }
    #endif

    /// The port this host would listen on, resolved by the same `Configuration`
    /// `run()` uses.
    ///
    /// The tray must hand out the address on the port the host actually took; a
    /// second resolution path would be a second answer waiting to disagree with
    /// the first. An unreadable configuration falls back to the product default
    /// rather than to zero — a tray that points at `:0` is worse than one that
    /// points at the port a fresh install would have used.
    public static func resolvedPort(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        (try? Configuration(environment: environment).port) ?? InferenceNodeDefaults.apiPort
    }

    /// Build the host without starting it. `engine` is started by the caller.
    static func make(
        environment: [String: String]
    ) throws -> (server: HTTPServer, engine: PortableLocalEngine?, summary: String) {
        let configuration = try Configuration(environment: environment)
        return try make(configuration: configuration, environment: environment)
    }

    static func make(
        configuration: Configuration,
        environment: [String: String]
    ) throws -> (server: HTTPServer, engine: PortableLocalEngine?, summary: String) {
        let engine = try configuration.engine.map { engine in
            try PortableLocalEngine(
                binary: engine.binary,
                modelPath: engine.modelPath,
                contextSize: engine.contextSize,
                gpuLayers: engine.gpuLayers)
        }
        // With neither engine nor upstream there is no model to name, and
        // `local` would be a lie about a machine that has nothing loaded. The
        // listener's own id is the information-space pseudo-route: a request
        // that resolves to it reaches `generateHandler` and is refused there.
        let servesNothing = engine == nil && configuration.upstreams.isEmpty
        let primary = engine != nil
            ? PortableLocalEngine.alias
            : configuration.upstreams.first?.model ?? ModelRouteID.informationSpace
        let extraModels = configuration.upstreams
            .map(\.model)
            .filter { $0 != primary }
        let server = HTTPServer(
            port: configuration.port,
            modelId: primary,
            bindHost: configuration.bindHost,
            bonjourEnabled: false,
            generateHandler: { requestId, _, _, _, messages, tools, config,
                              onChunk, onToolCall, onReasoning in
                guard let engine else {
                    throw ServiceError.backendNotAvailable(
                        servesNothing
                            ? "this host serves no model: the information space needs none. "
                                + "Declare VERICARRY_ENGINE_GGUF (or LLaMAModelPath in "
                                + "\(ManagedPaths.configFile.path)) to generate"
                            : "\(primary) is not served by a local engine; relayed models "
                                + "are listed by their own upstream")
                }
                return try await engine.client.generate(
                    requestId: requestId, messages: messages, tools: tools,
                    config: config, onChunk: onChunk,
                    onToolCall: onToolCall, onReasoning: onReasoning)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("branch forks need a local engine")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("branch deletes need a local engine")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true },
            additionalModelEntriesProvider: { extraModels.map { ["id": $0] } },
            passthroughProfileProvider: { requested, wire in
                configuration.upstreams.first {
                    $0.model == requested && $0.route.profile.wire == wire
                }?.route
            },
            cloudModelWiresProvider: { requested in
                configuration.upstreams
                    .filter { $0.model == requested }
                    .map { $0.route.profile.wire }
            })
        server.listenerBackend = .socket
        let scheme: String
        if configuration.bindsLAN {
            // A LAN bind is TLS or nothing. On a platform whose listener cannot
            // terminate TLS the throw is the refusal — never a plaintext port on
            // a routable address.
            #if canImport(COpenSSL) || canImport(CSChannel)
            // The identity lives in this host's own managed root, not the
            // process's: an embedded host must not read the invoking user's.
            let root = ManagedPaths.managedRoot(env: environment)
            let transportIdentityStore = LOCALBTransportIdentityStore(rootDirectory: root)
            let identity = try transportIdentityStore.loadOrCreate()
            server.configureLOCALBSecurityMode(.secure)
            server.configureLOCALBTransport(identity: identity)
            // The LAN listener is TLS, and its protected routes are governed
            // by the LOCALB request-authorization state: without it every
            // protected route fails closed even for a registered Client Bearer.
            // Attach it here the same way the app's default wiring does — from
            // the operational LOCALB host when one exists. This host only
            // creates a transport identity (loadOrCreate above); a profile
            // that has never run the first-run ceremony reports notInitialized
            // and keeps the transport-only secure default (routes stay closed).
            // A present-but-broken checkpoint propagates as the typed
            // LOCALBStatus, never as a silent plaintext fallback.
            let hostDirectory = root.appendingPathComponent("localb", isDirectory: true)
            // Verification must read the same root the identity above came
            // from. `resolveOperational`'s default stores follow the process
            // environment, so a `make(environment:)` caller that redirects
            // VERICARRY_HOME would otherwise verify this root's checkpoint
            // against another root's signing key and transport identity.
            let keychainStore = LOCALBKeychainSignerStore(
                keychainPath: hostDirectory
                    .appendingPathComponent("production-signer.key").path)
            switch try LOCALBHostRuntime.resolveOperational(
                hostDirectory: hostDirectory,
                keychainStore: keychainStore,
                transportIdentityStore: transportIdentityStore
            ) {
            case .operational(let context):
                server.configureLOCALBRequestAuth(
                    coordinator: context.pairingCoordinator(),
                    trustedCheckpoint: { try context.currentTrustedCheckpoint() })
            case .notInitialized:
                break
            }
            scheme = "https"
            #else
            throw SocketTransportError.tlsUnsupported
            #endif
        } else {
            server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
            scheme = "http"
        }
        let cloud = configuration.upstreams
            .map { "\($0.model) via \($0.route.profile.baseURL)" }
        let local = engine == nil ? [] : ["\(PortableLocalEngine.alias) via llama.cpp"]
        // Both facts survive the merge: where it listens (scheme + bind host)
        // and whether anything is served at all (no model is a valid host).
        let served = local + cloud
        let summary = "vericarry-server listening on \(scheme)://\(configuration.bindHost):"
            + "\(configuration.port) "
            + (served.isEmpty
                ? "(no model; information space only)"
                : "(" + served.joined(separator: ", ") + ")")
        return (server, engine, summary)
    }

    struct Configuration: Sendable {
        struct Upstream: Sendable {
            let model: String
            let route: PassthroughRoute
        }
        struct Engine: Sendable {
            let binary: String
            let modelPath: String
            let contextSize: Int
            let gpuLayers: Int
        }

        let port: Int
        let bindHost: String
        let upstreams: [Upstream]
        let engine: Engine?
        /// `vericarry.traceDiagnostics`; nil follows the build default.
        let diagnostics: Bool?

        /// A bind address that is not this machine. Such a listener only starts
        /// with TLS: there is no plaintext LAN mode.
        var bindsLAN: Bool { !InferenceNodeDefaults.isLoopbackBindHost(bindHost) }

        init(environment: [String: String]) throws {
            func value(_ name: String) -> String {
                environment[name]?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }

            // The same file the app writes: a host that made the operator learn
            // a second vocabulary would be a second owner of the same setting.
            // Environment still wins, so a CI lane (temporary `VERICARRY_HOME` plus
            // explicit variables) reads exactly what it read before.
            let file = try Self.fileSettings(environment: environment)
            func setting(_ variable: String, _ configKey: String) -> String {
                let fromEnvironment = value(variable)
                if !fromEnvironment.isEmpty { return fromEnvironment }
                return (file[configKey] ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let engineModel = setting("VERICARRY_ENGINE_GGUF", "LLaMAModelPath")
            if !engineModel.isEmpty {
                let declared = setting("VERICARRY_ENGINE_BIN", "LlamaServerBin")
                let binary = declared.isEmpty ? Self.defaultEngineBinary : declared
                guard FileManager.default.isExecutableFile(atPath: binary) else {
                    throw ServiceError.backendNotAvailable(
                        "the local engine binary is not executable: \(binary) "
                            + "(run `vericarry-server --install-engine` for the pinned build, "
                            + "or set VERICARRY_ENGINE_BIN)")
                }
                guard FileManager.default.fileExists(atPath: engineModel) else {
                    throw ServiceError.backendNotAvailable(
                        "the local model file does not exist: \(engineModel)")
                }
                let context = Int(value("VERICARRY_ENGINE_CTX")) ?? 8192
                let layers = Int(value("VERICARRY_ENGINE_NGL")) ?? 99
                self.engine = Engine(
                    binary: binary, modelPath: engineModel,
                    contextSize: max(1024, context), gpuLayers: max(0, layers))
            } else {
                self.engine = nil
            }

            var upstreams: [Upstream] = []
            let table = value("VERICARRY_UPSTREAMS")
            if !table.isEmpty {
                upstreams = try Self.parseUpstreams(table)
            } else if !value("VERICARRY_UPSTREAM_BASE_URL").isEmpty
                        || !value("VERICARRY_UPSTREAM_MODEL").isEmpty {
                upstreams = [try Self.upstream(
                    baseURL: value("VERICARRY_UPSTREAM_BASE_URL"),
                    model: value("VERICARRY_UPSTREAM_MODEL"),
                    apiKey: value("VERICARRY_UPSTREAM_API_KEY"),
                    wire: value("VERICARRY_UPSTREAM_WIRE"))]
            } else {
                // The same `CloudAPIProfiles` table the app writes; keys stay
                // in the credential store. A declaration without a stored key
                // is not routed, matching the app's "missing credential".
                upstreams = try Self.configUpstreams(
                    file: file, environment: environment)
            }
            // No engine and no upstream is a valid host, not a half-configured
            // one: the information space needs no model. The app has always
            // served IS without one, and a fresh Windows/Linux install that
            // refused to start until a model was declared had no IS at all —
            // the one thing this host can do without any weights.
            var seen: Set<String> = []
            for upstream in upstreams {
                guard seen.insert(upstream.model).inserted else {
                    throw ServiceError.backendNotAvailable(
                        "two upstreams declare the same model: \(upstream.model)")
                }
                // `local` is this host's own alias. With an engine it names the
                // child; an upstream with that name would be listed once and
                // relayed by a route the alias resolution never reaches.
                if self.engine != nil, upstream.model == PortableLocalEngine.alias {
                    throw ServiceError.backendNotAvailable(
                        "an upstream cannot be named \(PortableLocalEngine.alias): "
                            + "that is the local engine's alias")
                }
            }
            self.upstreams = upstreams

            // Where the listener binds. Loopback is the default and the only
            // value that runs without TLS; anything else is a LAN bind and the
            // host refuses to serve it unencrypted.
            let declaredHost = setting("VERICARRY_BIND", "ListenHost")
            if !declaredHost.isEmpty {
                self.bindHost = declaredHost
            } else if (file["APIListenMode"] ?? "").lowercased() == "lan" {
                self.bindHost = InferenceNodeDefaults.lanBindHost
            } else {
                self.bindHost = InferenceNodeDefaults.defaultBindHost
            }

            let rawPort = setting("VERICARRY_HTTP_PORT", "APIPort")
            let port = rawPort.isEmpty ? InferenceNodeDefaults.apiPort : Int(rawPort) ?? 0
            guard (1...65535).contains(port) else {
                throw ServiceError.backendNotAvailable("VERICARRY_HTTP_PORT must be in 1...65535")
            }
            self.port = port

            switch (file["vericarry.traceDiagnostics"] ?? "").lowercased() {
            case "1", "true": self.diagnostics = true
            case "0", "false": self.diagnostics = false
            default: self.diagnostics = nil
            }
        }

        /// Cloud upstreams declared in the app's `config.json` (`CloudAPIProfiles`,
        /// or the singular `CloudAPIProfile` fallback). Credentials are read from
        /// the same store the app writes; a profile without a key is skipped, not
        /// treated as a misconfigured host.
        private static func configUpstreams(
            file: [String: String],
            environment: [String: String]
        ) throws -> [Upstream] {
            let decoder = JSONDecoder()
            var profiles: [CloudAPIProfile] = []
            if let raw = file["CloudAPIProfiles"],
               let data = raw.data(using: .utf8),
               let list = try? decoder.decode([CloudAPIProfile].self, from: data) {
                profiles = list
            } else if let raw = file["CloudAPIProfile"],
                      let data = raw.data(using: .utf8),
                      let one = try? decoder.decode(CloudAPIProfile.self, from: data) {
                profiles = [one]
            }
            var result: [Upstream] = []
            for profile in profiles {
                guard (try? profile.validate()) != nil else { continue }
                let model = profile.model.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !model.isEmpty else { continue }
                guard let key = try? HostCredentialAdmin.read(
                    credentialID: profile.id, environment: environment), !key.isEmpty
                else { continue }
                result.append(Upstream(
                    model: model,
                    route: PassthroughRoute(profile: profile, apiKey: key)))
            }
            return result
        }

        /// The non-secret half of `config.json`, read and never written.
        ///
        /// Read-only is not an optimisation: the app owns that file, and a host
        /// that created an empty one before the app's first launch would leave
        /// nothing for the app's one-time plist migration to move into, so the
        /// operator's settings would be stranded in the retired store.
        ///
        /// The root comes from this host's own environment, never from the
        /// process's: a caller that hands in a table (a test, an embedding) must
        /// not read the invoking user's settings by accident.
        private static func fileSettings(environment: [String: String]) throws -> [String: String] {
            let url = ManagedPaths.managedRoot(env: environment)
                .appendingPathComponent("config.json")
            // Absent is the normal state of a host that is configured by
            // environment alone; it is not an error.
            guard let data = FileManager.default.contents(atPath: url.path) else { return [:] }
            let parsed: Any
            do {
                parsed = try JSONSerialization.jsonObject(with: data)
            } catch {
                throw ServiceError.backendNotAvailable(
                    "\(url.path) does not parse: \(error.localizedDescription)")
            }
            guard let document = parsed as? [String: Any] else {
                throw ServiceError.backendNotAvailable(
                    "\(url.path) is not a JSON object")
            }
            guard let settings = document["settings"] as? [String: Any] else { return [:] }
            var values: [String: String] = [:]
            for (key, value) in settings {
                if let text = value as? String {
                    values[key] = text
                } else if let number = value as? NSNumber {
                    // The app's own migration accepts numbers; a port typed as
                    // `8000` instead of `"8000"` must not be silently ignored.
                    values[key] = number.stringValue
                }
            }
            return values
        }

        /// `VERICARRY_UPSTREAMS` is a JSON array, or `@/path/to/table.json`. Each
        /// entry: {"base_url", "model", "api_key", "wire"?}.
        private static func parseUpstreams(_ raw: String) throws -> [Upstream] {
            let text: String
            if raw.hasPrefix("@") {
                let path = String(raw.dropFirst())
                guard let file = try? String(contentsOfFile: path, encoding: .utf8) else {
                    throw ServiceError.backendNotAvailable(
                        "cannot read the upstream table: \(path)")
                }
                text = file
            } else {
                text = raw
            }
            guard let list = try? JSONSerialization.jsonObject(with: Data(text.utf8))
                as? [[String: Any]] else {
                throw ServiceError.backendNotAvailable(
                    "VERICARRY_UPSTREAMS must be a JSON array of objects")
            }
            return try list.map { entry in
                try upstream(
                    baseURL: (entry["base_url"] as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    model: (entry["model"] as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    apiKey: (entry["api_key"] as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    wire: (entry["wire"] as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        private static func upstream(
            baseURL: String, model: String, apiKey: String, wire: String
        ) throws -> Upstream {
            guard !baseURL.isEmpty, !model.isEmpty, !apiKey.isEmpty else {
                throw ServiceError.backendNotAvailable(
                    "an upstream needs base_url, model and api_key")
            }
            let parsedWire: CloudAPIProfile.Wire
            if wire.isEmpty {
                parsedWire = .chat
            } else if let declared = CloudAPIProfile.Wire(rawValue: wire.lowercased()) {
                parsedWire = declared
            } else {
                let known = CloudAPIProfile.Wire.allCases
                    .map(\.rawValue).joined(separator: ", ")
                throw ServiceError.backendNotAvailable(
                    "unknown upstream wire \"\(wire)\"; use one of: \(known)")
            }
            let profile = CloudAPIProfile(
                baseURL: baseURL, model: model,
                wire: parsedWire)
            // The profile owns the upstream trust rule: HTTPS, or plain HTTP on
            // loopback only. The host does not restate it.
            try profile.validate()
            return Upstream(
                model: model,
                route: PassthroughRoute(profile: profile, apiKey: apiKey))
        }

        private static var defaultEngineBinary: String {
            #if os(Windows)
            return ManagedPaths.bin.appendingPathComponent("llama-server.exe").path
            #else
            return ManagedPaths.bin.appendingPathComponent("llama-server").path
            #endif
        }
    }
}
#endif
