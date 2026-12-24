import XCTest

/// The mark on which the tunnel extension holds a dead tunnel or ends the VPN
/// (`TunnelBreakerStore.onDemandArmed`) follows the system's own copy of the
/// profile, not only the app's edits.
final class OnDemandMarkTests: XCTestCase {

    /// The profile as the system holds it. `rule`: "Connect On Demand" is on.
    private func system(rule: Bool, hasRule: Bool = true, chosen: Bool = true) -> KillSwitchSystemState {
        KillSwitchSystemState(configurationEnabled: chosen, onDemandEnabled: rule,
                              hasConnectRule: hasRule, includeAllNetworks: true)
    }

    /// The mark after one reading.
    private func mark(_ before: Bool, after reading: KillSwitchSystemState?) -> Bool {
        OnDemandMark.correction(of: before, by: reading) ?? before
    }

    func testARuleInTheSystemsCopySetsTheMark() {
        XCTAssertTrue(mark(false, after: system(rule: true)))
        XCTAssertTrue(mark(true, after: system(rule: true)))
    }

    func testNoRuleInTheSystemsCopyClearsTheMark() {
        // As this app saves it: On Demand off, and no rule.
        XCTAssertFalse(mark(true, after: system(rule: false, hasRule: false)))
        XCTAssertFalse(mark(false, after: system(rule: false, hasRule: false)))
        // On Demand without a Connect rule dials nothing.
        XCTAssertFalse(mark(true, after: system(rule: true, hasRule: false)))
    }

    /// iOS Settings turns only the switch off. The rule stays in the profile.
    func testOnDemandSwitchedOffInSettingsClearsTheMark() {
        XCTAssertFalse(mark(true, after: system(rule: false, hasRule: true)))
    }

    /// Another VPN is the chosen one: this profile keeps its rule.
    func testAProfileThatIsNotChosenKeepsTheMark() {
        XCTAssertTrue(mark(true, after: system(rule: true, chosen: false)))
    }

    /// The app sets the mark before it saves. When the save fails, the system
    /// still has the old rule, and the reading that follows says so.
    func testAFailedSaveIsCorrected() {
        let armed = system(rule: true), disarmed = system(rule: false, hasRule: false)
        XCTAssertFalse(mark(true, after: disarmed), "armed, and the save failed: iOS dials nothing")
        XCTAssertTrue(mark(false, after: armed), "disarmed, and the save failed: iOS still dials")
    }

    func testACopyThatCannotBeReadChangesNothing() {
        XCTAssertNil(OnDemandMark.correction(of: true, by: nil))
        XCTAssertNil(OnDemandMark.correction(of: false, by: nil))
    }

    /// The store writes in two steps (delete, then add), so the extension could
    /// find nothing in between: a mark that is right already is left alone.
    func testAMarkThatIsRightIsNotWrittenAgain() {
        XCTAssertNil(OnDemandMark.correction(of: true, by: system(rule: true)))
        XCTAssertNil(OnDemandMark.correction(of: false, by: system(rule: false, hasRule: false)))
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

    /// Every fresh reading corrects the mark, and one follows each of the
    /// moments that can change the rule: a change of the profile, a change of
    /// the tunnel's status, and this app's own save, also a failed one.
    func testEveryFreshReadingCorrectsTheMark() throws {
        let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: iosRoot.appendingPathComponent("iosApp/Services/VPNManager.swift"), encoding: .utf8)
        let manager = SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
        assertInOrder(["NETunnelProviderManager.loadAllFromPreferences {",
                       "let state = error == nil ? managers?.first.map(Self.killSwitchState(of:)) : nil",
                       "if let mark = OnDemandMark.correction(of: store.onDemandArmed, by: state) {",
                       "store.setOnDemandArmed(mark)", "onKillSwitchStateChange?(state)"],
                      in: slice(manager, from: "func refreshKillSwitchState() {", to: "\n    }\n"))
        assertInOrder(["forName: .NEVPNConfigurationChange,", "self?.refreshKillSwitchState()"],
                      in: slice(manager, from: "    init() {", to: "\n    }\n"))
        assertInOrder(["self?.onStatusChange?(connection.status)", "self?.refreshKillSwitchState()"],
                      in: slice(manager, from: "guard let connection = note.object as? NEVPNConnection", to: "\n    }\n"))
        // The save's own reading comes after `if let error`, which does not
        // leave: a failed save is read as well.
        let save = slice(slice(manager, from: "func applyKillSwitchFlag(", to: "\n    }\n"),
                         from: "mgr.saveToPreferences { [weak self] error in", to: "self?.refreshKillSwitchState()")
        assertInOrder(["if let error {", "\n            }\n", "self?.refreshKillSwitchState()"], in: save)
        XCTAssertFalse(save.contains("return"), "a failed save is not read")
    }
}
