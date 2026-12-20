import XCTest

/// MR-3155: a tap on another server while a Multi-Hop session is up is refused,
/// and the list the tap was made in says why. The sentence stood on Home alone,
/// so in the list the tap seemed to do nothing.
///
/// The rule is run here. ServerListView and VpnViewModel cannot be compiled
/// into this bundle, so how they use it is read from their source.
final class MultiHopSwitchRefusalTests: XCTestCase {

    func testTheSentenceSaysWhyAndWhatToDo() {
        XCTAssertEqual(MultiHopSwitchRefusal.message,
                       "Switching servers would replace your Multi-Hop route with a single hop. "
                           + "Disconnect first if you meant to switch.")
    }

    func testTheListShowsThisRefusalAndNoOtherError() {
        let refusal = MultiHopSwitchRefusal.message
        XCTAssertTrue(MultiHopSwitchRefusal.belongsInServerList(error: refusal, multiHopUp: true))
        XCTAssertFalse(MultiHopSwitchRefusal.belongsInServerList(error: nil, multiHopUp: true))
        XCTAssertFalse(MultiHopSwitchRefusal.belongsInServerList(error: "Tunnel failed: timed out", multiHopUp: true),
                       "every other error is Home's")
        XCTAssertFalse(MultiHopSwitchRefusal.belongsInServerList(error: refusal, multiHopUp: false),
                       "the pair is down: a tap switches again")
    }

    // MARK: - Where it is wired

    func testTheServerListSaysItAboveTheRows() throws {
        let list = try code("iosApp/Views/ServerListView.swift")
        XCTAssertTrue(squashed(list).contains("onSelect: { vpnVM.selectServerLive(server) }"),
                      "a row's tap no longer goes through the switch that refuses")
        let rule = squashed(try member("private var switchRefused: Bool {", in: list))
        XCTAssertTrue(rule.contains("MultiHopSwitchRefusal.belongsInServerList("
            + "error: vpnVM.error, multiHopUp: vpnVM.activeMultiHop != nil)"), rule)
        // The first `body` in the file is the list's own.
        let body = squashed(try member("var body: some View {", in: list))
        let banner = try XCTUnwrap(body.range(of: "if switchRefused { ErrorBanner(MultiHopSwitchRefusal.message,"),
                                   "the list does not show the refusal")
        let rows = try XCTUnwrap(body.range(of: "serverList(filtered)"))
        XCTAssertLessThan(banner.lowerBound, rows.lowerBound, "below the rows it can be off the screen")
    }

    func testTheRefusedTapSetsTheSentence() throws {
        let vm = try code("iosApp/ViewModels/VpnViewModel.swift")
        let tap = squashed(try member("func selectServerLive(_ server: ServerInfo) {", in: vm))
        XCTAssertTrue(tap.contains("if activeMultiHop != nil { error = MultiHopSwitchRefusal.message return }"), tap)
        XCTAssertFalse(vm.contains("Switching servers would"), "the words live in MultiHopSwitchRefusal alone")
    }

    // MARK: - Reading the sources

    /// The file's code, comments blanked (SwiftSourceScan).
    private func code(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    /// From `start` to the end of that member (`\n    }`), failing when absent.
    private func member(_ start: String, in text: String,
                        file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), "not found: \(start)", file: file, line: line)
        let to = try XCTUnwrap(text.range(of: "\n    }", range: from.upperBound..<text.endIndex),
                               "no end after: \(start)", file: file, line: line)
        return String(text[from.lowerBound..<to.upperBound])
    }

    /// Every run of white space as one space.
    private func squashed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
