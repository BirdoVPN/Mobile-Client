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
//      that moment (never a copy from when the nonce was fetched).
//
// The first DELETE that carries a nonce spends it, even a refused one. So:
//
//   * a deletion that carried the Apple proof is never sent again, not even by
//     the renew-and-resend every other call gets on a 401 (`DeletionSend`);
//     the next attempt fetches a NEW nonce and asks Apple again
//     (`DeletionAppleState`);
//   * there is no local nonce to fall back to: a client-made one is always
//     refused. A nonce request that fails is an error on screen
//     (`DeletionAppleNonceFailure`), and Apple's sheet is not shown;
//   * a 429 shows its wait and is not retried; a 503 `step_up_unavailable`
//     says nothing was deleted (`DeletionStepUpFailure`);
//   * the identity token never travels without its nonce (#989 F3: the server
//     refuses a token that carries a nonce claim when no nonce is sent),
//     which `DeleteAccountBody` enforces.
//
// TEST-FIRST COMMIT (review of #688, round 2): the API the new tests call
// is added with f2b07d5c's behaviour (always the server's nonce, no code
// path, the handler's 401 read as an expired session, no new sentences), so
// DeletionAppleNonceTests compiles and fails against it. The next commit is
// the fix.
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
    /// Round-2 stub: Apple's sheet with no nonce.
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

    /// Round-2 stub: f2b07d5c has no code path.
    static func runWithoutNonce(presentApple: PresentAppleWithoutNonce) async -> Outcome {
        .appleFailed
    }
}

/// The deletion dialog's Apple step (owner item 97, MR-179, MR-2627).
///
/// A proof is handed out ONCE (`takeForSending`): the DELETE that carries it
/// spends its nonce whatever the answer, so the next attempt runs the step
/// again, with a new nonce and Apple's sheet again. A cancelled or failed
/// sheet is not offered again in a loop: the next tap deletes without it, as
/// before, until the server asks for it (`reset`).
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
    /// Round-2 stub.
    private(set) var identityTokenRequired = false

    /// Round-2 stub: f2b07d5c always fetches the server's nonce.
    func usesServerNonce(preflightNeedsAppleReauth: Bool) -> Bool {
        _ = preflightNeedsAppleReauth
        return true
    }

    /// Round-2 stub.
    mutating func requireIdentityToken() {}

    /// Round-2 stub.
    mutating func clear() {
        step = .notRun
    }

    /// Whether this tap runs the Apple step before sending.
    func needsStep(appleWanted: Bool) -> Bool {
        appleWanted && step == .notRun
    }

    mutating func record(_ outcome: DeletionAppleFlow.Outcome) {
        switch outcome {
        case .proof(let proof): step = .ready(proof)
        case .cancelled, .appleFailed: step = .declined
        }
    }

    /// The proof for the DELETE about to be sent, once. The step is then
    /// `.notRun`: whatever the answer, the nonce is spent.
    mutating func takeForSending() -> DeletionAppleProof? {
        guard case .ready(let proof) = step else { return nil }
        step = .notRun
        return proof
    }

    /// Forget the step: the nonce request failed, the server asked for Apple
    /// again, the dialog closed or the user signed out.
    mutating func reset() {
        step = .notRun
    }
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
    /// A 401 the session's access token got, not the password check, on a
    /// deletion that carried the Apple proof. Such a deletion is never sent
    /// again: the next attempt fetches a new nonce (which renews the session).
    case sessionExpired
    /// Round-2 stub: never produced at f2b07d5c.
    case notConfirmed(byApple: Bool)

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
        case .sessionExpired, .notConfirmed:
            return "Nothing was deleted: your session had to be renewed. Tap Delete My Account to sign in with Apple again."
        }
    }
}

/// Reading a refusal body: its codes and its sentence. Never throws.
enum DeletionWire {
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

    /// The deletion handler's own refusals carry `details.stepUp` (a factor
    /// list on every 401 / 403 / 429 / 503, birdo-web `stepUpRefusalBody`);
    /// the JWT guard's 401 for a stale access token does not.
    static func isHandlersRefusal(_ body: Data) -> Bool {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let details = json["details"] as? [String: Any] else { return false }
        return details["stepUp"] != nil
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
    /// The access token stored at this moment. Read for every request, never kept.
    func accessTokenStoredNow() -> String?
    func sendDeletionRequest(_ request: URLRequest) async throws -> DeletionHTTPAnswer
    /// Renew the session's access token, as every other call does on a 401.
    func renewSessionForDeletion() async throws
}

enum DeletionSend {
    static let path = "/api/v1/gdpr/delete"

    /// The DELETE, built when it is sent, with the access token stored THEN.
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

    /// May a 401 be answered by renewing the session and sending the same
    /// body again (finding #217)? Never for a body with the Apple proof: the
    /// first DELETE that carries a nonce spends it.
    static func mayResendAfterRenewal(_ body: DeleteAccountBody) -> Bool {
        body.appleIdentityToken == nil && body.appleNonce == nil
    }

    /// The deletion's own refusals, by status and code.
    static func refusal(_ answer: DeletionHTTPAnswer) -> Error? {
        if let refusal = DeletionRefusal.classify(status: answer.status, body: answer.body) { return refusal }
        return DeletionStepUpFailure.classify(answer)
    }

    /// Send the deletion once. A 401 renews the session and sends once more
    /// only for a body without the Apple proof; with it, the 401 is the answer.
    ///
    /// - Parameter otherError: the error for a non-2xx answer that is none of
    ///   the deletion's own refusals (APIClient's generic mapping).
    /// - Returns: the 2xx answer.
    static func send(_ body: DeleteAccountBody,
                     encoded: Data,
                     url: URL,
                     over transport: any DeletionTransport,
                     otherError: (_ answer: DeletionHTTPAnswer, _ afterRenewal: Bool) -> Error)
        async throws -> DeletionHTTPAnswer {
        let first = try await transport.sendDeletionRequest(
            request(url: url, body: encoded, accessToken: transport.accessTokenStoredNow()))
        guard first.status == 401 else {
            return try settle(first, afterRenewal: false, otherError: otherError)
        }
        guard mayResendAfterRenewal(body) else {
            if let refused = refusal(first) { throw refused }
            if DeletionWire.isHandlersRefusal(first.body) { throw otherError(first, false) }
            throw DeletionStepUpFailure.sessionExpired
        }
        try await transport.renewSessionForDeletion()
        let second = try await transport.sendDeletionRequest(
            request(url: url, body: encoded, accessToken: transport.accessTokenStoredNow()))
        return try settle(second, afterRenewal: true, otherError: otherError)
    }

    private static func settle(_ answer: DeletionHTTPAnswer,
                               afterRenewal: Bool,
                               otherError: (_ answer: DeletionHTTPAnswer, _ afterRenewal: Bool) -> Error)
        throws -> DeletionHTTPAnswer {
        if (200...299).contains(answer.status) { return answer }
        if let refused = refusal(answer) { throw refused }
        throw otherError(answer, afterRenewal)
    }
}
