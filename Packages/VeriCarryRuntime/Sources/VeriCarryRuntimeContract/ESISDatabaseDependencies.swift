import Foundation
import CSQLite

extension ESISDatabase {
    /// Hard ceiling on the size of one dependency closure. Invalidation walks
    /// the closure and appends one validity event (plus a bridged-demand
    /// update) per member inside one write transaction, so the closure is the
    /// unit of work. Measured on the live library 2026-12-26: the largest
    /// closure holds 1376 settlements (64 above 1024, none above 2048), so this
    /// bound keeps ~3x headroom. Over the bound is refused — the caller's
    /// transaction rolls back with nothing invalidated — never truncated.
    public static let maximumDependencyClosure = 4096

    // MARK: - G2 dual-source dependency + local invalidation behavior
    //
    // The IS layer must do more than pass integrity_check: it has to carry TWO
    // information sources (external work files + agent sessions), link settled
    // information objects to their sources and to each other, and support LOCAL
    // dynamic invalidation — when a source changes, only the affected dependency
    // closure is invalidated and unrelated valid results are preserved. Nothing
    // here copies external file bytes; the DB stores digests and references only.

    /// Append one location event. Store location history as path snapshots,
    /// not a foreign key to external_files: deleting or rebuilding the inventory
    /// must never erase the identity's observed locations.
    func appendExtSourceLocEventTx(
        dependencyID: String, rootID: String, relativePath: String,
        contentDigest: String?, action: String, reason: String
    ) throws {
        guard action == "attach" || action == "detach" else {
            throw DatabaseError.sql("external source location action is invalid")
        }
        try execBinding("""
        INSERT INTO external_source_location_events(
            dependency_id, root_id, relative_path, content_digest,
            action, reason, recorded_at)
        VALUES(?,?,?,?,?,?,?);
        """) { stmt in
            try bind(stmt, 1, dependencyID)
            try bind(stmt, 2, rootID)
            try bind(stmt, 3, relativePath)
            try bind(stmt, 4, contentDigest)
            try bind(stmt, 5, action)
            try bind(stmt, 6, reason)
            try bind(stmt, 7, Self.stamp(Date()))
        }
    }

    func latestExtSourceLocForFile(
        rootID: String, relativePath: String
    ) throws -> (dependencyID: String, contentDigest: String?, action: String)? {
        let stmt = try prepare("""
        SELECT dependency_id, content_digest, action
          FROM external_source_location_events
         WHERE root_id=? AND relative_path=?
         ORDER BY event_id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        guard try stepRowOrDone(stmt) else { return nil }
        return (
            sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            sqlite3_column_text(stmt, 1).map { String(cString: $0) },
            sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "")
    }

    func latestExtSourceLocForDep(
        dependencyID: String
    ) throws -> (rootID: String, relativePath: String, contentDigest: String?, action: String)? {
        let stmt = try prepare("""
        SELECT root_id, relative_path, content_digest, action
          FROM external_source_location_events
         WHERE dependency_id=? ORDER BY event_id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        guard try stepRowOrDone(stmt) else { return nil }
        return (
            sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
            sqlite3_column_text(stmt, 2).map { String(cString: $0) },
            sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "")
    }

    func ensureExtSourceDepTx(
        rootID: String, relativePath: String
    ) throws -> String {
        let fileStmt = try prepare("""
        SELECT COALESCE(status,'present'), content_digest
          FROM external_files WHERE root_id=? AND relative_path=?;
        """)
        defer { sqlite3_finalize(fileStmt) }
        try bind(fileStmt, 1, rootID)
        try bind(fileStmt, 2, relativePath)
        guard try stepRowOrDone(fileStmt) else {
            throw DatabaseError.sql("external source is not indexed")
        }
        let status = sqlite3_column_text(fileStmt, 0).map { String(cString: $0) } ?? "present"
        let digest = sqlite3_column_text(fileStmt, 1).map { String(cString: $0) }
        if let current = try latestExtSourceLocForFile(
            rootID: rootID, relativePath: relativePath), current.action == "attach" {
            return current.dependencyID
        }
        guard status != "missing" else {
            throw DatabaseError.sql("cannot assign a new source identity to an unobserved missing path")
        }
        let dependencyID = UUID().uuidString.lowercased()
        try execBinding("""
        INSERT INTO external_source_dependencies(dependency_id, created_at)
        VALUES(?,?);
        """) { stmt in
            try bind(stmt, 1, dependencyID)
            try bind(stmt, 2, Self.stamp(Date()))
        }
        try appendExtSourceLocEventTx(
            dependencyID: dependencyID, rootID: rootID, relativePath: relativePath,
            contentDigest: digest, action: "attach", reason: "first-observation")
        return dependencyID
    }

    /// Stable source identity assigned at first observation. It is not derived
    /// from path, inode, timestamp or content. A copied file gets a new ID.
    public func externalSourceDependencyID(
        rootID: String, relativePath: String
    ) throws -> String {
        try transactionResult {
            try ensureExtSourceDepTx(
                rootID: rootID, relativePath: relativePath)
        }
    }

    /// Record an agent-declared move of one stable source identity to an
    /// already indexed destination. A location change is not a content revision:
    /// do not compare whole-file digests here and do not invalidate any binding.
    /// The previous digest is carried into the new location event as the last
    /// observed value. The next successful source consumption re-reads the file,
    /// appends a file revision if its bytes differ, and compares only the items
    /// actually pinned by each settlement before invalidating anything.
    public func moveExternalSourceDependency(
        dependencyID: String, toRootID: String, toRelativePath: String,
        reason: String
    ) throws {
        let detail = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dependencyID.isEmpty, !detail.isEmpty else {
            throw DatabaseError.sql("moveExternalSourceDependency requires identity and reason")
        }
        try transaction {
            guard let current = try latestExtSourceLocForDep(
                dependencyID: dependencyID), current.action == "attach" else {
                throw DatabaseError.sql("source dependency has no current location")
            }
            guard try externalFileID(
                rootID: toRootID, relativePath: toRelativePath) != nil else {
                throw DatabaseError.sql("source move destination is not indexed")
            }
            let destinationStatus = try externalFileStatus(
                rootID: toRootID, relativePath: toRelativePath)
            guard destinationStatus != nil, destinationStatus != "missing" else {
                throw DatabaseError.sql("source move destination is unavailable")
            }
            if current.rootID == toRootID && current.relativePath == toRelativePath { return }
            let occupied = try latestExtSourceLocForFile(
                rootID: toRootID, relativePath: toRelativePath)
            if let occupied, occupied.action == "attach",
               occupied.dependencyID != dependencyID {
                // A freshly indexed destination receives a provisional stable ID.
                // An explicit agent-confirmed move may retire that provisional
                // location only while it has never been pinned by a settlement.
                // Its own observed digest, not the moved source's digest, is kept
                // on the detached provisional identity.
                let usage = try prepare("""
                SELECT
                    (SELECT COUNT(*) FROM settlement_bindings
                      WHERE source_dependency_id=?) +
                    (SELECT COUNT(*) FROM settlement_source_item_bindings
                      WHERE dependency_id=?);
                """)
                defer { sqlite3_finalize(usage) }
                try bind(usage, 1, occupied.dependencyID)
                try bind(usage, 2, occupied.dependencyID)
                guard try stepRowOrDone(usage),
                      sqlite3_column_int64(usage, 0) == 0 else {
                    throw DatabaseError.sql(
                        "source move destination identity is already pinned by a settlement")
                }
                try appendExtSourceLocEventTx(
                    dependencyID: occupied.dependencyID,
                    rootID: toRootID, relativePath: toRelativePath,
                    contentDigest: occupied.contentDigest, action: "detach",
                    reason: "superseded-by-explicit-move:\(dependencyID)")
            }
            // Preserve the last observed digest on the new attach event. If the
            // destination's bytes differ, the next actual read will observe that
            // difference through recordExtSourceContentObsTx.
            // A digest mismatch here alone is not proof that a pinned item changed.
            try appendExtSourceLocEventTx(
                dependencyID: dependencyID, rootID: current.rootID,
                relativePath: current.relativePath, contentDigest: current.contentDigest,
                action: "detach", reason: detail)
            try appendExtSourceLocEventTx(
                dependencyID: dependencyID, rootID: toRootID,
                relativePath: toRelativePath, contentDigest: current.contentDigest,
                action: "attach", reason: detail)
        }
    }

    func externalFileStatus(rootID: String, relativePath: String) throws -> String? {
        let stmt = try prepare("""
        SELECT COALESCE(status,'present') FROM external_files
         WHERE root_id=? AND relative_path=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "present"
    }

    public struct ExternalSourceLocationEvent: Equatable, Sendable {
        public let dependencyID: String
        public let rootID: String
        public let relativePath: String
        public let action: String
        public let reason: String
        public let recordedAt: String
    }

    public func externalSourceLocationHistory(
        dependencyID: String
    ) throws -> [ExternalSourceLocationEvent] {
        let stmt = try prepare("""
        SELECT dependency_id, root_id, relative_path, action, reason, recorded_at
          FROM external_source_location_events
         WHERE dependency_id=? ORDER BY event_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        var rows: [ExternalSourceLocationEvent] = []
        while try stepRowOrDone(stmt) {
            func text(_ index: Int32) -> String {
                sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
            }
            rows.append(ExternalSourceLocationEvent(
                dependencyID: text(0), rootID: text(1), relativePath: text(2),
                action: text(3), reason: text(4), recordedAt: text(5)))
        }
        return rows
    }

    public struct SourceItemBindingRow: Equatable, Sendable {
        public let settlementID: String
        public let dependencyID: String
        public let sourceItemID: String
        public let itemContentAddress: String
        public let itemDigest: String
        public let itemKeyword: String
        public let itemLocator: String
        public let revision: Int
    }

    public func settlementSourceItemBindings(
        settlementID: String
    ) throws -> [SourceItemBindingRow] {
        let stmt = try prepare("""
        SELECT settlement_id, dependency_id, source_item_id, item_content_address,
               item_digest, item_keyword, item_locator, revision
          FROM settlement_source_item_bindings
         WHERE settlement_id=? ORDER BY binding_id;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        var rows: [SourceItemBindingRow] = []
        while try stepRowOrDone(stmt) {
            func text(_ index: Int32) -> String {
                sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
            }
            rows.append(SourceItemBindingRow(
                settlementID: text(0), dependencyID: text(1), sourceItemID: text(2),
                itemContentAddress: text(3), itemDigest: text(4), itemKeyword: text(5),
                itemLocator: text(6), revision: Int(sqlite3_column_int64(stmt, 7))))
        }
        return rows
    }

    /// Resolve an indexed external file row id by root + relative path (nil if absent).
    func externalFileID(rootID: String, relativePath: String) throws -> Int64? {
        let stmt = try prepare("SELECT file_id FROM external_files WHERE root_id=? AND relative_path=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        if try stepRowOrDone(stmt) { return sqlite3_column_int64(stmt, 0) }
        return nil
    }

    /// Read the stored content digest for an indexed external file (nil if absent).
    public func externalFileDigest(rootID: String, relativePath: String) throws -> String? {
        let stmt = try prepare("SELECT content_digest FROM external_files WHERE root_id=? AND relative_path=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        if try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) {
            return String(cString: c)
        }
        return nil
    }

    /// Re-index an external file, reporting whether its content digest CHANGED.
    /// Callers invalidate only on a real change, which is what keeps updates local
    /// (proportional) rather than a full re-scan rebuild. Re-scanning an unchanged
    /// file returns false and touches no validity state (idempotent).
    @discardableResult
    public func reindexExternalFile(rootID: String, category: String = "work",
                                    relativePath: String, kind: String?, size: Int64?,
                                    modifiedAt: String?, contentDigest: String?,
                                    status: String = "present") throws -> Bool {
        // Previous digest, index write and the "changed" verdict are ONE
        // serialized unit. Reading the old digest outside the write transaction
        // lets two connections both observe D0: A writes D1, B reads D0, writes
        // D2 and still reports "changed" against a state that is no longer the
        // one it replaced — or, with B writing D0 back, "unchanged" for a real
        // rewrite. Inside BEGIN IMMEDIATE the comparison names the row this
        // call actually replaced.
        try transactionResult {
            let previous = try externalFileDigest(rootID: rootID, relativePath: relativePath)
            try indexExternalFile(rootID: rootID, category: category, relativePath: relativePath,
                                  kind: kind, size: size, modifiedAt: modifiedAt,
                                  contentDigest: contentDigest, status: status)
            return previous != contentDigest
        }
    }

    /// Link a settlement to the external work file its IS value was derived from,
    /// resolving the source_file_id from the index. The DB still stores only the
    /// reference + digest, never the file bytes.
    public func linkSettlementToExternalFile(settlementID: String, binding: String,
                                             rootID: String, relativePath: String) throws {
        guard let fileID = try externalFileID(rootID: rootID, relativePath: relativePath) else {
            throw DatabaseError.sql("linkSettlementToExternalFile: source file not indexed: \(relativePath)")
        }
        try transaction {
            let sourceDependencyID = try ensureExtSourceDepTx(
                rootID: rootID, relativePath: relativePath)
            try execBinding("""
            INSERT INTO settlement_bindings(
                settlement_id, name, value_digest, source_root_id, source_file_id,
                source_dependency_id)
            VALUES(?,?,'source',?,?,?);
            """) { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, binding)
                try bind(stmt, 3, rootID)
                try bind(stmt, 4, fileID)
                try bind(stmt, 5, sourceDependencyID)
            }
            if let address = try fileContentObject(rootID: rootID, relativePath: relativePath) {
                _ = try recordExtSourceContentObsTx(
                    dependencyID: sourceDependencyID, rootID: rootID,
                    relativePath: relativePath, contentAddress: address,
                    sourceDigest: try externalFileDigest(
                        rootID: rootID, relativePath: relativePath) ?? address,
                    reason: "source-binding:\(binding)")
            }
        }
    }

    /// Record that `fromSettlement` depends on `toSettlement`. Invalidating a
    /// depended-on settlement cascades to its (transitive) dependents.
    ///
    /// Low-level entry: it performs no lifecycle check, so prefer the two
    /// internal writers (`insertInfoAdvRows` for
    /// information-demand, `recordSettleConsume` for
    /// settlement-consumption) on the paths they own. Repeating the same
    /// (from, to, kind) is a no-op, which keeps in-degree equal to the number of
    /// distinct dependencies.
    public func addDependency(
        fromSettlement: String, toSettlement: String, kind: String = "depends",
        scope: SettlementDependency.Scope = .sharedBase
    ) throws {
        try transaction {
            let consumerBranch = try settleExecStateBranchID(fromSettlement)
            if scope == .branchLocal {
                let producerBranch = try settleExecStateBranchID(toSettlement)
                guard let consumerBranch, let producerBranch,
                      consumerBranch == producerBranch else {
                    throw DatabaseError.sql(
                        "branch-local dependency requires producer and consumer in the same ES branch")
                }
            }
            let existingScope: (scope: String, branch: String?)? = try {
                let stmt = try prepare("""
                SELECT dependency_scope, branch_id FROM dependency_edges
                WHERE from_settlement=? AND to_settlement=? AND kind=? LIMIT 1;
                """)
                defer { sqlite3_finalize(stmt) }
                try bind(stmt, 1, fromSettlement)
                try bind(stmt, 2, toSettlement)
                try bind(stmt, 3, kind)
                guard try stepRowOrDone(stmt) else { return nil }
                let storedScope = sqlite3_column_text(stmt, 0)
                    .map { String(cString: $0) } ?? "shared_base"
                let storedBranch = sqlite3_column_text(stmt, 1)
                    .map { String(cString: $0) }
                return (storedScope, storedBranch)
            }()
            if let existingScope {
                let requestedBranch = scope == .branchLocal ? consumerBranch : nil
                guard existingScope.scope == scope.rawValue,
                      existingScope.branch == requestedBranch else {
                    throw DatabaseError.sql("dependency edge already exists with a different scope")
                }
            } else {
                try execBinding("""
                INSERT INTO dependency_edges(
                    from_settlement, to_settlement, kind, dependency_scope, branch_id)
                VALUES(?,?,?,?,?);
                """) { stmt in
                    try bind(stmt, 1, fromSettlement)
                    try bind(stmt, 2, toSettlement)
                    try bind(stmt, 3, kind)
                    try bind(stmt, 4, scope.rawValue)
                    try bind(stmt, 5, scope == .branchLocal ? consumerBranch : nil)
                }
            }
            if let address = try settlementPayloadObject(toSettlement) {
                _ = try appendDependencyTx(
                    dependencyID: "settlement:\(fromSettlement) -> settlement:\(toSettlement)",
                    contentAddress: address,
                    reason: kind)
            }
        }
    }

    /// Content address of a settlement's payload, when the settlement is carried.
    func settlementPayloadObject(_ settlementID: String) throws -> String? {
        let stmt = try prepare("SELECT payload_object_id FROM settlements WHERE settlement_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: c)
    }

    /// Validate an upstream settlement under the caller's write transaction and
    /// return its content-addressed payload object. This closes the admission /
    /// child-commit race: invalidation cannot slip between this check and edge
    /// insertion, and a later invalidation follows the persisted edge.
    func validatedSettleDepObjectID(_ settlementID: String) throws -> String {
        var notices: [SettlementRiskNotice] = []
        return try validatedSettleDepObjectID(settlementID, notices: &notices)
    }

    /// The one gate core shared by the IS read side (ISAdmission.admit) and the
    /// consumption write side (validatedSettleDepObjectID): one evaluation, one
    /// order — admission row (present, not MIGRATED_LEGACY), sealed payload
    /// digest, own validity, then the full upstream closure. Integrity findings
    /// stop immediately and are never bypassable. Freshness findings (own
    /// validity, upstream members invalid or missing) append their risk notice
    /// and the preserved result stays usable. Storage I/O failures still throw.
    func settlementFreshnessGate(
        settlementID: String,
        notices: inout [SettlementRiskNotice]
    ) throws -> (row: SettlementAdmissionRow?, refusal: SettlementFreshnessFinding?) {
        guard let row = try settlementAdmissionRow(settlementID: settlementID),
            row.validationStatus != "MIGRATED_LEGACY"
        else {
            return (nil, SettlementFreshnessFinding(
                kind: .unknownSettlement, settlementID: settlementID))
        }
        // A payload that no longer matches its recorded digest is data that was
        // revised, not a missing result (R-42). Serve it and say so.
        if !SettlementAuthority.payloadDigestMatches(
            row.payload, recordedDigest: row.recordedPayloadDigest) {
            notices.append(SettlementRiskNotice(
                code: SettlementRiskNotice.payloadDigestMismatch,
                settlementID: settlementID,
                detail: "payload does not match the recorded digest"))
        }
        if row.validity != "valid" {
            notices.append(SettlementRiskNotice(
                code: SettlementRiskNotice.invalidated, settlementID: settlementID,
                detail: try settlementInvalidationCause(settlementID) ?? ""))
        }
        for upstream in try upstreamDependencyClosure(ofSettlement: settlementID) {
            guard let validity = try settlementValidityIfPresent(upstream) else {
                notices.append(SettlementRiskNotice(
                    code: SettlementRiskNotice.upstreamMissing, settlementID: upstream))
                continue
            }
            if validity != "valid" {
                notices.append(SettlementRiskNotice(
                    code: SettlementRiskNotice.upstreamInvalidated, settlementID: upstream,
                    detail: try settlementInvalidationCause(upstream) ?? ""))
            }
        }
        return (row, nil)
    }

    func validatedSettleDepObjectID(
        _ settlementID: String,
        notices: inout [SettlementRiskNotice]
    ) throws -> String {
        let (_, refusal) = try settlementFreshnessGate(
            settlementID: settlementID, notices: &notices)
        if refusal != nil {
            throw DatabaseError.sql("settlement dependency is unavailable: \(settlementID)")
        }
        guard let objectID = try settlementPayloadObject(settlementID),
              !objectID.isEmpty, try objectRow(objectID) != nil else {
            throw DatabaseError.sql("settlement dependency payload object is missing: \(settlementID)")
        }
        return objectID
    }

    /// Content address of a settled file, when its bytes are carried.
    func fileContentObject(rootID: String, relativePath: String) throws -> String? {
        let stmt = try prepare("""
        SELECT object_id FROM file_contents WHERE root_id=? AND relative_path=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        guard try stepRowOrDone(stmt), let c = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: c)
    }

    /// A citable conclusion may only ride along while its provenance still
    /// stands for the bytes this evaluation observes. When an upstream
    /// retrieval is pinned to a source item whose content address no longer
    /// matches the indexed digest, this demand's own commit is about to
    /// invalidate that chain: collecting the summary here would both serve a
    /// stale line and cite a settlement this very resolve invalidates.
    ///
    /// This per-settlement form is the semantic reference; resolve consults
    /// the batch form `provenanceMismatchSet()` once per stream, and
    /// the contract anchor asserts the two agree member-for-member.
    func summaryProvenanceMatches(settlementID: String) throws -> Bool {
        let upstreams = try upstreamDependencyClosure(ofSettlement: settlementID)
        let ids = [settlementID] + upstreams
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let stmt = try prepare("""
        SELECT 1
          FROM settlement_source_item_bindings sb
          JOIN external_source_location_events l
            ON l.dependency_id = sb.dependency_id
          JOIN (
              SELECT dependency_id, MAX(event_id) AS event_id
                FROM external_source_location_events
               GROUP BY dependency_id
          ) latest ON latest.event_id = l.event_id
          JOIN file_contents fc
            ON fc.root_id = l.root_id AND fc.relative_path = l.relative_path
         WHERE l.action = 'attach'
           AND sb.settlement_id IN (\(placeholders))
           AND fc.content_sha256 <> sb.item_content_address
         LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        for (index, id) in ids.enumerated() {
            try bind(stmt, Int32(index + 1), id)
        }
        return try stepRowOrDone(stmt) == false
    }

    /// Batch form of `summaryProvenanceMatches`: every settlement
    /// whose own provenance — or any upstream dependency's — is pinned to a
    /// source item whose content address no longer matches the indexed digest.
    /// One latest-event aggregation and one reverse closure for the whole
    /// stream, instead of one closure + aggregation per summary.
    ///
    /// Membership is exactly `!summaryProvenanceMatches(id)`:
    /// a mismatched seed reaches a settlement iff that settlement's upstream
    /// closure (from→to, unfiltered) contains the seed, so walking the same
    /// edges backwards (to→from, unfiltered) from every seed enumerates
    /// precisely the affected settlements. `transitiveDependents` is NOT
    /// reusable here: it filters by scope/branch, which the upstream closure
    /// does not.
    func provenanceMismatchSet() throws -> Set<String> {
        let stmt = try prepare("""
        WITH RECURSIVE affected(id) AS (
            SELECT DISTINCT sb.settlement_id
              FROM settlement_source_item_bindings sb
              JOIN external_source_location_events l
                ON l.dependency_id = sb.dependency_id
              JOIN (
                  SELECT dependency_id, MAX(event_id) AS event_id
                    FROM external_source_location_events
                   GROUP BY dependency_id
              ) latest ON latest.event_id = l.event_id
              JOIN file_contents fc
                ON fc.root_id = l.root_id AND fc.relative_path = l.relative_path
             WHERE l.action = 'attach'
               AND fc.content_sha256 <> sb.item_content_address
            UNION
            SELECT d.from_settlement
              FROM dependency_edges d JOIN affected a ON d.to_settlement = a.id
        )
        SELECT DISTINCT id FROM affected;
        """)
        defer { sqlite3_finalize(stmt) }
        var out: Set<String> = []
        while try stepRowOrDone(stmt) {
            guard let c = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("provenanceMismatchSet: NULL identifier")
            }
            out.insert(String(cString: c))
        }
        return out
    }

    /// The transitive closure of settlements affected by a source-file change:
    /// settlements directly bound to the file, plus everything that (transitively)
    /// depends on them via dependency_edges.
    func affectedClosure(rootID: String, relativePath: String) throws -> [String] {
        let stmt = try prepare("""
        SELECT DISTINCT b.settlement_id
          FROM settlement_bindings b
          JOIN external_files f ON f.file_id=b.source_file_id AND f.root_id=b.source_root_id
         WHERE b.source_root_id=? AND f.relative_path=?
           AND (b.name IS NULL OR b.name NOT LIKE 'source-item:%')
        UNION
        SELECT DISTINCT b.settlement_id
          FROM settlement_bindings b
          JOIN external_source_location_events l
            ON l.dependency_id=b.source_dependency_id
          JOIN (
              SELECT dependency_id, MAX(event_id) AS event_id
                FROM external_source_location_events
               GROUP BY dependency_id
          ) latest ON latest.event_id=l.event_id
         WHERE l.action='attach' AND l.root_id=? AND l.relative_path=?
           AND (b.name IS NULL OR b.name NOT LIKE 'source-item:%');
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, rootID)
        try bind(stmt, 2, relativePath)
        try bind(stmt, 3, rootID)
        try bind(stmt, 4, relativePath)
        var seeds: [String] = []
        while try stepRowOrDone(stmt) {
            guard let c = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("affectedClosure: NULL identifier")
            }
            seeds.append(String(cString: c))
        }
        return try transitiveDependents(seeds: seeds)
    }

    /// Transitive dependents of one extracted source item. Item-level
    /// settlements are intentionally excluded from file-level affectedClosure:
    /// their validity changes only when this specific item's observation changes.
    func affectedClosure(sourceItemID: String) throws -> [String] {
        let stmt = try prepare("""
        SELECT DISTINCT settlement_id
          FROM settlement_source_item_bindings
         WHERE source_item_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, sourceItemID)
        var seeds: [String] = []
        while try stepRowOrDone(stmt) {
            guard let value = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("affectedClosure(item): NULL settlement id")
            }
            seeds.append(String(cString: value))
        }
        return try transitiveDependents(seeds: seeds)
    }

    /// Invalidate the transitive dependency closure rooted at settlements bound to
    /// the given external file, flipping only those rows to 'invalid' in a single
    /// transaction. Returns the invalidated settlement ids. Unrelated settlements
    /// keep validity='valid'. A change with no dependents invalidates nothing.
    @discardableResult
    public func invalidateSourceFile(rootID: String, relativePath: String) throws -> [String] {
        // Acquire the writer lock before reading the dependency closure. Otherwise
        // a concurrent binding/edge can be committed after the snapshot and remain
        // valid even though its source is being invalidated.
        return try transactionResult {
            let ids = try affectedClosure(rootID: rootID, relativePath: relativePath)
            try markSettlesInvalidTx(
                ids, cause: "source-file:\(rootID)/\(relativePath)")
            return ids
        }
    }

    /// Caller owns the transaction. Flips only valid rows so repeated
    /// invalidation is idempotent and never rewrites an earlier timestamp.
    func markSettlesInvalidTx(_ ids: [String],
                                                     cause: String) throws {
        guard !ids.isEmpty else { return }
        let now = Self.stamp(Date())
        for id in ids {
            try recordSettleValidityEventTx(
                settlementID: id, validity: "invalid", cause: cause, at: now)
            // A bridged retrieval row is the demand-side view of the same
            // settlement. Leaving it 'valid' would advertise reuse to every
            // reader that keys on status alone.
            try execBinding("""
            UPDATE retrieval_settlements SET status='invalidated'
            WHERE bridged_settlement_id=? AND status='valid';
            """) { stmt in
                try bind(stmt, 1, id)
            }
        }
    }

    /// Append one validity event unless the settlement is already in that
    /// state. This is the only way validity changes; the settlement row itself
    /// is never rewritten for it. The ledger is the record and
    /// `settlement_current_validity` is the derived read.
    func recordSettleValidityEventTx(
        settlementID: String, validity: String, cause: String?, at stamp: String
    ) throws {
        try execBinding("""
        INSERT INTO settlement_validity_events(
            settlement_id, validity, cause, recorded_at)
        SELECT ?,?,?,?
         WHERE NOT EXISTS (
            SELECT 1 FROM settlement_validity_events
             WHERE settlement_id=? AND validity=?);
        """) { stmt in
            try bind(stmt, 1, settlementID)
            try bind(stmt, 2, validity)
            try bind(stmt, 3, cause)
            try bind(stmt, 4, stamp)
            try bind(stmt, 5, settlementID)
            try bind(stmt, 6, validity)
        }
    }

    /// Caller owns the transaction. A demand is stale when its recorded input
    /// basis contains the changed file's previous address. The demand id itself
    /// will differ after the change; this only makes the recorded state honest.
    ///
    /// The two needles below match only rows whose basis is stored in the
    /// legacy shape — the canonical string and filename list written by
    /// `executeInformationDemand`. Rows written by `recordInformationRetrieval`
    /// carry `v2:<demand hash>`, which contains neither needle, so they are
    /// invalidated through their bridged settlement instead (see
    /// `markSettlesInvalidTx`). Both routes are needed while
    /// legacy databases exist; neither is a substitute for the other.
    func invalidateRetrievalSettlesTx(
        rootID: String, relativePath: String, oldDigest: String
    ) throws {
        // File-content rows contribute their previous digest to the canonical
        // input string. Filename-only candidates (binary/oversized files) have
        // no such digest, so their canonical root/path token must also invalidate
        // the retrieval that cited the filename.
        if !oldDigest.isEmpty {
            let digestNeedle = "\(rootID)/\(relativePath)=\(oldDigest)"
            try execBinding("""
            UPDATE retrieval_settlements SET status='invalidated'
            WHERE status='valid' AND instr(inputs_digest, ?) > 0;
            """) { stmt in
                try bind(stmt, 1, digestNeedle)
            }
        }
        let filenameNeedle = try Self.canonicalJSON([
            "root_id": rootID,
            "relative_path": relativePath,
        ])
        try execBinding("""
        UPDATE retrieval_settlements SET status='invalidated'
        WHERE status='valid' AND instr(inputs_digest, ?) > 0;
        """) { stmt in
            try bind(stmt, 1, filenameNeedle)
        }
        // Legacy v1 demand rows stored only the content digest string and did
        // not persist filename-only candidates or explicit root scope. Their
        // provenance cannot prove that a filename-only source was absent, so
        // invalidate these legacy rows on any source-path change rather than
        // leaving an unverifiable retrieval advertised as valid.
        try execBinding("""
        UPDATE retrieval_settlements SET status='invalidated'
        WHERE status='valid' AND inputs_digest LIKE 'legacy-v1:%';
        """) { _ in }
    }

    /// Legacy compatibility entry point. Absence from a directory inventory
    /// is not a source observation and cannot prove deletion or content change.
    /// D2/D9 require unavailability to be reported by the consuming call only:
    /// no persistent missing status, dependency revision, or settlement
    /// invalidation is written from an incomplete directory listing.
    ///
    /// New callers should use the observed file read and item-level comparison
    /// path. This API intentionally performs no write and returns no invalidations.
    @discardableResult
    public func reconcileRoot(rootID: String, seenRelativePaths: Set<String>) throws -> [String] {
        _ = rootID
        _ = seenRelativePaths
        return []
    }

    /// Transitive dependents of a seed settlement set: the seeds themselves plus
    /// every settlement that (directly or indirectly) depends on them.
    ///
    /// Refuses, never truncates: a truncated closure would leave a dependent
    /// marked valid after the source it rests on changed. Callers run inside
    /// their own write transaction, so the refusal rolls the whole invalidation
    /// back and no validity event is left behind.
    func transitiveDependents(
        seeds: [String], limit: Int = ESISDatabase.maximumDependencyClosure
    ) throws -> [String] {
        guard !seeds.isEmpty else { return [] }
        let cap = max(0, limit)
        let joined = seeds
            .map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }
            .joined(separator: ",")
        let stmt = try prepare("""
        WITH RECURSIVE closure(id, branch_id) AS (
            SELECT s.settlement_id, e.branch_id
              FROM settlements s
              LEFT JOIN execution_states e ON e.state_id=s.state_id
             WHERE s.settlement_id IN (\(joined))
            UNION
            SELECT d.from_settlement, consumer_state.branch_id
              FROM dependency_edges d
              JOIN closure c ON d.to_settlement=c.id
              JOIN settlements consumer ON consumer.settlement_id=d.from_settlement
              LEFT JOIN execution_states consumer_state ON consumer_state.state_id=consumer.state_id
             WHERE d.dependency_scope='shared_base'
                OR (d.dependency_scope='branch_local' AND d.branch_id=c.branch_id)
        )
        SELECT DISTINCT id FROM closure ORDER BY id;
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while try stepRowOrDone(stmt) {
            guard let c = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("transitiveDependents: NULL identifier")
            }
            out.append(String(cString: c))
            if out.count > cap {
                throw DatabaseError.sql(
                    "transitiveDependents: dependency closure exceeds \(cap) settlements")
            }
        }
        return out
    }

    /// Invalidate a settlement and everything that (transitively) depends on it.
    /// This is the source-change path for information that is NOT an external file
    /// row — e.g. an agent session version change invalidates the settlement
    /// derived from that session and cascades to its dependents, while unrelated
    /// valid results are preserved.
    @discardableResult
    public func invalidateSettlement(_ settlementID: String) throws -> [String] {
        // The dependency closure and validity updates are one serialized unit,
        // matching reconcileRoot and preventing a new dependent edge from racing
        // between the closure read and BEGIN IMMEDIATE.
        return try transactionResult {
            let ids = try transitiveDependents(seeds: [settlementID])
            try markSettlesInvalidTx(
                ids, cause: "upstream:\(settlementID)")
            return ids
        }
    }

    /// Data-ownership introspection: does the given table store any BLOB column?
    /// The external-file index must hold only digest + metadata — NEVER the file
    /// bytes — so this must be false for `external_files`.
    public func tableHasBlobColumn(_ table: String) throws -> Bool {
        let stmt = try prepare("SELECT type FROM pragma_table_info(?);")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, table)
        while try stepRowOrDone(stmt) {
            guard let c = sqlite3_column_text(stmt, 0) else {
                throw DatabaseError.sql("tableHasBlobColumn: NULL column type")
            }
            if String(cString: c).uppercased().contains("BLOB") { return true }
        }
        return false
    }

    /// Current validity of a settlement ('valid' or 'invalid'), derived from the
    /// append-only validity ledger. The settlement row carries no mutable
    /// validity state of its own.
    /// Current validity when the settlement exists. A missing row is nil;
    /// prepare/bind/step failures remain typed SQLite errors.
    func settlementValidityIfPresent(_ settlementID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT validity FROM settlement_current_validity WHERE settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            throw Self.sqliteFailure(handle, resultCode: rc)
        }
        guard let c = sqlite3_column_text(stmt, 0) else {
            throw DatabaseError.sql("settlementValidity: NULL validity for \(settlementID)")
        }
        return String(cString: c)
    }

    public func settlementValidity(_ settlementID: String) throws -> String {
        guard let validity = try settlementValidityIfPresent(settlementID) else {
            throw DatabaseError.sql("settlementValidity: unknown settlement \(settlementID)")
        }
        return validity
    }

    /// Recorded invalidation cause for a settlement, when present. Surfaced in
    /// risk notices so a human sees WHY a result is stale (e.g. the changed source).
    func settlementInvalidationCause(_ settlementID: String) throws -> String? {
        let stmt = try prepare(
            "SELECT invalidated_cause FROM settlement_current_validity WHERE settlement_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    /// Append risk notices accepted on a settlement write. Append-only:
    /// a notice annotates the preserved result, never rewrites it. Caller owns the
    /// transaction. No-op when there are no notices.
    func recordRiskNoticesTx(
        _ notices: [SettlementRiskNotice], forSettlementID settlementID: String
    ) throws {
        guard !notices.isEmpty else { return }
        let now = Self.stamp(Date())
        for notice in notices {
            try execBinding("""
            INSERT INTO settlement_risk_notices(
                settlement_id, code, target_settlement_id, detail, recorded_at)
            VALUES(?,?,?,?,?);
            """) { stmt in
                try bind(stmt, 1, settlementID)
                try bind(stmt, 2, notice.code)
                try bind(stmt, 3, notice.settlementID)
                try bind(stmt, 4, notice.detail)
                try bind(stmt, 5, now)
            }
        }
    }

    /// Read-only risk report: the preserved value plus validity and risk notices.
    /// Only a missing row or a migrated legacy payload blocks the read; a digest
    /// drift is returned with a notice (R-42). This performs no write.
    public func settlementRiskReport(
        settlementID: String, valueField: String = "content"
    ) throws -> SettlementRiskReport {
        // Historical reads report, never rewrite. A missing row or a migrated
        // legacy payload has no readable result; a digest drift is a revised
        // payload and is returned with a notice.
        guard let row = try settlementAdmissionRow(settlementID: settlementID) else {
            throw DatabaseError.sql(
                "settlementRiskReport: unknown settlement \(settlementID)")
        }
        guard row.validationStatus != "MIGRATED_LEGACY" else {
            throw DatabaseError.sql(
                "settlementRiskReport: migrated legacy settlement is not verifiable: \(settlementID)")
        }
        let validity = row.validity
        var notices: [SettlementRiskNotice] = []
        if !SettlementAuthority.payloadDigestMatches(
            row.payload, recordedDigest: row.recordedPayloadDigest) {
            notices.append(SettlementRiskNotice(
                code: SettlementRiskNotice.payloadDigestMismatch,
                settlementID: settlementID,
                detail: "payload does not match the recorded digest"))
        }
        if validity != "valid" {
            notices.append(SettlementRiskNotice(
                code: SettlementRiskNotice.invalidated, settlementID: settlementID,
                detail: try settlementInvalidationCause(settlementID) ?? ""))
        }
        for upstream in try upstreamDependencyClosure(ofSettlement: settlementID) {
            guard let v = try settlementValidityIfPresent(upstream) else {
                notices.append(SettlementRiskNotice(
                    code: SettlementRiskNotice.upstreamMissing, settlementID: upstream))
                continue
            }
            if v != "valid" {
                notices.append(SettlementRiskNotice(
                    code: SettlementRiskNotice.upstreamInvalidated, settlementID: upstream,
                    detail: try settlementInvalidationCause(upstream) ?? ""))
            }
        }
        let value = Self.riskReportValue(from: row.payload, field: valueField)
        return SettlementRiskReport(
            settlementID: settlementID, validity: validity, value: value, notices: notices)
    }

    private static func riskReportValue(from payload: Data, field: String) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return nil
        }
        if let direct = obj[field] as? String { return direct }
        if let inner = obj["values"] as? [String: Any] {
            if let value = inner[field] as? String { return value }
            if let wrapped = inner[field] as? [String: Any],
               let value = wrapped["value"] as? String { return value }
        }
        return nil
    }

    /// Number of MODEL-PRODUCED settlements currently valid. Derived
    /// consumption rows are valid and chainable, but counting them as model
    /// output would overstate how much work the engine actually did.
    public func validSettlementCount() throws -> Int {
        let stmt = try prepare("""
        SELECT COUNT(*) FROM settlements s
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE v.validity='valid'
          AND ifnull(s.validation_status,'')<>'DERIVED_CONSUMPTION';
        """)
        defer { sqlite3_finalize(stmt) }
        if try stepRowOrDone(stmt) { return Int(sqlite3_column_int64(stmt, 0)) }
        return 0
    }

    /// The minimal row admission-by-id needs: sealed payload, recorded digest,
    /// validity and producer/derivation status. Targeted so an admission inside
    /// a consumption transaction does not read every settlement payload.
    public struct SettlementAdmissionRow: Equatable, Sendable {
        public let settlementID: String
        public let stateID: String?
        public let payload: Data
        public let recordedPayloadDigest: String
        public let validationStatus: String?
        public let validity: String
    }

    public func settlementAdmissionRow(
        settlementID: String
    ) throws -> SettlementAdmissionRow? {
        let stmt = try prepare("""
        SELECT s.state_id, s.payload, s.payload_digest, s.validation_status,
               v.validity, s.payload_object_id
        FROM settlements s
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE s.settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        guard try stepRowOrDone(stmt) else { return nil }
        func text(_ i: Int32) -> String? {
            sqlite3_column_text(stmt, i).map { String(cString: $0) }
        }
        let objectID = text(5) ?? ""
        let payload: Data
        if !objectID.isEmpty {
            payload = try readObject(objectID)
        } else {
            let bytes = Int(sqlite3_column_bytes(stmt, 1))
            if let base = sqlite3_column_blob(stmt, 1), bytes > 0 {
                payload = Data(bytes: base, count: bytes)
            } else {
                payload = Data()
            }
        }
        return SettlementAdmissionRow(
            settlementID: settlementID,
            stateID: text(0),
            payload: payload,
            recordedPayloadDigest: text(2) ?? "",
            validationStatus: text(3),
            validity: text(4) ?? "valid")
    }

    /// A settlement read back from Information Space: the verified payload
    /// object, its producer/constraint bindings, and every dependency revision
    /// recorded for it. This is what an execution period consumes when it
    /// re-uses a settled result.
    public struct SettlementReceiptRecord: Equatable, Sendable {
        public let settlementID: String
        public let stateID: String?
        public let payloadObjectID: String?
        public let payloadSHA256: String
        public let payload: Data
        public let schemaVersion: String?
        public let contractVersion: String?
        public let settledAt: String?
        public let validationStatus: String?
        public let validity: String
        public let invalidatedAt: String?
        public let bindings: [String: String]
        public let dependencies: [DependencyEntry]
        /// Freshness and upstream-lineage warnings. Integrity failures never
        /// produce a receipt; stale-but-sealed history remains readable with notices.
        public let riskNotices: [SettlementRiskNotice]
        /// Distilled, reusable projection of this settlement, when one exists.
        public let summary: SettlementSummaryRecord?
    }

    public func settlementReceipt(_ settlementID: String) throws -> SettlementReceiptRecord? {
        var stateID: String?
        var payloadLegacy = Data()
        var payloadObjectID: String?
        var schemaVersion: String?
        var contractVersion: String?
        var settledAt: String?
        var validationStatus: String?
        var validity = "valid"
        var invalidatedAt: String?
        var found = false

        let stmt = try prepare("""
        SELECT s.state_id, s.payload, s.schema_version, s.contract_version,
               s.settled_at, s.validation_status, v.validity, v.invalidated_at,
               s.payload_object_id, s.payload_digest
        FROM settlements s
        JOIN settlement_current_validity v ON v.settlement_id=s.settlement_id
        WHERE s.settlement_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, settlementID)
        if try stepRowOrDone(stmt) {
            found = true
            func text(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            stateID = text(0)
            let bytes = Int(sqlite3_column_bytes(stmt, 1))
            if let base = sqlite3_column_blob(stmt, 1), bytes > 0 {
                payloadLegacy = Data(bytes: base, count: bytes)
            }
            schemaVersion = text(2)
            contractVersion = text(3)
            settledAt = text(4)
            validationStatus = text(5)
            validity = text(6) ?? "valid"
            invalidatedAt = text(7)
            payloadObjectID = text(8)
        }
        try reset(stmt)
        guard found else { return nil }

        guard validationStatus != "MIGRATED_LEGACY" else {
            throw DatabaseError.sql(
                "settlementReceipt: migrated legacy settlement is not verifiable: \(settlementID)")
        }

        let payload: Data
        if let payloadObjectID, !payloadObjectID.isEmpty {
            // Throws on a corrupt object: a receipt must not be handed out with
            // bytes that no longer match their address.
            payload = try readObject(payloadObjectID)
        } else {
            payload = payloadLegacy
        }
        // A digest drift is a revised payload, not an unreadable one (R-42). The
        // receipt carries the bytes it has plus the notice naming the drift; only
        // a missing object (readObject above) or an empty value is unusable.
        // Keep the regular receipt surface aligned with the historical-risk
        // reader: freshness may be stale, and its risks must travel with the value.
        let riskNotices = try settlementRiskReport(
            settlementID: settlementID).notices

        return SettlementReceiptRecord(
            settlementID: settlementID,
            stateID: stateID,
            payloadObjectID: payloadObjectID,
            payloadSHA256: NativeSHA256.hexDigest(payload),
            payload: payload,
            schemaVersion: schemaVersion,
            contractVersion: contractVersion,
            settledAt: settledAt,
            validationStatus: validationStatus,
            validity: validity,
            invalidatedAt: invalidatedAt,
            bindings: try settlementBindings(settlementID: settlementID),
            dependencies: try settlementDependencies(settlementID: settlementID),
            riskNotices: riskNotices,
            summary: try settlementSummary(settlementID: settlementID))
    }
}
