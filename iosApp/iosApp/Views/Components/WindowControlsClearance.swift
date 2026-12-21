import SwiftUI

extension View {
    /// MR-3213: keeps a top bar's row clear of the window buttons of a free
    /// iPad window. Only where the row overlaps them does it move; elsewhere
    /// (iPhone, full screen, a centred column) it stays where it was.
    ///
    /// Goes on the row itself, before `.adaptiveColumn()` where the row has
    /// one: the bar's background and hairline keep reaching the window's edges.
    func windowControlsClearance() -> some View { modifier(WindowControlsClearance()) }

    /// MR-3213: the same clearance for a row inside a ScrollView, by a corner
    /// read outside it (`readsWindowCorner(into:)`): there the row's own
    /// container has no corner insets, so `windowControlsClearance()` cannot
    /// move it. Pads the row's leading and trailing edges by the corner.
    func windowControlsClearance(_ corner: WindowCorner) -> some View {
        padding(.leading, corner.leading).padding(.trailing, corner.trailing)
    }

    /// MR-3213: reads, into `corner`, how far the window buttons reach into
    /// this view's top corners. Goes on the view that holds a ScrollView, not
    /// on anything inside it.
    func readsWindowCorner(into corner: Binding<WindowCorner>) -> some View {
        modifier(WindowCornerReader(corner: corner))
    }
}

/// The width of the window buttons' overlap with a view's top corners: zero
/// where nothing overlaps the view (iPhone, full screen, before iOS 26).
///
/// Inside a ScrollView the container's corner insets are zero. The r2 probe
/// measured it on iPadOS 26.5 in a 375x486 window at an accessibility text
/// size, where Home puts its whole stack in a ScrollView: every row of the top
/// bar read zero, and the view that holds the ScrollView read 66x43 at the top
/// leading corner. So the corner is read outside the ScrollView, and the row
/// that stands in it is padded by it.
struct WindowCorner: Equatable, Sendable {
    var leading: CGFloat = 0
    var trailing: CGFloat = 0
}

/// The system navigation bar moves out of the way of the window buttons by
/// itself. Our top bars are our own rows (the system bars are hidden on
/// purpose), so nothing moved them: in a narrow free window the buttons lay
/// over Back, the Multi-Hop chip and the titles.
///
/// `containerCornerOffset` moves the row off the corner insets of its
/// container, which include the window buttons. They are zero where nothing
/// overlaps the row. `sizeToFit` makes the row narrower by the same amount, so
/// its trailing button stays inside the window. `.horizontal` also covers a
/// right-to-left layout.
private struct WindowControlsClearance: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            content.containerCornerOffset(.horizontal, sizeToFit: true)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// `containerCornerInsets` of the view it is on, the top two corners, on iOS 26
/// only. The row it is read for stands at the top of the ScrollView, so the
/// top corners are the ones it can meet.
private struct WindowCornerReader: ViewModifier {
    @Binding var corner: WindowCorner

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            content.onGeometryChange(for: WindowCorner.self) { proxy in
                let insets = proxy.containerCornerInsets
                return WindowCorner(leading: insets.topLeading.width, trailing: insets.topTrailing.width)
            } action: { newValue in
                corner = newValue
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}
