import Foundation
import VeriCarryRuntimeContract
import Synchronization
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// Minimal runtime limits that delegate memory governance to MLX.
nonisolated enum RuntimeTuning {
    static let gibibyte = 1024 * 1024 * 1024

    /// Parses an environment override for a count or budget. `Int("-1")` parses,
    /// but a negative budget is a typo rather than a setting: nil means "absent
    /// or invalid" so the caller's default applies instead of the negative
    /// value reaching eviction / compaction arithmetic.
    static func parsedNonNegativeEnvInt(_ raw: String?) -> Int? {
        guard let raw, let value = Int(raw), value >= 0 else { return nil }
        return value
    }

    /// Parses an environment override whose documented off switch is `<= 0`
    /// (a trigger threshold): a negative value clamps to 0 so the trigger stays
    /// off instead of falling back to a default that would switch it on.
    static func parsedNonPositiveDisabledEnvInt(_ raw: String?) -> Int? {
        guard let raw, let value = Int(raw) else { return nil }
        return max(0, value)
    }

    private static func envInt(_ name: String, default fallback: Int) -> Int {
        parsedNonNegativeEnvInt(ProcessInfo.processInfo.environment[name]) ?? fallback
    }

    private static func envIntDisabledByNonPositive(_ name: String, default fallback: Int) -> Int {
        parsedNonPositiveDisabledEnvInt(ProcessInfo.processInfo.environment[name]) ?? fallback
    }

    /// Bytes per token, measured from finished turns instead of assumed.
    ///
    /// The byte count covers string leaves only — no JSON punctuation, no chat
    /// template, no tool-call framing — so a flat 4 B/token undercounts a
    /// tool-schema-heavy prompt badly: the 183-tool codex turn counted 147,748 B
    /// against 54,175 reported tokens (2.73 B/token), while bytes/4 said 36,937,
    /// a third below the truth. Every cold turn hands over that pair, so the
    /// ratio is learned rather than declared. It is used for the readings and
    /// for the prefill step size; the exact tokenizer path stays for the tier
    /// boundary, where being wrong would change the step.
    nonisolated enum TokenRatio {
        /// Below 1.5 B/token or above 6 sits outside anything a tokenizer
        /// produces for text; such a sample is a counting mistake, not a ratio.
        private static let floor = 1.5
        private static let ceiling = 6.0
        private static let state = Mutex<(ratio: Double, samples: Int)>((4, 0))

        static var ratio: Double { state.withLock { $0.ratio } }
        static var samples: Int { state.withLock { $0.samples } }

        static func estimate(bytes: Int) -> Int {
            guard bytes > 0 else { return 0 }
            return max(1, Int((Double(bytes) / state.withLock { $0.ratio }).rounded()))
        }

        /// First sample sets the ratio outright; later ones move a quarter of
        /// the way, so one odd prompt cannot swing the step size.
        static func observe(bytes: Int, tokens: Int) {
            guard bytes > 0, tokens > 0 else { return }
            let measured = min(ceiling, max(floor, Double(bytes) / Double(tokens)))
            state.withLock { state in
                let weight = state.samples == 0 ? 1.0 : 0.25
                state.ratio += (measured - state.ratio) * weight
                state.samples += 1
            }
        }
    }

    /// MLX overall allocation limit.
    static let mlxMemoryLimitBytes = 22 * gibibyte

    /// MLX recyclable buffer cache limit.
    ///
    /// Cache is a bet that the next allocation has the same shape; across turns
    /// allocation sizes keep changing, so the bet rarely pays off, while up to 4 GiB
    /// of held live pages pushes weights into swap. 1 GiB holds one
    /// prefillStep=2048 intermediate buffer without starving the machine.
    static let mlxCacheLimitBytes = 1 * gibibyte

    /// Idle release threshold: when process footprint after a turn exceeds 3/5 of
    /// physical memory, return MLX cache and malloc free pages to the system; below
    /// it nothing is released, since a clear makes the next turn re-pay buffer
    /// allocation and only pays off when the machine is actually tight. On a 32 GB
    /// machine 3/5 = 19.3 GB, which a 20.6 GB model always crosses; on 64 GB never.
    static let idleReleaseFootprintBytes =
        ProcessInfo.processInfo.physicalMemory / 5 * 3

    /// Gate for turn-end release (research only).
    ///
    /// Default is no release, to keep KV reuse: releasing frees MLX cache but leaves
    /// process footprint unchanged, so it buys no headroom and costs the next turn
    /// a full re-allocation.
    /// Research arm: file `~/.vericarry/turn_end_release`, read at every turn end.
    /// `1` forces release, `auto` selects on the footprint criterion, `0` or absent
    /// means no release.
    static func turnEndReleaseMode() -> String {
        let url = URL(
            fileURLWithPath: NSString(string: "~/.vericarry/turn_end_release")
                .expandingTildeInPath)
        if let s = try? String(contentsOf: url, encoding: .utf8) {
            let v = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if v == "0" { return "off" }
            if v == "1" { return "force" }
            if v == "auto" { return "auto" }
        }
        if let v = ProcessInfo.processInfo.environment["VERICARRY_TURN_END_RELEASE"] {
            if v == "1" { return "force" }
            if v == "auto" { return "auto" }
        }
        return "off"
    }

    /// Responses store is protocol state, not inference memory
    /// (`tuning.responsesStoreMaxCount`, `tuning.responsesStoreTTLSeconds`).
    static var responsesStoreMaxCount: Int { RuntimeConfig.tuning.responsesStoreMaxCount }
    static var responsesStoreTTLSeconds: TimeInterval { RuntimeConfig.tuning.responsesStoreTTLSeconds }

    /// Cap on requests in flight into the generation window (concurrency 1/2/4).
    /// The level limits only how many requests are in flight, not the model runtime's
    /// concurrency bound: generation stays under the `serializeGeneration` global
    /// single-flight, so level 1 matches it and 2/4 only let further requests finish
    /// IS, budget, and identity prep and queue instead of blocking at the HTTP layer.
    /// `tuning.requestConcurrencyLevel` (default 1); the env var stays as the
    /// research override and wins when it holds 1, 2 or 4.
    static var requestConcurrencyLevel: Int {
        if let raw = ProcessInfo.processInfo.environment["VERICARRY_CONCURRENCY_LEVEL"],
           let level = Int(raw), [1, 2, 4].contains(level) {
            return level
        }
        // The admission scheduler is constructed with this and preconditions
        // `limit > 0`, so a hand-edited 0 must not reach it.
        let configured = RuntimeConfig.tuning.requestConcurrencyLevel
        return configured > 0 ? configured : 1
    }

    /// Global serialization of generation.
    ///
    /// Dynamically compiled architectures (GatedDeltaNet/SparseMoeBlock/decode
    /// segments wrapped in compile()) deadlock under concurrent generation: tasks
    /// first-compiling their own kernels at once block each other on the mlx-swift
    /// evalLock / CompiledFunction.lock / mlx compile mutex chain, leaving every
    /// generation thread with zero output and hung; a single serial request is fine.
    ///
    /// When on, all generation serializes across sessions (constant gate key); on a
    /// local single-user setup the GPU is serial anyway, so the cost is negligible.
    static let serializeGeneration = true

    /// Session LRU: cap on managed ChatSession count; evict LRU, `clear()` frees KV.
    static let sessionLimit = 8

    /// Admission: total KV token budget for warm sessions — the cap on the sum of
    /// `processedTokenCount` over all live sessions, evicting by LRU (official
    /// `clear()`) under swap pressure. With 5+ warm sessions of 18-65k tokens, memory
    /// falls into the swap crawl zone (40-110 tok/s), where a 39613-token rebuild
    /// cannot beat the client's ~10.5 min timeout and rebuild × timeout loops with
    /// no progress. 3 sessions ≈88k tok is the calibrated starting point (the tail
    /// is already degraded); tune against `[MLX] admission`.
    static let warmTokenBudget = 100_000

    /// Explicit override of the live-session residency byte cap. Default nil ⇒
    /// `LiveSessionResidency.byteBudget` derives it from the model config.json
    /// geometry plus the two existing budgets (`sessionLimit`, `warmTokenBudget`),
    /// adding no new constant; set only to pin the ceiling to concrete bytes.
    static let liveSessionByteBudgetOverrideBytes: Int? =
        ProcessInfo.processInfo.environment["VERICARRY_LIVE_SESSION_MAX_BYTES"]
            .flatMap(Int.init)
            // `byteBudget` ignores a non-positive override anyway; drop it at
            // the parse so "override" means an override that is actually used.
            .flatMap { $0 > 0 ? $0 : nil }

    /// In-memory prefix pool: continuation carrier for a cancelled turn's
    /// engine-provable prefix boundary — the standalone cache from
    /// `ChatSession.interruptedPrefixBoundary()`, keyed by (model identity, KV
    /// fingerprint, token boundary hash), adopted before cold prefill.
    ///
    /// Default on: the in-memory representation dies with the process or model
    /// unload and never touches disk, so it cannot become an ES/IS recovery
    /// precondition — the core invariant that KV cache is discardable holds
    /// automatically in the memory domain; `VERICARRY_PREFIX_MEMORY_POOL=0` disables.
    static let prefixMemoryPoolEnabled =
        ProcessInfo.processInfo.environment["VERICARRY_PREFIX_MEMORY_POOL"] != "0"

    /// Memory-pool token budget; overflow evicts by LRU, costing time only on the next
    /// cold prefill; it never affects semantic correctness.
    static let prefixMemoryPoolTokenBudget =
        envInt("VERICARRY_PREFIX_MEMORY_POOL_MAX_TOKENS", default: 200_000)

    /// Memory-pool byte budget: entries count by snapshot actual `nbytes`, not token
    /// estimates; GDN state-to-KV-row ratio varies with geometry, so estimates lie.
    static let prefixMemoryPoolByteBudget =
        envInt("VERICARRY_PREFIX_MEMORY_POOL_MAX_BYTES", default: 8 * gibibyte)

    /// Digest-grounded rolling compaction (research arm).
    /// `VERICARRY_DIGEST_COMPACTION_KEEP=N` (N>0) keeps the latest N covered digests in
    /// full and compacts older ones into one bounded brief message, capping the
    /// rendered prefix. Render-layer only, model-agnostic: GDN models rebuild a
    /// smaller prefix via the existing message gate (engine unchanged); token-LCP
    /// reuse for trimmable models is separate. Effective only when
    /// `VERICARRY_DIGEST_PREFIX_SUBSTITUTION=1`.
    /// Default is per backend architecture: sparse (`maxTrimCount==0`) and cloud API
    /// backends default to 2 (render-layer prompt compression, independent of KV);
    /// trimmable (`maxTrimCount>0`) defaults to 0: compaction shortens the reusable
    /// prefix; undeclared defaults to 0 with render-layer accounting. Env value wins;
    /// the flag must switch per test case, so no `static let` first-access cache.
    static var digestCompactionKeepRecentOverride: Int? {
        ProcessInfo.processInfo.environment["VERICARRY_DIGEST_COMPACTION_KEEP"]
            .flatMap(Int.init)
            // N > 0 is the contract, 0 toggles the chain off explicitly; a
            // negative value is neither and is treated as unset so the
            // backend declaration applies.
            .flatMap { $0 >= 0 ? $0 : nil }
    }

    /// Final keep resolution: env explicit → backend declaration (sparse/cloud=2,
    /// trimmable=0) → undeclared=0 with render-layer accounting.
    static func digestCompactionKeepRecent(declared: Int?) -> Int {
        digestCompactionKeepRecentOverride ?? declared ?? 0
    }

    /// Compaction brief character budget: an initial-index length cap, not a content
    /// shortening target. The brief decides whether to look deeper; details live in
    /// digest and raw text. Budget splits evenly across same-topic turn groups.
    static var digestCompactionBudgetChars: Int {
        envInt("VERICARRY_DIGEST_COMPACTION_BUDGET_CHARS", default: 4000)
    }

    /// Turn-count checkpoint. Default 0 disables turn-triggered rebuild; the correct
    /// rebuild point is the moment the agent side compacts context, not an interval
    /// derived from cold-fill rate.
    static var digestCompactionTriggerTurns: Int {
        envIntDisabledByNonPositive("VERICARRY_DIGEST_COMPACTION_TRIGGER_TURNS", default: 0)
    }

    /// Checkpoint in characters of the RENDERED history: question + folded
    /// pointers + digest header, never raw tool-leg bytes. Folding shrinks the
    /// tail, so the same ~200K fires later than the agent's own context
    /// compaction instead of more often. <=0 disables the trigger.
    static var digestCompactionTriggerChars: Int {
        envIntDisabledByNonPositive("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS", default: 200_000)
    }

    /// No-anchor baseline (no client-array history matches): the IS index keeps this
    /// many per-turn digest texts and folds the rest into the brief. Independent
    /// of checkpoint interval; it is only the display window for recent turns.
    static var digestCompactionDenseRecent: Int {
        envInt("VERICARRY_DIGEST_COMPACTION_DENSE_RECENT", default: 8)
    }

    /// Legacy preserves the production bytes; other values are explicit
    /// research/rollout choices, never implicit defaults.
    static var digestCompactionTriggerPolicy: DigestPrefixCompaction.TriggerPolicy {
        guard let raw = ProcessInfo.processInfo.environment[
            "VERICARRY_DIGEST_COMPACTION_TRIGGER_POLICY"],
            let policy = DigestPrefixCompaction.TriggerPolicy(rawValue: raw)
        else { return .legacy }
        return policy
    }

    /// Request wall-clock budget, default 60,000 ms.
    /// A missing request header must not disable budget governance; `0` is only a
    /// local explicit off switch for operations and tests. This is the whole-request
    /// wall-clock budget, not the prefill budget: generation reserve is deducted by
    /// `RequestBudgetController.prefillBudgetMs`.
    static let requestBudgetMs: Int =
        envInt("VERICARRY_REQUEST_BUDGET_MS", default: 60_000)

    /// Swap-pressure trigger threshold: a machine-wide signal that also counts other
    /// processes, so using it to trigger is conservatively correct. The eviction loop
    /// exits on in-process warm-token totals that can be re-measured immediately, not
    /// on swap, which falls back with lag. Unreadable swap (nil = unknown) does not
    /// trigger the memory dimension: unknown must not masquerade as pressure.
    static let swapPressureThresholdBytes: UInt64 = 2 * UInt64(gibibyte)

    /// Per-generation KV token limit (official maxKVSize); nil = ctx only.
    static var maxKVSize: Int? = nil

    /// The shallow-tier chunk, used when the configured ladder is empty or its
    /// entries are not positive sizes.
    private static let defaultPrefillStepChunk = 2048
    /// Frozen tier thresholds. A malformed override (fewer than two entries,
    /// a non-positive threshold, or a non-increasing pair) falls back here
    /// instead of producing a tier the chunk ladder cannot name.
    private static let defaultPrefillStepTierBounds = [64_000, 96_000]

    /// Prefill step follows the tokens this turn actually prefills, not the
    /// depth of the session. A warm turn under digest substitution prefills only
    /// its delta — 1.2k-34k tokens in this machine's trace — so it keeps 2048;
    /// keyed on depth, the same warm turns used to drop to 1024/512 (49 and 22
    /// turns in the 12-02..12-04 trace), which is the slowdown, not a guard.
    ///
    /// The tiers still apply to a genuine cold prefill, where the whole prompt
    /// is the chunk: 2048 there costs page thrash and 6G+ swap at 66.2k depth
    /// (54 tok/s) while 1024 holds 173-187 tok/s with flat memory. Thresholds
    /// are frozen (RUNTIME_RELIABILITY_BACKLOG, P3); only the input changed from
    /// context depth to this turn's work.
    ///
    /// Chunk sizes come from `tuning.prefillStepChunks` (default 2048/1024/512);
    /// the last entry is the floor for every deeper tier. `bounds` and `chunks`
    /// are parameters so the malformed-config cases can be tested without
    /// mutating the shared config store.
    static func prefillStepSize(
        prefillTokens: Int,
        bounds: [Int] = RuntimeConfig.tuning.prefillStepTierBounds,
        chunks: [Int] = RuntimeConfig.tuning.prefillStepChunks
    ) -> Int {
        let tier = prefillStepTier(prefillTokens: prefillTokens, bounds: bounds)
        let chosen = tier < chunks.count ? chunks[tier] : (chunks.last ?? defaultPrefillStepChunk)
        // A zero or negative chunk size would reach the engine as "prefill
        // nothing"; keep the shallow default instead.
        return chosen > 0 ? chosen : defaultPrefillStepChunk
    }

    /// Tier index behind `tuning.prefillStepTierBounds` (default 64k/96k). The
    /// sizing side asks for it to know whether a byte-based estimate could land
    /// in the wrong tier. Only the first two thresholds are read: tier 0 below
    /// the first, 1 between, 2 at or above the second.
    static func prefillStepTier(
        prefillTokens: Int,
        bounds: [Int] = RuntimeConfig.tuning.prefillStepTierBounds
    ) -> Int {
        let configured: [Int]
        if bounds.count >= 2, bounds[0] > 0, bounds[1] > bounds[0] {
            configured = [bounds[0], bounds[1]]
        } else {
            configured = defaultPrefillStepTierBounds
        }
        if prefillTokens < configured[0] { return 0 }
        return prefillTokens < configured[1] ? 1 : 2
    }

    #if DEBUG
    /// Test seam (nil by default, leaving production semantics unchanged): lifecycle
    /// race tests force the suspend idle threshold to 0 so "queue empty ⇒ suspendable"
    /// can be hammered deterministically. Isolated behind #if DEBUG: the symbol does
    /// not exist in Release, so production code referencing it fails to compile.
    static var suspendIdleTimeoutOverrideSeconds: TimeInterval? = nil
    #endif

    /// The one idle window. A 20 GB resident model keeps the machine yellow, and
    /// a longer window was only buying a cheaper first turn: a cold prefill of
    /// this library measures under a minute, so half a minute of residency is the
    /// whole trade. One number, no tiers, no pressure branch — measured cold
    /// prefill prices it (see `[MLX] prefill`), not an estimate.
    ///
    /// Read from `config.json` (`tuning.idleUnloadSeconds`, default 30).
    static var idleUnloadSeconds: TimeInterval { RuntimeConfig.tuning.idleUnloadSeconds }

    /// Upper bound on the wait for memory to settle after an unload
    /// (`tuning.memorySettleTimeoutSeconds`, default 10).
    static var memorySettleTimeoutSeconds: TimeInterval {
        RuntimeConfig.tuning.memorySettleTimeoutSeconds
    }

    /// Process physical footprint (phys_footprint) — the direct observable for MLX
    /// allocations and unified-memory pressure.
    static func footprintBytes() -> UInt64 {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
        #else
        // No Mach task info off Apple; the memory line reports the absence.
        return 0
        #endif
    }

    /// `vm.swapusage` returns a binary `xsw_usage` (sys/sysctl.h), not a string — the
    /// text a terminal shows is formatted by the sysctl(8) tool. It must be read as the
    /// struct: the first byte is 0x00, so a C-string read yields an empty string and
    /// always 0. The mirrored struct matches the layout sysctl(8) reads.
    #if canImport(Darwin)
    private struct XswUsage {
        var total: UInt64 = 0
        var avail: UInt64 = 0
        var used: UInt64 = 0
        var pageSize: UInt32 = 0
        var encrypted: Int32 = 0
    }
    #endif

    /// System swap in use (the xsu_used field). Returns nil when unreadable: unknown
    /// must not masquerade as 0.
    static func swapUsedBytes() -> UInt64? {
        #if canImport(Darwin)
        var usage = XswUsage()
        var size = MemoryLayout<XswUsage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0,
              size == MemoryLayout<XswUsage>.size else {
            return nil
        }
        return usage.used
        #else
        return nil
        #endif
    }

    /// Unified Memory snapshot; caller injects MLX counters to keep this file MLX-free.
    static func memorySnapshotLine(
        activeBytes: Int, cacheBytes: Int, peakBytes: Int
    ) -> String {
        func mb(_ bytes: Int) -> String { String(format: "%.0fMB", Double(bytes) / 1048576.0) }
        let mlx = "active=\(mb(activeBytes)) cache=\(mb(cacheBytes)) peak=\(mb(peakBytes))"
        let footprint = "footprint=\(mb(Int(footprintBytes())))"
        let swap = swapUsedBytes().map { "swapUsed=\(mb(Int($0)))" } ?? "swapUsed=n/a"
        return mlx + " " + footprint + " " + swap
    }
}

nonisolated enum MessageSignatureDiagnostics {
    struct NormalizedMessage: Sendable {
        let role: String
        let content: String
        let hasTool: Bool
        var sourceStructureSHA256: String? = nil
    }

    static var enabled: Bool {
        ProcessInfo.processInfo.environment["VERICARRY_MESSAGE_SIGNATURE_DIAGNOSTICS"] == "1"
    }

    @TaskLocal static var chatRequestID: String?
    @TaskLocal private static var executionSessionID: String?
    @TaskLocal private static var stageTracker: DiagnosticStageTracker?

    static var currentExecutionSessionID: String? { executionSessionID }

    static func diagnosticSessionID(_ fallback: String?) -> String? {
        executionSessionID ?? fallback
    }

    static func scoped<Value>(
        requestID: String,
        sessionID: String,
        operation: () async throws -> Value
    ) async rethrows -> Value {
        let tracker = DiagnosticStageTracker(requestID: requestID, sessionID: sessionID)
        return try await $executionSessionID.withValue(sessionID) {
            try await $stageTracker.withValue(tracker) {
                defer { tracker.recordTerminalGaps() }
                return try await operation()
            }
        }
    }

    static func setTerminalReason(_ reason: String) {
        stageTracker?.setTerminalReason(reason)
    }

    static func isCurrentChatRequest(_ requestID: String) -> Bool {
        chatRequestID == requestID
    }

    #if DEBUG
    nonisolated(unsafe) static var sink: ((String) -> Void)?
    #endif

    static func fingerprint(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return String(NativeSHA256.hexDigest(Data(value.utf8)).prefix(12))
    }

    static func record(
        stage: String,
        requestID: String,
        sessionID: String? = nil,
        messages: [JSONValue],
        previousMessages: [JSONValue]? = nil,
        tools: [JSONValue]? = nil,
        fields: [String: Any] = [:]
    ) {
        guard enabled, stageTracker?.begin(stage, requestID: requestID) != false else { return }
        let current = signatures(messages)
        let previous = previousMessages.map(signatures)
        var payload: [String: Any] = [
            "stage": stage,
            "request_id": requestID,
            "message_count": current.count,
            "message_sequence_sha256": sequenceSHA(current.map(\.structureSHA256)),
            "messages": current.enumerated().map { index, signature in
                var item = signature.payload
                item["index"] = index
                if let previous, index < previous.count {
                    item["changed"] = signature.structureSHA256 != previous[index].structureSHA256
                } else if previous != nil {
                    item["changed"] = true
                }
                return item
            },
        ]
        if let short = fingerprint(currentExecutionSessionID ?? sessionID) {
            payload["session_fingerprint"] = short
        }
        if let previous {
            let difference = firstDifference(previous, current)
            payload["first_difference_index"] = difference.map { $0 as Any } ?? NSNull()
        }
        if let tools {
            payload["tool_count"] = tools.count
            payload["tool_schema_sha256"] = sequenceSHA(tools.map { structureSHA($0) })
        }
        for (key, value) in fields { payload[key] = value }
        emit(payload)
    }

    static func recordNormalized(
        requestID: String,
        sessionID: String,
        messages: [NormalizedMessage],
        previousMessages: [JSONValue]? = nil,
        fields: [String: Any] = [:]
    ) {
        guard enabled, stageTracker?.begin("B5", requestID: requestID) != false else { return }
        let previous = previousMessages.map(signatures)
        var sequence = ""
        let payloadMessages: [[String: Any]] = messages.enumerated().map { index, message in
            let normalizedStructure = "\(message.role.utf8.count):\(message.role)"
                + "\(message.content.utf8.count):\(message.content)"
                + (message.hasTool ? "T" : "F")
            let structure = message.sourceStructureSHA256.map { normalizedStructure + $0 }
                ?? normalizedStructure
            sequence.append("\(index):\(structure.utf8.count):\(structure)")
            let contentSHA = sha256(message.content)
            var item: [String: Any] = [
                "index": index,
                "role": message.role,
                "content_bytes": message.content.utf8.count,
                "content_sha256": contentSHA,
                "structure_sha256": sha256(structure),
                "has_tool": message.hasTool,
            ]
            if let sourceSHA = message.sourceStructureSHA256 {
                item["source_structure_sha256"] = sourceSHA
            }
            if let previous, index < previous.count {
                item["changed"] = message.role != previous[index].role
                    || contentSHA != previous[index].contentSHA256
                    || message.hasTool != (previous[index].hasToolCalls || previous[index].isToolResult)
                    || message.sourceStructureSHA256 != previous[index].structureSHA256
            } else if previous != nil {
                item["changed"] = true
            }
            return item
        }
        var payload: [String: Any] = [
            "stage": "B5",
            "request_id": requestID,
            "session_fingerprint": fingerprint(currentExecutionSessionID ?? sessionID) ?? "missing",
            "message_count": messages.count,
            "message_sequence_sha256": sha256(sequence),
            "messages": payloadMessages,
        ]
        if let previous {
            var difference: Int?
            var sourceDifference: Int?
            for index in 0..<max(previous.count, messages.count) {
                if index >= previous.count || index >= messages.count {
                    difference = index
                    sourceDifference = index
                    break
                }
                let message = messages[index]
                let old = previous[index]
                if message.role != old.role
                    || sha256(message.content) != old.contentSHA256
                    || message.hasTool != (old.hasToolCalls || old.isToolResult) {
                    if difference == nil { difference = index }
                }
                if message.sourceStructureSHA256 != old.structureSHA256,
                   sourceDifference == nil {
                    sourceDifference = index
                }
            }
            payload["first_content_difference_index"] = difference.map { $0 as Any } ?? NSNull()
            payload["first_source_difference_index"] = sourceDifference.map { $0 as Any } ?? NSNull()
        }
        for (key, value) in fields { payload[key] = value }
        emit(payload)
    }

    static func recordMetrics(
        requestID: String,
        sessionID: String,
        promptTokens: Int?,
        cacheHitTokens: Int?,
        generationTokens: Int?,
        cacheTokensBefore: Int?,
        cacheEfficiency: Double?,
        reuseMode: String?,
        ttftSeconds: TimeInterval?,
        promptSeconds: TimeInterval?,
        deltaMessages: Int,
        reused: Bool,
        completion: String,
        forkCommonTokens: Int?,
        forkLedgerTokens: Int?,
        route: String,
        kvStrategy: String?
    ) {
        guard enabled, stageTracker?.begin("B6", requestID: requestID) != false else { return }
        var payload: [String: Any] = [
            "stage": "B6",
            "request_id": requestID,
            "session_fingerprint": fingerprint(currentExecutionSessionID ?? sessionID) ?? "missing",
            "delta_messages": deltaMessages,
            "reused_session": reused,
            "completion": completion,
            "route": route,
        ]
        payload["prompt_tokens"] = promptTokens.map { $0 as Any } ?? NSNull()
        payload["cache_hit_tokens"] = cacheHitTokens.map { $0 as Any } ?? NSNull()
        payload["generation_tokens"] = generationTokens.map { $0 as Any } ?? NSNull()
        payload["cache_tokens_before"] = cacheTokensBefore.map { $0 as Any } ?? NSNull()
        payload["cache_efficiency"] = cacheEfficiency.flatMap { $0.isFinite ? $0 as Any? : nil } ?? NSNull()
        payload["reuse_mode"] = reuseMode.map { $0 as Any } ?? NSNull()
        payload["ttft_seconds"] = ttftSeconds.flatMap { $0.isFinite ? $0 as Any? : nil } ?? NSNull()
        payload["prompt_seconds"] = promptSeconds.flatMap { $0.isFinite ? $0 as Any? : nil } ?? NSNull()
        payload["fork_common_tokens"] = forkCommonTokens.map { $0 as Any } ?? NSNull()
        payload["fork_ledger_tokens"] = forkLedgerTokens.map { $0 as Any } ?? NSNull()
        payload["kv_strategy"] = kvStrategy.map { $0 as Any } ?? NSNull()
        emit(payload)
    }

    static func recordMissing(
        stage: String,
        requestID: String,
        sessionID: String? = nil,
        reason: String,
        previousStage: String? = nil
    ) {
        guard enabled, stageTracker?.begin(stage, requestID: requestID) != false else { return }
        var payload: [String: Any] = [
            "stage": stage,
            "request_id": requestID,
            "missing": true,
            "reason": reason,
        ]
        if let short = fingerprint(currentExecutionSessionID ?? sessionID) {
            payload["session_fingerprint"] = short
        }
        if let previousStage { payload["previous_stage"] = previousStage }
        emit(payload)
    }

    private struct Signature {
        let role: String
        let contentBytes: Int
        let contentSHA256: String
        let structureSHA256: String
        let hasToolCalls: Bool
        let toolCallCount: Int
        let isToolResult: Bool
        let toolIdentitySHA256: String?

        var payload: [String: Any] {
            var value: [String: Any] = [
                "role": role,
                "content_bytes": contentBytes,
                "content_sha256": contentSHA256,
                "structure_sha256": structureSHA256,
                "has_tool_calls": hasToolCalls,
                "tool_call_count": toolCallCount,
                "is_tool_result": isToolResult,
            ]
            if let toolIdentitySHA256 { value["tool_identity_sha256"] = toolIdentitySHA256 }
            return value
        }
    }

    private static func signatures(_ messages: [JSONValue]) -> [Signature] {
        messages.map { message in
            let object = message.object ?? [:]
            let role = (object["role"]?.string ?? "user").lowercased()
            let content = object["content"]?.messageText ?? ""
            let calls: [JSONValue]
            if case .array(let values)? = object["tool_calls"] {
                calls = values
            } else {
                calls = []
            }
            var identities: [[String: String]] = []
            for call in calls {
                let callObject = call.object ?? [:]
                let function = callObject["function"]?.object ?? [:]
                identities.append([
                    "id": callObject["id"]?.string ?? "",
                    "name": function["name"]?.string ?? "",
                ])
            }
            if role == "tool" {
                identities.append([
                    "id": object["tool_call_id"]?.string ?? "",
                    "name": object["name"]?.string ?? "",
                ])
            }
            return Signature(
                role: role,
                contentBytes: content.utf8.count,
                contentSHA256: sha256(content),
                structureSHA256: structureSHA(message),
                hasToolCalls: !calls.isEmpty,
                toolCallCount: calls.count,
                isToolResult: role == "tool",
                toolIdentitySHA256: identities.isEmpty ? nil : sha256(canonical(identities)))
        }
    }

    private static func firstDifference(_ lhs: [Signature], _ rhs: [Signature]) -> Int? {
        for index in 0..<max(lhs.count, rhs.count) {
            if index >= lhs.count || index >= rhs.count { return index }
            if lhs[index].structureSHA256 != rhs[index].structureSHA256 { return index }
        }
        return nil
    }

    static func sourceStructureSHA(_ value: JSONValue) -> String {
        structureSHA(value)
    }

    private static func structureSHA(_ value: JSONValue) -> String {
        sha256(canonical(value.toAny()))
    }

    private static func sha256(_ value: String) -> String {
        NativeSHA256.hexDigest(Data(value.utf8))
    }

    private static func sequenceSHA(_ values: [String]) -> String {
        var sequence = ""
        for value in values {
            sequence.append("\(value.utf8.count):\(value)")
        }
        return sha256(sequence)
    }

    private static func canonical(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(
                withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "invalid-json" }
        return text
    }

    private static func emit(_ payload: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(
                withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        let line = "[MSG_SIG] \(json)"
        #if DEBUG
        if let sink { sink(line); return }
        #endif
        RuntimeTraceLogger.shared.trace(line)
    }

    private final class DiagnosticStageTracker: @unchecked Sendable {
        private let lock = NSLock()
        private let requestID: String
        private let sessionID: String
        private var stages: Set<String> = []
        private var terminalReason = "stage_not_reached"

        init(requestID: String, sessionID: String) {
            self.requestID = requestID
            self.sessionID = sessionID
        }

        func begin(_ stage: String, requestID: String) -> Bool {
            guard requestID == self.requestID else { return false }
            return lock.withLock { stages.insert(stage).inserted }
        }

        func setTerminalReason(_ reason: String) {
            lock.withLock { terminalReason = reason }
        }

        func recordTerminalGaps() {
            let outcome = lock.withLock { () -> ([(String, String)], String) in
                let previous = ["B0", "B1", "B2", "B3", "B4", "B5", "B6"]
                let gaps = previous.enumerated().compactMap { index, stage -> (String, String)? in
                    stages.contains(stage) ? nil : (stage, previous[max(0, index - 1)])
                }
                return (gaps, terminalReason)
            }
            for (stage, previousStage) in outcome.0 {
                MessageSignatureDiagnostics.recordMissing(
                    stage: stage, requestID: requestID, sessionID: sessionID,
                    reason: outcome.1, previousStage: previousStage)
            }
        }
    }
}
