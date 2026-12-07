import XCTest

/// MR-2829: a START whose network settings the system never applied is charged
/// to the circuit breaker like a dead tunnel (`TunnelStartCharge`,
/// TunnelCircuitBreaker.swift). The provider's half (only the settings timeout
/// is charged, through the one charge site, to the start's node; a start that
/// trips ends with the breaker's error) is pinned by
/// TunnelSettingsApplyWiringTests. This runs the count.
final class TunnelStartChargeTests: XCTestCase {

    private let node = "de1.birdo.app"
    private let t0 = Date(timeIntervalSince1970: 1_770_000_000)

    /// How often on-demand can re-dial a start that fails this way: each
    /// attempt waits out every settings request first (2 x 5 s).
    private let attemptEvery = TimeInterval(TunnelSettingsApply.defaultAttempts) * TunnelSettingsApply.defaultTimeout

    private var budget: Int { TunnelCircuitBreaker.redialBudget(for: TunnelStartCharge.settingsTimedOut) }

    /// The provider's start, reduced to the part that decides: each start is
    /// a new session (the latch is reset before the adapter starts), its
    /// failure claims the session's one charge, and the charge goes to the node
    /// the start dialled. Returns whether the breaker tripped.
    @discardableResult
    private func failStart(_ latch: TunnelChargeLatch, _ record: inout TunnelBreakerRecord?,
                           node: String, at now: Date) -> Bool {
        latch.reset()
        guard latch.claim() else { return false }
        record = TunnelCircuitBreaker.recordFailure(TunnelStartCharge.settingsTimedOut,
                                                    nodeId: node, now: now, into: record)
        return TunnelCircuitBreaker.isTripped(record, now: now)
    }

    /// On-demand re-dials a start the system never applies as fast as the
    /// settings waits allow. The breaker trips on the start that spends the
    /// configured budget, not one earlier, and then allows no more re-dials.
    func testStartsThatTimeOutTripTheBreakerAtTheConfiguredCount() {
        let latch = TunnelChargeLatch()
        var record: TunnelBreakerRecord?
        var last = t0
        for attempt in 1...budget {
            last = t0.addingTimeInterval(TimeInterval(attempt - 1) * attemptEvery)
            let tripped = failStart(latch, &record, node: node, at: last)
            XCTAssertEqual(record?.consecutiveFailures, attempt)
            XCTAssertEqual(tripped, attempt == budget, "start \(attempt) of \(budget)")
        }
        XCTAssertEqual(TunnelCircuitBreaker.remainingRedials(record, now: last), 0)
        // Bounded like every trip: it lapses after the cooldown on its own.
        XCTAssertTrue(TunnelCircuitBreaker.isTripped(record, now: last.addingTimeInterval(TunnelCircuitBreaker.tripCooldown - 1)))
        XCTAssertFalse(TunnelCircuitBreaker.isTripped(record, now: last.addingTimeInterval(TunnelCircuitBreaker.tripCooldown)))
    }

    /// The configured count: the kind is the one a resume that cannot apply
    /// the settings is charged as, with the largest budget, and a whole streak
    /// at on-demand's fastest cadence fits in the breaker's window.
    func testTheConfiguredCountIsTheResumeKindsBudget() {
        XCTAssertEqual(TunnelStartCharge.settingsTimedOut, .diedAfterHandshake)
        XCTAssertEqual(budget, 4)
        XCTAssertLessThan(TimeInterval(budget) * attemptEvery, TunnelCircuitBreaker.failureWindow)
    }

    /// A resume that ran out of retries is charged, the tunnel is cancelled,
    /// and on-demand's re-dials then fail to apply the settings at start: one
    /// streak on one budget, so the breaker trips on the same count.
    func testAnExhaustedResumeAndTheStartsAfterItShareOneStreak() {
        let latch = TunnelChargeLatch()
        latch.reset()
        XCTAssertTrue(latch.claim())
        var record: TunnelBreakerRecord? = TunnelCircuitBreaker.recordFailure(
            .diedAfterHandshake, nodeId: node, now: t0, into: nil)
        for start in 1..<budget {
            let tripped = failStart(latch, &record, node: node,
                                    at: t0.addingTimeInterval(TimeInterval(start) * attemptEvery))
            XCTAssertEqual(tripped, start == budget - 1, "start \(start) after the resume")
        }
        XCTAssertEqual(record?.consecutiveFailures, budget)
    }

    /// The streak is per node, as for every other failure: a start on another
    /// node begins with the whole budget.
    func testAStartOnAnotherNodeBeginsAFreshStreak() {
        let latch = TunnelChargeLatch()
        var record: TunnelBreakerRecord?
        for attempt in 1..<budget {
            failStart(latch, &record, node: node, at: t0.addingTimeInterval(TimeInterval(attempt) * attemptEvery))
        }
        let tripped = failStart(latch, &record, node: "nl1.birdo.app",
                                at: t0.addingTimeInterval(TimeInterval(budget) * attemptEvery))
        XCTAssertFalse(tripped)
        XCTAssertEqual(record?.consecutiveFailures, 1)
        XCTAssertEqual(record?.nodeId, "nl1.birdo.app")
    }
}
