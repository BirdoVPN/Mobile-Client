import XCTest

/// A Multi-Hop pair picked while the VPN runs. The server is asked through the running VPN,
/// which goes on, with its kill switch, until the pair carries data and after a refusal.
/// `MultiHopPick` holds the order and is run here; VpnViewModel and MultiHopView cannot be
/// compiled into this bundle, so their source is read.
final class MultiHopPickTests: XCTestCase {

    // MARK: - The running VPN

    /// The tunnel and its block, around the app's own order of steps.
    @MainActor
    private final class Phone {
        static let before = "de-1"
        static let pair = "de-1 -> nl-1"

        private(set) var tunnel: String? = Phone.before
        /// The kill switch's rule. A stop takes it away.
        private(set) var rule: OnDemandRuleReading
        var blocks: Bool { rule.readAsArmed }
        private(set) var steps: [String] = []
        private var wanted = true

        /// How the attempt on the running session ends, and whether a dial of the pair takes,
        /// and one of the route before.
        var attempt: LiveRebuildEvent?
        var dialTakes = true
        var wayBackTakes = true
        var disconnectsDuring: String?

        init(rule: OnDemandRuleReading = .armed) { self.rule = rule }

        private func step(_ name: String) {
            steps.append(name)
            guard name == disconnectsDuring else { return }
            wanted = false
            tunnel = nil
            rule = .notArmed
        }

        func pick(inPlace: Bool = true) async -> Bool {
            let ruleBefore = rule
            return await MultiHopPick.run(
                inPlace: inPlace,
                swap: {
                    XCTAssertEqual(tunnel, Phone.before, "asked with the VPN off")
                    XCTAssertEqual(rule, ruleBefore, "asked with the kill switch changed")
                    step("ask")
                    guard wanted else { return attempt }
                    if attempt == .newPeerHandshaked { tunnel = Phone.pair }
                    // The saved profile is the pair's by then, and only a rule dials it.
                    if attempt == .sessionDroppedWhileProbing { tunnel = rule == .notArmed ? nil : Phone.pair }
                    return attempt
                },
                rule: { rule },
                isWanted: { wanted },
                dial: {
                    tunnel = nil
                    rule = .notArmed
                    step("stop and dial")
                    guard wanted, dialTakes else { return false }
                    tunnel = Phone.pair
                    rule = .armed
                    return true
                },
                goBack: {
                    step("go back")
                    guard wayBackTakes else { return }
                    tunnel = Phone.before
                    rule = .armed
                })
        }
    }

    @MainActor
    func testThePairTakesOverTheRunningVPN() async {
        let phone = Phone()
        phone.attempt = .newPeerHandshaked
        let up = await phone.pick()
        XCTAssertTrue(up)
        XCTAssertEqual(phone.steps, ["ask"], "the VPN is stopped for a pair that was swapped in")
        XCTAssertEqual(phone.tunnel, Phone.pair)
        XCTAssertTrue(phone.blocks)
    }

    /// The plan, a full server, one country, no answer, a peer that stays silent: whatever ends
    /// the attempt without the server asking for a stop, the VPN before it goes on.
    @MainActor
    func testARefusedPairLeavesTheRunningVPNAlone() async {
        let refusals = LiveRebuildEvent.allCases.filter {
            $0 != .newPeerHandshaked && $0 != .sessionDroppedWhileProbing
                && !LiveRebuildPolicy.eventsThatMayStopTheTunnel.contains($0)
        }
        XCTAssertTrue(refusals.contains(.configRequestFailed), "the server's refusal is not among them")
        for refusal in refusals {
            let phone = Phone()
            phone.attempt = refusal
            let up = await phone.pick()
            XCTAssertFalse(up, "\(refusal)")
            XCTAssertEqual(phone.steps, ["ask"], "\(refusal): something is stopped or dialled")
            XCTAssertEqual(phone.tunnel, Phone.before, "\(refusal)")
            XCTAssertTrue(phone.blocks, "\(refusal): the kill switch is off")
        }
    }

    /// The VPN drops after the pair was swapped in. An armed rule dials the pair, which is then on
    /// its way. Without a rule the VPN has ended, and nothing is dialled that nobody asked for.
    @MainActor
    func testAPairThatTheSystemDialsIsOnItsWay() async {
        for rule in OnDemandRuleReading.allCases {
            let phone = Phone(rule: rule)
            phone.attempt = .sessionDroppedWhileProbing
            let up = await phone.pick()
            XCTAssertEqual(up, phone.tunnel == Phone.pair, "\(rule)")
            XCTAssertEqual(up, rule != .notArmed, "\(rule)")
            XCTAssertEqual(phone.steps, ["ask"], "\(rule)")
        }
    }

    /// Another exit behind the same entry, a key the server does not hold back, or nothing to go
    /// back to on this phone: the VPN is stopped, after the server was asked.
    @MainActor
    func testTheVPNIsStoppedOnlyWhereThePairCannotBeSwappedIn() async {
        var events: [LiveRebuildEvent?] = LiveRebuildPolicy.eventsThatMayStopTheTunnel
        events.append(nil)
        for event in events {
            let phone = Phone()
            phone.attempt = event
            let up = await phone.pick()
            XCTAssertTrue(up)
            XCTAssertEqual(phone.steps, ["ask", "stop and dial"])
            XCTAssertEqual(phone.tunnel, Phone.pair)
        }
    }

    @MainActor
    func testAPairRefusedAfterTheStopBringsTheRouteBeforeItBack() async {
        for inPlace in [true, false] {
            let phone = Phone()
            phone.attempt = .rebuildRefused(.sameEntryExitChange)
            phone.dialTakes = false
            let up = await phone.pick(inPlace: inPlace)
            XCTAssertFalse(up)
            XCTAssertEqual(phone.steps.suffix(2), ["stop and dial", "go back"])
            XCTAssertEqual(phone.tunnel, Phone.before, "the VPN stays off after the refusal")
            XCTAssertTrue(phone.blocks)
        }
    }

    /// The way back can fail as well. The screen then says that the VPN is off, and only then: a
    /// VPN that was never stopped, or that is up or on its way again, is not off.
    @MainActor
    func testTheScreenSaysThatTheVPNIsOff() async {
        let why = "This server is full."
        for wayBackTakes in [true, false] {
            let phone = Phone()
            phone.dialTakes = false
            phone.wayBackTakes = wayBackTakes
            let up = await phone.pick(inPlace: false)
            XCTAssertFalse(up)
            let said = MultiHopPick.words(after: why, wasStopped: phone.steps.contains("go back"),
                                          isThere: phone.tunnel != nil)
            XCTAssertEqual(said, wayBackTakes ? why : "This server is full. The VPN is off now.")
            let later = MultiHopPick.words(after: why, wasStopped: phone.steps.contains("go back"), isThere: false)
            XCTAssertEqual(later, "This server is full. The VPN is off now.", "the way back that ends later is not told")
        }
        XCTAssertEqual(MultiHopPick.words(after: why, wasStopped: false, isThere: false), why)
        XCTAssertEqual(MultiHopPick.words(after: MultiHopPick.vpnIsOff(after: why), wasStopped: true, isThere: false),
                       "This server is full. The VPN is off now.", "said twice")
    }

    /// Home says "Reconnecting…" and the tunnel is down: the session dropped, and the system is
    /// about to dial it again. Nothing can be asked through it, so it stops first, and a refused
    /// pair brings its route back too.
    @MainActor
    func testAVPNThatIsComingBackIsTreatedLikeARunningOne() async {
        for rule in OnDemandRuleReading.allCases {
            XCTAssertEqual(PairStart.of(isConnected: false, isReconnecting: true, rule: rule, hasNetwork: true),
                           .stopThenDial, "\(rule)")
            let pick = ServerPick.of(isConnected: false, isConnecting: false, answered: false,
                                     rule: rule, hasNetwork: true)
            XCTAssertEqual(pick, .stopThenDial, "\(rule): the server is asked through a VPN that is down")
            let phone = Phone()
            phone.dialTakes = false
            let up = await phone.pick(inPlace: pick == .inPlace)
            XCTAssertFalse(up)
            XCTAssertEqual(phone.steps, ["stop and dial", "go back"])
            XCTAssertEqual(phone.tunnel, Phone.before)
            XCTAssertTrue(phone.blocks)
        }
    }

    /// Home says "Reconnecting…" and the tunnel is up again, but its server has not answered yet. An
    /// armed rule holds the traffic back meanwhile, and a stop would take it away before the server
    /// has agreed to the pair: the server is asked through that tunnel, and without an answer
    /// everything stays. Without a rule there is nothing to keep, and the VPN stops first.
    @MainActor
    func testASilentVPNStopsFirstOnlyWithoutItsRule() async {
        for rule in OnDemandRuleReading.allCases {
            let pick = ServerPick.of(isConnected: true, isConnecting: false, answered: false,
                                     rule: rule, hasNetwork: true)
            XCTAssertEqual(pick, rule == .notArmed ? .stopThenDial : .inPlace, "\(rule)")
            let phone = Phone(rule: rule)
            phone.attempt = .configRequestFailed
            let up = await phone.pick(inPlace: pick == .inPlace)
            XCTAssertEqual(up, rule == .notArmed, "\(rule)")
            XCTAssertEqual(phone.steps, rule == .notArmed ? ["stop and dial"] : ["ask"], "\(rule)")
            XCTAssertEqual(phone.tunnel, rule == .notArmed ? Phone.pair : Phone.before, "\(rule)")
            XCTAssertEqual(phone.rule, rule == .notArmed ? .armed : rule, "\(rule)")
        }
    }

    /// The way back is for a VPN that was stopped, which takes its rule away. A dial over one
    /// that is up, that is coming back or whose rule is still armed would do that instead:
    /// a pair that was not dialled for want of a network leaves such a VPN as it is.
    func testTheWayBackIsOnlyForAStoppedVPN() {
        for up in [true, false] {
            for comingBack in [true, false] {
                for rule in OnDemandRuleReading.allCases {
                    for network in [true, false] {
                        let there = PairStart.of(isConnected: up, isReconnecting: comingBack,
                                                 rule: rule, hasNetwork: network)
                        let stopped = !up && !comingBack && rule != .armed
                        XCTAssertEqual(MultiHopPick.mayGoBack(there: there, isConnecting: false), stopped,
                                       "up: \(up), coming back: \(comingBack), \(rule), network: \(network)")
                        XCTAssertFalse(MultiHopPick.mayGoBack(there: there, isConnecting: true), "another dial is out")
                    }
                }
            }
        }
    }

    /// Disconnected or signed out meanwhile: nothing more is stopped, dialled or brought back,
    /// whatever the attempt still answers.
    @MainActor
    func testADisconnectEndsThePick() async {
        var events: [LiveRebuildEvent?] = LiveRebuildEvent.allCases
        events.append(nil)
        for event in events {
            let phone = Phone()
            phone.attempt = event
            phone.disconnectsDuring = "ask"
            let up = await phone.pick()
            XCTAssertFalse(up, "\(String(describing: event))")
            XCTAssertEqual(phone.steps, ["ask"], "\(String(describing: event))")
            XCTAssertNil(phone.tunnel, "a VPN comes up after the disconnect")
        }
        let phone = Phone()
        phone.attempt = .deferralNotHonoured
        phone.disconnectsDuring = "stop and dial"
        let up = await phone.pick()
        XCTAssertFalse(up)
        XCTAssertEqual(phone.steps, ["ask", "stop and dial"])
        XCTAssertNil(phone.tunnel, "a VPN comes up after the disconnect")
    }

    /// A disconnect or a sign-out moves the count, and what the rebuild hears then is for no VPN.
    func testAnAnswerAfterADisconnectIsForNoVPN() {
        XCTAssertFalse(RebuildStanding.isOver(began: 3, now: 3))
        XCTAssertTrue(RebuildStanding.isOver(began: 3, now: 4))
    }

    /// The rebuild's own table decides where a VPN may be stopped. Only bytes of the pair, or a rule
    /// that dials it, make it the VPN.
    func testTheStepsFollowTheRebuildsTable() {
        for rule in OnDemandRuleReading.allCases {
            for event in LiveRebuildEvent.allCases {
                let step = MultiHopPick.step(after: event, rule: rule)
                XCTAssertEqual(step == .stopThenDial, LiveRebuildPolicy.directive(for: event).stopsTheTunnel, "\(event)")
                let dialled = LiveRebuildPolicy.directive(for: event) == .keepSession(.handOffToOnDemandRedial)
                    && rule.countsAsArmed
                XCTAssertEqual(step == .done, event == .newPeerHandshaked || dialled, "\(event) \(rule)")
            }
            XCTAssertEqual(MultiHopPick.step(after: nil, rule: rule), .stopThenDial)
        }
    }

    func testTheWordsWhenTheRouteBeforeIsNotKnown() {
        XCTAssertEqual(MultiHopPick.vpnIsOff(after: "This server is full."), "This server is full. The VPN is off now.")
        XCTAssertEqual(MultiHopPick.vpnIsOff(after: "Both entry and exit servers must be online"),
                       "Both entry and exit servers must be online. The VPN is off now.")
        XCTAssertEqual(MultiHopPick.vpnIsOff(after: "Server error (502)"), "Server error (502). The VPN is off now.")
        XCTAssertEqual(MultiHopPick.vpnIsOff(after: nil), "The VPN is off now.")
        XCTAssertEqual(MultiHopPick.vpnIsOff(after: ""), "The VPN is off now.")
    }

    // MARK: - The pairs that are offered

    private struct Node: RelayRetryCandidate {
        let id: String
        var name: String { id }
        var countryCode: String
        var city = ""
        var load: Int32 = 10
        var isOnline = true
        var accessible = true
    }

    /// Our server gives no pair in one country, so the screen does not offer it.
    func testAPairInOneCountryIsNotOffered() {
        func fault(_ entry: Node, _ exit: Node) -> MultiHopPick.Fault? { MultiHopPick.fault(entry: entry, exit: exit) }
        let berlin = Node(id: "de-1", countryCode: "DE"), frankfurt = Node(id: "de-2", countryCode: "de")
        let amsterdam = Node(id: "nl-1", countryCode: "NL")
        XCTAssertNil(fault(berlin, amsterdam))
        XCTAssertNil(fault(amsterdam, berlin))
        XCTAssertEqual(fault(berlin, berlin), .sameServer)
        XCTAssertEqual(fault(berlin, frankfurt), .sameCountry)
        XCTAssertEqual(fault(frankfurt, berlin), .sameCountry)
        // A list that names no country: the server judges.
        XCTAssertNil(fault(Node(id: "a", countryCode: ""), Node(id: "b", countryCode: "")))
        XCTAssertNil(fault(Node(id: "a", countryCode: ""), berlin))
        XCTAssertEqual(MultiHopPick.Fault.allCases.map(\.message), [
            "Entry and exit must be different servers.",
            "Entry and exit must be in different countries.",
        ])
    }

    // MARK: - The app uses it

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

    /// The screen's button goes to the way that asks first, and not for a pair in one country.
    func testTheScreenAsksBeforeAnythingIsStopped() throws {
        let screen = try code("iosApp/Views/MultiHopView.swift")
        XCTAssertTrue(screen.contains("await vpnVM.switchToMultiHop(entry: entry, exit: exit)"))
        XCTAssertFalse(screen.contains("vpnVM.connectMultiHop("), "this one stops the running VPN first")
        let fault = try member("private var pairFault: MultiHopPick.Fault? {", in: screen)
        XCTAssertTrue(fault.contains("return MultiHopPick.fault(entry: e, exit: x)"))
        let may = try member("private var canConnect: Bool {", in: screen)
        XCTAssertTrue(may.contains("&& pairFault == nil &&"))
        XCTAssertTrue(screen.contains("if let fault = pairFault {\n            Text(fault.message)"))
        XCTAssertTrue(screen.contains("ErrorBanner(vpnVM.wordsAfterPair(message),"), "it does not follow the VPN")
    }

    func testThePairIsSwappedInOnTheRunningSession() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let pick = try member("func switchToMultiHop(entry: ServerInfo, exit: ServerInfo) async -> Bool {", in: vm)
        assertInOrder(["guard TunnelDialGate.mayStartDial(", "pairStoppedVPN = false",
                       "let start = PairStart.of(isConnected: isConnected, isReconnecting: isReconnecting, rule: onDemandRule, hasNetwork: phoneHasNetwork)",
                       "guard start != .notNow else { return await connectMultiHop(entry: entry, exit: exit) }",
                       "let pick = ServerPick.of(", "putRouteBack() let former = runningTarget",
                       "relayRetryBudget.refill() relayRetryGeneration &+= 1 relayRecovery = nil relayOffer = nil error = nil",
                       "guard start == .stopThenDial else { return await connectMultiHop(entry: entry, exit: exit) }",
                       "let generation = relayRetryGeneration",
                       "MultiHopPick.run( inPlace: pick == .inPlace,",
                       "let event = await rebuildLive(.multiHop(entry: entry, exit: exit), cause: .multiHopPick,",
                       "if MultiHopPick.step(after: event, rule: onDemandRule) == .stopThenDial { isSwitching = false } return event }",
                       "rule: { onDemandRule },",
                       "isWanted: { generation == relayRetryGeneration },",
                       "dial: { await connectMultiHop(entry: entry, exit: exit) },",
                       "goBack: { await dialAgain(former) })"], in: pick)
        XCTAssertFalse(pick.contains("vpnManager."), "the running VPN is touched outside the order")
        let rebuild = try member("private func rebuildLive(_ target: RebuildTarget, cause: LiveRebuildCause,", in: vm)
        XCTAssertEqual(rebuild.components(separatedBy: "if cause == .multiHopPick { return nil }").count - 1, 2,
                       "a rebuild that cannot begin stops the VPN behind the order's back")
        let finish = try member("private func finishRebuild(_ event: LiveRebuildEvent, _ ctx: RebuildContext) async -> Bool {",
                                in: vm)
        assertInOrder(["case .legacyDisconnectFirst(", "if ctx.cause == .multiHopPick { reapplyQueued = false return true }",
                       "legacyRebuild(ctx.target)"], in: finish)
    }

    /// No pair is named and no key installed over a disconnect or a sign-out, and a failure that
    /// comes after it is not shown: asked after the request and after the swap, with no wait between
    /// the question and the naming.
    func testNoPairIsNamedAfterADisconnect() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let attempt = try member("private func attemptRebuild(_ ctx: inout RebuildContext) async -> LiveRebuildEvent {",
                                 in: vm)
        let asked = "guard !isOver(ctx) else { return .sessionGoneBeforeSwap }"
        assertInOrder(["config = try await api.getMultiHopConfig(",
                       "} catch where isOver(ctx) { return .configRequestFailed } catch let apiError as APIError",
                       "ctx.newConfig = config", asked, "setActiveKeyId(newKeyId)", "activeMultiHop = pair",
                       "try await vpnManager.swapConfig(config: config)",
                       "} catch where isOver(ctx) { return .sessionGoneBeforeSwap } catch let swapError {",
                       "return .swapFailed }", asked, "return await awaitNewPeerHandshake()"], in: attempt)
        let question = try XCTUnwrap(attempt.range(of: asked))
        let naming = try XCTUnwrap(attempt.range(of: "activeMultiHop = pair"))
        guard question.upperBound < naming.lowerBound else { return XCTFail("the pair is named before the question") }
        XCTAssertFalse(attempt[question.upperBound..<naming.lowerBound].contains("await"), "a disconnect fits in between")
    }

    /// A disconnect or a sign-out while the new server has yet to answer, or while the one before is
    /// put back, ends the rebuild without a word: its ending asks before it reads the table, and
    /// after each wait of the way back. Only the new key is released.
    func testADisconnectEndsTheRebuildWithoutAWord() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let over = try member("private func isOver(_ ctx: RebuildContext) -> Bool {", in: vm)
        XCTAssertTrue(over.contains("RebuildStanding.isOver(began: ctx.generation, now: relayRetryGeneration)"))
        let rebuild = try member("private func rebuildLive(_ target: RebuildTarget, cause: LiveRebuildCause,", in: vm)
        assertInOrder(["RebuildContext(target: target, cause: cause, generation: relayRetryGeneration,",
                       "let event = await attemptRebuild(&ctx) flagsOwnedElsewhere = await finishRebuild(event, ctx)"],
                      in: rebuild)
        let finish = try member("private func finishRebuild(_ event: LiveRebuildEvent, _ ctx: RebuildContext) async -> Bool {",
                                in: vm)
        XCTAssertTrue(finish.contains("async -> Bool { guard !isOver(ctx) else { if let newId = ctx.newConfig?.keyId { release(keyId: newId) } return false } let directive ="),
                      "something runs before the disconnect is seen")
        XCTAssertEqual(vm.components(separatedBy: "HandshakeArm.connectionEndedNotice").count - 1, 1)
        XCTAssertTrue(finish.contains("error = HandshakeArm.connectionEndedNotice"), "said where nobody asks")
        let ends = "guard !isOver(ctx) else { return await finishRebuild(event, ctx) }"
        assertInOrder(["settleTicks += 1 } \(ends) do { try await vpnManager.restoreProfile(ctx.snapshot)",
                       "finishRebuild(.revertFailed(persistedProfileIsOld: false), ctx) } \(ends)",
                       "setActiveKeyId(ctx.oldKeyId)"], in: finish)
        for ending in ["func disconnect() {", "func disconnectForSignOut() async -> SignOutRelease? {",
                       "func tearDownForAccountDeletion() -> Bool {"] {
            XCTAssertTrue(try member(ending, in: vm).contains("relayRetryGeneration &+= 1"), ending)
        }
    }

    /// The new key's route is the pair's from the swap on, also for an app that is closed right
    /// after it. When the pair does not take, the VPN before it is named again.
    func testThePairIsNamedWithItsKey() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let attempt = try member("private func attemptRebuild(_ ctx: inout RebuildContext) async -> LiveRebuildEvent {",
                                 in: vm)
        assertInOrder(["setActiveKeyId(newKeyId) if case .multiHop(let entry, let exit) = target {",
                       "ctx.swappedPair = pair activeMultiHop = pair }", "try await vpnManager.swapConfig(config: config)"],
                      in: attempt)
        let finish = try member("private func finishRebuild(_ event: LiveRebuildEvent, _ ctx: RebuildContext) async -> Bool {",
                                in: vm)
        assertInOrder(["case .commitNew:", "case .multiHop(let entry, let exit):",
                       "connectedServerId = entry.id keepHeartbeatRoute() }", "case .revertToOld:"], in: finish)
        let back = try member("private func putBackRouteKnowledge(_ ctx: RebuildContext) {", in: vm)
        assertInOrder(["if let pair = ctx.swappedPair, activeMultiHop == pair { activeMultiHop = ctx.oldPair connectedServerId = ctx.oldServerId }",
                       "guard !ctx.oldRouteKnown else { keepHeartbeatRoute() return }"], in: back)
    }

    /// The route the stopped VPN had, never the app's own pick, and the refusal stays on screen.
    func testTheWayBackDialsTheRouteBefore() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let route = try member("private var runningTarget: RebuildTarget? {", in: vm)
        assertInOrder(["guard runningRoute == .known else { return nil }", "if let pair = activeMultiHop {",
                       "selectedServer.map { .single($0) }"], in: route)
        let back = try member("private func dialAgain(_ former: RebuildTarget?) async {", in: vm)
        assertInOrder(["let there = PairStart.of(isConnected: isConnected, isReconnecting: isReconnecting, rule: onDemandRule, hasNetwork: phoneHasNetwork)",
                       "guard MultiHopPick.mayGoBack(there: there, isConnecting: isConnecting) else { return } pairStoppedVPN = true let why = error",
                       "error = MultiHopPick.vpnIsOff(after: why) return }",
                       "connect(userInitiated: false)",
                       "await connectMultiHop(entry: entry, exit: exit)",
                       "if generation == relayRetryGeneration, error == nil { error = why }"], in: back)
        let words = try member("func wordsAfterPair(_ why: String) -> String {", in: vm)
        XCTAssertTrue(words.contains("MultiHopPick.words(after: why, wasStopped: pairStoppedVPN, isThere: isConnected || isConnecting || isReconnecting || isSwitching || relayRecovery != nil)"))
    }
}
