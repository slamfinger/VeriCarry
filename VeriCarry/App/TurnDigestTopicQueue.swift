import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

/// Topic semantics queue, split out of `TurnDigestScheduler`.
///
/// Separate from the digest queue on purpose. A digest job is mechanical and must
/// make zero model calls; topic semantics asks a model which topic a turn belongs
/// to. Running the two in one job made "zero model calls" false and let a slow
/// model round delay the digest write. This queue drains only while inference is
/// idle, so it never takes the engine from a human's turn.
///
/// The durable ledger (`turnsNeedingTopicSemantics`) stays the source of truth;
/// this type only owns the in-process handoff list. Test injection points
/// (`processTopicSemantics`, admission liveness) stay on `TurnDigestScheduler`
/// and are read from there, so existing tests keep speaking to one facade.
enum TurnDigestTopicQueue {
    private static let state = DispatchQueue(label: "vericarry.topic-semantics")
    private static var pending: [String] = []
    private static var queued = Set<String>()
    private static var working = false
    /// Test-only: counts handoffs so a test can assert the digest job did not await.
    static var handoffsForTesting = 0

    /// Hand one session to the topic queue. Never blocks, never throws: the durable
    /// ledger (`turnsNeedingTopicSemantics`) is the source of truth, so a dropped
    /// handoff costs a later pass, not a lost turn.
    static func request(sessionID: String) {
        let start: Bool = state.sync {
            handoffsForTesting += 1
            guard queued.insert(sessionID).inserted else { return false }
            pending.append(sessionID)
            if working { return false }
            working = true
            return true
        }
        if start { Task.detached(priority: .utility) { await drain() } }
    }

    private static func drain() async {
        while true {
            let next: String? = state.sync {
                guard !pending.isEmpty else {
                    working = false
                    return nil
                }
                return pending.removeFirst()
            }
            guard let sessionID = next else { return }
            // Idle-only, and never parked. A worker that waits inside a busy stretch
            // is "live" to every observer for the whole wait while doing nothing —
            // teardown then cannot tell a stalled queue from a working one — and the
            // pass it never starts is a pass the durable ledger re-issues. Requeue,
            // free the worker, and probe again shortly.
            guard TurnDigestScheduler.isInferenceIdle() else {
                state.sync {
                    pending.append(sessionID)
                    working = false
                }
                scheduleRetry()
                return
            }
            do {
                _ = try await TurnDigestScheduler.processTopicSemantics(sessionID)
            } catch {
                runtimeLog("[topics] \(sessionID) 话题语义未落库，保留持久缺口：\(error)",
                           level: .warning)
            }
            _ = state.sync { queued.remove(sessionID) }
        }
    }

    /// Re-enter the queue after a short delay. Detached and unowned: the durable
    /// ledger decides whether a pass is still owed, so a retry that finds nothing
    /// queued exits at once instead of holding ownership.
    private static func scheduleRetry() {
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: retryDelayNanos)
            let start: Bool = state.sync {
                guard !working, !pending.isEmpty else { return false }
                working = true
                return true
            }
            if start { await drain() }
        }
    }

    private static let retryDelayNanos: UInt64 = 1_000_000_000

    /// Tests swap VERICARRY_HOME and must not race a live topic worker.
    static func waitForIdleForTesting(timeout: TimeInterval = 15) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let idle: Bool = state.sync { !working && pending.isEmpty }
            if idle { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return state.sync { !working && pending.isEmpty }
    }

    static func resetForTesting() -> Bool {
        state.sync {
            guard !working else { return false }
            pending = []; queued = []; handoffsForTesting = 0
            return true
        }
    }
}
