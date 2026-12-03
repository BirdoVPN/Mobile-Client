import Foundation

/// A-H15 / MR-2212: when the first WireGuard handshake never completes, the
/// client makes ONE automatic attempt on another relay, then tells the user
/// what is true (`RelayProbeVerdict`). The API already supports it:
/// `/vpn/servers` lists every node with country, city, `isOnline` and this
/// plan's `accessible`, and `/vpn/connect` takes an explicit `serverNodeId`
/// (plan access and the ONLINE status are enforced server-side).
///
/// #549 retried only on a relay in the SAME city. The fleet has one relay per
/// city, so that retry never fired. The owner's rule (2026-11-19) widens it:
///   * a server the client chose (`SelectionOrigin.automatic`) may move to the
///     best other relay, in any country;
///   * a location the USER picked never leaves its country: the same city
///     first, then another relay in the same country, else nothing;
///   * only relays the server lists as online and open to this plan (the
///     QuickSelect filter). A node held for a jurisdiction mismatch fails its
///     health check and is depooled, so it is never listed as online;
///   * ONE retry per connect (`RelayRetryBudget`);
///   * the log says a count and a reach class only, never a server's id,
///     name, city, country or address (`logLine`).
///
/// Foundation-only so RelayRetryTests can pin the choice; `VpnViewModel`, its
/// caller, cannot be compiled into the unit-test bundle.
protocol RelayRetryCandidate: QuickSelectCandidate {
    var id: String { get }
    var countryCode: String { get }
    var city: String { get }
}

/// MR-2212: who chose the server the next dial goes to. iOS does not persist
/// the selection, so this lives in memory beside it (`VpnViewModel`).
enum SelectionOrigin: Equatable, Sendable {
    /// The client chose it: the pre-select when the list loads, or the launch
    /// auto-connect. Nobody asked for that location, so a retry may leave it.
    case automatic
    /// The user picked it, or anything other than the client's own pick set
    /// it. The safe default: a retry never takes it out of its country.
    case user
}

/// MR-2212: the one automatic retry per connect. Refilled by a connect the
/// user asked for and by a proven handshake; taken by the retry itself. A
/// retry's own dial refills nothing, so a failed retry can never loop.
struct RelayRetryBudget: Equatable, Sendable {
    private(set) var spent = false
    /// The relay the spent retry moved away from: the pick that did not
    /// answer before the retry's own relay. nil while the retry is unspent.
    /// Memory only, never logged. MR-2493 (review of #648, point 4): an offer
    /// made after the retry did not answer either excludes it too.
    private(set) var retriedFrom: String?

    init() {}

    /// A connect the user asked for, or a handshake proven on the session.
    /// A new attempt starts clean, so the relay the retry left is forgotten.
    mutating func refill() {
        spent = false
        retriedFrom = nil
    }

    /// Take the retry. False, changing nothing, when it is already spent.
    mutating func take() -> Bool {
        guard !spent else { return false }
        spent = true
        return true
    }

    /// Take the retry away from `failedId`, and remember it. False, changing
    /// nothing, when the retry is already spent.
    mutating func take(leaving failedId: String) -> Bool {
        guard take() else { return false }
        retriedFrom = failedId
        return true
    }
}

enum RelayRetry {
    /// How far a retry moves from the relay that did not answer: the only
    /// thing about the target the log may say.
    enum Reach: String, Equatable, Sendable {
        case sameCity = "same-city"
        case sameCountry = "same-country"
        case otherCountry = "other-country"
    }

    struct Choice<S: RelayRetryCandidate> {
        let server: S
        let reach: Reach
    }

    /// The relay to try after `failedId` did not answer, or nil. The first
    /// rule that applies wins:
    ///   1. another relay in the SAME city and country (#549's rule);
    ///   2. `.automatic`: the best of all the other relays, in any country;
    ///   3. `.user`: the best other relay in the SAME country;
    ///   4. nothing; the caller then says what is true instead.
    /// "Best" is QuickSelect's rule: online, accessible to this plan, least
    /// loaded.
    ///
    /// A `failedId` that `list` no longer carries was DELETED. Owner decision
    /// (2026-11-19), for a caller that passes `cached`, the list the failed
    /// dial was chosen from (`afterDeleted`):
    ///   * `.automatic`: the best relay in `list`, in any country, with no
    ///     same-city preference; it needs no location;
    ///   * `.user`: its city and country as `cached` gives them, then rules 1
    ///     and 3; nil when `cached` does not know its country either.
    /// The target always comes from `list`; `cached` only says where the
    /// deleted relay was. Without `cached`, a deleted relay moves nothing:
    /// without its country the user's choice cannot be kept (#645).
    static func next<S: RelayRetryCandidate>(after failedId: String, in list: [S],
                                             cached: [S]? = nil,
                                             origin: SelectionOrigin) -> Choice<S>? {
        guard let failed = list.first(where: { $0.id == failedId }) else {
            guard let cached else { return nil }
            return afterDeleted(failedId, in: list, cached: cached, origin: origin)
        }
        if let sibling = sibling(of: failedId, in: list) {
            return Choice(server: sibling, reach: .sameCity)
        }
        let others = list.filter { $0.id != failedId }
        switch origin {
        case .automatic:
            guard let best = QuickSelect.bestServer(in: others) else { return nil }
            return Choice(server: best, reach: reach(from: failed, to: best))
        case .user:
            let country = normalized(failed.countryCode)
            guard !country.isEmpty else { return nil }
            let sameCountry = others.filter { normalized($0.countryCode) == country }
            guard let best = QuickSelect.bestServer(in: sameCountry) else { return nil }
            return Choice(server: best, reach: .sameCountry)
        }
    }

    /// `next` for a relay `list` no longer carries (deleted), with the list
    /// it was chosen from: the owner's rule, 2026-11-19.
    private static func afterDeleted<S: RelayRetryCandidate>(_ failedId: String, in list: [S], cached: [S],
                                                             origin: SelectionOrigin) -> Choice<S>? {
        let gone = cached.first(where: { $0.id == failedId })
        switch origin {
        case .automatic:
            guard let best = QuickSelect.bestServer(in: list) else { return nil }
            // Not even cached: nothing to measure from, so the widest reach.
            guard let gone else { return Choice(server: best, reach: .otherCountry) }
            return Choice(server: best, reach: reach(from: gone, to: best))
        case .user:
            // The cached listing stands in for the one the relay lost, for its
            // location only: `next` never returns `failedId` itself.
            guard let gone else { return nil }
            return next(after: failedId, in: list + [gone], origin: .user)
        }
    }

    /// `next`, behind the budget: the choice with the retry taken, or nil
    /// with the budget untouched (already spent, or no relay qualifies).
    static func plan<S: RelayRetryCandidate>(after failedId: String, in list: [S],
                                             origin: SelectionOrigin,
                                             budget: inout RelayRetryBudget) -> Choice<S>? {
        guard !budget.spent, let choice = next(after: failedId, in: list, origin: origin) else { return nil }
        _ = budget.take(leaving: failedId)
        return choice
    }

    /// Another node in the SAME location as `failedId` (same country code and
    /// same non-empty city, compared case-insensitively), online and
    /// accessible to this plan, least loaded. nil when there is none.
    static func sibling<S: RelayRetryCandidate>(of failedId: String, in list: [S]) -> S? {
        guard let failed = list.first(where: { $0.id == failedId }) else { return nil }
        let city = normalized(failed.city)
        let country = normalized(failed.countryCode)
        guard !city.isEmpty, !country.isEmpty else { return nil }
        let siblings = list.filter {
            $0.id != failedId
                && normalized($0.city) == city
                && normalized($0.countryCode) == country
        }
        return QuickSelect.bestServer(in: siblings)
    }

    /// The one log line for a retry decision: the count and the reach class.
    /// It takes the whole choice so that no caller needs the server in hand to
    /// write a line; RelayRetryTests feeds it marked servers and checks that
    /// none of their fields comes out.
    /// - Parameter alreadySpent: the budget was spent before this decision
    ///   (the retry's own dial did not answer either).
    static func logLine<S: RelayRetryCandidate>(for choice: Choice<S>?, alreadySpent: Bool) -> String {
        if let choice {
            return "[RelayRetry] no handshake: automatic retry 1 of 1 (\(choice.reach.rawValue))"
        }
        return alreadySpent
            ? "[RelayRetry] no handshake: the automatic retry is spent (1 of 1)"
            : "[RelayRetry] no handshake: no relay qualifies for a retry (0 of 1)"
    }

    private static func reach<S: RelayRetryCandidate>(from failed: S, to target: S) -> Reach {
        let country = normalized(failed.countryCode)
        guard !country.isEmpty, country == normalized(target.countryCode) else { return .otherCountry }
        let city = normalized(failed.city)
        return !city.isEmpty && city == normalized(target.city) ? .sameCity : .sameCountry
    }

    private static func normalized(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// MR-2212: what Home says while the app recovers from a dial whose handshake
/// never came. Cleared by a proven handshake, the probe's verdict, a refused
/// dial, or anything the user does.
enum RelayRecovery: Equatable, Sendable {
    /// The one automatic retry is under way (#549 was silent about it).
    case tryingAnotherServer
    /// The tunnel is down and the TCP probe is out (`RelayProbe`).
    case checkingNetwork
    /// MR-2343: the heartbeat's one quiet rebuild of the same route after a
    /// reap is under way (`HeartbeatOutcome.rebuild`).
    case reconnecting

    var label: String {
        switch self {
        case .tryingAnotherServer: return "Trying another server…"
        case .checkingNetwork: return "Checking the connection…"
        case .reconnecting: return ConnectionPhase.reconnectingLabel
        }
    }
}

/// MR-2212 (design §3.3): after a dial whose handshake never came, and only
/// once the tunnel is down, the app opens a plain TCP connection to the
/// relay's Stealth port (no data, a 3 s cap). The answer picks the message:
///   * it connects: the relay is up and this network drops WireGuard's UDP;
///   * it does not: the relay is not reachable from here.
/// This replaces "Try another location", which is wrong when the network
/// filters the protocol itself (report 05 §3b). The probe tells the relay
/// nothing new: this device has just sent it WireGuard packets.
enum RelayProbeVerdict: Equatable, Sendable {
    case networkBlocksVpn
    case serverUnreachable

    /// The relays' REALITY listener (Xray): a real TCP socket on every node,
    /// and the port the server's own liveness check connects to.
    static let port: UInt16 = 8443
    static let timeout: Duration = .seconds(3)

    init(tcpConnected: Bool) {
        self = tcpConnected ? .networkBlocksVpn : .serverUnreachable
    }

    /// Plain words, no blame (design §3.3).
    var message: String {
        switch self {
        case .networkBlocksVpn:
            return "This network appears to block VPN connections. Try mobile data or another Wi-Fi."
        case .serverUnreachable:
            return "This server isn't reachable right now."
        }
    }

    /// A count only: never the relay's address or anything else that names it.
    var logLine: String {
        switch self {
        case .networkBlocksVpn: return "[RelayProbe] no handshake; relay TCP reachable=1"
        case .serverUnreachable: return "[RelayProbe] no handshake; relay TCP reachable=0"
        }
    }
}

// MARK: - MR-2493: the one-tap offer (design §3.2 step 4)

extension RelayRetry {
    /// The relay a one-tap "Try <location>" names, or nil. Only for a
    /// location the USER picked: a server the client chose moves on its own
    /// (`next`), so it is never offered anything.
    ///
    /// The relays that did not answer are `failedId` and, when the one retry
    /// ran, the pick it left (`budget.retriedFrom`). Neither is ever offered.
    /// A user's retry never leaves the pick's country, so they share it:
    ///   * the retry still to come (`budget` unspent) and an eligible relay
    ///     left in that city or country: no offer, the retry goes there;
    ///   * otherwise the best eligible relay OUTSIDE that country. That
    ///     includes the same-country retry having failed too (review of #648,
    ///     point 4): no retry is left for anything still in the country.
    /// MR-2518 (review N1 of #648): a failed relay the fresh list no longer
    /// carries (deleted) is looked up in `cached`, the list the failed dial
    /// was chosen from, for its country only. When neither list knows a
    /// failed relay's country, nothing is known to be in it: the best of the
    /// rest, as before.
    ///
    /// "Eligible" and "best" are QuickSelect's rule (online, open to this
    /// plan, least loaded), applied to the list given, which the caller
    /// fetches fresh: the server's list is the only authority. Nothing is
    /// dialled until the user taps it.
    static func offer<S: RelayRetryCandidate>(after failedId: String, in list: [S],
                                              cached: [S]? = nil,
                                              origin: SelectionOrigin,
                                              budget: RelayRetryBudget) -> S? {
        guard origin == .user else { return nil }
        var failed: Set<String> = [failedId]
        if let left = budget.retriedFrom { failed.insert(left) }
        let others = list.filter { !failed.contains($0.id) }
        let failedListing = list.first(where: { failed.contains($0.id) })
            ?? cached?.first(where: { failed.contains($0.id) })
        let country = failedListing.map { normalized($0.countryCode) } ?? ""
        guard !country.isEmpty else { return QuickSelect.bestServer(in: others) }
        if !budget.spent,
           QuickSelect.bestServer(in: others.filter { normalized($0.countryCode) == country }) != nil {
            return nil
        }
        return QuickSelect.bestServer(in: others.filter { normalized($0.countryCode) != country })
    }

    /// The offered relay at the tap, from the list as it stands then: nil
    /// when it is no longer listed online and open to this plan.
    static func offered<S: RelayRetryCandidate>(_ id: String, in list: [S]) -> S? {
        list.first { $0.id == id && $0.isOnline && $0.accessible }
    }

    /// Whether the offer stands beside the message: not when the probe found
    /// the relay up. Then this network drops the VPN's traffic, and another
    /// location goes through the same network (design §3.3).
    static func offerFits(_ verdict: RelayProbeVerdict?) -> Bool {
        verdict != .networkBlocksVpn
    }
}

/// MR-2493: the one tap offered beside the message after a location the user
/// picked did not answer and no relay in its city or country could be tried,
/// or the one retry there did not answer either (`RelayRetry.offer`).
/// Never taken on its own: the tap is a connect of the user's own
/// (`VpnViewModel.acceptRelayOffer`).
struct RelayOffer: Equatable, Sendable {
    /// The relay the tap dials, looked up again at the tap (`RelayRetry.offered`).
    let serverId: String
    /// The message it was offered beside. It is shown only while that
    /// message is the one on screen.
    let message: String
    /// The button's words: plain and short.
    let title: String
    /// The whole offer for VoiceOver, one element: the place and its country.
    let accessibilityLabel: String

    init(serverId: String, name: String, city: String, country: String, message: String) {
        self.serverId = serverId
        self.message = message
        let land = country.trimmingCharacters(in: .whitespacesAndNewlines)
        let place = [name, city, country]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        if place.isEmpty {
            title = "Try another location"
            accessibilityLabel = "Try another location"
        } else if land.isEmpty || land.caseInsensitiveCompare(place) == .orderedSame {
            title = "Try \(place)"
            accessibilityLabel = "Try \(place) instead"
        } else {
            title = "Try \(place)"
            accessibilityLabel = "Try \(place), \(land) instead"
        }
    }

    /// Shown only beside the message it was made for.
    func isShown(beside error: String?) -> Bool { error == message }
}

// MARK: - Review L1 of #645: no probe into a tunnel still going down

extension RelayProbeVerdict {
    /// The address to probe once the teardown wait is over, or nil for the
    /// generic message. `awaitTeardown` gives up after about 5 s whether or
    /// not the tunnel went down; a tunnel still up would carry the probe into
    /// the very tunnel that is not answering, and a relay that may be fine
    /// would read "isn't reachable". So no probe then, and no verdict.
    static func probeHost(_ host: String?, tunnelStillUp: Bool) -> String? {
        guard !tunnelStillUp, let host, !host.isEmpty else { return nil }
        return host
    }

    /// The message when no probe ran: it claims no verdict.
    static let unprobedMessage = "Couldn't establish a secure tunnel to this server. Try another location."
}

// MARK: - MR-2624: a live switch's one retry (owner, 2026-12-02)

/// MR-2624: what an in-place live rebuild (`VpnViewModel.rebuildLive`) was
/// started for.
enum LiveRebuildCause: String, Equatable, Sendable, CaseIterable {
    /// A tap on another server while connected (`VpnViewModel.selectServerLive`).
    case serverSwitch
    /// A settings change rebuilt the same route (`VpnViewModel.reapplySettings`).
    case settingsReapply
    /// The one retry of a switch whose new server never answered.
    case switchRetry
}

/// MR-2624 SCAFFOLD (the tests land first): today's behaviour, where a live
/// switch whose new server never answers is swapped back and never retried.
enum LiveSwitchRetry {
    /// The switch's ending today, word for word.
    static let revertedMessage = "Couldn't reach that server. You're still connected to your previous location."

    /// Today: never.
    static func applies(after event: LiveRebuildEvent, cause: LiveRebuildCause, multiHop: Bool) -> Bool {
        false
    }

    /// Today: nothing is chosen.
    static func plan<S: RelayRetryCandidate>(after switchedTo: String, leaving current: String?,
                                             fresh: [S]?, cached: [S]?,
                                             budget: inout RelayRetryBudget) -> RelayRetry.Choice<S>? {
        nil
    }

    /// Today: the switch's table.
    static func directive(for event: LiveRebuildEvent, cause: LiveRebuildCause) -> LiveRebuildDirective {
        LiveRebuildPolicy.directive(for: event)
    }

    /// Today: no line.
    static func logLine<S: RelayRetryCandidate>(for choice: RelayRetry.Choice<S>?, alreadySpent: Bool,
                                                listed: Bool, sessionUp: Bool) -> String {
        ""
    }
}

/// MR-2624 SCAFFOLD: today nothing is counted.
struct LiveSwitchRetryCounts: Equatable, Sendable {
    private(set) var made = 0
    private(set) var answered = 0

    init() {}

    mutating func settle(answered didAnswer: Bool) -> String {
        ""
    }
}
