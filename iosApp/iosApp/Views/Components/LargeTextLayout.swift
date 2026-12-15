import SwiftUI

// MR-2486: no text is cut or broken inside a word at the accessibility text
// sizes. Below those sizes the screens look as before. SwiftUI only, so
// LargeTextLayoutTests can lay these out.

/// A title or a name. At the accessibility sizes several words wrap between
/// words, with no line limit. A single word has nowhere to wrap, so it stays
/// on one line and shrinks until it fits ("Acknowledgements" on an iPhone SE).
struct WholeWordText: View {
    let text: String
    /// The line limit below the accessibility sizes.
    let lines: Int?

    /// How far a single word may shrink. The title of the Acknowledgements
    /// screen needs a little over half its size at AX5 on a 320 pt screen.
    static let smallest: CGFloat = 0.4

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(_ text: String, lines: Int? = nil) {
        self.text = text
        self.lines = lines
    }

    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let oneWord = !text.contains(" ")
        Text(text)
            .lineLimit(large ? (oneWord ? 1 : nil) : lines)
            .minimumScaleFactor(large && oneWord ? Self.smallest : 1)
    }
}

/// A card's row: icon, words, control. Each is one view. Side by side, as
/// before, below the accessibility sizes. At those sizes the words get the
/// whole width, under the icon and the control (`StackedRowLayout`): beside
/// them they had about half the card, too little for "Protection".
struct IconRow<Icon: View, Words: View, Control: View>: View {
    /// Between the pieces, side by side.
    var spacing: CGFloat = 12
    /// The smallest extra gap before the control, side by side. Nil when the
    /// words take all the room themselves.
    var minGap: CGFloat?
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let words: () -> Words
    @ViewBuilder let control: () -> Control

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            StackedRowLayout {
                icon()
                words()
                control()
            }
        } else {
            HStack(spacing: spacing) {
                icon()
                words()
                if let minGap {
                    Spacer(minLength: minGap)
                }
                control()
            }
        }
    }
}

/// Icon and control at the two ends of the first line, the words under them
/// across the whole width. A Layout, not stacks, so the three keep their
/// order in the view tree and VoiceOver still reads the words before the
/// control.
struct StackedRowLayout: Layout {
    static let lineGap: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let icon = subviews[0].sizeThatFits(.unspecified)
        let control = subviews[2].sizeThatFits(.unspecified)
        var width = proposal.width ?? .infinity
        if !width.isFinite {
            width = max(subviews[1].sizeThatFits(.unspecified).width, icon.width + Self.lineGap + control.width)
        }
        let words = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: width, height: max(icon.height, control.height) + Self.lineGap + words.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let first = max(subviews[0].sizeThatFits(.unspecified).height, subviews[2].sizeThatFits(.unspecified).height)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + first / 2),
                          anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + first + Self.lineGap),
                          anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.minY + first / 2),
                          anchor: .trailing, proposal: .unspecified)
    }
}

/// Short links side by side while each fits on one line, otherwise one under
/// the other (from the largest ordinary sizes on). Side by side at AX5 each
/// had a third of the screen, and "subscription" broke into three pieces.
struct FootnoteLinks<Links: View>: View {
    @ViewBuilder let links: () -> Links

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { links() }
            VStack(alignment: .leading, spacing: 14) { links() }
        }
    }
}
