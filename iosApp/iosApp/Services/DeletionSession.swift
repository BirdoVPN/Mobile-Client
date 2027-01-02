import Foundation

// An account deletion, and the hold "Delete in 24 hours", belong to the
// session they were begun in:
//
//   * their requests carry that session's sign-in, first time and again, or
//     they are not sent. A renewal of that same session is allowed: it is
//     still the same person;
//   * what comes back counts in that session. Once it is over, two things are
//     left, and only while nobody has signed in since: an erasure that the
//     server has confirmed is finished on the device, and a deletion that was
//     not carried out says so;
//   * once somebody has signed in, the same person too, nothing of it changes
//     anything: no teardown, no wipe, no new device identity, no text.
//
// The session is `AuthViewModel.sessionEpoch`: a count on the main actor that
// a sign-out and every sign-in move, in one step with the stored tokens.
//
// Foundation only, so DeletionSessionTests runs this rule with the real
// `DeletionSend`: APIClient and AuthViewModel cannot be compiled into the test
// bundle.

/// The deletion's session is over. Thrown in place of a request, which did not
/// go out, and in place of whatever came back for one that did. What is left to
/// say is `DeletionSession.endedUnsent`.
struct DeletionSessionOver: Error, Equatable, Sendable {}

enum DeletionSessionCopy {
    /// `DeletionSession.endedUnsent`, said the way a sign-out's own reason is.
    static let notDeleted = "Your account was not deleted, because you were signed out first. Sign in again to delete it."
}

/// The notice about store subscriptions that go on costing money after the
/// erasure. The alert cannot come up over the sign-in sheet, and one that was
/// asked for meanwhile would never come, so it waits until the sheet is gone.
enum StoreBillingNotice {
    static func isShown(waiting: Bool, sheetAskedFor: Bool, sheetOnScreen: Bool) -> Bool {
        waiting && !sheetAskedFor && !sheetOnScreen
    }
}

/// The session a deletion (or a hold) was begun in, taken at the tap.
@MainActor
final class DeletionSession {
    private let epoch: UInt64
    private let now: @MainActor @Sendable () -> UInt64?
    /// The count while nobody has signed in since the tap. A sign-out takes it
    /// along (`signedOut`), a sign-in leaves it behind for good.
    private var countWithoutSignIn: UInt64
    private var lastRequest = LastRequest.didNothing
    /// This deletion, or an earlier one of the same session, was answered, or
    /// may have done its work with the answer lost. Then it never says that
    /// nothing was deleted.
    private var mayHaveCounted: Bool
    /// Whether the account may be gone: a deletion of this session went out,
    /// what came back does not say what it did, and nothing has shown the
    /// account since. (A hold that was filed deletes nothing yet.) Then nobody
    /// says that nothing was deleted, and a refused sign-in can be its work.
    private(set) var mayBeErased: Bool
    /// Another call has met the 401 that ended this session, and that 401 can
    /// be the work of the erasure (`DeadRefreshToken.mayMeanErased`). The
    /// sign-out it asked for has taken the token away, so it is kept here.
    private(set) var signInWasRefused = false

    private enum LastRequest {
        /// None went out, or the server turned it away unread.
        case didNothing
        /// It is out, or what came back does not say what it did.
        case open
        /// The server read it and said no.
        case refused
    }

    /// - Parameter epoch: the session at the tap.
    /// - Parameter now: the session at the moment of asking; nil when there is
    ///   nobody left to ask, which is not the session of the tap either.
    /// - Parameter earlier: the deletion begun before this one, if any.
    init(epoch: UInt64, now: @escaping @MainActor @Sendable () -> UInt64?, after earlier: DeletionSession? = nil) {
        self.epoch = epoch
        self.now = now
        countWithoutSignIn = epoch
        mayHaveCounted = earlier.map { $0.epoch == epoch && $0.mayHaveCounted } ?? false
        mayBeErased = earlier.map { $0.epoch == epoch && $0.mayBeErased } ?? false
    }

    // MARK: Whose the device is

    /// The session on the device is the one the deletion was begun in. Asked
    /// after every wait, before an answer changes anything.
    var isCurrent: Bool { now() == epoch }

    /// The session of the tap, or that one signed out and nothing after it.
    var nobodySignedInSince: Bool { now() == countWithoutSignIn }

    /// The device has just signed out. Told in the same step that moved the
    /// count, so a step of one is the sign-out alone.
    func signedOut() {
        let next = countWithoutSignIn &+ 1
        if now() == next { countWithoutSignIn = next }
    }

    /// Told before the sign-out.
    func signInRefused() {
        if isCurrent { signInWasRefused = true }
    }

    func check() throws {
        guard isCurrent else { throw DeletionSessionOver() }
    }

    // MARK: The requests

    /// The access token for the deletion's next request, read by `stored`.
    ///
    /// The comparison and the reading are one step on the main actor. Every
    /// sign-in and every sign-out is a step there too, so none can come between
    /// them: the token is the one of the session the deletion was begun in.
    func accessToken(_ stored: @Sendable () -> String?) throws -> String? {
        try check()
        lastRequest = .open
        return stored()
    }

    /// The server has answered the request that went out last.
    /// - Parameter turnedAway: with a 401 that asks for a renewal. Nobody read
    ///   the request, so it did nothing.
    /// - Throws: `DeletionSessionOver` after such a 401 once the session is
    ///   over: nothing is renewed for it and nothing is sent again.
    func answered(_ status: Int, turnedAway: Bool) throws {
        if turnedAway {
            lastRequest = .didNothing
            try check()
        } else if DeletionCopy.nothingWasDeleted(status: status) {
            lastRequest = .refused
            // These come from behind the sign-in check, so there is an account.
            // A 403, a 429 or a 503 can come from in front of it.
            if [400, 401, 409, 422].contains(status) { mayBeErased = false }
        }
    }

    // MARK: What came back

    /// What came back for `request`: its value, or its error. Once the session
    /// is over it is `DeletionSessionOver` in place of either, so the caller has
    /// nothing to act on.
    ///
    /// Asking is the last step here. Nothing is waited for between it and the
    /// caller, which is on the main actor too.
    ///
    /// - Parameter isErasure: a value is the server's word that the account is
    ///   gone. It is handed over after a sign-out too, while nobody has signed
    ///   in since; `afterErasure` says what is left to do.
    func answer<Value: Sendable>(isErasure: Bool = false,
                                 to request: @MainActor () async throws -> Value) async throws -> Value {
        lastRequest = .didNothing
        let cameBack: Result<Value, any Error>
        do {
            cameBack = .success(try await request())
        } catch {
            cameBack = .failure(error)
        }
        switch cameBack {
        case .success(let value):
            mayHaveCounted = true
            guard isCurrent || (isErasure && nobodySignedInSince) else { throw DeletionSessionOver() }
            return value
        case .failure(let error):
            switch lastRequest {
            case .didNothing: break
            case .refused where isCurrent: break
            case .open where isCurrent && Self.neverLeft(error): break
            case .refused, .open: mayHaveCounted = true
            }
            if isErasure, lastRequest == .open, !Self.neverLeft(error), !(error is DeletionHoldRefusal) {
                mayBeErased = true
            }
            try check()
            throw error
        }
    }

    /// Nobody has read the last request, if there was one: a refused sign-in
    /// is all that came back.
    var turnedAway: Bool { lastRequest == .didNothing }

    /// The account was looked for, and it is there.
    func accountStillExists() { mayBeErased = false }

    /// An error of the transport that proves that nothing was sent.
    private static func neverLeft(_ error: any Error) -> Bool {
        error is URLError && !AccountDeletion.outcomeIsUnknown(error)
    }

    // MARK: What is left to do

    /// Signed out before the server read anything of the deletion, and nobody
    /// has signed in since: the person is told that nothing was deleted
    /// (`DeletionSessionCopy.notDeleted`).
    var endedUnsent: Bool { !isCurrent && nobodySignedInSince && !mayHaveCounted }

    /// What a confirmed erasure still changes on the device.
    enum AfterErasure: Equatable, Sendable {
        /// A new device identity, so the next account is not joined to the
        /// erased one.
        case deviceIdentity
        /// The VPN goes down, before the sign-out wipes what it reads.
        case tunnel
        /// The account number, the one in use and the kept one.
        case numbers
        case signOut
        /// The notice about store subscriptions that are still being billed.
        case billing
    }

    /// What is left to do for an erasure that the server has confirmed, in this
    /// order. The caller does it in the same step on the main actor.
    ///
    /// After a sign-out the VPN and the sign-in are not on the list: the
    /// sign-out has ended both.
    ///
    /// - Parameter signInUnderWay: somebody is signing in, and has named this
    ///   device to the server with the identity it has now. It stays then.
    func afterErasure(signInUnderWay: Bool) -> [AfterErasure] {
        if isCurrent { return [.deviceIdentity, .tunnel, .numbers, .signOut, .billing] }
        guard nobodySignedInSince else { return [] }
        return signInUnderWay ? [.numbers, .billing] : [.deviceIdentity, .numbers, .billing]
    }
}
