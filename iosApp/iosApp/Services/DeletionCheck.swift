import Foundation

// The check after a deletion whose answer was lost: is the account still there?
//
// `AuthViewModel` asks for the account; this decides when, and what the answers
// mean together. "Gone" makes the app forget the account number, which is the
// only way back into an account without an e-mail address. So it is never said
// on a refusal that may come from a lost answer of the app's own renewal.
//
// Foundation only, so DeletionCheckTests runs it: AuthViewModel and APIClient
// cannot be compiled into the test bundle.
enum DeletionCheck {
    /// What one question for the account brought. No answer is an error.
    enum Answer: Equatable, Sendable {
        /// The account answered.
        case account
        /// The sign-in is over, and it could not be renewed.
        /// - inDoubt: an earlier renewal got no answer and may have used the
        ///   sign-in up (`APIClient.endedInDoubt`).
        case signInRefused(inDoubt: Bool)
    }

    enum Outcome: Equatable, Sendable {
        /// The erasure ended the sign-in: the account is gone.
        case gone
        /// The sign-in is over, and whether the account is gone is not known.
        case signedOutInDoubt
        case stillExists
        /// No answer.
        case unknown
    }

    /// Seconds before each try. The first gives the tunnel's end time to land.
    static let pauses: [Double] = [2, 3, 3]
    /// Seconds between the account's answer and the second look. The server
    /// answers for the account until the erasure is through, and that can take
    /// some seconds after the connection has broken.
    static let secondLook: Double = 6

    /// - Parameter mayAsk: asked after every pause; no means that a later
    ///   sign-in would be the one that answers.
    @MainActor
    static func run(pause: @MainActor (Double) async -> Void,
                    mayAsk: @MainActor () -> Bool,
                    ask: @MainActor () async throws -> Answer) async -> Outcome {
        for seconds in pauses {
            await pause(seconds)
            guard mayAsk() else { return .unknown }
            guard let first = try? await ask() else { continue }
            guard first == .account else { return outcome(of: first) }
            await pause(secondLook)
            guard mayAsk(), let second = try? await ask() else { return .unknown }
            return outcome(of: second)
        }
        return .unknown
    }

    private static func outcome(of answer: Answer) -> Outcome {
        switch answer {
        case .account: return .stillExists
        case .signInRefused(inDoubt: false): return .gone
        case .signInRefused(inDoubt: true): return .signedOutInDoubt
        }
    }
}
