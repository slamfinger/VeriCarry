import Foundation
import AppKit

extension BackendConfig {
    // MARK: - llama.cpp Argument Builder

    nonisolated public static let llama = BackendConfig(
        name: "llama.cpp",
        customExecutable: nil,
        args: { info, config, port in
            let modelAlias = modelName(from: info.path)
            let endpoint = InferenceNodeConfiguration.shared.snapshot()
            let environment = ProcessInfo.processInfo.environment
            let configuredParallel = Int(environment["VERICARRY_LLAMA_PARALLEL"] ?? "1") ?? 1
            // The upper limit is 4; the default remains 1.
            let parallelSlots = max(1, min(4, configuredParallel))
            let configuredNGL = Int(environment["VERICARRY_LLAMA_NGL"] ?? "\(config.gpuLayers)") ?? config.gpuLayers
            let gpuLayers = max(0, min(999, configuredNGL))
            var args: [String] = [
                "--model", info.path,
                "--port", "\(port)",
                "--host", endpoint.bindHost,
                "--alias", modelAlias,
                "--parallel", "\(parallelSlots)",
                "--cache-prompt",
                "--slots",
                "--cache-type-k", "q4_0",
                "--cache-type-v", "q4_0",
                "-ngl", "\(gpuLayers)",
                "-b", "1024",
                "-ub", "512",
                "--ctx-size", "\(max(1024, config.ctxSize))"
            ]
            args.reserveCapacity(42)

            // MARK: Chat Template / Jinja

            if config.useChatTemplate {
                let lowerPath = info.path.lowercased()
                let template: String
                if !config.chatTemplate.isEmpty {
                    template = config.chatTemplate
                } else if lowerPath.contains("qwen") || config.codexMode {
                    template = "chatml"
                } else {
                    template = ""
                }
                if !template.isEmpty {
                    args.append(contentsOf: ["--chat-template", template])
                }
                if config.jinja || config.codexMode || !config.chatTemplate.isEmpty {
                    args.append("--jinja")
                }
            }

            // MARK: Speculative Decoding

            let speculativeEnabled = config.useMTP
            if speculativeEnabled {
                if let draft = info.draftModelPath, !draft.isEmpty, FileManager.default.fileExists(atPath: draft) {
                    let draftName = URL(fileURLWithPath: draft).lastPathComponent
                    let specType = Detector.isDFlashModel(draftName) ? "draft-dflash" : "draft-mtp"
                    let defaultNMax = max(1, config.specDraftNMax)
                    let configuredNMax = Int(environment["VERICARRY_LLAMA_SPEC_NMAX"] ?? "\(defaultNMax)") ?? defaultNMax
                    let nMax = max(1, min(8, configuredNMax))
                    args.append(contentsOf: ["--model-draft", draft, "--spec-type", specType, "--spec-draft-n-max", "\(nMax)"])
                    if gpuLayers > 0 {
                        args.append(contentsOf: ["--spec-draft-ngl", "\(gpuLayers)"])
                    }
                    Service.log("⚡ Speculative Decoding: ON | type=\(specType) | nMax=\(nMax) | draft=\(draftName)")
                } else {
                    Service.log("⚠️ Speculative Decode 已启用，但未找到有效 Draft 模型，跳过。", level: .warning)
                }
            }

            // MARK: Flash Attention

            let flashAttention = environment["VERICARRY_LLAMA_FLASH_ATTN"] ?? "on"
            let flashEnabled = !["off", "0", "false"].contains(flashAttention.lowercased())
            args.append(contentsOf: ["--flash-attn", flashEnabled ? "on" : "off"])

            // MARK: Multi-Modal Projector

            if let mmproj = info.mmprojPath, !mmproj.isEmpty, FileManager.default.fileExists(atPath: mmproj) {
                args.append(contentsOf: ["--mmproj", mmproj])
            }

            // MARK: Sampling

            args.append(contentsOf: [
                "--temp", "\(config.temperature)",
                "--top-p", "\(config.topP)",
                "--top-k", "\(config.topK)",
                "--min-p", "\(config.minP)",
                "--repeat-penalty", "\(config.repeatPenalty)",
                "--presence-penalty", "\(config.presencePenalty)"
            ])

            return args
        },
        healthEndpoint: "/health",
        startupTimeout: 180,
        kind: .gguf,
        // The shell's macOS chain: configured binary, then a Homebrew/system
        // install, then the documented default path.
        shellResolution: {
            if let configured = AppConfig.llamaServerBin?.path,
               FileManager.default.fileExists(atPath: configured) {
                return (configured, "app-config")
            }
            if let system = EnvManager.findSystemLlamaServer() { return (system, "system") }
            return (AppConfig.defaultLlamaServerBinPath, "default")
        }
    )
}
