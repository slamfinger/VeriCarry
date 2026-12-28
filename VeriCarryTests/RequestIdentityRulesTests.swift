import XCTest
@testable import VeriCarry

/// Pure request-identity parsing, exercised without an HTTPServer or store.
final class RequestIdentityRulesTests: XCTestCase {
    func testNormalizeIdentifierTrimsRejectsEmptyAndBoundsLength() {
        XCTAssertEqual(
            RequestIdentityRules.normalizeIdentifier("  abc \n"),
            "abc")
        XCTAssertNil(RequestIdentityRules.normalizeIdentifier(nil))
        XCTAssertNil(RequestIdentityRules.normalizeIdentifier("   "))

        let long = String(repeating: "a", count: 129)
        guard let normalized = RequestIdentityRules.normalizeIdentifier(long) else {
            return XCTFail("a long identifier must be normalized, not dropped")
        }
        XCTAssertEqual(normalized.count, 64 + 1 + 16)
        XCTAssertTrue(normalized.hasPrefix(String(repeating: "a", count: 64) + "_"))
    }

    func testResolveExplicitAgentIdPrecedence() {
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitAgentId(
                from: [
                    "agent_id": " body-agent ",
                    "agent": "json-agent",
                    "metadata": ["agent_id": "metadata-agent"],
                ],
                headers: ["x-vericarry-agent": "header-agent"]),
            "body-agent")
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitAgentId(
                from: ["agent": "json-agent"],
                headers: ["x-agent-id": "header-agent"]),
            "header-agent")
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitAgentId(
                from: ["metadata": ["agent": " metadata-agent "]],
                headers: [:]),
            "metadata-agent")
        XCTAssertNil(RequestIdentityRules.resolveExplicitAgentId(
            from: ["agent_id": "  "], headers: [:]))
    }

    func testResolveThreadIdBodyMetadataAndHeaderFallbacks() {
        XCTAssertEqual(
            RequestIdentityRules.resolveThreadId(
                from: [
                    "thread_id": " main-thread ",
                    "threadId": "camel-thread",
                ],
                headers: ["thread-id": "header-thread"]),
            "main-thread")
        XCTAssertEqual(
            RequestIdentityRules.resolveThreadId(
                from: ["client_metadata": ["thread_id": "client-thread"]],
                headers: [:]),
            "client-thread")
        XCTAssertEqual(
            RequestIdentityRules.resolveThreadId(
                from: [:],
                headers: ["x-codex-turn-metadata": "{\"thread_id\":\"turn-thread\"}"]),
            "turn-thread")
        XCTAssertEqual(
            RequestIdentityRules.resolveThreadId(
                from: [:],
                headers: ["x-codex-thread-id": "codex-thread"]),
            "codex-thread")
        XCTAssertNil(RequestIdentityRules.resolveThreadId(from: [:], headers: [:]))
    }

    func testResolveExplicitSessionPrecedence() {
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitSession(
                from: [
                    "session_id": " body-session ",
                    "conversation_id": "conversation-session",
                ],
                headers: ["x-vericarry-session": "header-session"]),
            "body-session")
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitSession(
                from: ["conversation_id": "conversation-session"],
                headers: ["x-vericarry-session": "header-session"]),
            "conversation-session")
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitSession(
                from: [:],
                headers: ["x-session-id": "  header-session  "]),
            "header-session")
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitSession(
                from: ["metadata": ["session_id": "metadata-session"]],
                headers: [:]),
            "metadata-session")
        XCTAssertNil(RequestIdentityRules.resolveExplicitSession(from: [:], headers: [:]))
    }

    /// Claude Code puts its conversation id inside `metadata.user_id`, a JSON
    /// string rather than a top-level field. Reading it keeps one Claude Code
    /// conversation in one information scope instead of falling back to the
    /// opening-text hash every turn.
    func testResolveExplicitSessionReadsClaudeCodeMetadataUserId() {
        let claudeMetadata = """
            {"device_id":"dev-1","account_uuid":"acct-1","session_id":"cc-session-42"}
            """
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitSession(
                from: ["metadata": ["user_id": claudeMetadata]],
                headers: [:]),
            "cc-session-42")
        XCTAssertNil(RequestIdentityRules.resolveExplicitSession(
            from: ["metadata": ["user_id": "not-json"]],
            headers: [:]))
    }

    func testResolveExplicitBranchPrecedence() {
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitBranch(
                from: [
                    "logical_branch_id": "logical",
                    "branch_id": "short",
                ],
                headers: ["x-logical-branch-id": "header-logical"]),
            "logical")
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitBranch(
                from: ["branch_id": "short"],
                headers: ["x-logical-branch-id": "header-logical"]),
            "short")
        XCTAssertEqual(
            RequestIdentityRules.resolveExplicitBranch(
                from: [:],
                headers: ["x-branch-id": "header-branch"]),
            "header-branch")
        XCTAssertNil(RequestIdentityRules.resolveExplicitBranch(from: [:], headers: [:]))
    }

    func testNormalizedSessionTopologySplitsOnlyOnce() {
        let split = RequestIdentityRules.normalizedSessionTopology(" session/branch ")
        XCTAssertEqual(split.sessionId, "session")
        XCTAssertEqual(split.branchId, "branch")

        let nested = RequestIdentityRules.normalizedSessionTopology("session/branch/extra")
        XCTAssertEqual(nested.sessionId, "session")
        XCTAssertEqual(nested.branchId, "branch/extra")

        let noBranch = RequestIdentityRules.normalizedSessionTopology("session")
        XCTAssertEqual(noBranch.sessionId, "session")
        XCTAssertNil(noBranch.branchId)

        let trailingSlash = RequestIdentityRules.normalizedSessionTopology("session/")
        XCTAssertEqual(trailingSlash.sessionId, "session/")
        XCTAssertNil(trailingSlash.branchId)
    }
}
