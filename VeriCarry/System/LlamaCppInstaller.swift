import Dispatch
import Foundation
import VeriCarryRuntimeContract

/// llama.cpp build and install for EnvManager: upstream-latest checkout, Metal
/// build, binary and shared-library install, install verification, and
/// llama-server detection. UI state (status, log, console) stays on EnvManager.
extension EnvManager {
    // MARK: - llama.cpp Environment Setup

    /// - Parameter force: Force a rebuild (settings Upgrade, menu Update Binary).
    ///   Default false: an installed `bin/llama-server` satisfies the dependency,
    ///   so first-run setup and offline reruns skip a pointless upstream clone.
    public func setupEnvironment(force: Bool = false, exactRevision: String? = nil) async {
        // Dispatch by the selected engine's KIND. Native MLX needs no external
        // binary; external servers (ollama / LM Studio / slang) are ADOPTED, not
        // built here. Only source-build recipes fall through to the compile path.
        if finishNonSourceBuildEngineIfNeeded() { return }

        commandInput = "llama.cpp build"
        commandStatus = "构建中"
        appendCommandLog("🚀 开始准备 VeriCarry 外部依赖：llama.cpp")

        let fm = FileManager.default
        // Installed-binary short circuit: a usable `bin/llama-server` satisfies
        // the dependency WITHOUT rebuilding. Cache pruning removes sources/build
        // after a successful build, so without this check every re-run (or any
        // offline re-run) would force a fresh clone of upstream.
        let installedLlama = "\(Self.binDir)/llama-server"
        // An exact-revision rebuild is explicit: it never short-circuits on an
        // installed binary (the whole point is to rebuild the recorded commit).
        if exactRevision == nil,
           installedLlamaServerSatisfiesDependency(installedLlama, force: force, fm: fm) {
            return
        }

        do {
            let revision = exactRevision?.trimmingCharacters(in: .whitespaces)
            if let revision, !EngineRecipe.isExactRevision(revision) {
                throw NSError(domain: "EnvManager", code: 400, userInfo: [NSLocalizedDescriptionKey:
                    "精确重建需要 40 位 commit SHA，收到：\(revision)"])
            }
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

            let target = try llamaCppRecipeAndPaths()
            let source = target.source
            let build = target.build

            let resolvedCommit = try await syncLlamaCppSource(
                recipe: target.recipe, source: source, git: git, fm: fm,
                exactRevision: revision)

            if revision != nil, fm.fileExists(atPath: build) {
                // An exact rebuild starts from a fresh configure: a build cache
                // left by whatever commit was built last is state this revision
                // did not select.
                try? fm.removeItem(atPath: build)
                appendCommandLog("🧹 精确重建：已清理旧的构建目录。")
            }

            let builtBinary = try await buildLlamaCppServer(
                source: source, build: build, cmake: cmake, fm: fm)
            guard let builtBinary else {
                throw NSError(domain: "EnvManager", code: 501, userInfo: [NSLocalizedDescriptionKey: "llama-server 构建完成，但未找到构建产物。"])
            }

            let targetBin = "\(Self.binDir)/llama-server"
            try installLlamaServer(binaryAt: builtBinary, targetBin: targetBin, fm: fm)
            try verifyAndRecordLlamaInstall(
                targetBin: targetBin, resolvedCommit: resolvedCommit, recipe: target.recipe)
            try finishLlamaCppInstall(recipe: target.recipe, fm: fm)
        } catch {
            appendCommandLog("❌ 构建中断：\(error.localizedDescription)")
            commandStatus = "构建失败"
            statusMessage = "构建失败"
        }
    }

    /// Non-source-build engines never enter the compile path: Native MLX is
    /// built in, and external servers are adopted after detection. Returns true
    /// when the request was fully handled here (status refreshed).
    private func finishNonSourceBuildEngineIfNeeded() -> Bool {
        let engine = selectedEngineID
        guard let recipe = availableEngines.first(where: { $0.id == engine }),
              recipe.kind != .sourceBuild else { return false }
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
        return true
    }

    /// Installed-binary short circuit for the source-build path. Returns true
    /// when an installed, runnable llama-server already satisfies the
    /// dependency and the caller must finish without rebuilding. With `force`
    /// an existing install never short-circuits (the Upgrade button must work);
    /// a present-but-unrunnable binary logs the fallback and rebuilds.
    private func installedLlamaServerSatisfiesDependency(
        _ installedLlama: String, force: Bool, fm: FileManager
    ) -> Bool {
        if force {
            // Explicit upgrade: an existing build must not short-circuit the rebuild,
            // or the Upgrade button does nothing.
            if fm.fileExists(atPath: installedLlama) {
                appendCommandLog("🔄 升级模式：忽略已安装的 llama-server，按上游最新版本重建。")
            }
            return false
        }
        guard fm.fileExists(atPath: installedLlama),
              fm.isExecutableFile(atPath: installedLlama) else {
            return false
        }
        if Self.llamaServerRuns(installedLlama) {
            appendCommandLog("✅ 检测到已安装且可启动的 llama-server（\(installedLlama)），跳过构建。")
            commandStatus = "构建完成"
            commandInput = Self.defaultCommandInput
            checkStatus()
            settle("构建完成")
            return true
        }
        appendCommandLog("⚠️ 已安装的 llama-server 存在但起不来（依赖库缺失？），改为按上游最新版本重建。")
        return false
    }

    /// Upstream tracking: llama.cpp builds from the newest upstream default-
    /// branch HEAD. A pinnedRef left in an older manifest is ignored on
    /// purpose so an upgrade always moves forward with upstream; only the
    /// upstream URL is required for the clone/fetch step.
    private func llamaCppRecipeAndPaths() throws -> (recipe: EngineRecipe, source: String, build: String) {
        guard let llamaRecipe = EngineRegistry.recipe(
                id: "llama.cpp",
                manifestURL: ManagedPaths.manifests.appendingPathComponent(EngineRegistry.manifestName))
        else {
            throw NSError(domain: "EnvManager", code: 409, userInfo: [NSLocalizedDescriptionKey:
                "未找到 llama.cpp 引擎配方：请检查引擎清单 '\(EngineRegistry.manifestName)' 或内置配方。"])
        }
        let upstream = llamaRecipe.upstreamURL?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !upstream.isEmpty else {
            throw NSError(domain: "EnvManager", code: 409, userInfo: [NSLocalizedDescriptionKey:
                "llama.cpp 引擎配方缺少 upstreamURL，无法跟随上游更新。"])
        }
        let source = ManagedPaths.sources.appendingPathComponent("llama.cpp").path
        let build = ManagedPaths.build.appendingPathComponent("llama.cpp").path
        return (llamaRecipe, source, build)
    }

    /// Network retry: GitHub fails intermittently (HTTP/2 framing, 443 timeouts);
    /// checkout and update each get 4 attempts with a 5s interval.
    private func networkCommandStep(_ label: String, _ body: () async throws -> Void) async throws {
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

    /// Source preparation stage. Default: clone upstream HEAD for a fresh tree,
    /// or fetch+reset an existing checkout to upstream HEAD (Latest mode). With
    /// an exact committed revision: clone/fetch and detach at that 40-hex SHA
    /// (Rebuild Exact Revision mode), failing closed on anything else. Returns
    /// the resolved upstream commit when git can report it (logged and used by
    /// the ledger).
    private func syncLlamaCppSource(
        recipe: EngineRecipe, source: String, git: String, fm: FileManager,
        exactRevision: String? = nil
    ) async throws -> String? {
        let upstream = recipe.upstreamURL?.trimmingCharacters(in: .whitespaces) ?? ""
        let revision = exactRevision?.trimmingCharacters(in: .whitespaces)
        if let revision, !revision.isEmpty {
            guard EngineRecipe.isExactRevision(revision) else {
                throw NSError(domain: "EnvManager", code: 400, userInfo: [NSLocalizedDescriptionKey:
                    "精确重建需要 40 位 commit SHA，收到：\(revision)"])
            }
            if !fm.fileExists(atPath: "\(source)/.git") {
                appendCommandLog("📥 克隆 llama.cpp 并检出已记录的上游提交 \(revision)…")
                try await networkCommandStep("克隆上游") {
                    for args in recipe.exactRevisionCloneCommands(
                        git: git, targetDir: source, revision: revision) {
                        try await runCommand(args[0], args: Array(args.dropFirst()))
                    }
                }
            } else {
                appendCommandLog("🔄 精确重建：检出已记录的上游提交 \(revision)…")
                try await networkCommandStep("检出上游提交") {
                    for args in recipe.exactRevisionCheckoutCommands(
                        git: git, targetDir: source, revision: revision) {
                        try await runCommand(args[0], args: Array(args.dropFirst()))
                    }
                }
            }
            // Verify what actually landed: a checkout that silently stayed on
            // another commit, or a tree left dirty, would build something that
            // is not the recorded revision.
            let head = (try? await Self.captureCommand(
                git, args: ["-C", source, "rev-parse", "HEAD"]))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let head, head.lowercased() == revision.lowercased() else {
                throw NSError(domain: "EnvManager", code: 409, userInfo: [NSLocalizedDescriptionKey:
                    "精确检出失败：HEAD=\(head ?? "unknown")，期望 \(revision)。"])
            }
            let status = (try? await Self.captureCommand(
                git, args: ["-C", source, "status", "--porcelain"]))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard status.isEmpty else {
                throw NSError(domain: "EnvManager", code: 409, userInfo: [NSLocalizedDescriptionKey:
                    "精确检出的源码工作树不干净，已中止构建。"])
            }
        } else if !fm.fileExists(atPath: "\(source)/.git") {
            appendCommandLog("📥 克隆 llama.cpp 上游最新源码（\(upstream)）…")
            try await networkCommandStep("克隆上游") {
                for args in recipe.upstreamLatestCloneCommands(git: git, targetDir: source) {
                    try await runCommand(args[0], args: Array(args.dropFirst()))
                }
            }
        } else {
            appendCommandLog("🔄 更新 llama.cpp 到上游最新版本（\(upstream)）…")
            try await networkCommandStep("更新上游") {
                for args in recipe.upstreamLatestUpdateCommands(git: git, targetDir: source) {
                    try await runCommand(args[0], args: Array(args.dropFirst()))
                }
            }
        }
        let resolvedCommit = (try? await Self.captureCommand(
            git, args: ["-C", source, "rev-parse", "HEAD"]))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let resolvedCommit, !resolvedCommit.isEmpty {
            appendCommandLog("📌 llama.cpp 当前上游提交：\(resolvedCommit)")
        }
        return resolvedCommit
    }

    /// Compile stage: configure the Metal build and build the llama-server
    /// target. Returns the first existing product path among the candidate
    /// outputs, or nil when the build produced none.
    private func buildLlamaCppServer(
        source: String, build: String, cmake: String, fm: FileManager
    ) async throws -> String? {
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
        return builtBinaries.first { fm.fileExists(atPath: $0) }
    }

    /// Install stage: copy the built binary and its shared libraries into
    /// `bin/`, make the binary's rpath resolve them from `bin/`, and place the
    /// `~/.local/bin` symlink and wrapper.
    private func installLlamaServer(binaryAt binPath: String, targetBin: String, fm: FileManager) throws {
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
    }

    /// Verify BEFORE pruning: the whole point of the check is that the
    /// install (binary + libraries) is self-sufficient on its own. Failing
    /// here keeps `build/` on disk, so a retry does not need a fresh clone.
    /// One probe answers both questions: does the install start, and what
    /// does it say it is. `llamaServerRuns` must return that output rather
    /// than discard it into `nullDevice`, because the engine identity
    /// ledger needs it, and the install path must not spawn `--version`
    /// twice.
    private func verifyAndRecordLlamaInstall(
        targetBin: String, resolvedCommit: String?, recipe: EngineRecipe
    ) throws {
        let probe = Self.probeLlamaServerVersion(targetBin)
        guard probe.ran else {
            throw NSError(domain: "EnvManager", code: 502, userInfo: [NSLocalizedDescriptionKey:
                "llama-server 安装后无法启动（依赖库没有随二进制落地）。已保留构建缓存，未清理，可直接重试。"])
        }
        appendCommandLog("✅ 安装校验：bin/llama-server --version 可执行。")
        // Engine identity ledger install row: only here are the resolved upstream
        // commit and the newly landed binary + dylib set available, so the
        // commit → build → digest chain joins in this row. `resolver` stays
        // empty: install bypasses the four-level fallback; an out-of-enum value
        // would void that field's meaning.
        EngineIdentityLedger.record(
            reason: EngineIdentityLedger.Reason.installVerify,
            executablePath: targetBin,
            pinnedRef: resolvedCommit,
            engineID: recipe.id,
            upstreamURL: recipe.upstreamURL,
            selfReport: .probed(probe.text))
        llamaServerProbeResult = nil
    }

    /// Cleanup and final status: keep the installed binary and nothing else —
    /// drop exactly the cache set the recipe declares (single source of truth —
    /// a recipe that names other cache dirs is honored) and never a path the
    /// recipe did not list. bin/ is not in that set, so the retained binary can
    /// never be pruned. Then report the Hugging Face CLI stance and settle.
    private func finishLlamaCppInstall(recipe: EngineRecipe, fm: FileManager) throws {
        appendCommandLog("🧹 构建完成，清理缓存仅保留二进制…")
        for rel in recipe.cachePathsToRemoveAfterBuild {
            precondition(!rel.hasPrefix("/") && !rel.contains(".."),
                         "recipe cache path must be relative and contained")
            let url = ManagedPaths.managedRoot().appendingPathComponent(rel, isDirectory: true)
            if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
        }
        appendCommandLog("✅ 已清理引擎缓存：\(recipe.cachePathsToRemoveAfterBuild.joined(separator: ", "))（仅保留二进制）")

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
    }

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
}
