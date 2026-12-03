import Foundation

/// Account deletion (GDPR Art. 17) — the pure decisions behind
/// `AuthViewModel.deleteAccount`, kept Foundation-only so the unit-test bundle
/// can pin them (AuthViewModel and APIClient cannot be compiled into it).
///
/// Owner item 43 (2026-10-01): the delete request goes FIRST. Only a server
/// that has CONFIRMED the erasure gets the tunnel torn down, the credentials
/// cleared and the user signed out; a refusal leaves the user connected and
/// signed in, with the reason on screen. (It used to disconnect the VPN before
/// sending, so a wrong password or a 5xx cost the user their tunnel for
/// nothing.)
enum AccountDeletion {
    /// Did the request possibly reach the server, with the answer lost?
    ///
    /// This is NOT an edge case while connected. The request rides the tunnel,
    /// and the erasure revokes every peer of the account on the nodes BEFORE
    /// the server answers (birdo-web `GdprService.deleteUserData`, B5), so the
    /// answer to a successful deletion is routed to a peer that no longer
    /// exists and never arrives: the request times out on a deleted account.
    /// Reading that timeout as "deletion failed" would leave the user signed
    /// in to nothing, behind a dead tunnel.
    ///
    /// So these errors mean UNKNOWN, and the caller checks: tunnel down, then
    /// `GET /auth/me` — a 401 there is a confirmed deletion.
    ///
    /// Transport errors that prove the request never left (no route, DNS, TLS
    /// or pin failure) are definitive failures instead: nothing was sent.
    static func outcomeIsUnknown(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut, .networkConnectionLost, .badServerResponse,
             .cannotParseResponse, .zeroByteResource:
            return true
        default:
            return false
        }
    }

    /// Owner item 97: should deletion re-authenticate with Sign in with Apple
    /// first?
    ///
    /// `/auth/me` does not say whether an account is linked to Apple, so the
    /// app offers it when it KNOWS: this device's session was signed in with
    /// Apple, or the account's email is the backend's Apple alias
    /// (`apple_<hash>@appleid.local`, used when Apple shares no real address)
    /// or an Apple private-relay address. An Apple-linked account signed in
    /// some other way on this device is not detected; it deletes as before.
    static func offersAppleReauth(signedInWithAppleOnThisDevice: Bool, accountEmail: String?) -> Bool {
        if signedInWithAppleOnThisDevice { return true }
        guard let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !email.isEmpty else { return false }
        return email.hasSuffix("@appleid.local") || email.hasSuffix("@privaterelay.appleid.com")
    }

    /// MR-179 (owner 2026-11-13): the digits of what the user typed, so a
    /// grouped or pasted account number ("1234 5678 ...") or e-mailed code
    /// reaches the server as plain digits.
    static func digitsOnly(_ text: String) -> String {
        String(text.filter { $0.isASCII && $0.isNumber })
    }

    /// An anonymous account number is 24 digits.
    static func isCompleteAccountNumber(_ text: String) -> Bool {
        digitsOnly(text).count == 24
    }

    /// The code `POST /api/v1/gdpr/delete/code` e-mails is 6 digits.
    static func isCompleteEmailCode(_ text: String) -> Bool {
        digitsOnly(text).count == 6
    }

    /// Client-side completeness gate for the deletion dialog's code field —
    /// the same rule as the login 2FA step (the server is authoritative): a
    /// 6-digit TOTP, or a hex backup code in 4-character groups, dashes
    /// optional.
    static func isCompleteTwoFactorCode(_ code: String) -> Bool {
        let c = code.trimmingCharacters(in: .whitespaces)
        if c.range(of: #"^\d{6}$"#, options: .regularExpression) != nil { return true }
        return c.range(of: #"^[0-9A-Fa-f]{4}(-?[0-9A-Fa-f]{4})+$"#,
                       options: .regularExpression) != nil
    }
}

/// Body of `DELETE /api/v1/gdpr/delete`.
///
/// Blank values are dropped and nil fields are OMITTED (synthesized
/// `Encodable` skips them), so a password-less account sends `{}` exactly as
/// before, and the new fields only appear when there is something to say.
/// The backend's schema is a non-strict zod object: an older deploy strips
/// keys it does not know rather than rejecting them.
struct DeleteAccountBody: Encodable, Equatable {
    let password: String?
    /// Owner item 85: a 6-digit TOTP or a backup code, sent after the server
    /// answered `two_factor_required`.
    let twoFactorCode: String?
    /// Owner item 97: a fresh Sign in with Apple `authorizationCode`, so the
    /// backend can revoke the app's Apple tokens with the account.
    let appleAuthorizationCode: String?
    /// MR-179: the 24-digit number an anonymous account re-enters (digits only).
    let accountNumber: String?
    /// MR-179: the 6-digit code e-mailed to an SSO account with no 2FA.
    let emailCode: String?
    /// MR-179: a fresh Sign in with Apple identity token (and the raw nonce it
    /// was requested with) for an Apple account that has no e-mail address.
    /// MR-2627 (birdo-web #987): the nonce is the one the server issued
    /// (`DeletionAppleNonce`), and the two travel TOGETHER or not at all: on
    /// #987's token path a token sent without its nonce is refused anyway.
    /// (This is not #989 F3, which is the server's code path; see
    /// DeletionAppleNonce.swift.)
    let appleIdentityToken: String?
    let appleNonce: String?
    /// MR-179 hold fallback (birdo-web #883): `"hold"` asks the server to
    /// delete the account in 24 hours instead, for a user who cannot present
    /// the step-up factor (a lost account number). The password and 2FA code
    /// still ride along where the account has them. Not a secret.
    let stepUpMethod: String?

    init(password: String?,
         twoFactorCode: String? = nil,
         appleAuthorizationCode: String? = nil,
         accountNumber: String? = nil,
         emailCode: String? = nil,
         appleIdentityToken: String? = nil,
         appleNonce: String? = nil,
         stepUpMethod: String? = nil) {
        self.password = Self.nonBlank(password)
        self.twoFactorCode = Self.nonBlank(twoFactorCode)
        self.appleAuthorizationCode = Self.nonBlank(appleAuthorizationCode)
        self.accountNumber = Self.nonBlank(accountNumber.map(AccountDeletion.digitsOnly))
        self.emailCode = Self.nonBlank(emailCode.map(AccountDeletion.digitsOnly))
        // MR-2627: the identity token and its nonce, both or neither.
        let token = Self.nonBlank(appleIdentityToken)
        let nonce = Self.nonBlank(appleNonce)
        let paired = token != nil && nonce != nil
        self.appleIdentityToken = paired ? token : nil
        self.appleNonce = paired ? nonce : nil
        self.stepUpMethod = Self.nonBlank(stepUpMethod)
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// The deletion refusals the app acts on by CODE (owner item 85).
///
/// For an account with two-factor authentication the backend answers
///   * 403 `{"error":"two_factor_required"}` — no code was sent;
///   * 403 `{"error":"two_factor_invalid"}`  — the code was wrong;
/// (and 429 for too many attempts, which the generic mapping already covers).
/// GlobalExceptionFilter puts a thrown exception's `error` on the wire
/// verbatim; `details.code`, `code` and a bare `message` are read too, so the
/// classification survives the backend choosing any of them. Matching is on
/// the exact code, never on prose, so nothing else can be mistaken for it.
enum DeletionRefusal: Error, Equatable, Sendable {
    case twoFactorRequired
    case twoFactorInvalid
    /// MR-179: the deletion step-up (birdo-web deletion-step-up.ts). Nothing
    /// was deleted; the dialog asks for, or says it was wrong, the proof.
    case accountNumberRequired
    case accountNumberInvalid
    case emailCodeRequired
    case emailCodeInvalid
    case appleReauthRequired
    case appleReauthInvalid

    static func classify(status: Int, body: Data) -> DeletionRefusal? {
        // Any 4xx: the contract says 403, but a 401 carrying the same code is
        // the same refusal (the retry after the token refresh reaches here).
        guard (400..<500).contains(status),
              let object = try? JSONSerialization.jsonObject(with: body),
              let json = object as? [String: Any] else { return nil }
        var candidates: [String] = []
        for key in ["error", "code", "message"] {
            if let value = json[key] as? String { candidates.append(value) }
        }
        if let details = json["details"] as? [String: Any],
           let code = details["code"] as? String {
            candidates.append(code)
        }
        for raw in candidates {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "two_factor_required": return .twoFactorRequired
            case "two_factor_invalid": return .twoFactorInvalid
            case "account_number_required": return .accountNumberRequired
            case "account_number_invalid": return .accountNumberInvalid
            case "email_code_required": return .emailCodeRequired
            case "email_code_invalid": return .emailCodeInvalid
            case "apple_reauth_required": return .appleReauthRequired
            case "apple_reauth_invalid": return .appleReauthInvalid
            default: continue
            }
        }
        return nil
    }
}

/// `stepUp` of `GET /api/v1/gdpr/delete/preflight` (MR-179): the server's
/// factor tokens for this account (`password`, `account_number`, `email_code`,
/// `apple_reauth`, `two_factor`) and whether it refuses a deletion without
/// them. Every field optional: an older backend sends none.
struct DeletionStepUp: Decodable, Sendable, Equatable {
    let factors: [String]?
    let enforced: Bool?
    /// MR-179 hold fallback (birdo-web #883): the server takes
    /// `stepUpMethod: "hold"` from this account. Missing reads as false.
    let holdAvailable: Bool?

    var needsAccountNumber: Bool { factors?.contains("account_number") ?? false }
    var needsEmailCode: Bool { factors?.contains("email_code") ?? false }
    var needsAppleReauth: Bool { factors?.contains("apple_reauth") ?? false }
    /// Review of #688, L1: the account has two-factor authentication. The
    /// dialog asks for the code BEFORE the first attempt, so an Apple account
    /// sees Apple's sheet once, last, right before the request.
    var needsTwoFactor: Bool { factors?.contains("two_factor") ?? false }
}

/// `POST /api/v1/gdpr/delete/code` reply: the masked address the code went to.
struct DeletionCodeSent: Decodable, Sendable, Equatable {
    let sentTo: String?
}

/// What a Sign in with Apple re-authentication for an account deletion yields
/// (MR-179): the `authorizationCode` for token revocation, and the identity
/// token plus the RAW nonce that prove a fresh Apple sign-in to the backend
/// (`apple_reauth`). Lives here, Foundation-only, so the test bundle compiles
/// it with its redaction (AppleSignInService.swift is not in that bundle).
/// MR-2627 (birdo-web #987): `nonce` is the one the server issued to this
/// session, sent with ONE deletion request only (`DeletionAppleState`). Nil on
/// the code path (review of #688, M2): Apple's sheet ran with no nonce, and
/// only the `authorizationCode` is sent.
struct DeletionAppleProof: Equatable, Sendable {
    let authorizationCode: String
    let identityToken: String?
    let nonce: String?
}

// MARK: - MR-179 hold fallback (birdo-web #883)

/// An account deletion the server holds for 24 hours: "Delete in 24 hours
/// (I lost my account number)". Nothing is deleted until `applyAfter`; until
/// then the hold can be cancelled (`POST /auth/pending-changes/:id/cancel`).
struct PendingDeletion: Equatable, Sendable {
    let id: String
    let applyAfter: Date
}

/// The hold request's non-2xx answers that are not a refusal of the proof
/// (those stay `DeletionRefusal` / the generic mapping). Nothing was deleted.
enum DeletionHoldRefusal: Error, Equatable, Sendable {
    /// 409 `change_already_pending`: the hold that already waits. Nil when
    /// the body does not name it (the API's exception filter passes only
    /// `details` through): the caller reads `GET /auth/pending-changes`.
    case alreadyPending(PendingDeletion?)
    /// 409 `hold_unavailable`: the hold is switched off, or the request could
    /// not be tied to a signed-in session ("sign in to the app again"). The
    /// server's own sentence says which, if it sent one.
    case unavailable(message: String?)
    /// 429 `too_many_attempts`: past 3 holds a day ("try again tomorrow"), or
    /// the step-up's own limiter. The server's sentence says how long.
    case limited(message: String?)
    /// 503 `step_up_unavailable`: the server could not check. Nothing was filed.
    case notFiled
    /// A 2xx to a hold request that is not a readable hold (review of #616):
    /// the server never deletes at once for a hold, so nothing is assumed,
    /// least of all a deletion. The caller reads the list.
    case unexpectedAnswer
}

/// Review of #616: how a failed `deleteAccount` is handled, decided in ONE
/// place and in a pinned order, so AccountDeletionTests can check it. A hold
/// is matched before the lost-answer check, so a held deletion can never be
/// mistaken for an unknown outcome (which tears the tunnel down).
enum DeletionFailureRoute: Equatable, Sendable {
    /// The proof was asked for or wrong (2FA, the step-up): the dialog asks.
    case refusal(DeletionRefusal)
    /// The server held the deletion instead: show the hold (nil: read the list).
    case held(PendingDeletion?)
    /// The answer was lost: check whether the account still exists.
    case outcomeUnknown
    /// Anything else: the mapped message. Nothing was deleted.
    case failed
}

extension AccountDeletion {
    static func route(_ error: Error) -> DeletionFailureRoute {
        if let refusal = error as? DeletionRefusal { return .refusal(refusal) }
        if let hold = error as? DeletionHoldRefusal {
            if case .alreadyPending(let pending) = hold { return .held(pending) }
            return .held(nil)
        }
        if outcomeIsUnknown(error) { return .outcomeUnknown }
        return .failed
    }
}

/// Review of #688, N1: the deletion dialog's failure sentences
/// (`AuthViewModel.mapDeleteError`). Each says "Nothing was deleted" where that
/// is certain: a 4xx refusal (the server refused before the erasure), a 503
/// (nothing reached it), or a request that provably never left. A 500, 502,
/// 504 or an unreadable answer does not say it: the erasure may have run.
enum DeletionCopy {
    static let incorrectPassword = "Incorrect password. Nothing was deleted."
    static let tooManyAttempts = "Too many attempts. Nothing was deleted. Please wait a moment."
    static let unreachable = "Unable to reach server. Check your connection. Nothing was deleted."
    static let nothingSent = "Account deletion failed. Nothing was deleted. Please try again."

    /// Whether an answer with this status proves nothing was deleted.
    static func nothingWasDeleted(status: Int?) -> Bool {
        guard let status else { return false }
        return (400..<500).contains(status) || status == 503
    }

    /// The generic failure for an answer with this HTTP status (nil: none).
    static func failed(status: Int?) -> String {
        nothingWasDeleted(status: status) ? nothingSent : "Account deletion failed. Please try again."
    }
}

/// The wire rules of the hold, Foundation-only so AccountDeletionTests pins them.
///
/// `stepUp` is polymorphic on `DELETE /api/v1/gdpr/delete` (#883 final): an
/// OBJECT `{ methods, pendingChangeId, applyAfter }` on 202 and on 409
/// `change_already_pending`, an ARRAY of factor names on 401 / 403 / 429 /
/// 503 and on 409 `hold_unavailable`. It is read by status and `error`, never
/// by its shape: only those two answers are ever read for a hold. Everything
/// here reads with `JSONSerialization`, so no shape can throw.
enum DeletionHold {
    static let method = "hold"
    static let accountDeleteAction = "account_delete"

    /// What a 2xx of the deletion route is.
    enum SuccessKind: Equatable, Sendable {
        /// 202 `change_pending`: a hold, NOT a deletion.
        case held(PendingDeletion)
        /// A hold whose `stepUp` cannot be read: never a success, never a deletion.
        case unreadableHold
        /// A completed deletion (any other 2xx, as before).
        case deletion
    }

    /// A 2xx answering a HOLD request: the hold, or nil for anything else.
    /// Never a deletion (review of #616): `{}`, an empty or a non-JSON 200
    /// assumes nothing.
    static func holdAnswer(status: Int, body: Data) -> PendingDeletion? {
        if case .held(let pending) = classifySuccess(status: status, body: body) { return pending }
        return nil
    }

    static func classifySuccess(status: Int, body: Data) -> SuccessKind {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let isHold = status == 202
            || (json?["pending"] as? Bool) == true
            || (json?["code"] as? String) == "change_pending"
        guard isHold else { return .deletion }
        return pending(fromStepUp: json?["stepUp"]).map(SuccessKind.held) ?? .unreadableHold
    }

    /// The hold request's own refusals, by status AND code; nil for anything
    /// else (the proof refusals and the generic mapping keep those).
    static func classifyRefusal(status: Int, body: Data) -> DeletionHoldRefusal? {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        let details = json["details"] as? [String: Any]
        let codes = [json["error"], json["code"], details?["code"]]
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let message = (json["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sentence = (message?.isEmpty == false) ? message : nil
        switch status {
        case 409 where codes.contains("change_already_pending"):
            return .alreadyPending(pending(fromStepUp: json["stepUp"])
                ?? pending(fromStepUp: details?["stepUp"])
                ?? pending(fromStepUp: details))
        case 409 where codes.contains("hold_unavailable"):
            return .unavailable(message: sentence)
        case 429 where codes.contains("too_many_attempts"):
            return .limited(message: sentence)
        case 503 where codes.contains("step_up_unavailable"):
            return .notFiled
        default:
            return nil
        }
    }

    /// The hold in a `stepUp` value: an object with a non-blank id and an
    /// ISO-8601 instant. An array (the refusals' factor list) or anything else is nil.
    static func pending(fromStepUp value: Any?) -> PendingDeletion? {
        guard let object = value as? [String: Any],
              let id = (object["pendingChangeId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty,
              let raw = object["applyAfter"] as? String,
              let at = parseInstant(raw) else { return nil }
        return PendingDeletion(id: id, applyAfter: at)
    }

    /// `GET /auth/pending-changes`: `.some(nil)` when no deletion is on hold,
    /// nil when the body is not the list at all (the caller keeps what it shows).
    static func accountDeletion(inPendingChanges body: Data) -> PendingDeletion?? {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let list = json["pendingChanges"] as? [Any] else { return nil }
        let held = list.compactMap { item -> PendingDeletion? in
            guard let entry = item as? [String: Any],
                  (entry["action"] as? String) == accountDeleteAction,
                  let id = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty,
                  let raw = entry["applyAfter"] as? String,
                  let at = parseInstant(raw) else { return nil }
            return PendingDeletion(id: id, applyAfter: at)
        }
        return .some(held.min { $0.applyAfter < $1.applyAfter })
    }

    /// ISO-8601 with an offset, with or without fractional seconds.
    static func parseInstant(_ raw: String) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }

    /// Review of #616: the server cancels a hold when the app that filed it
    /// signs out, so the user is told before, wherever a sign-out is offered.
    static let signOutCancels = "Stay signed in on this device until then; signing out cancels the deletion."

    /// The sign-out confirmation's line while a deletion is on hold.
    static func signOutWarning(applyAfter: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        "Signing out cancels the deletion of your account that is scheduled for "
            + formatted(applyAfter, timeZone: timeZone, locale: locale) + "."
    }

    private static func formatted(_ date: Date, timeZone: TimeZone, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.timeZone = timeZone
        formatter.locale = locale
        return formatter.string(from: date)
    }

    /// The Profile banner's sentence: `applyAfter` in the device's zone and locale.
    static func bannerText(applyAfter: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        "Your account will be deleted on " + formatted(applyAfter, timeZone: timeZone, locale: locale) + "."
    }
}
