import XCTest
import SwiftUI

/// MR-2874: a price's amount is never broken inside the number. #647 split a
/// price into its amount and its period, so at the accessibility sizes the
/// period goes under the amount instead of being cut. But a long amount with
/// no ordinary space (13 digits grouped with dots, or with no-break spaces,
/// which never break a line) is one word, and SwiftUI wraps a word that is
/// wider than the line between two of its characters, inside the number.
/// `UnbrokenAmount` keeps the amount whole: on one line at full size when it
/// fits, split only at an ordinary space ("CHF" over "1,099.00"), otherwise
/// the whole amount one step smaller. Never cut, no lineLimit. Laid out for
/// real (ImageRenderer) at AX3 and AX5, each size read back.
@MainActor
final class UnbrokenAmountTests: XCTestCase {

    /// The widths PricedTitleTests uses: an iPhone SE's plan card (375 pt
    /// less 72), and the narrowest window iPadOS gives an app (Slide Over).
    private let phone: CGFloat = 375 - 72
    private let narrow: CGFloat = 320 - 72
    private var widths: [CGFloat] { [phone, narrow] }

    /// Long amounts with no ordinary space: 13 digits grouped with dots (as
    /// the dong is written), and 13 digits grouped with narrow no-break
    /// spaces, then a no-break space and the symbol.
    private let dotted = "₫1.234.567.890.123"
    private let spaced = "1\u{202F}234\u{202F}567\u{202F}890\u{202F}123\u{00A0}₫"
    private var amounts: [String] { [dotted, spaced] }

    /// Where an amount is drawn: the Subscribe button (PrimaryButton's 14 pt
    /// semibold) and the plan card's price (18 pt bold).
    private let fonts: [(size: CGFloat, weight: Font.Weight)] = [(14, .semibold), (18, .bold)]

    private final class Box {
        var size: CGSize?
    }

    /// `view`'s laid-out size when offered `width` (nil: as wide as it likes).
    private func laidOut<V: View>(_ view: V, width: CGFloat?, size: DynamicTypeSize) -> CGSize {
        let box = Box()
        let probe = view
            .background(GeometryReader { proxy -> Color in
                box.size = proxy.size
                return Color.clear
            })
            .frame(width: width)
            .environment(\.dynamicTypeSize, size)
        _ = ImageRenderer(content: probe).cgImage
        guard let found = box.size else {
            XCTFail("not laid out")
            return .zero
        }
        return found
    }

    /// `text` on one line at `step` of `font`, the way UnbrokenAmount draws a
    /// step: the full size's Dynamic Type curve, never wrapped.
    private func oneLine(_ text: String, _ font: (size: CGFloat, weight: Font.Weight), step: CGFloat,
                         size: DynamicTypeSize) -> CGSize {
        laidOut(Text(text)
                    .birdoFont(font.size * step, weight: font.weight,
                               relativeTo: BirdoFontToken.nearestTextStyle(for: font.size))
                    .fixedSize(),
                width: nil, size: size)
    }

    private func same(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }

    /// The bug, as both call sites drew the amount before: one Text, free to
    /// wrap. At AX5 in a phone's width the dotted amount needs more than one
    /// line, and with no space in it the break falls inside the number.
    func testTheOldLayoutBreaksALongAmountMidNumber() {
        for font in fonts {
            let line = oneLine(dotted, font, step: 1, size: .accessibility5)
            XCTAssertGreaterThan(line.width, phone, "\(font.size) pt: it fits one line at AX5, so this case shows no bug")
            let old = laidOut(Text(dotted)
                                  .birdoFont(font.size, weight: font.weight)
                                  .fixedSize(horizontal: false, vertical: true),
                              width: phone, size: .accessibility5)
            XCTAssertGreaterThan(old.height, line.height * 1.5, "\(font.size) pt: the old Text did not wrap")
        }
    }

    /// The fix. At AX3 and AX5, in both widths, in both fonts, each long
    /// amount is laid out exactly as ONE line at one of the steps (a break
    /// inside the number would be two lines as wide as the offer), it fits,
    /// and it is the largest step that fits.
    func testALongAmountStaysOneTokenAtAX3AndAX5() {
        for size: DynamicTypeSize in [.accessibility3, .accessibility5] {
            for font in fonts {
                for amount in amounts {
                    let lines = UnbrokenAmount.steps.map { oneLine(amount, font, step: $0, size: size) }
                    for width in widths {
                        let got = laidOut(UnbrokenAmount(text: amount, size: font.size, weight: font.weight),
                                          width: width, size: size)
                        let label = "\(amount) at \(font.size) pt, \(size), \(width) pt: \(got), one-line sizes \(lines)"
                        guard let step = lines.firstIndex(where: { same($0, got) }) else {
                            XCTFail("broken inside the number: \(label)")
                            continue
                        }
                        XCTAssertLessThanOrEqual(got.width, width + 0.5, "wider than the line: \(label)")
                        if step > 0 {
                            XCTAssertGreaterThan(lines[step - 1].width, width - 0.5, "smaller than it needs to be: \(label)")
                        }
                    }
                }
            }
        }
    }

    /// An ordinary space is a fine place to break: "CHF 1,099.00" in the
    /// Subscribe button at AX5 in Slide Over is "CHF" over "1,099.00" at full
    /// size, as #647 shows it, not the whole amount made smaller.
    func testAnAmountWithASpaceSplitsThereAtFullSize() {
        let font: (size: CGFloat, weight: Font.Weight) = (14, .semibold)
        let whole = oneLine("CHF 1,099.00", font, step: 1, size: .accessibility5)
        let code = oneLine("CHF", font, step: 1, size: .accessibility5)
        let number = oneLine("1,099.00", font, step: 1, size: .accessibility5)
        XCTAssertGreaterThan(whole.width, narrow, "it fits on one line, so this case does not split")
        XCTAssertLessThanOrEqual(number.width, narrow, "the number alone does not fit, so this case cannot split")
        let got = laidOut(UnbrokenAmount(text: "CHF 1,099.00", size: font.size, weight: font.weight),
                          width: narrow, size: .accessibility5)
        XCTAssertEqual(got.width, max(code.width, number.width), accuracy: 0.5)
        XCTAssertEqual(got.height, code.height + number.height, accuracy: 0.5)
    }

    /// At the default size nothing changes: the amount is one line at full size.
    func testAtTheDefaultSizeTheAmountIsUnchanged() {
        for font in fonts {
            for amount in amounts + ["$39.00", "CHF 1,099.00"] {
                let got = laidOut(UnbrokenAmount(text: amount, size: font.size, weight: font.weight),
                                  width: phone, size: .large)
                XCTAssertTrue(same(got, oneLine(amount, font, step: 1, size: .large)), "\(amount) at \(font.size) pt: \(got)")
            }
        }
    }

    func testTheStepsGoDownFromFullSize() {
        XCTAssertEqual(UnbrokenAmount.steps.first, 1)
        XCTAssertGreaterThan(UnbrokenAmount.steps.count, 1, "an amount too wide at full size has nowhere to go")
        XCTAssertEqual(UnbrokenAmount.steps, UnbrokenAmount.steps.sorted(by: >))
        XCTAssertGreaterThanOrEqual(UnbrokenAmount.steps.last ?? 0, 0.3,
                                    "below 0.3 an AX5 amount gets smaller than the default text size")
    }

    func testOnlyAnOrdinarySpaceSplitsAnAmount() {
        XCTAssertEqual(UnbrokenAmount.tokens("CHF 1,099.00"), ["CHF", "1,099.00"])
        XCTAssertEqual(UnbrokenAmount.tokens(dotted), [dotted])
        XCTAssertEqual(UnbrokenAmount.tokens(spaced), [spaced], "a no-break space must never split the number")
        XCTAssertEqual(UnbrokenAmount.tokens(" $39.00 "), ["$39.00"])
    }

    // MARK: - Source pins (SubscriptionView cannot be compiled into this bundle)

    private func source(_ path: String) throws -> String {
        // .../iosApp/BirdoVPNTests/ThisFile.swift -> .../iosApp
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("\(path) not found under \(root.path): this pin would be vacuous")
            return ""
        }
        return try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    func testBothPricesDrawTheirAmountAsOneToken() throws {
        let button = try source("iosApp/Views/Components/PrimaryButton.swift")
        guard let start = button.range(of: "struct PricedTitle: View {"),
              let end = button.range(of: "struct PressScaleButtonStyle") else {
            return XCTFail("PricedTitle not found")
        }
        let priced = String(button[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(priced.contains("UnbrokenAmount(text: price.amount, size: size, weight: weight)"), priced)
        XCTAssertFalse(priced.contains("Text(price.amount)"), "the button's amount is a plain Text again")
        XCTAssertFalse(priced.contains(".lineLimit("), "a price must never be cut (App Review 3.1.2)")
        XCTAssertFalse(priced.contains(".minimumScaleFactor("), "an amount changes size only as a whole, in steps")
        XCTAssertTrue(button.contains("PricedTitle(title: title, price: price, size: fontSize)"),
                      "the amount's steps must be fractions of the button's own font size")

        let plans = try source("iosApp/Views/SubscriptionView.swift")
        XCTAssertTrue(plans.contains("UnbrokenAmount(text: parts.amount, size: 18, weight: .bold, alignment: .leading)"))
        XCTAssertFalse(plans.contains("Text(parts.amount)"), "the plan card's amount is a plain Text again")
    }
}
