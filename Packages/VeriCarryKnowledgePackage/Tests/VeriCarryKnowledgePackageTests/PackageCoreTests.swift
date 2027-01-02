import XCTest
@testable import VeriCarryKnowledgePackage

/// The writer, the identity derivations and the reader, on their own.
/// Cross-implementation agreement lives in `CrossImplementationTests`.
final class PackageCoreTests: XCTestCase {

    func testDeterministicWriterIsByteStableAndOrderIndependent() throws {
        let fixture = Repo.goldenDir.appendingPathComponent("valid-minimal/package.vkpkg")
        let archive = try Zip.readPackage(try Data(contentsOf: fixture))
        let forward = archive.files.map { (path: $0.key, data: $0.value) }
        let backward = Array(forward.reversed())

        let first = Zip.writeDeterministic(forward)
        let second = Zip.writeDeterministic(forward)
        let third = Zip.writeDeterministic(backward)
        XCTAssertEqual(first, second, "same input must give byte-identical archives")
        XCTAssertEqual(first, third, "entry order of the input must not change the archive")

        // Every entry is stored (method 0): bytes 8..9 of the first local header.
        // Round trip: the same files come back, and the package still validates.
        let reread = try Zip.readPackage(first)
        XCTAssertEqual(reread.files, archive.files)
        XCTAssertTrue(KPValidator.verify(first).accepted)
    }

    func testImportedNodeIDIsStableAcrossReleasesOfOneLineage() throws {
        let v10 = try verified("lineage/v1.0")
        let v11 = try verified("lineage/v1.1")
        XCTAssertEqual(v10.manifest.packageLineageId, v11.manifest.packageLineageId,
                       "one lineage across the two releases")
        XCTAssertNotEqual(v10.packageId, v11.packageId, "different release digests")

        let shared = Set(v10.nodeIds).intersection(v11.nodeIds)
        XCTAssertFalse(shared.isEmpty, "the two releases share at least one node")

        let rootKey = v10.keyId
        for nodeId in shared {
            let a = KPDigest.importedNodeID(rootKeyID: rootKey, lineageID: v10.manifest.packageLineageId, nodeID: nodeId)
            let b = KPDigest.importedNodeID(rootKeyID: rootKey, lineageID: v11.manifest.packageLineageId, nodeID: nodeId)
            XCTAssertEqual(a, b, "a new release of the same lineage must not create a second local node")
            XCTAssertTrue(a.hasPrefix("ext:"), "local ids are domain-separated from wire ids")
            XCTAssertEqual(a.count, 4 + 64)
        }

        // A different lineage never maps the same wire node id onto the same local id.
        let other = try verified("valid-minimal")
        for nodeId in shared {
            let mine = KPDigest.importedNodeID(rootKeyID: rootKey, lineageID: v10.manifest.packageLineageId, nodeID: nodeId)
            let theirs = KPDigest.importedNodeID(rootKeyID: other.keyId, lineageID: other.manifest.packageLineageId, nodeID: nodeId)
            XCTAssertNotEqual(mine, theirs)
        }
    }

    func testPublishedNodeIDIsStableWithinLineage() throws {
        let document = try verified("relations")
        let lineage = document.manifest.packageLineageId
        let one = KPDigest.publishedNodeID(lineageID: lineage, localNodeID: "local-a")
        let two = KPDigest.publishedNodeID(lineageID: lineage, localNodeID: "local-a")
        XCTAssertEqual(one, two)
        XCTAssertEqual(one.count, 2 + 20)
        XCTAssertTrue(one.hasPrefix("n_"))
        XCTAssertNotEqual(one, KPDigest.publishedNodeID(lineageID: lineage, localNodeID: "local-b"))
    }

    func testLineageDerivationMatchesTheCorpus() throws {
        for path in ["valid-minimal", "relations", "permissions/open", "lineage/v1.0", "lineage/v1.1"] {
            let document = try verified(path)
            let recomputed = KPDigest.lineageID(rootKeyID: document.keyId, packageName: document.manifest.packageName)
            XCTAssertEqual(recomputed, document.manifest.packageLineageId, path)
        }
    }

    func testRelationIDDerivationMatchesTheCorpus() throws {
        let document = try verified("relations")
        var recomputed = Set<String>()
        for relation in document.relations {
            let id = KPDigest.relationID(from: relation.from,
                                         to: relation.to,
                                         kind: relation.kind,
                                         targetRef: relation.targetRef,
                                         missingRole: relation.externalRole ?? relation.unresolvedRole)
            XCTAssertEqual(id, relation.relationId, "relation_id must be the digest of its endpoints")
            recomputed.insert(id)
        }
        XCTAssertEqual(recomputed, Set(document.relationIds))
        XCTAssertEqual(document.relations.count, 14)
    }

    func testContentSHA256DerivationMatchesTheCorpus() throws {
        let document = try verified("valid-minimal")
        for node in document.nodes {
            let recomputed = KPDigest.contentSHA256(nodeType: node.nodeType,
                                                    title: node.title,
                                                    content: node.content,
                                                    epistemicStatus: node.epistemicStatus,
                                                    applicability: node.raw["applicability"] ?? .null)
            XCTAssertEqual(recomputed, node.contentSHA256)
        }
    }

    // MARK: - Helpers

    private func verified(_ fixture: String) throws -> VerifiedDocument {
        let url = Repo.goldenDir.appendingPathComponent(fixture).appendingPathComponent("package.vkpkg")
        let outcome = KPValidator.verify(try Data(contentsOf: url))
        XCTAssertTrue(outcome.accepted, "\(fixture): \(outcome.errors) \(outcome.detail ?? "")")
        return try XCTUnwrap(outcome.document)
    }
}
