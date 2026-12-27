import Foundation
#if canImport(Dispatch)
import Dispatch
#endif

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
    /// `isActive` is re-read inside the serial send block: a tick that already
    /// passed the silence check when the terminal frame was enqueued still
    /// must not put a heartbeat (or a comment) behind the terminal frame.
    func startSSEHeartbeat(
        for context: ConnectionContext,
        interval: TimeInterval? = nil,
        isActive: (@Sendable () -> Bool)? = nil,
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
                        context.canSend(),
                        isActive?() ?? true
                    else {
                        return
                    }

                    // Heartbeat does not touchOutboundActivity: it is not data, so it
                    // must not flatten the next interval's silence check. If makeEvent
                    // supplies a real in-protocol event, send the event instead — the
                    // frontend watchdog counts event silence; comment lines do not
                    // satisfy.
                    if let makeEvent, let event = makeEvent() {
                        context.connection.send(
                            event,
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
                    } else {
                        context.connection.send(
                            Data(": keepalive\n\n".utf8),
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
        guard
            !context.closed,
            let data =
                try? JSONSerialization.data(
                    withJSONObject: object
                )
        else {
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
