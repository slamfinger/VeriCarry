import Darwin
import Dispatch
import Foundation
import Combine
import Crypto
import VeriCarryRuntimeContract

/// Manages external process dependencies and the shared command console.
/// Native MLX itself does not require an external Python environment.
@MainActor
public final class EnvManager: ObservableObject {
    public static let shared = EnvManager()

    /// Default cap for externally installed executables (512 MiB).
    /// Callers may supply a different explicit policy to the installer.
    nonisolated public static let defaultExternalBinaryDownloadLimitBytes: Int64 = 512 * 1_048_576

    // MARK: - Environment
                @Published public var statusMessage = "未构建"

    // MARK: - Hugging Face
    @Published public var isDownloading = false
    @Published public var downloadLog = ""
    @Published public var downloadProgress: Double = 0

    // MARK: - Shared Command Console
    public static let defaultCommandInput = "hf download "
    @Published public var commandInput = EnvManager.defaultCommandInput
    @Published public var commandLog = ""
    @Published public var isRecording = false
    @Published public var commandStatus = "就绪"

    // MARK: - Paths
    // Single source of truth: ManagedPaths (MLX-free runtime resolver). No `models`
    // directory is ever created under the managed root — model weights stay external
    // and are referenced from the Hugging Face cache / user-selected roots only.
    nonisolated public static var vericarryDir: String { ManagedPaths.managedRoot().path }
    nonisolated public static var binDir: String { ManagedPaths.bin.path }
    nonisolated public static var logsDir: String { ManagedPaths.logs.path }
    nonisolated public static var nativeMLXTraceLog: String { ManagedPaths.logs.appendingPathComponent("native_mlx_trace.log").path }

    // MARK: - Engine selection (install page)
    /// Engines selectable at install time: bundled defaults plus any operator
    /// manifest entries. NOT hardcoded to llama.cpp — add an engine via manifest.
    public var availableEngines: [EngineRecipe] {
        EngineRegistry.load(manifestURL: ManagedPaths.manifests.appendingPathComponent(EngineRegistry.manifestName))
    }

    /// Currently chosen engine id (persisted to config).
    @Published public var selectedEngineID: String = AppConfig.get(.selectedEngine) ?? "mlx-native" {
        didSet { AppConfig.set(selectedEngineID, for: .selectedEngine) }
    }

    /// Resolve an engine's lifecycle stage. Downloaded / built / adapted stay three
    /// DISTINCT states — a fetched source is not a built binary and neither is an
    /// adapted VeriCarry runtime.
    public func engineStage(for id: String) -> EngineStage {
        guard let recipe = availableEngines.first(where: { $0.id == id }) else { return .absent }
        let binaryPresent = Self.findSystemLlamaServer() != nil
        // The clone, not the parent directory: bootstrap always creates
        // `sources/`, so testing the parent reported "source pinned" on a
        // machine where nothing had ever been cloned.
        let sourcePinned = FileManager.default.fileExists(
            atPath: ManagedPaths.sources.appendingPathComponent("llama.cpp/.git").path)
        let driverAdapted = id == "mlx-native" ? true : binaryPresent
        return EngineRegistry.resolveStage(recipe: recipe,
                                                 sourcePresentAtPinnedRef: sourcePinned,
                                                 binaryPresent: binaryPresent,
                                                 driverAdapted: driverAdapted,
                                                 healthChecked: binaryPresent)
    }

    /// requirement②: the concrete OpenAI-compatible endpoint VeriCarry will adopt
    /// for a SELECTED external server (ollama / LM Studio / …). `nil` means the
    /// selected engine is not an endpoint-adoptable external server (native MLX,
    /// source-build llama.cpp) or is fail-closed for lack of a manifest endpoint
    /// (SGLang). The install UI uses this to wire the existing remote runtime,
    /// so selecting a server actually routes inference instead of only logging.
    public func adoptedEndpoint(for id: String) -> EngineRegistry.AdoptedEndpoint? {
        guard let recipe = availableEngines.first(where: { $0.id == id }) else { return nil }
        return EngineRegistry.adoptedEndpoint(for: recipe)
    }

    public static var llamaServerExecutable: String {
        Self.findSystemLlamaServer() ?? "\(binDir)/llama-server"
    }

    /// Probed once per process: "the file exists and is executable" is not the
    /// same question as "it starts". An installed `bin/llama-server` can be a
    /// thin shell whose libraries the build/prune cycle has deleted, so
    /// `fileExists && isExecutable` says ready while `--version` dies on
    /// `@rpath/libllama-server-impl.dylib`.
    var llamaServerProbeResult: Bool?

    public var hasLlamaServer: Bool {
        if let cached = llamaServerProbeResult { return cached }
        let runs = Self.findSystemLlamaServer().map { Self.llamaServerRuns($0) } ?? false
        llamaServerProbeResult = runs
        return runs
    }
    public var isEnvironmentReady: Bool { hasLlamaServer }

    // MARK: - Process State
    private var traceProcess: Process?
    private var tracePipe: Pipe?

    private init() {
        checkStatus()
    }

    // MARK: - Status
    public func checkStatus() {
        if hasLlamaServer {
            statusMessage = "llama.cpp 就绪"
        } else if Self.findSystemLlamaServer() != nil {
            // File exists and is permitted, but startup fails: reporting "not installed"
            // sends users to reinstall, so report "cannot start" to route them to upgrade.
            statusMessage = "llama.cpp 已安装但无法启动（缺依赖库，请升级重建）"
        } else {
            statusMessage = "仅 Native MLX 可用，llama.cpp 未安装"
        }
    }

    // MARK: - Shared Command Console
    public func clearCommandLog() {
        commandLog = ""
    }

    /// Completion token: each action gets a new id, so a stale timer sees the change
    /// and skips clearing; otherwise its 8-second deadline erases the running log.
    private var settleToken = 0

    /// Completion: terminal status and log describe the last run, not current state.
    /// Success clears itself: status returns to ready and the log is cleared.
    /// Failure persists: errors must stay readable and copyable, never auto-hide.
    func settle(_ finished: String, after seconds: UInt64 = 8) {
        settleToken += 1
        let token = settleToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard let self, self.settleToken == token,
                  self.commandStatus == finished else { return }
            self.commandStatus = "就绪"
            self.commandLog = ""
        }
    }

    public func appendCommandLog(_ message: String) {
        guard !message.isEmpty else { return }
        commandLog += message
        if !message.hasSuffix("\n") { commandLog += "\n" }
        print(message)
    }

    public func setCommand(_ command: String) {
        commandInput = command
    }

    public func executeCommand(_ command: String) async {
        let normalized = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }

        commandInput = normalized
        commandStatus = "执行中"
        appendCommandLog("$ \(normalized)")

        do {
            try await runCommandWithEnv(command: normalized, workDir: URL(fileURLWithPath: NSHomeDirectory())) { [weak self] output in
                guard let self else { return }
                self.appendCommandLog(output)
            }
            commandStatus = "执行完成"
            commandInput = Self.defaultCommandInput
            settle("执行完成")
        } catch {
            commandStatus = "执行失败"
            appendCommandLog("❌ 执行失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Native MLX Trace
    public func startTraceRecording() {
        guard !isRecording else {
            appendCommandLog("⚠️ Native MLX 记录已经在运行。")
            return
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: Self.logsDir, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: Self.nativeMLXTraceLog) {
                fm.createFile(atPath: Self.nativeMLXTraceLog, contents: nil)
            }
        } catch {
            commandStatus = "记录启动失败"
            appendCommandLog("❌ 无法创建 Native MLX 日志目录：\(error.localizedDescription)")
            return
        }

        stopTraceRecording()

        commandInput = "tail -f ~/.vericarry/logs/native_mlx_trace.log"
        commandStatus = "记录中"
        isRecording = true
        appendCommandLog("$ tail -f ~/.vericarry/logs/native_mlx_trace.log")

        let process = Process()
        let pipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        process.arguments = ["-f", Self.nativeMLXTraceLog]
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        process.environment = ProcessRunner.env()
        process.standardOutput = pipe
        process.standardError = pipe

        traceProcess = process
        tracePipe = pipe

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.appendCommandLog(text)
            }
        }

        process.terminationHandler = { [weak self] process in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.tracePipe?.fileHandleForReading.readabilityHandler = nil
                self.traceProcess = nil
                self.tracePipe = nil
                self.isRecording = false
                if process.terminationStatus == 0 {
                    self.commandStatus = "记录已停止"
                    self.settle("记录已停止")
                } else {
                    self.commandStatus = "记录已结束"
                    self.appendCommandLog("⚠️ Native MLX trace 进程结束，退出码：\(process.terminationStatus)")
                }
            }
        }

        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            traceProcess = nil
            tracePipe = nil
            isRecording = false
            commandStatus = "记录启动失败"
            appendCommandLog("❌ 无法启动 tail：\(error.localizedDescription)")
        }
    }

    public func stopTraceRecording() {
        guard let process = traceProcess else {
            isRecording = false
            if commandStatus == "记录中" {
                commandStatus = "记录已停止"
                settle("记录已停止")
            }
            return
        }

        tracePipe?.fileHandleForReading.readabilityHandler = nil

        if process.isRunning {
            process.terminate()
        }

        traceProcess = nil
        tracePipe = nil
        isRecording = false

        if commandStatus == "记录中" {
            commandStatus = "记录已停止"
            settle("记录已停止")
        }

        appendCommandLog("⏹ Native MLX trace 记录已停止。")
    }

    public func toggleTraceRecording() {
        if isRecording {
            stopTraceRecording()
        } else {
            startTraceRecording()
        }
    }



    /// Ensure a fresh authoritative ES/IS database exists and optionally
    /// register the operator's work root.
    ///
    /// An EXISTING database is never reset — the blank-database semantics apply
    /// to a new environment only. `workRoot`, when given, is registered in the
    /// `roots` table (category `work`, locator `path`) so Execution State and
    /// Information Space can index files under it without ever copying them in.
    public func bootstrapFreshDatabase(
        workRoot: String?, url: URL = ManagedPaths.databaseURL
    ) -> [String: Any] {
        let fm = FileManager.default
        let existedBefore = fm.fileExists(atPath: url.path)
        let identityBefore = existedBefore ? Self.fileIdentity(at: url) : nil
        do {
            // A reinstall must reuse the database that is already there. Opening
            // an existing file read-write only (no SQLITE_OPEN_CREATE) makes that
            // structural: there is no code path here that can mint a blank file
            // at a path that already holds one. A corrupt existing file fails
            // closed instead of being papered over by a fresh creation.
            let db = try ESISDatabase(url: url, createIfNeeded: !existedBefore)
            try db.runMigrations()
            // Migrations may grow the file; they must never substitute it. Device
            // plus inode is what separates "opened the database that was there"
            // from "created a different one at the same path".
            let replaced = identityBefore != nil && Self.fileIdentity(at: url) != identityBefore
            var report: [String: Any] = [
                "status": existedBefore ? "existing" : "created",
                "path": url.path,
                "schema_version": (try? db.schemaVersion()) ?? -1,
                "database_replaced": replaced,
            ]
            guard !replaced else {
                report["status"] = "failed"
                report["detail"] = "existing database was replaced during bootstrap"
                return report
            }
            if let workRoot, !workRoot.isEmpty {
                let standardized = (workRoot as NSString).standardizingPath
                let rootID = "work-" + stableRootID(forPath: standardized)
                try db.upsertRoot(
                    rootID: rootID, category: "work",
                    displayName: standardized, locatorType: "path", status: "registered")
                // Registration settles content into the IS carrier as a
                // locator + digest index: the physical files stay the single
                // copy of their own bytes.
                let settle = try db.settleWorkRootContents(
                    rootID: rootID, rootURL: URL(fileURLWithPath: standardized),
                    carryText: false)
                report["work_root"] = [
                    "root_id": rootID,
                    "path": standardized,
                    "registered": true,
                    "content_settle": [
                        "scanned": settle.scanned, "reused": settle.reused,
                        "settled": settle.settled, "skipped": settle.skippedBinaryOrLarge,
                        "removed": settle.removed,
                        "invalidated_settlements": settle.invalidatedSettlements,
                        "objects_created": settle.objectsCreated,
                        "deduplicated": settle.deduplicated,
                    ],
                ]
            }
            return report
        } catch {
            return ["status": "failed", "path": url.path, "detail": error.localizedDescription]
        }
    }

    /// Device + inode of a file, or nil when it cannot be read. Two reads that
    /// agree describe the same file; a migration that swaps the file out does not.
    private static func fileIdentity(at url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let device = attrs[.systemNumber] as? NSNumber,
              let inode = attrs[.systemFileNumber] as? NSNumber
        else { return nil }
        return "\(device)-\(inode)"
    }

    /// Ensure a version-locked engine manifest exists before building.
    ///
    /// The build path is fail-closed without a pinned `llama.cpp` ref; an
    /// operator-supplied manifest is never overwritten. When none exists, this
    /// writes the default lock file pinning llama.cpp to `0878f7c3…`, so the
    /// build self-bootstraps without upstream drift.
    public func ensureDefaultEngineManifest() -> [String: Any] {
        let url = ManagedPaths.manifests.appendingPathComponent(EngineRegistry.manifestName)
        if FileManager.default.fileExists(atPath: url.path) {
            return ["status": "present", "path": url.path]
        }
        let pinned = "0878f7c304cc13915c831ae17694534c94940176"
        var recipes = EngineRegistry.bundledDefaults
        if let idx = recipes.firstIndex(where: { $0.id == "llama.cpp" }) {
            recipes[idx] = EngineRecipe(
                id: "llama.cpp", displayName: "llama.cpp", kind: .sourceBuild,
                upstreamURL: "https://github.com/ggml-org/llama.cpp.git",
                pinnedRef: pinned,
                producedBinaryRelPath: "build/bin/llama-server")
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileManager.default.createDirectory(
                at: ManagedPaths.manifests, withIntermediateDirectories: true)
            try encoder.encode(recipes).write(to: url)
            return ["status": "created", "pinned_ref": pinned, "path": url.path]
        } catch {
            return ["status": "failed", "detail": error.localizedDescription]
        }
    }

    /// One-shot provisioning of the full generation environment: managed
    /// directory tree, llama.cpp toolchain (version-locked build, caches
    /// pruned to binaries), the `hf` CLI, and the authoritative ES/IS
    /// database with an optional work-root registration. Returns a JSON-ready
    /// report; a step that cannot run reports its own status instead of
    /// aborting the rest.
    public func bootstrapGenerationEnvironment(workRoot: String?) async -> [String: Any] {
        var report: [String: Any] = [
            "managed_root": ManagedPaths.managedRoot().path,
            "started_at": ISO8601DateFormatter().string(from: Date()),
        ]
        // 0) Version-locked engine manifest (operator manifest wins; the
        //    default pins llama.cpp to the validated commit).
        report["engine_manifest"] = ensureDefaultEngineManifest()
        // 1) hf CLI first: it is a small default component; ordering it
        //    behind a multi-minute llama.cpp build makes a fresh install look
        //    like hf was never provisioned.
        report["hf"] = await bootstrapHFTool()
        // 2) Directory tree + llama.cpp (reuses the shipped, version-locked
        //    recipe path incl. cache pruning).
        //
        // Under XCTest the step is opt-in. The P0/P1 and isolated suites drive
        // stubs and never load a llama child, yet every fresh isolation root
        // cloned llama.cpp and started a C++ compile while the suite ran
        // (measured 2026-12-13 06:09:59: 5,133 files checked out, build
        // competing with the tests on the same CPU). A gated real-engine test
        // sets VERICARRY_TEST_BUILD_LLAMA=1.
        let environment = ProcessInfo.processInfo.environment
        let underTest = environment["XCTestConfigurationFilePath"] != nil
        let testBuildsEngine = environment["VERICARRY_TEST_BUILD_LLAMA"] == "1"
        if underTest, !testBuildsEngine {
            appendCommandLog(
                "⏭ 测试宿主：跳过 llama.cpp 构建（需要时设 VERICARRY_TEST_BUILD_LLAMA=1）。")
            report["llama_cpp"] = [
                "status": "skipped_under_test",
                "llama_server": Self.llamaServerExecutable,
            ]
        } else {
            let previousEngine = selectedEngineID
            selectedEngineID = "llama.cpp"
            await setupEnvironment()
            selectedEngineID = previousEngine
            report["llama_cpp"] = [
                "status": commandStatus,
                "llama_server": Self.llamaServerExecutable,
            ]
        }
        // 3) Fresh ES/IS database + work root.
        report["database"] = bootstrapFreshDatabase(workRoot: workRoot)
        // 4) LOCALB operational status against the SAME managed root the
        //    identities now live in (file keychain). `operational` = the ES/IS
        //    serving path can bind TLS + auth; anything else names the recovery
        //    step (first-run ceremony via the management entry).
        //
        //    The probe reads the file keychain, and a fresh signature makes
        //    SecurityAgent demand approval first: a wait too long to sit on the
        //    main actor, and one nobody answers inside a test run, where it
        //    would park the launch until the runner gives up.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            report["localb"] = ["status": "skipped_under_test"]
        } else {
            report["localb"] = await Self.localbStatusReport()
        }
        report["finished_at"] = ISO8601DateFormatter().string(from: Date())
        return report
    }

    /// Off-main LOCALB status probe. Returns only Sendable report strings so
    /// nothing keychain-derived ever crosses actor boundaries.
    ///
    /// `@concurrent` is what makes "off-main" true: approachable concurrency
    /// runs a nonisolated async function on its caller's actor, which here is
    /// the main actor at launch.
    @concurrent private static func localbStatusReport() async -> [String: String] {
        let resolution: LOCALBHostRuntime.Resolution?
        do {
            resolution = try LOCALBHostRuntime.resolveOperational(
                hostDirectory: LOCALBHostRuntime.defaultHostDirectory())
        } catch {
            resolution = nil
        }
        switch resolution {
        case .operational:
            return ["status": "operational"]
        case .notInitialized:
            return [
                "status": "not_initialized",
                "recovery": "run first-run ceremony: VERICARRY_LOCALB_MGMT=prepare, then activate (real root: VERICARRY_LOCALB_ALLOW_REAL_ROOT=1)",
            ]
        case nil:
            return [
                "status": "unresolvable",
                "recovery": "identities may be locked to a previous build's signature in the login keychain; re-run the first-run ceremony against the managed root",
            ]
        }
    }

    /// Install an external binary from a URL: download to a temp cache,
    /// verify it is a Mach-O executable, move it into the managed bin
    /// (0755), then DELETE the download cache after the selection is moved into place.
    /// Named by the URL's last path component.
    @MainActor
    public func installExternalBinary(
        from url: URL,
        maximumBytes: Int64 = EnvManager.defaultExternalBinaryDownloadLimitBytes
    ) async -> [String: Any] {
        let name = url.lastPathComponent.isEmpty ? "tool" : url.lastPathComponent
        let cacheDir = ManagedPaths.staging
        let tmp = cacheDir.appendingPathComponent("dl-\(UUID().uuidString)-\(name)")
        let fm = FileManager.default
        binaryInstallProgress = 0
        binaryInstallMessage = "连接 \(url.host ?? url.absoluteString)…"
        defer { binaryInstallProgress = nil }
        do {
            guard maximumBytes > 0 else {
                throw BinaryDownloaderError.invalidMaximumBytes
            }
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let bytes = try await BinaryDownloader.download(
                from: url, to: tmp, maximumBytes: maximumBytes) { written, expected in
                Task { @MainActor in
                    self.reportBinaryDownload(written: written, expected: expected, name: name)
                }
            }
            try Task.checkCancellation()
            binaryInstallProgress = 1
            binaryInstallMessage = "校验 \(name) 的 Mach-O 头…"
            // executable check: Mach-O magic (MH_MAGIC_64 / FAT)
            let magic = try Data(contentsOf: tmp, options: [.mappedIfSafe]).prefix(4)
            let isMachO = magic == Data([0xCF, 0xFA, 0xED, 0xFE])
                || magic == Data([0xCA, 0xFE, 0xBA, 0xBE])
                || magic == Data([0xFE, 0xED, 0xFA, 0xCF])
            guard isMachO else {
                try? fm.removeItem(at: tmp)
                binaryInstallMessage = "\(name) 不是 Mach-O 可执行文件"
                return ["status": "not_executable", "detail": "\(name) is not a Mach-O binary"]
            }
            let target = ManagedPaths.bin.appendingPathComponent(name)
            try fm.createDirectory(at: ManagedPaths.bin, withIntermediateDirectories: true)
            try Task.checkCancellation()
            try BinaryDownloader.installAtomically(stagedAt: tmp, to: target)
            binaryInstallMessage = "已安装 \(target.path)（\(Self.byteText(bytes))）"
            return ["status": "installed", "path": target.path, "bytes": bytes]
        } catch {
            try? fm.removeItem(at: tmp)  // cache cleanup even on failure
            binaryInstallMessage = "安装失败：\(error.localizedDescription)"
            return ["status": "failed", "detail": error.localizedDescription]
        }
    }

    /// nil = idle; 0…1 while a URL install is in flight. The old alert gave no
    /// signal at all, so a multi-hundred-MB download looked like a no-op.
    @Published public var binaryInstallProgress: Double?
    @Published public var binaryInstallMessage = ""

    private func reportBinaryDownload(written: Int64, expected: Int64, name: String) {
        guard expected > 0 else {
            binaryInstallMessage = "下载 \(name)：\(Self.byteText(written))"
            return
        }
        let fraction = min(1, Double(written) / Double(expected))
        binaryInstallProgress = fraction
        binaryInstallMessage =
            "下载 \(name)：\(Self.byteText(written)) / \(Self.byteText(expected))（\(Int(fraction * 100))%）"
    }

    private static func byteText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Explicitly upgrade llama.cpp: rebuild once at the locked version regardless of
    /// the selected engine or existing bin/ build, then restore the original selection.
    ///
    /// Must use this path, not `setupEnvironment(force:)`: `setupEnvironment` dispatches
    /// on selectedEngineID first and returns "built-in, no external dependency" for
    /// Native MLX, so it never reaches the llama.cpp build path.
    public func upgradeLlamaCpp() async {
        let previous = selectedEngineID
        selectedEngineID = "llama.cpp"
        await setupEnvironment(force: true)
        selectedEngineID = previous
    }

    /// Update every installable binary in the managed bin (menu entry):
    /// llama.cpp rebuilds from the locked recipe (caches pruned to the
    /// binary), hf upgrades through brew when brew manages it. Returns a
    /// per-tool report.
    public func updateInstalledBinaries() async -> [String: Any] {
        var report: [String: Any] = [:]
        // llama.cpp: rebuild from the locked recipe via force. Do not delete the binary
        // first — a failed clone or compile would leave no usable llama-server.
        let llama = ManagedPaths.bin.appendingPathComponent("llama-server")
        if FileManager.default.fileExists(atPath: llama.path) {
            await upgradeLlamaCpp()
            report["llama.cpp"] = ["status": commandStatus]
        }
        // hf: brew upgrade when present.
        if let brew = findTool("brew"), findTool("hf") != nil {
            do {
                try await runCommand(brew, args: ["upgrade", "huggingface-cli"])
                report["hf"] = ["status": "upgraded"]
            } catch {
                report["hf"] = ["status": "upgrade_failed", "detail": error.localizedDescription]
            }
        }
        return report
    }

    /// Import an operator-supplied external binary into the managed bin:
    /// copied verbatim, mode 0755. A name collision with a DIFFERENT source
    /// file is refused; re-importing the same bytes is a no-op.
    @discardableResult
    public func addExternalBinary(at sourceURL: URL) -> [String: Any] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path),
            !sourceURL.hasDirectoryPath
        else {
            return ["status": "invalid", "detail": "not a file: \(sourceURL.path)"]
        }
        let target = ManagedPaths.bin.appendingPathComponent(sourceURL.lastPathComponent)
        do {
            try fm.createDirectory(at: ManagedPaths.bin, withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                let existing = fm.contents(atPath: target.path)?.count ?? -1
                let incoming = fm.contents(atPath: sourceURL.path)?.count ?? -2
                guard existing != incoming else {
                    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
                    return ["status": "already_present", "path": target.path]
                }
                return ["status": "name_conflict", "detail":
                            "bin/\(sourceURL.lastPathComponent) already exists with different content"]
            }
            try fm.copyItem(at: sourceURL, to: target)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            return ["status": "imported", "path": target.path]
        } catch {
            return ["status": "failed", "detail": error.localizedDescription]
        }
    }

    public struct WorkRootEntry: Identifiable, Equatable, Sendable {
        public let rootID: String
        public let path: String
        public var id: String { rootID }
    }

    /// Posted after a work root is registered or removed so the install
    /// wizard and Settings render the SAME list (one `roots` table).
    public static let workRootsDidChange = Notification.Name("VeriCarryWorkRootsDidChange")

    /// Registered external work roots, read from the authoritative database.
    public func listWorkRoots() -> [WorkRootEntry] {
        do {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            try db.runMigrations()
            return try db.listRoots(category: "work").compactMap { row in
                guard let path = row.displayName, row.locatorType == "path" else { return nil }
                return WorkRootEntry(rootID: row.rootID, path: path)
            }
        } catch {
            return []
        }
    }

    /// Unregister a work root; its indexed rows cascade, the directory on
    /// disk is never touched.
    @discardableResult
    public func removeWorkRoot(rootID: String) -> [String: Any] {
        do {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            try db.runMigrations()
            try db.removeRoot(rootID: rootID)
            NotificationCenter.default.post(name: Self.workRootsDidChange, object: nil)
            return ["status": "removed", "root_id": rootID]
        } catch {
            return ["status": "failed", "detail": error.localizedDescription]
        }
    }

    /// Register an external work root in the authoritative database
    /// (shared by the first-run wizard and the menu entry).
    @discardableResult
    public func registerWorkRoot(_ path: String) -> [String: Any] {
        let standardized = (path as NSString).standardizingPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDir),
            isDir.boolValue
        else {
            return ["status": "invalid", "detail": "not a directory: \(standardized)"]
        }
        do {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            try db.runMigrations()
            let rootID = "work-" + stableRootID(forPath: standardized)
            try db.upsertRoot(
                rootID: rootID, category: "work", displayName: standardized,
                locatorType: "path", status: "registered")
            // Registration settles by path + digest: index physically, never copy content.
            let settle = try db.settleWorkRootContents(
                rootID: rootID, rootURL: URL(fileURLWithPath: standardized),
                carryText: false)
            // Registration imports a manifest: each directory file gets one row keyed by
            // (directory, filename) titled by filename; binaries record empty content.
            let names = try db.importDirectoryNames(
                rootID: rootID, rootURL: URL(fileURLWithPath: standardized))
            NotificationCenter.default.post(name: Self.workRootsDidChange, object: nil)
            return [
                "status": "registered", "root_id": rootID, "path": standardized,
                "name_import": [
                    "files": names.files, "inserted": names.inserted,
                    "refreshed": names.refreshed, "missing": names.missing,
                ],
                "content_settle": [
                    "scanned": settle.scanned, "reused": settle.reused,
                    "settled": settle.settled, "skipped": settle.skippedBinaryOrLarge,
                    "changed": settle.changed, "removed": settle.removed,
                    "invalidated_settlements": settle.invalidatedSettlements,
                    "objects_created": settle.objectsCreated,
                    "deduplicated": settle.deduplicated,
                ],
            ]
        } catch {
            return ["status": "failed", "detail": error.localizedDescription]
        }
    }


    // MARK: - Hugging Face Command Parser
    public static func formatDownloadCommand(_ input: String) -> String {
        var raw = input.trimmingCharacters(in: .whitespacesAndNewlines)

        if raw.contains(" --") {
            if !raw.hasPrefix("hf download ") && !raw.hasPrefix("huggingface-cli download ") {
                return "hf download \(raw)"
            }
            return raw
        }

        if raw.hasPrefix("hf download ") {
            raw = String(raw.dropFirst("hf download ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if raw.hasPrefix("huggingface-cli download ") {
            raw = String(raw.dropFirst("huggingface-cli download ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var repoTypeFlag = ""

        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            if let url = URL(string: raw), let host = url.host, host.contains("huggingface.co") || host.contains("hf-mirror.com") {
                var pathParts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

                if pathParts.first == "datasets" {
                    repoTypeFlag = " --repo-type dataset"
                    pathParts.removeFirst()
                } else if pathParts.first == "spaces" {
                    repoTypeFlag = " --repo-type space"
                    pathParts.removeFirst()
                }

                if pathParts.count >= 2 {
                    let repoId = "\(pathParts[0])/\(pathParts[1])"

                    if pathParts.count >= 4 && (pathParts[2] == "tree" || pathParts[2] == "blob") {
                        let subpath = pathParts.dropFirst(4).joined(separator: "/")
                        return buildHfDownload(repoId: repoId, subpath: subpath, extraFlags: repoTypeFlag)
                    } else if pathParts.count > 2 {
                        let subpath = pathParts.dropFirst(2).joined(separator: "/")
                        return buildHfDownload(repoId: repoId, subpath: subpath, extraFlags: repoTypeFlag)
                    }

                    return "hf download \(repoId)\(repoTypeFlag)"
                }
            }
        }

        if raw.hasPrefix("hf://") {
            raw = String(raw.dropFirst(5))

            if raw.hasPrefix("datasets/") {
                repoTypeFlag = " --repo-type dataset"
                raw = String(raw.dropFirst("datasets/".count))
            } else if raw.hasPrefix("spaces/") {
                repoTypeFlag = " --repo-type space"
                raw = String(raw.dropFirst("spaces/".count))
            }
        }

        let components = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        if components.count >= 3 {
            let repoId = "\(components[0])/\(components[1])"
            let subpath = components.dropFirst(2).joined(separator: "/")
            return buildHfDownload(repoId: repoId, subpath: subpath, extraFlags: repoTypeFlag)
        } else if components.count == 2 {
            return "hf download \(components[0])/\(components[1])\(repoTypeFlag)"
        } else if !raw.isEmpty {
            return "hf download \(raw)\(repoTypeFlag)"
        }

        return "hf download \(raw)"
    }

    private static func buildHfDownload(repoId: String, subpath: String, extraFlags: String = "") -> String {
        let cleanSubpath = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))

        guard !cleanSubpath.isEmpty else {
            return "hf download \(repoId)\(extraFlags)"
        }

        if cleanSubpath.contains("*") || cleanSubpath.contains("?") {
            return "hf download \(repoId) --include \"\(cleanSubpath)\"\(extraFlags)"
        }

        let knownFileExtensions = ["safetensors", "bin", "gguf", "json", "txt", "md", "pt", "pth", "model", "yaml", "yml", "py", "jinja", "onnx", "msgpack", "h5", "tflite", "csv", "parquet"]

        let lastComponent = cleanSubpath.split(separator: "/").last.map(String.init) ?? cleanSubpath
        let ext = lastComponent.split(separator: ".").last.map(String.init)?.lowercased() ?? ""
        let isFile = lastComponent.contains(".") && knownFileExtensions.contains(ext)

        if isFile {
            return "hf download \(repoId) --include \"\(cleanSubpath)\"\(extraFlags)"
        } else {
            return "hf download \(repoId) --include \"\(cleanSubpath)/*\"\(extraFlags)"
        }
    }

    // MARK: - Hugging Face Download
    public func downloadModel(command: String) async {
        guard !isDownloading else { return }

        let cmd = Self.formatDownloadCommand(command)

        isDownloading = true
        downloadProgress = 0
        downloadLog = "🚀 开始执行模型下载 (HF_ENDPOINT=\(ProcessRunner.hfEndpoint()))...\n$ \(cmd)\n"
        commandInput = cmd
        commandStatus = "下载中"
        appendCommandLog("$ \(cmd)")

        var fullOutput = ""

        do {
            try await runCommandWithEnv(command: cmd, workDir: URL(fileURLWithPath: NSHomeDirectory())) { [weak self] output in
                guard let self else { return }
                fullOutput += output + "\n"
                self.downloadLog += output + "\n"
                self.appendCommandLog(output)
            }

            if fullOutput.contains("Fetching 0 files") {
                let warning = "\n⚠️ 未匹配到任何文件 (Fetching 0 files)！\n💡 提示：该仓库没有该子目录/文件。请检查仓库路径。\n"
                downloadLog += warning
                commandLog += warning
            } else {
                downloadLog += "\n🎉 下载/执行成功！\n"
                appendCommandLog("🎉 下载/执行成功！")
            }

            downloadProgress = 1.0
            commandStatus = "下载完成"
            commandInput = Self.defaultCommandInput
            settle("下载完成")
        } catch {
            let message = "\n❌ 执行失败：\(error.localizedDescription)\n"
            downloadLog += message
            appendCommandLog(message)
            commandStatus = "下载失败"
        }

        isDownloading = false
    }

}
