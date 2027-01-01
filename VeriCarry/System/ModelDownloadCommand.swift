import Foundation

/// Hugging Face model download for EnvManager: command parsing/normalising
/// (`hf download ...`) and the downloading entry point with progress/log state.
extension EnvManager {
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

                    return "hf download \(shellArgument(repoId))\(repoTypeFlag)"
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
            let repoId = "\(components[0])/\(components[1])"
            return "hf download \(shellArgument(repoId))\(repoTypeFlag)"
        } else if !raw.isEmpty {
            return "hf download \(shellArgument(raw))\(repoTypeFlag)"
        }

        return "hf download \(shellArgument(raw))"
    }

    private static func buildHfDownload(repoId: String, subpath: String, extraFlags: String = "") -> String {
        let cleanSubpath = subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))

        guard !cleanSubpath.isEmpty else {
            return "hf download \(shellArgument(repoId))\(extraFlags)"
        }

        if cleanSubpath.contains("*") || cleanSubpath.contains("?") {
            return "hf download \(shellArgument(repoId)) --include \(shellArgument(cleanSubpath))\(extraFlags)"
        }

        let knownFileExtensions = ["safetensors", "bin", "gguf", "json", "txt", "md", "pt", "pth", "model", "yaml", "yml", "py", "jinja", "onnx", "msgpack", "h5", "tflite", "csv", "parquet"]

        let lastComponent = cleanSubpath.split(separator: "/").last.map(String.init) ?? cleanSubpath
        let ext = lastComponent.split(separator: ".").last.map(String.init)?.lowercased() ?? ""
        let isFile = lastComponent.contains(".") && knownFileExtensions.contains(ext)

        if isFile {
            return "hf download \(shellArgument(repoId)) --include \(shellArgument(cleanSubpath))\(extraFlags)"
        } else {
            return "hf download \(shellArgument(repoId)) --include \(shellArgument(cleanSubpath + "/*"))\(extraFlags)"
        }
    }

    /// Quote one argument for the shell command string this type builds.
    /// Inside single quotes nothing is special except the quote itself, which
    /// is closed, escaped and reopened (`'\''`).
    private static func shellArgument(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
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
