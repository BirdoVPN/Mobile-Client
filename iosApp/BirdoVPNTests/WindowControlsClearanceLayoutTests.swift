import XCTest
import SwiftUI

/// MR-3213: where no window buttons are near the row (an iPhone, the iPad's
/// full screen, and this bundle, which lays views out with no window around
/// them) the container has no corner insets, and `windowControlsClearance()`
/// must change nothing: a top bar's row lays out as it did without it. This
/// shows that iPhones keep their top bars; the free iPad window itself only
/// the Mac job's pictures can show. WindowControlsClearanceTests reads where
/// the modifier is used.
///
/// The row that scrolls (Home's name row at the accessibility sizes) is
/// padded by a corner read outside its ScrollView instead: with no corner it
/// too lays out as before, and with one it moves by exactly the corner.
@MainActor
final class WindowControlsClearanceLayoutTests: XCTestCase {

    /// An iPhone SE with Display Zoom, an iPhone SE, and the two wide iPad
    /// windows of the MR-2242 pictures; each with the row full width and in
    /// the 640 pt column of Settings.
    func testWithoutWindowButtonsARowLaysOutAsBefore() {
        for width: CGFloat in [320, 375, 678, 981] {
            for column in [false, true] {
                let before = frames(.plain, column: column, width: width)
                let now = frames(.offset, column: column, width: width)
                let label = "\(width) pt, \(column ? "in the column" : "full width")"
                XCTAssertEqual(before.count, ProbeBar.parts.count, "\(label): not laid out without the clearance")
                XCTAssertEqual(now.count, ProbeBar.parts.count, "\(label): not laid out with the clearance")
                XCTAssertEqual(now, before, label)
                // The probe measures what it should: Back 12 pt in from the row's column.
                let edge = column ? max(0, (width - ProbeBar.columnWidth) / 2) : 0
                XCTAssertEqual(before["back"]?.minX ?? -1, edge + 12, accuracy: 0.5, label)
            }
        }
    }

    /// With a zero corner the padded row lays out as before. With the 66 pt
    /// the r2 probe read at the top leading corner of a 375x486 window, Back
    /// moves in by exactly 66 pt and the trailing button stays where it was,
    /// inside the row: the title gives up the room.
    func testARowPaddedByAWindowCornerMovesByItAlone() {
        for width: CGFloat in [320, 375, 678, 981] {
            let before = frames(.plain, column: false, width: width)
            let zero = frames(.corner(WindowCorner()), column: false, width: width)
            let probe = frames(.corner(WindowCorner(leading: 66)), column: false, width: width)
            let label = "\(width) pt"
            XCTAssertEqual(before.count, ProbeBar.parts.count, "\(label): not laid out without the clearance")
            XCTAssertEqual(zero.count, ProbeBar.parts.count, "\(label): not laid out with a zero corner")
            XCTAssertEqual(probe.count, ProbeBar.parts.count, "\(label): not laid out with the probe's corner")
            XCTAssertEqual(zero, before, "\(label), zero corner")
            XCTAssertEqual(probe["back"]?.minX ?? -1, (before["back"]?.minX ?? -100) + 66, accuracy: 0.5, label)
            XCTAssertEqual(probe["trailing"]?.maxX ?? -1, before["trailing"]?.maxX ?? -100, accuracy: 0.5, label)
            XCTAssertLessThanOrEqual(probe["trailing"]?.maxX ?? .infinity, (probe["row"]?.maxX ?? -1) + 0.5, label)
        }
    }

    /// Each part's frame in the bar, when the bar is laid out `width` wide.
    private func frames(_ clearance: Clearance, column: Bool, width: CGFloat) -> [String: CGRect] {
        let box = FrameBox()
        let bar = ProbeBar(clearance: clearance, column: column, box: box)
            .frame(width: width, height: 120, alignment: .top)
        _ = ImageRenderer(content: bar).cgImage
        return box.frames
    }
}

/// How the probe's row keeps clear of the window buttons.
private enum Clearance {
    /// Not at all: the row as it was.
    case plain
    /// `.windowControlsClearance()`.
    case offset
    /// `.windowControlsClearance(corner)`.
    case corner(WindowCorner)
}

private final class FrameBox {
    var frames: [String: CGRect] = [:]
}

/// A top bar built as the screens build theirs: Back, a title and a trailing
/// button in a row with their padding and minimum height, then the hairline.
@MainActor
private struct ProbeBar: View {
    static let parts = ["row", "back", "trailing"]
    /// `.adaptiveColumn()`'s width; AdaptiveColumn.swift is not in this bundle.
    static let columnWidth: CGFloat = 640
    private static let space = "bar"

    let clearance: Clearance
    let column: Bool
    let box: FrameBox

    var body: some View {
        VStack(spacing: 0) {
            placed
            Rectangle().frame(height: 1)
        }
        .coordinateSpace(.named(Self.space))
    }

    /// The row as each screen places it; the clearance before the column.
    @ViewBuilder
    private var placed: some View {
        if column {
            cleared.frame(maxWidth: Self.columnWidth).frame(maxWidth: .infinity)
        } else {
            cleared
        }
    }

    @ViewBuilder
    private var cleared: some View {
        switch clearance {
        case .plain:
            row
        case .offset:
            row.windowControlsClearance()
        case .corner(let corner):
            row.windowControlsClearance(corner)
        }
    }

    private var row: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 48, height: 48).background(reader("back"))
            Text("Acknowledgements").lineLimit(1)
            Spacer(minLength: 0)
            Color.clear.frame(width: 48, height: 48).background(reader("trailing"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 56)
        .background(reader("row"))
    }

    /// Writes the frame it is given, in the bar's space, into the box.
    private func reader(_ part: String) -> some View {
        GeometryReader { proxy -> Color in
            box.frames[part] = proxy.frame(in: .named(Self.space))
            return Color.clear
        }
    }
}
