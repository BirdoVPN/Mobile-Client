package app.birdo.vpn.billing

import android.app.Activity
import android.content.Context
import android.os.SystemClock
import android.util.Log
import androidx.annotation.VisibleForTesting
import app.birdo.vpn.BuildConfig
import app.birdo.vpn.R
import app.birdo.vpn.data.auth.TokenManager
import app.birdo.vpn.data.repository.ApiResult
import app.birdo.vpn.data.repository.BirdoRepository
import app.birdo.vpn.data.repository.FailureReason
import app.birdo.vpn.data.repository.StringLookup
import com.android.billingclient.api.AcknowledgePurchaseParams
import com.android.billingclient.api.BillingClient
import com.android.billingclient.api.BillingClientStateListener
import com.android.billingclient.api.BillingFlowParams
import com.android.billingclient.api.BillingResult
import com.android.billingclient.api.PendingPurchasesParams
import com.android.billingclient.api.ProductDetails
import com.android.billingclient.api.Purchase
import com.android.billingclient.api.PurchasesUpdatedListener
import com.android.billingclient.api.QueryProductDetailsParams
import com.android.billingclient.api.QueryPurchasesParams
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import javax.inject.Inject
import javax.inject.Singleton
import kotlin.coroutines.resume

/**
 * One purchasable card: a Birdo plan at one billing period, with the offer that
 * makes it purchasable already resolved.
 *
 * The presence of an entry in [PlayBillingUiState.offers] is the ONLY thing
 * that may enable a purchase affordance. Rendering a button from a plan
 * constant instead — which is what the screen used to do — is how you ship a
 * CTA that dead-ends in "purchasing unavailable", and that is exactly what got
 * the iOS build rejected under Guideline 2.1.
 */
data class PurchasableOffer(
    val product: BirdoPlayProduct,
    val period: BirdoBillingPeriod,
    /** Play's own localised price string. Never hardcode a price. */
    val formattedPrice: String,
    internal val productDetails: ProductDetails,
    internal val offerToken: String,
)

/** Everything the subscription UI needs from the Play rail. */
data class PlayBillingUiState(
    val storefront: StorefrontState = StorefrontState.Loading,
    val offers: List<PurchasableOffer> = emptyList(),
    /** Product id currently being bought, for a per-card spinner. */
    val purchasingProductId: String? = null,
    val isRestoring: Boolean = false,
    val notice: StoreNotice? = null,
    /** The account is being billed on another rail too. Sticky: it is about money. */
    val duplicateBilling: DuplicateBillingNotice? = null,
    /**
     * Whether the Google account on this device currently owns a Birdo
     * subscription, from the latest reconcile. Feeds [StorePurchaseGate]: a
     * paid plan Play does not know about was bought elsewhere, and Play must
     * not sell a second one on top of it. False until the first reconcile
     * answers, which hides purchase buttons from a paid account for that
     * moment — the safe direction.
     */
    val ownsBirdoSubscription: Boolean = false,
) {
    /** The offer for a plan card + period toggle, or null when it is not purchasable. */
    fun offerFor(planSlug: String, period: BirdoBillingPeriod): PurchasableOffer? =
        offers.firstOrNull { it.product.planSlug.equals(planSlug, true) && it.period == period }
}

/**
 * Google Play Billing — the half that genuinely needs `BillingClient`.
 *
 * Every decision this file could make instead lives in [PlayStoreCatalog] and
 * [PurchaseIngestor], which are plain JVM and unit tested. What is left here is
 * I/O: connecting, querying products, driving `launchBillingFlow`, listening
 * for purchase updates, and handing tokens to [PurchaseIngestor].
 *
 * ── Scope ───────────────────────────────────────────────────────────────────
 * `@Singleton`, constructed from [app.birdo.vpn.BirdoApp.onCreate]. The
 * `PurchasesUpdatedListener` is registered once, on the one long-lived
 * BillingClient, so it is APP-scoped by construction and cannot be missed
 * because a screen was closed. That matters for the three cases the purchase
 * call itself never sees: an Ask-to-Buy approval that lands minutes later, a
 * deferred payment method clearing, and a purchase made on another device.
 *
 * Play does not push renewals or refunds to the app at all — those reach the
 * server as RTDNs — so the client never polls for them. What it does do is
 * reconcile: `queryPurchasesAsync` on start, on resume and on sign-in, which is
 * the Play analogue of StoreKit's `Transaction.currentEntitlements`.
 *
 * ── Distribution gate ───────────────────────────────────────────────────────
 * The rail is live only in a Play build ([BuildConfig.IS_PLAY_BUILD]). Play
 * Billing cannot work in a sideloaded or F-Droid build — the Play Store will
 * not sell to an app it did not install — so binding the billing service there
 * would achieve nothing except a guaranteed BILLING_UNAVAILABLE and a purchase
 * button that dead-ends. Those builds keep the existing web-checkout path,
 * unchanged. Build one with `-PplayBuild=true`.
 *
 * SUBSCRIPTIONS ONLY. There is no `ProductType.INAPP` query and no
 * `consumeAsync` anywhere in this class: vouchers and one-time purchases stay
 * on the web by owner decision.
 */
@Singleton
class PlayBillingManager internal constructor(
    private val repository: BirdoRepository,
    private val tokenManager: TokenManager,
    /** Every notice this class raises is strings.xml copy (A2-031). */
    private val strings: StringLookup,
    /** The test seam (A-M74): builds the one long-lived client around this listener. */
    private val billingClientFactory: (PurchasesUpdatedListener) -> BillingClient,
    dispatcher: CoroutineDispatcher,
    private val railEnabled: Boolean,
) : PurchasesUpdatedListener {

    /** What Hilt uses: the real client, the real dispatcher, the real build flag. */
    @Inject
    constructor(
        @ApplicationContext context: Context,
        repository: BirdoRepository,
        tokenManager: TokenManager,
        strings: StringLookup,
    ) : this(
        repository = repository,
        tokenManager = tokenManager,
        strings = strings,
        billingClientFactory = { listener -> buildPlayBillingClient(context, listener) },
        dispatcher = Dispatchers.Default,
        railEnabled = BuildConfig.IS_PLAY_BUILD,
    )

    private val scope = CoroutineScope(SupervisorJob() + dispatcher)

    private val _state = MutableStateFlow(PlayBillingUiState())
    val state: StateFlow<PlayBillingUiState> = _state.asStateFlow()

    /**
     * Emitted after the server ACCEPTS an entitlement, so the plan snapshot
     * (`/vpn/stats`) is re-fetched and every plan gate in the app opens. A flow
     * rather than a callback so nothing here has to reach into a ViewModel.
     */
    private val _entitlementChanged = MutableSharedFlow<Unit>(extraBufferCapacity = 1)
    val entitlementChanged: SharedFlow<Unit> = _entitlementChanged.asSharedFlow()

    private val refusals = PurchaseRefusalMemory()

    private val ingestor = PurchaseIngestor(
        link = { token, origin -> repository.linkGooglePurchase(token, origin) },
        acknowledge = { token -> acknowledge(token) },
        isSignedIn = { tokenManager.isLoggedIn() },
        strings = strings,
        refusals = refusals,
    )

    /** Serialises connect + query + reconcile so a resume storm cannot pile up. */
    private val gate = Mutex()

    private var hasAttemptedLoad = false
    private var lastFailure: StorefrontFailure? = null
    private var isLoading = false

    /** Purchases from the most recent sweep, used to build a cross-grade flow. */
    @Volatile
    private var knownPurchases: List<Purchase> = emptyList()

    private val billingClient: BillingClient by lazy { billingClientFactory(this) }

    // ── Lifecycle ───────────────────────────────────────────────────────────

    /**
     * Connect, load the catalogue and reconcile. Idempotent and safe to call
     * from `Application.onCreate`, from `onResume` and from the subscription
     * screen — the mutex collapses concurrent calls and the storefront is
     * recomputed from scratch each time.
     */
    fun start() {
        if (!isRailEnabled) {
            markUnavailable(StorefrontFailure.PLAY_STORE_UNAVAILABLE)
            return
        }
        lastReconcileAt = SystemClock.elapsedRealtime()
        scope.launch { refreshInternal(alsoReconcile = true) }
    }

    /** When the last reconcile was started ([SystemClock.elapsedRealtime]), or null. */
    @Volatile
    private var lastReconcileAt: Long? = null

    /**
     * The app came back to the foreground. A subscription bought or approved
     * OUTSIDE the app while the process stayed alive (in the Play Store app,
     * a promo code, an Ask-to-Buy approval on another device) was not linked
     * until the next cold start or a visit to the subscription screen, so the
     * plan gates stayed shut (A2-035). A purchases query only, no catalogue
     * reload, and at most once per [RESUME_RECONCILE_INTERVAL_MS]: returning
     * from the purchase sheet is itself a resume.
     */
    fun onAppResumed() {
        if (!isRailEnabled || !tokenManager.isLoggedIn()) return
        val now = SystemClock.elapsedRealtime()
        val due = resumeReconcileDue(
            nowMs = now,
            lastMs = lastReconcileAt,
            purchaseInFlight = _state.value.purchasingProductId != null,
        )
        if (!due) return
        lastReconcileAt = now
        scope.launch { reconcile(announce = false, origin = StoreLinkOrigin.AUTO) }
    }

    /** Products only, plus a reconcile. Called when the purchase screen opens. */
    fun refresh() = start()

    /**
     * A session has appeared (sign-in, or an anonymous account being minted).
     * This is the moment a purchase made while signed out can finally be bound,
     * if it names this account: an unbound one waits for Restore (F-967-02).
     */
    fun onSignedIn() {
        if (!isRailEnabled) return
        scope.launch { reconcile(announce = false, origin = StoreLinkOrigin.AUTO) }
    }

    /**
     * The session ended: the Sign out button, an account deletion, or a session
     * that died (F-967-10). Everything learned for the previous account goes,
     * so the next account on this device starts as a fresh install would: the
     * refusal memory (or a 409 for the old account would silence a re-link for
     * the new one), the cross-grade list, and the per-account banners.
     *
     * Under [gate], like every other writer of this state (the sweeps and the
     * purchase listener's links): one in flight finishes first and its results
     * are then cleared, rather than landing on top of the clear. UNDISPATCHED
     * so the clear joins the gate's queue in call order, ahead of the sweep a
     * following sign-in starts.
     */
    fun onSignedOut() {
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            gate.withLock { forgetAccountLocked() }
        }
    }

    /** Callers hold [gate]. The catalogue is not per-account and stays. */
    private fun forgetAccountLocked() {
        knownPurchases = emptyList()
        ingestor.forgetRefusals()
        lastRefusalText = null
        _state.update {
            it.copy(ownsBirdoSubscription = false, notice = null, duplicateBilling = null)
        }
    }

    private val isRailEnabled: Boolean get() = railEnabled

    // ── Products ────────────────────────────────────────────────────────────

    private suspend fun refreshInternal(alsoReconcile: Boolean) = gate.withLock {
        isLoading = true
        recomputeStorefront()

        // Race everything against one hard deadline. A wedged Play Store or a
        // captive portal can hang the connection indefinitely, and a purchase
        // screen that spins forever is indistinguishable from a broken app.
        //
        // BOXED IN A LIST ON PURPOSE. `withTimeoutOrNull` returns null when the
        // deadline expires — but null is also exactly what SUCCESS looks like
        // here, because these helpers return a nullable failure. Reading the
        // bare result would report QUERY_FAILED on every successful load; that
        // happened to stay invisible only because a successful load with
        // products then discards the failure below, which is the kind of
        // accident that survives until the next edit. An empty list means "no
        // failure"; a null list means "the deadline won".
        val boxed: List<StorefrontFailure>? =
            withTimeoutOrNull(StorefrontState.LOAD_DEADLINE_MS) {
                val connectFailure = connect()
                listOfNotNull(connectFailure ?: loadProducts())
            }
        val failure =
            if (boxed == null) StorefrontFailure.QUERY_FAILED else boxed.firstOrNull()

        isLoading = false
        hasAttemptedLoad = true
        // A failure is only worth reporting when it left nothing to sell: a
        // refresh that failed after a previous one succeeded must not blank a
        // good catalogue.
        lastFailure = failure?.takeIf { _state.value.offers.isEmpty() }
        recomputeStorefront()

        // Already inside `gate`: the unlocked variant, or this would deadlock.
        if (alsoReconcile) reconcileLocked(announce = false, origin = StoreLinkOrigin.AUTO)
    }

    /** @return null on success, otherwise why the storefront is unavailable. */
    private suspend fun connect(): StorefrontFailure? {
        if (billingClient.isReady) return null
        val result = suspendCancellableCoroutine { cont ->
            billingClient.startConnection(object : BillingClientStateListener {
                private var resumed = false
                override fun onBillingSetupFinished(billingResult: BillingResult) {
                    if (resumed) return
                    resumed = true
                    cont.resume(billingResult)
                }

                override fun onBillingServiceDisconnected() {
                    // Only meaningful before setup finished; auto-reconnection
                    // handles the rest. Resuming once keeps the coroutine from
                    // hanging until the deadline on a hard failure.
                    if (resumed) return
                    resumed = true
                    cont.resume(
                        BillingResult.newBuilder()
                            .setResponseCode(BillingClient.BillingResponseCode.SERVICE_DISCONNECTED)
                            .build(),
                    )
                }
            })
        }
        return when (result.responseCode) {
            BillingClient.BillingResponseCode.OK -> {
                val subs = billingClient.isFeatureSupported(BillingClient.FeatureType.SUBSCRIPTIONS)
                if (subs.responseCode == BillingClient.BillingResponseCode.OK) null
                else StorefrontFailure.SUBSCRIPTIONS_UNSUPPORTED
            }
            // The Play Store is missing, disabled, out of date, or there is no
            // Google account on the device. A user-fixable state, and one the
            // copy names explicitly rather than blaming the network.
            BillingClient.BillingResponseCode.BILLING_UNAVAILABLE,
            BillingClient.BillingResponseCode.SERVICE_UNAVAILABLE,
            -> StorefrontFailure.PLAY_STORE_UNAVAILABLE

            BillingClient.BillingResponseCode.FEATURE_NOT_SUPPORTED ->
                StorefrontFailure.SUBSCRIPTIONS_UNSUPPORTED

            else -> {
                log("billing connect failed: ${result.responseCode} ${result.debugMessage}")
                StorefrontFailure.QUERY_FAILED
            }
        }
    }

    /** @return null on success, otherwise why nothing is purchasable. */
    private suspend fun loadProducts(): StorefrontFailure? {
        val params = QueryProductDetailsParams.newBuilder()
            .setProductList(
                BirdoPlayProduct.allProductIds.map { id ->
                    QueryProductDetailsParams.Product.newBuilder()
                        .setProductId(id)
                        .setProductType(BillingClient.ProductType.SUBS)
                        .build()
                },
            )
            .build()

        val (result, details) = suspendCancellableCoroutine { cont ->
            billingClient.queryProductDetailsAsync(params) { billingResult, queryResult ->
                cont.resume(billingResult to queryResult.productDetailsList)
            }
        }

        if (result.responseCode != BillingClient.BillingResponseCode.OK) {
            log("queryProductDetails failed: ${result.responseCode} ${result.debugMessage}")
            _state.update { it.copy(offers = emptyList()) }
            return StorefrontFailure.QUERY_FAILED
        }

        val offers = buildOffers(details)
        _state.update { it.copy(offers = offers) }
        // An OK response with nothing purchasable is NOT an error: it is the
        // expected answer until the Play Console products are published. It gets
        // its own honest sentence rather than a connection excuse.
        return if (offers.isEmpty()) StorefrontFailure.NO_PRODUCTS else null
    }

    /**
     * Turn Play's product/offer graph into flat, purchasable cards.
     *
     * Only offers whose `basePlanId` matches a Birdo period survive, so a
     * product that resolved but has no `monthly`/`yearly` base plan yields NO
     * card — a button that could not launch a flow is worse than no button.
     *
     * Where a base plan has several offers, the plain base plan (`offerId ==
     * null`) is preferred over promotional ones. A promo offer the account is
     * not eligible for fails the flow at launch, and silently pushing everyone
     * down a free-trial offer is not a pricing decision this code should make.
     */
    private fun buildOffers(details: List<ProductDetails>): List<PurchasableOffer> {
        val byId = details.associateBy { it.productId }
        // Iterate the catalogue, not Play's answer, so card order is stable.
        return BirdoPlayProduct.entries.flatMap { product ->
            val detail = byId[product.productId] ?: return@flatMap emptyList()
            BirdoBillingPeriod.entries.mapNotNull { period ->
                val candidates = detail.subscriptionOfferDetails.orEmpty()
                    .filter { it.basePlanId == period.basePlanId }
                val offer = candidates.firstOrNull { it.offerId == null }
                    ?: candidates.firstOrNull()
                    ?: return@mapNotNull null
                // The recurring price is the LAST pricing phase; earlier phases
                // are trials and introductory rates.
                val price = offer.pricingPhases.pricingPhaseList.lastOrNull()?.formattedPrice
                    ?: return@mapNotNull null
                PurchasableOffer(
                    product = product,
                    period = period,
                    formattedPrice = price,
                    productDetails = detail,
                    offerToken = offer.offerToken,
                )
            }
        }
    }

    private fun recomputeStorefront() {
        _state.update {
            it.copy(
                storefront = StorefrontState.decide(
                    isLoading = isLoading,
                    hasAttempted = hasAttemptedLoad,
                    purchasableCount = it.offers.size,
                    failure = lastFailure,
                ),
            )
        }
    }

    private fun markUnavailable(failure: StorefrontFailure) {
        hasAttemptedLoad = true
        isLoading = false
        lastFailure = failure
        _state.update { it.copy(offers = emptyList()) }
        recomputeStorefront()
    }

    // ── Purchase ────────────────────────────────────────────────────────────

    /**
     * Buy [offer], bound to the signed-in Birdo account.
     *
     * Order matters and is the server's contract: mint the obfuscatedAccountId
     * FIRST, so the purchase itself carries the binding. A purchase launched
     * without one names no account, and an anonymous Birdo account has no email
     * for the server to fall back on — the entitlement would sit unlinked until
     * the user found Restore Purchases.
     */
    fun purchase(activity: Activity, offer: PurchasableOffer, onSignInRequired: () -> Unit) {
        if (_state.value.purchasingProductId != null) return
        if (!tokenManager.isLoggedIn()) {
            // Not an error state — an honest prerequisite. The purchase can be
            // retried straight after signing in.
            onSignInRequired()
            return
        }
        _state.update { it.copy(purchasingProductId = offer.product.productId, notice = null) }
        scope.launch { launchFlow(activity, offer) }
    }

    private suspend fun launchFlow(activity: Activity, offer: PurchasableOffer) {
        val intent = repository.mintGooglePurchaseIntent()
        if (intent !is ApiResult.Success) {
            // Nothing has been charged: the Play sheet was never shown, and the
            // copy has to say so rather than leaving the user wondering.
            val refusal = intent as? ApiResult.Error
            val notice = when {
                refusal == null -> R.string.billing_launch_failed
                refusal.reason == FailureReason.SUBSCRIBED_ELSEWHERE -> R.string.subscription_managed_elsewhere
                refusal.code == 429 -> R.string.billing_launch_rate_limited
                else -> R.string.billing_launch_failed_offline
            }
            _state.update {
                it.copy(
                    purchasingProductId = null,
                    notice = StoreNotice.error(strings.get(notice)),
                )
            }
            return
        }

        val productParams = BillingFlowParams.ProductDetailsParams.newBuilder()
            .setProductDetails(offer.productDetails)
            .setOfferToken(offer.offerToken)
            .apply {
                // CROSS-GRADE. If this Google account already owns a Birdo
                // subscription, launching a plain flow answers
                // ITEM_ALREADY_OWNED and the user is stuck on the plan they
                // have. Naming the old product turns it into an upgrade with
                // prorated credit instead.
                //
                // The PBL 9 shape, keyed on the old PRODUCT id rather than the
                // old purchase token: BillingFlowParams.SubscriptionUpdateParams
                // .setSubscriptionReplacementMode is deprecated. The server
                // copes with the resulting token change either way — the new
                // purchase carries `linkedPurchaseToken` and canonicalToken()
                // keys the row on the original.
                oldSubscriptionProductId(offer)?.let { oldProductId ->
                    setSubscriptionProductReplacementParams(
                        BillingFlowParams.ProductDetailsParams
                            .SubscriptionProductReplacementParams.newBuilder()
                            .setOldProductId(oldProductId)
                            .setReplacementMode(
                                BillingFlowParams.SubscriptionUpdateParams
                                    .ReplacementMode.WITH_TIME_PRORATION,
                            )
                            .build(),
                    )
                }
            }
            .build()

        val builder = BillingFlowParams.newBuilder()
            .setProductDetailsParamsList(listOf(productParams))
            // The binding. Play echoes this back to the server through the
            // Developer API, which matches it against the StorePurchaseIntent
            // row it minted. Play truncates past 64 characters; a UUID is 36.
            .setObfuscatedAccountId(intent.data.obfuscatedAccountId)

        // On the main thread (A2-034): this runs after a network call on the
        // Default pool, and the flow is launched from an Activity, which must
        // also still be alive after that round trip (a rotation mid-mint).
        val result = withContext(Dispatchers.Main) {
            if (activity.isFinishing || activity.isDestroyed) {
                null
            } else {
                billingClient.launchBillingFlow(activity, builder.build())
            }
        }
        if (result == null) {
            // Nothing was shown, so nothing was charged; drop the spinner.
            _state.update { it.copy(purchasingProductId = null) }
            return
        }
        if (result.responseCode != BillingClient.BillingResponseCode.OK) {
            handleFlowLaunchFailure(result)
        }
        // On OK the outcome arrives at onPurchasesUpdated, which clears the
        // spinner. Clearing it here would hide the sheet's own progress.
    }

    /**
     * The product id of an existing Birdo subscription on this Google account,
     * or null when there is nothing to replace.
     *
     * Returns null when the only thing owned is the exact product being bought:
     * Play rejects a replacement of a product by itself, and the honest handling
     * of that case is the ITEM_ALREADY_OWNED reconcile path, not a doomed flow.
     * A monthly-to-yearly move inside ONE subscription id is a base-plan change
     * and needs no replacement params at all.
     *
     * Internal so a test can see that sign-out empties the list it reads
     * (F-967-10) without driving a real billing flow.
     */
    @VisibleForTesting
    internal fun oldSubscriptionProductId(target: PurchasableOffer): String? =
        knownPurchases
            .asSequence()
            .filter { it.purchaseState == Purchase.PurchaseState.PURCHASED }
            .flatMap { it.products.asSequence() }
            .filter { BirdoPlayProduct.fromProductId(it) != null }
            .firstOrNull { it != target.product.productId }

    private fun handleFlowLaunchFailure(result: BillingResult) {
        val notice = when (result.responseCode) {
            BillingClient.BillingResponseCode.USER_CANCELED -> null
            // Already owned, but not linked here — reconcile rather than
            // apologise. This is the normal reinstall / second-device path.
            BillingClient.BillingResponseCode.ITEM_ALREADY_OWNED -> {
                reconcileAfterAlreadyOwned()
                null
            }
            BillingClient.BillingResponseCode.BILLING_UNAVAILABLE,
            BillingClient.BillingResponseCode.SERVICE_UNAVAILABLE,
            -> StoreNotice.error(strings.get(StorefrontFailure.PLAY_STORE_UNAVAILABLE.messageRes))

            // SERVICE_TIMEOUT is deprecated in PBL 9 and folded into
            // SERVICE_UNAVAILABLE above, so it is deliberately not listed.
            BillingClient.BillingResponseCode.NETWORK_ERROR,
            BillingClient.BillingResponseCode.SERVICE_DISCONNECTED,
            -> StoreNotice.error(strings.get(StorefrontFailure.QUERY_FAILED.messageRes))

            BillingClient.BillingResponseCode.ITEM_UNAVAILABLE ->
                StoreNotice.error(strings.get(R.string.billing_item_unavailable))

            else -> {
                log("launchBillingFlow failed: ${result.responseCode} ${result.debugMessage}")
                StoreNotice.error(strings.get(R.string.billing_did_not_start))
            }
        }
        _state.update { it.copy(purchasingProductId = null, notice = notice ?: it.notice) }
    }

    /**
     * Play says the account already owns this, so bind what it owns instead of
     * apologising. The normal reinstall / second-device path.
     *
     * The `NothingToRestore` branch is the one that matters: Play can answer
     * ITEM_ALREADY_OWNED while `queryPurchasesAsync` returns nothing we
     * recognise (a stale Play cache, or a purchase of a product id we no longer
     * sell). Without this, the user taps Subscribe, the spinner stops, and
     * absolutely nothing happens or is said — a silent dead end, which is the
     * same class of defect as a CTA that leads nowhere.
     */
    private fun reconcileAfterAlreadyOwned() {
        scope.launch {
            // AUTO: the user tapped Subscribe, not Restore. An unbound purchase
            // is therefore not presented (F-967-02), and the sweep comes back
            // NothingToRestore, whose copy below already points at Restore.
            if (reconcile(announce = true, origin = StoreLinkOrigin.AUTO) is StoreRestoreOutcome.NothingToRestore) {
                _state.update {
                    it.copy(notice = StoreNotice.info(strings.get(R.string.billing_already_owned_unseen)))
                }
            }
        }
    }

    /** The app-scoped listener. Registered once, on the one long-lived client. */
    override fun onPurchasesUpdated(result: BillingResult, purchases: MutableList<Purchase>?) {
        when (result.responseCode) {
            BillingClient.BillingResponseCode.OK -> {
                // Only Birdo products, as the reconcile sweep does (F-967-09).
                // Anything else is ignored quietly: presenting it would only
                // earn a 409 and an alarming notice about a purchase that is
                // not ours.
                val list = purchases.orEmpty().filter { it.isBirdoProduct() }
                if (list.any { it.purchaseState == Purchase.PurchaseState.PURCHASED }) {
                    _state.update { it.copy(ownsBirdoSubscription = true) }
                }
                scope.launch {
                    // Under [gate], like the sweeps and onSignedOut (#615 review,
                    // M1). A sign-out that lands while this link is in flight
                    // waits for it and then clears what it left (a refusal, a
                    // notice, a banner), instead of the old account's answer
                    // landing on top of the clear a moment later. It also keeps
                    // a sweep from presenting the same token at the same time.
                    val accepted = list.isNotEmpty() && gate.withLock {
                        var any = false
                        list.forEach {
                            // AUTO: a purchase this app launched names the account
                            // (launchFlow sets the obfuscatedAccountId); one that
                            // does not was made outside the app and waits for the
                            // Restore tap (F-967-02).
                            val outcome = ingestAndReport(it, announce = true, origin = StoreLinkOrigin.AUTO)
                            if (outcome is IngestOutcome.Accepted) any = true
                        }
                        any
                    }
                    _state.update { it.copy(purchasingProductId = null) }
                    if (accepted) _entitlementChanged.tryEmit(Unit)
                }
            }
            // The user said no. Saying anything at all here is noise.
            BillingClient.BillingResponseCode.USER_CANCELED ->
                _state.update { it.copy(purchasingProductId = null) }

            BillingClient.BillingResponseCode.ITEM_ALREADY_OWNED -> {
                _state.update { it.copy(purchasingProductId = null) }
                reconcileAfterAlreadyOwned()
            }

            else -> handleFlowLaunchFailure(result)
        }
    }

    // ── Reconcile / restore ─────────────────────────────────────────────────

    /**
     * Present everything Play still considers current. The Play analogue of
     * StoreKit's `currentEntitlements` sweep, and the only way a purchase that
     * completed while the app was dead ever reaches the server from here.
     */
    private suspend fun reconcile(announce: Boolean, origin: StoreLinkOrigin): StoreRestoreOutcome =
        gate.withLock { reconcileLocked(announce, origin) }

    /**
     * The sweep itself. Callers must hold [gate]: two sweeps in flight would
     * present the same token to /link twice and race on [knownPurchases] and
     * [lastRefusalText] (A-M74). [refreshInternal] already holds it and calls
     * this directly; every other caller goes through [reconcile].
     *
     * [origin] is [StoreLinkOrigin.RESTORE] from [restorePurchases] only. Every
     * automatic sweep passes AUTO, which leaves unbound purchases for that tap
     * (F-967-02).
     */
    private suspend fun reconcileLocked(announce: Boolean, origin: StoreLinkOrigin): StoreRestoreOutcome {
        if (!isRailEnabled) return StoreRestoreOutcome.NothingToRestore
        val unreachable = StoreRestoreOutcome.Failed(strings.get(R.string.billing_restore_unreachable))
        val connectFailure = playCall("connect") { connect() } ?: return unreachable
        if (connectFailure.value != null) {
            return StoreRestoreOutcome.Failed(strings.get(StorefrontFailure.PLAY_STORE_UNAVAILABLE.messageRes))
        }

        val params = QueryPurchasesParams.newBuilder()
            .setProductType(BillingClient.ProductType.SUBS)
            .build()
        val (result, purchases) = playCall("queryPurchases") {
            suspendCancellableCoroutine<Pair<BillingResult, List<Purchase>>> { cont ->
                billingClient.queryPurchasesAsync(params) { billingResult, list ->
                    cont.resume(billingResult to list)
                }
            }
        }?.value ?: return unreachable
        if (result.responseCode != BillingClient.BillingResponseCode.OK) {
            log("queryPurchases failed: ${result.responseCode} ${result.debugMessage}")
            return StoreRestoreOutcome.Failed(strings.get(StorefrontFailure.QUERY_FAILED.messageRes))
        }

        knownPurchases = purchases
        // Only purchases of a product we recognise. Play can return a purchase
        // from an id we no longer sell; presenting it just earns a 409.
        val ours = purchases.filter { it.isBirdoProduct() }
        _state.update { st ->
            st.copy(ownsBirdoSubscription = ours.any { it.purchaseState == Purchase.PurchaseState.PURCHASED })
        }
        if (ours.isEmpty()) return StoreRestoreOutcome.NothingToRestore

        var linked = 0
        var refused = 0
        var firstRefusal: String? = null
        ours.forEach { purchase ->
            when (ingestAndReport(purchase, announce = announce, origin = origin)) {
                is IngestOutcome.Accepted -> linked++
                // Left for the Restore tap (F-967-02), or linked with nothing to
                // grant (F-967-05). Neither is a refusal to report.
                IngestOutcome.NeedsRestore, IngestOutcome.NotEntitled -> Unit
                else -> {
                    refused++
                    if (firstRefusal == null) firstRefusal = lastRefusalText
                }
            }
        }
        if (linked > 0) {
            _entitlementChanged.tryEmit(Unit)
            return StoreRestoreOutcome.Restored(linked)
        }
        // Nothing was refused, only skipped or not entitled: for the user that
        // is "no active Birdo subscription here", the existing neutral answer.
        if (refused == 0) return StoreRestoreOutcome.NothingToRestore
        return StoreRestoreOutcome.Refused(
            firstRefusal ?: strings.get(StoreLinkRefusal.TRANSIENT.fallbackMessageRes),
        )
    }

    /**
     * Restore Purchases. Must answer in every case — including "there was
     * nothing to restore", which is the common one. A control that silently
     * does nothing reads as broken.
     */
    suspend fun restorePurchases(): StoreRestoreOutcome {
        if (_state.value.isRestoring) {
            return StoreRestoreOutcome.Failed(strings.get(R.string.billing_restore_running))
        }
        if (!tokenManager.isLoggedIn()) {
            return StoreRestoreOutcome.Failed(strings.get(StoreLinkRefusal.NEEDS_SIGN_IN.fallbackMessageRes))
        }
        _state.update { it.copy(isRestoring = true, notice = null) }
        // The user has explicitly asked us to try again, and they may have just
        // signed in to the right account. Forget every suppression.
        ingestor.forgetRefusals()
        val outcome = try {
            // The one RESTORE origin: an explicit tap, so an unbound purchase
            // is presented here and nowhere else (F-967-02).
            reconcile(announce = false, origin = StoreLinkOrigin.RESTORE)
        } finally {
            _state.update { it.copy(isRestoring = false) }
        }
        _state.update {
            it.copy(
                notice = if (outcome.isSuccess) StoreNotice.success(outcome.message(strings))
                else StoreNotice.info(outcome.message(strings)),
            )
        }
        return outcome
    }

    // ── The one path every purchase takes ───────────────────────────────────

    /** Text of the most recent refusal, so a sweep can report the first one. */
    @Volatile
    private var lastRefusalText: String? = null

    /** @return what happened; [IngestOutcome.Accepted] means the server granted the entitlement. */
    private suspend fun ingestAndReport(
        purchase: Purchase,
        announce: Boolean,
        origin: StoreLinkOrigin,
    ): IngestOutcome {
        val outcome = ingestor.ingest(purchase.toIngestable(), origin)
        when (outcome) {
            is IngestOutcome.Accepted -> {
                lastRefusalText = null
                if (!outcome.acknowledged) {
                    // Not customer-facing: the server acknowledges from /link
                    // and from the RTDN sink, so this is a third chance that
                    // missed. Logged because three days later it is a refund.
                    log("acknowledge failed after server accept — server-side ack is the backstop")
                }
                _state.update { st ->
                    st.copy(
                        notice = if (announce) {
                            StoreNotice.success(ingestor.purchasedMessage(outcome.plan))
                        } else {
                            st.notice
                        },
                        duplicateBilling = outcome.duplicateBilling ?: st.duplicateBilling,
                    )
                }
            }

            is IngestOutcome.Pending -> {
                lastRefusalText = outcome.message
                _state.update { it.copy(notice = StoreNotice.info(outcome.message)) }
            }

            is IngestOutcome.Rejected -> {
                lastRefusalText = outcome.message
                log("link refused (${outcome.refusal}) for a purchase of ${purchase.products}")
                _state.update {
                    it.copy(
                        notice = if (outcome.refusal.isAlarming) StoreNotice.error(outcome.message)
                        else StoreNotice.info(outcome.message),
                    )
                }
            }

            IngestOutcome.Skipped -> Unit

            // F-967-02: left for the Restore tap. No notice: strings.xml has no
            // neutral "tap Restore to add your Play subscription" sentence yet,
            // and an error here would be untrue. The already-owned path says
            // "tap Restore Purchases" through its NothingToRestore copy.
            IngestOutcome.NeedsRestore -> Unit

            // F-967-05: linked, nothing granted. Never the "now active" success.
            // Where the user is waiting on an answer, the existing neutral
            // "no Birdo subscription found" line; a background sweep says nothing.
            IngestOutcome.NotEntitled -> if (announce) {
                _state.update {
                    it.copy(notice = StoreNotice.info(strings.get(R.string.billing_nothing_to_restore)))
                }
            }
        }
        return outcome
    }

    /**
     * Acknowledge. Called from exactly one place — [PurchaseIngestor], after the
     * server accepted — and nowhere else. Grep for `acknowledgePurchase` before
     * adding a second call site.
     */
    private suspend fun acknowledge(purchaseToken: String): Boolean {
        val params = AcknowledgePurchaseParams.newBuilder()
            .setPurchaseToken(purchaseToken)
            .build()
        // A hang here is a failed acknowledge (logged by the caller, retried by
        // the next sweep, backstopped by the server), not a held gate.
        val result = playCall("acknowledgePurchase") {
            suspendCancellableCoroutine<BillingResult> { cont ->
                billingClient.acknowledgePurchase(params) { cont.resume(it) }
            }
        }?.value ?: return false
        // ITEM_ALREADY_OWNED here means the server's own acknowledgement won the
        // race, which is a success, not a failure.
        return result.responseCode == BillingClient.BillingResponseCode.OK ||
            result.responseCode == BillingClient.BillingResponseCode.ITEM_ALREADY_OWNED
    }

    // ── UI plumbing ─────────────────────────────────────────────────────────

    fun dismissNotice() = _state.update { it.copy(notice = null) }

    fun dismissDuplicateBilling() = _state.update { it.copy(duplicateBilling = null) }

    private fun log(message: String) {
        if (BuildConfig.DEBUG) Log.d(TAG, message)
    }

    /** Result of a [playCall] that finished in time; boxed so a null value is not a timeout. */
    private class Timed<T>(val value: T)

    /**
     * Runs one Google Play call under [PLAY_CALL_TIMEOUT_MS]. Used for every Play
     * call made while holding [gate]: Play's callbacks can simply never arrive (a
     * wedged Play Store, a service mid-reconnect), and without a deadline that
     * call would hold [gate] forever and block every sweep, the storefront refresh
     * and Restore (A-M74 item 16).
     *
     * @return null when the deadline expired (logged, non-fatal; the next trigger
     * retries), otherwise the result. Real cancellation still propagates.
     */
    private suspend fun <T> playCall(what: String, block: suspend () -> T): Timed<T>? =
        try {
            withTimeout(PLAY_CALL_TIMEOUT_MS) { Timed(block()) }
        } catch (e: TimeoutCancellationException) {
            currentCoroutineContext().ensureActive()
            log("$what timed out after ${PLAY_CALL_TIMEOUT_MS} ms; releasing the gate")
            null
        }

    private companion object {
        const val TAG = "PlayBilling"

        /**
         * Deadline for one Play call under the gate. Longer than the storefront's
         * 15 s [StorefrontState.LOAD_DEADLINE_MS] (which already bounds
         * [refreshInternal]'s connect and product query as a whole) so a slow but
         * working Play Store on a bad network is not cut off, short enough that
         * Restore does not look frozen. One value for all calls: each is a single
         * IPC round trip to the same Play service.
         */
        const val PLAY_CALL_TIMEOUT_MS: Long = 20_000L
    }
}

/** The real client, built exactly as the class built it before the test seam. */
internal fun buildPlayBillingClient(
    context: Context,
    listener: PurchasesUpdatedListener,
): BillingClient =
    BillingClient.newBuilder(context)
        .setListener(listener)
        // Required since PBL 8: build() throws without it. Birdo sells no
        // one-time products, but a subscription bought with a slow payment
        // method still arrives PENDING and must be delivered to the listener
        // rather than dropped.
        .enablePendingPurchases(
            PendingPurchasesParams.newBuilder()
                .enableOneTimeProducts()
                .enablePrepaidPlans()
                .build(),
        )
        // Let the library re-establish the service binding itself. Without
        // it, one SERVICE_DISCONNECTED (a Play Store self-update, which
        // happens silently and often) leaves the rail dead until the next
        // cold start.
        .enableAutoServiceReconnection()
        .build()

/** Map Play's `Purchase` onto the facts the pure pipeline uses. */
private fun Purchase.toIngestable() = IngestablePurchase(
    purchaseToken = purchaseToken,
    state = when (purchaseState) {
        Purchase.PurchaseState.PURCHASED -> IngestablePurchase.State.PURCHASED
        Purchase.PurchaseState.PENDING -> IngestablePurchase.State.PENDING
        else -> IngestablePurchase.State.UNSPECIFIED
    },
    isAcknowledged = isAcknowledged,
    productIds = products,
    // Play echoes the obfuscatedAccountId launchFlow set; null when the
    // purchase was made without one (F-967-02).
    isBound = !accountIdentifiers?.obfuscatedAccountId.isNullOrBlank(),
)

/**
 * A purchase of a product Birdo sells. Play can hand back purchases of an id we
 * no longer sell; presenting one only earns a 409. The ONE filter both the
 * reconcile sweep and the purchase listener apply (F-967-09).
 */
private fun Purchase.isBirdoProduct(): Boolean =
    products.any { BirdoPlayProduct.fromProductId(it) != null }

/** The shortest gap between two foreground reconciles. */
internal const val RESUME_RECONCILE_INTERVAL_MS = 60_000L

/**
 * Whether a foreground return should reconcile Play purchases now. Never while
 * a purchase is in flight: its result arrives at onPurchasesUpdated, and a
 * concurrent sweep would present the same token twice.
 */
internal fun resumeReconcileDue(nowMs: Long, lastMs: Long?, purchaseInFlight: Boolean): Boolean =
    !purchaseInFlight && (lastMs == null || nowMs - lastMs >= RESUME_RECONCILE_INTERVAL_MS)
