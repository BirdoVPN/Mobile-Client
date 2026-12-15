import XCTest

/// MR-2342 (MR-953 F4): one dead tunnel is charged to the breaker once
/// (`TunnelChargeLatch`, TunnelCircuitBreaker.swift). The provider claims the
/// charge in `chargeBreaker`, its one charge site, and resets it at each
/// session start; TunnelSettingsApplyWiringTests pins those call sites.
final class TunnelChargeLatchTests: XCTestCase {

    private let node = "de1.birdo.app"
    private let t0 = Date(timeIntervalSince1970: 1_770_000_000)

    /// The provider's entry, reduced to the part this decides: charge the
    /// record only when the session's claim is granted.
    private func charge(_ kind: TunnelFailureKind, _ latch: TunnelChargeLatch,
                        _ record: inout TunnelBreakerRecord?, at now: Date) {
        guard latch.claim() else { return }
        record = TunnelCircuitBreaker.recordFailure(kind, nodeId: node, now: now, into: record)
    }

    func testTheFirstChargeOfASessionIsGranted() {
        XCTAssertTrue(TunnelChargeLatch().claim())
    }

    /// The liveness check charges a stalled tunnel; the breaker holds it. A
    /// network change later pauses it and the resume runs out of retries: the
    /// same tunnel, so the record keeps one failure.
    func testALivenessChargeThenAnExhaustedResumeChargeOnce() {
        let latch = TunnelChargeLatch()
        var record: TunnelBreakerRecord?
        charge(.diedAfterHandshake, latch, &record, at: t0)
        charge(.diedAfterHandshake, latch, &record, at: t0.addingTimeInterval(20))
        XCTAssertEqual(record?.consecutiveFailures, 1)
    }

    /// The other order, and a heartbeat ending after either: still one.
    func testAnExhaustedResumeThenAnyOtherDetectorChargeOnce() {
        let latch = TunnelChargeLatch()
        var record: TunnelBreakerRecord?
        charge(.diedAfterHandshake, latch, &record, at: t0)
        charge(.diedAfterHandshake, latch, &record, at: t0.addingTimeInterval(10))
        charge(.revoked, latch, &record, at: t0.addingTimeInterval(30))
        XCTAssertEqual(record?.consecutiveFailures, 1)
        XCTAssertEqual(record?.kind, .diedAfterHandshake, "the first verdict stands")
    }

    /// A new session (the re-dial, or a reconfigure to a new peer) is a new
    /// tunnel: its own death is charged, so the budget still runs out.
    func testEachSessionIsChargedOnceAndTheBudgetStillRunsOut() {
        let latch = TunnelChargeLatch()
        var record: TunnelBreakerRecord?
        let sessions = TunnelCircuitBreaker.redialBudget(for: .diedAfterHandshake) + 1
        for session in 0..<sessions {
            latch.reset()
            let start = t0.addingTimeInterval(TimeInterval(session * 60))
            charge(.diedAfterHandshake, latch, &record, at: start)
            charge(.diedAfterHandshake, latch, &record, at: start.addingTimeInterval(15))
        }
        XCTAssertEqual(record?.consecutiveFailures, sessions)
        XCTAssertTrue(TunnelCircuitBreaker.isTripped(record, now: t0.addingTimeInterval(TimeInterval(sessions * 60))))
    }

    /// Detectors on different queues racing for one tunnel: exactly one wins.
    func testRacingDetectorsAreGrantedOneCharge() {
        for _ in 0..<50 {
            let latch = TunnelChargeLatch()
            let granted = NSLock()
            var count = 0
            DispatchQueue.concurrentPerform(iterations: 16) { _ in
                if latch.claim() {
                    granted.lock(); count += 1; granted.unlock()
                }
            }
            XCTAssertEqual(count, 1)
        }
    }
}
