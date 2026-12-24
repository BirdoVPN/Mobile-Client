import Foundation

/// P1-ios-redial-loop-blackhole — the circuit breaker that bounds automatic
/// re-dials of a tunnel that cannot carry traffic.
///
/// ## The loop this exists to break
///
/// `armKillSwitchAfterHandshake()` arms `NEOnDemandRuleConnect` only after real
/// inbound bytes prove a handshake, which correctly stops a *never-established*
/// tunnel from ever arming. But arming is not the only way in. Once a session is
/// legitimately armed, the tunnel can still die later — the server-side peer is
/// revoked/evicted, or the node goes away — and the teardown then comes from the
/// EXTENSION (`checkDataPlaneLiveness()` and the `{valid:false}` heartbeat both
/// call `cancelTunnelWithError`). The extension cannot touch the on-demand rule:
/// `NETunnelProviderManager` preferences are host-app API. So the rule is still
/// armed when the tunnel drops, iOS re-dials the same dead peer immediately, it
/// comes up (WireGuardKit brings the interface up with or without a peer that
/// answers), the liveness check kills it again, forever. With
/// `includeAllNetworks` set, every packet is blackholed throughout — and the
/// host app is suspended, so nothing in-app is counting.
///
/// ## What this type is
///
/// Pure decision logic: given the failure history for a node, how many more
/// automatic re-dials are allowed, and has the budget run out. It imports
/// nothing beyond Foundation so the `BirdoVPNTests` bundle compiles it directly
/// (un-hosted — no app host, no KMP framework, no WireGuardKit), exactly like
/// `MultiHopRoute.swift`. Persistence lives in `TunnelBreakerStore`; the
/// extension- and host-side wiring lives in `PacketTunnelProvider` and
/// `VPNManager`/`VpnViewModel`.
///
/// ## Fail OPEN, never closed
///
/// A tripped breaker is a *bounded, self-clearing, user-overridable* state:
///   * `tripCooldown` (15 min) lapses it on its own, so even an app that is
///     never opened returns to normal behaviour.
///   * `TunnelBreakerStore.clear()` is called on every USER-INITIATED connect,
///     so a manual tap always wins — a bug in here can delay an automatic
///     re-dial, never prevent the user connecting.
///   * A decode failure or a missing record reads as "not tripped".
///   * A tunnel the breaker holds is still watched (`HeldTunnel`): once it has
///     carried traffic again the extension clears the trip itself.
/// Nothing here disables the VPN permanently and nothing here blocks traffic.
/// The trip *action* on the host side is to stop blocking (disarm on-demand and
/// `includeAllNetworks`, then stop the tunnel) — see `VPNManager.failOpenAndStop()`.

// MARK: - Failure classification

/// WHY the tunnel stopped carrying traffic. The three cases need different
/// recoveries, which is why the breaker distinguishes them rather than counting
/// undifferentiated "failures".
enum TunnelFailureKind: String, Codable, Equatable, Sendable {
    /// The tunnel came up and NEVER completed a handshake (wg reports
    /// `last_handshake_time_sec=0` past the liveness grace window).
    ///
    /// Recovery: a re-dial to the same endpoint is nearly worthless — the cause
    /// is a blocked/filtered path, a wrong endpoint or a peer that was never
    /// installed, and none of those change between dials. The user needs a
    /// DIFFERENT server (or a different transport). Small budget.
    case neverEstablished

    /// A handshake DID complete, and later went stale past
    /// `DeadTunnelDetector.stallThreshold`.
    ///
    /// Recovery: a re-dial is genuinely likely to work — this is what a NAT
    /// rebind, a node restart or a roaming path change looks like, and the peer
    /// still exists server-side. Largest budget.
    case diedAfterHandshake

    /// The backend answered the liveness heartbeat with `{valid:false}`: the
    /// peer has been revoked or evicted server-side. Since MR-2524 only a reply
    /// the host's policy reads as an ENDING is charged here; a reaped key or a
    /// drained server is left to the host (`TunnelHeartbeatPolicy`).
    ///
    /// Recovery: a raw re-dial can NEVER work — there is nothing to hand shake
    /// with, and every retry re-dials a peer the server has already deleted.
    /// Only a fresh `/vpn/connect` (which mints a new peer) fixes it, and that
    /// is host-app work. Budget of 1: trip on the first occurrence.
    case revoked
}

// MARK: - Persistent record

/// The breaker's state for ONE node, as persisted in the shared keychain.
///
/// Keyed by node (the endpoint host we dial), so failures against Frankfurt
/// never spend the budget for Amsterdam and switching servers starts clean.
struct TunnelBreakerRecord: Codable, Equatable, Sendable {
    /// Endpoint host of the node these failures belong to (`serverAddress`).
    /// For a Multi-Hop session this is the ENTRY node — the only peer this
    /// device actually handshakes with.
    let nodeId: String
    /// The most recent failure kind. The budget in force is this kind's.
    let kind: TunnelFailureKind
    /// Consecutive failures for `nodeId` inside the rolling `failureWindow`.
    let consecutiveFailures: Int
    /// When this streak started (unix seconds).
    let firstFailureAt: TimeInterval
    /// When the most recent failure landed (unix seconds).
    let lastFailureAt: TimeInterval
    /// When the breaker tripped (unix seconds), or nil while still under
    /// budget. Drives the cooldown.
    let trippedAt: TimeInterval?

    /// EXPLICIT init. The memberwise one is only as visible as the least
    /// visible stored property, and this type crosses two targets — spell it
    /// out rather than depend on synthesis.
    init(
        nodeId: String,
        kind: TunnelFailureKind,
        consecutiveFailures: Int,
        firstFailureAt: TimeInterval,
        lastFailureAt: TimeInterval,
        trippedAt: TimeInterval?
    ) {
        self.nodeId = nodeId
        self.kind = kind
        self.consecutiveFailures = consecutiveFailures
        self.firstFailureAt = firstFailureAt
        self.lastFailureAt = lastFailureAt
        self.trippedAt = trippedAt
    }
}

// MARK: - Decision logic

enum TunnelCircuitBreaker {

    /// Failures older than this do not count toward a streak. A node that dies
    /// once a week must never accumulate its way to a trip: without a window,
    /// `consecutiveFailures` is a lifetime counter and the breaker eventually
    /// trips on a perfectly healthy server.
    static let failureWindow: TimeInterval = 10 * 60

    /// How long a trip holds before it lapses on its own.
    ///
    /// This is the LAST-RESORT reset: it is what guarantees an unattended
    /// device returns to normal behaviour without anyone opening the app, so a
    /// mistake in the trip logic costs a 15-minute delay rather than a VPN that
    /// is off forever. Every other reset (a successful handshake, a manual
    /// connect, a different node, sign-out) fires sooner.
    static let tripCooldown: TimeInterval = 15 * 60

    /// How many automatic re-dials are allowed for a given failure kind before
    /// the breaker trips. See `TunnelFailureKind` for why they differ.
    static func redialBudget(for kind: TunnelFailureKind) -> Int {
        switch kind {
        case .revoked:           return 1
        case .neverEstablished:  return 2
        case .diedAfterHandshake: return 4
        }
    }

    /// Fold one failure into the record, returning the new record to persist.
    ///
    /// Streak rules:
    ///   * a failure for a DIFFERENT node starts a fresh streak at 1 (switching
    ///     servers resets the breaker);
    ///   * a failure more than `failureWindow` after the previous one starts a
    ///     fresh streak at 1;
    ///   * a failure after the record's trip has lapsed (`tripCooldown`) starts
    ///     a fresh streak at 1: the lapsed trip is spent history. Failures can
    ///     keep coming after a trip (a start that times out is not held, and
    ///     on-demand re-dials it, MR-2829), and carrying the old trip forward
    ///     past its cooldown would leave a record that never trips again;
    ///   * otherwise the streak increments and the record adopts the NEW kind,
    ///     so a mixed sequence is judged by the budget of the most recent
    ///     failure. A run that degrades into `.revoked` therefore trips at once
    ///     instead of riding the larger `.diedAfterHandshake` budget.
    ///
    /// `trippedAt` is stamped the moment the streak reaches the budget and is
    /// then carried forward unchanged, so the cooldown measures from the FIRST
    /// trip rather than sliding forward on every later failure.
    static func recordFailure(
        _ kind: TunnelFailureKind,
        nodeId: String,
        now: Date,
        into previous: TunnelBreakerRecord?
    ) -> TunnelBreakerRecord {
        let nowSeconds = now.timeIntervalSince1970
        let continues: Bool = {
            guard let previous else { return false }
            guard previous.nodeId == nodeId else { return false }
            if let trippedAt = previous.trippedAt, nowSeconds - trippedAt >= tripCooldown { return false }
            return nowSeconds - previous.lastFailureAt <= failureWindow
        }()

        let streak = continues ? (previous!.consecutiveFailures + 1) : 1
        let firstAt = continues ? previous!.firstFailureAt : nowSeconds
        let carriedTrip = continues ? previous!.trippedAt : nil
        let trippedAt: TimeInterval? = carriedTrip
            ?? (streak >= redialBudget(for: kind) ? nowSeconds : nil)

        return TunnelBreakerRecord(
            nodeId: nodeId,
            kind: kind,
            consecutiveFailures: streak,
            firstFailureAt: firstAt,
            lastFailureAt: nowSeconds,
            trippedAt: trippedAt
        )
    }

    /// Is the breaker currently holding?
    ///
    /// FAIL OPEN: `nil` (no record, or a record that failed to decode) is NOT
    /// tripped, and a trip older than `tripCooldown` is NOT tripped. Both
    /// answers are "carry on as normal", which is the only safe default for a
    /// component whose job is to stop something.
    static func isTripped(_ record: TunnelBreakerRecord?, now: Date) -> Bool {
        guard let record, let trippedAt = record.trippedAt else { return false }
        return now.timeIntervalSince1970 - trippedAt < tripCooldown
    }

    /// Automatic re-dials still allowed before the breaker trips. Never
    /// negative. Purely informational for logging — `isTripped` is the gate.
    static func remainingRedials(_ record: TunnelBreakerRecord?, now: Date) -> Int {
        guard let record else { return redialBudget(for: .diedAfterHandshake) }
        if isTripped(record, now: now) { return 0 }
        // A lapsed trip means the streak is spent history; the next failure
        // starts fresh, so report the full budget for that kind.
        if record.trippedAt != nil { return redialBudget(for: record.kind) }
        return max(0, redialBudget(for: record.kind) - record.consecutiveFailures)
    }

    /// User-visible explanation for a tripped breaker.
    ///
    /// Deliberately says what STOPPED and what is no longer happening ("traffic
    /// is no longer being blocked"), because the symptom the user just lived
    /// through was a dead network under a "Protected" UI. Ends with the action
    /// that actually helps for that failure kind.
    static func userMessage(for record: TunnelBreakerRecord) -> String {
        let attempts = record.consecutiveFailures
        let plural = attempts == 1 ? "attempt" : "attempts"
        switch record.kind {
        case .revoked:
            return "Birdo stopped reconnecting: the server ended this connection "
                + "(it may have been revoked, or claimed by another device). "
                + "Traffic is no longer being blocked. Tap Connect to start a new session."
        case .neverEstablished:
            return "Birdo stopped reconnecting after \(attempts) \(plural): the tunnel "
                + "came up but never reached this server, so no traffic could pass. "
                + "Traffic is no longer being blocked. Try a different location, or a "
                + "different network."
        case .diedAfterHandshake:
            // Neutral (MR-2829): a start the system never applied the settings
            // for is charged as this kind too, and that is not the server's fault.
            return "Birdo stopped reconnecting after \(attempts) \(plural): the connection "
                + "kept dropping or could not be set up. Traffic is no longer being blocked. "
                + "Tap Connect to retry, or pick another location."
        }
    }

    /// MR-2829 review: whether a session that has PROVEN A HANDSHAKE on its own
    /// runtime spends the stored record's trip. The caller has seen the
    /// handshake; this decides what it means for the record.
    ///
    /// A start that trips the breaker is not held (there is no tunnel), so
    /// on-demand keeps re-dialling, and a later re-dial can come up and work.
    /// The host fails open on ANY record that carries a trip, current or lapsed
    /// (`VpnViewModel.checkCircuitBreaker`), whatever the session is doing: it
    /// would stop that working tunnel and turn the kill switch off the next time
    /// the app runs. A handshake on a session that started after the record's
    /// last failure proves the node works now, so the trip is spent and the
    /// record is cleared, as the host's own reset on inbound bytes clears it.
    /// The host asks first now (`TunnelQuestion`), but a trip that is spent
    /// must not stay either: the next failure would find it still tripped.
    ///
    /// Not spent:
    ///   * a streak still under budget: a tunnel that handshakes and then dies
    ///     must keep counting toward its budget while the app is suspended;
    ///   * a record whose last failure is this session's own (at or after its
    ///     start): that is this session's verdict, not an earlier one.
    static func handshakeSpendsTrip(_ record: TunnelBreakerRecord?, sessionStartedAt: Date) -> Bool {
        guard let record, record.trippedAt != nil else { return false }
        return record.lastFailureAt < sessionStartedAt.timeIntervalSince1970
    }
}

// MARK: - One charge per dead tunnel

/// MR-2342 (MR-953 F4): one dead tunnel is charged to the breaker ONCE.
///
/// The extension has more than one detector feeding `handleDataPlaneFailure`:
/// the liveness check (handshake age; Mobile #605 adds a stalled tunnel), the
/// heartbeat's ending, and a resume after a network change that ran out of
/// retries (`handleResumeExhausted`). The first charge of a session decides:
/// the tunnel is cancelled, or, with on-demand armed and the breaker tripped,
/// held with its heartbeat stopped. A later charge in the same session is the
/// same dead tunnel reported again (a held tunnel whose resume then fails, say)
/// and would spend a re-dial that never happened, tripping the breaker early.
/// A start whose network settings the system never applied claims it too
/// (MR-2829, `TunnelStartCharge`).
///
/// `claim()` is the one test-and-set; `reset()` opens a new session (the start
/// and a reconfigure to a new peer) or ends the hold of a tunnel that carries
/// traffic again (`HeldTunnel`). Locked, because the detectors run on
/// different queues. Foundation-only, compiled into the extension and the unit
/// tests with the rest of this file (TunnelChargeLatchTests).
final class TunnelChargeLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var charged = false

    /// True for the first charge of the session, false for every later one.
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !charged else { return false }
        charged = true
        return true
    }

    /// A new session, or a held one that is back: its first failure is charged
    /// again.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        charged = false
    }
}

// MARK: - A tunnel the breaker holds

/// A tunnel the breaker holds is still a running WireGuard: its keepalive goes
/// on and starts a new handshake as soon as the server can be reached. This
/// decides, one look every `DeadTunnelDetector.checkInterval`, whether the
/// tunnel has come back.
///
/// A handshake alone is not enough. It opens a trial: a check-in goes out at
/// once, so a session the server has ended is known first, and the trip stays
/// recorded until the tunnel has received data in `goodLooks` looks without
/// falling silent in between. Data is more than handshakes and keepalives can
/// bring (`mostWithoutData`). An answered check-in proves nothing here: it
/// goes out beside the tunnel. Only then does the
/// extension clear the trip and give the session its one charge back
/// (`TunnelChargeLatch`). A trial that falls silent is a held tunnel again, on
/// the same trip: nothing was charged, nothing was dialled, and the app still
/// finds the trip. So a network that comes and goes costs nothing.
///
/// The handshake is compared with the one WireGuard reported when the tunnel
/// was judged dead, as WireGuard wrote it, and never with a clock: the phone's
/// time can jump.
///
/// Foundation-only, run by HeldTunnelTests; `PacketTunnelProvider` feeds it.
struct HeldTunnel: Equatable, Sendable {
    /// Looks that must find data received.
    static let goodLooks = 3
    /// Looks in a row that a trial survives in which something was sent and
    /// nothing at all came back. A tunnel nobody uses sends its keepalive and
    /// no more: that is no silence, and it stays on trial until it is used.
    static let quietLooks = 2
    /// The most that arrives between two looks without any data: three
    /// handshakes the tunnel started (92 bytes each, one every 5 s), one the
    /// server started (148) and a keepalive (32), rounded up.
    static let mostWithoutData: Int64 = 512
    /// The check-in's cadence in looks: 30 s, as while the tunnel is not held.
    static let looksPerCheckIn = 3

    /// What the extension does after one look.
    enum Step: Equatable, Sendable {
        case wait
        /// Send a check-in now.
        case checkIn
        /// The tunnel carries traffic: the trip is over.
        case recovered
        /// Nothing more to look for: only the app can go on.
        case over
    }

    /// WireGuard's last handshake when the tunnel fell silent (`handshake(in:)`).
    private var known: String?
    private var isWatched: Bool
    private var isOnTrial = false
    private var received: Int64 = 0
    private var sent: Int64 = 0
    private var looks = 0
    private var good = 0
    private var quiet = 0

    /// - Parameters:
    ///   - handshake: the last one WireGuard reported before the trip.
    ///   - isWatched: false for a session the server ended, or one that has
    ///     nothing to check in with. Such a tunnel never counts as back.
    init(handshake: String?, isWatched: Bool) {
        known = handshake
        self.isWatched = isWatched
    }

    /// One look.
    ///
    /// - Parameters:
    ///   - uapi: WireGuard's own report, nil while it is off (no network).
    ///   - keyIsSettled: the server has ended this key, or left it to the app
    ///     (`TunnelHeartbeatState.settled`). What it said is carried out as it
    ///     always is, and the tunnel is not taken back.
    mutating func look(_ uapi: String?, keyIsSettled: Bool) -> Step {
        if keyIsSettled { isWatched = false }
        guard isWatched else { return .over }
        guard let uapi else {
            isOnTrial = false
            return .wait
        }
        let now = Self.handshake(in: uapi)
        let total = DeadTunnelDetector.parseSample(uapi: uapi, nowEpoch: 0)
        guard isOnTrial else {
            guard Self.isNew(now, after: known) else { return .wait }
            isOnTrial = true
            received = total.rx
            sent = total.tx
            looks = 0
            good = 0
            quiet = 0
            return .checkIn
        }
        looks += 1
        if total.rx - received > Self.mostWithoutData { good += 1 }
        if total.rx > received {
            quiet = 0
        } else if total.tx - sent > DeadTunnelDetector.keepaliveAllowance {
            quiet += 1
        }
        received = total.rx
        sent = total.tx
        if quiet > Self.quietLooks {
            isOnTrial = false
            known = now
            return .wait
        }
        if good >= Self.goodLooks { return .recovered }
        return looks % Self.looksPerCheckIn == 0 ? .checkIn : .wait
    }

    /// For the app's question (`TunnelQuestion`): is the tunnel on trial, or
    /// has a handshake come since the last look?
    func answers(_ uapi: String?) -> Bool {
        guard isWatched, let uapi else { return false }
        return isOnTrial || Self.isNew(Self.handshake(in: uapi), after: known)
    }

    /// WireGuard's last handshake as it reports it, nil while there is none.
    static func handshake(in uapi: String) -> String? {
        let lines = uapi.split(separator: "\n").filter { $0.hasPrefix("last_handshake_time_") }
        guard lines.contains(where: { !$0.hasSuffix("=0") }) else { return nil }
        return lines.joined(separator: " ")
    }

    private static func isNew(_ handshake: String?, after known: String?) -> Bool {
        handshake != nil && handshake != known
    }
}

/// What the app asks the extension before it stops a running tunnel because of
/// a trip: does the tunnel answer? One plain message, like "stats".
enum TunnelQuestion {
    static let message = "answers"
    /// The longest the app waits. The extension answers at once, except while
    /// WireGuard resumes after a network change: that is two waits of 5 s.
    static let timeout: TimeInterval = 12

    static func reply(_ answers: Bool) -> Data {
        Data((answers ? #"{"answers":true}"# : #"{"answers":false}"#).utf8)
    }

    /// No reply, or one that cannot be read, is a no: an extension that cannot
    /// answer the app is not carrying its traffic.
    static func isYes(_ reply: Data?) -> Bool {
        guard let reply, let json = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return false }
        return json["answers"] as? Bool ?? false
    }

    /// Whether the app asks before it acts on `record`: only about a trip,
    /// only while a tunnel runs, and once per pass.
    ///
    /// - Parameters:
    ///   - tunnelIsUp: nil while the app does not know yet.
    ///   - silent: the trip the extension has just said no about.
    ///   - actedOn: the trip the app has already stopped the tunnel for.
    static func isDue(_ record: TunnelBreakerRecord, tunnelIsUp: Bool?,
                      silent: TunnelBreakerRecord?, actedOn: TunnelBreakerRecord?) -> Bool {
        record.trippedAt != nil && tunnelIsUp == true && silent != record && actedOn != record
    }
}

// MARK: - A start the system never applied (MR-2829)

/// MR-2829: a START whose network settings the system never applied is a dead
/// tunnel, charged to the breaker as one.
///
/// Local WireGuardKit patch 5 fails such a start after two unanswered
/// `setTunnelNetworkSettings` requests of 5 s each
/// (`.setNetworkSettings(TunnelSettingsApplyTimedOut)`). Nothing charged it,
/// so with on-demand armed iOS re-dialled it at its own cadence, one attempt
/// per 10 s or more, for as long as the system did not answer, and the breaker
/// that bounds every other dead tunnel never tripped.
///
/// It is charged as `.diedAfterHandshake`, the kind the provider gives a
/// resume that cannot apply the settings (`handleResumeExhausted`): the same
/// failure, the system's rather than the node's, which a later fresh start can
/// genuinely fix, so it gets the largest budget. `.neverEstablished` is for a
/// node the tunnel cannot reach, and its message sends the user to another
/// location. One kind also keeps a resume that ran out and the on-demand
/// starts that follow it on one streak and one budget.
///
/// A start has no tunnel to hold, so a start that trips the breaker ends with
/// `TunnelError.circuitBreakerTripped` whether or not on-demand is armed.
/// Completing the start without its settings instead would report the tunnel
/// up without its routes, which is what patch 5 exists to prevent. Nothing
/// gates a start on the trip either: failing a start at once would only make
/// iOS re-dial faster. So while the app stays suspended on-demand keeps
/// re-dialling, each attempt still waiting out the settings (10 s); each one is
/// charged, and once the trip lapses (`tripCooldown`) the next failure starts a
/// fresh streak that trips again. What stops the re-dials is the host's
/// fail-open (`VpnViewModel.checkCircuitBreaker()`), which disarms on-demand
/// the next time the app runs. If a re-dial comes up and proves a handshake
/// first, the trip is spent and cleared (`handshakeSpendsTrip`), so the host
/// leaves that working tunnel alone. Other start failures (the system's
/// refusal, an endpoint that does not resolve) are not charged.
enum TunnelStartCharge {
    /// The kind a start that timed out applying its settings is charged as.
    static let settingsTimedOut: TunnelFailureKind = .diedAfterHandshake
}
