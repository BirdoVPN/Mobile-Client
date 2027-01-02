import SwiftUI

/// Multi-hop (double VPN) — entry and exit server selection.
///
/// Plan-gated (spec-platform-constraints §3.5; MR-1517): the gate reads the
/// server-truth plan from GET /vpn/stats and the plan table from
/// /api/client-config (`PlanGate`: the server's, else SOVEREIGN only) — never
/// StoreKit, never the auth method. A plan without Multi-Hop gets the upsell
/// card (Android's snackbar copy) routing to the Subscription screen, and
/// the gate is re-validated on entry so a downgraded plan can never
/// resurrect the paid feature. The backend refuses anyway — this lock is
/// cosmetic, the server is the authority.
struct MultiHopView: View {
    @EnvironmentObject var vpnVM: VpnViewModel
    @EnvironmentObject var settingsVM: SettingsViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var entryExpanded = false
    @State private var exitExpanded = false
    @State private var selectedEntry: ServerInfo?
    @State private var selectedExit: ServerInfo?
    @State private var showSubscription = false
    /// True while our own connect is in flight — holds this screen open on a
    /// progress state until the result arrives (dismiss on success, error
    /// in-place on failure). `vpnVM.isConnecting` alone can't drive this: it
    /// is also set by unrelated connects.
    @State private var isSubmitting = false
    /// Failure surfaced HERE, where the user still has both pickers — before,
    /// the screen dismissed on tap and the error landed on Home.
    @State private var connectError: String?

    /// Only nodes the user can actually use — locked (`!accessible`) and
    /// offline nodes must never be selectable as hops.
    private var selectableServers: [ServerInfo] {
        vpnVM.servers.filter { $0.isOnline && $0.accessible }
    }

    /// The chosen pair is one our server refuses, said before anything is asked.
    private var pairFault: MultiHopPick.Fault? {
        guard let e = selectedEntry, let x = selectedExit else { return nil }
        return MultiHopPick.fault(entry: e, exit: x)
    }

    /// MR-1517: the plan table's answer; false while the plan is not loaded.
    private var multiHopUnlocked: Bool {
        settingsVM.planHas(.multiHop, plan: vpnVM.subscription?.plan) == true
    }

    private var canConnect: Bool {
        multiHopUnlocked && selectedEntry != nil && selectedExit != nil
            && pairFault == nil && !vpnVM.isConnecting && !isSubmitting
    }

    var body: some View {
        ZStack {
            // Pushed sub-screen contract: opaque black base + own canvas.
            BirdoTheme.black.ignoresSafeArea()
            PixelCanvasView()

            ScrollView {
                VStack(spacing: BirdoTheme.Spacing.lg) {
                    if multiHopUnlocked {
                        pickerContent
                    } else if vpnVM.subscription == nil {
                        // Plan not hydrated yet — don't flash the lock at a
                        // Sovereign user on a slow first load.
                        ProgressView()
                            .tint(BirdoTheme.accent)
                            .padding(.top, BirdoTheme.Spacing.xxxl)
                    } else {
                        lockedContent
                    }
                }
                .padding(.horizontal, BirdoTheme.Spacing.screenH)
                .padding(.vertical, BirdoTheme.Spacing.screenV)
                .adaptiveColumn()
            }
        }
        .navigationTitle("Multi-Hop")
        .modifier(InlineNavigationTitle())
        .navigationDestination(isPresented: $showSubscription) {
            SubscriptionView()
        }
        .task {
            // Re-validate the gate on entry; the 30s cache keeps this cheap.
            vpnVM.refreshSubscription()
            await settingsVM.refreshClientConfig()
        }
    }

    // MARK: - Unlocked content

    @ViewBuilder
    private var pickerContent: some View {
        // Header info
        BirdoCard {
            HStack(spacing: BirdoTheme.Spacing.md) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.title3)
                    .foregroundColor(BirdoTheme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Double VPN")
                        .font(BirdoTheme.Fonts.titleMedium)
                        .foregroundColor(BirdoTheme.onSurface)
                    // REMEDIATION-DECISIONS §2 (audit 2026-09-29, D-10): one
                    // encryption layer, two servers. The entry server sees both
                    // who you are and where you go, so "extra privacy" / "extra
                    // anonymity" overstated it.
                    Text("Your traffic enters one server and leaves from another, so sites see the exit server's address. It is not onion routing: the entry server can see your IP address and the destinations you connect to.")
                        .font(BirdoTheme.Fonts.bodySmall)
                        .foregroundColor(BirdoTheme.onSurfaceMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        serverSelector(
            label: "Entry Server",
            icon: "1.circle.fill",
            server: selectedEntry,
            expanded: $entryExpanded,
            onSelect: { selectedEntry = $0 }
        )

        Image(systemName: "arrow.down")
            .birdoFont(18, weight: .semibold)
            .foregroundColor(BirdoTheme.white40)
            .accessibilityHidden(true)

        serverSelector(
            label: "Exit Server",
            icon: "2.circle.fill",
            server: selectedExit,
            expanded: $exitExpanded,
            onSelect: { selectedExit = $0 }
        )

        if let fault = pairFault {
            Text(fault.message)
                .font(BirdoTheme.Fonts.bodySmall)
                .foregroundColor(BirdoTheme.red)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
        }

        PrimaryButton(
            "Connect Multi-Hop",
            loadingTitle: "Connecting…",
            variant: .brand,
            icon: "power",
            isLoading: isSubmitting,
            isEnabled: canConnect
        ) {
            guard let entry = selectedEntry, let exit = selectedExit else { return }
            // Hold this screen open until the connect RESULT arrives.
            // Dismissing on tap left the user staring at Home with no idea
            // whether the pair took, and any refusal surfaced later on the
            // wrong screen. Dismiss only on success; failures render below,
            // where entry/exit can still be changed and retried.
            connectError = nil
            isSubmitting = true
            Task { @MainActor in
                let ok = await vpnVM.switchToMultiHop(entry: entry, exit: exit)
                isSubmitting = false
                if ok {
                    dismiss()
                } else {
                    connectError = vpnVM.error ?? "Could not connect. Please try again."
                }
            }
        }
        .padding(.top, BirdoTheme.Spacing.sm)

        if let message = connectError {
            // Backend refusals and the route-mismatch check arrive verbatim —
            // render the exact words, never rephrase (error-surface contract).
            // Whether the VPN is off now is said beside them.
            ErrorBanner(vpnVM.wordsAfterPair(message), icon: "exclamationmark.circle")
        }
    }

    // MARK: - Locked content (a plan without Multi-Hop)

    @ViewBuilder
    private var lockedContent: some View {
        BirdoCard {
            VStack(spacing: BirdoTheme.Spacing.lg) {
                ZStack {
                    Circle()
                        .fill(BirdoTheme.white05)
                        .frame(width: 64, height: 64)
                    Image(systemName: "lock.fill")
                        .birdoFont(24, max: 36)
                        .foregroundColor(BirdoTheme.onSurfaceMuted)
                }
                .accessibilityHidden(true)

                Text("Multi-Hop")
                    .font(BirdoTheme.Fonts.titleLarge)
                    .foregroundColor(BirdoTheme.onSurface)

                // The lowest plan that has it, by the plan table (MR-1517).
                PlanBadge(settingsVM.lowestPlan(with: .multiHop), locked: true)

                // Android's upsell copy, naming that plan.
                Text("Multi-Hop is a \(settingsVM.lowestPlan(with: .multiHop)) feature. Upgrade to enable.")
                    .font(BirdoTheme.Fonts.bodyMedium)
                    .foregroundColor(BirdoTheme.onSurfaceMuted)
                    .multilineTextAlignment(.center)

                PrimaryButton("View plans", variant: .brand) {
                    // Upgrade flow parity: refresh the plan truth, then push
                    // the (informational-only) Subscription screen.
                    vpnVM.refreshSubscription(force: true)
                    showSubscription = true
                }
            }
            .frame(maxWidth: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Multi-Hop — \(settingsVM.lowestPlan(with: .multiHop)) plan required")
    }

    // MARK: - Server Selector

    @ViewBuilder
    private func serverSelector(
        label: String,
        icon: String,
        server: ServerInfo?,
        expanded: Binding<Bool>,
        onSelect: @escaping (ServerInfo) -> Void
    ) -> some View {
        VStack(spacing: 0) {
            // Header — Android's pair-card overline style ("ENTRY SERVER" /
            // "EXIT SERVER" uppercase accent) with the chosen node inline.
            Button {
                withAnimation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.standard)) {
                    expanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: BirdoTheme.Spacing.sm) {
                    Image(systemName: icon)
                        .foregroundColor(BirdoTheme.accent)
                        .accessibilityHidden(true)
                    Text(label.uppercased())
                        .birdoFont(12, weight: .bold)
                        .tracking(1)
                        .foregroundColor(BirdoTheme.accent)
                    Spacer()
                    if let srv = server {
                        Text("\(srv.flag) \(srv.name)")
                            .font(BirdoTheme.Fonts.titleSmall)
                            .foregroundColor(BirdoTheme.onSurface)
                            .lineLimit(1)
                    } else {
                        Text("Choose…")
                            .font(BirdoTheme.Fonts.titleSmall)
                            .foregroundColor(BirdoTheme.white40)
                    }
                    Image(systemName: expanded.wrappedValue ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundColor(BirdoTheme.white40)
                }
                .padding(BirdoTheme.Spacing.lg)
                .background(BirdoTheme.surface)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(label)
            .accessibilityValue(server.map { $0.name } ?? "Not chosen")

            // Expandable list — usable nodes only.
            if expanded.wrappedValue {
                VStack(spacing: 0) {
                    ForEach(selectableServers) { srv in
                        Button {
                            onSelect(srv)
                            withAnimation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.quick)) {
                                expanded.wrappedValue = false
                            }
                        } label: {
                            HStack(spacing: BirdoTheme.Spacing.sm) {
                                Text(srv.flag)
                                    .font(.title3)
                                Text(srv.name)
                                    .font(BirdoTheme.Fonts.bodyMedium)
                                    .foregroundColor(BirdoTheme.onSurface)
                                    .lineLimit(1)
                                Spacer()
                                if server?.id == srv.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(BirdoTheme.green)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, BirdoTheme.Spacing.lg)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        Divider().overlay(BirdoTheme.hairlineSoft)
                    }

                    if selectableServers.isEmpty {
                        Text("No servers available")
                            .font(BirdoTheme.Fonts.bodySmall)
                            .foregroundColor(BirdoTheme.onSurfaceMuted)
                            .padding(BirdoTheme.Spacing.lg)
                    }
                }
                .background(BirdoTheme.surfaceRaised)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: BirdoTheme.Radius.md))
        .overlay(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md)
                .strokeBorder(BirdoTheme.Gradients.glassStroke, lineWidth: 1)
        )
    }
}
