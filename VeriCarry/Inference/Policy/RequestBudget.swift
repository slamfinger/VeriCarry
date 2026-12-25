import Foundation
import VeriCarryRuntimeContract

/// Request budget fails fast; an over-budget turn returns 503.
///
/// Checks whether this turn's prefill fits the current budget, not whether the model can answer.
/// Speed samples require matching model, tokenizer, and chat template identities.
/// With no match, do not fabricate speed; use same-identity calibration or historical
/// observations for the same rendered prompt, else mark the gate inactive, never blocked.

// MARK: - Verdict

nonisolated public struct RequestBudgetIdentity: Hashable, Sendable {
    public let model: String
    public let tokenizer: String
    public let template: String

    public init(model: String, tokenizer: String, template: String) {
        self.model = model
        self.tokenizer = tokenizer
        self.template = template
    }
}

public enum RequestBudgetVerdictKind: String, Sendable {
    /// Estimated inside budget.
    case admitWithinBudget
    /// Estimated over budget from matched rate samples.
    case rejectEstimated
    /// Over budget from a prior real attempt on the exact same payload.
    case rejectPriorAttempt
    /// A prior attempt on this payload completed inside budget.
    case admitPriorAttempt
    /// Gate inactive: no matched sample, no calibration record, no observation.
    case insufficientSamples
    /// Gate inactive: render/tokenize failed.
    case estimateUnavailable
    /// Gate inactive: explicit local disable.
    case disabled
    /// Gate inactive: exact-payload identity cannot be defined (empty transcript).
    case emptyTranscript

    /// Trace / response spelling (snake_case). The raw value stays the Swift
    /// case name so decoding/log parsing elsewhere is unaffected.
    public var wireName: String {
        switch self {
        case .admitWithinBudget: return "admit_within_budget"
        case .rejectEstimated: return "reject_estimated"
        case .rejectPriorAttempt: return "reject_prior_attempt"
        case .admitPriorAttempt: return "admit_prior_attempt"
        case .insufficientSamples: return "insufficient_samples"
        case .estimateUnavailable: return "estimate_unavailable"
        case .disabled: return "disabled"
        case .emptyTranscript: return "empty_transcript"
        }
    }
}

public struct RequestBudgetVerdict: Sendable {
    public let kind: RequestBudgetVerdictKind
    public let promptTokens: Int
    public let estimatedPrefillMs: Int
    public let budgetMs: Int
    public let prefillBudgetMs: Int
    public let samples: Int
    public let bucket: String
    public let promptDigest: String
    public let rateTokPerSecond: Double?
    public let priorProcessed: Int?
    public let priorTotal: Int?
    public let priorElapsedMs: Int?
    public let priorRequestID: String?
    /// True when this verdict was served from the TTL reject cache instead of
    /// a fresh decision. Requirement 5: a repeated over-budget payload must not
    /// redo the full render/estimate before being refused again.
    public let cached: Bool
    /// The memory-pool prefix boundary this verdict credited: the longest entry
    /// that passed the same gate adoption uses (namespace, ES identity,
    /// chain-hash reconcile, bind authority). Zero whenever anything about the
    /// candidate fails to prove out, so the estimate falls back to a full cold
    /// prefill. A candidate merely existing is never credit. No default value on
    /// purpose: every construction site must state the credit.
    public let memoryMatchedTokens: Int

    public var isReject: Bool {
        kind == .rejectEstimated || kind == .rejectPriorAttempt
    }

    public var gateWasActive: Bool {
        switch kind {
        case .admitWithinBudget, .rejectEstimated, .rejectPriorAttempt, .admitPriorAttempt:
            return true
        case .insufficientSamples, .estimateUnavailable, .disabled, .emptyTranscript:
            return false
        }
    }

    func withCached() -> RequestBudgetVerdict {
        RequestBudgetVerdict(
            kind: kind, promptTokens: promptTokens,
            estimatedPrefillMs: estimatedPrefillMs, budgetMs: budgetMs,
            prefillBudgetMs: prefillBudgetMs, samples: samples, bucket: bucket,
            promptDigest: promptDigest, rateTokPerSecond: rateTokPerSecond,
            priorProcessed: priorProcessed, priorTotal: priorTotal,
            priorElapsedMs: priorElapsedMs, priorRequestID: priorRequestID,
            cached: true, memoryMatchedTokens: memoryMatchedTokens)
    }

    /// A runtime that cannot evaluate at all (server torn down mid-request).
    /// Inactive, never a refusal.
    static func unavailable() -> RequestBudgetVerdict {
        RequestBudgetVerdict(
            kind: .estimateUnavailable, promptTokens: 0, estimatedPrefillMs: 0,
            budgetMs: 0, prefillBudgetMs: 0, samples: 0, bucket: "unknown",
            promptDigest: "", rateTokPerSecond: nil, priorProcessed: nil,
            priorTotal: nil, priorElapsedMs: nil, priorRequestID: nil,
            cached: false, memoryMatchedTokens: 0)
    }
}

// MARK: - Controller

nonisolated public final class RequestBudgetController: @unchecked Sendable {

    public static let shared = RequestBudgetController()

    /// Prefill duration is not an admission condition; there is no withdrawn-rejection state.
    /// The 503 path, `gate=withdrawn` accounting, and `enforced=0` suffix are absent.
    /// Verdict, estMs, and samples are still computed and traced as readouts only.
    /// Open limit: sample contamination affects readout trust, not admission.
    private struct RateKey: Hashable {
        let identity: RequestBudgetIdentity
        let bucket: String
    }

    /// Observation key. A struct, not `model|tokenizer|template|digest`: those
    /// fields are free-form and may contain the separator, so `a|b` + `c` and
    /// `a` + `b|c` would share one slot — one identity reading another's
    /// evidence. Same reason for `RejectKey` below.
    private struct ObservationKey: Hashable {
        let identity: RequestBudgetIdentity
        let digest: String
    }

    /// The reject cache is keyed by the credit too: a refusal computed while the
    /// pool had nothing provable must not keep suppressing the same payload
    /// after a cancel put an adoptable boundary in it. `maxTokens` is part of
    /// the key because it decides the generation reserve, hence the prefill
    /// budget the refusal was measured against: a refusal computed for a
    /// 60 s-generation request must not be replayed for a short-generation
    /// retry that has more prefill room.
    private struct RejectKey: Hashable {
        let identity: RequestBudgetIdentity
        let bucket: String
        let budgetMs: Int
        let maxTokens: Int
        let matched: Int
        let digest: String
    }

    private struct Sample {
        let tokens: Int
        let seconds: Double
        let at: Date
        let source: String
    }

    private struct Observation {
        let processed: Int
        let total: Int
        let elapsed: Double
        let at: Date
        let requestID: String
        let completed: Bool
        /// The bucket this attempt actually prefilled. A hot delta rate must
        /// never be used to project a later cold prefill of the same payload.
        let bucket: String
    }

    private struct CachedReject {
        let verdict: RequestBudgetVerdict
        let at: Date
        /// Evidence revision the refusal was derived from. A newer
        /// sample/observation/calibration seed makes this refusal stale: the
        /// next decide re-derives instead of replaying it for the rest of the
        /// TTL. A fixed TTL alone would let one bad early measurement suppress
        /// legitimate retries after better evidence exists.
        let evidenceEpoch: UInt64
    }

    /// Recent K samples only; P10 uses these recent K with time decay.
    private static let sampleWindow = 8
    /// Samples within `budgetFreshSampleAgeSeconds` keep their value; older
    /// samples are scaled by `budgetStaleSamplePenalty` (more pessimistic).
    /// Samples older than `budgetMaxSampleAgeSeconds` are excluded: paging and
    /// thermal changes make old readings stale.
    private static var freshSampleAge: TimeInterval { RuntimeConfig.tuning.budgetFreshSampleAgeSeconds }
    private static var maxSampleAge: TimeInterval { RuntimeConfig.tuning.budgetMaxSampleAgeSeconds }
    private static var staleSamplePenalty: Double { RuntimeConfig.tuning.budgetStaleSamplePenalty }
    /// Observations for the same payload are kept 30 min: enough to cover the
    /// 0.2 s retry cadence (`tuning.budgetObservationTTLSeconds`).
    private static var observationTTL: TimeInterval {
        RuntimeConfig.tuning.budgetObservationTTLSeconds
    }
    /// A repeated rejection hits the cache, skipping rendering and tokenization
    /// (`tuning.budgetRejectCacheTTLSeconds`).
    private static var rejectCacheTTL: TimeInterval {
        RuntimeConfig.tuning.budgetRejectCacheTTLSeconds
    }
    /// Calibration records are used for at most 30 days
    /// (`tuning.budgetCalibrationMaxAgeDays`).
    private static var calibrationMaxAge: TimeInterval {
        RuntimeConfig.tuning.budgetCalibrationMaxAgeDays * 24 * 3600
    }
    /// Small sample counts raise the safety margin; sufficient samples return to the design value.
    private static var fewSampleCount: Int { RuntimeConfig.tuning.budgetFewSampleCount }
    private static var fewSampleMargin: Double { RuntimeConfig.tuning.budgetFewSampleMargin }
    private static let steadyMargin = 1.25
    /// Upper bound on a duration that can be a real prefill: anything longer is
    /// a counting mistake, not throughput, and must not become evidence.
    private static let maxPlausibleSeconds: Double = 6 * 3600

    private let lock = NSLock()
    /// Serialises the one-time calibration load. Without it a second first
    /// caller can observe `calibrationLoaded == true` while the sample table is
    /// still empty and report `insufficientSamples` for evidence that exists.
    /// Lock order is always `calibrationLoadLock` → `lock`.
    private let calibrationLoadLock = NSLock()
    private var samples: [RateKey: [Sample]] = [:]
    private var calibrationSamples: [RateKey: [Sample]] = [:]
    private var observations: [ObservationKey: Observation] = [:]
    private var rejectCache: [RejectKey: CachedReject] = [:]
    private var promptDigestsByRequest: [String: (digest: String, at: Date)] = [:]
    private var lastCalibrationWrite = Date.distantPast
    private var calibrationLoaded = false
    /// Bumped whenever the evidence a verdict can be derived from changes
    /// (new rate sample, new per-payload observation, calibration seeds).
    private var evidenceEpoch: UInt64 = 0
    /// The `[BUDGET]` text line is human-facing after-the-fact evidence; the verdict itself
    /// stays in-process as a typed record, which acceptance and calibration read. Log format
    /// may change or be noise-filtered, but the verdict must not become unreadable.
    private var verdictRecords: [VerdictRecord] = []
    private var verdictSerial: UInt64 = 0

    private init() {}

    // MARK: Structured verdict ledger

    /// Full archive of one budget verdict. Fields come from `RequestBudgetVerdict` and are not
    /// re-derived; this stores them in arrival order.
    public struct VerdictRecord: Sendable {
        public let serial: UInt64
        public let requestID: String
        public let verdict: RequestBudgetVerdict
        /// Cold: full rendered tokens this turn. Hot: delta not covered by the live session.
        public let fullTokens: Int
        public let deltaTokens: Int
        public let at: Date
    }

    /// Keep only recent entries: acceptance reads post-turn verdicts here, not a long-term log.
    private static let verdictWindow = 64

    /// Records one verdict. `serial` is monotonic; callers take `verdictCursor()` first,
    /// then use `verdicts(after:)` to read their own turn.
    public func recordVerdict(
        requestID: String,
        verdict: RequestBudgetVerdict,
        fullTokens: Int,
        deltaTokens: Int,
        at now: Date = Date()
    ) {
        lock.lock()
        verdictSerial &+= 1
        verdictRecords.append(
            VerdictRecord(
                serial: verdictSerial, requestID: requestID, verdict: verdict,
                fullTokens: fullTokens, deltaTokens: deltaTokens, at: now))
        if verdictRecords.count > Self.verdictWindow {
            verdictRecords.removeFirst(verdictRecords.count - Self.verdictWindow)
        }
        lock.unlock()
    }

    /// Current archive cursor. Every verdict recorded later has a larger `serial`.
    public var verdictCursor: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return verdictSerial
    }

    /// Decisions for entries past the cursor (window entries included), in arrival order.
    public func verdicts(after serial: UInt64) -> [VerdictRecord] {
        lock.lock()
        defer { lock.unlock() }
        return verdictRecords.filter { $0.serial > serial }
    }

    // MARK: Recording

    /// Writes the sample after real prefill completes. `tokens` must be the tokens
    /// actually prefilled this round (cold = full; hot = delta = promptTokens -
    /// cacheHitTokens); `seconds` must be the engine's promptTime, else wall clock.
    public func recordPrefillSample(
        identity: RequestBudgetIdentity,
        bucket: String,
        tokens: Int,
        seconds: Double,
        source: String,
        at now: Date = Date()
    ) {
        guard tokens > 0, seconds > 0, seconds.isFinite,
              seconds < Self.maxPlausibleSeconds else { return }
        let key = RateKey(identity: identity, bucket: bucket)
        lock.lock()
        var list = samples[key] ?? []
        list.append(Sample(tokens: tokens, seconds: seconds, at: now, source: source))
        if list.count > Self.sampleWindow {
            list.removeFirst(list.count - Self.sampleWindow)
        }
        samples[key] = list
        evidenceEpoch &+= 1
        lock.unlock()
        persistCalibrationIfNeeded()
    }

    /// Failed/cancelled-round observations: keeps the same payload from reading as new.
    public func recordObservedAttempt(
        identity: RequestBudgetIdentity,
        bucket: String,
        promptDigest: String,
        processed: Int,
        total: Int,
        elapsed: Double,
        requestID: String,
        completed: Bool,
        at now: Date = Date()
    ) {
        guard !promptDigest.isEmpty, total > 0 else { return }
        // A duration that cannot be a prefill time is not evidence: a
        // non-finite or absurd value would project an unbounded estimate (and
        // trap in the Int conversion) instead of telling the gate anything.
        guard elapsed.isFinite, elapsed >= 0, elapsed < Self.maxPlausibleSeconds else { return }
        let key = ObservationKey(identity: identity, digest: promptDigest)
        lock.lock()
        // Latest observation for a payload supersedes older ones: a retry is the same request.
        observations[key] = Observation(
            processed: processed, total: total, elapsed: elapsed,
            at: now, requestID: requestID, completed: completed, bucket: bucket)
        evidenceEpoch &+= 1
        pruneLocked(now: now)
        lock.unlock()
    }

    public func rememberPromptDigest(requestID: String, digest: String, at now: Date = Date()) {
        guard !digest.isEmpty else { return }
        lock.lock()
        promptDigestsByRequest[requestID] = (digest, now)
        lock.unlock()
    }

    public func promptDigest(requestID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = promptDigestsByRequest[requestID],
              Date().timeIntervalSince(entry.at) < Self.observationTTL else { return nil }
        return entry.digest
    }

    public func forgetRequest(requestID: String) {
        lock.lock()
        promptDigestsByRequest.removeValue(forKey: requestID)
        lock.unlock()
    }

    // MARK: Decision

    /// `tokens` is the counted prefill work for this turn BEFORE any memory-pool
    /// credit (cold = whole rendered prompt, hot = the delta).
    /// `memoryMatchedTokens` is the credit the caller proved against the
    /// in-memory prefix pool: that many leading tokens are already represented
    /// by a boundary that passed the ADOPTION gate, so this turn actually pays
    /// `tokens - credit`. The subtraction lives here, in one place, so no
    /// estimate is built from the full prompt while a refusal cache key or
    /// projection uses the shortened one. Callers pass 0 unless the whole gate
    /// passed — an unproven candidate never shortens anything, and a credit can
    /// never claim the entire prompt (at least one token is always estimated as
    /// work).
    public func decide(
        identity: RequestBudgetIdentity,
        bucket: String,
        promptDigest: String,
        tokens: Int,
        budgetMs: Int,
        maxTokens: Int,
        memoryMatchedTokens: Int = 0,
        now: Date = Date()
    ) -> RequestBudgetVerdict {
        let matched = max(0, min(memoryMatchedTokens, max(0, tokens - 1)))
        let remaining = max(1, tokens - matched)
        let prefillBudgetMs = Self.prefillBudgetMs(budgetMs: budgetMs, maxTokens: maxTokens)
        guard budgetMs > 0 else {
            return verdict(
                .disabled, tokens: tokens, estimatedMs: 0,
                budgetMs: budgetMs, prefillBudgetMs: prefillBudgetMs,
                samples: 0, bucket: bucket, digest: promptDigest,
                rate: nil, observation: nil, matched: matched)
        }
        guard tokens > 0, !promptDigest.isEmpty else {
            return verdict(
                .emptyTranscript, tokens: tokens, estimatedMs: 0,
                budgetMs: budgetMs, prefillBudgetMs: prefillBudgetMs,
                samples: 0, bucket: bucket, digest: promptDigest,
                rate: nil, observation: nil, matched: matched)
        }

        loadCalibrationIfNeeded(now: now)
        let cacheKey = RejectKey(
            identity: identity, bucket: bucket, budgetMs: budgetMs,
            maxTokens: maxTokens, matched: matched, digest: promptDigest)
        lock.lock()
        let cached = rejectCache[cacheKey]
        let observation = observations[ObservationKey(identity: identity, digest: promptDigest)]
        let liveSamples = samples[RateKey(identity: identity, bucket: bucket)] ?? []
        let seeds = calibrationSamples[RateKey(identity: identity, bucket: bucket)] ?? []
        let epoch = evidenceEpoch
        pruneLocked(now: now)
        if let cached, cached.evidenceEpoch != epoch {
            // The evidence this refusal was derived from has changed. Replay
            // would keep blocking on a measurement that no longer holds; drop
            // it and decide again on the current evidence.
            rejectCache.removeValue(forKey: cacheKey)
        }
        lock.unlock()

        if let cached, cached.evidenceEpoch == epoch,
            now.timeIntervalSince(cached.at) < Self.rejectCacheTTL
        {
            return cached.verdict.withCached()
        }

        // Real observations of a payload outrank any speed estimate, and only compare
        // within one bucket: a hot delta rate cannot project a later cold prefill.
        if let observation, observation.bucket == bucket,
            now.timeIntervalSince(observation.at) <= Self.observationTTL
        {
            if !observation.completed, observation.processed > 0, observation.elapsed > 0 {
                // Unfinished round: observed time is a lower bound, so scale it by the processed
                // fraction to the segment this round truly pays — bounds the memory pool already
                // proved no longer count as pending tokens, else the cancel→retry loop never clears.
                let projected = observation.elapsed * Double(remaining)
                    / Double(observation.processed)
                let measuredRate = Double(observation.processed) / observation.elapsed
                if projected * 1000 > Double(prefillBudgetMs) {
                    let v = verdict(
                        .rejectPriorAttempt, tokens: tokens,
                        estimatedMs: Self.milliseconds(seconds: projected),
                        budgetMs: budgetMs, prefillBudgetMs: prefillBudgetMs,
                        samples: 0, bucket: bucket, digest: promptDigest,
                        rate: measuredRate, observation: observation, matched: matched)
                    lock.lock()
                    rejectCache[cacheKey] = CachedReject(
                        verdict: v, at: now, evidenceEpoch: epoch)
                    lock.unlock()
                    return v
                }
            }
            if observation.completed, observation.elapsed > 0, observation.processed > 0 {
                let measuredRate = Double(observation.processed) / observation.elapsed
                let projected = Double(remaining) / max(measuredRate, 0.001)
                    * Self.steadyMargin
                if projected * 1000 > Double(prefillBudgetMs) {
                    let v = verdict(
                        .rejectPriorAttempt, tokens: tokens,
                        estimatedMs: Self.milliseconds(seconds: projected),
                        budgetMs: budgetMs, prefillBudgetMs: prefillBudgetMs,
                        samples: 0, bucket: bucket, digest: promptDigest,
                        rate: measuredRate, observation: observation, matched: matched)
                    lock.lock()
                    rejectCache[cacheKey] = CachedReject(
                        verdict: v, at: now, evidenceEpoch: epoch)
                    lock.unlock()
                    return v
                }
                return verdict(
                    .admitPriorAttempt, tokens: tokens,
                    estimatedMs: Self.milliseconds(seconds: projected),
                    budgetMs: budgetMs, prefillBudgetMs: prefillBudgetMs,
                    samples: 0, bucket: bucket, digest: promptDigest,
                    rate: measuredRate, observation: observation, matched: matched)
            }
        }

        // Rate samples for matching identities, from memory and calibration records.
        let merged = Self.newestFirst(liveSamples + seeds)
        let usable = merged.prefix(Self.sampleWindow).map { sample -> Sample in
            guard now.timeIntervalSince(sample.at) > Self.freshSampleAge else { return sample }
            return Sample(
                tokens: sample.tokens,
                seconds: sample.seconds * Self.staleSamplePenalty,
                at: sample.at, source: sample.source)
        }.filter { now.timeIntervalSince($0.at) <= Self.maxSampleAge }

        guard !usable.isEmpty else {
            // Gate not in effect: it must not report a block, nor be filled with fake samples.
            return verdict(
                .insufficientSamples, tokens: tokens, estimatedMs: 0,
                budgetMs: budgetMs, prefillBudgetMs: prefillBudgetMs,
                samples: 0, bucket: bucket, digest: promptDigest,
                rate: nil, observation: nil, matched: matched)
        }

        let rate = Self.p10(usable.map { Double($0.tokens) / $0.seconds })
        let margin = usable.count < Self.fewSampleCount
            ? Self.fewSampleMargin : Self.steadyMargin
        let estimatedSeconds = Double(remaining) / max(rate, 0.001) * margin
        let estimatedMs = Self.milliseconds(seconds: estimatedSeconds)
        // Compare the unrounded projection: truncating to whole milliseconds
        // first would admit a request that is over budget by less than 1 ms.
        if estimatedSeconds * 1000 > Double(prefillBudgetMs) {
            let v = verdict(
                .rejectEstimated, tokens: tokens, estimatedMs: estimatedMs,
                budgetMs: budgetMs, prefillBudgetMs: prefillBudgetMs,
                samples: usable.count, bucket: bucket, digest: promptDigest,
                rate: rate, observation: nil, matched: matched)
            lock.lock()
            rejectCache[cacheKey] = CachedReject(
                verdict: v, at: now, evidenceEpoch: epoch)
            lock.unlock()
            return v
        }
        return verdict(
            .admitWithinBudget, tokens: tokens, estimatedMs: estimatedMs,
            budgetMs: budgetMs, prefillBudgetMs: prefillBudgetMs,
            samples: usable.count, bucket: bucket, digest: promptDigest,
            rate: rate, observation: nil, matched: matched)
    }

    // MARK: Budget math

    /// `prefill_budget = budget - reserve`; reserve keeps time for generation.
    /// `max_tokens` is a cap, not a duration estimate: uncapped, the default 4096
    /// would mark any request over budget. The reserve is therefore capped at 15s,
    /// assuming a floor of 20 tok/s — a safety assumption, not a performance constant.
    static func prefillBudgetMs(budgetMs: Int, maxTokens: Int) -> Int {
        let tokenCap = max(0, maxTokens)
        let projected = Double(tokenCap) / 20.0 * 1000
        let reserve = max(5000.0, min(15000.0, projected))
        return max(0, budgetMs - Int(reserve))
    }

    static func p10(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let rank = max(0, Int((Double(sorted.count - 1) * 0.10).rounded(.down)))
        return sorted[rank]
    }

    /// Whole milliseconds for a projection, saturated instead of trapping:
    /// a huge token count or a very small rate overflows `Int` in `Double`, and
    /// `Int(_:)` traps there rather than returning a bounded refusal estimate.
    /// Display only — the verdict compares the unrounded milliseconds.
    static func milliseconds(seconds: Double) -> Int {
        let ms = seconds * 1000
        guard ms > 0 else { return 0 } // negative, zero and NaN carry no duration
        if !ms.isFinite || ms >= Double(Int.max) { return Int.max }
        return Int(ms.rounded())
    }

    /// Newest first, with equal timestamps broken by the slower reading first.
    /// `sorted` on `at` alone is not stable, so equal stamps would enter the
    /// window in whatever order the input happened to have; taking the slower
    /// one first keeps the window (and therefore p10) on the pessimistic side
    /// and makes the same evidence set compute the same rate every time.
    private static func newestFirst(_ list: [Sample]) -> [Sample] {
        func rate(_ sample: Sample) -> Double {
            let value = Double(sample.tokens) / sample.seconds
            return value.isFinite ? value : 0
        }
        return list.sorted { a, b in
            if a.at != b.at { return a.at > b.at }
            let rateA = rate(a), rateB = rate(b)
            if rateA != rateB { return rateA < rateB }
            if a.tokens != b.tokens { return a.tokens < b.tokens }
            return a.seconds > b.seconds
        }
    }

    private func verdict(
        _ kind: RequestBudgetVerdictKind,
        tokens: Int,
        estimatedMs: Int,
        budgetMs: Int,
        prefillBudgetMs: Int,
        samples: Int,
        bucket: String,
        digest: String,
        rate: Double?,
        observation: Observation?,
        matched: Int = 0,
        cached: Bool = false
    ) -> RequestBudgetVerdict {
        RequestBudgetVerdict(
            kind: kind, promptTokens: tokens, estimatedPrefillMs: estimatedMs,
            budgetMs: budgetMs, prefillBudgetMs: prefillBudgetMs,
            samples: samples, bucket: bucket, promptDigest: digest,
            rateTokPerSecond: rate,
            priorProcessed: observation?.processed,
            priorTotal: observation?.total,
            priorElapsedMs: observation.map { Self.milliseconds(seconds: $0.elapsed) },
            priorRequestID: observation?.requestID,
            cached: cached, memoryMatchedTokens: matched)
    }

    private func pruneLocked(now: Date) {
        observations = observations.filter {
            now.timeIntervalSince($0.value.at) <= Self.observationTTL
        }
        rejectCache = rejectCache.filter {
            now.timeIntervalSince($0.value.at) < Self.rejectCacheTTL
        }
        promptDigestsByRequest = promptDigestsByRequest.filter {
            now.timeIntervalSince($0.value.at) < Self.observationTTL
        }
    }

    // MARK: Calibration record

    private struct CalibrationFile: Codable {
        struct Record: Codable {
            struct Entry: Codable {
                let tokens: Int
                let seconds: Double
                let at: Double
                let source: String
            }
            let model: String
            let tokenizer: String
            let template: String
            let bucket: String
            let samples: [Entry]
        }
        var version: Int
        var records: [Record]
    }

    static var calibrationURL: URL {
        ManagedPaths.managedRoot().appendingPathComponent("budget-calibration.json")
    }

    /// Calibration and live runs share one record: rates measured during calibration
    /// still let the first request after a restart be judged instead of allowed by default.
    private func loadCalibrationIfNeeded(now: Date) {
        calibrationLoadLock.lock()
        defer { calibrationLoadLock.unlock() }
        lock.lock()
        let alreadyLoaded = calibrationLoaded
        lock.unlock()
        guard !alreadyLoaded else { return }

        let url = Self.calibrationURL
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(CalibrationFile.self, from: data),
              file.version == 1 else {
            lock.lock()
            calibrationLoaded = true
            lock.unlock()
            return
        }
        var loaded: [RateKey: [Sample]] = [:]
        for record in file.records {
            let identity = RequestBudgetIdentity(
                model: record.model, tokenizer: record.tokenizer, template: record.template)
            let key = RateKey(identity: identity, bucket: record.bucket)
            let entries = record.samples.compactMap { entry -> Sample? in
                let at = Date(timeIntervalSince1970: entry.at)
                guard now.timeIntervalSince(at) <= Self.calibrationMaxAge,
                      entry.tokens > 0, entry.seconds > 0, entry.seconds.isFinite else { return nil }
                return Sample(
                    tokens: entry.tokens, seconds: entry.seconds,
                    at: at, source: "calibration:" + entry.source)
            }
            guard !entries.isEmpty else { continue }
            loaded[key] = Array(Self.newestFirst(entries).prefix(Self.sampleWindow))
        }
        lock.lock()
        calibrationSamples = loaded
        if !loaded.isEmpty { evidenceEpoch &+= 1 }
        calibrationLoaded = true
        lock.unlock()
    }

    /// Called before the first decision; loads the calibration records.
    public func prepare(now: Date = Date()) {
        loadCalibrationIfNeeded(now: now)
    }

    private func persistCalibrationIfNeeded() {
        let now = Date()
        lock.lock()
        guard now.timeIntervalSince(lastCalibrationWrite) > 5 else {
            lock.unlock()
            return
        }
        lastCalibrationWrite = now
        let snapshot = samples
        lock.unlock()

        var records: [CalibrationFile.Record] = []
        for (key, list) in snapshot {
            let entries = list.map {
                CalibrationFile.Record.Entry(
                    tokens: $0.tokens, seconds: $0.seconds,
                    at: $0.at.timeIntervalSince1970, source: $0.source)
            }
            records.append(.init(
                model: key.identity.model,
                tokenizer: key.identity.tokenizer,
                template: key.identity.template,
                bucket: key.bucket,
                samples: entries))
        }
        guard !records.isEmpty else { return }
        let file = CalibrationFile(version: 1, records: records)
        guard let data = try? JSONEncoder().encode(file) else { return }
        let url = Self.calibrationURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Test hooks

    /// Tests only: drop all state so cases cannot leak into each other. The
    /// persisted calibration record is part of that state — reloading it after
    /// a reset would count samples twice.
    func resetForTesting() {
        calibrationLoadLock.lock()
        defer { calibrationLoadLock.unlock() }
        lock.lock()
        samples.removeAll()
        calibrationSamples.removeAll()
        observations.removeAll()
        rejectCache.removeAll()
        promptDigestsByRequest.removeAll()
        verdictRecords.removeAll()
        verdictSerial = 0
        evidenceEpoch = 0
        lastCalibrationWrite = .distantPast
        calibrationLoaded = false
        lock.unlock()
        try? FileManager.default.removeItem(at: Self.calibrationURL)
    }

    func recordCalibSampleForTesting(
        identity: RequestBudgetIdentity, bucket: String,
        tokens: Int, seconds: Double, at: Date
    ) {
        lock.lock()
        var list = calibrationSamples[RateKey(identity: identity, bucket: bucket)] ?? []
        list.append(Sample(tokens: tokens, seconds: seconds, at: at, source: "calibration:test"))
        calibrationSamples[RateKey(identity: identity, bucket: bucket)] = list
        evidenceEpoch &+= 1
        lock.unlock()
    }
}

// MARK: - Post-load warm-up

/// The first prefill that completes after a model load pays the engine's
/// first-run cost (kernel compilation, weight residency). That timing is not
/// throughput: admitting it to the rate window drags the measured rate down
/// to the cold-start floor, and the gate then refuses legitimate large
/// prompts for as long as those samples stay in the window. The warm-up turn
/// is consumed once per load cycle and neither seeds the rate window nor
/// leaves a "completed" observation for its payload.
nonisolated struct PostLoadWarmupTracker: Sendable {
    private var measuredSinceLoad = false

    /// True while the first completed prefill after the last load is still
    /// unpaid.
    var isWarmupTurn: Bool { !measuredSinceLoad }

    /// A load (service start or resume) starts a new warm-up cycle.
    mutating func modelLoaded() {
        measuredSinceLoad = false
    }

    /// The first turn that completes its prefill consumes the warm-up and is
    /// reported as such; every later turn is measured normally.
    mutating func consumeCompletedPrefill() -> Bool {
        if measuredSinceLoad { return false }
        measuredSinceLoad = true
        return true
    }
}

// MARK: - Prompt digest

nonisolated public enum RequestBudgetDigest {
    /// SHA256 of the rendered token sequence. Token ids already imply tokenizer and
    /// template, so same digest + same model identity = the same engine input.
    public static func of(tokens: [Int32], model: String) -> String {
        // Portable digest: CryptoKit on Apple, the package's own SHA-256 elsewhere.
        // The wire lane must compile on Windows and Linux, where swift-crypto is
        // not a dependency of the core package.
        var hasher = NativeSHA256.Hasher()
        hasher.update(Data(model.utf8))
        let little = tokens.map { $0.littleEndian }
        little.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return }
            hasher.update(
                Data(
                    bytes: base,
                    count: buffer.count * MemoryLayout<Int32>.size))
        }
        return hasher.finalize()
    }
}
