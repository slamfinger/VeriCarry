import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

final class HTTPChatParamsTests: XCTestCase {
    func testModelSelectorDefaultsLocallyAndAcceptsRegisteredCloudModel() {
        let server = makeServer(additionalModels: {
            [["id": "reasoning-model", "object": "model"]]
        })

        let local = server.parseChatParams([
            "messages": [["role": "user", "content": "local"]],
        ])
        XCTAssertEqual(local?.5.requestedModelID, "test-org/test-model")

        let cloud = server.parseChatParams([
            "model": "reasoning-model",
            "messages": [["role": "user", "content": "remote"]],
        ])
        XCTAssertEqual(cloud?.5.requestedModelID, "reasoning-model")
    }

    /// Old `cloud:<model>` configs get the prefix stripped at the entry and route as usual — an
    /// old config must not bounce on a rename. Routing looks for "/" in the id, not the prefix.
    func testLegacyCloudPrefixIsNormalizedAndRouteFollowsTheIDShape() {
        let server = makeServer(additionalModels: {
            [["id": "reasoning-model", "object": "model"]]
        })

        let legacy = server.parseChatParams([
            "model": "cloud:reasoning-model",
            "messages": [["role": "user", "content": "old config"]],
        ])
        XCTAssertEqual(
            legacy?.5.requestedModelID, "reasoning-model",
            "废弃前缀在入口剥掉，落到目录里的裸名")

        XCTAssertTrue(ModelRouteID.isCloud("reasoning-model"))
        XCTAssertTrue(ModelRouteID.isCloud("cloud:reasoning-model"), "旧写法也判云端")
        XCTAssertFalse(
            ModelRouteID.isCloud("mlx-community/Ornith-1.5-35B-A3B-MLX-4bit"),
            "带 / 的是本地 HF org/name")
        XCTAssertFalse(
            ModelRouteID.isCloud(ModelRouteID.informationSpace),
            "信息空间宿主的伪 id 不是模型，两侧都不算")
        XCTAssertFalse(
            ModelRouteID.isCloud(ModelRouteID.localAlias),
            "代称 local 不是云端模型名：它指向此刻在服务的本地模型")
        XCTAssertFalse(ModelRouteID.isCloud(""))
        XCTAssertEqual(
            ModelRouteID.normalize("  cloud:reasoning-model  "), "reasoning-model")
        XCTAssertEqual(ModelRouteID.normalize("org/name"), "org/name")
    }

    /// Aliases are swapped for the real id at the entry: downstream ownership, digest and branch
    /// criteria never see `local`, so the ledger gains no model name belonging to no side.
    func testLocalAliasResolvesToTheServingModel() {
        ModelArbitration.settle(loaded: "org/serving", engine: "mlx")
        defer { ModelArbitration.forget() }
        let server = makeServer(additionalModels: {
            [["id": "org/serving", "object": "model"]]
        })
        let parsed = server.parseChatParams([
            "model": "local",
            "messages": [["role": "user", "content": "hello"]],
        ])
        XCTAssertEqual(parsed?.5.requestedModelID, "org/serving")
    }

    /// A name nobody serves is refused, not pinned to the local engine: answering
    /// under another model's name forges the evidence (an unknown cloud id that
    /// came back as the local 35B reads as that cloud model's answer). A name a
    /// provider does list keeps its own route.
    func testUnknownModelLabelIsRefusedNotPinned() {
        ModelArbitration.settle(loaded: "org/serving", engine: "mlx")
        defer { ModelArbitration.forget() }
        let server = makeServer(additionalModels: {
            [["id": "org/serving", "object": "model"],
             ["id": "reasoning-model", "object": "model"]]
        })
        let parsed = server.parseChatParams([
            "model": "some-client-hardcoded-name",
            "messages": [["role": "user", "content": "hello"]],
        ])
        XCTAssertNil(parsed, "an unknown name is refused, never served as the local model")

        let cloud = server.parseChatParams([
            "model": "reasoning-model",
            "messages": [["role": "user", "content": "hello"]],
        ])
        XCTAssertEqual(cloud?.5.requestedModelID, "reasoning-model")
    }

    func testUnknownOrMalformedExplicitModelIsRejected() {
        let server = makeServer(additionalModels: {
            [["id": "reasoning-model", "object": "model"]]
        })
        let messages: [String: Any] = [
            "messages": [["role": "user", "content": "hello"]],
        ]
        var unknown = messages
        unknown["model"] = "not-registered"
        XCTAssertNil(server.parseChatParams(unknown))
        var malformed = messages
        malformed["model"] = 42
        XCTAssertNil(server.parseChatParams(malformed))
    }

    /// A name this host never routed is not answered under the serving model's
    /// name: the caller probes providers, and a name nobody lists is refused.
    func testUnknownModelIsProbedWithItsNormalizedName() async {
        let recorder = ProbeRecorder(answers: ["probe-me": .listed])
        let server = makeServer(unknownModelProbe: { await recorder.probe($0) })

        let refusal = await server.resolveRequestedModel(
            ["model": "  cloud:probe-me ", "messages": []])

        XCTAssertNil(refusal)
        XCTAssertEqual(recorder.seen, ["probe-me"])
    }

    func testUnknownModelNoProviderListsIsRefusedUnderItsOwnName() async {
        ModelArbitration.settle(loaded: "org/serving", engine: "mlx")
        defer { ModelArbitration.forget() }
        let server = makeServer(unknownModelProbe: { _ in .notListed })

        let refusal = await server.resolveRequestedModel(
            ["model": "gpt-unknown", "messages": []])

        let message = try? XCTUnwrap(refusal)
        XCTAssertTrue(message?.contains("gpt-unknown") == true)
        XCTAssertFalse(
            message?.contains("org/serving") == true,
            "答不上来的名字不能被钉到正在服务的本地模型上")
    }

    /// No probe wired (a host with no cloud side at all) is the same refusal, not
    /// a fallback to whatever is serving.
    func testUnknownModelWithoutProbeIsRefused() async {
        let server = makeServer()
        let refusal = await server.resolveRequestedModel(["model": "not-registered"])
        XCTAssertNotNil(refusal)
    }

    /// A provider that could not be reached is not evidence that the model name
    /// is wrong: it must be a retryable 503, not a stable 404.
    func testUnavailableProviderProbeIsRetryableRefusal() async {
        let server = makeServer(unknownModelProbe: {
            _ in .unavailable(reason: "Provider A: offline")
        })
        let refusal = await server.resolveRequestedModelRefusal(
            ["model": "deepseek-v4.1-flash-1214", "messages": []])
        XCTAssertEqual(refusal?.status, 503)
        XCTAssertTrue(refusal?.message.contains("deepseek-v4.1-flash-1214") == true)
        XCTAssertFalse(
            refusal?.message.contains("no configured cloud provider lists it") == true)
    }

    /// Known ids and the `local` alias never reach the provider list.
    func testKnownModelAndLocalAliasSkipProbing() async {
        let recorder = ProbeRecorder(answers: [:])
        let server = makeServer(
            additionalModels: { [["id": "reasoning-model", "object": "model"]] },
            unknownModelProbe: { await recorder.probe($0) })

        let known = await server.resolveRequestedModel(["model": "reasoning-model"])
        XCTAssertNil(known)
        let alias = await server.resolveRequestedModel(["model": "local"])
        XCTAssertNil(alias)
        XCTAssertEqual(recorder.seen, [])
    }

    /// A model declared on another wire is refused with the wire it does have,
    /// read from the routing table — no hard-coded endpoint list. A name no wire
    /// declares (a local model) is not refused here: the local path keeps it.
    func testWireMismatchRefusalNamesTheDeclaredWire() {
        let server = makeServer(cloudModelWiresProvider: { modelID in
            modelID == "qwen3.8-max" ? [.responses] : []
        })
        let refusal = server.cloudWireMismatchRefusal("qwen3.8-max", wire: .anthropic)
        XCTAssertEqual(refusal?.status, 400)
        XCTAssertTrue(refusal?.message.contains("responses (/v1/responses)") == true)
        XCTAssertTrue(refusal?.message.contains("Anthropic Messages") == true)
        XCTAssertNil(server.cloudWireMismatchRefusal("qwen3.8-max", wire: .responses))
        XCTAssertNil(server.cloudWireMismatchRefusal("local", wire: .anthropic))
    }

    func testMalformedModelFieldIsRefusedBeforeProbing() async {
        let recorder = ProbeRecorder(answers: [:])
        let server = makeServer(unknownModelProbe: { await recorder.probe($0) })

        let number = await server.resolveRequestedModel(["model": 42])
        XCTAssertEqual(number, "model must be a string")
        let blank = await server.resolveRequestedModel(["model": "   "])
        XCTAssertEqual(blank, "model must be a non-empty string")
        let absent = await server.resolveRequestedModel(["messages": []])
        XCTAssertNil(absent)
        XCTAssertEqual(recorder.seen, [])
    }

    func testResponsesModelSelectorUsesCloudRouteButRejectsLocalContinuation() {
        let server = makeServer(additionalModels: {
            [["id": "reasoning-model", "object": "model"]]
        })

        let cloud = server.parseResponsesParams([
            "model": "reasoning-model",
            "input": "read the current brief",
        ])
        XCTAssertEqual(cloud?.config.requestedModelID, "reasoning-model")

        XCTAssertNil(server.parseResponsesParams([
            "model": "unknown-cloud-model",
            "input": "must not silently select local",
        ]))
        XCTAssertNil(server.parseResponsesParams([
            "model": "reasoning-model",
            "input": "continue local branch",
            "fork_from_branch": "main",
        ]))
    }

    func testResponsesReasoningEffortIsRouteScoped() throws {
        let server = makeServer(additionalModels: {
            [["id": "reasoning-model", "object": "model"]]
        })

        // A local tier is coerced, not refused. Refusing it made every real
        // codex client unusable: codex sends `high` by default, and the local
        // engine has one on/off thinking switch (measured 2026-12-01 14:54,
        // "Unsupported reasoning effort: high" against a loaded local model).
        let localHigh = try XCTUnwrap(server.parseResponsesParams([
            "input": "local high is coerced",
            "reasoning": ["effort": "high"],
        ]))
        XCTAssertTrue(localHigh.config.disableThinking)
        XCTAssertNil(localHigh.config.reasoningEffort)

        let remote = try XCTUnwrap(server.parseResponsesParams([
            "model": "reasoning-model",
            "input": "remote high must forward",
            "reasoning": ["effort": "high"],
        ]))
        XCTAssertEqual(remote.config.reasoningEffort, "high")

        // Forwarded tiers are not filtered here. The client may send a tier
        // VeriCarry has never seen (codex offers max; other clients offer three),
        // and the provider owns that enum. VeriCarry records what it forwarded.
        let passthrough = try XCTUnwrap(server.parseResponsesParams([
            "model": "reasoning-model",
            "input": "unknown tier passes through",
            "reasoning": ["effort": "turbo"],
        ]))
        XCTAssertEqual(passthrough.config.reasoningEffort, "turbo")

        let localNone = try XCTUnwrap(server.parseResponsesParams([
            "input": "local none remains local",
            "reasoning": ["effort": "none"],
        ]))
        XCTAssertNil(localNone.config.reasoningEffort)
        XCTAssertEqual(localNone.config.disableThinking, true)
    }

    func testResponsesReasoningTraceNamesRequestedAppliedAndDisposition() {
        let line = HTTPServer.responsesReasoningTraceLine(
            requested: "high",
            applied: "reasoning_effort=high",
            disposition: .applied,
            route: "reasoning-model")
        XCTAssertTrue(line.contains("requested=high"))
        XCTAssertTrue(line.contains("applied=reasoning_effort=high"))
        XCTAssertTrue(line.contains("disposition=applied"))
        XCTAssertTrue(line.contains("route=reasoning-model"))
    }

    /// Reasoning fields ask for an effort tier, not for thinking to be turned
    /// off: local routes follow the model's `disableThinking` unless the client
    /// writes the explicit `enable_thinking` / `disable_thinking` switch.
    func testModelDisableThinkingIsRespectedUnlessExplicitlyOverridden() throws {
        var modelConfig = ModelConfig()
        modelConfig.disableThinking = false
        let thinkingModel = makeServer(baseConfigProvider: { modelConfig })

        let responses = try XCTUnwrap(thinkingModel.parseResponsesParams([
            "input": "reasoning tier must not flip the model switch",
            "reasoning": ["effort": "high"],
        ]))
        XCTAssertFalse(responses.config.disableThinking)
        XCTAssertNil(responses.config.reasoningEffort)

        let chat = try XCTUnwrap(thinkingModel.parseChatParams([
            "messages": [["role": "user", "content": "chat tier"]],
            "reasoning_effort": "high",
        ]))
        XCTAssertFalse(chat.5.disableThinking)
        XCTAssertNil(chat.5.reasoningEffort)

        let explicitDisable = try XCTUnwrap(thinkingModel.parseChatParams([
            "messages": [["role": "user", "content": "explicit disable"]],
            "reasoning_effort": "high",
            "disable_thinking": true,
        ]))
        XCTAssertTrue(explicitDisable.5.disableThinking)

        let disabledModel = makeServer()
        let explicitEnable = try XCTUnwrap(disabledModel.parseResponsesParams([
            "input": "explicit enable wins over the model switch",
            "reasoning": ["effort": "high"],
            "enable_thinking": true,
        ]))
        XCTAssertFalse(explicitEnable.config.disableThinking)
    }

    func testCloudModelCannotClaimLocalContinuationAuthority() {
        let server = makeServer(additionalModels: {
            [["id": "reasoning-model", "object": "model"]]
        })
        XCTAssertTrue(server.usesLocalSnapshotFeatures(
            ["fork_from_branch": "main"], requestedModelID: "reasoning-model"))
        XCTAssertFalse(server.usesLocalSnapshotFeatures(
            [:], requestedModelID: "reasoning-model"))
        XCTAssertFalse(server.usesLocalSnapshotFeatures(
            ["fork_from_branch": "main"], requestedModelID: "test-org/test-model"))
    }

    func testNullToolsDoesNotThrowAndParsesAsNil() {
        let server = HTTPServer(
            port: 0,
            modelId: "test-org/test-model",
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                SessionCacheMetadata(
                    storageKey: "test/main",
                    modelId: "test-org/test-model",
                    savedAt: Date(),
                    history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    remainingLiveBranches: [])
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true }
        )

        let parsed = server.parseChatParams([
            "messages": [["role": "user", "content": "ok"]],
            "tools": NSNull(),
        ])

        XCTAssertNotNil(parsed)
        XCTAssertNil(parsed?.4)
    }

    /// #8 regression: messages went from a data→JSONDecoder round trip to JSONValue.any element
    /// conversion. Lock in type fidelity — bool/number/nested array/arguments strings, all kept.
    func testMessagesConversionPreservesTypesAndStructure() {
        let server = makeServer()

        let parsed = server.parseChatParams([
            "messages": [
                ["role": "system", "content": "sys"],
                ["role": "user", "content": [["type": "text", "text": "hello"]]],
                ["role": "assistant", "content": "", "tool_calls": [
                    ["id": "call-1", "type": "function",
                     "function": ["name": "f", "arguments": "{\"x\":true}"]],
                ]],
                ["role": "tool", "content": "result", "tool_call_id": "call-1",
                 "ok": true, "score": 7],
            ],
        ])

        let messages = try! XCTUnwrap(parsed?.3)
        XCTAssertEqual(messages.count, 4)

        guard case .object(let system) = messages[0] else { return XCTFail("system shape") }
        XCTAssertEqual(system["role"], .string("system"))

        guard case .object(let user) = messages[1],
              case .array(let parts)? = user["content"],
              parts.count == 1,
              case .object(let part)? = parts.first,
              case .string("hello")? = part["text"] else { return XCTFail("multimodal shape") }

        guard case .object(let assistant) = messages[2],
              case .array(let calls)? = assistant["tool_calls"],
              case .object(let call)? = calls.first,
              case .object(let function)? = call["function"],
              case .string(let rawArguments)? = function["arguments"] else {
            return XCTFail("tool_calls shape")
        }
        XCTAssertEqual(rawArguments, "{\"x\":true}")

        guard case .object(let tool) = messages[3] else { return XCTFail("tool shape") }
        XCTAssertEqual(tool["ok"], .bool(true))
        XCTAssertEqual(tool["score"], .number(7))
        XCTAssertEqual(tool["tool_call_id"], .string("call-1"))
    }

    /// #8 regression: degenerate inputs behave as the old decode path did.
    func testMessagesDegenerateInputsPreserveOldBehavior() {
        let server = makeServer()

        XCTAssertNil(server.parseChatParams(["messages": "hello"]))
        XCTAssertNil(server.parseChatParams(["messages": ["role": "user"]]))
        XCTAssertNil(server.parseChatParams(["messages": []]))
        XCTAssertNil(server.parseChatParams([:]))

        // Non-object elements are still accepted and turned into the matching JSONValue (as before)
        let parsed = server.parseChatParams(["messages": ["plain"]])
        XCTAssertEqual(parsed?.3, [.string("plain")])
    }

    /// Off-list fields (logprobs/stop/future_option…) are no longer rejected: VeriCarry only forwards,
    /// unknown fields are logged then ignored. The old criterion, XCTAssertNil(parse), was a gate.
    func testUnsupportedChatFieldsAreIgnoredNotRejected() {
        let server = makeServer()
        let messages: [String: Any] = [
            "messages": [["role": "user", "content": "hello"]],
        ]

        let unsupportedFields: [(String, Any)] = [
            ("logprobs", true),
            ("top_logprobs", 2),
            ("stop", ["stop"]),
            ("future_option", NSNull()),
        ]
        for (field, value) in unsupportedFields {
            var request = messages
            request[field] = value
            XCTAssertNotNil(server.parseChatParams(request), field)
        }
    }

    func testUnsupportedChatFieldsAreReportedInStableOrder() {
        let request: [String: Any] = [
            "messages": [["role": "user", "content": "hello"]],
            "top_logprobs": 2,
            "logprobs": false,
        ]

        XCTAssertEqual(
            HTTPServer.unsupportedChatFields(in: request),
            ["logprobs", "top_logprobs"])
    }

    func testZCodeDisabledReasoningProfileRemainsAccepted() {
        let server = makeServer()
        let parsed = server.parseChatParams([
            "model": "test-org/test-model",
            "messages": [["role": "user", "content": "hello"]],
            "thinking": ["type": "disabled"],
            "enable_thinking": false,
            "reasoning_effort": "none",
            "reasoning": ["effort": "none"],
            "max_completion_tokens": 93535,
        ])

        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.5.disableThinking, true)
        XCTAssertEqual(parsed?.5.maxTokens, 93535)
    }

    /// Advisory values were refused outright on the local route. That was a
    /// gate in admission, not a guardrail: nothing downstream reads the tier
    /// and real clients send one every turn (measured 2026-12-02, ZCode's
    /// `reasoning_effort:"max"` got a 400 before generation). Values are
    /// coerced now; only shapes that cannot be read at all are refused.
    func testChatAdvisoryValuesAreCoercedNotRefused() {
        let server = makeServer()
        let messages: [String: Any] = [
            "messages": [["role": "user", "content": "hello"]],
        ]
        // nil expectation = "admitted, switch left as the server configured it".
        let coerced: [(String, Any, Bool?)] = [
            ("reasoning", ["effort": "high"], true),
            ("reasoning", ["effort": "none", "summary": "auto"], true),
            ("reasoning_effort", "auto", true),
            ("reasoning_effort", "max", true),
            ("thinking", ["type": "enabled"], nil),
            ("thinking", ["type": "disabled", "budget_tokens": 0], true),
            ("reasoning", ["effort": "none", "enabled": true], true),
        ]
        for (field, value, disableThinking) in coerced {
            var request = messages
            request[field] = value
            let parsed = server.parseChatParams(request)
            XCTAssertNotNil(parsed, field)
            if let disableThinking {
                XCTAssertEqual(parsed?.5.disableThinking, disableThinking, field)
            }
        }

        // Unreadable shapes still earn a refusal.
        let unreadable: [(String, Any)] = [
            ("reasoning_effort", 3),
            ("thinking", "enabled"),
            ("reasoning", "high"),
            ("enable_thinking", "yes"),
        ]
        for (field, value) in unreadable {
            var request = messages
            request[field] = value
            XCTAssertNil(server.parseChatParams(request), field)
        }

        // Explicit contradiction, not a value judgement: no effort but think
        // anyway. Refused rather than resolved by a silent winner.
        XCTAssertNil(server.parseChatParams([
            "messages": messages["messages"]!,
            "reasoning_effort": "none",
            "enable_thinking": true,
        ]))
        XCTAssertNil(server.parseChatParams([
            "messages": messages["messages"]!,
            "reasoning": ["effort": "none"],
            "enable_thinking": true,
        ]))
    }

    func testStreamOptionsAreValidated() {
        let server = makeServer()
        let messages: [String: Any] = [
            "messages": [["role": "user", "content": "hello"]],
        ]

        XCTAssertNotNil(server.parseChatParams([
            "messages": messages["messages"]!,
            "stream": true,
            "stream_options": ["include_usage": true],
        ]))
        XCTAssertNil(server.parseChatParams([
            "messages": messages["messages"]!,
            "stream": false,
            "stream_options": ["include_usage": true],
        ]))
        XCTAssertNil(server.parseChatParams([
            "messages": messages["messages"]!,
            "stream": true,
            "stream_options": ["include_usage": "yes"],
        ]))
        XCTAssertNil(server.parseChatParams([
            "messages": messages["messages"]!,
            "stream": true,
            "stream_options": ["include_usage": true, "unknown": true],
        ]))
    }

    func testSupportedChatFieldsRemainAccepted() {
        let server = makeServer()
        let parsed = server.parseChatParams([
            "model": "test-org/test-model",
            "messages": [["role": "user", "content": "hello"]],
            "tools": [["type": "function", "function": ["name": "record_segment"]]],
            "tool_choice": "auto",
            "stream": true,
            "stream_options": ["include_usage": true],
            "agent_id": "owner",
            "session_id": "session-1",
            "conversation_id": "conversation-1",
            "thread_id": "thread-1",
            "threadId": "thread-1",
            "branch_id": "main",
            "logical_branch_id": "main",
            "request_id": "request-1",
            "metadata": ["vericarry_request_scope": "internal"],
            "client_metadata": ["session_id": "session-1"],
            "fork_from_branch": "main",
            "root_id": "owner:root-1",
            "root_ids": ["owner:root-1"],
            "max_completion_tokens": 16,
            "max_tokens": 16,
            "temperature": 0,
            "top_p": 0.9,
            "top_k": 20,
            "min_p": 0.05,
            "repeat_penalty": 1.05,
            "presence_penalty": 0,
            "disable_thinking": false,
            "enable_thinking": true,
            "kvCache": ["strategy": "prefix"],
        ])

        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.5.maxTokens, 16)
        // Only a client-set cap counts as "given"; cloud forwarding keys max_tokens off that.
        XCTAssertEqual(parsed?.5.requestedMaxTokens, 16)
        XCTAssertEqual(parsed?.5.temperature, 0)
        XCTAssertEqual(parsed?.5.topK, 20)
    }

    /// Eligibility is declared, never inferred: a small output cap is a short
    /// answer, not a label. Reading the cap as "side call" deleted real turns from
    /// memory, so only an explicit scope may mark a turn internal.
    func testLowOutputCapStaysAnOrdinaryTurn() {
        XCTAssertEqual(
            HTTPServer.turnEligibility(
                from: ["max_output_tokens": 12], headers: [:]), .ordinary)
        XCTAssertEqual(
            HTTPServer.turnEligibility(
                from: ["max_tokens": 64], headers: [:]), .ordinary)
        XCTAssertEqual(
            HTTPServer.turnEligibility(
                from: ["metadata": ["vericarry_request_scope": "internal"]], headers: [:]),
            .internalOperation)
        XCTAssertEqual(
            HTTPServer.turnEligibility(
                from: [:], headers: ["x-vericarry-request-scope": "internal"]),
            .internalOperation)
    }

    /// With no request cap the local fallback stays in maxTokens but is not marked "given".
    func testMissingMaxTokensLeavesNoRequestedBudget() {
        let server = makeServer()
        let parsed = server.parseChatParams([
            "model": "test-org/test-model",
            "messages": [["role": "user", "content": "hello"]],
        ])

        XCTAssertNotNil(parsed)
        XCTAssertNil(
            parsed?.5.requestedMaxTokens,
            "没写就是没写：本地兜底不得冒充客户端预算")
    }

    func testSessionIDHeaderPreservesQoderSessionIdentity() {
        let server = makeServer()
        let sessionID = "6648fe5b-223e-49a4-a11b-35dd5e2b2684"

        let parsed = server.parseChatParams(
            ["messages": [["role": "user", "content": "hello"]]],
            headers: ["session-id": sessionID])

        XCTAssertEqual(parsed?.1, sessionID)
    }

    func testExplicitBodySessionTakesPrecedenceOverSessionIDHeader() {
        let server = makeServer()

        let parsed = server.parseChatParams(
            [
                "messages": [["role": "user", "content": "hello"]],
                "session_id": "body-session",
            ],
            headers: ["session-id": "qoder-session"])

        XCTAssertEqual(parsed?.1, "body-session")
    }

    func testChatUsagePayloadPreservesTokenCounts() {
        let usage = GenerationUsageReport(
            promptTokens: 11, generationTokens: 7, cachedPromptTokens: 3)
        let payload = HTTPServer.chatUsagePayload(usage)

        XCTAssertEqual(payload["prompt_tokens"] as? Int, 11)
        XCTAssertEqual(payload["completion_tokens"] as? Int, 7)
        XCTAssertEqual(payload["total_tokens"] as? Int, 18)
        XCTAssertEqual(
            (payload["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int,
            3)
    }

    func testToolCallAndMultipartRequestsRemainAccepted() {
        let server = makeServer()
        let toolCall = server.parseChatParams([
            "messages": [["role": "user", "content": "Record alpha-49 beta-2 gamma-21"]],
            "tools": [[
                "type": "function",
                "function": [
                    "name": "record_segment",
                    "parameters": [
                        "type": "object",
                        "properties": ["segment": ["type": "string"]],
                        "required": ["segment"],
                    ],
                ],
            ]],
            "tool_choice": ["type": "function", "function": ["name": "record_segment"]],
        ])
        XCTAssertEqual(toolCall?.4?.count, 1)

        let multipart = server.parseChatParams([
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "text", "text": "shape-ok"],
                    ["type": "text", "text": "multipart-ok"],
                ],
            ]],
        ])
        XCTAssertEqual(multipart?.3.count, 1)
    }

    /// End to end: two chat-wire turns with off-list fields (non-stream and stream) must reach
    /// generation, not 400. Old: 400 + counter==0 + body containing "logprobs, top_logprobs".
    func testChatUnknownFieldsReachGenerationInsteadOf400() async throws {
        let counter = GenerationCounter()
        let port = Int.random(in: 42000...58000)
        let server = makeServer(port: port, onGenerate: { counter.bump() })
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        defer { server.stop() }

        for stream in [false, true] {
            let body: [String: Any] = [
                "model": "test-org/test-model",
                "messages": [["role": "user", "content": "hello"]],
                "stream": stream,
                "logprobs": true,
                "top_logprobs": 2,
            ]
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }
        XCTAssertEqual(counter.value, 2)
    }

    /// The local route now carries an advisory tier all the way to generation
    /// instead of turning it into a 400 in admission. Unreadable shapes are
    /// still refused before generation — that half stays.
    func testChatAdvisoryValuesReachGenerationAndUnreadableShapesDoNot() async throws {
        let counter = GenerationCounter()
        let port = Int.random(in: 42000...58000)
        let server = makeServer(port: port, onGenerate: { counter.bump() })
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        defer { server.stop() }

        for stream in [false, true] {
            let body: [String: Any] = [
                "model": "test-org/test-model",
                "messages": [["role": "user", "content": "advisory \(UUID().uuidString)"]],
                "stream": stream,
                "reasoning_effort": "high",
                "thinking": ["type": "enabled"],
            ]
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }
        XCTAssertEqual(counter.value, 2)

        let unreadable: [String: Any] = [
            "model": "test-org/test-model",
            "messages": [["role": "user", "content": "unreadable"]],
            "reasoning_effort": 3,
        ]
        var badRequest = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        badRequest.httpMethod = "POST"
        badRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        badRequest.httpBody = try JSONSerialization.data(withJSONObject: unreadable)
        let (data, response) = try await URLSession.shared.data(for: badRequest)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("Unsupported chat advisory field values"))
        XCTAssertEqual(counter.value, 2)
    }

    /// The same rule Responses already follows, now on the chat wire: a cloud
    /// route forwards the effort tier it is given, the local engine coerces it.
    /// ZCode sends `reasoning_effort: "max"` + `thinking` on every turn; the
    /// chat gate refused the whole request before this (measured 2026-12-02,
    /// 400 "Unsupported chat advisory field values").
    func testChatReasoningEffortIsRouteScoped() throws {
        let server = makeServer(additionalModels: {
            [["id": "reasoning-model", "object": "model"]]
        })

        let remote = try XCTUnwrap(server.parseChatParams([
            "model": "reasoning-model",
            "messages": [["role": "user", "content": "remote max must forward"]],
            "reasoning_effort": "max",
            "thinking": ["type": "enabled"],
        ]))
        XCTAssertEqual(remote.5.reasoningEffort, "max")

        // The provider owns that enum; an unknown tier still passes through.
        let passthrough = try XCTUnwrap(server.parseChatParams([
            "model": "reasoning-model",
            "messages": [["role": "user", "content": "unknown tier"]],
            "reasoning_effort": "turbo",
        ]))
        XCTAssertEqual(passthrough.5.reasoningEffort, "turbo")

        // Local has no effort knob, so it coerces instead of refusing — the
        // same rule Responses follows. A refusal here was the 400 that made
        // every real client unusable against a loaded local model.
        let localHigh = try XCTUnwrap(server.parseChatParams([
            "messages": [["role": "user", "content": "local high"]],
            "reasoning_effort": "high",
        ]))
        XCTAssertNil(localHigh.5.reasoningEffort)
        XCTAssertTrue(localHigh.5.disableThinking)
    }

    /// `thinking` is never forwarded on a cloud route. Dropping it without a
    /// word is what the external review called a defect (note 17A7470E item a):
    /// the hint is admitted, not honoured, and the trace must say so instead of
    /// staying silent.
    func testChatThinkingHintIsAdmittedAndReportedNotForwarded() throws {
        let server = makeServer(additionalModels: {
            [["id": "reasoning-model", "object": "model"]]
        })

        let thinkingOnly = try XCTUnwrap(server.parseChatParams([
            "model": "reasoning-model",
            "messages": [["role": "user", "content": "thinking only"]],
            "thinking": ["type": "enabled"],
        ]))
        XCTAssertNil(thinkingOnly.5.reasoningEffort)

        let line = HTTPServer.responsesReasoningTraceLine(
            requested: "thinking",
            applied: nil,
            disposition: .unsupported,
            route: "reasoning-model")
        XCTAssertTrue(line.contains("requested=thinking"))
        XCTAssertTrue(line.contains("applied=-"))
        XCTAssertTrue(line.contains("disposition=unsupported"))
    }

    private final class GenerationCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func bump() {
            lock.lock()
            count += 1
            lock.unlock()
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    func testResponsesSupportedFieldsAndTokenAliasRemainAccepted() {
        let server = makeServer()

        let parsed = server.parseResponsesParams([
            "model": "test-org/test-model",
            "input": "hello",
            "instructions": "Be precise.",
            "previous_response_id": NSNull(),
            "tools": NSNull(),
            "tool_choice": "auto",
            "parallel_tool_calls": false,
            "store": false,
            "stream": true,
            "max_output_tokens": 16,
            "temperature": 0,
            "top_p": 0.9,
            "session_id": "responses-session",
            "client_metadata": ["thread_id": "responses-thread"],
            "root_ids": ["owner:root-1"],
        ])

        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.config.maxTokens, 16)
        XCTAssertEqual(parsed?.sessionId, "responses-session")
        XCTAssertEqual(parsed?.currentInputMessages.count, 2)
    }

    /// Unknown fields: report a stable order (for logging) but never reject the turn for them.
    /// The old criterion was `XCTAssertNil(server.parseResponsesParams(request))` — the gate
    /// that 400'd a real codex request at 2026-12-02 17:24:51
    /// ("Unsupported Responses fields: text", route=cloud:deepseek-v4.1-flash-1017,
    /// the route spelling from before prefix stripping).
    func testResponsesUnknownFieldsAreTracedAndIgnoredNotRefused() {
        let server = makeServer()
        let request: [String: Any] = [
            "model": "test-org/test-model",
            "input": "hello",
            "unsupported_zeta": true,
            "unsupported_alpha": 1,
        ]

        XCTAssertEqual(
            HTTPServer.unsupportedResponsesFields(in: request),
            ["unsupported_alpha", "unsupported_zeta"])
        XCTAssertNotNil(server.parseResponsesParams(request))
    }

    /// Real-machine shape regression: codex sends the Responses-standard `text` (verbosity/format);
    /// the outbound is Chat Completions, where `text` has no slot → ignore and log, no 400.
    /// Non-function tools (custom:apply_patch) are skipped by the existing rule, not rejected.
    func testResponsesCodexTextFieldOnCloudRouteIsNotRefused() {
        let server = makeServer(additionalModels: {
            [["id": "reasoning-model", "object": "model"]]
        })
        let parsed = server.parseResponsesParams([
            "model": "reasoning-model",
            "input": [[
                "type": "message", "role": "developer",
                "content": [["type": "input_text", "text": "Be precise."]],
            ], [
                "type": "message", "role": "user",
                "content": [["type": "input_text", "text": "hello"]],
            ]],
            "tools": [[
                "type": "custom", "name": "apply_patch", "format": "freeform",
            ]],
            "text": ["verbosity": "medium"],
            "reasoning": ["effort": "high", "summary": "auto"],
            "include": ["reasoning.encrypted_content"],
            "store": true,
            "stream": true,
        ])

        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.currentInputMessages.count, 2)
    }

    func testResponsesCodexAdvisoryFieldsHaveANarrowSupportedProfile() {
        let server = makeServer()
        let parsed = server.parseResponsesParams([
            "input": [[
                "type": "message", "role": "developer",
                "content": [["type": "input_text", "text": "Be precise."]],
            ], [
                "type": "message", "role": "user",
                "content": [["type": "input_text", "text": "hello"]],
            ]],
            "tools": [[
                "type": "function", "name": "exec_command",
                "description": "Run a command.", "parameters": ["type": "object"],
                "strict": false,
            ]],
            "tool_choice": "auto",
            "parallel_tool_calls": true,
            "client_metadata": ["session_id": "codex-session", "thread_id": "codex-thread"],
            "reasoning": ["effort": "none"],
            "include": ["reasoning.encrypted_content"],
            "prompt_cache_key": "codex-cache-1",
        ])

        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.config.disableThinking, true)
        XCTAssertEqual(parsed?.sessionId, "codex-session")
        XCTAssertEqual(parsed?.tools?.count, 1)
        XCTAssertEqual(parsed?.ingress != nil, true)
    }

    /// Only a contradiction is refused. A tier, a summary request, an `include`
    /// list and a cache key are advisory fields VeriCarry either coerces or ignores;
    /// every one of them used to be a 400, and each 400 blocked a real client
    /// (codex sends all four on a normal turn, measured 2026-12-01).
    func testResponsesAdvisoryFieldsAreCoercedExceptContradictions() throws {
        let server = makeServer()
        let contradictions: [[String: Any]] = [
            ["reasoning": ["effort": "none"], "enable_thinking": true],
            ["reasoning": ["effort": "none"], "disable_thinking": false],
            ["reasoning": "high"],
            ["reasoning": ["effort": "none", "bogus_key": true]],
        ]

        for fields in contradictions {
            var request: [String: Any] = ["input": "hello"]
            request.merge(fields) { _, new in new }
            XCTAssertNil(server.parseResponsesParams(request), "\(fields)")
        }

        let advisory: [[String: Any]] = [
            ["reasoning": ["effort": "none", "summary": "auto"]],
            ["reasoning": ["effort": "high", "summary": "auto"]],
            ["reasoning": ["effort": "max"]],
            ["include": ["reasoning.encrypted_content"]],
            ["reasoning": ["effort": "none"], "include": ["message.output_text"]],
            ["prompt_cache_key": ""],
            ["prompt_cache_key": 42],
        ]

        for fields in advisory {
            var request: [String: Any] = ["input": "hello"]
            request.merge(fields) { _, new in new }
            XCTAssertNotNil(server.parseResponsesParams(request), "\(fields)")
        }
    }

    /// codex declares its MCP tools in namespace groups, plus `custom` and host
    /// tools. None carries a chat-style function body, so a second reader that
    /// kept only `type: function` left the engine with almost no tools. They all
    /// reach the engine as declarations under the names the client gave them.
    func testResponsesNonFunctionToolsAreForwardedNotDropped() throws {
        let server = makeServer()
        let declared: [[String: Any]] = [
            ["type": "web_search"],
            ["type": "namespace", "name": "multi_agent_v1", "description": "agents"],
            ["type": "custom", "name": "apply_patch", "format": ["type": "grammar"]],
        ]

        for tool in declared {
            let parsed = try XCTUnwrap(server.parseResponsesParams([
                "input": "hello",
                "tools": [tool],
            ]))
            XCTAssertEqual(parsed.tools?.count, 1)
            let function = parsed.tools?.first?.object?["function"]?.object
            XCTAssertEqual(
                function?["name"]?.string,
                (tool["name"] as? String) ?? "web_search")
        }
    }

    func testResponsesMalformedToolsAreRejected() {
        let server = makeServer()
        let unsupported: [[String: Any]] = [
            ["type": 42, "name": "f"],
            ["type": "function", "function": "not-an-object"],
            ["type": "function", "name": "f", "strict": "true"],
            ["type": "function", "name": "f", "parameters": []],
            ["type": "function", "name": "   "],
        ]

        for tool in unsupported {
            XCTAssertNil(server.parseResponsesParams([
                "input": "hello",
                "tools": [tool],
            ]))
        }
    }

    func testResponsesFunctionToolsAndTextPartsRemainAccepted() {
        let server = makeServer()
        let parsed = server.parseResponsesParams([
            "input": [[
                "type": "message",
                "role": "user",
                "content": [
                    ["type": "input_text", "text": "alpha"],
                    ["type": "text", "text": " beta"],
                ],
            ]],
            "tools": [[
                "type": "function",
                "function": [
                    "name": "record_segment",
                    "description": "Record one segment.",
                    "parameters": ["type": "object"],
                    "strict": true,
                ],
            ]],
            "tool_choice": ["type": "function", "function": ["name": "record_segment"]],
        ])

        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.currentInputMessages.first?.object?["content"]?.string, "alpha beta")
        XCTAssertEqual(parsed?.tools?.count, 1)
        XCTAssertNotNil(parsed?.ingress)
    }

    func testResponsesNonTextPartsAndUnknownItemsAreRejected() {
        let server = makeServer()
        let unsupportedContent: [Any] = [
            [["type": "input_text"]],
            [["type": "input_text", "text": 42]],
            [["type": 42, "text": "hello"]],
            [["type": "input_text", "text": "hello"], "not-an-object"],
            ["type": "input_text"],
            ["type": "input_text", "text": 42],
        ]

        for content in unsupportedContent {
            XCTAssertNil(server.parseResponsesParams([
                "input": [["type": "message", "role": "user", "content": content]],
            ]))
        }
        XCTAssertNil(server.parseResponsesParams([
            "input": [["type": "reasoning", "summary": []]],
        ]))
    }

    /// A legal attachment (input_image) is no longer a 400: the message parses
    /// and its rendered chat form keeps the image part beside the text.
    func testResponsesAcceptsInputImageParts() throws {
        let server = makeServer()
        let parsed = try XCTUnwrap(server.parseResponsesParams([
            "input": [["type": "message", "role": "user", "content": [
                ["type": "input_text", "text": "看图"],
                ["type": "input_image", "image_url": "data:image/png;base64,AA"],
            ]]],
        ]))
        let content = parsed.currentInputMessages.first?.object?["content"]
        XCTAssertEqual(content?.messageText, "看图")
        XCTAssertEqual(content?.array?.count, 2)
        XCTAssertEqual(content?.array?[1].object?["type"]?.string, "input_image")
    }

    /// End to end: off-list fields (including the Responses `text` codex sends every turn) reach
    /// generation; truly unreadable shapes still 400 before generation — that half stays.
    func testResponsesUnknownFieldsReachGenerationAndUnreadableShapesDoNot() async throws {
        let counter = GenerationCounter()
        let port = Int.random(in: 42000...58000)
        let server = makeServer(
            port: port,
            additionalModels: {
                [["id": "reasoning-model", "object": "model"]]
            },
            onGenerate: { counter.bump() })
        server.configureLOCALBSecurityMode(.legacyPlaintextCompat)
        try server.start()
        defer { server.stop() }

        let bodies: [[String: Any]] = [
            [
                "input": [[
                    "type": "message", "role": "user",
                    "content": [["type": "input_text"]],
                ]],
            ],
            [
                "input": [["type": "reasoning", "summary": []]],
            ],
        ]

        for body in bodies {
            for stream in [false, true] {
                var requestBody = body
                requestBody["stream"] = stream
                var request = URLRequest(
                    url: URL(string: "http://127.0.0.1:\(port)/v1/responses")!)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

                let (data, response) = try await URLSession.shared.data(for: request)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
            }
        }
        XCTAssertEqual(counter.value, 0)

        // 2026-12-02 17:24:51 real-machine shape: `text` once 400'd the whole turn
        // ("Unsupported Responses fields: text"). Now ignored and logged, generation proceeds.
        let unknownFields = try JSONSerialization.data(withJSONObject: [
            "input": "codex unknown fields \(UUID().uuidString)",
            "stream": true,
            "unsupported_option": true,
            "text": ["verbosity": "medium"],
        ])
        var unknownRequest = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)/v1/responses")!)
        unknownRequest.httpMethod = "POST"
        unknownRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        unknownRequest.httpBody = unknownFields
        let (_, unknownResponse) = try await URLSession.shared.data(for: unknownRequest)
        XCTAssertEqual((unknownResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(counter.value, 1)

        let accepted = try JSONSerialization.data(withJSONObject: [
            "input": "codex advisory \(UUID().uuidString)",
            "stream": true,
            "reasoning": ["effort": "none"],
            "include": ["reasoning.encrypted_content"],
            "prompt_cache_key": "codex-cache-http",
        ])
        var acceptedRequest = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)/v1/responses")!)
        acceptedRequest.httpMethod = "POST"
        acceptedRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        acceptedRequest.httpBody = accepted
        let (_, acceptedResponse) = try await URLSession.shared.data(for: acceptedRequest)
        XCTAssertEqual((acceptedResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(counter.value, 2)

        let remoteAccepted = try JSONSerialization.data(withJSONObject: [
            "model": "reasoning-model",
            "input": "remote high \(UUID().uuidString)",
            "stream": false,
            "reasoning": ["effort": "high"],
        ])
        var remoteRequest = URLRequest(
            url: URL(string: "http://127.0.0.1:\(port)/v1/responses")!)
        remoteRequest.httpMethod = "POST"
        remoteRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        remoteRequest.httpBody = remoteAccepted
        let (_, remoteResponse) = try await URLSession.shared.data(for: remoteRequest)
        XCTAssertEqual((remoteResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(counter.value, 3)
    }

    func testOrdinarySessionIDHeaderIsAnUnsignedIdentitySelector() {
        XCTAssertEqual(
            HTTPServer.localbIdentityViolation(in: ["session-id": "codex-session"]),
            "session-id")
        XCTAssertNil(HTTPServer.localbIdentityViolation(in: ["session-id": "  "]))
    }

    /// Shape of a real codex second turn: two developer messages, then the
    /// previous env+question, this turn's env, this turn's question. Elements
    /// [0,2) are the byte-stable prefix; everything from the first anchored
    /// question on may be folded in place. Substitution never changes the count,
    /// so `kept` must equal the client's own message count.
    func testDigestSpanTraceNamesTheInPlacePrefix() {
        func message(_ role: String, _ text: String) -> JSONValue {
            .object(["role": .string(role), "content": .string(text)])
        }
        let messages = [
            message("developer", "trunk-a"),
            message("developer", "trunk-b"),
            message("user", "<environment_context>prev</environment_context>"),
            message("user", "Q1"),
            message("user", "<environment_context>now</environment_context>"),
            message("user", "Q2"),
        ]
        let line = HTTPServer.digestSpanTraceLine(
            session: "s-1", prefixEnd: 2, folded: 2, kept: messages.count,
            needIndex: 5, messages: messages)
        XCTAssertTrue(line.contains("span=in_place folded=2 kept=6"), line)
        XCTAssertTrue(line.contains("need=5"), line)
        XCTAssertTrue(line.contains("prefix_messages=2"), line)
        XCTAssertTrue(line.contains("prefix_chars=14"), line)
        XCTAssertEqual(
            line,
            HTTPServer.digestSpanTraceLine(
                session: "s-1", prefixEnd: 2, folded: 2, kept: messages.count,
                needIndex: 5, messages: messages))
    }

    /// Measured client shapes for the gap ahead of the first anchored question.
    /// The helper is no longer on the substitution path — the gap keeps its bytes
    /// because two requests of one zcode session carry byte-identical blocks —
    /// but the predicate still documents which gap material is client-injected.
    func testOnlyAnEnvironmentGapMovesTheHeadToTheTrunkEnd() {
        func message(_ role: String, _ text: String) -> JSONValue {
            .object(["role": .string(role), "content": .string(text)])
        }
        let env = "<environment_context>\n<cwd>/tmp/w</cwd>\n</environment_context>"
        let codex = [
            message("developer", "trunk"),
            message("user", env),
            message("user", "Q1"),
        ]
        XCTAssertTrue(HTTPServer.isStaleEnvironmentGap(codex, from: 1, to: 2))
        // Same gap holding a genuine question is not stale: it must stay verbatim.
        XCTAssertFalse(HTTPServer.isStaleEnvironmentGap(codex, from: 1, to: 3))
        // An empty gap, or one containing a non-user message, never qualifies.
        XCTAssertFalse(HTTPServer.isStaleEnvironmentGap(codex, from: 1, to: 1))
        XCTAssertFalse(HTTPServer.isStaleEnvironmentGap(
            [message("developer", env), message("user", "Q1")], from: 0, to: 1))
        XCTAssertFalse(HTTPServer.isStaleEnvironmentGap(codex, from: 5, to: 9))
        // zcode packs its preamble as <system-reminder> user messages, including
        // today's date — the whole block is client-injected, so the same rule and
        // the same contract slot apply without any per-agent branch.
        let zcode = [
            message("system", "You are ZCode"),
            message("user", "<system-reminder>\n# Environment\n</system-reminder>"),
            message("user", "<system-reminder>\nToday's date is 2026-12-01.\n</system-reminder>"),
            message("user", "只回复 OK"),
        ]
        XCTAssertTrue(HTTPServer.isStaleEnvironmentGap(zcode, from: 1, to: 3))
        XCTAssertFalse(HTTPServer.isStaleEnvironmentGap(zcode, from: 1, to: 4))
    }

    private func makeServer(
        port: Int = 0,
        additionalModels: @escaping @Sendable () -> [[String: Any]] = { [] },
        unknownModelProbe: (@Sendable (String) async -> CloudModelProbeOutcome)? = nil,
        cloudModelWiresProvider: (@Sendable (String) -> [CloudAPIProfile.Wire])? = nil,
        baseConfigProvider: @escaping () -> ModelConfig = { ModelConfig() },
        onGenerate: @escaping @Sendable () -> Void = {}
    ) -> HTTPServer {
        HTTPServer(
            port: port,
            modelId: "test-org/test-model",
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                onGenerate()
                return GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                SessionCacheMetadata(
                    storageKey: "test/main",
                    modelId: "test-org/test-model",
                    savedAt: Date(),
                    history: [])
            },
            deleteBranchHandler: { _, _, _, _ in
                BranchDeletionOutcome(
                    deletedBranch: "", hadLiveSession: false,
                    remainingLiveBranches: [])
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true },
            additionalModelEntriesProvider: additionalModels,
            baseConfigProvider: baseConfigProvider,
            cloudModelWiresProvider: cloudModelWiresProvider,
            unknownModelProbe: unknownModelProbe
        )
    }
}

/// Records the ids a probe was asked about, and answers from a fixed table.
private final class ProbeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let answers: [String: CloudModelProbeOutcome]
    private var ids: [String] = []

    init(answers: [String: CloudModelProbeOutcome]) {
        self.answers = answers
    }

    var seen: [String] {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }

    func probe(_ modelID: String) async -> CloudModelProbeOutcome {
        lock.lock()
        ids.append(modelID)
        lock.unlock()
        return answers[modelID] ?? .notListed
    }
}
