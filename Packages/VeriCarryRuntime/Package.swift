// swift-tools-version:5.9

import PackageDescription

/// Standalone runtime package consumed by the public VeriCarry app.
///
/// This package intentionally contains only the Runtime Contract and the
/// Runtime/Backend implementation required to build the public app. Research
/// evidence, experiment executables, and research-only tests remain separate.
let package = Package(
    name: "VeriCarryRuntime",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "VeriCarry2Experimental", targets: ["VeriCarry2Experimental"]),
        .library(name: "VeriCarryRuntimeContract", targets: ["VeriCarryRuntimeContract"]),
        // The external information source (#389) is a separate, zero-dependency
        // module. The runtime-contract package does not import it; the app
        // shell wires it, and without gateway configuration the tool is not listed.
        .library(name: "ExternalBrain", targets: ["ExternalBrain"]),
    ],
    dependencies: [
        .package(path: "../CSQLite"),
        .package(path: "../VeriCarryKnowledgePackage"),
        .package(url: "https://github.com/slamfinger/mlx-swift", revision: "7cfb117f4dbda72f5b8c97a9e1393b729657030c"),
        .package(
            url: "https://github.com/slamfinger/mlx-swift-lm.git",
            revision: "86e0c63ce15793531b366ecd86f0691d68fcd7be"
        ),
        .package(url: "https://github.com/huggingface/swift-transformers.git", from: "1.3.3"),
    ],
    targets: [
        .target(
            name: "VeriCarryRuntimeContract",
            dependencies: [
                .product(name: "CSQLite", package: "CSQLite"),
                .product(name: "VeriCarryKnowledgePackage", package: "VeriCarryKnowledgePackage")
            ],
            // The segmentation word lists are data, not code: replacing them
            // must not require a rebuild of the algorithm.
            resources: [.copy("Resources/segmentation")],
            linkerSettings: [
                .linkedLibrary("sqlite3", .when(platforms: [.macOS, .linux])),
                .linkedLibrary("winsqlite3", .when(platforms: [.windows]))
            ]
        ),
        .target(
            name: "VeriCarry2Experimental",
            dependencies: [
                "VeriCarryRuntimeContract",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "MLXNN", package: "mlx-swift")
            ]
        ),
        .target(
            name: "ExternalBrain"
        ),
        .testTarget(
            name: "VeriCarryRuntimeContractTests",
            dependencies: [
                "VeriCarryRuntimeContract",
                .product(name: "CSQLite", package: "CSQLite"),
                .product(name: "VeriCarryKnowledgePackage", package: "VeriCarryKnowledgePackage"),
            ]
        ),
        .testTarget(
            name: "ExternalBrainTests",
            dependencies: ["ExternalBrain"]
        ),
        .testTarget(
            name: "VeriCarry2ExperimentalTests",
            dependencies: [
                "VeriCarry2Experimental",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            ]
        ),
    ]
)
