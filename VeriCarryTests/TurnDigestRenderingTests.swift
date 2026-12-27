import Foundation
import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

/// The pure element-level digest rules live in `TurnDigestRendering` so they can
/// be exercised without building an HTTPServer or touching a database.
final class TurnDigestRenderingTests: XCTestCase {
    private func message(_ role: String, _ text: String) -> JSONValue {
        .object(["role": .string(role), "content": .string(text)])
    }

    func testElementKeyIsStableAndRoleSensitive() {
        let sha = TurnDigestText.sourceSHA256("answer")
        let key = TurnDigestRendering.elementKey(role: "assistant", textSHA256: sha)
        XCTAssertEqual(key, TurnDigestRendering.elementKey(role: "assistant", textSHA256: sha))
        XCTAssertNotEqual(key, TurnDigestRendering.elementKey(role: "tool", textSHA256: sha))
        XCTAssertNotEqual(
            key,
            TurnDigestRendering.elementKey(
                role: "assistant", textSHA256: TurnDigestText.sourceSHA256("other")))
    }

    func testElementKeysCoverOnlyAssistantAndToolWithText() {
        let keys = TurnDigestRendering.elementKeys(in: [
            message("system", "trunk"),
            message("user", "question"),
            message("assistant", "answer"),
            message("assistant", ""),
            message("tool", "tool-output"),
        ])
        XCTAssertEqual(keys, [
            TurnDigestRendering.elementKey(
                role: "assistant", textSHA256: TurnDigestText.sourceSHA256("answer")),
            TurnDigestRendering.elementKey(
                role: "tool", textSHA256: TurnDigestText.sourceSHA256("tool-output")),
        ])
    }

    func testSubstitutingElementTextReplacesStringAndMergesTextParts() {
        let replaced = TurnDigestRendering.substitutingElementText(
            message("assistant", "raw answer"), with: "[digest]")
        XCTAssertEqual(replaced, message("assistant", "[digest]"))

        let parts: JSONValue = .object([
            "role": .string("assistant"),
            "content": .array([
                .object(["type": .string("text"), "text": .string("a")]),
                .object(["type": .string("text"), "text": .string("b")]),
            ]),
        ])
        XCTAssertEqual(
            TurnDigestRendering.substitutingElementText(parts, with: "[digest]"),
            .object([
                "role": .string("assistant"),
                "content": .array([
                    .object(["type": .string("text"), "text": .string("[digest]")]),
                ]),
            ]))

        // A part array with an image: the text part takes the digest, the image
        // part stays where it was.
        let image: JSONValue = .object([
            "role": .string("user"),
            "content": .array([
                .object(["type": .string("text"), "text": .string("look")]),
                .object(["type": .string("image_url"), "image_url": .object(["url": .string("data:AA")])]),
            ]),
        ])
        let replacedImage = TurnDigestRendering.substitutingElementText(image, with: "[digest]")
        let imageParts = replacedImage?.object?["content"]?.array
        XCTAssertEqual(imageParts?.count, 2)
        XCTAssertEqual(imageParts?[0].object?["text"]?.string, "[digest]")
        XCTAssertEqual(imageParts?[1].object?["type"]?.string, "image_url")
        // A media-only array gets the digest in front; a bare number is refused.
        let mediaOnly: JSONValue = .object([
            "role": .string("user"),
            "content": .array([
                .object(["type": .string("image_url"), "image_url": .object(["url": .string("data:AA")])]),
            ]),
        ])
        XCTAssertEqual(
            TurnDigestRendering.substitutingElementText(mediaOnly, with: "[d]")?
                .object?["content"]?.array?.first?.object?["text"]?.string, "[d]")
        XCTAssertNil(TurnDigestRendering.substitutingElementText(
            .object(["role": .string("user"), "content": .number(1)]), with: "[digest]"))
    }

    /// Prefixing keeps a part array a part array: one leading text part, the
    /// client's own parts behind it, and messageText identical to the string form.
    func testPrefixingContentKeepsPartsAndSameMessageText() {
        let stringContent = TurnDigestRendering.prefixingContent(.string("body"), with: "block")
        XCTAssertEqual(stringContent, .string("block\n\nbody"))

        let array: JSONValue = .array([
            .object(["type": .string("text"), "text": .string("body")]),
            .object(["type": .string("image_url"), "image_url": .object(["url": .string("data:AA")])]),
        ])
        let prefixed = TurnDigestRendering.prefixingContent(array, with: "block")
        XCTAssertEqual(prefixed.array?.count, 3)
        XCTAssertEqual(prefixed.array?.first?.object?["text"]?.string, "block\n\n")
        XCTAssertEqual(prefixed.messageText, stringContent.messageText)
        XCTAssertEqual(prefixed.questionText, stringContent.questionText)
    }

    /// Chat clients that spell text parts `input_text`/`output_text` must see the
    /// digest replace the text. `messageText` reads `text` off any part, so a
    /// narrower text check here would prepend the digest beside the raw text
    /// (and keep the raw bytes) instead of replacing it.
    func testSubstitutingElementContentTreatsResponsesTextSpellingsAsText() {
        let message: JSONValue = .object([
            "role": .string("assistant"),
            "content": .array([
                .object(["type": .string("output_text"), "text": .string("raw answer")]),
                .object([
                    "type": .string("image_url"),
                    "image_url": .object(["url": .string("data:AA")]),
                ]),
            ]),
        ])
        let replaced = TurnDigestRendering.substitutingElementText(message, with: "[digest]")
        let parts = replaced?.object?["content"]?.array
        XCTAssertEqual(parts?.count, 2)
        XCTAssertEqual(parts?[0].object?["type"]?.string, "output_text")
        XCTAssertEqual(parts?[0].object?["text"]?.string, "[digest]")
        XCTAssertEqual(parts?[1].object?["type"]?.string, "image_url")
        XCTAssertEqual(replaced?.object?["content"]?.messageText, "[digest]")

        let input: JSONValue = .object([
            "role": .string("user"),
            "content": .array([
                .object(["type": .string("input_text"), "text": .string("look")]),
            ]),
        ])
        XCTAssertEqual(
            TurnDigestRendering.substitutingElementText(input, with: "[d]")?
                .object?["content"]?.array?[0].object?["text"]?.string, "[d]")
        XCTAssertEqual(
            TurnDigestRendering.substitutingElementText(input, with: "[d]")?
                .object?["content"]?.array?.count, 1)
    }

    func testSubstitutingToolCallArgumentsShrinksOnlyArguments() {
        let call: JSONValue = .object([
            "role": .string("assistant"),
            "content": .string(""),
            "tool_calls": .array([
                .object([
                    "id": .string("call-1"),
                    "type": .string("function"),
                    "function": .object([
                        "name": .string("lookup"),
                        "arguments": .string(#"{"q":"long"}"#),
                    ]),
                ]),
            ]),
        ])
        let replaced = TurnDigestRendering.substitutingToolArgs(
            call, digests: ["[digest]"])
        let callObject = replaced?.object?["tool_calls"]?.array?.first?.object
        XCTAssertEqual(callObject?["id"]?.string, "call-1")
        XCTAssertEqual(callObject?["function"]?.object?["name"]?.string, "lookup")
        XCTAssertEqual(callObject?["function"]?.object?["arguments"]?.string, "[digest]")
        XCTAssertNil(TurnDigestRendering.substitutingToolArgs(
            call, digests: ["[digest]", "[extra]"]))
    }

    func testCarriesDigestRecognisesKnownHeaders() {
        XCTAssertTrue(TurnDigestRendering.carriesDigest("[Earlier turn 3]"))
        XCTAssertTrue(TurnDigestRendering.carriesDigest("[Compacted turns 3-5]"))
        XCTAssertTrue(TurnDigestRendering.carriesDigest("[元素摘要 v1]"))
        XCTAssertTrue(TurnDigestRendering.carriesDigest("[leg v1]"))
        XCTAssertFalse(TurnDigestRendering.carriesDigest("raw answer"))
    }

    func testRenderedShapeDistinguishesAppendFromRewrite() {
        XCTAssertEqual(
            TurnDigestRendering.renderedShape(previous: nil, current: ["aa"]).action, "first")
        XCTAssertEqual(
            TurnDigestRendering.renderedShape(
                previous: ["aa", "bb"], current: ["aa", "bb", "cc"]).action, "append")
        let rewritten = TurnDigestRendering.renderedShape(
            previous: ["aa", "bb"], current: ["aa", "xx"])
        XCTAssertEqual(rewritten.lcp, 1)
        XCTAssertEqual(rewritten.action, "diverged")
    }

    func testIsStaleEnvironmentGapOnlyMatchesEnvelopeOnlyUserMessages() {
        let messages = [
            message("developer", "trunk"),
            message("user", "<environment_context>\n<cwd>/tmp/w</cwd>\n</environment_context>"),
            message("user", "Q1"),
        ]
        XCTAssertTrue(TurnDigestRendering.isStaleEnvironmentGap(messages, from: 1, to: 2))
        XCTAssertFalse(TurnDigestRendering.isStaleEnvironmentGap(messages, from: 1, to: 3))
        XCTAssertFalse(TurnDigestRendering.isStaleEnvironmentGap(messages, from: 0, to: 1))
    }

    /// The engine commits the reply through the same pure fold the renderer
    /// applies to the client's next echo. Storing the raw reply while the echo
    /// renders as a digest failed the continuity prefix gate at that index and
    /// forced a full cold prefill (trace 2026-12-19 23:56:37, index 21).
    func testFoldedElementTextIsTheCommittedAssistantEchoForm() {
        let raw = "...\n\n" + (0..<10).map {
            "第\($0)句：这是用于验证元素摘要折叠的长回复，包含数字 \($0) 和 /tmp/model-roots/path。"
        }.joined()
        let committed = TurnDigestRendering.foldedElementText(
            role: "assistant", text: raw)
        XCTAssertTrue(committed.hasPrefix("[元素摘要·assistant 原文 \(raw.count) 字"),
                      committed)
        XCTAssertLessThan(committed.count, raw.count)
        // The next request's render of the client's echo must land on the same
        // bytes: the fold is pure and idempotent.
        XCTAssertEqual(
            TurnDigestRendering.foldedElementText(role: "assistant", text: raw),
            committed)
        XCTAssertEqual(
            TurnDigestRendering.foldedElementText(role: "assistant", text: committed),
            committed)
    }

    func testFoldedElementTextLeavesShortAndAlreadyDigestElementsAlone() {
        XCTAssertEqual(
            TurnDigestRendering.foldedElementText(role: "assistant", text: "..."),
            "...")
        // The renderer trims every element it visits; the commit must store the
        // trimmed form so the next request's exact echo comparison matches.
        XCTAssertEqual(
            TurnDigestRendering.foldedElementText(role: "assistant", text: "...\n\n"),
            "...")
        XCTAssertEqual(
            TurnDigestRendering.foldedElementText(role: "assistant", text: ""),
            "")
        XCTAssertEqual(
            TurnDigestRendering.foldedElementText(role: "assistant", text: "   \n"),
            "   \n")
        let digest = "[元素摘要·assistant 原文 3 字，保留 1/1 句]\n..."
        XCTAssertEqual(
            TurnDigestRendering.foldedElementText(role: "assistant", text: digest),
            digest)
        XCTAssertEqual(
            TurnDigestRendering.foldedElementText(role: "tool", text: "[leg v3 命令]"),
            "[leg v3 命令]")
    }
}
