import XCTest

/// The VPN ended by itself and nothing dials it again: the user is told. What
/// is said and when, and that the extension has one exit that says it. The
/// posting itself (UserNotifications, in the extension) is not in this bundle.
final class TunnelEndNoticeTests: XCTestCase {

    func testOnlyAnEndIsTold() {
        XCTAssertTrue(TunnelEndNotice.isDue(onDemandArmed: false))
        XCTAssertFalse(TunnelEndNotice.isDue(onDemandArmed: true), "iOS dials again: that is a reconnect")
    }

    /// It can stand on a lock screen: no server, country, account or reason.
    func testTheTextIsFixed() {
        XCTAssertEqual(TunnelEndNotice.title, "BirdoVPN is off")
        XCTAssertEqual(TunnelEndNotice.body, "Your traffic is not protected. Open Birdo to connect again.")
    }

    /// iOS's answer and the timeout both end the tunnel; it must end once.
    func testTheTunnelEndsOnceWhoeverComesFirst() {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func add() { lock.lock(); count += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let ends = Counter()
        let once = RunOnce { ends.add() }
        XCTAssertEqual(ends.value, 0)
        DispatchQueue.concurrentPerform(iterations: 50) { _ in once.run() }
        once.run()
        XCTAssertEqual(ends.value, 1)
    }

    // MARK: - Where it is wired

    private let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func code(_ path: String) throws -> String {
        let text = try String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    private func slice(_ text: String, from start: String, to end: String,
                       file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let a = text.range(of: start), let b = text.range(of: end, range: a.upperBound..<text.endIndex) else {
            XCTFail("not found: \(start)", file: file, line: line)
            return ""
        }
        return String(text[a.lowerBound..<b.upperBound])
    }

    /// No way around the notice: whatever file of the extension it stands in,
    /// `cancelTunnelWithError` is called in `endTunnel` alone.
    func testTheExtensionHasOneExitAndItTellsTheUser() throws {
        var calls = 0
        for path in try SwiftSourceScan.packetTunnelSources(iosRoot: iosRoot) {
            calls += try code(path).components(separatedBy: "cancelTunnelWithError(").count - 1
        }
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        let end = slice(provider, from: "private func endTunnel(_ error: Error) {", to: "\n    }\n")
        XCTAssertEqual(end.components(separatedBy: "cancelTunnelWithError(").count - 1, 2)
        XCTAssertEqual(calls, 2, "the tunnel is cancelled somewhere without the user being told")
        XCTAssertTrue(end.contains("TunnelEndNotice.isDue(onDemandArmed: TunnelBreakerStore.shared.onDemandArmed)"))
        XCTAssertTrue(end.contains("TunnelEndNotifier.post { [weak self] in self?.cancelTunnelWithError(error) }"))
        // A tunnel that is up again takes the notification away.
        let start = slice(provider, from: "adapter.start(tunnelConfiguration:", to: "self.startPathMonitor()")
        XCTAssertTrue(start.contains("TunnelEndNotifier.clear()"))
    }

    /// The tunnel ends after the timeout too: iOS's answer may never come.
    func testTheEndDoesNotHangOnIOS() throws {
        let post = slice(try code("PacketTunnel/TunnelEndNotifier.swift"), from: "static func post(", to: "\n    }\n")
        XCTAssertTrue(post.contains("let once = RunOnce(done)"))
        XCTAssertTrue(post.contains(".add(request) { _ in once.run() }"))
        XCTAssertTrue(post.contains("deadline: .now() + TunnelEndNotice.postTimeout) { once.run() }"))
        XCTAssertLessThanOrEqual(TunnelEndNotice.postTimeout, 2)
    }

    /// Only a user without the kill switch is asked for the permission.
    func testThePermissionIsAskedWhereTheKillSwitchIsOff() throws {
        let settings = slice(try code("iosApp/ViewModels/SettingsViewModel.swift"),
                             from: "func confirmDisableKillSwitch() {", to: "\n    }\n")
        XCTAssertTrue(settings.contains("TunnelEndNoticePermission.ask()"))
        let proven = slice(try code("iosApp/ViewModels/VpnViewModel.swift"),
                           from: "private func noteHandshake(", to: "\n    }\n")
        XCTAssertTrue(proven.contains("""
            if UserDefaults.standard.object(forKey: "kill_switch") as? Bool == false { TunnelEndNoticePermission.ask() }
            """))
    }
}
