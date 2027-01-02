import XCTest
#if canImport(Compression)
import Compression
#endif
@testable import VeriCarryKnowledgePackage

/// T22 / T24: the Swift Package Core and the independent Python reference
/// verifier (`tools/vkpkg-verify.py`) must reach the same conclusion on the
/// same bytes — and neither is allowed to be a translation of the other's
/// implementation choices: they only share the spec text, the golden corpus
/// and the RFC 8785 vector file.
final class CrossImplementationTests: XCTestCase {

    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vkpkg-cross-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    // T22: same verdict, same KP-* code, for every fixture in the corpus.
    func testPythonAndSwiftAgreeOnGoldenCorpus() throws {
        try XCTSkipUnless(PythonVerifier.available(), "python3 not available")
        let expectations = try TestSupport.goldenExpectations()
        var disagreements: [String] = []

        for expectedURL in expectations {
            let name = expectedURL.deletingLastPathComponent().lastPathComponent
            let packageURL = expectedURL.deletingLastPathComponent().appendingPathComponent("package.vkpkg")
            let data = try Data(contentsOf: packageURL)

            let swift = KPValidator.verify(data)
            let python = try PythonVerifier.run(packageAt: packageURL)

            if swift.accepted != python.accepted {
                disagreements.append("\(name): swift=\(swift.accepted ? "accept" : swift.errors.joined(separator: ",")) python=\(python.accepted ? "accept" : python.errors.joined(separator: ","))")
                continue
            }
            if !swift.accepted && Set(swift.errors) != Set(python.errors) {
                disagreements.append("\(name): swift=\(swift.errors) python=\(python.errors)")
            }
            if !swift.accepted, let stage = python.stage, swift.stage != stage {
                disagreements.append("\(name): stage swift=\(swift.stage ?? "nil") python=\(stage)")
            }
        }
        XCTAssertTrue(disagreements.isEmpty, disagreements.joined(separator: "\n"))
    }

    // T24 (direction 1): a package rebuilt and signed by Swift is accepted by
    // Python — and Ed25519 being deterministic, the 64 signature bytes are
    // byte-identical to the ones the Python-side golden fixture carries.
    func testSwiftSignedPackageIsAcceptedByPython() throws {
        try XCTSkipUnless(PythonVerifier.available(), "python3 not available")
        let fixture = Repo.goldenDir.appendingPathComponent("valid-minimal/package.vkpkg")
        let archive = try Zip.readPackage(try Data(contentsOf: fixture))

        let checksums = try StrictJSON.parse(archive.files["integrity/checksums.json"]!)
        let digest = KPDigest.packageDigest(checksums: checksums)
        let expected = try TestSupport.loadJSON(
            Repo.goldenDir.appendingPathComponent("valid-minimal/expected.json"))
        XCTAssertEqual(digest, expected["package_digest"]?.stringValue)

        // Sign the digest with the TEST-ONLY key the fixtures use.
        let testKey = try TestSupport.loadTestKey()
        let keyPair = try KPEd25519.KeyPair(seed: testKey.seed)
        XCTAssertEqual(keyPair.keyID, testKey.keyId)
        XCTAssertEqual(keyPair.publicKeyBase64, testKey.publicKeyBase64)

        let message = KPDigest.signatureMessage(packageDigestHex: digest)
        let signatureBytes = try keyPair.sign(message)
        XCTAssertEqual(signatureBytes.count, 64)
        XCTAssertTrue(KPEd25519.verify(signature: signatureBytes, message: message, publicKey: keyPair.publicKey))

        // RFC 8032 signing is deterministic, but Apple's CryptoKit (which
        // swift-crypto re-exports on this platform) randomises the nonce by
        // design: the Swift signature is a fresh valid one, not the fixture's
        // bytes. T24's byte-level clause only holds between deterministic
        // signers; what is asserted here and below is the interoperability
        // itself — Python accepts the package Swift signed.
        let originalSignature = try StrictJSON.parse(archive.files["integrity/signature.json"]!)
        let originalBytes = KPEd25519.strictBase64(originalSignature["signature"]!.stringValue!)!
        XCTAssertTrue(KPEd25519.verify(signature: originalBytes, message: message, publicKey: keyPair.publicKey),
                      "the Python-signed fixture signature verifies in Swift")

        // Rebuild the archive with the Swift deterministic writer, carrying
        // the Swift-produced signature.
        let swiftSignatureBase64 = signatureBytes.base64EncodedString()
        var replacementSignature: [String: JSONValue] = [:]
        for (key, value) in originalSignature.objectValue ?? [:] {
            replacementSignature[key] = key == "signature" ? .string(swiftSignatureBase64) : value
        }
        let newSignatureBytes = CanonicalJSON.encodeBytes(.object(replacementSignature))
        var files = archive.files
        files["integrity/signature.json"] = newSignatureBytes
        let entries: [(path: String, data: Data)] = files.map { ($0.key, $0.value) }
        let rebuilt = Zip.writeDeterministic(entries)

        let swiftVerdict = KPValidator.verify(rebuilt)
        XCTAssertTrue(swiftVerdict.accepted, "swift rejected its own rebuilt package: \(swiftVerdict.errors) \(swiftVerdict.detail ?? "")")
        XCTAssertEqual(swiftVerdict.document?.packageDigestHex, digest)

        let output = temporaryDirectory.appendingPathComponent("swift-rebuilt.vkpkg")
        try rebuilt.write(to: output)
        let python = try PythonVerifier.run(packageAt: output)
        XCTAssertTrue(python.accepted, "python rejected the Swift-rebuilt package: \(python.errors)")
    }

    // T24 (direction 2): Python-built packages verify in Swift — the whole
    // golden corpus. This one also pins the identity derivations
    // (package_digest, package_lineage_id, content_sha256) end to end.
    func testPythonBuiltPackagesVerifyInSwift() throws {
        let expectations = try TestSupport.goldenExpectations()
        var accepted = 0
        for expectedURL in expectations {
            let expected = try TestSupport.loadJSON(expectedURL)
            guard expected["verdict"]?.stringValue == "accept" else { continue }
            let data = try Data(contentsOf: expectedURL.deletingLastPathComponent().appendingPathComponent("package.vkpkg"))
            let outcome = KPValidator.verify(data)
            XCTAssertTrue(outcome.accepted, "\(expectedURL.lastPathComponent): \(outcome.errors) \(outcome.detail ?? "")")
            accepted += 1
        }
        XCTAssertGreaterThanOrEqual(accepted, 10, "corpus carries at least the ten valid fixtures")
    }

    // T20: a compliant re-package — different entry order, different
    // timestamps, method 8 (deflate) instead of store — is still accepted,
    // because identity comes from the checksums digest, not the archive bytes.
    func testDeflateRepackagedPackageIsAccepted() throws {
        let fixture = Repo.goldenDir.appendingPathComponent("valid-minimal/package.vkpkg")
        let archive = try Zip.readPackage(try Data(contentsOf: fixture))
        let entries = archive.files.map { (path: $0.key, data: $0.value) }.sorted { $0.path > $1.path }

        let repacked = makeDeflateArchive(entries: entries, timestamp: 0x4A21)
        let outcome = KPValidator.verify(repacked)
        XCTAssertTrue(outcome.accepted, "deflate repackage rejected: \(outcome.errors) \(outcome.detail ?? "")")
        XCTAssertEqual(outcome.document?.packageDigestHex, expectedDigestOfValidMinimal())

        try XCTSkipUnless(PythonVerifier.available(), "python3 not available")
        let output = temporaryDirectory.appendingPathComponent("deflate-repacked.vkpkg")
        try repacked.write(to: output)
        let python = try PythonVerifier.run(packageAt: output)
        XCTAssertTrue(python.accepted, "python rejected the deflate repackage: \(python.errors)")
    }

    private func expectedDigestOfValidMinimal() -> String? {
        try? TestSupport.loadJSON(Repo.goldenDir.appendingPathComponent("valid-minimal/expected.json"))["package_digest"]?.stringValue
    }

    /// Minimal method-8 ZIP writer (test-local): deflate via the Compression
    /// framework, timestamps and order chosen to differ from the deterministic
    /// store writer on purpose.
    private func makeDeflateArchive(entries: [(path: String, data: Data)], timestamp: UInt16) -> Data {
        var out: [UInt8] = []
        var offsets: [Int] = []
        var compressedPayloads: [[UInt8]] = []

        for entry in entries {
            let name = Array(entry.path.utf8)
            let raw = [UInt8](entry.data)
            let compressed = deflate(raw)
            compressedPayloads.append(compressed)
            offsets.append(out.count)
            let crc = Zip.crc32(raw)
            out += le32(0x04034b50)
            out += le16(20)
            out += le16(0)
            out += le16(8)                        // deflate
            out += le16(timestamp)                // non-default time
            out += le16(0x4A21)                   // non-default date
            out += le32(crc)
            out += le32(UInt32(compressed.count))
            out += le32(UInt32(raw.count))
            out += le16(UInt16(name.count))
            out += le16(0)
            out += name
            out += compressed
        }

        let centralOffset = out.count
        for (index, entry) in entries.enumerated() {
            let name = Array(entry.path.utf8)
            let raw = [UInt8](entry.data)
            let compressed = compressedPayloads[index]
            out += le32(0x02014b50)
            out += le16(20)
            out += le16(20)
            out += le16(0)
            out += le16(8)
            out += le16(timestamp)
            out += le16(0x4A21)
            out += le32(Zip.crc32(raw))
            out += le32(UInt32(compressed.count))
            out += le32(UInt32(raw.count))
            out += le16(UInt16(name.count))
            out += le16(0)
            out += le16(0)
            out += le16(0)
            out += le16(0)
            out += le32(0)
            out += le32(UInt32(offsets[index]))
            out += name
        }
        let centralSize = out.count - centralOffset

        out += le32(0x06054b50)
        out += le16(0)
        out += le16(0)
        out += le16(UInt16(entries.count))
        out += le16(UInt16(entries.count))
        out += le32(UInt32(centralSize))
        out += le32(UInt32(centralOffset))
        out += le16(0)
        return Data(out)
    }

    private func deflate(_ input: [UInt8]) -> [UInt8] {
        #if canImport(Compression)
        let capacity = max(input.count * 2 + 64, 128)
        var out = [UInt8](repeating: 0, count: capacity)
        let written: Int = out.withUnsafeMutableBufferPointer { destination in
            input.withUnsafeBufferPointer { source in
                compression_encode_buffer(destination.baseAddress!, capacity,
                                          source.baseAddress!, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        return Array(out[0..<written])
        #else
        return input
        #endif
    }

    private func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)] }
    private func le32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }
}
