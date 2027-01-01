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

    /// The same for a caller that waits for the end: a dial, or a new server for
    /// the running session. It throws when nothing was saved: what the last save
    /// threw.
    ///
    /// - Parameters:
    ///   - change: sets everything the caller wants in the profile, and saves
    ///     it. The second time it does so on the system's copy.
    ///   - helps: a second try can help against this refusal.
    static func run(change: () async throws -> Void,
                    reload: () async throws -> Void,
                    helps: (Error) -> Bool = { _ in true },
                    isWanted: () async -> Bool) async throws {
        let refusal: Error
        do {
            try await change()
            return
        } catch {
            refusal = error
        }
        guard helps(refusal), await isWanted() else { throw refusal }
        do { try await reload() } catch { throw refusal }
        guard await isWanted() else { throw refusal }
        try await change()
    }

    /// Whether a second try can help a dial. The first dial of all has iOS ask
    /// the user whether the app may add a VPN, and a no comes back as
    /// `NEVPNError.configurationReadWriteFailed`: a second save would ask again.
    static func canHelp(_ refusal: Error) -> Bool {
        let error = refusal as NSError
        return !(error.domain == "NEVPNErrorDomain" && error.code == 5)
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
