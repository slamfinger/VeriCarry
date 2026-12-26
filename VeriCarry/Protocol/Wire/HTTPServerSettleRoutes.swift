import Foundation
import LOCALBCore
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Settlement, consumption and reuse endpoints routed through the shared IS/ES tool implementation.
extension HTTPServer {
    /// The HTTP door onto one MCP tool. A client that speaks plain HTTP — no MCP
    /// configuration, no tool registry — asks and reports through the same
    /// implementation the tool path uses, so the two cannot drift.
    func handleVericarryToolBridge(
        _ request: HTTPRequest, context: ConnectionContext,
        tool: String, errorCode: String
    ) async throws {
        guard !request.body.isEmpty,
            let arguments = try? JSONSerialization.jsonObject(with: request.body)
                as? [String: Any]
        else {
            sendJSON(
                ["error": "INVALID_BODY", "detail": "a JSON object is required"],
                status: 400, on: context.connection, context: context)
            return
        }
        do {
            let scope = context.clientIdentityID ?? ESISDatabase.ownerNamespace
            let result = try HTTPServer.runInfoTool(
                name: tool, arguments: arguments, clientIdentityID: scope)
            sendJSON(result, status: 200, on: context.connection, context: context)
        } catch let error as InformationToolError {
            sendJSON(
                ["error": errorCode, "detail": String(describing: error)],
                status: 400, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": errorCode, "detail": String(describing: error)],
                status: 500, on: context.connection, context: context)
        }
    }

    /// POST /v1/vericarry/is/declare-reuse — declare the reuse terms of one settled
    /// result, so it becomes consumable verbatim. Body:
    /// `{"settlement_id": "...", "contract_id": "...", "demand_class": "...",
    /// "contract_version": "...", "query": "...", "root_ids": [...],
    /// "extract_field": "content"}`. Runs the SAME library call as the MCP tool
    /// `vericarry_is_declare_reuse` (`Self.declareReuseContract`), so there is no
    /// second declaration authority. A missing term, an unknown settlement or a
    /// changed re-declaration is a 400 with the refusal in `detail` — never a
    /// silent success, and never a declaration the product made by itself.
    func handleDeclareReuseRequest(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        guard !request.body.isEmpty,
            let terms = try? JSONSerialization.jsonObject(with: request.body)
                as? [String: Any]
        else {
            sendJSON(
                ["error": "INVALID_BODY",
                 "detail": "a JSON object of reuse terms is required"],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            if let settlementID = terms["settlement_id"] as? String {
                let requestedClientID = context.clientIdentityID ?? ESISDatabase.ownerNamespace
                let storedClientID = try db.settlementClientIdentityID(settlementID)
                guard Self.settlementIsVisible(
                    to: requestedClientID, storedClientIdentityID: storedClientID,
                    settlementExists: try db.settlementRecordExists(settlementID))
                else {
                    sendJSON(["error": "REUSE_DECLARATION_REFUSED",
                              "detail": "settlement is not in this Client namespace"],
                             status: 404, on: context.connection, context: context)
                    return
                }
            }
            sendJSON(
                Self.reuseContractReply(
                    try Self.declareReuseContract(db, from: terms)),
                status: 200, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": "REUSE_DECLARATION_REFUSED", "detail": "\(error)"],
                status: 400, on: context.connection, context: context)
        }
    }

    /// POST /v1/vericarry/is/reconcile — re-derive validity for registered roots.
    /// Body is optional: {"category": "work", "max_age_seconds": 0}.
    func handleVericarryReconcile(
        _ request: HTTPRequest, context: ConnectionContext
    ) async throws {
        let arguments: (category: String, maxAgeSeconds: Double)
        do {
            arguments = try Self.reconcileArguments(request.body)
        } catch {
            sendJSON(
                ["error": "INVALID_BODY", "detail": String(describing: error)],
                status: 400, on: context.connection, context: context)
            return
        }
        guard let db = try? ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: false)
        else {
            sendJSON(
                ["error": "DATABASE_UNAVAILABLE"],
                status: 503, on: context.connection, context: context)
            return
        }
        do {
            let result = try db.reconcileRegisteredRoots(
                category: arguments.category, minAgeSeconds: arguments.maxAgeSeconds)
            sendJSON(
                [
                    "category": arguments.category,
                    "root_count": result.rootCount,
                    "settled_roots": result.settledRoots,
                    "fresh_roots": result.freshRoots,
                    "missing_roots": result.missingRoots,
                    "unlocatable_roots": result.unlocatableRoots,
                    "failed_roots": result.failedRoots,
                    "scanned": result.scanned,
                    "reused": result.reused,
                    "changed": result.changed,
                    "removed": result.removed,
                    "invalidated_settlements": result.invalidatedSettlements,
                ],
                status: 200, on: context.connection, context: context)
        } catch {
            sendJSON(
                ["error": "RECONCILE_FAILED", "detail": "\(error)"],
                status: 500, on: context.connection, context: context)
        }
    }

    /// An absent body means the defaults; a present body must be a JSON object
    /// with well-typed fields. A malformed body must not silently run the
    /// default reconcile while the caller believes its parameters applied.
    static func reconcileArguments(
        _ body: Data
    ) throws -> (category: String, maxAgeSeconds: Double) {
        var category = "work"
        var maxAge: Double = 0
        guard !body.isEmpty else { return (category, maxAge) }
        guard let object = try? JSONSerialization.jsonObject(with: body)
            as? [String: Any]
        else {
            throw InformationToolError.invalidArguments(
                "a JSON object is required when a body is present")
        }
        if let value = object["category"] {
            guard let text = value as? String, !text.isEmpty else {
                throw InformationToolError.invalidArguments(
                    "category must be a non-empty string")
            }
            category = text
        }
        if let value = object["max_age_seconds"] {
            guard let number = value as? Double, number >= 0 else {
                throw InformationToolError.invalidArguments(
                    "max_age_seconds must be a number >= 0")
            }
            maxAge = number
        }
        return (category, maxAge)
    }
}
