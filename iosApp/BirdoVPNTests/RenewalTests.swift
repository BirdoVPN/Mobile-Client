import XCTest

/// The server took the key away and gave no new one over the running VPN, so the app stopped the
/// tunnel and dials. From then until the VPN is back the app says that it is off, and dials again
/// after a pause when nothing was answered, or something that passes.
@MainActor
final class RenewalTests: XCTestCase {
    // MARK: - Which answers are worth another dial

    /// With the tunnel down the request goes over the phone's own network, so no answer there may
    /// be one a minute later. An answer that stands is not asked for again.
    func testWhichDialsAreMadeAgain() {
        for answer in [RedialAnswer.noAnswer, .http(429, inOwnWords: true), .http(503, inOwnWords: false),
                       .passes(notBefore: 15), .serverNotFree] {
            XCTAssertTrue(answer.isWorthAnotherDial, "\(answer)")
        }
        for answer in [RedialAnswer.decided, .http(401, inOwnWords: true), .http(403, inOwnWords: true),
                       .http(426, inOwnWords: true)] {
            XCTAssertFalse(answer.isWorthAnotherDial, "\(answer)")
        }
    }

    // MARK: - Nothing is dialled for a user who has ended it

    /// The app while a renewal waits after its dial number 7.
    @MainActor
    private final class Phone {
        /// `relayRetryGeneration`.
        var generation = 3
        var lastDial = 7
        var isDown = true
        var hasPick = false
        /// What happens during the wait, and at which look.
        var event: (look: Int, does: @MainActor (Phone) -> Void)?
        private(set) var looks = 0
        private(set) var dials = 0
        private var time = ContinuousClock.now

        func waitAndDial() async {
            let mine = RenewalTurn(generation: 3, dial: 7)
            let goesOn = await RedialPause.wait(for: 60, now: { self.time }, look: {
                self.looks += 1
                if let event = self.event, event.look == self.looks { event.does(self) }
                return RenewalTurn(generation: mine.generation, dial: self.lastDial)
                    .look(after: 7, generation: self.generation, isDown: self.isDown, hasPick: self.hasPick)
            }, rest: { self.time = self.time.advanced(by: .milliseconds(RedialPause.lookMs)) })
            if goesOn, mine.isOn(in: generation) { dials += 1 }
        }
    }

    func testAWaitThatNobodyEndsDials() async {
        let phone = Phone()
        await phone.waitAndDial()
        XCTAssertEqual(phone.dials, 1)
        XCTAssertEqual(phone.looks, 241)
    }

    /// The counter moves during the wait: nothing is dialled, and the wait is over with that look.
    private func assertNothingIsDialled(after end: String, line: UInt = #line) async throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        assertInOrder(["relayRetryGeneration &+= 1", "vpnManager.disconnect()", "resetSessionState()"],
                      in: try member(end, in: vm), line: line)
        let phone = Phone()
        phone.event = (look: 200, does: { $0.generation += 1 })
        await phone.waitAndDial()
        XCTAssertEqual(phone.dials, 0, line: line)
        XCTAssertEqual(phone.looks, 200, line: line)
        // The same for a dial of its own that comes back later.
        XCTAssertFalse(RenewalTurn(generation: 3, dial: 7).isOn(in: 4), line: line)
    }

    func testDisconnectEndsAWaitingDial() async throws {
        try await assertNothingIsDialled(after: "func disconnect() {")
    }

    func testASignOutEndsAWaitingDial() async throws {
        try await assertNothingIsDialled(after: "func disconnectForSignOut() async -> SignOutRelease? {")
    }

    func testADeletedAccountEndsAWaitingDial() async throws {
        try await assertNothingIsDialled(after: "func tearDownForAccountDeletion() -> Bool {")
    }

    /// A dial of the user's own, the system's, or another one of the app's: that one counts.
    func testAnyOtherDialEndsAWaitingOne() async {
        let events: [(String, @MainActor (Phone) -> Void)] = [
            ("another dial has begun", { $0.lastDial = 8 }),
            ("a session is up or coming up", { $0.isDown = false })
        ]
        for (name, does) in events {
            let phone = Phone()
            phone.event = (look: 5, does: does)
            await phone.waitAndDial()
            XCTAssertEqual(phone.dials, 0, name)
            XCTAssertEqual(phone.looks, 5, name)
        }
    }

    func testAnotherServerIsDialledAtOnce() async {
        let phone = Phone()
        phone.event = (look: 5, does: { $0.hasPick = true })
        await phone.waitAndDial()
        XCTAssertEqual(phone.dials, 1)
        XCTAssertEqual(phone.looks, 5)
    }

    // MARK: - What Home says and offers

    /// "Reconnecting…" with Disconnect from the first dial to the last, not "Connecting…" and
    /// "Connection failed" in turn.
    func testHomeOffersDisconnectAllTheTime() {
        for tunnel in [TunnelPhase.disconnected, .connecting] {
            let phase = ConnectionPhase.resolve(tunnel: tunnel, isSwitching: false, isReconnecting: true,
                                                awaitingRedial: true, hasError: true)
            XCTAssertEqual(phase, .reconnecting)
            for connecting in [true, false] {
                XCTAssertEqual(ConnectAction.resolve(phase: phase, isSwitching: false, isConnected: false,
                                                     isConnecting: connecting), .disconnect)
            }
        }
    }

    func testTheSentenceIsOneOfTheAppsOwn() {
        XCTAssertEqual(RedialWords.vpnIsOff, "The VPN is off, and your traffic isn't protected. The connection could "
            + "not be renewed just now. Birdo keeps trying while the app is open.")
        XCTAssertTrue(RedialWords.contains(RedialWords.vpnIsOff))
    }

    // MARK: - VpnViewModel, by its source (it cannot be compiled into this bundle)

    /// A source file of the app without its comments.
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

    /// Said with the first dial, in the step that finds the tunnel gone, and again after each dial
    /// that failed.
    func testTheAppSaysThatTheVPNIsOffAsSoonAsItIs() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let rebuild = try member("private func rebuildDisconnectFirst(", in: vm)
        let move = try member("private func moveDisconnectFirst(", in: vm)
        for (path, renewal) in [(rebuild, "self.renewal = Renewal(turn: RenewalTurn(generation: generation, dial: self.dialsBegun &+ 1), pair: pair,"),
                                (move, "self.renewal = Renewal(turn: RenewalTurn(generation: generation, dial: self.dialsBegun &+ 1), pair: nil,")] {
            assertInOrder(["await self?.awaitTeardown()", "guard generation == self.relayRetryGeneration else { return }",
                           "self.resetSessionState()", renewal, "self.connect(userInitiated: false)"], in: path)
            let step = try XCTUnwrap(path.range(of: renewal))
            let dial = try XCTUnwrap(path.range(of: "self.connect(userInitiated: false)"))
            XCTAssertFalse(path[step.upperBound..<dial.lowerBound].contains("awaitTeardown"))
        }
        assertInOrder(["dialsBegun &+= 1", "sayVPNIsOff()", "return Dial("],
                      in: try member("private func beginDial() -> Dial {", in: vm))
        // Each dial takes the last message away first.
        let connect = try member("func connect(userInitiated: Bool = true) {", in: vm)
        assertInOrder(["error = nil", "let dial = beginDial()", "Task {"], in: connect)
        let multiHop = try member("func connectMultiHop(entry: ServerInfo, exit: ServerInfo) async -> Bool {", in: vm)
        assertInOrder(["let dial = beginDial()", "error = nil sayVPNIsOff()", "api.getMultiHopConfig("], in: multiHop)
        let say = try member("private func sayVPNIsOff() {", in: vm)
        XCTAssertTrue(say.contains("if isRenewing { error = RedialWords.vpnIsOff }"))
    }

    /// Both dials: the failure is recorded and shown as every failure is, and then the renewal asks
    /// whether it goes on.
    func testAFailedDialOfARenewalIsMadeAgain() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let connect = try member("func connect(userInitiated: Bool = true) {", in: vm)
        assertInOrder(["holdAutomaticDials(after: error)", "self.error = error.localizedDescription",
                       "isConnecting = false", "relayRecovery = nil renewAgain(after: error, of: dial)"], in: connect)
        let multiHop = try member("func connectMultiHop(entry: ServerInfo, exit: ServerInfo) async -> Bool {", in: vm)
        assertInOrder(["holdAutomaticDials(after: error)", "isConnecting = false",
                       "activeMultiHop = nil renewAgain(after: error, of: dial) return false"], in: multiHop)
        let again = try member("private func renewAgain(after error: Error, of dial: Dial) {", in: vm)
        assertInOrder(["guard var next = renewal, next.turn.dial == dial.number, isRenewing else { return }",
                       "let answer = RedialAnswer(dialError: error)",
                       "guard answer.isWorthAnotherDial, let seconds = next.pause.begin(after: answer, random: Double.random(in: 0...1)) else { renewal = nil return }",
                       "renewal = next relayRecovery = next.recovery sayVPNIsOff()",
                       "await RedialPause.wait( for: seconds, look: { [weak self] in self?.lookDuringRenewal(after: dial.number) ?? .over },",
                       "guard goesOn else { return } await self?.dialForRenewal()"], in: again)
    }

    /// The look and the dial read the same turn, right before the dial.
    func testTheDialAsksOnceMoreWhetherItIsWanted() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let look = try member("private func lookDuringRenewal(after dial: Int) -> RedialPause.Look {", in: vm)
        XCTAssertTrue(look.contains(
            "renewal?.turn.look(after: dial, generation: relayRetryGeneration, isDown: !isConnected && !isConnecting, hasPick: pickDuringRenewal != nil) ?? .over"))
        XCTAssertTrue(vm.contains(
            "private var isRenewing: Bool { renewal?.turn.isOn(in: relayRetryGeneration) == true }"))
        let dial = try member("private func dialForRenewal() async {", in: vm)
        assertInOrder(["guard isRenewing, var next = renewal else { return }", "next.turn.dial = dialsBegun &+ 1 renewal = next",
                       "if let pair = next.pair { if !(await connectMultiHop(entry: pair.entry, exit: pair.exit)), !isRenewing { relayRecovery = nil }",
                       "selectedServer = server selectionOrigin = next.origin connect(userInitiated: false)",
                       "endRenewalNobodyDialled()"], in: dial)
        XCTAssertFalse(dial.contains("userInitiated: true"), "the user has not asked for it")
    }

    /// The renewal, and with it the sentence, ends with the VPN's first bytes, with the session's
    /// end, with any dial that is not its own, and when no dial came of it.
    func testTheRenewalAndItsSentenceEnd() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        assertInOrder(["handshakeProven = true", "relayRecovery = nil if renewal != nil { renewal = nil dropRedialWords() }"],
                      in: try member("private func noteHandshake(", in: vm))
        assertInOrder(["renewal = nil dropRedialWords()"], in: try member("private func resetSessionState() {", in: vm))
        assertInOrder(["if userInitiated {", "relayRetryGeneration &+= 1 relayRecovery = nil renewal = nil }",
                       "error = nil"], in: try member("func connect(userInitiated: Bool = true) {", in: vm))
        let other = "if let renewal, renewal.turn.dial != dialsBegun { self.renewal = nil }"
        assertInOrder(["dialsBegun &+= 1", other, "sayVPNIsOff()"], in: try member("private func beginDial() -> Dial {", in: vm))
        assertInOrder([other], in: try member("private func endRenewalNobodyDialled() {", in: vm))
        assertInOrder(["defer { self.endRenewalNobodyDialled() }"], in: try member("private func rebuildDisconnectFirst(", in: vm))
        assertInOrder(["self.connect(userInitiated: false) self.endRenewalNobodyDialled()"],
                      in: try member("private func moveDisconnectFirst(", in: vm))
        // The new tunnel went down before its first bytes. While the request is out it is the old one.
        assertInOrder(["if renewal != nil, !appDialWaits { renewal = nil dropRedialWords() }", "takeExtensionFailure()"],
                      in: try member("private func handleStatusChange(_ status: NEVPNStatus) {", in: vm))
    }

    /// Home follows the renewal: never "Connection failed" while the app goes on.
    func testHomeFollowsTheRenewal() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertTrue(vm.contains("@Published private var renewal: Renewal?"))
        let phase = try member("var connectionPhase: ConnectionPhase {", in: vm)
        assertInOrder(["isSwitching: isSwitching || (relayRecovery != nil && !isRenewing),",
                       "isReconnecting: isReconnecting || isRenewing,", "awaitingRedial: isAwaitingRedial || isRenewing,"],
                      in: phase)
    }
}
