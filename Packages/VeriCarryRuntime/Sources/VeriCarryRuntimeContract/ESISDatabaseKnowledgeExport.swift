import Foundation
import CSQLite
import VeriCarryKnowledgePackage

// MARK: - Publisher contract types (Publication Contract v0.3.2)

/// One closure candidate from the deterministic direction matrix
/// (Publication Contract §4).
public struct KnowledgeClosureCandidate: Equatable, Sendable {
    public let nodeID: String
    public let title: String
    public let kind: String
    public let why: String
    public let required: Bool
}

public struct KnowledgeClosureReport: Equatable, Sendable {
    public let seed: [String]
    public let required: [KnowledgeClosureCandidate]
    public let optional: [KnowledgeClosureCandidate]
    public let excluded: [String]
}

public struct KnowledgeInheritedRestriction: Equatable, Sendable {
    public let sourceRef: String
    public let restriction: String
    public let value: Bool
}

/// Publisher request. Everything that can change the bytes is explicit here,
/// so `preview` and `confirm` can replay the same package and the same digest;
/// `created_at` defaults to the current UTC second for a fresh draft.
public struct KnowledgePublishRequest: Sendable {
    public var seedNodeIDs: [String]
    public var roomID: String?
    public var topicRootNodeID: String?
    /// Closure candidates the user chose to include (`S* ⊇ S`).
    public var includeNodeIDs: [String]
    public var packageName: String
    public var packageVersion: String
    public var title: String
    public var summary: String
    public var language: String
    /// RFC3339 UTC. Pass the value returned by preview to confirm.
    public var createdAt: String?
    public var publisherDisplayName: String?
    public var publisherContact: String?
    public var includeTimestamps: Bool
    public var permissions: [String: Bool]?
    public var attributionText: String
    public var termsText: String?
    public var expiresAt: String?
    /// Waiver keys `rule@location` for R5 warnings the user accepted.
    public var waivedWarnings: [String]
    /// Local `note_sources.source_ref` (or attachment slug) explicitly waived
    /// for the R9 unscanned-binary exception. The evidence still records
    /// `attachment_scan = unscanned_waived`; nothing is called scanned.
    public var waivedUnscannedAttachments: [String]
    /// `note_edges.edge_seq` values the user marks "cannot be verified with
    /// this package" (boundary `unverifiable` instead of `undisclosed_private`).
    public var unverifiableEdgeSeqs: [Int64]
    public var retractLocalNodeIDs: [String]
    public var derivedFromPackages: [String]
    /// Missing upstream `kp_policy` may be declared by setting every
    /// permission false; without this flag publication fails closed.
    public var acknowledgeMissingUpstreamPolicy: Bool

    public init(
        seedNodeIDs: [String] = [],
        roomID: String? = nil,
        topicRootNodeID: String? = nil,
        includeNodeIDs: [String] = [],
        packageName: String,
        packageVersion: String = "1.0.0",
        title: String,
        summary: String,
        language: String = "zh-CN",
        createdAt: String? = nil,
        publisherDisplayName: String? = nil,
        publisherContact: String? = nil,
        includeTimestamps: Bool = false,
        permissions: [String: Bool]? = nil,
        attributionText: String? = nil,
        termsText: String? = nil,
        expiresAt: String? = nil,
        waivedWarnings: [String] = [],
        waivedUnscannedAttachments: [String] = [],
        unverifiableEdgeSeqs: [Int64] = [],
        retractLocalNodeIDs: [String] = [],
        derivedFromPackages: [String] = [],
        acknowledgeMissingUpstreamPolicy: Bool = false
    ) {
        self.seedNodeIDs = seedNodeIDs
        self.roomID = roomID
        self.topicRootNodeID = topicRootNodeID
        self.includeNodeIDs = includeNodeIDs
        self.packageName = packageName
        self.packageVersion = packageVersion
        self.title = title
        self.summary = summary
        self.language = language
        self.createdAt = createdAt
        self.publisherDisplayName = publisherDisplayName
        self.publisherContact = publisherContact
        self.includeTimestamps = includeTimestamps
        self.permissions = permissions
        self.attributionText = attributionText ?? "VeriCarry Local Publisher"
        self.termsText = termsText
        self.expiresAt = expiresAt
        self.waivedWarnings = waivedWarnings
        self.waivedUnscannedAttachments = waivedUnscannedAttachments
        self.unverifiableEdgeSeqs = unverifiableEdgeSeqs
        self.retractLocalNodeIDs = retractLocalNodeIDs
        self.derivedFromPackages = derivedFromPackages
        self.acknowledgeMissingUpstreamPolicy = acknowledgeMissingUpstreamPolicy
    }
}

public struct KnowledgePublishPreview: Equatable, Sendable {
    public let packageID: String
    public let packageDigest: String
    public let packageLineageID: String
    public let previewDigest: String?
    public let createdAt: String
    public let packageName: String
    public let packageVersion: String
    public let nodeIDs: [String]
    public let relationCount: Int
    public let sourceCount: Int
    public let evidenceCount: Int
    public let attachmentCount: Int
    public let closure: KnowledgeClosureReport
    public let boundaryCounts: [String: Int]
    public let hasUndisclosedRelations: Bool
    public let permissions: [String: Bool]
    public let inheritedRestrictions: [KnowledgeInheritedRestriction]
    public let permissionsUnverified: Bool
    public let previousPackageID: String?
    public let warnings: [KnowledgeRedactionFinding]
    public let blockers: [KnowledgeRedactionFinding]
    public let waivers: [String]
    public let files: [String: String]
    /// True when there are no blockers and no unwaived warnings; only then
    /// does the preview have a confirmable `previewDigest`.
    public var canConfirm: Bool { blockers.isEmpty && previewDigest != nil }
}

public struct KnowledgePublishReceipt: Equatable, Sendable {
    public let packageID: String
    public let packageDigest: String
    public let packageLineageID: String
    public let previewDigest: String
    public let createdAt: String
    public let archivePath: String
    public let writtenBytes: Int
}

// MARK: - Publisher implementation

extension ESISDatabase {
    private struct LocalNodeRow {
        let nodeID: String
        let roomID: String?
        let kind: String
        let revision: Int
        let versionID: String
        let title: String
        let body: String
        let keywordsText: String
        let conflict: Bool
        let status: String
        let createdAt: String
        var keywords: [String] {
            guard let value = ESISDatabase.kpJSONValue(fromLocalString: keywordsText) else { return [] }
            return (value.arrayValue ?? []).compactMap(\.stringValue)
        }
    }

    private struct LocalEdgeRow {
        let edgeSeq: Int64
        let fromNode: String
        let fromRevision: Int
        let toNode: String
        let kind: String
        let evidence: String?
    }

    private struct BuiltPublication {
        let preview: KnowledgePublishPreview
        let bytes: Data
        let manifest: JSONValue
    }

    /// Preview a package without writing it or touching `kp_publications`.
    public func previewKnowledgePackage(
        _ request: KnowledgePublishRequest,
        root: URL = ManagedPaths.knowledgeRoot,
        identity: KnowledgePublisherIdentity? = nil
    ) throws -> KnowledgePublishPreview {
        try buildPublication(request, root: root, identity: identity).preview
    }

    /// Confirm a previewed package: recompute, require the same `preview_digest`,
    /// run the shared validator on the written bytes, then persist the local
    /// publication record. The package lands under
    /// `<root>/published/<package_id>/package.vkpkg`.
    public func writeKnowledgePackage(
        _ request: KnowledgePublishRequest,
        expectedPreviewDigest: String,
        root: URL = ManagedPaths.knowledgeRoot,
        identity: KnowledgePublisherIdentity? = nil
    ) throws -> KnowledgePublishReceipt {
        let built = try buildPublication(request, root: root, identity: identity)
        guard built.preview.blockers.isEmpty, let digest = built.preview.previewDigest else {
            throw KnowledgePackageOperationError(
                code: "KP-POLICY-001",
                detail: "publication still has blocking findings: "
                    + built.preview.blockers.map { "\($0.rule)@\($0.location)" }.joined(separator: ","))
        }
        guard digest == expectedPreviewDigest else {
            throw KnowledgePackageOperationError(
                code: "KP-SCHEMA-001",
                detail: "preview_digest changed (expected \(expectedPreviewDigest), got \(digest)); recompute the preview")
        }
        let check = KPValidator.verify(built.bytes)
        guard check.accepted, let document = check.document else {
            throw KnowledgePackageOperationError(
                code: check.errors.first ?? "KP-SCHEMA-001",
                detail: "written package failed self-verification: \(check.detail ?? "")")
        }
        let paths = KnowledgePackagePaths(root: root)
        try paths.ensureRoot()
        let directory = paths.publishedPackageDirectory(packageId: built.preview.packageID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("package.vkpkg")
        try built.bytes.write(to: fileURL, options: .atomic)

        let now = KnowledgePackageTime.stamp()
        let waiversJSON = kpJSONString(from: .array(built.preview.waivers.map(JSONValue.string)))
        let options = kpRequestOptionsJSON(request)
        try transaction {
            try execBinding("""
            INSERT INTO kp_publications(
                package_id, package_digest, package_lineage_id, package_name,
                package_version, preview_digest, written_at, archive_path,
                options_json, waivers_json)
            VALUES(?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(package_id) DO UPDATE SET
                package_digest=excluded.package_digest,
                preview_digest=excluded.preview_digest,
                written_at=excluded.written_at,
                archive_path=excluded.archive_path,
                options_json=excluded.options_json,
                waivers_json=excluded.waivers_json;
            """) { stmt in
                try bind(stmt, 1, built.preview.packageID)
                try bind(stmt, 2, built.preview.packageDigest)
                try bind(stmt, 3, built.preview.packageLineageID)
                try bind(stmt, 4, built.preview.packageName)
                try bind(stmt, 5, built.preview.packageVersion)
                try bind(stmt, 6, digest)
                try bind(stmt, 7, now)
                try bind(stmt, 8, fileURL.path)
                try bind(stmt, 9, options)
                try bind(stmt, 10, waiversJSON)
            }
        }
        _ = document
        return KnowledgePublishReceipt(
            packageID: built.preview.packageID,
            packageDigest: built.preview.packageDigest,
            packageLineageID: built.preview.packageLineageID,
            previewDigest: digest,
            createdAt: built.preview.createdAt,
            archivePath: fileURL.path,
            writtenBytes: built.bytes.count)
    }

    private func kpRequestOptionsJSON(_ request: KnowledgePublishRequest) -> String {
        let options: JSONValue = .object([
            "seed_node_ids": .array(request.seedNodeIDs.map(JSONValue.string)),
            "room_id": request.roomID.map(JSONValue.string) ?? .null,
            "topic_root_node_id": request.topicRootNodeID.map(JSONValue.string) ?? .null,
            "include_node_ids": .array(request.includeNodeIDs.map(JSONValue.string)),
            "include_timestamps": .bool(request.includeTimestamps),
            "permissions": request.permissions.map { dict in
                JSONValue.object(dict.mapValues(JSONValue.bool))
            } ?? .null,
            "attribution_text": .string(request.attributionText),
            "terms_text": request.termsText.map(JSONValue.string) ?? .null,
            "expires_at": request.expiresAt.map(JSONValue.string) ?? .null,
            "waived_warnings": .array(request.waivedWarnings.map(JSONValue.string)),
            "waived_unscanned_attachments": .array(request.waivedUnscannedAttachments.map(JSONValue.string)),
            "unverifiable_edge_seqs": .array(request.unverifiableEdgeSeqs.map(JSONValue.int)),
            "retract_local_node_ids": .array(request.retractLocalNodeIDs.map(JSONValue.string)),
            "derived_from_packages": .array(request.derivedFromPackages.map(JSONValue.string)),
            "acknowledge_missing_upstream_policy": .bool(request.acknowledgeMissingUpstreamPolicy)
        ])
        return kpJSONString(from: options)
    }

    // MARK: build

    private func buildPublication(
        _ request: KnowledgePublishRequest,
        root: URL,
        identity: KnowledgePublisherIdentity?
    ) throws -> BuiltPublication {
        let paths = KnowledgePackagePaths(root: root)
        let publisher: KnowledgePublisherIdentity
        if let identity {
            publisher = identity
        } else {
            try paths.ensureRoot()
            publisher = try KnowledgePublisherIdentity.loadOrCreate(
                at: paths.publisherKeyFile,
                displayName: request.publisherDisplayName ?? "VeriCarry Local Publisher")
        }
        let createdAt = request.createdAt ?? KnowledgePackageTime.stamp()
        let lineageID = KPDigest.lineageID(rootKeyID: publisher.keyID, packageName: request.packageName)

        let allNodes = try kpLoadCurrentNodes()
        let nodeByID = Dictionary(uniqueKeysWithValues: allNodes.map { ($0.nodeID, $0) })
        let edges = try kpLoadCurrentEdges()

        // Selection: explicit node ids, a room's knowledge nodes, and/or a
        // topic subtree (following part_of downward). digest/room_brief are
        // never exportable (R9).
        var seed = Set<String>()
        var excluded: [String] = []
        for id in request.seedNodeIDs {
            guard let node = nodeByID[id] else {
                throw KnowledgePackageOperationError(code: "KP-SCHEMA-001", detail: "seed node \(id) is not current")
            }
            if KnowledgePackageContract.packageNodeType(forLocalKind: node.kind) == nil {
                excluded.append(id)
            } else {
                seed.insert(id)
            }
        }
        if let roomID = request.roomID {
            for node in allNodes where node.roomID == roomID {
                if KnowledgePackageContract.packageNodeType(forLocalKind: node.kind) != nil {
                    seed.insert(node.nodeID)
                } else {
                    excluded.append(node.nodeID)
                }
            }
        }
        if let topicRoot = request.topicRootNodeID {
            guard let rootNode = nodeByID[topicRoot], rootNode.kind == "topic" else {
                throw KnowledgePackageOperationError(
                    code: "KP-SCHEMA-001", detail: "topic root \(topicRoot) is not a current topic node")
            }
            seed.insert(topicRoot)
            var frontier = [topicRoot]
            var visited = Set<String>([topicRoot])
            while let current = frontier.popLast() {
                for edge in edges where edge.kind == "part_of" && edge.toNode == current {
                    if visited.insert(edge.fromNode).inserted,
                       let child = nodeByID[edge.fromNode],
                       KnowledgePackageContract.packageNodeType(forLocalKind: child.kind) != nil {
                        seed.insert(edge.fromNode)
                        frontier.append(edge.fromNode)
                    }
                }
            }
        }
        if seed.isEmpty {
            throw KnowledgePackageOperationError(
                code: "KP-SCHEMA-001", detail: "selection contains no exportable knowledge nodes")
        }

        // Closure report over the seed set. Only edges with exactly one
        // endpoint in the seed contribute a candidate.
        var requiredCandidates: [String: KnowledgeClosureCandidate] = [:]
        var optionalCandidates: [String: KnowledgeClosureCandidate] = [:]
        for edge in edges where KnowledgePackageContract.packageRelationKinds.contains(edge.kind) {
            let fromSelected = seed.contains(edge.fromNode)
            let toSelected = seed.contains(edge.toNode)
            guard fromSelected != toSelected else { continue }
            let neighbor = fromSelected ? edge.toNode : edge.fromNode
            guard let node = nodeByID[neighbor] else { continue }
            guard KnowledgePackageContract.packageNodeType(forLocalKind: node.kind) != nil else { continue }
            let direction = fromSelected ? "from" : "to"
            let classification = kpClosureClassification(kind: edge.kind, selectedRole: direction)
            let candidate = KnowledgeClosureCandidate(
                nodeID: neighbor, title: node.title, kind: edge.kind,
                why: "\(edge.kind) \(direction) → \(fromSelected ? "to" : "from")",
                required: classification == .required)
            if classification == .required {
                if requiredCandidates[neighbor] == nil { requiredCandidates[neighbor] = candidate }
            } else if optionalCandidates[neighbor] == nil && requiredCandidates[neighbor] == nil {
                optionalCandidates[neighbor] = candidate
            }
        }
        for id in request.includeNodeIDs {
            requiredCandidates.removeValue(forKey: id)
            optionalCandidates.removeValue(forKey: id)
        }
        let closure = KnowledgeClosureReport(
            seed: seed.sorted(),
            required: requiredCandidates.values.sorted { $0.nodeID < $1.nodeID },
            optional: optionalCandidates.values.sorted { $0.nodeID < $1.nodeID },
            excluded: Array(Set(excluded)).sorted())

        // Final selected set S*.
        var selected = seed
        for id in request.includeNodeIDs {
            guard let node = nodeByID[id] else {
                throw KnowledgePackageOperationError(
                    code: "KP-SCHEMA-001", detail: "included node \(id) is not current")
            }
            guard KnowledgePackageContract.packageNodeType(forLocalKind: node.kind) != nil else {
                throw KnowledgePackageOperationError(
                    code: "KP-SCHEMA-001", detail: "node \(id) is \(node.kind) and cannot be exported in P0")
            }
            selected.insert(id)
        }
        // A retracted node cannot also be present in the same release.
        let retractedLocal = request.retractLocalNodeIDs.filter { selected.contains($0) }
        for id in retractedLocal { selected.remove(id) }
        if selected.isEmpty {
            throw KnowledgePackageOperationError(
                code: "KP-SCHEMA-001", detail: "no nodes remain after retraction")
        }

        // Node identity mapping (lineage-scoped, full 64-hex imported identity
        // uses the lineage later; published ids are short and stable in-lineage).
        func packageNodeID(_ localID: String) -> String {
            KPDigest.publishedNodeID(lineageID: lineageID, localNodeID: localID)
        }
        let localByPackageID = Dictionary(uniqueKeysWithValues: selected.map { (packageNodeID($0), $0) })
        let packageIDs = Set(localByPackageID.keys)

        // Policy: defaults + caller overrides, then inherited restrictions.
        var permissions = KnowledgePackageContract.defaultPermissions
        if let overrides = request.permissions {
            for (key, value) in overrides {
                guard KnowledgePackageContract.permissionKeys.contains(key) else {
                    throw KnowledgePackageOperationError(
                        code: "KP-POLICY-001", detail: "unknown permission key \(key)")
                }
                permissions[key] = value
            }
        }
        var inherited: [KnowledgeInheritedRestriction] = []
        var permissionsUnverified = false
        var blockingPolicy: [KnowledgeRedactionFinding] = []

        let selectedLocalIDs = selected.sorted()
        var upstreamPackages = Set<String>()
        for localID in selectedLocalIDs {
            let nodeUpstream = try kpUpstreamPackages(forLocalNode: localID)
            upstreamPackages.formUnion(nodeUpstream)
        }
        // Source edges from selected local nodes into imported local nodes are
        // also upstream relationships.
        for edge in edges where KnowledgePackageContract.sourceEdgeSet.contains(edge.kind) {
            guard selected.contains(edge.fromNode) else { continue }
            let targets = try kpUpstreamPackages(forLocalNode: edge.toNode)
            upstreamPackages.formUnion(targets)
        }
        for packageID in upstreamPackages.sorted() {
            guard let policy = try kpLoadPolicy(packageID: packageID) else {
                // Publication Contract §9: a missing upstream policy can only
                // be replaced by the user's explicit declaration, never by the
                // defaults. Undeclared keys are false; `read=false` is still
                // refused by the validator (KP-POLICY-003), so a declaration
                // that denies reading cannot produce a package at all.
                guard request.acknowledgeMissingUpstreamPolicy else {
                    throw KnowledgePackageOperationError(
                        code: "KP-POLICY-001",
                        detail: "upstream policy for \(packageID) is missing; declare permissions explicitly")
                }
                guard let declared = request.permissions,
                      Set(declared.keys) == Set(KnowledgePackageContract.permissionKeys)
                else {
                    throw KnowledgePackageOperationError(
                        code: "KP-POLICY-001",
                        detail: "upstream policy for \(packageID) is missing; declare all 9 permissions explicitly")
                }
                for key in KnowledgePackageContract.permissionKeys {
                    let value = declared[key] ?? false
                    permissions[key] = value
                    if !value {
                        inherited.append(.init(sourceRef: "kp:\(packageID)", restriction: key, value: false))
                    }
                }
                permissionsUnverified = true
                continue
            }
            for key in KnowledgePackageContract.permissionKeys {
                if policy[key] == false {
                    permissions[key] = false
                    inherited.append(.init(sourceRef: "kp:\(packageID)", restriction: key, value: false))
                }
            }
            // G6 / G11: republishing upstream content is blocked when either
            // derivation or redistribution is denied. The caller's own
            // permissions cannot widen what the upstream declared.
            if policy["redistribute"] == false {
                blockingPolicy.append(.init(
                    rule: "G11", severity: "blocking", location: "policy",
                    detail: "upstream \(packageID) forbids redistribution"))
            }
            if policy["derive"] == false {
                blockingPolicy.append(.init(
                    rule: "G6", severity: "blocking", location: "policy",
                    detail: "upstream \(packageID) forbids derivation"))
            }
        }
        // De-duplicate inherited restrictions by source+restriction.
        var seenRestriction = Set<String>()
        inherited = inherited.filter {
            seenRestriction.insert("\($0.sourceRef)|\($0.restriction)").inserted
        }

        // Relations and boundary classification.
        var relations: [JSONValue] = []
        var boundaryCounts: [String: Int] = [:]
        var hiddenKeys = Set<String>()
        var seenRelationIDs = Set<String>()
        for edge in edges where KnowledgePackageContract.packageRelationKinds.contains(edge.kind) {
            let fromIn = selected.contains(edge.fromNode)
            let toIn = selected.contains(edge.toNode)
            guard fromIn || toIn else { continue }
            var fromValue: JSONValue = .null
            var toValue: JSONValue = .null
            var external: JSONValue = .null
            var unresolved: JSONValue = .null
            var boundary: String
            var missingRole: String?
            var targetRef: String?

            if fromIn && toIn {
                var fromID = packageNodeID(edge.fromNode)
                var toID = packageNodeID(edge.toNode)
                if KnowledgePackageContract.symmetricKinds.contains(edge.kind),
                   Array(toID.utf8).lexicographicallyPrecedes(Array(fromID.utf8)) {
                    swap(&fromID, &toID)
                }
                fromValue = .string(fromID)
                toValue = .string(toID)
                boundary = "in_package"
            } else {
                missingRole = fromIn ? "to" : "from"
                let presentPackageID = packageNodeID(fromIn ? edge.fromNode : edge.toNode)
                let missingLocalID = fromIn ? edge.toNode : edge.fromNode
                if fromIn { fromValue = .string(presentPackageID) } else { toValue = .string(presentPackageID) }
                if request.unverifiableEdgeSeqs.contains(edge.edgeSeq) {
                    boundary = "unverifiable"
                    unresolved = .object(["role": .string(missingRole!)])
                } else if let externalRef = try kpExternalTargetRef(forLocalNode: missingLocalID) {
                    boundary = "external_package"
                    targetRef = externalRef
                    external = .object([
                        "role": .string(missingRole!),
                        "target_ref": .string(externalRef)
                    ])
                } else {
                    boundary = "undisclosed_private"
                    unresolved = .object(["role": .string(missingRole!)])
                }
                if boundary == "undisclosed_private" || boundary == "unverifiable" {
                    let key = "\(presentPackageID)|\(edge.kind)|\(missingRole!)"
                    if !hiddenKeys.insert(key).inserted { continue }
                }
            }
            let relationID = KPDigest.relationID(
                from: fromValue.stringValue, to: toValue.stringValue,
                kind: edge.kind, targetRef: targetRef, missingRole: missingRole)
            guard seenRelationIDs.insert(relationID).inserted else { continue }
            boundaryCounts[boundary, default: 0] += 1
            relations.append(.object([
                "relation_id": .string(relationID),
                "kind": .string(edge.kind),
                "from": fromValue,
                "to": toValue,
                "external": external,
                "unresolved": unresolved,
                "boundary": .string(boundary),
                "evidence": .null
            ]))
        }
        relations.sort { ($0["relation_id"]?.stringValue ?? "") < ($1["relation_id"]?.stringValue ?? "") }

        // Sources / evidence / attachments.
        let rootPaths = try kpRegisteredRootPaths()
        let publicationDate = KnowledgePackageTime.dateOnly(fromStamp: createdAt)
        var sourceValues: [String: JSONValue] = [:]
        var evidenceValues: [String: JSONValue] = [:]
        var attachmentEntries: [(path: String, data: Data)] = []
        var sourceIDByNode: [String: [String]] = [:]
        var evidenceIDByNode: [String: [String]] = [:]
        var findings: [KnowledgeRedactionFinding] = []

        for localID in selectedLocalIDs {
            guard let node = nodeByID[localID] else { continue }
            let packageID = packageNodeID(localID)
            var nodeSourceIDs: [String] = []
            var nodeEvidenceIDs: [String] = []
            for source in try kpLoadNodeSources(noteID: node.versionID) {
                guard source.kind != "note", source.kind != "node" else { continue }
                let sourceKey = "\(packageID)|\(source.kind)|\(source.ref)"
                let sourceID = "src_" + String(KPDigest.sha256Hex("vkpkg-source\n" + sourceKey).prefix(16))
                let evidenceID = "ev_" + String(KPDigest.sha256Hex("vkpkg-evidence\n" + sourceID + "\n" + source.kind).prefix(12))
                var sourceKind = "other"
                var disclosure = "partial"
                var attestation = "publisher_attested"
                var sourceTitle = "Local \(source.kind) source"
                var sourceSHA: String?
                var evidenceKind = "observation"
                var evidenceClaim = "Source content withheld from the package."
                var attachmentPath: String?
                var attachmentScan: String?

                switch source.kind {
                case "turn", "digest":
                    sourceKind = "conversation"
                    disclosure = "withheld"
                    sourceTitle = "Local conversation source (withheld)"
                case "settlement":
                    sourceKind = "settlement_record"
                    disclosure = "withheld"
                    sourceTitle = "Local settlement record (withheld)"
                case "object":
                    sourceKind = "attached_file"
                    disclosure = "partial"
                    sourceTitle = "Attached local object"
                    if let objectData = try kpLoadObjectData(ref: source.ref) {
                        let sha = KPDigest.sha256Hex(objectData)
                        let textLike = String(data: objectData, encoding: .utf8) != nil
                        let rawSlug = textLike ? "object-\(sha.prefix(12)).txt" : "object-\(sha.prefix(12)).bin"
                        guard let slug = KnowledgeRedactionScanner.AttachmentTextPolicy.slug(from: rawSlug) else {
                            findings.append(.init(rule: "R8", severity: "blocking",
                                                  location: "attachment:\(source.ref)",
                                                  detail: "cannot normalise attachment name"))
                            continue
                        }
                        let path = "attachments/\(sha)/\(slug)"
                        let waiverKey = source.ref
                        if KnowledgeRedactionScanner.AttachmentTextPolicy.isExtractableText(fileName: slug) {
                            let scans = KnowledgeRedactionScanner.scanAttachment(
                                fileName: slug, data: objectData,
                                location: "attachment:\(source.ref)", rootPaths: rootPaths)
                            findings.append(contentsOf: scans)
                            attachmentScan = "scanned"
                        } else if request.waivedUnscannedAttachments.contains(waiverKey)
                                    || request.waivedUnscannedAttachments.contains(slug) {
                            attachmentScan = "unscanned_waived"
                        } else {
                            findings.append(.init(
                                rule: "R9", severity: "blocking",
                                location: "attachment:\(source.ref)",
                                detail: "binary attachment requires an explicit per-item waiver"))
                            attachmentScan = nil
                        }
                        if attachmentScan != nil {
                            attachmentPath = path
                            attachmentEntries.append((path: path, data: objectData))
                            sourceSHA = sha
                            evidenceKind = "attachment"
                            evidenceClaim = "Attachment exported with the package."
                            attestation = "evidence_attached"
                        }
                    }
                default:
                    sourceKind = "other"
                    disclosure = "partial"
                    sourceTitle = "Local \(source.kind) source"
                }

                if sourceValues[sourceID] == nil {
                    sourceValues[sourceID] = .object([
                        "source_id": .string(sourceID),
                        "source_kind": .string(sourceKind),
                        "title": .string(sourceTitle),
                        "locator": .null,
                        "disclosure": .string(disclosure),
                        "attestation": .string(attestation),
                        "observed_at": .null,
                        "sha256": sourceSHA.map(JSONValue.string) ?? .null,
                        "note": .null
                    ])
                }
                if evidenceValues[evidenceID] == nil {
                    evidenceValues[evidenceID] = .object([
                        "evidence_id": .string(evidenceID),
                        "source_id": .string(sourceID),
                        "kind": .string(evidenceKind),
                        "claim": .string(evidenceClaim),
                        "quote": .null,
                        "quote_sha256": .null,
                        "locator": .null,
                        "recorded_at": .string(publicationDate),
                        "method": .null,
                        "attachment": attachmentPath.map(JSONValue.string) ?? .null,
                        "attachment_scan": attachmentScan.map(JSONValue.string) ?? .null,
                        "reviews": .array([])
                    ])
                }
                if !nodeSourceIDs.contains(sourceID) { nodeSourceIDs.append(sourceID) }
                if !nodeEvidenceIDs.contains(evidenceID) { nodeEvidenceIDs.append(evidenceID) }
            }
            sourceIDByNode[packageID] = nodeSourceIDs.sorted()
            evidenceIDByNode[packageID] = nodeEvidenceIDs.sorted()
        }

        // Nodes.
        let derivedFromTargets = Set(edges.filter { $0.kind == "derived_from" }.map(\.fromNode))
        let partOfTargets = Dictionary(
            edges.filter { $0.kind == "part_of" }.map { ($0.fromNode, $0.toNode) },
            uniquingKeysWith: { first, _ in first })
        var nodeValues: [JSONValue] = []
        for packageID in packageIDs.sorted() {
            guard let localID = localByPackageID[packageID], let node = nodeByID[localID] else { continue }
            guard let nodeType = KnowledgePackageContract.packageNodeType(forLocalKind: node.kind) else { continue }
            let epistemic: String
            if nodeType == "fact" { epistemic = "fact" }
            else if node.conflict { epistemic = "disputed" }
            else if derivedFromTargets.contains(localID) { epistemic = "inference" }
            else { epistemic = "claim" }
            let sourceIDs = sourceIDByNode[packageID] ?? []
            let evidenceIDs = evidenceIDByNode[packageID] ?? []
            let parentTopic: JSONValue
            if let parentLocal = partOfTargets[localID], selected.contains(parentLocal),
               nodeByID[parentLocal]?.kind == "topic" {
                parentTopic = .string(packageNodeID(parentLocal))
            } else {
                parentTopic = .null
            }
            let applicability: JSONValue = .null
            let contentSHA = KPDigest.contentSHA256(
                nodeType: nodeType, title: node.title, content: node.body,
                epistemicStatus: epistemic, applicability: applicability)
            nodeValues.append(.object([
                "node_id": .string(packageID),
                "revision": .int(Int64(node.revision)),
                "node_type": .string(nodeType),
                "title": .string(node.title),
                "content": .string(node.body),
                "epistemic_status": .string(epistemic),
                "applicability": applicability,
                "keywords": .array(node.keywords.map(JSONValue.string)),
                "provenance_refs": .array(sourceIDs.map(JSONValue.string)),
                "evidence_refs": .array(evidenceIDs.map(JSONValue.string)),
                "parent_topic": parentTopic,
                "conflict": .bool(node.conflict),
                "withheld_basis": .bool(sourceIDs.isEmpty && evidenceIDs.isEmpty),
                "created_at": request.includeTimestamps ? .string(node.createdAt) : .null,
                "updated_at": .null,
                "content_sha256": .string(contentSHA)
            ]))
        }

        let sourceValuesSorted = sourceValues.keys.sorted().map { sourceValues[$0]! }
        let evidenceValuesSorted = evidenceValues.keys.sorted().map { evidenceValues[$0]! }

        // Retractions (node ids mapped through the same lineage function).
        var retractedValues: [JSONValue] = []
        for localID in retractedLocal {
            var lastRev: Int64?
            if let node = nodeByID[localID] { lastRev = Int64(node.revision) }
            retractedValues.append(.object([
                "node_id": .string(packageNodeID(localID)),
                "last_revision": lastRev.map(JSONValue.int) ?? .null,
                "reason": .null
            ]))
        }

        let counts: JSONValue = .object([
            "nodes": .int(Int64(nodeValues.count)),
            "relations": .int(Int64(relations.count)),
            "sources": .int(Int64(sourceValuesSorted.count)),
            "evidence": .int(Int64(evidenceValuesSorted.count)),
            "attachments": .int(Int64(attachmentEntries.count))
        ])
        let previous = try kpPreviousPublication(lineageID: lineageID)
        let supersedes = previous.map { [JSONValue.string($0)] } ?? []
        let manifest: JSONValue = .object([
            "spec_version": .string(KnowledgePackageContract.specVersion),
            "package_name": .string(request.packageName),
            "package_version": .string(request.packageVersion),
            "package_lineage_id": .string(lineageID),
            "title": .string(request.title),
            "summary": .string(request.summary),
            "language": .string(request.language),
            "created_at": .string(createdAt),
            "publisher": .object([
                "key_id": .string(publisher.keyID),
                "public_key": .string(publisher.publicKeyBase64),
                "display_name": .string(request.publisherDisplayName ?? publisher.displayName),
                "contact": request.publisherContact.map(JSONValue.string) ?? .null
            ]),
            "lineage": .object([
                "supersedes_packages": .array(supersedes),
                "derived_from_packages": .array(request.derivedFromPackages.map(JSONValue.string))
            ]),
            "counts": counts,
            "withheld": .bool(relations.contains { relation in
                let boundary = relation["boundary"]?.stringValue ?? ""
                return boundary == "undisclosed_private" || boundary == "unverifiable"
            }),
            "retracted_nodes": .array(retractedValues),
            "entry": .object(["overview": .string("overview.md")]),
            "policy_ref": .string("policy/permissions.json"),
            "x_extensions": .object([:])
        ])

        let permissionsObject: JSONValue = .object(
            Dictionary(uniqueKeysWithValues: KnowledgePackageContract.permissionKeys.map {
                ($0, JSONValue.bool(permissions[$0] ?? false))
            }))
        let policy: JSONValue = .object([
            "policy_version": .int(1),
            "permissions": permissionsObject,
            "citation_required": .bool(true),
            "attribution_text": .string(request.attributionText),
            "terms_text": request.termsText.map(JSONValue.string) ?? .null,
            "expires_at": request.expiresAt.map(JSONValue.string) ?? .null,
            "inherited_restrictions": .array(inherited.map { item in
                .object([
                    "source_ref": .string(item.sourceRef),
                    "restriction": .string(item.restriction),
                    "value": .bool(item.value)
                ])
            })
        ])
        let overview = kpOverview(
            title: request.title, summary: request.summary,
            nodes: nodeValues.count, relations: relations.count,
            sources: sourceValuesSorted.count, evidence: evidenceValuesSorted.count,
            attachments: attachmentEntries.count)

        // Redaction scan over the publication view.
        for localID in selectedLocalIDs {
            guard let node = nodeByID[localID] else { continue }
            let location = "node:\(packageNodeID(localID))"
            findings.append(contentsOf: KnowledgeRedactionScanner.scan(
                text: node.title, location: location + ".title", rootPaths: rootPaths))
            findings.append(contentsOf: KnowledgeRedactionScanner.scan(
                text: node.body, location: location + ".content", rootPaths: rootPaths))
            findings.append(contentsOf: KnowledgeRedactionScanner.scan(
                text: node.keywords.joined(separator: " "), location: location + ".keywords", rootPaths: rootPaths))
        }
        for source in sourceValuesSorted {
            if let title = source["title"]?.stringValue {
                findings.append(contentsOf: KnowledgeRedactionScanner.scan(
                    text: title, location: "source:\(source["source_id"]?.stringValue ?? "?")",
                    rootPaths: rootPaths))
            }
        }
        for evidence in evidenceValuesSorted {
            if let claim = evidence["claim"]?.stringValue {
                findings.append(contentsOf: KnowledgeRedactionScanner.scan(
                    text: claim, location: "evidence:\(evidence["evidence_id"]?.stringValue ?? "?")",
                    rootPaths: rootPaths))
            }
        }
        findings.append(contentsOf: KnowledgeRedactionScanner.scan(
            text: overview, location: "overview.md", rootPaths: rootPaths))
        findings.append(contentsOf: blockingPolicy)

        let waiverSet = Set(request.waivedWarnings)
        var waived: [String] = []
        var blockers: [KnowledgeRedactionFinding] = []
        var warnings: [KnowledgeRedactionFinding] = []
        var seenFinding = Set<String>()
        for finding in findings {
            let key = "\(finding.rule)@\(finding.location)"
            guard seenFinding.insert(key).inserted else { continue }
            if finding.isBlocking {
                blockers.append(finding)
            } else if finding.isWarning {
                if waiverSet.contains(key) {
                    waived.append(key)
                } else {
                    warnings.append(finding)
                }
            }
        }
        for attachment in attachmentEntries {
            if let evidence = evidenceValuesSorted.first(where: {
                $0["attachment"]?.stringValue == attachment.path
            }), evidence["attachment_scan"]?.stringValue == "unscanned_waived" {
                waived.append("attachment:\(attachment.path)")
            }
        }

        // Files and checksum/digest/signature.
        let nodesData = kpNDJSON(nodeValues)
        let relationsData = kpNDJSON(relations)
        let briefsData = Data()
        let sourcesData = kpNDJSON(sourceValuesSorted)
        let evidenceData = kpNDJSON(evidenceValuesSorted)
        let manifestData = CanonicalJSON.encodeBytes(manifest)
        let policyData = CanonicalJSON.encodeBytes(policy)
        let overviewData = Data(overview.utf8)
        var fileMap: [String: Data] = [
            "manifest.json": manifestData,
            "overview.md": overviewData,
            "knowledge/nodes.ndjson": nodesData,
            "knowledge/relations.ndjson": relationsData,
            "knowledge/briefs.ndjson": briefsData,
            "provenance/sources.ndjson": sourcesData,
            "provenance/evidence.ndjson": evidenceData,
            "policy/permissions.json": policyData
        ]
        for attachment in attachmentEntries { fileMap[attachment.path] = attachment.data }
        let hashes: [String: JSONValue] = Dictionary(uniqueKeysWithValues: fileMap.keys.sorted().map {
            ($0, .string(KPDigest.sha256Hex(fileMap[$0]!)))
        })
        let checksums: JSONValue = .object([
            "algorithm": .string("sha256"),
            "files": .object(hashes)
        ])
        let checksumsData = CanonicalJSON.encodeBytes(checksums)
        let digest = KPDigest.packageDigest(checksums: checksums)
        let signatureBytes = try publisher.keyPair.sign(KPDigest.signatureMessage(packageDigestHex: digest))
        let signature: JSONValue = .object([
            "alg": .string("ed25519"),
            "key_id": .string(publisher.keyID),
            "signature": .string(signatureBytes.base64EncodedString()),
            "signed_at": .string(createdAt),
            "signed_digest": .string("sha256:" + digest)
        ])
        let signatureData = CanonicalJSON.encodeBytes(signature)
        let allEntries = fileMap.map { (path: $0.key, data: $0.value) } + [
            (path: "integrity/checksums.json", data: checksumsData),
            (path: "integrity/signature.json", data: signatureData)
        ]
        let archive = Zip.writeDeterministic(allEntries)
        let verify = KPValidator.verify(archive)
        guard verify.accepted, let verified = verify.document else {
            let code = verify.errors.first ?? "KP-SCHEMA-001"
            // G6/G11 policy blocks must surface under their own code.
            if !blockingPolicy.isEmpty, let first = blockingPolicy.first {
                throw KnowledgePackageOperationError(code: first.rule, detail: first.detail)
            }
            throw KnowledgePackageOperationError(code: code, detail: verify.detail ?? "self-verification failed")
        }

        let previewPayload: JSONValue = .object([
            "manifest": manifest,
            "files": checksums["files"] ?? .object([:]),
            "waivers": .array(waived.sorted().map(JSONValue.string))
        ])
        let previewDigest: String? = (blockers.isEmpty && warnings.isEmpty)
            ? KPDigest.sha256Hex(CanonicalJSON.encodeBytes(previewPayload))
            : nil

        let preview = KnowledgePublishPreview(
            packageID: verified.packageId,
            packageDigest: digest,
            packageLineageID: lineageID,
            previewDigest: previewDigest,
            createdAt: createdAt,
            packageName: request.packageName,
            packageVersion: request.packageVersion,
            nodeIDs: verified.nodes.map(\.nodeId),
            relationCount: verified.relations.count,
            sourceCount: verified.sources.count,
            evidenceCount: verified.evidence.count,
            attachmentCount: verified.attachmentPaths.count,
            closure: closure,
            boundaryCounts: boundaryCounts,
            hasUndisclosedRelations: (boundaryCounts["undisclosed_private"] ?? 0) > 0
                || (boundaryCounts["unverifiable"] ?? 0) > 0,
            permissions: permissions,
            inheritedRestrictions: inherited,
            permissionsUnverified: permissionsUnverified,
            previousPackageID: previous,
            warnings: warnings,
            blockers: blockers,
            waivers: waived.sorted(),
            files: Dictionary(uniqueKeysWithValues: hashes.map { ($0.key, $0.value.stringValue ?? "") }))
        return BuiltPublication(preview: preview, bytes: archive, manifest: manifest)
    }

    // MARK: local queries

    private enum ClosureClassification { case required, optional }

    private func kpClosureClassification(kind: String, selectedRole: String) -> ClosureClassification {
        if selectedRole == "from" {
            switch kind {
            case "derived_from", "depends_on", "applies_under": return .required
            default: return .optional
            }
        } else {
            switch kind {
            case "supports", "qualifies": return .required
            default: return .optional
            }
        }
    }

    private func kpLoadCurrentNodes() throws -> [LocalNodeRow] {
        let stmt = try prepare("""
        SELECT node_id, room_id, kind, revision, version_id, title, body, keywords,
               conflict, status, created_at
          FROM note_current
         ORDER BY node_id;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [LocalNodeRow] = []
        while try stepRowOrDone(stmt) {
            rows.append(LocalNodeRow(
                nodeID: kpColumnText(stmt, 0) ?? "",
                roomID: kpColumnText(stmt, 1),
                kind: kpColumnText(stmt, 2) ?? "",
                revision: Int(sqlite3_column_int64(stmt, 3)),
                versionID: kpColumnText(stmt, 4) ?? "",
                title: kpColumnText(stmt, 5) ?? "",
                body: kpColumnText(stmt, 6) ?? "",
                keywordsText: kpColumnText(stmt, 7) ?? "[]",
                conflict: sqlite3_column_int64(stmt, 8) != 0,
                status: kpColumnText(stmt, 9) ?? "",
                createdAt: kpColumnText(stmt, 10) ?? ""))
        }
        return rows
    }

    private func kpLoadCurrentEdges() throws -> [LocalEdgeRow] {
        let stmt = try prepare("""
        SELECT edge_seq, from_node, from_revision, to_node, kind, evidence
          FROM note_current_edges
         ORDER BY edge_seq;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [LocalEdgeRow] = []
        while try stepRowOrDone(stmt) {
            rows.append(LocalEdgeRow(
                edgeSeq: sqlite3_column_int64(stmt, 0),
                fromNode: kpColumnText(stmt, 1) ?? "",
                fromRevision: Int(sqlite3_column_int64(stmt, 2)),
                toNode: kpColumnText(stmt, 3) ?? "",
                kind: kpColumnText(stmt, 4) ?? "",
                evidence: kpColumnText(stmt, 5)))
        }
        return rows
    }

    private struct LocalSourceRow {
        let kind: String
        let ref: String
    }

    private func kpLoadNodeSources(noteID: String) throws -> [LocalSourceRow] {
        let stmt = try prepare("""
        SELECT source_kind, source_ref FROM note_sources WHERE note_id=? ORDER BY source_kind, source_ref;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, noteID)
        var rows: [LocalSourceRow] = []
        while try stepRowOrDone(stmt) {
            rows.append(LocalSourceRow(kind: kpColumnText(stmt, 0) ?? "", ref: kpColumnText(stmt, 1) ?? ""))
        }
        return rows
    }

    private func kpLoadObjectData(ref: String) throws -> Data? {
        var objectID = ref
        if ref.hasPrefix("object:") { objectID = String(ref.dropFirst("object:".count)) }
        guard objectID.utf8.count == 64 else { return nil }
        let stmt = try prepare("SELECT content FROM is_objects WHERE object_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, objectID)
        guard try stepRowOrDone(stmt) else { return nil }
        let bytes = Int(sqlite3_column_bytes(stmt, 0))
        if bytes > 0, let base = sqlite3_column_blob(stmt, 0) {
            return Data(bytes: base, count: bytes)
        }
        return Data()
    }

    /// Registered root paths for the R2 redaction rule. The `roots` table has
    /// no `locator` column: the absolute locator of a registered root lives in
    /// `display_name` beside `locator_type='path'` (the same field
    /// `importDirectoryNames` treats as the registered path oracle). The
    /// parent directory is included too, per Publication Contract §6 R2.
    private func kpRegisteredRootPaths() throws -> [String] {
        guard try tableExists("roots") else { return [] }
        let stmt = try prepare("""
        SELECT display_name FROM roots
         WHERE locator_type='path' AND display_name IS NOT NULL AND display_name <> '';
        """)
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while try stepRowOrDone(stmt) {
            guard let locator = kpColumnText(stmt, 0), !locator.isEmpty else { continue }
            out.insert(locator)
            let parent = (locator as NSString).deletingLastPathComponent
            if parent.count > 1 { out.insert(parent) }
        }
        return out.sorted()
    }

    private func kpPreviousPublication(lineageID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT package_id FROM kp_publications
         WHERE package_lineage_id=?
         ORDER BY written_at DESC, package_id DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, lineageID)
        return try stepRowOrDone(stmt) ? kpColumnText(stmt, 0) : nil
    }

    /// Package ids from which a local node derives its content: an accepted
    /// link onto the node itself or a `note_sources(kind='package')` anchor.
    private func kpUpstreamPackages(forLocalNode localNodeID: String) throws -> Set<String> {
        var out = Set<String>()
        let links = try prepare("""
        SELECT p.package_id FROM kp_links l
          JOIN kp_packages p ON p.package_id = l.package_id
         WHERE l.local_node_id=? AND l.acceptance='accepted';
        """)
        defer { sqlite3_finalize(links) }
        try bind(links, 1, localNodeID)
        while try stepRowOrDone(links) {
            if let id = kpColumnText(links, 0) { out.insert(id) }
        }
        // note_sources package anchors are stored on note ids `node@rev`.
        let anchors = try prepare("""
        SELECT DISTINCT ns.source_ref FROM note_sources ns
          JOIN note_revisions r ON r.note_id = ns.note_id
         WHERE r.node_id=? AND ns.source_kind='package';
        """)
        defer { sqlite3_finalize(anchors) }
        try bind(anchors, 1, localNodeID)
        while try stepRowOrDone(anchors) {
            guard let ref = kpColumnText(anchors, 0),
                  ref.hasPrefix("pkg:"), let hash = ref.split(separator: "#").first
            else { continue }
            let digest = String(hash.dropFirst(4))
            if let packageID = try kpPackageID(forDigest: digest) { out.insert(packageID) }
        }
        return out
    }

    private func kpPackageID(forDigest digest: String) throws -> String? {
        let stmt = try prepare("SELECT package_id FROM kp_packages WHERE digest=? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, digest)
        return try stepRowOrDone(stmt) ? kpColumnText(stmt, 0) : nil
    }

    private func kpLoadPolicy(packageID: String) throws -> [String: Bool]? {
        let stmt = try prepare("SELECT permissions_json FROM kp_policy WHERE package_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, packageID)
        guard try stepRowOrDone(stmt),
              let raw = kpColumnText(stmt, 0),
              let value = Self.kpJSONValue(fromLocalString: raw)
        else { return nil }
        var out: [String: Bool] = [:]
        for key in KnowledgePackageContract.permissionKeys {
            guard let flag = value[key]?.boolValue else { return nil }
            out[key] = flag
        }
        return out
    }

    /// `external_package` target ref for a missing endpoint that belongs to an
    /// installed package: `kp:<digest>#<node_id>@<revision>`.
    private func kpExternalTargetRef(forLocalNode localNodeID: String) throws -> String? {
        let stmt = try prepare("""
        SELECT p.digest, l.node_id, l.revision
          FROM kp_links l JOIN kp_packages p ON p.package_id = l.package_id
         WHERE l.local_node_id=? AND l.acceptance='accepted'
         ORDER BY l.decided_at DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, localNodeID)
        guard try stepRowOrDone(stmt),
              let digest = kpColumnText(stmt, 0),
              let nodeID = kpColumnText(stmt, 1)
        else { return nil }
        let revision = sqlite3_column_int64(stmt, 2)
        return "kp:\(digest)#\(nodeID)@\(revision)"
    }

    private func kpOverview(
        title: String, summary: String,
        nodes: Int, relations: Int, sources: Int, evidence: Int, attachments: Int
    ) -> String {
        """
        # \(title)

        \(summary)

        - nodes: \(nodes), relations: \(relations), sources: \(sources), evidence: \(evidence), attachments: \(attachments)
        """
    }

    private func kpNDJSON(_ rows: [JSONValue]) -> Data {
        guard !rows.isEmpty else { return Data() }
        var out = Data()
        for row in rows {
            out.append(CanonicalJSON.encodeBytes(row))
            out.append(0x0A)
        }
        return out
    }
}

func kpColumnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
    guard let text = sqlite3_column_text(stmt, index) else { return nil }
    return String(cString: text)
}
