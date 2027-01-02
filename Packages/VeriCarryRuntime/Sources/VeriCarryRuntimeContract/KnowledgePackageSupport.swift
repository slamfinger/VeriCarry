import Foundation
import VeriCarryKnowledgePackage
#if canImport(Security)
import Security
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// Shared vocabulary and small helpers for W2 (Publisher) and W3 (Importer).
///
/// The contract separations live here so no call site has to retype them:
///   - the 9 permission keys and the R5 defaults;
///   - `SOURCE_EDGE_SET` — the single definition of the 7 source edges that
///     need `derive` and carry taint;
///   - the package `node_type` ↔ local `note_revisions.kind` mapping (§3);
///   - the deterministic timestamp formats the wire format requires.
public enum KnowledgePackageContract {
    public static let specVersion = "vkpkg/0.1"

    /// The 9 permission keys of Package Spec §3.6, in the canonical order used
    /// in previews and error messages.
    public static let permissionKeys: [String] = [
        "discover", "read", "use", "cite", "derive",
        "redistribute", "commercial_use", "external_model_processing", "model_training"
    ]

    /// R5 defaults (Publication Contract §9): discovery/read/local use/citation
    /// on; derivation, redistribution, commercial use, external-model
    /// processing and training off.
    public static let defaultPermissions: [String: Bool] = [
        "discover": true,
        "read": true,
        "use": true,
        "cite": true,
        "derive": false,
        "redistribute": false,
        "commercial_use": false,
        "external_model_processing": false,
        "model_training": false
    ]

    /// Package Spec §3.2: the 7 source edges. G5/G6/G11 and taint propagation
    /// all read this one set instead of spelling their own subset.
    public static let sourceEdgeSet: Set<String> = [
        "derived_from", "supports", "qualifies", "depends_on",
        "applies_under", "exception_to", "supplements"
    ]

    /// Local `note_edges.kind` CHECK (schema v74). The package has three more
    /// relation kinds that P0 preserves in `kp_relations` only.
    public static let localEdgeKinds: Set<String> = [
        "part_of", "supports", "derived_from", "supersedes", "conflicts_with",
        "supplements", "same_topic", "qualifies"
    ]

    /// The package's 11 relation kinds (Package Spec §3.2).
    public static let packageRelationKinds: Set<String> = localEdgeKinds.union([
        "depends_on", "applies_under", "exception_to"
    ])

    /// Symmetric kinds the validator normalises to `from < to`.
    public static let symmetricKinds: Set<String> = [
        "conflicts_with", "supplements", "same_topic"
    ]

    /// Taint flags per permission (Import Contract I9b).
    public static let taintFlags: [(permission: String, flag: String)] = [
        ("external_model_processing", "no_external_model"),
        ("use", "no_use"),
        ("derive", "no_derive"),
        ("redistribute", "no_redistribute")
    ]

    public static let allTaintFlags: [String] = taintFlags.map(\.flag)

    /// Package `node_type` → local `note_revisions.kind` (Import Contract §3).
    public static func localKind(forPackageNodeType nodeType: String) -> String? {
        switch nodeType {
        case "topic": return "topic"
        case "fact", "observation": return "fact"
        case "conclusion", "rule": return "conclusion"
        case "explanation", "experience", "procedure": return "explanation"
        case "condition": return "condition"
        case "question": return "question"
        default: return nil
        }
    }

    /// Local kind → package `node_type` used when publishing/deriving. `digest`
    /// and `room_brief` are excluded by Publication Contract §3.
    public static func packageNodeType(forLocalKind kind: String) -> String? {
        switch kind {
        case "topic", "fact", "explanation", "conclusion", "condition", "question":
            return kind
        default:
            return nil
        }
    }

    public static func taintFlag(forPermission permission: String) -> String? {
        taintFlags.first { $0.permission == permission }?.flag
    }
}

/// RFC 3339 UTC stamps (`2027-01-02T17:40:46Z`) and `YYYY-MM-DD` dates the
/// package schema requires. Every call builds its formatter: `ISO8601DateFormatter`
/// is not thread-safe and import staging may run on different queues.
public enum KnowledgePackageTime {
    public static func stamp(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    public static func dateOnly(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// The date part of an RFC3339 stamp, or today's UTC date when the string
    /// is not a valid date/time. Evidence requires a `YYYY-MM-DD` value.
    public static func dateOnly(fromStamp stamp: String?) -> String {
        guard let stamp else { return dateOnly() }
        let prefix = String(stamp.prefix(10))
        let parts = prefix.split(separator: "-")
        if parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) {
            return prefix
        }
        return dateOnly()
    }
}

/// The on-disk layout of a local knowledge-package store
/// (`KNOWLEDGE_IMPORT_CONTRACT` I6 / Publication Contract §10).
public struct KnowledgePackagePaths: Sendable {
    public let root: URL

    public init(root: URL = ManagedPaths.knowledgeRoot) {
        self.root = root
    }

    public var staging: URL { root.appendingPathComponent("staging", isDirectory: true) }
    public var packages: URL { root.appendingPathComponent("packages", isDirectory: true) }
    public var published: URL { root.appendingPathComponent("published", isDirectory: true) }
    public var quarantine: URL { staging.appendingPathComponent("quarantine", isDirectory: true) }
    public var lockFile: URL { root.appendingPathComponent(".i6.lock") }
    public var publisherKeyFile: URL { root.appendingPathComponent("publisher-key.json") }

    public func packageDirectory(digest: String) -> URL {
        packages.appendingPathComponent(digest, isDirectory: true)
    }

    public func publishedPackageDirectory(packageId: String) -> URL {
        // package_id is `kp:<digest>`; a colon is invalid in Windows file names
        // and offers no value in a path, so only the digest segment is used.
        let segment = packageId.hasPrefix("kp:") ? String(packageId.dropFirst(3)) : packageId
        return published.appendingPathComponent(segment, isDirectory: true)
    }

    public func ensureRoot() throws {
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }
}

/// Cross-process exclusive lock for I6 (`~/.vericarry/knowledge/.i6.lock`).
///
/// POSIX uses `flock`; Windows opens the lock file with share mode 0 and retries
/// on a sharing violation. Either way the kernel releases the lock when the
/// process exits, so a crash never leaves a stale lock behind — which is what
/// makes the orphan-recovery scan safe to run only while holding this lock.
public final class KnowledgeFileLock {
    private let fd: Int32
    #if os(Windows)
    private let handle: HANDLE
    #endif

    private init(fd: Int32) { self.fd = fd }

    #if os(Windows)
    private init(handle: HANDLE) { self.fd = -1; self.handle = handle }
    #endif

    deinit { closeLock() }

    public static func withExclusiveLock<T>(at url: URL, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = try acquire(at: url)
        defer { lock.closeLock() }
        return try body()
    }

    private static func acquire(at url: URL) throws -> KnowledgeFileLock {
        #if os(Windows)
        let path = url.path
        while true {
            let handle = path.withCString(encodedAs: UTF16.self) { widePath in
                CreateFileW(
                    widePath, DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE), 0, nil,
                    DWORD(OPEN_ALWAYS), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
            }
            if let handle, handle != INVALID_HANDLE_VALUE {
                return KnowledgeFileLock(handle: handle)
            }
            let error = GetLastError()
            if error == DWORD(ERROR_SHARING_VIOLATION) || error == DWORD(ERROR_ACCESS_DENIED) {
                Sleep(10)
                continue
            }
            throw KnowledgePackageOperationError(
                code: "KP-STRUCT-001",
                detail: "cannot open I6 lock \(url.lastPathComponent) (win32 \(error))")
        }
        #else
        let fd = url.path.withCString { open($0, O_CREAT | O_RDWR, 0o600) }
        guard fd >= 0 else {
            throw KnowledgePackageOperationError(
                code: "KP-STRUCT-001",
                detail: "cannot open I6 lock \(url.lastPathComponent): errno \(errno)")
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            let code = errno
            close(fd)
            throw KnowledgePackageOperationError(
                code: "KP-STRUCT-001",
                detail: "cannot lock I6: errno \(code)")
        }
        return KnowledgeFileLock(fd: fd)
        #endif
    }

    private func closeLock() {
        #if os(Windows)
        if handle != INVALID_HANDLE_VALUE { _ = CloseHandle(handle) }
        #else
        if fd >= 0 {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        #endif
    }
}

/// File-system durability helpers for the two-phase I6 staging order:
/// files first, then nested directories bottom-up, then the parent directory.
enum KnowledgeFileDurability {
    static func fsyncFile(_ url: URL) throws {
        #if os(Windows)
        let handle = FileHandle(forReadingAtPath: url.path)
        try handle?.synchronize()
        try handle?.close()
        #else
        let fd = url.path.withCString { open($0, O_RDONLY) }
        guard fd >= 0 else {
            throw KnowledgePackageOperationError(
                code: "KP-STRUCT-001", detail: "cannot open \(url.lastPathComponent) for fsync")
        }
        defer { close(fd) }
        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            throw KnowledgePackageOperationError(
                code: "KP-STRUCT-001", detail: "fsync failed for \(url.lastPathComponent): errno \(errno)")
        }
        #endif
    }

    static func fsyncDirectory(_ url: URL) throws {
        #if os(Windows)
        // Windows has no directory fsync; the rename is still atomic on the
        // same volume and the DB commit is the durability point.
        return
        #else
        let fd = url.path.withCString { open($0, O_RDONLY) }
        guard fd >= 0 else {
            throw KnowledgePackageOperationError(
                code: "KP-STRUCT-001", detail: "cannot open directory \(url.lastPathComponent) for fsync")
        }
        defer { close(fd) }
        while fsync(fd) != 0 {
            if errno == EINTR { continue }
            throw KnowledgePackageOperationError(
                code: "KP-STRUCT-001", detail: "fsync failed for directory \(url.lastPathComponent): errno \(errno)")
        }
        #endif
    }

    /// fsync every directory from the deepest child up to and including `root`.
    static func fsyncTreeBottomUp(under root: URL) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])
        else { return }
        var directories: [URL] = []
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                directories.append(url)
            }
        }
        // Deepest first: sort by path component count descending.
        directories.sort { $0.pathComponents.count > $1.pathComponents.count }
        for directory in directories where directory != root {
            try fsyncDirectory(directory)
        }
        try fsyncDirectory(root)
    }
}

/// Errors surfaced by Publisher/Importer. `code` is the contract `KP-*` code
/// where one exists (`KP-STRUCT-*`, `KP-INTEGRITY-*`, `KP-SIG-*`,
/// `KP-SCHEMA-*`, `KP-POLICY-*`, `KP-DERIVE-EXPAND`).
public struct KnowledgePackageOperationError: Error, Equatable, CustomStringConvertible {
    public let code: String
    public let detail: String

    public init(code: String, detail: String = "") {
        self.code = code
        self.detail = detail
    }

    public var description: String {
        detail.isEmpty ? code : "\(code): \(detail)"
    }
}

/// Local publisher identity for P0. The Ed25519 seed lives in
/// `<knowledge-root>/publisher-key.json` (0600). One key per instance gives a
/// stable `package_lineage_id` across releases; native key rotation is P1+.
public struct KnowledgePublisherIdentity: Equatable, Sendable {
    public let seed: Data
    public let keyPair: KPEd25519.KeyPair
    public let displayName: String

    public init(seed: Data, displayName: String) throws {
        self.seed = seed
        self.keyPair = try KPEd25519.KeyPair(seed: seed)
        self.displayName = displayName
    }

    public var keyID: String { keyPair.keyID }
    public var publicKeyBase64: String { keyPair.publicKeyBase64 }

    private struct Stored: Codable {
        var seed: String
        var display_name: String?
    }

    public static func loadOrCreate(
        at url: URL, displayName: String = "VeriCarry Local Publisher"
    ) throws -> KnowledgePublisherIdentity {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            guard let stored = try? JSONDecoder().decode(Stored.self, from: data),
                  let seed = Data(base64Encoded: stored.seed), seed.count == 32
            else {
                throw KnowledgePackageOperationError(
                    code: "KP-SIG-001",
                    detail: "publisher key file is unreadable; refusing to replace it")
            }
            return try KnowledgePublisherIdentity(
                seed: seed, displayName: stored.display_name ?? displayName)
        }
        var seed = Data(count: 32)
        let status = seed.withUnsafeMutableBytes { bytes -> Int32 in
            guard let base = bytes.baseAddress else { return -1 }
            #if canImport(Security)
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, base)
            #else
            for i in 0..<bytes.count { base.assumingMemoryBound(to: UInt8.self)[i] = UInt8.random(in: 0...255) }
            return 0
            #endif
        }
        #if canImport(Security)
        guard status == errSecSuccess else {
            throw KnowledgePackageOperationError(code: "KP-SIG-001", detail: "RNG failed")
        }
        #else
        guard status == 0 else {
            throw KnowledgePackageOperationError(code: "KP-SIG-001", detail: "RNG failed")
        }
        #endif
        let identity = try KnowledgePublisherIdentity(seed: seed, displayName: displayName)
        let stored = Stored(seed: seed.base64EncodedString(), display_name: displayName)
        let data = try JSONEncoder().encode(stored)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return identity
    }
}

extension ESISDatabase {
    func kpCanonicalString(_ value: JSONValue) -> String {
        CanonicalJSON.encode(value)
    }

    /// Parse a locally stored JSON string (keywords/applicability/permissions)
    /// into the package `JSONValue` model. On malformed input returns nil so the
    /// caller can fail closed instead of silently treating it as empty.
    static func kpJSONValue(fromLocalString text: String?) -> JSONValue? {
        guard let text, !text.isEmpty, let data = text.data(using: .utf8) else { return nil }
        if let value = try? StrictJSON.parse(data, requireObject: false) {
            return value
        }
        return nil
    }

    func kpJSONString(from value: JSONValue) -> String {
        CanonicalJSON.encode(value)
    }

    func kpStringArray(_ value: JSONValue?) -> [String] {
        (value?.arrayValue ?? []).compactMap(\.stringValue)
    }
}
