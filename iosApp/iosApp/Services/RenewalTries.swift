import Foundation

/// One renewal of the session (`POST /auth/refresh`) asks again by itself when
/// no answer came: a time-out, no network, a broken connection. It presents the
/// same refresh token, once or twice more.
///
/// The server may have spent the token and only the answer been lost. For 30
/// seconds it refuses a spent token quietly, and later it takes it for a theft
/// and ends every session of the account. So a further request goes out inside
/// that time or not by itself at all: the next request does, or the app coming
/// to the foreground, as after any renewal without a verdict (`RefreshHoldOff`).
/// The time is counted from the first SEND. The server counts from the moment
/// it spent the token, which is never earlier, so this is the safe side.
///
/// Only the sending has an end. Every request that goes out has the whole
/// `RenewalLimit.seconds`, the last one too: with less time it could reach the
/// server and spend the token, and its answer would be given up.
///
/// An answer ends the tries, whatever it says: a 503 that asks to wait, any
/// other 5xx, a 429 and a 403 keep the session and their own waits
/// (`RefreshAnswer`). Without any answer the error of the last request is
/// passed on, and that ends no session either. A failed certificate check ends
/// the tries too: it was not our server that answered, and that request gave
/// no token away.
///
/// All tries are one renewal: they run in the one task of `RefreshCoordinator`,
/// and everybody who waits for it gets the outcome of the last one.
///
/// Foundation-only, run by RenewalTriesTests; the caller is
/// `APIClient.refreshTokens()`.
struct RenewalTries: Sendable {
    /// The time since the first request was sent.
    let elapsed: @Sendable () -> Duration
    let pause: @Sendable (Duration) async throws -> Void

    /// For a renewal whose first request goes out now. `ContinuousClock` runs
    /// on while the phone sleeps and does not follow a change of its time: when
    /// the app was suspended in between, the time is over and nothing is asked.
    static func startingNow() -> RenewalTries {
        let sent = ContinuousClock.now
        return RenewalTries(elapsed: { sent.duration(to: ContinuousClock.now) },
                            pause: { try await Task.sleep(for: $0) })
    }

    /// No request goes out after this. Five seconds are kept for the way to the
    /// server.
    static let lastSend: Duration = .seconds(25)
    /// The shortest wait before a further request, and what is kept for a wait
    /// that takes longer than it should.
    static let breath: Duration = .seconds(1)
    /// The waits before the second and before the third request, each from the
    /// end of the request before it. The third waits longer: a phone that
    /// changes its network needs a moment.
    static let waits: [Duration] = [.seconds(1), .seconds(9)]

    /// How long to wait, at `time`, for a request that should wait `planned`:
    /// less when `lastSend` comes first, and nil when it is too late for one.
    static func wait(_ planned: Duration, at time: Duration) -> Duration? {
        let room = lastSend - breath - time
        return room >= breath ? min(planned, room) : nil
    }

    /// Whether no answer came although one may be on its way, or the network or
    /// the connection failed. A failed certificate check is none of these:
    /// `.cancelled` (the pinning delegate cancels the request) and the codes
    /// that name a certificate.
    ///
    /// A connection that the system aborts can also end a request with the
    /// system's own error (`NSPOSIXErrorDomain`, 53 "Software caused connection
    /// abort") and no URLError at all. Reported from iOS 12, not measured
    /// here. Whatever its number, no answer came with it.
    static func isLost(_ error: any Error) -> Bool {
        if (error as NSError).domain == NSPOSIXErrorDomain { return true }
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .networkConnectionLost, .secureConnectionFailed,
             .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .badServerResponse, .cannotParseResponse, .zeroByteResource:
            return true
        default:
            return false
        }
    }

    /// The answer to the first request that gets one, or the error of the last.
    /// - Parameters:
    ///   - ask: one request, with its whole limit. It has ended when this
    ///     returns, so two are never under way.
    ///   - lost: a request got no answer, and another may follow.
    ///   - mayAskAgain: asked right before a further request: the session is
    ///     still the same, and no sign-out has begun.
    func answer<Answer: Sendable>(
        ask: () async throws -> Answer,
        lost: () async -> Void,
        mayAskAgain: () async -> Bool
    ) async throws -> Answer {
        var waits = Self.waits[...]
        while true {
            do {
                return try await ask()
            } catch {
                guard Self.isLost(error), let planned = waits.popFirst(),
                      let wait = Self.wait(planned, at: elapsed()) else { throw error }
                await lost()
                try await pause(wait)
                guard elapsed() <= Self.lastSend, await mayAskAgain() else { throw error }
            }
        }
    }
}
