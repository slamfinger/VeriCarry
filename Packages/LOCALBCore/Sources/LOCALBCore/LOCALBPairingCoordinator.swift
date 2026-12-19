import Crypto
import Foundation

public struct LOCALBPairingCoordinator {
    private let registryStore: LOCALBRegistryStore
    private let requestChallenges: LOCALBClientChallengeLedger

    public init(registryStore: LOCALBRegistryStore) {
        self.registryStore = registryStore
        self.requestChallenges = LOCALBClientChallengeLedger()
    }

    /// Local-management-plane operation only; do not expose this method on the
    /// unauthenticated inference/LAN API.
    public func issueCredential(
        scopeLabel: String,
        tlsSPKIHash: String,
        srsKeyID: String,
        mode: LOCALBPairingConfirmationMode = .interactive,
        expectedClientPublicKeyRaw: [UInt8]? = nil,
        checkpoint: LOCALBRegistryCheckpoint
    ) throws -> LOCALBPairingCredentialPresentation {
        let scopeBytes = Array(scopeLabel.utf8)
        guard !scopeBytes.isEmpty, scopeBytes.count <= 512,
              LOCALBPairingProofV1.isHex64(tlsSPKIHash),
              LOCALBPairingProofV1.isHex64(srsKeyID) else {
            throw LOCALBStatus.invalidConfiguration
        }
        let preIssueCheckpoint = try registryStore.expireDuePairingCredentials(checkpoint: checkpoint)
        let state = try registryStore.loadPairingState(checkpoint: preIssueCheckpoint)
        guard let issuer = state.signingKeys.first(where: { $0.keyID == srsKeyID }),
              issuer.status == .active,
              issuer.lineageID == state.lineageID else {
            throw LOCALBStatus.issuerKeyNotActive
        }

        let expectedFingerprint: String?
        switch mode {
        case .interactive:
            guard expectedClientPublicKeyRaw == nil else { throw LOCALBStatus.invalidConfiguration }
            expectedFingerprint = nil
        case .strictHeadless:
            guard let key = expectedClientPublicKeyRaw, key.count == 32 else {
                throw LOCALBStatus.invalidConfiguration
            }
            expectedFingerprint = LOCALBBinary.hexLower(LOCALBBinary.sha256(key))
        }

        let material = try LOCALBPairingCredentialMaterial.issue()
        let rawSecret = try material.takeSecretRawOnce()
        let now = Self.nowMilliseconds()
        let expiry = now + 5 * 60 * 1_000
        var generator = SystemRandomNumberGenerator()
        let nonce = (0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) }
        let credential = LOCALBPairingCredentialEntry(
            credentialID: material.credentialID,
            digest: material.digest,
            issuedAtMilliseconds: now,
            expiresAtMilliseconds: expiry,
            hostInstanceID: state.lineageID,
            tlsSPKIHash: tlsSPKIHash,
            srsKeyID: srsKeyID,
            issuerGeneration: issuer.generation,
            protocolVersion: LOCALBConstants.credentialProtocolVersion,
            sessionNonce: nonce,
            scopeLabel: scopeLabel,
            confirmationMode: mode,
            expectedClientKeyFingerprint: expectedFingerprint,
            status: .issued
        )
        let issuedCheckpoint = try registryStore.appendPairingIssued(
            credential, checkpoint: preIssueCheckpoint
        )
        let secretBase64URL = Data(rawSecret).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return LOCALBPairingCredentialPresentation(
            entry: credential, secretBase64URL: secretBase64URL,
            registryCheckpoint: issuedCheckpoint
        )
    }

    /// Phase V validates the secret without mutating credential state. Only a
    /// valid secret enters Phase P and authenticates TLS/key binding + PoP.
    public func preparePairing(_ submission: LOCALBPairingSubmission,
                               checkpoint: LOCALBRegistryCheckpoint) throws -> LOCALBPairingApprovalRequest {
        let state = try registryStore.loadPairingState(checkpoint: checkpoint)
        guard let credential = state.credentials[submission.credentialID] else {
            throw LOCALBStatus.pairingCredentialUnknown
        }
        // Phase V runs before credential-state disclosure. A wrong secret is
        // only an attempt failure and never changes or reveals terminal state.
        guard let calculatedDigest = try? LOCALBPairingCredentialMaterial.credentialDigest(
            credentialID: submission.credentialID, secretRaw: submission.secretRaw
        ), LOCALBBinary.constantTimeEqual(calculatedDigest, credential.digest) else {
            throw LOCALBStatus.invalidCredentialSecret
        }
        guard credential.status == .issued else {
            switch credential.status {
            case .consumed: throw LOCALBStatus.pairingCredentialConsumed
            case .revoked: throw LOCALBStatus.pairingCredentialRevoked
            case .expired: throw LOCALBStatus.pairingCredentialExpired
            case .issued: preconditionFailure("unreachable: guard excludes .issued")
            }
        }
        let now = Self.nowMilliseconds()
        guard now < credential.expiresAtMilliseconds else {
            // No journal mutation on this failed attempt. A local-management
            // expiry sweep will persist EXPIRED and return its new checkpoint.
            throw LOCALBStatus.pairingCredentialExpired
        }

        // Phase P: binding and PoP checks occur only after the secret is valid.
        guard submission.clientPublicKeyRaw.count == 32,
              submission.actualTLSSPKIHash == credential.tlsSPKIHash,
              submission.presentedSRSKeyID == credential.srsKeyID,
              submission.protocolVersion == credential.protocolVersion,
              credential.hostInstanceID == state.lineageID else {
            throw LOCALBStatus.pairingBindingMismatch
        }
        guard let issuer = state.signingKeys.first(where: { $0.keyID == credential.srsKeyID }),
              issuer.status == .active,
              issuer.generation == credential.issuerGeneration,
              issuer.lineageID == credential.hostInstanceID else {
            throw LOCALBStatus.issuerKeyNotActive
        }
        let fingerprint = LOCALBBinary.hexLower(LOCALBBinary.sha256(submission.clientPublicKeyRaw))
        if credential.confirmationMode == .strictHeadless,
           fingerprint != credential.expectedClientKeyFingerprint {
            throw LOCALBStatus.pairingBindingMismatch
        }
        guard LOCALBPairingProofV1.verify(
            signature: submission.proofSignatureRaw, credential: credential,
            clientPublicKeyRaw: submission.clientPublicKeyRaw
        ) else {
            throw LOCALBStatus.pairingProofInvalid
        }
        return try LOCALBPairingApprovalRequest(
            credential: credential, clientPublicKeyRaw: submission.clientPublicKeyRaw,
            proofSignatureRaw: submission.proofSignatureRaw,
            actualTLSSPKIHash: submission.actualTLSSPKIHash,
            presentedSRSKeyID: submission.presentedSRSKeyID,
            protocolVersion: submission.protocolVersion
        )
    }

    /// Interactive approval must come from the local management UI. Strict
    /// headless mode is pre-bound at issuance and therefore has no network-time
    /// approval switch. The registry commit itself consumes the credential and
    /// registers the client in exactly one durable event.
    @discardableResult
    public func approveAndRegister(_ pending: LOCALBPairingApprovalRequest,
                                   operatorApproved: Bool = false,
                                   operatorAuthorizationReference: String? = nil,
                                   checkpoint: LOCALBRegistryCheckpoint) throws -> LOCALBRegistryCheckpoint {
        if pending.requiresOperatorConfirmation {
            guard operatorApproved,
                  let reference = operatorAuthorizationReference,
                  !reference.isEmpty, reference.utf8.count <= 512 else {
                throw LOCALBStatus.pairingOperatorApprovalRequired
            }
        } else {
            guard !operatorApproved, operatorAuthorizationReference == nil else {
                throw LOCALBStatus.invalidConfiguration
            }
        }
        return try registryStore.commitPairing(
            pending, operatorAuthorizationReference: operatorAuthorizationReference,
            checkpoint: checkpoint
        )
    }

    /// Issues a random, short-lived, one-time server challenge bound to the
    /// client key identity and the exact permission requested.
    /// Challenge issuance performs the SAME registry validation as
    /// authorization (unknown / revoked / under-privileged clients are
    /// refused BEFORE any challenge-ledger capacity is consumed), then
    /// applies per-client pending and rate limits inside the ledger.
    /// Authorization re-validates at consume time — revocation between
    /// issuance and use is still rejected there.
    public func issueRequestChallenge(clientKeyID: String,
                                      permission: LOCALBPermission,
                                      checkpoint: LOCALBRegistryCheckpoint) throws -> [UInt8] {
        let state = try registryStore.loadPairingState(checkpoint: checkpoint)
        guard let client = state.clients[clientKeyID] else {
            throw LOCALBStatus.clientUnknown
        }
        guard client.status == .active else {
            throw LOCALBStatus.clientRevoked
        }
        guard client.permissions.contains(permission) else {
            throw LOCALBStatus.permissionDenied
        }
        return try requestChallenges.issue(clientKeyID: clientKeyID, permission: permission)
    }

    /// Per-request authentication reloads verified state and consumes a
    /// challenge issued by this coordinator. Reuse, expiry, cross-client or
    /// cross-permission replay is rejected before registry authorization.
    /// Every authorization decision verifies the exact request representation
    /// returned to the caller. The HTTP adapter MUST dispatch using
    /// authorized.request (especially bodyRaw) and must derive the canonical
    /// target/authority from the same request bytes used by its router.
    public func authorizeProtectedRequest(
        clientKeyID: String,
        permission: LOCALBPermission,
        request: LOCALBHTTPRequestV1,
        challenge: [UInt8],
        proofSignatureRaw: [UInt8],
        checkpoint: LOCALBRegistryCheckpoint
    ) throws -> LOCALBAuthorizedRequest {
        guard requestChallenges.consume(challenge, clientKeyID: clientKeyID, permission: permission) else {
            throw LOCALBStatus.clientChallengeInvalid
        }
        let state = try registryStore.loadPairingState(checkpoint: checkpoint)
        guard let client = state.clients[clientKeyID] else { throw LOCALBStatus.clientUnknown }
        guard client.status == .active else { throw LOCALBStatus.clientRevoked }
        guard client.permissions.contains(permission) else { throw LOCALBStatus.permissionDenied }
        let expectedKeyID = try LOCALBSigningInputV1.keyID(publicKeyRaw: client.publicKeyRaw)
        guard expectedKeyID == clientKeyID else { throw LOCALBStatus.registryCorrupt }
        guard proofSignatureRaw.count == 64,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: Data(client.publicKeyRaw)),
              let input = try? LOCALBClientRequestProofV2.signatureInput(
                clientKeyID: clientKeyID, permission: permission, request: request, challenge: challenge
              ),
              publicKey.isValidSignature(Data(proofSignatureRaw), for: Data(input)) else {
            throw LOCALBStatus.clientRequestSignatureInvalid
        }
        return LOCALBAuthorizedRequest(client: client, permission: permission, request: request)
    }
    /// Management UI listing. Expired credentials are persisted as terminal
    /// EXPIRED events; responses exclude both the bearer secret and its digest.
    public func listPairingCredentials(checkpoint: LOCALBRegistryCheckpoint) throws
        -> LOCALBPairingCredentialListing {
        let currentCheckpoint = try registryStore.expireDuePairingCredentials(checkpoint: checkpoint)
        let state = try registryStore.loadPairingState(checkpoint: currentCheckpoint)
        let summaries = state.credentials.values.map {
            LOCALBPairingCredentialSummary(
                credentialID: $0.credentialID,
                status: $0.status,
                expiresAtMilliseconds: $0.expiresAtMilliseconds,
                scopeLabel: $0.scopeLabel,
                confirmationMode: $0.confirmationMode,
                expectedClientKeyFingerprint: $0.expectedClientKeyFingerprint
            )
        }.sorted { $0.credentialID < $1.credentialID }
        return LOCALBPairingCredentialListing(
            registryCheckpoint: currentCheckpoint,
            credentials: summaries
        )
    }

    public func listClients(checkpoint: LOCALBRegistryCheckpoint) throws -> [LOCALBClientRegistryEntry] {
        try registryStore.loadPairingState(checkpoint: checkpoint).clients.values
            .sorted { $0.clientKeyID < $1.clientKeyID }
    }

    /// Local-management-plane only; unauthenticated clients cannot revoke
    /// pairing credentials.
    @discardableResult
    public func revokePairingCredential(credentialID: String, reason: String,
                                        checkpoint: LOCALBRegistryCheckpoint) throws -> LOCALBRegistryCheckpoint {
        try registryStore.appendPairingRevocation(
            credentialID: credentialID, reason: reason, checkpoint: checkpoint
        )
    }

    @discardableResult
    public func revokeClient(clientKeyID: String, reason: String,
                             checkpoint: LOCALBRegistryCheckpoint) throws -> LOCALBRegistryCheckpoint {
        try registryStore.appendClientRevocation(clientKeyID: clientKeyID, reason: reason, checkpoint: checkpoint)
    }

    @discardableResult
    public func setClientPermissions(clientKeyID: String, permissions: Set<LOCALBPermission>,
                                     reason: String,
                                     checkpoint: LOCALBRegistryCheckpoint) throws -> LOCALBRegistryCheckpoint {
        try registryStore.appendClientPermissions(
            clientKeyID: clientKeyID, permissions: permissions, reason: reason, checkpoint: checkpoint
        )
    }

    private static func nowMilliseconds() -> UInt64 {
        let value = Date().timeIntervalSince1970 * 1_000
        return value > 0 ? UInt64(value) : 0
    }
}
