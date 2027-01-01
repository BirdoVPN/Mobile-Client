import Foundation
import Network
import SwiftUI
import NetworkExtension

/// A live Multi-Hop session: the entry/exit pair the SERVER CONFIRMED it
/// installed (never merely the pair we asked for — `MultiHopRouteCheck`
/// enforces that before this is constructed), captured at connect time so
/// every rebuild path redials the same pair and the UI renders the route that
/// actually exists rather than the unrelated single-hop `selectedServer`.
struct MultiHopSession: Equatable, Sendable {
    let entry: ServerInfo
    let exit: ServerInfo
    /// Server-confirmed route string, e.g. "DE -> NL".
    let route: String
}

/// Manages VPN connection state, server list, subscription/plan state,
/// the 30 s heartbeat, speed tests and port forwarding.
///
/// Error surfaces are PER-SCREEN (S2): `error` is the connect-path slot the
/// Home banner renders; `serversError`, `subscriptionError` and
/// `portForwardError` belong to their own screens, so a failed refresh is
/// never invisible or misattributed to Home.
@MainActor
final class VpnViewModel: ObservableObject {
    // MARK: - Connection State
    /// `NEVPNStatus.connected`: the tunnel extension STARTED. Not a handshake —
    /// anything that says "Protected" reads `tunnelPhase` / `isProtected`.
    @Published var isConnected = false
    @Published var isConnecting = false
    /// MR-974: a WireGuard handshake has been PROVEN on the current session —
    /// inbound bytes seen since it came up (`HandshakeLatch`). Android parity:
    /// its UI stays Connecting until the transport probe observes a handshake.
    @Published private(set) var handshakeProven = false
    /// What the UI may claim about the tunnel (MR-974). "Protected" only once
    /// `handshakeProven`; before that a started tunnel reads "Connecting…".
    /// The same while the VPN waits for a new key (`redialPause`): the server
    /// has taken the old one away, so the last proof says nothing about now.
    var tunnelPhase: TunnelPhase {
        TunnelPhase.resolve(isConnected: isConnected,
                            isConnecting: isConnecting,
                            handshakeProven: handshakeProven && redialPause == nil)
    }
    var isProtected: Bool { tunnelPhase == .protected }
    /// Connect-path error. Backend refusals arrive as the server's own words
    /// (`APIError.serverMessage`, the 426 version-floor body) — render
    /// verbatim, never rephrase. A 2xx `{success:false}` refusal arrives as a
    /// `ConnectRefusedError` whose text is keyed on its `refusalReason`
    /// (MR-139; the device cap has its own sentence).
    @Published var error: String?
    /// MR-139: the typed refusal behind the last failed dial, nil when the
    /// last dial failed any other way, and cleared by the live rebuild's other
    /// failures (a refused rebuild, an unconfirmed route, a failed swap) so a
    /// stale "View plans" never sits under their banner. Read only through
    /// `refusalOffersPlans`.
    @Published private(set) var connectRefusal: ConnectRefusedError?
    /// MR-2220: the server's notice on a successful connect (other devices kept
    /// taking the connection). Shown on Home; the tunnel never waits on it.
    @Published private(set) var deviceNotice: DeviceNotice?
    func dismissDeviceNotice() { deviceNotice = nil }

    /// Home offers the plans under the banner: the refusal it shows is a
    /// server outside the plan or the Free allowance used up. Only while that
    /// refusal is still what the banner says. MR-2343: also when the heartbeat
    /// ended the session at the Free allowance's end, while its sentence is
    /// what the banner says.
    var refusalOffersPlans: Bool {
        if let ending = heartbeatEnding, error == ending.message { return ending.offersPlans }
        guard let refusal = connectRefusal, error == refusal.message else { return false }
        return refusal.offersPlans
    }
    /// True while a settings "blip" reconnect is in flight — Home shows
    /// "Applying settings — reconnecting…" off this.
    @Published private(set) var isReapplyingSettings = false
    /// MR-1621: true while the tunnel that WAS up is being brought back (iOS
    /// `.reasserting`, a `.connecting` that follows a live session, and since
    /// MR-2371 a drop the system's on-demand rule is dialling again, until the
    /// new session proves a handshake). Home reads "Reconnecting…" off this
    /// instead of "Protected" / "Connecting…" / "Connection failed". Owned by
    /// `reconnectWatch`.
    @Published private(set) var isReconnecting = false
    /// MR-2371: the session being brought back is all the way down and the
    /// system has not started its re-dial yet (`ReconnectWatch.awaitingRedial`).
    @Published private(set) var isAwaitingRedial = false
    /// MR-2371: the decisions behind the two flags above (Foundation-only,
    /// pinned by ConnectionPhaseTests).
    private var reconnectWatch = ReconnectWatch()
    /// MR-2371: the error a drop put on the banner while the system re-dials.
    /// Cleared once that session is back (`noteHandshake`), so a recovered
    /// tunnel does not sit under "Tunnel failed: …".
    private var recoveringFromError: String?
    /// Review of #634: the "hasn't answered yet" the handshake arm put on the
    /// banner when an armed session stayed fail-closed. Cleared once a
    /// session proves a handshake (`noteHandshake`), so a session that
    /// answers after the window does not sit under it while "Protected", and
    /// when the session ends (`resetSessionState`).
    private var failClosedNotice: String?

    /// MR-1620 / MR-1621: the single named state behind the status pill and the
    /// VoiceOver announcements. Pure mapping lives in `ConnectionPhase`.
    var connectionPhase: ConnectionPhase {
        // MR-2212: the retry and the probe after a dial that never answered
        // are one attempt in progress, not "Disconnected" between two dials.
        // While the app renews a connection that is down, Home offers
        // Disconnect, as while the system brings one back.
        ConnectionPhase.resolve(tunnel: tunnelPhase,
                                isSwitching: isSwitching || (relayRecovery != nil && !isRenewing),
                                isReconnecting: isReconnecting || isRenewing,
                                awaitingRedial: isAwaitingRedial || isRenewing,
                                serverNotAvailable: relayRecovery == .serverNotAvailable,
                                hasError: error != nil)
    }

    /// MR-2371: change the watch and publish what changed.
    private func updateReconnect(_ change: (inout ReconnectWatch) -> Void) {
        change(&reconnectWatch)
        if isReconnecting != reconnectWatch.isReconnecting { isReconnecting = reconnectWatch.isReconnecting }
        if isAwaitingRedial != reconnectWatch.awaitingRedial { isAwaitingRedial = reconnectWatch.awaitingRedial }
        if !reconnectWatch.isReconnecting {
            // What "Connect Multi-Hop" said meanwhile goes with it.
            if recoveringFromError == Self.pairNeedsNetwork, error == recoveringFromError { error = nil }
            recoveringFromError = nil
        }
    }

    // MARK: - Servers
    @Published var servers: [ServerInfo] = []
    @Published var selectedServer: ServerInfo? {
        // MR-2212: whatever sets the selection makes it the user's, unless the
        // client's own pick marks it `.automatic` straight after. MR-2493: a
        // new selection also retires any offer of another location.
        didSet { selectionOrigin = .user; relayOffer = nil }
    }
    /// MR-2212: who chose `selectedServer`. `.automatic` only right after the
    /// client's own pick (the pre-select on load, the launch auto-connect);
    /// every other assignment, a revert included, reads `.user`, the side on
    /// which the automatic retry never leaves the country.
    private(set) var selectionOrigin: SelectionOrigin = .user
    @Published var favoriteIds: Set<String> = []
    @Published var isLoadingServers = false
    /// S2 fix: the Servers screen renders THIS (with a retry affordance)
    /// instead of the shared connect slot — a failed refresh used to be
    /// indistinguishable from an empty fleet, with the error text surfacing
    /// later on the Home tab.
    @Published var serversError: String?

    // MARK: - Public locations (guest shell — GET /vpn/locations, no auth)
    /// The browsable, per-account-free location list shown when signed out.
    /// Separate from `servers` on purpose: these carry no `accessible` flag,
    /// no ids the connect path could use, and must never be mistaken for
    /// connectable nodes.
    @Published private(set) var publicLocations: [PublicLocation] = []
    @Published private(set) var isLoadingPublicLocations = false
    @Published var publicLocationsError: String?

    // MARK: - Subscription (GET /vpn/stats — the canonical plan source)
    @Published private(set) var subscription: VpnStats?
    @Published private(set) var isLoadingSubscription = false
    @Published var subscriptionError: String?

    // MARK: - Stats
    @Published var bytesReceived: Int64 = 0
    @Published var bytesSent: Int64 = 0
    /// Wall-clock start of the current session. Drive the Duration readout
    /// with `TimelineView(.periodic(from:by:1))` off this date — the stats
    /// timer only republishes byte counters, and identical IPC values must
    /// not be what keeps the clock ticking.
    @Published var connectedSince: Date?
    /// Id of the node the tunnel is ACTUALLY on (captured at .connected), so the
    /// UI never paints the Connected dot on a server the user merely tapped. nil
    /// unless a live session exists. (Review #3 — the live-switch truth fix.)
    @Published private(set) var connectedServerId: String?
    /// MR-2373: the BirdoShield FLEET gate the current session was dialled
    /// under (`VPNConnectionConfig.dialedShieldGate`), or nil when it is not
    /// known. A gate the server flips while connected does not re-dial (owner
    /// 2026-11-20); VPN Settings reads this to say "Applies when you next
    /// connect" (`BirdoShieldGate.row(preference:available:customDns:sessionGate:)`).
    /// Written only through `setSessionShieldGate`, which also persists it with
    /// the session's key, and restored at launch for the restored key (review
    /// of #674, M1: the tunnel extension outlives the app).
    @Published private(set) var sessionShieldGate: Bool?
    /// The live Multi-Hop session, if any — nil for single-hop sessions.
    /// Drives Home's "Protected · Multi-Hop" surfaces (status pill, server
    /// card, globe focus) and forces the rebuild paths to preserve — or
    /// explicitly refuse to break — the pair instead of silently downgrading
    /// to single-hop. Like `activeKeyId`, it deliberately survives a transient
    /// OS `.disconnected` (the same session may resume); it is cleared by
    /// `resetSessionState()` (user disconnect / sign-out / dead tunnel), on
    /// any fresh single-hop `connect()`, and on a failed multi-hop dial.
    @Published private(set) var activeMultiHop: MultiHopSession?
    /// True from the start of a live server switch until the new node reaches
    /// .connected (or the switch fails), so Home shows "Switching…" instead of a
    /// premature "Protected" over the new name.
    @Published private(set) var isSwitching = false

    /// OPEN-WORK H3 — the warn-only version floor, finally rendered.
    ///
    /// Set from `clientUpdate` on any successful connect and CLEARED on any
    /// connect that does not carry one, so lifting the floor server-side
    /// removes the banner on the user's next connect with no app release.
    /// Dismissal is per-version (see `dismissUpdateAdvisory`): dismissing it
    /// once must not silence a LATER, higher floor.
    ///
    /// MR-1661: also set by a connect REFUSED below the floor (426), as a
    /// `required` advisory carrying the server's versions — that one cannot be
    /// dismissed, because every connect is refused until the app is updated.
    @Published private(set) var updateAdvisory: ClientUpdateAdvisory?

    /// Floors the user has already dismissed. Keyed by `minVersion`, not by a
    /// bare bool — a raised floor is new information and says so again.
    @AppStorage("dismissedUpdateFloors") private var dismissedFloorsRaw = ""

    // MARK: - Version floor advisory (OPEN-WORK H3)

    /// Record the advisory from a connect response, unless this exact floor has
    /// already been dismissed. A connect WITHOUT an advisory clears it — that is
    /// how the banner disappears when the owner lowers or unsets the floor.
    private func applyUpdateAdvisory(_ advisory: ClientUpdateAdvisory?) {
        guard let advisory, advisory.isRenderable else {
            updateAdvisory = nil
            return
        }
        updateAdvisory = dismissedFloors.contains(advisory.minVersion) ? nil : advisory
    }

    /// Dismiss the CURRENT floor only. A later, higher floor is new information
    /// and must be allowed to show itself again.
    func dismissUpdateAdvisory() {
        // A required update mirrors the server refusing connects (Android
        // UpdateViewModel.dismiss: the one banner that cannot be dismissed).
        if updateAdvisory?.required == true { return }
        guard let floor = updateAdvisory?.minVersion, !floor.isEmpty else {
            updateAdvisory = nil
            return
        }
        var floors = dismissedFloors
        floors.insert(floor)
        // Bounded: a user who keeps an install across many floors must not grow
        // this without limit. Newest kept, oldest dropped — an old floor the
        // client is now above can never be re-advised anyway.
        dismissedFloorsRaw = floors.sorted().suffix(20).joined(separator: ",")
        updateAdvisory = nil
    }

    /// MR-1661: a connect refused below the floor (426) raises the required
    /// banner from the server's `details`, with the App Store button. Every
    /// other error leaves the banner alone. Not filtered by `dismissedFloors`:
    /// advice can be dismissed, a refusal cannot.
    private func showUpdateRequired(after error: Error) {
        guard let refusal = error as? UpdateRequiredRefusal else { return }
        updateAdvisory = refusal.advisory
    }

    /// MR-139: remember the typed refusal a dial failed with (nil for any
    /// other failure), so Home can offer what its reason asks for.
    private func noteRefusal(after error: Error) {
        connectRefusal = error as? ConnectRefusedError
    }

    /// MR-2287: count a failed dial by its reason, when it is one the failure
    /// counts cover (`DialFailure(dialError:)`). A no-op unless the user opted
    /// in, which no build offers yet (`FailureCounts`). The code, not the
    /// message: the message can carry server text.
    private func noteDialFailure(after error: Error) {
        guard let failure = DialFailure(dialError: error) else { return }
        debugLog("[VpnViewModel] dial failed (%@)", failure.rawValue)
        FailureCounts.shared.record(failure)
    }

    private var dismissedFloors: Set<String> {
        Set(dismissedFloorsRaw.split(separator: ",").map(String.init).filter { !$0.isEmpty })
    }

    // MARK: - Features
    /// Whether a bilateral ML-KEM PSK was actually derived for this connection
    /// (BirdoPQManager mode). Not shown on Home: the Quantum chip is gone on
    /// every client (MR-1518).
    @Published var quantumActive = false
    /// REAL kill-switch state (VPNManager.killSwitchState: the on-demand
    /// Connect rule and includeAllNetworks as the system profile holds them).
    /// Snapshotted on every status transition and after every kill-switch
    /// save (MR-975). This — not the Settings preference — is what decides
    /// whether the UI may claim traffic is being blocked or held.
    @Published private(set) var killSwitchSystem: KillSwitchSystemState? {
        didSet {
            var loss = killSwitchLoss
            loss.reads(killSwitchSystem, sessionUp: isConnected && !isTearingDownForRedial)
            if loss != killSwitchLoss { killSwitchLoss = loss }
        }
    }
    /// The running session had the kill switch and has it no more, for Home.
    @Published private(set) var killSwitchLoss = KillSwitchLoss()
    var killSwitchArmed: Bool { killSwitchSystem?.isArmed ?? false }

    /// P1-ios-redial-loop-blackhole: the tripped circuit-breaker record left by
    /// the tunnel extension, or nil.
    ///
    /// Non-nil means: automatic re-dials for that node have been stopped, the
    /// kill switch has been disarmed and traffic is flowing again. Home renders
    /// `TunnelCircuitBreaker.userMessage(for:)` off this — deliberately its own
    /// slot rather than the shared `error` string, because the OS `.disconnected`
    /// that `failOpenAndStop()` provokes lands milliseconds later and would
    /// overwrite a message written into `error`.
    @Published private(set) var breakerTrip: TunnelBreakerRecord?

    // MARK: - Port Forwarding
    @Published var portForwards: [PortForwardEntry] = []
    @Published private(set) var isLoadingPortForwards = false
    /// Per-screen error surface for the Port Forwarding screen (S2 pattern).
    @Published var portForwardError: String?

    // MARK: - Hooks
    /// Fired when any call in this model dies with `APIError.unauthorized`
    /// (single-flight refresh exhausted). The app root wires this to
    /// `authVM.logout()` — without it a user with a stale refresh token stays
    /// "logged in" forever while every call fails into empty screens (S3).
    var onUnauthorized: (() -> Void)?

    // MARK: - Private
    private let api: APIClient
    private let vpnManager: VPNManager
    private let keychain: KeychainService

    /// One more with every sign-out (`resetForLogout`). A dial keeps the number
    /// it began with, so its answer knows whether that account is still signed
    /// in (`releaseUnused`).
    private var accountGeneration: UInt64 = 0

    /// AuthViewModel's signed-in state (`isLoggedIn`), wired by the app root
    /// (ContentView) with the other hooks. Until it is wired: signed out, so
    /// nothing account-scoped goes out early. The root's launch load runs from
    /// a `.task`, after that wiring.
    var isSignedIn: @MainActor () -> Bool = { false }

    /// Is there a session to authenticate WITH?
    ///
    /// Guest-shell guard (5.1.1(v)): with no account the app still shows Home,
    /// the location list and every setting, so these screens keep calling
    /// `loadServers()` / `refreshSubscription()` on appear. Firing those
    /// without a token would spend requests to earn a 401 and paint a "Session
    /// expired" error over a user who never had a session.
    ///
    /// AuthViewModel's signed-in state decides, not the keychain alone
    /// (`AccountSession`, GuestAccess.swift): after a fresh install's clean-up
    /// could not finish (`InstallIdentity.Outcome.cleanupIncomplete`) the
    /// keychain still holds the PREVIOUS install's tokens while the app runs
    /// signed out, and these loads sent them.
    var hasSession: Bool {
        AccountSession.allowsAccountCalls(
            signedIn: isSignedIn(),
            keychainHoldsToken: keychain.accessToken != nil || keychain.refreshToken != nil)
    }

    // How long to wait for the first inbound byte before declaring the tunnel
    // dead lives in `HandshakeArm` (15 s, fresh dials only), beside the live
    // rebuild's probe-then-revert window in `LiveRebuildProbe` (18 s). Two
    // windows, one file: they were a single value until bug (B) of #350's
    // review, and this file is not one of BirdoVPNTests' sources, so only
    // there can the difference — or the fail-open decision either of them
    // ends in — be asserted at all.
    // `nonisolated(unsafe)` so the nonisolated `deinit` below can still invalidate
    // the Timers (Swift 6 forbids touching MainActor-isolated non-Sendable state
    // from deinit). Every read/write outside deinit is on the main actor.
    nonisolated(unsafe) private var statsTimer: Timer?
    nonisolated(unsafe) private var heartbeatTimer: Timer?

    /// MR-2343: the Free plan's grace notice the last heartbeat asked for
    /// (`QuotaGrace`), shown on Home while connected. Dropped with the session.
    @Published private(set) var quotaGrace: QuotaGrace?
    /// MR-2343: when the session last heard a `valid: true` beat, for the reap
    /// inference (`HeartbeatPolicy.reapWindow`). Set when its heartbeat starts.
    private var lastHeartbeatOkAt: Date?
    /// MR-2343: one quiet rebuild per window after a reap.
    private var heartbeatRebuildBudget = HeartbeatRebuildBudget()
    /// MR-2343: the ending the heartbeat last put on the banner (`refusalOffersPlans`).
    private var heartbeatEnding: HeartbeatEnding?

    /// MR-974: the per-session proof behind `handshakeProven`. Reset when a
    /// session comes up from down or goes down, and when a live rebuild puts a
    /// different peer under the running session; fed by every place that
    /// samples the extension's counters (the stats timer, the handshake arm,
    /// the rebuild probe).
    private var handshakeLatch = HandshakeLatch()

    /// Server-side handle of the live connection (`keyId` from the connect
    /// response). Persisted so a relaunch while the tunnel extension is still
    /// up can release the slot on the next user disconnect. Without this,
    /// every iOS disconnect leaked the user's connection slot until server
    /// eviction — fatal on the free tier's single slot, where the phantom
    /// session then refused the user's own reconnects.
    private(set) var activeKeyId: String?
    private static let lastKeyIdDefaultsKey = "last_key_id"
    /// MR-2524 review F1: the key whose route (server, pick, Multi-Hop pair)
    /// this process holds in memory: the one it dialled (`setActiveKeyId`),
    /// or a kept route it matched after a cold start. Any other session's
    /// rebuild or move waits for its route or ends; it never dials a guess.
    private var routeKeyId: String?
    /// The route kept for `activeKeyId` by the process that dialled it
    /// (`keepHeartbeatRoute`), loaded at a cold start and matched against the
    /// server list once it has loaded (`heartbeatRouteKnowledge`). Also the
    /// last VPN's while another server is selected (`setRouteAside`).
    private var keptRoute: HeartbeatRoute?
    private static let lastRouteDefaultsKey = "last_heartbeat_route"
    /// Review D1: when this process first waited for the server list to match
    /// `keptRoute` against (`HeartbeatRouting.waitingForList`).
    private var routeWaitSince: Date?
    /// A dial of the app's own waits for the server's answer. Until then
    /// `activeKeyId` still names the session before it.
    private var appDialWaits = false
    /// What becomes of a changed setting that the running VPN does not use yet
    /// (`RunningRoute.SettingsStep.note`). Home and the settings screens show it
    /// until the setting applies or the VPN is dialled again.
    @Published private(set) var settingsNote: String?

    /// REBUILD (Mobile-Client #159): an in-place live rebuild is in flight.
    /// Re-entrancy guard for `rebuildLive`; also suppresses the generic
    /// post-`.connected` handshake arm, whose no-handshake teardown would
    /// otherwise race the rebuild's own revert.
    private var isRebuildingLive = false

    /// REBUILD (#351): a disconnect-first path has stopped the live tunnel and
    /// is waiting for that teardown to land before it re-dials.
    ///
    /// `isConnecting` cannot express this state — `handleStatusChange` CLEARS
    /// it on `.disconnecting` and `.disconnected`, the exact transitions
    /// `awaitTeardown()` waits for — so for the whole ~5 s wait every entry
    /// point read "idle" and a second dial minted a second server-side peer for
    /// the same device. Owned by the sites in `RedialTeardownSite`, read
    /// only through `TunnelDialGate`, and deliberately NOT cleared by
    /// `resetSessionState()`: a user disconnect landing inside the window would
    /// otherwise re-open the very gap this closes.
    private var isTearingDownForRedial = false

    /// A-H15 / MR-2212: the one automatic relay retry. Refilled on a
    /// user-initiated connect and on the first inbound bytes, so a failed
    /// retry can never loop: at most one extra attempt per connect.
    /// MR-2624: shared with a live switch's retry; also refilled by a live
    /// switch or a pair of the user's own and by a rebuild's new peer that
    /// answered.
    private var relayRetryBudget = RelayRetryBudget()
    /// MR-2624: the live-switch retries made and answered, for the log only.
    private var liveSwitchRetryCounts = LiveSwitchRetryCounts()
    /// Bumped by `disconnect()` and by a user-initiated `connect()`, so a
    /// retry or a probe waiting out its teardown (or its answer) stands down
    /// when the user acts in that window. Also by a sign-out, an account
    /// deletion, (MR-2624) a live switch of the user's own, a pair picked on
    /// the Multi-Hop screen and a disconnect-first rebuild. A dial that is out
    /// asks it too (`standing(of:)`), and so does a live rebuild (`isOver`).
    private var relayRetryGeneration = 0
    /// How many dials have begun.
    private var dialsBegun = 0
    /// MR-2212: Home's "Trying another server…" / "Checking the connection…"
    /// (`RelayRecovery`). Never a reason to dial or not; only what is shown,
    /// and how long iOS is asked to let the app run (`isRedialling`).
    @Published private(set) var relayRecovery: RelayRecovery?
    /// The server has put off a request for a new key, and the running VPN waits
    /// for the next one (`redialInPlace`). Set from the first such answer until
    /// the VPN is renewed or the attempt is over.
    @Published private var redialPause: RedialPause?
    /// The server the user chose during that wait. The next request goes there.
    private var redialPick: ServerInfo?
    /// The app had to stop the tunnel to renew the connection and dials until the
    /// VPN is back (`Renewal`).
    @Published private var renewal: Renewal?
    /// MR-2493 (design §3.2 step 4): the one tap Home offers beside `error`
    /// after a location the user picked did not answer and no relay in its
    /// city or country could be tried, or the one retry there did not answer
    /// either (`RelayRetry.offer`, from a fresh list).
    /// Never acted on by itself: only `acceptRelayOffer`, the user's tap,
    /// dials it. Retired by any dial, a disconnect and a new selection, and
    /// shown only while its own message is the one on screen.
    @Published private(set) var relayOffer: RelayOffer?
    /// MR-2212: the relay address the last single-hop dial was given by
    /// `/vpn/connect`, for the TCP probe after a dial that never handshaked.
    /// Memory only, never logged.
    private var lastDialRelayHost: String?

    /// REBUILD (#351): a live rebuild's revert has put the OLD peer back on the
    /// RUNNING session and the `.connected` that restore raises has not been
    /// consumed yet. Holds the session's on-demand rule as it was read before
    /// the restore started; nil when no restored peer is awaited.
    ///
    /// Consumed by `handleStatusChange(.connected)` — the transition itself, so
    /// exactly one arm can inherit it — and dropped on `.disconnected` /
    /// `.invalid` and in `resetSessionState()`, because a marker that outlived
    /// its session would misdescribe the NEXT one. Without it the post-connect
    /// arm treated a restored peer as a fresh dial and could tear down — and
    /// disarm — a session that had been protected the whole time. The decision
    /// itself is `HandshakeArm.noHandshakeOutcome`.
    private var restoredRuleAwaitingConnected: OnDemandRuleReading?

    /// The on-demand rule as the VPN profile holds it now.
    private var onDemandRule: OnDemandRuleReading {
        OnDemandRuleReading(redialsOnDrop: vpnManager.killSwitchState?.redialsOnDrop)
    }

    /// MR-1948: the earliest the launch auto-connect may ask `/connect` again,
    /// after the server refused a dial with a RETRYABLE 503
    /// (`RetryableConnectRefusal`: `psk_delivery_unavailable` or
    /// `quota_check_unavailable`, `details.retryAfterSeconds` clamped to
    /// [1 s, 10 min], 30 s when absent). Set by `holdAutomaticDials(after:)` on
    /// every dial path that hears it, read only by `autoConnectIfEnabled()` —
    /// the one connect-route dial this client makes without a tap (see
    /// `AutoDialHold`). A user tap is never held. Cleared on `.connected`.
    private var autoDialNotBefore: Date?

    private static let heartbeatInterval: TimeInterval = 30

    /// The phone's own network, for a tap while the system brings the VPN back
    /// (`ServerPick`). A path that needs a connection first is one too: the VPN
    /// is that connection.
    private let phonePath = NWPathMonitor()
    private var phoneHasNetwork: Bool { phonePath.currentPath.status != .unsatisfied }

    init(api: APIClient = .shared,
         vpnManager: VPNManager = .shared,
         keychain: KeychainService = .shared) {
        self.api = api
        self.vpnManager = vpnManager
        self.keychain = keychain

        // Load persisted favorites
        if let ids = UserDefaults.standard.stringArray(forKey: "favorite_servers") {
            favoriteIds = Set(ids)
        }

        // On the main queue, where it is read.
        phonePath.start(queue: .main)

        // Reclaim the connection handle across a process restart: the tunnel
        // extension outlives the app, so the session this handle names may
        // still be up right now.
        activeKeyId = UserDefaults.standard.string(forKey: Self.lastKeyIdDefaultsKey)
        // MR-2524 review F1: and the route it was dialled on, for that key only.
        keptRoute = activeKeyId.flatMap { storedRoute(for: $0) }
        // MR-2373 (review of #674, M1): and the BirdoShield gate THAT session
        // was dialled under, so VPN Settings keeps its note after a relaunch.
        // Bound to the restored key: any other session reads unknown.
        sessionShieldGate = BirdoShieldGate.SessionGateRecord.restore(keyId: activeKeyId)

        // Observe VPN status
        vpnManager.onStatusChange = { [weak self] status in
            Task { @MainActor in
                self?.handleStatusChange(status)
            }
        }
        // MR-975: a kill-switch toggle changes no tunnel status, so take the
        // saved state from VPNManager when the save lands.
        vpnManager.onKillSwitchStateChange = { [weak self] state in
            Task { @MainActor in
                self?.killSwitchSystem = state
                // MR-2371: read fresh from the system. A drop nothing will
                // dial again (the VPN or On Demand turned off in iOS
                // Settings) is not "Reconnecting…".
                self?.updateReconnect { $0.systemChanged(redialsOnDrop: state?.redialsOnDrop ?? false) }
            }
        }

        // A trip recorded while the app was suspended (or not running at all)
        // is only actionable once we are here. Cold start is one of the four
        // places the fail-open fires — see `checkCircuitBreaker()`.
        checkCircuitBreaker()
    }

    // MARK: - Server Management

    /// Last-fetched server list cache. Mirrors the Android 60-second TTL
    /// in `BirdoRepository` so rapid screen revisits don't hammer the API
    /// or churn the radio. Pass `forceRefresh: true` from a pull-to-refresh
    /// gesture to bypass the TTL.
    private var serverCacheTimestamp: Date?
    private static let serverCacheTTL: TimeInterval = 60

    func loadServers(forceRefresh: Bool = false) {
        // Guest shell: /vpn/servers is per-account (JwtAuthGuard + a plan-derived
        // `accessible` flag), so signed out there is nothing to fetch. The
        // browsable list a guest gets is `loadPublicLocations()`.
        guard hasSession else { return }
        if !forceRefresh,
           !servers.isEmpty,
           let ts = serverCacheTimestamp,
           Date().timeIntervalSince(ts) < Self.serverCacheTTL {
            return
        }
        guard !isLoadingServers else { return }
        isLoadingServers = true
        serversError = nil
        Task {
            defer { isLoadingServers = false }
            do {
                let list = try await api.fetchServers()
                servers = list
                serverCacheTimestamp = Date()
                // First the route of a VPN that runs already, then the app's
                // own pick, which is only for the next connect.
                putRouteBack()
                // Mirror the Android `loadServers()`: pre-select the best usable
                // node. Without this nothing ever assigns `selectedServer`, so a
                // fresh install's first Connect tap always failed with
                // "Select a server first". Never auto-select an out-of-plan or
                // offline node — the backend would refuse the connect anyway.
                // Lowest load, not first-in-list: the list is name-sorted, so
                // `.first` sent every user to Amsterdam (K10). TWIN of the
                // auto-connect-on-launch path below; QuickSelectGuardTest
                // fails if either site stops using QuickSelect.
                if selectedServer == nil {
                    selectedServer = QuickSelect.bestServer(in: list)
                    selectionOrigin = .automatic
                }
                // A setting that waited for the route applies now.
                applyQueuedReapply()
            } catch {
                serversError = error.localizedDescription
                reportUnauthorized(error)
            }
        }
    }

    /// Last-fetched public-location cache (same 60 s TTL as `servers`).
    private var publicLocationsTimestamp: Date?

    /// Fetch the unauthenticated location list for the guest shell.
    ///
    /// Deliberately survives sign-out (`resetForLogout` leaves it alone): it is
    /// public data with nothing of the previous account in it, and dropping it
    /// would blank the list the signed-out user is looking at.
    func loadPublicLocations(forceRefresh: Bool = false) {
        // Owner item 41: NOTHING is fetched before the user accepts the privacy
        // disclosure — this public, unauthenticated list included. It used to
        // load on the first frame, behind the consent screen, and again for a
        // user who chose "Not now". Guarded HERE, at the request site, so no
        // caller (Home, the location list, pull-to-refresh, the app root) can
        // forget; the app root loads it the moment consent is accepted.
        guard ConsentRecord.hasAcceptedCurrent(in: .standard) else { return }
        if !forceRefresh,
           !publicLocations.isEmpty,
           let ts = publicLocationsTimestamp,
           Date().timeIntervalSince(ts) < Self.serverCacheTTL {
            return
        }
        guard !isLoadingPublicLocations else { return }
        isLoadingPublicLocations = true
        publicLocationsError = nil
        Task {
            defer { isLoadingPublicLocations = false }
            do {
                publicLocations = try await api.fetchPublicLocations()
                publicLocationsTimestamp = Date()
            } catch {
                // No `reportUnauthorized` here: this call sends no credentials,
                // so a failure can never mean "your session died" — mapping it
                // to a logout would sign a user out over a flaky network.
                publicLocationsError = error.localizedDescription
            }
        }
    }

    func selectServer(_ server: ServerInfo) {
        // Defence in depth: the list renders out-of-plan nodes locked and inert,
        // so reaching here means a caller bypassed that. The backend would
        // refuse the connect anyway.
        guard server.accessible else { return }
        // The pick is for the next connect. iOS can still start the last VPN
        // again by itself, and that one goes to its own server.
        if server.id != selectedServer?.id, activeMultiHop == nil,
           let keyId = activeKeyId, routeKeyId == keyId {
            setRouteAside(storedRoute(for: keyId))
        }
        selectedServer = server
    }

    func toggleFavorite(_ serverId: String) {
        if favoriteIds.contains(serverId) {
            favoriteIds.remove(serverId)
        } else {
            favoriteIds.insert(serverId)
        }
        UserDefaults.standard.set(Array(favoriteIds), forKey: "favorite_servers")
    }

    // MARK: - Subscription / Plan Gating

    private var subscriptionFetchedAt: Date?
    private static let subscriptionCacheTTL: TimeInterval = 30

    /// Refresh the canonical plan/usage snapshot. 30 s client cache mirrors
    /// Android's repository: tab-focus refreshes ride the cache; the Limit
    /// screen's "Refresh usage" and voucher-success paths pass `force: true`.
    func refreshSubscription(force: Bool = false) {
        guard hasSession else { return }
        if !force,
           subscription != nil,
           let ts = subscriptionFetchedAt,
           Date().timeIntervalSince(ts) < Self.subscriptionCacheTTL {
            return
        }
        guard !isLoadingSubscription else { return }
        isLoadingSubscription = true
        subscriptionError = nil
        Task {
            defer { isLoadingSubscription = false }
            do {
                subscription = try await api.fetchVpnStats()
                subscriptionFetchedAt = Date()
            } catch {
                // Keep any cached snapshot — a refresh failure must never
                // downgrade a paid user's UI to RECON.
                subscriptionError = error.localizedDescription
                reportUnauthorized(error)
            }
        }
    }

    /// A forced /vpn/stats fetch the caller can AWAIT (MR-2120), for a decision
    /// that must not run on the cached snapshot: resuming a purchase straight
    /// after sign-in, while a guest's snapshot is still nil. Publishes the
    /// snapshot as `refreshSubscription` does and returns it; nil when there is
    /// no session or the fetch failed (the cached snapshot is kept).
    func fetchSubscriptionNow() async -> VpnStats? {
        guard hasSession else { return nil }
        do {
            let fresh = try await api.fetchVpnStats()
            subscription = fresh
            subscriptionFetchedAt = Date()
            subscriptionError = nil
            return fresh
        } catch {
            subscriptionError = error.localizedDescription
            reportUnauthorized(error)
            return nil
        }
    }

    /// Server-truth plan slug, uppercased. "RECON" until /vpn/stats answers —
    /// locks render closed rather than flashing premium features open.
    var currentPlan: String { (subscription?.plan ?? "RECON").uppercased() }
    // Multi-Hop and Port Forwarding gate on `SettingsViewModel.planHas`
    // (MR-1517: the server's plan table, else the built-in one), never on a
    // plan name here.

    // MARK: - Connection

    /// - Parameter userInitiated: `true` for anything the user asked for (the
    ///   Home CTA, a live server switch, a settings blip). Those CLEAR the
    ///   circuit breaker before dialling, which is the guarantee that a bug in
    ///   the breaker can never do worse than delay an automatic re-dial — a
    ///   manual tap always connects. `autoConnectIfEnabled()` passes `false`;
    ///   auto-connect re-dialling straight into a tripped node is the loop
    ///   wearing a different hat.
    func connect(userInitiated: Bool = true) {
        // Defence in depth: Home routes a signed-out tap to the sign-in sheet
        // and never reaches here. Connecting genuinely needs an account — the
        // server mints a per-account WireGuard peer and holds a connection
        // slot — so refuse rather than dial into a guaranteed 401.
        guard hasSession else {
            error = "Sign in to connect."
            return
        }
        guard let server = selectedServer else {
            error = "Select a server first"
            return
        }
        // Re-entrancy guard, matching the Android VpnViewModel: a second tap
        // while a connect is already in flight mints a second tunnel session
        // (and a second server-side peer) for the same device. Asked of
        // `TunnelDialGate` rather than of `isConnecting`, which goes FALSE for
        // the several seconds a disconnect-first teardown takes to land (#351)
        // — one decision, read the same way by every entry point (#336).
        guard TunnelDialGate.mayStartDial(isConnecting: isConnecting,
                                          isRebuildingLive: isRebuildingLive,
                                          isTearingDownForRedial: isTearingDownForRedial) else { return }
        if userInitiated {
            clearCircuitBreaker()
            // MR-2212: a new connect of the user's own: one retry again, and
            // any retry or probe still out from the last one stands down.
            relayRetryBudget.refill()
            relayRetryGeneration &+= 1
            relayRecovery = nil
            renewal = nil
        }
        // MR-2371: a dial of the app's own is a first connect, not the
        // system bringing an earlier session back, and it reads the settings
        // itself, so nothing kept for a rebuild is still owed.
        updateReconnect { $0.stop() }
        reapplyQueued = false
        settingsNote = nil
        appDialWaits = true
        isConnecting = true
        error = nil
        // MR-2493: whatever this dial is, an offer made before it is history.
        relayOffer = nil
        // A fresh single-hop dial replaces any multi-hop session state. This is
        // only reachable with the tunnel down (Home CTA, auto-connect, or a
        // single-hop rebuild — reapplySettings and selectServerLive branch to
        // the multi-hop redial / refusal before ever calling here), so a pair
        // left over from a transient OS drop must not relabel the new
        // single-hop session as Multi-Hop.
        activeMultiHop = nil
        lastDialRelayHost = nil
        let automatic = selectionOrigin == .automatic
        let dial = beginDial()
        let bearer = api.storedAccessToken

        Task {
            do {
                let config = try await api.getConnectConfig(serverId: server.id)
                // MR-2374: this dial's PQ pair ends with the dial, however it ends
                // (a no-op once connect() has decapsulated it).
                defer { BirdoPQManager.shared.discardHandOff(publicKey: config.pqUploadedKey) }
                // Signed out or disconnected while the request was out.
                guard standing(of: dial) == .wanted else {
                    releaseUnused(config.keyId, of: dial, dialledWith: bearer)
                    return
                }
                // The server-side peer now EXISTS — remember its handle so both
                // the disconnect path and the failure path below can release
                // the connection slot (the free tier has exactly one).
                setActiveKeyId(config.keyId)
                // It goes to this server, whatever is selected by now.
                if selectedServer?.id != server.id, let keyId = config.keyId {
                    setRouteAside(HeartbeatRoute(keyId: keyId, serverId: server.id, automatic: automatic,
                                                 entryId: nil, exitId: nil, pairRoute: nil))
                }
                // MR-2212: where the probe goes if this dial never handshakes.
                lastDialRelayHost = config.serverAddress
                do {
                    guard try await startTunnel(config, for: dial) else { return }
                } catch {
                    // Local tunnel setup failed AFTER the server minted a peer:
                    // release it or the dead peer holds the user's slot until
                    // eviction and their own retry reads as "device limit".
                    releaseServerSlot()
                    throw error
                }
                setSessionShieldGate(config.dialedShieldGate, keyId: config.keyId)
                // quantumActive: only when a true bilateral ML-KEM PSK was
                // actually derived for this connection.
                applyUpdateAdvisory(config.clientUpdate)
                // The connect went through: no restriction stands, and a notice
                // the server attached is shown without touching the tunnel.
                deviceNotice = config.deviceNotice?.text == nil ? nil : config.deviceNotice
                quantumActive = BirdoPQManager.shared.currentMode == .bilateral
                // `startVPNTunnel()` only REQUESTS the tunnel — it is still
                // handshaking at this point. `isConnected`, `connectedSince` and
                // the stats timer are owned by handleStatusChange(.connected) so
                // the UI never shows "Protected" before the tunnel actually is.
            } catch {
                // Nobody waits for this dial. Its refusal is not shown, holds
                // nothing off and signs nobody out.
                guard standing(of: dial) == .wanted else { return }
                // MR-1948: a retryable 503 is SHOWN, never auto-retried here —
                // the same as every other failure of this path, and Android's
                // A1-003 rule (a dial that never connected does not loop over
                // the error the user is reading). Only the launch auto-connect
                // is held off for the server's wait.
                holdAutomaticDials(after: error)
                showUpdateRequired(after: error)
                noteRefusal(after: error)
                noteDialFailure(after: error)
                self.error = error.localizedDescription
                reportUnauthorized(error)
                appDialWaits = false
                isConnecting = false
                isReapplyingSettings = false
                // A failed (re)connect must not leave the UI stuck on "Switching…".
                isSwitching = false
                // MR-2212: nor on "Trying another server…": the refusal is the answer.
                relayRecovery = nil
                renewAgain(after: error, of: dial)
            }
        }
    }

    /// One dial as it began: its number and the counters it is held against.
    private struct Dial {
        let number: Int
        let generation: Int
        let account: UInt64
    }

    /// The caller has passed `TunnelDialGate`; `connect()` has also moved
    /// `relayRetryGeneration` for a tap of the user's own. `connectMultiHop`
    /// does not move it: for a tap `switchToMultiHop` has. Every dial asks for
    /// the time to finish, a first one too: the user may leave the app right
    /// after the tap.
    private func beginDial() -> Dial {
        keepRunningUntilRedialled()
        dialsBegun &+= 1
        // A renewal ends with any dial that is not its own.
        if let renewal, renewal.turn.dial != dialsBegun { self.renewal = nil }
        sayVPNIsOff()
        return Dial(number: dialsBegun, generation: relayRetryGeneration, account: accountGeneration)
    }

    private func standing(of dial: Dial) -> DialStanding {
        .of(dial: dial.number, latest: dialsBegun, generation: dial.generation, current: relayRetryGeneration)
    }

    /// Both dials start their tunnel here.
    /// - Returns: false when the dial had ended meanwhile (`DialStanding.start`).
    private func startTunnel(_ config: VPNConnectionConfig, for dial: Dial) async throws -> Bool {
        try await DialStanding.start(
            standing: { standing(of: dial) },
            begin: {
                try await vpnManager.connect(config: config) { [weak self] in
                    self?.standing(of: dial) ?? .ended
                }
            },
            stop: { vpnManager.disconnect() })
    }

    /// Release the peer the server made for a dial that had ended before the
    /// answer came. ONE DELETE and never a refresh, as at a sign-out
    /// (`APIClient.releasePeerForSignOut`): with the token on file while nobody
    /// has signed out since, else with the token the dial began with, never with
    /// the next account's. After a sign-out the server has usually ended that
    /// session already; its stale-connection sweep then frees the slot in about
    /// 5-10 minutes.
    private func releaseUnused(_ keyId: String?, of dial: Dial, dialledWith bearerThen: String?) {
        guard let keyId, !keyId.isEmpty else { return }
        let bearer = dial.account == accountGeneration ? api.storedAccessToken : bearerThen
        Task { [api] in await api.releasePeerForSignOut(keyId: keyId, bearer: bearer) }
    }

    /// MR-1948: record the server's "not before" when a dial was refused with a
    /// retryable 503, so `autoConnectIfEnabled()` waits it out. Every other
    /// error leaves the hold alone. No identifiers in the log line: the code
    /// and the wait only.
    private func holdAutomaticDials(after error: Error) {
        guard let refusal = error as? RetryableConnectRefusal else { return }
        autoDialNotBefore = AutoDialHold.notBefore(after: refusal, now: Date())
        let code: String = refusal.code.wire ?? "unknown"
        debugLog("[VpnViewModel] connect refused as retryable (%@) — automatic dials held for %.0f s",
                 code, refusal.retryAfter)
    }

    func disconnect() {
        // Ended on purpose: nothing is said about a VPN that outlived its
        // sign-in.
        forgetLeftVPN()
        // A user-initiated teardown wins over any pending settings blip.
        isReapplyingSettings = false
        relayRetryGeneration &+= 1
        relayRecovery = nil
        relayOffer = nil
        // Release the server-side peer (fire-and-forget DELETE): tearing down
        // only the local tunnel leaves the peer holding the user's connection
        // slot until server eviction.
        releaseServerSlot()
        // Runs synchronously: callers rely on the tunnel being torn down BEFORE
        // the next statement (sign-out does `disconnect()` then `logout()`,
        // which wipes the keychain the extension reads its secrets from).
        vpnManager.disconnect()
        resetSessionState()
    }

    /// Sign-out variant: tears the tunnel down synchronously (the keychain the
    /// extension reads must still exist at that point). Order stays
    /// load-bearing: `let release = await disconnectForSignOut()` BEFORE
    /// `authVM.logout(releasing: release)`.
    ///
    /// MR-2613 (D-2, review of #475 / #666): the sign-out window opens here.
    /// `api.beginSignOut()` runs first, so from now until the next sign-in a
    /// dial or a heartbeat still out gets no refresh on its 401.
    ///
    /// MR-2532, owner decision 2026-11-24 ("never refresh at sign-out"): the
    /// server-side slot release is ONE DELETE with the access token read here,
    /// before the wipe, and no refresh on its 401
    /// (`APIClient.releasePeerForSignOut`). With an access token already
    /// unusable nothing is sent; the server's stale-connection sweep frees the
    /// slot in about 5-10 minutes. It no longer holds the sign-out up either
    /// (review of #666, M3): the local wipe that follows does not wait for
    /// it. It used to await `api.disconnect(keyId:)`, whose 401 refreshed and
    /// retried, each step bounded only by URLSession's 30 s / 60 s.
    ///
    /// MR-2613 (D-3): the release is RETURNED, not sent from here.
    /// `AuthViewModel.logout(releasing:)` sends it and then the server half
    /// in one detached task, the release bounded at 10 s in all. Sent from
    /// here in a task of its own, it raced the server half: a bearer sign-out
    /// that won revoked the session the DELETE presented, which then got a
    /// 401 and left the slot to the sweep. Nil with no session to release.
    ///
    /// Review of #632 (L1, MR-2389): the sign-out confirmation, which cannot
    /// be dismissed while signing out, no longer waits on the release at all,
    /// so the 5 s cap L1 put around the awaited (and refreshing)
    /// `api.disconnect(keyId:)` has nothing left to bound and is gone.
    func disconnectForSignOut() async -> SignOutRelease? {
        await api.beginSignOut()
        isReapplyingSettings = false
        // Review of #662 (F2): a retry, a probe or a heartbeat redial still
        // out stands down now, as for `disconnect()`, not only once
        // `resetForLogout()` runs after the DELETE below.
        relayRetryGeneration &+= 1
        let keyId = activeKeyId
        setActiveKeyId(nil)
        vpnManager.disconnect()
        resetSessionState()
        guard let keyId else { return nil }
        // The bearer is read now, before `logout` wipes the keychain.
        return SignOutRelease(keyId: keyId, bearer: api.storedAccessToken)
    }

    /// Account-deletion variant (owner item 43): runs only once the server has
    /// CONFIRMED the erasure (or the app is checking whether it happened), and
    /// BEFORE the local sign-out wipes the keychain the extension reads.
    ///
    /// Local only. The erasure already revoked every peer of the account on
    /// the nodes, and the session that would authorise a slot release no
    /// longer exists — a release here would only earn a 401 (and a second
    /// sign-out through `onUnauthorized`). For the same reason a sign-in to
    /// another account ends an older sign-in's VPN with it (`signedIn`).
    /// - Returns: whether a tunnel was up or coming up.
    @discardableResult
    func tearDownForAccountDeletion() -> Bool {
        let wasUp = isConnected || isConnecting
        isReapplyingSettings = false
        // Review of #662 (F2): as for a sign-out, anything still out stands down.
        relayRetryGeneration &+= 1
        setActiveKeyId(nil)
        vpnManager.disconnect()
        resetSessionState()
        return wasUp
    }

    /// Dial a Multi-Hop pair. Async (unlike `connect()`) so MultiHopView can
    /// hold its screen open on a progress state and only leave once the result
    /// is in: `true` means the server CONFIRMED the requested route and the
    /// tunnel start was accepted (the Connected state itself still lands via
    /// `handleStatusChange`, exactly as for single-hop).
    @discardableResult
    func connectMultiHop(entry: ServerInfo, exit: ServerInfo) async -> Bool {
        // Same re-entrancy guard as connect(), through the same gate: a live
        // in-place rebuild counts, and so does the teardown this very function
        // performs below when it is dialled over a live session (#351).
        guard TunnelDialGate.mayStartDial(isConnecting: isConnecting,
                                          isRebuildingLive: isRebuildingLive,
                                          isTearingDownForRedial: isTearingDownForRedial) else { return false }
        let start = PairStart.of(isConnected: isConnected, isReconnecting: isReconnecting,
                                 rule: onDemandRule, hasNetwork: phoneHasNetwork)
        if start == .notNow {
            debugLog("[VpnViewModel] multi-hop dial without a network — the on-demand rule stays")
            // Said until the VPN is back, like the reason of the drop.
            error = Self.pairNeedsNetwork
            recoveringFromError = Self.pairNeedsNetwork
            return false
        }
        // Every caller of this is a user action (the Multi-Hop screen's dial, or
        // a settings blip rebuilding the pair the user chose), so it clears the
        // breaker unconditionally — same rule as `connect(userInitiated: true)`.
        clearCircuitBreaker()
        let dial = beginDial()
        let bearer = api.storedAccessToken
        if start == .stopThenDial {
            // A pair that cannot be swapped in on the running session
            // (`switchToMultiHop`, which asks the server first). MULTI-HOP
            // CHANGE-EXIT (#159 review item (d)) is the main case: the node-agent
            // one-exit-per-entry guard (birdo-node-agent
            // src/handlers/multihop.rs, `set_exit_default_peer`) 409s a
            // "same entry, different exit" install while a live client — this
            // device's own deferred previous session — still routes via the
            // old exit. The eviction-first order is what avoids that, so
            // this path keeps it: stop, wait for the teardown to land, redial.
            // It leaks the gap. Dialled without the stop, `vpnManager.connect`
            // would overwrite the profile (on-demand OFF) under a still-running
            // session that the server had just evicted mid-request.
            debugLog("[VpnViewModel] multi-hop dial over a live session — using the disconnect-first path")
            isSwitching = true
            // #351: hold the gate across the wait. Nothing else can. The
            // teardown below drives the session through `.disconnecting` and
            // `.disconnected`, and the status handler clears `isConnecting` on
            // both, so a second dial arriving inside this window passed every
            // re-entrancy guard and minted a second peer while this one was
            // still tearing the tunnel down under it. `MultiHopView`'s
            // `isSubmitting` covers one door of four. Twin: `legacyRebuild`,
            // which waits for the same teardown.
            isTearingDownForRedial = true
            // A session the system was bringing back ends here too.
            updateReconnect { $0.stop() }
            keepRunningUntilRedialled()
            vpnManager.disconnect()
            await awaitTunnelDown(dial.generation)
            // Dropped here and NOT in a `defer`: there is no suspension point
            // between this line and `isConnecting = true` below, so the gate
            // hands straight over to the flag the status handler maintains,
            // with no instant in between where a second dial reads "idle".
            isTearingDownForRedial = false
            // Signed out or disconnected during the teardown.
            guard standing(of: dial) == .wanted else { return false }
        }
        // MR-2371: the app's own dial, as in connect().
        updateReconnect { $0.stop() }
        reapplyQueued = false
        settingsNote = nil
        appDialWaits = true
        isConnecting = true
        error = nil
        sayVPNIsOff()

        do {
            let config = try await api.getMultiHopConfig(entryId: entry.id, exitId: exit.id)
            // MR-2374: as in connect(): an unconfirmed route ends the dial early.
            defer { BirdoPQManager.shared.discardHandOff(publicKey: config.pqUploadedKey) }
            // As in connect().
            guard standing(of: dial) == .wanted else {
                releaseUnused(config.keyId, of: dial, dialledWith: bearer)
                return false
            }
            // The server-side peer now EXISTS — remember its handle so every
            // failure below (route refusal included) can release the slot.
            setActiveKeyId(config.keyId)
            do {
                // Refuse a route the server did not confirm (ports desktop
                // vpn_multi_hop.rs / Android VpnManager #268 — rationale in
                // MultiHopRoute.swift): `success: true` only means the request
                // was handled; without checking the response's `multiHop`
                // block, a working single-hop tunnel would be rendered as the
                // user's chosen two-hop route indefinitely.
                let confirmed = try MultiHopRouteCheck.validate(
                    config.multiHop,
                    requestedEntryId: entry.id,
                    requestedExitId: exit.id
                )
                guard await otherTunnelIsGone(for: dial) else { throw VPNManagerError.managerUnavailable }
                guard try await startTunnel(config, for: dial) else { return false }
                // Record the CONFIRMED pair as session state so reapply /
                // switch rebuild multi-hop (never a silent single-hop
                // downgrade) and Home renders the route that actually exists.
                activeMultiHop = MultiHopSession(entry: entry, exit: exit,
                                                 route: confirmed.route)
                setSessionShieldGate(config.dialedShieldGate, keyId: config.keyId)
            } catch {
                // The peer exists but is unusable (unconfirmed/mismatched
                // route, or local tunnel setup failed): release it or it holds
                // the user's connection slot until eviction.
                releaseServerSlot()
                throw error
            }
            applyUpdateAdvisory(config.clientUpdate)
            quantumActive = BirdoPQManager.shared.currentMode == .bilateral
            // Connected-state ownership: see connect().
            return true
        } catch {
            // As in connect(): not shown, and nobody is signed out.
            guard standing(of: dial) == .wanted else { return false }
            // MR-1948: shown, not auto-retried — see connect().
            holdAutomaticDials(after: error)
            showUpdateRequired(after: error)
            noteRefusal(after: error)
            noteDialFailure(after: error)
            self.error = error.localizedDescription
            reportUnauthorized(error)
            appDialWaits = false
            isConnecting = false
            isReapplyingSettings = false
            // A failed (re)connect must not leave the UI stuck on "Switching…".
            isSwitching = false
            activeMultiHop = nil
            renewAgain(after: error, of: dial)
            return false
        }
    }

    /// The Multi-Hop screen's Connect. With the VPN off it is `connectMultiHop`.
    /// Over a running VPN the server is asked for the pair first, through that
    /// VPN, and the pair is swapped in on the live session (`rebuildLive`): the VPN
    /// and its kill switch stay up until the pair answers, and after a refusal
    /// they are as they were, with the server's words in `error`. The VPN is
    /// stopped first only where the server cannot make the change in place, or
    /// cannot be asked through it: the tunnel is down and the system brings it
    /// back, or it has not answered yet and no on-demand rule is armed. An armed
    /// rule keeps a tunnel that has not answered, as for a tap on another server
    /// (`ServerPick`). If the pair is refused after a stop, the route before it is
    /// dialled again. `MultiHopPick.run` holds the order.
    /// - Returns: as `connectMultiHop`; for a swapped pair, once it carries data or
    ///   the system dials it.
    func switchToMultiHop(entry: ServerInfo, exit: ServerInfo) async -> Bool {
        guard TunnelDialGate.mayStartDial(isConnecting: isConnecting,
                                          isRebuildingLive: isRebuildingLive,
                                          isTearingDownForRedial: isTearingDownForRedial) else { return false }
        pairStoppedVPN = false
        let start = PairStart.of(isConnected: isConnected, isReconnecting: isReconnecting,
                                 rule: onDemandRule, hasNetwork: phoneHasNetwork)
        // The dial says why, and changes nothing.
        guard start != .notNow else { return await connectMultiHop(entry: entry, exit: exit) }
        let pick = ServerPick.of(isConnected: isConnected, isConnecting: isConnecting,
                                 answered: handshakeProven, rule: onDemandRule,
                                 hasNetwork: phoneHasNetwork)
        putRouteBack()
        let former = runningTarget
        // As for a tap on another server: the one retry again (the way back may
        // need it), and anything older that still waits on a retry stands down.
        relayRetryBudget.refill()
        relayRetryGeneration &+= 1
        relayRecovery = nil
        relayOffer = nil
        error = nil
        guard start == .stopThenDial else { return await connectMultiHop(entry: entry, exit: exit) }
        let generation = relayRetryGeneration
        return await MultiHopPick.run(
            inPlace: pick == .inPlace,
            swap: {
                isSwitching = true
                let event = await rebuildLive(.multiHop(entry: entry, exit: exit), cause: .multiHopPick,
                                              revertSelectionTo: nil)
                // The stop that follows raises it again.
                if MultiHopPick.step(after: event, rule: onDemandRule) == .stopThenDial { isSwitching = false }
                return event
            },
            rule: { onDemandRule },
            isWanted: { generation == relayRetryGeneration },
            dial: { await connectMultiHop(entry: entry, exit: exit) },
            goBack: { await dialAgain(former) })
    }

    /// The VPN was stopped for the last pair of the Multi-Hop screen, and that pair
    /// did not take.
    @Published private(set) var pairStoppedVPN = false

    /// What the Multi-Hop screen says under a pair that did not take. The way back
    /// (`dialAgain`) can fail as well, and later, so this follows the VPN.
    func wordsAfterPair(_ why: String) -> String {
        MultiHopPick.words(after: why, wasStopped: pairStoppedVPN,
                           isThere: isConnected || isConnecting || isReconnecting || isSwitching || relayRecovery != nil)
    }

    /// Where the running VPN goes, to dial it again; nil when the app does not know.
    private var runningTarget: RebuildTarget? {
        guard runningRoute == .known else { return nil }
        if let pair = activeMultiHop { return .multiHop(entry: pair.entry, exit: pair.exit) }
        return selectedServer.map { .single($0) }
    }

    /// The VPN was stopped for a pair that was then refused: dial the route it had.
    /// What the refusal said stays on screen, unless this dial fails as well.
    private func dialAgain(_ former: RebuildTarget?) async {
        let there = PairStart.of(isConnected: isConnected, isReconnecting: isReconnecting,
                                 rule: onDemandRule, hasNetwork: phoneHasNetwork)
        guard MultiHopPick.mayGoBack(there: there, isConnecting: isConnecting) else { return }
        pairStoppedVPN = true
        let why = error
        guard let former else {
            error = MultiHopPick.vpnIsOff(after: why)
            return
        }
        let generation = relayRetryGeneration
        switch former {
        case .single(let server):
            // A server picked during the stop is the next connect's, as in
            // `legacyRebuild`.
            if selectedServer == nil { selectedServer = server }
            connect(userInitiated: false)
        case .multiHop(let entry, let exit):
            await connectMultiHop(entry: entry, exit: exit)
        }
        if generation == relayRetryGeneration, error == nil { error = why }
    }

    /// Settings "blip" (Android apply-on-change, path 2): rebuild the live
    /// tunnel so changed tunnel-shape settings (quantum, DNS, port, MTU) take
    /// effect. Wired to `SettingsViewModel.onSettingsReapplyNeeded` at the app
    /// root; no-op unless connected.
    ///
    /// REBUILD (Mobile-Client #159): this never calls `vpnManager.disconnect()`
    /// any more — that disarmed on-demand and dropped the session, and with no
    /// session `includeAllNetworks` blocks nothing, so the gap leaked. The peer
    /// is swapped on the LIVE session instead (`rebuildLive`); the server
    /// defers this device's old key until the new peer handshakes. The one
    /// exception is a PROTOCOL-level flag (Local Network Sharing →
    /// `excludeLocalNetworks`), which iOS applies only at tunnel start: that
    /// setting alone still takes the restart path. A user disconnect during
    /// the blip WINS: it clears `isReapplyingSettings` and drops the session
    /// the swap would probe, so the rebuild ends without touching anything.
    func reapplySettings() {
        // `isConnecting` and `isRebuildingLive` are read through the gate, which
        // also sees the disconnect-first teardown window neither of them covers
        // (#351). `isReapplyingSettings` stays separate: it is this path's own
        // in-flight flag, not a property of the tunnel.
        let dialGateOpen = TunnelDialGate.mayStartDial(isConnecting: isConnecting,
                                                       isRebuildingLive: isRebuildingLive,
                                                       isTearingDownForRedial: isTearingDownForRedial)
        // Review of #634 (MR-2371): a change that arrives while the tunnel is
        // busy or being brought back is KEPT, not dropped, and applied once
        // the session is up, proven and idle (`applyQueuedReapply`).
        switch SettingsReapplyGate.decide(isConnected: isConnected,
                                          isReconnecting: isReconnecting,
                                          dialGateOpen: dialGateOpen,
                                          isReapplying: isReapplyingSettings) {
        case .ignore:
            return
        case .queue:
            debugLog("[VpnViewModel] reapply: the tunnel is busy — the change waits until it is up again")
            reapplyQueued = true
            isQueuedForSignIn = false
            return
        case .apply:
            reapplyQueued = false
        }
        // The VPN is rebuilt only on the route it has, never on the app's own
        // pick. A setting that cannot apply now is not dropped in silence: the
        // app says when it applies.
        putRouteBack()
        let step = runningRoute.settingsStep(signedIn: hasSession)
        settingsNote = step.note
        switch step {
        case .rebuild:
            break
        case .waitForList:
            debugLog("[VpnViewModel] reapply: the server list is missing, so the change waits for the route")
            reapplyQueued = true
            if !isLoadingServers { loadServers() }
            return
        case .nextConnect:
            debugLog("[VpnViewModel] reapply: the route of the running VPN is not known, so the change applies at the next connect")
            return
        }
        guard activeMultiHop != nil || selectedServer != nil else { return }
        let target: RebuildTarget
        if let mh = activeMultiHop {
            // A live Multi-Hop session rebuilds as the SAME confirmed pair.
            // The unconditional single-hop connect() here used to pass its
            // guard (fetchServers auto-picks selectedServer) and silently
            // rebuild any settings change as single-hop — the user kept
            // seeing the multi-hop UI over a one-hop tunnel.
            target = .multiHop(entry: mh.entry, exit: mh.exit)
        } else if let server = selectedServer {
            target = .single(server)
        } else {
            return
        }
        isReapplyingSettings = true
        error = nil
        if vpnManager.liveProfileNeedsRestart {
            debugLog("[VpnViewModel] reapply: a tunnel-start-only flag changed — using the disconnect-first path")
            legacyRebuild(target)
            return
        }
        // MR-2624: the same route rebuilt, never a switch: no retry.
        Task { [weak self] in _ = await self?.rebuildLive(target, cause: .settingsReapply, revertSelectionTo: nil) }
    }

    /// Review of #634 (MR-2371): a settings change `reapplySettings()` kept
    /// while the tunnel was busy or being brought back. Applied by
    /// `applyQueuedReapply()` once the session is up, proven and idle; dropped
    /// by a dial or disconnect of the app's own, since a new dial reads the
    /// settings itself.
    private var reapplyQueued = false {
        didSet { if !reapplyQueued { isQueuedForSignIn = false } }
    }

    /// What waits is a rebuild for a new sign-in (`signedIn`). No setting was
    /// changed, so the app says nothing about one.
    private var isQueuedForSignIn = false

    /// Apply a kept settings change if the tunnel can take it now. Called when
    /// a handshake is proven and when a live rebuild ends.
    private func applyQueuedReapply() {
        let dialGateOpen = TunnelDialGate.mayStartDial(isConnecting: isConnecting,
                                                       isRebuildingLive: isRebuildingLive,
                                                       isTearingDownForRedial: isTearingDownForRedial)
        guard SettingsReapplyGate.mayApplyQueued(queued: reapplyQueued,
                                                 isProtected: isProtected,
                                                 isReconnecting: isReconnecting,
                                                 dialGateOpen: dialGateOpen,
                                                 isReapplying: isReapplyingSettings) else { return }
        let saysNothing = isQueuedForSignIn && settingsNote == nil
        reapplyQueued = false
        reapplySettings()
        guard saysNothing else { return }
        settingsNote = nil
        isQueuedForSignIn = reapplyQueued
    }

    /// Wait for the teardown we just requested to ACTUALLY land.
    ///
    /// Both rebuild paths (settings reapply, live server switch) used to sleep a
    /// fixed 600 ms and hope the teardown had finished. On a slower device it had
    /// not: the old session's `stopVPNTunnel()` arrived AFTER the new
    /// `startVPNTunnel()` and killed the rebuilt tunnel. The tunnel stayed down,
    /// and because the in-flight flag is only cleared on `.connected`, it LATCHED
    /// — `reapplySettings()`'s own re-entrancy guard then silently swallowed
    /// every later settings change, and the switch path pinned the UI on
    /// "Switching…", until the user reconnected by hand.
    ///
    /// `isConnected` is cleared by `handleStatusChange(.disconnected)`, so it is
    /// the real signal that the teardown landed. Bounded: after the cap we
    /// rebuild anyway rather than strand the user on a wedged NE state.
    private func awaitTeardown() async {
        for _ in 0..<50 {                                   // up to ~5 s
            if !isConnected { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        // Let the teardown's preference save settle before connect() writes the
        // new configuration over it.
        try? await Task.sleep(for: .milliseconds(150))
    }

    /// The same, as long at most, also for a tunnel that was only starting.
    /// That one never is `isConnected`, so the system is asked as well, and
    /// `isConnecting`, which would refuse the redial. Over early when the user
    /// has ended the rebuild: their next Connect finds the gate open.
    private func awaitTunnelDown(_ generation: Int) async {
        await RedialWait.run(
            isOver: { (!isConnected && !isConnecting && vpnManager.tunnelIsDown) || generation != relayRetryGeneration },
            pause: { try? await Task.sleep(for: .milliseconds($0)) })
    }

    /// A pair's profile is never written while another tunnel is up: that
    /// tunnel's traffic would count as the pair's answer, and Home would show the
    /// pair over it. Until a stop's save has landed, iOS can still dial by the
    /// on-demand rule; the stop then ends that dial, and this waits for it.
    /// - Returns: true also for a dial that has ended. `startTunnel` ends that
    ///   one without a word, and the key a newer dial has brought meanwhile stays.
    private func otherTunnelIsGone(for dial: Dial) async -> Bool {
        if vpnManager.tunnelIsDown { return true }
        await RedialWait.run(
            isOver: { vpnManager.tunnelIsDown || standing(of: dial) != .wanted },
            pause: { try? await Task.sleep(for: .milliseconds($0)) })
        return vpnManager.tunnelIsDown || standing(of: dial) != .wanted
    }

    private static let pairNeedsNetwork = "No internet yet. BirdoVPN is still reconnecting."

    /// Arm the kill switch's on-demand rule only once traffic has actually
    /// flowed through the tunnel.
    ///
    /// `NEVPNStatus.connected` means the packet-tunnel extension STARTED. It says
    /// nothing about whether WireGuard completed a handshake — a tunnel pointed at
    /// a peer that never answers reports `.connected` just the same. Arming
    /// `NEOnDemandRuleConnect` at that moment created a trap: the dead tunnel
    /// drops, on-demand instantly re-dials it, it dies again, forever. With
    /// `includeAllNetworks` also set, every packet is blackholed throughout, and
    /// the user cannot break the cycle from inside the app — only by deleting the
    /// VPN profile in iOS Settings.
    ///
    /// `rx > 0` is the proof: WireGuard cannot deliver received bytes without a
    /// completed handshake, so any inbound traffic means the peer answered.
    ///
    /// On failure this tears the tunnel down and releases the server-side peer
    /// rather than leaving it to hold the user's connection slot — the free tier
    /// has exactly one, and a stranded peer makes the next attempt read as
    /// "device limit reached". That teardown is a fail-OPEN
    /// (`VPNManager.disconnect()` persists on-demand OFF *before* stopping) and
    /// it is the RIGHT answer for exactly one input: a fresh dial, whose rule
    /// was never armed. `HandshakeArm.noHandshakeOutcome` is where that is
    /// decided, and it is decided there — in BirdoVPNTests' one Foundation-only
    /// source — rather than here, because this file is not in that bundle.
    ///
    /// - Parameters:
    ///   - ruleAlreadyArmed: the session under this `.connected` already has
    ///     its on-demand rule armed (`HandshakeArm.ruleAlreadyArmed`): the OLD
    ///     peer a live rebuild's revert put back on the RUNNING session (#351)
    ///     under that rule, the end of a reassert, or the system's re-dial of a drop. Not a fresh
    ///     dial, so the no-handshake exit must fail CLOSED: the extension's
    ///     liveness check, the armed rule's re-dial and then the circuit breaker
    ///     are the recovery, exactly as for `LiveRebuildFollowUp.stayFailedClosed`.
    ///   - peerWasRestoredInPlace: #351's case of it, which only picks the words.
    ///   Deliberately no defaults: a future caller has to answer the question
    ///   rather than inherit an answer, which is how a guard lands on some of N
    ///   paths (#336).
    private func armKillSwitchAfterHandshake(ruleAlreadyArmed: Bool, peerWasRestoredInPlace: Bool) async {
        // A live rebuild owns the handshake wait for its swap (and the revert
        // when it fails); this generic arm must not run its own no-handshake
        // teardown on top of it. The rule it would arm is already armed — the
        // rebuild never disarmed it.
        guard !isRebuildingLive else { return }
        // Measured, not counted. `try? await Task.sleep` on a CANCELLED task
        // returns instantly and swallows the error, so a pass count alone can
        // reach the exit below in microseconds having proved nothing — the
        // shape that once ran 7.7 M iterations in 2 s in the rebuild probe,
        // except that here the cost is not a spin but a teardown. ContinuousClock
        // rather than Date, so an NTP step cannot shorten the window either.
        let startedAt = ContinuousClock.now
        // Review of #689, I6 (MR-2680): the guard above ran at the start of
        // the window only. A live switch or settings change tapped inside it
        // owns the session's handshake wait and its revert, but never arms the
        // rule: past the window the arm keeps sampling while that rebuild
        // runs (bounded), so the rebuild's proof still arms it. The peer under
        // the session when the window ended (`peerWhenWindowEnded`) tells the
        // verdict whether that rebuild changed it (#696 review F1).
        var pass = 0
        var peerWhenWindowEnded: Int?
        while HandshakeArm.keepsSampling(afterPass: pass, liveRebuildInFlight: isRebuildingLive) {
            if pass >= HandshakeArm.polls, peerWhenWindowEnded == nil { peerWhenWindowEnded = handshakeLatch.session }
            pass += 1
            try? await Task.sleep(for: .milliseconds(HandshakeArm.pollMs))
            // The user (or a settings blip) tore it down while we waited.
            guard isConnected else { return }
            let session = handshakeLatch.session
            let stats = await vpnManager.currentStats()
            noteHandshake(rx: stats.rx, sampledIn: session)
            if stats.rx > 0 {
                // PRIMARY BREAKER RESET: real inbound bytes prove this node's
                // data plane works right now, so whatever streak the extension
                // had recorded against it is spent history. Cleared BEFORE the
                // kill switch is armed, so the arm can never happen on top of a
                // stale trip. Not a trip itself: these bytes can be older than
                // it, and the app's own dials have cleared theirs. The
                // extension clears that one once the tunnel has proven itself.
                if TunnelBreakerStore.shared.record?.trippedAt == nil { clearCircuitBreaker() }
                relayRetryBudget.refill()
                // Review of #634: never re-arm a session the app has started
                // to stop while the sample above was in flight. Its
                // `disconnect()` has saved on-demand OFF and deleted the keys,
                // and the status is still `.connected` until that save lands,
                // so arming here would persist on-demand ON over a keyless
                // profile. Checked HERE, with no suspension point before the
                // arm. A live rebuild is not a reason (`HandshakeArm.mayArmRule`).
                guard HandshakeArm.mayArmRule(sessionUp: isConnected,
                                              tearingDownForRedial: isTearingDownForRedial) else { return }
                let killSwitch = UserDefaults.standard.object(forKey: "kill_switch") as? Bool ?? true
                vpnManager.applyKillSwitchFlag(killSwitch)
                // applyKillSwitchFlag mutates the in-memory profile
                // synchronously; refresh the published snapshot so the UI
                // reflects the arm without waiting for a status transition.
                // When the save lands, onKillSwitchStateChange replaces it with
                // what the system kept (MR-975).
                killSwitchSystem = vpnManager.killSwitchState
                return
            }
        }
        // Nor a verdict on a session the app itself has begun to stop.
        guard isConnected, !isTearingDownForRedial else { return }
        // MR-2680: read HERE, with no suspension point before the verdict
        // acts on it: a rebuild still running at the bound, or one the arm
        // outlasted its window for that changed the peer (#696 review F1).
        switch HandshakeArm.noHandshakeOutcome(
            ruleAlreadyArmed: ruleAlreadyArmed,
            liveRebuildInFlight: HandshakeArm.liveRebuildOwnsVerdict(runningNow: isRebuildingLive,
                                                                     peerWhenWindowEnded: peerWhenWindowEnded,
                                                                     peerNow: handshakeLatch.session),
            elapsed: startedAt.duration(to: ContinuousClock.now),
            window: .milliseconds(HandshakeArm.windowMs)
        ) {
        case .inconclusive:
            // The loop came back without spending its window, so it has proved
            // nothing about this peer. Decide nothing: no teardown, and no
            // message claiming a verdict. Whatever cancelled it owns the state.
            debugLog("[VpnViewModel] handshake arm ended before its window — no verdict, session left alone")

        case .liveRebuildInFlight:
            // MR-2680: a live rebuild is still running at the bound, or one
            // that ran past the window changed the peer under the session
            // (#696 review F1), and it decides the session: its own handshake
            // wait, its revert, and a switch's one retry. No teardown here, and
            // no retry on another relay that would stop the tunnel under it or
            // spend the shared budget first. A rebuild that swapped nothing
            // does not land here: the arm's own verdict stands.
            debugLog("[VpnViewModel] handshake arm ended during a live rebuild — the rebuild decides")

        case .keepSessionFailClosed:
            // #351. This is the OLD peer a revert put back on a session that
            // never dropped and whose on-demand rule counts as armed. The
            // teardown below would disarm that rule, stop the tunnel and DELETE
            // the key the user is still riding — a fail-OPEN at the end of the
            // one path that exists to fail closed. Keep everything and say so:
            // the extension's liveness check cancels a peer whose handshake has
            // gone stale, the armed rule re-dials the persisted OLD profile,
            // and if that never comes up the breaker trips and
            // `checkCircuitBreaker` performs the counted, user-visible
            // fail-open. Same recovery `.stayFailedClosed` relies on.
            // Review of #634: the same for ANY session whose rule was already
            // armed at this `.connected` (a reassert's end, the system's
            // re-dial of a drop), not only a restored peer.
            debugLog("[VpnViewModel] armed session has not handshaked — staying fail-closed under the armed rule")
            // The words follow the rule as it stands now, not as the window began.
            let notice = HandshakeArm.unansweredNotice(peerWasRestoredInPlace: peerWasRestoredInPlace,
                                                       rule: onDemandRule)
            error = notice
            // Review of #634: recorded, as the drop's error is, so the session
            // answering after the window clears it (`noteHandshake`).
            failClosedNotice = notice

        case .tearDownFailOpen:
            // MR-2287: counted per relay that never answered, the automatic
            // retry's included (a no-op unless the user opted in, `FailureCounts`).
            FailureCounts.shared.record(.tunnelNeverHandshook)
            // Never handshook. Do NOT arm on-demand — that is the trap this exists to
            // avoid. Tear down explicitly so iOS has nothing to re-dial.
            //
            // Include the extension's own failure reason when iOS gave us one: the
            // appex is a separate process, so without this the user (and anyone
            // reading a bug report) sees only "it didn't work" for causes as
            // different as a rejected config and a crashed provider.
            //
            // A-H15 / MR-2212: before giving up, ONE automatic attempt on another
            // relay (`RelayRetry.plan`): the same city first; a server the
            // client chose may move to another country, a location the user
            // picked never leaves its own.
            if retryOnAnotherRelay() { return }
            if let reason = vpnManager.lastDisconnectReason {
                error = "Tunnel failed: \(reason)"
            } else if activeMultiHop == nil, let host = lastDialRelayHost {
                // MR-2212: no retry applies, or the retry did not answer
                // either. Find out whether the relay or this network is the
                // problem before saying which (`RelayProbeVerdict`).
                diagnoseUnansweredRelay(host: host)
                return
            } else {
                error = RelayProbeVerdict.unprobedMessage
            }
            // Nothing is being brought back any more. `.disconnected` cannot
            // say so: it finds a session that is over already.
            relayRecovery = nil
            vpnManager.disconnect()
            releaseServerSlot()
            resetSessionState()
        }
    }

    /// Watchdog: a rebuild that never reaches `.connected` must not leave the
    /// in-flight flags set. `isReapplyingSettings` gates the reapply re-entrancy
    /// guard, so a latched flag makes the app silently ignore every subsequent
    /// settings change — the symptom this pairs with `awaitTeardown()` to kill.
    private func clearRebuildFlagsIfStalled() async {
        try? await Task.sleep(for: .seconds(40))
        guard !isConnected else { return }
        isReapplyingSettings = false
        isSwitching = false
    }

    /// Android parity ("Auto-Connect — connect to VPN on app startup", 1.5 s
    /// delay). Call once from the app root when the logged-in shell appears.
    /// No-op unless the preference is ON and nothing is connected/connecting.
    func autoConnectIfEnabled() {
        guard UserDefaults.standard.bool(forKey: "auto_connect") else { return }
        guard !isConnected else { return }
        // MR-2371: the system is already dialling the session back.
        guard !isReconnecting else { return }
        // The fourth door a disconnect-first teardown window used to look idle
        // to (#351). `connect()` reads the same gate, but a dial refused here is
        // also a 1.5 s timer never started and a breaker check never run.
        guard TunnelDialGate.mayStartDial(isConnecting: isConnecting,
                                          isRebuildingLive: isRebuildingLive,
                                          isTearingDownForRedial: isTearingDownForRedial) else { return }
        // A tripped breaker means the last few dials to this node produced a
        // tunnel that carried nothing. Auto-connecting straight back into it is
        // the re-dial loop with an app-level trigger instead of an on-demand
        // one. The user's own Connect tap still works (it clears the breaker),
        // and the trip lapses after `TunnelCircuitBreaker.tripCooldown` so
        // auto-connect resumes on its own without anyone doing anything.
        guard breakerTrip == nil else {
            debugLog("[VpnViewModel] auto-connect suppressed: circuit breaker is tripped")
            return
        }
        // MR-1948: a recent dial was refused with a retryable 503 and the
        // server said when to come back. Wait at least that long — never less
        // than the usual 1.5 s settle — rather than dial straight into the same
        // refusal. The hold is at most 10 minutes (`ConnectRetryAfter.maximum`).
        let scheduledHold = autoDialNotBefore
        let delay = AutoDialHold.delay(now: Date(), notBefore: scheduledHold, floor: 1.5)
        if delay > 1.5 {
            debugLog("[VpnViewModel] auto-connect deferred %.0f s: the server asked to wait", delay)
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            guard !self.isConnected, !self.isReconnecting else { return }
            // Re-checked after the sleep against the same gate: 1.5 s is long
            // enough for a user tap, a settings blip or a teardown to start.
            guard TunnelDialGate.mayStartDial(isConnecting: self.isConnecting,
                                              isRebuildingLive: self.isRebuildingLive,
                                              isTearingDownForRedial: self.isTearingDownForRedial) else { return }
            guard self.breakerTrip == nil else { return }
            // MR-1948: the sleep may have lasted the server's whole wait (up to
            // 10 minutes), so re-read what the user may have changed meanwhile:
            // the Auto-Connect setting, and whether there is still a session to
            // dial with (a sign-out would otherwise surface "Sign in to connect.").
            guard UserDefaults.standard.bool(forKey: "auto_connect"), self.hasSession else { return }
            // Anything that moved the hold while this slept — a newer refusal,
            // or a tunnel that came up and cleared it (and may since have been
            // disconnected by the user) — means a later dial already answered
            // for this one, so it stands down.
            if self.autoDialNotBefore != scheduledHold { return }
            if self.selectedServer == nil {
                // Same rule as loadServers() — the twin site (K10).
                self.selectedServer = QuickSelect.bestServer(in: self.servers)
                self.selectionOrigin = .automatic
            }
            guard self.selectedServer != nil else { return }
            self.connect(userInitiated: false)
        }
    }

    // MARK: - Circuit Breaker (P1-ios-redial-loop-blackhole)

    /// Act on a circuit-breaker trip recorded by the tunnel extension.
    ///
    /// THIS IS THE FAIL-OPEN. The extension can count failures and stop
    /// re-dialling, but it cannot disarm the on-demand rule or clear
    /// `includeAllNetworks` — those are host-app API. So when it trips with a
    /// rule armed it holds the dead tunnel in place and leaves the record here,
    /// and this method is what actually restores traffic:
    /// `VPNManager.failOpenAndStop()` clears the blocking flags, disarms
    /// on-demand (persisting BEFORE stopping, or iOS re-dials what we just
    /// stopped), then stops the tunnel.
    ///
    /// Called from FOUR places, so the window between the trip and the recovery
    /// is as short as iOS allows:
    ///   * `init` — cold start, covering a trip that happened while the app was
    ///     not running at all;
    ///   * the 30 s heartbeat timer — covers a trip while the app is already
    ///     open in the foreground, where no lifecycle event would fire;
    ///   * `ContentView`'s `scenePhase == .active` — the common case: the user
    ///     notices the network is dead and opens Birdo;
    ///   * every `handleStatusChange`, so a state transition never races ahead
    ///     of the recovery.
    ///
    /// MR-2524: the same four places carry out what the extension's own
    /// heartbeat handed over (`actOnTunnelHeartbeat`, first), and a trip that
    /// is the extension stopping an ENDED session says that ending.
    ///
    /// ### Reset conditions (the complete list)
    /// | Event | Clears? |
    /// |---|---|
    /// | Inbound bytes on a new session (real handshake) | YES — `armKillSwitchAfterHandshake` |
    /// | User taps Connect / switches server / Multi-Hop dial / settings blip | YES — `connect(userInitiated: true)`, `connectMultiHop` |
    /// | `TunnelCircuitBreaker.tripCooldown` (15 min) elapses | YES — here, on the next check |
    /// | Dialling a DIFFERENT node | YES — the record is keyed by node, so the streak restarts at 1 |
    /// | Sign-out | YES — `resetForLogout` |
    /// | App foreground | NO — foreground is the trigger to ACT on a trip, not to forget it |
    /// | Network / interface change | NO — a new SSID does not revive a revoked peer |
    /// | A tunnel the extension holds carries traffic again | YES — by the extension, `HeldTunnel` |
    func checkCircuitBreaker() {
        actOnTunnelHeartbeat()
        checkLostKey()
        askLeftVPN()
        // Nobody has read the on-demand rule since it may have changed
        // (`OnDemandMark`): the extension waits for the word.
        if TunnelBreakerStore.shared.onDemandMark == .unsure { vpnManager.refreshKillSwitchState() }
        let store = TunnelBreakerStore.shared
        guard let record = store.record else {
            breakerTrip = nil
            failOpenAppliedFor = nil
            return
        }
        // A trip is what the extension knew then. While a tunnel runs, ask it
        // now; its no comes back here (`silentTrip`).
        if TunnelQuestion.isDue(record, tunnelIsUp: vpnManager.tunnelIsUp,
                                silent: silentTrip, actedOn: failOpenAppliedFor) {
            askTunnel(about: record)
            return
        }
        // A redial that waits for the user to choose a server asks once more.
        if record.trippedAt != nil { redialPause?.tunnelDied() }
        guard TunnelCircuitBreaker.isTripped(record, now: Date()) else {
            // Either still under budget (leave the streak alone — it is how the
            // next failure knows it is the third, not the first) or a trip whose
            // cooldown has lapsed, which is spent state: drop it so the next
            // failure starts a clean streak.
            if record.trippedAt != nil {
                // On a cold start the profile is not loaded yet. Keep the trip
                // until it is known whether a tunnel runs.
                guard let isUp = vpnManager.tunnelIsUp else {
                    breakerTrip = nil
                    return
                }
                // The extension stopped its liveness loop when it tripped and
                // holds the dead tunnel in place. If the cooldown lapses while
                // that tunnel is still up and no fail-open ran, clearing the
                // record alone leaves the device blocked while Home says
                // Protected -- so finish the fail-open first. Not clearing on a
                // failed attempt keeps it retried next tick.
                if isUp || isConnected, failOpenAppliedFor != record {
                    // #605 review LOW-3: while the host's own rebuild, switch or
                    // disconnect owns the session (the hand-off gate's `.wait`,
                    // same `busy`), failing open would stop it mid-swap and
                    // DELETE the key it is replacing. Retried next tick, like a
                    // fail-open that could not run.
                    guard !(isRebuildingLive || isTearingDownForRedial) else { return }
                    guard vpnManager.failOpenAndStop() else { return }
                    releaseServerSlot()
                    resetSessionState()
                    // The record goes now, so the banner cannot say it.
                    error = TunnelCircuitBreaker.userMessage(for: record)
                }
                store.clear()
            }
            breakerTrip = nil
            failOpenAppliedFor = nil
            return
        }
        // As above for a lapsed trip: while the app's own rebuild, switch or
        // disconnect owns the session, failing open would stop the VPN and turn
        // the kill switch off in the middle of it. The new peer has no
        // handshake yet, so the extension cannot say yes either. The next pass
        // asks again; a switch that succeeds has cleared the trip by then.
        guard !(isRebuildingLive || isTearingDownForRedial) else { return }
        // The banner is published on every other pass — the user must be told
        // even on one where the teardown cannot run yet.
        breakerTrip = record
        // The TEARDOWN, though, is latched separately from the banner. Latching
        // on `breakerTrip` would mean a pass that failed to act (cold start:
        // `init` runs before `loadManager()`'s async completion assigns the
        // manager, so `failOpenAndStop()` has nothing to act on) could never try
        // again — a fail-open that silently does not happen is the whole bug.
        guard failOpenAppliedFor != record else { return }
        debugLog("[VpnViewModel] circuit breaker tripped (%@ x%ld) — failing open",
                 record.kind.rawValue, record.consecutiveFailures)
        guard vpnManager.failOpenAndStop() else { return }   // retried next tick
        failOpenAppliedFor = record
        // MR-2524: the extension's heartbeat heard the server END this session
        // (revoked, evicted, the Free allowance, a Multi-Hop node gone) and
        // stopped it through this trip. Now it ends as when the host's own beat
        // hears that reply (`endSessionForServer`): the key is already gone, so
        // the handle is dropped rather than DELETEd; the trip has done its job
        // and is forgotten; and the user reads that ending's sentence, not the
        // trip's generic one.
        if let ending = takeTunnelHeartbeatEnding() {
            setActiveKeyId(nil)
            resetSessionState()
            clearCircuitBreaker()
            heartbeatEnding = ending
            error = ending.message
            return
        }
        // Best-effort, exactly like every other call site: the DELETE may well
        // fail while the tunnel is still tearing down, and the next connect from
        // this deviceId reclaims the slot server-side anyway.
        releaseServerSlot()
        resetSessionState()
    }

    /// Ask the extension whether the tunnel answers before stopping it for
    /// `record`. Yes: the tunnel is left as it is, and the extension clears the
    /// trip once the tunnel has proven itself; until then every pass asks
    /// again. No, or no reply: this pass goes on as it would without asking.
    private func askTunnel(about record: TunnelBreakerRecord) {
        guard !isAskingTunnel else { return }
        isAskingTunnel = true
        Task { [weak self] in
            let answers = await self?.vpnManager.tunnelAnswers() ?? false
            guard let self else { return }
            self.isAskingTunnel = false
            guard !answers else {
                self.breakerTrip = nil
                return
            }
            self.silentTrip = record
            self.checkCircuitBreaker()
            self.silentTrip = nil
        }
    }

    /// The trip the extension has just said no about: set for the one pass that
    /// acts on it.
    private var silentTrip: TunnelBreakerRecord?
    private var isAskingTunnel = false

    /// Forget the breaker entirely. See the reset table on
    /// `checkCircuitBreaker()` for who calls this and why.
    private func clearCircuitBreaker() {
        TunnelBreakerStore.shared.clear()
        breakerTrip = nil
        failOpenAppliedFor = nil
    }

    /// The trip whose fail-open teardown has ACTUALLY been performed. Separate
    /// from `breakerTrip` so a pass that could not act (no manager loaded yet)
    /// retries, while a pass that did act does not re-tear-down every 30 s.
    private var failOpenAppliedFor: TunnelBreakerRecord?

    // MARK: - A VPN whose key is gone

    /// iOS would dial the VPN again and cannot: the rule goes off, so that the
    /// device is online, and the app says so. Whoever is signed in, or nobody.
    private func checkLostKey() {
        guard !isCheckingKey, keyLook.isLost else { return }
        isCheckingKey = true
        Task { [weak self] in
            let isLost = await LostVPNKey.isLost(
                look: { [weak self] in self?.keyLook ?? LostVPNKey.Look(isBusy: false, redials: false, hasKeys: nil) },
                pause: { try? await Task.sleep(for: LostVPNKey.pause) })
            guard let self else { return }
            self.isCheckingKey = false
            guard isLost, self.vpnManager.failOpenAndStop() else { return }   // retried at the next check
            self.releaseServerSlot()
            self.resetSessionState()
            self.clearCircuitBreaker()
            // What the extension wrote down about its start is said here.
            _ = self.vpnManager.takeExtensionFailure()
            self.error = LostVPNKey.ended
        }
    }

    private var isCheckingKey = false

    /// The rule counts only when both this app and the system hold it: the app
    /// may just have ended the VPN, or somebody switched it off in the Settings
    /// of iOS.
    private var keyLook: LostVPNKey.Look {
        let isBusy = isConnected || vpnManager.tunnelIsUp == true || isRebuildingLive || isTearingDownForRedial
            || isSwitching || isReapplyingSettings || appDialWaits
        let redials = vpnManager.killSwitchState?.redialsOnDrop == true && killSwitchSystem?.redialsOnDrop == true
        return LostVPNKey.Look(isBusy: isBusy, redials: redials,
                               hasKeys: redials && !isBusy ? vpnManager.hasTunnelKeys : nil)
    }

    // MARK: - A VPN that outlived its sign-in

    /// What is known of it (`LeftVPN`). nil: there is none, or nobody has asked.
    @Published private var leftVPN: LeftVPN.State?
    private var isAskingLeftVPN = false

    /// What Home says about it. The words change with the VPN.
    var leftVPNWords: String? {
        LeftVPN.words(leftVPN, isProtected: isProtected && !isReconnecting)
    }

    /// Ask the tunnel at every check whether it answers.
    private func askLeftVPN() {
        guard LeftVPN.isKept(in: .standard), vpnManager.tunnelIsUp == true, !isAskingLeftVPN else { return }
        isAskingLeftVPN = true
        Task { [weak self] in
            let answers = await self?.vpnManager.tunnelAnswers() ?? false
            guard let self else { return }
            self.isAskingLeftVPN = false
            guard LeftVPN.isKept(in: .standard), self.vpnManager.tunnelIsUp == true else { return }
            self.leftVPN = answers ? .answers : .silent
        }
    }

    /// The VPN is off, so what it needed goes too.
    /// - Parameter wasOn: it was on until now. Then the app says that it is off.
    private func leftVPNIsOff(wasOn: Bool) {
        guard LeftVPN.isKept(in: .standard) else { return }
        LeftVPN.forget(in: .standard)
        keychain.clearAllSharedSecrets()
        leftVPN = wasOn ? .off : nil
    }

    private func forgetLeftVPN() {
        LeftVPN.forget(in: .standard)
        leftVPN = nil
    }

    /// Somebody has signed in (`AuthViewModel.onSignedIn`).
    /// - Parameter keepsVPN: a VPN that still runs belongs to the same account.
    func signedIn(keepsVPN: Bool) {
        forgetLeftVPN()
        guard isConnected || isConnecting || isReconnecting
                || vpnManager.killSwitchState?.redialsOnDrop == true else { return }
        guard !keepsVPN else {
            // The tunnel still checks in with the old sign-in. It is rebuilt
            // on its route once the server list is there, as for a changed
            // setting, and then checks in with the new one.
            isQueuedForSignIn = !reapplyQueued
            reapplyQueued = true
            return
        }
        // Here only: the sign-in that could release its slot is over.
        tearDownForAccountDeletion()
        clearCircuitBreaker()
        TunnelBreakerStore.shared.clearHeartbeatRecords()
        error = LeftVPN.wasAnotherAccounts
    }

    // MARK: - The extension's heartbeat (MR-2524)

    /// Carry out what the tunnel extension's own heartbeat decided with
    /// `HeartbeatPolicy` and handed over (`TunnelBreakerStore.heartbeatHandOff`):
    /// a rebuild or a move, which only the host can mint a key for, or an
    /// ending whose trip has lapsed. While the app is suspended the extension's
    /// beat is the only one running, and the host's own beat cannot hear a
    /// reply through a tunnel whose node has dropped the peer, so without this
    /// the host's decision was skipped whenever the extension heard first.
    ///
    /// Exactly what `sendHeartbeat` does with the same reply, under its gate:
    /// only for the live session the verdict is about (`keyId`), never while a
    /// disconnect, a switch or a rebuild owns it, through the same rebuild
    /// budget and into the same paths. A verdict about another session is
    /// dropped; one for a session not up yet (a cold start seeds the status a
    /// moment later) waits for the next pass.
    ///
    /// An ending the extension stopped through the breaker is said by the
    /// breaker's fail-open (`checkCircuitBreaker`), which stops the session
    /// first. A rebuild or a move goes ahead even past a trip: the extension's
    /// data-plane check trips on the very key the server released, and a fresh
    /// key is the recovery that trip waits for (`TunnelFailureKind.revoked`).
    /// The rebuild budget still bounds it, as it bounds the host's own beat.
    ///
    /// MR-2575: this is iOS's reap handler. A reap is recorded only after the
    /// node has dropped the peer, so no beat that rides the tunnel can read
    /// it. The chain that does:
    /// 1. the extension's liveness check (MR-1622) judges the tunnel dead;
    /// 2. its dead-key probe, sent outside the tunnel (MR-1623, the owner's
    ///    decision (a) on MR-2339), reads `reaped`;
    /// 3. the beat's path hands `.rebuild` over and leaves the tunnel up;
    /// 4. this function carries it into `rebuildAfterReap`, first thing in
    ///    each place `checkCircuitBreaker` runs.
    ///
    /// ReapChainGuardTests pins every link.
    private func actOnTunnelHeartbeat() {
        let store = TunnelBreakerStore.shared
        guard let handOff = store.heartbeatHandOff else { return }
        // Nobody is signed in: there is no new key to ask for, and a tunnel
        // that is dead ends through the breaker. The keychain says it, because
        // the first pass runs before `isSignedIn` is wired.
        guard keychain.accessToken != nil || keychain.refreshToken != nil else { return }
        // A redial that only waits for its next request does not hold an ending
        // up: the server has ended the session, and nothing more is asked for it.
        if redialPause?.isWaiting == true, let ending = takeTunnelHeartbeatEnding() {
            clearCircuitBreaker()
            endSessionForServer(ending)
            return
        }
        // The gate (`HeartbeatHandOffGate`, run by HeartbeatRouteTests).
        switch HeartbeatHandOffGate.admit(handOffKeyId: handOff.keyId, activeKeyId: activeKeyId,
                                          isConnected: isConnected,
                                          busy: isRebuildingLive || isTearingDownForRedial) {
        case .drop:
            store.clearHeartbeatHandOff(handOff)
            return
        case .wait:
            return
        case .proceed:
            break
        }
        let now = Date()
        // MR-2524 review F1: the session's route first, as in `sendHeartbeat`.
        // A rebuild or a move waits while a host started cold matches the
        // route it kept, and without one it ends: never a guessed route.
        keptRoute?.trust(for: handOff.verdict.hostOutcome(multiHop: activeMultiHop != nil))
        let route = heartbeatRouteKnowledge(for: handOff.keyId)
        let routed = HeartbeatRouting.carry(
            handOff.verdict.hostOutcome(multiHop: activeMultiHop != nil), knowing: route)
        guard case .act(let decided, let clearTrip) = HeartbeatHandOffGate.step(
            routed: routed, tripped: TunnelCircuitBreaker.isTripped(store.record, now: now)) else { return }
        store.clearHeartbeatHandOff(handOff)
        if clearTrip { clearCircuitBreaker() }
        let outcome = heartbeatRebuildBudget.admit(decided, now: now)
        let step: String
        switch outcome {
        case .keep: step = "keep"
        case .rebuild: step = "rebuild"
        case .moveServer: step = "move"
        case .end: step = "end"
        }
        // Counts only, as Console shows it for the device check: the verdict,
        // what the app did, and how long the verdict waited for the app.
        debugLog("[VpnViewModel] extension heartbeat: %@ -> %@ after %.0f s",
                 handOff.verdict.rawValue, step, max(0, now.timeIntervalSince1970 - handOff.decidedAt))
        switch outcome {
        case .keep:
            break
        case .rebuild:
            rebuildAfterReap()
        case .moveServer:
            moveOffDrainedServer()
        case .end(let ending):
            endSessionForServer(ending)
        }
    }

    /// The ending the extension's heartbeat stopped this session for, taken
    /// once; nil when the trip is not one (the data-plane check's own).
    private func takeTunnelHeartbeatEnding() -> HeartbeatEnding? {
        let store = TunnelBreakerStore.shared
        guard let handOff = store.heartbeatHandOff, let keyId = activeKeyId, handOff.keyId == keyId,
              case .end(let ending) = handOff.verdict.hostOutcome(multiHop: activeMultiHop != nil) else {
            return nil
        }
        store.clearHeartbeatHandOff(handOff)
        return ending
    }

    // MARK: - Port Forwarding

    func loadPortForwards() {
        guard hasSession else { return }
        guard !isLoadingPortForwards else { return }
        isLoadingPortForwards = true
        portForwardError = nil
        Task {
            defer { isLoadingPortForwards = false }
            do {
                portForwards = try await api.fetchPortForwards()
            } catch {
                portForwardError = error.localizedDescription
                reportUnauthorized(error)
            }
        }
    }

    func createPortForward(internalPort: Int, proto: String) {
        Task {
            do {
                let entry = try await api.createPortForward(port: internalPort, proto: proto)
                portForwards.append(entry)
                portForwardError = nil
            } catch {
                // "Port forwarding requires a Sovereign subscription", "No
                // active VPN connection…" — backend refusals, shown verbatim
                // on the Port Forwarding screen itself.
                portForwardError = error.localizedDescription
                reportUnauthorized(error)
            }
        }
    }

    func deletePortForward(id: String) {
        Task {
            do {
                try await api.deletePortForward(id: id)
                portForwards.removeAll { $0.id == id }
            } catch {
                portForwardError = error.localizedDescription
                reportUnauthorized(error)
            }
        }
    }

    // MARK: - Private

    private func handleStatusChange(_ status: NEVPNStatus) {
        // Every arm/disarm path either is, or coincides with, a status
        // transition (arming happens post-handshake, disarming in
        // disconnect()/stale-rule cleanup), so snapshotting here keeps the
        // published value honest without polling the system profile.
        killSwitchSystem = vpnManager.killSwitchState
        // MR-2371: what the session WAS, read before the branches below change
        // it, for `ReconnectWatch`. The app drives a live switch, a settings
        // rebuild and its own teardown-then-redial; the system re-dials a drop
        // only while its on-demand Connect rule is armed (disarmed by every
        // stop of the app's own BEFORE it stops: `VPNManager.disconnect()`,
        // `failOpenAndStop()`).
        let wasConnected = isConnected
        let wasProven = tunnelPhase == .protected
        let appDriven = isSwitching || isRebuildingLive || isReapplyingSettings || isTearingDownForRedial
        let redialsOnDrop = killSwitchSystem?.redialsOnDrop ?? false
        func watch(_ watched: ReconnectWatch.Status) {
            updateReconnect {
                $0.observe(watched, wasConnected: wasConnected, wasProven: wasProven,
                           appDriven: appDriven, redialsOnDrop: redialsOnDrop)
            }
        }
        switch status {
        case .connected:
            // MR-974: up from down is a NEW session, "Connecting…" until its
            // first inbound bytes (the stats timer and the handshake arm below
            // sample them). A repeated `.connected`, or the end of a reassert,
            // is the same session and keeps its proof.
            // Leaving `.reasserting` (isReconnecting) is a new proof window too:
            // "Protected" must wait for a handshake after the re-dial, not
            // ride the proof the previous path earned.
            if !isConnected || isReconnecting { resetHandshakeProof() }
            // MR-2371: the system's re-dial of a dropped session stays
            // "Reconnecting…" until this session proves a handshake
            // (`noteHandshake`); a reassert ends here, as before.
            watch(.connected)
            isConnected = true
            isConnecting = false
            isReapplyingSettings = false
            // MR-1948: a tunnel is up, so the server's earlier "not yet" is spent.
            autoDialNotBefore = nil
            // The connected session is owned here rather than at request time so
            // it also covers tunnels the system brings up on its own (on-demand
            // rules, or a reassert after a network change). Previously those
            // paths left the duration pinned at 00:00 with the byte counters
            // frozen at zero, because only connect() ever started the timer.
            if connectedSince == nil { connectedSince = Date() }
            // The tunnel is up on the server we just dialled — record which node
            // it actually is and clear any in-flight live-switch flag, so the UI
            // stops lying about egress the instant the new peer is real. For a
            // Multi-Hop session the node this device talks to is the ENTRY node,
            // never the unrelated `selectedServer` the user last browsed to.
            // For a VPN an earlier start of the app dialled, first its route
            // comes back.
            putRouteBack()
            connectedServerId = activeMultiHop?.entry.id ?? selectedServer?.id
            keepHeartbeatRoute()
            // Without the route, never the app's own pick.
            if runningRoute != .known { connectedServerId = keptRoute?.nodeId }
            isSwitching = false
            // On-demand is armed only after a REAL handshake — see
            // armKillSwitchAfterHandshake(). NEVPNStatus.connected means the
            // extension started, NOT that WireGuard completed a handshake, and
            // arming on that alone is what turns a tunnel that can never
            // handshake into an endless re-dial the user cannot escape without
            // disabling the VPN in iOS Settings.
            // #351: consume the revert marker on the TRANSITION, not inside the
            // arm — the arm runs in its own Task and a second `.connected` for
            // the same session would otherwise inherit the same marker. Read
            // and cleared in one main-actor step, so exactly one arm can see it.
            let restoredRule = restoredRuleAwaitingConnected
            restoredRuleAwaitingConnected = nil
            // Review of #634: a session whose on-demand rule is ALREADY armed
            // here (a reassert's end, the system's re-dial of a drop, a peer
            // restored under it) must never reach the fresh-dial fail-open. `redialsOnDrop`
            // is the profile as it stood at this transition: the app's own
            // connect saved it with on-demand OFF.
            let ruleAlreadyArmed = HandshakeArm.ruleAlreadyArmed(restoredRule: restoredRule,
                                                                 onDemandRuleArmed: redialsOnDrop)
            Task { [weak self] in
                await self?.armKillSwitchAfterHandshake(ruleAlreadyArmed: ruleAlreadyArmed,
                                                        peerWasRestoredInPlace: restoredRule != nil)
            }
            startStatsTimer()
            startHeartbeat()
        case .reasserting:
            isConnecting = true
            putRouteBack()
            watch(.reasserting)
        case .connecting:
            // A connect that begins while a session was live is a re-dial, not
            // a first connect (isConnected is still true across `.reasserting`);
            // so is the system's re-dial of a session that dropped (MR-2371).
            watch(.connecting)
            isConnecting = true
            putRouteBack()
        case .disconnected, .invalid:
            // An OS-initiated drop carries the extension's failure reason. Show
            // it: a tunnel torn down by iOS because the provider failed to start
            // otherwise looks identical to a user disconnect, which is precisely
            // why a start-up failure could masquerade as an unexplained loop.
            // Prefer the extension's own account of what went wrong: it names
            // the exact failure (a keychain read, a config parse) where iOS's
            // lastDisconnectError is often nil or generic.
            if isConnected || isConnecting, error != LostVPNKey.ended {
                // MR-2212: the retry's own dial went down before it could
                // answer (not the teardown that precedes it): its "Trying
                // another server…" is over, and the reason below is the answer.
                // MR-2343: the same for the heartbeat's move off a drained
                // server and its quiet rebuild ("Reconnecting…").
                if relayRecovery == .tryingAnotherServer || relayRecovery == .reconnecting
                    || relayRecovery == .serverNotAvailable,
                   !isTearingDownForRedial { relayRecovery = nil }
                // The renewal's own tunnel. While its request is still out, this is
                // the end of the tunnel before it.
                if renewal != nil, !appDialWaits {
                    renewal = nil
                    dropRedialWords()
                }
                if let appexReason = vpnManager.takeExtensionFailure() {
                    error = "Tunnel failed: \(appexReason)"
                } else if let reason = vpnManager.lastDisconnectReason {
                    error = "Tunnel failed: \(reason)"
                }
            }
            isConnected = false
            isConnecting = false
            // MR-2371: a live session that dropped while the system's on-demand
            // rule is armed is dialled again by iOS: "Reconnecting…", not
            // "Connection failed". The reason stays on the banner meanwhile.
            watch(.disconnected)
            if isReconnecting, let dropReason = error { recoveringFromError = dropReason }
            // A changed setting that waited for the list now waits for a dial.
            if !isReconnecting, settingsNote != nil { settingsNote = RunningRoute.SettingsStep.nextConnect.note }
            resetHandshakeProof()
            quantumActive = false
            connectedSince = nil
            // Match disconnect(): an OS-initiated drop must not leave the last
            // session's byte counts on screen for the next connection.
            bytesReceived = 0
            bytesSent = 0
            stopStatsTimer()
            stopHeartbeat()
            if !redialsOnDrop { leftVPNIsOff(wasOn: wasConnected) }
            // #351: the session a revert restored is over, so its marker is
            // spent. Bounding it here is what stops a revert whose restore
            // never raised `.connected` at all from describing the NEXT
            // session's peer. A latched marker could not leak traffic — it only
            // ever suppresses a fail-OPEN — but it would leave a genuinely dead
            // fresh tunnel blocking until the breaker trips, and a flag that
            // outlives the thing it describes is how these fixes rot.
            restoredRuleAwaitingConnected = nil
            // `activeKeyId` deliberately survives here: a transient OS drop
            // (network change with the kill switch re-dialling) resumes the
            // SAME server-side session, and a settings blip passes through
            // .disconnected on its way back up. Only a user disconnect or a
            // server-side revocation clears the handle.
        case .disconnecting:
            isConnecting = false
            // MR-2371: the same rule as `.disconnected`, so a drop the system
            // re-dials never flashes "Protected" on its way down.
            watch(.disconnecting)
        @unknown default:
            break
        }
        // LAST, deliberately. A trip can land on either edge — the extension
        // holds a dead tunnel at `.connected`, or cancels into `.disconnected` —
        // and the recovery must win over whatever the branch above just set.
        // Running it first would let `.connected` re-arm the timers the
        // fail-open had just torn down.
        //
        // No recursion risk: `failOpenAndStop()` provokes another status change,
        // but the second pass sees the SAME record already in
        // `failOpenAppliedFor` and returns before touching the tunnel again.
        checkCircuitBreaker()
    }

    private func resetSessionState() {
        // #351: the session is gone, so the revert marker describes nothing.
        // `isTearingDownForRedial` is deliberately NOT cleared here — this runs
        // from `disconnect()`, which a user can tap INSIDE the teardown window,
        // and clearing it there would re-open the double-dial gap it closes.
        restoredRuleAwaitingConnected = nil
        deviceNotice = nil
        isConnected = false
        isConnecting = false
        // MR-2371: the app took over (a disconnect, sign-out, the breaker's
        // fail-open, a teardown of its own): nothing is being brought back,
        // and a kept settings change is the next dial's to read.
        updateReconnect { $0.stop() }
        reapplyQueued = false
        settingsNote = nil
        // The notice spoke of this session. Only the notice itself goes, never
        // a later message.
        if let notice = failClosedNotice {
            failClosedNotice = nil
            if error == notice { error = nil }
        }
        renewal = nil
        dropRedialWords()
        resetHandshakeProof()
        quantumActive = false
        connectedSince = nil
        connectedServerId = nil
        setSessionShieldGate(nil, keyId: nil)
        activeMultiHop = nil
        isSwitching = false
        bytesReceived = 0
        bytesSent = 0
        // MR-2343: the grace notice and the last good beat belong to this session.
        quotaGrace = nil
        lastHeartbeatOkAt = nil
        stopStatsTimer()
        stopHeartbeat()
        leftVPNIsOff(wasOn: true)
    }

    /// Live server switch (Review #3). Tapping a different node while connected
    /// must reconnect the tunnel — not just relabel the UI. Same-node taps and
    /// taps while disconnected fall back to a plain selection. The server
    /// picked while connecting, or while the system brings a dropped session
    /// back, is the one that is dialled (`ServerPick`).
    func selectServerLive(_ server: ServerInfo) {
        guard server.accessible else { return }
        guard isConnected || isConnecting || isReconnecting else {
            selectServer(server)
            return
        }
        // REFUSE to downgrade a live Multi-Hop session (desktop S-5 semantics,
        // Dashboard.tsx): a single server cannot express the pair, so a switch
        // here would silently drop the second hop while the user kept paying
        // for — and believing in — a separation that no longer existed.
        if activeMultiHop != nil {
            error = MultiHopSwitchRefusal.message
            return
        }
        // Nor for a pair whose route is not back.
        if runsKeptPair {
            error = MultiHopSwitchRefusal.message
            return
        }
        // A redial that waits for its next request takes the pick, also one that
        // is the server of the running session.
        if retargetRedial(to: server) { return }
        // The server this VPN goes to. While connecting, `connectedServerId` is
        // the session before, or nil. A VPN the app has stopped to dial again
        // goes nowhere: a tap on its server is a pick like any other.
        if !isTearingDownForRedial,
           server.id == (isConnected ? connectedServerId : shownServer?.id) {
            // It is selected again, should another one have been picked since.
            putRouteBack()
            return
        }
        // The same gate every other entry point reads (#336: one decision, not
        // five), switched on rather than collapsed to a Bool because this door
        // treats two of its reasons differently — and an exception that is
        // written down is one a later reader can check.
        switch TunnelDialGate.block(isConnecting: isConnecting,
                                    isRebuildingLive: isRebuildingLive,
                                    isTearingDownForRedial: isTearingDownForRedial) {
        case .some(.liveRebuildInFlight):
            // A switch is already being swapped in place: never stack a second
            // rebuild on it, it commits or reverts on its own.
            return
        case .some(.tearingDownForRedial):
            // The app has stopped the VPN to dial again: the pick is for that
            // dial. (Once the teardown has landed, the guard above makes a tap
            // the same plain selection.)
            selectServer(server)
            return
        case .some(.dialInFlight), .none:
            // `.dialInFlight` is NOT a refusal here: a tap while the first dial
            // is still in flight is the documented switch-while-connecting
            // case, and `ServerPick` routes it to the legacy
            // stop-wait-redial path on purpose.
            break
        }
        let pick = ServerPick.of(isConnected: isConnected, isConnecting: isConnecting,
                                 answered: handshakeProven, rule: onDemandRule,
                                 hasNetwork: phoneHasNetwork)
        if pick == .nextConnect {
            debugLog("[VpnViewModel] another server picked without a network — the on-demand rule stays")
            selectServer(server)
            return
        }
        // A switch that does not take goes back to the server of the running
        // VPN, or to none; never to the app's own pick.
        let previous = runningRoute == .known ? selectedServer : nil
        selectedServer = server
        error = nil
        isSwitching = true
        guard pick == .inPlace else {
            // No settled session to swap under: the dial or the tunnel ends,
            // and after its teardown this server is dialled.
            legacyRebuild(.single(server))
            return
        }
        // MR-2624: a switch of the user's own is a new start, as a connect of
        // theirs is (Android: a USER dial): its one retry again, shared with
        // the fresh-connect retry, and anything older still waiting on a
        // retry stands down, its "Trying another server…" with it.
        relayRetryBudget.refill()
        relayRetryGeneration &+= 1
        relayRecovery = nil
        // REBUILD (Mobile-Client #159): swap the peer on the live session; the
        // kill switch stays armed throughout. See `rebuildLive`. MR-2624: a
        // new server that never answers is retried once in its country.
        Task { [weak self] in
            _ = await self?.rebuildLive(.single(server), cause: .serverSwitch, revertSelectionTo: previous)
        }
    }

    // MARK: - Live rebuild (Mobile-Client #159)

    private enum RebuildTarget {
        case single(ServerInfo)
        case multiHop(entry: ServerInfo, exit: ServerInfo)
    }

    /// Everything one rebuild attempt needs to finish, whichever way it ends.
    private struct RebuildContext {
        let target: RebuildTarget
        /// MR-2624: what the rebuild is for: only a switch the user made retries.
        let cause: LiveRebuildCause
        /// `relayRetryGeneration` as the rebuild began. It has moved once the user
        /// has disconnected or signed out (`isOver`).
        let generation: Int
        /// Selection to put back if the switch does not take (server switch only).
        let previous: ServerInfo?
        /// The key the live tunnel is riding — the one the server defers.
        let oldKeyId: String
        /// What was known of that key's route before the attempt.
        let oldRouteKnown: Bool
        let oldKeptRoute: HeartbeatRoute?
        /// The live profile + secrets, for the swap-back.
        let snapshot: TunnelProfileSnapshot
        /// The minted config, once /connect answered.
        var newConfig: VPNConnectionConfig?
        var confirmedRoute: String?
        /// The running VPN's pair and node before the attempt, for a pair that
        /// does not take, and the pair that was swapped in.
        let oldPair: MultiHopSession?
        let oldServerId: String?
        var swappedPair: MultiHopSession?
    }

    /// In-place live rebuild. The `/connect` goes THROUGH the live tunnel with
    /// `rebuild: true` + the key it is riding (`currentKeyId`); the server
    /// defers that ONE key's eviction until the new peer handshakes (its
    /// sweeper retires it — birdo-web `VpnService.sweepSupersededPeers`); the
    /// peer is swapped on the running utun (`WireGuardAdapter.update`, no
    /// interface drop); and only once the NEW peer has delivered bytes does this
    /// client consider the old key released. The session never drops, so the
    /// kill switch never disarms. If the new peer never answers, the snapshot is
    /// swapped back — its peer is still on its node, and the server keeps it
    /// because it is the live one.
    ///
    /// Every outcome goes through `LiveRebuildPolicy` (LiveRebuild.swift) and
    /// `finishRebuild` is its only interpreter. The ONE directive that may stop
    /// the tunnel is `legacyDisconnectFirst`, reached solely when the SERVER
    /// cannot or will not defer our key: it does not know the fields, it did
    /// not echo the key, or it refused the rebuild for a key it holds no live
    /// session under / a route change it will not make in place
    /// (`RebuildRefusal`). No error path stops the tunnel or disarms on-demand.
    ///
    /// MR-2624: `attemptRebuild` makes the attempt and `finishRebuild` ends it.
    /// A switch the user made whose new server never answered is swapped
    /// back, and its one retry (`retrySilentSwitch`) starts once this
    /// rebuild has ended. The retry's own rebuild comes through here too
    /// (`.switchRetry`), and never takes the disconnect-first path. A pair of
    /// the Multi-Hop screen (`.multiHopPick`) does not take it from here either:
    /// `switchToMultiHop` stops and dials by itself.
    /// - Returns: what the rebuild's attempt observed; nil when none ran.
    @discardableResult
    private func rebuildLive(_ target: RebuildTarget, cause: LiveRebuildCause,
                             revertSelectionTo previous: ServerInfo?) async -> LiveRebuildEvent? {
        guard !isRebuildingLive else { return nil }
        guard let oldKeyId = activeKeyId else {
            // `switchToMultiHop` stops and dials by itself.
            if cause == .multiHopPick { return nil }
            // MR-2624: a switch's retry never stops the tunnel; it ends here.
            if cause == .switchRetry { return nil }
            // No server handle for the live session (an install upgraded under a
            // live tunnel from a build that never stored one): nothing the server
            // could defer against — today's path.
            debugLog("[VpnViewModel] rebuild: live session has no connection handle — using the disconnect-first path")
            legacyRebuild(target)
            return nil
        }
        let snapshot: TunnelProfileSnapshot
        do {
            snapshot = try vpnManager.snapshotRunningProfile()
        } catch {
            if cause == .multiHopPick { return nil }
            // MR-2624: a switch's retry never stops the tunnel; it ends here.
            if cause == .switchRetry { return nil }
            debugLog("[VpnViewModel] rebuild: could not snapshot the live profile — using the disconnect-first path")
            legacyRebuild(target)
            return nil
        }
        isRebuildingLive = true
        var flagsOwnedElsewhere = false
        defer {
            isRebuildingLive = false
            if !flagsOwnedElsewhere {
                isReapplyingSettings = false
                isSwitching = false
            }
            // Review of #634: a settings change kept while this rebuild ran.
            applyQueuedReapply()
        }
        var ctx = RebuildContext(target: target, cause: cause, generation: relayRetryGeneration,
                                 previous: previous, oldKeyId: oldKeyId,
                                 oldRouteKnown: runningRoute == .known, oldKeptRoute: keptRoute,
                                 snapshot: snapshot, newConfig: nil, confirmedRoute: nil,
                                 oldPair: activeMultiHop, oldServerId: connectedServerId, swappedPair: nil)
        let event = await attemptRebuild(&ctx)
        flagsOwnedElsewhere = await finishRebuild(event, ctx)
        return event
    }

    /// MR-2624: steps 1-5 of one in-place rebuild, for a switch, a settings
    /// change and a switch's retry alike. Returns what it observed, for
    /// `finishRebuild` to end; `ctx` takes the minted config and the
    /// confirmed route. A step that fails puts its words on screen first,
    /// as before, and returns. Once the user has disconnected or signed out
    /// (`isOver`, asked after each wait), it only returns.
    private func attemptRebuild(_ ctx: inout RebuildContext) async -> LiveRebuildEvent {
        let target = ctx.target
        let oldKeyId = ctx.oldKeyId

        // 1. /connect THROUGH the live tunnel, telling the server which key it rides.
        let config: VPNConnectionConfig
        do {
            switch target {
            case .single(let server):
                config = try await api.getConnectConfig(serverId: server.id, rebuildOf: oldKeyId)
            case .multiHop(let entry, let exit):
                config = try await api.getMultiHopConfig(entryId: entry.id, exitId: exit.id, rebuildOf: oldKeyId)
            }
        } catch where isOver(ctx) {
            // Disconnected or signed out while the request was out. As in
            // `connect()`: its failure is not shown, and signs nobody out.
            return .configRequestFailed
        } catch let apiError as APIError where apiError.isRebuildFieldRejection {
            // The server does not know `rebuild` — read from the validation
            // error's own words, never from a bare 400. It would evict our own
            // peer mid-request, so use the pre-#159 path (leaks the gap as
            // today; never a blackhole).
            debugLog("[VpnViewModel] rebuild: server does not know the rebuild fields — using the disconnect-first path")
            return .serverDoesNotKnowRebuild
        } catch let refusal as RebuildRefusedError {
            // The server REFUSED the rebuild before touching anything (2xx
            // {success:false, rebuildRefused}): nothing evicted, nothing minted.
            // The policy decides by code — `unknown-current-key` (no live
            // session under the handle we ride: nothing to defer, nothing to
            // blackhole, and every later rebuild refused the same way) and
            // `same-entry-exit-change` take the disconnect-first path; the rest
            // keep the session and show the server's words. The log names the
            // classified event, never the server's string.
            let event = RebuildRefusal.event(forCode: refusal.code)
            debugLog("[VpnViewModel] rebuild: refused by the server — %@", String(describing: event))
            // Not a connect refusal: whatever the banner shows next, it is no
            // longer one that offers the plans.
            connectRefusal = nil
            if !LiveSwitchRetry.directive(for: event, cause: ctx.cause).stopsTheTunnel {
                self.error = refusal.message
            }
            return event
        } catch {
            // Old tunnel untouched, still protected. MR-1948: a retryable 503
            // lands here too — the live PQ session is kept, exactly as for any
            // other failed request (Android: LiveRebuildPolicy REQUEST_FAILED),
            // and nothing is re-requested without it.
            holdAutomaticDials(after: error)
            showUpdateRequired(after: error)
            noteRefusal(after: error)
            noteDialFailure(after: error)
            self.error = error.localizedDescription
            reportUnauthorized(error)
            return .configRequestFailed
        }
        // Server-side the NEW peer now exists (and, if honoured, the OLD one is
        // deferred rather than evicted).
        ctx.newConfig = config
        // MR-2374: the rebuild's PQ pair ends with this attempt: an unconfirmed
        // route, an unhonoured deferral or a failed swap ends it early, and a
        // swap has already decapsulated it (then this is a no-op).
        defer { BirdoPQManager.shared.discardHandOff(publicKey: config.pqUploadedKey) }
        // The same for an answer: its key goes back, and no route is named.
        guard !isOver(ctx) else { return .sessionGoneBeforeSwap }

        // 2. Multi-Hop: refuse a route the server did not confirm (same rule as
        //    connectMultiHop — rationale in MultiHopRoute.swift).
        if case .multiHop(let entry, let exit) = target {
            do {
                ctx.confirmedRoute = try MultiHopRouteCheck.validate(
                    config.multiHop, requestedEntryId: entry.id, requestedExitId: exit.id
                ).route
            } catch {
                connectRefusal = nil
                self.error = error.localizedDescription
                return .routeNotConfirmed
            }
        }

        // 3. Was OUR key deferred? Only an echo of the exact key counts.
        guard let newKeyId = config.keyId,
              RebuildDeferral.honoured(currentKeyId: oldKeyId, deferredKeyId: config.deferredKeyId) else {
            // The server accepted the flag but did not echo the key we ride: it
            // did not defer it (a backend that knows the field but not the echo,
            // or a handle it no longer holds), so the old peer may already be
            // gone. Today's path, minus the key this attempt minted.
            debugLog("[VpnViewModel] rebuild: server did not defer this device's current key — using the disconnect-first path")
            return .deferralNotHonoured
        }

        // 4. Swap the peer on the RUNNING session. On-demand stays armed.
        setActiveKeyId(newKeyId)
        // The new key goes to this pair from here on, so its route is kept as the
        // pair's (`keepHeartbeatRoute`). `putBackRouteKnowledge` takes it back
        // with the key.
        if case .multiHop(let entry, let exit) = target {
            let pair = MultiHopSession(entry: entry, exit: exit, route: ctx.confirmedRoute ?? "")
            ctx.swappedPair = pair
            activeMultiHop = pair
        }
        do {
            try await vpnManager.swapConfig(config: config)
        } catch VPNManagerError.noLiveSession {
            // The session went away under the swap (user disconnect, OS drop,
            // a heartbeat revoke). `applyLiveProfile` throws this BEFORE any
            // write, so nothing was swapped: keychain and persisted profile are
            // still the OLD ones. Not `.swapFailed`: its revert would fail the
            // same way into `.stayFailedClosed(false)`, pinning `activeKeyId`
            // on a NEW key nothing rides (the host heartbeat then tears the
            // re-dialled OLD tunnel down once the sweeper retires that key) and
            // telling a user who just disconnected that traffic is blocked.
            debugLog("[VpnViewModel] rebuild: session gone before the swap — releasing the minted key")
            return .sessionGoneBeforeSwap
        } catch where isOver(ctx) {
            // Disconnected or signed out during the swap. That has taken the keys
            // and the rule away, so nothing is put back.
            return .sessionGoneBeforeSwap
        } catch let swapError {
            debugLog("[VpnViewModel] rebuild: in-place swap refused — reverting to the previous profile: %@",
                     swapError.localizedDescription)
            // Deliberately NO restore here. `.swapFailed` → `.revertToOld` runs
            // the ONE revert path in `finishRebuild`: restore the snapshot so
            // the keychain, the persisted profile, the running tunnel and both
            // heartbeats name the OLD key again, and release the NEW key only
            // once that restore has succeeded. A best-effort restore here
            // followed by `.releaseNewKey` deleted the new key even when the
            // restore had failed — leaving the persisted profile, and so the
            // armed on-demand rule's re-dial, on a peer this client had just
            // deleted.
            noteDialFailure(after: swapError)
            connectRefusal = nil
            self.error = swapError.localizedDescription
            return .swapFailed
        }
        // The same for a swap that went through: no answer is waited for.
        guard !isOver(ctx) else { return .sessionGoneBeforeSwap }
        // MR-974: a different peer is under the session now, and it is not
        // "Protected" until IT answers. Reset after the swap, so every sample
        // requested from here on counts the new peer's bytes and one already in
        // flight for the old peer cannot prove it.
        resetHandshakeProof()

        // 5. Only the NEW peer's bytes prove the switch.
        return await awaitNewPeerHandshake()
    }

    /// The single interpreter of `LiveRebuildPolicy`. Returns true when the
    /// in-flight flags (`isSwitching` / `isReapplyingSettings`) are now owned by
    /// a later `.connected` or the stalled-flags watchdog rather than by
    /// `rebuildLive`'s exit.
    ///
    /// MR-2624: read through `LiveSwitchRetry.directive`, which is
    /// `LiveRebuildPolicy` for a switch and a settings change, and never stops
    /// the tunnel for a switch's retry.
    ///
    /// Not for a rebuild that is over (`isOver`): the table is for a live session,
    /// and that one has ended. Then only the new key is released. Nothing is
    /// said, put back or dialled.
    private func finishRebuild(_ event: LiveRebuildEvent, _ ctx: RebuildContext) async -> Bool {
        guard !isOver(ctx) else {
            if let newId = ctx.newConfig?.keyId { release(keyId: newId) }
            return false
        }
        let directive = LiveSwitchRetry.directive(for: event, cause: ctx.cause)
        // No identifiers in this line: no key ids, no hosts (node-agent privacy
        // guard convention, applied to client logs too).
        debugLog("[VpnViewModel] rebuild outcome: %@ -> %@", String(describing: event), String(describing: directive))
        switch directive {
        case .legacyDisconnectFirst(let releaseNewKeyFirst):
            if releaseNewKeyFirst, let newId = ctx.newConfig?.keyId { release(keyId: newId) }
            if ctx.cause == .multiHopPick {
                // `switchToMultiHop` stops and dials next. That dial reads the
                // settings itself, so nothing kept for a rebuild is still owed.
                reapplyQueued = false
                return true
            }
            legacyRebuild(ctx.target)
            return true

        case .keepSession(let followUp):
            // #351 - DERIVED from the policy, never hand-placed. This is the
            // ONE assignment of the marker, and it is what makes
            // `HandshakeArm.restoresPeerInPlace` a function the APP calls
            // rather than a table only the tests read. Written out by hand
            // inside `.revertToOld`, the marker could be deleted - reverting
            // the whole fail-open fix - with all 30 BirdoVPNTests cases still
            // green: `VpnViewModel` is not one of that bundle's sources
            // (project.yml), so no test could ever see it. Reading it from the
            // tested function is what makes those tests load-bearing on the
            // app (#336: a truth stated twice is the defect shape).
            //
            // Raised HERE, before the switch body, because `.revertToOld`'s
            // `restoreProfile` can have the `.reasserting -> .connected` it
            // provokes delivered while it is still awaiting: handleStatusChange
            // has to already know that peer was PUT BACK, not freshly dialled.
            // Monotonic (`if`, never a plain `=`): `.revertToOld` recurses into
            // `.revertFailed` -> `.stayFailedClosed`, and a failed restore must
            // not clear a marker the attempt earned. Only the end of the
            // session clears it (handleStatusChange, resetSessionState).
            //
            // The marker is the session's on-demand rule, read HERE for the
            // same reason: before the restore starts. A rebuild never changes
            // the rule, so it is what the session had.
            if HandshakeArm.restoresPeerInPlace(followUp) {
                restoredRuleAwaitingConnected = onDemandRule
            }
            // MR-2373 (review of #674, L2): DERIVED from the table as well.
            // Every ending that leaves the NEW peer as the session (a commit,
            // the OS re-dialling the persisted new profile, failing closed on
            // the new key) carries the gate the NEW request was built under,
            // persisted with the new key; every other ending keeps the old one.
            if followUp.sessionIsNewPeer {
                setSessionShieldGate(ctx.newConfig?.dialedShieldGate, keyId: ctx.newConfig?.keyId)
            }
            switch followUp {
            case .nothing:
                if let previous = ctx.previous { selectedServer = previous }
                return false

            case .releaseNewKey:
                if let newId = ctx.newConfig?.keyId { release(keyId: newId) }
                // The persisted profile is the OLD one on both events that land
                // here, so the OLD key is what any armed re-dial rides — put the
                // handle back unconditionally (the re-dial may not have reached
                // `.connecting` yet).
                setActiveKeyId(ctx.oldKeyId)
                if let previous = ctx.previous { selectedServer = previous }
                putBackRouteKnowledge(ctx)
                return false

            case .commitNew:
                switch ctx.target {
                case .single(let server):
                    activeMultiHop = nil
                    connectedServerId = server.id
                    // MR-2212: where the probe goes should this peer fall
                    // silent later, as in `commitRedial`.
                    lastDialRelayHost = ctx.newConfig?.serverAddress
                case .multiHop(let entry, let exit):
                    activeMultiHop = MultiHopSession(entry: entry, exit: exit, route: ctx.confirmedRoute ?? "")
                    connectedServerId = entry.id
                    keepHeartbeatRoute()
                }
                // `ctx.newConfig`, not `config` — the rebuild path carries the
                // new tunnel config on its context, and it is optional. A nil
                // here clears the banner, which is correct: no advisory means
                // this build is no longer below the floor.
                applyUpdateAdvisory(ctx.newConfig?.clientUpdate)
                quantumActive = BirdoPQManager.shared.currentMode == .bilateral
                // Real inbound bytes on the new peer: the breaker's streak is
                // spent history (same rule as armKillSwitchAfterHandshake).
                clearCircuitBreaker()
                // MR-2624: and a relay answered, so the next one that stays
                // silent gets its one retry again (as that arm's proof does).
                relayRetryBudget.refill()
                // #696 review F2: the new peer's proof arms the rule of a
                // session whose rule is not armed yet (a fresh dial's, whose
                // arm may have ended at its bound or missed this proof).
                if HandshakeArm.commitArmsRule(ruleArmed: vpnManager.killSwitchState?.redialsOnDrop ?? false,
                                               sessionUp: isConnected,
                                               tearingDownForRedial: isTearingDownForRedial) {
                    let killSwitch = UserDefaults.standard.object(forKey: "kill_switch") as? Bool ?? true
                    vpnManager.applyKillSwitchFlag(killSwitch)
                }
                killSwitchSystem = vpnManager.killSwitchState
                dropSettingsNote()
                error = nil
                // Belt-and-braces: the server retires the old key itself once
                // the new peer handshakes (its supersede sweeper); this only
                // shortens the double-tenancy window. A row it has already
                // retired answers "Connection not found", which is harmless.
                release(keyId: ctx.oldKeyId)
                return false

            case .revertToOld:
                // The ONE revert path — a refused swap and a silent new peer
                // alike. Order is load-bearing: restore FIRST (the snapshot
                // puts the OLD secrets back under the same keychain refs,
                // persists the OLD profile — what the armed on-demand rule
                // re-dials — and reconfigures the running tunnel, whose
                // `reconfigure` restarts the extension heartbeat on the OLD
                // `hb-key-id`); then the host heartbeat target; then the DELETE
                // of the NEW key. A restore that fails is `.revertFailed`,
                // which releases nothing.
                //
                // The extension answers a refused `adapter.update` while the
                // adapter still has `reasserting` raised, so for a few ms the
                // host can see `.reasserting` (`isConnecting`) and the restore
                // would refuse with `noLiveSession` on exactly the path that
                // needs it. Let it settle — bounded to 1 s.
                var settleTicks = 0
                while isConnected, isConnecting, settleTicks < 10 {
                    try? await Task.sleep(for: .milliseconds(100))
                    settleTicks += 1
                }
                // Disconnected or signed out meanwhile: the old secrets are not
                // written again.
                guard !isOver(ctx) else { return await finishRebuild(event, ctx) }
                // #351 — raise the marker BEFORE the restore, never after. The
                // `.reasserting → .connected` the extension's `adapter.update`
                // raises can be delivered while `restoreProfile` is still
                // awaiting, and `handleStatusChange` has to already know that
                // the peer under that `.connected` is one this client PUT BACK,
                // and what the session's rule was — not a
                // fresh dial. Without it the generic arm probed the restored
                // OLD peer for 15 s and, if it had not re-handshaked (old node
                // down, or the server sweeper's retire-old race), called
                // `vpnManager.disconnect()` + `releaseServerSlot()`: on-demand
                // persisted OFF, the tunnel stopped, the OLD key DELETEd. The
                // arm's own `isRebuildingLive` guard does not cover it —
                // there is no suspension point between `restoreProfile`
                // returning and `rebuildLive`'s `defer`, so that `.connected`
                // is handled after the flag is already down.
                //
                // It stays raised through a FAILED restore too: `.revertFailed`
                // → `.stayFailedClosed` keeps the session and the armed rule for
                // the breaker to resolve, and a teardown there is the same
                // fail-open by another route.
                // The marker for this follow-up is raised by the single
                // `HandshakeArm.restoresPeerInPlace` gate above, which runs
                // before this body and therefore before the restore.
                do {
                    try await vpnManager.restoreProfile(ctx.snapshot)
                } catch VPNManagerError.reconfigureRefused {
                    return await finishRebuild(.revertFailed(persistedProfileIsOld: true), ctx)
                } catch {
                    return await finishRebuild(.revertFailed(persistedProfileIsOld: false), ctx)
                }
                // Disconnected or signed out during the restore: nothing is put back.
                guard !isOver(ctx) else { return await finishRebuild(event, ctx) }
                // MR-974: the OLD peer is back under the session and has to
                // answer again before it is "Protected" (same rule as the swap).
                resetHandshakeProof()
                setActiveKeyId(ctx.oldKeyId)
                if let previous = ctx.previous {
                    selectedServer = previous
                    connectedServerId = previous.id
                }
                putBackRouteKnowledge(ctx)
                if let newId = ctx.newConfig?.keyId { release(keyId: newId) }
                // MR-2624 (owner 2026-12-02): a switch the user made whose new
                // server never answered gets ONE retry in that server's country,
                // from the previous peer, which carries the session again. It
                // starts once this rebuild has ended: the flag is down, so the
                // restored peer's own `.connected` arm runs as before, and a
                // newer dial of the user's own can overtake it. Its ending is
                // the retry's.
                if LiveSwitchRetry.applies(after: event, cause: ctx.cause, multiHop: activeMultiHop != nil),
                   case .single(let switchedTo) = ctx.target {
                    let previous = ctx.previous
                    // Review of #689 (F2): the key the revert put back, the
                    // session the retry is planned for.
                    let ridingKey = ctx.oldKeyId
                    let generation = relayRetryGeneration
                    relayRecovery = .tryingAnotherServer
                    Task { [weak self] in
                        await self?.retrySilentSwitch(to: switchedTo, revertingTo: previous, ridingKey: ridingKey, generation: generation)
                    }
                    return false
                }
                // A refused swap already put its own reason on screen (attemptRebuild).
                if event != .swapFailed {
                    error = LiveSwitchRetry.revertedMessage
                }
                return false

            case .handOffToOnDemandRedial:
                // Only an armed rule dials the session back. Without one it has
                // ended: so do the flags, and a drop that gave no reason gets one.
                guard onDemandRule.countsAsArmed else {
                    if error == nil { error = HandshakeArm.connectionEndedNotice }
                    return false
                }
                // The OS is re-dialling the persisted NEW profile under the
                // still-armed rule; `.connected` (or the watchdog) owns the flags.
                Task { [weak self] in await self?.clearRebuildFlagsIfStalled() }
                return true

            case .stayFailedClosed(let persistedProfileIsOld):
                // FAIL CLOSED. Nothing here stops the tunnel or disarms
                // on-demand. The extension's liveness check / heartbeat will
                // cancel the dead peer, the armed rule re-dials the persisted
                // profile, and if that never comes up the breaker trips and
                // `checkCircuitBreaker` performs the user-visible fail-open —
                // the same recovery every dead tunnel already has.
                // MR-974: nothing here is proven any more, and the message says
                // what holds. If a peer under the session does still
                // answer, its next inbound bytes prove it again.
                resetHandshakeProof()
                if persistedProfileIsOld {
                    setActiveKeyId(ctx.oldKeyId)
                    if let previous = ctx.previous {
                        selectedServer = previous
                        connectedServerId = previous.id
                    }
                    putBackRouteKnowledge(ctx)
                } else if let newId = ctx.newConfig?.keyId {
                    setActiveKeyId(newId)
                }
                // Recorded, as the arm's own notice is: the session answering
                // (`noteHandshake`) or ending (`resetSessionState`) clears it.
                let notice = HandshakeArm.revertFailedNotice(rule: onDemandRule, sessionUp: isConnected || isConnecting)
                error = notice
                failClosedNotice = notice
                return false
            }
        }
    }

    /// The VPN of this rebuild is gone, and the user ended it (`RebuildStanding`).
    private func isOver(_ ctx: RebuildContext) -> Bool {
        RebuildStanding.isOver(began: ctx.generation, now: relayRetryGeneration)
    }

    /// MR-2624 (owner 2026-12-02, "Retry once, same country"; Android #675's
    /// `retrySilentSwitch`): a switch the user made whose NEW server never
    /// answered, now swapped back onto the server it left (`.revertToOld`),
    /// gets the ONE retry a connect that never came up gets:
    ///   * from a fresh `/vpn/servers` only (capped, as the fresh-connect
    ///     retry's); no list in time, no retry;
    ///   * the target by `LiveSwitchRetry.plan`, `RelayRetry.next`'s rule for
    ///     a location the user picked: the same city, then the same country
    ///     as the server switched TO, never abroad, never the server the
    ///     session rides again;
    ///   * the one allowance shared with the fresh-connect retry
    ///     (`relayRetryBudget`), taken only once a server is chosen;
    ///   * only on the session the switch left, with nothing else under way
    ///     on it (`TunnelDialGate`);
    ///   * an in-place rebuild like the switch (`rebuildLive`), which never
    ///     retries again (`.switchRetry`) and never stops the tunnel
    ///     (`LiveSwitchRetry.directive`, and no disconnect-first fallback).
    ///     The session never stops, so with the kill switch ON the block
    ///     holds from the no-answer to the next tunnel, and with it OFF
    ///     nothing is forced on;
    ///   * no attestation: iOS dials attest nothing;
    ///   * counts only, and counted only when it ends.
    /// It runs once the switch's own rebuild has ended, so the restored
    /// peer's `.connected` arm runs as it always did. A disconnect, a
    /// sign-out, an account deletion or a newer dial of the user's own (each
    /// moves `relayRetryGeneration`) ends it: it then says nothing, dials
    /// nothing and is not counted. With nothing chosen, the switch ends as it
    /// did before (`endSilentSwitch`).
    private func retrySilentSwitch(to switchedTo: ServerInfo, revertingTo previous: ServerInfo?,
                                   ridingKey: String, generation: Int) async {
        // The list the switch was chosen from, read before the fresh one
        // replaces it: a switched-to server deleted meanwhile keeps its country.
        let cached = servers
        let fresh = await freshServerList(within: Self.retryListCap)
        // A disconnect, a sign-out, an account deletion or a newer dial of the
        // user's own came while the list was out: theirs is the state now.
        guard generation == relayRetryGeneration else { return }
        if let fresh {
            servers = fresh
            serverCacheTimestamp = Date()
        }
        // The restore can leave the session `.reasserting` for a moment
        // (bounded, as the revert's own settle).
        var settleTicks = 0
        while isConnected, isConnecting, settleTicks < 10 {
            try? await Task.sleep(for: .milliseconds(100))
            settleTicks += 1
        }
        guard generation == relayRetryGeneration else { return }
        // Only on the session the switch left, up and with nothing else under
        // way on it (a settings change, the heartbeat's rebuild or move): the
        // same gate every dial reads. Review of #689 (F2): and still THAT
        // session, the previous peer under the key the revert put back,
        // single-hop. A Multi-Hop dial or the heartbeat's move replaces it
        // without moving the generation.
        let sessionFree = isConnected
            && LiveSwitchRetry.ridesPlannedSession(activeKeyId: activeKeyId, ridingKey: ridingKey,
                                                   multiHop: activeMultiHop != nil)
            && TunnelDialGate.mayStartDial(isConnecting: isConnecting,
                                           isRebuildingLive: isRebuildingLive,
                                           isTearingDownForRedial: isTearingDownForRedial)
        let spentBefore = relayRetryBudget.spent
        var planned: RelayRetry.Choice<ServerInfo>?
        if sessionFree {
            planned = LiveSwitchRetry.plan(after: switchedTo.id, leaving: previous?.id ?? connectedServerId, fresh: fresh,
                                           cached: cached, budget: &relayRetryBudget)
        }
        // Counts and reasons only, never which server.
        debugLog(LiveSwitchRetry.logLine(for: planned, alreadySpent: spentBefore,
                                         listed: fresh != nil, sessionUp: sessionFree))
        guard let next = planned else {
            // Nothing the rule allows: the switch ends as it did before. A
            // session that went down meanwhile has had its own say.
            endSilentSwitch(ridingKey: ridingKey)
            return
        }
        // A switch to that server, the user's location as the one it replaces.
        error = nil
        isSwitching = true
        relayRecovery = .tryingAnotherServer
        selectedServer = next.server
        let event = await rebuildLive(.single(next.server), cause: .switchRetry, revertSelectionTo: previous)
        // Counted once the retry has ended, never when the user ended it first.
        guard generation == relayRetryGeneration else { return }
        guard let event else {
            // The rebuild could not start (no handle, no snapshot): nothing
            // was dialled, and the session is the previous one.
            isSwitching = false
            if let previous { selectedServer = previous }
            endSilentSwitch(ridingKey: ridingKey)
            return
        }
        debugLog(liveSwitchRetryCounts.settle(answered: event == .newPeerHandshaked))
        if relayRecovery == .tryingAnotherServer { relayRecovery = nil }
        // Where a user's switch would have gone disconnect-first (the server
        // could not take the rebuild in place), the retry ended on the
        // previous peer with nothing on screen: the switch's own ending.
        if error == nil, isConnected, LiveRebuildPolicy.directive(for: event).stopsTheTunnel {
            error = LiveSwitchRetry.revertedMessage
        }
    }

    /// MR-2624: a live switch whose new server never answered ends without
    /// a retry, as it did before MR-2624: on the previous location, with
    /// `LiveSwitchRetry.revertedMessage`. Review of #689 (F3): said, and the
    /// retry's "Trying another server…" cleared, only while the session is up
    /// and still the one the retry was planned for. A heartbeat move, a
    /// settings change or a Multi-Hop dial that took it over keeps its own
    /// words and its own recovery.
    private func endSilentSwitch(ridingKey: String) {
        guard isConnected,
              LiveSwitchRetry.ridesPlannedSession(activeKeyId: activeKeyId, ridingKey: ridingKey,
                                                  multiHop: activeMultiHop != nil) else { return }
        if relayRecovery == .tryingAnotherServer { relayRecovery = nil }
        error = LiveSwitchRetry.revertedMessage
    }

    /// After `replace_peers` the old peer's counters left with it, so any rx on
    /// the interface came from the NEW peer — the same proof
    /// `armKillSwitchAfterHandshake` uses. `currentStats` reports (0,0) while
    /// the session is `.reasserting`, which simply keeps polling.
    ///
    /// The window is `LiveRebuildProbe` (18 s), NOT the fresh dial's 15 s:
    /// it must not end on a WireGuard REKEY_TIMEOUT boundary, and with the
    /// round trip, the swap and the revert's re-handshake added it must still
    /// end inside the server's 30 s deferral grace, which runs from the
    /// server mint. The reasoning lives beside the constants.
    ///
    /// Bounded by the CLOCK as well as by the pass count. `polls × pollMs` is a
    /// FLOOR on the elapsed time, not the window: each pass also pays a
    /// `sendProviderMessage` round trip, so counting iterations alone lets a
    /// loaded extension carry the probe past 18 s and spend the grace the
    /// revert still needs — on the one case where overrunning it costs the
    /// user the peer they are reverting TO. Both caps live in
    /// `LiveRebuildProbe.shouldProbeAgain`, which is where they are tested;
    /// keeping the pass count is what makes a `Task.sleep` that consumes no
    /// time (a cancelled task) exit instead of spin.
    private func awaitNewPeerHandshake() async -> LiveRebuildEvent {
        // ContinuousClock, not Date: a clock step (NTP, a manual date change)
        // must not shorten or extend the one window the server's grace is
        // being measured against.
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(LiveRebuildProbe.windowMs))
        var passesDone = 0
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard LiveRebuildProbe.shouldProbeAgain(passesDone: passesDone, remaining: remaining) else { break }
            passesDone += 1
            try? await Task.sleep(for: LiveRebuildProbe.nextSleep(remaining: remaining))
            guard isConnected || isConnecting else { return .sessionDroppedWhileProbing }
            let session = handshakeLatch.session
            let rx = await vpnManager.currentStats().rx
            noteHandshake(rx: rx, sampledIn: session)
            if rx > 0 { return .newPeerHandshaked }
        }
        guard isConnected || isConnecting else { return .sessionDroppedWhileProbing }
        return .newPeerSilent
    }

    /// Fire-and-forget `DELETE /vpn/connections/{keyId}` for a key this device
    /// no longer rides. Best effort, like `releaseServerSlot`; never logs the id.
    private func release(keyId: String) {
        Task { [api] in
            do {
                try await api.disconnect(keyId: keyId)
            } catch {
                debugLog("[VpnViewModel] rebuild: key release failed: %@", error.localizedDescription)
            }
        }
    }

    /// A-H15 / MR-2212: the first handshake never completed. Make exactly one
    /// automatic attempt on another relay (`RelayRetry.plan`; `/vpn/connect`
    /// takes `serverNodeId`): the same city first; for a server the client
    /// chose, the best other relay in any country; for a location the user
    /// picked, only another relay in the same country. Online and open to this
    /// plan in every case. Returns false, having changed nothing but the log,
    /// when it does not apply (Multi-Hop, retry already spent, no relay
    /// qualifies), and the caller says what is true instead.
    ///
    /// Same disconnect-first shape as `legacyRebuild` (#351): the teardown is
    /// waited out behind `isTearingDownForRedial` so no second peer is minted
    /// while the first tunnel is still going down. The target is then chosen
    /// again from a FRESH `/vpn/servers` (capped; the cached list when it does
    /// not answer in time), so a relay depooled since the list was cached, a
    /// jurisdiction hold included, is not dialled. The server's connect gate
    /// refuses a node that is not ONLINE either way. A failed relay the fresh
    /// list no longer carries was deleted (owner decision 2026-11-19): a
    /// server the client chose moves to the best relay anywhere, a location
    /// the user picked stays in its country as the list the dial was chosen
    /// from gives it (`RelayRetry.next`, `cached`).
    private func retryOnAnotherRelay() -> Bool {
        // Only from a server the app knows, never from its own pick.
        guard activeMultiHop == nil, runningRoute == .known,
              let failedId = connectedServerId ?? selectedServer?.id else { return false }
        let origin = selectionOrigin
        let spentBefore = relayRetryBudget.spent
        let planned = RelayRetry.plan(after: failedId, in: servers, origin: origin, budget: &relayRetryBudget)
        // Counts only: whether a retry happens and how far it reaches, never
        // which relay (`RelayRetry.logLine`).
        debugLog(RelayRetry.logLine(for: planned, alreadySpent: spentBefore))
        guard planned != nil else { return false }
        // MR-2493 (review of #648, point 4): as the retry took it, naming the
        // relay it left, for an offer should this end without a target.
        let budget = relayRetryBudget
        // Owner decision 2026-11-19, MR-2518: the list this dial was chosen
        // from, read now (a refresh during the wait would replace it). A relay
        // the fresh list no longer carries was deleted: its country is read
        // here, the target is still chosen from the fresh list.
        let cached = servers
        let host = lastDialRelayHost
        let selectedAtFailure = selectedServer?.id
        let generation = relayRetryGeneration
        relayRecovery = .tryingAnotherServer
        isTearingDownForRedial = true
        keepRunningUntilRedialled()
        releaseServerSlot()
        vpnManager.disconnect()
        Task { [weak self] in
            await self?.awaitTeardown()
            guard let self else { return }
            self.isTearingDownForRedial = false
            // The user disconnected, signed out or dialled again while we waited.
            guard generation == self.relayRetryGeneration else { return }
            // Review L1 of #645: the wait gives up after about 5 s. Asked
            // before the reset below forces it false: a tunnel still up then
            // must not carry the probe, should one follow.
            let tunnelStillUp = self.isConnected
            self.resetSessionState()
            let fresh = await self.freshServerList(within: Self.retryListCap)
            guard generation == self.relayRetryGeneration else { return }
            // Anything else that dialled or changed the selection meanwhile
            // owns the state now; this retry stands down. A server the user
            // picked is dialled in its place, also the one that has not
            // answered when it was the app's own choice.
            guard !self.isConnected, !self.isConnecting,
                  self.selectedServer?.id == selectedAtFailure,
                  self.selectionOrigin == origin else {
                self.relayRecovery = nil
                if !self.isConnected, !self.isConnecting, self.selectionOrigin == .user { self.connect() }
                return
            }
            if let fresh {
                self.servers = fresh
                self.serverCacheTimestamp = Date()
            }
            guard let next = RelayRetry.next(after: failedId, in: self.servers, cached: cached, origin: origin) else {
                // Nothing qualifies any more: say what is true instead. MR-2493:
                // a location the user picked may be offered the best other
                // one, chosen from the fresh list only.
                var offer: ServerInfo?
                if let fresh {
                    offer = RelayRetry.offer(after: failedId, in: fresh, cached: cached, origin: origin, budget: budget)
                }
                await self.finishUnansweredRelay(
                    host: RelayProbeVerdict.probeHost(host, tunnelStillUp: tunnelStillUp),
                    offer: offer, generation: generation)
                return
            }
            self.selectedServer = next.server
            // Chosen under the rule of the pick it replaces: a server the
            // client chose stays the client's choice, a location the user
            // picked stays theirs (and never left its country).
            self.selectionOrigin = origin
            self.connect(userInitiated: false)
        }
        return true
    }

    /// MR-2212: how long the retry waits for a fresh `/vpn/servers`.
    private static let retryListCap: Duration = .seconds(5)

    /// MR-2212: `/vpn/servers` as it stands now, or nil when it fails or does
    /// not answer within `cap` (the caller then keeps the cached list).
    private func freshServerList(within cap: Duration) async -> [ServerInfo]? {
        let api = self.api
        return await withTaskGroup(of: [ServerInfo]?.self) { group in
            group.addTask { try? await api.fetchServers() }
            group.addTask {
                try? await Task.sleep(for: cap)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// MR-2212 (design §3.3): a fresh single-hop dial never handshaked and no
    /// retry applies, or the retry did not answer either. Tear it down as
    /// before, then probe the relay over plain TCP and say which of "this
    /// network blocks VPN" and "this server isn't reachable" is true.
    ///
    /// The probe waits for the teardown to land: while the tunnel is up its
    /// routes would carry the probe into the very tunnel that is not answering.
    /// Review L1 of #645: the wait gives up after about 5 s, so a tunnel still
    /// up then gets no probe at all, and the generic message.
    ///
    /// MR-2493: a location the user picked that no retry could serve (no
    /// relay in its city or country) is offered the best other location, one
    /// tap, chosen from a fresh `/vpn/servers` only. So is one whose
    /// same-country retry did not answer either (review of #648, point 4):
    /// then the best relay outside the country, never either relay that failed.
    private func diagnoseUnansweredRelay(host: String) {
        let generation = relayRetryGeneration
        // Read before the reset below clears them.
        let failedId = connectedServerId ?? selectedServer?.id
        let origin = selectionOrigin
        // As the failed dial left it: after a retry that did not answer, it
        // names the pick the retry left, which the offer excludes too.
        let budget = relayRetryBudget
        // MR-2518 (review N1 of #648): the list this dial was chosen from, for
        // a failed relay's country should the fresh list no longer carry it.
        let cached = servers
        relayRecovery = .checkingNetwork
        vpnManager.disconnect()
        releaseServerSlot()
        Task { [weak self] in
            await self?.awaitTeardown()
            // The user disconnected or dialled again while we waited.
            guard let self, generation == self.relayRetryGeneration,
                  !self.isConnecting, self.relayRecovery == .checkingNetwork else { return }
            // Asked before the reset forces `isConnected` false.
            let probeHost = RelayProbeVerdict.probeHost(host, tunnelStillUp: self.isConnected)
            self.resetSessionState()
            var offer: ServerInfo?
            if origin == .user, let failedId {
                let fresh = await self.freshServerList(within: Self.retryListCap)
                guard generation == self.relayRetryGeneration else { return }
                if let fresh {
                    self.servers = fresh
                    self.serverCacheTimestamp = Date()
                    offer = RelayRetry.offer(after: failedId, in: fresh, cached: cached, origin: origin, budget: budget)
                }
            }
            await self.finishUnansweredRelay(host: probeHost, offer: offer, generation: generation)
        }
    }

    /// The probe and its message, with the tunnel already down; no `host`
    /// means no probe and the generic message (review L1 of #645). Nothing is
    /// said when the user acted while the probe was out. MR-2493: `offer`
    /// goes beside the message as one tap, unless the probe found the relay
    /// up (this network blocks the VPN; another location would not help).
    private func finishUnansweredRelay(host: String?, offer: ServerInfo?, generation: Int) async {
        guard let host else {
            guard generation == relayRetryGeneration else { return }
            relayRecovery = nil
            guard !isConnected, !isConnecting else { return }
            error = RelayProbeVerdict.unprobedMessage
            relayOffer = makeRelayOffer(offer, beside: RelayProbeVerdict.unprobedMessage, fits: RelayRetry.offerFits(nil))
            return
        }
        relayRecovery = .checkingNetwork
        let verdict = await RelayProbe.verdict(host: host)
        // Counts only: reachable or not, never the relay's address.
        debugLog(verdict.logLine)
        guard generation == relayRetryGeneration else { return }
        relayRecovery = nil
        guard !isConnected, !isConnecting else { return }
        error = verdict.message
        relayOffer = makeRelayOffer(offer, beside: verdict.message, fits: RelayRetry.offerFits(verdict))
    }

    /// MR-2493: the offer for `server` beside `message`, or nil.
    private func makeRelayOffer(_ server: ServerInfo?, beside message: String, fits: Bool) -> RelayOffer? {
        guard fits, let server else { return nil }
        return RelayOffer(serverId: server.id, name: server.name, city: server.city,
                          country: server.country, message: message)
    }

    /// MR-2493: the offer's one tap, a connect of the user's own. The relay
    /// offered becomes the selection, which reads `.user` (`selectedServer`'s
    /// didSet), so a retry after it never leaves its country; and
    /// `connect(userInitiated: true)` refills the one retry, as any connect
    /// the user asks for does. Looked up again in the list as it stands: a
    /// relay listed offline or out of plan since is not dialled.
    func acceptRelayOffer() {
        guard let offer = relayOffer else { return }
        relayOffer = nil
        guard let server = RelayRetry.offered(offer.serverId, in: servers) else { return }
        selectServer(server)
        connect(userInitiated: true)
    }

    /// The pre-#159 rebuild: disconnect, WAIT for the teardown to land, redial.
    /// It disarms on-demand and leaks the gap — kept ONLY as the fallback for a
    /// server that cannot defer our key, where the old peer is (or may be) gone
    /// and there is nothing left to keep up, and for a pick with no session to
    /// swap under (`ServerPick.stopThenDial`).
    private func legacyRebuild(_ target: RebuildTarget) {
        // #351, and the twin of `connectMultiHop`'s disconnect-first block: the
        // redial below waits for a teardown that CLEARS `isConnecting`, so
        // without a flag that survives those transitions every entry point read
        // "idle" for the whole wait. Guarding one of the two teardown sites and
        // not the other is the #336 shape exactly.
        isTearingDownForRedial = true
        // A dial that is still out ends here, as at a disconnect. Its
        // answer starts no tunnel (`standing(of:)`), and the `isConnecting` it
        // raised does not refuse the redial below.
        relayRetryGeneration &+= 1
        isConnecting = false
        // Nor does the system bring anything back from here on: a further tap is
        // a selection, for the redial to read.
        updateReconnect { $0.stop() }
        let generation = relayRetryGeneration
        keepRunningUntilRedialled()
        vpnManager.disconnect()
        Task { [weak self] in
            await self?.awaitTunnelDown(generation)
            guard let self else { return }
            // Dropped before the redial, because this teardown and that redial
            // are ONE attempt: `connect()` / `connectMultiHop()` read the flag
            // through `TunnelDialGate` and would otherwise refuse the very dial
            // this teardown was performed for. `isRebuildingLive` is already
            // false by now even when `finishRebuild` called us mid-rebuild —
            // nothing suspends between `legacyRebuild` returning and
            // `rebuildLive`'s `defer`, and `awaitTunnelDown` always sleeps.
            self.isTearingDownForRedial = false
            // The user disconnected or signed out while we waited, or a newer
            // rebuild has taken this one's place.
            guard generation == self.relayRetryGeneration else { return }
            switch target {
            case .single(let server):
                // A tap during the wait only selects: the last pick is dialled.
                self.selectedServer = self.selectedServer ?? server
                self.connect()
            case .multiHop(let entry, let exit):
                await self.connectMultiHop(entry: entry, exit: exit)
            }
            await self.clearRebuildFlagsIfStalled()
        }
    }

    /// Clears cross-account cached state on sign-out (Review #490). The shell
    /// wires this to AuthViewModel.onLogout so the next user never inherits the
    /// previous account's plan/servers.
    func resetForLogout() {
        accountGeneration &+= 1
        disconnect()
        // The next account must not inherit a trip recorded against this one.
        clearCircuitBreaker()
        // MR-2524 review F3: nor this session's heartbeat records (the hand-off
        // and the last good beat name its key, which D-13 scrubs too).
        TunnelBreakerStore.shared.clearHeartbeatRecords()
        servers = []
        selectedServer = nil
        serversError = nil
        subscription = nil
        subscriptionError = nil
        subscriptionFetchedAt = nil
        portForwards = []
        portForwardError = nil
    }

    // MARK: - Connection Slot (keyId) Bookkeeping

    private func setActiveKeyId(_ keyId: String?) {
        activeKeyId = keyId
        // MR-2524 review F1: a key set here is one this process dialled (or
        // restored to), so the route in memory is that session's.
        routeKeyId = keyId
        keptRoute = nil
        routeWaitSince = nil
        appDialWaits = false
        let defaults = UserDefaults.standard
        if let keyId {
            defaults.set(keyId, forKey: Self.lastKeyIdDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.lastKeyIdDefaultsKey)
            defaults.removeObject(forKey: Self.lastRouteDefaultsKey)
            // MR-2373 (review of #674, M1): no session handle, so the persisted
            // gate describes no session a relaunch could adopt.
            BirdoShieldGate.SessionGateRecord.clear()
        }
    }

    /// MR-2524 review F1: keep the route of the session this process dialled,
    /// next to `last_key_id`, at each `.connected`, so a host started cold can
    /// carry out a heartbeat rebuild or move on it. Server ids, who picked the
    /// server, and the pair: no secret, no address.
    private func keepHeartbeatRoute() {
        guard let keyId = activeKeyId, routeKeyId == keyId else { return }
        let route = HeartbeatRoute(keyId: keyId,
                                   serverId: activeMultiHop == nil ? (connectedServerId ?? selectedServer?.id) : nil,
                                   automatic: selectionOrigin == .automatic,
                                   entryId: activeMultiHop?.entry.id,
                                   exitId: activeMultiHop?.exit.id,
                                   pairRoute: activeMultiHop?.route)
        store(route)
    }

    private func store(_ route: HeartbeatRoute) {
        guard let data = try? JSONEncoder().encode(route) else { return }
        UserDefaults.standard.set(data, forKey: Self.lastRouteDefaultsKey)
    }

    private func storedRoute(for keyId: String) -> HeartbeatRoute? {
        guard let data = UserDefaults.standard.data(forKey: Self.lastRouteDefaultsKey),
              let route = try? JSONDecoder().decode(HeartbeatRoute.self, from: data),
              route.keyId == keyId else { return nil }
        return route
    }

    // MARK: - The route of a running VPN

    /// Where the running VPN goes, as far as this start of the app knows.
    private var runningRoute: RunningRoute {
        RunningRoute.of(activeKeyId: activeKeyId, routeKeyId: routeKeyId,
                        kept: keptRoute, listLoaded: !servers.isEmpty)
    }

    /// The single server the screens may name. `selectedServer` is the server
    /// of the next connect; the running VPN uses it only when its route is
    /// known and is not a pair (`activeMultiHop` names that one). With another
    /// server selected, the running VPN's is the one of its kept route.
    var shownServer: ServerInfo? {
        let vpnUpOrComing = (isConnected || isConnecting || isReconnecting)
            && !isSwitching && !appDialWaits
        return runningRoute.namesTheSelection(vpnUpOrComing: vpnUpOrComing,
                                              pair: activeMultiHop != nil) ? selectedServer : keptServer
    }

    private var keptServer: ServerInfo? {
        guard keptRoute?.namesItsServer == true else { return nil }
        guard let route = keptRoute, route.keyId == activeKeyId,
              case .single(let server) = route.match(in: servers) else { return nil }
        return server
    }

    /// Another server is selected than the one `activeKeyId` goes to. `route`
    /// waits, as after a start of the app, until that VPN is up or on its way
    /// again (`putRouteBack`).
    private func setRouteAside(_ route: HeartbeatRoute?) {
        routeKeyId = nil
        keptRoute = route
    }

    /// A Multi-Hop pair that an earlier start of the app dialled is up, or being
    /// brought back, and its route is not known: the server list is missing, or
    /// one of its servers is gone.
    var runsKeptPair: Bool {
        keptRoute?.isPair == true && !appDialWaits
            && (isConnected || isConnecting || isReconnecting)
    }

    /// Put the kept route of a running VPN back into memory. The server list
    /// and the first report of iOS about the VPN come in either order, so
    /// both ask here, and so does a changed setting. Nothing is dialled. Not
    /// while a switch is out, or the app has stopped the VPN to dial again:
    /// `selectedServer` is then the one that was tapped.
    private func putRouteBack() {
        guard let keyId = activeKeyId, routeKeyId != keyId, !appDialWaits, !servers.isEmpty,
              !isSwitching, !isRebuildingLive, !isTearingDownForRedial,
              isConnected || isConnecting || isReconnecting else { return }
        let pick = selectionOrigin
        // A kept server that is gone from the list says nothing about who
        // picked the server of the next connect.
        if heartbeatRouteKnowledge(for: keyId) != .known { selectionOrigin = pick }
    }

    /// A new connection carries every setting the server and the tunnel read,
    /// so the note goes. It stays for the one iOS reads only at a tunnel's start.
    private func dropSettingsNote() {
        if !vpnManager.liveProfileNeedsRestart { settingsNote = nil }
    }

    /// The old key carries the VPN again after a rebuild that did not take,
    /// with what was known of its route before and no more: `setActiveKeyId`
    /// takes every key for one the app dialled on the route in memory.
    private func putBackRouteKnowledge(_ ctx: RebuildContext) {
        // Nor is the VPN the pair that was swapped in.
        if let pair = ctx.swappedPair, activeMultiHop == pair {
            activeMultiHop = ctx.oldPair
            connectedServerId = ctx.oldServerId
        }
        guard !ctx.oldRouteKnown else {
            keepHeartbeatRoute()
            return
        }
        routeKeyId = nil
        keptRoute = ctx.oldKeptRoute
        connectedServerId = keptRoute?.nodeId
        if let keptRoute { store(keptRoute) }
    }

    /// MR-2524 review F1: what this process knows of the route of `keyId`'s
    /// session, before a heartbeat rebuild or move is carried out
    /// (`HeartbeatRouting.carry`). A route kept by the process that dialled
    /// the session is matched against the server list once it has loaded and
    /// put back into memory (the server, who picked it, the pair), exactly as
    /// that process held it.
    private func heartbeatRouteKnowledge(for keyId: String) -> HeartbeatRouteKnowledge {
        if routeKeyId == keyId { return .known }
        guard let route = keptRoute, route.keyId == keyId else { return .unknown }
        guard route.namesItsServer == true else { return .unknown }
        guard !servers.isEmpty else {
            // Review D1: ask for the list once, and stop waiting for it when
            // its load fails or it has not come within `listWait`: through a
            // dead tunnel it never comes, and waiting kept the device blocked
            // until the extension's breaker tripped minutes later.
            let now = Date()
            if routeWaitSince == nil {
                routeWaitSince = now
                if !isLoadingServers { loadServers() }
            }
            return HeartbeatRouting.waitingForList(since: routeWaitSince ?? now, now: now,
                                                   loadFailed: serversError != nil && !isLoadingServers)
        }
        let origin: SelectionOrigin = route.automatic ? .automatic : .user
        switch route.match(in: servers) {
        case .single(let server):
            activeMultiHop = nil
            selectedServer = server
            selectionOrigin = origin
            connectedServerId = server.id
        case .pair(let entry, let exit):
            activeMultiHop = MultiHopSession(entry: entry, exit: exit, route: route.pairRoute ?? "")
            connectedServerId = entry.id
        case .unlisted:
            // Gone from the list: a move starts from the kept server and pick
            // (a user pick then stays in its country or stops), a rebuild ends.
            connectedServerId = route.serverId ?? route.entryId
            selectionOrigin = origin
            return .unlisted(pair: route.isPair)
        }
        routeKeyId = keyId
        keptRoute = nil
        debugLog("[VpnViewModel] heartbeat: the session's route is back after a cold start (%@)",
                 route.isPair ? "pair" : "single")
        return .known
    }

    /// MR-2373: the BirdoShield gate of the session `keyId` names, in memory
    /// for VPN Settings and persisted with that key (review of #674, M1), so a
    /// relaunch under the same live tunnel still shows "Applies when you next
    /// connect". `nil` forgets both.
    private func setSessionShieldGate(_ gate: Bool?, keyId: String?) {
        sessionShieldGate = gate
        BirdoShieldGate.SessionGateRecord.save(gate: gate, keyId: keyId)
    }

    /// Fire-and-forget `DELETE /vpn/connections/{keyId}`: ONE request with the
    /// access token on file and never a renewal of the session, as at a
    /// sign-out (`APIClient.releasePeerForSignOut`). The tunnel is taken down
    /// beside it, and a renewal belongs on a path that stays. It holds nobody
    /// up (`SignOutRevocation.releaseBeside`). Best effort: with no usable
    /// access token nothing is sent, and nobody is told when the request fails.
    /// The next connect from this deviceId reclaims the slot server-side, and
    /// the server's stale-connection sweep covers the rest.
    /// NEVER routed through the unauthorized hook — this can legitimately run
    /// mid-logout.
    private func releaseServerSlot() {
        guard let keyId = activeKeyId else { return }
        setActiveKeyId(nil)
        // Read now: a sign-out that follows wipes the keychain.
        let bearer = api.storedAccessToken
        SignOutRevocation.releaseBeside(bearer: bearer, now: Date()) { [api] in
            await api.releasePeerForSignOut(keyId: keyId, bearer: $0)
        }
    }

    // MARK: - Heartbeat (30 s, Android VpnManager.startHeartbeat parity)

    private func startHeartbeat() {
        // Idempotent for the same reason as startStatsTimer().
        stopHeartbeat()
        // MR-2343: the session's reap clock starts with its heartbeat. A
        // repeated `.connected` (a reassert) keeps the one already running.
        // MR-2524 review F2: a host started cold under a live session picks the
        // clock up where the extension left it (its last good beat of this
        // key), so an overnight reap is not read as an ending.
        if lastHeartbeatOkAt == nil {
            lastHeartbeatOkAt = activeKeyId.flatMap { TunnelBreakerStore.shared.heartbeatLastOk(for: $0) } ?? Date()
        }
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: Self.heartbeatInterval,
                                              repeats: true) { [weak self] _ in
            Task { @MainActor in
                // Covers the app-already-in-the-foreground case: the extension
                // holds a dead tunnel at `.connected`, so NO status transition
                // and NO scenePhase change ever fires. Without this tick the
                // user would sit on a "Protected" UI with no network until they
                // backgrounded and reopened the app.
                self?.checkCircuitBreaker()
                await self?.sendHeartbeat()
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    private func sendHeartbeat() async {
        guard hasSession, isConnected, let keyId = activeKeyId else { return }
        let result: HeartbeatResult
        do {
            result = try await api.heartbeat(keyId: keyId)
        } catch {
            // Transient network/API failure — NEVER tear down a live tunnel
            // over a missed heartbeat (Android logs and moves on too).
            debugLog("[VpnViewModel] heartbeat failed: %@", error.localizedDescription)
            return
        }
        // MR-2343: act only on a reply for the session the beat was sent for
        // (Android's WEB-HB rule). A disconnect, a switch or a rebuild that
        // landed while this beat was in flight owns the session now. A reply
        // about the key it replaced ("evicted" for a live rebuild's old key,
        // "revoked" after a DELETE) must not end the new one.
        guard isConnected, activeKeyId == keyId, !isRebuildingLive, !isTearingDownForRedial else { return }
        // MR-2343: the decision is HeartbeatPolicy's (HeartbeatWire.swift),
        // which ConnectContractTests runs over every reply the contract's
        // server writes. This function only carries it out.
        let now = Date()
        let sinceLastOk = lastHeartbeatOkAt.map { now.timeIntervalSince($0) } ?? 0
        // MR-2524 review F1: the session's route first (a host started cold
        // matches the kept one), then a rebuild or a move only on that route:
        // it waits while the route is being matched, and is never dialled on a
        // guessed one. A keep or an ending is unaffected.
        keptRoute?.trust(for: HeartbeatPolicy.outcome(of: result, sinceLastOk: sinceLastOk,
                                                      multiHop: activeMultiHop != nil, now: now))
        let route = heartbeatRouteKnowledge(for: keyId)
        guard let routed = HeartbeatRouting.carry(
            HeartbeatPolicy.outcome(of: result, sinceLastOk: sinceLastOk,
                                    multiHop: activeMultiHop != nil, now: now),
            knowing: route) else { return }
        let outcome = heartbeatRebuildBudget.admit(routed, now: now)
        switch outcome {
        case .keep(let nodeOffline, let grace):
            if result.valid { lastHeartbeatOkAt = now }
            if quotaGrace != grace { quotaGrace = grace }
            if nodeOffline {
                // Android parity: log only. The node may flap during maintenance;
                // the session stays valid and the message repeats if it persists.
                debugLog("[VpnViewModel] heartbeat: current server reports offline")
            }
        case .rebuild:
            // MR-2575: kept, but this branch only fires if this beat ever
            // travels outside the tunnel. It rides the tunnel, and a reap is
            // recorded only after the node has dropped the peer. A reap on a
            // dead tunnel reaches `rebuildAfterReap` through the extension's
            // dead-key probe and the hand-off instead (`actOnTunnelHeartbeat`).
            rebuildAfterReap()
        case .moveServer:
            moveOffDrainedServer()
        case .end(let ending):
            endSessionForServer(ending)
        }
    }

    /// MR-2343: the server ended this session on purpose (revoked, evicted,
    /// the Free allowance, a Multi-Hop node gone, a reap past its budget).
    /// This heartbeat is the only way the client learns of it. The peer is
    /// already gone, so the handle is dropped rather than DELETEd. Then the
    /// tunnel comes down locally, the user reads why (the client's sentence
    /// for the reason, never the reply's), and nothing reconnects on its own.
    private func endSessionForServer(_ ending: HeartbeatEnding) {
        setActiveKeyId(nil)
        disconnect()
        heartbeatEnding = ending
        error = ending.message
    }

    /// MR-2343: server housekeeping released the key (`reaped`) and nobody
    /// ended anything. Rebuild the same route once, quietly: "Reconnecting…"
    /// and no banner (Android REAPED, Desktop MR-2369).
    /// `HeartbeatRebuildBudget` has already admitted it; a second reap inside
    /// its window ends the session instead.
    ///
    /// MR-2525: in place first (`redialInPlace`): the new key is minted over
    /// the session that is still up and swapped onto it, so the kill switch
    /// keeps blocking throughout. Only when that does not end with a proven
    /// new peer does the disconnect-first path run (`rebuildDisconnectFirst`).
    private func rebuildAfterReap() {
        let pair = activeMultiHop
        let server = servers.first { $0.id == connectedServerId } ?? selectedServer
        let target: RebuildTarget
        if let pair {
            target = .multiHop(entry: pair.entry, exit: pair.exit)
        } else if let server {
            target = .single(server)
        } else {
            endSessionForServer(.revoked)
            return
        }
        let origin = selectionOrigin
        let generation = relayRetryGeneration
        relayRecovery = .reconnecting
        // Raised here, in the same main-actor step as the outcome: no beat,
        // dial, switch or settings rebuild starts while the attempt is out.
        isRebuildingLive = true
        Task { [weak self] in
            guard let self else { return }
            let directive = await self.redialInPlace(target, generation: generation)
            guard case .disconnectFirst = directive else { return }
            self.rebuildDisconnectFirst(pair: pair, server: server, origin: origin, generation: generation)
        }
    }

    private var selection: ServerPick.Selection {
        ServerPick.Selection(serverId: selectedServer?.id, origin: selectionOrigin)
    }

    /// The pre-MR-2525 rebuild: disconnect-first, like `retryOnAnotherRelay`.
    /// The key is gone, so the deferred in-place rebuild (#159) would be
    /// refused for it. Like every disconnect-first path, it leaves a gap
    /// unprotected; it runs only after the in-place attempt did not keep a
    /// new peer. The teardown is waited out behind `isTearingDownForRedial`
    /// so that no second peer is minted while the first tunnel goes down.
    private func rebuildDisconnectFirst(pair: MultiHopSession?, server: ServerInfo?,
                                        origin: SelectionOrigin, generation: Int) {
        guard generation == relayRetryGeneration else { return }
        let server = redialPick ?? server
        let origin = redialPick == nil ? origin : .user
        relayRecovery = .reconnecting
        setActiveKeyId(nil)
        let before = selection
        isTearingDownForRedial = true
        keepRunningUntilRedialled()
        vpnManager.disconnect()
        Task { [weak self] in
            await self?.awaitTeardown()
            guard let self else { return }
            self.isTearingDownForRedial = false
            // The user disconnected, signed out or dialled again while we waited.
            guard generation == self.relayRetryGeneration else { return }
            self.resetSessionState()
            guard !self.isConnected, !self.isConnecting else {
                self.relayRecovery = nil
                return
            }
            self.renewal = Renewal(turn: RenewalTurn(generation: generation, dial: self.dialsBegun &+ 1), pair: pair,
                                   server: server, origin: origin, recovery: .reconnecting)
            defer { self.endRenewalNobodyDialled() }
            if let pair {
                // The same pair, never a single-hop downgrade. (connectMultiHop
                // also clears the breaker; the rebuild budget bounds this caller.)
                if !(await self.connectMultiHop(entry: pair.entry, exit: pair.exit)), !self.isRenewing {
                    self.relayRecovery = nil
                }
            } else if let server {
                // As in `retryOnAnotherRelay`: the user's pick goes first.
                if ServerPick.wasMade(since: before, now: self.selection) {
                    self.connect()
                    return
                }
                if self.selectedServer?.id != server.id {
                    self.selectedServer = server
                    self.selectionOrigin = origin
                }
                self.connect(userInitiated: false)
            }
        }
    }

    /// MR-2343: the key went with its drained or deleted server. Connect to
    /// a different one, chosen by `HeartbeatPolicy.moveTarget` (the retry
    /// rule, `RelayRetry.next`, MR-2535): the same city first; then a server
    /// the client chose moves to the best server anywhere, and a location the
    /// user picked stays in its country, read from the cached list when the
    /// server was deleted. When no relay qualifies, the session ends and the
    /// banner says so. Multi-Hop never comes here: HeartbeatPolicy ends a
    /// pair's session, because the pair is the user's to choose.
    ///
    /// MR-2525: the session stays up (and the kill switch blocking) while the
    /// target is chosen from a fresh `/vpn/servers` (capped; else the cached
    /// list) and dialled in place (`redialInPlace`). Only when that does not
    /// end with a proven new peer does the disconnect-first path run
    /// (`moveDisconnectFirst`), to the same target.
    private func moveOffDrainedServer() {
        guard let goneId = connectedServerId ?? selectedServer?.id else {
            endSessionForServer(.serverOffline)
            return
        }
        let origin = selectionOrigin
        let generation = relayRetryGeneration
        relayRecovery = .tryingAnotherServer
        // Raised here, in the same main-actor step as the outcome: no beat,
        // dial, switch or settings rebuild starts while the move is out.
        isRebuildingLive = true
        Task { [weak self] in
            guard let self else { return }
            // The list the session was dialled from, read before the fresh one
            // replaces it: a deleted server's country comes from it.
            let cached = self.servers
            let fresh = await self.freshServerList(within: Self.retryListCap)
            // The user disconnected, signed out or dialled again while we waited.
            guard generation == self.relayRetryGeneration else {
                self.isRebuildingLive = false
                return
            }
            if let fresh {
                self.servers = fresh
                self.serverCacheTimestamp = Date()
            }
            guard let next = HeartbeatPolicy.moveTarget(from: goneId, in: self.servers, cached: cached,
                                                        origin: origin) else {
                self.isRebuildingLive = false
                // Nothing the rule allows: the session ends, as for any stop the
                // server asked for, and the banner says why.
                self.endSessionForServer(.serverOffline)
                // Round 2 (owner rule): a user pick stops with #648's one tap
                // beside the notice (MR-2493). It is chosen from a fresh list
                // only, and never dialled until tapped.
                let offer = fresh.flatMap { HeartbeatPolicy.offer(from: goneId, in: $0, origin: origin) }
                self.relayOffer = self.makeRelayOffer(offer, beside: HeartbeatEnding.serverOffline.message, fits: true)
                return
            }
            // Counts only: how far the move reaches, never which relay.
            debugLog("[VpnViewModel] heartbeat: server went offline, moving (%@)", next.reach.rawValue)
            self.selectedServer = next.server
            // Chosen under the rule of the pick it replaces, as the retry does.
            self.selectionOrigin = origin
            let directive = await self.redialInPlace(.single(next.server), generation: generation)
            guard case .disconnectFirst = directive else { return }
            self.moveDisconnectFirst(to: next.server, origin: origin, generation: generation)
        }
    }

    /// The pre-MR-2525 move: disconnect-first, like `retryOnAnotherRelay`, to
    /// the target the move already chose. It runs only after the in-place
    /// attempt did not keep a new peer.
    private func moveDisconnectFirst(to server: ServerInfo, origin: SelectionOrigin, generation: Int) {
        guard generation == relayRetryGeneration else { return }
        let server = redialPick ?? server
        let origin = redialPick == nil ? origin : .user
        relayRecovery = .tryingAnotherServer
        setActiveKeyId(nil)
        isTearingDownForRedial = true
        keepRunningUntilRedialled()
        vpnManager.disconnect()
        Task { [weak self] in
            await self?.awaitTeardown()
            guard let self else { return }
            self.isTearingDownForRedial = false
            // The user disconnected, signed out or dialled again while we waited.
            guard generation == self.relayRetryGeneration else { return }
            self.resetSessionState()
            guard !self.isConnected, !self.isConnecting else {
                self.relayRecovery = nil
                return
            }
            // As in `retryOnAnotherRelay`: the user's pick goes first. The move
            // had selected `server` itself.
            if ServerPick.wasMade(since: .init(serverId: server.id, origin: origin), now: self.selection) {
                self.connect()
                return
            }
            self.selectedServer = server
            self.selectionOrigin = origin
            self.renewal = Renewal(turn: RenewalTurn(generation: generation, dial: self.dialsBegun &+ 1), pair: nil,
                                   server: server, origin: origin, recovery: .tryingAnotherServer)
            self.connect(userInitiated: false)
            self.endRenewalNobodyDialled()
        }
    }

    /// A connection the app renews by dialling: the server took the key away, no
    /// new one could be had over the running session, and the app has stopped the
    /// tunnel. From there until the new tunnel's first bytes the VPN is off, and
    /// Home says so. A dial that gets no answer, or one that passes, is made again
    /// after a pause (`RedialPause`). It is over when a dial of anybody else
    /// begins, when the user disconnects or signs out, and when the server's
    /// answer stands.
    private struct Renewal {
        var turn: RenewalTurn
        let pair: MultiHopSession?
        var server: ServerInfo?
        var origin: SelectionOrigin
        /// What Home calls it.
        let recovery: RelayRecovery
        var pause = RedialPause()
    }

    private var isRenewing: Bool { renewal?.turn.isOn(in: relayRetryGeneration) == true }

    /// Said as soon as the tunnel is gone, not only when a dial has failed.
    private func sayVPNIsOff() {
        if isRenewing { error = RedialWords.vpnIsOff }
    }

    /// The gate refused the dial a renewal asked for, so no answer will come.
    private func endRenewalNobodyDialled() {
        if let renewal, renewal.turn.dial != dialsBegun { self.renewal = nil }
    }

    /// A dial failed, and the banner says why. If it was a renewal's and another
    /// one may get through, the app makes it, after a pause.
    private func renewAgain(after error: Error, of dial: Dial) {
        guard var next = renewal, next.turn.dial == dial.number, isRenewing else { return }
        let answer = RedialAnswer(dialError: error)
        guard answer.isWorthAnotherDial,
              let seconds = next.pause.begin(after: answer, random: Double.random(in: 0...1)) else {
            renewal = nil
            return
        }
        renewal = next
        relayRecovery = next.recovery
        sayVPNIsOff()
        Task { [weak self] in
            let goesOn = await RedialPause.wait(
                for: seconds,
                look: { [weak self] in self?.lookDuringRenewal(after: dial.number) ?? .over },
                rest: { try? await Task.sleep(for: .milliseconds(RedialPause.lookMs)) })
            guard goesOn else { return }
            await self?.dialForRenewal()
        }
    }

    private func lookDuringRenewal(after dial: Int) -> RedialPause.Look {
        guard !Task.isCancelled else { return .over }
        return renewal?.turn.look(after: dial, generation: relayRetryGeneration, isDown: !isConnected && !isConnecting,
                                  hasPick: pickDuringRenewal != nil) ?? .over
    }

    /// The server the user chose since the renewal's last dial. A pair stays the pair.
    private var pickDuringRenewal: ServerInfo? {
        guard let renewal, renewal.pair == nil, let server = renewal.server,
              ServerPick.wasMade(since: .init(serverId: server.id, origin: renewal.origin), now: selection) else {
            return nil
        }
        return selectedServer
    }

    private func dialForRenewal() async {
        guard isRenewing, var next = renewal else { return }
        if let pick = pickDuringRenewal {
            next.server = pick
            next.origin = .user
            next.pause = RedialPause()
        }
        next.turn.dial = dialsBegun &+ 1
        renewal = next
        if let pair = next.pair {
            if !(await connectMultiHop(entry: pair.entry, exit: pair.exit)), !isRenewing { relayRecovery = nil }
        } else if let server = next.server {
            selectedServer = server
            selectionOrigin = next.origin
            connect(userInitiated: false)
        }
        endRenewalNobodyDialled()
    }

    /// Every path that stops the tunnel in order to dial it again asks here
    /// first, because only this app dials it. iOS lets the app run on until
    /// that is done, should the user leave it meanwhile (`BackgroundTime`). It
    /// covers one dial: a retry on another server asks for its own time, out of
    /// what iOS still has to give.
    private func keepRunningUntilRedialled() {
        let time = BackgroundTime(begin: SystemBackgroundTime.begin, end: SystemBackgroundTime.end)
        Task { [weak self] in
            await time.hold(while: { [weak self] in self?.isRedialling ?? false },
                            pause: { try? await Task.sleep(for: .seconds(1)) })
        }
    }

    /// From the stop to the new tunnel's first bytes, which arm the kill switch
    /// in the same step, or to the dial's failure. `tunnelPhase` says
    /// `.connecting` from the dial to those bytes, on every path;
    /// `relayRecovery` covers the choice of another server before it, and
    /// `isConnecting` a dial that went out before the last tunnel was down.
    private var isRedialling: Bool {
        isTearingDownForRedial || isConnecting || relayRecovery != nil || tunnelPhase == .connecting
    }

    // MARK: - MR-2525: the heartbeat's rebuild and move, in place

    /// One in-place attempt for a heartbeat rebuild or move, carried out by
    /// `HeartbeatRedial.directive`, which this returns. The caller raised
    /// `isRebuildingLive` in the same main-actor step as the outcome; it is
    /// lowered here on every exit.
    ///
    /// 1. `/vpn/connect` (or the Multi-Hop one) over the session that is still
    ///    up, capped at `HeartbeatRedial.mintCap`. No `rebuild` flag: the
    ///    server has already removed the key the session rides.
    /// 2. Multi-Hop: the route the server confirmed must be the one asked for.
    /// 3. `VPNManager.swapConfig`: the new peer on the RUNNING session.
    ///    On-demand and `includeAllNetworks` are not touched.
    /// 4. The new peer's own bytes prove it (`awaitNewPeerHandshake`).
    ///
    /// Not kept, the new key is released and the caller runs its
    /// disconnect-first path. A server that has decided against the request has
    /// given the outcome, as it would to that path's own dial: the session ends
    /// with its words (`stopAfterRefusedRedial`), and nothing is asked again. The
    /// user acting meanwhile wins: the key is released and nothing else changes.
    ///
    /// An answer that passes (a busy server, an error of its own) ends nothing
    /// while the kill switch is in force: the session, the rule and the block
    /// stay, and the request is made again after a pause (`RedialPause`).
    /// `isRebuildingLive` stays up meanwhile, and the user's Disconnect ends it.
    private func redialInPlace(_ first: RebuildTarget, generation: Int) async -> HeartbeatRedialDirective {
        redialPick = nil
        var target = first
        var attempt = await attemptRedialInPlace(target, generation: generation)
        while HeartbeatRedial.directive(after: attempt.step) == .askAgain {
            guard let next = await nextRedialTarget(target, after: attempt.answer, generation: generation) else {
                attempt = RedialAttempt(step: .userActed)
                break
            }
            target = next
            attempt = await attemptRedialInPlace(target, generation: generation)
        }
        redialPause = nil
        dropRedialWords()
        isRebuildingLive = false
        let directive = HeartbeatRedial.directive(after: attempt.step)
        // The step and the directive only: no key ids, no hosts.
        debugLog("[VpnViewModel] heartbeat redial in place: %@ -> %@",
                 String(describing: attempt.step), String(describing: directive))
        switch directive {
        case .commit:
            if let minted = attempt.minted { commitRedial(target, config: minted, route: attempt.route) }
        case .stopAfterRefusal:
            stopAfterRefusedRedial()
        case .askAgain:
            break // Carried out by the loop above.
        case .standDown(let releaseNewKey), .disconnectFirst(let releaseNewKey):
            if releaseNewKey, let newId = attempt.minted?.keyId {
                release(keyId: newId)
                // A user disconnect has already cleared the handle; anything
                // else still names the key just released.
                if activeKeyId == newId { setActiveKeyId(nil) }
            }
        }
        // Review of #634: a settings change kept while the attempt ran.
        applyQueuedReapply()
        return directive
    }

    /// The pause after `answer`, behind the kill switch's block: nothing here
    /// touches the tunnel, the rule or the profile.
    /// - Returns: where the next request goes; nil when nobody waits for it any
    ///   more.
    private func nextRedialTarget(_ target: RebuildTarget, after answer: RedialAnswer,
                                  generation: Int) async -> RebuildTarget? {
        var serverId: String?
        if case .single(let server) = target { serverId = server.id }
        let before = selection
        var pause = redialPause ?? RedialPause(serverId: serverId)
        let seconds = pause.begin(after: answer, random: Double.random(in: 0...1))
        redialPause = pause
        let words = pause.words(forPair: serverId == nil)
        if error != words { error = words }
        // Nothing is under way until the user acts.
        if !pause.asksByItself { relayRecovery = .serverNotAvailable }
        // The wait only: no server, no key.
        debugLog("[VpnViewModel] heartbeat redial in place: put off, next request in %@",
                 seconds.map { String(format: "%.0f s", $0) } ?? "no set time")
        let goesOn = await RedialPause.wait(
            for: seconds,
            look: { lookDuringRedialPause(generation) },
            rest: { try? await Task.sleep(for: .milliseconds(RedialPause.lookMs)) })
        redialPause?.end()
        guard goesOn else { return nil }
        // Chosen when the session was already gone: only selected, and so the next
        // dial's. A pair stays the pair.
        if serverId != nil, ServerPick.wasMade(since: before, now: selection) { redialPick = selectedServer }
        // The next request reads the settings itself, all but the one that only
        // a new tunnel takes.
        if reapplyQueued, !vpnManager.liveProfileNeedsRestart { reapplyQueued = false }
        return redialPick.map { RebuildTarget.single($0) } ?? target
    }

    private func lookDuringRedialPause(_ generation: Int) -> RedialPause.Look {
        redialPause?.look(isWanted: generation == relayRetryGeneration && !Task.isCancelled,
                          isUp: isConnected, isReturning: isConnecting,
                          killSwitchInForce: killSwitchIsInForce) ?? .over
    }

    /// The kill switch as the system holds it, not the toggle.
    private var killSwitchIsInForce: Bool { vpnManager.killSwitchState?.isArmed == true }

    /// A server chosen while a redial waits: the next request asks for that one,
    /// now, on the session that is still up. While a request or a swap is under way
    /// the pick changes nothing.
    /// - Returns: whether the redial has taken it.
    private func retargetRedial(to server: ServerInfo) -> Bool {
        guard redialPause?.retarget(to: server.id) == true else { return false }
        selectedServer = server
        redialPick = server
        relayRecovery = server.id == connectedServerId ? .reconnecting : .tryingAnotherServer
        dropRedialWords()
        return true
    }

    /// Take the redial's own sentence away, never another one.
    private func dropRedialWords() {
        if RedialWords.contains(error) { error = nil }
    }

    /// Where one in-place attempt ended, with what it minted on the way.
    private struct RedialAttempt {
        let step: HeartbeatRedialStep
        var minted: VPNConnectionConfig?
        var route: String?
        /// `.mintPutOff` only: the server's answer.
        var answer = RedialAnswer.noAnswer
    }

    /// Steps 1-4 of `redialInPlace`. The user acting meanwhile (a disconnect
    /// or a sign-out bumps `relayRetryGeneration`) ends it as `.userActed`.
    private func attemptRedialInPlace(_ target: RebuildTarget, generation: Int) async -> RedialAttempt {
        guard isConnected, !isConnecting else { return RedialAttempt(step: .sessionNotUp) }
        // 1. The request runs in a task of its own so the cap can cancel it,
        //    which also ends its PQ pair (`getConnectConfig`'s own defer).
        let api = self.api
        let ids: (first: String, exit: String?)
        switch target {
        case .single(let server): ids = (server.id, nil)
        case .multiHop(let entry, let exit): ids = (entry.id, exit.id)
        }
        let mint = RedialMint()
        let work = Task { @MainActor in
            do {
                if let exitId = ids.exit {
                    mint.config = try await api.getMultiHopConfig(entryId: ids.first, exitId: exitId)
                } else {
                    mint.config = try await api.getConnectConfig(serverId: ids.first)
                }
            } catch {
                mint.error = error
            }
        }
        let cap = Task {
            try? await Task.sleep(for: HeartbeatRedial.mintCap)
            work.cancel()
        }
        await work.value
        cap.cancel()
        guard let config = mint.config else {
            guard generation == relayRetryGeneration else { return RedialAttempt(step: .userActed) }
            // No answer (the old path is gone too, or the cap): the
            // disconnect-first path dials again, outside it.
            guard let error = mint.error, HeartbeatRedial.serverAnswered(error) else {
                return RedialAttempt(step: .mintFailed)
            }
            // Not now, and the kill switch is in force: nothing is over, so
            // nothing is recorded as a failed dial.
            let answer = RedialAnswer(dialError: error)
            if answer.isPutOff(killSwitchInForce: killSwitchIsInForce) {
                return RedialAttempt(step: .mintPutOff, answer: answer)
            }
            // The server answered: recorded as every dial records it (MR-1948,
            // MR-1661, MR-139, MR-2287), and that answer is the outcome.
            holdAutomaticDials(after: error)
            showUpdateRequired(after: error)
            noteRefusal(after: error)
            noteDialFailure(after: error)
            self.error = error.localizedDescription
            reportUnauthorized(error)
            return RedialAttempt(step: .mintRefused)
        }
        // MR-2374: the attempt's PQ pair ends with the attempt (a no-op once
        // the swap has decapsulated it).
        defer { BirdoPQManager.shared.discardHandOff(publicKey: config.pqUploadedKey) }
        func ended(_ step: HeartbeatRedialStep, route: String? = nil) -> RedialAttempt {
            RedialAttempt(step: generation == relayRetryGeneration ? step : .userActed, minted: config, route: route)
        }
        guard generation == relayRetryGeneration else { return ended(.userActed) }
        // 2. Multi-Hop: refuse a route the server did not confirm.
        var route: String?
        if case .multiHop(let entry, let exit) = target {
            do {
                route = try MultiHopRouteCheck.validate(
                    config.multiHop, requestedEntryId: entry.id, requestedExitId: exit.id
                ).route
            } catch {
                return ended(.routeNotConfirmed)
            }
        }
        // 3. The new peer on the RUNNING session, while there still is one
        //    (review of #662, F2: never install a key over a teardown).
        guard isConnected else { return ended(.sessionGoneBeforeSwap, route: route) }
        setActiveKeyId(config.keyId)
        do {
            try await vpnManager.swapConfig(config: config)
        } catch VPNManagerError.noLiveSession {
            return ended(.sessionGoneBeforeSwap, route: route)
        } catch let swapError {
            debugLog("[VpnViewModel] heartbeat redial: in-place swap refused: %@", swapError.localizedDescription)
            noteDialFailure(after: swapError)
            return ended(.swapFailed, route: route)
        }
        // MR-974: the new peer is not "Protected" until IT answers.
        resetHandshakeProof()
        // 4. Only the new peer's bytes prove it.
        let probed = await awaitNewPeerHandshake()
        return ended(probed == .newPeerHandshaked ? .newPeerHandshaked : .newPeerSilent, route: route)
    }

    /// The server answered the in-place request with a refusal or an error,
    /// which the banner already says. The key the session rode is gone, so
    /// the session ends here, as the disconnect-first path would have ended
    /// after its own dial got the same answer; nothing is asked again.
    private func stopAfterRefusedRedial() {
        relayRecovery = nil
        setActiveKeyId(nil)
        vpnManager.disconnect()
        resetSessionState()
    }

    /// The new peer answered: it is the session now, on the route the attempt
    /// was for. The old key needs no release: the server removed it, which is
    /// why the attempt ran.
    private func commitRedial(_ target: RebuildTarget, config: VPNConnectionConfig, route: String?) {
        switch target {
        case .single(let server):
            activeMultiHop = nil
            connectedServerId = server.id
            lastDialRelayHost = config.serverAddress
        case .multiHop(let entry, let exit):
            activeMultiHop = MultiHopSession(entry: entry, exit: exit, route: route ?? "")
            connectedServerId = entry.id
        }
        // MR-2373 (review of #674, N1): the 4th tunnel start. The session is
        // the new key's now, dialled under the gate its own request read, and
        // that gate is persisted with the new key, as at every other start.
        setSessionShieldGate(config.dialedShieldGate, keyId: config.keyId)
        applyUpdateAdvisory(config.clientUpdate)
        deviceNotice = config.deviceNotice?.text == nil ? nil : config.deviceNotice
        quantumActive = BirdoPQManager.shared.currentMode == .bilateral
        // Real inbound bytes on the new peer: the breaker's streak is spent
        // history (same rule as armKillSwitchAfterHandshake).
        clearCircuitBreaker()
        killSwitchSystem = vpnManager.killSwitchState
        // A new key, so a new reap clock; its grace notice is its own.
        lastHeartbeatOkAt = Date()
        quotaGrace = nil
        relayRecovery = nil
        dropSettingsNote()
        error = nil
    }

    // MARK: - Stats Timer

    private func startStatsTimer() {
        // Idempotent: `.connected` can be delivered more than once for a single
        // session (e.g. after a reassert). Overwriting `statsTimer` without
        // invalidating the old one orphaned a repeating Timer on the run loop —
        // it kept firing and kept its closure alive for the process lifetime.
        stopStatsTimer()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let session = self.handshakeLatch.session
                let stats = await self.vpnManager.currentStats()
                self.bytesReceived = stats.rx
                self.bytesSent = stats.tx
                self.noteHandshake(rx: stats.rx, sampledIn: session)
            }
        }
    }

    private func stopStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = nil
    }

    // MARK: - Handshake proof (MR-974)

    /// A new session, or a new peer under the running one: unproven.
    private func resetHandshakeProof() {
        handshakeLatch.reset()
        if handshakeProven { handshakeProven = false }
    }

    /// Fold in a `stats` sample requested while the latch's session was
    /// `session`. Publishes only on the sample that proves the session.
    private func noteHandshake(rx: Int64, sampledIn session: Int) {
        if handshakeLatch.observe(rx: rx, sampledIn: session) {
            handshakeProven = true
            // The kill switch may have been off before this version could ask.
            if UserDefaults.standard.object(forKey: "kill_switch") as? Bool == false { TunnelEndNoticePermission.ask() }
            // MR-2212: a relay answered, so "Trying another server…" is over.
            relayRecovery = nil
            if renewal != nil {
                renewal = nil
                dropRedialWords()
            }
            // MR-2371: the session that was being brought back is up again.
            // The drop's "Tunnel failed: …" is history now, unless something
            // else has been said since. Cleared only once the watch has
            // actually ended the recovery (review of #634): never while
            // "Reconnecting…" still stands.
            let dropped = isReconnecting ? recoveringFromError : nil
            updateReconnect { $0.proven() }
            if !isReconnecting, let dropped, error == dropped { error = nil }
            // Review of #634: the arm's fail-closed "hasn't answered yet" is
            // no longer true either, unless something else has been said since.
            if let notice = failClosedNotice {
                failClosedNotice = nil
                if error == notice { error = nil }
            }
            // Review of #634: a settings change kept while the tunnel was busy.
            // NEVER in this step: the handshake arm calls this and then arms
            // on-demand in the same main-actor step, so a disconnect-first
            // reapply run from here had its teardown's save overtaken by the
            // arm's. Deferred, the arm saves first and the teardown's save
            // (on-demand OFF) is the last word.
            Task { @MainActor [weak self] in self?.applyQueuedReapply() }
        }
    }

    private func reportUnauthorized(_ error: Error) {
        if case APIError.unauthorized = error {
            onUnauthorized?()
        }
    }

    // AUDIT-H: guarantee the repeating Timers are torn down if this ViewModel
    // is deallocated while a connection is still active (e.g. before a
    // disconnect/status-change notification arrives). Without this a Timer
    // retains its closure target via the run loop and leaks. `invalidate()` is
    // safe to call from deinit and removes the timer from the run loop.
    deinit {
        statsTimer?.invalidate()
        heartbeatTimer?.invalidate()
        phonePath.cancel()
    }
}

/// MR-2525: where the in-place request task of `attemptRedialInPlace` leaves
/// its answer (main-actor isolated, so the task and the caller share it).
@MainActor
private final class RedialMint {
    var config: VPNConnectionConfig?
    var error: Error?
}

extension RedialAnswer {
    /// The answer behind the error a connect request failed with. No `default`
    /// for `APIError`: a new case is placed here on purpose.
    init(dialError error: Error) {
        guard HeartbeatRedial.serverAnswered(error) else {
            self = .noAnswer
            return
        }
        switch error {
        case let refusal as RetryableConnectRefusal:
            self = .passes(notBefore: refusal.retryAfter)
        case let refusal as ConnectRefusedError:
            self = .refused(refusal)
        case is DecodingError:
            // An answer nobody can read.
            self = .passes(notBefore: nil)
        case let error as APIError:
            switch error {
            case .httpError(let status):
                self = .http(status, inOwnWords: false)
            case .serverMessage(_, let status), .serverRefusal(_, let status, _, _):
                self = status.map { RedialAnswer.http($0, inOwnWords: true) } ?? .decided
            case .invalidResponse:
                self = .passes(notBefore: nil)
            case .unauthorized, .invalidURL, .quantumKeyUnavailable, .unknownRequestField:
                self = .decided
            }
        default:
            // The app's own failure, not the server's word.
            self = .decided
        }
    }
}
