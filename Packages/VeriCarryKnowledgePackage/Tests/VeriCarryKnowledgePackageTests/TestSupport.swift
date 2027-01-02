import XCTest
@testable import VeriCarryKnowledgePackage

enum Repo {
    /// Repo root, derived from this file's path:
    /// <root>/Packages/VeriCarryKnowledgePackage/Tests/VeriCarryKnowledgePackageTests/TestSupport.swift
    static let root: URL = {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // VeriCarryKnowledgePackageTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // VeriCarryKnowledgePackage
            .deletingLastPathComponent()   // Packages
            .deletingLastPathComponent()   // repo root
    }()

    static var goldenDir: URL { root.appendingPathComponent("tools/golden") }
    static var vectorsURL: URL { root.appendingPathComponent("tools/vectors/canonical-json/vectors.json") }
    static var pythonVerifier: URL { root.appendingPathComponent("tools/vkpkg-verify.py") }
    static var testKeyURL: URL { root.appendingPathComponent("tools/golden/test-key.json") }
}

enum TestSupport {
    static func loadJSON(_ url: URL) throws -> JSONValue {
        try StrictJSON.parse(try Data(contentsOf: url))
    }

    static func hexBytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    /// All `expected.json` files in the golden corpus, sorted by path.
    static func goldenExpectations() throws -> [URL] {
        var results: [URL] = []
        let enumerator = FileManager.default.enumerator(at: Repo.goldenDir,
                                                        includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            if url.lastPathComponent == "expected.json" { results.append(url) }
        }
        return results.sorted { $0.path < $1.path }
    }

    struct TestKey {
        let seed: Data
        let keyId: String
        let publicKeyBase64: String
    }

    static func loadTestKey() throws -> TestKey {
        let doc = try loadJSON(Repo.testKeyURL)
        return TestKey(seed: Data(hexBytes(doc["seed_hex"]!.stringValue!)),
                       keyId: doc["key_id"]!.stringValue!,
                       publicKeyBase64: doc["public_key_base64"]!.stringValue!)
    }
}

/// Runs the Python reference verifier on a package file and returns its verdict.
struct PythonVerdict {
    let accepted: Bool
    let errors: [String]
    let stage: String?
}

enum PythonVerifier {
    static func available() -> Bool {
        FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")
    }

    /// Runs `python3 tools/vkpkg-verify.py <path>` and parses its JSON verdict.
    static func run(packageAt url: URL) throws -> PythonVerdict {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [Repo.pythonVerifier.path, url.path]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: outData, as: UTF8.self)
        guard let parsed = try? StrictJSON.parse(Data(text.utf8)) else {
            throw NSError(domain: "PythonVerifier", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "verifier produced no JSON: \(text) / \(String(decoding: errData, as: UTF8.self))"
            ])
        }
        let verdict = parsed["verdict"]?.stringValue ?? ""
        let errors = (parsed["errors"]?.arrayValue ?? []).compactMap { $0.stringValue }
        return PythonVerdict(accepted: verdict == "accept", errors: errors, stage: parsed["stage"]?.stringValue)
    }
}
