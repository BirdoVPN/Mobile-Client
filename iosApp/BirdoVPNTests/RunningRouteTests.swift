import XCTest

/// iOS closes the app while the VPN runs on. The app that starts again leaves that VPN on its
/// route, and names its server only when it knows it. `RunningRoute` holds the rule and is
/// run here; VpnViewModel and the screens cannot be compiled into this bundle, so their
/// source is read.
final class RunningRouteTests: XCTestCase {

    // MARK: - The rule

    private struct Node: RelayRetryCandidate {
        let id: String
        var name: String { id }
        var countryCode = "DE"
        var city = "Frankfurt"
        var load: Int32 = 50
        var isOnline = true
        var accessible = true
    }

    /// nl-1 is what the app picks by itself: the least load.
    private let list = [Node(id: "de-1"), Node(id: "de-2"),
                        Node(id: "nl-1", countryCode: "NL", city: "Amsterdam", load: 1)]

    private let single = HeartbeatRoute(keyId: "key-a", serverId: "de-1", automatic: false,
                                        entryId: nil, exitId: nil, pairRoute: nil)
    private let pair = HeartbeatRoute(keyId: "key-a", serverId: nil, automatic: false,
                                      entryId: "de-2", exitId: "nl-1", pairRoute: "DE -> NL")

    /// What the app knows after a start, the rule and the kept route's own `match` together:
    /// the list is there or not.
    private func afterStart(kept: HeartbeatRoute?, list: [Node]) -> RunningRoute {
        var routeKeyId: String?
        var left = kept
        if let kept, kept.keyId == "key-a", !list.isEmpty {
            switch kept.match(in: list) {
            case .single, .pair:
                routeKeyId = "key-a"
                left = nil
            case .unlisted:
                break
            }
        }
        return RunningRoute.of(activeKeyId: "key-a", routeKeyId: routeKeyId, kept: left, listLoaded: !list.isEmpty)
    }

    func testAfterAStartTheRouteIsKnownOnlyFromWhatWasKept() {
        for route in [single, pair] {
            XCTAssertEqual(afterStart(kept: route, list: list), .known)
            XCTAssertEqual(afterStart(kept: route, list: []), .waitsForList)
            XCTAssertEqual(afterStart(kept: route, list: [list[2]]), .notKnown, "its server is gone from the list")
        }
        XCTAssertEqual(afterStart(kept: nil, list: list), .notKnown, "a version that kept no route dialled it")
        XCTAssertEqual(afterStart(kept: nil, list: []), .notKnown)
    }

    /// A version before 1.4.43 could keep the server that was tapped last for one the VPN never
    /// went to. What it kept has no mark: it names no server, so a tap on that server switches to
    /// it, and a changed setting does not dial it.
    func testARouteWithoutTheMarkNamesNoServer() throws {
        for kept in [#"{"keyId":"key-a","serverId":"de-1","automatic":false}"#,
                     #"{"keyId":"key-a","automatic":false,"entryId":"de-2","exitId":"nl-1","pairRoute":"DE -> NL"}"#] {
            let old = try JSONDecoder().decode(HeartbeatRoute.self, from: Data(kept.utf8))
            XCTAssertNil(old.namesItsServer)
            XCTAssertNil(old.nodeId, "a server is named that the VPN may not use")
            for listLoaded in [false, true] {
                let route = RunningRoute.of(activeKeyId: "key-a", routeKeyId: nil, kept: old, listLoaded: listLoaded)
                XCTAssertEqual(route, .notKnown)
                XCTAssertEqual(route.settingsStep(signedIn: true), .nextConnect)
            }
        }
        // This version writes the mark, and reads it back.
        for route in [single, pair] {
            let kept = try JSONDecoder().decode(HeartbeatRoute.self, from: JSONEncoder().encode(route))
            XCTAssertEqual(kept.namesItsServer, true)
            XCTAssertEqual(kept.nodeId, route.nodeId)
        }
    }

    /// Only the name goes. When our server asks for a new key, or its server has gone, the app
    /// goes by the same server and pick, or the same pair, as with a route that has the mark. When
    /// all is well, or it is over, the route stays without the mark, and the VPN goes on or ends.
    func testTheHeartbeatGoesByARouteWithoutTheMark() {
        for marked in [single, pair] {
            var old = marked
            old.namesItsServer = nil
            for outcome in [HeartbeatOutcome.rebuild, .moveServer] {
                var route = old
                route.trust(for: outcome)
                XCTAssertEqual(route, marked)
                XCTAssertEqual(HeartbeatRouting.carry(outcome, knowing: knowledge(of: route, in: list)), outcome)
                XCTAssertNil(HeartbeatRouting.carry(outcome, knowing: knowledge(of: route, in: [])), "it waits for the list")
            }
            for outcome in [HeartbeatOutcome.keep(nodeOffline: false, grace: nil), .end(.revoked), .end(.quotaExceeded)] {
                var route = old
                route.trust(for: outcome)
                XCTAssertEqual(route, old)
                XCTAssertEqual(HeartbeatRouting.carry(outcome, knowing: knowledge(of: route, in: list)), outcome)
            }
        }
    }

    /// The steps of `heartbeatRouteKnowledge` after a start of the app.
    private func knowledge(of kept: HeartbeatRoute, in list: [Node]) -> HeartbeatRouteKnowledge {
        guard kept.namesItsServer == true else { return .unknown }
        guard !list.isEmpty else { return .pending }
        if case .unlisted = kept.match(in: list) { return .unlisted(pair: kept.isPair) }
        return .known
    }

    func testOnlyTheRouteOfThisVeryConnectionCounts() {
        let other = HeartbeatRoute(keyId: "key-b", serverId: "de-1", automatic: false,
                                   entryId: nil, exitId: nil, pairRoute: nil)
        XCTAssertEqual(RunningRoute.of(activeKeyId: "key-a", routeKeyId: "key-a", kept: nil, listLoaded: false), .known)
        XCTAssertEqual(RunningRoute.of(activeKeyId: "key-a", routeKeyId: "key-b", kept: nil, listLoaded: true), .notKnown)
        XCTAssertEqual(RunningRoute.of(activeKeyId: "key-a", routeKeyId: nil, kept: other, listLoaded: false), .notKnown)
        XCTAssertEqual(RunningRoute.of(activeKeyId: nil, routeKeyId: nil, kept: single, listLoaded: false), .notKnown,
                       "without a handle nothing is known")
    }

    func testAChangedSettingRebuildsOnlyAKnownRoute() {
        XCTAssertEqual(RunningRoute.known.settingsStep(signedIn: true), .rebuild)
        XCTAssertEqual(RunningRoute.waitsForList.settingsStep(signedIn: true), .waitForList)
        XCTAssertEqual(RunningRoute.notKnown.settingsStep(signedIn: true), .nextConnect)
        for route in RunningRoute.allCases {
            XCTAssertEqual(route.settingsStep(signedIn: false), .nextConnect, "signed out, the server gives no route")
        }
    }

    func testTheAppSaysWhenASettingApplies() {
        XCTAssertNil(RunningRoute.SettingsStep.rebuild.note, "a rebuild has its own words")
        XCTAssertEqual(RunningRoute.SettingsStep.waitForList.note, "Saved. This applies once the server list has loaded.")
        XCTAssertEqual(RunningRoute.SettingsStep.nextConnect.note, "Saved. This applies when you next connect.")
    }

    func testTheSelectionIsNamedForTheRunningVPNOnlyWhenItIsItsServer() {
        for route in RunningRoute.allCases {
            for isPair in [false, true] {
                XCTAssertTrue(route.namesTheSelection(vpnUpOrComing: false, pair: isPair),
                              "with the VPN off the selection is the next connect's")
                XCTAssertEqual(route.namesTheSelection(vpnUpOrComing: true, pair: isPair), route == .known && !isPair)
            }
        }
        XCTAssertEqual(RunningRoute.cardWord(.protected), "Connected")
        XCTAssertEqual(RunningRoute.cardWord(.connecting), "Connecting…")
        XCTAssertEqual(RunningRoute.cardWord(.disconnected), "Select Server")
    }

    /// What the app holds of its servers, around the rule and the kept route's `match`: the
    /// steps of `selectServer`, `putRouteBack` and `shownServer`.
    private struct Held {
        var selected: String
        let list: [Node]
        private var routeKeyId: String? = "key-a"
        private var kept: HeartbeatRoute?

        init(selected: String, list: [Node]) {
            self.selected = selected
            self.list = list
        }

        mutating func pick(_ server: String, keptAtTheConnect route: HeartbeatRoute?) {
            if routeKeyId == "key-a" {
                routeKeyId = nil
                kept = route
            }
            selected = server
        }

        mutating func vpnComesBack() {
            guard routeKeyId == nil, let kept, case .single(let server) = kept.match(in: list) else { return }
            selected = server.id
            routeKeyId = "key-a"
            self.kept = nil
        }

        func shown(vpnUpOrComing: Bool) -> String? {
            let route = RunningRoute.of(activeKeyId: "key-a", routeKeyId: routeKeyId, kept: kept, listLoaded: true)
            if route.namesTheSelection(vpnUpOrComing: vpnUpOrComing, pair: false) { return selected }
            guard let kept, case .single(let server) = kept.match(in: list) else { return nil }
            return server.id
        }
    }

    /// A server picked while the VPN is down is the next connect's. iOS can start the last VPN
    /// again by itself, and the screens then name the server that one was dialled to.
    func testAPickForTheNextConnectIsNotTheRunningServer() {
        var app = Held(selected: "de-1", list: list)
        app.pick("nl-1", keptAtTheConnect: single)
        XCTAssertEqual(app.shown(vpnUpOrComing: false), "nl-1", "with the VPN off the pick counts")
        XCTAssertEqual(app.shown(vpnUpOrComing: true), "de-1", "the pick is named for the running VPN")
        app.pick("de-2", keptAtTheConnect: nil)
        XCTAssertEqual(app.shown(vpnUpOrComing: true), "de-1", "a second pick forgets the running VPN's server")
        app.vpnComesBack()
        XCTAssertEqual(app.selected, "de-1")
        XCTAssertEqual(app.shown(vpnUpOrComing: true), "de-1")
        // Nothing was kept: no name, never the pick's.
        var other = Held(selected: "de-1", list: list)
        other.pick("nl-1", keptAtTheConnect: nil)
        XCTAssertNil(other.shown(vpnUpOrComing: true))
    }

    /// The same for a tap without a network while the system brings the VPN back.
    func testATapWithoutANetworkIsNotNamedForTheRunningVPN() {
        XCTAssertEqual(ServerPick.of(isConnected: false, isConnecting: false, answered: false,
                                     rule: .armed, hasNetwork: false), .nextConnect)
        var app = Held(selected: "de-1", list: list)
        app.pick("nl-1", keptAtTheConnect: single)
        XCTAssertEqual(app.selected, "nl-1")
        XCTAssertEqual(app.shown(vpnUpOrComing: true), "de-1")
        // The network is back, and the system dials.
        app.vpnComesBack()
        XCTAssertEqual(app.shown(vpnUpOrComing: true), "de-1")
    }

    func testTheNodeOfAKeptRoute() {
        XCTAssertEqual(single.nodeId, "de-1")
        XCTAssertEqual(pair.nodeId, "de-2", "a phone talks to the entry")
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

    /// The first setting changed after such a start: the route comes back before anything is
    /// chosen, and without it nothing is dialled.
    func testAChangedSettingAsksForTheRouteFirst() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let reapply = try member("func reapplySettings() {", in: vm)
        assertInOrder(["SettingsReapplyGate.decide(",
                       "putRouteBack() let step = runningRoute.settingsStep(signedIn: hasSession) settingsNote = step.note",
                       "case .waitForList:", "reapplyQueued = true if !isLoadingServers { loadServers() } return",
                       "case .nextConnect:", "next connect\") return } guard activeMultiHop != nil || selectedServer != nil",
                       "target = .multiHop(", "target = .single(server)", "isReapplyingSettings = true"], in: reapply)
        XCTAssertEqual(count("settingsStep(", in: vm), 1)
        let route = try member("private var runningRoute: RunningRoute {", in: vm)
        XCTAssertTrue(route.contains("RunningRoute.of(activeKeyId: activeKeyId, routeKeyId: routeKeyId, kept: keptRoute, listLoaded: !servers.isEmpty)"))
    }

    /// The list and the first report of iOS come in either order. Whichever is second puts the
    /// route back, before the app's own pick and before the server is named.
    func testTheRouteComesBackBeforeTheAppsOwnPick() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let load = try member("func loadServers(forceRefresh: Bool = false) {", in: vm)
        assertInOrder(["servers = list", "putRouteBack()", "if selectedServer == nil {",
                       "selectionOrigin = .automatic", "applyQueuedReapply()", "} catch {"], in: load)
        let status = try member("private func handleStatusChange(_ status: NEVPNStatus) {", in: vm)
        assertInOrder(["case .connected:", "isConnected = true", "putRouteBack()",
                       "connectedServerId = activeMultiHop?.entry.id ?? selectedServer?.id keepHeartbeatRoute()",
                       "if runningRoute != .known { connectedServerId = keptRoute?.nodeId }",
                       "case .reasserting: isConnecting = true putRouteBack()",
                       "case .connecting:", "isConnecting = true putRouteBack()",
                       "case .disconnected, .invalid:"], in: status)
    }

    /// A pick, and the answer of a dial for a server that is not selected any more, leave the
    /// route of the key beside the selection, before that changes and before the tunnel starts.
    func testAPickLeavesTheRouteOfTheLastVPNKept() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let pick = try member("func selectServer(_ server: ServerInfo) {", in: vm)
        assertInOrder(["guard server.accessible else { return }",
                       "if server.id != selectedServer?.id, activeMultiHop == nil, let keyId = activeKeyId, routeKeyId == keyId { setRouteAside(storedRoute(for: keyId)) }",
                       "selectedServer = server"], in: pick)
        let connect = try member("func connect(userInitiated: Bool = true) {", in: vm)
        assertInOrder(["let automatic = selectionOrigin == .automatic", "guard standing(of: dial) == .wanted else {",
                       "setActiveKeyId(config.keyId) if selectedServer?.id != server.id, let keyId = config.keyId { setRouteAside(HeartbeatRoute(keyId: keyId, serverId: server.id, automatic: automatic,",
                       "try await startTunnel(config, for: dial)"], in: connect)
        let aside = try member("private func setRouteAside(_ route: HeartbeatRoute?) {", in: vm)
        XCTAssertTrue(aside.contains("routeKeyId = nil keptRoute = route"))
        let kept = try member("private var keptServer: ServerInfo? {", in: vm)
        XCTAssertTrue(kept.contains(
            "guard let route = keptRoute, route.keyId == activeKeyId, case .single(let server) = route.match(in: servers) else { return nil } return server"))
    }

    /// Only for a VPN that is up or coming up, and only while the app has no dial of its own
    /// out. It dials nothing, and a server that is gone changes nothing about the pick.
    func testPuttingTheRouteBackDialsNothing() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let back = try member("private func putRouteBack() {", in: vm)
        XCTAssertTrue(back.contains(
            "guard let keyId = activeKeyId, routeKeyId != keyId, !appDialWaits, !servers.isEmpty, !isSwitching, !isRebuildingLive, !isTearingDownForRedial, isConnected || isConnecting || isReconnecting else { return }"),
            "a list that comes in while a switch is out would take the tapped server away")
        XCTAssertTrue(back.contains(
            "let pick = selectionOrigin if heartbeatRouteKnowledge(for: keyId) != .known { selectionOrigin = pick }"))
        for dial in ["connect(", "ebuildLive(", "Rebuild(", "vpnManager", "api."] {
            XCTAssertFalse(back.contains(dial), "putting the route back dials: \(dial)")
        }
    }

    /// A kept route without the mark is put back only for the rebuild or the move the server asks
    /// for. A heartbeat that says all is well does not make it the running VPN's.
    func testARouteWithoutTheMarkIsOnlyForARebuildOrAMove() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let knows = try member("private func heartbeatRouteKnowledge(for keyId: String", in: vm)
        assertInOrder(["route.keyId == keyId else { return .unknown }",
                       "guard route.namesItsServer == true else { return .unknown }",
                       "route.match(in:", "selectedServer = server"], in: knows)
        let kept = try member("private var keptServer: ServerInfo? {", in: vm)
        XCTAssertTrue(kept.contains("ServerInfo? { guard keptRoute?.namesItsServer == true else { return nil }"))
        XCTAssertEqual(count("namesItsServer", in: vm), 2, "more than the name depends on the mark")
        let beat = try member("private func sendHeartbeat() async {", in: vm)
        assertInOrder(["keptRoute?.trust(for: HeartbeatPolicy.outcome(of: result, sinceLastOk: sinceLastOk, multiHop: activeMultiHop != nil, now: now))",
                       "let route = heartbeatRouteKnowledge(for: keyId)"], in: beat)
        let handOff = try member("private func actOnTunnelHeartbeat() {", in: vm)
        assertInOrder(["keptRoute?.trust(for: handOff.verdict.hostOutcome(multiHop: activeMultiHop != nil))",
                       "let route = heartbeatRouteKnowledge(for: handOff.keyId"], in: handOff)
        XCTAssertEqual(count(".trust(for:", in: vm), 2)
    }

    /// The tunnel and the kill switch know nothing of the mark: they go on as before.
    func testTheTunnelAndTheKillSwitchNeverAskForTheMark() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let tunnel = try SwiftSourceScan.packetTunnelSources(iosRoot: root)
        XCTAssertTrue(tunnel.contains("PacketTunnel/PacketTunnelProvider.swift"))
        for path in tunnel + ["iosApp/Services/VPNManager.swift", "iosApp/ViewModels/SettingsViewModel.swift"] {
            let source = try code(path)
            for word in ["namesItsServer", "HeartbeatRoute", "RunningRoute"] {
                XCTAssertFalse(source.contains(word), "\(path) asks for the route: \(word)")
            }
        }
    }

    /// Until the server has answered a dial of the app's own, `activeKeyId` is the session
    /// before it, so its kept route says nothing.
    func testADialOfTheAppsOwnIsNotAskedAboutTheLastRoute() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let connect = try member("func connect(userInitiated: Bool = true) {", in: vm)
        assertInOrder(["settingsNote = nil appDialWaits = true isConnecting = true", "api.getConnectConfig(",
                       "reportUnauthorized(error) appDialWaits = false isConnecting = false"], in: connect)
        let multiHop = try member("func connectMultiHop(entry: ServerInfo, exit: ServerInfo) async -> Bool {", in: vm)
        assertInOrder(["settingsNote = nil appDialWaits = true isConnecting = true", "api.getMultiHopConfig(",
                       "reportUnauthorized(error) appDialWaits = false isConnecting = false"], in: multiHop)
        let setKey = try member("private func setActiveKeyId(_ keyId: String?) {", in: vm)
        XCTAssertTrue(setKey.contains("appDialWaits = false"))
        XCTAssertEqual(count("appDialWaits = true", in: vm), 2)
    }

    /// A tap on another server: a pair refuses it also when the app only knows that it is a
    /// pair, and a switch that does not take goes back to the server of the running VPN.
    func testATapOnAnotherServerGuessesNothing() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let tap = try member("func selectServerLive(_ server: ServerInfo) {", in: vm)
        assertInOrder(["if activeMultiHop != nil { error = MultiHopSwitchRefusal.message return }",
                       "if runsKeptPair { error = MultiHopSwitchRefusal.message return }",
                       "let previous = runningRoute == .known ? selectedServer : nil selectedServer = server",
                       "revertSelectionTo: previous)"], in: tap)
        let kept = try member("var runsKeptPair: Bool {", in: vm)
        XCTAssertTrue(kept.contains("keptRoute?.isPair == true && !appDialWaits && (isConnected || isConnecting || isReconnecting)"))
        let list = try code("iosApp/Views/ServerListView.swift")
        let refused = try member("private var switchRefused: Bool {", in: list)
        XCTAssertTrue(refused.contains("multiHopUp: vpnVM.runsKeptPair)"), "the list says nothing after the tap")
    }

    /// "Trying another server" starts from the failed server. The app's own pick is not one.
    func testNoOtherServerIsTriedFromAGuess() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let retry = try member("private func retryOnAnotherRelay() -> Bool {", in: vm)
        assertInOrder(["guard activeMultiHop == nil, runningRoute == .known,", "else { return false }",
                       "RelayRetry.plan("], in: retry)
    }

    /// A rebuild that did not take gives the old key back, with what was known of its route
    /// before and no more.
    func testARebuildThatDoesNotTakeLearnsNothing() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let rebuild = try member("private func rebuildLive(_ target: RebuildTarget, cause: LiveRebuildCause,", in: vm)
        assertInOrder(["oldRouteKnown: runningRoute == .known, oldKeptRoute: keptRoute,", "await attemptRebuild(&ctx)"],
                      in: rebuild)
        let finish = try member("private func finishRebuild(_ event: LiveRebuildEvent, _ ctx: RebuildContext) async -> Bool {", in: vm)
        assertInOrder(["case .releaseNewKey:", "setActiveKeyId(ctx.oldKeyId)", "putBackRouteKnowledge(ctx)", "return false",
                       "case .revertToOld:", "setActiveKeyId(ctx.oldKeyId)", "putBackRouteKnowledge(ctx)", "return false",
                       "case .stayFailedClosed(", "setActiveKeyId(ctx.oldKeyId)", "putBackRouteKnowledge(ctx)",
                       "} else if let newId"], in: finish)
        XCTAssertEqual(count("setActiveKeyId(ctx.oldKeyId)", in: vm), 3, "a new place that gives the old key back")
        let back = try member("private func putBackRouteKnowledge(_ ctx: RebuildContext) {", in: vm)
        assertInOrder(["guard !ctx.oldRouteKnown else { keepHeartbeatRoute() return }",
                       "routeKeyId = nil keptRoute = ctx.oldKeptRoute connectedServerId = keptRoute?.nodeId",
                       "if let keptRoute { store(keptRoute) }"], in: back)
    }

    /// The note goes with the next connection, and not before.
    func testTheNoteStandsUntilTheSettingApplies() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let reset = try member("private func resetSessionState() {", in: vm)
        XCTAssertTrue(reset.contains("settingsNote = nil"))
        XCTAssertEqual(count("settingsNote = nil", in: vm), 5,
                       "connect, Multi-Hop connect, the end, a new connection, a rebuild for a sign-in")
        let status = try member("private func handleStatusChange(_ status: NEVPNStatus) {", in: vm)
        assertInOrder(["case .disconnected, .invalid:", "watch(.disconnected)",
                       "if !isReconnecting, settingsNote != nil { settingsNote = RunningRoute.SettingsStep.nextConnect.note }",
                       "case .disconnecting:"], in: status)
        let drop = try member("private func dropSettingsNote() {", in: vm)
        XCTAssertTrue(drop.contains("if !vpnManager.liveProfileNeedsRestart { settingsNote = nil }"))
        XCTAssertEqual(count("dropSettingsNote()", in: vm), 3, "declared, a rebuild that took, a quiet redial")
    }

    /// Home, Profile and the list name the running VPN's server, or none. Only "Switching"
    /// is about the server that was tapped.
    func testTheScreensNameNoGuess() throws {
        for view in ["HomeView", "ProfileView"] {
            let screen = try code("iosApp/Views/\(view).swift")
            XCTAssertEqual(count("vpnVM.selectedServer", in: screen), 0, view)
        }
        let list = try code("iosApp/Views/ServerListView.swift")
        XCTAssertEqual(count("vpnVM.selectedServer", in: list), 1)
        XCTAssertTrue(list.contains("isSelected: server.id == vpnVM.shownServer?.id,"))
        let home = try code("iosApp/Views/HomeView.swift")
        XCTAssertTrue(home.contains("vpnVM.shownServer?.name ?? RunningRoute.cardWord(vpnVM.tunnelPhase)"))
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let shown = try member("var shownServer: ServerInfo? {", in: vm)
        assertInOrder(["(isConnected || isConnecting || isReconnecting) && !isSwitching && !appDialWaits",
                       "runningRoute.namesTheSelection(vpnUpOrComing: vpnUpOrComing, pair: activeMultiHop != nil) ? selectedServer : keptServer"],
                      in: shown)
        let profile = try code("iosApp/Views/ProfileView.swift")
        let detail = try member("private var connectionDetail: String {", in: profile)
        assertInOrder(["case .protected:", "vpnVM.activeMultiHop", "vpnVM.shownServer", "return \"Connected\"",
                       "case .connecting:", "vpnVM.shownServer?.name"], in: detail)
        assertInOrder(["Text(connectionDetail)", ".accessibilityLabel(connectionDetail.replacingOccurrences(of: \" → \", with: \" to \"))",
                       "Image(systemName: \"shield\")"], in: profile)
    }

    /// The note is on the screens where a setting is changed and on Home, and is said once.
    func testTheNoteIsShownWhereASettingIsChanged() throws {
        for view in ["SettingsView", "VpnSettingsView"] {
            let screen = try code("iosApp/Views/\(view).swift")
            XCTAssertEqual(count(".settingsNote(vpnVM.settingsNote)", in: screen), 1, view)
        }
        let home = try code("iosApp/Views/HomeView.swift")
        let panel = try member("private var bottomPanel: some View {", in: home)
        XCTAssertTrue(panel.contains("if let note = vpnVM.settingsNote { SettingsNoteBanner(note)"))
        let root = try code("iosApp/ContentView.swift")
        XCTAssertEqual(count(".onChange(of: vpnVM.settingsNote)", in: root), 1)
        XCTAssertEqual(count("AccessibilityAnnouncer.post(note)", in: root), 1)
        let banner = try code("iosApp/Views/Components/SettingsNoteBanner.swift")
        XCTAssertFalse(banner.contains("nnounce"), "every mounted tab would say it")
        XCTAssertTrue(banner.contains("safeAreaInset(edge: .bottom"), "an overlay covers the rows for the whole session")
    }

    /// The kill switch is no such setting. It changes no route and takes effect at once,
    /// known route or not.
    func testTheKillSwitchNeverWaitsForTheRoute() throws {
        let settings = try code("iosApp/ViewModels/SettingsViewModel.swift")
        let commit = try member("private func commitKillSwitch(_ enabled: Bool) {", in: settings)
        assertInOrder(["persist(\"kill_switch\", enabled)", "vpnManager.applyKillSwitchFlag(enabled)"], in: commit)
        for detour in ["eapply", "vpnVM", "RunningRoute", "Task", "await"] {
            XCTAssertFalse(commit.contains(detour), "the kill switch waits: \(detour)")
        }
        let manager = try code("iosApp/Services/VPNManager.swift")
        XCTAssertFalse(manager.contains("RunningRoute"), "the kill switch asks for the route")
    }
}
