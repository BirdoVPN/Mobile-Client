import SwiftUI

/// A changed setting is saved, and the running VPN does not use it yet
/// (`VpnViewModel.settingsNote`). Not an error: the VPN is up, on the route it
/// had. ContentView speaks the sentence, once: every tab that shows this banner
/// stays mounted, and each of them would say it.
struct SettingsNoteBanner: View {
    let note: String

    init(_ note: String) {
        self.note = note
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock")
                .birdoFont(18)
                .accessibilityHidden(true)
            Text(note)
                .birdoFont(13)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(BirdoTheme.accentSoft)
        .padding(14)
        // Opaque: on the settings screens the rows scroll under it.
        .background(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                .fill(BirdoTheme.surfaceElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                .strokeBorder(BirdoTheme.accentA(0.3), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings_note")
    }
}

extension View {
    /// The note at the bottom of a screen with settings. An inset and not an
    /// overlay: it can stand for the whole session and must not cover a row.
    func settingsNote(_ note: String?) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            if let note {
                SettingsNoteBanner(note)
                    .padding(.horizontal, BirdoTheme.Spacing.screenH)
                    .padding(.vertical, 8)
                    .adaptiveColumn()
            }
        }
    }
}
