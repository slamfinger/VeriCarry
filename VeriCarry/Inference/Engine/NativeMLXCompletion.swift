import Foundation
import MLXLMCommon

/// Completion classification and the per-turn completion trace line: pure
/// value -> value rules, moved out of `finalizeCompletedGeneration` in
/// NativeMLX.swift. No model, no lock, no state.
extension NativeMLX {

    /// T-1 fail-closed stop-reason table.
    ///
    /// Termination reason is only given by the vendor's info event; without it
    /// there is no evidence. Treat as `unconfirmed`. Both the protocol layer
    /// and the settlement gate share this decision; a missing signal must never
    /// equal natural end.
    static nonisolated func completion(
        for stopReason: GenerateStopReason?
    ) -> GenerationCompletion {
        switch stopReason {
        case .some(.stop): return .complete
        case .some(.length): return .capped
        case .some(.cancelled): return .cancelled
        // mlx-swift-lm 3.33.0 adds .interrupted for a generation that stopped
        // before a normal terminal reason. It is not a confirmed completion
        // and is not the same as an explicit cancellation; keep it fail-closed.
        case .some(.interrupted): return .unconfirmed
        // Official .steered: generation was redirected by steering, not ended naturally;
        // classify as `unconfirmed` (fail-closed, same as missing info event). Must not be presented as complete answer.
        case .some(.steered): return .unconfirmed
        case .none: return .unconfirmed
        }
    }

    /// Route label for `MessageSignatureDiagnostics`.
    static nonisolated func completionDiagnosticRoute(
        adoptedForeignShard: Bool,
        reusedSession: Bool
    ) -> String {
        adoptedForeignShard ? "session_adopt"
            : reusedSession ? "prefix_extend" : "cold_rebuild"
    }

    /// Values of the end-of-turn completion trace line. Everything here is a
    /// value read at finalization time; the builder only formats them.
    struct CompletionTraceValues {
        let sessionTraceKey: String
        let messagesCount: Int
        let executionId: String
        let historyCount: Int
        let deltaCount: Int
        let reusedSession: Bool
        /// nil = no KV settings on the request (no `kv=` field); otherwise the
        /// strategy name, defaulting to `fullPrecision`.
        let kvStrategy: String?
        let ttft: Double?
        let cacheTokensBefore: Int?
        let reportedCacheHit: Int?
        let reportedCacheEff: Double?
        let reportedMode: String?
        let cacheForkCommon: Int?
        let cacheForkLedger: Int?
        let promptTokens: Int?
        let promptSeconds: Double?
        let tokensPerSecond: Double?
        let toolChoiceWireName: String
        let toolSchemasCount: Int
        let toolCallsCount: Int
        let adoptedForeignShard: Bool
        let rawEventCount: Int
        let rawChunkBytes: Int
        let emittedChunkBytes: Int
        let completionWireName: String
        let generationTokens: Int?
        let maxTokens: Int?
    }

    /// End-of-turn completion line: per-turn true values for mode, reuse,
    /// cacheEff, ttft captured via positional matrix. Pure telemetry; one line
    /// per turn. Positional order is contract (existing readers), append only.
    static nonisolated func completionTraceLine(
        _ v: CompletionTraceValues
    ) -> String {
        var log =
            "[MLX] session=\(v.sessionTraceKey) messages=\(v.messagesCount)" +
            " exec=\(v.executionId.prefix(6))" +
            " history=\(v.historyCount) delta=\(v.deltaCount) reuse=\(v.reusedSession)"
        if let kvStrategy = v.kvStrategy {
            log += " kv=\(kvStrategy)"
        }
        if let ttft = v.ttft {
            log += String(format: " ttft=%dms", Int(ttft * 1000))
        }
        if let cacheTokensBefore = v.cacheTokensBefore {
            log += " cacheTokens=\(cacheTokensBefore)"
        }
        if let reportedCacheHit = v.reportedCacheHit {
            log += " cacheHitTokens=\(reportedCacheHit)"
        }
        if let reportedCacheEff = v.reportedCacheEff {
            log += String(format: " cacheEff=%.2f", reportedCacheEff)
        }
        if let reportedMode = v.reportedMode {
            log += " mode=\(reportedMode)"
        }
        if let c = v.cacheForkCommon, let l = v.cacheForkLedger {
            log += " fork@common=\(c)/\(l)"
        }
        if let promptTokens = v.promptTokens {
            log += " promptTokens=\(promptTokens)"
        }
        if let promptSeconds = v.promptSeconds {
            log += String(format: " promptTime=%.1fs", promptSeconds)
        }
        if let tokensPerSecond = v.tokensPerSecond {
            log += String(format: " tps=%.1f", tokensPerSecond)
        }
        // Keep the tool-decision inputs and outcome on every generation line.
        // This distinguishes auto-with-no-call from required-with-no-call without
        // logging tool schemas or arguments.
        log += " toolChoice=\(v.toolChoiceWireName)"
        log += " toolSchemas=\(v.toolSchemasCount)"
        log += " toolCalls=\(v.toolCallsCount)"
        if v.adoptedForeignShard {
            // Adoption means ownership transfer. `session=` is always this
            // turn's own request-scoped identity; `adopt=1` declares this turn took over
            // the live shard from another request key (ownership transfer), not a shared alias.
            log += " adopt=1"
        }
        log += " rawEv=\(v.rawEventCount) rawB=\(v.rawChunkBytes) emitB=\(v.emittedChunkBytes)"
        // Append at end without disturbing existing positional capture (mode/reuse/cacheEff/ttft
        // before it). genTokens/maxTokens allow direct determination of hitting ceiling without reverse-calculating tps.
        log += " stop=\(v.completionWireName)" +
            " genTokens=\(v.generationTokens.map(String.init) ?? "nil")" +
            // `Optional(8)` is Swift debug interpolation, not a human-readable number.
            " maxTokens=\(v.maxTokens.map(String.init) ?? "-")"
        return log
    }
}
