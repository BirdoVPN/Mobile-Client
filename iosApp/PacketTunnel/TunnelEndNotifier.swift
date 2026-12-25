import Foundation
#if os(iOS)
import UserNotifications
#endif

/// Posts `TunnelEndNotice` from the extension, the only process that runs when
/// the tunnel ends with the app closed.
///
/// iOS only. On macOS an extension that posts one is reported to crash when the
/// user has refused notifications, and a crash there would take the tunnel with
/// it.
enum TunnelEndNotifier {
    /// Post it, then run `done`: exactly once, and after
    /// `TunnelEndNotice.postTimeout` at the latest, whatever iOS answers (a
    /// refused permission included).
    static func post(then done: @escaping @Sendable () -> Void) {
        #if os(iOS)
        let once = RunOnce(done)
        let content = UNMutableNotificationContent()
        content.title = TunnelEndNotice.title
        content.body = TunnelEndNotice.body
        content.sound = .default
        let request = UNNotificationRequest(identifier: TunnelEndNotice.identifier,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in once.run() }
        DispatchQueue.global().asyncAfter(deadline: .now() + TunnelEndNotice.postTimeout) { once.run() }
        #else
        done()
        #endif
    }

    /// The tunnel is up again: a notification that says it is off is wrong now.
    static func clear() {
        #if os(iOS)
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: [TunnelEndNotice.identifier])
        #endif
    }
}
