import Foundation
import Crypto

/// Domain-separated derivations of KNOWLEDGE_PACKAGE_SPEC §4.
///
/// Every identity in the wire format is a SHA-256 over a domain string and
/// UTF-8 fields; the domain strings and field order are part of the contract
/// and are all in this one file so the writer, the reader and the tests cannot
/// disagree on them.
public enum KPDigest {
    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    public static func sha256Hex(_ data: Data) -> String {
        hexString(sha256(data))
    }

    public static func sha256Hex(_ text: String) -> String {
        sha256Hex(Data(text.utf8))
    }

    public static func hexString<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var out = ""
        out.reserveCapacity(bytes.underestimatedCount * 2)
        for byte in bytes {
            let pair = String(byte, radix: 16)
            out += pair.count == 1 ? "0" + pair : pair
        }
        return out
    }

    public static func base64URLNoPad(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// §4.4: `key_id = "sha256:" + base64url_nopad(sha256(ed25519_pubkey_raw_32B))`.
    public static func keyID(forPublicKey publicKey: Data) -> String {
        "sha256:" + base64URLNoPad(sha256(publicKey))
    }

    /// §3.1: `content_sha256` over the RFC 8785 canonical JSON of the node's
    /// content-bearing fields. `applicability` is the parsed value or `.null`.
    public static func contentSHA256(nodeType: String,
                                     title: String,
                                     content: String,
                                     epistemicStatus: String,
                                     applicability: JSONValue) -> String {
        let body: JSONValue = .object([
            "node_type": .string(nodeType),
            "title": .string(title),
            "content": .string(content),
            "epistemic_status": .string(epistemicStatus),
            "applicability": applicability
        ])
        return sha256Hex(CanonicalJSON.encodeBytes(body))
    }

    /// §3.2: `relation_id = "r_" + sha256 hex over from|to|kind|target_ref|missing_role`
    /// with null written as the empty string.
    public static func relationID(from: String?,
                                  to: String?,
                                  kind: String,
                                  targetRef: String?,
                                  missingRole: String?) -> String {
        let payload = [from ?? "", to ?? "", kind, targetRef ?? "", missingRole ?? ""].joined(separator: "|")
        return "r_" + sha256Hex(payload)
    }

    /// §4.2: `package_digest = sha256(UTF8(RFC8785(checksums.json object)))`.
    public static func packageDigest(checksums: JSONValue) -> String {
        sha256Hex(CanonicalJSON.encodeBytes(checksums))
    }

    /// §2: `"kpl:" + sha256("vkpkg-lineage\n" + lineage_root_key_id + "\n" + package_name)`.
    /// P0 has no key rotation, so `lineage_root_key_id == publisher.key_id`.
    public static func lineageID(rootKeyID: String, packageName: String) -> String {
        "kpl:" + sha256Hex("vkpkg-lineage\n" + rootKeyID + "\n" + packageName)
    }

    /// Publication side (Publication Contract §8): the node id a publisher
    /// sends is a domain-separated digest over the lineage and the local id,
    /// stable within the lineage and unlinkable across lineages.
    public static func publishedNodeID(lineageID: String, localNodeID: String) -> String {
        "n_" + String(sha256Hex("vkpkg-node\n" + lineageID + "\n" + localNodeID).prefix(20))
    }

    /// §4.5: receiver-side local identity of an imported node. Deliberately
    /// excludes the package digest: a new release of the same lineage maps the
    /// same node to the same local id.
    public static func importedNodeID(rootKeyID: String, lineageID: String, nodeID: String) -> String {
        "ext:" + sha256Hex("vkpkg-import\n" + rootKeyID + "\n" + lineageID + "\n" + nodeID)
    }

    /// §4.3: the bytes an Ed25519 signature covers: `"vkpkg/0.1\nsha256:" + digest`.
    public static func signatureMessage(packageDigestHex: String) -> Data {
        Data(("vkpkg/0.1\nsha256:" + packageDigestHex).utf8)
    }

    /// Exact-length hex checks used by the field contract.
    public static func isHex64(_ text: String) -> Bool {
        guard text.utf8.count == 64 else { return false }
        for byte in text.utf8 {
            switch byte {
            case 0x30...0x39, 0x61...0x66: continue
            default: return false
            }
        }
        return true
    }
}
