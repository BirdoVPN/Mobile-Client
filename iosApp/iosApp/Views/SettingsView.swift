import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Settings tab root — Android SettingsScreen parity (spec-secondary-screens
/// §1). iOS-specific notes:
///   - No Appearance/Theme control (MR-1616). The iOS design system is
///     dark-only (BirdoTheme: "dark-only"; both window roots pin
///     `.preferredColorScheme(.dark)`), so its Light and System options
///     changed nothing. They are removed rather than kept as dead choices; a
///     theme control returns with a light palette, if one is ever built.
///   - No Notifications toggle (MR-1615). The app has one notification, the
///     VPN that ended by itself with nothing to dial it again
///     (`TunnelEndNotice`), and iOS's own page for the app turns it on and off.
///     Show IP Address and Show Server Location are absent: it names neither.
///   - "Notification Settings" deep-links to the app's page in the system
///     Settings app, which is a destination, not a display preference.
///   - Split Tunneling: per-app VPN is MDM-only on iOS, so the section is
///     OMITTED entirely (platform-constraints §1.4) — not shown locked.
///
/// Account/session rows (voucher, policies, sign out, delete) live on the
/// Profile tab per Android — this screen no longer hosts them.
///
/// T1 fix: NO nested NavigationView — ContentView's NavigationStack owns push
/// behavior; this screen hides the system bar and renders the Android-style
/// glass top bar itself. Tab-root contract: background stays transparent so
/// the app-root PixelCanvas shows through.
@MainActor
struct SettingsView: View {
    @EnvironmentObject var settingsVM: SettingsViewModel
    /// Needed since Custom DNS / Port Forwarding moved up from the VPN
    /// Settings sub-page: Port Forwarding is SOVEREIGN-gated and Custom DNS
    /// follows the plan's client-config flag (every plan, owner item 40); a
    /// locked row routes to the upgrade flow.
    @EnvironmentObject var vpnVM: VpnViewModel
    @Environment(\.openURL) private var openURL
    /// Backstop for the reapply commit — see the .onChange below.
    @Environment(\.scenePhase) private var scenePhase

    /// Upgrade destination for the two locked VPN rows (§0.5).
    @State private var showSubscription = false
    /// MR-1094: why App Lock could not be turned on (no device passcode).
    @State private var appLockRefusal: String?
    /// MR-2287: the opt-in failure counts' switch, as stored.
    @State private var failureCountsOn = FailureCounts.shared.isEnabled
    /// What the last Copy Diagnostics did.
    @State private var diagnosticsNotice: String?

    private var appVersion: String {
        ClientIdentity.displayVersion(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    privacySection

                    SectionHeader("Connection")
                    SettingsToggleRow(icon: "wifi", iconColor: BirdoTheme.blue,
                                      title: "Auto-Connect",
                                      isOn: $settingsVM.autoConnect)

                    // The system-settings link lives here too. Splitting it into
                    // its own "Notifications" header left two adjacent sections
                    // whose names overlapped, which reads worse than either the
                    // layout before or the one intended.
                    SectionHeader("Display")
                    SettingsLinkButton(icon: "bell.badge", iconColor: BirdoTheme.white60,
                                       title: "Notification Settings",
                                       trailing: "arrow.up.forward.square") {
                        SystemOpen.notificationSettings()
                    }

                    vpnSection

                    diagnosticsSection

                    SectionHeader("About")
                    // The policies also live on the Profile tab, but they are
                    // not account based and this is where a signed-out user
                    // looks for them (5.1.1(v)). Both open in the browser and
                    // need no account.
                    SettingsLinkButton(icon: "checkmark.shield", iconColor: BirdoTheme.accent,
                                       title: "Privacy Policy",
                                       destination: "birdo.app/privacy",
                                       trailing: "arrow.up.forward.square") {
                        if let url = URL(string: "https://birdo.app/privacy") { openURL(url) }
                    }
                    SettingsLinkButton(icon: "doc.text", iconColor: BirdoTheme.white60,
                                       title: "Terms of Service",
                                       destination: "birdo.app/terms",
                                       trailing: "arrow.up.forward.square") {
                        if let url = URL(string: "https://birdo.app/terms") { openURL(url) }
                    }
                    // MR-1688: the notices of the open-source code the app
                    // ships (WireGuardKit, wireguard-go, ...), which their
                    // licences require to travel with it.
                    NavigationLink {
                        AcknowledgementsView()
                    } label: {
                        SettingsLinkRow(icon: "doc.plaintext", iconColor: BirdoTheme.white60,
                                        title: "Acknowledgements")
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    aboutCard

                    Spacer().frame(height: 32)
                }
                .padding(.horizontal, BirdoTheme.Spacing.screenH)
                .padding(.vertical, BirdoTheme.Spacing.screenV)
                .adaptiveColumn()
            }
            .settingsNote(vpnVM.settingsNote)
        }
        .modifier(HideNavigationBar())
        .navigationDestination(isPresented: $showSubscription) { SubscriptionView() }
        .birdoConfirmDialog(
            isPresented: $settingsVM.showKillSwitchDisableConfirm,
            title: "Disable kill switch?",
            // Android's copy minus its trailing "Always-on VPN" sentence
            // (Android-only system setting; an iOS-equivalent clause is
            // pending owner review — spec-secondary-screens warning 4).
            message: "If the VPN drops while the kill switch is off, your apps fall back to your normal, unencrypted connection and can expose your real IP address and DNS queries until you connect again. For the strongest protection, keep it on.",
            confirmLabel: "Turn off anyway",
            onConfirm: { settingsVM.confirmDisableKillSwitch() },
            onCancel: { settingsVM.cancelDisableKillSwitch() }
        )
        .onDisappear {
            // §0.6 path 3, same contract VpnSettingsView honours for the port
            // and MTU fields: the DNS fields persist per keystroke but only
            // FLAG a reapply, so leaving the screen fires the one blip with
            // the final values. No-op when nothing was edited.
            settingsVM.commitPendingReapply()
        }
        // BACKSTOP. On the sub-page this contract hung off a pushed screen's
        // pop, which always happens. Here it hangs off a TAB ROOT, and
        // ContentView keeps every tab's content mounted -- so the commit now
        // depends on TabView choosing to fire onDisappear for a deselected tab.
        // Edit a DNS field, background the app, and the value is already
        // persisted while the reapply that makes it live never fires.
        //
        // Backgrounding is the one moment we are always told about, so commit
        // there too. commitPendingReapply is a no-op when nothing is pending,
        // so the two paths cannot double-blip.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { settingsVM.commitPendingReapply() }
        }
        // The Custom DNS row's plan flag lives in /api/client-config (owner
        // item 40). A no-op until the privacy disclosure is accepted (item 41);
        // the row reads as available meanwhile.
        .task { await settingsVM.refreshClientConfig() }
    }

    // MARK: - DNS — promoted from VPN Settings

    /// Owner item 40: Custom DNS is on EVERY plan — it was SOVEREIGN-only here.
    /// The server's client-config flag for the plan is still honoured, and
    /// says yes for every plan; no answer reads as available (`CustomDnsGate`).
    private var customDnsAvailable: Bool {
        settingsVM.isCustomDnsAvailable(plan: vpnVM.currentPlan)
    }

    @ViewBuilder
    private var customDnsRow: some View {
        if customDnsAvailable {
            SettingsToggleRow(icon: "server.rack", iconColor: BirdoTheme.accent,
                              title: "Custom DNS Servers",
                              isOn: $settingsVM.customDnsEnabled)
        } else {
            SettingsLockedRow(icon: "server.rack",
                              title: "Custom DNS Servers",
                              action: routeToUpgrade)
        }
    }

    /// Fields hold raw typing; the ViewModel persists only valid-or-empty
    /// values and VPNManager re-validates at tunnel-build time regardless.
    private var dnsFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            BirdoTextField("Primary DNS",
                           placeholder: "e.g. 1.1.1.1",
                           text: $settingsVM.customDnsPrimary,
                           error: dnsError(settingsVM.customDnsPrimary),
                           keyboardType: .decimalPad)
            BirdoTextField("Secondary DNS (optional)",
                           placeholder: "e.g. 1.0.0.1",
                           text: $settingsVM.customDnsSecondary,
                           error: dnsError(settingsVM.customDnsSecondary),
                           keyboardType: .decimalPad)
        }
    }

    /// Error only when non-blank AND invalid (blank = "use VPN defaults").
    /// Same predicate the tunnel builder uses, so UI and gate never drift.
    private func dnsError(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !SettingsViewModel.isValidDnsAddress(trimmed) else { return nil }
        return "Enter a valid IP address"
    }

    // MARK: - Port Forwarding (plan-gated) — promoted from VPN Settings

    /// Not shown: Birdo does not offer port forwarding (owner, 2026-12-24). The
    /// row, its screen and its plan gate stay for a later version.
    /// MR-1517: the plan table (the server's, else SOVEREIGN only); locked
    /// while the plan is not loaded, as before.
    @ViewBuilder
    private var portForwardingRow: some View {
        if settingsVM.planHas(.portForwarding, plan: vpnVM.subscription?.plan) == true {
            NavigationLink {
                PortForwardView()
            } label: {
                SettingsLinkRow(icon: "arrow.left.arrow.right", iconColor: BirdoTheme.blue,
                                title: "Port Forwarding")
            }
            .buttonStyle(PressScaleButtonStyle())
        } else {
            SettingsLockedRow(icon: "arrow.left.arrow.right",
                              title: "Port Forwarding",
                              action: routeToUpgrade)
        }
    }

    /// §0.5: every lock affordance does fetchSubscription() then routes to
    /// the Subscription screen — there is no per-feature upsell.
    private func routeToUpgrade() {
        vpnVM.refreshSubscription()
        showSubscription = true
    }

    // MARK: - Privacy

    /// App Lock (MR-1094). Turning it ON asks for the device owner first: it
    /// needs a device passcode (AppLockPolicy.canTurnOn), and a successful
    /// prompt both proves the owner can unlock and asks iOS for Face ID
    /// permission at a moment the user expects it. The switch stays off until
    /// then. Turning it off asks nothing: the app is already unlocked.
    private var appLockBinding: Binding<Bool> {
        Binding(
            get: { settingsVM.biometricLockEnabled },
            set: { on in
                if on {
                    Task { await turnOnAppLock() }
                } else {
                    settingsVM.biometricLockEnabled = false
                }
            }
        )
    }

    private func turnOnAppLock() async {
        guard AppLockPolicy.canTurnOn(DeviceOwnerAuth.availability()) else {
            appLockRefusal = "Set a passcode for this device first. App Lock asks for Face ID, Touch ID "
                + "or the passcode, and needs a passcode to fall back on."
            return
        }
        switch await DeviceOwnerAuth.authenticate(reason: "Turn on App Lock") {
        case .success:
            settingsVM.biometricLockEnabled = true
        case .passcodeNotSet:
            appLockRefusal = "Set a passcode for this device first. App Lock asks for Face ID, Touch ID "
                + "or the passcode, and needs a passcode to fall back on."
        case .failed:
            break // cancelled or failed: it stays off
        }
    }

    /// Grouped so the body stays a flat list of sections; a @ViewBuilder
    /// property flattens into the enclosing VStack, so spacing is unchanged.
    @ViewBuilder
    private var privacySection: some View {
        // MR-1094 (owner decision 2026-10-28): App Lock is opt-in, but real
        // when on. Nothing is shown until the owner unlocks with Face ID, Touch
        // ID or the passcode; it re-locks in the background; the VPN keeps
        // running underneath (BiometricGate, AppLockPolicy). It replaces the
        // cover-only "Hide App Contents" under the same stored setting.
        SectionHeader("Privacy")
        SettingsToggleRow(icon: "lock.fill", iconColor: BirdoTheme.white60,
                          title: "App Lock",
                          isOn: appLockBinding)
            .alert("App Lock needs a passcode",
                   isPresented: Binding(get: { appLockRefusal != nil },
                                        set: { if !$0 { appLockRefusal = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(appLockRefusal ?? "")
            }
        // The two settings that protect traffic sit directly under App Lock,
        // which guards the app, not the traffic. Kill
        // Switch keeps its T2 binding (`killSwitchToggleBinding`, never
        // `killSwitchEnabled`) and the confirm-before-disable dialog attached
        // to this screen's body.
        // No description under either row (owner 2026-11-07), with one
        // exception: the kill switch's limits stand under it (MR-1072, owner
        // 2026-12-22; `KillSwitchLimits`). They say what it does not do and
        // must not claim more. The PQ caveat (the key reaches the server over
        // TLS that is not yet post-quantum) belongs on birdo.app and in the
        // store text.
        SettingsToggleRow(icon: "checkmark.shield.fill", iconColor: BirdoTheme.green,
                          title: "Kill Switch",
                          isOn: settingsVM.killSwitchToggleBinding)
        Text(KillSwitchLimits.note)
            .font(BirdoTheme.Fonts.bodySmall)
            .foregroundStyle(BirdoTheme.onSurfaceMuted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
        SettingsToggleRow(icon: "lock.fill", iconColor: BirdoTheme.accent,
                          title: "Quantum Protection",
                          isOn: $settingsVM.quantumProtectionEnabled)
    }

    // MARK: - VPN

    /// The sub-page link plus the row promoted out of it: Custom DNS Servers
    /// (every plan, owner item 40).
    @ViewBuilder
    private var vpnSection: some View {
        SectionHeader("VPN")
        NavigationLink {
            VpnSettingsView()
        } label: {
            SettingsLinkRow(icon: "slider.horizontal.3", iconColor: BirdoTheme.blue,
                            title: "VPN Settings")
        }
        .buttonStyle(PressScaleButtonStyle())
        customDnsRow
        // Locked rows render checked = persisted && unlocked (§0.5), so the
        // fields also stay hidden while locked.
        if customDnsAvailable && settingsVM.customDnsEnabled {
            dnsFields
        }
    }

    // MARK: - Diagnostics (MR-2287, owner decisions 2026-11-19)

    /// Opt-in failure counts: off by default, kept on this device, and shared
    /// only by the user pasting what Copy Diagnostics copies. No consent-screen
    /// item, and no send path of any kind (`FailureCounts`).
    @ViewBuilder
    private var diagnosticsSection: some View {
        SectionHeader("Diagnostics")
        SettingsToggleRow(icon: "chart.bar.doc.horizontal", iconColor: BirdoTheme.white60,
                          title: "Count Connection Failures",
                          isOn: failureCountsBinding)
        if failureCountsOn {
            SettingsLinkButton(icon: "doc.on.doc", iconColor: BirdoTheme.accent,
                               title: "Copy Diagnostics",
                               trailing: "doc.on.clipboard") {
                copyDiagnostics()
            }
        }
        Text("Counts why connections fail, as failure codes and numbers only. The counts stay on this device. Copy Diagnostics puts them and the app version on the clipboard, and they are shared only if you paste them somewhere. Copying them, or turning this off, deletes them.")
            .font(BirdoTheme.Fonts.bodySmall)
            .foregroundStyle(BirdoTheme.onSurfaceMuted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
        if let diagnosticsNotice {
            Text(diagnosticsNotice)
                .font(BirdoTheme.Fonts.bodySmall)
                .foregroundStyle(BirdoTheme.onSurface)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    /// The toggle is the only writer of the choice; turning it off deletes
    /// what is held (`FailureCounts.setEnabled`).
    private var failureCountsBinding: Binding<Bool> {
        Binding(get: { failureCountsOn },
                set: { on in
                    FailureCounts.shared.setEnabled(on)
                    failureCountsOn = on
                    diagnosticsNotice = nil
                })
    }

    /// The ONE reader of the counts: the report goes to the clipboard, and
    /// taking it clears the counts on this device.
    private func copyDiagnostics() {
        guard let report = FailureCounts.shared.takeReport() else {
            diagnosticsNotice = "No connection failures counted since the last copy."
            return
        }
        Clipboard.copy(report.text)
        diagnosticsNotice = "Copied. The counts on this device were cleared."
    }

    // MARK: - Top bar (Android BirdoTopBar — no back button on a tab root)

    private var topBar: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Settings")
                        .birdoFont(17, weight: .semibold)
                        .foregroundStyle(BirdoTheme.onSurface)
                        .accessibilityAddTraits(.isHeader)
                    Text("App preferences & account")
                        .font(BirdoTheme.Fonts.bodySmall)
                        .foregroundStyle(BirdoTheme.onSurfaceMuted)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minHeight: 56)
            // MR-3213: the title clear of the iPad's window buttons; before the
            // column, where the row still reaches their corner.
            .windowControlsClearance()
            .adaptiveColumn()

            Rectangle()
                .fill(BirdoTheme.hairlineSoft)
                .frame(height: 1)
        }
        .background(BirdoTheme.glassStrong.ignoresSafeArea(edges: .top))
    }

    // MARK: - About (not tappable)

    private var aboutCard: some View {
        BirdoCard(cornerRadius: 16, horizontalPadding: 14, verticalPadding: 14) {
            IconRow(minGap: 0) {
                BirdoLogo(.boxed(size: 44, cornerRadius: 12))
            } words: {
                VStack(alignment: .leading, spacing: 2) {
                    WholeWordText("BirdoVPN")
                        .birdoFont(15, weight: .semibold)
                        .foregroundStyle(BirdoTheme.onSurface)
                    Text("Version \(appVersion)")
                        .font(BirdoTheme.Fonts.bodySmall)
                        .foregroundStyle(BirdoTheme.onSurfaceMuted)
                }
            } control: {
                Image(systemName: "checkmark.seal.fill")
                    .birdoFont(20)
                    .foregroundStyle(BirdoTheme.accent)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Rows (Android §1: card + 36pt icon chip + title + control)
//
// A row is its title and its control, with no description of what it does
// (owner 2026-11-07). VoiceOver reads the title, which names the setting.

/// Whole-row toggle target announcing a single switch (Android §0.3) — the
/// inner Toggle is a visual only; the surrounding Button handles the tap.
private struct SettingsToggleRow: View {
    let icon: String
    let iconColor: Color
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            withAnimation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.quick)) {
                isOn.toggle()
            }
        } label: {
            BirdoCard(cornerRadius: 16, horizontalPadding: 14, verticalPadding: 14) {
                IconRow(minGap: 8) {
                    SettingsIconChip(icon: icon, color: iconColor)
                } words: {
                    SettingsRowText(title: title)
                } control: {
                    Toggle("", isOn: $isOn)
                        .labelsHidden()
                        // macOS's default is a checkbox, which disappears
                        // against this card when off.
                        .toggleStyle(.switch)
                        .tint(BirdoTheme.accent)
                        .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityRepresentation {
            Toggle(isOn: $isOn) { Text(title) }
        }
    }
}

/// Navigation row: icon chip + title + trailing chevron (18pt, faint).
private struct SettingsLinkRow: View {
    let icon: String
    let iconColor: Color
    let title: String

    var body: some View {
        BirdoCard(cornerRadius: 16, horizontalPadding: 14, verticalPadding: 14) {
            IconRow(minGap: 8) {
                SettingsIconChip(icon: icon, color: iconColor)
            } words: {
                SettingsRowText(title: title)
            } control: {
                Image(systemName: "chevron.right")
                    .birdoFont(15, weight: .medium)
                    .foregroundStyle(BirdoTheme.onSurfaceFaint)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Tappable link row: icon chip + title + trailing icon (e.g. an "open in
/// new" glyph for external/system destinations). Whole row is the button
/// target. `destination` is the web address a policy link opens, not a
/// description.
private struct SettingsLinkButton: View {
    let icon: String
    let iconColor: Color
    let title: String
    var destination: String? = nil
    let trailing: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            BirdoCard(cornerRadius: 16, horizontalPadding: 14, verticalPadding: 14) {
                IconRow(minGap: 8) {
                    SettingsIconChip(icon: icon, color: iconColor)
                } words: {
                    SettingsRowText(title: title, detail: destination)
                } control: {
                    Image(systemName: trailing)
                        .birdoFont(15, weight: .medium)
                        .foregroundStyle(BirdoTheme.onSurfaceFaint)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

/// Plan-locked row (§0.3): control replaced by a lock, leading icon dimmed,
/// whole row routes to the upgrade flow. The Settings-tab counterpart of the
/// VPN Settings screen's locked row, so the two promoted SOVEREIGN rows keep
/// their lock affordance in this screen's card idiom.
private struct SettingsLockedRow: View {
    let icon: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            BirdoCard(cornerRadius: 16, horizontalPadding: 14, verticalPadding: 14) {
                IconRow(minGap: 8) {
                    SettingsIconChip(icon: icon, color: BirdoTheme.onSurfaceFaint)
                } words: {
                    SettingsRowText(title: title)
                } control: {
                    Image(systemName: "lock.fill")
                        .birdoFont(16)
                        .foregroundStyle(BirdoTheme.onSurfaceFaint)
                }
            }
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title). Premium feature — upgrade to unlock")
        .accessibilityAddTraits(.isButton)
    }
}

/// 36pt rounded chip (r10, surfaceRaised, hairlineSoft border) with an
/// 18pt icon — the Settings-tab leading treatment.
private struct SettingsIconChip: View {
    let icon: String
    let color: Color

    var body: some View {
        Image(systemName: icon)
            .birdoFont(16, max: 24)
            .foregroundStyle(color)
            .frame(width: 36, height: 36)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(BirdoTheme.surfaceRaised)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(BirdoTheme.hairlineSoft, lineWidth: 1)
            )
            .accessibilityHidden(true)
    }
}

private struct SettingsRowText: View {
    let title: String
    /// A policy link's web address; nil for every other row.
    var detail: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            WholeWordText(title)
                .font(BirdoTheme.Fonts.labelLarge)
                .foregroundStyle(BirdoTheme.onBackground)
            if let detail {
                Text(detail)
                    .font(BirdoTheme.Fonts.bodySmall)
                    .foregroundStyle(BirdoTheme.onSurfaceMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
    }
}
