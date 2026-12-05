import XCTest

/// MR-1622 (fast dead-tunnel detection) and MR-1623 (old-key probe).
/// Same rules and thresholds as Android's TunnelMonitor, so the two clients
/// agree on when a tunnel is dead.
final class DeadTunnelDetectorTests: XCTestCase {

    private typealias D = DeadTunnelDetector

    /// Feed a sequence of (rx, tx, handshakeAge) samples 10 s apart.
    private func run(_ samples: [(Int64, Int64, TimeInterval?)],
                     sleepBefore: [Int: TimeInterval] = [:]) -> [D.Verdict] {
        var state = D.Liveness()
        var uptime: TimeInterval = 1000
        var wall: TimeInterval = 1_700_000_000
        var out: [D.Verdict] = []
        for (i, s) in samples.enumerated() {
            uptime += D.checkInterval
            wall += D.checkInterval + (sleepBefore[i] ?? 0)
            let (next, verdict) = D.assess(
                prev: state,
                sample: D.Sample(rx: s.0, tx: s.1, handshakeAge: s.2),
                now: uptime, wall: wall)
            state = next
            out.append(verdict)
        }
        return out
    }

    func testThresholdsMatchAndroid() {
        XCTAssertEqual(D.checkInterval, 10)
        XCTAssertEqual(D.fastDead, 20)
        XCTAssertEqual(D.stallThreshold, 180)
    }

    func testHealthyTunnelStaysAlive() {
        let v = run([(100, 100, 5), (500, 400, 15), (900, 700, 25), (1300, 900, 35)])
        XCTAssertEqual(v, [.alive, .alive, .alive, .alive])
    }

    func testFastRuleFiresAfterTwentySecondsOfUnansweredSends() {
        // First reading is a baseline; tx then grows by 5000 with rx flat.
        let v = run([(100, 100, 30), (100, 5100, 40), (100, 10100, 50), (100, 15100, 60)])
        XCTAssertEqual(v, [.alive, .alive, .alive, .unanswered])
    }

    func testAnswersResetTheFastRule() {
        let v = run([(100, 100, 30), (100, 5100, 40), (900, 10100, 50), (900, 15100, 60), (900, 20100, 70)])
        XCTAssertEqual(v, [.alive, .alive, .alive, .alive, .alive])
    }

    func testOwnKeepalivesAloneNeverFireTheFastRule() {
        // An idle tunnel sends a 32-byte keepalive every 25 s: tx creeps, rx too.
        var samples: [(Int64, Int64, TimeInterval?)] = []
        for i in 0..<12 {
            samples.append((Int64(100 + i * 32), Int64(100 + i * 32), TimeInterval(20 + i * 10)))
        }
        let v = run(samples)
        XCTAssertFalse(v.contains(where: { $0.isDead }))
    }

    func testKeepaliveAllowanceIsSmallButNotZero() {
        XCTAssertEqual(D.keepaliveAllowance, 32 * (1 + 10 / 25))
        XCTAssertGreaterThan(D.keepaliveAllowance, 0)
    }

    /// Review HIGH-1: one keepalive per 25 s of the time that really passed,
    /// plus one for a window that straddles a send.
    func testKeepaliveAllowanceFollowsTheTimeBetweenChecks() {
        XCTAssertEqual(D.keepaliveAllowance(over: 10), 32)
        XCTAssertEqual(D.keepaliveAllowance(over: 24.9), 32)
        XCTAssertEqual(D.keepaliveAllowance(over: 25), 64)
        XCTAssertEqual(D.keepaliveAllowance(over: 30), 64)
        XCTAssertEqual(D.keepaliveAllowance(over: 50), 96)
        XCTAssertEqual(D.keepaliveAllowance(over: -5), 32)
        XCTAssertEqual(D.keepaliveAllowance(over: .infinity), D.keepaliveAllowance(over: 365 * 24 * 60 * 60))
    }

    /// The FAST rule still fires on a real dead path read 30 s apart: wg-go
    /// re-sends a 148-byte initiation every 5 s, far above two keepalives.
    func testUnansweredHandshakesStillFireTheFastRuleAtThirtySeconds() {
        var state = D.Liveness()
        var verdicts: [D.Verdict] = []
        for i in 0..<3 {
            let t = TimeInterval(i) * 30
            let (n, v) = D.assess(prev: state, sample: D.Sample(rx: 100, tx: Int64(100 + i * 6 * 148), handshakeAge: 30),
                                  now: 1000 + t, wall: 1_700_000_000 + t)
            state = n
            verdicts.append(v)
        }
        XCTAssertEqual(verdicts, [.alive, .alive, .unanswered])
    }

    func testStaleHandshakeBackstop() {
        let v = run([(100, 100, 170), (100, 110, 181)])
        XCTAssertEqual(v, [.alive, .stalled])
    }

    func testNoHandshakeAtAllIsLeftToTheCaller() {
        var state = D.Liveness()
        let (next, verdict) = D.assess(prev: state,
                                       sample: D.Sample(rx: 0, tx: 0, handshakeAge: nil),
                                       now: 1010, wall: 1_700_000_010)
        state = next
        XCTAssertEqual(verdict, .neverHandshook)
        XCTAssertFalse(verdict.isDead)
        let (_, none) = D.assess(prev: state, sample: nil, now: 1020, wall: 1_700_000_020)
        XCTAssertEqual(none, .neverHandshook)
    }

    func testADeepSleepVoidsTheVerdictAndResetsTheBaseline() {
        // 120 s asleep before the third reading: the old handshake age is
        // meaningless, so no verdict, and the next reading starts fresh.
        let v = run([(100, 100, 30), (100, 5100, 40), (100, 9100, 190), (100, 9200, 20)],
                    sleepBefore: [2: 120])
        XCTAssertEqual(v[2], .skippedAfterSuspend)
        XCTAssertEqual(v[3], .alive)
    }

    func testSuspendedTimeIsWallMinusAwake() {
        var prev = D.Liveness()
        prev.lastWall = 100
        prev.lastUptime = 50
        XCTAssertEqual(D.suspended(prev: prev, wall: 220, uptime: 60), 110)
        XCTAssertEqual(D.suspended(prev: D.Liveness(), wall: 220, uptime: 60), 0)
    }

    func testParseSampleSumsPeersAndTakesNewestHandshake() {
        let uapi = """
        public_key=aa
        rx_bytes=100
        tx_bytes=50
        last_handshake_time_sec=1000
        public_key=bb
        rx_bytes=20
        tx_bytes=5
        last_handshake_time_sec=1900
        """
        let s = D.parseSample(uapi: uapi, nowEpoch: 2000)
        XCTAssertEqual(s.rx, 120)
        XCTAssertEqual(s.tx, 55)
        XCTAssertEqual(s.handshakeAge, 100)
        XCTAssertNil(D.parseSample(uapi: "rx_bytes=1\nlast_handshake_time_sec=0", nowEpoch: 2000).handshakeAge)
    }

    // MARK: - MR-1623 probe

    private typealias P = DeadTunnelProbe

    private func reply(_ json: String) throws -> HeartbeatResult {
        try JSONDecoder().decode(HeartbeatResult.self, from: Data(json.utf8))
    }

    /// The probe's reply as the provider carries it (review MEDIUM-2): the
    /// beat's state decides it (`actOnHeartbeat` reports `.acted(action)`, or
    /// `.settled` for nil), then the dead tunnel's answer.
    private func probeAnswer(_ json: String, state: inout TunnelHeartbeatState) throws -> P.Answer {
        let r = try reply(json)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let action = state.decide(r, keyId: "k1", multiHop: false, startedAt: start,
                                  now: start.addingTimeInterval(40), sharedLastOk: start.addingTimeInterval(30))
        let handling: P.Handling = action.map { P.Handling.acted($0) } ?? P.Handling.settled
        return P.answer(reply: r, handling: handling)
    }

    private let deadVerdicts: [D.Verdict] = [.unanswered, .stalled, .neverHandshook]
    private let allAnswers: [P.Answer] = [.noReply, .stale, .keyLive(nodeOffline: false), .keyLive(nodeOffline: true),
                                          .leftToHost, .ended]

    func testTheProbeAnswerIsWhatTheBeatsPathDid() throws {
        var state = TunnelHeartbeatState()
        XCTAssertEqual(try probeAnswer(#"{"valid":true,"serverOnline":true,"reason":"ok"}"#, state: &state),
                       .keyLive(nodeOffline: false))
        state = TunnelHeartbeatState()
        XCTAssertEqual(try probeAnswer(#"{"valid":true,"serverOnline":false,"reason":"server_offline"}"#, state: &state),
                       .keyLive(nodeOffline: true))
        state = TunnelHeartbeatState()
        XCTAssertEqual(try probeAnswer(#"{"valid":false,"reason":"reaped"}"#, state: &state), .leftToHost)
        // The key is settled now: a second reply about it is the host's already.
        XCTAssertEqual(try probeAnswer(#"{"valid":false,"reason":"reaped"}"#, state: &state), .leftToHost)
        state = TunnelHeartbeatState()
        XCTAssertEqual(try probeAnswer(#"{"valid":false,"reason":"evicted"}"#, state: &state), .ended)
        // A reply dropped under the lock (cancelled, or another key) is stale.
        XCTAssertEqual(P.answer(reply: try reply(#"{"valid":false,"reason":"revoked"}"#), handling: .dropped), .stale)
    }

    /// No usable reply changes nothing: the verdict's own outcome, as before.
    func testProbeFailsOpenOnAnythingUnclear() {
        XCTAssertEqual(P.answer(reply: nil, handling: nil), P.Answer.noReply)
        XCTAssertEqual(P.answer(reply: nil, handling: .settled), P.Answer.noReply)
        XCTAssertEqual(P.decision(verdict: .unanswered, answer: .noReply, answeredThroughTunnel: false), .redialOnly)
        XCTAssertEqual(P.decision(verdict: .stalled, answer: .noReply, answeredThroughTunnel: false),
                       .charge(.diedAfterHandshake))
        XCTAssertEqual(P.decision(verdict: .neverHandshook, answer: .noReply, answeredThroughTunnel: false),
                       .charge(.neverEstablished))
    }

    func testOnlyHardEvidenceChargesTheBreaker() {
        XCTAssertEqual(P.decision(verdict: .stalled, answer: .keyLive(nodeOffline: false), answeredThroughTunnel: false),
                       .charge(.diedAfterHandshake))
        XCTAssertEqual(P.decision(verdict: .neverHandshook, answer: .keyLive(nodeOffline: false),
                                  answeredThroughTunnel: false), .charge(.neverEstablished))
        // The FAST rule re-dials but never spends the budget (handover, portal).
        XCTAssertEqual(P.decision(verdict: .unanswered, answer: .keyLive(nodeOffline: false),
                                  answeredThroughTunnel: false), .redialOnly)
        // A node-status flap cannot trip it either.
        XCTAssertEqual(P.decision(verdict: .stalled, answer: .keyLive(nodeOffline: true), answeredThroughTunnel: false),
                       .redialOnly)
    }

    /// Review MEDIUM-2: an ending is charged by the beat's path (its one
    /// `revoked` charge), never by the dead-tunnel decision, whatever it hears.
    func testTheDeadTunnelDecisionNeverChargesRevoked() {
        for verdict in deadVerdicts {
            for answer in allAnswers {
                for through in [false, true] {
                    XCTAssertNotEqual(P.decision(verdict: verdict, answer: answer, answeredThroughTunnel: through),
                                      .charge(.revoked), "\(verdict), \(answer), through the tunnel: \(through)")
                }
            }
            XCTAssertEqual(P.decision(verdict: verdict, answer: .ended, answeredThroughTunnel: false), .done)
            XCTAssertEqual(P.decision(verdict: verdict, answer: .stale, answeredThroughTunnel: false), .done)
        }
    }

    /// Review MEDIUM-2: a reaped key (or a drained server) is the host's to
    /// rebuild (or move) in place. The FAST rule leaves the tunnel to it; the
    /// 180 s backstop still charges as it did before MR-1622.
    func testAReapedKeyLeavesTheTunnelToTheHostsRebuild() throws {
        var state = TunnelHeartbeatState()
        let answer = try probeAnswer(#"{"valid":false,"serverOnline":true,"reason":"reaped"}"#, state: &state)
        XCTAssertEqual(answer, .leftToHost)
        XCTAssertEqual(P.decision(verdict: .unanswered, answer: answer, answeredThroughTunnel: false), .keepWatching)
        XCTAssertEqual(P.decision(verdict: .stalled, answer: answer, answeredThroughTunnel: false),
                       .charge(.diedAfterHandshake))
        XCTAssertEqual(P.decision(verdict: .neverHandshook, answer: answer, answeredThroughTunnel: false),
                       .charge(.neverEstablished))
        state = TunnelHeartbeatState()
        XCTAssertEqual(try probeAnswer(#"{"valid":false,"serverOnline":false,"reason":"server_offline"}"#, state: &state),
                       .leftToHost)
    }

    /// Review NOTE: outside the tunnel (this head) a live key proves the key,
    /// not the data plane, so the FAST rule still re-dials. Through the tunnel
    /// (#621's transport) any answer proves the data plane carries traffic.
    func testALiveKeyStopsARedialOnlyWhenTheAnswerRodeTheTunnel() {
        XCTAssertEqual(P.decision(verdict: .unanswered, answer: .keyLive(nodeOffline: false), answeredThroughTunnel: false),
                       .redialOnly)
        XCTAssertEqual(P.decision(verdict: .unanswered, answer: .keyLive(nodeOffline: false), answeredThroughTunnel: true),
                       .keepWatching)
        XCTAssertEqual(P.decision(verdict: .stalled, answer: .keyLive(nodeOffline: true), answeredThroughTunnel: true),
                       .keepWatching)
        XCTAssertEqual(P.decision(verdict: .unanswered, answer: .noReply, answeredThroughTunnel: true), .redialOnly)
    }

    // MARK: - Path changes and deep sleep

    func testAHandoverNeverCountsAsUnanswered() {
        var state = D.Liveness()
        var up: TimeInterval = 1000
        var wall: TimeInterval = 1_700_000_000
        var verdicts: [D.Verdict] = []
        // wg-go resends a 148-byte handshake every 5 s: tx grows, rx is flat.
        for i in 0..<8 {
            up += D.checkInterval; wall += D.checkInterval
            let (n, v) = D.assess(prev: state,
                                  sample: D.Sample(rx: 100, tx: Int64(100 + i * 296), handshakeAge: 30),
                                  now: up, wall: wall,
                                  pathStableFor: 5) // path changed 5 s ago, every tick
            state = n; verdicts.append(v)
        }
        XCTAssertFalse(verdicts.contains(.unanswered))
    }

    func testAStablePathStillFiresTheFastRule() {
        var state = D.Liveness()
        var up: TimeInterval = 1000
        var wall: TimeInterval = 1_700_000_000
        var last = D.Verdict.alive
        for i in 0..<5 {
            up += D.checkInterval; wall += D.checkInterval
            let (n, v) = D.assess(prev: state,
                                  sample: D.Sample(rx: 100, tx: Int64(100 + i * 5000), handshakeAge: 30),
                                  now: up, wall: wall, pathStableFor: 600)
            state = n; last = v
        }
        XCTAssertEqual(last, .unanswered)
    }

    func testStaleHandshakeRightAfterASleepIsHeldForTwoTicks() {
        // Slept 10 minutes: the handshake is 600 s old only because the CPU was off.
        let v = run([(100, 100, 30), (100, 100, 600), (100, 100, 601), (100, 100, 602), (100, 100, 603)],
                    sleepBefore: [1: 600])
        XCTAssertEqual(v[1], .skippedAfterSuspend)
        XCTAssertEqual(v[2], .alive)       // held
        XCTAssertEqual(v[3], .stalled)     // still stale after the hold: now believed
    }

    func testAFreshHandshakeAfterASleepIsAlive() {
        let v = run([(100, 100, 30), (100, 100, 600), (300, 200, 4), (300, 200, 14)], sleepBefore: [1: 600])
        XCTAssertEqual(v, [.alive, .skippedAfterSuspend, .alive, .alive])
    }

    func testIdleTunnelIsNotBusyAndTrafficIs() {
        var state = D.Liveness()
        (state, _) = D.assess(prev: state, sample: D.Sample(rx: 1, tx: 1, handshakeAge: 5), now: 1010, wall: 10)
        (state, _) = D.assess(prev: state, sample: D.Sample(rx: 1, tx: 33, handshakeAge: 15), now: 1020, wall: 20)
        XCTAssertFalse(state.busy)
        (state, _) = D.assess(prev: state, sample: D.Sample(rx: 900, tx: 800, handshakeAge: 25), now: 1030, wall: 30)
        XCTAssertTrue(state.busy)
    }

    func testProbeReasonsAreShortLabels() {
        XCTAssertEqual(P.reason(for: .keyLive(nodeOffline: true)), "server offline")
        // An ending says its own sentence through the hand-off.
        for answer in allAnswers where answer != .keyLive(nodeOffline: true) {
            XCTAssertNil(P.reason(for: answer), "\(answer)")
        }
        XCTAssertLessThanOrEqual(P.timeout, 5)
    }

    // MARK: - Review HIGH-1: an idle tunnel is read every 30 s

    /// An idle, healthy wg-go peer as it really behaves. A 32-byte keepalive
    /// goes out 25 s after the last send, and the peer never answers it. The
    /// send that finds the keypair 120 s old is a handshake initiation (148 B)
    /// instead, answered by a response (92 B, rx) and confirmed by a keepalive
    /// (32 B). `phase` is where the first keepalive period starts.
    private struct IdlePeer {
        struct Event {
            let at: TimeInterval
            let rx: Int64
            let tx: Int64
            let handshake: Bool
        }

        private(set) var events: [Event] = []

        init(phase: TimeInterval, until horizon: TimeInterval) {
            var lastSend = phase
            var keypairAt = phase
            while true {
                let t = lastSend + TimeInterval(D.keepaliveSeconds)
                if t >= horizon { break }
                if t - keypairAt >= 120 {
                    events.append(Event(at: t, rx: 0, tx: 148, handshake: false))
                    events.append(Event(at: t + 0.1, rx: 92, tx: 32, handshake: true))
                    keypairAt = t + 0.1
                    lastSend = t + 0.1
                } else {
                    events.append(Event(at: t, rx: 0, tx: D.keepaliveWireBytes, handshake: false))
                    lastSend = t
                }
            }
        }
    }

    /// Two hours of `IdlePeer` at each of 50 keepalive phases (0 to 24.5 s),
    /// read on the 10 s ticks `reads` picks. Returns every dead verdict.
    private func deadVerdictsOfAnIdlePeer(reads: (Int, D.Liveness) -> Bool) -> [String] {
        let horizon: TimeInterval = 2 * 60 * 60
        var found: [String] = []
        for p in 0..<50 {
            let phase = TimeInterval(p) * 0.5
            let events = IdlePeer(phase: phase, until: horizon).events
            var next = 0
            var rx: Int64 = 0
            var tx: Int64 = 0
            var handshakeAt = phase
            var state = D.Liveness()
            var tick = 0
            while true {
                tick += 1
                let t = TimeInterval(tick) * D.checkInterval
                if t >= horizon { break }
                while next < events.count, events[next].at <= t {
                    rx += events[next].rx
                    tx += events[next].tx
                    if events[next].handshake { handshakeAt = events[next].at }
                    next += 1
                }
                guard reads(tick, state) else { continue }
                let (n, verdict) = D.assess(prev: state,
                                            sample: D.Sample(rx: rx, tx: tx, handshakeAge: t - handshakeAt),
                                            now: 1000 + t, wall: 1_700_000_000 + t)
                state = n
                if verdict.isDead { found.append("phase \(phase) s, t \(Int(t)) s: \(verdict)") }
            }
        }
        return found
    }

    /// Read every 30 s, as the provider reads an idle tunnel: rx stays flat,
    /// tx grows by 32 or 64 bytes (two keepalives fit in one window in five).
    /// A healthy peer is never judged dead.
    func testAnIdleHealthyTunnelReadEveryThirtySecondsIsNeverDead() {
        let dead = deadVerdictsOfAnIdlePeer { tick, _ in tick % 3 == 0 }
        XCTAssertTrue(dead.isEmpty, "\(dead.count) false dead verdicts in 2 h x 50 phases, first: \(dead.prefix(3))")
    }

    /// The same peer at the provider's own cadence (`startHeartbeat`): a 10 s
    /// tick, and an idle tunnel read only on every third tick once it has a
    /// baseline. A reading that looks busy brings the next one 10 s closer.
    func testAnIdleHealthyTunnelAtTheProvidersCadenceIsNeverDead() {
        let dead = deadVerdictsOfAnIdlePeer { tick, state in state.busy || tick % 3 == 0 || state.rx < 0 }
        XCTAssertTrue(dead.isEmpty, "\(dead.count) false dead verdicts in 2 h x 50 phases, first: \(dead.prefix(3))")
    }
}
