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
    private var llamaServerProbeResult: Bool?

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
    private func settle(_ finished: String, after seconds: UInt64 = 8) {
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

    // MARK: - llama.cpp Environment Setup
    /// - Parameter force: Force a rebuild (settings Upgrade, menu Update Binary).
    ///   Default false: an installed `bin/llama-server` satisfies the dependency,
    ///   so first-run setup and offline reruns skip a pointless upstream clone.
    public func setupEnvironment(force: Bool = false) async {
        // Dispatch by the selected engine's KIND. Native MLX needs no external
        // binary; external servers (ollama / LM Studio / slang) are ADOPTED, not
        // built here. Only source-build recipes fall through to the compile path.
        let engine = selectedEngineID
        if let recipe = availableEngines.first(where: { $0.id == engine }), recipe.kind != .sourceBuild {
            switch recipe.kind {
            case .nativeRuntime:
                commandStatus = "就绪"
                statusMessage = "Native MLX 内置，无需外部依赖"
                appendCommandLog("✅ Native MLX 内置运行时，无需构建外部引擎。")
            default:
                let stage = engineStage(for: engine)
                commandStatus = stage == .absent ? "未检测到外部服务端" : "已采用外部服务端"
                statusMessage = commandStatus
                appendCommandLog("ℹ️ \(recipe.displayName) 为外部服务端（stage=\(stage)）：请确认已安装，VeriCarry 只采用不构建。")
            }
            checkStatus()
            return
        }

        commandInput = "llama.cpp build"
        commandStatus = "构建中"
        appendCommandLog("🚀 开始准备 VeriCarry 外部依赖：llama.cpp")

        let fm = FileManager.default

        // Installed-binary short circuit: a usable `bin/llama-server` satisfies
        // the dependency WITHOUT rebuilding. Cache pruning removes sources/build
        // after a successful build, so without this check every re-run (or any
        // offline re-run) would force a fresh clone of upstream.
        let installedLlama = "\(Self.binDir)/llama-server"
        if force {
            // Explicit upgrade: an existing build must not short-circuit the rebuild,
            // or the Upgrade button does nothing.
            if fm.fileExists(atPath: installedLlama) {
                appendCommandLog("🔄 升级模式：忽略已安装的 llama-server，按锁定版本重建。")
            }
        } else if fm.fileExists(atPath: installedLlama), fm.isExecutableFile(atPath: installedLlama) {
            if Self.llamaServerRuns(installedLlama) {
                appendCommandLog("✅ 检测到已安装且可启动的 llama-server（\(installedLlama)），跳过构建。")
                commandStatus = "构建完成"
                commandInput = Self.defaultCommandInput
                checkStatus()
                settle("构建完成")
                return
            }
            appendCommandLog("⚠️ 已安装的 llama-server 存在但起不来（依赖库缺失？），改为按锁定版本重建。")
        }

        do {
            try fm.createDirectory(atPath: Self.vericarryDir, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: Self.binDir, withIntermediateDirectories: true)
            // No `.vericarry/models`: models are never copied into the managed root.
            try fm.createDirectory(atPath: Self.logsDir, withIntermediateDirectories: true)

            guard let git = findTool("git") else {
                throw NSError(domain: "EnvManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到 git，请先安装 Xcode Command Line Tools。"])
            }

            guard let cmake = findTool("cmake") else {
                throw NSError(domain: "EnvManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到 cmake，请安装 cmake。"])
            }

            // Locked version only: NO floating `git pull`. The pinned ref must come
            // from the engine manifest / operator setting; an unlocked recipe is
            // refused fail-closed instead of silently tracking upstream HEAD.
            guard let llamaRecipe = EngineRegistry.recipe(
                    id: "llama.cpp",
                    manifestURL: ManagedPaths.manifests.appendingPathComponent(EngineRegistry.manifestName)),
                  llamaRecipe.isVersionLocked, let pinned = llamaRecipe.pinnedRef else {
                throw NSError(domain: "EnvManager", code: 409, userInfo: [NSLocalizedDescriptionKey:
                    "llama.cpp 未锁定版本：请在引擎清单 '\(EngineRegistry.manifestName)' 指定 pinnedRef 后再构建（禁止随上游漂移）。"])
            }
            let source = ManagedPaths.sources.appendingPathComponent("llama.cpp").path
            let build = ManagedPaths.build.appendingPathComponent("llama.cpp").path

            // Network retry: GitHub fails intermittently (HTTP/2 framing, 443 timeouts);
            // checkout and update each get 4 attempts with a 5s interval.
            func networkStep(_ label: String, _ body: () async throws -> Void) async throws {
                var lastError: Error?
                for attempt in 1 ... 4 {
                    do {
                        try await body()
                        return
                    } catch {
                        lastError = error
                        appendCommandLog("⚠️ \(label) 第 \(attempt) 次失败：\(error.localizedDescription)")
                        if attempt < 4 {
                            try? await Task.sleep(nanoseconds: 5_000_000_000)
                        }
                    }
                }
                throw NSError(domain: "EnvManager", code: 502, userInfo: [
                    NSLocalizedDescriptionKey:
                        "网络无法访问 github.com（已重试 4 次）：\(lastError?.localizedDescription ?? "")。请检查网络后重试。",
                ])
            }

            if !fm.fileExists(atPath: "\(source)/.git") {
                appendCommandLog("📥 锁定检出 llama.cpp @ \(pinned) …")
                try await networkStep("锁定检出") {
                    for args in llamaRecipe.lockedCheckoutCommands(git: git, targetDir: source) {
                        try await runCommand(args[0], args: Array(args.dropFirst()))
                    }
                }
            } else {
                appendCommandLog("🔒 校验 llama.cpp 检出到锁定版本 \(pinned) …")
                try await networkStep("校验更新") {
                    try await runCommand(git, args: ["-C", source, "fetch", "--depth", "1", "origin", pinned])
                    try await runCommand(git, args: ["-C", source, "checkout", "--detach", pinned])
                }
            }

            if fm.fileExists(atPath: "\(build)/CMakeCache.txt") {
                appendCommandLog("⚡ 检测到已有构建缓存，执行增量构建…")
            }

            // The embedded Web UI is a network build input that the pin does not
            // cover: its version is a moving bucket alias (`b1`), so a pinned
            // commit can stop building months later when the alias moves to a
            // layout the pinned script cannot validate. VeriCarry only speaks to
            // llama-server's HTTP API, so the UI is not built at all. Any assets
            // an earlier run left in the build tree are removed first — a stale
            // `dist/index.html` fails validation even with fetching disabled.
            // A dist built by hand in the source tree is untouched: this only
            // clears the build directory's cache.
            for stale in ["dist", ".ui-stamp"] {
                let path = "\(build)/tools/ui/\(stale)"
                if fm.fileExists(atPath: path) {
                    try? fm.removeItem(atPath: path)
                }
            }

            appendCommandLog("🛠️ 配置 Metal 构建...")
            try await runCommand(cmake, args: [
                "-B", build, "-S", source,
                "-DCMAKE_BUILD_TYPE=Release", "-DGGML_METAL=ON",
                "-DLLAMA_USE_PREBUILT_UI=OFF",
            ])

            appendCommandLog("🔨 编译 llama-server...")
            try await runCommand(cmake, args: ["--build", build, "--config", "Release", "--target", "llama-server", "-j"])

            let builtBinaries = ["\(build)/bin/llama-server", "\(build)/bin/Release/llama-server", "\(build)/llama-server"]
            let targetBin = "\(Self.binDir)/llama-server"
            var installed = false

            for binPath in builtBinaries {
                if fm.fileExists(atPath: binPath) {
                    try? fm.removeItem(atPath: targetBin)
                    try fm.copyItem(atPath: binPath, toPath: targetBin)
                    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetBin)

                    // The produced `llama-server` is a thin shell: its work lives in
                    // `@rpath/libllama-server-impl.dylib` and friends, which sit next
                    // to it in `build/bin`. Copying only the shell and then pruning
                    // `build/` (cachePathsToRemoveAfterBuild) leaves the installed
                    // binary dying in dyld. So the libraries come along, and
                    // `@executable_path` is added so they resolve from `bin/`
                    // instead of from a directory that no longer exists.
                    let libraries = Self.installSharedLibraries(from: binPath, into: Self.binDir)
                    if !libraries.isEmpty {
                        let rpathAdded = Self.addExecutablePathRPath(toBinaryAt: targetBin)
                        appendCommandLog("📦 随二进制安装 \(libraries.count) 个动态库到 bin/"
                                         + (rpathAdded ? "，并加入 @executable_path 搜索路径。"
                                                       : "（@executable_path 已存在，未重复添加）。"))
                    }

                    let home = NSHomeDirectory()
                    let localBin = "\(home)/.local/bin"
                    try? fm.createDirectory(atPath: localBin, withIntermediateDirectories: true)

                    let llamaServerLink = "\(localBin)/llama-server"
                    try? fm.removeItem(atPath: llamaServerLink)
                    try? fm.createSymbolicLink(atPath: llamaServerLink, withDestinationPath: targetBin)

                    let llamaWrapper = "\(localBin)/llama"
                    try? fm.removeItem(atPath: llamaWrapper)

                    let script = """
                    #!/bin/zsh
                    if [[ $# -eq 0 ]]; then
                        exec llama-server
                    else
                        if [[ $1 == serve ]]; then
                            shift
                            exec llama-server "$@"
                        else
                            exec llama-server "$@"
                        fi
                    fi
                    """

                    try? script.write(toFile: llamaWrapper, atomically: true, encoding: .utf8)
                    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: llamaWrapper)

                    appendCommandLog("📌 已将 llama-server 安装到全局路径: \(targetBin)")
                    installed = true
                    break
                }
            }

            guard installed else {
                throw NSError(domain: "EnvManager", code: 501, userInfo: [NSLocalizedDescriptionKey: "llama-server 构建完成，但未找到构建产物。"])
            }

            // Verify BEFORE pruning: the whole point of the check is that the
            // install (binary + libraries) is self-sufficient on its own. Failing
            // here keeps `build/` on disk, so a retry does not need a fresh clone.
            // One probe answers both questions: does the install start, and what
            // does it say it is. `llamaServerRuns` must return that output rather
            // than discard it into `nullDevice`, because the engine identity
            // ledger needs it, and the install path must not spawn `--version`
            // twice.
            let probe = Self.probeLlamaServerVersion(targetBin)
            guard probe.ran else {
                throw NSError(domain: "EnvManager", code: 502, userInfo: [NSLocalizedDescriptionKey:
                    "llama-server 安装后无法启动（依赖库没有随二进制落地）。已保留构建缓存，未清理，可直接重试。"])
            }
            appendCommandLog("✅ 安装校验：bin/llama-server --version 可执行。")
            // Engine identity ledger install row: only here are the pin (`pinned`) and the
            // newly landed binary + dylib set available, so the commit → build → digest
            // chain joins in this row. `resolver` stays empty: install bypasses the
            // four-level fallback; an out-of-enum value would void that field's meaning.
            EngineIdentityLedger.record(
                reason: EngineIdentityLedger.Reason.installVerify,
                executablePath: targetBin,
                pinnedRef: pinned,
                selfReport: .probed(probe.text))
            llamaServerProbeResult = nil

            // Post-build cleanup keeps the binary and nothing else: the installed
            // binary already lives in binDir, so drop exactly the cache set the
            // recipe declares (single source of truth — a recipe that names other
            // cache dirs is honored) and never a path the recipe did not list.
            // bin/ is not in that set, so the retained binary can never be pruned.
            appendCommandLog("🧹 构建完成，清理缓存仅保留二进制…")
            for rel in llamaRecipe.cachePathsToRemoveAfterBuild {
                precondition(!rel.hasPrefix("/") && !rel.contains(".."),
                             "recipe cache path must be relative and contained")
                let url = ManagedPaths.managedRoot().appendingPathComponent(rel, isDirectory: true)
                if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
            }
            appendCommandLog("✅ 已清理引擎缓存：\(llamaRecipe.cachePathsToRemoveAfterBuild.joined(separator: ", "))（仅保留二进制）")

            // Hugging Face CLI: NEVER pipe a remote script to a shell (curl | bash).
            // VeriCarry only adopts an already-installed `hf`; if absent, HF model
            // downloads stay unavailable until the user installs the official CLI.
            if findTool("hf") != nil {
                appendCommandLog("⚡ 已检测到官方 hf 工具，模型下载可用。")
            } else {
                appendCommandLog("ℹ️ 未检测到 hf CLI：出于安全（禁止 curl | bash）不自动安装。如需从 Hugging Face 下载模型，请自行安装官方 CLI。")
            }


            guard Self.findSystemLlamaServer() != nil else {
                throw NSError(domain: "EnvManager", code: 500, userInfo: [NSLocalizedDescriptionKey: "llama-server 编译完成但未找到可执行文件。"])
            }

            appendCommandLog("🎉 llama-server 就绪。Native MLX 无需安装外部运行时。")
            commandStatus = "构建完成"
            commandInput = Self.defaultCommandInput
            checkStatus()
            settle("构建完成")
        } catch {
            appendCommandLog("❌ 构建中断：\(error.localizedDescription)")
            commandStatus = "构建失败"
            statusMessage = "构建失败"
        }
    }


    // MARK: - Generation environment bootstrap (env-bootstrap entry)

    /// Provision the `hf` CLI into the managed bin. hf is a DEFAULT part of the
    /// generation environment (the model-download tool), not an opt-in engine.
    ///
    /// Self-bootstrapping, like llama.cpp: a pinned `uv` is downloaded into
    /// `~/.vericarry/bin`, uv fetches its own Python, and `huggingface_hub`
    /// is installed under `~/.vericarry/bin/.hf-tools`. Nothing here needs
    /// Homebrew or a system Python, and nothing is piped to a shell.
    ///
    /// Order: a real managed `hf` ends the step; otherwise the self-bootstrap
    /// runs; only if that fails do we adopt an existing CLI or fall back to a
    /// package manager that happens to be installed.
    public func bootstrapHFTool() async -> [String: Any] {
        let fm = FileManager.default
        let binTarget = Self.binDir + "/hf"
        if Self.isManagedHFTool(binTarget) {
            return ["status": "already_present", "path": binTarget]
        }
        if let selfBootstrapped = await installHFToolWithUv() {
            return selfBootstrapped
        }
        if let existing = Self.findHFTool(), existing != binTarget {
            if Self.linkHFTool(existing, at: binTarget) {
                return ["status": "already_present", "path": binTarget, "target": existing]
            }
            return ["status": "already_present", "path": existing]
        }
        if let brew = findTool("brew") {
            do {
                appendCommandLog("📦 通过 Homebrew 安装官方 huggingface-cli …")
                try await runCommand(brew, args: ["install", "huggingface-cli"])
                // Locate the installed binary via brew's own prefix resolution.
                let prefix = try await Self.captureCommand(brew, args: ["--prefix", "huggingface-cli"])
                // Newer releases ship `hf`; older ones only `huggingface-cli`.
                let candidates = ["/bin/hf", "/bin/huggingface-cli"].map {
                    (prefix as NSString).appendingPathComponent($0)
                }
                guard let candidate = candidates.first(where: { fm.isExecutableFile(atPath: $0) }),
                    Self.linkHFTool(candidate, at: binTarget)
                else {
                    return ["status": "install_bin_missing", "detail": "brew 安装完成但未找到 hf（\(prefix)/bin）"]
                }
                return ["status": "installed", "path": binTarget, "target": candidate]
            } catch {
                return ["status": "install_failed", "detail": error.localizedDescription]
            }
        }
        // No Homebrew: a managed virtualenv is still a package-manager install
        // (PyPI), so "hf installed by default" holds without enabling curl|bash.
        if let python = findTool("python3") {
            let venv = Self.binDir + "/.hf-venv"
            do {
                appendCommandLog("🐍 未找到 Homebrew，改用受管虚拟环境安装 huggingface_hub[cli] …")
                try fm.createDirectory(atPath: Self.binDir, withIntermediateDirectories: true)
                if !fm.fileExists(atPath: venv) {
                    try await runCommand(python, args: ["-m", "venv", venv])
                }
                try await runCommand(venv + "/bin/python3", args: [
                    "-m", "pip", "install", "--upgrade", "--quiet", "huggingface_hub[cli]",
                ])
                let candidates = [venv + "/bin/hf", venv + "/bin/huggingface-cli"]
                guard let candidate = candidates.first(where: { fm.isExecutableFile(atPath: $0) }),
                    Self.linkHFTool(candidate, at: binTarget)
                else {
                    return ["status": "install_bin_missing", "detail": "pip 安装完成但未找到 hf（\(venv)/bin）"]
                }
                return ["status": "installed", "path": binTarget, "target": candidate]
            } catch {
                return ["status": "install_failed", "detail": error.localizedDescription]
            }
        }
        return [
            "status": "manual_required",
            "detail": "未找到 hf，且 Homebrew 与 python3 均不可用：请安装其一的官方包管理器后重跑（禁止 curl | bash）",
        ]
    }

    // MARK: - hf self-bootstrap (uv)

    /// Pinned `uv` release. The archive is checksum-pinned per architecture, so a
    /// redirected or swapped download fails the install instead of running.
    private static let uvVersion = "0.13.13"
    private static let uvSHA256: [String: String] = [
        "aarch64": "9e859ab62a9ad9a37ad8f33bb6982fd1529f1d6cd166355b77eb30fec703a5e5",
        "x86_64": "3d03adbdd9f943190a6cc21042396d084f5389a2f2fdeea947616ed8f39d90f5",
    ]

    /// Install hf entirely under the managed root. Returns nil on any failure so
    /// the caller can fall back to adopting an existing CLI.
    private func installHFToolWithUv() async -> [String: Any]? {
        let fm = FileManager.default
        let uvPath = Self.binDir + "/uv"
        do {
            if !fm.isExecutableFile(atPath: uvPath) {
                try await Self.installPinnedUV(at: uvPath) { [weak self] line in
                    self?.appendCommandLog(line)
                }
            }
            // uv keeps its tool, interpreter and cache under the managed root, so
            // uninstalling VeriCarry takes hf with it and no global state changes.
            var environment = ProcessRunner.env()
            environment["UV_TOOL_DIR"] = Self.binDir + "/.hf-tools"
            // Executables land in `bin/` itself, not `~/.local/bin`.
            environment["UV_TOOL_BIN_DIR"] = Self.binDir
            environment["UV_PYTHON_INSTALL_DIR"] = Self.binDir + "/.hf-python"
            environment["UV_CACHE_DIR"] = Self.binDir + "/.hf-cache"
            environment["UV_NO_MODIFY_PATH"] = "1"

            appendCommandLog("📦 自举安装 huggingface-cli（uv，无需 Homebrew）…")
            try await runProcess(
                executable: URL(fileURLWithPath: uvPath),
                arguments: [
                    // only-managed: never adopt a Homebrew/system interpreter, or the
                    // "no external dependency" claim would be false on a dev machine.
                    "tool", "install", "--force", "--python", "3.12",
                    "--python-preference", "only-managed", "huggingface_hub",
                ],
                environment: environment
            ) { [weak self] line in
                self?.appendCommandLog(line)
            }

            // Newer releases ship `hf`, older ones only `huggingface-cli`.
            let installed = ["/hf", "/huggingface-cli"].map {
                (Self.binDir as NSString).appendingPathComponent($0)
            }
            guard let candidate = installed.first(where: { fm.isExecutableFile(atPath: $0) })
            else {
                appendCommandLog("⚠️ uv 安装完成但 \(Self.binDir) 下没有 hf")
                return nil
            }
            if candidate != Self.binDir + "/hf" {
                guard Self.linkHFTool(candidate, at: Self.binDir + "/hf") else { return nil }
            }
            // The wheel cache is only needed while installing; llama.cpp builds are
            // pruned the same way, leaving the runnable pieces and nothing else.
            try? fm.removeItem(atPath: Self.binDir + "/.hf-cache")
            appendCommandLog("✅ hf 已自举到 ~/.vericarry/bin（\(candidate)）")
            return ["status": "installed", "path": Self.binDir + "/hf", "target": candidate,
                    "via": "uv"]
        } catch {
            appendCommandLog("⚠️ hf 自举失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// Download and unpack the pinned `uv` binary into the managed bin.
    private static func installPinnedUV(
        at destination: String,
        log: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        let fm = FileManager.default
        let architecture = uvSHA256
        let arch = try currentArchitecture()
        guard let expected = architecture[arch] else {
            throw NSError(
                domain: "EnvManager", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "不支持的架构：\(arch)"])
        }
        let urlString =
            "https://github.com/astral-sh/uv/releases/download/\(uvVersion)/"
            + "uv-\(arch)-apple-darwin.tar.gz"
        guard let url = URL(string: urlString) else {
            throw NSError(
                domain: "EnvManager", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "无效的下载地址：\(urlString)"])
        }
        let staging = URL(fileURLWithPath: destination).deletingLastPathComponent()
            .appendingPathComponent(".uv-\(UUID().uuidString).tar.gz")
        try fm.createDirectory(
            atPath: binDir, withIntermediateDirectories: true)
        log("📦 下载 uv \(uvVersion)（\(arch)）…")
        _ = try await BinaryDownloader.download(
            from: url, to: staging,
            maximumBytes: defaultExternalBinaryDownloadLimitBytes,
            progress: { _, _ in })

        let digest = try sha256(of: staging)
        guard digest == expected else {
            try? fm.removeItem(at: staging)
            throw NSError(
                domain: "EnvManager", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "uv 校验失败：\(digest) ≠ \(expected)"])
        }

        // tar is an OS tool, not a package manager; extracting it cannot execute
        // anything, and the checksum above already pinned the bytes.
        let extractDir = URL(fileURLWithPath: binDir)
            .appendingPathComponent(".uv-extract-\(UUID().uuidString)")
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: extractDir) }
        _ = try await captureCommand(
            "/usr/bin/tar", args: ["-xzf", staging.path, "-C", extractDir.path])
        let unpacked = extractDir.appendingPathComponent("uv-\(arch)-apple-darwin/uv")
        guard fm.isExecutableFile(atPath: unpacked.path) else {
            throw NSError(
                domain: "EnvManager", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "uv 解包后未找到可执行文件"])
        }
        try? fm.removeItem(atPath: destination)
        try fm.moveItem(at: unpacked, to: URL(fileURLWithPath: destination))
        try fm.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: destination)
        try? fm.removeItem(at: staging)
        log("✅ uv \(uvVersion) 已就位")
    }

    /// `uname` reports `arm64`; the release assets are named `aarch64`.
    private static func currentArchitecture() throws -> String {
        var systemInfo = utsname()
        guard uname(&systemInfo) == 0 else {
            throw NSError(
                domain: "EnvManager", code: 500,
                userInfo: [NSLocalizedDescriptionKey: "无法读取本机架构"])
        }
        let machine = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
        switch machine {
        case "arm64", "aarch64": return "aarch64"
        default: return machine
        }
    }

    private static func sha256(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A real file (or a link into the managed tool dir) in `bin/`. A symlink to
    /// a package-manager install is NOT the end state: that is what this
    /// self-bootstrap replaces.
    private static func isManagedHFTool(_ path: String) -> Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: path) else { return false }
        guard let destination = try? fm.destinationOfSymbolicLink(atPath: path) else {
            return true
        }
        return destination.contains(".hf-tools/") || destination.contains(".hf-python/")
    }

    /// Newer `huggingface_hub` releases ship `hf`, older ones only
    /// `huggingface-cli`; both are the same CLI for our purposes.
    private static func findHFTool() -> String? {
        findTool("hf") ?? findTool("huggingface-cli")
    }

    /// Point `~/.vericarry/bin/hf` at the resolved CLI without copying it.
    private static func linkHFTool(_ source: String, at target: String) -> Bool {
        let fm = FileManager.default
        let dir = (target as NSString).deletingLastPathComponent
        guard (try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)) != nil
        else { return false }
        try? fm.removeItem(atPath: target)
        do {
            try fm.createSymbolicLink(atPath: target, withDestinationPath: source)
            return true
        } catch {
            return false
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

    /// Run a command and return its trimmed stdout (used by hf provisioning).
    static func captureCommand(
        _ cmd: String, args: [String], environment: [String: String]? = nil
    ) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: cmd)
            process.arguments = args
            process.environment = environment ?? ProcessRunner.env()
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            process.terminationHandler = { process in
                if process.terminationStatus == 0 {
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    continuation.resume(returning: String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
                } else {
                    continuation.resume(throwing: NSError(
                        domain: "EnvManager", code: Int(process.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: "\(cmd) exited \(process.terminationStatus)"]))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    // MARK: - Process Runner

    /// One streaming process machine. The two entry points differ only in what
    /// runs and where the output goes, so the pipe drain, the residual read and
    /// the exit-status rule live here once.
    private func runProcess(
        executable: URL,
        arguments: [String],
        workDir: URL? = nil,
        environment: [String: String]? = nil,
        onOutput: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.currentDirectoryURL = workDir
            process.environment = environment ?? ProcessRunner.env()

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }

                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { return }

                Task { @MainActor in
                    onOutput(clean)
                }
            }

            process.terminationHandler = { process in
                let handle = pipe.fileHandleForReading
                handle.readabilityHandler = nil
                // Between setting nil and process exit, the pipe may still hold the last
                // output chunk; resuming directly would drop the final summary line. Drain
                // first, then resume the continuation (Task enqueues before resume).
                let residual = handle.availableData
                if !residual.isEmpty, let text = String(data: residual, encoding: .utf8) {
                    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        Task { @MainActor in onOutput(clean) }
                    }
                }
                if process.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: NSError(domain: "EnvManager", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "命令失败，退出码 \(process.terminationStatus)"]))
                }
            }

            do {
                try process.run()
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(throwing: error)
            }
        }
    }

    /// Run one executable directly, appending its output to the install log.
    private func runCommand(_ cmd: String, args: [String]) async throws {
        try await runProcess(executable: URL(fileURLWithPath: cmd), arguments: args) { [weak self] clean in
            guard let self else { return }
            self.appendCommandLog(clean)
        }
    }

    // MARK: - Tool Detection

    // MARK: - Install verification

    /// Run `<path> --version` once and report BOTH facts: whether it ran, and what
    /// it printed verbatim. `--version` is the cheapest question that still loads
    /// every dependency, so a missing `@rpath` library is caught here instead of at
    /// the first inference request.
    ///
    /// `ran` keeps the exact contract `llamaServerRuns` has: executable, exit 0,
    /// inside the timeout, and is deliberately independent of whether anything
    /// was printed, so no health verdict changes.
    static func probeLlamaServerVersion(_ path: String, timeout: TimeInterval = 10)
        -> (ran: Bool, text: String?)
    {
        guard FileManager.default.isExecutableFile(atPath: path) else { return (false, nil) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let finished = DispatchSemaphore(value: 0)
        // Handler before run(): a process that exits instantly can otherwise signal
        // before the handler exists, and the wait would burn the whole timeout.
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return (false, nil)
        }
        // Waited BEFORE draining: draining first would block this thread until EOF,
        // so a binary that hangs instead of answering would hang `hasLlamaServer`
        // and the timeout would never get to run. `--version` output is far under
        // the pipe buffer, so the child cannot block on a full pipe.
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return (false, nil)
        }
        guard process.terminationStatus == 0 else { return (false, nil) }
        // The child has exited, so every writer end is closed and this returns at once.
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (true, text.isEmpty ? nil : text)
    }

    /// Does this binary actually start? Same contract as before it delegated to
    /// `probeLlamaServerVersion`; the other two call sites only ever wanted the Bool.
    static func llamaServerRuns(_ path: String, timeout: TimeInterval = 10) -> Bool {
        probeLlamaServerVersion(path, timeout: timeout).ran
    }

    /// Copy the shared libraries that sit beside a produced binary into the
    /// destination directory. `build/bin` holds `libX.dylib -> libX.0.dylib`
    /// symlinks, and `copyItem` preserves the link itself, which is what keeps the
    /// rewritten install names resolvable.
    @discardableResult
    static func installSharedLibraries(from binaryPath: String, into destination: String) -> [String] {
        let fm = FileManager.default
        let sourceDir = (binaryPath as NSString).deletingLastPathComponent
        guard let entries = try? fm.contentsOfDirectory(atPath: sourceDir) else { return [] }
        var copied: [String] = []
        for name in entries.sorted() where name.hasSuffix(".dylib") {
            let source = "\(sourceDir)/\(name)"
            let target = "\(destination)/\(name)"
            if fm.fileExists(atPath: target) { try? fm.removeItem(atPath: target) }
            if (try? fm.copyItem(atPath: source, toPath: target)) != nil { copied.append(name) }
        }
        return copied
    }

    /// Make `@rpath/...` dependencies resolve next to the executable. Idempotent:
    /// `install_name_tool` refuses a duplicate rpath, and that refusal is success
    /// for our purposes, so both outcomes report `true`.
    @discardableResult
    static func addExecutablePathRPath(toBinaryAt path: String) -> Bool {
        let tool = "/usr/bin/install_name_tool"
        guard FileManager.default.isExecutableFile(atPath: tool) else { return false }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: tool)
        probe.arguments = ["-add_rpath", "@executable_path", path]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        do {
            try probe.run()
        } catch {
            return false
        }
        probe.waitUntilExit()
        return true
    }

    // MARK: - llama-server Detection
    nonisolated public static func findSystemLlamaServer() -> String? {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let source = "\(vericarryDir)/llama.cpp"

        let candidates = [
            "\(binDir)/llama-server",
            "\(source)/build/bin/llama-server",
            "\(source)/build/bin/Release/llama-server",
            "\(source)/build/llama-server",
            "\(home)/llama.cpp/build/bin/llama-server",
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server",
            "\(home)/.local/bin/llama-server"
        ]

        if let configured = AppConfig.llamaServerBin?.path, fm.isExecutableFile(atPath: configured) {
            return configured
        }

        return candidates.first { fm.isExecutableFile(atPath: $0) }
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

    // MARK: - Command Runner With Environment

    /// Run a shell command in `workDir`, streaming its output to the caller.
    private func runCommandWithEnv(
        command: String, workDir: URL,
        onOutput: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        try await runProcess(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-c", command],
            workDir: workDir,
            onOutput: onOutput)
    }
}
