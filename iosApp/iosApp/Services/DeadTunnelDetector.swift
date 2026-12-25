import Foundation

/// MR-1622 -- fast dead-tunnel detection, and MR-1623 -- the old-key probe.
///
/// Foundation-only by design: this file is compiled into BOTH the PacketTunnel
/// extension (which runs the checks, because it is the only process alive while
/// the host app is suspended) and the BirdoVPNTests bundle (so the thresholds and
/// the verdict table are pinned by tests, not by a device that has to lose its
/// peer on cue). The probe reads the heartbeat's own Foundation-only types
/// (`HeartbeatResult` in HeartbeatWire.swift, `TunnelHeartbeatAction` in
/// TunnelHeartbeatPolicy.swift), which both targets compile too.
///
/// ## MR-1622: what Android does, and what iOS now mirrors
///
/// Android's `TunnelMonitor` samples wg-go every 10 s and declares a tunnel dead
/// by either of two rules:
///
///   * FAST: our sends are going out (tx grows by more than the keepalives we
///     would send on our own) while NOTHING comes back (rx does not advance) for
///     20 s. WireGuard starts a handshake 15 s after an unanswered send and
///     retries every 5 s, so at 20 s one full handshake attempt has failed.
///   * BACKSTOP: the last handshake is older than 180 s (an idle healthy tunnel
///     re-handshakes at 120 s, plus one keepalive, at most 175 s).
///
/// iOS used to run only the backstop, on the 30 s heartbeat tick: 180 to 210 s
/// of a dead "Protected" screen. This is the same two rules on a 10 s tick.
///
/// A deep sleep between two checks makes the next verdict untrustworthy (the
/// handshake is old only because the CPU was off), so a gap longer than
/// `suspendGap` skips the verdict and starts over from the new reading.
enum DeadTunnelDetector {
    /// Seconds between two checks.
    static let checkInterval: TimeInterval = 10
    /// How long sends may go unanswered before the FAST rule fires.
    static let fastDead: TimeInterval = 20
    /// The backstop: the last handshake older than this means the peer is gone.
    static let stallThreshold: TimeInterval = 180
    /// Sleep between two checks longer than this voids the verdict.
    static let suspendGap: TimeInterval = 10
    /// A WireGuard keepalive on the wire: 16-byte header + 16-byte tag.
    static let keepaliveWireBytes: Int64 = 32
    /// `PersistentKeepalive` the host writes into every wg-quick config.
    static let keepaliveSeconds: Int = 25

    struct Sample: Equatable, Sendable {
        var rx: Int64
        var tx: Int64
        /// Age of the newest handshake across peers, nil = never handshook.
        var handshakeAge: TimeInterval?
    }

    /// State carried from one check to the next. A fresh value (`init()`) means
    /// "no previous reading", which is what a new session or a swapped peer gets.
    struct Liveness: Equatable, Sendable {
        var rx: Int64 = -1
        var tx: Int64 = -1
        /// When our sends first went unanswered, nil while the peer answers.
        var unansweredSince: TimeInterval?
        /// Wall-clock and monotonic stamps of the previous check, for `suspended`.
        var lastWall: TimeInterval?
        var lastUptime: TimeInterval?
        /// Checks still to be skipped before a `.stalled` verdict is believed
        /// (set after a deep sleep: the handshake is old because the CPU was off).
        var holdTicks: Int = 0
        /// Whether the last reading saw traffic (rx advanced or tx beyond the
        /// keepalive allowance). The provider checks less often while idle.
        var busy: Bool = false
    }

    /// Ticks a `.stalled` verdict is held after a deep sleep.
    static let suspendHoldTicks = 2
    /// Path must have been satisfied and unchanged this long before the FAST
    /// rule may count: a Wi-Fi/cellular handover or a captive portal makes
    /// wg-go resend handshakes (tx grows) while nothing can come back.
    static let pathStableRequired: TimeInterval = 20

    enum Verdict: Equatable, Sendable {
        case alive
        /// FAST rule: tx grew, rx did not, for `fastDead`.
        case unanswered
        /// BACKSTOP: last handshake older than `stallThreshold`.
        case stalled
        /// wg-go reports no handshake at all. The CALLER decides whether that is
        /// dead yet (it knows how long the tunnel has existed).
        case neverHandshook
        /// A deep sleep voided this reading; the baseline was reset.
        case skippedAfterSuspend

        var isDead: Bool { self == .unanswered || self == .stalled }
    }

    /// The most our own keepalives can add to tx between two checks `elapsed`
    /// seconds apart: one keepalive per `keepaliveSeconds`, plus one for a
    /// window that straddles a send. Anything above it is data or a handshake
    /// initiation, both of which a live peer answers.
    ///
    /// Review HIGH-1: sized from the time that really passed, not the nominal
    /// tick. The provider reads an idle tunnel every third tick (30 s), and a
    /// late wake or the probe's wait stretches a tick too. A 30 s window holds
    /// two unanswered keepalives (64 B) one time in five, so a 32 B allowance
    /// started the FAST clock on a healthy idle tunnel, and the next idle read
    /// judged it dead (about once every 12-13 min).
    static func keepaliveAllowance(over elapsed: TimeInterval) -> Int64 {
        // Bounded so a nonsense interval cannot trap the conversion.
        let seconds = min(max(0, elapsed), 365 * 24 * 60 * 60)
        return keepaliveWireBytes * (1 + Int64(seconds / TimeInterval(keepaliveSeconds)))
    }

    /// The allowance for checks one nominal tick apart.
    static var keepaliveAllowance: Int64 {
        keepaliveAllowance(over: checkInterval)
    }

    /// Time spent asleep between two checks: wall-clock elapsed minus awake
    /// (monotonic) elapsed. Zero when there is no previous check.
    static func suspended(prev: Liveness, wall: TimeInterval, uptime: TimeInterval) -> TimeInterval {
        guard let w = prev.lastWall, let u = prev.lastUptime else { return 0 }
        return max(0, (wall - w) - (uptime - u))
    }

    /// One check, pure: fold `sample` into `prev` and judge it.
    ///
    /// - Parameters:
    ///   - sample: nil when wg-go's runtime config could not be read.
    ///   - now: monotonic seconds (`ProcessInfo.systemUptime`).
    ///   - wall: wall-clock seconds (`Date().timeIntervalSince1970`).
    static func assess(prev: Liveness,
                       sample: Sample?,
                       now: TimeInterval,
                       wall: TimeInterval,
                       pathStableFor: TimeInterval = .infinity) -> (Liveness, Verdict) {
        let gap = suspended(prev: prev, wall: wall, uptime: now)
        var stamped = prev
        stamped.lastWall = wall
        stamped.lastUptime = now
        stamped.holdTicks = max(0, prev.holdTicks - 1)

        if gap > suspendGap {
            var baseline = Liveness()
            if let sample { baseline.rx = sample.rx; baseline.tx = sample.tx }
            baseline.lastWall = wall
            baseline.lastUptime = now
            baseline.holdTicks = suspendHoldTicks
            return (baseline, .skippedAfterSuspend)
        }
        guard let sample, let age = sample.handshakeAge else {
            return (stamped, .neverHandshook)
        }

        let first = prev.rx < 0
        let rxAdvanced = !first && sample.rx > prev.rx
        let txGrowth = first ? 0 : sample.tx - prev.tx
        // Review HIGH-1: our own keepalives over the awake time since the last
        // check, however far apart the two checks were.
        let allowance = keepaliveAllowance(over: prev.lastUptime.map { now - $0 } ?? checkInterval)
        let unansweredSince: TimeInterval?
        if first || rxAdvanced {
            unansweredSince = nil
        } else if txGrowth > allowance {
            unansweredSince = prev.unansweredSince ?? now
        } else {
            unansweredSince = prev.unansweredSince
        }

        // A path that changed (or is down) within the window voids the FAST rule
        // and restarts its clock: the unanswered sends are the handover, not a
        // dead peer.
        let pathStable = pathStableFor >= pathStableRequired
        let unanswered = pathStable ? unansweredSince : nil
        let busy = rxAdvanced || txGrowth > allowance

        var next = stamped
        next.busy = busy
        next.rx = sample.rx
        next.tx = sample.tx
        next.unansweredSince = unanswered

        if let since = unanswered, now - since >= fastDead {
            return (next, .unanswered)
        }
        // After a deep sleep, hold the backstop for a couple of ticks: wg-go
        // re-handshakes on the next packet it sends, which it has not had the
        // chance to do yet.
        if age > stallThreshold && stamped.holdTicks == 0 { return (next, .stalled) }
        return (next, .alive)
    }

    /// Is a tunnel that reports no handshake at all (`.neverHandshook`) dead?
    ///
    /// Only after `stallThreshold` without one, counted from the later of two
    /// moments: the tunnel started, or the network came back. iOS turns
    /// WireGuard off while the device is offline and starts it ANEW afterwards,
    /// so right after the return no handshake exists yet, however long the
    /// tunnel had worked. Counted from the tunnel's start alone, a check in
    /// those seconds ended a good tunnel at once.
    ///
    /// - Parameters:
    ///   - startedFor: seconds since the tunnel came up, or took its present peer.
    ///   - onlineWithoutHandshake: `HandshakeClock`'s count.
    static func neverHandshookIsDead(startedFor: TimeInterval, onlineWithoutHandshake: TimeInterval) -> Bool {
        min(startedFor, onlineWithoutHandshake) > stallThreshold
    }

    /// Parse wg-go's UAPI dump: rx/tx summed over peers, and the age of the
    /// newest handshake (nil when no peer has ever handshaked).
    static func parseSample(uapi: String, nowEpoch: TimeInterval) -> Sample {
        var rx: Int64 = 0
        var tx: Int64 = 0
        var newest: Int64 = 0
        for line in uapi.split(separator: "\n") {
            if line.hasPrefix("rx_bytes=") {
                rx = rx &+ (Int64(line.dropFirst("rx_bytes=".count)) ?? 0)
            } else if line.hasPrefix("tx_bytes=") {
                tx = tx &+ (Int64(line.dropFirst("tx_bytes=".count)) ?? 0)
            } else if line.hasPrefix("last_handshake_time_sec=") {
                newest = max(newest, Int64(line.dropFirst("last_handshake_time_sec=".count)) ?? 0)
            }
        }
        let age: TimeInterval? = newest > 0 ? max(0, nowEpoch - TimeInterval(newest)) : nil
        return Sample(rx: rx, tx: tx, handshakeAge: age)
    }
}

/// How long the device has been online without a handshake on this tunnel.
///
/// Time offline does not count: WireGuard is off then. A handshake sets the
/// count to zero. Short returns without one ADD UP, so a dead tunnel on a
/// network that comes and goes every minute still ends, and a network that only
/// flickers while the user leaves a lift does not use the window up.
///
/// `now` is the uptime (`ProcessInfo.systemUptime`), which stands still while
/// the device sleeps: asleep, WireGuard cannot handshake either.
struct HandshakeClock: Equatable, Sendable {
    /// Since when the present stretch online counts, nil while offline.
    private var countingSince: TimeInterval?
    /// Online seconds without a handshake in the stretches before this one.
    private var carried: TimeInterval = 0
    /// A handshake was seen in the present stretch.
    private var seen = false

    init() {}

    /// Every path update. One that says "up" again changes nothing: WireGuardKit
    /// keeps the running WireGuard through a handover without a gap.
    mutating func network(up: Bool, now: TimeInterval) {
        if up {
            if countingSince == nil { countingSince = now }
        } else if let since = countingSince {
            carried = seen ? 0 : carried + (now - since)
            countingSince = nil
            seen = false
        }
    }

    /// wg-go reports a handshake.
    mutating func handshakeSeen(now: TimeInterval) {
        guard countingSince != nil else { return }
        countingSince = now
        carried = 0
        seen = true
    }

    /// 0 while offline: then there is nothing to judge.
    func onlineWithoutHandshake(now: TimeInterval) -> TimeInterval {
        countingSince.map { carried + (now - $0) } ?? 0
    }

    /// Online, and no handshake seen since the network came back. The extension
    /// then looks every 10 s, also at an idle tunnel: a look every 30 s missed
    /// the good stretches of a network that comes and goes, and their seconds
    /// added up against a good tunnel.
    var awaitsHandshake: Bool { countingSince != nil && !seen }
}

/// MR-1623 -- ask the server about the key, BEFORE re-dialling a dead tunnel.
///
/// A re-dial of a peer the server has already removed can never work and only
/// burns the breaker's budget while the user stares at a dead tunnel. So the
/// moment the detector declares the tunnel dead, the extension makes the 30 s
/// beat's own call (`POST /vpn/heartbeat/{keyId}`) about the key the tunnel
/// rides.
///
/// Review MEDIUM-2: the reply IS the beat's reply. It is decoded as the host's
/// `HeartbeatResult` and acted on by the beat's own path
/// (`PacketTunnelProvider.actOnHeartbeat`: `HeartbeatPolicy` through
/// `TunnelHeartbeatState`, MR-2524). An ENDING (revoked, evicted, the Free
/// allowance, ...) stops the session there, through the breaker's `revoked`
/// budget, and tells the host which ending it was. A reaped key or a drained
/// server is handed to the host to rebuild or move. This type only says what
/// the dead tunnel does next; it never charges `revoked` itself.
///
/// Best-effort and FAIL-OPEN: no usable reply within `timeout` changes nothing
/// (the bounded re-dial runs as before).
///
/// Where the probe goes (review NOTE): OUTSIDE the tunnel. It is sent on the
/// extension's own URLSession, and NetworkExtension routes a packet tunnel
/// provider's own connections outside its tunnel (that is how wg-go's UDP
/// socket, in the same process, reaches the relay at all; #621 F1). So it is
/// answered on a dead tunnel too, which is what lets it find a revoked or
/// reaped key there. And an answer proves the KEY, never the data plane: a
/// live key does not stop a re-dial.
enum DeadTunnelProbe {
    /// The longest the extension waits for the answer before re-dialling anyway.
    static let timeout: TimeInterval = 5

    /// What `PacketTunnelProvider.actOnHeartbeat` did with one reply.
    enum Handling: Equatable, Sendable {
        /// Dropped under the heartbeat lock: the loop was cancelled, or the
        /// tunnel rides another key now (MR-2524 review F5).
        case dropped
        /// An earlier reply already settled the key (handed to the host, or
        /// ended): nothing new to do.
        case settled
        /// The beat's policy decided this, and it was carried out.
        case acted(TunnelHeartbeatAction)
    }

    /// What the probe learned, for the dead tunnel.
    enum Answer: Equatable, Sendable {
        /// No usable reply: a transport failure, the timeout, a non-2xx, a body
        /// that is not a `HeartbeatResult`.
        case noReply
        /// About a key the tunnel no longer rides, or after the loop stopped.
        case stale
        /// The key is live. `nodeOffline`: its node reports it is not ONLINE.
        case keyLive(nodeOffline: Bool)
        /// A rebuild or a move: the host's to carry out (handed over now or
        /// by an earlier reply).
        case leftToHost
        /// The server ended the session, and the beat's path has stopped it.
        case ended
    }

    /// `reply` (nil: none usable) and what the beat's path did with it.
    static func answer(reply: HeartbeatResult?, handling: Handling?) -> Answer {
        guard let reply, let handling else { return .noReply }
        switch handling {
        case .dropped:
            return .stale
        case .settled:
            return .leftToHost
        case .acted(.keep):
            return .keyLive(nodeOffline: reply.serverOnline == false)
        case .acted(.leaveToHost):
            return .leftToHost
        case .acted(.stop):
            return .ended
        }
    }

    /// What the extension does about a dead tunnel.
    enum Decision: Equatable, Sendable {
        /// Re-dial and charge this kind to the breaker (can trip it).
        case charge(TunnelFailureKind)
        /// Re-dial, but never touch the trip budget. A tunnel that stays dead
        /// is still bounded: the fresh session never handshakes, and the
        /// `neverEstablished` window then charges.
        case redialOnly
        /// Leave the tunnel as it is and start the FAST rule's clock again:
        /// the host rebuilds or moves the session in place (MR-2525). The 180 s
        /// backstop still bounds it.
        case keepWatching
        /// Nothing more here: the beat's path has ended the session, or the
        /// reply was about a key the tunnel no longer rides.
        case done
    }

    /// Only evidence that re-dialling cannot help charges the breaker here: a
    /// handshake that went 180 s stale, a tunnel that never handshook. An
    /// ending is charged by the beat's path, never here. The FAST 20 s rule and
    /// a node reported offline are transient shapes (handover, captive portal,
    /// status flap), so they re-dial without spending the budget. A live key
    /// is answered outside the tunnel, so it says nothing about the data plane:
    /// the verdict stands.
    ///
    /// A tunnel that never handshook is no flap, whatever the server says about
    /// its node: that node is down. Left out of the budget too, it was dialled
    /// again without end; with the kill switch on nothing got through, and the
    /// app found no trip that let it free the phone.
    static func decision(verdict: DeadTunnelDetector.Verdict, answer: Answer) -> Decision {
        switch answer {
        case .ended, .stale:
            return .done
        case .leftToHost:
            // Cancelling would re-dial the key the server released, and with
            // the kill switch off it stops the VPN before the host can rebuild
            // or move it. The FAST rule waits for the host; the backstop still
            // charges, as it did before MR-1622.
            return verdict == .unanswered ? .keepWatching : withoutAnswer(verdict)
        case .keyLive(let nodeOffline):
            return nodeOffline && verdict != .neverHandshook ? .redialOnly : withoutAnswer(verdict)
        case .noReply:
            return withoutAnswer(verdict)
        }
    }

    /// The verdict's own outcome, as when no answer came.
    private static func withoutAnswer(_ verdict: DeadTunnelDetector.Verdict) -> Decision {
        switch verdict {
        case .stalled:        return .charge(.diedAfterHandshake)
        case .neverHandshook: return .charge(.neverEstablished)
        default:              return .redialOnly
        }
    }

    /// What the host shows after the drop (`Tunnel failed: <reason>`), or nil to
    /// keep the generic "stopped responding" text. Short labels, not paragraphs.
    /// An ending says its own sentence through the hand-off instead.
    static func reason(for answer: Answer) -> String? {
        if case .keyLive(nodeOffline: true) = answer { return "server offline" }
        return nil
    }
}
