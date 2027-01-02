import SwiftUI

/// VPN Settings (pushed from Settings) — Android VpnSettingsScreen parity
/// (spec-secondary-screens §2) with the platform deltas:
///   - NO Stealth Mode row: iOS has no Xray transport, so the toggle is
///     omitted entirely (platform-constraints §3.7) — not shown locked.
///   - Kill Switch, Quantum Protection, Custom DNS Servers and Port
///     Forwarding are NOT here: they were promoted to the Settings root, so
///     what is left is the WireGuard transport shape. The kill-switch
///     confirm-before-disable dialog moved with its toggle.
///   - The WireGuard port is not a choice (LIVE-PORT53, Android parity): the
///     relays accept WireGuard on 51820 only, so the "53" preset and a custom
///     port never connected and "51820" was the same as Automatic. The card
///     says so instead of offering controls that only break the connection.
///   - Apply-on-change (§0.6): the BirdoShield and Local Network Sharing
///     flips blip via the ViewModel's 1200 ms debounce; field edits (MTU) persist
///     immediately but re-apply ONCE on screen exit via
///     `commitPendingReapply()` in `.onDisappear`.
///
/// Pushed-screen contract: opaque black base + own PixelCanvasView (the
/// app-root canvas is covered by pushed content). T1: no nested
/// NavigationView — the outer NavigationStack owns the push; the system bar
/// is hidden in favor of the Android-style glass top bar with a back chip.
@MainActor
struct VpnSettingsView: View {
    @EnvironmentObject var settingsVM: SettingsViewModel
    @EnvironmentObject var vpnVM: VpnViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var mtuText = ""
    @State private var didSyncFromStore = false

    var body: some View {
        ZStack {
            BirdoTheme.black.ignoresSafeArea()
            PixelCanvasView()

            VStack(spacing: 0) {
                topBar

                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        SectionHeader("Network")
                        // BirdoShield (D18): per-device DNS filtering, OFF by
                        // default and on every plan. Android carries it under
                        // Security next to Stealth; iOS has no Stealth row (see
                        // the header note), so it leads the Network section. The
                        // flag only rides the connect body, and a flip while
                        // connected takes the same 1200 ms debounced reapply
                        // blip as Local Network Sharing. No description of what
                        // it does (owner 2026-11-07); only why it cannot act.
                        // HIDDEN when the FLEET gate is off (owner 2026-11-13):
                        // there is nothing for the user to buy or change, and a
                        // "not available" row advertises a feature the account
                        // cannot use. Their stored preference is untouched and
                        // the row returns on its own when the gate does.
                        // Twin of Android's `birdoShieldRowState`.
                        // A gate the server flips while connected does not
                        // re-dial (owner 2026-11-20, MR-2373): the row says the
                        // change applies when the user next connects. Turned
                        // OFF, the row reads OFF and greyed with that note
                        // until the session ends (owner 2026-11-25, L1
                        // 2026-12-02). Custom DNS replaces the filtering
                        // resolver, so it gets no note (review L3).
                        let shield = BirdoShieldGate.row(
                            preference: settingsVM.dnsFilteringEnabled,
                            available: settingsVM.dnsFilteringAvailable,
                            customDns: settingsVM.customDnsEnabled,
                            sessionGate: vpnVM.isConnected ? vpnVM.sessionShieldGate : nil
                        )
                        if shield.isVisible {
                            VpnToggleRow(icon: "shield.fill",
                                         iconColor: shield.isEnabled
                                             ? BirdoTheme.green : BirdoTheme.onSurfaceFaint,
                                         title: "BirdoShield",
                                         description: shield.appliesWhenNextConnected
                                             ? BirdoShieldGate.nextConnectNotice : nil,
                                         isOn: $settingsVM.dnsFilteringEnabled,
                                         isEnabled: shield.isEnabled,
                                         displayOn: shield.isOn)
                        }
                        VpnToggleRow(icon: "network", iconColor: BirdoTheme.blue,
                                     title: "Local Network Sharing",
                                     // A warning, so it stays (owner 2026-11-07).
                                     description: KillSwitchLimits.localNetworkSharingNote,
                                     isOn: $settingsVM.localNetworkSharing)

                        SectionHeader("WireGuard")
                        portCard
                        mtuCard
                        infoNote

                        Spacer().frame(height: 32)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .adaptiveColumn()
                }
                .settingsNote(vpnVM.settingsNote)
            }
        }
        .overlay(alignment: .bottom) { reapplyToast }
        .navigationBarBackButtonHidden(true)
        // Android parity: sub-screens hide the bottom tab bar too.
        .modifier(HideNavigationAndTabBar())
        .onAppear { syncFromStore() }
        // The fleet gate is public and cheap (ETag + CDN), so it is refreshed
        // every time this screen opens rather than cached for the session: the
        // one screen that renders it is the one place it has to be current.
        .task { await settingsVM.refreshClientConfig() }
        .onDisappear {
            // §0.6 path 3: one blip with the FINAL field values (MTU).
            settingsVM.commitPendingReapply()
        }
    }

    // MARK: - Top bar (Android BirdoTopBar with back chip)

    private var topBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    dismiss()
                } label: {
                    ZStack {
                        Circle()
                            .fill(BirdoTheme.white05)
                            .frame(width: 40, height: 40)
                        Image(systemName: "chevron.left")
                            .birdoFont(17, weight: .semibold, max: 24)
                            .foregroundStyle(BirdoTheme.onSurface)
                    }
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleButtonStyle())
                .accessibilityLabel("Back")

                Text("VPN Settings")
                    .birdoFont(17, weight: .semibold)
                    .foregroundStyle(BirdoTheme.onSurface)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minHeight: 56)
            // MR-3213: Back clear of the iPad's window buttons; before the
            // column, where the row still reaches their corner.
            .windowControlsClearance()
            .adaptiveColumn()

            Rectangle()
                .fill(BirdoTheme.hairlineSoft)
                .frame(height: 1)
        }
        .background(BirdoTheme.glassStrong.ignoresSafeArea(edges: .top))
    }

    // MARK: - WireGuard port (LIVE-PORT53)

    /// Not a choice: the relays accept WireGuard on 51820 only (fleet check
    /// 2026-10-01), so the "53" preset and a custom port could never connect,
    /// and "51820" was the same as Automatic. The card states the port the
    /// app dials instead of offering controls that only break the connection.
    /// Twin of Android's `vpn_settings_port_fixed` row.
    private var portCard: some View {
        BirdoCard(cornerRadius: 14) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "wifi.router")
                    .birdoFont(20, max: 24)
                    .foregroundStyle(BirdoTheme.green)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("WireGuard Port")
                        .font(BirdoTheme.Fonts.titleSmall)
                        .foregroundStyle(BirdoTheme.onSurface)
                    Text("Automatic")
                        .font(BirdoTheme.Fonts.bodyMedium)
                        .foregroundStyle(Color.white.opacity(0.85))
                    Text("BirdoVPN servers accept WireGuard on port 51820 only, so there is no port to choose.")
                        .font(BirdoTheme.Fonts.bodySmall)
                        .foregroundStyle(BirdoTheme.onSurfaceMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: - WireGuard MTU

    private var mtuCard: some View {
        BirdoCard(cornerRadius: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 14) {
                    Image(systemName: "slider.horizontal.3")
                        .birdoFont(20, max: 24)
                        .foregroundStyle(BirdoTheme.yellow)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    Text("WireGuard MTU")
                        .font(BirdoTheme.Fonts.titleSmall)
                        .foregroundStyle(BirdoTheme.onSurface)
                }

                mtuAutoRow

                if settingsVM.wireGuardMtu != 0 {
                    BirdoTextField(placeholder: "e.g. 1420",
                                   text: $mtuText,
                                   supportingText: "Valid range: 1280-1500",
                                   keyboardType: .numberPad)
                        .onChange(of: mtuText) { _, newValue in
                            let filtered = String(newValue.filter(\.isNumber).prefix(4))
                            if filtered != newValue { mtuText = filtered }
                            // The ViewModel clamps to 1280–1500 on persist; 0
                            // is the "Automatic" sentinel and is never written
                            // from here (an empty field keeps the last value).
                            if let value = Int32(filtered), value > 0 {
                                settingsVM.wireGuardMtu = value
                            }
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var mtuAutoRow: some View {
        let isAuto = settingsVM.wireGuardMtu == 0
        return Button {
            withAnimation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.quick)) {
                if isAuto {
                    // Unchecking reveals the field pre-seeded with Android's
                    // starting value.
                    settingsVM.wireGuardMtu = 1420
                    mtuText = "1420"
                } else {
                    settingsVM.wireGuardMtu = 0
                }
            }
        } label: {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(isAuto ? BirdoTheme.accent : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(isAuto ? BirdoTheme.accent : BirdoTheme.white40, lineWidth: 2)
                    )
                    .overlay {
                        if isAuto {
                            Image(systemName: "checkmark")
                                .birdoFont(12, weight: .bold, max: 14)
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 20, height: 20)
                Text("Automatic (server default)")
                    .font(BirdoTheme.Fonts.bodyMedium)
                    .foregroundStyle(Color.white.opacity(0.85))
                Spacer(minLength: 0)
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Automatic (server default)")
        .accessibilityValue(isAuto ? "On" : "Off")
        .accessibilityAddTraits(.isButton)
    }

    // MARK: - Info note (MR-1072: not "still protected", because a changed Local
    // Network Sharing restarts the VPN with a gap; and not "when you leave this
    // screen", because a switch applies right after the tap)

    private var infoNote: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle")
                .birdoFont(16)
                .foregroundStyle(BirdoTheme.onSurfaceFaint)
                .accessibilityHidden(true)
            Text("If you're connected, the VPN reconnects for a moment to apply changes")
                .font(BirdoTheme.Fonts.bodySmall)
                .foregroundStyle(BirdoTheme.onSurfaceMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(BirdoTheme.surfaceRaised)
        )
        .padding(.top, 4)
    }

    // MARK: - Reapply blip toast

    private var reapplyToast: some View {
        ZStack {
            if vpnVM.isReapplyingSettings {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(BirdoTheme.onSurface)
                    Text("Applying settings — reconnecting…")
                        .birdoFont(13, weight: .medium)
                        .foregroundStyle(BirdoTheme.onSurface)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(BirdoTheme.surfaceElevated)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(BirdoTheme.hairlineSoft, lineWidth: 1)
                )
                .padding(.bottom, 24)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .accessibilityElement(children: .combine)
            }
        }
        .animation(BirdoTheme.Motion.decel(BirdoTheme.Motion.standard),
                   value: vpnVM.isReapplyingSettings)
    }

    // MARK: - One-time local-state sync

    /// Seed the LOCAL field state from the persisted values once, on first
    /// appear. This is the only direction data flows from the store into the
    /// field — continuous derivation would fight the user's typing.
    private func syncFromStore() {
        guard !didSyncFromStore else { return }
        didSyncFromStore = true

        if settingsVM.wireGuardMtu != 0 {
            mtuText = String(settingsVM.wireGuardMtu)
        }
    }
}

// MARK: - Rows (Android §2: card r14, plain 22pt icon, titleSmall + note)

/// Whole-row toggle target announcing a single switch — the inner Toggle is
/// a visual only; the surrounding Button handles the tap (Android §0.3).
private struct VpnToggleRow: View {
    let icon: String
    let iconColor: Color
    let title: String
    /// Only a warning or why the switch cannot act; rows carry no
    /// description of what they do (owner 2026-11-07).
    let description: String?
    @Binding var isOn: Bool
    /// When false the row is inert: no tap, no toggle gesture, muted styling.
    /// Defaults to true so every existing call site is unchanged.
    var isEnabled: Bool = true
    /// What the switch SHOWS, when that differs from the stored binding.
    ///
    /// A disabled row must read OFF even though the user's persisted preference
    /// is ON — the point is that the preference is kept, not applied. Binding
    /// the switch straight to `isOn` would either show the lie or require
    /// clearing the preference to hide it, and clearing it is the one thing
    /// this must not do. `nil` means "show the binding", the normal case.
    var displayOn: Bool? = nil

    /// The binding BOTH switches use: it reads what the row shows and writes to
    /// the real preference.
    ///
    /// The write half is load-bearing, and only on the accessibility side.
    /// `.accessibilityRepresentation` REPLACES this row's accessibility, so
    /// VoiceOver activates the representation's own Toggle and never reaches
    /// the enclosing Button's action. A `.constant` binding's setter is a
    /// no-op, so binding the representation to one makes the row impossible to
    /// toggle under VoiceOver — for Local Network Sharing, which has no gate at
    /// all, permanently. The visible Toggle is `allowsHitTesting(false)` and
    /// never writes, but it shares this binding so the two cannot drift.
    /// The `isEnabled` guard mirrors the Button's own.
    private var shownBinding: Binding<Bool> {
        Binding(
            get: { self.displayOn ?? self.isOn },
            set: { newValue in
                guard self.isEnabled else { return }
                self.isOn = newValue
            }
        )
    }

    var body: some View {
        Button {
            guard isEnabled else { return }
            withAnimation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.quick)) {
                isOn.toggle()
            }
        } label: {
            BirdoCard(cornerRadius: 14, horizontalPadding: 16, verticalPadding: 14) {
                IconRow(spacing: 14, minGap: 8) {
                    Image(systemName: icon)
                        .birdoFont(20, max: 24)
                        .foregroundStyle(iconColor)
                        .frame(width: 24)
                } words: {
                    VpnRowText(title: title, description: description)
                } control: {
                    Toggle("", isOn: shownBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(BirdoTheme.accent)
                        .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(PressScaleButtonStyle())
        .disabled(!isEnabled)
        .accessibilityRepresentation {
            // VoiceOver must hear the same thing the screen shows: a disabled
            // row reads OFF and is not actionable, whatever is persisted.
            Toggle(isOn: shownBinding) { Text(title) }
                .disabled(!isEnabled)
        }
    }
}

private struct VpnRowText: View {
    let title: String
    let description: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            WholeWordText(title)
                .font(BirdoTheme.Fonts.titleSmall)
                .foregroundStyle(BirdoTheme.onSurface)
            if let description {
                Text(description)
                    .font(BirdoTheme.Fonts.bodySmall)
                    .foregroundStyle(BirdoTheme.onSurfaceMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
    }
}
