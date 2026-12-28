package app.birdo.vpn.data.repository

import androidx.annotation.PluralsRes
import androidx.annotation.StringRes
import app.birdo.vpn.R
import app.birdo.vpn.billing.StoreLinkRefusal
import app.birdo.vpn.utils.InputValidator
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import java.io.IOException
import java.io.InterruptedIOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.security.cert.CertificateException
import javax.net.ssl.SSLException

/**
 * Why an API call failed, decided ONCE, where the HTTP status, the error body or
 * the exception was actually seen.
 *
 * Callers branch on this, never on the wording of [ApiResult.Error.message]:
 * the message is copy and may change, the reason is the contract. It exists
 * because every caller used to re-derive the cause by substring-matching raw
 * bodies and `Throwable.message`, which is how "Login failed: {"statusCode":500,…}"
 * and "Unable to resolve host "api.birdo.app"" reached the screen.
 */
enum class FailureReason {
    /** No usable network at all (DNS could not resolve the API host). */
    OFFLINE,
    /** The API could not be reached, or stopped answering mid-call. */
    UNREACHABLE,
    /** TLS or certificate-pin failure: a captive portal, a proxy, or an outdated pin set. */
    SECURE_CONNECTION,
    /** The refresh token is dead; the user has to sign in again. */
    SESSION_EXPIRED,
    RATE_LIMITED,
    /** HTTP 426: this build is below the support floor. */
    UPDATE_REQUIRED,
    /** The plan's device cap is reached. */
    DEVICE_LIMIT,
    /** Buying in a store: a subscription bought somewhere else still renews, so a second one would bill twice. */
    SUBSCRIBED_ELSEWHERE,
    /** 5xx, or a refresh that could not reach a verdict. The session is intact. */
    SERVER_UNAVAILABLE,
    /** Sign-in: the credentials were wrong. Delete: the confirmation password was wrong. */
    INVALID_CREDENTIALS,
    ACCOUNT_LOCKED,
    /** Banned or suspended. The server deliberately says one uniform sentence for both. */
    ACCOUNT_BLOCKED,
    /** 2FA: the code was rejected. */
    INVALID_CODE,
    /** 2FA: the challenge from the password step expired or was already used. */
    CHALLENGE_EXPIRED,
    /** Delete: the account has 2FA and the request carried no code (item 85). */
    TWO_FACTOR_REQUIRED,
    /** Delete (MR-179): an anonymous account must re-enter its 24-digit number. */
    ACCOUNT_NUMBER_REQUIRED,
    /** Delete (MR-179): the number typed is not this account's. */
    ACCOUNT_NUMBER_INVALID,
    /** Delete (MR-179): an SSO account must enter the code e-mailed to it. */
    EMAIL_CODE_REQUIRED,
    /** Delete (MR-179): the e-mailed code is wrong, spent or expired. */
    EMAIL_CODE_INVALID,
    /** A refusal the server explained in its own words (see [ApiErrorMapper]). */
    REFUSED,
    /** A response we could not make sense of. */
    UNEXPECTED,
}

/**
 * MR-3300: why the SERVER ended this session, when it says so. A refresh's 401
 * carries one of these codes in `error` (birdo-web backend/contract/README.md,
 * "Device-limit notices"); every other 401 carries none, and so does a session that
 * ran out or was ended elsewhere. Told by the code, never by the wording. A
 * code this build does not know reads as none: the plain expiry sentence.
 */
enum class SignedOutReason(internal val wire: String, @get:StringRes val text: Int) {
    /** A newer sign-in took the account past its plan's limit on signed-in apps. */
    SESSION_LIMIT("signed_out_session_limit", R.string.error_signed_out_session_limit),
    /** Another device of the account kept the free plan's one connection. */
    DEVICE_CONFLICT("signed_out_device_conflict", R.string.error_signed_out_device_conflict),
    ;

    companion object {
        /** The reason in the raw body of a refresh's 401, or null when it names none. */
        fun ofRefusal(rawBody: String?): SignedOutReason? {
            val error = ApiErrorMapper.parseEnvelope(rawBody)?.error ?: return null
            return entries.firstOrNull { it.wire == error }
        }
    }
}

/**
 * Which call a failure came from. The same status means different things on
 * different routes: a 401 from `/auth/login` is a wrong password, a 401 from
 * `/gdpr/delete` with "Incorrect password" is a wrong confirmation, and a 401
 * anywhere else is a dead session.
 */
enum class ErrorContext {
    GENERAL,
    SIGN_IN,
    ANONYMOUS_SIGN_IN,
    ANONYMOUS_REGISTER,
    TWO_FACTOR,
    DELETE_ACCOUNT,
}

/**
 * Resolves the app's copy from strings.xml for code that runs outside Compose:
 * [ApiErrorMapper], the Play rail, the view models. The seam keeps them plain
 * JVM classes under unit test. The app binds it to the application's resources
 * (NetworkModule); JVM tests bind it to the shipped strings.xml (`StringsXml`),
 * so an assertion about wording is an assertion about what ships.
 */
interface StringLookup {
    /** `Context.getString(id, *args)`; with no [args] the text is returned as written. */
    fun get(@StringRes id: Int, vararg args: Any): String

    /** `Resources.getQuantityString(id, count, *args)`. */
    fun plural(@PluralsRes id: Int, count: Int, vararg args: Any): String
}

/**
 * The parts of the backend's error envelope a client may use.
 *
 * GlobalExceptionFilter emits `{statusCode, message, error?, details?}`, where
 * `message` is a string for a thrown HttpException and an ARRAY for a
 * validation failure. The iOS client decodes the same envelope
 * (APIClient.swift, APIErrorBody); Android used to hand the raw body to the UI.
 * [error] is usually a reason phrase, but the deletion routes put a code there
 * (`two_factor_required`, ACCOUNT-API-2026-10-01).
 */
internal data class ErrorEnvelope(
    val message: String?,
    val code: String?,
    val error: String? = null,
    /** `details.pow.op` when the server names one (`login` or `signup`); null when the refusal carries no `pow` member. */
    val powOp: String? = null,
)

/**
 * THE one place an API failure becomes words on the screen.
 *
 * Every string it returns comes from strings.xml, is a whole sentence, and is
 * safe to show: no JSON, no exception text, no hostnames. The server's own
 * sentence is kept only where the canonical copy says so (a refusal it
 * explained, such as a port that is already forwarded or a node at capacity),
 * and only when it reads as a sentence rather than a reason phrase or a body.
 */
class ApiErrorMapper(private val strings: StringLookup) {

    /**
     * A non-2xx response. [rawBody] is the error body, read once by the caller.
     *
     * The envelope's `error` is decoded to a [ConnectErrorCode] first. A code
     * the contract marks retryable is "come back shortly" on any route and at
     * any status: never a wrong password, a plan or a dead session. Anything
     * else, including a code this build does not know, falls through to the
     * per-context rules below, which classify by status as they always have.
     */
    fun fromResponse(
        status: Int,
        rawBody: String?,
        context: ErrorContext,
        @StringRes fallback: Int,
    ): ApiResult.Error {
        val envelope = parseEnvelope(rawBody)
        val serverCode = ConnectErrorCode.fromWire(envelope?.error)
        val server = envelope?.message?.takeIf(::isPresentable)
        val (reason, message) = when {
            // The backend could not hand the session's pre-shared key to the
            // relay safely just now. A temporary server-side condition that
            // every location shares, so the copy says to wait, not to switch.
            serverCode == ConnectErrorCode.PSK_DELIVERY_UNAVAILABLE ->
                FailureReason.SERVER_UNAVAILABLE to strings.get(R.string.error_secure_setup_unavailable)
            serverCode.retryable -> FailureReason.SERVER_UNAVAILABLE.withText()
            // MR-2220: new accounts are not accepted from this country. Told by
            // the typed `details.code` on a 403, never by wording, and shown as
            // the server wrote it. No other 403 takes this branch.
            isCountryRefusal(status, envelope, context) ->
                FailureReason.REFUSED to envelope!!.message!!.trim()
            // MR-2210: the password was right but the e-mail address was never
            // verified. Same rule: the typed code on a 403, the server's
            // sentence when it is presentable, else the app's own words.
            isEmailNotVerified(status, envelope, context) ->
                FailureReason.REFUSED to
                    (server ?: strings.get(R.string.error_email_not_verified))
            // The code decides; the server's own sentence can name the website.
            status == 409 && envelope?.code?.endsWith(CODE_SUBSCRIPTION_ACTIVE) == true ->
                FailureReason.SUBSCRIBED_ELSEWHERE.withText()
            else -> when (context) {
                ErrorContext.SIGN_IN, ErrorContext.ANONYMOUS_SIGN_IN ->
                    signIn(status, server, anonymous = context == ErrorContext.ANONYMOUS_SIGN_IN)
                ErrorContext.TWO_FACTOR -> twoFactor(status, server)
                ErrorContext.ANONYMOUS_REGISTER -> anonymousRegister(status, server)
                ErrorContext.DELETE_ACCOUNT -> deleteAccount(status, server, envelope?.error)
                ErrorContext.GENERAL -> general(status, server, fallback)
            }
        }
        return ApiResult.Error(message, status, reason, serverCode = serverCode)
    }

    private fun isCountryRefusal(status: Int, envelope: ErrorEnvelope?, context: ErrorContext): Boolean =
        status == 403 && envelope?.code == CODE_REGISTRATION_COUNTRY_NOT_ALLOWED &&
            (context == ErrorContext.ANONYMOUS_REGISTER || context == ErrorContext.SIGN_IN) &&
            envelope.message?.let { isPresentable(it, REGISTRATION_REFUSAL_MAX_LENGTH) } == true

    private fun isEmailNotVerified(status: Int, envelope: ErrorEnvelope?, context: ErrorContext): Boolean =
        status == 403 && envelope?.code == CODE_EMAIL_NOT_VERIFIED &&
            (context == ErrorContext.SIGN_IN || context == ErrorContext.TWO_FACTOR)

    /**
     * A call that threw. Classified by exception TYPE, never by its message:
     * the message is the resolver's or the TLS stack's text, which is what
     * users used to be shown verbatim.
     */
    fun fromException(e: Throwable): ApiResult.Error {
        val reason = when (e) {
            // DoH throws UnknownHostException carrying only the bare hostname,
            // the system resolver "Unable to resolve host …": both mean no DNS,
            // which on a phone almost always means no network.
            is UnknownHostException -> FailureReason.OFFLINE
            is SocketTimeoutException -> FailureReason.UNREACHABLE
            // OkHttp's callTimeout surfaces as a bare InterruptedIOException("timeout").
            is InterruptedIOException -> FailureReason.UNREACHABLE
            is ConnectException, is NoRouteToHostException, is SocketException -> FailureReason.UNREACHABLE
            // Pin mismatch (SSLPeerUnverifiedException) and handshake failures.
            is SSLException, is CertificateException -> FailureReason.SECURE_CONNECTION
            is IOException -> FailureReason.UNREACHABLE
            else -> FailureReason.UNEXPECTED
        }
        return ApiResult.Error(textFor(reason), 0, reason)
    }

    /** The refresh token was rejected: the caller treats this as signed out. */
    fun sessionExpired(): ApiResult.Error =
        ApiResult.Error(textFor(FailureReason.SESSION_EXPIRED), 401, FailureReason.SESSION_EXPIRED)

    /**
     * The refresh could not reach a verdict (5xx, timeout, or a sign-out landed
     * mid-flight). NOT a 401, so nothing downstream signs the user out over it.
     */
    fun temporarilyUnavailable(): ApiResult.Error =
        ApiResult.Error(textFor(FailureReason.SERVER_UNAVAILABLE), 503, FailureReason.SERVER_UNAVAILABLE)

    /** A 2xx body that could not be used (missing tokens, an empty body where one was required). */
    fun unexpected(): ApiResult.Error =
        ApiResult.Error(textFor(FailureReason.UNEXPECTED), 0, FailureReason.UNEXPECTED)

    /**
     * MR-179 hold fallback (birdo-web #883): the refusals of a deletion with
     * `stepUpMethod: "hold"` that mean more than the deletion mapping says.
     * Told apart by status AND `error`, never by wording; null for any other
     * answer, which the deletion mapping keeps. Nothing was filed or deleted
     * in any of them.
     *  - 409 `hold_unavailable`: the hold is switched off, or the request could
     *    not be tied to a signed-in session ("sign in to the app again"). The
     *    server's own sentence says which.
     *  - 429 `too_many_attempts`: past 3 holds a day ("try again tomorrow"), or
     *    the step-up's own limiter. The server's sentence says how long.
     *  - 503 `step_up_unavailable`: the server could not check; try again.
     */
    fun deletionHold(status: Int, rawBody: String?): ApiResult.Error? {
        val envelope = parseEnvelope(rawBody) ?: return null
        val server = envelope.message?.trim()?.takeIf { isPresentable(it, HOLD_REFUSAL_MAX_LENGTH) }
        return when {
            status == 409 && envelope.error == ERROR_HOLD_UNAVAILABLE ->
                ApiResult.Error(server ?: strings.get(R.string.delete_hold_unavailable), status, FailureReason.REFUSED)
            status == 429 && envelope.error == ERROR_TOO_MANY_ATTEMPTS ->
                ApiResult.Error(server ?: textFor(FailureReason.RATE_LIMITED), status, FailureReason.RATE_LIMITED)
            status == 503 && envelope.error == ERROR_STEP_UP_UNAVAILABLE ->
                ApiResult.Error(strings.get(R.string.delete_hold_failed), status, FailureReason.SERVER_UNAVAILABLE)
            else -> null
        }
    }

    /**
     * A connect the server REFUSED inside a 200 (`{success: false, message}`).
     *
     * That is how the backend reports a full device cap (vpn.service.ts:
     * "Device limit reached (5 devices for OPERATIVE plan)"), so the refusal
     * never passes through [fromResponse]. The cap gets the canonical sentence,
     * which says what to do about it; any other explained refusal ("at
     * capacity") keeps the server's words.
     *
     * MR-139: the cap is told by [refusalReason] (`device_limit`), whatever
     * the wording. A refusal with no reason, or one newer than this build
     * ([ConnectRefusalReason.fromWire] null), is told by its wording as before
     * (older servers send none).
     */
    fun connectRefusal(serverMessage: String?, refusalReason: String? = null): Pair<FailureReason, String> {
        val reason = ConnectRefusalReason.fromWire(refusalReason)
        return when {
            reason == ConnectRefusalReason.DEVICE_LIMIT ->
                FailureReason.DEVICE_LIMIT to textFor(FailureReason.DEVICE_LIMIT)
            reason == null && serverMessage != null &&
                serverMessage.trim().startsWith("Device limit reached", ignoreCase = true) ->
                FailureReason.DEVICE_LIMIT to textFor(FailureReason.DEVICE_LIMIT)
            // MR-2221: the restriction's sentence is about 450 characters and says
            // what to do, so for this reason alone the ceiling is higher. Every
            // other rule of isPresentable still applies.
            reason == ConnectRefusalReason.ACCOUNT_RESTRICTED ->
                FailureReason.REFUSED to (
                    serverMessage?.takeIf { isPresentable(it, RESTRICTION_MAX_LENGTH) }?.trim()
                        ?: strings.get(R.string.error_account_restricted)
                    )
            serverMessage != null && isPresentable(serverMessage) ->
                FailureReason.REFUSED to serverMessage.trim()
            else -> FailureReason.UNEXPECTED to strings.get(R.string.error_connect_failed)
        }
    }

    /**
     * A Play purchase the server did not link: its own sentence when it wrote a
     * showable one, otherwise the refusal's copy from strings.xml.
     */
    fun storeRefusal(kind: StoreLinkRefusal, serverMessage: String?): String =
        InputValidator.sanitizeErrorMessage(serverMessage, strings.get(kind.fallbackMessageRes))

    // ── Per-context rules ──────────────────────────────────────────────────

    private fun general(status: Int, server: String?, @StringRes fallback: Int): Pair<FailureReason, String> =
        when {
            status == 401 -> FailureReason.SESSION_EXPIRED.withText()
            status == 426 -> FailureReason.UPDATE_REQUIRED.withText()
            status == 429 -> FailureReason.RATE_LIMITED.withText()
            status >= 500 -> FailureReason.SERVER_UNAVAILABLE.withText()
            server != null -> FailureReason.REFUSED to server
            else -> FailureReason.REFUSED to strings.get(fallback)
        }

    /**
     * The backend answers 401 for three different situations and only its
     * sentence tells them apart: a wrong password ("Invalid credentials"), a
     * lockout ("Too many failed login attempts" / "Account locked …" /
     * "Account is locked") and a ban or suspension ("Unable to sign in. Please
     * contact support."). Reporting all three as a wrong password told a
     * locked-out user to keep retyping, so the specific sentences are matched
     * first and the bare 401 only as the last resort. "failed" matters: the
     * 429 body "Too many login attempts, please try later" is the IP rate
     * limit, a different condition with a different remedy.
     */
    private fun signIn(status: Int, server: String?, anonymous: Boolean): Pair<FailureReason, String> {
        val lower = server?.lowercase().orEmpty()
        return when {
            "unable to sign in" in lower -> FailureReason.ACCOUNT_BLOCKED.withText()
            "account locked" in lower || "account is locked" in lower ||
                "too many failed login attempts" in lower -> FailureReason.ACCOUNT_LOCKED.withText()
            status == 429 -> FailureReason.RATE_LIMITED.withText()
            status == 426 -> FailureReason.UPDATE_REQUIRED.withText()
            status >= 500 -> FailureReason.SERVER_UNAVAILABLE.withText()
            "invalid credentials" in lower || status == 401 -> FailureReason.INVALID_CREDENTIALS to strings.get(
                if (anonymous) R.string.error_invalid_account_number else R.string.error_invalid_credentials,
            )
            server != null -> FailureReason.REFUSED to server
            else -> FailureReason.REFUSED to strings.get(R.string.error_sign_in_failed)
        }
    }

    /**
     * Both a wrong code and a dead challenge are 401s (two-factor.controller.ts:
     * "Invalid verification code" vs "Invalid or expired verification
     * session"); a malformed challenge is a 400 from the validation pipe. Only
     * the wrong code is the user's to fix by retyping.
     */
    private fun twoFactor(status: Int, server: String?): Pair<FailureReason, String> {
        val lower = server?.lowercase().orEmpty()
        return when {
            status == 429 -> FailureReason.RATE_LIMITED.withText()
            status >= 500 -> FailureReason.SERVER_UNAVAILABLE.withText()
            "expired" in lower || "verification session" in lower || "challenge" in lower ->
                FailureReason.CHALLENGE_EXPIRED.withText()
            status == 401 || status == 400 -> FailureReason.INVALID_CODE.withText()
            server != null -> FailureReason.REFUSED to server
            else -> FailureReason.REFUSED to strings.get(R.string.error_two_factor_failed)
        }
    }

    /**
     * `POST /auth/register/anonymous` has TWO rate limits behind one 429 and
     * the body says which fired: 3 per network per hour ("from this network")
     * and 5 per device per 24 h ("from this device"). The remedies differ by a
     * day, so they are never collapsed into "please wait a moment". iOS makes
     * the same split (GuestAccess.swift).
     */
    private fun anonymousRegister(status: Int, server: String?): Pair<FailureReason, String> {
        val lower = server?.lowercase().orEmpty()
        return when {
            "from this device" in lower ->
                FailureReason.RATE_LIMITED to strings.get(R.string.error_anon_register_device_limit)
            "from this network" in lower || status == 429 ->
                FailureReason.RATE_LIMITED to strings.get(R.string.error_anon_register_network_limit)
            status >= 500 -> FailureReason.SERVER_UNAVAILABLE.withText()
            server != null -> FailureReason.REFUSED to server
            else -> FailureReason.REFUSED to strings.get(R.string.error_anon_register_failed)
        }
    }

    /**
     * gdpr.controller.ts answers a wrong confirmation password with 401
     * "Incorrect password". An account with 2FA must also send its code (item
     * 85): a 403 whose `error` is `two_factor_required` (none sent) or
     * `two_factor_invalid` (wrong). Classified by that field, never by the
     * message, as the contract says.
     */
    private fun deleteAccount(status: Int, server: String?, error: String?): Pair<FailureReason, String> {
        val lower = server?.lowercase().orEmpty()
        return when {
            error == ERROR_TWO_FACTOR_REQUIRED -> FailureReason.TWO_FACTOR_REQUIRED.withText()
            error == ERROR_TWO_FACTOR_INVALID -> FailureReason.INVALID_CODE.withText()
            // MR-179: the step-up refusals, by `error`. Not the message: an
            // older server's wording differs, and a 429 `too_many_attempts`
            // falls through to RATE_LIMITED below.
            error == ERROR_ACCOUNT_NUMBER_REQUIRED -> FailureReason.ACCOUNT_NUMBER_REQUIRED.withText()
            error == ERROR_ACCOUNT_NUMBER_INVALID -> FailureReason.ACCOUNT_NUMBER_INVALID.withText()
            error == ERROR_EMAIL_CODE_REQUIRED -> FailureReason.EMAIL_CODE_REQUIRED.withText()
            error == ERROR_EMAIL_CODE_INVALID -> FailureReason.EMAIL_CODE_INVALID.withText()
            (status == 401 || status == 403) && "password" in lower ->
                FailureReason.INVALID_CREDENTIALS to strings.get(R.string.error_incorrect_password)
            status == 401 -> FailureReason.SESSION_EXPIRED.withText()
            status == 429 -> FailureReason.RATE_LIMITED.withText()
            status >= 500 -> FailureReason.SERVER_UNAVAILABLE.withText()
            server != null -> FailureReason.REFUSED to server
            else -> FailureReason.REFUSED to strings.get(R.string.error_delete_failed)
        }
    }

    // ── Copy ───────────────────────────────────────────────────────────────

    private fun FailureReason.withText(): Pair<FailureReason, String> = this to textFor(this)

    /** The canonical sentence for a reason that has one (P1-parity "Key errors"). */
    private fun textFor(reason: FailureReason): String = strings.get(
        when (reason) {
            FailureReason.OFFLINE -> R.string.error_offline
            FailureReason.UNREACHABLE -> R.string.error_unreachable
            FailureReason.SECURE_CONNECTION -> R.string.error_secure_connection
            FailureReason.SESSION_EXPIRED -> R.string.error_session_expired
            FailureReason.RATE_LIMITED -> R.string.error_rate_limited
            FailureReason.UPDATE_REQUIRED -> R.string.error_update_required
            FailureReason.DEVICE_LIMIT -> R.string.error_device_limit
            FailureReason.SUBSCRIBED_ELSEWHERE -> R.string.subscription_managed_elsewhere
            FailureReason.SERVER_UNAVAILABLE -> R.string.error_server_unavailable
            FailureReason.INVALID_CREDENTIALS -> R.string.error_invalid_credentials
            FailureReason.ACCOUNT_LOCKED -> R.string.error_account_locked
            FailureReason.ACCOUNT_BLOCKED -> R.string.error_account_blocked
            FailureReason.INVALID_CODE -> R.string.error_invalid_code
            FailureReason.CHALLENGE_EXPIRED -> R.string.error_challenge_expired
            FailureReason.TWO_FACTOR_REQUIRED -> R.string.delete_dialog_2fa_required
            FailureReason.ACCOUNT_NUMBER_REQUIRED -> R.string.delete_dialog_account_number_required
            FailureReason.ACCOUNT_NUMBER_INVALID -> R.string.delete_dialog_account_number_invalid
            FailureReason.EMAIL_CODE_REQUIRED -> R.string.delete_dialog_email_code_required
            FailureReason.EMAIL_CODE_INVALID -> R.string.delete_dialog_email_code_invalid
            FailureReason.REFUSED, FailureReason.UNEXPECTED -> R.string.error_unexpected
        },
    )

    internal companion object {
        private val json = Json { ignoreUnknownKeys = true; isLenient = true }

        /** `details.code` of the 403 a sign-up from a country that is not accepted gets (birdo-web registration gate). */
        private const val CODE_REGISTRATION_COUNTRY_NOT_ALLOWED = "registration_country_not_allowed"

        /** `details.code` of the 403 a sign-in on a never-verified e-mail account gets (MR-2210). */
        private const val CODE_EMAIL_NOT_VERIFIED = "email_not_verified"

        /**
         * How `details.code` ends in the 409 that `/purchase-token` answers while another subscription renews: WEB_ for one
         * bought on the website, STORE_ for one from the other app store (birdo-web's store-entitlement.writer.ts).
         */
        private const val CODE_SUBSCRIPTION_ACTIVE = "_SUBSCRIPTION_ACTIVE"
        private const val REGISTRATION_REFUSAL_MAX_LENGTH = 500

        /** The longest `account_restricted` message shown whole (the server's is about 454). */
        const val RESTRICTION_MAX_LENGTH = 1000

        /** The deletion routes' `error` codes for an account with 2FA (ACCOUNT-API-2026-10-01, item 85). */
        private const val ERROR_TWO_FACTOR_REQUIRED = "two_factor_required"
        private const val ERROR_TWO_FACTOR_INVALID = "two_factor_invalid"

        /** MR-179: the step-up `error` codes (birdo-web deletion-step-up.ts). */
        private const val ERROR_ACCOUNT_NUMBER_REQUIRED = "account_number_required"
        private const val ERROR_ACCOUNT_NUMBER_INVALID = "account_number_invalid"
        private const val ERROR_EMAIL_CODE_REQUIRED = "email_code_required"
        private const val ERROR_EMAIL_CODE_INVALID = "email_code_invalid"

        /** MR-179 hold fallback: the hold's own refusals (birdo-web deletion-step-up.ts, #883). */
        private const val ERROR_HOLD_UNAVAILABLE = "hold_unavailable"
        private const val ERROR_TOO_MANY_ATTEMPTS = "too_many_attempts"
        private const val ERROR_STEP_UP_UNAVAILABLE = "step_up_unavailable"

        /** The hold's sentences run longer than a refusal usually does ("…sign in to the app again…"). */
        private const val HOLD_REFUSAL_MAX_LENGTH = 300

        /**
         * Nest's default messages are the HTTP reason phrase ("Bad Request",
         * "Unauthorized"). They name the status, not the problem, so they are
         * never shown; the caller's own fallback says more.
         */
        private val reasonPhrases = setOf(
            "bad request", "unauthorized", "forbidden", "not found", "conflict", "gone",
            "unprocessable entity", "too many requests", "internal server error",
            "service unavailable", "bad gateway", "gateway timeout", "http exception",
            "validation failed",
        )

        /**
         * Reads `{message, details.code, error}` from a Nest error body. `message` may be
         * a string or, for validation failures, an array of strings (joined).
         * Anything that is not a JSON object yields null — an HTML 502 page from
         * the edge is not an envelope, and nothing in it is shown.
         */
        fun parseEnvelope(raw: String?): ErrorEnvelope? {
            if (raw.isNullOrBlank()) return null
            val root = runCatching { json.parseToJsonElement(raw) }.getOrNull() as? JsonObject ?: return null
            val message = when (val m = root["message"]) {
                is JsonPrimitive -> m.contentOrNull
                is JsonArray -> m.mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
                    .takeIf { it.isNotEmpty() }?.joinToString("; ")
                else -> null
            }
            val code = ((root["details"] as? JsonObject)?.get("code") as? JsonPrimitive)?.contentOrNull
            val error = (root["error"] as? JsonPrimitive)?.contentOrNull
            val powOp = (((root["details"] as? JsonObject)?.get("pow") as? JsonObject)?.get("op") as? JsonPrimitive)?.contentOrNull
            return ErrorEnvelope(message, code, error, powOp)
        }

        /** Whether a server sentence can be shown as-is. */
        fun isPresentable(text: String, maxLength: Int = 200): Boolean {
            val t = text.trim()
            if (t.isEmpty() || t.length > maxLength) return false
            if (t.startsWith("{") || t.startsWith("[") || '<' in t) return false
            if ("Exception" in t || "\tat " in t || "stackTrace" in t) return false
            return t.lowercase().trimEnd('.') !in reasonPhrases
        }
    }
}
