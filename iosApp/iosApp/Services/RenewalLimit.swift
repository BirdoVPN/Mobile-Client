import Foundation

/// How long one request of a session renewal (`POST /auth/refresh`) may take
/// in all.
///
/// A renewal spends the refresh token at the server, and the server takes the
/// spent token for a theft once 30 seconds are over. So a request without an
/// answer has to end early enough for a second one to go out inside those 30
/// seconds.
///
/// URLSession has no such limit of its own: `timeoutIntervalForRequest`, and a
/// request's `timeoutInterval`, is how long it waits for ADDITIONAL data, and
/// starts again with every byte (Apple's page of that property). The total is
/// held here: the request runs beside a count of seconds and is cancelled when
/// the count is over.
///
/// 15 seconds for every request of a renewal, never fewer: an answer that is
/// slow but alive still comes in, and a renewal given up while its answer is on
/// the way costs this device its session. Not more: the second request goes out
/// when the first one has ended.
///
/// The seconds are counted one by one, so they are seconds in which the app
/// runs. After a suspension at most the one under way is over, and an answer
/// that has reached the phone meanwhile still has the others to be read in.
///
/// Foundation-only, run by RenewalLimitTests; the request is APIClient's.
enum RenewalLimit {
    static let seconds = 15

    /// What a renewal that ran out of time throws: URLSession's own time-out
    /// and its words, because some screens show the words of the error.
    static var timedOut: URLError {
        URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "The request timed out."])
    }

    /// The answer of `ask`, or `timedOut` after `seconds`. What `ask` throws
    /// before that is passed on as it is. `ask` has to stop when it is
    /// cancelled, as `URLSession.data(for:)` does: it has ended when this
    /// returns, so there are never two renewals under way.
    /// - Parameter second: waits one second.
    static func within<Answer: Sendable>(
        _ seconds: Int,
        ask: @escaping @Sendable () async throws -> Answer,
        second: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }
    ) async throws -> Answer {
        try await withThrowingTaskGroup(of: Answer?.self, returning: Answer.self) { group in
            group.addTask { try await ask() }
            group.addTask {
                for _ in 0..<seconds { try await second() }
                return nil
            }
            // Whichever ends first: the answer, or the count.
            let first: Answer?? = try await group.next()
            group.cancelAll()
            if let first, let answer = first { return answer }
            // An answer that came in that very moment is an answer.
            let last: Answer?? = try? await group.next()
            if let last, let answer = last { return answer }
            throw timedOut
        }
    }
}
