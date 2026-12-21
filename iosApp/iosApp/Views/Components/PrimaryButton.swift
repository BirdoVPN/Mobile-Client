import SwiftUI

/// The app-wide button. Default (`.primary`) is the auth CTA: solid white
/// fill, black text, min height 52pt, radius 12, with loading-spinner and
/// disabled states. Variants mirror Android's BirdoButton set.
/// Spec: spec-auth-flow.md §1 (primary submit style),
/// spec-home-servers-consent.md §8 / spec-secondary-screens.md §0.3 (variants).
struct PrimaryButton: View {
    enum Variant {
        /// Solid white, black content (auth submit, "View plans").
        case primary
        /// Deep emerald gradient (0x047857 → 0x064E3B), white content
        /// (consent accept, "Add rule") — the green-budget brand fill.
        case brand
        /// 6%-white glass fill + glass-stroke border, white content.
        case secondary
        /// 12%-red fill, red content (destructive confirms).
        case danger
        /// Transparent, 80%-white content.
        case ghost
    }

    let title: String
    /// The price a purchase button names after its title (MR-2430). Kept
    /// apart from `title` so `PricedTitle` can move it to its own line.
    var price: StorePriceParts?
    var loadingTitle: String?
    var variant: Variant
    var icon: String?
    var isLoading: Bool
    var isEnabled: Bool
    var height: CGFloat
    var fontSize: CGFloat
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(_ title: String,
         price: StorePriceParts? = nil,
         loadingTitle: String? = nil,
         variant: Variant = .primary,
         icon: String? = nil,
         isLoading: Bool = false,
         isEnabled: Bool = true,
         height: CGFloat = 52,
         fontSize: CGFloat = 14,
         action: @escaping () -> Void) {
        self.title = title
        self.price = price
        self.loadingTitle = loadingTitle
        self.variant = variant
        self.icon = icon
        self.isLoading = isLoading
        self.isEnabled = isEnabled
        self.height = height
        self.fontSize = fontSize
        self.action = action
    }

    private var active: Bool { isEnabled && !isLoading }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if isLoading {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(contentColor)
                        .scaleEffect(0.8)
                } else if let icon {
                    Image(systemName: icon)
                        .birdoFont(18, weight: .semibold)
                }
                if !isLoading, let price {
                    PricedTitle(title: title, price: price, size: fontSize, weight: .semibold)
                        .birdoFont(fontSize, weight: .semibold)
                } else {
                    Text(isLoading ? (loadingTitle ?? title) : title)
                        .birdoFont(fontSize, weight: .semibold)
                        // MR-2486: at the accessibility sizes a long title
                        // takes a third line ("Create a new anonymous
                        // account" on an iPhone SE) instead of being cut.
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .minimumScaleFactor(0.85)
                        .multilineTextAlignment(.center)
                }
            }
            .foregroundStyle(active ? contentColor : BirdoTheme.white40)
            // MR-3102: where the text decides the height, at the large sizes,
            // it stood 2 pt from the edge. At the default size `height` decides.
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: height)
            .background(
                RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                    .fill(active ? fillStyle : AnyShapeStyle(BirdoTheme.white10))
            )
            .overlay(borderOverlay)
        }
        .buttonStyle(PressScaleButtonStyle())
        .disabled(!active)
        // One element, read in full: the price and its period included.
        .accessibilityLabel(spokenLabel)
    }

    private var spokenLabel: String {
        if isLoading { return loadingTitle ?? title }
        return price.map { PricedTitle.oneLine(title, $0) } ?? title
    }

    private var contentColor: Color {
        switch variant {
        case .primary:   return .black
        case .brand:     return .white
        case .secondary: return .white
        case .danger:    return BirdoTheme.red
        case .ghost:     return BirdoTheme.white80
        }
    }

    private var fillStyle: AnyShapeStyle {
        switch variant {
        case .primary:   return AnyShapeStyle(Color.white)
        case .brand:     return AnyShapeStyle(BirdoTheme.Gradients.primary)
        case .secondary: return AnyShapeStyle(BirdoTheme.glassStrong)
        case .danger:    return AnyShapeStyle(BirdoTheme.red.opacity(0.12))
        case .ghost:     return AnyShapeStyle(Color.clear)
        }
    }

    @ViewBuilder
    private var borderOverlay: some View {
        if case .secondary = variant {
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                .strokeBorder(BirdoTheme.Gradients.glassStroke, lineWidth: 1)
        }
    }
}

/// A purchase button's title and price (MR-2430). On one line when it fits,
/// "Subscribe · £38/yr" as before; otherwise the price takes its own line
/// under the title, and if it is still too wide the period ("/yr") goes under
/// the amount, as in the plan card's price (MR-2383). No lineLimit and no
/// scaling: as one Text under the button's two-line limit, a long localised
/// price lost its period at AX5, and a price without its period is unclear
/// pricing (App Review 3.1.2). The amount is one token (`UnbrokenAmount`,
/// MR-2874). `size` and `weight` are the button's font, which the rest of
/// the label takes from the button.
struct PricedTitle: View {
    let title: String
    let price: StorePriceParts
    var size: CGFloat = 14
    var weight: Font.Weight = .semibold

    /// The one-line form, which is also what VoiceOver reads.
    static func oneLine(_ title: String, _ price: StorePriceParts) -> String {
        "\(title) · \(price.whole)"
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(Self.oneLine(title, price))
            VStack(spacing: 0) {
                Text(title)
                ViewThatFits(in: .horizontal) {
                    Text(price.whole)
                    VStack(spacing: 0) {
                        UnbrokenAmount(text: price.amount, size: size, weight: weight)
                        if !price.period.isEmpty {
                            Text(price.period)
                        }
                    }
                }
            }
        }
        .multilineTextAlignment(.center)
    }
}

/// A price's amount, never broken inside the number (MR-2874). A long
/// amount with no ordinary space ("₫1.234.567.890.123", or digits grouped
/// with no-break spaces) is one word, and a Text wraps a word wider than its
/// line between two of its characters. Here the amount is never wrapped.
/// The first of these that fits is drawn:
/// 1. the whole amount on one line at full size;
/// 2. at full size, one line per part split at an ordinary space only, so
///    "CHF 1,099.00" is "CHF" over "1,099.00" as #647 drew it;
/// 3. the whole amount on one line, one step smaller each time (`steps`).
/// Never cut, no lineLimit, and no scale factor that could shrink part of a
/// price: the amount changes size only as a whole. At the last step an AX5
/// amount is about the default text size. `size` is the size at the default
/// category; every step follows its Dynamic Type curve.
struct UnbrokenAmount: View {
    let text: String
    let size: CGFloat
    let weight: Font.Weight
    var alignment: HorizontalAlignment = .center

    /// The sizes the amount may take, as fractions of `size`, largest first.
    /// The body draws one candidate per step: keep the two in step.
    static let steps: [CGFloat] = [1, 0.85, 0.7, 0.55, 0.4, 0.3]

    /// The amount's parts between ordinary spaces (U+0020). A no-break space
    /// (U+00A0, U+202F) holds a number together, so it never splits one.
    static func tokens(_ text: String) -> [String] {
        text.split(separator: " ").map(String.init)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(text, at: Self.steps[0])
            VStack(alignment: alignment, spacing: 0) {
                ForEach(Array(Self.tokens(text).enumerated()), id: \.offset) { part in
                    line(part.element, at: Self.steps[0])
                }
            }
            line(text, at: Self.steps[1])
            line(text, at: Self.steps[2])
            line(text, at: Self.steps[3])
            line(text, at: Self.steps[4])
            line(text, at: Self.steps[5])
        }
    }

    /// `text` on one line, never wrapped, at `step` of `size`.
    private func line(_ text: String, at step: CGFloat) -> some View {
        Text(text)
            .birdoFont(size * step, weight: weight,
                       relativeTo: BirdoFontToken.nearestTextStyle(for: size))
            .fixedSize(horizontal: true, vertical: false)
    }
}

/// Press feedback: scale to 0.97 over 120ms with the standard curve
/// (desktop's hover-lift has no iOS equivalent).
struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(BirdoTheme.Motion.easeStandard(0.12), value: configuration.isPressed)
    }
}
