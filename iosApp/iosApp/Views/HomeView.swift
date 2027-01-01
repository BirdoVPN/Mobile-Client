import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Home (Connect) screen — Android HomeScreen parity per
/// spec-home-servers-consent.md §3, emerald visual identity per
/// spec-pixelcanvas-design.md §4.
///
/// Structure, top to bottom: HomeTopBar (brand lockup + identity + logout) →
/// StatusPill hero (+ kill-switch chip) → breathing space over the
/// full-bleed `WorldGlobeView` (which is itself transparent, so the app-root
/// PixelCanvas still shows through — tab roots stay transparent, per the
/// placement contract) → bottom action panel (connected stats, banners,
/// server selector, connect CTA).
///
/// THE GREEN BUDGET (privacy invariant, do not "fix"): connection state is
/// separated by LUMINANCE, never hue — idle CTA is DEEP emerald
/// (`Gradients.connectIdle`), connected is luminous mint + glow + pulse.
struct HomeView: View {
    @EnvironmentObject var vpnVM: VpnViewModel
    @EnvironmentObject var authVM: AuthViewModel
    @EnvironmentObject var settingsVM: SettingsViewModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var showLogoutConfirm = false
    /// Multi-Hop entry (spec §3.2 item 1). SOVEREIGN opens the flow; a lower
    /// plan gets the upsell snackbar instead.
    @State private var showMultiHop = false
    @State private var lastAnnouncedPhase: ConnectionPhase = .disconnected
    @State private var multiHopUpsell: String?
    /// MR-139: the plans, pushed from the refusal banner when the server
    /// refused the connect for the plan or the Free allowance.
    @State private var showPlans = false
    // Haptic triggers — `.sensoryFeedback` fires on value CHANGE only, so a
    // bumped counter plays exactly one tap's worth of feedback.
    @State private var connectHapticTick = 0
    @State private var disconnectHapticTick = 0
    /// MR-3213: how far the iPad's window buttons reach into Home's top
    /// corners, read outside the ScrollView of the accessibility sizes.
    @State private var windowCorner = WindowCorner()

    /// No account on this device. Home stays fully rendered — globe, status,
    /// location browser, every setting one tab away — and only the actions
    /// that genuinely need an account raise the sign-in sheet (5.1.1(v)).
    private var isGuest: Bool { authVM.isGuest }

    var body: some View {
        ZStack {
            // Full-bleed globe hero (Android §3.1) — the top bar and the bottom
            // action panel are already semi-opaque precisely so they float over
            // a live background. It draws on a CLEAR canvas, so the app-root
            // PixelCanvas still twinkles behind it as the star field; only the
            // planet itself is opaque.
            // During a Multi-Hop session the globe draws the SERVER-CONFIRMED
            // pair — you -> entry (the hop this device actually talks to), then
            // entry -> exit (MR-1100) — never the unrelated single-hop
            // `selectedServer`, which drew a wrong single-hop arc for the whole
            // session. The connected colour and arc wait for a proven handshake
            // (MR-974), like the "Protected" pill. While protected it holds
            // still (MR-1519, owner decision: stop while connected, as on
            // Windows and Android); the connect transition still plays out.
            WorldGlobeView(servers: vpnVM.servers,
                           selectedServerId: vpnVM.activeMultiHop?.entry.id
                               ?? vpnVM.shownServer?.id,
                           exitServerId: vpnVM.activeMultiHop?.exit.id,
                           isConnected: vpnVM.isProtected,
                           autoRotate: !vpnVM.isProtected)
                .ignoresSafeArea()

            homeContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Tab-root screens are transparent over the ONE app-root PixelCanvas.
        .background(Color.clear)
        // The screen draws its own top bar; an empty system bar would push
        // everything down and paint over the canvas.
        .modifier(HideNavigationBar())
        .onAppear {
            // Defensive kick — cheap thanks to the 60 s TTL + in-flight guard.
            // The app root owns the real login-flip / cold-start load. Both
            // calls no-op without a session (VpnViewModel.hasSession), so the
            // guest shell never spends a request to earn a 401.
            vpnVM.loadServers()
            // Keep the Multi-Hop gate honest: the plan slug drives lock vs open.
            vpnVM.refreshSubscription()
            if isGuest { vpnVM.loadPublicLocations() }
        }
        // Multi-Hop flow — pushed for SOVEREIGN users from the top-bar chip.
        .navigationDestination(isPresented: $showMultiHop) {
            MultiHopView()
        }
        // MR-139: the refusal banner's "View plans" (a `plan` or
        // `quota_exceeded` refusal), the same screen as the Limit tab's upgrade.
        .navigationDestination(isPresented: $showPlans) {
            SubscriptionView()
        }
        .task(id: multiHopUpsell) {
            guard multiHopUpsell != nil else { return }
            try? await Task.sleep(for: .seconds(3.2))
            guard !Task.isCancelled else { return }
            withAnimation(BirdoTheme.Motion.accel()) { multiHopUpsell = nil }
        }
        .sensoryFeedback(.impact(weight: .heavy), trigger: connectHapticTick)
        .sensoryFeedback(.warning, trigger: disconnectHapticTick)
        // MR-1620: speak every connection state change (VoiceOver users cannot
        // see the pill change). The pure mapping is ConnectionPhase.announcement.
        // Debounced 1.5 s: a `.reasserting` flap that settles back must not
        // speak "Reconnecting" then "Protected" again; the task restarts on
        // every change and compares with what was last SPOKEN.
        .task(id: vpnVM.connectionPhase) {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            let now = vpnVM.connectionPhase
            if let text = ConnectionPhase.announcement(from: lastAnnouncedPhase, to: now) {
                AccessibilityAnnouncer.post(text)
            }
            lastAnnouncedPhase = now
        }
        // Android parity: a Confirm haptic the moment the state becomes
        // Connected (not when the user taps — when the tunnel actually is up,
        // i.e. a handshake is proven: MR-974).
        .sensoryFeedback(.success, trigger: vpnVM.isProtected) { _, nowProtected in
            nowProtected
        }
        // MR-179 (hold origin): the confirmation also says what signing out
        // does to a deletion on hold, by where it came from, and waits for
        // the list read when no hold is known yet (SignOutConfirmation).
        // MR-2589 (owner 2026-11-24, "never refresh at sign-out"): that read
        // and the cancel-first go once, never through a refresh.
        .overlay {
            ZStack {
                if showLogoutConfirm {
                    SignOutConfirmation(
                        title: "Sign out?",
                        message: signOutMessage,
                        confirmLabel: "Sign out",
                        listAnswered: authVM.pendingDeletion != nil ? true : nil,
                        signOut: {
                            // Order is load-bearing: disconnectForSignOut() tears the
                            // tunnel down and reads the access token for the slot
                            // release BEFORE logout() wipes the keychain the extension
                            // reads. logout() sends the release, then the server
                            // half, without waiting for either (MR-2532, MR-2613).
                            let release = await vpnVM.disconnectForSignOut()
                            authVM.logout(releasing: release)
                        },
                        onClose: { showLogoutConfirm = false }
                    )
                    .transition(.opacity)
                }
            }
            .animation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.quick),
                       value: showLogoutConfirm)
        }
    }

    /// Top bar, status, then the bottom action panel pinned to the bottom.
    private var stackedContent: some View {
        VStack(spacing: 0) {
            topBar

            statusArea
                .padding(.top, 12)

            Spacer(minLength: 0)

            bottomPanel
        }
    }

    /// A-M38: at the default sizes this is the plain stack, exactly as before
    /// (the globe stays draggable behind the empty middle). At accessibility
    /// text sizes the panel alone outgrows the screen, so the stack goes into
    /// a ScrollView. `minHeight` = the screen keeps the panel at the bottom
    /// whenever everything fits; when it does not, the connect button is
    /// reached by scrolling (the ScrollView ends on the panel).
    @ViewBuilder
    private var homeContent: some View {
        if dynamicTypeSize.isAccessibilitySize {
            GeometryReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    stackedContent
                        .frame(minHeight: proxy.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
                // MR-3102: scrolled, the app's name ran over the clock.
                .topEdgeScrim()
            }
            // MR-3213: inside the ScrollView the top bar's rows have no corner
            // insets, so the window buttons' corner is read here, outside it.
            .readsWindowCorner(into: $windowCorner)
        } else {
            stackedContent
        }
    }

    /// Signing out removes an anonymous account's number from this device
    /// (`LocalSignOut`), so the confirmation says to keep it, as Android's
    /// dialog does (`sign_out_anonymous_reminder`). A deletion on hold gets
    /// its own line from `SignOutConfirmation` (MR-179 hold origin): only a
    /// hold this session filed is cancelled by signing out.
    private var signOutMessage: String {
        let base = vpnVM.isConnected
            ? "You are still connected. Signing out will disconnect."
            : "Are you sure you want to sign out?"
        guard authVM.isAnonymousAccount else { return base }
        return base + " Make sure you have saved your account number. "
            + "It is the only way to sign in to this account again."
    }

    /// Reduce Motion: return nil so state changes land instantly.
    private func anim(_ animation: Animation) -> Animation? {
        reduceMotion ? nil : animation
    }

    // MARK: - Top Bar (Android §3.2)

    @ViewBuilder
    private var brandLockup: some View {
        // Multi-Hop chip is the FIRST top-bar element (spec §3.2 item 1).
        multiHopChip

        // Real brand asset — the SF-symbol bird placeholder is dead.
        BirdoLogo.topBar

        WholeWordText("BirdoVPN", lines: 1)
            .birdoFont(16, weight: .semibold)
            .foregroundStyle(BirdoTheme.onBackground)
    }

    private var topBar: some View {
        // MR-2486: at the accessibility text sizes the name gets its own line.
        // Beside "Sign in" it was cut to "Bir…".
        let twoLines = dynamicTypeSize.isAccessibilitySize
        return VStack(spacing: 0) {
            if twoLines {
                HStack(spacing: 10) {
                    brandLockup
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                // MR-3213: keeps the chip and the name clear of the iPad's
                // window buttons. This row only exists at the accessibility
                // sizes, where it scrolls, so it is padded by the corner read
                // outside the ScrollView (homeContent).
                .windowControlsClearance(windowCorner)
            }

            HStack(spacing: 10) {
                if !twoLines {
                    brandLockup
                }

                Spacer(minLength: BirdoTheme.Spacing.md)

                if let identity = accountIdentity {
                    // The short form is for a phone, where "Anonymous account"
                    // leaves "Anonymous ac…". An email has no short form, so the
                    // last view in the list simply truncates.
                    ViewThatFits(in: .horizontal) {
                        Text(identity)
                        Text(authVM.isAnonymousAccount ? "Anonymous" : identity)
                    }
                    .font(BirdoTheme.Fonts.bodySmall)
                    .foregroundStyle(BirdoTheme.onSurfaceFaint)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 240, alignment: .trailing)
                    // Shows no account number since MR-1362; the app-switcher
                    // cover (MR-1727) stays as a second line of defence.
                    .accountNumberSnapshotCover()
                }

                if isGuest {
                    // Nothing to log out OF. The affordance is the way IN, and
                    // it is an offer, not a gate — the whole shell behind it
                    // already works.
                    Button {
                        authVM.requestSignIn(.generic)
                    } label: {
                        Text("Sign in")
                            .birdoFont(13, weight: .semibold)
                            .foregroundStyle(BirdoTheme.accent)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 34)
                            .background(Capsule().fill(BirdoTheme.accentA(0.16)))
                            .overlay(Capsule().strokeBorder(BirdoTheme.accentA(0.45), lineWidth: 1))
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    .frame(minWidth: BirdoTheme.Spacing.minTouch,
                           minHeight: BirdoTheme.Spacing.minTouch)
                    .accessibilityIdentifier("home_sign_in")
                    .accessibilityLabel("Sign in")
                } else {
                    Button {
                        showLogoutConfirm = true
                    } label: {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                            .birdoFont(17, weight: .medium, max: 24)
                            .foregroundStyle(BirdoTheme.onSurfaceMuted)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(BirdoTheme.white05))
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    .frame(minWidth: BirdoTheme.Spacing.minTouch,
                           minHeight: BirdoTheme.Spacing.minTouch)
                    .accessibilityLabel("Sign out")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            // minHeight, not height: a hard 48pt clipped the row once Dynamic
            // Type went above the default sizes.
            .frame(minHeight: 48)
            // MR-3213: keeps the Multi-Hop chip clear of the iPad's window buttons.
            // At the accessibility sizes the chip is on the name's row and this
            // row starts below the buttons; it has no corner insets there.
            .windowControlsClearance()

            Rectangle()
                .fill(BirdoTheme.hairlineSoft)
                .frame(height: 1)
        }
        .background(
            BirdoTheme.surface.opacity(0.78)
                .ignoresSafeArea(edges: .top)
        )
    }

    /// The email, or "Anonymous account" — never the account number, which is
    /// the account's only credential (MR-1362). Android's Home top bar has
    /// shown that label since A2-013 (BirdoNavGraph `accountLabel`); this bar
    /// used to show the 24 digits in the clear, cut to whatever fitted.
    private var accountIdentity: String? {
        if let email = authVM.userEmail { return email }
        if authVM.isAnonymousAccount { return "Anonymous account" }
        return nil
    }

    // MARK: - Multi-Hop entry chip (Android §3.2 item 1)

    /// Multi-Hop follows the plan table (MR-1517: the server's, else
    /// SOVEREIGN only). A plan without it shows a locked chip whose tap fires
    /// the upsell snackbar; a plan with it opens the full Multi-Hop flow. The
    /// server is the authority — this lock is cosmetic (MultiHopView and the
    /// backend both re-gate). Locked while the plan is not loaded, as before.
    private var multiHopUnlocked: Bool {
        settingsVM.planHas(.multiHop, plan: vpnVM.subscription?.plan) == true
    }

    private var multiHopChip: some View {
        let unlocked = multiHopUnlocked
        return Button(action: handleMultiHopTap) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "arrow.triangle.branch")
                    .birdoFont(18, weight: .semibold, max: 24)
                    .foregroundStyle(unlocked ? BirdoTheme.accent : BirdoTheme.white40)
                    .frame(width: 40, height: 40)
                    .background(
                        RoundedRectangle(cornerRadius: BirdoTheme.Radius.sm,
                                         style: .continuous)
                            .fill(unlocked ? BirdoTheme.accentA(0.18) : BirdoTheme.white05)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: BirdoTheme.Radius.sm,
                                         style: .continuous)
                            .strokeBorder(
                                unlocked ? BirdoTheme.accentA(0.55) : BirdoTheme.hairlineSoft,
                                lineWidth: 1
                            )
                    )

                if !unlocked {
                    // 14pt black badge with a small lock, bottom-right.
                    ZStack {
                        Circle().fill(Color.black.opacity(0.6))
                        Image(systemName: "lock.fill")
                            .birdoFont(8, weight: .bold, max: 9)
                            .foregroundStyle(.white)
                    }
                    .frame(width: 14, height: 14)
                    .offset(x: 3, y: 3)
                }
            }
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityLabel(unlocked
            ? "Multi-Hop"
            : "Multi-Hop — \(settingsVM.lowestPlan(with: .multiHop)) plan required")
    }

    private func handleMultiHopTap() {
        if isGuest {
            authVM.requestSignIn(.multiHop)
        } else if multiHopUnlocked {
            showMultiHop = true
        } else {
            Haptics.notify(.error)
            let message = "Multi-Hop is a \(settingsVM.lowestPlan(with: .multiHop)) feature. Upgrade to enable."
            withAnimation(BirdoTheme.Motion.decel()) { multiHopUpsell = message }
            AccessibilityNotification.Announcement(message).post()
        }
    }

    private func multiHopUpsellSnackbar(_ notice: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .birdoFont(14)
                .foregroundStyle(BirdoTheme.accentSoft)
            Text(notice)
                .birdoFont(13)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                .fill(BirdoTheme.surfaceElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                .strokeBorder(BirdoTheme.hairlineSoft, lineWidth: 1)
        )
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    // MARK: - Status Hero (Android §3.3, desktop §4.2–4.4)

    /// Android only pattern-matches Connected/Connecting/Error — everything
    /// else falls through to the neutral pill (spec warning 4). iOS cannot
    /// observe "Disconnecting…" (the VM keeps `isConnected` until the drop
    /// actually lands), so that state renders as Protected until it does.
    ///
    /// MR-974: "Protected" is `tunnelPhase == .protected`, i.e. a handshake
    /// proven on this session. A tunnel the extension has started but no peer
    /// has answered yet stays "Connecting…", as on Android.
    private var statusText: String {
        // A live server switch tears the tunnel down and rebuilds it on the new
        // node — never show "Protected" over the new name until it lands.
        if vpnVM.isSwitching { return "Switching server…" }
        // MR-2212: the automatic retry on another server, or the check that
        // follows a dial no relay answered.
        if let recovery = vpnVM.relayRecovery { return recovery.label }
        // Guests can never be connected; say what is true rather than the bare
        // "Not Connected", which reads like a failure the user should fix.
        // Not "Not signed in": nothing needs signing in to any more, and the
        // status line is one of the surfaces a reviewer reads.
        if isGuest && vpnVM.tunnelPhase == .disconnected { return "Not connected" }
        // MR-1621: a tunnel that was up and is being re-dialled must not keep
        // reading "Protected" -- it is not carrying traffic.
        if vpnVM.connectionPhase == .reconnecting { return ConnectionPhase.reconnectingLabel }
        switch vpnVM.tunnelPhase {
        case .protected:
            return vpnVM.activeMultiHop != nil ? "Protected · Multi-Hop" : "Protected"
        case .connecting:
            return "Connecting…"
        case .disconnected:
            return vpnVM.error != nil ? "Connection Error" : "Not Connected"
        }
    }

    private var statusTone: StatusBadgePill.Tone {
        if vpnVM.isSwitching || vpnVM.relayRecovery != nil || vpnVM.connectionPhase == .reconnecting {
            return .warning
        }
        switch vpnVM.tunnelPhase {
        case .protected: return .success
        case .connecting: return .warning
        case .disconnected: return vpnVM.error != nil ? .danger : .neutral
        }
    }

    private var statusIcon: String? {
        if vpnVM.relayRecovery?.isUnderWay == false { return "exclamationmark.circle" }
        if vpnVM.isSwitching || vpnVM.relayRecovery != nil || vpnVM.connectionPhase == .reconnecting {
            return "arrow.triangle.2.circlepath"
        }
        switch vpnVM.tunnelPhase {
        case .protected: return nil // pulse dot instead
        case .connecting: return "arrow.triangle.2.circlepath"
        case .disconnected: return vpnVM.error != nil ? "exclamationmark.circle" : "wifi.slash"
        }
    }

    private var statusArea: some View {
        VStack(spacing: 8) {
            ZStack {
                StatusBadgePill(statusText,
                                tone: statusTone,
                                icon: statusIcon,
                                pulse: vpnVM.isProtected && !vpnVM.isSwitching
                                    && vpnVM.connectionPhase != .reconnecting)
                    // Recreate the pill per state: the crossfade replaces
                    // Android's AnimatedContent, and a fresh PulsingDot replays
                    // its finite 3-burst on every re-entry into Connected.
                    .id(statusText)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .move(edge: .top)),
                        removal: .opacity))
            }
            .animation(anim(BirdoTheme.Motion.decel(BirdoTheme.Motion.standard)),
                       value: statusText)

            // Feature chips (desktop §4.4 pattern — under the pill). The kill
            // switch chip is decided by `KillSwitchChip.resolve` from the
            // configuration the SYSTEM holds (MR-975): "blocked" only while the
            // on-demand Connect rule and includeAllNetworks are really in force
            // with the tunnel down, "on" only while they are in force with it
            // up — never merely because the preference is on. The toggle only
            // decides the "arms once connected" hint, which is about the NEXT
            // session. No Quantum chip (MR-1518, owner decision 2026-10-07):
            // Home shows none on any client; the setting lives in Settings.
            if killSwitchChip != .hidden {
                HStack(spacing: 8) {
                    switch killSwitchChip {
                    case .blocking:
                        StatusBadgePill("Kill Switch — All traffic blocked",
                                        tone: .danger,
                                        icon: "shield.slash.fill")
                            .accessibilityLabel("Kill switch — all traffic blocked")
                    case .active:
                        StatusBadgePill("Kill switch on",
                                        tone: .success,
                                        icon: "shield.fill")
                            .accessibilityLabel("Kill switch on")
                    case .armsOnConnect:
                        StatusBadgePill("Kill switch arms once connected",
                                        tone: .neutral,
                                        icon: "shield")
                            .accessibilityLabel("Kill switch will arm once connected")
                    case .lost:
                        StatusBadgePill("Kill switch off until you reconnect",
                                        tone: .warning,
                                        icon: "shield.slash")
                            .accessibilityLabel("Kill switch off until you reconnect")
                    case .hidden:
                        EmptyView()
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(anim(BirdoTheme.Motion.easeStandard(0.2)),
                   value: killSwitchChip)
    }

    /// MR-975: the chip from the REAL kill-switch state (vpnVM.killSwitchSystem
    /// — the profile as the system holds it, refreshed on every status change
    /// and after every kill-switch save). It is no longer ANDed with the
    /// preference: that hid a block still in force after the toggle went off
    /// (until the save landed — or for good, when it failed). The confirmed
    /// disable now clears the chip when the system has actually disarmed.
    private var killSwitchChip: KillSwitchChip {
        KillSwitchChip.resolve(system: vpnVM.killSwitchSystem,
                               tunnelUp: vpnVM.isConnected,
                               preferenceOn: settingsVM.killSwitchEnabled,
                               isLost: vpnVM.killSwitchLoss.isLost)
    }

    // MARK: - Bottom Action Panel (Android §3.4)

    private var bottomPanel: some View {
        VStack(spacing: 10) {
            if vpnVM.isConnected {
                statsRow
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if vpnVM.isReapplyingSettings {
                reapplyBanner
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }

            // A changed setting the running VPN does not use yet.
            if let note = vpnVM.settingsNote {
                SettingsNoteBanner(note)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }

            if let words = vpnVM.leftVPNWords {
                // The sign-in is over, and the VPN ran on. Before anything
                // else: signing in again is what helps.
                ErrorBanner(words, icon: "exclamationmark.circle")
                PrimaryButton("Sign in", variant: .secondary, height: 44) {
                    authVM.requestSignIn(.generic, saying: SignedOutNotice.expired)
                }
                .accessibilityIdentifier("home_expired_sign_in")
            } else if let trip = vpnVM.breakerTrip {
                // P1-ios-redial-loop-blackhole. Takes priority over `error`: the
                // fail-open provokes an OS `.disconnected` whose generic
                // "Tunnel failed: …" would otherwise land in `error` a moment
                // later and bury the one message that explains what happened and
                // that traffic is flowing again.
                ErrorBanner(TunnelCircuitBreaker.userMessage(for: trip),
                            icon: "bolt.horizontal.circle")
            } else if let message = vpnVM.error {
                // `error` is already the copy to show; the banner renders it
                // as it is. Backend refusals (plan gate, a full or offline
                // node, 426 version floor, heartbeat revocation) carry the
                // server's own words when they are showable. A connect
                // refusal is keyed on its `refusalReason` (MR-139): the device
                // cap gets its own fixed sentence, and an unshowable or
                // missing sentence the generic one (ConnectRefusal.swift).
                // ErrorBanner announces assertively.
                ErrorBanner(message, icon: "exclamationmark.circle")
                // MR-2493 (design §3.2 step 4): a location the user picked did
                // not answer and no relay in its city or country could be
                // tried, or the one retry there did not answer either. One
                // tap to the best other location; Birdo never moves
                // there on its own. Only beside the message it was made for.
                if let offer = vpnVM.relayOffer, offer.isShown(beside: message) {
                    relayOfferButton(offer)
                }
                // MR-139: keyed on the refusal's reason, never its wording.
                // The plan or the Free allowance is what stands in the way, so
                // the way out is one tap away (Android: View plans).
                if vpnVM.refusalOffersPlans {
                    PrimaryButton("View plans", variant: .secondary, height: 44) {
                        showPlans = true
                    }
                    .accessibilityIdentifier("home_refusal_view_plans")
                }
                // MR-2221: keyed on the reason; the link is the server's
                // `appealPath` on birdo.app, nothing else.
                if let appeal = vpnVM.connectRefusal?.appealURL,
                   vpnVM.connectRefusal?.reason == .accountRestricted,
                   vpnVM.error == vpnVM.connectRefusal?.message {
                    Link("Ask for a review", destination: appeal)
                        .birdoFont(14, weight: .semibold)
                        .accessibilityIdentifier("home_refusal_appeal")
                }
            }

            // MR-2220: the connection is up; this only tells the user why other
            // devices keep losing theirs, and where to manage them.
            if vpnVM.isConnected, let notice = vpnVM.deviceNotice, let text = notice.text {
                VStack(alignment: .leading, spacing: 6) {
                    Text(text)
                        .birdoFont(13)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 16) {
                        if let url = notice.manageURL {
                            Link("Manage devices", destination: url)
                                .birdoFont(13, weight: .semibold)
                        }
                        Button("Dismiss") { vpnVM.dismissDeviceNotice() }
                            .birdoFont(13)
                            .foregroundStyle(BirdoTheme.white60)
                    }
                }
                .foregroundStyle(BirdoTheme.accentSoft)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                        .fill(BirdoTheme.accentBg)
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("home_device_notice")
            }

            // MR-2343 (birdo-web #590): the Free allowance is used and the
            // server ends the session when its grace window does. Not an error:
            // nothing has failed yet. A notice with the way out, as on Android.
            if vpnVM.isConnected, let grace = vpnVM.quotaGrace {
                VStack(alignment: .leading, spacing: 6) {
                    Text(grace.message)
                        .birdoFont(13)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("View plans") { showPlans = true }
                        .birdoFont(13, weight: .semibold)
                }
                .foregroundStyle(BirdoTheme.accentSoft)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                        .fill(BirdoTheme.accentBg)
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("home_quota_grace")
            }

            if let advisory = vpnVM.updateAdvisory {
                updateAdvisoryBanner(advisory)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Upsell for a non-SOVEREIGN Multi-Hop tap (spec §3.2 copy). In the
            // panel, not over it: as an overlay it sat on the Connect button.
            if let notice = multiHopUpsell {
                multiHopUpsellSnackbar(notice)
            }

            serverSelector

            connectButton

            if isGuest, vpnVM.leftVPNWords == nil, authVM.keptNumber == nil { guestNote }
        }
        .frame(maxWidth: 480) // AdaptiveContainer parity (Android §8)
        .padding(.horizontal, BirdoTheme.Spacing.screenH)
        .padding(.vertical, BirdoTheme.Spacing.screenV)
        .frame(maxWidth: .infinity)
        .background(panelBackground)
        // Stats reveal: fade + slide, Standard/Decel, 80 ms delay (§3.4 item 1).
        .animation(anim(BirdoTheme.Motion.decel(BirdoTheme.Motion.standard).delay(0.08)),
                   value: vpnVM.isConnected)
        .animation(anim(BirdoTheme.Motion.easeStandard()), value: vpnVM.error)
        .animation(anim(BirdoTheme.Motion.easeStandard()), value: vpnVM.breakerTrip)
        .animation(anim(BirdoTheme.Motion.easeStandard()), value: vpnVM.leftVPNWords)
        .animation(anim(BirdoTheme.Motion.easeStandard()),
                   value: vpnVM.isReapplyingSettings)
        .animation(anim(BirdoTheme.Motion.easeStandard()), value: vpnVM.settingsNote)
    }

    /// The standing promise, on the screen a guest lands on: an account buys
    /// the tunnel, nothing else. Everything named here is reachable right now,
    /// with no account and no sign-in.
    private var guestNote: some View {
        Text("No account needed. Connect and we'll set up an anonymous one \u{2014} no email, no password.")
            .font(BirdoTheme.Fonts.bodySmall)
            .foregroundStyle(BirdoTheme.onSurfaceMuted)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(.top, 2)
            .accessibilityIdentifier("home_guest_note")
    }

    /// Sheet-look panel: top corners 24, near-opaque surface fill (no blur —
    /// materials smear over the moving pixel grid), 1pt top hairline.
    private var panelBackground: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: BirdoTheme.Radius.xl,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: BirdoTheme.Radius.xl,
            style: .continuous
        )
        return ZStack(alignment: .top) {
            shape.fill(BirdoTheme.surface.opacity(0.92))
            Rectangle()
                .fill(BirdoTheme.hairlineSoft)
                .frame(height: 1)
        }
        .clipShape(shape)
    }

    // MARK: - Connected Stats (Android §3.5)

    private var statsRow: some View {
        HStack(spacing: 10) {
            // Duration derives from `connectedSince` inside a TimelineView so
            // ONLY this tile re-renders each second — the per-second tick must
            // never invalidate the whole screen (spec perf contract, and the
            // byte counters alone won't redraw the clock when IPC values
            // repeat).
            TimelineView(.periodic(from: .now, by: 1)) { context in
                StatCard(icon: "clock",
                         iconColor: BirdoTheme.accentSoft,
                         value: durationText(at: context.date),
                         label: "Duration")
            }
            StatCard(icon: "arrow.down",
                     iconColor: BirdoTheme.greenLight,
                     value: Self.formatBytes(vpnVM.bytesReceived),
                     label: "Download")
            StatCard(icon: "arrow.up",
                     iconColor: BirdoTheme.blue,
                     value: Self.formatBytes(vpnVM.bytesSent),
                     label: "Upload")
        }
    }

    /// "MM:SS" or "H:MM:SS" — hours unpadded, min/sec zero-padded, "00:00"
    /// when idle (Android format, exactly).
    private func durationText(at date: Date) -> String {
        guard let since = vpnVM.connectedSince else { return "00:00" }
        let elapsed = max(0, Int(date.timeIntervalSince(since)))
        let hours = elapsed / 3600
        let minutes = (elapsed % 3600) / 60
        let seconds = elapsed % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    /// Android byte format: "N B" below 1024; KB/MB 1 decimal; GB 2 decimals
    /// (e.g. "45.3 MB", "1.20 GB").
    private static func formatBytes(_ bytes: Int64) -> String {
        let b = Double(max(0, bytes))
        if b < 1024 { return "\(Int(b)) B" }
        let kb = b / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024)
    }

    // MARK: - Version Floor Advisory (OPEN-WORK H3)

    /// The warn-only version floor, rendered at last. Placed BELOW the error
    /// banners on purpose: the connect succeeded and traffic is flowing, so
    /// this must never compete with a message about something that failed.
    ///
    /// Deliberately not an `ErrorBanner` and not red for ADVICE. Nothing is
    /// wrong — the user is protected right now — and dressing advice as a
    /// failure trains people to ignore the banner that does mean failure.
    ///
    /// MR-1661: a REQUIRED advisory (the 426 floor) is the exception, as on
    /// Android: red, titled "Update required", and with no Dismiss, because
    /// every connect is refused until the app is updated.
    private func updateAdvisoryBanner(_ advisory: ClientUpdateAdvisory) -> some View {
        let tint = advisory.required ? BirdoTheme.red : BirdoTheme.accentSoft
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.up.circle")
                .birdoFont(18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                if advisory.required {
                    Text("Update required")
                        .birdoFont(13, weight: .semibold)
                }
                // Advice: the server's own words, verbatim — same rule the
                // error banners follow. A refusal: client copy built from the
                // server's versions (UpdateRequiredRefusal).
                Text(advisory.message)
                    .birdoFont(13)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 16) {
                    // The App Store is the ONLY place an iOS user can update
                    // from: `storeURL` uses the server's `updateUrl` only when
                    // it is an App Store link (it has been birdo.app/clients,
                    // right for desktop and a dead end here).
                    if let url = advisory.storeURL {
                        Link("Update", destination: url)
                            .birdoFont(13, weight: .semibold)
                    }
                    if !advisory.required {
                        Button("Dismiss") { vpnVM.dismissUpdateAdvisory() }
                            .birdoFont(13)
                            .foregroundStyle(BirdoTheme.white60)
                    }
                }
            }
        }
        .foregroundStyle(tint)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                .fill(advisory.required ? BirdoTheme.redBg : BirdoTheme.accentBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                .strokeBorder(advisory.required ? BirdoTheme.red.opacity(0.3) : BirdoTheme.accentA(0.3),
                              lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(advisory.required
                            ? "App update required. \(advisory.message)"
                            : "App update available. \(advisory.message)")
    }

    // MARK: - Settings-Blip Banner

    /// Shown while `reapplySettings()` bounces the tunnel (apply-on-change).
    private var reapplyBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .birdoFont(18)
            Text("Applying settings — reconnecting…")
                .birdoFont(13)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(BirdoTheme.accentSoft)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                .fill(BirdoTheme.accentBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                .strokeBorder(BirdoTheme.accentA(0.3), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    // MARK: - Server Selector (Android §3.7)

    private var serverSelector: some View {
        NavigationLink {
            ServerListView()
        } label: {
            BirdoCard(horizontalPadding: 14, verticalPadding: 14) {
                IconRow(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub,
                                         style: .continuous)
                            .fill(BirdoTheme.white05)
                        RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub,
                                         style: .continuous)
                            .strokeBorder(BirdoTheme.hairlineSoft, lineWidth: 1)
                        Text(vpnVM.activeMultiHop?.entry.flag
                            ?? vpnVM.shownServer?.flag ?? "🌐")
                            .birdoFont(22, max: 28)
                    }
                    .frame(width: 44, height: 44)
                } words: {
                    VStack(alignment: .leading, spacing: 2) {
                        if let mh = vpnVM.activeMultiHop {
                            // A live Multi-Hop session shows the SERVER-CONFIRMED
                            // route — `selectedServer` is whatever single node the
                            // user last browsed to and can be entirely unrelated.
                            WholeWordText("\(mh.entry.flag) \(mh.entry.name) → \(mh.exit.flag) \(mh.exit.name)", lines: 1)
                                .birdoFont(15, weight: .semibold)
                                .foregroundStyle(BirdoTheme.onSurface)
                            WholeWordText("Multi-Hop  ·  \(mh.route)", lines: 1)
                                .font(BirdoTheme.Fonts.bodySmall)
                                .foregroundStyle(BirdoTheme.white60)
                        } else if isGuest {
                            // Guests have no per-account server list; what they
                            // browse is the public location list, and the row
                            // must not pretend otherwise.
                            WholeWordText("Browse locations", lines: 1)
                                .birdoFont(15, weight: .semibold)
                                .foregroundStyle(BirdoTheme.onSurface)
                            WholeWordText(guestLocationsSubtitle, lines: 1)
                                .font(BirdoTheme.Fonts.bodySmall)
                                .foregroundStyle(BirdoTheme.white60)
                        } else {
                            // Never the app's own pick for the next connect as
                            // the server of the running VPN.
                            WholeWordText(vpnVM.shownServer?.name ?? RunningRoute.cardWord(vpnVM.tunnelPhase),
                                          lines: 1)
                                .birdoFont(15, weight: .semibold)
                                .foregroundStyle(BirdoTheme.onSurface)
                            if let server = vpnVM.shownServer {
                                // Server load is never shown to users — it
                                // still drives selection, so the subtitle is
                                // the city alone, without a dangling separator.
                                WholeWordText(server.city.isEmpty ? server.country : server.city, lines: 1)
                                    .font(BirdoTheme.Fonts.bodySmall)
                                    .foregroundStyle(BirdoTheme.white60)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } control: {
                    Image(systemName: "chevron.right")
                        .birdoFont(17, weight: .medium)
                        .foregroundStyle(BirdoTheme.white40)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(PressScaleButtonStyle())
        // Android disables the selector only while connecting/disconnecting;
        // browsing while CONNECTED stays allowed (live server switch).
        .disabled(vpnVM.isConnecting)
        .opacity(vpnVM.isConnecting ? 0.5 : 1)
        .accessibilityHint("Select server")
    }

    /// MR-2493: the offer's one tap, "Try <location>". One accessibility
    /// element (the button) whose label names the place and its country.
    /// Scaled with Dynamic Type through `.birdoFont`, never a fixed size, and
    /// the words wrap instead of truncating at the largest sizes.
    private func relayOfferButton(_ offer: RelayOffer) -> some View {
        Button {
            vpnVM.acceptRelayOffer()
        } label: {
            Text(offer.title)
                .birdoFont(14, weight: .semibold)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(BirdoTheme.onSurface)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                        .fill(BirdoTheme.white05)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                        .strokeBorder(BirdoTheme.hairlineSoft, lineWidth: 1)
                )
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityLabel(offer.accessibilityLabel)
        .accessibilityIdentifier("home_relay_offer")
    }

    /// Honest about what is known: the count only after the public list has
    /// actually loaded, never a placeholder number.
    private var guestLocationsSubtitle: String {
        let count = vpnVM.publicLocations.count
        if count > 0 {
            return "\(count) \(count == 1 ? "city" : "cities")"
        }
        return vpnVM.isLoadingPublicLocations ? "Loading…" : "Tap Connect to start"
    }

    // MARK: - Connect CTA (Android §3.4 CompactConnectButton)

    /// `reconnecting`: the session is being brought back (MR-2371). The
    /// button offers Disconnect, enabled, in the busy colours: the pill says
    /// "Reconnecting…", and this is the way out of a recovery that is not
    /// coming back (Android `HomeConnectionModel.ctaModel`).
    private enum ConnectCTA: Equatable { case idle, busy, connected, reconnecting }

    /// What a tap does, from the pure `ConnectAction` (ConnectionPhaseTests).
    private var ctaAction: ConnectAction {
        ConnectAction.resolve(phase: vpnVM.connectionPhase,
                              isSwitching: vpnVM.isSwitching,
                              isConnected: vpnVM.isConnected,
                              isConnecting: vpnVM.isConnecting)
    }

    private var cta: ConnectCTA {
        // A live switch is a busy state — the button must not offer
        // "Disconnect" over a half-torn-down tunnel mid-switch.
        switch ctaAction {
        case .busy: return .busy
        case .connect: return .idle
        case .disconnect: return vpnVM.connectionPhase == .reconnecting ? .reconnecting : .connected
        }
    }

    private var ctaLabel: String {
        if vpnVM.isSwitching { return "Switching…" }
        // Say what the tap will actually do. A guest tapping "Connect" gets a
        // sign-in sheet, and a button that hides that is the kind of thing App
        // Review calls misleading.
        // Not "Sign in to connect" any more: nothing is signed in to. The
        // label has to match what the tap now does, or it re-states the very
        // barrier that was removed.
        if isGuest && cta == .idle { return "Connect" }
        switch cta {
        case .connected, .reconnecting: return "Disconnect"
        case .busy:      return "Connecting…"
        case .idle:      return "Connect"
        }
    }

    /// MR-2371: what Disconnect does while reconnecting, for VoiceOver.
    private var ctaHint: String {
        cta == .reconnecting ? "Stops reconnecting" : ""
    }

    private var connectButton: some View {
        Button(action: handleConnectTap) {
            HStack(spacing: 10) {
                if cta == .busy {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                } else {
                    Image(systemName: "power")
                        .birdoFont(22, weight: .semibold)
                }
                Text(ctaLabel)
                    .birdoFont(16, weight: .semibold)
            }
            .foregroundStyle(Color.white)
            .frame(maxWidth: .infinity, minHeight: 60)
            .background(
                // Gradients can't tween in SwiftUI, and the spec forbids a
                // hard cut — crossfade three cheap layers instead. Idle stays
                // DEEP emerald, connected is the mint fill (green budget).
                ZStack {
                    RoundedRectangle(cornerRadius: BirdoTheme.Radius.card,
                                     style: .continuous)
                        .fill(BirdoTheme.Gradients.connectIdle)
                        .opacity(cta == .idle ? 1 : 0)
                    RoundedRectangle(cornerRadius: BirdoTheme.Radius.card,
                                     style: .continuous)
                        .fill(BirdoTheme.Gradients.connectBusy)
                        .opacity(cta == .busy || cta == .reconnecting ? 1 : 0)
                    RoundedRectangle(cornerRadius: BirdoTheme.Radius.card,
                                     style: .continuous)
                        .fill(BirdoTheme.Gradients.connectConnected)
                        .opacity(cta == .connected ? 1 : 0)
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: BirdoTheme.Radius.card,
                                 style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: BirdoTheme.Radius.card,
                                           style: .continuous))
        }
        .buttonStyle(PressScaleButtonStyle())
        .disabled(cta == .busy)
        .shadow(color: cta == .connected ? BirdoTheme.greenShadow : BirdoTheme.accentA(0.45),
                radius: 16, x: 0, y: 14)
        .animation(anim(BirdoTheme.Motion.decel(BirdoTheme.Motion.emphasis)), value: cta)
        .accessibilityLabel(ctaLabel)
        .accessibilityHint(ctaHint)
    }

    private func handleConnectTap() {
        // The VPN can be on after the app has signed out: Disconnect needs no account.
        if isGuest && ctaAction != .disconnect {
            // Connecting does need an account server-side (per-account
            // WireGuard peer + connection slot), but it does NOT need one the
            // user has to fill in a form for. Mint an anonymous account on the
            // tap -- no email, no password, no typing -- which is what
            // guideline 5.1.1(v) requires: the user enters no personal
            // information to reach a non-account-based feature.
            authVM.provisionAnonymously(reason: .connect)
        } else {
            switch ctaAction {
            case .disconnect:
                // Also while reconnecting (MR-2371): it stops the system's
                // re-dial too (VPNManager.disconnect disarms on-demand first).
                disconnectHapticTick += 1
                vpnVM.disconnect()
            case .connect:
                connectHapticTick += 1
                // Refusals ("Select a server first", device caps, plan gates,
                // offline nodes, 426) land in vpnVM.error → banner above.
                vpnVM.connect()
            case .busy:
                break
            }
        }
    }
}

/// Convert a 2-letter country code to a flag emoji.
/// Module-level on purpose: `ServerInfo.flag` (ServerListView.swift) calls
/// this too — do not move or duplicate it.
func flagEmoji(_ code: String) -> String {
    guard code.count == 2 else { return "🌐" }
    let base: UInt32 = 0x1F1E6
    let chars = code.uppercased().unicodeScalars.compactMap {
        UnicodeScalar(base + $0.value - UnicodeScalar("A").value)
    }
    return String(chars.map { Character($0) })
}
