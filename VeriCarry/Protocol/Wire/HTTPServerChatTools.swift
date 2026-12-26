import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {
    // MARK: - Chat round and correction tools

    static func runChatTool(
        name: String, arguments: [String: Any],
        databaseURL: URL, clientIdentityID: String?
    ) throws -> [String: Any] {
        switch name {
        case "vericarry_chat_round":
            // A round written by somebody else's model: recorded with external
            // provenance, then verified in the same call. The two steps are kept
            // separate because only (session, request) pairs that carry BOTH
            // sides may be promoted — verification is not a caller argument.
            // Session is a name, not a credential: a client that cannot name its
            // own scope still gets its round recorded under the identity it
            // authenticated with, and the reply says which name was used.
            // The deleted MCP facade used to namespace session_id before
            // dispatch (26ce7751); the HTTP door must keep that rule, or a
            // Client names an Owner session and writes into its memory. The
            // provider hint is read from the name the caller gave, before the
            // opaque client-identity prefix is added.
            let namedSessionID = try strictOptionalString(arguments, "session_id")
                ?? Self.derivedSessionID(clientIdentityID: clientIdentityID)
            let sessionID = Self.scopedClientSessionID(
                namedSessionID,
                clientIdentityID: clientIdentityID ?? ESISDatabase.ownerNamespace)
            let requestID = try requiredString(arguments, "request_id")
            let userText = try requiredString(arguments, "user")
            let assistantText = try requiredString(arguments, "assistant")
            let boundary = try strictOptionalString(arguments, "boundary")
            let model = try strictOptionalString(arguments, "model")
            let declaredProvider = try strictOptionalString(arguments, "provider")
            if arguments["turn_index"] != nil {
                throw InformationToolError.invalidArguments(
                    "turn_index is server-owned and must not be supplied by the client")
            }
            // A boundary is not a courtesy note: a round that states no limit
            // reads as if it had none. It travels with the reply under one
            // heading, and its absence is reported in the result instead of
            // being silently allowed.
            let storedText = ChatRoundText.compose(
                assistant: assistantText, boundary: boundary)
            let boundaryStated = ChatRoundText.statesBoundary(
                assistant: assistantText, boundary: boundary)
            // Provider is provenance metadata, not an owner or reuse credential.
            // mcpToolCall preserves a known provider from the unscoped session id
            // before it adds the opaque client-identity namespace.
            let provider: String
            if let declared = declaredProvider {
                provider = declared
            } else {
                provider = Self.providerHint(forSessionID: namedSessionID) ?? "unknown"
            }
            let createdAt = Date()
            let db = try openESISDatabase(databaseURL)
            let userID = try db.recordExternalTurn(
                sessionID: sessionID, provider: provider, requestID: requestID,
                userText: userText, model: model, createdAt: createdAt)
            let assistantID = try db.recordExternalResponse(
                sessionID: sessionID, provider: provider, requestID: requestID,
                assistantText: storedText, model: model, createdAt: createdAt)
            let promoted = try db.verifyExternalTurn(
                sessionID: sessionID, requestID: requestID, verifiedAt: createdAt)
            let rows = try db.chatTurnProvenance(
                sessionID: sessionID, requestID: requestID)
            let question = InformationLoop.retrievalQuery(
                from: HTTPServer.embeddedPrimaryQuestion(userText) ?? userText)
            let decision = try db.settleLiveTurn(
                sessionID: sessionID, requestID: requestID,
                question: question, answer: storedText, declaredAux: false,
                transcriptAuxiliary: HTTPServer.embeddedPrimaryQuestion(userText) != nil
                    && assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
                        == "NO_SUGGESTION",
                at: createdAt)
            let report = try db.turnLedger(
                sessionID: sessionID, turnIndex: decision.turnIndex ?? 0)
            let ledger: [String: Any] = [
                "turn_index": decision.turnIndex.map { $0 as Any } ?? NSNull(),
                "entered": report.entered,
                "highest": report.highest,
                "missing": report.missing,
                "continuous": report.isContinuous,
                "conflict": report.conflict ?? "",
                "disposition": decision.disposition,
                "basis": decision.basis,
                "evidence": decision.evidence ?? "",
            ]
            if decision.schedulesDigest, let turnIndex = decision.turnIndex {
                NotificationCenter.default.post(
                    name: .vericarryTurnRecorded, object: nil)
                TurnDigestScheduler.schedule(
                    sessionID: sessionID, turnIndex: turnIndex,
                    question: question, answer: storedText)
            }
            var response: [String: Any] = [
                "session_id": sessionID,
                "request_id": requestID,
                "provider": provider,
                "message_ids": [userID, assistantID],
                "rows_promoted": promoted,
                "boundary_stated": boundaryStated,
                "rows": rows.map { row -> [String: Any] in
                    [
                        "message_id": row.messageID,
                        "role": row.role,
                        "turn_state": row.turnState,
                        "source_kind": row.sourceKind,
                        "source_provider": row.sourceProvider ?? "",
                        "content_sha256": row.contentSHA256,
                        "eligible": row.isEligible,
                    ]
                },
            ]
            response["turn_ledger"] = ledger
            return response

        case "vericarry_chat_correct":
            // Conflict rejection enforces "no overwrite" only; correct content still
            // needs a legal exit, or a miswritten body is stuck forever in error.
            // An omitted session is resolved from the request id it belongs to:
            // the name identifies a scope, it does not authorize the write.
            let requestedSessionID = try strictOptionalString(arguments, "session_id")
            let requestID = try requiredString(arguments, "request_id")
            let role = try strictOptionalString(arguments, "role") ?? "assistant"
            guard role == "user" || role == "assistant" else {
                throw InformationToolError.invalidArguments("role must be user or assistant")
            }
            let text = try requiredString(arguments, "text")
            let reason = try requiredString(arguments, "reason")
            let actor = try requiredString(arguments, "actor")
            let db = try openESISDatabase(databaseURL)
            // Same namespace rule as the round write: a Client's correction
            // lands in its own scope. A request-id lookup that resolves to
            // another namespace is re-scoped here, finds no row there, and
            // refuses — the name never authorizes a cross-namespace write.
            let resolvedSessionID = try requestedSessionID
                ?? db.chatSessionID(requestID: requestID, role: role)
                ?? Self.derivedSessionID(clientIdentityID: clientIdentityID)
            let sessionID = Self.scopedClientSessionID(
                resolvedSessionID,
                clientIdentityID: clientIdentityID ?? ESISDatabase.ownerNamespace)
            let correction = try db.correctChatMessage(
                sessionID: sessionID, requestID: requestID, role: role,
                correctedText: text, reason: reason, actor: actor)
            // A correction invalidates this round's derived digest (deleted at the DB
            // layer), so recompute immediately instead of parking it on the missing-
            // digest ledger: a stale digest leaves two contradictory representations.
            if let turn = correction.invalidatedTurnIndex {
                let question = try Self.correctedTurnQuestion(
                    db: db, sessionID: sessionID, requestID: requestID)
                TurnDigestScheduler.schedule(
                    sessionID: sessionID, turnIndex: turn,
                    question: question, answer: text)
            }
            let rows = try db.chatTurnProvenance(
                sessionID: sessionID, requestID: requestID)
            var response: [String: Any] = [
                "session_id": sessionID,
                "request_id": requestID,
                "role": role,
                "correction_id": correction.correctionID,
                "message_id": correction.messageID,
                "previous_sha256": correction.previousSHA256,
                "corrected_sha256": correction.correctedSHA256,
                "reason": correction.reason,
                "actor": correction.actor,
                "corrected_at": correction.correctedAt,
                "corrections": try db.chatCorrections(
                    sessionID: sessionID, requestID: requestID, role: role).count,
                "rows": rows.map { row -> [String: Any] in
                    [
                        "message_id": row.messageID,
                        "role": row.role,
                        "turn_state": row.turnState,
                        "source_kind": row.sourceKind,
                        "content_sha256": row.contentSHA256,
                        "eligible": row.isEligible,
                    ]
                },
            ]
            // Set only when a round's digest was really deleted; 0 is never a round id.
            if let turn = correction.invalidatedTurnIndex {
                response["digest_invalidated_turn"] = turn
            }
            return response

        default:
            throw InformationToolError.unknownTool(name)
        }
    }

    /// The user question of a corrected turn, for digest rescheduling. A missing
    /// row is a legitimate empty question; a SQLite execution failure must
    /// propagate to the MCP error path, never collapse into semantic input.
    static func correctedTurnQuestion(
        db: ESISDatabase, sessionID: String, requestID: String
    ) throws -> String {
        try db.chatMessageText(
            sessionID: sessionID, requestID: requestID, role: "user") ?? ""
    }

    /// The provider a session-id prefix implies. The prefixes are the ledger
    /// convention every writer uses (`codex-`/`zcode-`/`qoder-`, plus the
    /// legacy `qoder:` form); anything else has no hint and the caller decides
    /// what absence means.
    static func providerHint(forSessionID sessionID: String) -> String? {
        if sessionID.hasPrefix("codex-") { return "codex" }
        if sessionID.hasPrefix("zcode-") { return "zcode" }
        if sessionID.hasPrefix("qoder-") || sessionID.hasPrefix("qoder:") { return "qoder" }
        return nil
    }
}
