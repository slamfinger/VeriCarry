import XCTest
@testable import VeriCarry

/// LC state machine contract test: legal transition boundaries (VeriCarry architecture convergence doc §3 + measured edges).
final class RuntimeTransitionRuleTests: XCTestCase {
    func testNormalLadderIsLegal() {
        XCTAssertTrue(RuntimeTransitionRule.isValid(from: .created, to: .queued))
        XCTAssertTrue(RuntimeTransitionRule.isValid(from: .queued, to: .running))
        XCTAssertTrue(RuntimeTransitionRule.isValid(from: .running, to: .completing))
        XCTAssertTrue(RuntimeTransitionRule.isValid(from: .completing, to: .completed))
        XCTAssertTrue(RuntimeTransitionRule.isValid(from: .completed, to: .releasing))
        XCTAssertTrue(RuntimeTransitionRule.isValid(from: .releasing, to: .released))
    }

    /// 2026-09-12 broken-chain fix: protocol-layer QUEUED fills the missing entrance; holding the
    /// generation gate is RUNNING; without this edge requests die INVALID→cancelled_internally.
    func testCreatedToRunningIsLegal() {
        XCTAssertTrue(RuntimeTransitionRule.isValid(from: .created, to: .running))
    }

    func testSSEDirectDispatchEdgeIsLegal() {
        XCTAssertTrue(RuntimeTransitionRule.isValid(from: .created, to: .completing))
    }

    /// 2026-10-30 measured: the GGUF backend never sets RUNNING; each success that fills the
    /// engine ends `finish(from: QUEUED)` → FORCE_RELEASED 32 times. The real path sets it
    /// at ManagedGGUFRuntime; completion paths that take no engine window (IS reuse / tool-turn
    /// settlement skip) still finish from QUEUED; the table must admit this edge, or signals blur.
    func testQueuedToCompletingIsLegal() {
        XCTAssertTrue(RuntimeTransitionRule.isValid(from: .queued, to: .completing))
        XCTAssertFalse(RuntimeTransitionRule.isValid(from: .queued, to: .releasing))
    }

    func testCancelPipeReachableFromAnyNonReleasedState() {
        for from in RuntimeState.allCases where from != .released {
            XCTAssertTrue(
                RuntimeTransitionRule.isValid(from: from, to: .cancelling),
                "CANCELLING 必须从 \(from.rawValue) 可达"
            )
        }
        XCTAssertFalse(RuntimeTransitionRule.isValid(from: .released, to: .cancelling))
    }

    func testTableShortcutsAndTerminalStickiness() {
        // Non-streaming requests have no STREAMING phase
        XCTAssertFalse(RuntimeTransitionRule.isValid(from: .created, to: .streaming))
        // Terminal states are irreversible
        for to in RuntimeState.allCases where to != .released {
            XCTAssertFalse(
                RuntimeTransitionRule.isValid(from: .released, to: to),
                "RELEASED 不可迁移到 \(to.rawValue)"
            )
        }
        // The ledger cannot roll back
        XCTAssertFalse(RuntimeTransitionRule.isValid(from: .running, to: .queued))
        XCTAssertFalse(RuntimeTransitionRule.isValid(from: .completed, to: .running))
    }
}
