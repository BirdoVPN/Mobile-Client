import Foundation

/// The time iOS lends the app while it stops the tunnel and dials it again.
///
/// A rebuild or a move that could not be done in place goes by way of a
/// disconnect: the app takes the tunnel down, asks the server for a new key and
/// dials. iOS suspends an app within seconds of its leaving the screen, and a
/// suspended app dials nothing: whoever left the app in that moment stayed
/// without the VPN until they opened it again. With this time the app finishes
/// the dial first.
///
/// It is given back once, on whichever way out comes first:
/// - the dial is over: the new tunnel carries data, or it failed;
/// - iOS wants the time back (its expiration handler);
/// - `limit`, should the dial never say that it is over.
///
/// iOS ends an app that keeps the time too long; it grants about 30 seconds.
/// Foundation-only, pinned by BackgroundTimeTests: iOS's own two calls are
/// `SystemBackgroundTime` in PlatformCompat.swift.
@MainActor
final class BackgroundTime {
    /// Asks for the time. Gets what to do when iOS wants it back, and answers
    /// with the grant's number, or nil when there is none.
    typealias Begin = @MainActor (_ expired: @escaping @MainActor () -> Void) -> Int?
    /// Gives the grant of that number back.
    typealias End = @MainActor (Int) -> Void

    /// The longest hold, in looks one second apart.
    static let limit = 25
    /// Looks in a row that have to find the dial over: the kill switch's rule
    /// and its save follow the new tunnel's first bytes.
    static let quietLooks = 2

    private let end: End
    private var grant: Int?

    init(begin: Begin, end: @escaping End) {
        self.end = end
        grant = begin { self.giveBack() }
    }

    func giveBack() {
        guard let grant else { return }
        self.grant = nil
        end(grant)
    }

    /// Keeps the time while `busy` says that the dial is under way. `pause` is
    /// the second between two looks.
    func hold(while busy: @MainActor () -> Bool, pause: @MainActor () async -> Void) async {
        var looks = 0
        var quiet = 0
        while grant != nil, looks < Self.limit, quiet < Self.quietLooks {
            await pause()
            looks += 1
            quiet = busy() ? 0 : quiet + 1
        }
        giveBack()
    }
}
