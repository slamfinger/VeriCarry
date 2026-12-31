import Foundation
import XCTest
@testable import VeriCarryRuntimeContract

/// Directory manifest export: add a dir → one scan → CSV titles editable in Excel/WPS.
///
/// Three things measured and agreed:
/// 1. title = name minus extension and the "attachment N:" prefix — the file name is people's title;
/// 2. only a whole-file attachment label becomes "name + label"; unknown main file → must_fix;
/// 3. UTF-8 with BOM + CRLF; hidden items, Office locks, symlinks, the output file are excluded.
final class DirectoryManifestExportTests: XCTestCase {

    private var scratch: [URL] = []

    override func tearDown() {
        for url in scratch {
            try? FileManager.default.removeItem(at: url)
        }
        scratch = []
        super.tearDown()
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-manifest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        scratch.append(root)
        return root
    }

    private func open() throws -> ESISDatabase {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-manifest-\(UUID().uuidString).sqlite3")
        scratch.append(url)
        let db = try ESISDatabase(url: url)
        try db.runMigrations()
        return db
    }

    /// Split a CSV cell into an array; only the quoting this test uses is handled.
    private func rows(_ text: String) -> [[String]] {
        var out: [[String]] = []
        var field = ""
        var row: [String] = []
        var quoted = false
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if quoted {
                if ch == "\"" {
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "\"" {
                        field.append("\"")
                        index = next
                    } else {
                        quoted = false
                    }
                } else {
                    field.append(ch)
                }
            } else if ch == "\"" {
                quoted = true
            } else if ch == "," {
                row.append(field)
                field = ""
            } else if ch == "\r\n" || ch == "\n" || ch == "\r" {
                row.append(field)
                out.append(row)
                row = []
                field = ""
            } else {
                field.append(ch)
            }
            index = text.index(after: index)
        }
        return out
    }

    private func export(_ db: ESISDatabase, root: URL, name: String = "manifest.csv") throws
        -> (report: ESISDatabase.DirectoryManifestReport, rows: [[String]], raw: Data)
    {
        let csv = root.appendingPathComponent(name)
        let report = try db.exportDirectoryManifest(rootID: "root-1", rootURL: root, to: csv)
        let raw = try Data(contentsOf: csv)
        let text = String(data: raw, encoding: .utf8) ?? ""
        return (report, rows(text), raw)
    }

    private func touch(_ root: URL, _ names: [String]) throws {
        for name in names {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try "正文\n".write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - The title is the file name

    func testTitleIsFileNameWithoutExtension() throws {
        let db = try open()
        let root = try makeRoot()
        try touch(root, ["中华人民共和国合同法.docx", "考核台账 2026.xlsx",
                         "第三章 考核与结算.md", "make_fixtures.py"])

        let (_, table, _) = try export(db, root: root)
        let titles = Dictionary(uniqueKeysWithValues: table.dropFirst().map { ($0[2], $0[3]) })
        XCTAssertEqual(titles["中华人民共和国合同法.docx"], "中华人民共和国合同法")
        XCTAssertEqual(titles["考核台账 2026.xlsx"], "考核台账 2026")
        XCTAssertEqual(titles["第三章 考核与结算.md"], "第三章 考核与结算")
        XCTAssertEqual(titles["make_fixtures.py"], "make_fixtures")
    }

    func testAttachmentPrefixIsDropped() throws {
        let db = try open()
        let root = try makeRoot()
        try touch(root, [
            "附件1：申报表.docx",
            "641附件：成本管理提升方案.doc",
            "451附件.防亏减亏工作方案.pdf",
            "附件1.经济活动分析管理办法（试行）.docx",
            "附件：安全生产责任书.docx",
        ])

        let (report, table, _) = try export(db, root: root)
        XCTAssertEqual(report.mustFix, 0)
        let titles = Dictionary(uniqueKeysWithValues: table.dropFirst().map { ($0[2], $0[3]) })
        XCTAssertEqual(titles["附件1：申报表.docx"], "申报表")
        XCTAssertEqual(titles["641附件：成本管理提升方案.doc"], "成本管理提升方案")
        XCTAssertEqual(titles["451附件.防亏减亏工作方案.pdf"], "防亏减亏工作方案")
        XCTAssertEqual(titles["附件1.经济活动分析管理办法（试行）.docx"], "经济活动分析管理办法（试行）")
        XCTAssertEqual(titles["附件：安全生产责任书.docx"], "安全生产责任书")
    }

    /// The title "attachment management rules" is a real noun, not a label: no number/separator, no split.
    func testOrdinaryWordStartingWithAttachmentIsKeptWhole() throws {
        let db = try open()
        let root = try makeRoot()
        try touch(root, ["附件管理办法.docx", "附件清单 2026.xlsx"])

        let (_, table, _) = try export(db, root: root)
        XCTAssertEqual(table.dropFirst().map { $0[3] }, ["附件清单 2026", "附件管理办法"])
    }

    /// Whole file is one label: with one unlabelled file in the directory, use "main + label".
    func testBareAttachmentTakesTheMainFileName() throws {
        let db = try open()
        let root = try makeRoot()
        let dir = "关于印发《物资管理办法》的通知"
        try touch(root, [
            "\(dir)/关于印发《物资管理办法》的通知.pdf",
            "\(dir)/附件11-1.rar",
            "\(dir)/附件10-1~10-4.rar",
            "\(dir)/附件1：物资采购管理办法.docx",
        ])

        let (report, table, _) = try export(db, root: root)
        XCTAssertEqual(report.files, 4)
        XCTAssertEqual(report.fromMainFile, 2)
        XCTAssertEqual(report.mustFix, 0)
        let titles = Dictionary(uniqueKeysWithValues: table.dropFirst().map { ($0[2], $0[3]) })
        XCTAssertEqual(titles["附件11-1.rar"], "关于印发《物资管理办法》的通知附件11-1")
        XCTAssertEqual(titles["附件10-1~10-4.rar"], "关于印发《物资管理办法》的通知附件10-1~10-4")
        XCTAssertEqual(titles["附件1：物资采购管理办法.docx"], "物资采购管理办法")
        XCTAssertEqual(titles["关于印发《物资管理办法》的通知.pdf"], "关于印发《物资管理办法》的通知")
    }

    /// With no main file (two unlabelled, or none) do not guess — flag it for a human.
    func testBareAttachmentWithoutMainFileIsFlagged() throws {
        let db = try open()
        let root = try makeRoot()
        try touch(root, ["甲.pdf", "乙.pdf", "附件.zip"])

        let (report, table, _) = try export(db, root: root)
        XCTAssertEqual(report.mustFix, 1)
        XCTAssertEqual(report.fromMainFile, 0)
        let att = table.dropFirst().first { $0[2] == "附件.zip" }
        XCTAssertEqual(att?[3], "附件")
        XCTAssertEqual(att?[7], "no_main_file")
    }

    func testRelativePathIsUnderRoot() throws {
        let db = try open()
        let root = try makeRoot()
        try touch(root, ["章节/草稿.md"])

        let (_, table, _) = try export(db, root: root)
        XCTAssertEqual(table.count, 2)
        XCTAssertEqual(table[1][1], "章节/草稿.md")
        XCTAssertEqual(table[1][2], "草稿.md")
        XCTAssertEqual(table[1][3], "草稿")
    }

    // MARK: - Real samples

    // MARK: - Scanning directories, not bytes

    func testSkipsHiddenLockAndSymlinkAndTheOutputItself() throws {
        let db = try open()
        let root = try makeRoot()
        try touch(root, ["real.txt", "~$合同.docx", ".hidden.txt"])
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link.txt"),
            withDestinationURL: root.appendingPathComponent("real.txt"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("loop"), withDestinationURL: root)
        let outside = try makeRoot()
        try touch(outside, ["must-not-escape.txt"])
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("outside-dir"),
            withDestinationURL: outside)

        let (report, table, _) = try export(db, root: root)
        XCTAssertEqual(report.files, 1)
        XCTAssertEqual(table.dropFirst().map { $0[2] }, ["real.txt"])
    }

    func testInventoryLimitFailsInsteadOfWritingPartialManifest() throws {
        let db = try open()
        let root = try makeRoot()
        try touch(root, ["a.txt", "b.txt", "c.txt"])
        let csv = root.appendingPathComponent("limited.csv")

        XCTAssertThrowsError(
            try db.exportDirectoryManifest(
                rootID: "r", rootURL: root, to: csv, maxObservedFiles: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: csv.path))
    }

    func testMissingRootFailsInsteadOfExportingAnEmptyManifest() throws {
        let db = try open()
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-manifest-missing-\(UUID().uuidString)")
        let csv = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-manifest-missing-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: csv) }

        XCTAssertThrowsError(
            try db.exportDirectoryManifest(rootID: "r", rootURL: missing, to: csv))
        XCTAssertFalse(FileManager.default.fileExists(atPath: csv.path))
    }

    func testMaxDepthStopsDescending() throws {
        let db = try open()
        let root = try makeRoot()
        try touch(root, ["top.txt", "a/b/deep.txt"])

        let csv = root.appendingPathComponent("m.csv")
        let shallow = try db.exportDirectoryManifest(
            rootID: "r", rootURL: root, to: csv, maxDepth: 1)
        XCTAssertEqual(shallow.files, 1)

        let all = try db.exportDirectoryManifest(rootID: "r", rootURL: root, to: csv, maxDepth: 64)
        XCTAssertEqual(all.files, 2)
    }

    /// A hidden file in the middle of the list must not swallow the siblings after it
    /// (`skipDescendants` skips "the rest of the directory"; on a file it truncates the scan).
    func testHiddenFileDoesNotSwallowItsSiblings() throws {
        let db = try open()
        let root = try makeRoot()
        try touch(root, ["a.txt", ".DS_Store", "b.txt", "~$锁.docx", "c.txt",
                         "子目录/d.txt", "子目录/e.txt"])

        let (report, table, _) = try export(db, root: root)
        XCTAssertEqual(report.files, 5)
        XCTAssertEqual(table.dropFirst().map { $0[2] }.sorted(),
                       ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt"])
    }

    func testCommaInFileNameStaysOneCell() throws {
        let db = try open()
        let root = try makeRoot()
        try touch(root, ["合同, 修订版.txt"])

        let (report, table, raw) = try export(db, root: root)
        XCTAssertEqual(report.files, 1)
        XCTAssertEqual(table.count, 2, "解析出来 \(table.count) 行")
        guard table.count == 2 else { return }
        XCTAssertEqual(table[1].count, 8)
        if table[1].count > 3 { XCTAssertEqual(table[1][3], "合同, 修订版") }
        XCTAssertEqual(raw.count > 0, true)
    }

}
