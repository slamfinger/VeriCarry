import SwiftUI
import AppKit
import Combine
import VeriCarryRuntimeContract

extension Settings {
    func refreshWorkRoots() {
        workRoots = EnvManager.shared.listWorkRoots()
    }

    func addWorkRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let r = EnvManager.shared.registerWorkRoot(url.path)
        let imported = r["name_import"] as? [String: Any]
        let detail = imported.map { import_ in
            "文件 \(import_["files"] ?? 0) · 新增 \(import_["inserted"] ?? 0) · "
                + "刷新 \(import_["refreshed"] ?? 0) · 缺失 \(import_["missing"] ?? 0)"
        } ?? ""
        envMessage = """
        \(url.lastPathComponent): \(r["status"] ?? "?") \(r["root_id"] ?? (r["detail"] ?? ""))
        \(detail)
        """
        refreshWorkRoots()
        refreshRooms()
    }

    func removeWorkRoot(_ root: EnvManager.WorkRootEntry) {
        let r = EnvManager.shared.removeWorkRoot(rootID: root.rootID)
        envMessage = "\(root.path): \(r["status"] ?? "?")"
        refreshWorkRoots()
        // Directory changes alter room ownership; state and room ledger stay in sync.
        refreshRooms()
    }

    /// Reads the room ledger. Read-only; status refresh reports carriers, this ownership.
    func refreshRooms() {
        let roots = workRoots
        Task.detached(priority: .utility) {
            var rows: [RoomSummary] = []
            var titles: [String: String] = [:]
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                try db.runMigrations()
                rows = try db.listSpaces().map { space in
                    let occupancy = try db.spaceOccupancy(space.spaceID)
                    return RoomSummary(
                        id: space.spaceID, title: space.title,
                        titleSource: space.titleSource, kind: space.kind,
                        roots: occupancy.roots, turns: occupancy.turns)
                }
                for root in roots {
                    if let space = try db.space(forRoot: root.rootID) {
                        titles[root.rootID] = space.title
                    }
                }
            } catch {
                let message = "房间读取失败：\(error)"
                await MainActor.run { roomMessage = message }
                return
            }
            let resolvedRows = rows
            let resolvedTitles = titles
            await MainActor.run {
                rooms = resolvedRows
                rootRoomTitles = resolvedTitles
            }
        }
    }

    func createRoom() {
        let title = newRoomTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let handover = pendingHandover
        pendingHandover = nil
        Task.detached(priority: .utility) {
            let message: String
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                try db.runMigrations()
                let space = try db.createSpace(
                    title: title, kind: "session", titleSource: "human")
                if let handover {
                    let report = try db.mergeSpace(source: handover.id, into: space.spaceID)
                    message = "已建「\(space.title)」接管「\(handover.title)」："
                        + "目录 \(report.movedRoots) · 轮次 \(report.movedTurns)"
                        + " · 会话 \(report.movedSessions)"
                } else {
                    message = "已建房间「\(space.title)」"
                }
            } catch {
                message = "建房间失败：\(error)"
            }
            await MainActor.run {
                roomMessage = message
                refreshRooms()
            }
        }
    }

    /// Delete first asks the library who takes over this name's ownership. No taker means
    /// no delete: names are labels, ownership cannot dangle, so fall back to create or rename.
    func deleteRoomName(_ room: RoomSummary) {
        Task.detached(priority: .utility) {
            var target: RoomSummary?
            var failure: String?
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                if let row = try db.spaceDeletionTarget(for: room.id) {
                    target = RoomSummary(
                        id: row.spaceID, title: row.title,
                        titleSource: row.titleSource, kind: row.kind, roots: 0, turns: 0)
                }
            } catch {
                failure = "查接管房间失败：\(error)"
            }
            let resolvedFailure = failure
            let resolvedTarget = target
            await MainActor.run {
                if let resolvedFailure {
                    roomMessage = resolvedFailure
                } else if let resolvedTarget {
                    pendingDeletion = DeletionRequest(room: room, target: resolvedTarget)
                } else {
                    roomWithoutHome = room
                }
            }
        }
    }

    /// Delete moves ownership to the takeover room, then removes only the name row.
    func handOver(_ request: DeletionRequest) {
        Task.detached(priority: .utility) {
            let message: String
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                let report = try db.mergeSpace(
                    source: request.room.id, into: request.target.id)
                let pass = try? db.assignTurnSpaces()
                message = "已删名字「\(request.room.title)」，归属交给「\(request.target.title)」："
                    + "目录 \(report.movedRoots) · 轮次 \(report.movedTurns)"
                    + " · 会话 \(report.movedSessions)"
                    + (pass.map { "；重算归属 \($0.rowsWritten) 行" } ?? "")
            } catch {
                message = "删名失败：\(error)"
            }
            await MainActor.run {
                pendingDeletion = nil
                roomMessage = message
                refreshRooms()
            }
        }
    }

    /// Multi-select merge. The kept name is chosen automatically: the one with most
    /// members (ties take the later list entry) — but the name is the human's call, so
    /// the dialog opens with that title prefilled and editable. Merge moves ownership
    /// rows (directory/turn/session); turns and objects themselves stay.
    func mergeSelectedRooms() {
        let chosen = rooms.filter { selectedRooms.contains($0.id) }
        guard chosen.count >= 2 else { return }
        let kept = chosen.max { lhs, rhs in
            lhs.turns + lhs.roots < rhs.turns + rhs.roots
        } ?? chosen[0]
        mergeRoomTitle = kept.title
        pendingMergeTitle = kept.title
        pendingMergeID = kept.id
    }

    func commitMerge(keeping title: String) {
        let typed = mergeRoomTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetTitle = typed.isEmpty ? title : typed
        let sources = rooms.filter {
            selectedRooms.contains($0.id) && $0.id != pendingMergeID
        }
        let targetID = pendingMergeID
        pendingMergeTitle = nil
        pendingMergeID = nil
        guard let targetID, !sources.isEmpty else { return }
        Task.detached(priority: .utility) {
            var moved = 0
            var failure: String?
            var attribution = ""
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                // Aliases learn the target's title as it stands at merge time, so the
                // name is settled before the first source is folded in.
                if targetTitle != title {
                    try db.renameSpace(targetID, title: targetTitle)
                }
                for source in sources {
                    let report = try db.mergeSpace(source: source.id, into: targetID)
                    moved += report.movedTurns + report.movedRoots + report.movedSessions
                }
                // The rows just moved were attributed under the rules as they stood
                // before the merge, so re-derive them now that the merged criteria are
                // in the alias table. A failed pass must not read as a failed merge.
                if let pass = try? db.assignTurnSpaces() {
                    let top = pass.byRoom.sorted { $0.value > $1.value }.prefix(2)
                        .map { "\($0.key) \($0.value)" }.joined(separator: " · ")
                    attribution = "；重算归属 \(pass.rowsWritten) 行（\(top)）"
                } else {
                    attribution = "；重算归属未成功，下次刷新状态会补"
                }
            } catch {
                failure = "\(error)"
            }
            let resolvedFailure = failure
            let resolvedMoved = moved
            let resolvedAttribution = attribution
            await MainActor.run {
                roomMessage = resolvedFailure.map { "合并失败：\($0)" }
                    ?? "已合并 \(sources.count) 个名字到「\(targetTitle)」，"
                        + "搬运 \(resolvedMoved) 项归属\(resolvedAttribution)"
                selectedRooms.subtract(sources.map(\.id))
                refreshRooms()
            }
        }
    }

    func renameRoom(_ room: RoomSummary) {
        let title = newRoomTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        renameTarget = nil
        Task.detached(priority: .utility) {
            let message: String
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                try db.renameSpace(room.id, title: title)
                message = "已把「\(room.title)」改名为「\(title)」"
            } catch {
                message = "改名失败：\(error)"
            }
            await MainActor.run {
                roomMessage = message
                refreshRooms()
            }
        }
    }

    /// Information intake: one directory feeds both jobs, which read the same data.
    ///   1 scan its sessions recursively, detect format by structure (Markdown session
    ///     export / Codex log / ChatGPT export / AI Studio / DeepSeek / flat export),
    ///     import into Information Space; 2 record it for time backfill (AI Studio
    ///     session files / DeepSeek conversations.json). Two pickers would diverge.
    /// One-shot, idempotent, not a watcher; cancel changes no state.
    ///
    /// Receipts own their dismissal (success 10s, failure stays): they report what just
    /// happened, not current state—current state is the gap and room rows. Each write
    /// resets the timer; the appended room verdict must not be erased early.
    @MainActor
    func showCollection(_ text: String, appending: Bool = false, keep: Bool = false) {
        collectionReport = appending ? collectionReport + "\n" + text : text
        collectionToken += 1
        guard !keep else { return }
        let token = collectionToken
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard collectionToken == token, !collectionBusy else { return }
            collectionReport = ""
        }
    }

    func collectFromDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择导出目录（会话导出 / 深寻 conversations.json / AI Studio 会话文件）"
        panel.prompt = "采集此目录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        AppConfig.set(url.path, for: .sourceTimeExportDirectory)
        collectionBusy = true
        showCollection("扫描中… \(url.lastPathComponent)", keep: true)
        Task.detached(priority: .utility) {
            let outcome = Result { try MultiFormatCollection().importDirectory(url) }
            await MainActor.run {
                collectionBusy = false
                switch outcome {
                case .success(let report):
                    showCollection("采集完成（来源 \(url.path)）：\n" + report.summary)
                    // Intake moves material; new turns join a room now, not on click.
                    // Unowned turns are unrecognized; the next retrieval misses them.
                    refreshRooms()
                    refreshGapCounts()
                    assignRoomsAfterCollection()
                case .failure(let error):
                    showCollection("采集失败：\(error)", keep: true)
                }
            }
        }
    }

    /// Intake assigns rooms at once, with the same criteria as backfill completion.
    /// Its result appends under the intake receipt so intake alone is not final.
    func assignRoomsAfterCollection() {
        Task.detached(priority: .utility) {
            let message: String
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                try db.runMigrations()
                let r = try db.assignTurnSpaces()
                message = "房间：\(r.rowsWritten) 行归属（自动判定）"
            } catch {
                message = "房间归属失败：\(error)"
            }
            await MainActor.run {
                showCollection(message, appending: true)
                refreshRooms()
                refreshGapCounts()
            }
        }
    }

    /// Same `roots` table as the first-run wizard: +/− edits the external working
    /// directories set at install; files on disk are never touched.
    var workRootsPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("外部工作目录").font(.subheadline)
                Spacer()
                Button { addWorkRoot() } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("添加外部工作目录…")
            }
            if workRoots.isEmpty {
                Text("尚未登记工作目录")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(workRoots) { root in
                    HStack(spacing: 6) {
                        Image(systemName: "folder").font(.system(size: 11))
                        Text(root.path)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let room = rootRoomTitles[root.rootID] {
                            Text(room)
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.12))
                                .cornerRadius(4)
                                .help("这个目录落在库内房间「\(room)」下")
                        }
                        Spacer()
                        Button { workRootPendingRemoval = root } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("移除（只移除索引，不删除磁盘文件）")
                    }
                }
            }
            Divider().padding(.vertical, 4)
            roomsSection
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
        .alert(
            "移除工作目录？",
            isPresented: Binding(
                get: { workRootPendingRemoval != nil },
                set: { if !$0 { workRootPendingRemoval = nil } }
            ),
            presenting: workRootPendingRemoval
        ) { root in
            Button("移除", role: .destructive) { removeWorkRoot(root) }
            Button("取消", role: .cancel) { workRootPendingRemoval = nil }
        } message: { root in
            Text("\(root.path)\n只从数据库移除索引，不会删除磁盘上的文件。")
        }
    }

    /// Library rooms: working-directory rows cover directory rooms; this lists only
    /// non-directory rooms. A room is a name: show name, merge, or delete with handoff.
    @ViewBuilder
    var roomsSection: some View {
        let internalRooms = rooms.filter { $0.roots == 0 }
        let selected = internalRooms.filter { selectedRooms.contains($0.id) }
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("库内房间（无外部目录）").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button {
                    newRoomTitle = ""
                    showingNewRoom = true
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("新建空房间")
                .alert("新建房间", isPresented: $showingNewRoom) {
                    TextField("房间标题", text: $newRoomTitle)
                    Button("创建") { createRoom() }
                    Button("取消", role: .cancel) { pendingHandover = nil }
                } message: {
                    Text(pendingHandover == nil
                        ? "只建一个空房间；轮次与目录的归属不会自动搬进去。"
                        : "建一个新房间，接管「\(pendingHandover!.title)」留下的归属。")
                }
                Button("合并所选") {
                    mergeSelectedRooms()
                }
                .buttonStyle(.borderless)
                .disabled(selected.count < 2)
                .help(selected.count < 2 ? "先勾选两个以上房间" : "把这些房间合并成一个名字")
            }

            if internalRooms.isEmpty {
                Text("没有仅存在于库内的房间")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(internalRooms) { room in
                        HStack(spacing: 6) {
                            Toggle("", isOn: Binding(
                                get: { selectedRooms.contains(room.id) },
                                set: { on in
                                    if on { selectedRooms.insert(room.id) }
                                    else { selectedRooms.remove(room.id) }
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            Text(room.title).font(.caption)
                            Spacer()
                            Button {
                                deleteRoomName(room)
                            } label: {
                                Text("删除").font(.caption2)
                            }
                            .buttonStyle(.borderless)
                            .help("删掉这个房间名：归属交给别的房间，数据与关系不删")
                        }
                    }
                }
                .alert(
                    "删除房间名？",
                    isPresented: Binding(
                        get: { pendingDeletion != nil },
                        set: { if !$0 { pendingDeletion = nil } }
                    ),
                    presenting: pendingDeletion
                ) { request in
                    Button("删除名字", role: .destructive) { handOver(request) }
                    Button("取消", role: .cancel) { pendingDeletion = nil }
                } message: { request in
                    Text("「\(request.room.title)」的归属交给「\(request.target.title)」，"
                        + "只少一个名字；轮次、目录、会话与结算都不动。")
                }
                .alert(
                    "没有可接管的房间",
                    isPresented: Binding(
                        get: { roomWithoutHome != nil },
                        set: { if !$0 { roomWithoutHome = nil } }
                    ),
                    presenting: roomWithoutHome
                ) { room in
                    Button("新建一个接管") {
                        pendingHandover = room
                        roomWithoutHome = nil
                        newRoomTitle = "新房间"
                        showingNewRoom = true
                    }
                    Button("改名保留") {
                        renameTarget = room
                        roomWithoutHome = nil
                        newRoomTitle = room.title
                    }
                    Button("取消", role: .cancel) { roomWithoutHome = nil }
                } message: { room in
                    Text("「\(room.title)」是库里最后一个房间，删掉名字它的归属就没处可去。"
                        + "建一个新房间接管，或者把这个名字留着改一个。")
                }
            }
            if !roomMessage.isEmpty {
                Text(roomMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .alert(
            "合并房间名？",
            isPresented: Binding(
                get: { pendingMergeTitle != nil },
                set: { if !$0 { pendingMergeTitle = nil } }
            ),
            presenting: pendingMergeTitle
        ) { kept in
            TextField("合并后的房间名", text: $mergeRoomTitle)
            Button("合并", role: .destructive) { commitMerge(keeping: kept) }
            Button("取消", role: .cancel) { pendingMergeTitle = nil }
        } message: { _ in
            Text("把勾选的房间并成一个，名字由这里填；其余名字消失。"
                + "轮次、目录、会话与结算都不动。")
        }
        .alert(
            "改房间名",
            isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            ),
            presenting: renameTarget
        ) { room in
            TextField("房间标题", text: $newRoomTitle)
            Button("改名") { renameRoom(room) }
            Button("取消", role: .cancel) { renameTarget = nil }
        } message: { _ in
            Text("只改这一行名字，归属不动。")
        }
    }
}
