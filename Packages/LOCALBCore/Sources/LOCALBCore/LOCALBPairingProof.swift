import Crypto
import Foundation

public enum LOCALBPairingProofV1 {
    public static let domain = "VERICARRY_PERSISTENT_SRS_LOCALB_CLIENT_POP_V1"

    /// Canonical proof-of-possession input; all binding values are length-prefixed.
    public static func signatureInput(credentialID: String, sessionNonce: [UInt8],
                                      hostInstanceID: String, tlsSPKIHash: String,
                                      srsKeyID: String, protocolVersion: String,
                                      clientPublicKeyRaw: [UInt8]) throws -> [UInt8] {
        guard localBIsCanonicalUUID(credentialID),
              localBIsCanonicalUUID(hostInstanceID),
              sessionNonce.count == 16,
              clientPublicKeyRaw.count == 32,
              Self.isHex64(tlsSPKIHash), Self.isHex64(srsKeyID),
              protocolVersion == LOCALBConstants.credentialProtocolVersion else {
            throw LOCALBStatus.invalidConfiguration
        }
        let fields: [(String, UInt8, [UInt8])] = [
            ("credential_id", 0x02, Array(credentialID.utf8)),
            ("session_nonce", 0x04, sessionNonce),
            ("host_instance_id", 0x02, Array(hostInstanceID.utf8)),
            ("tls_spki_sha256", 0x02, Array(tlsSPKIHash.utf8)),
            ("srs_key_id", 0x02, Array(srsKeyID.utf8)),
            ("protocol_version", 0x02, Array(protocolVersion.utf8)),
            ("client_public_key_raw", 0x04, clientPublicKeyRaw)
        ]
        return try LOCALBPairingFieldCodec.encode(
            domain: Self.domain, fields: fields
        )
    }

    public static func sign(credentialID: String, sessionNonce: [UInt8],
                            hostInstanceID: String, tlsSPKIHash: String,
                            srsKeyID: String, protocolVersion: String,
                            with key: Curve25519.Signing.PrivateKey) throws -> [UInt8] {
        let publicKey = Array(key.publicKey.rawRepresentation)
        let input = try signatureInput(
            credentialID: credentialID, sessionNonce: sessionNonce,
            hostInstanceID: hostInstanceID, tlsSPKIHash: tlsSPKIHash,
            srsKeyID: srsKeyID, protocolVersion: protocolVersion,
            clientPublicKeyRaw: publicKey
        )
        return Array(try key.signature(for: Data(input)))
    }

    static func verify(signature: [UInt8], credential: LOCALBPairingCredentialEntry,
                       clientPublicKeyRaw: [UInt8]) -> Bool {
        guard signature.count == 64,
              let publicKey = try? Curve25519.Signing.PublicKey(
                rawRepresentation: Data(clientPublicKeyRaw)),
              let input = try? signatureInput(
                credentialID: credential.credentialID,
                sessionNonce: credential.sessionNonce,
                hostInstanceID: credential.hostInstanceID,
                tlsSPKIHash: credential.tlsSPKIHash,
                srsKeyID: credential.srsKeyID,
                protocolVersion: credential.protocolVersion,
                clientPublicKeyRaw: clientPublicKeyRaw
              ) else { return false }
        return publicKey.isValidSignature(Data(signature), for: Data(input))
    }

    static func isHex64(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == 64 && bytes.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
        }
    }
}

/// V2 replaces the prior challenge-only proof. A signature is valid only for
/// one exact method/authority/target/content-type/body tuple and one fresh
/// challenge. V1 proofs are not accepted by authorizeProtectedRequest.
public enum LOCALBClientRequestProofV2 {
    public static let domain = "VERICARRY_PERSISTENT_SRS_LOCALB_CLIENT_REQUEST_CONTENT_V2"
    public static let canonicalizationVersion = "LOCALB_HTTP_REQUEST_CANONICAL_V1"

    public static func signatureInput(
        clientKeyID: String,
        permission: LOCALBPermission,
        request: LOCALBHTTPRequestV1,
        challenge: [UInt8]
    ) throws -> [UInt8] {
        guard LOCALBPairingProofV1.isHex64(clientKeyID), challenge.count == 32 else {
            throw LOCALBStatus.invalidConfiguration
        }
        return try LOCALBPairingFieldCodec.encode(domain: domain, fields: [
            LOCALBPairingFieldCodec.string("canonicalization_version", value: canonicalizationVersion),
            LOCALBPairingFieldCodec.string("client_key_id", value: clientKeyID),
            LOCALBPairingFieldCodec.string("required_permission", value: permission.rawValue),
            LOCALBPairingFieldCodec.bytes(challenge, label: "server_challenge"),
            LOCALBPairingFieldCodec.string("http_method", value: request.method),
            LOCALBPairingFieldCodec.string("authority", value: request.authority),
            LOCALBPairingFieldCodec.string("request_target", value: request.requestTarget),
            LOCALBPairingFieldCodec.string("content_type", value: request.contentType),
            LOCALBPairingFieldCodec.string("content_encoding", value: request.contentEncoding),
            LOCALBPairingFieldCodec.string("body_sha256", value: request.bodySHA256Hex),
            LOCALBPairingFieldCodec.uint64(request.bodyLength, label: "body_length")
        ])
    }

    public static func sign(
        clientKeyID: String,
        permission: LOCALBPermission,
        request: LOCALBHTTPRequestV1,
        challenge: [UInt8],
        with key: Curve25519.Signing.PrivateKey
    ) throws -> [UInt8] {
        let input = try signatureInput(
            clientKeyID: clientKeyID, permission: permission, request: request, challenge: challenge
        )
        return Array(try key.signature(for: Data(input)))
    }
}

final class LOCALBClientChallengeLedger {
    private struct IssuedChallenge {
        let clientKeyID: String
        let permission: LOCALBPermission
        let expiresAtMilliseconds: UInt64
    }

    private let lock = NSLock()
    private var issued: [String: IssuedChallenge] = [:]
    /// Per-client issuance timestamps inside the rolling rate window.
    private var issuanceLog: [String: [UInt64]] = [:]
    private let lifetimeMilliseconds: UInt64 = 60_000
    private let maximumPending = 8_192
    /// Resource-exhaustion hardening: a single client can neither dominate
    /// the global pending budget nor issue unboundedly, so unauthenticated
    /// TLS peers cannot starve legitimate clients of challenges.
    private let maximumPendingPerClient = 64
    private let issuanceWindowMilliseconds: UInt64 = 10_000
    private let maximumIssuesPerClientPerWindow = 128

    func issue(clientKeyID: String, permission: LOCALBPermission) throws -> [UInt8] {
        guard LOCALBPairingProofV1.isHex64(clientKeyID) else {
            throw LOCALBStatus.invalidConfiguration
        }
        var generator = SystemRandomNumberGenerator()
        let challenge = (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }
        let challengeID = LOCALBBinary.hexLower(LOCALBBinary.sha256(challenge))
        let now = Self.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        issued = issued.filter { $0.value.expiresAtMilliseconds > now }
        guard issued.count < maximumPending else { throw LOCALBStatus.resourceLimit }
        let pendingForClient = issued.values.lazy
            .filter { $0.clientKeyID == clientKeyID }
            .count
        guard pendingForClient < maximumPendingPerClient else {
            throw LOCALBStatus.resourceLimit
        }
        var recent = issuanceLog[clientKeyID]?.filter {
            $0 > now - issuanceWindowMilliseconds
        } ?? []
        guard recent.count < maximumIssuesPerClientPerWindow else {
            throw LOCALBStatus.challengeRateLimited
        }
        recent.append(now)
        issuanceLog[clientKeyID] = recent
        issued[challengeID] = IssuedChallenge(
            clientKeyID: clientKeyID,
            permission: permission,
            expiresAtMilliseconds: now + lifetimeMilliseconds
        )
        return challenge
    }

    func consume(_ challenge: [UInt8], clientKeyID: String, permission: LOCALBPermission) -> Bool {
        guard challenge.count == 32 else { return false }
        let challengeID = LOCALBBinary.hexLower(LOCALBBinary.sha256(challenge))
        let now = Self.nowMilliseconds()
        lock.lock()
        defer { lock.unlock() }
        guard let entry = issued.removeValue(forKey: challengeID),
              entry.expiresAtMilliseconds > now,
              entry.clientKeyID == clientKeyID,
              entry.permission == permission else {
            return false
        }
        return true
    }

    private static func nowMilliseconds() -> UInt64 {
        let value = Date().timeIntervalSince1970 * 1_000
        return value > 0 ? UInt64(value) : 0
    }
}
