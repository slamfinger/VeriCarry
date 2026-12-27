import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

// MARK: - Managed continuation entry (C)
//
// C-scope request fields on the Responses object. They are inert unless
// `recompute_policy` is present, and their presence never changes the ordinary
// continuation path:
//
//   "previous_es_state_id": "es-...",          // the managed anchor
//   "recompute_policy": "never" | "allow_safe_recompute",
//   "idempotency_key": "...",                  // optional opaque caller key
//   "consumer_es_state_id": "es-...",          // optional caller-chosen child
//   "root_ids": ["work"]                       // optional declared root set
//
// Absence of `recompute_policy` leaves the pre-C dispatch byte-identical. A
// present-but-unusable field is refused; it never degrades into an ordinary
// generation that silently ignores an explicitly requested policy.

/// Immutable after parsing; the unchecked conformance exists only because
/// `policyRaw: Any?` cannot be proved `Sendable` by the compiler.
struct ManagedContinuationFields: @unchecked Sendable {
    static let maxIdempotencyKeyBytes = 256

    /// Whether the key was present at all. Presence with a non-string value is a
    /// shape error, never a defaulted `never`.
    let policyPresent: Bool
    let policyRaw: Any?
    let idempotencyKey: String?
    let consumerESStateID: String?
    let rootIDs: [String]
    /// First unusable field, if any. Every C-scope field is validated even when
    /// the policy is absent so a typo cannot hide behind an inert request.
    let shapeError: String?

    var hasCScopeFields: Bool {
        idempotencyKey != nil || consumerESStateID != nil || !rootIDs.isEmpty
    }

    /// No C-scope field arrived: the dispatch must take the ordinary path.
    var isInert: Bool {
        !policyPresent && !hasCScopeFields && shapeError == nil
    }

    static func parse(_ json: [String: Any]) -> ManagedContinuationFields {
        var shapeError: String?

        var key: String?
        if let raw = json["idempotency_key"] {
            if let text = raw as? String, !text.isEmpty,
                text.utf8.count <= maxIdempotencyKeyBytes {
                key = text
            } else {
                shapeError = shapeError
                    ?? "idempotency_key (must be a non-empty string of at most \(maxIdempotencyKeyBytes) UTF-8 bytes)"
            }
        }

        var consumer: String?
        if let raw = json["consumer_es_state_id"] {
            if let text = raw as? String,
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                consumer = text
            } else {
                shapeError = shapeError
                    ?? "consumer_es_state_id (must be a non-empty string)"
            }
        }

        var roots: [String] = []
        if let raw = json["root_ids"] {
            if let list = raw as? [Any] {
                for element in list {
                    guard let root = element as? String,
                        !root.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else {
                        shapeError = shapeError
                            ?? "root_ids (must be an array of non-empty strings)"
                        break
                    }
                    roots.append(root)
                }
            } else {
                shapeError = shapeError
                    ?? "root_ids (must be an array of non-empty strings)"
            }
        }

        return ManagedContinuationFields(
            policyPresent: json.keys.contains(RecomputePolicy.requestKey),
            policyRaw: json[RecomputePolicy.requestKey],
            idempotencyKey: key,
            consumerESStateID: consumer,
            rootIDs: roots,
            shapeError: shapeError)
    }
}

/// Everything the runtime needs to run P1 → S → G → P2 for one request. The
/// handler owns the DB + model; the HTTP layer only parses and reports.
public struct ManagedContinuationRequest: Sendable {
    public let requestId: String
    public let agentId: String?
    public let sessionId: String
    public let logicalBranchId: String
    public let anchorESStateID: String
    public let policy: RecomputePolicy
    public let idempotencyKey: String?
    public let consumerESStateID: String?
    public let rootIDs: [String]
    public let messages: [JSONValue]
    public let tools: [JSONValue]?
    public let config: ModelConfig

    public init(
        requestId: String,
        agentId: String?,
        sessionId: String,
        logicalBranchId: String,
        anchorESStateID: String,
        policy: RecomputePolicy,
        idempotencyKey: String?,
        consumerESStateID: String?,
        rootIDs: [String],
        messages: [JSONValue],
        tools: [JSONValue]?,
        config: ModelConfig
    ) {
        self.requestId = requestId
        self.agentId = agentId
        self.sessionId = sessionId
        self.logicalBranchId = logicalBranchId
        self.anchorESStateID = anchorESStateID
        self.policy = policy
        self.idempotencyKey = idempotencyKey
        self.consumerESStateID = consumerESStateID
        self.rootIDs = rootIDs
        self.messages = messages
        self.tools = tools
        self.config = config
    }
}

/// Committed (or replayed) result. `replayable` is the evidence-backed
/// conjunction computed by the snapshot contract; nil means the replay found no
/// final snapshot to attest, never "assume replayable".
public struct ManagedContinuationResult: Sendable, Equatable {
    public let content: String
    public let toolCalls: [ParsedToolCall]
    public let usage: GenerationUsageReport?
    public let executionID: String
    public let childESStateID: String
    public let settlementID: String
    public let declaredSnapshotID: String
    public let finalSnapshotID: String
    public let fingerprint: String
    public let modelCalls: Int
    public let settlementsWritten: Int
    public let replayable: Bool?
    public let recomputed: Bool
    public let reusedExecution: Bool

    public init(
        content: String,
        toolCalls: [ParsedToolCall],
        usage: GenerationUsageReport?,
        executionID: String,
        childESStateID: String,
        settlementID: String,
        declaredSnapshotID: String,
        finalSnapshotID: String,
        fingerprint: String,
        modelCalls: Int,
        settlementsWritten: Int,
        replayable: Bool?,
        recomputed: Bool,
        reusedExecution: Bool
    ) {
        self.content = content
        self.toolCalls = toolCalls
        self.usage = usage
        self.executionID = executionID
        self.childESStateID = childESStateID
        self.settlementID = settlementID
        self.declaredSnapshotID = declaredSnapshotID
        self.finalSnapshotID = finalSnapshotID
        self.fingerprint = fingerprint
        self.modelCalls = modelCalls
        self.settlementsWritten = settlementsWritten
        self.replayable = replayable
        self.recomputed = recomputed
        self.reusedExecution = reusedExecution
    }
}

/// Typed, fail-closed failures of the managed-continuation entry.
public enum ManagedContinuationFailure: Error, Sendable, Equatable {
    /// No managed-continuation authority is wired for this runtime.
    case unavailable
    /// The managed pipeline is not available on the streaming path in v1.
    case unsupportedOnStream
    /// A C-scope request field is unusable. The detail names the field only.
    case invalidRequest(String)
    /// The core refused. The internal cause/evidence stay internal; only the
    /// public allowlist can reach the response body.
    case refused(ManagedRefusal.Refusal)
    /// Infrastructure or unclassified fault (never a business refusal).
    case engine(String)
}

extension ManagedContinuationFailure {
    var terminal: ContinuationTerminal {
        switch self {
        case .unavailable:
            return .admissionAuthorityUnavailable
        case .unsupportedOnStream:
            return ContinuationTerminal(
                status: 422,
                message: "Managed continuation is not supported on the streaming Responses path",
                errorKind: ManagedRefusal.Entry.managedContinuation.rawValue,
                reasonCode: nil)
        case .invalidRequest(let field):
            return ContinuationTerminal(
                status: 422,
                message: "Managed continuation refused: unusable \(field)",
                errorKind: ManagedRefusal.Entry.managedContinuation.rawValue,
                reasonCode: nil)
        case .refused(let refusal):
            let external = ManagedRefusal.external(
                refusal, entry: .managedContinuation)
            // O1: the body may carry only an allowlisted code. The internal cause,
            // stage and evidence never leave the process.
            let code = ManagedRefusal.sanitizedReasonCode(external.reasonCode)
            return ContinuationTerminal(
                status: external.status,
                message: code.map { "Managed continuation refused: \($0)" }
                    ?? "Managed continuation refused",
                errorKind: external.errorKind,
                reasonCode: code)
        case .engine:
            // Same 500 / same stable kind as the admission bucket (clients key
            // on `error_kind`), but the prose must not claim "before generation":
            // the managed pipeline also fails inside G and P2.
            return .managedEngineError
        }
    }
}

extension ContinuationTerminal {
    /// 500 for any unclassified fault in the managed pipeline. Keeps the
    /// admission engine kind so the machine-readable contract does not grow a
    /// term; only the human message names the stage honestly.
    static let managedEngineError = ContinuationTerminal(
        status: 500,
        message: "Managed continuation failed: managed pipeline engine error",
        errorKind: "ADMISSION_ENGINE_ERROR",
        reasonCode: nil
    )
}

/// Pure classification: typed failures keep their terminal; anything else is the
/// entry's existing 500 bucket, never a 422 business refusal.
func managedContTerminal(for error: Error) -> ContinuationTerminal {
    if let failure = error as? ManagedContinuationFailure {
        return failure.terminal
    }
    if let refusal = error as? ManagedRefusal.Refusal {
        return ManagedContinuationFailure.refused(refusal).terminal
    }
    return ManagedContinuationFailure.engine(
        "authoritative managed continuation unavailable").terminal
}

/// Injected managed-continuation authority. It MUST drive the product's single
/// managed pipeline (P1 → S → G → P2) and never a second validation path.
public typealias ManagedContinuationHandler =
    @Sendable (_ request: ManagedContinuationRequest) async throws
        -> ManagedContinuationResult
