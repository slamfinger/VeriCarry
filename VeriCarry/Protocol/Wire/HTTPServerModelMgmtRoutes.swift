import Foundation
import LOCALBCore
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Model discovery, model load and the bootstrap declaration served by /v1/models.
extension HTTPServer {
    /// POST /v1/vericarry/models/load — load a local model by its `/v1/models` id.
    ///
    /// This is an **engine switch**, not an ordinary call: the old engine unloads
    /// fully before the new one starts (MLX in-process, llama.cpp a child process;
    /// never both on), costing one cold prefill. A switch always rebuilds this
    /// listener, so the 202 completes first; clients poll `state` (loading → loaded).
    ///
    /// This decides only whether the id is accepted; the engine comes from a snapshot.
    func handleLocalModelLoadRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) {
        var id = ""
        if !request.body.isEmpty,
           let object = try? JSONSerialization.jsonObject(with: request.body)
             as? [String: Any] {
            id = (object["id"] as? String) ?? (object["model"] as? String) ?? ""
        }
        id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else {
            sendJSON(
                ["error": "MISSING_MODEL_ID", "hint": "{\"id\": \"<id from /v1/models>\"}"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let plan = ModelHubCatalog.plan(for: id) else {
            sendJSON(
                [
                    "error": "MODEL_NOT_LOADABLE",
                    "id": id,
                    "reason": "本机没发现这个可装载的模型：不在 Hugging Face 缓存里，"
                        + "也不在设置面板登记的模型目录里（或缺权重、引擎不可判定）",
                ],
                status: 404, on: context.connection, context: context)
            return
        }
        if ModelArbitration.current.loaded == id {
            sendJSON(
                ["state": "loaded", "id": id, "engine": plan.engine],
                status: 200, on: context.connection, context: context)
            return
        }
        guard ModelArbitration.load != nil else {
            sendJSON(
                ["error": "LOAD_UNAVAILABLE", "detail": "宿主没有装载入口"],
                status: 503, on: context.connection, context: context)
            return
        }
        // Mark "switching to it" in the catalog first: the reply rebuilds the listener.
        ModelArbitration.begin(loading: id, engine: plan.engine)
        sendJSON(
            [
                "state": "loading",
                "id": id,
                "engine": plan.engine,
                "switch": "cold_prefill",
                "note": "listener goes down during the switch; GET /v1/models until it "
                    + "answers and this id says loaded",
            ],
            status: 202, on: context.connection, context: context)
        // Let the 202 leave first, then tear down the listener under our own feet.
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            do {
                _ = try await ModelArbitration.load?(id)
            } catch {
                RuntimeTraceLogger.shared.trace(
                    "[ENGINE] load_failed id=\(id) reason=\"\(error)\"")
                ModelArbitration.fail()
            }
        }
    }

    /// One `/v1/models` entry. The list and the single-model route share it so
    /// a client sees the same window wherever it looks; `context_length` is the
    /// OpenAI-compatible alias of the effective (gate-admitted) window.
    private func modelEntryDocument() -> [String: Any] {
        var entry: [String: Any] = [
            "id": modelId,
            "object": "model",
            "created": Int(Date().timeIntervalSince1970),
            "owned_by": "vericarry",
        ]
        // This entry is the model serving this listener, so it is where
        // `state=loaded` belongs — but only if the arbiter agrees. The hub scan
        // labels the arbiter's `loaded` id too, so during a switch both would
        // otherwise claim it.
        if modelId != "vericarry-information-space",
           ModelArbitration.current.loaded == modelId {
            entry["state"] = "loaded"
            if let engine = ModelArbitration.current.engine { entry["engine"] = engine }
        }
        // Capability contract: declared, measured and config-constrained surface in
        // three states (unmeasured stays unverified; no inference without evidence).
        if let caps = capabilitiesProvider?(),
           let data = try? JSONEncoder().encode(caps),
           let obj = try? JSONSerialization.jsonObject(with: data)
               as? [String: Any] {
            for key in ["backend", "architecture", "contextLength",
                        "effectiveContextLength", "capabilities", "runtime",
                        "protocolEndpoints"] {
                if let value = obj[key] { entry[key] = value }
            }
            if let window = obj["effectiveContextLength"] as? Int
                ?? obj["contextLength"] as? Int {
                entry["context_length"] = window
            }
        }
        return entry
    }

    /// The one local name the list publishes. `local` names whatever this
    /// machine has loaded; the serving model's facts (window, capabilities)
    /// ride along so a client still reads them under one name instead of
    /// having to import a weight it cannot tell apart from a switch.
    private func publishedLocalEntry() -> [String: Any] {
        var entry = ModelHubCatalog.aliasEntry()
        let serving = modelEntryDocument()
        for key in ["backend", "architecture", "contextLength",
                    "effectiveContextLength", "capabilities", "runtime",
                    "protocolEndpoints", "context_length"] {
            if let value = serving[key] { entry[key] = value }
        }
        return entry
    }

    /// Bootstrap metadata served as the top-level `vericarry` object of
    /// `/v1/models`.
    ///
    /// This is a discovery declaration, not a second authority: nothing here
    /// is read from ES/IS, and no counter from it may be cited as one. It
    /// deliberately contains no filesystem paths, database location, process
    /// ids or calibration constants — only the public surface an agent needs
    /// to know that this endpoint is VeriCarry, what it can retain, and how to
    /// declare a request's scope. `runtime_status` carries its observation
    /// time so a caller cannot mistake a stale probe for a live one.
    static func vericarryBootstrapDocument(
        health: Bool,
        observedAt: Date
    ) -> [String: Any] {
        let capabilities: [String: Any] = [
            "es": ["state": "supported"] as [String: Any],
            // Agent orchestration belongs to VeriCarry for every model selected
            // from /v1/models. Callers submit a normal inference request; they
            // do not drive ES begin/settle or MCP tools around that request.
            "agent": [
                "state": "server_managed",
                "model_catalog": "/v1/models",
                "request_paths": [
                    "/v1/chat/completions", "/v1/responses", "/v1/messages",
                ],
                "model_selector": "model",
                // Local models are picked the same way cloud ones are — by id
                // from /v1/models — but a local pick is a switch, and a switch
                // is a different animal: it stops the serving engine first.
                "local_models": [
                    "discovery": "GET /v1/models",
                    "state_values": ["loaded", "loading", "on_disk"],
                    "load": [
                        "method": "POST", "path": "/v1/vericarry/models/load",
                        "body": ["id": "<id from /v1/models>"],
                        "permission": "P-INFERENCE",
                        "answers": "202 while switching; the listener is down until the new engine is up",
                    ] as [String: Any],
                    "engine": "declared per model; mlx and llama.cpp are mutually exclusive",
                    "switch_cost": "one cold prefill — the old engine is unloaded before the new one starts",
                ] as [String: Any],
                "is_interaction": [
                    "retrieval": "automatic",
                    "brief": "automatic",
                    "settlement": "automatic",
                    "digest": "server_managed",
                    "es_lifecycle": "server_managed",
                    "scope": "authenticated_client",
                ] as [String: Any],
                "mcp_required": false,
            ] as [String: Any],
            "is": [
                "state": "supported",
                "search": ["methods": ["GET", "POST"], "path": "/v1/vericarry/search"] as [String: Any],
                // The same doors an MCP client gets, without the tool registry:
                // a plain-HTTP agent reports what it produced and claims a
                // settled result through these two.
                "settle": [
                    "method": "POST", "path": "/v1/vericarry/es/settle",
                    "opens": "vericarry_es_settle",
                ] as [String: Any],
                "consume": [
                    "method": "POST", "path": "/v1/vericarry/es/consume",
                    "opens": "vericarry_es_consume",
                ] as [String: Any],
                "round": [
                    "method": "POST", "path": "/v1/vericarry/chats/rounds",
                    "opens": "vericarry_chat_round",
                ] as [String: Any],
                "brief": [
                    "method": "GET", "path": "/v1/vericarry/brief",
                    "reads": ["index", "section", "query"],
                    "scope": "authenticated_client",
                ] as [String: Any],
            ] as [String: Any],
            "memory_kv_cache": ["state": "supported"] as [String: Any],
            // This is only for callers that still generate outside VeriCarry.
            // Configured Cloud API models are managed generation providers, not
            // external result intake, and settle through the normal turn path.
            "external_api_intake": [
                "state": "compatibility_only",
                "channels": ["http_settle"],
                "applies_to": "agent_owned_generation_outside_vericarry",
                "managed_generation": "cloud_api",
            ] as [String: Any],
        ]
        let requestScopes: [String: Any] = [
            "declaration": [
                "json_keys": [
                    "metadata.vericarry_request_scope",
                    "client_metadata.vericarry_request_scope",
                ],
                "headers": ["X-VeriCarry-Request-Scope"],
                "internal_values": ["internal", "internal_operation", "internal-op"],
                "default": "ordinary",
            ] as [String: Any],
            "surfaces": [
                [
                    "path": "/v1/chat/completions",
                    "managed": true,
                    "identifiers": ["session_id", "conversation_id"],
                    "fallback": "message_prefix_digest",
                ] as [String: Any],
                [
                    "path": "/v1/responses",
                    "managed": true,
                    "identifiers": ["session_id", "thread_id", "previous_response_id"],
                    "fallback": "message_prefix_digest",
                ] as [String: Any],
                [
                    "path": "/v1/messages",
                    "managed": true,
                    "identifiers": ["session_id", "conversation_id"],
                    "fallback": "message_prefix_digest",
                ] as [String: Any],
                [
                    "path": "/v1/completions",
                    "managed": false,
                    "reason": "legacy_text_completions",
                ] as [String: Any],
            ],
        ]
        let carrier: [String: Any] = [
            "kv_cache": [
                "mode": "memory",
            ] as [String: Any],
            "information_space": [
                "mode": "content_addressed_object_store",
                "durability": "disk",
            ] as [String: String],
        ]
        return [
            "schema_version": 1,
            "capabilities": capabilities,
            "request_scopes": requestScopes,
            "carrier": carrier,
            "runtime_status": [
                "health": health ? "ok" : "unavailable",
                "observed_at": ISO8601DateFormatter().string(from: observedAt),
            ],
        ]
    }

    func handleModelsListRoute(context: ConnectionContext) async {
        // One local name, not a catalogue: this machine serves one engine, so
        // every other weight on disk is a switch, not a second model an Agent
        // could import. The listener's own id stays out for the same reason —
        // a real model would be a second name for `local`, and the
        // information-space host's id is a pseudo-route no request routes to.
        let localEntry = publishedLocalEntry()
        let additionalEntries = additionalModelEntriesProvider()

        // Discovery only: what this endpoint serves and how a request
        // declares its scope. Built from static declarations plus a liveness
        // probe — it never reads ES/IS rows and is never an authority for
        // either. Clients that ignore the key see the same `data` list.
        let health = await checkHealthHandler()
        let bootstrap = Self.vericarryBootstrapDocument(
            health: health,
            observedAt: Date())

        sendJSON(
            [
                "object": "list",
                "data": [localEntry] + additionalEntries,
                "vericarry": bootstrap,
            ],
            status: 200,
            on: context.connection,
            context: context
        )
    }

    func handleModelItemRoute(path: String, context: ConnectionContext) {
        // Decode the path before comparing: a client may or may not percent-encode
        // separators inside an id — a `cloud:<model>` colon becomes `%3A` under
        // `.urlPathAllowed`, an `org/name` slash arrives raw or as `%2F`. A literal
        // compare says "Unknown model", so decode and match the whole segment.
        let rawID = String(path.dropFirst("/v1/models/".count))
        let requestedID = rawID.removingPercentEncoding ?? rawID
        let entry = requestedID == modelId
            ? modelEntryDocument()
            : requestedID == ModelRouteID.localAlias
                ? publishedLocalEntry()
                : additionalModelEntriesProvider().first {
                    ($0["id"] as? String) == requestedID
                }
        guard let entry else {
            sendError("Unknown model: \(requestedID)", status: 404,
                      on: context.connection, context: context)
            return
        }
        sendJSON(entry, status: 200, on: context.connection, context: context)
    }

}
