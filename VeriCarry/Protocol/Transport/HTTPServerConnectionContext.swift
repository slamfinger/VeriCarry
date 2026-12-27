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
    // MARK: - Connection Context

    /// Whether an accepted peer is this machine, in the only sense the wire
    /// layer is allowed to care about. This is the transport's whole answer to
    /// peer trust: a Linux/Windows carrier classifies its own socket here and
    /// every layer above reads `ConnectionContext.isLoopbackPeer`.

    nonisolated final class ConnectionContext: @unchecked Sendable {
        let connection: any WireConnection
        let key: ObjectIdentifier
        let requestId: String
        let sendQueue: DispatchQueue

        /// The accepting peer is loopback (or a unix socket). Fixed at accept
        /// time from the transport endpoint; never from a request header.
        let isLoopbackPeer: Bool

        /// Terminal/keepalive write for the wire layer. `Wire/` used to call
        /// `connection.send` itself, which kept two wire files tied to Network;
        /// every transport-neutral caller goes through here instead.
        func sendWireChunk(
            _ data: Data,
            isComplete: Bool,
            completion: @escaping @Sendable (Error?) -> Void
        ) {
            connection.send(data, isComplete: isComplete, completion: completion)
        }

        /// Transport-neutral cancel for the same paths.
        func cancelWireConnection() {
            connection.cancel()
        }

        /// Server-side transport security attributes (LOCALB B1).
        /// Populated EXCLUSIVIVELY by accept() from the accepting listener's
        /// own trusted configuration state — never from request headers,
        /// JSON, or any client-supplied value. Plaintext connections can
        /// never masquerade as TLS and never qualify for LOCALB pairing
        /// binding.
        struct TransportSecurity: Sendable {
            let isTLS: Bool
            /// SPKI fingerprint of the TLS listener identity (nil on plaintext).
            let listenerSPKIHashHex: String?
            /// True only on the explicitly-enabled plaintext-compatibility
            /// listener (B1 condition 4); such connections are marked
            /// "unprotected-by-LOCALB" and never gain pairing eligibility.
            let isExplicitPlaintextCompatibility: Bool

            static let plainHTTP = TransportSecurity(
                isTLS: false,
                listenerSPKIHashHex: nil,
                isExplicitPlaintextCompatibility: false
            )

            static func tls(spkiSHA256Hex: String) -> TransportSecurity {
                TransportSecurity(
                    isTLS: true,
                    listenerSPKIHashHex: spkiSHA256Hex,
                    isExplicitPlaintextCompatibility: false
                )
            }

            static func plaintextCompatibility() -> TransportSecurity {
                TransportSecurity(
                    isTLS: false,
                    listenerSPKIHashHex: nil,
                    isExplicitPlaintextCompatibility: true
                )
            }

            /// Value of the X-VeriCarry-Protection response header.
            var protectionHeader: String {
                isTLS ? "localb-tls" : "unprotected-by-LOCALB"
            }

            /// Whether this connection may participate in LOCALB TLS pairing
            /// binding. Plaintext NEVER qualifies, under any configuration.
            var eligibleForLOCALBPairingBinding: Bool { isTLS }
        }

        let transportSecurity: TransportSecurity

        private let stateLock = NSLock()
        private var _clientIdentityID: String?

        private var _requestLine: String?

        /// Resolved once at HTTP ingress from the actual peer endpoint and
        /// Authorization header, never from MCP params, JSON, or forwarded headers.
        var clientIdentityID: String? {
            stateLock.withLock { _clientIdentityID }
        }

        func bindClientIdentity(_ clientID: String) {
            stateLock.withLock { _clientIdentityID = clientID }
        }

        /// "METHOD /path" of the request in flight, bound once at dispatch so a
        /// rejection can name the route it refused. Without a route, a [REJECT]
        /// line is indistinguishable from the client's own error string.
        var requestLine: String? {
            stateLock.withLock { _requestLine }
        }

        func bindRequestLine(_ line: String) {
            stateLock.withLock { _requestLine = line }
        }

        private var _requestTask: Task<Void, Never>?
        private var _clientRequestId: String?
        private var _agentId: String?
        private var _sessionId: String?
        private var _logicalBranchId: String?

        private var _generationStarted = false
        private var _cancellationSignalled = false
        private var _settlementClaimed = false
        private var _closed = false
        private var _cancelledByRuntime = false

        /// Client disconnect after generation start may detach the request if an
        /// orphan slot is granted. A naturally completed generation may still
        /// claim its final settlement; outbound sends remain blocked by `_closed`.
        private var _detachedByClient = false

        /// Orphan-turn yield: a task taken by detach is kept separately so this turn
        /// can stop at a token boundary while another generation waits on the engine.
        /// Taken exactly once so cancellation is not repeated.
        private var _detachedRequestTask: Task<Void, Never>?

        /// Yield and settlement claim are mutually exclusive: once an orphan task is
        /// taken for cancellation, this turn cannot claim settlement. One lock decides
        /// both; first-come wins, otherwise a returning turn cancels and settles.
        private var _detachedTaskTaken = false

        /// Peer-close watcher during generation: accept() injects a callback that arms
        /// a 1-byte receive. A graceful client close changes no
        /// state; it surfaces only as EOF on the receive side. Outbound send errors
        /// cover streaming, but a non-streaming path sends zero bytes for the whole
        /// generation, so a closed client would let inference spin to natural
        /// completion. EOF or error on the watcher → terminate → cancelGeneration.
        private var _peerCloseWatcherArmed = false
        var onPeerClosed: (@Sendable () -> Void)?

        /// Time the last real outbound data (headers / chunk / event) was sent.
        /// SSE heartbeat uses it to decide whether the stream is in a silent window.
        private let outboundActivity = Locked(Date())

        init(
            connection: any WireConnection,
            transportSecurity: TransportSecurity = .plainHTTP
        ) {
            self.connection = connection
            self.key = ObjectIdentifier(connection)
            self.isLoopbackPeer = connection.isLoopbackPeer
            self.transportSecurity = transportSecurity
            // Short 8-hex ID: cancellation-map key / X-Request-Id / trace display.
            // Local single-user scale: collisions negligible; traces skip UUIDs.
            self.requestId =
                "req-\(UUID().uuidString.prefix(8).lowercased())"
            self.sendQueue = DispatchQueue(
                label: "com.vericarry.httpserver.send.\(UUID().uuidString)",
                qos: .userInitiated
            )
        }

        var closed: Bool {
            stateLock.withLock {
                _closed
            }
        }

        var agentId: String? {
            stateLock.withLock {
                _agentId
            }
        }

        var sessionId: String? {
            stateLock.withLock {
                _sessionId
            }
        }

        var logicalBranchId: String? {
            stateLock.withLock {
                _logicalBranchId
            }
        }

        var clientRequestId: String? {
            stateLock.withLock {
                _clientRequestId
            }
        }

        func setIdentity(
            agentId: String?,
            sessionId: String?,
            logicalBranchId: String? = nil,
            clientRequestId: String? = nil
        ) {
            stateLock.withLock {
                _agentId = agentId
                _sessionId = sessionId
                _logicalBranchId = logicalBranchId
                _clientRequestId = clientRequestId
            }
        }

        @discardableResult
        func markGenerationStarted() -> Bool {
            // started stays false once closed; callers abort on it;
            // armWatcher is independent: repeated start (tolerant path) arms one watcher.
            let outcome: (started: Bool, armWatcher: Bool) =
                stateLock.withLock {
                    guard !_closed else {
                        return (false, false)
                    }

                    _generationStarted = true

                    if _peerCloseWatcherArmed {
                        return (true, false)
                    }

                    _peerCloseWatcherArmed = true
                    return (true, true)
                }

            // receive registration must not hold stateLock: callbacks may re-enter.
            if outcome.armWatcher {
                armPeerCloseWatch()
            }

            return outcome.started
        }

        /// A queued request must still observe peer disconnect. Generation has not
        /// started (`_generationStarted=false`), so a disconnect cancels the request and
        /// dequeues it rather than detach, letting an unconsumed turn hold the engine.
        func armPeerCloseWatchWhileWait() {
            let armed: Bool = stateLock.withLock {
                guard !_closed, !_peerCloseWatcherArmed else {
                    return false
                }

                _peerCloseWatcherArmed = true
                return true
            }

            if armed {
                armPeerCloseWatch()
            }
        }

        func markGenerationFinished() {
            stateLock.withLock {
                _generationStarted = false
                _peerCloseWatcherArmed = false
            }
        }

        /// Holds a 1-byte receive until this connection's generation ends. Non-empty
        /// inbound data (early client pipelining) is not a disconnect; only EOF or
        /// error fires the callback. Self-cancel ECANCELED is filtered by active.
        private func armPeerCloseWatch() {
            connection.receive(
                minimum: 1,
                maximum: 1
            ) { [weak self] data, isComplete, error in

                guard let self else {
                    return
                }

                let clientGone =
                    error != nil
                    || (isComplete && (data?.isEmpty ?? true))

                let active: Bool = stateLock.withLock {
                    // Listener liveness decides. Before generation starts, queued EOF
                    // must cancel the request and dequeue; cleanup clears the flag.
                    guard
                        !self._closed,
                        self._peerCloseWatcherArmed
                    else {
                        return false
                    }

                    if clientGone {
                        self._peerCloseWatcherArmed = false
                    }

                    return true
                }

                guard active else {
                    return
                }

                if clientGone {
                    onPeerClosed?()
                } else {
                    armPeerCloseWatch()
                }
            }
        }

        func registerLifecycle() async {
            await RuntimeLifecycleCoordinator.shared.register(
                requestID: requestId,
                agentID: agentId,
                sessionID: sessionId
            )
        }

        func transitionToQueued() async throws {
            try await RuntimeLifecycleCoordinator.shared.transition(requestID: requestId, to: .queued)
        }

        /// Unified termination: defer cannot await, so a Task feeds the idempotent
        /// coordinator. Failures must classify a reason; else connection state.
        func finishLifecycle(success: Bool, failureReason: String? = nil) {
            Task {
                let reason = success
                    ? "completed"
                    : (failureReason ?? cancellationFailureReason())
                await RuntimeLifecycleCoordinator.shared.finish(
                    requestID: requestId,
                    success: success,
                    reason: reason
                )
            }
        }

        /// Failure classification precedence: runtime shutdown > client disconnect
        /// (detached is separate) > closed without detach > engine-internal cancel.
        func cancellationFailureReason() -> String {
            stateLock.withLock {
                if _cancelledByRuntime { return "cancelled_by_runtime" }
                if _detachedByClient { return "detached_by_client" }
                if _closed { return "cancelled_by_client" }
                return "cancelled_internally"
            }
        }

        var detachedByClient: Bool {
            stateLock.withLock {
                _detachedByClient
            }
        }

        /// Atomically claim the completed-generation finalization window. This
        /// admits an otherwise-valid detached completion, but refuses ordinary
        /// cancellation, Runtime shutdown, and a turn an orphan-yield pass has
        /// already taken. Once claimed, a later client close cannot cancel the
        /// already-completed generation while ES/IS is written. The detached
        /// task handle is retained for Runtime shutdown, which remains the one
        /// authority allowed to override the claim.
        func claimTurnSettle() -> Bool {
            stateLock.withLock {
                guard _generationStarted,
                      !_cancellationSignalled,
                      !_cancelledByRuntime,
                      !_settlementClaimed,
                      !_detachedTaskTaken,
                      (!_closed || _detachedByClient) else {
                    return false
                }
                _settlementClaimed = true
                return true
            }
        }

        /// Why `claimTurnSettle` would refuse, in the same lock.
        /// A silent `return` on that guard is indistinguishable from a turn
        /// that never generated: both end as `state=failed committed=0` with no
        /// settle trace.
        func settlementClaimRefusal() -> String {
            stateLock.withLock {
                if _cancelledByRuntime { return "cancelled_by_runtime" }
                if _cancellationSignalled { return "cancellation_signalled" }
                if _settlementClaimed { return "already_claimed" }
                if _detachedTaskTaken { return "detached_task_taken" }
                if !_generationStarted { return "generation_not_started" }
                if _closed { return "closed_without_detach" }
                return "claimed"
            }
        }

        /// Whether another request is in the generation window, including queued for
        /// the engine. Orphan yield reads this alone: its answer has no consumer.
        var generationStarted: Bool {
            stateLock.withLock {
                _generationStarted && !_closed
            }
        }

        /// Takes the detach-retained request task once; later calls return nil.
        func takeDetachedRequestTask() -> Task<Void, Never>? {
            stateLock.withLock {
                guard _detachedByClient, !_settlementClaimed,
                      let task = _detachedRequestTask else {
                    return nil
                }

                _detachedRequestTask = nil
                _detachedTaskTaken = true
                return task
            }
        }

        /// Marks runtime shutdown or config reload: Runtime, not the client, cancels.
        func markCancelledByRuntime() {
            stateLock.withLock {
                _cancelledByRuntime = true
            }
        }

        @discardableResult
        func setRequestTask(_ task: Task<Void, Never>) -> Bool {
            stateLock.withLock {
                guard !_closed else {
                    return false
                }

                _requestTask = task
                return true
            }
        }

        /// A client disconnect may let the current generation finish (detached).
        /// `detach` holds only if generation started, no cancel claims it, connection
        /// is open, and the caller takes an orphan slot. Slot admission is checked in
        /// one lock so two disconnects cannot both see an open slot and leave orphans.
        func closeAndTakeRequestTask(
            cancelGeneration: Bool,
            detach: Bool = false,
            claimDetachSlot: () -> Bool = { false }
        ) -> (
            shouldCancelGeneration: Bool,
            requestTask: Task<Void, Never>?,
            detached: Bool
        ) {
            stateLock.withLock {
                let detachable =
                    detach &&
                    _generationStarted &&
                    !_cancellationSignalled &&
                    !_settlementClaimed &&
                    !_closed
                let detached = detachable && claimDetachSlot()

                let shouldCancel =
                    cancelGeneration &&
                    _generationStarted &&
                    !_cancellationSignalled &&
                    !_closed &&
                    !detached &&
                    (!_settlementClaimed || _cancelledByRuntime)

                if shouldCancel {
                    _cancellationSignalled = true
                }

                if detached {
                    _detachedByClient = true
                    _detachedRequestTask = _requestTask
                }

                _closed = true
                _peerCloseWatcherArmed = false

                // A claimed finalization has already crossed the generation
                // boundary: an ordinary late close must not cancel the ES/IS
                // writes. Runtime shutdown is the one authority that overrides
                // the claim, and a detached request has no `_requestTask` left,
                // so it must receive the retained detached handle instead.
                let task: Task<Void, Never>?
                if _cancelledByRuntime {
                    task = _requestTask ?? _detachedRequestTask
                } else if _settlementClaimed {
                    task = nil
                } else {
                    task = _requestTask
                }
                _requestTask = nil
                if _cancelledByRuntime {
                    _detachedRequestTask = nil
                }

                return (
                    shouldCancel,
                    task,
                    detached
                )
            }
        }

        @discardableResult
        func markClosed() -> Bool {
            stateLock.withLock {
                let wasOpen = !_closed

                _closed = true
                _peerCloseWatcherArmed = false
                _requestTask = nil

                return wasOpen
            }
        }

        func canSend() -> Bool {
            stateLock.withLock {
                !_closed
            }
        }

        func touchOutboundActivity() {
            outboundActivity.set(Date())
        }

        var secondsSinceOutboundActivity: TimeInterval {
            Date().timeIntervalSince(outboundActivity.value)
        }
    }
}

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
