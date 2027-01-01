import Foundation
#if canImport(Security)
import Security
#endif
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension Notification.Name {
    /// Posted after a round records a turn index, so the menu can show the ledger
    /// without polling the database.
    static let vericarryTurnRecorded = Notification.Name("VeriCarryTurnRecorded")
}

/// The IS/ES tool layer the HTTP routes call: search, status, roots, settlement,
/// reuse, chat rounds, notes and brief paging. It holds no transport of its own —
/// `/v1/vericarry/*` is the only way in since the MCP door closed (2026-12-12) —
/// and no second database, retrieval path or settlement authority: every tool
/// calls `ESISDatabase` / `InformationLoop`, so an agent sees exactly the
/// information space the local model executes against.
extension HTTPServer {

    enum InformationToolError: Error, CustomStringConvertible {
        case invalidArguments(String)
        case unknownTool(String)

        var description: String {
            switch self {
            case .invalidArguments(let detail):
                return "invalid arguments: \(detail)"
            case .unknownTool(let name):
                return "unknown tool: \(name)"
            }
        }
    }

    struct ClientCredential {
        let token: String
        /// SHA-256 bearer digest; this is the stable ES/IS client_id.
        var digest: String
    }

    /// Issue a Client credential through the local management plane.
    /// Only the digest is persisted; the token is returned exactly once.
    static func issueClientCredential(databaseURL: URL = ManagedPaths.databaseURL) throws -> ClientCredential {
        #if canImport(Security)
        var random = Data(count: 32)
        let status = random.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw InformationToolError.invalidArguments("could not generate a secure Client credential")
        }
        #else
        // No Keychain CSPRNG off Apple; UInt8.random draws from the platform
        // CSPRNG (getrandom / BCryptGenRandom) and keeps the same 32 bytes.
        let random = Data((0..<32).map { _ in UInt8.random(in: UInt8.min...UInt8.max) })
        #endif
        let token = random.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let digest = SettlementIdentityBinding.digest(token)
        let db = try openESISDatabase(databaseURL)
        defer { db.close() }
        try db.registerClientIdentity(digest)
        return ClientCredential(token: token, digest: digest)
    }

    /// Resolve the shared API/MCP ingress identity. The actual peer endpoint
    /// and trusted TLS state decide remote identity; MCP metadata cannot.
    static func resolveHTTPClientIdentity(
        authorizationHeader: String?,
        isLoopbackPeer: Bool,
        isTLS: Bool,
        databaseURL: URL = ManagedPaths.databaseURL
    ) throws -> String {
        // The peer address does not decide authority; the credential does.
        // A loopback caller that presents no credential is the owner (local
        // tools, the app's own HTTP surface). A loopback caller that presents
        // a Client token is that Client: a relay — the bridge forwarding for an
        // external agent — must not inherit owner authority by being local.
        let presented: (scheme: String, token: String)? = {
            guard let header = authorizationHeader,
                  let separator = header.firstIndex(of: " ")
            else { return nil }
            return (String(header[..<separator]), String(header[header.index(after: separator)...]))
        }()
        if isLoopbackPeer, presented == nil { return ESISDatabase.ownerNamespace }
        guard isTLS || isLoopbackPeer else { throw HTTPServerError.clientTransportNotTrusted }
        guard let presented,
              presented.scheme.caseInsensitiveCompare("Bearer") == .orderedSame
        else { throw HTTPServerError.clientAuthenticationRequired }
        // Every OpenAI-compatible client requires an API-key field, so a local one
        // usually sends a placeholder ("nokey", "sk-local", …). A loopback peer
        // that sends no credential is already the owner; a placeholder is that same
        // caller with the field filled in, and refusing it only makes the client
        // unusable. A well-formed Client token is still a credential: if it is not
        // registered, the request fails closed below rather than becoming owner.
        let looksLikeClientToken =
            presented.token.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
        if isLoopbackPeer, !looksLikeClientToken { return ESISDatabase.ownerNamespace }
        guard looksLikeClientToken else { throw HTTPServerError.clientAuthenticationRequired }
        let token = presented.token
        let clientID = SettlementIdentityBinding.digest(token)
        let db = try openESISDatabase(databaseURL)
        defer { db.close() }
        guard try db.isActiveClientIdentity(clientID) else {
            throw HTTPServerError.clientCredentialRejected
        }
        return clientID
    }

    /// API and MCP Agent sessions use one stable digest namespace. Owner IDs
    /// remain byte-identical; already-scoped sessions are never prefixed twice.
    static func scopedClientSessionID(_ sessionID: String, clientIdentityID: String) -> String {
        guard clientIdentityID != ESISDatabase.ownerNamespace else { return sessionID }
        let prefix = "mcp-\(clientIdentityID)-"
        return sessionID.hasPrefix(prefix) ? sessionID : prefix + sessionID
    }

    /// The name a round is filed under when its writer names no session. A
    /// session scopes retrieval; it is not a credential, so its absence must
    /// not refuse the write. One name per authenticated identity keeps turns
    /// countable, and the reply carries it so the client can pass it back.
    static func derivedSessionID(clientIdentityID: String?) -> String {
        guard let clientIdentityID,
              clientIdentityID != ESISDatabase.ownerNamespace else {
            return "rounds-owner"
        }
        return "rounds-" + clientIdentityID.prefix(8)
    }

    /// One ownership rule for HTTP and MCP settlement reads/declarations.
    /// First-party Owner may still read legacy records whose identity column is
    /// NULL; external Clients never inherit that compatibility exception.
    static func settlementIsVisible(
        to requestedClientIdentityID: String?,
        storedClientIdentityID: String?,
        settlementExists: Bool
    ) -> Bool {
        // A missing identifier and an existing legacy NULL-identity row both
        // have a nil stored identity. Never let the Owner exception turn the
        // former into an existence oracle.
        guard settlementExists else { return false }
        // Production resolves the requester identity at the HTTP ingress, so a
        // nil requester only occurs for internal/test callers; nil keeps the
        // historical "visible to all" meaning for them.
        guard let requestedClientIdentityID else { return true }
        return storedClientIdentityID == requestedClientIdentityID
            || (requestedClientIdentityID == ESISDatabase.ownerNamespace
                && storedClientIdentityID == nil)
    }

    /// In-process/built-in MCP calls are first-party owner operations by default.
    /// Local loopback calls use owner; remote network calls supply the authenticated bearer digest.
    static func runInfoTool(
        name: String, arguments: [String: Any],
        databaseURL: URL = ManagedPaths.databaseURL,
        clientIdentityID: String? = ESISDatabase.ownerNamespace
    ) throws -> [String: Any] {
        switch name {
        case "vericarry_is_search", "vericarry_external_research",
            "vericarry_is_status", "vericarry_roots_list", "vericarry_root_register",
            "vericarry_is_reconcile", "vericarry_is_settlement":
            return try Self.runInfoReadTool(
                name: name, arguments: arguments,
                databaseURL: databaseURL, clientIdentityID: clientIdentityID)

        case "vericarry_is_declare_reuse", "vericarry_es_consume", "vericarry_es_settle":
            return try Self.runInfoSettleTool(
                name: name, arguments: arguments,
                databaseURL: databaseURL, clientIdentityID: clientIdentityID)

        case "vericarry_project_brief", "vericarry_topic", "vericarry_project_note":
            return try Self.runProjectNoteTool(
                name: name, arguments: arguments,
                databaseURL: databaseURL, clientIdentityID: clientIdentityID)

        case "vericarry_chat_round", "vericarry_chat_correct":
            return try Self.runChatTool(
                name: name, arguments: arguments,
                databaseURL: databaseURL, clientIdentityID: clientIdentityID)

        default:
            throw InformationToolError.unknownTool(name)
        }
    }

    // MARK: - Reuse declaration: three entrances, one door

    /// Declare the reuse terms of one settled result. Three entrances — the MCP
    /// tool `vericarry_is_declare_reuse`, the HTTP route
    /// `POST /v1/vericarry/is/declare-reuse`, and `reuse_contract` carried on
    /// `vericarry_es_settle` — all land here, so what counts as a declaration
    /// cannot drift between doors. Terms are required, never defaulted:
    /// reusability is a declared property of the settled result, so an unstated
    /// term is a refusal rather than a guess. `settlementID` and `defaultQuery`
    /// are the settle path's inline shape — the settlement it just wrote, and
    /// the query the result was produced for.
    @discardableResult
    static func declareReuseContract(
        _ db: ESISDatabase,
        from terms: [String: Any],
        settlementID: String? = nil,
        defaultQuery: String? = nil
    ) throws -> ESISDatabase.SettlementReuseDeclaration {
        let declaredSettlementID = try strictOptionalString(terms, "settlement_id")
        let target = settlementID ?? declaredSettlementID ?? ""
        guard !target.isEmpty else {
            throw InformationToolError.invalidArguments("settlement_id is required")
        }
        let query = (try strictOptionalString(terms, "query")) ?? defaultQuery ?? ""
        guard !query.isEmpty else {
            throw InformationToolError.invalidArguments(
                "query is required: the canonical input basis is part of the declaration")
        }
        return try db.declareSettlementReuseContract(
            settlementID: target,
            contractID: try requiredString(terms, "contract_id"),
            demandClass: try requiredString(terms, "demand_class"),
            contractVersion: try requiredString(terms, "contract_version"),
            query: query,
            rootIDs: try strictOptionalStringArray(terms, "root_ids"),
            extractField: (try strictOptionalString(terms, "extract_field"))
                ?? SettlementConsumption.Contract.defaultExtractField)
    }

    /// The reply reports the terms as committed, not as requested: the canonical
    /// digest is computed by the library inside its own write transaction.
    static func reuseContractReply(
        _ declaration: ESISDatabase.SettlementReuseDeclaration
    ) -> [String: Any] {
        [
            "settlement_id": declaration.settlementID,
            "contract_id": declaration.contractID,
            "demand_class": declaration.demandClass,
            "contract_version": declaration.contractVersion,
            "query": declaration.query,
            "root_ids": declaration.rootIDs,
            "canonical_digest": declaration.canonicalDigest,
            "extract_field": declaration.extractField,
            "declared_at": declaration.declaredAt,
        ]
    }

    /// Stopwatch: `InformationLoop` stage readings per-request, never cross-request.
    final class ISPhaseMarks: @unchecked Sendable {
        var items: [String] = []
    }

    /// A store this process confirmed at the head schema, pinned to the file
    /// it was confirmed on (inode number), the version it reported and when
    /// that confirmation was last checked against the file.
    private struct MigratedStore: Equatable {
        let fileNumber: UInt64
        let headVersion: Int
        let verifiedAt: Date
    }

    /// What the stat says about the file at the store's path. The inode alone
    /// is not an identity: after an unlink the kernel may hand the same number
    /// to the next file created there (Linux does), so a fresh store would
    /// inherit the confirmation of the file it replaced — and a store that was
    /// never migrated would be handed out as confirmed. Two extra facts keep
    /// them apart: the file must already exist before this open creates it,
    /// and it must be non-empty (a confirmed store has been written to).
    private struct StoreFile: Equatable {
        let number: UInt64
        let size: UInt64
    }

    /// Stores this process already brought to the head schema, keyed by path.
    /// Every tool request calls `openESISDatabase`, and the migration pass
    /// takes a process-wide lock; a store whose file is still the one already
    /// migrated and whose confirmation is inside `migratedStoreRecheckInterval`
    /// needs neither the lock, the pass, nor a probe query. After the window a
    /// store that still reports the confirmed version with its freelist under
    /// the vacuum threshold is re-confirmed without the lock; a file replaced
    /// in place (new inode), upgraded behind our back (new version) or grown
    /// past the freelist threshold goes through `runMigrations` again.
    private static let migratedStores = Locked<[String: MigratedStore]>([:])

    /// How long a confirmed store is trusted before the probe queries run
    /// again. Every tool request opens the store; without a window the hit path
    /// ran the schema-version and freelist probes on every request. An inode
    /// change (a different file at the same path) is still noticed at once by
    /// the stat that does not need the window. The value lives behind `Locked`
    /// so a test that shortens the window while other requests open stores
    /// cannot race the read path.
    private static let recheckInterval = Locked<TimeInterval>(5)
    static var migratedStoreRecheckInterval: TimeInterval {
        get { recheckInterval.value }
        set { recheckInterval.set(newValue) }
    }

    private static func databaseFile(_ url: URL) -> StoreFile? {
        guard let attributes = try? FileManager.default.attributesOfItem(
            atPath: url.path),
            let number = attributes[.systemFileNumber] as? NSNumber,
            let size = attributes[.size] as? NSNumber
        else { return nil }
        return StoreFile(number: number.uint64Value, size: size.uint64Value)
    }

    static func openESISDatabase(_ url: URL) throws -> ESISDatabase {
        // Stat before opening: when the path has no file yet, `createIfNeeded`
        // makes a fresh one, and no cached confirmation can describe it even if
        // the kernel reuses the replaced file's inode for it.
        let fileBefore = databaseFile(url)
        let db = try ESISDatabase(url: url, createIfNeeded: true)
        let key = url.standardizedFileURL.path
        let file = databaseFile(url)
        if let before = fileBefore, let file, before.number == file.number,
           let cached = migratedStores.value[key],
           cached.fileNumber == file.number, file.size > 0 {
            // Inside the window the confirmation stands: no probe query per
            // request. After it (or on a replaced file) both probes run again.
            if cached.verifiedAt.addingTimeInterval(Self.migratedStoreRecheckInterval)
                > Date() {
                return db
            }
            if let head = try? db.schemaVersion(), head == cached.headVersion,
               let freedPages = try? db.freelistCount(),
               freedPages <= ESISDatabase.vacuumFreelistThreshold {
                // The freelist still gets its cheap look: a VACUUM that failed on
                // the migrating open (another connection held the file) is retried
                // here, and a store that freed pages later is still reclaimed.
                // A read that fails is not trusted: fall through to runMigrations.
                migratedStores.mutate {
                    $0[key] = MigratedStore(
                        fileNumber: file.number, headVersion: cached.headVersion,
                        verifiedAt: Date())
                }
                return db
            }
        }
        try db.runMigrations()
        if let file = databaseFile(url),
           let headVersion = try? db.schemaVersion() {
            migratedStores.mutate {
                $0[key] = MigratedStore(
                    fileNumber: file.number, headVersion: headVersion, verifiedAt: Date())
            }
        }
        return db
    }
}
