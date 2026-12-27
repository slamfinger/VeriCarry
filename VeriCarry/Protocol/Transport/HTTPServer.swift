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

enum ListenerBackend {
    #if canImport(Network)
    case network
    #endif
    case socket
}

/// VeriCarry local / LAN-shared OpenAI-compatible HTTP server
///
/// Design boundaries:
/// - Owns HTTP/TCP, OpenAI JSON, SSE, connection lifetime, Responses, cancellation.
/// - Does not own generation queue / KV cache / prefix cache / tool execution.
/// - NativeMLX.generate(...) is the only inference entry point.
/// - NativeMLX.SessionGenerationGate enforces one Session's concurrency.
///
/// Session / KV layering principles:
///
/// 1. HTTPServer only decides which logical Session a request belongs to.
/// 2. HTTPServer must not infer a Session from messages.
/// 3. HTTPServer must not collapse SessionIds across requests for KV reuse.
/// 4. NativeMLX / KV Runtime decides Physical KV reuse from the real token prefix,
///    tool fingerprint, and runtime lineage.
///
/// OpenAI Chat / Completions:
///
///     explicit session
///             ↓
///     preserve client identity
///             ↓
///     no explicit session
///             ↓
///     request-scoped session
///
/// Forbidden:
///
///     messages
///        ↓
///     deriveStableSessionId()
///        ↓
///     forced Session merging
///
/// Responses:
///
/// previous_response_id
///         ↓
/// StoredResponse
///         ↓
/// parent.agentId / parent.sessionId / parent.logicalBranchId
///         ↓
/// canonicalMessages
///         ↓
/// NativeMLX.generate(...)
///         ↓
/// StoredResponse(newResponseId)
///
/// StoredResponse holds only protocol-level logical history, never Physical KV.
/// NativeMLX alone decides Physical KV reuse from the real token prefix,
/// tool fingerprint, and runtime lineage.
public final class HTTPServer: @unchecked Sendable {

    // MARK: - Public Types

    /// Resource limits for incomplete HTTP connections. Deadlines are absolute
    /// per protocol phase and are not extended by trickle progress.
    public struct RequestLimits: Sendable {
        public let maxConnections: Int
        public let headerTimeout: Duration
        public let bodyTimeout: Duration

        public init(
            maxConnections: Int = 64,
            headerTimeout: Duration = .seconds(10),
            bodyTimeout: Duration = .seconds(60)
        ) {
            precondition(maxConnections > 0, "maxConnections must be positive")
            precondition(headerTimeout > .zero, "headerTimeout must be positive")
            precondition(bodyTimeout > .zero, "bodyTimeout must be positive")
            self.maxConnections = maxConnections
            self.headerTimeout = headerTimeout
            self.bodyTimeout = bodyTimeout
        }

        /// Deadlines follow `config.json` (`tuning.request*TimeoutSeconds`,
        /// `tuning.maxConnections`), falling back to the code defaults.
        public static var production: RequestLimits {
            RequestLimits(
                maxConnections: RuntimeConfig.tuning.maxConnections,
                headerTimeout: .seconds(RuntimeConfig.tuning.requestHeaderTimeoutSeconds),
                bodyTimeout: .seconds(RuntimeConfig.tuning.requestBodyTimeoutSeconds))
        }
    }

    public typealias GenerateHandler = @Sendable (
        _ requestId: String,
        _ agentId: String?,
        _ sessionId: String,
        _ logicalBranchId: String,
        _ messages: [JSONValue],
        _ tools: [JSONValue]?,
        _ config: ModelConfig,
        _ onChunk: @escaping @Sendable (String) -> Void,
        _ onToolCall: @escaping @Sendable (ParsedToolCall) -> Void,
        _ onReasoning: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationResult

    public typealias CheckHealthHandler = @Sendable () async -> Bool

    public typealias CancelGenerationHandler = @Sendable (_ requestId: String) -> Void

    public typealias ForkBranchHandler = @Sendable (
        _ agentId: String?,
        _ sessionId: String,
        _ sourceBranch: String,
        _ targetBranch: String
    ) async throws -> SessionCacheMetadata

    /// Branch deletion outcome/error types live at module scope next to the
    /// runtime's own branch lifecycle implementation (NativeMLX.swift); the
    /// handler below only carries the contract.
    public typealias DeleteBranchHandler = @Sendable (
        _ agentId: String?,
        _ sessionId: String,
        _ logicalBranchId: String,
        _ expectedGeneration: UInt64?
    ) async throws -> BranchDeletionOutcome

    public typealias ListBranchesHandler = @Sendable (
        _ agentId: String?,
        _ sessionId: String
    ) -> [String]

    /// Pre-generation budget gate. Called AFTER the information turn is prepared
    /// (IS injection applied) and BEFORE any SSE head or model work. Returns the
    /// rendered-prompt verdict; the runtime owns the counting.
    public typealias RequestBudgetHandler = @Sendable (
        _ requestId: String,
        _ agentId: String?,
        _ sessionId: String,
        _ logicalBranchId: String,
        _ messages: [JSONValue],
        _ tools: [JSONValue]?,
        _ config: ModelConfig,
        _ budgetHeaderMs: Int?
    ) async -> RequestBudgetVerdict

    // MARK: - Limits

    static let maxHeaderBytes = 64 * 1024
    static let maxHeaderLineBytes = 8 * 1024
    static let maxHeaderCount = 128
    static let maxBodyBytes = 16 * 1024 * 1024
    static let receiveChunkSize = 32 * 1024

    // MARK: - HTTP Errors

    enum HTTPServerError: Error {
        case badRequest(String)
        case requestReadTimedOut
        case payloadTooLarge
        case unsupportedTransferEncoding(String)
        case expectationFailed
        case clientDisconnected
        case localbTransportNotTrusted
        case clientTransportNotTrusted
        case clientAuthenticationRequired
        case clientCredentialRejected
        case localbAuthorizationUnavailable
        case localbRequestRejected(reason: String)
        case localbRouteDenied(reason: String)

        var statusCode: Int {
            switch self {
            case .badRequest, .clientDisconnected:
                return 400
            case .requestReadTimedOut:
                return 408
            case .payloadTooLarge:
                return 413
            case .unsupportedTransferEncoding:
                return 501
            case .expectationFailed:
                return 417
            case .localbTransportNotTrusted, .clientTransportNotTrusted:
                return 403
            case .clientAuthenticationRequired, .clientCredentialRejected:
                return 401
            case .localbAuthorizationUnavailable:
                return 503
            case .localbRequestRejected:
                return 401
            case .localbRouteDenied:
                return 403
            }
        }

        var message: String {
            switch self {
            case .badRequest(let message):
                return message
            case .requestReadTimedOut:
                return "Request read deadline exceeded"
            case .payloadTooLarge:
                return "Request body too large"
            case .unsupportedTransferEncoding(let value):
                return "Unsupported Transfer-Encoding: \(value)"
            case .expectationFailed:
                return "Unsupported Expect header"
            case .clientDisconnected:
                return "Client disconnected before the request was complete"
            case .localbTransportNotTrusted:
                return "Protected requests require a LOCALB TLS connection"
            case .clientTransportNotTrusted:
                return "LAN Client requests require a TLS connection"
            case .clientAuthenticationRequired:
                return "A registered VeriCarry Client Bearer credential is required"
            case .clientCredentialRejected:
                return "The VeriCarry Client credential is unknown or revoked"
            case .localbAuthorizationUnavailable:
                return "LOCALB request authorization is not configured"
            case .localbRequestRejected(let reason):
                return reason
            case .localbRouteDenied(let reason):
                return reason
            }
        }
    }

    // MARK: - HTTP Request

    /// Internal (not file-private) so handler extensions in this module can
    /// share the single parsed-request type without re-parsing targets.
    struct HTTPRequest {
        let method: String

        /// Route path derived exactly once at parse time from the validated
        /// request target (query removed). Routing and dispatch consume this
        /// single derivation; nothing re-splits the target later.
        let path: String

        /// Exact origin-form request target as received, including the query
        /// string. This verbatim view is what a LOCALB request proof signs;
        /// `path` is only a derived route view of it.
        let requestTarget: String

        /// Authority from the single accepted Host header (empty only for
        /// HTTP/1.0 requests without Host).
        let authority: String

        let headers: [String: String]
        let body: Data
    }

    // MARK: - Server State

    private enum ListenerConfigurationError: LocalizedError {
        case invalidPort(Int)
        var errorDescription: String? {
            switch self {
            case .invalidPort(let value):
                return "Invalid listener port \(value); expected 1...65535"
            }
        }
    }

    private static func endpointPort(for value: Int) -> UInt16? {
        guard (1...65535).contains(value), let rawValue = UInt16(exactly: value) else {
            return nil
        }
        return rawValue
    }

    private var listenerConfigurationFailure: ListenerConfigurationError?
    private func configureCompatibilityPort(_ value: Int?) {
        guard let value else {
            localbPlaintextCompatibilityPort = nil
            return
        }
        guard let endpoint = Self.endpointPort(for: value) else {
            listenerConfigurationFailure = .invalidPort(value)
            localbPlaintextCompatibilityPort = nil
            return
        }
        localbPlaintextCompatibilityPort = endpoint
    }

    private let port: Int
    private let bindHost: String
    private let bonjourEnabled: Bool
    let requestLimits: RequestLimits

    /// The request-answering backend. Listener and connections belong to the server, so
    /// replacing the backend swaps only this value: no listener cancel, no connection
    /// table change, and in-flight cloud streams survive local model loading.
    public struct Backend: @unchecked Sendable {
        var modelId: String
        var generateHandler: GenerateHandler
        var forkBranchHandler: ForkBranchHandler
        var deleteBranchHandler: DeleteBranchHandler
        var listBranchesHandler: ListBranchesHandler
        var checkHealthHandler: CheckHealthHandler
        var additionalModelEntriesProvider: @Sendable () -> [[String: Any]]
        var cancelGenerationHandler: CancelGenerationHandler?
        var capabilitiesProvider: (() -> ModelCapabilityContract?)?
        var baseConfigProvider: () -> ModelConfig
        /// Producer identity for information-turn settlements. Absent only when
        /// the runtime has no resolved model snapshot (headless/library callers).
        var informationTurnProducer: InformationTurnProducerProvider?
        /// Backend-declared digest-compaction default. `nil` = the backend
        /// cannot answer; the explicit `VERICARRY_DIGEST_COMPACTION_KEEP` env value
        /// always wins.
        var digestCompactionDefaultKeep: Int?
        /// Pre-generation budget gate. Absent (nil) means this backend cannot
        /// evaluate a prefill estimate; the turn runs ungoverned.
        var requestBudget: RequestBudgetHandler?
        /// Route 04 bounded request admission.
        var requestAdmission: RequestAdmissionScheduler
        /// Resolves a model on one wire to a provider whose upstream speaks that
        /// wire verbatim. Nil means no declaration carries the name on that wire
        /// (a local engine, or the model is declared on another wire only), so the
        /// request keeps the translating path.
        var passthroughProfileProvider:
            (@Sendable (String, CloudAPIProfile.Wire) -> PassthroughRoute?)?
        /// Every wire a cloud model is declared on. Asked only to explain a call
        /// on a wire that has no route for the name, so the refusal names the
        /// real wiring instead of a hard-coded endpoint list.
        var cloudModelWiresProvider: (@Sendable (String) -> [CloudAPIProfile.Wire])?
        /// Asked only for a model id this host has never seen: a configured
        /// provider may list it. `.listed` means a route was installed, so the
        /// normal dispatch can find it; `.notListed` means no provider lists it;
        /// `.unavailable` means the provider could not be asked (retryable).
        var unknownModelProbe: (@Sendable (String) async -> CloudModelProbeOutcome)?

    }

    /// NSLock-backed box: `Backend` carries non-Sendable closures, so it cannot
    /// be handed in and out of `Mutex.withLock` (which requires a `sending`
    /// result). A plain field under a lock keeps the read path cheap.
    private final class BackendBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Backend
        init(_ value: Backend) { self.value = value }
        func get() -> Backend {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func set(_ value: Backend) {
            lock.lock()
            self.value = value
            lock.unlock()
        }
    }

    private let backendBox: BackendBox

    var modelId: String { backendBox.get().modelId }
    var generateHandler: GenerateHandler { backendBox.get().generateHandler }
    var forkBranchHandler: ForkBranchHandler { backendBox.get().forkBranchHandler }
    var deleteBranchHandler: DeleteBranchHandler { backendBox.get().deleteBranchHandler }
    var listBranchesHandler: ListBranchesHandler { backendBox.get().listBranchesHandler }
    var checkHealthHandler: CheckHealthHandler { backendBox.get().checkHealthHandler }
    var additionalModelEntriesProvider: @Sendable () -> [[String: Any]] {
        backendBox.get().additionalModelEntriesProvider
    }
    var passthroughProfileProvider:
        (@Sendable (String, CloudAPIProfile.Wire) -> PassthroughRoute?)? {
        backendBox.get().passthroughProfileProvider
    }

    var cloudModelWiresProvider: (@Sendable (String) -> [CloudAPIProfile.Wire])? {
        backendBox.get().cloudModelWiresProvider
    }

    var unknownModelProbe: (@Sendable (String) async -> CloudModelProbeOutcome)? {
        backendBox.get().unknownModelProbe
    }
    private var cancelGenerationHandler: CancelGenerationHandler? {
        backendBox.get().cancelGenerationHandler
    }
    var capabilitiesProvider: (() -> ModelCapabilityContract?)? {
        backendBox.get().capabilitiesProvider
    }
    var baseConfigProvider: () -> ModelConfig { backendBox.get().baseConfigProvider }
    var informationTurnProducer: InformationTurnProducerProvider? {
        backendBox.get().informationTurnProducer
    }
    var digestCompactionDefaultKeep: Int? { backendBox.get().digestCompactionDefaultKeep }
    var requestBudget: RequestBudgetHandler? { backendBox.get().requestBudget }
    var requestAdmission: RequestAdmissionScheduler { backendBox.get().requestAdmission }

    /// Replaces backend wholesale. Listener and accepted connections are unaffected;
    /// in-flight requests finish in their connections; new requests use new backend.
    /// Installing a backend changes who answers; it must not change which
    /// upstreams this host can reach. A local engine declares no passthrough,
    /// and inheriting the host's keeps a cloud model routable while that engine
    /// is loaded. Without this, a cloud request falls into the translating path
    /// and is refused there as if the client had used the wrong wire
    /// (2026-12-05 21:52: local MLX loaded, cloud responses dead).
    func install(_ backend: Backend) {
        var next = backend
        let host = backendBox.get()
        if next.passthroughProfileProvider == nil {
            next.passthroughProfileProvider = host.passthroughProfileProvider
        }
        if next.cloudModelWiresProvider == nil {
            next.cloudModelWiresProvider = host.cloudModelWiresProvider
        }
        if next.unknownModelProbe == nil {
            next.unknownModelProbe = host.unknownModelProbe
        }
        backendBox.set(next)
    }

    var backendSnapshot: Backend { backendBox.get() }

    private let queue = DispatchQueue(
        label: "com.vericarry.httpserver.connections",
        qos: .userInitiated
    )

    private var listener: (any WireListener)?
    /// Network.framework wherever the module exists; the socket listener is
    /// what a Windows or Linux build gets. That listener is loopback-only and
    /// refuses TLS, so the default alone never exposes a LAN listener.
    var listenerBackend: ListenerBackend = defaultListenerBackend
    private static let defaultListenerBackend: ListenerBackend = {
        #if canImport(Network)
        return .network
        #else
        return .socket
        #endif
    }()

    private var connections: [ObjectIdentifier: ConnectionContext] = [:]
    private let connectionLock = NSLock()
    private var refusedOverCapCount = 0

    /// Lock-protected, authoritative view of connection admission.
    ///
    /// Tests observe capacity through this snapshot instead of inferring
    /// admission from client TLS state: Network.framework may keep an
    /// over-cap peer in `.waiting`/`.preparing` without surfacing the
    /// reset, which says nothing about whether the server admitted it.
    struct ConnectionSnapshot: Sendable, Equatable {
        /// Sockets currently holding an admission slot.
        let active: Int
        /// Cumulative sockets refused because `active` was already at
        /// `requestLimits.maxConnections`.
        let refusedOverCap: Int
    }

    func connectionSnapshot() -> ConnectionSnapshot {
        connectionLock.withLock {
            ConnectionSnapshot(
                active: connections.count,
                refusedOverCap: refusedOverCapCount
            )
        }
    }

    let responsesStore = ResponsesStateStore()

    // MARK: - LOCALB transport security mode

    /// B1 security-mode matrix (authoritative behavior of start()):
    ///
    /// | mode                        | identity | behavior                              |
    /// |-----------------------------|----------|---------------------------------------|
    /// | secure (default)            | valid    | TLS listener on the main port         |
    /// | secure (default)            | missing  | throws unless explicit loopback port |
    /// | secure + compat port config | missing  | loopback-only API/MCP; no LAN listener|
    /// | secure + compat port config | valid    | TLS main + loopback plaintext compat  |
    /// | legacyPlaintextCompat       | any      | explicit loopback plaintext main port|
    ///
    /// The compatibility endpoint always binds `.loopback` and never replaces
    /// or downgrades the LAN-facing TLS listener.
    public enum LOCALBSecurityMode: Sendable {
        case secure
        case legacyPlaintextCompat
    }

    private var localbSecurityMode: LOCALBSecurityMode = .secure
    private var localbTransportIdentity: LOCALBTransportIdentityHandle?
    private var localbPlaintextCompatibilityPort: UInt16?
    private var plaintextCompatListener: (any WireListener)?
    /// Original typed LOCALBStatus behind a fail-closed transport decision
    /// (identity corrupt / index corrupt / mismatch / …), recorded by the
    /// transport policy so start() propagates the ORIGINAL failure instead
    /// of flattening every cause into transportIdentityMissing. A recorded
    /// failure takes PRIORITY over any configured identity: a re-applied
    /// policy decision on a reused server instance must never be bypassed by a
    /// stale cached identity. If a separate loopback compatibility port is
    /// explicitly configured, only the LAN listener is withheld while that
    /// local endpoint remains available.
    private var localbTransportDecisionFailure: LOCALBStatus?

    /// Called by LOCALBTransportPolicy.apply for .failClosed decisions.
    /// Recording a failure ALSO clears any configured identity — the latest
    /// decision owns the server state.
    public func recordLOCALBTransportFailure(
        _ status: LOCALBStatus,
        plaintextCompatibilityPort: Int? = nil
    ) {
        localbTransportDecisionFailure = status
        localbTransportIdentity = nil
        // A failed LAN identity must not erase the separately configured
        // loopback-only compatibility endpoint.
        listenerConfigurationFailure = nil
        configureCompatibilityPort(plaintextCompatibilityPort)
    }

    /// Explicit operator opt-in for the legacy plaintext listener. Without
    /// this call the server is in .secure mode: a missing or unusable LOCALB
    /// transport identity makes start() fail closed — plaintext is NEVER a
    /// silent fallback.
    public func configureLOCALBSecurityMode(_ mode: LOCALBSecurityMode) {
        localbSecurityMode = mode
    }

    /// Explicit operator action: enable the LOCALB TLS listener with a fully
    /// verified transport identity (see LOCALBTransportIdentityStore —
    /// certificate/private-key/SecIdentity chain already validated). Call
    /// before start(). Optionally keep a legacy plaintext listener on a
    /// SEPARATE port (explicit compatibility).
    public func configureLOCALBTransport(
        identity: LOCALBTransportIdentityHandle,
        plaintextCompatibilityPort: Int? = nil
    ) {
        // Configuring a NEW verified identity clears any stale fail-closed
        // decision from a previous policy round on this instance — success
        // and failure states never coexist.
        localbTransportDecisionFailure = nil
        listenerConfigurationFailure = nil
        localbTransportIdentity = identity
        configureCompatibilityPort(plaintextCompatibilityPort)
    }

    /// LOCALB B3 request-content authorization state. The coordinator is
    /// backed by the LOCALB registry; the trusted-checkpoint provider is
    /// supplied by the host (management plane). When nil, every protected
    /// route fails closed with 503.
    var localbRequestAuthorization:
        (coordinator: LOCALBPairingCoordinator,
         trustedCheckpoint: () throws -> LOCALBRegistryCheckpoint)?

    /// Explicit operator action: enable LOCALB V2 request-content
    /// authorization for protected routes. Permissions are ALWAYS derived
    /// server-side from the canonical method and route path through
    /// localbRoutePolicy(forMethod:routePath:) — the same table is used
    /// for challenge issuance and for request authorization.
    public func configureLOCALBRequestAuth(
        coordinator: LOCALBPairingCoordinator,
        trustedCheckpoint: @escaping () throws -> LOCALBRegistryCheckpoint
    ) {
        localbRequestAuthorization = (coordinator, trustedCheckpoint)
    }

    // MARK: - Init

    public init(
        port: Int,
        modelId: String,
        bindHost: String = "127.0.0.1",
        bonjourEnabled: Bool = true,
        digestCompactionDefaultKeep: Int? = nil,
        generateHandler: @escaping GenerateHandler,
        forkBranchHandler: @escaping ForkBranchHandler,
        deleteBranchHandler: @escaping DeleteBranchHandler,
        listBranchesHandler: @escaping ListBranchesHandler,
        checkHealthHandler: @escaping CheckHealthHandler,
        additionalModelEntriesProvider: @escaping @Sendable () -> [[String: Any]] = { [] },
        cancelGenerationHandler: CancelGenerationHandler? = nil,
        capabilitiesProvider: (() -> ModelCapabilityContract?)? = nil,
        baseConfigProvider: @escaping () -> ModelConfig = { ModelConfig() },
        informationTurnProducer: InformationTurnProducerProvider? = nil,
        requestBudget: RequestBudgetHandler? = nil,
        requestAdmission: RequestAdmissionScheduler? = nil,
        passthroughProfileProvider:
            (@Sendable (String, CloudAPIProfile.Wire) -> PassthroughRoute?)? = nil,
        cloudModelWiresProvider:
            (@Sendable (String) -> [CloudAPIProfile.Wire])? = nil,
        unknownModelProbe: (@Sendable (String) async -> CloudModelProbeOutcome)? = nil,
        requestLimits: RequestLimits = .production
    ) {
        self.port = port
        let normalizedHost =
            bindHost.trimmingCharacters(
                in: .whitespacesAndNewlines
            )

        self.bindHost =
            normalizedHost.isEmpty
            ? "127.0.0.1"
            : normalizedHost

        self.bonjourEnabled = bonjourEnabled
        self.requestLimits = requestLimits

        let admission = requestAdmission
            ?? RequestAdmissionScheduler(limit: RuntimeTuning.requestConcurrencyLevel)
        // Publish FIFO enqueue/cancel/grant/release transitions at their source.
        // Updating only after acquire() resumes misses requests still waiting.
        admission.setSnapshotObserver { snapshot in
            RuntimeStateReporter.shared.setAdmission(
                active: snapshot.active, waiting: snapshot.waiting)
        }
        self.backendBox = BackendBox(
            Backend(
                modelId: modelId,
                generateHandler: generateHandler,
                forkBranchHandler: forkBranchHandler,
                deleteBranchHandler: deleteBranchHandler,
                listBranchesHandler: listBranchesHandler,
                checkHealthHandler: checkHealthHandler,
                additionalModelEntriesProvider: additionalModelEntriesProvider,
                cancelGenerationHandler: cancelGenerationHandler,
                capabilitiesProvider: capabilitiesProvider,
                baseConfigProvider: baseConfigProvider,
                informationTurnProducer: informationTurnProducer,
                digestCompactionDefaultKeep: digestCompactionDefaultKeep,
                requestBudget: requestBudget,
                requestAdmission: admission,
                passthroughProfileProvider: passthroughProfileProvider,
                cloudModelWiresProvider: cloudModelWiresProvider,
                unknownModelProbe: unknownModelProbe))
    }

    /// Best-effort terminal fact for a failed HTTP generation attempt.
    /// The raw engine error, prompt text and filesystem paths are deliberately
    /// excluded: the append-only audit carries only controlled classifications,
    /// request correlation, call count and settlement count.
    @discardableResult
    static func recordHTTPFailureAudit(
        executionID: String,
        requestID: String,
        wire: String,
        terminal: String,
        modelCalls: Int,
        settlementsWritten: Int,
        evidence: [String: String] = [:],
        databaseURL: URL = ManagedPaths.databaseURL
    ) -> FailureAudit.WriteResult? {
        do {
            let db = try ESISDatabase(url: databaseURL, createIfNeeded: true)
            defer { db.close() }
            try db.runMigrations()

            var safeEvidence = evidence
            safeEvidence["request_id"] = requestID
            safeEvidence["wire"] = wire
            safeEvidence["terminal"] = terminal
            let event = FailureAudit.Event(
                executionID: executionID,
                attempt: 1,
                phase: .g,
                cause: nil,
                origin: .request,
                evidence: safeEvidence,
                modelCalls: max(0, modelCalls),
                settlementsWritten: max(0, settlementsWritten),
                detail: "wire=\(wire) terminal=\(terminal)")
            let result = db.recordFailureAudit(event)
            RuntimeTraceLogger.shared.trace(
                "[FAILURE_AUDIT] wire=\(wire) execution=\(RuntimeTraceLogger.short(executionID)) "
                    + "persisted=\(result.auditPersisted ? 1 : 0) "
                    + "failure_class=\(result.failureClass ?? "none")")
            return result
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[FAILURE_AUDIT] wire=\(wire) execution=\(RuntimeTraceLogger.short(executionID)) "
                    + "persisted=0 failure_class=database_unavailable")
            return nil
        }
    }

    // MARK: - Lifecycle

    private func startPlaintextCompatListener(
        on port: UInt16
    ) throws {
        guard plaintextCompatListener == nil else { return }
        let compatListener: any WireListener
        switch listenerBackend {
        #if canImport(Network)
        case .network:
            compatListener = try NetworkTransport.makeListener(
                .init(
                    bindHost: "127.0.0.1",
                    port: port,
                    securityMode: .plaintext,
                    bonjourServiceName: nil,
                    bonjourServiceType: nil,
                    bonjourEnabled: false
                )
            )
        #endif
        case .socket:
            compatListener = try SocketWireListener(bindHost: "127.0.0.1", port: port)
        }
        compatListener.setNewConnectionHandler { [weak self] connection in
            self?.accept(connection, transportSecurity: .plaintextCompatibility())
        }
        compatListener.setStateUpdateHandler { state in
            switch state {
            case .ready:
                print(
                    "✅ [HTTPServer] loopback compatibility listener ready " +
                    "127.0.0.1:\(port)"
                )
            case .failed(let error):
                print(
                    "❌ [HTTPServer] loopback compatibility listener failed " +
                    "127.0.0.1:\(port): \(error.localizedDescription)"
                )
            case .cancelled:
                print(
                    "🛑 [HTTPServer] loopback compatibility listener stopped " +
                    "127.0.0.1:\(port)"
                )
            default:
                break
            }
        }
        plaintextCompatListener = compatListener
        compatListener.start(queue: queue)
    }

    /// Wait for the listener state; creation alone does not prove a successful bind.
    @MainActor
    private func waitUntilReady(
        _ candidate: any WireListener,
        endpoint: String,
        timeout: Duration
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            // Read the listener state before judging the deadline: this wait
            // runs on the main actor, so a synchronous main-thread stall
            // (TCC/keychain dialogs during launch) can outlast the whole
            // timeout even though the listener became ready meanwhile. A
            // ready listener must win over an expired deadline.
            switch candidate.state {
            case .ready:
                return
            case .failed(let error):
                throw NSError(
                    domain: "VeriCarry.HTTPServer.ListenerStartup",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "\(endpoint) listener failed: \(error.localizedDescription)"]
                )
            case .cancelled:
                throw NSError(
                    domain: "VeriCarry.HTTPServer.ListenerStartup",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "\(endpoint) listener was cancelled before becoming ready"]
                )
            default:
                guard clock.now < deadline else {
                    throw NSError(
                        domain: "VeriCarry.HTTPServer.ListenerStartup",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "\(endpoint) listener did not become ready before the startup deadline"]
                    )
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
        }
    }

    /// Wait for the configured inference endpoint before returning startup
    /// success. In the one-port LAN configuration, the primary TLS listener
    /// serves both loopback and remote clients. An explicitly configured
    /// compatibility listener remains a local-only fallback.
    @MainActor
    func startAndWaitUntilReady(timeout: Duration = .seconds(10)) async throws {
        do {
            try start()

            let isLoopbackBind = InferenceNodeDefaults.isLoopbackBindHost(bindHost)

            // A loopback bind uses its primary listener. For LAN binds, use
            // an explicitly configured loopback compatibility listener only
            // when one exists; otherwise the single TLS listener is also the
            // local inference endpoint.
            let requiredLocalListener: (any WireListener)?
            if isLoopbackBind {
                requiredLocalListener = listener ?? plaintextCompatListener
            } else {
                // With the one-port configuration there is no compatibility
                // listener: the primary TLS listener also serves loopback.
                // An explicitly configured compatibility endpoint remains a
                // supported fallback for callers that opt into it themselves.
                requiredLocalListener = plaintextCompatListener ?? listener
            }
            guard let requiredLocalListener else {
                throw NSError(
                    domain: "VeriCarry.HTTPServer.ListenerStartup",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "no inference listener was created"]
                )
            }
            let requiredLocalEndpoint: String
            if requiredLocalListener === listener {
                requiredLocalEndpoint = isLoopbackBind
                    ? "primary loopback inference"
                    : "single-port LAN TLS inference"
            } else {
                requiredLocalEndpoint = "loopback compatibility inference"
            }
            try await waitUntilReady(
                requiredLocalListener,
                endpoint: requiredLocalEndpoint,
                timeout: timeout
            )

            // A LAN bind has a second, TLS-only listener. Wait for it too in
            // the healthy case, but retain loopback inference if LAN TLS is
            // unavailable or fails asynchronously.
            if !isLoopbackBind,
               let lanListener = listener,
               lanListener !== requiredLocalListener {
                do {
                    try await waitUntilReady(
                        lanListener, endpoint: "LAN TLS", timeout: timeout)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    print(
                        "⚠️ [HTTPServer] local inference remains ready; LAN TLS is unavailable: \(error.localizedDescription)"
                    )
                }
            }
        } catch {
            // A failed local endpoint must never leave a partially started
            // server that the Runtime can mistakenly publish as ready.
            stop()
            throw error
        }
    }
    public func start() throws {
        if listener != nil {
            // The main endpoint is already running. A previous attempt may
            // have retained only the loopback endpoint after a LAN identity
            // failure; do not claim the missing TLS endpoint is started.
            return
        }
        if let listenerConfigurationFailure { throw listenerConfigurationFailure }
        guard let endpointPort = Self.endpointPort(for: port) else {
            throw ListenerConfigurationError.invalidPort(port)
        }
        #if !canImport(COpenSSL) && !canImport(CSChannel)
        // Without a TLS implementation the socket backend cannot serve a LAN
        // port, and it must not fall back to plaintext there.
        if case .socket = listenerBackend, case .secure = localbSecurityMode {
            throw SocketTransportError.tlsUnsupported
        }
        #endif

        let isLoopback = InferenceNodeDefaults.isLoopbackBindHost(bindHost)

        if case .secure = localbSecurityMode,
           let compatPort = localbPlaintextCompatibilityPort {
            // This local endpoint is required for on-device inference in LAN mode.
            // Let synchronous construction/bind errors fail Runtime startup.
            try startPlaintextCompatListener(on: compatPort)
        }

        let acceptSecurity: ConnectionContext.TransportSecurity
        let newListener: any WireListener
        #if canImport(Network)
        let securityMode: NetworkTransport.SecurityMode
        let bonjourServiceType: String
        switch localbSecurityMode {
        case .secure:
            // LAN TLS remains fail-closed. When its identity is missing or
            // invalid, preserve only the explicitly configured loopback API;
            // never substitute plaintext on the LAN-facing port.
            //
            // A LAN bind without a usable TLS identity refuses to start instead
            // of silently degrading to loopback-only, because the shipped
            // configuration never sets a compatibility port; degraded mode would
            // otherwise be the norm, not the exception. The fallback branches
            // below keep the explicit `plaintextCompatibilityPort` opt-in for
            // callers that configure one.
            if let failure = localbTransportDecisionFailure {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS unavailable (\(failure)); " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                    )
                    return
                }
                throw failure
            }
            guard let identity = localbTransportIdentity else {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS identity missing; " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                    )
                    return
                }
                throw LOCALBStatus.transportIdentityMissing
            }
            securityMode = .tls(
                identity: identity.secIdentity,
                spkiSHA256Hex: identity.spkiSHA256Hex
            )
            bonjourServiceType = "_vericarry._tcp"
            acceptSecurity = .tls(spkiSHA256Hex: identity.spkiSHA256Hex)
        case .legacyPlaintextCompat:
            // Listener-boundary invariant: legacy plaintext is loopback-only.
            guard isLoopback else {
                throw LOCALBStatus.plaintextNotAllowedOnLAN
            }
            securityMode = .plaintext
            bonjourServiceType = "_http._tcp"
            acceptSecurity = .plainHTTP
        }

        do {
            switch listenerBackend {
            case .network:
                newListener = try NetworkTransport.makeListener(
                    .init(
                        bindHost: bindHost,
                        port: endpointPort,
                        securityMode: securityMode,
                        bonjourServiceName: "VeriCarry",
                        bonjourServiceType: bonjourServiceType,
                        bonjourEnabled: bonjourEnabled
                    )
                )
            case .socket:
                newListener = try SocketWireListener(bindHost: bindHost, port: endpointPort)
            }
        } catch NetworkTransport.Failure.identityUnusable {
            if plaintextCompatListener != nil {
                print(
                    "⚠️ [HTTPServer] LAN TLS identity unusable; " +
                    "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                )
                return
            }
            throw LOCALBStatus.transportIdentityMismatch
        } catch {
            // Do not discard a working local service because the LAN listener
            // failed to bind. With no local listener, propagate the failure.
            if plaintextCompatListener != nil {
                print(
                    "❌ [HTTPServer] LAN listener creation failed; " +
                    "loopback API/MCP remains available: \(error.localizedDescription)"
                )
                return
            }
            throw error
        }
        #else
        #if canImport(COpenSSL) || canImport(CSChannel)
        // Off Apple the socket listener is the only backend. TLS is terminated
        // by the platform's OpenSSL, with the same boundary the Network
        // listener offers: the LOCALB self-signed identity, its SPKI pin, and
        // client authentication left to the LOCALB challenge.
        if case .secure = localbSecurityMode {
            if let failure = localbTransportDecisionFailure {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS unavailable (\(failure)); " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                    )
                    return
                }
                throw failure
            }
            guard let identity = localbTransportIdentity else {
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS identity missing; " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                    )
                    return
                }
                throw LOCALBStatus.transportIdentityMissing
            }
            let context: PlatformTLSContext
            do {
                context = try PlatformTLSContext(
                    certificateDER: identity.certificateDER,
                    keyDER: identity.privateKeyPKCS8DER)
            } catch {
                // A stored identity that cannot build a context is the same
                // class of failure as an unusable SecIdentity: keep the local
                // endpoint if one was asked for, otherwise refuse to start.
                if plaintextCompatListener != nil {
                    print(
                        "⚠️ [HTTPServer] LAN TLS identity unusable; " +
                        "loopback API/MCP remains on 127.0.0.1:\(localbPlaintextCompatibilityPort ?? 0)"
                    )
                    return
                }
                throw error
            }
            acceptSecurity = .tls(spkiSHA256Hex: identity.spkiSHA256Hex)
            newListener = try SocketWireListener(
                bindHost: bindHost, port: endpointPort, tls: context)
        } else {
            // The listener-boundary invariant the legacy plaintext branch
            // enforces above: plaintext is loopback only.
            guard isLoopback else {
                throw LOCALBStatus.plaintextNotAllowedOnLAN
            }
            acceptSecurity = .plainHTTP
            newListener = try SocketWireListener(bindHost: bindHost, port: endpointPort)
        }
        #else
        // ponytail: no Network.framework and no OpenSSL, so the socket listener
        // is plaintext loopback only. A LAN bind fails closed here instead of
        // serving plaintext on a LAN-facing port; the secure mode already threw
        // at the top of start().
        guard isLoopback else {
            throw LOCALBStatus.plaintextNotAllowedOnLAN
        }
        acceptSecurity = .plainHTTP
        newListener = try SocketWireListener(bindHost: bindHost, port: endpointPort)
        #endif
        #endif

        newListener.setNewConnectionHandler { [weak self] connection in
            self?.accept(connection, transportSecurity: acceptSecurity)
        }

        newListener.setStateUpdateHandler { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                print(
                    "✅ [HTTPServer] 监听 " +
                    "\(self.bindHost):\(self.port) " +
                    "model=\(self.modelId)"
                )
            case .failed(let error):
                print(
                    "❌ [HTTPServer] main listener failed " +
                    "\(self.bindHost):\(self.port): " +
                    "\(error.localizedDescription)"
                )
            case .cancelled:
                print("🛑 [HTTPServer] listener stopped")
            default:
                break
            }
        }

        listener = newListener
        newListener.start(queue: queue)
    }

    public func stop() {
        // cancel() is asynchronous: until the listener reports .cancelled the
        // kernel still owns the port, and a start() on the same port fails with
        // EADDRINUSE. Main-actor serialisation used to hide this on the restart
        // path; once the request path runs off-main, back-to-back stop/start
        // rebinds before the port is released. Bounded: cancel is local, and a
        // listener that never reports must not hold shutdown forever.
        if let old = listener {
            old.cancel()
            Self.waitUntilCancelled(old)
        }
        listener = nil
        if let old = plaintextCompatListener {
            old.cancel()
            Self.waitUntilCancelled(old)
        }
        plaintextCompatListener = nil

        // Queued turns must not wait for a slot that stop() will never release.
        requestAdmission.beginShutdown()

        let contexts: [ConnectionContext] = connectionLock.withLock {
            let live = Array(connections.values)
            let orphans = Array(detachedOrphans.values)
            connections.removeAll()
            // A detached request left `connections` when its client closed;
            // shutdown must reclaim it from the orphan registry too, or the
            // generation keeps running past Runtime stop.
            let liveKeys = Set(live.map(\.key))
            return live + orphans.filter { !liveKeys.contains($0.key) }
        }

        for context in contexts {
            context.markCancelledByRuntime()
            terminate(
                context,
                cancelGeneration: true
            )
        }

        responsesStore.clear()
    }

    /// Blocks until the listener reports `.cancelled`, or the deadline passes.
    /// Called only from `stop()`; a cancel that is already complete returns at once.
    private static func waitUntilCancelled(
        _ listener: any WireListener, timeout: TimeInterval = 1.0
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if case .cancelled = listener.state { return }
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    // MARK: - Connection Lifecycle

    private func accept(
        _ connection: any WireConnection,
        transportSecurity: ConnectionContext.TransportSecurity = .plainHTTP
    ) {
        // Bound sockets before allocating a ConnectionContext, receive task,
        // or per-connection queue. The dictionary includes peers that have
        // not sent a complete request header.
        let context: ConnectionContext? = connectionLock.withLock {
            guard connections.count < requestLimits.maxConnections else {
                refusedOverCapCount += 1
                return nil
            }
            let context = ConnectionContext(
                connection: connection,
                transportSecurity: transportSecurity
            )
            connections[context.key] = context
            return context
        }
        guard let context else {
            // An accepted connection is still in setup until it is started.
            // Starting then immediately cancelling makes the over-cap refusal
            // observable to a TLS peer; cancelling an unstarted accepted
            // connection can leave the remote handshake waiting indefinitely.
            let wireConnection: any WireConnection = connection
            wireConnection.start(queue: queue)
            wireConnection.cancel()
            return
        }

        context.connection.setWireStateUpdateHandler {
            [weak self, weak context] state in

            guard let self, let context else {
                return
            }

            switch state {
            case .failed, .cancelled:
                self.terminateForClientGone(context)

            default:
                break
            }
        }

        // Peer-close listener callback in generation; the EOF path and state-failure
        // path share terminate. r= prints a 6-character short ID that joins [LC] lines.
        // The callback enters from receive completion (@Sendable, connection queue);
        // terminate is MainActor-isolated, so a Task hop runs it with no lock held.
        context.onPeerClosed = { [weak self, weak context] in
            guard let context else {
                return
            }

            RuntimeTraceLogger.shared.trace(
                "[PROTOCOL] peerClosed r=\(String(context.requestId.dropFirst(4).prefix(6)))"
            )

            Task { @MainActor [weak self, weak context] in
                guard let self, let context else {
                    return
                }

                self.terminateForClientGone(context)
            }
        }

        // Each connection owns a serial queue. A blocking callback on one connection
        // (for example os_state dispatch_sync waiting on a main-actor event) must not
        // freeze all connection I/O and listener callbacks, which would make the
        // service globally unresponsive. With per-connection isolation, a block stalls
        // only that connection; other connections and the listener keep running.
        context.connection.start(queue: DispatchQueue(
            label: "com.vericarry.httpserver.conn.\(context.key)"))

        let task = Task {
            [weak self, weak context] in

            guard let self, let context else {
                return
            }

            do {
                guard !context.closed else {
                    return
                }

                let request =
                    try await self.readRequest(
                        from: connection
                    )

                guard !context.closed else {
                    return
                }

                try await self.route(
                    request,
                    context: context
                )

            } catch HTTPServerError.requestReadTimedOut {
                // The receive deadline cancels the underlying connection;
                // terminate removes the context and releases its admission slot.
                self.terminateForClientGone(context)

            } catch HTTPServerError.clientDisconnected {
                // A peer can close while the header/body read is suspended.
                // This is not a malformed live request: no 400 response can be
                // delivered, and the connection/admission slot must be released
                // through the same idempotent disconnect lifecycle.
                self.terminateForClientGone(context)

            } catch is CancellationError {
                // terminate() owns cancellation.

            } catch {
                guard !context.closed else {
                    return
                }

                let serverError =
                    error as? HTTPServerError

                let status =
                    serverError?.statusCode ?? 400

                let message =
                    serverError?.message ??
                    error.localizedDescription

                self.sendError(
                    message,
                    status: status,
                    on: connection,
                    context: context
                )
            }
        }

        if !context.setRequestTask(task) {
            task.cancel()
        }
    }

    func finish(_ context: ConnectionContext) {
        context.markClosed()

        connectionLock.withLock {
            guard connections[context.key] === context else {
                return
            }

            connections.removeValue(
                forKey: context.key
            )
        }
    }

    // terminate uses module-default MainActor isolation; do not annotate it explicitly:
    // explicit isolation makes connection-queue call sites hard warnings. Entries from
    // connection-queue callbacks must hop to the main actor (see onPeerClosed).
    //
    // detach is client-disconnect-only. A running local prefill is hardware work;
    // a remote watchdog is not its semantic end. If the detached generation
    // reaches its completed-turn boundary without cancellation/yield, it may claim
    // and persist the answer, but the closed connection remains fail-closed for
    // outbound events. Manual cancel, Runtime shutdown and a contended orphan yield
    // do not acquire this settlement claim.
    func terminate(
        _ context: ConnectionContext,
        cancelGeneration: Bool,
        detach: Bool = false
    ) {
        let result =
            context.closeAndTakeRequestTask(
                cancelGeneration: cancelGeneration,
                detach: detach,
                claimDetachSlot: { [weak self] in
                    self?.beginDetachedRequest(context) ?? false
                }
            )

        connectionLock.withLock {
            if connections[context.key] === context {
                connections.removeValue(
                    forKey: context.key
                )
            }
        }

        if result.detached {
            // Orphans are registered here: detach removes the connection from
            // `connections`, so retry requests cannot find the orphan through it;
            // must yield inside prefill loop (see yieldDetachedOrphans).
            connectionLock.withLock {
                detachedOrphans[context.key] = context
            }

            // A contender that queued before this detach already ran its single
            // yield check (`yieldDetachedOrphans`) and found no orphan yet, so
            // without a re-check here it waits out the whole prefill nobody will
            // read: 86 s on 2026-12-08 19:00 (a topic-backfill request whose
            // caller left 0.2 s after the live turn enqueued). The policy is
            // already "a contended orphan yields"; this only applies it at the
            // moment the orphan exists instead of at its first generated chunk.
            if !requestAdmission.waitingRequestIDs().isEmpty {
                stopDetachedOrphanIfBusy(context)
            }

            // The slot returns on task end; at once if the task ended or is absent before dequeue.
            if let task = result.requestTask {
                Task { [weak self] in
                    _ = await task.value
                    self?.endDetachedRequest(context.key)
                }
            } else {
                endDetachedRequest(context.key)
            }

            RuntimeTraceLogger.shared.trace(
                "[DETACH] r=\(context.requestId) slots=\(Self.maxDetachedRequests)"
            )
        } else {
            result.requestTask?.cancel()

            if result.shouldCancelGeneration {
                cancelGenerationHandler?(
                    context.requestId
                )
            }
        }

        context.connection.cancel()
    }

    /// Client gone (disconnect / send failure / heartbeat failure): detach and run on.
    /// Manual cancel and runtime shutdown use `terminate(cancelGeneration:)` instead.
    func terminateForClientGone(_ context: ConnectionContext) {
        terminate(
            context,
            cancelGeneration: true,
            detach: true
        )
    }

    /// Cap on generations that may run to completion after a disconnect. The host runs
    /// one model serially, so an orphan is not concurrency but a foreground that left
    /// while the background still pays a cold prefill. A cap of 1 stops a disconnect
    /// storm from queueing unconsumed prefills on the gate; the rest are cancelled.
    ///
    /// The request concurrency tier does not change this cap. The tier relaxes the
    /// number of in-flight requests, but an orphan occupies the single engine
    /// execution window; scaling the cap with the tier would only put unconsumed
    /// prefills ahead of real requests.
    private static let maxDetachedRequests = 1

    private let detachedLock = NSLock()
    private var detachedInFlight = 0
    /// Structured view of detach bookkeeping: decisions read this, not `[DETACH]` text.
    struct DetachedSnapshot: Sendable, Equatable {
        /// Orphans currently registered that still hold an engine window that may be yielded.
        let active: Int
        /// Cumulative registrations: disconnects accepted to run to completion.
        let registered: Int
        /// Cumulative disconnects refused continuation past the cap; these are cancelled.
        let refused: Int
        /// Cumulative engine yields made voluntarily under contention.
        let yielded: Int
        /// Recently registered orphan requests that keep running (short ids, at most 8).
        /// Keeps the identity of which request detached.
        let ids: [String]
    }

    private var detachedRegisteredCount = 0
    private var detachedRefusedCount = 0
    private var detachedYieldedCount = 0
    private var detachedRegisteredIDs: [String] = []

    func detachedSnapshot() -> DetachedSnapshot {
        detachedLock.lock()
        defer { detachedLock.unlock() }
        return DetachedSnapshot(
            active: detachedInFlight,
            registered: detachedRegisteredCount,
            refused: detachedRefusedCount,
            yielded: detachedYieldedCount,
            ids: detachedRegisteredIDs
        )
    }

    /// In-flight disconnect orphans (`detachedByClient` and still holding the engine).
    /// A yield must land before the prefill commits: the vendor's prefix proof
    /// `interruptedPrefixBoundary()` holds only while this round is uncommitted;
    /// cancelling after the prefill finishes and commits always gives
    /// `ledgerDisagrees` (rows ≠ ledger 0), losing the whole paid prefill so the next
    /// round can only rebuild.
    private var detachedOrphans: [ObjectIdentifier: ConnectionContext] = [:]

    private func beginDetachedRequest(_ context: ConnectionContext) -> Bool {
        detachedLock.lock()
        defer { detachedLock.unlock() }
        guard detachedInFlight < Self.maxDetachedRequests else {
            detachedRefusedCount += 1
            return false
        }
        detachedInFlight += 1
        detachedRegisteredCount += 1
        detachedRegisteredIDs.append(RuntimeTraceLogger.short(context.requestId))
        if detachedRegisteredIDs.count > 8 {
            detachedRegisteredIDs.removeFirst(detachedRegisteredIDs.count - 8)
        }
        return true
    }

    private func endDetachedRequest(_ key: ObjectIdentifier) {
        detachedLock.lock()
        if detachedInFlight > 0 {
            detachedInFlight -= 1
        }
        detachedLock.unlock()
        _ = connectionLock.withLock {
            detachedOrphans.removeValue(forKey: key)
        }
    }

    /// Orphan yield: after a disconnect this round runs to completion by default; if a
    /// request with a different question has entered the generation window (waiting or
    /// using the engine), nobody will consume the orphan's answer, so stop it at the
    /// next token boundary through the standard cancellation wiring. The engine keeps
    /// the provable prefix per its own criteria, and the protocol layer stays
    /// fail-closed (no settlement, no commit). A retry with the same promptDigest does
    /// not yield — it is the orphan's consumer: once the orphan settles, the retry is
    /// served by reusableAnswer before admission in under a second (zero model calls).
    /// Killing the orphan forces the retry to pay a cold prefill again, which under a
    /// client that resends on timeout becomes a livelock where no round ever completes.
    /// With nobody waiting, or only same-question retries waiting, the round runs to
    /// completion.
    nonisolated func stopDetachedOrphanIfBusy(_ context: ConnectionContext) {
        guard context.detachedByClient else { return }
        guard orphanShouldYield(context) else { return }
        stopDetachedOrphan(context)
    }

    /// New request queues for the engine: an in-flight orphan of another question yields.
    ///
    /// The only difference from `stopDetachedOrphanIfBusy` is when it fires:
    /// that path waits until the orphan emits its first chunk, when the prefill has
    /// already finished and committed and a cancel only turns the paid prefill into
    /// `memPoolCaptureRefused`. Here the cancel happens as the retry enters the
    /// admission queue, so the cancellation point falls on a chunk boundary of the
    /// prefill loop (the sole cancellation point of `forEachChunk`); the prefix stays
    /// provable and the retry can reuse the memory pool to compute only the rest.
    /// `incomingDigest` is the new contender not yet enqueued (the yield runs before
    /// acquire); same-question retries do not yield (see orphanShouldYield).
    nonisolated func yieldDetachedOrphans(incomingDigest: String?) {
        let orphans = connectionLock.withLock { Array(detachedOrphans.values) }
        for orphan in orphans {
            if orphanShouldYield(orphan, incomingDigest: incomingDigest) {
                stopDetachedOrphan(orphan)
            }
        }
    }

    nonisolated private func stopDetachedOrphan(_ context: ConnectionContext) {
        guard let task = context.takeDetachedRequestTask() else { return }

        task.cancel()
        detachedLock.lock()
        detachedYieldedCount += 1
        detachedLock.unlock()
        RuntimeTraceLogger.shared.trace(
            "[DETACH] stop=1 r=\(context.requestId) reason=generation_contended"
        )
    }

    /// Whether an orphan should yield to contention. It yields only for a different
    /// question, or when the digest cannot be decided (missing/stale), which is
    /// fail-safe; when every contender is the same question (same promptDigest) it
    /// does not yield. After detach this connection is out of `connections`, so a live
    /// generation seen here belongs to someone else; requests queueing for admission
    /// have not yet called `markGenerationStarted()`, so the admission queue's wait
    /// list supplies them. `incomingDigest` is the contender passed in at queueing.
    nonisolated private func orphanShouldYield(
        _ orphan: ConnectionContext, incomingDigest: String? = nil) -> Bool {
        let orphanDigest = RequestBudgetController.shared.promptDigest(
            requestID: orphan.requestId)
        if let incomingDigest, incomingDigest != orphanDigest { return true }
        let live = connectionLock.withLock {
            connections.values.filter {
                $0.generationStarted && $0.requestId != orphan.requestId
            }
        }
        let waiting = requestAdmission.waitingRequestIDs()
        // No contender → run to completion: this is the orphan window's semantics and
        // must not invert to "yield unconditionally" just because the digest is absent.
        // suspend/resume window probes skip remember (model_not_loaded), leaving the
        // orphan digest nil; yielding then kills an uncontended orphan whose retry is
        // still in IS prepare, not yet enqueued. With a contender, nil still yields.
        if live.isEmpty && waiting.isEmpty { return false }
        for other in live {
            let digest = RequestBudgetController.shared.promptDigest(requestID: other.requestId)
            if digest == nil || digest != orphanDigest { return true }
        }
        for id in waiting {
            let digest = RequestBudgetController.shared.promptDigest(requestID: id)
            if digest == nil || digest != orphanDigest { return true }
        }
        return false
    }

    // MARK: - Route 04 request admission

    enum GenerationAdmissionSlot {
        case local(RequestAdmissionScheduler.Ticket)
        case provider
    }

    /// Take a bounded in-flight slot for one generation window. The slot is
    /// taken after the IS/reuse/budget gates and before any SSE head or model
    /// work, so a saturated queue is refused as a real HTTP 503 instead of a
    /// terminal event on an already-accepted stream.
    ///
    /// The slot is taken before `markGenerationStarted()`: a queued turn has
    /// not begun generating, so a peer close must cancel it and leave the
    /// queue instead of qualifying for the detached-orphan window.
    func acquireGenerationAdmission(
        for context: ConnectionContext,
        endpoint: String,
        modelID: String? = nil
    ) async -> GenerationAdmissionSlot? {
        if let modelID, modelID != self.modelId {
            RuntimeTraceLogger.shared.trace(
                "[ADMIT] provider_bypass r=\(RuntimeTraceLogger.short(context.requestId)) "
                    + "endpoint=\(endpoint) model=\(modelID)")
            return .provider
        }
        context.armPeerCloseWatchWhileWait()
        // This request is about to take the engine window: an in-flight orphan yields at
        // prefill, rather than finishing a paid prefill and then being killed (see below).
        // yieldDetachedOrphans).
        yieldDetachedOrphans(
            incomingDigest: RequestBudgetController.shared.promptDigest(
                requestID: context.requestId))
        let started = Date()
        let result = await requestAdmission.acquire(requestId: context.requestId)
        let waitedMs = Int(Date().timeIntervalSince(started) * 1000)
        let snapshot = requestAdmission.debugSnapshot()

        switch result {
        case .admitted(let ticket):
            // agent/branch land with the admission row: each request keeps one traceable
            // identity line, which is what `[PROTOCOL] arrive` exists to provide.
            RuntimeTraceLogger.shared.trace(
                "[ADMIT] grant r=\(RuntimeTraceLogger.short(context.requestId)) endpoint=\(endpoint)"
                    + " agent=\(context.agentId ?? "default")"
                    + " branch=\(context.logicalBranchId ?? "main")"
                    + " level=\(snapshot.capacity) active=\(snapshot.active)"
                    + " waiting=\(snapshot.waiting) waited=\(waitedMs)ms")
            return .local(ticket)

        case .queueFull:
            RuntimeTraceLogger.shared.trace(
                "[ADMIT] reject r=\(RuntimeTraceLogger.short(context.requestId)) endpoint=\(endpoint)"
                    + " reason=queue_full level=\(snapshot.capacity)"
                    + " active=\(snapshot.active) waiting=\(snapshot.waiting)")
            sendError(
                "Server concurrency queue is full; retry shortly",
                status: 503,
                on: context.connection,
                context: context)
            return nil

        case .cancelled:
            RuntimeTraceLogger.shared.trace(
                "[ADMIT] cancel r=\(RuntimeTraceLogger.short(context.requestId)) endpoint=\(endpoint)")
            return nil

        case .shuttingDown:
            RuntimeTraceLogger.shared.trace(
                "[ADMIT] reject r=\(RuntimeTraceLogger.short(context.requestId)) endpoint=\(endpoint)"
                    + " reason=shutting_down")
            sendError(
                "Server is shutting down",
                status: 503,
                on: context.connection,
                context: context)
            return nil
        }
    }

    func releaseGenerationAdmission(
        _ slot: GenerationAdmissionSlot,
        endpoint: String
    ) {
        guard case .local(let ticket) = slot else { return }
        requestAdmission.release(ticket)
        // Keep only "who released": level/active/waiting duplicate release; the truth
        // lives in the admission field of `state/runtime.json`. Release pairs with LC's
        // RELEASED, so it is verbose by default; grant/reject/cancel stay.
        RuntimeTraceLogger.shared.traceVerbose(
            "[ADMIT] release r=\(RuntimeTraceLogger.short(ticket.requestId)) endpoint=\(endpoint)")
    }

    // MARK: - Routing


    /// LOCALB B3 challenge issuance. Requires a trusted LOCALB TLS
    /// connection — the same transport boundary as protected requests. The
    /// permission is derived server-side from the intended canonical method
    /// and route path; the issued challenge is single-use and bound to
    /// (clientKeyID, permission).
    // MARK: - Identity Helpers

    func resolveClientRequestId(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {

        if let value =
            normalizeIdentifier(
                json["request_id"] as? String
            ) {
            return value
        }

        return normalizeIdentifier(
            headers["x-request-id"]
        )
    }

    func normalizedHeaderValue(
        _ value: String?
    ) -> String? {
        RequestIdentityRules.normalizedHeaderValue(value)
    }

    func normalizeIdentifier(
        _ value: String?
    ) -> String? {
        RequestIdentityRules.normalizeIdentifier(value)
    }

    func resolveExplicitAgentId(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {
        RequestIdentityRules.resolveExplicitAgentId(from: json, headers: headers)
    }

    /// The standalone Session this HTTP request uses when no explicit Session is given.
    ///
    /// Note:
    /// - This is execution/session identity, not KV identity.
    /// - It does not participate in cross-request KV reuse decisions.
    /// - Every call generates a new UUID.
    func makeRequestScopedSessionId(
        requestNamespace: String
    ) -> String {

        return "\(requestNamespace)-request:\(UUID().uuidString.lowercased())"
    }

    // MARK: - Execution Identity

    struct ResolvedExecutionIdentity: Sendable {
        let agentId: String?
        let sessionId: String
        let logicalBranchId: String
        let source: String
    }

    /// Identity Resolution for OpenAI Chat / Completions.
    ///
    /// Core principles:
    ///
    /// 1. Explicit session_id / conversation_id / headers:
    ///    Preserved as-is (only length normalization and topology parsing).
    ///
    /// 2. Codex thread_id:
    ///    Kept as the Codex thread session.
    ///
    /// 3. `user` is not used as a Session.
    ///
    /// 4. A Session is not generated from a `messages` prefix.
    ///
    /// 5. Without an explicit Session, each HTTP request gets its own Session.
    ///
    /// 6. KV reuse is decided by NativeMLX / KV Runtime, not here.
    func resolveExecutionIdentity(
        from json: [String: Any],
        headers: [String: String]
    ) -> ResolvedExecutionIdentity {

        let agentId =
            resolveExplicitAgentId(
                from: json,
                headers: headers
            )

        // 1. Explicit Session
        if let explicitSession =
            resolveExplicitSession(
                from: json,
                headers: headers
            ) {

            let topology =
                normalizedSessionTopology(
                    explicitSession
                )

            return ResolvedExecutionIdentity(
                agentId: agentId,
                sessionId: topology.sessionId,
                logicalBranchId:
                    topology.branchId
                    ?? resolveExplicitBranch(
                        from: json,
                        headers: headers
                    )
                    ?? "main",
                source:
                    topology.branchId == nil
                    ? "explicit_session"
                    : "explicit_session_topology"
            )
        }

        // 2. Codex Thread
        if let threadId =
            resolveThreadId(
                from: json,
                headers: headers
            ) {

            return ResolvedExecutionIdentity(
                agentId: agentId,
                sessionId:
                    "codex-thread:\(threadId)",
                logicalBranchId:
                    resolveExplicitBranch(
                        from: json,
                        headers: headers
                    )
                    ?? "main",
                source:
                    "codex.thread_id"
            )
        }

        // 3. No explicit Session.
        //
        // A Session must never be derived from `messages` here.
        //
        // Each HTTP request is independent.
        //
        // NativeMLX can still do the following:
        // - token prefix match
        // - tool fingerprint match
        // - physical KV reuse
        //
        // Sessions therefore need no manual merging.
        let requestSessionId =
            makeRequestScopedSessionId(
                requestNamespace: "openai"
            )

        return ResolvedExecutionIdentity(
            agentId: agentId,
            sessionId: requestSessionId,
            logicalBranchId:
                resolveExplicitBranch(
                    from: json,
                    headers: headers
                )
                ?? "main",
            source:
                "generated_request_session"
        )
    }

    /// Logs the OpenAI Execution Identity in one place.
    ///
    /// This log line is important:
    ///
    /// [VeriCarry Protocol] [EXECUTION]
    /// endpoint=chat.completions
    /// request=req-xxx
    /// clientRequest=...
    /// agent=...
    /// session=...
    /// branch=...
    ///
    /// It verifies:
    /// - Whether two different requests get distinct Sessions.
    /// - Whether any unexpected Session canonicalization occurs.
    func printExecutionIdentity(
        endpoint: String,
        context: ConnectionContext,
        stream: Bool? = nil
    ) {
        // No separate arrive line: `[LC] … to=RUNNING` and `[ADMIT] grant`
        // cover each request; a third arrive line would duplicate the same fact.
        // `RuntimeLifecycleCoordinator.state(of:)` answers whether arrival happened
        // (for example in cancellation-chain tests), so tests must not grep logs.
        // r=/s=/agent/branch/stream stay on the protocol line.

        print(
            "[VeriCarry Protocol] " +
            "[EXECUTION] " +
            "endpoint=\(endpoint) " +
            "request=\(context.requestId) " +
            "clientRequest=\(context.clientRequestId ?? "-") " +
            "agent=\(context.agentId ?? "default") " +
            "session=\(context.sessionId ?? "-") " +
            "branch=\(context.logicalBranchId ?? "main")"
        )
    }

    // MARK: - Request budget gate

    /// `X-Vericarry-Deadline-Ms`: a positive value overrides this request's
    /// budget. Absent, malformed or ≤ 0 falls back to the local setting — a
    /// header can tighten the budget but never switch governance off.
    ///
    /// Note this only has an effect on routes that carry the client's header
    /// map through. LOCALB-authorized routes rebuild headers from the signed
    /// request (`localbDispatchHeaders`), so an unsigned header never arrives
    /// there and the local setting governs — which is exactly why the product
    /// path must not depend on this header.
    nonisolated static func requestBudgetDeadlineMS(
        headers: [String: String]
    ) -> Int? {
        guard
            let raw = headers["x-vericarry-deadline-ms"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            let value = Int(raw),
            value > 0
        else {
            return nil
        }
        return value
    }

    /// Takes the budget verdict as an OBSERVATION. There is no gate.
    ///
    /// No budget gate: it imposes no useful constraint on this path.
    /// answer "will this prefill fit the wall-clock budget" and write a 503
    /// `prefill_budget_exceeded` when it estimated it would not. Two things
    /// retired it: the estimate cannot see a proven memory-pool credit (so a
    /// rejection would kill a warm turn), and under
    /// a client that retries on timeout a rejection is just a slower timeout.
    /// What remains is the `[BUDGET]` reading in the trace — an estimate next
    /// to the next turn's real ttft, for whoever wants the number. Nothing
    /// can fail here, so it returns nothing.
    func observeRequestBudget(
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig,
        agentId: String?,
        sessionId: String,
        logicalBranchId: String,
        headers: [String: String],
        context: ConnectionContext
    ) async {
        guard config.requestedModelID == nil || config.requestedModelID == modelId else {
            noteBudgetGateInactive(reason: "cloud_provider_manages_budget", context: context)
            return
        }
        guard let requestBudget else {
            noteBudgetGateInactive(reason: "handler_unavailable", context: context)
            return
        }
        _ = await requestBudget(
            context.requestId,
            agentId,
            sessionId,
            logicalBranchId,
            messages,
            tools,
            config,
            Self.requestBudgetDeadlineMS(headers: headers)
        )
    }

    /// A wire that never runs the (observation-only) budget estimate records
    /// that instead of leaving a gap in the trace.
    func noteBudgetGateInactive(reason: String, context: ConnectionContext) {
        RuntimeTraceLogger.shared.trace(
            "[BUDGET] r=\(RuntimeTraceLogger.short(context.requestId)) gate=inactive reason=\(reason)")
    }

    func reasonPhrase(
        _ status: Int
    ) -> String {

        switch status {
        case 200:
            return "OK"

        case 204:
            return "No Content"

        case 400:
            return "Bad Request"

        case 404:
            return "Not Found"

        case 413:
            return "Request Entity Too Large"

        case 417:
            return "Expectation Failed"

        case 500:
            return "Internal Server Error"

        case 501:
            return "Not Implemented"

        case 503:
            return "Service Unavailable"

        default:
            return "Error"
        }
    }

}

// MARK: - Thread-Safe Value

nonisolated final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        lock.lock()
        defer {
            lock.unlock()
        }

        return _value
    }

    func set(_ value: T) {
        lock.lock()
        defer {
            lock.unlock()
        }

        _value = value
    }

    func mutate(
        _ transform: (inout T) -> Void
    ) {
        lock.lock()
        defer {
            lock.unlock()
        }

        transform(&_value)
    }

    @discardableResult
    func mutateReturning<R>(
        _ transform: (inout T) -> R
    ) -> R {

        lock.lock()
        defer {
            lock.unlock()
        }

        return transform(&_value)
    }
}

// MARK: - NSLock Helper

private extension NSLock {
    nonisolated func withLock<T>(
        _ body: () throws -> T
    ) rethrows -> T {

        lock()
        defer {
            unlock()
        }

        return try body()
    }
}

// MARK: - Wire Connection Async Receive

extension WireConnection {
    func receiveAsync(
        min: Int = 1,
        max: Int = 32 * 1024
    ) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                continuation in
                receive(
                    minimum: min,
                    maximum: max
                ) { data, _, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: data)
                    }
                }
            }
        } onCancel: {
            // Cancelling the Swift task alone does not cancel a pending receive.
            // Cancel the connection so the callback resumes.
            self.cancel()
        }
    }
}
