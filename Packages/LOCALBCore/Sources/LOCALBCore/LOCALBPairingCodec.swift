import Crypto
import Foundation

enum LOCALBPairingFieldCodec {
    struct Field: Equatable {
        let label: String
        let type: UInt8
        let value: [UInt8]
    }

    static func encode(domain: String? = nil, fields: [(String, UInt8, [UInt8])]) throws -> [UInt8] {
        var output: [UInt8] = []
        if let domain {
            output.append(contentsOf: Array(domain.utf8))
            output.append(0x00)
        }
        LOCALBBinary.appendU32(UInt32(fields.count), to: &output)
        for (label, type, value) in fields {
            try LOCALBBinary.appendField(label: label, type: type, value: value, to: &output)
        }
        return output
    }

    static func decode(_ bytes: [UInt8], expected: [(String, UInt8)]) throws -> [Field] {
        var offset = 0
        guard let count = LOCALBBinary.readU32(bytes, &offset), count == UInt32(expected.count) else {
            throw LOCALBStatus.registryCorrupt
        }
        var result: [Field] = []
        result.reserveCapacity(expected.count)
        for (expectedLabel, expectedType) in expected {
            guard let labelLength = LOCALBBinary.readU16(bytes, &offset) else {
                throw LOCALBStatus.registryCorrupt
            }
            let labelCount = Int(labelLength)
            guard labelCount > 0, offset <= bytes.count, bytes.count - offset >= labelCount,
                  let label = String(bytes: bytes[offset..<(offset + labelCount)], encoding: .utf8) else {
                throw LOCALBStatus.registryCorrupt
            }
            offset += labelCount
            guard label == expectedLabel, offset < bytes.count, bytes[offset] == expectedType else {
                throw LOCALBStatus.registryCorrupt
            }
            offset += 1
            guard let valueLength = LOCALBBinary.readU64(bytes, &offset),
                  valueLength <= UInt64(Int.max),
                  offset <= bytes.count, bytes.count - offset >= Int(valueLength) else {
                throw LOCALBStatus.registryCorrupt
            }
            let count = Int(valueLength)
            result.append(Field(label: label, type: expectedType,
                                value: Array(bytes[offset..<(offset + count)])))
            offset += count
        }
        guard offset == bytes.count else { throw LOCALBStatus.registryCorrupt }
        return result
    }

    static func string(_ value: String) -> (String, UInt8, [UInt8]) {
        (value, 0x02, Array(value.utf8))
    }

    static func string(_ label: String, value: String) -> (String, UInt8, [UInt8]) {
        (label, 0x02, Array(value.utf8))
    }

    static func bytes(_ value: [UInt8], label: String) -> (String, UInt8, [UInt8]) {
        (label, 0x04, value)
    }

    static func uint32(_ value: UInt32, label: String) -> (String, UInt8, [UInt8]) {
        var bytes: [UInt8] = []
        LOCALBBinary.appendU32(value, to: &bytes)
        return (label, 0x04, bytes)
    }

    static func uint64(_ value: UInt64, label: String) -> (String, UInt8, [UInt8]) {
        var bytes: [UInt8] = []
        LOCALBBinary.appendU64(value, to: &bytes)
        return (label, 0x04, bytes)
    }

    static func parseString(_ field: Field) throws -> String {
        guard field.type == 0x02,
              let value = String(bytes: field.value, encoding: .utf8) else {
            throw LOCALBStatus.registryCorrupt
        }
        return value
    }

    static func parseUInt32(_ field: Field) throws -> UInt32 {
        guard field.type == 0x04, field.value.count == 4 else { throw LOCALBStatus.registryCorrupt }
        var offset = 0
        guard let value = LOCALBBinary.readU32(field.value, &offset) else { throw LOCALBStatus.registryCorrupt }
        return value
    }

    static func parseUInt64(_ field: Field) throws -> UInt64 {
        guard field.type == 0x04, field.value.count == 8 else { throw LOCALBStatus.registryCorrupt }
        var offset = 0
        guard let value = LOCALBBinary.readU64(field.value, &offset) else { throw LOCALBStatus.registryCorrupt }
        return value
    }
}

struct LOCALBPairingStateView {
    let lineageID: String
    let signingKeys: [LOCALBRegistryKeyEntry]
    let credentials: [String: LOCALBPairingCredentialEntry]
    let clients: [String: LOCALBClientRegistryEntry]
}

struct LOCALBPairingCommitPayload {
    let credentialID: String
    let credentialDigest: [UInt8]
    let clientPublicKeyRaw: [UInt8]
    let clientKeyID: String
    let permissions: Set<LOCALBPermission>
    let registeredAtMilliseconds: UInt64
    let proofSignatureRaw: [UInt8]
    let tlsSPKIHash: String
    let srsKeyID: String
    let protocolVersion: String
    let operatorAuthorizationReference: String
}

enum LOCALBPairingEventCodec {
    private static let credentialIssuedSchema: [(String, UInt8)] = [
        ("credential_id", 0x02), ("credential_digest", 0x04),
        ("issued_at_ms", 0x04), ("expires_at_ms", 0x04),
        ("host_instance_id", 0x02), ("tls_spki_sha256", 0x02),
        ("srs_key_id", 0x02), ("issuer_generation", 0x04),
        ("protocol_version", 0x02), ("session_nonce", 0x04),
        ("scope_label", 0x02), ("confirmation_mode", 0x02),
        ("expected_client_key_fingerprint", 0x02)
    ]

    private static let pairingCommitSchema: [(String, UInt8)] = [
        ("credential_id", 0x02), ("credential_digest", 0x04),
        ("client_public_key_raw", 0x04), ("client_key_id", 0x02),
        ("permissions", 0x04), ("registered_at_ms", 0x04),
        ("proof_signature_raw", 0x04), ("tls_spki_sha256", 0x02),
        ("srs_key_id", 0x02), ("protocol_version", 0x02),
        ("operator_authorization_reference", 0x02)
    ]

    static func encodeCredentialIssued(_ entry: LOCALBPairingCredentialEntry) throws -> [UInt8] {
        guard entry.status == .issued else { throw LOCALBStatus.registryCorrupt }
        return try LOCALBPairingFieldCodec.encode(fields: [
            LOCALBPairingFieldCodec.string("credential_id", value: entry.credentialID),
            LOCALBPairingFieldCodec.bytes(entry.digest, label: "credential_digest"),
            LOCALBPairingFieldCodec.uint64(entry.issuedAtMilliseconds, label: "issued_at_ms"),
            LOCALBPairingFieldCodec.uint64(entry.expiresAtMilliseconds, label: "expires_at_ms"),
            LOCALBPairingFieldCodec.string("host_instance_id", value: entry.hostInstanceID),
            LOCALBPairingFieldCodec.string("tls_spki_sha256", value: entry.tlsSPKIHash),
            LOCALBPairingFieldCodec.string("srs_key_id", value: entry.srsKeyID),
            LOCALBPairingFieldCodec.uint32(entry.issuerGeneration, label: "issuer_generation"),
            LOCALBPairingFieldCodec.string("protocol_version", value: entry.protocolVersion),
            LOCALBPairingFieldCodec.bytes(entry.sessionNonce, label: "session_nonce"),
            LOCALBPairingFieldCodec.string("scope_label", value: entry.scopeLabel),
            LOCALBPairingFieldCodec.string("confirmation_mode", value: entry.confirmationMode.rawValue),
            LOCALBPairingFieldCodec.string("expected_client_key_fingerprint",
                                           value: entry.expectedClientKeyFingerprint ?? "")
        ])
    }

    static func decodeCredentialIssued(_ payload: [UInt8]) throws -> LOCALBPairingCredentialEntry {
        let f = try LOCALBPairingFieldCodec.decode(payload, expected: credentialIssuedSchema)
        let id = try LOCALBPairingFieldCodec.parseString(f[0])
        let digest = f[1].value
        let issued = try LOCALBPairingFieldCodec.parseUInt64(f[2])
        let expiry = try LOCALBPairingFieldCodec.parseUInt64(f[3])
        let host = try LOCALBPairingFieldCodec.parseString(f[4])
        let tls = try LOCALBPairingFieldCodec.parseString(f[5])
        let srsKey = try LOCALBPairingFieldCodec.parseString(f[6])
        let generation = try LOCALBPairingFieldCodec.parseUInt32(f[7])
        let protocolVersion = try LOCALBPairingFieldCodec.parseString(f[8])
        let nonce = f[9].value
        let scope = try LOCALBPairingFieldCodec.parseString(f[10])
        let modeText = try LOCALBPairingFieldCodec.parseString(f[11])
        let expected = try LOCALBPairingFieldCodec.parseString(f[12])
        guard let mode = LOCALBPairingConfirmationMode(rawValue: modeText) else {
            throw LOCALBStatus.registryCorrupt
        }
        return LOCALBPairingCredentialEntry(
            credentialID: id, digest: digest, issuedAtMilliseconds: issued,
            expiresAtMilliseconds: expiry, hostInstanceID: host, tlsSPKIHash: tls,
            srsKeyID: srsKey, issuerGeneration: generation, protocolVersion: protocolVersion,
            sessionNonce: nonce, scopeLabel: scope, confirmationMode: mode,
            expectedClientKeyFingerprint: expected.isEmpty ? nil : expected
        )
    }

    static func encodePairingCommit(_ value: LOCALBPairingCommitPayload) throws -> [UInt8] {
        guard value.credentialDigest.count == 32, value.clientPublicKeyRaw.count == 32,
              value.proofSignatureRaw.count == 64 else { throw LOCALBStatus.registryCorrupt }
        return try LOCALBPairingFieldCodec.encode(fields: [
            LOCALBPairingFieldCodec.string("credential_id", value: value.credentialID),
            LOCALBPairingFieldCodec.bytes(value.credentialDigest, label: "credential_digest"),
            LOCALBPairingFieldCodec.bytes(value.clientPublicKeyRaw, label: "client_public_key_raw"),
            LOCALBPairingFieldCodec.string("client_key_id", value: value.clientKeyID),
            LOCALBPairingFieldCodec.bytes(encodePermissions(value.permissions), label: "permissions"),
            LOCALBPairingFieldCodec.uint64(value.registeredAtMilliseconds, label: "registered_at_ms"),
            LOCALBPairingFieldCodec.bytes(value.proofSignatureRaw, label: "proof_signature_raw"),
            LOCALBPairingFieldCodec.string("tls_spki_sha256", value: value.tlsSPKIHash),
            LOCALBPairingFieldCodec.string("srs_key_id", value: value.srsKeyID),
            LOCALBPairingFieldCodec.string("protocol_version", value: value.protocolVersion),
            LOCALBPairingFieldCodec.string("operator_authorization_reference",
                                           value: value.operatorAuthorizationReference)
        ])
    }

    static func decodePairingCommit(_ payload: [UInt8]) throws -> LOCALBPairingCommitPayload {
        let f = try LOCALBPairingFieldCodec.decode(payload, expected: pairingCommitSchema)
        return LOCALBPairingCommitPayload(
            credentialID: try LOCALBPairingFieldCodec.parseString(f[0]),
            credentialDigest: f[1].value,
            clientPublicKeyRaw: f[2].value,
            clientKeyID: try LOCALBPairingFieldCodec.parseString(f[3]),
            permissions: try decodePermissions(f[4].value),
            registeredAtMilliseconds: try LOCALBPairingFieldCodec.parseUInt64(f[5]),
            proofSignatureRaw: f[6].value,
            tlsSPKIHash: try LOCALBPairingFieldCodec.parseString(f[7]),
            srsKeyID: try LOCALBPairingFieldCodec.parseString(f[8]),
            protocolVersion: try LOCALBPairingFieldCodec.parseString(f[9]),
            operatorAuthorizationReference: try LOCALBPairingFieldCodec.parseString(f[10])
        )
    }

    static func encodeCredentialDisposition(credentialID: String, digest: [UInt8],
                                            reason: String) throws -> [UInt8] {
        guard digest.count == 32, !reason.isEmpty, reason.utf8.count <= 512 else {
            throw LOCALBStatus.registryInvalidTransition
        }
        return try LOCALBPairingFieldCodec.encode(fields: [
            LOCALBPairingFieldCodec.string("credential_id", value: credentialID),
            LOCALBPairingFieldCodec.bytes(digest, label: "credential_digest"),
            LOCALBPairingFieldCodec.string("reason", value: reason)
        ])
    }

    static func decodeCredentialDisposition(_ payload: [UInt8]) throws -> (String, [UInt8], String) {
        let f = try LOCALBPairingFieldCodec.decode(payload, expected: [
            ("credential_id", 0x02), ("credential_digest", 0x04), ("reason", 0x02)
        ])
        let id = try LOCALBPairingFieldCodec.parseString(f[0])
        let reason = try LOCALBPairingFieldCodec.parseString(f[2])
        guard !reason.isEmpty, reason.utf8.count <= 512 else { throw LOCALBStatus.registryCorrupt }
        return (id, f[1].value, reason)
    }

    static func encodeClientRevocation(clientKeyID: String, reason: String) throws -> [UInt8] {
        guard LOCALBPairingProofV1.isHex64(clientKeyID), !reason.isEmpty, reason.utf8.count <= 512 else {
            throw LOCALBStatus.registryInvalidTransition
        }
        return try LOCALBPairingFieldCodec.encode(fields: [
            LOCALBPairingFieldCodec.string("client_key_id", value: clientKeyID),
            LOCALBPairingFieldCodec.string("reason", value: reason)
        ])
    }

    static func decodeClientRevocation(_ payload: [UInt8]) throws -> (String, String) {
        let f = try LOCALBPairingFieldCodec.decode(payload, expected: [
            ("client_key_id", 0x02), ("reason", 0x02)
        ])
        let id = try LOCALBPairingFieldCodec.parseString(f[0])
        let reason = try LOCALBPairingFieldCodec.parseString(f[1])
        guard LOCALBPairingProofV1.isHex64(id), !reason.isEmpty, reason.utf8.count <= 512 else {
            throw LOCALBStatus.registryCorrupt
        }
        return (id, reason)
    }

    static func encodePermissionChange(clientKeyID: String, permissions: Set<LOCALBPermission>,
                                       reason: String) throws -> [UInt8] {
        guard LOCALBPairingProofV1.isHex64(clientKeyID), !reason.isEmpty, reason.utf8.count <= 512,
              !permissions.contains(.srsWrite) else {
            throw LOCALBStatus.registryInvalidTransition
        }
        return try LOCALBPairingFieldCodec.encode(fields: [
            LOCALBPairingFieldCodec.string("client_key_id", value: clientKeyID),
            LOCALBPairingFieldCodec.bytes(encodePermissions(permissions), label: "permissions"),
            LOCALBPairingFieldCodec.string("reason", value: reason)
        ])
    }

    static func decodePermissionChange(_ payload: [UInt8]) throws -> (String, Set<LOCALBPermission>, String) {
        let f = try LOCALBPairingFieldCodec.decode(payload, expected: [
            ("client_key_id", 0x02), ("permissions", 0x04), ("reason", 0x02)
        ])
        let id = try LOCALBPairingFieldCodec.parseString(f[0])
        let permissions = try decodePermissions(f[1].value)
        let reason = try LOCALBPairingFieldCodec.parseString(f[2])
        guard LOCALBPairingProofV1.isHex64(id), !permissions.contains(.srsWrite),
              !reason.isEmpty, reason.utf8.count <= 512 else { throw LOCALBStatus.registryCorrupt }
        return (id, permissions, reason)
    }

    private static func encodePermissions(_ permissions: Set<LOCALBPermission>) -> [UInt8] {
        let values = permissions.sorted().map { Array($0.rawValue.utf8) }
        var output: [UInt8] = []
        LOCALBBinary.appendU16(UInt16(values.count), to: &output)
        for value in values {
            LOCALBBinary.appendU16(UInt16(value.count), to: &output)
            output.append(contentsOf: value)
        }
        return output
    }

    private static func decodePermissions(_ bytes: [UInt8]) throws -> Set<LOCALBPermission> {
        var offset = 0
        // The cap derives from the live permission enum: journals written by
        // older builds (fewer cases) keep decoding, while any count beyond the
        // current case space — or any unknown rawValue — fails closed.
        guard let count = LOCALBBinary.readU16(bytes, &offset),
              count <= UInt16(LOCALBPermission.allCases.count) else {
            throw LOCALBStatus.registryCorrupt
        }
        var result = Set<LOCALBPermission>()
        var previous: String?
        for _ in 0..<count {
            guard let length = LOCALBBinary.readU16(bytes, &offset) else { throw LOCALBStatus.registryCorrupt }
            let size = Int(length)
            guard size > 0, offset <= bytes.count, bytes.count - offset >= size,
                  let raw = String(bytes: bytes[offset..<(offset + size)], encoding: .utf8),
                  let permission = LOCALBPermission(rawValue: raw),
                  !result.contains(permission),
                  previous == nil || previous! < raw else {
                throw LOCALBStatus.registryCorrupt
            }
            result.insert(permission)
            previous = raw
            offset += size
        }
        // srsWrite stays out of the *change* path (encode/decodePermissionChange
        // keep their own guards); the journal-level rejection here is lifted so
        // a pairing-time grant of the full case space round-trips. The registry
        // store independently pins pairing commits to the default set.
        guard offset == bytes.count else {
            throw LOCALBStatus.registryCorrupt
        }
        return result
    }
}

/// Immutable request representation used by both signature verification and dispatch.
/// The adapter MUST construct this from the exact parsed request and must dispatch
/// the returned LOCALBAuthorizedRequest.request, never a separately reparsed body.
public struct LOCALBHTTPRequestV1: Equatable, Sendable {
    /// Hard cap for protected request bodies. The HTTP adapter must enforce
    /// the same cap before buffering body bytes, not only after parsing.
    public static let maximumBodyBytes = 64 * 1_048_576

    public let method: String
    public let authority: String
    /// Exact canonical origin-form target authenticated by V2, including any query.
    public let requestTarget: String
    /// Route key derived exactly once from requestTarget after validation.
    /// Dispatch must use authorized.request.routePath, never a pre-auth parser path.
    public let routePath: String
    /// Query without '?'; nil means no query delimiter, while "" means an empty query.
    /// Query-dependent behavior must consume authorized.request.query.
    public let query: String?
    public let contentType: String
    public let contentEncoding: String
    public let bodyRaw: [UInt8]
    public let bodySHA256Hex: String
    public let bodyLength: UInt64

    public init(
        method: String,
        authority: String,
        requestTarget: String,
        contentType: String? = nil,
        contentEncoding: String = "identity",
        bodyRaw: [UInt8]
    ) throws {
        let selectedContentType = contentType ?? ""
        guard Self.isCanonicalMethod(method),
              Self.isCanonicalAuthority(authority),
              Self.isCanonicalTarget(requestTarget),
              Self.isCanonicalHeaderValue(selectedContentType, maximumBytes: 512),
              contentEncoding == "identity",
              bodyRaw.count <= Self.maximumBodyBytes else {
            throw LOCALBStatus.invalidProtectedRequest
        }
        let targetParts = Self.splitCanonicalTarget(requestTarget)
        self.method = method
        self.authority = authority
        self.requestTarget = requestTarget
        self.routePath = targetParts.path
        self.query = targetParts.query
        self.contentType = selectedContentType
        self.contentEncoding = contentEncoding
        self.bodyRaw = bodyRaw
        self.bodySHA256Hex = LOCALBBinary.hexLower(LOCALBBinary.sha256(bodyRaw))
        self.bodyLength = UInt64(bodyRaw.count)
    }

    private static func isCanonicalMethod(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 16 else { return false }
        return bytes.allSatisfy {
            ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D
        }
    }

    /// Authority is lower-case ASCII as consumed by routing; aliases must be
    /// normalized by the HTTP adapter before constructing this value.
    private static func isCanonicalAuthority(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 255,
              value == value.lowercased(),
              bytes.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else {
            return false
        }

        let host: String
        let port: String?
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]"), close > value.startIndex else {
                return false
            }
            host = String(value[value.index(after: value.startIndex)..<close])
            let suffix = String(value[value.index(after: close)...])
            if suffix.isEmpty {
                port = nil
            } else {
                guard suffix.first == ":" else { return false }
                port = String(suffix.dropFirst())
            }
            guard isCanonicalIPv6Literal(host) else { return false }
        } else {
            let pieces = value.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count <= 2, !pieces[0].isEmpty else { return false }
            host = String(pieces[0])
            port = pieces.count == 2 ? String(pieces[1]) : nil
            guard isCanonicalDNSOrIPv4Host(host) else { return false }
        }

        if let port {
            guard isCanonicalPort(port) else { return false }
        }
        return true
    }

    private static func isCanonicalPort(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 5,
              bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              !(bytes.count > 1 && bytes[0] == 0x30),
              let parsed = UInt32(value), parsed >= 1, parsed <= 65_535 else {
            return false
        }
        return true
    }

    private static func isCanonicalDNSOrIPv4Host(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 253,
              bytes.first != 0x2E, bytes.last != 0x2E else {
            return false
        }
        let numericLike = bytes.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2E
        }
        if numericLike {
            let octets = value.split(separator: ".", omittingEmptySubsequences: false)
            guard octets.count == 4 else { return false }
            for octet in octets {
                let octetBytes = Array(octet.utf8)
                guard !octetBytes.isEmpty, octetBytes.count <= 3,
                      octetBytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      !(octetBytes.count > 1 && octetBytes[0] == 0x30),
                      let number = UInt16(String(octet)), number <= 255 else {
                    return false
                }
            }
            return true
        }

        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        for label in labels {
            let labelBytes = Array(label.utf8)
            guard !labelBytes.isEmpty, labelBytes.count <= 63,
                  isASCIIAlphaNumeric(labelBytes[0]),
                  isASCIIAlphaNumeric(labelBytes[labelBytes.count - 1]),
                  labelBytes.allSatisfy({ isASCIIAlphaNumeric($0) || $0 == 0x2D }) else {
                return false
            }
        }
        return true
    }

    private static func isCanonicalIPv6Literal(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.contains(0x3A), !value.contains(":::"),
              bytes.allSatisfy({
                  ($0 >= 0x30 && $0 <= 0x39) ||
                  ($0 >= 0x61 && $0 <= 0x66) || $0 == 0x3A
              }) else {
            return false
        }

        func validGroup(_ group: Substring) -> Bool {
            let groupBytes = Array(group.utf8)
            return !groupBytes.isEmpty && groupBytes.count <= 4 && groupBytes.allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
            }
        }

        if let compression = value.range(of: "::") {
            guard value[compression.upperBound...].range(of: "::") == nil else {
                return false
            }
            let leftText = String(value[..<compression.lowerBound])
            let rightText = String(value[compression.upperBound...])
            let left: [Substring] = leftText.isEmpty ? [] : leftText.split(separator: ":", omittingEmptySubsequences: false)
            let right: [Substring] = rightText.isEmpty ? [] : rightText.split(separator: ":", omittingEmptySubsequences: false)
            let groups = left + right
            return groups.count < 8 && groups.allSatisfy(validGroup)
        }

        let groups = value.split(separator: ":", omittingEmptySubsequences: false)
        return groups.count == 8 && groups.allSatisfy(validGroup)
    }

    private static func isASCIIAlphaNumeric(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) ||
        (byte >= 0x61 && byte <= 0x7A)
    }

    /// Strict origin-form target. This rejects fragments, ambiguous path
    /// separators/dot segments, non-canonical percent escapes, and escaped
    /// path separators. The exact accepted target is signed and must also be
    /// the target used for routing (no post-verification normalization).
    private static func isCanonicalTarget(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 8_192, bytes[0] == 0x2F,
              !(bytes.count > 1 && bytes[1] == 0x2F),
              bytes.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E && $0 != 0x5C && $0 != 0x23 }) else {
            return false
        }
        let queryStart = bytes.firstIndex(of: 0x3F) ?? bytes.count
        let pathBytes = Array(bytes[..<queryStart])
        let path = String(decoding: pathBytes, as: UTF8.self)
        guard !path.contains("//") else { return false }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains(where: { $0 == "." || $0 == ".." }) else { return false }

        var index = 0
        var encodedUTF8Run: [UInt8] = []
        while index < bytes.count {
            guard bytes[index] == 0x25 else {
                if !encodedUTF8Run.isEmpty {
                    guard String(bytes: encodedUTF8Run, encoding: .utf8) != nil else {
                        return false
                    }
                    encodedUTF8Run.removeAll(keepingCapacity: true)
                }
                index += 1
                continue
            }
            guard index + 2 < bytes.count,
                  let high = Self.hexNibble(bytes[index + 1]),
                  let low = Self.hexNibble(bytes[index + 2]) else {
                return false
            }
            let decoded = (high << 4) | low
            guard !Self.isUnreserved(decoded), decoded >= 0x20, decoded != 0x7F,
                  decoded != 0x5C else {
                return false
            }
            if decoded < 0x80 {
                if index < queryStart { return false }
                if !encodedUTF8Run.isEmpty {
                    guard String(bytes: encodedUTF8Run, encoding: .utf8) != nil else {
                        return false
                    }
                    encodedUTF8Run.removeAll(keepingCapacity: true)
                }
            } else {
                encodedUTF8Run.append(decoded)
            }
            index += 3
        }
        if !encodedUTF8Run.isEmpty,
           String(bytes: encodedUTF8Run, encoding: .utf8) == nil {
            return false
        }
        return true
    }

    /// Split only after the full target passes canonical validation. The original
    /// requestTarget remains the signed field; routePath/query are immutable views
    /// derived from that same value, avoiding a second parse of HTTPRequest.path.
    private static func splitCanonicalTarget(_ value: String) -> (path: String, query: String?) {
        let bytes = Array(value.utf8)
        guard let queryStart = bytes.firstIndex(of: 0x3F) else {
            return (value, nil)
        }
        let path = String(decoding: bytes[..<queryStart], as: UTF8.self)
        let query = String(decoding: bytes[(queryStart + 1)...], as: UTF8.self)
        return (path, query)
    }

    private static func isCanonicalHeaderValue(_ value: String, maximumBytes: Int) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count <= maximumBytes else { return false }
        if bytes.isEmpty { return true }
        guard bytes.first != 0x20, bytes.last != 0x20 else { return false }
        return bytes.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
    }

    /// Canonical percent-escape hex digits are uppercase only.
    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        if byte >= 0x30 && byte <= 0x39 { return byte - 0x30 }
        if byte >= 0x41 && byte <= 0x46 { return byte - 0x41 + 10 }
        return nil
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) ||
        (byte >= 0x61 && byte <= 0x7A) ||
        (byte >= 0x30 && byte <= 0x39) ||
        byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
    }
}

public struct LOCALBAuthorizedRequest: Equatable, Sendable {
    public let client: LOCALBClientRegistryEntry
    public let permission: LOCALBPermission
    public let request: LOCALBHTTPRequestV1

    init(client: LOCALBClientRegistryEntry, permission: LOCALBPermission,
                     request: LOCALBHTTPRequestV1) {
        self.client = client
        self.permission = permission
        self.request = request
    }
}
