// swift-tools-version:5.9

import PackageDescription

let package = Package(
    name: "VeriCarryCore",
    platforms: [.macOS("15.0")],
    products: [
        .library(name: "VeriCarryRuntimeContract", targets: ["VeriCarryRuntimeContract"]),
        .library(name: "ExternalBrain", targets: ["ExternalBrain"]),
        .library(name: "VeriCarryHTTPServer", targets: ["VeriCarryHTTPServer"]),
        .executable(name: "vericarry-headless", targets: ["VeriCarryHeadlessEntry"]),
        .executable(name: "vericarry-server", targets: ["VeriCarryServerEntry"]),
        .executable(name: "vericarry-tray", targets: ["VeriCarryTrayEntry"]),
        // Room-level IS refinement: the dedicated `isrefine` command. Same
        // VeriCarry build as the other executables — not a standalone package.
        .executable(name: "isrefine", targets: ["IsRefineEntry"])
    ],
    dependencies: [
        .package(path: "Packages/LOCALBCore"),
        .package(path: "Packages/CSQLite"),
        .package(path: "Packages/COpenSSL"),
        .package(path: "Packages/CSChannel"),
        .package(path: "Packages/CPlatformSecret"),
        // The export adapters (ChatGPT / AI Studio / DeepSeek / Markdown /
        // Codex / flat exports). The portable host imports through the same
        // adapters as the macOS app, so the rules live in one package.
        .package(path: "Packages/VeriCarryCollection"),
        // W1 Knowledge Package wire format (vkpkg/0.1): the publisher writes
        // and the importer verifies through one shared model/validator.
        .package(path: "Packages/VeriCarryKnowledgePackage")
    ],
    targets: [
        .target(
            name: "VeriCarryRuntimeContract",
            dependencies: [
                .product(name: "CSQLite", package: "CSQLite"),
                .product(name: "VeriCarryKnowledgePackage", package: "VeriCarryKnowledgePackage")
            ],
            path: "Packages/VeriCarryRuntime/Sources/VeriCarryRuntimeContract",
            resources: [.copy("Resources/segmentation")],
            linkerSettings: [
                .linkedLibrary("sqlite3", .when(platforms: [.macOS, .linux])),
                .linkedLibrary("winsqlite3", .when(platforms: [.windows]))
            ]
        ),
        .target(
            name: "ExternalBrain",
            path: "Packages/VeriCarryRuntime/Sources/ExternalBrain"
        ),
        .target(
            name: "VeriCarryPlatformSockets",
            path: "VeriCarry/System",
            exclude: [
                "Detector.swift", "EngineIdentityLedger.swift", "EngineOrphanSweep.swift",
                "EnvManager.swift", "BinaryDownloader.swift", "EnvironmentProcessRunner.swift", "HuggingFaceBootstrapper.swift", "LlamaCppInstaller.swift", "ModelDownloadCommand.swift", "ProcessInspection.swift", "ProcessRunner.swift", "ProcessTermination.swift",
                "Service.swift",
            ],
            sources: ["PlatformSockets.swift"],
            linkerSettings: [
                .linkedLibrary("ws2_32", .when(platforms: [.windows]))
            ]
        ),
        .target(
            // The second transport: no Network, no AppKit. The app target only
            // reaches it on Apple platforms, so this slice is what makes the
            // Windows and Linux lanes compile it.
            name: "VeriCarrySocketTransport",
            dependencies: [
                "VeriCarryPlatformSockets",
                // The OS's TLS, and only where the socket listener is the
                // backend that terminates it: Linux (system OpenSSL) and
                // Windows (system SChannel through a C shim, because Swift's
                // WinSDK module has no sspi.h). Apple keeps Network.framework
                // TLS and links neither.
                .product(
                    name: "COpenSSL", package: "COpenSSL",
                    condition: .when(platforms: [.linux])),
                .product(
                    name: "CSChannel", package: "CSChannel",
                    condition: .when(platforms: [.windows]))
            ],
            path: "VeriCarry",
            sources: [
                "Protocol/Transport/WireTransport.swift",
                "Protocol/Transport/SocketTransport.swift",
                "Protocol/Transport/PlatformTLS.swift",
            ]
        ),
        .testTarget(
            name: "VeriCarrySocketTransportTests",
            dependencies: [
                "VeriCarrySocketTransport", "VeriCarryPlatformSockets",
                // The Windows TLS test builds its identity with the same
                // store the host uses (no OpenSSL C API there).
                .product(
                    name: "LOCALBCore", package: "LOCALBCore",
                    condition: .when(platforms: [.windows])),
                .product(
                    name: "CSChannel", package: "CSChannel",
                    condition: .when(platforms: [.windows]))
            ],
            path: "Packages/VeriCarrySocketTransport/Tests/VeriCarrySocketTransportTests"
        ),
        .testTarget(
            name: "VeriCarryPlatformSocketsTests",
            dependencies: ["VeriCarryPlatformSockets"],
            path: "Packages/VeriCarryPlatformSockets/Tests/VeriCarryPlatformSocketsTests"
        ),
        .target(
            name: "VeriCarryProcessSupport",
            path: "VeriCarry/System",
            exclude: [
                "Detector.swift", "EngineIdentityLedger.swift",
                "EnvManager.swift", "BinaryDownloader.swift", "EnvironmentProcessRunner.swift", "HuggingFaceBootstrapper.swift", "LlamaCppInstaller.swift", "ModelDownloadCommand.swift", "PlatformSockets.swift", "Service.swift",
            ],
            sources: [
                "EngineOrphanSweep.swift", "ProcessInspection.swift",
                "ProcessRunner.swift", "ProcessTermination.swift",
            ]
        ),
        .testTarget(
            name: "VeriCarryProcessSupportTests",
            dependencies: ["VeriCarryPlatformSockets", "VeriCarryProcessSupport"],
            path: "Packages/VeriCarryProcessSupport/Tests/VeriCarryProcessSupportTests"
        ),
        .target(
            name: "VeriCarryInferenceHost",
            dependencies: ["VeriCarryRuntimeContract", "VeriCarryProcessSupport"],
            path: "VeriCarry",
            sources: [
                "Inference/Policy/ToolGovernance.swift",
                "Inference/Policy/RuntimeHost.swift",
                "Model/InferenceNodeCore.swift",
                "Model/ModelTypes.swift",
                // The request's value types (`JSONValue`, `ParsedToolCall`).
                // Off Apple their JSON bridge is unproven: `JSONValue.any`
                // tells a boolean from 0 / 1 by a CoreFoundation type id.
                "Model/TypesBridge.swift",
                "Observability/TraceLogger.swift",
                "System/BackendConfig.swift",
            ],
            // This target is the host without the macOS wire layer: no
            // `HTTPServer`, so `Runtime.gatewayBackend` has no type to name,
            // and the process helpers are a module rather than same-target files.
            swiftSettings: [.define("VERICARRY_CORE_PACKAGE")]
        ),
        .testTarget(
            name: "VeriCarryInferenceHostTests",
            dependencies: ["VeriCarryInferenceHost"],
            path: "Packages/VeriCarryInferenceHost/Tests/VeriCarryInferenceHostTests"
        ),
        // Model content identity: pure Foundation + Crypto + the libc gate, so
        // the Windows and Linux lanes compile and hash through the same code
        // the app runs. No shell, no AppKit, no wire layer.
        .target(
            name: "VeriCarryModelIdentity",
            dependencies: ["VeriCarryRuntimeContract"],
            path: "VeriCarry",
            sources: ["Model/GGUFModelIdentity.swift"],
            swiftSettings: [.define("VERICARRY_CORE_PACKAGE")]
        ),
        .testTarget(
            name: "VeriCarryModelIdentityTests",
            dependencies: ["VeriCarryModelIdentity", "VeriCarryRuntimeContract"],
            path: "Packages/VeriCarryModelIdentity/Tests/VeriCarryModelIdentityTests"
        ),
        // The HTTP/Wire server layer itself: the 13 wire seeds plus the portable
        // closure they name. It depends on the sibling root targets instead of
        // re-listing their files, so the symbols it reaches across modules are
        // `public`. Every Apple-only door inside these files is guarded; off
        // Apple the settlement authority, the Keychain and the TLS listener are
        // absent and their entry points fail closed.
        .target(
            name: "VeriCarryHTTPServer",
            dependencies: [
                "VeriCarryRuntimeContract",
                "ExternalBrain",
                "VeriCarryInferenceHost",
                "VeriCarryModelIdentity",
                "VeriCarrySocketTransport",
                "VeriCarryPlatformSockets",
                "VeriCarryProcessSupport",
                .product(name: "VeriCarryCollection", package: "VeriCarryCollection"),
                .product(name: "LOCALBCore", package: "LOCALBCore"),
                // The Windows LAN listener builds its TLS context here
                // (`PortableHost`, `HTTPServer`), so the module must be
                // visible to this target for `canImport(CSChannel)`.
                .product(
                    name: "CSChannel", package: "CSChannel",
                    condition: .when(platforms: [.windows])),
                .product(
                    name: "CPlatformSecret", package: "CPlatformSecret",
                    condition: .when(platforms: [.linux, .windows]))
            ],
            path: "VeriCarry",
            sources: [
                "App/BackendSelection.swift",
                "App/Config.swift",
                "App/MultiFormatCollection.swift",
                "App/TopicSemanticCoordinator.swift",
                "App/TurnDigestScheduler.swift",
                "App/TurnDigestTopicQueue.swift",
                "Headless/EngineInstaller.swift",
                "Headless/ModelInstaller.swift",
                "Headless/PortableCollection.swift",
                "Headless/PortableHost.swift",
                "Headless/PortableLocalEngine.swift",
                "Inference/Engine/CloudAPIRuntime.swift",
                "Inference/Engine/GGUFEngineClient.swift",
                "Inference/Memory/SessionCacheMetadata.swift",
                "Inference/Policy/LOCALBHostRuntime.swift",
                "Inference/Policy/LOCALBTransportPolicy.swift",
                "Inference/Policy/LifecycleGates.swift",
                "Inference/Policy/RequestBudget.swift",
                "Lifecycle/RuntimeLifecycle.swift",
                "Lifecycle/RuntimeTuning.swift",
                "Model/CloudAPIKeychainStore.swift",
                "Model/CloudAPIProfile.swift",
                "Model/FileSecretStore.swift",
                "Model/ModelContextWindow.swift",
                "Model/ModelHubCatalog.swift",
                "Model/ProducerIdentity.swift",
                "Observability/RuntimeLog.swift",
                "Observability/RuntimeStateReporter.swift",
                "Protocol/Context/AgentShapeProfile.swift",
                "Protocol/Context/DigestPrefixCompaction.swift",
                "Protocol/Context/IRAdapters.swift",
                "Protocol/Context/IRCanonical.swift",
                "Protocol/Context/IRNorm.swift",
                "Protocol/Context/TurnLifecycle.swift",
                "Protocol/Context/VolatileElementSessions.swift",
                "Protocol/Continuation/BranchLifecycle.swift",
                "Protocol/Transport/HTTPServer.swift",
                "Protocol/Transport/HTTPServerConnectionContext.swift",
                "Protocol/Transport/HTTPServerLOCBAuthorization.swift",
                "Protocol/Transport/HTTPServerParamExtract.swift",
                "Protocol/Transport/HTTPServerParsing.swift",
                "Protocol/Transport/HTTPServerResponseHelpers.swift",
                "Protocol/Transport/HTTPServerSSE.swift",
                "Protocol/Transport/HTTPServerWireRelay.swift",
                "Protocol/Transport/NetworkTransport.swift",
                "Protocol/Wire/AnthropicMessagesStream.swift",
                "Protocol/Wire/ChatInfoRules.swift",
                "Protocol/Wire/CloudOutbound.swift",
                "Protocol/Wire/ConsumeContractRenderer.swift",
                "Protocol/Wire/ExternalResearch.swift",
                "Protocol/Wire/HTTPServerAnswerReuse.swift",
                "Protocol/Wire/HTTPServerAnthropic.swift",
                "Protocol/Wire/HTTPServerBranchRoutes.swift",
                "Protocol/Wire/HTTPServerChat.swift",
                "Protocol/Wire/HTTPServerChatInfo.swift",
                "Protocol/Wire/HTTPServerChatNonStreaming.swift",
                "Protocol/Wire/HTTPServerChatStreaming.swift",
                "Protocol/Wire/HTTPServerChatTools.swift",
                "Protocol/Wire/HTTPServerCompletions.swift",
                "Protocol/Wire/HTTPServerDigestRendering.swift",
                "Protocol/Wire/HTTPServerInfoReadTools.swift",
                "Protocol/Wire/HTTPServerInfoSettle.swift",
                "Protocol/Wire/HTTPServerInfoSettleTools.swift",
                "Protocol/Wire/HTTPServerMgmt.swift",
                "Protocol/Wire/HTTPServerMgmtReadRoutes.swift",
                "Protocol/Wire/HTTPServerMgmtWriteRoutes.swift",
                "Protocol/Wire/HTTPServerModelMgmtRoutes.swift",
                "Protocol/Wire/HTTPServerProjectNoteTools.swift",
                "Protocol/Wire/HTTPServerResponses.swift",
                "Protocol/Wire/HTTPServerResponsesHistory.swift",
                "Protocol/Wire/HTTPServerResponsesIdentity.swift",
                "Protocol/Wire/HTTPServerResponsesInfo.swift",
                "Protocol/Wire/HTTPServerResponsesNonStreaming.swift",
                "Protocol/Wire/HTTPServerResponsesParams.swift",
                "Protocol/Wire/HTTPServerResponsesState.swift",
                "Protocol/Wire/InformationTurnProducer.swift",
                "Protocol/Wire/HTTPServerResponsesStreaming.swift",
                "Protocol/Wire/HTTPServerResponsesStreamingPhases.swift",
                "Protocol/Wire/HTTPServerSettleRoutes.swift",
                "Protocol/Wire/HTTPServerToolArguments.swift",
                "Protocol/Wire/HTTPServerTools.swift",
                "Protocol/Wire/ISConsumptionProtocol.swift",
                "Protocol/Wire/ISRefineProtocol.swift",
                "Protocol/Wire/RequestIdentityRules.swift",
                "Protocol/Wire/ResponsesHistory.swift",
                "Protocol/Wire/ResponsesOutput.swift",
                "Protocol/Wire/ResponsesPassthrough.swift",
                "Protocol/Wire/ResponsesRequestContract.swift",
                "Protocol/Wire/StreamTokenFilter.swift",
                "Protocol/Wire/TurnDigestRendering.swift",
                "System/EngineIdentityLedger.swift",
                "System/EnvPathHelpers.swift",
                "System/FileSHA256.swift",
            ],
            swiftSettings: [.define("VERICARRY_CORE_PACKAGE")]
        ),
        // The host entry is only the `main` shell; the wiring lives in
        // `PortableHost` so this target cannot grow a second copy of it.
        .executableTarget(
            name: "VeriCarryServerEntry",
            dependencies: ["VeriCarryHTTPServer"],
            path: "Packages/VeriCarryServerEntry/Sources/VeriCarryServerEntry",
            linkerSettings: [
                // The Linux package carries the Swift runtime beside the binary.
                .unsafeFlags(
                    ["-Xlinker", "-rpath", "-Xlinker", "$ORIGIN"],
                    .when(platforms: [.linux]))
            ]
        ),
        // The off-Apple shell: a tray + native settings window, shaped like the
        // macOS menu bar app. It is a launcher, not a second product — it reads
        // the port through `PortableHost` and writes the host's keys back into
        // the one `config.json`, never a second configuration path. The Win32
        // adapter is guarded to Windows; the plan and settings model compile
        // everywhere so a guard break fails on the Linux row too.
        .target(
            name: "VeriCarryTray",
            dependencies: [
                "VeriCarryHTTPServer", "VeriCarryInferenceHost", "VeriCarryRuntimeContract",
                // The LAN-mode health probe speaks TLS through the same layer
                // the listener terminates it with.
                "VeriCarrySocketTransport",
            ],
            path: "Packages/VeriCarryTray/Sources/VeriCarryTray"
        ),
        .executableTarget(
            name: "VeriCarryTrayEntry",
            dependencies: ["VeriCarryTray"],
            path: "Packages/VeriCarryTrayEntry/Sources/VeriCarryTrayEntry",
            linkerSettings: [
                .linkedLibrary("user32", .when(platforms: [.windows])),
                .linkedLibrary("shell32", .when(platforms: [.windows])),
                // Same layout as vericarry-server: runtime libs sit next to the tray.
                .unsafeFlags(
                    ["-Xlinker", "-rpath", "-Xlinker", "$ORIGIN"],
                    .when(platforms: [.linux])),
            ]
        ),
        // The IS refinement command's entry shell. The guardrail and the
        // generation code live in VeriCarryRuntimeContract.
        .executableTarget(
            name: "IsRefineEntry",
            dependencies: ["VeriCarryRuntimeContract"],
            path: "Packages/VeriCarryRuntime/Sources/is-refine"
        ),
        .testTarget(
            name: "VeriCarryTrayTests",
            dependencies: ["VeriCarryTray"],
            path: "Packages/VeriCarryTray/Tests/VeriCarryTrayTests"
        ),
        .testTarget(
            name: "VeriCarryHTTPServerTests",
            dependencies: [
                "VeriCarryHTTPServer", "VeriCarryInferenceHost", "VeriCarryPlatformSockets",
                .product(name: "LOCALBCore", package: "LOCALBCore"),
                // The store-cache test changes a schema version behind the
                // server's back, which no product API exposes.
                .product(name: "CSQLite", package: "CSQLite"),
                // The secure-mode test speaks TLS to the listener with the same
                // OpenSSL the listener terminates it with; Linux only.
                .product(
                    name: "COpenSSL", package: "COpenSSL",
                    condition: .when(platforms: [.linux])),
                .product(
                    name: "CSChannel", package: "CSChannel",
                    condition: .when(platforms: [.windows]))
            ],
            path: "Packages/VeriCarryHTTPServer/Tests/VeriCarryHTTPServerTests"
        ),
        .testTarget(
            name: "VeriCarryRuntimeContractTests",
            dependencies: [
                "VeriCarryRuntimeContract",
                .product(name: "CSQLite", package: "CSQLite"),
                .product(name: "VeriCarryKnowledgePackage", package: "VeriCarryKnowledgePackage"),
            ],
            path: "Packages/VeriCarryRuntime/Tests/VeriCarryRuntimeContractTests",
            // The format-swap fixtures are read straight from the source tree via
            // #filePath (ESISFormatSwapProbeTests), not from Bundle.module, so they
            // are not build inputs. Exclude them to silence SwiftPM's "unhandled
            // files" warning; the files stay on disk where #filePath points.
            exclude: ["Fixtures/format-swap"]
        ),
        .testTarget(
            name: "ExternalBrainTests",
            dependencies: ["ExternalBrain"],
            path: "Packages/VeriCarryRuntime/Tests/ExternalBrainTests"
        ),
        // The relay lives in a library so the tests link it without pulling in
        // an entry point; the executable is only the `main` shell. On Windows a
        // test bundle that links an executable target fails with `duplicate
        // symbol: main`.
        .target(
            name: "VeriCarryHeadless",
            dependencies: ["VeriCarryPlatformSockets"],
            path: "Packages/VeriCarryHeadless/Sources/VeriCarryHeadless"
        ),
        .executableTarget(
            name: "VeriCarryHeadlessEntry",
            dependencies: ["VeriCarryHeadless"],
            path: "Packages/VeriCarryHeadless/Sources/VeriCarryHeadlessEntry"
        ),
        .testTarget(
            name: "VeriCarryHeadlessTests",
            dependencies: ["VeriCarryHeadless"],
            path: "Packages/VeriCarryHeadless/Tests/VeriCarryHeadlessTests"
        )
    ]
)
