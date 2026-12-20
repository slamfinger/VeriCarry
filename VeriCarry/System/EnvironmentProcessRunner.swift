import Foundation

/// Process execution and output capture for EnvManager: streaming shell
/// commands, stdout capture and environment-scoped command runs.
extension EnvManager {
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
    func runProcess(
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
    func runCommand(_ cmd: String, args: [String]) async throws {
        try await runProcess(executable: URL(fileURLWithPath: cmd), arguments: args) { [weak self] clean in
            guard let self else { return }
            self.appendCommandLog(clean)
        }
    }

    // MARK: - Command Runner With Environment

    /// Run a shell command in `workDir`, streaming its output to the caller.
    func runCommandWithEnv(
        command: String, workDir: URL,
        onOutput: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        try await runProcess(
            executable: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-c", command],
            workDir: workDir,
            onOutput: onOutput)
    }}
