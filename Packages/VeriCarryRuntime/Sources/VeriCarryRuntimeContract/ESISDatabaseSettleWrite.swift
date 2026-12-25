import Foundation
import CSQLite

extension ESISDatabase {
    /// Hard ceiling on how many dependencies one settlement submission may
    /// declare. Every declared dependency is object-checked, appended to the
    /// dependency ledger as its own revision, and (for settlement edges) given
    /// its own edge row inside the one write transaction, so an unbounded list
    /// turns a single request into unbounded work proportional to its count.
    /// Over the ceiling is refused, never truncated: silently dropping a
    /// declared source would weaken the provenance the settlement claims.
    public static let maximumSettlementDependencies = 256

    // MARK: - Execution state write

    /// A child Execution State recorded in the SAME authoritative transaction as
    /// its settlement (continuation path). Fields mirror `recordExecutionState`.
    public struct ChildExecutionState: Sendable {
        public let id: String
        public let parentID: String?
        public let modelIdentity: String
        public let position: Int
        public let continuationID: String
        public let anchor: String
        public let createdAt: Date
        /// Durable continuation payload. A child state that survives a restart
        /// must carry the input its successor will resume from, otherwise the
        /// graph round-trips without the settlement it was created for.
        public let nextInput: String?
        public let prefixJSON: String?
        public let branchID: String?

        public init(id: String, parentID: String?, modelIdentity: String,
                    position: Int, continuationID: String, anchor: String,
                    createdAt: Date, nextInput: String? = nil,
                    prefixJSON: String? = nil, branchID: String? = nil) {
            self.id = id
            self.parentID = parentID
            self.modelIdentity = modelIdentity
            self.position = position
            self.continuationID = continuationID
            self.anchor = anchor
            self.createdAt = createdAt
            self.nextInput = nextInput
            self.prefixJSON = prefixJSON
            self.branchID = branchID
        }
    }

    func executionStateBranchID(_ stateID: String) throws -> String? {
        let stmt = try prepare("SELECT branch_id FROM execution_states WHERE state_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, stateID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    func settleExecStateBranchID(_ settlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT e.branch_id
          FROM settlements s
          JOIN execution_states e ON e.state_id=s.state_id
         WHERE s.settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Upsert an execution state into the authoritative store. Used by the app to
    /// mirror its execution graph into SQLite and to satisfy settlement FKs.
    public func recordExecutionState(id: String, parentID: String?, modelIdentity: String,
                                     tokenizerIdentity: String? = nil,
                                     graphManaged: Bool = true,
                                     position: Int, continuationID: String, anchor: String,
                                     lifecycle: String, createdAt: Date,
                                     continuityID: String? = nil,
                                     branchID: String? = nil,
                                     clientIdentityID: String? = ESISDatabase.ownerNamespace) throws {
        try insertExecutionStateRow(
            id: id, parentID: parentID, modelIdentity: modelIdentity,
            tokenizerIdentity: tokenizerIdentity, graphManaged: graphManaged,
            position: position, continuationID: continuationID, anchor: anchor,
            lifecycle: lifecycle, createdAt: createdAt,
            continuityID: continuityID, branchID: branchID,
            clientIdentityID: clientIdentityID)
    }

    /// Caller owns the transaction. Shared by the standalone upsert and the
    /// atomic child-state + settlement commit, so a continuation can create its
    /// child ES and settle it as one authoritative unit.
    ///
    /// `tokenizerIdentity` is written only by the insert that creates the row;
    /// the conflict update leaves any existing value (including NULL) untouched.
    /// `checkpoint_ids_json` follows the same rule, but always serializes: a
    /// state this writer creates owns an explicit empty list, never SQL NULL, and
    /// an existing list is left to the graph writer that owns it. `prefix_json`
    /// always serializes too, and an upsert that passes no prefix keeps the
    /// stored one.
    func insertExecutionStateRow(id: String, parentID: String?, modelIdentity: String,
                                         tokenizerIdentity: String? = nil,
                                         graphManaged: Bool = true,
                                         position: Int, continuationID: String, anchor: String,
                                         lifecycle: String, createdAt: Date,
                                         nextInput: String? = nil,
                                         prefixJSON: String? = nil,
                                         checkpointIDsJSON: String? = nil,
                                         idempotencyKey: String? = nil,
                                         continuityID: String? = nil,
                                         branchID: String? = nil,
                                         clientIdentityID: String? = ESISDatabase.ownerNamespace) throws {
        guard Self.isValidExecutionLifecycle(lifecycle) else {
            throw DatabaseError.invalidExecutionLifecycle(lifecycle)
        }
        let normalizedBranch = branchID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedBranch == nil || !(normalizedBranch?.isEmpty ?? true) else {
            throw DatabaseError.sql("execution state branch ID must not be empty")
        }
        let inheritedBranch = try parentID.flatMap { try executionStateBranchID($0) }
        let effectiveBranchID = normalizedBranch ?? inheritedBranch ?? id
        let changed = try execBinding("""
        INSERT INTO execution_states(state_id, parent_id, model_identity, position, continuation_id, anchor, lifecycle, created_at, next_input, prefix_json, checkpoint_ids_json, idempotency_key, tokenizer_identity, graph_managed, continuity_id, client_identity_id, branch_id)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(state_id) DO UPDATE SET
            parent_id=excluded.parent_id, model_identity=excluded.model_identity, position=excluded.position,
            continuation_id=excluded.continuation_id, anchor=excluded.anchor, lifecycle=excluded.lifecycle,
            created_at=excluded.created_at,
            next_input=COALESCE(excluded.next_input, next_input),
            prefix_json=COALESCE(?, prefix_json),
            idempotency_key=COALESCE(excluded.idempotency_key, idempotency_key),
            graph_managed=excluded.graph_managed,
            continuity_id=COALESCE(continuity_id, excluded.continuity_id),
            client_identity_id=COALESCE(client_identity_id, excluded.client_identity_id),
            branch_id=COALESCE(execution_states.branch_id, excluded.branch_id)
        WHERE (execution_states.client_identity_id IS NULL
               OR execution_states.client_identity_id=excluded.client_identity_id)
          AND (execution_states.branch_id IS NULL
               OR execution_states.branch_id=excluded.branch_id);
        """) { stmt in
            try bind(stmt, 1, id)
            try bind(stmt, 2, parentID)
            try bind(stmt, 3, modelIdentity)
            try bind(stmt, 4, Int64(position))
            try bind(stmt, 5, continuationID)
            try bind(stmt, 6, anchor)
            try bind(stmt, 7, lifecycle)
            try bind(stmt, 8, Self.stamp( createdAt))
            try bind(stmt, 9, nextInput)
            try bind(stmt, 10, prefixJSON ?? "[]")
            try bind(stmt, 11, checkpointIDsJSON ?? "[]")
            try bind(stmt, 12, idempotencyKey)
            try bind(stmt, 13, tokenizerIdentity)
            try bind(stmt, 14, Int64(graphManaged ? 1 : 0))
            try bind(stmt, 15, continuityID)
            try bind(stmt, 16, clientIdentityID ?? Self.ownerNamespace)
            try bind(stmt, 17, effectiveBranchID)
            // Conflict update only; NULL keeps the stored prefix.
            try bind(stmt, 18, prefixJSON)
        }
        guard changed == 1 else {
            let existingNamespace = try executionStateClientIdentityID(id) ?? "unknown"
            throw DatabaseError.sql(
                "execution state \(id) belongs to namespace \(existingNamespace); refusing cross-namespace upsert")
        }
    }

    // MARK: - Native-authorized settlement (write authority)

    /// Commit a native-authorized settlement into the authoritative store, together
    /// with one binding row per satisfied constraint. Callers must only pass a
    /// `SettledResult` produced by `SettlementAuthority` (the gate already
    /// ran); this performs no contract validation of its own.
    @discardableResult
    public func recordNativeSettlement(_ settled: SettlementAuthority.SettledResult, stateID: String?) throws -> String {
        let settlementID = UUID().uuidString
        try transaction {
            try insertNativeSettleRows(settled, settlementID: settlementID, stateID: stateID)
        }
        return settlementID
    }

    /// Atomically mirror the current reference ES snapshot and commit its native
    /// settlement. This is deliberately separate from the identity-bearing
    /// continuation API: the reference UI path has no producer identity rows,
    /// but it must not publish a receipt if either the state upsert or settlement
    /// insertion fails.
    @discardableResult
    public func recordNativeSettleExecState(
        _ settled: SettlementAuthority.SettledResult,
        state: GraphState
    ) throws -> UUID {
        let settlementID = UUID()
        let encoder = JSONEncoder()
        let prefixJSON = String(decoding: try encoder.encode(state.prefix), as: UTF8.self)
        let checkpointIDsJSON = String(
            decoding: try encoder.encode(state.checkpointIDs.map { $0.uuidString }),
            as: UTF8.self
        )
        try transaction {
            try insertExecutionStateRow(
                id: state.id,
                parentID: state.parentID,
                modelIdentity: state.modelIdentity,
                position: state.position,
                continuationID: state.continuationID,
                anchor: state.anchor,
                lifecycle: state.lifecycle,
                createdAt: state.createdAt,
                nextInput: state.nextInput,
                prefixJSON: prefixJSON,
                checkpointIDsJSON: checkpointIDsJSON,
                branchID: state.branchID
            )
            try insertNativeSettleRows(
                settled,
                settlementID: settlementID.uuidString,
                stateID: state.id
            )
        }
        return settlementID
    }

    /// Atomically record a native-authorized settlement and both producer-identity
    /// bindings. The returned UUID is the ID created by THIS transaction; callers
    /// must not query "latest for state" to guess which row their write created.
    ///
    /// If any identity-binding insert fails, SQLite rolls the settlement row and
    /// all contract-binding rows back with it. Success therefore means the complete
    /// settlement + producer identity record committed as one authoritative unit.
    ///
    /// `childState`, when present, is inserted INSIDE the same transaction: a
    /// continuation therefore cannot commit a settlement without its child ES,
    /// and cannot leave a child ES behind when the settlement fails.
    public struct InformationAdvancementPlan: Sendable {
        public let demandID: String
        public let stateID: String
        public let retrievalSettlementID: String
        public let actions: [String]
        public let result: Data

        public init(demandID: String, stateID: String,
                    retrievalSettlementID: String, actions: [String],
                    result: Data) {
            self.demandID = demandID
            self.stateID = stateID
            self.retrievalSettlementID = retrievalSettlementID
            self.actions = actions
            self.result = result
        }
    }

    public struct SettlementWithAdvancement: Sendable {
        public let settlementID: UUID
        /// The execution state the settlement belongs to. On a reuse this is
        /// the state of the existing settlement, not the state the caller
        /// asked to settle.
        public let stateID: String
        public let advancementID: String?
        /// True when this call returned an already-recorded settlement. A reuse
        /// writes no state, settlement, object, index entry, or summary.
        public let reused: Bool
        /// Risk notices accepted on this write. Empty unless the caller explicitly
        /// accepted an invalidated or missing dependency.
        public let riskNotices: [SettlementRiskNotice]
    }

    /// How a settlement write is identified across paths.
    ///
    /// A source identity is only usable when the producer declares all five
    /// fields: type, session, turn, message and revision. Naming some of them
    /// has not proven which source message the result belongs to, so the write
    /// is refused instead of merged by text. The operation key carries the same
    /// guarantee for one call whose source identity is unavailable.
    public struct SettlementSourceIdentity: Sendable, Equatable, Hashable {
        public let sourceType: String
        public let sourceSessionID: String
        public let sourceTurnID: String
        public let sourceMessageID: String
        public let revision: Int

        public init(sourceType: String, sourceSessionID: String,
                    sourceTurnID: String, sourceMessageID: String,
                    revision: Int) {
            self.sourceType = sourceType
            self.sourceSessionID = sourceSessionID
            self.sourceTurnID = sourceTurnID
            self.sourceMessageID = sourceMessageID
            self.revision = revision
        }
    }

    /// A raw declaration as it arrived on the wire. Fields are optional because
    /// "not declared" and "declared empty" must be distinguishable from a
    /// complete identity; `sourceRevision` stays text so a malformed revision
    /// is a refusal rather than a silently missing field.
    public struct DeclaredSourceIdentity: Sendable, Equatable {
        public let sourceType: String?
        public let sourceSessionID: String?
        public let sourceTurnID: String?
        public let sourceMessageID: String?
        public let sourceRevision: String?

        public init(sourceType: String? = nil, sourceSessionID: String? = nil,
                    sourceTurnID: String? = nil, sourceMessageID: String? = nil,
                    sourceRevision: String? = nil) {
            self.sourceType = sourceType
            self.sourceSessionID = sourceSessionID
            self.sourceTurnID = sourceTurnID
            self.sourceMessageID = sourceMessageID
            self.sourceRevision = sourceRevision
        }

        private static func cleaned(_ raw: String?) -> String? {
            guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                !value.isEmpty
            else { return nil }
            return value
        }

        /// True when nothing was declared: the write follows the ordinary path.
        public var isAbsent: Bool {
            Self.cleaned(sourceType) == nil && Self.cleaned(sourceSessionID) == nil
                && Self.cleaned(sourceTurnID) == nil
                && Self.cleaned(sourceMessageID) == nil
                && Self.cleaned(sourceRevision) == nil
        }

        /// A complete declaration, or a refusal. `nil` means no identity was
        /// declared at all (an absent declaration is not an error).
        public func normalized() throws -> SettlementSourceIdentity? {
            let type = Self.cleaned(sourceType)
            let session = Self.cleaned(sourceSessionID)
            let turn = Self.cleaned(sourceTurnID)
            let message = Self.cleaned(sourceMessageID)
            let revisionText = Self.cleaned(sourceRevision)
            guard type != nil || session != nil || turn != nil || message != nil
                || revisionText != nil
            else { return nil }
            var missing: [String] = []
            if type == nil { missing.append("source_type") }
            if session == nil { missing.append("source_session_id") }
            if turn == nil { missing.append("source_turn_id") }
            if message == nil { missing.append("source_message_id") }
            if revisionText == nil { missing.append("source_revision") }
            guard missing.isEmpty else {
                throw SettlementIdentityError.incompleteSourceIdentity(missing: missing)
            }
            guard let revision = Int(revisionText ?? ""), revision >= 1 else {
                throw SettlementIdentityError.invalidRevision(revisionText ?? "")
            }
            return SettlementSourceIdentity(
                sourceType: type ?? "", sourceSessionID: session ?? "",
                sourceTurnID: turn ?? "", sourceMessageID: message ?? "",
                revision: revision)
        }
    }

    /// Why a settlement write was refused at the identity layer. A refusal is
    /// atomic: the settlement, its constraints, identity bindings, declared
    /// dependencies and advancement all roll back together.
    public enum SettlementIdentityError: Error, Equatable, Sendable,
        CustomStringConvertible
    {
        case incompleteSourceIdentity(missing: [String])
        case invalidRevision(String)
        case identityConflict(String)
        case revisionConflict(String)
        case operationKeyConflict(String)
        case stateAlreadySettled(String)

        public var description: String {
            switch self {
            case .incompleteSourceIdentity(let missing):
                return "incomplete source identity declaration; missing: "
                    + missing.joined(separator: ", ")
            case .invalidRevision(let value):
                return "source_revision must be an integer >= 1, got '\(value)'"
            case .identityConflict(let detail):
                return "source identity conflict: \(detail)"
            case .revisionConflict(let detail):
                return "source revision conflict: \(detail)"
            case .operationKeyConflict(let detail):
                return "operation key conflict: \(detail)"
            case .stateAlreadySettled(let detail):
                return "execution state already settled: \(detail)"
            }
        }
    }

    /// A source the producer declares this result drew on. The address must
    /// already be a sealed carrier object, so a dependency can only cite content
    /// the carrier holds — never an arbitrary string.
    public struct DeclaredDependency: Sendable {
        public let dependencyID: String
        public let contentAddress: String
        public let reason: String

        public init(dependencyID: String, contentAddress: String, reason: String) {
            self.dependencyID = dependencyID
            self.contentAddress = contentAddress
            self.reason = reason
        }
    }

    /// A settled result that another settlement must remain valid with.
    /// Persisted as a dependency edge and content-address ledger entry in the
    /// same transaction as the consumer settlement.
    public struct SettlementDependency: Sendable, Equatable, Hashable {
        public enum Scope: String, Sendable, Equatable, Hashable {
            case sharedBase = "shared_base"
            case branchLocal = "branch_local"
        }

        public let settlementID: String
        public let kind: String
        public let scope: Scope

        public init(settlementID: String, kind: String = "depends",
                    scope: Scope = .sharedBase) {
            self.settlementID = settlementID
            self.kind = kind
            self.scope = scope
        }
    }

    @discardableResult
    public func recordNativeSettleWithID(
        _ settled: SettlementAuthority.SettledResult,
        stateID: String,
        identity: SettlementIdentityBinding.Identity,
        childState: ChildExecutionState? = nil,
        inputSnapshotObjectID: String? = nil,
        settlementDependencies: [SettlementDependency] = []
    ) throws -> UUID {
        try recordNativeSettleWithIDAndAdv(
            settled, stateID: stateID, identity: identity,
            childState: childState, advancement: nil,
            inputSnapshotObjectID: inputSnapshotObjectID,
            settlementDependencies: settlementDependencies
        ).settlementID
    }

    /// Atomic settlement + child state + identity bindings + advancement. The
    /// advancement is linked to the settlement row created in this transaction,
    /// so a downstream result can never claim an advancement it does not have.
    ///
    /// `sourceIdentity` and `operationKey` are the cross-path idempotency
    /// declarations. Resolution happens inside the same `BEGIN IMMEDIATE`
    /// transaction as the write, so two submissions of one declaration
    /// serialize: the second observes the first and returns it as `reused`.
    /// Only an exact same-source/same-revision/same-digest submission reuses;
    /// everything else is refused or becomes an explicitly declared new
    /// revision. A declaration never merges two submissions by text alone.
    @discardableResult
    public func recordNativeSettleWithIDAndAdv(
        _ settled: SettlementAuthority.SettledResult,
        stateID: String,
        identity: SettlementIdentityBinding.Identity,
        childState: ChildExecutionState? = nil,
        advancement: InformationAdvancementPlan?,
        inputSnapshotObjectID: String? = nil,
        declaredDependencies: [DeclaredDependency] = [],
        settlementDependencies: [SettlementDependency] = [],
        sourceIdentity: DeclaredSourceIdentity? = nil,
        operationKey: String? = nil,
        chatTurn: ChatTurnCommit? = nil,
        chatSessionID: String? = nil,
        chatModelIdentity: String? = nil,
        clientIdentityID: String? = ESISDatabase.ownerNamespace
    ) throws -> SettlementWithAdvancement {
        guard declaredDependencies.count <= Self.maximumSettlementDependencies,
              settlementDependencies.count <= Self.maximumSettlementDependencies
        else {
            throw DatabaseError.sql(
                "settlement declares more than \(Self.maximumSettlementDependencies) dependencies")
        }
        let declared = try sourceIdentity?.normalized()
        let key = Self.cleanedOperationKey(operationKey)
        let normalizedSettlementDependencies = Array(Set(settlementDependencies)).sorted {
            if $0.kind != $1.kind { return $0.kind < $1.kind }
            if $0.settlementID != $1.settlementID {
                return $0.settlementID < $1.settlementID
            }
            return $0.scope.rawValue < $1.scope.rawValue
        }
        for (left, right) in zip(
            normalizedSettlementDependencies,
            normalizedSettlementDependencies.dropFirst()
        ) where left.settlementID == right.settlementID
            && left.kind == right.kind
            && left.scope != right.scope {
            throw DatabaseError.sql(
                "one settlement dependency cannot be both shared-base and branch-local")
        }
        let settlementUUID = UUID()
        let settlementID = settlementUUID.uuidString
        var advancementID: String?
        var reuse: StoredSettlementReuse?
        var predecessorSettlementID: String?
        var riskNotices: [SettlementRiskNotice] = []
        try transaction {
            if declared != nil || key != nil {
                if let hit = try settlementReuse(
                    declared: declared, operationKey: key,
                    payloadDigest: settled.payloadDigest,
                    requestedStateID: stateID,
                    declaredDependencies: declaredDependencies,
                    settlementEdges: normalizedSettlementDependencies)
                {
                    // Refuse a replay whose settlement or upstream closure was invalidated since the original settle.
                    _ = try validatedSettleDepObjectID(
                        hit.settlementID.uuidString, notices: &riskNotices)
                    if let advancement {
                        let originalRetrieval = try latestAdvRetrievalSettleID(
                            settlementID: hit.settlementID.uuidString)
                        guard originalRetrieval == advancement.retrievalSettlementID else {
                            throw SettlementIdentityError.identityConflict(
                                "reused settlement \(hit.settlementID.uuidString) was advanced from retrieval "
                                    + "\(originalRetrieval ?? "none") but this replay declares "
                                    + "\(advancement.retrievalSettlementID)")
                        }
                    }
                    reuse = hit
                    if let chatTurn { _ = try insertChatTurnRows(chatTurn) }
                    if let chatSessionID, let chatModelIdentity {
                        try insertChatSessionLink(
                            sessionID: chatSessionID, stateID: hit.stateID,
                            modelIdentity: chatModelIdentity)
                    }
                    try recordRiskNoticesTx(
                        riskNotices, forSettlementID: hit.settlementID.uuidString)
                    return
                }
                if let declared {
                    predecessorSettlementID = try assertRevisionTransition(
                        declared, payloadDigest: settled.payloadDigest)
                }
                if let existing = try settlementForState(stateID) {
                    throw SettlementIdentityError.stateAlreadySettled(
                        "state \(stateID) already carries settlement \(existing)")
                }
            }
            // Validate every upstream settlement while this BEGIN IMMEDIATE
            // writer lock is held. If its source invalidation commits first, the
            // child is refused; if it commits later, the edge below makes the
            // invalidation cascade to this child.
            var settlementDependencyObjectIDs: [SettlementDependency: String] = [:]
            for dependency in normalizedSettlementDependencies {
                guard dependency.settlementID != settlementID,
                      !dependency.settlementID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !dependency.kind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DatabaseError.sql("settlement dependency requires a distinct settlement id and kind")
                }
                if dependency.scope == .branchLocal {
                    let consumerBranchID = try executionStateBranchID(stateID)
                    let producerBranchID = try settleExecStateBranchID(dependency.settlementID)
                    guard let consumerBranchID, let producerBranchID,
                          consumerBranchID == producerBranchID else {
                        throw DatabaseError.sql(
                            "branch-local dependency requires producer and consumer in the same ES branch")
                    }
                }
                settlementDependencyObjectIDs[dependency] =
                    try validatedSettleDepObjectID(
                        dependency.settlementID, notices: &riskNotices)
            }
            // The conversation row and its standing share the settlement transaction.
            if let chatTurn { _ = try insertChatTurnRows(chatTurn) }
            if let childState {
                try insertExecutionStateRow(
                    id: childState.id, parentID: childState.parentID,
                    modelIdentity: childState.modelIdentity, position: childState.position,
                    continuationID: childState.continuationID, anchor: childState.anchor,
                    lifecycle: "active", createdAt: childState.createdAt,
                    nextInput: childState.nextInput, prefixJSON: childState.prefixJSON,
                    branchID: childState.branchID,
                    clientIdentityID: clientIdentityID)
            }
            try insertNativeSettleRows(
                settled, settlementID: settlementID, stateID: stateID,
                inputSnapshotObjectID: inputSnapshotObjectID)
            try insertIdentityBindingRows(
                settlementID: settlementID, identity: identity)
            // Declared sources commit with the result: a settlement can never
            // become authoritative while silently dropping a source it claims,
            // and a dependency that cannot be recorded rolls the settle back.
            for dependency in declaredDependencies {
                _ = try appendDependencyTx(
                    dependencyID: Self.settlementDependencyID(
                        settlementID: settlementID, dependencyID: dependency.dependencyID),
                    contentAddress: dependency.contentAddress,
                    reason: dependency.reason)
            }
            for dependency in normalizedSettlementDependencies {
                let consumerBranchID = dependency.scope == .branchLocal
                    ? try executionStateBranchID(stateID) : nil
                try execBinding("""
                INSERT INTO dependency_edges(
                    from_settlement, to_settlement, kind, dependency_scope, branch_id)
                SELECT ?,?,?,?,?
                WHERE NOT EXISTS (
                    SELECT 1 FROM dependency_edges
                    WHERE from_settlement=? AND to_settlement=? AND kind=?);
                """) { stmt in
                    try bind(stmt, 1, settlementID)
                    try bind(stmt, 2, dependency.settlementID)
                    try bind(stmt, 3, dependency.kind)
                    try bind(stmt, 4, dependency.scope.rawValue)
                    try bind(stmt, 5, consumerBranchID)
                    try bind(stmt, 6, settlementID)
                    try bind(stmt, 7, dependency.settlementID)
                    try bind(stmt, 8, dependency.kind)
                }
                guard let address = settlementDependencyObjectIDs[dependency] else {
                    throw DatabaseError.sql(
                        "settlement dependency object address missing for \(dependency.settlementID)")
                }
                _ = try appendDependencyTx(
                    dependencyID: "settlement:\(settlementID) -> settlement:\(dependency.settlementID)",
                    contentAddress: address,
                    reason: dependency.kind)
            }
            if let advancement {
                advancementID = try insertInfoAdvRows(.init(
                    demandID: advancement.demandID, stateID: advancement.stateID,
                    settlementID: settlementID,
                    retrievalSettlementID: advancement.retrievalSettlementID,
                    actions: advancement.actions, result: advancement.result))
            }
            if let declared {
                try insertSourceIdentityRow(
                    declared, payloadDigest: settled.payloadDigest,
                    settlementID: settlementID,
                    previousSettlementID: predecessorSettlementID)
            }
            if let key {
                try insertOperationKeyRow(
                    key, payloadDigest: settled.payloadDigest,
                    settlementID: settlementID)
            }
            if let chatSessionID, let chatModelIdentity {
                try insertChatSessionLink(
                    sessionID: chatSessionID, stateID: stateID,
                    modelIdentity: chatModelIdentity)
            }
            try recordRiskNoticesTx(riskNotices, forSettlementID: settlementID)
        }
        if let reuse {
            return SettlementWithAdvancement(
                settlementID: reuse.settlementID, stateID: reuse.stateID,
                advancementID: reuse.advancementID, reused: true,
                riskNotices: riskNotices)
        }
        return SettlementWithAdvancement(
            settlementID: settlementUUID, stateID: stateID,
            advancementID: advancementID, reused: false,
            riskNotices: riskNotices)
    }
}
