#if VERICARRY_CORE_PACKAGE
import Foundation
import VeriCarryRuntimeContract

/// Fetches the pinned llama.cpp build for this platform into `~/.vericarry/bin`.
///
/// The app builds llama.cpp from a pinned source commit, because the macOS
/// toolchain is there. Off Apple there is no toolchain to build with, so the
/// same rule is applied to a released archive instead: one exact URL, one exact
/// SHA-256, refuse on any mismatch. The pin lives in code, not in `config.json`,
/// for the reason the config file already excludes measurements: a hand-editable
/// pin is an assertion, not a setting.
///
/// The archive unpacks into staging; only the directory that holds
/// `llama-server` is flattened into `bin/`, so the engine keeps the shared
/// libraries it loads from beside itself.
public enum EngineInstaller {
    struct Pin: Sendable {
        let url: String
        let sha256: String
    }

    enum InstallError: LocalizedError {
        case unsupportedPlatform(String)
        case toolMissing(String)
        case toolFailed(tool: String, status: Int32, detail: String)
        case digestMismatch(expected: String, actual: String)
        case archiveWithoutEngine(String)
        case archiveTooLarge(Int64)

        var errorDescription: String? {
            switch self {
            case .unsupportedPlatform(let detail):
                return "no pinned llama.cpp build for this platform: \(detail)"
            case .toolMissing(let tool):
                return "\(tool) is required to install the engine and was not found on PATH"
            case .toolFailed(let tool, let status, let detail):
                return "\(tool) failed with status \(status): \(detail)"
            case .digestMismatch(let expected, let actual):
                return "engine archive digest mismatch: expected \(expected), got \(actual)"
            case .archiveWithoutEngine(let path):
                return "the engine archive holds no \(binaryName): \(path)"
            case .archiveTooLarge(let bytes):
                return "engine archive is larger than the "
                    + "\(EngineInstaller.maximumBytes) byte limit: \(bytes)"
            }
        }
    }

    /// A prebuilt llama.cpp release is a few tens of MB; a redirected URL that
    /// streams something else must not fill the disk before the digest refuses it.
    static let maximumBytes: Int64 = 512 * 1_048_576

    static var binaryName: String {
        #if os(Windows)
        return "llama-server.exe"
        #else
        return "llama-server"
        #endif
    }

    /// The pinned build for this machine. `VERICARRY_ENGINE_ASSET_URL` and
    /// `VERICARRY_ENGINE_ASSET_SHA256` let an operator point at a local mirror of
    /// the same bytes; the digest still has to match, so a mirror cannot swap
    /// the payload.
    static func pin(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Pin {
        let base = "https://github.com/ggml-org/llama.cpp/releases/download/b13171/"
        let pinned: Pin
        #if os(Windows)
        #if arch(arm64)
        pinned = Pin(
            url: base + "llama-b13171-bin-win-cpu-arm64.zip",
            sha256: "ce9979d10ef19cda45ffcec16fe32ccb390ab25b3316ddf2ccf4246cbbd12c98")
        #else
        pinned = Pin(
            url: base + "llama-b13171-bin-win-cpu-x64.zip",
            sha256: "5d91f747a77f5418ba825ec7f6b7a51c31fdbada720a51ad6ba3c3982525fbef")
        #endif
        #elseif os(Linux)
        #if arch(arm64)
        pinned = Pin(
            url: base + "llama-b13171-bin-ubuntu-arm64.tar.gz",
            sha256: "3e4742f96a224d3e28f5eddb9e35dbe69927e63f9abde50fd42231038c4e237d")
        #else
        pinned = Pin(
            url: base + "llama-b13171-bin-ubuntu-x64.tar.gz",
            sha256: "9dfd06783e12d2d03db426fa77497f380acea847b8b3ce1c24b9d6b11b401e9b")
        #endif
        #else
        throw InstallError.unsupportedPlatform("macOS builds llama.cpp from the pinned source")
        #endif
        let overrideURL = environment["VERICARRY_ENGINE_ASSET_URL"] ?? ""
        let overrideDigest = environment["VERICARRY_ENGINE_ASSET_SHA256"] ?? ""
        if !overrideURL.isEmpty, !overrideDigest.isEmpty {
            return Pin(url: overrideURL, sha256: overrideDigest.lowercased())
        }
        return pinned
    }

    /// Install into the managed root. Returns the engine binary that is now in
    /// place. `VERICARRY_ENGINE_REINSTALL=1` re-fetches even when the binary exists.
    @discardableResult
    public static func install(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        let root = ManagedPaths.managedRoot(env: environment)
        let force = ["1", "true", "yes"].contains(
            (environment["VERICARRY_ENGINE_REINSTALL"] ?? "").lowercased())
        return try install(
            pin: try pin(environment: environment),
            into: root.appendingPathComponent("bin", isDirectory: true),
            staging: root.appendingPathComponent("staging/engine", isDirectory: true),
            force: force)
    }

    /// The mechanism only: a pin, a bin directory, a staging directory. Tests
    /// drive this with a local archive so no lane depends on GitHub.
    @discardableResult
    static func install(
        pin: Pin, into bin: URL, staging: URL, force: Bool
    ) throws -> URL {
        let fm = FileManager.default
        let target = bin.appendingPathComponent(binaryName)
        if !force, isRunnable(target) {
            return target
        }

        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        // A fresh directory per attempt: a half-unpacked archive from a failed
        // run must not be mistaken for this run's engine.
        let attempt = staging.appendingPathComponent("attempt-\(UUID().uuidString)")
        try fm.createDirectory(at: attempt, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: attempt) }

        let archive = attempt.appendingPathComponent(
            URL(string: pin.url)?.lastPathComponent ?? "llama-engine")
        try fetch(pin.url, to: archive)
        let attributes = (try? fm.attributesOfItem(atPath: archive.path)) ?? [:]
        let size = (attributes[.size] as? NSNumber)?.int64Value
        if let size, size > maximumBytes {
            throw InstallError.archiveTooLarge(size)
        }
        let actual = try sha256HexOfFile(at: archive)
        guard actual == pin.sha256.lowercased() else {
            throw InstallError.digestMismatch(expected: pin.sha256, actual: actual)
        }

        let unpacked = attempt.appendingPathComponent("unpack", isDirectory: true)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try extract(archive, into: unpacked)
        guard let engine = findEngine(in: unpacked) else {
            throw InstallError.archiveWithoutEngine(unpacked.path)
        }
        let source = engine.deletingLastPathComponent()
        for item in try fm.contentsOfDirectory(
            at: source, includingPropertiesForKeys: nil) {
            let destination = bin.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: item, to: destination)
        }
        #if !os(Windows)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        #endif
        return target
    }

    // MARK: - Pieces

    private static func fetch(_ url: String, to destination: URL) throws {
        let curl = try tool("curl")
        try run(curl, [
            "--fail", "--location", "--silent", "--show-error",
            "--retry", "3", "--proto", "=https,http,file",
            "--output", destination.path, url,
        ])
    }

    /// One `tar -x -f` for both shapes: bsdtar on Windows reads the pinned zip,
    /// GNU tar on Linux reads the pinned `.tar.gz`.
    private static func extract(_ archive: URL, into directory: URL) throws {
        let tar = try tarTool()
        try run(tar, ["-x", "-f", archive.path, "-C", directory.path])
    }

    /// On Windows, PATH usually resolves `tar` to the GNU tar inside Git for
    /// Windows, and GNU tar reads `-f D:\a\…` as the remote form `host:path`
    /// ("Cannot connect to D:"). The bsdtar that ships in System32 since Win10
    /// 1803 takes the same arguments and the drive letter.
    private static func tarTool() throws -> URL {
        #if os(Windows)
        let root = ProcessInfo.processInfo.environment["SystemRoot"] ?? #"C:\Windows"#
        let system = URL(fileURLWithPath: root).appendingPathComponent("System32/tar.exe")
        guard FileManager.default.fileExists(atPath: system.path) else {
            throw InstallError.toolMissing("tar (System32)")
        }
        return system
        #else
        return try tool("tar")
        #endif
    }

    private static func findEngine(in root: URL) -> URL? {
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil) else { return nil }
        for case let item as URL in walker where item.lastPathComponent == binaryName {
            return item
        }
        return nil
    }

    /// Windows has no execute bit: `isExecutableFile` answers "no" for every
    /// file there, so presence is the only question that platform can answer.
    private static func isRunnable(_ url: URL) -> Bool {
        #if os(Windows)
        return FileManager.default.fileExists(atPath: url.path)
        #else
        return FileManager.default.isExecutableFile(atPath: url.path)
        #endif
    }

    /// Directories the installer probes before PATH on platforms whose launcher
    /// environment is caller-controlled: the system's own copy is the one that
    /// is trusted for `curl` / `tar`.
    private static func systemToolDirectories() -> [String] {
        #if os(Windows)
        let root = ProcessInfo.processInfo.environment["SystemRoot"] ?? #"C:\Windows"#
        return [root + #"\System32"#]
        #elseif os(Linux)
        return ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        #else
        return []
        #endif
    }

    private static func tool(_ name: String) throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        let key = environment.keys.first {
            $0.caseInsensitiveCompare("PATH") == .orderedSame
        } ?? "PATH"
        #if os(Windows)
        let file = name.lowercased().hasSuffix(".exe") ? name : name + ".exe"
        let separator: Character = ";"
        #else
        let file = name
        let separator: Character = ":"
        #endif
        // Only absolute PATH entries are probed: an empty or relative entry
        // would resolve against the current directory.
        let pathDirectories = (environment[key] ?? "")
            .split(separator: separator)
            .map(String.init)
            .filter { directory in
                #if os(Windows)
                return directory.contains(":") || directory.hasPrefix("\\")
                #else
                return directory.hasPrefix("/")
                #endif
            }
        for directory in systemToolDirectories() + pathDirectories {
            let candidate = URL(fileURLWithPath: directory)
                .appendingPathComponent(file)
            if isRunnable(candidate) {
                return candidate
            }
        }
        throw InstallError.toolMissing(name)
    }

    private static func run(_ tool: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = Pipe()
        try process.run()
        let detail = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(data: detail, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw InstallError.toolFailed(
                tool: tool.lastPathComponent,
                status: process.terminationStatus,
                detail: text.isEmpty ? "no output" : text)
        }
    }
}
#endif
