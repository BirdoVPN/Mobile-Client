import XCTest

/// MR-1072: the app says under the Kill Switch what it does not do.
///
/// The text itself is compiled here. Where it is shown is read from the
/// source, because the two screens cannot be built into this bundle.
final class KillSwitchLimitsTests: XCTestCase {

    // MARK: - The text

    func testTheNoteSaysThatARestartLeavesAGap() {
        let note = KillSwitchLimits.note
        XCTAssertTrue(note.contains("has to restart the VPN"), note)
        XCTAssertTrue(note.contains("Traffic can then go outside the VPN for a moment, even with the kill switch on."), note)
    }

    func testTheNoteSaysThatTheBlockEndsWhenTheVpnCannotComeBack() {
        XCTAssertTrue(KillSwitchLimits.note.contains(
            "If the VPN cannot reconnect, the app stops blocking, and you are online without the VPN until you connect again."),
            KillSwitchLimits.note)
    }

    /// The app also restarts the VPN with no change by the user, so the named
    /// settings are examples: no "only", and no count of the cases.
    func testTheNamedSettingsAreExamplesAndNotTheWholeList() {
        let note = KillSwitchLimits.note
        XCTAssertTrue(note.contains("sometimes has to restart the VPN, for example when you change Local Network Sharing or Multi-Hop"), note)
        for word in ["only", "one", "two", "three", "never", "always", "all", "every"] {
            XCTAssertFalse(words(note).contains(word), "\"\(word)\" in: \(note)")
        }
        XCTAssertNil(note.rangeOfCharacter(from: .decimalDigits), note)
    }

    func testLocalNetworkSharingSaysWhatChangingItDoes() {
        let note = KillSwitchLimits.localNetworkSharingNote
        XCTAssertTrue(note.hasPrefix("While on, devices on your local network can reach this device."), note)
        XCTAssertTrue(note.contains(
            "Changing this while connected restarts the VPN, and traffic can go outside it for a moment, even with the kill switch on."), note)
    }

    // MARK: - Where it is shown

    /// Directly under the row, before the next one, whole and at any text size.
    func testSettingsShowsTheNoteUnderTheKillSwitch() throws {
        let settings = try code("iosApp/Views/SettingsView.swift")
        XCTAssertEqual(settings.components(separatedBy: "title: \"Kill Switch\"").count - 1, 1, "one Kill Switch row")
        XCTAssertTrue(settings.contains(
            "title: \"Kill Switch\", isOn: settingsVM.killSwitchToggleBinding) Text(KillSwitchLimits.note) "
                + ".font(BirdoTheme.Fonts.bodySmall) .foregroundStyle(BirdoTheme.onSurfaceMuted) "
                + ".fixedSize(horizontal: false, vertical: true) .padding(.horizontal, 4) SettingsToggleRow("),
            "the note is not directly under the Kill Switch row, or it is hidden or cut")
    }

    func testVpnSettingsSaysItAtLocalNetworkSharingAndPromisesNoProtectedRestart() throws {
        let vpn = try code("iosApp/Views/VpnSettingsView.swift")
        XCTAssertTrue(vpn.contains(
            "title: \"Local Network Sharing\", description: KillSwitchLimits.localNetworkSharingNote, isOn: $settingsVM.localNetworkSharing)"))
        XCTAssertTrue(vpn.contains("Text(\"If you're connected, the VPN reconnects for a moment to apply changes\")"), "the note about the restart is gone")
        XCTAssertFalse(vpn.lowercased().contains("protected"), "a restart that is said to be protected")
    }

    // MARK: - Helpers

    private func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
    }

    /// The file without its comments, every run of white space one space.
    private func code(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/KillSwitchLimitsTests.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
