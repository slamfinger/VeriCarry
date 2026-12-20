import XCTest
@testable import VeriCarryRuntimeContract

final class EngineRecipeTests: XCTestCase {

    func testFloatingBranchIsNotLocked() {
        for bad in ["main", "master", "develop", "HEAD", "stable"] {
            let r = EngineRecipe(id: "x", displayName: "x", kind: .sourceBuild,
                                 upstreamURL: "https://example/x.git", pinnedRef: bad)
            XCTAssertFalse(r.isVersionLocked, "\(bad) must not count as locked")
        }
    }

    func testImmutableRefsAreLocked() {
        let commit = String(repeating: "a", count: 40)
        XCTAssertTrue(EngineRecipe(id: "c", displayName: "c", kind: .sourceBuild, pinnedRef: commit).isVersionLocked)
        XCTAssertTrue(EngineRecipe(id: "b", displayName: "b", kind: .sourceBuild, pinnedRef: "b4540").isVersionLocked)
        XCTAssertTrue(EngineRecipe(id: "v", displayName: "v", kind: .sourceBuild, pinnedRef: "v1.2.3").isVersionLocked)
    }

    func testAutomatedDownloadIsFailClosedWithoutChecksum() {
        let unlocked = EngineRecipe(id: "l", displayName: "l", kind: .sourceBuild, pinnedRef: "b4540")
        XCTAssertFalse(unlocked.allowsAutomatedDownload, "no checksum => refuse unattended fetch")

        let fake = EngineRecipe(id: "l", displayName: "l", kind: .sourceBuild,
                                pinnedRef: "b4540", expectedSourceSHA256: "not-a-hash")
        XCTAssertFalse(fake.allowsAutomatedDownload)

        let good = EngineRecipe(id: "l", displayName: "l", kind: .sourceBuild,
                                pinnedRef: "b4540",
                                expectedSourceSHA256: String(repeating: "0f", count: 32))
        XCTAssertTrue(good.allowsAutomatedDownload)
    }

    func testLockedCheckoutNeverPullsFloatingBranch() {
        let r = EngineRecipe(id: "llama.cpp", displayName: "llama", kind: .sourceBuild,
                             upstreamURL: "https://github.com/ggml-org/llama.cpp.git",
                             pinnedRef: "b4540")
        let cmds = r.lockedCheckoutCommands(git: "/usr/bin/git", targetDir: "/tmp/src")
        XCTAssertEqual(cmds.count, 3)
        XCTAssertTrue(cmds.allSatisfy { !$0.contains("pull") }, "no floating git pull allowed")
        XCTAssertTrue(cmds.contains { $0.contains("checkout") && $0.contains("--detach") && $0.contains("b4540") })
        // An unlocked recipe must yield no commands (fail-closed).
        XCTAssertTrue(EngineRecipe(id: "x", displayName: "x", kind: .sourceBuild,
                                   upstreamURL: "u", pinnedRef: "main")
                        .lockedCheckoutCommands(git: "git", targetDir: "t").isEmpty)
    }

    /// Upstream tracking: clone and update both follow the remote default
    /// branch at build time, with no pinned commit anywhere in the commands.
    func testUpstreamLatestCommandsFollowDefaultBranchWithoutPin() {
        let bundled = EngineRegistry.recipe(id: "llama.cpp")!
        XCTAssertNil(bundled.pinnedRef, "llama.cpp bundled recipe must not be pinned")
        XCTAssertFalse(bundled.isVersionLocked)

        let r = EngineRecipe(id: "llama.cpp", displayName: "llama", kind: .sourceBuild,
                             upstreamURL: "https://github.com/ggml-org/llama.cpp.git",
                             pinnedRef: "b4540")
        let clone = r.upstreamLatestCloneCommands(git: "/usr/bin/git", targetDir: "/tmp/src")
        XCTAssertEqual(clone, [["/usr/bin/git", "clone", "--depth", "1",
                                "https://github.com/ggml-org/llama.cpp.git", "/tmp/src"]])
        let update = r.upstreamLatestUpdateCommands(git: "/usr/bin/git", targetDir: "/tmp/src")
        XCTAssertEqual(update.count, 2)
        XCTAssertTrue(update.allSatisfy { !$0.contains("pull") }, "no floating git pull")
        XCTAssertEqual(update[0], ["/usr/bin/git", "-C", "/tmp/src", "fetch",
                                   "--depth", "1", "origin", "HEAD"])
        XCTAssertEqual(update[1], ["/usr/bin/git", "-C", "/tmp/src", "reset",
                                   "--hard", "FETCH_HEAD"])
        XCTAssertFalse(clone.flatMap { $0 }.joined(separator: " ").contains("b4540"),
                       "a legacy pin is not honored")
        XCTAssertFalse(update.flatMap { $0 }.joined(separator: " ").contains("b4540"),
                       "a legacy pin is not honored")

        // No upstream URL => no commands (fail-closed instead of a broken clone).
        let noURL = EngineRecipe(id: "x", displayName: "x", kind: .sourceBuild)
        XCTAssertTrue(noURL.upstreamLatestCloneCommands(git: "git", targetDir: "t").isEmpty)
        XCTAssertTrue(noURL.upstreamLatestUpdateCommands(git: "git", targetDir: "t").isEmpty)
    }

    /// Exact-revision rebuild: clone/checkout target the recorded 40-hex commit
    /// with no floating ref; short SHAs, tags and branches yield no commands.
    func testExactRevisionCommandsTargetRecordedCommit() {
        let commit = String(repeating: "a", count: 40)
        let r = EngineRecipe(id: "llama.cpp", displayName: "llama", kind: .sourceBuild,
                             upstreamURL: "https://github.com/ggml-org/llama.cpp.git")
        let clone = r.exactRevisionCloneCommands(
            git: "/usr/bin/git", targetDir: "/tmp/src", revision: commit)
        XCTAssertEqual(clone.count, 3)
        XCTAssertEqual(clone[0], ["/usr/bin/git", "clone", "--depth", "1",
                                  "https://github.com/ggml-org/llama.cpp.git", "/tmp/src"])
        XCTAssertEqual(clone[1], ["/usr/bin/git", "-C", "/tmp/src", "fetch",
                                  "--depth", "1", "origin", commit])
        XCTAssertEqual(clone[2], ["/usr/bin/git", "-C", "/tmp/src", "checkout",
                                  "--detach", commit])
        XCTAssertTrue(clone.allSatisfy { !$0.contains("pull") }, "no floating git pull")
        let checkout = r.exactRevisionCheckoutCommands(
            git: "/usr/bin/git", targetDir: "/tmp/src", revision: commit)
        XCTAssertEqual(checkout.count, 3)
        XCTAssertEqual(checkout[0], ["/usr/bin/git", "-C", "/tmp/src", "fetch",
                                     "--depth", "1", "origin", commit])
        XCTAssertEqual(checkout[1], ["/usr/bin/git", "-C", "/tmp/src", "checkout",
                                     "--detach", "--force", commit])
        XCTAssertEqual(checkout[2], ["/usr/bin/git", "-C", "/tmp/src", "clean", "-fdx"],
                       "leftover local modifications and untracked files are discarded")

        XCTAssertTrue(EngineRecipe.isExactRevision(commit))
        for bad in ["b4540", "v1.2.3", "main", String(repeating: "z", count: 40), ""] {
            XCTAssertFalse(EngineRecipe.isExactRevision(bad), "\(bad) is not an exact commit")
            XCTAssertTrue(r.exactRevisionCloneCommands(
                git: "git", targetDir: "t", revision: bad).isEmpty)
            XCTAssertTrue(r.exactRevisionCheckoutCommands(
                git: "git", targetDir: "t", revision: bad).isEmpty)
        }
        // No upstream URL => no commands (fail-closed instead of a broken clone).
        let noURL = EngineRecipe(id: "x", displayName: "x", kind: .sourceBuild)
        XCTAssertTrue(noURL.exactRevisionCloneCommands(
            git: "git", targetDir: "t", revision: commit).isEmpty)
        XCTAssertTrue(noURL.exactRevisionCheckoutCommands(
            git: "git", targetDir: "t", revision: commit).isEmpty)
    }

    func testThreeDistinctStagesNeverCollapse() {
        let r = EngineRecipe(id: "llama.cpp", displayName: "llama", kind: .sourceBuild, pinnedRef: "b4540")
        // downloaded (source present, no binary)
        XCTAssertEqual(EngineRegistry.resolveStage(recipe: r, sourcePresentAtPinnedRef: true,
                     binaryPresent: false, driverAdapted: false, healthChecked: false), .downloaded)
        // built (binary present, not adapted)
        XCTAssertEqual(EngineRegistry.resolveStage(recipe: r, sourcePresentAtPinnedRef: true,
                     binaryPresent: true, driverAdapted: false, healthChecked: false), .built)
        // adapted (binary + driver + health)
        XCTAssertEqual(EngineRegistry.resolveStage(recipe: r, sourcePresentAtPinnedRef: true,
                     binaryPresent: true, driverAdapted: true, healthChecked: true), .adapted)
        // ordering proves the three are distinct, monotone states
        XCTAssertLessThan(EngineStage.downloaded, EngineStage.built)
        XCTAssertLessThan(EngineStage.built, EngineStage.adapted)
    }

    func testRegistryIsNotHardcodedToLlama_ExternalServersSelectable() {
        let ids = Set(EngineRegistry.bundledDefaults.map { $0.id })
        XCTAssertTrue(ids.contains("ollama"))
        XCTAssertTrue(ids.contains("lm-studio"))
        XCTAssertTrue(ids.contains("slang"))
        // external server stage: installed+health => adapted without any source build
        let ollama = EngineRegistry.recipe(id: "ollama")!
        XCTAssertEqual(EngineRegistry.resolveStage(recipe: ollama, sourcePresentAtPinnedRef: false,
                     binaryPresent: true, driverAdapted: true, healthChecked: true), .adapted)
    }

    func testManifestOverridesAndExtensibility() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("engine-recipes-\(UUID().uuidString).json")
        let extra = EngineRecipe(id: "future-engine", displayName: "Future", kind: .externalServer)
        try JSONEncoder().encode([extra]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let all = EngineRegistry.load(manifestURL: url)
        XCTAssertTrue(all.contains { $0.id == "future-engine" }, "new engine addable via manifest, no code change")
        XCTAssertTrue(all.contains { $0.id == "llama.cpp" }, "bundled defaults preserved")
    }

    func testCacheCleanupKeepsOnlyBinary() {
        let r = EngineRegistry.recipe(id: "llama.cpp")!
        let toRemove = r.cachePathsToRemoveAfterBuild
        XCTAssertTrue(toRemove.contains("build"))
        XCTAssertTrue(toRemove.contains("sources"))
        XCTAssertFalse(toRemove.contains("bin"), "installed binary directory must be retained")
    }

    /// Enforce "drop the cache after a build, keep only the binary" on disk: after a build the
    /// produced binary is relocated under bin/<id>/ and the source/build/staging
    /// caches are removed. An incomplete build (no binary) prunes NOTHING.
    func testPruneCacheKeepingBinaryRunsAndIsFailSafe() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("vericarry-engine-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        func touch(_ rel: String, _ bytes: [UInt8] = [1,2,3]) throws {
            let u = root.appendingPathComponent(rel)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(bytes).write(to: u)
        }
        let r = EngineRegistry.recipe(id: "llama.cpp")!   // producedBinaryRelPath = build/bin/llama-server

        // Fail-safe: caches exist but the binary was never produced -> nothing removed.
        try touch("sources/README")
        try touch("staging/draft")
        XCTAssertNil(try r.pruneCacheKeepingBinary(engineRoot: root, fm: fm))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("sources").path), "incomplete build must NOT prune")

        // Completed build: binary appears -> relocate it, then drop caches.
        let fake = [UInt8](0x7f..<0x84).map { UInt8($0) }
        try touch(r.producedBinaryRelPath!, fake)
        let retained = try r.pruneCacheKeepingBinary(engineRoot: root, fm: fm)
        XCTAssertNotNil(retained)
        XCTAssertEqual(retained!.lastPathComponent, "llama-server")
        XCTAssertTrue(fm.fileExists(atPath: retained!.path), "the one binary must survive")
        XCTAssertEqual(try Data(contentsOf: retained!), Data(fake), "binary bytes preserved")
        for cache in r.cachePathsToRemoveAfterBuild {
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(cache).path), "\(cache) must be deleted")
        }
        // Old in-place binary path is gone (moved, not copied-and-left).
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(r.producedBinaryRelPath!).path))
    }

    // MARK: - requirement② adoption endpoints (external servers)

    /// Selecting an external server must resolve to a concrete OpenAI-compatible
    /// endpoint, so the picker actually drives the runtime rather than being inert.
    func testExternalServersResolveConcreteAdoptEndpoint() {
        let byID = Dictionary(uniqueKeysWithValues: EngineRegistry.bundledDefaults.map { ($0.id, $0) })
        let ollama = EngineRegistry.adoptedEndpoint(for: byID["ollama"]!)
        XCTAssertEqual(ollama?.baseURL, "http://127.0.0.1:11434/v1")
        XCTAssertNotNil(ollama?.defaultModel, "ollama ships a default served model")

        let lm = EngineRegistry.adoptedEndpoint(for: byID["lm-studio"]!)
        XCTAssertEqual(lm?.baseURL, "http://127.0.0.1:1234/v1")
    }

    /// Source-build engines (llama.cpp) and the bundled native MLX runtime are NOT
    /// adopted over an endpoint — they must resolve to nil so a selection can never
    /// silently mis-route inference to a bogus local URL.
    func testSourceBuildAndNativeNeverAdoptOverEndpoint() {
        let byID = Dictionary(uniqueKeysWithValues: EngineRegistry.bundledDefaults.map { ($0.id, $0) })
        XCTAssertNil(EngineRegistry.adoptedEndpoint(for: byID["llama.cpp"]!),
                     "llama.cpp is source-built, never endpoint-adopted")
        XCTAssertNil(EngineRegistry.adoptedEndpoint(for: byID["mlx-native"]!),
                     "native MLX is in-process, not an external endpoint")
    }

    /// Adoption is fail-closed: an external server with no declared endpoint
    /// (SGLang has no fixed local port) resolves to nil until an operator supplies one.
    func testExternalServerWithoutEndpointIsFailClosed() {
        let byID = Dictionary(uniqueKeysWithValues: EngineRegistry.bundledDefaults.map { ($0.id, $0) })
        XCTAssertNil(EngineRegistry.adoptedEndpoint(for: byID["slang"]!),
                     "SGLang has no default endpoint; must not invent one")
    }

    /// An operator manifest can supply the missing endpoint, which then adopts.
    func testManifestSuppliesAdoptEndpoint() throws {
        let json = """
        [{"id":"slang","displayName":"SGLang","kind":"externalServer",
          "endpointBaseURL":"http://127.0.0.1:30000/v1","defaultModel":"glm-4"}]
        """
        let decoded = try JSONDecoder().decode([EngineRecipe].self, from: Data(json.utf8))
        let slang = decoded.first { $0.id == "slang" }!
        let ep = EngineRegistry.adoptedEndpoint(for: slang)
        XCTAssertEqual(ep?.baseURL, "http://127.0.0.1:30000/v1")
        XCTAssertEqual(ep?.defaultModel, "glm-4")
    }

    /// Backward compatibility: pre-existing manifests without the new optional
    /// keys still decode (endpoint absent => adoption fail-closed, not a crash).
    func testRecipeDecodesWithoutEndpointKeys() throws {
        let json = """
        [{"id":"ollama","displayName":"Ollama","kind":"externalServer",
          "serveCommand":["ollama","serve"]}]
        """
        let decoded = try JSONDecoder().decode([EngineRecipe].self, from: Data(json.utf8))
        XCTAssertNil(decoded.first?.endpointBaseURL)
        XCTAssertNil(EngineRegistry.adoptedEndpoint(for: decoded.first!))
    }
}
