import XCTest

/// MR-2829: a START whose network settings the system never applied is charged
/// to the circuit breaker like a dead tunnel (`TunnelStartCharge`,
/// TunnelCircuitBreaker.swift). The provider's half (only the settings timeout
/// is charged, through the one charge site, to the start's node; a start that
/// trips ends with the breaker's error) is pinned by
/// TunnelSettingsApplyWiringTests. This runs the count, and the decision that
/// spends such a trip once a later session proves a handshake (MR-2829 review).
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
    /// configured budget, not one earlier. The trip gates nothing in the
    /// extension (`remainingRedials` is informational): iOS keeps re-dialling,
    /// each attempt still waiting out the settings, until the host's fail-open
    /// disarms on-demand the next time the app runs.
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
        XCTAssertEqual(TunnelCircuitBreaker.remainingRedials(record, now: last), 0, "reported, not enforced")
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

    // MARK: - A trip a later session outlived (MR-2829 review BLOCKER)

    /// The starts that tripped the breaker, then the start after them. The
    /// host fails open on any record with a trip: a record the extension
    /// cleared is no record, which `checkCircuitBreaker` returns on before any
    /// fail-open (TunnelSettingsApplyWiringTests pins that).
    private func startTrip() -> (record: TunnelBreakerRecord?, nextStart: Date) {
        let latch = TunnelChargeLatch()
        var record: TunnelBreakerRecord?
        for attempt in 1...budget {
            failStart(latch, &record, node: node, at: t0.addingTimeInterval(TimeInterval(attempt - 1) * attemptEvery))
        }
        return (record, t0.addingTimeInterval(TimeInterval(budget) * attemptEvery))
    }

    /// The store's decision, as `TunnelBreakerStore.clearTripSpent` applies it.
    private func afterHandshake(_ record: TunnelBreakerRecord?, sessionStartedAt: Date) -> TunnelBreakerRecord? {
        TunnelCircuitBreaker.handshakeSpendsTrip(record, sessionStartedAt: sessionStartedAt) ? nil : record
    }

    /// The scenario: four on-demand starts time out while the app is suspended,
    /// the breaker trips, and the fifth comes up and hands shake. That session
    /// spends the trip, so the host, on launch or foreground, finds no record
    /// and does not stop the working tunnel or turn the kill switch off.
    func testAStartTripFollowedByAStartThatHandshakesIsSpent() throws {
        let (tripped, fifth) = startTrip()
        XCTAssertTrue(TunnelCircuitBreaker.isTripped(tripped, now: fifth))
        let after = afterHandshake(tripped, sessionStartedAt: fifth)
        XCTAssertNil(after, "the host would fail open on this record and stop a working tunnel")
        XCTAssertFalse(TunnelCircuitBreaker.isTripped(after, now: fifth.addingTimeInterval(5)))
    }

    /// No later start succeeds: nothing proves a handshake, the record keeps
    /// its trip, and the host still fails open.
    func testAStartTripWithNoLaterSuccessStillFailsOpen() {
        let (tripped, fifth) = startTrip()
        XCTAssertTrue(TunnelCircuitBreaker.isTripped(tripped, now: fifth.addingTimeInterval(60)))
        XCTAssertNotNil(tripped?.trippedAt)
    }

    /// A lapsed trip is spent too: the host's lapsed branch also stops a
    /// connected tunnel it never failed open, so it must not find one either.
    func testALapsedStartTripIsSpentByALaterHandshake() {
        let (tripped, _) = startTrip()
        let muchLater = t0.addingTimeInterval(TunnelCircuitBreaker.tripCooldown + 120)
        XCTAssertFalse(TunnelCircuitBreaker.isTripped(tripped, now: muchLater))
        XCTAssertNil(afterHandshake(tripped, sessionStartedAt: muchLater))
    }

    /// Not spent: a streak still under budget keeps counting (a tunnel that
    /// hands shake and then dies must still run out its budget while the app is
    /// suspended), and nothing at all is not cleared into something.
    func testAHandshakeDoesNotSpendAStreakUnderBudget() {
        let latch = TunnelChargeLatch()
        var record: TunnelBreakerRecord?
        for attempt in 1..<budget {
            failStart(latch, &record, node: node, at: t0.addingTimeInterval(TimeInterval(attempt - 1) * attemptEvery))
        }
        let next = t0.addingTimeInterval(TimeInterval(budget) * attemptEvery)
        XCTAssertEqual(afterHandshake(record, sessionStartedAt: next), record)
        XCTAssertNil(afterHandshake(nil, sessionStartedAt: next))
    }

    /// Not spent: a trip this session recorded itself (its last failure is at
    /// or after the session's start) is this session's verdict.
    func testAHandshakeDoesNotSpendATripItsOwnSessionRecorded() throws {
        let (tripped, _) = startTrip()
        let record = try XCTUnwrap(tripped)
        let sameMoment = Date(timeIntervalSince1970: record.lastFailureAt)
        XCTAssertEqual(afterHandshake(record, sessionStartedAt: sameMoment), record)
        XCTAssertEqual(afterHandshake(record, sessionStartedAt: sameMoment.addingTimeInterval(-1)), record)
    }
}
