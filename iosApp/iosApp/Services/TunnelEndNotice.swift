import Foundation

/// The one notification Birdo sends: the VPN ended by itself and nothing dials
/// it again (no on-demand rule). The phone then goes on without the VPN, and
/// with the app closed nothing else would say so.
///
/// Foundation-only, pinned by TunnelEndNoticeTests. The extension posts it
/// (TunnelEndNotifier), the app asks for the permission
/// (TunnelEndNoticePermission).
enum TunnelEndNotice {
    /// One identifier: a second ending replaces the first notification instead
    /// of adding one, and the next start takes it away.
    static let identifier = "app.birdo.vpn.tunnel-ended"
    static let title = "BirdoVPN is off"
    /// No server, country, account or reason: it can stand on a lock screen.
    static let body = "Your traffic is not protected. Open Birdo to connect again."

    /// The longest the end of the tunnel waits until iOS has taken the
    /// notification. The tunnel ends after that in any case.
    static let postTimeout: TimeInterval = 1

    /// With a rule armed iOS dials again: that is a reconnect, not an end.
    static func isDue(onDemandArmed: Bool) -> Bool { !onDemandArmed }
}

/// Runs its action once, whoever comes first (iOS's answer or the timeout).
final class RunOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?

    init(_ action: @escaping @Sendable () -> Void) { self.action = action }

    func run() {
        lock.lock()
        let due = action
        action = nil
        lock.unlock()
        due?()
    }
}
