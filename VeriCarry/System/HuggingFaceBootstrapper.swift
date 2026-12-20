import Crypto
import Darwin
import Foundation

/// Hugging Face CLI bootstrap for EnvManager: managed hf detection, pinned uv
/// self-bootstrap and Homebrew / python fallbacks.
extension EnvManager {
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
}
