import XCTest

/// MR-2575 [IOS-REAP-REBUILD-UNREACHABLE], closure option 1: on iOS a reap is
/// found and handled by ONE chain, and this file pins it end to end.
///
/// birdo-web drops the peer from the node before it records `reaped`
/// (cleanup.service.ts), so by the time a reap can be read, the full tunnel is
/// dead. The host's own beat rides that tunnel and does not hear it. What does:
///
///   1. the extension's liveness check (MR-1622, `checkDataPlaneLiveness`)
///      judges the tunnel dead and, before re-dialling, asks
///   2. the dead-key probe (MR-1623, `probeDeadKey`). The probe goes OUTSIDE
///      the tunnel by the owner's decision of 2026-12-05 (MR-2339, option (a)),
///      so it is answered on a dead tunnel: `{valid:false, reason:"reaped"}`.
///   3. Its reply goes through the beat's own path (`actOnHeartbeat`), which
///      gives `.leaveToHost(.rebuild)` and writes the shared `HeartbeatHandOff`.
///   4. The probe's decision is `.keepWatching`: the tunnel is left up for the
///      host instead of re-dialling a released key (the 180 s backstop still
///      charges).
///   5. The host acts on the hand-off FIRST in each of the four places
///      `checkCircuitBreaker` runs: the cold start, the foreground beat's
///      timer, the scene turning active, and every status change. It does so
///      through `actOnTunnelHeartbeat`: the gate, the session's route, the
///      step, the rebuild budget, then `rebuildAfterReap()`, which goes in
///      place first (MR-2525).
///
/// The detailed pins of each link live elsewhere and stay there:
/// - DeadTunnelDetectorTests.testAReapedKeyLeavesTheTunnelToTheHostsRebuild
/// - DeadTunnelWiringTests.testAReapedKeyFoundByTheProbeIsTheHostsRebuildNotARevoke
/// - DeadTunnelWiringTests.testTheProbeGoesOutsideTheTunnel
/// - TunnelHeartbeatWiringTests.testNoTeardownWhereThePolicyRedials
/// - TunnelHeartbeatPolicyTests.testTheHandOffCrossesTheProcessBoundary
/// - TunnelHeartbeatWiringTests.testAColdHostNeverDialsAGuessedRoute
/// - TunnelHeartbeatWiringTests.testTheHostCarriesOutTheHandOffAsItsOwnBeatWould
/// - HeartbeatRouteTests, HeartbeatPolicyTests.testReapedIsAQuietRebuildOfTheSameRoute
/// - HeartbeatPolicyTests.testTheRebuildAndTheMoveGoInPlaceFirst
/// - ConnectContractTests (`reaped`: one quiet rebuild)
///
/// This file adds what none of them pinned:
/// - that the liveness check calls the probe;
/// - that the tunnel is left up on `.keepWatching`;
/// - that the hand-off's `.rebuild` reaches `rebuildAfterReap()` and no other path;
/// - the cold-start, timer and scene call sites.
///
/// It also pins the chain as one guard: removing any link fails here, naming
/// the link.
///
/// Source pins: PacketTunnelProvider (NetworkExtension, WireGuardKit),
/// VpnViewModel and ContentView cannot be compiled into this bundle.
final class ReapChainGuardTests: XCTestCase {

    // MARK: - Helpers

    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/ReapChainGuardTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("\(path) not found under \(root.path): this pin would be vacuous")
            return ""
        }
        return try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// Text from `start` up to the next `end`, or "" (failing) when absent.
    private func slice(_ text: String, from start: String, to end: String, link: String,
                       file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let a = text.range(of: start),
              let b = text.range(of: end, range: a.upperBound..<text.endIndex) else {
            XCTFail("reap chain, \(link): not found: \(start) … \(end)", file: file, line: line)
            return ""
        }
        return String(text[a.lowerBound..<b.upperBound])
    }

    /// `steps` appear in `text`, in this order.
    private func assertInOrder(_ steps: [String], in text: String, link: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        var from = text.startIndex
        for step in steps {
            guard let r = text.range(of: step, range: from..<text.endIndex) else {
                return XCTFail("reap chain, \(link): missing or out of order: \(step)", file: file, line: line)
            }
            from = r.upperBound
        }
    }

    /// The body of the switch arm that starts with `arm`, up to the next arm
    /// (`case ` or `default:`) or the switch's closing brace at the arm's own
    /// indent, with comments and whitespace removed. "" (failing) when absent.
    private func caseBody(_ text: String, arm: String, link: String,
                          file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let a = text.range(of: arm) else {
            XCTFail("reap chain, \(link): not found: \(arm)", file: file, line: line)
            return ""
        }
        let lineStart = text[..<a.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
        let indent = String(text[lineStart..<a.lowerBound])
        let rest = text[a.upperBound...]
        let end = ["\n\(indent)case ", "\n\(indent)default:", "\n\(indent)}"]
            .compactMap { rest.range(of: $0)?.lowerBound }
            .min() ?? rest.endIndex
        let body = String(rest[..<end])
            .replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        return body.split(separator: "\n", omittingEmptySubsequences: false)
            .map { (code: Substring) -> Substring in
                guard let comment = code.range(of: "//") else { return code }
                return code[..<comment.lowerBound]
            }
            .joined()
            .filter { !$0.isWhitespace }
    }

    /// `call` is a line of code in `text` (not a mention in a comment).
    private func assertCalls(_ call: String, in text: String, link: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertTrue(lines.contains(call), "reap chain, \(link): \(call) is not called", file: file, line: line)
    }

    // MARK: - The decisions, each feeding the next

    /// The probe's `reaped` reply, carried hop by hop as the code carries it.
    /// Each step's output is the next step's input, so a change anywhere that
    /// stops a reap from reaching the host's rebuild fails here.
    func testAReapFoundByTheProbeIsDecidedAsTheHostsRebuildAllTheWay() throws {
        let reply = try JSONDecoder().decode(
            HeartbeatResult.self, from: Data(#"{"valid":false,"serverOnline":true,"reason":"reaped"}"#.utf8))
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let now = start.addingTimeInterval(40)
        for multiHop in [false, true] {
            // 3. The beat's own path decides: a rebuild, which only the host can do.
            var state = TunnelHeartbeatState()
            let judged = state.decide(reply, keyId: "k1", multiHop: multiHop, startedAt: start,
                                      now: now, sharedLastOk: start.addingTimeInterval(30))
            let action = try XCTUnwrap(judged, "multiHop \(multiHop): the probe's reply is dropped")
            guard case .leaveToHost(let verdict) = action else {
                return XCTFail("multiHop \(multiHop): a reap found by the probe is not handed to the host: \(action)")
            }
            XCTAssertEqual(verdict, .rebuild, "multiHop \(multiHop)")
            //    The hand-off it writes crosses the process boundary as it was written.
            let handOff = HeartbeatHandOff(keyId: "k1", verdict: verdict, decidedAt: now.timeIntervalSince1970)
            let crossed = try JSONDecoder().decode(HeartbeatHandOff.self, from: JSONEncoder().encode(handOff))
            XCTAssertEqual(crossed, handOff)

            // 4. The dead tunnel waits for the host instead of re-dialling a released key.
            let answer = DeadTunnelProbe.answer(reply: reply, handling: .acted(action))
            XCTAssertEqual(answer, .leftToHost, "multiHop \(multiHop)")
            XCTAssertEqual(DeadTunnelProbe.decision(verdict: .unanswered, answer: answer), .keepWatching,
                           "multiHop \(multiHop): the tunnel is not left to the host's rebuild")

            // 5. The host: the gate, the session's route, the step (also past a
            //    trip the data-plane check recorded on the released key), the budget.
            XCTAssertEqual(HeartbeatHandOffGate.admit(handOffKeyId: crossed.keyId, activeKeyId: "k1",
                                                      isConnected: true, busy: false), .proceed)
            let routed = HeartbeatRouting.carry(crossed.verdict.hostOutcome(multiHop: multiHop), knowing: .known)
            XCTAssertEqual(routed, .rebuild, "multiHop \(multiHop): the host does not rebuild the same route")
            for tripped in [false, true] {
                guard case .act(let decided, let clearTrip) = HeartbeatHandOffGate.step(routed: routed,
                                                                                       tripped: tripped) else {
                    XCTFail("multiHop \(multiHop), tripped \(tripped): the host never acts on the reap")
                    continue
                }
                XCTAssertEqual(clearTrip, tripped)
                var budget = HeartbeatRebuildBudget()
                XCTAssertEqual(budget.admit(decided, now: now), .rebuild,
                               "multiHop \(multiHop), tripped \(tripped): the first reap is not rebuilt")
            }
        }
    }

    // MARK: - The wiring, link by link

    /// Every link of the chain, in the code that carries it out. A link that
    /// is removed or moved off the path fails here, and the message names it.
    func testEveryLinkOfTheReapChainIsWired() throws {
        let provider = try source("PacketTunnel/PacketTunnelProvider.swift")
        let vm = try source("iosApp/ViewModels/VpnViewModel.swift")
        let content = try source("iosApp/ContentView.swift")

        // 1-2. The liveness check judges the tunnel dead, asks the probe, sends
        //      its reply through the beat's path, and decides from the answer.
        let live = slice(provider, from: "private func checkDataPlaneLiveness(", to: "\n    }\n",
                         link: "1, the liveness check")
        assertInOrder(["DeadTunnelDetector.assess(",
                       "case .unanswered, .stalled:\n            break\n",
                       "let reply = await probeDeadKey(",
                       "actOnHeartbeat(reply, keyId: keyId) { handling = $0 }",
                       "DeadTunnelProbe.answer(reply: reply, handling: handling)",
                       "DeadTunnelProbe.decision(verdict: verdict, answer: answer)",
                       "case .keepWatching:"],
                      in: live, link: "1-2, a dead tunnel asks the probe and acts on its answer")
        let probe = slice(provider, from: "private func probeDeadKey(", to: "\n    }\n", link: "2, the probe")
        XCTAssertTrue(probe.contains("JSONDecoder().decode(HeartbeatResult.self, from: data)"),
                      "reap chain, 2: the probe does not read a `reaped` reply as the beat does")

        // 3. The beat's path hands the rebuild to the host.
        let act = slice(provider, from: "private func actOnHeartbeat(", to: "\n    }\n", link: "3, the beat's path")
        let leave = slice(act, from: "case .leaveToHost(let verdict):", to: "case .stop(let verdict):",
                          link: "3, the hand-off")
        assertInOrder(["TunnelBreakerStore.shared.setHeartbeatHandOff(",
                       "HeartbeatHandOff(keyId: keyId, verdict: verdict, decidedAt: now.timeIntervalSince1970))"],
                      in: leave, link: "3, the rebuild is handed to the host")

        // 4. A reap leaves the tunnel up for the host's rebuild.
        let keep = slice(live, from: "case .keepWatching:", to: "case .done:", link: "4, the tunnel is left up")
        XCTAssertTrue(keep.contains("liveness.unansweredSince = nil"),
                      "reap chain, 4: the FAST rule's clock is not started again")
        // A deny-list of the teardown helpers known today: a new teardown
        // helper must be added here, or this check will not see it.
        for teardown in ["cancelTunnelWithError", "endTunnel", "handleDataPlaneFailure", "stopHeartbeat", "adapter.stop",
                         "stopTunnel", "recordFailure"] {
            XCTAssertFalse(keep.contains(teardown),
                           "reap chain, 4: the tunnel is torn down before the host can rebuild it: \(teardown)")
        }

        // 5. The host acts on the hand-off first, in each of the four places.
        let check = slice(vm, from: "func checkCircuitBreaker() {", to: "\n    }\n", link: "5, checkCircuitBreaker")
        XCTAssertTrue(check.hasPrefix("func checkCircuitBreaker() {\n        actOnTunnelHeartbeat()\n"),
                      "reap chain, 5: checkCircuitBreaker does not act on the hand-off first")
        let coldStart = slice(vm, from: "    init(api: APIClient = .shared,", to: "\n    }\n",
                              link: "5, the cold start")
        assertCalls("checkCircuitBreaker()", in: coldStart, link: "5, the cold start")
        let timer = slice(vm, from: "heartbeatTimer = Timer.scheduledTimer(withTimeInterval: Self.heartbeatInterval,",
                          to: "await self?.sendHeartbeat()", link: "5, the foreground beat's timer")
        assertCalls("self?.checkCircuitBreaker()", in: timer, link: "5, the foreground beat's timer")
        let scene = slice(content, from: ".onChange(of: scenePhase) { _, phase in", to: "\n        }\n",
                          link: "5, the scene turning active")
        assertInOrder(["guard phase == .active else { return }", "vpnVM.checkCircuitBreaker()"],
                      in: scene, link: "5, the scene turning active")
        assertCalls("vpnVM.checkCircuitBreaker()", in: scene, link: "5, the scene turning active")
        let status = slice(vm, from: "private func handleStatusChange(_ status: NEVPNStatus) {", to: "\n    }\n",
                           link: "5, every status change")
        XCTAssertTrue(status.hasSuffix("\n        checkCircuitBreaker()\n    }\n"),
                      "reap chain, 5, every status change: it does not end in checkCircuitBreaker()")

        // 5. The host carries the hand-off out: gate, route, step, budget, then
        //    the rebuild, for `.rebuild` and nothing else.
        let host = slice(vm, from: "private func actOnTunnelHeartbeat() {", to: "\n    }\n",
                         link: "5, actOnTunnelHeartbeat")
        assertInOrder(["HeartbeatHandOffGate.admit(handOffKeyId: handOff.keyId,",
                       "heartbeatRouteKnowledge(for: handOff.keyId)",
                       "HeartbeatRouting.carry(",
                       "HeartbeatHandOffGate.step(",
                       "heartbeatRebuildBudget.admit(decided, now: now)",
                       "case .rebuild:\n            rebuildAfterReap()"],
                      in: host, link: "5, the host rebuilds a handed-over reap")
        // "Nothing else": the `.rebuild` arm's whole body, without comments and
        // whitespace, is that one call. A second call in the arm fails here.
        let rebuildArm = caseBody(host, arm: "case .rebuild:\n", link: "5, the `.rebuild` arm")
        XCTAssertEqual(rebuildArm, "rebuildAfterReap()",
                       "reap chain, 5: the `.rebuild` arm does more than rebuildAfterReap(): \(rebuildArm)")
        XCTAssertTrue(vm.contains("private func rebuildAfterReap() {"), "reap chain, 5: the rebuild is gone")
    }
}
