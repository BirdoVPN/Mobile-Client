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
}
