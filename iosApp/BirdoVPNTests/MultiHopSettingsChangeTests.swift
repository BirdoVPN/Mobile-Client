import XCTest

/// A setting changed while a Multi-Hop session is up. The tunnel is
/// rebuilt so that the setting takes effect, and the rebuilt tunnel has to be
/// the same pair of servers. It once came back as a single hop, with the
/// Multi-Hop screen still shown over it.
///
/// What the app sends and what it does with a wrong answer is run here.
/// VpnViewModel cannot be compiled into this bundle, so the way from the
/// setting to that request is read from its source. No tunnel runs in either.
final class MultiHopSettingsChangeTests: XCTestCase {

    // MARK: - Run

    func testTheRebuildRequestNamesBothServersAndTheRunningKey() throws {
        let body = MultiHopBody(entryNodeId: "de-1", exitNodeId: "nl-1", deviceId: nil, clientPublicKey: "k",
                                quantumProtection: nil, pqClientPublicKey: nil, pqClientCanDecapsulate: nil,
                                rebuild: true, currentKeyId: "key-1", dnsFiltering: nil)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any])
        XCTAssertEqual(sent["entryNodeId"] as? String, "de-1")
        XCTAssertEqual(sent["exitNodeId"] as? String, "nl-1")
        XCTAssertEqual(sent["rebuild"] as? Bool, true)
        XCTAssertEqual(sent["currentKeyId"] as? String, "key-1")
    }

    /// The server confirms another exit: the running session stays as it is,
    /// and only the new key is given back.
    func testAnotherExitInTheAnswerKeepsTheRunningPair() {
        let answer = MultiHopRouteInfo(entryNode: MultiHopNodeInfo(id: "de-1", name: "Frankfurt", country: "DE"),
                                       exitNode: MultiHopNodeInfo(id: "us-9", name: "New York", country: "US"),
                                       route: "DE -> US")
        XCTAssertThrowsError(try MultiHopRouteCheck.validate(answer, requestedEntryId: "de-1",
                                                             requestedExitId: "nl-1"))
        let ending = LiveSwitchRetry.directive(for: .routeNotConfirmed, cause: .settingsReapply)
        XCTAssertEqual(ending, .keepSession(.releaseNewKey))
        XCTAssertFalse(ending.stopsTheTunnel)
    }

    // MARK: - Read

    /// A running pair is asked for first: the selected single server is filled
    /// in by the app itself and is there during a Multi-Hop session too.
    func testASettingsChangeTakesTheRunningPairBeforeTheSelectedServer() throws {
        let reapply = try member("func reapplySettings() {")
        XCTAssertTrue(reapply.contains("let target: RebuildTarget if let mh = activeMultiHop { "
            + "target = .multiHop(entry: mh.entry, exit: mh.exit) } else if let server = selectedServer { "
            + "target = .single(server) } else { return }"), reapply)
        XCTAssertTrue(reapply.contains("if vpnManager.liveProfileNeedsRestart {"), reapply)
        XCTAssertEqual(count("legacyRebuild(target)", in: reapply), 1, "the restart path takes another target")
        XCTAssertEqual(count("rebuildLive(target, cause: .settingsReapply, revertSelectionTo: nil)", in: reapply), 1)
        for other in ["connect(", "selectServerLive(", "activeMultiHop = "] {
            XCTAssertFalse(reapply.contains(other), "a settings change goes round the rebuild: \(other)")
        }
    }

    /// In place: the request and the check of the answer both name the pair.
    func testTheRebuildInPlaceAsksForThePairAndChecksIt() throws {
        let rebuild = try member("private func rebuildLive(")
        XCTAssertTrue(rebuild.contains("RebuildContext(target: target, cause: cause,"), rebuild)
        XCTAssertEqual(count("legacyRebuild(", in: rebuild), count("legacyRebuild(target)", in: rebuild))
        let attempt = try member("private func attemptRebuild(")
        XCTAssertTrue(attempt.contains("let target = ctx.target"), attempt)
        XCTAssertTrue(attempt.contains("case .multiHop(let entry, let exit): config = try await "
            + "api.getMultiHopConfig(entryId: entry.id, exitId: exit.id, rebuildOf: oldKeyId)"), attempt)
        XCTAssertTrue(attempt.contains("if case .multiHop(let entry, let exit) = target { do { "
            + "ctx.confirmedRoute = try MultiHopRouteCheck.validate( config.multiHop, "
            + "requestedEntryId: entry.id, requestedExitId: exit.id ).route"), attempt)
        let check = try XCTUnwrap(attempt.range(of: "MultiHopRouteCheck.validate("))
        let swap = try XCTUnwrap(attempt.range(of: "vpnManager.swapConfig(config: config)"))
        XCTAssertLessThan(check.lowerBound, swap.lowerBound, "the tunnel is changed before the answer is checked")
    }

    /// After it, the session on screen is still the pair.
    func testARebuiltPairIsStillShownAsThePair() throws {
        let finish = try member("private func finishRebuild(")
        XCTAssertTrue(finish.contains("case .multiHop(let entry, let exit): activeMultiHop = "
            + "MultiHopSession(entry: entry, exit: exit, route: ctx.confirmedRoute ?? \"\") "
            + "connectedServerId = entry.id"), finish)
        XCTAssertEqual(count("legacyRebuild(", in: finish), count("legacyRebuild(ctx.target)", in: finish))
    }

    /// Stopped and dialled again (Local Network Sharing needs that): the same pair.
    func testTheRestartPathDialsThePairAgain() throws {
        let restart = try member("private func legacyRebuild(_ target: RebuildTarget) {")
        XCTAssertTrue(restart.contains("case .multiHop(let entry, let exit): "
            + "await self.connectMultiHop(entry: entry, exit: exit)"), restart)
    }

    // MARK: - Reading the source

    /// One member of VpnViewModel (to its closing `\n    }`), comments blanked
    /// (SwiftSourceScan) and every run of white space as one space.
    private func member(_ start: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let path = root.appendingPathComponent("iosApp/ViewModels/VpnViewModel.swift")
        let text = SwiftSourceScan.code(try String(contentsOf: path, encoding: .utf8)
            .replacingOccurrences(of: "\r\n", with: "\n"))
        let from = try XCTUnwrap(text.range(of: start), "not found: \(start)", file: file, line: line)
        let to = try XCTUnwrap(text.range(of: "\n    }\n", range: from.upperBound..<text.endIndex),
                               "no end after: \(start)", file: file, line: line)
        return text[from.lowerBound..<to.upperBound].split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func count(_ part: String, in text: String) -> Int {
        text.components(separatedBy: part).count - 1
    }
}
