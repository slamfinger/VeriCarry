import Foundation
import LOCALBCore
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// HTTP read endpoints and their shared response helpers (database, brief, notes, ES/IS reads).
extension HTTPServer {
    /// GET/POST /v1/vericarry/search?q=... — demand-driven retrieval:
    /// Settled results are reused directly (reused=true); only a changed input
    /// recomputes and lands a new settlement.
    func handleVericarrySearchRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        do {
            let arguments = try Self.informationSearchArguments(
                body: request.body, requestTarget: request.requestTarget)
            let result = try Self.runInfoSearch(
                arguments: arguments, databaseURL: ManagedPaths.databaseURL,
                clientIdentityID: context.clientIdentityID ?? ESISDatabase.ownerNamespace)
            sendJSON(result, status: 200, on: context.connection, context: context)
        } catch let error as InformationToolError {
            if case .invalidArguments = error {
                sendJSON(
                    ["error": "INVALID_REQUEST", "detail": String(describing: error)],
                    status: 400, on: context.connection, context: context)
            } else {
                sendJSON(
                    ["error": "SEARCH_FAILED", "detail": String(describing: error)],
                    status: 500, on: context.connection, context: context)
            }
        } catch {
            sendJSON(
                ["error": "SEARCH_FAILED", "detail": "\(error)"],
                status: 500, on: context.connection, context: context)
        }
    }

    struct VericarryDatabaseStatus: Equatable {
        let exists: Bool
        let available: Bool
        let schemaVersion: Int?
        let roots: [String]
        let error: String?
    }

    /// Keep filesystem existence separate from SQLite readability. A corrupt or
    /// partially migrated database is present but unavailable, never "missing".
    static func vericarryDatabaseStatus(at url: URL) -> VericarryDatabaseStatus {
        let exists = FileManager.default.fileExists(atPath: url.path)
        guard exists else {
            return VericarryDatabaseStatus(
                exists: false, available: false, schemaVersion: nil,
                roots: [], error: nil)
        }

        var schemaVersion: Int?
        do {
            let database = try ESISDatabase(url: url, createIfNeeded: false, readOnly: true)
            schemaVersion = try database.schemaVersion()
            let roots = try database.listRoots().map(\.rootID)
            return VericarryDatabaseStatus(
                exists: true, available: true, schemaVersion: schemaVersion,
                roots: roots, error: nil)
        } catch {
            return VericarryDatabaseStatus(
                exists: true, available: false, schemaVersion: schemaVersion,
                roots: [], error: String(describing: error))
        }
    }

    /// Read registered roots without converting SQLite failures into an empty
    /// successful registry. The caller owns the HTTP error mapping.
    static func vericarryRegisteredRoots(at url: URL) throws -> [ESISDatabase.RootRow] {
        let database = try ESISDatabase(url: url, createIfNeeded: false, readOnly: true)
        return try database.listRoots()
    }

    /// GET /v1/vericarry/brief — direct non-MCP Brief access for Agents.
    /// The default response is a bounded section index; section/query fetches
    /// return exact stored text and its note identity.
    func handleVericarryBriefRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        do {
            guard let components = URLComponents(
                string: "http://vericarry.local" + request.requestTarget) else {
                throw InformationToolError.invalidArguments("invalid request target")
            }
            let items = components.queryItems ?? []
            func single(_ name: String) throws -> String? {
                let matches = items.filter { $0.name == name }
                guard matches.count <= 1 else {
                    throw InformationToolError.invalidArguments("\(name) may appear only once")
                }
                guard let item = matches.first else { return nil }
                guard let value = item.value, !value.isEmpty else {
                    throw InformationToolError.invalidArguments("\(name) must have a value")
                }
                return value
            }
            let kind = try single("kind") ?? "brief"
            guard Self.readableProjectKinds.contains(kind) else {
                throw InformationToolError.invalidArguments(
                    "kind must be one of "
                        + Self.readableProjectKinds.sorted().joined(separator: ", "))
            }
            let section = try single("section")
            let query = try single("query")
            guard section == nil || query == nil else {
                throw InformationToolError.invalidArguments("pass either section or query, not both")
            }
            guard section == nil && query == nil || kind == "brief" else {
                throw InformationToolError.invalidArguments("section/query apply only to kind=brief")
            }
            let wantsFull = (try single("full"))
                .map { $0 == "1" || $0.lowercased() == "true" } ?? false
            let scope = context.clientIdentityID ?? ESISDatabase.ownerNamespace

            // Read logic lives in one place: reuse MCP's vericarry_project_brief
            // implementation instead of duplicating pagination, scope and newer-notes
            // decisions; the endpoint only trims output to an Agent-readable shape.
            var arguments: [String: Any] = ["kind": kind]
            if let section { arguments["section"] = section }
            if let query { arguments["query"] = query }
            let read = try HTTPServer.runInfoTool(
                name: "vericarry_project_brief",
                arguments: arguments,
                clientIdentityID: scope)
            let claim = (read["claim"] as? String) ?? ""
            guard let noteID = read["note_id"] as? String, !noteID.isEmpty else {
                sendJSON([
                    "error": "BRIEF_NOT_FOUND",
                    "scope": scope,
                    "kind": kind,
                ], status: 404, on: context.connection, context: context)
                return
            }

            var response: [String: Any] = [
                "kind": kind,
                "scope": read["scope"] ?? scope,
                "note_id": noteID,
                "recorded_at": read["recorded_at"] ?? "",
                "recorded_at_iso": read["recorded_at_iso"] ?? "",
                "brief_chars": read["brief_chars"] ?? claim.count,
                "history": read["history"] ?? 0,
                "supersedes": read["supersedes"] ?? "",
            ]
            for key in ["newer_notes", "stale", "newer_counts", "addendum"] {
                if let value = read[key] { response[key] = value }
            }
            let exactRead = section != nil || query != nil
            if exactRead {
                response["read_mode"] = "exact_sections"
                response["sections"] = read["sections"] ?? []
                response["section_chars"] = read["section_chars"] ?? 0
            } else {
                // Index by default: a hook or Agent must not pay a full 200k-character
                // prefix for one judgment. claim is included only for text short enough
                // to read whole, when full=1 is explicit, or for small non-brief kinds.
                let includeClaim = wantsFull || kind != "brief" || claim.count <= 8000
                response["read_mode"] = includeClaim ? "full" : "section_index"
                if includeClaim { response["claim"] = claim }
                var sections: [[String: Any]] = []
                var indexChars = 0
                var indexTruncated = false
                for item in Self.parseBriefSections(claim) {
                    let body = String(claim[item.textRange])
                    let cost = item.label.count + item.title.count + item.firstLine.count
                    if !includeClaim, sections.count >= 200 || indexChars + cost > 22_000 {
                        indexTruncated = true
                        break
                    }
                    sections.append([
                        "ordinal": item.ordinal,
                        "label": item.label,
                        "title": item.title,
                        "chars": body.count,
                        "first_line": item.firstLine,
                    ])
                    indexChars += cost
                }
                response["sections"] = sections
                response["index_truncated"] = !includeClaim && indexTruncated
            }
            response["fetch_hint"] = "GET /v1/vericarry/brief?section=<section-number>"
            sendJSON(response, status: 200, on: context.connection, context: context)
        } catch let error as InformationToolError {
            sendJSON([
                "error": "INVALID_REQUEST",
                "detail": String(describing: error),
            ], status: 400, on: context.connection, context: context)
        } catch {
            sendJSON([
                "error": "BRIEF_READ_FAILED",
                "detail": String(describing: error),
            ], status: 500, on: context.connection, context: context)
        }
    }

    /// GET /v1/vericarry/notes?note_id=<prefix>|kind=<kind>
    ///
    /// A judgment's full text is its content, supersedes included: a reader must see
    /// which generation it is, not an isolated fact, or a superseded conclusion reads
    /// as current. The native replacement for a direct sqlite read: local
    /// clients read through this route instead of opening the database file.
    func handleVericarryNotesRead(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        let prefix = (vericarryQueryItem(request, "note_id") ?? "").uppercased()
        let kind = vericarryQueryItem(request, "kind") ?? ""
        guard !prefix.isEmpty || !kind.isEmpty else {
            sendJSON(
                ["error": "INVALID_REQUEST",
                 "detail": "expected note_id=<prefix> or kind=<kind>"],
                status: 400, on: context.connection, context: context)
            return
        }
        // The `kind=<kind>` path was sitting outside the readable-kinds whitelist
        // the brief route enforces: an arbitrary string (`kind=judge@<other
        // client>`) could name any scoped kind in the caller's namespace. Keep
        // the same whitelist the brief route uses, and require the kind itself
        // (the route reads one kind exactly; it does not do prefix matching).
        if prefix.isEmpty {
            guard Self.readableProjectKinds.contains(kind) else {
                sendJSON(
                    ["error": "INVALID_REQUEST",
                     "detail": "kind must be one of "
                        + Self.readableProjectKinds.sorted().joined(separator: ", ")],
                    status: 400, on: context.connection, context: context)
                return
            }
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false, readOnly: true)
        else {
            sendJSON(["error": "DATABASE_UNAVAILABLE"],
                     status: 503, on: context.connection, context: context)
            return
        }
        do {
            var notes: [[String: Any]] = []
            if !prefix.isEmpty {
                let scope = context.clientIdentityID ?? ESISDatabase.ownerNamespace
                for note in try db.projectNotesMatching(prefix: prefix, scope: scope, limit: 5) {
                    notes.append(Self.projectNoteBody(note))
                }
            } else {
                let scoped = ESISDatabase.scopedKind(
                    kind, scope: context.clientIdentityID ?? ESISDatabase.ownerNamespace)
                if let note = try db.currentProjectNote(kind: scoped) {
                    notes.append(Self.projectNoteBody(note))
                }
            }
            guard !notes.isEmpty else {
                sendJSON(["error": "NOTE_NOT_FOUND",
                          "detail": prefix.isEmpty ? kind : prefix],
                         status: 404, on: context.connection, context: context)
                return
            }
            sendJSON(["notes": notes], status: 200,
                     on: context.connection, context: context)
        } catch {
            sendJSON(["error": "NOTE_READ_FAILED", "detail": String(describing: error)],
                     status: 500, on: context.connection, context: context)
        }
    }

    static func projectNoteBody(_ note: ESISDatabase.ProjectNote) -> [String: Any] {
        [
            "note_id": note.noteID,
            "kind": note.kind,
            "claim": note.claim,
            "supersedes": note.supersedes ?? "",
            "object_id": note.objectID,
            "recorded_at": note.recordedAt,
        ]
    }

    /// GET /v1/vericarry/env — generation-environment status: managed root,
    /// llama-server, hf, database, registered roots, LOCALB resolution.
    /// Read-only; every field is derived from the managed root at call time.
    func handleVericarryEnvRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        let fm = FileManager.default
        let root = ManagedPaths.managedRoot()
        let llama = findTool("llama-server")
            ?? (fm.isExecutableFile(atPath: ManagedPaths.bin.appendingPathComponent("llama-server").path)
                ? ManagedPaths.bin.appendingPathComponent("llama-server").path : nil)
        let hf = findTool("hf")
            ?? (fm.isExecutableFile(atPath: ManagedPaths.bin.appendingPathComponent("hf").path)
                ? ManagedPaths.bin.appendingPathComponent("hf").path : nil)
        let databaseStatus = Self.vericarryDatabaseStatus(at: ManagedPaths.databaseURL)
        var db: [String: Any] = [
            "path": ManagedPaths.databaseURL.path,
            "exists": databaseStatus.exists,
            "available": databaseStatus.available,
            "roots": databaseStatus.roots,
        ]
        if let version = databaseStatus.schemaVersion {
            db["schema_version"] = version
        }
        if let error = databaseStatus.error {
            db["error"] = error
        }
        let localb: String
        switch try? LOCALBHostRuntime.resolveOperational(
            hostDirectory: LOCALBHostRuntime.defaultHostDirectory()
        ) {
        case .operational: localb = "operational"
        case .notInitialized: localb = "not_initialized"
        default: localb = "unresolvable"
        }
        sendJSON(
            [
                "managed_root": root.path,
                "llama_server": llama ?? NSNull(),
                "hf": hf ?? NSNull(),
                "database": db,
                "localb": localb,
                // Latest row of the engine identity ledger. It rides the existing route
                // and permission bit (`.informationRead`): the ledger stays read-only.
                "engine_ledger": EngineIdentityLedger.latestRow() ?? NSNull(),
            ],
            status: 200,
            on: context.connection,
            context: context
        )
    }

    /// GET /v1/vericarry/roots — list registered external roots.
    func handleVericarryRootsRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        do {
            let rows = try Self.vericarryRegisteredRoots(at: ManagedPaths.databaseURL)
            sendJSON(
                ["roots": rows.map { [
                    "root_id": $0.rootID,
                    "category": $0.category,
                    "display_name": $0.displayName,
                    "locator_type": $0.locatorType,
                    "status": $0.status,
                ] }],
                status: 200,
                on: context.connection,
                context: context
            )
        } catch {
            sendJSON(
                ["error": "DATABASE_READ_FAILED", "detail": String(describing: error)],
                status: 503,
                on: context.connection,
                context: context
            )
        }
    }

    /// GET /v1/vericarry/is/status[?deep=1] — physical Information-Space carrier
    /// health: object store size, append-only index/dependency history, rows not
    /// yet addressed to an object, dangling references, and (with `deep=1`)
    /// per-object hash verification. Read-only and fail-closed: a database that
    /// cannot be read returns 503 instead of a healthy-looking empty report.
    func handleCarrierStatusRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        do {
            let arguments = try Self.informationStatusArguments(
                requestTarget: request.requestTarget)
            let result = try Self.runInfoStatus(
                arguments: arguments, databaseURL: ManagedPaths.databaseURL)
            sendJSON(result, status: 200, on: context.connection, context: context)
        } catch let error as InformationToolError {
            if case .invalidArguments = error {
                sendJSON(
                    ["error": "INVALID_REQUEST", "detail": String(describing: error)],
                    status: 400, on: context.connection, context: context)
            } else {
                sendJSON(
                    ["error": "CARRIER_UNREADABLE", "detail": String(describing: error)],
                    status: 503, on: context.connection, context: context)
            }
        } catch {
            sendJSON(
                ["error": "CARRIER_UNREADABLE", "detail": String(describing: error)],
                status: 503, on: context.connection, context: context)
        }
    }

    /// SQLite execution faults are 500, an unusable store 503, content-verification
    /// failures 409. Only a failure that actually says the stored bytes changed is a
    /// content conflict; any other DatabaseError (a missing row, a migration-phase
    /// refusal, a malformed payload) is a read failure 500 and must not be dressed as
    /// "the content is not what the address says".
    private func vericarryReadFailure(
        _ error: Error, contentCode: String, readCode: String
    ) -> (status: Int, body: [String: Any]) {
        if let dbError = error as? ESISDatabase.DatabaseError {
            switch dbError {
            case .executionFailure:
                return (500, ["error": readCode, "detail": "\(error)"])
            case .cannotOpen, .notADatabase:
                return (503, ["error": "DATABASE_UNAVAILABLE", "detail": "\(error)"])
            case .sql(let detail):
                let lower = detail.lowercased()
                let verificationFailure = lower.contains("byte/address mismatch")
                    || lower.contains("digest mismatch")
                    || lower.contains("not verifiable")
                if verificationFailure {
                    return (409, ["error": contentCode, "detail": "\(error)"])
                }
                return (500, ["error": readCode, "detail": "\(error)"])
            default:
                return (500, ["error": readCode, "detail": "\(error)"])
            }
        }
        return (500, ["error": readCode, "detail": "\(error)"])
    }

    private func vericarryQueryItem(_ request: HTTPRequest, _ name: String) -> String? {
        guard let url = URL(string: "http://x" + request.requestTarget),
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems
        else { return nil }
        return items.first(where: { $0.name == name })?.value
    }

    private func vericarryOptionalJSON(_ value: String?) -> Any {
        value ?? NSNull()
    }

    /// Text when the bytes are UTF-8, base64 otherwise — never lossy.
    private func vericarryPayloadFields(_ data: Data) -> [String: Any] {
        let size = data.count
        if let text = String(data: data, encoding: .utf8) {
            return ["encoding": "utf8", "payload": text, "payload_size": size]
        }
        return [
            "encoding": "base64", "payload": data.base64EncodedString(),
            "payload_size": size,
        ]
    }

    private func vericarryDependencyJSON(
        _ entry: ESISDatabase.DependencyEntry
    ) -> [String: Any] {
        [
            "dependency_id": entry.dependencyID,
            "content_address": entry.contentAddress,
            "revision": entry.revision,
            "reason": entry.reason,
            "recorded_at": entry.recordedAt,
            "append_order": entry.appendOrder,
        ]
    }

    /// GET /v1/vericarry/is/settlement?id=... — read a settled result back with its
    /// verified payload, producer bindings, validity, and dependency revisions.
    func handleVericarrySettle(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard let id = vericarryQueryItem(request, "id"), !id.isEmpty else {
            sendJSON(
                ["error": "INVALID_REQUEST", "detail": "expected id=<settlement_id>"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false, readOnly: true)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            guard let receipt = try db.settlementReceipt(id) else {
                sendJSON(
                    ["error": "SETTLEMENT_NOT_FOUND", "detail": id],
                    status: 404, on: context.connection, context: context)
                return
            }
            let requestedClientID = context.clientIdentityID ?? ESISDatabase.ownerNamespace
            let storedClientID = try db.settlementClientIdentityID(id)
            guard Self.settlementIsVisible(
                to: requestedClientID, storedClientIdentityID: storedClientID,
                settlementExists: try db.settlementRecordExists(id))
            else {
                sendJSON(["error": "SETTLEMENT_NOT_FOUND", "detail": id],
                         status: 404, on: context.connection, context: context)
                return
            }
            var body: [String: Any] = [
                "settlement_id": receipt.settlementID,
                "state_id": vericarryOptionalJSON(receipt.stateID),
                "payload_object_id": vericarryOptionalJSON(receipt.payloadObjectID),
                "payload_sha256": receipt.payloadSHA256,
                "schema_version": vericarryOptionalJSON(receipt.schemaVersion),
                "contract_version": vericarryOptionalJSON(receipt.contractVersion),
                "settled_at": vericarryOptionalJSON(receipt.settledAt),
                "validation_status": vericarryOptionalJSON(receipt.validationStatus),
                "validity": receipt.validity,
                "invalidated_at": vericarryOptionalJSON(receipt.invalidatedAt),
                "bindings": receipt.bindings,
                "dependencies": receipt.dependencies.map(vericarryDependencyJSON),
                "risk_notices": receipt.riskNotices.map { notice -> [String: Any] in
                    [
                        "code": notice.code,
                        "settlement_id": notice.settlementID,
                        "detail": notice.detail,
                    ]
                },
            ]
            body.merge(vericarryPayloadFields(receipt.payload)) { _, new in new }
            sendJSON(body, status: 200, on: context.connection, context: context)
        } catch {
            let failure = vericarryReadFailure(
                error, contentCode: "SETTLEMENT_PAYLOAD_UNVERIFIED",
                readCode: "SETTLEMENT_READ_FAILED")
            sendJSON(
                failure.body, status: failure.status,
                on: context.connection, context: context)
        }
    }

    /// GET /v1/vericarry/is/dependency?id=... — current revision plus full history.
    func handleVericarryDependency(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard let id = vericarryQueryItem(request, "id"), !id.isEmpty else {
            sendJSON(
                ["error": "INVALID_REQUEST", "detail": "expected id=<dependency_id>"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false, readOnly: true)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            let history = try db.dependencyHistory(id)
            guard let current = history.last else {
                sendJSON(
                    ["error": "DEPENDENCY_NOT_FOUND", "detail": id],
                    status: 404, on: context.connection, context: context)
                return
            }
            sendJSON(
                [
                    "dependency_id": id,
                    "current": vericarryDependencyJSON(current),
                    "history": history.map(vericarryDependencyJSON),
                ],
                status: 200, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": "DEPENDENCY_READ_FAILED", "detail": "\(error)"],
                status: 500, on: context.connection, context: context)
        }
    }

    /// GET /v1/vericarry/is/file?root_id=...&path=... — settled file content,
    /// read back through its content address.
    func handleVericarryFileRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard let rootID = vericarryQueryItem(request, "root_id"), !rootID.isEmpty,
            let path = vericarryQueryItem(request, "path"), !path.isEmpty
        else {
            sendJSON(
                ["error": "INVALID_REQUEST", "detail": "expected root_id=<id>&path=<relative>"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false, readOnly: true)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            guard let content = try db.carriedFileContent(
                rootID: rootID, relativePath: path)
            else {
                sendJSON(
                    ["error": "FILE_NOT_SETTLED", "detail": "\(rootID)/\(path)"],
                    status: 404, on: context.connection, context: context)
                return
            }
            var body: [String: Any] = [
                "root_id": content.rootID,
                "path": content.relativePath,
                "content_sha256": content.contentSHA256,
                "object_id": vericarryOptionalJSON(content.objectID),
                "settled_at": content.settledAt,
                "status": vericarryOptionalJSON(content.status),
            ]
            body.merge(vericarryPayloadFields(content.content)) { _, new in new }
            sendJSON(body, status: 200, on: context.connection, context: context)
        } catch {
            let failure = vericarryReadFailure(
                error, contentCode: "FILE_CONTENT_UNVERIFIED",
                readCode: "FILE_READ_FAILED")
            sendJSON(
                failure.body, status: failure.status,
                on: context.connection, context: context)
        }
    }

    /// GET /v1/vericarry/is/object?id=... — verify and return one stored object.
    /// The contract hands an Agent `?id=<item_id>`, and a search item's id for an
    /// object is `object:<sha256>`. The object table is keyed by the bare digest, so
    /// this door accepts both spellings: the item id an Agent already holds, and the
    /// digest an operator reads off a log. Only the `object:` prefix is stripped —
    /// a `turn:` / `note:` item has no object of its own and still refuses.
    static func objectIDArgument(_ raw: String) -> String {
        let prefix = "object:"
        return raw.hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : raw
    }

    func handleVericarryObjectRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard let raw = vericarryQueryItem(request, "id"), !raw.isEmpty else {
            sendJSON(
                ["error": "INVALID_REQUEST",
                 "detail": "expected id=<sha256> or id=object:<sha256>"],
                status: 400, on: context.connection, context: context)
            return
        }
        let id = Self.objectIDArgument(raw)
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false, readOnly: true)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            // Read the object and verify the very bytes that are handed out.
            // `objectRow` + `verifyObject` read the row twice: the row could
            // change between the two reads and the response would then carry
            // bytes its own `verified: true` did not verify.
            let content: Data
            do {
                content = try db.readObject(id)
            } catch ESISDatabase.DatabaseError.sql(let detail)
                where detail.lowercased().contains("missing object") {
                sendJSON(
                    ["error": "OBJECT_NOT_FOUND", "detail": id],
                    status: 404, on: context.connection, context: context)
                return
            } catch ESISDatabase.DatabaseError.sql(let detail)
                where detail.lowercased().contains("byte/address mismatch") {
                sendJSON(
                    ["error": "OBJECT_CORRUPT", "detail": id],
                    status: 409, on: context.connection, context: context)
                return
            }
            guard let row = try db.objectRow(id) else {
                sendJSON(
                    ["error": "OBJECT_NOT_FOUND", "detail": id],
                    status: 404, on: context.connection, context: context)
                return
            }
            // The address is the SHA-256 of the returned bytes; the row's own
            // object_id is the only thing that could have moved.
            guard row.objectID == id,
                  NativeSHA256.hexDigest(content) == id
            else {
                sendJSON(
                    ["error": "OBJECT_CORRUPT", "detail": id],
                    status: 409, on: context.connection, context: context)
                return
            }
            var body: [String: Any] = [
                "object_id": id,
                "created_order": row.createdOrder,
                "verified": true,
            ]
            body.merge(vericarryPayloadFields(content)) { _, new in new }
            sendJSON(body, status: 200, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": "OBJECT_READ_FAILED", "detail": "\(error)"],
                status: 500, on: context.connection, context: context)
        }
    }
}
