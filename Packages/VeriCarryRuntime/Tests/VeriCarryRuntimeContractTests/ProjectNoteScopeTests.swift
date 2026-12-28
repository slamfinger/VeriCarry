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

    /// `currentProjectNotes` must not hide a current note because a DIFFERENT
    /// kind's row points `supersedes` at it: the supersede relation is between
    /// rows of the same kind, and the old NOT IN spelling dropped the row.
    func testCurrentProjectNotesDoesNotHideARowSupersededByAnotherKind() throws {
        let note = try db.recordProjectNote(
            kind: "brief@owner", claim: "owner brief").note
        _ = try db.recordProjectNote(kind: "status@owner", claim: "status")
        // A cross-kind supersede pointer is malformed data, but it exists
        // (legacy rows and hand edits); the note must still be listed.
        _ = try db.execBinding(
            "UPDATE project_notes SET supersedes = ? WHERE kind = 'status@owner'"
        ) { stmt in
            try db.bind(stmt, 1, note.noteID)
        }
        let current = try db.currentProjectNotes(kindPrefix: "brief")
        XCTAssertEqual(current.map(\.noteID), [note.noteID])
        // The single-kind read follows the same rule.
        XCTAssertEqual(try db.currentProjectNote(kind: "brief@owner")?.noteID, note.noteID)
    }

    /// A prefix is a boundary, not a substring: `brief` selects `brief` and
    /// `brief@<scope>`, not `briefcase@owner`.
    func testCurrentProjectNotesPrefixIsAnchoredAtASegmentBoundary() throws {
        let brief = try db.recordProjectNote(
            kind: "brief@owner", claim: "owner brief").note
        let briefcase = try db.recordProjectNote(
            kind: "briefcase@owner", claim: "not a brief").note
        let current = try db.currentProjectNotes(kindPrefix: "brief")
        XCTAssertEqual(current.map(\.noteID), [brief.noteID])
        XCTAssertFalse(current.contains { $0.noteID == briefcase.noteID })
    }

    /// The list orders by kind and then by the stored time. Two scopes of the
    /// same prefix are two current rows (their kind orders them), while a
    /// same-kind re-record supersedes the previous head instead of adding one.
    func testCurrentProjectNotesOrdersByKindThenTime() throws {
        let base = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let owner = try db.recordProjectNote(
            kind: "brief@owner", claim: "owner brief", at: base).note
        let client = try db.recordProjectNote(
            kind: "brief@\(clientA)", claim: "client A brief", at: base).note
        let digest = try db.recordProjectNote(
            kind: "digest@owner", claim: "d", at: base).note
        // "brief" matches brief@owner and brief@<clientA>, ordered by kind
        // ("@a…" < "@owner"); digest@owner is another prefix.
        let briefs = try db.currentProjectNotes(kindPrefix: "brief")
        XCTAssertEqual(briefs.map(\.noteID), [client.noteID, owner.noteID])
        XCTAssertFalse(briefs.contains { $0.noteID == digest.noteID })
        // A same-kind re-record supersedes the old head; the list keeps the
        // newest brief@owner row beside the other scope's current row.
        let newer = try db.recordProjectNote(
            kind: "brief@owner", claim: "owner brief v2",
            at: base.addingTimeInterval(60)).note
        XCTAssertEqual(
            try db.currentProjectNotes(kindPrefix: "brief").map(\.noteID),
            [client.noteID, newer.noteID])
    }
}
