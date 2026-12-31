import Foundation
import VeriCarryCollection
import VeriCarryRuntimeContract

/// The sole entry point from the collection bridge into Information Space.
///
/// A Qoder turn comes from its agent's **own cloud API**: VeriCarry neither sent
/// that request nor holds its execution state, so the external-turn contract applies.
/// (`recordExternalTurn` / `recordExternalResponse` / `verifyExternalTurn`),
/// No ES settlement path: a later ES would pass observation off as execution.
///
/// Eligibility = complete answer + Q/A binding, not a perfect parent chain: collected
/// history is already finished, so `recorded`'s original purpose — shielding concurrent
/// requests from in-flight text — does not apply. A parent chain broken by compaction
/// only weakens attribution: the file still shows this answer following this question.
/// - retrievable: `eligible`, both post-compaction file-order classes, queued commands;
/// - not retrievable: interrupted (truncated) turns, agent resume/notice/callback;
/// - audit only: sub-agents and sidechains (`.internalOperation`).
///
/// Attribution: `parentChain`, `fileOrderAfterCompaction`, `fileOrderNoChain`.
/// An unbound answer becomes `.orphanAssistant` and never reaches here: a turn requires
/// a question-answer pair, and Information Space has no "orphan turn" row.
///
/// Idempotent: `request_id` is the source identity key, so re-delivery only reads back
/// existing rows; verify promotes only `recorded` rows, so repeated verify is a no-op.
final class ExternalTurnSink {
    /// Source identity of an external turn: forwarding sees only one upstream
    /// (`openai-compatible`); collection sees the concrete agent.
    static let provider = "qoder"

    private let databaseURL: URL
    private var db: ESISDatabase?
    private var dbIdentity: String?

    init(databaseURL: URL = ManagedPaths.databaseURL) {
        self.databaseURL = databaseURL
    }

    /// Collector serial-queue entry: return accepts the batch, throw re-delivers it.
    func deliver(_ batch: [CandidateDelivery]) throws {
        for delivery in batch {
            guard case .turn(let turn) = delivery.event else { continue }
            try write(turn)
        }
    }

    /// Non-turn events (baseline, empty close, parse error, orphan, compaction) hold no
    /// question-answer pair, so they are diagnostics, never Information Space rows.
    private func write(_ turn: CollectedTurnRecord) throws {
        guard !turn.promptText.isEmpty, !turn.answerText.isEmpty else { return }
        let database = try open()
        let sessionID = "qoder:\(turn.projectID)/\(turn.sessionID)"
        let requestID = turn.identity.operationKey
        let createdAt = Self.date(from: turn.timestamp)

        let eligibility: ESISDatabase.ChatTurnEligibility
        var verified = false
        switch turn.disposition {
        case .eligible,
             .requiresReview(.fileOrderAfterCompaction),
             .requiresReview(.fileOrderNoChain),
             .deferredAutoTurn(.queuedCommand):
            eligibility = .ordinary
            verified = true
        case .requiresReview(.interrupted), .deferredAutoTurn:
            eligibility = .ordinary
        case .internalRecord:
            eligibility = .internalOperation
        }

        try database.recordExternalTurn(
            sessionID: sessionID, provider: Self.provider, requestID: requestID,
            userText: turn.promptText, model: turn.answerModel, createdAt: createdAt,
            eligibility: eligibility)
        try database.recordExternalResponse(
            sessionID: sessionID, provider: Self.provider, requestID: requestID,
            assistantText: turn.answerText, model: turn.answerModel, createdAt: createdAt,
            eligibility: eligibility)
        guard verified else { return }
        try database.verifyExternalTurn(
            sessionID: sessionID, requestID: requestID, verifiedAt: Date())
    }

    /// Collector and sink share a serial queue, so the handle is held once per process;
    /// reopening per batch turns `PRAGMA integrity_check` into a full scan per row.
    private func open() throws -> ESISDatabase {
        let identity = ESISDatabase.storeFileIdentity(at: databaseURL)
        if let current = db {
            // Only a resolved, different identity means the path now names a
            // new file (a generation swap renamed one onto it): the cached
            // handle still holds the old inode — now the backup — and writes
            // through it would land there. Reopen on the new file.
            // A nil identity (path momentarily missing while the swap renames
            // files) keeps the handle: creating a fresh database there would
            // make the swap's final rename fail or strand an empty store.
            guard let resolved = identity, resolved != dbIdentity else { return current }
            current.close()
            self.db = nil
        }
        let opened = try ESISDatabase(url: databaseURL, createIfNeeded: true)
        try opened.runMigrations()
        db = opened
        dbIdentity = ESISDatabase.storeFileIdentity(at: databaseURL)
        return opened
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let iso = ISO8601DateFormatter()

    /// Row time is the transcript's observed instant, or write time when unparsable;
    /// time affects `created_at` only and never the idempotency key.
    static func date(from stamp: String?) -> Date {
        guard let stamp, !stamp.isEmpty else { return Date() }
        return isoFractional.date(from: stamp) ?? iso.date(from: stamp) ?? Date()
    }
}
