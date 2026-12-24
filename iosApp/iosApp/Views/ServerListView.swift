import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Server browser — pushed from Home (Android route "servers").
///
/// Layout, strings and sorting follow spec-home-servers-consent.md §4: glass
/// top bar with the FILTERED count, search field, filter pills, first-load
/// skeleton, per-filter empty states, and flat server rows. Deliberate
/// divergences from the Android reference, each flagged inline:
/// - Pull-to-refresh is real here (Android ships only the hint string).
/// - Fetch failures render on THIS screen with a Retry (S2 fix) instead of
///   leaking to the Home banner.
/// - Locked rows carry a plan badge + tap-to-upsell notice, and rows show
///   small high-speed / port-forwarding capability glyphs.
struct ServerListView: View {
    @EnvironmentObject var vpnVM: VpnViewModel
    @EnvironmentObject var authVM: AuthViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The search field's prompt: 14pt at the default size like the field,
    /// scaled (a prompt must stay a `Text`, so it takes a font value).
    @BirdoScaledFontValue(14) private var promptFont: Font

    @State private var searchQuery = ""
    @State private var activeFilter: ServerFilter = .all
    /// Transient snackbar shown when a plan-locked row is tapped. Navigation
    /// to the Subscription screen is intentionally NOT wired here — the nav
    /// graph is owned elsewhere; this surfaces the required plan by name.
    @State private var upsellNotice: String?

    /// The old "Streaming" / "P2P" pills matched NOTHING in production — both
    /// flags were cosmetic and false on every node. They are replaced by the
    /// two capabilities Birdo actually ships: a low-load / high-throughput
    /// node, and inbound port forwarding. Birdo offers no streaming-unblocking
    /// and no P2P servers, so no pill may imply otherwise.
    enum ServerFilter: CaseIterable {
        case all, favorites, highSpeed, portForwarding

        var baseLabel: String {
            switch self {
            case .all:            return "All"
            case .favorites:      return "★ Favorites"
            case .highSpeed:      return "⚡ High-Speed"
            case .portForwarding: return "⇄ Port Forwarding"
            }
        }
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespaces)
    }

    private var favoriteCount: Int {
        vpnVM.servers.reduce(0) { $0 + (vpnVM.favoriteIds.contains($1.id) ? 1 : 0) }
    }

    /// Signed out. The list is still browsable — it just comes from the
    /// PUBLIC endpoint (`GET /vpn/locations`, no auth, no per-user fields)
    /// rather than the per-account `/vpn/servers`, because "which nodes YOUR
    /// plan reaches" is genuinely account data and "where Birdo has servers"
    /// is not (5.1.1(v)).
    private var isGuest: Bool { authVM.isGuest }

    /// A tap on another server was refused because a Multi-Hop session is up.
    private var switchRefused: Bool {
        MultiHopSwitchRefusal.belongsInServerList(error: vpnVM.error, multiHopUp: vpnVM.activeMultiHop != nil)
    }

    private var filteredLocations: [PublicLocation] {
        let query = trimmedQuery
        return vpnVM.publicLocations
            .filter { location in
                query.isEmpty
                    || location.city.localizedCaseInsensitiveContains(query)
                    || location.countryName.localizedCaseInsensitiveContains(query)
                    || location.countryCode.localizedCaseInsensitiveContains(query)
            }
            .sorted {
                if $0.isOnline != $1.isOnline { return $0.isOnline }
                if $0.countryName != $1.countryName { return $0.countryName < $1.countryName }
                return $0.city < $1.city
            }
    }

    private var filteredServers: [ServerInfo] {
        let query = trimmedQuery
        return vpnVM.servers
            .filter { server in
                let matchesSearch = query.isEmpty
                    || server.name.localizedCaseInsensitiveContains(query)
                    || server.country.localizedCaseInsensitiveContains(query)
                    || server.city.localizedCaseInsensitiveContains(query)

                let matchesFilter: Bool = {
                    switch activeFilter {
                    case .all:            return true
                    case .favorites:      return vpnVM.favoriteIds.contains(server.id)
                    case .highSpeed:      return server.isHighSpeed
                    case .portForwarding: return server.isPortForwarding
                    }
                }()

                return matchesSearch && matchesFilter
            }
            .sorted {
                let aFav = vpnVM.favoriteIds.contains($0.id)
                let bFav = vpnVM.favoriteIds.contains($1.id)
                if aFav != bFav { return aFav }
                // Locked nodes (plan too low) sink below usable ones — shown,
                // not hidden, so the user can see what a plan unlocks.
                if $0.accessible != $1.accessible { return $0.accessible }
                if $0.isOnline != $1.isOnline { return $0.isOnline }
                if $0.load != $1.load { return $0.load < $1.load }
                return $0.name < $1.name
            }
    }

    var body: some View {
        let filtered = filteredServers
        let locations = filteredLocations
        ZStack {
            // Pushed-screen contract: opaque black base + own pixel canvas
            // (the root canvas is hidden behind the push transition).
            BirdoTheme.black.ignoresSafeArea()
            PixelCanvasView()

            VStack(spacing: 0) {
                topBar(filteredCount: isGuest ? locations.count : filtered.count)

                VStack(spacing: 0) {
                    searchField
                    // The pills filter per-account facets (favorites, plan
                    // capabilities) that do not exist without an account —
                    // showing them signed out would be four dead controls.
                    if !isGuest { filterPills }

                    if isGuest, let error = vpnVM.publicLocationsError {
                        ErrorBanner(error, icon: "exclamationmark.circle")
                            .padding(.horizontal, BirdoTheme.Spacing.lg)
                            .padding(.top, BirdoTheme.Spacing.sm)
                    }

                    if let error = vpnVM.serversError {
                        // S2 fix: this screen renders its OWN fetch errors —
                        // backend/transport message verbatim, never rephrased.
                        ErrorBanner(error, icon: "exclamationmark.circle")
                            .padding(.horizontal, BirdoTheme.Spacing.lg)
                            .padding(.top, BirdoTheme.Spacing.sm)
                    }

                    if switchRefused {
                        // MR-3155: said here, where the tap was, and above the
                        // list, so it shows however far that is scrolled.
                        ErrorBanner(MultiHopSwitchRefusal.message, icon: "exclamationmark.circle")
                            .padding(.horizontal, BirdoTheme.Spacing.lg)
                            .padding(.top, BirdoTheme.Spacing.sm)
                    }

                    if vpnVM.isLoadingServers && !vpnVM.servers.isEmpty {
                        // Refresh-with-content: thin progress bar, list stays.
                        ThinRefreshBar()
                            .padding(.top, BirdoTheme.Spacing.xs)
                    }

                    if isGuest {
                        guestLocationList(locations)
                    } else {
                        serverList(filtered)
                    }
                }
                // AdaptiveContainer parity (§8): full width on phones,
                // centered column on wide layouts (Stage Manager / iPad).
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .animation(BirdoTheme.Motion.easeStandard(), value: vpnVM.serversError)
            .animation(BirdoTheme.Motion.easeStandard(), value: switchRefused)
            .animation(BirdoTheme.Motion.easeStandard(), value: vpnVM.isLoadingServers)
        }
        // HideNavigationBar is a no-op on macOS, where the system back chevron
        // would otherwise sit in the toolbar beside the top bar's own Back. Not
        // on iOS: hiding the back button there can also stop the swipe back.
        #if os(macOS)
        .navigationBarBackButtonHidden(true)
        #endif
        .modifier(HideNavigationBar())
        .overlay(alignment: .bottom) {
            if let notice = upsellNotice {
                upsellSnackbar(notice)
            }
        }
        // Auto-dismiss the upsell notice; .task(id:) cancels cleanly on
        // re-trigger and on screen exit — no dangling Task to tear down.
        .task(id: upsellNotice) {
            guard upsellNotice != nil else { return }
            try? await Task.sleep(for: .seconds(3.2))
            guard !Task.isCancelled else { return }
            withAnimation(BirdoTheme.Motion.accel()) { upsellNotice = nil }
        }
        // Belt-and-braces for S1: entering the screen kicks a load. The 60 s
        // TTL cache in the VM makes revisits free; the app root owns the
        // canonical login/cold-start trigger.
        .task {
            // Both are no-ops on the wrong side of the session check
            // (loadServers guards on hasSession), so this is one line either
            // way rather than a branch that can drift.
            vpnVM.loadServers()
            if isGuest { vpnVM.loadPublicLocations() }
        }
    }

    // MARK: - Top bar (spec §4.1 item 1)

    private func topBar(filteredCount: Int) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: BirdoTheme.Spacing.sm) {
                Button(action: { dismiss() }) {
                    Image(systemName: "chevron.left")
                        .birdoFont(18, weight: .semibold, max: 24)
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(BirdoTheme.white05))
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleButtonStyle())
                .accessibilityLabel("Back")

                VStack(alignment: .leading, spacing: 1) {
                    Text(isGuest ? "Locations" : "Servers")
                        .birdoFont(17, weight: .semibold)
                        .foregroundStyle(.white)
                        .accessibilityAddTraits(.isHeader)
                    // Filtered count, not the total — Android parity (§4.1).
                    Text(isGuest
                            ? "\(filteredCount) \(filteredCount == 1 ? "location" : "locations")"
                            : "\(filteredCount) servers")
                        .font(BirdoTheme.Fonts.bodySmall)
                        .foregroundStyle(BirdoTheme.onSurfaceMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: {
                    if isGuest {
                        vpnVM.loadPublicLocations(forceRefresh: true)
                    } else {
                        vpnVM.loadServers(forceRefresh: true)
                    }
                }) {
                    Image(systemName: "arrow.clockwise")
                        .birdoFont(17, weight: .medium, max: 24)
                        .foregroundStyle(BirdoTheme.onSurfaceMuted)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(BirdoTheme.white05))
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleButtonStyle())
                .accessibilityLabel("Refresh")
            }
            .padding(.horizontal, BirdoTheme.Spacing.md)
            .padding(.vertical, 6)
            .frame(minHeight: 56)
            // MR-3213: Back clear of the iPad's window buttons, and the row in
            // the content's column (the 560 above), as VPN Settings does.
            .windowControlsClearance()
            .adaptiveColumn(560)

            Rectangle()
                .fill(BirdoTheme.hairlineSoft)
                .frame(height: 1)
        }
        .background(BirdoTheme.glassStrong.ignoresSafeArea(edges: .top))
    }

    // MARK: - Search (spec §4.1 item 2)

    @FocusState private var searchFocused: Bool

    private var searchField: some View {
        HStack(spacing: BirdoTheme.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .birdoFont(18)
                .foregroundStyle(BirdoTheme.onSurfaceFaint)

            TextField(
                "",
                text: $searchQuery,
                prompt: Text(isGuest ? "Search locations…" : "Search servers…")
                    .font(promptFont)
                    .foregroundStyle(BirdoTheme.white40)
            )
            .birdoFont(14)
            .foregroundStyle(.white)
            .tint(BirdoTheme.accentSoft)
            .autocorrectionDisabled()
            .modifier(SearchFieldInput())
            .focused($searchFocused)

            if !searchQuery.isEmpty {
                Button(action: { searchQuery = "" }) {
                    Image(systemName: "xmark")
                        .birdoFont(14, weight: .medium, max: 20)
                        .foregroundStyle(BirdoTheme.white40)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 48)
        .background(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                .fill(BirdoTheme.glassInput)
        )
        .overlay(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                .strokeBorder(
                    searchFocused ? BirdoTheme.accentSoft.opacity(0.6) : BirdoTheme.hairlineSoft,
                    lineWidth: 1
                )
        )
        .animation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.quick), value: searchFocused)
        .padding(.horizontal, BirdoTheme.Spacing.lg)
        .padding(.vertical, 10)
    }

    // MARK: - Filter pills (spec §4.1 item 3)

    private var filterPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: BirdoTheme.Spacing.sm) {
                ForEach(ServerFilter.allCases, id: \.self) { filter in
                    let isActive = filter == activeFilter
                    Button {
                        Haptics.selectionChanged()
                        withAnimation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.quick)) {
                            activeFilter = filter
                        }
                    } label: {
                        Text(pillLabel(for: filter))
                            .birdoFont(12, weight: isActive ? .semibold : .medium)
                            .foregroundStyle(isActive ? BirdoTheme.accent : BirdoTheme.onSurfaceMuted)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(minHeight: 40)
                            .background(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .fill(isActive ? BirdoTheme.accentA(0.22) : BirdoTheme.surface)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .strokeBorder(
                                        isActive ? BirdoTheme.accentA(0.55) : BirdoTheme.hairlineSoft,
                                        lineWidth: 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isActive ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, BirdoTheme.Spacing.lg)
        }
        .padding(.vertical, BirdoTheme.Spacing.xs)
    }

    private func pillLabel(for filter: ServerFilter) -> String {
        // Favorites appends " (N)" when N > 0 — Android parity.
        if filter == .favorites, favoriteCount > 0 {
            return "\(filter.baseLabel) (\(favoriteCount))"
        }
        return filter.baseLabel
    }

    // MARK: - List (spec §4.1 items 4-5)

    private func serverList(_ filtered: [ServerInfo]) -> some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                if vpnVM.isLoadingServers && vpnVM.servers.isEmpty {
                    SkeletonRows()
                } else if filtered.isEmpty {
                    ServersEmptyState(
                        title: emptyTitle,
                        description: emptyDescription,
                        showRetry: vpnVM.servers.isEmpty,
                        onRetry: { vpnVM.loadServers(forceRefresh: true) }
                    )
                } else {
                    ForEach(filtered) { server in
                        ServerRow(
                            server: server,
                            isSelected: server.id == vpnVM.selectedServer?.id,
                            // Connected / Switching bind to the node the tunnel
                            // is ACTUALLY on (captured at connect), never to
                            // selectedServer — otherwise tapping a new server
                            // moved the mint dot before the tunnel switched.
                            // And only once a handshake is proven (MR-974).
                            isConnected: vpnVM.isProtected
                                && server.id == vpnVM.connectedServerId,
                            isSwitching: vpnVM.isSwitching
                                && server.id == vpnVM.selectedServer?.id,
                            isFavorite: vpnVM.favoriteIds.contains(server.id),
                            // Live switch: tapping a different node while
                            // connected reconnects the tunnel to it rather than
                            // just relabelling the UI.
                            onSelect: { vpnVM.selectServerLive(server) },
                            onToggleFavorite: { vpnVM.toggleFavorite(server.id) },
                            onLockedTap: { showUpsell(for: server) }
                        )
                    }
                }
            }
            .padding(.horizontal, BirdoTheme.Spacing.lg)
            .padding(.vertical, BirdoTheme.Spacing.sm)
        }
        // Real pull-to-refresh. The Android empty-state copy already promises
        // it ("Pull down to refresh or tap retry.") — iOS delivers.
        .refreshable { [vpnVM] in
            await Self.awaitServerRefresh(vpnVM)
        }
    }

    /// Kick a forced reload and hold the refresh spinner until it lands.
    /// `loadServers` flips `isLoadingServers` synchronously before its inner
    /// task runs, so polling it cannot miss the fetch.
    private nonisolated static func awaitServerRefresh(_ vm: VpnViewModel) async {
        await vm.loadServers(forceRefresh: true)
        while await vm.isLoadingServers {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: - Guest location list (public, unauthenticated)

    /// Read-only browse of where Birdo runs nodes. Every row is tappable and
    /// every tap raises the sign-in sheet with the honest reason — connecting
    /// needs an account, browsing does not.
    private func guestLocationList(_ locations: [PublicLocation]) -> some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                guestBanner

                if !authVM.hasConsented && vpnVM.publicLocations.isEmpty {
                    // Owner item 41: the list is fetched from Birdo's servers,
                    // and nothing is requested before the privacy disclosure is
                    // accepted ("Not now" users land here). Say so, and offer
                    // the disclosure — accepting loads the list at once.
                    VStack(spacing: 0) {
                        ServersEmptyState(
                            title: "Locations load after you accept the privacy notice",
                            description: "The list comes from Birdo's servers, and the app asks "
                                + "them for nothing until you accept.",
                            showRetry: false,
                            onRetry: {}
                        )
                        PrimaryButton("Review the privacy notice", variant: .secondary, height: 48) {
                            authVM.requestSignIn(.servers)
                        }
                        .frame(maxWidth: 280)
                        .accessibilityIdentifier("servers_review_consent")
                    }
                } else if vpnVM.isLoadingPublicLocations && vpnVM.publicLocations.isEmpty {
                    SkeletonRows()
                } else if locations.isEmpty {
                    ServersEmptyState(
                        title: trimmedQuery.isEmpty
                            ? "No locations available"
                            : "No locations match \"\(trimmedQuery)\"",
                        description: vpnVM.publicLocations.isEmpty
                            ? "Pull down to refresh or tap retry." : nil,
                        showRetry: vpnVM.publicLocations.isEmpty,
                        onRetry: { vpnVM.loadPublicLocations(forceRefresh: true) }
                    )
                } else {
                    ForEach(locations) { location in
                        PublicLocationRow(location: location) {
                            // The connect path was un-gated on Home only; this
                            // row still raised the tabbed registration form,
                            // which is the same wall guideline 5.1.1(v)
                            // rejected. It provisions only; connecting stays
                            // a deliberate second action by the user.
                            authVM.provisionAnonymously(reason: .servers)
                        }
                    }
                }
            }
            .padding(.horizontal, BirdoTheme.Spacing.lg)
            .padding(.vertical, BirdoTheme.Spacing.sm)
        }
        .refreshable { [vpnVM] in
            await Self.awaitPublicLocationRefresh(vpnVM)
        }
    }

    private var guestBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle")
                .birdoFont(14)
                .foregroundStyle(BirdoTheme.accentSoft)
                .accessibilityHidden(true)
            Text("Browsing the network. Set up a free anonymous account to use it \u{2014} no email, no password.")
                .font(BirdoTheme.Fonts.bodySmall)
                .foregroundStyle(BirdoTheme.white60)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                .fill(BirdoTheme.white04)
        )
        .overlay(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                .strokeBorder(BirdoTheme.hairlineSoft, lineWidth: 1)
        )
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("servers_guest_banner")
    }

    /// Same hold-the-spinner shape as `awaitServerRefresh`.
    private nonisolated static func awaitPublicLocationRefresh(_ vm: VpnViewModel) async {
        await vm.loadPublicLocations(forceRefresh: true)
        while await vm.isLoadingPublicLocations {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: - Empty state copy (spec §4.1 item 5; strings verbatim)

    private var emptyTitle: String {
        if activeFilter == .favorites { return "No favorite servers yet" }
        if !trimmedQuery.isEmpty { return "No servers match \"\(trimmedQuery)\"" }
        switch activeFilter {
        case .highSpeed:      return "No high-speed servers right now"
        case .portForwarding: return "No port-forwarding servers right now"
        default:              return "No servers available"
        }
    }

    private var emptyDescription: String? {
        if activeFilter == .favorites { return "Tap the ★ on any server to add it" }
        if vpnVM.servers.isEmpty { return "Pull down to refresh or tap retry." }
        return nil
    }

    // MARK: - Locked-node upsell

    private func showUpsell(for server: ServerInfo) {
        Haptics.notify(.error)
        let message = "This server requires the \(server.minPlan.uppercased()) plan. Upgrade to unlock."
        withAnimation(BirdoTheme.Motion.decel()) { upsellNotice = message }
        AccessibilityNotification.Announcement(message).post()
    }

    private func upsellSnackbar(_ notice: String) -> some View {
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
        .padding(.horizontal, BirdoTheme.Spacing.lg)
        .padding(.bottom, BirdoTheme.Spacing.md)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Public location row (guest shell)

/// A location from the public list. Deliberately carries NO selected /
/// connected / favorite / plan-lock state: none of that exists without an
/// account, and faking it would be the kind of half-signed-in UI that gets
/// read as broken.
private struct PublicLocationRow: View {
    let location: PublicLocation
    let onTap: () -> Void

    init(location: PublicLocation, onTap: @escaping () -> Void) {
        self.location = location
        self.onTap = onTap
    }

    var body: some View {
        Button(action: onTap) {
            IconRow(spacing: 12) {
                Text(location.flag)
                    .birdoFont(24)
                    .accessibilityHidden(true)
            } words: {
                VStack(alignment: .leading, spacing: 2) {
                    WholeWordText(location.city.isEmpty ? location.countryName : location.city, lines: 1)
                        .birdoFont(15, weight: .semibold)
                        .foregroundStyle(BirdoTheme.onSurface)
                    WholeWordText(subtitle, lines: 1)
                        .font(BirdoTheme.Fonts.bodySmall)
                        .foregroundStyle(BirdoTheme.white60)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } control: {
                Text("Set up")
                    .birdoFont(12, weight: .semibold)
                    .foregroundStyle(BirdoTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(BirdoTheme.accentA(0.16)))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 60)
            .background(
                RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                    .fill(BirdoTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                    .strokeBorder(BirdoTheme.hairlineSoft, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous))
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityElement(children: .combine)
        // Says only what the tap does. The action provisions an account; it
        // does NOT select this location -- the authenticated list picks its own
        // default -- and promising otherwise sent a user who tapped Tokyo to
        // whichever node came first, believing they had chosen.
        .accessibilityHint("Sets up an anonymous account so you can use the network")
    }

    /// Country · node count · maintenance, and nothing that needs an account.
    private var subtitle: String {
        var parts: [String] = []
        if !location.countryName.isEmpty { parts.append(location.countryName) }
        parts.append("\(location.count) \(location.count == 1 ? "server" : "servers")")
        if !location.isOnline { parts.append("Maintenance") }
        return parts.joined(separator: "  ·  ")
    }
}

// MARK: - Server row (spec §4.4)

private struct ServerRow: View {
    let server: ServerInfo
    let isSelected: Bool
    /// Tunnel is up AND this is the active node — small mint dot by the name.
    let isConnected: Bool
    /// A live switch to this node is in flight — shows "Switching…" instead of
    /// the connected dot, so the row never claims Protected mid-switch.
    let isSwitching: Bool
    let isFavorite: Bool
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void
    let onLockedTap: () -> Void

    /// A node the current plan can't reach is shown locked — selecting it
    /// would only earn a server-side refusal. `accessible` is server-computed
    /// and authoritative; the client never derives access from minPlan itself.
    private var isLocked: Bool { !server.accessible }
    private var isSelectable: Bool { server.isOnline && !isLocked }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // MR-2486: at the accessibility text sizes the name and what follows
        // it ("Switching…", the plan) are one under the other.
        let large = dynamicTypeSize.isAccessibilitySize
        let nameLine = large
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        IconRow(spacing: 0) {
            // Flag badge
            Text(server.flag)
                .birdoFont(20, max: 26)
                .frame(width: 40, height: 40)
                .background(
                    RoundedRectangle(cornerRadius: BirdoTheme.Radius.sm, style: .continuous)
                        .fill(BirdoTheme.surfaceRaised)
                )
                .accessibilityHidden(true)
        } words: {
            // Name + location
            VStack(alignment: .leading, spacing: 2) {
                nameLine {
                    WholeWordText(server.name, lines: 1)
                        .birdoFont(14, weight: .semibold)
                        .foregroundStyle(isSelectable ? Color.white : BirdoTheme.onSurfaceFaint)

                    if isSwitching {
                        Text("Switching…")
                            .birdoFont(11, weight: .semibold)
                            .foregroundStyle(BirdoTheme.accentSoft)
                            .accessibilityLabel("Switching to this server")
                    } else if isConnected {
                        Circle()
                            .fill(BirdoTheme.green)
                            .frame(width: 6, height: 6)
                            .accessibilityLabel("Connected")
                    }

                    if isLocked {
                        // The badge names the required plan and carries the
                        // "Locked — requires the X plan" a11y label itself.
                        PlanBadge(server.minPlan, locked: true)
                            .fixedSize(horizontal: !large, vertical: true)
                    }
                }

                HStack(spacing: 6) {
                    WholeWordText(locationText, lines: 1)
                        .font(BirdoTheme.Fonts.bodySmall)
                        .foregroundStyle(BirdoTheme.onSurfaceMuted)

                    if server.isHighSpeed {
                        Image(systemName: "bolt.fill")
                            .birdoFont(10)
                            .foregroundStyle(BirdoTheme.onSurfaceFaint)
                            .accessibilityLabel("High-speed server")
                    }
                    if server.isPortForwarding {
                        Image(systemName: "arrow.left.arrow.right")
                            .birdoFont(10)
                            .foregroundStyle(BirdoTheme.onSurfaceFaint)
                            .accessibilityLabel("Supports port forwarding")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, large ? 0 : 12)
        } control: {
            HStack(spacing: 0) {
                Spacer().frame(width: 8)

                // Status column. Server load is never surfaced to users — it is
                // still what `filteredServers` sorts on, so a downed node is the
                // only thing this column has left to say.
                if !server.isOnline {
                    Text("Offline")
                        .birdoFont(12, weight: .medium)
                        .foregroundStyle(BirdoTheme.white40)
                }

                Spacer().frame(width: 6)

                // Favorite star (48pt hit target, 36pt visual)
                Button {
                    Haptics.selectionChanged()
                    onToggleFavorite()
                } label: {
                    Image(systemName: isFavorite ? "star.fill" : "star")
                        .birdoFont(18, max: 26)
                        .foregroundStyle(isFavorite ? BirdoTheme.yellowLight : BirdoTheme.onSurfaceFaint)
                        .symbolEffect(.bounce, value: isFavorite)
                        .frame(width: 36, height: 36)
                        .frame(width: 48, height: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                .fill(isSelected ? BirdoTheme.surfaceRaised : BirdoTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous)
                .strokeBorder(
                    isSelected ? BirdoTheme.accentSoft : BirdoTheme.hairlineSoft,
                    lineWidth: isSelected ? 1.5 : 1
                )
        )
        // 50%-alpha whole row when locked/offline (star stays tappable —
        // favoriting an out-of-plan node is allowed, matching Android).
        .opacity(isSelectable ? 1.0 : 0.5)
        .contentShape(RoundedRectangle(cornerRadius: BirdoTheme.Radius.md, style: .continuous))
        .onTapGesture {
            if isSelectable {
                Haptics.selectionChanged()
                onSelect()
            } else if isLocked {
                onLockedTap()
            }
        }
        .animation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.quick), value: isSelected)
        .accessibilityAddTraits(isSelectable ? .isButton : [])
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var locationText: String {
        server.city.isEmpty ? server.country : "\(server.city), \(server.country)"
    }
}

// MARK: - First-load skeleton (spec §4.1 item 5)

private struct SkeletonRows: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        VStack(spacing: 6) {
            ForEach(0..<6, id: \.self) { _ in
                GhostRow()
            }
        }
        // One shared pulse so the ghosts breathe in unison (0.4 → 0.9, 900 ms).
        .opacity(reduceMotion ? 0.65 : (pulse ? 0.9 : 0.4))
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading servers…")
    }
}

private struct GhostRow: View {
    var body: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.sm, style: .continuous)
                .fill(BirdoTheme.surfaceRaised)
                .frame(width: 44, height: 44)

            // Explicit height: a GeometryReader in a scroll-driven row gets a
            // nil height proposal and would collapse to its ideal size.
            GeometryReader { geo in
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(BirdoTheme.surfaceRaised)
                        .frame(width: geo.size.width * 0.55, height: 14)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(BirdoTheme.surfaceRaised)
                        .frame(width: geo.size.width * 0.35, height: 11)
                }
            }
            .frame(height: 33)

            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(BirdoTheme.surfaceRaised)
                .frame(width: 36, height: 12)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.card, style: .continuous)
                .fill(BirdoTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: BirdoTheme.Radius.card, style: .continuous)
                .strokeBorder(BirdoTheme.Gradients.glassStroke, lineWidth: 1)
        )
    }
}

// MARK: - Empty state (spec §4.1 item 5; BirdoEmptyState port)

private struct ServersEmptyState: View {
    let title: String
    let description: String?
    let showRetry: Bool
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle()
                    .fill(BirdoTheme.surfaceRaised)
                    .frame(width: 64, height: 64)
                Image(systemName: "server.rack")
                    .birdoFont(28, max: 38)
                    .foregroundStyle(BirdoTheme.onSurfaceMuted)
            }
            .accessibilityHidden(true)

            Text(title)
                .birdoFont(16, weight: .semibold)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.top, BirdoTheme.Spacing.lg)

            if let description {
                Text(description)
                    .birdoFont(13)
                    .foregroundStyle(BirdoTheme.onSurfaceMuted)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }

            if showRetry {
                PrimaryButton("Retry", variant: .secondary, icon: "arrow.clockwise", height: 48) {
                    onRetry()
                }
                .frame(maxWidth: 200)
                .padding(.top, BirdoTheme.Spacing.xl)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }
}

// MARK: - Thin indeterminate refresh bar (spec §4.1 item 4)

private struct ThinRefreshBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var slide = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(BirdoTheme.white05)
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(BirdoTheme.greenLight)
                    .frame(width: geo.size.width * 0.3)
                    .offset(x: slide ? geo.size.width : -geo.size.width * 0.3)
            }
        }
        .frame(height: 3)
        .clipped()
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
                slide = true
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Model

/// Lightweight server representation for the iOS app.
struct ServerInfo: Identifiable, Decodable, Equatable, Sendable {
    let id: String
    let name: String
    let country: String
    let countryCode: String
    let city: String
    let load: Int32
    /// Minimum plan required for this node: RECON | OPERATIVE | SOVEREIGN.
    let minPlan: String
    /// Server-computed: does THIS user's plan reach `minPlan`? The backend is
    /// the only authority on access — the client just renders it.
    let accessible: Bool
    let isPremium: Bool
    /// Low-load / high-throughput node. NOT a streaming-unblocking claim.
    let isHighSpeed: Bool
    /// Node supports inbound port forwarding (see PortForwardView).
    let isPortForwarding: Bool
    let isOnline: Bool

    /// Regional-indicator flag for `countryCode`. Computed, never stored, so
    /// decoding is unaffected; falls back to 🌐 on a missing/malformed code.
    var flag: String {
        let code = countryCode.uppercased()
        guard code.count == 2, code.allSatisfy({ $0.isASCII && $0.isLetter }) else { return "🌐" }
        var flag = ""
        for scalar in code.unicodeScalars {
            guard let regional = Unicode.Scalar(0x1F1E6 + scalar.value - Unicode.Scalar("A").value) else {
                return "🌐"
            }
            flag.unicodeScalars.append(regional)
        }
        return flag
    }

    /// Hand-rolled so a missing key degrades to a safe default instead of
    /// throwing and blanking the WHOLE server list. Swift's synthesized
    /// `Decodable` ignores property default values, so this has to be explicit.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        country = try c.decodeIfPresent(String.self, forKey: .country) ?? ""
        countryCode = try c.decodeIfPresent(String.self, forKey: .countryCode) ?? ""
        city = try c.decodeIfPresent(String.self, forKey: .city) ?? ""
        load = try c.decodeIfPresent(Int32.self, forKey: .load) ?? 0
        minPlan = try c.decodeIfPresent(String.self, forKey: .minPlan) ?? "RECON"
        // Default true: an older backend that doesn't emit the field must not
        // lock the user out of every node client-side.
        accessible = try c.decodeIfPresent(Bool.self, forKey: .accessible) ?? true
        isPremium = try c.decodeIfPresent(Bool.self, forKey: .isPremium) ?? false
        isHighSpeed = try c.decodeIfPresent(Bool.self, forKey: .isHighSpeed) ?? false
        isPortForwarding = try c.decodeIfPresent(Bool.self, forKey: .isPortForwarding) ?? false
        isOnline = try c.decodeIfPresent(Bool.self, forKey: .isOnline) ?? true
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, country, countryCode, city, load
        case minPlan, accessible, isPremium, isHighSpeed, isPortForwarding, isOnline
        // DEPRECATED keys `isStreaming` / `isP2p` are still emitted by the
        // backend as hard-coded `false` for already-shipped clients. They are
        // deliberately NOT decoded here: nothing may read them again.
    }
}

/// The pre-select rule (`QuickSelect.bestServer(in:)`) reads these four
/// fields; the conformance lives here, not in QuickSelect.swift, because that
/// file is compiled into the un-hosted test bundle without this view file.
extension ServerInfo: QuickSelectCandidate {}
extension ServerInfo: RelayRetryCandidate {}
