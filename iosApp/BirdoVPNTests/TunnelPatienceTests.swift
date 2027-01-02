import XCTest

/// A dead tunnel while nobody knows whether iOS would dial it again
/// (`OnDemandMark.unsure`): it is never cancelled, and the server is asked in
/// place at growing intervals. Runs the extension's check on the rules the
/// extension itself compiles; the adapter, the network and the server are
/// stand-ins.
final class TunnelPatienceTests: XCTestCase {

    /// One session. It works until the server falls silent.
    private struct Session {
        /// Whether the server answers in this second.
        var serverAnswers: (Int) -> Bool
        /// The mark, as the extension reads it in this second.
        var mark: (Int) -> OnDemandMark = { _ in .unsure }
        /// What the server says about the key of a dead tunnel.
        var answer = DeadTunnelProbe.Answer.noReply
        /// When the phone changes from one network to another.
        var networkChanges: [Int] = []
        /// The server shakes hands and carries nothing from this second on.
        var emptyFrom = Int.max

        struct Course {
            /// When the server was asked in place, nobody waiting for it.
            var asked: [Int] = []
            /// When the extension cancelled the tunnel.
            var cancelledAt: Int?
        }

        func run(for seconds: Int) -> Course {
            var course = Course()
            var liveness = DeadTunnelDetector.Liveness(), clock = HandshakeClock(), retries = TunnelRetryBudget()
            clock.network(up: true, now: 0)
            var handshake: Int?, rx: Int64 = 0, tx: Int64 = 0
            /// The attempts of `TunnelRetry.run`, which the check does wait for.
            var waitsUntil = 0
            for t in 0...seconds {
                let now = TimeInterval(t)
                tx += 2000
                if serverAnswers(t) {
                    if handshake.map({ t - $0 >= 120 }) ?? true { handshake = t }
                    if t < emptyFrom { rx += 2000 }
                }
                guard t > 60, t % 10 == 0, t > waitsUntil else { continue }
                let sample = DeadTunnelDetector.Sample(rx: rx, tx: tx, handshakeAge: handshake.map { TimeInterval(t - $0) })
                if handshake != nil { clock.handshakeSeen(now: now) }
                let changed = networkChanges.last { $0 <= t } ?? 0
                let (next, verdict) = DeadTunnelDetector.assess(
                    prev: liveness, sample: sample, now: now, wall: now, pathStableFor: TimeInterval(t - changed))
                liveness = next
                let mark = self.mark(t)
                switch verdict {
                case .alive:
                    retries.read(received: rx, now: now)
                    continue
                case .skippedAfterSuspend:
                    continue
                case .neverHandshook:
                    if retries.patience.isAsking, mark == .unsure { break }
                    guard DeadTunnelDetector.neverHandshookIsDead(
                        startedFor: now, onlineWithoutHandshake: clock.onlineWithoutHandshake(now: now)) else { continue }
                case .unanswered, .stalled:
                    break
                }
                if mark == .unsure, !retries.patience.isDue(now: now, pathStableFor: TimeInterval(t - changed)) { continue }
                let decision = DeadTunnelProbe.decision(verdict: verdict, answer: answer)
                if TunnelRetry.neverCancels(mark: mark, decision: decision) {
                    course.asked.append(t)
                    retries.asked(now: now)
                    liveness = .init()
                    (handshake, rx, tx) = (nil, 0, 0)
                    continue
                }
                if TunnelRetry.applies(onDemandArmed: mark == .armed, answer: answer, decision: decision), retries.admit(now: now) {
                    guard let back = (t...(t + 120)).first(where: serverAnswers) else {
                        course.cancelledAt = t + 120
                        return course
                    }
                    retries.ended(.answered, now: TimeInterval(back))
                    waitsUntil = back
                    liveness = .init()
                    (handshake, rx, tx) = (nil, 0, 0)
                    continue
                }
                if decision == .keepWatching {
                    liveness.unansweredSince = nil
                    continue
                }
                course.cancelledAt = t
                return course
            }
            return course
        }
    }

    // MARK: - The tunnel stays

    private let hour = 3600

    /// Silent for good after ten minutes. Without a reading of the rule the
    /// tunnel is still there hours later, and asked again and again.
    func testASilentServerNeverEndsATunnelWhoseRuleNobodyKnows() throws {
        let course = Session(serverAnswers: { $0 < 600 }).run(for: 6 * hour)
        XCTAssertNil(course.cancelledAt)
        XCTAssertEqual(course.asked.first, 630, "as soon as it is dead")
        XCTAssertGreaterThan(try XCTUnwrap(course.asked.last), 6 * hour - 400, "asked until the end")
    }

    /// With the rule known, nothing is different from a tunnel that was never
    /// unsure: a re-dial at once with one, two minutes of asking without.
    func testWithAKnownRuleNothingChanges() {
        let armed = Session(serverAnswers: { $0 < 600 }, mark: { _ in .armed }).run(for: hour)
        XCTAssertEqual(armed.cancelledAt, 630)
        XCTAssertEqual(armed.asked, [])
        let disarmed = Session(serverAnswers: { $0 < 600 }, mark: { _ in .disarmed }).run(for: hour)
        XCTAssertEqual(disarmed.cancelledAt, 750)
        XCTAssertEqual(disarmed.asked, [])
    }

    /// Switched on outside the app while the server is away: the first three
    /// minutes belong to WireGuard's own attempts, and after them it stays too.
    func testATunnelThatWasNeverAnsweredStaysToo() {
        let course = Session(serverAnswers: { _ in false }).run(for: hour)
        XCTAssertNil(course.cancelledAt)
        XCTAssertEqual(course.asked.first, 190)
        XCTAssertEqual(Session(serverAnswers: { _ in false }, mark: { _ in .armed }).run(for: hour).cancelledAt, 190)
    }

    /// The server has released the key, or its node is down: still no cancel.
    func testWhateverTheServerSaysOfTheKeyTheTunnelStays() {
        for answer in [DeadTunnelProbe.Answer.noReply, .keyLive(nodeOffline: false), .keyLive(nodeOffline: true), .leftToHost] {
            for from in [0, 600] {
                let course = Session(serverAnswers: { $0 < from }, answer: answer).run(for: 2 * hour)
                XCTAssertNil(course.cancelledAt, "\(answer), silent from \(from) s")
            }
        }
    }

    /// The server is back: traffic again, and no further attempt.
    func testAServerThatComesBackCarriesTheTunnelOn() {
        for back in [640, 900, 1500, 5000] {
            let course = Session(serverAnswers: { $0 < 600 || $0 >= back }).run(for: 2 * hour)
            XCTAssertNil(course.cancelledAt)
            XCTAssertTrue(course.asked.allSatisfy { $0 <= back + 10 }, "back at \(back) s, asked at \(course.asked)")
        }
    }

    /// The app has read the rule meanwhile: from then on its word counts.
    func testTheAppsReadingEndsTheWaiting() {
        for known in [OnDemandMark.armed, .disarmed] {
            let course = Session(serverAnswers: { $0 < 600 }, mark: { $0 < 1000 ? .unsure : known }).run(for: hour)
            XCTAssertEqual(course.cancelledAt, 1000, "\(known)")
        }
    }

    /// Only a dead tunnel is asked: neither a decision to wait for the app nor
    /// one that ends nothing.
    func testWhatIsAskedInPlace() {
        for mark in OnDemandMark.allCases {
            for decision in [DeadTunnelProbe.Decision.redialOnly, .charge(.diedAfterHandshake), .charge(.neverEstablished)] {
                XCTAssertEqual(TunnelRetry.neverCancels(mark: mark, decision: decision), mark == .unsure, "\(mark), \(decision)")
            }
            for decision in [DeadTunnelProbe.Decision.keepWatching, .done] {
                XCTAssertFalse(TunnelRetry.neverCancels(mark: mark, decision: decision), "\(mark), \(decision)")
            }
        }
    }

    // MARK: - The pauses

    /// The attempts in `seconds` from the first at 1000 on, looked for every second.
    private func attempts(in seconds: Int, networkChangeAt change: Int? = nil) -> [Int] {
        var patience = TunnelPatience()
        var at: [Int] = []
        for t in 0...seconds {
            let now = 1000 + TimeInterval(t)
            let stable = change.map { t >= $0 ? TimeInterval(t - $0) : now } ?? now
            guard patience.isDue(now: now, pathStableFor: stable) else { continue }
            patience.asked(now: now)
            at.append(t)
        }
        return at
    }

    /// Three rounds as without a rule, then one a minute, and one every five
    /// minutes once ten have passed. That goes on for as long as it takes.
    func testThePausesGrow() {
        XCTAssertEqual(attempts(in: 1800), [0, 10, 30, 60, 120, 130, 150, 180, 240, 250, 270, 300,
                                            360, 420, 480, 540, 840, 1140, 1440, 1740])
        XCTAssertEqual(attempts(in: 24 * hour).count, 16 + (24 * hour - 540) / 300)
    }

    /// Another network: at the next look, once, and the pauses go on from there.
    func testAnotherNetworkIsTriedAtOnce() {
        XCTAssertEqual(attempts(in: 1800, networkChangeAt: 900), [0, 10, 30, 60, 120, 130, 150, 180, 240, 250, 270, 300,
                                                                  360, 420, 480, 540, 840, 901, 1201, 1501])
        // The same in a session, where the extension looks every 10 s.
        let session = Session(serverAnswers: { $0 < 600 }, networkChanges: [2004]).run(for: 2100)
        XCTAssertEqual(session.asked.filter { $0 > 1980 }, [2010])
    }

    func testAnUnknownNetworkStateIsNoChange() {
        var patience = TunnelPatience()
        patience.asked(now: 1000)
        XCTAssertFalse(patience.isDue(now: 1005, pathStableFor: 0))
    }

    /// The device's clock was set back: no pause is measured over it.
    func testAClockSetBackDoesNotStopTheAttempts() {
        var patience = TunnelPatience()
        patience.asked(now: 90_000)
        XCTAssertTrue(patience.isDue(now: 1000, pathStableFor: 500))
        patience.asked(now: 1000)
        XCTAssertFalse(patience.isDue(now: 1005, pathStableFor: 500))
        XCTAssertTrue(patience.isDue(now: 1020, pathStableFor: 500))
        // The long pauses come all the same, counted from the new time.
        for minute in 1...20 { patience.asked(now: 1000 + TimeInterval(minute) * 60) }
        XCTAssertFalse(patience.isDue(now: 2300, pathStableFor: 2000))
        XCTAssertTrue(patience.isDue(now: 2500, pathStableFor: 2000))
    }

    /// Data proves the tunnel, and the next silence is asked quickly again. An
    /// answer without data is not enough: the pauses go on growing.
    func testOnlyDataMakesThePausesShortAgain() {
        func afterwards(_ readings: [(TimeInterval, Int64)]) -> TunnelPatience {
            var budget = TunnelRetryBudget()
            for attempt in 0..<20 { budget.asked(now: 1000 + TimeInterval(attempt) * 100) }
            for (after, received) in readings { budget.read(received: received, now: 2900 + after) }
            return budget.patience
        }
        XCTAssertTrue(afterwards([]).isAsking)
        XCTAssertTrue(afterwards([(5, 92), (40, 92), (70, 92)]).isAsking, "it shakes hands and carries nothing")
        XCTAssertTrue(afterwards([(5, 92), (15, 9000), (25, 9000)]).isAsking, "data of the first seconds")
        XCTAssertEqual(afterwards([(5, 92), (40, 9000), (50, 9100)]), TunnelPatience(), "as if nothing had been asked")
    }

    /// An attempt starts the proof anew: bytes from before it prove nothing.
    func testTheAnswerToTheLastAttemptIsTheOneThatIsProven() {
        var budget = TunnelRetryBudget()
        budget.asked(now: 1000)
        budget.read(received: 92, now: 1010)
        budget.read(received: 5000, now: 1045)
        budget.asked(now: 1050)
        budget.read(received: 9000, now: 1060)
        XCTAssertTrue(budget.patience.isAsking)
    }

    /// A server that shakes hands and carries nothing: asked at the same
    /// pauses, never more often, and never cancelled.
    func testAServerThatCarriesNothingIsNotAskedWithoutAPause() {
        let course = Session(serverAnswers: { _ in true }, emptyFrom: 600).run(for: 3 * hour)
        XCTAssertNil(course.cancelledAt)
        let late = course.asked.filter { $0 > 1300 }
        XCTAssertGreaterThan(late.count, 10)
        for (one, next) in zip(late, late.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next - one, Int(TunnelPatience.seldom), "asked at \(one) and at \(next)")
        }
    }

    // MARK: - Where it is wired

    private let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// The provider without its comments (SwiftSourceScan), LF only.
    private func providerCode() throws -> String {
        let text = try String(contentsOf: iosRoot.appendingPathComponent("PacketTunnel/PacketTunnelProvider.swift"), encoding: .utf8)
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

    /// The check asks these rules, in this order, and leaves before anything
    /// that charges the breaker or cancels the tunnel.
    func testTheExtensionAsksInPlaceAndLeaves() throws {
        let live = slice(try providerCode(), from: "private func checkDataPlaneLiveness(", to: "\n    }\n")
        assertInOrder(["case .neverHandshook:",
                       "if retries.patience.isAsking, TunnelBreakerStore.shared.onDemandMark == .unsure { break }",
                       "guard DeadTunnelDetector.neverHandshookIsDead(",
                       "let mark = TunnelBreakerStore.shared.onDemandMark",
                       "if mark == .unsure, !retries.patience.isDue(now: Date().timeIntervalSince1970,",
                       "pathStableFor: pathStableFor()) { return }",
                       "await probeDeadKey(",
                       "DeadTunnelProbe.decision(verdict: verdict, answer: answer)",
                       "if TunnelRetry.neverCancels(mark: mark, decision: decision) {",
                       "if await askServerOnce() {",
                       "retries.asked(now: Date().timeIntervalSince1970)",
                       "liveness = DeadTunnelDetector.Liveness()",
                       "return\n        }\n",
                       "if TunnelRetry.applies(",
                       "recordFailure(reason)",
                       "handleDataPlaneFailure(kind",
                       "endTunnel(stopped)"], in: live)
    }

    /// An attempt is the one that TunnelRetryTests checks for leaving the tunnel up.
    func testAnAttemptSetsThePeersAnewAndNothingElse() throws {
        let once = slice(try providerCode(), from: "private func askServerOnce() async -> Bool {", to: "\n    }\n")
        XCTAssertTrue(once.contains("adapter.redialPeers { continuation.resume(returning: $0) }"))
        for word in ["cancelTunnelWithError", "endTunnel", "adapter.stop", "adapter.update", "handleDataPlaneFailure", "stopHeartbeat"] {
            XCTAssertFalse(once.contains(word), "an attempt ends something: \(word)")
        }
    }

    /// The adapter gave up resuming: no cancel while nobody knows the rule, and
    /// the failure is dealt with once the app has read it. A tunnel that runs
    /// again owes nothing.
    func testATunnelThatCannotResumeStaysToo() throws {
        let provider = try providerCode()
        assertInOrder(["resumeGaveUp = TunnelBreakerStore.shared.onDemandMark == .unsure",
                       "guard !resumeGaveUp else {", "return\n        }\n",
                       "self?.handleDataPlaneFailure(.diedAfterHandshake"],
                      in: slice(provider, from: "private func handleResumeExhausted() {", to: "\n    }\n"))
        let live = slice(provider, from: "private func checkDataPlaneLiveness(", to: "\n    }\n")
        assertInOrder(["guard let uapi = await runtimeConfiguration() else {",
                       "if resumeGaveUp, pathStableFor() > 0, TunnelBreakerStore.shared.onDemandMark != .unsure {",
                       "handleResumeExhausted()", "return\n        }\n",
                       "resumeGaveUp = false", "DeadTunnelDetector.parseSample("], in: live)
        assertInOrder(["resumeGaveUp = false", "adapter.start(tunnelConfiguration:"],
                      in: slice(provider, from: "override func startTunnel(", to: "\n    }\n"))
    }
}
