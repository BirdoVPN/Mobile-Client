import Foundation

/// The pure, testable half of the App Store in-app-purchase rail.
///
/// WHY THIS FILE IS FOUNDATION-ONLY. Everything here is compiled into the
/// un-hosted `BirdoVPNTests` bundle (iosApp/project.yml), so the product-to-plan
/// mapping, the storefront state machine and — above all — the classification
/// of the server's refusals can be asserted on CI without StoreKit, an app
/// host, a sandbox Apple ID or a network. `StoreKitService.swift` holds the
/// half that genuinely needs StoreKit and does as little thinking as possible.
///
/// ── Why in-app purchase exists at all ────────────────────────────────────
/// App Store Review rejected iOS 1.4.20 and macOS 1.4.22 on 21 Aug 2026 under
/// Guideline 3.1.1: "the app accesses digital content purchased outside the
/// app, such as VPN service, but that content isn't available to purchase
/// using In-App Purchase." 3.1.1 is about what the app DOES, not what it says,
/// so removing the purchase CTA (which is what the previous round did) could
/// never satisfy it — the app still unlocks a web-bought entitlement. The only
/// resolution is to sell the subscription through StoreKit as well, which is
/// what this rail is.

// MARK: - Product catalogue

/// Billing period of a Birdo App Store product.
enum StoreBillingPeriod: String, Equatable, Sendable, CaseIterable {
    case monthly
    case yearly

    /// Suffix rendered next to a StoreKit-localised price. Never hardcode the
    /// price itself — `Product.displayPrice` is the only honest source, since
    /// Apple sets it per storefront and per price tier.
    var priceSuffix: String {
        switch self {
        case .monthly: return "/mo"
        case .yearly:  return "/yr"
        }
    }

    var renewalSentence: String {
        switch self {
        case .monthly: return "Renews every month until cancelled."
        case .yearly:  return "Renews every year until cancelled."
        }
    }
}

/// MR-2383 review (L2): a plan's price as its amount and its period, so the
/// paywall can let the period ("/yr") move to its own line under the amount
/// instead of cutting the label or breaking it mid-word at the accessibility
/// sizes. A truncated period reads as unclear pricing (App Review 3.1.2). A
/// StoreKit price arrives as the two parts; a catalogue fallback ("£38/yr",
/// "Free") is split at its first "/".
struct StorePriceParts: Equatable, Sendable {
    let amount: String
    let period: String

    init(amount: String, period: String) {
        self.amount = amount
        self.period = period
    }

    init(label: String) {
        if let slash = label.firstIndex(of: "/") {
            amount = String(label[..<slash])
            period = String(label[slash...])
        } else {
            amount = label
            period = ""
        }
    }

    /// The price on one line, as it was shown before.
    var whole: String { amount + period }
}

/// Whether the App Store may offer to SELL a plan (or change one) to the
/// signed-in account.
///
/// Audit 2026-09-29, A-9 / A-16: the paywall offered "Subscribe" to accounts
/// already paying on another rail — the website (Polar), Google Play, or a
/// voucher — which starts a second, separate subscription. A paid plan is
/// managed where it was bought; the App Store only sells to an account that is
/// free here, or changes a plan the App Store itself sold.
///
/// Mirrors Android's `StorePurchaseGate` (PlayStoreCatalog.kt) exactly.
enum StorePurchaseGate {
    /// The backend's EntitlementSource values (entitlement-resolver.ts).
    static let sourceWeb = "WEB"
    static let sourceAppStore = "APPLE_APP_STORE"
    static let sourceGooglePlay = "GOOGLE_PLAY"
    static let sourceFreeFloor = "FREE_FLOOR"

    /// True when the account's paid plan was bought somewhere other than
    /// `thisStore`, so this store must not offer a purchase.
    ///
    /// - Parameters:
    ///   - plan: the server's resolved plan (`/vpn/stats`); RECON is free.
    ///   - source: the server's winning entitlement source, when it reports one.
    ///   - liveSources: every rail entitling the account, when reported.
    ///   - thisStore: `sourceAppStore` or `sourceGooglePlay`.
    ///   - thisStoreOwnsSubscription: whether this device's store account owns
    ///     a Birdo subscription right now — the fallback when the server says
    ///     nothing about sources.
    static func paidElsewhere(plan: String?,
                              source: String?,
                              liveSources: [String]?,
                              thisStore: String,
                              thisStoreOwnsSubscription: Bool) -> Bool {
        guard let plan = plan?.trimmingCharacters(in: .whitespaces), !plan.isEmpty,
              plan.uppercased() != "RECON" else { return false }
        let live = (liveSources ?? [])
            .map { $0.uppercased() }
            .filter { !$0.isEmpty && $0 != sourceFreeFloor }
        if !live.isEmpty { return live.contains { $0 != thisStore } }
        if let winner = source?.uppercased(), !winner.isEmpty, winner != sourceFreeFloor {
            return winner != thisStore
        }
        return !thisStoreOwnsSubscription
    }
}

/// What to do with the purchase a guest started before signing in, once the
/// session exists (MR-2120).
///
/// `StoreKitService.resumePendingPurchase()` runs straight after sign-in, while
/// the plan refresh is still in flight. It used to ask StoreKit only whether
/// THIS Apple ID already owned the product, so the `StorePurchaseGate` above,
/// applied only by the subscription screen, never ran: a guest who tapped
/// "Sign in to subscribe" and signed into an account already paid on the web,
/// on Google Play or by a voucher was shown the App Store payment sheet for a
/// second subscription. The resume now waits for a forced plan refresh and
/// asks the same gate, here, where it can be tested.
///
/// Android has no twin to fix: a signed-out tap there only opens sign-in, and
/// a purchase starts only from `startPlayPurchase`, which applies the gate to
/// the plan the screen holds at that moment.
enum PendingPurchaseResume: Equatable {
    /// Open the App Store payment sheet.
    case purchase
    /// This Apple ID already owns the product (sign-in just linked it):
    /// nothing to buy, nothing to say.
    case alreadyOwned
    /// The plan could not be fetched. A payment sheet is not opened blind; the
    /// user is told to tap Subscribe again.
    case planUnknown
    /// The account's paid plan was bought elsewhere: cancelled, with a notice
    /// naming where it is managed.
    case paidElsewhere

    /// - Parameters:
    ///   - productAlreadyOwned: StoreKit's current entitlements include the
    ///     pending product.
    ///   - planFetched: the forced `/vpn/stats` refresh answered. When false,
    ///     `plan`, `source` and `liveSources` are not consulted.
    ///   - thisStoreOwnsSubscription: `StoreKitService.ownsStoreSubscription`.
    static func decide(productAlreadyOwned: Bool,
                       planFetched: Bool,
                       plan: String?,
                       source: String?,
                       liveSources: [String]?,
                       thisStoreOwnsSubscription: Bool) -> PendingPurchaseResume {
        if productAlreadyOwned { return .alreadyOwned }
        guard planFetched else { return .planUnknown }
        if StorePurchaseGate.paidElsewhere(plan: plan,
                                           source: source,
                                           liveSources: liveSources,
                                           thisStore: StorePurchaseGate.sourceAppStore,
                                           thisStoreOwnsSubscription: thisStoreOwnsSubscription) {
            return .paidElsewhere
        }
        return .purchase
    }

    /// The banner for a resume that did not open the sheet; nil when there is
    /// nothing to say.
    static func notice(for decision: PendingPurchaseResume,
                       source: String?,
                       liveSources: [String]?) -> String? {
        switch decision {
        case .purchase, .alreadyOwned:
            return nil
        case .planUnknown:
            return "Birdo could not confirm this account's plan, so the App Store purchase was not "
                + "started. Open Subscription and tap Subscribe again."
        case .paidElsewhere:
            return "Your plan is already active on this account and is managed "
                + managedWhere(source: source, liveSources: liveSources)
                + ". The App Store purchase was not started, so you are not billed twice."
        }
    }

    /// Where a plan bought outside the App Store is managed, from the rail the
    /// server reports. A live rail other than the App Store wins, as in
    /// `StorePurchaseGate`; a voucher or an unknown rail is "where you bought it".
    static func managedWhere(source: String?, liveSources: [String]?) -> String {
        let live = (liveSources ?? []).map { $0.uppercased() }.first {
            !$0.isEmpty && $0 != StorePurchaseGate.sourceFreeFloor && $0 != StorePurchaseGate.sourceAppStore
        }
        switch live ?? source?.uppercased() ?? "" {
        case StorePurchaseGate.sourceGooglePlay: return "in Google Play"
        case StorePurchaseGate.sourceWeb: return "on the Birdo website"
        default: return "where you bought it"
        }
    }
}

/// The four auto-renewable subscriptions Birdo sells on the App Store.
///
/// These identifiers are PROVISIONAL. They mirror `DEFAULT_APPLE_PRODUCT_PLANS`
/// in birdo-web's backend (`backend/src/payments/apple/apple-notification.ts`),
/// which is the authority for what a product id entitles. They do not yet
/// exist in App Store Connect — the Paid Applications Agreement is not active,
/// so `Product.products(for:)` returns EMPTY against the real App Store and
/// the whole rail is developed against `iosApp/BirdoVPN.storekit` instead.
/// If a product id is ever renamed it must change in BOTH repos, or the server
/// answers STORE_PRODUCT_UNMAPPED and the purchase unlocks nothing.
enum BirdoStoreProduct: String, CaseIterable, Sendable {
    case operativeMonthly = "app.birdo.vpn.operative.monthly"
    case operativeYearly  = "app.birdo.vpn.operative.yearly"
    case sovereignMonthly = "app.birdo.vpn.sovereign.monthly"
    case sovereignYearly  = "app.birdo.vpn.sovereign.yearly"

    /// Plan slug the backend grants for this product. The client uses it only
    /// to decide which card a product belongs on — the ENTITLEMENT always
    /// comes from the server's own mapping, never from this value.
    var planSlug: String {
        switch self {
        case .operativeMonthly, .operativeYearly: return "OPERATIVE"
        case .sovereignMonthly, .sovereignYearly: return "SOVEREIGN"
        }
    }

    var period: StoreBillingPeriod {
        switch self {
        case .operativeMonthly, .sovereignMonthly: return .monthly
        case .operativeYearly, .sovereignYearly:   return .yearly
        }
    }

    /// Every identifier, in a stable order, for `Product.products(for:)`.
    static var allIdentifiers: [String] { allCases.map(\.rawValue) }

    /// The product for a plan card plus billing toggle, or nil when that
    /// combination is not sold (RECON is free and has no product at all).
    static func product(plan: String, period: StoreBillingPeriod) -> BirdoStoreProduct? {
        let slug = plan.uppercased()
        return allCases.first { $0.planSlug == slug && $0.period == period }
    }

    /// Reverse lookup for an identifier that came back from StoreKit or from a
    /// transaction. Unknown ids return nil rather than guessing a plan — an
    /// id we do not recognise is exactly the case the server refuses with
    /// STORE_PRODUCT_UNMAPPED, and guessing here would paint a plan the user
    /// does not have.
    static func from(identifier: String) -> BirdoStoreProduct? {
        BirdoStoreProduct(rawValue: identifier)
    }
}

// MARK: - Storefront state

/// What the purchase UI shows. Exists so "no products resolved" can never
/// render as an empty list that looks like a broken screen, and so no state is
/// a spinner with no way out.
///
/// THE CASE THAT MATTERS TODAY is `.unavailable`. Until the Paid Applications
/// Agreement is active there are no products in App Store Connect, so a real
/// device gets an EMPTY array back — not an error. An empty array must
/// therefore be a first-class, explained state.
enum StorefrontState: Equatable, Sendable {
    /// Products are being fetched. The UI must pair this with a deadline —
    /// see `loadDeadlineSeconds`.
    case loading
    /// At least one product resolved; the cards are purchasable.
    case ready
    /// The fetch finished (or timed out) and nothing is purchasable. Carries
    /// the honest explanation to show the user.
    case unavailable(String)

    /// Hard ceiling on the spinner. `Product.products(for:)` can hang behind a
    /// captive portal or a wedged storefront, and a purchase screen that spins
    /// forever is indistinguishable from a broken app to App Review.
    static let loadDeadlineSeconds: Double = 15

    /// Shown when StoreKit answered normally but returned no products. This is
    /// the expected state on the App Store today, so the copy must not read
    /// like a crash — and must not promise a date we do not control.
    static let noProductsMessage =
        "Subscriptions can't be purchased in the app just yet — the App Store has no Birdo "
        + "products to offer on this device. Nothing is wrong with your account, and anything "
        + "you already pay for still works. Please try again after the next update."

    /// Shown when the fetch itself failed (offline, storefront error, timeout).
    static let loadFailedMessage =
        "Couldn't reach the App Store to load subscription prices. Check your connection and "
        + "try again."

    /// The single decision point, kept pure so every branch is testable.
    ///
    /// - Parameters:
    ///   - isLoading: a fetch is in flight.
    ///   - hasAttempted: at least one fetch has completed, successfully or not.
    ///     Distinguishes "not asked yet" from "asked and got nothing".
    ///   - productCount: how many products StoreKit actually returned.
    ///   - loadFailed: the fetch threw or hit the deadline.
    static func decide(isLoading: Bool,
                       hasAttempted: Bool,
                       productCount: Int,
                       loadFailed: Bool) -> StorefrontState {
        // A stale-but-good catalogue beats a spinner: if we already have
        // products, a background refresh must not blank the screen.
        if productCount > 0 { return .ready }
        if isLoading { return .loading }
        if !hasAttempted { return .loading }
        return .unavailable(loadFailed ? loadFailedMessage : noProductsMessage)
    }
}

// MARK: - Server refusals

/// How `POST /payments/store/apple/link` answered.
///
/// Classification is on the HTTP STATUS and the backend's `details.code` ONLY
/// — never on the message text, which is copy that changes without notice
/// (the same rule `AnonymousCreateFailure` already follows).
///
/// The codes come from `AppleStoreService` on birdo-web's
/// `feat/store-entitlement-rail`:
///   409 STORE_TRANSACTION_ALREADY_LINKED  (reason ALREADY_OWNED |
///                                          PURCHASED_ON_ANOTHER_ACCOUNT)
///   409 STORE_TRANSACTION_NOT_PURCHASED   (reason FAMILY_SHARED | UNKNOWN)
///   409 STORE_PRODUCT_UNMAPPED
///   401 APPLE_JWS_INVALID                 (reason from AppleJwsError)
///
/// ⚠️ APPLE_JWS_INVALID arrives on a 401, NOT a 409 — `linkTransaction` throws
/// `UnauthorizedException` when Apple's signature does not verify
/// (apple-store.service.ts:552). A 401 on this endpoint therefore has TWO
/// meanings, and only the code tells them apart: with a code it is Apple's
/// JWS being rejected, without one it is the JWT guard and the Birdo session.
/// Classifying a coded 401 as `.needsSignIn` would tell an already-signed-in
/// user to sign in — see `APIClient.performRequest`, which for the same reason
/// must not launder a coded 401 into a token refresh.
enum StoreLinkRefusal: Equatable, Sendable {
    /// This App Store subscription belongs to a DIFFERENT Birdo account. The
    /// account-sharing refusal. Not an error to retry — a decision to explain.
    case alreadyLinkedToAnotherAccount
    /// Apple says the presenter did not buy it (Family Sharing, or an
    /// ownership type nobody has taught the backend about).
    case notThePurchaser
    /// The backend does not map this product id to a plan.
    case productUnmapped
    /// Apple's signature on the transaction did not verify against the
    /// server's trust anchors, or the JWS was not for this bundle id / this
    /// environment. NOTHING the user can do — a bundle-id, trust-anchor or
    /// sandbox-vs-production mismatch is the single most likely first-contact
    /// failure in sandbox, and it is a Birdo-side configuration fault.
    case jwsInvalid
    /// No usable session. The purchase is safe; it just cannot be bound yet.
    case needsSignIn
    /// The rail's 20-per-60s bucket. Genuinely transient.
    case rateLimited
    /// Everything else: 5xx, transport failures, unparseable answers.
    case transient

    /// Classify a failed /link call.
    ///
    /// - Parameters:
    ///   - status: HTTP status, or nil when the client minted the failure
    ///     (transport error, unusable 2xx body).
    ///   - code: the backend's `details.code`, when it sent one.
    static func classify(status: Int?, code: String?) -> StoreLinkRefusal {
        // The code is authoritative when present — it is the field the backend
        // added precisely so a client would not have to guess from a status.
        switch code {
        case "STORE_TRANSACTION_ALREADY_LINKED": return .alreadyLinkedToAnotherAccount
        case "STORE_TRANSACTION_NOT_PURCHASED":  return .notThePurchaser
        case "STORE_PRODUCT_UNMAPPED":           return .productUnmapped
        case "APPLE_JWS_INVALID":                return .jwsInvalid
        default: break
        }
        switch status {
        case 401, 403: return .needsSignIn
        case 429:      return .rateLimited
        // A 409 whose code we do not recognise is still a CONFLICT: the server
        // decided, and repeating the identical request gets the identical
        // answer. Treat it as terminal rather than retrying into a wall.
        case 409:      return .alreadyLinkedToAnotherAccount
        default:       return .transient
        }
    }

    /// Is another attempt with the same transaction pointless?
    ///
    /// This is what stops the account-sharing 409 from becoming a retry loop:
    /// terminal refusals are recorded once and never re-presented for the rest
    /// of the app session.
    var isTerminal: Bool {
        switch self {
        case .alreadyLinkedToAnotherAccount, .notThePurchaser, .productUnmapped, .jwsInvalid:
            return true
        case .needsSignIn, .rateLimited, .transient:
            return false
        }
    }

    /// Should the transaction be `finish()`ed on this outcome?
    ///
    /// ALWAYS FALSE. A transaction is finished only once the server has
    /// ACCEPTED it. Leaving a refused one unfinished means Apple re-presents
    /// it on the next launch, so the day a support ownership-transfer happens
    /// the entitlement binds itself with no further action from the user —
    /// and, because it is exactly one re-presentation per launch rather than a
    /// loop, it costs one request, not a rate-limit ban. Suppressing repeats
    /// WITHIN a session is `isTerminal`'s job, not `finish()`'s.
    var shouldFinishTransaction: Bool { false }

    /// Fallback copy, used only when the server did not explain itself. When
    /// it did, show ITS message — those strings were written for these exact
    /// cases (the "you bought this on a different Birdo account" one in
    /// particular names the way out, including the support transfer).
    var fallbackMessage: String {
        switch self {
        case .alreadyLinkedToAnotherAccount:
            return "This App Store subscription is already linked to a different Birdo account. "
                + "Sign in to that account to use it, or contact support and we can transfer it."
        case .notThePurchaser:
            return "Birdo can only activate an App Store subscription for the person who bought "
                + "it, so this one has not been added to your account."
        case .productUnmapped:
            return "Birdo does not recognise this App Store product yet. Your purchase is safe — "
                + "please contact support and we will activate it."
        case .jwsInvalid:
            return "Birdo could not verify this App Store purchase with Apple. This is a problem "
                + "on Birdo's side, not with your account or your payment — nothing is wrong at "
                + "your end and there is nothing to sign in to. Your purchase is safe; please "
                + "contact support and we will activate it."
        case .needsSignIn:
            return "Sign in to Birdo to add this subscription to your account. Your purchase is "
                + "safe: tap Restore Purchases once you are signed in."
        case .rateLimited:
            return "Too many requests in a row. Your purchase is safe — wait a minute, then tap "
                + "Restore Purchases."
        case .transient:
            return "Your purchase went through, but Birdo could not confirm it just now. Your "
                + "purchase is safe — tap Restore Purchases to try again."
        }
    }

    /// Tone for the banner. A refusal the user cannot act on is not an alarm.
    var isAlarming: Bool {
        switch self {
        // `.jwsInvalid` is deliberately calm. It is not actionable by the
        // user, their money is not at risk, and the previous behaviour — a red
        // "Sign in" banner shown to an already-signed-in user on every launch
        // and every Restore tap — was the worst possible reading of it.
        case .alreadyLinkedToAnotherAccount, .notThePurchaser, .jwsInvalid: return false
        default: return true
        }
    }
}

// MARK: - Restore outcome

/// What "Restore Purchases" found. Apple REQUIRES a visible restore control
/// for auto-renewable subscriptions, and it must say something in every case —
/// including the common one where there is nothing to restore.
enum StoreRestoreOutcome: Equatable, Sendable {
    /// n entitlements were found and accepted by the server.
    case restored(Int)
    /// StoreKit reported no current entitlements for this Apple ID.
    case nothingToRestore
    /// Entitlements were found but the server refused them.
    case refused(String)
    /// Could not talk to the server.
    case failed(String)

    static let nothingToRestoreMessage =
        "No Birdo subscription was found for this Apple Account. If you bought one with a different "
        + "Apple Account, sign in to that one in the App Store and try again."

    var message: String {
        switch self {
        case .restored(let count):
            return count == 1
                ? "Your subscription has been restored to this account."
                : "\(count) subscriptions have been restored to this account."
        case .nothingToRestore: return Self.nothingToRestoreMessage
        case .refused(let text): return text
        case .failed(let text):  return text
        }
    }

    var isSuccess: Bool {
        if case .restored = self { return true }
        return false
    }
}

// MARK: - Banner model

/// One transient message for the purchase UI. Explicit init: the memberwise
/// one would not exist usefully once `id` is defaulted, and the component
/// structs in this app declare theirs by convention.
struct StoreNotice: Identifiable, Equatable {
    enum Kind: Equatable {
        case success
        case info
        case error
    }

    let id: UUID
    let kind: Kind
    let text: String

    init(id: UUID = UUID(), kind: Kind, text: String) {
        self.id = id
        self.kind = kind
        self.text = text
    }

    static func success(_ text: String) -> StoreNotice { StoreNotice(kind: .success, text: text) }
    static func info(_ text: String) -> StoreNotice { StoreNotice(kind: .info, text: text) }
    static func error(_ text: String) -> StoreNotice { StoreNotice(kind: .error, text: text) }
}

/// The account is paying for the same service on two rails at once. Returned
/// by /link rather than emailed, because an anonymous account has no email —
/// and that is exactly the kind of account this happens to.
struct AppleDuplicateBilling: Decodable, Sendable, Equatable {
    /// "WEB" | "APPLE_APP_STORE" | ... — the OTHER rail, not this one.
    let otherSource: String
    let otherPlan: String
    let otherPeriodEnd: String?
    /// Server-authored, and the only string to show: it already names the
    /// plan, the renewal date and where to cancel.
    let message: String
}

// MARK: - What the app learned for the signed-in account

/// The purchase screen's two banners and the refusals of `/link`, for ONE
/// Birdo account.
///
/// `signedOut()` forgets all of it, so the next account on this device starts
/// as after a fresh start of the app. Kept, a refusal the last account earned
/// (a 409 "linked to another account") would make the app skip the next
/// account's own subscription without asking, and the next account would see
/// where the last one is billed. Android: `PlayBillingManager.onSignedOut()`.
///
/// An answer can arrive after the account that asked has signed out. So each
/// one names the `session` it was asked in, and one from an earlier session
/// records nothing.
///
/// A refusal is shown only where the caller announces (`announce`): the user's
/// own purchase. The transaction listener, the sweep at sign-in and Restore,
/// which shows its own outcome, do not.
struct StoreAccountState: Equatable, Sendable {
    /// Counts the sign-outs seen by this process.
    private(set) var session = 0

    /// One banner at a time; the newest wins.
    var notice: StoreNotice?

    /// Set when the server reports the account is ALSO paying on another rail.
    var duplicateBilling: AppleDuplicateBilling?

    /// Text of the most recent refusal, so a sweep can report the first one it
    /// hit.
    private(set) var lastRefusalText: String?

    /// `originalID`s the server has refused for a reason that will not change
    /// by asking again (`StoreLinkRefusal.isTerminal`). Suppresses repeats FOR
    /// THIS SESSION ONLY: the transaction is deliberately left unfinished, so
    /// Apple re-presents it on the next launch and a support ownership-transfer
    /// binds itself with no further action from the user. See
    /// `StoreLinkRefusal.shouldFinishTransaction`.
    private var terminallyRefused: Set<UInt64> = []

    /// Whether asking again for this transaction is pointless in this session.
    func isRefused(_ originalID: UInt64) -> Bool {
        terminallyRefused.contains(originalID)
    }

    /// Restore: the user asked to try again, every transaction included.
    mutating func forgetRefusals() {
        terminallyRefused.removeAll()
    }

    /// The session ended: a sign-out, a deleted account, or a session that
    /// died.
    mutating func signedOut() {
        let next = session + 1
        self = StoreAccountState()
        session = next
    }

    /// The server accepted a transaction asked about in session `asked`.
    mutating func linked(duplicate: AppleDuplicateBilling?, success: StoreNotice?, asked: Int) {
        guard asked == session else { return }
        lastRefusalText = nil
        if let duplicate { duplicateBilling = duplicate }
        if let success { notice = success }
    }

    /// The server refused a transaction asked about in session `asked`.
    mutating func refused(_ refusal: StoreLinkRefusal, originalID: UInt64, message: String,
                          announce: Bool, asked: Int) {
        // The buyer still hears what happened to the purchase just made.
        if announce { notice = refusal.isAlarming ? .error(message) : .info(message) }
        guard asked == session else { return }
        if refusal.isTerminal { terminallyRefused.insert(originalID) }
        lastRefusalText = message
    }

    /// The outcome of a Restore begun in session `asked`.
    mutating func restored(_ outcome: StoreNotice, asked: Int) {
        guard asked == session else { return }
        notice = outcome
    }

    /// Not sent to the server at all: unverified, or nobody is signed in.
    mutating func notSent(_ notice: StoreNotice, announce: Bool) {
        lastRefusalText = notice.text
        if announce { self.notice = notice }
    }
}

// MARK: - Which of the listener's transactions the server hears about

/// Whether a transaction from `Transaction.updates` still gives something.
///
/// The listener also gets transactions that are over: a month that ended while
/// the app was closed, the plan an upgrade replaced, a refund. Every one of
/// them has the `originalID` of the subscription that runs now, so it must not
/// be handed in as news about it.
///
/// Nothing is lost by leaving one out, also when the phone's clock is wrong or
/// a renewal payment is being retried: what StoreKit still counts is in
/// `Transaction.currentEntitlements`, finished or not, and the app sends that
/// after each start and with Restore Purchases.
enum StoreUpdateRule {
    static func stillCounts(isUpgraded: Bool, expirationDate: Date?, revocationDate: Date?, now: Date) -> Bool {
        if isUpgraded || revocationDate != nil { return false }
        guard let expirationDate else { return true }
        return expirationDate > now
    }
}
