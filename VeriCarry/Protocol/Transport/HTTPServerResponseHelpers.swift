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
    // MARK: - Response Helpers

    func sendJSON(
        _ object: [String: Any],
        status: Int,
        on connection: any WireConnection,
        context: ConnectionContext,
        extraHeaders: [String: String] = [:]
    ) {

        let body: Data
        let responseStatus: Int
        if let encoded = try? JSONSerialization.data(withJSONObject: object) {
            body = encoded
            responseStatus = status
        } else {
            // A silently dropped response leaves the client waiting for its
            // timeout; answer with a constant 500 instead (it needs no encoder).
            RuntimeTraceLogger.shared.trace(
                "[RESPONSE_DROP] sendJSON encode failed status=\(status)")
            body = Data(
                "{\"error\":{\"message\":\"response encoding failed\",\"type\":\"server_error\"}}"
                    .utf8)
            responseStatus = 500
        }

        var headers =
            corsHeaders()

        for (name, value) in extraHeaders {
            headers[name] = value
        }

        headers["Content-Type"] =
            "application/json; charset=utf-8"

        headers["Content-Length"] =
            "\(body.count)"

        headers["X-Request-Id"] =
            context.requestId

        if let clientRequestId =
            context.clientRequestId {

            headers["X-Client-Request-Id"] =
                clientRequestId
        }

        _ = sendResponse(
            status: responseStatus,
            headers: headers,
            body: body,
            on: connection,
            context: context,
            close: true
        )
    }

    @discardableResult
    func sendResponse(
        status: Int,
        headers: [String: String],
        body: Data,
        on connection: any WireConnection,
        context: ConnectionContext,
        close: Bool
    ) -> Bool {

        guard !context.closed else {
            return false
        }

        // LOCALB B1: every response declares its transport protection level.
        // The value comes exclusively from the server-side listener state
        // captured at accept(); plaintext responses are explicitly marked
        // "unprotected-by-LOCALB".
        var headers = headers
        headers["X-VeriCarry-Protection"] =
            context.transportSecurity.protectionHeader

        let head = Self.serializeHead(
            status: status, reason: reasonPhrase(status),
            headers: headers, close: close)

        var packet =
            Data(head.utf8)

        packet.append(body)

        return enqueueSend(
            packet,
            context: context,
            close: close
        )
    }

    func sendRaw(
        _ data: Data,
        context: ConnectionContext,
        close: Bool
    ) {
        _ = enqueueSend(
            data,
            context: context,
            close: close
        )
    }

    @discardableResult
    private func enqueueSend(
        _ data: Data,
        context: ConnectionContext,
        close: Bool
    ) -> Bool {

        guard context.canSend() else {
            return false
        }

        context.touchOutboundActivity()

        context.sendQueue.async {
            [weak self, weak context] in

            guard
                let self,
                let context,
                context.canSend()
            else {
                return
            }

            context.connection.send(
                data,
                isComplete: close,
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

                        } else if close {

                            self.finish(context)

                            context.connection.cancel()
                        }
                    }
            )
        }

        return true
    }

    /// Builds an OpenAI-style error body: non-streaming keepalive mode always returns
    /// status 200, so errors must be carried in a body with the same shape.
    func errorBody(
        message: String,
        status: Int,
        errorKind: String? = nil,
        reasonCode: String? = nil
    ) -> [String: Any] {

        let errorType: String

        switch status {
        case 400, 404, 417:
            errorType =
                "invalid_request_error"

        case 413:
            errorType =
                "request_too_large"

        case 501:
            errorType =
                "not_implemented"

        case 503:
            errorType =
                "server_error"

        default:
            errorType =
                "server_error"
        }

        var error: [String: Any] = [
            "message": message,
            "type": errorType,
            "param": NSNull(),
            "code": NSNull()
        ]
        // Structured continuation contract v0.1: present ONLY when a kind is
        // supplied, so every legacy error body stays byte-for-byte unchanged.
        if let errorKind {
            error["error_kind"] = errorKind
            // A boxed Optional is not a JSON value on every Foundation the
            // portable host is built against (the Linux/Windows
            // JSONSerialization refuses it), and a failed encode makes sendJSON
            // return silently — the client would get no response at all.
            // Write the null explicitly; the wire bytes are unchanged.
            if let reasonCode {
                error["reason_code"] = reasonCode
            } else {
                error["reason_code"] = NSNull()
            }
        }
        return ["error": error]
    }

    /// Transport class only: never an address, never a credential. Enough to
    /// tell a loopback client apart from a TLS peer without putting anybody's
    /// IP into the trace.
    private static func peerClass(_ context: ConnectionContext) -> String {
        let transport = context.transportSecurity
        let kind = transport.isTLS
            ? "tls"
            : (transport.isExplicitPlaintextCompatibility ? "plaintext-compat" : "plain")
        return context.clientIdentityID == nil ? kind : kind + "+client"
    }

    func sendError(
        _ message: String,
        status: Int,
        on connection: any WireConnection,
        context: ConnectionContext,
        errorKind: String? = nil,
        reasonCode: String? = nil
    ) {
        // A rejected request is otherwise invisible server-side; one log line
        // makes each rejection diagnosable without relying on the client's
        // error string.
        if status >= 400 {
            RuntimeTraceLogger.shared.trace(
                "[REJECT] status=\(status) r=\(RuntimeTraceLogger.short(context.requestId))"
                    + " route=\(context.requestLine ?? "-")"
                    + " peer=\(Self.peerClass(context))"
                    + " reason=\(message)")
        }
        sendJSON(
            errorBody(
                message: message,
                status: status,
                errorKind: errorKind,
                reasonCode: reasonCode
            ),
            status: status,
            on: connection,
            context: context
        )
    }
}
