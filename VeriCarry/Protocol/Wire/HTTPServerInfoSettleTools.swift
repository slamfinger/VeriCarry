import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {
    // MARK: - Settlement, consumption and reuse tools

    static func runInfoSettleTool(
        name: String, arguments: [String: Any],
        databaseURL: URL, clientIdentityID: String?
    ) throws -> [String: Any] {
        switch name {
        case "vericarry_is_declare_reuse":
            let db = try openESISDatabase(databaseURL)
            let settlementID = try requiredString(arguments, "settlement_id")
            guard Self.settlementIsVisible(
                to: clientIdentityID,
                storedClientIdentityID: try db.settlementClientIdentityID(settlementID),
                settlementExists: try db.settlementRecordExists(settlementID)
            ) else {
                throw InformationToolError.invalidArguments(
                    "settlement is not owned by this MCP client identity")
            }
            return Self.reuseContractReply(
                try Self.declareReuseContract(db, from: arguments))

        case "vericarry_es_consume":
            // No engine takes part: the reuse decision is made on the demand
            // basis, the declared sources and the dependency closure.
            let sessionID = try strictOptionalString(arguments, "session_id")
            let continuityID: String?
            if clientIdentityID == nil {
                continuityID = try requiredString(arguments, "continuity_id")
            } else {
                continuityID = nil
            }
            guard let identityScope = clientIdentityID ?? continuityID else {
                throw InformationToolError.invalidArguments("MCP client identity is required")
            }
            let requestID = try requiredString(arguments, "request_id")
            // The demand handle is a hint, not a gate (R-39): it is recorded
            // when the client sends it and never used to refuse the consume.
            let currentDemandID = try strictOptionalString(arguments, "current_demand_id")
            let query = try requiredString(arguments, "query")
            let rootIDs = try strictOptionalStringArray(arguments, "root_ids") ?? []
            let requestedSourceID = try strictOptionalString(arguments, "source_settlement_id")
            let requestedParentID = try strictOptionalString(arguments, "parent_state_id")
            let explicitPosition = try strictOptionalInteger(arguments, "position")
            if let explicitPosition, explicitPosition < 0 {
                throw InformationToolError.invalidArguments("position must be a non-negative integer")
            }
            let db = try openESISDatabase(databaseURL)

            // request_id, not the latest answer, selects an idempotent retry.
            // The key is scoped to this MCP client (or a legacy direct continuity).
            let consumerStateID = "mcp-consume-" + SettlementIdentityBinding.digest(
                identityScope + "\u{0}" + requestID)
            let existingConsumptions = try db.settlementConsumptions(
                consumerStateID: consumerStateID)
            let sourceSettlementID: String
            let sourceStateID: String
            if let existing = existingConsumptions.first {
                guard existingConsumptions.count == 1 else {
                    throw InformationToolError.invalidArguments(
                        "request_id has multiple consumption records; refusing ambiguous retry")
                }
                sourceSettlementID = existing.sourceSettlementID
                guard let receipt = try db.settlementReceipt(sourceSettlementID),
                      let recordedStateID = receipt.stateID else {
                    throw InformationToolError.invalidArguments(
                        "previously consumed source settlement is unavailable")
                }
                sourceStateID = recordedStateID
            } else {
                let answer: ESISDatabase.AnsweredDemand?
                if let clientIdentityID {
                    answer = try db.answeredDemand(
                        clientIdentityID: clientIdentityID, query: query)
                } else if let continuityID {
                    answer = try db.answeredDemand(
                        continuityID: continuityID, query: query)
                } else {
                    answer = nil
                }
                guard let answer else {
                    return [
                        "status": "miss",
                        "candidate_found": false,
                        "client_identity_id": clientIdentityID ?? "",
                        "continuity_id": continuityID ?? "",
                        "session_id": sessionID ?? "",
                        "query": query,
                        "model_calls": 0,
                    ]
                }
                sourceSettlementID = answer.answerSettlementID
                sourceStateID = answer.stateID
            }
            guard requestedSourceID == nil || requestedSourceID == sourceSettlementID else {
                throw InformationToolError.invalidArguments(
                    "source_settlement_id does not match the source pinned by this client/request")
            }
            if let requestedParentID, requestedParentID != sourceStateID {
                throw InformationToolError.invalidArguments(
                    "parent_state_id must be the ES that produced the answer being consumed")
            }
            guard let parentPosition = try db.executionStatePosition(sourceStateID) else {
                throw InformationToolError.invalidArguments(
                    "answer source execution state \(sourceStateID) is missing")
            }
            let consumerPosition = explicitPosition ?? (parentPosition + 1)

            // A repeated request ID resolves to the same consumer ES. Validate
            // immutable parameters before native idempotency admission.
            if try db.executionStatePosition(consumerStateID) != nil {
                let storedContinuity = try db.executionStateContinuityID(consumerStateID)
                let mismatches: [String] = [
                    try db.executionStateParentID(consumerStateID) == sourceStateID
                        ? nil : "parent_state",
                    try db.executionStateClientIdentityID(consumerStateID)
                        == (clientIdentityID ?? ESISDatabase.ownerNamespace)
                        ? nil : "client_identity",
                    clientIdentityID != nil || storedContinuity == continuityID
                        ? nil : "continuity",
                    try db.executionStatePosition(consumerStateID) == consumerPosition
                        ? nil : "position",
                ].compactMap { $0 }
                guard mismatches.isEmpty else {
                    throw InformationToolError.invalidArguments(
                        "request_id was already used with different consumer ES parameters: "
                            + mismatches.joined(separator: ", "))
                }
            }

            let outcome: SettlementConsumption.Outcome
            do {
                outcome = try SettlementConsumption.consume(
                    db: db,
                    request: .init(
                        sourceSettlementID: sourceSettlementID,
                        consumerStateID: consumerStateID,
                        consumerParentStateID: sourceStateID,
                        consumerPosition: consumerPosition,
                        sessionID: sessionID,
                        continuityID: continuityID,
                        clientIdentityID: clientIdentityID,
                        currentDemandID: currentDemandID,
                        existingDemandID: existingConsumptions.first?.demandID,
                        query: query,
                        rootIDs: rootIDs))
            } catch let refusal as SettlementConsumption.Refusal {
                throw InformationToolError.invalidArguments(
                    "settlement consumption refused: \(refusal)")
            }
            switch outcome {
            case .consumed(let receipt):
                return [
                    "status": "consumed",
                    "candidate_found": true,
                    "client_identity_id": clientIdentityID ?? "",
                    "continuity_id": continuityID ?? "",
                    "session_id": sessionID ?? "",
                    "query": query,
                    "value": receipt.value,
                    "source_settlement_id": receipt.sourceSettlementID,
                    "consumer_es_state_id": receipt.consumerStateID,
                    "consumer_settlement_id": receipt.consumerSettlementID,
                    "demand_id": receipt.demandID,
                    "current_demand_id": currentDemandID ?? "",
                    "canonical_digest": receipt.canonicalDigest,
                    "consumption_id": receipt.consumptionID,
                    "model_calls": receipt.modelCalls,
                    "reused_existing": receipt.reusedExisting,
                    "risk_notices": receipt.riskNotices.map { notice -> [String: Any] in
                        [
                            "code": notice.code,
                            "settlement_id": notice.settlementID,
                            "detail": notice.detail,
                        ]
                    },
                ]
            case .recompute(let reason):
                return [
                    "status": "recompute",
                    "candidate_found": true,
                    "client_identity_id": clientIdentityID ?? "",
                    "continuity_id": continuityID ?? "",
                    "session_id": sessionID ?? "",
                    "query": query,
                    "reason": reason,
                    "model_calls": 0,
                ]
            }

        case "vericarry_es_settle":
            // The execution state is bookkeeping, not a precondition: an IS
            // settlement records a semantic result, and reuse never depended on
            // the engine that produced it. A caller may name a state; when it
            // does not, one is minted from the submission the way consume mints
            // its consumer state, so a retry lands on the same row.
            let suppliedStateID = try strictOptionalString(arguments, "state_id")
            // Provenance only. A cloud agent cannot name a local tokenizer, and
            // the settlement's validity never depended on one.
            let model = (try strictOptionalString(arguments, "model")) ?? ""
            let tokenizer = (try strictOptionalString(arguments, "tokenizer")) ?? ""
            let output = try requiredString(arguments, "output")
            let sessionID = try strictOptionalString(arguments, "session_id")
            let requestedContinuityID = clientIdentityID == nil
                ? try strictOptionalString(arguments, "continuity_id") : nil
            let query = try strictOptionalString(arguments, "query")
            let parentStateID = try strictOptionalString(arguments, "parent_state_id")
            var operationKey = try strictOptionalString(arguments, "idempotency_key")
            let demandID = try strictOptionalString(arguments, "demand_id") ?? ""
            let retrievalID = try strictOptionalString(arguments, "retrieval_settlement_id") ?? ""
            let actions = try strictOptionalStringArray(arguments, "actions")
                ?? ["external.mcp.settle"]
            let dependencyEntries = try strictOptionalJSONArray(arguments, "dependencies") ?? []
            for entry in dependencyEntries {
                _ = try requiredString(entry, "dependency_id")
                _ = try requiredString(entry, "content_address")
                _ = try strictOptionalString(entry, "reason")
            }
            let reuseContract = try strictOptionalJSONObject(arguments, "reuse_contract")
            let declaredIdentity = try strictDeclaredSourceIdentity(from: arguments)
            let db = try openESISDatabase(databaseURL)
            let stateID: String
            let mintedState: Bool
            if let suppliedStateID,
               !suppliedStateID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stateID = suppliedStateID
                mintedState = false
            } else {
                stateID = "settle-" + SettlementIdentityBinding.digest(
                    (clientIdentityID ?? ESISDatabase.ownerNamespace) + "\u{0}"
                        + (query ?? "") + "\u{0}" + SettlementIdentityBinding.digest(output))
                mintedState = true
                if try db.executionStatePosition(stateID) == nil {
                    try db.recordExecutionState(
                        id: stateID, parentID: nil, modelIdentity: model,
                        tokenizerIdentity: tokenizer, graphManaged: false,
                        position: 0, continuationID: "mcp-" + UUID().uuidString,
                        anchor: "", lifecycle: "active", createdAt: Date(),
                        continuityID: nil, clientIdentityID: clientIdentityID)
                    RuntimeTraceLogger.shared.trace(
                        "[SETTLE] minted state=\(RuntimeTraceLogger.short(stateID))")
                } else if let owner = try db.executionStateClientIdentityID(stateID),
                          owner != clientIdentityID {
                    // The id is derived from this scope, so a row under it that
                    // belongs to someone else is a collision, not a retry.
                    throw InformationToolError.invalidArguments(
                        "state \(stateID) is not owned by this client identity")
                }
                // Idempotency without a caller-declared key: the same submission
                // is the same operation, and a different payload is a conflict.
                if operationKey == nil { operationKey = stateID }
            }
            let continuityID: String?
            if mintedState {
                continuityID = nil
            } else if let clientIdentityID {
                guard try db.executionStateClientIdentityID(stateID) == clientIdentityID else {
                    throw InformationToolError.invalidArguments(
                        "execution \(stateID) is not owned by this MCP client identity")
                }
                continuityID = nil
            } else {
                let begunContinuityID = try db.executionStateContinuityID(stateID)
                if let requestedContinuityID, let begunContinuityID,
                   requestedContinuityID != begunContinuityID {
                    throw InformationToolError.invalidArguments(
                        "execution \(stateID) belongs to continuity \(begunContinuityID), not \(requestedContinuityID)")
                }
                if let requestedContinuityID, begunContinuityID == nil {
                    try db.bindExecutionStateContinuityID(requestedContinuityID, to: stateID)
                }
                continuityID = requestedContinuityID ?? begunContinuityID
            }

            if let lifecycle = try db.executionStateLifecycle(stateID),
               lifecycle == "discarded" {
                throw InformationToolError.invalidArguments(
                    "execution \(stateID) was discarded and cannot settle")
            }
            guard let position = try db.executionStatePosition(stateID) else {
                throw InformationToolError.invalidArguments(
                    "execution \(stateID) was never begun; omit state_id so es/settle mints one")
            }
            // A settlement is bound to the result contract and its declared
            // sources, not to the engine that produced it. A differing or absent
            // model/tokenizer is recorded as provenance and never refused here.
            // Cross-path declarations make a retry idempotent: the common
            // entrance decides whether this submission reuses the existing
            // settlement, creates an explicitly declared new revision, or is
            // refused. Without a declaration the legacy rule stands — one
            // state settles once.
            let hasDeclaration = !declaredIdentity.isAbsent || operationKey != nil
            if !hasDeclaration, let settled = try db.latestSettlementID(forStateID: stateID) {
                throw InformationToolError.invalidArguments(
                    "execution \(stateID) already settled as \(settled); a state settles once")
            }

            guard demandID.isEmpty == retrievalID.isEmpty else {
                throw InformationToolError.invalidArguments(
                    "demand_id and retrieval_settlement_id must be supplied together")
            }
            if !retrievalID.isEmpty {
                if let clientIdentityID,
                   try db.settlementClientIdentityID(retrievalID) != clientIdentityID {
                    throw InformationToolError.invalidArguments(
                        "retrieval settlement is not owned by this MCP client identity")
                }
                guard let receipt = try db.settlementReceipt(retrievalID) else {
                    throw InformationToolError.invalidArguments(
                        "no such retrieval settlement: \(retrievalID)")
                }
                guard receipt.validity == "valid" else {
                    throw InformationToolError.invalidArguments(
                        "retrieval settlement \(retrievalID) is \(receipt.validity); a new result cannot cite it")
                }
            }
            let resolution = demandID.isEmpty
                ? nil
                : InformationLoop.Resolution(
                    demandID: demandID, stateID: stateID, reused: false,
                    hits: [], inputDigest: "", resultSHA256: "",
                    retrievalSettlementID: retrievalID, itemIDs: [],
                    staleItemIDs: [])

            // Declared sources are part of the settlement contract, so they are
            // validated before anything is written and committed in the same
            // transaction as the result: a settle never succeeds while dropping
            // a source it claims. An address must already be a sealed object —
            // the FK enforces it, and this turns that into a clear refusal.
            var declaredDependencies: [ESISDatabase.DeclaredDependency] = []
            for entry in dependencyEntries {
                guard let dependencyID = entry["dependency_id"] as? String,
                    !dependencyID.isEmpty
                else {
                    throw InformationToolError.invalidArguments(
                        "every dependency needs a non-empty dependency_id")
                }
                let address = (entry["content_address"] as? String) ?? ""
                guard !address.isEmpty else {
                    throw InformationToolError.invalidArguments(
                        "dependency \(dependencyID) has no content_address; cite the sealed object it relies on")
                }
                guard try db.objectRow(address) != nil else {
                    throw InformationToolError.invalidArguments(
                        "dependency \(dependencyID) cites \(address), which is not a sealed object; cite an existing object id such as a prior settlement's payload_sha256")
                }
                declaredDependencies.append(.init(
                    dependencyID: dependencyID, contentAddress: address,
                    reason: (try strictOptionalString(entry, "reason")) ?? "declared"))
            }

            let effectiveParentStateID: String?
            if let parentStateID {
                effectiveParentStateID = parentStateID
            } else {
                effectiveParentStateID = try db.executionStateParentID(stateID)
            }
            if let effectiveParentStateID, let clientIdentityID {
                let parentOwner = try db.executionStateClientIdentityID(effectiveParentStateID)
                guard parentOwner == clientIdentityID else {
                    throw InformationToolError.invalidArguments(
                        "parent execution is not owned by this MCP client identity")
                }
            }

            let turn = try InformationLoop(database: db).settleTurn(
                generatedText: output,
                resolution: resolution,
                stateID: stateID,
                parentStateID: effectiveParentStateID,
                position: position,
                modelIdentity: model,
                identity: .init(model: model, tokenizer: tokenizer),
                sessionID: sessionID,
                clientIdentityID: clientIdentityID,
                summaryQuery: query,
                actions: actions,
                declaredDependencies: declaredDependencies,
                sourceIdentity: declaredIdentity.isAbsent ? nil : declaredIdentity,
                operationKey: operationKey)

            // Publish the demand this result answers, so an exact repeat of the
            // same question in the same session can be served from the
            // settlement. Additive like the summary: the settlement above is
            // already authoritative, so a publish failure is reported instead
            // of turned into a false "settle failed". A settle that already
            // advanced a retrieval demand needs no publish.
            var publishedDemandID = ""
            var demandError = ""
            if turn.advancementID.isEmpty,
                let query,
                sessionID != nil || continuityID != nil || clientIdentityID != nil
            {
                do {
                    publishedDemandID = try db.recordAnsweredDemand(
                        stateID: turn.stateID,
                        sessionID: sessionID ?? "client:\(clientIdentityID ?? continuityID ?? "")",
                        query: query,
                        settlementID: turn.settlementID,
                        actions: actions,
                        continuityID: continuityID,
                        clientIdentityID: clientIdentityID)
                } catch {
                    demandError = String(describing: error)
                }
            }

            // The settle request may carry the reuse terms inline, so a caller
            // that already knows them declares in one step instead of two. This
            // is additive: the settlement is already authoritative, so a refused
            // declaration is reported beside it instead of turning into a false
            // "settle failed".
            var reuseReply: [String: Any] = [:]
            var reuseError = ""
            if let terms = reuseContract {
                do {
                    reuseReply = Self.reuseContractReply(
                        try Self.declareReuseContract(
                            db, from: terms, settlementID: turn.settlementID,
                            defaultQuery: query))
                } catch {
                    reuseError = String(describing: error)
                }
            }

            // Read the dependencies back from the store: the reply reports what
            // was committed with the settlement, not what the caller asked for.
            let dependencyRows = try db.settlementDependencies(
                settlementID: turn.settlementID)
            return [
                "settlement_id": turn.settlementID,
                "state_id": turn.stateID,
                "client_identity_id": clientIdentityID ?? "",
                "continuity_id": continuityID ?? "",
                "advancement_id": turn.advancementID,
                "reused": turn.reused,
                "demand_id": publishedDemandID,
                "demand_error": demandError,
                "payload_sha256": try db.settlementPayloadDigest(turn.settlementID) ?? "",
                "validity": try db.settlementValidity(turn.settlementID),
                "summary_recorded": try db.settlementSummary(
                    settlementID: turn.settlementID) != nil,
                "reuse_contract": reuseReply.isEmpty ? NSNull() : reuseReply,
                "reuse_contract_error": reuseError,
                "dependencies": dependencyRows.map { entry -> [String: Any] in
                    [
                        "dependency_id": entry.dependencyID,
                        "revision": entry.revision,
                        "content_address": entry.contentAddress,
                    ]
                },
            ]

        default:
            throw InformationToolError.unknownTool(name)
        }
    }
}
