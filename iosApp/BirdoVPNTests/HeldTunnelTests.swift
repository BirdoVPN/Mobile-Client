import XCTest

/// A tunnel the breaker holds is still a running WireGuard, and it is taken
/// back once it has carried traffic again (`HeldTunnel`, TunnelCircuitBreaker.swift).
///
/// The decision runs here against a stand-in for WireGuard, the server and the
/// stored trip. The provider and the app cannot be compiled into this bundle,
/// so the places where they ask it are pinned at the end.
final class HeldTunnelTests: XCTestCase {

    // MARK: - A held session

    /// What the app does with the trip when it runs.
    private enum App: Equatable {
        /// No trip is stored.
        case hasNothingToDo
        case leavesTheTunnelAlone
        case stopsTheTunnelAndSaysSo
    }

    /// What comes of a check-in. It goes out beside the tunnel, so it reaches
    /// the server whenever there is a network, also from a dead tunnel.
    private enum CheckIn {
        case accepted
        /// The sign-in has run out.
        case refused
        /// The network lets the tunnel through and not the check-in.
        case lost
        /// The server has ended this session.
        case ended
    }

    /// The provider's part, one look every 10 s, and the world around it.
    private final class Phone {
        /// The server can be reached: WireGuard gets its handshakes.
        var isReachable = false
        /// What is sent through the tunnel comes back.
        var carriesData = true
        /// Apps use the network all the time. Otherwise there is only WireGuard's keepalive.
        var isBusy = true
        /// No network at all: WireGuard is off.
        var isOffline = false {
            didSet { if oldValue, !isOffline { handshakeAt = nil; received = 0; sent = 0 } }
        }
        var checkIn = CheckIn.accepted
        /// The phone's own time, which WireGuard writes its handshakes with.
        var time: TimeInterval

        let trip: TunnelBreakerRecord
        let latch = TunnelChargeLatch()
        private(set) var stored: TunnelBreakerRecord?
        private(set) var checkIns = 0
        private(set) var answeredCheckIns = 0
        private(set) var timesTakenBack = 0
        private var held: HeldTunnel?
        private var isWatching = true
        private var handshakeAt: TimeInterval?
        private var secondsSinceHandshake: TimeInterval = .infinity
        private var received: Int64 = 0
        private var sent: Int64 = 0
        private var keyIsSettled = false

        /// Tripped as the breaker trips: the last charge of the budget.
        init(_ kind: TunnelFailureKind, isWatched: Bool = true) {
            let start: TimeInterval = 1_770_000_000
            var record: TunnelBreakerRecord?
            for _ in 0..<TunnelCircuitBreaker.redialBudget(for: kind) {
                record = TunnelCircuitBreaker.recordFailure(kind, nodeId: "de1.birdo.app",
                                                            now: Date(timeIntervalSince1970: start), into: record)
            }
            time = start
            trip = record!
            stored = record
            _ = latch.claim()
            // A tunnel that had worked was judged dead with its old handshake.
            if kind != .neverEstablished {
                handshakeAt = time - 200
                received = 5_000
            }
            held = HeldTunnel(handshake: HeldTunnel.handshake(in: report()), isWatched: isWatched)
        }

        func look(times: Int = 1) {
            for _ in 0..<times {
                worldGoesOn()
                guard isWatching, held != nil else { continue }
                switch held!.look(isOffline ? nil : report(), keyIsSettled: keyIsSettled) {
                case .wait:
                    break
                case .checkIn:
                    checkIns += 1
                    guard !isOffline, checkIn != .lost else { break }
                    answeredCheckIns += 1
                    if checkIn == .ended { keyIsSettled = true }
                case .recovered:
                    XCTAssertEqual(stored, trip)
                    stored = nil
                    latch.reset()
                    held = nil
                    timesTakenBack += 1
                case .over:
                    isWatching = false
                }
            }
        }

        /// The app runs now: it reads the trip and asks the tunnel.
        func openTheApp() -> App {
            guard let stored else { return .hasNothingToDo }
            guard TunnelQuestion.isDue(stored, tunnelIsUp: true, silent: nil, actedOn: nil) else {
                XCTFail("the app does not ask")
                return .stopsTheTunnelAndSaysSo
            }
            let reply = TunnelQuestion.reply(held?.answers(isOffline ? nil : report()) ?? false)
            return TunnelQuestion.isYes(reply) ? .leavesTheTunnelAlone : .stopsTheTunnelAndSaysSo
        }

        /// WireGuard completes a handshake between two looks.
        func handshakeNow() {
            handshakeAt = time
            received += 92
            secondsSinceHandshake = 0
        }

        private func worldGoesOn() {
            time += 10
            secondsSinceHandshake += 10
            guard !isOffline else { return }
            let isHandshakeDue = handshakeAt == nil || secondsSinceHandshake >= 120
            // Unanswered, a handshake is tried again every 5 s.
            sent += isHandshakeDue ? 296 : 32
            if isBusy { sent += 2_000 }
            guard isReachable else { return }
            if isHandshakeDue { handshakeNow() }
            if carriesData, isBusy { received += 1_000 }
        }

        private func report() -> String {
            let seconds = handshakeAt.map { Int64($0) } ?? 0
            return "private_key=x\npublic_key=y\nlast_handshake_time_sec=\(seconds)\n"
                + "last_handshake_time_nsec=\(handshakeAt == nil ? 0 : 5)\n"
                + "tx_bytes=\(sent)\nrx_bytes=\(received)\npersistent_keepalive_interval=25\nerrno=0\n"
        }
    }

    // MARK: - The network comes back

    /// Dead, then alive: a check-in goes out first, and after 30 s with
    /// traffic the trip is over, the session has its one charge back, and the
    /// app finds nothing to act on.
    func testATunnelThatWorksAgainIsTakenBack() {
        for kind in [TunnelFailureKind.neverEstablished, .diedAfterHandshake] {
            let phone = Phone(kind)
            phone.look(times: 30)
            XCTAssertEqual(phone.checkIns, 0, "a check-in into a dead tunnel")
            XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo)

            phone.isReachable = true
            phone.look()
            XCTAssertEqual(phone.checkIns, 1, "the first check-in comes before anything else")
            phone.look(times: 2)
            XCTAssertEqual(phone.stored, phone.trip, "20 s are too short a proof")
            XCTAssertFalse(phone.latch.claim(), "the charge came back too early")
            phone.look()
            XCTAssertNil(phone.stored, "\(kind): the trip is still stored")
            XCTAssertEqual(phone.timesTakenBack, 1)
            XCTAssertEqual(phone.openTheApp(), .hasNothingToDo)
            XCTAssertTrue(phone.latch.claim(), "a later failure of this session must be charged")
        }
    }

    /// Nobody uses the phone, so there is no data and no proof. The tunnel
    /// stays on trial for the whole night, the app that is opened leaves it
    /// alone, and the first 30 s of use take it back.
    func testAnIdleTunnelStaysOnTrialUntilItIsUsed() {
        let phone = Phone(.neverEstablished)
        phone.isBusy = false
        phone.isReachable = true
        for look in 0..<(6 * 60 * 8) {
            phone.look()
            XCTAssertEqual(phone.openTheApp(), .leavesTheTunnelAlone, "look \(look): a tunnel that works fell silent")
        }
        XCTAssertEqual(phone.stored, phone.trip, "nothing but handshakes came, and the trip is gone")
        phone.isBusy = true
        phone.look(times: 3)
        XCTAssertNil(phone.stored)
    }

    /// The same phone, and the server goes away again: the next handshake gets
    /// no answer, and the tunnel is a held one like before.
    func testAnIdleTunnelThatDiesAgainFallsSilent() {
        let phone = Phone(.neverEstablished)
        phone.isBusy = false
        phone.isReachable = true
        phone.look(times: 30)
        XCTAssertEqual(phone.openTheApp(), .leavesTheTunnelAlone)
        phone.isReachable = false
        phone.look(times: 12 + HeldTunnel.quietLooks)
        XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo)
        XCTAssertEqual(phone.stored, phone.trip)
    }

    /// The data that arrives is the proof, whatever comes of the check-in: the
    /// sign-in has run out after hours, or the network lets no check-in through.
    func testATunnelIsTakenBackWithoutAGoodCheckIn() {
        for checkIn in [CheckIn.refused, .lost] {
            let phone = Phone(.diedAfterHandshake)
            phone.checkIn = checkIn
            phone.look(times: 6 * 60 * 8)
            phone.isReachable = true
            phone.look(times: 4)
            XCTAssertNil(phone.stored, "\(checkIn)")
        }
    }

    // MARK: - It does not come back

    /// The key is gone from the server's node: no handshake ever comes.
    func testAKeyTheNodeRemovedNeverComesBack() {
        let phone = Phone(.neverEstablished)
        phone.look(times: 6 * 60 * 4)
        XCTAssertEqual(phone.stored, phone.trip)
        XCTAssertEqual(phone.checkIns, 0)
        XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo)
    }

    /// The node still answers, and the server says in the first check-in that
    /// the session is over. The tunnel is not taken back however much it
    /// carries, and the app acts on the trip and says what the server said.
    func testASessionTheServerEndedIsNotTakenBack() {
        let phone = Phone(.diedAfterHandshake)
        phone.checkIn = .ended
        phone.look(times: 6 * 60 * 8)
        phone.isReachable = true
        phone.look(times: 60)
        XCTAssertEqual(phone.checkIns, 1)
        XCTAssertEqual(phone.stored, phone.trip)
        XCTAssertFalse(phone.latch.claim())
        XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo)
    }

    /// A session that was ended before the trip, or one that has nothing to
    /// check in with, is held and not watched.
    func testATunnelThatIsNotWatchedIsNeverTakenBack() {
        let phone = Phone(.revoked, isWatched: false)
        phone.isReachable = true
        phone.look(times: 60)
        XCTAssertEqual(phone.checkIns, 0)
        XCTAssertEqual(phone.stored, phone.trip)
        XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo)
    }

    /// One handshake comes, and then nothing. The trip was never cleared, so
    /// within 40 s the app stops the tunnel and says so.
    func testAHandshakeFollowedBySilenceLeavesTheTripAndTheNotice() {
        let phone = Phone(.neverEstablished)
        phone.isReachable = true
        phone.carriesData = false
        phone.look()
        XCTAssertEqual(phone.openTheApp(), .leavesTheTunnelAlone, "nobody knows yet")
        phone.look(times: HeldTunnel.quietLooks + 1)
        XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo)
        // A handshake every two minutes and never any traffic, for hours. The
        // server answers every check-in meanwhile, and that proves nothing.
        phone.look(times: 6 * 60 * 4)
        XCTAssertGreaterThan(phone.answeredCheckIns, 100)
        XCTAssertEqual(phone.stored, phone.trip)
        XCTAssertEqual(phone.timesTakenBack, 0)
        XCTAssertFalse(phone.latch.claim())
    }

    /// Handshakes and keepalives arrive in every look, as many as can, and
    /// never any data. One byte more in each look is data.
    func testHandshakesAndKeepalivesAreNoProof() {
        func recovers(receivingPerLook bytes: Int64, looks: Int) -> Bool {
            var held = HeldTunnel(handshake: nil, isWatched: true)
            for look in 0...looks {
                let step = held.look("last_handshake_time_sec=\(1_770_000_000 + look)\nlast_handshake_time_nsec=0\n"
                                     + "tx_bytes=\(look * 2_000)\nrx_bytes=\(Int64(look) * bytes)\n", keyIsSettled: false)
                if step == .recovered { return true }
            }
            return false
        }
        XCTAssertGreaterThanOrEqual(HeldTunnel.mostWithoutData, 3 * 92 + 148 + 32)
        XCTAssertFalse(recovers(receivingPerLook: HeldTunnel.mostWithoutData, looks: 1_000))
        XCTAssertTrue(recovers(receivingPerLook: HeldTunnel.mostWithoutData + 1, looks: HeldTunnel.goodLooks))
    }

    // MARK: - A network that comes and goes

    /// Ten times 20 s of network and a minute without: the trip stays as it
    /// was, nothing is charged, nothing is taken back, and the notice stays
    /// due after each of them. Then the network stays, and that counts once.
    func testTenShortFlapsChangeNothing() {
        let phone = Phone(.neverEstablished)
        for flap in 1...10 {
            phone.isReachable = true
            phone.handshakeNow()
            phone.look(times: 2)
            phone.isReachable = false
            phone.look(times: 6)
            XCTAssertEqual(phone.stored, phone.trip, "flap \(flap)")
            XCTAssertEqual(phone.timesTakenBack, 0, "flap \(flap)")
            XCTAssertFalse(phone.latch.claim(), "flap \(flap): the charge came back")
            XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo, "flap \(flap)")
        }
        phone.isReachable = true
        phone.handshakeNow()
        phone.look(times: 4)
        XCTAssertEqual(phone.timesTakenBack, 1)
        XCTAssertNil(phone.stored)
    }

    /// Offline, WireGuard is off, and it starts anew afterwards without a
    /// handshake. Neither is an answer; the first new handshake is.
    func testOfflineIsNoAnswer() {
        let phone = Phone(.diedAfterHandshake)
        phone.isOffline = true
        phone.look(times: 30)
        XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo)
        phone.isOffline = false
        phone.look(times: 3)
        XCTAssertEqual(phone.checkIns, 0)
        phone.isReachable = true
        phone.look(times: 4)
        XCTAssertNil(phone.stored)
    }

    /// The network goes during the trial: the trial is over, not won.
    func testATrialEndsWhenTheNetworkGoes() {
        let phone = Phone(.neverEstablished)
        phone.isReachable = true
        phone.look(times: 3)
        phone.isOffline = true
        phone.look()
        XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo)
        phone.isOffline = false
        phone.look()
        XCTAssertEqual(phone.stored, phone.trip, "the looks before the gap were counted")
    }

    // MARK: - The phone's time jumps

    /// The new handshake is stamped a day before the one the tunnel died with,
    /// or a day after it: it is another handshake either way. And a jump alone
    /// is none.
    func testTheClockMovedByADay() {
        for day in [-86_400.0, 86_400.0] {
            let phone = Phone(.diedAfterHandshake)
            phone.time += day
            phone.look(times: 12)
            XCTAssertEqual(phone.checkIns, 0, "the jump was taken for a handshake")
            XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo)
            phone.isReachable = true
            phone.look(times: 4)
            XCTAssertNil(phone.stored, "moved by \(day) s")
        }
    }

    // MARK: - The app runs in each phase

    func testTheAppOpenedInEachPhase() {
        let phone = Phone(.neverEstablished)
        phone.look(times: 3)
        XCTAssertEqual(phone.openTheApp(), .stopsTheTunnelAndSaysSo, "dead")
        phone.isReachable = true
        phone.handshakeNow()
        XCTAssertEqual(phone.openTheApp(), .leavesTheTunnelAlone, "a handshake the extension has not looked at yet")
        phone.look()
        XCTAssertEqual(phone.openTheApp(), .leavesTheTunnelAlone, "on trial")
        phone.look(times: 2)
        XCTAssertEqual(phone.openTheApp(), .leavesTheTunnelAlone, "still on trial")
        phone.look()
        XCTAssertEqual(phone.openTheApp(), .hasNothingToDo, "taken back")

        let again = Phone(.neverEstablished)
        again.isReachable = true
        again.look(times: 3)
        again.isReachable = false
        again.look(times: 3)
        XCTAssertEqual(again.openTheApp(), .stopsTheTunnelAndSaysSo, "silent again")
    }

    // MARK: - The parts

    func testTheHandshakeIsReadAsWireGuardWroteIt() {
        XCTAssertNil(HeldTunnel.handshake(in: ""))
        XCTAssertNil(HeldTunnel.handshake(in: "rx_bytes=7\nlast_handshake_time_sec=0\nlast_handshake_time_nsec=0\n"))
        let first = HeldTunnel.handshake(in: "last_handshake_time_sec=1770000000\nlast_handshake_time_nsec=0\n")
        XCTAssertNotNil(first)
        XCTAssertNotEqual(first, HeldTunnel.handshake(in: "last_handshake_time_sec=1770000000\nlast_handshake_time_nsec=1\n"),
                          "two handshakes in one second")
    }

    func testOnlyAPlainYesIsAYes() {
        XCTAssertTrue(TunnelQuestion.isYes(TunnelQuestion.reply(true)))
        XCTAssertFalse(TunnelQuestion.isYes(TunnelQuestion.reply(false)))
        for other in [nil, Data(), Data("yes".utf8), Data(#"{"ok":true}"#.utf8), Data(#"["answers"]"#.utf8)] as [Data?] {
            XCTAssertFalse(TunnelQuestion.isYes(other))
        }
    }

    func testTheAppAsksOnlyAboutATripWhileATunnelRuns() {
        let trip = Phone(.neverEstablished).trip
        let other = Phone(.diedAfterHandshake).trip
        let streak = TunnelCircuitBreaker.recordFailure(.diedAfterHandshake, nodeId: "de1.birdo.app",
                                                        now: Date(timeIntervalSince1970: 1_770_000_000), into: nil)
        XCTAssertTrue(TunnelQuestion.isDue(trip, tunnelIsUp: true, silent: nil, actedOn: nil))
        XCTAssertTrue(TunnelQuestion.isDue(trip, tunnelIsUp: true, silent: other, actedOn: other), "an answer about another trip")
        XCTAssertFalse(TunnelQuestion.isDue(streak, tunnelIsUp: true, silent: nil, actedOn: nil), "no trip")
        XCTAssertFalse(TunnelQuestion.isDue(trip, tunnelIsUp: false, silent: nil, actedOn: nil), "nothing runs")
        XCTAssertFalse(TunnelQuestion.isDue(trip, tunnelIsUp: nil, silent: nil, actedOn: nil), "not known yet")
        XCTAssertFalse(TunnelQuestion.isDue(trip, tunnelIsUp: true, silent: trip, actedOn: nil), "already answered")
        XCTAssertFalse(TunnelQuestion.isDue(trip, tunnelIsUp: true, silent: nil, actedOn: trip), "already acted on")
    }

    /// The app waits longer than a resume of WireGuard can take.
    func testTheAppWaitsOutAResume() {
        XCTAssertGreaterThan(TunnelQuestion.timeout,
                             TimeInterval(TunnelSettingsApply.defaultAttempts) * TunnelSettingsApply.defaultTimeout)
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

    /// A trip that holds the tunnel starts the watch, with what the heartbeat
    /// was sent with; a session the server ended is not watched.
    func testTheExtensionWatchesTheTunnelItHolds() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let failure = slice(provider, from: "private func handleDataPlaneFailure(", to: "\n    }\n")
        assertInOrder(["let credentials = heartbeatCredentials()", "stopHeartbeat()", "if store.onDemandMark.holdsTheTunnel {",
                       "watchHeldTunnel(after: store.record ?? record, handshake: handshake,",
                       "with: kind == .revoked ? nil : credentials)", "} else {", "endTunnel("], in: failure)
        // The handshake is the one the tunnel was judged dead with.
        let live = slice(provider, from: "private func checkDataPlaneLiveness(", to: "\n    }\n")
        XCTAssertTrue(live.contains("handleDataPlaneFailure(kind, error: stopped, handshake: HeldTunnel.handshake(in: uapi))"))

        let watch = slice(provider, from: "private func watchHeldTunnel(", to: "\n    }\n")
        assertInOrder(["_heldTunnel = HeldTunnel(handshake: handshake, isWatched: credentials != nil)",
                       "guard let credentials else { return }", "heartbeatTask = Task { [weak self] in",
                       "self.tunnelStartedAt == sessionStartedAt else { return }",
                       "switch self.lookAtHeldTunnel(uapi, keyId: credentials.keyId) {",
                       "case .checkIn:", "self.launchHeartbeat(beats, keyId: credentials.keyId",
                       "case .recovered:", "self.takeBackHeldTunnel(after: trip, with: credentials)", "return",
                       "case .over:", "return"], in: watch)
        // The tunnel and its routes stay as they are while nobody knows.
        let look = slice(provider, from: "private func lookAtHeldTunnel(", to: "\n    }\n")
        let back = slice(provider, from: "private func takeBackHeldTunnel(", to: "\n    }\n")
        for word in ["cancelTunnelWithError", "endTunnel", "adapter.stop", "adapter.update", "redialPeers",
                     "setTunnelNetworkSettings", "recordFailure", "chargeBreaker"] {
            XCTAssertFalse((watch + look + back).contains(word), "the watch does more than look: \(word)")
        }
        XCTAssertTrue(look.contains("keyIsSettled: _heartbeatState.settled && _heartbeatState.keyId == keyId)"))
    }

    /// Taken back: the trip is deleted, then the session has its charge back,
    /// then the usual checks run again.
    func testATunnelThatIsBackLosesItsTrip() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        assertInOrder(["TunnelBreakerStore.shared.clearHeldTrip(trip)", "chargeLatch.reset()",
                       "startHeartbeat(keyId: credentials.keyId"],
                      in: slice(provider, from: "private func takeBackHeldTunnel(", to: "\n    }\n"))
        let store = try code("iosApp/Services/TunnelBreakerStore.swift")
        assertInOrder(["lock.lock()", "guard record == trip else { return false }",
                       "delete(account: Self.recordAccount)", "return true"],
                      in: slice(store, from: "func clearHeldTrip(", to: "\n    }\n"))
    }

    /// Whatever stops the heartbeat ends the watch. That an answered check-in
    /// does not count is pinned beside the way it goes out
    /// (TunnelRouteContractGuardTests).
    func testTheWatchLivesInTheHeartbeatsPlace() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let stop = slice(provider, from: "private func stopHeartbeat() {", to: "\n    }\n")
        for part in ["heartbeatTask?.cancel()", "_heartbeatCredentials = nil", "_heldTunnel = nil"] {
            XCTAssertTrue(stop.contains(part), part)
        }
        let start = slice(provider, from: "private func startHeartbeat(", to: "\n    }\n")
        assertInOrder(["heartbeatTask?.cancel()", "_heldTunnel = nil", "_heartbeatCredentials = HeartbeatCredentials("], in: start)
    }

    /// The extension answers the app's question from the runtime of now.
    func testTheExtensionAnswersTheApp() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let message = slice(provider, from: "override func handleAppMessage(", to: "\n    }\n")
        assertInOrder(["case TunnelQuestion.message:", "adapter.getRuntimeConfiguration { [weak self] uapi in",
                       "TunnelQuestion.reply(self?.tunnelAnswers(uapi) ?? false)", "default:"], in: message)
        let answers = slice(provider, from: "private func tunnelAnswers(", to: "\n    }\n")
        assertInOrder(["if let held = _heldTunnel { return held.answers(uapi) }",
                       "return uapi.flatMap(HeldTunnel.handshake(in:)) != nil"], in: answers)
        let manager = try code("iosApp/Services/VPNManager.swift")
        let ask = slice(manager, from: "func tunnelAnswers() async -> Bool {", to: "\n    }\n")
        assertInOrder(["sendProviderMessage(Data(TunnelQuestion.message.utf8))", "TunnelQuestion.isYes(data)",
                       ".seconds(TunnelQuestion.timeout)", "reply.finish()", "return false"], in: ask)
    }

    /// The app asks before it stops anything, acts on a no in one pass, and
    /// says so also when the trip is old.
    func testTheAppAsksBeforeItStopsATunnel() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let check = slice(vm, from: "func checkCircuitBreaker() {", to: "\n    }\n")
        assertInOrder(["actOnTunnelHeartbeat()", "guard let record = store.record else {",
                       "if TunnelQuestion.isDue(record, tunnelIsUp: vpnManager.tunnelIsUp,",
                       "silent: silentTrip, actedOn: failOpenAppliedFor) {", "askTunnel(about: record)", "return",
                       // An old trip is kept until it is known whether a tunnel runs.
                       "guard let isUp = vpnManager.tunnelIsUp else {", "return", "if isUp || isConnected,",
                       "failOpenAndStop()", "error = TunnelCircuitBreaker.userMessage(for: record)", "store.clear()",
                       "failOpenAndStop()"], in: check)
        let ask = slice(vm, from: "private func askTunnel(", to: "\n    }\n")
        assertInOrder(["guard !isAskingTunnel else { return }", "tunnelAnswers() ?? false", "guard !answers else {",
                       "breakerTrip = nil", "return", "silentTrip = record", "checkCircuitBreaker()", "silentTrip = nil"], in: ask)
        // Bytes counted before the trip do not clear it.
        let arm = slice(vm, from: "private func armKillSwitchAfterHandshake(", to: "\n    }\n")
        XCTAssertTrue(arm.contains("if TunnelBreakerStore.shared.record?.trippedAt == nil { clearCircuitBreaker() }"))
        XCTAssertEqual(arm.components(separatedBy: "clearCircuitBreaker()").count - 1, 1)
    }
}
