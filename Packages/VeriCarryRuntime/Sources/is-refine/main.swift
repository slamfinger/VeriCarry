import Foundation
import VeriCarryRuntimeContract
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif

#if canImport(WinSDK)
// Windows: `stderr` is a ucrt macro and `exit` lives in the process API, so
// the same call sites are served from here. Output goes to the standard error
// handle; the exit code is passed through unchanged.
let stderr: Int32 = 2
func fputs(_ message: String, _ stream: Int32) -> Int32 {
    FileHandle.standardError.write(Data(message.utf8))
    return 0
}
func exit(_ code: Int32) -> Never {
    WinSDK.ExitProcess(UInt32(bitPattern: code))
}
#endif

// isrefine — the dedicated command that triggers IS knowledge reconstruction
// on a VeriCarry store (room-level; the client's cloud/local model does the
// semantics, this command carries the rules, validates the plan, and replaces
// the generation).
//
// `isrefine help` prints the full usage (the single source: `usageText`).
// A room is named by its title (Chinese/English, the `room` field `rooms` prints),
// not by its space-id.
//
// This CLI is the operator's door onto the same guardrail the HTTP host runs:
// it builds material, applies a plan the client produced, and manages
// generations. It never calls a model itself — the client (codex or another
// agent) turns the prompt's rules block into a plan.

let usageText = """
isrefine — IS 知识重构（VeriCarry 组件）

用法: isrefine <命令> [参数…]   （本页：isrefine help）

命令:
  isrefine begin [live.sqlite3] [dir]
      拷贝旧库→工作副本（dir/work-vericarry.sqlite3），建新库（dir/gen-vericarry.sqlite3），
      写 ~/.vericarry/generations/current.json。之后不带 [store] 的命令都指这个工作副本；
      每次重构只跑一次。
  isrefine rooms [store]
      列房间：room=房名（中文/英文） / turns / inbox / due / topics（主题标题 + 子节点数）
  isrefine prompt [store] <房名> [--topic <主题>] [--turns N]
      输出该房间的规则块。房名照抄 rooms 输出的 room（如 鼠须管），不要写 space-… 标识符；
      --topic 写主题标题（或主题 node_id）；--turns 一下带多少轮，默认 40（护栏夹在 20~120）
  isrefine apply [store] <plan.json>
      按护栏校验 plan 并写入工作副本；成功即记该房间为本轮已重构
  isrefine finish
      校验本轮已重构的房间并替换旧库：
        全部 turn 都有来源（inbox=0）→ 新库是纯知识库（无原始记录）；
        仍有未重构 turn（切片/增量）→ 新库是工作副本整体（其他房间数据一起带入）。
      旧库移到 backup，不删。

只读诊断:
  isrefine stats [store] <room>        一个房间的读数（brief / nodes / edges / inbox / defects）
  isrefine audit <store>               房间归属巡检（只读，不合并、不改写）
  isrefine snapshot [store] <room> [N] 原始输入 JSON（N = turn 上限）

维护:
  isrefine reopen [store] <room>       退掉该房间的活跃知识（turn 回到 inbox）
  isrefine mark [store]                给一份已换代的纯知识库打标：原始记录在 backup，
                                       本库只有知识层（换代前的库需要补这一条）
  isrefine sweep [store] [--days N]    同代保留窗：删掉过了保留窗（默认 7 天）的
                                       per-request 行（demand / retrieval settlement /
                                       settlement / execution state）。维护动作，不是门
  isrefine gen-copy <src> <dst>        在线备份（SQLite backup）
  isrefine gen-build <src> <dst>       由工作副本建纯知识新库
  isrefine gen-swap <gen> <live> <backup>

room 用房名（中文/英文，等同 rooms 输出的 room 字段）；也接受 space-id。
不带 store 时用 current.json 的 work 副本（先跑 isrefine begin）。
客户端命令（/is-refine）的档位: /is-refine=增量；/is-refine 全库=全库；
/is-refine <房名>=该房间（如 鼠须管）的切片。
"""

func fail(_ message: String) -> Never {
    fputs("isrefine: \(message)\n", stderr)
    exit(2)
}

func printJSON(_ object: [String: Any]) throws {
    let data = try JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

// Guard: isrefine may only be called by a session directly (isrefine prompt → plan → isrefine apply).
// Walk the parent chain: any python (python3 driver, subprocess, ...) in it, refuse to run.
#if canImport(Darwin)
func parentPID(of pid: pid_t) -> pid_t {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
        ptr.withMemoryRebound(to: CChar.self, capacity: size) { cptr in
            sysctl(&mib, UInt32(mib.count), cptr, &size, nil, 0)
        }
    }
    return rc == 0 ? info.kp_eproc.e_ppid : 0
}

func executablePath(of pid: pid_t) -> String? {
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
    return String(cString: path)
}
#elseif canImport(Glibc)
func parentPID(of pid: pid_t) -> pid_t {
    guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
          let close = stat.lastIndex(of: ")")
    else { return 0 }
    let fields = stat[stat.index(after: close)...].split(separator: " ")
    return fields.count > 1 ? pid_t(Int(fields[1]) ?? 0) : 0
}

func executablePath(of pid: pid_t) -> String? {
    try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe")
}
#endif

func pythonDriverInAncestry() -> String? {
    #if canImport(Darwin) || canImport(Glibc)
    var pid = getppid()
    for _ in 0..<8 {
        if pid <= 1 { break }
        if let path = executablePath(of: pid) {
            let name = URL(fileURLWithPath: path).lastPathComponent
            if name.lowercased().contains("python") { return name }
        }
        pid = parentPID(of: pid)
    }
    #endif
    return nil
}

if let py = pythonDriverInAncestry() {
    fputs("is-refine: 拒绝执行 — 父进程链上有 \(py)。isrefine 只能由会话直接调用（isrefine prompt → 会话产 plan → isrefine apply），不得用 python/shell 驱动脚本。\n", stderr)
    exit(2)
}

// Everything the refinement touches lives under ~/.vericarry — the live
// store, the generation copies, the backup the swap leaves behind. The
// operator's work directory is not a storage location.
func refinementRoot() -> URL {
    if let home = ProcessInfo.processInfo.environment["VERICARRY_HOME"], !home.isEmpty {
        return URL(fileURLWithPath: home)
    }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".vericarry")
}

struct CurrentGeneration {
    let dir: URL
    let work: URL
    let gen: URL
    let live: URL
    let backup: URL
    /// Row-count identity of the live store when `begin` copied it. `finish`
    /// refuses to swap when the live store moved after that copy.
    let liveFingerprint: String?
}

func currentGenerationFile() -> URL {
    refinementRoot().appendingPathComponent("generations/current.json")
}

/// Drop the oldest generation directories once a swap succeeded: each keeps a
/// near-live-sized backup plus the working copy, and nothing ever removed them.
/// The newest `keep` stay (the swap backups of the last rounds); the live store
/// is not inside this directory and is never touched. Only directories whose
/// name is a generation stamp (yyyymmdd-HHmmss) are candidates.
func pruneGenerations(root: URL, keep: Int) {
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(
        at: root, includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]) else { return }
    let stampPattern = "^[0-9]{8}-[0-9]{6}$"
    let dirs = entries.filter { url in
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            && url.lastPathComponent.range(of: stampPattern, options: .regularExpression) != nil
    }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    for old in dirs.dropFirst(keep) {
        try? fm.removeItem(at: old)
    }
}

func loadCurrentGeneration() -> CurrentGeneration? {
    guard let data = try? Data(contentsOf: currentGenerationFile()),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
          let dir = obj["dir"], let work = obj["work"], let gen = obj["gen"],
          let live = obj["live"], let backup = obj["backup"]
    else { return nil }
    return CurrentGeneration(
        dir: URL(fileURLWithPath: dir), work: URL(fileURLWithPath: work),
        gen: URL(fileURLWithPath: gen), live: URL(fileURLWithPath: live),
        backup: URL(fileURLWithPath: backup),
        liveFingerprint: obj["live_fp"])
}

let args = CommandLine.arguments
if args.count < 2 || ["help", "--help", "-h"].contains(args[1]) {
    print(usageText)
    exit(0)
}

if args[1] == "snapshot", args.count >= 4, args.count <= 5 {
    let db = try ESISDatabase(url: URL(fileURLWithPath: args[2]))
    defer { db.close() }
    try db.runMigrations()
    let limit = args.count == 5 ? Int(args[4]) : nil
    let input = try db.refinementInput(roomID: args[3], turnLimit: limit)
    print(ESISDatabase.refinementInputJSONString(input))
    exit(0)
}

// The rules block the model executes. No --topic: the incremental prompt for
// the room's inbox turns (--turns N caps the batch, a bare number works too).
// --topic <topic|brief>: the recompose prompt for that topic subtree (the
// unit the background driver used to loop over).
//
// The store defaults to the current generation's working copy; pass a path
// first (`prompt <store> <room> …`) to target a specific store.
if args[1] == "prompt", args.count >= 3 {
    let storePath: String
    let room: String
    var start: Int
    if args.count >= 4, FileManager.default.fileExists(atPath: args[2]) {
        storePath = args[2]; room = args[3]; start = 4
    } else if let cur = loadCurrentGeneration() {
        storePath = cur.work.path; room = args[2]; start = 3
    } else {
        fputs("prompt: no current generation (run `isrefine begin`) and no store given\n", stderr)
        exit(2)
    }
    let db = try ESISDatabase(url: URL(fileURLWithPath: storePath))
    defer { db.close() }
    try db.runMigrations()
    var topic: String?
    var turns: Int?
    var i = start
    while i < args.count {
        switch args[i] {
        case "--topic":
            if i + 1 < args.count { topic = args[i + 1] }
            i += 2
        case "--turns":
            if i + 1 < args.count { turns = Int(args[i + 1]) }
            i += 2
        default:
            if let n = Int(args[i]) { turns = n }
            i += 1
        }
    }
    if let topic {
        let rec = try db.refinementRecomposition(roomID: room, topic: topic)
        print(db.recompositionPrompt(rec))
    } else {
        // Batch guardrail: no --turns = 40, always clamped to 20…120. The
        // scope-node list is a fixed cost; turns are the marginal cost.
        let batch = ESISDatabase.refinementPromptBatchTurns(turns)
        if let turns, turns != batch {
            fputs("isrefine: --turns \(turns) 超出护栏范围 20~120，按 \(batch) 轮取数\n", stderr)
        } else if turns == nil {
            fputs("isrefine: 未给 --turns，按默认 \(batch) 轮取数（护栏 20~120）\n", stderr)
        }
        let input = try db.refinementInput(roomID: room, turnLimit: batch)
        print(db.refinementPrompt(input: input))
    }
    exit(0)
}

// The work list: every room with its inbox count and its topic subtrees.
// The scheduler reads this, then asks `prompt` for one unit at a time.
if args[1] == "rooms", args.count == 2 || args.count == 3 {
    let storePath: String
    if args.count == 3 { storePath = args[2] }
    else if let cur = loadCurrentGeneration() { storePath = cur.work.path }
    else { fputs("rooms: no current generation (run `isrefine begin`)\n", stderr); exit(2) }
    let db = try ESISDatabase(url: URL(fileURLWithPath: storePath))
    defer { db.close() }
    try db.runMigrations()
    var out: [[String: Any]] = []
    for room in try db.refinementRooms() {
        let topics = try db.refinementTopicSummaries(roomID: room.spaceID)
        out.append([
            "room": room.title,
            "turns": room.turns,
            "inbox": room.unrefined,
            "due": room.due,
            "topics": topics.map {
                ["node_id": $0.nodeID, "title": $0.title, "children": $0.children]
            },
        ])
    }
    try printJSON(["rooms": out])
    exit(0)
}

// Generation start: copy the live store to the working copy the model
// refines, and build the new (empty-schema) generation store. Nothing is
// swapped yet — the model works on the copy; `finish` rebuilds the new store
// from the refined copy and swaps it in.
//
// Defaults: live = ~/.vericarry/vericarry.sqlite3, dir =
// ~/.vericarry/generations/<stamp>/ (work / gen / backup inside), and the
// pointer for every following command is ~/.vericarry/generations/current.json.
if args[1] == "begin", args.count <= 4 {
    let root = refinementRoot()
    let live = args.count >= 3
        ? URL(fileURLWithPath: args[2]) : root.appendingPathComponent("vericarry.sqlite3")
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyyMMdd-HHmmss"
    fmt.timeZone = .current
    fmt.locale = Locale(identifier: "en_US_POSIX")
    let stamp = fmt.string(from: Date())
    let dir = args.count >= 4
        ? URL(fileURLWithPath: args[3])
        : root.appendingPathComponent("generations/\(stamp)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let work = dir.appendingPathComponent("work-vericarry.sqlite3")
    let gen = dir.appendingPathComponent("gen-vericarry.sqlite3")
    let backup = dir.appendingPathComponent("backup-vericarry.sqlite3")
    // Read the live fingerprint BEFORE the snapshot: a row landing between the
    // copy and the reading would otherwise be in the fingerprint but not in the
    // copy, and `finish` would later see no growth and drop it silently.
    let fingerprint = ESISDatabase.refinementStoreFingerprint(at: live)
    let copy = try ESISDatabase.copyRefinementGeneration(
        from: live, to: work)
    let built = try ESISDatabase.buildKnowledgeGeneration(
        from: work, to: gen)
    var state: [String: String] = [
        "dir": dir.path, "work": work.path, "gen": gen.path,
        "live": live.path, "backup": backup.path,
    ]
    if let fingerprint {
        state["live_fp"] = fingerprint
    }
    let stateData = try JSONSerialization.data(
        withJSONObject: state, options: [.prettyPrinted, .sortedKeys])
    try stateData.write(to: dir.appendingPathComponent("state.json"))
    try FileManager.default.createDirectory(
        at: currentGenerationFile().deletingLastPathComponent(),
        withIntermediateDirectories: true)
    try stateData.write(to: currentGenerationFile())
    try printJSON([
        "live": copy.source, "dir": dir.path, "work": copy.target, "gen": built.target,
        "backup": backup.path,
        "pages": copy.pages, "rooms": built.rooms, "nodes": built.nodes,
    ])
    exit(0)
}

// Generation finish: the guardrail reads the defects/recheck of the rooms
// refined in this generation (rooms with no knowledge were not part of this
// round — they are carried over untouched, not validated). All empty =
// accepted, then the new store is built from the refined copy and swapped in;
// the old live file becomes the backup (never deleted).
//
// Two shapes of the new store:
//   - full (every room's turns are accounted for, total inbox = 0):
//     the knowledge-only generation — rooms, active claims, current
//     revisions, sources, edges, lineage, keywords. No raw records.
//   - slice / incremental (some turns still in inbox): the WHOLE working copy is the
//     new store — the other rooms' turns, digests and objects come along, so
//     refining one room never drops the rest of the database.
if args[1] == "finish", args.count == 2 || args.count == 6 {
    let work: String, gen: String, live: String, backup: String
    var recordedFingerprint: String?
    if args.count == 6 {
        work = args[2]; gen = args[3]; live = args[4]; backup = args[5]
    } else if let cur = loadCurrentGeneration() {
        work = cur.work.path; gen = cur.gen.path
        live = cur.live.path; backup = cur.backup.path
        recordedFingerprint = cur.liveFingerprint
    } else {
        fputs("finish: no current generation (run `isrefine begin`)\n", stderr)
        exit(2)
    }
    // The generation was refined against a copy of the live store. If the live
    // store recorded something after that copy, the swap would leave those rows
    // in the backup only — the active store (whole copy in slice mode, rebuilt
    // knowledge-only store in full mode) does not carry them. Refuse instead of
    // dropping them silently: a fresh `begin` picks them up.
    // (Shrunk/rewritten rows are a different failure: the source moved under
    // the generation.)
    func liveMovedRefusal() -> [String: Any]? {
        guard let recorded = recordedFingerprint,
              let now = ESISDatabase.refinementStoreFingerprint(
                  at: URL(fileURLWithPath: live)),
              now != recorded else { return nil }
        guard let growth = ESISDatabase.refinementFingerprintGrowth(
            recorded: recorded, live: now) else {
            return [
                "ok": false, "problem": "live_drifted",
                "recorded": recorded, "live": now,
                "hint": "live 在 begin 之后被改小/改写（不是单纯新增）；重新 isrefine begin 再重构。",
            ]
        }
        return [
            "ok": false, "problem": "live_grew",
            "recorded": recorded, "live": now, "growth": growth,
            "hint": "live 在 begin 之后有新写入（新增数据，或只有轮次号 highwater 推进）；这轮换代不含这些行，重新 isrefine begin 再重构。",
        ]
    }
    if let refusal = liveMovedRefusal() {
        try printJSON(refusal)
        exit(1)
    }
    let db = try ESISDatabase(url: URL(fileURLWithPath: work))
    defer { db.close() }
    try db.runMigrations()
    let rooms = try db.refinementRooms()
    let refined = Set(try db.refinementRefinedRoomIDs())
    var problems: [[String: Any]] = []
    var hints: [[String: Any]] = []
    // Structure defects are room-level facts about the room that was just
    // refined: a room nobody touched this round is not judged here (a room
    // that never had a turn has no knowledge by definition).
    // The dependency recheck, by contrast, is a store-wide validity signal —
    // a source that went invalid in another room has to surface too, so it
    // runs over every room.
    for room in rooms {
        if refined.contains(room.spaceID) {
            for d in try db.refinementDefects(roomID: room.spaceID) {
                let entry: [String: Any] = ["room": room.title, "code": d.code, "detail": d.detail]
                if ESISDatabase.refinementAdvisoryDefectCodes.contains(d.code) {
                    hints.append(entry)
                } else {
                    problems.append(entry)
                }
            }
        }
        for r in try db.refinementRecheck(roomID: room.spaceID) {
            problems.append(["room": room.title, "code": "recheck", "detail": r.cause])
        }
    }
    if !problems.isEmpty {
        try printJSON(["ok": false, "problems": problems, "hints": hints])
        exit(1)
    }
    let outstanding = rooms.reduce(0) { $0 + $1.unrefined }
    if outstanding > 0 {
        // Slice / incremental: the whole working copy becomes the new store (other rooms come along).
        let copy = try ESISDatabase.copyRefinementGeneration(
            from: URL(fileURLWithPath: work), to: URL(fileURLWithPath: gen))
        // Re-read right before the swap: a row that landed while this round was
        // validating and building would otherwise leave the active store.
        if let refusal = liveMovedRefusal() {
            try printJSON(refusal)
            exit(1)
        }
        let swap = try ESISDatabase.swapRefinementGeneration(
            generation: URL(fileURLWithPath: gen),
            live: URL(fileURLWithPath: live),
            backup: URL(fileURLWithPath: backup))
        try printJSON([
            "ok": true, "mode": "slice", "rooms": refined.count,
            "bytes": copy.bytes, "live": swap.live, "backup": swap.backup,
            "hints": hints,
        ])
    } else {
        // Full: every turn has a source — the new store is knowledge-only (no raw records).
        let built = try ESISDatabase.buildKnowledgeGeneration(
            from: URL(fileURLWithPath: work), to: URL(fileURLWithPath: gen))
        if let refusal = liveMovedRefusal() {
            try printJSON(refusal)
            exit(1)
        }
        let swap = try ESISDatabase.swapRefinementGeneration(
            generation: URL(fileURLWithPath: gen),
            live: URL(fileURLWithPath: live),
            backup: URL(fileURLWithPath: backup))
        try printJSON([
            "ok": true, "mode": "full", "rooms": refined.count,
            "nodes": built.nodes, "edges": built.edges,
            "live": swap.live, "backup": swap.backup,
            "hints": hints,
        ])
    }
    if args.count == 2 {
        try? FileManager.default.removeItem(at: currentGenerationFile())
        pruneGenerations(root: refinementRoot().appendingPathComponent("generations"), keep: 3)
    }
    exit(0)
}

// Diagnostic read-out for one room: no gate, no threshold — just what the
// room's knowledge graph currently looks like.
if args[1] == "stats", args.count == 4 {
    let db = try ESISDatabase(url: URL(fileURLWithPath: args[2]))
    defer { db.close() }
    try db.runMigrations()
    let input = try db.refinementInput(roomID: args[3])
    let room = input.roomID
    var byKind: [String: Int] = [:]
    for n in input.nodes { byKind[n.kind, default: 0] += 1 }
    var edgesByKind: [String: Int] = [:]
    for e in input.edges { edgesByKind[e.kind, default: 0] += 1 }
    let defects = try db.refinementDefects(roomID: room)
    let recheck = try db.refinementRecheck(roomID: room)
    let inbox = try db.refinementInbox(roomID: room)
    let advisory = ESISDatabase.refinementAdvisoryDefectCodes
    try printJSON([
        "room": input.roomTitle,
        "brief_chars": input.brief.count,
        "brief_keywords": input.briefKeywords.count,
        "nodes": input.nodes.count,
        "nodes_by_kind": byKind,
        "updated_nodes": input.nodes.filter { $0.revision > 1 }.count,
        "edges": input.edges.count,
        "edges_by_kind": edgesByKind,
        "inbox": inbox.count,
        "defects": defects.filter { !advisory.contains($0.code) }
            .map { ["code": $0.code, "detail": $0.detail] },
        "hints": defects.filter { advisory.contains($0.code) }
            .map { ["code": $0.code, "detail": $0.detail] },
        "recheck": recheck.map { ["node": $0.nodeID, "cause": $0.cause] },
    ])
    exit(0)
}

// Room attribution audit (routine check, not a gate): turns that fell outside
// "one room per axis per turn". Read-only; never merges or rewrites rooms.
if args[1] == "audit", args.count == 3 {
    // Read-only open: a routine check must not migrate or write the store.
    let db = try ESISDatabase(
        url: URL(fileURLWithPath: args[2]), createIfNeeded: false, readOnly: true)
    defer { db.close() }
    func sample(_ s: ESISDatabase.RefinementRoomAudit.Sample) -> [String: Any] {
        var out: [String: Any] = ["ref": s.ref, "preview": s.preview]
        if let at = s.recordedAt { out["recorded_at"] = at }
        if let axis = s.axis { out["axis"] = axis }
        if !s.rooms.isEmpty { out["rooms"] = s.rooms }
        return out
    }
    let audit = try db.refinementRoomAudit()
    try printJSON([
        "turns_with_digest": audit.turnsWithDigest,
        "unassigned": audit.unassigned,
        "unassigned_samples": audit.unassignedSamples.map(sample),
        "same_axis_conflicts": audit.sameAxisConflicts,
        "same_axis_conflict_samples": audit.sameAxisConflictSamples.map(sample),
        "over_two_rooms": audit.overTwoRooms,
        "orphan_assignments": audit.orphanAssignments,
        "rooms_without_axis": audit.roomsWithoutAxis,
    ])
    exit(0)
}

func runApply(storePath: String, planPath: String, roomOverride: String?) throws -> Int32 {
    let planData = try Data(contentsOf: URL(fileURLWithPath: planPath))
    let db = try ESISDatabase(url: URL(fileURLWithPath: storePath))
    defer { db.close() }
    try db.runMigrations()
    let plan = try ESISDatabase.RefinementPlanCodec.decode(
        planData, roomID: roomOverride ?? "")
    let report = try db.applyRefinement(plan)
    let roomID = report.roomID
    let defects = report.ok ? try db.refinementDefects(roomID: roomID) : report.defects
    let recheck = report.ok ? try db.refinementRecheck(roomID: roomID) : []
    let roomName = (try? db.resolveSpace(roomID))?.title ?? roomID
    // G13 is advisory: reported, never blocks apply (no gate).
    let advisory = ESISDatabase.refinementAdvisoryDefectCodes
    let blocking = defects.filter { !advisory.contains($0.code) }
    let hints = defects.filter { advisory.contains($0.code) }
    let ok = report.ok && blocking.isEmpty
    try printJSON([
        "room": roomName,
        "ok": ok,
        "nodes": report.nodeCount, "sources": report.sourceCount, "edges": report.edgeCount,
        "defects": blocking.map { ["code": $0.code, "detail": $0.detail] },
        "hints": hints.map { ["code": $0.code, "detail": $0.detail] },
        "recheck": recheck.map { ["node": $0.nodeID, "cause": $0.cause] },
    ])
    return ok ? 0 : 1
}

// apply <plan.json>           — the current generation's working copy
// apply <store> <plan.json>   — an explicit store
if args[1] == "apply", args.count == 3 {
    guard let cur = loadCurrentGeneration() else {
        fputs("apply: no current generation (run `isrefine begin`)\n", stderr)
        exit(2)
    }
    exit(try runApply(storePath: cur.work.path, planPath: args[2], roomOverride: nil))
}
if args[1] == "apply", args.count == 4 {
    exit(try runApply(storePath: args[2], planPath: args[3], roomOverride: nil))
}

// Reopen a room: retire its active content nodes so every turn falls back
// into the inbox. Maintenance action for a room whose graph was built under
// an older contract and has to be rebuilt from its turns.
if args[1] == "reopen", args.count == 4 {
    let db = try ESISDatabase(url: URL(fileURLWithPath: args[2]))
    defer { db.close() }
    try db.runMigrations()
    let room = try db.resolveSpace(args[3])?.spaceID ?? args[3]
    let result = try db.reopenRefinementRoom(roomID: room)
    let roomName = (try? db.resolveSpace(room))?.title ?? room
    try printJSON([
        "room": roomName, "retired": result.retired, "inbox": result.inbox,
    ])
    exit(0)
}

// Mark a store that is already a knowledge-only generation (built before the
// mark existed). The mark states a fact about the store: the knowledge layer
// was swapped in, the raw records stay in the backup generation — so a turn
// anchor that cannot be re-resolved here is history, not a lost source.
if args[1] == "mark", args.count == 2 || args.count == 3 {
    let store: String
    if args.count == 3 {
        store = args[2]
    } else if let cur = loadCurrentGeneration() {
        store = cur.work.path
    } else {
        fputs("mark: no store given and no current generation\n", stderr)
        exit(2)
    }
    let db = try ESISDatabase(url: URL(fileURLWithPath: store))
    defer { db.close() }
    try db.runMigrations()
    try db.markKnowledgeOnlyGeneration()
    try printJSON(["ok": true, "store": store, "kind": "knowledge-only"])
    exit(0)
}

// Generation flow: copy the live store to a working copy (SQLite online
// backup), refine the copy, build the NEW store from the copy (empty schema +
// reconstructed knowledge only — no raw records), then swap the new store in
// as the live store (the old file is the backup).
//
// Same-generation retention (isrefine sweep [store] [--days N]): per-request rows
// (demand / retrieval settlement / settlement / execution state) past the window are
// deleted, default 7 days. Maintenance, not a gate — no bloating without a swap.
if args[1] == "sweep" {
    var storePath: String?
    var days: Int?
    var i = 2
    while i < args.count {
        switch args[i] {
        case "--days":
            if i + 1 < args.count { days = Int(args[i + 1]) }
            i += 2
        default:
            if let n = Int(args[i]) { days = n }
            else if storePath == nil { storePath = args[i] }
            i += 1
        }
    }
    let path = storePath
        ?? refinementRoot().appendingPathComponent("vericarry.sqlite3").path
    let db = try ESISDatabase(url: URL(fileURLWithPath: path))
    defer { db.close() }
    try db.runMigrations()
    let report = try db.sweepPerRequestRetention(
        days: days ?? ESISDatabase.refinementPerRequestRetentionDays)
    try printJSON([
        "ok": true, "store": path, "days": report.days, "cutoff": report.cutoff,
        "deleted": report.deleted, "total": report.total,
    ])
    exit(0)
}

if args[1] == "gen-copy", args.count == 4 {
    let report = try ESISDatabase.copyRefinementGeneration(
        from: URL(fileURLWithPath: args[2]),
        to: URL(fileURLWithPath: args[3]))
    try printJSON([
        "source": report.source, "target": report.target,
        "pages": report.pages, "bytes": report.bytes,
    ])
    exit(0)
}

// Build the new generation store: an empty database that receives only the
// reconstructed knowledge (rooms, active nodes at their current version, the
// version's source anchors, current edges, lineage). Old versions and raw
// records stay in the old generation / backup.
if args[1] == "gen-build", args.count == 4 {
    let report = try ESISDatabase.buildKnowledgeGeneration(
        from: URL(fileURLWithPath: args[2]),
        to: URL(fileURLWithPath: args[3]))
    try printJSON([
        "source": report.source, "target": report.target,
        "rooms": report.rooms, "nodes": report.nodes, "versions": report.versions,
        "sources": report.sources, "edges": report.edges, "lineage": report.lineage,
    ])
    exit(0)
}

if args[1] == "gen-swap", args.count == 5 {
    let report = try ESISDatabase.swapRefinementGeneration(
        generation: URL(fileURLWithPath: args[2]),
        live: URL(fileURLWithPath: args[3]),
        backup: URL(fileURLWithPath: args[4]))
    try printJSON([
        "generation": report.generation, "live": report.live, "backup": report.backup,
    ])
    exit(0)
}

fputs("isrefine: unknown command or arguments: \(args.dropFirst().joined(separator: " "))\n", stderr)
fputs("run `isrefine help` for the full usage (命令与参数).\n", stderr)
exit(2)
