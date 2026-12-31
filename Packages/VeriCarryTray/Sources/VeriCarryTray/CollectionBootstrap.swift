import Foundation

/// The settings windows' Collect button. It runs `vericarry-server --collect <dir>`
/// so the format detection, dedupe and write rules stay in the host's
/// `MultiFormatCollection` instead of being copied into the shell.
enum CollectionBootstrap {
    enum BootstrapError: LocalizedError {
        case emptyDirectory
        case launchFailed(String)
        case importFailed(status: Int32, detail: String)

        var errorDescription: String? {
            switch self {
            case .emptyDirectory:
                return "请先填写要采集的导出目录。"
            case .launchFailed(let detail):
                return "无法启动 vericarry-server：\(detail)"
            case .importFailed(let status, let detail):
                return detail.isEmpty
                    ? "采集失败（退出码 \(status)）"
                    : "采集失败（退出码 \(status)）：\(detail)"
            }
        }
    }

    /// Blocking (scans the directory): call from a background thread.
    /// Returns the host's report text.
    static func collect(
        directory: String,
        serverExecutable: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BootstrapError.emptyDirectory }
        let output: HostCommand.Output
        do {
            output = try HostCommand.run(
                executable: serverExecutable,
                arguments: ["--collect", trimmed],
                environment: environment)
        } catch let error as HostCommand.RunError {
            switch error {
            case .launchFailed(let detail):
                throw BootstrapError.launchFailed(detail)
            }
        } catch {
            throw BootstrapError.launchFailed(error.localizedDescription)
        }
        guard output.status == 0 else {
            throw BootstrapError.importFailed(status: output.status, detail: output.text)
        }
        return output.text
    }
}
