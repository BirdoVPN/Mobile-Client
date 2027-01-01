import Foundation

/// The mark that tells the tunnel extension whether iOS dials the tunnel again
/// after a cancel (`TunnelBreakerStore.onDemandMark`). With an on-demand rule a
/// cancel is a re-dial; without one it is the end of the VPN. The extension
/// cannot read the rule itself (host-app API), so it goes by this mark.
///
/// The rule can change while the app is closed, and nothing tells the extension:
/// it hears of a stop, but not of what else was changed with it. So the mark has
/// a third value, and there the extension takes the side that keeps the tunnel
/// and its block up.
///
/// | Who | Writes |
/// |---|---|
/// | the app, after a fresh reading of the system's copy | `armed` or `disarmed` (`correction`) |
/// | the app, before it saves the rule, also along with a new server | `unsure`; its reading after the save settles it |
/// | the app, before it takes the rule off | `disarmed` |
/// | the extension, stopped from outside | `unsure` in place of `armed` (`afterStop`) |
///
/// So nothing but a reading says `armed`, and `disarmed` stays what it is until
/// the app arms its rule again: without the kill switch no tunnel is held.
///
/// Foundation-only: compiled into the app, the extension and BirdoVPNTests,
/// where OnDemandMarkTests runs it. `correction` is in KillSwitchChip.swift,
/// beside the reading it needs.
enum OnDemandMark: String, CaseIterable, Sendable {
    /// The system's copy has the rule: iOS dials again.
    case armed = "1"
    /// There is no rule: a cancel ends the VPN.
    case disarmed = "0"
    /// The rule was there, or is being saved. Nobody has read it since.
    case unsure = "?"

    /// Hold a dead tunnel instead of cancelling it? Only without a rule is a
    /// cancel surely no re-dial.
    var holdsTheTunnel: Bool { self != .disarmed }

    /// What to write when the system stops the tunnel, nil to leave the mark
    /// alone. Never `armed`.
    ///
    /// - Parameters:
    ///   - reason: `NEProviderStopReason.rawValue`.
    ///   - endedItself: the extension cancelled its tunnel. The stop that
    ///     follows is its own, whatever reason comes with it.
    func afterStop(reason: Int, endedItself: Bool) -> OnDemandMark? {
        guard self == .armed, !endedItself, !Self.reasonsApartFromTheRule.contains(reason) else { return nil }
        return .unsure
    }

    /// What to write before a save of the profile, nil to leave the mark alone.
    /// The rule in the app's copy goes along with every save, also one that
    /// somebody has switched off outside the app: "no rule" can be wrong from
    /// then on.
    func beforeSave(withRule: Bool) -> OnDemandMark? {
        withRule && self == .disarmed ? .unsure : nil
    }

    /// The reasons that say something about the network, the extension or the
    /// device, and nothing about the VPN configuration. All others can come with
    /// a change of it: the user (1), a disabled provider (5), a configuration
    /// that was disabled (9), removed (10) or replaced (11), no reason (0), and
    /// whatever iOS adds. Which of them iOS gives for the VPN switch in its
    /// Settings, and whether that switch takes the rule with it, is not measured.
    private static let reasonsApartFromTheRule: Set<Int> = [
        2,  // providerFailed
        3,  // noNetworkAvailable
        4,  // unrecoverableNetworkChange
        6,  // authenticationCanceled
        7,  // configurationFailed
        8,  // idleTimeout
        12, // userLogout
        13, // userSwitch
        14, // connectionFailed
        15, // sleep
        16, // appUpdate
        17, // internalError
    ]
}
