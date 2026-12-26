import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - ES demand / IS settlement seam

    public struct InformationDemandRow: Equatable, Sendable {
        public let demandID: String
        public let stateID: String?
        public let sessionID: String?
        public let continuityID: String?
        public let clientIdentityID: String?
        public let query: String
        public let inputDigest: String
        public let retrievalSettlementID: String?
        public let state: String
        /// The exact root scope used by the resolved IS retrieval (nil for non-retrieval demands).
        public let rootIDs: [String]?
    }

    public enum InformationDemandError: Error, Equatable {
        case missingDemand(String)
        case invalidTransition(demandID: String, from: String, to: String)
        case retrievalBindingMismatch(demandID: String, expected: String, actual: String)
        case retrievalSettlementUnavailable(String)
        case retrievalPayloadConflict(
            demandID: String, existingSHA256: String, requestedSHA256: String)
        /// The source a retrieval read is no longer the source the index holds:
        /// a root settlement committed between the read and this write. Nothing
        /// from the stale read is persisted; the caller must resolve again
        /// against the new revision.
        case sourceRevisionChanged(rootID: String, relativePath: String,
                                   expectedDigest: String, actualDigest: String?)
        case producerSettlementUnavailable(String)
        case advancementConflict(
            demandID: String, existingSettlementID: String, requestedSettlementID: String)
        /// The demand row is bound to another execution state than the one the
        /// advancing settlement was written for.
        case demandStateMismatch(
            demandID: String, demandStateID: String, settlementStateID: String)
    }

    /// The settlement that most recently answered this exact question in this
    /// information scope, together with the retrieval settlement the demand was
    /// resolved against. Read-only: the protocol-layer gate decides whether the
    /// answer may be served without a model call.
    public struct AnsweredDemand: Equatable, Sendable {
        public let demandID: String
        public let answerSettlementID: String
        public let retrievalSettlementID: String?
        public let stateID: String
        public let advancedAt: String
    }

    /// The scope column of the `answeredDemand(s:)` family. The raw value is
    /// interpolated into the shared SELECT, so it is a closed enum rather than
    /// a caller string.
    private enum AnsweredDemandScope: String {
        case session = "session_id"
        case clientIdentity = "client_identity_id"
        case continuity = "continuity_id"
    }

    /// The shared engine of the `answeredDemand(s:)` family: one SELECT and one
    /// row mapping, with the scope column and the client-identity ownership
    /// guard as the only variables. Single mode surfaces an empty settlement
    /// identifier as "no answer"; list mode refuses it loudly (a published
    /// answer without its settlement is corruption, not absence).
    private func answeredDemandRows(
        _ scope: AnsweredDemandScope, scopeValue: String, query: String,
        requireSameIdentityOwner: Bool = false, single: Bool
    ) throws -> [AnsweredDemand] {
        let ownership = requireSameIdentityOwner ? """
          AND EXISTS (
              SELECT 1 FROM settlements s
              JOIN execution_states owner ON owner.state_id=s.state_id
              WHERE s.settlement_id=a.settlement_id
                AND owner.client_identity_id=d.client_identity_id)
        """ : ""
        let stmt = try prepare("""
        SELECT d.demand_id, a.settlement_id, d.retrieval_settlement_id,
               a.state_id, a.advanced_at
        FROM information_demands d
        JOIN information_advancements a ON a.demand_id=d.demand_id
        WHERE d.\(scope.rawValue)=? AND d.query=? AND d.state='ADVANCED'\(ownership)
        ORDER BY a.rowid DESC\(single ? " LIMIT 1" : "");
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, scopeValue)
        try bind(stmt, 2, query)
        var rows: [AnsweredDemand] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            let settlementID = text(1) ?? ""
            guard !settlementID.isEmpty else {
                if single { return rows }
                throw DatabaseError.sql(
                    "answeredDemands: published answer has an empty settlement identifier")
            }
            rows.append(AnsweredDemand(
                demandID: text(0) ?? "",
                answerSettlementID: settlementID,
                retrievalSettlementID: text(2), stateID: text(3) ?? "",
                advancedAt: text(4) ?? ""))
        }
        return rows
    }

    public func answeredDemand(sessionID: String, query: String) throws -> AnsweredDemand? {
        try answeredDemandRows(.session, scopeValue: sessionID, query: query, single: true).first
    }

    /// The latest answer across every Agent session belonging to one MCP client.
    /// This intentionally is not pinned to the current retrieval demand ID:
    /// the current demand proves what was searched now, while the older answer's
    /// reuse contract (query/root basis plus live source/dependency validity)
    /// decides whether it may be consumed. A changed chat watermark alone does
    /// not revoke an otherwise valid answer within this same MCP identity.
    public func answeredDemand(
        clientIdentityID: String, query: String
    ) throws -> AnsweredDemand? {
        try answeredDemandRows(
            .clientIdentity, scopeValue: clientIdentityID, query: query,
            requireSameIdentityOwner: true, single: true).first
    }

    /// The latest answer for one stable logical Agent continuity. The
    /// transient MCP session is deliberately absent from this lookup.
    public func answeredDemand(
        continuityID: String, query: String
    ) throws -> AnsweredDemand? {
        try answeredDemandRows(.continuity, scopeValue: continuityID, query: query, single: true).first
    }

    /// Every published answer for one exact session/question pair, in
    /// advancement order. Answer-reuse freshness excludes all of these
    /// answer summaries and their exact question/answer chat rows: after a
    /// replacement answer is committed, older answers must remain excluded too.
    public func answeredDemands(
        sessionID: String, query: String
    ) throws -> [AnsweredDemand] {
        try answeredDemandRows(.session, scopeValue: sessionID, query: query, single: false)
    }

    /// Every published answer in one stable logical continuity, newest first.
    public func answeredDemands(
        continuityID: String, query: String
    ) throws -> [AnsweredDemand] {
        try answeredDemandRows(.continuity, scopeValue: continuityID, query: query, single: false)
    }

    /// Publish the demand a settlement answers, so an exact repeat of the same
    /// question in the same session is serveable from the settlement without a
    /// model call. The advancement names the answer settlement and no retrieval
    /// settlement: a result produced without retrieval has no retrieval row, and
    /// the answer's own validity is then the whole dependency check.
    ///
    /// An invalid settlement is never published — a demand row must not outlive
    /// the validity of the result it points at.
    @discardableResult
    public func recordAnsweredDemand(
        stateID: String,
        sessionID: String,
        query: String,
        settlementID: String,
        actions: [String],
        continuityID: String? = nil,
        clientIdentityID: String? = ESISDatabase.ownerNamespace,
        advancedAt: Date = Date()
    ) throws -> String {
        let demandID = UUID().uuidString
        let advancementID = UUID().uuidString
        let requestIdentity = clientIdentityID.map { "client:\($0)" }
            ?? continuityID.map { "continuity:\($0)" }
            ?? "session:\(sessionID)"
        var scope: [String: String] = ["session_id": sessionID]
        if let continuityID { scope = ["continuity_id": continuityID] }
        if let clientIdentityID { scope = ["client_identity_id": clientIdentityID] }
        let inputDigest = NativeSHA256.hexDigest(
            Data((try Self.canonicalJSON(["query": query, "scope": scope])).utf8))
        let actionsJSON = (try? JSONSerialization.data(
            withJSONObject: actions, options: [.sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let now = Self.stamp(advancedAt)

        if let hook = beforeAnsweredDemandTransactionForTesting {
            beforeAnsweredDemandTransactionForTesting = nil
            hook()
        }

        return try transactionResult {
            guard let receipt = try settlementReceipt(settlementID),
                  receipt.validity == "valid" else {
                throw DatabaseError.sql(
                    "settlement \(settlementID) is not valid; a demand cannot be published for it")
            }
            guard receipt.stateID == stateID else {
                throw DatabaseError.sql(
                    "settlement \(settlementID) is bound to state \(receipt.stateID ?? "<none>"), not \(stateID)")
            }
            let resultJSON = String(decoding: receipt.payload, as: UTF8.self)

            // Client-scoped retries are stable across Agent sessions.
            let existing = try prepare("""
            SELECT d.demand_id FROM information_demands d
            JOIN information_advancements a ON a.demand_id=d.demand_id
            WHERE d.request_identity=? AND d.query=? AND d.state='ADVANCED'
              AND a.settlement_id=?
            ORDER BY a.advanced_at DESC, a.advancement_id DESC LIMIT 1;
            """)
            defer { sqlite3_finalize(existing) }
            try bind(existing, 1, requestIdentity)
            try bind(existing, 2, query)
            try bind(existing, 3, settlementID)
            let found = try stepRowOrDone(existing)
            let existingDemandID = found
                ? sqlite3_column_text(existing, 0).map { String(cString: $0) } : nil
            try reset(existing)
            if let existingDemandID { return existingDemandID }

            try execBinding("""
            INSERT INTO information_demands(
                demand_id, state_id, session_id, continuation_point, query,
                required_item_ids_json, pending_obligations_json,
                continuation_conditions_json, input_digest, retrieval_demand_id,
                retrieval_settlement_id, state, created_at, request_identity,
                continuity_id, client_identity_id)
            VALUES(?,?,?,'settled-answer',?,'[]','[]','[]',?,NULL,NULL,'ADVANCED',?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, demandID)
                try bind(stmt, 2, stateID)
                try bind(stmt, 3, sessionID)
                try bind(stmt, 4, query)
                try bind(stmt, 5, inputDigest)
                try bind(stmt, 6, now)
                try bind(stmt, 7, requestIdentity)
                try bind(stmt, 8, continuityID)
                try bind(stmt, 9, clientIdentityID)
            }
            try execBinding("""
            INSERT INTO information_advancements(
                advancement_id, demand_id, state_id, settlement_id,
                retrieval_settlement_id, actions_json, result_json, advanced_at)
            VALUES(?,?,?,?,NULL,?,?,?);
            """) { stmt in
                try bind(stmt, 1, advancementID)
                try bind(stmt, 2, demandID)
                try bind(stmt, 3, stateID)
                try bind(stmt, 4, settlementID)
                try bind(stmt, 5, actionsJSON)
                try bind(stmt, 6, resultJSON)
                try bind(stmt, 7, now)
            }
            return demandID
        }
    }
}
