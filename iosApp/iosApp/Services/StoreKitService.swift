import Foundation
import StoreKit

/// StoreKit 2 in-app purchase rail — the half that genuinely needs StoreKit.
///
/// Every decision this file could make instead lives in `StoreCatalog.swift`,
/// which is Foundation-only and unit tested. What is left here is I/O:
/// fetching products, driving `Product.purchase`, listening to
/// `Transaction.updates`, and handing signed transactions to the server.
///
/// ── The contract with the server (birdo-web, feat/store-entitlement-rail) ──
///   1. POST /payments/store/apple/purchase-token  -> the SERVER mints the
///      appAccountToken. Never invent one client-side.
///   2. Product.purchase(options: [.appAccountToken(minted)])
///   3. The result must be `.verified`. An `.unverified` result is never sent
///      to the server and never trusted.
///   4. POST /payments/store/apple/link with the JWS. The body carries no
///      plan, price or expiry — the server decides from Apple's signature.
///   5. Only then transaction.finish().
///
/// Renewals, refunds and revocations arrive at the server directly from Apple
/// (POST .../notifications, App Store Server Notifications V2), so this client
/// never polls for them. It does still need `Transaction.updates`: Ask-to-Buy
/// approvals, Family Sharing changes, purchases made on another device and
/// renewals that happen while the app is open all surface there, and a
/// purchase completed outside our own `purchase()` call is otherwise never
/// seen by this process at all. What is already over when it surfaces there is
/// finished and not sent (`StoreUpdateRule`).
@MainActor
final class StoreKitService: ObservableObject {
    static let shared = StoreKitService()

    // MARK: - Published state

    /// Products StoreKit resolved, in catalogue order. EMPTY is a normal,
    /// expected state today — see `storefront`.
    @Published private(set) var products: [Product] = []

    /// The product a signed-out user tried to buy, held across the sign-in
    /// sheet so the purchase can finish by itself.
    ///
    /// APPLE 2.1(b), 2026-09-29: "no payment sheet triggered to complete
    /// payment". Reproduced from the review notes' own route. `purchase()`
    /// required a session, so a guest tapping "Sign in to subscribe" raised the
    /// sign-in sheet and RETURNED. On success ContentView also sets
    /// `selectedTab = .home`, so the subscription screen was dismissed as well.
    /// The reviewer was left on the Connect tab with no App Store sheet and no
    /// way to see that the button had silently become "Subscribe". Telling them
    /// to tap twice is not a fix; the second tap has to happen on its own.
    private var pendingPurchaseProductId: String?

    /// What the purchase UI should render. Never a bare empty list, never an
    /// unbounded spinner.
    @Published private(set) var storefront: StorefrontState = .loading

    /// Identifier of the product currently being bought, for a per-card
    /// spinner. nil when idle.
    @Published private(set) var purchasingProductId: String?

    @Published private(set) var isRestoring = false

    /// What was learned for the signed-in account: the two banners below and
    /// the refusals (`StoreAccountState`, unit tested).
    @Published private var account = StoreAccountState()

    /// One banner at a time; the newest wins.
    var notice: StoreNotice? {
        get { account.notice }
        set { account.notice = newValue }
    }

    /// Why the user's own purchase brought no plan. `PurchaseAnswerAlert` shows
    /// it over every screen; nil once it is dismissed.
    var purchaseAnswer: PurchaseAnswer? {
        get { account.purchaseAnswer }
        set { account.purchaseAnswer = newValue }
    }

    /// Set when the server reports the account is ALSO paying on another rail.
    /// Must be rendered — it tells the user they are being billed twice and
    /// where to cancel. Sticky until dismissed or signed out: it is about money.
    var duplicateBilling: AppleDuplicateBilling? {
        get { account.duplicateBilling }
        set { account.duplicateBilling = newValue }
    }

    /// Whether this Apple ID currently owns a Birdo subscription, from the
    /// latest `Transaction.currentEntitlements` sweep. Feeds
    /// `StorePurchaseGate`: a paid plan the App Store does not know about was
    /// bought elsewhere, and must not be sold a second time here. False until
    /// the first sweep answers, which hides purchase buttons from a paid
    /// account for that moment — the safe direction.
    @Published private(set) var ownsStoreSubscription = false

    // MARK: - Collaborators (injected so nothing here reaches for a singleton)

    /// True when there is a usable Birdo session. Purchasing REQUIRES one: the
    /// server binds the purchase to an account, and there is no account to
    /// bind to otherwise.
    ///
    /// `@MainActor` on the closure type is load-bearing under Swift 6 strict
    /// concurrency: every collaborator these hooks touch (AuthViewModel,
    /// VpnViewModel) is main-actor isolated, so a plain `() -> Void` could not
    /// legally call any of them at the assignment site.
    var isSignedIn: @MainActor () -> Bool = { false }

    /// Raise the point-of-use sign-in sheet (the 5.1.1(v) guest-shell one).
    var requestSignIn: @MainActor () -> Void = {}

    /// Called after the server ACCEPTS an entitlement, so the plan snapshot
    /// (`/vpn/stats`) is re-fetched and every plan gate in the app opens.
    var onEntitlementChanged: @MainActor () -> Void = {}

    /// The account's plan, fetched NOW, past the 30 s cache; nil when it could
    /// not be fetched. `resumePendingPurchase()` awaits it before the "paid
    /// elsewhere" gate (MR-2120). The default answers nil, which cancels a
    /// resumed purchase rather than opening the payment sheet blind.
    var fetchPlanNow: @MainActor () async -> VpnStats? = { nil }

    private let api: APIClient

    // MARK: - Internals

    private var updatesTask: Task<Void, Never>?
    private var hasAttemptedLoad = false
    private var lastLoadFailed = false
    private var isLoadingProducts = false

    init(api: APIClient = .shared) {
        self.api = api
    }

    deinit {
        updatesTask?.cancel()
    }

    // MARK: - Lifecycle

    /// Start the long-lived transaction listener and load the catalogue.
    /// Idempotent — safe to call from `.onAppear` / `.task` on every render.
    ///
    /// The listener is NOT optional and NOT tied to any screen: it must be
    /// running before the first `purchase()` so an Ask-to-Buy approval that
    /// lands minutes later is still linked, and so a purchase made on another
    /// device reaches the server from here too.
    func start() {
        if updatesTask == nil {
            updatesTask = Task { [weak self] in
                for await update in Transaction.updates {
                    guard let self else { return }
                    await self.receive(update)
                }
            }
        }
        Task { await loadProducts() }
        Task { await refreshOwnership() }
    }

    /// One transaction from the listener. One that is over (replaced by an
    /// upgrade, ended, refunded or revoked) says nothing about the subscription
    /// that runs now, so the server is not told. It is finished, or StoreKit
    /// would bring it back at every launch. After a refund the plan is fetched
    /// again: the server hears of the refund from Apple, the screen from the
    /// server.
    private func receive(_ update: VerificationResult<Transaction>) async {
        if case .verified(let transaction) = update,
           !StoreUpdateRule.stillCounts(isUpgraded: transaction.isUpgraded,
                                        expirationDate: transaction.expirationDate,
                                        revocationDate: transaction.revocationDate,
                                        now: Date()) {
            await transaction.finish()
            if transaction.revocationDate != nil { onEntitlementChanged() }
            return
        }
        await ingest(update, announce: false)
    }

    /// Re-read whether this Apple ID owns a current Birdo subscription.
    /// Cheap (local StoreKit state); called at start, after a purchase and
    /// after a restore, and by the subscription screen when it appears.
    func refreshOwnership() async {
        var owns = false
        let now = Date()
        for await entitlement in Transaction.currentEntitlements {
            guard case .verified(let transaction) = entitlement,
                  BirdoStoreProduct.from(identifier: transaction.productID) != nil,
                  transaction.revocationDate == nil else { continue }
            if let expiry = transaction.expirationDate, expiry < now { continue }
            owns = true
            break
        }
        ownsStoreSubscription = owns
    }

    /// Re-present anything StoreKit still considers current. Called when a
    /// session appears (sign-in, or an anonymous account being minted), which
    /// is the moment a purchase made while signed out can finally be bound.
    func linkExistingEntitlementsAfterSignIn() async {
        guard isSignedIn() else { return }
        var linked = 0
        for await entitlement in Transaction.currentEntitlements {
            if await ingest(entitlement, announce: false) { linked += 1 }
        }
        if linked > 0 { onEntitlementChanged() }
    }

    /// Finish a purchase that sign-in interrupted.
    ///
    /// Called right after `linkExistingEntitlementsAfterSignIn()`, so ordering
    /// is deliberate: linking first means a user who ALREADY owns the plan gets
    /// their entitlement restored and is not charged a second time here.
    ///
    /// Safe to call on every sign-in. With nothing pending it does nothing, and
    /// the slot is cleared before the attempt so a failure cannot leave a
    /// purchase that retries itself forever.
    ///
    /// MR-2120: the account just signed into may already be paid on another
    /// rail (the website, Google Play, a voucher), and the subscription
    /// screen's "paid elsewhere" gate never ran on this path. So the plan is
    /// fetched first, forced and AWAITED (the snapshot ContentView refreshes at
    /// sign-in is still in flight here, and a guest's is nil), and
    /// `PendingPurchaseResume` decides with the same `StorePurchaseGate`.
    func resumePendingPurchase() async {
        guard let productId = pendingPurchaseProductId else { return }
        pendingPurchaseProductId = nil
        guard isSignedIn() else { return }
        // Already entitled after linking — nothing to buy. Charging here would
        // be a duplicate purchase for a plan the account just regained. Asked
        // of StoreKit rather than of our own plan snapshot, because the
        // snapshot is refreshed asynchronously and may still be stale here.
        var alreadyOwned = false
        for await entitlement in Transaction.currentEntitlements {
            if case .verified(let transaction) = entitlement,
               transaction.productID == productId,
               transaction.revocationDate == nil {
                alreadyOwned = true
                break
            }
        }
        guard !alreadyOwned else {
            // Nothing to buy. When the server keeps that subscription with a
            // different Birdo account, the user is told why no plan came.
            _ = await paymentMayStart()
            return
        }

        let stats = await fetchPlanNow()
        await refreshOwnership()
        // A sign-out while those were in flight ends the intent
        // (cancelPendingPurchase); purchase() would raise sign-in again.
        guard isSignedIn() else { return }
        let decision = PendingPurchaseResume.decide(productAlreadyOwned: false,
                                                    planFetched: stats != nil,
                                                    plan: stats?.plan,
                                                    source: stats?.source,
                                                    liveSources: stats?.liveSources,
                                                    thisStoreOwnsSubscription: ownsStoreSubscription)
        switch decision {
        case .purchase:
            guard let product = products.first(where: { $0.id == productId }) else { return }
            await purchase(product)
        case .alreadyOwned:
            return
        case .planUnknown, .paidElsewhere:
            Self.log("pending purchase \(productId) not resumed: \(decision)")
            if let text = PendingPurchaseResume.notice(for: decision,
                                                        source: stats?.source,
                                                        liveSources: stats?.liveSources) {
                if decision == .paidElsewhere {
                    notice = .info(text)
                } else {
                    notice = .error(text)
                }
            }
        }
    }

    /// Clear a pending purchase. A sign-out means the intent is gone; keeping it
    /// would charge the NEXT account to sign in on this device.
    func cancelPendingPurchase() {
        pendingPurchaseProductId = nil
    }

    /// The session ended. The banners and the refusals belong to the account
    /// that just left; the next one must not see or inherit them.
    func forgetAccount() {
        account.signedOut()
        OpenPurchase.end()
    }

    /// Exposed for [resumePendingPurchase] and its tests.
    var hasPendingPurchase: Bool { pendingPurchaseProductId != nil }

    // MARK: - Products

    /// Fetch the catalogue, with a hard deadline.
    ///
    /// TWO DISTINCT FAILURES, deliberately kept apart:
    ///   * StoreKit answers with an EMPTY array — the expected state until the
    ///     Paid Applications Agreement is active and the products exist in App
    ///     Store Connect. Not an error; explained as "not purchasable yet".
    ///   * The fetch throws or hangs — offline, captive portal, wedged
    ///     storefront. Explained as a connection problem, with a retry.
    func loadProducts() async {
        guard !isLoadingProducts else { return }
        isLoadingProducts = true
        recomputeStorefront()

        let identifiers = BirdoStoreProduct.allIdentifiers
        let deadline = StorefrontState.loadDeadlineSeconds

        // Race the fetch against the deadline. `nil` from either arm means
        // "no usable answer": a thrown fetch and a timed-out fetch are the
        // same fact to the user and get the same copy.
        let fetched: [Product]? = await withTaskGroup(of: [Product]?.self) { group in
            group.addTask { try? await Product.products(for: identifiers) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        isLoadingProducts = false
        hasAttemptedLoad = true
        lastLoadFailed = (fetched == nil)
        if let fetched {
            // Stable catalogue order regardless of what order StoreKit answers
            // in, so the cards never reshuffle between launches.
            let order = Dictionary(uniqueKeysWithValues: identifiers.enumerated().map { ($0.element, $0.offset) })
            products = fetched.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
        }
        recomputeStorefront()
    }

    private func recomputeStorefront() {
        storefront = StorefrontState.decide(isLoading: isLoadingProducts,
                                            hasAttempted: hasAttemptedLoad,
                                            productCount: products.count,
                                            loadFailed: lastLoadFailed)
    }

    /// The StoreKit product backing a plan card + billing toggle, if it
    /// resolved. nil is a legitimate answer and the UI must handle it.
    func product(plan: String, period: StoreBillingPeriod) -> Product? {
        guard let wanted = BirdoStoreProduct.product(plan: plan, period: period) else { return nil }
        return products.first { $0.id == wanted.rawValue }
    }

    // MARK: - Purchase

    /// Buy `product`, bound to the signed-in Birdo account.
    ///
    /// Order matters and is the server's contract: mint the token FIRST, so the
    /// purchase itself carries the binding. A purchase made without an
    /// appAccountToken cannot be attributed to an anonymous account at all —
    /// Apple sends no Apple ID, no email and no stable user id, and an
    /// anonymous Birdo account has no email to match on either.
    ///
    /// The payment sheet opens only after `paymentMayStart()`.
    func purchase(_ product: Product) async {
        guard purchasingProductId == nil else { return }
        guard isSignedIn() else {
            // Not an error state — an honest prerequisite. Hold the product so
            // resumePendingPurchase() can finish the job the moment a session
            // exists; the user tapped Subscribe once and meant it.
            pendingPurchaseProductId = product.id
            requestSignIn()
            return
        }

        purchasingProductId = product.id
        notice = nil
        defer { purchasingProductId = nil }

        let appAccountToken: UUID
        do {
            appAccountToken = try await api.mintApplePurchaseToken()
        } catch {
            // Nothing has been charged: the App Store sheet was never shown.
            notice = .error(Self.purchaseSetupFailureMessage(error))
            return
        }

        guard await paymentMayStart() else { return }

        // Stays open when the sheet ends in an error: the payment may have been
        // taken all the same.
        let openBefore = OpenPurchase.begin(product.id)
        do {
            let result = try await product.purchase(options: [.appAccountToken(appAccountToken)])
            switch result {
            case .success(let verification):
                _ = await ingest(verification, announce: true)
                await refreshOwnership()
            case .userCancelled:
                // The user said no. Saying anything at all here is noise.
                OpenPurchase.cancelled(product.id, before: openBefore)
            case .pending:
                // Ask to Buy, or a bank confirmation (SCA). The transaction
                // arrives at `Transaction.updates` if and when it is approved —
                // which is precisely why the listener is not optional.
                notice = .info("Your purchase is waiting for approval. Birdo will unlock "
                               + "automatically once it is approved — you can close the app.")
            @unknown default:
                notice = .error("The App Store returned an outcome Birdo does not understand. "
                                + "If you were charged, tap Restore Purchases.")
            }
        } catch {
            notice = .error(Self.purchaseFailureMessage(error))
        }
    }

    // MARK: - Restore

    /// Restore Purchases. Apple REQUIRES a visible control for this on
    /// auto-renewable subscriptions, and it must answer in every case —
    /// including "there was nothing to restore", which is the common one.
    @discardableResult
    func restorePurchases() async -> StoreRestoreOutcome {
        guard !isRestoring else { return .failed("A restore is already running.") }
        guard isSignedIn() else {
            requestSignIn()
            return .failed(StoreLinkRefusal.needsSignIn.fallbackMessage)
        }

        isRestoring = true
        let startedIn = account.session
        notice = nil
        defer { isRestoring = false }

        // Clear the session suppression list: the user has explicitly asked us
        // to try again, and they may have just signed in to the right account.
        account.forgetRefusals()

        // The sync is the LAST RESORT ONLY. AppStore.sync() forces an App Store
        // sign-in prompt, so it is wrong to run it on every restore — but it is
        // the one thing that can rebuild a missing receipt (a restored device
        // backup, a fresh install that has not yet synced). Reaching it
        // requires the user to have already asked for a restore AND
        // currentEntitlements to have come back empty.
        let outcome = await StoreRestoreSteps.run(
            look: { await sweepCurrentEntitlements() },
            paymentIsFailing: { await renewalPaymentIsFailing() },
            sync: { try await AppStore.sync() })

        account.restored(outcome.isSuccess ? .success(outcome.message) : .info(outcome.message), asked: startedIn)
        if outcome.isSuccess { onEntitlementChanged() }
        await refreshOwnership()
        return outcome
    }

    /// Whether Apple is still trying to collect the renewal of a Birdo
    /// subscription this Apple Account bought (`FailedRenewal`).
    /// `Transaction.currentEntitlements` leaves such a one out (it holds what is
    /// subscribed or in the grace period), so the state is read. Every Birdo
    /// product is in one group, so any product answers for all of them. No
    /// answer counts as no.
    private func renewalPaymentIsFailing() async -> Bool {
        if products.isEmpty { await loadProducts() }
        guard let subscription = products.first?.subscription,
              let statuses = try? await subscription.status else { return false }
        return statuses.contains { status in
            guard case .verified(let transaction) = status.transaction else { return false }
            return FailedRenewal.counts(inBillingRetry: status.state == .inBillingRetryPeriod,
                                        boughtHere: transaction.ownershipType == .purchased)
        }
    }

    private func sweepCurrentEntitlements() async -> StoreRestoreOutcome {
        var found = 0
        var linked = 0
        var refusal: String?

        for await entitlement in Transaction.currentEntitlements {
            found += 1
            if await ingest(entitlement, announce: false) {
                linked += 1
            } else if refusal == nil, let text = account.lastRefusalText {
                refusal = text
            }
        }

        if linked > 0 { return .restored(linked) }
        if found == 0 { return .nothingToRestore }
        return .refused(refusal ?? StoreLinkRefusal.transient.fallbackMessage)
    }

    // MARK: - The one path every transaction takes

    /// Verify -> link -> finish. The ONLY place a transaction that still counts
    /// is finished; `receive` finishes the ones that are over.
    ///
    /// - Parameter isThePurchase: show the result as a notice. True only for the
    ///   user's own purchase; the listener and the sweeps stay silent, and the
    ///   transaction comes back on the next launch or with Restore Purchases.
    ///   What they bring of a purchase that is still open (`OpenPurchase`) is
    ///   the user's own too.
    /// - Returns: true when the server accepted the entitlement.
    @discardableResult
    private func ingest(_ verification: VerificationResult<Transaction>,
                        announce isThePurchase: Bool) async -> Bool {
        switch verification {
        case .unverified(let transaction, let error):
            // NEVER sent to the server, NEVER trusted, NEVER finished.
            // Finishing would tell Apple we had handled a transaction whose
            // signature did not check out; leaving it unfinished means it comes
            // back, and a genuine transaction that failed verification for a
            // transient reason (clock skew, a certificate fetch) gets another
            // chance on the next launch. Its product only decides whether the
            // user is told.
            let announce = OpenPurchase.isTheUsersOwn(transaction.productID, announce: isThePurchase)
            let text = "The App Store could not verify this purchase "
                + "(\(String(describing: error))). Birdo has not changed your plan. "
                + "Tap Restore Purchases to try again."
            account.notSent(.error(announce ? PurchaseAnswer.unverified : text), announce: announce)
            Self.log("unverified transaction \(transaction.id) — not linked, not finished")
            return false

        case .verified(let transaction):
            let announce = OpenPurchase.isTheUsersOwn(transaction.productID, announce: isThePurchase)
            guard account.mayAsk(transaction.originalID, announce: announce) else {
                // Already refused in this session for a reason that cannot
                // change by asking again. No request, no loop.
                return false
            }
            guard isSignedIn() else {
                // Not finished: the purchase is real and must survive until
                // there is an account to bind it to. It is re-presented on the
                // next launch and by linkExistingEntitlementsAfterSignIn().
                account.notSent(.info(StoreLinkRefusal.needsSignIn.fallbackMessage), announce: announce)
                return false
            }

            let asked = account.session
            switch await submit(jws: verification.jwsRepresentation) {
            case .accepted(let result):
                // ONLY NOW. The server owns the entitlement; finishing tells
                // Apple we are done with this transaction.
                await transaction.finish()
                if announce { OpenPurchase.end() }
                account.linked(duplicate: result.duplicateBilling,
                               success: announce ? .success(Self.purchasedMessage(plan: result.plan)) : nil,
                               asked: asked)
                onEntitlementChanged()
                return true

            case .refused(let refusal, let message):
                // Deliberately NOT finished — see shouldFinishTransaction.
                assert(!refusal.shouldFinishTransaction)
                let announce = OpenPurchase.isStillTheUsersOwn(transaction.productID, sentAsOwn: announce,
                                                               announce: isThePurchase)
                if announce { OpenPurchase.refused(refusal) }
                account.refused(refusal, originalID: transaction.originalID,
                                message: announce ? refusal.messageAfterPayment : message,
                                announce: announce, asked: asked)
                Self.log("link refused for originalID \(transaction.originalID): \(refusal)")
                return false
            }
        }
    }

    private enum LinkAttempt {
        case accepted(AppleLinkResult)
        case refused(StoreLinkRefusal, String)
    }

    private func submit(jws: String) async -> LinkAttempt {
        do {
            return .accepted(try await api.linkAppleTransaction(signedTransaction: jws))
        } catch let apiError as APIError {
            let status: Int?
            let code: String?
            let serverText: String?
            switch apiError {
            case .serverRefusal(let message, let httpStatus, let detailsCode, _):
                (status, code, serverText) = (httpStatus, detailsCode, message)
            case .serverMessage(let message, let httpStatus):
                (status, code, serverText) = (httpStatus, nil, message)
            case .unauthorized:
                (status, code, serverText) = (401, nil, nil)
            case .httpError(let httpStatus):
                (status, code, serverText) = (httpStatus, nil, nil)
            default:
                (status, code, serverText) = (nil, nil, nil)
            }
            let refusal = StoreLinkRefusal.classify(status: status, code: code)
            // Prefer the SERVER'S words when it wrote any: the account-sharing
            // and Family Sharing strings were written for exactly these cases
            // and name the way out, including the support transfer.
            let message = (serverText?.isEmpty == false) ? serverText! : refusal.fallbackMessage
            return .refused(refusal, message)
        } catch {
            return .refused(.transient, StoreLinkRefusal.transient.fallbackMessage)
        }
    }

    // MARK: - The question before the payment sheet

    /// Whether Apple's payment sheet may open (`PurchaseCheck`). The running
    /// Birdo subscriptions of this Apple Account are handed to the server, as
    /// after a sign-in, and its answers decide. It is asked afresh at every
    /// purchase, as by Restore Purchases.
    ///
    /// When the sheet stays closed, the reason is on screen. Only a sign-out or
    /// a closed window in between, which end the intent, leave nothing to say.
    private func paymentMayStart() async -> Bool {
        let asked = account.session
        account.forgetRefusals()
        var answers: [StoreLinkRefusal?] = []
        for await entitlement in Transaction.currentEntitlements {
            // Read also when StoreKit could not verify it: only to know that
            // there is something. `ingest` does not send such a one.
            let transaction = entitlement.unsafePayloadValue
            guard PurchaseCheck.counts(productID: transaction.productID,
                                       boughtHere: transaction.ownershipType == .purchased) else { continue }
            let given = await ingest(entitlement, announce: false)
            answers.append(PurchaseCheck.answer(given: given,
                                                refusal: account.refusal(of: transaction.originalID)))
        }
        // Nothing runs for this Apple Account: does the plan come from another
        // one?
        var planIsFromAppStore = false
        if answers.isEmpty, let stats = await fetchPlanNow() {
            planIsFromAppStore = PurchaseCheck.isFromAppStore(plan: stats.plan, source: stats.source,
                                                              liveSources: stats.liveSources)
        }
        // A cancelled task may have left the loop early: "nothing runs" is then
        // no finding.
        guard !Task.isCancelled, isSignedIn() else { return false }

        let check = PurchaseCheck.decide(answers, planIsFromAppStore: planIsFromAppStore)
        Self.log("payment sheet: \(check)")
        return account.mayStart(check, asked: asked)
    }

    // MARK: - Copy

    private static func purchasedMessage(plan: String) -> String {
        let name = plan.isEmpty ? "your new plan" : plan.uppercased()
        return "Thank you — \(name) is now active on this Birdo account."
    }

    /// Failure BEFORE the App Store sheet was shown. Nothing was charged, and
    /// the copy must say so rather than leaving the user wondering.
    private static func purchaseSetupFailureMessage(_ error: Error) -> String {
        if let apiError = error as? APIError {
            switch apiError {
            case .unauthorized:
                return "Your session expired before the purchase started. Sign in and try again — "
                    + "nothing was charged."
            case .serverRefusal(let message, let status, _, _):
                if StoreLinkRefusal.classify(status: status, code: nil) == .rateLimited {
                    return "Too many attempts in a row. Wait a minute and try again — nothing was charged."
                }
                if let message, !message.isEmpty { return "\(message) Nothing was charged." }
            case .serverMessage(let message, _):
                if !message.isEmpty { return "\(message) Nothing was charged." }
            default:
                break
            }
        }
        return "Birdo could not start the purchase. Check your connection and try again — "
            + "nothing was charged."
    }

    /// Failure raised by StoreKit itself.
    private static func purchaseFailureMessage(_ error: Error) -> String {
        if let storeKitError = error as? StoreKitError {
            switch storeKitError {
            case .networkError:
                return "The App Store could not be reached. Check your connection and try again."
            case .userCancelled:
                return ""
            case .notEntitled:
                // StoreKitError.notEntitled — the Apple ID cannot transact here.
                // (There is no .notEntitledToPurchase case; that name does not
                // exist in the SDK and fails to compile.)
                return "This Apple Account is not allowed to make purchases on this device."
            default:
                break
            }
        }
        if let purchaseError = error as? Product.PurchaseError {
            switch purchaseError {
            case .productUnavailable:
                return "That subscription is not available on the App Store right now."
            case .purchaseNotAllowed:
                return "Purchases are not allowed on this device — check Screen Time restrictions."
            case .ineligibleForOffer, .invalidOfferIdentifier, .invalidOfferPrice,
                 .invalidOfferSignature, .missingOfferParameters:
                return "That subscription offer is no longer valid. Please try again."
            default:
                break
            }
        }
        return "The purchase did not complete. If you were charged, tap Restore Purchases."
    }

    private static func log(_ message: String) {
        #if DEBUG
        print("[StoreKit] \(message)")
        #endif
    }
}
