import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// IS refinement v72: versioned knowledge reconstruction. The model proposes
/// semantic nodes, digests and evidence-bearing relations; the guardrail
/// resolves exact quotes, requires every room turn to be anchored or dropped,
/// keeps omitted prior nodes unchanged, refuses ungrounded claims, and never
/// deletes old versions.
final class ESISRefinementTests: ESISDatabaseTestCase {

    override var tempDatabasePrefix: String { "esis-refine" }

    private func digestText(_ session: String, _ turn: Int) -> String {
        "\(session) 第\(turn)轮 内容\(turn)"
    }

    private func seedTurn(
        _ db: ESISDatabase, session: String, turn: Int, room: String,
        recordedAt: String = "820000000"
    ) throws {
        _ = try db.execBinding("""
        INSERT OR IGNORE INTO turn_digests(
            session_id, turn_index, digest, keywords, created_at)
        VALUES(?,?,?,?,?);
        """) { st in
            try db.bind(st, 1, session)
            try db.bind(st, 2, Int64(turn))
            try db.bind(st, 3, self.digestText(session, turn))
            try db.bind(st, 4, "kw")
            try db.bind(st, 5, recordedAt)
        }
        _ = try db.execBinding("""
        INSERT OR IGNORE INTO space_turns(
            session_id, turn_index, space_id, assigned_by, assigned_at)
        VALUES(?,?,?,?,?);
        """) { st in
            try db.bind(st, 1, session)
            try db.bind(st, 2, Int64(turn))
            try db.bind(st, 3, room)
            try db.bind(st, 4, "content")
            try db.bind(st, 5, "2026-12-30T00:00:00Z")
        }
    }

    private func seedRoom(
        _ db: ESISDatabase, title: String, session: String, turns: [Int],
        recordedAt: String = "820000000"
    ) throws -> String {
        try db.ensureRoomSchema()
        let room = try db.createSpace(
            title: title, kind: "session", titleSource: "content")
        for turn in turns {
            try seedTurn(db, session: session, turn: turn, room: room.spaceID,
                         recordedAt: recordedAt)
        }
        return room.spaceID
    }

    private func a(_ ref: String, _ quote: String) -> ESISDatabase.RefinementAnchor {
        .init(ref: ref, quote: quote)
    }

    private func slug(_ room: String) -> String {
        ESISDatabase.refinementSlug(room)
    }

    /// A minimal valid reconstruction: one topic, one process digest, one fact
    /// and one conclusion based on the fact and digest.
    private func validPlan(
        room: String, session: String, turns: [Int]
    ) -> ESISDatabase.RefinementPlan {
        let t1 = turns[0]
        let t2 = turns[1]
        let t1ref = "session:\(session)#t\(t1)"
        let t2ref = "session:\(session)#t\(t2)"
        return ESISDatabase.RefinementPlan(
            roomID: room,
            brief: "这是一个关于输入法修复的房间：根因是配置，不是字库损坏。",
            briefKeywords: ["鼠须管", "修复"],
            nodes: [
                .init(key: "input", kind: "topic", title: "输入法修复",
                      claim: "", keywords: ["鼠须管"], parent: nil),
                .init(key: "d1", kind: "digest", title: "过程压缩",
                      claim: "先复现问题，再核查配置并重启验证。",
                      sources: [a(t1ref, "内容\(t1)"), a(t2ref, "内容\(t2)")],
                      keywords: ["过程"], parent: "input"),
                .init(key: "f1", kind: "fact", title: "根因",
                      claim: "根因是配置问题。",
                      sources: [a(t2ref, "内容\(t2)")],
                      keywords: ["根因"], parent: "input"),
                .init(key: "c1", kind: "conclusion", title: "结论",
                      claim: "不是字库损坏。", sources: [],
                      keywords: ["字库"], parent: "input"),
            ],
            edges: [
                .init(from: "c1", to: "f1", kind: "derived_from",
                      evidence: [a(t2ref, "内容\(t2)")]),
                .init(from: "c1", to: "d1", kind: "derived_from",
                      evidence: [a(t1ref, "内容\(t1)")]),
            ])
    }

    // MARK: - Basic reconstruction

    func testFirstRefinementBuildsVersionedKnowledgeGraphWithExactEvidence() throws {
        let (url, db) = try open("refine-apply")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])

        let report = try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2]))
        XCTAssertTrue(report.ok, "unexpected defects: \(report.defects)")
        XCTAssertEqual(report.nodeCount, 5)   // brief + topic + digest + fact + conclusion
        XCTAssertEqual(report.sourceCount, 3) // digest 2 + fact 1
        XCTAssertEqual(report.edgeCount, 6)   // 2 basis + 4 part_of
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])
        XCTAssertEqual(try db.count("note_current"), 5)
        XCTAssertEqual(try db.count("note_revisions"), 5)
        XCTAssertEqual(try db.count("note_sources"), 3)
        XCTAssertEqual(try db.count("note_edges"), 6)
        XCTAssertEqual(try db.refinementInbox(roomID: room).count, 0)

        // Exact quote + source hash are stored on the version's anchor.
        let stmt = try db.prepare("""
        SELECT quote, source_sha256 FROM note_sources
         WHERE source_ref='session:s1#t2' LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        XCTAssertTrue(try db.stepRowOrDone(stmt))
        XCTAssertEqual(String(cString: sqlite3_column_text(stmt, 0)), "内容2")
        XCTAssertNotNil(sqlite3_column_text(stmt, 1))

        // The current graph is readable as the next refinement's input.
        let input = try db.refinementInput(roomID: room)
        XCTAssertEqual(input.briefKeywords, ["鼠须管", "修复"])
        XCTAssertEqual(input.nodes.count, 4)
        XCTAssertTrue(input.newTurns.isEmpty)
        let fact = input.nodes.first { $0.kind == "fact" }
        XCTAssertEqual(fact?.parent, "kn:\(slug(room)):topic:input")
        XCTAssertNil(input.nodes.first { $0.kind == "topic" }?.parent)
        XCTAssertEqual(try db.refinementRecheck(roomID: room), [])
    }

    func testTopicOnlySummaryIsRefusedAndWritesNothing() throws {
        let (url, db) = try open("refine-topic-only")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        let plan = ESISDatabase.RefinementPlan(
            roomID: room,
            brief: "泛泛总结", briefKeywords: ["鼠须管"],
            nodes: [
                .init(key: "topic1", kind: "topic", title: "主题一",
                      claim: "问题已修复",
                      sources: [a("session:s1#t1", "内容1")], keywords: ["修复"]),
                .init(key: "topic2", kind: "topic", title: "主题二",
                      claim: "词库已迁移",
                      sources: [a("session:s1#t2", "内容2")], keywords: ["词库"]),
            ])
        let report = try db.applyRefinement(plan)
        XCTAssertFalse(report.ok)
        let details = report.defects.map { "\($0.code) \($0.detail)" }.joined(separator: "\n")
        XCTAssertTrue(report.defects.contains { $0.code == "G2" }, details)
        XCTAssertEqual(try db.count("note_current"), 0, "a defective plan writes nothing")
        XCTAssertEqual(try db.count("note_revisions"), 0)
        XCTAssertEqual(try db.count("note_edges"), 0)
    }

    // MARK: - Guardrails

    func testQuoteMismatchRefusedAndRoomEvidenceAllowed() throws {
        let (url, db) = try open("refine-quote")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])

        // Wrong source quote.
        let badQuote = ESISDatabase.RefinementPlan(
            roomID: room,
            brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "t", kind: "topic", title: "t", claim: "",
                      keywords: ["t"]),
                .init(key: "d", kind: "digest", title: "d", claim: "d",
                      sources: [a("session:s1#t1", "不存在的引文")],
                      keywords: ["d"], parent: "t"),
                .init(key: "f", kind: "fact", title: "f", claim: "f",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["f"], parent: "t"),
            ])
        let q = try db.applyRefinement(badQuote)
        XCTAssertTrue(q.defects.contains { $0.code == "G4" }, "\(q.defects)")
        // The defect must be readable on its own: quote and source text, not
        // just a ref the reader would have to look up.
        let g4 = q.defects.first { $0.code == "G4" }
        XCTAssertTrue(g4?.detail.contains("不存在的引文") ?? false, "\(String(describing: g4))")
        XCTAssertTrue(g4?.detail.contains("内容1") ?? false, "\(String(describing: g4))")
        XCTAssertEqual(try db.count("note_current"), 0)

        // Evidence exists and is quoted in another turn of the same room; it is
        // valid even when not listed in either endpoint's own sources.
        let plan = validPlan(room: room, session: "s1", turns: [1, 2])
        let badEdge = ESISDatabase.RefinementPlan(
            roomID: room, brief: plan.brief, briefKeywords: plan.briefKeywords,
            nodes: plan.nodes,
            edges: [
                .init(from: "c1", to: "f1", kind: "derived_from",
                      evidence: [a("session:s1#t1", "内容1")]),
                .init(from: "c1", to: "d1", kind: "derived_from",
                      evidence: [a("session:s1#t1", "内容1")]),
            ])
        let e = try db.applyRefinement(badEdge)
        XCTAssertTrue(e.ok, "\(e.defects)")
        XCTAssertEqual(try db.count("note_current"), 5)
    }

    func testReasoningNeedsBasisUnlessItsBasisIsIntegrated() throws {
        let (url, db) = try open("refine-basis")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])

        // Conclusion has a direct source but no basis relation.
        let noBasis = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "t", kind: "topic", title: "t", claim: "",
                      keywords: ["t"]),
                .init(key: "d", kind: "digest", title: "d", claim: "d",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["d"], parent: "t"),
                .init(key: "c", kind: "conclusion", title: "c", claim: "c",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["c"], parent: "t"),
            ])
        let r = try db.applyRefinement(noBasis)
        XCTAssertTrue(r.defects.contains { $0.code == "G13" }, "\(r.defects)")
        // G13 is advisory, not blocking: knowledge still lands; the basis edge comes next round.
        XCTAssertTrue(r.ok, "G13 不应挡 apply：\(r.defects)")

        // A multi-turn room does not need a standalone digest node: a digest
        // may be integrated into the knowledge node it supports.
        let (url2, db2) = try open("refine-basis-nodigest")
        defer { db2.close(); cleanup(url2) }
        let room2 = try seedRoom(db2, title: "房间", session: "s1", turns: [1, 2])
        let noDigest = ESISDatabase.RefinementPlan(
            roomID: room2, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "f", kind: "fact", title: "f", claim: "f",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["f"]),
            ])
        let d = try db2.applyRefinement(noDigest)
        XCTAssertTrue(d.ok, "\(d.defects)")
        XCTAssertEqual(try db2.refinementDefects(roomID: room2), [])
    }

    // MARK: - Incremental re-integration

    func testReintegrationRetainsUpdatesAndNeverDeletesOldVersions() throws {
        let (url, db) = try open("refine-reintegrate")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        let first = try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2]))
        XCTAssertTrue(first.ok, "\(first.defects)")

        let s = slug(room)
        let topicID = "kn:\(s):topic:input"
        let digestID = "kn:\(s):digest:d1"
        let factID = "kn:\(s):fact:f1"
        let conclusionID = "kn:\(s):conclusion:c1"

        // A new turn arrives; only it is in the next input.
        try seedTurn(db, session: "s1", turn: 3, room: room)
        let inbox = try db.refinementInbox(roomID: room)
        XCTAssertEqual(inbox.count, 1)
        let input = try db.refinementInput(roomID: room)
        XCTAssertEqual(input.newTurns.map(\.turnIndex), [3])
        XCTAssertEqual(input.nodes.count, 4)

        // Update the digest with the new turn, retain the topic/fact/conclusion.
        let plan = ESISDatabase.RefinementPlan(
            roomID: room,
            brief: "这是一个关于输入法修复的房间：根因是配置，不是字库损坏。",
            briefKeywords: ["鼠须管", "修复"],
            nodes: [
                .init(key: "d1", kind: "digest", title: "过程压缩",
                      claim: "先复现问题，再核查配置并重启验证；第三轮补了复盘。",
                      sources: [
                        a("session:s1#t1", "内容1"),
                        a("session:s1#t2", "内容2"),
                        a("session:s1#t3", "内容3"),
                      ],
                      keywords: ["过程"], parent: "input"),
            ],
            retained: [topicID, factID, conclusionID])
        let second = try db.applyRefinement(plan)
        XCTAssertTrue(second.ok, "\(second.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])
        XCTAssertEqual(try db.refinementInbox(roomID: room).count, 0)

        // Same identity, new version; old version and its sources remain.
        let revision = try db.scalarInt("""
        SELECT revision FROM note_current WHERE node_id=?
        """) { st in try db.bind(st, 1, digestID) }
        XCTAssertEqual(revision, 2)
        XCTAssertEqual(try db.count("note_revisions"), 6) // 5 first + 1 digest update
        let oldSources = try db.scalarInt("""
        SELECT COUNT(*) FROM note_sources WHERE note_id=?
        """) { st in try db.bind(st, 1, "\(digestID)@1") }
        XCTAssertEqual(oldSources, 2, "old version's sources stay for history")
        let newSources = try db.scalarInt("""
        SELECT COUNT(*) FROM note_sources WHERE note_id=?
        """) { st in try db.bind(st, 1, "\(digestID)@2") }
        XCTAssertEqual(newSources, 3)
        let updateLineage = try db.scalarInt("""
        SELECT COUNT(*) FROM note_lineage WHERE kind='update' AND old_ref=? AND new_ref=?
        """) { st in
            try db.bind(st, 1, "node:\(digestID)@1")
            try db.bind(st, 2, "node:\(digestID)@2")
        }
        XCTAssertEqual(updateLineage, 1)
        // Retained nodes were not rewritten.
        let factRev = try db.scalarInt("SELECT revision FROM note_current WHERE node_id=?") {
            try db.bind($0, 1, factID)
        }
        XCTAssertEqual(factRev, 1)
    }

    /// A later pass that re-declares the current nodes with exactly the same
    /// content (and repeats their relations) must not churn revisions: the
    /// guardrail folds each identical re-declaration back into `retained`.
    func testIdenticalRedeclarationFoldsIntoRetainedWithoutNewRevision() throws {
        let (url, db) = try open("refine-noop")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        let first = try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2]))
        XCTAssertTrue(first.ok, "\(first.defects)")

        try seedTurn(db, session: "s1", turn: 3, room: room)
        let base = validPlan(room: room, session: "s1", turns: [1, 2])
        let second = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: base.nodes + [
                .init(key: "f2", kind: "fact", title: "第三轮补充",
                      claim: "第三轮确认没有新的问题。",
                      sources: [a("session:s1#t3", "内容3")],
                      keywords: ["补充"], parent: "input"),
            ],
            edges: base.edges)
        let report = try db.applyRefinement(second)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])

        let s = slug(room)
        for id in ["kn:\(s):topic:input", "kn:\(s):digest:d1", "kn:\(s):fact:f1",
                   "kn:\(s):conclusion:c1"] {
            let rev = try db.scalarInt(
                "SELECT revision FROM note_current WHERE node_id=?") { try db.bind($0, 1, id) }
            XCTAssertEqual(rev, 1, "identical re-declaration must not create a revision: \(id)")
        }
        XCTAssertEqual(try db.count("note_revisions"), 6) // 5 + the new fact
        XCTAssertEqual(try db.count("note_sources"), 4)  // 3 + turn 3
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_lineage WHERE kind='update'"), 0)
        // The retained node's original relation is still current.
        XCTAssertEqual(try db.scalarInt("""
        SELECT COUNT(*) FROM note_current_edges
         WHERE from_node=? AND to_node=? AND kind='derived_from'
        """) { st in
            try db.bind(st, 1, "kn:\(s):conclusion:c1")
            try db.bind(st, 2, "kn:\(s):fact:f1")
        }, 1)
    }

    /// A relation can be added without rewriting the node's claim; the node
    /// stays on its existing revision (its old relations are preserved).
    func testUnchangedNodeCanGainANewRelationWithoutNewVersion() throws {
        let (url, db) = try open("refine-noop-edge")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        let first = try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2]))
        XCTAssertTrue(first.ok, "\(first.defects)")
        let s = slug(room)
        try seedTurn(db, session: "s1", turn: 3, room: room)

        let base = validPlan(room: room, session: "s1", turns: [1, 2])
        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: base.nodes + [
                .init(key: "f2", kind: "fact", title: "第三轮补充",
                      claim: "第三轮确认没有新的问题。",
                      sources: [a("session:s1#t3", "内容3")],
                      keywords: ["补充"], parent: "input"),
            ],
            edges: base.edges + [
                // f1 is re-declared identically (so it is unchanged) and gains
                // a relation; relation-only changes keep its revision.
                .init(from: "f1", to: "f2", kind: "supports",
                      evidence: [a("session:s1#t2", "内容2")]),
            ])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.count("note_revisions"), 6)
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND revision=1") {
            try db.bind($0, 1, "kn:\(s):fact:f1")
        }, 1)
        XCTAssertEqual(try db.scalarInt("""
            SELECT COUNT(*) FROM note_current_edges
             WHERE from_node=? AND to_node=? AND kind='supports'
            """) {
            try db.bind($0, 1, "kn:\(s):fact:f1")
            try db.bind($0, 2, "kn:\(s):fact:f2")
        }, 1)
        XCTAssertEqual(try db.refinementInbox(roomID: room).count, 0)
    }

    /// A key is a slug, not a node id: echoing `kn:<room>:<kind>:<key>` back as
    /// the key would nest ids forever, so it is refused as a G2 defect.
    func testNodeKeyMustBeABareSlugNotANodeID() throws {
        let (url, db) = try open("refine-key")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        let base = validPlan(room: room, session: "s1", turns: [1, 2])
        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: base.nodes.map { n in
                n.key == "f1"
                    ? ESISDatabase.RefinementNode(
                        key: "kn:\(slug(room)):fact:f1", kind: n.kind, title: n.title,
                        claim: n.claim, sources: n.sources, keywords: n.keywords,
                        conflict: n.conflict, parent: n.parent, replaces: n.replaces)
                    : n
            },
            edges: base.edges)
        let report = try db.applyRefinement(plan)
        XCTAssertFalse(report.ok)
        XCTAssertTrue(report.defects.contains { $0.code == "G2" }, "\(report.defects)")
        XCTAssertEqual(try db.count("note_current"), 0, "nothing is written")
    }

    func testPriorNodesMustBeDisposedAndMergeRecordsLineage() throws {
        let (url, db) = try open("refine-dispose")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        let topicID = "kn:\(s):topic:input"
        let digestID = "kn:\(s):digest:d1"
        let f1ID = "kn:\(s):fact:f1"
        let f2ID = "kn:\(s):fact:f2"

        let first = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "input", kind: "topic", title: "t", claim: "",
                      keywords: ["t"]),
                .init(key: "d1", kind: "digest", title: "d", claim: "d",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["d"], parent: "input"),
                .init(key: "f1", kind: "fact", title: "f1", claim: "f1",
                      sources: [a("session:s1#t1", "内容1")],
                      keywords: ["f1"], parent: "input"),
                .init(key: "f2", kind: "fact", title: "f2", claim: "f2",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["f2"], parent: "input"),
            ])
        XCTAssertTrue(try db.applyRefinement(first).ok)

        // Omitting f2 from a later plan keeps it unchanged; a node can only
        // disappear by explicit replacement or retirement.
        let incomplete = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "f1", kind: "fact", title: "f1", claim: "f1 up",
                      sources: [a("session:s1#t1", "内容1")],
                      keywords: ["f1"]),
            ],
            retained: [topicID, digestID])
        let kept = try db.applyRefinement(incomplete)
        XCTAssertTrue(kept.ok, "\(kept.defects)")
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND status='active'") {
            try db.bind($0, 1, f2ID)
        }, 1)
        XCTAssertEqual(try db.scalarInt("""
            SELECT COUNT(*) FROM note_current_edges
             WHERE from_node=? AND to_node=? AND kind='part_of'
            """) {
            try db.bind($0, 1, f1ID); try db.bind($0, 2, topicID)
        }, 1)

        // Merge f1 and f2 into a new fact with explicit lineage.
        let merged = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "m1", kind: "fact", title: "合并事实",
                      claim: "两条事实合并后仍是根因判断。",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["合并"], parent: "input",
                      replaces: [f1ID, f2ID]),
            ],
            retained: [topicID, digestID])
        let report = try db.applyRefinement(merged)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])

        let active = try db.scalarInt("SELECT COUNT(*) FROM note_current WHERE room_id=? AND status='active'") {
            try db.bind($0, 1, room)
        }
        XCTAssertEqual(active, 4) // brief + topic + digest + merged fact
        let mergeRows = try db.count("note_lineage")
        XCTAssertGreaterThanOrEqual(mergeRows, 2)
        let mergeCount = try db.scalarInt("SELECT COUNT(*) FROM note_lineage WHERE kind='merge'") { _ in }
        XCTAssertEqual(mergeCount, 2)
        // Old versions still exist (f1 was updated once before the merge).
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM note_revisions WHERE node_id IN (?,?)") {
            try db.bind($0, 1, f1ID); try db.bind($0, 2, f2ID)
        }, 3)
    }

    func testSupersedesToRetiredNodeBecomesReplacementLineage() throws {
        let (url, db) = try open("refine-supersede")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let first = try db.applyRefinement(
            validPlan(room: room, session: "s1", turns: [1, 2]))
        XCTAssertTrue(first.ok, "\(first.defects)")
        let s = slug(room)
        let c1ID = "kn:\(s):conclusion:c1"
        let f1ID = "kn:\(s):fact:f1"

        let second = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "c2", kind: "conclusion", title: "新结论",
                      claim: "新结论有效。", sources: [a("session:s1#t2", "内容2")],
                      keywords: ["新结论"], parent: "input"),
            ],
            edges: [
                .init(from: "c2", to: f1ID, kind: "derived_from",
                      evidence: [a("session:s1#t2", "内容2")]),
                .init(from: "c2", to: c1ID, kind: "supersedes",
                      evidence: [a("session:s1#t2", "内容2")]),
            ],
            retired: [c1ID])
        let report = try db.applyRefinement(second)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND status='retired'") {
            try db.bind($0, 1, c1ID)
        }, 1)
        XCTAssertEqual(try db.scalarInt("""
            SELECT COUNT(*) FROM note_lineage
             WHERE kind='replace' AND old_ref=? AND new_ref=?
            """) {
            try db.bind($0, 1, "node:\(c1ID)@1")
            try db.bind($0, 2, "node:kn:\(s):conclusion:c2@1")
        }, 1)
        // The supersedes edge is not kept current after the old node retires.
        XCTAssertEqual(try db.scalarInt("""
            SELECT COUNT(*) FROM note_current_edges WHERE kind='supersedes'
            """) { _ in }, 0)
    }

    func testRedundantRetiredWithReplacesIsNormalized() throws {
        let (url, db) = try open("refine-replaces-retired")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        XCTAssertTrue(try db.applyRefinement(
            validPlan(room: room, session: "s1", turns: [1, 2])).ok)
        let s = slug(room)
        let c1ID = "kn:\(s):conclusion:c1"
        let f1ID = "kn:\(s):fact:f1"
        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "c2", kind: "conclusion", title: "新结论",
                      claim: "新结论有效。", sources: [a("session:s1#t2", "内容2")],
                      keywords: ["新结论"], parent: "input", replaces: [c1ID]),
            ],
            edges: [
                .init(from: "c2", to: f1ID, kind: "derived_from",
                      evidence: [a("session:s1#t2", "内容2")]),
            ],
            retired: [c1ID])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND status='retired'") {
            try db.bind($0, 1, c1ID)
        }, 1)
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_lineage WHERE kind='replace'") { _ in }, 1)
    }

    func testRetainedNodeCanGainRelationUsingBareKey() throws {
        let (url, db) = try open("refine-retained-edge")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        XCTAssertTrue(try db.applyRefinement(
            validPlan(room: room, session: "s1", turns: [1, 2])).ok)
        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "f2", kind: "fact", title: "新事实",
                      claim: "新事实成立。", sources: [a("session:s1#t2", "内容2")],
                      keywords: ["新事实"], parent: "input"),
            ],
            edges: [
                .init(from: "d1", to: "f2", kind: "supplements",
                      evidence: [a("session:s1#t2", "内容2")]),
                .init(from: "f2", to: "f1", kind: "supports",
                      evidence: [a("session:s1#t2", "内容2")]),
            ])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.ok, "\(report.defects)")
        let s = slug(room)
        XCTAssertEqual(try db.scalarInt("""
            SELECT COUNT(*) FROM note_current_edges
             WHERE from_node=? AND to_node=? AND kind='supplements'
            """) {
            try db.bind($0, 1, "kn:\(s):digest:d1")
            try db.bind($0, 2, "kn:\(s):fact:f2")
        }, 1)
        XCTAssertEqual(try db.scalarInt("""
            SELECT COUNT(*) FROM note_current_edges
             WHERE from_node=? AND to_node=? AND kind='supports'
            """) {
            try db.bind($0, 1, "kn:\(s):fact:f2")
            try db.bind($0, 2, "kn:\(s):fact:f1")
        }, 1)
    }

    func testParaphrasedTurnQuoteIsReanchoredToWholeDigest() throws {
        let (url, db) = try open("refine-paraphrase")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1])
        let digest = "这是第一轮的完整过程摘要，说明根因来自配置变更。"
        _ = try db.execBinding(
            "UPDATE turn_digests SET digest=? WHERE session_id='s1' AND turn_index=1;"
        ) { try db.bind($0, 1, digest) }
        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "t", kind: "topic", title: "主题", claim: "",
                      keywords: ["主题"], parent: nil),
                .init(key: "f", kind: "fact", title: "根因",
                      claim: "根因来自配置变更。",
                      sources: [a("session:s1#t1", "第一轮完整过程摘要说明根因是配置变更")],
                      keywords: ["配置"], parent: "t"),
            ])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.ok, "\(report.defects)")
        let stmt = try db.prepare("""
            SELECT quote FROM note_sources
             WHERE source_ref='session:s1#t1' LIMIT 1;
            """)
        defer { sqlite3_finalize(stmt) }
        XCTAssertTrue(try db.stepRowOrDone(stmt))
        XCTAssertEqual(String(cString: sqlite3_column_text(stmt, 0)), digest)
    }

    func testDroppedTurnsLeaveInboxAndLineage() throws {
        let (url, db) = try open("refine-drop")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2, 3])
        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "d", kind: "digest", title: "d", claim: "d",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["d"]),
                .init(key: "f", kind: "fact", title: "f", claim: "f",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["f"]),
            ],
            dropped: ["session:s1#t3"])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementInbox(roomID: room).count, 0)
        let dropped = try db.scalarInt("SELECT COUNT(*) FROM note_lineage WHERE kind='not_retained' AND old_ref='session:s1#t3'") { _ in }
        XCTAssertEqual(dropped, 1)

        try seedTurn(db, session: "s1", turn: 4, room: room)
        XCTAssertEqual(try db.refinementInbox(roomID: room).map(\.turnIndex), [4])
    }

    // MARK: - Recheck propagation

    func testRecheckWalksDigestChainAndDetectsChangedSource() throws {
        let (url, db) = try open("refine-recheck")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "d", kind: "digest", title: "d", claim: "d",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["d"]),
                .init(key: "c", kind: "conclusion", title: "c", claim: "c",
                      sources: [], keywords: ["c"]),
            ],
            edges: [
                .init(from: "c", to: "d", kind: "derived_from",
                      evidence: [a("session:s1#t1", "内容1")]),
            ])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementRecheck(roomID: room), [])

        // Change the turn digest behind the digest node.
        _ = try db.execBinding("""
        UPDATE turn_digests SET digest='s1 第2轮 内容2 已更正' WHERE session_id='s1' AND turn_index=2;
        """) { _ in }
        let recheck = try db.refinementRecheck(roomID: room)
        let byNode = Dictionary(uniqueKeysWithValues: recheck.map { ($0.nodeID, $0.cause) })
        let s = slug(room)
        XCTAssertEqual(byNode["kn:\(s):digest:d"], "source_changed")
        XCTAssertEqual(byNode["kn:\(s):conclusion:c"], "basis")
        XCTAssertNil(byNode["kn:\(s):room_brief"], "the brief is a derived view; it is not a taint seed")
    }

    /// A knowledge-only generation keeps its old turn anchors as frozen
    /// evidence (their raw records stay in the backup), but a turn that is
    /// still IN this store — recorded after the generation was swapped in —
    /// must be validated like any other source: the mark may not switch every
    /// turn check off. Only an anchor that no longer resolves is skipped.
    func testKnowledgeOnlyGenerationStillValidatesTurnsPresentInTheStore() throws {
        let (url, db) = try open("refine-knowledge-only")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "d", kind: "digest", title: "d", claim: "d",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["d"]),
                .init(key: "c", kind: "conclusion", title: "c", claim: "c",
                      sources: [], keywords: ["c"]),
            ],
            edges: [
                .init(from: "c", to: "d", kind: "derived_from",
                      evidence: [a("session:s1#t1", "内容1")]),
            ])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.ok, "\(report.defects)")

        // The mark the knowledge-only build leaves on its new store.
        try db.markKnowledgeOnlyGeneration()
        XCTAssertTrue(db.isKnowledgeOnlyGeneration())
        // The turns still resolve here, so nothing is skipped and nothing is wrong.
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])
        XCTAssertEqual(try db.refinementRecheck(roomID: room), [])

        // A digest in this store moves → the recheck sees it (before the fix
        // the mark made every turn source invisible here).
        _ = try db.execBinding("""
        UPDATE turn_digests SET digest='s1 第2轮 内容2 已更正' WHERE session_id='s1' AND turn_index=2;
        """) { _ in }
        let recheck = try db.refinementRecheck(roomID: room)
        let byNode = Dictionary(uniqueKeysWithValues: recheck.map { ($0.nodeID, $0.cause) })
        let s = slug(room)
        XCTAssertEqual(byNode["kn:\(s):digest:d"], "source_changed")
        XCTAssertEqual(byNode["kn:\(s):conclusion:c"], "basis")

        // Once the raw turns are gone (the state the mark describes) the same
        // anchors are frozen evidence: not a defect, not a recheck seed.
        _ = try db.execBinding("DELETE FROM turn_digests;") { _ in }
        XCTAssertEqual(try db.refinementRecheck(roomID: room), [])
        let defects = try db.refinementDefects(roomID: room)
        XCTAssertFalse(
            defects.contains { $0.code == "G1" || $0.code == "G2" || $0.code == "G4" },
            "frozen anchors must not be reported: \(defects)")
    }

    // MARK: - Inbox, due rooms, room moves, migrations

    func testInboxAndDueRoomsFollowRoomEndNotSize() throws {
        let (url, db) = try open("refine-inbox")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(
            db, title: "旧房间", session: "s1", turns: [1], recordedAt: "700000000")
        let status = try db.refinementRooms(quietDays: 7, now: Date())
            .first { $0.spaceID == room }
        XCTAssertEqual(status?.turns, 1)
        XCTAssertEqual(status?.unrefined, 1)
        XCTAssertEqual(status?.due, true)
        XCTAssertEqual(try db.refinementInbox(roomID: room).count, 1)

        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "f", kind: "fact", title: "f", claim: "f",
                      sources: [a("session:s1#t1", "内容1")], keywords: ["f"]),
            ])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementInbox(roomID: room).count, 0)
        let after = try db.refinementRooms(quietDays: 7, now: Date())
            .first { $0.spaceID == room }
        XCTAssertEqual(after?.due, false, "a refined room with no new turns is not due")
    }

    func testReassignMovesTurnAndRecordsLineage() throws {
        let (url, db) = try open("refine-reassign")
        defer { db.close(); cleanup(url) }
        let from = try seedRoom(db, title: "其他", session: "s1", turns: [1, 2])
        let to = try seedRoom(db, title: "鼠须管", session: "s9", turns: [1])

        let moved = try db.reassignRefinementTurns(
            sessionID: "s1", turnIndices: [1], fromRoomID: from, toRoomID: to)
        XCTAssertEqual(moved, 1)
        XCTAssertEqual(try db.count("note_lineage"), 1)
        let stmt = try db.prepare("""
        SELECT space_id FROM space_turns WHERE session_id='s1' AND turn_index=1;
        """)
        defer { sqlite3_finalize(stmt) }
        XCTAssertTrue(try db.stepRowOrDone(stmt))
        XCTAssertEqual(String(cString: sqlite3_column_text(stmt, 0)), to)
    }

    func testRoomAuditReportsBoundaryAccidents() throws {
        let (url, db) = try open("refine-audit")
        defer { db.close(); cleanup(url) }
        // (s1,1) lands in two project rooms; (s2,1) gets one project + one nature room.
        let a = try seedRoom(db, title: "房间A", session: "s1", turns: [1])
        let b = try seedRoom(db, title: "房间B", session: "s1", turns: [1])
        let c = try seedRoom(db, title: "房间C", session: "s2", turns: [1])
        for (id, axis) in [(a, "project"), (b, "project"), (c, "nature")] {
            _ = try db.execBinding("UPDATE spaces SET axis=? WHERE space_id=?;") {
                try db.bind($0, 1, axis)
                try db.bind($0, 2, id)
            }
        }
        for (session, turn, room) in [("s2", 1, a), ("s1", 1, c), ("s7", 5, a)] {
            _ = try db.execBinding("""
            INSERT INTO space_turns(session_id, turn_index, space_id, assigned_by, assigned_at)
            VALUES(?,?,?,?,?);
            """) {
                try db.bind($0, 1, session)
                try db.bind($0, 2, Int64(turn))
                try db.bind($0, 3, room)
                try db.bind($0, 4, "content")
                try db.bind($0, 5, "2026-12-30T00:00:00Z")
            }
        }
        // A digest turn that was never assigned to any room.
        _ = try db.execBinding("""
        INSERT INTO turn_digests(session_id, turn_index, digest, keywords, created_at)
        VALUES('s9', 1, 's9 第1轮 内容1', 'kw', '820000000');
        """) { _ in }

        let audit = try db.refinementRoomAudit()
        XCTAssertEqual(audit.turnsWithDigest, 3)
        XCTAssertEqual(audit.unassigned, 1)
        XCTAssertEqual(audit.unassignedSamples.map(\.ref), ["session:s9#t1"])
        XCTAssertEqual(audit.unassignedSamples.first?.preview, "s9 第1轮 内容1")
        XCTAssertNotNil(audit.unassignedSamples.first?.recordedAt)
        XCTAssertEqual(audit.sameAxisConflicts, 1)
        XCTAssertEqual(audit.sameAxisConflictSamples.map(\.ref), ["session:s1#t1"])
        XCTAssertEqual(audit.sameAxisConflictSamples.first?.axis, "project")
        XCTAssertEqual(audit.sameAxisConflictSamples.first?.rooms, [a, b].sorted())
        XCTAssertEqual(audit.overTwoRooms, 1)
        XCTAssertEqual(audit.orphanAssignments, 1)
        XCTAssertEqual(audit.roomsWithoutAxis, [])
    }

    func testSchemaV69UpgradesThroughV70V71ToV72() throws {
        let oldURL = tempURL("v69")
        defer { cleanup(oldURL) }
        let old = try ESISDatabase(url: oldURL)
        try old.createCurrentSchemaV69()
        XCTAssertEqual(try old.schemaVersion(), 69)
        try old.applyRefinementSchemaV70()
        XCTAssertEqual(try old.schemaVersion(), 70)
        try old.runMigrations()
        XCTAssertEqual(try old.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertEqual(try old.count("note_current"), 0)
        XCTAssertTrue(try old.integrityCheck())
        old.close()

        let (url, db) = try open("fresh")
        defer { db.close(); cleanup(url) }
        XCTAssertEqual(try db.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertEqual(try db.count("note_current"), 0)
    }

    func testV71RefinementStoreUpgradesToV72KeepingNodesAndEdges() throws {
        let url = tempURL("v71")
        defer { cleanup(url) }
        let db = try ESISDatabase(url: url)
        defer { db.close() }
        try db.createCurrentSchemaV69()
        try db.applyRefinementSchemaV70()
        try db.applyRefinementKnowledgeSchemaV71()
        XCTAssertEqual(try db.schemaVersion(), 71)
        _ = try db.execBinding("""
        INSERT INTO refine_nodes(node_id, room_id, kind, title, body, keywords,
                                 conflict, created_at, supersedes)
        VALUES('kn:x:topic:1', NULL, 'topic', 't', 'c', NULL, 0, '0', NULL);
        """) { _ in }
        _ = try db.execBinding("""
        INSERT INTO refine_nodes(node_id, room_id, kind, title, body, keywords,
                                 conflict, created_at, supersedes)
        VALUES('kn:x:room_brief', NULL, 'room_brief', 't', 'b', NULL, 0, '0', NULL);
        """) { _ in }
        _ = try db.execBinding("""
        INSERT INTO refine_edges(from_node, to_node, kind, evidence)
        VALUES('kn:x:topic:1', 'kn:x:room_brief', 'part_of', NULL);
        """) { _ in }
        try db.runMigrations()
        XCTAssertEqual(try db.schemaVersion(), ESISDatabase.currentSchemaVersion)
        XCTAssertEqual(try db.count("refine_nodes"), 2)
        XCTAssertEqual(try db.count("refine_node_versions"), 2)
        XCTAssertEqual(try db.count("refine_edges"), 1)
        XCTAssertTrue(try db.integrityCheck())
    }

    // MARK: - Batch scope and the engine loop

    /// Batch guardrail: no --turns = 120; anything asked is clamped to 20…120.
    /// A bare prompt must not take the whole inbox, and 3/10-turn batches
    /// must not turn a 4000-turn inbox into hundreds of rounds.
    func testPromptBatchGuardrailDefaultsAndClampsTurns() {
        XCTAssertEqual(ESISDatabase.refinementPromptBatchTurns(nil), 120)
        XCTAssertEqual(ESISDatabase.refinementPromptBatchTurns(0), 120)
        XCTAssertEqual(ESISDatabase.refinementPromptBatchTurns(-5), 120)
        XCTAssertEqual(ESISDatabase.refinementPromptBatchTurns(3), 20)
        XCTAssertEqual(ESISDatabase.refinementPromptBatchTurns(10), 20)
        XCTAssertEqual(ESISDatabase.refinementPromptBatchTurns(40), 40)
        XCTAssertEqual(ESISDatabase.refinementPromptBatchTurns(80), 80)
        XCTAssertEqual(ESISDatabase.refinementPromptBatchTurns(500), 120)
    }

    func testBatchScopeRefinesOnlyTheGivenTurnsThenDropsAChatterTurn() throws {
        let (url, db) = try open("refine-batch")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2, 3])

        // The batch input names only the first two turns.
        let input = try db.refinementInput(roomID: room, turnLimit: 2)
        XCTAssertEqual(input.newTurns.map(\.turnIndex), [1, 2])
        XCTAssertEqual(input.scopeTurns, ["session:s1#t1", "session:s1#t2"])

        let batch = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "t", kind: "topic", title: "t", claim: "",
                      keywords: ["t"]),
                .init(key: "d", kind: "digest", title: "d", claim: "d",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["d"], parent: "t"),
                .init(key: "f", kind: "fact", title: "f", claim: "f",
                      sources: [a("session:s1#t1", "内容1")],
                      keywords: ["f"], parent: "t"),
            ],
            scopeTurns: ["session:s1#t1", "session:s1#t2"])
        let first = try db.applyRefinement(batch)
        XCTAssertTrue(first.ok, "\(first.defects)")
        XCTAssertEqual(try db.refinementInbox(roomID: room).map(\.turnIndex), [3])
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])

        // Second batch: the remaining turn is chatter — drop it, keep the rest.
        let s = slug(room)
        let topicID = "kn:\(s):topic:t"
        let digestID = "kn:\(s):digest:d"
        let factID = "kn:\(s):fact:f"
        let second = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [], retained: [topicID, digestID, factID],
            dropped: ["session:s1#t3"], scopeTurns: ["session:s1#t3"])
        let report = try db.applyRefinement(second)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementInbox(roomID: room).count, 0)
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])
        let dropped = try db.scalarInt(
            "SELECT COUNT(*) FROM note_lineage WHERE kind='not_retained' AND old_ref='session:s1#t3'") { _ in }
        XCTAssertEqual(dropped, 1)
        // The retained knowledge is still there.
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE room_id=? AND status='active'") {
            try db.bind($0, 1, room)
        }, 4) // brief + topic + digest + fact
    }

    func testScopeTurnOutsideTheRoomIsRefused() throws {
        let (url, db) = try open("refine-scope")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        _ = try seedRoom(db, title: "别的房间", session: "s2", turns: [1])

        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "f", kind: "fact", title: "f", claim: "f",
                      sources: [a("session:s1#t1", "内容1")], keywords: ["f"]),
            ],
            scopeTurns: ["session:s1#t1", "session:s2#t1"])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.defects.contains { $0.code == "G2" && $0.detail.contains("scope turn") },
                      "\(report.defects)")
        XCTAssertEqual(try db.count("note_current"), 0)
    }

    func testMissingScopedTurnDetailCarriesDigestPreview() throws {
        let (url, db) = try open("refine-scope-preview")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "f", kind: "fact", title: "f", claim: "f",
                      sources: [a("session:s1#t1", "内容1")], keywords: ["f"]),
            ],
            scopeTurns: ["session:s1#t1", "session:s1#t2"])
        let report = try db.applyRefinement(plan)
        let defect = report.defects.first {
            $0.detail.contains("neither anchored nor dropped")
        }
        XCTAssertNotNil(defect, "\(report.defects)")
        // A bare ref is a pointer; the detail has to say what the turn is.
        XCTAssertTrue(defect?.detail.contains("s1 第2轮 内容2") ?? false,
                      "\(String(describing: defect))")
    }

    func testFocusedInputKeepsMatchingNodeParentAndNeighbour() {
        func node(_ id: String, kind: String, title: String, parent: String? = nil) -> ESISDatabase.RefinementInput.Node {
            .init(
                nodeID: id, revision: 1, kind: kind, title: title, body: title,
                keywords: [title], conflict: false, parent: parent, sources: [])
        }
        let nodes = [
            node("topic", kind: "topic", title: "配置"),
            node("fact", kind: "fact", title: "鼠须管 配置 根因", parent: "topic"),
            node("dep", kind: "digest", title: "配置 验证 过程", parent: "topic"),
        ] + (0..<60).map { node("noise\($0)", kind: "fact", title: "无关条目\($0)") }
        let input = ESISDatabase.RefinementInput(
            roomID: "room", roomTitle: "房间", brief: "b", briefKeywords: ["b"],
            nodes: nodes,
            edges: [.init(
                fromNode: "fact", toNode: "dep", kind: "derived_from",
                evidence: [])],
            newTurns: [.init(
                ref: "session:s#t1", sessionID: "s", turnIndex: 1,
                digest: "鼠须管 配置 根因", recordedAt: nil)],
            scopeTurns: ["session:s#t1"])

        let focused = ESISDatabase.refinementFocusedInput(input, limit: 5)
        XCTAssertLessThanOrEqual(focused.nodes.count, 5)
        XCTAssertTrue(focused.nodes.contains { $0.nodeID == "fact" })
        XCTAssertTrue(focused.nodes.contains { $0.nodeID == "topic" })
        XCTAssertTrue(focused.nodes.contains { $0.nodeID == "dep" })
        XCTAssertTrue(focused.edges.contains {
            $0.fromNode == "fact" && $0.toNode == "dep"
        })
    }

    func testPlanCodecDecodesSnakeCasePlanAndScope() throws {
        let json = """
        {"room": {"id": "space-x"}, "brief": "b", "brief_keywords": ["k"],
         "nodes": [{"key": "f", "kind": "fact", "title": "t", "claim": "c",
                    "sources": [{"ref": "session:s1#t1", "quote": "内容1"}],
                    "keywords": ["kw"]}],
         "edges": [], "retained": [], "retired": [], "dropped": [],
         "scope_turns": ["session:s1#t1"]}
        """
        let plan = try ESISDatabase.RefinementPlanCodec.decode(
            Data(json.utf8), roomID: "fallback")
        XCTAssertEqual(plan.roomID, "space-x")
        XCTAssertEqual(plan.nodes.count, 1)
        XCTAssertEqual(plan.nodes[0].sources.first?.quote, "内容1")
        XCTAssertEqual(plan.scopeTurns, ["session:s1#t1"])
        XCTAssertEqual(plan.briefKeywords, ["k"])
    }

    func testPartOfEdgeDeclaresOrConfirmsParentAndConflictIsRefused() throws {
        let (url, db) = try open("refine-partof")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])

        // A part_of edge that conflicts with `parent` is refused.
        let conflicting = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "t1", kind: "topic", title: "t1", claim: "", keywords: ["t1"]),
                .init(key: "t2", kind: "topic", title: "t2", claim: "", keywords: ["t2"]),
                .init(key: "f", kind: "fact", title: "f", claim: "f",
                      sources: [a("session:s1#t1", "内容1")], keywords: ["f"], parent: "t1"),
            ],
            edges: [.init(from: "f", to: "t2", kind: "part_of")])
        let refused = try db.applyRefinement(conflicting)
        XCTAssertTrue(refused.defects.contains { $0.code == "G7" }, "\(refused.defects)")
        XCTAssertEqual(try db.count("note_current"), 0)

        // A part_of edge may also stand in for `parent`.
        let implicit = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "t1", kind: "topic", title: "t1", claim: "", keywords: ["t1"]),
                .init(key: "d", kind: "digest", title: "d", claim: "d",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["d"]),
                .init(key: "f", kind: "fact", title: "f", claim: "f",
                      sources: [a("session:s1#t1", "内容1")], keywords: ["f"]),
            ],
            edges: [
                .init(from: "d", to: "t1", kind: "part_of"),
                .init(from: "f", to: "t1", kind: "part_of"),
            ])
        let report = try db.applyRefinement(implicit)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])
    }

    // MARK: - Recompose (rebuild one topic subtree)

    func testRecomposeRequiresEveryScopeNodeDisposed() throws {
        let (url, db) = try open("refine-recompose-scope")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        XCTAssertTrue(try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2])).ok)

        let topic = "kn:\(s):topic:input"
        let d1 = "kn:\(s):digest:d1"
        let f1 = "kn:\(s):fact:f1"
        let c1 = "kn:\(s):conclusion:c1"
        let scope = [topic, d1, f1, c1]

        // Same graph as it stands, but c1 is simply left out: in a recompose
        // the subtree must be disposed explicitly — omission (the ordinary
        // refinement default "leave it as it is") is not a disposition.
        let omission = ESISDatabase.RefinementPlan(
            roomID: room,
            brief: "这是一个关于输入法修复的房间：根因是配置，不是字库损坏。",
            briefKeywords: ["鼠须管", "修复"],
            nodes: [
                .init(key: "input", kind: "topic", title: "输入法修复",
                      claim: "", keywords: ["鼠须管"], parent: nil),
                .init(key: "d1", kind: "digest", title: "过程压缩",
                      claim: "先复现问题，再核查配置并重启验证。",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["过程"], parent: "input"),
                .init(key: "f1", kind: "fact", title: "根因",
                      claim: "根因是配置问题。",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input"),
            ],
            scopeTurns: ["session:s1#t1", "session:s1#t2"],
            scopeNodes: scope)
        let refused = try db.applyRefinement(omission)
        XCTAssertTrue(refused.defects.contains { $0.code == "G16" && $0.detail.contains(c1) },
                      "\(refused.defects)")
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND status='active'") {
            try db.bind($0, 1, c1)
        }, 1, "a refused recompose must write nothing")

        // Naming c1 in `retired` is a disposition: the same plan goes through.
        let retired = ESISDatabase.RefinementPlan(
            roomID: room,
            brief: "这是一个关于输入法修复的房间：根因是配置，不是字库损坏。",
            briefKeywords: ["鼠须管", "修复"],
            nodes: omission.nodes,
            retired: [c1],
            scopeTurns: ["session:s1#t1", "session:s1#t2"],
            scopeNodes: scope)
        let report = try db.applyRefinement(retired)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND status='retired'") {
            try db.bind($0, 1, c1)
        }, 1)
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_lineage WHERE kind='retire' AND old_ref LIKE ?") {
            try db.bind($0, 1, "%conclusion:c1@1")
        }, 1)
    }

    /// A slice recompose covers an explicit subset of a topic's children;
    /// the other children stay outside the scope and are left untouched.
    func testRecomposeSliceCoversOnlyTheNamedChildren() throws {
        let (url, db) = try open("refine-recompose-slice")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        XCTAssertTrue(try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2])).ok)
        let topic = "kn:\(s):topic:input"
        let d1 = "kn:\(s):digest:d1"
        let f1 = "kn:\(s):fact:f1"
        let c1 = "kn:\(s):conclusion:c1"

        let rec = try db.refinementRecomposition(
            roomID: room, topic: "input", sliceNodeIDs: [f1, c1])
        XCTAssertTrue(rec.isSlice)
        XCTAssertEqual(rec.topicID, topic)
        XCTAssertEqual(Set(rec.scopeNodeIDs), Set([f1, c1]))
        XCTAssertEqual(rec.input.nodes.map(\.nodeID).sorted(), [c1, f1].sorted())
        XCTAssertEqual(rec.input.scopeTurns, ["session:s1#t2"])

        // Only the slice's nodes have to be disposed; d1 and the topic stay.
        let merged = ESISDatabase.RefinementPlan(
            roomID: room,
            brief: "这是一个关于输入法修复的房间：根因是配置，不是字库损坏。",
            briefKeywords: ["鼠须管", "修复"],
            nodes: [
                .init(key: "input-root-cause", kind: "conclusion",
                      title: "根因是配置问题，不是字库损坏",
                      claim: "根因是配置未生效，不是字库损坏。",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input",
                      replaces: [f1, c1]),
            ],
            scopeTurns: ["session:s1#t2"],
            scopeNodes: [f1, c1])
        let report = try db.applyRefinement(merged)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND status='active'") {
            try db.bind($0, 1, d1)
        }, 1, "a node outside the slice stays active")
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND status='active'") {
            try db.bind($0, 1, "kn:\(s):conclusion:input-root-cause")
        }, 1)
    }

    func testRecomposeSplitsMergesAndRetiresASubtree() throws {
        let (url, db) = try open("refine-recompose-split")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        XCTAssertTrue(try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2])).ok)

        let topic = "kn:\(s):topic:input"
        let d1 = "kn:\(s):digest:d1"
        let f1 = "kn:\(s):fact:f1"
        let c1 = "kn:\(s):conclusion:c1"

        // Recompose the whole subtree: d1 is replaced by a shorter digest,
        // f1 is split into two atomic facts, c1 is rewritten to rest on both,
        // and the old topic is restated (folded back as retained).
        let recomposed = ESISDatabase.RefinementPlan(
            roomID: room,
            brief: "这是一个关于输入法修复的房间：根因是配置，不是字库损坏。",
            briefKeywords: ["鼠须管", "修复"],
            nodes: [
                .init(key: "input", kind: "topic", title: "输入法修复",
                      claim: "", keywords: ["鼠须管"], parent: nil),
                .init(key: "d2", kind: "digest", title: "过程压缩",
                      claim: "复现、核查配置、重启验证。",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["过程"], parent: "input", replaces: [d1]),
                .init(key: "f1a", kind: "fact", title: "根因一",
                      claim: "根因是配置问题。",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input", replaces: [f1]),
                .init(key: "f1b", kind: "fact", title: "根因二",
                      claim: "配置改动需要重启才生效。",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["重启"], parent: "input", replaces: [f1]),
                .init(key: "c1", kind: "conclusion", title: "结论",
                      claim: "不是字库损坏，是配置未生效。",
                      keywords: ["字库"], parent: "input"),
            ],
            edges: [
                .init(from: "c1", to: "f1a", kind: "derived_from",
                      evidence: [a("session:s1#t2", "内容2")]),
                .init(from: "c1", to: "f1b", kind: "derived_from",
                      evidence: [a("session:s1#t2", "内容2")]),
                .init(from: "c1", to: "d2", kind: "derived_from",
                      evidence: [a("session:s1#t1", "内容1")]),
            ],
            scopeTurns: ["session:s1#t1", "session:s1#t2"],
            scopeNodes: [topic, d1, f1, c1])
        let report = try db.applyRefinement(recomposed)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])

        // f1 → f1a + f1b is a split; d1 → d2 is a plain replacement.
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_lineage WHERE kind='split' AND old_ref LIKE ?") {
            try db.bind($0, 1, "%fact:f1@1")
        }, 2)
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_lineage WHERE kind='replace' AND old_ref LIKE ?") {
            try db.bind($0, 1, "%digest:d1@1")
        }, 1)
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id IN (?,?) AND status='active'") {
            try db.bind($0, 1, "kn:\(s):fact:f1a"); try db.bind($0, 2, "kn:\(s):fact:f1b")
        }, 2)
        // The old versions are history, not deleted.
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_revisions WHERE node_id=?") {
            try db.bind($0, 1, f1)
        }, 1)

        // And the recomposition input exposes the subtree as one unit.
        let rec = try db.refinementRecomposition(roomID: room, topic: "input")
        XCTAssertEqual(Set(rec.scopeNodeIDs), [topic, "kn:\(s):digest:d2",
                                               "kn:\(s):fact:f1a", "kn:\(s):fact:f1b", c1])
        XCTAssertEqual(rec.input.scopeTurns.sorted(), ["session:s1#t1", "session:s1#t2"])
        XCTAssertEqual(rec.input.newTurns.count, 2)
    }

    func testRetiringAPremiseStillUsedByARetainedNodeIsRefused() throws {
        let (url, db) = try open("refine-premise-retire")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        XCTAssertTrue(try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2])).ok)
        let f1 = "kn:\(s):fact:f1"
        let c1 = "kn:\(s):conclusion:c1"
        let d1 = "kn:\(s):digest:d1"

        // c1 is left untouched (retained) but still derives from f1: retiring
        // the premise would silently cut the grounding chain.
        let retirePremise = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [], retired: [f1])
        let refused = try db.applyRefinement(retirePremise)
        XCTAssertTrue(refused.defects.contains { $0.code == "G17" && $0.detail.contains(c1) },
                      "\(refused.defects)")
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND status='active'") {
            try db.bind($0, 1, f1)
        }, 1)

        // Rewriting the dependent in the same plan (re-anchoring its basis on
        // the digest) lets the premise retire.
        let rewritten = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "c1", kind: "conclusion", title: "结论",
                      claim: "不是字库损坏。", sources: [a("session:s1#t2", "内容2")],
                      keywords: ["字库"], parent: "input"),
            ],
            edges: [
                .init(from: "c1", to: d1, kind: "derived_from",
                      evidence: [a("session:s1#t2", "内容2")]),
            ],
            retained: ["kn:\(s):topic:input", d1],
            retired: [f1])
        let ok = try db.applyRefinement(rewritten)
        XCTAssertTrue(ok.ok, "\(ok.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])
    }

    // MARK: - Integration (merge) guardrails

    /// A premise, its conclusion and the digest they came from can be
    /// consolidated into one knowledge node: the basis is then inside the
    /// claim, so no basis edge is required (G13), while lineage records a
    /// 3-way merge and every source quote of the merged nodes is carried.
    func testConsolidatedNodeMayHoldItsOwnBasisWithoutABasisEdge() throws {
        let (url, db) = try open("refine-consolidate")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        let base = validPlan(room: room, session: "s1", turns: [1, 2])
        XCTAssertTrue(try db.applyRefinement(base).ok)

        let topic = "kn:\(s):topic:input"
        let d1 = "kn:\(s):digest:d1"
        let f1 = "kn:\(s):fact:f1"
        let c1 = "kn:\(s):conclusion:c1"

        // t2 is quoted twice — the longer quote contains the short one; the
        // merged source keeps one quote per ref, the covering one.
        let consolidated = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: [
                .init(key: "input", kind: "topic", title: "输入法修复",
                      claim: "", keywords: ["鼠须管"], parent: nil),
                .init(key: "input-root-cause", kind: "conclusion",
                      title: "根因是配置问题，不是字库损坏",
                      claim: "先复现再核查配置并重启验证：根因是配置未生效，不是字库损坏。",
                      sources: [
                        a("session:s1#t1", "内容1"),
                        a("session:s1#t2", "内容2"),
                        a("session:s1#t2", "第2轮 内容2"),
                      ],
                      keywords: ["根因", "字库"], parent: "input",
                      replaces: [d1, f1, c1]),
            ],
            scopeTurns: ["session:s1#t1", "session:s1#t2"],
            scopeNodes: [topic, d1, f1, c1])
        let report = try db.applyRefinement(consolidated)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])

        let merged = "kn:\(s):conclusion:input-root-cause"
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND status='active'") {
            try db.bind($0, 1, merged)
        }, 1)
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_lineage WHERE kind='merge' AND new_ref LIKE ?") {
            try db.bind($0, 1, "%conclusion:input-root-cause@1")
        }, 3)
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_sources WHERE note_id=?") {
            try db.bind($0, 1, "\(merged)@1")
        }, 2)
        XCTAssertEqual(try rawText(url,
            "SELECT quote FROM note_sources WHERE note_id='\(merged)@1' AND source_ref='session:s1#t2';"),
            "第2轮 内容2")
        // No basis edge is required: the basis sits inside the claim.
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current_edges WHERE from_node=? AND kind<>'part_of'") {
            try db.bind($0, 1, merged)
        }, 0)
    }

    /// Basis and conclusion merged: a reasoning claim that absorbs the fact /
    /// condition nodes it was drawn from holds its basis inside the claim —
    /// no separate basis edge is required, even when none existed before.
    func testReasoningNodeAbsorbingPremiseFactsNeedsNoBasisEdge() throws {
        let (url, db) = try open("refine-absorbed-premise")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        let base = ESISDatabase.RefinementPlan(
            roomID: room, brief: "关于输入法修复。", briefKeywords: ["鼠须管"],
            nodes: [
                .init(key: "input", kind: "topic", title: "输入法修复",
                      claim: "", keywords: ["鼠须管"], parent: nil),
                .init(key: "f1", kind: "fact", title: "复现",
                      claim: "问题可复现。", sources: [a("session:s1#t1", "内容1")],
                      keywords: ["复现"], parent: "input"),
                .init(key: "f2", kind: "fact", title: "根因",
                      claim: "根因是配置。", sources: [a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input"),
            ])
        XCTAssertTrue(try db.applyRefinement(base).ok)
        let f1 = "kn:\(s):fact:f1"
        let f2 = "kn:\(s):fact:f2"
        let merged = ESISDatabase.RefinementPlan(
            roomID: room, brief: "关于输入法修复。", briefKeywords: ["鼠须管"],
            nodes: [
                .init(key: "root-cause", kind: "conclusion", title: "根因结论",
                      claim: "问题可复现，根因是配置。",
                      sources: [], keywords: ["根因"], parent: "input",
                      replaces: [f1, f2]),
            ])
        let report = try db.applyRefinement(merged)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])
    }

    /// Internalised basis carries through a rewrite: a reasoning node that
    /// replaces an internalised-basis node keeps its basis inside the claim
    /// and does not trip G13.
    func testInternalisedBasisCarriesThroughRewrite() throws {
        let (url, db) = try open("refine-internalised-rewrite")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        let base = validPlan(room: room, session: "s1", turns: [1, 2])
        XCTAssertTrue(try db.applyRefinement(base).ok)
        let merged = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: [
                .init(key: "input-root-cause", kind: "conclusion",
                      title: "根因是配置问题，不是字库损坏",
                      claim: "先复现再核查配置并重启验证：根因是配置未生效，不是字库损坏。",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input",
                      replaces: ["kn:\(s):digest:d1", "kn:\(s):fact:f1", "kn:\(s):conclusion:c1"]),
            ],
            scopeTurns: ["session:s1#t1", "session:s1#t2"])
        XCTAssertTrue(try db.applyRefinement(merged).ok)
        let old = "kn:\(s):conclusion:input-root-cause"
        let rewrite = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: [
                .init(key: "root-cause-rewritten", kind: "conclusion",
                      title: "根因（改写）",
                      claim: "先复现再核查配置并重启验证：根因是配置未生效，不是字库损坏。",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input", replaces: [old]),
            ])
        let report = try db.applyRefinement(rewrite)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])
    }

    /// A split (one old node → several new nodes) gives each heir its own
    /// sources; auto-inheritance applies only to a single heir (merge /
    /// replace), otherwise every piece would inherit the whole old source
    /// list.
    func testSplitHeirsKeepTheirOwnSources() throws {
        let (url, db) = try open("refine-split-sources")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        let base = ESISDatabase.RefinementPlan(
            roomID: room, brief: "关于输入法修复。", briefKeywords: ["鼠须管"],
            nodes: [
                .init(key: "input", kind: "topic", title: "输入法修复",
                      claim: "", keywords: ["鼠须管"], parent: nil),
                .init(key: "d1", kind: "digest", title: "过程",
                      claim: "先复现再核查配置。",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["过程"], parent: "input"),
                .init(key: "f1", kind: "fact", title: "根因",
                      claim: "根因是配置。", sources: [a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input"),
            ])
        XCTAssertTrue(try db.applyRefinement(base).ok)
        let d1 = "kn:\(s):digest:d1"
        let split = ESISDatabase.RefinementPlan(
            roomID: room, brief: "关于输入法修复。", briefKeywords: ["鼠须管"],
            nodes: [
                .init(key: "d1a", kind: "digest", title: "复现",
                      claim: "先复现问题。", sources: [a("session:s1#t1", "内容1")],
                      keywords: ["复现"], parent: "input", replaces: [d1]),
                .init(key: "d1b", kind: "digest", title: "核查",
                      claim: "再核查配置。", sources: [a("session:s1#t2", "内容2")],
                      keywords: ["核查"], parent: "input", replaces: [d1]),
            ])
        let report = try db.applyRefinement(split)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_sources WHERE note_id=?") {
            try db.bind($0, 1, "kn:\(s):digest:d1a@1")
        }, 1, "a split heir carries only the source it named")
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_sources WHERE note_id=?") {
            try db.bind($0, 1, "kn:\(s):digest:d1b@1")
        }, 1, "a split heir carries only the source it named")
    }

    /// A basis internalised by an earlier committed merge stays internalised:
    /// a later plan from another scope must not be refused with G13 for that
    /// node (the exemption is durable, not per-plan).
    func testInternalisedBasisSurvivesIntoLaterPlans() throws {
        let (url, db) = try open("refine-consolidate-later")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        let base = validPlan(room: room, session: "s1", turns: [1, 2])
        XCTAssertTrue(try db.applyRefinement(base).ok)
        let consolidated = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: [
                .init(key: "input-root-cause", kind: "conclusion",
                      title: "根因是配置问题，不是字库损坏",
                      claim: "先复现再核查配置并重启验证：根因是配置未生效，不是字库损坏。",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input",
                      replaces: ["kn:\(s):digest:d1", "kn:\(s):fact:f1", "kn:\(s):conclusion:c1"]),
            ],
            scopeTurns: ["session:s1#t1", "session:s1#t2"])
        XCTAssertTrue(try db.applyRefinement(consolidated).ok)
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])

        // Later plan, unrelated scope: one new fact and a new brief.
        let later = ESISDatabase.RefinementPlan(
            roomID: room, brief: "更新后的 brief：根因是配置。", briefKeywords: ["根因"],
            nodes: [
                .init(key: "f2", kind: "fact", title: "补充事实",
                      claim: "重启之后配置生效。",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["重启"], parent: "input"),
            ])
        let second = try db.applyRefinement(later)
        XCTAssertTrue(second.ok, "\(second.defects)")
    }

    /// A merge inherits the replaced nodes' sources: the plan only lists the
    /// quotes it adds, the guardrail carries every old quote into the new
    /// node (a ref already present keeps the longer quote; otherwise the
    /// whole source text). No evidence disappears silently, and the model
    /// need not echo dozens of refs.
    func testMergeInheritsTheReplacedNodesSources() throws {
        let (url, db) = try open("refine-merge-evidence")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        let base = validPlan(room: room, session: "s1", turns: [1, 2])
        XCTAssertTrue(try db.applyRefinement(base).ok)
        let topic = "kn:\(s):topic:input"
        let d1 = "kn:\(s):digest:d1"
        let f1 = "kn:\(s):fact:f1"
        let c1 = "kn:\(s):conclusion:c1"

        // The merged node only quotes t2; the t1 quote of the digested
        // process is carried over by the guardrail, not by the model.
        let merged = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: [
                .init(key: "input", kind: "topic", title: "输入法修复",
                      claim: "", keywords: ["鼠须管"], parent: nil),
                .init(key: "input-root-cause", kind: "conclusion",
                      title: "根因是配置问题，不是字库损坏",
                      claim: "根因是配置未生效，不是字库损坏。",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input",
                      replaces: [d1, f1, c1]),
            ],
            scopeTurns: ["session:s1#t1", "session:s1#t2"],
            scopeNodes: [topic, d1, f1, c1])
        let report = try db.applyRefinement(merged)
        XCTAssertTrue(report.ok, "unexpected defects: \(report.defects)")
        let newID = "kn:\(s):conclusion:input-root-cause"
        XCTAssertEqual(try db.scalarInt("""
            SELECT COUNT(*) FROM note_sources
             WHERE note_id = (SELECT note_id FROM note_revisions
                                  WHERE node_id = ? AND revision = 1)
               AND source_ref = 'session:s1#t1' AND quote = '内容1'
            """) { try db.bind($0, 1, newID) }, 1,
            "the t1 quote of the digested process is inherited")
        XCTAssertEqual(try db.scalarInt("""
            SELECT COUNT(*) FROM note_sources
             WHERE note_id = (SELECT note_id FROM note_revisions
                                  WHERE node_id = ? AND revision = 1)
               AND source_ref = 'session:s1#t2'
            """) { try db.bind($0, 1, newID) }, 1)
    }

    /// G19: two conflicting claims cannot be melted into one claim.
    func testConflictingClaimsCannotBeMergedIntoOneClaim() throws {
        let (url, db) = try open("refine-merge-conflict")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        let base = validPlan(room: room, session: "s1", turns: [1, 2])
        XCTAssertTrue(try db.applyRefinement(base).ok)
        let f1 = "kn:\(s):fact:f1"

        // A conflicting second claim, kept alongside f1.
        let addConflict = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: [
                .init(key: "f2", kind: "fact", title: "相反说法",
                      claim: "根因是字库损坏。",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["字库"], conflict: true, parent: "input"),
            ],
            edges: [
                .init(from: "f2", to: f1, kind: "conflicts_with",
                      evidence: [a("session:s1#t2", "内容2")]),
            ])
        let added = try db.applyRefinement(addConflict)
        XCTAssertTrue(added.ok, "\(added.defects)")
        let f2 = "kn:\(s):fact:f2"

        // Merging both sides into a single claim would dissolve the conflict.
        let merge = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: [
                .init(key: "f12", kind: "fact", title: "合并说法",
                      claim: "根因可能是配置或字库。",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input",
                      replaces: [f1, f2]),
            ])
        let refused = try db.applyRefinement(merge)
        XCTAssertTrue(refused.defects.contains { $0.code == "G19" }, "\(refused.defects)")
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current WHERE node_id=? AND status='active'") {
            try db.bind($0, 1, f2)
        }, 1)
    }

    /// A retained dependent's basis edge follows a merged premise onto the
    /// node that now carries it (dependency re-anchoring) instead of G17.
    func testRetainedDependentBasisFollowsAMergedPremise() throws {
        let (url, db) = try open("refine-reanchor")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "房间", session: "s1", turns: [1, 2])
        let s = slug(room)
        let base = validPlan(room: room, session: "s1", turns: [1, 2])
        XCTAssertTrue(try db.applyRefinement(base).ok)
        let f1 = "kn:\(s):fact:f1"
        let c1 = "kn:\(s):conclusion:c1"

        // f1 is rewritten into a new node; c1 is left untouched.
        let rewritten = ESISDatabase.RefinementPlan(
            roomID: room, brief: base.brief, briefKeywords: base.briefKeywords,
            nodes: [
                .init(key: "f1-revised", kind: "fact", title: "根因（改写）",
                      claim: "根因是配置未生效。",
                      sources: [a("session:s1#t2", "内容2")],
                      keywords: ["根因"], parent: "input", replaces: [f1]),
            ])
        let report = try db.applyRefinement(rewritten)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementDefects(roomID: room), [])

        let m1 = "kn:\(s):fact:f1-revised"
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current_edges WHERE from_node=? AND to_node=? AND kind='derived_from'") {
            try db.bind($0, 1, c1); try db.bind($0, 2, m1)
        }, 1)
        XCTAssertEqual(try db.scalarInt(
            "SELECT COUNT(*) FROM note_current_edges WHERE from_node=? AND to_node=? AND kind='derived_from'") {
            try db.bind($0, 1, c1); try db.bind($0, 2, f1)
        }, 0)
    }

    // MARK: - Conversation transcript bound

    // MARK: - Generation = a new store that carries the knowledge only

    func testGenerationBuildCarriesCurrentKnowledgeWithoutRawRecordsOrOldVersions() throws {
        let (url, db) = try open("refine-generation")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        let first = try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2]))
        XCTAssertTrue(first.ok, "\(first.defects)")

        // A later pass gives the digest a second version: the old store now
        // holds both revisions, the new store must carry only the current one.
        try seedTurn(db, session: "s1", turn: 3, room: room)
        let s = slug(room)
        let plan = ESISDatabase.RefinementPlan(
            roomID: room,
            brief: "这是一个关于输入法修复的房间：根因是配置，不是字库损坏。",
            briefKeywords: ["鼠须管", "修复"],
            nodes: [
                .init(key: "d1", kind: "digest", title: "过程压缩",
                      claim: "先复现问题，再核查配置并重启验证；第三轮补了复盘。",
                      sources: [
                        a("session:s1#t1", "内容1"),
                        a("session:s1#t2", "内容2"),
                        a("session:s1#t3", "内容3"),
                      ],
                      keywords: ["过程"], parent: "input"),
            ],
            retained: ["kn:\(s):topic:input", "kn:\(s):fact:f1", "kn:\(s):conclusion:c1"])
        let second = try db.applyRefinement(plan)
        XCTAssertTrue(second.ok, "\(second.defects)")
        XCTAssertEqual(try db.count("note_revisions"), 6)

        let genURL = tempURL("generation")
        defer { cleanup(genURL) }
        let built = try ESISDatabase.buildKnowledgeGeneration(from: url, to: genURL)
        XCTAssertEqual(built.rooms, 1)
        XCTAssertEqual(built.nodes, 5)
        XCTAssertEqual(built.versions, 5, "only the current version of each node")
        XCTAssertEqual(built.edges, 6)   // 2 basis + 4 part_of

        let gen = try ESISDatabase(url: genURL)
        defer { gen.close() }
        // No raw records come along: the new store is knowledge, not a copy.
        XCTAssertEqual(try gen.count("space_turns"), 0)
        XCTAssertEqual(try gen.count("turn_digests"), 0)
        XCTAssertEqual(try gen.count("project_notes"), 5)
        // Old revisions stay in the old generation (backup), not in the new one.
        XCTAssertEqual(try gen.count("note_revisions"), 5)
        XCTAssertEqual(try gen.scalarInt(
            "SELECT COUNT(*) FROM note_revisions WHERE node_id=?") {
                try gen.bind($0, 1, "kn:\(s):digest:d1")
            }, 1)
        // The knowledge reads the same in the new store.
        XCTAssertEqual(try gen.refinementInbox(roomID: room).count, 0)
        let nodes = try gen.refinementInput(roomID: room).nodes
        XCTAssertEqual(nodes.count, 4)
        XCTAssertEqual(Set(nodes.map(\.kind)), ["topic", "digest", "fact", "conclusion"])
        XCTAssertEqual(try gen.refinementInput(roomID: room).edges.count, 2)
    }

    // MARK: - A human "continue" is not a dependency

    /// Record the user question a turn's digest points at (`chat_messages.content`
    /// is where the guardrail reads it).
    private func seedQuestion(
        _ db: ESISDatabase, session: String, turn: Int,
        question: String, messageID: Int64
    ) throws {
        _ = try db.execBinding("""
        INSERT INTO chat_messages(
            id, session_id, role, content, content_sha256, created_at)
        VALUES(?,?,?,?,?,?);
        """) { st in
            try db.bind(st, 1, messageID)
            try db.bind(st, 2, session)
            try db.bind(st, 3, "user")
            try db.bind(st, 4, question)
            try db.bind(st, 5, "sha-\(messageID)")
            try db.bind(st, 6, "2026-12-30T00:00:00Z")
        }
        _ = try db.execBinding("""
        UPDATE turn_digests SET question_message_id=?
         WHERE session_id=? AND turn_index=?;
        """) { st in
            try db.bind(st, 1, messageID)
            try db.bind(st, 2, session)
            try db.bind(st, 3, Int64(turn))
        }
    }

    func testOnlyBareCarryOnQuestionsAreContinuations() {
        for text in ["继续", " 继续 ", "继续。", "继续吧！", "请继续", "Continue", "go on"] {
            XCTAssertTrue(ESISDatabase.refinementIsContinuationQuestion(text), text)
        }
        for text in ["继续，把 X 改成 Y", "拉取，继续", "继续处理这个 PR 的失败", "然后呢"] {
            XCTAssertFalse(ESISDatabase.refinementIsContinuationQuestion(text), text)
        }
    }

    func testContinuationTurnCannotBeASourceAndDropsCleanly() throws {
        let (url, db) = try open("refine-continuation")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        try seedQuestion(db, session: "s1", turn: 2, question: "继续", messageID: 901)

        let cited = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "f", kind: "fact", title: "根因", claim: "根因是配置问题。",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["根因"]),
            ])
        let refused = try db.applyRefinement(cited)
        XCTAssertFalse(refused.ok)
        XCTAssertTrue(refused.defects.contains { $0.code == "G21" }, "\(refused.defects)")
        XCTAssertEqual(try db.count("note_current"), 0, "a defective plan writes nothing")

        let dropped = ESISDatabase.RefinementPlan(
            roomID: room, brief: "这是一个关于输入法修复的房间：根因是配置，不是字库损坏。",
            briefKeywords: ["鼠须管", "修复"],
            nodes: [
                .init(key: "f", kind: "fact", title: "根因", claim: "根因是配置问题。",
                      sources: [a("session:s1#t1", "内容1")], keywords: ["根因"]),
            ],
            dropped: ["session:s1#t2"])
        let ok = try db.applyRefinement(dropped)
        XCTAssertTrue(ok.ok, "\(ok.defects)")
        XCTAssertEqual(try db.count("note_sources"), 1)
    }

    func testContinuationTurnWithoutAQuestionRowIsStillRecognised() throws {
        let (url, db) = try open("refine-continuation-hash")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        // No question message row: only the ledger hash of "continue" is left.
        _ = try db.execBinding("""
        INSERT INTO chat_turn_ledger(
            session_id, turn_index, request_id, seen_at, question_sha256)
        VALUES(?,?,?,?,?);
        """) { st in
            try db.bind(st, 1, "s1")
            try db.bind(st, 2, Int64(2))
            try db.bind(st, 3, "req-s1-t2")
            try db.bind(st, 4, "2026-12-30T00:00:00Z")
            try db.bind(st, 5, NativeSHA256.hexDigest(Data("继续".utf8)))
        }

        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "f", kind: "fact", title: "根因", claim: "根因是配置问题。",
                      sources: [a("session:s1#t1", "内容1"), a("session:s1#t2", "内容2")],
                      keywords: ["根因"]),
            ])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.defects.contains { $0.code == "G21" }, "\(report.defects)")
        XCTAssertEqual(try db.count("note_current"), 0)
    }

    /// A "continue" turn's digest is merged into the turn it continues, so its
    /// text is still quotable — through the earlier turn's ref, with no anchor
    /// of its own.
    func testContinuationContentIsQuotedThroughTheTurnItContinues() throws {
        let (url, db) = try open("refine-continuation-merge-quote")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        try seedQuestion(db, session: "s1", turn: 2, question: "继续", messageID: 903)

        let plan = ESISDatabase.RefinementPlan(
            roomID: room, brief: "b", briefKeywords: ["b"],
            nodes: [
                .init(key: "f", kind: "fact", title: "根因", claim: "根因是配置问题。",
                      sources: [a("session:s1#t1", "内容2")], keywords: ["根因"]),
            ],
            dropped: ["session:s1#t2"])
        let report = try db.applyRefinement(plan)
        XCTAssertTrue(report.ok, "\(report.defects)")
        XCTAssertEqual(try db.refinementInbox(roomID: room).count, 0)
    }

    /// A node built before the question was recorded still anchors a "continue"
    /// turn. Merging it must not be blocked by G18 demanding that anchor be
    /// carried (G21 forbids citing one) — the rewrite simply sheds it.
    func testMergingANodeThatStillAnchorsAContinuationTurnIsAllowed() throws {
        let (url, db) = try open("refine-continuation-merge")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        let first = try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2]))
        XCTAssertTrue(first.ok, "\(first.defects)")

        try seedQuestion(db, session: "s1", turn: 2, question: "继续", messageID: 902)
        let s = slug(room)
        let merged = ESISDatabase.RefinementPlan(
            roomID: room,
            brief: "这是一个关于输入法修复的房间：根因是配置，不是字库损坏。",
            briefKeywords: ["鼠须管", "修复"],
            nodes: [
                .init(key: "all", kind: "conclusion", title: "根因与结论",
                      claim: "根因是配置问题，不是字库损坏。",
                      sources: [a("session:s1#t1", "内容1")],
                      keywords: ["根因", "字库"], parent: "kn:\(s):topic:input",
                      replaces: [
                        "kn:\(s):digest:d1", "kn:\(s):fact:f1", "kn:\(s):conclusion:c1",
                      ]),
            ],
            retained: ["kn:\(s):topic:input"],
            dropped: ["session:s1#t2"])
        let report = try db.applyRefinement(merged)
        XCTAssertTrue(report.ok, "\(report.defects)")
        // The rewritten node carries no "continue" anchor.
        XCTAssertEqual(try db.scalarInt("""
        SELECT COUNT(*) FROM note_sources ns
          JOIN note_revisions r ON r.note_id = ns.note_id
         WHERE r.revision = (SELECT MAX(q.revision) FROM note_revisions q
                              WHERE q.node_id = r.node_id)
           AND r.status = 'active' AND ns.source_ref = 'session:s1#t2';
        """), 0)
    }

    // MARK: - Source guards v75

    /// The generation carries the turn-number high water mark: the new store has no
    /// turn_digests / chat_turn_ledger, so numbering from #t1 again would collide with
    /// last generation's `session:<id>#t1` in note_sources (one ref, two meanings).
    func testGenerationCarriesTurnNumberHighwaterSoNewTurnsNeverReuseARef() throws {
        let (url, db) = try open("refine-highwater")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        let first = try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2]))
        XCTAssertTrue(first.ok, "\(first.defects)")

        let genURL = tempURL("highwater-gen")
        defer { cleanup(genURL) }
        _ = try ESISDatabase.buildKnowledgeGeneration(from: url, to: genURL)
        let gen = try ESISDatabase(url: genURL)
        defer { gen.close() }
        XCTAssertEqual(try gen.count("turn_digests"), 0)
        XCTAssertEqual(try gen.nextLiveTurnIndex(sessionID: "s1"), 3)
        XCTAssertEqual(try gen.nextLiveTurnIndex(sessionID: "从未见过的会话"), 1)
    }

    /// The live path keeps the high-water mark current: accepting a turn writes
    /// the ledger row and the mark in one transaction. The mark is what a
    /// knowledge-only generation inherits its numbering from — a ledger row
    /// that never reached it would be forgotten at the next generation build.
    /// And because that write adds no chat row, only counting the mark lets the
    /// finish fingerprint see that the live store moved.
    func testLiveTurnAdvancesTheHighwaterAndTheFingerprintSeesIt() throws {
        let (url, db) = try open("refine-highwater-live")
        defer { db.close(); cleanup(url) }
        guard let before = ESISDatabase.refinementStoreFingerprint(at: url) else {
            return XCTFail("fingerprint unreadable")
        }
        let first = try db.settleLiveTurn(
            sessionID: "s-live", requestID: "r1", question: "问题一", answer: "回答一",
            declaredAux: false, transcriptAuxiliary: false)
        XCTAssertEqual(first.turnIndex, 1)
        XCTAssertEqual(
            try db.scalarInt(
                "SELECT max_turn_index FROM session_turn_highwater WHERE session_id='s-live';"),
            1)
        let second = try db.settleLiveTurn(
            sessionID: "s-live", requestID: "r2", question: "问题二", answer: "回答二",
            declaredAux: false, transcriptAuxiliary: false)
        XCTAssertEqual(second.turnIndex, 2)
        XCTAssertEqual(
            try db.scalarInt(
                "SELECT max_turn_index FROM session_turn_highwater WHERE session_id='s-live';"),
            2)

        guard let after = ESISDatabase.refinementStoreFingerprint(at: url) else {
            return XCTFail("fingerprint unreadable after the turns")
        }
        XCTAssertEqual(
            ESISDatabase.refinementFingerprintGrowth(recorded: before, live: after),
            ["highwater": 2])

        // An imported turn (`recordTurnIndex`) records the same mark.
        _ = try db.recordTurnIndex(sessionID: "s-imported", turnIndex: 7, requestID: "imp")
        XCTAssertEqual(
            try db.scalarInt(
                "SELECT max_turn_index FROM session_turn_highwater WHERE session_id='s-imported';"),
            7)
    }

    /// The contract is owner policy, not a knowledge node a model may merge: the refined
    /// graph has no room for it, so the generation must carry it verbatim. Lose it once
    /// and every later prefix is missing the consumption contract (the settings page
    /// warning "currently absent" is exactly this).
    func testGenerationCarriesTheOwnerConsumptionContract() throws {
        let (url, db) = try open("refine-contract")
        defer { db.close(); cleanup(url) }
        let room = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        let kind = ESISDatabase.scopedKind(
            "contract", scope: ESISDatabase.ownerNamespace)
        _ = try db.recordProjectNote(kind: kind, claim: "IS 消费协议 v18 正文", append: false)
        let first = try db.applyRefinement(validPlan(room: room, session: "s1", turns: [1, 2]))
        XCTAssertTrue(first.ok, "\(first.defects)")

        let genURL = tempURL("contract-gen")
        defer { cleanup(genURL) }
        _ = try ESISDatabase.buildKnowledgeGeneration(from: url, to: genURL)
        let gen = try ESISDatabase(url: genURL)
        defer { gen.close() }
        let carried = try gen.currentProjectNote(kind: kind)
        XCTAssertEqual(carried?.claim, "IS 消费协议 v18 正文")
        XCTAssertNotNil(try carried.map { _ in try gen.readObject(carried!.objectID) })
    }

    /// Same-generation retention: per-request rows past the window go, inside stays.
    func testRetentionSweepDeletesOnlyPerRequestRowsOutsideTheWindow() throws {
        let (url, db) = try open("refine-sweep")
        defer { db.close(); cleanup(url) }
        for (id, at) in [("old-demand", "800000000"), ("new-demand", "820000000")] {
            _ = try db.execBinding("""
                INSERT INTO information_demands(
                    demand_id, continuation_point, query, required_item_ids_json,
                    pending_obligations_json, continuation_conditions_json,
                    input_digest, state, created_at)
                VALUES(?, 'information-retrieval', 'q', '[]', '[]', '[]', 'd',
                       'RESOLVED', ?);
                """) { st in
                try db.bind(st, 1, id)
                try db.bind(st, 2, at)
            }
        }
        let report = try db.sweepPerRequestRetention(
            days: 7, now: Date(timeIntervalSinceReferenceDate: 820000000))
        XCTAssertEqual(report.deleted["information_demands"], 1)
        XCTAssertEqual(try db.count("information_demands"), 1)
    }

    /// The generation's source-drift reading: append-only growth is measured
    /// (the caller refuses the swap and asks for a fresh `begin`), a shrink
    /// means the store moved under the copy.
    func testFingerprintGrowthAcceptsAppendOnlyAndRefusesShrink() {
        let recorded = "objects=10;order=20;chats=3;digests=2"
        XCTAssertEqual(
            ESISDatabase.refinementFingerprintGrowth(
                recorded: recorded, live: "objects=12;order=25;chats=3;digests=2"),
            ["objects": 2, "order": 5])
        XCTAssertEqual(
            ESISDatabase.refinementFingerprintGrowth(recorded: recorded, live: recorded),
            [:])
        XCTAssertNil(ESISDatabase.refinementFingerprintGrowth(
            recorded: recorded, live: "objects=9;order=20;chats=3;digests=2"))
        XCTAssertNil(ESISDatabase.refinementFingerprintGrowth(
            recorded: recorded, live: "objects=10;order=20;chats=3"))
        XCTAssertNil(ESISDatabase.refinementFingerprintGrowth(
            recorded: "garbage", live: recorded))
    }

    /// End to end on a real store: a chat row landing after the copy grows the
    /// fingerprint, deleting a row shrinks it (nil growth).
    func testFingerprintReadsTheLiveStoreGrowthAndShrink() throws {
        let (url, db) = try open("refine-fingerprint")
        defer { db.close(); cleanup(url) }
        _ = try seedRoom(db, title: "鼠须管", session: "s1", turns: [1, 2])
        guard let recorded = ESISDatabase.refinementStoreFingerprint(at: url) else {
            return XCTFail("fingerprint unreadable")
        }
        _ = try db.appendChatMessage(
            sessionID: "s1", role: "user", content: "普通提问",
            model: "m", createdAt: Date())
        guard let grown = ESISDatabase.refinementStoreFingerprint(at: url) else {
            return XCTFail("fingerprint unreadable after append")
        }
        XCTAssertNotEqual(recorded, grown)
        // A chat row also stores its content object, so all three counters grow.
        XCTAssertEqual(
            ESISDatabase.refinementFingerprintGrowth(recorded: recorded, live: grown),
            ["chats": 1, "objects": 1, "order": 1])
        _ = try db.execBinding("DELETE FROM chat_messages;") { _ in }
        guard let shrunk = ESISDatabase.refinementStoreFingerprint(at: url) else {
            return XCTFail("fingerprint unreadable after delete")
        }
        XCTAssertNil(
            ESISDatabase.refinementFingerprintGrowth(recorded: grown, live: shrunk))
    }

    /// A generation swap renames a new file onto the live path: the path's
    /// file identity changes, which is what a long-lived cached handle checks
    /// before reusing it (otherwise writes land in the old inode — the backup).
    func testStoreFileIdentityChangesWhenANewFileReplacesThePath() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let live = dir.appendingPathComponent("live.sqlite3")
        let next = dir.appendingPathComponent("next.sqlite3")
        FileManager.default.createFile(atPath: live.path, contents: Data("a".utf8))
        FileManager.default.createFile(atPath: next.path, contents: Data("b".utf8))
        let before = ESISDatabase.storeFileIdentity(at: live)
        XCTAssertNotNil(before)
        _ = try FileManager.default.replaceItemAt(live, withItemAt: next)
        let after = ESISDatabase.storeFileIdentity(at: live)
        XCTAssertNotNil(after)
        XCTAssertNotEqual(before, after)
        XCTAssertNil(ESISDatabase.storeFileIdentity(
            at: dir.appendingPathComponent("missing.sqlite3")))
    }

    /// A refinement turn does not consume the old store: it settles with an
    /// empty resolution (no demand, no retrieval settlement), so the result is
    /// recorded while no demand is advanced and none is created.
    func testRefinementTurnSettlesWithoutConsumptionOrAdvancement() throws {
        let (url, db) = try open("refine-nodemand")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)
        let empty = InformationLoop.Resolution(
            demandID: "", stateID: nil, reused: false, hits: [],
            inputDigest: "", resultSHA256: "", retrievalSettlementID: "",
            itemIDs: [])
        let settled = try loop.settleTurn(
            generatedText: "已换入 live",
            resolution: empty,
            stateID: "refine-state",
            parentStateID: nil,
            position: 1,
            modelIdentity: "m",
            identity: SettlementIdentityBinding.Identity(model: "m", tokenizer: "t"),
            sessionID: "refine-session",
            summaryQuery: "/is-refine")
        XCTAssertFalse(settled.reused)
        XCTAssertEqual(settled.advancementID, "")
        XCTAssertEqual(try db.count("settlements"), 1)
        XCTAssertEqual(try db.count("information_advancements"), 0)
        XCTAssertEqual(try db.count("information_demands"), 0)
    }
}
