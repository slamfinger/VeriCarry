import Foundation
import CSQLite

/// IS same-generation retention window (source guard 3).
///
/// A new generation turns 1.66GB of logs into a ~10MB knowledge-only store, but
/// per-request rows keep growing within a generation: each demand / retrieval
/// settlement / settlement carries a result snapshot (measured avg 24KB), so
/// without a swap it grows back in months. This layer does no semantics and no
/// extraction — it deletes per-request rows past the window, so "no swap" and
/// "no bloat" can both hold.
///
/// The window is a maintenance parameter, not a gate: deleting rows only loses
/// direct replay hits for a demand, never knowledge (that lives in
/// project_notes / note_*). `is_objects` is write-once and
/// `is_index_entries` / `is_dependency_entries` are append-only (delete
/// triggers), so sweep never touches them.
extension ESISDatabase {
    public struct RefinementSweepReport: Sendable {
        public let days: Int
        public let cutoff: String
        public let deleted: [String: Int]
        public var total: Int { deleted.values.reduce(0, +) }
    }

    /// Default retention: 7 days.
    public static let refinementPerRequestRetentionDays = 7

    @discardableResult
    public func sweepPerRequestRetention(
        days: Int = ESISDatabase.refinementPerRequestRetentionDays,
        now: Date = Date()
    ) throws -> RefinementSweepReport {
        let keep = max(0, days)
        let cutoff = now.timeIntervalSinceReferenceDate - Double(keep) * 86400
        var deleted: [String: Int] = [:]
        try transaction {
            // FK order: `settlements` is referenced by operation_keys / source_identities /
            // source_item_bindings with NO ACTION (the latter two append-only), so only delete
            // rows nobody points at; settlement_bindings is CASCADE.
            deleted["settlements"] = try sweepDelete("""
                DELETE FROM settlements
                 WHERE CAST(settled_at AS REAL) > 0 AND CAST(settled_at AS REAL) < ?
                   AND settlement_id NOT IN (
                        SELECT settlement_id FROM settlement_operation_keys)
                   AND settlement_id NOT IN (
                        SELECT settlement_id FROM settlement_source_identities)
                   AND settlement_id NOT IN (
                        SELECT settlement_id FROM settlement_source_item_bindings)
                   AND settlement_id NOT IN (
                        SELECT previous_settlement_id FROM settlement_source_identities
                         WHERE previous_settlement_id IS NOT NULL);
                """, cutoff: cutoff)
            deleted["settlement_operation_keys"] = try sweepDelete("""
                DELETE FROM settlement_operation_keys
                 WHERE CAST(created_at AS REAL) > 0 AND CAST(created_at AS REAL) < ?
                   AND settlement_id NOT IN (SELECT settlement_id FROM settlements);
                """, cutoff: cutoff)
            deleted["settlement_validity_events"] = try sweepDelete("""
                DELETE FROM settlement_validity_events
                 WHERE CAST(recorded_at AS REAL) > 0 AND CAST(recorded_at AS REAL) < ?
                   AND settlement_id NOT IN (SELECT settlement_id FROM settlements);
                """, cutoff: cutoff)
            deleted["settlement_summaries"] = try sweepDelete("""
                DELETE FROM settlement_summaries
                 WHERE CAST(created_at AS REAL) > 0 AND CAST(created_at AS REAL) < ?;
                """, cutoff: cutoff)
            deleted["settlement_consumptions"] = try sweepDelete("""
                DELETE FROM settlement_consumptions
                 WHERE CAST(created_at AS REAL) > 0 AND CAST(created_at AS REAL) < ?;
                """, cutoff: cutoff)
            deleted["information_advancements"] = try sweepDelete("""
                DELETE FROM information_advancements
                 WHERE CAST(advanced_at AS REAL) > 0 AND CAST(advanced_at AS REAL) < ?;
                """, cutoff: cutoff)
            deleted["retrieval_settlements"] = try sweepDelete("""
                DELETE FROM retrieval_settlements
                 WHERE CAST(settled_at AS REAL) > 0 AND CAST(settled_at AS REAL) < ?;
                """, cutoff: cutoff)
            deleted["information_demands"] = try sweepDelete("""
                DELETE FROM information_demands
                 WHERE CAST(created_at AS REAL) > 0 AND CAST(created_at AS REAL) < ?;
                """, cutoff: cutoff)
            deleted["execution_states"] = try sweepDelete("""
                DELETE FROM execution_states
                 WHERE CAST(created_at AS REAL) > 0 AND CAST(created_at AS REAL) < ?
                   AND state_id NOT IN (
                        SELECT state_id FROM settlements WHERE state_id IS NOT NULL);
                """, cutoff: cutoff)
        }
        return RefinementSweepReport(
            days: keep,
            cutoff: Self.stamp(Date(timeIntervalSinceReferenceDate: cutoff)),
            deleted: deleted)
    }

    private func sweepDelete(_ sql: String, cutoff: Double) throws -> Int {
        try execBinding(sql) { stmt in try bindDouble(stmt, 1, cutoff) }
    }
}
