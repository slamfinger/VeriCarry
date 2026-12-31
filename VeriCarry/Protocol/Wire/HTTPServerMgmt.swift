import Foundation
import LOCALBCore
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// HTTP router and LOCALB permission gate. Domain handlers live in the
/// HTTPServerManagement*Routes files; this file keeps the single gate and the
/// central route switch so no route can bypass it.
extension HTTPServer {
    // MARK: - Central LOCALB gate + route switch

    private func handleLOCALBChallengeRequest(
        _ request: HTTPRequest,
        context: ConnectionContext
    ) async throws {
        guard context.transportSecurity.eligibleForLOCALBPairingBinding else {
            throw HTTPServerError.localbTransportNotTrusted
        }
        guard let authorization = localbRequestAuthorization else {
            throw HTTPServerError.localbAuthorizationUnavailable
        }
        guard let clientKeyID = request.headers["x-vericarry-localb-client-key-id"]
        else {
            throw HTTPServerError.badRequest("Missing LOCALB client key id")
        }
        guard let body = try? JSONSerialization.jsonObject(with: request.body)
            as? [String: Any],
            let method = body["method"] as? String,
            let target = body["requestTarget"] as? String
        else {
            throw HTTPServerError.badRequest("Malformed challenge request body")
        }
        guard HTTPRequestHeadParser.isCanonicalMethodToken(method),
              target.hasPrefix("/"),
              !target.contains("#"),
              target.utf8.count <= HTTPRequestHeadParser.maxTargetBytes
        else {
            throw HTTPServerError.badRequest("Non-canonical challenge request")
        }
        let routePath = String(
            target.split(
                separator: "?",
                maxSplits: 1,
                omittingEmptySubsequences: false
            ).first ?? ""
        )
        let routePolicy = Self.localbRoutePolicy(
            forMethod: method,
            routePath: routePath
        )
        guard case .protected(let permission) = routePolicy else {
            // Open routes are not protected (no challenge to issue);
            // denied routes — including branch operations — are refused
            // with an explicit denial, never a fallback to open access.
            if case .denied(let reason) = routePolicy {
                throw HTTPServerError.localbRouteDenied(reason: reason)
            }
            throw HTTPServerError.badRequest(
                "No protected route for the given method and target"
            )
        }
        let challenge: [UInt8]
        do {
            // Issuance performs the same registry validation as
            // authorization (unknown/revoked/under-privileged clients are
            // refused before consuming ledger capacity) plus per-client
            // pending and rate limits.
            challenge = try authorization.coordinator.issueRequestChallenge(
                clientKeyID: clientKeyID,
                permission: permission,
                checkpoint: try authorization.trustedCheckpoint()
            )
        } catch let status as LOCALBStatus {
            throw HTTPServerError.badRequest(status.rawValue)
        }
        sendJSON(
            [
                "challenge": Self.encodeLowerHex(challenge),
                "permission": permission.rawValue
            ],
            status: 200,
            on: context.connection,
            context: context
        )
    }

    func route(
        _ request: HTTPRequest,
        context: ConnectionContext
    ) async throws {
        // Activity stamp: the daily incremental refine judges "any activity" by it (see ISRefineDaily).
        if request.path.hasPrefix("/v1/"), request.path != "/v1/models" {
            ActivityClock.shared.note()
        }
        // LOCALB B3 gate: protected routes are dispatched ONLY after proof
        // verification, and only the verified request object (routePath for
        // routing, bodyRaw for the body, allowlisted headers) reaches the
        // switch below. Denied routes are refused here — before any handler
        // and regardless of proof material — and open routes are exactly
        // the enumerated set in localbRoutePolicy, so no route can bypass
        // this gate by being absent from the table.
        // CORS preflight is itself an explicitly open OPTIONS route in the
        // LOCALB policy table. Browsers must send Origin on that request, so
        // do not apply the ordinary cross-origin API rejection to preflight.
        // The actual follow-up request still passes this guard and the full
        // route-specific LOCALB proof gate below.
        guard request.method == "OPTIONS" || !Self.hasBrowserOriginHeader(request.headers) else {
            throw HTTPServerError.localbRouteDenied(
                reason: "SIMGIO_CROSS_ORIGIN_REQUEST_DENIED")
        }
        var request = request
        // Bind the route once, here, so any downstream rejection can name it.
        context.bindRequestLine("\(request.method) \(request.path)")
        // Establish the shared API/MCP Client identity before LOCALB rebuilds
        // the signed request from its allowlisted headers. LOCALB remains a
        // separate request-permission check and never selects client_id.
        if Self.requiresClientIdentity(method: request.method, routePath: request.path) {
            let clientID = try Self.resolveHTTPClientIdentity(
                authorizationHeader: request.headers["authorization"],
                isLoopbackPeer: context.isLoopbackPeer,
                isTLS: context.transportSecurity.isTLS,
                databaseURL: ManagedPaths.databaseURL)
            context.bindClientIdentity(clientID)
        }
        if context.clientIdentityID != nil,
           context.clientIdentityID != ESISDatabase.ownerNamespace,
           Self.isOwnerOnlyInfoRoute(method: request.method, path: request.path) {
            throw HTTPServerError.localbRouteDenied(
                reason: "SIMGIO_ROUTE_REQUIRES_OWNER_IDENTITY")
        }
        // The PLAINTEXT loopback listener is the product's local developer/tool
        // surface — protected routes are served on it without the LOCALB proof
        // ceremony (responses carry "unprotected-by-LOCALB"). The TLS listener
        // keeps the full proof gate unchanged.
        // The exemption is an explicit allowlist
        // (localbPlaintextLoopbackPermissions). Permissions off the allowlist —
        // P-BRANCH-CONTROL first — fall through to the full proof ceremony even
        // on plaintext loopback.
        let plaintextLoopback =
            !context.transportSecurity.isTLS
        switch Self.localbRoutePolicy(
            forMethod: request.method,
            routePath: request.path
        ) {
        case .open:
            break
        case .protected(let permission):
            if plaintextLoopback,
               Self.localbPlaintextLoopbackPermissions.contains(permission) {
                break
            }
            request = try verifyLOCALBProtectedRequest(
                request,
                tablePermission: permission,
                context: context
            )
        case .denied(let reason):
            throw HTTPServerError.localbRouteDenied(reason: reason)
        }

        switch (request.method, request.path) {

        case ("OPTIONS", _):
            _ = sendResponse(
                status: 204,
                headers: corsHeaders(
                    extra: [
                        "Content-Length": "0"
                    ]
                ),
                body: Data(),
                on: context.connection,
                context: context,
                close: true
            )

        case ("POST", "/localb/auth/challenge"):
            try await handleLOCALBChallengeRequest(
                request,
                context: context
            )


        case ("POST", "/v1/vericarry/clients"):
            try handleClientCredentialIssue(context: context)

        case ("POST", "/v1/vericarry/clients/revoke"):
            try handleClientCredRevocation(request, context: context)

        case ("GET", "/v1/vericarry/search"),
             ("POST", "/v1/vericarry/search"):
            try await handleVericarrySearchRequest(request, context: context)

        case ("GET", "/v1/vericarry/brief"):
            try await handleVericarryBriefRequest(request, context: context)

        case ("POST", "/v1/vericarry/notes"):
            try await handleVericarryNotesRequest(request, context: context)

        case ("GET", "/v1/vericarry/notes"):
            try await handleVericarryNotesRead(request, context: context)

        case ("POST", "/v1/vericarry/chats/rounds"):
            try await handleVericarryChatRound(request, context: context)

        case ("POST", "/v1/vericarry/es/settle"):
            try await handleVericarryToolBridge(
                request, context: context,
                tool: "vericarry_es_settle", errorCode: "SETTLE_FAILED")

        case ("POST", "/v1/vericarry/es/consume"):
            try await handleVericarryToolBridge(
                request, context: context,
                tool: "vericarry_es_consume", errorCode: "CONSUME_FAILED")

        case ("GET", "/v1/vericarry/env"):
            try await handleVericarryEnvRequest(request, context: context)

        case ("GET", "/v1/vericarry/roots"):
            try await handleVericarryRootsRequest(request, context: context)

        case ("GET", "/v1/vericarry/is/status"):
            try await handleCarrierStatusRequest(request, context: context)

        case ("GET", "/v1/vericarry/is/settlement"):
            try await handleVericarrySettle(request, context: context)

        case ("GET", "/v1/vericarry/is/dependency"):
            try await handleVericarryDependency(request, context: context)

        case ("GET", "/v1/vericarry/is/file"):
            try await handleVericarryFileRequest(request, context: context)

        case ("GET", "/v1/vericarry/is/object"):
            try await handleVericarryObjectRequest(request, context: context)

        case ("POST", "/v1/vericarry/is/reconcile"):
            try await handleVericarryReconcile(request, context: context)

        case ("POST", "/v1/vericarry/is/declare-reuse"):
            try await handleDeclareReuseRequest(request, context: context)

        case ("POST", "/v1/vericarry/models/load"):
            handleLocalModelLoadRequest(request, context: context)

        // The MCP door is closed (owner 2026-12-12): every agent, codex included,
        // reads the IS contract over HTTP. Answer 410 rather than 404 so a client
        // with a stale MCP entry gets one truthful, non-retryable answer that names
        // the routes that replaced it; an auth failure or 5xx would be retried.
        case ("POST", "/mcp"), ("GET", "/mcp"):
            sendJSON(
                [
                    "error": "mcp_retired",
                    "message":
                        "The MCP door is closed. Agents use the IS contract over HTTP: "
                        + "POST /v1/vericarry/search, GET /v1/vericarry/is/object, "
                        + "POST /v1/vericarry/es/consume, POST /v1/vericarry/es/settle, "
                        + "POST /v1/vericarry/chats/rounds.",
                ],
                status: 410,
                on: context.connection,
                context: context
            )

        case ("PUT", "/v1/vericarry/roots"), ("POST", "/v1/vericarry/roots"):
            try await handleVericarryRootsPut(request, context: context)

        case ("GET", "/health"):
            let ok =
                await checkHealthHandler()

            sendJSON(
                [
                    "status": ok ? "ok" : "unavailable",
                    "model": reportedModelID()
                ],
                status: ok ? 200 : 503,
                on: context.connection,
                context: context
            )

        case ("HEAD", "/health"):
            let ok =
                await checkHealthHandler()

            let response: [String: Any] = [
                "status": ok ? "ok" : "unavailable",
                "model": reportedModelID()
            ]

            let body =
                (try? JSONSerialization.data(
                    withJSONObject: response
                )) ?? Data()

            _ = sendResponse(
                status: ok ? 200 : 503,
                headers: corsHeaders(
                    extra: [
                        "Content-Type":
                            "application/json; charset=utf-8",
                        "Content-Length":
                            "\(body.count)"
                    ]
                ),
                body: Data(),
                on: context.connection,
                context: context,
                close: true
            )

        case ("GET", "/v1/models"),
             ("GET", "/models"):
            await handleModelsListRoute(context: context)

        case ("GET", let path) where path.hasPrefix("/v1/models/"):
            handleModelItemRoute(path: path, context: context)

        case ("POST", "/v1/branches/fork"):
            try await handleBranchForkRoute(request, context: context)

        case ("POST", "/v1/branches/delete"):
            try await handleBranchDeleteRoute(request, context: context)

        case ("POST", "/v1/branches/list"):
            try await handleBranchListRoute(request, context: context)

        case ("POST", "/v1/chat/completions"),
             ("POST", "/chat/completions"):

            // No route-level `carryingContract` here: chat wire has no system
            // slot to pre-fill, and `prepareInfoTurn` attaches the contract /
            // refinement protocol to the leading block for every wire (the
            // route-level slot is only for responses instructions and
            // anthropic system).
            let json =
                try decodeJSONObject(
                    request.body
                )

            let diagnosticIdentity = MessageSignatureDiagnostics.enabled
                ? resolveExecutionIdentity(from: json, headers: request.headers)
                : nil
            let handleChat: () async -> Void = {
                if (json["stream"] as? Bool) == true {
                    await self.handleStreaming(
                        json,
                        headers: request.headers,
                        context: context,
                        resolvedIdentity: diagnosticIdentity)
                } else {
                    await self.handleNonStreaming(
                        json,
                        headers: request.headers,
                        context: context,
                        resolvedIdentity: diagnosticIdentity)
                }
            }
            if let diagnosticIdentity {
                await MessageSignatureDiagnostics.scoped(
                    requestID: context.requestId,
                    sessionID: diagnosticIdentity.sessionId,
                    operation: {
                        MessageSignatureDiagnostics.record(
                            stage: "B0",
                            requestID: context.requestId,
                            sessionID: diagnosticIdentity.sessionId,
                            messages: (json["messages"] as? [Any] ?? []).map(JSONValue.any),
                            tools: (json["tools"] as? [Any])?.map(JSONValue.any),
                            fields: [
                                "endpoint": "chat.completions",
                                "stream": (json["stream"] as? Bool) == true,
                                "client_request_fingerprint": resolveClientRequestId(
                                    from: json, headers: request.headers
                                ).map(MessageSignatureDiagnostics.fingerprint) ?? NSNull(),
                            ])
                        await handleChat()
                    })
            } else {
                await handleChat()
            }

        case ("POST", "/v1/completions"),
             ("POST", "/completions"):

            let json =
                try decodeJSONObject(
                    request.body
                )

            if (json["stream"] as? Bool) == true {
                await handleCompletionsStream(
                    json,
                    headers: request.headers,
                    context: context
                )
            } else {
                await handleTextCompsNonStreaming(
                    json,
                    headers: request.headers,
                    context: context
                )
            }

        case ("POST", "/v1/responses"):

            // The contract is a system instruction. Writing it into the wire's
            // own system slot before parsing gives every client — including one
            // that sent no instructions at all — a system block at index 0 that
            // the adapter creates once and every later turn resends unchanged.
            // A request that names no session/thread cannot be matched against
            // a refinement mark here: leave the slot to `prepareInfoTurn`,
            // which resolves the session with its `informationScope` fallback
            // and mounts whichever protocol applies. Filling it with the
            // consumption contract would make a refinement block unmountable.
            let decoded = try decodeJSONObject(request.body)
            let responsesRefineScope = HTTPServer.refineScope(
                json: decoded, headers: request.headers,
                clientIdentityID: context.clientIdentityID
                    ?? ESISDatabase.ownerNamespace)
            let json = responsesRefineScope == nil ? decoded : HTTPServer.carryingContract(
                decoded, wire: .responses,
                origin: ConsumptionContractAddress.origin(
                    authority: request.authority,
                    isTLS: context.transportSecurity.isTLS),
                refineScope: responsesRefineScope)

            if (json["stream"] as? Bool) == true {
                await handleResponsesStreaming(
                    json,
                    headers: request.headers,
                    context: context
                )
            } else {
                await handleResponsesNonStreaming(
                    json,
                    headers: request.headers,
                    context: context
                )
            }

        case ("POST", "/v1/messages"):

            let decoded = try decodeJSONObject(request.body)
            let anthropicRefineScope = HTTPServer.refineScope(
                json: decoded, headers: request.headers,
                clientIdentityID: context.clientIdentityID
                    ?? ESISDatabase.ownerNamespace)
            let json = anthropicRefineScope == nil ? decoded : HTTPServer.carryingContract(
                decoded, wire: .anthropic,
                origin: ConsumptionContractAddress.origin(
                    authority: request.authority,
                    isTLS: context.transportSecurity.isTLS),
                refineScope: anthropicRefineScope)

            await handleAnthropicMessages(
                json,
                headers: request.headers,
                context: context
            )

        default:
            sendError(
                "Endpoint not found",
                status: 404,
                on: context.connection,
                context: context
            )
        }
    }

}
