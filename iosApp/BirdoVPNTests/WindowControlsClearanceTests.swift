import XCTest

/// MR-3213: in a free window of iPadOS 26 the system's three window buttons
/// float over the window's upper leading corner. A system navigation bar moves
/// out of their way by itself; our top bars are our own rows, so nothing moved
/// them, and the buttons lay over Back, the Multi-Hop chip and the titles.
/// Each row of each top bar now carries `.windowControlsClearance()`, or,
/// where the row stands in a ScrollView, the same clearance by a corner read
/// outside it (Home's name row at the accessibility sizes).
///
/// The screens cannot be compiled into this bundle, so their code is read,
/// with its comments blanked (SwiftSourceScan). The modifier itself is laid
/// out by WindowControlsClearanceLayoutTests.
final class WindowControlsClearanceTests: XCTestCase {

    /// The top bars of today and the rows each has. A top bar that the code
    /// has and this list lacks is checked all the same.
    private let knownBars = [
        "iosApp/Views/HomeView.swift": 2, // the name's own line at the large sizes, and the main row
        "iosApp/Views/ServerListView.swift": 1,
        "iosApp/Views/SettingsView.swift": 1,
        "iosApp/Views/VpnSettingsView.swift": 1,
        "iosApp/Views/AcknowledgementsView.swift": 1,
    ]

    // MARK: - The rows

    /// Every row of every top bar keeps clear of the window buttons, by
    /// `.windowControlsClearance()` or by `.windowControlsClearance(corner)`.
    /// Where the row stands in a column the clearance comes first: in a narrow
    /// window the row still reaches the corner there, in a wide one it does not.
    func testEveryRowOfEveryTopBarKeepsClearOfTheWindowButtons() throws {
        let bars = try topBars()
        XCTAssertEqual(Set(knownBars.keys).subtracting(bars.map(\.file)), [],
                       "not found as top bars; found: \(bars.map(\.file))")
        for bar in bars {
            let found = rows(of: bar)
            XCTAssertFalse(found.isEmpty, "\(bar.file): no row found in its top bar")
            if let count = knownBars[bar.file] {
                XCTAssertEqual(found.count, count, "\(bar.file): the rows of its top bar")
            }
            for (index, chain) in found.enumerated() {
                let row = "\(bar.file), row \(index + 1) of its top bar"
                guard let clearance = chain.firstRange(of: #/\.windowControlsClearance\(\w*\)/#) else {
                    XCTFail("\(row) has no .windowControlsClearance(): \(chain)")
                    continue
                }
                if let column = chain.range(of: ".adaptiveColumn(") {
                    XCTAssertLessThan(clearance.lowerBound, column.lowerBound,
                                      "\(row): the clearance comes after the column: \(chain)")
                }
            }
        }
    }

    // MARK: - The modifier

    /// The clearance is the system's own corner offset, on iPadOS 26 only. On
    /// iOS 17 and 18, and in the Mac app, the row is returned as it was.
    func testTheClearanceIsTheSystemsCornerOffsetOnIOS26Only() throws {
        let file = squashed(try code("iosApp/Views/Components/WindowControlsClearance.swift"))
        XCTAssertTrue(file.contains(
            "func windowControlsClearance() -> some View { modifier(WindowControlsClearance()) }"), file)
        let body = try XCTUnwrap(file.range(of: "func body(content: Content) -> some View {"), file)
        XCTAssertTrue(file[body.upperBound...].hasPrefix(
            " #if os(iOS) if #available(iOS 26.0, *) { content.containerCornerOffset(.horizontal, sizeToFit: true) }"
            + " else { content } #else content #endif }"), file)
    }

    /// The row that scrolls is padded by the system's corner insets, read on
    /// iPadOS 26 only, at the view's two top corners: the row stands at the
    /// top of its ScrollView. On iOS 17 and 18, and in the Mac app, the corner
    /// stays zero and the row as it was.
    func testTheCornerIsTheSystemsCornerInsetsOnIOS26Only() throws {
        let file = squashed(try code("iosApp/Views/Components/WindowControlsClearance.swift"))
        XCTAssertTrue(file.contains(
            "func windowControlsClearance(_ corner: WindowCorner) -> some View {"
            + " padding(.leading, corner.leading).padding(.trailing, corner.trailing) }"), file)
        XCTAssertTrue(file.contains(
            "func readsWindowCorner(into corner: Binding<WindowCorner>) -> some View {"
            + " modifier(WindowCornerReader(corner: corner)) }"), file)
        XCTAssertTrue(file.contains(
            "struct WindowCorner: Equatable, Sendable { var leading: CGFloat = 0 var trailing: CGFloat = 0 }"), file)
        let reader = try XCTUnwrap(file.range(of: "private struct WindowCornerReader: ViewModifier {"), file)
        let body = try XCTUnwrap(
            file[reader.upperBound...].range(of: "func body(content: Content) -> some View {"), file)
        let expected = [
            " #if os(iOS) if #available(iOS 26.0, *) {",
            " content.onGeometryChange(for: WindowCorner.self) { proxy in",
            " let insets = proxy.containerCornerInsets",
            " return WindowCorner(leading: insets.topLeading.width, trailing: insets.topTrailing.width)",
            " } action: { newValue in corner = newValue } } else { content } #else content #endif }",
        ].joined()
        XCTAssertTrue(file[body.upperBound...].hasPrefix(expected), file)
    }

    // MARK: - The row that scrolls

    /// At the accessibility text sizes Home puts its whole stack, top bar
    /// included, in a ScrollView (A-M38), and inside a ScrollView the
    /// container has no corner insets. In a 375x486 window the r2 probe read
    /// zero on every row of the top bar there, and 66x43 at the top leading
    /// corner of the view that holds the ScrollView. `.windowControlsClearance()`
    /// did not move the name's row, and the window buttons lay over the
    /// Multi-Hop chip. So that row is padded by the corner read outside the
    /// ScrollView.
    func testHomesNameRowIsPaddedByTheCornerReadOutsideItsScrollView() throws {
        let path = "iosApp/Views/HomeView.swift"
        let bar = try XCTUnwrap(try topBars().first { $0.file == path }, "\(path): no top bar found")
        let found = rows(of: bar)
        XCTAssertEqual(found.count, 2, "\(path): the rows of its top bar")
        // The name's own row comes first; it exists only at the accessibility sizes.
        let nameRow = squashed(found.first ?? "")
        let match = try XCTUnwrap(nameRow.firstMatch(of: #/\.windowControlsClearance\((\w+)\)/#),
                                  "the name's row is not padded by a corner: \(nameRow)")
        let corner = String(match.output.1)
        let rest = squashed(bar.rest)
        XCTAssertTrue(rest.contains("@State private var \(corner) = WindowCorner()"),
                      "\(corner) is not Home's own corner")
        // homeContent's accessibility branch: GeometryReader { ScrollView { stackedContent } }.
        let content = try XCTUnwrap(member("homeContent", in: bar.rest), "\(path): no homeContent")
        let geometry = try XCTUnwrap(content.range(of: "GeometryReader"), "homeContent: no GeometryReader")
        let open = try XCTUnwrap(content[geometry.upperBound...].firstIndex(of: "{"), "the GeometryReader has no body")
        let close = try XCTUnwrap(closing(content, from: open), "the GeometryReader's body does not end")
        let inside = String(content[open...close])
        XCTAssertTrue(inside.contains("ScrollView") && inside.contains("stackedContent"),
                      "the GeometryReader does not hold the ScrollView of the stack: \(squashed(inside))")
        XCTAssertFalse(inside.contains(".readsWindowCorner("),
                       "the corner is read inside the ScrollView, where it is zero")
        let (chain, _) = modifiers(content, after: content.index(after: close))
        XCTAssertTrue(squashed(chain).contains(".readsWindowCorner(into: $\(corner))"),
                      "the GeometryReader does not read the corner into \(corner): \(squashed(chain))")
    }

    // MARK: - The columns

    /// Locations and Acknowledgements: the top bar's row stands in the column
    /// of the content under it, as on Settings and VPN Settings. In a wide
    /// window Back and the title then line up with the search field and the
    /// text. The two widths must stay equal.
    func testTheTopBarsOfLocationsAndAcknowledgementsStandInTheirContentsColumn() throws {
        let bars = try topBars()
        for file in ["iosApp/Views/ServerListView.swift", "iosApp/Views/AcknowledgementsView.swift"] {
            guard let bar = bars.first(where: { $0.file == file }) else {
                XCTFail("\(file): no top bar found")
                continue
            }
            let found = rows(of: bar)
            XCTAssertEqual(found.count, 1, "\(file): the rows of its top bar")
            let content = columns(in: bar.rest)
            XCTAssertEqual(content.count, 1, "\(file): the content's column, once: \(content)")
            XCTAssertEqual(columns(in: found.first ?? ""), content,
                           "\(file): the top bar's row is not in the content's column")
        }
    }

    // MARK: - Reading the sources

    private struct TopBar {
        /// Relative to iosApp/.
        let file: String
        /// The member, from `var` or `func` to its closing brace.
        let body: String
        /// The file's code without it.
        let rest: String
    }

    /// Every member named `topBar` (a property or a function) in the app's
    /// sources whose background reaches up under the status bar: that makes a
    /// row of ours a top bar. Found, not listed, so a new one is checked too.
    private func topBars() throws -> [TopBar] {
        var bars: [TopBar] = []
        let walk = FileManager.default.enumerator(atPath: iosRoot().appendingPathComponent("iosApp").path)
        while let sub = walk?.nextObject() as? String {
            guard sub.hasSuffix(".swift") else { continue }
            let file = "iosApp/" + sub
            let text = try code(file)
            for declaration in text.matches(of: #/(var|func)\s+topBar\b/#) {
                guard let open = text[declaration.range.upperBound...].firstIndex(of: "{"),
                      let close = closing(text, from: open) else {
                    XCTFail("\(file): the topBar member has no body")
                    continue
                }
                let member = String(text[declaration.range.lowerBound...close])
                guard member.contains(".ignoresSafeArea(edges: .top)") else { continue }
                let rest = String(text[..<declaration.range.lowerBound]) + String(text[text.index(after: close)...])
                bars.append(TopBar(file: file, body: member, rest: rest))
            }
        }
        return bars.sorted { $0.file < $1.file }
    }

    /// The member `var name: some View`, from `var` to its closing brace.
    private func member(_ name: String, in text: String) -> String? {
        guard let declaration = text.range(of: "var \(name): some View"),
              let open = text[declaration.upperBound...].firstIndex(of: "{"),
              let close = closing(text, from: open) else { return nil }
        return String(text[declaration.lowerBound...close])
    }

    /// The rows of a top bar: each `HStack` in it that is not inside another
    /// one, as the modifiers that follow its closing brace.
    private func rows(of bar: TopBar) -> [String] {
        let text = bar.body
        guard let open = text.firstIndex(of: "{"), let end = closing(text, from: open) else { return [] }
        var found: [String] = []
        var from = text.index(after: open)
        while let hit = text.range(of: "HStack", range: from..<end) {
            from = hit.upperBound
            // Its own name: not LazyHStack, not HStackLayout.
            if hit.lowerBound > text.startIndex, isNamePart(text[text.index(before: hit.lowerBound)]) { continue }
            var i = skipSpaces(text, hit.upperBound)
            if i < end, text[i] == "(" {
                guard let shut = closing(text, from: i, "(", ")") else { break }
                i = skipSpaces(text, text.index(after: shut))
            }
            guard i < end, text[i] == "{", let shut = closing(text, from: i) else { continue }
            let (chain, after) = modifiers(text, after: text.index(after: shut))
            found.append(chain)
            from = min(after, end)
        }
        return found
    }

    /// The modifiers right after `start`: every `.name`, its arguments and a
    /// trailing closure, up to the first thing that is none of these.
    private func modifiers(_ text: String, after start: String.Index) -> (String, String.Index) {
        var last = start
        var i = skipSpaces(text, start)
        while i < text.endIndex, text[i] == "." {
            var j = text.index(after: i)
            while j < text.endIndex, isNamePart(text[j]) { j = text.index(after: j) }
            guard j > text.index(after: i) else { break }
            if j < text.endIndex, text[j] == "(" {
                guard let shut = closing(text, from: j, "(", ")") else { break }
                j = text.index(after: shut)
            }
            let k = skipSpaces(text, j)
            if k < text.endIndex, text[k] == "{", let shut = closing(text, from: k) {
                j = text.index(after: shut)
            }
            last = j
            i = skipSpaces(text, j)
        }
        return (String(text[start..<last]), last)
    }

    /// The width of each column in `text`, in order: the argument of
    /// `.adaptiveColumn(...)`, its default when it has none, or the first width
    /// of `.frame(maxWidth: N).frame(maxWidth: .infinity)`, which is the same.
    private func columns(in text: String) -> [String] {
        let flat = squashed(text)
        var found: [(at: String.Index, width: String)] = []
        for match in flat.matches(of: #/\.adaptiveColumn\(([^()]*)\)/#) {
            let width = String(match.output.1)
            found.append((at: match.range.lowerBound, width: width.isEmpty ? "BirdoTheme.Layout.column" : width))
        }
        for match in flat.matches(of: #/\.frame\(maxWidth: ([^(),]+)\) ?\.frame\(maxWidth: \.infinity\)/#) {
            found.append((at: match.range.lowerBound, width: String(match.output.1)))
        }
        return found.sorted { $0.at < $1.at }.map { $0.width }
    }

    /// The `close` that ends the `open` at `start`. Comments are blanked, and no
    /// string in these members holds a brace or a parenthesis of its own.
    private func closing(_ text: String, from start: String.Index,
                         _ open: Character = "{", _ close: Character = "}") -> String.Index? {
        var depth = 0
        var i = start
        while i < text.endIndex {
            if text[i] == open {
                depth += 1
            } else if text[i] == close {
                depth -= 1
                if depth == 0 { return i }
            }
            i = text.index(after: i)
        }
        return nil
    }

    private func skipSpaces(_ text: String, _ start: String.Index) -> String.Index {
        var i = start
        while i < text.endIndex, text[i].isWhitespace { i = text.index(after: i) }
        return i
    }

    private func isNamePart(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    /// .../iosApp/BirdoVPNTests/ThisFile.swift -> .../iosApp
    private func iosRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The file's code, comments blanked (SwiftSourceScan).
    private func code(_ path: String) throws -> String {
        let text = try String(contentsOf: iosRoot().appendingPathComponent(path), encoding: .utf8)
        return SwiftSourceScan.code(text.replacingOccurrences(of: "\r\n", with: "\n"))
    }

    /// Every run of white space as one space.
    private func squashed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
