import Foundation
import XCTest

@testable import VeriCarry

/// #149 acceptance: `/v1/models` stays an OpenAI-compatible model list and
/// gains a top-level `vericarry` discovery object.
///
/// The object is a declaration, not an authority: these tests pin that it is
/// built without touching ES/IS, that the model `data` shape is unchanged for
/// clients that ignore the key, and that no implementation detail (path,
/// database location, pid) reaches the wire.
final class ModelsBootstrapHTTPTests: XCTestCase {

    private final class HealthFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var _healthy = true
        var healthy: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _healthy }
            set { lock.lock(); _healthy = newValue; lock.unlock() }
        }
    }

    private func makeServer(
        port: UInt16,
        health: HealthFlag,
        additionalModels: @escaping @Sendable () -> [[String: Any]] = { [] }
    ) -> HTTPServer {
        let server = HTTPServer(
            port: Int(port),
            modelId: "bootstrap-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                SessionCacheMetadata(
                    storageKey: "test/main",
                    modelId: "bootstrap-test-model",
                    savedAt: Date(),
                    history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    remainingLiveBranches: [])
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { health.healthy },
            additionalModelEntriesProvider: additionalModels
        )
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        return server
    }

    private func getModels(port: UInt16) async throws -> (status: Int, body: [String: Any]) {
        var request = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)/v1/models")!)
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, json)
    }

    private func getModel(id: String, port: UInt16) async throws -> (status: Int, body: [String: Any]) {
        let encodedID = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/models/\(encodedID)"))
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, json)
    }

    /// Send a GET verbatim: `getModel(id:)` percent-encodes, so testing "how the client encodes"
    /// both forms must bypass it.
    private func getRaw(
        path: String, port: UInt16
    ) async throws -> (status: Int, body: [String: Any]) {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)"))
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, json)
    }

    @MainActor
    private func withServer(
        health: HealthFlag,
        additionalModels: @escaping @Sendable () -> [[String: Any]] = { [] },
        run: (UInt16) async throws -> Void
    ) async throws {
        let port = try GGUFRestFixture.freePort()
        let server = makeServer(port: port, health: health, additionalModels: additionalModels)
        try server.start()
        defer { server.stop() }
        try GGUFRestFixture.waitUntilListening(port: Int(port))
        try await run(port)
    }

    @MainActor
    func testModelListPublishesCloudProviderAsSeparateSelectableModel() async throws {
        let health = HealthFlag()
        try await withServer(health: health, additionalModels: {
            [[
                "id": "reasoning-model",
                "object": "model",
                "owned_by": "vericarry-cloud-api",
                "vericarry": [
                    "runtime": "cloud_api",
                    "kv_representation": "unsupported",
                    "local_kv_continuation": false,
                ],
            ]]
        }) { port in
            let (status, body) = try await getModels(port: port)
            XCTAssertEqual(status, 200)
            let models = try XCTUnwrap(body["data"] as? [[String: Any]])
            XCTAssertEqual(models.compactMap { $0["id"] as? String }, [
                "local", "reasoning-model",
            ])

            let (detailStatus, detail) = try await getModel(
                id: "reasoning-model", port: port)
            XCTAssertEqual(detailStatus, 200)
            XCTAssertEqual(detail["owned_by"] as? String, "vericarry-cloud-api")
            let declaration = try XCTUnwrap(detail["vericarry"] as? [String: Any])
            XCTAssertEqual(declaration["runtime"] as? String, "cloud_api")
            XCTAssertEqual(declaration["local_kv_continuation"] as? Bool, false)
        }
    }

    /// Local model ids are HF `org/name` with a `/` (owner 2026-12-02: after prefix removal
    /// this `/` is the routing criterion). `/v1/models/<id>` must answer both forms: the client
    /// may put `/` raw in the path, or encode it as `%2F`.
    @MainActor
    func testModelDetailResolvesLocalIDWithASlashBothRawAndPercentEncoded() async throws {
        let health = HealthFlag()
        let localID = "mlx-community/bootstrap-test-model"
        try await withServer(health: health, additionalModels: {
            [[
                "id": localID,
                "object": "model",
                "owned_by": "vericarry-local",
            ]]
        }) { port in
            let (rawStatus, rawBody) = try await getRaw(
                path: "/v1/models/\(localID)", port: port)
            XCTAssertEqual(rawStatus, 200, "字面 / 的本地 id 要能取到详情")
            XCTAssertEqual(rawBody["id"] as? String, localID)

            let (encodedStatus, encodedBody) = try await getRaw(
                path: "/v1/models/mlx-community%2Fbootstrap-test-model", port: port)
            XCTAssertEqual(encodedStatus, 200, "%2F 写法要落到同一条")
            XCTAssertEqual(encodedBody["id"] as? String, localID)

            let (missingStatus, _) = try await getRaw(
                path: "/v1/models/mlx-community%2Fnot-registered", port: port)
            XCTAssertEqual(missingStatus, 404, "没有的 id 照旧 404，不因转义而放行")
        }
    }

    // MARK: - Compatibility

    @MainActor
    func testModelListShapeIsUnchangedForClientsThatIgnoreVericarry() async throws {
        let health = HealthFlag()
        try await withServer(health: health) { port in
            let (status, body) = try await getModels(port: port)
            XCTAssertEqual(status, 200)
            XCTAssertEqual(body["object"] as? String, "list")

            let data = try XCTUnwrap(body["data"] as? [[String: Any]])
            XCTAssertEqual(data.count, 1)
            let model = try XCTUnwrap(data.first)
            // The local side has one name, `local`: a catalog of on-disk weights
            // would read to an Agent as choices, and this machine serves one.
            XCTAssertEqual(model["id"] as? String, "local")
            XCTAssertEqual(model["object"] as? String, "model")
            XCTAssertEqual(model["owned_by"] as? String, "vericarry-local")
            XCTAssertNotNil(model["created"] as? Int)
            XCTAssertNil(
                model["vericarry"],
                "the extension belongs to the list response, not the model object")
        }
    }

    /// `local` is the only local name, and it names the model serving now:
    /// the listener's own id is not a second row to import.
    @MainActor
    func testLocalRowNamesTheModelServingNow() async throws {
        let health = HealthFlag()
        ModelArbitration.settle(loaded: "org/serving-model", engine: "mlx")
        defer { ModelArbitration.forget() }
        try await withServer(health: health) { port in
            let (status, body) = try await getModels(port: port)
            XCTAssertEqual(status, 200)
            let models = try XCTUnwrap(body["data"] as? [[String: Any]])
            XCTAssertEqual(models.compactMap { $0["id"] as? String }, ["local"])

            let local = try XCTUnwrap(models.first)
            XCTAssertEqual(local["state"] as? String, "loaded")
            XCTAssertEqual(local["serves"] as? String, "org/serving-model")
            XCTAssertEqual(local["engine"] as? String, "mlx")

            let (detailStatus, detail) = try await getModel(id: "local", port: port)
            XCTAssertEqual(detailStatus, 200)
            XCTAssertEqual(detail["serves"] as? String, "org/serving-model")
        }
    }

    // MARK: - Discovery content

    @MainActor
    func testBootstrapDeclaresCapabilitiesScopesCarrierAndLiveStatus() async throws {
        let health = HealthFlag()
        try await withServer(health: health) { port in
            let before = Date()
            let (status, body) = try await getModels(port: port)
            XCTAssertEqual(status, 200)

            let vericarry = try XCTUnwrap(body["vericarry"] as? [String: Any])
            XCTAssertEqual(vericarry["schema_version"] as? Int, 1)

            let capabilities = try XCTUnwrap(vericarry["capabilities"] as? [String: Any])
            for key in ["es", "is", "memory_kv_cache", "external_api_intake"] {
                XCTAssertNotNil(
                    capabilities[key] as? [String: Any],
                    "capability \(key) must be declared")
            }
            // The continuation/consumption extension surface is gone: the
            // document must not advertise authorities that no route offers.
            XCTAssertNil(
                capabilities["execution_continuation"],
                "no continuation authority block may be advertised")
            let isCapability = try XCTUnwrap(capabilities["is"] as? [String: Any])
            let search = try XCTUnwrap(isCapability["search"] as? [String: Any])
            XCTAssertEqual(search["path"] as? String, "/v1/vericarry/search")
            XCTAssertEqual(search["methods"] as? [String], ["GET", "POST"])
            XCTAssertNil(
                isCapability["mcp"],
                "the MCP door is closed (2026-12-12); the table must not name it")

            let agent = try XCTUnwrap(capabilities["agent"] as? [String: Any])
            XCTAssertEqual(agent["state"] as? String, "server_managed")
            XCTAssertEqual(agent["model_catalog"] as? String, "/v1/models")
            XCTAssertEqual(
                agent["request_paths"] as? [String],
                ["/v1/chat/completions", "/v1/responses", "/v1/messages"])
            XCTAssertEqual(agent["model_selector"] as? String, "model")
            XCTAssertEqual(agent["mcp_required"] as? Bool, false)
            let isInteraction = try XCTUnwrap(agent["is_interaction"] as? [String: Any])
            XCTAssertEqual(isInteraction["retrieval"] as? String, "automatic")
            XCTAssertEqual(isInteraction["brief"] as? String, "automatic")
            XCTAssertEqual(isInteraction["settlement"] as? String, "automatic")
            XCTAssertEqual(isInteraction["digest"] as? String, "server_managed")
            XCTAssertEqual(isInteraction["es_lifecycle"] as? String, "server_managed")
            XCTAssertEqual(isInteraction["scope"] as? String, "authenticated_client")

            // Arbitrary results produced outside VeriCarry remain a compatibility
            // intake mode; the configured Cloud API provider is not this path.
            let intake = try XCTUnwrap(capabilities["external_api_intake"] as? [String: Any])
            XCTAssertEqual(intake["state"] as? String, "compatibility_only")
            XCTAssertEqual(intake["channels"] as? [String], ["http_settle"])
            XCTAssertEqual(intake["managed_generation"] as? String, "cloud_api")

            let scopes = try XCTUnwrap(vericarry["request_scopes"] as? [String: Any])
            let declaration = try XCTUnwrap(scopes["declaration"] as? [String: Any])
            XCTAssertEqual(
                declaration["json_keys"] as? [String],
                [
                    "metadata.vericarry_request_scope",
                    "client_metadata.vericarry_request_scope",
                ])
            XCTAssertEqual(
                declaration["headers"] as? [String], ["X-VeriCarry-Request-Scope"])
            XCTAssertEqual(
                declaration["internal_values"] as? [String],
                ["internal", "internal_operation", "internal-op"])
            XCTAssertEqual(declaration["default"] as? String, "ordinary")

            let surfaces = try XCTUnwrap(scopes["surfaces"] as? [[String: Any]])
            let byPath = Dictionary(
                uniqueKeysWithValues: surfaces.compactMap { surface -> (String, [String: Any])? in
                    guard let path = surface["path"] as? String else { return nil }
                    return (path, surface)
                })
            XCTAssertEqual(byPath["/v1/chat/completions"]?["managed"] as? Bool, true)
            XCTAssertEqual(
                byPath["/v1/chat/completions"]?["identifiers"] as? [String],
                ["session_id", "conversation_id"])
            XCTAssertEqual(byPath["/v1/responses"]?["managed"] as? Bool, true)
            XCTAssertEqual(byPath["/v1/completions"]?["managed"] as? Bool, false)

            let carrier = try XCTUnwrap(vericarry["carrier"] as? [String: Any])
            let kv = try XCTUnwrap(carrier["kv_cache"] as? [String: Any])
            XCTAssertEqual(kv["mode"] as? String, "memory")
            XCTAssertNil(kv["disk_persistence"], "KV is process memory only")
            let information = try XCTUnwrap(carrier["information_space"] as? [String: Any])
            XCTAssertEqual(information["durability"] as? String, "disk")

            let runtime = try XCTUnwrap(vericarry["runtime_status"] as? [String: Any])
            XCTAssertEqual(runtime["health"] as? String, "ok")
            let observedAt = try XCTUnwrap(runtime["observed_at"] as? String)
            let parsed = try XCTUnwrap(ISO8601DateFormatter().date(from: observedAt))
            XCTAssertGreaterThanOrEqual(parsed, before.addingTimeInterval(-1))
            XCTAssertLessThanOrEqual(parsed, Date().addingTimeInterval(1))
        }
    }

    @MainActor
    func testHealthProbeChangesStatusWithoutChangingTheModelList() async throws {
        let health = HealthFlag()
        health.healthy = false
        try await withServer(health: health) { port in
            let (status, body) = try await getModels(port: port)
            XCTAssertEqual(status, 200, "discovery stays available while the engine is not")
            let vericarry = try XCTUnwrap(body["vericarry"] as? [String: Any])
            let runtime = try XCTUnwrap(vericarry["runtime_status"] as? [String: Any])
            XCTAssertEqual(runtime["health"] as? String, "unavailable")
            XCTAssertNotNil(
                body["data"] as? [[String: Any]],
                "the model list is not gated on the health probe")
        }
    }

    // MARK: - No implementation details

    @MainActor
    func testBootstrapCarriesNoPathsDatabaseLocationOrPid() async throws {
        let health = HealthFlag()
        try await withServer(health: health) { port in
            let (_, body) = try await getModels(port: port)
            let vericarry = try XCTUnwrap(body["vericarry"] as? [String: Any])

            var keys: [String] = []
            var strings: [String] = []
            func walk(_ value: Any) {
                switch value {
                case let object as [String: Any]:
                    for (key, nested) in object {
                        keys.append(key.lowercased())
                        walk(nested)
                    }
                case let array as [Any]:
                    array.forEach(walk)
                case let text as String:
                    strings.append(text)
                default:
                    break
                }
            }
            walk(vericarry)

            for forbidden in ["pid", "process_id", "database", "db_path", "db", "workdir"] {
                XCTAssertFalse(
                    keys.contains(forbidden),
                    "bootstrap must not expose \(forbidden)")
            }
            let userRoot = (NSHomeDirectory() as NSString).deletingLastPathComponent + "/"
            for text in strings {
                XCTAssertFalse(text.contains(userRoot), "filesystem path leaked: \(text)")
                XCTAssertFalse(text.contains(".sqlite"), "database location leaked: \(text)")
                XCTAssertFalse(text.contains("tokenizer.adapter.json"), "file name leaked: \(text)")
            }
            for text in strings where text.hasPrefix("/") {
                XCTAssertTrue(
                    text.hasPrefix("/v1/"),
                    "only API surfaces may be named as absolute paths: \(text)")
            }
        }
    }

    // MARK: - Declarative construction

    func testBootstrapDocumentIsDeterministicAndNeedsNoStore() {
        let epoch = Date(timeIntervalSince1970: 0)
        let document = HTTPServer.vericarryBootstrapDocument(health: true, observedAt: epoch)
        let runtime = document["runtime_status"] as? [String: Any]
        XCTAssertEqual(runtime?["observed_at"] as? String, "1970-01-01T00:00:00Z")
        XCTAssertEqual(runtime?["health"] as? String, "ok")

        let dark = HTTPServer.vericarryBootstrapDocument(health: false, observedAt: epoch)
        XCTAssertEqual(
            (dark["runtime_status"] as? [String: Any])?["health"] as? String,
            "unavailable")
    }

}
