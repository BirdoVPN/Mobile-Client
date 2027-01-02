import XCTest

/// MR-1620 / MR-1621 -- the connection state the user sees and hears.
/// MR-2371 -- "Reconnecting…" for a real drop the system re-dials, Disconnect
/// while reconnecting, and "Connection failed" only for a connection that
/// failed. A path loss is not shown through NEVPNStatus (review of #634).
final class ConnectionPhaseTests: XCTestCase {

    private func phase(_ tunnel: TunnelPhase,
                       switching: Bool = false,
                       reconnecting: Bool = false,
                       awaitingRedial: Bool = false,
                       error: Bool = false) -> ConnectionPhase {
        ConnectionPhase.resolve(tunnel: tunnel, isSwitching: switching,
                                isReconnecting: reconnecting, awaitingRedial: awaitingRedial,
                                hasError: error)
    }

    func testPlainStatesMapOneToOne() {
        XCTAssertEqual(phase(.disconnected), .disconnected)
        XCTAssertEqual(phase(.connecting), .connecting)
        XCTAssertEqual(phase(.protected), .protected)
    }

    func testDisconnectedWithAnErrorIsFailed() {
        XCTAssertEqual(phase(.disconnected, error: true), .failed)
        // An error left over from an earlier attempt must not outrank a live tunnel.
        XCTAssertEqual(phase(.protected, error: true), .protected)
    }

    func testReconnectingBeatsProtectedAndConnecting() {
        XCTAssertEqual(phase(.protected, reconnecting: true), .reconnecting)
        XCTAssertEqual(phase(.connecting, reconnecting: true), .reconnecting)
        XCTAssertEqual(ConnectionPhase.reconnectingLabel, "Reconnecting…")
    }

    func testReconnectingFlagIsIgnoredOnceTheTunnelIsGone() {
        XCTAssertEqual(phase(.disconnected, reconnecting: true), .disconnected)
    }

    /// MR-2371: a drop the system is dialling again is still "Reconnecting…",
    /// its banner error notwithstanding, never "Connection failed".
    func testADropAwaitingTheSystemsRedialIsReconnecting() {
        XCTAssertEqual(phase(.disconnected, reconnecting: true, awaitingRedial: true, error: true), .reconnecting)
        XCTAssertEqual(phase(.disconnected, reconnecting: false, awaitingRedial: true, error: true), .failed,
                       "awaiting without reconnecting is not a state the watch produces; the error stands")
        XCTAssertEqual(phase(.disconnected, switching: true, reconnecting: true, awaitingRedial: true), .connecting)
    }

    func testALiveSwitchIsNeverReconnecting() {
        XCTAssertEqual(phase(.protected, switching: true, reconnecting: true), .connecting)
    }

    func testAnnouncementsForEveryState() {
        let d = ConnectionPhase.disconnected
        XCTAssertEqual(ConnectionPhase.announcement(from: d, to: .connecting), "Connecting")
        XCTAssertEqual(ConnectionPhase.announcement(from: .connecting, to: .protected), "Protected")
        XCTAssertEqual(ConnectionPhase.announcement(from: .protected, to: .reconnecting), "Reconnecting")
        XCTAssertEqual(ConnectionPhase.announcement(from: .protected, to: .disconnected), "Disconnected")
        XCTAssertEqual(ConnectionPhase.announcement(from: .connecting, to: .failed), "Connection failed")
    }

    /// MR-2371: "Connection failed" only when a connection that was being
    /// made, or was up, failed. An error while idle ("Select a server first")
    /// speaks through its own banner, not as a failed connection.
    func testConnectionFailedIsSpokenOnlyForAConnectionThatFailed() {
        XCTAssertEqual(ConnectionPhase.announcement(from: .connecting, to: .failed), "Connection failed")
        XCTAssertEqual(ConnectionPhase.announcement(from: .reconnecting, to: .failed), "Connection failed")
        XCTAssertEqual(ConnectionPhase.announcement(from: .protected, to: .failed), "Connection failed")
        XCTAssertNil(ConnectionPhase.announcement(from: .disconnected, to: .failed))
        XCTAssertNil(ConnectionPhase.announcement(from: .failed, to: .failed))
    }

    func testNoAnnouncementWithoutAChange() {
        for p in [ConnectionPhase.disconnected, .connecting, .reconnecting, .protected, .failed] {
            XCTAssertNil(ConnectionPhase.announcement(from: p, to: p))
        }
    }

    // MARK: - The Home button (MR-2371)

    func testReconnectingOffersDisconnect() {
        func action(_ phase: ConnectionPhase, switching: Bool = false,
                    connected: Bool = false, connecting: Bool = false) -> ConnectAction {
            ConnectAction.resolve(phase: phase, isSwitching: switching,
                                  isConnected: connected, isConnecting: connecting)
        }
        // A reassert (still connected), the system's re-dial (connecting) and
        // the gap between (neither): Disconnect, usable, in every one.
        XCTAssertEqual(action(.reconnecting, connected: true, connecting: true), .disconnect)
        XCTAssertEqual(action(.reconnecting, connecting: true), .disconnect)
        XCTAssertEqual(action(.reconnecting), .disconnect)
        // Unchanged elsewhere.
        XCTAssertEqual(action(.protected, connected: true), .disconnect)
        XCTAssertEqual(action(.connecting, connected: true), .disconnect, "up but not yet proven")
        XCTAssertEqual(action(.connecting, connecting: true), .busy)
        XCTAssertEqual(action(.disconnected), .connect)
        XCTAssertEqual(action(.failed), .connect)
        // A live switch never offers Disconnect over a half-swapped tunnel.
        XCTAssertEqual(action(.connecting, switching: true, connected: true, connecting: true), .busy)
        XCTAssertEqual(action(.reconnecting, switching: true, connected: true), .busy)
    }

    // MARK: - ReconnectWatch (MR-2371)

    private struct Step {
        var watch = ReconnectWatch()
        mutating func see(_ status: ReconnectWatch.Status, connected: Bool, proven: Bool,
                          appDriven: Bool = false, redials: Bool = true) {
            watch.observe(status, wasConnected: connected, wasProven: proven,
                          appDriven: appDriven, redialsOnDrop: redials)
        }
        func phase(_ tunnel: TunnelPhase, error: Bool = false) -> ConnectionPhase {
            ConnectionPhase.resolve(tunnel: tunnel, isSwitching: false, isReconnecting: watch.isReconnecting,
                                    awaitingRedial: watch.awaitingRedial, hasError: error)
        }
    }

    /// A protected session drops (the extension's liveness check cancelled
    /// it), the on-demand rule dials it again, and it proves a handshake:
    /// "Reconnecting…" the whole way, spoken once, then "Protected".
    func testARealDropTheSystemRedialsReadsReconnectingUntilItIsBack() {
        var s = Step()
        var phases: [ConnectionPhase] = [.protected]

        s.see(.disconnecting, connected: true, proven: true)
        XCTAssertTrue(s.watch.isReconnecting)
        XCTAssertTrue(s.watch.awaitingRedial)
        phases.append(s.phase(.protected))

        s.see(.disconnected, connected: true, proven: true)
        phases.append(s.phase(.disconnected, error: true))   // "Tunnel failed: …" on the banner

        s.see(.connecting, connected: false, proven: false)
        XCTAssertTrue(s.watch.isReconnecting)
        XCTAssertFalse(s.watch.awaitingRedial)
        phases.append(s.phase(.connecting, error: true))

        s.see(.connected, connected: false, proven: false)
        XCTAssertTrue(s.watch.isReconnecting, "up, but no handshake yet on the new session")
        phases.append(s.phase(.connecting, error: true))

        s.watch.proven()
        XCTAssertFalse(s.watch.isReconnecting)
        phases.append(s.phase(.protected, error: true))

        XCTAssertEqual(phases, [.protected, .reconnecting, .reconnecting, .reconnecting, .reconnecting, .protected])
        let spoken = zip(phases, phases.dropFirst()).compactMap { ConnectionPhase.announcement(from: $0, to: $1) }
        XCTAssertEqual(spoken, ["Reconnecting", "Protected"])
    }

    /// A drop nothing will dial again (no kill switch) is a failed connection,
    /// as before.
    func testADropNothingRedialsIsAFailedConnection() {
        var s = Step()
        s.see(.disconnected, connected: true, proven: true, redials: false)
        XCTAssertFalse(s.watch.isReconnecting)
        XCTAssertFalse(s.watch.awaitingRedial)
        let now = s.phase(.disconnected, error: true)
        XCTAssertEqual(now, .failed)
        XCTAssertEqual(ConnectionPhase.announcement(from: .protected, to: now), "Connection failed")
    }

    /// What the app drives itself, or a session that never proved a
    /// handshake, is not brought back by the system.
    func testTheAppsOwnTeardownAndAnUnprovenDropAreNotReconnecting() {
        var own = Step()
        own.see(.disconnected, connected: true, proven: true, appDriven: true)
        XCTAssertFalse(own.watch.isReconnecting)

        var unproven = Step()
        unproven.see(.disconnected, connected: true, proven: false)
        XCTAssertFalse(unproven.watch.isReconnecting)
    }

    /// A re-dialled session that drops again before its handshake is still
    /// the same recovery.
    func testASecondDropDuringTheRecoveryStaysReconnecting() {
        var s = Step()
        s.see(.disconnected, connected: true, proven: true)
        s.see(.connecting, connected: false, proven: false)
        s.see(.connected, connected: false, proven: false)
        s.see(.disconnected, connected: true, proven: false)
        XCTAssertTrue(s.watch.isReconnecting)
        XCTAssertTrue(s.watch.awaitingRedial)
        XCTAssertEqual(s.phase(.disconnected, error: true), .reconnecting)
    }

    /// A reassert (a live re-key) reads "Reconnecting…" and ends at its
    /// `.connected`, as before (MR-1621). A path loss does not reach here at
    /// all: NEVPNStatus stays `.connected` while the extension waits for a
    /// network (review of #634; "paused, no network" is a follow-up through
    /// the stats reply or an app-group flag, never NEVPNStatus).
    func testAReassertEndsAtItsConnected() {
        var s = Step()
        s.see(.reasserting, connected: true, proven: true)
        XCTAssertEqual(s.phase(.protected), .reconnecting)
        s.see(.connected, connected: true, proven: true)
        XCTAssertFalse(s.watch.isReconnecting)
        XCTAssertEqual(s.phase(.connecting), .connecting)
    }

    /// A live switch or a settings rebuild raises `.reasserting` too; once it
    /// lands it reads as before, not as a recovery.
    func testAnAppDrivenReassertEndsAtConnected() {
        var s = Step()
        s.see(.reasserting, connected: true, proven: true, appDriven: true)
        s.see(.connected, connected: true, proven: true, appDriven: true)
        XCTAssertFalse(s.watch.isReconnecting)
    }

    /// The system's configuration read fresh: a drop it will not dial again
    /// (VPN or On Demand turned off in iOS Settings) stops reading
    /// "Reconnecting…"; a reassert is the extension's own and stays.
    func testADisarmedSystemEndsTheWaitButNotAReassert() {
        var drop = Step()
        drop.see(.disconnected, connected: true, proven: true)
        drop.watch.systemChanged(redialsOnDrop: true)
        XCTAssertTrue(drop.watch.isReconnecting)
        drop.watch.systemChanged(redialsOnDrop: false)
        XCTAssertFalse(drop.watch.isReconnecting)
        XCTAssertFalse(drop.watch.awaitingRedial)

        var reassert = Step()
        reassert.see(.reasserting, connected: true, proven: true)
        reassert.watch.systemChanged(redialsOnDrop: false)
        XCTAssertTrue(reassert.watch.isReconnecting)
    }

    /// The app's own dial or disconnect (and the breaker's fail-open, and
    /// sign-out) take over.
    func testStopClearsEverything() {
        var s = Step()
        s.see(.disconnected, connected: true, proven: true)
        s.watch.stop()
        XCTAssertEqual(s.watch, ReconnectWatch())
        s.see(.connecting, connected: false, proven: false)
        XCTAssertFalse(s.watch.isReconnecting, "the app's own connect is a first connect")
    }

    func testOnlyAnArmedOnDemandConnectRuleRedialsADrop() {
        let armed = KillSwitchSystemState(configurationEnabled: true, onDemandEnabled: true,
                                          hasConnectRule: true, includeAllNetworks: false)
        XCTAssertTrue(armed.redialsOnDrop, "includeAllNetworks holds traffic; the rule is what re-dials")
        var off = armed
        off.onDemandEnabled = false
        XCTAssertFalse(off.redialsOnDrop)
        var noRule = armed
        noRule.hasConnectRule = false
        XCTAssertFalse(noRule.redialsOnDrop)
        var disabled = armed
        disabled.configurationEnabled = false
        XCTAssertFalse(disabled.redialsOnDrop, "the VPN turned off in iOS Settings")
    }

    // MARK: - Where it is wired (source pins: these files cannot compile here)

    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/ConnectionPhaseTests.swift -> .../iosApp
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

    /// Review of #634: the vendored adapter is upstream's again. Its pause
    /// for no network path does not change NEVPNStatus; a `.reasserting ->
    /// .connected` on every path return reached the fresh-dial fail-open.
    func testThePathLossPauseLeavesTheTunnelStatusAlone() throws {
        let adapter = try source("Vendor/wireguard-apple/Sources/WireGuardKit/WireGuardAdapter.swift")
        let pause = slice(adapter, from: "Connectivity offline, pausing backend.", to: "Failed to restart backend")
        XCTAssertFalse(pause.contains("reasserting"), "a path loss must not drive NEVPNStatus (see the arm guard)")
    }

    /// Review of #634: whatever drives a `.connected`, a session whose
    /// on-demand rule is already armed never reaches the fresh-dial
    /// fail-open (`HandshakeArm.ruleAlreadyArmed`, LiveRebuildTests).
    func testTheConnectedArmKnowsWhetherTheRuleIsAlreadyArmed() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let connected = slice(vm, from: "case .connected:", to: "case .reasserting:")
        XCTAssertTrue(connected.contains("HandshakeArm.ruleAlreadyArmed(restoredRule: restoredRule,"))
        XCTAssertTrue(connected.contains("onDemandRuleArmed: redialsOnDrop)"))
        XCTAssertTrue(connected.contains("armKillSwitchAfterHandshake(ruleAlreadyArmed: ruleAlreadyArmed,"))
        let arm = slice(vm, from: "private func armKillSwitchAfterHandshake(", to: "case .inconclusive:")
        XCTAssertTrue(arm.contains("ruleAlreadyArmed: ruleAlreadyArmed,"), "the verdict ignores the armed rule")
    }

    /// The rule of a session whose previous peer is put back is read from the
    /// VPN profile, in the one place that marks such a peer, before the restore
    /// starts. A notice's words come from a reading of their own.
    func testTheRuleOfARestoredPeerIsReadBeforeTheRestore() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertTrue(vm.contains("OnDemandRuleReading(redialsOnDrop: vpnManager.killSwitchState?.redialsOnDrop)"))
        XCTAssertEqual(vm.components(separatedBy: "restoredRuleAwaitingConnected = onDemandRule").count - 1, 1)
        let finish = slice(vm, from: "private func finishRebuild(", to: "\n    }\n")
        let gate = try XCTUnwrap(finish.range(of: "if HandshakeArm.restoresPeerInPlace(followUp) {"))
        let read = try XCTUnwrap(finish.range(of: "restoredRuleAwaitingConnected = onDemandRule"))
        let restore = try XCTUnwrap(finish.range(of: "try await vpnManager.restoreProfile(ctx.snapshot)"))
        XCTAssertLessThan(gate.upperBound, read.lowerBound)
        XCTAssertLessThan(read.upperBound, restore.lowerBound, "the restore can raise its `.connected` first")
        XCTAssertFalse(finish[gate.lowerBound..<read.upperBound].contains("await"))
        let connected = slice(vm, from: "case .connected:", to: "case .reasserting:")
        XCTAssertTrue(connected.contains("restoredRuleAwaitingConnected = nil"), "a second `.connected` inherits it")
        XCTAssertTrue(connected.contains("peerWasRestoredInPlace: restoredRule != nil)"))
        let kept = slice(vm, from: "case .keepSessionFailClosed:", to: "case .tearDownFailOpen:")
        XCTAssertTrue(kept.contains("HandshakeArm.unansweredNotice(peerWasRestoredInPlace: peerWasRestoredInPlace,"))
        XCTAssertFalse(vm.contains("Traffic stays blocked"), "the notices live in HandshakeArm")
    }

    /// Only an armed rule dials a dropped session back: without one a live
    /// rebuild ends there, and its "Switching…" with it.
    func testADropDuringARebuildWaitsOnlyForAnArmedRule() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let finish = slice(vm, from: "private func finishRebuild(", to: "\n    }\n")
        let dropped = slice(finish, from: "case .handOffToOnDemandRedial:", to: "case .stayFailedClosed(")
        let check = try XCTUnwrap(dropped.range(of: "guard onDemandRule.countsAsArmed else {"))
        let ended = try XCTUnwrap(dropped.range(of: "return false"))
        let waits = try XCTUnwrap(dropped.range(of: "clearRebuildFlagsIfStalled()"))
        XCTAssertLessThan(check.upperBound, ended.lowerBound)
        XCTAssertLessThan(ended.upperBound, waits.lowerBound)
        XCTAssertTrue(OnDemandRuleReading.armed.countsAsArmed)
        XCTAssertTrue(OnDemandRuleReading.unreadable.countsAsArmed)
        XCTAssertFalse(OnDemandRuleReading.notArmed.countsAsArmed)
    }

    /// A notice about a session goes with that session: after Disconnect, or
    /// any other end, Home no longer shows it. Only the notice itself goes.
    func testTheEndOfASessionClearsItsNotice() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertTrue(slice(vm, from: "    func disconnect() {", to: "\n    }\n").contains("resetSessionState()"))
        let reset = slice(vm, from: "private func resetSessionState() {", to: "\n    }\n")
        let held = try XCTUnwrap(reset.range(of: "if let notice = failClosedNotice {"),
                                 "the notice outlives its session")
        let cleared = try XCTUnwrap(reset.range(of: "if error == notice { error = nil }"))
        XCTAssertLessThan(held.upperBound, cleared.lowerBound)
        // The notice of a restore that failed is recorded like the arm's own.
        let finish = slice(vm, from: "private func finishRebuild(", to: "\n    }\n")
        let failed = try XCTUnwrap(finish.range(of: "case .stayFailedClosed(let persistedProfileIsOld):"))
        XCTAssertTrue(finish[failed.upperBound...].contains("HandshakeArm.revertFailedNotice(rule: onDemandRule,"))
        XCTAssertTrue(finish[failed.upperBound...].contains("failClosedNotice = notice"))
    }

    /// MR-2212: a probe after a silent peer asks the server the session was on,
    /// also when a live switch had moved it there.
    func testACommittedSwitchMovesTheProbeToItsServer() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let finish = slice(vm, from: "private func finishRebuild(", to: "\n    }\n")
        let commit = slice(finish, from: "case .commitNew:", to: "case .multiHop(")
        XCTAssertTrue(commit.contains("lastDialRelayHost = ctx.newConfig?.serverAddress"))
    }

    /// Review of #689, I6 (MR-2680): the arm reads `isRebuildingLive` again
    /// as its window ends: it samples on while a rebuild runs
    /// (`HandshakeArm.keepsSampling`, pure in LiveRebuildTests), the same
    /// sampling that arms the rule on a proof, and its verdict is told of the
    /// rebuild with no suspension between that read and what it does; a
    /// rebuild then gets no teardown, no retry on another relay and no
    /// message from the arm.
    func testTheArmReadsTheLiveRebuildAgainWhenItsWindowEnds() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let arm = slice(vm, from: "private func armKillSwitchAfterHandshake(", to: "\n    }\n")
        guard let loop = arm.range(of:
                  "while HandshakeArm.keepsSampling(afterPass: pass, liveRebuildInFlight: isRebuildingLive) {"),
              let overran = arm.range(of: "if pass >= HandshakeArm.polls, peerWhenWindowEnded == nil "
                                          + "{ peerWhenWindowEnded = handshakeLatch.session }"),
              let sample = arm.range(of: "await vpnManager.currentStats()"),
              let armed = arm.range(of: "vpnManager.applyKillSwitchFlag(killSwitch)"),
              let verdict = arm.range(of: "switch HandshakeArm.noHandshakeOutcome("),
              // #696 review F1: the rebuild owns the verdict only while it
              // runs, or when it changed the peer under the session.
              let read = arm.range(of: "liveRebuildInFlight: HandshakeArm.liveRebuildOwnsVerdict(runningNow: isRebuildingLive,"),
              let peers = arm.range(of: "peerWhenWindowEnded: peerWhenWindowEnded,"),
              let peerNow = arm.range(of: "peerNow: handshakeLatch.session),"),
              let owned = arm.range(of: "case .liveRebuildInFlight:"),
              let failClosed = arm.range(of: "case .keepSessionFailClosed:"),
              let failOpen = arm.range(of: "case .tearDownFailOpen:") else {
            return XCTFail("the arm does not sample through a live rebuild, or its verdict does not hear of it")
        }
        XCTAssertLessThan(loop.upperBound, overran.lowerBound)
        XCTAssertLessThan(overran.upperBound, sample.lowerBound, "the overrun is not the loop that samples")
        XCTAssertLessThan(sample.upperBound, armed.lowerBound, "the overrun's proof does not arm the rule")
        XCTAssertLessThan(armed.upperBound, verdict.lowerBound)
        XCTAssertLessThan(verdict.lowerBound, read.lowerBound, "the rebuild is read before the window ends")
        XCTAssertLessThan(read.upperBound, peers.lowerBound)
        XCTAssertLessThan(peers.upperBound, peerNow.lowerBound)
        XCTAssertFalse(arm[read.upperBound..<failOpen.lowerBound].contains("await"),
                       "a suspension between the read and the verdict reopens the window")
        XCTAssertLessThan(owned.upperBound, failClosed.lowerBound)
        let ownedBody = arm[owned.upperBound..<failClosed.lowerBound]
        for forbidden in ["retryOnAnotherRelay(", "vpnManager.disconnect()", "releaseServerSlot()",
                          "resetSessionState()", "error = "] {
            XCTAssertFalse(ownedBody.contains(forbidden), "a live rebuild's session gets \(forbidden) from the arm")
        }
    }

    /// #696 review F2: a live rebuild's `.commitNew` arms the on-demand rule
    /// when it is not armed yet (`HandshakeArm.commitArmsRule`, pure in
    /// LiveRebuildTests), after the new peer's proof and with no suspension
    /// between the check and the arm, so a commit the fresh dial's arm did not
    /// see still leaves the rule armed.
    func testACommitArmsTheRuleTheArmDidNotSee() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let finish = slice(vm, from: "private func finishRebuild(", to: "\n    }\n")
        let commit = slice(finish, from: "case .commitNew:", to: "case .revertToOld:")
        guard let refill = commit.range(of: "relayRetryBudget.refill()"),
              let check = commit.range(of: "if HandshakeArm.commitArmsRule(ruleArmed: vpnManager.killSwitchState?.redialsOnDrop ?? false,"),
              let gate = commit.range(of: "tearingDownForRedial: isTearingDownForRedial) {"),
              let armed = commit.range(of: "vpnManager.applyKillSwitchFlag(killSwitch)"),
              let snapshot = commit.range(of: "killSwitchSystem = vpnManager.killSwitchState") else {
            return XCTFail("a committed switch never arms a rule the fresh dial's arm did not arm")
        }
        XCTAssertLessThan(refill.upperBound, check.lowerBound)
        XCTAssertLessThan(check.upperBound, gate.lowerBound)
        XCTAssertLessThan(gate.upperBound, armed.lowerBound)
        XCTAssertLessThan(armed.upperBound, snapshot.lowerBound, "the chip shows the rule before it is armed")
        XCTAssertFalse(commit[check.lowerBound..<armed.lowerBound].contains("await"),
                       "a suspension between the check and the arm reopens the window")
    }

    /// Review of #634: reapplySettings keeps a change the tunnel cannot take
    /// now, and the kept change is applied after a proven handshake and after
    /// a live rebuild; the app's own dial or disconnect drops it.
    func testAKeptSettingsChangeIsWired() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let reapply = slice(vm, from: "func reapplySettings() {", to: "\n    }\n")
        XCTAssertTrue(reapply.contains("SettingsReapplyGate.decide(isConnected: isConnected,"))
        XCTAssertTrue(reapply.contains("reapplyQueued = true"))
        XCTAssertFalse(reapply.contains("guard !isReapplyingSettings else { return }"), "a second change is dropped again")
        let proof = slice(vm, from: "private func noteHandshake(", to: "\n    }\n")
        XCTAssertTrue(proof.contains("applyQueuedReapply()"))
        let rebuild = slice(vm, from: "private func rebuildLive(", to: "var ctx = RebuildContext(")
        XCTAssertTrue(rebuild.contains("applyQueuedReapply()"), "a change kept during a rebuild waits for the next session")
        let reset = slice(vm, from: "private func resetSessionState() {", to: "\n    }\n")
        XCTAssertTrue(reset.contains("reapplyQueued = false"))
        let connect = slice(vm, from: "func connect(userInitiated: Bool = true) {", to: "Task {")
        XCTAssertTrue(connect.contains("reapplyQueued = false"))
    }

    /// Review of #634: the handshake arm checks `HandshakeArm.mayArmRule`
    /// after its last suspension and before it arms, and the proof never
    /// applies a kept settings change inside the arm's own step: a
    /// disconnect-first reapply run there had its teardown's save (on-demand
    /// OFF) overtaken by the arm's (on-demand ON).
    func testTheArmNeverArmsOverATeardownItsProofStarted() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let arm = slice(vm, from: "private func armKillSwitchAfterHandshake(", to: "case .inconclusive:")
        guard let sample = arm.range(of: "await vpnManager.currentStats()"),
              let gate = arm.range(of: "guard HandshakeArm.mayArmRule(sessionUp: isConnected,"),
              let flag = arm.range(of: "tearingDownForRedial: isTearingDownForRedial) else { return }"),
              let armed = arm.range(of: "vpnManager.applyKillSwitchFlag(killSwitch)") else {
            return XCTFail("the arm no longer checks HandshakeArm.mayArmRule before applyKillSwitchFlag")
        }
        XCTAssertLessThan(sample.upperBound, gate.lowerBound, "the check must follow the sample's await")
        XCTAssertLessThan(gate.lowerBound, flag.lowerBound)
        XCTAssertLessThan(flag.upperBound, armed.lowerBound, "the check must come before the arm")
        XCTAssertFalse(String(arm[gate.lowerBound..<armed.lowerBound]).contains("await"),
                       "a suspension between the check and the arm reopens the window")

        let proof = slice(vm, from: "private func noteHandshake(", to: "\n    }\n")
        XCTAssertTrue(proof.contains("Task { @MainActor [weak self] in self?.applyQueuedReapply() }"))
        let synchronous = proof.components(separatedBy: "\n").filter { line in
            let code = line.trimmingCharacters(in: .whitespaces)
            return !code.hasPrefix("//") && code.contains("applyQueuedReapply()") && !code.hasPrefix("Task {")
        }
        XCTAssertEqual(synchronous, [], "noteHandshake applies a kept change in the arm's own step again")
    }

    /// Review of #634: the arm's fail-closed "hasn't answered yet" is recorded
    /// when it is shown and cleared by the session's proof, so a session that
    /// answers after the 15 s window does not read "Protected" under it.
    func testTheFailClosedNoticeIsClearedByTheProof() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let failClosed = slice(vm, from: "case .keepSessionFailClosed:", to: "case .tearDownFailOpen:")
        XCTAssertTrue(failClosed.contains("error = notice"))
        XCTAssertTrue(failClosed.contains("failClosedNotice = notice"), "the notice is no longer recorded")
        let proof = slice(vm, from: "private func noteHandshake(", to: "\n    }\n")
        guard let proven = proof.range(of: "handshakeProven = true"),
              let cleared = proof.range(of: "if let notice = failClosedNotice {") else {
            return XCTFail("noteHandshake no longer clears the fail-closed notice")
        }
        XCTAssertLessThan(proven.lowerBound, cleared.lowerBound)
        XCTAssertTrue(proof.contains("failClosedNotice = nil"))
        XCTAssertTrue(proof.contains("if error == notice { error = nil }"),
                      "only the notice itself is cleared, never a later message")
        let reset = slice(vm, from: "private func resetSessionState() {", to: "\n    }\n")
        XCTAssertTrue(reset.contains("failClosedNotice = nil"))
    }

    func testTheViewModelAndHomeAreWiredToTheWatch() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let handler = slice(vm, from: "private func handleStatusChange(_ status: NEVPNStatus) {", to: "checkCircuitBreaker()\n    }")
        for fed in [".connected", ".reasserting", ".connecting", ".disconnected", ".disconnecting"] {
            XCTAssertTrue(handler.contains("watch(\(fed))"), "handleStatusChange does not feed \(fed)")
        }
        XCTAssertTrue(handler.contains("redialsOnDrop = killSwitchSystem?.redialsOnDrop ?? false"))
        XCTAssertFalse(handler.contains("isReconnecting = "), "only the watch sets isReconnecting")
        let reset = slice(vm, from: "private func resetSessionState() {", to: "\n    }\n")
        XCTAssertTrue(reset.contains("updateReconnect { $0.stop() }"))
        let proof = slice(vm, from: "private func noteHandshake(", to: "\n    }\n")
        XCTAssertTrue(proof.contains("updateReconnect { $0.proven() }"))
        // Review of #634: the drop's banner goes only once the recovery has
        // ended, i.e. after proven() and only if it is no longer reconnecting.
        if let proven = proof.range(of: "updateReconnect { $0.proven() }"),
           let cleared = proof.range(of: "if !isReconnecting, let dropped, error == dropped { error = nil }") {
            XCTAssertLessThan(proven.lowerBound, cleared.lowerBound, "the banner is cleared before the watch decided")
        } else {
            XCTFail("noteHandshake no longer clears the drop's banner only after the recovery ended")
        }
        XCTAssertTrue(vm.contains("$0.systemChanged(redialsOnDrop: state?.redialsOnDrop ?? false)"))
        XCTAssertTrue(vm.contains("awaitingRedial: isAwaitingRedial || isRenewing,"))

        let home = try source("iosApp/Views/HomeView.swift")
        XCTAssertTrue(home.contains("ConnectAction.resolve(phase: vpnVM.connectionPhase,"))
        let tap = slice(home, from: "private func handleConnectTap() {", to: "\n    }\n")
        XCTAssertTrue(tap.contains("switch ctaAction {"), "the tap no longer follows ConnectAction")
        XCTAssertTrue(tap.contains("vpnVM.disconnect()"))
        XCTAssertTrue(home.contains("case .connected, .reconnecting: return \"Disconnect\""))
    }

    /// Home: Disconnect also works when the app has signed out while the VPN is on.
    /// Signed out, a tap on Disconnect ends the VPN and never asks for an account; a tap on
    /// Connect asks for one, as before.
    func testDisconnectOnHomeWorksAfterASignOut() throws {
        // What the button is with the VPN on, being brought back, and off.
        func action(_ phase: ConnectionPhase, connected: Bool) -> ConnectAction {
            ConnectAction.resolve(phase: phase, isSwitching: false, isConnected: connected, isConnecting: false)
        }
        XCTAssertEqual(action(.protected, connected: true), .disconnect)
        XCTAssertEqual(action(.connecting, connected: true), .disconnect)
        XCTAssertEqual(action(.reconnecting, connected: false), .disconnect)
        XCTAssertEqual(action(.disconnected, connected: false), .connect)

        let home = try source("iosApp/Views/HomeView.swift")
        let tap = slice(home, from: "private func handleConnectTap() {", to: "\n    }\n")
        // Signed out, and the button does not say Disconnect: the account, nothing else.
        let account = slice(tap, from: "if isGuest && ctaAction != .disconnect {", to: "} else {")
        XCTAssertTrue(account.contains("authVM.provisionAnonymously(reason: .connect)"))
        XCTAssertFalse(account.contains("vpnVM."))
        // Every other tap does what the button says, and none of them asks for an account.
        let button = slice(tap, from: "} else {", to: "\n    }\n")
        XCTAssertTrue(slice(button, from: "case .disconnect:", to: "case .connect:").contains("vpnVM.disconnect()"))
        XCTAssertFalse(button.contains("authVM."), "Disconnect asks for an account")
    }
}
