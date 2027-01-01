import NetworkExtension
import XCTest

/// The mark on which the tunnel extension holds a dead tunnel or ends the VPN
/// (`TunnelBreakerStore.onDemandMark`) follows the system's own copy of the
/// profile, not the app's edits, and says so where nobody has read it.
final class OnDemandMarkTests: XCTestCase {

    /// The profile as the system holds it. `rule`: "Connect On Demand" is on.
    private func system(rule: Bool, hasRule: Bool = true, chosen: Bool = true) -> KillSwitchSystemState {
        KillSwitchSystemState(configurationEnabled: chosen, onDemandEnabled: rule,
                              hasConnectRule: hasRule, includeAllNetworks: true)
    }

    /// The mark after one reading.
    private func mark(_ before: OnDemandMark, after reading: KillSwitchSystemState?) -> OnDemandMark {
        OnDemandMark.correction(of: before, by: reading) ?? before
    }

    func testARuleInTheSystemsCopySetsTheMark() {
        for before in OnDemandMark.allCases {
            XCTAssertEqual(mark(before, after: system(rule: true)), .armed, "\(before)")
        }
    }

    func testNoRuleInTheSystemsCopyClearsTheMark() {
        for before in OnDemandMark.allCases {
            // As this app saves it: On Demand off, and no rule.
            XCTAssertEqual(mark(before, after: system(rule: false, hasRule: false)), .disarmed, "\(before)")
            // On Demand without a Connect rule dials nothing.
            XCTAssertEqual(mark(before, after: system(rule: true, hasRule: false)), .disarmed, "\(before)")
        }
    }

    /// iOS Settings turns only the switch off. The rule stays in the profile.
    func testOnDemandSwitchedOffInSettingsClearsTheMark() {
        XCTAssertEqual(mark(.armed, after: system(rule: false, hasRule: true)), .disarmed)
        XCTAssertEqual(mark(.unsure, after: system(rule: false, hasRule: true)), .disarmed)
    }

    /// Another VPN is the chosen one: this profile keeps its rule.
    func testAProfileThatIsNotChosenKeepsTheMark() {
        XCTAssertEqual(mark(.armed, after: system(rule: true, chosen: false)), .armed)
    }

    /// The app writes the mark before it saves. When the save fails, the system
    /// still has the old rule, and the reading that follows says so.
    func testAFailedSaveIsCorrected() {
        let armed = system(rule: true), disarmed = system(rule: false, hasRule: false)
        XCTAssertEqual(mark(.unsure, after: disarmed), .disarmed, "the rule was not saved: iOS dials nothing")
        XCTAssertEqual(mark(.disarmed, after: armed), .armed, "disarmed, and the save failed: iOS still dials")
    }

    func testACopyThatCannotBeReadChangesNothing() {
        for before in OnDemandMark.allCases {
            XCTAssertNil(OnDemandMark.correction(of: before, by: nil), "\(before)")
        }
    }

    func testAMarkThatIsRightIsNotWrittenAgain() {
        XCTAssertNil(OnDemandMark.correction(of: .armed, by: system(rule: true)))
        XCTAssertNil(OnDemandMark.correction(of: .disarmed, by: system(rule: false, hasRule: false)))
    }

    /// Two builds can share the stored mark over an update.
    func testTheStoredValuesOfAnEarlierBuildAreUnderstood() {
        XCTAssertEqual(OnDemandMark(rawValue: "1"), .armed)
        XCTAssertEqual(OnDemandMark(rawValue: "0"), .disarmed)
        XCTAssertEqual(OnDemandMark.unsure.rawValue, "?", "an earlier build reads all but 1 as no rule")
    }

    // MARK: - A stop

    /// iOS's names for the numbers.
    private let apart: [NEProviderStopReason] = [
        .providerFailed, .noNetworkAvailable, .unrecoverableNetworkChange, .authenticationCanceled,
        .configurationFailed, .idleTimeout, .userLogout, .userSwitch, .connectionFailed, .sleep, .appUpdate,
    ]
    private let withTheRule: [NEProviderStopReason] = [
        .none, .userInitiated, .providerDisabled, .configurationDisabled, .configurationRemoved, .superceded,
    ]

    /// The VPN switched off outside the app: the rule may be gone with it.
    func testAStopFromOutsideMakesAnArmedMarkUnsure() {
        for reason in withTheRule {
            XCTAssertEqual(OnDemandMark.armed.afterStop(reason: reason.rawValue, endedItself: false), .unsure,
                           "reason \(reason.rawValue)")
        }
        for unknown in [18, 42, -1] {
            XCTAssertEqual(OnDemandMark.armed.afterStop(reason: unknown, endedItself: false), .unsure,
                           "a reason iOS adds later: \(unknown)")
        }
    }

    /// The network, a crash, the update of the app: the rule stays, and with it
    /// the fresh dial that it brings.
    func testAStopThatHasNothingToDoWithTheRuleLeavesTheMark() {
        for reason in apart.map(\.rawValue) + [17] { // 17: internalError
            XCTAssertNil(OnDemandMark.armed.afterStop(reason: reason, endedItself: false), "reason \(reason)")
        }
    }

    /// The extension cancels its tunnel so that the rule dials it again.
    func testTheExtensionsOwnEndLeavesTheMark() {
        for reason in 0...20 {
            XCTAssertNil(OnDemandMark.armed.afterStop(reason: reason, endedItself: true), "reason \(reason)")
        }
    }

    /// Without the kill switch the mark says so, and stays so whatever stops
    /// the tunnel and whatever is read: nobody is held who did not ask for it.
    func testWithoutTheKillSwitchTheMarkIsNeverUnsure() {
        var now = OnDemandMark.disarmed
        for reason in -1...20 {
            for endedItself in [false, true] {
                now = now.afterStop(reason: reason, endedItself: endedItself) ?? now
                XCTAssertEqual(now, .disarmed, "reason \(reason), ended itself: \(endedItself)")
                now = mark(now, after: system(rule: false, hasRule: false))
                now = mark(now, after: nil)
                XCTAssertEqual(now, .disarmed, "a reading after reason \(reason)")
            }
        }
        XCTAssertFalse(now.holdsTheTunnel)
    }

    /// Whatever stops the tunnel, a stop never says that the rule is there.
    func testAStopNeverSaysArmed() {
        for before in OnDemandMark.allCases {
            for reason in -1...20 {
                for endedItself in [false, true] {
                    XCTAssertNotEqual(before.afterStop(reason: reason, endedItself: endedItself), .armed)
                }
            }
        }
    }

    /// A tripped tunnel is held, unless a cancel is surely no re-dial.
    func testOnlyWithoutARuleIsATrippedTunnelCancelled() {
        XCTAssertTrue(OnDemandMark.armed.holdsTheTunnel)
        XCTAssertTrue(OnDemandMark.unsure.holdsTheTunnel)
        XCTAssertFalse(OnDemandMark.disarmed.holdsTheTunnel)
    }

    // MARK: - A save that takes the rule along

    /// A new server for the session: the app's copy goes to iOS with the rule
    /// in it, also when somebody has switched the rule off there.
    func testASaveWithTheRuleEndsTheWordThatThereIsNone() {
        XCTAssertEqual(OnDemandMark.disarmed.beforeSave(withRule: true), .unsure)
        XCTAssertNil(OnDemandMark.unsure.beforeSave(withRule: true))
        XCTAssertNil(OnDemandMark.armed.beforeSave(withRule: true), "the save changes nothing about the rule")
        for before in OnDemandMark.allCases {
            XCTAssertNil(before.beforeSave(withRule: false), "\(before), without the kill switch")
        }
    }

    // MARK: - Where it is wired

    private func slice(_ text: String, from start: String, to end: String,
                       file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let a = text.range(of: start), let b = text.range(of: end, range: a.upperBound..<text.endIndex) else {
            XCTFail("not found: \(start)", file: file, line: line)
            return ""
        }
        return String(text[a.lowerBound..<b.upperBound])
    }

    private func assertInOrder(_ parts: [String], in text: String, file: StaticString = #filePath, line: UInt = #line) {
        var from = text.startIndex
        for part in parts {
            guard let found = text.range(of: part, range: from..<text.endIndex) else {
                return XCTFail("missing, or out of order: \(part)", file: file, line: line)
            }
            from = found.upperBound
        }
    }

    private let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// The file without its comments (SwiftSourceScan), LF only.
    private func code(_ path: String) throws -> String {
        let text = try String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    /// A reading can fail, or its notice can be lost while the app sleeps. So the
    /// app reads again as long as the mark is unsure, wherever it checks on the
    /// tunnel: every 30 seconds, at the front, at each change of its status.
    func testTheAppReadsAgainWhileTheMarkIsUnsure() throws {
        let check = slice(try code("iosApp/ViewModels/VpnViewModel.swift"),
                          from: "func checkCircuitBreaker() {", to: "\n    }\n")
        let line = "        if TunnelBreakerStore.shared.onDemandMark == .unsure { vpnManager.refreshKillSwitchState() }\n"
        let parts = check.components(separatedBy: line)
        XCTAssertEqual(parts.count, 2)
        XCTAssertFalse(parts[0].contains("return"), "a check that ends before it asks")
    }

    /// Every fresh reading corrects the mark, and one follows each of the
    /// moments that can change the rule: a change of the profile, a change of
    /// the tunnel's status, the start of the app, and this app's own save, also
    /// a failed one.
    func testEveryFreshReadingCorrectsTheMark() throws {
        let manager = try code("iosApp/Services/VPNManager.swift")
        assertInOrder(["NETunnelProviderManager.loadAllFromPreferences {",
                       "let state = error == nil ? managers?.first.map(Self.killSwitchState(of:)) : nil",
                       "if let mark = OnDemandMark.correction(of: store.onDemandMark, by: state) {",
                       "store.setOnDemandMark(mark)", "onKillSwitchStateChange?(state)"],
                      in: slice(manager, from: "func refreshKillSwitchState() {", to: "\n    }\n"))
        assertInOrder(["guard !self.takeWaitingStop() else { return self.disconnect() }", "self.refreshKillSwitchState()"],
                      in: slice(manager, from: "private func loadManager() {", to: "\n    }\n"))
        assertInOrder(["forName: .NEVPNConfigurationChange,", "self?.refreshKillSwitchState()"],
                      in: slice(manager, from: "    init() {", to: "\n    }\n"))
        assertInOrder(["self?.onStatusChange?(connection.status)", "self?.refreshKillSwitchState()"],
                      in: slice(manager, from: "guard let connection = note.object as? NEVPNConnection", to: "\n    }\n"))
        // The save's own reading comes at its end, whatever the end is
        // (ProfileSaveTests): a failed save is read as well.
        XCTAssertTrue(slice(manager, from: "func applyKillSwitchFlag(", to: "\n    }\n")
            .contains("done: { [weak self] _ in self?.refreshKillSwitchState() })"), "a save is not read")
    }

    /// Each place in the app and the extension that writes the mark, with what
    /// it writes. "Armed" can come from the reading alone (`correction`), and
    /// "unsure" from the app's own arming, from a save that takes the rule along
    /// (`beforeSave`) or from a stop (`afterStop`).
    func testNothingButTheReadingSaysArmed() throws {
        var writes: [String: [String]] = [:]
        for folder in ["iosApp", "PacketTunnel"] {
            let root = iosRoot.appendingPathComponent(folder)
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let raw = try String(contentsOf: file, encoding: .utf8)
                guard raw.contains("setOnDemand") else { continue }
                let text = SwiftSourceScan.code(raw)
                for name in ["setOnDemandMark(", "setOnDemandArmed("] {
                    for rest in text.components(separatedBy: name).dropFirst() {
                        let argument = rest.prefix(while: { $0 != ")" })
                        writes[file.lastPathComponent, default: []].append("\(name)\(argument))")
                    }
                }
            }
        }
        XCTAssertEqual(writes.keys.sorted(), ["PacketTunnelProvider.swift", "TunnelBreakerStore.swift", "VPNManager.swift"])
        XCTAssertEqual(writes["PacketTunnelProvider.swift"], ["setOnDemandMark(after)"])
        XCTAssertEqual(writes["TunnelBreakerStore.swift"]?.sorted(),
                       ["setOnDemandArmed(_ armed: Bool)", "setOnDemandMark(_ mark: OnDemandMark)",
                        "setOnDemandMark(armed ? .unsure : .disarmed)"])
        let manager = writes["VPNManager.swift"] ?? []
        XCTAssertEqual(manager.filter { $0 != "setOnDemandArmed(false)" },
                       ["setOnDemandMark(mark)", "setOnDemandMark(before)", "setOnDemandMark(.unsure)"])
        XCTAssertGreaterThan(manager.count, 2)

        // `mark` is the reading's, `before` the save's, and `after` the stop's.
        let vpn = try code("iosApp/Services/VPNManager.swift")
        XCTAssertEqual(vpn.components(separatedBy: "if let mark = ").count - 1, 1)
        XCTAssertTrue(vpn.contains("if let mark = OnDemandMark.correction(of: store.onDemandMark, by: state) {"))
        XCTAssertEqual(vpn.components(separatedBy: "if let before = ").count - 1, 1)
        XCTAssertTrue(vpn.contains("if let before = store.onDemandMark.beforeSave(withRule: mgr.isOnDemandEnabled) {"))
        let stop = slice(try code("PacketTunnel/PacketTunnelProvider.swift"), from: "override func stopTunnel(", to: "\n    }\n")
        assertInOrder(["let mark = TunnelBreakerStore.shared.onDemandMark",
                       "if let after = mark.afterStop(reason: reason.rawValue, endedItself: endedItself) {",
                       "TunnelBreakerStore.shared.setOnDemandMark(after)", "stopHeartbeat()"], in: stop)
    }

    /// The app arms with the kill switch on and a session up, and says so before
    /// it saves. With the kill switch off it never comes there.
    func testOnlyTheArmingMakesTheMarkUnsureInTheApp() throws {
        let flag = slice(try code("iosApp/Services/VPNManager.swift"), from: "func saveKillSwitchFlag(", to: "\n    }\n")
        let arming = slice(flag, from: "if enabled && sessionActive {", to: "} else if !enabled {")
        assertInOrder(["mgr.isOnDemandEnabled = true", "TunnelBreakerStore.shared.setOnDemandMark(.unsure)"], in: arming)
        assertInOrder(["} else if !enabled {", "mgr.isOnDemandEnabled = false",
                       "TunnelBreakerStore.shared.setOnDemandArmed(false)", "mgr.saveToPreferences {"], in: flag)
    }

    /// The extension's own cancel is known as such by the stop that follows.
    func testTheExtensionRemembersItsOwnEnd() throws {
        let provider = try code("PacketTunnel/PacketTunnelProvider.swift")
        assertInOrder(["endedItself = true", "cancelTunnelWithError("],
                      in: slice(provider, from: "private func endTunnel(_ error: Error) {", to: "\n    }\n"))
        assertInOrder(["endedItself = false", "adapter.start(tunnelConfiguration:"],
                      in: slice(provider, from: "override func startTunnel(", to: "\n    }\n"))
    }

    /// Both processes write the mark: in one step, and an unreadable one is none.
    func testTheStoreWritesInOneStep() throws {
        let store = try code("iosApp/Services/TunnelBreakerStore.swift")
        XCTAssertTrue(slice(store, from: "func setOnDemandMark(", to: "\n    }\n")
            .contains("replace(account: Self.onDemandAccount, data: Data(mark.rawValue.utf8), label: mark.rawValue)"))
        XCTAssertEqual(store.components(separatedBy: "Self.onDemandAccount").count - 1, 2, "one reader, one writer")
        assertInOrder(["else { return .disarmed }", "return OnDemandMark(rawValue: value) ?? .disarmed"],
                      in: slice(store, from: "var onDemandMark: OnDemandMark {", to: "\n    }\n"))
    }
}
