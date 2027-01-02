// swift-tools-version:5.9

import PackageDescription

/// VeriCarry Knowledge Package Core (P0 work package W1, `vkpkg/0.1`).
///
/// The wire-format library for the Knowledge Package: model types, RFC 8785
/// canonical JSON, digest/checksum derivation, Ed25519 sign/verify, a
/// deterministic ZIP writer and a tolerant ZIP reader, and the three-stage
/// validator (`KP-*` codes) defined by KNOWLEDGE_PACKAGE_SPEC v0.3.2.
///
/// Scope discipline: no database, no app, no network. It depends only on
/// swift-crypto (the same dependency LOCALBCore already declares) and the
/// platform Compression framework.
let package = Package(
    name: "VeriCarryKnowledgePackage",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "VeriCarryKnowledgePackage", targets: ["VeriCarryKnowledgePackage"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0")
    ],
    targets: [
        .target(
            name: "VeriCarryKnowledgePackage",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto")
            ]
        ),
        .testTarget(
            name: "VeriCarryKnowledgePackageTests",
            dependencies: ["VeriCarryKnowledgePackage"]
        )
    ]
)
