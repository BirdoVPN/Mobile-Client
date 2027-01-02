import XCTest

/// A connect takes seconds, and the user can sign out or pick another server in them. The
/// answer of a dial that has ended starts no tunnel, and the connection the server made for it
/// is released. The server picked while connecting is the one that is dialled.
final class LateDialTests: XCTestCase {

    // MARK: - The rule

    /// What the app keeps about its dials, and the tunnel. `signOut` and `disconnect` are
    /// one here: both move the counter and stop what runs at that moment.
    @MainActor
    private final class Phone {
        private var latest = 0
        private var endings = 0
        private(set) var tunnelRuns = false
        private(set) var stops = 0

        func beginDial() -> (dial: Int, generation: Int) {
            latest += 1
            return (latest, endings)
        }

        func standing(of dial: (dial: Int, generation: Int)) -> DialStanding {
            .of(dial: dial.dial, latest: latest, generation: dial.generation, current: endings)
        }

        func startTunnel() { tunnelRuns = true }

        func stopTunnel() {
            stops += 1
            tunnelRuns = false
        }

        func signOut() {
            endings += 1
            stopTunnel()
        }
    }

    private struct SetupFailed: Error {}

    @MainActor
    func testADialNobodyEndedGoesOn() async throws {
        let phone = Phone()
        let dial = phone.beginDial()
        let runs = try await DialStanding.start(standing: { phone.standing(of: dial) },
                                                begin: { phone.startTunnel() },
                                                stop: { phone.stopTunnel() })
        XCTAssertTrue(runs)
        XCTAssertTrue(phone.tunnelRuns)
        XCTAssertEqual(phone.stops, 0)
    }

    /// Signed out while the profile was being saved: the question before the start says no,
    /// and nobody is shown an error.
    @MainActor
    func testASignOutBeforeTheStartStartsNothing() async throws {
        let phone = Phone()
        let dial = phone.beginDial()
        let runs = try await DialStanding.start(standing: { phone.standing(of: dial) }, begin: {
            phone.signOut()
            // As VPNManager.connect.
            guard phone.standing(of: dial) == .wanted else { throw CancellationError() }
            phone.startTunnel()
        }, stop: { phone.stopTunnel() })
        XCTAssertFalse(runs)
        XCTAssertFalse(phone.tunnelRuns)
    }

    /// The sign-out falls between the last question and the start: its own stop finds no
    /// tunnel. Whoever comes second stops it.
    @MainActor
    func testASignOutBetweenTheLastQuestionAndTheStartLeavesNoTunnel() async throws {
        let phone = Phone()
        let dial = phone.beginDial()
        let runs = try await DialStanding.start(standing: { phone.standing(of: dial) }, begin: {
            guard phone.standing(of: dial) == .wanted else { throw CancellationError() }
            phone.signOut()
            phone.startTunnel()
        }, stop: { phone.stopTunnel() })
        XCTAssertFalse(runs)
        XCTAssertFalse(phone.tunnelRuns, "the tunnel still runs")
        XCTAssertEqual(phone.stops, 2)
    }

    /// Signed out, signed in again and connected, while the first dial was still out. The
    /// tunnel is the second dial's.
    @MainActor
    func testAnOldDialLeavesTheNextOnesTunnelAlone() async throws {
        let phone = Phone()
        let old = phone.beginDial()
        let runs = try await DialStanding.start(standing: { phone.standing(of: old) }, begin: {
            phone.signOut()
            XCTAssertEqual(phone.standing(of: old), .ended)
            let next = phone.beginDial()
            phone.startTunnel()
            XCTAssertEqual(phone.standing(of: next), .wanted)
            XCTAssertEqual(phone.standing(of: old), .replaced)
        }, stop: { phone.stopTunnel() })
        XCTAssertFalse(runs)
        XCTAssertTrue(phone.tunnelRuns, "the old dial stopped the new one's tunnel")
        XCTAssertEqual(phone.stops, 1)
    }

    /// A failure is the user's to read only while somebody waits for the dial.
    @MainActor
    func testAFailureCountsOnlyWhileTheDialIsWanted() async throws {
        for signsOut in [false, true] {
            let phone = Phone()
            let dial = phone.beginDial()
            do {
                let runs = try await DialStanding.start(standing: { phone.standing(of: dial) }, begin: {
                    if signsOut { phone.signOut() }
                    throw SetupFailed()
                }, stop: { phone.stopTunnel() })
                XCTAssertFalse(runs)
                XCTAssertTrue(signsOut, "a failed start is not reported")
            } catch is SetupFailed {
                XCTAssertFalse(signsOut, "the failure of an ended dial is reported")
            }
        }
    }

    // MARK: - Another server picked while connecting

    /// `VpnViewModel`'s steps (`connect`, `disconnect`, `legacyRebuild`) around the app's own
    /// gate, wait and standing.
    @MainActor
    private final class PickingPhone {
        typealias Dial = (number: Int, generation: Int)

        /// The system still starts or stops the first tunnel.
        var tunnelMoves = false
        /// What happens during each pause of the wait.
        var whileWaiting: (@MainActor () -> Void)?
        private(set) var pauses: [Int] = []
        private(set) var tunnel: String?
        private var isConnecting = false
        private var isTearingDown = false
        private var latest = 0
        private var endings = 0

        func dial() -> Dial? {
            guard TunnelDialGate.mayStartDial(isConnecting: isConnecting, isRebuildingLive: false,
                                              isTearingDownForRedial: isTearingDown) else { return nil }
            isConnecting = true
            latest += 1
            return (number: latest, generation: endings)
        }

        func answer(_ dial: Dial, from server: String) {
            guard DialStanding.of(dial: dial.number, latest: latest, generation: dial.generation,
                                  current: endings) == .wanted else { return }
            tunnel = server
        }

        func disconnect() {
            endings += 1
            isConnecting = false
        }

        /// The system's own dial, by an on-demand rule that is still there, and its end.
        func systemDials(_ dials: Bool) {
            tunnelMoves = dials
            isConnecting = dials
        }

        func pickAnotherServer() async -> Dial? {
            isTearingDown = true
            endings += 1
            isConnecting = false
            let ending = endings
            await RedialWait.run(isOver: {
                (!self.tunnelMoves && !self.isConnecting) || ending != self.endings
            }, pause: { ms in
                self.pauses.append(ms)
                self.whileWaiting?()
            })
            isTearingDown = false
            return ending == endings ? dial() : nil
        }
    }

    /// The first server answers during the wait, and once more after the second dial has
    /// begun. Neither answer starts a tunnel, and the redial is not refused.
    @MainActor
    func testTheServerPickedWhileConnectingIsTheOneDialled() async throws {
        let phone = PickingPhone()
        let first = try XCTUnwrap(phone.dial())
        phone.whileWaiting = { [weak phone] in phone?.answer(first, from: "first") }
        let redial = await phone.pickAnotherServer()
        XCTAssertEqual(phone.pauses, [150], "no tunnel yet: only the settling")
        let second = try XCTUnwrap(redial, "the redial is refused")
        phone.answer(first, from: "first")
        XCTAssertNil(phone.tunnel, "the first server's tunnel runs")
        phone.answer(second, from: "second")
        XCTAssertEqual(phone.tunnel, "second")
    }

    /// The first tunnel was just starting: the redial goes out once the system has it down.
    @MainActor
    func testTheRedialWaitsForATunnelThatWasOnlyStarting() async {
        let phone = PickingPhone()
        phone.tunnelMoves = true
        phone.whileWaiting = { [weak phone] in
            guard let phone, phone.pauses.count == 3 else { return }
            phone.tunnelMoves = false
        }
        let redial = await phone.pickAnotherServer()
        XCTAssertNotNil(redial)
        XCTAssertEqual(phone.pauses, [100, 100, 100, 150])
    }

    /// The VPN has dropped, and the system dials again by itself before the stop has taken its
    /// rule away. The stop ends that dial, and the redial waits for it.
    @MainActor
    func testTheRedialWaitsForADialTheSystemBeganMeanwhile() async {
        let phone = PickingPhone()
        phone.whileWaiting = { [weak phone] in
            guard let phone else { return }
            if phone.pauses.count == 1 { phone.systemDials(true) }
            if phone.pauses.count == 3 { phone.systemDials(false) }
        }
        let redial = await phone.pickAnotherServer()
        XCTAssertNotNil(redial, "the redial is refused, and nothing is dialled")
        XCTAssertEqual(phone.pauses, [150, 100, 100, 150])
    }

    /// The system has the tunnel down, but the app has not heard of it yet: its own
    /// `isConnecting` would refuse the redial.
    @MainActor
    func testTheRedialWaitsUntilTheAppHasHeardOfTheEnd() async {
        let phone = PickingPhone()
        phone.whileWaiting = { [weak phone] in
            guard let phone else { return }
            if phone.pauses.count == 1 { phone.systemDials(true) }
            if phone.pauses.count == 2 { phone.tunnelMoves = false }
            if phone.pauses.count == 4 { phone.systemDials(false) }
        }
        let redial = await phone.pickAnotherServer()
        XCTAssertNotNil(redial)
        XCTAssertEqual(phone.pauses, [150, 100, 100, 100, 150])
    }

    /// About 5 s at most, as for a tunnel that was up. Then the redial is tried all the same.
    @MainActor
    func testTheWaitForTheTunnelIsBounded() async {
        let phone = PickingPhone()
        phone.tunnelMoves = true
        let redial = await phone.pickAnotherServer()
        XCTAssertNotNil(redial)
        XCTAssertEqual(phone.pauses.count, 51)
        XCTAssertEqual(phone.pauses.reduce(0, +), 5150)
    }

    /// Disconnected during the wait: nothing is dialled, and the next Connect is not refused
    /// for seconds.
    @MainActor
    func testADisconnectDuringTheWaitDialsNothing() async {
        let phone = PickingPhone()
        phone.tunnelMoves = true
        phone.whileWaiting = { [weak phone] in phone?.disconnect() }
        let redial = await phone.pickAnotherServer()
        XCTAssertNil(redial)
        XCTAssertEqual(phone.pauses, [100, 150])
        XCTAssertNotNil(phone.dial())
    }

    // MARK: - What a tap on another server does

    private func tap(connected: Bool = false, connecting: Bool = false, answered: Bool = false,
                     rule: OnDemandRuleReading, network: Bool) -> ServerPick {
        .of(isConnected: connected, isConnecting: connecting, answered: answered, rule: rule, hasNetwork: network)
    }

    /// While the app dials, no rule is armed: the pick is dialled, with a network or without.
    func testATapWhileTheAppDials() {
        for network in [true, false] {
            XCTAssertEqual(tap(connecting: true, rule: .notArmed, network: network), .stopThenDial)
        }
    }

    /// While the system brings the VPN back, before its dial and during it. Without a network
    /// the rule stays armed, and the pick is the next connect's.
    func testATapWhileTheSystemBringsTheVPNBackNeedsANetwork() {
        for connecting in [false, true] {
            XCTAssertEqual(tap(connecting: connecting, rule: .armed, network: true), .stopThenDial)
            XCTAssertEqual(tap(connecting: connecting, rule: .armed, network: false), .nextConnect,
                           "the rule falls without a network")
        }
    }

    /// Connected, and the server has not answered yet: a request through that tunnel goes
    /// nowhere. So it stops first, unless its rule is armed.
    func testATapBeforeTheServerHasAnswered() {
        for network in [true, false] {
            XCTAssertEqual(tap(connected: true, rule: .notArmed, network: network), .stopThenDial)
            for rule in [OnDemandRuleReading.armed, .unreadable] {
                XCTAssertEqual(tap(connected: true, rule: rule, network: network), .inPlace)
            }
        }
    }

    /// Every state. A settled session that has answered is swapped under, never stopped, one
    /// that is not settled never is, and without a network no tap takes a rule away.
    func testNoTapTakesTheRuleAwayWithoutANetwork() {
        let either = [false, true]
        for rule in OnDemandRuleReading.allCases {
            for network in either {
                XCTAssertEqual(tap(connected: true, answered: true, rule: rule, network: network), .inPlace)
                for connected in either {
                    for connecting in either {
                        for answered in either {
                            let pick = tap(connected: connected, connecting: connecting, answered: answered,
                                           rule: rule, network: network)
                            if !network && rule.countsAsArmed { XCTAssertNotEqual(pick, .stopThenDial) }
                            if !connected || connecting { XCTAssertNotEqual(pick, .inPlace) }
                            if network { XCTAssertNotEqual(pick, .nextConnect, "the pick is only selected") }
                        }
                    }
                }
            }
        }
    }

    /// "Connect Multi-Hop". A VPN that is up, or that the system is bringing back, stops first.
    /// Without a network the pair cannot be dialled, so an armed rule stays and nothing changes.
    func testWhatAPairDoesWithTheVPNThatIsThere() {
        for rule in OnDemandRuleReading.allCases {
            for network in [true, false] {
                func start(up: Bool, comingBack: Bool) -> PairStart {
                    .of(isConnected: up, isReconnecting: comingBack, rule: rule, hasNetwork: network)
                }
                XCTAssertEqual(start(up: false, comingBack: false),
                               !rule.readAsArmed ? .dial : network ? .stopThenDial : .notNow,
                               "iOS can dial the old VPN at any moment")
                XCTAssertEqual(start(up: true, comingBack: false), .stopThenDial)
                XCTAssertEqual(start(up: true, comingBack: true), .stopThenDial)
                XCTAssertEqual(start(up: false, comingBack: true),
                               rule.countsAsArmed && !network ? .notNow : .stopThenDial,
                               "the VPN that is coming back runs on under the pair")
            }
        }
    }

    /// The app has stopped the VPN to dial again. A server the user picks in that time is
    /// dialled, also the very one the app had chosen. What the app selects itself is not a pick.
    func testAPickSinceTheStopGoesFirst() {
        func pick(_ server: String?, _ origin: SelectionOrigin) -> ServerPick.Selection {
            .init(serverId: server, origin: origin)
        }
        for before in [pick("de-1", .automatic), pick("de-1", .user), pick(nil, .user)] {
            XCTAssertFalse(ServerPick.wasMade(since: before, now: before), "nobody picked anything")
            XCTAssertTrue(ServerPick.wasMade(since: before, now: pick("nl-1", .user)))
            XCTAssertFalse(ServerPick.wasMade(since: before, now: pick("nl-1", .automatic)), "the app's own choice")
        }
        XCTAssertTrue(ServerPick.wasMade(since: pick("de-1", .automatic), now: pick("de-1", .user)))
    }

    // MARK: - The app uses it (its models and views cannot be compiled into this bundle)

    /// The code without its comments (SwiftSourceScan).
    private func code(_ relative: String) throws -> String {
        // .../iosApp/BirdoVPNTests/ThisFile.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    /// From `start` to the end of that member, on one line, failing when absent.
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

    private func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// Connect: asked before the server's answer is used, before a failure is shown, and
    /// around the start.
    func testConnectAsksBeforeItUsesTheAnswer() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let connect = try member("func connect(userInitiated: Bool = true) {", in: vm)
        assertInOrder(["relayRetryGeneration &+= 1",
                       "let dial = beginDial() let bearer = api.storedAccessToken Task { do { let config = try await api.getConnectConfig(",
                       "guard standing(of: dial) == .wanted else { releaseUnused(config.keyId, of: dial, dialledWith: bearer) return }",
                       "setActiveKeyId(config.keyId)",
                       "do { guard try await startTunnel(config, for: dial) else { return } } catch { releaseServerSlot()",
                       "} catch { guard standing(of: dial) == .wanted else { return } holdAutomaticDials("], in: connect)
        XCTAssertEqual(count("setActiveKeyId(", in: connect), 1)
    }

    /// Multi-Hop the same, and once more after the teardown it may begin with. The pair has
    /// ONE key at the server, the entry's, and its release takes the exit down too.
    func testAMultiHopConnectAsksTheSame() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let pair = try member("func connectMultiHop(entry: ServerInfo, exit: ServerInfo) async -> Bool {", in: vm)
        assertInOrder(["let dial = beginDial() let bearer = api.storedAccessToken if start == .stopThenDial {",
                       "await awaitTunnelDown(dial.generation) isTearingDownForRedial = false guard standing(of: dial) == .wanted else { return false } }",
                       "let config = try await api.getMultiHopConfig(",
                       "guard standing(of: dial) == .wanted else { releaseUnused(config.keyId, of: dial, dialledWith: bearer) return false }",
                       "setActiveKeyId(config.keyId)",
                       "guard try await startTunnel(config, for: dial) else { return false } activeMultiHop =",
                       "} catch { releaseServerSlot()",
                       "} catch { guard standing(of: dial) == .wanted else { return false } holdAutomaticDials("], in: pair)
        XCTAssertEqual(count("setActiveKeyId(", in: pair), 1)
    }

    /// "Connect Multi-Hop" while the system brings a dropped VPN back: that VPN is stopped
    /// first, like one that is up. Every dial of a pair asks, because they all go through here.
    func testAPairStopsAVPNThatIsComingBack() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let pair = try member("func connectMultiHop(entry: ServerInfo, exit: ServerInfo) async -> Bool {", in: vm)
        assertInOrder(["let start = PairStart.of(isConnected: isConnected, isReconnecting: isReconnecting, rule: onDemandRule, hasNetwork: phoneHasNetwork)",
                       "if start == .notNow {", "error = Self.pairNeedsNetwork recoveringFromError = Self.pairNeedsNetwork return false }",
                       "clearCircuitBreaker()", "let dial = beginDial()",
                       "if start == .stopThenDial {",
                       "isTearingDownForRedial = true updateReconnect { $0.stop() } keepRunningUntilRedialled() vpnManager.disconnect() await awaitTunnelDown(dial.generation)",
                       "api.getMultiHopConfig("], in: pair)
        XCTAssertEqual(count("api.getMultiHopConfig(entryId: entry.id, exitId: exit.id)", in: vm), 1,
                       "another way starts a pair and does not ask")
        XCTAssertEqual(count("isConnected {", in: pair), 0)
        XCTAssertEqual(count("private static let pairNeedsNetwork = \"No internet yet. BirdoVPN is still reconnecting.\"", in: vm), 1)
        // The words end with "Reconnecting…", also at a Disconnect. The reason of a drop stays.
        XCTAssertTrue(try member("private func updateReconnect(", in: vm).hasSuffix(
            "if !reconnectWatch.isReconnecting { if recoveringFromError == Self.pairNeedsNetwork, "
            + "error == recoveringFromError { error = nil } recoveringFromError = nil } }"))
    }

    /// The pair's profile waits until no other tunnel is up. That one's traffic would count as
    /// the pair's answer, and Home would say "Protected" for a pair that is not there.
    func testAPairIsNotWrittenUnderAnotherTunnel() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let pair = try member("func connectMultiHop(entry: ServerInfo, exit: ServerInfo) async -> Bool {", in: vm)
        assertInOrder(["setActiveKeyId(config.keyId)",
                       "guard await otherTunnelIsGone(for: dial) else { throw VPNManagerError.managerUnavailable } guard try await startTunnel(config, for: dial) else { return false } activeMultiHop =",
                       "} catch { releaseServerSlot() throw error }"], in: pair)
        let gone = try member("private func otherTunnelIsGone(for dial: Dial) async -> Bool {", in: vm)
        assertInOrder(["if vpnManager.tunnelIsDown { return true }",
                       "await RedialWait.run( isOver: { vpnManager.tunnelIsDown || standing(of: dial) != .wanted },",
                       "return vpnManager.tunnelIsDown || standing(of: dial) != .wanted }"], in: gone)
    }

    /// Nothing else starts a tunnel, and everything that ends a dial moves the counter and
    /// takes "Connecting…" back, because the dial itself does not.
    func testOneWayToStartAndEveryEndingCounts() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertEqual(count("vpnManager.connect(", in: vm), 1)
        let start = try member("private func startTunnel(", in: vm)
        assertInOrder(["try await DialStanding.start( standing: { standing(of: dial) },",
                       "try await vpnManager.connect(config: config) { [weak self] in self?.standing(of: dial) ?? .ended }",
                       "stop: { vpnManager.disconnect() })"], in: start)
        let begin = try member("private func beginDial() -> Dial {", in: vm)
        assertInOrder(["dialsBegun &+= 1",
                       "Dial(number: dialsBegun, generation: relayRetryGeneration, account: accountGeneration)"], in: begin)
        XCTAssertEqual(count("dialsBegun &+= 1", in: vm), 1)
        let standing = try member("private func standing(of dial: Dial) -> DialStanding {", in: vm)
        XCTAssertTrue(standing.contains(
            ".of(dial: dial.number, latest: dialsBegun, generation: dial.generation, current: relayRetryGeneration)"))
        for ending in ["func disconnect() {", "func disconnectForSignOut() async -> SignOutRelease? {", "func tearDownForAccountDeletion() -> Bool {"] {
            let body = try member(ending, in: vm)
            assertInOrder(["relayRetryGeneration &+= 1", "vpnManager.disconnect()", "resetSessionState()"], in: body)
        }
        let reset = try member("private func resetSessionState() {", in: vm)
        XCTAssertTrue(reset.contains(" isConnecting = false "))
    }

    /// Another server picked while the app dials, or while the system brings a dropped
    /// session back, goes to the rebuild that stops first. A tap on the server this VPN goes to
    /// changes nothing.
    func testAServerPickedWhileConnectingIsNotOnlySelected() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let pick = try member("func selectServerLive(_ server: ServerInfo) {", in: vm)
        assertInOrder(["guard isConnected || isConnecting || isReconnecting else { selectServer(server) return }",
                       "if !isTearingDownForRedial, server.id == (isConnected ? connectedServerId : shownServer?.id) { putRouteBack() return }",
                       "case .some(.dialInFlight), .none: break",
                       "let pick = ServerPick.of(isConnected: isConnected, isConnecting: isConnecting, answered: handshakeProven, rule: onDemandRule, hasNetwork: phoneHasNetwork)",
                       "if pick == .nextConnect {", "selectServer(server) return }",
                       "selectedServer = server",
                       "guard pick == .inPlace else { legacyRebuild(.single(server)) return }"], in: pick)
    }

    /// The app stops the VPN by itself to dial again. A server picked in that time is for that
    /// dial, also when the app was about to try another one because the last had not answered.
    func testAServerPickedDuringAStopOfTheAppsOwnIsForTheNextDial() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let pick = try member("func selectServerLive(_ server: ServerInfo) {", in: vm)
        assertInOrder(["case .some(.liveRebuildInFlight): return",
                       "case .some(.tearingDownForRedial): selectServer(server) return",
                       "let pick = ServerPick.of("], in: pick)
        let retry = try member("private func retryOnAnotherRelay() -> Bool {", in: vm)
        assertInOrder(["let selectedAtFailure = selectedServer?.id", "await self.freshServerList(",
                       "guard generation == self.relayRetryGeneration else { return }",
                       "self.selectedServer?.id == selectedAtFailure, self.selectionOrigin == origin else { self.relayRecovery = nil if !self.isConnected, !self.isConnecting, self.selectionOrigin == .user { self.connect() } return }",
                       "RelayRetry.next(after: failedId,"], in: retry)
    }

    /// The same for the two stops of the check-in: a rebuild after the server let the key go,
    /// and a move off a server that went offline. A Multi-Hop pair stays the pair.
    func testAServerPickedDuringAStopOfTheCheckInGoesFirst() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let rebuild = try member("private func rebuildDisconnectFirst(", in: vm)
        assertInOrder(["let before = selection isTearingDownForRedial = true", "vpnManager.disconnect()",
                       "self.resetSessionState()", "if let pair {",
                       "} else if let server { if ServerPick.wasMade(since: before, now: self.selection) { self.connect() return }",
                       "self.selectedServer = server", "self.connect(userInitiated: false)"], in: rebuild)
        XCTAssertEqual(count("ServerPick.wasMade(", in: rebuild), 1)
        let move = try member("private func moveDisconnectFirst(", in: vm)
        assertInOrder(["vpnManager.disconnect()", "self.resetSessionState()",
                       "if ServerPick.wasMade(since: .init(serverId: server.id, origin: origin), now: self.selection) { self.connect() return }",
                       "self.selectedServer = server", "self.connect(userInitiated: false)"], in: move)
        let selection = try member("private var selection: ServerPick.Selection {", in: vm)
        XCTAssertTrue(selection.contains("ServerPick.Selection(serverId: selectedServer?.id, origin: selectionOrigin)"))
    }

    /// The phone's own network. A path that needs a connection first is one: the VPN is that
    /// connection.
    func testTheNetworkIsAskedAtTheTap() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertEqual(count("phonePath = NWPathMonitor()", in: vm), 1)
        XCTAssertEqual(count("phonePath.start(queue: .main)", in: vm), 1)
        XCTAssertTrue(vm.contains("private var phoneHasNetwork: Bool { phonePath.currentPath.status != .unsatisfied }"))
    }

    /// The first server has not answered, and the app stops it for the pick: its wait then has
    /// no verdict, so no other server in its country is tried.
    func testNoVerdictOnASessionTheAppStops() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let arm = try member("private func armKillSwitchAfterHandshake(", in: vm)
        assertInOrder(["guard isConnected, !isTearingDownForRedial else { return } switch HandshakeArm.noHandshakeOutcome(",
                       "case .tearDownFailOpen:", "if retryOnAnotherRelay() { return }"], in: arm)
    }

    /// That rebuild ends the dial that is out before it stops the tunnel, waits until the
    /// system has it down, and dials the last pick, unless the user has ended it meanwhile.
    func testARebuildThatStopsFirstEndsTheDialThatIsOut() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let rebuild = try member("private func legacyRebuild(", in: vm)
        assertInOrder(["isTearingDownForRedial = true relayRetryGeneration &+= 1 isConnecting = false updateReconnect { $0.stop() }",
                       "let generation = relayRetryGeneration keepRunningUntilRedialled() vpnManager.disconnect() Task {",
                       "await self?.awaitTunnelDown(generation) guard let self else { return } self.isTearingDownForRedial = false",
                       "guard generation == self.relayRetryGeneration else { return }",
                       "self.selectedServer = self.selectedServer ?? server self.connect()",
                       "await self.connectMultiHop(entry: entry, exit: exit)"], in: rebuild)
        let wait = try member("private func awaitTunnelDown(_ generation: Int) async {", in: vm)
        assertInOrder(["await RedialWait.run(",
                       "isOver: { (!isConnected && !isConnecting && vpnManager.tunnelIsDown) || generation != relayRetryGeneration },",
                       "pause: { try? await Task.sleep(for: .milliseconds($0)) })"], in: wait)
        let manager = try code("iosApp/Services/VPNManager.swift")
        let down = try member("var tunnelIsDown: Bool {", in: manager)
        XCTAssertTrue(down.contains("else { return true } return status == .disconnected || status == .invalid }"))
    }

    /// The release of a key that was never used: one DELETE without a refresh, and after a
    /// sign-out with the token of the account that dialled.
    func testAnUnusedKeyIsReleasedForItsOwnAccount() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let release = try member("private func releaseUnused(", in: vm)
        assertInOrder(["let bearer = dial.account == accountGeneration ? api.storedAccessToken : bearerThen",
                       "await api.releasePeerForSignOut(keyId: keyId, bearer: bearer)"], in: release)
        XCTAssertEqual(count("api.", in: release), 2)
        // Every sign-out counts, before anything else of it, and nothing else does.
        let signOut = try member("func resetForLogout() {", in: vm)
        assertInOrder(["accountGeneration &+= 1", "disconnect()"], in: signOut)
        XCTAssertEqual(count("accountGeneration &+= 1", in: vm), 1)
        XCTAssertEqual(count("private var accountGeneration: UInt64 = 0", in: vm), 1)
    }

    /// The manager asks after each wait: before the first key is written and directly before
    /// the only start. What a dial wrote that has ended goes; the next dial's stays.
    func testTheManagerAsksBeforeItWritesAndBeforeItStarts() throws {
        let manager = try code("iosApp/Services/VPNManager.swift")
        let connect = try member("func connect(config: VPNConnectionConfig,", in: manager)
        assertInOrder(["let mgr = try await ensureManager() guard await standing() == .wanted else { throw CancellationError() }",
                       "writeSharedSecret(account: \"wg_private_key\"",
                       "mgr.loadFromPreferences",
                       "guard await standing() == .wanted else { throw CancellationError() } try mgr.connection.startVPNTunnel()",
                       "} catch { let now = await standing() if now == .replaced { throw error }",
                       "deleteSharedSecret(account: \"wg_private_key\")",
                       "if now == .ended { scrubHeartbeatCredentials() }"], in: connect)
        XCTAssertEqual(count("startVPNTunnel(", in: manager), 1)
    }

    /// A tap on a third server while the switch to the second is being swapped in ends there:
    /// the VPN is not stopped, and its on-demand rule stays.
    func testATapDuringASwitchStopsNothing() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let pick = try member("func selectServerLive(_ server: ServerInfo) {", in: vm)
        assertInOrder(["switch TunnelDialGate.block(isConnecting: isConnecting, isRebuildingLive: isRebuildingLive, isTearingDownForRedial: isTearingDownForRedial) {",
                       "case .some(.liveRebuildInFlight)", ": return",
                       "case .some(.dialInFlight), .none: break }",
                       "selectedServer = server", "legacyRebuild(.single(server))"], in: pick)
        XCTAssertEqual(count("legacyRebuild(", in: pick), 1)
        XCTAssertFalse(pick.contains("vpnManager."))
    }
}
