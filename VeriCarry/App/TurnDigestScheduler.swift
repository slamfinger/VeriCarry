import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Each turn in a receipt needs a `sessionID#turnIndex`. The contract-package type does
/// not know receipts exist, and only the scheduler builds the key, so it lives here.
private extension ESISDatabase.UndigestedTurn {
    var key: String { "\(sessionID)#\(turnIndex)" }
}

private extension ESISDatabase.DigestTurnText {
    var key: String { "\(sessionID)#\(turnIndex)" }
}

/// FIFO async admission shared by incremental digest, backfill, and keyword repair.
/// Waiters suspend; this does not dedicate or block an OS thread. The current MLX
/// runtime intentionally serializes generation because concurrent dynamic-kernel
/// compilation deadlocks. Relax this limit only after real-model proof.
private actor DigestGenerationGate {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func withPermit<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async {
        if active < limit && waiters.isEmpty {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { active -= 1 }
        else { waiters.removeFirst().resume() }
    }
}

/// After a turn is written to the space, fill in its digest in the same pass.
///
/// Why loopback HTTP: the local model already serves an OpenAI-compatible API on the
/// configured port, with admission, resident cache, and logging on that path. A model
/// client inside the App would duplicate that work and bypass those gates.
///
/// Never blocks the reply (the caller enqueues and leaves); never writes a row on
/// failure (the gap stays on the missing-digest ledger); never retries to success.
///
/// One hard rule: **never take the engine from a human's inference**. The engine runs
/// one generation at a time, so "async" only spares the caller from waiting, not
/// engine queueing. Two layers: start only when idle and unused for 1.5 s; while
/// running, if anyone is queued (waiting>0), cancel this request at once to yield —
/// server stops the turn on disconnect; yielded work waits for the next idle gap.
enum TurnDigestScheduler {
    static func resolveEndpoint(
        environment: [String: String], configuredPort: Int,
        path: String = "/v1/chat/completions"
    ) -> URL {
        let port = environment["VERICARRY_PORT"].flatMap(Int.init) ?? configuredPort
        let configuredHost = environment["VERICARRY_HOST"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let host = configuredHost.flatMap { $0.isEmpty ? nil : $0 }
            ?? InferenceNodeDefaults.defaultBindHost
        var components = URLComponents()
        components.scheme = "http"
        let isBracketed = host.hasPrefix("[") && host.hasSuffix("]")
        components.host = !isBracketed && host.contains(":") ? "[\(host)]" : host
        components.port = port
        components.path = path
        return components.url!
    }

    /// Who wrote the summary: VeriCarry's own mechanical lane, not a model. Owner
    /// ruling 2026-12-05-③ — the digest is recorded by the VeriCarry side and
    /// recorded as `vericarry`; the answering model lives in `sourceRoute`, never here.
    /// The value is a label, not a route: nothing resolves it and nothing may
    /// treat it as a model id.
    static var model = "vericarry"

    /// Tests that check wording must intercept the HTTP layer with a URLProtocol stub.
    /// The product path is always `shared`; only tests write it, as with `model`.
    static var completeSession: URLSession = .shared

    private struct Job: Equatable, Sendable {
        let sessionID: String
        let turnIndex: Int
        let question: String
        let answer: String
        var key: String { "\(sessionID)#\(turnIndex)" }
        var bytes: Int { question.utf8.count + answer.utf8.count }
        var questionSHA256: String {
            TurnDigestText.sourceSHA256(question)
        }
        var answerSHA256: String {
            TurnDigestText.sourceSHA256(answer)
        }
    }

    private enum KeywordRepairOutcome: Sendable {
        case written
        case badFormat
        case noNewWords
        case writeFailed(String)
    }

    /// The error type lives in the contract package (failure classification must be
    /// asserted in package tests); this alias keeps every catch site unchanged.
    private typealias Digestion = DigestRepairReceipt.DigestionError

    /// Yield count: the backfill loop awaits sequentially, so a locked box suffices.
    private final class YieldCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func inc() {
            lock.lock(); count += 1; lock.unlock()
        }
        var value: Int {
            lock.lock(); defer { lock.unlock() }
            return count
        }
    }

    /// Stop switch. Written on the main thread, read on background threads, so state
    /// must pass through a lock: `@unchecked Sendable` does not synchronize.
    /// Every generation path polls it every 300 ms and cancels the request on sight.
    nonisolated final class DigestStop: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock(); cancelled = true; lock.unlock()
        }

        func reset() {
            lock.lock(); cancelled = false; lock.unlock()
        }
    }

    private static let state = DispatchQueue(label: "vericarry.turn-digest")
    /// Shared FIFO admission prevents two background clients from self-cancelling.
    /// Current MLX generation is deliberately single-flight; this gate is async,
    /// so drain/backfill/keyword workers do not occupy a dedicated thread.
    private static let generationGate = DigestGenerationGate(limit: 1)
    private static var pending: [Job] = []
    private static var queued = Set<String>()
    private static var activeKey: String?
    private static var working = false
    private static var pendingBytes = 0
    /// Attempts per turn. **Diagnostic only**: no cap, no deadline discard — treating a
    /// transient failure (model not up yet) as done would strand the gap from backfill.
    private static var attempts: [String: Int] = [:]
    /// Terminal failures are deferred for this process lifetime; the durable IS gap
    /// remains available for a later launch or explicit repair.
    private static var deferredKeys = Set<String>()
    /// Test-only override; nil preserves the production idle quiet period.
    static var idleQuietPeriodForTesting: TimeInterval?
    /// Isolates scheduler tests from admission counters left by unrelated app tests.
    /// Production leaves this nil and reads the live runtime reporter.
    static var admissionLivenessForTesting: (@Sendable () -> (active: Int, waiting: Int))?

    private static func admissionLiveness() -> (active: Int, waiting: Int) {
        admissionLivenessForTesting?() ?? RuntimeStateReporter.shared.admissionLiveness()
    }

    /// One non-blocking probe: is the engine free right now?
    /// Shared with `TurnDigestTopicQueue`, which drains only while inference is idle.
    static func isInferenceIdle() -> Bool {
        let live = admissionLiveness()
        return live.active == 0 && live.waiting == 0
            && !RuntimeStateReporter.shared.isLocalInferenceBusy
    }
    /// Last transient failure. Queued work has no other visible surface (logs go to
    /// Console), so on failure it must answer: which turn, why, how many tries.
    private static var transientFailure: (key: String, reason: String, tries: Int)?

    /// How many turns remain queued (for diagnostics and tests).
    static var pendingDepth: Int { state.sync { pending.count } }

    /// Last transient failure (for diagnostics and tests). Success or permanent failure
    /// does not clear it — it records why the last attempt failed, not if work remains.
    static var lastTransientFailure: (key: String, reason: String, tries: Int)? {
        state.sync { transientFailure }
    }

    /// Tests that swap VERICARRY_HOME or remove an isolated database must wait for
    /// the detached drain task to relinquish its worker ownership first.
    /// A zero queue depth alone is insufficient: the worker can still be in its
    /// final durable-ledger refill/exit path.
    ///
    /// `drainQueued` closes the opposite hole: a job that was admitted but has
    /// not started yet leaves `working` false and `activeKey` nil, so "idle"
    /// read true while durable work was still owed. Callers that are about to
    /// become the last writer of a row the drain can also write (a test seed)
    /// must pass true; callers that only need the worker to be off the database
    /// keep the cheaper check.
    static func waitForDrainIdleForTesting(
        timeout: TimeInterval = 15, drainQueued: Bool = false
    ) async -> Bool {
        func isIdle() -> Bool {
            state.sync {
                !working && activeKey == nil
                    && (!drainQueued || (pending.isEmpty && queued.isEmpty))
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isIdle() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return isIdle()
    }

    /// The settle-time WARM write is not a scheduler job: it runs inside the
    /// request handler after the response bytes reach the client, so an empty
    /// drain queue says nothing about it. A test seed is about to become the
    /// last writer of a row and of render memory, so it must wait this out too.
    private static var warmWritesInFlight = 0

    static func warmDigestBegan() { state.sync { warmWritesInFlight += 1 } }
    static func warmDigestEnded() { state.sync { warmWritesInFlight -= 1 } }
    private static func warmIdle() -> Bool { state.sync { warmWritesInFlight == 0 } }

    static func waitForWarmDigestIdleForTesting(timeout: TimeInterval = 15) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if warmIdle() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return warmIdle()
    }

    /// Clears the in-memory queue; tests only, and a no-op while the worker is running.
    /// Queued work is not persisted; `replayPendingDigestsAtLaunch` rebuilds it.
    @discardableResult
    static func resetQueueForTesting() -> Bool {
        let ok = state.sync {
            guard !working, activeKey == nil else { return false }
            pending = []; queued = []; pendingBytes = 0
            attempts = [:]; deferredKeys = []; transientFailure = nil
            return true
        }
        guard ok else { return false }
        // The answer is digest-queue ownership, which is what this hook has always
        // meant. Topic semantics has its own worker; a caller that must not race it
        // waits for it (`waitForTopicsIdleForTesting`) instead of reading a
        // second queue's state out of this one's answer.
        if !resetTopicQueueForTesting() {
            RuntimeTraceLogger.shared.trace(
                "[topics] reset: a topic pass is still in flight, queue kept")
        }
        return true
    }

    /// A due backoff needs a wake-up: launch and the next digest write alone leave an
    /// expired debt idle until morning. The monitor ticks every `interval`;
    /// `retryPendingSpaceAssignments` still decides timing from `next_attempt_at`.
    ///
    /// VeriCarry runtime assistance only: IS does not run itself; settlement is ES's.
    /// IS receives and stores via `put`; `ESISDatabase` is the called, read/written
    /// storage implementation. VeriCarry accounts attribution and re-adjudication timing.
    private final class RoomAssignmentRetryTimer: @unchecked Sendable {
        private let lock = NSLock()
        private var source: DispatchSourceTimer?
        /// Every 'keep watching' request advances this generation, including while the
        /// timer runs. Teardown checks it before stopping: any later wake forbids stopping.
        private var wakeGeneration: UInt64 = 0

        func start(interval: TimeInterval, handler: @escaping @Sendable () -> Void) {
            lock.lock()
            wakeGeneration &+= 1
            guard source == nil else {
                lock.unlock()
                return
            }
            let queue = DispatchQueue(
                label: "vericarry.room-assignment-retry", qos: .utility)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(
                deadline: .now() + interval,
                repeating: interval,
                leeway: .milliseconds(100))
            timer.setEventHandler(handler: handler)
            source = timer
            lock.unlock()
            timer.resume()
        }

        func generationSnapshot() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return wakeGeneration
        }

        /// Idle heartbeat stops the timer only if no wake request arrives after it starts.
        /// This prevents enqueue/start-timer from interleaving with stop-timer: new debt is
        /// persisted and wakes; a stale empty-queue snapshot stops the timer and defers it.
        func stop(ifGeneration expected: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            guard wakeGeneration == expected else { return }
            source?.cancel()
            source = nil
            wakeGeneration &+= 1
        }

        func stop() {
            lock.lock()
            defer { lock.unlock() }
            wakeGeneration &+= 1
            source?.cancel()
            source = nil
        }

        var isRunning: Bool {
            lock.lock()
            defer { lock.unlock() }
            return source != nil
        }
    }

    private static let roomAssignmentRetryTimer = RoomAssignmentRetryTimer()

    /// Monitoring interval: 30 s in production; tests use 0.2 s and restore it.
    /// `tuning.digestRetryMonitorSeconds` (default 30). Tests override the value.
    static var retryMonitorInterval: TimeInterval = RuntimeConfig.tuning.digestRetryMonitorSeconds

    /// Race injection point (test writes only): after the heartbeat's empty-queue
    /// snapshot and before it stops the timer; inject 'write debt + wake' to force it.
    static var retryMonitorIdleStopHookForTesting: (@Sendable () -> Void)?

    /// Starts monitoring; idempotent: no second timer, but records a new wake request.
    static func startRoomAssignRetryMonitor() {
        roomAssignmentRetryTimer.start(interval: retryMonitorInterval) {
            runRoomAssignmentRetry()
        }
    }

    /// Stops monitoring. Product code does not call it (process lifetime); tests must
    /// stop it after use, or it keeps hitting the real database at the default cadence.
    static func stopRoomAssignMonitor() {
        roomAssignmentRetryTimer.stop()
    }

    /// Whether the monitor is running (for diagnostics and tests).
    static var isRoomAssignmentRetryMonitorRunning: Bool {
        roomAssignmentRetryTimer.isRunning
    }

    /// Queue cap: memory holds limited batches; full never drops IS debt. After drain
    /// empties one, the persisted gap supplies the next; startup over-cap rounds run.
    private static let maxPending = 64
    private static let maxPendingBytes = 1 << 20
    /// badFormat bounded retry cap: a degraded local model (coder model, Chinese
    /// summaries) can pass the body on retry in another format, so a mismatch is not
    /// always dequeued; retry to this cap, then leave a gap. Transient failures (engine
    /// down, connection refused) are unbounded; a format error is bounded against spin.
    private static let maxFormatAttempts = 3

    /// Records what this round must fill, then returns; no model wait on this path.
    static func schedule(
        sessionID: String, turnIndex: Int, question: String, answer: String
    ) {
        let job = Job(sessionID: sessionID, turnIndex: turnIndex,
                      question: question, answer: answer)
        let start: Bool = state.sync {
            // A fresh committed write re-arms a deferred turn.
            deferredKeys.remove(job.key)
            if queued.contains(job.key) {
                // The drain owns its local in-flight value. The queue entry is
                // separately replaceable: after the source guard rejects the old
                // value, the same key can immediately continue with this snapshot.
                if let index = pending.firstIndex(where: { $0.key == job.key }) {
                    let nextBytes = pendingBytes + job.bytes - pending[index].bytes
                    guard job.bytes <= maxPendingBytes, nextBytes <= maxPendingBytes else {
                        runtimeLog("[digest] 更新后的正文超出内存队列预算，保留既有待办：\(job.key)",
                                   level: .warning)
                        return false
                    }
                    pendingBytes = nextBytes
                    pending[index] = job
                }
                guard !working else { return false }
                working = true
                return true
            }
            guard pending.count < maxPending,
                  pendingBytes + job.bytes <= maxPendingBytes else {
                runtimeLog("[digest] 队列已满（\(pending.count) 轮 / \(pendingBytes) B），"
                           + "\(job.key) 留在 IS 缺口账，排空后自动补入", level: .warning)
                // If a previous transient failure left a full queue dormant, the
                // rejected new turn still wakes that existing durable backlog.
                guard !working, !pending.isEmpty else { return false }
                working = true
                return true
            }
            queued.insert(job.key)
            pending.append(job)
            pendingBytes += job.bytes
            guard !working else { return false }
            working = true
            return true
        }
        guard start else { return }
        Task.detached(priority: .utility) { await drain() }
    }

    /// Drain a bounded in-memory batch, then refill it from the durable IS gap ledger.
    /// Queue saturation is backpressure, not loss: undigested turns remain discoverable.
    private static func drain() async {
        while true {
            var job: Job? = state.sync {
                guard let head = pending.first else { return nil }
                activeKey = head.key
                return head
            }
            if job == nil {
                _ = refillPendingFromLedger()
                let shouldStop = state.sync {
                    guard pending.isEmpty else { return false }
                    working = false
                    return true
                }
                if shouldStop { return }
                job = state.sync {
                    guard let head = pending.first else { return nil }
                    activeKey = head.key
                    return head
                }
            }
            guard let job else { continue }

            // The process must be reconstructable: the DB proves the result, logs prove
            // how this run reached it. The attempt number comes from the failure count; a
            // transient-failed round stays queued, so its next scheduling is attempt n+1.
            let (tries, depth): (Int, Int) = state.sync {
                ((attempts[job.key] ?? 0) + 1, pending.count)
            }
            runtimeLog("[digest] 尝试开始 \(job.key)，第 \(tries) 次，队里 \(depth) 轮")

            do {
                // The summary is mechanical. It differs from LLM synthesis only in elegance,
                // not correctness. The mechanical tier makes zero model calls, runs in ms, and
                // uses no backend, so it does not contend with inference for the GPU; there is
                // no later-upgrade candidate because an upgrade would break the folded prefix.
                let t0 = Date()
                let base = TurnDigestText.mechanical(
                    question: job.question, answer: job.answer)
                let digest = try TurnDigestText.digestWithSourceCarrier(
                    base.digest, turnIndex: job.turnIndex, question: job.question)
                try write(job, (digest: digest, keywords: base.keywords),
                          lane: "mechanical")

                // Topic semantics runs on its own queue, not inside this job: the
                // digest contract is "mechanical, zero model calls", and an await
                // here made the whole digest job pay one. The handoff is a durable
                // ledger row, so a lost handoff is a later pass, not a lost turn.
                requestTopicSemantics(sessionID: job.sessionID)

                finish(job)
                runtimeLog("[digest] 完成 \(job.key)（mechanical，"
                    + "elapsed_ms=\(Int(Date().timeIntervalSince(t0) * 1000))），摘要已落库")
                continue
            } catch Digestion.staleSource {
                // The active generation was based on a message version that no
                // longer exists. Prefer the latest durable turn snapshot, then
                // release the old active job; finish() preserves the replacement.
                enqueueLatestUndigestedTurn(
                    sessionID: job.sessionID, turnIndex: job.turnIndex)
                finish(job)
                runtimeLog(
                    "[digest] \(job.key) 源正文已变化，拒绝旧摘要并重新排队当前版本")
                continue
            } catch {
                let hasReplacement = state.sync {
                    pending.first(where: { $0.key == job.key }).map { $0 != job } ?? false
                }
                if hasReplacement {
                    // A newer source snapshot superseded this job while it was
                    // in flight. Do not defer or rotate the replacement because
                    // the old snapshot failed.
                    finish(job)
                    continue
                }
                let reason = DigestRepairReceipt.FailureReason.describe(error)
                let priorTries = state.sync { attempts[job.key] ?? 0 }
                guard isRetryable(error, attempts: priorTries) else {
                    // Unrecoverable (format mismatch past the bounded retry cap): dequeue,
                    // leave a gap, and report the reason separately from 'model not up'.
                    runtimeLog("[digest] 永久失败 \(job.key)（\(reason)），出队留缺口：\(error)",
                               level: .warning)
                    finish(job, permanentlyDefer: true)
                    continue
                }
                // Transient failure (engine not up, connection refused, non-200, lock
                // contention): **not dequeued**; moves to tail, ends here, no retry cap.
                // waits for the next trigger (`schedule`/startup rebuild); no spin.
                let (tries, depth): (Int, Int) = state.sync {
                    let n = (attempts[job.key] ?? 0) + 1
                    attempts[job.key] = n
                    transientFailure = (job.key, reason, n)
                    if let index = pending.firstIndex(of: job) {
                        pending.append(pending.remove(at: index))
                    }
                    activeKey = nil
                    working = false
                    return (n, pending.count)
                }
                runtimeLog("[digest] 暂时失败 \(job.key)（\(reason)），第 \(tries) 次，"
                           + "不出队，队里共 \(depth) 轮等下一次调度：\(error)",
                           level: .warning)
                return
            }
        }
    }

    private static func finish(_ job: Job, permanentlyDefer: Bool = false) {
        state.sync {
            if let index = pending.firstIndex(where: { $0.key == job.key }) {
                if pending[index] == job {
                    pending.remove(at: index)
                    queued.remove(job.key)
                    pendingBytes = max(0, pendingBytes - job.bytes)
                    if permanentlyDefer { deferredKeys.insert(job.key) }
                }
                // Otherwise this key now belongs to a newer queued snapshot.
                // Keep its queue membership and byte accounting intact.
            } else {
                queued.remove(job.key)
            }
            if activeKey == job.key { activeKey = nil }
            attempts.removeValue(forKey: job.key)
        }
    }

    /// Reload the current durable source after an in-flight digest was invalidated.
    /// A correction deletes the old digest and updates the message object/hash in
    /// one transaction, so undigestedTurns() is the authoritative replacement.
    private static func enqueueLatestUndigestedTurn(
        sessionID: String, turnIndex: Int
    ) {
        let latest: ESISDatabase.UndigestedTurn?
        do {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            defer { db.close() }
            latest = try db.undigestedTurns().first {
                $0.sessionID == sessionID && $0.turnIndex == turnIndex
            }
        } catch {
            runtimeLog(
                "[digest] \(sessionID)#\(turnIndex) 读取更正后的轮次失败：\(error)",
                level: .error)
            return
        }
        guard let latest else { return }
        schedule(
            sessionID: latest.sessionID, turnIndex: latest.turnIndex,
            question: latest.question, answer: latest.answer)
    }

    /// Read the next bounded batch after the current one is settled. Successful rows
    /// have disappeared from undigestedTurns(); permanent failures are skipped until
    /// the next process launch, but their durable gap records are not deleted.
    @discardableResult
    private static func refillPendingFromLedger() -> Bool {
        let gaps: [ESISDatabase.UndigestedTurn]
        do {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            defer { db.close() }
            gaps = try db.undigestedTurns()
        } catch {
            runtimeLog("[digest] 从 IS 缺口账补入队列失败：\(error)", level: .error)
            return false
        }

        return state.sync {
            for turn in gaps {
                let key = turn.key
                guard !queued.contains(key), !deferredKeys.contains(key) else { continue }
                let job = Job(
                    sessionID: turn.sessionID, turnIndex: turn.turnIndex,
                    question: turn.question, answer: turn.answer)
                guard job.bytes <= maxPendingBytes else {
                    deferredKeys.insert(key)
                    runtimeLog("[digest] 单轮正文超过内存队列预算，留在 IS 缺口账：\(key)",
                               level: .warning)
                    continue
                }
                if pending.count >= maxPending { break }
                guard pendingBytes + job.bytes <= maxPendingBytes else { continue }
                queued.insert(key)
                pending.append(job)
                pendingBytes += job.bytes
            }
            return !pending.isEmpty
        }
    }

    /// External state (engine down, connection refused, non-200, lock contention)
    /// changes soon, so retry is unbounded. Bad model output format does not improve
    /// under deterministic retry, but a local randomized degraded model can pass when
    /// fed the same body again; badFormat retries only while attempts <
    /// maxFormatAttempts, then permanently dequeues and leaves a gap. repairLoop
    /// passes no count, defaulting to .max: bad format still records a gap delay;
    /// fillMissing rereads the gap from the store, so it retries across restarts.
    private static func isRetryable(_ error: Error, attempts: Int = .max) -> Bool {
        if error is TurnDigestText.SourceRecordError { return false }
        if let digestion = error as? Digestion, digestion == .badFormat {
            return attempts < maxFormatAttempts
        }
        return true
    }

    /// Ownership decision step. Test injection point: a test swaps in forced failure
    /// to verify failure -> pending in store -> replay fills it. Product path is always
    /// `db.assignTurnSpace`, as with `model` / `completeSession`; only tests write it.
    static var assignRoom: @Sendable (ESISDatabase, String, Int) throws -> Void = { db, session, turn in
        _ = try db.assignTurnSpace(sessionID: session, turnIndex: turn)
    }

    static var processTopicSemantics: @Sendable (String) async throws -> Bool = { sessionID in
        try await TopicSemanticCoordinator.processNext(sessionID: sessionID)
    }

    // MARK: - Topic semantics queue (facade)
    //
    // The queue itself lives in TurnDigestTopicQueue; these entry points keep the
    // existing call sites and test injection points on TurnDigestScheduler.

    /// Test-only: counts handoffs so a test can assert the digest job did not await.
    static var topicHandoffsForTesting: Int {
        get { TurnDigestTopicQueue.handoffsForTesting }
        set { TurnDigestTopicQueue.handoffsForTesting = newValue }
    }

    /// Hand one session to the topic queue. Never blocks, never throws: the durable
    /// ledger (`turnsNeedingTopicSemantics`) is the source of truth, so a dropped
    /// handoff costs a later pass, not a lost turn.
    static func requestTopicSemantics(sessionID: String) {
        TurnDigestTopicQueue.request(sessionID: sessionID)
    }

    /// Tests swap VERICARRY_HOME and must not race a live topic worker.
    static func waitForTopicsIdleForTesting(timeout: TimeInterval = 15) async -> Bool {
        await TurnDigestTopicQueue.waitForIdleForTesting(timeout: timeout)
    }

    static func resetTopicQueueForTesting() -> Bool {
        TurnDigestTopicQueue.resetForTesting()
    }

    /// Persist one round's summary, then decide ownership; tests share this code.
    ///
    /// Write the summary and "ownership still owed" in the same transaction: under
    /// lock contention a durable record must exist first. Record the debt, then
    /// decide; a failed decision leaves only reason and backoff to update, and that
    /// update failing does not prevent the round from being replayed.
    @discardableResult
    static func recordDigestAndAssign(
        sessionID: String, turnIndex: Int, digest: String, keywords: [String],
        lane: String = "mechanical", sourceRoute: String? = nil,
        expectedQuestionSHA256: String? = nil,
        expectedAnswerSHA256: String? = nil,
        insertIfAbsent: Bool = false,
        /// The settled turn these bytes came from, when the caller holds them. The
        /// accounting row is derived from it in the same connection as the digest,
        /// so it cannot describe a different turn than the one just written.
        memory: (question: String, answer: String)? = nil,
        sourceModel: String? = nil
    ) throws -> ESISDatabase.TurnDigestRecord {
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
        defer { db.close() }
        // Ownership is diagnostic; if unreadable leave NULL, not `local:local`,
        // which would fake a local-model answer; never drop a summary over attribution.
        let route = sourceRoute
            ?? (try? db.turnDigestSourceRoute(sessionID: sessionID, turnIndex: turnIndex))
        let record = try db.recordTurnDigest(
            sessionID: sessionID, turnIndex: turnIndex,
            digest: digest, keywords: keywords.joined(separator: " "),
            // Two different facts, two columns: `model` is who wrote this summary
            // (always the mechanical lane on this host), `sourceRoute` is the model
            // that answered the turn. Copying the route into `model` made the
            // producer column claim a model id it never used (6520857, reverted).
            model: model, lane: lane, sourceRoute: route,
            requestSpaceAssignment: true,
            expectedQuestionSHA256: expectedQuestionSHA256,
            expectedAnswerSHA256: expectedAnswerSHA256,
            insertIfAbsent: insertIfAbsent)
        // Render-side memory: the settled digest is fed to inference from process
        // memory, not re-read from IS every turn. Memory stays a subset of the
        // durable row just written; a cold process fails open to the IS read.
        ISContextLedger.shared.rememberDigest(
            scope: sessionID, turnIndex: turnIndex, digest: record.digest)
        if let memory {
            TurnMemoryAccount.record(
                sessionID: sessionID, turnIndex: turnIndex,
                question: memory.question, answer: memory.answer,
                digest: record.digest, lane: lane,
                model: sourceModel ?? route, using: db)
        }
        // Zero-call fold fill (forward): a reuse turn that settled BEFORE this
        // digest landed inherits it now, instead of waiting for the async drain
        // (build20 no_coverage: turn 2 settled ~13s before turn 1's warm write).
        // Fail-open: a fill error never invalidates the primary digest just written.
        let filled = (try? db.fillFoldedReuseDigests(sessionID: sessionID)) ?? []
        for copy in filled {
            ISContextLedger.shared.rememberDigest(
                scope: sessionID, turnIndex: copy.turn, digest: copy.digest)
        }
        if !filled.isEmpty {
            RuntimeTraceLogger.shared.trace(
                "[DIGEST_COPY] session=\(RuntimeTraceLogger.short(sessionID)) "
                    + "from=\(turnIndex) turns=\(filled.map { String($0.turn) }.joined(separator: ",")) "
                    + "model_calls=0")
        }
        do {
            try assignRoom(db, sessionID, turnIndex)
            // Decided: clear debt; failed clear just retries on replay (idempotent).
            try? db.clearSpaceAssignmentPending(
                sessionID: sessionID, turnIndex: turnIndex)
        } catch {
            do {
                try db.recordSpaceAssignmentFailure(
                    sessionID: sessionID, turnIndex: turnIndex, error: error)
                runtimeLog("[spaces] \(sessionID)#\(turnIndex) 进房间失败，已在重试队列：\(error)", level: .error)
            } catch {
                // Pending sits in the summary transaction; only failure reason is lost.
                runtimeLog("[spaces] \(sessionID)#\(turnIndex) 进房间失败，"
                      + "失败原因也没写进库：\(error)", level: .error)
            }
        }
        return record
    }

    private static func write(
        _ job: Job, _ parsed: (digest: String, keywords: [String]), lane: String
    ) throws {
        // Exactly one copy, first writer wins: the summary is mechanical and
        // millisecond-scale; a later drain would only rewrite the same text. Let the
        // store's `insertIfAbsent` decide, avoiding the check-then-write window.
        do {
            try recordDigestAndAssign(
                sessionID: job.sessionID, turnIndex: job.turnIndex,
                digest: parsed.digest, keywords: parsed.keywords,
                lane: lane,
                expectedQuestionSHA256: job.questionSHA256,
                expectedAnswerSHA256: job.answerSHA256,
                insertIfAbsent: true,
                memory: (job.question, job.answer))
        } catch let error as ESISDatabase.DatabaseError {
            if case .staleTurnDigestSource = error {
                throw Digestion.staleSource
            }
            throw error
        }
        // Replay the queue after every round regardless of ownership: usually empty
        // (one SELECT); with a backlog this is the recovery path without a human.
        let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
        defer { db.close() }
        replayPendingAssignments(db, label: "摘要写入后")
    }

    /// Replay pending once and log the result. Report abandoned too: `abandoned` rows
    /// never move on their own, so logging only when `retried > 0` hides them.
    private static func replayPendingAssignments(
        _ db: ESISDatabase, label: String, startMonitor: Bool = true
    ) {
        // Ordinary entry ensures the monitor exists; the monitor's own heartbeat must
        // not increment its generation, or it can never stop when truly idle.
        if startMonitor { startRoomAssignRetryMonitor() }
        do {
            let report = try db.retryPendingSpaceAssignments()
            if !report.isEmpty {
                runtimeLog("[spaces] \(label)重放待重试归属：试 \(report.retried)，"
                      + "成 \(report.succeeded)，源已失效丢弃 \(report.staleDiscarded)，"
                      + "仍失败 \(report.stillPending)，没到时间 \(report.deferred)，"
                      + "已放弃 \(report.abandoned)")
            }
            if report.abandoned > 0 {
                runtimeLog("[spaces] ⚠️ \(report.abandoned) 轮归属已达重试上限，不再自动重试；"
                      + "设置页「重放」可重新武装", level: .warning)
            }
        } catch {
            runtimeLog("[spaces] \(label)重放待重试归属失败：\(error)", level: .error)
        }
    }

    /// One heartbeat: replay while non-abandoned debt remains; after replay stop the
    /// timer if no retryable debt remains—an empty queue (or only abandoned rows)
    /// needs no 30-second spin; startup, summary writes, or settings Replay restart it.
    private static func stopRetryMonitorIfStillIdle(generation: UInt64) {
        retryMonitorIdleStopHookForTesting?()
        roomAssignmentRetryTimer.stop(ifGeneration: generation)
    }

    private static func runRoomAssignmentRetry() {
        let generation = roomAssignmentRetryTimer.generationSnapshot()
        do {
            let db = try ESISDatabase(
                url: ManagedPaths.databaseURL, createIfNeeded: true)
            defer { db.close() }
            let status = try db.spaceAssignmentRetryStatus()
            guard status.pending > status.abandoned else {
                stopRetryMonitorIfStillIdle(generation: generation)
                return
            }
            replayPendingAssignments(db, label: "定时", startMonitor: false)
            let after = try db.spaceAssignmentRetryStatus()
            if after.pending <= after.abandoned {
                stopRetryMonitorIfStillIdle(generation: generation)
            }
        } catch {
            runtimeLog("[spaces] 定时重试检查失败：\(error)", level: .error)
        }
    }

    /// Wait for a clean window: nobody running, nobody waiting, and 1.5 seconds of
    /// quiet. No upper bound—queueing is normal, and the wait lasts until it ends; the
    /// wait exits with the Task. Return false only on cancellation or a user stop.
    private static func waitForIdle(_ stop: DigestStop?) async -> Bool {
        var quietSince: Date?
        let quietPeriod = max(0, idleQuietPeriodForTesting ?? 1.5)
        while !Task.isCancelled {
            if stop?.isCancelled == true { return false }
            let live = admissionLiveness()
            let localInferenceBusy = RuntimeStateReporter.shared.isLocalInferenceBusy
            if live.active == 0 && live.waiting == 0 && !localInferenceBusy {
                if quietPeriod == 0 { return true }
                if let since = quietSince {
                    if Date().timeIntervalSince(since) >= quietPeriod { return true }
                } else {
                    quietSince = Date()
                }
            } else {
                quietSince = nil
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        return false
    }

    /// Send one backfill request; when someone queues while it runs, yield.
    ///
    /// Yield by cancelling the HTTP request: the server stops the round on client drop.
    /// Half output is useless—the summary covers the whole round or stays in the gap.
    ///
    /// Test is `active > 1 || waiting > 0`: this request owns one slot, so
    /// extra active slots are others; `waiting` alone misses direct admits at slots > 1.
    private static func completeYielding(_ prompt: String,
                                         model: String?,
                                         stop: DigestStop?) async throws -> String {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask { try await complete(prompt, model: model) }
            group.addTask {
                while true {
                    try await Task.sleep(nanoseconds: 300_000_000)
                    // Stop before yield: a cancelled request is not requeued.
                    if stop?.isCancelled == true { return nil }
                    let live = admissionLiveness()
                    // This slot is ours; `active > 1` or a queue means others need it.
                    if live.active > 1 || live.waiting > 0 { return nil }
                }
            }
            for try await first in group {
                group.cancelAll()
                guard let raw = first else {
                    throw stop?.isCancelled == true ? Digestion.stopped : Digestion.yielded
                }
                return raw
            }
            throw Digestion.badFormat
        }
    }

    /// Single entry point for all three generation paths: wait for idle → generate →
    /// yield and retry when another request needs the engine. Yield is not failure:
    /// the round stays put for the next idle window; only stop terminates.
    /// `onYield` records each yield for the receipt count; yields are not failures.
    /// All generation entry points share one FIFO async admission point. In the old
    /// design drain and fillMissing could both observe idle, submit at once, see
    /// active > 1, and cancel themselves in sync. The gate removes background
    /// self-contention before either client starts polling admission liveness.
    private static func generate<T: Sendable>(
        _ prompt: String,
        model: String?,
        stop: DigestStop?,
        undigestedTurn: (sessionID: String, turnIndex: Int)? = nil,
        onYield: @escaping @Sendable () -> Void = {},
        consume: @escaping @Sendable (String?) throws -> T
    ) async throws -> T {
        try await generationGate.withPermit {
            if Task.isCancelled || stop?.isCancelled == true { throw Digestion.stopped }
            if let turn = undigestedTurn {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                if try db.turnDigest(sessionID: turn.sessionID, turnIndex: turn.turnIndex) != nil {
                    return try consume(nil)
                }
            }
            let raw = try await generateWhileAdmitted(
                prompt, model: model, stop: stop, onYield: onYield)
            // Re-check after the idle wait: the warm path (Q2) writes while the
            // chat handler still holds the permit, so a job that passed the
            // pre-wait check may find its digest already written by the time
            // the engine is free. Skip the duplicate generation; the consume
            // closure treats nil as "already settled".
            if let turn = undigestedTurn {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                if try db.turnDigest(sessionID: turn.sessionID, turnIndex: turn.turnIndex) != nil {
                    return try consume(nil)
                }
            }
            // Keep the admission permit until parsing and the durable IS write finish.
            // Otherwise the next waiter could observe the row before its commit and
            // issue a duplicate generation for the same turn.
            return try consume(raw)
        }
    }

    static func generateTopicSemantic(_ prompt: String, model: String?) async throws -> String {
        try await generate(prompt, model: model, stop: nil) { raw in
            guard let raw else { throw Digestion.badFormat }
            return raw
        }
    }

    /// The model that answered a turn — the route that turn's side call must name.
    /// Nil only when the ledger has no answering model recorded for it; a failed
    /// read throws, so a transient database error is never read as "no route".
    static func sourceRoute(sessionID: String, turnIndex: Int) throws -> String? {
        let db = try ESISDatabase(
            url: ManagedPaths.databaseURL, createIfNeeded: true)
        defer { db.close() }
        return try db.turnDigestSourceRoute(
            sessionID: sessionID, turnIndex: turnIndex)
    }

    /// Same lookup from the `"<session>#<turn>"` reference the wire prompts carry.
    /// Session ids never contain `#`, so the last one is the separator.
    static func sourceRoute(turnRef: String) throws -> String? {
        guard let cut = turnRef.lastIndex(of: "#"),
              let turnIndex = Int(turnRef[turnRef.index(after: cut)...])
        else { return nil }
        return try sourceRoute(sessionID: String(turnRef[..<cut]), turnIndex: turnIndex)
    }

    /// Model id → the wire that serves it, read from `/v1/models`, which publishes
    /// one entry per route. Cached for the process: the table changes only when the
    /// operator changes declarations, and a stale entry then costs one refused call.
    private static let wireState = DispatchQueue(label: "vericarry.digest.wires")
    private static var wireByModel: [String: String] = [:]
    private static var wiresLoaded = false

    /// What `/v1/models` says about a model id. `unlisted` is a verdict (this
    /// host serves no such route, so no call can ever succeed); `unavailable`
    /// is only a failed read and must stay retryable.
    enum RouteAvailability: Sendable {
        case served(String)
        case unlisted
        case unavailable
    }

    static func wire(for model: String?) async -> String? {
        switch await routeAvailability(for: model) {
        case .served(let wire): return wire
        case .unlisted, .unavailable: return nil
        }
    }

    static func routeAvailability(for model: String?) async -> RouteAvailability {
        guard let model, !model.isEmpty else { return .unlisted }
        var known: String?
        wireState.sync { known = wiresLoaded ? wireByModel[model] : nil }
        if let known { return .served(known) }
        // A miss is not a verdict from the cached table: a local engine started
        // after the table was built appears in `/v1/models` with no event
        // reaching this cache. Re-read before calling the route unserved.
        var request = URLRequest(url: resolveEndpoint(
            environment: ProcessInfo.processInfo.environment,
            configuredPort: AppConfig.apiPort, path: "/v1/models"))
        request.setValue("internal", forHTTPHeaderField: "X-VeriCarry-Request-Scope")
        request.timeoutInterval = 20
        guard let (data, response) = try? await completeSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["data"] as? [[String: Any]]
        else { return .unavailable }
        var table: [String: String] = [:]
        for entry in entries {
            guard let id = entry["id"] as? String else { continue }
            table[id] = (entry["vericarry"] as? [String: Any])?["wire"] as? String ?? "chat"
        }
        wireState.sync {
            wireByModel = table
            wiresLoaded = true
        }
        return table[model].map { .served($0) } ?? .unlisted
    }

    private static func generateWhileAdmitted(
        _ prompt: String,
        model: String?,
        stop: DigestStop?,
        onYield: @escaping @Sendable () -> Void
    ) async throws -> String {
        while true {
            if Task.isCancelled || stop?.isCancelled == true { throw Digestion.stopped }
            guard await waitForIdle(stop) else { throw Digestion.stopped }
            if stop?.isCancelled == true { throw Digestion.stopped }
            do {
                return try await completeYielding(prompt, model: model, stop: stop)
            } catch Digestion.yielded {
                onYield()
                // Avoid synchronizing retries with a periodic external request stream.
                let retryDelay = Double.random(in: 1.2...2.1)
                try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
            }
        }
    }

    /// Backfill every round that has a round number but no summary. One at a time,
    /// serially: the local model is serial, and concurrency only crowds prefills.
    ///
    /// Report after each round so the caller can update progress; unfilled rounds stay
    /// in the gap, and each round's failure reason enters the receipt: format, HTTP,
    /// and write have distinct names; yields and stops are counted separately and
    /// are not failures. Generation, parsing, writing, outcome enums stay in the
    /// closure; counts, `deferredKeys`, requeue, stop, progress, receipt live here.
    private enum RepairStep {
        /// This round is filled (`written` / `alreadySettled`).
        case done
        /// Failure; record it only.
        case failed(reason: String)
        /// Failure with no retry: dequeue and leave a gap (`deferredKeys`).
        case failedFinal(reason: String)
        /// Failure and requeue the current version (`staleSource`: body corrected).
        case failedRequeue(
            reason: String, requeue: (sessionID: String, turnIndex: Int))
    }

    /// Shared skeleton for both repair loops: per item, check stop, run `generate`
    /// inside one shared admission interval (parsing and writing are in the caller
    /// closure), record the accounting outcome, propagate stop, handle ordinary
    /// failure (optionally `deferredKeys`), report progress, and assemble the same
    /// receipt. Differences live only in `step`: pending, prompt, outcome enum.
    private static func repairLoop<Item>(
        _ items: [Item],
        key: (Item) -> String,
        stop: DigestStop?,
        deferOnNonRetryable: Bool,
        logLabel: @Sendable (Item) -> String,
        progress: @escaping @Sendable (Int, Int) -> Void,
        step: (Item, YieldCounter) async throws -> RepairStep
    ) async -> DigestRepairReceipt {
        var done = 0, failed = 0
        var failures: [DigestRepairReceipt.Failure] = []
        var stoppedAt: String?
        let yieldBox = YieldCounter()
        for (index, item) in items.enumerated() {
            if stop?.isCancelled == true {
                stoppedAt = key(item)
                break
            }
            do {
                switch try await step(item, yieldBox) {
                case .done:
                    done += 1
                case .failed(let reason):
                    failed += 1
                    failures.append(DigestRepairReceipt.Failure(
                        key: key(item), reason: reason))
                case .failedFinal(let reason):
                    failed += 1
                    failures.append(DigestRepairReceipt.Failure(
                        key: key(item), reason: reason))
                    _ = state.sync { deferredKeys.insert(key(item)) }
                case .failedRequeue(let reason, let requeue):
                    failed += 1
                    enqueueLatestUndigestedTurn(
                        sessionID: requeue.sessionID, turnIndex: requeue.turnIndex)
                    failures.append(DigestRepairReceipt.Failure(
                        key: key(item), reason: reason))
                }
            } catch Digestion.stopped {
                stoppedAt = key(item)
                break
            } catch {
                failed += 1
                failures.append(DigestRepairReceipt.Failure(
                    key: key(item),
                    reason: DigestRepairReceipt.FailureReason.describe(error)))
                if deferOnNonRetryable, !isRetryable(error) {
                    _ = state.sync { deferredKeys.insert(key(item)) }
                }
                runtimeLog(
                    "[digest] \(logLabel(item))失败：\(error)", level: .error)
            }
            progress(index + 1, items.count)
        }
        return DigestRepairReceipt(
            done: done, failed: failed, failures: failures,
            yielded: yieldBox.value, stoppedAt: stoppedAt)
    }

    static func fillMissing(
        limit: Int? = nil,
        stop: DigestStop? = nil,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> DigestRepairReceipt {
        var pending: [ESISDatabase.UndigestedTurn]
        do {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            defer { db.close() }
            pending = try db.undigestedTurns()
        } catch {
            runtimeLog("[digest] 读缺口失败：\(error)", level: .error)
            return .empty
        }
        if let limit, limit < pending.count { pending = Array(pending.prefix(limit)) }
        return await repairLoop(
            pending, key: { $0.key }, stop: stop, deferOnNonRetryable: true,
            logLabel: { "\($0.sessionID)#\($0.turnIndex) " }, progress: progress
        ) { turn, _ in
            // Summary is mechanical: gap filling does not call the model.
            do {
                let db = try ESISDatabase(
                    url: ManagedPaths.databaseURL, createIfNeeded: true)
                defer { db.close() }
                if try db.turnDigest(
                    sessionID: turn.sessionID, turnIndex: turn.turnIndex) != nil {
                    return .done
                }
                let base = TurnDigestText.mechanical(
                    question: turn.question, answer: turn.answer)
                let digest = try TurnDigestText.digestWithSourceCarrier(
                    base.digest, turnIndex: turn.turnIndex, question: turn.question)
                try db.recordTurnDigest(
                    sessionID: turn.sessionID, turnIndex: turn.turnIndex,
                    questionMessageID: turn.questionMessageID,
                    answerMessageID: turn.answerMessageID,
                    digest: digest,
                    keywords: base.keywords.joined(separator: " "),
                    lane: "mechanical",
                    expectedQuestionSHA256: TurnDigestText.sourceSHA256(turn.question),
                    expectedAnswerSHA256: TurnDigestText.sourceSHA256(turn.answer),
                    insertIfAbsent: true)
                TurnMemoryAccount.record(
                    sessionID: turn.sessionID, turnIndex: turn.turnIndex,
                    question: turn.question, answer: turn.answer, digest: digest,
                    lane: "mechanical", model: nil, using: db)
                return .done
            } catch let error as ESISDatabase.DatabaseError {
                if case .staleTurnDigestSource = error {
                    return .failedRequeue(
                        reason: "源正文已更正；旧摘要未提交，当前版本已重新排队",
                        requeue: (sessionID: turn.sessionID, turnIndex: turn.turnIndex))
                }
                return .failed(reason: "写库：\(error)")
            } catch {
                return .failed(reason: "写库：\(error)")
            }
        }
    }

    /// Repair terms only; leave the summary unchanged.
    ///
    /// Keep existing terms: they are the entry points retrieved for this round, and
    /// deleting them closes those entry points. New terms are not filtered by whether
    /// they appear in the source: a phrase absent from the source but about the matter
    /// is exactly an extra entry point the term list provides beyond the summary.
    static func repairKeywords(
        limit: Int? = nil,
        stop: DigestStop? = nil,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> DigestRepairReceipt {
        var pending: [ESISDatabase.DigestTurnText]
        do {
            let db = try ESISDatabase(url: ManagedPaths.databaseURL, createIfNeeded: true)
            defer { db.close() }
            pending = try db.turnsWithThinKeywords(limit: limit)
        } catch {
            runtimeLog("[digest] 读缺词轮次失败：\(error)", level: .error)
            return .empty
        }
        return await repairLoop(
            pending, key: { $0.key }, stop: stop, deferOnNonRetryable: false,
            logLabel: { "修词 \($0.sessionID)#\($0.turnIndex) " }, progress: progress
        ) { turn, yieldBox in
            // Parsing, merging, and term writes share the admission interval; no overlap.
            let outcome: KeywordRepairOutcome = try await generate(
                TurnDigestText.keywordPrompt(
                    question: turn.question, answer: turn.answer),
                model: try sourceRoute(
                    sessionID: turn.sessionID, turnIndex: turn.turnIndex),
                stop: stop,
                onYield: { yieldBox.inc() }
            ) { raw in
                guard let raw,
                      let fresh = TurnDigestText.parseKeywords(raw) else {
                    return .badFormat
                }
                let merged = TurnDigestText.mergeKeywords(turn.keywords, fresh)
                guard merged.count > turn.keywords.count else { return .noNewWords }
                do {
                    let db = try ESISDatabase(
                        url: ManagedPaths.databaseURL, createIfNeeded: true)
                    defer { db.close() }
                    try db.replaceTurnKeywords(
                        sessionID: turn.sessionID, turnIndex: turn.turnIndex,
                        keywords: merged)
                    return .written
                } catch {
                    return .writeFailed(String(describing: error))
                }
            }
            switch outcome {
            case .written:
                return .done
            case .badFormat:
                return .failed(reason: DigestRepairReceipt.FailureReason.badFormat)
            case .noNewWords:
                return .failed(reason: "模型没补出新词")
            case .writeFailed(let detail):
                runtimeLog(
                    "[digest] 修词 \(turn.sessionID)#\(turn.turnIndex) 写库失败：\(detail)",
                    level: .error)
                return .failed(reason: "写库：\(detail)")
            }
        }
    }

    /// Replays pending ownership retries at startup: retry rows persist across
    /// processes, so recovery needs no manual trigger. Ownership checks read only
    /// keywords and criterion words, never the engine, so host and model modes work.
    static func replayRoomAssignAtLaunch() {
        Task.detached(priority: .utility) {
            do {
                let db = try ESISDatabase(url: ManagedPaths.databaseURL,
                                          createIfNeeded: true)
                defer { db.close() }
                replayPendingAssignments(db, label: "启动时")
            } catch {
                runtimeLog("[spaces] 启动重放失败：\(error)", level: .error)
            }
        }
    }

    /// Re-queues at startup every turn that has a turn number but no digest.
    ///
    /// `pending` is memory-only: on process exit the unfinished queued turns are gone.
    /// But the gap is a database account (`undigestedTurns()` reads it), so restart
    /// rebuilds the todo from that account, not from a human pressing "start".
    /// until the next write triggers it; that is the intended behavior.
    static func replayPendingDigestsAtLaunch() {
        Task.detached(priority: .utility) {
            do {
                let db = try ESISDatabase(url: ManagedPaths.databaseURL,
                                          createIfNeeded: true)
                defer { db.close() }
                let gaps = try db.undigestedTurns()
                guard !gaps.isEmpty else { return }
                runtimeLog("[digest] 启动重建恢复 \(gaps.count) 轮缺口；先装入有界批次，其余由账本续取")
                for turn in gaps.prefix(maxPending) {
                    schedule(sessionID: turn.sessionID, turnIndex: turn.turnIndex,
                             question: turn.question, answer: turn.answer)
                }
            } catch {
                runtimeLog("[digest] 启动重建待办失败：\(error)", level: .error)
            }
        }
    }

    /// Reconciles turn accounting and timestamps at startup: neither step uses the
    /// model, only aligning existing rows, so neither may wait for a human "start".
    /// Digest and keywords need the model and stay in backfill until a human starts it.
    static func backfillSourceTimesAtLaunch() {
        Task.detached(priority: .utility) {
            do {
                let db = try ESISDatabase(url: ManagedPaths.databaseURL,
                                          createIfNeeded: true)
                defer { db.close() }
                try db.runMigrations()
                let export = SourceTimeExport.directory
                let ledger = try db.backfillImportedTurnLedger()
                let report = try db.backfillSourceTimes(
                    deepseekJSON: export.flatMap(SourceTimeExport.deepseekFile),
                    aistudioDirectories: export.map(SourceTimeExport.subdirectories) ?? [])
                runtimeLog(
                    "[time] 启动补时间：轮账补 \(ledger.turnsInserted) 轮，"
                        + "时间命中 \(report.updated) 轮，缺 \(report.missing) 轮")
            } catch {
                runtimeLog("[time] 启动补时间失败：\(error)", level: .error)
            }
        }
    }

    /// `model` is the route that answered the turn this prompt is about. Naming it
    /// is the only non-guessing choice: the host has no resident model of its own,
    /// so an unnamed call would land on the host pseudo id and be refused.
    private static func complete(_ prompt: String, model: String?) async throws -> String {
        let wire = await wire(for: model) ?? "chat"
        var request = URLRequest(url: endpoint(wire: wire))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The digest reads only this segment: an internal action keeps the server from
        // retrieving, injecting context, or persisting a conversation; otherwise each
        // digest pays a prefill (7,550 B + 2 s) and leaves fake Q&A in chat_messages.
        request.setValue("internal", forHTTPHeaderField: "X-VeriCarry-Request-Scope")
        request.timeoutInterval = 600
        request.httpBody = try JSONSerialization.data(
            withJSONObject: body(prompt: prompt, model: model, wire: wire))
        let (data, response) = try await completeSession.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "TurnDigest", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "模型返回非 200",
            ])
        }
        guard let content = text(of: data, wire: wire), !content.isEmpty else {
            throw NSError(domain: "TurnDigest", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "模型返回里没有正文",
            ])
        }
        return content
    }

    private static func endpoint(wire: String) -> URL {
        let path: String
        switch wire {
        case "responses": path = "/v1/responses"
        case "anthropic": path = "/v1/messages"
        default: path = "/v1/chat/completions"
        }
        return resolveEndpoint(
            environment: ProcessInfo.processInfo.environment,
            configuredPort: AppConfig.apiPort, path: path)
    }

    /// One body per wire: the side call rides the face its route declares, exactly
    /// as an agent would.
    private static func body(prompt: String, model: String?, wire: String) -> [String: Any] {
        let local = !(model.map(ModelRouteID.isCloud) ?? false)
        switch wire {
        case "responses":
            var body: [String: Any] = [
                "input": prompt,
                "temperature": 0.2,
                "stream": false,
            ]
            if let model, !model.isEmpty { body["model"] = model }
            // A reasoning model spends this budget before it writes a word: a small
            // cap returns `status=incomplete` with no text at all. The local engine
            // is ours to bound; a cloud route answers within its own default.
            if local { body["max_output_tokens"] = 600 }
            return body
        case "anthropic":
            // Anthropic requires the field; it is protocol data, not a policy.
            var body: [String: Any] = [
                "messages": [["role": "user", "content": prompt]],
                "max_tokens": 4096,
                "temperature": 0.2,
                "stream": false,
            ]
            if let model, !model.isEmpty { body["model"] = model }
            return body
        default:
            var body: [String: Any] = [
                "messages": [["role": "user", "content": prompt]],
                "temperature": 0.2,
            ]
            if let model, !model.isEmpty { body["model"] = model }
            // Guards keyword degeneration: coder model summarizing repeats the keyword
            // line until the budget is spent and tags go missing (badFormat). Both
            // knobs belong to the local engine; a cloud route refuses undeclared
            // fields and answers within its own default.
            if local {
                body["max_tokens"] = 600
                body["repeat_penalty"] = 1.15
            }
            return body
        }
    }

    private static func text(of data: Data, wire: String) -> String? {
        switch wire {
        case "responses": return responsesText(data)
        case "anthropic": return anthropicText(data)
        default: return chatText(data)
        }
    }

    /// Every `output_text` part of a non-streaming Responses body, in order. Tool
    /// and reasoning items carry no such part, so they contribute nothing.
    static func responsesText(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let output = object["output"] as? [[String: Any]]
        else { return nil }
        var text = ""
        for item in output {
            guard let content = item["content"] as? [[String: Any]] else { continue }
            for part in content where part["type"] as? String == "output_text" {
                text += part["text"] as? String ?? ""
            }
        }
        return text.isEmpty ? nil : text
    }

    /// Every `text` block of a Messages body, in order.
    static func anthropicText(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = object["content"] as? [[String: Any]]
        else { return nil }
        let text = content
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
        return text.isEmpty ? nil : text
    }

    static func chatText(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String
        else { return nil }
        return content.isEmpty ? nil : content
    }
}

/// Last client activity time (stamped at the HTTP entry).
///
/// Daily increment starts only when idle: after 22:00 it checks every half hour, and
/// only with no `/v1` request and no running inference in the last half hour does it
/// hand the increment refine to the front-end agent. Stamped at HTTP `route` entry,
/// the simplest "someone is using it" signal.
nonisolated final class ActivityClock: @unchecked Sendable {
    static let shared = ActivityClock()

    private let lock = NSLock()
    private var lastDate = Date.distantPast

    private init() {}

    func note(_ date: Date = Date()) {
        lock.lock()
        lastDate = date
        lock.unlock()
    }

    var last: Date {
        lock.lock()
        defer { lock.unlock() }
        return lastDate
    }

    func idle(for seconds: TimeInterval, now: Date = Date()) -> Bool {
        now.timeIntervalSince(last) >= seconds
    }
}
