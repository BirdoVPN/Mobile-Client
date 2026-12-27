package app.birdo.vpn.data.repository

import androidx.annotation.StringRes
import app.birdo.vpn.R
import app.birdo.vpn.billing.GooglePlayLinkRequest
import app.birdo.vpn.billing.GooglePlayLinkResponse
import app.birdo.vpn.billing.GooglePurchaseIntentResponse
import app.birdo.vpn.billing.StoreErrorEnvelope
import app.birdo.vpn.billing.StoreLinkOrigin
import app.birdo.vpn.billing.StoreLinkOutcome
import app.birdo.vpn.billing.StoreLinkRefusal
import app.birdo.vpn.data.api.AnonymousRegisterRequest
import app.birdo.vpn.data.api.BirdoApi
import app.birdo.vpn.data.api.PowChallengeRequest
import app.birdo.vpn.data.api.PowSolution
import app.birdo.vpn.data.auth.DeviceInfoProvider
import app.birdo.vpn.data.auth.TokenManager
import app.birdo.vpn.data.model.*
import app.birdo.vpn.data.network.AroundTunnel
import app.birdo.vpn.data.network.DohResolver
import app.birdo.vpn.shared.model.LoginResult
import app.birdo.vpn.shared.model.PlanGates
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import retrofit2.Response
import java.util.concurrent.atomic.AtomicLong
import javax.inject.Inject
import javax.inject.Singleton

// ── Result type ──────────────────────────────────────────────────

sealed class ApiResult<out T> {
    data class Success<T>(val data: T) : ApiResult<T>()

    /**
     * [message] is USER-FACING copy. Every error this repository returns has
     * been through [ApiErrorMapper], so it is safe to render as-is: never a raw
     * body, never exception text. Branch on [reason] or [code], never on the
     * wording.
     */
    data class Error(
        val message: String,
        val code: Int = 0,
        val reason: FailureReason = FailureReason.UNEXPECTED,
        /**
         * How long to wait before trying again: what the server asked for, or
         * the default for a [serverCode] the contract marks retryable ([RetryAfter]).
         */
        val retryAfterMs: Long? = null,
        /** The envelope's machine-readable `error` code; [ConnectErrorCode.UNKNOWN] for none or a newer one. */
        val serverCode: ConnectErrorCode = ConnectErrorCode.UNKNOWN,
    ) : ApiResult<Nothing>()
}

/**
 * Outcome of a token refresh. Distinguishing these is load-bearing (parity with
 * the iOS APIClient): only a 401 forces the user to re-login (UNAUTHORIZED); a
 * transient failure (403, 429, 5xx, timeout, network) must keep the session,
 * and an ABORTED refresh (a logout/delete landed while the refresh was in
 * flight) must neither resurrect the session nor trigger a second logout (both
 * TRANSIENT). A refused refresh (403) is TRANSIENT on purpose (MR-1771): an
 * auth failure must never read as a server refusing a relay, which is what
 * makes Auto-Connect pick another server (VpnViewModel.fallsBackToQuickConnect).
 */
internal enum class RefreshOutcome { SUCCESS, UNAUTHORIZED, TRANSIENT }

// ── Repository ──────────────────────────────────────────────────

@Singleton
class BirdoRepository @Inject constructor(
    private val api: BirdoApi,
    private val tokenManager: TokenManager,
    private val deviceInfoProvider: DeviceInfoProvider,
    /** Turns every failure below into copy a user can be shown. */
    private val errors: ApiErrorMapper,
) {
    /**
     * Serialises refreshes: two rotations racing would each invalidate the
     * other's tokens. The single-flight rule on top of it lives in [refreshToken].
     */
    private val refreshMutex = Mutex()

    /**
     * Where every refresh round trip runs (round 7). The server CONSUMES the
     * presented refresh token as it answers, so the rotation must finish and be
     * saved whoever stops waiting for it — but the waiting itself must stay the
     * caller's to stop. Running the round trip in the caller under
     * NonCancellable (round 6) stretched every caller time limit to OkHttp's
     * callTimeout: logout()'s 15 s, the sign-out disconnect's 10 s and a live
     * rebuild's cut-short all waited out a stalled refresh. Here the refresh
     * lives in the repository's own scope and the caller only awaits it, so a
     * cancelled caller returns at once and the rotation still lands.
     *
     * SupervisorJob: one failed refresh must not cancel the scope for the
     * next. Replaced by tests to run on the test scheduler.
     */
    internal var refreshScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    /** Wall-clock milliseconds for [refreshHold]. Replaced by tests. */
    internal var clock: () -> Long = System::currentTimeMillis

    /**
     * MR-1771: when the server last said "not yet" to a refresh ([clock]
     * time), and for how long. A rate-limited refresh (429) is answered before
     * the token is even read, so the session is intact and the token unspent
     * (birdo-web backend/contract/README.md, "Token refresh"); its Retry-After
     * says when to ask again. Before, the next 401 — the heartbeat's, 30 s
     * later, or any of the cold-start calls — asked again at once and earned
     * another 429. Clamped to 1 s .. 60 s ([RefreshRetry.serverWaitMs]).
     * MR-2500: a refresh that got no verdict holds the next one too, for its
     * backoff ([backOffRefresh], 30 s at most unless the server named longer).
     * The hold is the session's: a sign-out or a sign-in forgets it
     * ([forgetRefreshState], L1 of the #653 review).
     */
    @Volatile private var refreshHold: Pair<Long, Long>? = null

    /**
     * What is left of [refreshHold], or null when a refresh may be sent. A
     * clock set back before the hold began ends it: one early refresh costs at
     * worst another 429, where trusting the wrong clock could hold for hours.
     */
    private fun refreshHoldMs(): Long? {
        val (since, wait) = refreshHold ?: return null
        val elapsed = clock() - since
        return if (elapsed in 0L until wait) wait - elapsed else null
    }

    /**
     * MR-2500: refreshes in a row that got no verdict (a 5xx, a 403, an
     * unexpected status, no answer at all): the exponent of their backoff
     * ([RefreshRetry.backoffMs]). A 2xx or a 401 starts it over, and so does
     * a sign-out or a sign-in ([forgetRefreshState]). Written under
     * [refreshMutex] or [sessionLock] (the sign-in or sign-out side), hence
     * volatile.
     */
    @Volatile private var refreshFailures = 0

    /** The jitter for [RefreshRetry.backoffMs], in [0, 1]. Replaced by tests. */
    internal var jitter: () -> Double = { RefreshRetry.jitter() }

    /**
     * MR-2500: after a refresh that got no verdict, hold the next one for the
     * backoff, and never for less than a [serverWaitMs] the server named. The
     * token stays exactly as it is: the next refresh presents it again. Run
     * through [holdIfSameSession].
     */
    private fun backOffRefresh(serverWaitMs: Long?) {
        refreshFailures += 1
        refreshHold = clock() to maxOf(serverWaitMs ?: 0L, RefreshRetry.backoffMs(refreshFailures, jitter()))
        refreshPending = true
    }

    /**
     * Whether the last refresh got no verdict (a 403, a 429, a 5xx, no answer)
     * and nothing has rotated or ended the session since: a retry is owed.
     * [retryHeldRefresh] pays it when the app comes to the foreground.
     */
    @Volatile private var refreshPending = false

    /**
     * MR-3300: the reason the server gave when it ended the last session, for
     * the sentence on the sign-in screen (AuthViewModel). Kept here, not in a
     * view model: the VPN heartbeat's refresh can get the 401 while no screen
     * exists. In memory only, so after a process death the sign-in screen is
     * the plain one. Written under [sessionLock]; a sign-out, a deletion and
     * the next sign-in forget it with the rest ([forgetRefreshState]).
     */
    @Volatile var signedOutReason: SignedOutReason? = null
        private set

    /**
     * L1 (review of #653), as Desktop's `RetryGate::forget_session`: the hold,
     * the backoff count and the retry owed belong to the session that earned
     * them. A sign-out or a sign-in forgets them, so the next session's first
     * refresh is sent, its first failure waits the first step, and its first
     * foreground owes nothing. Before, a sign-out during a hold left the next
     * sign-in's refreshes held, and its foreground spent a rotation of the new
     * pair on the old session's debt. Called under [sessionLock], with the
     * clear or the write it belongs to.
     */
    private fun forgetRefreshState() {
        refreshHold = null
        refreshFailures = 0
        refreshPending = false
        signedOutReason = null
    }

    /**
     * Records what a refresh that kept the session left behind ([hold]: a
     * hold, a backoff, a retry owed) only while the session is still the one
     * the refresh was sent for: the generation it started in ([genAtStart]),
     * and the refresh token it [presented] still the stored one. A refresh
     * outlives its caller, so a sign-out and a sign-in ([forgetRefreshState])
     * can land while it is on the wire; its answer then says nothing about the
     * new session, which must not inherit its hold (L1). Under [sessionLock],
     * so a sign-out or a sign-in comes wholly before the check or wholly after
     * the hold, which it then forgets.
     */
    private inline fun holdIfSameSession(genAtStart: Long, presented: String, hold: () -> Unit) {
        synchronized(sessionLock) {
            if (sessionGeneration.get() == genAtStart && tokenManager.getRefreshToken() == presented) hold()
        }
    }

    /**
     * MR-1771 / MR-2500: the app came to the foreground. A refresh that was
     * held (429) or is backing off (403, 5xx, no answer) is retried now, with
     * the same token and through the same single-flight path, once its wait
     * is over: never sooner, and never on a timer, so an idle app sends
     * nothing. Null when no retry is owed or its wait still runs. The caller
     * signs the UI out on UNAUTHORIZED, as for any other refresh.
     */
    internal suspend fun retryHeldRefresh(): RefreshOutcome? {
        if (!refreshPending || refreshHoldMs() != null) return null
        return refreshToken(tokenManager.getAccessToken())
    }

    /**
     * Makes a refresh's fence check and the write it guards one step against a
     * sign-out's clear (round 7). A refresh now outlives the caller that
     * started it, so logout()'s clear can land while its fence is being read —
     * between "the stored refresh token is still the one presented" and
     * setTokens. Both run under this lock, so the clear comes wholly before
     * the check (which then fails) or wholly after the write (which it then
     * wipes). A sign-in's write takes it too ([storeSignInTokens]). A plain
     * monitor, not a Mutex: nothing inside suspends, and logout's clear must
     * not gain a cancellable suspension point.
     */
    private val sessionLock = Any()

    /**
     * Monotonic session generation. Bumped on logout()/deleteAccount() so an
     * in-flight refreshToken() that started before the sign-out can detect it
     * completed too late and drop its rotated tokens instead of resurrecting a
     * signed-out session on disk (parity with iOS APIClient's SessionGeneration).
     * Bumped together with the clear, under [sessionLock], never ahead of a
     * server call (see logout()).
     */
    private val sessionGeneration = AtomicLong(0)

    /** Counts the sign-ins stored ([storeSignInTokens]), under [sessionLock]. */
    private val signIns = AtomicLong(0)

    /**
     * Which session is stored: a clear moves [generation], a sign-in moves
     * [signIns]. A token refresh moves neither, whoever asked for it.
     */
    private data class SessionStamp(val generation: Long, val signIns: Long)

    private fun sessionStamp(): SessionStamp =
        synchronized(sessionLock) { SessionStamp(sessionGeneration.get(), signIns.get()) }

    /** Whether a sign-in was stored after [started]. A sign-out alone is not one. */
    private fun signedInSince(started: SessionStamp): Boolean = signIns.get() != started.signIns

    private val _accountErasures = MutableStateFlow(0L)

    /**
     * Counts the account erasures this server CONFIRMED (a plain deletion's
     * 2xx, [clearAfterErasure]); never a hold, a refusal or an inference.
     * VpnManager ends the session on each new value (MR-2338), so the tunnel
     * comes down with the account even when no screen is there to see it.
     */
    val accountErasures: StateFlow<Long> = _accountErasures.asStateFlow()

    /**
     * Store the pair a sign-in returned, under [sessionLock] like every other
     * token write and clear. A refresh's fence is "check the generation and the
     * stored refresh token, then write" inside that lock; a sign-in writing
     * outside it could land between the check and the write, and a refresh of
     * the previous session then wrote its rotated pair over the one just
     * signed in (review of #463). BirdoRepositoryTest pins that each sign-in path holds
     * the lock while it writes. A new session owes nothing to a hold the last
     * one earned ([forgetRefreshState], L1), with or without a sign-out first.
     *
     * [onlyIn]: store nothing unless that session is still the one here. A
     * number change renews its own session, never one that came after it.
     */
    private fun storeSignInTokens(accessToken: String, refreshToken: String, onlyIn: SessionStamp? = null) {
        synchronized(sessionLock) {
            if (onlyIn != null && sessionStamp() != onlyIn) return
            tokenManager.setTokens(accessToken, refreshToken)
            signIns.incrementAndGet()
            forgetRefreshState()
            // MR-2613 (D-2): the next sign-in is what ends a sign-out's latch.
            signingOut = false
        }
    }

    /**
     * MR-2613 (D-2, review of #475 / #666): set from the sign-out's first
     * step ([beginSignOut]) until the next sign-in ([storeSignInTokens]).
     * The sign-out window is up to the peer release's 10 s and the server
     * half's 15 s, and a dial's /vpn/connect, a heartbeat or a superseded
     * release still out in it got a 401 and refreshed: a session the user had
     * just ended was renewed, or a token the server half was about to present
     * was spent. While it is set, [refreshToken] sends nothing and answers
     * TRANSIENT, so a 401 reaches its caller as "temporarily unavailable"
     * (503), never as a sign-out of its own, which would clear the tokens
     * before the server half read them. A refresh already on the wire still
     * lands its pair: the server has consumed the token it presented, and
     * [endServerSession] waits for it and signs out with what it landed
     * (MR-2532).
     */
    @Volatile private var signingOut = false

    /**
     * MR-2613 (D-2): the sign-out has begun. Called by
     * VpnManager.disconnectForSignOut, before the teardown and the peer
     * release, and by [logout]. Nothing calls a sign-out off: only the next
     * sign-in ends the latch.
     */
    fun beginSignOut() {
        signingOut = true
    }

    // ── Server cache ─────────────────────────────────────────────

    @Volatile private var cachedServers: List<VpnServer>? = null
    @Volatile private var serverCacheTimestamp: Long = 0L

    // ── Subscription cache ──────────────────────────────────────
    @Volatile private var cachedSubscription: SubscriptionStatus? = null
    @Volatile private var subscriptionCacheTimestamp: Long = 0L

    // ── Plan-gating table (MR-1517) ─────────────────────────────
    /**
     * The server's plan-gating table from the last client config that carried
     * one ([ClientConfigResponse.planGates]). Held here, not in a ViewModel,
     * because the tile, the widget and VpnManager's headless dials gate on it
     * too. Not persisted, and not per account (the table is public): a cold
     * process gates on the built-in table until the app fetches the config.
     */
    @Volatile private var serverPlanGates: PlanGates? = null

    /**
     * The server's plan-gating table, or null for the built-in one
     * ([app.birdo.vpn.shared.model.planHasFeature]).
     */
    fun cachedPlanGates(): PlanGates? = serverPlanGates

    /** Server list is considered fresh for 60 seconds. */
    companion object {
        /**
         * Path of the public client-config route, appended to
         * `BuildConfig.WEB_BASE_URL` — NOT to the Retrofit base URL, which is
         * the API host. See [getClientConfig].
         */
        internal const val CLIENT_CONFIG_PATH = "/api/client-config"

        private const val SERVER_CACHE_TTL_MS = 60_000L

        /** The status [deleteAccount] reports when the server held the deletion instead (MR-179). */
        internal const val HTTP_ACCEPTED = 202

        /** The status [deleteAccount] reports for a hold that was already waiting (409 change_already_pending). */
        internal const val HTTP_CONFLICT = 409
        private const val HTTP_OK = 200

        /** `algorithm` of the only proof-of-work the server issues. */
        private const val POW_ALGORITHM = "sha256-leading-zero-bits"

        /** A fresh challenge lives at least this long (the server's default is 300 s). */
        private const val POW_DEFAULT_LIFE_S = 300

        /** Stop solving this long before the challenge expires: a nonce found later is refused as expired. */
        private const val POW_EXPIRY_MARGIN_MS = 5_000L

        /** One fresh challenge after a refusal, then one request without a proof. */
        private const val POW_MAX_RETRIES = 2

        /** `pow.op` of a sign-in refusal that asks for a proof (A-M78). */
        internal const val LOGIN_POW_OP = "login"

        /** `details.code` values after which a new challenge changes the answer (docs/SIGNUP-PROOF-OF-WORK.md section 4). */
        private val POW_RETRY_CODES = setOf("pow_difficulty_raised", "pow_expired", "pow_replayed", "pow_invalid", "pow_required")
        /** Subscription is considered fresh for 30 seconds. */
        private const val SUBSCRIPTION_CACHE_TTL_MS = 30_000L

        /**
         * Whole budget for logout's best-effort server-side revocation.
         *
         * The call runs through the auto-refresh path, which on an expired
         * access token costs three round trips (401 → refresh → retry).
         * NetworkModule's `callTimeout` bounds each of those at 45 s, so the
         * three together can still be over two minutes of spinner on a button
         * whose local half has already succeeded. That is why the bound for the
         * WHOLE sign-out lives here, at the coroutine level, rather than being
         * left to the per-call HTTP limit.
         *
         * `internal` so the regression test can assert against the real budget
         * instead of restating 15_000 and quietly drifting from it.
         */
        internal const val LOGOUT_SERVER_CALL_TIMEOUT_MS = 15_000L

        /**
         * [sendHeartbeat] with no key id to beat for. Distinct from a transport
         * failure (code 0): VpnManager treats it as the invariant failure it
         * is — a Connected session the backend is about to reap — rather than
         * looping on it silently (A1-005).
         */
        const val CODE_NO_ACTIVE_KEY = -1
    }

    /**
     * Guards the stored WireGuard key id. A connect writes it and a disconnect
     * clears it, from different coroutines; without the lock a Disconnect's
     * late DELETE cleared the id the NEXT session had just stored (A1-005).
     */
    private val keyIdLock = Any()

    fun invalidateServerCache() {
        cachedServers = null
        serverCacheTimestamp = 0L
    }

    fun invalidateSubscriptionCache() {
        cachedSubscription = null
        subscriptionCacheTimestamp = 0L
    }

    /** Last cached subscription, if still fresh — for instant UI on tab switch. */
    fun cachedSubscriptionOrNull(): SubscriptionStatus? {
        val cached = cachedSubscription ?: return null
        return if (System.currentTimeMillis() - subscriptionCacheTimestamp < SUBSCRIPTION_CACHE_TTL_MS) cached
        else null
    }

    // ── Auth ─────────────────────────────────────────────────────

    /**
     * FIX C-2: Login now returns LoginResult which may be either a Success
     * (with tokens) or a TwoFactorRequired (with a challenge token).
     * Tokens are only stored on Success.
     */
    suspend fun login(email: String, password: String): ApiResult<LoginResult> =
        guarded {
            val device = deviceInfoProvider.current()
            val (response, rawError) = sendWithLoginProof { pow ->
                api.login(LoginRequest(
                    email = email,
                    password = password,
                    deviceId = device.deviceId,
                    deviceName = device.deviceName,
                    deviceType = device.deviceType,
                    platform = device.platform,
                    platformVersion = device.platformVersion,
                    appVersion = device.appVersion,
                    pow = pow,
                ))
            }
            if (response.isSuccessful && response.body() != null) {
                val body = response.body()!!
                val result = body.toLoginResult()
                // Only store tokens when login is fully complete (no 2FA pending)
                if (result is LoginResult.Success) {
                    val tokens = result.tokens
                    if (tokens.accessToken.isBlank()) return errors.unexpected()
                    storeSignInTokens(tokens.accessToken, tokens.refreshToken)
                }
                ApiResult.Success(result)
            } else {
                errorFromBody(response, rawError, ErrorContext.SIGN_IN, R.string.error_sign_in_failed)
            }
        }

    /**
     * Native SSO: exchange the web broker's handoff code (+ our PKCE verifier)
     * for tokens. Mirrors [login] — tokens stored only on a complete Success
     * (no 2FA pending). The response is the same shape as password login.
     */
    suspend fun exchangeNativeOAuth(code: String, codeVerifier: String): ApiResult<LoginResult> =
        guarded {
            val device = deviceInfoProvider.current()
            val response = api.exchangeNativeOAuth(NativeOAuthExchangeRequest(
                code = code,
                codeVerifier = codeVerifier,
                deviceId = device.deviceId,
                deviceName = device.deviceName,
                deviceType = device.deviceType,
                platform = device.platform,
                platformVersion = device.platformVersion,
                appVersion = device.appVersion,
            ))
            if (response.isSuccessful && response.body() != null) {
                val result = response.body()!!.toLoginResult()
                if (result is LoginResult.Success) {
                    val tokens = result.tokens
                    if (tokens.accessToken.isBlank()) return errors.unexpected()
                    storeSignInTokens(tokens.accessToken, tokens.refreshToken)
                }
                ApiResult.Success(result)
            } else {
                errorFrom(response, ErrorContext.SIGN_IN, R.string.error_sign_in_failed)
            }
        }

    /**
     * FIX C-2: Verify 2FA code after receiving a challenge token from login.
     * Failures carry [FailureReason.INVALID_CODE] or
     * [FailureReason.CHALLENGE_EXPIRED] so the caller can tell a mistyped code
     * from a sign-in that has to start over (A2-008).
     */
    suspend fun verifyTwoFactor(challengeToken: String, code: String): ApiResult<TwoFactorVerifyResponse> =
        guarded {
            val response = api.verifyTwoFactor(TwoFactorVerifyRequest(challengeToken, code))
            if (response.isSuccessful && response.body() != null) {
                val body = response.body()!!
                val tokens = body.tokens
                if (body.ok && tokens != null) {
                    storeSignInTokens(tokens.accessToken, tokens.refreshToken)
                }
                ApiResult.Success(body)
            } else {
                errorFrom(response, ErrorContext.TWO_FACTOR, R.string.error_two_factor_failed)
            }
        }

    /**
     * FIX C-1: Persist rotated refresh token from refresh response.
     * Fences against a concurrent logout/delete (finding #6) and separates a
     * definitive 401 from a transient failure (finding #7).
     *
     * THE REFRESH RULE (MR-1771, MR-2500; birdo-web backend/contract/README.md,
     * "Token refresh"). Only a 401 ends the session and clears the tokens. A
     * 429 holds the next refresh for the server's wait ([RefreshRetry]); a
     * 5xx, a 403 or no answer holds it for a capped, jittered backoff. A held
     * refresh sends nothing and answers TRANSIENT at once; once the hold is
     * over, the next refresh (the next 401, or the app coming to the
     * foreground: [retryHeldRefresh]) presents the SAME stored refresh token,
     * which no answer but a 2xx or a 401 has touched. Nothing retries on a
     * timer.
     *
     * SINGLE-FLIGHT (A2-007). [staleAccessToken] is the access token the failed
     * request carried. Every caller that got a 401 queues on [refreshMutex]; the
     * first one through rotates the pair, and each later one finds the stored
     * access token already replaced, so its 401 has been answered and it retries
     * on the new token without spending another rotation. Before this, the four
     * requests a cold start fires after the one-hour access-token lifetime
     * (profile, plan, servers, update check) performed four back-to-back
     * rotations. iOS gets the same effect from one shared in-flight task
     * (APIClient.swift, RefreshCoordinator). Null (no token was sent) keeps
     * the old always-refresh behaviour.
     */
    internal suspend fun refreshToken(staleAccessToken: String? = null): RefreshOutcome {
        // The coroutine that wants the answer. The refresh runs in [refreshScope],
        // not in it, so cancelling it stops the WAITING at once while a round
        // trip already on the wire still finishes and is saved (round 7).
        val caller = currentCoroutineContext()[Job]
        // MR-2613 (D-2): during a sign-out nothing refreshes, and a 401 does
        // not wait on the lock behind a refresh on the wire either.
        if (signingOut) return RefreshOutcome.TRANSIENT
        return refreshScope.async { lockedRefresh(staleAccessToken, caller) }.await()
    }

    /**
     * [refreshToken] for a request that belongs to ONE session: a deletion or
     * its hold, a number change, a purchase, a voucher. SUCCESS, the word to
     * send it again, only while the session is still the one it [started] in.
     * After a sign-out or another sign-in it is TRANSIENT: the caller reports
     * a temporary failure and nothing is sent again (MR-3373).
     */
    private suspend fun refreshInSession(started: SessionStamp, staleAccessToken: String?): RefreshOutcome {
        val outcome = refreshToken(staleAccessToken)
        return if (outcome == RefreshOutcome.SUCCESS && sessionStamp() != started) RefreshOutcome.TRANSIENT else outcome
    }

    private suspend fun lockedRefresh(staleAccessToken: String?, caller: Job?): RefreshOutcome = refreshMutex.withLock {
        // MR-2613 (D-2): read again under the lock, for a caller that asked
        // before the sign-out began and queued here.
        if (signingOut) return@withLock RefreshOutcome.TRANSIENT
        if (staleAccessToken != null) {
            val current = tokenManager.getAccessToken()
            if (current != null && current != staleAccessToken) return@withLock RefreshOutcome.SUCCESS
        }
        val presented = tokenManager.getRefreshToken() ?: return@withLock RefreshOutcome.UNAUTHORIZED
        // MR-1771 / MR-2500: the server said when to ask again, or the last
        // refresh got no verdict and is backing off; asking sooner only earns
        // another refusal. The session stays as it is. A queued caller lands
        // here too, so one failed refresh is not re-sent by every 401 behind it.
        if (refreshHoldMs() != null) return@withLock RefreshOutcome.TRANSIENT
        // Captured BEFORE the network round-trip; compared after, so a sign-out
        // that lands mid-flight is detected.
        val genAtStart = sessionGeneration.get()
        // By the time the server answers it has already CONSUMED the presented
        // refresh token, so a round trip once sent is finished and saved whoever
        // stopped waiting (round 6 P3-3: dropping it made the next refresh replay
        // the used token, which the server reads as theft — an account-wide
        // revoke). A caller that gave up while still QUEUED here sent nothing,
        // though, and spending a rotation nobody will read only churns the pair;
        // before round 7 its own cancellation stopped it at the lock.
        if (caller?.isActive == false) return@withLock RefreshOutcome.TRANSIENT
        try {
            val response = api.refreshToken(RefreshRequest(presented))
            if (response.isSuccessful && response.body() != null) {
                // The server answered with a pair: whatever the fence below
                // decides, the backoff starts over (MR-2500).
                refreshFailures = 0
                refreshPending = false
                val body = response.body()!!
                // Logout fence + CAS: if a logout/delete bumped the generation,
                // or the stored refresh token no longer matches the one we
                // presented, a sign-out (or a competing refresh) landed while we
                // were in flight — drop the rotated pair rather than re-persist
                // a signed-out session. Treated as TRANSIENT so it neither forces
                // a second logout nor resurrects the session. Under [sessionLock]
                // so logout()'s clear cannot land between the check and the write.
                synchronized(sessionLock) {
                    if (sessionGeneration.get() != genAtStart ||
                        tokenManager.getRefreshToken() != presented
                    ) {
                        // MR-2532: a sign-out landed while this refresh was on
                        // the wire. The session it just renewed is not stored,
                        // so it is revoked with the token it was handed: the
                        // sign-out itself could only present the consumed one.
                        if (sessionGeneration.get() != genAtStart) revokeLateRotation(body.refreshToken ?: presented)
                        RefreshOutcome.TRANSIENT
                    } else {
                        // DURABILITY: the server has CONSUMED the presented refresh
                        // token by the time this response arrives. Persist the rotated
                        // pair through ONE synchronous commit (setTokens) — the old
                        // setAccessToken/setRefreshToken pair used apply(), so an
                        // Android process kill before the async flush replayed the
                        // consumed token on next launch and tripped server-side theft
                        // detection (account-wide revocation incl. WG peers).
                        val rotated = body.refreshToken
                        if (rotated != null) {
                            tokenManager.setTokens(body.accessToken, rotated)
                        } else {
                            tokenManager.setAccessToken(body.accessToken)
                        }
                        RefreshOutcome.SUCCESS
                    }
                }
            } else if (response.code() == 401) {
                // Definitive: the server rejected this refresh token — so DISCARD it.
                //
                // Not clearing it is what turned one dead token into a storm. The
                // VPN heartbeat runs every 30s and, on 401, called refreshToken()
                // with the SAME stored token, forever: nothing here cleared it and
                // the loop only logs the failure. Server-side, every replay of a
                // consumed jti re-ran reuse detection and revoked the account's
                // sessions AND every WireGuard peer — four revocations in one
                // minute in production on 2026-07-28, for one anonymous session,
                // while the user sat behind a tunnel whose peer was already gone.
                //
                // The server is now idempotent about this, but the client must not
                // replay either: already-shipped app versions cannot be fixed by a
                // release, so both halves need to hold on their own.
                //
                // Bump BEFORE clearing, matching logout()/deleteAccount(): an
                // in-flight refresh completing after this point then sees the new
                // generation and drops its rotated tokens instead of resurrecting
                // a dead session.
                //
                // FENCED like the success branch (round 7): a refresh outlives the
                // caller that started it, so by the time this 401 arrives the user
                // may have signed out and straight back in. The token it rejects
                // is then the OLD account's, already gone, and clearing would wipe
                // the NEW account's pair. Discard only while the session is still
                // the one this refresh started in and the stored token is still
                // the one presented; otherwise there is nothing of ours to clear,
                // and TRANSIENT neither signs the new session out nor touches it.
                //
                // The ONLY answer that ends a session (MR-1771, MR-2500).
                refreshFailures = 0
                refreshPending = false
                // MR-3300: the server may say why it ended the session.
                val reason = SignedOutReason.ofRefusal(runCatching { response.errorBody()?.string() }.getOrNull())
                synchronized(sessionLock) {
                    if (sessionGeneration.get() == genAtStart &&
                        tokenManager.getRefreshToken() == presented
                    ) {
                        sessionGeneration.incrementAndGet()
                        tokenManager.clearAll()
                        forgetRefreshState()
                        signedOutReason = reason
                        RefreshOutcome.UNAUTHORIZED
                    } else {
                        RefreshOutcome.TRANSIENT
                    }
                }
            } else if (response.code() == 403) {
                // Deliberately does NOT destroy the tokens, and (MR-1771) no
                // longer signs out either. A 403 on this path is not always the
                // token's fault: an infrastructure-level block returns it too —
                // the Caddy client-ip regression put every user into one
                // rate-limit bucket and the API answered 403 across the board.
                // Wiping credentials on that would have irrecoverably signed out
                // the entire userbase during an outage that had nothing to do
                // with their tokens. The caller gets a transient failure: not a
                // 401, so nothing signs the user out, and not a 403, so
                // Auto-Connect does not read it as the server refusing the relay.
                // The refresh backs off like a 5xx instead of being re-sent by
                // every request's 401.
                holdIfSameSession(genAtStart, presented) { backOffRefresh(null) }
                RefreshOutcome.TRANSIENT
            } else if (response.code() == 429) {
                // MR-1771: every limiter on the route answers before the token
                // is read, so the 429 is never a verdict on it: nothing is
                // cleared, no refresh is sent before the wait is over (the
                // Retry-After header, else `details.retryAfter`, else 60 s), and
                // the next one presents the same token. A named wait is
                // clamped to 1 s .. 60 s, and a 0 is 1 s (one table with
                // Desktop #467).
                val wait = RefreshRetry.rateLimitedWaitMs(
                    runCatching { response.headers()["Retry-After"] }.getOrNull(),
                    runCatching { response.errorBody()?.string() }.getOrNull(),
                )
                holdIfSameSession(genAtStart, presented) {
                    refreshHold = clock() to wait
                    refreshPending = true
                }
                RefreshOutcome.TRANSIENT
            } else {
                // MR-2500: a 5xx, an unexpected status (a 426 included), or a
                // 2xx without a pair in it. The credentials may still be valid,
                // and a 503 says the token is intact (a session-store outage;
                // once the server half of MR-2500 lands, also a failed rotation
                // that restored the token): keep it, and back off, never sooner
                // than a Retry-After the server sent (clamped to 1 s .. 60 s).
                // The caller is told it is transient, and nothing retries until
                // the next request or the foreground after the hold.
                val serverWait = RefreshRetry.headerWaitMs(runCatching { response.headers()["Retry-After"] }.getOrNull())
                holdIfSameSession(genAtStart, presented) { backOffRefresh(serverWait) }
                RefreshOutcome.TRANSIENT
            }
        } catch (e: Exception) {
            // Network error / timeout / a pin failure / a body that would not
            // parse — transient, keep the session, and back off before the
            // same token is presented again (MR-2500).
            if (e !is CancellationException) holdIfSameSession(genAtStart, presented) { backOffRefresh(null) }
            RefreshOutcome.TRANSIENT
        }
    }

    suspend fun loginAnonymous(anonymousId: String, password: String? = null): ApiResult<AnonymousLoginResponse> =
        guarded {
            val device = deviceInfoProvider.current()
            val (response, rawError) = sendWithLoginProof { pow ->
                api.loginAnonymous(AnonymousLoginRequest(
                    anonymousId = anonymousId,
                    password = password,
                    deviceId = device.deviceId,
                    deviceName = device.deviceName,
                    deviceType = device.deviceType,
                    platform = device.platform,
                    platformVersion = device.platformVersion,
                    appVersion = device.appVersion,
                    pow = pow,
                ))
            }
            if (response.isSuccessful && response.body() != null) {
                val body = response.body()!!
                val tokens = body.tokens
                if (body.ok && tokens != null) {
                    storeSignInTokens(tokens.accessToken, tokens.refreshToken)
                }
                ApiResult.Success(body)
            } else {
                errorFromBody(response, rawError, ErrorContext.ANONYMOUS_SIGN_IN, R.string.error_sign_in_failed)
            }
        }

    /**
     * Told when a proof-of-work (sign-up, or a sign-in answering a failed-sign-in
     * spike) starts (true) and ends (false), so the sign-in screen can say "checking this device" while it runs. A property and
     * not a parameter so [registerAnonymous]'s signature stays as it was. The
     * caller clears it when it is done.
     */
    @Volatile
    var signupPowProgress: ((checking: Boolean) -> Unit)? = null

    /** The solver; a seam for tests, which cannot wait for 2^20 hashes. */
    internal var powSolver: suspend (challenge: String, bits: Int) -> String = { c, b -> SignupPow.solve(c, b) }

    /**
     * A fresh challenge for [op] (`signup`, or `login` during a sign-in spike),
     * solved. Null whenever there is nothing to send
     * (endpoint failed, answer unusable, difficulty out of range, not solved
     * before the challenge expires): the caller then signs up without a proof and
     * the server decides. Only cancellation propagates.
     */
    private suspend fun fetchAndSolvePow(op: String = "signup"): PowSolution? {
        val c = try {
            val r = api.powChallenge(PowChallengeRequest(op))
            if (r.isSuccessful) r.body() else null
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        } ?: return null
        if (c.algorithm != POW_ALGORITHM || c.op != op || c.challenge.isBlank() ||
            c.challenge.length > SignupPow.MAX_CHALLENGE_LENGTH ||
            c.difficulty !in SignupPow.MIN_BITS..SignupPow.MAX_SOLVABLE_BITS
        ) return null
        val lifeMs = (if (c.expiresInSeconds > 0) c.expiresInSeconds else POW_DEFAULT_LIFE_S) * 1000L
        signupPowProgress?.invoke(true)
        try {
            val nonce = withTimeoutOrNull((lifeMs - POW_EXPIRY_MARGIN_MS).coerceAtLeast(POW_EXPIRY_MARGIN_MS)) {
                powSolver(c.challenge, c.difficulty)
            } ?: return null
            return PowSolution(c.challenge, nonce)
        } finally {
            signupPowProgress?.invoke(false)
        }
    }

    /**
     * A sign-in request, sent once WITHOUT a proof and, only when the server
     * answers 429 `pow_required` for the `login` operation (a failed-sign-in
     * spike, birdo-web `LoginAbuseService`), once more WITH one (A-M78 /
     * MR-2139). The challenge comes from the fixed `auth/pow/challenge` route
     * and is solved by the sign-up solver. The second answer is final: never a
     * loop. Nothing is solved for any other code or op, a missing `pow`, or a
     * challenge the app will not attempt (the original refusal is then the
     * answer). A cancel propagates before anything more is sent.
     *
     * Returns the final response and its error body, which can be read once.
     */
    private suspend fun <T> sendWithLoginProof(send: suspend (PowSolution?) -> Response<T>): Pair<Response<T>, String?> {
        val first = send(null)
        if (first.isSuccessful) return first to null
        val raw = runCatching { first.errorBody()?.string() }.getOrNull()
        if (first.code() != 429) return first to raw
        val envelope = ApiErrorMapper.parseEnvelope(raw)
        if (envelope?.code != "pow_required" || envelope.powOp != LOGIN_POW_OP) return first to raw
        val proof = fetchAndSolvePow(LOGIN_POW_OP) ?: return first to raw
        val second = send(proof)
        return second to if (second.isSuccessful) null else runCatching { second.errorBody()?.string() }.getOrNull()
    }

    /**
     * Create a NEW anonymous account in-app and store its tokens. Same response
     * shape as loginAnonymous; the 24-digit ID is returned so the UI can tell
     * the user to save it.
     *
     * MR-2152: the server issues and checks a sign-up proof-of-work, and an app
     * that sends none lands in its stricter "legacy" tier. So a challenge is
     * fetched and solved first (off the main thread, cancellable) and sent as
     * `pow`. If the server answers that the proof is stale or used up
     * (`pow_difficulty_raised`, `pow_expired`, `pow_replayed`, `pow_invalid`) or
     * required, ONE fresh challenge is tried; if that is refused too, the sign-up
     * is sent once without a proof, which is what the contract tells a slow phone
     * to do. At most three requests, never a loop.
     */
    suspend fun registerAnonymous(): ApiResult<AnonymousLoginResponse> =
        guarded { registerAnonymousWithPow() }

    private suspend fun registerAnonymousWithPow(): ApiResult<AnonymousLoginResponse> {
        val device = deviceInfoProvider.current()
        var pow = fetchAndSolvePow()
        var retries = 0
        while (true) {
            val response = api.registerAnonymous(AnonymousRegisterRequest(
                deviceId = device.deviceId,
                deviceName = device.deviceName,
                deviceType = device.deviceType,
                platform = device.platform,
                platformVersion = device.platformVersion,
                appVersion = device.appVersion,
                pow = pow,
            ))
            if (response.isSuccessful && response.body() != null) {
                val body = response.body()!!
                val tokens = body.tokens
                if (body.ok && tokens != null) {
                    storeSignInTokens(tokens.accessToken, tokens.refreshToken)
                }
                return ApiResult.Success(body)
            }
            val raw = runCatching { response.errorBody()?.string() }.getOrNull()
            val code = ApiErrorMapper.parseEnvelope(raw)?.code
            if (code in POW_RETRY_CODES && retries < POW_MAX_RETRIES) {
                retries++
                // The last try goes without a proof: the server decides.
                pow = if (retries < POW_MAX_RETRIES) fetchAndSolvePow() else null
                continue
            }
            return errorFromBody(response, raw, ErrorContext.ANONYMOUS_REGISTER, R.string.error_anon_register_failed)
        }
    }

    /**
     * Sign out: kill the session SERVER-side, then clear local state.
     *
     * Access tokens live one hour and refresh tokens thirty days, so the
     * ordinary case (open the app, use it, come back later, tap "Log out")
     * holds an EXPIRED access token, and a bare /auth/logout answered 401: the
     * user saw a clean sign-out while the refresh lineage stayed alive on the
     * server for up to another thirty days. A refresh first (the old fix, via
     * withAutoRefresh) could not run while a refresh was held (MR-1771 /
     * MR-2500), and a refresh only to log out risks the reuse response.
     *
     * MR-2532 (owner decision 2026-11-20, option a): sign-out NEVER refreshes.
     * [endServerSession] sends the REFRESH token itself to /auth/logout when the
     * access token cannot be presented or a refresh is held or owed, and the
     * server revokes exactly that session, issuing nothing.
     *
     * Everything after the call stays UNCONDITIONAL. Local sign-out must happen
     * even when the device is offline, the server is down, or the refresh token
     * is itself dead — "Log out" can never leave the user signed in on the
     * handset. The server half is best-effort and time-boxed: at most two
     * round trips, and OkHttp allows 30 s each, far longer than anyone will
     * watch a spinner for a button whose local work is already done. On
     * timeout the local clear still runs.
     */
    suspend fun logout() {
        // MR-2613 (D-2): latched first, before endServerSession waits for a
        // refresh on the wire, so nothing queues a refresh behind it.
        // VpnManager.disconnectForSignOut has normally set it already.
        beginSignOut()
        // The session generation is bumped AFTER the server call, with the clear
        // (as deleteAccount does), never before it. A refresh still in flight
        // when the user signs out (one the sign-out disconnect's 10 s bound gave
        // up on, say) has already had its presented refresh token CONSUMED by
        // the server. Bumped first, its fence dropped the rotated pair and the
        // consumed token stayed on disk (review of #463). Bumped here, that
        // refresh lands its pair, and endServerSession waits for it and signs
        // out with what it landed, never with the consumed token.
        try {
            withTimeout(LOGOUT_SERVER_CALL_TIMEOUT_MS) { endServerSession() }
        } catch (_: TimeoutCancellationException) {
            // The time box ran out: the local sign-out proceeds.
        } catch (e: CancellationException) {
            // The caller was cancelled (AuthViewModel's scope, cleared with
            // the activity): it stops waiting at once, and the finally below
            // still signs out locally before this reaches it.
            throw e
        } catch (_: Exception) {
            // Best effort: the local sign-out proceeds regardless.
        } finally {
            // MUST-STAY (MR-2761, review of #702): NonCancellable, in a
            // finally. logout() latched the repository above, and only a sign-in
            // clears that latch, so a sign-out that stopped before this point
            // would leave the tokens stored and every refresh answering
            // "temporarily unavailable" until the next sign-in. This used to
            // run only because the catch above swallowed the caller's
            // CancellationException. Keep it local and quick: nothing in here
            // waits on the network (round 6: NonCancellable around a round trip
            // stretched every caller's time limit).
            withContext(NonCancellable) {
                // Bump and clear as ONE step under [sessionLock] (finding #6,
                // round 7): a refresh committing its rotated pair right now —
                // logout's own, past the timeout above, or anyone's — either
                // lands wholly before (and is wiped here) or sees the new
                // generation and the cleared token, and drops it.
                synchronized(sessionLock) {
                    sessionGeneration.incrementAndGet()
                    tokenManager.clearAll()
                    forgetRefreshState()
                }
                invalidateServerCache()
                invalidateSubscriptionCache()
                // MR-953 F5: the API answers kept for Stealth go with an explicit
                // sign-out, not with a dead session (TokenManager.clearAll).
                DohResolver.forgetRememberedAnswers()
                // PRIVACY: the per-install ML-KEM public key would otherwise be
                // sent unchanged by the NEXT account signed in on this handset,
                // linking the two (audit D-15). Best effort — sign-out must
                // complete regardless.
                forgetPostQuantumKeypair()
            }
        }
    }

    /**
     * MR-2532: a refresh that rotated the pair after a sign-out landed. Its
     * pair is never stored (the fence in [lockedRefresh]), and the session it
     * renewed is revoked with the refresh token it was handed, so a refresh on
     * the wire at the moment of the sign-out cannot leave a session alive.
     * Skipped while a session is stored (a sign-in since). Best effort, in the
     * refresh's own scope; nothing waits for it.
     */
    private fun revokeLateRotation(refreshToken: String) {
        refreshScope.launch {
            // Review of #666 (M1, L3): never while a session is stored. The user
            // may have signed in again meanwhile. The server ends that session,
            // its sign-in's successor and the device's older sign-ins, never a
            // later sign-in (web #960); nothing is revoked while a session is
            // stored anyway. The request itself carries no bearer
            // ([BirdoApi.logoutWithRefreshToken]).
            if (tokenManager.getRefreshToken() != null) return@launch
            try {
                api.logoutWithRefreshToken(RefreshRequest(refreshToken))
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // Best effort: the session then ends at its own expiry.
            }
        }
    }

    /**
     * MR-2532: the server half of [logout]. It never refreshes.
     *
     * 1. A refresh already on the wire is waited for (it holds [refreshMutex]):
     *    the token it presented is consumed, and the pair read next is the one
     *    it lands. Presenting the consumed token again would read as a reuse.
     * 2. With a usable access token and no refresh held or owed: /auth/logout
     *    with the bearer, as before. Any answer but a 401 ends it.
     * 3. Otherwise, or on that 401: /auth/logout with the REFRESH token in the
     *    body ([BirdoApi.logoutWithRefreshToken]). The server revokes exactly
     *    that session and issues nothing; it refuses a token it does not know
     *    without any reuse response.
     */
    private suspend fun endServerSession() {
        refreshMutex.withLock { /* a refresh on the wire lands its pair first */ }
        val refresh = tokenManager.getRefreshToken()
        val held = refreshHoldMs() != null || refreshPending
        if (tokenManager.hasUsableAccessToken() && !held) {
            val answer = api.logout()
            if (answer.code() != 401 || refresh == null) return
        }
        if (refresh != null) api.logoutWithRefreshToken(RefreshRequest(refresh))
    }

    /**
     * GDPR Art. 17: Delete the user's account and all associated data.
     * Requires password re-confirmation to prevent deletion via stolen JWT.
     * On success, clears all local tokens and cached data.
     *
     * Sent around the tunnel even while Connected (REVIEW-AND2-002). The
     * server revokes every peer of the account before it answers, and since
     * D-6 the request rode this device's own peer: the success reply was
     * dropped at the node, the dialog said deletion failed, and nothing below
     * ran — no Play "still billing" notice, no device-id or ML-KEM rotation,
     * no sign-out — while the dead tunnel left the device blocked behind a
     * sign-in prompt for an account that no longer existed. The VPN is still
     * torn down only after this succeeds (A2-005).
     */
    suspend fun deleteAccount(
        password: String?,
        twoFactorCode: String? = null,
        accountNumber: String? = null,
        emailCode: String? = null,
    ): ApiResult<DeleteAccountResponse> =
        when (val answer = sendDeletion(DeleteAccountRequest(password, twoFactorCode, accountNumber, emailCode))) {
            is DeletionAnswer.Refused -> answer.error
            is DeletionAnswer.Deleted -> ApiResult.Success(answer.response)
            // MR-179: a 202 hold is never a deletion, whatever asked for it.
            // Nothing local was cleared; the caller re-reads the holds. A
            // hold that was ALREADY waiting (409 change_already_pending) may
            // have been filed elsewhere (the website, another device), so it
            // keeps its 409: only a 202 is a hold this session just filed,
            // and only that one does signing out cancel (review of #616).
            is DeletionAnswer.Held -> errors.unexpected().copy(code = HoldOrigin.statusFor(answer.held))
        }

    /**
     * MR-179 hold fallback (birdo-web #883): ask the server to delete the
     * account in 24 hours, for a user who cannot present the step-up factor
     * (a lost account number). Same route, method and body as [deleteAccount],
     * with `stepUpMethod: "hold"`; the password and 2FA code still go where
     * the account has them.
     *
     * Nothing a hold request answers clears anything (review of #616): a
     * [DeletionHoldResult.Held] (202 `change_pending`, or 409
     * `change_already_pending`) leaves the account, the session, the tokens
     * and the tunnel as they are, and so does every other answer. A 2xx that
     * is not the hold (the server never deletes at once for a hold) is an
     * unexpected answer, never a deletion. Every refusal comes back as the
     * mapped error.
     */
    suspend fun requestDeletionHold(password: String?, twoFactorCode: String? = null): ApiResult<DeletionHoldResult.Held> =
        when (
            val answer = sendDeletion(
                DeleteAccountRequest(password = password, twoFactorCode = twoFactorCode, stepUpMethod = DeletionHoldWire.METHOD_HOLD),
            )
        ) {
            is DeletionAnswer.Refused -> answer.error
            is DeletionAnswer.Held -> ApiResult.Success(answer.held)
            // Unreachable: sendDeletion never confirms a deletion for a hold.
            is DeletionAnswer.Deleted -> errors.unexpected().copy(code = HTTP_OK)
        }

    /** What one deletion request answered, before the caller's mapping. */
    private sealed interface DeletionAnswer {
        data class Deleted(val response: DeleteAccountResponse) : DeletionAnswer
        data class Held(val held: DeletionHoldResult.Held) : DeletionAnswer
        data class Refused(val error: ApiResult.Error) : DeletionAnswer
    }

    /**
     * One `DELETE api/v1/gdpr/delete`, classified by STATUS as well as body:
     * a 2xx is a deletion only for a PLAIN request and only when it is not
     * the hold's 202. A hold whose `stepUp` cannot be read, and any other 2xx
     * to a hold request, is an error: never a success, never a deletion. The
     * local clean-up of a confirmed deletion runs here, once.
     */
    private suspend fun sendDeletion(request: DeleteAccountRequest): DeletionAnswer {
        val isHold = request.stepUpMethod == DeletionHoldWire.METHOD_HOLD
        val started = sessionStamp()
        val response = when (val sent = send(sameSession = true) { api.deleteAccount(request, AroundTunnel) }) {
            is Sent.Failed -> return DeletionAnswer.Refused(sent.error)
            is Sent.Answered -> sent.response
        }
        if (response.isSuccessful) {
            val body = response.body()
            if (DeletionHoldWire.isHoldAnswer(response.code(), body)) {
                // The hold of an earlier session is not shown in this one.
                if (signedInSince(started)) return DeletionAnswer.Refused(errors.temporarilyUnavailable())
                val held = DeletionHoldWire.holdOf(body?.stepUp)
                    ?: return DeletionAnswer.Refused(errors.unexpected().copy(code = response.code()))
                return DeletionAnswer.Held(DeletionHoldResult.Held(held, alreadyPending = false))
            }
            // Review of #616: a hold request is never answered with an
            // erasure, so `{}`, an empty or an odd 2xx assumes nothing.
            if (isHold) return DeletionAnswer.Refused(errors.unexpected().copy(code = response.code()))
            body ?: return DeletionAnswer.Refused(errors.unexpected())
            if (!clearAfterErasure(started)) return DeletionAnswer.Refused(errors.temporarilyUnavailable())
            return DeletionAnswer.Deleted(body)
        }
        val raw = runCatching { response.errorBody()?.string() }.getOrNull()
        if (response.code() == 409 &&
            DeletionHoldWire.errorCodeOf(raw) == DeletionHoldWire.ERROR_CHANGE_ALREADY_PENDING
        ) {
            // The hold that already waits: from `stepUp`, else `details`
            // (the API's exception filter passes only `details` through),
            // else from the list.
            val held = DeletionHoldWire.holdOfErrorBody(raw)
                ?: when (val listed = pendingDeletion()) {
                    is ApiResult.Success -> listed.data
                    is ApiResult.Error -> null
                }
            if (held != null) return DeletionAnswer.Held(DeletionHoldResult.Held(held, alreadyPending = true))
        }
        val mapped = errorFromBody(response, raw, ErrorContext.DELETE_ACCOUNT, R.string.error_delete_failed)
        // MR-179 (#883 final): a hold's 409 hold_unavailable, 429 (3 holds a
        // day) and 503 step_up_unavailable say more than the deletion mapping;
        // their `stepUp` is the factor ARRAY, never a hold.
        if (isHold) {
            errors.deletionHold(response.code(), raw)?.let {
                return DeletionAnswer.Refused(it.copy(retryAfterMs = mapped.retryAfterMs, serverCode = mapped.serverCode))
            }
        }
        return DeletionAnswer.Refused(mapped)
    }

    /**
     * What a CONFIRMED deletion (a 2xx erasure answer) clears. Never run from
     * an inference such as a session dying after a hold's applyAfter (review
     * of #616): that hold may have been cancelled elsewhere.
     *
     * False, clearing nothing, when somebody has signed in since the request
     * [started]: what is stored then belongs to that session (MR-3373). After
     * a sign-out alone it still clears, the device identity included.
     */
    private fun clearAfterErasure(started: SessionStamp): Boolean {
        // Clear local state — account no longer exists on the server.
        // Bump the generation to fence any in-flight refresh (finding #6),
        // and invalidate BOTH caches so the next account on this device can
        // never briefly read the deleted account's plan (finding #15) — the
        // server cache was already cleared, the subscription cache was not.
        synchronized(sessionLock) {
            if (signedInSince(started)) return false
            sessionGeneration.incrementAndGet()
            tokenManager.clearAll()
            forgetRefreshState()
        }
        invalidateServerCache()
        invalidateSubscriptionCache()
        // MR-953 F5: the API answers kept for Stealth go with the account.
        DohResolver.forgetRememberedAnswers()
        // PRIVACY: the deviceId would otherwise survive the deletion and
        // link the NEXT account registered on this handset to the one just
        // erased. Mint a fresh random identity so the erased account's
        // device fingerprint dies with it. (Since P1-dk-ssaid-device-linkage
        // the id is already random rather than SSAID-derived, so this is now
        // a rotation of a value nothing can recompute, not an escape from
        // one that can.)
        deviceInfoProvider.resetDeviceIdentity()
        // Same reasoning for the ML-KEM keypair (audit D-15).
        forgetPostQuantumKeypair()
        // Last, once the credentials are gone: the session ends now (MR-2338).
        _accountErasures.update { it + 1 }
        return true
    }

    /**
     * MR-179: the account's deletion on hold, from `GET auth/pending-changes`,
     * or null when there is none. Read only.
     */
    suspend fun pendingDeletion(): ApiResult<PendingDeletion?> =
        when (val result = withAutoRefresh(R.string.error_unexpected) { api.pendingChanges() }) {
            is ApiResult.Error -> result
            is ApiResult.Success -> ApiResult.Success(DeletionHoldWire.accountDeletionIn(result.data.pendingChanges))
        }

    /**
     * MR-179: cancel a held change. Success(true) when this call cancelled it,
     * Success(false) for 404 `pending_change_not_found` (already applied,
     * cancelled elsewhere or expired: the caller re-reads the list). Cancelling
     * keeps the account as it is, so it needs no step-up.
     */
    suspend fun cancelPendingChange(id: String): ApiResult<Boolean> {
        val response = when (val sent = send { api.cancelPendingChange(id) }) {
            is Sent.Failed -> return sent.error
            is Sent.Answered -> sent.response
        }
        return when {
            response.isSuccessful -> ApiResult.Success(true)
            response.code() == 404 -> ApiResult.Success(false)
            else -> errorFrom(response, ErrorContext.GENERAL, R.string.error_unexpected)
        }
    }

    /**
     * What deleting the account will and will not stop (second-pass #9). Read
     * only: nothing local changes whatever it returns, and callers treat an
     * error as "unknown" and fall back to the dialog's static store warning.
     */
    suspend fun deletionPreflight(): ApiResult<DeletionPreflightResponse> =
        withAutoRefresh(R.string.error_unexpected) { api.deletionPreflight() }

    /**
     * MR-179: e-mail the one-time deletion code to an SSO account (no password,
     * no 2FA). The refusals (429 past 3 an hour, 503 not sent) map under
     * [ErrorContext.DELETE_ACCOUNT].
     */
    suspend fun sendDeletionCode(): ApiResult<DeletionCodeResponse> =
        withAutoRefresh(R.string.error_delete_failed, ErrorContext.DELETE_ACCOUNT) { api.sendDeletionCode() }

    /** Never lets a keystore/file error turn a sign-out or deletion into a failure. */
    private fun forgetPostQuantumKeypair() {
        try {
            deviceInfoProvider.forgetPostQuantumKeypair()
        } catch (_: Exception) {
            // The next connect still works: it loads or regenerates the pair.
        }
    }

    // ── Generic auto-refresh wrapper ────────────────────────────

    /** What [send] ended with: the final HTTP response (body unread), or a failure it already mapped. */
    private sealed interface Sent<out T> {
        data class Answered<T>(val response: Response<T>) : Sent<T>
        data class Failed(val error: ApiResult.Error) : Sent<Nothing>
    }

    /**
     * Run [call]; on a 401, refresh once and retry.
     *
     * The ONE copy of the refresh policy. deletePortForward and the voucher
     * route used to hand-roll their own, and the copies drifted: one reported
     * a failed retry after a SUCCESSFUL refresh as "Session expired" (A2-038),
     * the other skipped the refresh altogether (A2-027).
     *
     * [sameSession]: retry only in the session the call started in
     * ([refreshInSession]).
     */
    private suspend fun <T> send(sameSession: Boolean = false, call: suspend () -> Response<T>): Sent<T> = try {
        val started = sessionStamp()
        // The token THIS request carries, so a refresh can tell whether another
        // caller already answered our 401 (see refreshToken's single-flight).
        val presented = tokenManager.getAccessToken()
        val response = call()
        if (response.code() != 401) {
            Sent.Answered(response)
        } else {
            when (if (sameSession) refreshInSession(started, presented) else refreshToken(presented)) {
                // The session is demonstrably valid now, so whatever the retry
                // answers is reported with ITS status. Hard-coding a 401 here
                // made checkSession() sign users out of a good session over a
                // transient 5xx on the retry.
                RefreshOutcome.SUCCESS -> Sent.Answered(call())
                // Definitive: the refresh token is dead, so force re-login.
                RefreshOutcome.UNAUTHORIZED -> Sent.Failed(errors.sessionExpired())
                // Transient (429/5xx/timeout/network) or a logout landed
                // mid-flight: keep the session. A non-401 code means
                // checkSession() will NOT sign the user out (finding #7). A
                // server that said when to come back is waited out (MR-1771).
                RefreshOutcome.TRANSIENT ->
                    Sent.Failed(errors.temporarilyUnavailable().copy(retryAfterMs = refreshHoldMs()))
            }
        }
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Sent.Failed(errors.fromException(e))
    }

    /**
     * Execute an API call with automatic 401 token refresh and retry. A 2xx
     * without a body is a failure here; routes that answer 204 use
     * [withAutoRefreshNoBody].
     */
    private suspend fun <T> withAutoRefresh(
        @StringRes fallback: Int,
        context: ErrorContext = ErrorContext.GENERAL,
        call: suspend () -> Response<T>,
    ): ApiResult<T> = when (val sent = send(call = call)) {
        is Sent.Failed -> sent.error
        is Sent.Answered -> {
            val response = sent.response
            if (response.isSuccessful) {
                response.body()?.let { ApiResult.Success(it) } ?: errors.unexpected()
            } else {
                errorFrom(response, context, fallback)
            }
        }
    }

    /**
     * [withAutoRefresh] for `Response<Unit>` routes, where a 204 is the success
     * and the old wrapper counted its null body as an error (A2-038).
     */
    private suspend fun withAutoRefreshNoBody(
        @StringRes fallback: Int,
        call: suspend () -> Response<Unit>,
    ): ApiResult<Unit> = when (val sent = send(call = call)) {
        is Sent.Failed -> sent.error
        is Sent.Answered ->
            if (sent.response.isSuccessful) ApiResult.Success(Unit)
            else errorFrom(sent.response, ErrorContext.GENERAL, fallback)
    }

    /** Map a non-2xx response. `errorBody()` is one-shot, so it is read here and only here. */
    private fun errorFrom(response: Response<*>, context: ErrorContext, @StringRes fallback: Int): ApiResult.Error =
        errorFromBody(response, runCatching { response.errorBody()?.string() }.getOrNull(), context, fallback)

    /** [errorFrom] for a caller that already read the one-shot body. */
    private fun errorFromBody(response: Response<*>, raw: String?, context: ErrorContext, @StringRes fallback: Int): ApiResult.Error {
        val error = errors.fromResponse(response.code(), raw, context, fallback)
        val retryAfter = RetryAfter.forFailure(
            raw,
            runCatching { response.headers()["Retry-After"] }.getOrNull(),
            error.serverCode,
        )
        return if (retryAfter != null) error.copy(retryAfterMs = retryAfter) else error
    }

    /**
     * For the calls that read their own response: whatever they throw becomes a
     * mapped transport error instead of `e.message` on screen. Cancellation is
     * rethrown, never reported as a failure.
     */
    private inline fun <T> guarded(block: () -> ApiResult<T>): ApiResult<T> = try {
        block()
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        errors.fromException(e)
    }

    // ── App updates ──────────────────────────────────────────────

    /**
     * Ask the backend whether a newer app exists and whether this version is
     * still above the support floor. Callers must treat Error as "no update
     * info" — an unreachable update check must never produce UI noise.
     */
    suspend fun checkAppUpdate(): ApiResult<AppUpdateInfo> =
        withAutoRefresh(R.string.error_unexpected) {
            api.checkAppUpdate(app.birdo.vpn.BuildConfig.APP_VERSION)
        }

    // ── Client configuration ─────────────────────────────────────

    /**
     * Fetch the public client configuration from the WEB origin.
     *
     * Not routed through [withAutoRefresh]: the endpoint takes no token, so a
     * 401 here would mean something else entirely and a refresh could not fix
     * it. Errors are returned, never defaulted — the CALLER owns the fallback,
     * and the fallback for the BirdoShield gate is "available". Synthesizing a
     * `dnsFilteringAvailable = false` on a network blip here would hide a
     * working feature on every offline client.
     *
     * A success that carries `features` replaces [cachedPlanGates]; one without
     * it (an older deploy) and every error keep the table already held.
     */
    suspend fun getClientConfig(): ApiResult<ClientConfigResponse> = guarded {
        val response = api.getClientConfig(
            app.birdo.vpn.BuildConfig.WEB_BASE_URL + CLIENT_CONFIG_PATH,
        )
        if (response.isSuccessful) {
            response.body()?.let { config ->
                config.planGates?.let { serverPlanGates = it }
                ApiResult.Success(config)
            } ?: errors.unexpected()
        } else {
            errorFrom(response, ErrorContext.GENERAL, R.string.error_unexpected)
        }
    }

    // ── User ─────────────────────────────────────────────────────

    suspend fun getProfile(): ApiResult<UserProfile> =
        withAutoRefresh(R.string.error_unexpected) { api.getProfile() }

    suspend fun getSubscription(forceRefresh: Boolean = false): ApiResult<SubscriptionStatus> {
        if (!forceRefresh) {
            cachedSubscriptionOrNull()?.let { return ApiResult.Success(it) }
        }
        val result = withAutoRefresh(R.string.error_load_subscription) { api.getSubscription() }
        if (result is ApiResult.Success) {
            cachedSubscription = result.data
            subscriptionCacheTimestamp = System.currentTimeMillis()
        }
        return result
    }

    /**
     * Redeem a voucher code. Returns the parsed RedeemVoucherResponse on
     * 2xx; on 4xx the body is parsed as RedeemVoucherResponse so the
     * `error` slug can drive the UI error string. Anything else (a dead
     * session, a rate limit, a 5xx, no network) is a mapped ApiResult.Error.
     *
     * Through [send], so an access token that expired while the app sat open
     * is refreshed first (A2-027). This used to call the API directly: the
     * 401 had no slug, and a user holding a paid voucher was told "Network
     * error" on every retry until some other screen happened to refresh.
     */
    suspend fun redeemVoucher(code: String): ApiResult<RedeemVoucherResponse> =
        when (val sent = send(sameSession = true) { api.redeemVoucher(RedeemVoucherRequest(code = code)) }) {
            is Sent.Failed -> sent.error
            is Sent.Answered -> {
                val response = sent.response
                if (response.isSuccessful) {
                    response.body()?.let { ApiResult.Success(it) } ?: errors.unexpected()
                } else {
                    val raw = runCatching { response.errorBody()?.string() }.getOrNull()
                    val parsed = raw?.let {
                        runCatching {
                            storeErrorJson.decodeFromString(RedeemVoucherResponse.serializer(), it)
                        }.getOrNull()
                    }
                    if (parsed?.error != null) {
                        ApiResult.Success(parsed.copy(ok = false))
                    } else {
                        errors.fromResponse(response.code(), raw, ErrorContext.GENERAL, R.string.error_voucher_failed)
                    }
                }
            }
        }

    // ── VPN ──────────────────────────────────────────────────────

    /**
     * Fetch the server list, using a short-lived in-memory cache to avoid
     * redundant network calls when navigating back and forth between screens.
     *
     * @param forceRefresh  Bypass the cache (pull-to-refresh).
     */
    suspend fun getServers(forceRefresh: Boolean = false): ApiResult<List<VpnServer>> {
        // Return cached servers if still fresh
        if (!forceRefresh) {
            val cached = cachedServers
            if (cached != null && System.currentTimeMillis() - serverCacheTimestamp < SERVER_CACHE_TTL_MS) {
                return ApiResult.Success(cached)
            }
        }

        val result = withAutoRefresh(R.string.error_load_servers) { api.getServers() }
        if (result is ApiResult.Success) {
            cachedServers = result.data
            serverCacheTimestamp = System.currentTimeMillis()
        }
        return result
    }

    /**
     * MR-2492 (owner decision 2026-11-19): server [id] as the last list this
     * process fetched had it, whatever its age, or null. A server deleted
     * from the fleet is gone from the next /vpn/servers; its country, which
     * keeps a location the user picked inside that country, is only here.
     * Memory only: read it BEFORE a refresh replaces the list.
     */
    fun lastKnownServer(id: String): VpnServer? = cachedServers?.firstOrNull { it.id == id }

    /**
     * Fetch a single-use Play Integrity nonce from the backend. Returns null on
     * any failure (non-fatal — connect then proceeds without an attestation token
     * and the server policy decides what to do).
     */
    suspend fun getAttestationNonce(): String? {
        return try {
            val res = api.attestationNonce()
            if (res.isSuccessful) res.body()?.nonce else null
        } catch (_: Exception) {
            null
        }
    }

    suspend fun connectVpn(
        serverNodeId: String,
        deviceName: String = "Birdo-Android",
        stealthMode: Boolean = false,
        /**
         * ADAPTIVE TRANSPORT: non-null marks this connect as a retry after a
         * failed WireGuard handshake, and asks the server for the stealth
         * transport regardless of plan. See TransportFallbackReason.
         */
        fallbackReason: String? = null,
        quantumProtection: Boolean = false,
        pqClientPublicKey: String? = null,
        integrityToken: String? = null,
        /** BirdoShield (D18): per-device DNS-filtering opt-in — see ConnectRequest.dnsFiltering. */
        dnsFiltering: Boolean = false,
        /**
         * A1-034: the key id of the live session this connect rebuilds in
         * place (ConnectRequest.rebuild/currentKeyId), or null for an ordinary
         * connect.
         */
        rebuildOf: String? = null,
    ): ApiResult<ConnectResponse> {
        // FIX-1-1: Generate X25519 keypair locally — private key never leaves the device.
        // Uses wireguard-android's crypto module which wraps Curve25519.
        val keyPair = com.wireguard.crypto.KeyPair()
        val clientPublicKey = keyPair.publicKey.toBase64()

        // H-11 (honest scope): the CharArray below is zeroed in the finally,
        // but the key ALSO exists as immutable Strings — toBase64() here, the
        // String(privateKeyChars) handed to TokenManager and copied into the
        // returned ConnectResponse — none of which can be scrubbed from the
        // heap. The zeroing shortens exposure of these two buffers only; the
        // session key remains recoverable from a heap dump until GC. A real
        // fix routes byte[] end-to-end into a JNI entry point (design work).
        val privateKeyChars = keyPair.privateKey.toBase64().toCharArray()

        // Zero the Key object's internal byte[] via the raw bytes
        val privateKeyBytes = keyPair.privateKey.bytes
        try {
            val result = withAutoRefresh(R.string.error_connect_failed) {
                api.connect(ConnectRequest(
                    serverNodeId = serverNodeId,
                    deviceName = deviceName,
                    deviceId = deviceInfoProvider.current().deviceId,
                    clientPublicKey = clientPublicKey,
                    stealthMode = stealthMode,
                    fallbackReason = fallbackReason,
                    quantumProtection = quantumProtection,
                    pqClientPublicKey = pqClientPublicKey,
                    // A non-null key proves BirdoPqManager loaded the native
                    // engine and minted the ML-KEM keypair, so this client WILL
                    // decapsulate — tell the server to withhold the PSK from
                    // the response (the HNDL-safe path). BirdoVpnService fails
                    // closed if decapsulation later fails, so this can never
                    // silently downgrade.
                    pqClientCanDecapsulate = pqClientPublicKey != null,
                    integrityToken = integrityToken,
                    dnsFiltering = dnsFiltering,
                    rebuild = rebuildOf != null,
                    currentKeyId = rebuildOf,
                ))
            }
            if (result is ApiResult.Success) {
                val body = result.data
                // A REFUSED connect is a 200 `{success: false, message}` (that is
                // how a full device cap arrives), so it never passes through the
                // error mapper; VpnManager publishes body.message verbatim.
                if (!body.success) {
                    val message = errors.connectRefusal(body.message, body.refusalReason).second
                    return ApiResult.Success(body.copy(message = message))
                }
                // FIX-1-1: the locally generated private key, never the server's.
                // The server no longer returns privateKey when clientPublicKey was sent.
                val localPrivateKey = String(privateKeyChars)
                // The private key is NOT persisted (A1-041): it lives in the
                // returned config for this session only.
                synchronized(keyIdLock) {
                    body.keyId?.let { tokenManager.setLastKeyId(it) }
                }
                // Inject the locally-generated private key into the response so
                // VpnManager and BirdoVpnService can build the WireGuard config.
                // The server intentionally omits privateKey when clientPublicKey was sent.
                return ApiResult.Success(body.copy(privateKey = localPrivateKey))
            }
            return result
        } finally {
            // H-11 FIX: Zero sensitive key material from memory
            privateKeyChars.fill('\u0000')
            privateKeyBytes.fill(0)
        }
    }

    /**
     * Release a WireGuard peer server-side.
     *
     * @param keyId the session to release. VpnManager names the key of the
     *   session it started; null falls back to the stored id (a session from a
     *   previous process).
     */
    suspend fun disconnectVpn(keyId: String? = null): ApiResult<Unit> {
        val target = keyId ?: tokenManager.getLastKeyId()
        var serverResult: ApiResult<Unit> = ApiResult.Success(Unit)
        if (target != null) {
            // Through withAutoRefresh, NOT a bare api.disconnect(): access tokens
            // live one hour, so the ordinary end-of-session disconnect presented
            // an expired token, got a silent 401, and left the WireGuard peer
            // provisioned server-side, consuming a plan connection slot while
            // the UI reported a clean disconnect. That holds for a Disconnect
            // inside a session. A SIGN-OUT no longer comes here: the owner chose
            // "never refresh at sign-out" (2026-11-24, MR-2532), so it releases
            // the peer with [releasePeerForSignOut], once and without a refresh,
            // and the stale-connection sweep frees the slot when it cannot.
            serverResult = withAutoRefreshNoBody(R.string.error_unexpected) { api.disconnect(target) }
        }
        // Local teardown is authoritative, but only for THIS key: clear the
        // stored id whether or not the server call succeeded (the server reaps
        // orphaned peers on missed heartbeats) — unless a newer connect stored
        // its own id while the DELETE was in flight. Clearing that one stopped
        // the new session's heartbeats and got its live peer reaped (A1-005).
        synchronized(keyIdLock) {
            if (target == null || tokenManager.getLastKeyId() == target) {
                tokenManager.clearLastKeyId()
            }
        }
        return serverResult
    }

    /**
     * MR-2532, owner decision 2026-11-24 ("never refresh at sign-out"): the
     * sign-out's peer release. ONE DELETE with the access token as it is, and
     * no refresh on its 401. With an access token that is already unusable
     * (expired, or none) nothing is sent: the server's stale-connection sweep
     * frees the slot in about 5-10 minutes, which the owner accepted. A
     * refresh here could replay a token a lost refresh already consumed, which
     * the server reads as theft and answers by revoking every session and
     * every WireGuard peer of the account. The stored key id goes as in
     * [disconnectVpn].
     */
    suspend fun releasePeerForSignOut(keyId: String?) {
        val target = keyId ?: tokenManager.getLastKeyId()
        if (target != null && tokenManager.hasUsableAccessToken()) {
            try {
                api.disconnect(target)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // Best effort: the sweep frees the slot.
            }
        }
        synchronized(keyIdLock) {
            if (target == null || tokenManager.getLastKeyId() == target) {
                tokenManager.clearLastKeyId()
            }
        }
    }

    /**
     * A1-034: a live rebuild that kept the old session puts its key id back,
     * so a later process's teardown names the peer that is actually up.
     */
    fun rememberKeyId(keyId: String) {
        synchronized(keyIdLock) { tokenManager.setLastKeyId(keyId) }
    }

    /**
     * FIX-2-10: Send heartbeat to backend to report connection health.
     * P1-9: Returns HeartbeatResponse so callers can act on valid/serverOnline.
     *
     * @param aroundTunnel send it around the tunnel whatever the session's
     *   state ([AroundTunnel]): the dead-tunnel probe (REVIEW-AND2-001).
     */
    suspend fun sendHeartbeat(keyId: String? = null, aroundTunnel: Boolean = false): ApiResult<HeartbeatResponse> {
        val target = keyId ?: tokenManager.getLastKeyId()
            // A user-facing sentence like every other error here (REVIEW-AND-021);
            // callers branch on the code.
            ?: return errors.unexpected().copy(code = CODE_NO_ACTIVE_KEY)
        return withAutoRefresh(R.string.error_unexpected) {
            api.heartbeat(target, AroundTunnel.takeIf { aroundTunnel })
        }
    }

    // ── Multi-Hop (Double VPN) ───────────────────────────────────

    suspend fun connectMultiHop(
        entryNodeId: String,
        exitNodeId: String,
        deviceName: String = "Birdo-Android",
        stealthMode: Boolean = false,
        /**
         * ADAPTIVE TRANSPORT — same contract as [connectVpn]'s fallbackReason:
         * non-null marks this connect as a RETRY after plain WireGuard failed
         * to handshake, asking for the stealth transport. The wire model
         * (MultiHopConnectRequest.fallbackReason) and the backend schema both
         * already accept the field on the multi-hop route.
         */
        fallbackReason: String? = null,
        quantumProtection: Boolean = false,
        pqClientPublicKey: String? = null,
        integrityToken: String? = null,
        /** BirdoShield (D18) — the twin of [connectVpn]'s dnsFiltering; both dial paths carry it. */
        dnsFiltering: Boolean = false,
        /** A1-034 — the twin of [connectVpn]'s rebuildOf. */
        rebuildOf: String? = null,
    ): ApiResult<MultiHopConnectResponse> {
        val keyPair = com.wireguard.crypto.KeyPair()
        val clientPublicKey = keyPair.publicKey.toBase64()
        // Same honest-scope caveat as connectVpn's H-11 note: the zeroing below
        // covers these two buffers only; immutable String copies of the key
        // survive until GC.
        val privateKeyChars = keyPair.privateKey.toBase64().toCharArray()
        val privateKeyBytes = keyPair.privateKey.bytes
        try {
            val result = withAutoRefresh(R.string.error_connect_failed) {
                api.connectMultiHop(MultiHopConnectRequest(
                    entryNodeId = entryNodeId,
                    exitNodeId = exitNodeId,
                    deviceName = deviceName,
                    deviceId = deviceInfoProvider.current().deviceId,
                    clientPublicKey = clientPublicKey,
                    stealthMode = stealthMode,
                    fallbackReason = fallbackReason,
                    quantumProtection = quantumProtection,
                    pqClientPublicKey = pqClientPublicKey,
                    // Same HNDL opt-in as the single-hop site — the twin pair
                    // must always change together. See ConnectRequest above.
                    pqClientCanDecapsulate = pqClientPublicKey != null,
                    integrityToken = integrityToken,
                    dnsFiltering = dnsFiltering,
                    rebuild = rebuildOf != null,
                    currentKeyId = rebuildOf,
                ))
            }
            if (result is ApiResult.Success) {
                val body = result.data
                // Same 200-refusal shape as connectVpn.
                if (!body.success) {
                    val message = errors.connectRefusal(body.message, body.refusalReason).second
                    return ApiResult.Success(body.copy(message = message))
                }
                val localPrivateKey = String(privateKeyChars)
                // The private key is NOT persisted (A1-041): it lives in the
                // returned config for this session only.
                synchronized(keyIdLock) {
                    body.keyId?.let { tokenManager.setLastKeyId(it) }
                }
                return ApiResult.Success(body.copy(privateKey = localPrivateKey))
            }
            return result
        } finally {
            privateKeyChars.fill('\u0000')
            privateKeyBytes.fill(0)
        }
    }

    // ── Port Forwarding ──────────────────────────────────────────

    suspend fun getPortForwards(): ApiResult<List<PortForward>> =
        withAutoRefresh(R.string.error_load_port_forwards) { api.getPortForwards() }

    suspend fun createPortForward(internalPort: Int, protocol: String = "tcp"): ApiResult<CreatePortForwardResponse> =
        withAutoRefresh(R.string.error_create_port_forward) {
            api.createPortForward(CreatePortForwardRequest(internalPort, protocol))
        }

    suspend fun deletePortForward(id: String): ApiResult<Unit> =
        withAutoRefreshNoBody(R.string.error_delete_port_forward) { api.deletePortForward(id) }

    // ── MR-1707: replace the anonymous account number ────────────
    //
    // Neither call goes through [withAutoRefresh]: a 401 here is usually the
    // handler's verdict on the proof (`rotation_proof_invalid`), and refreshing
    // for it spends a single-use refresh token on a healthy session. Only a
    // bare 401 refreshes, once (see [sendRotationCall]). Neither number is
    // ever logged or kept here.

    suspend fun rotateNumberPrepare(
        currentNumber: String,
        password: String?,
        twoFactorCode: String?,
    ): RotationResult<RotatePrepareResponse> {
        val body = RotatePrepareRequest(currentNumber, password?.takeIf { it.isNotEmpty() }, twoFactorCode?.takeIf { it.isNotEmpty() })
        val started = sessionStamp()
        return sendRotationCall(tokenManager.getAccessToken(), { refreshInSession(started, it) }) { api.rotateNumberPrepare(body) }
    }

    /** On success the response's fresh tokens are stored here, like a sign-in's. */
    suspend fun rotateNumberConfirm(newNumber: String): RotationResult<Unit> {
        val device = deviceInfoProvider.current()
        val body = RotateConfirmRequest(
            newNumber = newNumber,
            deviceId = device.deviceId,
            deviceName = device.deviceName,
            deviceType = device.deviceType,
            platform = device.platform,
            platformVersion = device.platformVersion,
            appVersion = device.appVersion,
        )
        val started = sessionStamp()
        return when (val r = sendRotationCall(tokenManager.getAccessToken(), { refreshInSession(started, it) }) { api.rotateNumberConfirm(body) }) {
            is RotationResult.Refused -> r
            is RotationResult.Ok -> {
                val tokens = r.data.tokens
                if (!r.data.ok || tokens == null || tokens.accessToken.isBlank()) {
                    // A 200 with nothing usable in it: report it as an unanswered call so
                    // the flow keeps the number and the user can retry.
                    RotationResult.Refused(RotationFailure.NETWORK)
                } else {
                    storeSignInTokens(tokens.accessToken, tokens.refreshToken, onlyIn = started)
                    RotationResult.Ok(Unit)
                }
            }
        }
    }

    // ── Google Play store rail ───────────────────────────────────
    //
    // SUBSCRIPTIONS ONLY, by owner decision: vouchers and one-time purchases
    // stay on the web. See app/src/main/java/app/birdo/vpn/billing/ for the
    // rest of the rail and GoogleStoreContract.kt for the assumed wire shapes.

    /**
     * Ask the server to mint the obfuscatedAccountId for the next purchase.
     *
     * A 401 here really is a session problem — this endpoint has no coded 401 —
     * so the ordinary auto-refresh wrapper is correct.
     */
    suspend fun mintGooglePurchaseIntent(): ApiResult<GooglePurchaseIntentResponse> =
        withAutoRefresh(R.string.error_unexpected) { api.mintGooglePurchaseIntent() }

    /**
     * Present a Play purchase token for server-side verification.
     *
     * NOT routed through [withAutoRefresh], and that is the whole point of this
     * method existing. `POST payments/store/google/link` answers **401** in two
     * completely different situations:
     *
     *   * WITHOUT `details.code` — the JwtAuthGuard rejected the bearer token.
     *     A genuine session problem; refresh and retry once.
     *   * WITH `details.code = GOOGLE_PLAY_PURCHASE_NOT_FOUND` — the session is
     *     fine and Google says the purchase token is not (yet) a purchase.
     *
     * `withAutoRefresh` cannot tell them apart, so it would spend a single-use
     * refresh token on a perfectly healthy session. Refresh rotation treats a
     * replayed token as THEFT and revokes the family, so that mistake does not
     * end in a harmless extra request — it ends in the user being signed out.
     * The coded 401 is therefore never allowed to reach the refresh path.
     *
     * [origin] goes on the wire as `origin` (F-967-02); see [postGoogleLink]
     * for a server that predates the field.
     */
    suspend fun linkGooglePurchase(purchaseToken: String, origin: StoreLinkOrigin): StoreLinkOutcome {
        val body = GooglePlayLinkRequest(purchaseToken = purchaseToken, origin = origin.wire)
        return try {
            val started = sessionStamp()
            val presented = tokenManager.getAccessToken()
            val (first, parsed) = postGoogleLink(body)
            if (first.isSuccessful) {
                first.body()?.let { return StoreLinkOutcome.Accepted(it) }
                    ?: return refusal(StoreLinkRefusal.TRANSIENT, null)
            }

            // ONLY an UNCODED 401 is a session problem. See the doc comment.
            if (first.code() == 401 && parsed.code == null) {
                return when (refreshInSession(started, presented)) {
                    RefreshOutcome.SUCCESS -> {
                        val (retry, retryParsed) = postGoogleLink(body)
                        if (retry.isSuccessful) {
                            retry.body()?.let { StoreLinkOutcome.Accepted(it) }
                                ?: refusal(StoreLinkRefusal.TRANSIENT, null)
                        } else {
                            refusal(
                                StoreLinkRefusal.classify(retry.code(), retryParsed.code),
                                retryParsed.message,
                            )
                        }
                    }
                    RefreshOutcome.UNAUTHORIZED -> refusal(StoreLinkRefusal.NEEDS_SIGN_IN, null)
                    RefreshOutcome.TRANSIENT -> refusal(StoreLinkRefusal.TRANSIENT, null)
                }
            }

            refusal(StoreLinkRefusal.classify(first.code(), parsed.code), parsed.message)
        } catch (e: Exception) {
            // Transport failure: no status, no code. The purchase is still real.
            refusal(StoreLinkRefusal.TRANSIENT, null)
        }
    }

    /**
     * One POST of [body], with its error envelope parsed here because
     * `errorBody()` can be read only once.
     *
     * A server that predates `origin` refuses the field with an UNCODED 400:
     * its ValidationPipe runs forbidNonWhitelisted. That answer is re-sent once
     * without the field, which is byte for byte the old request, so this build
     * does not depend on the web deploy landing first. Bounded: the re-sent
     * body has no origin. A CODED 400 is the server's decision and is returned.
     * Guards run before pipes there, so an expired session still shows up as
     * the uncoded 401 first, and the refreshed retry comes back through here.
     */
    private suspend fun postGoogleLink(
        body: GooglePlayLinkRequest,
    ): Pair<Response<GooglePlayLinkResponse>, ParsedStoreError> {
        val response = api.linkGooglePurchase(body)
        if (response.isSuccessful) return response to ParsedStoreError(null, null)
        val parsed = parseStoreError(response)
        if (response.code() == 400 && parsed.code == null && body.origin != null) {
            return postGoogleLink(body.copy(origin = null))
        }
        return response to parsed
    }

    /**
     * Prefer the SERVER'S words when it wrote any — the account-sharing and
     * product-unmapped strings were written for exactly these cases and name
     * the way out, including the support transfer. Fall back to our own copy
     * when it did not, or when the body is not something we would show a user.
     */
    private fun refusal(kind: StoreLinkRefusal, serverMessage: String?): StoreLinkOutcome.Refused {
        return StoreLinkOutcome.Refused(kind, errors.storeRefusal(kind, serverMessage))
    }

    /**
     * Parse the GlobalExceptionFilter envelope far enough to classify.
     *
     * `errorBody()` is a one-shot stream, so it is read exactly once here. An
     * unparseable body yields nulls, which classify() then resolves from the
     * HTTP status alone.
     */
    private fun parseStoreError(response: Response<*>): ParsedStoreError {
        val raw = runCatching { response.errorBody()?.string() }.getOrNull()
            ?: return ParsedStoreError(null, null)
        val envelope = runCatching {
            storeErrorJson.decodeFromString(StoreErrorEnvelope.serializer(), raw)
        }.getOrNull() ?: return ParsedStoreError(null, null)
        return ParsedStoreError(envelope.details?.code, envelope.message)
    }

    private data class ParsedStoreError(val code: String?, val message: String?)

    /** Lenient parser for server error bodies (store and voucher endpoints). */
    private val storeErrorJson = kotlinx.serialization.json.Json {
        ignoreUnknownKeys = true
        coerceInputValues = true
    }
}
