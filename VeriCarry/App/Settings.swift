import SwiftUI
import AppKit
import Combine
import VeriCarryRuntimeContract

struct Settings: View {
    @State var envMessage = ""
    @State var cloudAPIProfileID = UUID().uuidString.lowercased()
    /// The saved declaration the form is editing; nil when filling in a new one.
    @State var cloudAPIEditingID: String?
    @State var cloudAPIName = "Cloud API"
    @State var cloudAPIBaseURL = "https://api.openai.com/v1"
    @State var cloudAPIModel = ""
    @State var cloudAPIAlias = ""
    @State var cloudAPIWire: CloudAPIProfile.Wire = .chat
    /// Engine parameters expand only after a local model is selected; collapse on save.
    @State var showEngineParams = false
    /// Panel model selection edits only this draft; view/edit/save do not load it.
    /// Loading is decided only by the primary list (menu “Start / Switch”).
    @State var draftConfig = ModelConfig()
    @State var draftModelPath = ""
    @State var cloudAPIKey = ""
    @State var cloudAPIStatus = ""
    @State var cloudAPICredentialSaved = false
    @EnvironmentObject var svc: Service
    @StateObject var envMgr = EnvManager.shared
    @State var collectionReport = ""
    @State var collectionBusy = false
    /// Receipt finalization token; each write bumps it so stale timers cannot clear.
    @State var collectionToken = 0
    @State var workRoots: [EnvManager.WorkRootEntry] = []
    @State var workRootPendingRemoval: EnvManager.WorkRootEntry?
    @State var informationSpaceStatus = ""
    @State var informationSpaceBusy = false
    @State var digestProgress = ""
    /// Finalization token for one-shot text. Each round increments it; a stale timer
    /// that sees the new number does not clear this round’s progress after 10 seconds.
    @State var transientToken = 0
    /// Missing counts for turn ledger / time / summary / keywords; the UI entry point.
    @State var gaps: ESISDatabase.TurnGapCounts?
    /// IS consumption contract: global owner rules live in contract@owner. Read-only:
    /// the body has one source; settings can edit only the “Custom append” field below.
    @State var contractNote: ESISDatabase.ProjectNote?
    @State var contractLoaded = false
    /// Read failure differs from “does not exist”; on failure, keep the last good body.
    @State var contractReadError: String?
    /// Both live in `config.json`; `@AppStorage` writes the legacy plist,
    /// which is exactly the second owner this change removed.
    @State var contractAddendum = AppConfig.isContractAddendum
    @State var traceDiagnostics =
        AppConfig.traceDiagnosticsOverride ?? RuntimeTraceLogger.diagnosticsDefault
    /// Attribution recovery: pending queue, abandoned records, room gaps select entry.
    @State var spaceRetry: ESISDatabase.SpaceAssignmentRetryStatus?
    /// Gap stays hidden until “Refresh Status”; Start/Stop then appears to its right.
    @State var gapsRevealed = false
    /// Stop switch for long digest task. Users kill the process, so provide a button.
    /// provide a button. State and polling live in `TurnDigestScheduler.DigestStop`
    /// (lock-protected; can interrupt a running generation); the UI only presses it.
    @State var repairStop = TurnDigestScheduler.DigestStop()
    /// Library rooms. Directory rooms appear in the working-directory row above, so
    /// list only internal rooms without directories (VeriCarry / Information Space / local
    /// inference / other); store each directory’s room in `rootRoomTitles` for its row.
    @State var rooms: [RoomSummary] = []
    @State var rootRoomTitles: [String: String] = [:]
    @State var roomMessage = ""
    @State var newRoomTitle = ""
    @State var showingNewRoom = false
    /// Multi-select merge checkboxes; rooms are names, so each check is one merge.
    @State var selectedRooms: Set<String> = []
    /// Delete name: takeover room → `pendingDeletion`; sole room → `roomWithoutHome`.
    @State var pendingDeletion: DeletionRequest?
    @State var roomWithoutHome: RoomSummary?
    /// Before merge, confirm which name to keep and show it in the confirmation dialog.
    @State var pendingMergeTitle: String?
    @State var mergeRoomTitle = ""
    @State var pendingMergeID: String?
    /// Rename-and-keep is the fallback when no room can take over a deleted name.
    @State var renameTarget: RoomSummary?
    /// A new room provides the takeover target for a name being deleted.
    @State var pendingHandover: RoomSummary?

    struct RoomSummary: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let titleSource: String
        let kind: String
        let roots: Int
        let turns: Int
    }

    struct DeletionRequest: Identifiable, Sendable {
        let id = UUID()
        let room: RoomSummary
        let target: RoomSummary
    }

    /// The version footer reads CFBundleShortVersionString + CFBundleVersion from
    /// the bundle so it tracks each release; a hardcoded version drifts from the app.
    static let versionFooter: String = {
        let info = Bundle.main.infoDictionary
        let marketing = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "VeriCarry v\(marketing) (build \(build))"
    }()


    /// Three pages: local models / database / version. These are separate concerns;
    /// mixing database and model state on one page makes both harder to scan.
    private enum Tab { case settings, informationSpace, version }
    @State private var tab: Tab = .settings

    var body: some View {
        VStack(spacing: 0) {
            // Top tab row: window is 420 wide, non-resizable — a sidebar won't fit.
            Picker("", selection: $tab) {
                Text("设置").tag(Tab.settings)
                Text("信息空间").tag(Tab.informationSpace)
                Text("版本").tag(Tab.version)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.top, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch tab {
                    case .settings: settingsSection
                    case .informationSpace: informationSpaceSection
                    case .version: versionSection
                    }
                }
                .padding()
            }
            .onAppear {
                loadCloudAPISettings()
                refreshWorkRoots()
                refreshRooms()
                refreshGapCounts()
            }
            .onReceive(NotificationCenter.default.publisher(for: EnvManager.workRootsDidChange)) { _ in
                refreshWorkRoots()
            }
        }
    }

    /// First page: local model — backend, params, command line, save/restart/reset.
    @ViewBuilder
    var settingsSection: some View {
        // Cloud upstreams and local models are two halves of one thing: each is just
        // an id in `/v1/models`. One box, two sections. No explanation under the title.
        sectionBox("模型") {
            VStack(alignment: .leading, spacing: 8) {
                if svc.cloudAPIProfiles.isEmpty {
                    Text("还没有声明云端上游。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(svc.cloudAPIProfiles, id: \.id) { profile in
                        HStack(spacing: 6) {
                            Text(profile.name).font(.caption.weight(.medium))
                            Text(cloudAPIDiscoveredLine(for: profile))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button(cloudAPIEditingID == profile.id ? "正在编辑" : "编辑") {
                                beginEditing(profile)
                            }
                            .buttonStyle(.borderless)
                            .disabled(cloudAPIEditingID == profile.id)
                            Button("删除", role: .destructive) {
                                deleteCloudAPIProfile(profile)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Divider().padding(.vertical, 2)
                }

                TextField("配置名称", text: $cloudAPIName)
                    .textFieldStyle(.roundedBorder)
                TextField("API Base URL（包含 /v1）", text: $cloudAPIBaseURL)
                    .textFieldStyle(.roundedBorder)
                Picker("协议", selection: $cloudAPIWire) {
                    ForEach(CloudAPIProfile.Wire.allCases, id: \.self) { wire in
                        Text(wire.label).tag(wire)
                    }
                }
                .pickerStyle(.menu)
                TextField("模型名（可选；探测不到模型时的兜底，如 deepseek-v4.1-flash-1214）",
                          text: $cloudAPIModel)
                    .textFieldStyle(.roundedBorder)
                TextField("别名（可选；Claude Code 里人工填的 Model ID）",
                          text: $cloudAPIAlias)
                    .textFieldStyle(.roundedBorder)
                SecureField(
                    cloudAPICredentialSaved ? "已保存 API Key；输入新值可替换" : "API Key",
                    text: $cloudAPIKey)
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 8) {
                    Button(cloudAPIEditingID == nil ? "新增并启用" : "保存并启用") {
                        guard saveCloudAPISettings() else { return }
                        Task { @MainActor in await svc.start(.cloudAPI) }
                    }
                    .buttonStyle(.borderedProminent)

                    Button("新建一条") {
                        resetCloudAPIForm()
                    }
                    .buttonStyle(.bordered)

                    Button("重新探测") {
                        svc.reloadCloudProfiles()
                        cloudAPIStatus = "正在用 Keychain 里的 Key 重新探测供应商模型…"
                    }
                    .buttonStyle(.bordered)

                    if cloudAPICredentialSaved {
                        Button("删除 Key", role: .destructive) {
                            deleteCloudAPIKey()
                        }
                        .buttonStyle(.borderless)
                    }
                }

                HStack(spacing: 6) {
                    Image(systemName: cloudAPICredentialSaved ? "lock.fill" : "lock")
                        .foregroundColor(.secondary)
                    Text(cloudAPICredentialSaved
                         ? "API Key 已保存在 macOS Keychain"
                         : "API Key 尚未保存")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if !cloudAPIStatus.isEmpty {
                    Text(cloudAPIStatus)
                        .font(.caption)
                        .foregroundColor(cloudAPIStatus.contains("失败") ? .red : .secondary)
                        .textSelection(.enabled)
                }
            }

            Divider().padding(.vertical, 6)

            modelCatalogSection
        }

        // MARK: - Unified command console
        sectionBox("统一命令控制台") {
            VStack(alignment: .leading, spacing: 12) {
                TextField("输入命令，例如 hf download ... / llama-server ...", text: $envMgr.commandInput, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    // Disabled during download: no mid-flight edits, focus released —
                    // otherwise the focused NSTextField field editor swallows the
                    // post-completion programmatic reset (commandInput reset lives in
                    // EnvManager: the bound value changes but the ring does not).
                    .disabled(envMgr.isDownloading)
                    .onSubmit {
                        executeCommand()
                    }

                HStack(spacing: 8) {
                    Button("下载") {
                        Task {
                            await envMgr.downloadModel(command: envMgr.commandInput)
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(envMgr.isDownloading)

                    Button("升级") {
                        Task {
                            // Explicit upgrade: switch to llama.cpp, then rebuild
                            // from upstream latest; an installed build is no excuse.
                            await envMgr.upgradeLlamaCpp()
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(envMgr.commandStatus == "构建中")

                    Button(envMgr.isRecording ? "停止记录" : "记录") {
                        if envMgr.isRecording {
                            envMgr.stopTraceRecording()
                        } else {
                            envMgr.startTraceRecording()
                        }
                    }
                    .buttonStyle(.bordered)

                    Button("复制") {
                        copyCommandLog()
                    }
                    .buttonStyle(.bordered)

                    Spacer()
                }

                Text("状态：\(envMgr.commandStatus)")
                    .font(.caption)
                    .foregroundColor(envMgr.isRecording ? .orange : .secondary)

                if envMgr.isDownloading || !envMgr.commandLog.isEmpty {
                    commandLogView(log: envMgr.commandLog)
                }
            }
        }

        // MARK: - Actions
        HStack(spacing: 12) {
            Button("保存默认") {
                svc.saveConfigAsModelDefault()
            }

            Button("重启服务") {
                svc.saveConfigAsModelDefault()
                Task {
                    await svc.restartSelected()
                }
            }
            .buttonStyle(.borderedProminent)

            Spacer()

            Button("重置") {
                AppConfig.resetAll()
                // `config.json` is the only store, so the fields mirrored in
                // `@State` have to follow the reset themselves.
                contractAddendum = AppConfig.isContractAddendum
                traceDiagnostics =
                    AppConfig.traceDiagnosticsOverride ?? RuntimeTraceLogger.diagnosticsDefault
            }
            .foregroundColor(.red)
        }
        .padding(.horizontal)
    }
    /// Repository URL. The release page gives identity and destination only; a copied blurb would go stale.
    static let repoURL = URL(string: "https://github.com/slamfinger/VeriCarry")!

    /// Page three: version. The version string is read from the bundle (see versionFooter), not hard-coded;
    /// changelog and license are not embedded but linked to the repository — text copied into the app lags behind the repository.
    @ViewBuilder
    var versionSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            apiAddressBox
            sectionBox("日志") {
                Toggle("诊断日志（协议、digest 管线、提示形状、工具治理）",
                       isOn: $traceDiagnostics)
                    .toggleStyle(.switch)
                    .onChange(of: traceDiagnostics) { _, value in
                        AppConfig.set(value ? "1" : "0", for: .traceDiagnostics)
                    }
            }
            // The build footer and the release notes are reference material: the
            // addresses and the switch a reader comes here to use come first.
            SettingsVersionSection()
                // The boxes above carry their own inset; this block is bare
                // text, so add the same inset or it hangs to the left.
                .padding(.horizontal)
        }
    }

    /// Both addresses are always shown, whatever mode the node is in now: the
    /// reader is copying a URL for another tool, so what matters is where that
    /// tool runs, not where this window was last switched.
    var apiAddressBox: some View {
        sectionBox("API 地址") {
            VStack(alignment: .leading, spacing: 8) {
                apiAddressRow("本机", value: AppConfig.localAPIAddress)
                apiAddressRow("局域网", value: AppConfig.lanAPIAddress)
            }
        }
    }

    func apiAddressRow(_ label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .leading)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button("复制") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
            .buttonStyle(.borderless)
        }
    }
    // MARK: - Command Actions
    func executeCommand() {
        let command = envMgr.commandInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        Task {
            await envMgr.executeCommand(command)
        }
    }

    func copyCommandLog() {
        let text = envMgr.commandLog
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Minimal reusable components
    @ViewBuilder
    func sectionBox<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            content()
        }
        .padding(.horizontal)
        Divider()
    }

    func paramRow(_ label: String, value: Binding<Float>, range: ClosedRange<Float>, step: Float) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .frame(width: 80, alignment: .leading)
            TextField("", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 50)
            Stepper("", value: value, in: range, step: step)
                .labelsHidden()
        }
    }

    func intRow(_ label: String, value: Binding<Int>, width: CGFloat) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .frame(width: 80, alignment: .leading)
            TextField("", value: value, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: width)
        }
    }

    @ViewBuilder
    func commandLogView(log: String) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(log.isEmpty ? "等待命令输出..." : log)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundColor(log.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
                    .id("COMMAND_LOG_BOTTOM")
            }
            .onChange(of: log) { _, _ in
                proxy.scrollTo("COMMAND_LOG_BOTTOM", anchor: .bottom)
            }
        }
        .frame(minHeight: 180, maxHeight: 300)
        .background(Color(NSColor.textBackgroundColor))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.gray.opacity(0.3))
        )
    }
}
