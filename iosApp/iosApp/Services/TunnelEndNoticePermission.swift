import Foundation
#if os(iOS)
import UserNotifications
#endif

/// Asks iOS for the permission behind `TunnelEndNotice`, and only where it is of
/// use: the user has just turned the kill switch off, or a connection without it
/// has just been proven. iOS shows its question once; later calls do nothing.
/// Nobody who keeps the kill switch on is ever asked.
///
/// A type of its own, not a member of a view model: iOS answers on a queue of
/// its own, and a closure made on the main actor must not run there.
enum TunnelEndNoticePermission {
    static func ask() {
        #if os(iOS)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        #endif
    }
}
