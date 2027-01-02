import Foundation
import CSQLite

/// Carrier tables hold history, not mutable state. Triggers stop ordinary
/// UPDATE/DELETE; the authorizer additionally denies ALTER/DROP and any
/// UPDATE/DELETE that would remain after a trigger is dropped, so the
/// append-only guarantee does not depend on a trigger still being present.
private let vericarryCarrierProtectedTables: Set<String> = [
    "is_objects",
    "is_index_entries",
    "is_dependency_entries",
    "topic_chains",
    "topic_aliases",
    "topic_segments",
    "topic_events",
    "topic_deltas",
    "topic_assignments",
]

func vericarryCarrierAuthorizer(
    _ userData: UnsafeMutableRawPointer?,
    _ action: Int32,
    _ arg1: UnsafePointer<CChar>?,
    _ arg2: UnsafePointer<CChar>?,
    _ dbName: UnsafePointer<CChar>?,
    _ trigger: UnsafePointer<CChar>?
) -> Int32 {
    let table: String?
    switch action {
    case SQLITE_ALTER_TABLE:
        // arg1 is the database name, arg2 the table name.
        table = arg2.map { String(cString: $0) }
    case SQLITE_DROP_TABLE, SQLITE_UPDATE, SQLITE_DELETE:
        // arg1 is the table name.
        table = arg1.map { String(cString: $0) }
    default:
        return SQLITE_OK
    }
    guard let table, vericarryCarrierProtectedTables.contains(table) else {
        return SQLITE_OK
    }
    return SQLITE_DENY
}

/// Authoritative ES/IS persistence for VeriCarry, backed by the system SQLite3.
///
/// Execution State is the continuation authority. Information Space is the
/// information side of the same system: source-derived content, computation
/// results, and settled reusable results, carried by this database so a later
/// execution period can verify and reuse them.
///
/// Carrier invariants (v8):
///   * content-addressed objects: `object_id = SHA256(bytes)`, written once,
///     verified on read;
///   * append-only identities (`is_index_entries`) and dependency revisions
///     (`is_dependency_entries`);
///   * source/version/digest, settlement validity, and dependency state;
///   * fail-closed migration: an unreadable database is never recreated.
///
/// External work files and model weights are still referenced by
/// `root_id + relative path`; the carrier stores settled information objects,
/// not a filesystem mirror. It stores and verifies; it does not interpret
/// semantics or decide continuation.
///
/// All schema creation and migration run inside explicit transactions; opening a
/// file that is not a valid database fails closed rather than silently
/// recreating it.
public final class ESISDatabase {

    public enum DatabaseError: Error, Equatable {
        case cannotOpen(String)
        case notADatabase(String)
        case sql(String)
        /// The registered locator has changed since its last settled digest.
        case staleExternalSource(rootID: String, relativePath: String)
        /// The source cannot be reached at this call. This is transient and
        /// never causes a dependency revision or settlement-validity transition.
        case sourceUnavailable(rootID: String, relativePath: String)
        /// POSIX read/open failures that mean the source cannot be reached now.
        /// The index-only reader maps these to the per-call sourceUnavailable result.
        case sourceReadUnavailable(path: String, code: Int32)
        /// Legacy internal spelling retained for compatibility with older readers.
        /// Current errno classification treats ENOENT/ENOTDIR as call-scoped
        /// sourceReadUnavailable, not as a persistent deletion or validity event.
        case sourceGone(path: String)
        /// A descriptor's bytes or read-stability metadata changed during a read.
        /// Callers that can safely replay the complete read may retry a bounded number of times.
        case sourceChangedWhileBeingRead(path: String)
        /// The source messages for a turn changed after a digest job captured them.
        /// The caller must discard that generated digest and requeue the current source.
        case staleTurnDigestSource(sessionID: String, turnIndex: Int)
        /// The locator for this root is currently unavailable: identity flags not adopted, device/inode changed,
        /// file system cannot provide a persistent inode, or no path locator at all.
        ///
        /// It is **single-point suspicion, not storage failure** — so the retrieval side can accordingly downgrade this root
        /// to "do not participate in this retrieval", while other roots proceed normally (R-17①); the write/scan side
        /// still propagates errors, fail-closed direction unchanged. SQLite-layer errors do not take this path —
        /// those are storage failures and must not be masked by downgrade.
        case rootLocatorUnusable(rootID: String, detail: String)
        case contractVersionMismatch(String)
        case migrationMismatch(String)
        case invalidExecutionLifecycle(String)
        /// SQLite API execution failure. Preserves primary and extended result
        /// codes (including BUSY/LOCKED, I/O, and extended constraint codes) so
        /// callers can classify without parsing localized message strings.
        case executionFailure(primary: Int32, extended: Int32, message: String)

        /// Payload-bearing spelling for logs. `localizedDescription` bridges this enum
        /// to `"DatabaseError error N"` and drops every associated value, so a
        /// post-mortem cannot tell which statement failed or with what result codes.
        /// That spelling is the only thing the turn's failure line carries.
        public var diagnostic: String {
            switch self {
            case .cannotOpen(let detail): "cannotOpen: \(detail)"
            case .notADatabase(let detail): "notADatabase: \(detail)"
            case .sql(let detail): "sql: \(detail)"
            case .staleExternalSource(let rootID, let path):
                "staleExternalSource: \(rootID)/\(path)"
            case .sourceUnavailable(let rootID, let path):
                "sourceUnavailable: \(rootID)/\(path)"
            case .sourceReadUnavailable(let path, let code):
                "sourceReadUnavailable: \(path) errno=\(code)"
            case .sourceGone(let path): "sourceGone: \(path)"
            case .sourceChangedWhileBeingRead(let path):
                "sourceChangedWhileBeingRead: \(path)"
            case .staleTurnDigestSource(let sessionID, let turnIndex):
                "staleTurnDigestSource: \(sessionID)#\(turnIndex)"
            case .rootLocatorUnusable(let rootID, let detail):
                "rootLocatorUnusable: \(rootID) \(detail)"
            case .contractVersionMismatch(let detail):
                "contractVersionMismatch: \(detail)"
            case .migrationMismatch(let detail): "migrationMismatch: \(detail)"
            case .invalidExecutionLifecycle(let detail):
                "invalidExecutionLifecycle: \(detail)"
            case .executionFailure(let primary, let extended, let message):
                "executionFailure(\(primary)/\(extended)): \(message)"
            }
        }
    }

    struct RootDirectoryIdentity: Equatable, Sendable {
        let device: Int64
        let inode: Int64
    }

    /// All first-party local Agent clients share one durable owner namespace.
    public static let ownerNamespace = "owner"

    private static let validExecutionLifecycles: Set<String> = ["active", "saved", "restored", "discarded"]

    static func isValidExecutionLifecycle(_ value: String) -> Bool {
        validExecutionLifecycles.contains(value)
    }

    let handle: OpaquePointer
    private let url: URL
    private let readOnly: Bool
    private let closeLock = NSLock()
    private var handleIsClosed = false
    private var handleIsRetired = false
    /// `ensureRoomSchema` has already run on this connection. See that function's comments.
    var roomSchemaReady = false

    /// One-shot hook that mutates the root file between the identity proof and the
    /// content verification, so the same-inode read path can be exercised.
    var beforeRootFileVerificationForTesting: (() -> Void)?
    /// Inject a carrier failure at the root-identity content-proof boundary.
    var beforeRootIdentityProofForTesting: (() throws -> Void)?
    /// Inject a carrier failure while validating a cached demand result.
    var beforeDemandCacheObjectReadForTesting: ((String) throws -> Void)?
    /// Replace the path after enumeration but before removal reconciliation.
    var afterRootEnumerationForTesting: (() -> Void)?
    /// Replace the root after all scan reads but immediately before transaction commit.
    var beforeRootScanCommitForTesting: (() -> Void)?
    // Deterministic barrier for the room-rebuild read/replace concurrency test.
    var beforeRoomRebuildWriteForTesting: (() -> Void)?
    /// Pause after a retry batch has been fetched but before one row is processed.
    var beforeSpaceAssignmentRetryAttemptForTesting: ((String, Int) -> Void)?
    /// Interleave correction after assignment fails but before retry intent is recorded.
    var beforeSpaceAssignmentFailureRecordForTesting: ((String, Int) -> Void)?
    /// Fail the next assignment INSERT while applying its first parameter binding.
    var beforeSpaceAssignmentInsertBindingsForTesting: (() -> Void)?
    /// Deterministic failure injection for room-axis error propagation tests.
    var beforeSpaceAxisLookupForTesting: ((String) throws -> Void)?
    var beforeMergeSpaceAbsorbedCountForTesting: (() throws -> Void)?
    /// One-shot barrier that parks a read between validity check and answer, so the
    /// answered-demand race can be exercised.
    var beforeAnsweredDemandTransactionForTesting: (() -> Void)?
    /// Simulate a same-inode/different-device root replacement without mounting a test volume.
    var rootDirectoryIdentityProbeForTesting: ((String) throws -> RootDirectoryIdentity)?
    /// Cancels the current task at the next InformationLoop SQLite row boundary.
    var beforeInformationScanRowForTesting: (() -> Void)?
    /// Install a deterministic SQLite authorizer failure immediately before rollback.
    var beforeRollbackForTesting: ((OpaquePointer) -> Void)?

    /// NOFOLLOW must judge the leaf, not the symlink aliases macOS uses for
    /// /var and /tmp, so resolve the parent only and keep the original leaf.
    private static func canonicalLeafPath(for url: URL) -> String {
        let parent = url.deletingLastPathComponent()
        guard let resolved = LibC.realpath(parent.path) else { return url.path }
        return URL(fileURLWithPath: resolved, isDirectory: true)
            .appendingPathComponent(url.lastPathComponent).path
    }

    /// How often `integrity_check` runs over the whole database when opening an existing store.
    ///
    /// `integrity_check` must walk every page of the store. A 700 MB live database
    /// takes 1.9 s per check; with per-request connection opening, each conversation round
    /// incurs `db=1719ms` (`[PERF] prepare` reading). Default remains `.everyOpen`: contract tests
    /// pin "lock contention at open must be visible" on this behavior. Production processes explicitly select
    /// `.memoized` — the same full check runs at most once per TTL per store path; other
    /// opens still perform a page-1 probe (`sqlite_master`), so non-database files still fail immediately.
    public enum OpenIntegrityPolicy: Sendable, Equatable {
        case everyOpen
        case memoized(ttl: TimeInterval)
    }

    private final class OpenIntegrityMemo: @unchecked Sendable {
        private let lock = NSLock()
        private var verifiedAt: [String: Date] = [:]

        func isFresh(_ path: String, ttl: TimeInterval, now: Date = Date()) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard let at = verifiedAt[path] else { return false }
            return now.timeIntervalSince(at) < ttl
        }

        func record(_ path: String, now: Date = Date()) {
            lock.lock()
            defer { lock.unlock() }
            verifiedAt[path] = now
        }
    }

    private static let openIntegrityMemo = OpenIntegrityMemo()
    /// Set once at product process start; the default preserves the per-open full check contract tests rely on.
    public static var openIntegrityPolicy: OpenIntegrityPolicy = .everyOpen

    /// Open (and optionally create) the database at `url`, applying PRAGMAs.
    ///
    /// `busyTimeoutMS` exists only for testing: contract tests need to produce genuine SQLITE_BUSY (lock held by
    /// another connection); a default of 5000 would make each test case wait five seconds for nothing. The production path always uses the default.
    public init(
        url: URL, createIfNeeded: Bool = true, readOnly: Bool = false,
        busyTimeoutMS: Int32 = 5000
    ) throws {
        self.url = url
        self.readOnly = readOnly
        guard !(readOnly && createIfNeeded) else {
            throw DatabaseError.cannotOpen("read-only open cannot create a database")
        }
        // First-run ordering: ensure the parent directory exists before opening.
        // sqlite3_open does NOT create intermediate directories.
        if createIfNeeded {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        // NOFOLLOW judges the database leaf, not macOS aliases such as /var and
        // /tmp. Resolve the parent only and keep the original leaf name.
        let accessFlag = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        var flags: Int32 = accessFlag | SQLITE_OPEN_NOFOLLOW
        if createIfNeeded { flags |= SQLITE_OPEN_CREATE }
        let leafPath = Self.canonicalLeafPath(for: url)
        // `SQLITE_OPEN_NOFOLLOW` is a unix-VFS flag: the Windows VFS accepts it
        // and follows the link anyway. Judge the leaf here so both platforms
        // refuse the same open.
        var leafInfo = FileStat()
        if leafPath.withCString({ LibC.lstat($0, &leafInfo) }) == 0,
           (leafInfo.st_mode & LibC.fileTypeMask) == LibC.symbolicLinkMode {
            throw DatabaseError.cannotOpen(
                "database leaf is a symbolic link: \(url.lastPathComponent)")
        }
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(leafPath, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let db { sqlite3_close_v2(db) }
            throw DatabaseError.cannotOpen(msg)
        }
        self.handle = db
        // Install the busy handler before the first contended statement:
        // opening a WAL database whose last connection just closed triggers
        // recovery, and a concurrent opener contends on that recovery.
        try rawExec( "PRAGMA busy_timeout = \(busyTimeoutMS);")
        // Fail closed if an existing file is not a usable database. integrity_check
        // is read-only and preserves execution failures separately from corruption.
        // Under `.memoized` a recent full verdict is reused (see OpenIntegrityPolicy);
        // the cheap page-1 probe still runs so a non-database never opens.
        if Self.shouldRunFullIntegrityCheck(atPath: leafPath) {
            switch Self.integrityOutcome(handle) {
            case .ok:
                break
            case .corrupted(let detail):
                throw DatabaseError.notADatabase(
                    "integrity_check failed for \(url.lastPathComponent): \(detail)")
            case .executionError(let primary, let extended, let message):
                throw DatabaseError.executionFailure(
                    primary: primary, extended: extended, message: message)
            }
            Self.openIntegrityMemo.record(leafPath)
        } else {
            try Self.probeSchemaReadable(handle, url: url)
        }
        if readOnly {
            // Diagnostics must not switch journal mode or write the store.
            try rawExec( "PRAGMA foreign_keys = ON;")
            try rawExec( "PRAGMA query_only = ON;")
        } else {
            try Self.applyPragmas(handle)
        }
        Self.installCarrierAuthorizer(handle)
    }

    /// Explicit close and deinitialization share one serialized, one-shot close.
    /// Keep the handle retryable if SQLite reports that closing did not succeed.
    private func closeHandleIfNeeded() {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !handleIsClosed else { return }
        if sqlite3_close_v2(handle) == SQLITE_OK {
            handleIsClosed = true
        }
    }

    func ensureHandleOpen() throws {
        closeLock.lock()
        let unavailable = handleIsClosed || handleIsRetired
        closeLock.unlock()
        guard !unavailable else {
            throw DatabaseError.sql("database connection is closed")
        }
    }

    /// A failed rollback makes the transaction state unknowable to callers.
    /// Mark the connection unusable before attempting close; deinit can retry
    /// sqlite3_close_v2 if SQLite still has outstanding statements.
    func retireHandleAfterRollback() {
        closeLock.lock()
        defer { closeLock.unlock() }
        handleIsRetired = true
        guard !handleIsClosed else { return }
        if sqlite3_close_v2(handle) == SQLITE_OK {
            handleIsClosed = true
        }
    }

    public func close() { closeHandleIfNeeded() }
    deinit { closeHandleIfNeeded() }

    /// Identity of the database file at `url` (device + inode as the file
    /// system reports them). A generation swap (`isrefine finish`) renames a
    /// new file onto the live path: afterwards the path resolves to a
    /// different identity while a connection opened earlier still points at
    /// the old inode (now the backup). A long-lived holder compares this
    /// identity before reusing a cached handle and reopens when it moved.
    public static func storeFileIdentity(at url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let device = attrs[.systemNumber] as? NSNumber,
              let inode = attrs[.systemFileNumber] as? NSNumber else { return nil }
        return "\(device.stringValue):\(inode.stringValue)"
    }

    public static func probeWritable(
        at url: URL, busyTimeoutMS: Int32 = 250
    ) -> (ok: Bool, detail: String) {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        let openResult = sqlite3_open_v2(canonicalLeafPath(for: url), &db, flags, nil)
        guard openResult == SQLITE_OK, let db else {
            let detail = db.map { String(cString: sqlite3_errmsg($0)) }
                ?? "SQLite open failed with code \(openResult)"
            if let db { sqlite3_close_v2(db) }
            return (false, "write probe open failed: \(detail)")
        }
        defer { sqlite3_close_v2(db) }

        if sqlite3_db_readonly(db, "main") != 0 {
            return (false, "database is read-only")
        }
        _ = sqlite3_busy_timeout(db, busyTimeoutMS)
        do {
            try rawExec(db, "BEGIN IMMEDIATE;")
            try rawExec(db, "ROLLBACK;")
            return (true, "write lock acquired and rolled back")
        } catch {
            return (false, "write lock probe failed: \(error)")
        }
    }

    private static func applyPragmas(_ db: OpaquePointer) throws {
        for sql in [
            "PRAGMA foreign_keys = ON;",
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = FULL;"
        ] { try rawExec(db, sql) }
    }

    private static func installCarrierAuthorizer(_ db: OpaquePointer) {
        // Failure here is not fatal: the SQL triggers remain the primary guard.
        _ = sqlite3_set_authorizer(db, vericarryCarrierAuthorizer, nil)
    }

    static func rawExec(_ db: OpaquePointer, _ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let m = err.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(err)
            throw sqliteFailure(db, resultCode: rc, message: m)
        }
    }

    static func sqliteFailure(
        _ db: OpaquePointer, resultCode: Int32? = nil, message: String? = nil
    ) -> DatabaseError {
        let reportedExtended = sqlite3_extended_errcode(db)
        let reportedCode = resultCode ?? reportedExtended
        let primary = reportedCode & 0xff
        let extended = reportedExtended == SQLITE_OK ? reportedCode : reportedExtended
        let detail = message ?? String(cString: sqlite3_errmsg(db))
        return .executionFailure(primary: primary, extended: extended, message: detail)
    }

    private enum IntegrityOutcome {
        case ok
        /// Diagnostic rows: the file is not a database, or integrity_check
        /// reported problems — the corruption path.
        case corrupted(String)
        /// The statement could not execute (e.g. SQLITE_BUSY /
        /// SQLITE_LOCKED). An execution condition, never a corruption
        /// verdict; the SQLite result codes travel with it.
        case executionError(primary: Int32, extended: Int32, message: String)
    }

    private static func shouldRunFullIntegrityCheck(atPath path: String) -> Bool {
        switch openIntegrityPolicy {
        case .everyOpen:
            return true
        case .memoized(let ttl):
            return !openIntegrityMemo.isFresh(path, ttl: ttl)
        }
    }

    /// Page-1 probe: a file that is not a database fails here, without waiting for a business statement
    /// to hit it. The cost is one schema read, not a whole-database traversal.
    private static func probeSchemaReadable(_ db: OpaquePointer, url: URL) throws {
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(db, "SELECT count(*) FROM sqlite_master;", -1, &stmt, nil)
        guard prepareRC == SQLITE_OK else {
            let primary = sqlite3_errcode(db)
            let message = String(cString: sqlite3_errmsg(db))
            if primary == SQLITE_NOTADB || primary == SQLITE_CORRUPT {
                throw DatabaseError.notADatabase(
                    "not a readable database for \(url.lastPathComponent): \(message)")
            }
            throw DatabaseError.executionFailure(
                primary: primary, extended: sqlite3_extended_errcode(db), message: message)
        }
        defer { sqlite3_finalize(stmt) }
        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_ROW || stepRC == SQLITE_DONE else {
            let primary = sqlite3_errcode(db)
            let message = String(cString: sqlite3_errmsg(db))
            if primary == SQLITE_NOTADB || primary == SQLITE_CORRUPT {
                throw DatabaseError.notADatabase(
                    "not a readable database for \(url.lastPathComponent): \(message)")
            }
            throw DatabaseError.executionFailure(
                primary: primary, extended: sqlite3_extended_errcode(db), message: message)
        }
    }

    private static func integrityOutcome(_ db: OpaquePointer) -> IntegrityOutcome {
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &stmt, nil)
        guard prepareRC == SQLITE_OK else {
            let primary = sqlite3_errcode(db)
            let message = String(cString: sqlite3_errmsg(db))
            if primary == SQLITE_NOTADB {
                return .corrupted(message)
            }
            return .executionError(
                primary: primary, extended: sqlite3_extended_errcode(db), message: message)
        }
        defer { sqlite3_finalize(stmt) }
        var messages: [String] = []
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                messages.append(
                    sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "")
                continue
            }
            if stepRC == SQLITE_DONE { break }

            let primary = sqlite3_errcode(db)
            let message = String(cString: sqlite3_errmsg(db))
            if primary == SQLITE_NOTADB {
                return .corrupted(message)
            }
            return .executionError(
                primary: primary, extended: sqlite3_extended_errcode(db), message: message)
        }
        guard !messages.isEmpty else {
            return .corrupted("integrity_check returned no rows")
        }
        return messages == ["ok"] ? .ok : .corrupted(messages.joined(separator: "\n"))
    }

    /// Corruption is a negative integrity verdict; an SQLite execution failure
    /// is not. Preserve the latter's result codes through this throwing API so
    /// callers never mistake BUSY/LOCKED/I/O conditions for damaged storage.
    public func integrityCheck() throws -> Bool {
        try ensureHandleOpen()
        switch Self.integrityOutcome(handle) {
        case .ok:
            return true
        case .corrupted(_):
            return false
        case .executionError(let primary, let extended, let message):
            throw DatabaseError.executionFailure(
                primary: primary, extended: extended, message: message)
        }
    }

    // MARK: - Migrations

    /// Highest applied schema version, or 0 if none.
    public func schemaVersion() throws -> Int {
        // Only a missing migration table identifies a fresh database. A prepare
        // or step error on an existing schema must never downgrade it to v0.
        do {
            let table = try prepare("""
            SELECT 1 FROM sqlite_master
            WHERE type='table' AND name='schema_migrations' LIMIT 1;
            """)
            defer { sqlite3_finalize(table) }
            guard try stepRowOrDone(table) else { return 0 }
        }

        let stmt = try prepare("SELECT MAX(version) FROM schema_migrations;")
        defer { sqlite3_finalize(stmt) }
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql("schemaVersion: MAX(version) returned no row")
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Serialises migration across every connection in this process. Two
    /// openers used to be prevented by main-actor serialisation of the request
    /// path; once that path runs off-main they race v1 (CREATE TABLE / INSERT
    /// into schema_migrations collide) and one opener degrades to no-IS.
    /// A second process on the same file is not a supported topology.
    private static let migrationLock = NSLock()

    /// Freelist size (pages) above which `runMigrations` vacuums the store.
    /// 400 pages (~1.6 MB): shortening the query column frees 783 pages in
    /// practice, while a 2000-page threshold would never trigger.
    public static let vacuumFreelistThreshold = 400

    /// Freed pages currently on the freelist. Cheap read: callers that skip
    /// `runMigrations` on an already-migrated store use it to notice when the
    /// maintenance pass is due again.
    public func freelistCount() throws -> Int {
        let stmt = try prepare("PRAGMA freelist_count;")
        defer { sqlite3_finalize(stmt) }
        return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// Bring a store to the current schema. A fresh store is built in one shot
    /// from `currentSchemaV69`; an existing head store is a no-op (maintenance
    /// only). Idempotent. Pre-baseline stores are refused, not upgraded.
    public func runMigrations() throws {
        ESISDatabase.migrationLock.lock()
        defer { ESISDatabase.migrationLock.unlock() }
        // Owner ruling 2026-12-27: only the local store exists (already at the
        // head) and there are no external pre-baseline stores to upgrade. The
        // historical 1–69 gate ladder is retired; a brand-new store is built in
        // one shot from the captured current schema. A store that is behind the
        // head but non-empty cannot be upgraded by this build and fails loud.
        var incoming = try schemaVersion()
        if incoming == 0 {
            try createCurrentSchemaV69()
            incoming = 69
        }
        // The upgrades this build carries are the steps it authored: 69 → 70
        // (IS refinement layer) → 71 (knowledge structure) → 72 (versioned
        // knowledge, attributable evidence and incremental dispositions).
        // Everything older stays refused.
        if incoming == 69, Self.currentSchemaVersion >= 70 {
            try applyRefinementSchemaV70()
            incoming = 70
        }
        if incoming == 70, Self.currentSchemaVersion >= 71 {
            try applyRefinementKnowledgeSchemaV71()
            incoming = 71
        }
        if incoming == 71, Self.currentSchemaVersion >= 72 {
            try applyRefinementVersionsSchemaV72()
            incoming = 72
        }
        if incoming == 72, Self.currentSchemaVersion >= 73 {
            try applyRefinementInboxSchemaV73()
            incoming = 73
        }
        if incoming == 73, Self.currentSchemaVersion >= 74 {
            try applyKnowledgeStructureSchemaV74()
            incoming = 74
        }
        if incoming == 74, Self.currentSchemaVersion >= 75 {
            try applySourceGuardSchemaV75()
            incoming = 75
        }
        if incoming == 75, Self.currentSchemaVersion >= 76 {
            try applyKnowledgePackageSchemaV76()
            incoming = 76
        }
        if incoming < Self.currentSchemaVersion {
            // A policy refusal, not a SQL fault: the store is intact but this
            // build does not carry the pre-baseline upgrade path.
            throw DatabaseError.migrationMismatch(
                "database at schema \(incoming) predates the one-shot v69 baseline; "
                + "this build creates fresh stores only and cannot upgrade a pre-baseline store")
        }

        // A store that is *ahead* of the declared head is not a bug — it is the
        // older binary meeting a newer file. Rollbacks are routine, and the
        // newer tables are ones the older binary never reads. Failing here makes
        // every turn answer 503 information_space_unavailable. Serve what this
        // binary knows; the columns it needs are still there. Decide this before
        // any maintenance: an older binary must not rewrite (VACUUM) a newer
        // store it only partially understands.
        let head = try schemaVersion()
        if head > Self.currentSchemaVersion {
            FileHandle.standardError.write(Data(
                ("[ESIS] migration head \(head) is ahead of declared "
                 + "\(Self.currentSchemaVersion); serving the older shape\n")
                    .utf8))
            return
        }

        // Freed pages are not returned to the filesystem automatically, so the freelist
        // can grow large; check its size on open and VACUUM above a threshold.
        //
        // The trigger must be actual freelist state, not a one-time migration step:
        // VACUUM can fail when another connection holds the database, and the
        // migration may already have committed. Failure must not block launch;
        // retry on the next open.
        let freedPages = try freelistCount()
        // Below `vacuumFreelistThreshold` a full rewrite is not worth it.
        // Diagnostics open read-only: they must neither rewrite the store nor
        // leave a maintenance verdict behind.
        if freedPages > Self.vacuumFreelistThreshold, !readOnly {
            do {
                try Self.vacuumViaMaintenance(at: url)
                clearVacuumFailure()
            } catch {
                recordVacuumFailure(freedPages: freedPages, error: "\(error)")
            }
        }

        // A store that is *behind* the declared head is an authoring bug: a gate
        // was written but never reached, and every later request would read a
        // shape the code does not expect. Keep that loud.
        guard head == Self.currentSchemaVersion else {
            throw DatabaseError.sql(
                "migration head \(head) != declared \(Self.currentSchemaVersion)")
        }
    }

    /// The version `runMigrations` brings a store to.
    public static let currentSchemaVersion = 76

    public var lastVacuumFailure: String? {
        guard let data = try? Data(contentsOf: maintenanceURL),
            let raw = try? JSONSerialization.jsonObject(with: data),
            let object = raw as? [String: Any],
            let reason = object["reason"] as? String
        else { return nil }
        let at = object["at"] as? String ?? "unknown time"
        let pages = object["freedPages"] as? Int ?? 0
        return "\(at) VACUUM failed, \(pages) pages unreclaimed: \(reason)"
    }

    /// Sits next to the store it describes, so a copy of the directory keeps
    /// the diagnosis with the data.
    private var maintenanceURL: URL {
        url.deletingLastPathComponent().appendingPathComponent("vericarry.maintenance.json")
    }

    /// VACUUM cannot run on the product connection: its SQLITE_OPEN_NOFOLLOW
    /// hardening makes the system SQLite's vacuum temp open fail with
    /// CANTOPEN(14). A short-lived maintenance connection without NOFOLLOW
    /// carries only this statement; product connections keep the hardening.
    /// Lock contention still reports BUSY and retries at the next open.
    private static func vacuumViaMaintenance(at url: URL) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(
            canonicalLeafPath(for: url), &db,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil
        )
        guard rc == SQLITE_OK, let db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let db { sqlite3_close_v2(db) }
            throw DatabaseError.cannotOpen(msg)
        }
        defer { sqlite3_close_v2(db) }
        try rawExec(db, "PRAGMA busy_timeout = 5000;")
        try rawExec(db, "VACUUM;")
    }

    private func recordVacuumFailure(freedPages: Int, error: String) {
        let payload: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()),
            "freedPages": freedPages,
            "reason": error,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.sortedKeys])
        else { return }
        try? data.write(to: maintenanceURL, options: .atomic)
    }

    private func clearVacuumFailure() {
        try? FileManager.default.removeItem(at: maintenanceURL)
    }

    func columnExists(_ table: String, _ column: String) throws -> Bool {
        let stmt = try prepare("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        while try stepRowOrDone(stmt) {
            if let c = sqlite3_column_text(stmt, 1), String(cString: c) == column {
                return true
            }
        }
        return false
    }

    /// Table presence check for external auxiliary tables (e.g. `space_turns`):
    /// a fresh database lacks them, but status and room maintenance must still work.
    func tableExists(_ table: String) throws -> Bool {
        let stmt = try prepare("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        return try stepRowOrDone(stmt)
    }
}
