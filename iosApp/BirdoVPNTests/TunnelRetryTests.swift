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
                       "switch await askServerAgain() {",
                       "case .answered, .paused:", "liveness = DeadTunnelDetector.Liveness()", "return",
                       "case .stopped:", "return",
                       "case .silent:", "break",
                       "recordFailure(reason)",
                       "switch decision {"], in: live)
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
