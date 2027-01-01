import Foundation

// iOS closes the app while the VPN runs on. When the app starts again, only
// the route kept at the connect (`HeartbeatRoute`) says which server the VPN
// uses. The app's own first pick, the least loaded server, is for the next
// connect.
//
// Everything that changes the running VPN, or names its server, asks here
// first. The kill switch does not: it changes no route and takes effect at
// once (`VPNManager.applyKillSwitchFlag`).
//
// Foundation-only, compiled into the app and BirdoVPNTests (project.yml).
// VpnViewModel asks; RunningRouteTests runs it.

/// What this start of the app knows about the route of the running VPN.
enum RunningRoute: Equatable, Sendable, CaseIterable {
    /// The app dialled the VPN itself, or has put the kept route back.
    case known
    /// A route is kept, but the server list that names its servers is missing.
    case waitsForList
    /// Nothing says where the VPN goes: a version that kept no route, or one
    /// without the mark (`namesItsServer`), dialled it, its server is gone from
    /// the list, or the app has no handle for it.
    case notKnown

    /// - Parameters:
    ///   - activeKeyId: the connection the app holds.
    ///   - routeKeyId: the connection whose route is in memory.
    ///   - kept: the route kept at the connect.
    ///   - listLoaded: the server list is there, and the kept route was looked
    ///     up in it. One that is still only kept names a server that is gone.
    static func of(activeKeyId: String?, routeKeyId: String?,
                   kept: HeartbeatRoute?, listLoaded: Bool) -> RunningRoute {
        guard let activeKeyId else { return .notKnown }
        if routeKeyId == activeKeyId { return .known }
        guard kept?.namesItsServer == true else { return .notKnown }
        guard let kept, kept.keyId == activeKeyId, !listLoaded else { return .notKnown }
        return .waitsForList
    }

    /// May the screens name the selected server? While a VPN is up or on its
    /// way, only when its route is known and is not a pair. Otherwise the
    /// selection is only the server of the next connect.
    func namesTheSelection(vpnUpOrComing: Bool, pair: Bool) -> Bool {
        !vpnUpOrComing || (self == .known && !pair)
    }

    /// Home's card when there is no server to name: what the VPN does or, with
    /// the VPN off, what a tap on the card does.
    static func cardWord(_ phase: TunnelPhase) -> String {
        switch phase {
        case .protected: return "Connected"
        case .connecting: return "Connecting…"
        case .disconnected: return "Select Server"
        }
    }

    /// What a changed setting does while the VPN is connected.
    enum SettingsStep: Equatable, Sendable, CaseIterable {
        /// The VPN is rebuilt on the route it has.
        case rebuild
        /// The change waits until the route is back, and is then applied.
        case waitForList
        /// The VPN stays as it is. The next connect reads the setting.
        case nextConnect

        /// What the app says. Nothing for a rebuild, which has its own words.
        var note: String? {
            switch self {
            case .rebuild: return nil
            case .waitForList: return "Saved. This applies once the server list has loaded."
            case .nextConnect: return "Saved. This applies when you next connect."
            }
        }
    }

    /// - Parameter signedIn: signed out, the server refuses every new route,
    ///   so nothing is asked and nothing is rebuilt.
    func settingsStep(signedIn: Bool) -> SettingsStep {
        guard signedIn else { return .nextConnect }
        switch self {
        case .known: return .rebuild
        case .waitsForList: return .waitForList
        case .notKnown: return .nextConnect
        }
    }
}

extension HeartbeatRoute {
    /// The server this device talks to: the entry of a pair. Known before the
    /// server list is there. nil for a route without the mark.
    var nodeId: String? { namesItsServer == true ? serverId ?? entryId : nil }

    /// The server asks for a new connection. A route without the mark is still
    /// the best there is for that: the rebuild or the move goes by it, and the
    /// screens then name where it goes. All is well, or an ending, changes
    /// nothing.
    mutating func trust(for outcome: HeartbeatOutcome) {
        switch outcome {
        case .rebuild, .moveServer:
            namesItsServer = true
        case .keep, .end:
            break
        }
    }
}
