import Foundation
import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

/// A request that carries no assistant/tool element observes nothing about the
/// conversation; side calls (titles, suggestions) arrive exactly like that. It must
/// not replace the session fingerprint.
final class ElementlessRequestTests: XCTestCase {
    override func setUp() {
        super.setUp()
        VolatileElementSessions.reset()
    }

    /// The fingerprint belongs to the conversation, not to whatever request came last.
    func testElementlessRequestDoesNotReplaceSessionFingerprint() {
        _ = VolatileElementSessions.note(
            session: "s", firstUserSHA: "问1", liveKeys: ["a"])
        let side = VolatileElementSessions.note(
            session: "s", firstUserSHA: "起个标题", liveKeys: [])
        XCTAssertFalse(side.firstUserChanged, "a side call does not change the conversation")
        XCTAssertEqual(side.previousKeys, ["a"])
        let real = VolatileElementSessions.note(
            session: "s", firstUserSHA: "问1", liveKeys: ["a", "b"])
        XCTAssertFalse(real.firstUserChanged,
                       "a real turn with the same first question must not read as a fork")
    }

    /// A leg whose text restates its own tool arguments is the call, not an answer.
    func testToolArgumentEchoIsRecognisedAsJSONNotBytes() {
        let args = #"{"title":"更新 VeriCarry 代码图谱"}"#
        XCTAssertTrue(HTTPServer.echoesToolCall(args, [args]))
        XCTAssertTrue(HTTPServer.echoesToolCall(
            "{ \"title\" : \"更新 VeriCarry 代码图谱\" }", [args]))
        XCTAssertFalse(HTTPServer.echoesToolCall(
            #"{"title":"别的标题"}"#, [args]))
        XCTAssertFalse(HTTPServer.echoesToolCall("已刷新代码图谱", [args]))
    }
}

/// A title/suggestion call is a one-shot question beside the conversation. All
/// three readings must agree before the request is passed without the IS block
/// and without a turn (qoder 2026-12-11 16:53:51 / 16:54:54).
final class SideCallClassifierTests: XCTestCase {
    private func message(_ role: String, _ text: String) -> JSONValue {
        .object(["role": .string(role), "content": .string(text)])
    }

    private var questionOnly: [JSONValue] {
        [message("system", "你是一个标题生成器"), message("user", "给这段对话起个标题")]
    }

    func testOneShotQuestionWithADifferentSurfaceIsASideCall() {
        XCTAssertTrue(HTTPServer.isSideCall(
            messages: questionOnly, tools: [], surfaceMatches: false))
        XCTAssertTrue(HTTPServer.isSideCall(
            messages: questionOnly, tools: nil, surfaceMatches: false))
    }

    /// A repeat of the stored question is a supplement, not an entry: the same
    /// surface with no tools and no conversation element stays the conversation.
    func testSameSurfaceIsTheConversation() {
        XCTAssertFalse(HTTPServer.isSideCall(
            messages: questionOnly, tools: [], surfaceMatches: true,
            repeatsStoredQuestion: true))
    }

    /// A real turn after a client-side compaction keeps the conversation's tools
    /// and often history; the tool list is what separates it from a side call.
    func testToolsKeepACompactedTurnInTheConversation() {
        let tools: [JSONValue] = [.object(["type": .string("function")])]
        XCTAssertFalse(HTTPServer.isSideCall(
            messages: questionOnly, tools: tools, surfaceMatches: false,
            repeatsStoredQuestion: true))
    }

    func testConversationElementKeepsTheTurn() {
        let withHistory = questionOnly + [message("assistant", "上一轮回答")]
        XCTAssertFalse(HTTPServer.isSideCall(
            messages: withHistory, tools: [], surfaceMatches: false,
            repeatsStoredQuestion: true))
    }

    /// A client can change its leading system block between turns. What keeps
    /// that request in the conversation is a real-turn shape — a tool list or a
    /// conversation element — not the question being new (ruling 2026-12-12).
    func testChangedSurfaceWithANewQuestionKeepsTheTurnAsARealTurn() {
        let tools: [JSONValue] = [.object(["type": .string("function")])]
        XCTAssertFalse(HTTPServer.isSideCall(
            messages: questionOnly, tools: tools, surfaceMatches: false))
        XCTAssertFalse(HTTPServer.isSideCall(
            messages: questionOnly + [message("assistant", "上一轮回答")],
            tools: nil, surfaceMatches: false))
    }

    /// The three structural readings decide on their own: a new question with
    /// no tools and no assistant/tool element is a one-shot call beside the
    /// conversation, whatever it asks (ruling 2026-12-12).
    func testNewQuestionWithNoToolsIsASideCall() {
        XCTAssertTrue(HTTPServer.isSideCall(
            messages: questionOnly, tools: [], surfaceMatches: false,
            repeatsStoredQuestion: false))
        XCTAssertTrue(HTTPServer.isSideCall(
            messages: questionOnly, tools: nil, surfaceMatches: false,
            repeatsStoredQuestion: false))
    }

    /// minimax 2026-12-11 17:28:25: the suggestion call opened its own session,
    /// so it matched its own surface and was booked as turn 1. The transcript in
    /// the user block is the reading that separates it from a first question.
    func testFreshSessionTranscriptIsASideCall() {
        XCTAssertTrue(HTTPServer.isSideCall(
            messages: questionOnly, tools: nil, surfaceMatches: true,
            firstSighting: true, carriesTranscript: true,
            repeatsStoredQuestion: false))
    }

    /// Without a transcript there is nothing to tell a first question from a
    /// one-shot question: the first request of a chat client stays a turn.
    func testFreshSessionQuestionIsTheConversation() {
        XCTAssertFalse(HTTPServer.isSideCall(
            messages: questionOnly, tools: nil, surfaceMatches: true,
            firstSighting: true, carriesTranscript: false,
            repeatsStoredQuestion: false))
    }

    func testTranscriptWithToolsStaysInTheConversation() {
        let tools: [JSONValue] = [.object(["type": .string("function")])]
        XCTAssertFalse(HTTPServer.isSideCall(
            messages: questionOnly, tools: tools, surfaceMatches: true,
            firstSighting: true, carriesTranscript: true,
            repeatsStoredQuestion: false))
    }

    func testBothTranscriptEnvelopesAreRecognised() {
        let tagged = """
        <conversation><turn><user>查看进展</user>\
        <assistant>已装机</assistant></turn></conversation>
        """
        XCTAssertTrue(HTTPServer.textHasTranscript(tagged))
        XCTAssertTrue(HTTPServer.textHasTranscript(
            "User: 查看进展\nAssistant: 已装机"))
        XCTAssertFalse(HTTPServer.textHasTranscript(
            "查看vericarry产品最新进展"))
        XCTAssertFalse(HTTPServer.textHasTranscript(
            "<conversation><user>只有一半"))
    }

    /// A user writing "User: hello" as a first question is not handing over a
    /// transcript. Only a line with an answer behind it is.
    func testLoneUserLineIsAQuestionNotATranscript() {
        let text = "User: 你好\n请解释这句话"
        XCTAssertFalse(HTTPServer.textHasTranscript(text))
        XCTAssertFalse(HTTPServer.isSideCall(
            messages: [message("system", "你是助手"), message("user", text)],
            tools: nil, surfaceMatches: true, firstSighting: true,
            carriesTranscript: HTTPServer.textHasTranscript(text),
            repeatsStoredQuestion: false),
            "a first question must keep its turn")
    }

    /// The conversation's surface is the leading system/developer block. The
    /// user envelopes are excluded on purpose: codex's `<environment_context>`
    /// carries a timestamp, so including them would make every turn its own
    /// surface and every side call a match.
    func testLeadingSurfaceIgnoresUserEnvelopesAndKeepsOrder() {
        let plain = [
            message("system", "system-body"),
            message("user", "问题")
        ]
        let withContext = [
            message("system", "system-body"),
            message("user", "<environment_context>t=1</environment_context>"),
            message("user", "问题")
        ]
        let laterContext = [
            message("system", "system-body"),
            message("user", "<environment_context>t=2</environment_context>"),
            message("user", "问题")
        ]
        let questionIndex = plain.count - 1
        let base = HTTPServer.leadingSurfaceFingerprint(plain, before: questionIndex).fingerprint
        XCTAssertEqual(
            HTTPServer.leadingSurfaceFingerprint(withContext, before: 2).fingerprint, base)
        XCTAssertEqual(
            HTTPServer.leadingSurfaceFingerprint(laterContext, before: 2).fingerprint, base)
        let roleSwapped = [
            message("developer", "system-body"),
            message("user", "问题")
        ]
        XCTAssertNotEqual(
            HTTPServer.leadingSurfaceFingerprint(roleSwapped, before: 1).fingerprint, base,
            "the role is part of the surface")
        let twoBlocks = [
            message("system", "system-body"),
            message("developer", "second"),
            message("user", "问题")
        ]
        let reversed = [
            message("system", "second"),
            message("developer", "system-body"),
            message("user", "问题")
        ]
        XCTAssertNotEqual(
            HTTPServer.leadingSurfaceFingerprint(twoBlocks, before: 2).fingerprint,
            HTTPServer.leadingSurfaceFingerprint(reversed, before: 2).fingerprint,
            "order is part of the surface")
        let noSurface = [message("user", "问题")]
        XCTAssertEqual(HTTPServer.leadingSurfaceFingerprint(noSurface, before: 0).roles, 0)
    }
}

/// `[ELEMENT_SPAN]`'s prefix segment is empty once the fold interval starts at
/// message 0, so it cannot say whether a render appended or rewrote. This
/// reading compares per-message shas instead. 2026-12-06: one turn boundary
/// changed the whole-span hash while every one of the 254 shared messages kept
/// its sha — exactly the case the span hash misreads.
final class RenderedShapeTests: XCTestCase {
    func testAppendKeepsEveryPreviousMessage() {
        let previous = ["aa", "bb", "cc"]
        let shape = HTTPServer.renderedShape(
            previous: previous, current: previous + ["dd", "ee"])
        XCTAssertEqual(shape.lcp, 3)
        XCTAssertEqual(shape.action, "append")
    }

    func testFirstSightIsNeitherAppendNorRewrite() {
        let shape = HTTPServer.renderedShape(previous: nil, current: ["aa"])
        XCTAssertEqual(shape.lcp, 0)
        XCTAssertEqual(shape.action, "first")
    }

    /// A title/suggestion request carries system + one user line. It shares the
    /// session key but is not a step of the conversation, so it must not become
    /// the baseline the next real turn is measured against — every real turn
    /// would then read `diverged` (qoder 11d2c671, 2026-12-11).
    func testElementlessRenderDoesNotBecomeTheBaseline() {
        VolatileElementSessions.reset()
        let session = "render-shape-side"
        _ = VolatileElementSessions.note(
            session: session, firstUserSHA: "问1", liveKeys: ["a"])
        func message(_ role: String, _ text: String) -> JSONValue {
            .object(["role": .string(role), "content": .string(text)])
        }
        let real: [JSONValue] = [
            message("system", "sys"),
            message("user", "问1"),
            message("assistant", "答1"),
        ]
        HTTPServer.traceRenderedShape(sessionID: session, rendered: real, emit: false)
        let baseline = VolatileElementSessions.renderedSHAs(session: session)
        XCTAssertEqual(baseline?.count, real.count)

        let side: [JSONValue] = [
            message("system", "sys"),
            message("user", "起个标题"),
        ]
        HTTPServer.traceRenderedShape(sessionID: session, rendered: side, emit: false)
        XCTAssertEqual(VolatileElementSessions.renderedSHAs(session: session), baseline)
        VolatileElementSessions.reset()
    }

    func testRewrittenMiddleIsDivergedAndNamesTheIndex() {
        let shape = HTTPServer.renderedShape(
            previous: ["aa", "bb", "cc"], current: ["aa", "bb", "zz"])
        XCTAssertEqual(shape.lcp, 2)
        XCTAssertEqual(shape.action, "diverged")
    }

    /// A shorter array cannot be an append even if the shared prefix matches.
    func testTruncationIsDiverged() {
        let shape = HTTPServer.renderedShape(
            previous: ["aa", "bb", "cc"], current: ["aa", "bb"])
        XCTAssertEqual(shape.lcp, 2)
        XCTAssertEqual(shape.action, "diverged")
    }
}

/// Element substitution criteria (owner 2026-12-03, gate removed).
///
/// Two structural conditions only: the rendered array is byte-identical to the
/// client's, and the digest is non-empty and differs from the original. How much
/// a digest shortens is not the loop's call: mechanical digest is deterministic,
/// millisecond, zero model calls, and a trim is still a digest. The earlier
/// "must really shrink" rule was a self-set gate and is gone.
final class ElementDigestSubstitutionTests: XCTestCase {
    private var previousHome: String?
    private var homeURL: URL!

    override func setUpWithError() throws {
        previousHome = ProcessInfo.processInfo.environment["VERICARRY_HOME"]
        homeURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(
                "vericarry-element-sub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: homeURL, withIntermediateDirectories: true)
        setenv("VERICARRY_HOME", homeURL.path, 1)
        VolatileElementSessions.reset()
    }

    override func tearDownWithError() throws {
        if let previousHome {
            setenv("VERICARRY_HOME", previousHome, 1)
        } else {
            unsetenv("VERICARRY_HOME")
        }
    }

    private func makeServer() -> HTTPServer {
        HTTPServer(
            port: 0,
            modelId: "test-model",
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                SessionCacheMetadata(
                    storageKey: "test/main", modelId: "test-model",
                    savedAt: Date(), history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    remainingLiveBranches: [])
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true }
        )
    }

    private func message(role: String, text: String) -> JSONValue {
        .object([
            "role": .string(role),
            "content": .string(text),
        ])
    }

    private func fold(
        _ server: HTTPServer, _ session: String,
        _ array: [JSONValue]
    ) -> [JSONValue] {
        server.elementFoldedMessages(
            sessionID: session, original: array, array: array,
            needIndex: array.count, recordShape: false,
            wire: "chat", windowTokens: nil)
    }

    /// Long single-line text: over the head/tail budget, under the line-count floor.
    private func longReading(_ seed: String) -> String {
        // Used for assistant text and tool-call arguments (both take a cut);
        // a tool *reading* of this shape is below the line-count floor and is
        // kept verbatim by rule v4, so it cannot be the fold fixture.
        String(repeating: seed, count: 700) + "\n" + String(repeating: seed, count: 80)
    }

    /// A log-shaped tool leg: 40 repeated build lines plus a conclusion, well
    /// over the line-count floor, so the digest folds it on first sight.
    private func foldableLeg() -> String {
        var lines = (1...40).map {
            "[\($0)/40] Compiling VeriCarryRuntimeContract File\($0).swift"
        }
        lines.append("error: build stopped")
        lines.append("BUILD FAILED in 12.4s")
        return lines.joined(separator: "\n")
    }

    /// The fold is a function of the array, not of what arrived before it: an
    /// element folds the round it arrives, not the round after.
    func testElementFoldsTheRoundItArrives() {
        let server = makeServer()
        let session = "element-first-sight"
        let original: [JSONValue] = [
            message(role: "system", text: "sys"),
            message(role: "user", text: "问1"),
            message(role: "tool", text: foldableLeg()),
            message(role: "user", text: "问2"),
        ]

        let folded = fold(server, session, original)

        XCTAssertEqual(folded.count, original.count, "element count unchanged")
        XCTAssertLessThan(
            folded[2].object?["content"]?.string?.count ?? .max,
            original[2].object?["content"]?.string?.count ?? 0,
            "the tool element folds on first sight")
        XCTAssertEqual(folded[0].object?["content"]?.string, "sys")
        XCTAssertEqual(folded[1].object?["content"]?.string, "问1")
        XCTAssertEqual(folded[3].object?["content"]?.string, "问2")
    }

    /// The fold retains nothing: two passes over the same array produce the same
    /// bytes because the digest is a function of the raw text, not of prior state.
    func testFoldIsPureAcrossCalls() {
        let server = makeServer()
        let session = "element-cache-pure"
        let array: [JSONValue] = [
            message(role: "user", text: "问1"),
            message(role: "tool", text: longReading("读数")),
            message(role: "assistant", text: longReading("回答")),
        ]

        let first = fold(server, session, array)
        let second = fold(server, session, array)
        XCTAssertEqual(first, second, "no retained state may change the bytes")
    }

    /// Tool-call arguments are part of the prompt and carry most of its bytes;
    /// they fold like content, and the call keeps id, name and position.
    func testToolCallArgumentsFoldAndKeepIdentity() {
        let server = makeServer()
        let session = "element-tool-call-args"
        let arguments = longReading("参数")
        let array: [JSONValue] = [
            message(role: "user", text: "问1"),
            .object([
                "role": .string("assistant"),
                "content": .string(""),
                "tool_calls": .array([
                    .object([
                        "id": .string("call-1"),
                        "type": .string("function"),
                        "function": .object([
                            "name": .string("read_file"),
                            "arguments": .string(arguments),
                        ]),
                    ]),
                ]),
            ]),
        ]

        let folded = fold(server, session, array)

        guard case .array(let calls)? = folded[1].object?["tool_calls"],
              let call = calls.first?.object,
              let function = call["function"]?.object
        else { return XCTFail("tool_calls shape must survive the fold") }
        XCTAssertEqual(call["id"]?.string, "call-1")
        XCTAssertEqual(function["name"]?.string, "read_file")
        XCTAssertLessThan(
            function["arguments"]?.string?.count ?? .max, arguments.count,
            "arguments fold like content")
        XCTAssertEqual(folded.count, array.count)
    }

    /// A message that already carries a digest is left alone: folding a summary
    /// again would put two levels of summary in one slot and move every round.
    func testRenderedDigestIsNotFoldedAgain() {
        let server = makeServer()
        let session = "element-double-fold"
        let digest = "[Earlier turn t3 digest] " + longReading("摘要")
        let array: [JSONValue] = [
            message(role: "user", text: "问1"),
            message(role: "assistant", text: digest),
        ]

        let folded = fold(server, session, array)

        XCTAssertEqual(folded[1].object?["content"]?.string, digest)
    }

    /// Below the fold floor the digest is the element itself; identity writes
    /// nothing and changes nothing.
    func testShortElementIsIdentity() {
        let server = makeServer()
        let session = "element-identity"
        let array: [JSONValue] = [
            message(role: "user", text: "问1"),
            message(role: "assistant", text: "好的"),
        ]

        let folded = fold(server, session, array)

        XCTAssertEqual(folded, array)
    }
}
