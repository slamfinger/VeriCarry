import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {
    // MARK: - Read tools: search, research, status, roots, reconcile, settlement read

    static func runInfoReadTool(
        name: String, arguments: [String: Any],
        databaseURL: URL, clientIdentityID: String?
    ) throws -> [String: Any] {
        switch name {
        case "vericarry_is_search":
            return try Self.runInfoSearch(
                arguments: arguments, databaseURL: databaseURL,
                clientIdentityID: clientIdentityID)

        case "vericarry_external_research":
            return try ExternalResearch.run(
                arguments: arguments, databaseURL: databaseURL,
                clientIdentityID: clientIdentityID)

        case "vericarry_is_status":
            return try Self.runInfoStatus(
                arguments: arguments, databaseURL: databaseURL)

        case "vericarry_roots_list":
            let category = try strictOptionalString(arguments, "category") ?? "work"
            let db = try openESISDatabase(databaseURL)
            return [
                "roots": try db.listRoots(category: category).map { row -> [String: Any] in
                    [
                        "root_id": row.rootID,
                        "category": row.category,
                        "display_name": row.displayName ?? "",
                        "locator_type": row.locatorType ?? "",
                        "status": row.status,
                    ]
                }
            ]

        case "vericarry_root_register":
            guard let rawPath = arguments["path"] as? String,
                rawPath.hasPrefix("/"), !rawPath.isEmpty
            else {
                throw InformationToolError.invalidArguments("path must be an absolute directory")
            }
            let standardized = (rawPath as NSString).standardizingPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: standardized, isDirectory: &isDir), isDir.boolValue
            else {
                throw InformationToolError.invalidArguments("not a directory: \(standardized)")
            }
            let db = try openESISDatabase(databaseURL)
            let rootID = "work-" + stableRootID(forPath: standardized)
            try db.upsertRoot(
                rootID: rootID, category: "work", displayName: standardized,
                locatorType: "path", status: "registered")
            let settle = try db.settleWorkRootContents(
                rootID: rootID, rootURL: URL(fileURLWithPath: standardized),
                carryText: false)
            let names = try db.importDirectoryNames(
                rootID: rootID, rootURL: URL(fileURLWithPath: standardized))
            return [
                "root_id": rootID,
                "path": standardized,
                "registered": true,
                "name_import": [
                    "files": names.files,
                    "inserted": names.inserted,
                    "refreshed": names.refreshed,
                    "missing": names.missing,
                ],
                "content_settle": [
                    "scanned": settle.scanned,
                    "reused": settle.reused,
                    "settled": settle.settled,
                    "skipped": settle.skippedBinaryOrLarge,
                    "removed": settle.removed,
                    "index_only": settle.indexOnly,
                ],
            ]

        case "vericarry_is_reconcile":
            let category = try strictOptionalString(arguments, "category") ?? "work"
            let db = try openESISDatabase(databaseURL)
            let report = try db.reconcileRegisteredRoots(category: category)
            return [
                "root_count": report.rootCount,
                "settled_roots": report.settledRoots,
                "fresh_roots": report.freshRoots,
                "missing_roots": report.missingRoots,
                "failed_roots": report.failedRoots,
                "scanned": report.scanned,
                "reused": report.reused,
                "changed": report.changed,
                "removed": report.removed,
                "invalidated_settlements": report.invalidatedSettlements,
            ]

        case "vericarry_is_settlement":
            guard let settlementID = arguments["settlement_id"] as? String,
                !settlementID.isEmpty
            else {
                throw InformationToolError.invalidArguments("settlement_id is required")
            }
            let db = try openESISDatabase(databaseURL)
            guard Self.settlementIsVisible(
                to: clientIdentityID,
                storedClientIdentityID: try db.settlementClientIdentityID(settlementID),
                settlementExists: try db.settlementRecordExists(settlementID)
            ) else {
                throw InformationToolError.invalidArguments(
                    "settlement is not owned by this MCP client identity")
            }
            guard let receipt = try db.settlementReceipt(settlementID) else {
                throw InformationToolError.invalidArguments(
                    "no such settlement: \(settlementID)")
            }
            // A payload is arbitrary result bytes. Decode strictly: an invalid
            // sequence becomes `\u{FFFD}` and the text no longer matches
            // `payload_sha256`; the HTTP settlement route already falls back to
            // base64 (`vericarryPayloadFields`), and this tool must not hand out
            // a lossy spelling. The `encoding` / `payload` pair is added so the
            // shape stays stable for both encodings.
            var response: [String: Any] = [
                "settlement_id": receipt.settlementID,
                "state_id": receipt.stateID ?? "",
                "payload_sha256": receipt.payloadSHA256,
                "validity": receipt.validity,
                "settled_at": receipt.settledAt ?? "",
                "summary": receipt.summary.map { summary -> [String: Any] in
                    [
                        "text": summary.summary,
                        "sha256": summary.summarySHA256,
                        "object_id": summary.summaryObjectID,
                        "query": summary.query,
                        "source_payload_digest": summary.sourcePayloadDigest,
                    ]
                } ?? NSNull(),
                "bindings": receipt.bindings,
                "dependencies": receipt.dependencies.map { entry -> [String: Any] in
                    [
                        "dependency_id": entry.dependencyID,
                        "revision": entry.revision,
                        "reason": entry.reason,
                    ]
                },
                "risk_notices": receipt.riskNotices.map { notice -> [String: Any] in
                    [
                        "code": notice.code,
                        "settlement_id": notice.settlementID,
                        "detail": notice.detail,
                    ]
                },
            ]
            if let text = String(data: receipt.payload, encoding: .utf8) {
                response["encoding"] = "utf8"
                response["payload"] = text
            } else {
                response["encoding"] = "base64"
                response["payload"] = receipt.payload.base64EncodedString()
            }
            return response

        default:
            throw InformationToolError.unknownTool(name)
        }
    }

    /// Canonical IS search operation and wire-independent response payload.
    /// Both HTTP and MCP call this exact implementation.
    static func runInfoSearch(
        arguments: [String: Any], databaseURL: URL,
        clientIdentityID: String? = ESISDatabase.ownerNamespace
    ) throws -> [String: Any] {
        guard let query = arguments["query"] as? String,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw InformationToolError.invalidArguments("query is required")
        }
        let sessionID = try strictOptionalString(arguments, "session_id")
        let continuityID = clientIdentityID == nil
            ? try strictOptionalString(arguments, "continuity_id") : nil
        let requestID = try strictOptionalString(arguments, "request_id")
        if let clientIdentityID,
           clientIdentityID != ESISDatabase.ownerNamespace,
           (arguments.keys.contains("root_ids") || arguments.keys.contains("root_id")) {
            throw InformationToolError.invalidArguments(
                "registered host-file roots are owner-only; Client search is limited to its own chat and settlements")
        }
        let rootIDs: [String]
        if arguments.keys.contains("root_ids") {
            rootIDs = try strictOptionalStringArray(arguments, "root_ids") ?? []
        } else if let rootID = try strictOptionalString(arguments, "root_id") {
            rootIDs = [rootID]
        } else {
            rootIDs = []
        }
        let requestedIncludeChat = try strictOptionalBoolean(arguments, "include_chat") ?? true
        let requestedChatSessionIDs = try strictOptionalStringArray(arguments, "session_ids") ?? []
        let limit = try strictOptionalInteger(arguments, "limit") ?? 40
        let includeBrief = try strictOptionalBoolean(arguments, "include_brief") ?? true

        let openClock = DispatchTime.now().uptimeNanoseconds
        let db = try openESISDatabase(databaseURL)
        let openMS = Int((DispatchTime.now().uptimeNanoseconds &- openClock) / 1_000_000)
        let chatSessionIDs: [String]
        let includeChat: Bool
        if let clientIdentityID {
            if requestedChatSessionIDs.isEmpty {
                // Empty means identity-wide, not "the sessions that happen to
                // exist right now". Keep the logical scope open before its first
                // session; InformationLoop resolves and fingerprints its watermark.
                chatSessionIDs = []
                includeChat = requestedIncludeChat
            } else {
                let owned = Set(try db.chatSessionIDs(clientIdentityID: clientIdentityID))
                chatSessionIDs = requestedChatSessionIDs.filter { owned.contains($0) }
                // A session names a scope, not a switch. A name this identity has
                // not written yet must not turn chat retrieval off; the read stays
                // inside the caller's own identity either way.
                includeChat = requestedIncludeChat
            }
        } else {
            // Explicit nil is the retained direct/legacy continuity helper path.
            chatSessionIDs = requestedChatSessionIDs
            includeChat = requestedIncludeChat
        }
        let phaseMarks = ISPhaseMarks()
        let resolution = try InformationLoop(database: db) { phase, ms in
            phaseMarks.items.append("\(phase)=\(ms)ms")
        }.resolve(.init(
            sessionID: sessionID,
            continuityID: continuityID,
            clientIdentityID: clientIdentityID,
            requestIdentity: requestID,
            query: query,
            rootIDs: rootIDs,
            includeRoots: clientIdentityID == nil
                || clientIdentityID == ESISDatabase.ownerNamespace,
            includeChat: includeChat,
            // Reads are constrained to the active owner namespace: first-party local
            // sessions for owner, or bearer-prefixed sessions for external MCP.
            chatSessionIDs: chatSessionIDs,
            limit: limit,
            // A retrieval call wants the lines that answer it, not the tiers
            // that classify them; injection keeps the tier-first order.
            rankByScore: true))
        RuntimeTraceLogger.shared.trace(
            "[MCP_PERF] open=\(openMS)ms "
                + phaseMarks.items.joined(separator: " ")
                + " hits=\(resolution.hits.count)")
        var response: [String: Any] = [
            "demand_id": resolution.demandID,
            "reused": resolution.reused,
            "status": resolution.reused ? "reused" : "settled",
            "result_sha256": resolution.resultSHA256,
            "retrieval_settlement_id": resolution.retrievalSettlementID,
            // Compatibility field: now means reachable-but-changed sources only.
            "stale_items": resolution.changedSourceIDs,
            "changed_sources": resolution.changedSourceIDs,
            "unavailable_sources": resolution.unavailableSourceIDs,
            "index": resolution.unindexedTerms.isEmpty ? "fts5-trigram" : "partial-scan",
            "unindexed_terms": resolution.unindexedTerms,
            // Zero hits must state its cause (no index, all echo-excluded, or no
            // candidate through the reference window); non-empty results keep 0/empty.
            "empty_reason": resolution.emptyReason ?? "",
            "candidates_examined": resolution.candidatesExamined ?? 0,
            "echo_excluded": resolution.echoExcluded ?? 0,
            "items": resolution.hits.map { hit -> [String: Any] in
                var item: [String: Any] = [
                    "item_id": hit.itemID, "kind": hit.kind,
                    "locator": hit.locator, "line": hit.lineNo,
                    "text": hit.lineText, "source_sha256": hit.sourceSHA256,
                ]
                // Absent when the row carries no time (files, turn digests). A
                // reader asking for "the latest" needs this per item: ranking
                // is keyword score, not recency.
                if let recordedAt = hit.recordedAt, !recordedAt.isEmpty {
                    item["recorded_at"] = recordedAt
                    item["recorded_at_iso"] = Self.isoProjectStamp(recordedAt)
                }
                return item
            },
            "hits": resolution.hits.filter { $0.kind == "file" }.map { hit -> [String: Any] in
                [
                    "root_id": hit.rootID ?? "", "path": hit.relativePath ?? "",
                    "line": hit.lineNo, "text": hit.lineText,
                ]
            },
        ]
        let briefKind = ESISDatabase.scopedKind("brief", scope: clientIdentityID)
        if includeBrief, let brief = try db.currentProjectNote(kind: briefKind) {
            response["brief"] = [
                "note_id": brief.noteID, "claim": brief.claim,
                "chars": brief.claim.count, "recorded_at": brief.recordedAt,
                "recorded_at_iso": Self.isoProjectStamp(brief.recordedAt),
            ] as [String: Any]
        }
        return response
    }

    /// Carrier status is shallow by default; callers opt into object hashing with deep=true.
    static func runInfoStatus(
        arguments: [String: Any], databaseURL: URL,
        declaredSchemaVersion: Int = ESISDatabase.currentSchemaVersion
    ) throws -> [String: Any] {
        let deep = try strictOptionalBoolean(arguments, "deep") ?? false
        let db = try ESISDatabase(url: databaseURL, createIfNeeded: false, readOnly: true)
        defer { db.close() }
        let preflight = db.informationStatusPreflight(
            databaseURL: databaseURL, declaredSchemaVersion: declaredSchemaVersion)
        let preflightItems: [[String: Any]] = preflight.items.map {
            ["id": $0.id, "ok": $0.ok, "detail": $0.detail]
        }
        var response: [String: Any] = [
            "schema_version": preflight.schemaVersion,
            "declared_schema_version": preflight.declaredSchemaVersion,
            "schema_match": preflight.schemaMatch,
            "brief_readable": preflight.briefReadable,
            "db_writable": preflight.dbWritable,
            "preflight": ["ok": preflight.ok, "items": preflightItems],
        ]

        do {
            let report = try db.carrierReport(deepVerify: deep)
            response.merge([
                "object_count": report.objectCount, "objects": report.objectCount,
                "object_bytes": report.objectBytes,
                "index_entries": report.indexEntries,
                "dependency_entries": report.dependencyEntries,
                "unaddressed_file_contents": report.unaddressedFileContents,
                "unaddressed_chat_messages": report.unaddressedChatMessages,
                "unaddressed_retrieval_results": report.unaddressedRetrievalResults,
                "unaddressed_settlements": report.unaddressedSettlements,
                "settlement_summaries": report.settlementSummaries,
                "dangling_references": report.danglingReferences,
                "corrupt_objects": report.corruptObjects,
                "inline_legacy_payloads": report.inlineLegacyPayloads,
                "deep_verified": report.deepVerified,
                "spaces": report.spaces,
                "dependency_intervals_open": report.dependencyIntervalsOpen,
                "dependency_intervals_closed": report.dependencyIntervalsClosed,
                "dependency_interval_breaks": report.dependencyIntervalBreaks,
                "turn_digests": report.turnDigests,
                "turns_without_digest": report.turnsWithoutDigest,
                "vacuum_failure": report.vacuumFailure ?? "",
            ]) { _, new in new }
        } catch {
            if preflight.schemaMatch && preflight.declaredSchemaVersion > 0 {
                throw error
            }
            response["carrier_error"] = String(describing: error)
        }
        return response
    }
}
