import XCTest
@testable import VeriCarry

final class KVCacheSettingsTests: XCTestCase {
    func testNilSettingsMapToNilConfiguration() throws {
        XCTAssertNil(try NativeMLX.makeKVCacheConfig(nil))
    }

    func testAffinePresetsMapToOfficialStrategies() throws {
        let fourBit = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "affine4"))
        XCTAssertEqual(fourBit?.strategy, .affine(.fourBit))

        let eightBit = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "affine8"))
        XCTAssertEqual(eightBit?.strategy, .affine(.eightBit))
    }

    func testTurboPresetsMapToOfficialStrategies() throws {
        let quality = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "turboQuality"))
        XCTAssertEqual(quality?.strategy, .turboQuant(.qualityFirst))

        let balanced = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "turboBalanced"))
        XCTAssertEqual(balanced?.strategy, .turboQuant(.balanced))

        let memory = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "turboMemory"))
        XCTAssertEqual(memory?.strategy, .turboQuant(.memoryFirst))
    }

    func testFullPrecisionIsTheDefaultStrategy() throws {
        let none = try NativeMLX.makeKVCacheConfig(KVCacheSettings())
        XCTAssertEqual(none?.strategy, .fullPrecision)

        let explicit = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "fullPrecision"))
        XCTAssertEqual(explicit?.strategy, .fullPrecision)
    }

    func testCapacityMappingUsesOfficialDefaults() throws {
        let config = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "affine4", maxTokens: 8192))
        XCTAssertEqual(config?.capacity?.maxTokens, 8192)
        XCTAssertEqual(config?.capacity?.preservedPrefixTokens, 4)

        let custom = try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(maxTokens: 4096, preservedPrefixTokens: 8))
        XCTAssertEqual(custom?.capacity?.maxTokens, 4096)
        XCTAssertEqual(custom?.capacity?.preservedPrefixTokens, 8)
    }

    func testUnknownStrategyFailsFast() {
        XCTAssertThrowsError(try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(strategy: "aggressive")))
    }

    func testPreservedPrefixRequiresCapacity() {
        XCTAssertThrowsError(try NativeMLX.makeKVCacheConfig(
            KVCacheSettings(preservedPrefixTokens: 8)))
    }

    func testModelConfigDecodesOptionalKVCache() throws {
        // ModelConfig's synthesized decode requires all non-optional keys; verify by round-trip:
        let withoutKV = try JSONDecoder().decode(
            ModelConfig.self, from: try JSONEncoder().encode(ModelConfig()))
        XCTAssertNil(withoutKV.kvCache)

        var withKV = ModelConfig()
        withKV.kvCache = KVCacheSettings(strategy: "affine4", maxTokens: 8192)
        let decoded = try JSONDecoder().decode(
            ModelConfig.self, from: try JSONEncoder().encode(withKV))
        XCTAssertEqual(
            decoded.kvCache, KVCacheSettings(strategy: "affine4", maxTokens: 8192))
    }

    func testToolSchemaFingerprintIgnoresObjectKeyOrder() throws {
        let first = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(#"{"type":"function","function":{"name":"lookup","parameters":{"type":"object"}}}"#.utf8))
        let reordered = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(#"{"function":{"parameters":{"type":"object"},"name":"lookup"},"type":"function"}"#.utf8))
        XCTAssertEqual(
            NativeMLX.toolSchemaFingerprint([first]),
            NativeMLX.toolSchemaFingerprint([reordered]))
    }

    func testInterruptedGenerationDoesNotRetainAStaleToolSchemaProof() {
        let previous = "schema-a"
        let attempted = "schema-b"
        let afterInterruptedAttempt = NativeMLX.toolSchemaFPAfterGenAttempt(
            currentFingerprint: attempted, completed: false)
        XCTAssertNil(afterInterruptedAttempt)
        XCTAssertNotEqual(afterInterruptedAttempt, previous)
    }

    func testCompletedGenerationCommitsTheCurrentToolSchemaProof() {
        XCTAssertEqual(
            NativeMLX.toolSchemaFPAfterGenAttempt(
                currentFingerprint: "schema-b", completed: true),
            "schema-b")
    }

    func testToolSchemaFingerprintChangesWhenDeclarationChanges() throws {
        let original = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(#"{"name":"lookup","parameters":{"type":"object"}}"#.utf8))
        let changed = try JSONDecoder().decode(
            JSONValue.self,
            from: Data(#"{"name":"lookup","parameters":{"type":"string"}}"#.utf8))
        XCTAssertNotEqual(
            NativeMLX.toolSchemaFingerprint([original]),
            NativeMLX.toolSchemaFingerprint([changed]))
    }

    func testPrefillStepFollowsTheTurnsWorkNotSessionDepth() {
        // The ladder is frozen; what changed is its input. Warm deltas on a deep
        // session stay at 2048; only a one-shot chunk downshifts.
        XCTAssertEqual(RuntimeTuning.prefillStepSize(prefillTokens: 1_404), 2048)
        XCTAssertEqual(RuntimeTuning.prefillStepSize(prefillTokens: 34_360), 2048)
        XCTAssertEqual(RuntimeTuning.prefillStepSize(prefillTokens: 66_200), 1024)
        XCTAssertEqual(RuntimeTuning.prefillStepSize(prefillTokens: 121_000), 512)
    }

    func testPrefillWorkIsTokenizedOnlyWhenBytesCouldCrossATier() {
        // 64k CJK tokens is ~192k bytes, so bytes/4 alone would say 48k and keep
        // 2048 where the ladder wants 1024.
        XCTAssertTrue(NativeMLX.shouldTokenizePrefillWork(
            roughPrefillTokens: 48_000,
            maximumPrefillTokens: 192_000))
        XCTAssertFalse(NativeMLX.shouldTokenizePrefillWork(
            roughPrefillTokens: 10_000,
            maximumPrefillTokens: 40_000))
    }

    func testPrefillStepTierHonoursTheFrozenBoundsAndTheirEdges() {
        let bounds = [64_000, 96_000]
        XCTAssertEqual(RuntimeTuning.prefillStepTier(prefillTokens: 63_999, bounds: bounds), 0)
        XCTAssertEqual(
            RuntimeTuning.prefillStepTier(prefillTokens: 64_000, bounds: bounds), 1,
            "the threshold belongs to the deeper tier")
        XCTAssertEqual(RuntimeTuning.prefillStepTier(prefillTokens: 95_999, bounds: bounds), 1)
        XCTAssertEqual(RuntimeTuning.prefillStepTier(prefillTokens: 96_000, bounds: bounds), 2)
        // A well-formed custom pair is still honoured.
        XCTAssertEqual(RuntimeTuning.prefillStepTier(prefillTokens: 999, bounds: [1_000, 2_000]), 0)
        XCTAssertEqual(RuntimeTuning.prefillStepTier(prefillTokens: 1_500, bounds: [1_000, 2_000]), 1)
        XCTAssertEqual(RuntimeTuning.prefillStepTier(prefillTokens: 2_000, bounds: [1_000, 2_000]), 2)
    }

    func testMalformedPrefillStepBoundsFallBackToTheDefaults() {
        // Empty, a single entry, non-increasing, and non-positive pairs all
        // describe a ladder the chunk table cannot name: the frozen 64k/96k
        // thresholds apply instead.
        let malformed: [[Int]] = [[], [64_000], [96_000, 64_000], [64_000, 64_000], [0, 96_000], [-1, 96_000]]
        for bounds in malformed {
            XCTAssertEqual(
                RuntimeTuning.prefillStepTier(prefillTokens: 34_360, bounds: bounds), 0, "\(bounds)")
            XCTAssertEqual(
                RuntimeTuning.prefillStepTier(prefillTokens: 66_200, bounds: bounds), 1, "\(bounds)")
            XCTAssertEqual(
                RuntimeTuning.prefillStepTier(prefillTokens: 121_000, bounds: bounds), 2, "\(bounds)")
        }
    }

    func testPrefillStepSizeFallsBackForAnUnusableChunkLadder() {
        let bounds = [64_000, 96_000]
        XCTAssertEqual(
            RuntimeTuning.prefillStepSize(prefillTokens: 1_000, bounds: bounds, chunks: []), 2048)
        XCTAssertEqual(
            RuntimeTuning.prefillStepSize(prefillTokens: 1_000, bounds: bounds, chunks: [0]), 2048,
            "a zero chunk would reach the engine as prefill nothing")
        XCTAssertEqual(
            RuntimeTuning.prefillStepSize(prefillTokens: 1_000, bounds: bounds, chunks: [-512]),
            2048)
        XCTAssertEqual(
            RuntimeTuning.prefillStepSize(
                prefillTokens: 121_000, bounds: bounds, chunks: [2048, 1024]),
            1024, "a two-entry ladder keeps its last entry as the floor")
        XCTAssertEqual(
            RuntimeTuning.prefillStepSize(
                prefillTokens: 66_200, bounds: bounds, chunks: [2048, 1024, 512]),
            1024)
    }

    // MARK: RuntimeTuning environment parsing

    func testEnvTuningParsersTreatNegativeAndUnparseableValuesAsAbsent() {
        XCTAssertEqual(RuntimeTuning.parsedNonNegativeEnvInt("12"), 12)
        XCTAssertEqual(RuntimeTuning.parsedNonNegativeEnvInt("0"), 0)
        XCTAssertNil(
            RuntimeTuning.parsedNonNegativeEnvInt("-1"),
            "a negative count or budget is a typo, not a setting")
        XCTAssertNil(RuntimeTuning.parsedNonNegativeEnvInt("abc"))
        XCTAssertNil(RuntimeTuning.parsedNonNegativeEnvInt("99999999999999999999"))
        XCTAssertNil(RuntimeTuning.parsedNonNegativeEnvInt(nil))

        XCTAssertEqual(RuntimeTuning.parsedNonPositiveDisabledEnvInt("50000"), 50_000)
        XCTAssertEqual(RuntimeTuning.parsedNonPositiveDisabledEnvInt("0"), 0)
        XCTAssertEqual(
            RuntimeTuning.parsedNonPositiveDisabledEnvInt("-1"), 0,
            "a negative trigger threshold keeps the trigger off")
        XCTAssertNil(RuntimeTuning.parsedNonPositiveDisabledEnvInt("x"))
        XCTAssertNil(RuntimeTuning.parsedNonPositiveDisabledEnvInt(nil))
    }

    func testNegativeEnvOverridesNeverReachCompactionArithmetic() {
        let names = [
            "VERICARRY_DIGEST_COMPACTION_KEEP",
            "VERICARRY_DIGEST_COMPACTION_BUDGET_CHARS",
            "VERICARRY_DIGEST_COMPACTION_TRIGGER_TURNS",
            "VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS",
            "VERICARRY_DIGEST_COMPACTION_DENSE_RECENT",
        ]
        let saved = names.map { ($0, ProcessInfo.processInfo.environment[$0]) }
        defer {
            for (name, value) in saved {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
        }

        setenv("VERICARRY_DIGEST_COMPACTION_KEEP", "-3", 1)
        XCTAssertNil(
            RuntimeTuning.digestCompactionKeepRecentOverride,
            "a negative keep is not an N; the override is treated as absent")
        XCTAssertEqual(RuntimeTuning.digestCompactionKeepRecent(declared: 2), 2)
        setenv("VERICARRY_DIGEST_COMPACTION_KEEP", "0", 1)
        XCTAssertEqual(
            RuntimeTuning.digestCompactionKeepRecent(declared: 2), 0,
            "0 stays the explicit off switch")
        setenv("VERICARRY_DIGEST_COMPACTION_KEEP", "5", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionKeepRecent(declared: 2), 5)

        setenv("VERICARRY_DIGEST_COMPACTION_BUDGET_CHARS", "-1", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionBudgetChars, 4_000)
        setenv("VERICARRY_DIGEST_COMPACTION_BUDGET_CHARS", "-100", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionBudgetChars, 4_000)
        setenv("VERICARRY_DIGEST_COMPACTION_BUDGET_CHARS", "2048", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionBudgetChars, 2_048)

        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS", "-5", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionTriggerChars, 0)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_TURNS", "-2", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionTriggerTurns, 0)
        setenv("VERICARRY_DIGEST_COMPACTION_TRIGGER_CHARS", "50000", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionTriggerChars, 50_000)

        setenv("VERICARRY_DIGEST_COMPACTION_DENSE_RECENT", "-4", 1)
        XCTAssertEqual(RuntimeTuning.digestCompactionDenseRecent, 8)
    }

}
