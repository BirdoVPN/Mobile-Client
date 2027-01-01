import XCTest

private func refusal(_ reason: ConnectRefusalReason?, quotaExceeded: Bool = false) -> ConnectRefusedError {
    ConnectRefusedError(reason: reason, quotaExceeded: quotaExceeded, message: "")
}

private let goesOn: [(name: String, answer: RedialAnswer)] = [
    ("429", .http(429, inOwnWords: true)),
    ("429 of a proxy", .http(429, inOwnWords: false)),
    ("408", .http(408, inOwnWords: false)),
    ("409", .http(409, inOwnWords: true)),
    ("425", .http(425, inOwnWords: false)),
    ("500 with the server's own words", .http(500, inOwnWords: true)),
    ("502", .http(502, inOwnWords: false)),
    ("503", .http(503, inOwnWords: false)),
    ("503 with a wait of its own", .passes(notBefore: 30)),
    ("a page of a proxy, 403", .http(403, inOwnWords: false)),
    ("a page of a proxy, 404", .http(404, inOwnWords: false)),
    ("a redirect", .http(302, inOwnWords: false)),
    ("a full server", .refused(refusal(.serverCapacity))),
    ("a server out of use", .refused(refusal(.serverUnavailable)))
]

private let stands: [(name: String, answer: RedialAnswer)] = [
    ("401", .http(401, inOwnWords: true)),
    ("401 without words", .http(401, inOwnWords: false)),
    ("426", .http(426, inOwnWords: false)),
    ("400", .http(400, inOwnWords: true)),
    ("403", .http(403, inOwnWords: true)),
    ("404", .http(404, inOwnWords: true)),
    ("the device limit", .refused(refusal(.deviceLimit))),
    ("the plan", .refused(refusal(.plan))),
    ("the allowance", .refused(refusal(.quotaExceeded))),
    ("the allowance, whatever the reason says", .refused(refusal(.serverCapacity, quotaExceeded: true))),
    ("a restricted account", .refused(refusal(.accountRestricted))),
    ("a refusal without a reason", .refused(refusal(nil)))
]

/// A running VPN gets a new key from the server. An answer that passes ends nothing while the
/// kill switch is in force: the tunnel and the block stay, and the app asks again after a pause.
@MainActor
final class RedialPauseTests: XCTestCase {
    // MARK: - Which answers put the request off

    func testAnAnswerThatPassesPutsTheRequestOffBehindTheKillSwitch() {
        for (name, answer) in goesOn {
            XCTAssertTrue(answer.isPutOff(killSwitchInForce: true), name)
        }
        XCTAssertEqual(ConnectRefusalReason.allCases.count, 6, "a new reason is placed in this table on purpose")
    }

    /// There is no block to wait behind: the answer ends the VPN, and the user is told.
    func testWithoutTheKillSwitchNoAnswerPutsTheRequestOff() {
        for (name, answer) in goesOn + stands {
            XCTAssertFalse(answer.isPutOff(killSwitchInForce: false), name)
        }
    }

    func testAnAnswerThatStandsIsNotAskedForAgain() {
        for (name, answer) in stands {
            XCTAssertFalse(answer.isPutOff(killSwitchInForce: true), name)
        }
        XCTAssertFalse(RedialAnswer.noAnswer.isPutOff(killSwitchInForce: true),
                       "through a tunnel that carries nothing: the app dials over the phone's own network")
    }

    // MARK: - How long

    func testThePausesGrowToAMinute() {
        var pause = RedialPause()
        let seconds = (0..<7).map { _ in pause.begin(after: .passes(notBefore: nil), random: 0) }
        XCTAssertEqual(seconds, [5, 10, 20, 40, 60, 60, 60])
    }

    func testTheAppNeverAsksSoonerThanTheServerSaid() {
        var pause = RedialPause()
        XCTAssertEqual(pause.begin(after: .http(429, inOwnWords: true), random: 0), RedialAnswer.requestLimitWindow)
        XCTAssertEqual(RedialAnswer.requestLimitWindow, 60)
        XCTAssertEqual(pause.begin(after: .passes(notBefore: 15), random: 0), 15)
        XCTAssertEqual(pause.begin(after: .passes(notBefore: 15), random: 0), 20, "the longer of the two")
    }

    /// Up to a fifth more, never less.
    func testPhonesDoNotAskInTheSameSecond() throws {
        for (random, expected) in [(0.0, 60.0), (0.5, 66.0), (1.0, 72.0), (-3.0, 60.0), (9.0, 72.0)] {
            var pause = RedialPause()
            let seconds = try XCTUnwrap(pause.begin(after: .passes(notBefore: 60), random: random))
            XCTAssertEqual(seconds, expected, accuracy: 0.001)
        }
    }

    // MARK: - A server that stays full or out of use

    /// Server A was asked for and has answered "full" `times` times in a row.
    private func full(_ times: Int) -> RedialPause {
        var pause = RedialPause(serverId: "A")
        for _ in 0..<times { _ = pause.begin(after: .serverNotFree, random: 0) }
        return pause
    }

    func testOneServerIsAskedTenTimesAndNotForEver() {
        XCTAssertEqual(RedialPause.requestsForOneServer, 10)
        var pause = full(8)
        XCTAssertEqual(pause.begin(after: .serverNotFree, random: 0), 60)
        XCTAssertTrue(pause.asksByItself)
        XCTAssertNil(pause.begin(after: .serverNotFree, random: 0), "the tenth answer: no time is set any more")
        XCTAssertFalse(pause.asksByItself)
        XCTAssertTrue(pause.isWaiting, "the VPN and the block stay")
        XCTAssertFalse(pause.isDue)
    }

    /// Our server's own trouble says nothing about the VPN server that was asked for.
    func testOtherAnswersDoNotCountForThat() {
        var pause = full(9)
        for _ in 0..<50 { XCTAssertEqual(pause.begin(after: .passes(notBefore: nil), random: 0), 60) }
        XCTAssertNil(pause.begin(after: .serverNotFree, random: 0))
    }

    /// The person picks another server: it is asked for at once, and counted from the start.
    func testAnotherServerIsAskedForAtOnce() {
        for times in [1, 10] {
            var pause = full(times)
            XCTAssertTrue(pause.retarget(to: "B"))
            XCTAssertTrue(pause.isDue)
            XCTAssertTrue(pause.asksByItself)
            XCTAssertEqual(look(pause), .due)
            pause.end()
            XCTAssertFalse(pause.isDue)
            XCTAssertEqual(pause.begin(after: .serverNotFree, random: 0), 5)
        }
    }

    /// The VPN runs over A, B was picked and is not free either: a tap on A asks for A again.
    func testTheServerOfTheRunningVPNCanBePickedAgain() {
        var pause = full(3)
        XCTAssertTrue(pause.retarget(to: "B"))
        pause.end()
        XCTAssertEqual(pause.begin(after: .serverNotFree, random: 0), 5)
        XCTAssertTrue(pause.retarget(to: "A"))
        XCTAssertEqual(look(pause), .due)
    }

    /// The app asks for this server by itself, so a tap on it changes nothing. Once the app has
    /// stopped, a tap on it counts as on any other.
    func testATapOnTheSameServerCountsOnlyOnceTheAppHasStopped() {
        var asks = full(9)
        let before = asks
        XCTAssertFalse(asks.retarget(to: "A"))
        XCTAssertEqual(asks, before)
        var stopped = full(10)
        XCTAssertTrue(stopped.retarget(to: "A"))
        XCTAssertEqual(look(stopped), .due)
        stopped.end()
        XCTAssertEqual(stopped.begin(after: .serverNotFree, random: 0), 5)
    }

    /// While a request, or the tunnel's change to its key, is under way a tap changes nothing.
    func testATapOutsideAPauseIsNotForIt() {
        for times in [3, 10] {
            var pause = full(times)
            pause.end()
            let before = pause
            XCTAssertFalse(pause.retarget(to: "B"))
            XCTAssertEqual(pause, before)
        }
    }

    /// Nobody waits for ever behind a tunnel that is gone: one more request, and no answer ends it.
    func testADeadTunnelEndsAWaitWithoutAnEnd() {
        var pause = full(10)
        pause.tunnelDied()
        XCTAssertEqual(look(pause), .due)
        // An answer came all the same: the tunnel is not dead, and the app does not go on asking.
        pause.end()
        XCTAssertNil(pause.begin(after: .serverNotFree, random: 0))
        pause.tunnelDied()
        XCTAssertEqual(look(pause), .nothing)
        // A pause that has an end goes to it.
        var other = full(2)
        other.tunnelDied()
        XCTAssertEqual(look(other), .nothing)
    }

    // MARK: - What a look finds

    private func look(_ pause: RedialPause, isWanted: Bool = true, isUp: Bool = true, isReturning: Bool = false,
                      killSwitchInForce: Bool = true) -> RedialPause.Look {
        pause.look(isWanted: isWanted, isUp: isUp, isReturning: isReturning, killSwitchInForce: killSwitchInForce)
    }

    /// Disconnect, a sign-out, a deleted account and a dial of the user's own: whatever else is true.
    func testNothingGoesOnAfterTheUserHasEndedIt() {
        var due = RedialPause()
        _ = due.begin(after: .serverNotFree, random: 0)
        XCTAssertTrue(due.retarget(to: "B"))
        for up in [true, false] {
            for returning in [true, false] {
                for inForce in [true, false] {
                    XCTAssertEqual(look(due, isWanted: false, isUp: up, isReturning: returning,
                                        killSwitchInForce: inForce), .over)
                }
            }
        }
    }

    func testALookFollowsTheSessionAndTheKillSwitch() {
        let pause = full(1)
        XCTAssertEqual(look(pause), .nothing)
        XCTAssertEqual(look(pause, isUp: false), .due, "no session is left to wait on")
        XCTAssertEqual(look(pause, isReturning: true), .busy)
        XCTAssertEqual(look(pause, isReturning: true, killSwitchInForce: false), .busy)
        XCTAssertEqual(look(pause, killSwitchInForce: false), .due, "no block is left to wait behind")
    }

    // MARK: - The wait

    /// A clock that only the wait moves.
    @MainActor
    private final class Phone {
        private var time = ContinuousClock.now
        private(set) var looks = 0
        var finds: [Int: RedialPause.Look] = [:]
        var otherwise = RedialPause.Look.nothing
        var rest = Duration.milliseconds(RedialPause.lookMs)

        func wait(for seconds: TimeInterval?) async -> Bool {
            await RedialPause.wait(for: seconds, now: { self.time }, look: {
                self.looks += 1
                return self.finds[self.looks] ?? self.otherwise
            }, rest: {
                self.time = self.time.advanced(by: self.rest)
            })
        }
    }

    func testTheWaitIsAsLongAsItWasSet() async {
        let phone = Phone()
        let goesOn = await phone.wait(for: 5)
        XCTAssertTrue(goesOn)
        XCTAssertEqual(phone.looks, 21, "one at the start, then four a second")
    }

    /// iOS stops an app that is not on screen. The time goes on.
    func testTheTimeInTheBackgroundCounts() async {
        let phone = Phone()
        phone.rest = .seconds(180)
        let goesOn = await phone.wait(for: 60)
        XCTAssertTrue(goesOn)
        XCTAssertEqual(phone.looks, 2)
    }

    func testTheWaitEndsWithinOneLook() async {
        let ended = Phone()
        ended.finds = [3: .over]
        let goesOn = await ended.wait(for: 60)
        XCTAssertFalse(goesOn)
        XCTAssertEqual(ended.looks, 3)
        let asked = Phone()
        asked.finds = [2: .due]
        let asksNow = await asked.wait(for: 60)
        XCTAssertTrue(asksNow)
        XCTAssertEqual(asked.looks, 2)
        XCTAssertLessThanOrEqual(RedialPause.lookMs, 500, "a tap on Disconnect is not kept waiting")
    }

    /// The system brings the tunnel back: no request until that is over, however long it takes.
    func testNoRequestWhileTheTunnelIsChanging() async {
        let phone = Phone()
        phone.otherwise = .busy
        phone.finds = [100: .nothing]
        let goesOn = await phone.wait(for: 5)
        XCTAssertTrue(goesOn)
        XCTAssertEqual(phone.looks, 100)
    }

    func testAWaitWithoutAnEndIsOverOnlyByALook() async {
        let phone = Phone()
        phone.finds = [2000: .due]
        let goesOn = await phone.wait(for: nil)
        XCTAssertTrue(goesOn)
        XCTAssertEqual(phone.looks, 2000)
    }

    // MARK: - What the app says

    func testTheSentenceIsTrueInEveryPause() {
        let trying = "Your VPN connection could not be renewed just now. Birdo keeps trying, and the kill switch "
            + "stays on. To go online without the VPN, tap Disconnect."
        let one = "This server isn't available right now, and Birdo has stopped trying it. The kill switch stays "
            + "on. Choose another server, or tap Disconnect to go online without the VPN."
        let pair = "A server on your Multi-Hop route isn't available right now, and Birdo has stopped trying. The "
            + "kill switch stays on. To use other servers, or to go online without the VPN, tap Disconnect."
        let waits = full(9)
        XCTAssertEqual(waits.words(forPair: false), trying)
        XCTAssertEqual(waits.words(forPair: true), trying)
        let parked = full(10)
        XCTAssertEqual(parked.words(forPair: false), one, "the app has stopped trying")
        XCTAssertEqual(parked.words(forPair: true), pair, "a pair takes no tap on another server")
        for text in [trying, one, pair] { XCTAssertTrue(RedialWords.contains(text)) }
        for text in [nil, "", "Tunnel failed: x", MultiHopSwitchRefusal.message] {
            XCTAssertFalse(RedialWords.contains(text), "another message is taken away")
        }
    }

    /// Once the app has stopped asking, Home does not say that something is under way.
    func testHomeSaysThatTheServerIsNotAvailable() throws {
        XCTAssertEqual(RelayRecovery.serverNotAvailable.label, "Server not available")
        XCTAssertFalse(RelayRecovery.serverNotAvailable.isUnderWay)
        for recovery in [RelayRecovery.reconnecting, .tryingAnotherServer, .checkingNetwork] {
            XCTAssertTrue(recovery.isUnderWay, recovery.label)
        }
        let phase = ConnectionPhase.resolve(tunnel: .connecting, isSwitching: true, isReconnecting: true,
                                            serverNotAvailable: true, hasError: true)
        XCTAssertEqual(phase, .serverNotAvailable)
        XCTAssertEqual(ConnectionPhase.announcement(from: .connecting, to: phase), "Server not available")
        XCTAssertEqual(ConnectionPhase.announcement(from: phase, to: .failed), "Connection failed")
        XCTAssertEqual(ConnectAction.resolve(phase: phase, isSwitching: false, isConnected: true, isConnecting: false),
                       .disconnect)
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertTrue(vm.contains("serverNotAvailable: relayRecovery == .serverNotAvailable,"))
        let next = try member("private func nextRedialTarget(", in: vm)
        XCTAssertTrue(next.contains("if !pause.asksByItself { relayRecovery = .serverNotAvailable }"))
        let home = try code("iosApp/Views/HomeView.swift")
        let icon = try member("private var statusIcon: String? {", in: home)
        assertInOrder(["if vpnVM.relayRecovery?.isUnderWay == false { return \"exclamationmark.circle\" }",
                       "return \"arrow.triangle.2.circlepath\""], in: icon)
        let text = try member("private var statusText: String {", in: home)
        XCTAssertTrue(text.contains("if let recovery = vpnVM.relayRecovery { return recovery.label }"))
    }

    // MARK: - VpnViewModel, by its source (it cannot be compiled into this bundle)

    /// A source file of the app without its comments, each run of white space as one space.
    private func code(_ path: String) throws -> String {
        let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    private func member(_ start: String, in text: String, line: UInt = #line) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), "not found: \(start)", line: line)
        let to = try XCTUnwrap(text.range(of: "\n    }\n", range: from.upperBound..<text.endIndex),
                               "no end after: \(start)", line: line)
        return text[from.lowerBound..<to.upperBound].split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func assertInOrder(_ steps: [String], in text: String, line: UInt = #line) {
        var from = text.startIndex
        for step in steps {
            guard let found = text.range(of: step, range: from..<text.endIndex) else {
                return XCTFail("missing or out of order: \(step)", line: line)
            }
            from = found.upperBound
        }
    }

    /// The answer is read before anything is recorded or ended, with the kill switch as the system
    /// holds it, not as the toggle shows it.
    func testTheAnswerIsReadBeforeAnythingEnds() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let attempt = try member("private func attemptRedialInPlace(", in: vm)
        assertInOrder(["HeartbeatRedial.serverAnswered(error) else { return RedialAttempt(step: .mintFailed) }",
                       "let answer = RedialAnswer(dialError: error)",
                       "if answer.isPutOff(killSwitchInForce: killSwitchIsInForce) { return RedialAttempt(step: .mintPutOff, answer: answer) }",
                       "holdAutomaticDials(after: error)", "return RedialAttempt(step: .mintRefused)"], in: attempt)
        XCTAssertTrue(vm.contains(
            "private var killSwitchIsInForce: Bool { vpnManager.killSwitchState?.isArmed == true }"))
    }

    /// Every error a connect request can fail with has its place.
    func testEveryErrorHasItsAnswer() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let table = try member("init(dialError error: Error) {", in: vm)
        assertInOrder(["guard HeartbeatRedial.serverAnswered(error) else { self = .noAnswer return }",
                       "case let refusal as RetryableConnectRefusal: self = .passes(notBefore: refusal.retryAfter)",
                       "case let refusal as ConnectRefusedError: self = .refused(refusal)",
                       "case is DecodingError: self = .passes(notBefore: nil)",
                       "case .httpError(let status): self = .http(status, inOwnWords: false)",
                       "case .serverMessage(_, let status), .serverRefusal(_, let status, _, _): self = status.map { RedialAnswer.http($0, inOwnWords: true) } ?? .decided",
                       "case .invalidResponse: self = .passes(notBefore: nil)",
                       "case .unauthorized, .invalidURL, .quantumKeyUnavailable, .unknownRequestField: self = .decided }",
                       "default: self = .decided"], in: table)
        XCTAssertEqual(table.components(separatedBy: "default:").count - 1, 1, "none for the app's own error type")
    }

    /// The flag that keeps every other dial away stays up from the first request to the last, and
    /// comes down on every way out.
    func testTheRequestsAreOneAttempt() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let redial = try member("private func redialInPlace(", in: vm)
        assertInOrder(["redialPick = nil", "var attempt = await attemptRedialInPlace(target, generation: generation)",
                       "while HeartbeatRedial.directive(after: attempt.step) == .askAgain {",
                       "guard let next = await nextRedialTarget(target, after: attempt.answer, generation: generation) else { attempt = RedialAttempt(step: .userActed) break }",
                       "target = next attempt = await attemptRedialInPlace(target, generation: generation) }",
                       "redialPause = nil dropRedialWords() isRebuildingLive = false",
                       "commitRedial(target,"], in: redial)
        XCTAssertEqual(redial.components(separatedBy: "return").count - 1, 1, "a way out that leaves the flag up")
        XCTAssertEqual(redial.components(separatedBy: "isRebuildingLive = ").count - 1, 1)
    }

    /// Between two requests nothing touches the tunnel, its key, the rule or the profile.
    func testThePauseLeavesTheTunnelAndTheBlockAlone() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let next = try member("private func nextRedialTarget(", in: vm)
        let look = try member("private func lookDuringRedialPause(", in: vm)
        let pick = try member("private func retargetRedial(", in: vm)
        for (name, body) in [("pause", next), ("look", look), ("pick", pick)] {
            for forbidden in ["disconnect()", "applyKillSwitchFlag", "failOpenAndStop", "swapConfig", "setActiveKeyId",
                              "release(", "releaseServerSlot", "isRebuildingLive", "isTearingDownForRedial", "connect(",
                              "resetSessionState", "vpnManager.connect"] {
                XCTAssertFalse(body.contains(forbidden), "\(name) contains \(forbidden)")
            }
        }
        assertInOrder(["pause.begin(after: answer, random: Double.random(in: 0...1))", "redialPause = pause",
                       "let words = pause.words(forPair: serverId == nil) if error != words { error = words }",
                       "await RedialPause.wait( for: seconds, look: { lookDuringRedialPause(generation) },",
                       "redialPause?.end() guard goesOn else { return nil }",
                       "return redialPick.map { RebuildTarget.single($0) } ?? target"], in: next)
        XCTAssertTrue(look.contains(
            "redialPause?.look(isWanted: generation == relayRetryGeneration && !Task.isCancelled, isUp: isConnected, isReturning: isConnecting, killSwitchInForce: killSwitchIsInForce) ?? .over"))
    }

    /// The server has taken the key away: until the VPN is renewed the app does not say Protected.
    func testTheAppDoesNotSayProtectedDuringThePause() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let phase = try member("var tunnelPhase: TunnelPhase {", in: vm)
        XCTAssertTrue(phase.contains("handshakeProven: handshakeProven && redialPause == nil)"))
        XCTAssertEqual(TunnelPhase.resolve(isConnected: true, isConnecting: false, handshakeProven: false), .connecting)
        XCTAssertTrue(vm.contains("@Published private var redialPause: RedialPause?"), "the screen does not follow it")
    }

    /// The sentence speaks of a kill switch that stays on, so it goes before the app stops the tunnel.
    func testTheSentenceIsGoneBeforeTheAppStopsTheTunnel() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        assertInOrder(["dropRedialWords()", "switch directive {", "stopAfterRefusedRedial()", "return directive"],
                      in: try member("private func redialInPlace(", in: vm))
        assertInOrder(["await self.redialInPlace(", "self.rebuildDisconnectFirst("],
                      in: try member("private func rebuildAfterReap() {", in: vm))
        let drop = try member("private func dropRedialWords() {", in: vm)
        XCTAssertTrue(drop.contains("if RedialWords.contains(error) { error = nil }"), "another message is taken away")
    }

    /// Disconnect, a sign-out and a deleted account end the session's state, the sentence with it.
    func testTheSentenceEndsWithTheSession() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let reset = try member("private func resetSessionState() {", in: vm)
        XCTAssertTrue(reset.contains("dropRedialWords()"))
        for end in ["func disconnect() {", "func disconnectForSignOut() async -> SignOutRelease? {",
                    "func tearDownForAccountDeletion() -> Bool {"] {
            assertInOrder(["relayRetryGeneration &+= 1", "vpnManager.disconnect()", "resetSessionState()"],
                          in: try member(end, in: vm))
        }
    }

    /// Another server during a pause: asked for on the session that is up, and by the dial that
    /// follows should the app have to stop that session after all.
    func testAPickDuringAPauseIsTheNextRequest() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        // Nothing changes, the selection neither, unless the wait takes the pick.
        assertInOrder(["{ guard redialPause?.retarget(to: server.id) == true else { return false } selectedServer = server redialPick = server",
                       "relayRecovery = server.id == connectedServerId ? .reconnecting : .tryingAnotherServer",
                       "dropRedialWords() return true"],
                      in: try member("private func retargetRedial(to server: ServerInfo) -> Bool {", in: vm))
        for path in ["private func rebuildDisconnectFirst(", "private func moveDisconnectFirst("] {
            assertInOrder(["let server = redialPick ?? server let origin = redialPick == nil ? origin : .user",
                           "vpnManager.disconnect()", "self.selectedServer = server self.selectionOrigin = origin"],
                          in: try member(path, in: vm))
        }
    }

    /// A tap in the list: before the server of the running session is left alone, after a pair has
    /// refused it, and not for a VPN that is down.
    func testATapOnAServerReachesTheWait() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        assertInOrder(["guard isConnected || isConnecting || isReconnecting else { selectServer(server) return }",
                       "if activeMultiHop != nil { error = MultiHopSwitchRefusal.message return }",
                       "if runsKeptPair { error = MultiHopSwitchRefusal.message return }",
                       "if retargetRedial(to: server) { return }",
                       "if !isTearingDownForRedial, server.id == (isConnected ? connectedServerId : shownServer?.id) {",
                       "case .some(.liveRebuildInFlight): return"],
                      in: try member("func selectServerLive(_ server: ServerInfo) {", in: vm))
    }

    /// The session went during the wait: a tap only selects, the wait ends, and the dial that
    /// follows is for that server.
    func testAServerSelectedWithTheVPNDownIsTheNextDials() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        assertInOrder(["let before = selection", "await RedialPause.wait(", "guard goesOn else { return nil }",
                       "if serverId != nil, ServerPick.wasMade(since: before, now: selection) { redialPick = selectedServer }",
                       "return redialPick.map"],
                      in: try member("private func nextRedialTarget(", in: vm))
        XCTAssertEqual(look(full(1), isUp: false), .due)
        XCTAssertEqual(HeartbeatRedial.directive(after: .sessionNotUp), .disconnectFirst(releaseNewKey: false))
        let attempt = try member("private func attemptRedialInPlace(", in: vm)
        XCTAssertTrue(attempt.contains("{ guard isConnected, !isConnecting else { return RedialAttempt(step: .sessionNotUp) }"))
    }

    /// The server ends the session for good (another device, the allowance) while the app waits:
    /// that is carried out, and nothing more is asked for.
    func testAnEndingIsCarriedOutDuringAPause() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        assertInOrder(["guard keychain.accessToken != nil || keychain.refreshToken != nil else { return }",
                       "if redialPause?.isWaiting == true, let ending = takeTunnelHeartbeatEnding() { clearCircuitBreaker() endSessionForServer(ending) return }",
                       "switch HeartbeatHandOffGate.admit("],
                      in: try member("private func actOnTunnelHeartbeat() {", in: vm))
    }

    func testTheBreakerWakesAWaitWithoutAnEnd() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        assertInOrder(["askTunnel(about: record) return }", "if record.trippedAt != nil { redialPause?.tunnelDied() }",
                       "guard TunnelCircuitBreaker.isTripped("],
                      in: try member("func checkCircuitBreaker() {", in: vm))
    }

    /// The next request reads the settings itself, so a change made meanwhile is not applied twice.
    /// One that only a new tunnel takes is kept for one.
    func testASettingChangedDuringAPauseIsAppliedOnce() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let next = try member("private func nextRedialTarget(", in: vm)
        XCTAssertTrue(next.contains(
            "if reapplyQueued, !vpnManager.liveProfileNeedsRestart { reapplyQueued = false }"))
    }
}
