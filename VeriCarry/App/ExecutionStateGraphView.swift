import SwiftUI
import VeriCarryRuntimeContract

struct ExecutionStateGraphView: View {
    @EnvironmentObject private var store: ExecutionStateGraphStore
    @State private var mode: Mode = .live
    @State private var selectedID: String?
    @State private var continuationInput = ""
    @State private var selectedCheckpointID: UUID?
    @State private var settleInput = ""

    /// The default window surface is the real engine (Live read-only projection);
    /// the ES Contract reference view (productized demo) stays a switchable page.
    private enum Mode: String, CaseIterable, Identifiable {
        case live = "实时引擎"
        case reference = "契约参考图"

        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("视图", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(8)

            Divider()

            switch mode {
            case .live:
                LiveExecutionStateView()
            case .reference:
                referenceBody
            }
        }
        .navigationTitle("Execution State")
        .frame(minWidth: 720, minHeight: 480)
    }

    private var referenceBody: some View {
        HSplitView {
            List {
                ForEach(store.states.filter { $0.parentID == nil }) { state in
                    StateNodeView(
                        state: state,
                        states: store.states,
                        selection: $selectedID
                    )
                }
            }
            .frame(minWidth: 260, idealWidth: 320)

            inspector
                .frame(minWidth: 380, idealWidth: 480)
        }
        .onAppear {
            if selectedID == nil {
                selectedID = store.states.first?.id
            }
            if store.states.isEmpty, store.loadError == nil {
                do {
                    _ = try store.create()
                } catch {
                    store.operationError = String(describing: error)
                }
                selectedID = store.states.first?.id
            }
        }
    }

    private var selectedState: ExecutionStateRecord? {
        store.state(selectedID)
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let error = store.loadError ?? store.operationError {
                Text(error)
                    .font(.footnote)
                    .foregroundColor(.red)
            }

            if let state = selectedState {
                detail(state)
            } else {
                Text("选择一个 State")
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ state: ExecutionStateRecord) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(state.id).font(.title2.weight(.semibold))
                Text("Representation: Reference")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            properties(state)

            continuationEditor
            lifecycleActions(state)
            settleSection(state)
            restoreSection(state)
            diagnostics

            Spacer()
        }
    }

    private func properties(_ state: ExecutionStateRecord) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                Text("Identity").foregroundStyle(.secondary)
                Text(state.id).font(.system(.body, design: .monospaced))
            }
            GridRow {
                Text("Parent").foregroundStyle(.secondary)
                Text(state.parentID ?? "root").font(.system(.body, design: .monospaced))
            }
            GridRow {
                Text("Position").foregroundStyle(.secondary)
                Text(String(state.position))
            }
            GridRow {
                Text("Anchor").foregroundStyle(.secondary)
                Text(String(state.anchor.prefix(16)))
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }
            GridRow {
                Text("Continuation").foregroundStyle(.secondary)
                Text(state.continuationID).font(.system(.body, design: .monospaced))
            }
            GridRow {
                Text("Status").foregroundStyle(.secondary)
                Text(state.lifecycle.rawValue)
            }
            GridRow {
                Text("Durable").foregroundStyle(.secondary)
                Text(state.checkpointIDs.isEmpty ? "none" : "\(state.checkpointIDs.count) checkpoint(s)")
            }
        }
    }

    private var continuationEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Continue this State")
                .font(.headline)
            HStack {
                TextField("token", text: $continuationInput)
                    .textFieldStyle(.roundedBorder)
                Button("Continue") {
                    run { guard let state = selectedState else { return }
                        try store.continueState(state, input: continuationInput)
                        continuationInput = ""
                    }
                }
                .disabled(continuationInput.isEmpty || selectedState?.lifecycle == .discarded)
            }
        }
    }

    private func lifecycleActions(_ state: ExecutionStateRecord) -> some View {
        HStack {
            Button("Save") { run { try store.save(state) } }
                .disabled(state.lifecycle == .discarded)
            Button("Fork") { run { _ = try store.fork(state) } }
                .disabled(state.lifecycle == .discarded)
            Button("Release") { run { try store.release(state) } }
                .disabled(state.checkpointIDs.isEmpty)
            Button("Discard", role: .destructive) { run { try store.discard(state) } }
                .disabled(state.lifecycle == .discarded)
        }
    }

    /// Settlement action wired to the production native pre-settlement authority.
    ///
    /// The button calls `store.settleProducerResult`, which runs the native result-
    /// contract gate and only then commits to the authoritative SQLite store. On a
    /// contract refusal the error is surfaced in `store.operationError` and NOTHING
    /// is written (fail-closed), so this is a real, app-reachable production call
    /// chain rather than an orphaned API.
    private func settleSection(_ state: ExecutionStateRecord) -> some View {
        let receipts = (store.document.settlements ?? []).filter { $0.stateID == state.id }
        return VStack(alignment: .leading, spacing: 6) {
            Text("Settle (Native Gate)").font(.headline)
            Text("Producer result must commit to this State's IS next-input: \"\(state.nextInput)\"")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack {
                TextField("RESULT=<text>", text: $settleInput)
                    .textFieldStyle(.roundedBorder)
                    .disabled(state.lifecycle == .discarded)
                Button("Fill from IS") { settleInput = "RESULT=\(state.nextInput)" }
                    .disabled(state.nextInput.isEmpty)
            }
            HStack {
                Button("Settle via Native Gate") {
                    run { _ = try store.settleProducerResult(generatedText: settleInput, boundToState: state) }
                }
                .disabled(state.nextInput.isEmpty || settleInput.isEmpty || state.lifecycle == .discarded)
                Text(receipts.isEmpty ? "no settlement" : "\(receipts.count) settled")
                    .font(.footnote)
                    .foregroundStyle(receipts.isEmpty ? .secondary : .primary)
            }
        }
    }

    private func restoreSection(_ state: ExecutionStateRecord) -> some View {
        let points = store.checkpoints(for: state.id)

        return VStack(alignment: .leading, spacing: 6) {
            Text("Restore").font(.headline)
            Picker("Checkpoint", selection: $selectedCheckpointID) {
                Text("none").tag(UUID?.none)
                ForEach(points) { checkpoint in
                    Text("\(checkpoint.position) · \(checkpoint.id.uuidString.prefix(8))")
                        .tag(UUID?.some(checkpoint.id))
                }
            }
            Button("Restore fail-closed") {
                run {
                    guard let checkpoint = points.first(where: { $0.id == selectedCheckpointID }) else {
                        throw ExecutionGraphError.invalidCheckpoint("select a checkpoint")
                    }
                    try store.restore(state, checkpoint: checkpoint)
                }
            }
            .disabled(selectedCheckpointID == nil || state.lifecycle == .discarded)
        }
    }

    private var diagnostics: some View {
        DisclosureGroup("Representation Declaration") {
            Text(ESContract.declaration)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func run(_ operation: () throws -> Void) {
        do {
            try operation()
        } catch {
            store.operationError = String(describing: error)
        }
    }
}

private struct StateNodeView: View {
    let state: ExecutionStateRecord
    let states: [ExecutionStateRecord]
    @Binding var selection: String?

    private var children: [ExecutionStateRecord] {
        states.filter { $0.parentID == state.id }
    }

    var body: some View {
        if children.isEmpty {
            row
        } else {
            DisclosureGroup(isExpanded: .constant(true)) {
                ForEach(children) { child in
                    StateNodeView(state: child, states: states, selection: $selection)
                }
            } label: {
                row
            }
        }
    }

    private var row: some View {
        Button {
            selection = state.id
        } label: {
            HStack {
                Image(systemName: state.lifecycle == .discarded ? "xmark.circle" : "circle.hexagongrid")
                    .foregroundStyle(state.lifecycle == .discarded ? Color.secondary : Color.accentColor)
                Text(state.id)
                    .font(.system(.body, design: .monospaced))
                Text(state.lifecycle.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(state.position))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(selection == state.id ? Color.accentColor.opacity(0.14) : Color.clear)
    }
}

/// Real-engine view: reads the Service's read-only projection and polls at 2s;
/// its task cancels when the view disappears. With no in-process runtime
/// (external / cloud / stopped) it shows a placeholder — state is never faked.
private struct LiveExecutionStateView: View {
    @EnvironmentObject private var svc: Service
    @State private var snapshot: EngineExecutionStateSnapshot?

    var body: some View {
        Group {
            if let snapshot {
                content(snapshot)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "bolt.slash")
                        .font(.title)
                        .foregroundStyle(.secondary)
                    Text("无进程内执行状态")
                    Text("外部进程 / 云后端运行中，或运行时已停止")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            while !Task.isCancelled {
                svc.refreshExecutionState()
                snapshot = svc.executionState
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func content(_ snapshot: EngineExecutionStateSnapshot) -> some View {
        List {
            Section("运行时") {
                LabeledContent("状态", value: snapshot.isRunning ? "运行中" : "已停止")
                LabeledContent("待入请求", value: "\(snapshot.pendingRequests)")
                LabeledContent("生成中", value: "\(snapshot.activeGenerations)")
                LabeledContent("活会话", value: "\(snapshot.sessions.count)")
            }

            Section("活会话（最近活跃在前）") {
                if snapshot.sessions.isEmpty {
                    Text("（无）").foregroundStyle(.secondary)
                }
                ForEach(snapshot.sessions, id: \.mapKey) { card in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(card.label)
                                .font(.system(.body, design: .monospaced))
                            Text("history \(card.historyCount) 条 · \(card.lastActivity.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        HStack(spacing: 4) {
                            if card.requestScoped { badge("一次性", .secondary) }
                        }
                    }
                }
            }

            Section("分支血统（fork 溯源）") {
                if snapshot.forks.isEmpty {
                    Text("（无）").foregroundStyle(.secondary)
                }
                ForEach(Array(snapshot.forks.reversed().enumerated()), id: \.offset) { _, fork in
                    HStack {
                        // Fork provenance is the full storageKey: compact labels
                        // collide (same agent/tail/branch), so a full-key digest
                        // keeps them distinguishable.
                        Text("\(EngineExecutionStateSnapshot.forkProvenanceLabel(storageKey: fork.parent)) → \(EngineExecutionStateSnapshot.forkProvenanceLabel(storageKey: fork.child))")
                            .font(.system(.body, design: .monospaced))
                        Spacer()
                        Text(fork.at.formatted(.relative(presentation: .named)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("执行血统（最近 \(min(snapshot.lineageRecords.count, 20)) 条）") {
                ForEach(Array(snapshot.lineageRecords.suffix(20).reversed()), id: \.executionId) { record in
                    HStack {
                        Text("exec \(record.executionId.prefix(6))")
                            .font(.system(.body, design: .monospaced))
                        statusLabel(record.status)
                        Spacer()
                        Text(duration(record))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private func statusLabel(_ status: ExecutionStatus) -> some View {
        let color: Color
        switch status {
        case .running: color = .blue
        case .completed: color = .green
        case .failed: color = .red
        case .cancelled: color = .orange
        }
        return Text(status.rawValue)
            .font(.caption)
            .foregroundStyle(color)
    }

    private func duration(_ record: ExecutionRecord) -> String {
        guard let end = record.completedAt else { return "…" }
        return String(format: "%.1fs", end.timeIntervalSince(record.startedAt))
    }
}
