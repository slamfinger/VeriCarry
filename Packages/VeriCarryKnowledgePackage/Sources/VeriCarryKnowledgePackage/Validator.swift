import Foundation

/// The three-stage validator of KNOWLEDGE_PACKAGE_SPEC §5.
///
/// Stage 1 (bootstrap) reads only the container directory, `manifest.json`
/// (just the fields needed to identify the publisher and spec version),
/// `integrity/checksums.json` and `integrity/signature.json`; it builds no
/// business object.
/// Stage 2 checks every file hash, recomputes the package digest, verifies the
/// Ed25519 signature, the key fingerprint and the lineage derivation.
/// Stage 3 parses the business records only after 1 and 2 have passed.
///
/// Any failure returns `accepted == false` with the `KP-*` code of the first
/// condition that fired and the stage it fired in. Nothing is written anywhere.
public enum KPValidator {

    public static func verify(_ data: Data) -> VerificationOutcome {
        var stage = VerificationOutcome.stageBootstrap
        do {
            let archive = try Zip.readPackage(data)
            let boot = try stageBootstrap(archive)
            stage = VerificationOutcome.stageIntegrity
            let verified = try stageIntegrity(boot)
            stage = VerificationOutcome.stageSchema
            let document = try stageSchema(verified)
            return VerificationOutcome(accepted: true, errors: [], stage: nil, detail: nil, document: document)
        } catch let error as KnowledgePackageError {
            return VerificationOutcome(accepted: false, errors: [error.code], stage: stage, detail: error.detail, document: nil)
        } catch {
            return VerificationOutcome(accepted: false, errors: [KPCode.structInvalidZIP], stage: stage, detail: "unexpected: \(error)", document: nil)
        }
    }

    // MARK: - Stage 1: bootstrap

    struct Bootstrap {
        let archive: Zip.Archive
        let manifest: JSONValue
        let specVersion: String
        let keyId: String
        let publicKey: Data
        var checksums: JSONValue = .null
        var signature: JSONValue = .null
        var digestHex: String = ""
    }

    static func stageBootstrap(_ archive: Zip.Archive) throws -> Bootstrap {
        let manifest: JSONValue
        do {
            manifest = try StrictJSON.parse(archive.files["manifest.json"]!)
        } catch let error as KnowledgePackageError {
            throw KnowledgePackageError(error.code, "manifest.json: \(error.detail)")
        }

        guard let specVersion = manifest["spec_version"]?.stringValue else {
            throw KnowledgePackageError(KPCode.schemaMissing, "manifest.spec_version missing")
        }
        guard let (major, _) = parseSpecVersion(specVersion) else {
            throw KnowledgePackageError(KPCode.schemaSpecMajor, "unrecognised spec_version \(specVersion)")
        }
        if major != 0 {
            throw KnowledgePackageError(KPCode.schemaSpecMajor, "spec_version major \(major) is not supported (only 0.x)")
        }

        guard let publisher = manifest["publisher"]?.objectValue else {
            throw KnowledgePackageError(KPCode.schemaMissing, "manifest.publisher missing")
        }
        guard let keyId = publisher["key_id"]?.stringValue,
              let publicKeyBase64 = publisher["public_key"]?.stringValue else {
            throw KnowledgePackageError(KPCode.schemaMissing, "manifest.publisher.key_id / public_key missing")
        }
        guard let publicKey = KPEd25519.strictBase64(publicKeyBase64) else {
            throw KnowledgePackageError(KPCode.sigKeyId, "publisher.public_key is not valid base64")
        }
        if publicKey.count != 32 {
            throw KnowledgePackageError(KPCode.sigKeyId, "publisher.public_key is not a 32-byte Ed25519 key")
        }

        return Bootstrap(archive: archive,
                         manifest: manifest,
                         specVersion: specVersion,
                         keyId: keyId,
                         publicKey: publicKey)
    }

    // MARK: - Stage 2: integrity, signature, lineage identity

    static func stageIntegrity(_ boot: Bootstrap) throws -> Bootstrap {
        var boot = boot

        let checksums: JSONValue
        do {
            checksums = try StrictJSON.parse(boot.archive.files["integrity/checksums.json"]!)
        } catch let error as KnowledgePackageError {
            throw KnowledgePackageError(error.code, "integrity/checksums.json: \(error.detail)")
        }
        let signature: JSONValue
        do {
            signature = try StrictJSON.parse(boot.archive.files["integrity/signature.json"]!)
        } catch let error as KnowledgePackageError {
            throw KnowledgePackageError(error.code, "integrity/signature.json: \(error.detail)")
        }
        boot.checksums = checksums
        boot.signature = signature

        guard checksums["algorithm"]?.stringValue == "sha256" else {
            throw KnowledgePackageError(KPCode.integrityMismatch, "checksums.algorithm must be sha256")
        }
        guard let files = checksums["files"]?.objectValue else {
            throw KnowledgePackageError(KPCode.integrityMismatch, "checksums.files missing")
        }
        let covered = Set(boot.archive.files.keys).subtracting(Zip.integrityFiles)
        if Set(files.keys) != covered {
            let missing = covered.subtracting(Set(files.keys)).sorted()
            let extra = Set(files.keys).subtracting(covered).sorted()
            throw KnowledgePackageError(KPCode.integrityMismatch,
                                        "checksums set mismatch (missing=\(missing) extra=\(extra))")
        }
        for path in files.keys.sorted() {
            guard let expected = files[path]?.stringValue, KPDigest.isHex64(expected) else {
                throw KnowledgePackageError(KPCode.integrityMismatch, "checksums entry for \(path) is not 64 hex")
            }
            guard let payload = boot.archive.files[path] else {
                throw KnowledgePackageError(KPCode.integrityMismatch, "checksums names a file that is not in the archive: \(path)")
            }
            if KPDigest.sha256Hex(payload) != expected {
                throw KnowledgePackageError(KPCode.integrityMismatch, "\(path): sha256 differs from checksums")
            }
        }

        // package_digest = sha256(RFC8785(checksums object))
        boot.digestHex = KPDigest.packageDigest(checksums: checksums)

        // --- integrity/signature.json ---
        guard signature["alg"]?.stringValue == "ed25519" else {
            throw KnowledgePackageError(KPCode.sigMissingOrUnsupported, "signature.alg is not ed25519")
        }
        guard signature["signed_digest"]?.stringValue == "sha256:" + boot.digestHex else {
            throw KnowledgePackageError(KPCode.integritySignedDigest, "signature.signed_digest does not match the recomputed digest")
        }
        guard signature["key_id"]?.stringValue == boot.keyId else {
            throw KnowledgePackageError(KPCode.sigKeyId, "signature.key_id differs from manifest.publisher.key_id")
        }
        let fingerprint = KPDigest.keyID(forPublicKey: boot.publicKey)
        if boot.keyId != fingerprint {
            throw KnowledgePackageError(KPCode.sigKeyId, "key_id is not the fingerprint of publisher.public_key")
        }
        guard let signatureBase64 = signature["signature"]?.stringValue,
              let signatureBytes = KPEd25519.strictBase64(signatureBase64) else {
            throw KnowledgePackageError(KPCode.sigVerifyFailed, "signature is not valid base64")
        }
        if signatureBytes.count != 64 {
            throw KnowledgePackageError(KPCode.sigVerifyFailed, "signature is not 64 bytes")
        }
        let message = KPDigest.signatureMessage(packageDigestHex: boot.digestHex)
        if !KPEd25519.verify(signature: signatureBytes, message: message, publicKey: boot.publicKey) {
            throw KnowledgePackageError(KPCode.sigVerifyFailed, "Ed25519 signature verification failed")
        }

        // --- lineage identity ---
        if let publisher = boot.manifest["publisher"], publisher.hasValue("lineage_root_key_id") {
            throw KnowledgePackageError(KPCode.schemaUnknownField, "publisher.lineage_root_key_id must not appear in P0")
        }
        guard let packageName = boot.manifest["package_name"]?.stringValue, isValidPackageName(packageName) else {
            throw KnowledgePackageError(KPCode.schemaMissing, "manifest.package_name is missing or malformed")
        }
        guard let lineage = boot.manifest["package_lineage_id"]?.stringValue else {
            throw KnowledgePackageError(KPCode.schemaMissing, "manifest.package_lineage_id missing")
        }
        let expected = KPDigest.lineageID(rootKeyID: boot.keyId, packageName: packageName)
        if lineage != expected {
            throw KnowledgePackageError(KPCode.schemaLineageDerivation, "package_lineage_id does not match lineage_root_key_id + package_name")
        }
        return boot
    }

    // MARK: - Shared field helpers

    static func parseSpecVersion(_ text: String) -> (major: Int, minor: Int)? {
        guard text.hasPrefix("vkpkg/") else { return nil }
        let rest = text.dropFirst("vkpkg/".count)
        let parts = rest.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        guard parts.allSatisfy({ part in part.allSatisfy({ $0.isASCII && $0.isNumber }) }) else { return nil }
        guard let major = Int(parts[0]), let minor = Int(parts[1]) else { return nil }
        return (major, minor)
    }

    static func isValidPackageName(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count >= 3, scalars.count <= 64 else { return false }
        guard let first = scalars.first, isLowerDigit(first) else { return false }
        for scalar in scalars.dropFirst() {
            if isLowerDigit(scalar) || scalar == "." || scalar == "_" || scalar == "-" { continue }
            return false
        }
        return true
    }

    static func isLowerDigit(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return (value >= 0x61 && value <= 0x7A) || (value >= 0x30 && value <= 0x39)
    }

    static func isValidSemVer(_ text: String) -> Bool {
        // SemVer 2.0.0: MAJOR.MINOR.PATCH[-prerelease][+build]
        let allowed = Set("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-+")
        guard !text.isEmpty, text.utf8.count <= 128 else { return false }
        for scalar in text.unicodeScalars where !allowed.contains(Character(scalar)) { return false }
        let withoutBuild = text.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let core = parts[0]
        let numbers = core.split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 3 else { return false }
        for number in numbers {
            guard !number.isEmpty else { return false }
            guard number.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
            if number.count > 1 && number.hasPrefix("0") { return false }
        }
        if parts.count == 2 {
            let prerelease = parts[1]
            guard !prerelease.isEmpty else { return false }
            for identifier in prerelease.split(separator: ".", omittingEmptySubsequences: false) {
                guard !identifier.isEmpty else { return false }
                for ch in identifier { 
                    let ok = ch.isASCII && (ch.isNumber || ch.isLetter || ch == "-")
                    if !ok { return false }
                }
            }
        }
        let afterBuild = text.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        if afterBuild.count == 2 {
            let build = afterBuild[1]
            guard !build.isEmpty else { return false }
            for identifier in build.split(separator: ".", omittingEmptySubsequences: false) {
                guard !identifier.isEmpty else { return false }
                for ch in identifier {
                    let ok = ch.isASCII && (ch.isNumber || ch.isLetter || ch == "-")
                    if !ok { return false }
                }
            }
        }
        return true
    }

    static func isValidDate(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 10 else { return false }
        for (index, scalar) in scalars.enumerated() {
            if index == 4 || index == 7 {
                if scalar != "-" { return false }
            } else if !(scalar.value >= 0x30 && scalar.value <= 0x39) {
                return false
            }
        }
        return true
    }

    static func isValidDateTime(_ text: String) -> Bool {
        // YYYY-MM-DDTHH:MM:SSZ
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 20 else { return false }
        for (index, scalar) in scalars.enumerated() {
            switch index {
            case 4, 7, 13, 16:
                if scalar != "-" && scalar != ":" { return false }
            case 10:
                if scalar != "T" { return false }
            case 19:
                if scalar != "Z" { return false }
            default:
                if !(scalar.value >= 0x30 && scalar.value <= 0x39) { return false }
            }
        }
        return true
    }
}
