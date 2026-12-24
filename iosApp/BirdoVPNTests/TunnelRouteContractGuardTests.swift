import XCTest

/// MR-953 F1 (MR-2339) and F3: the heartbeat's call sites and the IPv6
/// placeholder's, which this bundle cannot compile.
///
/// The PacketTunnel extension (NetworkExtension) is not linked into this
/// un-hosted bundle, so the heartbeat's helpers are tested directly
/// (HeartbeatHTTPTests, HeartbeatExchangeTests, HeartbeatTrustTests) and this
/// file reads the sources to check the helpers are actually WIRED: a refactor
/// of the provider that drops a call site fails here instead of shipping
/// quietly.
///
/// The F1 part of #621, recut on top of #605 (MR-1622/MR-1623), and its guard
/// for F3 (MR-3019; the placeholder itself came with #658). F2 is in
/// KillSwitchProfileTests and F4 in TunnelSettingsApplyWiringTests.
final class TunnelRouteContractGuardTests: XCTestCase {

    /// iosApp/, from this file's own path (iosApp/BirdoVPNTests/...).
    private let iosRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// The file's text, CRLF read as LF (PacketTunnelProvider.swift is CRLF).
    private func source(_ relative: String) throws -> String {
        let url = iosRoot.appendingPathComponent(relative)
        return try String(contentsOf: url, encoding: .utf8)
            .replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// Code only: comments blanked, so prose about the old behaviour cannot
    /// satisfy or trip a check. MR-2833 (from #710's review): SwiftSourceScan
    /// reads comments as the compiler does. The line-based cut it replaced
    /// dropped the rest of a line at a `//` inside a string, a URL's, and kept
    /// block comments.
    private func code(_ relative: String) throws -> String {
        SwiftSourceScan.code(try source(relative))
    }

    /// From `start` to the end of that member (`\n    }`), failing when absent.
    private func member(_ start: String, in text: String,
                        file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), "not found: \(start)", file: file, line: line)
        let to = try XCTUnwrap(text.range(of: "\n    }", range: from.upperBound..<text.endIndex),
                               "no end after: \(start)", file: file, line: line)
        return String(text[from.lowerBound..<to.upperBound])
    }

    /// Everything after `marker`, failing when it is absent (where a bare
    /// `components(separatedBy:).last` would hand back the whole text).
    private func after(_ marker: String, in text: String,
                       file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let at = try XCTUnwrap(text.range(of: marker), "not found: \(marker)", file: file, line: line)
        return String(text[at.upperBound...])
    }

    private func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// One `case` of a switch: from `label` to the next `case .`, or to the
    /// end of `text`.
    private func branch(_ label: String, in text: String,
                        file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let rest = try after(label, in: text, file: file, line: line)
        guard let next = rest.range(of: "case .") else { return rest }
        return String(rest[..<next.lowerBound])
    }

    // MARK: F3, local patch 6

    func testTheGeneratorGivesAV4OnlyTunnelThePlaceholder() throws {
        let generator = try code("Vendor/wireguard-apple/Sources/WireGuardKit/PacketTunnelSettingsGenerator.swift")
        XCTAssertTrue(generator.contains("TunnelIPv6Blackhole.addressesToAdd(tunnelHasIPv6Address: !ipv6Addresses.isEmpty"),
                      "the placeholder decision must see the interface's own IPv6 addresses")
        XCTAssertTrue(generator.contains("ipv6RoutedIntoTunnel: !ipv6IncludedRoutes.isEmpty"))
        XCTAssertTrue(generator.contains("ipv6Addresses.append(NEIPv6Route(destinationAddress: placeholder.address"))
        XCTAssertTrue(generator.contains("NEIPv6Settings(addresses: ipv6Addresses.map"),
                      "the NEIPv6Settings must be built from the list the placeholder was added to")
    }

    // MARK: F1

    /// The extension's 30 s heartbeat goes out as in 1.4.40: on the provider's
    /// own pinned URLSession, outside the tunnel. The way through the tunnel
    /// (`heartbeatTransport`, MR-953 F1) stays in the tree, unused: it has not
    /// run on a device, and a beat that never arrives costs a working tunnel
    /// its key after 12 minutes. When it has, the one send line goes back and
    /// this test with it.
    func testTheHeartbeatGoesOutAsIn1440() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let beat = try member("private func sendHeartbeat(", in: provider)
        XCTAssertTrue(beat.contains("result = .success(try await deadKeyProbeSession.data(for: request))"),
                      "the beat no longer goes out as in 1.4.40")
        XCTAssertEqual(count("TunnelHeartbeatTransport(provider: self)", in: provider), 1)
        XCTAssertEqual(count("heartbeatTransport", in: provider), 1, "the way through the tunnel is used before its device run")
        // Its answer says nothing about the tunnel, so it never takes a held one back (HeldTunnelTests).
        XCTAssertFalse(beat.contains("_heldTunnel"), "an answered check-in counts for the held tunnel")
        XCTAssertFalse(provider.contains("noteCheckIn"), "an answered check-in counts for the held tunnel")
        // MR-2832: no way into the tunnel is HeartbeatBeatOutcome's `.skipped`
        // (HeartbeatBeatTests), and the skip only says so.
        let skipped = try branch("case .skipped:", in: beat)
        XCTAssertTrue(skipped.contains("os_log(\"Heartbeat skipped: no route into the tunnel\", log: log, type: .info)"),
                      "no way into the tunnel must skip the beat, never send it around the tunnel")
        XCTAssertFalse(skipped.contains("send(") || skipped.contains(".data(for:"), "a skipped beat is sent some other way")
        XCTAssertFalse(provider.contains("heartbeatSession"), "a second session next to the pinned one")
        // #605 review NIT: main's comments said the heartbeat's URLSession
        // "rides the live tunnel". It never did.
        XCTAssertFalse(try source("PacketTunnel/PacketTunnelProvider.swift").contains("rides the live tunnel"))
    }

    /// Owner decision, 2026-12-05 (MR-2339, option (a)): the MR-1623 dead-key
    /// probe goes outside the tunnel, on a direct, pinned URLSession. It runs
    /// right after the tunnel is judged dead and must be answered then, which
    /// only a connection outside the tunnel can be: that is how a revoked or
    /// reaped key is found on a dead tunnel. For now the beat uses the same
    /// session (above), and nothing else does.
    ///
    /// One switch point each: moving the probe into the tunnel (option (b))
    /// changes its one send, and
    /// DeadTunnelWiringTests.testTheProbeGoesOutsideTheTunnel then asks for
    /// `DeadTunnelProbe.decision` to be revisited.
    func testOnlyTheBeatAndTheDeadKeyProbeGoOutsideTheTunnel() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let probe = try member("private func probeDeadKey(", in: provider)
        XCTAssertTrue(probe.contains("try await deadKeyProbeSession.data(for: request)"),
                      "the dead-key probe no longer goes outside the tunnel on its own session")
        XCTAssertFalse(probe.contains("heartbeatTransport"))

        XCTAssertEqual(count(".data(for:", in: provider), 2, "the beat's send and the probe's are the only URLSession requests")
        XCTAssertEqual(count("deadKeyProbeSession", in: provider), 3, "declared once, used twice: by the beat and by the probe")
        XCTAssertEqual(count("URLSession(", in: provider), 1, "the pinned session is the only URLSession")

        let session = try member("private lazy var deadKeyProbeSession: URLSession = {", in: provider)
        XCTAssertTrue(session.contains("URLSession(configuration: config,"))
        XCTAssertTrue(session.contains("delegate: DeadKeyProbePinningDelegate(),"))
        XCTAssertTrue(session.contains("URLSessionConfiguration.ephemeral"))
        for through in ["virtualInterface", "requiredInterface", "ThroughTunnel"] {
            XCTAssertFalse(session.contains(through), "the probe's session is bound to the tunnel: \(through)")
        }

        // Pinned with the beat's own pin set and decision, failing closed.
        let delegate = try after("private final class DeadKeyProbePinningDelegate: NSObject, URLSessionDelegate {",
                                 in: provider)
        XCTAssertTrue(delegate.contains("if HeartbeatPins.isTrusted(trust, host: challenge.protectionSpace.host) {"))
        XCTAssertTrue(delegate.contains("completionHandler(.useCredential, URLCredential(trust: trust))"))
        XCTAssertTrue(delegate.contains("completionHandler(.cancelAuthenticationChallenge, nil)"))
        XCTAssertFalse(delegate.contains("SecTrustEvaluateWithError"),
                       "a second trust decision next to PinnedTrust's")
        XCTAssertEqual(count("HeartbeatPins.isTrusted(", in: provider), 1)
    }

    /// Both ways into the tunnel are Apple's, there is no third, and the beat
    /// is skipped (never sent around the tunnel) when neither is available.
    func testTheTransportOnlyEverConnectsThroughTheTunnel() throws {
        let transport = try code("PacketTunnel/TunnelHeartbeatTransport.swift")
        XCTAssertTrue(transport.contains("parameters.requiredInterface = interface"))
        XCTAssertTrue(transport.contains("provider.virtualInterface"))
        XCTAssertTrue(transport.contains("createTCPConnectionThroughTunnel(to: endpoint, enableTLS: true"))
        XCTAssertTrue(transport.contains("throw TransportError.tunnelUnavailable"))
        XCTAssertFalse(transport.contains("URLSession"))
        XCTAssertFalse(transport.contains("createTCPConnection(to:"),
                       "NEProvider.createTCPConnection goes OUTSIDE the tunnel")
        XCTAssertFalse(transport.contains("createUDPSession(to:"),
                       "NEProvider.createUDPSession goes OUTSIDE the tunnel")
        XCTAssertEqual(transport.components(separatedBy: "NWConnection(").count - 1, 1,
                       "every NWConnection must be the one built on the tunnel's interface")
    }

    /// MR-2833 (from #710's review): the checks above read two files by name.
    /// This one reads every Swift file the PacketTunnel target compiles
    /// (`SwiftSourceScan.packetTunnelSources`, from project.yml), so a file
    /// added to the target cannot open a connection outside the tunnel unseen:
    /// the transport's NWConnection and the URLSession of the beat and the
    /// dead-key probe stay the only ones, each in its own file.
    func testNoOtherFileInTheExtensionOpensAConnection() throws {
        let files = try SwiftSourceScan.packetTunnelSources(iosRoot: iosRoot)
        XCTAssertTrue(files.contains("PacketTunnel/PacketTunnelProvider.swift"))
        XCTAssertTrue(files.contains("PacketTunnel/TunnelHeartbeatTransport.swift"))
        var sources: [String: String] = [:]
        for file in files { sources[file] = try code(file) }
        func holders(_ needle: String) -> [String] { sources.filter { $0.value.contains(needle) }.map(\.key).sorted() }
        func total(_ needle: String) -> Int { sources.values.reduce(0) { $0 + count(needle, in: $1) } }

        XCTAssertEqual(holders("NWConnection("), ["PacketTunnel/TunnelHeartbeatTransport.swift"])
        XCTAssertEqual(total("NWConnection("), 1, "every NWConnection must be the one built on the tunnel's interface")
        XCTAssertEqual(holders("URLSession("), ["PacketTunnel/PacketTunnelProvider.swift"])
        XCTAssertEqual(total("URLSession("), 1, "the pinned session is the extension's only URLSession")
        XCTAssertEqual(total(".data(for:"), 2, "the beat's send and the probe's are the extension's only URLSession requests")
        for outside in ["createTCPConnection(to:", "createUDPSession(to:", "URLSession.shared", ".dataTask(with:",
                        ".upload(for:", ".download(for:", ".bytes(for:", "nw_connection_create(", "CFStreamCreatePairWith"] {
            XCTAssertEqual(holders(outside), [], "\(outside) in the extension")
        }
    }

    /// The pin check runs on both ways in, before a byte is written.
    func testTheTransportIsPinned() throws {
        let transport = try code("PacketTunnel/TunnelHeartbeatTransport.swift")
        XCTAssertEqual(transport.components(separatedBy: "HeartbeatPins.isTrusted(").count - 1, 2)
        XCTAssertTrue(transport.contains("sec_protocol_options_set_verify_block"))
        // iOS 17 path: the write waits for the gate, and only this pin check opens it.
        XCTAssertTrue(transport.contains("switch writeGate.connected() {"))
        XCTAssertEqual(transport.components(separatedBy: "writeGate.approve()").count - 1, 1)
        let approval = try XCTUnwrap(transport.range(of: "writeGate.approve()"))
        let check = try XCTUnwrap(transport.range(of: "if HeartbeatPins.isTrusted(trust, host: host) {"))
        XCTAssertLessThan(check.lowerBound, approval.lowerBound, "approval must follow the pin check")
        XCTAssertEqual(transport.components(separatedBy: "connection.write(").count - 1, 1,
                       "the one write is the one behind the gate")
        // The decision both paths end in is PinnedTrust's, run by HeartbeatTrustTests;
        // the provider only supplies the production pin set.
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        XCTAssertTrue(provider.contains("static func isTrusted(_ trust: SecTrust, host: String) -> Bool"))
        XCTAssertTrue(provider.contains("PinnedTrust.isTrusted(trust, host: host, pins: pins)"))
        let trust = try code("PacketTunnel/HeartbeatTrust.swift")
        let evaluate = try XCTUnwrap(trust.range(of: "SecTrustEvaluateWithError(trust, &trustError)"))
        let match = try XCTUnwrap(trust.range(of: "pins.contains(hash)"))
        XCTAssertLessThan(evaluate.lowerBound, match.lowerBound, "standard validation must run before the pin match")
    }

    /// TLS 1.2 is the floor on BOTH ways in. The iOS 17 / macOS 14 path used
    /// to pass no TLS parameters at all, i.e. the system's default floor.
    func testBothPathsRefuseTLSBelow12() throws {
        let transport = try code("PacketTunnel/TunnelHeartbeatTransport.swift")
        XCTAssertTrue(transport.contains("sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)"))
        XCTAssertTrue(transport.contains("tls.minimumSSLProtocolVersion = Self.minimumTLSVersion"))
        // kTLSProtocol12 == 8 in Security's SSLProtocol.
        XCTAssertTrue(transport.contains("private static let minimumTLSVersion = 8"))
        XCTAssertTrue(transport.contains("tlsParameters: tls, delegate: self"))
        XCTAssertFalse(transport.contains("tlsParameters: nil"),
                       "nil TLS parameters leave the minimum version to the system default")
    }

    /// The iOS 18 / macOS 15 path: ATS cipher suites only, and no TLS session
    /// resumption, so the verify block (the pin check) runs on every connection.
    func testTheInterfacePathUsesATSCiphersAndNoResumption() throws {
        let transport = try code("PacketTunnel/TunnelHeartbeatTransport.swift")
        let modern = try XCTUnwrap(transport.components(separatedBy: "private final class InterfaceExchange").last)
        XCTAssertTrue(modern.contains("sec_protocol_options_append_tls_ciphersuite_group(options, .ats)"))
        XCTAssertTrue(modern.contains("sec_protocol_options_set_tls_resumption_enabled(options, false)"))
        let verify = try XCTUnwrap(modern.range(of: "sec_protocol_options_set_verify_block"))
        let noResume = try XCTUnwrap(modern.range(of: "sec_protocol_options_set_tls_resumption_enabled"))
        XCTAssertLessThan(noResume.lowerBound, verify.lowerBound, "set on the same options, before the connection")
    }

    /// The request's own timeout reaches the exchange (HeartbeatExchangeTests
    /// runs the rule and the completion): a request that asks for less than
    /// the beat's 20 s gets it, not the 20 s.
    func testTheTransportHonoursTheRequestsTimeout() throws {
        let transport = try code("PacketTunnel/TunnelHeartbeatTransport.swift")
        XCTAssertTrue(transport.contains("let deadline = HeartbeatExchangeTimeout.seconds(for: request, cap: timeout)"))
        XCTAssertTrue(transport.contains("try await completion.run(timeout: deadline,"))
        XCTAssertFalse(transport.contains("completion.run(timeout: timeout,"), "the fixed 20 s is back")
        XCTAssertTrue(transport.contains("timeout: TimeInterval = HeartbeatExchangeTimeout.cap"))
    }

    /// No connection is opened after the exchange was stopped, on either path;
    /// the iOS 17 delegate outlives its connection; and a close right after a
    /// complete answer is the answer. HeartbeatExchangeTests runs the slot, the
    /// start guard and the close rule; this pins that the exchanges use them.
    func testTheExchangesNeverOpenAfterAStop() throws {
        let exchange = try code("PacketTunnel/HeartbeatExchange.swift")
        XCTAssertTrue(exchange.contains("guard !isFinished else { return }"))
        let transport = try code("PacketTunnel/TunnelHeartbeatTransport.swift")
        let legacy = try XCTUnwrap(transport.components(separatedBy: "private final class LegacyTunnelExchange").last)
        XCTAssertTrue(legacy.contains("guard let connection = slot.open(retaining: self, {"))
        // A connection a stop raced while it was being made is cancelled by
        // the open; the slot's release fallback runs on the exchange's queue.
        XCTAssertTrue(legacy.contains("}, cancel: { $0.cancel() }) else { return }"))
        XCTAssertTrue(legacy.contains("self.slot = HeartbeatConnectionSlot(queue: queue)"))
        XCTAssertTrue(legacy.contains("slot.stop()?.cancel()"))
        XCTAssertEqual(legacy.components(separatedBy: "slot.ended()").count - 1, 1)
        let cancelled = try XCTUnwrap(legacy.components(separatedBy: "case .cancelled:").last)
        XCTAssertTrue(cancelled.prefix(200).contains("ended()"), "the delegate is let go only at .cancelled")
        XCTAssertFalse(legacy.contains("__NWTCPConnection?"), "a connection outside the slot is back")
        // The window counts comments: SwiftSourceScan blanks them in place
        // (MR-2833), it no longer drops them, so the comment above the call
        // stays inside it.
        let disconnected = try XCTUnwrap(legacy.components(separatedBy: "case .disconnected:").last)
        XCTAssertTrue(disconnected.prefix(600).contains("HeartbeatExchangeOutcome.atClose("))
        let modern = try XCTUnwrap(transport.components(separatedBy: "private final class InterfaceExchange").last)
        XCTAssertTrue(modern.contains("guard !stopped else { return }"))
    }

    /// MR-2833 (from #710's review): both exchanges read with
    /// `ResponseReader.step` (HeartbeatExchangeTests runs it), so only a clean
    /// close ends the stream; a read error never completes a body that only
    /// the close could end. The iOS 17 path's `.disconnected` passes the
    /// connection's error to `atClose` for the same rule.
    func testOnlyACleanCloseEndsTheStreamOnBothPaths() throws {
        let transport = try code("PacketTunnel/TunnelHeartbeatTransport.swift")
        let modernStart = try XCTUnwrap(transport.range(of: "private final class InterfaceExchange"))
        let legacyStart = try XCTUnwrap(transport.range(of: "private final class LegacyTunnelExchange"))
        XCTAssertLessThan(modernStart.lowerBound, legacyStart.lowerBound)
        let modern = String(transport[modernStart.upperBound..<legacyStart.lowerBound])
        let legacy = String(transport[legacyStart.upperBound...])
        XCTAssertTrue(modern.contains("switch self.reader.step(data, closed: isComplete, failed: error != nil) {"))
        XCTAssertTrue(legacy.contains("switch self.reader.step(data, closed: error == nil && (data?.isEmpty ?? true), failed: error != nil) {"))
        XCTAssertFalse(transport.contains("reader.response(atEOF:"), "an exchange reads around `step` again")
        XCTAssertFalse(transport.contains("let atEOF ="), "an exchange decides the end of the stream itself again")
        let disconnected = try XCTUnwrap(legacy.components(separatedBy: "case .disconnected:").last)
        XCTAssertTrue(disconnected.prefix(600).contains("HeartbeatExchangeOutcome.atClose(reader.received, failed: slot.current?.error != nil)"))
    }

    // MARK: #710's review, LOW-1

    /// A beat the transport failed is logged with its cause: the
    /// `HeartbeatTransportError` case by name, `%{public}`, so Console tells
    /// `connectionFailed` from `untrusted` or `timedOut`. Only that closed
    /// vocabulary is logged. The enum is payload-free, and `CaseIterable`
    /// keeps it so at compile time. An error that is not one of its cases is
    /// logged as "unclassified", never by its own description.
    func testATransportFailureIsLoggedByItsCaseOnly() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let beat = try member("private func sendHeartbeat(", in: provider)
        let failed = try branch("case .transportFailed(let cause):", in: beat)
        XCTAssertTrue(failed.contains(
            "os_log(\"Heartbeat transport failure (ignored): %{public}@\", log: log, type: .info, cause)"),
            "a failed beat is logged without its cause")
        for leak in ["String(describing: error)", "error.localizedDescription", "\\(error)", ".info, error)"] {
            XCTAssertFalse(beat.contains(leak), "the beat logs the error itself: \(leak)")
        }
        // MR-2832: the cause is HeartbeatBeatOutcome's, which HeartbeatBeatTests
        // runs for every case and for errors that are not the transport's.
        let outcome = try code("PacketTunnel/HeartbeatBeat.swift")
        XCTAssertTrue(outcome.contains("(error as? HeartbeatTransportError).map { String(describing: $0) } ?? \"unclassified\""),
                      "the failure's cause is not read from its case")
        let exchange = try code("PacketTunnel/HeartbeatExchange.swift")
        XCTAssertTrue(exchange.contains("enum HeartbeatTransportError: Error, Equatable, CaseIterable {"),
                      "the transport's errors could carry a payload, which the beat's log would make public")
    }

    // MARK: MR-2831 (#710's review, LOW-3)

    /// The liveness loop never awaits a beat. On a dead tunnel the beat runs
    /// to its 20 s deadline, and an awaited beat held the 10 s liveness sample
    /// back by that much. Each beat goes to the loop's `HeartbeatSingleFlight`
    /// (HeartbeatBeatTests runs it), and the loop's cancellation cancels the
    /// beat in flight, so `actOnHeartbeat` still drops a late reply.
    func testTheLivenessLoopNeverAwaitsTheBeat() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let loop = try member("private func startHeartbeat(", in: provider)
        XCTAssertFalse(loop.contains("await self.sendHeartbeat("), "the liveness loop waits for the beat again")
        XCTAssertFalse(loop.contains("sendHeartbeat("), "the loop calls the beat itself instead of launching it")
        XCTAssertTrue(loop.contains("let beats = HeartbeatSingleFlight()"))
        let handler = try after("await withTaskCancellationHandler {", in: loop)
        let split = try XCTUnwrap(handler.range(of: "} onCancel: {"), "the loop has no cancellation handler")
        let operation = String(handler[..<split.lowerBound])
        let onCancel = String(handler[split.upperBound...])
        XCTAssertEqual(count("launchHeartbeat(beats, keyId: keyId, token: token, clientVersion: clientVersion)", in: operation), 2,
                       "both of the loop's beat points launch the beat")
        XCTAssertTrue(operation.contains("checkDataPlaneLiveness(&liveness"), "the liveness check left the cancellable loop")
        XCTAssertTrue(onCancel.prefix(80).contains("beats.cancel()"), "the loop's cancellation no longer reaches the beat")

        let launch = try member("private func launchHeartbeat(", in: provider)
        XCTAssertTrue(launch.contains("beats.launch { [weak self] in"))
        XCTAssertTrue(launch.contains("await self?.sendHeartbeat(keyId: keyId, token: token, clientVersion: clientVersion)"))
        // The definition and the launch: no other place sends a beat.
        XCTAssertEqual(count("sendHeartbeat(keyId:", in: provider), 2, "a beat is sent from somewhere other than the launch")
    }

    // MARK: MR-2832 (#710's review, LOW-4)

    /// What a beat's result means is `HeartbeatBeatOutcome.of` (Foundation-only,
    /// run per class by HeartbeatBeatTests); the provider only carries it out.
    /// Only `.judge`, a 2xx HeartbeatResult, reaches `actOnHeartbeat`.
    func testOnlyAJudgedReplyReachesActOnHeartbeat() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let beat = try member("private func sendHeartbeat(", in: provider)
        XCTAssertTrue(beat.contains("switch HeartbeatBeatOutcome.of(result) {"), "the beat classifies its result inline again")
        XCTAssertEqual(count("actOnHeartbeat(", in: beat), 1)
        XCTAssertTrue(try branch("case .judge(let reply):", in: beat).contains("actOnHeartbeat(reply, keyId: keyId)"))
        for ignored in ["case .skipped:", "case .transportFailed(let cause):", "case .ignoredStatus(let status):", "case .unreadable:"] {
            XCTAssertFalse(try branch(ignored, in: beat).contains("actOnHeartbeat("), "\(ignored) acts on a reply")
        }
        for inline in ["JSONDecoder()", "(200...299)", "as? HTTPURLResponse"] {
            XCTAssertFalse(beat.contains(inline), "the classification is inline in the provider again: \(inline)")
        }
    }
}
