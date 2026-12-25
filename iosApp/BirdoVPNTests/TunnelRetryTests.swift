import XCTest

/// A dead tunnel that nothing would dial again (no on-demand rule, so the kill
/// switch is off): the extension asks the same server again before it ends the
/// VPN. Runs the real loop with a stand-in for the adapter and the clock.
final class TunnelRetryTests: XCTestCase {

    private typealias P = DeadTunnelProbe

    /// The network, the server and the clock.
    private final class Bench {
        var now: TimeInterval = 0
        /// When each attempt started.
        var attempts: [TimeInterval] = []
        /// From when on the server can be reached (nil: never again).
        var reachableFrom: TimeInterval?
        /// From when on the adapter is paused (the device is offline).
        var pausedFrom: TimeInterval?
        /// When the tunnel is stopped from outside.
        var stoppedAt: TimeInterval?

        private var paused: Bool { pausedFrom.map { now >= $0 } ?? false }

        func run() async -> TunnelRetry.Outcome {
            await TunnelRetry.run(
                redial: {
                    if self.paused { return false }
                    self.attempts.append(self.now)
                    return true
                },
                answered: {
                    if self.paused { return nil }
                    return self.reachableFrom.map { self.now >= $0 } ?? false
                },
                pause: { seconds in
                    self.now += seconds
                    return self.stoppedAt.map { self.now < $0 } ?? true
                })
        }
    }

    // MARK: - The attempts

    /// Four attempts with growing waits, and two minutes before it is over.
    func testASilentServerIsAskedFourTimesInTwoMinutes() async {
        let bench = Bench()
        let outcome = await bench.run()
        XCTAssertEqual(outcome, .silent)
        XCTAssertEqual(bench.attempts, [0, 10, 30, 60])
        XCTAssertEqual(bench.now, 120)
    }

    /// Every gap that ends within the two minutes keeps the VPN, and traffic
    /// flows again at the next look, 5 s later at most.
    func testAServerThatComesBackKeepsTheVPN() async {
        for gap in stride(from: 1.0, through: 120.0, by: 1.0) {
            let bench = Bench()
            bench.reachableFrom = gap
            let outcome = await bench.run()
            XCTAssertEqual(outcome, .answered, "a gap of \(gap) s ends the VPN")
            XCTAssertLessThan(bench.now - gap, TunnelRetry.checkEvery, "a gap of \(gap) s")
        }
        let late = Bench()
        late.reachableFrom = 121
        let outcome = await late.run()
        XCTAssertEqual(outcome, .silent)
    }

    /// The device went offline: WireGuard is off, nobody can answer, and that
    /// says nothing about the server.
    func testADeviceThatGoesOfflineIsNotASilentServer() async {
        let before = Bench()
        before.pausedFrom = 0
        let atOnce = await before.run()
        XCTAssertEqual(atOnce, .paused)
        XCTAssertEqual(before.attempts, [])

        let during = Bench()
        during.pausedFrom = 33
        let later = await during.run()
        XCTAssertEqual(later, .paused)
        XCTAssertEqual(during.now, 35)
    }

    /// Disconnect, or another server, in the middle of a wait: nothing is dialled after it.
    func testAStopEndsTheAttemptsAtOnce() async {
        let bench = Bench()
        bench.stoppedAt = 12
        let outcome = await bench.run()
        XCTAssertEqual(outcome, .stopped)
        XCTAssertEqual(bench.attempts, [0, 10])
        XCTAssertEqual(bench.now, 15)
    }

    // MARK: - When

    private let decisions: [P.Decision] = [.redialOnly, .keepWatching, .done, .charge(.diedAfterHandshake),
                                           .charge(.neverEstablished), .charge(.revoked)]

    /// With a rule armed iOS dials again after the cancel: nothing changes.
    func testWithAnOnDemandRuleNothingChanges() {
        for decision in decisions {
            XCTAssertFalse(TunnelRetry.applies(onDemandArmed: true, answer: .noReply, decision: decision), "\(decision)")
        }
    }

    func testWithoutARuleATunnelThatWorkedIsAskedAgain() {
        for decision in decisions {
            let wanted = decision == .redialOnly || decision == .charge(.diedAfterHandshake)
            XCTAssertEqual(TunnelRetry.applies(onDemandArmed: false, answer: .noReply, decision: decision), wanted,
                           "\(decision)")
        }
    }

    /// Both rules of the detector, through the decision the extension makes:
    /// the 20 s one and the 180 s one.
    func testBothRulesAskAgainWithoutARule() {
        for verdict in [DeadTunnelDetector.Verdict.unanswered, .stalled] {
            for answer in [P.Answer.noReply, .keyLive(nodeOffline: false), .keyLive(nodeOffline: true)] {
                let decision = P.decision(verdict: verdict, answer: answer)
                XCTAssertTrue(TunnelRetry.applies(onDemandArmed: false, answer: answer, decision: decision),
                              "\(verdict), \(answer)")
            }
        }
    }

    /// The server has released the key: only the app can rebuild.
    func testAReleasedKeyIsNotAskedAgain() {
        for verdict in [DeadTunnelDetector.Verdict.unanswered, .stalled] {
            XCTAssertFalse(TunnelRetry.applies(onDemandArmed: false, answer: .leftToHost,
                                               decision: P.decision(verdict: verdict, answer: .leftToHost)))
        }
    }

    // MARK: - How often

    /// A server that answers the handshake and carries nothing is judged dead
    /// again each time: the fourth time within ten minutes the VPN ends.
    func testThreeRoundsInTenMinutes() {
        var budget = TunnelRetryBudget()
        XCTAssertTrue(budget.admit(now: 1000))
        XCTAssertTrue(budget.admit(now: 1100))
        XCTAssertTrue(budget.admit(now: 1200))
        XCTAssertFalse(budget.admit(now: 1600))
        XCTAssertTrue(budget.admit(now: 1601), "the first round is more than ten minutes ago")
        XCTAssertFalse(budget.admit(now: 1602))
    }

    /// One dead zone: a round, the answer 5 s later, then `readings` as
    /// (seconds after the answer, received bytes).
    private func deadZone(at start: TimeInterval, in budget: inout TunnelRetryBudget,
                          then readings: [(TimeInterval, Int64)]) -> Bool {
        guard budget.admit(now: start) else { return false }
        budget.ended(.answered, now: start + 5)
        for (after, received) in readings { budget.read(received: received, now: start + 5 + after) }
        return true
    }

    /// A train: the server answers after each dead zone and carries data. Six
    /// of them in ten minutes, and the VPN stays.
    func testATunnelThatCarriesDataAgainHasAllRoundsBack() {
        var budget = TunnelRetryBudget()
        for zone in 0..<6 {
            XCTAssertTrue(deadZone(at: 1000 + TimeInterval(zone) * 100, in: &budget,
                                   then: [(10, 5000), (20, 9000), (30, 14_000), (40, 21_000)]), "dead zone \(zone + 1)")
        }
    }

    /// The server shakes hands and carries nothing: no reading grows, and the
    /// fourth round is refused. The same for a network that lets a new
    /// connection through and drops it within the first 30 s.
    func testAHandshakeWithoutDataGivesNoRoundBack() {
        let networks: [[(TimeInterval, Int64)]] = [
            [(10, 92), (20, 92), (30, 92), (40, 92)],
            [(10, 30_000), (20, 44_000), (30, 44_000), (40, 44_000)],
            [(10, 30_000), (40, 44_000)], // read as an idle tunnel, every 30 s
        ]
        for readings in networks {
            var budget = TunnelRetryBudget()
            for zone in 0..<3 {
                XCTAssertTrue(deadZone(at: 1000 + TimeInterval(zone) * 65, in: &budget, then: readings))
            }
            XCTAssertFalse(budget.admit(now: 1195), "\(readings)")
        }
    }

    /// Both readings have to come 30 s or more after the answer, and the answer
    /// is the last one.
    func testWhenDataProvesTheTunnel() {
        func isProven(_ readings: [(TimeInterval, Int64)]) -> Bool {
            var budget = TunnelRetryBudget()
            _ = budget.admit(now: 900)
            _ = budget.admit(now: 950)
            _ = deadZone(at: 1000, in: &budget, then: readings)
            return budget.admit(now: 1100)
        }
        XCTAssertTrue(isProven([(30, 5000), (40, 5001)]))
        XCTAssertFalse(isProven([(29, 5000), (40, 9000)]), "the first reading is too early")
        XCTAssertFalse(isProven([(30, 5000), (40, 5000)]), "nothing arrived")
        XCTAssertFalse(isProven([(30, 5000)]), "one reading shows no growth")
        XCTAssertFalse(isProven([(30, 5000), (40, 800)]), "WireGuard started anew at zero")
        XCTAssertTrue(isProven([(30, 5000), (40, 800), (50, 900)]))

        // Two rounds, and data between the answers only: the later answer has
        // not been proven.
        var budget = TunnelRetryBudget()
        _ = deadZone(at: 1000, in: &budget, then: [(30, 5000)])
        _ = deadZone(at: 1050, in: &budget, then: [(10, 9000), (40, 9500)])
        XCTAssertTrue(budget.admit(now: 1110))
        XCTAssertFalse(budget.admit(now: 1120))
    }

    /// The phone went offline during the round: nobody can answer then, so it
    /// is not counted. A silent server is.
    func testAPausedRoundIsNotCounted() {
        var budget = TunnelRetryBudget()
        for round in 0..<8 {
            XCTAssertTrue(budget.admit(now: 1000 + TimeInterval(round) * 10), "round \(round + 1)")
            budget.ended(.paused, now: 1005 + TimeInterval(round) * 10)
        }
        for round in 0..<3 {
            XCTAssertTrue(budget.admit(now: 1100 + TimeInterval(round) * 10))
            budget.ended(.silent, now: 1105 + TimeInterval(round) * 10)
        }
        XCTAssertFalse(budget.admit(now: 1200))
    }

    // MARK: - Where it is wired

    private let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// The file without its comments (SwiftSourceScan), LF only.
    private func code(_ path: String) throws -> String {
        let text = try String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    private func slice(_ text: String, from start: String, to end: String,
                       file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let a = text.range(of: start), let b = text.range(of: end, range: a.upperBound..<text.endIndex) else {
            XCTFail("not found: \(start)", file: file, line: line)
            return ""
        }
        return String(text[a.lowerBound..<b.upperBound])
    }

    private func assertInOrder(_ parts: [String], in text: String, file: StaticString = #filePath, line: UInt = #line) {
        var from = text.startIndex
        for part in parts {
            guard let found = text.range(of: part, range: from..<text.endIndex) else {
                return XCTFail("missing, or out of order: \(part)", file: file, line: line)
            }
            from = found.upperBound
        }
    }

    /// The question comes after the decision and before anything is recorded
    /// or cancelled, and only silence goes on to the cancel.
    func testTheExtensionAsksAgainBeforeItCancels() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let live = slice(provider, from: "private func checkDataPlaneLiveness(", to: "\n    }\n")
        assertInOrder(["DeadTunnelProbe.decision(verdict: verdict, answer: answer)",
                       "TunnelRetry.applies(onDemandArmed: TunnelBreakerStore.shared.onDemandArmed,",
                       "retries.admit(now: Date().timeIntervalSince1970)",
                       "let outcome = await askServerAgain()",
                       "retries.ended(outcome, now: Date().timeIntervalSince1970)",
                       "switch outcome {",
                       "case .answered, .paused:", "liveness = DeadTunnelDetector.Liveness()", "return",
                       "case .stopped:", "return",
                       "case .silent:", "break",
                       "recordFailure(reason)",
                       "switch decision {"], in: live)
        // Each reading of a live tunnel can give the rounds back.
        assertInOrder(["DeadTunnelDetector.assess(", "switch verdict {", "case .alive:",
                       "retries.read(received: sample.rx, now: Date().timeIntervalSince1970)", "return",
                       "case .skippedAfterSuspend:", "return"], in: live)
        // One budget for the whole session, not a new one for each check.
        let loop = slice(provider, from: "private func startHeartbeat(", to: "\n    }\n")
        assertInOrder(["var retries = TunnelRetryBudget()", "while !Task.isCancelled {",
                       "self.checkDataPlaneLiveness(&liveness, retries: &retries,"], in: loop)
    }

    /// The attempt must leave the tunnel up: the peers alone are set anew.
    func testAnAttemptKeepsTheTunnelUp() throws {
        let adapter = try code("Vendor/wireguard-apple/Sources/WireGuardKit/WireGuardAdapter.swift")
        let redial = slice(adapter, from: "public func redialPeers(", to: "\n    }\n")
        assertInOrder(["workQueue.async {", "guard case .started(", "settingsGenerator.uapiConfiguration()",
                       "wgSetConfig(handle, wgConfig)", "wgBumpSockets(handle)", "completionHandler(true)"], in: redial)
        for word in ["setNetworkSettings", "reasserting", "wgTurnOff", "self.state ="] {
            XCTAssertFalse(redial.contains(word), "an attempt touches more than the peers: \(word)")
        }
    }
}
