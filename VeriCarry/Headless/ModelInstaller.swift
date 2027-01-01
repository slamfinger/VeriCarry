#if VERICARRY_CORE_PACKAGE
import Foundation
import VeriCarryRuntimeContract

/// Fetches a GGUF model file into `<managed root>/models`.
///
/// Unlike `EngineInstaller` there is no pinned build: the operator chooses the
/// weights and supplies the URL (a Hugging Face `resolve` link, a mirror, a LAN
/// server). What can be enforced is enforced: the URL must name a `.gguf`
/// file, the download lands in a hidden `.partial` sibling and is renamed only
/// after `curl` exits zero, an interrupted download resumes from that partial
/// (a server that ignores `Range` is retried once from scratch), the first
/// four bytes must be the GGUF magic so an HTML page saved under a `.gguf`
/// name is refused, and an existing complete GGUF is reused unless
/// `VERICARRY_MODEL_REINSTALL=1`.
public enum ModelInstaller {
    public enum InstallError: LocalizedError, Sendable {
        case invalidURL(String)
        case unsupportedScheme(String)
        case notAGGUFName(String)
        case toolMissing(String)
        case toolFailed(tool: String, status: Int32, detail: String)
        case emptyFile(String)
        case notGGUF(String)

        public var errorDescription: String? {
            switch self {
            case .invalidURL(let value):
                return "模型 URL 无效：\(value)"
            case .unsupportedScheme(let value):
                return "模型 URL 只支持 https / http：\(value)"
            case .notAGGUFName(let value):
                return "模型 URL 必须指向一个 .gguf 文件：\(value)"
            case .toolMissing(let tool):
                return "下载模型需要 \(tool)，但 PATH 里找不到"
            case .toolFailed(let tool, let status, let detail):
                return "\(tool) 失败（退出码 \(status)）：\(detail)"
            case .emptyFile(let path):
                return "下载得到的模型文件为空：\(path)"
            case .notGGUF(let path):
                return "下载的文件不是 GGUF（缺少 GGUF 魔数）：\(path)"
            }
        }
    }

    private static let windowsReserved: Set<String> = [
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    ]

    public static func defaultDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        ManagedPaths.managedRoot(env: environment)
            .appendingPathComponent("models", isDirectory: true)
    }

    /// The file name a URL contributes, or nil when it is not a safe `.gguf`
    /// name (not a `.gguf` suffix, a path separator after percent-decoding, a
    /// Windows device name, or an empty stem).
    public static func fileName(from url: URL) -> String? {
        let raw = url.lastPathComponent
        let name = raw.removingPercentEncoding ?? raw
        guard !name.isEmpty, name.lowercased().hasSuffix(".gguf") else { return nil }
        guard !name.hasPrefix(".") else { return nil }
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        guard name.rangeOfCharacter(from: forbidden) == nil else { return nil }
        let stem = (name as NSString).deletingPathExtension.uppercased()
        guard !stem.isEmpty, !windowsReserved.contains(stem) else { return nil }
        return name
    }

    /// The path `install(urlString:)` will write to, without fetching anything.
    public static func destination(
        urlString: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        let url = try validatedURL(urlString)
        guard let name = fileName(from: url) else {
            throw InstallError.notAGGUFName(urlString)
        }
        return defaultDirectory(environment: environment)
            .appendingPathComponent(name, isDirectory: false)
    }

    @discardableResult
    public static func install(
        urlString: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        let url = try validatedURL(urlString)
        let force = ["1", "true", "yes"].contains(
            (environment["VERICARRY_MODEL_REINSTALL"] ?? "").lowercased())
        return try install(
            url: url, into: defaultDirectory(environment: environment), force: force)
    }

    private static func validatedURL(_ urlString: String) throws -> URL {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
            throw InstallError.invalidURL(urlString)
        }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "https" || scheme == "http" else {
            throw InstallError.unsupportedScheme(trimmed)
        }
        return url
    }

    /// The mechanism only: a URL, a models directory. Tests drive this with a
    /// `file://` URL so no lane depends on Hugging Face.
    @discardableResult
    static func install(url: URL, into directory: URL, force: Bool = false) throws -> URL {
        guard let name = fileName(from: url) else {
            throw InstallError.notAGGUFName(url.absoluteString)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(name, isDirectory: false)
        if !force, isCompleteGGUF(target) { return target }

        let partial = directory.appendingPathComponent(".\(name).partial", isDirectory: false)
        let curl = try tool("curl")
        var resuming = !force && fm.fileExists(atPath: partial.path)
        for attempt in 0..<2 {
            var arguments = [
                "--fail", "--location", "--silent", "--show-error",
                "--retry", "3", "--proto", "=https,http,file",
            ]
            if resuming { arguments.append(contentsOf: ["--continue-at", "-"]) }
            arguments.append(contentsOf: ["--output", partial.path, url.absoluteString])
            do {
                try run(curl, arguments)
                break
            } catch let failure as InstallError {
                // curl 33: the server ignored Range; start the file over.
                if resuming, attempt == 0,
                   case .toolFailed(_, let status, _) = failure, status == 33 {
                    try? fm.removeItem(at: partial)
                    resuming = false
                    continue
                }
                throw failure
            }
        }

        let size = ((try? fm.attributesOfItem(atPath: partial.path))?[.size]
            as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            try? fm.removeItem(at: partial)
            throw InstallError.emptyFile(url.absoluteString)
        }
        guard hasGGUFMagic(partial) else {
            try? fm.removeItem(at: partial)
            throw InstallError.notGGUF(partial.path)
        }
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: partial, to: target)
        return target
    }

    private static func isCompleteGGUF(_ url: URL) -> Bool {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size]
            as? NSNumber)?.int64Value ?? 0
        guard size > 4 else { return false }
        return hasGGUFMagic(url)
    }

    private static func hasGGUFMagic(_ url: URL) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: url.path) else { return false }
        defer { try? handle.close() }
        return handle.readData(ofLength: 4) == Data("GGUF".utf8)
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

    /// Windows has no execute bit: `isExecutableFile` answers "no" for every
    /// file there, so presence is the only question that platform can answer.
    private static func isRunnable(_ url: URL) -> Bool {
        #if os(Windows)
        return FileManager.default.fileExists(atPath: url.path)
        #else
        return FileManager.default.isExecutableFile(atPath: url.path)
        #endif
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
                tool: tool.lastPathComponent, status: process.terminationStatus, detail: text)
        }
    }
}
#endif
