import Foundation
import CSQLite
import XCTest
import VeriCarryKnowledgePackage
@testable import VeriCarryRuntimeContract

/// W2 Publisher: Publication Contract v0.3.2 (§3 selection → §4 closure →
/// §5 boundary → §6 redaction → §7/§8 sources/nodes → §9 policy → §10 preview,
/// confirm, write). No file here reads a real store: every suite opens a
/// fresh UUID-named database under the temporary directory.
final class KnowledgePackagePublisherTests: ESISDatabaseTestCase {

    override var tempDatabasePrefix: String { "kp-pub" }

    private let publisherSeed = Data(repeating: 0x42, count: 32)

    private func publisherIdentity() throws -> KnowledgePublisherIdentity {
        try KnowledgePublisherIdentity(seed: publisherSeed, displayName: "Test Publisher")
    }

    private func knowledgeRoot() throws -> URL {
        try makeWorkRoot().appendingPathComponent("knowledge", isDirectory: true)
    }

    // MARK: - seed helpers (v74 note structure the Publisher reads)

    @discardableResult
    private func seedNode(
        _ db: ESISDatabase,
        nodeID: String,
        kind: String,
        title: String,
        body: String,
        revision: Int = 1,
        roomID: String? = nil,
        keywords: [String] = [],
        conflict: Bool = false,
        status: String = "active",
        createdAt: String = "2027-01-01T00:00:00Z"
    ) throws -> String {
        let noteID = "\(nodeID)@\(revision)"
        let objectID = try db.ensureObject(Data(body.utf8))
        let kwData = (try? JSONSerialization.data(withJSONObject: keywords)) ?? Data("[]".utf8)
        let kw = String(data: kwData, encoding: .utf8) ?? "[]"
        _ = try db.execBinding("""
        INSERT INTO project_notes(note_id, kind, claim, supersedes, object_id, recorded_at, append)
        VALUES(?,?,?,?,?,?,0);
        """) { st in
            try db.bind(st, 1, noteID)
            try db.bind(st, 2, kind)
            try db.bind(st, 3, body)
            try db.bind(st, 4, Optional<String>.none)
            try db.bind(st, 5, objectID)
            try db.bind(st, 6, createdAt)
        }
        _ = try db.execBinding("""
        INSERT INTO note_revisions(
            node_id, revision, note_id, room_id, kind, title, keywords,
            conflict, status, created_at)
        VALUES(?,?,?,?,?,?,?,?,?,?);
        """) { st in
            try db.bind(st, 1, nodeID)
            try db.bind(st, 2, Int64(revision))
            try db.bind(st, 3, noteID)
            try db.bind(st, 4, roomID)
            try db.bind(st, 5, kind)
            try db.bind(st, 6, title)
            try db.bind(st, 7, kw)
            try db.bind(st, 8, Int64(conflict ? 1 : 0))
            try db.bind(st, 9, status)
            try db.bind(st, 10, createdAt)
        }
        return noteID
    }

    private func addEdge(
        _ db: ESISDatabase, from: String, to: String, kind: String,
        fromRevision: Int = 1, evidence: String? = nil
    ) throws -> Int64 {
        _ = try db.execBinding("""
        INSERT INTO note_edges(from_node, from_revision, to_node, kind, evidence, created_at)
        VALUES(?,?,?,?,?,?);
        """) { st in
            try db.bind(st, 1, from)
            try db.bind(st, 2, Int64(fromRevision))
            try db.bind(st, 3, to)
            try db.bind(st, 4, kind)
            try db.bind(st, 5, evidence)
            try db.bind(st, 6, "2027-01-01T00:00:00Z")
        }
        let stmt = try db.prepare("""
        SELECT edge_seq FROM note_edges WHERE from_node=? AND to_node=? AND kind=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try db.bind(stmt, 1, from)
        try db.bind(stmt, 2, to)
        try db.bind(stmt, 3, kind)
        guard try db.stepRowOrDone(stmt) else {
            throw NSError(domain: "seed", code: 1, userInfo: [NSLocalizedDescriptionKey: "edge not inserted"])
        }
        return sqlite3_column_int64(stmt, 0)
    }

    private func addSource(
        _ db: ESISDatabase, noteID: String, kind: String, ref: String, quote: String? = nil
    ) throws {
        _ = try db.execBinding("""
        INSERT INTO note_sources(note_id, source_kind, source_ref, quote, source_sha256, recorded_at)
        VALUES(?,?,?,?,NULL,?);
        """) { st in
            try db.bind(st, 1, noteID)
            try db.bind(st, 2, kind)
            try db.bind(st, 3, ref)
            try db.bind(st, 4, quote)
            try db.bind(st, 5, "2027-01-01T00:00:00Z")
        }
    }

    private func request(
        seed: [String],
        include: [String] = [],
        name: String = "alpha-package",
        version: String = "1.0.0"
    ) -> KnowledgePublishRequest {
        KnowledgePublishRequest(
            seedNodeIDs: seed, includeNodeIDs: include,
            packageName: name, packageVersion: version,
            title: "Test package", summary: "Publisher contract test summary",
            createdAt: "2027-01-02T00:00:00Z")
    }

    private func archive(_ receipt: KnowledgePublishReceipt) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: receipt.archivePath))
    }

    private func verifiedDocument(_ receipt: KnowledgePublishReceipt) throws -> VerifiedDocument {
        let outcome = KPValidator.verify(try archive(receipt))
        XCTAssertTrue(outcome.accepted, "written package must verify: \(outcome.errors) \(outcome.detail ?? "")")
        return try XCTUnwrap(outcome.document)
    }

    /// Every file body of the archive as one string, for the "no local id in
    /// the package" assertions (zip is deflated, so raw bytes are not text).
    private func packageText(_ receipt: KnowledgePublishReceipt) throws -> String {
        let archive = try Zip.readPackage(try archive(receipt))
        return archive.files.values
            .compactMap { String(data: $0, encoding: .utf8) }
            .joined(separator: "\n")
    }

    private func expectOperationError<T>(
        _ expression: @autoclosure () throws -> T,
        code: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            guard let op = error as? KnowledgePackageOperationError else {
                XCTFail("expected KnowledgePackageOperationError, got \(error)", file: file, line: line)
                return
            }
            XCTAssertEqual(op.code, code, file: file, line: line)
        }
    }

    private func seedUpstreamPackage(
        _ db: ESISDatabase,
        packageID: String,
        digest: String,
        permissions: [String: Bool]?,
        linkLocalNode: String
    ) throws {
        let now = "2027-01-01T00:00:00Z"
        _ = try db.execBinding("""
        INSERT OR IGNORE INTO kp_publishers(
            key_id, public_key, display_name, trust_state, first_seen_at, updated_at)
        VALUES(?,?,?,?,?,?);
        """) { st in
            try db.bind(st, 1, "upstream-key")
            try db.bind(st, 2, Data(repeating: 0x11, count: 32).base64EncodedString())
            try db.bind(st, 3, "Upstream Publisher")
            try db.bind(st, 4, "tofu_confirmed")
            try db.bind(st, 5, now)
            try db.bind(st, 6, now)
        }
        _ = try db.execBinding("""
        INSERT INTO kp_packages(
            package_id, package_name, package_version, package_lineage_id, digest,
            publisher_key_id, manifest_json, installed_at)
        VALUES(?,?,?,?,?,?,?,?);
        """) { st in
            try db.bind(st, 1, packageID)
            try db.bind(st, 2, "upstream-package")
            try db.bind(st, 3, "1.0.0")
            try db.bind(st, 4, "lineage-upstream")
            try db.bind(st, 5, digest)
            try db.bind(st, 6, "upstream-key")
            try db.bind(st, 7, "{}")
            try db.bind(st, 8, now)
        }
        if let permissions {
            var full = KnowledgePackageContract.defaultPermissions
            for (k, v) in permissions { full[k] = v }
            let data = try JSONSerialization.data(withJSONObject: full, options: [.sortedKeys])
            let json = String(data: data, encoding: .utf8) ?? "{}"
            _ = try db.execBinding("""
            INSERT INTO kp_policy(
                package_id, permissions_json, inherited_restrictions_json,
                citation_required, attribution_text)
            VALUES(?,?,?,?,?);
            """) { st in
                try db.bind(st, 1, packageID)
                try db.bind(st, 2, json)
                try db.bind(st, 3, "[]")
                try db.bind(st, 4, Int64(1))
                try db.bind(st, 5, "Upstream attribution")
            }
        }
        _ = try db.execBinding("""
        INSERT INTO kp_links(
            package_id, node_id, revision, local_node_id, acceptance, decided_at,
            mirror_local_digest, local_state)
        VALUES(?,?,?,?,?,?,?,?);
        """) { st in
            try db.bind(st, 1, packageID)
            try db.bind(st, 2, "remote-node-1")
            try db.bind(st, 3, Int64(1))
            try db.bind(st, 4, linkLocalNode)
            try db.bind(st, 5, "accepted")
            try db.bind(st, 6, now)
            try db.bind(st, 7, Optional<String>.none)
            try db.bind(st, 8, "mirrored")
        }
    }

    // MARK: - §10 preview → confirm → write

    func testPreviewThenWriteValidatesAndRecordsPublication() throws {
        let (_, db) = try open("write")
        try seedNode(db, nodeID: "local-topic-0001", kind: "topic", title: "Topic One", body: "topic body")
        try seedNode(db, nodeID: "local-fact-0002", kind: "fact", title: "Fact One", body: "fact body")
        try addEdge(db, from: "local-fact-0002", to: "local-topic-0001", kind: "derived_from")

        let root = try knowledgeRoot()
        let identity = try publisherIdentity()
        let req = request(seed: ["local-fact-0002"], include: ["local-topic-0001"])

        let preview = try db.previewKnowledgePackage(req, root: root, identity: identity)
        XCTAssertTrue(preview.blockers.isEmpty, "\(preview.blockers)")
        XCTAssertTrue(preview.warnings.isEmpty, "\(preview.warnings)")
        XCTAssertTrue(preview.canConfirm)
        XCTAssertEqual(preview.nodeIDs.count, 2)
        XCTAssertEqual(preview.relationCount, 1)
        XCTAssertEqual(preview.boundaryCounts["in_package"], 1)
        XCTAssertEqual(preview.attachmentCount, 0)
        // Preview is pure: no ledger row, no directory, no key file.
        XCTAssertEqual(try db.count("kp_publications"), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        let receipt = try db.writeKnowledgePackage(
            req, expectedPreviewDigest: try XCTUnwrap(preview.previewDigest),
            root: root, identity: identity)
        XCTAssertEqual(receipt.packageDigest, preview.packageDigest)
        XCTAssertEqual(try db.count("kp_publications"), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.archivePath))

        let doc = try verifiedDocument(receipt)
        XCTAssertEqual(doc.packageDigestHex, preview.packageDigest)
        XCTAssertEqual(doc.packageId, preview.packageID)
        XCTAssertEqual(doc.manifest.packageLineageId, preview.packageLineageID)
        XCTAssertEqual(doc.nodes.count, 2)
        XCTAssertEqual(doc.relations.count, 1)
        XCTAssertEqual(doc.relations[0].kind, "derived_from")
        XCTAssertEqual(doc.relations[0].boundary, "in_package")
        XCTAssertNotNil(doc.relations[0].from)
        XCTAssertNotNil(doc.relations[0].to)
        XCTAssertFalse(doc.manifest.withheld)

        // P1: no local database identifier reaches any file of the package.
        let text = try packageText(receipt)
        XCTAssertFalse(text.contains("local-topic-0001"))
        XCTAssertFalse(text.contains("local-fact-0002"))
        XCTAssertFalse(text.contains(root.path))

        // Node identity is the lineage-scoped package id, not the local id.
        let expectedFactID = KPDigest.publishedNodeID(
            lineageID: preview.packageLineageID, localNodeID: "local-fact-0002")
        XCTAssertTrue(doc.nodeIds.contains(expectedFactID))
    }

    func testSameInputsGiveTheSameDigestAndConfirmRejectsAStalePreview() throws {
        let (_, db) = try open("determinism")
        try seedNode(db, nodeID: "local-fact-0001", kind: "fact", title: "Fact", body: "body")

        let root = try knowledgeRoot()
        let identity = try publisherIdentity()
        let req = request(seed: ["local-fact-0001"])

        let a = try db.previewKnowledgePackage(req, root: root, identity: identity)
        let b = try db.previewKnowledgePackage(req, root: root, identity: identity)
        XCTAssertEqual(a.packageDigest, b.packageDigest)
        XCTAssertEqual(a.previewDigest, b.previewDigest)

        expectOperationError(
            try db.writeKnowledgePackage(req, expectedPreviewDigest: "00", root: root, identity: identity),
            code: "KP-SCHEMA-001")

        // Changing an input changes the preview digest: the old confirm is void.
        var changed = req
        changed.summary = "a different summary"
        let c = try db.previewKnowledgePackage(changed, root: root, identity: identity)
        XCTAssertNotEqual(a.previewDigest, c.previewDigest)
        expectOperationError(
            try db.writeKnowledgePackage(changed, expectedPreviewDigest: try XCTUnwrap(a.previewDigest),
                                         root: root, identity: identity),
            code: "KP-SCHEMA-001")

        // The matching confirmation still writes exactly the previewed digest.
        let receipt = try db.writeKnowledgePackage(
            changed, expectedPreviewDigest: try XCTUnwrap(c.previewDigest), root: root, identity: identity)
        XCTAssertEqual(receipt.packageDigest, c.packageDigest)
    }

    // MARK: - §4 closure direction matrix

    func testClosureFollowsRelationDirection() throws {
        let (_, db) = try open("closure")
        try seedNode(db, nodeID: "n-a", kind: "fact", title: "A", body: "A body")
        try seedNode(db, nodeID: "n-b", kind: "conclusion", title: "B", body: "B body")
        try seedNode(db, nodeID: "n-c", kind: "explanation", title: "C", body: "C body")
        try seedNode(db, nodeID: "n-d", kind: "conclusion", title: "D", body: "D body")
        // A supports B ; D derived_from C
        try addEdge(db, from: "n-a", to: "n-b", kind: "supports")
        try addEdge(db, from: "n-d", to: "n-c", kind: "derived_from")

        let root = try knowledgeRoot()
        let identity = try publisherIdentity()

        // Selecting B: the supporter A is a required closure candidate.
        let pickB = try db.previewKnowledgePackage(request(seed: ["n-b"]), root: root, identity: identity)
        XCTAssertEqual(pickB.closure.required.map(\.nodeID), ["n-a"])
        XCTAssertTrue(pickB.closure.required[0].required)
        XCTAssertTrue(pickB.closure.optional.isEmpty)

        // Selecting A: B is only the "supported" node, an optional candidate.
        let pickA = try db.previewKnowledgePackage(request(seed: ["n-a"]), root: root, identity: identity)
        XCTAssertTrue(pickA.closure.required.isEmpty)
        XCTAssertEqual(pickA.closure.optional.map(\.nodeID), ["n-b"])

        // Selecting D: its basis C is required (derived_from runs from → to).
        let pickD = try db.previewKnowledgePackage(request(seed: ["n-d"]), root: root, identity: identity)
        XCTAssertEqual(pickD.closure.required.map(\.nodeID), ["n-c"])

        // Selecting C: the derived node D is optional.
        let pickC = try db.previewKnowledgePackage(request(seed: ["n-c"]), root: root, identity: identity)
        XCTAssertTrue(pickC.closure.required.isEmpty)
        XCTAssertEqual(pickC.closure.optional.map(\.nodeID), ["n-d"])

        // Including the required candidate removes it from the closure list and
        // turns the relation into an in_package one.
        let included = try db.previewKnowledgePackage(
            request(seed: ["n-b"], include: ["n-a"]), root: root, identity: identity)
        XCTAssertTrue(included.closure.required.isEmpty)
        XCTAssertEqual(included.boundaryCounts["in_package"], 1)
    }

    func testRelationsWithNeitherEndpointSelectedAreNeverExported() throws {
        let (_, db) = try open("unselected")
        try seedNode(db, nodeID: "n-solo", kind: "fact", title: "Solo", body: "solo body")
        try seedNode(db, nodeID: "n-e", kind: "fact", title: "E", body: "E body")
        try seedNode(db, nodeID: "n-f", kind: "fact", title: "F", body: "F body")
        try addEdge(db, from: "n-e", to: "n-f", kind: "derived_from")

        let root = try knowledgeRoot()
        let identity = try publisherIdentity()
        let preview = try db.previewKnowledgePackage(request(seed: ["n-solo"]), root: root, identity: identity)
        XCTAssertEqual(preview.relationCount, 0)
        XCTAssertEqual(preview.boundaryCounts["undisclosed_private"] ?? 0, 0)
        XCTAssertFalse(preview.hasUndisclosedRelations)

        let receipt = try db.writeKnowledgePackage(
            request(seed: ["n-solo"]), expectedPreviewDigest: try XCTUnwrap(preview.previewDigest),
            root: root, identity: identity)
        let doc = try verifiedDocument(receipt)
        XCTAssertTrue(doc.relations.isEmpty)
    }

    // MARK: - §5 boundary classification

    func testUndisclosedPrivateBoundaryIsDedupedAndWithheld() throws {
        let (_, db) = try open("boundary")
        try seedNode(db, nodeID: "n-visible", kind: "fact", title: "Visible", body: "visible body")
        try seedNode(db, nodeID: "n-private-one", kind: "fact", title: "P1", body: "p1")
        try seedNode(db, nodeID: "n-private-two", kind: "fact", title: "P2", body: "p2")
        // Two edges of the same kind to two different private nodes: they
        // collapse into one placeholder so the fan-out cannot be counted.
        try addEdge(db, from: "n-visible", to: "n-private-one", kind: "derived_from")
        try addEdge(db, from: "n-visible", to: "n-private-two", kind: "derived_from")

        let root = try knowledgeRoot()
        let identity = try publisherIdentity()
        let req = request(seed: ["n-visible"])
        let preview = try db.previewKnowledgePackage(req, root: root, identity: identity)
        XCTAssertEqual(preview.boundaryCounts["undisclosed_private"], 1)
        XCTAssertTrue(preview.hasUndisclosedRelations)

        let receipt = try db.writeKnowledgePackage(
            req, expectedPreviewDigest: try XCTUnwrap(preview.previewDigest), root: root, identity: identity)
        let doc = try verifiedDocument(receipt)
        XCTAssertEqual(doc.relations.count, 1)
        let relation = doc.relations[0]
        XCTAssertEqual(relation.boundary, "undisclosed_private")
        XCTAssertEqual(relation.kind, "derived_from")
        XCTAssertNotNil(relation.from)
        XCTAssertNil(relation.to)
        XCTAssertEqual(relation.unresolvedRole, "to")
        XCTAssertTrue(doc.manifest.withheld)

        let text = try packageText(receipt)
        XCTAssertFalse(text.contains("n-private-one"))
        XCTAssertFalse(text.contains("n-private-two"))
    }

    func testUnverifiableBoundaryUsesTheRequestedEdge() throws {
        let (_, db) = try open("unverifiable")
        try seedNode(db, nodeID: "n-visible", kind: "fact", title: "Visible", body: "visible body")
        try seedNode(db, nodeID: "n-private", kind: "fact", title: "P", body: "p")
        let seq = try addEdge(db, from: "n-visible", to: "n-private", kind: "supports")

        let root = try knowledgeRoot()
        let identity = try publisherIdentity()
        var req = request(seed: ["n-visible"])
        req.unverifiableEdgeSeqs = [seq]
        let preview = try db.previewKnowledgePackage(req, root: root, identity: identity)
        XCTAssertEqual(preview.boundaryCounts["unverifiable"], 1)
        XCTAssertEqual(preview.boundaryCounts["undisclosed_private"] ?? 0, 0)

        let receipt = try db.writeKnowledgePackage(
            req, expectedPreviewDigest: try XCTUnwrap(preview.previewDigest), root: root, identity: identity)
        let doc = try verifiedDocument(receipt)
        XCTAssertEqual(doc.relations.first?.boundary, "unverifiable")
        XCTAssertEqual(doc.relations.first?.unresolvedRole, "to")
    }

    // MARK: - §6 redaction

    func testBlockingFindingsStopPreviewAndWrite() throws {
        let (_, db) = try open("blocking")
        try seedNode(db, nodeID: "n-path", kind: "fact", title: "Path leak",
                     body: "see /" + "Users/someone/secret.md for details")
        try seedNode(db, nodeID: "n-ref", kind: "fact", title: "Local ref",
                     body: "derived from session:abc#t3 in the transcript")
        try seedNode(db, nodeID: "n-token", kind: "fact", title: "Token",
                     body: "use sk-abcdefghijklmnopqrstuvwxyz012345")
        try seedNode(db, nodeID: "n-winpath", kind: "fact", title: "Windows path",
                     body: "copied to C:\\Users\\bob\\notes.md by hand")

        let root = try knowledgeRoot()
        let identity = try publisherIdentity()

        for (node, rule) in [("n-path", "R1"), ("n-winpath", "R1"), ("n-ref", "R3"), ("n-token", "R4")] {
            let req = request(seed: [node])
            let preview = try db.previewKnowledgePackage(req, root: root, identity: identity)
            XCTAssertTrue(preview.blockers.contains { $0.rule == rule },
                          "\(node) must block on \(rule), got \(preview.blockers.map(\.rule))")
            XCTAssertNil(preview.previewDigest)
            XCTAssertFalse(preview.canConfirm)
            expectOperationError(
                try db.writeKnowledgePackage(req, expectedPreviewDigest: "anything", root: root, identity: identity),
                code: "KP-POLICY-001")
        }
        XCTAssertEqual(try db.count("kp_publications"), 0)
    }

    func testWarningNeedsAnExplicitPerItemWaiver() throws {
        let (_, db) = try open("warning")
        try seedNode(db, nodeID: "n-mail", kind: "fact", title: "Contact",
                     body: "write to someone@example.org for a copy")
        let root = try knowledgeRoot()
        let identity = try publisherIdentity()

        var req = request(seed: ["n-mail"])
        let blocked = try db.previewKnowledgePackage(req, root: root, identity: identity)
        XCTAssertTrue(blocked.blockers.isEmpty)
        XCTAssertEqual(blocked.warnings.map(\.rule), ["R5"])
        XCTAssertNil(blocked.previewDigest, "an unwaived warning keeps the preview unconfirmable")
        XCTAssertFalse(blocked.canConfirm)

        let key = "\(blocked.warnings[0].rule)@\(blocked.warnings[0].location)"
        req.waivedWarnings = [key]
        let waived = try db.previewKnowledgePackage(req, root: root, identity: identity)
        XCTAssertTrue(waived.warnings.isEmpty)
        XCTAssertEqual(waived.waivers, [key])
        XCTAssertTrue(waived.canConfirm)
        XCTAssertNotNil(waived.previewDigest)

        let receipt = try db.writeKnowledgePackage(
            req, expectedPreviewDigest: try XCTUnwrap(waived.previewDigest), root: root, identity: identity)
        _ = try verifiedDocument(receipt)
    }

    // MARK: - §9 policy inheritance

    func testUpstreamPolicyRestrictionsNarrowAndBlock() throws {
        let (_, db) = try open("policy")
        try seedNode(db, nodeID: "n-derived", kind: "conclusion", title: "Derived", body: "derived body")
        try seedUpstreamPackage(db, packageID: "kp:upstream-1", digest: "d1",
                                permissions: ["derive": false], linkLocalNode: "n-derived")

        let root = try knowledgeRoot()
        let identity = try publisherIdentity()
        // The caller may not widen the upstream restriction.
        var req = request(seed: ["n-derived"])
        req.permissions = ["derive": true]

        let preview = try db.previewKnowledgePackage(req, root: root, identity: identity)
        XCTAssertFalse(preview.permissions["derive"] ?? true)
        XCTAssertTrue(preview.inheritedRestrictions.contains {
            $0.restriction == "derive" && $0.value == false
        })
        XCTAssertTrue(preview.blockers.contains { $0.rule == "G6" },
                      "derive=false upstream must block republication: \(preview.blockers.map(\.rule))")
        XCTAssertNil(preview.previewDigest)
        expectOperationError(
            try db.writeKnowledgePackage(req, expectedPreviewDigest: "x", root: root, identity: identity),
            code: "KP-POLICY-001")
    }

    func testUpstreamRedistributionDenialBlocksRepublishing() throws {
        let (_, db) = try open("g11")
        try seedNode(db, nodeID: "n-shared", kind: "fact", title: "Shared", body: "shared body")
        try seedUpstreamPackage(db, packageID: "kp:upstream-2", digest: "d2",
                                permissions: ["redistribute": false, "derive": true],
                                linkLocalNode: "n-shared")
        let root = try knowledgeRoot()
        let identity = try publisherIdentity()
        let req = request(seed: ["n-shared"])
        let preview = try db.previewKnowledgePackage(req, root: root, identity: identity)
        XCTAssertTrue(preview.blockers.contains { $0.rule == "G11" },
                      "redistribute=false upstream must block G11: \(preview.blockers.map(\.rule))")
        XCTAssertNil(preview.previewDigest)
    }

    func testMissingUpstreamPolicyFailsClosedUnlessDeclared() throws {
        let (_, db) = try open("missing-policy")
        try seedNode(db, nodeID: "n-orphan", kind: "fact", title: "Orphan", body: "orphan body")
        try seedUpstreamPackage(db, packageID: "kp:upstream-3", digest: "d3",
                                permissions: nil, linkLocalNode: "n-orphan")
        let root = try knowledgeRoot()
        let identity = try publisherIdentity()

        let req = request(seed: ["n-orphan"])
        expectOperationError(
            try db.previewKnowledgePackage(req, root: root, identity: identity),
            code: "KP-POLICY-001")

        // Acknowledging the gap without a full declaration is still refused:
        // the defaults are not a declaration.
        var partial = req
        partial.acknowledgeMissingUpstreamPolicy = true
        partial.permissions = ["use": true]
        expectOperationError(
            try db.previewKnowledgePackage(partial, root: root, identity: identity),
            code: "KP-POLICY-001")

        // The explicit 9-key declaration replaces the missing record; the
        // preview flags the declaration as unverified and each false key is
        // recorded as a restriction.
        var declared = req
        declared.acknowledgeMissingUpstreamPolicy = true
        declared.permissions = [
            "discover": true, "read": true, "use": false, "cite": true,
            "derive": false, "redistribute": false, "commercial_use": false,
            "external_model_processing": false, "model_training": false
        ]
        let preview = try db.previewKnowledgePackage(declared, root: root, identity: identity)
        XCTAssertTrue(preview.permissionsUnverified)
        XCTAssertEqual(preview.permissions["use"], false)
        XCTAssertEqual(preview.permissions["read"], true)
        XCTAssertTrue(preview.inheritedRestrictions.contains { $0.restriction == "use" })
        XCTAssertTrue(preview.blockers.isEmpty)
        XCTAssertTrue(preview.canConfirm)

        // A declaration that denies reading cannot become a package:
        // the validator refuses it (KP-POLICY-003).
        var deniesRead = declared
        deniesRead.permissions?["read"] = false
        expectOperationError(
            try db.previewKnowledgePackage(deniesRead, root: root, identity: identity),
            code: "KP-POLICY-003")
    }

    // MARK: - §7/§8 sources, attachments, retractions

    func testTextAttachmentIsScannedAndBinaryNeedsAPerItemWaiver() throws {
        let (_, db) = try open("attachments")
        let textNoteID = try seedNode(db, nodeID: "n-text-att", kind: "fact",
                                      title: "Text attachment", body: "fact with text file")
        let textObject = try db.ensureObject(Data("plain attachment text\n".utf8))
        try addSource(db, noteID: textNoteID, kind: "object", ref: textObject)

        let binaryNoteID = try seedNode(db, nodeID: "n-bin-att", kind: "fact",
                                        title: "Binary attachment", body: "fact with binary file")
        let binaryObject = try db.ensureObject(Data([0xFF, 0xFE, 0x00, 0x01, 0x02]))
        try addSource(db, noteID: binaryNoteID, kind: "object", ref: binaryObject)

        let root = try knowledgeRoot()
        let identity = try publisherIdentity()

        // Text attachment: scanned, no waiver.
        let textPreview = try db.previewKnowledgePackage(
            request(seed: ["n-text-att"]), root: root, identity: identity)
        XCTAssertTrue(textPreview.blockers.isEmpty)
        XCTAssertEqual(textPreview.attachmentCount, 1)
        let textReceipt = try db.writeKnowledgePackage(
            request(seed: ["n-text-att"]), expectedPreviewDigest: try XCTUnwrap(textPreview.previewDigest),
            root: root, identity: identity)
        let textDoc = try verifiedDocument(textReceipt)
        XCTAssertEqual(textDoc.attachmentPaths.count, 1)
        XCTAssertEqual(textDoc.attachmentScan, "scanned")
        XCTAssertEqual(textDoc.evidence.first?.attachmentScan, "scanned")

        // Binary attachment: default blocked.
        let binaryReq = request(seed: ["n-bin-att"])
        let blocked = try db.previewKnowledgePackage(binaryReq, root: root, identity: identity)
        XCTAssertTrue(blocked.blockers.contains { $0.rule == "R9" })
        XCTAssertNil(blocked.previewDigest)

        // Per-item explicit waiver: exported, but named `unscanned_waived`.
        var waivedReq = binaryReq
        waivedReq.waivedUnscannedAttachments = [binaryObject]
        let waived = try db.previewKnowledgePackage(waivedReq, root: root, identity: identity)
        XCTAssertTrue(waived.blockers.isEmpty)
        XCTAssertFalse(waived.warnings.contains { $0.rule == "R9" })
        XCTAssertTrue(waived.waivers.contains { $0.hasPrefix("attachment:attachments/") },
                      "the exception must be visible in the preview: \(waived.waivers)")
        let waivedReceipt = try db.writeKnowledgePackage(
            waivedReq, expectedPreviewDigest: try XCTUnwrap(waived.previewDigest), root: root, identity: identity)
        let waivedDoc = try verifiedDocument(waivedReceipt)
        XCTAssertEqual(waivedDoc.attachmentScan, "unscanned_waived")
        XCTAssertEqual(waivedDoc.evidence.first?.attachmentScan, "unscanned_waived")
    }

    func testDigestAndRoomBriefAreNeverExported() throws {
        let (_, db) = try open("excluded")
        try seedNode(db, nodeID: "n-digest", kind: "digest", title: "Digest", body: "digest body")
        try seedNode(db, nodeID: "n-fact", kind: "fact", title: "Fact", body: "fact body")
        let root = try knowledgeRoot()
        let identity = try publisherIdentity()

        // A selection of only excluded kinds cannot produce a package.
        expectOperationError(
            try db.previewKnowledgePackage(request(seed: ["n-digest"]), root: root, identity: identity),
            code: "KP-SCHEMA-001")

        // Mixed selection: the digest is listed as excluded, never packaged.
        let preview = try db.previewKnowledgePackage(
            request(seed: ["n-fact", "n-digest"]), root: root, identity: identity)
        XCTAssertEqual(preview.closure.excluded, ["n-digest"])
        XCTAssertEqual(preview.nodeIDs.count, 1)
    }

    func testTopicSubtreeSelectionFollowsPartOfEdges() throws {
        let (_, db) = try open("topic")
        try seedNode(db, nodeID: "n-root-topic", kind: "topic", title: "Root", body: "root topic")
        try seedNode(db, nodeID: "n-child", kind: "explanation", title: "Child", body: "child node")
        try seedNode(db, nodeID: "n-other", kind: "fact", title: "Other", body: "unrelated")
        try addEdge(db, from: "n-child", to: "n-root-topic", kind: "part_of")
        try addEdge(db, from: "n-other", to: "n-root-topic", kind: "same_topic")

        let root = try knowledgeRoot()
        let identity = try publisherIdentity()
        let req = KnowledgePublishRequest(
            topicRootNodeID: "n-root-topic", packageName: "alpha-package",
            title: "Topic package", summary: "topic subtree",
            createdAt: "2027-01-02T00:00:00Z")
        let preview = try db.previewKnowledgePackage(req, root: root, identity: identity)
        XCTAssertEqual(preview.nodeIDs.count, 2, "root + part_of child, not same_topic siblings")
        XCTAssertTrue(preview.closure.seed.contains("n-root-topic"))
        XCTAssertTrue(preview.closure.seed.contains("n-child"))
        XCTAssertFalse(preview.closure.seed.contains("n-other"))
    }

    func testRetractedNodesAreRecordedInsteadOfExported() throws {
        let (_, db) = try open("retract")
        try seedNode(db, nodeID: "n-keep", kind: "fact", title: "Keep", body: "keep body")
        try seedNode(db, nodeID: "n-retract", kind: "fact", title: "Retract", body: "retract body",
                     revision: 3)
        let root = try knowledgeRoot()
        let identity = try publisherIdentity()

        var req = request(seed: ["n-keep", "n-retract"], version: "1.1.0")
        req.retractLocalNodeIDs = ["n-retract"]
        let preview = try db.previewKnowledgePackage(req, root: root, identity: identity)
        XCTAssertEqual(preview.nodeIDs.count, 1)

        let receipt = try db.writeKnowledgePackage(
            req, expectedPreviewDigest: try XCTUnwrap(preview.previewDigest), root: root, identity: identity)
        let doc = try verifiedDocument(receipt)
        XCTAssertEqual(doc.nodes.count, 1)
        let retracted = try XCTUnwrap(doc.manifest.retractedNodes.first)
        XCTAssertEqual(retracted.lastRevision, 3)
        XCTAssertEqual(
            retracted.nodeId,
            KPDigest.publishedNodeID(lineageID: preview.packageLineageID, localNodeID: "n-retract"))
    }

    // MARK: - lineage identity (R7)

    func testLineageIsStablePerNameAndSeparatesDifferentNames() throws {
        let (_, db) = try open("lineage")
        try seedNode(db, nodeID: "n-stable", kind: "fact", title: "Stable", body: "stable body")
        let root = try knowledgeRoot()
        let identity = try publisherIdentity()

        let first = try db.previewKnowledgePackage(
            request(seed: ["n-stable"], name: "alpha-package", version: "1.0.0"),
            root: root, identity: identity)
        let second = try db.previewKnowledgePackage(
            request(seed: ["n-stable"], name: "alpha-package", version: "1.1.0"),
            root: root, identity: identity)
        XCTAssertEqual(first.packageLineageID, second.packageLineageID)
        XCTAssertEqual(first.nodeIDs, second.nodeIDs, "the same node keeps its package id across releases")
        XCTAssertNil(first.previousPackageID)

        let other = try db.previewKnowledgePackage(
            request(seed: ["n-stable"], name: "beta-package", version: "1.0.0"),
            root: root, identity: identity)
        XCTAssertNotEqual(other.packageLineageID, first.packageLineageID)
        XCTAssertNotEqual(other.nodeIDs, first.nodeIDs,
                          "a different lineage must not be linkable to the same node")

        // After writing the first release, the next preview of the lineage
        // names it as `supersedes`.
        let receipt = try db.writeKnowledgePackage(
            request(seed: ["n-stable"], name: "alpha-package", version: "1.0.0"),
            expectedPreviewDigest: try XCTUnwrap(first.previewDigest), root: root, identity: identity)
        let third = try db.previewKnowledgePackage(
            request(seed: ["n-stable"], name: "alpha-package", version: "1.1.0"),
            root: root, identity: identity)
        XCTAssertEqual(third.previousPackageID, receipt.packageID)
        XCTAssertEqual(third.packageLineageID, first.packageLineageID)
    }

    // MARK: - v76 schema (ledger erratum: design alias v75)

    func testSchemaV76CarriesKpTablesAndAcceptsPackageSourceKind() throws {
        let (_, db) = try open("schema")
        XCTAssertEqual(try db.schemaVersion(), 76)
        XCTAssertEqual(try db.count("kp_publications"), 0)
        XCTAssertEqual(try db.count("kp_packages"), 0)

        let noteID = try seedNode(db, nodeID: "n-schema", kind: "fact", title: "Schema", body: "body")
        // v76 rebuilds note_sources so `package` is an allowed source_kind.
        try addSource(db, noteID: noteID, kind: "package", ref: "pkg:deadbeef#node@1")

        let stmt = try db.prepare("PRAGMA foreign_key_check;")
        defer { sqlite3_finalize(stmt) }
        XCTAssertFalse(try db.stepRowOrDone(stmt), "foreign_key_check must be clean after v76")
    }

    // MARK: - v76 on a real v75 store (the runMigrations path, not a one-shot create)

    /// A store that reached 75 through the steps that authored it, then opened
    /// through `runMigrations()` as every IS read does. The v76 rebuild drops
    /// `note_sources` inside its transaction; SQLite re-parses every view when
    /// a table is renamed, and on SQLite 3.45 (ubuntu-24.04) the re-parse of
    /// `note_inbox` over the momentarily missing table fails with
    /// `error in view note_inbox: no such table: main.note_sources` — CI run
    /// 53341277463 failed exactly there in the Linux server smoke. The upgrade
    /// must keep the view, its SQL, the rows and the inbox answers intact.
    func testRunMigrationsUpgradesV75StoreKeepingNoteInboxAndRows() throws {
        let url = tempURL("v75-upgrade")
        defer { cleanup(url) }

        let (noteID, viewSQLBefore) = try {
            let old = try ESISDatabase(url: url)
            defer { old.close() }
            try old.createCurrentSchemaV69()
            try old.applyRefinementSchemaV70()
            try old.applyRefinementKnowledgeSchemaV71()
            try old.applyRefinementVersionsSchemaV72()
            try old.applyRefinementInboxSchemaV73()
            try old.applyKnowledgeStructureSchemaV74()
            try old.applySourceGuardSchemaV75()
            XCTAssertEqual(try old.schemaVersion(), 75)

            // One refined turn and one unrefined turn in the same room: the
            // inbox view joins note_sources to tell them apart.
            _ = try old.execBinding("""
            INSERT INTO spaces(space_id, title, title_source, kind, created_at)
            VALUES('room-1','房间','user','project','2027-01-01T00:00:00Z');
            """) { _ in }
            for turn in [1, 2] {
                _ = try old.execBinding("""
                INSERT INTO space_turns(session_id, turn_index, space_id, assigned_by, assigned_at)
                VALUES('s1', ?, 'room-1', 'content', '2027-01-01T00:00:00Z');
                """) { st in try old.bind(st, 1, Int64(turn)) }
            }
            let noteID = try seedNode(old, nodeID: "n-v75", kind: "fact",
                                      title: "v75 note", body: "body")
            try addSource(old, noteID: noteID, kind: "turn", ref: "session:s1#t1", quote: "第一轮原话")
            return (noteID, try singleText(old, "SELECT sql FROM sqlite_master WHERE type='view' AND name='note_inbox';"))
        }()
        XCTAssertFalse(viewSQLBefore.isEmpty, "v74 must have created the note_inbox view")

        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.runMigrations()
        XCTAssertEqual(try db.schemaVersion(), 76)

        // The rebuild keeps the rows and the exact view definition.
        XCTAssertEqual(try db.count("note_sources"), 1)
        XCTAssertEqual(
            try singleText(db, "SELECT quote FROM note_sources WHERE note_id='\(noteID)' AND source_kind='turn';"),
            "第一轮原话")
        XCTAssertEqual(
            try singleText(db, "SELECT sql FROM sqlite_master WHERE type='view' AND name='note_inbox';"),
            viewSQLBefore, "the dependent view is restored verbatim, not redefined")

        // The view still answers: turn 1 is refined (it carries a source),
        // turn 2 is not.
        let inbox = try db.refinementInbox()
        XCTAssertEqual(inbox.map(\.sessionID), ["s1"])
        XCTAssertEqual(inbox.map(\.turnIndex), [2])
        let rooms = try db.refinementRooms()
        XCTAssertEqual(rooms.first?.turns, 2)
        XCTAssertEqual(rooms.first?.unrefined, 1)

        // The new source kind is accepted, an unknown one is still refused.
        try addSource(db, noteID: noteID, kind: "package", ref: "pkg:deadbeef#node@1")
        XCTAssertEqual(try db.count("note_sources"), 2)
        XCTAssertThrowsError(
            try addSource(db, noteID: noteID, kind: "bogus", ref: "x"),
            "the rebuilt CHECK must still constrain source_kind")

        // The real IS read path (what /v1/vericarry/search runs) must answer.
        let loop = InformationLoop(database: db)
        _ = try loop.resolve(.init(sessionID: "s1", query: "v75", includeChat: false, limit: 5))

        let fk = try db.prepare("PRAGMA foreign_key_check;")
        defer { sqlite3_finalize(fk) }
        XCTAssertFalse(try db.stepRowOrDone(fk), "foreign_key_check must be clean after the upgrade")
        XCTAssertTrue(try db.integrityCheck())
    }

    private func singleText(_ db: ESISDatabase, _ sql: String) throws -> String {
        let stmt = try db.prepare(sql)
        defer { sqlite3_finalize(stmt) }
        guard try db.stepRowOrDone(stmt) else { return "" }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
    }

    /// The dependent scan is identifier-bound: the temp table and index names
    /// also contain `note_sources` and must not be mistaken for the table.
    func testSchemaDependentsMatchWholeIdentifiersOnly() {
        XCTAssertTrue(ESISDatabase.schemaSQL(
            "CREATE VIEW note_inbox AS SELECT 1 FROM note_sources ns",
            mentions: "note_sources"))
        XCTAssertTrue(ESISDatabase.schemaSQL(
            "CREATE TRIGGER t AFTER INSERT ON note_sources BEGIN SELECT 1; END",
            mentions: "note_sources"))
        XCTAssertFalse(ESISDatabase.schemaSQL(
            "CREATE TABLE note_sources_v75(note_id TEXT)",
            mentions: "note_sources"))
        XCTAssertFalse(ESISDatabase.schemaSQL(
            "CREATE INDEX idx_note_sources_ref ON other(source_kind, source_ref)",
            mentions: "note_sources"))
        XCTAssertFalse(ESISDatabase.schemaSQL(
            "CREATE VIEW other AS SELECT 1 FROM note_sources_archive",
            mentions: "note_sources"))
    }
}
