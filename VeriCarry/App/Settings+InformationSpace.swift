import SwiftUI
import AppKit
import Combine
import VeriCarryRuntimeContract

extension Settings {
    /// Second page: database — external dirs, gaps/backfill, rooms, receipts.
    @ViewBuilder
    var informationSpaceSection: some View {
        // MARK: - Information Space
        VStack(alignment: .leading, spacing: 16) {
            informationSpaceBox
            contractBox
        }
        .onAppear { loadContract() }
    }

    @ViewBuilder
    var informationSpaceBox: some View {
        sectionBox("Information Space（数据库）") {
            VStack(alignment: .leading, spacing: 10) {
                workRootsPanel
                if !envMessage.isEmpty {
                    Text(envMessage).font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                // Two entry points, two jobs — keep them separate:
                //   Ingestion = entry: person picks a directory, imports sessions,
                //     and records it as the backfill source — one dataset, one pick.
                //   Status refresh = close-out: counts gaps, then reveals the gap row
                //     so 'Start' can act — see the gap, click to fill. Numbers with
                //     no matching action stay out — ask the agent for those counts.
                HStack(spacing: 10) {
                    Button("状态刷新") {
                        gapsRevealed = true
                        refreshGapCounts()
                    }
                    .help("数一遍缺口：轮账、时间、摘要、关键词各缺多少")
                    Button("信息采集…") { collectFromDirectory() }
                        .disabled(collectionBusy || informationSpaceBusy)
                        .help("选一个导出目录：会话搬进来，同时记作时间回填的来源目录")
                    if collectionBusy || informationSpaceBusy {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                }
                // Gaps appear below the button, Start/Stop grows to its right —
                // see the size of the gap first, then decide to act; it retracts
                if gapsRevealed {
                    gapLine
                    spaceRetryLine
                }
                if !digestProgress.isEmpty {
                    Text(digestProgress)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !collectionReport.isEmpty {
                    Text(collectionReport)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if !informationSpaceStatus.isEmpty {
                    Text(informationSpaceStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    /// Contract cell. The protocol body is a code constant
    /// (`ISConsumptionProtocol`) delivered in the instruction block each turn;
    /// this panel reports its version, then the optional `contract@owner`
    /// addition and the human-written append field. Additions are optional —
    /// an absent note is the normal state, not a missing contract.
    @ViewBuilder
    var contractBox: some View {
        sectionBox("IS 消费契约") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption2)
                        .foregroundColor(.green)
                    Text("内置协议 \(ISConsumptionProtocol.version) · 代码内置，随包发布，每轮进前缀")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                if let note = contractNote {
                    HStack(spacing: 6) {
                        Text("追加 · contract@owner · note \(String(note.noteID.prefix(8))) · "
                            + "记于 \(Self.stampLabel(note.recordedAt))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("重新读取") { loadContract() }
                            .controlSize(.small)
                    }
                    if let contractReadError {
                        Text("重新读取失败；仍用上次成功读取的追加：\(contractReadError)")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                } else if contractLoaded, let contractReadError {
                    Text("追加 note 读取失败，不能据此判断它不存在：\(contractReadError)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("重试读取") { loadContract() }
                        .controlSize(.small)
                } else if contractLoaded {
                    Text("可选追加：未记 contract@owner —— 只用内置协议。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("正在读取追加 note…").font(.caption).foregroundStyle(.secondary)
                }

                TextEditor(text: $contractAddendum)
                    .font(.caption)
                    .frame(minHeight: 56, maxHeight: 96)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.secondary.opacity(0.3)))
                    .onChange(of: contractAddendum) { _, value in
                        AppConfig.set(value, for: .isContractAddendum)
                    }
            }
        }
    }

    /// Recorded at: the note keeps a bit-exact time string; this shows it for humans.
    static func stampLabel(_ raw: String) -> String {
        guard let seconds = Double(raw) else { return raw }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSinceReferenceDate: seconds))
    }

    func loadContract() {
        contractLoaded = false
        contractReadError = nil
        Task.detached(priority: .utility) {
            let outcome: Result<ESISDatabase.ProjectNote?, Error>
            do {
                // contract is the global agent rule; contract@owner is the sole copy.
                // Read paths must not create an empty DB, or faults fake 'no contract'.
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: false)
                defer { db.close() }
                let kind = ESISDatabase.scopedKind(
                    "contract", scope: ESISDatabase.ownerNamespace)
                outcome = .success(try db.currentProjectNote(kind: kind))
            } catch {
                Service.log("[contract] 读契约失败：\(error)", level: .error)
                outcome = .failure(error)
            }
            await MainActor.run {
                switch outcome {
                case .success(let note):
                    contractNote = note
                    contractReadError = nil
                case .failure(let error):
                    // Do not map I/O or permission errors to nil; that would erase contract text already displayed.
                    contractReadError = String(describing: error)
                }
                contractLoaded = true
            }
        }
    }

    /// Gaps fit on one line: sessions to ledger, rounds to time, summaries, keywords; start/stop on the right.
    /// Start appears only while gaps remain; stop appears only while running — when backfill finishes both
    /// disappear, so no one has to watch which step to click.
    var gapLine: some View {
        SettingsGapLine(
            gaps: gaps, busy: informationSpaceBusy,
            onStart: { runRepair() }, onStop: { repairStop.cancel() })
    }

    /// Count gaps. Four COUNTs, no object bytes touched — fast enough to recount after every backfill.
    func refreshGapCounts() {
        Task.detached(priority: .utility) {
            var counts: ESISDatabase.TurnGapCounts?
            var retry: ESISDatabase.SpaceAssignmentRetryStatus?
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                counts = try db.turnGapCounts()
                retry = try db.spaceAssignmentRetryStatus()
            } catch {
                Service.log("[gaps] 数缺口失败：\(error)", level: .error)
            }
            let resolvedCounts = counts
            let resolvedRetry = retry
            await MainActor.run {
                if let resolvedCounts { gaps = resolvedCounts }
                spaceRetry = resolvedRetry
            }
        }
    }

    /// Attribution retry queue row: pending, abandoned, and the last failure reason.
    /// Status only, no buttons — replay is part of the Start finalization and of startup replay;
    /// both run automatically, so there is no second action to click.
    var spaceRetryLine: some View {
        SettingsSpaceRetryLine(spaceRetry: spaceRetry, gaps: gaps)
    }

    /// Backfill runs to completion in four steps plus a finalization, with no next-step clicks:
    ///
    /// 1 ledger (backfill) → 2 time → 3 summary → 4 keywords → finalization: room attribution.
    /// Each step feeds the next (no ledger means no rounds, no summary means no keywords, no keywords means no rooms).
    /// Local model and DB run the steps in order; humans only start and stop.
    ///
    /// Rooms go last rather than counting as a fifth step: they consume no gap (they recompute), and they also
    /// run separately when collection completes — new rounds must be routed on arrival.
    func runRepair() {
        guard !informationSpaceBusy else { return }
        informationSpaceBusy = true
        // Clear any report still shown from the previous run: once this run starts, the panel shows only its progress.
        transientToken += 1
        informationSpaceStatus = ""
        repairStop.reset()
        let stop = repairStop
        let exportDir = SourceTimeExport.directory
        digestProgress = "1/4：补轮账"

        Task.detached(priority: .utility) {
            var lines: [String] = []
            func act(_ body: (ESISDatabase) throws -> String) {
                do {
                    let db = try ESISDatabase(
                        url: ManagedPaths.databaseURL, createIfNeeded: true)
                    defer { db.close() }
                    try db.runMigrations()
                    lines.append(try body(db))
                } catch {
                    lines.append("中断：\(error)")
                }
            }

            // 1 ledger. If stop is pressed right after start, no further database work begins.
            if !stop.isCancelled {
                act { db in
                    let r = try db.backfillImportedTurnLedger()
                    return "轮账：导入 \(r.importedTurnsTotal) 轮（本次补 \(r.turnsInserted)，"
                        + "保留 \(r.sessionsKept) 个会话原轮号）"
                }
            }

            // 2 time
            if !stop.isCancelled {
                await MainActor.run { digestProgress = "2/4：补时间" }
                act { db in
                    let r = try db.backfillSourceTimes(
                        deepseekJSON: exportDir.flatMap(SourceTimeExport.deepseekFile),
                        aistudioDirectories: exportDir.map(SourceTimeExport.subdirectories) ?? [])
                    var text = "时间：命中 \(r.updated) 轮，缺 \(r.missing) 轮"
                    if r.missing > 0 {
                        let detail = r.missByPrefix
                            .sorted { $0.value > $1.value }
                            .map { "\($0.key) 缺 \($0.value)" }
                            .joined(separator: "、")
                        text += "（\(detail)）"
                        if exportDir == nil {
                            text += "；AI Studio／深寻要给一次导出目录"
                        }
                    }
                    return text
                }
            }

            // 3 summary
            if !stop.isCancelled {
                await MainActor.run { digestProgress = "3/4：补摘要" }
                let result = await TurnDigestScheduler.fillMissing(
                    stop: stop
                ) { done, total in
                    Task { @MainActor in digestProgress = "补摘要 \(done)/\(total)" }
                }
                lines.append(receiptLine(title: "摘要", result: result))
            }

            // 4 keywords
            if !stop.isCancelled {
                await MainActor.run { digestProgress = "4/4：补关键词" }
                let result = await TurnDigestScheduler.repairKeywords(
                    stop: stop
                ) { done, total in
                    Task { @MainActor in digestProgress = "补关键词 \(done)/\(total)" }
                }
                lines.append(receiptLine(title: "关键词", result: result))
            }

            // Finalization: room attribution. Routing is accurate only after keywords are backfilled.
            // Replay is folded in — enqueue first, then re-arm abandoned rounds — so one Start
            // press covers it; there is no separate replay button.
            if !stop.isCancelled {
                await MainActor.run { digestProgress = "收尾：补房间" }
                act { db in
                    let added = try db.enqueueDigestsWithoutRoom()
                    let armed = try db.resetSpaceAssignmentRetries()
                    let retry = try db.retryPendingSpaceAssignments()
                    let r = try db.assignTurnSpaces()
                    return "房间：\(r.rowsWritten) 行归属（关键词命中 \(r.keywordHits) 轮），"
                        + "重放 补入队 \(added)／重新武装 \(armed)／试 \(retry.retried) 成 \(retry.succeeded)"
                }
                await MainActor.run { refreshRooms() }
            }
            await finish(lines, stop: stop.isCancelled)
        }
    }

    /// Backfill receipt line: counts, then failure detail — every failed round is named
    /// (malformed / HTTP / DB write); yielding and stopping are not failures and are
    /// reported separately. Detail caps at 8; the full set stays in the gap ledger.
    nonisolated func receiptLine(title: String, result: DigestRepairReceipt) -> String {
        var text = "\(title)：成 \(result.done) 轮，败 \(result.failed) 轮"
        if result.yielded > 0 { text += "，让位 \(result.yielded) 次" }
        if let stoppedAt = result.stoppedAt { text += "，停止于 \(stoppedAt)" }
        var lines = [text]
        for failure in result.failures.prefix(8) {
            lines.append("　· \(failure.key)：\(failure.reason)")
        }
        if result.failures.count > 8 {
            lines.append("　· …另有 \(result.failures.count - 8) 条失败明细")
        }
        return lines.joined(separator: "\n")
    }

    /// Exit of one backfill; stopping and completing share it and differ only in the
    /// opening line. The exit recounts gaps: backfilled is process, remaining judgment.
    ///
    /// These two lines report what just happened, not current state — current state is
    /// the gap, room and service lines. So they retract themselves: progress after 3
    /// seconds, report after 10 for a glance; otherwise they hang until window reopen.
    @MainActor
    func finish(_ lines: [String], stop: Bool) {
        informationSpaceStatus = (stop ? "已停止。这一段留下的是：\n" : "补录完成：\n")
            + (lines.isEmpty ? "没有可补的" : lines.joined(separator: "\n"))
        digestProgress = stop ? "已停止" : "补录完成"
        informationSpaceBusy = false
        refreshRooms()
        refreshGapCounts()
        transientToken += 1
        let token = transientToken
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard transientToken == token, !informationSpaceBusy else { return }
            digestProgress = ""
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            guard transientToken == token, !informationSpaceBusy else { return }
            informationSpaceStatus = ""
        }
    }
}
