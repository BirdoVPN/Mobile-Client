import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Auth-method tabs on the Login screen. Labels (exact): `Email` |
/// `Anonymous` | `SSO`. Hidden while the 2FA step is active.
/// Anonymous is FIRST and is the default: it is the only way into the app
/// that needs nothing from the user (5.1.1(v) — "the first and easiest
/// option"). It is deliberately NOT the only way in; the guest shell works
/// without tapping it at all, and `AnonymousCreateFailure` covers the case
/// where the server refuses to mint one.
enum AuthTab: String, CaseIterable, Identifiable, Sendable {
    case anonymous
    case email
    case sso

    var id: String { rawValue }

    var title: String {
        switch self {
        case .anonymous: return "Anonymous"
        case .email: return "Email"
        case .sso: return "SSO"
        }
    }
}

/// Authentication state machine: consent gate → login (Email | Anonymous |
/// SSO tabs, shared 2FA step) → home, plus session restore, hydration
/// (`GET /auth/me` + `GET /vpn/stats`), logout and GDPR erasure.
///
/// Routing contract (ContentView):
///   `!hasConsented && !consentDeferred` -> Consent
///   otherwise                           -> the tab shell, signed in OR GUEST
///
/// Sign-in is a SHEET raised at the point of use (`requestSignIn`), never a
/// route that owns the window — see GuestAccess.swift for why (5.1.1(v)).
@MainActor
final class AuthViewModel: ObservableObject {
    // MARK: - Published State

    /// Decided SYNCHRONOUSLY at cold start from stored-token JWT `exp` claims
    /// — routes straight to Home with no network wait. A background
    /// `GET /auth/me` then confirms; ONLY a definitive 401 (after one
    /// auto-refresh attempt) flips this back to false.
    @Published var isLoggedIn = false {
        // MR-3300: a sign-in answers what the last session's end said.
        didSet { if isLoggedIn { signedOutNotice = nil } }
    }
    /// The user accepted the CURRENT disclosure (`ConsentRecord.currentVersion`).
    /// Shown on first launch, and once more after an update that changes the
    /// disclosure (owner item 38).
    @Published var hasConsented = false
    /// The user chose "Not now" on the privacy disclosure. They get the whole
    /// guest shell; consent is asked for again before an account is created or
    /// signed into — the only point at which personal data is processed.
    @Published private(set) var consentDeferred = false
    /// The user accepted an OLDER disclosure and is being shown the current
    /// one (owner item 38). The screen says it changed, so a returning user
    /// does not read it as the app having been reset.
    @Published private(set) var isReconsent = false
    /// The sign-in sheet is up. Raised ONLY by `requestSignIn(_:)`, from an
    /// action that genuinely needs an account.
    @Published var isPresentingSignIn = false
    /// Why the sheet was raised — drives the headline/explanation on it.
    @Published private(set) var signInReason: SignInReason = .generic
    /// True while a Connect tap is minting an anonymous account with no user
    /// input. The sheet renders a progress step instead of the tabbed form, so
    /// the success path never shows a sign-in UI at all.
    @Published private(set) var isAutoProvisioning = false
    /// The Connect (or location) tap that was interrupted by the consent
    /// screen, so accepting consent can hand back to it.
    ///
    /// Consumed in `acceptConsent()`. (An earlier comment here claimed this
    /// happened "synchronously"; it does not -- the hand-back is deferred to
    /// the next main-queue turn so the sheet's Consent -> Login swap can
    /// settle. Being wrong about that is what let the value latch unowned.)
    ///
    /// It is cleared by `requestSignIn` and `dismissSignIn`, so only the tap
    /// that set it can spend it. Without that, swiping the consent sheet away
    /// left it armed and the NEXT consent acceptance -- raised from Profile,
    /// from Settings, from anywhere -- minted an anonymous account nobody asked
    /// for, spent one of three mints per IP per hour, and locked the sheet onto
    /// "save your account number" instead of the login form that was requested.
    private var pendingProvisionReason: SignInReason?
    /// The in-flight anonymous mint, retained so backing out can CANCEL it.
    private var provisioningTask: Task<Void, Never>?
    /// The running email or anonymous sign-in. Backing out of the sheet cancels
    /// it, which ends a sign-in proof-of-work (A-M78) without sending anything.
    private var signInTask: Task<Void, Never>?
    /// HTTP status of the last failed anonymous-account creation, or nil.
    /// Drives whether a "Try again" button is worth offering (a 429 inside the
    /// rate-limit hour is not — see AnonymousCreateFailure).
    @Published private(set) var anonymousCreateFailureStatus: Int?
    /// MR-2220: the last anonymous create was refused for the caller's country.
    /// Asking again changes nothing, so no "Try again".
    private var anonymousCreateRefusedByCountry = false
    /// Single-flight flag for every auth submit (login / 2FA / anonymous /
    /// SSO). Double submits mint duplicate backend Session rows — guard on it.
    @Published var isLoading = false
    /// Login-screen error banner text. Views may set nil to dismiss; switching
    /// tabs or typing a 2FA code clears it automatically.
    @Published var error: String?
    /// MR-3300, MR-3357: the server ended the session, and why if it said
    /// (`SignedOutNotice.sentence`). ContentView shows it in an alert: the
    /// shell stays open to a guest, so no sign-in screen comes up that could
    /// say it.
    @Published private(set) var signedOutNotice: String?
    /// Selected auth-method tab. Switching clears any error.
    @Published var selectedTab: AuthTab = .anonymous {
        didSet {
            if oldValue != selectedTab { error = nil }
        }
    }
    /// True while the 2FA step replaces the tabbed form (header subtitle
    /// becomes "Enter your authenticator code").
    @Published var requiresTwoFactor = false
    /// Bound to the 2FA code field. Accepts a 6-digit TOTP or a hex backup
    /// code (dashes optional); typing clears any error.
    @Published var twoFactorCode = "" {
        didSet {
            if oldValue != twoFactorCode && error != nil { error = nil }
        }
    }
    /// Set after a successful in-app anonymous registration: the server-minted
    /// 24-digit ID. The UI must display it ("save this — it's your only
    /// credential") and call `acknowledgeAnonymousId()` before the router
    /// proceeds to Home. Nil in every other state.
    @Published private(set) var createdAnonymousId: String?
    /// A-L24: the account was minted but its session could not be written to
    /// the keychain (even after one retry). The save-your-ID step shows a note.
    @Published private(set) var createdIdNotStored = false
    /// The number of the last anonymous account, whose sign-in ran out, or
    /// ended while it is not known whether the account did. The sheet offers
    /// it, and nothing makes a new account by itself meanwhile.
    @Published private(set) var keptNumber: String?
    /// "Use another number": the sheet shows the empty field instead.
    @Published var usesAnotherNumber = false
    /// The minted session's tokens, held in memory only while
    /// `createdIdNotStored`; never persisted anywhere but the keychain retry.
    private var unstoredTokens: TokenPairData?
    /// Identity from `GET /auth/me`. Nil until hydration succeeds — login is
    /// never blocked on the profile call, so treat nil as "unknown", not
    /// "logged out". Drives `hasPassword` (delete dialog) and the anonymous
    /// account-number card.
    @Published private(set) var user: UserProfile?
    /// Canonical subscription/plan/bandwidth truth from `GET /vpn/stats`.
    /// Plan gating (multi-hop, port-forward, custom DNS locks) reads this —
    /// never StoreKit.
    @Published private(set) var stats: VpnStats?
    /// Email shown in headers/Profile. Nil for anonymous accounts (show
    /// "Anonymous account" instead — never the synthetic email).
    @Published private(set) var userEmail: String?
    /// Deletion dialog state — separate from the login banner so errors render
    /// inside the dialog.
    @Published private(set) var isDeleting = false
    @Published var deleteError: String?
    /// Owner item 85: the server answered `two_factor_required` — the dialog
    /// shows a code field and the next attempt sends `twoFactorCode`.
    @Published private(set) var deleteRequiresTwoFactor = false
    /// Bound to the deletion dialog's code field (6-digit TOTP or backup
    /// code). Typing clears the error.
    @Published var deleteTwoFactorCode = "" {
        didSet {
            if oldValue != deleteTwoFactorCode && deleteError != nil { deleteError = nil }
        }
    }
    /// MR-179 (owner 2026-11-13): the server asks an anonymous account for its
    /// 24-digit number (the preflight's `account_number`, or a refusal).
    @Published private(set) var deleteRequiresAccountNumber = false
    @Published var deleteAccountNumber = "" {
        didSet {
            if oldValue != deleteAccountNumber && deleteError != nil { deleteError = nil }
        }
    }
    /// MR-179: the server asks an SSO account for the code it e-mails. The
    /// user taps "Email me a code" (`sendDeletionCode`) and types it.
    @Published private(set) var deleteRequiresEmailCode = false
    /// MR-179: the server refuses a deletion without the step-up (preflight
    /// `enforced`, or a `*_required` refusal). Until then the factor is OPTIONAL:
    /// a user whose code e-mail fails can still delete, as before.
    private var deleteStepUpEnforced = false
    @Published var deleteEmailCode = "" {
        didSet {
            if oldValue != deleteEmailCode && deleteError != nil { deleteError = nil }
        }
    }
    /// The masked address the code went to, once sent (empty string: sent, address unknown).
    @Published private(set) var deleteEmailCodeSentTo: String?
    @Published private(set) var isSendingDeleteCode = false
    /// MR-179 hold fallback (birdo-web #883): the account's deletion on hold,
    /// from the hold request (202 / 409) or `GET /auth/pending-changes` (read
    /// when Profile opens, when the app becomes active and before a sign-out
    /// confirmation decides what to say). The account is NOT deleted: Profile
    /// shows when it will be, with Cancel. Nil for none.
    var pendingDeletion: PendingDeletion? { heldDeletion.pending }
    /// The hold and whether THIS session filed it (its own 202), which decides
    /// what signing out of this app does to it (`HeldDeletionRecord`). The
    /// filed id is kept in the keychain with the session, so a cold start
    /// still knows (`KeychainService.heldDeletionFiledHereId`).
    @Published private(set) var heldDeletion = HeldDeletionRecord()
    @Published private(set) var isCancellingPendingDeletion = false
    /// MR-2389: a list read has answered in this session, so "no hold" is
    /// known rather than assumed (`HeldDeletionController.listAnswered`). The
    /// deletion dialog's hold step says "signing out cancels the deletion"
    /// only then.
    @Published private(set) var heldDeletionListAnswered = false
    /// A cancel that failed, shown on the banner. Never a deletion error.
    @Published private(set) var pendingDeletionError: String?
    /// One-shot: a hold request was answered with a hold. ProfileView closes
    /// the deletion dialog and acknowledges it (`acknowledgeDeletionHold`).
    @Published private(set) var deletionHoldFiled = false
    /// Why the last "Delete in 24 hours" did nothing, shown under its button
    /// (a wrong password or 2FA code stays on its own field, as for a deletion).
    @Published private(set) var deleteHoldError: String?
    private var pendingDeletionTask: Task<Void, Never>?

    /// MR-179: "Delete in 24 hours" is offered only when the preflight says
    /// `holdAvailable: true`. Loading, failed or an older backend: not offered.
    var offersDeletionHold: Bool { deletionPreflight?.stepUp?.holdAvailable == true }

    /// The hold's button names the lost account number for an account that has one.
    var deletionHoldIsForLostNumber: Bool {
        isAnonymousAccount || deletionPreflight?.stepUp?.needsAccountNumber == true
    }
    /// Owner item 97: a non-error note for the deletion dialog — set when the
    /// Sign in with Apple re-authentication was cancelled or failed, and the
    /// next tap deletes without it.
    @Published private(set) var deleteNotice: String?
    /// Owner item 97 / MR-179 / MR-2627: the Apple step of the deletion. Not
    /// run; a fresh proof (Apple's code, identity token and the SERVER's nonce)
    /// for the NEXT request only, since that request spends the nonce whatever
    /// the answer; or declined (cancelled or failed: offered once, never in a
    /// loop). `DeletionAppleState`.
    private var deletionApple = DeletionAppleState()

    /// Owner item 97: deletion re-authenticates with Sign in with Apple first
    /// when the app knows the account is Apple-linked (`AccountDeletion`).
    var offersAppleReauthForDeletion: Bool {
        AccountDeletion.offersAppleReauth(signedInWithAppleOnThisDevice: keychain.signedInWithApple,
                                          accountEmail: user?.email)
    }
    /// Store subscriptions the server reported as STILL BILLING after a
    /// successful deletion (audit 2026-09-29, A-8 / C-9). Deleting a Birdo
    /// account cannot cancel an App Store or Google Play subscription, so the
    /// shell shows these and says where to cancel. Cleared when dismissed.
    @Published var storeSubscriptionsStillBilling: [StoreSubscriptionStillBilling] = []

    /// The alert about them, as ContentView asks for it. It waits behind the
    /// sign-in sheet and comes once that is gone.
    var showsStoreBillingNotice: Bool {
        StoreBillingNotice.isShown(waiting: !storeSubscriptionsStillBilling.isEmpty,
                                   sheetAskedFor: isPresentingSignIn, sheetOnScreen: signInSheetOnScreen)
    }

    /// The sign-in sheet is on the screen: longer than `isPresentingSignIn`,
    /// which ends when it starts to close.
    @Published private(set) var signInSheetOnScreen = false

    func signInSheetAppeared() { signInSheetOnScreen = true }
    func signInSheetGone() { signInSheetOnScreen = false }

    /// The notice for `storeSubscriptionsStillBilling`.
    var storeBillingNoticeMessage: String {
        var stores: [String] = []
        if storeSubscriptionsStillBilling.contains(where: { $0.isAppStore }) {
            stores.append("the App Store")
        }
        if storeSubscriptionsStillBilling.contains(where: { $0.isGooglePlay }) {
            stores.append("Google Play")
        }
        if stores.isEmpty { stores.append("an app store") }
        return "Your Birdo account has been deleted, but a subscription is still being billed by "
            + stores.joined(separator: " and ")
            + ". Only the store can cancel it. Cancel it there to stop further charges."
    }

    /// The deletion preflight (second-pass #9): fetched when the deletion
    /// dialog opens, so the dialog can name the store subscriptions that will
    /// keep billing BEFORE the user confirms. Nil while loading and after a
    /// failure; the dialog then shows its static warning, and deletion never
    /// waits on it.
    @Published private(set) var deletionPreflight: DeletionPreflight?
    private var deletionPreflightTask: Task<Void, Never>?

    /// The named-store warning for the deletion dialog, or nil when there is
    /// nothing named (the static warning is shown instead).
    var deletionPreflightStoreWarning: String? {
        guard let subs = deletionPreflight?.stillBilling, !subs.isEmpty else { return nil }
        var stores: [String] = []
        if subs.contains(where: { $0.isAppStore }) {
            stores.append("the App Store")
        }
        if subs.contains(where: { $0.isGooglePlay }) {
            stores.append("Google Play")
        }
        if stores.isEmpty { stores.append("an app store") }
        return "This account has a subscription that deleting it will not cancel, billed by "
            + stores.joined(separator: " and ")
            + ". Cancel it there first, or the store will keep charging you."
    }

    /// Ask the server what a deletion would leave billing. Best effort: any
    /// failure leaves `deletionPreflight` nil.
    func loadDeletionPreflight() {
        deletionPreflightTask?.cancel()
        deletionPreflight = nil
        deletionPreflightTask = Task { [weak self] in
            guard let self else { return }
            let result = try? await self.api.deletionPreflight()
            guard !Task.isCancelled else { return }
            self.deletionPreflight = result
            // MR-179: ask for what the account will be asked for BEFORE the
            // first attempt. An older backend sends no `stepUp`: nothing new.
            if result?.stepUp?.enforced == true { self.deleteStepUpEnforced = true }
            if result?.stepUp?.needsAccountNumber == true { self.deleteRequiresAccountNumber = true }
            if result?.stepUp?.needsEmailCode == true { self.deleteRequiresEmailCode = true }
            // Review of #688, L1: ask for the 2FA code up front, so the first
            // tap carries it and Apple's sheet comes last, once.
            if result?.stepUp?.needsTwoFactor == true { self.deleteRequiresTwoFactor = true }
        }
    }

    /// MR-179: e-mail the deletion code to an SSO account. Shows where it
    /// went; a 429 (3 an hour) or 503 shows the mapped copy.
    func sendDeletionCode() {
        guard !isSendingDeleteCode, !isDeleting else { return }
        isSendingDeleteCode = true
        deleteError = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let sent = try await api.sendDeletionCode()
                deleteEmailCodeSentTo = sent.sentTo ?? ""
            } catch {
                deleteError = Self.mapDeleteError(error)
            }
            isSendingDeleteCode = false
        }
    }

    /// MR-179 hold fallback (birdo-web #883): "Delete in 24 hours (I lost my
    /// account number)". The password and 2FA code are still sent where the
    /// account has them, as for `deleteAccount`.
    ///
    /// A hold is NOT a deletion, and nothing a hold request answers is taken
    /// for one (review of #616): no tunnel teardown, no sign-out, no keychain
    /// wipe. The dialog closes and Profile shows when the account will be
    /// deleted, with Cancel.
    func requestDeletionHold(password: String?) {
        guard !isDeleting else { return }
        var twoFactorCode: String?
        if deleteRequiresTwoFactor {
            guard AccountDeletion.isCompleteTwoFactorCode(deleteTwoFactorCode) else {
                deleteError = "Enter the 6-digit code from your authenticator app, or a backup code."
                return
            }
            twoFactorCode = deleteTwoFactorCode.trimmingCharacters(in: .whitespaces)
        }
        let session = beginDeletion()
        deleteError = nil
        deleteHoldError = nil
        Task { [weak self, twoFactorCode] in
            guard let self else { return }
            defer { self.endDeletion(session) }
            do {
                // A 202 was filed by this session; a 409 names one filed
                // earlier, maybe on the website or another device.
                let answer = try await session.answer {
                    try await self.api.requestDeletionHold(password: password, twoFactorCode: twoFactorCode,
                                                           begunIn: session)
                }
                showDeletionHold(answer.pending, filedHere: answer.filedHere)
            } catch is DeletionSessionOver {
                // Whatever the answer was, it is not for the session that is
                // here now.
                sayNothingWasDeleted(in: session)
            } catch let refusal as DeletionRefusal {
                // Nothing was deleted. The 2FA prompt works as for a deletion.
                switch refusal {
                case .twoFactorRequired:
                    deleteRequiresTwoFactor = true
                    deleteError = twoFactorCode == nil
                        ? nil
                        : "Enter the 6-digit code from your authenticator app, or a backup code."
                case .twoFactorInvalid:
                    deleteRequiresTwoFactor = true
                    deleteError = "That code is not valid. Check it and try again."
                default:
                    deleteHoldError = Self.holdFailedMessage
                }
            } catch DeletionHoldRefusal.alreadyPending, DeletionHoldRefusal.unexpectedAnswer {
                // A hold may exist but the answer did not name it: read the list.
                await reloadPendingDeletion()
                guard session.isCurrent else { return }
                if let pending = pendingDeletion {
                    // A list read never says which session filed it.
                    showDeletionHold(pending, filedHere: false)
                } else {
                    deleteHoldError = Self.holdFailedMessage
                }
            } catch DeletionHoldRefusal.unavailable(let message) {
                // Switched off, or no session to tie it to: the server says which.
                deleteHoldError = message ?? "A delayed deletion is not available. Nothing was deleted."
            } catch DeletionHoldRefusal.limited(let message) {
                // Past 3 holds a day: "try again tomorrow", in the server's words.
                deleteHoldError = message ?? "Too many attempts. Please try again later."
            } catch DeletionHoldRefusal.notFiled {
                deleteHoldError = Self.holdFailedMessage
            } catch is DeletionHoldPasswordRefusal {
                // The handler's own 401: the password check answered (as for
                // `deleteAccount`). Nothing was filed.
                deleteError = "Incorrect password"
            } catch APIError.unauthorized {
                // Review of #695, L2 (MR-2679): only a refused renewal, or the
                // guard again after one, is left as `.unauthorized` here (the
                // hook names the password check). The session has ended, and
                // no password was checked: sign in again, as on the deletion
                // path. Not `logoutIfUnauthorized`: signing out from inside
                // this dialog would wipe an anonymous account's number without
                // the sign-out confirmation's "save your number" warning.
                // After a deletion that may have gone through it does sign out,
                // and keeps the number.
                if signsOutInDoubt(session) { return }
                deleteHoldError = DeletionStepUpFailure.sessionEnded.userMessage
            } catch {
                // Not `logoutIfUnauthorized`: a 401 here is the password check
                // answering (as for `deleteAccount`), not the session dying.
                if Self.httpStatus(of: error) == 401 {
                    deleteError = "Incorrect password"
                } else {
                    deleteHoldError = DeletionCopy.said(Self.mapHoldError(error), mayBeErased: session.mayBeErased)
                    // The answer may have been lost on the way: the banner tells.
                    await reloadPendingDeletion()
                }
            }
        }
    }

    /// A filed hold: the banner carries it; the dialog closes (`deletionHoldFiled`).
    /// `filedHere` only for this session's own 202 (MR-179 hold origin): a 409
    /// or a list read names a hold that may come from the website or another
    /// device, which this app's sign-out may not cancel.
    private func showDeletionHold(_ pending: PendingDeletion, filedHere: Bool) {
        // Review of #632 (L2, Android #623): an answer naming a hold this
        // session already cancelled is late, not a new hold. The list
        // decides; nothing is claimed and the dialog stays as it is.
        guard heldDeletions.show(filedHere ? .filed(pending) : .alreadyPending(pending)) else {
            refreshPendingDeletion()
            return
        }
        pendingDeletionError = nil
        deleteError = nil
        deleteHoldError = nil
        deletionHoldFiled = true
    }

    /// ProfileView closed the dialog for a filed hold.
    func acknowledgeDeletionHold() {
        deletionHoldFiled = false
    }

    /// MR-179 (hold origin): every read, write and cancel of the held deletion
    /// goes through `HeldDeletionController` (read ordering, the single cancel
    /// in flight, the keychain copy of the id this session filed).
    /// `heldDeletion` and `isCancellingPendingDeletion` mirror it for the views.
    /// Built first thing in `init` (`makeHeldDeletions`), never nil after.
    private var heldDeletions: HeldDeletionController!

    private func makeHeldDeletions() -> HeldDeletionController {
        let api = self.api
        let controller = HeldDeletionController(
            server: HeldDeletionController.Server(
                list: { try await api.pendingDeletion() },
                cancel: { id in try await api.cancelPendingChange(id: id) },
                // MR-2589 (owner 2026-11-24, "never refresh at sign-out"): the
                // Sign Out flow's read and cancel-first go once, with the
                // access token on file read here (before the wipe), never
                // through a refresh.
                listForSignOut: { try await api.pendingDeletionForSignOut(bearer: api.storedAccessToken) },
                cancelForSignOut: { id in
                    try await api.cancelPendingChangeForSignOut(id: id, bearer: api.storedAccessToken)
                }),
            store: keychain,
            endsSession: { [weak self] error in self?.logoutIfUnauthorized(error) ?? false },
            isSignedIn: { [weak self] in self?.isLoggedIn ?? false })
        controller.onChange = { [weak self, weak controller] in
            guard let self, let controller else { return }
            if heldDeletion != controller.record { heldDeletion = controller.record }
            if isCancellingPendingDeletion != controller.isCancelling {
                isCancellingPendingDeletion = controller.isCancelling
            }
            if heldDeletionListAnswered != controller.listAnswered {
                heldDeletionListAnswered = controller.listAnswered
            }
        }
        return controller
    }

    /// MR-179: re-read the deletion on hold. Called when Profile opens, when
    /// the app becomes active and after a number rotation. A hold the server
    /// cancelled by itself (sign-out elsewhere, number rotation, a password or
    /// 2FA change) or swept simply leaves the list: no error. A failure keeps
    /// what is shown; a definitive 401 is the ordinary sign-out, never taken
    /// for a deletion. Skipped while a cancel is in flight, whose own answer
    /// decides. An answer older than one already applied is dropped.
    func refreshPendingDeletion() {
        guard isLoggedIn, !isCancellingPendingDeletion else { return }
        pendingDeletionTask?.cancel()
        pendingDeletionTask = Task { [weak self] in
            await self?.reloadPendingDeletion()
        }
    }

    /// True when what is known is at least as fresh as the server's answer.
    @discardableResult
    private func reloadPendingDeletion() async -> Bool {
        await heldDeletions.read()
    }

    /// MR-179 (hold origin): the list read a sign-out confirmation waits for
    /// (`SignOutHold.check`, and the read after `prepareSignOut`'s
    /// cancel-first). True when the server answered. MR-2589 (owner
    /// 2026-11-24, "never refresh at sign-out"): sent once, never through a
    /// refresh, and not sent without a usable access token, which reads as
    /// "could not check".
    func readHeldDeletionForSignOut() async -> Bool {
        await heldDeletions.read(forSignOut: true)
    }

    /// The ordinary read, awaited (a 401 may refresh), after "Cancel deletion"
    /// in a sign-out confirmation: the user stays signed in for that, as on
    /// Desktop #475 (`cancelHeldDeletion(hold.id)` and its re-read).
    func readHeldDeletion() async -> Bool {
        await reloadPendingDeletion()
    }

    /// MR-179: cancel the deletion on hold (the Profile banner), then read the
    /// list again. A 404 means it is already gone (cancelled elsewhere, or
    /// applied). Once the cancel went through, a list read still in flight is
    /// dropped, so it cannot bring the hold back.
    func cancelPendingDeletion() {
        guard let pending = pendingDeletion, !isCancellingPendingDeletion else { return }
        Task { [weak self] in
            guard let self else { return }
            switch await cancelHeldDeletion(id: pending.id) {
            case .cancelled, .alreadyGone:
                refreshPendingDeletion()
            case .failed, .sessionEnded:
                break
            }
        }
    }

    /// The same cancel, awaited: the sign-out confirmations' "Cancel deletion"
    /// and, `forSignOut`, the cancel a sign-out makes first for a hold filed
    /// here (`SignOutHold.prepareSignOut`). One at a time: a second call for
    /// the same id waits for the first. Only `.cancelled` / `.alreadyGone` are
    /// the server's word that the hold is gone. The caller reads the list again.
    /// Capped at `HeldDeletionController.cancelCap` (MR-2389 R2).
    ///
    /// MR-2389 (R3): a list read already in flight is left alone until the
    /// cancel SUCCEEDS. If the cancel fails, that read's answer still stands
    /// (as Android #623); once it succeeds, the read is stale and dropped.
    ///
    /// MR-2589 (owner 2026-11-24, "never refresh at sign-out"): `forSignOut`
    /// sends it once, never through a refresh, and not without a usable
    /// access token (then it failed, and the sign-out stops). "Cancel
    /// deletion" keeps the ordinary path: the user stays signed in for it.
    func cancelHeldDeletion(id: String, forSignOut: Bool = false) async -> HeldDeletionCancelOutcome {
        pendingDeletionError = nil
        let outcome = await heldDeletions.cancel(id: id, forSignOut: forSignOut)
        switch outcome {
        case .cancelled, .alreadyGone:
            pendingDeletionTask?.cancel()
        case .failed(let message):
            pendingDeletionError = message
        case .sessionEnded:
            break
        }
        return outcome
    }

    private static let holdFailedMessage = "Nothing was deleted. Please try again."

    /// The hold's failures: like `mapDeleteError`, but a 5xx or an unknown
    /// failure says plainly that nothing was deleted.
    private static func mapHoldError(_ error: Error) -> String {
        if let status = httpStatus(of: error), status >= 500 { return holdFailedMessage }
        let mapped = mapDeleteError(error)
        let generic = mapped == DeletionCopy.failed(status: nil) || mapped == DeletionCopy.nothingSent
        return generic ? holdFailedMessage : mapped
    }

    /// App-shell reset hook, fired at the END of every local sign-out
    /// (`completeLocalLogout`). The shell wires this to reset sibling
    /// view-models (notably VpnViewModel: plan/servers/subscription caches) so a
    /// second user on the device never inherits the previous account's state
    /// (finding #490 — the VpnViewModel reset itself is owned there; this is the
    /// signal that drives it). Idempotent; may be nil before the shell wires it.
    var onLogout: (() -> Void)?

    /// Somebody has signed in, and a VPN of an earlier sign-in may still run.
    /// ContentView hands it to VpnViewModel, before the new session is used.
    /// - Parameter keepsVPN: that VPN belongs to the same account.
    var onSignedIn: ((_ keepsVPN: Bool) -> Void)?

    // MARK: - Derived State

    /// No account on this device. The app is fully usable in this state —
    /// settings, VPN settings, the policies, the about card and the location
    /// list — and only account-bound actions raise the sign-in sheet.
    var isGuest: Bool { !isLoggedIn }

    /// True for anonymous accounts (profile-derived; falls back to the stored
    /// anonymous ID before hydration lands, while signed in only).
    var isAnonymousAccount: Bool {
        AnonymousAccountDisplay.isAnonymous(profile: profileIdentity,
                                            signedIn: isLoggedIn,
                                            email: userEmail,
                                            storedNumber: keychain.anonymousId)
    }

    /// The 24-digit account number to show on the Profile identity card.
    /// Never a stored number while signed out or for an account the profile
    /// says is not anonymous (#485 review, `AnonymousAccountDisplay`).
    var anonymousAccountNumber: String? {
        AnonymousAccountDisplay.number(profile: profileIdentity,
                                       signedIn: isLoggedIn,
                                       storedNumber: keychain.anonymousId)
    }

    private var profileIdentity: AccountIdentity.Resolved? {
        user.map { AccountIdentity.Resolved(isAnonymous: $0.isAnonymous,
                                            accountNumber: $0.anonymousAccountNumber) }
    }

    /// Uppercase plan id ("RECON" | "OPERATIVE" | "SOVEREIGN"); RECON until
    /// stats load — plan gating fails closed to the free tier.
    var planId: String { stats?.plan.uppercased() ?? "RECON" }

    /// Client-side completeness gate for the Verify button (server is
    /// authoritative): 6-digit TOTP, or hex backup code in 4-char groups
    /// (dashes optional — legacy 8-hex and current 16-hex both match).
    var isTwoFactorCodeComplete: Bool {
        Self.isCompleteTwoFactorCode(twoFactorCode)
    }

    // MARK: - Private

    private let api: APIClient
    private let keychain: KeychainService

    /// 2FA challenge token — ViewModel state ONLY, never the keychain. The
    /// backend consumes it on a SUCCESSFUL verify; a wrong code leaves it
    /// valid, so the same token is retried until the challenge expires.
    private var challengeToken: String?
    /// Which flow triggered the pending 2FA step (decides keychain handling
    /// after the verify completes). Email only — the password is NEVER
    /// retained past the first login response.
    private var pendingEmail: String?
    private var pendingAnonymousId: String?
    private var pendingContext: AuthContext = .emailLogin
    /// Sliding-window local rate limit: timestamps of FAILED email logins.
    /// 5 failures within 60 s block further submits.
    private var failedEmailAttempts: [Date] = []
    /// A signed-in cold start that landed on the consent screen: hydration
    /// waits for the user to leave it (owner item 41).
    private var hydrationAwaitsConsentScreen = false

    private enum AuthContext {
        case emailLogin
        case anonymousLogin
        case anonymousCreate
        case sso
        /// Sign in with Apple — told apart from the web SSO providers because
        /// account deletion re-authenticates with Apple (owner item 97).
        case apple
    }

    // MARK: - Init / Session Restore

    init(api: APIClient = .shared, keychain: KeychainService = .shared) {
        self.api = api
        self.keychain = keychain
        // MR-179 (hold origin): every other stored property has its default,
        // so the controller's closures may capture self (weakly) from here.
        heldDeletions = makeHeldDeletions()

        // MR-703 / MR-1742: delete the legacy BirdoPQ keypair item BEFORE the
        // migration below, which would otherwise re-write it into the host
        // group on every launch (`HostKeychainItem.allCases`). Idempotent.
        BirdoPQManager.shared.purgeLegacyKeypair()

        // MR-1729: move the app's own items (tokens, ids) out of the group the
        // PacketTunnel extension can read, before anything below reads them.
        // Lossless and idempotent: whatever cannot move now stays readable
        // where it is and moves on a later launch.
        keychain.migrateHostOnlyItems()

        // MR-1726: a fresh install signs out the session a previous install
        // left in the keychain and discards its device identity, BEFORE
        // anything reads either — the token check below then finds no session.
        // This is the first keychain reader, and the scene creates it after
        // launch — never during iOS prewarming, which stops short of
        // UIApplicationMain and is when neither UserDefaults nor the keychain
        // may read back yet.
        let install = InstallIdentity.checkOnLaunch(defaults: .standard,
                                                    store: keychain,
                                                    proof: .ofThisApp(),
                                                    protectedDataAvailable: Self.protectedDataAvailable,
                                                    mintDeviceId: InstallIdentity.mintDeviceId)
        if install == .discardedPreviousInstall {
            // The rest of a sign-out (completeLocalLogout): the previous
            // install's BirdoPQ client key and any heartbeat credentials a
            // surviving VPN profile still carries.
            BirdoPQManager.shared.resetPersistedKeypair()
            VPNManager.shared.scrubHeartbeatCredentials()
        }

        // MR-1041: a web sign-in that was cut off when the app was killed left
        // its one-time secret in the settings. No sign-in can be open yet.
        if Self.protectedDataAvailable { PendingSignIn.clear() }

        // Owner item 38: consent is VERSIONED. An acceptance of an older
        // disclosure does not count, so its user sees the current one once.
        let defaults = UserDefaults.standard
        let storedConsent = ConsentRecord.hasAcceptedCurrent(in: defaults)
        let storedDeferral = ConsentRecord.isDeferred(in: defaults)
        // Cold-start routing from local tokens only: logged in iff either
        // stored JWT is unexpired. Unparseable = expired (fail-safe). Never on
        // a previous install's session that a failed clean-up left behind.
        // #671 review (MR-2580): nor on a refresh token a rotation spent and
        // could not replace (`SessionTokenVault`): it is never presented, and
        // the session is signed out here, locally, with no request.
        let sessionLive = !install.storedSessionUnusable
            && !keychain.storedRefreshTokenIsSpent
            && (Self.isTokenLive(keychain.accessToken) || Self.isTokenLive(keychain.refreshToken))
        // A signed-in session is no longer grandfathered into consent: it
        // used to set `gdpr_consented` here, which made a signed-in user
        // immune to any change of the disclosure — exactly the users who must
        // see a rewritten one.
        hasConsented = storedConsent
        consentDeferred = storedDeferral
        isReconsent = !storedConsent && ConsentRecord.acceptedVersion(in: defaults) > 0
        if sessionLive {
            isLoggedIn = true
            userEmail = keychain.userEmail
            // MR-179 (hold origin): the hold this session filed, if any. Shown
            // as filed here only once a list read names the same hold.
            heldDeletions.restore()
            if RootRoute.decide(hasConsented: storedConsent, consentDeferred: storedDeferral) == .shell {
                Task { [weak self] in
                    await self?.hydrateOnColdStart()
                }
            } else {
                // Owner item 41: the consent screen is up (a signed-in user
                // being re-asked, item 38), and it makes no request. GET
                // /auth/me and /vpn/stats wait until they leave it.
                hydrationAwaitsConsentScreen = true
            }
        } else if install.storedSessionUnusable {
            // A previous install's session that a failed clean-up left behind.
            // A local sign-out's wipe, the account number included, and the
            // kept one, which is that install's too.
            LocalSignOut.wipe(keychain)
            keychain.clearKeptNumber()
        } else {
            endStoredSignIn()
        }
    }

    /// The sign-in this start has found is over. Its tokens go, with what was
    /// stored beside them. Two things stay:
    /// - what a VPN needs that runs on. iOS reads its keys whenever it dials
    ///   it again. `VpnViewModel` removes them once the VPN is off.
    /// - the account number, when the sign-in ran out by itself. It is the only
    ///   way back into an account without an e-mail address, and the sheet
    ///   offers it (`keptNumber`), at every start until somebody signs in.
    private func endStoredSignIn() {
        let access = keychain.hostLookup(.accessToken)
        let refresh = keychain.hostLookup(.refreshToken)
        switch StoredSignIn.of(access: access, refresh: refresh,
                               refreshIsSpent: keychain.storedRefreshTokenIsSpent, now: Date()) {
        case .live, .unreadable: return
        case .nothing:
            keptNumber = KeptNumber.keep(in: keychain)
            return
        case .ranOut: break
        case .ended: keychain.clearAnonymousId()
        }
        keptNumber = KeptNumber.keep(in: keychain)
        // Whose VPN it is, before the tokens that say it are gone.
        LeftVPN.keep(ownerOf: [refresh, access].map { $0.data.flatMap { String(data: $0, encoding: .utf8) } },
                     in: .standard)
        keychain.clearSignIn()
    }

    private func storedSignIn(at moment: Date = Date()) -> StoredSignIn {
        StoredSignIn.of(access: keychain.hostLookup(.accessToken), refresh: keychain.hostLookup(.refreshToken),
                        refreshIsSpent: keychain.storedRefreshTokenIsSpent, now: moment)
    }

    /// False before the first unlock after a boot (iOS only). The host app has
    /// no background modes, so a user launch always sees true; the check is
    /// there so an absent sentinel is never read as "fresh install" when the
    /// data simply could not be read.
    private static var protectedDataAvailable: Bool {
        #if os(iOS)
        UIApplication.shared.isProtectedDataAvailable
        #else
        true
        #endif
    }

    // MARK: - Consent

    func acceptConsent() {
        // Persisted FIRST: the flag, THIS version (owner item 38) and the
        // epoch-millis timestamp Android also keeps. Anything the published
        // flip below sets off reads the stored record (the item 41 network
        // gate does), so it must already say "accepted".
        ConsentRecord.recordAcceptance(in: UserDefaults.standard)
        hasConsented = true
        consentDeferred = false
        isReconsent = false
        // Hand back to the tap that was interrupted. Deferred so the sheet's
        // ConsentView -> LoginView swap settles before provisioning re-enters
        // and flips it to the progress step.
        if let resumed = pendingProvisionReason {
            pendingProvisionReason = nil
            DispatchQueue.main.async { [weak self] in
                self?.provisionAnonymously(reason: resumed)
            }
        }
        resumeHydrationAfterConsentScreen()
    }

    /// Cold-start hydration held back while the consent screen was up (owner
    /// item 41). Runs once, whichever way the user leaves it.
    private func resumeHydrationAfterConsentScreen() {
        guard hydrationAwaitsConsentScreen else { return }
        hydrationAwaitsConsentScreen = false
        guard isLoggedIn else { return }
        Task { [weak self] in
            await self?.hydrateOnColdStart()
        }
    }

    /// "Not now" on the privacy disclosure.
    ///
    /// This REPLACES the old `declineConsent()`, which set the flag false and
    /// left the user stuck on the Consent screen forever ("iOS cannot
    /// self-exit") — a dead end, and part of the same launch wall 5.1.1(v)
    /// names. Deferring drops the user into the guest shell instead: no
    /// account, no personal data processed, and consent asked for again on the
    /// sign-in sheet before either happens.
    func deferConsent() {
        hasConsented = false
        consentDeferred = true
        isReconsent = false
        ConsentRecord.recordDeferral(in: UserDefaults.standard)
        // A signed-in user who defers the re-consent keeps their session
        // (signing them out over "Not now" would be a trap of its own), so
        // the held-back hydration runs now.
        resumeHydrationAfterConsentScreen()
    }

    // MARK: - Sign-in sheet (point of use, never a launch wall)

    /// Raise the sign-in sheet for an action that genuinely needs an account.
    /// No-op when already signed in — callers must not have asked.
    /// - Parameter keepingContinuation: preserve `pendingProvisionReason`.
    ///   Only the consent detour in `provisionAnonymously` passes true; every
    ///   ordinary caller must clear it, so a continuation can never be spent by
    ///   a sign-in the user raised for some other reason.
    ///
    ///   It is a parameter rather than a matter of call ORDER because order was
    ///   already got wrong once: the arm was written before the call and this
    ///   method cleared it on the next line, so the two guards — added in
    ///   different rounds, each correct alone — silently cancelled out.
    /// - Parameter notice: the sentence the sheet opens with (MR-3300: why the
    ///   server ended the last session). One not shown yet is shown here.
    func requestSignIn(_ reason: SignInReason = .generic,
                       keepingContinuation: Bool = false,
                       saying notice: String? = nil) {
        guard !isLoggedIn else { return }
        signInReason = reason
        usesAnotherNumber = false
        if let keptNumber {
            KeptNumber.put(keptNumber, in: keychain)
            selectedTab = .anonymous
        }
        error = notice ?? signedOutNotice ?? (keptNumber == nil ? nil : SignedOutNotice.expired)
        signedOutNotice = nil
        anonymousCreateFailureStatus = nil
        isAutoProvisioning = false
        if !keepingContinuation { pendingProvisionReason = nil }
        isPresentingSignIn = true
    }

    /// Connect with no account and no typing (App Store guideline 5.1.1(v)).
    ///
    /// macOS 1.4.23 was rejected because tapping Connect opened the sign-in
    /// sheet: "the app requires users to register before accessing non
    /// account-based features (connect to VPN)". 5.1.1 prohibits requiring a
    /// user to ENTER PERSONAL INFORMATION. An anonymous account satisfies that
    /// literally -- it is a server-minted 24-digit number, there is no email,
    /// no password and no form -- so the fix is to mint one on the tap instead
    /// of asking for credentials.
    ///
    /// The sheet is still presented, for one reason: the minted ID is the
    /// account's ONLY credential and is displayed exactly once, and that step
    /// (with its dismissal guard) already lives there. Minting silently with
    /// nothing shown would hand the user an account they can never recover
    /// after a reinstall -- trading Apple's objection for a worse one of ours.
    ///
    /// Two deliberate fall-backs to the ordinary sheet:
    ///   * no consent yet -- creating an account for someone who deferred the
    ///     GDPR consent is not ours to do, so ask first;
    ///   * creation failed -- `isAutoProvisioning` clears, the tabbed form
    ///     appears carrying `AnonymousCreateFailure`'s copy, and the user can
    ///     retry or pick another method. The wall only ever appears when the
    ///     no-input path could not be delivered.
    /// Deliberately does NOT dial the tunnel afterwards.
    ///
    /// Auto-connecting was attempted twice and was wrong twice. Both attempts
    /// hung a reactive trigger on state that does not behave as assumed: a
    /// guest has no authenticated server list at all, so firing on the login
    /// flip called connect() against a nil selection ("Select a server
    /// first"), and firing on the selection instead went SILENT whenever the
    /// post-login fetch failed or returned nothing usable -- no tunnel, no
    /// error, nothing -- while leaving the intent latched to dial later from a
    /// pull-to-refresh the user never connected to a Connect tap.
    ///
    /// Guideline 5.1.1(v) requires that connecting not demand registration. It
    /// does not require the app to connect on the user's behalf. The extra tap
    /// costs the user one gesture, after a screen that already asks them to
    /// save a recovery number; the reactive trigger cost three review rounds
    /// and was never once correct. Removing it deletes that whole class.
    ///
    /// - Parameter reason: what the user was trying to do. Drives the sheet
    ///   copy if the mint FAILS and the ordinary form has to come back;
    ///   hardcoding `.connect` told a user who tapped a location row
    ///   "Sign in to connect", which is both wrong and the rejected sentence.
    func provisionAnonymously(reason: SignInReason = .connect) {
        guard !isLoggedIn else { return }
        // An un-acknowledged ID is still on screen. Minting again would show
        // account A's number while account B's tokens land in the keychain --
        // the user saves a credential for an account they no longer hold, and
        // account A is orphaned forever.
        guard createdAnonymousId == nil else {
            isPresentingSignIn = true
            return
        }
        // Already minting. Re-present rather than returning silently: the
        // second tap of a double-tap must not look like a dead button.
        guard !isLoading else {
            isPresentingSignIn = true
            return
        }
        // The way back into the last account comes before a new one.
        guard keptNumber == nil else {
            requestSignIn(reason)
            return
        }
        // Consent first: creating a server-side account for someone who chose
        // "Not now" on the privacy screen is not ours to do.
        //
        // requestSignIn is the right destination, and an earlier comment here
        // claiming otherwise ("the sheet has no way to consent") was simply
        // false -- ContentView.swift:187 renders ConsentView inside this very
        // sheet whenever hasConsented is false. The alternative built on that
        // false belief swapped the ROOT ROUTE to the consent screen, which
        // destroys the tab shell. Checked before restoring it.
        guard hasConsented else {
            // Remember what they tapped. Without this, accepting consent
            // dropped them on the tabbed registration form under the headline
            // "Sign in to connect" -- the exact wall, and the exact sentence,
            // guideline 5.1.1(v) was rejected over. Anyone who chose "Not now"
            // on the first-launch privacy screen hit it, which plausibly
            // includes App Review, and the new copy had just promised them no
            // form was coming.
            pendingProvisionReason = reason
            // keepingContinuation: this is the ONE caller whose continuation
            // must outlive raising the sheet. Without it the arm above was
            // cleared on the next line and consent-deferred users still landed
            // on the tabbed form under "Sign in to connect" -- the exact screen
            // 5.1.1(v) was rejected over.
            requestSignIn(reason, keepingContinuation: true)
            return
        }
        signInReason = reason
        error = nil
        anonymousCreateFailureStatus = nil
        isAutoProvisioning = true
        isPresentingSignIn = true
        createAnonymousAccount()
    }

    /// Close the sheet and drop back into the guest shell.
    ///
    /// Deliberately does NOT run while a freshly minted anonymous ID is
    /// un-acknowledged: that ID is the account's only credential and is shown
    /// exactly once (the sheet is also `interactiveDismissDisabled` in that
    /// step). Any half-finished 2FA challenge is dropped so the next open
    /// starts clean.
    func dismissSignIn() {
        guard createdAnonymousId == nil else { return }
        if requiresTwoFactor { cancelTwoFactor() }
        // Backing out of a mint must ABORT it, not just hide it. Leaving the
        // Task running meant "Not now" still created the account, spent one of
        // three mints per IP per hour and signed the user in with nothing on
        // screen to say so -- and, because isLoading stayed true, the next
        // Connect tap hit the in-flight guard and re-opened the sheet with
        // isAutoProvisioning already false, which renders the tabbed
        // registration form under "Sign in to connect": the exact screen and
        // the exact sentence guideline 5.1.1(v) was rejected over, three taps
        // from a cold start.
        provisioningTask?.cancel()
        provisioningTask = nil
        signInTask?.cancel()
        signInTask = nil
        if isAutoProvisioning { isLoading = false }
        error = nil
        anonymousCreateFailureStatus = nil
        isAutoProvisioning = false
        pendingProvisionReason = nil
        isPresentingSignIn = false
    }

    // MARK: - Email Login

    func login(email: String, password: String) {
        // Single-flight: SwiftUI applies `.disabled(isLoading)` on the NEXT
        // render pass, so two fast taps both clear the enabled check. Every
        // backend login mints a Session row (historic duplicate-sessions bug).
        guard !isLoading else { return }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)

        // Client-side validation before any network traffic.
        guard Self.isValidEmail(trimmedEmail) else {
            error = "Please enter a valid email address"
            return
        }
        guard (6...256).contains(password.count) else {
            error = "Password must be 6-256 characters"
            return
        }
        // Local sliding-window rate limit — only FAILED attempts count.
        if let wait = secondsUntilLoginAllowed() {
            error = "Too many login attempts. Please wait \(wait)s."
            return
        }

        isLoading = true
        error = nil
        pendingEmail = trimmedEmail
        pendingAnonymousId = nil
        pendingContext = .emailLogin

        signInTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await api.login(email: trimmedEmail, password: password)
                switch result {
                case .success(let tokens):
                    if await completeAuthentication(tokens: tokens,
                                                    knownEmail: trimmedEmail,
                                                    knownAnonymousId: nil,
                                                    context: .emailLogin) {
                        isLoggedIn = true
                        refreshStatsInBackground()
                    }
                case .twoFactorRequired(let challenge):
                    // Do NOT store anything — tokens are withheld until the
                    // challenge is answered. Password is already gone.
                    challengeToken = challenge
                    requiresTwoFactor = true
                }
            } catch where Task.isCancelled {
                // The user backed out during a sign-in proof-of-work: nothing
                // was sent, nothing to say.
                self.isLoading = false
                return
            } catch {
                // Count the attempt ONLY if the server actually weighed these
                // credentials and said no. This used to be a blanket
                // recordFailedEmailLogin() on every thrown error, so five taps
                // in a tunnel, on hotel wifi, during a backend deploy, or on a
                // TLS-pinning failure locked the user out of their OWN login
                // button for 60 s — punishment for a network they don't control,
                // on credentials that were never tested. Worse, the lockout
                // banner says "Too many login attempts", which reads as "I'm
                // typing my password wrong" and sends people to password reset.
                // Transport failures now leave the counter untouched; the user
                // reads the real reason ("No internet connection.") and can
                // retry the instant they have signal.
                if Self.isCredentialRejection(error) {
                    recordFailedEmailLogin()
                }
                self.error = mapAuthError(error, fallback: "Login failed")
            }
            self.isLoading = false
        }
    }

    // MARK: - Two-Factor (shared by Email, Anonymous and SSO paths)

    func verifyTwoFactor() {
        guard !isLoading else { return }
        guard let challengeToken else {
            // No pending challenge (process recreated mid-step) — the only
            // recovery is a fresh login.
            cancelTwoFactor()
            return
        }
        guard isTwoFactorCodeComplete else {
            error = "Enter a 6-digit code or a backup code"
            return
        }
        let code = twoFactorCode.trimmingCharacters(in: .whitespaces)
        isLoading = true
        error = nil

        Task { [weak self] in
            guard let self else { return }
            do {
                let tokens = try await api.verifyTwoFactor(challengeToken: challengeToken, code: code)
                if await completeAuthentication(tokens: tokens,
                                                knownEmail: pendingEmail,
                                                knownAnonymousId: pendingAnonymousId,
                                                context: pendingContext) {
                    isLoggedIn = true
                    refreshStatsInBackground()
                }
            } catch {
                // Stay on the 2FA form on any failure. The challenge is
                // consumed server-side only on success, so the SAME token is
                // retried until it expires — then the user goes "Back to
                // login". No client-side retry counter.
                //
                // Only a definitive 401 means the CODE was wrong. Offline, 5xx
                // and 429 must NOT read as "invalid code" — that sends a user
                // on bad signal re-typing a correct code into the server's
                // 10/min limit, and it would mask a pinning failure (the one
                // error they genuinely need to see).
                if Self.isCredentialRejection(error) {
                    self.error = "Invalid verification code. Please try again."
                } else {
                    self.error = mapAuthError(
                        error, fallback: "Invalid verification code. Please try again.")
                }
            }
            self.isLoading = false
        }
    }

    /// "Back to login" — returns to the tabbed form, dropping the challenge.
    func cancelTwoFactor() {
        requiresTwoFactor = false
        challengeToken = nil
        twoFactorCode = ""
        pendingEmail = nil
        pendingAnonymousId = nil
        error = nil
    }

    // MARK: - Anonymous (login to EXISTING vs CREATE new — distinct paths)

    /// Sign in with an existing 24-digit anonymous account ID. `password` is
    /// optional — sent only when non-blank (accounts without one must omit
    /// it; the backend deliberately rejects a supplied password there).
    func loginAnonymous(anonymousId: String, password: String?) {
        guard !isLoading else { return }
        let digits = anonymousId.filter { $0.isASCII && $0.isNumber }
        guard digits.count == 24 else {
            error = "Account number must be 24 digits"
            return
        }
        let trimmed = password?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sendPassword: String? = trimmed.isEmpty ? nil : password

        isLoading = true
        error = nil
        pendingEmail = nil
        pendingAnonymousId = digits
        pendingContext = .anonymousLogin

        signInTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await api.loginAnonymous(anonymousId: digits, password: sendPassword)
                switch result {
                case .success(let tokens):
                    if await completeAuthentication(tokens: tokens,
                                                    knownEmail: nil,
                                                    knownAnonymousId: digits,
                                                    context: .anonymousLogin) {
                        isLoggedIn = true
                        refreshStatsInBackground()
                    }
                case .twoFactorRequired(let challenge):
                    // Yes — anonymous accounts can have 2FA (set on the web).
                    challengeToken = challenge
                    requiresTwoFactor = true
                }
            } catch where Task.isCancelled {
                self.isLoading = false
                return
            } catch {
                self.error = Self.anonymousLoginMessage(
                    mapAuthError(error, fallback: "Anonymous login failed"))
            }
            self.isLoading = false
        }
    }

    /// One-tap in-app registration — no confirmation dialog, no form. On
    /// success `createdAnonymousId` is set and the router HOLDS before Home
    /// until `acknowledgeAnonymousId()` — the minted ID is the account's only
    /// credential and is shown exactly once here (it also lives on the
    /// Profile tab afterwards, derived from the synthetic /auth/me email).
    /// - Parameter replacingKeptNumber: the user was told that the new account
    ///   takes the place of the kept number, and said yes.
    func createAnonymousAccount(replacingKeptNumber: Bool = false) {
        guard !isLoading else { return }
        guard replacingKeptNumber || mayCreateAccount() else { return }
        isLoading = true
        error = nil
        anonymousCreateFailureStatus = nil
        pendingEmail = nil
        pendingContext = .anonymousCreate

        provisioningTask = Task { [weak self] in
            guard let self else { return }
            do {
                let registration = try await api.registerAnonymous()
                // The user backed out while this was in flight. Drop the
                // result rather than signing them into an account they
                // abandoned; the request itself cannot be un-sent.
                if Task.isCancelled {
                    self.isLoading = false
                    return
                }
                if await completeAuthentication(tokens: registration.tokens,
                                                knownEmail: nil,
                                                knownAnonymousId: registration.anonymousId,
                                                context: .anonymousCreate) {
                    // Never `keychain.anonymousId`: the number shown here must
                    // be THIS account's, from the server — a stored one could
                    // be a previous account's (MR-1726 follow-up).
                    let minted = registration.anonymousId
                        ?? user?.anonymousAccountNumber
                    if let minted {
                        createdAnonymousId = minted
                        isAutoProvisioning = false
                    } else {
                        // Server didn't surface the ID anywhere (should never
                        // happen) — nothing to acknowledge; proceed.
                        isAutoProvisioning = false
                        isLoggedIn = true
                        refreshStatsInBackground()
                    }
                } else {
                    // completeAuthentication returned FALSE without throwing --
                    // a keychain write failure. The account exists server-side,
                    // its ID was never persisted, and without clearing the flag
                    // the sheet stays on a spinner that cannot render the error
                    // completeAuthentication set. One of three mints per IP per
                    // hour has already been spent, so say so rather than
                    // spinning.
                    //
                    // A-L24 / MR-2241: when the server DID hand back the number,
                    // do not discard it. Keep the tokens in memory only, show
                    // the number in the save-your-ID step with a note, and retry
                    // the keychain write when the user continues
                    // (`acknowledgeAnonymousId`). Failing that, they hold the
                    // number and can sign in with it.
                    isAutoProvisioning = false
                    if let minted = registration.anonymousId {
                        unstoredTokens = registration.tokens
                        createdIdNotStored = true
                        error = nil
                        createdAnonymousId = minted
                    }
                }
            } catch {
                // NOT mapAuthError: its 429 branch says "Too many attempts.
                // Please wait a moment.", which is wrong twice over here — the
                // limit is 3 NEW ACCOUNTS per IP per hour (nothing to do with
                // this user's attempts), and the wait is an hour, not a moment.
                // On a shared App Review address that copy reads as a broken
                // app. AnonymousCreateFailure says whose limit it is, how long
                // it lasts, and that the app still works without an account.
                if let refused = error as? RegistrationRefusedError {
                    self.isAutoProvisioning = false
                    self.anonymousCreateRefusedByCountry = true
                    self.anonymousCreateFailureStatus = 403
                    self.error = refused.message
                    self.isLoading = false
                    return
                }
                self.anonymousCreateRefusedByCountry = false
                let status = Self.httpStatus(of: error)
                // Hand the user back the ordinary sheet: the no-input path
                // could not be delivered, and AnonymousCreateFailure's copy
                // lives on the tabbed form.
                self.isAutoProvisioning = false
                self.anonymousCreateFailureStatus = status
                self.error = AnonymousCreateFailure.message(
                    status: status,
                    serverText: Self.serverText(of: error),
                    isOffline: Self.isOffline(error)
                )
            }
            self.isLoading = false
        }
    }

    /// Without a yes of the user there is no new account while a number is
    /// stored. The sheet then offers that number.
    private func mayCreateAccount() -> Bool {
        if keptNumber == nil {
            switch KeptNumber.newAccount(after: storedSignIn(), in: keychain) {
            case .allowed: return true
            case .numberIsStored: keptNumber = KeptNumber.keep(in: keychain)
            case .unreadable:
                isAutoProvisioning = false
                error = KeptNumber.unreadable
                return false
            }
        }
        requestSignIn(signInReason)
        return false
    }

    /// True when the last anonymous-create failure is worth a "Try again"
    /// button. A 429 inside the rate-limit hour is not: retrying burns another
    /// attempt and fails again.
    var canRetryAnonymousCreate: Bool {
        !anonymousCreateRefusedByCountry
            && AnonymousCreateFailure.isImmediatelyRetryable(status: anonymousCreateFailureStatus)
    }

    /// The user confirmed they saved the freshly-minted anonymous ID —
    /// proceed to Home.
    func acknowledgeAnonymousId() {
        guard let minted = createdAnonymousId else { return }
        if let tokens = unstoredTokens {
            // A-L24: the mint's keychain write failed. Try again now; the user
            // has had the number on screen the whole time.
            let stored = SessionPersistence.saveWithRetry {
                keychain.save(accessToken: tokens.accessToken,
                              refreshToken: tokens.refreshToken,
                              email: nil)
            }
            unstoredTokens = nil
            createdIdNotStored = false
            createdAnonymousId = nil
            isAutoProvisioning = false
            guard stored else {
                // The number to use is the new one, and only the user has it.
                usesAnotherNumber = true
                error = "Your account was created, but this device could not store the session. Sign in with the account number you just saved."
                return
            }
            sessionEpoch &+= 1
            onSignedIn?(LeftVPN.staysOn(for: tokens.accessToken, in: .standard))
            AnonymousNumberRecord.recordSignIn(anonymous: true, number: minted, in: keychain)
            KeptNumber.signedIn(isAnonymous: true, in: keychain)
            keptNumber = nil
            keychain.setSignedInWithApple(false)
            isLoggedIn = true
            Task { [weak self] in
                // L1: a new session owes nothing to the last one's refresh
                // wait, before its first request.
                await self?.api.beginSession()
                try? await self?.loadProfile()
                await self?.refreshStats()
            }
            return
        }
        createdAnonymousId = nil
        isAutoProvisioning = false
        isLoggedIn = true
        refreshStatsInBackground()
    }

    // MARK: - SSO

    /// Full PKCE broker flow via ASWebAuthenticationSession (SSOService).
    /// A cancelled sheet or broker `auth_failed` redirect surfaces nothing,
    /// matching Android.
    func loginWithSSO(provider: SSOProvider) {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        pendingEmail = nil
        pendingAnonymousId = nil
        pendingContext = .sso

        Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await SSOService.shared.signIn(provider: provider.rawValue)
                switch outcome {
                case .cancelled:
                    break
                case .completed(.success(let tokens)):
                    if await completeAuthentication(tokens: tokens,
                                                    knownEmail: nil,
                                                    knownAnonymousId: nil,
                                                    context: .sso) {
                        isLoggedIn = true
                        refreshStatsInBackground()
                    }
                case .completed(.twoFactorRequired(let challenge)):
                    // SSO does NOT bypass a user's 2FA.
                    challengeToken = challenge
                    requiresTwoFactor = true
                }
            } catch {
                self.error = mapAuthError(error, fallback: "Sign-in failed")
            }
            self.isLoading = false
        }
    }

    /// Sign in with Apple. Same three outcomes as `loginWithSSO`, handled the
    /// same way — including the 2FA branch, because Apple sign-in must not be a
    /// way around a user's second factor.
    ///
    /// A cancelled sheet stays silent. Apple's own UI already told the user they
    /// dismissed it, and an error banner after a deliberate cancel reads as a
    /// failure that did not happen.
    func loginWithApple() {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        pendingEmail = nil
        pendingAnonymousId = nil
        pendingContext = .apple

        Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await AppleSignInService.shared.signIn()
                switch outcome {
                case .cancelled:
                    break
                case .completed(.success(let tokens)):
                    if await completeAuthentication(tokens: tokens,
                                                    knownEmail: nil,
                                                    knownAnonymousId: nil,
                                                    context: .apple) {
                        isLoggedIn = true
                        refreshStatsInBackground()
                    }
                case .completed(.twoFactorRequired(let challenge)):
                    challengeToken = challenge
                    requiresTwoFactor = true
                }
            } catch {
                self.error = mapAuthError(error, fallback: "Sign-in failed")
            }
            self.isLoading = false
        }
    }

    // MARK: - Hydration

    /// Re-fetch `GET /auth/me` (Profile tab refetches on focus). Tolerant:
    /// only a definitive 401 changes auth state.
    func refreshProfile() async {
        guard isLoggedIn else { return }
        do {
            try await loadProfile()
        } catch {
            logoutIfUnauthorized(error)
        }
    }

    /// The profile of the session that asks. An answer that comes after a
    /// sign-out, or after another sign-in, is dropped: with it the number of
    /// the account before would be stored again.
    private func loadProfile() async throws {
        let asked = sessionEpoch
        let profile = try await api.fetchProfile()
        guard asked == sessionEpoch else { return }
        applyProfile(profile)
    }

    /// Re-fetch `GET /vpn/stats` (plan gating, Limit tab "Refresh usage",
    /// Subscription hero card). Always hits the network — no client cache.
    func refreshStats() async {
        guard isLoggedIn || createdAnonymousId != nil else { return }
        do {
            stats = try await api.fetchVpnStats()
        } catch {
            // Keep stale stats on transient failures — gating degrades
            // gracefully rather than flapping.
            logoutIfUnauthorized(error)
        }
    }

    /// MR-1771 / MR-2500: the app came to the foreground (ContentView's
    /// `scenePhase == .active`). A token refresh the server held (429) or
    /// that is backing off (403, 5xx, no answer) is retried now if its wait
    /// is over, never sooner and never on a timer
    /// (`APIClient.retryHeldRefresh`). Only a 401 signs out, here as anywhere.
    func retryHeldRefresh() async {
        guard isLoggedIn else { return }
        do {
            try await api.retryHeldRefresh()
        } catch {
            logoutIfUnauthorized(error)
        }
    }

    // MARK: - Logout / Session Expiry

    /// Sign out. ORDER IS LOAD-BEARING for callers: run
    /// `VpnViewModel.disconnectForSignOut()` (or `disconnect()`) BEFORE this
    /// — logout wipes the shared keychain the tunnel extension reads.
    /// Server-side revocation is best-effort and never blocks the local wipe.
    ///
    /// MR-2532: both tokens are read before the wipe, and the server half
    /// (`APIClient.signOut`) presents the refresh token whenever the access
    /// token cannot end the session. It never refreshes.
    ///
    /// MR-2613 (D-3, review of #666): `release` is the peer release
    /// `disconnectForSignOut` returned. It is sent FIRST, in the same detached
    /// task as the server half and bounded at
    /// `SignOutRevocation.peerReleaseTimeout`, so the bearer sign-out cannot
    /// revoke the session the release presents. Neither holds the wipe up.
    func logout(releasing release: SignOutRelease? = nil) {
        let tokens = SignOutTokens(accessToken: keychain.accessToken, refreshToken: keychain.refreshToken)
        if release != nil || tokens.accessToken != nil || tokens.refreshToken != nil {
            let api = self.api
            Task.detached {
                if let release {
                    await api.releasePeerForSignOut(keyId: release.keyId, bearer: release.bearer)
                }
                await api.signOut(tokens)
            }
        }
        completeLocalLogout()
    }

    /// S3 hook: any ViewModel that catches an error from an authenticated
    /// call should pass it here. A definitive `APIError.unauthorized` (the
    /// refresh already failed inside APIClient) forces a local sign-out so
    /// the user is never trapped "logged in" with every call failing.
    /// Returns true when the error was consumed as a session expiry.
    @discardableResult
    func logoutIfUnauthorized(_ error: Error) -> Bool {
        guard case APIError.unauthorized = error else { return false }
        // MR-2581 (I5 of the #653 review): only the session that died is
        // signed out. A pair stored after its 401 (a number rotation's
        // commit, a sign-in) is a session that 401 said nothing about.
        guard api.mayEndStoredSession(storedRefreshToken: keychain.refreshToken) else { return true }
        if isLoggedIn || createdAnonymousId != nil {
            let notice = signedOutSentence()
            keepingExpiredNumber { completeLocalLogout() }
            if let notice { signedOutNotice = notice }
        }
        return true
    }

    /// `VpnViewModel.onUnauthorized` (ContentView): a call of the VPN model got
    /// the 401 that ends the session. A sign-out, and what to say about it.
    func logoutAfterUnauthorized() {
        let notice = signedOutSentence()
        keepingExpiredNumber { logout() }
        if let notice { signedOutNotice = notice }
    }

    /// A sign-out that a 401 asks for. The account number stays when the day of
    /// the refresh token is over, as at a start of the app; one day before it
    /// counts too, because the server's clock decides. It stays as well when
    /// the 401 may come from a lost answer (`APIClient.endedInDoubt`), and
    /// during a deletion at every 401 that cannot be its work
    /// (`APIClient.mayMeanErased`): once that is confirmed, the number goes.
    private func keepingExpiredNumber(_ signOut: () -> Void) {
        let ranOut = !isDeleting && storedSignIn(at: Date().addingTimeInterval(86_400)) == .ranOut
        let isNotErased = isDeleting && !api.mayMeanErased(storedRefreshToken: keychain.refreshToken)
        if isDeleting, !isNotErased { deletionSession?.signInRefused() }
        keepingNumber(if: ranOut || isNotErased || api.endedInDoubt(storedRefreshToken: keychain.refreshToken), signOut)
    }

    private func keepingNumber(if stays: Bool, _ signOut: () -> Void) {
        if stays { keptNumber = KeptNumber.keep(in: keychain) }
        signOut()
        // Once more: what the keychain refused is gone with the sign-out.
        if stays, let keptNumber { KeptNumber.put(keptNumber, in: keychain) }
    }

    /// MR-3300, MR-3357: what to say about the sign-out a 401 asks for. Read
    /// BEFORE it, because it clears what this reads. Nil keeps a notice that is
    /// already up: several calls can end on the same 401.
    private func signedOutSentence() -> String? {
        SignedOutNotice.sentence(named: api.takeSignedOutReason(),
                                 hadSession: isLoggedIn || createdAnonymousId != nil,
                                 deleting: isDeleting,
                                 holdRanOut: pendingDeletion.map { $0.applyAfter <= Date() } ?? false)
    }

    /// The alert was answered.
    func dismissSignedOutNotice() {
        signedOutNotice = nil
    }

    /// MR-2581: which session this app is in, counted on the main actor. A
    /// sign-out and every sign-in start a new one, synchronously, before
    /// anything else. A number rotation stores its pair only if the session it
    /// sent its confirm from is still the current one
    /// (`AnonNumberRotationCommit`). APIClient's own generation cannot fence
    /// that: a sign-out bumps it later, from a Task.
    private(set) var sessionEpoch: UInt64 = 0

    private func completeLocalLogout() {
        sessionEpoch &+= 1
        deletionSession?.signedOut()
        // Keychain keeps `device_id` (stable device identity) — everything else
        // goes, the anonymous account number too, as on Android
        // (`TokenManager.clearAll()`): no signed-out screen reads it, and a
        // stored number could be shown as a different account's.
        LocalSignOut.wipe(keychain)
        // Fence the API session (finding #1): bump the generation AFTER the
        // keychain wipe so any refresh still in flight drops its rotated pair
        // instead of resurrecting the signed-out session. Ordering matters —
        // clear() nils the refresh token (the CAS check) and this bump is the
        // belt-and-braces generation guard for writes that already read it.
        let api = self.api
        Task { await api.invalidateSession() }
        // MR-703: wipe any in-flight per-connect ML-KEM-1024 pair and delete the
        // legacy Keychain item an older build kept (no key is stored any more).
        BirdoPQManager.shared.resetPersistedKeypair()
        // Audit 2026-09-29, D-13: the persisted VPN profile must not keep this
        // session's heartbeat credentials (token reference, legacy token, key
        // id) after sign-out or deletion.
        VPNManager.shared.scrubHeartbeatCredentials()
        isLoggedIn = false
        user = nil
        stats = nil
        userEmail = nil
        requiresTwoFactor = false
        challengeToken = nil
        twoFactorCode = ""
        createdAnonymousId = nil
        unstoredTokens = nil
        createdIdNotStored = false
        pendingEmail = nil
        pendingAnonymousId = nil
        pendingContext = .emailLogin
        error = nil
        deleteError = nil
        deleteRequiresTwoFactor = false
        deleteTwoFactorCode = ""
        deleteRequiresAccountNumber = false
        deleteAccountNumber = ""
        deleteRequiresEmailCode = false
        deleteEmailCode = ""
        deleteEmailCodeSentTo = nil
        deleteNotice = nil
        deletionApple.clear()
        // MR-179: a hold belongs to the account that filed it, and "filed
        // here" to this session (the keychain copy went with the wipe above).
        pendingDeletionTask?.cancel()
        heldDeletions.endSession()
        pendingDeletionError = nil
        deleteHoldError = nil
        isCancellingPendingDeletion = false
        heldDeletionListAnswered = false
        deletionHoldFiled = false
        isLoading = false
        isDeleting = false
        selectedTab = .email
        failedEmailAttempts.removeAll()
        // Signal the shell to reset sibling state (VpnViewModel plan/servers/
        // subscription caches) so the next user can't inherit this account's
        // state (finding #490). Fired last, after our own state is clean.
        onLogout?()
    }

    // MARK: - Account Deletion (GDPR Art. 17)

    /// The deletion or the hold begun last, with the session it was begun in
    /// (`DeletionSession`). Its requests carry that session's sign-in or are
    /// not sent, and what comes back changes nothing in any other session: it
    /// is asked again after every wait. Kept when it is over: the next one of
    /// the same session has to know how it went.
    private var deletionSession: DeletionSession?

    /// The tap: a deletion or a hold begins, in the session of this moment.
    private func beginDeletion() -> DeletionSession {
        let session = DeletionSession(epoch: sessionEpoch, now: { [weak self] in self?.sessionEpoch },
                                      after: deletionSession)
        deletionSession = session
        isDeleting = true
        return session
    }

    /// Its work is over. One begun since, in a later session, goes on.
    private func endDeletion(_ session: DeletionSession) {
        guard deletionSession === session else { return }
        isDeleting = false
    }

    /// Signed out before the deletion was carried out, and nobody has signed in
    /// since: the person is told, the way a sign-out's own reason is told (the
    /// alert, or the sign-in sheet when that is up). Nothing is said in the
    /// session itself, after a sign-in, or when a request may have done its work.
    private func sayNothingWasDeleted(in session: DeletionSession) {
        guard session.endedUnsent else { return }
        if isPresentingSignIn {
            error = DeletionSessionCopy.notDeleted
        } else {
            // The server's own reason, if it named one, stays in front.
            signedOutNotice = [signedOutNotice, DeletionSessionCopy.notDeleted].compactMap { $0 }.joined(separator: " ")
        }
    }

    /// The server has refused the sign-in of `session`. After a deletion that
    /// may have gone through, that refusal can be its work: the app signs out,
    /// as after any session the server has ended, and says that it does not know.
    /// - Returns: false, and nothing is changed, when no deletion may have.
    private func signsOutInDoubt(_ session: DeletionSession) -> Bool {
        guard session.mayBeErased, session.turnedAway,
              api.mayEndStoredSession(storedRefreshToken: keychain.refreshToken) else { return false }
        signOutInDoubt(session)
        return true
    }

    /// Whether the account is gone is not known, and the session is over. The
    /// account number stays: it is the only way back if the account is there.
    private func signOutInDoubt(_ session: DeletionSession) {
        guard session.nobodySignedInSince else { return }
        if session.isCurrent { keepingNumber(if: true) { completeLocalLogout() } }
        if isPresentingSignIn {
            error = DeletionCopy.signedOutInDoubt
        } else {
            signedOutNotice = DeletionCopy.signedOutInDoubt
        }
    }

    /// Erase the account.
    ///
    /// Owner item 43: the request goes FIRST, with the tunnel still up. Only a
    /// CONFIRMED erasure runs `tearDownTunnel`, clears the credentials and
    /// signs out — in that order, because the sign-out wipes the keychain the
    /// tunnel extension reads. A refusal (wrong password, 429, 5xx, offline)
    /// leaves the user connected and signed in, with the reason in the dialog.
    /// (The VPN used to be disconnected before the request, so every failed
    /// attempt cost the user their tunnel for nothing.)
    ///
    /// No client-side password validation — password-less accounts (SSO,
    /// anonymous without password) legitimately send nothing, and the backend
    /// is authoritative for the rest (the Android 6-256 pre-check stranded
    /// password-less deletes; do not replicate). Results surface via
    /// `deleteError` / `isDeleting` so they render inside the dialog.
    ///
    /// Owner item 85: an account with two-factor authentication is answered
    /// `two_factor_required`; the dialog then asks for a code (TOTP or backup)
    /// and the next call resends with it. The user stays connected and signed
    /// in throughout — a refusal is not a deletion.
    ///
    /// - Parameter tearDownTunnel: takes the VPN down locally; returns whether
    ///   one was up. The view owns the VpnViewModel, so it supplies this.
    func deleteAccount(password: String?,
                       tearDownTunnel: @escaping @MainActor @Sendable () -> Bool) {
        guard !isDeleting else { return }
        var twoFactorCode: String?
        if deleteRequiresTwoFactor {
            guard AccountDeletion.isCompleteTwoFactorCode(deleteTwoFactorCode) else {
                deleteError = "Enter the 6-digit code from your authenticator app, or a backup code."
                return
            }
            twoFactorCode = deleteTwoFactorCode.trimmingCharacters(in: .whitespaces)
        }
        // MR-179: a whole number / code, or nothing is sent.
        var accountNumber: String?
        if deleteRequiresAccountNumber {
            let typed = AccountDeletion.digitsOnly(deleteAccountNumber)
            // Optional until the server enforces it, but never half a number.
            if deleteStepUpEnforced || !typed.isEmpty {
                guard AccountDeletion.isCompleteAccountNumber(deleteAccountNumber) else {
                    deleteError = "The account number is 24 digits."
                    return
                }
                accountNumber = typed
            }
        }
        var emailCode: String?
        if deleteRequiresEmailCode {
            let typed = AccountDeletion.digitsOnly(deleteEmailCode)
            if deleteStepUpEnforced || !typed.isEmpty {
                guard AccountDeletion.isCompleteEmailCode(deleteEmailCode) else {
                    deleteError = "The code is 6 digits."
                    return
                }
                emailCode = typed
            }
        }
        let session = beginDeletion()
        deleteError = nil
        Task { [weak self, twoFactorCode, accountNumber, emailCode] in
            guard let self else { return }
            defer { self.endDeletion(session) }
            // Owner item 97: Apple first, so the code is fresh when it is sent.
            guard session.isCurrent, await runAppleReauthStepIfNeeded(in: session),
                  session.isCurrent else {
                sayNothingWasDeleted(in: session)
                return
            }
            // MR-2627 (birdo-web #987): the proof goes out ONCE. The app cannot
            // tell whether this request gets its nonce spent, so the next
            // attempt fetches a new nonce and asks Apple again.
            let apple = deletionApple.takeForSending()
            do {
                let stillBilling = try await session.answer(isErasure: true) {
                    try await self.api.deleteAccount(password: password,
                                                     twoFactorCode: twoFactorCode,
                                                     appleAuthorizationCode: apple?.authorizationCode,
                                                     accountNumber: accountNumber,
                                                     emailCode: emailCode,
                                                     appleIdentityToken: apple?.identityToken,
                                                     appleNonce: apple?.nonce,
                                                     begunIn: session)
                }
                finishConfirmedDeletion(of: session, stillBilling: stillBilling, tearDownTunnel: tearDownTunnel)
            } catch is DeletionSessionOver {
                // The person has left that session. Refused, held or lost, or
                // erased with somebody signed in since: there is nothing to
                // finish on this device. Turned away unread, or never sent:
                // that is said.
                sayNothingWasDeleted(in: session)
            } catch {
                // Review of #616: one pinned routing (AccountDeletion.route),
                // a hold before the lost-answer check.
                switch AccountDeletion.route(error) {
                case .refusal(let refusal):
                    // Owner item 85. Nothing was deleted; the user stays as they were.
                    switch refusal {
                    case .twoFactorRequired:
                        deleteRequiresTwoFactor = true
                        // The first ask is not an error — the dialog explains it
                        // beside the new field. Asked again WITH a code, say so.
                        deleteError = twoFactorCode == nil
                            ? nil
                            : "Enter the 6-digit code from your authenticator app, or a backup code."
                    case .twoFactorInvalid:
                        deleteRequiresTwoFactor = true
                        deleteError = "That code is not valid. Check it and try again."
                    // MR-179: the step-up. The first ask for a factor is not an
                    // error (its field appears); a wrong one says so.
                    case .accountNumberRequired:
                        deleteStepUpEnforced = true
                        deleteRequiresAccountNumber = true
                        deleteError = accountNumber == nil
                            ? nil
                            : "The account number is 24 digits."
                    case .accountNumberInvalid:
                        deleteRequiresAccountNumber = true
                        deleteError = "That account number is not the number of this account."
                    case .emailCodeRequired:
                        deleteStepUpEnforced = true
                        deleteRequiresEmailCode = true
                        deleteError = emailCode == nil
                            ? nil
                            : "Enter the code we emailed you to delete your account."
                    case .emailCodeInvalid:
                        deleteRequiresEmailCode = true
                        deleteError = "That code is not valid or has expired. Request a new code."
                    case .appleReauthRequired, .appleReauthInvalid:
                        // Run Sign in with Apple again on the next tap, with a
                        // NEW nonce (MR-2627), even after a cancelled sheet. The
                        // server asked for the identity token: the nonce path
                        // from now on (M2), whatever the preflight said.
                        deletionApple.requireIdentityToken()
                        deletionApple.reset()
                        deleteError = "Sign in with Apple again to delete your account. Tap Delete My Account to continue."
                    }
                case .held(let pending):
                    // MR-179: the server held this deletion instead (202). Not a
                    // deletion: nothing is torn down; the banner shows the hold.
                    // Not marked filed here (MR-179 hold origin): this request
                    // did not ask for a hold, so this answer is unexpected and
                    // the sign-out text stays the one that is true for a hold
                    // from anywhere.
                    if let pending {
                        showDeletionHold(pending, filedHere: false)
                    } else {
                        await reloadPendingDeletion()
                        guard session.isCurrent else { return }
                        if let listed = pendingDeletion {
                            showDeletionHold(listed, filedHere: false)
                        } else {
                            // Review of #616: never a silent dialog.
                            deleteError = Self.holdFailedMessage
                        }
                    }
                case .outcomeUnknown:
                    await resolveUnknownDeletionOutcome(in: session, tearDownTunnel: tearDownTunnel)
                case .failed:
                    // Review of #688, D1: after a declined sheet, a server that
                    // cannot confirm the account without Apple gets the sheet
                    // offered again on the next tap, and says so.
                    if let failure = error as? DeletionStepUpFailure, deletionApple.offerAppleAgain(after: failure) {
                        deleteNotice = nil
                        self.deleteError = DeletionAppleCopy.appleNeeded
                    } else if (error as? DeletionStepUpFailure) != .sessionEnded || !signsOutInDoubt(session) {
                        self.deleteError = DeletionCopy.said(Self.mapDeleteError(error),
                                                             mayBeErased: session.mayBeErased)
                    }
                }
            }
        }
    }

    /// The deletion dialog opened or closed: drop any half-finished
    /// two-factor step so the next attempt starts clean.
    func resetDeletionFlow() {
        guard !isDeleting else { return }
        deleteRequiresTwoFactor = false
        deleteTwoFactorCode = ""
        deleteRequiresAccountNumber = false
        deleteAccountNumber = ""
        deleteRequiresEmailCode = false
        deleteStepUpEnforced = false
        deleteEmailCode = ""
        deleteEmailCodeSentTo = nil
        deleteError = nil
        deleteHoldError = nil
        deleteNotice = nil
        deletionApple.clear()
    }

    /// Owner item 97: re-authenticate with Sign in with Apple and keep the
    /// fresh proof (`authorizationCode`, identity token, nonce) for the next
    /// deletion request.
    ///
    /// MR-2627 (birdo-web #987): for an account whose factor is `apple_reauth`
    /// (the preflight says so, or the server asked), the nonce is the
    /// SERVER's. `DeletionAppleFlow` asks `POST /api/v1/gdpr/delete/apple-nonce`
    /// for it FIRST, then shows Apple's sheet with its SHA-256. If that request
    /// fails there is no sheet and nothing is sent: the error shows, and the
    /// next tap asks again. A nonce made on the device is never used: the
    /// server refuses it.
    ///
    /// Review of #688, M2: every other Apple account takes the code path:
    /// Apple's sheet with NO nonce, and only the `authorizationCode` is sent, as
    /// iOS 1.4.40 does. No nonce request can block those accounts, and no
    /// code-path request carries a nonce.
    ///
    /// - Returns: true to go on and send the request now. False when the
    ///   nonce request failed, the user cancelled Apple's sheet or Apple
    ///   failed: the dialog then says so (`DeletionAppleCopy`). After a cancel
    ///   or an Apple failure the NEXT tap offers the sheet again for an
    ///   account the server asks Apple of, and goes without it for any other
    ///   (D1). Proceeding straight after a cancel would turn "cancel" into
    ///   "delete". False too, with no sheet and no word, once `session` is over.
    private func runAppleReauthStepIfNeeded(in session: DeletionSession) async -> Bool {
        // MR-179: also when the preflight says `apple_reauth`, so a refusal
        // cannot loop on an account the device-side heuristic does not know.
        // Review of #688, D3: and when the server asked for Apple
        // (`apple_reauth_*`), even if neither knows the account is Apple's.
        let needsApple = offersAppleReauthForDeletion || deletionPreflight?.stepUp?.needsAppleReauth == true
            || deletionApple.identityTokenRequired
        guard deletionApple.needsStep(appleWanted: needsApple) else { return true }
        let api = self.api
        let apple = AppleSignInService.shared
        let preflightNeedsAppleReauth = deletionPreflight?.stepUp?.needsAppleReauth == true
        // The server asks this account for Apple: a cancel does not decline (D1).
        let appleRequired = deletionApple.usesServerNonce(preflightNeedsAppleReauth: preflightNeedsAppleReauth)
        let outcome: DeletionAppleFlow.Outcome
        do {
            if deletionApple.usesServerNonce(preflightNeedsAppleReauth: preflightNeedsAppleReauth) {
                // The identity-token path: the server's nonce, then the sheet.
                outcome = try await DeletionAppleFlow.run(
                    fetchNonce: { try await api.deletionAppleNonce(begunIn: session) },
                    presentApple: { hashedNonce in
                        try await session.check()
                        return try await apple.credentialForAccountDeletion(hashedNonce: hashedNonce)
                    }
                )
            } else {
                // The code path: the sheet with no nonce, the code alone.
                outcome = await DeletionAppleFlow.runWithoutNonce(
                    presentApple: { try await apple.authorizationCodeForAccountDeletion() }
                )
            }
        } catch {
            guard session.isCurrent else { return false }
            // Review of #688, D2: the step-up is not enforced and the nonce
            // route could not answer (no #987, or a 5xx): the code path, as
            // iOS 1.4.40 deletes. Otherwise no server nonce means no sheet,
            // nothing sent, and never a local nonce.
            let enforced = deletionPreflight?.stepUp?.enforced
            guard DeletionAppleFlow.mayFallBackWithoutNonce(after: error, enforced: enforced) else {
                deletionApple.reset()
                deleteNotice = nil
                if Self.refusesTheSession(error), signsOutInDoubt(session) { return false }
                deleteError = DeletionCopy.said(Self.mapAppleNonceError(error), mayBeErased: session.mayBeErased)
                return false
            }
            outcome = await DeletionAppleFlow.runWithoutNonce(
                presentApple: { try await apple.authorizationCodeForAccountDeletion() }
            )
        }
        // What Apple answered is for the session that asked.
        guard session.isCurrent else { return false }
        deletionApple.record(outcome, appleRequired: appleRequired)
        switch outcome {
        case .proof:
            deleteNotice = nil
            return true
        case .cancelled:
            deleteNotice = DeletionAppleCopy.cancelled(appleRequired: appleRequired)
        case .appleFailed:
            deleteNotice = DeletionAppleCopy.appleFailed(appleRequired: appleRequired)
        }
        return false
    }

    /// MR-2627: why the deletion's Apple step could not start. Nothing was
    /// deleted, and no nonce was made on the device instead.
    private static func mapAppleNonceError(_ error: Error) -> String {
        if let failure = error as? DeletionAppleNonceFailure { return failure.userMessage }
        // The session renewal itself was refused (the refresh token is dead).
        if case APIError.unauthorized = error { return DeletionAppleNonceFailure.signInAgain.userMessage }
        if error is URLError { return "Unable to reach server. Check your connection. Nothing was deleted." }
        return DeletionAppleNonceFailure.unavailable.userMessage
    }

    /// Whether the nonce was refused with the session: the renewal was refused,
    /// or the guard refused again after one.
    private static func refusesTheSession(_ error: Error) -> Bool {
        if case APIError.unauthorized = error { return true }
        return (error as? DeletionAppleNonceFailure) == .signInAgain
    }

    /// The server confirmed the erasure: NOW the device identity is replaced
    /// and the tunnel goes down, then the credentials, then the session. What
    /// of it is left to do once `session` has ended, and that nothing is once
    /// somebody has signed in, is `DeletionSession.afterErasure`: asked here,
    /// with no wait between the question and the work.
    private func finishConfirmedDeletion(of session: DeletionSession,
                                         stillBilling: [StoreSubscriptionStillBilling],
                                         tearDownTunnel: @MainActor () -> Bool) {
        let signInUnderWay = isLoading || requiresTwoFactor || createdAnonymousId != nil
        for step in session.afterErasure(signInUnderWay: signInUnderWay) {
            switch step {
            case .deviceIdentity:
                // PRIVACY: only after the erasure actually succeeded, so a failed
                // delete leaves the identity alone and the account stays usable.
                // The deviceId would otherwise survive and link the NEXT account
                // registered on this handset to the one just erased. Android does
                // the same in `BirdoRepository`'s deletion path.
                api.resetDeviceIdentity()
            case .tunnel:
                // Before the keychain wipe below: the extension reads its secrets there.
                _ = tearDownTunnel()
            case .numbers:
                // The account is gone — so is its recovery credential.
                keychain.clearAnonymousId()
                keychain.clearKeptNumber()
                keptNumber = nil
            case .signOut:
                completeLocalLogout()
            case .billing:
                // After the local sign-out, so nothing in it can clear the notice
                // before the shell has shown it.
                storeSubscriptionsStillBilling = stillBilling
                // The sign-in sheet hides the alert. Its banner says the same
                // meanwhile; the alert, with its button, waits until the sheet
                // is gone (`showsStoreBillingNotice`).
                if isPresentingSignIn, !stillBilling.isEmpty { error = storeBillingNoticeMessage }
            }
        }
    }

    /// The request went out and no answer came back — see
    /// `AccountDeletion.outcomeIsUnknown`. Usually that IS a deletion: the
    /// erasure revoked this device's own peer before the server answered, so
    /// the answer died in the tunnel. Find out rather than guess, for `session`
    /// only: what the check says about a later one is not about this deletion.
    private func resolveUnknownDeletionOutcome(in session: DeletionSession,
                                               tearDownTunnel: @MainActor () -> Bool) async {
        // The tunnel has to go first or the check below cannot leave the
        // device: with the peer revoked it is a black hole, and with the kill
        // switch on it takes every other route with it. If the account turns
        // out to still exist, the user reconnects; the message says so.
        let tunnelWasUp = tearDownTunnel()
        let probe = await probeAccountAfterLostDeletionAnswer(in: session)
        guard probe == .gone || probe == .signedOutInDoubt || session.isCurrent else { return }
        switch probe {
        case .gone:
            // The answer carrying the still-billing list was lost; the
            // preflight the dialog fetched names the same subscriptions.
            finishConfirmedDeletion(of: session, stillBilling: deletionPreflight?.stillBilling ?? [],
                                    tearDownTunnel: { false })
        case .signedOutInDoubt:
            signOutInDoubt(session)
        case .stillExists:
            session.accountStillExists()
            deleteError = tunnelWasUp
                ? "Your account was not deleted: the connection dropped before Birdo answered. The VPN was disconnected so the app could check. Please try again."
                : "Your account was not deleted: the connection dropped before Birdo answered. Please try again."
        case .unknown:
            deleteError = tunnelWasUp
                ? "The connection dropped before Birdo answered, and the app could not check whether your account was deleted. The VPN was disconnected. Check your connection and try again; if the account is already gone, the app will sign you out."
                : "The connection dropped before Birdo answered, and the app could not check whether your account was deleted. Check your connection and try again; if the account is already gone, the app will sign you out."
        }
    }

    /// Ask `GET /auth/me` whether the account survived. The erasure ends every
    /// session server-side, so it is gone when the server refuses the refresh
    /// token on file and names no other reason (`APIClient.mayMeanErased`); a
    /// profile means it is not. Any other 401 leaves it open, and the number
    /// stays. When to ask, and what the answers mean together, is `DeletionCheck`.
    ///
    /// Another call can meet that 401 first and sign the app out. The question
    /// then finds no sign-in to renew, and the deletion's session knows of the
    /// 401 (`DeletionSession.signInWasRefused`). After a sign-out
    /// that somebody tapped nothing is renewed (`RefreshCoordinator.beginSignOut`):
    /// that is no 401, and the outcome stays unknown. Not asked once somebody
    /// has signed in: a later session's profile says nothing here.
    private func probeAccountAfterLostDeletionAnswer(in session: DeletionSession) async -> DeletionCheck.Outcome {
        await DeletionCheck.run(
            pause: { try? await Task.sleep(for: .seconds($0)) },
            mayAsk: { session.nobodySignedInSince },
            ask: {
                do {
                    _ = try await self.api.fetchProfile()
                    return .account
                } catch APIError.unauthorized {
                    let mayMeanErased = session.signInWasRefused
                        || self.api.mayMeanErased(storedRefreshToken: self.keychain.refreshToken)
                    return .signInRefused(inDoubt: !mayMeanErased)
                }
            }
        )
    }

    // MARK: - Shared Completion

    /// Store tokens (durable BEFORE the profile fetch), hydrate identity and
    /// reset the 2FA step. Returns false — with the error already surfaced —
    /// when the keychain write failed; NEVER report success then.
    private func completeAuthentication(
        tokens: TokenPairData,
        knownEmail: String?,
        knownAnonymousId: String?,
        context: AuthContext
    ) async -> Bool {
        // A-L24: one retry before giving up -- a failure here right after a mint
        // orphans the account.
        guard SessionPersistence.saveWithRetry({
            keychain.save(accessToken: tokens.accessToken,
                          refreshToken: tokens.refreshToken,
                          email: knownEmail)
        }) else {
            error = "Could not securely store your session. Please try again."
            return false
        }
        // MR-2581: a new session, synchronously, before the await below.
        sessionEpoch &+= 1
        // A VPN that is not this account's ends before the session is used.
        onSignedIn?(LeftVPN.staysOn(for: tokens.accessToken, in: .standard))
        // L1 (review of #653): a refresh wait, backoff or retry the previous
        // session earned is not this one's, with or without a sign-out first.
        await api.beginSession()
        switch context {
        case .anonymousLogin, .anonymousCreate:
            // #485 review: with no number for THIS account (a registration
            // that did not return one), nothing is kept — never an older
            // account's number, which the save step would show as the new one.
            AnonymousNumberRecord.recordSignIn(anonymous: true, number: knownAnonymousId, in: keychain)
        case .emailLogin, .sso, .apple:
            // A previous anonymous account's ID must not survive into a
            // different identity on this device.
            AnonymousNumberRecord.recordSignIn(anonymous: false, number: nil, in: keychain)
        }
        KeptNumber.signedIn(isAnonymous: context == .anonymousLogin || context == .anonymousCreate, in: keychain)
        keptNumber = nil
        // Owner item 97: remember a Sign in with Apple session (and forget one
        // replaced by any other method), so deletion knows to re-authenticate
        // with Apple. /auth/me does not say whether an account is Apple-linked.
        keychain.setSignedInWithApple(context == .apple)
        // MR-179 (hold origin): a new session has filed nothing, whatever an
        // earlier one left in the keychain.
        heldDeletions.startSession()
        // Hydration — login NEVER blocks on the profile call: a failure still
        // lands on Home with `user == nil`.
        if let profile = try? await api.fetchProfile() {
            applyProfile(profile)
        } else {
            user = nil
            userEmail = knownEmail
        }
        requiresTwoFactor = false
        challengeToken = nil
        twoFactorCode = ""
        pendingEmail = nil
        pendingAnonymousId = nil
        error = nil
        failedEmailAttempts.removeAll()
        return true
    }

    private func applyProfile(_ profile: UserProfile) {
        user = profile
        // Never surface the synthetic anon_<id>@anonymous.local email.
        userEmail = profile.isAnonymous ? nil : profile.email
        AnonymousNumberRecord.recordProfile(isAnonymous: profile.isAnonymous,
                                            number: profile.anonymousAccountNumber,
                                            in: keychain)
        KeptNumber.signedIn(isAnonymous: profile.isAnonymous, in: keychain)
    }

    private func hydrateOnColdStart() async {
        do {
            try await loadProfile()
        } catch {
            // ONLY a definitive 401 (after APIClient's auto-refresh attempt)
            // ends the session; network errors / 5xx / timeouts keep the user
            // logged in.
            if logoutIfUnauthorized(error) { return }
        }
        await refreshStats()
    }

    private func refreshStatsInBackground() {
        Task { [weak self] in
            await self?.refreshStats()
        }
    }

    // MARK: - Local Rate Limit (email tab)

    private func secondsUntilLoginAllowed() -> Int? {
        let now = Date()
        failedEmailAttempts.removeAll { now.timeIntervalSince($0) >= 60 }
        guard failedEmailAttempts.count >= 5,
              let oldest = failedEmailAttempts.first else { return nil }
        return max(1, Int((60 - now.timeIntervalSince(oldest)).rounded(.up)))
    }

    private func recordFailedEmailLogin() {
        failedEmailAttempts.append(Date())
    }

    /// Did the SERVER receive these credentials, evaluate them, and refuse?
    ///
    /// Only that may feed the local lockout counter. The counter's whole purpose
    /// is to stop someone guessing a password at the login form; an attempt that
    /// never reached the backend guessed nothing, so counting it just penalises
    /// a user with bad signal.
    ///
    /// TRUE only for a definitive 401. Everything else is deliberately excluded:
    ///   * URLError (offline, DNS, timeout, pin-cancel) — never reached the server.
    ///   * `.invalidURL` / `.invalidResponse` — our own request/parse gave out.
    ///   * `.httpError(5xx)` and a 5xx `.serverMessage` — the backend fell over
    ///     mid-deploy; the password may well be correct.
    ///   * 429 — the SERVER's own brute-force limiter already refused, so it
    ///     never checked the password either, and it is the authoritative limit
    ///     regardless. Double-counting it here would stack a second, invisible
    ///     60 s lockout on top of the one the user is already serving.
    ///   * `.quantumKeyUnavailable` — connect-path only, never login.
    ///
    /// Note the check is on the HTTP STATUS, not on the message text. The backend
    /// answers a wrong password as 401 *with* a JSON body, so it arrives as
    /// `.serverMessage`, not `.httpError(401)` — classifying on `.httpError` alone
    /// would silently stop counting real guesses and leave the limiter dead. The
    /// message string is backend copy and must never be load-bearing.
    private static func isCredentialRejection(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        switch api {
        case .unauthorized:
            return true
        case .httpError(let code):
            return code == 401
        case .serverMessage(_, let status):
            return status == 401
        case .serverRefusal(_, let status, _, _):
            return status == 401
        case .invalidURL, .invalidResponse, .quantumKeyUnavailable, .unknownRequestField:
            return false
        }
    }

    // MARK: - Validation

    private static func isValidEmail(_ email: String) -> Bool {
        guard !email.isEmpty, email.count <= 254 else { return false }
        let pattern = #"^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,64}$"#
        return email.range(of: pattern, options: .regularExpression) != nil
    }

    private static func isCompleteTwoFactorCode(_ code: String) -> Bool {
        let c = code.trimmingCharacters(in: .whitespaces)
        if c.range(of: #"^\d{6}$"#, options: .regularExpression) != nil { return true }
        return c.range(of: #"^[0-9A-Fa-f]{4}(-?[0-9A-Fa-f]{4})+$"#,
                       options: .regularExpression) != nil
    }

    // MARK: - Token Expiry (cold-start routing)

    /// True iff the token parses as a JWT whose `exp` claim is in the future.
    /// Unparseable = expired — fail-safe: never route to Home on garbage.
    private static func isTokenLive(_ token: String?) -> Bool {
        guard let token, let expiry = TokenClaims.expiry(of: token) else { return false }
        return expiry > Date()
    }

    // MARK: - Error Mapping (spec §8)

    /// Map a login-path failure to user copy. Server text is sanitized first
    /// (blank / >200 chars / HTML / stack-trace fragments → fallback), then
    /// matched against the known-condition table.
    /// The shared mapping speaks for the email form. This form has no email.
    private static func anonymousLoginMessage(_ message: String) -> String {
        message == "Invalid email or password"
            ? "That account number or password isn't right"
            : message
    }

    private func mapAuthError(_ error: Error, fallback: String) -> String {
        // MR-2220: the server's own sentence, with no "Login failed:" prefix and
        // no substring re-mapping.
        if let refused = error as? RegistrationRefusedError { return refused.message }
        if let unverified = error as? EmailNotVerifiedError { return unverified.message }
        // SSOService errors already carry their exact user-facing copy.
        if let sso = error as? SSOService.SSOError {
            return sso.errorDescription ?? fallback
        }
        if let api = error as? APIError {
            switch api {
            case .serverMessage(let raw, _):
                let msg = Self.sanitizedServerMessage(raw, fallback: fallback)
                if msg == fallback { return fallback }
                // Client-minted sentinel (blank tokens in an ok response) —
                // show as-is, never with the "Login failed:" prefix.
                if msg == "Unexpected server response (no tokens)" { return msg }
                return Self.mapKnownMessage(msg)
            case .serverRefusal(let raw, let status, _, _):
                // Same shape as .serverMessage, but the server also named a
                // machine code. Status decides; the text is only a fallback.
                if status == 401 { return "Invalid email or password" }
                if status == 429 { return "Too many attempts. Please wait a moment." }
                let msg = Self.sanitizedServerMessage(raw ?? "", fallback: fallback)
                return msg == fallback ? fallback : Self.mapKnownMessage(msg)
            case .unauthorized:
                return "Invalid email or password"
            case .httpError(let code):
                if code == 401 { return "Invalid email or password" }
                if code == 429 { return "Too many attempts. Please wait a moment." }
                return "Login failed: Server error (\(code))"
            case .invalidURL, .invalidResponse, .quantumKeyUnavailable, .unknownRequestField:
                // quantumKeyUnavailable is raised only on the VPN connect path,
                // never during login — handled explicitly because the switch is
                // exhaustive, rather than adding a `default` that would silently
                // swallow future cases.
                return fallback
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed:
                return "No internet connection."
            case .cancelled, .secureConnectionFailed, .serverCertificateUntrusted,
                 .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot, .clientCertificateRejected:
                // .cancelled included: the pinning delegate cancels the
                // challenge on a pin mismatch, which surfaces as cancelled.
                return "Secure connection failed. Please update the app."
            default:
                return "Unable to reach server. Check your connection."
            }
        }
        return fallback
    }

    /// HTTP status an error arrived on, or nil when the client minted it
    /// (transport failure, unusable 2xx body). Classification for user copy is
    /// on THIS — never on the backend's message text, which changes without
    /// notice.
    static func httpStatus(of error: Error) -> Int? {
        guard let api = error as? APIError else { return nil }
        switch api {
        case .serverMessage(_, let status): return status
        case .serverRefusal(_, let status, _, _): return status
        case .httpError(let code): return code
        case .unauthorized: return 401
        case .unknownRequestField(_, _, let status): return status
        case .invalidURL, .invalidResponse, .quantumKeyUnavailable: return nil
        }
    }

    /// The backend's own words, when it explained itself and the text survives
    /// sanitisation (blank / >200 chars / HTML / stack-trace fragments -> nil).
    static func serverText(of error: Error) -> String? {
        guard let api = error as? APIError, case .serverMessage(let raw, _) = api else { return nil }
        let sentinel = "__birdo_unusable_server_message__"
        let cleaned = sanitizedServerMessage(raw, fallback: sentinel)
        return cleaned == sentinel ? nil : cleaned
    }

    /// The transport says there is no connection at all.
    static func isOffline(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private static func sanitizedServerMessage(_ raw: String, fallback: String) -> String {
        let msg = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty, msg.count <= 200 else { return fallback }
        if msg.lowercased().contains("<html")
            || msg.contains("Exception")
            || msg.contains("at ")
            || msg.contains("stackTrace") {
            return fallback
        }
        return msg
    }

    private static func mapKnownMessage(_ msg: String) -> String {
        let lower = msg.lowercased()
        if msg.contains("Invalid credentials") || msg.contains("401") {
            return "Invalid email or password"
        }
        if msg.contains("429") || lower.contains("too many") {
            return "Too many attempts. Please wait a moment."
        }
        if lower.contains("certificate") || lower.contains("ssl") || lower.contains("pinning") {
            return "Secure connection failed. Please update the app."
        }
        if lower.contains("unable to resolve host") || lower.contains("unknownhost") {
            return "No internet connection."
        }
        if lower.contains("network") || lower.contains("timeout") || lower.contains("failed to connect") {
            return "Unable to reach server. Check your connection."
        }
        return "Login failed: \(msg)"
    }

    /// Deletion-dialog error mapping (spec §7). Review of #688, N1: every
    /// sentence says "Nothing was deleted" where that is certain
    /// (`DeletionCopy`): a 4xx or 503 answer, or a request that never left.
    private static func mapDeleteError(_ error: Error) -> String {
        // MR-2627: a 429 with its wait, a 503 `step_up_unavailable`, the
        // handler's own 401 (M1), a stale token on a deletion that carried the
        // nonce. Nothing was deleted.
        if let failure = error as? DeletionStepUpFailure { return failure.userMessage }
        if let failure = error as? DeletionAppleNonceFailure { return failure.userMessage }
        if let api = error as? APIError {
            switch api {
            case .serverMessage(let msg, let status):
                // 429 by STATUS first: the two-factor limiter (owner item 85)
                // answers with copy of its own, which must not fall through to
                // the generic failure.
                if status == 429 { return DeletionCopy.tooManyAttempts }
                if msg.lowercased().contains("password") { return DeletionCopy.incorrectPassword }
                if msg.contains("429") || msg.lowercased().contains("too many") {
                    return DeletionCopy.tooManyAttempts
                }
                return DeletionCopy.failed(status: status)
            case .serverRefusal(let msg, let status, _, _):
                if status == 401 { return DeletionCopy.incorrectPassword }
                if status == 429 { return DeletionCopy.tooManyAttempts }
                if (msg ?? "").lowercased().contains("password") { return DeletionCopy.incorrectPassword }
                return DeletionCopy.failed(status: status)
            case .unauthorized:
                return DeletionCopy.incorrectPassword
            case .httpError(let code):
                if code == 401 { return DeletionCopy.incorrectPassword }
                if code == 429 { return DeletionCopy.tooManyAttempts }
                return DeletionCopy.failed(status: code)
            case .invalidURL, .quantumKeyUnavailable, .unknownRequestField:
                // Nothing was sent, or the server refused the request (400).
                // quantumKeyUnavailable cannot arise from account deletion — it is
                // raised only on the VPN connect path — but the switch is
                // exhaustive, so it is handled explicitly rather than via a
                // `default` that would silently swallow future cases here too.
                return DeletionCopy.nothingSent
            case .invalidResponse:
                // An answer that is not HTTP: the outcome is not known.
                return DeletionCopy.failed(status: nil)
            }
        }
        if error is URLError {
            // Only the errors that prove the request never left get here
            // (AccountDeletion.route sends the lost answers elsewhere).
            return DeletionCopy.unreachable
        }
        return DeletionCopy.failed(status: nil)
    }
}
