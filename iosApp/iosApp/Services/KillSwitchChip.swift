import Foundation

/// MR-975 (iOS half) — the Home kill-switch chip, decided from what the SYSTEM
/// holds rather than from the Settings toggle.
///
/// What holds traffic while the tunnel is down is the VPN configuration iOS and
/// macOS keep for this app, and two parts of it together:
///   - an enabled on-demand CONNECT rule — a dropped tunnel is dialled again
///     instead of the device falling back to the open network;
///   - `includeAllNetworks` on the tunnel protocol — while the tunnel is not
///     up, traffic is dropped rather than sent around it;
/// and only while that configuration is the one the system uses (`isEnabled`),
/// which the user can switch off in iOS Settings at any time. VPNManager reads
/// all of it fresh from the system on every configuration and status change.
/// The rule is armed only after a real handshake
/// (`VpnViewModel.armKillSwitchAfterHandshake`) and is disarmed by connect()
/// before dialling and by disconnect() before stopping. So the toggle being on
/// says nothing about NOW: it is what the NEXT session will arm.
///
/// The old chip ANDed the system state with the toggle, so a block that was
/// really in force (the toggle just switched off, its save not landed or
/// failed) was hidden; and while connected it said nothing at all, so a session
/// whose kill switch had not armed looked the same as one whose had.
///
/// Foundation-only on purpose: VPNManager reads the NETunnelProviderManager into
/// `KillSwitchSystemState`, and the BirdoVPNTests bundle pins the mapping
/// (KillSwitchChipTests) without NetworkExtension.
struct KillSwitchSystemState: Equatable, Sendable {
    /// `NEVPNManager.isEnabled`: this app's configuration is the one the system
    /// will use. Turning the VPN off in iOS Settings, or choosing another
    /// app's VPN there, clears it, and then none of the flags below does
    /// anything (from a review).
    var configurationEnabled: Bool
    /// `NEVPNManager.isOnDemandEnabled`.
    var onDemandEnabled: Bool
    /// The on-demand rules include an `NEOnDemandRuleConnect`.
    var hasConnectRule: Bool
    /// `NEVPNProtocol.includeAllNetworks` on the saved configuration.
    var includeAllNetworks: Bool

    /// The kill switch is in force: a drop is held and dialled again.
    var isArmed: Bool {
        configurationEnabled && onDemandEnabled && hasConnectRule && includeAllNetworks
    }

    /// MR-2371: a dropped tunnel is dialled again by the system (the on-demand
    /// Connect rule of the configuration in use), whether or not traffic is
    /// held meanwhile. Home says "Reconnecting…" over such a drop
    /// (`ReconnectWatch`), not "Connection failed".
    var redialsOnDrop: Bool {
        configurationEnabled && onDemandEnabled && hasConnectRule
    }
}

/// The app's own edits are not what the system holds: a save can fail, and
/// "Connect On Demand" can be switched off in iOS Settings. So every fresh
/// reading of the system's copy (`VPNManager.refreshKillSwitchState`) corrects
/// the mark, and nothing else says `armed`.
extension OnDemandMark {
    /// What to write after a reading, nil to leave the mark alone.
    ///
    /// - Parameters:
    ///   - mark: the mark as it stands.
    ///   - system: the system's copy. nil when it could not be read: that says
    ///     nothing about the rule.
    static func correction(of mark: OnDemandMark, by system: KillSwitchSystemState?) -> OnDemandMark? {
        guard let system else { return nil }
        // `configurationEnabled` does not count: a profile that is not the
        // chosen one at the moment keeps its rule.
        let read: OnDemandMark = system.onDemandEnabled && system.hasConnectRule ? .armed : .disarmed
        return read == mark ? nil : read
    }
}

/// What the Home chip says.
enum KillSwitchChip: Equatable, Sendable {
    /// Nothing to say.
    case hidden
    /// Armed and the tunnel is down: every packet is being dropped.
    case blocking
    /// Armed and the tunnel is up: a drop will be held and dialled again.
    case active
    /// Not armed, tunnel down, toggle on: nothing is blocked now; the next
    /// session arms it. The toggle decides it — connect() builds the next
    /// session's flags from it.
    case armsOnConnect
    /// The tunnel is up and the toggle on, but this session has lost the rule
    /// it had (`KillSwitchLoss`): a drop is not held. The next session arms it.
    case lost

    /// - Parameters:
    ///   - system: the configuration as the system holds it; nil when this app
    ///     has no VPN configuration yet (nothing can be armed).
    ///   - tunnelUp: the tunnel is connected.
    ///   - preferenceOn: the Settings toggle.
    ///   - isLost: `KillSwitchLoss.isLost`.
    static func resolve(system: KillSwitchSystemState?, tunnelUp: Bool, preferenceOn: Bool,
                        isLost: Bool = false) -> KillSwitchChip {
        if system?.isArmed == true {
            return tunnelUp ? .active : .blocking
        }
        // Connected but not armed (the handshake has not landed yet): claim
        // nothing. Showing `.active` here is the lie this mapping exists to
        // prevent. Unless it was armed before in this session: then say that.
        if tunnelUp { return isLost && preferenceOn ? .lost : .hidden }
        return preferenceOn ? .armsOnConnect : .hidden
    }
}

/// Whether the running session has lost its kill switch: the app had armed the
/// rule in this session, and the system's copy has it no more. "Connect On
/// Demand" can be switched off in iOS Settings under a running VPN, and iOS can
/// refuse the save that arms the rule.
///
/// Before the rule was on once nothing is lost: each session begins without it,
/// until its handshake arms it. KillSwitchChipTests runs this.
struct KillSwitchLoss: Equatable, Sendable {
    private var wasArmed = false
    private(set) var isLost = false

    init() {}

    /// - Parameters:
    ///   - system: the state as the app has just armed it, or read it. nil when
    ///     it could not be read: that says nothing.
    ///   - sessionUp: a session is up, and the app is not stopping it. Its own
    ///     stop takes the rule off first.
    mutating func reads(_ system: KillSwitchSystemState?, sessionUp: Bool) {
        guard sessionUp else {
            self = KillSwitchLoss()
            return
        }
        guard let system else { return }
        if system.isArmed { wasArmed = true }
        isLost = wasArmed && !system.isArmed
    }
}

/// MR-1072: what the Kill Switch does not do, shown under its row in Settings
/// (owner, 2026-12-22). A short exposure during a restart of the VPN and the
/// release of the block when the VPN cannot come back are known limits. The
/// app restarts the VPN on its own too, not only after a change the user
/// makes, so the text says "for example" and names no number.
/// KillSwitchLimitsTests holds the text and where it is shown.
enum KillSwitchLimits {
    static let note = "The app sometimes has to restart the VPN, for example when you change Local Network Sharing or Multi-Hop while connected. Traffic can then go outside the VPN for a moment, even with the kill switch on. If the VPN cannot reconnect, the app stops blocking, and you are online without the VPN until you connect again."

    /// Under Local Network Sharing: the one row whose change always restarts it.
    static let localNetworkSharingNote = "While on, devices on your local network can reach this device. Changing this while connected restarts the VPN, and traffic can go outside it for a moment, even with the kill switch on."
}
