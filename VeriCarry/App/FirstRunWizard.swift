import Foundation
import SwiftUI
import VeriCarryRuntimeContract

// First-run setup wizard: a fresh install must reach a complete, usable state.
// A missing ~/.vericarry is the only precondition; the wizard completes the install.
// ① Choose an external working directory; it is written to the database roots.
// ② Import custom external binaries; they move to <root>/bin with mode 0755.
// ③ Bootstrap generation environment: directory tree, llama.cpp, hf, blank database.
//    Existing parts are reused, never replaced; LOCALB and the DMG copy are preserved.
// ④ Place the App in /Applications and restart.
// The menu bar exposes the same entries (see the "Environment" section in MenuPanelView).

enum FirstRunWizard {

    static var doneMarkerURL: URL {
        ManagedPaths.manifests.appendingPathComponent("first-run-done.json")
    }

    static func isNeeded() -> Bool {
        !FileManager.default.fileExists(atPath: doneMarkerURL.path)
    }

    static func markDone(workRoots: [String], binaries: [String]) {
        let payload: [String: Any] = [
            "finished_at": ISO8601DateFormatter().string(from: Date()),
            "version": (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""),
            "work_roots": workRoots,
            "binaries": binaries,
        ]
        try? FileManager.default.createDirectory(
            at: ManagedPaths.manifests, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: doneMarkerURL)
        }
    }

    static func pickDirectory() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    static func pickBinaryFiles() -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    /// Places running App in /Applications (canonical after DMG install) and restarts.
    /// No-op when already in /Applications; a different target is replaced via Trash.
    /// Trashing the old copy is the install-scenario semantic, not data loss.
    @MainActor
    static func moveToAppsAndRelaunch() -> Bool {
        let src = Bundle.main.bundleURL
        let apps = "/Applications"
        if src.deletingLastPathComponent().path == apps { return true }
        let dst = URL(fileURLWithPath: apps).appendingPathComponent(src.lastPathComponent)
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            try fm.moveItem(at: src, to: dst)
        } catch {
            return false
        }
        // Restart so the process runs from the new location.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [dst.path]
        try? process.run()
        NSApp.terminate(nil)
        return true
    }
}

struct FirstRunWizardView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var envMgr = EnvManager.shared

    @State private var step = 0
    @State private var workRoots: [String] = []
        @State private var runLog: [String] = []
    @State private var isRunning = false
    @State private var moveResult: String?

    /// Title version: CFBundleShortVersionString only; if unreadable, omit the version.
    /// Never show a hardcoded version that can go stale; CFBundleVersion is not shown.
    private var marketingVersion: String? {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    private var wizardTitle: String {
        guard let marketingVersion else { return "VeriCarry 安装向导" }
        // Build number goes in the title: same-version packages differ only by build,
        // and this window must show which one is running without a trip to Settings.
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard let build, !build.isEmpty else { return "VeriCarry \(marketingVersion) 安装向导" }
        return "VeriCarry \(marketingVersion)（构建 \(build)）安装向导"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            switch step {
            case 0: welcomeStep
            case 1: workRootStep
            case 2: binaryStep
            case 3: runStep
            case 4: moveStep
            default: EmptyView()
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 720, minHeight: 460, idealHeight: 600)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "shippingbox.and.arrow.down.fill")
                .font(.system(size: 30))
                .foregroundStyle(.blue)
            VStack(alignment: .leading) {
                Text(wizardTitle).font(.title2.bold())
                Text("首次运行：设定工作目录、导入外部二进制、自举生成环境")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Step 0 Welcome and instructions

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("将为你完成以下事项：").font(.body.weight(.medium))
            bullet("1", "选定外部工作目录（Execution State / Information Space 的数据入库范围）")
            bullet("2", "从引擎适配清单勾选外部二进制（自动安装 → ~/.vericarry/bin → 清理缓存）")
            bullet("3", "自举生成环境：目录树、llama.cpp 工具链、hf、数据库（已有则复用，不替换）、LOCALB")
            bullet("4", "把 VeriCarry 落位到 /Applications 并重启")
            Text("目标目录：\(ManagedPaths.managedRoot().path)")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            HStack {
                Spacer()
                Button("开始") { step = 1 }.keyboardShortcut(.defaultAction).controlSize(.large)
            }
        }
    }

    // MARK: Step 1 Working directory (selector on demand)

    private var workRootStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择外部工作目录").font(.headline)
            Text("Execution State / Information Space 的数据入库范围（安装后可在“设置 → Information Space”中增减）")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading) {
                if workRoots.isEmpty {
                    HStack {
                        Image(systemName: "folder.badge.plus").foregroundStyle(.blue)
                        Text("尚未选择").foregroundStyle(.secondary)
                    }.padding(.vertical, 4)
                }
                ForEach(workRoots, id: \.self) { path in
                    HStack {
                        Image(systemName: "folder")
                        Text(path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button {
                            workRoots.removeAll { $0 == path }
                        } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }.padding(.vertical, 2)
                }
            }
            .padding(8).frame(maxWidth: .infinity, minHeight: 130, alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor)).cornerRadius(6)
            HStack {
                Button(workRoots.isEmpty ? "选择目录…" : "再选一个…") { pickAnother() }
                Spacer()
                Button("跳过") { step = 2 }
                Button("下一步") { step = 2 }.keyboardShortcut(.defaultAction)
            }
        }
        // Do not auto-open the directory panel: a working directory is optional,
        // an automatic panel implies a required choice; add-if-desired is valid.
        // The panel stays behind "Choose Directory…"; the page states the consequences.
    }

    private func pickAnother() {
        if let url = FirstRunWizard.pickDirectory(), !workRoots.contains(url.path) {
            workRoots.append(url.path)
        }
    }

    // MARK: Step 2 External binaries (engine adaptation list)

    /// Checked sourceBuild ids; each engine-recipes.json recipe adapts one engine.
    /// Adding a recipe makes the engine appear here; llama.cpp has the only recipe.
    @State private var selectedEngines: Set<String> = []

    private var engineRecipes: [EngineRecipe] {
        EngineRegistry.load(
            manifestURL: ManagedPaths.manifests
                .appendingPathComponent(EngineRegistry.manifestName))
    }

    private var binaryStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("外部二进制（引擎适配清单）").font(.headline)
            Text("勾选要自动安装的引擎（自动下载/构建 → 移入 ~/.vericarry/bin → 清理缓存）；hf 默认随生成环境安装。")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(engineRecipes, id: \.id) { recipe in
                    engineRow(recipe)
                }
                Divider()
                // hf is default, not an optional engine; the downloader is included.
                HStack {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.purple)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("huggingface-cli（hf）").font(.body.weight(.medium))
                        Text("默认安装（模型下载工具 → ~/.vericarry/bin/hf）")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Label("默认", systemImage: "checkmark.circle.fill")
                        .font(.caption2).foregroundStyle(.green)
                }
                .padding(.vertical, 2)
            }
            .padding(8).frame(maxWidth: .infinity, minHeight: 130, alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor)).cornerRadius(6)
            HStack {
                Spacer()
                Button("执行安装") { step = 3 }.keyboardShortcut(.defaultAction)
            }
        }
    }

    @ViewBuilder
    private func engineRow(_ recipe: EngineRecipe) -> some View {
        HStack {
            Image(systemName: iconFor(recipe))
                .foregroundStyle(colorFor(recipe))
            VStack(alignment: .leading, spacing: 1) {
                Text(recipe.displayName).font(.body.weight(.medium))
                Text(subtitleFor(recipe)).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            switch recipe.kind {
            case .sourceBuild:
                Toggle("", isOn: Binding(
                    get: { selectedEngines.contains(recipe.id) },
                    set: { on in
                        if on { selectedEngines.insert(recipe.id) }
                        else { selectedEngines.remove(recipe.id) }
                    }))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
            default:
                Text("采用型").font(.caption2)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15)).cornerRadius(4)
            }
        }
        .padding(.vertical, 2)
    }

    private func iconFor(_ recipe: EngineRecipe) -> String {
        switch recipe.kind {
        case .nativeRuntime: return "cpu"
        case .sourceBuild: return "shippingbox.and.arrow.down"
        case .externalServer: return "network"
        }
    }

    private func colorFor(_ recipe: EngineRecipe) -> Color {
        switch recipe.kind {
        case .sourceBuild: return .blue
        case .nativeRuntime: return .green
        case .externalServer: return .orange
        }
    }

    private func subtitleFor(_ recipe: EngineRecipe) -> String {
        switch recipe.kind {
        case .nativeRuntime: return "内置运行时，无需安装"
        case .sourceBuild:
            return "自动安装（跟随上游最新版本）"
        case .externalServer:
            return "外部服务端：产品采用、不自动安装（\(recipe.id)）"
        }
    }

    // MARK: Step 3 Run bootstrap

    private var runStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("安装执行").font(.headline)
                if isRunning { ProgressView().controlSize(.small) }
                Spacer()
                Text(envMgr.commandStatus).font(.caption).foregroundStyle(.secondary)
            }
            // Live console: setupEnvironment streams progress into commandLog,
            // and runLog alone leaves a long build looking stalled.
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(runLog.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 11, design: .monospaced))
                        }
                        if !envMgr.commandLog.isEmpty {
                            Divider().padding(.vertical, 4)
                            ForEach(
                                Array(envMgr.commandLog.split(separator: "\n").enumerated()),
                                id: \.offset
                            ) { _, line in
                                Text(String(line))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        Color.clear.frame(height: 1).id("console-bottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: envMgr.commandLog) { proxy.scrollTo("console-bottom", anchor: .bottom) }
                .onChange(of: runLog) { proxy.scrollTo("console-bottom", anchor: .bottom) }
            }
            .frame(maxHeight: .infinity)
            .border(Color.secondary.opacity(0.3))
            HStack {
                if isRunning { ProgressView().controlSize(.small) }
                Spacer()
                Button("继续") { step = 4 }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isRunning || runLog.isEmpty)
            }
        }
        .task { await runInstall() }
    }

    // MARK: Step 4 Place in /Applications

    /// When the App already runs from /Applications, this page has nothing to do:
    /// requiring another "Finish" click only repeats that the install is complete.
    /// The page pauses long enough to show the checkmark, then closes itself.
    private var alreadyInstalled: Bool {
        Bundle.main.bundleURL.deletingLastPathComponent().path == "/Applications"
    }

    private var moveStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("落位应用程序文件夹").font(.headline)
            if alreadyInstalled {
                Label("已在 /Applications", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Spacer()
            } else {
                Text("把 VeriCarry 移动到 /Applications 并重启（DMG 内运行时为标准收尾）。")
                if let moveResult, moveResult != "ok" {
                    Text(moveResult).foregroundStyle(.red).font(.caption)
                }
                Spacer()
                HStack {
                    Button("暂不") { finish() }
                    Spacer()
                    Button("移动并重启") {
                        if FirstRunWizard.moveToAppsAndRelaunch() {
                            _ = finishAndClose()
                        } else {
                            moveResult = "移动失败（可能正在从只读介质运行）：请手动拖入 /Applications"
                        }
                    }
                    .controlSize(.large).keyboardShortcut(.defaultAction)
                }
            }
        }
        .task {
            guard alreadyInstalled else { return }
            try? await Task.sleep(nanoseconds: 600_000_000)
            finish()
        }
    }

    // MARK: helpers

    private func bullet(_ n: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(n).font(.callout.bold()).frame(width: 16)
            Text(text).font(.callout)
        }
    }

    @discardableResult
    private static func pickDirectory() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    static func pickBinaryFiles() -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    private func log(_ line: String) {
        runLog.append(line)
    }

    private func runInstall() async {
        guard runLog.isEmpty else { return }
        isRunning = true
        defer { isRunning = false }

        log("== 默认组件（hf）==")
        let hf = await EnvManager.shared.bootstrapHFTool()
        log("hf: \(hf["status"] ?? "?") \(hf["path"] ?? hf["detail"] ?? "")")
        log("== 外部二进制（引擎适配清单自动安装）==")
        for engineID in selectedEngines.sorted() {
            let previous = EnvManager.shared.selectedEngineID
            EnvManager.shared.selectedEngineID = engineID
            await EnvManager.shared.setupEnvironment()
            EnvManager.shared.selectedEngineID = previous
            log("\(engineID): \(EnvManager.shared.commandStatus)")
        }
        log("== 工作目录 ==")
        for path in workRoots {
            let r = EnvManager.shared.registerWorkRoot(path)
            log("\(path): \(r["status"] ?? "?") \(r["root_id"] ?? (r["detail"] ?? ""))")
        }
        log("== 生成环境自举 ==")
        var report = await EnvManager.shared.bootstrapGenerationEnvironment(workRoot: nil)
        // LOCALB first-run ceremony: non-interactive prepare→activate on first launch.
        let ceremony = EnvBootstrapEntry.bootstrapLOCALBCeremony(optIn: true)
        report["localb_ceremony"] = ceremony
        for key in ["engine_manifest", "llama_cpp", "hf", "database", "localb", "localb_ceremony"] {
            if let v = report[key] as? [String: Any] {
                log("\(key): \(v["status"] ?? v["ceremony"] ?? "?")")
            }
        }
        FirstRunWizard.markDone(workRoots: workRoots, binaries: selectedEngines.sorted() + ["hf"])
        log("== 完成 ==")
    }

    private func finish() {
        FirstRunWizard.markDone(workRoots: workRoots, binaries: selectedEngines.sorted() + ["hf"])
        _ = finishAndClose()
    }

    private func finishAndClose() -> Bool {
        NSApp.windows
            .first(where: { ($0.contentView as? NSHostingView<FirstRunWizardView>) != nil })?
            .close()
        return true
    }
}
