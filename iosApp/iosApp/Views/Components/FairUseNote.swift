import SwiftUI

/// The fair-use note under an "unlimited data" claim, in small text. A tap
/// opens the Terms. SwiftUI, BirdoTheme and FairUse only, so FairUseTests can
/// lay it out.
struct FairUseNote: View {
    /// The account's own device limit.
    let devices: Int
    var alignment: TextAlignment = .leading

    var body: some View {
        Link(destination: FairUse.termsURL) {
            Text(FairUse.sentence(devices: devices))
                .birdoFont(11)
                .foregroundStyle(BirdoTheme.onSurfaceMuted)
                .multilineTextAlignment(alignment)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
