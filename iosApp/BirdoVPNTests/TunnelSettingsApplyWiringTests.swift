import XCTest

/// MR-953 F4 (MR-2342): the settings-apply timeout, at the call sites this
/// bundle cannot compile.
///
/// Upstream WireGuardKit waited 5 s for `setTunnelNetworkSettings`' answer and,
/// when none came, logged "proceeding anyway" and brought WireGuard up on
/// settings the system may never have applied. The vendored WireGuardKit
/// (local patch 5) now asks once more and then FAILS, and a resume after a path
/// change that cannot apply them is retried on a timer and then handed to the
/// provider, which treats it as a dead tunnel (the circuit breaker).
///
/// The PacketTunnel extension and the vendored WireGuardKit (NetworkExtension,
/// libwg-go) are not linked into this un-hosted bundle, so their helpers are
/// tested directly (TunnelSettingsApplyTests, TunnelResumeWatchdogTests) and
/// this file reads the sources to check the helpers are actually WIRED: a
/// re-vendor of WireGuardKit or a refactor of the provider that drops a call
/// site fails here instead of shipping quietly.
final class TunnelSettingsApplyWiringTests: XCTestCase {

    /// iosApp/, from this file's own path (iosApp/BirdoVPNTests/...).
    private let iosRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private func source(_ relative: String) throws -> String {
        let url = iosRoot.appendingPathComponent(relative)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Code only: line comments dropped, so prose about the old behaviour
    /// cannot satisfy or trip a check.
    private func code(_ relative: String) throws -> String {
        try source(relative)
            .components(separatedBy: .newlines)
            .map { line -> String in
                guard let range = line.range(of: "//") else { return line }
                return String(line[..<range.lowerBound])
            }
            .joined(separator: "\n")
    }

    func testTheAdapterNoLongerProceedsAfterASettingsTimeout() throws {
        let adapter = try code("Vendor/wireguard-apple/Sources/WireGuardKit/WireGuardAdapter.swift")
        XCTAssertFalse(adapter.contains("proceeding anyway"))
        XCTAssertTrue(adapter.contains("TunnelSettingsApply.run("),
                      "setNetworkSettings must wait through TunnelSettingsApply")
        XCTAssertTrue(adapter.contains("throw WireGuardAdapterError.setNetworkSettings(failure)"),
                      "an unanswered or refused apply must throw")
        XCTAssertFalse(adapter.contains("condition.wait(until:"),
                       "the upstream wait (lost-wakeup prone, proceeds on timeout) is back")
    }

    /// A resume that fails is retried on a timer and then REPORTED, instead of
    /// waiting for a path event that may never come while the system says
    /// connected (TunnelResumeWatchdogTests runs the timer itself).
    func testAFailedResumeIsRetriedAndThenRoutedIntoTheBreaker() throws {
        let adapter = try code("Vendor/wireguard-apple/Sources/WireGuardKit/WireGuardAdapter.swift")
        XCTAssertTrue(adapter.contains("self.resumeWatchdog.pathResumeFailed()"),
                      "a failed resume must start the retry timer")
        XCTAssertTrue(adapter.contains("if self.resumeBackend(with: settingsGenerator) {"))
        // The timer retries the same resume, under TunnelResumeWatchdog.retry's guard
        // (paused AND a satisfied path), which TunnelResumeWatchdogTests runs.
        let retry = try XCTUnwrap(adapter.components(separatedBy: "private func retryResume()").last)
        XCTAssertTrue(retry.contains("return TunnelResumeWatchdog.retry(paused: paused, pathSatisfied: satisfied) {"))
        XCTAssertTrue(retry.contains("if case .temporaryShutdown(let settingsGenerator) = self.state {"))
        XCTAssertTrue(retry.contains("let satisfied = self.networkMonitor?.currentPath.status.isSatisfiable == true"))
        XCTAssertTrue(retry.contains("return self.resumeBackend(with: settingsGenerator)"),
                      "the timer must retry the same resume")
        // stop() resets the watchdog: no retry may outlive the tunnel.
        let stop = try XCTUnwrap(adapter.components(separatedBy: "public func stop(completionHandler:").last)
        let stopBody = try XCTUnwrap(stop.components(separatedBy: "public func update(").first)
        XCTAssertTrue(stopBody.contains("self.resumeWatchdog.reset()"))
        XCTAssertTrue(adapter.contains("self?.onResumeExhausted?()"), "exhaustion must reach the provider")
        XCTAssertEqual(adapter.components(separatedBy: "self.resumeWatchdog.reset()").count - 1, 3,
                       "reset on stop, on going offline, and on a resume that worked")
        // Fail closed: the backend is only ever started after the settings applied.
        let resume = try XCTUnwrap(adapter.components(separatedBy: "private func resumeBackend(").last)
        let apply = try XCTUnwrap(resume.range(of: "try self.setNetworkSettings("))
        let start = try XCTUnwrap(resume.range(of: "try self.startWireGuardBackend("))
        XCTAssertLessThan(apply.lowerBound, start.lowerBound)

        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        XCTAssertTrue(provider.contains("adapter.onResumeExhausted = { [weak self] in self?.handleResumeExhausted() }"))
        let handler = try XCTUnwrap(provider.components(separatedBy: "private func handleResumeExhausted() {").last)
        XCTAssertTrue(handler.contains("self?.handleDataPlaneFailure(.diedAfterHandshake"),
                      "a tunnel that cannot resume must go through the circuit breaker")
    }

    /// The body of the provider method declared by `declaration`, up to its
    /// closing brace (a line holding only `}` at the method's indent).
    private func method(_ declaration: String, in provider: String) throws -> String {
        try XCTUnwrap(
            provider.components(separatedBy: declaration).dropFirst().first?
                .components(separatedBy: "\n    }\n").first,
            "\(declaration) is gone")
    }

    /// One dead tunnel is charged to the breaker ONCE. A resume that ran out of
    /// retries now reaches the same entry as the liveness check (Mobile #605's
    /// stalled tunnel too), and the breaker HOLDS a tunnel it charged when
    /// on-demand is armed: a later network change whose resume then fails would
    /// charge that held tunnel a second time. The first charge of a session
    /// decides; a later one is dropped. TunnelChargeLatchTests runs the latch.
    ///
    /// MR-2829: a start the system never applied is charged too, so the charge
    /// is one helper, `chargeBreaker`, with two callers.
    func testOneDeadTunnelIsChargedOnce() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        // The breaker is charged in exactly one place...
        XCTAssertEqual(provider.components(separatedBy: ".recordFailure(kind").count - 1, 1,
                       "the breaker is charged outside chargeBreaker")
        // ...and that place claims the session's one charge before anything else.
        let helper = try method("private func chargeBreaker(", in: provider)
        let claim = try XCTUnwrap(helper.range(of: "guard chargeLatch.claim() else {"),
                                  "a second charge of one dead tunnel is not dropped")
        let charge = try XCTUnwrap(helper.range(of: "TunnelBreakerStore.shared.recordFailure(kind, nodeId: nodeId)"),
                                   "chargeBreaker no longer charges the breaker")
        XCTAssertLessThan(claim.lowerBound, charge.lowerBound, "the claim must come before the charge")
        // Its callers, and no others: a dead tunnel, whichever detector saw it,
        // and a start whose settings the system never applied (MR-2829).
        XCTAssertEqual(provider.components(separatedBy: "chargeBreaker(").count - 1, 3,
                       "chargeBreaker has a caller other than a dead tunnel and a failed start")
        let entry = try method("private func handleDataPlaneFailure(", in: provider)
        XCTAssertTrue(entry.contains("guard let record = chargeBreaker(kind, nodeId: breakerNodeId) else { return }"),
                      "a dead tunnel is no longer charged through chargeBreaker")
        // Every session opens a new one: the start, before the adapter starts
        // (no detector runs before that), and a reconfigure to a new peer, as
        // it stamps the new peer's tunnelStartedAt. So does a held tunnel that
        // carries traffic again (HeldTunnelTests). Nothing else does.
        XCTAssertEqual(provider.components(separatedBy: "chargeLatch.reset()").count - 1, 3,
                       "the latch is reset outside a session start and a held tunnel's return")
        XCTAssertTrue(try method("private func takeBackHeldTunnel(", in: provider).contains("chargeLatch.reset()"))
        let start = try XCTUnwrap(
            provider.components(separatedBy: "override func startTunnel(").dropFirst().first?
                .components(separatedBy: "override func stopTunnel(").first,
            "startTunnel is gone")
        let reset = try XCTUnwrap(start.range(of: "chargeLatch.reset()"),
                                  "a new tunnel keeps the last session's charge")
        let adapterStart = try XCTUnwrap(start.range(of: "adapter.start(tunnelConfiguration:"))
        XCTAssertLessThan(reset.lowerBound, adapterStart.lowerBound,
                          "the reset must come before anything can charge the new session")
        let update = try XCTUnwrap(
            provider.components(separatedBy: "adapter.update(tunnelConfiguration:").dropFirst().first,
            "the reconfigure is gone")
        let stamped = try XCTUnwrap(update.components(separatedBy: "self.tunnelStartedAt = Date()").dropFirst().first,
                                    "the reconfigure no longer starts a new liveness clock")
        let next = stamped.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        XCTAssertEqual(next, "self.chargeLatch.reset()", "a new peer keeps the last peer's charge")
    }

    /// MR-2829: a START whose network settings the system never applied (two
    /// unanswered requests of 5 s, then `.setNetworkSettings(
    /// TunnelSettingsApplyTimedOut)`) is a dead tunnel too. It was not charged,
    /// so under on-demand iOS re-dialled it at its own cadence, one attempt per
    /// 10 s or more, and the breaker never tripped. Now it is charged through
    /// the one charge site, as `TunnelStartCharge.settingsTimedOut`, to the
    /// node the start dialled, and a start that trips the breaker says so.
    /// TunnelStartChargeTests runs the count.
    func testAStartWhoseSettingsWereNeverAppliedIsChargedToTheBreaker() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let start = try XCTUnwrap(
            provider.components(separatedBy: "override func startTunnel(").dropFirst().first?
                .components(separatedBy: "override func stopTunnel(").first,
            "startTunnel is gone")
        let onError = try XCTUnwrap(
            start.components(separatedBy: "if let adapterError {").dropFirst().first?
                .components(separatedBy: "guard let self else {").first,
            "the start's error path is gone")
        // breakerNodeId is only set once the tunnel is up: the start's own node.
        let charged = try XCTUnwrap(
            onError.range(of: "if self?.chargeStartFailure(adapterError, nodeId: breakerNode) == true {"),
            "a start that failed is not offered to the breaker")
        let tripped = try XCTUnwrap(onError.range(of: "completionHandler(TunnelError.circuitBreakerTripped)"),
                                    "a start that tripped the breaker does not end with the breaker's error")
        let failed = try XCTUnwrap(onError.range(of: "completionHandler(TunnelError.adapterFailed("),
                                   "a start that did not trip the breaker no longer fails as before")
        XCTAssertLessThan(charged.lowerBound, tripped.lowerBound)
        XCTAssertLessThan(tripped.lowerBound, failed.lowerBound)

        // Only the timeout: the system's refusal, an endpoint that does not
        // resolve or a backend that does not start is not charged here.
        let helper = try method("private func chargeStartFailure(", in: provider)
        let timedOut = try XCTUnwrap(
            helper.range(of: "guard case .setNetworkSettings(let failure) = error, failure is TunnelSettingsApplyTimedOut,"),
            "a start failure other than the settings timeout is charged, or the timeout is not")
        let charge = try XCTUnwrap(
            helper.range(of: "let record = chargeBreaker(TunnelStartCharge.settingsTimedOut, nodeId: nodeId) else {"),
            "the settings timeout at start is not charged through the one charge site")
        XCTAssertLessThan(timedOut.lowerBound, charge.lowerBound, "anything but the timeout is charged")
        XCTAssertTrue(helper.contains("return TunnelCircuitBreaker.isTripped(record, now: Date())"))

        // WireGuardKit exports the timeout, or the provider cannot tell it from a refusal.
        let apply = try code("Vendor/wireguard-apple/Sources/WireGuardKit/TunnelSettingsApply.swift")
        XCTAssertTrue(apply.contains("public struct TunnelSettingsApplyTimedOut: Error"))
        // ...and the vendoring record says so (review NIT).
        let patches = try source("project.yml")
        XCTAssertTrue(patches.contains("TunnelSettingsApplyTimedOut is public"),
                      "project.yml's record of local patch 5 does not mention the public export")
    }

    /// MR-2829 review BLOCKER: a start that trips the breaker is not held, so
    /// on-demand keeps re-dialling, and a later re-dial can come up and work.
    /// The host fails open on ANY record that carries a trip, current or
    /// lapsed, whatever the session is doing: it would stop that working tunnel
    /// and turn the kill switch off the next time the app runs. So a session
    /// that proves a handshake spends a trip recorded before it started: the
    /// extension clears the record, and the host, finding none, does nothing.
    /// TunnelStartChargeTests runs the decision.
    func testAStartTripIsSpentByALaterSessionsHandshake() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        // Every session that starts watches for its handshake...
        let start = try XCTUnwrap(
            provider.components(separatedBy: "override func startTunnel(").dropFirst().first?
                .components(separatedBy: "override func stopTunnel(").first,
            "startTunnel is gone")
        let up = try XCTUnwrap(start.range(of: "self.breakerNodeId = breakerNode"))
        let watch = try XCTUnwrap(
            start.range(of: "self.spendAnEarlierTripOnHandshake(sessionStartedAt: startedAt)"),
            "a session that comes up does not look for the handshake that spends an earlier trip")
        XCTAssertLessThan(up.lowerBound, watch.lowerBound)
        XCTAssertTrue(start.contains("let startedAt = Date()") && start.contains("self.tunnelStartedAt = startedAt"),
                      "the watch must key on the session's own start time")
        // ...only while the stored record carries a trip, on this session's own
        // runtime, and it stops when the session does.
        let watcher = try method("private func spendAnEarlierTripOnHandshake(", in: provider)
        let gate = try XCTUnwrap(watcher.range(of: "guard TunnelBreakerStore.shared.record?.trippedAt != nil else { return }"))
        let read = try XCTUnwrap(watcher.range(of: "self.adapter.getRuntimeConfiguration"))
        let proof = try XCTUnwrap(
            watcher.range(of: "DeadTunnelDetector.parseSample(uapi: uapi, nowEpoch: Date().timeIntervalSince1970).handshakeAge != nil"),
            "the trip is spent without a handshake on this session")
        let clear = try XCTUnwrap(
            watcher.range(of: "TunnelBreakerStore.shared.clearTripSpent(sessionStartedAt: sessionStartedAt)"),
            "a proven handshake does not clear the earlier trip")
        XCTAssertLessThan(gate.lowerBound, read.lowerBound)
        XCTAssertLessThan(read.lowerBound, proof.lowerBound)
        XCTAssertLessThan(proof.lowerBound, clear.lowerBound)
        XCTAssertTrue(watcher.contains("guard let self, !Task.isCancelled, self.tunnelStartedAt == sessionStartedAt else { return }"),
                      "the watch outlives its session")
        // The store clears only what the decision says, under its lock.
        let store = try code("iosApp/Services/TunnelBreakerStore.swift")
        let clearing = try method("func clearTripSpent(", in: store)
        let decide = try XCTUnwrap(
            clearing.range(of: "TunnelCircuitBreaker.handshakeSpendsTrip(record, sessionStartedAt: sessionStartedAt)"))
        let delete = try XCTUnwrap(clearing.range(of: "delete(account: Self.recordAccount)"))
        XCTAssertTrue(clearing.contains("lock.lock()"))
        XCTAssertLessThan(decide.lowerBound, delete.lowerBound)

        // The host: a missing record returns before any fail-open, so a spent
        // trip stops nothing. A record still tripped (no later session proved a
        // handshake) still reaches the fail-open.
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let check = try method("func checkCircuitBreaker() {", in: vm)
        let none = try XCTUnwrap(check.range(of: "guard let record = store.record else {"))
        let noneBody = try XCTUnwrap(check[none.upperBound...].components(separatedBy: "\n        }").first)
        XCTAssertTrue(noneBody.contains("return"))
        XCTAssertFalse(noneBody.contains("failOpenAndStop"))
        let firstFailOpen = try XCTUnwrap(check.range(of: "failOpenAndStop()"))
        XCTAssertLessThan(none.lowerBound, firstFailOpen.lowerBound)
        XCTAssertTrue(check.contains("guard vpnManager.failOpenAndStop() else { return }   "),
                      "a trip no session spent no longer fails open")
    }
}
