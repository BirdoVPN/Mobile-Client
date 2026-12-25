import XCTest

/// #605 review round 1 (2026-12-05): where the dead-tunnel probe meets
/// the extension's heartbeat (MR-2524), and the host's lapsed-trip fail-open.
///
/// Source pins: PacketTunnelProvider (NetworkExtension, WireGuardKit) and
/// VpnViewModel cannot be compiled into this bundle. The decisions themselves
/// run in DeadTunnelDetectorTests and TunnelHeartbeatPolicyTests.
final class DeadTunnelWiringTests: XCTestCase {

    // MARK: - Helpers

    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/DeadTunnelWiringTests.swift -> .../iosApp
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

    private func reply(_ json: String) throws -> HeartbeatResult {
        try JSONDecoder().decode(HeartbeatResult.self, from: Data(json.utf8))
    }

    /// What the 30 s beat's state decides for `json`, about a key whose beats
    /// began 40 s ago and were last good just now.
    private func beatAction(_ json: String) throws -> TunnelHeartbeatAction? {
        var state = TunnelHeartbeatState()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        return state.decide(try reply(json), keyId: "k1", multiHop: false,
                            startedAt: start, now: start.addingTimeInterval(40),
                            sharedLastOk: start.addingTimeInterval(30))
    }

    /// The probe reads its reply exactly as the beat does and hands it to the
    /// beat's own path (`actOnHeartbeat`), and the dead-tunnel path has no
    /// `revoked` charge of its own.
    private func assertTheProbeGoesThroughTheBeatsPath(file: StaticString = #filePath, line: UInt = #line) throws {
        let provider = try source("PacketTunnel/PacketTunnelProvider.swift")
        let probe = slice(provider, from: "private func probeDeadKey(", to: "\n    }\n", file: file, line: line)
        XCTAssertTrue(probe.contains("JSONDecoder().decode(HeartbeatResult.self, from: data)"),
                      "the probe does not read its reply as the beat does", file: file, line: line)
        XCTAssertFalse(probe.contains("JSONSerialization"), "the probe reads `valid` by itself again",
                       file: file, line: line)
        let live = slice(provider, from: "private func checkDataPlaneLiveness(", to: "\n    }\n", file: file, line: line)
        XCTAssertTrue(live.contains("actOnHeartbeat(reply, keyId: keyId) { handling = $0 }"),
                      "the probe's reply does not go through the beat's own path", file: file, line: line)
        XCTAssertFalse(live.contains("connectionRevoked"), "the dead-tunnel path ends a session by itself",
                       file: file, line: line)
        XCTAssertFalse(live.contains("charge(.revoked"), "the dead-tunnel path charges `revoked` by itself",
                       file: file, line: line)
        // The one `revoked` charge stays the beat's ending (TunnelHeartbeatWiringTests).
        XCTAssertEqual(provider.components(separatedBy: "handleDataPlaneFailure(.revoked").count - 1, 1,
                       "a heartbeat reply charges the breaker somewhere else too", file: file, line: line)
    }

    // MARK: - Review MEDIUM-2: the probe's reply is the beat's reply

    /// `{valid:false, reason:"reaped"}` is the host's quiet rebuild (MR-2524),
    /// never a revoke: the probe hands it over like the beat does.
    func testAReapedKeyFoundByTheProbeIsTheHostsRebuildNotARevoke() throws {
        XCTAssertEqual(try beatAction(#"{"valid":false,"serverOnline":true,"reason":"reaped"}"#),
                       .leaveToHost(.rebuild))
        XCTAssertEqual(HeartbeatHandOff.Verdict.rebuild.hostOutcome(multiHop: false), .rebuild)
        try assertTheProbeGoesThroughTheBeatsPath()
    }

    /// A key removed with its drained server is the host's move, not a revoke.
    func testADrainedServerFoundByTheProbeIsTheHostsMove() throws {
        XCTAssertEqual(try beatAction(#"{"valid":false,"serverOnline":false,"reason":"server_offline"}"#),
                       .leaveToHost(.moveServer))
        XCTAssertEqual(HeartbeatHandOff.Verdict.moveServer.hostOutcome(multiHop: false), .moveServer)
        try assertTheProbeGoesThroughTheBeatsPath()
    }

    /// An ENDING still stops the session through the breaker's `revoked`
    /// budget, in the beat's ending branch, after saying which ending it was.
    func testAnEndingFoundByTheProbeStillChargesRevoked() throws {
        XCTAssertEqual(try beatAction(#"{"valid":false,"serverOnline":true,"reason":"revoked"}"#),
                       .stop(.revoked))
        let provider = try source("PacketTunnel/PacketTunnelProvider.swift")
        let act = slice(provider, from: "private func actOnHeartbeat(", to: "\n    }\n")
        let stop = slice(act, from: "case .stop(let verdict):", to: "\n    }\n")
        XCTAssertTrue(stop.contains("handleDataPlaneFailure(.revoked, error: TunnelError.connectionRevoked)"))
        try assertTheProbeGoesThroughTheBeatsPath()
    }

    // MARK: - Review NOTE: the probe goes outside the tunnel

    /// `DeadTunnelProbe.decision` is built on the probe going OUTSIDE the
    /// tunnel (`deadKeyProbeSession`: NetworkExtension routes a packet tunnel
    /// provider's own connections outside its tunnel; the owner's decision of
    /// 2026-12-05 keeps it there, MR-2339 option (a), whichever way the 30 s
    /// beat goes). There it is answered on a dead tunnel (a revoked or
    /// reaped key is found), and a live key proves nothing about the data
    /// plane, so the verdict stands. A probe moved through the tunnel is always
    /// unanswered on a dead tunnel, and a live key there proves the data plane
    /// works: the decision must change with it, so this fails until it is
    /// looked at.
    func testTheProbeGoesOutsideTheTunnel() throws {
        let provider = try source("PacketTunnel/PacketTunnelProvider.swift")
        let probe = slice(provider, from: "private func probeDeadKey(", to: "\n    }\n")
        XCTAssertTrue(probe.contains("try await deadKeyProbeSession.data(for: request)"),
                      "the probe no longer goes outside the tunnel: revisit DeadTunnelProbe.decision")
        XCTAssertFalse(probe.contains("heartbeatTransport"), "the probe rides the tunnel")
        let session = slice(provider, from: "private lazy var deadKeyProbeSession: URLSession = {", to: "\n    }()\n")
        for through in ["virtualInterface", "requiredInterface", "ThroughTunnel"] {
            XCTAssertFalse(session.contains(through), "deadKeyProbeSession is bound to the tunnel: \(through)")
        }
    }

    // MARK: - Review LOW-3: a lapsed trip under the host's own rebuild

    /// While the host's own rebuild, switch or disconnect owns the session (the
    /// hand-off gate's `.wait`), a lapsed trip does not fail open: that would
    /// stop the session mid-swap and DELETE the key it is replacing. It is
    /// retried on the next pass, like a fail-open that could not run.
    func testALapsedTripNeverFailsOpenUnderTheHostsOwnRebuild() throws {
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let check = slice(vm, from: "func checkCircuitBreaker() {", to: "\n    }\n")
        let lapsed = slice(check, from: "if record.trippedAt != nil {", to: "store.clear()")
        guard let wait = lapsed.range(of: "guard !(isRebuildingLive || isTearingDownForRedial) else { return }"),
              let failOpen = lapsed.range(of: "guard vpnManager.failOpenAndStop() else { return }") else {
            return XCTFail("a lapsed trip fails open while the host's own rebuild owns the session")
        }
        XCTAssertLessThan(wait.lowerBound, failOpen.lowerBound)
        // The same `busy` the hand-off gate is fed.
        let act = slice(vm, from: "private func actOnTunnelHeartbeat() {", to: "\n    }\n")
        XCTAssertTrue(act.contains("busy: isRebuildingLive || isTearingDownForRedial)"))
    }

    /// A trip that still counts waits the same way, before it says or stops
    /// anything. Otherwise a server switch or a settings change in the minutes
    /// after a held tunnel came back ended the VPN and turned the kill switch
    /// off instead of switching. A switch that succeeds clears the trip.
    func testACurrentTripNeverFailsOpenUnderTheHostsOwnRebuild() throws {
        let vm = SwiftSourceScan.code(try source("iosApp/ViewModels/VpnViewModel.swift"))
        let check = slice(vm, from: "func checkCircuitBreaker() {", to: "\n    }\n")
        // What follows the branch for a lapsed trip, which ends in this clear.
        XCTAssertEqual(check.components(separatedBy: "store.clear()").count - 1, 1)
        let current = slice(check, from: "store.clear()", to: "\n    }\n")
        guard let wait = current.range(of: "guard !(isRebuildingLive || isTearingDownForRedial) else { return }"),
              let banner = current.range(of: "breakerTrip = record"),
              let failOpen = current.range(of: "guard vpnManager.failOpenAndStop() else { return }") else {
            return XCTFail("a current trip fails open while the host's own rebuild owns the session")
        }
        XCTAssertLessThan(wait.lowerBound, banner.lowerBound)
        XCTAssertLessThan(banner.lowerBound, failOpen.lowerBound)
        let finish = slice(vm, from: "private func finishRebuild(", to: "\n    }\n")
        let commit = slice(finish, from: "case .commitNew:", to: "case .revertToOld:")
        XCTAssertTrue(commit.contains("clearCircuitBreaker()"), "a switch that succeeded leaves the trip behind")
    }
}
