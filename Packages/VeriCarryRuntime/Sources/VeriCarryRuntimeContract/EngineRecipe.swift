import Foundation

/// Extensible external-engine build / adopt registry.
///
/// Deliberately NOT hardcoded to llama.cpp: every engine declares a *recipe* as
/// data (a locked manifest entry), so adding another macOS engine — ollama, LM
/// Studio, slang, or future servers — is a new manifest entry, not a code change.
///
/// Three DISTINCT lifecycle states are modelled explicitly, because the plan
/// requires them to never be collapsed:
///   • `.downloaded`  — source/archive fetched AND checksum-verified
///   • `.built`       — compiled and a binary produced
///   • `.adapted`     — VeriCarry wired a driver and health-checked the binary
/// A successful download is NOT a successful build, and neither means VeriCarry can
/// actually use the engine yet.
public enum EngineStage: Int, Comparable, Sendable {
    case absent = 0
    case downloaded = 1
    case built = 2
    case adapted = 3

    public static func < (lhs: EngineStage, rhs: EngineStage) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum EngineKind: String, Codable, Sendable {
    /// Fetched and compiled by VeriCarry from a recipe (e.g. llama.cpp).
    case sourceBuild
    /// A user-installed local server VeriCarry can adopt at runtime (ollama / LM Studio / slang).
    case externalServer
    /// The bundled Native MLX runtime — no external binary at all.
    case nativeRuntime
}

/// A single engine recipe. Decodes from the on-disk manifest so refs /
/// checksums live with operator-verified data, never baked into source.
public struct EngineRecipe: Codable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let kind: EngineKind
    /// Origin to clone / fetch from. Required only for `.sourceBuild`.
    public let upstreamURL: String?
    /// Optional pinned tag or commit. Empty/nil means the recipe tracks upstream
    /// latest; llama.cpp's installer always follows upstream latest and ignores
    /// a legacy pin. A floating branch is not allowed: `isVersionLocked`
    /// rejects anything that is not an immutable ref.
    public let pinnedRef: String?
    /// SHA256 of the pinned archive. `nil` (or empty) disables unattended
    /// download fail-closed — the operator must pin a verified value first.
    public let expectedSourceSHA256: String?
    /// Binary path relative to the build tree (e.g. `build/bin/llama-server`).
    public let producedBinaryRelPath: String?
    /// Default command template for launching an adopted external server when
    /// the adoption supplies no launch command.
    public let serveCommand: [String]?
    /// OpenAI-compatible base URL VeriCarry routes to when ADOPTING an external
    /// server (ollama / LM Studio / slang). `nil` means VeriCarry has no concrete
    /// endpoint to connect to for this recipe, so adoption is fail-closed and the
    /// operator must supply one via the manifest. Optional so pre-existing
    /// manifests (without this key) still decode.
    public let endpointBaseURL: String?
    /// Default model id the adopted server is expected to serve, if any.
    public let defaultModel: String?

    public init(id: String, displayName: String, kind: EngineKind,
                upstreamURL: String? = nil, pinnedRef: String? = nil,
                expectedSourceSHA256: String? = nil, producedBinaryRelPath: String? = nil,
                serveCommand: [String]? = nil, endpointBaseURL: String? = nil,
                defaultModel: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.upstreamURL = upstreamURL
        self.pinnedRef = pinnedRef
        self.expectedSourceSHA256 = expectedSourceSHA256
        self.producedBinaryRelPath = producedBinaryRelPath
        self.serveCommand = serveCommand
        self.endpointBaseURL = endpointBaseURL
        self.defaultModel = defaultModel
    }

    /// An immutable ref is a full commit SHA (40 hex) or a release tag (starts
    /// with `b`+digits, llama.cpp style, or an explicit `v`-tag). Branch names
    /// such as `master`/`main`/`develop` are NOT locked and are rejected.
    public var isVersionLocked: Bool {
        guard let ref = pinnedRef?.trimmingCharacters(in: .whitespaces), !ref.isEmpty else { return false }
        let floating: Set<String> = ["main", "master", "develop", "HEAD", "stable"]
        if floating.contains(ref.lowercased()) { return false }
        if ref.count == 40, ref.allSatisfy({ $0.isHexDigit }) { return true }   // commit SHA
        if ref.hasPrefix("v") || ref.hasPrefix("b") {
            let tail = ref.dropFirst()
            return !tail.isEmpty && tail.allSatisfy { $0.isNumber || $0 == "." || $0 == "-" }
        }
        return ref.contains(".") // dot-separated version tags (e.g. 1.2.3)
    }

    /// Auto-download is fail-closed unless a real checksum is pinned. We never
    /// invent a hash: absent value => refuse unattended fetch.
    public var allowsAutomatedDownload: Bool {
        guard let sum = expectedSourceSHA256?.trimmingCharacters(in: .whitespaces), !sum.isEmpty else { return false }
        return sum.count == 64 && sum.allSatisfy { $0.isHexDigit }
    }

    /// Git commands to obtain the pinned ref WITHOUT a floating `git pull`.
    /// Clone (depth-1) then fetch+checkout the exact immutable ref.
    public func lockedCheckoutCommands(git: String, targetDir: String) -> [([String])] {
        guard let url = upstreamURL, let ref = pinnedRef, isVersionLocked else { return [] }
        return [
            [git, "clone", "--depth", "1", url, targetDir],
            [git, "-C", targetDir, "fetch", "--depth", "1", "origin", ref],
            [git, "-C", targetDir, "checkout", "--detach", ref],
        ]
    }

    /// Git commands to obtain the newest upstream default-branch HEAD. Unlike
    /// `lockedCheckoutCommands`, nothing is pinned: the clone follows whatever
    /// the upstream default branch points at when the build runs.
    public func upstreamLatestCloneCommands(git: String, targetDir: String) -> [[String]] {
        guard let url = upstreamURL?.trimmingCharacters(in: .whitespaces), !url.isEmpty else { return [] }
        return [[git, "clone", "--depth", "1", url, targetDir]]
    }

    /// Git commands to advance an existing checkout to the newest upstream
    /// default-branch commit. `fetch origin HEAD` resolves the remote's default
    /// branch tip; `reset --hard FETCH_HEAD` moves attached or detached HEAD
    /// onto it without a floating `git pull`.
    public func upstreamLatestUpdateCommands(git: String, targetDir: String) -> [[String]] {
        guard let url = upstreamURL?.trimmingCharacters(in: .whitespaces), !url.isEmpty else { return [] }
        return [
            [git, "-C", targetDir, "fetch", "--depth", "1", "origin", "HEAD"],
            [git, "-C", targetDir, "reset", "--hard", "FETCH_HEAD"],
        ]
    }

    /// A full 40-hex commit SHA is an exact revision that can be rebuilt from
    /// the exact recorded source revision. (Source identity is not a claim of
    /// byte-identical binaries: compiler, SDK and build flags also shape the
    /// artifact.) Tags and branch names are rejected: "Rebuild Exact Revision"
    /// must land on the recorded commit, not on whatever a moving ref says.
    public static func isExactRevision(_ revision: String?) -> Bool {
        guard let rev = revision?.trimmingCharacters(in: .whitespaces), rev.count == 40 else {
            return false
        }
        return rev.allSatisfy { $0.isHexDigit }
    }

    /// Git commands to obtain an EXACT recorded commit (clone, fetch the SHA,
    /// detach). Companion to `upstreamLatestCloneCommands`: latest follows the
    /// upstream tip, exact revision reproduces the recorded build.
    public func exactRevisionCloneCommands(
        git: String, targetDir: String, revision: String
    ) -> [[String]] {
        guard let url = upstreamURL?.trimmingCharacters(in: .whitespaces), !url.isEmpty,
              Self.isExactRevision(revision) else { return [] }
        let rev = revision.trimmingCharacters(in: .whitespaces)
        return [
            [git, "clone", "--depth", "1", url, targetDir],
            [git, "-C", targetDir, "fetch", "--depth", "1", "origin", rev],
            [git, "-C", targetDir, "checkout", "--detach", rev],
        ]
    }

    /// Git commands to move an existing checkout onto an EXACT recorded commit
    /// (fetch the SHA, force-detach, clean). Never `git pull`: the target is the
    /// recorded commit, not a floating ref.
    ///
    /// `--force` discards local modifications that would block the switch, and
    /// `clean -fdx` removes untracked/ignored leftovers from an earlier build,
    /// so the exact revision builds from that commit's tree only. The managed
    /// source directory is a cache (pruned after a successful build), so there
    /// is no operator state here to preserve.
    public func exactRevisionCheckoutCommands(
        git: String, targetDir: String, revision: String
    ) -> [[String]] {
        guard let url = upstreamURL?.trimmingCharacters(in: .whitespaces), !url.isEmpty,
              Self.isExactRevision(revision) else { return [] }
        let rev = revision.trimmingCharacters(in: .whitespaces)
        return [
            [git, "-C", targetDir, "fetch", "--depth", "1", "origin", rev],
            [git, "-C", targetDir, "checkout", "--detach", "--force", rev],
            [git, "-C", targetDir, "clean", "-fdx"],
        ]
    }

    /// Relative paths to REMOVE after a successful build, keeping only the
    /// installed binary.
    public var cachePathsToRemoveAfterBuild: [String] { ["sources", "build", "staging"] }

    /// Retained-binary location under the engine root after pruning.
    public var retainedBinaryRelPath: String {
        let name = producedBinaryRelPath.map { ($0 as NSString).lastPathComponent } ?? id
        return "bin/\(id)/\(name)"
    }

    /// Keep the binary and drop the rest: relocate the freshly built binary to a
    /// stable `bin/<id>/` path, THEN delete the source/build/staging caches.
    ///
    /// Pure with respect to app state and driven only by an injected FileManager,
    /// so it is unit-testable against a temp directory without running a real
    /// toolchain. Fail-safe by construction: if the produced binary is not yet on
    /// disk (build incomplete), NOTHING is removed and `nil` is returned, so a
    /// partial build can never be pruned into an unrecoverable state.
    @discardableResult
    public func pruneCacheKeepingBinary(engineRoot: URL, fm: FileManager = .default) throws -> URL? {
        guard kind == .sourceBuild, let rel = producedBinaryRelPath, !rel.isEmpty else { return nil }
        let built = engineRoot.appendingPathComponent(rel, isDirectory: false)
        guard fm.fileExists(atPath: built.path) else { return nil }   // incomplete -> keep everything

        let retained = engineRoot.appendingPathComponent(retainedBinaryRelPath, isDirectory: false)
        try fm.createDirectory(at: retained.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        // Move (copy+remove for cross-device safety) the single binary we keep.
        if fm.fileExists(atPath: retained.path) { try? fm.removeItem(at: retained) }
        do { try fm.moveItem(at: built, to: retained) }
        catch {
            try fm.copyItem(at: built, to: retained)
            try fm.removeItem(at: built)
        }

        // Only now drop the caches, never the retained binary.
        for sub in cachePathsToRemoveAfterBuild {
            let url = engineRoot.appendingPathComponent(sub, isDirectory: true)
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        }
        return retained
    }
}

/// Loads and resolves recipes. The first bundled, verified recipe is llama.cpp;
/// external servers are adoptable entries with no source build.
public enum EngineRegistry {
    public static let manifestName = "engine-recipes.json"

    /// Bundled defaults. llama.cpp tracks upstream latest (no pin) and ships
    /// WITHOUT a fabricated checksum, so unattended download stays fail-closed
    /// until an operator supplies `expectedSourceSHA256` via the manifest.
    public static var bundledDefaults: [EngineRecipe] {
        [
            EngineRecipe(id: "mlx-native", displayName: "Native MLX（内置）", kind: .nativeRuntime),
            EngineRecipe(id: "llama.cpp", displayName: "llama.cpp",
                         kind: .sourceBuild,
                         upstreamURL: "https://github.com/ggml-org/llama.cpp.git",
                         pinnedRef: nil,             // nil = follow upstream latest
                         producedBinaryRelPath: "build/bin/llama-server"),
            EngineRecipe(id: "ollama", displayName: "Ollama", kind: .externalServer,
                         serveCommand: ["ollama", "serve"],
                         endpointBaseURL: "http://127.0.0.1:11434/v1",
                         defaultModel: "qwen2.5-coder:7b"),
            EngineRecipe(id: "lm-studio", displayName: "LM Studio", kind: .externalServer,
                         endpointBaseURL: "http://127.0.0.1:1234/v1"),
            // SGLang has no fixed local port/endpoint by default: adoption is
            // fail-closed until an operator manifest supplies endpointBaseURL.
            EngineRecipe(id: "slang", displayName: "SGLang", kind: .externalServer),
        ]
    }

    /// Merge bundled defaults with an operator manifest (manifest entries win by id).
    public static func load(manifestURL: URL) -> [EngineRecipe] {
        var byID = Dictionary(uniqueKeysWithValues: bundledDefaults.map { ($0.id, $0) })
        if let data = try? Data(contentsOf: manifestURL),
           let decoded = try? JSONDecoder().decode([EngineRecipe].self, from: data) {
            for r in decoded { byID[r.id] = r }
        }
        return byID.values.sorted { $0.id < $1.id }
    }

    public static func recipe(id: String, manifestURL: URL? = nil) -> EngineRecipe? {
        let all = manifestURL.map(load(manifestURL:)) ?? bundledDefaults
        return all.first { $0.id == id }
    }

    /// The concrete OpenAI-compatible connection VeriCarry uses when ADOPTING an
    /// external server. Non-`nil` ONLY for `.externalServer` recipes that declare
    /// an endpoint. Source-build engines (llama.cpp) and the bundled native MLX
    /// runtime are never "adopted over an endpoint", so they resolve to `nil` —
    /// this deliberately prevents a selection from silently mis-routing inference.
    /// Adoption is fail-closed: a `.externalServer` with no endpoint (e.g. SGLang
    /// until an operator manifest supplies one) resolves to `nil`.
    public struct AdoptedEndpoint: Equatable, Sendable {
        public let baseURL: String
        public let defaultModel: String?
    }

    public static func adoptedEndpoint(for recipe: EngineRecipe) -> AdoptedEndpoint? {
        guard recipe.kind == .externalServer,
              let url = recipe.endpointBaseURL?.trimmingCharacters(in: .whitespaces),
              !url.isEmpty else {
            return nil
        }
        return AdoptedEndpoint(baseURL: url, defaultModel: recipe.defaultModel)
    }

    /// Resolve the current lifecycle stage from on-disk evidence. Kept pure so it
    /// is unit-testable without running real downloads/builds.
    public static func resolveStage(recipe: EngineRecipe,
                                    sourcePresentAtPinnedRef: Bool,
                                    binaryPresent: Bool,
                                    driverAdapted: Bool,
                                    healthChecked: Bool) -> EngineStage {
        switch recipe.kind {
        case .nativeRuntime:
            return driverAdapted ? .adapted : .built
        case .externalServer:
            if binaryPresent && driverAdapted && healthChecked { return .adapted }
            if binaryPresent { return .built }   // server installed & reachable
            return .absent
        case .sourceBuild:
            if binaryPresent && driverAdapted && healthChecked { return .adapted }
            if binaryPresent { return .built }
            if sourcePresentAtPinnedRef { return .downloaded }
            return .absent
        }
    }
}
