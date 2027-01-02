import Foundation

extension KPValidator {

    // MARK: - Vocabulary (KNOWLEDGE_PACKAGE_SPEC §3–§6)

    static let nodeTypes: Set<String> = [
        "fact", "observation", "conclusion", "rule", "experience",
        "procedure", "question", "explanation", "condition", "topic"
    ]
    static let epistemicStatuses: Set<String> = ["fact", "claim", "inference", "disputed", "superseded"]
    static let relationKinds: Set<String> = [
        "derived_from", "supports", "conflicts_with", "supplements", "supersedes",
        "depends_on", "applies_under", "exception_to", "part_of", "same_topic", "qualifies"
    ]
    static let symmetricKinds: Set<String> = ["conflicts_with", "supplements", "same_topic"]
    static let boundaries: Set<String> = ["in_package", "external_package", "undisclosed_private", "unverifiable"]
    static let roles: Set<String> = ["from", "to"]
    static let sourceKinds: Set<String> = [
        "personal_observation", "conversation", "settlement_record", "public_document",
        "public_url", "attached_file", "knowledge_package", "other"
    ]
    static let disclosures: Set<String> = ["full", "partial", "withheld"]
    static let attestations: Set<String> = ["publisher_attested", "publicly_sourced", "evidence_attached"]
    static let evidenceKinds: Set<String> = ["quote", "observation", "test_result", "review_record", "dataset", "attachment"]
    static let reviewLevels: Set<String> = ["independently_reviewed", "reproducibly_verified"]
    static let attachmentScans: Set<String> = ["scanned", "unscanned_waived"]
    static let permissionKeys: Set<String> = [
        "discover", "read", "use", "cite", "derive", "redistribute",
        "commercial_use", "external_model_processing", "model_training"
    ]

    static let manifestFields: Set<String> = [
        "spec_version", "package_name", "package_version", "package_lineage_id", "title",
        "summary", "language", "created_at", "publisher", "lineage", "counts", "withheld",
        "retracted_nodes", "entry", "policy_ref", "x_extensions"
    ]
    static let publisherFields: Set<String> = ["key_id", "public_key", "display_name", "contact", "lineage_root_key_id"]
    static let nodeFields: Set<String> = [
        "node_id", "revision", "node_type", "title", "content", "epistemic_status",
        "applicability", "keywords", "provenance_refs", "evidence_refs",
        "parent_topic", "conflict", "withheld_basis", "created_at", "updated_at",
        "content_sha256"
    ]
    static let relationFields: Set<String> = [
        "relation_id", "kind", "from", "to", "external", "unresolved", "boundary",
        "evidence", "x_local_kind"
    ]
    static let sourceFields: Set<String> = [
        "source_id", "source_kind", "title", "locator", "disclosure", "attestation",
        "observed_at", "sha256", "note"
    ]
    static let evidenceFields: Set<String> = [
        "evidence_id", "source_id", "kind", "claim", "quote", "quote_sha256", "locator",
        "recorded_at", "method", "attachment", "attachment_scan", "reviews"
    ]
    static let briefFields: Set<String> = ["brief_id", "node_refs", "text", "lang"]
    static let policyFields: Set<String> = [
        "policy_version", "permissions", "citation_required", "attribution_text",
        "terms_text", "expires_at", "inherited_restrictions"
    ]

    // MARK: - Stage 3 entry point

    static func stageSchema(_ boot: Bootstrap) throws -> VerifiedDocument {
        let manifest = boot.manifest

        try rejectUnknown(manifest, manifestFields, "manifest")
        guard let packageVersion = manifest["package_version"]?.stringValue, isValidSemVer(packageVersion) else {
            throw fail(KPCode.schemaMissing, "manifest.package_version is not SemVer")
        }
        for key in ["title", "summary", "language", "created_at"] {
            guard let value = manifest[key]?.stringValue, !value.isEmpty else {
                throw fail(KPCode.schemaMissing, "manifest.\(key) missing")
            }
        }
        guard let createdAt = manifest["created_at"]?.stringValue, isValidDateTime(createdAt) else {
            throw fail(KPCode.schemaMissing, "manifest.created_at is not RFC3339 UTC")
        }
        if let publisherValue = manifest["publisher"] {
            try rejectUnknown(publisherValue, publisherFields, "publisher")
        }

        let nodes = try checkNodes(try parseNDJSON(boot.archive.files["knowledge/nodes.ndjson"]!, "knowledge/nodes.ndjson"))
        var nodeIds = Set<String>()
        for node in nodes {
            if !nodeIds.insert(node.nodeId).inserted {
                throw fail(KPCode.schemaDuplicate, "duplicate node_id \(node.nodeId)")
            }
        }
        let nodeById = Dictionary(uniqueKeysWithValues: nodes.map { ($0.nodeId, $0) })
        for node in nodes {
            if let parent = node.parentTopic {
                guard let topic = nodeById[parent] else {
                    throw fail(KPCode.schemaDanglingRef, "parent_topic \(parent) is not a package node")
                }
                if topic.nodeType != "topic" {
                    throw fail(KPCode.schemaDanglingRef, "parent_topic \(parent) is not a topic node")
                }
            }
        }

        let sources = try checkSources(try parseNDJSON(boot.archive.files["provenance/sources.ndjson"]!, "provenance/sources.ndjson"))
        var sourceIds = Set<String>()
        for source in sources {
            if !sourceIds.insert(source.sourceId).inserted {
                throw fail(KPCode.schemaDuplicate, "duplicate source_id \(source.sourceId)")
            }
        }

        let evidence = try checkEvidence(try parseNDJSON(boot.archive.files["provenance/evidence.ndjson"]!, "provenance/evidence.ndjson"),
                                         sourceIds: sourceIds,
                                         archiveFiles: Set(boot.archive.files.keys))
        var evidenceIds = Set<String>()
        for item in evidence {
            if !evidenceIds.insert(item.evidenceId).inserted {
                throw fail(KPCode.schemaDuplicate, "duplicate evidence_id \(item.evidenceId)")
            }
        }

        for node in nodes {
            for ref in node.provenanceRefs where !sourceIds.contains(ref) {
                throw fail(KPCode.schemaDanglingRef, "node \(node.nodeId): provenance_ref \(ref) is not in sources")
            }
            for ref in node.evidenceRefs where !evidenceIds.contains(ref) {
                throw fail(KPCode.schemaDanglingRef, "node \(node.nodeId): evidence_ref \(ref) is not in evidence")
            }
        }

        // retracted nodes must not also be present in this release
        var retracted: [KPRetractedNode] = []
        var retractedIds = Set<String>()
        if let retractedValue = manifest["retracted_nodes"], !retractedValue.isNull {
            for item in try requireArray(retractedValue, KPCode.schemaMissing, "manifest.retracted_nodes") {
                _ = try requireObject(item, KPCode.schemaMissing, "manifest.retracted_nodes[]")
                try rejectUnknown(item, ["node_id", "last_revision", "reason"], "manifest.retracted_nodes[]")
                guard let nodeId = item["node_id"]?.stringValue, isNodeID(nodeId) else {
                    throw fail(KPCode.schemaMissing, "retracted_nodes[].node_id malformed")
                }
                if nodeIds.contains(nodeId) {
                    throw fail(KPCode.schemaMissing, "retracted node \(nodeId) still appears in nodes.ndjson")
                }
                retractedIds.insert(nodeId)
                retracted.append(KPRetractedNode(nodeId: nodeId,
                                                 lastRevision: item["last_revision"]?.intValue,
                                                 reason: item["reason"]?.stringValue))
            }
        }

        let relations = try checkRelations(try parseNDJSON(boot.archive.files["knowledge/relations.ndjson"]!, "knowledge/relations.ndjson"),
                                           endpointIds: nodeIds.union(retractedIds))
        let briefs = try checkBriefs(try parseNDJSON(boot.archive.files["knowledge/briefs.ndjson"]!, "knowledge/briefs.ndjson"),
                                     nodeIds: nodeIds)

        let policy: KPPolicy
        do {
            let policyValue = try StrictJSON.parse(boot.archive.files["policy/permissions.json"]!)
            policy = try checkPolicy(policyValue)
        } catch let error as KnowledgePackageError where error.code == KPCode.jsonMalformed {
            throw fail(KPCode.jsonMalformed, "policy/permissions.json: \(error.detail)")
        }

        if let counts = manifest["counts"], !counts.isNull {
            _ = try requireObject(counts, KPCode.schemaMissing, "manifest.counts")
        }

        let manifestModel = try buildManifestModel(manifest,
                                                   specVersion: boot.specVersion,
                                                   packageVersion: packageVersion,
                                                   createdAt: createdAt,
                                                   retracted: retracted)

        return VerifiedDocument(manifest: manifestModel,
                                nodes: nodes,
                                relations: relations,
                                sources: sources,
                                evidence: evidence,
                                briefs: briefs,
                                policy: policy,
                                packageDigestHex: boot.digestHex,
                                packageId: "kp:" + boot.digestHex,
                                keyId: boot.keyId,
                                publicKey: boot.publicKey,
                                attachmentPaths: boot.archive.attachmentPaths)
    }

    private static func buildManifestModel(_ manifest: JSONValue,
                                           specVersion: String,
                                           packageVersion: String,
                                           createdAt: String,
                                           retracted: [KPRetractedNode]) throws -> KPManifest {
        let publisherValue = manifest["publisher"]
        let publisher = KPPublisher(keyId: publisherValue?["key_id"]?.stringValue ?? "",
                                    publicKey: publisherValue?["public_key"]?.stringValue ?? "",
                                    displayName: publisherValue?["display_name"]?.stringValue,
                                    contact: publisherValue?["contact"]?.stringValue)
        let lineage = manifest["lineage"]
        let supersedes = (lineage?["supersedes_packages"]?.arrayValue ?? []).compactMap { $0.stringValue }
        let derived = (lineage?["derived_from_packages"]?.arrayValue ?? []).compactMap { $0.stringValue }
        return KPManifest(specVersion: specVersion,
                          packageName: manifest["package_name"]?.stringValue ?? "",
                          packageVersion: packageVersion,
                          packageLineageId: manifest["package_lineage_id"]?.stringValue ?? "",
                          title: manifest["title"]?.stringValue ?? "",
                          summary: manifest["summary"]?.stringValue ?? "",
                          language: manifest["language"]?.stringValue ?? "",
                          createdAt: createdAt,
                          publisher: publisher,
                          supersedesPackages: supersedes,
                          derivedFromPackages: derived,
                          withheld: manifest["withheld"]?.boolValue ?? false,
                          retractedNodes: retracted,
                          raw: manifest)
    }

    // MARK: - Field helpers

    static func fail(_ code: String, _ detail: String) -> KnowledgePackageError {
        KnowledgePackageError(code, detail)
    }

    static func rejectUnknown(_ obj: JSONValue, _ allowed: Set<String>, _ where_: String) throws {
        guard let members = obj.objectValue else { return }
        for key in members.keys {
            if allowed.contains(key) { continue }
            if key.hasPrefix("x_") { continue }
            throw fail(KPCode.schemaUnknownField, "\(where_): unknown field \(key)")
        }
    }

    static func requireString(_ value: JSONValue?, _ code: String, _ what: String) throws -> String {
        guard let value, let text = value.stringValue else {
            throw fail(code, "\(what) must be a string")
        }
        return text
    }

    static func requireBool(_ value: JSONValue?, _ code: String, _ what: String) throws -> Bool {
        guard let value, let flag = value.boolValue else {
            throw fail(code, "\(what) must be a boolean")
        }
        return flag
    }

    static func requireInt(_ value: JSONValue?, _ code: String, _ what: String) throws -> Int64 {
        guard let value, let number = value.intValue else {
            throw fail(code, "\(what) must be an integer")
        }
        return number
    }

    static func requireObject(_ value: JSONValue?, _ code: String, _ what: String) throws -> [String: JSONValue] {
        guard let value, let object = value.objectValue else {
            throw fail(code, "\(what) must be an object")
        }
        return object
    }

    static func requireArray(_ value: JSONValue?, _ code: String, _ what: String) throws -> [JSONValue] {
        guard let value, let array = value.arrayValue else {
            throw fail(code, "\(what) must be an array")
        }
        return array
    }

    static func requireEnum(_ value: JSONValue?, _ allowed: Set<String>, _ what: String) throws -> String {
        guard let value, let text = value.stringValue else {
            throw fail(KPCode.schemaMissing, "\(what) must be a string")
        }
        if !allowed.contains(text) {
            throw fail(KPCode.schemaEnum, "\(what) \(text) is not in the vocabulary")
        }
        return text
    }

    // MARK: - ID shapes

    static func allLowerDigits(_ text: String) -> Bool {
        for byte in text.utf8 {
            let ok = (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39)
            if !ok { return false }
        }
        return true
    }

    static func allLowerHex(_ text: String) -> Bool {
        for byte in text.utf8 {
            let ok = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
            if !ok { return false }
        }
        return true
    }

    static func isNodeID(_ text: String) -> Bool {
        guard text.hasPrefix("n_") else { return false }
        let body = String(text.dropFirst(2))
        return body.utf8.count >= 8 && body.utf8.count <= 32 && allLowerDigits(body)
    }

    static func isRelationID(_ text: String) -> Bool {
        guard text.hasPrefix("r_") else { return false }
        let body = String(text.dropFirst(2))
        return body.utf8.count == 64 && allLowerHex(body)
    }

    static func isSourceID(_ text: String) -> Bool {
        guard text.hasPrefix("src_") else { return false }
        let body = String(text.dropFirst(4))
        return body.utf8.count == 16 && allLowerDigits(body)
    }

    static func isEvidenceID(_ text: String) -> Bool {
        guard text.hasPrefix("ev_") else { return false }
        let body = String(text.dropFirst(3))
        return body.utf8.count >= 4 && body.utf8.count <= 16 && allLowerDigits(body)
    }

    static func isBriefID(_ text: String) -> Bool {
        guard text.hasPrefix("b_") else { return false }
        let body = String(text.dropFirst(2))
        return body.utf8.count >= 2 && body.utf8.count <= 16 && allLowerDigits(body)
    }

    // MARK: - NDJSON

    static func parseNDJSON(_ data: Data, _ where_: String) throws -> [JSONValue] {
        if data.isEmpty { return [] }
        let bytes = [UInt8](data)
        guard bytes.last == 0x0A else {
            throw fail(KPCode.schemaMissing, "\(where_): last line is not LF-terminated")
        }
        if bytes.contains(0x0D) {
            throw fail(KPCode.schemaMissing, "\(where_): CR is not allowed in NDJSON")
        }
        var rows: [JSONValue] = []
        var start = 0
        var lineNumber = 0
        for i in 0..<bytes.count where bytes[i] == 0x0A {
            let line = Array(bytes[start..<i])
            lineNumber += 1
            if line.isEmpty {
                throw fail(KPCode.schemaMissing, "\(where_): blank line at \(lineNumber)")
            }
            do {
                rows.append(try StrictJSON.parse(Data(line)))
            } catch let error as KnowledgePackageError {
                throw fail(KPCode.schemaMissing, "\(where_):\(lineNumber): \(error.detail)")
            }
            start = i + 1
        }
        return rows
    }

    // MARK: - nodes

    static func checkNodes(_ rows: [JSONValue]) throws -> [KPNode] {
        var out: [KPNode] = []
        for (index, node) in rows.enumerated() {
            let at = "nodes[\(index)]"
            try rejectUnknown(node, nodeFields, at)
            for required in ["node_id", "revision", "node_type", "title", "content", "epistemic_status", "content_sha256"] {
                guard let member = node[required], !member.isNull else {
                    throw fail(KPCode.schemaMissing, "\(at): missing required field \(required)")
                }
            }
            let nodeId = try requireString(node["node_id"], KPCode.schemaMissing, at + ".node_id")
            guard isNodeID(nodeId) else {
                throw fail(KPCode.schemaMissing, "\(at): malformed node_id \(nodeId)")
            }
            let revision = try requireInt(node["revision"], KPCode.schemaMissing, at + ".revision")
            if revision < 1 {
                throw fail(KPCode.schemaMissing, "\(at): revision must be >= 1")
            }
            let nodeType = try requireEnum(node["node_type"], nodeTypes, at + ".node_type")
            let epistemic = try requireEnum(node["epistemic_status"], epistemicStatuses, at + ".epistemic_status")
            let title = try requireString(node["title"], KPCode.schemaMissing, at + ".title")
            let content = try requireString(node["content"], KPCode.schemaMissing, at + ".content")
            if title.utf8.count > 512 {
                throw fail(KPCode.schemaMissing, "\(at): title exceeds 512 bytes")
            }
            if content.isEmpty || content.utf8.count > 65536 {
                throw fail(KPCode.schemaMissing, "\(at): content empty or exceeds 65536 bytes")
            }

            let applicabilityValue = node["applicability"] ?? .null
            if !applicabilityValue.isNull {
                _ = try requireObject(applicabilityValue, KPCode.schemaMissing, at + ".applicability")
                try rejectUnknown(applicabilityValue, ["domain", "conditions", "exclusions"], at + ".applicability")
            }
            for key in ["keywords", "provenance_refs", "evidence_refs"] {
                if let value = node[key], !value.isNull {
                    _ = try requireArray(value, KPCode.schemaMissing, at + "." + key)
                }
            }
            for key in ["conflict", "withheld_basis"] {
                if let value = node[key], !value.isNull {
                    _ = try requireBool(value, KPCode.schemaMissing, at + "." + key)
                }
            }
            if let parent = node["parent_topic"], !parent.isNull {
                _ = try requireString(parent, KPCode.schemaMissing, at + ".parent_topic")
            }
            let contentSHA = try requireString(node["content_sha256"], KPCode.schemaMissing, at + ".content_sha256")
            guard KPDigest.isHex64(contentSHA) else {
                throw fail(KPCode.schemaMissing, "\(at): content_sha256 is not 64 hex")
            }
            let computed = KPDigest.contentSHA256(nodeType: nodeType,
                                                  title: title,
                                                  content: content,
                                                  epistemicStatus: epistemic,
                                                  applicability: applicabilityValue)
            if computed != contentSHA {
                throw fail(KPCode.schemaMissing, "\(at): content_sha256 does not match the node fields")
            }

            var applicability: KPApplicability?
            if let object = applicabilityValue.objectValue {
                applicability = KPApplicability(domain: object["domain"]?.stringValue ?? "",
                                                conditions: (object["conditions"]?.arrayValue ?? []).compactMap { $0.stringValue },
                                                exclusions: (object["exclusions"]?.arrayValue ?? []).compactMap { $0.stringValue })
            }

            out.append(KPNode(nodeId: nodeId,
                              revision: revision,
                              nodeType: nodeType,
                              title: title,
                              content: content,
                              epistemicStatus: epistemic,
                              applicability: applicability,
                              keywords: (node["keywords"]?.arrayValue ?? []).compactMap { $0.stringValue },
                              provenanceRefs: (node["provenance_refs"]?.arrayValue ?? []).compactMap { $0.stringValue },
                              evidenceRefs: (node["evidence_refs"]?.arrayValue ?? []).compactMap { $0.stringValue },
                              parentTopic: node["parent_topic"]?.stringValue,
                              conflict: node["conflict"]?.boolValue ?? false,
                              withheldBasis: node["withheld_basis"]?.boolValue ?? false,
                              createdAt: node["created_at"]?.stringValue,
                              updatedAt: node["updated_at"]?.stringValue,
                              contentSHA256: contentSHA,
                              raw: node))
        }
        return out
    }

    // MARK: - relations

    struct HiddenKey: Hashable {
        let present: String
        let kind: String
        let role: String
    }

    struct InPackageKey: Hashable {
        let from: String
        let to: String
        let kind: String
    }

    static func checkRelations(_ rows: [JSONValue], endpointIds: Set<String>) throws -> [KPRelation] {
        var out: [KPRelation] = []
        var hiddenKeys: [HiddenKey] = []

        for (index, relation) in rows.enumerated() {
            let at = "relations[\(index)]"
            try rejectUnknown(relation, relationFields, at)
            for required in ["relation_id", "kind", "boundary"] {
                guard let member = relation[required], !member.isNull else {
                    throw fail(KPCode.schemaMissing, "\(at): missing required field \(required)")
                }
            }
            let relationId = try requireString(relation["relation_id"], KPCode.schemaMissing, at + ".relation_id")
            guard isRelationID(relationId) else {
                throw fail(KPCode.schemaMissing, "\(at): malformed relation_id")
            }
            let kind = try requireEnum(relation["kind"], relationKinds, at + ".kind")
            let boundary = try requireEnum(relation["boundary"], boundaries, at + ".boundary")

            var from: String?
            if let value = relation["from"], !value.isNull {
                from = try requireString(value, KPCode.schemaMissing, at + ".from")
            }
            var to: String?
            if let value = relation["to"], !value.isNull {
                to = try requireString(value, KPCode.schemaMissing, at + ".to")
            }
            if let value = relation["evidence"], !value.isNull {
                let evidence = try requireString(value, KPCode.schemaMissing, at + ".evidence")
                if evidence.utf8.count > 2000 {
                    throw fail(KPCode.schemaMissing, "\(at): evidence exceeds 2000 bytes")
                }
            }

            let external = relation["external"]
            let unresolved = relation["unresolved"]
            let externalIsNull = external == nil || external!.isNull
            let unresolvedIsNull = unresolved == nil || unresolved!.isNull

            var externalRole: String?
            var targetRef: String?
            var unresolvedRole: String?

            switch boundary {
            case "in_package":
                guard let fromValue = from, let toValue = to else {
                    throw fail(KPCode.relationBoundary, "\(at): in_package needs both endpoints")
                }
                if !externalIsNull || !unresolvedIsNull {
                    throw fail(KPCode.relationBoundary, "\(at): in_package cannot carry external/unresolved")
                }
                if fromValue == toValue {
                    throw fail(KPCode.relationEndpoint, "\(at): self-loop")
                }
                if !endpointIds.contains(fromValue) || !endpointIds.contains(toValue) {
                    throw fail(KPCode.schemaDanglingRef, "\(at): endpoint is not a node of this package")
                }
                if symmetricKinds.contains(kind), Array(toValue.utf8).lexicographicallyPrecedes(Array(fromValue.utf8)) {
                    throw fail(KPCode.relationEndpoint, "\(at): symmetric relation not normalised (from > to)")
                }
            case "external_package":
                if (from == nil) == (to == nil) {
                    throw fail(KPCode.relationBoundary, "\(at): external_package needs exactly one null endpoint")
                }
                if !unresolvedIsNull {
                    throw fail(KPCode.relationBoundary, "\(at): external_package cannot carry unresolved")
                }
                guard let externalObject = external?.objectValue else {
                    throw fail(KPCode.relationBoundary, "\(at): external_package needs external")
                }
                let role = externalObject["role"]?.stringValue
                guard let role, roles.contains(role) else {
                    throw fail(KPCode.relationBoundary, "\(at): external.role invalid")
                }
                let expectedRole = from == nil ? "from" : "to"
                if role != expectedRole {
                    throw fail(KPCode.relationBoundary, "\(at): external.role does not match the null endpoint")
                }
                guard let ref = externalObject["target_ref"]?.stringValue, ref.utf8.count <= 200 else {
                    throw fail(KPCode.relationBoundary, "\(at): external.target_ref missing or too long")
                }
                if !(ref.hasPrefix("kp:") && ref.contains("#")) {
                    throw fail(KPCode.relationBoundary, "\(at): external.target_ref must be kp:<digest>#<node>@<rev>")
                }
                let present = from ?? to
                guard let present, endpointIds.contains(present) else {
                    throw fail(KPCode.schemaDanglingRef, "\(at): present endpoint is not a package node")
                }
                externalRole = role
                targetRef = ref
            default: // undisclosed_private | unverifiable
                if (from == nil) == (to == nil) {
                    throw fail(KPCode.relationBoundary, "\(at): \(boundary) needs exactly one null endpoint")
                }
                if !externalIsNull {
                    throw fail(KPCode.relationBoundary, "\(at): \(boundary) cannot carry external")
                }
                guard let unresolvedObject = unresolved?.objectValue,
                      let role = unresolvedObject["role"]?.stringValue,
                      roles.contains(role) else {
                    throw fail(KPCode.relationBoundary, "\(at): \(boundary) needs unresolved.role")
                }
                let expectedRole = from == nil ? "from" : "to"
                if role != expectedRole {
                    throw fail(KPCode.relationBoundary, "\(at): unresolved.role does not match the null endpoint")
                }
                let present = from ?? to
                guard let present, endpointIds.contains(present) else {
                    throw fail(KPCode.schemaDanglingRef, "\(at): present endpoint is not a package node")
                }
                unresolvedRole = role
                hiddenKeys.append(HiddenKey(present: present, kind: kind, role: role))
            }

            out.append(KPRelation(relationId: relationId,
                                  kind: kind,
                                  from: from,
                                  to: to,
                                  boundary: boundary,
                                  externalRole: externalRole,
                                  targetRef: targetRef,
                                  unresolvedRole: unresolvedRole,
                                  evidence: relation["evidence"]?.stringValue,
                                  raw: relation))
        }

        // Duplicate rules (relation id, in_package triple, hidden dedup key).
        var seenIds = Set<String>()
        var seenInPackage = Set<InPackageKey>()
        var seenHidden = Set<HiddenKey>()
        var hiddenIndex = 0
        for relation in out {
            if !seenIds.insert(relation.relationId).inserted {
                throw fail(KPCode.schemaDuplicate, "duplicate relation_id \(relation.relationId)")
            }
            if relation.boundary == "in_package" {
                let key = InPackageKey(from: relation.from ?? "", to: relation.to ?? "", kind: relation.kind)
                if !seenInPackage.insert(key).inserted {
                    throw fail(KPCode.schemaDuplicate, "duplicate in_package relation \(key)")
                }
            } else if relation.boundary == "undisclosed_private" || relation.boundary == "unverifiable" {
                let key = hiddenKeys[hiddenIndex]
                hiddenIndex += 1
                if !seenHidden.insert(key).inserted {
                    throw fail(KPCode.relationHiddenDuplicate, "duplicate hidden relation \(key.present)/\(key.kind)/\(key.role)")
                }
            }
        }
        return out
    }

    // MARK: - sources

    static func checkSources(_ rows: [JSONValue]) throws -> [KPSource] {
        var out: [KPSource] = []
        for (index, source) in rows.enumerated() {
            let at = "sources[\(index)]"
            try rejectUnknown(source, sourceFields, at)
            for required in ["source_id", "source_kind", "title", "disclosure", "attestation"] {
                guard let member = source[required], !member.isNull else {
                    throw fail(KPCode.schemaMissing, "\(at): missing required field \(required)")
                }
            }
            let sourceId = try requireString(source["source_id"], KPCode.schemaMissing, at + ".source_id")
            guard isSourceID(sourceId) else {
                throw fail(KPCode.schemaMissing, "\(at): malformed source_id \(sourceId)")
            }
            let sourceKind = try requireEnum(source["source_kind"], sourceKinds, at + ".source_kind")
            let disclosure = try requireEnum(source["disclosure"], disclosures, at + ".disclosure")
            let attestation = try requireEnum(source["attestation"], attestations, at + ".attestation")
            let title = try requireString(source["title"], KPCode.schemaMissing, at + ".title")
            if title.utf8.count > 512 {
                throw fail(KPCode.schemaMissing, "\(at): title exceeds 512 bytes")
            }
            for (key, limit) in [("locator", 2048), ("note", 1024)] {
                if let value = source[key], !value.isNull {
                    let text = try requireString(value, KPCode.schemaMissing, at + "." + key)
                    if text.utf8.count > limit {
                        throw fail(KPCode.schemaMissing, "\(at): \(key) exceeds \(limit) bytes")
                    }
                }
            }
            if disclosure == "withheld" {
                for key in ["locator", "sha256", "note"] {
                    if let value = source[key], !value.isNull {
                        throw fail(KPCode.schemaMissing, "\(at): disclosure=withheld requires \(key) to be null")
                    }
                }
            }
            if let observed = source["observed_at"], !observed.isNull {
                guard let text = observed.stringValue, isValidDate(text) else {
                    throw fail(KPCode.schemaMissing, "\(at): observed_at must be YYYY-MM-DD")
                }
            }
            out.append(KPSource(sourceId: sourceId,
                                sourceKind: sourceKind,
                                title: title,
                                disclosure: disclosure,
                                attestation: attestation,
                                raw: source))
        }
        return out
    }

    // MARK: - evidence

    static func checkEvidence(_ rows: [JSONValue], sourceIds: Set<String>, archiveFiles: Set<String>) throws -> [KPEvidence] {
        var out: [KPEvidence] = []
        for (index, item) in rows.enumerated() {
            let at = "evidence[\(index)]"
            try rejectUnknown(item, evidenceFields, at)
            for required in ["evidence_id", "source_id", "kind", "claim", "recorded_at"] {
                guard let member = item[required], !member.isNull else {
                    throw fail(KPCode.schemaMissing, "\(at): missing required field \(required)")
                }
            }
            let evidenceId = try requireString(item["evidence_id"], KPCode.schemaMissing, at + ".evidence_id")
            guard isEvidenceID(evidenceId) else {
                throw fail(KPCode.schemaMissing, "\(at): malformed evidence_id \(evidenceId)")
            }
            let kind = try requireEnum(item["kind"], evidenceKinds, at + ".kind")
            let sourceId = try requireString(item["source_id"], KPCode.schemaMissing, at + ".source_id")
            if !sourceIds.contains(sourceId) {
                throw fail(KPCode.schemaDanglingRef, "\(at): source_id \(sourceId) is not in sources")
            }
            let claim = try requireString(item["claim"], KPCode.schemaMissing, at + ".claim")
            if claim.utf8.count > 1024 {
                throw fail(KPCode.schemaMissing, "\(at): claim exceeds 1024 bytes")
            }
            var quote: String?
            if let value = item["quote"], !value.isNull {
                let text = try requireString(value, KPCode.schemaMissing, at + ".quote")
                if text.utf8.count > 8192 {
                    throw fail(KPCode.schemaMissing, "\(at): quote exceeds 8192 bytes")
                }
                quote = text
            }
            let quoteSHA = item["quote_sha256"]
            if let quote, !quote.isEmpty {
                guard let sha = quoteSHA?.stringValue, KPDigest.isHex64(sha) else {
                    throw fail(KPCode.schemaMissing, "\(at): quote_sha256 is required when quote is set")
                }
                if KPDigest.sha256Hex(quote) != sha {
                    throw fail(KPCode.schemaMissing, "\(at): quote_sha256 does not match quote")
                }
            } else if let quoteSHA, !quoteSHA.isNull {
                throw fail(KPCode.schemaMissing, "\(at): quote_sha256 must be null when quote is null")
            }
            guard let recordedAt = item["recorded_at"]?.stringValue, isValidDate(recordedAt) else {
                throw fail(KPCode.schemaMissing, "\(at): recorded_at must be YYYY-MM-DD")
            }

            var attachmentPath: String?
            var attachmentScan: String?
            if let attachment = item["attachment"], !attachment.isNull {
                let path = try requireString(attachment, KPCode.schemaMissing, at + ".attachment")
                if !archiveFiles.contains(path) {
                    throw fail(KPCode.schemaDanglingRef, "\(at): attachment \(path) is not in the archive")
                }
                guard let scan = item["attachment_scan"]?.stringValue, attachmentScans.contains(scan) else {
                    throw fail(KPCode.schemaMissing, "\(at): attachment_scan must be scanned|unscanned_waived")
                }
                attachmentPath = path
                attachmentScan = scan
            } else if let scan = item["attachment_scan"], !scan.isNull {
                throw fail(KPCode.schemaMissing, "\(at): attachment_scan must be null when attachment is null")
            }

            let reviewsValue = item["reviews"] ?? .array([])
            let reviewValues = try requireArray(reviewsValue, KPCode.schemaMissing, at + ".reviews")
            if reviewValues.count > 16 {
                throw fail(KPCode.schemaMissing, "\(at): too many reviews")
            }
            var reviews: [KPReview] = []
            for review in reviewValues {
                _ = try requireObject(review, KPCode.schemaMissing, at + ".reviews[]")
                try rejectUnknown(review, ["level", "by", "scope", "at"], at + ".reviews[]")
                for key in ["level", "by", "scope", "at"] {
                    guard let member = review[key], !member.isNull else {
                        throw fail(KPCode.schemaMissing, "\(at): review missing \(key)")
                    }
                }
                let level = try requireEnum(review["level"], reviewLevels, at + ".review.level")
                reviews.append(KPReview(level: level,
                                        by: review["by"]?.stringValue ?? "",
                                        scope: review["scope"]?.stringValue ?? "",
                                        at: review["at"]?.stringValue ?? ""))
            }

            out.append(KPEvidence(evidenceId: evidenceId,
                                  sourceId: sourceId,
                                  kind: kind,
                                  claim: claim,
                                  attachment: attachmentPath,
                                  attachmentScan: attachmentScan,
                                  reviews: reviews,
                                  raw: item))
        }
        return out
    }

    // MARK: - briefs

    static func checkBriefs(_ rows: [JSONValue], nodeIds: Set<String>) throws -> [KPBrief] {
        var out: [KPBrief] = []
        for (index, brief) in rows.enumerated() {
            let at = "briefs[\(index)]"
            try rejectUnknown(brief, briefFields, at)
            for required in ["brief_id", "node_refs", "text", "lang"] {
                guard let member = brief[required], !member.isNull else {
                    throw fail(KPCode.schemaMissing, "\(at): missing required field \(required)")
                }
            }
            let briefId = try requireString(brief["brief_id"], KPCode.schemaMissing, at + ".brief_id")
            guard isBriefID(briefId) else {
                throw fail(KPCode.schemaMissing, "\(at): malformed brief_id \(briefId)")
            }
            let refs = try requireArray(brief["node_refs"], KPCode.schemaMissing, at + ".node_refs")
            if refs.count > 8 {
                throw fail(KPCode.schemaMissing, "\(at): node_refs has \(refs.count) entries (max 8)")
            }
            var refStrings: [String] = []
            for ref in refs {
                guard let text = ref.stringValue, nodeIds.contains(text) else {
                    throw fail(KPCode.schemaDanglingRef, "\(at): node_refs entry is not a package node")
                }
                refStrings.append(text)
            }
            let text = try requireString(brief["text"], KPCode.schemaMissing, at + ".text")
            if text.utf8.count > 1024 {
                throw fail(KPCode.schemaMissing, "\(at): text exceeds 1024 bytes")
            }
            let lang = try requireString(brief["lang"], KPCode.schemaMissing, at + ".lang")
            out.append(KPBrief(briefId: briefId, nodeRefs: refStrings, text: text, lang: lang, raw: brief))
        }
        return out
    }

    // MARK: - policy

    static func checkPolicy(_ value: JSONValue) throws -> KPPolicy {
        let where_ = "policy/permissions.json"
        try rejectUnknown(value, policyFields, where_)
        for required in ["policy_version", "permissions", "citation_required", "attribution_text"] {
            guard let member = value[required], !member.isNull else {
                throw fail(KPCode.policyMissing, "\(where_): missing required field \(required)")
            }
        }
        guard value["policy_version"]?.intValue == 1 else {
            throw fail(KPCode.policyMissing, "\(where_): policy_version must be 1")
        }
        guard let permissionsObject = value["permissions"]?.objectValue else {
            throw fail(KPCode.policyMissing, "\(where_): permissions must be an object")
        }
        if Set(permissionsObject.keys) != permissionKeys {
            throw fail(KPCode.policyMissing, "\(where_): permissions must have exactly the 9 keys")
        }
        var permissions: [String: Bool] = [:]
        for (key, member) in permissionsObject {
            guard let flag = member.boolValue else {
                throw fail(KPCode.policyMissing, "\(where_): permissions.\(key) must be boolean")
            }
            permissions[key] = flag
        }
        let citationRequired = try requireBool(value["citation_required"], KPCode.policyMissing, where_ + ".citation_required")
        let attribution = try requireString(value["attribution_text"], KPCode.policyMissing, where_ + ".attribution_text")
        if attribution.utf8.count > 512 {
            throw fail(KPCode.policyMissing, "\(where_): attribution_text exceeds 512 bytes")
        }
        var termsText: String?
        if let terms = value["terms_text"], !terms.isNull {
            let text = try requireString(terms, KPCode.policyMissing, where_ + ".terms_text")
            if text.utf8.count > 32 * 1024 {
                throw fail(KPCode.policyMissing, "\(where_): terms_text exceeds 32 KiB")
            }
            termsText = text
        }
        var expiresAt: String?
        if let expires = value["expires_at"], !expires.isNull {
            guard let text = expires.stringValue, isValidDateTime(text) else {
                throw fail(KPCode.policyMissing, "\(where_): expires_at must be RFC3339 UTC")
            }
            expiresAt = text
        }

        var restrictions: [KPInheritedRestriction] = []
        if let restrictionsValue = value["inherited_restrictions"], !restrictionsValue.isNull {
            for item in try requireArray(restrictionsValue, KPCode.policyMissing, where_ + ".inherited_restrictions") {
                _ = try requireObject(item, KPCode.policyMissing, where_ + ".inherited_restrictions[]")
                try rejectUnknown(item, ["source_ref", "restriction", "value"], where_ + ".inherited_restrictions[]")
                guard let sourceRef = item["source_ref"]?.stringValue, !sourceRef.isEmpty else {
                    throw fail(KPCode.policyMissing, "\(where_): restriction source_ref missing")
                }
                guard let restriction = item["restriction"]?.stringValue, permissionKeys.contains(restriction) else {
                    throw fail(KPCode.policyMissing, "\(where_): restriction invalid")
                }
                guard let restrictionValue = item["value"]?.boolValue, restrictionValue == false else {
                    throw fail(KPCode.policyMissing, "\(where_): restriction value must be false")
                }
                if permissions[restriction] == true {
                    throw fail(KPCode.policyDeriveExpand, "\(where_): \(restriction)=true contradicts an inherited restriction")
                }
                restrictions.append(KPInheritedRestriction(sourceRef: sourceRef, restriction: restriction, value: false))
            }
        }
        if permissions["read"] == false {
            throw fail(KPCode.policyReadFalse, "the publisher did not grant read (permissions.read=false)")
        }

        return KPPolicy(policyVersion: 1,
                        permissions: permissions,
                        citationRequired: citationRequired,
                        attributionText: attribution,
                        termsText: termsText,
                        expiresAt: expiresAt,
                        inheritedRestrictions: restrictions,
                        raw: value)
    }
}
