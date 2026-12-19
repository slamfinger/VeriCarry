import Crypto
import Foundation
import XCTest

@testable import LOCALBCore

/// Fixed-byte fixtures for the two LOCALB pairing proofs.
///
/// The expected byte strings were derived independently from the documented wire
/// layout (domain || 0x00 || u32be field count || fields[u16be label length, label,
/// type, u64be value length, value], all lengths big-endian), not recorded from
/// this implementation. A refactor that moves a length prefix, flips a type tag or
/// reorders a field fails here instead of silently changing the bytes a client signs.
final class LOCALBPairingProofFixturesTests: XCTestCase {
    private static let credentialID = "11111111-1111-4111-8111-111111111111"
    private static let hostInstanceID = "22222222-2222-4222-8222-222222222222"
    private static let sessionNonce = Array(UInt8(0)...UInt8(15))
    /// sha256("tls-spki") and sha256("srs-key"), lowercase hex.
    private static let tlsSPKIHash = "2ea8318b7db6a42c642984fcaa2327aa6cf1fe13e6cafe1802fa7a5498205dbb"
    private static let srsKeyID = "071150dfdfa22fed26feb521dc0a7616305c769d92e51a52a36ddee1fa76889e"
    /// RFC 8032 test-vector seed 1; its public key is d75a9801...f707511a.
    private static let seed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
    private static let clientPublicKey = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"

    private func bytes(_ hex: String) -> [UInt8] {
        precondition(hex.count % 2 == 0)
        var out: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    func testPairingProofV1SignatureInputMatchesFixedBytes() throws {
        let input = try LOCALBPairingProofV1.signatureInput(
            credentialID: Self.credentialID,
            sessionNonce: Self.sessionNonce,
            hostInstanceID: Self.hostInstanceID,
            tlsSPKIHash: Self.tlsSPKIHash,
            srsKeyID: Self.srsKeyID,
            protocolVersion: LOCALBConstants.credentialProtocolVersion,
            clientPublicKeyRaw: bytes(Self.clientPublicKey)
        )
        XCTAssertEqual(
            LOCALBBinary.hexLower(input),
            "5645524943415252595f50455253495354454e545f5352535f4c4f43414c425f434c49454e545f504f505f56310000000007000d63726564656e7469616c5f696402000000000000002431313131313131312d313131312d343131312d383131312d313131313131313131313131000d73657373696f6e5f6e6f6e6365040000000000000010000102030405060708090a0b0c0d0e0f0010686f73745f696e7374616e63655f696402000000000000002432323232323232322d323232322d343232322d383232322d323232323232323232323232000f746c735f73706b695f73686132353602000000000000004032656138333138623764623661343263363432393834666361613233323761613663663166653133653663616665313830326661376135343938323035646262000a7372735f6b65795f696402000000000000004030373131353064666466613232666564323666656235323164633061373631363330356337363964393265353161353261333664646565316661373638383965001070726f746f636f6c5f76657273696f6e0200000000000000084c505330312d50310015636c69656e745f7075626c69635f6b65795f726177040000000000000020d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
        )
    }

    func testPairingProofV1SignatureVerifiesAgainstDerivedKey() throws {
        // swift-crypto's Ed25519 signing hedges its nonce (randomized), so the
        // signature bytes are not a cross-implementation fixture; the fixed-byte
        // contract is the signature input above. Here the derived RFC 8032 key
        // signs that input and the implementation's own verifier must accept it.
        let key = try Curve25519.Signing.PrivateKey(
            rawRepresentation: Data(bytes(Self.seed)))
        let publicKey = Array(key.publicKey.rawRepresentation)
        XCTAssertEqual(LOCALBBinary.hexLower(publicKey), Self.clientPublicKey)
        let credential = LOCALBPairingCredentialEntry(
            credentialID: Self.credentialID,
            digest: [UInt8](repeating: 0, count: 32),
            issuedAtMilliseconds: 0,
            expiresAtMilliseconds: 0,
            hostInstanceID: Self.hostInstanceID,
            tlsSPKIHash: Self.tlsSPKIHash,
            srsKeyID: Self.srsKeyID,
            issuerGeneration: 1,
            protocolVersion: LOCALBConstants.credentialProtocolVersion,
            sessionNonce: Self.sessionNonce,
            scopeLabel: "fixture",
            confirmationMode: .interactive,
            expectedClientKeyFingerprint: nil
        )
        let signature = try LOCALBPairingProofV1.sign(
            credentialID: Self.credentialID,
            sessionNonce: Self.sessionNonce,
            hostInstanceID: Self.hostInstanceID,
            tlsSPKIHash: Self.tlsSPKIHash,
            srsKeyID: Self.srsKeyID,
            protocolVersion: LOCALBConstants.credentialProtocolVersion,
            with: key
        )
        XCTAssertEqual(signature.count, 64)
        XCTAssertTrue(LOCALBPairingProofV1.verify(
            signature: signature, credential: credential,
            clientPublicKeyRaw: publicKey))
        var tampered = signature
        tampered[0] ^= 0x01
        XCTAssertFalse(LOCALBPairingProofV1.verify(
            signature: tampered, credential: credential,
            clientPublicKeyRaw: publicKey))
    }

    func testClientRequestProofV2SignatureInputMatchesFixedBytes() throws {
        let request = try LOCALBHTTPRequestV1(
            method: "POST",
            authority: "127.0.0.1:8443",
            requestTarget: "/v1/example?x=1",
            contentType: "application/json",
            contentEncoding: "identity",
            bodyRaw: Array(Data(#"{"a":1}"#.utf8))
        )
        let input = try LOCALBClientRequestProofV2.signatureInput(
            clientKeyID: "8eb943e7040b69a94bf39562088223755bff4c2e7c5fc257f1e08f870fe01d35",
            permission: .informationRead,
            request: request,
            challenge: Array(UInt8(0)...UInt8(31))
        )
        XCTAssertEqual(
            LOCALBBinary.hexLower(input),
            "5645524943415252595f50455253495354454e545f5352535f4c4f43414c425f434c49454e545f524551554553545f434f4e54454e545f5632000000000b001863616e6f6e6963616c697a6174696f6e5f76657273696f6e0200000000000000204c4f43414c425f485454505f524551554553545f43414e4f4e4943414c5f5631000d636c69656e745f6b65795f696402000000000000004038656239343365373034306236396139346266333935363230383832323337353562666634633265376335666332353766316530386638373066653031643335001372657175697265645f7065726d697373696f6e02000000000000000b502d494e464f2d5245414400107365727665725f6368616c6c656e6765040000000000000020000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f000b687474705f6d6574686f64020000000000000004504f53540009617574686f7269747902000000000000000e3132372e302e302e313a38343433000e726571756573745f74617267657402000000000000000f2f76312f6578616d706c653f783d31000c636f6e74656e745f747970650200000000000000106170706c69636174696f6e2f6a736f6e0010636f6e74656e745f656e636f64696e670200000000000000086964656e74697479000b626f64795f73686132353602000000000000004030313561626437663563633537613264643934623735393066303461643830383432373339303565653333656335636562656165363232373661393766383632000b626f64795f6c656e6774680400000000000000080000000000000007"
        )
    }
}
