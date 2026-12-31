import Crypto
import Combine
import Foundation
import VeriCarryRuntimeContract

/// VeriCarry v2.1 Reference App.
///
/// This is the first product-shaped mapping of the frozen ES Contract
/// v1.0-amended. It deliberately avoids model inference and KV/cache fields:
/// the user operates an Execution State graph; Representation is opaque and
/// only its declared, versioned surface is displayed in diagnostics.

enum ESContract {
    static let version = "v1.0-amended"
    static let representationID = "R_Reference_v1"

    static let declaration = """
    Σ_R: ReferenceCheckpointV1
    C_R: canonical token-prefix array
    Inv_R: anchorHash = H(prefix); integrity checksum; model identity
    Rules_R: ρ_R1 anchor integrity · ρ_R2 prefix extension · \
    ρ_R3 record integrity
    INV-I ← ρ_R3 + model identity
    INV-P ← explicit position + ρ_R2
    INV-A ← ρ_R1
    INV-C ← continuation binding + ρ_R2
    """
}

enum ExecutionLifecycle: String, Codable {
    case active
    case saved
    case restored
    case discarded
}

struct ExecutionStateRecord: Identifiable, Codable, Hashable {
    let id: String
    let parentID: String?
    let modelIdentity: String
    let createdAt: Date

    var position: Int
    var continuationID: String
    var nextInput: String
    var anchor: String
    var prefix: [String]
    var lifecycle: ExecutionLifecycle
    var checkpointIDs: [UUID]
}

struct ExecutionCheckpoint: Identifiable, Codable, Hashable {
    let id: UUID
    let stateID: String
    let modelIdentity: String
    let position: Int
    let continuationID: String
    let nextInput: String
    let anchor: String
    let prefix: [String]
    let createdAt: Date
    let checksum: String
}

/// A native-authorized, settled Information-Space result committed to the durable
/// graph. It stores the canonical validated payload and its digest only — never
/// the raw model text — and can only be produced through the settlement authority.
struct SettlementReceipt: Identifiable, Codable, Hashable {
    let id: UUID
    let stateID: String
    let schemaVersion: String
    let payload: Data
    let payloadDigest: String
    let settledAt: Date
}

struct ExecutionGraphDocument: Codable, Hashable {
    var contractVersion = ESContract.version
    var representationID = ESContract.representationID
    var states: [ExecutionStateRecord] = []
    var checkpoints: [ExecutionCheckpoint] = []
    /// Optional for backward compatibility with pre-settlement graphs.
    var settlements: [SettlementReceipt]? = nil
}

enum ExecutionGraphError: Error, Equatable {
    case storeUnavailable(String)
    case invalidTransition(String)
    case invalidCheckpoint(String)
}

@MainActor
final class ExecutionStateGraphStore: ObservableObject {
    @Published private(set) var document = ExecutionGraphDocument()
    @Published private(set) var loadError: String?
    @Published var operationError: String?

    private let storeURL: URL
    private let dbURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    // MARK: - SQLite ES/IS authoritative store
    //
    // SQLite is the authoritative physical home for execution states, native
    // authorized settlements, and external file / agent-session indexes. Opening
    // is lazy and NON-FATAL: a corrupt or unwritable database is recorded in
    // `persistError` and NEVER silently overwritten (fail closed). The native
    // settlement gate has already refused unsafe values upstream, so this layer
    // only commits results that cleared that gate.
    private(set) var esis: ESISDatabase?
    private var esisOpenAttempted = false
    private var esisIdentity: String?
    private var didImportLegacy = false
    @Published private(set) var persistError: String?
    private var legacyJSONData: Data?

    var states: [ExecutionStateRecord] { document.states }
    var checkpoints: [ExecutionCheckpoint] { document.checkpoints }

    init(storeURL: URL = ExecutionStateGraphStore.defaultStoreURL(),
         dbURL: URL = ManagedPaths.databaseURL) {
        self.storeURL = storeURL
        self.dbURL = dbURL
        encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        decoder = JSONDecoder()

        // Legacy JSON is now ONLY a migration source: its bytes are captured, but
        // the file is never deleted or overwritten in place until a validated
        // hand-off to the authoritative store has provably covered it.
        if FileManager.default.fileExists(atPath: storeURL.path) {
            legacyJSONData = try? Data(contentsOf: storeURL)
        }

        // SQLite is the authoritative read store. Open it (importing any legacy
        // graph transactionally + validated) and rebuild the live graph FROM
        // SQLite — never from JSON — so the two can never drift apart.
        if let db = ensureESIS() {
            do {
                let g = try db.readGraph()
                let receipts = try db.readSettlementReceipts()
                document = Self.graphDocument(states: g.states, checkpoints: g.checkpoints,
                                              receipts: receipts)
                retireLegacyJSONIfNeeded(authoritativeIDs: g.states.map { $0.id })
            } catch {
                loadError = "无法从 SQLite 权威库加载执行图：\(error.localizedDescription)"
                document = ExecutionGraphDocument()
            }
        } else {
            // Fail-closed fallback: the authority is corrupt/unwritable. Serve the
            // read-only legacy JSON so the app still opens; never retire it here.
            loadLegacyJSONFallback()
        }
    }

    nonisolated static func defaultStoreURL() -> URL {
        // This store lives OUTSIDE the managed .vericarry root (Application Support), so
        // VERICARRY_HOME does not move it. Without an explicit hook, a test run rewrites the
        // operator's real reference graph - the second non-isolatable sink found in the
        // RC1 audit. The override is opt-in; the default location is unchanged.
        if let override = ProcessInfo.processInfo.environment["VERICARRY_STATE_GRAPH_STORE"],
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).standardizingPath)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("VeriCarry", isDirectory: true)
            .appendingPathComponent("StateGraph", isDirectory: true)
            .appendingPathComponent("reference-graph-v1.json")
    }

    func state(_ id: String?) -> ExecutionStateRecord? {
        states.first(where: { $0.id == id })
    }

    func children(of id: String) -> [ExecutionStateRecord] {
        states.filter { $0.parentID == id }
    }

    func checkpoints(for stateID: String) -> [ExecutionCheckpoint] {
        checkpoints.filter { $0.stateID == stateID }.sorted(by: { $0.createdAt > $1.createdAt })
    }

    func create() throws -> ExecutionStateRecord {
        try mutate { document in
            let id = Self.nextStateID(in: document.states)
            let state = ExecutionStateRecord(
                id: id,
                parentID: nil,
                modelIdentity: "reference-model",
                createdAt: Date(),
                position: 0,
                continuationID: UUID().uuidString,
                nextInput: "",
                anchor: Self.anchor([]),
                prefix: [],
                lifecycle: .active,
                checkpointIDs: []
            )
            document.states.append(state)
            return state
        }
    }

    @discardableResult
    func continueState(_ state: ExecutionStateRecord, input: String) throws -> ExecutionStateRecord {
        try mutate { document in
            guard let index = document.states.firstIndex(where: { $0.id == state.id }) else {
                throw ExecutionGraphError.invalidTransition("state not found")
            }
            guard document.states[index].lifecycle != .discarded else {
                throw ExecutionGraphError.invalidTransition("discarded state cannot continue")
            }
            guard !input.isEmpty else {
                throw ExecutionGraphError.invalidTransition("continuation input is empty")
            }

            var next = document.states[index]
            next.prefix.append(input)
            next.position += 1
            next.nextInput = input
            next.continuationID = UUID().uuidString
            next.anchor = Self.anchor(next.prefix)
            next.lifecycle = .active
            document.states[index] = next
            return next
        }
    }

    @discardableResult
    func save(_ state: ExecutionStateRecord) throws -> ExecutionCheckpoint {
        try mutate { document in
            guard let index = document.states.firstIndex(where: { $0.id == state.id }) else {
                throw ExecutionGraphError.invalidTransition("state not found")
            }
            guard document.states[index].lifecycle != .discarded else {
                throw ExecutionGraphError.invalidTransition("discarded state cannot save")
            }

            // save/checkpoint fixes the current closure into durable
            // representation; it does not create a new semantic state.
            let current = document.states[index]
            let checkpoint = ExecutionCheckpoint(
                id: UUID(),
                stateID: current.id,
                modelIdentity: current.modelIdentity,
                position: current.position,
                continuationID: current.continuationID,
                nextInput: current.nextInput,
                anchor: current.anchor,
                prefix: current.prefix,
                createdAt: Date(),
                checksum: Self.checksum(
                    stateID: current.id,
                    modelIdentity: current.modelIdentity,
                    position: current.position,
                    continuationID: current.continuationID,
                    nextInput: current.nextInput,
                    anchor: current.anchor,
                    prefix: current.prefix
                )
            )
            document.checkpoints.append(checkpoint)
            document.states[index].checkpointIDs.append(checkpoint.id)
            document.states[index].lifecycle = .saved
            return checkpoint
        }
    }

    @discardableResult
    func fork(_ parent: ExecutionStateRecord) throws -> ExecutionStateRecord {
        try mutate { document in
            // The supplied value is only an identity selector. Resolve the
            // authoritative parent from the current graph before checking its
            // lifecycle or copying any continuation fields: a stale caller
            // snapshot must not resurrect a discarded state as a new child.
            guard let authoritativeParent = document.states.first(where: {
                $0.id == parent.id
            }) else {
                throw ExecutionGraphError.invalidTransition("parent not found")
            }
            guard authoritativeParent.lifecycle != .discarded else {
                throw ExecutionGraphError.invalidTransition("discarded state cannot fork")
            }

            // A fork keeps the current parent closure untouched and materializes
            // the child at the same position, anchor, and continuation closure.
            let child = ExecutionStateRecord(
                id: Self.nextStateID(in: document.states),
                parentID: authoritativeParent.id,
                modelIdentity: authoritativeParent.modelIdentity,
                createdAt: Date(),
                position: authoritativeParent.position,
                continuationID: authoritativeParent.continuationID,
                nextInput: authoritativeParent.nextInput,
                anchor: authoritativeParent.anchor,
                prefix: authoritativeParent.prefix,
                lifecycle: .active,
                checkpointIDs: []
            )
            document.states.append(child)
            return child
        }
    }

    @discardableResult
    func restore(_ state: ExecutionStateRecord, checkpoint: ExecutionCheckpoint) throws -> ExecutionStateRecord {
        try Self.validate(checkpoint, for: state)

        return try mutate { document in
            guard let index = document.states.firstIndex(where: { $0.id == state.id }) else {
                throw ExecutionGraphError.invalidTransition("state not found")
            }
            guard document.states[index].lifecycle != .discarded else {
                throw ExecutionGraphError.invalidTransition("discarded state cannot restore")
            }
            guard document.checkpoints.contains(where: { $0.id == checkpoint.id }) else {
                throw ExecutionGraphError.invalidCheckpoint("checkpoint is not bound to this graph")
            }

            var restored = document.states[index]
            restored.position = checkpoint.position
            restored.continuationID = checkpoint.continuationID
            restored.nextInput = checkpoint.nextInput
            restored.anchor = checkpoint.anchor
            restored.prefix = checkpoint.prefix
            restored.lifecycle = .restored
            document.states[index] = restored
            return restored
        }
    }

    func discard(_ state: ExecutionStateRecord) throws {
        try mutate { document in
            guard let index = document.states.firstIndex(where: { $0.id == state.id }) else {
                throw ExecutionGraphError.invalidTransition("state not found")
            }
            guard document.states[index].lifecycle != .discarded else {
                throw ExecutionGraphError.invalidTransition("state is already discarded")
            }

            // Logical discard and durable release commit as one atomic graph
            // transition, preventing a discarded state with ghost checkpoints.
            let removed = Set(document.states[index].checkpointIDs)
            document.checkpoints.removeAll { removed.contains($0.id) }
            document.states[index].checkpointIDs = []
            document.states[index].lifecycle = .discarded
        }
    }

    func release(_ state: ExecutionStateRecord) throws {
        try mutate { document in
            guard let index = document.states.firstIndex(where: { $0.id == state.id }) else {
                throw ExecutionGraphError.invalidTransition("state not found")
            }

            // Release clears durable bindings only; it does not abolish the
            // logical state or invent a contract-external lifecycle.
            let removed = Set(document.states[index].checkpointIDs)
            document.checkpoints.removeAll { removed.contains($0.id) }
            document.states[index].checkpointIDs = []
            if document.states[index].lifecycle == .saved {
                document.states[index].lifecycle = .active
            }
        }
    }

    // MARK: - Native-authorized settlement (pre-settlement authority)

    /// Settle a producer's semantic result as a durable Information-Space record.
    ///
    /// `SettlementAuthority` (native, MLX-free) is the single gate: it runs
    /// BEFORE any `mutate`/`persist`, so a contract rejection — unknown constraint,
    /// missing binding, canonicalization failure, or digest/derivation mismatch —
    /// throws here and NOTHING is written. There is no Python fallback and no
    /// partially settled record. Only the canonical validated payload is committed.
    @discardableResult
    func settleValidatedResult(
        generatedText: String,
        contractJSON: Data,
        verifiedBindings: [String: NativeContractValue],
        boundToState state: ExecutionStateRecord
    ) throws -> SettlementAuthority.SettledResult {
        // The caller's value is only an identity selector. Resolve the live
        // snapshot from the current ES projection before writing anything, so a
        // stale SwiftUI value cannot mirror old continuation fields back into IS.
        guard let authoritativeState = document.states.first(where: { $0.id == state.id }) else {
            throw ExecutionGraphError.invalidTransition("state not found")
        }
        let settled = try SettlementAuthority.authorize(
            generatedText: generatedText,
            contractJSON: contractJSON,
            verifiedBindings: verifiedBindings
        )

        guard let db = ensureESIS() else {
            throw ExecutionGraphError.storeUnavailable(
                persistError ?? "ES/IS authoritative database unavailable")
        }
        let graphState = ESISDatabase.GraphState(
            id: authoritativeState.id,
            parentID: authoritativeState.parentID,
            modelIdentity: authoritativeState.modelIdentity,
            createdAt: authoritativeState.createdAt,
            position: authoritativeState.position,
            continuationID: authoritativeState.continuationID,
            nextInput: authoritativeState.nextInput,
            anchor: authoritativeState.anchor,
            prefix: authoritativeState.prefix,
            lifecycle: authoritativeState.lifecycle.rawValue,
            checkpointIDs: authoritativeState.checkpointIDs
        )

        // State mirror + native settlement rows share one SQLite transaction.
        // A trigger, FK, object/index, or commit failure rolls the entire write
        // back; the UI projection is not changed until COMMIT has succeeded.
        let settlementID: UUID
        do {
            settlementID = try db.recordNativeSettleExecState(
                settled, state: graphState)
        } catch {
            persistError = "结算未能写入 SQLite ES/IS：\(error.localizedDescription)"
            throw error
        }

        var updated = document
        let receipt = SettlementReceipt(
            id: settlementID,
            stateID: authoritativeState.id,
            schemaVersion: settled.schemaVersion,
            payload: settled.validatedPayload,
            payloadDigest: settled.payloadDigest,
            settledAt: settled.settledAt
        )
        updated.settlements = (updated.settlements ?? []) + [receipt]
        document = updated
        operationError = nil
        persistError = nil
        return settled
    }

    /// The declared result-contract for reference-state settlement.
    ///
    /// A single required `content` field is extracted from a `RESULT=` line and is
    /// constrained with `equals_binding` to commit to an Information-Space value
    /// (`next_input`) that is already persisted with the graph. It exercises the
    /// production-native constraint family only, so the gate never falls back to a
    /// Python validator, and an unknown/mismatched value refuses fail-closed.
    ///
    /// The default continuation contract is restatement-after-recovery:
    /// `equals_binding` to `next_input` commits the recovered value verbatim.
    /// Derivation is opened separately by supplying a task-level contract
    /// (carrying its own `contract_id`) to `settleContResult`; this
    /// constant stays the restatement default and is never silently swapped for a
    /// deriving contract.
    nonisolated static let referenceResultContractJSON: Data = Data("{\"schema_version\":\"vericarry.result-contract/v1\",\"contract_id\":\"vericarry.continuation.restatement\",\"fields\":{\"content\":{\"pattern\":\"^RESULT=(.+)$\",\"capture_group\":1,\"type\":\"string\",\"normalize\":\"trim\",\"nonempty\":true}},\"constraints\":[{\"kind\":\"equals_binding\",\"field\":\"content\",\"binding\":\"next_input\"}]}".utf8)

    /// Production settlement entry for a reference state.
    ///
    /// This is the real production caller of `settleValidatedResult` (and therefore
    /// of `SettlementAuthority` / `NativeProducerResultContractGate` / the
    /// authoritative SQLite commit). The producer's generated text is bound to the
    /// state's already-settled `nextInput` — an IS value persisted with the graph.
    /// If the generated content does not commit to that value, the native gate
    /// throws BEFORE `settleValidatedResult` mutates or writes anything, so the
    /// action is fail-closed end to end and produces no partially settled record.
    @discardableResult
    func settleProducerResult(
        generatedText: String,
        boundToState state: ExecutionStateRecord
    ) throws -> SettlementAuthority.SettledResult {
        // Never authorize against the value snapshot captured by a possibly
        // stale UI closure. The ES projection is the current in-process view of
        // the authoritative SQLite state.
        guard let authoritativeState = document.states.first(where: { $0.id == state.id }) else {
            throw ExecutionGraphError.invalidTransition("state not found")
        }
        let bindings: [String: NativeContractValue] = [
            "next_input": .string(authoritativeState.nextInput)
        ]
        return try settleValidatedResult(
            generatedText: generatedText,
            contractJSON: Self.referenceResultContractJSON,
            verifiedBindings: bindings,
            boundToState: authoritativeState
        )
    }

    /// Settle a producer result and its identity as ONE authoritative SQLite commit.
    /// Unlike the legacy non-identity overload, this path does not mutate the graph
    /// projection or issue a non-fatal SQLite write before the authoritative commit.
    @discardableResult
    func settleProducerResult(
        generatedText: String,
        boundToState state: ExecutionStateRecord,
        producerIdentity: SettlementIdentityBinding.Identity
    ) throws -> SettlementAuthority.SettledResult {
        let outcome = try settleProducerResultWithID(
            generatedText: generatedText,
            boundToState: state,
            producerIdentity: producerIdentity
        )
        return outcome.settled
    }

    /// Same native contract gate as the ordinary producer path, but with the
    /// authoritative transaction moved before any in-memory receipt mutation.
    /// The identity-bearing production path must throw on every authority write
    /// failure; a partially committed settlement is never reported as success.
    private func settleProducerResultWithID(
        generatedText: String,
        boundToState requestedState: ExecutionStateRecord,
        producerIdentity: SettlementIdentityBinding.Identity
    ) throws -> (settled: SettlementAuthority.SettledResult, settlementID: String) {
        guard let authoritativeState = document.states.first(where: { $0.id == requestedState.id }) else {
            throw ExecutionGraphError.invalidTransition("state not found")
        }

        let verifiedBindings: [String: NativeContractValue] = [
            "next_input": .string(authoritativeState.nextInput)
        ]
        let settled = try SettlementAuthority.authorize(
            generatedText: generatedText,
            contractJSON: Self.referenceResultContractJSON,
            verifiedBindings: verifiedBindings
        )

        guard let db = ensureESIS() else {
            throw ExecutionGraphError.storeUnavailable(
                persistError ?? "ES/IS authoritative database unavailable")
        }
        // One SQLite transaction creates the settlement, its native constraint
        // rows, and both producer identity bindings. The method returns the UUID
        // created by that transaction—never query the latest row for this state.
        let settlementUUID = try db.recordNativeSettleWithID(
            settled,
            stateID: authoritativeState.id,
            identity: producerIdentity
        )

        // Update only the in-memory projection AFTER the full authoritative commit.
        // SQLite is the source of truth and will reconstruct this receipt after a
        // restart; no second write is performed here.
        var updated = document
        let receipt = SettlementReceipt(
            id: settlementUUID,
            stateID: authoritativeState.id,
            schemaVersion: settled.schemaVersion,
            payload: settled.validatedPayload,
            payloadDigest: settled.payloadDigest,
            settledAt: settled.settledAt
        )
        updated.settlements = (updated.settlements ?? []) + [receipt]
        document = updated
        operationError = nil
        persistError = nil
        return (settled, settlementUUID.uuidString)
    }

    /// Result of a child settlement: the authoritative settlement id and the
    /// child Execution State it belongs to.
    struct ContinuationSettlementCommit: Sendable, Equatable {
        let settlementID: String
        let childStateID: String
        let riskNotices: [SettlementRiskNotice]
    }

    /// Settle a continuation's generated result as a NEW child Execution State.
    ///
    /// The bindings are the ones the pre-generation IS admission verified for
    /// THIS request — never re-derived from `nextInput`, which the graph may have
    /// mutated (`continueState`) after the parent settled. The native contract
    /// gate runs BEFORE anything is written, and the child state row (carrying
    /// the settled value as its durable `nextInput`), the settlement row, its
    /// constraint rows, the producer identity bindings and the
    /// `continuation-parent` dependency edge to the admission-verified parent
    /// settlement all commit in ONE SQLite transaction: a refusal leaves no
    /// child ES, and a store failure can never report a partial settlement as
    /// success. The dependency edge makes a later parent-source invalidation
    /// cascade to this child.
    ///
    /// `contractJSON` is the task-level result contract that authorizes THIS
    /// settlement. It defaults to the restatement contract (commit the recovered
    /// value verbatim); a caller may supply a versioned deriving contract (its own
    /// `contract_id`) to settle a NEW value computed from the verified input. The
    /// derivation still depends on the admission-verified parent through the same
    /// `continuation-parent` edge, and the supplied contract's id/version/digest
    /// are recorded on the settlement row. The gate validates the contract BEFORE
    /// any write, so a deriving contract that rejects leaves zero rows.
    @discardableResult
    func settleContResult(
        generatedText: String,
        parentStateID: String,
        parentSettlementID: String,
        childStateID: String,
        verifiedBindings: [String: NativeContractValue],
        contractJSON: Data = ExecutionStateGraphStore.referenceResultContractJSON,
        producerIdentity: SettlementIdentityBinding.Identity
    ) throws -> ContinuationSettlementCommit {
        guard let parent = document.states.first(where: { $0.id == parentStateID }) else {
            throw ExecutionGraphError.invalidTransition("continuation parent state not found")
        }
        guard parent.lifecycle != .discarded else {
            throw ExecutionGraphError.invalidTransition("discarded state cannot be continued")
        }
        guard !document.states.contains(where: { $0.id == childStateID }) else {
            throw ExecutionGraphError.invalidTransition("continuation child state already exists")
        }

        let settled = try SettlementAuthority.authorize(
            generatedText: generatedText,
            contractJSON: contractJSON,
            verifiedBindings: verifiedBindings
        )

        guard let db = ensureESIS() else {
            throw ExecutionGraphError.storeUnavailable(
                persistError ?? "ES/IS authoritative database unavailable")
        }
        let createdAt = Date()
        let child = ESISDatabase.ChildExecutionState(
            id: childStateID,
            parentID: parent.id,
            modelIdentity: parent.modelIdentity,
            position: parent.position + 1,
            continuationID: UUID().uuidString,
            anchor: settled.payloadDigest,
            createdAt: createdAt,
            nextInput: Self.settledContent(settled)
        )
        // One transaction: child ES + settlement + constraint rows + producer
        // identity bindings + the continuation-parent dependency edge. The
        // method returns only after all of it committed.
        let settlementWrite = try db.recordNativeSettleWithIDAndAdv(
            settled,
            stateID: childStateID,
            identity: producerIdentity,
            childState: child,
            advancement: nil,
            settlementDependencies: [
                .init(settlementID: parentSettlementID, kind: "continuation-parent")
            ]
        )
        let settlementUUID = settlementWrite.settlementID

        // Update ONLY the in-memory projection, and only after the whole
        // authoritative commit. SQLite is the source of truth.
        var updated = document
        updated.states.append(ExecutionStateRecord(
            id: childStateID,
            parentID: parent.id,
            modelIdentity: parent.modelIdentity,
            createdAt: createdAt,
            position: child.position,
            continuationID: child.continuationID,
            nextInput: Self.settledContent(settled),
            anchor: child.anchor,
            prefix: parent.prefix,
            lifecycle: .active,
            checkpointIDs: []))
        updated.settlements = (updated.settlements ?? []) + [SettlementReceipt(
            id: settlementUUID,
            stateID: childStateID,
            schemaVersion: settled.schemaVersion,
            payload: settled.validatedPayload,
            payloadDigest: settled.payloadDigest,
            settledAt: settled.settledAt)]
        document = updated
        operationError = nil
        persistError = nil
        return ContinuationSettlementCommit(
            settlementID: settlementUUID.uuidString,
            childStateID: childStateID,
            riskNotices: settlementWrite.riskNotices
        )
    }

    /// The semantic value carried by a native-authorized payload, read the same
    /// way the admission authority reads it back.
    static func settledContent(_ settled: SettlementAuthority.SettledResult) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: settled.validatedPayload)
                as? [String: Any] else { return "" }
        if let direct = obj["content"] as? String { return direct }
        if let values = obj["values"] as? [String: Any],
           let value = values["content"] as? String { return value }
        return ""
    }

    /// The IS admission (recovery) edge for a continuation, driven through the
    /// product's authoritative store. It calls the native `ISAdmission`
    /// authority against the store's SQLite IS: a settled value is returned with
    /// `verifiedBindings` unless the record is missing or the value is empty.
    /// Payload drift, freshness and lineage findings are risk notices (R-42),
    /// not refusals. Producer model/tokenizer identity remains provenance
    /// for semantic reuse; the physical KV bind site enforces exact identity when
    /// it considers restoring a producer's KV representation.
    func admitCont(
        stateID: String,
        consumer: SettlementIdentityBinding.Identity
    ) throws -> ISAdmission.Admitted {
        guard let db = ensureESIS() else {
            throw ExecutionGraphError.storeUnavailable(persistError ?? "ES/IS authority unavailable")
        }
        return try ISAdmission.admit(
            db: db, stateID: stateID, consumer: consumer)
    }

    /// Stage B consumption edge: one authoritative transaction consumes an
    /// explicitly named settlement into a fresh Execution State. Validity,
    /// dependency closure, identity, contract terms and the canonical input are
    /// all re-verified inside that transaction; no model is invoked.
    func consumeSettle(
        _ request: SettlementConsumption.Request
    ) throws -> SettlementConsumption.Outcome {
        guard let db = ensureESIS() else {
            throw ExecutionGraphError.storeUnavailable(persistError ?? "ES/IS authority unavailable")
        }
        return try SettlementConsumption.consume(db: db, request: request)
    }

    // MARK: - Authoritative SQLite commit + legacy migration

    /// Lazily open the authoritative SQLite store, run schema migrations, and on
    /// first open transactionally migrate any pre-existing JSON reference graph
    /// (validated row-by-row inside `importLegacyGraph`, rolled back on mismatch).
    private func ensureESIS() -> ESISDatabase? {
        let identity = ESISDatabase.storeFileIdentity(at: dbURL)
        if esisOpenAttempted {
            // A generation swap (`isrefine finish`) renames a new file onto the
            // live path: a handle opened earlier keeps the old inode (now the
            // backup), so every write would land there instead of the store
            // the host reads next. Reopen when the path moved to a new file;
            // an unopened store (esis nil) stays failed-closed as before.
            guard let current = esis, let resolved = identity,
                  resolved != esisIdentity else { return esis }
            current.close()
            self.esis = nil
            esisOpenAttempted = false
            esisIdentity = nil
        }
        esisOpenAttempted = true
        do {
            let db = try ESISDatabase(url: dbURL)
            try db.runMigrations()
            if (try db.count("execution_states")) == 0,
               let legacy = legacyJSONData,
               !(try JSONDecoder().decode(ExecutionGraphDocument.self, from: legacy)).states.isEmpty {
                _ = try db.importLegacyGraph(jsonData: legacy, sourceLabel: storeURL.lastPathComponent)
                didImportLegacy = true
            }
            esis = db
            esisIdentity = ESISDatabase.storeFileIdentity(at: dbURL)
            persistError = nil
        } catch {
            // Fail closed: never overwrite an unreadable / unwritable authority.
            esis = nil
            persistError = "SQLite ES/IS 不可用：\(error.localizedDescription)"
        }
        return esis
    }

    // MARK: - Atomic transition helper

    private func mutate<T>(_ change: (inout ExecutionGraphDocument) throws -> T) throws -> T {
        if let loadError {
            throw ExecutionGraphError.storeUnavailable(loadError)
        }

        var next = document
        let result = try change(&next)
        try persist(next)
        document = next
        operationError = nil
        return result
    }

    private func persist(_ document: ExecutionGraphDocument) throws {
        // SQLite is the authoritative graph store. The legacy JSON file is a
        // read-only migration source, never a fallback write authority.
        guard let db = ensureESIS() else {
            let detail = persistError ?? "SQLite ES/IS authoritative database unavailable"
            throw ExecutionGraphError.storeUnavailable(detail)
        }

        do {
            let states = document.states.map {
                ESISDatabase.GraphState(
                    id: $0.id, parentID: $0.parentID, modelIdentity: $0.modelIdentity,
                    createdAt: $0.createdAt, position: $0.position,
                    continuationID: $0.continuationID, nextInput: $0.nextInput,
                    anchor: $0.anchor, prefix: $0.prefix, lifecycle: $0.lifecycle.rawValue,
                    checkpointIDs: $0.checkpointIDs)
            }
            let cps = document.checkpoints.map {
                ESISDatabase.GraphCheckpoint(
                    id: $0.id, stateID: $0.stateID, modelIdentity: $0.modelIdentity,
                    position: $0.position, continuationID: $0.continuationID,
                    nextInput: $0.nextInput, anchor: $0.anchor, prefix: $0.prefix,
                    createdAt: $0.createdAt, checksum: $0.checksum)
            }
            try db.writeGraph(states: states, checkpoints: cps)
            persistError = nil
            retireLegacyJSONIfNeeded(authoritativeIDs: document.states.map { $0.id })
        } catch {
            let detail = "执行图未能写入 SQLite 权威库：\(error.localizedDescription)"
            persistError = detail
            // Do not publish a JSON-only mutation: the next launch rebuilds
            // from SQLite and would otherwise silently discard this success.
            throw ExecutionGraphError.storeUnavailable(detail)
        }
    }

    // MARK: - SQLite <-> document mapping and safe JSON retirement

    /// Rebuild the app's working document from authoritative SQLite rows.
    private static func graphDocument(
        states: [ESISDatabase.GraphState],
        checkpoints: [ESISDatabase.GraphCheckpoint],
        receipts: [ESISDatabase.SettlementReceiptRow]
    ) -> ExecutionGraphDocument {
        var doc = ExecutionGraphDocument()
        doc.states = states.map {
            ExecutionStateRecord(
                id: $0.id, parentID: $0.parentID, modelIdentity: $0.modelIdentity,
                createdAt: $0.createdAt, position: $0.position,
                continuationID: $0.continuationID, nextInput: $0.nextInput,
                anchor: $0.anchor, prefix: $0.prefix,
                // readGraph validates the persisted enum; retain a fail-closed fallback.
                lifecycle: ExecutionLifecycle(rawValue: $0.lifecycle) ?? .discarded,
                checkpointIDs: $0.checkpointIDs)
        }
        doc.checkpoints = checkpoints.map {
            ExecutionCheckpoint(
                id: $0.id, stateID: $0.stateID, modelIdentity: $0.modelIdentity,
                position: $0.position, continuationID: $0.continuationID,
                nextInput: $0.nextInput, anchor: $0.anchor, prefix: $0.prefix,
                createdAt: $0.createdAt, checksum: $0.checksum)
        }
        for receipt in receipts where !receipt.payloadDigestMatches {
            RuntimeTraceLogger.shared.trace(
                "[IS_RISK] code=payload_digest_mismatch "
                    + "settlement=\(RuntimeTraceLogger.short(receipt.id.uuidString)) "
                    + "source=readSettlementReceipts")
        }
        doc.settlements = receipts.map {
            SettlementReceipt(
                id: $0.id, stateID: $0.stateID, schemaVersion: $0.schemaVersion,
                payload: $0.payload, payloadDigest: $0.payloadDigest, settledAt: $0.settledAt)
        }
        return doc
    }

    /// Retire the legacy JSON only when it is PROVABLY covered by the authority:
    /// it was just imported, it holds no live states, or every one of its state ids
    /// already exists in SQLite. Otherwise the file is preserved untouched (SQLite
    /// still wins every read), so a validated hand-off can never lose data. The
    /// retirement itself is a rename that PRESERVES bytes — never a delete or an
    /// in-place overwrite.
    private func retireLegacyJSONIfNeeded(authoritativeIDs: [String]) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: storeURL.path), let raw = legacyJSONData else { return }
        let legacyStates = (try? decoder.decode(ExecutionGraphDocument.self, from: raw))?.states ?? []
        let covered = legacyStates.isEmpty
            || didImportLegacy
            || Set(legacyStates.map { $0.id }).isSubset(of: Set(authoritativeIDs))
        guard covered else { return }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let sidecar = storeURL.appendingPathExtension("migrated-\(stamp)")
        try? fm.moveItem(at: storeURL, to: sidecar)
        legacyJSONData = nil
    }

    /// Fail-closed read of the legacy JSON when the authority is unavailable.
    private func loadLegacyJSONFallback() {
        guard let raw = legacyJSONData else { return }
        do {
            let decoded = try decoder.decode(ExecutionGraphDocument.self, from: raw)
            guard decoded.contractVersion == ESContract.version else {
                throw ExecutionGraphError.invalidCheckpoint("contract version mismatch")
            }
            document = decoded
        } catch {
            loadError = "无法加载持久图：\(error.localizedDescription)"
            document = ExecutionGraphDocument()
        }
    }

    // MARK: - Representation rules

    static func anchor(_ prefix: [String]) -> String {
        hash(prefix.joined(separator: "\u{1F}"))
    }

    static func checksum(
        stateID: String,
        modelIdentity: String,
        position: Int,
        continuationID: String,
        nextInput: String,
        anchor: String,
        prefix: [String]
    ) -> String {
        let payload = [
            stateID,
            modelIdentity,
            String(position),
            continuationID,
            nextInput,
            anchor,
            prefix.joined(separator: "\u{1F}"),
        ].joined(separator: "\u{1E}")
        return "sha256-" + hash(payload)
    }

    static func validate(_ checkpoint: ExecutionCheckpoint, for state: ExecutionStateRecord) throws {
        guard checkpoint.stateID == state.id else {
            throw ExecutionGraphError.invalidCheckpoint("checkpoint belongs to another state")
        }
        guard checkpoint.modelIdentity == state.modelIdentity else {
            throw ExecutionGraphError.invalidCheckpoint("model identity mismatch")
        }
        guard checkpoint.anchor == anchor(checkpoint.prefix) else {
            throw ExecutionGraphError.invalidCheckpoint("anchor integrity failure")
        }
        let expected = checksum(
            stateID: checkpoint.stateID,
            modelIdentity: checkpoint.modelIdentity,
            position: checkpoint.position,
            continuationID: checkpoint.continuationID,
            nextInput: checkpoint.nextInput,
            anchor: checkpoint.anchor,
            prefix: checkpoint.prefix
        )
        guard checkpoint.checksum == expected else {
            throw ExecutionGraphError.invalidCheckpoint("record integrity failure")
        }
    }

    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func nextStateID(in states: [ExecutionStateRecord]) -> String {
        let used = Set(states.map(\.id))
        var index = states.count + 1
        while true {
            let id = String(format: "S-%04d", index)
            if !used.contains(id) { return id }
            index += 1
        }
    }
}
