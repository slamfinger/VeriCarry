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

    static let v1 = """
    CREATE TABLE schema_migrations(version INTEGER PRIMARY KEY, applied_at TEXT NOT NULL, checksum TEXT);
    CREATE TABLE roots(root_id TEXT PRIMARY KEY, category TEXT NOT NULL, display_name TEXT,
                       locator_type TEXT, status TEXT NOT NULL DEFAULT 'present',
                       created_at TEXT, last_scanned_at TEXT);
    CREATE TABLE external_files(file_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       root_id TEXT NOT NULL REFERENCES roots(root_id) ON DELETE CASCADE,
                       relative_path TEXT NOT NULL, kind TEXT, size INTEGER, modified_at TEXT,
                       content_digest TEXT, indexed_at TEXT, last_seen_at TEXT, status TEXT,
                       UNIQUE(root_id, relative_path));
    CREATE TABLE agent_sessions(session_id TEXT PRIMARY KEY, adapter_id TEXT,
                       source_root_id TEXT REFERENCES roots(root_id), parent_session_id TEXT,
                       source_cursor TEXT, metadata_digest TEXT, sync_status TEXT, created_at TEXT);
    CREATE TABLE execution_states(state_id TEXT PRIMARY KEY, parent_id TEXT, model_identity TEXT,
                       position INTEGER, continuation_id TEXT, anchor TEXT, lifecycle TEXT, created_at TEXT);
    CREATE TABLE settlements(settlement_id TEXT PRIMARY KEY, state_id TEXT REFERENCES execution_states(state_id),
                       schema_version TEXT, payload BLOB, payload_digest TEXT, signature TEXT,
                       contract_version TEXT, settled_at TEXT, validation_status TEXT);
    CREATE TABLE settlement_bindings(binding_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       settlement_id TEXT REFERENCES settlements(settlement_id) ON DELETE CASCADE,
                       name TEXT, value_digest TEXT, source_root_id TEXT, source_file_id INTEGER);
    CREATE TABLE dependency_edges(edge_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       from_settlement TEXT, to_settlement TEXT, kind TEXT);
    CREATE TABLE migration_receipts(receipt_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       source_kind TEXT, source_digest TEXT, result TEXT,
                       rows_imported INTEGER, completed_at TEXT);
    CREATE TABLE install_receipts(receipt_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       step_id TEXT, recipe_id TEXT, revision TEXT, output_digest TEXT,
                       status TEXT, started_at TEXT, finished_at TEXT, error_class TEXT);
    CREATE TABLE bootstrap_runs(run_id INTEGER PRIMARY KEY AUTOINCREMENT,
                       step_id TEXT, status TEXT, fingerprint TEXT, detail TEXT, at TEXT);
    """

    /// v2 is purely additive: it lets the live execution graph (ES) round-trip
    /// through SQLite as the authoritative read/write store, without touching the
    /// settlement (IS) tables owned by the native gate. checkpoint state_id carries
    /// no FK so reconciling states can never cascade into settlements.
    static let v2 = """
    ALTER TABLE execution_states ADD COLUMN next_input TEXT;
    ALTER TABLE execution_states ADD COLUMN prefix_json TEXT;
    ALTER TABLE execution_states ADD COLUMN checkpoint_ids_json TEXT;
    CREATE TABLE checkpoints(checkpoint_id TEXT PRIMARY KEY, state_id TEXT, model_identity TEXT,
                       position INTEGER, continuation_id TEXT, next_input TEXT, anchor TEXT,
                       prefix_json TEXT, created_at TEXT, checksum TEXT);
    """

    /// v3 is purely additive: it gives each settlement a per-row validity flag so
    /// the Information Space can express LOCAL dynamic invalidation. When an
    /// external work file (or its transitive dependency closure) changes, only the
    /// affected settlements flip to 'invalid'; unrelated valid results are kept.
    /// It never rewrites a settlement payload and stores no external file bytes —
    /// validity is metadata only, distinct from the native gate's validation_status.
    static let v3 = """
    ALTER TABLE settlements ADD COLUMN validity TEXT NOT NULL DEFAULT 'valid';
    ALTER TABLE settlements ADD COLUMN invalidated_at TEXT;
    CREATE INDEX idx_settlements_validity ON settlements(validity);
    """

    /// v8 is the Information-Space physical carrier adopted from the Lab
    /// database-carrier replication design. It adds the content-addressed object
    /// store, append-only identity index, and dependency revision ledger, then
    /// links each existing IS table to an object instead of keeping inline bytes.
    /// The legacy inline columns stay (NOT NULL) but become empty for addressed
    /// rows, so old readers fail closed rather than silently reading stale
    /// copies.
    static let v8Tables = """
    CREATE TABLE IF NOT EXISTS is_objects(
        object_id TEXT PRIMARY KEY,
        byte_size INTEGER NOT NULL,
        content BLOB NOT NULL,
        created_order INTEGER NOT NULL UNIQUE,
        created_at TEXT NOT NULL,
        CHECK(length(object_id)=64),
        CHECK(object_id=lower(object_id)),
        CHECK(byte_size>=0),
        CHECK(byte_size=length(content)),
        CHECK(created_order>0)
    );
    CREATE TABLE IF NOT EXISTS is_index_entries(
        append_order INTEGER PRIMARY KEY AUTOINCREMENT,
        srs_identity TEXT NOT NULL,
        record_object TEXT NOT NULL REFERENCES is_objects(object_id),
        recorded_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS is_dependency_entries(
        append_order INTEGER PRIMARY KEY AUTOINCREMENT,
        dependency_id TEXT NOT NULL,
        content_address TEXT NOT NULL REFERENCES is_objects(object_id),
        revision INTEGER NOT NULL CHECK(revision>0),
        reason TEXT NOT NULL,
        recorded_at TEXT NOT NULL
    );
    CREATE TRIGGER IF NOT EXISTS is_objects_append_only_update
        BEFORE UPDATE ON is_objects BEGIN
            SELECT RAISE(ABORT, 'is_objects is write-once');
        END;
    CREATE TRIGGER IF NOT EXISTS is_objects_append_only_delete
        BEFORE DELETE ON is_objects BEGIN
            SELECT RAISE(ABORT, 'is_objects is write-once');
        END;
    CREATE TRIGGER IF NOT EXISTS is_index_entries_append_only_update
        BEFORE UPDATE ON is_index_entries BEGIN
            SELECT RAISE(ABORT, 'is_index_entries is append-only');
        END;
    CREATE TRIGGER IF NOT EXISTS is_index_entries_append_only_delete
        BEFORE DELETE ON is_index_entries BEGIN
            SELECT RAISE(ABORT, 'is_index_entries is append-only');
        END;
    CREATE TRIGGER IF NOT EXISTS is_dependency_entries_append_only_update
        BEFORE UPDATE ON is_dependency_entries BEGIN
            SELECT RAISE(ABORT, 'is_dependency_entries is append-only');
        END;
    CREATE TRIGGER IF NOT EXISTS is_dependency_entries_append_only_delete
        BEFORE DELETE ON is_dependency_entries BEGIN
            SELECT RAISE(ABORT, 'is_dependency_entries is append-only');
        END;
    """

    /// Columns that attach existing IS rows to objects. Guarded individually so
    /// re-running v8 after a partial repair never tries to add them twice.
    static let v8Columns: [(table: String, column: String, sql: String)] = [
        ("file_contents", "object_id",
         "ALTER TABLE file_contents ADD COLUMN object_id TEXT REFERENCES is_objects(object_id);"),
        ("chat_messages", "content_object_id",
         "ALTER TABLE chat_messages ADD COLUMN content_object_id TEXT REFERENCES is_objects(object_id);"),
        ("retrieval_settlements", "result_object_id",
         "ALTER TABLE retrieval_settlements ADD COLUMN result_object_id TEXT REFERENCES is_objects(object_id);"),
        ("settlements", "payload_object_id",
         "ALTER TABLE settlements ADD COLUMN payload_object_id TEXT REFERENCES is_objects(object_id);"),
    ]

    static let v8Indexes = """
    CREATE INDEX IF NOT EXISTS idx_is_objects_created ON is_objects(created_order);
    CREATE INDEX IF NOT EXISTS idx_is_index_identity ON is_index_entries(srs_identity, append_order);
    CREATE INDEX IF NOT EXISTS idx_is_dependency_current
        ON is_dependency_entries(dependency_id, append_order);
    CREATE INDEX IF NOT EXISTS idx_file_contents_object ON file_contents(object_id);
    CREATE INDEX IF NOT EXISTS idx_chat_messages_object ON chat_messages(content_object_id);
    CREATE INDEX IF NOT EXISTS idx_retrieval_settlements_object ON retrieval_settlements(result_object_id);
    CREATE INDEX IF NOT EXISTS idx_settlements_object ON settlements(payload_object_id);
    """

    /// Rebuildable search projection. The objects remain authoritative in
    /// \`is_objects\`; only payloads referenced by settlements, summaries, or
    /// retrieval settlements are included in trigram postings.
    static let settledObjectFTSSchemaV43 = """
    DROP TRIGGER IF EXISTS is_objects_fts_ai;
    DROP TRIGGER IF EXISTS is_fts_settlements_ai;
    DROP TRIGGER IF EXISTS is_fts_settlements_au;
    DROP TRIGGER IF EXISTS is_fts_summaries_ai;
    DROP TRIGGER IF EXISTS is_fts_retrieval_ai;
    DROP TRIGGER IF EXISTS is_fts_retrieval_au;
    DROP TABLE IF EXISTS is_objects_fts;
    DROP TABLE IF EXISTS is_search_indexed;
    CREATE VIRTUAL TABLE is_objects_fts USING fts5(
        content,
        content='is_objects',
        content_rowid='rowid',
        tokenize='trigram'
    );
    CREATE TABLE is_search_indexed(
        object_rowid INTEGER PRIMARY KEY,
        object_id TEXT NOT NULL
    );
    INSERT INTO is_objects_fts(rowid, content)
    SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
    WHERE o.object_id IN (
        SELECT payload_object_id FROM settlements
         WHERE payload_object_id IS NOT NULL
        UNION SELECT summary_object_id FROM settlement_summaries
        UNION SELECT result_object_id FROM retrieval_settlements
         WHERE result_object_id IS NOT NULL
    );
    INSERT INTO is_search_indexed(object_rowid, object_id)
    SELECT rowid, object_id FROM is_objects
    WHERE object_id IN (
        SELECT payload_object_id FROM settlements
         WHERE payload_object_id IS NOT NULL
        UNION SELECT summary_object_id FROM settlement_summaries
        UNION SELECT result_object_id FROM retrieval_settlements
         WHERE result_object_id IS NOT NULL
    );
    CREATE TRIGGER IF NOT EXISTS is_fts_settlements_ai
    AFTER INSERT ON settlements BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.payload_object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.payload_object_id;
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_settlements_au
    AFTER UPDATE OF payload_object_id ON settlements BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.payload_object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.payload_object_id;
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_summaries_ai
    AFTER INSERT ON settlement_summaries BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.summary_object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.summary_object_id;
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_retrieval_ai
    AFTER INSERT ON retrieval_settlements BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.result_object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.result_object_id;
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_retrieval_au
    AFTER UPDATE OF result_object_id ON retrieval_settlements BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.result_object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.result_object_id;
    END;
    """;

    /// Project judgments are included in the search projection.
    ///
    /// Judgments (brief / contract / status / window …) are also information; once written into project_notes,
    /// they must be findable via is_search. Only the projection is registered here;
    /// the objects and judgments themselves are not rewritten. Existing entries are backfilled once;
    /// new entries are automatically registered by triggers — registration must not depend on callers remembering to do it.
    static let projectNoteSearchProjectionV59 = """
    INSERT INTO is_objects_fts(rowid, content)
    SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
    JOIN project_notes p ON p.object_id = o.object_id
    WHERE NOT EXISTS (
        SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
    INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
    SELECT o.rowid, o.object_id FROM is_objects o
    JOIN project_notes p ON p.object_id = o.object_id;
    CREATE TRIGGER IF NOT EXISTS is_fts_notes_ai
    AFTER INSERT ON project_notes BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.object_id = new.object_id
           AND NOT EXISTS (SELECT 1 FROM is_search_indexed s WHERE s.object_rowid = o.rowid);
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.object_id;
    END;
    """

    /// Bounded external-content source: FTS5 rebuild can only see rows registered
    /// in is_search_indexed. The view makes the projection boundary structural.
    /// Retrieval settlements are search-result echoes and never register here.
    static let settledObjectFTSSchema = """
    DROP TRIGGER IF EXISTS is_objects_fts_ai;
    DROP TRIGGER IF EXISTS is_fts_search_indexed_ai;
    DROP TRIGGER IF EXISTS is_fts_settlements_ai;
    DROP TRIGGER IF EXISTS is_fts_settlements_au;
    DROP TRIGGER IF EXISTS is_fts_summaries_ai;
    DROP TRIGGER IF EXISTS is_fts_summaries_au;
    DROP TRIGGER IF EXISTS is_fts_retrieval_ai;
    DROP TRIGGER IF EXISTS is_fts_retrieval_au;
    DROP TABLE IF EXISTS is_objects_fts;
    DROP VIEW IF EXISTS is_searchable_objects;
    DROP TABLE IF EXISTS is_search_indexed;

    CREATE TABLE is_search_indexed(
        object_rowid INTEGER PRIMARY KEY,
        object_id TEXT NOT NULL
    );
    INSERT INTO is_search_indexed(object_rowid, object_id)
    SELECT o.rowid, o.object_id FROM is_objects o
    WHERE o.object_id IN (
        SELECT payload_object_id FROM settlements
         WHERE payload_object_id IS NOT NULL
           AND ifnull(validation_status,'') <> 'IS_RETRIEVAL'
        UNION SELECT summary_object_id FROM settlement_summaries
    );

    CREATE VIEW is_searchable_objects AS
    SELECT o.rowid AS object_rowid, CAST(o.content AS TEXT) AS content
    FROM is_search_indexed s
    JOIN is_objects o ON o.rowid = s.object_rowid;

    CREATE VIRTUAL TABLE is_objects_fts USING fts5(
        content,
        content='is_searchable_objects',
        content_rowid='object_rowid',
        tokenize='trigram'
    );
    INSERT INTO is_objects_fts(rowid, content)
    SELECT object_rowid, content FROM is_searchable_objects;

    -- Registering an object is the single event that adds FTS postings.
    -- The map row is present before FTS writes, so the external-content view
    -- can serve it immediately and later rebuilds observe the same projection.
    CREATE TRIGGER IF NOT EXISTS is_fts_search_indexed_ai
    AFTER INSERT ON is_search_indexed BEGIN
        INSERT INTO is_objects_fts(rowid, content)
        SELECT o.rowid, CAST(o.content AS TEXT) FROM is_objects o
         WHERE o.rowid = new.object_rowid;
    END;

    CREATE TRIGGER IF NOT EXISTS is_fts_settlements_ai
    AFTER INSERT ON settlements BEGIN
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.payload_object_id
           AND ifnull(new.validation_status,'') <> 'IS_RETRIEVAL';
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_settlements_au
    AFTER UPDATE OF payload_object_id ON settlements BEGIN
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.payload_object_id
           AND ifnull(new.validation_status,'') <> 'IS_RETRIEVAL';
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_summaries_ai
    AFTER INSERT ON settlement_summaries BEGIN
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.summary_object_id;
    END;
    CREATE TRIGGER IF NOT EXISTS is_fts_summaries_au
    AFTER UPDATE OF summary_object_id ON settlement_summaries BEGIN
        INSERT OR IGNORE INTO is_search_indexed(object_rowid, object_id)
        SELECT o.rowid, o.object_id FROM is_objects o
         WHERE o.object_id = new.summary_object_id;
    END;

    """;

    /// v9 is the Execution/Information loop itself: an Execution State defines a
    /// demand, the Information Space settles what that demand resolves to, and an
    /// advancement records the child ES that consumed it. The tables are additive;
    /// `retrieval_settlements` gains only the two columns the bridge needs (whether
    /// chat was part of the input, and the bridged settlement id).
    static let v9 = """
    CREATE TABLE IF NOT EXISTS information_demands(
        demand_id TEXT PRIMARY KEY,
        state_id TEXT,
        session_id TEXT,
        continuation_point TEXT NOT NULL,
        query TEXT NOT NULL,
        required_item_ids_json TEXT NOT NULL,
        pending_obligations_json TEXT NOT NULL,
        continuation_conditions_json TEXT NOT NULL,
        input_digest TEXT NOT NULL,
        retrieval_demand_id TEXT,
        retrieval_settlement_id TEXT,
        state TEXT NOT NULL,
        created_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS information_advancements(
        advancement_id TEXT PRIMARY KEY,
        demand_id TEXT NOT NULL,
        state_id TEXT NOT NULL,
        settlement_id TEXT NOT NULL,
        retrieval_settlement_id TEXT,
        actions_json TEXT NOT NULL,
        result_json TEXT NOT NULL,
        advanced_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS information_items(
        item_id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        locator TEXT NOT NULL,
        source_version TEXT NOT NULL,
        source_payload_sha256 TEXT NOT NULL,
        state TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS chat_execution_links(
        session_id TEXT PRIMARY KEY,
        current_state_id TEXT NOT NULL,
        model_identity TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_information_demands_state
        ON information_demands(state_id, created_at);
    CREATE INDEX IF NOT EXISTS idx_information_advancements_demand
        ON information_advancements(demand_id);
    CREATE INDEX IF NOT EXISTS idx_information_items_kind
        ON information_items(kind, state);
    """

    static let v9Columns: [(table: String, column: String, sql: String)] = [
        ("retrieval_settlements", "include_chat",
         "ALTER TABLE retrieval_settlements ADD COLUMN include_chat INTEGER NOT NULL DEFAULT 0;"),
        ("retrieval_settlements", "bridged_settlement_id",
         "ALTER TABLE retrieval_settlements ADD COLUMN bridged_settlement_id TEXT;"),
    ]

    /// v10 is the post-settlement distillation: every model-produced settlement
    /// gains a bounded, deterministic summary stored as a content-addressed
    /// object, so a later demand can cite a settled conclusion as information
    /// instead of re-reading the files and turns it was derived from. The row is
    /// keyed by settlement and keeps the source payload digest it distilled, so
    /// a summary can never be read as belonging to a different settlement.
    static let v10 = """
    CREATE TABLE IF NOT EXISTS settlement_summaries(
        settlement_id TEXT PRIMARY KEY,
        session_id TEXT,
        query TEXT NOT NULL,
        summary TEXT NOT NULL,
        summary_sha256 TEXT NOT NULL,
        summary_object_id TEXT NOT NULL,
        source_payload_digest TEXT NOT NULL,
        created_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_settlement_summaries_created
        ON settlement_summaries(created_at, settlement_id);
    """

    /// v11 is STAGE B: a settled result may declare that it can be consumed
    /// verbatim by a later execution state, and every consumption is recorded as
    /// its own row linked to the source it consumed. A settlement without a
    /// declaration is not consumable; a consumption never records KV bindings and
    /// carries `model_calls` as data, not as log text. Derived settlements are
    /// `DERIVED_CONSUMPTION` rows: chainable as a continuation anchor, never
    /// counted as model output.
    static let v11 = """
    CREATE TABLE IF NOT EXISTS settlement_reuse_contracts(
        settlement_id TEXT PRIMARY KEY,
        contract_id TEXT NOT NULL,
        demand_class TEXT NOT NULL,
        contract_version TEXT NOT NULL,
        query TEXT NOT NULL,
        root_ids_json TEXT NOT NULL,
        canonical_text TEXT NOT NULL,
        canonical_digest TEXT NOT NULL,
        required_identity_json TEXT NOT NULL,
        extract_field TEXT NOT NULL,
        declared_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS settlement_consumptions(
        consumption_id TEXT PRIMARY KEY,
        source_settlement_id TEXT NOT NULL,
        consumer_state_id TEXT NOT NULL,
        consumer_settlement_id TEXT NOT NULL,
        demand_id TEXT NOT NULL,
        contract_id TEXT NOT NULL,
        demand_class TEXT NOT NULL,
        contract_version TEXT NOT NULL,
        canonical_digest TEXT NOT NULL,
        basis_json TEXT NOT NULL,
        model_calls INTEGER NOT NULL CHECK(model_calls=0),
        created_at TEXT NOT NULL,
        UNIQUE(source_settlement_id, consumer_state_id, demand_id)
    );
    CREATE INDEX IF NOT EXISTS idx_settlement_consumptions_source
        ON settlement_consumptions(source_settlement_id);
    CREATE INDEX IF NOT EXISTS idx_settlement_consumptions_consumer
        ON settlement_consumptions(consumer_settlement_id);
    """

    static let v11SummaryColumns: [(table: String, column: String, sql: String)] = [
        ("settlement_summaries", "derivation_type",
         "ALTER TABLE settlement_summaries ADD COLUMN derivation_type TEXT;"),
        ("settlement_summaries", "provenance_settlement_id",
         "ALTER TABLE settlement_summaries ADD COLUMN provenance_settlement_id TEXT;"),
    ]

    /// v12 is STAGE C's settlement reference to its as-of snapshot: a settlement
    /// may point at the immutable `final` snapshot object written in the same
    /// commit. The column is nullable and never backfilled — NULL means the row
    /// predates snapshot capture and carries no such evidence, which must not be
    /// fabricated. Declared snapshots that never reached P2 stay as orphans by
    /// design: v1 has no TTL and no GC, and a zero reference count is not
    /// deletion authorization.
    static let v12Columns: [(table: String, column: String, sql: String)] = [
        ("settlements", "input_snapshot_object_id",
         "ALTER TABLE settlements ADD COLUMN input_snapshot_object_id TEXT REFERENCES is_objects(object_id);"),
    ]

    static let v12Indexes = """
    CREATE INDEX IF NOT EXISTS idx_settlements_input_snapshot
        ON settlements(input_snapshot_object_id);
    """

    /// v13: the managed-continuation idempotency key. Nullable (ordinary and
    /// B-path states carry none) and never backfilled; the partial unique index
    /// makes "one execution per fingerprint" a storage guarantee as well as a
    /// checked precondition, while leaving NULL keys unconstrained.
    static let v13Columns: [(table: String, column: String, sql: String)] = [
        ("execution_states", "idempotency_key",
         "ALTER TABLE execution_states ADD COLUMN idempotency_key TEXT;"),
    ]

    static let v13Indexes = """
    CREATE UNIQUE INDEX IF NOT EXISTS idx_execution_states_idempotency
        ON execution_states(idempotency_key) WHERE idempotency_key IS NOT NULL;
    """

    /// v14 is the Stage-1 answer-reuse record: a turn served from an
    /// already-settled answer instead of a model call leaves its own row. The
    /// source settlement is NOT rewritten and no consumer execution state is
    /// invented (a reuse creates none), so `consumer_state_id` stays NULL.
    /// `model_calls=0` is a column, not log text, and `canonical_digest` seals
    /// the exact (scope, user text) key the reuse was decided on.
    static let v14 = """
    CREATE TABLE IF NOT EXISTS information_reuse_events(
        reuse_id TEXT PRIMARY KEY,
        source_settlement_id TEXT NOT NULL,
        source_state_id TEXT NOT NULL,
        demand_id TEXT NOT NULL,
        session_id TEXT NOT NULL,
        consumer_state_id TEXT,
        canonical_digest TEXT NOT NULL,
        model_calls INTEGER NOT NULL CHECK(model_calls=0),
        reused_at TEXT NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS idx_information_reuse_demand
        ON information_reuse_events(demand_id);
    CREATE INDEX IF NOT EXISTS idx_information_reuse_source
        ON information_reuse_events(source_settlement_id);
    """

    /// v15 is turn eligibility for chat retrieval. A user row is written when
    /// the request starts, but it only becomes ordinary semantic memory when
    /// that same turn produces its reply. The default 'committed' covers rows
    /// whose turn already has its reply, and that state is not rewritten.
    static let v15Columns: [(table: String, column: String, sql: String)] = [
        ("chat_messages", "turn_state",
         "ALTER TABLE chat_messages ADD COLUMN turn_state TEXT NOT NULL DEFAULT 'committed';"),
    ]

    static let v15Indexes = """
    CREATE INDEX IF NOT EXISTS idx_chat_messages_eligible
        ON chat_messages(session_id, turn_state, id);
    """

    /// v16 is external-source provenance. Information that passed through an
    /// upstream API is kept in the same space as conversation, but its arrival
    /// is not its standing: rows are written `recorded` with the provider and
    /// the request that produced them, and only `verifyExternalTurn` — which
    /// requires that request's own question and answer to both be present —
    /// promotes them to `committed`.
    static let v16Columns: [(table: String, column: String, sql: String)] = [
        ("chat_messages", "source_kind",
         "ALTER TABLE chat_messages ADD COLUMN source_kind TEXT NOT NULL DEFAULT 'local';"),
        ("chat_messages", "source_provider",
         "ALTER TABLE chat_messages ADD COLUMN source_provider TEXT;"),
        ("chat_messages", "request_id",
         "ALTER TABLE chat_messages ADD COLUMN request_id TEXT;"),
        ("chat_messages", "verified_at",
         "ALTER TABLE chat_messages ADD COLUMN verified_at TEXT;"),
    ]

    static let v16Indexes = """
    CREATE INDEX IF NOT EXISTS idx_chat_messages_request
        ON chat_messages(session_id, request_id);
    CREATE INDEX IF NOT EXISTS idx_chat_messages_source
        ON chat_messages(source_kind, turn_state, id);
    """

    /// v17 is cross-path settlement idempotency. A source identity is the
    /// producer-declared provenance of one result — type, session, turn,
    /// message, revision. One source revision settles once, and the payload
    /// digest is part of the record so a second path either returns the
    /// existing row or is refused; equal text alone never merges two writes.
    /// A new revision is explicit, links to the settlement it supersedes, and
    /// is never derived from a repeated arrival. The operation key is the
    /// same guarantee for one call that has no provable source identity.
    /// `information_demands.request_identity` keeps a retrieval demand's
    /// lifecycle with the request that raised it: a call without a session has
    /// no shared demand to supersede, while knowledge stays shared.
    static let v17Tables = """
    CREATE TABLE IF NOT EXISTS settlement_source_identities(
        identity_id TEXT PRIMARY KEY,
        source_type TEXT NOT NULL,
        source_session_id TEXT NOT NULL,
        source_turn_id TEXT NOT NULL,
        source_message_id TEXT NOT NULL,
        source_revision INTEGER NOT NULL CHECK(source_revision>=1),
        payload_digest TEXT NOT NULL,
        settlement_id TEXT NOT NULL UNIQUE REFERENCES settlements(settlement_id),
        previous_settlement_id TEXT REFERENCES settlements(settlement_id),
        created_at TEXT NOT NULL,
        UNIQUE(source_type, source_session_id, source_turn_id, source_message_id, source_revision)
    );
    CREATE INDEX IF NOT EXISTS idx_settlement_source_chain
        ON settlement_source_identities(
            source_type, source_session_id, source_turn_id, source_message_id,
            source_revision DESC);
    CREATE TABLE IF NOT EXISTS settlement_operation_keys(
        operation_key TEXT PRIMARY KEY,
        payload_digest TEXT NOT NULL,
        settlement_id TEXT NOT NULL REFERENCES settlements(settlement_id),
        created_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_settlement_operation_keys_settlement
        ON settlement_operation_keys(settlement_id);
    """

    static let v17Columns: [(table: String, column: String, sql: String)] = [
        ("information_demands", "request_identity",
         "ALTER TABLE information_demands ADD COLUMN request_identity TEXT;"),
    ]

    static let v17Indexes = """
    CREATE INDEX IF NOT EXISTS idx_information_demands_request
        ON information_demands(session_id, request_identity, query, state);
    """

    /// v18 binds the tokenizer identity to the ES at begin time. NULL remains
    /// meaningful for legacy/non-MCP states; MCP settlement requires a recorded
    /// begin-time tokenizer and never backfills an unverifiable identity.
    static let v18Columns: [(table: String, column: String, sql: String)] = [
        ("execution_states", "tokenizer_identity",
         "ALTER TABLE execution_states ADD COLUMN tokenizer_identity TEXT;"),
    ]

    /// v19 distinguishes states owned by the native graph from externally begun
    /// MCP executions. A graph snapshot may reconcile only its own states; it
    /// must not erase an external, unsettled ES that has not entered that graph.
    static let v19Columns: [(table: String, column: String, sql: String)] = [
        ("execution_states", "graph_managed",
         "ALTER TABLE execution_states ADD COLUMN graph_managed INTEGER NOT NULL DEFAULT 1;"),
    ]

    /// v46: stable logical Agent continuity is independent of a rotating MCP
    /// session. NULL remains the legacy/session-scoped meaning; no historical
    /// session IDs are guessed or merged during migration.
    static let v46Columns: [(table: String, column: String, sql: String)] = [
        ("execution_states", "continuity_id",
         "ALTER TABLE execution_states ADD COLUMN continuity_id TEXT;"),
        ("information_demands", "continuity_id",
         "ALTER TABLE information_demands ADD COLUMN continuity_id TEXT;"),
    ]

    static let v46Indexes = """
    CREATE INDEX IF NOT EXISTS idx_execution_states_continuity
        ON execution_states(continuity_id) WHERE continuity_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_information_demands_continuity
        ON information_demands(continuity_id, query, state) WHERE continuity_id IS NOT NULL;
    """

    /// v47: MCP client-wide bearer identity. Only its SHA-256 digest is stored.
    static let v47Columns: [(table: String, column: String, sql: String)] = [
        ("execution_states", "client_identity_id",
         "ALTER TABLE execution_states ADD COLUMN client_identity_id TEXT;"),
        ("information_demands", "client_identity_id",
         "ALTER TABLE information_demands ADD COLUMN client_identity_id TEXT;"),
    ]
    static let v47Indexes = """
    CREATE INDEX IF NOT EXISTS idx_execution_states_client_identity
        ON execution_states(client_identity_id) WHERE client_identity_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_information_demands_client_identity
        ON information_demands(client_identity_id, query, state)
        WHERE client_identity_id IS NOT NULL;
    """
    static let v47Tables = """
    CREATE TABLE IF NOT EXISTS mcp_client_identities(
        client_identity_id TEXT PRIMARY KEY, created_at TEXT NOT NULL, revoked_at TEXT);
    """

    /// Serialises migration across every connection in this process. Two
    /// openers used to be prevented by main-actor serialisation of the request
    /// path; once that path runs off-main they race v1 (CREATE TABLE / INSERT
    /// into schema_migrations collide) and one opener degrades to no-IS.
    /// A second process on the same file is not a supported topology.
    private static let migrationLock = NSLock()

    /// Apply pending migrations, each inside its own transaction. Idempotent.
    public func runMigrations() throws {
        ESISDatabase.migrationLock.lock()
        defer { ESISDatabase.migrationLock.unlock() }
        try migrateV1ThroughV23IfNeeded()
        try migrateV24ThroughV46IfNeeded()
        try migrateV47ThroughV69IfNeeded()

        // Freed pages are not returned to the filesystem automatically, so the freelist
        // can grow large; check its size on open and VACUUM above a threshold.
        //
        // The trigger must be actual freelist state, not a one-time migration step:
        // VACUUM can fail when another connection holds the database, and the
        // migration may already have committed. Failure must not block launch;
        // retry on the next open.
        let freedPages: Int = try {
            let stmt = try prepare("PRAGMA freelist_count;")
            defer { sqlite3_finalize(stmt) }
            return try stepRowOrDone(stmt) ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }()
        // 400 pages (~1.6 MB) is the threshold: shortening the query column frees
        // 783 pages in practice, while a 2000-page threshold would never trigger
        // and leave the file oversized. Below 400 pages a full rewrite is not worth it.
        // Diagnostics open read-only: they must neither rewrite the store nor
        // leave a maintenance verdict behind.
        if freedPages > 400, !readOnly {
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
        //
        // A store that is *ahead* of the declared head is not a bug — it is the
        // older binary meeting a newer file. Rollbacks are routine, and the
        // newer tables are ones the older binary never reads. Failing here makes
        // every turn answer 503 information_space_unavailable. Serve what this
        // binary knows; the columns it needs are still there.
        let head = try schemaVersion()
        if head > Self.currentSchemaVersion {
            FileHandle.standardError.write(Data(
                ("[ESIS] migration head \(head) is ahead of declared "
                 + "\(Self.currentSchemaVersion); serving the older shape\n")
                    .utf8))
            return
        }
        guard head == Self.currentSchemaVersion else {
            throw DatabaseError.sql(
                "migration head \(head) != declared \(Self.currentSchemaVersion)")
        }
    }

    /// The version `runMigrations` brings a store to.
    public static let currentSchemaVersion = 69

    /// Backfill one stable dependency identity for every legacy indexed file.
    /// Existing path-keyed bindings and dependency entries are retained.
    func backfillExtSourceDepsV50() throws {
        let stmt = try prepare("""
        SELECT root_id, relative_path, content_digest,
               COALESCE(indexed_at, CURRENT_TIMESTAMP)
          FROM external_files ORDER BY file_id;
        """)
        defer { sqlite3_finalize(stmt) }
        var rows: [(rootID: String, relativePath: String, contentDigest: String?, createdAt: String)] = []
        while try stepRowOrDone(stmt) {
            rows.append((
                sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
                sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                sqlite3_column_text(stmt, 2).map { String(cString: $0) },
                sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? Self.stamp(Date())))
        }
        for row in rows {
            // A replayed v50 step (version register rolled back while the
            // physical schema survived) must not mint a second identity for a
            // location that already carries one.
            let attached = try prepare("""
            SELECT 1 FROM external_source_location_events
             WHERE root_id=? AND relative_path=? AND action='attach' LIMIT 1;
            """)
            defer { sqlite3_finalize(attached) }
            try bind(attached, 1, row.rootID)
            try bind(attached, 2, row.relativePath)
            if try stepRowOrDone(attached) { continue }
            let dependencyID = UUID().uuidString.lowercased()
            try execBinding("""
            INSERT INTO external_source_dependencies(dependency_id, created_at)
            VALUES(?,?);
            """) { insert in
                try bind(insert, 1, dependencyID)
                try bind(insert, 2, row.createdAt)
            }
            try appendExtSourceLocEventTx(
                dependencyID: dependencyID, rootID: row.rootID,
                relativePath: row.relativePath, contentDigest: row.contentDigest,
                action: "attach", reason: "schema-v50-path-backfill")
            if let digest = row.contentDigest {
                let valueAddress = try ensureObject(Data(digest.utf8))
                _ = try appendDependencyTx(
                    dependencyID: dependencyID,
                    contentAddress: valueAddress,
                    reason: "schema-v50-source-revision-backfill")
            }
        }
    }

    /// Last VACUUM failure, if the previous attempt left one behind.
    ///
    /// Two releases in a row hit this: v28/v29 freed 38,732 pages but the
    /// threshold was 2,000 pages *of freelist at open* and the migration that
    /// freed them committed before the threshold was ever consulted; v30 freed
    /// 772 pages, crossed the new threshold, and then the VACUUM itself lost a
    /// race with another connection. Both times `try?` swallowed it, the file
    /// stayed at its old size, and the only way to notice was comparing
    /// `freelist_count` by hand. A silent failure to reclaim space is not a
    /// detail — it is the difference between a store that shrinks and one that
    /// never does.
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
