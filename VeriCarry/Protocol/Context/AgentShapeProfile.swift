import Foundation

/// The openers that are not a question, whoever sent them.
///
/// Shape is decided by topology, not by client name: a block that is only envelope
/// tags is a carrier, the last remaining `user` block is the question, and a
/// summary-sized block behind it is demoted. Only protocol strings survive here:
/// the sentence a client writes when it relays a compaction or reminds itself
/// mid-turn. A client with a different tag is a new signature, not a new branch.
nonisolated final class AgentShapeTable: Sendable {
    static let shared = AgentShapeTable()

    /// A compaction summary rides behind the in-flight question, so its opener is a
    /// non-question marker whichever client sent it.
    private static let nonQuestionOpeners = [
        "Another language model started to solve this problem",
        // Claude Code: the one message it leaves in place of the history it
        // dropped ("This session is being continued from a previous
        // conversation that ran out of context. The summary below covers the
        // earlier portion of the conversation.").
        "This session is being continued from a previous conversation that ran out of context.",
    ]

    /// The client's own compaction request: served like any completion, but not a
    /// conversation turn.
    private static let compactionRequestOpeners = [
        "You are performing a CONTEXT CHECKPOINT COMPACTION",
        // Claude Code 2.1.358's /compact prompt opens with this text-only
        // preamble; the "Your task is to create a detailed summary…" sentence
        // is the eighth line, not the first (captured 2026-12-28 from a live
        // /compact). Without it the compaction call reached the model.
        "CRITICAL: Respond with TEXT ONLY. Do NOT call any tools.",
        // Claude Code's compactor prompt, the auto-compact and the /compact
        // wordings (it addresses "the conversation so far" or "this
        // conversation" and appends any user instructions after it).
        "Your task is to create a detailed summary of the conversation so far",
        "Your task is to create a detailed summary of this conversation",
    ]

    /// A harness-injected runtime reminder riding inside a live turn. It is a
    /// `user` block on the wire but carries no demand: MiniMax Code's
    /// "[runaway guard]" message ends with "This is a temporary runtime reminder
    /// for the current Turn only". The tag alone or the sentence alone is not
    /// enough — a user may quote either while asking about it.
    private static let runtimeReminderSignatures: [(tag: String, declares: String)] = [
        ("[runaway guard]", "temporary runtime reminder for the current turn")
    ]

    /// Every non-question opener in effect.
    var nonQuestionPrefixes: [String] { Self.nonQuestionOpeners }

    /// True when a `user` message is the client's own carrier, not a demand.
    func isNonQuestion(_ text: String) -> Bool {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return false }
        if Self.nonQuestionOpeners.contains(where: { body.hasPrefix($0) }) { return true }
        // Claude Code can stand an authorship notice line-in-front of its own
        // summary (`<artifact-content-authored-by-others/>` plus one notice
        // line; its own summary pattern allows the pair on either side of the
        // summary). The notice is the harness speaking, so it is dropped
        // before an opener is looked for.
        let stripped = Self.strippingHarnessNotice(body)
        return stripped != body
            && Self.nonQuestionOpeners.contains { stripped.hasPrefix($0) }
    }

    /// Drops Claude Code's optional `artifact-content-authored-by-others`
    /// notice: the tag line and the one notice line behind it.
    static func strippingHarnessNotice(_ body: String) -> String {
        let tag = "<artifact-content-authored-by-others/>"
        guard body.hasPrefix(tag) else { return body }
        var rest = body.dropFirst(tag.count)
        // the tag line's own line break, then the notice line behind it
        if rest.hasPrefix("\r\n") { rest = rest.dropFirst(2) }
        else if rest.hasPrefix("\n") { rest = rest.dropFirst() }
        guard let newline = rest.firstIndex(of: "\n") else { return "" }
        return String(rest[rest.index(after: newline)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when the text opens the client's compaction request.
    func opensCompactionRequest(_ text: String) -> Bool {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return false }
        return Self.compactionRequestOpeners.contains { body.hasPrefix($0) }
    }

    /// True when a `user` message is the harness reminding itself mid-turn.
    func isRuntimeReminder(_ text: String) -> Bool {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !body.isEmpty else { return false }
        return Self.runtimeReminderSignatures.contains {
            body.hasPrefix($0.tag) && body.contains($0.declares)
        }
    }
}
