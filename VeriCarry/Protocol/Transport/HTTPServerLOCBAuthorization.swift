import Foundation
import LOCALBCore
import VeriCarryRuntimeContract

/// LOCALB route permissions and request authorization (B3). Split verbatim
/// from HTTPServer.swift; the policy table and proof verification stay the
/// single authority for protected routes: challenge issuance, request
/// authorization and dispatch all ask these functions, and no other file
/// re-implements the permission mapping.
extension HTTPServer {
    // MARK: - LOCALB Route Permissions & Request Authorization (B3)

    /// Browser-origin requests are outside the native Agent API contract.
    /// Reject them before identity resolution or route dispatch: loopback
    /// connectivity alone must not turn a website into an Owner/IS client.
    nonisolated static func hasBrowserOriginHeader(_ headers: [String: String]) -> Bool {
        headers.keys.contains {
            $0.caseInsensitiveCompare("origin") == .orderedSame
        }
    }

    /// The single trusted route decision. The three states are strictly
    /// distinct — there is no nil case, so an explicitly denied route can
    /// never be mistaken for an open one, and an unknown route can never
    /// degrade to "no authorization required".
    enum LOCALBRoutePolicy: Equatable, Sendable {
        /// No proof required: OPTIONS preflight, health probes, and the
        /// challenge endpoint itself.
        case open
        /// Requires a verified V2 proof carrying exactly this permission.
        case protected(permission: LOCALBPermission)
        /// Explicitly refused under the LOCALB regime, with a machine-
        /// readable reason. Distinct from `open` at every enforcement
        /// point: challenge issuance, request authorization, and dispatch.
        case denied(reason: String)
    }

    /// The plaintext loopback compatibility surface serves protected routes
    /// WITHOUT the proof ceremony only for this explicit allowlist.
    /// P-BRANCH-CONTROL is deliberately absent: branch operations always run
    /// the full challenge → proof → consume ceremony, on loopback too. The
    /// compatibility surface is never a shortcut, and permissions added later
    /// do not silently join it.
    nonisolated static let localbPlaintextLoopbackPermissions: Set<LOCALBPermission> = [
        .inference, .informationRead, .srsWrite
    ]

    /// The TLS counterpart of the loopback allowlist: a registered Client
    /// Bearer, already resolved to its stable `client_id` by the ingress
    /// (`resolveHTTPClientIdentity`), is the authority for the IS contract
    /// routes. Every handler scopes what it reads and writes to that
    /// namespace, and owner-only routes are refused before this gate.
    /// P-BRANCH-CONTROL is deliberately absent (branch control keeps the
    /// full LOCALB proof ceremony), and the owner identity on the TLS
    /// listener — a loopback peer with no credential — is not a Client and
    /// still has to prove.
    nonisolated static let clientBearerPermissions: Set<LOCALBPermission> = [
        .inference, .informationRead, .srsWrite
    ]

    /// True when the request was authorized by a registered Client Bearer
    /// on the TLS listener. The caller must pass the identity resolved at
    /// ingress: `nil` (identity not resolved) and the owner namespace never
    /// qualify, so this can only ever stand in for a non-owner Client.
    nonisolated static func clientBearerSatisfies(
        permission: LOCALBPermission,
        isTLS: Bool,
        clientIdentityID: String?
    ) -> Bool {
        guard isTLS,
              let clientIdentityID,
              clientIdentityID != ESISDatabase.ownerNamespace
        else { return false }
        return clientBearerPermissions.contains(permission)
    }

    /// The single trusted route→policy table. Challenge issuance and
    /// request authorization MUST both derive their decision through this
    /// function; a permission is never taken from a client header, query
    /// parameter, or JSON field.
    nonisolated static func localbRoutePolicy(
        forMethod method: String,
        routePath: String
    ) -> LOCALBRoutePolicy {
        switch (method, routePath) {
        case ("OPTIONS", _),
             ("POST", "/v1/vericarry/clients"),
             ("POST", "/v1/vericarry/clients/revoke"),
             ("GET", "/health"),
             ("HEAD", "/health"),
             ("POST", "/localb/auth/challenge"):
            return .open
        case ("GET", "/v1/vericarry/env"),
             ("GET", "/v1/vericarry/brief"),
             ("GET", "/v1/vericarry/notes"),
             ("GET", "/v1/vericarry/roots"),
             ("GET", "/v1/vericarry/is/status"),
             ("GET", "/v1/models"), ("GET", "/models"),
             ("GET", "/v1/vericarry/is/settlement"),
             ("GET", "/v1/vericarry/is/dependency"),
             ("GET", "/v1/vericarry/is/file"),
             ("GET", "/v1/vericarry/is/object"):
            return .protected(permission: .informationRead)
        case ("GET", "/v1/vericarry/search"),
             ("POST", "/v1/vericarry/search"),
             ("PUT", "/v1/vericarry/roots"),
             ("POST", "/v1/vericarry/roots"),
             ("POST", "/v1/vericarry/is/reconcile"),
             ("POST", "/v1/vericarry/is/declare-reuse"),
             // The HTTP doors onto the same settlement tools an MCP client gets:
             // a plain-HTTP agent asks and reports without a tool registry.
             ("POST", "/v1/vericarry/es/settle"),
             ("POST", "/v1/vericarry/es/consume"),
             // Product hooks write IS as MCP does: notes and turns are SRS writes.
             ("POST", "/v1/vericarry/notes"),
             ("POST", "/v1/vericarry/chats/rounds"),
             ("POST", "/mcp"), ("GET", "/mcp"):
            return .protected(permission: .srsWrite)
        case ("POST", "/v1/chat/completions"),
             ("POST", "/chat/completions"),
             ("POST", "/v1/completions"),
             ("POST", "/completions"),
             // Model selection is inference but tears down others' execution state,
             // so it skips open: plaintext loopback passes (P-INFERENCE), TLS must prove.
             ("POST", "/v1/vericarry/models/load"),
             ("POST", "/v1/responses"),
             ("POST", "/v1/messages"):
            return .protected(permission: .inference)
        case ("POST", "/v1/branches/fork"),
             ("POST", "/v1/branches/delete"),
             ("POST", "/v1/branches/list"):
            // Branch operations carry their own least-privilege permission.
            // With a dedicated permission the routes are protected: never
            // open, never part of P-INFERENCE, and unauthorized clients are
            // refused at challenge issuance and at dispatch by the same
            // registry validation as every other protected route.
            return .protected(permission: .branchControl)
        default:
            if method == "GET", routePath.hasPrefix("/v1/models/") {
                return .protected(permission: .informationRead)
            }
            // MCP OAuth discovery probes (RFC 9728 / RFC 8414).
            // These paths do not exist and must answer 404; answering 403
            // LOCALB_ROUTE_UNKNOWN makes the client read an auth failure and
            // drive the authorization/retry loop. Pass them to the route switch,
            // which answers 404 truthfully.
            if method == "GET", routePath.contains("/.well-known/") {
                return .open
            }
            // Fail-closed default: anything not explicitly open or
            // protected is denied. The route switch can still answer 404,
            // but only after this explicit denial has been considered.
            return .denied(reason: "LOCALB_ROUTE_UNKNOWN")
        }
    }

    /// HTTP routes that enter the shared API/MCP Client identity boundary.
    /// Credential administration is loopback-only; health and LOCALB pairing challenge remain open.
    nonisolated static func requiresClientIdentity(method: String, routePath: String) -> Bool {
        guard method != "OPTIONS",
              routePath != "/health",
              routePath != "/localb/auth/challenge",
              routePath != "/v1/vericarry/clients",
              routePath != "/v1/vericarry/clients/revoke"
        else { return false }
        if routePath == "/mcp" { return true }
        if routePath.hasPrefix("/v1/") { return true }
        return ["/models", "/chat/completions", "/completions"].contains(routePath)
    }

    nonisolated static func isOwnerOnlyInfoRoute(
        method: String, path: String
    ) -> Bool {
        switch (method, path) {
        case ("GET", "/v1/vericarry/env"),
             ("GET", "/v1/vericarry/roots"),
             ("GET", "/v1/vericarry/is/status"),
             ("GET", "/v1/vericarry/is/dependency"),
             ("GET", "/v1/vericarry/is/file"),
             ("GET", "/v1/vericarry/is/object"),
             ("POST", "/v1/vericarry/is/reconcile"),
             ("PUT", "/v1/vericarry/roots"),
             ("POST", "/v1/vericarry/roots"),
             ("POST", "/v1/branches/fork"),
             ("POST", "/v1/branches/delete"),
             ("POST", "/v1/branches/list"):
            return true
        default:
            return false
        }
    }

    /// Identity-selection headers that the signed request contract does
    /// NOT cover (LOCALBHTTPRequestV1 signs method, authority, target,
    /// content type, content encoding, and body — never arbitrary
    /// headers). On protected routes a client may select execution
    /// identity ONLY through signed JSON fields such as `agent_id`,
    /// `session_id`, `branch_id`, or `thread_id`.
    nonisolated static func localbIdentityHeaders()
        -> Set<String> {
        [
            "x-vericarry-agent",
            "x-agent-id",
            "x-vericarry-session",
            "x-session-id",
            "session-id",
            "thread-id",
            "x-thread-id",
            "x-codex-thread-id",
            "x-logical-branch-id",
            "x-branch-id",
            // Carries a thread_id JSON payload used for thread selection.
            "x-codex-turn-metadata",
        ]
    }

    /// Returns the first identity-selection header whose value would
    /// actually select an identity (non-empty after trimming), if any.
    /// Whitespace-only values select nothing and are not violations.
    /// Callers must REJECT the request — never strip the header and let
    /// it fall through to a default identity, which would change the
    /// execution semantics while appearing to succeed.
    nonisolated static func localbIdentityViolation(
        in headers: [String: String]
    ) -> String? {
        for name in localbIdentityHeaders().sorted() {
            if let value = headers[name],
               !value.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty {
                return name
            }
        }
        return nil
    }

    /// Reviewed dispatch-header allowlist for LOCALB-authorized requests
    /// (local inference handlers): the downstream request is rebuilt ONLY
    /// from the verified signed object, so the header map contains at most
    /// the signed content semantics. Nothing from the pre-authorization
    /// header map survives.
    nonisolated static func localbDispatchHeaders(
        contentType: String,
        contentEncoding: String
    ) -> [String: String] {
        var headers: [String: String] = [:]
        if !contentType.isEmpty {
            headers["content-type"] = contentType
        }
        headers["content-encoding"] = contentEncoding
        return headers
    }

    nonisolated static func decodeLowerHex(_ value: String) -> [UInt8]? {
        let chars = Array(value.utf8)
        guard !chars.isEmpty, chars.count.isMultiple(of: 2) else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                return c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"):
                return c - UInt8(ascii: "a") + 10
            default:
                return nil
            }
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        for index in stride(from: 0, to: chars.count, by: 2) {
            guard let high = nibble(chars[index]),
                  let low = nibble(chars[index + 1])
            else {
                return nil
            }
            bytes.append((high << 4) | low)
        }
        return bytes
    }

    nonisolated static func encodeLowerHex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies a protected request and returns the dispatch request built
    /// ONLY from the verified `authorized.request`: routePath for routing,
    /// bodyRaw for the body, signed content-type for content semantics.
    /// After this returns, the pre-authorization HTTPRequest is never routed.
    func verifyLOCALBProtectedRequest(
        _ request: HTTPRequest,
        tablePermission: LOCALBPermission,
        context: ConnectionContext
    ) throws -> HTTPRequest {
        // B1 transport trust boundary: only the accepting listener's own TLS
        // configuration state qualifies. Client-supplied SPKI values are
        // never read.
        guard context.transportSecurity.eligibleForLOCALBPairingBinding else {
            throw HTTPServerError.localbTransportNotTrusted
        }

        guard let authorization = localbRequestAuthorization else {
            throw HTTPServerError.localbAuthorizationUnavailable
        }

        guard let clientKeyID = request.headers["x-vericarry-localb-client-key-id"],
              let challengeHex = request.headers["x-vericarry-localb-challenge"],
              let proofBase64 = request.headers["x-vericarry-localb-proof-v2"],
              let challenge = Self.decodeLowerHex(challengeHex),
              challenge.count == 32,
              let proof = Data(base64Encoded: proofBase64),
              proof.count == 64
        else {
            throw HTTPServerError.localbRequestRejected(
                reason: "LOCALB_CLIENT_PROOF_MISSING"
            )
        }

        // Unsigned identity-selection header boundary: identity on a
        // protected route may only come from the signed JSON body. A
        // request carrying one of these headers is rejected outright —
        // never silently stripped, because stripping would let it run
        // under a different (default) identity while appearing to
        // succeed.
        if let offendingHeader = Self.localbIdentityViolation(
            in: request.headers
        ) {
            throw HTTPServerError.localbRequestRejected(
                reason: "LOCALB_UNSIGNED_IDENTITY_HEADER_\(offendingHeader.uppercased())"
            )
        }

        // Build the signed representation from the SAME finalized parser
        // result that produced this request: exact method token, exact
        // origin-form target, authority from the single Host, raw body bytes.
        let signedRequest = try LOCALBHTTPRequestV1(
            method: request.method,
            authority: request.authority.lowercased(),
            requestTarget: request.requestTarget,
            contentType: request.headers["content-type"],
            contentEncoding: request.headers["content-encoding"] ?? "identity",
            bodyRaw: Array(request.body)
        )

        // Re-derive the route policy from the CANONICAL signed target and
        // require the same protected-table entry that governs this route —
        // the challenge was issued under exactly this mapping. Denied and
        // open policies both fail here: a denied route cannot be served
        // through the authorization path even with an otherwise valid
        // proof.
        guard case .protected(let canonicalPermission) = Self.localbRoutePolicy(
            forMethod: signedRequest.method,
            routePath: signedRequest.routePath
        ), canonicalPermission == tablePermission else {
            throw HTTPServerError.localbRequestRejected(
                reason: "LOCALB_INVALID_PROTECTED_REQUEST"
            )
        }

        let authorized: LOCALBAuthorizedRequest
        do {
            authorized = try authorization.coordinator.authorizeProtectedRequest(
                clientKeyID: clientKeyID,
                permission: canonicalPermission,
                request: signedRequest,
                challenge: challenge,
                proofSignatureRaw: Array(proof),
                checkpoint: try authorization.trustedCheckpoint()
            )
        } catch let status as LOCALBStatus {
            throw HTTPServerError.localbRequestRejected(reason: status.rawValue)
        }

        // Dispatch consumes ONLY the verified request object: method,
        // route path, query, authority and body come from
        // `authorized.request`, and headers are rebuilt through the
        // reviewed allowlist — the pre-authorization header map never
        // reaches the switch below.
        return HTTPRequest(
            method: authorized.request.method,
            path: authorized.request.routePath,
            requestTarget: authorized.request.requestTarget,
            authority: authorized.request.authority,
            headers: Self.localbDispatchHeaders(
                contentType: authorized.request.contentType,
                contentEncoding: authorized.request.contentEncoding
            ),
            body: Data(authorized.request.bodyRaw)
        )
    }
}
