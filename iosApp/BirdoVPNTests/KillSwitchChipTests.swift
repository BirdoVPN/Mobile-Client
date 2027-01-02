import XCTest

/// MR-975 (iOS half) — pins `KillSwitchChip.resolve`, the Home kill-switch
/// chip decided from the configuration the system holds, not the toggle.
///
/// Before: "blocked" was `armed && toggle && !connected`, so a block still in
/// force after the toggle went off was hidden, and nothing at all was said
/// while connected. The device check (does the chip match what the phone
/// actually does?) comes later; this pins the mapping.
final class KillSwitchChipTests: XCTestCase {

    private let armed = KillSwitchSystemState(configurationEnabled: true, onDemandEnabled: true,
                                              hasConnectRule: true, includeAllNetworks: true)
    /// The steady disconnected state: connect() saves with on-demand off and
    /// disconnect() disarms first; includeAllNetworks stays as last built.
    private let disarmed = KillSwitchSystemState(configurationEnabled: true, onDemandEnabled: false,
                                                 hasConnectRule: false, includeAllNetworks: true)

    private func chip(_ system: KillSwitchSystemState?, up: Bool, toggle: Bool) -> KillSwitchChip {
        KillSwitchChip.resolve(system: system, tunnelUp: up, preferenceOn: toggle)
    }

    func testArmedWithTheTunnelDownIsBlockingWhateverTheToggleSays() {
        XCTAssertEqual(chip(armed, up: false, toggle: true), .blocking)
        // The toggle was just switched off but the system still holds the
        // rule (the save has not landed, or failed): traffic IS blocked, so
        // the chip must say so. The old chip hid it.
        XCTAssertEqual(chip(armed, up: false, toggle: false), .blocking)
    }

    func testArmedWithTheTunnelUpSaysTheKillSwitchIsOn() {
        XCTAssertEqual(chip(armed, up: true, toggle: true), .active)
        XCTAssertEqual(chip(armed, up: true, toggle: false), .active)
    }

    func testConnectedButNotArmedClaimsNothing() {
        // Before the handshake arms it, or when the arm failed: the toggle
        // being on must not produce an "on" chip.
        XCTAssertEqual(chip(disarmed, up: true, toggle: true), .hidden)
        XCTAssertEqual(chip(nil, up: true, toggle: true), .hidden)
    }

    func testEveryPartOfTheArmIsRequired() {
        let parts: [KillSwitchSystemState] = [
            KillSwitchSystemState(configurationEnabled: false, onDemandEnabled: true,
                                  hasConnectRule: true, includeAllNetworks: true),
            KillSwitchSystemState(configurationEnabled: true, onDemandEnabled: false,
                                  hasConnectRule: true, includeAllNetworks: true),
            KillSwitchSystemState(configurationEnabled: true, onDemandEnabled: true,
                                  hasConnectRule: false, includeAllNetworks: true),
            KillSwitchSystemState(configurationEnabled: true, onDemandEnabled: true,
                                  hasConnectRule: true, includeAllNetworks: false),
        ]
        for state in parts {
            XCTAssertFalse(state.isArmed, "\(state)")
            XCTAssertNotEqual(chip(state, up: false, toggle: true), .blocking, "\(state)")
            XCTAssertNotEqual(chip(state, up: true, toggle: true), .active, "\(state)")
        }
        XCTAssertTrue(armed.isArmed)
    }

    /// From a review: the VPN switched off in iOS Settings, or another app's
    /// VPN chosen there, clears `isEnabled` while the rule and the flag stay
    /// in the profile. Nothing is blocked or held then, so neither chip may
    /// claim it.
    func testAConfigurationTheSystemIsNotUsingIsNeverArmed() {
        let switchedOff = KillSwitchSystemState(configurationEnabled: false, onDemandEnabled: true,
                                                hasConnectRule: true, includeAllNetworks: true)
        XCTAssertFalse(switchedOff.isArmed)
        XCTAssertNotEqual(chip(switchedOff, up: false, toggle: true), .blocking)
        XCTAssertNotEqual(chip(switchedOff, up: false, toggle: false), .blocking)
        XCTAssertEqual(chip(switchedOff, up: true, toggle: true), .hidden)
        // With the toggle on and the tunnel down it is only the next-session hint.
        XCTAssertEqual(chip(switchedOff, up: false, toggle: true), .armsOnConnect)
    }

    func testDisconnectedAndDisarmedIsOnlyAHintAboutTheNextSession() {
        XCTAssertEqual(chip(disarmed, up: false, toggle: true), .armsOnConnect)
        XCTAssertEqual(chip(disarmed, up: false, toggle: false), .hidden)
        // No VPN configuration yet (fresh install): nothing can be blocked.
        XCTAssertEqual(chip(nil, up: false, toggle: true), .armsOnConnect)
        XCTAssertEqual(chip(nil, up: false, toggle: false), .hidden)
    }

    // MARK: - A session that has lost its rule

    /// Said only while it is so: a session up, the toggle on, and no rule.
    func testALostRuleIsSaidWhileTheToggleIsOn() {
        func lost(_ system: KillSwitchSystemState?, up: Bool, toggle: Bool) -> KillSwitchChip {
            KillSwitchChip.resolve(system: system, tunnelUp: up, preferenceOn: toggle, isLost: true)
        }
        XCTAssertEqual(lost(disarmed, up: true, toggle: true), .lost)
        XCTAssertEqual(lost(disarmed, up: true, toggle: false), .hidden, "switched off in the app")
        XCTAssertEqual(lost(disarmed, up: false, toggle: true), .armsOnConnect)
        XCTAssertEqual(lost(armed, up: true, toggle: true), .active, "the system has the rule")
        XCTAssertEqual(lost(armed, up: false, toggle: true), .blocking)
    }

    /// `KillSwitchLoss` over one session, as (what was read, is a session up).
    private func isLost(after readings: [(KillSwitchSystemState?, Bool)]) -> Bool {
        var loss = KillSwitchLoss()
        for (system, up) in readings { loss.reads(system, sessionUp: up) }
        return loss.isLost
    }

    func testARuleThatIsGoneIsLost() {
        XCTAssertTrue(isLost(after: [(armed, true), (disarmed, true)]))
        // Only "Connect On Demand" switched off: the rule itself is still there.
        let switchedOff = KillSwitchSystemState(configurationEnabled: true, onDemandEnabled: false,
                                                hasConnectRule: true, includeAllNetworks: true)
        XCTAssertTrue(isLost(after: [(armed, true), (switchedOff, true)]))
        // It stays lost over readings that say nothing or the same again.
        XCTAssertTrue(isLost(after: [(armed, true), (disarmed, true), (nil, true)]))
        XCTAssertTrue(isLost(after: [(armed, true), (disarmed, true), (disarmed, true)]))
        XCTAssertFalse(isLost(after: [(armed, true), (nil, true)]), "nobody has seen that it is gone")
    }

    /// Each session begins without the rule: nothing is lost then.
    func testBeforeTheRuleWasOnNothingIsLost() {
        XCTAssertFalse(isLost(after: [(disarmed, true), (disarmed, true)]))
        XCTAssertFalse(isLost(after: [(disarmed, true), (armed, true)]))
        XCTAssertFalse(isLost(after: []))
    }

    func testARuleThatIsBackIsNotLost() {
        XCTAssertFalse(isLost(after: [(armed, true), (disarmed, true), (armed, true)]))
    }

    /// The end of a session, or the app's own stop, takes the rule off. That is
    /// no loss, and the next session starts anew.
    func testTheAppsOwnStopIsNoLoss() {
        XCTAssertFalse(isLost(after: [(armed, true), (disarmed, false)]))
        XCTAssertFalse(isLost(after: [(armed, true), (disarmed, true), (disarmed, false), (disarmed, true)]))
    }

    /// Every state that Home shows goes through the loss, and Home shows it.
    func testHomeShowsTheLoss() throws {
        let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func code(_ path: String) throws -> String {
            let text = try String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)
            return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
                .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        }
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        XCTAssertTrue(vm.contains("@Published private(set) var killSwitchSystem: KillSwitchSystemState? { didSet { "
            + "var loss = killSwitchLoss loss.reads(killSwitchSystem, sessionUp: isConnected && !isTearingDownForRedial) "
            + "if loss != killSwitchLoss { killSwitchLoss = loss } } }"))
        let home = try code("iosApp/Views/HomeView.swift")
        XCTAssertTrue(home.contains("isLost: vpnVM.killSwitchLoss.isLost)"))
        XCTAssertTrue(home.contains(
            "case .lost: StatusBadgePill(\"Kill switch off until you reconnect\", tone: .warning, icon: \"shield.slash\")"))
    }
}
