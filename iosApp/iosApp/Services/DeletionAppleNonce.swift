import CryptoKit
import Foundation

// MR-2627 / IOS-609-APPLE-NONCE-CONTRACT (birdo-web #987): the Sign in with
// Apple step of an account deletion, against the nonce the SERVER issues.
//
// #609 made the nonce on the device (`randomNonce()`). birdo-web #987 makes
// the server require its own instead:
//
//   1. `POST /api/v1/gdpr/delete/apple-nonce` (authenticated, no body) issues
//      one to this session: single use, 300 s, bound to the session ROW (an
//      access-token renewal keeps it).
//   2. Apple's request carries its SHA-256, as lowercase hex of the UTF-8
//      bytes (`DeletionAppleNonce.appleRequestNonce`).
//   3. `DELETE /api/v1/gdpr/delete` sends it back RAW as `appleNonce`, with
//      `appleIdentityToken`, within 300 s, with the access token stored at
//      that moment (never a copy from when the nonce was fetched), and only
//      in the session the deletion was begun in (`DeletionSession`).
//
// Only for the IDENTITY-TOKEN path (review of #688, M2): an account whose
// step-up factor is `apple_reauth` (the preflight says so, or the server
// answered `apple_reauth_required` / `apple_reauth_invalid`). Every other
// Apple account takes the CODE path: Apple's sheet with no nonce, and only
// the `authorizationCode` is sent, as iOS 1.4.40 does. So a nonce request
// that fails blocks only the accounts that cannot delete without one, and no
// code-path request carries a nonce.
//
// The server takes the nonce (GETDEL) only when it checks the `apple_reauth`
// factor, and a refused check spends it. A refusal before that check (the JWT
// guard's 401, a 429, a 503) leaves it unspent, and on the code path it is
// never read. The app cannot tell these apart, so:
//
//   * a deletion that carried the nonce is never sent again, not even by the
//     renew-and-resend every other call gets on a 401 (`DeletionSend`); the
//     next attempt fetches a NEW nonce and asks Apple again
//     (`DeletionAppleState`);
//   * there is no local nonce to fall back to: a client-made one is always
//     refused. A nonce request that fails is an error on screen
//     (`DeletionAppleNonceFailure`), and Apple's sheet is not shown;
//   * a 429 shows its wait and is not retried; a 503 `step_up_unavailable`
//     says nothing was deleted; the handler's own 401 ("Unable to verify
//     identity") is a refusal, not an expired session (M1,
//     `DeletionStepUpFailure`);
//   * the identity token travels with its nonce or not at all
//     (`DeleteAccountBody`): on #987's token path a token without its nonce
//     is refused anyway. That is NOT #989 F3: F3 is the server's code path
//     verifying the id_token Apple returns for the code with no nonce (review
//     B1), fixed on the server. The client's part is keeping the nonce off
//     code-path requests (M2).
//
// Foundation + CryptoKit only, so DeletionAppleNonceTests runs the real flow
// and the real wire over stubs: APIClient, AuthViewModel and
// AppleSignInService cannot be compiled into the test bundle.

// MARK: - The server's nonce

/// `POST /api/v1/gdpr/delete/apple-nonce`:
/// `200 {"success":true,"nonce":"<43 base64url characters>","expiresInSeconds":300}`.
struct DeletionAppleNonce: Equatable, Sendable {
    /// The RAW nonce the server issued to this session. It goes back unchanged
    /// as `appleNonce`; only its hash goes to Apple. Never printed.
    let nonce: String
    /// How long the server keeps it.
    let expiresInSeconds: Int

    static let path = "/api/v1/gdpr/delete/apple-nonce"
    /// The server's bound on `appleNonce` (`z.string().max(256)`).
    static let maxLength = 256
    static let defaultLifeSeconds = 300

    /// Apple's `request.nonce`: the SHA-256 of the raw nonce's UTF-8 bytes,
    /// as lowercase hex. Apple writes it into the identity token's `nonce`
    /// claim, and the server compares that with the hash of what it issued.
    var appleRequestNonce: String { Self.sha256Hex(nonce) }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The reply's nonce, or nil when it carries none this app may use. Nil
    /// means no Apple step this time, never a nonce made here instead.
    static func decode(_ data: Data) -> DeletionAppleNonce? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let success = json["success"] as? Bool, !success { return nil }
        guard let nonce = json["nonce"] as? String, isUsable(nonce) else { return nil }
        let life = (json["expiresInSeconds"] as? Int).flatMap { $0 > 0 ? $0 : nil } ?? defaultLifeSeconds
        return DeletionAppleNonce(nonce: nonce, expiresInSeconds: life)
    }

    /// Visible ASCII, no whitespace, 1...256 characters: what the server
    /// issues (base64url) and what it takes back.
    static func isUsable(_ nonce: String) -> Bool {
        guard !nonce.isEmpty, nonce.utf8.count <= maxLength else { return false }
        return nonce.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }
}

/// What Apple's sheet answered for a deletion: the single-use
/// `authorizationCode` (the server revokes the app's Apple tokens with it) and
/// the identity token, minted for the nonce the request carried.
struct DeletionAppleCredential: Equatable, Sendable {
    let authorizationCode: String
    let identityToken: String?
}

// MARK: - The Apple step

enum DeletionAppleFlow {
    /// `POST /api/v1/gdpr/delete/apple-nonce` (`APIClient.deletionAppleNonce`).
    typealias FetchNonce = @Sendable () async throws -> DeletionAppleNonce
    /// Apple's sheet with `request.nonce` set to the given HASH; nil when the
    /// user cancelled it (`AppleSignInService.credentialForAccountDeletion`).
    typealias PresentApple = @Sendable (_ hashedNonce: String) async throws -> DeletionAppleCredential?
    /// The code path (M2): Apple's sheet with NO nonce; the
    /// `authorizationCode`, or nil when the user cancelled it
    /// (`AppleSignInService.authorizationCodeForAccountDeletion`).
    typealias PresentAppleWithoutNonce = @Sendable () async throws -> String?

    enum Outcome: Equatable, Sendable {
        /// Send the deletion with this proof, once.
        case proof(DeletionAppleProof)
        /// The user closed Apple's sheet.
        case cancelled
        /// Apple failed: no Apple ID on the device, an outage, no code.
        case appleFailed
    }

    /// The server's nonce FIRST, then Apple's sheet with its SHA-256. The
    /// proof carries the RAW nonce for `appleNonce`.
    ///
    /// - Throws: the nonce request's error. Apple's sheet is then not shown,
    ///   and there is no nonce made here instead.
    static func run(fetchNonce: FetchNonce, presentApple: PresentApple) async throws -> Outcome {
        let issued = try await fetchNonce()
        let credential: DeletionAppleCredential?
        do {
            credential = try await presentApple(issued.appleRequestNonce)
        } catch {
            return .appleFailed
        }
        guard let credential else { return .cancelled }
        return .proof(DeletionAppleProof(authorizationCode: credential.authorizationCode,
                                         identityToken: credential.identityToken,
                                         nonce: issued.nonce))
    }

    /// The code path (review of #688, M2), for an Apple account whose factor
    /// is not `apple_reauth`: Apple's sheet with NO nonce, and a proof that is
    /// the `authorizationCode` alone (no identity token, no nonce), as iOS
    /// 1.4.40 sends. No nonce request, so a backend without #987 or a nonce
    /// store that cannot answer never blocks these accounts.
    static func runWithoutNonce(presentApple: PresentAppleWithoutNonce) async -> Outcome {
        let code: String?
        do {
            code = try await presentApple()
        } catch {
            return .appleFailed
        }
        guard let code else { return .cancelled }
        return .proof(DeletionAppleProof(authorizationCode: code, identityToken: nil, nonce: nil))
    }

    /// Review of #688, D2: may an account on the identity-token path fall back
    /// to the code path because the nonce request failed? Only when the
    /// preflight said the step-up is NOT enforced (then the server accepts a
    /// deletion without the identity token, and #989's code path deletes with
    /// Apple's code, as for iOS 1.4.40), and only when the nonce route could
    /// not answer (a 404 from a backend without #987, or a 5xx). Never for a
    /// 401, a 429 or no network: those would fail the DELETE too.
    static func mayFallBackWithoutNonce(after error: Error, enforced: Bool?) -> Bool {
        guard enforced == false, let failure = error as? DeletionAppleNonceFailure else { return false }
        switch failure {
        case .unavailable, .unreadable: return true
        case .signInAgain, .rateLimited: return false
        }
    }
}

/// The deletion dialog's Apple step (owner item 97, MR-179, MR-2627).
///
/// A proof is handed out ONCE (`takeForSending`): the app cannot tell whether
/// the DELETE that carried it got the nonce spent, so the next attempt runs
/// the step again, with a new nonce and Apple's sheet again.
///
/// A cancelled or failed sheet (review of #688, D1):
/// - for an account the server asks Apple of (`apple_reauth`), the next tap
///   offers the sheet again: nothing else can confirm it;
/// - for any other, it is not offered again in a loop: the next tap goes
///   without it, as before. If the server then cannot confirm the account
///   without Apple ("Unable to verify identity" to a request with no Apple
///   proof), the tap after that offers the sheet again
///   (`offerAppleAgain(after:)`).
///
/// Which sheet (M2): the server's nonce only when the account's factor is
/// `apple_reauth` (`usesServerNonce`); otherwise the code path.
struct DeletionAppleState: Equatable, Sendable {
    enum Step: Equatable, Sendable {
        /// The next tap runs the step: the nonce, then Apple's sheet.
        case notRun
        /// A fresh proof for the next DELETE, and only that one.
        case ready(DeletionAppleProof)
        /// The user cancelled Apple's sheet, or Apple failed.
        case declined
    }

    private(set) var step: Step = .notRun
    /// The server answered `apple_reauth_required` or `apple_reauth_invalid`:
    /// this account's factor is the identity token, whatever the preflight
    /// said (or if it did not load).
    private(set) var identityTokenRequired = false

    /// Whether this tap runs the Apple step before sending.
    func needsStep(appleWanted: Bool) -> Bool {
        appleWanted && step == .notRun
    }

    /// M2: the server's nonce (the identity-token path) only for an account
    /// whose factor is `apple_reauth`; every other Apple account takes the
    /// code path, with no nonce request and no nonce on the DELETE.
    func usesServerNonce(preflightNeedsAppleReauth: Bool) -> Bool {
        preflightNeedsAppleReauth || identityTokenRequired
    }

    /// The server asked for the Apple identity token (`apple_reauth_*`).
    mutating func requireIdentityToken() {
        identityTokenRequired = true
    }

    /// - Parameter appleRequired: the server asks this account for Apple
    ///   (`usesServerNonce`). A cancelled or failed sheet then does not
    ///   decline the step: the next tap offers the sheet again (D1).
    mutating func record(_ outcome: DeletionAppleFlow.Outcome, appleRequired: Bool = false) {
        switch outcome {
        case .proof(let proof): step = .ready(proof)
        case .cancelled, .appleFailed: step = appleRequired ? .notRun : .declined
        }
    }

    /// D1: the server could not confirm a request that carried no Apple proof
    /// after the sheet was declined. Apple's code is this account's proof, so
    /// the next tap offers the sheet again, instead of sending nothing (and
    /// getting the same answer) on every tap until the dialog is reopened.
    /// - Returns: whether the sheet is offered again.
    mutating func offerAppleAgain(after failure: DeletionStepUpFailure) -> Bool {
        guard case .notConfirmed(byApple: false) = failure, step == .declined else { return false }
        step = .notRun
        return true
    }

    /// The proof for the DELETE about to be sent, once. The step is then
    /// `.notRun`: the next attempt never sends this nonce again.
    mutating func takeForSending() -> DeletionAppleProof? {
        guard case .ready(let proof) = step else { return nil }
        step = .notRun
        return proof
    }

    /// Run the step again on the next tap: the nonce request failed, or the
    /// server asked for Apple again.
    mutating func reset() {
        step = .notRun
    }

    /// Forget everything: the dialog closed or the user signed out.
    mutating func clear() {
        step = .notRun
        identityTokenRequired = false
    }
}

/// The deletion dialog's Apple notes (review of #688, D1). "You can still
/// delete your account: tap Delete My Account again" stopped being true for
/// Apple-native accounts with #989, which made Apple's code their proof.
enum DeletionAppleCopy {
    private static let removeInSettings = "Then remove BirdoVPN under Sign in with Apple in your Apple ID settings."

    /// The user cancelled Apple's sheet.
    static func cancelled(appleRequired: Bool) -> String {
        appleRequired
            ? "Sign in with Apple was cancelled. Nothing was deleted. This account is confirmed with Apple: "
                + "tap Delete My Account to sign in with Apple again."
            : "Sign in with Apple was cancelled. Nothing was deleted. Tap Delete My Account to continue without "
                + "it; if your account needs Apple to confirm it is you, you will be asked again. " + removeInSettings
    }

    /// Apple failed (no Apple ID on the device, an outage, no code).
    static func appleFailed(appleRequired: Bool) -> String {
        appleRequired
            ? "Sign in with Apple is unavailable right now. Nothing was deleted. This account is confirmed with "
                + "Apple: try again in a moment."
            : "Sign in with Apple is unavailable right now. Nothing was deleted. Tap Delete My Account to "
                + "continue without it; if your account needs Apple to confirm it is you, you will be asked "
                + "again. " + removeInSettings
    }

    /// D1: the server could not confirm the account without Apple; the next
    /// tap offers the sheet again.
    static let appleNeeded = "Nothing was deleted: this account is confirmed with Sign in with Apple. "
        + "Tap Delete My Account to sign in with Apple."
}

// MARK: - Refusals

/// A limiter's wait (429): `Retry-After`, else the body's
/// `details.retryAfter`, and the server's own sentence.
struct DeletionWait: Equatable, Sendable {
    /// Seconds to wait, when the server named them.
    let seconds: Int?
    /// The server's sentence, e.g. "Too many attempts. Please wait 15 minutes
    /// and try again."
    let message: String?

    /// The longest wait shown, in seconds.
    static let longestWait: Double = 86_400

    init(seconds: Int?, message: String?) {
        self.seconds = seconds
        self.message = message
    }

    init(retryAfterHeader: String?, body: Data) {
        let named = RefreshAnswer.seconds(retryAfterHeader) ?? RefreshAnswer.detailsRetryAfter(body)
        // Capped at a day before the conversion, which would trap on a huge value.
        self.seconds = named.flatMap { $0.isFinite && $0 > 0 ? Int(min($0, Self.longestWait).rounded(.up)) : nil }
        self.message = DeletionWire.message(in: body)
    }

    /// The named wait first, then the server's sentence, then "later".
    var userMessage: String {
        if let seconds {
            return "Too many attempts. Nothing was deleted. Try again in \(Self.spoken(seconds))."
        }
        if let message {
            return message + " Nothing was deleted."
        }
        return "Too many attempts. Nothing was deleted. Please try again later."
    }

    static func spoken(_ seconds: Int) -> String {
        if seconds < 60 { return seconds == 1 ? "1 second" : "\(seconds) seconds" }
        let minutes = (seconds + 59) / 60
        if minutes < 120 { return minutes == 1 ? "1 minute" : "\(minutes) minutes" }
        return "\((minutes + 59) / 60) hours"
    }
}

/// Why there is no server nonce for this attempt. Nothing was sent to Apple
/// and nothing was deleted, and there is never a nonce made here instead: the
/// server refuses any nonce it did not issue.
enum DeletionAppleNonceFailure: Error, Equatable, Sendable {
    /// 401 even after the session was renewed (`idp_auth_invalid`): this
    /// session cannot confirm a change.
    case signInAgain
    /// 429: the nonce limiter's wait.
    case rateLimited(DeletionWait)
    /// 503 `step_up_unavailable`, another 5xx, or an answer this app does not know.
    case unavailable
    /// A 2xx without a nonce this app may use.
    case unreadable

    /// Every non-2xx answer is one of these. APIClient renews the session on
    /// the first 401 and asks once more; only that second answer gets here.
    static func classify(status: Int, retryAfterHeader: String?, body: Data) -> DeletionAppleNonceFailure? {
        switch status {
        case 200...299: return nil
        case 401, 403: return .signInAgain
        case 429: return .rateLimited(DeletionWait(retryAfterHeader: retryAfterHeader, body: body))
        default: return .unavailable
        }
    }

    var userMessage: String {
        switch self {
        case .signInAgain:
            return "Nothing was deleted: this session cannot confirm the deletion. Sign out, sign in again, "
                + "then delete your account."
        case .rateLimited(let wait):
            return wait.userMessage
        case .unavailable, .unreadable:
            return "Nothing was deleted: Sign in with Apple could not be started just now. Please try again in a minute."
        }
    }
}

/// The deletion's answers that are neither a proof refusal
/// (`DeletionRefusal`) nor a hold (`DeletionHoldRefusal`). Nothing was
/// deleted for any of them.
enum DeletionStepUpFailure: Error, Equatable, Sendable {
    /// 429 (`too_many_attempts`: 5 tries in 15 minutes, or the route's own
    /// limiter): shown with its wait, never retried by the app.
    case rateLimited(DeletionWait)
    /// 503 `step_up_unavailable`: the server could not check the proof.
    case notChecked
    /// The JWT guard's 401 (a stale access token: the handler never ran) on a
    /// deletion that carried the nonce. Such a deletion is never sent again:
    /// the next attempt fetches a new nonce, and that request renews the session.
    case sessionExpired
    /// Review of #688, M1: the handler's own 401 that is not the password
    /// check ("Unable to verify identity": Apple's code or identity token was
    /// checked and refused). Not an expired session, so the app does not ask
    /// for a tap that would get the same answer, each one charged, until the
    /// 429. `byApple`: the request carried Apple's code or identity token.
    case notConfirmed(byApple: Bool)
    /// Review of #688, D4 (MR-2679): the JWT guard's 401 on a deletion
    /// without the nonce renews the session (finding #217), and the server
    /// refused that renewal: the refresh token is dead, or none is stored.
    /// Or (review of #695, L1) the renewal returned and the guard refused the
    /// resend again. The session has ended; no password was checked.
    case sessionEnded
    /// The guard's 401 again, and the renewal it asks for got no answer. That
    /// is the renewal's answer lost, not the deletion's: nothing is checked and
    /// no tunnel is taken down for it (`AccountDeletion.route`).
    case renewalUnanswered

    static func classify(_ answer: DeletionHTTPAnswer) -> DeletionStepUpFailure? {
        switch answer.status {
        case 429:
            return .rateLimited(DeletionWait(retryAfterHeader: answer.retryAfter, body: answer.body))
        case 503 where DeletionWire.codes(in: answer.body).contains("step_up_unavailable"):
            return .notChecked
        default:
            return nil
        }
    }

    var userMessage: String {
        switch self {
        case .rateLimited(let wait):
            return wait.userMessage
        case .notChecked:
            return "Nothing was deleted: the server could not check your sign-in just now. Please try again in a minute."
        case .sessionExpired:
            return "Nothing was deleted: your session needs renewing. Tap Delete My Account to sign in with Apple again."
        case .notConfirmed(let byApple):
            return byApple
                ? "Apple could not confirm this Apple ID for this account. Nothing was deleted."
                : "We could not confirm that it is you. Nothing was deleted."
        case .sessionEnded:
            return "Nothing was deleted: your session has ended. Sign out, sign in again, then delete your account."
        case .renewalUnanswered:
            return DeletionCopy.unreachable
        }
    }
}

/// Reading a refusal body: its codes and its sentence. Never throws.
enum DeletionWire {
    /// The JWT guard's stock 401 sentence (passport's `UnauthorizedException()`).
    static let guardMessage = "Unauthorized"

    /// `error`, `code` and `details.code`, trimmed and lowercased.
    static func codes(in body: Data) -> [String] {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return [] }
        let details = json["details"] as? [String: Any]
        return [json["error"], json["code"], details?["code"]]
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    }

    /// The server's own sentence (`message`), if it sent one.
    static func message(in body: Data) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let text = (json["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// The deletion handler's own refusal: it carries `details.stepUp` (a
    /// factor list, birdo-web `stepUpRefusalBody`), or a sentence that is not
    /// the JWT guard's stock "Unauthorized" (M1: "Unable to verify identity" is
    /// thrown without `details` until the server half of M1 is deployed).
    static func isHandlersRefusal(_ body: Data) -> Bool {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return false }
        if let details = json["details"] as? [String: Any], details["stepUp"] != nil { return true }
        guard let text = message(in: body) else { return false }
        return text != guardMessage
    }

    /// The password check's 401s ("Password confirmation is required to
    /// delete your account", "Incorrect password").
    static func isPasswordRefusal(_ body: Data) -> Bool {
        message(in: body)?.lowercased().contains("password") == true
    }

    /// The JWT guard's 401 for a stale or revoked access token: no deletion
    /// code, not the handler's. The handler never ran, so nothing was read.
    static func isGuardRefusal(_ answer: DeletionHTTPAnswer) -> Bool {
        answer.status == 401
            && DeletionRefusal.classify(status: answer.status, body: answer.body) == nil
            && !isHandlersRefusal(answer.body)
    }
}

// MARK: - The DELETE

/// One answer of the deletion's DELETE, as the wire gave it.
struct DeletionHTTPAnswer: Equatable, Sendable {
    let status: Int
    let body: Data
    /// The `Retry-After` header, as sent.
    let retryAfter: String?
}

/// What the deletion's DELETE rides: APIClient's pinned session, keychain and
/// refresh coordinator, or a stub in DeletionAppleNonceTests.
protocol DeletionTransport: Sendable {
    /// The access token stored at this moment. Read for every request, never
    /// kept, and only through `DeletionSession.accessToken`.
    func accessTokenStoredNow() -> String?
    func sendDeletionRequest(_ request: URLRequest) async throws -> DeletionHTTPAnswer
    /// Renew the session's access token, as every other call does on a 401.
    /// Throws `DeletionStepUpFailure.sessionEnded` when the server refused
    /// the renewal (review of #688, D4), and the transport's error when it got
    /// no answer.
    func renewSessionForDeletion() async throws
}

enum DeletionSend {
    static let path = "/api/v1/gdpr/delete"

    /// The DELETE, built when it is sent, with the access token stored THEN
    /// (`send` reads it, in the deletion's own session only).
    static func request(url: URL, body: Data, accessToken: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        if let accessToken {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// May the JWT guard's 401 be answered by renewing the session and sending
    /// the same body again (finding #217)? Never for a body with the nonce: the
    /// app cannot tell whether a nonce it sent was spent, so it never sends one
    /// twice. A body with only Apple's code may: the guard refused before the
    /// handler, so the code was not redeemed.
    static func mayResendAfterRenewal(_ body: DeleteAccountBody) -> Bool {
        body.appleIdentityToken == nil && body.appleNonce == nil
    }

    /// The deletion's own refusals, by status and code: the proof and 2FA
    /// refusals (`DeletionRefusal`), a 429, a 503 `step_up_unavailable`, and
    /// the handler's 401 that is not the password check (M1).
    static func refusal(_ answer: DeletionHTTPAnswer, sent body: DeleteAccountBody) -> Error? {
        if let refusal = DeletionRefusal.classify(status: answer.status, body: answer.body) { return refusal }
        if let failure = DeletionStepUpFailure.classify(answer) { return failure }
        if answer.status == 401, DeletionWire.isHandlersRefusal(answer.body),
           !DeletionWire.isPasswordRefusal(answer.body) {
            let byApple = body.appleAuthorizationCode != nil || body.appleIdentityToken != nil
            return DeletionStepUpFailure.notConfirmed(byApple: byApple)
        }
        return nil
    }

    /// Send the deletion once. Only the JWT guard's 401 renews the session and
    /// sends once more, and only for a body without the nonce. Every other 401
    /// is the handler's answer and is never sent again: a resend would get the
    /// same refusal, charged again.
    ///
    /// Both requests carry the sign-in of `session`, the one the deletion was
    /// begun in. When that session is over there is no request, and no renewal
    /// of another session's sign-in either.
    ///
    /// - Parameter otherError: the error for a non-2xx answer that is none of
    ///   the deletion's own refusals (APIClient's generic mapping).
    /// - Returns: the 2xx answer.
    /// - Throws: `DeletionSessionOver` in place of a request.
    static func send(_ body: DeleteAccountBody,
                     encoded: Data,
                     url: URL,
                     in session: DeletionSession,
                     over transport: any DeletionTransport,
                     otherError: (_ answer: DeletionHTTPAnswer, _ afterRenewal: Bool) -> Error)
        async throws -> DeletionHTTPAnswer {
        let token = try await session.accessToken { transport.accessTokenStoredNow() }
        let first = try await transport.sendDeletionRequest(
            request(url: url, body: encoded, accessToken: token))
        let turnedAway = DeletionWire.isGuardRefusal(first)
        try await session.answered(first.status, turnedAway: turnedAway)
        guard turnedAway else {
            return try settle(first, sent: body, afterRenewal: false, otherError: otherError)
        }
        guard mayResendAfterRenewal(body) else {
            throw DeletionStepUpFailure.sessionExpired
        }
        do {
            try await transport.renewSessionForDeletion()
        } catch is URLError {
            throw DeletionStepUpFailure.renewalUnanswered
        }
        // The renewal also returns normally when another session was stored
        // meanwhile: asked again here, with the reading of the token.
        let renewed = try await session.accessToken { transport.accessTokenStoredNow() }
        let second = try await transport.sendDeletionRequest(
            request(url: url, body: encoded, accessToken: renewed))
        // Review of #695, L1: the guard again after a renewal that returned
        // normally (the renewed session was ended on the server). No password
        // was checked: the session has ended, never the generic 401
        // ("Incorrect password").
        let turnedAwayAgain = DeletionWire.isGuardRefusal(second)
        try await session.answered(second.status, turnedAway: turnedAwayAgain)
        if turnedAwayAgain { throw DeletionStepUpFailure.sessionEnded }
        return try settle(second, sent: body, afterRenewal: true, otherError: otherError)
    }

    private static func settle(_ answer: DeletionHTTPAnswer,
                               sent body: DeleteAccountBody,
                               afterRenewal: Bool,
                               otherError: (_ answer: DeletionHTTPAnswer, _ afterRenewal: Bool) -> Error)
        throws -> DeletionHTTPAnswer {
        if (200...299).contains(answer.status) { return answer }
        if let refused = refusal(answer, sent: body) { throw refused }
        throw otherError(answer, afterRenewal)
    }
}
