import XCTest

/// The extension's 30 s beat around its exchange, RUN rather than read
/// (HeartbeatBeat.swift).
///
/// MR-2831 (vpn-88 LOW-3): the liveness loop hands each beat to a
/// `HeartbeatSingleFlight` and goes straight on. The beat goes through the
/// tunnel (MR-953 F1), so on a dead tunnel, the one MR-1622 exists to catch,
/// it runs to its 20 s deadline; awaited, it held the 10 s liveness sample
/// back by those 20 s. These run the slot with fake beats; the provider's
/// wiring is pinned by TunnelRouteContractGuardTests.
final class HeartbeatBeatTests: XCTestCase {

    /// What the fake beats did, from any thread.
    private final class Record: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func hit(_ name: String) {
            lock.lock()
            counts[name, default: 0] += 1
            lock.unlock()
        }
        func count(_ name: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counts[name] ?? 0
        }
    }

    /// A beat on a dead tunnel: it runs until its deadline (`seconds`) or
    /// until it is cancelled, and records which.
    private func deadTunnelBeat(_ record: Record, seconds: Double) -> @Sendable () async -> Void {
        {
            record.hit("started")
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            record.hit(Task.isCancelled ? "cancelled" : "timedOut")
        }
    }

    /// Polls `condition` for up to `seconds`.
    private func eventually(_ seconds: Double = 3, _ condition: () -> Bool) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: - MR-2831: launched, never awaited, one at a time

    /// The loop gets control back at once, while the beat is still running.
    func testALaunchReturnsAtOnceWhileTheBeatRuns() async {
        let beats = HeartbeatSingleFlight()
        let record = Record()
        let began = Date()
        XCTAssertTrue(beats.launch(deadTunnelBeat(record, seconds: 10)))
        XCTAssertLessThan(Date().timeIntervalSince(began), 1, "the launch waited for the beat")
        XCTAssertTrue(beats.isBeating)
        let started = await eventually { record.count("started") == 1 }
        XCTAssertTrue(started)
        beats.cancel()
        let ended = await eventually { record.count("cancelled") == 1 }
        XCTAssertTrue(ended)
    }

    /// A beat still in flight when the next is due: the next is skipped, not
    /// stacked beside it.
    func testABeatDueWhileOneIsInFlightIsSkipped() async {
        let beats = HeartbeatSingleFlight()
        let record = Record()
        XCTAssertTrue(beats.launch(deadTunnelBeat(record, seconds: 10)))
        for _ in 0..<5 {
            XCTAssertFalse(beats.launch(deadTunnelBeat(record, seconds: 10)), "a second beat was launched beside the first")
        }
        let started = await eventually { record.count("started") >= 1 }
        XCTAssertTrue(started)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(record.count("started"), 1)
        beats.cancel()
    }

    /// A beat that ended frees the slot: the next one runs.
    func testTheSlotIsFreeAgainOnceTheBeatHasEnded() async {
        let beats = HeartbeatSingleFlight()
        let record = Record()
        XCTAssertTrue(beats.launch { record.hit("quick") })
        let freed = await eventually { record.count("quick") == 1 && !beats.isBeating }
        XCTAssertTrue(freed, "the slot still counts a beat that has ended")
        XCTAssertTrue(beats.launch { record.hit("quick") })
        let second = await eventually { record.count("quick") == 2 }
        XCTAssertTrue(second)
        beats.cancel()
    }

    /// The loop's cancellation reaches the beat in flight at once (so a reply
    /// that lands later is dropped, review F5), and nothing launches after it.
    func testCancelCancelsTheBeatInFlightAndLaunchesNothingMore() async {
        let beats = HeartbeatSingleFlight()
        let record = Record()
        XCTAssertTrue(beats.launch(deadTunnelBeat(record, seconds: 20)))
        let started = await eventually { record.count("started") == 1 }
        XCTAssertTrue(started)
        let cancelledAt = Date()
        beats.cancel()
        let ended = await eventually { record.count("cancelled") == 1 }
        XCTAssertTrue(ended, "the beat ran on after its loop was cancelled")
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 2)
        XCTAssertFalse(beats.isBeating)
        XCTAssertFalse(beats.launch { record.hit("late") }, "a beat was launched after the cancel")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(record.count("late"), 0)
        XCTAssertEqual(record.count("timedOut"), 0)
    }

    /// The loop's shape, scaled down: a 10 ms tick, a beat every third tick,
    /// and every beat hanging for 2 s (the dead tunnel's 20 s). Twenty ticks
    /// take about 0.2 s, not the 13 s an awaited beat made them, and only the
    /// first beat runs; the ones due while it hangs are skipped.
    func testTheLoopKeepsItsCadenceWithADeadTunnel() async {
        let beats = HeartbeatSingleFlight()
        let record = Record()
        let began = Date()
        var launched = 0
        var skipped = 0
        for tick in 1...20 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            record.hit("sample")   // the liveness sample, every tick
            if tick % 3 == 0 {
                if beats.launch(deadTunnelBeat(record, seconds: 2)) { launched += 1 } else { skipped += 1 }
            }
        }
        let took = Date().timeIntervalSince(began)
        XCTAssertEqual(record.count("sample"), 20)
        XCTAssertLessThan(took, 1.5, "the loop waited for a beat: 20 ticks took \(took) s")
        XCTAssertEqual(launched, 1)
        XCTAssertEqual(skipped, 5)
        beats.cancel()
        let ended = await eventually { record.count("cancelled") == 1 }
        XCTAssertTrue(ended)
    }
}
