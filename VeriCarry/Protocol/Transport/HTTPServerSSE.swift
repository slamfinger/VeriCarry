import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

/// One streaming response's end-of-stream gate.
///
/// The heartbeat runs on its own task and sends through `context.sendQueue`;
/// the terminal frame is built on the handler task and, on the chat and
/// completions wires, sent directly. A bare "ended" flag read before a send is
/// not enough: a tick that already passed the check can still call
/// `connection.send` behind the terminal frame, and a heartbeat (or a comment)
/// behind `[DONE]` is a byte the client must never see.
///
/// Both sides therefore take this one lock: the heartbeat for "check + send",
/// the terminal frame for "close". A tick that wins the lock has already
/// enqueued its bytes when `end()` returns, so the terminal frame that follows
/// `end()` is behind it; every tick after it sends nothing.
nonisolated final class SSEStreamGate: @unchecked Sendable {
    private let lock = NSLock()
    private var ended = false

    /// Enqueue heartbeat bytes only while the stream has no terminal frame.
    /// Returns false, and enqueues nothing, once `end` has run.
    @discardableResult
    func enqueueHeartbeat(_ enqueue: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return false }
        enqueue()
        return true
    }

    /// Close the gate: no heartbeat may enqueue after this returns. A tick that
    /// was already inside `enqueueHeartbeat` finished enqueueing before this
    /// returns, so the caller's terminal frame cannot be preceded by a tick
    /// admitted after it.
    func end() {
        lock.lock()
        defer { lock.unlock() }
        ended = true
    }
}

extension HTTPServer {
    // MARK: - SSE Heartbeat

    /// Keepalive for the long-context silent window.
    ///
    /// A streaming response emits no bytes between headers/first event and first token
    /// (16k-token cold prefill can take 50s+), so the client stream watchdog kills
    /// the connection; the orphan inference also goes undetected since silence yields no
    /// send failure, holding the global generation gate while every retry queues.
    ///
    /// The heartbeat injects an SSE comment line (": ...", which the spec requires
    /// parsers to ignore) during silence, and surfaces a dead connection's send error at
    /// next heartbeat → terminate → cancel generation, release the gate. It is not
    /// injected while real data flows. Streaming only; cancel the returned Task.
    /// `interval` defaults to `tuning.sseHeartbeatSeconds` (5 s).
    /// `gate` is the stream's `SSEStreamGate`: a tick that already passed the
    /// silence check when the terminal frame is enqueued still must not put a
    /// heartbeat (or a comment) behind the terminal frame.
    func startSSEHeartbeat(
        for context: ConnectionContext,
        interval: TimeInterval? = nil,
        gate: SSEStreamGate,
        makeEvent: (@Sendable () -> Data?)? = nil
    ) -> Task<Void, Never> {
        let interval = interval ?? RuntimeConfig.tuning.sseHeartbeatSeconds

        let quietThreshold = interval * 0.9

        return Task { [weak self, weak context] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))

                guard !Task.isCancelled else { return }

                guard
                    let self,
                    let context,
                    !context.closed
                else {
                    return
                }

                guard
                    context.secondsSinceOutboundActivity
                        >= quietThreshold
                else {
                    continue
                }

                context.sendQueue.async {
                    [weak self, weak context] in

                    guard
                        let self,
                        let context,
                        context.canSend()
                    else {
                        return
                    }

                    // Check and send share the gate's critical section: the
                    // terminal frame closes the same gate, so bytes can never
                    // be enqueued after it — and a closed gate does not even
                    // build the event (the Responses event takes a sequence
                    // number at build time).
                    gate.enqueueHeartbeat {
                        // Heartbeat does not touchOutboundActivity: it is not
                        // data, so it must not flatten the next interval's
                        // silence check. If makeEvent supplies a real
                        // in-protocol event, send the event instead — the
                        // frontend watchdog counts event silence; comment
                        // lines do not satisfy.
                        let payload =
                            makeEvent?() ?? Data(": keepalive\n\n".utf8)

                        context.connection.send(
                            payload,
                            isComplete: false,
                            completion: {
                                [weak self, weak context] error in

                                guard
                                    let self,
                                    let context
                                else {
                                    return
                                }

                                if error != nil {
                                    self.terminateForClientGone(
                                        context
                                    )
                                }
                            }
                        )
                    }
                }
            }
        }
    }

    // MARK: - Direct SSE Transport

    func sendStreamingHeaders(
        status: Int,
        headers: [String: String],
        context: ConnectionContext
    ) -> Bool {
        guard !context.closed else {
            return false
        }

        context.touchOutboundActivity()

        let head = Self.serializeHead(
            status: status, reason: reasonPhrase(status),
            headers: headers, close: false)

        context.connection.send(
            Data(head.utf8),
            isComplete: false,
            completion: { [weak self, weak context] error in
                guard let self, let context, let error else { return }
                self.terminateForClientGone(context)
                _ = error
            }
        )

        return true
    }

    /// One place builds a response head: status line, headers, optional
    /// Connection: close, blank line.
    nonisolated static func serializeHead(
        status: Int, reason: String, headers: [String: String], close: Bool
    ) -> String {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        // Sorted keys: a Swift Dictionary's iteration order is seeded per
        // process, so the same response used to serialize to different bytes
        // from run to run and two readings of one head could not be compared.
        for key in headers.keys.sorted() {
            guard let value = headers[key] else { continue }
            head += "\(key): \(value)\r\n"
        }
        if close {
            head += "Connection: close\r\n"
        }
        head += "\r\n"
        return head
    }

    @discardableResult
    nonisolated func sendImmediateSSEChunk(
        _ object: [String: Any],
        context: ConnectionContext
    ) -> Bool {
        guard !context.closed else { return false }
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: object)
        } catch {
            RuntimeTraceLogger.shared.trace(
                "[SSE_ENCODE_FAILED] request_id=\(context.requestId) \(error)")
            return false
        }

        context.touchOutboundActivity()

        var payload =
            Data("data: ".utf8)

        payload.append(data)
        payload.append(contentsOf: "\n\n".utf8)

        context.connection.send(
            payload,
            isComplete: false,
            completion: { [weak self, weak context] error in
                guard let self, let context else { return }
                if error != nil {
                    self.terminateForClientGone(context)
                }
            }
        )

        return true
    }

    func sendImmediateSSERaw(
        _ data: Data,
        context: ConnectionContext,
        close: Bool
    ) {
        guard !context.closed else {
            return
        }

        context.touchOutboundActivity()

        context.connection.send(
            data,
            isComplete: close,
            completion: { [weak self, weak context] error in
                guard let self, let context else { return }

                if error != nil {
                    self.terminateForClientGone(context)
                } else if close {
                    self.finish(context)
                    context.connection.cancel()
                }
            }
        )
    }
}
