import Crypto
import Foundation

public enum LOCALBPermission: String, CaseIterable, Hashable, Sendable, Comparable {
    case inference = "P-INFERENCE"
    case informationRead = "P-INFO-READ"
    case srsWrite = "P-SRS-WRITE"
    case adminPairing = "P-ADMIN-PAIRING"
    case adminTrust = "P-ADMIN-TRUST"
    case branchControl = "P-BRANCH-CONTROL"

    public static func < (lhs: LOCALBPermission, rhs: LOCALBPermission) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum LOCALBClientStatus: String, Equatable, Sendable {
    case active = "ACTIVE"
    case revoked = "REVOKED"
}

public enum LOCALBPairingCredentialStatus: String, Equatable, Sendable {
    case issued = "ISSUED"
    case consumed = "CONSUMED"
    case revoked = "REVOKED"
    case expired = "EXPIRED"
}

public enum LOCALBPairingConfirmationMode: String, Equatable, Sendable {
    case interactive = "INTERACTIVE"
    case strictHeadless = "STRICT_HEADLESS"
}

public struct LOCALBPairingCredentialEntry: Equatable, Sendable {
    public let credentialID: String
    public let digest: [UInt8]
    public let issuedAtMilliseconds: UInt64
    public let expiresAtMilliseconds: UInt64
    public let hostInstanceID: String
    public let tlsSPKIHash: String
    public let srsKeyID: String
    public let issuerGeneration: UInt32
    public let protocolVersion: String
    public let sessionNonce: [UInt8]
    public let scopeLabel: String
    public let confirmationMode: LOCALBPairingConfirmationMode
    public let expectedClientKeyFingerprint: String?
    public var status: LOCALBPairingCredentialStatus

    public init(credentialID: String, digest: [UInt8], issuedAtMilliseconds: UInt64,
                expiresAtMilliseconds: UInt64, hostInstanceID: String, tlsSPKIHash: String,
                srsKeyID: String, issuerGeneration: UInt32, protocolVersion: String,
                sessionNonce: [UInt8], scopeLabel: String,
                confirmationMode: LOCALBPairingConfirmationMode,
                expectedClientKeyFingerprint: String?,
                status: LOCALBPairingCredentialStatus = .issued) {
        self.credentialID = credentialID
        self.digest = digest
        self.issuedAtMilliseconds = issuedAtMilliseconds
        self.expiresAtMilliseconds = expiresAtMilliseconds
        self.hostInstanceID = hostInstanceID
        self.tlsSPKIHash = tlsSPKIHash
        self.srsKeyID = srsKeyID
        self.issuerGeneration = issuerGeneration
        self.protocolVersion = protocolVersion
        self.sessionNonce = sessionNonce
        self.scopeLabel = scopeLabel
        self.confirmationMode = confirmationMode
        self.expectedClientKeyFingerprint = expectedClientKeyFingerprint
        self.status = status
    }
}

public struct LOCALBClientRegistryEntry: Equatable, Sendable {
    public let clientKeyID: String
    public let publicKeyRaw: [UInt8]
    public let lineageID: String
    public let permissions: Set<LOCALBPermission>
    public let status: LOCALBClientStatus
    public let registeredAtMilliseconds: UInt64
    public let revokedReason: String?

    public init(clientKeyID: String, publicKeyRaw: [UInt8], lineageID: String,
                permissions: Set<LOCALBPermission>, status: LOCALBClientStatus,
                registeredAtMilliseconds: UInt64, revokedReason: String? = nil) {
        self.clientKeyID = clientKeyID
        self.publicKeyRaw = publicKeyRaw
        self.lineageID = lineageID
        self.permissions = permissions
        self.status = status
        self.registeredAtMilliseconds = registeredAtMilliseconds
        self.revokedReason = revokedReason
    }
}

public struct LOCALBPairingSubmission {
    /// The secret is request-scoped; this value deliberately is not Codable
    /// and must never be logged.
    public let credentialID: String
    public let secretRaw: [UInt8]
    public let clientPublicKeyRaw: [UInt8]
    public let proofSignatureRaw: [UInt8]
    public let actualTLSSPKIHash: String
    public let presentedSRSKeyID: String
    public let protocolVersion: String

    public init(credentialID: String, secretRaw: [UInt8], clientPublicKeyRaw: [UInt8],
                proofSignatureRaw: [UInt8], actualTLSSPKIHash: String,
                presentedSRSKeyID: String, protocolVersion: String = LOCALBConstants.credentialProtocolVersion) {
        self.credentialID = credentialID
        self.secretRaw = secretRaw
        self.clientPublicKeyRaw = clientPublicKeyRaw
        self.proofSignatureRaw = proofSignatureRaw
        self.actualTLSSPKIHash = actualTLSSPKIHash
        self.presentedSRSKeyID = presentedSRSKeyID
        self.protocolVersion = protocolVersion
    }

    /// Decode canonical unpadded Base64URL into the exact 32 raw bytes used by
    /// the credential digest. The display string is never the digest input.
    public static func decodeSecretBase64URL(_ value: String) throws -> [UInt8] {
        guard !value.isEmpty,
              value.utf8.allSatisfy({
                  ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) ||
                  ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D || $0 == 0x5F
              }) else {
            throw LOCALBStatus.invalidCredentialSecret
        }
        var base64 = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - (base64.utf8.count % 4)) % 4)
        guard let decoded = Data(base64Encoded: base64), decoded.count == 32 else {
            throw LOCALBStatus.invalidCredentialSecret
        }
        let canonical = decoded.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        guard canonical == value else { throw LOCALBStatus.invalidCredentialSecret }
        return Array(decoded)
    }
}

public struct LOCALBPairingApprovalRequest {
    public let credentialID: String
    public let scopeLabel: String
    public let clientKeyID: String
    public let clientPublicKeyFingerprint: String
    public let sessionNonceShort: String
    public let confirmationMode: LOCALBPairingConfirmationMode
    public let requiresOperatorConfirmation: Bool

    let clientPublicKeyRaw: [UInt8]
    let proofSignatureRaw: [UInt8]
    let actualTLSSPKIHash: String
    let presentedSRSKeyID: String
    let protocolVersion: String
    let credentialDigest: [UInt8]

    init(credential: LOCALBPairingCredentialEntry, clientPublicKeyRaw: [UInt8],
         proofSignatureRaw: [UInt8], actualTLSSPKIHash: String,
         presentedSRSKeyID: String, protocolVersion: String) throws {
        self.credentialID = credential.credentialID
        self.scopeLabel = credential.scopeLabel
        self.clientKeyID = try LOCALBSigningInputV1.keyID(publicKeyRaw: clientPublicKeyRaw)
        self.clientPublicKeyFingerprint = LOCALBBinary.hexLower(LOCALBBinary.sha256(clientPublicKeyRaw))
        self.sessionNonceShort = LOCALBBinary.hexLower(credential.sessionNonce.prefix(4).map { $0 })
        self.confirmationMode = credential.confirmationMode
        self.requiresOperatorConfirmation = credential.confirmationMode == .interactive
        self.clientPublicKeyRaw = clientPublicKeyRaw
        self.proofSignatureRaw = proofSignatureRaw
        self.actualTLSSPKIHash = actualTLSSPKIHash
        self.presentedSRSKeyID = presentedSRSKeyID
        self.protocolVersion = protocolVersion
        self.credentialDigest = credential.digest
    }
}

public struct LOCALBPairingCredentialSummary: Equatable, Sendable {
    public let credentialID: String
    public let status: LOCALBPairingCredentialStatus
    public let expiresAtMilliseconds: UInt64
    public let scopeLabel: String
    public let confirmationMode: LOCALBPairingConfirmationMode
    public let expectedClientKeyFingerprint: String?
}

public struct LOCALBPairingCredentialListing: Sendable {
    public let registryCheckpoint: LOCALBRegistryCheckpoint
    public let credentials: [LOCALBPairingCredentialSummary]
}

/// One-time host-side display package. The credential secret can be taken only
/// once after the durable ISSUED event has been written.
public final class LOCALBPairingCredentialPresentation {
    public let credentialID: String
    public let expiresAtMilliseconds: UInt64
    public let hostInstanceID: String
    public let tlsSPKIHash: String
    public let srsKeyID: String
    public let protocolVersion: String
    public let sessionNonceHex: String
    public let scopeLabel: String
    public let confirmationMode: LOCALBPairingConfirmationMode
    /// The exact registry head after the durable Issued event.
    public let registryCheckpoint: LOCALBRegistryCheckpoint

    private var secretStorage: String?
    private let lock = NSLock()

    init(entry: LOCALBPairingCredentialEntry, secretBase64URL: String,
         registryCheckpoint: LOCALBRegistryCheckpoint) {
        self.credentialID = entry.credentialID
        self.expiresAtMilliseconds = entry.expiresAtMilliseconds
        self.hostInstanceID = entry.hostInstanceID
        self.tlsSPKIHash = entry.tlsSPKIHash
        self.srsKeyID = entry.srsKeyID
        self.protocolVersion = entry.protocolVersion
        self.sessionNonceHex = LOCALBBinary.hexLower(entry.sessionNonce)
        self.scopeLabel = entry.scopeLabel
        self.confirmationMode = entry.confirmationMode
        self.registryCheckpoint = registryCheckpoint
        self.secretStorage = secretBase64URL
    }

    public func takeSecretBase64URLOnce() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let value = secretStorage else { throw LOCALBStatus.invalidCredentialSecret }
        secretStorage = nil
        return value
    }
}
