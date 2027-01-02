import XCTest
@testable import VeriCarryKnowledgePackage

/// Every golden fixture, checked by the Swift validator against the
/// `expected.json` the Phase A generator wrote from the spec text.
///
/// The comparison is the same one the Python reference verifier makes
/// (`check_golden`), so a disagreement between the two implementations is a
/// test failure on one side or the other, never a silent divergence.
final class GoldenCorpusTests: XCTestCase {

    func testGoldenCorpus() throws {
        let expectations = try TestSupport.goldenExpectations()
        XCTAssertGreaterThanOrEqual(expectations.count, 33, "golden corpus is incomplete")

        var failures: [String] = []
        for expectedURL in expectations {
            let expected = try TestSupport.loadJSON(expectedURL)
            let name = expected["fixture"]?.stringValue ?? expectedURL.deletingLastPathComponent().lastPathComponent
            let packageURL = expectedURL.deletingLastPathComponent().appendingPathComponent("package.vkpkg")
            let data = try Data(contentsOf: packageURL)
            let outcome = KPValidator.verify(data)

            check(expected: expected, outcome: outcome, name: name, failures: &failures)
        }

        if !failures.isEmpty {
            XCTFail("golden corpus mismatches:\n" + failures.joined(separator: "\n"))
        }
    }

    private func check(expected: JSONValue, outcome: VerificationOutcome, name: String, failures: inout [String]) {
        let wantVerdict = expected["verdict"]?.stringValue ?? ""
        let gotVerdict = outcome.accepted ? "accept" : "reject"
        if wantVerdict != gotVerdict {
            failures.append("\(name): verdict \(gotVerdict) != expected \(wantVerdict) (errors=\(outcome.errors) detail=\(outcome.detail ?? ""))")
            return
        }

        if !outcome.accepted {
            let wanted = Set((expected["expect_errors"]?.arrayValue ?? []).compactMap { $0.stringValue })
            let got = Set(outcome.errors)
            if wanted.isDisjoint(with: got) {
                failures.append("\(name): errors \(got.sorted()) not in expected \(wanted.sorted())")
            }
            if let stage = expected["stage"]?.stringValue, outcome.stage != stage {
                failures.append("\(name): stage \(outcome.stage ?? "nil") != expected \(stage)")
            }
            return
        }

        guard let document = outcome.document else {
            failures.append("\(name): accepted without a document")
            return
        }

        compareScalars(expected, document, name, &failures)
        compareLists(expected, document, name, &failures)
        compareCounts(expected, document, name, &failures)
        comparePolicy(expected, document, name, &failures)
        compareRetracted(expected, document, name, &failures)
        compareAttachments(expected, document, name, &failures)
    }

    private func compareScalars(_ expected: JSONValue, _ document: VerifiedDocument, _ name: String, _ failures: inout [String]) {
        let checks: [(String, String?)] = [
            ("package_digest", document.packageDigestHex),
            ("package_id", document.packageId),
            ("package_lineage_id", document.manifest.packageLineageId),
            ("package_name", document.manifest.packageName),
            ("package_version", document.manifest.packageVersion),
            ("key_id", document.keyId),
            ("spec_version", document.manifest.specVersion)
        ]
        for (field, actual) in checks {
            guard let wanted = expected[field]?.stringValue else { continue }
            if wanted != actual {
                failures.append("\(name): \(field) \(actual) != \(wanted)")
            }
        }
        if let wanted = expected["withheld"]?.boolValue, wanted != document.manifest.withheld {
            failures.append("\(name): withheld differs")
        }
    }

    private func compareLists(_ expected: JSONValue, _ document: VerifiedDocument, _ name: String, _ failures: inout [String]) {
        if let wanted = expected["node_ids"]?.arrayValue?.compactMap({ $0.stringValue }) {
            if wanted.sorted() != document.nodeIds.sorted() {
                failures.append("\(name): node_ids differ")
            }
        }
        if let wanted = expected["relation_ids"]?.arrayValue?.compactMap({ $0.stringValue }) {
            if wanted.sorted() != document.relationIds.sorted() {
                failures.append("\(name): relation_ids differ")
            }
        }
        if let wanted = expected["supersedes_packages"]?.arrayValue?.compactMap({ $0.stringValue }) {
            if wanted != document.manifest.supersedesPackages {
                failures.append("\(name): supersedes_packages differ")
            }
        }
    }

    private func compareCounts(_ expected: JSONValue, _ document: VerifiedDocument, _ name: String, _ failures: inout [String]) {
        guard let counts = expected["counts"] else { return }
        var wanted: [String: Int] = [:]
        for (key, value) in counts.objectValue ?? [:] {
            guard let number = value.intValue else { continue }
            wanted[key] = Int(number)
        }
        if wanted != document.counts {
            failures.append("\(name): counts \(document.counts) != \(wanted)")
        }
    }

    private func comparePolicy(_ expected: JSONValue, _ document: VerifiedDocument, _ name: String, _ failures: inout [String]) {
        if let permissions = expected["permissions"]?.objectValue {
            var wanted: [String: Bool] = [:]
            for (key, value) in permissions { wanted[key] = value.boolValue }
            if wanted != document.policy.permissions {
                failures.append("\(name): permissions differ")
            }
        }
        if let restrictions = expected["inherited_restrictions"] {
            let ours: JSONValue = .array(document.policy.inheritedRestrictions.map { item in
                .object(["source_ref": .string(item.sourceRef),
                         "restriction": .string(item.restriction),
                         "value": .bool(item.value)])
            })
            if CanonicalJSON.encode(restrictions) != CanonicalJSON.encode(ours) {
                failures.append("\(name): inherited_restrictions differ")
            }
        }
    }

    private func compareRetracted(_ expected: JSONValue, _ document: VerifiedDocument, _ name: String, _ failures: inout [String]) {
        guard let retracted = expected["retracted_nodes"] else { return }
        let ours: JSONValue = .array(document.manifest.retractedNodes.map { item in
            .object(["node_id": .string(item.nodeId),
                     "last_revision": item.lastRevision.map { .int($0) } ?? .null,
                     "reason": item.reason.map { .string($0) } ?? .null])
        })
        if CanonicalJSON.encode(retracted) != CanonicalJSON.encode(ours) {
            failures.append("\(name): retracted_nodes differ")
        }
    }

    private func compareAttachments(_ expected: JSONValue, _ document: VerifiedDocument, _ name: String, _ failures: inout [String]) {
        if let wanted = expected["attachments"]?.arrayValue?.compactMap({ $0.stringValue }) {
            if wanted.sorted() != document.attachmentPaths.sorted() {
                failures.append("\(name): attachments differ")
            }
        }
        if let wanted = expected["attachment_scan"]?.stringValue, wanted != document.attachmentScan {
            failures.append("\(name): attachment_scan \(document.attachmentScan ?? "nil") != \(wanted)")
        }
    }
}
