import Foundation
import VeriCarryCollection
import VeriCarryRuntimeContract

/// "External Ingestion": detects format by document shape and imports finished sessions.
/// Information Space.
///
/// Detection ignores file extensions: real exports often lack one, while adjacent
/// attachments carry misleading ones (per `SnapshotTranscriptSource.recognizes`).
/// Each adapter recognizes only its own structure; on no match, skip to the next adapter.
///
/// Writes use `recordExternalTurn` / `recordExternalResponse` / `verifyExternalTurn`:
/// the external-turn contract, same as the Qoder bridge. No ES settlement: not VeriCarry's
/// model calls. Idempotency keys are source identities, so reruns append nothing.
///
/// Two "rerun appends nothing" guarantees are distinct and both are required:
/// - source-identity idempotency (request id) blocks **same-adapter** file re-reads;
/// - content deduplication blocks the same conversation from **another carrier**.
///   The Qoder bridge reads Qoder's session store, while exported Markdown is a derived
///   view; their source identities inherently differ, so only content matches them.
final class MultiFormatCollection {

    struct Report: Sendable {
        var filesScanned = 0
        var filesRecognized = 0
        var turns = 0
        var written = 0
        var verificationPromoted = 0
        var skippedIncomplete = 0
        var skippedDuplicates = 0
        var skippedExisting = 0
        var skippedOversize = 0
        var failures: [String] = []
        var perFormat: [String: Int] = [:]

        var summary: String {
            let formats = perFormat.isEmpty
                ? "无"
                : perFormat.sorted { $0.key < $1.key }
                    .map { "\($0.key):\($0.value)" }.joined(separator: " ")
            var text = "扫描 \(filesScanned) 个文件，识别 \(filesRecognized)，"
                + "轮次 \(turns)，入库 \(written)（\(formats)）"
            if verificationPromoted > 0 { text += "，可检索 \(verificationPromoted)" }
            if skippedIncomplete > 0 { text += "，仅记录 \(skippedIncomplete)" }
            if skippedDuplicates > 0 { text += "，内容重复跳过 \(skippedDuplicates)" }
            if skippedExisting > 0 { text += "，已在库 \(skippedExisting)" }
            if skippedOversize > 0 { text += "，超限跳过 \(skippedOversize)" }
            if !failures.isEmpty { text += "，失败 \(failures.count)" }
            return text
        }
    }

    /// Size cap for one JSON document. Real exports are far smaller; larger files are
    /// treated as attachments/binary. Markdown exports bypass cap and stream-read.
    private static let maxDocumentBytes = 64 * 1024 * 1024

    private let databaseURL: URL
    private var db: ESISDatabase?
    private var dbIdentity: String?

    init(databaseURL: URL = ManagedPaths.databaseURL) {
        self.databaseURL = databaseURL
    }

    func importDirectory(_ root: URL) throws -> Report {
        var report = Report()
        // The local SQLite session store is outside every export directory, but it is
        // still a one-time history-ingestion target: read it, then scan directories.
        try importOpenCode(into: &report)
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return report }

        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }
            report.filesScanned += 1
            try ingest(url, size: values?.fileSize ?? 0, into: &report)
        }
        return report
    }

    /// opencode sessions live in its own SQLite database, outside directory selection.
    /// A missing database is skipped silently; opencode absence is not a failure.
    private func importOpenCode(into report: inout Report) throws {
        let url = OpenCodeSource.defaultDatabaseURL()
        guard OpenCodeSource.recognizes(at: url) else { return }
        report.filesScanned += 1
        do {
            let imported = try OpenCodeSource.collect(at: url)
            try deliver(imported.turns, format: OpenCodeSource.sourceType, into: &report)
        } catch {
            report.failures.append("opencode.db: \(error)")
        }
    }

    private func ingest(_ url: URL, size: Int, into report: inout Report) throws {
        // Markdown session exports are read as a stream before the size-cap check.
        if MarkdownSessionSource.recognizesPrefix(at: url) {
            let snapshot = try MarkdownSessionSource.readSnapshot(at: url)
            try deliver(
                snapshot.turns, format: MarkdownSessionSource.sourceType, into: &report)
            return
        }
        guard size <= Self.maxDocumentBytes else {
            report.skippedOversize += 1
            return
        }
        // `importOpenCode` reads SQLite via the database path; byte scans miss it.
        let ext = url.pathExtension.lowercased()
        guard ext != "db", ext != "sqlite", ext != "sqlite3" else { return }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return }
        do {
            if let imported = try read(data: data, url: url), !imported.turns.isEmpty {
                try deliver(imported.turns, format: imported.format, into: &report)
            }
        } catch {
            report.failures.append("\(url.lastPathComponent): \(error)")
        }
    }

    private func deliver(
        _ turns: [CollectedTurn], format: String, into report: inout Report
    ) throws {
        guard !turns.isEmpty else { return }
        report.filesRecognized += 1
        report.perFormat[format, default: 0] += turns.count
        report.turns += turns.count
        for turn in turns {
            // A file can hold multiple sessions: index by each turn's session family,
            // else a first-session answer marks the second's sentence as duplicate.
            let dedupe = try dedupeIndex(for: turn.sessionKey)
            if dedupe.containsExact(prompt: turn.promptText, answer: turn.answerText) {
                report.skippedDuplicates += 1
                continue
            }
            let outcome = try write(turn)
            if outcome.written {
                report.written += 1
                if outcome.promoted { report.verificationPromoted += 1 }
            } else if outcome.existed {
                report.skippedExisting += 1
            } else {
                report.skippedIncomplete += 1
            }
        }
    }

    private struct Recognized {
        let format: String
        let turns: [CollectedTurn]
    }

    /// Detection order is priority: AI Studio and DeepSeek top-level keys are exclusive,
    /// and flat exports match `messages` last, so other shapes aren't read as messages.
    private func read(data: Data, url: URL) throws -> Recognized? {
        if RolloutSource.recognizes(data) {
            let importResult = try RolloutSource.readSnapshot(at: url)
            return Recognized(format: RolloutSource.sourceType, turns: importResult.turns)
        }
        if ChatGPTSource.recognizes(data) {
            let importResult = try ChatGPTSource.readSnapshot(at: url)
            return Recognized(format: ChatGPTSource.sourceType, turns: importResult.turns)
        }
        if AIStudioSource.recognizes(data) {
            let importResult = try AIStudioSource.readSnapshot(at: url)
            return Recognized(format: AIStudioSource.sourceType, turns: importResult.turns)
        }
        if DeepSeekSource.recognizes(data) {
            let importResult = try DeepSeekSource.readSnapshot(at: url)
            return Recognized(format: DeepSeekSource.sourceType, turns: importResult.turns)
        }
        if FlatMessageExportSource.recognizes(data) {
            let importResult = try FlatMessageExportSource.readSnapshot(at: url)
            return Recognized(
                format: FlatMessageExportSource.sourceType, turns: importResult.turns)
        }
        return nil
    }

    private struct Outcome {
        let written: Bool
        let promoted: Bool
        var existed: Bool = false
    }

    private func write(_ turn: CollectedTurn) throws -> Outcome {
        guard !turn.promptText.isEmpty, !turn.answerText.isEmpty else {
            return Outcome(written: false, promoted: false)
        }
        let database = try open()
        if try database.externalTurnExists(
            sessionID: turn.sessionKey, requestID: turn.identity.operationKey)
        {
            return Outcome(written: false, promoted: false, existed: true)
        }
        let eligibility: ESISDatabase.ChatTurnEligibility =
            turn.disposition == .auditOnly ? .internalOperation : .ordinary
        let verified = turn.disposition == .retrievable
        let now = Date()
        try database.recordExternalTurn(
            sessionID: turn.sessionKey, provider: turn.provider,
            requestID: turn.identity.operationKey, userText: turn.promptText,
            model: turn.answerModel, createdAt: now, eligibility: eligibility)
        try database.recordExternalResponse(
            sessionID: turn.sessionKey, provider: turn.provider,
            requestID: turn.identity.operationKey, assistantText: turn.answerText,
            model: turn.answerModel, createdAt: now, eligibility: eligibility)
        guard verified else { return Outcome(written: true, promoted: false) }
        let promoted = try database.verifyExternalTurn(
            sessionID: turn.sessionKey, requestID: turn.identity.operationKey,
            verifiedAt: now)
        return Outcome(written: true, promoted: promoted > 0)
    }

    // MARK: - Content dedupe

    /// Prompt → its already-delivered answers, for one session family.
    ///
    /// Scope is the session family, not the whole database: the same sentence in
    /// two unrelated projects is two facts, and collapsing them would silently
    /// drop a turn the user asked about twice.
    private struct DedupeIndex {
        private var answers: [String: [String]] = [:]

        init(_ rows: [ESISDatabase.ExternalTurnText]) {
            for row in rows {
                let prompt = Self.normalized(row.prompt)
                let answer = Self.normalized(row.answer)
                guard !prompt.isEmpty, !answer.isEmpty else { continue }
                answers[prompt, default: []].append(answer)
            }
        }

        /// The export re-describes the same turn with its deliberation attached
        /// (a delivered reply is a suffix of the export's answer tail), so a
        /// suffix match counts as the same turn. Equality covers the plain case.
        func containsExact(prompt: String, answer: String) -> Bool {
            let normalizedPrompt = Self.normalized(prompt)
            let normalizedAnswer = Self.normalized(answer)
            guard !normalizedAnswer.isEmpty,
                let delivered = answers[normalizedPrompt]
            else { return false }
            return delivered.contains {
                $0 == normalizedAnswer
                    || normalizedAnswer.hasSuffix($0)
                    || $0.hasSuffix(normalizedAnswer)
            }
        }

        static func normalized(_ text: String) -> String {
            text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
    }

    private var dedupeCache: [String: DedupeIndex] = [:]

    /// Prefixes compared for one session key. A derived export
    /// (`md-export:<project>/<file>`) must also see the native collector's rows
    /// for the same project (`qoder:<project>/<session>`): those are the same
    /// conversation delivered by a different carrier.
    private static func dedupePrefixes(forSessionKey key: String) -> [String] {
        // Explicit writes also use a short id (`codex-<first 8 of uuid>`, see the
        // `vericarry_chat_round` caller). Short id prefixes long id, so LIKE covers both.
        if key.hasPrefix("codex-") {
            let id = key.dropFirst("codex-".count)
            return [key, "codex-" + String(id.prefix(8))]
        }
        guard let colon = key.firstIndex(of: ":") else { return [key] }
        let rest = key[key.index(after: colon)...]
        guard let slash = rest.lastIndex(of: "/") else { return [key] }
        let project = String(rest[..<slash])
        guard !project.isEmpty else { return [key] }
        return [key, "qoder:\(project)/"]
    }

    private func dedupeIndex(for sessionKey: String) throws -> DedupeIndex {
        let prefixes = Self.dedupePrefixes(forSessionKey: sessionKey)
        let cacheKey = prefixes.joined(separator: "|")
        if let cached = dedupeCache[cacheKey] { return cached }
        let rows = try open().externalTurnTexts(sessionPrefixes: prefixes)
        let index = DedupeIndex(rows)
        dedupeCache[cacheKey] = index
        return index
    }

    private func open() throws -> ESISDatabase {
        let identity = ESISDatabase.storeFileIdentity(at: databaseURL)
        if let current = db {
            // A generation swap renames a new file onto the live path; a cached
            // handle would keep the old inode (the backup). Reopen only when
            // the path resolves to a different file — a nil identity (missing
            // mid-swap) keeps the handle instead of creating a fresh store.
            guard let resolved = identity, resolved != dbIdentity else { return current }
            current.close()
            self.db = nil
        }
        let database = try ESISDatabase(url: databaseURL, createIfNeeded: true)
        try database.runMigrations()
        db = database
        dbIdentity = ESISDatabase.storeFileIdentity(at: databaseURL)
        return database
    }
}
