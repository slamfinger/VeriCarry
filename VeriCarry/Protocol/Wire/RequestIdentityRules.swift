import Foundation
import VeriCarryRuntimeContract

/// Pure request-identity parsing, lifted out of the HTTPServer extension so
/// the normalization and precedence rules can be tested without an HTTP
/// connection, a session store, or a Responses parent lookup.
enum RequestIdentityRules {

    static func normalizedHeaderValue(_ value: String?) -> String? {
        normalizeIdentifier(value)
    }

    static func normalizeIdentifier(_ value: String?) -> String? {
        guard let value else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        // The same value is echoed into response headers (`X-Client-Request-Id`)
        // and trace lines. A body-supplied id is not header-parsed, so CR/LF or
        // any other control scalar in it would split a response head or a log line.
        let cleaned = String(
            trimmed.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        guard !cleaned.isEmpty else {
            return nil
        }
        if cleaned.count <= 128 {
            return cleaned
        }

        let prefix = String(cleaned.prefix(64))
        // Same bytes as the `Crypto` digest this used to format byte by byte,
        // without an import the core package cannot supply off Apple.
        let digest = NativeSHA256.hexDigest(Data(cleaned.utf8)).prefix(16)
        return "\(prefix)_\(digest)"
    }

    static func resolveExplicitAgentId(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {
        if let value = normalizeIdentifier(json["agent_id"] as? String) {
            return value
        }
        if let value = normalizeIdentifier(headers["x-vericarry-agent"]) {
            return value
        }
        if let value = normalizeIdentifier(headers["x-agent-id"]) {
            return value
        }
        if let value = normalizeIdentifier(json["agent"] as? String) {
            return value
        }
        if let metadata = json["metadata"] as? [String: Any] {
            if let value = normalizeIdentifier(metadata["agent_id"] as? String) {
                return value
            }
            if let value = normalizeIdentifier(metadata["agent"] as? String) {
                return value
            }
        }
        return nil
    }

    static func resolveThreadId(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {
        if let value = normalizeIdentifier(json["thread_id"] as? String) {
            return value
        }
        if let value = normalizeIdentifier(json["threadId"] as? String) {
            return value
        }
        if let metadata = json["client_metadata"] as? [String: Any],
           let value = normalizeIdentifier(metadata["thread_id"] as? String) {
            return value
        }
        if let metadata = json["metadata"] as? [String: Any],
           let value = normalizeIdentifier(metadata["thread_id"] as? String) {
            return value
        }
        if let raw = normalizedHeaderValue(headers["x-codex-turn-metadata"]),
           let data = raw.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = normalizeIdentifier(object["thread_id"] as? String) {
            return value
        }
        for key in ["thread-id", "x-codex-thread-id", "x-thread-id"] {
            if let value = normalizeIdentifier(headers[key]) {
                return value
            }
        }
        return nil
    }

    static func resolveExplicitSession(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {
        if let value = normalizeIdentifier(json["session_id"] as? String) {
            return value
        }
        if let value = normalizeIdentifier(json["conversation_id"] as? String) {
            return value
        }
        if let value = normalizedHeaderValue(headers["x-vericarry-session"]) {
            return value
        }
        if let value = normalizedHeaderValue(headers["x-session-id"]) {
            return value
        }
        if let value = normalizedHeaderValue(headers["session-id"]) {
            return value
        }
        if let metadata = json["client_metadata"] as? [String: Any],
           let value = normalizeIdentifier(metadata["session_id"] as? String) {
            return value
        }
        if let metadata = json["metadata"] as? [String: Any],
           let value = normalizeIdentifier(metadata["session_id"] as? String) {
            return value
        }
        // Claude Code carries its conversation id inside `metadata.user_id`, a
        // JSON string (`{"device_id":…,"session_id":…,"cc_entrypoint":…}`).
        // Without it every Claude Code session fell back to the opening-text
        // scope, so two conversations sharing a system prompt collided.
        if let metadata = json["metadata"] as? [String: Any],
           let raw = metadata["user_id"] as? String,
           let data = raw.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = normalizeIdentifier(object["session_id"] as? String) {
            return value
        }
        return nil
    }

    static func resolveExplicitBranch(
        from json: [String: Any],
        headers: [String: String]
    ) -> String? {
        if let value = normalizeIdentifier(json["logical_branch_id"] as? String) {
            return value
        }
        if let value = normalizeIdentifier(json["branch_id"] as? String) {
            return value
        }
        if let value = normalizedHeaderValue(headers["x-logical-branch-id"]) {
            return value
        }
        if let value = normalizedHeaderValue(headers["x-branch-id"]) {
            return value
        }
        return nil
    }

    static func normalizedSessionTopology(
        _ raw: String
    ) -> (
        sessionId: String,
        branchId: String?
    ) {
        let normalized = normalizeIdentifier(raw) ?? raw

        if normalized.contains("/") {
            let parts = normalized.split(
                separator: "/",
                maxSplits: 1,
                omittingEmptySubsequences: true)
            if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty {
                return (String(parts[0]), String(parts[1]))
            }
        }

        return (normalized, nil)
    }
}
