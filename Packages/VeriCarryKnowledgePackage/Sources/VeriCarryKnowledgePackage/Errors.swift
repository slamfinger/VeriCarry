import Foundation

/// A validation failure carrying one of the `KP-*` codes of
/// KNOWLEDGE_PACKAGE_SPEC §5. Every rejection inside the library is this type:
/// the validator turns it into the `errors` entry of the outcome, callers that
/// parse a package surface it unchanged.
public struct KnowledgePackageError: Error, Equatable, CustomStringConvertible {
    public let code: String
    public let detail: String

    public init(_ code: String, _ detail: String = "") {
        self.code = code
        self.detail = detail
    }

    public var description: String {
        detail.isEmpty ? code : "\(code): \(detail)"
    }
}

/// The `KP-*` vocabulary of KNOWLEDGE_PACKAGE_SPEC §5. Spelling it once keeps
/// the validator and the tests from drifting apart on a string literal.
public enum KPCode {
    // Stage 1 — container (bootstrap)
    public static let structInvalidZIP = "KP-STRUCT-001"
    public static let structPath = "KP-STRUCT-002"
    public static let structLimit = "KP-STRUCT-003"
    public static let structWhitelist = "KP-STRUCT-004"
    public static let structAttachmentSHA = "KP-STRUCT-005"
    public static let structHeader = "KP-STRUCT-006"

    // Stage 2 — integrity, signature, lineage identity
    public static let integrityMismatch = "KP-INTEGRITY-001"
    public static let integritySignedDigest = "KP-INTEGRITY-002"
    public static let sigMissingOrUnsupported = "KP-SIG-001"
    public static let sigVerifyFailed = "KP-SIG-002"
    public static let sigKeyId = "KP-SIG-003"
    public static let sigUntrustedKey = "KP-SIG-004"
    public static let sigRevokedKey = "KP-SIG-005"
    public static let sigNoRotationChain = "KP-SIG-006"

    // Stage 3 — business schema
    public static let schemaMissing = "KP-SCHEMA-001"
    public static let schemaEnum = "KP-SCHEMA-002"
    public static let schemaDanglingRef = "KP-SCHEMA-003"
    public static let schemaDuplicate = "KP-SCHEMA-004"
    public static let schemaSpecMajor = "KP-SCHEMA-005"
    public static let schemaUnknownField = "KP-SCHEMA-006"
    public static let schemaMinorNewer = "KP-SCHEMA-007"
    public static let schemaLineageDerivation = "KP-SCHEMA-008"

    public static let jsonMalformed = "KP-JSON-001"
    public static let lineageConflict = "KP-LINEAGE-001"
    public static let relationBoundary = "KP-REL-003"
    public static let relationHiddenDuplicate = "KP-REL-004"
    public static let relationEndpoint = "KP-REL-005"

    public static let policyMissing = "KP-POLICY-001"
    public static let policyDeriveExpand = "KP-POLICY-002"
    public static let policyDeriveExpandAlias = "KP-DERIVE-EXPAND"
    public static let policyReadFalse = "KP-POLICY-003"
    public static let securityPattern = "KP-SEC-005"

    /// The spelling some documents use for `KP-POLICY-002`; both name the same
    /// condition (a declared permission wider than an inherited restriction).
    public static let policyDeriveExpandCodes: Set<String> = [policyDeriveExpand, policyDeriveExpandAlias]
}
