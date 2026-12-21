import SwiftUI

/// The top of a paywall plan card: the plan's name, its chips and tagline, and
/// its price. SwiftUI, BirdoTheme and StoreCatalog only, so UnbrokenAmountTests
/// lays out this view itself, not a copy.
///
/// MR-2917: the price used to take the width it needed and leave the name and
/// chips the rest, so beside a long price SwiftUI broke them inside a word
/// ("Operativ/e", "POPUL/AR"). Now the price sits beside them only when all of
/// it fits; otherwise everything takes its own line, as at the accessibility
/// sizes.
struct PlanCardHeader: View {
    struct Chip: Identifiable {
        let text: String
        let color: Color

        var id: String { text }
    }

    let name: String
    let chips: [Chip]
    let tagline: String
    let parts: StorePriceParts
    let priceColor: Color

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            onePerLine
        } else {
            ViewThatFits(in: .horizontal) {
                row(Text(parts.whole))
                row(stackedPrice)
                onePerLine
            }
        }
    }

    // MARK: - Layouts

    /// The price beside the name. Both sides are fixed at the width
    /// ViewThatFits measured, so neither can be squeezed into the other.
    private func row<Price: View>(_ price: Price) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    nameText
                    chipViews
                }
                taglineText
            }
            .fixedSize()

            Spacer(minLength: 8)

            styled(price)
                .fixedSize()
        }
    }

    /// One per line. The chips go under each other if they do not fit side by
    /// side.
    private var onePerLine: some View {
        VStack(alignment: .leading, spacing: 6) {
            nameText
            if !chips.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { chipViews }
                    VStack(alignment: .leading, spacing: 6) { chipViews }
                }
            }
            taglineText
            styled(ViewThatFits(in: .horizontal) {
                Text(parts.whole)
                stackedPrice
            })
        }
    }

    // MARK: - Pieces

    private var nameText: some View {
        Text(name)
            .birdoFont(16, weight: .bold)
            .foregroundStyle(BirdoTheme.onSurface)
    }

    private var taglineText: some View {
        Text(tagline)
            .font(BirdoTheme.Fonts.bodySmall)
            .foregroundStyle(BirdoTheme.white60)
    }

    private var chipViews: some View {
        ForEach(chips) { chip in
            Text(chip.text)
                .birdoFont(10, weight: .bold)
                .foregroundStyle(chip.color)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(chip.color.opacity(0.15))
                )
        }
    }

    /// MR-2383 review (L2): the period ("/yr") on its own line under the
    /// amount, when the price does not fit on one. Never cut, never broken
    /// mid-word and no lineLimit: a truncated period reads as unclear pricing
    /// (App Review 3.1.2). MR-2874: the amount is one token, never broken
    /// inside the number; if it is too wide it gets smaller as a whole
    /// (UnbrokenAmount).
    private var stackedPrice: some View {
        VStack(alignment: .leading, spacing: 0) {
            UnbrokenAmount(text: parts.amount, size: 18, weight: .bold, alignment: .leading)
            if !parts.period.isEmpty {
                Text(parts.period)
            }
        }
    }

    private func styled<Price: View>(_ price: Price) -> some View {
        price
            .birdoFont(18, weight: .bold)
            .foregroundStyle(priceColor)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(parts.whole)
    }
}
