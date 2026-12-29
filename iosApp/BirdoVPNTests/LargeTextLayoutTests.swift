import XCTest
import SwiftUI

/// MR-2486: at the accessibility text sizes no title, name, link or button is
/// cut, and none breaks inside a word. The screenshots of 2026-11-18 showed
/// "Quantu|m Protectio|n", "BirdoShie|ld", "Mana|ge subsc|riptio|n" and
/// "Create a new anonymous accou…". The screens cannot be compiled into this
/// bundle, so their pieces are laid out here and the screens are read.
@MainActor
final class LargeTextLayoutTests: XCTestCase {

    /// An iPhone SE, and the narrowest phone: the same with Display Zoom.
    private let screens: [CGFloat] = [375, 320]
    private let largeSizes: [DynamicTypeSize] = [.accessibility3, .accessibility5]

    /// `view`'s laid-out size when offered `width` and `height` (nil: as much as it likes).
    private func laidOut<V: View>(_ view: V, width: CGFloat?, height: CGFloat? = nil, size: DynamicTypeSize) -> CGSize {
        let box = Box()
        let probe = view
            .background(reader(box))
            .frame(width: width, height: height)
            .environment(\.dynamicTypeSize, size)
        _ = ImageRenderer(content: probe).cgImage
        guard let found = box.size else {
            XCTFail("not laid out")
            return .zero
        }
        return found
    }

    private func oneLine(_ text: String, _ font: BirdoFontToken, _ size: DynamicTypeSize) -> CGSize {
        laidOut(Text(text).font(font).fixedSize(), width: nil, size: size)
    }

    /// `WholeWordText(text)` has room in `width`: each of its words fits on a
    /// line, or its only word does once it has shrunk as far as it may.
    private func assertWhole(_ text: String, _ font: BirdoFontToken, width: CGFloat, size: DynamicTypeSize,
                             line: UInt = #line) {
        let words = text.split(separator: " ").map(String.init)
        let shrink = words.count == 1 ? WholeWordText.smallest : 1
        for word in words {
            XCTAssertLessThanOrEqual(oneLine(word, font, size).width * shrink, width,
                                     "\"\(word)\" of \"\(text)\" in \(width) pt at \(size)", line: line)
        }
    }

    // MARK: - Titles and names

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
    /// The bug and the fix, for one long word.
    func testASingleWordShrinksOntoOneLineInsteadOfBreaking() {
        let font = BirdoFontToken(size: 17, weight: .semibold)
        for size in largeSizes {
            for screen in screens {
                let width = screen - 2 * 12 - 48 - 2 * 8 // beside the back button
                let line = oneLine("Acknowledgements", font, size)
                let before = laidOut(Text("Acknowledgements").font(font), width: width, size: size)
                XCTAssertGreaterThan(before.height, line.height * 1.5, "a plain Text no longer breaks in \(width) pt at \(size)")
                let now = laidOut(WholeWordText("Acknowledgements").font(font), width: width, size: size)
                XCTAssertLessThanOrEqual(now.height, line.height + 0.5, "\(width) pt at \(size)")
                XCTAssertLessThanOrEqual(now.width, width + 0.5, "\(width) pt at \(size)")
                assertWhole("Acknowledgements", font, width: width, size: size)
            }
        }
    }
    #endif

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
    /// Several words wrap, whatever the limit is at the ordinary sizes.
    func testSeveralWordsWrapWithoutALimit() {
        let font = BirdoFontToken(size: 15, weight: .semibold)
        let free = laidOut(Text("Browse locations").font(font), width: 252, size: .accessibility5)
        let now = laidOut(WholeWordText("Browse locations", lines: 1).font(font), width: 252, size: .accessibility5)
        XCTAssertEqual(now.height, free.height, accuracy: 0.5)
        XCTAssertGreaterThan(now.height, oneLine("Browse", font, .accessibility5).height * 1.5)
    }
    #endif

    /// Every row title of Settings and VPN Settings, read from the source, so
    /// a new row is checked too.
    func testEveryRowTitleHasRoomForItsWords() throws {
        let settings = try rowTitles("iosApp/Views/SettingsView.swift")
        XCTAssertTrue(settings.contains("Quantum Protection") && settings.contains("Acknowledgements"), "\(settings)")
        let vpn = try rowTitles("iosApp/Views/VpnSettingsView.swift")
        XCTAssertTrue(vpn.contains("BirdoShield"), "\(vpn)")
        for size in largeSizes {
            for screen in screens {
                for title in settings {
                    assertWhole(title, BirdoTheme.Fonts.labelLarge, width: screen - 2 * 20 - 2 * 14, size: size)
                }
                for title in vpn {
                    assertWhole(title, BirdoTheme.Fonts.titleSmall, width: screen - 2 * 16 - 2 * 16, size: size)
                }
            }
        }
    }

    /// Home's title and selector, and the locations.
    func testTheNamesHaveRoomForTheirWords() {
        for size in largeSizes {
            for screen in screens {
                // After the Multi-Hop chip (48) and the logo (32).
                assertWhole("BirdoVPN", BirdoFontToken(size: 16, weight: .semibold),
                            width: screen - 2 * 16 - 48 - 32 - 2 * 10, size: size)
                for name in ["Browse locations", "Amsterdam", "São Paulo", "Johannesburg", "Kuala Lumpur"] {
                    assertWhole(name, BirdoFontToken(size: 15, weight: .semibold), width: screen - 2 * 20 - 2 * 14, size: size)
                }
                assertWhole("Netherlands  ·  2 servers", BirdoTheme.Fonts.bodySmall, width: screen - 2 * 16 - 2 * 14, size: size)
            }
        }
    }

    // MARK: - Rows

    func testTheWordsGetTheWholeWidthUnderTheIcon() {
        for size in largeSizes {
            for screen in screens {
                let width = screen - 2 * 20 - 2 * 14
                let words = Box()
                let row = IconRow(minGap: 8) {
                    Block(width: 36, height: 36)
                } words: {
                    WholeWordText("Quantum Protection")
                        .font(BirdoTheme.Fonts.labelLarge)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(reader(words))
                } control: {
                    Block(width: 51, height: 31)
                }
                let whole = laidOut(row, width: width, size: size)
                XCTAssertEqual(whole.width, width, accuracy: 0.5)
                XCTAssertEqual(words.size?.width ?? 0, width, accuracy: 0.5)
                XCTAssertEqual(whole.height, 36 + StackedRowLayout.lineGap + (words.size?.height ?? 0), accuracy: 0.5)
            }
        }
    }

    /// Below the accessibility sizes a row is the HStack it was.
    func testAtTheOrdinarySizesARowIsAsBefore() {
        let font = BirdoTheme.Fonts.labelLarge
        for size: DynamicTypeSize in [.large, .xxxLarge] {
            for screen in screens {
                for title in ["App Lock", "Count Connection Failures", "Acknowledgements"] {
                    let width = screen - 2 * 20 - 2 * 14
                    let was = Box()
                    let now = Box()
                    let before = laidOut(HStack(spacing: 12) {
                        Block(width: 36, height: 36)
                        Text(title).font(font).background(reader(was))
                        Spacer(minLength: 8)
                        Block(width: 51, height: 31)
                    }, width: width, size: size)
                    let after = laidOut(IconRow(minGap: 8) {
                        Block(width: 36, height: 36)
                    } words: {
                        WholeWordText(title).font(font).background(reader(now))
                    } control: {
                        Block(width: 51, height: 31)
                    }, width: width, size: size)
                    XCTAssertEqual(after.height, before.height, accuracy: 0.5, "\(title), \(width) pt, \(size)")
                    XCTAssertEqual(now.size?.width ?? 0, was.size?.width ?? -1, accuracy: 0.5, "\(title), \(width) pt, \(size)")
                }
                // A name keeps its one line.
                let name = laidOut(WholeWordText("Kuala Lumpur, Malaysia", lines: 1).font(font), width: 80, size: size)
                XCTAssertEqual(name.height, oneLine("Kuala", font, size).height, accuracy: 0.5)
            }
        }
    }

    // MARK: - The Subscription footer

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
    func testNoFootnoteLinkBreaksInsideAWord() {
        for size in largeSizes {
            for screen in screens {
                let width = screen - 2 * 16
                var expected = CGFloat(footnoteLinks.count - 1) * 14
                for link in footnoteLinks {
                    expected += laidOut(Text(link).font(footnoteFont), width: width, size: size).height
                    for word in link.split(separator: " ") {
                        XCTAssertLessThanOrEqual(oneLine(String(word), footnoteFont, size).width, width, "\(word) at \(size)")
                    }
                }
                let now = laidOut(FootnoteLinks { FootnoteTexts(boxes: nil) }, width: width, size: size)
                XCTAssertEqual(now.height, expected, accuracy: 1, "\(width) pt at \(size)")

                // Side by side, "subscription" had less room than it needs.
                let boxes = footnoteLinks.map { _ in Box() }
                _ = laidOut(HStack(spacing: 14) { FootnoteTexts(boxes: boxes) }, width: width, size: size)
                XCTAssertLessThan(boxes[2].size?.width ?? .infinity, oneLine("subscription", footnoteFont, size).width,
                                  "the old row no longer breaks in \(width) pt at \(size)")
            }
        }
    }
    #endif

    func testTheFootnoteLinksStayOnOneLineAtTheDefaultSize() {
        let now = laidOut(FootnoteLinks { FootnoteTexts(boxes: nil) }, width: 343, size: .large)
        XCTAssertEqual(now.height, oneLine("Terms of Use", footnoteFont, .large).height, accuracy: 0.5)
    }

    // MARK: - Buttons

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
    func testAButtonsTitleIsNeverCut() {
        let title = "Create a new anonymous account"
        let font = BirdoFontToken(size: 14, weight: .semibold)
        for size in largeSizes {
            for screen in screens {
                let width = screen - 2 * 32
                let needed = laidOut(Text(title).font(font), width: width, size: size).height
                let button = laidOut(PrimaryButton(title, variant: .brand) {}, width: width, size: size).height
                XCTAssertGreaterThanOrEqual(button, needed - 0.5, "\(width) pt at \(size)")
                for word in title.split(separator: " ") {
                    XCTAssertLessThanOrEqual(oneLine(String(word), font, size).width, width, "\(word) at \(size)")
                }
            }
        }
        // The label it replaced had two lines, at 85 % at the smallest.
        let before = laidOut(Text(title).font(font).lineLimit(2).minimumScaleFactor(0.85),
                             width: 375 - 2 * 32, size: .accessibility5).height
        let needed = laidOut(Text(title).font(font), width: 375 - 2 * 32, size: .accessibility5).height
        XCTAssertLessThan(before, needed - 1, "two lines hold the whole title: this case no longer shows the bug")
    }
    #endif

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
    /// MR-3102: at the large sizes the title decides the button's height, and it
    /// stood 2 pt from the edge. 8 pt stay free above and below it.
    func testAButtonKeepsRoomAboveAndBelowItsTitle() {
        let title = "Create a new anonymous account"
        let font = BirdoFontToken(size: 14, weight: .semibold)
        for size in largeSizes {
            for screen in screens {
                let width = screen - 2 * 32
                let text = laidOut(Text(title).font(font), width: width, size: size).height
                XCTAssertGreaterThan(text, 52, "\(width) pt at \(size): the minimum height decides here")
                let button = laidOut(PrimaryButton(title, variant: .brand) {}, width: width, size: size).height
                XCTAssertGreaterThanOrEqual(button, text + 2 * 8 - 0.5, "\(width) pt at \(size)")
            }
        }
    }
    #endif

    /// At the default size a button is as high as it is asked to be, as before.
    func testAButtonIsAsHighAsItIsAskedToBeAtTheDefaultSize() {
        for height: CGFloat in [44, 48, 52] {
            let button = PrimaryButton("Restore Purchases", variant: .secondary, icon: "arrow.clockwise", height: height) {}
            XCTAssertEqual(laidOut(button, width: 343, size: .large).height, height, accuracy: 0.5)
        }
    }

    // MARK: - Text fields

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
    /// The sign-in sheet on an iPhone 17 Pro at the largest size showed
    /// "Enter the 24-digit…" under the account number.
    func testAFieldsLabelAndHelpAreNeverCut() {
        let label = "Password (if you set one)"
        let help = "Enter the 24-digit number of your anonymous account"
        for size in largeSizes {
            for screen in screens + [402] {
                let width = screen - 2 * 32
                let helpText = Text(help).font(BirdoTheme.Fonts.bodySmall)
                let whole = laidOut(helpText, width: width - 4, size: size).height
                XCTAssertLessThan(laidOut(helpText, width: width - 4, height: 1, size: size).height, whole - 1,
                                  "a squeezed Text is no longer cut in \(width) pt at \(size)")
                // Over and under the box, which is at least 48 pt high.
                let needed = laidOut(Text(label).birdoFont(13, weight: .medium), width: width - 4, size: size).height
                    + 6 + 48 + 6 + whole
                for field in [
                    BirdoTextField(label, placeholder: "", text: .constant(""), supportingText: help),
                    BirdoTextField(label, placeholder: "", text: .constant(""), error: help),
                ] {
                    XCTAssertGreaterThanOrEqual(laidOut(field, width: width, height: 1, size: size).height, needed - 0.5,
                                                "\(width) pt at \(size)")
                }
            }
        }
    }
    #endif

    // MARK: - The licence text

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
    /// MR-3102: every plain word of the bundled text fits on a line at the
    /// largest size the screen lets it grow to. Web addresses, paths and the
    /// rulers are longer than a line at any size. Without that limit words broke.
    func testNoPlainWordOfTheLicenceTextBreaks() throws {
        let screen = try source("iosApp/Views/AcknowledgementsView.swift")
        let found = try XCTUnwrap(screen.firstMatch(of: #/static let largestText: CGFloat = (\d+)/#))
        let largest = try XCTUnwrap(Double(found.output.1))
        XCTAssertTrue(screen.contains(".birdoFont(12, design: .monospaced, max: Self.largestText)"))
        XCTAssertGreaterThanOrEqual(largest, 24, "less than twice the size at the default setting")

        let text = try String(contentsOf: iosRoot.appendingPathComponent("iosApp/Acknowledgements.txt"), encoding: .utf8)
        let words = Set(text.split(whereSeparator: \.isWhitespace).map(String.init))
            .filter { $0.wholeMatch(of: #/["'(]*[A-Za-z]+["').,;:]*/#) != nil }
        let longest = try XCTUnwrap(words.max { $0.count < $1.count })
        XCTAssertGreaterThanOrEqual(longest.count, 16, "the text was not read: \(words.count) words")

        let width: CGFloat = 320 - 2 * 16
        let held = BirdoFontToken(size: 12, design: .monospaced, maxSize: CGFloat(largest))
        XCTAssertLessThanOrEqual(oneLine(longest, held, .accessibility5).width, width, longest)
        XCTAssertGreaterThan(oneLine(longest, BirdoFontToken(size: 12, design: .monospaced), .accessibility5).width, width,
                             "\(longest) fits without the limit: is it still needed?")
    }
    #endif

    // MARK: - The screens use them (they cannot be compiled into this bundle)

    func testEachScreenUsesThePieces() throws {
        let settings = try source("iosApp/Views/SettingsView.swift")
        XCTAssertEqual(settings.components(separatedBy: "IconRow(minGap: ").count - 1, 5, "four kinds of row and the About card")
        XCTAssertTrue(settings.contains("WholeWordText(title) .font(BirdoTheme.Fonts.labelLarge)"))
        XCTAssertTrue(settings.contains("WholeWordText(\"BirdoVPN\")"))

        let vpn = try source("iosApp/Views/VpnSettingsView.swift")
        XCTAssertTrue(vpn.contains("IconRow(spacing: 14, minGap: 8) {"))
        XCTAssertTrue(vpn.contains("WholeWordText(title) .font(BirdoTheme.Fonts.titleSmall)"))

        XCTAssertTrue(try source("iosApp/Views/AcknowledgementsView.swift").contains("WholeWordText(\"Acknowledgements\")"))
        XCTAssertTrue(try source("iosApp/Views/SubscriptionView.swift").contains("FootnoteLinks { Button(\"Terms of Use\")"))

        // The provider buttons take the height their text needs.
        let sso = try slice("iosApp/Views/LoginView.swift", from: "private func ssoButton(", to: ".frame(maxWidth: .infinity, minHeight: 48)")
        XCTAssertTrue(sso.contains(".fixedSize(horizontal: false, vertical: true)"), sso)
        XCTAssertFalse(sso.contains(".lineLimit("), sso)
        XCTAssertTrue(sso.contains(".padding(.horizontal, 12)"), sso)
        // "Sign up" goes under the question (MR-3102).
        let signUp = try slice("iosApp/Views/LoginView.swift", from: "private var signUpRow:", to: "Text(\"Sign up\")")
        XCTAssertTrue(signUp.contains("dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout("), signUp)
        XCTAssertTrue(try source("iosApp/Views/LoginView.swift").contains(
            "header content } .fixedSize(horizontal: false, vertical: true) .frame(maxWidth: 480)"))

        let home = try source("iosApp/Views/HomeView.swift")
        XCTAssertTrue(home.contains("if twoLines { HStack(spacing: 10) { brandLockup"))
        // Nothing scrolls over the clock (MR-3102).
        XCTAssertTrue(home.contains(".scrollBounceBehavior(.basedOnSize) .topEdgeScrim()"))
        let names = [
            try slice("iosApp/Views/HomeView.swift", from: "private var brandLockup:", to: "private var topBar:"),
            try slice("iosApp/Views/HomeView.swift", from: "private var serverSelector:", to: ".accessibilityHint(\"Select server\")"),
            try slice("iosApp/Views/ServerListView.swift", from: "struct PublicLocationRow:", to: "struct SkeletonRows:"),
        ]
        for part in names {
            XCTAssertTrue(part.contains("WholeWordText("), part)
            XCTAssertFalse(part.contains(".lineLimit("), "a name is cut at the accessibility sizes again: \(part)")
        }
    }

    /// MR-3102: the plan cards and the footer said "Apple Account", and the line
    /// under Restore Purchases "Apple ID". Apple calls it Apple Account.
    func testThePlansPageSaysAppleAccount() throws {
        for path in ["Views/SubscriptionView.swift", "Services/StoreCatalog.swift", "Services/StoreKitService.swift"] {
            let text = try source("iosApp/" + path)
            XCTAssertTrue(text.contains("Apple Account"), path)
            XCTAssertFalse(text.contains("Apple ID"), path)
        }
    }

    // MARK: - Helpers

    /// .../iosApp/BirdoVPNTests/ThisFile.swift -> .../iosApp
    private let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// Every `title: "..."` of a screen.
    private func rowTitles(_ path: String) throws -> [String] {
        try source(path).matches(of: #/title: "([^"]+)"/#).map { String($0.output.1) }
    }

    private func slice(_ path: String, from start: String, to end: String) throws -> String {
        let text = try source(path)
        guard let first = text.range(of: start),
              let last = text.range(of: end, range: first.upperBound..<text.endIndex) else {
            XCTFail("\(path): no \(start) ... \(end)")
            return ""
        }
        return String(text[first.lowerBound..<last.lowerBound])
    }

    /// The file's code lines, whitespace runs as one space.
    private func source(_ path: String) throws -> String {
        try String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

private let footnoteLinks = ["Terms of Use", "Privacy Policy", "Manage subscription"]
private let footnoteFont = BirdoFontToken(size: 11, weight: .semibold)

private final class Box {
    var size: CGSize?
}

/// Writes the size it is given into `box`.
@MainActor
private func reader(_ box: Box) -> some View {
    GeometryReader { proxy -> Color in
        box.size = proxy.size
        return Color.clear
    }
}

/// Stands for an icon or a control of a fixed size.
private struct Block: View {
    let width: CGFloat
    let height: CGFloat
    var body: some View {
        Color.gray.frame(width: width, height: height)
    }
}

/// The footer's links as plain texts, each with its box when there are any.
private struct FootnoteTexts: View {
    let boxes: [Box]?
    var body: some View {
        ForEach(footnoteLinks.indices, id: \.self) { index in
            Text(footnoteLinks[index])
                .font(footnoteFont)
                .background {
                    if let boxes {
                        reader(boxes[index])
                    }
                }
        }
    }
}
