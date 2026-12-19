import XCTest
import MLXLMCommon
@testable import VeriCarry

/// Pure rules extracted from `finalizeCompletedGeneration`
/// (NativeMLXCompletion.swift). No model, no locks: the stop-reason table,
/// the diagnostics route label and the per-turn completion trace line.
final class NativeMLXCompletionRulesTests: XCTestCase {

    /// T-1 fail-closed table: only `.stop` may claim `.complete`; every other
    /// reason — including a missing signal — is not a confirmed completion.
    func testStopReasonMappingIsFailClosed() {
        XCTAssertEqual(NativeMLX.completion(for: .stop), .complete)
        XCTAssertEqual(NativeMLX.completion(for: .length), .capped)
        XCTAssertEqual(NativeMLX.completion(for: .cancelled), .cancelled)
        XCTAssertEqual(NativeMLX.completion(for: .interrupted), .unconfirmed)
        XCTAssertEqual(NativeMLX.completion(for: .steered), .unconfirmed)
        XCTAssertEqual(NativeMLX.completion(for: nil), .unconfirmed)
        // Only `.complete` is settleable.
        XCTAssertEqual(
            [GenerateStopReason.stop, .length, .cancelled, .interrupted, .steered]
                .map { NativeMLX.completion(for: $0).isSettleable },
            [true, false, false, false, false])
    }

    func testDiagnosticRouteLabels() {
        XCTAssertEqual(
            NativeMLX.completionDiagnosticRoute(
                adoptedForeignShard: true, reusedSession: false),
            "session_adopt")
        XCTAssertEqual(
            NativeMLX.completionDiagnosticRoute(
                adoptedForeignShard: false, reusedSession: true),
            "prefix_extend")
        XCTAssertEqual(
            NativeMLX.completionDiagnosticRoute(
                adoptedForeignShard: false, reusedSession: false),
            "cold_rebuild")
    }

    /// Minimal turn: optional fields stay out, positional prefix and trailing
    /// `stop=… genTokens=… maxTokens=…` are present.
    func testTraceLineMinimal() {
        let line = NativeMLX.completionTraceLine(
            NativeMLX.CompletionTraceValues(
                sessionTraceKey: "sessabc123",
                messagesCount: 2,
                executionId: "abcdef1234",
                historyCount: 4,
                deltaCount: 3,
                reusedSession: false,
                kvStrategy: nil,
                ttft: nil,
                cacheTokensBefore: nil,
                reportedCacheHit: nil,
                reportedCacheEff: nil,
                reportedMode: nil,
                cacheForkCommon: nil,
                cacheForkLedger: nil,
                promptTokens: nil,
                promptSeconds: nil,
                tokensPerSecond: nil,
                toolChoiceWireName: "auto",
                toolSchemasCount: 0,
                toolCallsCount: 0,
                adoptedForeignShard: false,
                rawEventCount: 1,
                rawChunkBytes: 2,
                emittedChunkBytes: 3,
                completionWireName: "unconfirmed",
                generationTokens: nil,
                maxTokens: nil))
        XCTAssertEqual(
            line,
            "[MLX] session=sessabc123 messages=2 exec=abcdef history=4 delta=3 reuse=false"
                + " toolChoice=auto toolSchemas=0 toolCalls=0"
                + " rawEv=1 rawB=2 emitB=3"
                + " stop=unconfirmed genTokens=nil maxTokens=-")
    }

    /// Full turn: every optional field renders in its historical position and
    /// format (append-only contract of the positional readers).
    func testTraceLineFull() {
        let line = NativeMLX.completionTraceLine(
            NativeMLX.CompletionTraceValues(
                sessionTraceKey: "sessabc123",
                messagesCount: 2,
                executionId: "abcdef1234",
                historyCount: 4,
                deltaCount: 3,
                reusedSession: true,
                kvStrategy: "affine4",
                ttft: 0.5,
                cacheTokensBefore: 100,
                reportedCacheHit: 90,
                reportedCacheEff: 0.98,
                reportedMode: "prefix",
                cacheForkCommon: 7,
                cacheForkLedger: 9,
                promptTokens: 12,
                promptSeconds: 1.5,
                tokensPerSecond: 12.34,
                toolChoiceWireName: "required",
                toolSchemasCount: 2,
                toolCallsCount: 1,
                adoptedForeignShard: true,
                rawEventCount: 4,
                rawChunkBytes: 8,
                emittedChunkBytes: 6,
                completionWireName: "complete",
                generationTokens: 8,
                maxTokens: 16))
        XCTAssertEqual(
            line,
            "[MLX] session=sessabc123 messages=2 exec=abcdef history=4 delta=3 reuse=true"
                + " kv=affine4 ttft=500ms cacheTokens=100 cacheHitTokens=90 cacheEff=0.98"
                + " mode=prefix fork@common=7/9 promptTokens=12 promptTime=1.5s tps=12.3"
                + " toolChoice=required toolSchemas=2 toolCalls=1 adopt=1"
                + " rawEv=4 rawB=8 emitB=6"
                + " stop=complete genTokens=8 maxTokens=16")
    }
}
