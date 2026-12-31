import Foundation
import XCTest
@testable import VeriCarryHTTPServer

/// `vericarry-server --collect <dir>` and the settings windows' Collect button both
/// go through `PortableCollection`, which owns no rules of its own: it runs the
/// same `MultiFormatCollection` the macOS settings window uses against the one
/// information-space database.
final class PortableCollectionTests: XCTestCase {
    private let markdownExport = """
        **Work Directory:** `/tmp/vericarry-portable-collection`

        ### **You**
        What is the capital of France?

        ### **Assistant**
        Paris is the capital of France.
        """

    func testImportDirectoryWritesTheTurnAndRerunAddsNothing() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let exports = try makeExports(in: root)
        let databaseURL = root.appendingPathComponent("vericarry.sqlite3")

        let first = try PortableCollection.importDirectory(exports, databaseURL: databaseURL)
        // An OpenCode session store on the host, when present, is also read by
        // the importer (one-time history ingestion, outside the selected dir),
        // so the count is at least the one turn in `exports`.
        XCTAssertGreaterThanOrEqual(first.written, 1, first.summary)
        XCTAssertTrue(first.summary.contains("md-export:1"), first.summary)
        XCTAssertTrue(first.failures.isEmpty, "\(first.failures)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: databaseURL.path))

        let second = try PortableCollection.importDirectory(exports, databaseURL: databaseURL)
        XCTAssertEqual(second.written, 0, second.summary)
        XCTAssertTrue(second.failures.isEmpty, "\(second.failures)")
    }

    func testImportDirectoryReadsTheExportShapesNotTheExtension() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let exports = try makeExports(in: root)
        // The same export with a misleading extension still matches by shape.
        let renamed = exports.appendingPathComponent("notes.txt")
        try FileManager.default.moveItem(
            at: exports.appendingPathComponent("session-1.md"), to: renamed)
        let databaseURL = root.appendingPathComponent("vericarry.sqlite3")

        let result = try PortableCollection.importDirectory(exports, databaseURL: databaseURL)
        XCTAssertGreaterThanOrEqual(result.written, 1, result.summary)
        XCTAssertTrue(result.summary.contains("md-export:1"), result.summary)
    }

    private func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("portable-collection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeExports(in root: URL) throws -> URL {
        let exports = root.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        try markdownExport.write(
            to: exports.appendingPathComponent("session-1.md"), atomically: true, encoding: .utf8)
        return exports
    }
}
