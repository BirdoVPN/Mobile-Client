import Foundation

// MR-2524 review F1. A host started COLD (iOS ended the app while the tunnel
// ran) restores only `last_key_id`; the session's route (the server, who
// picked it, the Multi-Hop pair) lived in memory. Once the server list
// loaded, a heartbeat rebuild or move then dialled QuickSelect's best server
// as an automatic pick: a USER pick could move abroad and a pair could become
// a single hop, against the owner's rules. The extension's hand-off made that
// the common case. So the route a session was dialled on is kept next to
// `last_key_id`, a cold host matches it against the server list before it
// carries out a rebuild or a move, and without it nothing is dialled at all.
//
// Foundation-only, compiled into the app and BirdoVPNTests (project.yml);
// VpnViewModel keeps and restores it, HeartbeatRouteTests runs it.

/// The route a session was dialled on, as `VpnViewModel` holds it at
/// `.connected`. Server ids and the route label only: no secret, no address.
struct HeartbeatRoute: Codable, Equatable, Sendable {
    /// The session the route belongs to: only used for that `activeKeyId`.
    let keyId: String
    /// Single hop: the server dialled. nil for a Multi-Hop pair.
    let serverId: String?
    /// The client chose that server (MR-2212's `.automatic`); false is a user pick.
    let automatic: Bool
    /// The screens may name that server. Versions before 1.4.43 wrote no such
    /// mark: a server that was only tapped, while the app was connecting or iOS
    /// brought the VPN back, could be kept as the VPN's. Their route is for a
    /// rebuild or a move, and names nothing.
    var namesItsServer: Bool? = true
    /// Multi-Hop: the confirmed pair and its route label. nil for a single hop.
    let entryId: String?
    let exitId: String?
    let pairRoute: String?

    var isPair: Bool { entryId != nil && exitId != nil }

    /// The route found in a server list.
    enum Match<S> {
        case single(S)
        case pair(entry: S, exit: S)
        /// The server, or a node of the pair, is no longer listed.
        case unlisted
    }

    func match<S: RelayRetryCandidate>(in list: [S]) -> Match<S> {
        if let entryId, let exitId {
            guard let entry = list.first(where: { $0.id == entryId }),
                  let exit = list.first(where: { $0.id == exitId }) else { return .unlisted }
            return .pair(entry: entry, exit: exit)
        }
        guard let serverId, let server = list.first(where: { $0.id == serverId }) else { return .unlisted }
        return .single(server)
    }
}

/// What the host knows of the route of the session a rebuild or a move is for.
enum HeartbeatRouteKnowledge: Equatable, Sendable {
    /// In memory: this process dialled the session, or its kept route matched.
    case known
    /// A route is kept, but the server list to match it against is not loaded.
    case pending
    /// The kept route's server (or a node of its pair) is no longer listed.
    case unlisted(pair: Bool)
    /// Nothing kept and not dialled here (a session an older build dialled).
    case unknown
    /// Review D1: a route is kept, but the server list to match it against
    /// cannot be had: its load failed, or it has not come within
    /// `HeartbeatRouting.listWait`. On main that is the usual cold hand-off:
    /// the list rides a tunnel whose node has already dropped the peer, so
    /// waiting on it only kept the device blocked until the extension's
    /// breaker tripped, 3.5-7 min later.
    case unavailable
}

extension HeartbeatEnding {
    /// Review D1: a rebuild or a move the host could not carry out because the
    /// session's route could not be matched (the server list would not load
    /// through the dead tunnel). The extension's own sentence for a tunnel
    /// that stopped carrying traffic, not a new one.
    static let connectionLost = HeartbeatEnding(message: "The VPN connection stopped responding.", offersPlans: false)
}

enum HeartbeatRouting {
    /// How long a kept route waits for the server list before the session is
    /// ended instead (review D1): a cold launch loads the list within seconds
    /// through a working tunnel; through a dead one it never comes.
    static let listWait: TimeInterval = 25

    /// What a host that keeps a route but has no server list knows: still
    /// `pending`, or `unavailable` once the list failed to load or has taken
    /// `listWait` since the host first waited for it.
    static func waitingForList(since: Date, now: Date, loadFailed: Bool) -> HeartbeatRouteKnowledge {
        if loadFailed || now.timeIntervalSince(since) >= listWait { return .unavailable }
        return .pending
    }

    /// `outcome` as the host can carry it out on the route it knows; nil means
    /// wait (the next beat, or the next pass over a hand-off, asks again).
    /// Only a rebuild or a move needs the route; a keep or an ending never
    /// waits. The host never dials a guessed route:
    ///
    /// | route | rebuild | move |
    /// |---|---|---|
    /// | known | rebuild | move (owner rule for the pick) |
    /// | pending | wait | wait |
    /// | unlisted, single hop | end: this server went offline | move, from the kept server and pick |
    /// | unlisted, pair | end: a Multi-Hop server went offline | the same |
    /// | unknown | end: revoked | end: this server went offline |
    /// | unavailable (no list, D1) | end: the VPN connection stopped responding | the same |
    static func carry(_ outcome: HeartbeatOutcome, knowing route: HeartbeatRouteKnowledge) -> HeartbeatOutcome? {
        switch outcome {
        case .keep, .end:
            return outcome
        case .rebuild, .moveServer:
            break
        }
        switch route {
        case .known:
            return outcome
        case .pending:
            return nil
        case .unlisted(let pair):
            if pair { return .end(.multiHopRouteOffline) }
            return outcome == .rebuild ? .end(.serverOffline) : .moveServer
        case .unknown:
            return outcome == .rebuild ? .end(.revoked) : .end(.serverOffline)
        case .unavailable:
            return .end(.connectionLost)
        }
    }
}

/// What the host does with the extension's hand-off on one pass
/// (`VpnViewModel.actOnTunnelHeartbeat`), as two pure steps so
/// HeartbeatRouteTests runs the gate itself rather than its text.
enum HeartbeatHandOffGate {
    enum Admission: Equatable, Sendable {
        /// About another session, or none: delete it, never act on it.
        case drop
        /// Kept for a later pass: the session is not up (a cold start seeds the
        /// status a moment later), or the host's own disconnect, switch or
        /// rebuild owns it (`sendHeartbeat`'s gate).
        case wait
        /// The live session it is about, free to act on.
        case proceed
    }

    static func admit(handOffKeyId: String, activeKeyId: String?, isConnected: Bool, busy: Bool) -> Admission {
        guard let activeKeyId, activeKeyId == handOffKeyId else { return .drop }
        guard isConnected, !busy else { return .wait }
        return .proceed
    }

    enum Step: Equatable, Sendable {
        /// Kept: the route is not back yet, or a trip's fail-open stops the
        /// session first and then says the ending (`checkCircuitBreaker`).
        case wait
        /// Carry `outcome` out (through the rebuild budget). `clearTrip`: a
        /// rebuild or a move goes ahead past a trip on the same session, since
        /// the extension's data-plane check tripped on the very key the server
        /// released, and a fresh key is the recovery that trip waits for.
        case act(HeartbeatOutcome, clearTrip: Bool)
    }

    /// `routed` is `HeartbeatRouting.carry`'s answer for the verdict (nil: the
    /// route is not back yet); `tripped`: the circuit breaker holds.
    static func step(routed: HeartbeatOutcome?, tripped: Bool) -> Step {
        guard let routed else { return .wait }
        if tripped, case .end = routed { return .wait }
        return .act(routed, clearTrip: tripped)
    }
}
