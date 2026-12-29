import Foundation
import CSQLite

extension ESISDatabase {
    // MARK: - Information-Space physical carrier

    /// Hash-verified immutable object. `object_id` is the lowercase SHA-256 of
    /// `content`; the database is only a carrier, so it never reinterprets the
    /// bytes.
    public struct CarrierObject: Equatable, Sendable {
        public let objectID: String
        public let byteSize: Int
        public let content: Data
        public let createdOrder: Int
    }

    public struct CarrierReport: Equatable, Sendable {
        public let schemaVersion: Int
        public let objectCount: Int
        public let objectBytes: Int64
        public let indexEntries: Int
        public let dependencyEntries: Int
        public let unaddressedFileContents: Int
        public let unaddressedChatMessages: Int
        public let unaddressedRetrievalResults: Int
        public let unaddressedSettlements: Int
        public let settlementSummaries: Int
        public let danglingReferences: Int
        public let corruptObjects: Int
        public let inlineLegacyPayloads: Int
        public let deepVerified: Bool
        /// Row count for spaces (user-assigned categories).
        public let spaces: Int
        /// Dependency intervals: closed/open spans and adjacent-version timeline gaps.
        /// Gap count must be 0; nonzero means a version was born before its predecessor.
        public let dependencyIntervalsClosed: Int
        public let dependencyIntervalsOpen: Int
        public let dependencyIntervalBreaks: Int
        /// Turn summary coverage: written summaries and backfillable turns lacking one.
        public let turnDigests: Int
        public let turnsWithoutDigest: Int
        /// Set when the last startup VACUUM failed and the space it would have
        /// reclaimed is still on disk. Nil when the last attempt succeeded or
        /// was not needed.
        public let vacuumFailure: String?
    }

    public enum IndexResolutionPolicy: Sendable {
        /// First matching entry, per the Lab design for ordinary SRS identities.
        case first
        /// Last matching entry, for mutable product identities (file/demand/...).
        case last
    }

    public struct IndexEntry: Equatable, Sendable {
        public let appendOrder: Int
        public let identity: String
        public let objectID: String
        public let recordedAt: String
    }

    public struct DependencyEntry: Equatable, Sendable {
        public let appendOrder: Int
        public let dependencyID: String
        public let contentAddress: String
        public let revision: Int
        public let reason: String
        public let recordedAt: String
    }

    /// Write bytes once and return their content address. Re-writing identical
    /// bytes is a verified no-op; a hash collision with different bytes fails
    /// closed.
    @discardableResult
    public func writeObject(_ data: Data) throws -> String {
        var objectID = ""
        try transaction {
            objectID = try ensureObject(data)
        }
        return objectID
    }

    /// Read an object and verify that its bytes still hash to its address.
    public func readObject(_ objectID: String) throws -> Data {
        let stmt = try prepare("SELECT byte_size, content FROM is_objects WHERE object_id=?;")
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, objectID)
        guard try stepRowOrDone(stmt) else {
            throw DatabaseError.sql("readObject: missing object \(objectID)")
        }
        let size = Int(sqlite3_column_int64(stmt, 0))
        let bytes = Int(sqlite3_column_bytes(stmt, 1))
        let data: Data
        if let base = sqlite3_column_blob(stmt, 1), bytes > 0 {
            data = Data(bytes: base, count: bytes)
        } else {
            data = Data()
        }
        guard data.count == size, NativeSHA256.hexDigest(data) == objectID else {
            throw DatabaseError.sql("readObject: byte/address mismatch for \(objectID)")
        }
        return data
    }

    public func objectRow(_ objectID: String) throws -> CarrierObject? {
        let stmt = try prepare("""
        SELECT object_id, byte_size, content, created_order FROM is_objects WHERE object_id=?;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, objectID)
        guard try stepRowOrDone(stmt) else { return nil }
        let bytes = Int(sqlite3_column_bytes(stmt, 2))
        let data: Data
        if let base = sqlite3_column_blob(stmt, 2), bytes > 0 {
            data = Data(bytes: base, count: bytes)
        } else {
            data = Data()
        }
        return CarrierObject(
            objectID: sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "",
            byteSize: Int(sqlite3_column_int64(stmt, 1)),
            content: data,
            createdOrder: Int(sqlite3_column_int64(stmt, 3)))
    }

    /// `true` only when the stored bytes still hash to their address. A missing
    /// or corrupt object is `false`, never an empty success. Verify an object
    /// without confusing storage execution failures with corruption: missing or
    /// byte/address-mismatched objects are a negative verdict; SQLite
    /// prepare/bind/step failures remain typed errors for the caller.
    public func verifyObject(_ objectID: String) throws -> Bool {
        do {
            _ = try readObject(objectID)
            return true
        } catch let error as DatabaseError {
            if case .executionFailure = error { throw error }
            return false
        } catch {
            return false
        }
    }

    /// Append an identity → object entry. History is never overwritten; callers
    /// choose first/last resolution when reading.
    @discardableResult
    public func appendIndexEntry(identity: String, objectID: String) throws -> Int {
        var order = 0
        try transaction {
            order = try appendIndexEntryTx(identity: identity, objectID: objectID)
        }
        return order
    }

    /// Resolve an identity from the append-only index.
    public func resolveIndexIdentity(
        _ identity: String, policy: IndexResolutionPolicy = .last
    ) throws -> IndexEntry? {
        let direction = policy == .first ? "ASC" : "DESC"
        let stmt = try prepare("""
        SELECT append_order, srs_identity, record_object, recorded_at
        FROM is_index_entries WHERE srs_identity=?
        ORDER BY append_order \(direction) LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, identity)
        guard try stepRowOrDone(stmt) else { return nil }
        return IndexEntry(
            appendOrder: Int(sqlite3_column_int64(stmt, 0)),
            identity: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
            objectID: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
            recordedAt: sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "")
    }

    // MARK: - Dependency intervals (two clocks)

    /// One validity span of a dependency.
    ///
    /// `validFrom/validTo` are world time: when these bytes are true.
    /// `knownFrom/knownTo` are record time: when ES believes so. Keep them separate
    /// because a file may change earlier and be discovered later; one clock overlaps.
    public struct DependencyInterval: Equatable, Sendable {
        public let dependencyID: String
        public let contentAddress: String
        public let validFrom: String
        public let validTo: String?
        public let knownFrom: String
        public let knownTo: String?
        /// `false`: validFrom has no source time and falls back to ES time.
        public let validFromIsSourceTime: Bool
    }

    public func dependencyIntervals(dependencyID: String) throws -> [DependencyInterval] {
        let stmt = try prepare("""
        SELECT dependency_id, content_address, valid_from, valid_to,
               known_from, known_to, valid_from_source
          FROM is_dependency_intervals
         WHERE dependency_id=? ORDER BY revision;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        var rows: [DependencyInterval] = []
        while try stepRowOrDone(stmt) {
            func text(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            rows.append(DependencyInterval(
                dependencyID: text(0),
                contentAddress: text(1),
                validFrom: text(2),
                validTo: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : text(3),
                knownFrom: text(4),
                knownTo: sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : text(5),
                validFromIsSourceTime: text(6) == "source-time"))
        }
        return rows
    }

    /// Address true at a world-time instant; `nil` if no version is recorded then.
    ///
    /// Compare numerically, not textually: timestamps are `%.17g`
    /// (`date.timeIntervalSinceReferenceDate`); text order fails for negatives and >1e9
    public func dependencyAddress(dependencyID: String, validAt date: Date) throws -> String? {
        let moment = Self.stamp(date)
        let stmt = try prepare("""
        SELECT content_address FROM is_dependency_intervals
         WHERE dependency_id=?
           AND CAST(valid_from AS REAL) <= CAST(? AS REAL)
           AND (valid_to IS NULL OR CAST(valid_to AS REAL) > CAST(? AS REAL))
         ORDER BY CAST(valid_from AS REAL) DESC LIMIT 1;
        """)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, 1, dependencyID)
        try bind(stmt, 2, moment)
        try bind(stmt, 3, moment)
        guard try stepRowOrDone(stmt) else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }
}
