import Foundation
import Crypto

/// Ed25519 sign/verify over swift-crypto's Curve25519 implementation.
///
/// Wire note (found while doing the T24 cross-check): RFC 8032 §5.1.6 signs
/// deterministically, and the Python reference signer does. Apple's CryptoKit
/// — which swift-crypto re-exports on Apple platforms — deliberately
/// randomises the nonce so that two calls over the same message produce two
/// different (both valid) signatures. The signature is therefore verified,
/// never compared byte for byte: `signature.json` is outside `checksums.json`
/// and outside the digest, so signing the same digest twice yields the same
/// `package_id` with a different `signature` field.
public enum KPEd25519 {
    public struct KeyPair: Equatable, Sendable {
        public let seed: Data
        public let publicKey: Data

        public init(seed: Data) throws {
            guard seed.count == 32 else {
                throw KnowledgePackageError(KPCode.sigKeyId, "Ed25519 seed must be 32 bytes")
            }
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            self.seed = seed
            self.publicKey = key.publicKey.rawRepresentation
        }

        public var keyID: String { KPDigest.keyID(forPublicKey: publicKey) }

        public var publicKeyBase64: String { publicKey.base64EncodedString() }

        public func sign(_ message: Data) throws -> Data {
            try Curve25519.Signing.PrivateKey(rawRepresentation: seed).signature(for: message)
        }
    }

    public static func verify(signature: Data, message: Data, publicKey: Data) -> Bool {
        guard publicKey.count == 32, signature.count == 64,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            return false
        }
        return key.isValidSignature(signature, for: message)
    }

    /// Strict base64 (no whitespace, padding required), as the wire format uses
    /// for `publisher.public_key` and `signature.signature`.
    public static func strictBase64(_ text: String) -> Data? {
        guard !text.isEmpty else { return nil }
        if text.contains(where: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" }) { return nil }
        return Data(base64Encoded: text)
    }
}
