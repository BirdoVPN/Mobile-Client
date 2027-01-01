import Foundation

/// A change of the saved VPN profile that gets a second try.
///
/// iOS refuses a save when its own copy was changed by somebody else since the
/// app loaded it (`NEVPNError.configurationStale`), and a change in the settings
/// of the device is such a one. The app then loads the system's copy, makes its
/// change on that copy and saves once more. Once, and only while no later change
/// of the app has come in between: after a Disconnect the rule that dials the
/// VPN again must not come back.
///
/// Foundation-only, run by ProfileSaveTests. VPNManager does the saving.
enum ProfileSave {
    /// - Parameters:
    ///   - change: makes the change on the copy the app holds and saves it. It
    ///     answers whether iOS took it, and is called at once.
    ///   - reload: puts the system's copy in the place of the app's. It answers
    ///     whether there is one.
    ///   - isWanted: no later change has been made.
    ///   - done: called once, with whether the change was saved.
    static func run(change: @escaping @Sendable (@escaping @Sendable (Bool) -> Void) -> Void,
                    reload: @escaping @Sendable (@escaping @Sendable (Bool) -> Void) -> Void,
                    isWanted: @escaping @Sendable () -> Bool,
                    done: @escaping @Sendable (Bool) -> Void) {
        change { saved in
            guard !saved, isWanted() else { return done(saved) }
            reload { loaded in
                guard loaded, isWanted() else { return done(false) }
                change(done)
            }
        }
    }
}

/// Which of the app's changes of the VPN profile is the latest, and whether iOS
/// shall still dial again after them. They are made on more than one thread.
final class ProfileEdits: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = 0
    private var rule: Bool?

    /// A change begins; it is the latest from now on.
    ///
    /// - Parameter rule: false when it takes the rule off that dials the VPN
    ///   again, true when it may set it, nil when it leaves it as it is.
    @discardableResult
    func begin(rule: Bool? = nil) -> Int {
        lock.withLock {
            if let rule { self.rule = rule }
            latest += 1
            return latest
        }
    }

    /// The app took the rule off and has not set it since. A copy that is loaded
    /// now can still have it, and the next save of that copy must not.
    var isRuleOff: Bool { lock.withLock { rule == false } }

    func isLatest(_ edit: Int) -> Bool { lock.withLock { latest == edit } }
}
