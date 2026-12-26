import Foundation
import XCTest
@testable import VeriCarryRuntimeContract

/// Round-15 boundary: `GET /v1/vericarry/notes?note_id=<prefix>` matched on the
/// id alone, so a Client could open the Owner's (or another Client's) judgement
/// by prefix while the `kind` path was already scoped. The prefix read must obey
/// the same namespace rule: `kind@scope`, plus the Owner-only legacy exception
/// for unscoped rows.
final class ProjectNoteScopeTests: XCTestCase {

    private var url: URL!
    private var db: ESISDatabase!

    private let clientA = String(repeating: "a", count: 64)
    private let clientB = String(repeating: "b", count: 64)

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-note-scope-\(UUID().uuidString).sqlite3")
        db = try ESISDatabase(url: url)
        try db.runMigrations()
    }

    override func tearDownWithError() throws {
        db?.close()
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: url.path + suffix))
        }
        db = nil; url = nil
    }

    private func ids(_ notes: [ESISDatabase.ProjectNote]) -> Set<String> {
        Set(notes.map(\.noteID))
    }

    func testPrefixReadIsScopedToTheCallersNamespace() throws {
        let owner = try db.recordProjectNote(kind: "judge@owner", claim: "owner judgement").note
        let a = try db.recordProjectNote(kind: "judge@\(clientA)", claim: "client A judgement").note
        let b = try db.recordProjectNote(kind: "judge@\(clientB)", claim: "client B judgement").note
        // The write path accepts an unscoped kind; production holds one such
        // legacy row. Only the Owner keeps reading it.
        let legacy = try db.recordProjectNote(kind: "guardrail", claim: "legacy unscoped").note

        // A prefix shared by every row (all ids are UUIDs; use each full id to
        // probe one row at a time across scopes).
        for note in [owner, a, b, legacy] {
            let asOwner = try db.projectNotesMatching(
                prefix: note.noteID, scope: ESISDatabase.ownerNamespace)
            let asA = try db.projectNotesMatching(prefix: note.noteID, scope: clientA)
            let asB = try db.projectNotesMatching(prefix: note.noteID, scope: clientB)
            switch note.noteID {
            case owner.noteID, legacy.noteID:
                XCTAssertEqual(ids(asOwner), [note.noteID])
                XCTAssertTrue(asA.isEmpty)
                XCTAssertTrue(asB.isEmpty)
            case a.noteID:
                XCTAssertTrue(asOwner.isEmpty)
                XCTAssertEqual(ids(asA), [note.noteID])
                XCTAssertTrue(asB.isEmpty)
            default:
                XCTAssertTrue(asOwner.isEmpty)
                XCTAssertTrue(asA.isEmpty)
                XCTAssertEqual(ids(asB), [note.noteID])
            }
        }
    }

    func testShortPrefixStillOpensTheNoteInsideItsScope() throws {
        let a = try db.recordProjectNote(kind: "judge@\(clientA)", claim: "client A judgement").note
        let short = String(a.noteID.prefix(8))
        XCTAssertEqual(
            ids(try db.projectNotesMatching(prefix: short.lowercased(), scope: clientA)),
            [a.noteID])
        XCTAssertTrue(
            try db.projectNotesMatching(prefix: short, scope: ESISDatabase.ownerNamespace).isEmpty)
    }

    func testWildcardPrefixStaysLiteral() throws {
        _ = try db.recordProjectNote(kind: "judge@owner", claim: "owner judgement")
        XCTAssertTrue(
            try db.projectNotesMatching(prefix: "%", scope: ESISDatabase.ownerNamespace).isEmpty)
        XCTAssertTrue(
            try db.projectNotesMatching(prefix: "_", scope: ESISDatabase.ownerNamespace).isEmpty)
    }

    func testScopeSuffixMatchIsExact() throws {
        // "%@owner" must not match a scope that merely ends in "owner".
        let other = try db.recordProjectNote(kind: "judge@notowner", claim: "other scope").note
        XCTAssertTrue(
            try db.projectNotesMatching(prefix: other.noteID, scope: ESISDatabase.ownerNamespace)
                .isEmpty)
    }
}
