package app.birdo.vpn.data.api

import app.birdo.vpn.billing.GooglePlayLinkRequest
import app.birdo.vpn.billing.GooglePlayLinkResponse
import app.birdo.vpn.billing.GooglePurchaseIntentResponse
import app.birdo.vpn.billing.GoogleStoreRoutes
import app.birdo.vpn.data.model.*
import app.birdo.vpn.data.network.AroundTunnel
import retrofit2.Response
import retrofit2.http.*

/**
 * Birdo VPN backend REST API.
 * Base URL: https://api.birdo.app (set via BuildConfig.API_BASE_URL).
 */
interface BirdoApi {

    // ── Auth ─────────────────────────────────────────────────────

    @POST("auth/login/desktop")
    suspend fun login(
        @Body request: LoginRequest,
    ): Response<LoginResponse>

    /** FIX C-2: 2FA verification endpoint */
    @POST("auth/2fa/verify")
    suspend fun verifyTwoFactor(
        @Body request: TwoFactorVerifyRequest,
    ): Response<TwoFactorVerifyResponse>

    @POST("auth/refresh")
    suspend fun refreshToken(
        @Body request: RefreshRequest,
    ): Response<RefreshResponse>

    @POST("auth/login/anonymous")
    suspend fun loginAnonymous(
        @Body request: AnonymousLoginRequest,
    ): Response<AnonymousLoginResponse>

    /**
     * Create a NEW anonymous account in-app (server mints the 24-digit ID) and
     * return tokens. Body is device context only. X-Desktop-Client is added
     * globally by AuthInterceptor.
     */
    @POST("auth/register/anonymous")
    suspend fun registerAnonymous(
        @Body request: AnonymousRegisterRequest,
    ): Response<AnonymousLoginResponse>

    /** MR-1707 phase 1: step-up, then the NEW number (shown once). Changes nothing yet. */
    @POST("auth/anonymous/rotate-number/prepare")
    suspend fun rotateNumberPrepare(
        @Body request: app.birdo.vpn.data.repository.RotatePrepareRequest,
    ): Response<app.birdo.vpn.data.repository.RotatePrepareResponse>

    /** MR-1707 phase 2: the re-typed new number commits it and returns this device's fresh tokens. */
    @POST("auth/anonymous/rotate-number/confirm")
    suspend fun rotateNumberConfirm(
        @Body request: app.birdo.vpn.data.repository.RotateConfirmRequest,
    ): Response<app.birdo.vpn.data.repository.RotateConfirmResponse>

    /**
     * A sign-up proof-of-work challenge for this network (MR-2152; birdo-web
     * docs/SIGNUP-PROOF-OF-WORK.md). Public. Any failure (429, 503, offline) is
     * answered by signing up without a proof: the server then decides.
     */
    @POST("auth/pow/challenge")
    suspend fun powChallenge(
        @Body request: PowChallengeRequest,
    ): Response<PowChallengeResponse>

    /**
     * Native SSO handoff exchange. Swaps the web broker's single-use PKCE-bound
     * code (delivered to the app via the birdo://auth redirect) for tokens. The
     * X-Desktop-Client header is added globally by AuthInterceptor. Response is
     * the same shape as password login (LoginResponse).
     */
    @POST("auth/native/exchange")
    suspend fun exchangeNativeOAuth(
        @Body request: NativeOAuthExchangeRequest,
    ): Response<LoginResponse>

    @POST("auth/logout")
    suspend fun logout(): Response<Unit>

    /**
     * MR-2532: the same route, signed out with the REFRESH token, in the body
     * as /auth/refresh takes it. For a sign-out with no usable access token or
     * with a refresh held or owed: the server ends that token's session and
     * the device's older sign-ins, and issues nothing, so a sign-out never has
     * to refresh first. Until web #960 D1 is fixed it can also end a later
     * sign-in that shares `signedInAt` (native SSO), so the late-rotation
     * revoke sends nothing while a session is stored. Never with a bearer
     * ([NO_BEARER_HEADER], review of #666 M1): the stored access token at send
     * time may be a newer session's, which the server would end instead.
     */
    @Headers("$NO_BEARER_HEADER: 1")
    @POST("auth/logout")
    suspend fun logoutWithRefreshToken(
        @Body request: RefreshRequest,
    ): Response<Unit>

    // ── GDPR ─────────────────────────────────────────────────────

    /**
     * GDPR Art. 17: Right to Erasure. Requires password re-confirmation.
     *
     * The backend route is `@Controller('api/v1/gdpr')` + `@Delete('delete')`,
     * and api.birdo.app proxies paths to Nest unchanged — so the `api/` here is
     * real and is NOT a double prefix, even though every other route in this
     * file is unprefixed. This path used to be `v1/gdpr/delete`, which the
     * backend does not serve: every in-app deletion on Android failed (audit
     * 2026-09-29, P0-6 / C-2). iOS has always sent `/api/v1/gdpr/delete`.
     * Pinned by GdprRouteContractTest.
     *
     * @param aroundTunnel always [AroundTunnel] (REVIEW-AND2-002): the server
     *   revokes every peer of the account, this device's included, before it
     *   answers, so through the tunnel its success reply would never arrive.
     */
    @HTTP(method = "DELETE", path = GDPR_DELETE_PATH, hasBody = true)
    suspend fun deleteAccount(
        @Body request: DeleteAccountRequest,
        @Tag aroundTunnel: AroundTunnel,
    ): Response<DeleteAccountResponse>

    /**
     * What a deletion will and will not stop: the App Store / Google Play
     * subscriptions that keep billing, and whether a web subscription is
     * cancelled. Same controller, prefix and auth as [deleteAccount]; read-only
     * (GET passes CsrfGuard). Called when the deletion dialog opens so it can
     * name the stores before the user confirms (second-pass #9). Pinned by
     * GdprRouteContractTest.
     */
    @GET(GDPR_DELETE_PREFLIGHT_PATH)
    suspend fun deletionPreflight(): Response<DeletionPreflightResponse>

    /**
     * MR-179: e-mail the one-time deletion code to an SSO account whose step-up
     * is that code. No body. 400 `email_code_not_used` for any other account,
     * 429 `too_many_attempts` past 3 sends an hour, 503 `email_code_not_sent`.
     * Pinned by GdprRouteContractTest.
     */
    @POST(GDPR_DELETE_CODE_PATH)
    suspend fun sendDeletionCode(): Response<DeletionCodeResponse>

    /**
     * MR-179 hold fallback: the account's held sensitive changes (birdo-web
     * step-up.controller.ts, `@Controller('auth')`, unprefixed like every
     * other auth route). An `account_delete` entry is a deletion on hold.
     */
    @GET(PENDING_CHANGES_PATH)
    suspend fun pendingChanges(): Response<PendingChangesResponse>

    /**
     * Cancel a held change from this session: 200 `{ success, cancelled }`,
     * 404 `pending_change_not_found` when it is already gone. No body.
     */
    @POST("$PENDING_CHANGES_PATH/{id}/cancel")
    suspend fun cancelPendingChange(@Path("id") id: String): Response<CancelPendingChangeResponse>

    // ── App updates ──────────────────────────────────────────────

    /**
     * Server-driven update policy: latest published release + the owner-set
     * support floor. Public endpoint (no auth), safe to poll at launch.
     */
    @GET("updates/android/{version}")
    suspend fun checkAppUpdate(@Path("version") version: String): Response<AppUpdateInfo>

    // ── Client configuration ─────────────────────────────────────

    /**
     * Public client configuration — cert pins, per-plan features, consent copy
     * and the BirdoShield fleet gate (`dnsFilteringAvailable`).
     *
     * Takes an absolute [Url] because this endpoint is NOT on the Retrofit base
     * URL: it is served by the Next.js WEB app (birdo.app), while the base URL
     * is the NestJS backend (api.birdo.app), which has no `/api` prefix at all.
     * The caller passes `BuildConfig.WEB_BASE_URL + "/api/client-config"` — see
     * BirdoRepository.getClientConfig.
     *
     * Unauthenticated: the payload is identical for every user, and
     * AuthInterceptor deliberately withholds the bearer token from non-API
     * hosts. Safe to call before sign-in and cheap to repeat (ETag + CDN).
     */
    @GET
    suspend fun getClientConfig(@Url url: String): Response<ClientConfigResponse>

    // ── User ─────────────────────────────────────────────────────

    @GET("auth/me")
    suspend fun getProfile(): Response<UserProfile>

    /**
     * FIX-MOBILE-COMPAT: Backend has no /users/subscription. The canonical
     * subscription/plan endpoint is GET /vpn/stats which returns
     * { plan, status, activeConnections, maxConnections, bandwidthLimitGb,
     *   hasPremiumServers, subscriptionEndsAt } — see VpnQueryService.getUsageStats.
     */
    @GET("vpn/stats")
    suspend fun getSubscription(): Response<SubscriptionStatus>

    /**
     * Redeem a voucher code (BIRD-XXXX-XXXX-XXXX). Vouchers extend the
     * caller's subscription `currentPeriodEnd` by 30 or 90 days. Backend
     * route: POST /vouchers/redeem (NestJS — see backend/src/vouchers).
     * Errors arrive as non-2xx with a JSON body matching RedeemVoucherResponse
     * (the `error` slug indicates which user-facing message to show).
     */
    @POST("vouchers/redeem")
    suspend fun redeemVoucher(
        @Body request: RedeemVoucherRequest,
    ): Response<RedeemVoucherResponse>

    // ── VPN ──────────────────────────────────────────────────────

    @GET("vpn/servers")
    suspend fun getServers(): Response<List<VpnServer>>

    /** Single-use Play Integrity nonce to bind the attestation token to (anti-replay). */
    @GET("vpn/attestation/nonce")
    suspend fun attestationNonce(): Response<AttestationNonceResponse>

    @POST("vpn/connect")
    suspend fun connect(
        @Body request: ConnectRequest,
    ): Response<ConnectResponse>

    @DELETE("vpn/connections/{keyId}")
    suspend fun disconnect(
        @Path("keyId") keyId: String,
    ): Response<Unit>

    /**
     * @param aroundTunnel [AroundTunnel] for the one beat that asks why a dead
     *   tunnel died (REVIEW-AND2-001); null lets ApiRoutePolicy choose.
     */
    @POST("vpn/heartbeat/{keyId}")
    suspend fun heartbeat(
        @Path("keyId") keyId: String,
        @Tag aroundTunnel: AroundTunnel?,
    ): Response<HeartbeatResponse>

    // ── Multi-Hop (Double VPN) ───────────────────────────────────

    @POST("vpn/multi-hop/connect")
    suspend fun connectMultiHop(
        @Body request: MultiHopConnectRequest,
    ): Response<MultiHopConnectResponse>

    // ── Port Forwarding ──────────────────────────────────────────

    @GET("vpn/port-forwards")
    suspend fun getPortForwards(): Response<List<PortForward>>

    @POST("vpn/port-forwards")
    suspend fun createPortForward(
        @Body request: CreatePortForwardRequest,
    ): Response<CreatePortForwardResponse>

    @DELETE("vpn/port-forwards/{id}")
    suspend fun deletePortForward(
        @Path("id") id: String,
    ): Response<Unit>

    // ── Google Play store rail ───────────────────────────────────
    //
    // SUBSCRIPTIONS ONLY. Vouchers and one-time purchases stay on the web by
    // owner decision, so there is deliberately no consumable/one-time endpoint
    // here and none is planned.
    //
    // The route strings live in GoogleStoreRoutes so a server-side rename is a
    // one-file change; see GoogleStoreContract.kt for the request/response
    // shapes this client assumes and where they were read from.

    /**
     * Mint the obfuscatedAccountId that binds the next purchase to this Birdo
     * account. Called BEFORE launchBillingFlow, never after: a purchase made
     * without it cannot be attributed to an anonymous account at all.
     */
    @POST(GoogleStoreRoutes.PURCHASE_TOKEN)
    suspend fun mintGooglePurchaseIntent(): Response<GooglePurchaseIntentResponse>

    /**
     * Present a Play purchaseToken for verification. The body carries no plan,
     * no price and no expiry, because nothing this client says about what it
     * bought is an input to what it gets — the server asks Google.
     */
    @POST(GoogleStoreRoutes.LINK)
    suspend fun linkGooglePurchase(
        @Body request: GooglePlayLinkRequest,
    ): Response<GooglePlayLinkResponse>

    companion object {
        /** Erasure route, relative to https://api.birdo.app. See [deleteAccount]. */
        const val GDPR_DELETE_PATH = "api/v1/gdpr/delete"

        /** Deletion preflight, relative to https://api.birdo.app. See [deletionPreflight]. */
        const val GDPR_DELETE_PREFLIGHT_PATH = "api/v1/gdpr/delete/preflight"

        /** Deletion e-mail code, relative to https://api.birdo.app. See [sendDeletionCode]. */
        const val GDPR_DELETE_CODE_PATH = "api/v1/gdpr/delete/code"

        /** Held sensitive changes, relative to https://api.birdo.app. See [pendingChanges]. */
        const val PENDING_CHANGES_PATH = "auth/pending-changes"
    }
}
