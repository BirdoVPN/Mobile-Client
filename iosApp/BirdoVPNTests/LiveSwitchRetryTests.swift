import XCTest

/// MR-2624 [IOS-LIVE-SWITCH-SAME-COUNTRY-RETRY]: a live IN-PLACE server switch
/// whose NEW server never answers its first handshake gets exactly ONE retry,
/// on another eligible server in the SAME country as the server switched TO;
/// never abroad. With nothing eligible there, no retry: the switch ends as it
/// did before (the previous location kept, with its message).
///
/// Owner rule, 2026-12-02 (final). The same rule as a fresh connect's
/// (MR-2514), Desktop's and Android's (Mobile #675, MR-2595 L2).
///
/// The decisions are pure (`LiveSwitchRetry`, `LiveSwitchRetryCounts`,
/// LiveRebuild.swift) and pinned here. `VpnViewModel`, which carries them
/// out, cannot be compiled into this bundle, so how it is wired is pinned as
/// source text at the end, as RelayRetryTests and HeartbeatPolicyTests do.
final class LiveSwitchRetryTests: XCTestCase {

    private struct Node: RelayRetryCandidate {
        let id: String
        var name: String { id }
        var countryCode = "DE"
        var city = "Frankfurt"
        var load: Int32 = 10
        var isOnline = true
        var accessible = true
    }

    /// `birdo-infra:deploy/fleet-nodes.conf`, as RelayRetryTests has it:
    /// 10 relays, 10 cities, 9 countries; only the United States has two.
    private var fleet: [Node] {
        [Node(id: "ams", countryCode: "NL", city: "Amsterdam", load: 30),
         Node(id: "fra", countryCode: "DE", city: "Frankfurt", load: 10),
         Node(id: "lon", countryCode: "GB", city: "London", load: 25),
         Node(id: "lax", countryCode: "US", city: "Los Angeles", load: 40),
         Node(id: "nyc", countryCode: "US", city: "New York", load: 15),
         Node(id: "sao", countryCode: "BR", city: "São Paulo", load: 35),
         Node(id: "sin", countryCode: "SG", city: "Singapore", load: 45),
         Node(id: "sto", countryCode: "SE", city: "Stockholm", load: 20),
         Node(id: "tyo", countryCode: "JP", city: "Tokyo", load: 50),
         Node(id: "yyz", countryCode: "CA", city: "Toronto", load: 55)]
    }

    // MARK: - A silent new server: one retry, in the country switched TO

    /// On London, switched to New York, which never answered: Los Angeles.
    /// Never the less-loaded Toronto (abroad), never back to London, and
    /// never the second London server (the country the user LEFT).
    func testASilentNewServerOnALiveSwitchRetriesOnceInItsCountry() {
        XCTAssertTrue(LiveSwitchRetry.applies(after: .newPeerSilent, cause: .serverSwitch, multiHop: false))
        let list = [Node(id: "lon", countryCode: "GB", city: "London", load: 25),
                    Node(id: "lon2", countryCode: "GB", city: "London", load: 0),
                    Node(id: "nyc", countryCode: "US", city: "New York", load: 15),
                    Node(id: "lax", countryCode: "US", city: "Los Angeles", load: 80),
                    Node(id: "yyz", countryCode: "CA", city: "Toronto", load: 1)]
        var budget = RelayRetryBudget()
        let choice = LiveSwitchRetry.plan(after: "nyc", leaving: "lon", fresh: list, cached: list, budget: &budget)
        XCTAssertEqual(choice?.server.id, "lax")
        XCTAssertEqual(choice?.reach, .sameCountry)
        XCTAssertTrue(budget.spent, "the one retry is taken with the server chosen")
        XCTAssertEqual(budget.retriedFrom, "nyc", "it leaves the server switched to")
    }

    /// The same city first, as for every retry (#549's rule).
    func testTheSameCityComesFirst() {
        let list = [Node(id: "lon", countryCode: "GB", city: "London"),
                    Node(id: "nyc", countryCode: "US", city: "New York", load: 15),
                    Node(id: "nyc2", countryCode: "US", city: "new york ", load: 60),
                    Node(id: "lax", countryCode: "US", city: "Los Angeles", load: 0)]
        var budget = RelayRetryBudget()
        let choice = LiveSwitchRetry.plan(after: "nyc", leaving: "lon", fresh: list, cached: list, budget: &budget)
        XCTAssertEqual(choice?.server.id, "nyc2")
        XCTAssertEqual(choice?.reach, .sameCity)
    }

    /// The fleet as it is: a switch retries only into the United States,
    /// and only to the other American relay, whoever the switch left.
    func testOnTodaysFleetOnlyACountryWithASecondServerRetries() {
        for current in fleet {
            for target in fleet where target.id != current.id {
                var budget = RelayRetryBudget()
                let choice = LiveSwitchRetry.plan(after: target.id, leaving: current.id,
                                                  fresh: fleet, cached: fleet, budget: &budget)
                let route = "\(current.id) -> \(target.id)"
                let others = fleet.filter {
                    $0.countryCode == target.countryCode && $0.id != target.id && $0.id != current.id
                }
                if others.isEmpty {
                    XCTAssertNil(choice, route)
                    XCTAssertFalse(budget.spent, route)
                } else {
                    XCTAssertEqual(choice?.server.countryCode, target.countryCode, route)
                    XCTAssertNotEqual(choice?.server.id, current.id, route)
                    XCTAssertTrue(budget.spent, route)
                }
            }
        }
        var budget = RelayRetryBudget()
        XCTAssertEqual(LiveSwitchRetry.plan(after: "lax", leaving: "fra", fresh: fleet, cached: fleet,
                                            budget: &budget)?.server.id, "nyc")
    }

    // MARK: - Nothing eligible in that country: no retry, today's ending

    /// Frankfurt never answered. Berlin is closed to the plan, Munich is
    /// offline, and only servers abroad are open: no retry, nothing taken,
    /// and the switch ends with today's words.
    func testOnlyServersAbroadMeanNoRetryAndTheSwitchEndsAsBefore() {
        let list = [Node(id: "lon", countryCode: "GB", city: "London"),
                    Node(id: "fra"),
                    Node(id: "ber", city: "Berlin", accessible: false),
                    Node(id: "muc", city: "Munich", isOnline: false),
                    Node(id: "ams", countryCode: "NL", city: "Amsterdam", load: 0),
                    Node(id: "sto", countryCode: "SE", city: "Stockholm", load: 0)]
        var budget = RelayRetryBudget()
        XCTAssertNil(LiveSwitchRetry.plan(after: "fra", leaving: "lon", fresh: list, cached: list, budget: &budget))
        XCTAssertFalse(budget.spent, "nothing chosen: the allowance is left for a later no-answer")
        XCTAssertEqual(LiveSwitchRetry.revertedMessage,
                       "Couldn't reach that server. You're still connected to your previous location.")
    }

    /// The server the session rides again after the swap back is never the
    /// retry: staying there is what the switch's own ending already gives.
    func testTheServerTheSessionRidesAgainIsNeverTheRetry() {
        let list = [Node(id: "fra", load: 0), Node(id: "fra2", load: 50)]
        var budget = RelayRetryBudget()
        XCTAssertNil(LiveSwitchRetry.plan(after: "fra2", leaving: "fra", fresh: list, cached: list, budget: &budget))
        XCTAssertFalse(budget.spent)
        let wider = list + [Node(id: "ber", city: "Berlin", load: 90)]
        let choice = LiveSwitchRetry.plan(after: "fra2", leaving: "fra", fresh: wider, cached: wider, budget: &budget)
        XCTAssertEqual(choice?.server.id, "ber")
        XCTAssertEqual(choice?.reach, .sameCountry)
    }

    /// A switched-to server the fresh list no longer carries (deleted
    /// meanwhile) keeps its country from the list the switch was chosen
    /// from; with no country known, nothing (owner decision, 2026-11-19).
    func testADeletedServerKeepsItsCountryFromTheListTheSwitchWasChosenFrom() {
        let fresh = fleet.filter { $0.id != "nyc" }
        var budget = RelayRetryBudget()
        XCTAssertEqual(LiveSwitchRetry.plan(after: "nyc", leaving: "lon", fresh: fresh, cached: fleet,
                                            budget: &budget)?.server.id, "lax")
        var unknown = RelayRetryBudget()
        XCTAssertNil(LiveSwitchRetry.plan(after: "nyc", leaving: "lon", fresh: fresh, cached: fresh, budget: &unknown))
        XCTAssertFalse(unknown.spent)
    }

    // MARK: - ONE retry, from a fresh list, taken only with a server chosen

    /// The retry's own server never answered either: no second retry. The
    /// retry's rebuild is not a switch the user made, and the one allowance
    /// is gone.
    func testTheRetryAlsoSilentGetsNoSecondRetry() {
        XCTAssertFalse(LiveSwitchRetry.applies(after: .newPeerSilent, cause: .switchRetry, multiHop: false))
        var budget = RelayRetryBudget()
        XCTAssertEqual(LiveSwitchRetry.plan(after: "nyc", leaving: "lon", fresh: fleet, cached: fleet,
                                            budget: &budget)?.server.id, "lax")
        XCTAssertNil(LiveSwitchRetry.plan(after: "lax", leaving: "lon", fresh: fleet, cached: fleet, budget: &budget))
        XCTAssertNil(LiveSwitchRetry.plan(after: "nyc", leaving: "lon", fresh: fleet, cached: fleet, budget: &budget))
    }

    /// Review of #675, L1, kept: the allowance goes only on a server chosen.
    /// No fresh list in time means no retry (never one from a list already
    /// held), and the allowance stays.
    func testTheAllowanceIsTakenOnlyWithAServerChosenFromAFreshList() {
        var budget = RelayRetryBudget()
        XCTAssertNil(LiveSwitchRetry.plan(after: "nyc", leaving: "lon", fresh: nil, cached: fleet, budget: &budget))
        XCTAssertFalse(budget.spent, "no list: nothing chosen, nothing taken")
        XCTAssertNil(LiveSwitchRetry.plan(after: "fra", leaving: "lon", fresh: fleet, cached: fleet, budget: &budget))
        XCTAssertFalse(budget.spent, "nothing qualifies: nothing taken")
        XCTAssertNotNil(LiveSwitchRetry.plan(after: "nyc", leaving: "lon", fresh: fleet, cached: fleet, budget: &budget))
        XCTAssertTrue(budget.spent)
    }

    /// One allowance for both retries (`RelayRetryBudget`): spent by the
    /// fresh connect's retry and not yet refilled, the switch gets none; a
    /// new start (a switch of the user's own) or a proven handshake gives it back.
    func testTheAllowanceIsSharedWithTheFreshConnectRetry() {
        var budget = RelayRetryBudget()
        XCTAssertNotNil(RelayRetry.plan(after: "sto", in: fleet, origin: .automatic, budget: &budget))
        XCTAssertNil(LiveSwitchRetry.plan(after: "nyc", leaving: "lon", fresh: fleet, cached: fleet, budget: &budget))
        budget.refill()
        XCTAssertEqual(LiveSwitchRetry.plan(after: "nyc", leaving: "lon", fresh: fleet, cached: fleet,
                                            budget: &budget)?.server.id, "lax")
    }

    /// Review of #689 (F2, F3): the retry dials, and speaks, only on the
    /// session it was planned for: the previous peer the revert put back,
    /// under its key, single-hop. A Multi-Hop dial or the heartbeat's move can
    /// replace that session inside the list wait without moving the
    /// generation; then the retry neither rebuilds it (a pair rebuilt to one
    /// hop, a revert labelled with the wrong server) nor says "still
    /// connected to your previous location" over it.
    func testTheRetryActsOnlyOnTheSessionItWasPlannedFor() {
        XCTAssertTrue(LiveSwitchRetry.ridesPlannedSession(activeKeyId: "key-o", ridingKey: "key-o", multiHop: false))
        // The heartbeat moved the session to another server's key.
        XCTAssertFalse(LiveSwitchRetry.ridesPlannedSession(activeKeyId: "key-z", ridingKey: "key-o", multiHop: false))
        // A Multi-Hop pair came up: its own key, and a pair.
        XCTAssertFalse(LiveSwitchRetry.ridesPlannedSession(activeKeyId: "key-mh", ridingKey: "key-o", multiHop: true))
        // A pair, however its key reads, is never rebuilt to one hop.
        XCTAssertFalse(LiveSwitchRetry.ridesPlannedSession(activeKeyId: "key-o", ridingKey: "key-o", multiHop: true))
        // No handle at all: nothing the retry could defer against.
        XCTAssertFalse(LiveSwitchRetry.ridesPlannedSession(activeKeyId: nil, ridingKey: "key-o", multiHop: false))
    }

    // MARK: - Which rebuilds retry at all

    /// Exactly one ending of exactly one kind of rebuild: a single-hop switch
    /// the user made, whose NEW server never answered. Not a refused swap
    /// (this device's own failure, not a no-answer), not a settings change
    /// (never a switch), not the retry itself, never Multi-Hop.
    func testOnlyASilentNewServerOfAUsersSingleHopSwitchRetries() {
        for event in LiveRebuildEvent.allCases {
            for cause in LiveRebuildCause.allCases {
                for multiHop in [false, true] {
                    XCTAssertEqual(LiveSwitchRetry.applies(after: event, cause: cause, multiHop: multiHop),
                                   event == .newPeerSilent && cause == .serverSwitch && !multiHop,
                                   "\(event) \(cause) multiHop=\(multiHop)")
                }
            }
        }
        XCTAssertFalse(LiveSwitchRetry.applies(after: .swapFailed, cause: .serverSwitch, multiHop: false))
        XCTAssertEqual(LiveRebuildCause.allCases, [.serverSwitch, .settingsReapply, .switchRetry, .multiHopPick],
                       "a new cause must be placed on one side of the retry on purpose")
    }

    /// Multi-Hop never moves: the pair is the user's to choose.
    func testMultiHopNeverMoves() {
        for cause in LiveRebuildCause.allCases {
            XCTAssertFalse(LiveSwitchRetry.applies(after: .newPeerSilent, cause: cause, multiHop: true), "\(cause)")
        }
    }

    /// A settings change rebuilds the same route: never a switch.
    func testASettingsReapplyIsNotASwitch() {
        XCTAssertFalse(LiveSwitchRetry.applies(after: .newPeerSilent, cause: .settingsReapply, multiHop: false))
    }

    // MARK: - The kill switch: ON keeps blocking, OFF has nothing forced

    /// The retry is an in-place rebuild of the session that never stopped:
    /// none of its endings stops the tunnel, so with the kill switch ON the
    /// block holds from the no-answer through the retry to the next tunnel,
    /// and with it OFF nothing is forced on. Where a user's switch would go
    /// disconnect-first (the server will not defer the key), the retry keeps
    /// the session and releases only a key it minted. A user's switch and a
    /// settings change keep the table exactly as it was.
    func testTheRetryNeverStopsTheTunnel() {
        for event in LiveRebuildEvent.allCases {
            XCTAssertFalse(LiveSwitchRetry.directive(for: event, cause: .switchRetry).stopsTheTunnel, "\(event)")
            for cause in [LiveRebuildCause.serverSwitch, .settingsReapply, .multiHopPick] {
                XCTAssertEqual(LiveSwitchRetry.directive(for: event, cause: cause),
                               LiveRebuildPolicy.directive(for: event), "\(event) \(cause)")
            }
        }
        XCTAssertEqual(LiveSwitchRetry.directive(for: .deferralNotHonoured, cause: .switchRetry),
                       .keepSession(.releaseNewKey))
        XCTAssertEqual(LiveSwitchRetry.directive(for: .serverDoesNotKnowRebuild, cause: .switchRetry),
                       .keepSession(.nothing))
        XCTAssertEqual(LiveSwitchRetry.directive(for: .rebuildRefused(.unknownCurrentKey), cause: .switchRetry),
                       .keepSession(.nothing))
        // A silent retry server goes back to the previous peer by the one revert path.
        XCTAssertEqual(LiveSwitchRetry.directive(for: .newPeerSilent, cause: .switchRetry), .keepSession(.revertToOld))
        XCTAssertEqual(LiveSwitchRetry.directive(for: .newPeerHandshaked, cause: .switchRetry), .keepSession(.commitNew))
    }

    // MARK: - Counts only, and only when the retry ends

    func testTheLogLinesNameNoServer() {
        let marked = Node(id: "id-marker-target", countryCode: "QX", city: "Markercityx", load: 1)
        let choice = RelayRetry.Choice(server: marked, reach: .sameCountry)
        let none: RelayRetry.Choice<Node>? = nil
        let lines = [
            LiveSwitchRetry.logLine(for: choice, alreadySpent: false, listed: true, sessionUp: true),
            LiveSwitchRetry.logLine(for: none, alreadySpent: true, listed: true, sessionUp: true),
            LiveSwitchRetry.logLine(for: none, alreadySpent: false, listed: false, sessionUp: true),
            LiveSwitchRetry.logLine(for: none, alreadySpent: false, listed: true, sessionUp: true),
            LiveSwitchRetry.logLine(for: none, alreadySpent: false, listed: true, sessionUp: false),
        ]
        XCTAssertEqual(lines, [
            "[RelayRetry] live switch, no handshake: automatic retry 1 of 1 (same-country)",
            "[RelayRetry] live switch, no handshake: the automatic retry is spent (1 of 1)",
            "[RelayRetry] live switch, no handshake: no fresh server list, no retry (0 of 1)",
            "[RelayRetry] live switch, no handshake: no server in its country qualifies (0 of 1)",
            "[RelayRetry] live switch, no handshake: the session cannot take a retry (0 of 1)",
        ])
        for line in lines {
            for field in [marked.id, marked.name, marked.city, marked.countryCode] {
                XCTAssertFalse(line.lowercased().contains(field.lowercased()), "\(line) leaks \(field)")
            }
        }
    }

    /// Android #675 (review L4): a retry is counted when it ENDS, answered
    /// or not; the counts are the only thing the line says.
    func testARetryIsCountedWhenItEnds() {
        var counts = LiveSwitchRetryCounts()
        XCTAssertEqual(counts.made, 0)
        XCTAssertEqual(counts.settle(answered: true),
                       "[RelayRetry] live switch retry ended: answered=1 (1 of 1 answered)")
        XCTAssertEqual(counts.settle(answered: false),
                       "[RelayRetry] live switch retry ended: answered=0 (1 of 2 answered)")
        XCTAssertEqual(counts.made, 2)
        XCTAssertEqual(counts.answered, 1)
    }

    // MARK: - Where it is wired (source pins: VpnViewModel cannot compile here)

    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/LiveSwitchRetryTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("\(path) not found under \(root.path): this pin would be vacuous")
            return ""
        }
        return try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// Text from `start` up to the next `end`, or "" (failing) when absent.
    private func slice(_ text: String, from start: String, to end: String,
                       file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let a = text.range(of: start),
              let b = text.range(of: end, range: a.upperBound..<text.endIndex) else {
            XCTFail("not found: \(start) … \(end)", file: file, line: line)
            return ""
        }
        return String(text[a.lowerBound..<b.upperBound])
    }

    /// The retry starts from the ONE revert path, once the previous peer is
    /// back on the session and the silent server's key is released, and only
    /// when `LiveSwitchRetry.applies`; otherwise the switch ends as before.
    /// It runs as a task of its own, so it starts once the switch's rebuild
    /// has ended: the restored peer's `.connected` arm runs as it always did,
    /// and a newer dial of the user's own can overtake it.
    func testTheSwitchRetriesFromTheRevertOnly() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let finish = slice(vm, from: "private func finishRebuild(", to: "\n    }\n")
        XCTAssertTrue(finish.contains("let directive = LiveSwitchRetry.directive(for: event, cause: ctx.cause)"),
                      "the ending is not read from the table that knows the retry")
        let revert = slice(finish, from: "case .revertToOld:", to: "case .handOffToOnDemandRedial:")
        let restore = try XCTUnwrap(revert.range(of: "try await vpnManager.restoreProfile(ctx.snapshot)"))
        let release = try XCTUnwrap(revert.range(of: "if let newId = ctx.newConfig?.keyId { release(keyId: newId) }"))
        let gate = try XCTUnwrap(revert.range(of:
            "if LiveSwitchRetry.applies(after: event, cause: ctx.cause, multiHop: activeMultiHop != nil),"))
        let riding = try XCTUnwrap(revert.range(of: "let ridingKey = ctx.oldKeyId"))
        let generation = try XCTUnwrap(revert.range(of: "let generation = relayRetryGeneration"))
        let task = try XCTUnwrap(revert.range(of: "Task { [weak self] in"))
        let retry = try XCTUnwrap(revert.range(of: "await self?.retrySilentSwitch(to: switchedTo, "
            + "revertingTo: previous, ridingKey: ridingKey, generation: generation)"))
        let today = try XCTUnwrap(revert.range(of: "error = LiveSwitchRetry.revertedMessage"))
        XCTAssertLessThan(restore.lowerBound, gate.lowerBound, "the retry runs only once the previous peer is back")
        XCTAssertLessThan(release.lowerBound, gate.lowerBound, "the silent server's key is released first")
        XCTAssertLessThan(gate.lowerBound, generation.lowerBound)
        XCTAssertLessThan(riding.lowerBound, task.lowerBound, "the riding key must be read before the task")
        XCTAssertLessThan(generation.lowerBound, task.lowerBound, "the generation must be read before the task")
        XCTAssertLessThan(task.lowerBound, retry.lowerBound, "the retry must run after the switch's rebuild, as a task")
        XCTAssertLessThan(retry.lowerBound, today.lowerBound, "without a retry the switch ends as before")
        XCTAssertTrue(revert.contains("case .single(let switchedTo) = ctx.target"))
        XCTAssertEqual(vm.components(separatedBy: "retrySilentSwitch(to: ").count - 1, 1,
                       "one call, from the revert only")
        XCTAssertFalse(vm.contains("\"Couldn't reach that server."), "the ending's words live in one place")
    }

    /// Review of #689 (F3): the retry's own ending says "still connected to
    /// your previous location", and clears its "Trying another server…", only
    /// while the session is still the one it was planned for. A heartbeat
    /// move, a settings change or a Multi-Hop dial that took the session over
    /// keeps its own words and its own recovery.
    func testTheRetrysEndingSpeaksOnlyOverItsOwnSession() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let end = slice(vm, from: "private func endSilentSwitch(ridingKey: String) {", to: "\n    }\n")
        let guarded = try XCTUnwrap(end.range(of:
            "LiveSwitchRetry.ridesPlannedSession(activeKeyId: activeKeyId, ridingKey: ridingKey,"))
        let quiet = try XCTUnwrap(end.range(of: "multiHop: activeMultiHop != nil) else { return }"))
        let cleared = try XCTUnwrap(end.range(of: "if relayRecovery == .tryingAnotherServer { relayRecovery = nil }"))
        let said = try XCTUnwrap(end.range(of: "error = LiveSwitchRetry.revertedMessage"))
        XCTAssertLessThan(guarded.lowerBound, quiet.lowerBound)
        XCTAssertLessThan(quiet.lowerBound, cleared.lowerBound, "another action's recovery is cleared")
        XCTAssertLessThan(quiet.lowerBound, said.lowerBound, "the sentence is said over another action's session")
        XCTAssertTrue(end.contains("guard isConnected,"), "said over a session that went down")
        let body = slice(vm, from: "private func retrySilentSwitch(", to: "\n    }\n")
        XCTAssertEqual(body.components(separatedBy: "endSilentSwitch(ridingKey: ridingKey)").count - 1, 2,
                       "nothing chosen, and a rebuild that could not start")
    }

    /// The switch and the settings change say what they are; the user's
    /// switch is a new start (its one retry back, anything older stands
    /// down), after the Multi-Hop refusal and never for it.
    func testTheSwitchAndTheSettingsChangeSayWhatTheyAre() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let live = slice(vm, from: "func selectServerLive(_ server: ServerInfo) {", to: "\n    }\n")
        XCTAssertTrue(live.contains(
            "await self?.rebuildLive(.single(server), cause: .serverSwitch, revertSelectionTo: previous)"))
        let multiHop = try XCTUnwrap(live.range(of: "if activeMultiHop != nil {"))
        let refill = try XCTUnwrap(live.range(of: "relayRetryBudget.refill()"))
        let bump = try XCTUnwrap(live.range(of: "relayRetryGeneration &+= 1"))
        let rebuild = try XCTUnwrap(live.range(of: "await self?.rebuildLive("))
        XCTAssertLessThan(multiHop.lowerBound, refill.lowerBound, "a refused Multi-Hop switch starts nothing")
        XCTAssertLessThan(refill.lowerBound, rebuild.lowerBound)
        XCTAssertLessThan(bump.lowerBound, rebuild.lowerBound)
        let reapply = slice(vm, from: "func reapplySettings() {", to: "\n    }\n")
        XCTAssertTrue(reapply.contains("rebuildLive(target, cause: .settingsReapply, revertSelectionTo: nil)"))
        XCTAssertEqual(vm.components(separatedBy: "cause: .serverSwitch").count - 1, 1)
        XCTAssertEqual(vm.components(separatedBy: "cause: .switchRetry").count - 1, 1)
        // A relay that answered gives the one retry back, as a fresh dial's proof does.
        let finish = slice(vm, from: "private func finishRebuild(", to: "\n    }\n")
        XCTAssertTrue(slice(finish, from: "case .commitNew:", to: "case .revertToOld:")
            .contains("relayRetryBudget.refill()"))
    }

    /// One attempt, then its ending, decided once: the switch's and the
    /// retry's rebuilds are the same steps, and a refusal's words are shown by
    /// the table that will end it. The retry never takes the disconnect-first
    /// fallbacks a rebuild without a handle or a snapshot takes.
    func testTheRebuildIsOneAttemptAndOneEnding() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let rebuild = slice(vm, from: "private func rebuildLive(", to: "\n    }\n")
        let attempt = try XCTUnwrap(rebuild.range(of: "let event = await attemptRebuild(&ctx)"))
        let ending = try XCTUnwrap(rebuild.range(of: "flagsOwnedElsewhere = await finishRebuild(event, ctx)"))
        let returned = try XCTUnwrap(rebuild.range(of: "return event\n"))
        XCTAssertLessThan(attempt.lowerBound, ending.lowerBound)
        XCTAssertLessThan(ending.lowerBound, returned.lowerBound)
        let fallbacks = rebuild.components(separatedBy: "legacyRebuild(target)")
        XCTAssertEqual(fallbacks.count - 1, 2, "the no-handle and the no-snapshot fallbacks")
        for before in fallbacks.dropLast() {
            let guarded = try XCTUnwrap(before.range(of: "if cause == .switchRetry { return nil }",
                                                     options: .backwards), "a fallback the retry can reach")
            XCTAssertFalse(before[guarded.upperBound...].contains("{"), "the guard is not this fallback's own")
        }
        let steps = slice(vm, from: "private func attemptRebuild(", to: "\n    }\n")
        XCTAssertFalse(steps.contains("finishRebuild("), "an attempt returns what it saw; its ending is decided once")
        XCTAssertTrue(steps.contains("if !LiveSwitchRetry.directive(for: event, cause: ctx.cause).stopsTheTunnel {"))
        XCTAssertTrue(steps.contains("return await awaitNewPeerHandshake()"))
    }

    /// The retry itself: a fresh list (capped, as the fresh-connect retry's),
    /// the user acting meanwhile wins, the one rule and the shared allowance,
    /// then an in-place rebuild to that server, which never retries again.
    func testTheRetryIsOneChoiceFromAFreshListAndAnInPlaceRebuild() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let body = slice(vm, from: "private func retrySilentSwitch(", to: "\n    }\n")
        let cached = try XCTUnwrap(body.range(of: "let cached = servers\n"))
        let fetch = try XCTUnwrap(body.range(of: "let fresh = await freshServerList(within: Self.retryListCap)"))
        let fence = try XCTUnwrap(body.range(of: "guard generation == relayRetryGeneration else { return }"))
        // Review of #689 (F2): the session must still be the one planned for.
        let own = try XCTUnwrap(body.range(of:
            "LiveSwitchRetry.ridesPlannedSession(activeKeyId: activeKeyId, ridingKey: ridingKey,"))
        let free = try XCTUnwrap(body.range(of: "TunnelDialGate.mayStartDial(isConnecting: isConnecting,"))
        let plan = try XCTUnwrap(body.range(of: "LiveSwitchRetry.plan(after: switchedTo.id, leaving: "
            + "previous?.id ?? connectedServerId, fresh: fresh,"))
        let none = try XCTUnwrap(body.range(of: "endSilentSwitch(ridingKey: ridingKey)"))
        let target = try XCTUnwrap(body.range(of: "selectedServer = next.server"))
        let rebuild = try XCTUnwrap(body.range(of:
            "let event = await rebuildLive(.single(next.server), cause: .switchRetry, revertSelectionTo: previous)"))
        for (earlier, later, why) in [(cached, fetch, "the list the switch was chosen from is read first"),
                                      (fetch, fence, "the user acting during the wait is not checked"),
                                      (fence, own, ""),
                                      (own, plan, "a session someone else replaced is still rebuilt"),
                                      (fence, free, ""),
                                      (free, plan, "a session busy with something else still retries"),
                                      (plan, none, ""),
                                      (none, target, "nothing chosen still dials"),
                                      (target, rebuild, "")] {
            XCTAssertLessThan(earlier.lowerBound, later.lowerBound, why)
        }
        XCTAssertTrue(body.contains("cached: cached, budget: &relayRetryBudget)"), "not the shared allowance")
        XCTAssertTrue(body.contains("relayRecovery = .tryingAnotherServer"))
        XCTAssertFalse(body.contains(".automatic"), "a switch is the user's location")
        XCTAssertFalse(body.contains("RelayRetry.next("), "a second choosing rule")
        XCTAssertFalse(body.contains("isRebuildingLive = true"), "the retry's rebuild raises its own flag")
        XCTAssertFalse(body.contains("activeKeyId != nil"), "any session with a handle is taken as the planned one")
    }

    /// KS ON: nothing on the retry's path stops the session, disarms
    /// on-demand or lowers `includeAllNetworks`, so the block holds to the
    /// next tunnel. KS OFF: nothing on it arms a block either. The setting
    /// is never even read there: the retry is the same either way.
    func testTheRetryNeverStopsTheSessionOrTouchesTheKillSwitch() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let body = slice(vm, from: "private func retrySilentSwitch(", to: "\n    }\n")
        let end = slice(vm, from: "private func endSilentSwitch(", to: "\n    }\n")
        let steps = slice(vm, from: "private func attemptRebuild(", to: "\n    }\n")
        XCTAssertFalse(body.isEmpty)
        XCTAssertFalse(end.isEmpty)
        XCTAssertFalse(steps.isEmpty)
        for (name, path) in [("retry", body), ("ending", end), ("attempt", steps)] {
            for forbidden in ["vpnManager.disconnect()", "applyKillSwitchFlag", "failOpenAndStop", "legacyRebuild(",
                              "releaseServerSlot()", "isTearingDownForRedial = true", "\"kill_switch\"",
                              "connect(userInitiated"] {
                XCTAssertFalse(path.contains(forbidden), "\(name) contains \(forbidden)")
            }
        }
    }

    /// A disconnect, a sign-out, an account deletion, a connect or a switch
    /// of the user's own moves the generation, and the retry checks it after
    /// every wait: it then neither dials nor says anything, and is not counted.
    func testANewerDialASignOutOrADeletionEndsTheRetry() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        for start in ["func disconnect() {", "func disconnectForSignOut() async -> SignOutRelease? {",
                      "func tearDownForAccountDeletion() -> Bool {", "func selectServerLive(_ server: ServerInfo) {"] {
            XCTAssertTrue(slice(vm, from: start, to: "\n    }\n").contains("relayRetryGeneration &+= 1"), start)
        }
        let connect = slice(vm, from: "func connect(userInitiated: Bool = true) {", to: "Task {")
        XCTAssertTrue(slice(connect, from: "if userInitiated {", to: "}").contains("relayRetryGeneration &+= 1"))
        let body = slice(vm, from: "private func retrySilentSwitch(", to: "\n    }\n")
        let fence = "guard generation == relayRetryGeneration else { return }"
        XCTAssertEqual(body.components(separatedBy: fence).count - 1, 3,
                       "after the list, after the settle and after the retry's rebuild")
        let ending = try XCTUnwrap(body.range(of: "let event = await rebuildLive("))
        let last = try XCTUnwrap(body.range(of: fence, options: .backwards))
        let counted = try XCTUnwrap(body.range(of: "liveSwitchRetryCounts.settle(answered: event == .newPeerHandshaked)"))
        XCTAssertLessThan(ending.lowerBound, last.lowerBound)
        XCTAssertLessThan(last.lowerBound, counted.lowerBound, "a retry the user ended is counted")
        XCTAssertEqual(vm.components(separatedBy: "liveSwitchRetryCounts.settle(").count - 1, 1)
    }

    /// The retry's log lines are the pure file's, counts only.
    func testTheRetryLogsCountsOnly() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let body = slice(vm, from: "private func retrySilentSwitch(", to: "\n    }\n")
        let logs = body.components(separatedBy: "\n").filter { $0.contains("debugLog(") }
        XCTAssertEqual(logs.map { $0.trimmingCharacters(in: .whitespaces) }, [
            "debugLog(LiveSwitchRetry.logLine(for: planned, alreadySpent: spentBefore,",
            "debugLog(liveSwitchRetryCounts.settle(answered: event == .newPeerHandshaked))",
        ])
        XCTAssertFalse(body.contains("%@"))
    }
}
