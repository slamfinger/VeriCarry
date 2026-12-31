import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - Answer reuse record (zero-model-call turn)

    public struct InformationReuseEvent: Equatable, Sendable {
        public let reuseID: String
        public let sourceSettlementID: String
        public let sourceStateID: String
        public let demandID: String
        public let sessionID: String
        public let consumerStateID: String?
        public let canonicalDigest: String
        public let modelCalls: Int
        public let reusedAt: String
    }

    public enum InformationReuseError: Error, Equatable {
        case emptyField(String)
        case sourceNotValid(String)
        case sourceStateMismatch(String)
        case idempotencyConflict(String)
    }

    /// Commit the reused assistant transcript and the zero-model-call reuse
    /// event together. A reader cannot observe one without the other.
    @discardableResult
    public func commitReusedChatTurn(
        _ chatTurn: ChatTurnCommit,
        sourceSettlementID: String,
        sourceStateID: String,
        demandID: String,
        query: String,
        reusedAt: Date = Date()
    ) throws -> Int64 {
        try transactionResult {
            let assistantID = try insertChatTurnRows(chatTurn)
            _ = try insertInfoReuseEvent(
                sourceSettlementID: sourceSettlementID,
                sourceStateID: sourceStateID,
                demandID: demandID,
                sessionID: chatTurn.sessionID,
                query: query,
                consumerStateID: nil,
                reusedAt: reusedAt)
            return assistantID
        }
    }

    /// Record that `demandID` was answered by an ALREADY-SETTLED result with zero
    /// model calls. The lookup gate ran before generation; this write re-checks
    /// that the source row still exists and matches its state, but an
    /// invalidation in between does not revoke the result: the answer was
    /// produced and stays servable, with staleness carried by the risk notices
    /// read at lookup time. `(sessionID, query)` is the exact key the lookup
    /// used; only its digest is stored because the demand row already carries
    /// the text. Re-recording the same demand returns the existing row unchanged.
    @discardableResult
    public func recordInformationReuse(
        sourceSettlementID: String,
        sourceStateID: String,
        demandID: String,
        sessionID: String,
        query: String,
        consumerStateID: String? = nil,
        reusedAt: Date = Date()
    ) throws -> InformationReuseEvent {
        try transactionResult {
            try insertInfoReuseEvent(
                sourceSettlementID: sourceSettlementID,
                sourceStateID: sourceStateID,
                demandID: demandID,
                sessionID: sessionID,
                query: query,
                consumerStateID: consumerStateID,
                reusedAt: reusedAt)
        }
    }

    /// Caller owns the transaction, allowing a reuse event to commit together
    /// with the chat transcript that records the answer being served.
    private func insertInfoReuseEvent(
        sourceSettlementID: String,
        sourceStateID: String,
        demandID: String,
        sessionID: String,
        query: String,
        consumerStateID: String?,
        reusedAt: Date
    ) throws -> InformationReuseEvent {
        guard !demandID.isEmpty else {
            throw InformationReuseError.emptyField("demand_id")
        }
        guard !sourceSettlementID.isEmpty else {
            throw InformationReuseError.emptyField("source_settlement_id")
        }
        guard !sourceStateID.isEmpty else {
            throw InformationReuseError.emptyField("source_state_id")
        }
        guard !sessionID.isEmpty else {
            throw InformationReuseError.emptyField("session_id")
        }
        guard !query.isEmpty else {
            throw InformationReuseError.emptyField("query")
        }
        // Re-check the source even for an idempotent retry: an id invalidated
        // between lookup and commit must not be recorded against a row that no
        // longer exists or no longer matches its state. Invalidation itself is
        // NOT a refusal — the answer was produced and stays servable, its
        // staleness is reported by the risk notices read at lookup time.
        guard let receipt = try settlementReceipt(sourceSettlementID)
        else {
            throw InformationReuseError.sourceNotValid(sourceSettlementID)
        }
        guard receipt.stateID == sourceStateID else {
            throw InformationReuseError.sourceStateMismatch(sourceSettlementID)
        }
        let digest = NativeSHA256.hexDigest(Data("\(sessionID)|\(query)".utf8))
        if let existing = try informationReuseEvent(demandID: demandID) {
            // A demand is the idempotency key, not permission to silently change
            // which settled value (or which request scope) the event describes.
            // In particular, commitReusedChatTurn must not commit a new transcript
            // while leaving an older source settlement recorded for this demand.
            guard existing.sourceSettlementID == sourceSettlementID,
                existing.sourceStateID == sourceStateID,
                existing.sessionID == sessionID,
                existing.consumerStateID == consumerStateID,
                existing.canonicalDigest == digest,
                existing.modelCalls == 0
            else {
                throw InformationReuseError.idempotencyConflict(demandID)
            }
            return existing
        }
        let reuseID = UUID().uuidString
        let stamp = Self.stamp(reusedAt)
        try execBinding("""
        INSERT INTO information_reuse_events(
            reuse_id, source_settlement_id, source_state_id, demand_id,
            session_id, consumer_state_id, canonical_digest, model_calls,
            reused_at)
        VALUES(?,?,?,?,?,?,?,0,?);
        """) { stmt in
            try bind(stmt, 1, reuseID)
            try bind(stmt, 2, sourceSettlementID)
            try bind(stmt, 3, sourceStateID)
            try bind(stmt, 4, demandID)
            try bind(stmt, 5, sessionID)
            if let consumerStateID {
                try bind(stmt, 6, consumerStateID)
            } else {
                try bindNull(stmt, 6)
            }
            try bind(stmt, 7, digest)
            try bind(stmt, 8, stamp)
        }
        return InformationReuseEvent(
            reuseID: reuseID, sourceSettlementID: sourceSettlementID,
            sourceStateID: sourceStateID, demandID: demandID,
            sessionID: sessionID, consumerStateID: consumerStateID,
            canonicalDigest: digest, modelCalls: 0, reusedAt: stamp)
    }

    public func informationReuseEvent(demandID: String) throws -> InformationReuseEvent? {
        let stmt = try prepare("""
        SELECT reuse_id, source_settlement_id, source_state_id, demand_id,
               session_id, consumer_state_id, canonical_digest, model_calls,
               reused_at
        FROM information_reuse_events WHERE demand_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, demandID)
        guard try stepRowOrDone(stmt) else { return nil }
        func text(_ i: Int32) -> String {
            sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
        }
        return InformationReuseEvent(
            reuseID: text(0), sourceSettlementID: text(1), sourceStateID: text(2),
            demandID: text(3), sessionID: text(4),
            consumerStateID: sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : text(5),
            canonicalDigest: text(6),
            modelCalls: Int(sqlite3_column_int64(stmt, 7)),
            reusedAt: text(8))
    }

    public func informationDemand(demandID: String) throws -> InformationDemandRow? {
        let stmt = try prepare("""
        SELECT d.demand_id, d.state_id, d.session_id, d.query, d.input_digest,
               d.retrieval_settlement_id, d.state, d.continuity_id, d.client_identity_id,
               r.root_ids_json
        FROM information_demands d
        LEFT JOIN retrieval_settlements r ON r.demand_id=d.demand_id
        WHERE d.demand_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, demandID)
        guard try stepRowOrDone(stmt) else { return nil }
        func text(_ i: Int32) -> String? {
            sqlite3_column_text(stmt, i).map { String(cString: $0) }
        }
        return InformationDemandRow(
            demandID: text(0) ?? "", stateID: text(1), sessionID: text(2),
            continuityID: text(7), clientIdentityID: text(8),
            query: text(3) ?? "", inputDigest: text(4) ?? "",
            retrievalSettlementID: text(5), state: text(6) ?? "",
            rootIDs: text(9).flatMap {
                try? JSONDecoder().decode([String].self, from: Data($0.utf8))
            })
    }

    public struct InformationInput: Sendable {
        public let itemID: String
        public let contentAddress: String
        public init(itemID: String, contentAddress: String) {
            self.itemID = itemID
            self.contentAddress = contentAddress
        }
    }

    /// One physical source a retrieval actually read, with the digest that read
    /// was verified against. The digest is what makes the binding a claim about
    /// a *revision*: if the index has moved on by commit time, the claim is no
    /// longer true and the whole retrieval is refused rather than recorded.
    public struct SourceBinding: Sendable, Equatable {
        public let rootID: String
        public let relativePath: String
        public let binding: String
        public let expectedDigest: String
        /// Identity of the extracted/consumed item within the source dependency.
        /// The DB assigns an opaque source_item_id on first observation.
        public let itemKey: String?
        public let itemKeyword: String?
        /// Exact snippet delivered to the model, not the full source file.
        public let itemContent: String?
        /// Locator is diagnostic/re-extraction metadata, not source identity.
        public let itemLocator: String?

        public init(rootID: String, relativePath: String, binding: String = "content",
                    expectedDigest: String, itemKey: String? = nil,
                    itemKeyword: String? = nil, itemContent: String? = nil,
                    itemLocator: String? = nil) {
            self.rootID = rootID
            self.relativePath = relativePath
            self.binding = binding
            self.expectedDigest = expectedDigest
            self.itemKey = itemKey
            self.itemKeyword = itemKeyword
            self.itemContent = itemContent
            self.itemLocator = itemLocator
        }
    }

    /// A successfully reopened and digest-verified file plus the item-key
    /// population found for one query keyword scope. This is deliberately absent
    /// when the source was unavailable or its digest no longer matched.
    public struct SourceItemScopeObservation: Sendable, Equatable {
        public let rootID: String
        public let relativePath: String
        public let expectedDigest: String
        public let keywordIdentity: String
        public let itemKeyword: String
        public let presentItemKeys: [String]

        public init(rootID: String, relativePath: String, expectedDigest: String,
                    keywordIdentity: String, itemKeyword: String,
                    presentItemKeys: [String]) {
            self.rootID = rootID
            self.relativePath = relativePath
            self.expectedDigest = expectedDigest
            self.keywordIdentity = keywordIdentity
            self.itemKeyword = itemKeyword
            self.presentItemKeys = presentItemKeys
        }
    }

    public struct InformationRetrievalWrite: Sendable {
        public let demandID: String
        public let stateID: String?
        public let sessionID: String?
        public let continuityID: String?
        public let clientIdentityID: String?
        /// The demand's lifecycle identity. Two requests asking the same
        /// question share knowledge but never share request state, so this is
        /// what scopes the supersede rule below.
        public let requestIdentity: String?
        /// A demand this request already rendered into a model input; the
        /// supersede rule below must leave it alone (see `InformationLoop.Demand`).
        public let retainingDemandID: String?
        public let query: String
        public let rootIDs: [String]
        public let includeChat: Bool
        public let inputDigest: String
        public let payload: Data
        public let hitCount: Int
        public let itemIDs: [String]
        public let inputs: [InformationInput]
        /// Physical sources cited by this result. They are written inside the
        /// same transaction as the settlement, and each one is re-verified
        /// against `expectedDigest` first: a root settlement that committed
        /// between the read and this write invalidates the read, and an
        /// invalidation pass that ran in that gap would never see a binding
        /// written afterwards.
        public let sourceBindings: [SourceBinding]
        /// Successful per-file query-scope observations. These can establish
        /// that a consumed item is absent, but only after the exact source
        /// digest has been re-verified under the same write lock.
        public let sourceItemScopes: [SourceItemScopeObservation]
        /// Settlements cited by this result. Each is validated (own validity,
        /// payload digest, upstream closure) inside the write transaction, so
        /// the edge cannot be added after its dependency was invalidated.
        public let citedSettlements: [String]
        public let evaluatedAt: Date

        public init(demandID: String, stateID: String?, sessionID: String?,
                    continuityID: String? = nil,
                    clientIdentityID: String? = ESISDatabase.ownerNamespace,
                    requestIdentity: String? = nil,
                    retainingDemandID: String? = nil,
                    query: String, rootIDs: [String], includeChat: Bool,
                    inputDigest: String, payload: Data, hitCount: Int,
                    itemIDs: [String], inputs: [InformationInput],
                    sourceBindings: [SourceBinding] = [],
                    sourceItemScopes: [SourceItemScopeObservation] = [],
                    citedSettlements: [String] = [],
                    evaluatedAt: Date = Date()) {
            self.demandID = demandID; self.stateID = stateID
            self.sessionID = sessionID; self.continuityID = continuityID
            self.clientIdentityID = clientIdentityID
            self.requestIdentity = requestIdentity
            self.retainingDemandID = retainingDemandID
            self.query = query
            self.rootIDs = rootIDs; self.includeChat = includeChat
            self.inputDigest = inputDigest; self.payload = payload
            self.hitCount = hitCount; self.itemIDs = itemIDs
            self.inputs = inputs
            self.sourceBindings = sourceBindings
            self.sourceItemScopes = sourceItemScopes
            self.citedSettlements = citedSettlements
            self.evaluatedAt = evaluatedAt
        }
    }

    public struct InformationRetrievalCommit: Equatable, Sendable {
        public let retrievalSettlementID: String
        public let resultSHA256: String
        public let resultObjectID: String
    }

    /// Record one demand resolution as BOTH the IS retrieval settlement and the
    /// ES-visible settlement row, in a single transaction. The settlement row is
    /// `IS_RETRIEVAL` and carries no state: it is an IS-produced fact referenced
    /// by downstream model settlements through `dependency_edges`, never admitted
    /// as if a model had produced it.
    @discardableResult
    public func recordInformationRetrieval(
        _ write: InformationRetrievalWrite
    ) throws -> InformationRetrievalCommit {
        let resultSHA = NativeSHA256.hexDigest(write.payload)
        let settlementID = "is-retrieval:\(write.demandID)"
        var resultObjectID = ""
        let now = Self.stamp(write.evaluatedAt)
        try transaction {
            if let existing = try informationDemand(demandID: write.demandID) {
                guard existing.state == "RESOLVED" else {
                    throw InformationDemandError.invalidTransition(
                        demandID: write.demandID, from: existing.state, to: "RESOLVED")
                }
                guard existing.retrievalSettlementID == settlementID else {
                    throw InformationDemandError.retrievalBindingMismatch(
                        demandID: write.demandID,
                        expected: settlementID,
                        actual: existing.retrievalSettlementID ?? "")
                }
                // An invalidated or corrupt retrieval is not revived by writing
                // the same demand key again. A changed result must get a new id.
                guard let existingPayload = try informationRetrievalPayload(
                    demandID: write.demandID)
                else {
                    throw InformationDemandError.retrievalSettlementUnavailable(settlementID)
                }
                // One demand id names one immutable evaluation. A replay that
                // carries another payload — or another question, session or
                // basis under the same id — must not replace it: descendants
                // already depend on the settlement identity it published.
                guard existing.query == write.query,
                      existing.continuityID == write.continuityID,
                      existing.clientIdentityID == write.clientIdentityID,
                      write.clientIdentityID != nil || write.continuityID != nil
                        || existing.sessionID == write.sessionID,
                      // The root scope and chat scope are part of the
                      // evaluation, not decoration: a replay that names a
                      // different one would be acknowledged while the row kept
                      // the scope it was first written with.
                      existing.rootIDs.map({ Set($0) }) == Set(write.rootIDs),
                      try retrievalIncludeChat(demandID: write.demandID)
                        == write.includeChat,
                      existing.inputDigest == write.inputDigest,
                      existingPayload == write.payload else {
                    throw InformationDemandError.retrievalPayloadConflict(
                        demandID: write.demandID,
                        existingSHA256: NativeSHA256.hexDigest(existingPayload),
                        requestedSHA256: resultSHA)
                }
                // Exact replay is an idempotent read: do not append another
                // validity event/index entry or rewrite either settlement row.
                resultObjectID = resultSHA
                return
            }
            resultObjectID = try ensureObject(write.payload)
            try execBinding("""
            INSERT INTO settlements(settlement_id, state_id, schema_version, payload, payload_digest, signature, contract_version, settled_at, validation_status, payload_object_id)
            VALUES(?,NULL,?,?,?,NULL,?,?,?,?)
            ON CONFLICT(settlement_id) DO UPDATE SET
                schema_version=excluded.schema_version, payload_digest=excluded.payload_digest,
                settled_at=excluded.settled_at, validation_status=excluded.validation_status,
                payload_object_id=excluded.payload_object_id;
            """) { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, "vericarry.information-demand/v1")
                try bind(stmt, 3, Data())
                try bind(stmt, 4, resultSHA)
                try bind(stmt, 5, "vericarry.is-retrieval/v1")
                try bind(stmt, 6, now)
                try bind(stmt, 7, "IS_RETRIEVAL")
                try bind(stmt, 8, resultObjectID)
            }
            try recordSettleValidityEventTx(
                settlementID: settlementID, validity: "valid", cause: nil, at: now)
            // Source guard (1): retrieval snapshots never enter the consumption index.
            // Each demand's result payload is an avg 24KB result JSON; writing it into
            // is_index_entries would leave two snapshot pointers per request in an
            // append-only table (old store: 21,574 rows = two per request, none readable).
            // The snapshot object stays in is_objects (reuse reads it back by object);
            // it is just no longer registered as a consumable knowledge entry — the FTS
            // side `is_fts_settlements_ai` already skips validation_status='IS_RETRIEVAL'.

            try execBinding("""
            INSERT INTO retrieval_settlements(
                demand_id, query, root_ids, root_ids_json, inputs_digest, result_sha256,
                result_json, hit_count, status, settled_at, result_object_id,
                include_chat, bridged_settlement_id)
            VALUES(?,?,?,?,?,?,'',?, 'valid',?,?,?,?)
            ON CONFLICT(demand_id) DO UPDATE SET
                query=excluded.query, root_ids=excluded.root_ids,
                root_ids_json=excluded.root_ids_json,
                inputs_digest=excluded.inputs_digest, result_sha256=excluded.result_sha256,
                result_json='', hit_count=excluded.hit_count, status='valid',
                settled_at=excluded.settled_at, result_object_id=excluded.result_object_id,
                include_chat=excluded.include_chat,
                bridged_settlement_id=excluded.bridged_settlement_id;
            """) { stmt in
                try bind(stmt, 1, write.demandID)
                try bind(stmt, 2, write.query)
                try bind(stmt, 3, write.rootIDs.joined(separator: ","))
                try bind(stmt, 4, try Self.canonicalJSON(Array(Set(write.rootIDs)).sorted()))
                try bind(stmt, 5, "v2:\(write.inputDigest)")
                try bind(stmt, 6, resultSHA)
                try bind(stmt, 7, Int64(write.hitCount))
                try bind(stmt, 8, now)
                try bind(stmt, 9, resultObjectID)
                try bind(stmt, 10, Int64(write.includeChat ? 1 : 0))
                try bind(stmt, 11, settlementID)
            }

            let itemsJSON = (try? JSONSerialization.data(
                withJSONObject: write.itemIDs, options: [.sortedKeys, .withoutEscapingSlashes]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            let demandRows = try execBinding("""
            INSERT INTO information_demands(
                demand_id, state_id, session_id, continuation_point, query,
                required_item_ids_json, pending_obligations_json,
                continuation_conditions_json, input_digest, retrieval_demand_id,
                retrieval_settlement_id, state, created_at, request_identity,
                continuity_id, client_identity_id)
            VALUES(?,?,?,'information-retrieval',?,?,'[]','[]',?,?,?,'RESOLVED',?,?,?,?)
            ON CONFLICT(demand_id) DO UPDATE SET
                state_id=excluded.state_id, session_id=excluded.session_id,
                continuity_id=excluded.continuity_id,
                client_identity_id=excluded.client_identity_id,
                query=excluded.query,
                required_item_ids_json=excluded.required_item_ids_json,
                input_digest=excluded.input_digest,
                retrieval_demand_id=excluded.retrieval_demand_id,
                retrieval_settlement_id=excluded.retrieval_settlement_id,
                request_identity=excluded.request_identity,
                state='RESOLVED'
            WHERE information_demands.state='RESOLVED';
            """) { stmt in
                try bind(stmt, 1, write.demandID)
                try bind(stmt, 2, write.stateID)
                try bind(stmt, 3, write.sessionID)
                try bind(stmt, 4, write.query)
                try bind(stmt, 5, itemsJSON)
                try bind(stmt, 6, write.inputDigest)
                try bind(stmt, 7, write.demandID)
                try bind(stmt, 8, settlementID)
                try bind(stmt, 9, now)
                try bind(stmt, 10, write.requestIdentity)
                try bind(stmt, 11, write.continuityID)
                try bind(stmt, 12, write.clientIdentityID)
            }
            guard demandRows == 1 else {
                let current = try informationDemand(demandID: write.demandID)?.state ?? "missing"
                throw InformationDemandError.invalidTransition(
                    demandID: write.demandID, from: current, to: "RESOLVED")
            }
            // A newer resolution of the same question IN THE SAME REQUEST
            // supersedes the old one. Knowledge is shared across sessions, but
            // request state is not: another request — including a no-session
            // call — must never supersede this demand.
            try supersedeResolvedDemandsTx(
                demandID: write.demandID, sessionID: write.sessionID,
                continuityID: write.continuityID,
                clientIdentityID: write.clientIdentityID,
                requestIdentity: write.requestIdentity, query: write.query,
                retainingDemandID: write.retainingDemandID)
            // Candidates are not written to the dependency table: write.inputs is this
            // retrieval's candidate set, not a dependency of the result.
            // `settlement_bindings` and content-settle; a repeat adds hundreds of rows.
            // Sources and cited settlements are part of the same atomic claim
            // as the result itself. Writing them after COMMIT left a window in
            // which the source update could invalidate the (empty) closure and
            // then the bindings would land behind the invalidation, leaving a
            // stale answer advertised as valid forever.
            // A source-scope observation can establish item absence only
            // after its file bytes were re-read and matched to the expected
            // index digest. This all runs before inserting current item bindings.
            for scope in write.sourceItemScopes {
                try insertVerifiedSourceScopeTx(scope)
            }
            for binding in write.sourceBindings {
                try insertVerifiedBindingTx(
                    settlementID: settlementID, binding: binding)
            }
            for cited in write.citedSettlements {
                try insertCitedSettleEdgeTx(
                    fromSettlement: settlementID, toSettlement: cited)
            }
        }
        return InformationRetrievalCommit(
            retrievalSettlementID: settlementID,
            resultSHA256: resultSHA, resultObjectID: resultObjectID)
    }

    /// The chat-scope flag stored with this demand's retrieval settlement, or
    /// nil when no such row exists. Used to refuse a replay that claims a
    /// different scope than the one the stored evaluation recorded.
    private func retrievalIncludeChat(demandID: String) throws -> Bool? {
        let stmt = try prepare(
            "SELECT include_chat FROM retrieval_settlements WHERE demand_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, demandID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_int64(stmt, 0) != 0
    }

    /// Retire every other RESOLVED resolution of this question in this request
    /// chain. Only RESOLVED rows move: an ADVANCED demand carries a settled
    /// answer and a SUPERSEDED one is already retired.
    private func supersedeResolvedDemandsTx(
        demandID: String, sessionID: String?, continuityID: String?,
        clientIdentityID: String?, requestIdentity: String?, query: String,
        retainingDemandID: String?
    ) throws {
        // No request identity means no request chain to retire inside. With
        // NULL on both sides `request_identity IS ?` matches every other
        // identity-less row, so two unrelated calls would retire each other's
        // resolutions. Leave the chain alone instead of guessing.
        guard let requestIdentity, !requestIdentity.isEmpty else { return }
        try execBinding("""
        UPDATE information_demands SET state='SUPERSEDED'
        WHERE (
            (client_identity_id IS NOT NULL AND client_identity_id IS ?)
            OR (client_identity_id IS NULL AND continuity_id IS NOT NULL
                AND continuity_id IS ?)
            OR (client_identity_id IS NULL AND continuity_id IS NULL
                AND session_id IS ?)
        ) AND request_identity IS ? AND query=?
          AND demand_id<>? AND demand_id<>? AND state='RESOLVED';
        """) { stmt in
            try bind(stmt, 1, clientIdentityID)
            try bind(stmt, 2, continuityID)
            try bind(stmt, 3, sessionID)
            try bind(stmt, 4, requestIdentity)
            try bind(stmt, 5, query)
            try bind(stmt, 6, demandID)
            try bind(stmt, 7, retainingDemandID ?? "")
        }
    }

    /// Put a superseded demand back at the head of its question's demand chain.
    ///
    /// A basis can come back. An external source unreadable for one evaluation
    /// drops out of `file_inputs` (and moves the basis), and when it is
    /// readable again the evaluation hashes to the demand id an earlier
    /// resolve already recorded — the row that stray evaluation superseded.
    /// Its retrieval is immutable and the caller has already verified the
    /// stored result against this exact evaluation field by field, so it is
    /// today's result again: the resolution that displaced it is retired and
    /// this row returns to RESOLVED, advanceable and cache-servable like any
    /// current resolution. Without this the returning basis is refused with
    /// invalidTransition forever; a new request id cannot help, because the
    /// demand id hashes the basis, not the request.
    ///
    /// Only rows still in RESOLVED are retired (see `supersedeResolvedDemandsTx`),
    /// so a demand an answer already advanced keeps its state. A superseded row
    /// was never advanced — the supersede pass only touches RESOLVED rows — so
    /// no advancement depends on the row that leaves the head.
    ///
    /// The caller's scope must be the one the row was written in (same
    /// client/continuity/session priority and the same request identity as
    /// `supersedeResolvedDemandsTx`): a demand id is content-addressed and
    /// therefore guessable, and flipping another scope's row would move that
    /// scope's demand chain, not this caller's. A mismatch is `false` — no
    /// state changed, nothing superseded.
    @discardableResult
    public func reinstateSupersededDemand(
        demandID: String, sessionID: String?, continuityID: String? = nil,
        clientIdentityID: String? = ESISDatabase.ownerNamespace,
        requestIdentity: String?, query: String,
        retainingDemandID: String? = nil
    ) throws -> Bool {
        try transactionResult {
            guard let existing = try informationDemand(demandID: demandID),
                  existing.state == "SUPERSEDED", existing.query == query
            else { return false }
            guard try demandBelongsToScope(
                demandID: demandID, sessionID: sessionID,
                continuityID: continuityID, clientIdentityID: clientIdentityID,
                requestIdentity: requestIdentity)
            else { return false }
            let reinstated = try execBinding("""
            UPDATE information_demands SET state='RESOLVED'
            WHERE demand_id=? AND state='SUPERSEDED';
            """) { stmt in
                try bind(stmt, 1, demandID)
            }
            guard reinstated == 1 else { return false }
            // Only a row this caller actually reinstated may retire the head
            // that displaced it; a failed reinstate leaves the chain untouched.
            try supersedeResolvedDemandsTx(
                demandID: demandID, sessionID: sessionID,
                continuityID: continuityID, clientIdentityID: clientIdentityID,
                requestIdentity: requestIdentity, query: query,
                retainingDemandID: retainingDemandID)
            return true
        }
    }

    /// Whether the stored demand sits in the caller's request chain, using the
    /// same identity priority `supersedeResolvedDemandsTx` matches on: the
    /// client identity when the row carries one, else the continuity id, else
    /// the session id; and the request identity must be the caller's (NULL only
    /// matches NULL, as SQL `IS` does).
    private func demandBelongsToScope(
        demandID: String, sessionID: String?, continuityID: String?,
        clientIdentityID: String?, requestIdentity: String?
    ) throws -> Bool {
        let stmt = try prepare("""
        SELECT client_identity_id, continuity_id, session_id, request_identity
          FROM information_demands WHERE demand_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, demandID)
        guard try stepRowOrDone(stmt) else { return false }
        func text(_ index: Int32) -> String? {
            sqlite3_column_text(stmt, index).map { String(cString: $0) }
        }
        let scopeMatches: Bool
        if let stored = text(0) {
            scopeMatches = stored == clientIdentityID
        } else if let stored = text(1) {
            scopeMatches = stored == continuityID
        } else {
            scopeMatches = text(2) == sessionID
        }
        return scopeMatches && text(3) == requestIdentity
    }

    /// Caller owns the transaction. Records the successful population for
    /// one query-keyword scope. Old item identities absent from this exact scope
    /// receive an append-only ABSENT value revision; only their dependency closure
    /// is invalidated. This must never be called for an unavailable or stale file.
    private func insertVerifiedSourceScopeTx(
        _ observation: SourceItemScopeObservation
    ) throws {
        let stmt = try prepare("""
        SELECT COALESCE(e.status,'present'), e.content_digest
          FROM external_files e
         WHERE e.root_id=? AND e.relative_path=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, observation.rootID)
        try bind(stmt, 2, observation.relativePath)
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql("source item scope source is not indexed")
        }
        let digest = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
        // The caller already opened and verified these bytes. A legacy
        // persisted missing status cannot overrule this successful observation;
        // an actually unavailable source never reaches this writer.
        guard digest == observation.expectedDigest else {
            throw InformationDemandError.sourceRevisionChanged(
                rootID: observation.rootID, relativePath: observation.relativePath,
                expectedDigest: observation.expectedDigest, actualDigest: digest)
        }

        guard observation.keywordIdentity.count == 64,
              observation.keywordIdentity.allSatisfy({ $0.isHexDigit }),
              !observation.itemKeyword.isEmpty else {
            throw DatabaseError.sql("source item scope identity is malformed")
        }
        // v2 item keys carry an explicit scope-format prefix. Do not
        // reinterpret item identities written by the earlier matched-subset
        // scheme as members of this complete-query scope.
        let prefix = "scope-v2:" + observation.keywordIdentity.lowercased() + ":"
        var present = Set<String>()
        for key in observation.presentItemKeys {
            guard key.hasPrefix(prefix), key.count > prefix.count else {
                throw DatabaseError.sql("source item scope contains a foreign item key")
            }
            present.insert(key)
        }

        let dependencyID = try ensureExtSourceDepTx(
            rootID: observation.rootID, relativePath: observation.relativePath)
        let fileValueAddress: String
        if let carriedAddress = try fileContentObject(
            rootID: observation.rootID, relativePath: observation.relativePath) {
            fileValueAddress = carriedAddress
        } else {
            fileValueAddress = try ensureObject(Data(observation.expectedDigest.utf8))
        }
        _ = try recordExtSourceContentObsTx(
            dependencyID: dependencyID, rootID: observation.rootID,
            relativePath: observation.relativePath,
            contentAddress: fileValueAddress,
            sourceDigest: observation.expectedDigest,
            reason: "source-item-scope-observation")
        let oldItems = try prepare("""
        SELECT source_item_id, item_key
          FROM external_source_items
         WHERE dependency_id=? AND substr(item_key,1,?)=?
         ORDER BY source_item_id;
        """)
        defer { sqlite3_finalize(oldItems) }
        try bind(oldItems, 1, dependencyID)
        try bind(oldItems, 2, Int64(prefix.utf8.count))
        try bind(oldItems, 3, prefix)
        var absent: [String] = []
        while try stepRowOrDone(oldItems) {
            let sourceItemID = sqlite3_column_text(oldItems, 0)
                .map { String(cString: $0) } ?? ""
            let itemKey = sqlite3_column_text(oldItems, 1)
                .map { String(cString: $0) } ?? ""
            if !present.contains(itemKey), !sourceItemID.isEmpty {
                absent.append(sourceItemID)
            }
        }

        for sourceItemID in absent {
            let tombstone = try Self.canonicalJSON([
                "schema": "vericarry.source-item-observation/v1",
                "source_item_id": sourceItemID,
                "availability": "absent",
                "keyword_identity": observation.keywordIdentity,
                "item_keyword": observation.itemKeyword,
            ])
            let address = try ensureObject(Data(tombstone.utf8))
            let itemDependencyID = "source-item:\(sourceItemID)"
            let result = try appendDepIfChangedTx(
                dependencyID: itemDependencyID, contentAddress: address,
                reason: "source-item-absent")
            if result.changed {
                let affected = try affectedClosure(sourceItemID: sourceItemID)
                try markSettlesInvalidTx(
                    affected, cause: "source-item-absent:\(sourceItemID)")
            }
        }
    }

    /// A successfully read file that is not valid UTF-8 cannot contain any
    /// extracted textual item, so retire only those existing item identities:
    /// preserve their history and invalidate their consumers.
    /// Callers must have an observed byte read and a verified file digest;
    /// missing or unavailable files do not qualify.
    func markAllSourceItemsAbsentTx(
        dependencyID: String, reason: String
    ) throws -> [String] {
        let stmt = try prepare("""
        SELECT source_item_id FROM external_source_items
         WHERE dependency_id=? ORDER BY source_item_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        var itemIDs: [String] = []
        while try stepRowOrDone(stmt) {
            let value = sqlite3_column_text(stmt, 0)
                .map { String(cString: $0) } ?? ""
            if !value.isEmpty { itemIDs.append(value) }
        }

        var invalidated = Set<String>()
        for sourceItemID in itemIDs {
            let tombstone = try Self.canonicalJSON([
                "schema": "vericarry.source-item-observation/v1",
                "source_item_id": sourceItemID,
                "availability": "absent",
                "reason": reason,
            ])
            let address = try ensureObject(Data(tombstone.utf8))
            let itemDependencyID = "source-item:\(sourceItemID)"
            let result = try appendDepIfChangedTx(
                dependencyID: itemDependencyID, contentAddress: address,
                reason: reason)
            if result.changed {
                let affected = try affectedClosure(sourceItemID: sourceItemID)
                try markSettlesInvalidTx(
                    affected, cause: "\(reason):\(sourceItemID)")
                invalidated.formUnion(affected)
            }
        }
        return Array(invalidated)
    }

    /// Caller owns the transaction. Inserts one source binding only after the
    /// indexed revision still matches the digest the retrieval actually read.
    private func insertVerifiedBindingTx(
        settlementID: String, binding: SourceBinding
    ) throws {
        let stmt = try prepare("""
        SELECT e.file_id, COALESCE(e.status,'present'), c.content_sha256
        FROM external_files e
        LEFT JOIN file_contents c
          ON c.root_id=e.root_id AND c.relative_path=e.relative_path
        WHERE e.root_id=? AND e.relative_path=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, binding.rootID)
        try bind(stmt, 2, binding.relativePath)
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql(
                "recordInformationRetrieval: source file not indexed: "
                    + "\(binding.rootID)/\(binding.relativePath)")
        }
        let fileID = sqlite3_column_int64(stmt, 0)
        let digest = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
        guard digest == binding.expectedDigest else {
            throw InformationDemandError.sourceRevisionChanged(
                rootID: binding.rootID, relativePath: binding.relativePath,
                expectedDigest: binding.expectedDigest, actualDigest: digest)
        }

        let dependencyID = try ensureExtSourceDepTx(
            rootID: binding.rootID, relativePath: binding.relativePath)
        if let address = try fileContentObject(
            rootID: binding.rootID, relativePath: binding.relativePath)
        {
            _ = try recordExtSourceContentObsTx(
                dependencyID: dependencyID, rootID: binding.rootID,
                relativePath: binding.relativePath, contentAddress: address,
                sourceDigest: binding.expectedDigest,
                reason: "file-byte-observation")
        }

        // An item-level claim is all-or-nothing. A caller that names an item
        // but leaves one of its fields out used to fall through to the weaker
        // file-level binding below, silently dropping the item identity, its
        // content and its invalidation edge. Refuse the partial claim instead;
        // only a binding with no item metadata at all is the legacy form.
        let declaresItem = binding.itemKey != nil || binding.itemKeyword != nil
            || binding.itemContent != nil || binding.itemLocator != nil
        if declaresItem {
            guard let itemKey = binding.itemKey, !itemKey.isEmpty,
                  let itemKeyword = binding.itemKeyword, !itemKeyword.isEmpty,
                  let itemContent = binding.itemContent, !itemContent.isEmpty,
                  let itemLocator = binding.itemLocator, !itemLocator.isEmpty else {
                throw DatabaseError.sql(
                    "recordInformationRetrieval: incomplete source item metadata for "
                        + "\(binding.rootID)/\(binding.relativePath)")
            }
        }
        if let itemKey = binding.itemKey,
           let itemKeyword = binding.itemKeyword,
           let itemContent = binding.itemContent,
           let itemLocator = binding.itemLocator,
           !itemKey.isEmpty, !itemKeyword.isEmpty, !itemContent.isEmpty {
            let itemData = Data(itemContent.utf8)
            let itemDigest = NativeSHA256.hexDigest(itemData)
            let itemAddress = try ensureObject(itemData)
            let sourceItemID: String
            let lookup = try prepare("""
            SELECT source_item_id FROM external_source_items
             WHERE dependency_id=? AND item_key=?;
            """)
            defer { sqlite3_finalize(lookup) }
            try bind(lookup, 1, dependencyID)
            try bind(lookup, 2, itemKey)
            if try stepRowOrDone(lookup) {
                sourceItemID = sqlite3_column_text(lookup, 0)
                    .map { String(cString: $0) } ?? ""
            } else {
                sourceItemID = UUID().uuidString.lowercased()
                try execBinding("""
                INSERT INTO external_source_items(
                    source_item_id, dependency_id, item_key, created_at)
                VALUES(?,?,?,?);
                """) { insert in
                    try bind(insert, 1, sourceItemID)
                    try bind(insert, 2, dependencyID)
                    try bind(insert, 3, itemKey)
                    try bind(insert, 4, Self.stamp(Date()))
                }
            }
            guard !sourceItemID.isEmpty else {
                throw DatabaseError.sql("source item identity could not be resolved")
            }
            let itemDependencyID = "source-item:\(sourceItemID)"
            let itemObservation = try appendDepIfChangedTx(
                dependencyID: itemDependencyID,
                contentAddress: itemAddress,
                reason: "source-item-observation")
            if itemObservation.changed {
                let affected = try affectedClosure(sourceItemID: sourceItemID)
                try markSettlesInvalidTx(
                    affected, cause: "source-item-revision:\(sourceItemID)")
            }
            let itemRevision = itemObservation.revision
            try execBinding("""
            INSERT INTO settlement_source_item_bindings(
                settlement_id, dependency_id, source_item_id, item_content_address,
                item_digest, item_keyword, item_locator, revision, recorded_at)
            VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(settlement_id, source_item_id) DO NOTHING;
            """) { insert in
                try bind(insert, 1, settlementID)
                try bind(insert, 2, dependencyID)
                try bind(insert, 3, sourceItemID)
                try bind(insert, 4, itemAddress)
                try bind(insert, 5, itemDigest)
                try bind(insert, 6, itemKeyword)
                try bind(insert, 7, itemLocator)
                try bind(insert, 8, Int64(itemRevision))
                try bind(insert, 9, Self.stamp(Date()))
            }
            try execBinding("""
            INSERT INTO settlement_bindings(
                settlement_id, name, value_digest, source_root_id, source_file_id,
                source_dependency_id)
            VALUES(?,?,?,?,?,?);
            """) { insert in
                try bind(insert, 1, settlementID)
                try bind(insert, 2, "source-item:\(sourceItemID)")
                try bind(insert, 3, itemDigest)
                try bind(insert, 4, binding.rootID)
                try bind(insert, 5, fileID)
                try bind(insert, 6, dependencyID)
            }
        } else {
            // Backwards-compatible file-level binding for callers that do not
            // yet supply an extracted-item identity.
            try execBinding("""
            INSERT INTO settlement_bindings(
                settlement_id, name, value_digest, source_root_id, source_file_id,
                source_dependency_id)
            VALUES(?,?,'source',?,?,?);
            """) { insert in
                try bind(insert, 1, settlementID)
                try bind(insert, 2, binding.binding)
                try bind(insert, 3, binding.rootID)
                try bind(insert, 4, fileID)
                try bind(insert, 5, dependencyID)
            }
        }
    }

    /// Caller owns the transaction. Validates the cited settlement under the
    /// same write lock that records the edge, so an upstream invalidation can
    /// neither precede the check nor slip in before the edge exists.
    private func insertCitedSettleEdgeTx(
        fromSettlement: String, toSettlement: String, kind: String = "citation"
    ) throws {
        let address = try validatedSettleDepObjectID(toSettlement)
        try execBinding("""
        INSERT INTO dependency_edges(from_settlement, to_settlement, kind)
        SELECT ?,?,?
        WHERE NOT EXISTS (
            SELECT 1 FROM dependency_edges
            WHERE from_settlement=? AND to_settlement=? AND kind=?);
        """) { stmt in
            try bind(stmt, 1, fromSettlement)
            try bind(stmt, 2, toSettlement)
            try bind(stmt, 3, kind)
            try bind(stmt, 4, fromSettlement)
            try bind(stmt, 5, toSettlement)
            try bind(stmt, 6, kind)
        }
        _ = try appendDependencyTx(
            dependencyID: "settlement:\(fromSettlement) -> settlement:\(toSettlement)",
            contentAddress: address, reason: kind)
    }

    /// The verified result payload of a recorded demand, or nil when the demand
    /// or its payload object is missing. Digest is re-checked against the row.
    /// A settlement invalidated by an upstream source change is never returned:
    /// the reader must re-execute against the new content revision.
    public func informationRetrievalPayload(demandID: String) throws -> Data? {
        let stmt = try prepare("""
        SELECT s.payload_digest, s.payload_object_id
        FROM retrieval_settlements r
        JOIN settlements s ON s.settlement_id=r.bridged_settlement_id
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE r.demand_id=? AND r.status='valid'
          AND v.validity='valid' AND v.invalidated_at IS NULL;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, demandID)
        guard try stepRowOrDone(stmt) else { return nil }
        guard let objectText = sqlite3_column_text(stmt, 1) else { return nil }
        let objectID = String(cString: objectText)
        // readObject already verifies the bytes against their content address.
        // A recorded-digest drift is a revised result, not a missing one (R-42).
        return try readObject(objectID)
    }

    public struct InformationAdvancementWrite: Sendable {
        public let demandID: String
        public let stateID: String
        public let settlementID: String
        public let retrievalSettlementID: String
        public let actions: [String]
        public let result: Data
        public let advancedAt: Date

        public init(demandID: String, stateID: String, settlementID: String,
                    retrievalSettlementID: String, actions: [String],
                    result: Data, advancedAt: Date = Date()) {
            self.demandID = demandID; self.stateID = stateID
            self.settlementID = settlementID
            self.retrievalSettlementID = retrievalSettlementID
            self.actions = actions; self.result = result
            self.advancedAt = advancedAt
        }
    }

    /// Mark a demand advanced by a settled model result: links the settlement to
    /// the retrieval settlement it depends on, so invalidating retrieved inputs
    /// cascades into every result derived from them.
    @discardableResult
    public func recordInformationAdvancement(
        _ write: InformationAdvancementWrite
    ) throws -> String {
        let advancementID = UUID().uuidString
        return try transactionResult {
            try insertInfoAdvRows(write, advancementID: advancementID)
        }
    }

    /// Commit a Responses continuation whose child settlement already exists.
    /// Chat, advancement, the session link and summary are committed together
    /// against that exact valid settlement.
    @discardableResult
    public func commitChatTurnWithSettle(
        _ chatTurn: ChatTurnCommit, settlementID: String, stateID: String,
        modelIdentity: String, demandID: String, retrievalSettlementID: String,
        actions: [String], query: String
    ) throws -> Int64 {
        guard !settlementID.isEmpty, !stateID.isEmpty,
              !demandID.isEmpty, !retrievalSettlementID.isEmpty else {
            throw DatabaseError.sql("existing-settlement chat commit requires complete identity")
        }
        return try transactionResult {
            guard let producer = try settlementReceipt(settlementID),
                  producer.validity == "valid", producer.stateID == stateID else {
                throw DatabaseError.sql("existing Responses settlement is missing, invalid or bound to another state")
            }
            guard let retrieval = try settlementReceipt(retrievalSettlementID),
                  retrieval.validity == "valid",
                  retrieval.validationStatus == "IS_RETRIEVAL" else {
                throw DatabaseError.sql("Responses retrieval settlement is missing, invalid or not an IS retrieval")
            }
            let assistantID = try insertChatTurnRows(chatTurn)
            _ = try insertInfoAdvRows(.init(
                demandID: demandID, stateID: stateID, settlementID: settlementID,
                retrievalSettlementID: retrievalSettlementID,
                actions: actions, result: producer.payload))
            try insertChatSessionLink(
                sessionID: chatTurn.sessionID, stateID: stateID, modelIdentity: modelIdentity)
            _ = try recordSettleSummaryTx(
                settlementID: settlementID, sessionID: chatTurn.sessionID,
                query: query, settledAt: chatTurn.createdAt)
            return assistantID
        }
    }

    /// Caller owns the transaction so advancement can commit atomically with the
    /// settlement and child state that produced it.
    @discardableResult
    func insertInfoAdvRows(
        _ write: InformationAdvancementWrite,
        advancementID: String = UUID().uuidString
    ) throws -> String {
        let actionsJSON = (try? JSONSerialization.data(
            withJSONObject: write.actions, options: [.sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let resultJSON = String(decoding: write.result, as: UTF8.self)
        let now = Self.stamp(write.advancedAt)

        guard let demand = try informationDemand(demandID: write.demandID) else {
            throw InformationDemandError.missingDemand(write.demandID)
        }
        // A demand written for one execution state is not advanced by another
        // state's settlement: the advancement row and its edges would tie the
        // demand to a state that never asked it. A demand with no state (the
        // wire paths resolve without one) stays advanceable by any state.
        if let demandState = demand.stateID, demandState != write.stateID {
            throw InformationDemandError.demandStateMismatch(
                demandID: write.demandID, demandStateID: demandState,
                settlementStateID: write.stateID)
        }
        guard demand.retrievalSettlementID == write.retrievalSettlementID else {
            throw InformationDemandError.retrievalBindingMismatch(
                demandID: write.demandID,
                expected: demand.retrievalSettlementID ?? "",
                actual: write.retrievalSettlementID)
        }
        guard let retrieval = try settlementReceipt(write.retrievalSettlementID),
              retrieval.validity == "valid",
              retrieval.validationStatus == "IS_RETRIEVAL",
              try informationRetrievalPayload(demandID: write.demandID) != nil else {
            throw InformationDemandError.retrievalSettlementUnavailable(
                write.retrievalSettlementID)
        }
        guard let producer = try settlementReceipt(write.settlementID),
              producer.validity == "valid",
              producer.stateID == write.stateID else {
            throw InformationDemandError.producerSettlementUnavailable(write.settlementID)
        }

        func commitAdvancement(_ id: String) throws {
            try execBinding("""
            INSERT INTO information_advancements(
                advancement_id, demand_id, state_id, settlement_id,
                retrieval_settlement_id, actions_json, result_json, advanced_at)
            VALUES(?,?,?,?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, id)
                try bind(stmt, 2, write.demandID)
                try bind(stmt, 3, write.stateID)
                try bind(stmt, 4, write.settlementID)
                try bind(stmt, 5, write.retrievalSettlementID)
                try bind(stmt, 6, actionsJSON)
                try bind(stmt, 7, resultJSON)
                try bind(stmt, 8, now)
            }
            try execBinding("""
            INSERT INTO dependency_edges(from_settlement, to_settlement, kind)
            SELECT ?,?,?
            WHERE NOT EXISTS (
                SELECT 1 FROM dependency_edges
                WHERE from_settlement=? AND to_settlement=? AND kind='information-demand');
            """) { stmt in
                try bind(stmt, 1, write.settlementID)
                try bind(stmt, 2, write.retrievalSettlementID)
                try bind(stmt, 3, "information-demand")
                try bind(stmt, 4, write.settlementID)
                try bind(stmt, 5, write.retrievalSettlementID)
            }
            if let address = try settlementPayloadObject(write.retrievalSettlementID) {
                _ = try appendDependencyTx(
                    dependencyID: "settlement:\(write.settlementID) -> settlement:\(write.retrievalSettlementID)",
                    contentAddress: address,
                    reason: "information-demand")
            }
        }

        // A retry of the same answer is idempotent. A DIFFERENT child of the
        // same demand is a fork, not a conflict: the demand's parent (the
        // retrieval settlement, already pinned by the binding guard above)
        // stays, and a tool continuation advances from it to a new child. The
        // reader takes the newest row (`answeredDemand`, `ORDER BY rowid DESC`).
        let existing = try prepare("""
        SELECT advancement_id, state_id, settlement_id,
               retrieval_settlement_id, actions_json, result_json
        FROM information_advancements
        WHERE demand_id=? ORDER BY rowid DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(existing) }
        try bind(existing, 1, write.demandID)
        if try stepRowOrDone(existing) {
            func text(_ index: Int32) -> String {
                sqlite3_column_text(existing, index)
                    .map { String(cString: $0) } ?? ""
            }
            let existingID = text(0)
            let existingState = text(1)
            let existingSettlement = text(2)
            let existingRetrieval = text(3)
            let existingActions = text(4)
            let existingResult = text(5)
            if demand.state == "ADVANCED",
               existingState == write.stateID,
               existingSettlement == write.settlementID,
               existingRetrieval == write.retrievalSettlementID,
               existingActions == actionsJSON,
               existingResult == resultJSON {
                return existingID
            }
            guard demand.state == "ADVANCED",
                  existingRetrieval == write.retrievalSettlementID else {
                throw InformationDemandError.advancementConflict(
                    demandID: write.demandID,
                    existingSettlementID: existingSettlement,
                    requestedSettlementID: write.settlementID)
            }
            try commitAdvancement(advancementID)
            return advancementID
        }
        guard demand.state == "RESOLVED" else {
            throw InformationDemandError.invalidTransition(
                demandID: write.demandID, from: demand.state, to: "ADVANCED")
        }
        let changed = try execBinding("""
        UPDATE information_demands SET state='ADVANCED'
        WHERE demand_id=? AND state='RESOLVED' AND retrieval_settlement_id=?;
        """) { stmt in
            try bind(stmt, 1, write.demandID)
            try bind(stmt, 2, write.retrievalSettlementID)
        }
        guard changed == 1 else {
            let current = try informationDemand(demandID: write.demandID)?.state ?? "missing"
            throw InformationDemandError.invalidTransition(
                demandID: write.demandID, from: current, to: "ADVANCED")
        }
        try commitAdvancement(advancementID)
        return advancementID
    }
}
