import Foundation

/// Typed views of the records in a validated `.vkpkg`.
///
/// Each type carries the fields the package contract names, plus the parsed
/// `raw` JSON value so an `x_` extension survives a read/write round trip
/// (the spec requires readers to preserve extensions unchanged).

public struct KPRetractedNode: Equatable {
    public let nodeId: String
    public let lastRevision: Int64?
    public let reason: String?

    public init(nodeId: String, lastRevision: Int64?, reason: String?) {
        self.nodeId = nodeId
        self.lastRevision = lastRevision
        self.reason = reason
    }
}

public struct KPPublisher: Equatable {
    public let keyId: String
    public let publicKey: String        // base64 of the 32-byte Ed25519 key
    public let displayName: String?
    public let contact: String?
}

public struct KPManifest: Equatable {
    public let specVersion: String
    public let packageName: String
    public let packageVersion: String
    public let packageLineageId: String
    public let title: String
    public let summary: String
    public let language: String
    public let createdAt: String
    public let publisher: KPPublisher
    public let supersedesPackages: [String]
    public let derivedFromPackages: [String]
    public let withheld: Bool
    public let retractedNodes: [KPRetractedNode]
    public let raw: JSONValue
}

public struct KPApplicability: Equatable {
    public let domain: String
    public let conditions: [String]
    public let exclusions: [String]
}

public struct KPNode: Equatable {
    public let nodeId: String
    public let revision: Int64
    public let nodeType: String
    public let title: String
    public let content: String
    public let epistemicStatus: String
    public let applicability: KPApplicability?
    public let keywords: [String]
    public let provenanceRefs: [String]
    public let evidenceRefs: [String]
    public let parentTopic: String?
    public let conflict: Bool
    public let withheldBasis: Bool
    public let createdAt: String?
    public let updatedAt: String?
    public let contentSHA256: String
    public let raw: JSONValue
}

public struct KPRelation: Equatable {
    public let relationId: String
    public let kind: String
    public let from: String?
    public let to: String?
    public let boundary: String
    public let externalRole: String?
    public let targetRef: String?
    public let unresolvedRole: String?
    public let evidence: String?
    public let raw: JSONValue
}

public struct KPSource: Equatable {
    public let sourceId: String
    public let sourceKind: String
    public let title: String
    public let disclosure: String
    public let attestation: String
    public let raw: JSONValue
}

public struct KPReview: Equatable {
    public let level: String
    public let by: String
    public let scope: String
    public let at: String
}

public struct KPEvidence: Equatable {
    public let evidenceId: String
    public let sourceId: String
    public let kind: String
    public let claim: String
    public let attachment: String?
    public let attachmentScan: String?
    public let reviews: [KPReview]
    public let raw: JSONValue
}

public struct KPBrief: Equatable {
    public let briefId: String
    public let nodeRefs: [String]
    public let text: String
    public let lang: String
    public let raw: JSONValue
}

public struct KPInheritedRestriction: Equatable {
    public let sourceRef: String
    public let restriction: String
    public let value: Bool
}

public struct KPPolicy: Equatable {
    public let policyVersion: Int64
    public let permissions: [String: Bool]
    public let citationRequired: Bool
    public let attributionText: String
    public let termsText: String?
    public let expiresAt: String?
    public let inheritedRestrictions: [KPInheritedRestriction]
    public let raw: JSONValue
}

/// A package that passed all three validation stages.
public struct VerifiedDocument: Equatable {
    public let manifest: KPManifest
    public let nodes: [KPNode]
    public let relations: [KPRelation]
    public let sources: [KPSource]
    public let evidence: [KPEvidence]
    public let briefs: [KPBrief]
    public let policy: KPPolicy
    public let packageDigestHex: String
    public let packageId: String
    public let keyId: String
    public let publicKey: Data
    public let attachmentPaths: [String]

    public var nodeIds: [String] { nodes.map(\.nodeId) }
    public var relationIds: [String] { relations.map(\.relationId) }

    /// `counts` as the manifest must state them; a reader derives the same
    /// numbers from what it actually read.
    public var counts: [String: Int] {
        [
            "nodes": nodes.count,
            "relations": relations.count,
            "sources": sources.count,
            "evidence": evidence.count,
            "attachments": attachmentPaths.count
        ]
    }

    /// Distinct `attachment_scan` values carried by the evidence records that
    /// point at an attachment: one value when uniform, `"mixed"` otherwise,
    /// nil when the package has no attachment-bearing evidence.
    public var attachmentScan: String? {
        let scans = evidence.compactMap(\.attachmentScan)
        guard let first = scans.first else { return nil }
        return scans.allSatisfy { $0 == first } ? first : "mixed"
    }
}

/// The outcome of the three-stage validator. `stage` is the stage that
/// rejected the package (`bootstrap`, `integrity-signature`, `schema`), nil
/// for an accepted package.
public struct VerificationOutcome: Equatable {
    public let accepted: Bool
    public let errors: [String]
    public let stage: String?
    public let detail: String?
    public let document: VerifiedDocument?

    public static let stageBootstrap = "bootstrap"
    public static let stageIntegrity = "integrity-signature"
    public static let stageSchema = "schema"
}
