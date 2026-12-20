import Dispatch
import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Root settlement and dependency suite: information-demand cache identity and
/// failure propagation, registered root identity/symlink rules, tail-window text
/// sniffing, index-only source scope and invalidation of removed/changed inputs.
final class ESISRootDependencyTests: ESISDatabaseTestCase {

    func testIndexOnlyCarriedContentDistinguishesMissingStaleAndSymlinkedSources() throws {
        let (url, db) = try open("index-only-carried-source-errors")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-carried-source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            db.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }

        let file = root.appendingPathComponent("source.txt")
        try Data("original bytes".utf8).write(to: file)
        let report = try db.settleWorkRootContents(
            rootID: "carried-source", rootURL: root, carryText: false)
        XCTAssertTrue(report.indexOnly)

        // A genuinely gone source remains a missing result.
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(try db.carriedFileContent(
            rootID: "carried-source", relativePath: "source.txt"))

        // A present but changed source is stale, not indistinguishable from
        // a missing inventory row.
        try Data("changed bytes".utf8).write(to: file)
        XCTAssertThrowsError(try db.carriedFileContent(
            rootID: "carried-source", relativePath: "source.txt")) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .staleExternalSource(let rootID, let relativePath) = databaseError else {
                return XCTFail("expected a typed stale-source error, got: \(error)")
            }
            XCTAssertEqual(rootID, "carried-source")
            XCTAssertEqual(relativePath, "source.txt")
        }

        // A symlinked leaf is a verification failure and must not be reported
        // as FILE_NOT_SETTLED by the HTTP layer.
        let outside = root.deletingLastPathComponent()
            .appendingPathComponent("vericarry-carried-outside-\(UUID().uuidString).txt")
        try Data("outside bytes".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        XCTAssertThrowsError(try db.carriedFileContent(
            rootID: "carried-source", relativePath: "source.txt")) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .sql(let detail) = databaseError else {
                return XCTFail("expected a path-verification error, got: \(error)")
            }
            XCTAssertTrue(detail.contains("symlinked"), detail)
        }
    }

    func testIndexOnlyCarriedOversizedTailUsesBoundedTailWindow() throws {
        let databaseURL = tempURL("index-only-carried-tail")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-index-only-carried-tail-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let fileURL = rootURL.appendingPathComponent("source.txt")
        let source = Data(repeating: 0x78, count: 2 * 1024 * 1024)
            + Data("\nneedle in tail\n".utf8)
        try source.write(to: fileURL)
        defer { try? fm.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        let report = try db.settleWorkRootContents(
            rootID: "index-only-carried-tail-root", rootURL: rootURL,
            fileByteCap: 128, tailBytes: 256, maxTotalBytesRead: 512,
            carryText: false)
        XCTAssertTrue(report.indexOnly)
        XCTAssertEqual(report.entityBytesRead, 256)

        let carried = try XCTUnwrap(db.carriedFileContent(
            rootID: "index-only-carried-tail-root", relativePath: "source.txt"))
        XCTAssertNil(carried.objectID)
        XCTAssertEqual(carried.content, Data("needle in tail\n".utf8))
    }

    func testInformationDemandCacheIdentityIncludesResultLimit() throws {
        let databaseURL = tempURL("demand-limit")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-demand-limit-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: rootURL) }

        try Data("needle first\n".utf8)
            .write(to: rootURL.appendingPathComponent("a.txt"))
        try Data("needle second\n".utf8)
            .write(to: rootURL.appendingPathComponent("b.txt"))

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(rootID: "limit-root", rootURL: rootURL)

        let one = try db.executeInformationDemand(
            query: "needle", rootID: "limit-root", limit: 1)
        XCTAssertEqual(one.hits.count, 1)
        XCTAssertFalse(one.reused)

        let two = try db.executeInformationDemand(
            query: "needle", rootID: "limit-root", limit: 2)
        XCTAssertEqual(two.hits.count, 2)
        XCTAssertNotEqual(two.demandID, one.demandID)
        XCTAssertFalse(two.reused)

        let twoAgain = try db.executeInformationDemand(
            query: "needle", rootID: "limit-root", limit: 2)
        XCTAssertTrue(twoAgain.reused)
        XCTAssertEqual(twoAgain.hits, two.hits)
    }

    func testInformationDemandCacheIdentityIncludesRequestedRootScope() throws {
        let databaseURL = tempURL("demand-root-scope")
        let rootA = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-demand-root-a-\(UUID().uuidString)", isDirectory: true)
        let rootB = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-demand-root-b-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootA, withIntermediateDirectories: true)
        try fm.createDirectory(at: rootB, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: rootA)
            try? fm.removeItem(at: rootB)
        }

        // Binary files create filename-index rows but no settled text-content rows.
        try Data([0xFF, 0xFE]).write(to: rootA.appendingPathComponent("needle-alpha.bin"))
        try Data([0xFF, 0xFE]).write(to: rootB.appendingPathComponent("needle-beta.bin"))

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(rootID: "root-a", rootURL: rootA)
        _ = try db.settleWorkRootContents(rootID: "root-b", rootURL: rootB)

        let a = try db.executeInformationDemand(
            query: "needle", rootID: "root-a", limit: 10)
        XCTAssertEqual(a.hits.map(\.relativePath), ["needle-alpha.bin"])

        let b = try db.executeInformationDemand(
            query: "needle", rootID: "root-b", limit: 10)
        XCTAssertEqual(b.hits.map(\.relativePath), ["needle-beta.bin"])
        XCTAssertNotEqual(a.demandID, b.demandID)
        XCTAssertFalse(b.reused)
    }


    func testRootIdentityContentProofPreservesSQLiteExecutionFailure() throws {
        let databaseURL = tempURL("root-proof-sqlite-error")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-root-proof-error-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try Data("identity proof token".utf8).write(to: rootURL.appendingPathComponent("source.txt"))
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(
            rootID: "root-proof-error", rootURL: rootURL, carryText: false)

        // Force the ordinary locator check into the content-proof fallback.
        // The proof read then fails with a real typed carrier-error value.
        db.rootDirectoryIdentityProbeForTesting = { _ in
            throw ESISDatabase.DatabaseError.rootLocatorUnusable(
                rootID: "root-proof-error", detail: "injected identity gap")
        }
        db.beforeRootIdentityProofForTesting = {
            throw ESISDatabase.DatabaseError.executionFailure(
                primary: SQLITE_BUSY, extended: SQLITE_BUSY,
                message: "injected root identity proof read failure")
        }

        XCTAssertThrowsError(try db.executeInformationDemand(
            query: "identity proof token", rootID: "root-proof-error", limit: 10)) { error in
                guard let databaseError = error as? ESISDatabase.DatabaseError,
                      case .executionFailure(let primary, let extended, _) = databaseError else {
                    return XCTFail("expected the proof's typed SQLite failure, got: \(error)")
                }
                XCTAssertEqual(primary, SQLITE_BUSY)
                XCTAssertEqual(extended, SQLITE_BUSY)
            }
        XCTAssertEqual(try db.count("retrieval_settlements"), 0,
                       "a failed identity proof must not publish a partial retrieval")
    }


    func testRegisteredRootReconcilePropagatesSQLiteExecutionFailure() throws {
        let databaseURL = tempURL("registered-root-reconcile-sqlite-error")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-reconcile-sqlite-error-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let fileURL = rootURL.appendingPathComponent("source.txt")
        try Data("original inventory".utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(
            rootID: "reconcile-error-root", rootURL: rootURL, carryText: false)
        let originalDigest = try XCTUnwrap(
            db.externalFileDigest(rootID: "reconcile-error-root", relativePath: "source.txt"))

        try Data("changed inventory".utf8).write(to: fileURL)
        try rawExec(databaseURL, """
        CREATE TRIGGER reject_file_content_update
        BEFORE UPDATE ON file_contents
        BEGIN
            SELECT RAISE(ABORT, 'forced file-content update failure');
        END;
        """)

        XCTAssertThrowsError(try db.reconcileRegisteredRoots(
            category: "work", minAgeSeconds: 0, carryText: false)) { error in
                guard let databaseError = error as? ESISDatabase.DatabaseError,
                      case .executionFailure(let primary, _, _) = databaseError else {
                    return XCTFail("expected reconciliation's typed SQLite failure, got: \(error)")
                }
                XCTAssertEqual(primary, SQLITE_CONSTRAINT)
            }
        XCTAssertEqual(
            try db.externalFileDigest(rootID: "reconcile-error-root", relativePath: "source.txt"),
            originalDigest,
            "the failed root transaction must preserve the previous inventory digest")
        XCTAssertEqual(
            try db.listExternalFiles(rootID: "reconcile-error-root").first?.status,
            "present")
    }

    func testRootSettlementDoesNotInferDeletionOfUnavailableNonTextFiles() throws {
        let databaseURL = tempURL("missing-nontext")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-missing-nontext-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let fileURL = rootURL.appendingPathComponent("binary.dat")
        try Data([0xFF, 0xFE]).write(to: fileURL)
        defer { try? fm.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()

        _ = try db.settleWorkRootContents(rootID: "nontext-root", rootURL: rootURL)
        let present = try db.listExternalFiles(rootID: "nontext-root")
        XCTAssertEqual(present.first(where: { $0.relativePath == "binary.dat" })?.status, "present")
        XCTAssertEqual(try db.count("file_contents"), 0)

        try fm.removeItem(at: fileURL)
        let report = try db.settleWorkRootContents(rootID: "nontext-root", rootURL: rootURL)
        XCTAssertEqual(report.removed, 0)
        let afterRemoval = try db.listExternalFiles(rootID: "nontext-root")
        XCTAssertEqual(
            afterRemoval.first(where: { $0.relativePath == "binary.dat" })?.status,
            "present")
    }

    func testRegisteredRootRefusesRootDirectoryReplacementWithSymlink() throws {
        let databaseURL = tempURL("symlink-root-replacement")
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-root-replacement-\(UUID().uuidString)", isDirectory: true)
        let rootURL = parent.appendingPathComponent("registered-root", isDirectory: true)
        let movedRoot = parent.appendingPathComponent("original-root", isDirectory: true)
        let externalRoot = parent.appendingPathComponent("external-root", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalRoot, withIntermediateDirectories: true)
        let original = Data("same settled bytes".utf8)
        try original.write(to: rootURL.appendingPathComponent("source.txt"))
        try original.write(to: externalRoot.appendingPathComponent("source.txt"))
        defer { try? fm.removeItem(at: parent) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(
            rootID: "root-identity", rootURL: rootURL, carryText: false)

        try fm.moveItem(at: rootURL, to: movedRoot)
        try fm.createSymbolicLink(at: rootURL, withDestinationURL: externalRoot)

        XCTAssertThrowsError(
            try db.searchSettledContent(
                query: "same settled bytes", rootID: "root-identity", limit: 10),
            "a registered root replaced by a symlink must not redirect retrieval")
        XCTAssertThrowsError(
            try db.settleWorkRootContents(
                rootID: "root-identity", rootURL: rootURL, carryText: false),
            "a rootID must not silently rebind to the symlink target")
        XCTAssertEqual(try db.count("file_contents"), 1)
        XCTAssertEqual(
            try db.listExternalFiles(rootID: "root-identity")
                .first(where: { $0.relativePath == "source.txt" })?.status,
            "present")
    }

    func testRegisteredRootRefusesSymlinkedSourceForRetrievalAndSettlement() throws {
        let databaseURL = tempURL("symlink-source")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-symlink-root-\(UUID().uuidString)", isDirectory: true)
        let outsideURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-symlink-outside-\(UUID().uuidString).txt")
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let sourceURL = rootURL.appendingPathComponent("source.txt")
        let original = Data("unique protected source token".utf8)
        try original.write(to: sourceURL)
        try original.write(to: outsideURL)
        defer {
            try? fm.removeItem(at: rootURL)
            try? fm.removeItem(at: outsideURL)
        }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(
            rootID: "symlink-source-root", rootURL: rootURL, carryText: false)

        try fm.removeItem(at: sourceURL)
        try fm.createSymbolicLink(at: sourceURL, withDestinationURL: outsideURL)

        XCTAssertThrowsError(
            try db.searchSettledContent(
                query: "unique protected source token",
                rootID: "symlink-source-root", limit: 10),
            "a settled locator replaced by a symlink must not be read")
        XCTAssertThrowsError(
            try db.settleWorkRootContents(
                rootID: "symlink-source-root", rootURL: rootURL, carryText: false),
            "a root scan containing a symlink must abort rather than follow it")

        XCTAssertEqual(try db.count("file_contents"), 1)
        XCTAssertEqual(
            try db.listExternalFiles(rootID: "symlink-source-root")
                .first(where: { $0.relativePath == "source.txt" })?.status,
            "present",
            "the failed scan must preserve the previous settled inventory")
        XCTAssertEqual(try db.count("retrieval_settlements"), 0)
    }


    func testInformationDemandCacheReadPreservesSQLiteExecutionFailure() throws {
        let databaseURL = tempURL("demand-cache-sqlite-error")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-demand-cache-error-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try Data("cache read token".utf8).write(to: rootURL.appendingPathComponent("source.txt"))
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(rootID: "cache-error-root", rootURL: rootURL)

        let first = try db.executeInformationDemand(
            query: "cache read token", rootID: "cache-error-root", limit: 10)
        XCTAssertEqual(first.hits.count, 1)
        XCTAssertFalse(first.reused)
        XCTAssertEqual(try db.count("retrieval_settlements"), 1)

        db.beforeDemandCacheObjectReadForTesting = { _ in
            throw ESISDatabase.DatabaseError.executionFailure(
                primary: SQLITE_BUSY, extended: SQLITE_BUSY,
                message: "injected retrieval cache read failure")
        }
        XCTAssertThrowsError(try db.executeInformationDemand(
            query: "cache read token", rootID: "cache-error-root", limit: 10)) { error in
                guard let databaseError = error as? ESISDatabase.DatabaseError,
                      case .executionFailure(let primary, let extended, _) = databaseError else {
                    return XCTFail("expected the cache read's typed SQLite failure, got: \(error)")
                }
                XCTAssertEqual(primary, SQLITE_BUSY)
                XCTAssertEqual(extended, SQLITE_BUSY)
            }
        XCTAssertEqual(try db.count("retrieval_settlements"), 1,
                       "a failed cache read must not append or replace a retrieval")
    }

    func testIndexOnlySearchBoundsChangedSourceReadToIndexedSize() throws {
        let databaseURL = tempURL("index-only-growth-bound")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-index-only-growth-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let fileURL = rootURL.appendingPathComponent("source.txt")
        try Data("bounded source token".utf8).write(to: fileURL)
        defer { try? fm.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(
            rootID: "bounded-growth-root", rootURL: rootURL,
            fileByteCap: 128, carryText: false)
        XCTAssertEqual(try db.count("file_contents"), 1)

        // Grow the locator after settlement. The search must compare its
        // current stat size with the committed index size and refuse before
        // reading the newly-grown source into memory.
        try Data(repeating: 0x78, count: 4 * 1024 * 1024).write(to: fileURL)
        XCTAssertTrue(try db.searchSettledContent(
            query: "bounded source token", rootID: "bounded-growth-root", limit: 10).isEmpty)
        XCTAssertThrowsError(try db.executeInformationDemand(
            query: "bounded source token", rootID: "bounded-growth-root", limit: 10))
        XCTAssertEqual(
            try db.count("retrieval_settlements"), 0,
            "a changed oversized source must not create a partial retrieval settlement")
    }

    func testIndexOnlyOversizedTailIsSearchableWithoutReadingWholeSource() throws {
        let databaseURL = tempURL("index-only-tail")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-index-only-tail-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let fileURL = rootURL.appendingPathComponent("source.txt")
        let source = Data(repeating: 0x78, count: 2 * 1024 * 1024)
            + Data("\nneedle in tail\n".utf8)
        try source.write(to: fileURL)
        defer { try? fm.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        let report = try db.settleWorkRootContents(
            rootID: "index-only-tail-root", rootURL: rootURL,
            fileByteCap: 128, tailBytes: 256, maxTotalBytesRead: 512,
            carryText: false)
        XCTAssertTrue(report.indexOnly)
        XCTAssertEqual(report.entityBytesRead, 256)
        XCTAssertEqual(report.bytesAddressed, 0)
        XCTAssertEqual(try db.count("file_contents"), 1)

        let hits = try db.searchSettledContent(
            query: "needle", rootID: "index-only-tail-root", limit: 10)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.lineNo, 1)

        let demand = try db.executeInformationDemand(
            query: "needle", rootID: "index-only-tail-root", limit: 10)
        XCTAssertEqual(demand.hits.count, 1)
        XCTAssertFalse(demand.reused)
        let demandAgain = try db.executeInformationDemand(
            query: "needle", rootID: "index-only-tail-root", limit: 10)
        XCTAssertTrue(demandAgain.reused)
        XCTAssertEqual(demandAgain.hits, demand.hits)

        // A shrink that remains larger than the tail window must fail closed
        // as a stale locator, not attempt an unbounded full-source read.
        let settledRow = try XCTUnwrap(
            db.settledFileRows(rootID: "index-only-tail-root").first)
        try Data(repeating: 0x79, count: 1 * 1024 * 1024).write(to: fileURL)
        XCTAssertThrowsError(try db.searchableFileText(settledRow)) { error in
            XCTAssertEqual(
                error as? ESISDatabase.DatabaseError,
                .staleExternalSource(rootID: "index-only-tail-root", relativePath: "source.txt"))
        }
    }

    func testCarriedOversizedTailDigestIsVerifiedAndSearchable() throws {
        let databaseURL = tempURL("carried-tail")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-carried-tail-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let fileURL = rootURL.appendingPathComponent("source.txt")
        let source = Data(repeating: 0x78, count: 2 * 1024 * 1024)
            + Data("\nneedle in tail\n".utf8)
        try source.write(to: fileURL)
        defer { try? fm.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        let report = try db.settleWorkRootContents(
            rootID: "carried-tail-root", rootURL: rootURL,
            fileByteCap: 128, tailBytes: 256, maxTotalBytesRead: 512,
            carryText: true)
        XCTAssertFalse(report.indexOnly)
        XCTAssertEqual(report.entityBytesRead, 256)
        XCTAssertGreaterThan(report.bytesAddressed, 0)
        XCTAssertEqual(
            try db.carriedFileContent(rootID: "carried-tail-root", relativePath: "source.txt")?.content,
            Data("needle in tail\n".utf8))

        let hits = try db.searchSettledContent(
            query: "needle", rootID: "carried-tail-root", limit: 10)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.lineNo, 1)
    }

    /// Files over `fileByteCap` read only the tail window, so whole-file UTF-8 checking never runs;
    /// header sniffing is all that can prove "not text" there. Real case: two work roots
    /// held six ~90MB PDFs settled as text sources, re-read and re-scanned every round.
    func testRootSettlementTreatsTailWindowWithBinaryHeadAsNonText() throws {
        let databaseURL = tempURL("binary-tail-head")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "vericarry-binary-tail-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        // Binary head, prose tail: the tail window alone passes the UTF-8 test,
        // so only the head decides.
        var source = Data([0x25, 0x50, 0x44, 0x46, 0x00])
        source += Data(repeating: 0x78, count: 2 * 1024 * 1024)
        source += Data("\ntail looks like prose\n".utf8)
        try source.write(to: rootURL.appendingPathComponent("manual.pdf"))
        defer { try? fm.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        let report = try db.settleWorkRootContents(
            rootID: "binary-tail-root", rootURL: rootURL,
            fileByteCap: 128, tailBytes: 256, maxTotalBytesRead: 512,
            carryText: true)
        XCTAssertEqual(report.skippedBinaryOrLarge, 1, "a binary head must not settle as text")
        XCTAssertEqual(try db.count("file_contents"), 0)
    }

    /// The sniff must not eat text files: same tail-window shape, ASCII head.
    func testRootSettlementKeepsTailWindowWithTextHead() throws {
        let databaseURL = tempURL("text-tail-head")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "vericarry-text-tail-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        var source = Data("# heading\n".utf8)
        source += Data(repeating: 0x78, count: 2 * 1024 * 1024)
        source += Data("\nneedle in tail\n".utf8)
        try source.write(to: rootURL.appendingPathComponent("notes.md"))
        defer { try? fm.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        let report = try db.settleWorkRootContents(
            rootID: "text-tail-root", rootURL: rootURL,
            fileByteCap: 128, tailBytes: 256, maxTotalBytesRead: 512,
            carryText: true)
        XCTAssertEqual(report.skippedBinaryOrLarge, 0)
        XCTAssertEqual(try db.count("file_contents"), 1)
    }

    func testRootSettlementRejectsTailWindowOverRemainingReadBudgetAtomically() throws {
        let databaseURL = tempURL("tail-budget")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-tail-budget-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let firstURL = rootURL.appendingPathComponent("a.txt")
        try Data(repeating: 0x78, count: 2 * 1024 * 1024).write(to: firstURL)
        defer { try? fm.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(
            rootID: "tail-budget-root", rootURL: rootURL,
            fileByteCap: 128, tailBytes: 128, maxTotalBytesRead: 128,
            carryText: false)
        let baseline = try db.listExternalFiles(rootID: "tail-budget-root")
        XCTAssertEqual(baseline.map(\.relativePath), ["a.txt"])

        try Data(repeating: 0x79, count: 2 * 1024 * 1024)
            .write(to: rootURL.appendingPathComponent("b.txt"))
        XCTAssertThrowsError(try db.settleWorkRootContents(
            rootID: "tail-budget-root", rootURL: rootURL,
            fileByteCap: 128, tailBytes: 256, maxTotalBytesRead: 128,
            carryText: false)) { error in
                XCTAssertTrue(
                    String(describing: error).contains("maxTotalBytesRead exceeded (128)"),
                    "the oversized tail window must be refused before reading: \(error)")
            }
        XCTAssertEqual(try db.listExternalFiles(rootID: "tail-budget-root"), baseline)
        XCTAssertEqual(try db.count("file_contents"), 1)
    }

    func testRootSettlementAbortsWhenNestedDirectoryCannotBeEnumerated() throws {
        #if os(Windows)
        // The probe denies the listing with mode 0, which Windows does not
        // honor; reproducing the refusal there needs an ACL, not a mode bit.
        throw XCTSkip("a directory mode cannot deny enumeration on Windows")
        #endif
        let databaseURL = tempURL("enumeration-error")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-enumeration-error-\(UUID().uuidString)", isDirectory: true)
        let nestedURL = rootURL.appendingPathComponent("locked", isDirectory: true)
        let fileURL = nestedURL.appendingPathComponent("keep.txt")
        let fm = FileManager.default
        try fm.createDirectory(at: nestedURL, withIntermediateDirectories: true)
        try Data("preserve settled content".utf8).write(to: fileURL)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nestedURL.path)
            try? fm.removeItem(at: rootURL)
        }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(rootID: "enumeration-root", rootURL: rootURL)
        XCTAssertEqual(try db.count("file_contents"), 1)
        XCTAssertEqual(
            try db.listExternalFiles(rootID: "enumeration-root")
                .first(where: { $0.relativePath == "locked/keep.txt" })?.status,
            "present")

        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: nestedURL.path)
        XCTAssertThrowsError(
            try db.settleWorkRootContents(rootID: "enumeration-root", rootURL: rootURL))

        // Restore access before reading the assertions and before temporary cleanup.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nestedURL.path)
        XCTAssertEqual(try db.count("file_contents"), 1)
        XCTAssertEqual(
            try db.listExternalFiles(rootID: "enumeration-root")
                .first(where: { $0.relativePath == "locked/keep.txt" })?.status,
            "present")
    }

    func testInformationDemandSurfacesUnavailableIndexOnlyFileWithoutCachingPartialResult() throws {
        let databaseURL = tempURL("missing-index-only")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-missing-index-only-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let fileURL = rootURL.appendingPathComponent("source.txt")
        try Data("the unique body token is present here".utf8).write(to: fileURL)
        defer { try? fm.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(
            rootID: "index-only-root", rootURL: rootURL, carryText: false)
        XCTAssertEqual(try db.count("file_contents"), 1)
        XCTAssertEqual(try db.count("retrieval_settlements"), 0)

        try fm.removeItem(at: fileURL)
        XCTAssertThrowsError(
            try db.executeInformationDemand(
                query: "unique body token", rootID: "index-only-root", limit: 10)) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError else {
                return XCTFail("expected database source-unavailable error, got \(error)")
            }
            guard case .sourceUnavailable(let rootID, let relativePath) = databaseError else {
                return XCTFail("expected typed unavailable outcome, got \(databaseError)")
            }
            XCTAssertEqual(rootID, "index-only-root")
            XCTAssertEqual(relativePath, "source.txt")
        }
        XCTAssertEqual(
            try db.count("retrieval_settlements"), 0,
            "A demand with an unreadable settled source must not be persisted")
    }

    func testManualRootReconciliationDoesNotPersistAbsenceAndIsIdempotent() throws {
        let databaseURL = tempURL("manual-reconcile")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-manual-reconcile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try Data("settled text".utf8).write(to: rootURL.appendingPathComponent("keep.txt"))
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(rootID: "manual-root", rootURL: rootURL)
        XCTAssertEqual(try db.count("file_contents"), 1)

        _ = try db.reconcileRoot(rootID: "manual-root", seenRelativePaths: [])
        // Directory absence is not an observation. It must not create a
        // missing status, alter dependencies, or erase the carried information.
        XCTAssertEqual(try db.count("file_contents"), 1)
        XCTAssertEqual(
            try db.listExternalFiles(rootID: "manual-root")
                .first(where: { $0.relativePath == "keep.txt" })?.status,
            "present")
        XCTAssertEqual(
            try db.searchSettledContent(query: "settled", rootID: "manual-root").count, 1)

        let second = try db.reconcileRoot(rootID: "manual-root", seenRelativePaths: [])
        XCTAssertTrue(second.isEmpty)
        XCTAssertEqual(
            try db.listExternalFiles(rootID: "manual-root")
                .first(where: { $0.relativePath == "keep.txt" })?.status,
            "present")
        XCTAssertEqual(try db.count("file_contents"), 1)
    }


    func testInformationDemandRefusesIndexOnlyInputWithoutMetadataAddress() throws {
        let databaseURL = tempURL("missing-index-address")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-missing-index-address-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()

        // Construct an incomplete index-only record without deleting from the
        // append-only carrier ledger (which correctly rejects destructive SQL).
        try rawExec(databaseURL, """
        INSERT INTO roots(root_id, category, display_name, locator_type, status, created_at, last_scanned_at)
        VALUES('index-address-root','work','\(rootURL.path)','path','present','t','t');
        INSERT INTO file_contents(
            root_id, relative_path, content_sha256, content, settled_at, object_id)
        VALUES('index-address-root','source.txt','source-digest','', 't', NULL);
        """)
        XCTAssertEqual(try db.count("file_contents"), 1)
        XCTAssertEqual(try db.count("retrieval_settlements"), 0)
        XCTAssertNil(try db.latestIndexObjectID(
            identity: "file:index-address-root/source.txt"))

        XCTAssertThrowsError(
            try db.executeInformationDemand(
                query: "unique body token", rootID: "index-address-root", limit: 10))
        XCTAssertEqual(
            try db.count("retrieval_settlements"), 0,
            "A demand without complete source-address provenance must not be persisted")
    }


    func testRemovedFilenameOnlyInputInvalidatesItsRetrievalSettlement() throws {
        let databaseURL = tempURL("filename-only-invalidation")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-filename-only-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let fileURL = rootURL.appendingPathComponent("needle-binary.bin")
        try Data([0xFF, 0xFE]).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(
            rootID: "filename-root", rootURL: rootURL, carryText: false)
        XCTAssertEqual(try db.count("file_contents"), 0)

        let retrieval = try db.executeInformationDemand(
            query: "needle", rootID: "filename-root", limit: 10)
        XCTAssertEqual(retrieval.hits.map(\.relativePath), ["needle-binary.bin"])

        func retrievalStatus() throws -> String {
            var reader: OpaquePointer?
            guard sqlite3_open(databaseURL.path, &reader) == SQLITE_OK, let reader else {
                throw ESISDatabase.DatabaseError.sql("cannot open retrieval status reader")
            }
            defer { sqlite3_close(reader) }
            var stmt: OpaquePointer?
            let sql = """
            SELECT status FROM retrieval_settlements
            WHERE demand_id='\(retrieval.demandID)';
            """
            guard sqlite3_prepare_v2(reader, sql, -1, &stmt, nil) == SQLITE_OK,
                let stmt
            else {
                throw ESISDatabase.DatabaseError.sql("cannot prepare retrieval status query")
            }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW,
                let value = sqlite3_column_text(stmt, 0)
            else {
                throw ESISDatabase.DatabaseError.sql("missing retrieval status row")
            }
            return String(cString: value)
        }
        XCTAssertEqual(try retrievalStatus(), "valid")

        try FileManager.default.removeItem(at: fileURL)
        _ = try db.settleWorkRootContents(
            rootID: "filename-root", rootURL: rootURL, carryText: false)
        XCTAssertEqual(try retrievalStatus(), "valid",
                       "removal is not observed at reconcile; availability resolves at read time")
    }


    func testInformationDemandRefusesChangedIndexOnlyFileWithoutCachingPartialResult() throws {
        let databaseURL = tempURL("changed-index-only")
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-changed-index-only-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let fileURL = rootURL.appendingPathComponent("source.txt")
        try Data("needle original bytes".utf8).write(to: fileURL)
        defer { try? fm.removeItem(at: rootURL) }

        let db = try ESISDatabase(url: databaseURL)
        defer { db.close(); cleanup(databaseURL) }
        try db.runMigrations()
        _ = try db.settleWorkRootContents(
            rootID: "changed-index-only-root", rootURL: rootURL, carryText: false)

        // Keep the path available but change its bytes without a new root
        // settlement. An index-only reader must detect the digest mismatch,
        // rather than silently publishing a retrieval from the remaining rows.
        try Data("needle changed bytes".utf8).write(to: fileURL)
        XCTAssertThrowsError(
            try db.executeInformationDemand(
                query: "needle", rootID: "changed-index-only-root", limit: 10))
        XCTAssertEqual(
            try db.count("retrieval_settlements"), 0,
            "A demand based on stale physical bytes must not be persisted")
    }
}
