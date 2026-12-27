import Foundation
import XCTest
import VeriCarryRuntimeContract

@testable import VeriCarry

/// Pure Responses request-contract rules (field allowlist, advisory check) are
/// exercised directly without an HTTPServer.
final class ResponsesRequestContractTests: XCTestCase {
    func testUnsupportedFieldsAreSortedAndKnownFieldsIgnored() {
        let request: [String: Any] = [
            "model": "m", "input": "hello",
            "unsupported_zeta": true, "unsupported_alpha": 1,
        ]
        XCTAssertEqual(
            ResponsesRequestContract.unsupportedFields(in: request),
            ["unsupported_alpha", "unsupported_zeta"])
        XCTAssertTrue(
            ResponsesRequestContract.unsupportedFields(
                in: ["model": "m", "input": "x", "reasoning": ["effort": "high"]]
            ).isEmpty)
    }

    func testReasoningEffortReadsNestedEffort() {
        XCTAssertEqual(
            ResponsesRequestContract.reasoningEffort(in: ["reasoning": ["effort": "high"]]),
            "high")
        XCTAssertNil(ResponsesRequestContract.reasoningEffort(in: ["reasoning": "high"]))
        XCTAssertNil(ResponsesRequestContract.reasoningEffort(in: [:]))
    }

    func testReasoningTraceLineNamesRequestedAppliedDispositionAndRoute() {
        let line = ResponsesRequestContract.reasoningTraceLine(
            requested: "high",
            applied: "reasoning_effort=high",
            disposition: .applied,
            route: "reasoning-model")
        XCTAssertEqual(
            line,
            "[PROTOCOL] responses_reasoning requested=high"
                + " applied=reasoning_effort=high disposition=applied route=reasoning-model")
    }

    func testAdvisoryCheckAcceptsCodexShapeAndReportsIgnoredInclude() {
        let check = ResponsesRequestContract.advisoryCheck(
            in: [
                "reasoning": ["effort": "high", "summary": "auto"],
                "include": ["reasoning.encrypted_content"],
            ],
            requestedModelID: "reasoning-model")
        XCTAssertNil(check.violation)
        XCTAssertEqual(
            check.traces,
            [
                "[PROTOCOL] responses_include ignored=[\"reasoning.encrypted_content\"]"
                    + " route=reasoning-model",
            ])
    }

    func testAdvisoryCheckRefusesContradictionsAndNamesTheField() {
        XCTAssertEqual(
            ResponsesRequestContract.advisoryCheck(
                in: ["reasoning": "high"], requestedModelID: "m").violation,
            "reasoning shape")
        XCTAssertEqual(
            ResponsesRequestContract.advisoryCheck(
                in: ["reasoning": ["effort": "none"], "enable_thinking": true],
                requestedModelID: "m").violation,
            "effort=none with explicit thinking switch")
        XCTAssertEqual(
            ResponsesRequestContract.advisoryCheck(
                in: ["include": "reasoning.encrypted_content"], requestedModelID: "m").violation,
            "include shape")
        XCTAssertEqual(
            ResponsesRequestContract.advisoryFieldError(violation: "reasoning shape"),
            "Unsupported Responses advisory field: reasoning shape")
    }

    /// The continuation/consumption extension fields are not part of the local
    /// contract any more: they are reported as unsupported (traced, then
    /// ignored) instead of being interpreted or refused.
    func testRemovedContinuationFieldsAreReportedAsUnsupported() {
        let request: [String: Any] = [
            "model": "m", "input": "hello",
            "previous_es_state_id": "es-123",
            "continuation_settle": true,
            "result_contract": ["schema_version": "vericarry.result-contract/v1"],
            "settlement_consumption": ["source_settlement_id": "s-1"],
            "recompute_policy": "never",
            "idempotency_key": "k-1",
            "consumer_es_state_id": "es-2",
        ]
        XCTAssertEqual(
            ResponsesRequestContract.unsupportedFields(in: request),
            [
                "consumer_es_state_id", "continuation_settle", "idempotency_key",
                "previous_es_state_id", "recompute_policy", "result_contract",
                "settlement_consumption",
            ])
        // Fields that belong to the IS scope declaration stay supported.
        XCTAssertTrue(
            ResponsesRequestContract.unsupportedFields(
                in: ["model": "m", "input": "x", "root_ids": ["owner:r1"], "root_id": "r1"]
            ).isEmpty)
    }
}
