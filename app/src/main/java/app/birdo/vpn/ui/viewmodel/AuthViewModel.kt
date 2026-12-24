package app.birdo.vpn.ui.viewmodel

import android.content.Context
import android.net.Uri
import androidx.core.net.toUri
import app.birdo.vpn.data.auth.openSsoBroker
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.birdo.vpn.BuildConfig
import app.birdo.vpn.R
import app.birdo.vpn.data.auth.OAuthStateStore
import app.birdo.vpn.data.auth.TokenManager
import app.birdo.vpn.data.preferences.AppPreferences
import app.birdo.vpn.data.repository.FailureReason
import app.birdo.vpn.data.model.DeletionPreflightResponse
import app.birdo.vpn.data.model.StoreSubscriptionStillBilling
import app.birdo.vpn.data.model.UserProfile
import app.birdo.vpn.shared.model.LoginResult
import app.birdo.vpn.utils.PkceGenerator
import app.birdo.vpn.utils.is2faCodeComplete
import app.birdo.vpn.data.repository.ApiResult
import app.birdo.vpn.data.repository.BirdoRepository
import app.birdo.vpn.data.repository.HoldOrigin
import app.birdo.vpn.data.repository.PendingDeletion
import app.birdo.vpn.data.repository.StringLookup
import app.birdo.vpn.utils.InputValidator
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.time.Instant
import javax.inject.Inject

/** The field of the deletion dialog an error is about (REVIEW-AND2-008). */
enum class DeleteAccountField { PASSWORD, CODE, ACCOUNT_NUMBER, EMAIL_CODE }

/** MR-179: an anonymous account number is 24 digits; the e-mailed deletion code is 6. */
internal const val ACCOUNT_NUMBER_LENGTH = 24
internal const val EMAIL_CODE_LENGTH = 6

/** MR-2378: how the sign-out confirmation's "Cancel deletion" ended. */
enum class HoldCancelNote { CANCELLED, ALREADY_GONE }

data class AuthUiState(
    val isLoading: Boolean = false,
    /** A proof-of-work is running (sign-up MR-2152; sign-in during a spike A-M78): the screen says "checking this device". */
    val isCheckingDevice: Boolean = false,
    val isLoggedIn: Boolean = false,
    val error: String? = null,
    val user: UserProfile? = null,
    /** FIX C-2: 2FA challenge state */
    val requiresTwoFactor: Boolean = false,
    val challengeToken: String? = null,
    /** Account deletion state */
    val isDeletingAccount: Boolean = false,
    val deleteAccountError: String? = null,
    /**
     * The field [deleteAccountError] is about, so the dialog outlines that one:
     * the server checks the password before the code, so after the 2FA prompt
     * a wrong password used to be drawn on the code field — and so were a rate
     * limit and an offline error, which are about neither (null).
     */
    val deleteErrorField: DeleteAccountField? = null,
    /**
     * The server asked for this account's 2FA code before it deletes it
     * (403 `two_factor_required`, ACCOUNT-API-2026-10-01 item 85). The dialog
     * stays open and asks for it; cleared when the dialog closes.
     */
    val deleteRequiresTwoFactor: Boolean = false,
    /**
     * MR-179: the server asks an anonymous account for its 24-digit number
     * before it deletes it (the deletion preflight's `account_number`, or a 403
     * `account_number_required` / `account_number_invalid`).
     */
    val deleteRequiresAccountNumber: Boolean = false,
    /**
     * MR-179: the server asks an SSO account for the code it e-mails (the
     * preflight's `email_code`, or a 403 `email_code_required` /
     * `email_code_invalid`). The user taps "Send code" first.
     */
    val deleteRequiresEmailCode: Boolean = false,
    /**
     * MR-179: the server refuses a deletion without the step-up (the preflight's
     * `enforced`, or a `*_required` refusal). Until then the number / code is
     * OPTIONAL, so a user whose code e-mail fails can still delete, as before.
     */
    val deleteStepUpEnforced: Boolean = false,
    /** MR-179: a code was e-mailed; the masked address it went to, possibly blank. */
    val deleteEmailCodeSentTo: String? = null,
    val deleteEmailCodeSent: Boolean = false,
    val isSendingDeleteCode: Boolean = false,
    /**
     * MR-179 hold fallback (birdo-web #883): the account's deletion on hold,
     * from the hold request's 202 / 409 or from `GET auth/pending-changes`
     * (read when Profile opens and when the app resumes). The account is NOT
     * deleted: Profile shows when it will be, with Cancel. Null for none.
     */
    val pendingDeletion: PendingDeletion? = null,
    /**
     * The id of the hold THIS session filed (TokenManager keeps it across a
     * cold start), or null. See [pendingDeletionFiledHere].
     */
    val deletionHoldFiledHereId: String? = null,
    val isCancellingPendingDeletion: Boolean = false,
    /** A cancel that failed, shown on the banner. Never a deletion error. */
    val pendingDeletionError: String? = null,
    /**
     * MR-2378: the last pending-changes read failed or ran past its cap, and
     * no hold is known. The sign-out confirmation then makes no promise
     * either way about a deletion that may be scheduled.
     */
    val pendingDeletionUnknown: Boolean = false,
    /**
     * MR-2378: a sign-out had to cancel this session's own hold first and the
     * cancel failed, so the user is still signed in. The confirmation shows
     * this with Retry and "Sign out anyway". Null otherwise.
     */
    val signOutHoldCancelError: String? = null,
    /** MR-2378: the hold is being read for the sign-out confirmation (at most 3 s): it says "Checking…". */
    val isCheckingBeforeSignOut: Boolean = false,
    /**
     * MR-2378 (iOS #624): what the confirmation's own "Cancel deletion" did,
     * shown under it until the confirmation closes. Null for nothing.
     */
    val holdCancelNote: HoldCancelNote? = null,
    /**
     * MR-2378: bumped when a sign-out stopped after its cancel-first went
     * through but the list read after it did not answer "nothing waits": the
     * confirmation stays, showing what is known now, and nobody is signed out.
     * Since MR-2398 no screen reads it (the dialog follows [isSigningOut], which
     * drops in the same step); it stays as the signal the hold tests read.
     */
    val signOutReconsidered: Int = 0,
    /**
     * MR-2378: a sign-out has started: its cancel-first, the read after it,
     * or the sign-out itself. A second tap is ignored meanwhile, and the
     * confirmation cannot be dismissed (iOS #624). Cleared when the
     * cancel-first failed or the read after it stopped the sign-out.
     */
    val isSigningOut: Boolean = false,
    /**
     * MR-2378: a pending-changes read has answered in this session, so "no
     * hold" is known rather than assumed. The deletion dialog's hold step
     * says "signing out cancels the deletion" only then.
     */
    val pendingDeletionListAnswered: Boolean = false,
    /**
     * One-shot: a hold request was just answered with a hold. The deletion
     * dialog closes; Profile's banner says when. Acknowledged by
     * [AuthViewModel.onDeletionHoldShown].
     */
    val deletionHoldFiled: Boolean = false,
    /**
     * A deletion just succeeded. The graph confirms it once on the Login
     * screen (A2-029): an irreversible erasure that ends in a silent jump to
     * Login reads as a sign-out or a crash.
     */
    val accountDeleted: Boolean = false,
    /**
     * App Store / Google Play subscriptions the server reports as still billing
     * after the account was deleted. Non-empty means the user must be told to
     * cancel them in the store: deleting a Birdo account cannot (audit
     * 2026-09-29, A-8 / C-9). Empty when the backend does not send the field.
     */
    val storeSubscriptionsStillBilling: List<StoreSubscriptionStillBilling> = emptyList(),
    /**
     * The deletion preflight, fetched when the deletion dialog opens so it can
     * name the store subscriptions that will keep billing BEFORE the user
     * confirms (second-pass #9). Null while loading, and when the request
     * failed: the dialog then shows its static store warning, and deletion is
     * never blocked on it.
     */
    val deletionPreflight: DeletionPreflightResponse? = null,
    /**
     * A just-minted 24-digit anonymous ID the user has NOT yet confirmed saving.
     * Non-null means sign-in is deliberately parked: `isLoggedIn` stays false so
     * the nav graph holds on Login and shows the save-your-ID dialog. See
     * [AuthViewModel.registerAnonymous].
     */
    val pendingAnonymousId: String? = null,
    /**
     * The session ENDED on its own — a 401 the refresh could not fix — as
     * opposed to the user signing out. The nav graph hands it to the VPN
     * (A2-004: the Login screen used to appear with the tunnel still up and
     * nothing on it to say so or to stop it), and [error] carries the
     * sentence Login shows.
     */
    val sessionExpired: Boolean = false,
) {
    /**
     * The hold on screen was filed by this session, so signing out cancels it
     * (the server voids a hold when the session that filed it ends). A hold
     * filed on the website or by another device survives a sign-out here,
     * and the sign-out confirmation must not say otherwise.
     */
    val pendingDeletionFiledHere: Boolean
        get() = pendingDeletion != null && pendingDeletion.id == deletionHoldFiledHereId

    /**
     * Leaves out [pendingAnonymousId] (an account's only credential) and
     * [challengeToken] (a live 2FA challenge), and every message, which can
     * quote what the user typed; [user] redacts itself. Nothing prints this
     * state today, and a log line or a crash breadcrumb added later must not
     * be what changes that (REVIEW-AND2-010).
     */
    override fun toString(): String = listOf(
        "isLoading=$isLoading",
        "isLoggedIn=$isLoggedIn",
        "user=$user",
        "requiresTwoFactor=$requiresTwoFactor",
        "isDeletingAccount=$isDeletingAccount",
        "deleteRequiresTwoFactor=$deleteRequiresTwoFactor",
        "deleteRequiresAccountNumber=$deleteRequiresAccountNumber",
        "deleteRequiresEmailCode=$deleteRequiresEmailCode",
        "pendingDeletion=${pendingDeletion != null}",
        "accountDeleted=$accountDeleted",
        "pendingAnonymousId=${if (pendingAnonymousId != null) "[REDACTED]" else "null"}",
        "sessionExpired=$sessionExpired",
    ).joinToString(separator = ", ", prefix = "AuthUiState(", postfix = ")")
}

@HiltViewModel
class AuthViewModel @Inject constructor(
    private val repository: BirdoRepository,
    private val tokenManager: TokenManager,
    private val oauthStore: OAuthStateStore,
    private val prefs: AppPreferences,
    /** Every sentence this class shows comes from strings.xml through here. */
    private val strings: StringLookup,
) : ViewModel() {

    companion object {
        /** Max login attempts before rate limiting kicks in. */
        private const val MAX_LOGIN_ATTEMPTS = 5
        /** Sliding window in seconds for rate limiting. */
        private const val LOGIN_WINDOW_SECS = 60L

        /** Providers the Birdo web broker will start a PKCE flow for.
         *
         *  MUST mirror `NATIVE_OAUTH_PROVIDERS` in
         *  `birdo-web/lib/native-oauth.ts`. Drift is silent in the worst
         *  direction: a provider listed here but not there sends the user out to
         *  a browser that answers 400, and the app is left on a spinner with no
         *  way back. Internal, but not private — [AuthViewModelSsoProviderTest]
         *  asserts the contents. */
        internal val SSO_PROVIDERS = setOf("google", "github", "apple")

        /**
         * MR-2378: the cap on one pending-changes read. Past it the hold is
         * unknown and the sign-out confirmation says only what is certain.
         */
        internal const val PENDING_DELETION_READ_TIMEOUT_MS = 3_000L

        /**
         * MR-2378 (iOS #624 residual R2): the cap on one hold cancel, a token
         * refresh inside it included. Past it the cancel failed, and a
         * sign-out waiting on it stops with Try again / Sign out anyway.
         */
        internal const val HOLD_CANCEL_TIMEOUT_MS = 10_000L

        /** The failures that count toward the client-side sign-in throttle. */
        private val CREDENTIAL_REJECTIONS = setOf(
            FailureReason.INVALID_CREDENTIALS,
            FailureReason.INVALID_CODE,
            FailureReason.ACCOUNT_LOCKED,
            FailureReason.ACCOUNT_BLOCKED,
        )
    }

    /** Sliding window of recent failed login attempt timestamps.
     *  SHARED across every credential path (email, 24-digit anonymous ID, 2FA
     *  submission): the credential with the weakest shape must not be the one
     *  the client leaves unthrottled, and duplicate 2FA submits can consume a
     *  backup code twice server-side. */
    private val loginAttempts = mutableListOf<Instant>()

    /**
     * Client-side sliding-window throttle: max [MAX_LOGIN_ATTEMPTS] FAILED
     * attempts per [LOGIN_WINDOW_SECS]. Sets the UI error and returns true when
     * the caller must bail. Defence-in-depth only — the server bucket remains
     * the real limit.
     */
    private fun isRateLimited(): Boolean {
        val now = Instant.now()
        val cutoff = now.minusSeconds(LOGIN_WINDOW_SECS)
        loginAttempts.removeAll { it.isBefore(cutoff) }
        if (loginAttempts.size >= MAX_LOGIN_ATTEMPTS) {
            val oldestInWindow = loginAttempts.first()
            val waitSecs = LOGIN_WINDOW_SECS - java.time.Duration.between(oldestInWindow, now).seconds
            _uiState.value = _uiState.value.copy(
                error = strings.plural(R.plurals.auth_sign_in_throttled, waitSecs.toInt(), waitSecs),
            )
            return true
        }
        return false
    }

    /**
     * The in-flight auth request (email login / anon login / anon register).
     *
     * SESSION-DEDUP: the login buttons disable on `isLoading`, but Compose applies
     * that state asynchronously, so two fast taps can BOTH pass the `enabled`
     * check before the first recomposition and fire two logins seconds apart.
     * Each backend login mints a session row, so a double-submit surfaced as
     * duplicate "Active sessions" for one device. This single-flights auth: a new
     * submit while one is already running is ignored.
     */
    private var authJob: Job? = null

    /**
     * An anonymous ID minted on a previous run that the user never acknowledged
     * (process died / app was killed while the save-your-ID dialog was up).
     *
     * Re-surfacing it takes priority over the fast cold start below: the tokens
     * from that registration ARE valid, so without this the app would resume
     * straight into Home and the ID — the account's only credential — would never
     * be shown again.
     */
    private val unacknowledgedAnonymousId: String? =
        // Blank guard: an empty stored value would otherwise pin the app on a
        // dialog displaying nothing, with isLoggedIn held false, and no way for
        // the user to understand why.
        tokenManager.getPendingAnonymousId()?.takeIf { it.isNotBlank() }

    // FAST COLD START: Decide isLoggedIn synchronously from the locally
    // stored token so the NavHost can route straight to Home. The profile
    // fetch then runs in the background and only updates `user` (or, on a
    // 401, kicks the user back to Login).
    private val initiallyLoggedIn: Boolean =
        tokenManager.isLoggedIn() && unacknowledgedAnonymousId == null
    private val _uiState = MutableStateFlow(
        AuthUiState(
            isLoading = false,
            isLoggedIn = initiallyLoggedIn,
            pendingAnonymousId = unacknowledgedAnonymousId,
            // The session that filed a hold may be this one, resumed.
            deletionHoldFiledHereId = if (initiallyLoggedIn) tokenManager.getDeletionHoldFiledHere() else null,
            // MR-3300: the server ended the session while no screen was there
            // to say so (the VPN heartbeat's refresh got the 401).
            error = if (initiallyLoggedIn || unacknowledgedAnonymousId != null) {
                null
            } else {
                repository.signedOutReason?.let { strings.get(it.text) }
            },
        )
    )
    val uiState: StateFlow<AuthUiState> = _uiState.asStateFlow()

    /**
     * Holds this app cancelled (MR-2378). A 202 or a list read that arrives
     * after the cancel names one of these; it is late, and is not adopted.
     * Declared before init: the cold-start read runs from init, at once
     * on Main.immediate, and reads it.
     */
    private val cancelledHoldIds = mutableSetOf<String>()

    /** The hold read in flight. Declared before init, like [cancelledHoldIds]: init starts one. */
    private var pendingDeletionJob: Job? = null

    /**
     * Bumped whenever this app itself changes the hold (filed, cancelled):
     * a list read that started before then is stale and must not put an old
     * hold back on screen (review of #616).
     */
    private var pendingDeletionEpoch = 0

    /**
     * MR-2398: every list read takes its place in line when it is SENT. The
     * session-start, on-resume and check-before-sign-out reads and a cancel's
     * own re-read can overlap; without an order, whichever answered LAST was
     * applied, so a read sent earlier could put an older answer over a newer
     * one. A read never applies over the answer of one sent after it.
     * Declared before init, like [pendingDeletionEpoch]: init starts a read.
     */
    private var pendingDeletionReadsSent = 0

    /** The place in line of the newest read whose answer was applied ([applyRead]). */
    private var newestAppliedRead = 0

    init {
        // Not before the CURRENT consent is accepted (audit D-12, A2-028): GET
        // auth/me is a request from this device's IP, and the consent screen
        // is where the user is told what the app sends. The graph calls
        // onConsentAccepted() the moment it is given.
        if (prefs.hasAcceptedCurrentConsent) checkSession()
    }

    /** The consent screen was just accepted: run what init held back. */
    fun onConsentAccepted() = checkSession()

    private fun checkSession() {
        // Don't even hit the network if we have no token — UI is already on Login.
        // Also skipped while an unacknowledged anonymous ID is pending: a
        // successful profile fetch would flip isLoggedIn and navigate away from
        // the dialog that is the user's last chance to read the ID.
        if (!initiallyLoggedIn) return
        viewModelScope.launch {
            // Background refresh — UI is already showing Home.
            when (val result = repository.getProfile()) {
                is ApiResult.Success -> {
                    _uiState.value = _uiState.value.copy(
                        isLoggedIn = true,
                        user = result.data,
                    )
                }
                is ApiResult.Error -> {
                    // 401 (or 401 after refresh failed) → token is dead, force re-login.
                    // Any other failure (network, 5xx, timeout) is transient — stay logged in.
                    if (result.code == 401) onSessionExpired()
                }
            }
            // MR-2367: read the deletion on hold once per session, so Home's
            // sign-out warns that it cancels the deletion without Profile
            // having been opened first. A no-op after the 401 above.
            refreshPendingDeletion()
        }
    }

    /**
     * Re-read the profile into [AuthUiState.user] (MR-1707): after the anonymous
     * number was replaced, the card must show the new last four, and nothing
     * here may keep the old number. A failure keeps the session as it is.
     */
    fun refreshProfile() {
        viewModelScope.launch {
            val result = repository.getProfile()
            if (result is ApiResult.Success) {
                _uiState.value = _uiState.value.copy(user = result.data)
            }
        }
    }

    /**
     * MR-1771 / MR-2500: the app came to the foreground (BirdoNavGraph, the
     * activity's ON_START). A token refresh the server held (429) or that is
     * backing off (403, 5xx, no answer) is retried now if its wait is over,
     * never sooner and never on a timer ([BirdoRepository.retryHeldRefresh]).
     * Only a 401 ends the session, here as anywhere.
     */
    fun onAppForeground() {
        // Signed in or not: a password sign-in after an abandoned SSO one
        // leaves that one's secret behind as well.
        oauthStore.dropExpired()
        if (!_uiState.value.isLoggedIn) return
        viewModelScope.launch {
            if (repository.retryHeldRefresh() == app.birdo.vpn.data.repository.RefreshOutcome.UNAUTHORIZED) {
                onSessionExpired()
            }
        }
    }

    fun login(email: String, password: String) {
        val trimmedEmail = email.trim()
        if (!InputValidator.isValidEmail(trimmedEmail)) {
            _uiState.value = _uiState.value.copy(error = strings.get(R.string.auth_error_invalid_email))
            return
        }
        if (!InputValidator.isValidPassword(password)) {
            _uiState.value = _uiState.value.copy(error = strings.get(R.string.auth_error_password_length))
            return
        }

        if (isRateLimited()) return

        // Single-flight: ignore a double-submit while a login is already running.
        if (authJob?.isActive == true) return
        authJob = viewModelScope.launch {
            _uiState.value = _uiState.value.copy(isLoading = true, error = null)
            when (val result = withPowProgress { repository.login(trimmedEmail, password) }) {
                is ApiResult.Success -> {
                    when (val loginResult = result.data) {
                        // FIX C-2: Handle 2FA challenge from backend
                        is LoginResult.TwoFactorRequired -> {
                            _uiState.value = _uiState.value.copy(
                                isLoading = false,
                                requiresTwoFactor = true,
                                challengeToken = loginResult.challengeToken,
                            )
                        }
                        is LoginResult.Success -> {
                            fetchProfileAfterLogin()
                        }
                    }
                }
                is ApiResult.Error -> {
                    recordFailedAttempt(result)
                    _uiState.value = _uiState.value.copy(
                        isLoading = false,
                        error = result.message,
                    )
                }
            }
        }
    }

    /**
     * Runs a repository call that may solve a proof-of-work, showing "checking
     * this device" while it does. The status is cleared however the call ends,
     * a cancel included.
     */
    private suspend fun <T> withPowProgress(call: suspend () -> T): T {
        repository.signupPowProgress = { checking ->
            _uiState.value = _uiState.value.copy(isCheckingDevice = checking)
        }
        return try {
            call()
        } finally {
            repository.signupPowProgress = null
            _uiState.value = _uiState.value.copy(isCheckingDevice = false)
        }
    }

    /**
     * Only a DEFINITIVE rejection of the credential counts toward the client
     * throttle. Counting a timeout or an offline attempt locked people out of
     * a correct password they had simply retried on a bad connection (A2-008).
     */
    private fun recordFailedAttempt(error: ApiResult.Error) {
        if (error.reason in CREDENTIAL_REJECTIONS) loginAttempts.add(Instant.now())
    }

    // ── Native SSO (Google / GitHub / Apple) ─────────────────────────────────
    // The app is a public PKCE client of Birdo: startSso opens the system
    // browser to the Birdo broker; the browser redirects back to birdo://auth,
    // which MainActivity routes into completeSso to exchange the code for tokens.

    /** Begin native SSO for `provider` (one of [SSO_PROVIDERS]): generate PKCE +
     *  anti-CSRF state, persist them (the browser round-trip may recreate this
     *  ViewModel / the Activity / the process), then open the system browser at
     *  the Birdo broker. */
    fun startSso(provider: String, context: Context) {
        // Mirrors NATIVE_OAUTH_PROVIDERS in birdo-web/lib/native-oauth.ts. The
        // broker rejects anything else with 400 anyway; this guard only makes
        // the failure legible instead of bouncing the user out to a browser.
        // Apple is a broker provider on ANDROID only — iOS uses the native
        // ASAuthorization flow and never calls startSso.
        if (provider !in SSO_PROVIDERS) {
            _uiState.value = _uiState.value.copy(error = strings.get(R.string.auth_error_sso_unsupported))
            return
        }
        val pkce = PkceGenerator.generate()
        val state = PkceGenerator.randomState()
        // Persist to disk — in-memory state does NOT survive the browser
        // round-trip when Android recreates the Activity/ViewModel on the
        // birdo://auth redirect (that made every sign-in fail "session expired").
        oauthStore.save(pkce.verifier, state)

        val url = "${BuildConfig.WEB_BASE_URL}/native/oauth/start" +
            "?provider=$provider" +
            "&code_challenge=${pkce.challenge}" +
            "&redirect_uri=${Uri.encode("birdo://auth")}" +
            "&state=$state"
        try {
            openSsoBroker(context, url.toUri())
            _uiState.value = _uiState.value.copy(error = null)
        } catch (e: Exception) {
            oauthStore.clear()
            _uiState.value = _uiState.value.copy(error = strings.get(R.string.auth_error_sso_browser))
        }
    }

    /** Handle the birdo://auth?code=&state= redirect: verify state, then
     *  exchange the handoff code (+ our PKCE verifier) for tokens. Reuses the
     *  same 2FA / profile-fetch path as password login. Reads the pending PKCE
     *  state from disk so it works even if a new ViewModel handles the callback. */
    fun completeSso(code: String, state: String) {
        val pending = oauthStore.load()
        if (pending == null) {
            _uiState.value = _uiState.value.copy(error = strings.get(R.string.auth_error_sso_expired))
            return
        }
        val (verifier, savedState) = pending
        if (state != savedState) {
            oauthStore.clear()
            _uiState.value = _uiState.value.copy(error = strings.get(R.string.auth_error_sso_unverified))
            return
        }

        viewModelScope.launch {
            _uiState.value = _uiState.value.copy(isLoading = true, error = null)
            when (val result = repository.exchangeNativeOAuth(code, verifier)) {
                is ApiResult.Success -> when (val loginResult = result.data) {
                    is LoginResult.TwoFactorRequired -> {
                        _uiState.value = _uiState.value.copy(
                            isLoading = false,
                            requiresTwoFactor = true,
                            challengeToken = loginResult.challengeToken,
                        )
                    }
                    is LoginResult.Success -> fetchProfileAfterLogin()
                }
                is ApiResult.Error -> {
                    _uiState.value = _uiState.value.copy(
                        isLoading = false,
                        error = result.message,
                    )
                }
            }
            oauthStore.clear()
        }
    }

    /** FIX C-2: Verify 2FA token after challenge */
    fun verifyTwoFactor(code: String) {
        val token = _uiState.value.challengeToken ?: return
        if (!is2faCodeComplete(code)) {
            _uiState.value = _uiState.value.copy(error = strings.get(R.string.auth_error_2fa_format))
            return
        }
        // Same throttle as the other credential paths, and single-flight so a
        // double-tap cannot submit (and consume) the same backup code twice.
        if (isRateLimited()) return
        if (authJob?.isActive == true) return

        authJob = viewModelScope.launch {
            _uiState.value = _uiState.value.copy(isLoading = true, error = null)
            when (val result = repository.verifyTwoFactor(token, code)) {
                is ApiResult.Success -> {
                    fetchProfileAfterLogin()
                }
                is ApiResult.Error -> {
                    recordFailedAttempt(result)
                    _uiState.value = if (result.reason == FailureReason.CHALLENGE_EXPIRED) {
                        // The challenge from the password step is gone and no
                        // code can pass it now. Say so and go back to the start,
                        // instead of calling a correct code wrong until the
                        // throttle locks the user out (A2-008).
                        _uiState.value.copy(
                            isLoading = false,
                            requiresTwoFactor = false,
                            challengeToken = null,
                            error = result.message,
                        )
                    } else {
                        _uiState.value.copy(isLoading = false, error = result.message)
                    }
                }
            }
        }
    }

    private suspend fun fetchProfileAfterLogin() {
        // A new session has filed nothing (a sign-out normally cleared this
        // already, with the tokens).
        tokenManager.clearDeletionHoldFiledHere()
        when (val profile = repository.getProfile()) {
            is ApiResult.Success -> {
                _uiState.value = AuthUiState(
                    isLoggedIn = true,
                    user = profile.data,
                )
            }
            is ApiResult.Error -> {
                _uiState.value = AuthUiState(
                    isLoggedIn = true,
                )
            }
        }
        // MR-2367: a hold filed earlier (another device, the website) is
        // known from the start of this session, for Home's sign-out warning.
        refreshPendingDeletion()
    }

    /**
     * The session is dead: from [checkSession], or from the VPN heartbeat's
     * 401 (the graph forwards VpnManager.sessionExpired). Back to Login, with
     * the reason on it: the one the server named (MR-3300), else that the
     * session expired. The tokens are left as BirdoRepository left them.
     */
    fun onSessionExpired() {
        if (!_uiState.value.isLoggedIn) return
        // MR-179 (review of #616): a dead session after a hold's applyAfter
        // is NOT proof of a deletion. The hold may have been cancelled where
        // this app never hears of it (the e-mail link, the website, another
        // sign-out, a password or 2FA change), and the server drops a hold
        // whose session died. So this is always the plain expiry: the block
        // stays, nothing is wiped, no identity is rotated. Only the wording
        // admits the possibility.
        //
        // MR-2367 item 2, ACCEPTED trade-off (same on iOS): a deletion that
        // the hold DID complete therefore also ends here, as a plain expiry,
        // and this device keeps its device id (BirdoRepository.clearAfterErasure,
        // which rotates it, runs only on a confirmed erasure). Rotating on a
        // guess would wipe the identity of an account that may still exist.
        // The cost: the next account signed in on this device presents the
        // same (random, not recomputable) device id as the erased one.
        val held = _uiState.value.pendingDeletion
        val holdRanOut = held != null && !Instant.now().isBefore(held.applyAfter)
        _uiState.value = _uiState.value.copy(
            isLoggedIn = false,
            user = null,
            sessionExpired = true,
            error = strings.get(
                // A hold that ran out goes first: only that sentence says the
                // account may no longer exist, so signing in may not work.
                if (holdRanOut) {
                    R.string.error_session_expired_after_hold
                } else {
                    repository.signedOutReason?.text ?: R.string.error_session_expired
                },
            ),
        )
    }

    fun logout() {
        // The session that filed a hold is ending; its marker goes with it
        // (the repository's clear wipes it too, with the tokens).
        tokenManager.clearDeletionHoldFiledHere()
        viewModelScope.launch {
            repository.logout()
            _uiState.value = AuthUiState(isLoggedIn = false)
        }
    }

    /**
     * Log in to an EXISTING anonymous account using its 24-digit ID and an
     * optional password. Anonymous accounts are created on the website only —
     * this client never creates new accounts.
     */
    fun loginAnonymous(anonymousId: String, password: String? = null) {
        // Same sliding-window throttle as email login — the 24-digit ID is the
        // weakest-shaped credential and must not be the unthrottled one.
        if (isRateLimited()) return
        // Single-flight: ignore a double-submit while a login is already running.
        if (authJob?.isActive == true) return
        authJob = viewModelScope.launch {
            _uiState.value = _uiState.value.copy(isLoading = true, error = null)
            val cleanId = anonymousId.filter { it.isDigit() }
            if (cleanId.length != 24) {
                _uiState.value = _uiState.value.copy(
                    isLoading = false,
                    error = strings.get(R.string.auth_error_account_number_length),
                )
                return@launch
            }
            when (val result = withPowProgress { repository.loginAnonymous(cleanId, password?.takeIf { it.isNotBlank() }) }) {
                is ApiResult.Success -> {
                    val data = result.data
                    if (data.requiresTwoFactor && data.challengeToken != null) {
                        _uiState.value = _uiState.value.copy(
                            isLoading = false,
                            requiresTwoFactor = true,
                            challengeToken = data.challengeToken,
                            error = null,
                        )
                    } else if (data.ok) {
                        fetchProfileAfterLogin()
                    } else {
                        _uiState.value = _uiState.value.copy(
                            isLoading = false,
                            error = strings.get(R.string.error_sign_in_failed),
                        )
                    }
                }
                is ApiResult.Error -> {
                    recordFailedAttempt(result)
                    _uiState.value = _uiState.value.copy(
                        isLoading = false,
                        error = result.message,
                    )
                }
            }
        }
    }

    /**
     * Create a NEW anonymous account in-app and sign in. For users who don't
     * want email/SSO.
     *
     * The register response carries the minted 24-digit ID exactly once, and
     * that ID is the account's ONLY credential — no email, no password, no reset
     * path. This used to read nothing but `ok` and go straight to
     * fetchProfileAfterLogin(), which dropped the caller into the connected
     * Home screen with the ID discarded; any later token loss (reinstall,
     * storage wipe, Keystore corruption) then destroyed the account permanently
     * and irrecoverably.
     *
     * So on success we do NOT complete sign-in. The ID is persisted (so a
     * config change or process death cannot swallow it — see
     * TokenManager.setPendingAnonymousId) and parked in `pendingAnonymousId`
     * with `isLoggedIn` still false, which holds the nav graph on Login and
     * shows the save-your-ID dialog. [acknowledgeAnonymousId] finishes the
     * sign-in. This matches iOS (`createdAnonymousId` +
     * `acknowledgeAnonymousId()`) and the desktop client.
     */
    fun registerAnonymous() {
        // Single-flight: ignore a double-submit while a request is already running.
        if (authJob?.isActive == true) return
        authJob = viewModelScope.launch {
            _uiState.value = _uiState.value.copy(isLoading = true, error = null)
            val result = withPowProgress { repository.registerAnonymous() }
            when (result) {
                is ApiResult.Success -> {
                    val body = result.data
                    val minted = body.anonymousId?.filter { it.isDigit() }?.takeIf { it.isNotEmpty() }
                    if (body.ok && minted != null) {
                        // Persist BEFORE surfacing: the write has to survive the
                        // user killing the app the instant they see the dialog.
                        tokenManager.setPendingAnonymousId(minted)
                        _uiState.value = _uiState.value.copy(
                            isLoading = false,
                            error = null,
                            pendingAnonymousId = minted,
                        )
                    } else if (body.ok) {
                        // Account exists but the server surfaced no ID (should never
                        // happen). There is nothing to acknowledge, so proceed —
                        // the Profile tab still derives the number from the synthetic
                        // anon_<id>@anonymous.local email. Blocking here would strand
                        // the user on Login holding valid tokens.
                        fetchProfileAfterLogin()
                    } else {
                        _uiState.value = _uiState.value.copy(
                            isLoading = false,
                            error = strings.get(R.string.error_anon_register_failed),
                        )
                    }
                }
                is ApiResult.Error -> {
                    _uiState.value = _uiState.value.copy(
                        isLoading = false,
                        error = result.message,
                    )
                }
            }
        }
    }

    /**
     * The user confirmed they have saved the freshly minted anonymous ID: drop
     * the pending copy and complete the sign-in that [registerAnonymous]
     * deliberately withheld.
     *
     * Guarded on a non-null pending ID so a double-tap on "I've saved it"
     * cannot fire a second profile fetch, and so it is a no-op for every other
     * auth path.
     */
    fun acknowledgeAnonymousId() {
        if (_uiState.value.pendingAnonymousId == null) return
        tokenManager.clearPendingAnonymousId()
        _uiState.value = _uiState.value.copy(pendingAnonymousId = null, isLoading = true)
        viewModelScope.launch { fetchProfileAfterLogin() }
    }

    /**
     * GDPR Art. 17: Delete the user's account permanently.
     *
     * Password re-confirmation is required ONLY for accounts that actually have
     * a password. SSO (Google/GitHub) and password-less anonymous accounts have
     * none, so demanding one here previously made erasure impossible for that
     * entire cohort (the dialog shows no password field yet the ViewModel
     * rejected the blank value). Gate on `hasPassword`, matching the UI
     * (ProfileScreen `requiresPassword = user?.hasPassword ?: true`) and iOS.
     */
    fun deleteAccount(
        password: String,
        twoFactorCode: String? = null,
        accountNumber: String? = null,
        emailCode: String? = null,
    ) {
        val requiresPassword = _uiState.value.user?.hasPassword ?: true
        if (requiresPassword && !InputValidator.isValidPassword(password)) {
            _uiState.value = _uiState.value.copy(
                deleteAccountError = strings.get(R.string.auth_error_password_required),
                deleteErrorField = DeleteAccountField.PASSWORD,
            )
            return
        }
        // Once the server has asked for the code, a request without a whole one
        // can only be refused again.
        val code = twoFactorCode?.trim()?.takeIf { it.isNotEmpty() }
        if (_uiState.value.deleteRequiresTwoFactor && (code == null || !is2faCodeComplete(code))) {
            _uiState.value = _uiState.value.copy(
                deleteAccountError = strings.get(R.string.auth_error_2fa_format),
                deleteErrorField = DeleteAccountField.CODE,
            )
            return
        }
        // MR-179: a whole 24-digit number / 6-digit code, or nothing is sent.
        val number = accountNumber?.filter { it.isDigit() }?.takeIf { it.isNotEmpty() }
        val enforced = _uiState.value.deleteStepUpEnforced
        // Optional until enforced, but never half a number.
        if (_uiState.value.deleteRequiresAccountNumber && (enforced || number != null) &&
            (number == null || number.length != ACCOUNT_NUMBER_LENGTH)
        ) {
            _uiState.value = _uiState.value.copy(
                deleteAccountError = strings.get(R.string.delete_dialog_account_number_format),
                deleteErrorField = DeleteAccountField.ACCOUNT_NUMBER,
            )
            return
        }
        val mailed = emailCode?.filter { it.isDigit() }?.takeIf { it.isNotEmpty() }
        if (_uiState.value.deleteRequiresEmailCode && (enforced || mailed != null) &&
            (mailed == null || mailed.length != EMAIL_CODE_LENGTH)
        ) {
            _uiState.value = _uiState.value.copy(
                deleteAccountError = strings.get(R.string.delete_dialog_email_code_format),
                deleteErrorField = DeleteAccountField.EMAIL_CODE,
            )
            return
        }
        // Send null for password-less accounts so the backend takes the
        // session-authenticated path rather than a blank-password comparison.
        val submitted: String? = if (requiresPassword) password else password.ifBlank { null }

        viewModelScope.launch {
            _uiState.value = _uiState.value.copy(isDeletingAccount = true, deleteAccountError = null, deleteErrorField = null)
            when (val result = repository.deleteAccount(submitted, code, number, mailed)) {
                is ApiResult.Success -> {
                    _uiState.value = AuthUiState(
                        isLoggedIn = false,
                        accountDeleted = true,
                        storeSubscriptionsStillBilling =
                            result.data.storeSubscriptionsStillBilling,
                    )
                }
                is ApiResult.Error -> {
                    // Item 85. The first answer from an account with 2FA is a
                    // request for the code, not a failure: the dialog asks for
                    // it with no error line. A wrong code keeps the field up
                    // with the canonical wrong-code sentence; nothing is torn
                    // down until the server confirms (accountDeleted above).
                    val asksForCode = result.reason == FailureReason.TWO_FACTOR_REQUIRED
                    // MR-179: the first refusal of a missing factor is a request
                    // for it, like the 2FA code: the field appears with no error
                    // line. A wrong one keeps its field up with the sentence.
                    val asksForNumber = result.reason == FailureReason.ACCOUNT_NUMBER_REQUIRED
                    val asksForMail = result.reason == FailureReason.EMAIL_CODE_REQUIRED
                    _uiState.value = _uiState.value.copy(
                        isDeletingAccount = false,
                        deleteRequiresTwoFactor = _uiState.value.deleteRequiresTwoFactor || asksForCode ||
                            result.reason == FailureReason.INVALID_CODE,
                        deleteRequiresAccountNumber = _uiState.value.deleteRequiresAccountNumber || asksForNumber ||
                            result.reason == FailureReason.ACCOUNT_NUMBER_INVALID,
                        deleteRequiresEmailCode = _uiState.value.deleteRequiresEmailCode || asksForMail ||
                            result.reason == FailureReason.EMAIL_CODE_INVALID,
                        // A `*_required` refusal means the server enforces it.
                        deleteStepUpEnforced = _uiState.value.deleteStepUpEnforced || asksForNumber || asksForMail,
                        deleteAccountError = if (asksForCode || asksForNumber || asksForMail) null else result.message,
                        deleteErrorField = when (result.reason) {
                            FailureReason.INVALID_CREDENTIALS -> DeleteAccountField.PASSWORD
                            FailureReason.INVALID_CODE -> DeleteAccountField.CODE
                            FailureReason.ACCOUNT_NUMBER_INVALID -> DeleteAccountField.ACCOUNT_NUMBER
                            FailureReason.EMAIL_CODE_INVALID -> DeleteAccountField.EMAIL_CODE
                            else -> null
                        },
                    )
                    // MR-179: the server held this deletion instead (202), or
                    // one was already waiting (409). Neither is a deletion; the
                    // banner shows the hold. Neither is claimed as "filed
                    // here": the plain route's answer is not read for the
                    // hold's id, so, as on iOS (filedHere: false), only a hold
                    // request's own readable 202 is (review of #623).
                    when (result.code) {
                        BirdoRepository.HTTP_ACCEPTED, BirdoRepository.HTTP_CONFLICT -> refreshPendingDeletion()
                    }
                }
            }
        }
    }

    /**
     * MR-179 hold fallback (birdo-web #883): "Delete in 24 hours", for a user
     * who lost the account number (offered only while the preflight says
     * `holdAvailable`). The password and 2FA code are still asked for where
     * the account has them, exactly as for [deleteAccount].
     *
     * A hold (202, or 409 with the hold already waiting) is NOT a deletion:
     * the user stays signed in and connected, the dialog closes and Profile
     * shows when the account will be deleted, with Cancel. Only a server that
     * deleted at once (step-up off) ends in [AuthUiState.accountDeleted].
     */
    fun requestDeletionHold(password: String, twoFactorCode: String? = null) {
        if (_uiState.value.isDeletingAccount) return
        val requiresPassword = _uiState.value.user?.hasPassword ?: true
        if (requiresPassword && !InputValidator.isValidPassword(password)) {
            _uiState.value = _uiState.value.copy(
                deleteAccountError = strings.get(R.string.auth_error_password_required),
                deleteErrorField = DeleteAccountField.PASSWORD,
            )
            return
        }
        val code = twoFactorCode?.trim()?.takeIf { it.isNotEmpty() }
        if (_uiState.value.deleteRequiresTwoFactor && (code == null || !is2faCodeComplete(code))) {
            _uiState.value = _uiState.value.copy(
                deleteAccountError = strings.get(R.string.auth_error_2fa_format),
                deleteErrorField = DeleteAccountField.CODE,
            )
            return
        }
        val submitted: String? = if (requiresPassword) password else password.ifBlank { null }

        viewModelScope.launch {
            _uiState.value = _uiState.value.copy(isDeletingAccount = true, deleteAccountError = null, deleteErrorField = null)
            when (val result = repository.requestDeletionHold(submitted, code)) {
                is ApiResult.Success -> {
                    // A newer list read must not put back an older state.
                    pendingDeletionEpoch++
                    val held = result.data
                    // MR-2378: a 202 that arrives after this app already
                    // cancelled that very hold is late, not a new hold: the
                    // list decides, and nothing is claimed.
                    if (held.pending.id in cancelledHoldIds) {
                        _uiState.value = _uiState.value.copy(isDeletingAccount = false)
                        refreshPendingDeletion()
                        return@launch
                    }
                    // Review of #616: a 202 is the hold THIS session filed, and
                    // signing out cancels exactly that one. A 409 for a hold
                    // already waiting may be the website's or another device's,
                    // which a sign-out here leaves in place: it keeps whatever
                    // marker this session already had.
                    val filedHereId = keepMarker(HoldOrigin.markerAfterHoldAnswer(_uiState.value.deletionHoldFiledHereId, held))
                    _uiState.value = _uiState.value.copy(
                        isDeletingAccount = false,
                        pendingDeletion = held.pending,
                        deletionHoldFiledHereId = filedHereId,
                        pendingDeletionError = null,
                        deletionHoldFiled = true,
                    )
                }
                is ApiResult.Error -> {
                    // Nothing was deleted. The 2FA prompt works as for a
                    // deletion: the first ask is not an error line.
                    val asksForCode = result.reason == FailureReason.TWO_FACTOR_REQUIRED
                    _uiState.value = _uiState.value.copy(
                        isDeletingAccount = false,
                        deleteRequiresTwoFactor = _uiState.value.deleteRequiresTwoFactor || asksForCode ||
                            result.reason == FailureReason.INVALID_CODE,
                        deleteAccountError = when {
                            asksForCode -> null
                            // 5xx, an unreadable answer: say plainly that
                            // nothing happened, so a retry is safe.
                            result.code >= 500 || result.reason == FailureReason.UNEXPECTED ->
                                strings.get(R.string.delete_hold_failed)
                            else -> result.message
                        },
                        deleteErrorField = when (result.reason) {
                            FailureReason.INVALID_CREDENTIALS -> DeleteAccountField.PASSWORD
                            FailureReason.INVALID_CODE -> DeleteAccountField.CODE
                            else -> null
                        },
                    )
                    // A hold may exist even so (a 202 we could not read, a
                    // 409 for one already waiting, an answer lost on the
                    // way): the banner tells.
                    // Never claimed, a 202 that could not be read included (iOS
                    // #624: filedHere false): "signing out cancels it" is said
                    // only of a hold whose 202 named it.
                    if (result.code == BirdoRepository.HTTP_ACCEPTED || result.code == 409 ||
                        result.reason == FailureReason.UNEXPECTED || result.reason == FailureReason.UNREACHABLE
                    ) {
                        refreshPendingDeletion()
                    }
                }
            }
        }
    }

    /** The dialog closed for a filed hold; the banner carries it from here. */
    fun onDeletionHoldShown() {
        _uiState.value = _uiState.value.copy(deletionHoldFiled = false)
    }


    /**
     * MR-179: re-read the account's deletion on hold (`GET auth/pending-changes`).
     * Called when Profile opens and when the app comes back to it. A hold the
     * server cancelled by itself (sign-out elsewhere, number rotation, a
     * password or 2FA change) or swept simply leaves the list: no error. A
     * failure keeps what is shown; a definitive 401 is the session dying, the
     * plain expiry ([onSessionExpired]), never a deletion. Skipped while a
     * cancel is in flight, whose own read decides. A list read never makes a
     * hold "filed here": only this session's own readable 202 does (iOS #624).
     */
    fun refreshPendingDeletion() {
        if (!_uiState.value.isLoggedIn || _uiState.value.isCancellingPendingDeletion) return
        pendingDeletionJob?.cancel()
        val epoch = pendingDeletionEpoch
        val sent = ++pendingDeletionReadsSent
        pendingDeletionJob = viewModelScope.launch { applyRead(readPendingDeletion(), epoch, sent) }
    }

    /** One pending-changes read, capped (MR-2378): null when it did not answer in time. */
    private suspend fun readPendingDeletion(): ApiResult<PendingDeletion?>? =
        withTimeoutOrNull(PENDING_DELETION_READ_TIMEOUT_MS) { repository.pendingDeletion() }

    /**
     * Applies one read. A read that started before a cancel still applies
     * while that cancel is out: the epoch moves only when a cancel SUCCEEDS
     * (iOS #624 residual R3), so a failed cancel leaves this answer standing.
     * True when the list answered: this read's answer was applied, or one sent
     * after it already was (see below). False when it did not answer, or its
     * answer is stale against this app's own change (the epoch).
     *
     * MR-2398: [epoch] and [sent] are both taken when the read is SENT, never
     * when it answers. A read answering after one sent later has already been
     * applied changes nothing: the list has answered more recently (true).
     */
    private fun applyRead(result: ApiResult<PendingDeletion?>?, epoch: Int, sent: Int): Boolean {
        if (result is ApiResult.Error && result.code == 401) {
            onSessionExpired()
            return false
        }
        if (!_uiState.value.isLoggedIn || epoch != pendingDeletionEpoch) return false
        if (sent < newestAppliedRead) return true
        return if (result is ApiResult.Success) {
            newestAppliedRead = sent
            applyListed(result.data)
            true
        } else {
            markPendingDeletionUnknown()
            false
        }
    }

    /** A list answer: a late one for a hold this app already cancelled is no hold (MR-2378). */
    private fun applyListed(data: PendingDeletion?) {
        val listed = data?.takeUnless { it.id in cancelledHoldIds }
        _uiState.value = _uiState.value.copy(
            pendingDeletion = listed,
            deletionHoldFiledHereId = keepMarker(HoldOrigin.markerAfterRead(_uiState.value.deletionHoldFiledHereId, listed)),
            pendingDeletionUnknown = false,
            pendingDeletionListAnswered = true,
        )
    }

    /** A failed or timed-out read: a hold already on screen stays; none known is "unknown". */
    private fun markPendingDeletionUnknown() {
        if (_uiState.value.isLoggedIn && _uiState.value.pendingDeletion == null) {
            _uiState.value = _uiState.value.copy(pendingDeletionUnknown = true)
        }
    }

    /** Writes the marker [next] through to the session store when it changed; returns it. */
    private fun keepMarker(next: String?): String? {
        if (next != _uiState.value.deletionHoldFiledHereId) {
            if (next == null) tokenManager.clearDeletionHoldFiledHere() else tokenManager.setDeletionHoldFiledHere(next)
        }
        return next
    }

    /**
     * MR-179: cancel the deletion on hold (the banner's Cancel, and the
     * sign-out confirmation's). A 404 means it is already gone (cancelled
     * elsewhere, or applied): the list is read again, and the cancel counts
     * as in flight until it answers, so Sign out stays disabled meanwhile.
     * A failure keeps the banner, with the reason.
     */
    fun cancelPendingDeletion() {
        // A cold start that could not read the list still knows the hold this
        // session filed, and the confirmation offers to cancel it (iOS #624).
        val id = _uiState.value.pendingDeletion?.id ?: _uiState.value.deletionHoldFiledHereId ?: return
        cancelHold(id, thenSignOut = null)
    }

    /**
     * MR-2378: Sign out, from Home or Profile. When this session filed a
     * hold (its id is kept, [AuthUiState.deletionHoldFiledHereId]), that hold
     * is cancelled FIRST, by id, and [proceed] (the teardown and the
     * sign-out) runs only once the server confirms: a sign-out whose server
     * half fails would leave the session, and so the hold, alive. That holds
     * even when the list could not be read (a cold start offline): the kept
     * id is enough. A failed cancel keeps the user signed in, with Try again
     * or "Sign out anyway" ([signOutAnyway]). With no hold of this session's,
     * it signs out at once; the confirmation has already said that signing
     * out may not cancel a deletion.
     *
     * One sign-out at a time ([AuthUiState.isSigningOut]): a second tap
     * while the cancel-first, or the read after it, is out is ignored, and
     * the confirmation cannot be dismissed meanwhile (iOS #624: dismissing
     * there would let the cancel land unseen while the user stayed signed
     * in, believing the deletion still scheduled). Both are bounded: 10 s
     * for the cancel, 3 s for the read.
     */
    fun signOut(proceed: () -> Unit) {
        val state = _uiState.value
        if (state.isSigningOut || state.isCancellingPendingDeletion || !state.isLoggedIn) return
        _uiState.value = state.copy(isSigningOut = true, signOutHoldCancelError = null)
        val ownId = state.deletionHoldFiledHereId ?: return proceed()
        cancelHold(ownId, thenSignOut = proceed)
    }

    /** MR-2378: the user chose to sign out although this session's hold could not be cancelled. */
    fun signOutAnyway(proceed: () -> Unit) {
        val state = _uiState.value
        if (state.isSigningOut || !state.isLoggedIn) return
        _uiState.value = state.copy(isSigningOut = true, signOutHoldCancelError = null)
        proceed()
    }

    /**
     * MR-2378: the sign-out confirmation opened. With no hold known, the list
     * is read (at most 3 s) and the confirmation says "Checking…" meanwhile.
     * The check runs its OWN read: a cold-start or on-resume re-read that
     * starts meanwhile cancels only its own kind, never this one (iOS #624),
     * so "Checking…" ends only when this read answered or ran out of time.
     * A failed or late read leaves the hold unknown, and the dialog says so.
     */
    fun checkBeforeSignOut() {
        // What an earlier confirmation or the banner said does not carry over.
        _uiState.value = _uiState.value.copy(signOutHoldCancelError = null, holdCancelNote = null, pendingDeletionError = null)
        val state = _uiState.value
        if (state.isCheckingBeforeSignOut || state.pendingDeletion != null || !state.isLoggedIn) return
        _uiState.value = state.copy(isCheckingBeforeSignOut = true)
        val epoch = pendingDeletionEpoch
        val sent = ++pendingDeletionReadsSent
        viewModelScope.launch {
            try {
                applyRead(readPendingDeletion(), epoch, sent)
            } finally {
                _uiState.value = _uiState.value.copy(isCheckingBeforeSignOut = false)
            }
        }
    }

    /** The sign-out confirmation closed: a failed cancel's message and a cancel's note go with it. */
    fun dismissSignOutHoldError() {
        if (_uiState.value.signOutHoldCancelError != null || _uiState.value.holdCancelNote != null) {
            _uiState.value = _uiState.value.copy(signOutHoldCancelError = null, holdCancelNote = null)
        }
    }

    /**
     * Why a cancel failed, in the sentences iOS #624 uses for the same
     * outcome, so the two apps' confirmations read the same: no answer at
     * all, or any other refusal.
     */
    private fun cancelFailedReason(result: ApiResult.Error): String = strings.get(
        if (result.reason == FailureReason.UNREACHABLE) R.string.hold_cancel_unreachable else R.string.hold_cancel_failed,
    )

    /**
     * After a sign-out's cancel-first and the read after it (iOS #624,
     * SignOutHold.prepareSignOut): the sign-out goes on when the list
     * answered that nothing waits. iOS residual R1, for a 200 only: the hold
     * this session filed IS cancelled, so a slow or failed read is no reason
     * to stop or to ask for a second tap, and the dialog keeps saying "The
     * deletion is cancelled." rather than the caution. Anything else (another
     * hold listed; a 404 whose read did not answer) stops it: nobody is
     * signed out, and the confirmation shows what is known now.
     */
    private fun afterCancelFirst(cancelled: Boolean, answered: Boolean, proceed: () -> Unit) {
        val state = _uiState.value
        if (!state.isLoggedIn) return
        when {
            answered && state.pendingDeletion == null -> proceed()
            cancelled && !answered -> {
                _uiState.value = state.copy(pendingDeletionUnknown = false)
                proceed()
            }
            else -> _uiState.value = state.copy(isSigningOut = false, signOutReconsidered = state.signOutReconsidered + 1)
        }
    }

    private fun cancelHold(holdId: String, thenSignOut: (() -> Unit)?) {
        if (_uiState.value.isCancellingPendingDeletion) return
        // Not here: the read-order epoch, and any read in flight. They move
        // only when the cancel SUCCEEDS (iOS #624 residual R3).
        _uiState.value = _uiState.value.copy(
            isCancellingPendingDeletion = true,
            pendingDeletionError = null,
            signOutHoldCancelError = null,
            holdCancelNote = null,
        )
        viewModelScope.launch {
            // iOS #624 residual R2: capped, a token refresh inside included.
            val result = withTimeoutOrNull(HOLD_CANCEL_TIMEOUT_MS) { repository.cancelPendingChange(holdId) }
                ?: ApiResult.Error(strings.get(R.string.hold_cancel_unreachable), 0, FailureReason.UNREACHABLE)
            when (result) {
                is ApiResult.Success -> {
                    val cancelled = result.data
                    pendingDeletionJob?.cancel()
                    pendingDeletionEpoch++
                    cancelledHoldIds += holdId
                    _uiState.value = _uiState.value.copy(
                        pendingDeletion = null,
                        pendingDeletionUnknown = false,
                        // Cancelled (or already gone): no hold of this session's is left.
                        deletionHoldFiledHereId = keepMarker(null),
                        // Said in the dialog that is still open: dismissing it
                        // is blocked while the cancel is out.
                        holdCancelNote = if (cancelled) HoldCancelNote.CANCELLED else HoldCancelNote.ALREADY_GONE,
                    )
                    if (cancelled && thenSignOut == null) {
                        _uiState.value = _uiState.value.copy(isCancellingPendingDeletion = false)
                        return@launch
                    }
                    // A 404, or a sign-out: read the list again, in this
                    // cancel's own job (no other read cancels it), with the
                    // cancel still counted as in flight until it answers.
                    // MR-2398: the epoch and the place in line are read
                    // before the read is sent, never after it answers.
                    val epoch = pendingDeletionEpoch
                    val sent = ++pendingDeletionReadsSent
                    val answered = applyRead(readPendingDeletion(), epoch, sent)
                    _uiState.value = _uiState.value.copy(isCancellingPendingDeletion = false)
                    if (thenSignOut != null) afterCancelFirst(cancelled, answered, thenSignOut)
                }
                is ApiResult.Error -> {
                    val reason = cancelFailedReason(result)
                    _uiState.value = if (thenSignOut != null) {
                        _uiState.value.copy(
                            isCancellingPendingDeletion = false,
                            isSigningOut = false,
                            signOutHoldCancelError = reason,
                        )
                    } else {
                        _uiState.value.copy(
                            isCancellingPendingDeletion = false,
                            pendingDeletionError = reason,
                        )
                    }
                    if (result.code == 401) onSessionExpired()
                }
            }
        }
    }

    private var deletionPreflightJob: Job? = null

    /**
     * Ask the server what a deletion would leave billing. Called when the
     * deletion dialog opens. Best effort by design: an error leaves
     * [AuthUiState.deletionPreflight] null and the dialog falls back to its
     * static warning; it never touches the deletion itself.
     */
    fun loadDeletionPreflight() {
        deletionPreflightJob?.cancel()
        _uiState.value = _uiState.value.copy(deletionPreflight = null)
        deletionPreflightJob = viewModelScope.launch {
            val result = repository.deletionPreflight()
            if (result is ApiResult.Success) {
                // MR-179: ask for what this account will be asked for BEFORE the
                // first attempt, so the dialog shows the right fields up front.
                val stepUp = result.data.stepUp
                _uiState.value = _uiState.value.copy(
                    deletionPreflight = result.data,
                    deleteStepUpEnforced = _uiState.value.deleteStepUpEnforced || stepUp?.enforced == true,
                    deleteRequiresAccountNumber = _uiState.value.deleteRequiresAccountNumber ||
                        stepUp?.needsAccountNumber == true,
                    deleteRequiresEmailCode = _uiState.value.deleteRequiresEmailCode ||
                        stepUp?.needsEmailCode == true,
                )
            }
        }
    }

    /**
     * MR-179: e-mail the deletion code to an SSO account. The dialog shows the
     * masked address it went to. 429 (3 an hour) and 503 show the mapped copy
     * on the code field; nothing else changes.
     */
    fun sendDeletionCode() {
        if (_uiState.value.isSendingDeleteCode) return
        viewModelScope.launch {
            _uiState.value = _uiState.value.copy(
                isSendingDeleteCode = true,
                deleteAccountError = null,
                deleteErrorField = null,
            )
            when (val result = repository.sendDeletionCode()) {
                is ApiResult.Success -> _uiState.value = _uiState.value.copy(
                    isSendingDeleteCode = false,
                    deleteEmailCodeSent = true,
                    deleteEmailCodeSentTo = result.data.sentTo,
                )
                is ApiResult.Error -> _uiState.value = _uiState.value.copy(
                    isSendingDeleteCode = false,
                    deleteAccountError = result.message,
                    deleteErrorField = DeleteAccountField.EMAIL_CODE,
                )
            }
        }
    }

    /** The deletion dialog closed: its error and any 2FA prompt go with it. */
    fun clearDeleteAccountError() {
        _uiState.value = _uiState.value.copy(
            deleteAccountError = null,
            deleteErrorField = null,
            deleteRequiresTwoFactor = false,
            deleteRequiresAccountNumber = false,
            deleteRequiresEmailCode = false,
            deleteStepUpEnforced = false,
            deleteEmailCodeSent = false,
            deleteEmailCodeSentTo = null,
            isSendingDeleteCode = false,
        )
    }

    /**
     * The user has read the post-deletion notice: the plain confirmation, or
     * the "your store subscription is still billing" one, which also says the
     * account was deleted. Either way it is shown once.
     */
    fun dismissAccountDeletedNotice() {
        _uiState.value = _uiState.value.copy(
            accountDeleted = false,
            storeSubscriptionsStillBilling = emptyList(),
        )
    }

    fun clearError() {
        _uiState.value = _uiState.value.copy(error = null)
    }

    /** Cancel 2FA challenge and return to the email/password form */
    fun cancelTwoFactor() {
        _uiState.value = _uiState.value.copy(
            requiresTwoFactor = false,
            challengeToken = null,
            error = null,
        )
    }
}
