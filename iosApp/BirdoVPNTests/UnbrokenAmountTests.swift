import XCTest
import SwiftUI
import ImageIO
import UniformTypeIdentifiers

/// MR-2874: a price's amount is never broken inside the number. #647 split a
/// price into its amount and its period, so at the accessibility sizes the
/// period goes under the amount instead of being cut. But a long amount with
/// no ordinary space (digits grouped with dots, or with no-break spaces,
/// which never break a line) is one word, and SwiftUI wraps a word that is
/// wider than the line between two of its characters, inside the number.
/// `UnbrokenAmount` keeps the amount whole: on one line at full size when it
/// fits, split only at an ordinary space ("CHF" over "1,099.00"), otherwise
/// the whole amount one step smaller. Never cut, no lineLimit. Laid out for
/// real (ImageRenderer), each size read back.
@MainActor
final class UnbrokenAmountTests: XCTestCase {

    private typealias PriceFont = (size: CGFloat, weight: Font.Weight)
    private typealias Candidate = (name: String, size: CGSize)

    /// The plan card's width on the narrowest iPhone the app supports
    /// (TARGETED_DEVICE_FAMILY 1, iOS 17): an iPhone SE, 375 pt less the
    /// page's 16 pt margins and the card's 20 pt padding on each side; and the
    /// same phone with Display Zoom, 320 pt.
    private let phone: CGFloat = 375 - 72
    private let narrow: CGFloat = 320 - 72
    private var widths: [CGFloat] { [phone, narrow] }

    /// Synthetic long amounts with no ordinary space: 13 digits grouped with
    /// dots, and 13 digits grouped with narrow no-break spaces, then a
    /// no-break space and the symbol.
    private let dotted = "₫1.234.567.890.123"
    private let spaced = "1\u{202F}234\u{202F}567\u{202F}890\u{202F}123\u{00A0}₫"
    private var amounts: [String] { [dotted, spaced] }

    /// Where an amount is drawn: the Subscribe button (PrimaryButton's 14 pt
    /// semibold) and the plan card's price (18 pt bold).
    private let button: PriceFont = (14, .semibold)
    private let card: PriceFont = (18, .bold)
    private var fonts: [PriceFont] { [button, card] }

    private final class Box {
        var size: CGSize?
    }

    // MARK: - Layout helpers

    /// `view`'s laid-out size when offered `width` (nil: as wide as it likes).
    private func laidOut<V: View>(_ view: V, width: CGFloat?, size: DynamicTypeSize,
                                  direction: LayoutDirection = .leftToRight) -> CGSize {
        let box = Box()
        let probe = view
            .background(GeometryReader { proxy -> Color in
                box.size = proxy.size
                return Color.clear
            })
            .frame(width: width)
            .environment(\.dynamicTypeSize, size)
            .environment(\.layoutDirection, direction)
        _ = ImageRenderer(content: probe).cgImage
        guard let found = box.size else {
            XCTFail("not laid out")
            return .zero
        }
        return found
    }

    /// `text` on one line at `step` of `font`, the way UnbrokenAmount draws a
    /// step: the full size's Dynamic Type curve, never wrapped.
    private func oneLine(_ text: String, _ font: PriceFont, step: CGFloat, size: DynamicTypeSize,
                         direction: LayoutDirection = .leftToRight) -> CGSize {
        laidOut(Text(text)
                    .birdoFont(font.size * step, weight: font.weight,
                               relativeTo: BirdoFontToken.nearestTextStyle(for: font.size))
                    .fixedSize(),
                width: nil, size: size, direction: direction)
    }

    /// UnbrokenAmount's candidates for `amount`, in its order, each as the
    /// size it lays out at: the whole on one line at full size; the parts
    /// split at an ordinary space, one per line, at full size (only when
    /// there is such a space); then the whole on one line at each smaller step.
    private func candidates(_ amount: String, _ font: PriceFont, size: DynamicTypeSize,
                            direction: LayoutDirection = .leftToRight) -> [Candidate] {
        var all: [Candidate] = [("whole@1", oneLine(amount, font, step: 1, size: size, direction: direction))]
        let parts = UnbrokenAmount.tokens(amount)
        if parts.count > 1 {
            let lines = parts.map { oneLine($0, font, step: 1, size: size, direction: direction) }
            all.append(("split@1", CGSize(width: lines.map(\.width).max() ?? 0,
                                          height: lines.map(\.height).reduce(0, +))))
        }
        for step in UnbrokenAmount.steps.dropFirst() {
            all.append(("whole@\(step)", oneLine(amount, font, step: step, size: size, direction: direction)))
        }
        return all
    }

    /// What ViewThatFits draws in `width`: the first candidate that fits,
    /// otherwise the last.
    private func drawn(_ all: [Candidate], in width: CGFloat) -> Candidate {
        all.first { $0.size.width <= width } ?? all[all.count - 1]
    }

    private func same(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }

    /// `amount` laid out by UnbrokenAmount must be exactly the candidate
    /// ViewThatFits picks: never a size that only a break inside a part
    /// could give. Returns the candidate's name.
    @discardableResult
    private func assertUnbroken(_ amount: String, _ font: PriceFont, width: CGFloat, size: DynamicTypeSize,
                                direction: LayoutDirection = .leftToRight, _ label: String) -> String {
        let all = candidates(amount, font, size: size, direction: direction)
        let expected = drawn(all, in: width)
        let got = laidOut(UnbrokenAmount(text: amount, size: font.size, weight: font.weight),
                          width: width, size: size, direction: direction)
        XCTAssertTrue(same(got, expected.size),
                      "\(label): laid out \(got), expected \(expected.name) \(expected.size); candidates \(all)")
        XCTAssertLessThanOrEqual(got.width, width + 0.5, "\(label): wider than its line")
        return expected.name
    }

    /// The scalars of `text` past ASCII, written out, so the log shows where
    /// Foundation put its no-break spaces.
    private func spelled(_ text: String) -> String {
        text.unicodeScalars.map { $0.isASCII ? String($0) : String(format: "\\u{%04X}", $0.value) }.joined()
    }

    // MARK: - The bug

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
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
    #endif

    // MARK: - The fix

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
    /// At AX3 and AX5, in both widths and both fonts, each synthetic 13-digit
    /// amount is exactly the candidate ViewThatFits picks: one line, at the
    /// largest step that fits. A break inside the number would be two lines.
    func testALongAmountStaysOneTokenAtAX3AndAX5() {
        var stepped = false
        for size: DynamicTypeSize in [.accessibility3, .accessibility5] {
            for font in fonts {
                for amount in amounts {
                    for width in widths {
                        let name = assertUnbroken(amount, font, width: width, size: size,
                                                  "\(amount) at \(font.size) pt, \(size), \(width) pt")
                        XCTAssertTrue(name.hasPrefix("whole@"), "\(amount): no ordinary space, yet \(name)")
                        stepped = stepped || name != "whole@1"
                    }
                }
            }
        }
        XCTAssertTrue(stepped, "no case needed a smaller step: this test shows nothing")
    }
    #endif

    /// MR-2874's done-when (lead 03:50Z): the longest plausible localized
    /// prices, top-of-range 7-digit (and 6-digit) VND and IDR amounts,
    /// formatted at runtime as StoreKit's displayPrice is, for vi_VN and
    /// id_ID. At AX3 and AX5, on the narrowest iPhone (with and without
    /// Display Zoom), in the Subscribe button's font and the plan card's, the
    /// amount is never broken inside the number.
    func testTopOfRangeVNDAndIDRPricesStayUnbrokenAtAX3AndAX5() {
        for entry in TopOfRangePrices.all {
            let amount = entry.displayPrice
            print("MR-2874 FORMAT \(entry.name) \(entry.locale): \(spelled(amount))")
            XCTAssertTrue(amount.contains("999"), "\(entry.name): not formatted as expected: \(spelled(amount))")
            for size: DynamicTypeSize in [.accessibility3, .accessibility5] {
                for font in fonts {
                    for width in widths {
                        let name = assertUnbroken(amount, font, width: width, size: size,
                                                  "\(entry.name) at \(font.size) pt, \(size), \(width) pt")
                        print("MR-2874 AX \(entry.name) \(size) \(font.size)pt \(width)pt: \(name)")
                    }
                }
            }
        }
    }

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
    /// Right to left, with bidi marks: an Arabic amount in Arabic-Indic
    /// digits wrapped in right-to-left marks, and two amounts formatted at
    /// runtime for ar_SA and he_IL. The marks are no place to break, and the
    /// layout direction changes nothing about which candidate is drawn.
    func testABidiMarkedAmountStaysUnbrokenRightToLeft() {
        let marked = "\u{200F}\u{0661}\u{066C}\u{0662}\u{0663}\u{0664}\u{066C}\u{0665}\u{0666}\u{0667}\u{066C}"
            + "\u{0668}\u{0669}\u{0660}\u{066C}\u{0661}\u{0662}\u{0663}\u{00A0}\u{0631}.\u{0633}.\u{200F}"
        let long = Decimal(1_234_567_890_123)
        let formatted = [("SAR", "ar_SA"), ("ILS", "he_IL")].map {
            long.formatted(.currency(code: $0.0).locale(Locale(identifier: $0.1)))
        }
        XCTAssertEqual(UnbrokenAmount.tokens(marked), [marked], "a mark or a no-break space split the amount")
        var stepped = false
        for amount in [marked] + formatted {
            print("MR-2874 BIDI \(spelled(amount))")
            for size: DynamicTypeSize in [.accessibility3, .accessibility5] {
                for font in fonts {
                    for width in widths {
                        let name = assertUnbroken(amount, font, width: width, size: size, direction: .rightToLeft,
                                                  "\(spelled(amount)) RTL at \(font.size) pt, \(size), \(width) pt")
                        stepped = stepped || (amount == marked && name != "whole@1")
                    }
                }
            }
        }
        XCTAssertTrue(stepped, "the marked amount never needed a smaller step: this test shows nothing")
    }
    #endif

    #if !os(macOS)
    // iPhone only: dynamicTypeSize does not change the text on a Mac.
    /// An ordinary space is a fine place to break: "CHF 1,099.00" in the
    /// Subscribe button at AX5 on the narrowest width is "CHF" over
    /// "1,099.00" at full size, as #647 shows it, not the whole amount made
    /// smaller.
    func testAnAmountWithASpaceSplitsThereAtFullSize() {
        let whole = oneLine("CHF 1,099.00", button, step: 1, size: .accessibility5)
        let code = oneLine("CHF", button, step: 1, size: .accessibility5)
        let number = oneLine("1,099.00", button, step: 1, size: .accessibility5)
        XCTAssertGreaterThan(whole.width, narrow, "it fits on one line, so this case does not split")
        XCTAssertLessThanOrEqual(number.width, narrow, "the number alone does not fit, so this case cannot split")
        let got = laidOut(UnbrokenAmount(text: "CHF 1,099.00", size: button.size, weight: button.weight),
                          width: narrow, size: .accessibility5)
        XCTAssertEqual(got.width, max(code.width, number.width), accuracy: 0.5)
        XCTAssertEqual(got.height, code.height + number.height, accuracy: 0.5)
    }
    #endif

    /// At the default size an amount alone is one line at full size.
    func testAtTheDefaultSizeTheAmountIsUnchanged() {
        let topOfRange = TopOfRangePrices.all.map(\.displayPrice)
        for font in fonts {
            for amount in amounts + topOfRange + ["$39.00", "CHF 1,099.00"] {
                let got = laidOut(UnbrokenAmount(text: amount, size: font.size, weight: font.weight),
                                  width: phone, size: .large)
                XCTAssertTrue(same(got, oneLine(amount, font, step: 1, size: .large)),
                              "\(spelled(amount)) at \(font.size) pt: \(got)")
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

    // MARK: - The plan card at the default text size

    private typealias CardPlan = (name: String, chips: [String], tagline: String)

    /// The catalog's paid plans as their cards show them: Operative with its
    /// POPULAR chip (and with CURRENT too, the widest name row), Sovereign.
    private let cardPlans: [CardPlan] = [
        ("Operative", ["POPULAR"], "Most popular"),
        ("Operative", ["POPULAR", "CURRENT"], "Most popular"),
        ("Sovereign", [], "Full control"),
    ]

    /// The two phone widths, and the narrowest card of three side by side
    /// (iPad, Mac): planCardMinWidth, 300 pt, less the card's padding.
    private var cardWidths: [CGFloat] { widths + [300 - 40] }

    private let nameFont: PriceFont = (16, .bold)
    private let chipFont: PriceFont = (10, .bold)

    /// The paywall's own view, PlanCardHeader.
    private func header(_ plan: CardPlan, _ parts: StorePriceParts) -> PlanCardHeader {
        PlanCardHeader(name: plan.name, chips: plan.chips.map { .init(text: $0, color: .white) },
                       tagline: plan.tagline, parts: parts, priceColor: .white)
    }

    /// A chip alone on one line: its text and its padding.
    private func chipAlone(_ chip: String, size: DynamicTypeSize) -> CGSize {
        let text = oneLine(chip, chipFont, step: 1, size: size)
        return CGSize(width: text.width + 12, height: text.height + 6)
    }

    /// What PlanCardHeader must draw in `width`, and its size, with the name,
    /// each chip and the amount whole: worked out from the pieces laid out
    /// alone, never from the header. Nil when the name, a chip or the tagline
    /// alone is wider than the card.
    private func wholeHeader(_ plan: CardPlan, _ parts: StorePriceParts, width: CGFloat,
                             size: DynamicTypeSize) -> Candidate? {
        let name = oneLine(plan.name, nameFont, step: 1, size: size)
        let chips = plan.chips.map { chipAlone($0, size: size) }
        let tagline = laidOut(Text(plan.tagline).font(BirdoTheme.Fonts.bodySmall).fixedSize(),
                              width: nil, size: size)
        guard ([name, tagline] + chips).allSatisfy({ $0.width <= width }) else { return nil }
        let whole = oneLine(parts.whole, card, step: 1, size: size)
        let amount = oneLine(parts.amount, card, step: 1, size: size)
        let period = parts.period.isEmpty ? .zero : oneLine(parts.period, card, step: 1, size: size)

        // Beside the name, the price on one line or its period under it.
        let chipWidths = chips.map(\.width).reduce(0, +)
        let tallestChip = chips.map(\.height).max() ?? 0
        let nameRow = CGSize(width: name.width + chipWidths + 8 * CGFloat(chips.count),
                             height: max(name.height, tallestChip))
        let left = CGSize(width: max(nameRow.width, tagline.width), height: nameRow.height + 3 + tagline.height)
        let stacked = CGSize(width: max(amount.width, period.width), height: amount.height + period.height)
        if !size.isAccessibilitySize {
            let beside: [Candidate] = [("beside", whole), ("beside, period under the amount", stacked)]
            for price in beside where left.width + 24 + price.size.width <= width {
                return (price.name, CGSize(width: width, height: max(left.height, price.size.height)))
            }
        }

        // One per line.
        var lines = [name]
        if !chips.isEmpty {
            let chipRow = CGSize(width: chipWidths + 8 * CGFloat(chips.count - 1), height: tallestChip)
            let chipColumn = CGSize(width: chips.map(\.width).max() ?? 0,
                                    height: chips.map(\.height).reduce(0, +) + 6 * CGFloat(chips.count - 1))
            lines.append(chipRow.width <= width ? chipRow : chipColumn)
        }
        lines.append(tagline)
        if whole.width <= width {
            lines.append(whole)
        } else {
            let drawnAmount = drawn(candidates(parts.amount, card, size: size), in: width).size
            lines.append(CGSize(width: max(drawnAmount.width, period.width),
                                height: drawnAmount.height + period.height))
        }
        return ("one per line", CGSize(width: lines.map(\.width).max() ?? 0,
                                       height: lines.map(\.height).reduce(0, +) + 6 * CGFloat(lines.count - 1)))
    }

    /// The card's top row before MR-2917, kept to show the break: the price
    /// took its width and left the name and chips the rest. `probes` gets the
    /// laid-out size of the name, then of each chip.
    private func oldCardRow(_ plan: CardPlan, _ parts: StorePriceParts, probes: [Box]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(plan.name)
                        .birdoFont(16, weight: .bold)
                        .background(probe(probes[0]))
                    ForEach(Array(plan.chips.enumerated()), id: \.offset) { chip in
                        Text(chip.element)
                            .birdoFont(10, weight: .bold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white.opacity(0.15)))
                            .background(self.probe(probes[chip.offset + 1]))
                    }
                }
                Text(plan.tagline)
                    .font(BirdoTheme.Fonts.bodySmall)
                    .foregroundStyle(Color.white.opacity(0.6))
            }

            Spacer(minLength: 8)

            ViewThatFits(in: .horizontal) {
                Text(parts.whole)
                VStack(alignment: .leading, spacing: 0) {
                    UnbrokenAmount(text: parts.amount, size: 18, weight: .bold, alignment: .leading)
                    if !parts.period.isEmpty {
                        Text(parts.period)
                    }
                }
            }
            .birdoFont(18, weight: .bold)
        }
        .foregroundStyle(Color.white)
    }

    private func probe(_ box: Box) -> some View {
        GeometryReader { proxy -> Color in
            box.size = proxy.size
            return Color.clear
        }
    }

    /// The plan card's top at the default text size (.large) and at the
    /// largest size below the accessibility ones, with the top-of-range
    /// prices. MR-2874: the amount is never broken. MR-2917: neither is the
    /// plan's name or a chip. The header must be exactly the size that only
    /// whole pieces give. The row it replaced is laid out beside it: it must
    /// break a name or a chip at .large, and that break must show in its size,
    /// or this check could not see one.
    func testThePlanCardAtTheDefaultSizeWithTopOfRangePrices() {
        var rows: [(price: String, label: String, before: AnyView, after: AnyView)] = []
        var brokenBefore = 0
        for size: DynamicTypeSize in [.large, .xxxLarge] {
            for entry in TopOfRangePrices.all {
                for plan in cardPlans {
                    for width in cardWidths {
                        let label = "\(entry.name), \(plan.name) \(plan.chips), \(width) pt, \(size)"
                        guard let expected = wholeHeader(plan, entry.parts, width: width, size: size) else {
                            XCTFail("\(label): a name, chip or tagline alone is wider than the card")
                            continue
                        }
                        let new = header(plan, entry.parts)
                        let got = laidOut(new, width: width, size: size)
                        XCTAssertTrue(same(got, expected.size),
                                      "\(label): laid out \(got), expected \(expected.name) \(expected.size)")

                        let probes = (0...plan.chips.count).map { _ in Box() }
                        let old = oldCardRow(plan, entry.parts, probes: probes)
                        let oldSize = laidOut(old, width: width, size: size)
                        var broken: [String] = []
                        if !same(probes[0].size ?? .zero, oneLine(plan.name, nameFont, step: 1, size: size)) {
                            broken.append(plan.name)
                        }
                        for (index, chip) in plan.chips.enumerated()
                        where !same(probes[index + 1].size ?? .zero, chipAlone(chip, size: size)) {
                            broken.append(chip)
                        }
                        if !broken.isEmpty {
                            XCTAssertFalse(same(oldSize, expected.size), "\(label): the check cannot see \(broken) break")
                            brokenBefore += size == .large ? 1 : 0
                        }
                        print("MR-2917 CARD \(label): before, broken \(broken) | now \(expected.name)")
                        if size == .large && !plan.chips.isEmpty {
                            rows.append((entry.name,
                                         "\(entry.name), \(plan.name) \(plan.chips.count), \(Int(width)) pt",
                                         AnyView(old.frame(width: width, alignment: .leading)),
                                         AnyView(new.frame(width: width, alignment: .leading))))
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(brokenBefore, 0, "the old row broke nothing at .large: this test shows nothing")
        // One picture per price. All 24 cards in one picture could not be
        // written as a PNG in Apple CI.
        for entry in TopOfRangePrices.all {
            let cards = rows.filter { $0.price == entry.name }
            keep(VStack(alignment: .leading, spacing: 14) {
                     ForEach(Array(cards.enumerated()), id: \.offset) { row in
                         Text(row.element.label + ": before, then MR-2917")
                             .birdoFont(11, weight: .semibold)
                             .foregroundStyle(Color.white.opacity(0.6))
                         row.element.before
                         row.element.after
                     }
                 }
                 .padding(16)
                 .background(Color.black)
                 .environment(\.dynamicTypeSize, .large),
                 as: "mr2917-plan-card-large-" + entry.name.replacingOccurrences(of: " ", with: "-"))
        }
    }

    /// An everyday price keeps the row as it was, to the point.
    func testAnEverydayPriceKeepsTheCardsRow() {
        let cards: [(plan: CardPlan, price: String)] = [
            (cardPlans[0], "£38/yr"),
            (cardPlans[2], "£99/yr"),
            (("Recon", [], "Test the waters"), "Free"),
        ]
        for (plan, price) in cards {
            let parts = StorePriceParts(label: price)
            let got = laidOut(header(plan, parts), width: phone, size: .large)
            let before = laidOut(oldCardRow(plan, parts, probes: (0...plan.chips.count).map { _ in Box() }),
                                 width: phone, size: .large)
            XCTAssertEqual(wholeHeader(plan, parts, width: phone, size: .large)?.name, "beside", plan.name)
            XCTAssertTrue(same(got, before), "\(plan.name): \(got), before \(before)")
        }
    }

    /// At the accessibility sizes the card is one per line, as before, with
    /// every piece whole wherever the card is wide enough for it alone.
    func testThePlanCardIsOnePerLineAtTheAccessibilitySizes() {
        var checked = 0
        for size: DynamicTypeSize in [.accessibility1, .accessibility3, .accessibility5] {
            for entry in TopOfRangePrices.all {
                for plan in cardPlans {
                    for width in cardWidths {
                        let label = "\(entry.name), \(plan.name) \(plan.chips), \(width) pt, \(size)"
                        guard let expected = wholeHeader(plan, entry.parts, width: width, size: size) else {
                            print("MR-2917 AX \(label): a piece alone is wider than the card")
                            continue
                        }
                        let got = laidOut(header(plan, entry.parts), width: width, size: size)
                        XCTAssertEqual(expected.name, "one per line", label)
                        XCTAssertTrue(same(got, expected.size), "\(label): laid out \(got), expected \(expected.size)")
                        checked += 1
                    }
                }
            }
        }
        XCTAssertGreaterThan(checked, 0, "no card was wide enough: this test shows nothing")
    }

    /// Writes `view` as a PNG: an attachment on the test, and a file in
    /// $MR2874_SHOT_DIR when the run sets it (TEST_RUNNER_MR2874_SHOT_DIR).
    private func keep<V: View>(_ view: V, as name: String) {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.cgImage else { return XCTFail("\(name): not rendered") }
        let data = NSMutableData()
        guard let png = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString,
                                                         1, nil) else {
            return XCTFail("\(name): no PNG encoder")
        }
        CGImageDestinationAddImage(png, image, nil)
        guard CGImageDestinationFinalize(png) else {
            return XCTFail("\(name): PNG not written, \(image.width)x\(image.height) px")
        }
        let attachment = XCTAttachment(data: data as Data, uniformTypeIdentifier: UTType.png.identifier)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["MR2874_SHOT_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name + ".png")
            do {
                try (data as Data).write(to: url)
                print("MR-2874 SHOT \(url.path) \(image.width)x\(image.height)")
            } catch {
                XCTFail("\(name): \(error)")
            }
        }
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

    /// Whitespace runs as one space, so a pin reads the code, not its layout.
    private func flat(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func testBothPricesDrawTheirAmountAsOneToken() throws {
        let file = try source("iosApp/Views/Components/PrimaryButton.swift")
        guard let start = file.range(of: "struct PricedTitle: View {"),
              let end = file.range(of: "struct PressScaleButtonStyle") else {
            return XCTFail("PricedTitle not found")
        }
        let priced = String(file[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(priced.contains("UnbrokenAmount(text: price.amount, size: size, weight: weight)"), priced)
        XCTAssertFalse(priced.contains("Text(price.amount)"), "the button's amount is a plain Text again")
        XCTAssertFalse(priced.contains(".lineLimit("), "a price must never be cut (App Review 3.1.2)")
        XCTAssertFalse(priced.contains(".minimumScaleFactor("), "an amount changes size only as a whole, in steps")
        // Review of #718 (NIT): the button names both halves of its font.
        XCTAssertTrue(file.contains("PricedTitle(title: title, price: price, size: fontSize, weight: .semibold)"),
                      "the amount's steps must follow the button's own font, its size and its weight")

        let header = try source("iosApp/Views/Components/PlanCardHeader.swift")
        XCTAssertTrue(header.contains("UnbrokenAmount(text: parts.amount, size: 18, weight: .bold, alignment: .leading)"))
        XCTAssertFalse(header.contains("Text(parts.amount)"), "the plan card's amount is a plain Text again")
    }

    /// The paywall draws its cards' tops with the view tested here, and with
    /// the names, chips and taglines the tests use.
    func testThePaywallDrawsThePlanCardHeader() throws {
        let plans = flat(try source("iosApp/Views/SubscriptionView.swift"))
        let pieces = [
            "PlanCardHeader(name: plan.name, chips: planChips(plan, accent: accent, isCurrent: isCurrent), "
                + "tagline: plan.tagline, parts: priceParts(for: plan, product: product),",
            "if plan.isPopular { chips.append(.init(text: \"POPULAR\", color: accent)) }",
            "if isCurrent { chips.append(.init(text: \"CURRENT\", color: BirdoTheme.green)) }",
            "name: \"Recon\", tagline: \"Test the waters\",",
            "name: \"Operative\", tagline: \"Most popular\",",
            "name: \"Sovereign\", tagline: \"Full control\",",
        ]
        for piece in pieces {
            XCTAssertTrue(plans.contains(piece), "SubscriptionView no longer has: \(piece)")
        }
        XCTAssertFalse(plans.contains("Text(plan.tagline)"), "a second copy of the card's top is back")
    }
}
