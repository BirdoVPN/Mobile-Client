import XCTest

/// The network was away (a lift, airplane mode) and is back.
///
/// iOS turns WireGuard off while the device is offline and starts it anew on
/// the return, so there is no handshake until the server has answered once. A
/// check in those seconds must not judge a tunnel that had worked for hours.
///
/// `Phone` runs the extension's check second by second on the rules the
/// extension itself compiles: the detector, the clock, the decision and the
/// circuit breaker. Only the adapter, the network and the server are stand-ins.
final class TunnelNetworkReturnTests: XCTestCase {

    private enum Outcome: Equatable {
        case running(redials: Int)
        /// Kill switch off: nothing dials again, the phone goes on unprotected.
        case vpnEnded(at: Int)
        /// Kill switch on, budget spent: all traffic stays blocked.
        case trafficHeld(at: Int)
    }

    private struct Phone {
        let killSwitch: Bool
        var isOnline: (Int) -> Bool = { _ in true }
        /// Seconds until the first handshake of a WireGuard started at the
        /// given second, nil when the server never answers it.
        var handshakeAfter: (Int) -> Int? = { _ in 0 }
        /// Seconds from one handshake to the next.
        var handshakeEvery = 120
        /// No traffic: keepalives and handshakes only.
        var isIdle = false
        /// What the server says about the key of a dead tunnel (MR-1623).
        var answer = DeadTunnelProbe.Answer.noReply
        /// Does the server's data get through in this second? The phone's own
        /// network stays, so nothing tells it.
        var carriesData: (Int) -> Bool = { _ in true }
        /// Kill switch off: would the server answer the extension's next try in
        /// this second (`TunnelRetry`)? nil: the first dead verdict ends the VPN.
        var answersAgain: ((Int) -> Bool)?

        func run(for seconds: Int) -> Outcome {
            var record: TunnelBreakerRecord?
            var redials = 0
            var tunnelStart = 0, wireGuardStart: Int?, pathChange = 0
            var liveness = DeadTunnelDetector.Liveness()
            var clock = HandshakeClock()
            var retries = TunnelRetryBudget()
            var ticks = 0, nextTick = 10
            for t in 0...seconds {
                let up = isOnline(t)
                if up != (wireGuardStart != nil) {
                    clock.network(up: up, now: TimeInterval(t))
                    wireGuardStart = up ? t : nil
                    pathChange = t
                }
                // The extension's tick: 10 s, not in the first minute, not while
                // the adapter is paused, and only each third one while there is
                // neither traffic nor a handshake to wait for.
                guard t == nextTick else { continue }
                ticks += 1
                nextTick = t + 10
                guard t - tunnelStart > 60, let started = wireGuardStart,
                      liveness.busy || clock.awaitsHandshake || liveness.rx < 0 || ticks % 3 == 0 else { continue }
                let first = handshakeAfter(started).map { started + $0 }
                let age = first.flatMap { $0 <= t ? TimeInterval((t - $0) % handshakeEvery) : nil }
                if age != nil { clock.handshakeSeen(now: TimeInterval(t)) }
                let (rx, tx) = bytes(at: t, started: started, first: first)
                let (next, verdict) = DeadTunnelDetector.assess(
                    prev: liveness, sample: DeadTunnelDetector.Sample(rx: rx, tx: tx, handshakeAge: age),
                    now: TimeInterval(t), wall: 1_700_000_000 + TimeInterval(t), pathStableFor: TimeInterval(t - pathChange))
                liveness = next
                switch verdict {
                case .alive:
                    retries.read(received: rx, now: TimeInterval(t))
                    continue
                case .skippedAfterSuspend:
                    continue
                case .neverHandshook:
                    guard DeadTunnelDetector.neverHandshookIsDead(
                        startedFor: TimeInterval(t - tunnelStart),
                        onlineWithoutHandshake: clock.onlineWithoutHandshake(now: TimeInterval(t))) else { continue }
                case .unanswered, .stalled:
                    break
                }
                let decision = DeadTunnelProbe.decision(verdict: verdict, answer: answer)
                if let answersAgain, TunnelRetry.applies(onDemandArmed: killSwitch, answer: answer, decision: decision),
                   retries.admit(now: TimeInterval(t)),
                   // The looks of `TunnelRetry.run`, every 5 s for two minutes.
                   let back = stride(from: t + 5, through: t + 120, by: 5).first(where: answersAgain) {
                    retries.ended(.answered, now: TimeInterval(back))
                    liveness = .init()
                    wireGuardStart = back
                    nextTick = back + 10
                    continue
                }
                if case .charge(let kind) = decision {
                    let now = Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval(t))
                    let charged = TunnelCircuitBreaker.recordFailure(kind, nodeId: "node", now: now, into: record)
                    record = charged
                    if killSwitch, TunnelCircuitBreaker.isTripped(charged, now: now) { return .trafficHeld(at: t) }
                }
                guard killSwitch else { return .vpnEnded(at: t) }
                // The on-demand rule starts a new session.
                redials += 1
                tunnelStart = t
                ticks = 0
                wireGuardStart = t
                liveness = .init()
                clock = .init()
                clock.network(up: true, now: TimeInterval(t))
            }
            return .running(redials: redials)
        }

        /// WireGuard's own counters. Idle: a keepalive (32 bytes) every 25 s, an
        /// initiation (148) every 5 s until the first answer (92), and later one
        /// initiation a second before each further answer.
        private func bytes(at t: Int, started: Int, first: Int?) -> (rx: Int64, tx: Int64) {
            let answered = first.map { $0 <= t } ?? false
            guard isIdle else {
                let carried = (started..<t).filter(carriesData).count
                return (answered ? Int64(carried * 2000) : 0, Int64((t - started) * 2000))
            }
            let keepalives = (t - started) / 25
            let firstTries = (min(t, first ?? t) - started) / 5 + 1
            guard answered, let first else { return (0, Int64(32 * keepalives + 148 * firstTries)) }
            let answers = (t - first) / handshakeEvery + 1
            let laterTries = (t + 1 - first) / handshakeEvery
            return (Int64(92 * answers), Int64(32 * keepalives + 148 * (firstTries + laterTries)))
        }
    }

    // MARK: - A return with a late handshake

    /// Ten minutes of a good tunnel, a minute offline, and WireGuard's first
    /// handshake takes a while. Every delay here spans at least one check.
    func testALateHandshakeAfterAReturnDoesNotEndTheVPN() {
        for delay in [3, 5, 20, 60, 120, 170] {
            let phone = Phone(killSwitch: false, isOnline: { !(600..<658).contains($0) },
                              handshakeAfter: { $0 == 0 ? 0 : delay })
            XCTAssertEqual(phone.run(for: 1800), .running(redials: 0), "handshake \(delay) s after the return")
        }
    }

    /// The same with the kill switch on: no re-dial, and two returns within ten
    /// minutes do not spend the budget and block all traffic.
    func testALateHandshakeAfterAReturnDoesNotSpendTheKillSwitchBudget() {
        for delay in [3, 5, 20, 60, 120, 170] {
            let phone = Phone(killSwitch: true, isOnline: { !(600..<658).contains($0) && !(900..<958).contains($0) },
                              handshakeAfter: { $0 == 0 ? 0 : delay })
            XCTAssertEqual(phone.run(for: 1800), .running(redials: 0), "handshake \(delay) s after the return")
        }
    }

    // MARK: - A tunnel that really gets no handshake

    /// The server never answers: over after 180 s, as before (the first check
    /// after them).
    func testATunnelThatNeverGetsAHandshakeStillEnds() {
        XCTAssertEqual(Phone(killSwitch: false, handshakeAfter: { _ in nil }).run(for: 1800), .vpnEnded(at: 190))
        // Kill switch on: one new dial, then the budget of two is spent.
        XCTAssertEqual(Phone(killSwitch: true, handshakeAfter: { _ in nil }).run(for: 1800), .trafficHeld(at: 380))
    }

    /// The server went away while the device was offline: 180 s from the return.
    func testAServerThatIsGoneAfterTheReturnStillEndsIt() {
        let phone = Phone(killSwitch: false, isOnline: { !(600..<658).contains($0) },
                          handshakeAfter: { $0 == 0 ? 0 : nil })
        XCTAssertEqual(phone.run(for: 1800), .vpnEnded(at: 840))
    }

    /// The server reports its own node offline. A tunnel that never gets a
    /// handshake is counted as if nobody had answered, so with the kill switch
    /// on the trip comes, and opening the app frees the phone. Before, such a
    /// node was dialled again every 190 s for as long as it was down.
    func testANodeReportedOfflineIsNotDialledForEver() {
        let offline = DeadTunnelProbe.Answer.keyLive(nodeOffline: true)
        XCTAssertEqual(Phone(killSwitch: false, handshakeAfter: { _ in nil }, answer: offline).run(for: 7200), .vpnEnded(at: 190))
        XCTAssertEqual(Phone(killSwitch: true, handshakeAfter: { _ in nil }, answer: offline).run(for: 7200), .trafficHeld(at: 380))
        // Down since the device was offline.
        let gone = Phone(killSwitch: true, isOnline: { !(600..<658).contains($0) },
                         handshakeAfter: { $0 == 0 ? 0 : nil }, answer: offline)
        XCTAssertEqual(gone.run(for: 7200), .trafficHeld(at: 1030))
        // It goes down under a running tunnel. The first re-dial, at 630 s, is
        // not counted; the two that never get a handshake are.
        let dies = Phone(killSwitch: true, handshakeAfter: { $0 < 600 ? 0 : nil }, answer: offline,
                         carriesData: { $0 < 600 })
        XCTAssertEqual(dies.run(for: 7200), .trafficHeld(at: 1010))
        // A flap: the node is back after half a minute. One re-dial, no charge.
        let flap = Phone(killSwitch: true, answer: offline, carriesData: { !(600..<630).contains($0) })
        XCTAssertEqual(flap.run(for: 1800), .running(redials: 1))
    }

    // MARK: - A network that comes and goes

    /// 30 s on, 30 s off, and the server never answers again: the short times
    /// online add up, and the tunnel ends after 180 s of them.
    func testADeadTunnelOnANetworkThatComesAndGoesStillEnds() {
        let comesAndGoes: (Int) -> Bool = { $0 < 600 || ($0 - 600) % 60 >= 30 }
        let dead: (Int) -> Int? = { $0 == 0 ? 0 : nil }
        XCTAssertEqual(Phone(killSwitch: false, isOnline: comesAndGoes, handshakeAfter: dead).run(for: 7200), .vpnEnded(at: 1000))
        if case .running = Phone(killSwitch: true, isOnline: comesAndGoes, handshakeAfter: dead).run(for: 7200) {
            XCTFail("a dead tunnel is kept alive for ever")
        }
    }

    /// 20 s of network each minute. After nine returns the sum is 180 s, and
    /// the next check on the network ends a dead tunnel. One real handshake in
    /// the middle, at the fifth return, starts the sum again.
    func testNineReturnsOfTwentySecondsEndADeadTunnelButNotOneThatAnsweredInBetween() {
        let twentySeconds: (Int) -> Bool = { $0 < 600 || ($0 - 600) % 60 >= 40 }
        let dead = Phone(killSwitch: false, isOnline: twentySeconds, handshakeAfter: { $0 == 0 ? 0 : nil })
        XCTAssertEqual(dead.run(for: 1160), .running(redials: 0), "nine returns are 180 s, not more")
        XCTAssertEqual(dead.run(for: 7200), .vpnEnded(at: 1190))

        // The fifth return is at 880 s.
        let answered = Phone(killSwitch: false, isOnline: twentySeconds,
                             handshakeAfter: { $0 == 0 ? 0 : $0 == 880 ? 5 : nil })
        XCTAssertEqual(answered.run(for: 1200), .running(redials: 0))
        XCTAssertEqual(answered.run(for: 7200), .vpnEnded(at: 1490), "nine more returns without an answer")
    }

    /// The same network and a server that answers each time, 5 s late: a good
    /// tunnel for two hours, with the kill switch on and off.
    func testAGoodTunnelOnANetworkThatComesAndGoesStays() {
        for killSwitch in [false, true] {
            let phone = Phone(killSwitch: killSwitch, isOnline: { $0 < 600 || ($0 - 598) % 60 >= 30 },
                              handshakeAfter: { $0 == 0 ? 0 : 5 })
            XCTAssertEqual(phone.run(for: 7200), .running(redials: 0), "kill switch \(killSwitch)")
        }
    }

    /// Two seconds of network on the way out of a lift, five minutes without,
    /// then the real return: the flicker has not used the 180 s up.
    func testAFlickerDoesNotUseTheWindowUp() {
        let phone = Phone(killSwitch: false,
                          isOnline: { $0 < 600 || (700..<702).contains($0) || $0 >= 1008 },
                          handshakeAfter: { $0 == 0 ? 0 : 5 })
        XCTAssertEqual(phone.run(for: 1800), .running(redials: 0))
    }

    // MARK: - A train, kill switch off

    /// 35 s without an answer every two minutes, and data in between: the
    /// server answers each time, so the VPN stays for the whole ride. Before,
    /// the fourth dead zone within ten minutes ended it, at 595 s.
    func testShortDeadZonesDoNotEndTheVPN() {
        let works: (Int) -> Bool = { $0 < 200 || ($0 - 200) % 120 >= 35 }
        let train = Phone(killSwitch: false, carriesData: works, answersAgain: works)
        XCTAssertEqual(train.run(for: 3600), .running(redials: 0))
        // The same network, and from 200 s on the server shakes hands and
        // carries nothing: three rounds, and the fourth verdict ends the VPN.
        let nothing = Phone(killSwitch: false, carriesData: { $0 < 200 }, answersAgain: { _ in true })
        XCTAssertEqual(nothing.run(for: 3600), .vpnEnded(at: 425))
    }

    // MARK: - An idle tunnel

    /// A healthy tunnel without traffic gets a handshake only every two to three
    /// minutes. No rule may end it, wherever the checks fall. The last lines
    /// show that this phone does notice an idle server that stops answering.
    func testAnIdleTunnelWithAHandshakeEvery150SecondsIsNeverEnded() {
        for every in [120, 150, 175] {
            for first in 0..<30 {
                for killSwitch in [false, true] {
                    let idle = Phone(killSwitch: killSwitch, handshakeAfter: { _ in first }, handshakeEvery: every, isIdle: true)
                    XCTAssertEqual(idle.run(for: 14_400), .running(redials: 0),
                                   "every \(every) s, the first after \(first) s, kill switch \(killSwitch)")
                }
            }
        }
        let silent = Phone(killSwitch: false, handshakeEvery: 240, isIdle: true)
        XCTAssertEqual(silent.run(for: 14_400), .vpnEnded(at: 210), "no handshake for more than 180 s")
    }

    /// The same tunnel, and the network is away for a minute in every ten. The
    /// first handshake after each return comes 5 s late.
    func testAnIdleTunnelStaysWhenTheNetworkGoesAndComesBack() {
        for killSwitch in [false, true] {
            let phone = Phone(killSwitch: killSwitch, isOnline: { !(540..<598).contains($0 % 600) },
                              handshakeAfter: { $0 == 0 ? 0 : 5 }, handshakeEvery: 150, isIdle: true)
            XCTAssertEqual(phone.run(for: 14_400), .running(redials: 0), "kill switch \(killSwitch)")
        }
    }

    // MARK: - The clock alone

    func testTheClockCountsOnlineTimeWithoutAHandshake() {
        var clock = HandshakeClock()
        XCTAssertEqual(clock.onlineWithoutHandshake(now: 5), 0, "no network known yet")
        XCTAssertFalse(clock.awaitsHandshake)
        clock.network(up: true, now: 10)
        XCTAssertTrue(clock.awaitsHandshake)
        XCTAssertEqual(clock.onlineWithoutHandshake(now: 30), 20)
        clock.network(up: true, now: 40) // a handover without a gap
        XCTAssertEqual(clock.onlineWithoutHandshake(now: 50), 40)
        clock.network(up: false, now: 60)
        XCTAssertEqual(clock.onlineWithoutHandshake(now: 500), 0, "offline: nothing to judge")
        clock.network(up: true, now: 600)
        XCTAssertEqual(clock.onlineWithoutHandshake(now: 610), 60, "50 s before the gap and 10 s after it")
        clock.handshakeSeen(now: 620)
        XCTAssertEqual(clock.onlineWithoutHandshake(now: 625), 5)
        XCTAssertFalse(clock.awaitsHandshake)
        clock.network(up: false, now: 700)
        XCTAssertFalse(clock.awaitsHandshake, "offline: nothing to wait for")
        clock.handshakeSeen(now: 701) // a late reading of the old WireGuard
        clock.network(up: true, now: 800)
        XCTAssertEqual(clock.onlineWithoutHandshake(now: 803), 3, "a stretch with a handshake leaves nothing behind")
        XCTAssertTrue(clock.awaitsHandshake, "each return waits for its own handshake")
    }

    // MARK: - Where it is wired

    /// The extension asks this rule, and feeds the clock every path update and
    /// every handshake it reads.
    func testTheExtensionUsesTheRuleAndFeedsTheClock() throws {
        let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: iosRoot.appendingPathComponent("PacketTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
        let provider = SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
        func body(_ start: String) -> String {
            guard let a = provider.range(of: start),
                  let b = provider.range(of: "\n    }\n", range: a.upperBound..<provider.endIndex) else {
                XCTFail("not found: \(start)")
                return ""
            }
            return String(provider[a.lowerBound..<b.upperBound])
        }
        let check = body("private func checkDataPlaneLiveness(")
        XCTAssertTrue(check.contains("if sample.handshakeAge != nil { noteHandshakeSeen() }"))
        XCTAssertTrue(check.contains("guard DeadTunnelDetector.neverHandshookIsDead("))
        XCTAssertTrue(check.contains("onlineWithoutHandshake: onlineWithoutHandshake()) else { return }"))
        XCTAssertTrue(body("private func noteHandshakeSeen() {").contains("_handshakeClock.handshakeSeen(now: ProcessInfo.processInfo.systemUptime)"))
        XCTAssertTrue(body("private func startHeartbeat(").contains("if !liveness.busy && !self.awaitsHandshake() && ticks % 3 != 0 && liveness.rx >= 0 {"),
                      "an idle tunnel is looked at every 30 s, but not while a return waits for its handshake")
        XCTAssertTrue(body("private func awaitsHandshake() -> Bool {").contains("return _handshakeClock.awaitsHandshake"))
        let monitor = body("private func startPathMonitor() {")
        XCTAssertTrue(monitor.contains("_handshakeClock = HandshakeClock()"), "a new session starts with a new count")
        XCTAssertTrue(monitor.contains("self._handshakeClock.network(up: path.status == .satisfied,"))
        // A trip that an earlier start left is spent by this session's first
        // handshake for as long as the rule waits for one, so a handshake that
        // comes after a return spends it too.
        let watch = body("private func spendAnEarlierTripOnHandshake(")
        XCTAssertTrue(watch.contains("guard !DeadTunnelDetector.neverHandshookIsDead("))
        XCTAssertTrue(watch.contains("onlineWithoutHandshake: self.onlineWithoutHandshake()) else { return }"))
    }
}
