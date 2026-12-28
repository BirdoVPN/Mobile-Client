package app.birdo.vpn.data.auth

import android.content.Context
import android.util.Base64
import android.util.Log
import androidx.annotation.VisibleForTesting
import app.birdo.vpn.security.AesGcmSealer
import app.birdo.vpn.security.AndroidKeystoreKeySource
import app.birdo.vpn.security.InMemorySecureStore
import app.birdo.vpn.security.KeystoreSecureStore
import app.birdo.vpn.security.LegacyEncryptedPrefsLeftover
import app.birdo.vpn.security.LegacyLeftover
import app.birdo.vpn.security.SecureStore
import dagger.hilt.android.qualifiers.ApplicationContext
import org.json.JSONObject
import java.io.File
import javax.inject.Inject
import javax.inject.Singleton

/**
 * Secure token storage — the Android twin of the desktop client's Windows
 * Credential Manager and the iOS Keychain.
 *
 * Values live in a plain SharedPreferences file (`birdo_vpn_secure_v2`) where
 * every value is sealed with an Android Keystore AES-256-GCM key
 * ([KeystoreSecureStore]); the key never leaves the Keystore. This replaced
 * androidx.security's deprecated EncryptedSharedPreferences. Releases 1.4.28
 * to 1.4.34 migrated that file in place, once; since MR-958 the library is
 * gone and what an older install still holds is deleted unread
 * ([discardLegacyStore]): that user signs in again.
 *
 * Includes recovery logic for Android Keystore corruption — a known issue on
 * Samsung devices (Knox key rotation, OS updates) where the key cannot be used
 * at all. Without it the Hilt singleton init threw and the app crashed on
 * launch; with it the user is logged out and the app opens.
 */
@Singleton
class TokenManager @VisibleForTesting internal constructor(
    private val backend: Backend,
) {
    @Inject
    constructor(@ApplicationContext context: Context) : this(AndroidBackend(context))

    /**
     * What the manager needs from the platform: a way to open the sealed store
     * (throwing if the Keystore cannot be used), a way to wipe it after a
     * corruption, and the pre-1.4.28 store to delete if it is still on disk.
     */
    interface Backend {
        @Throws(Exception::class)
        fun open(): SecureStore

        /** Delete the Keystore key and the v2 file so [open] starts from scratch. */
        fun reset()

        val legacy: LegacyLeftover
    }

    companion object {
        private const val TAG = "TokenManager"

        /** MR-2532: an access token this close to its `exp` is not presented at sign-out. */
        const val ACCESS_TOKEN_SKEW_SECONDS = 30L
        internal const val PREFS_NAME_V2 = "birdo_vpn_secure_v2"
        internal const val KEY_ALIAS_V2 = "birdo_secure_store_v2"
        internal const val LEGACY_PREFS_NAME = "birdo_vpn_secure_prefs"
        internal const val LEGACY_MASTER_KEY_ALIAS = "_birdo_master_key_"
        private const val KEY_ACCESS_TOKEN = "access_token"
        private const val KEY_REFRESH_TOKEN = "refresh_token"
        /**
         * A1-041: where builds before 2026-10-01 persisted each connect's
         * WireGuard private key. Nothing ever read it back (the key lives in
         * memory for its session only); any copy left on disk is purged at
         * start-up.
         */
        @VisibleForTesting
        internal const val LEGACY_KEY_WG_PRIVATE_KEY = "wireguard_private_key"
        private const val KEY_LAST_KEY_ID = "last_key_id"
        private const val KEY_PENDING_ANON_ID = "pending_anonymous_id"
        private const val KEY_HOLD_FILED_HERE = "deletion_hold_filed_here"
        /** Maximum sane token length — prevents storage of garbage data */
        private const val MAX_TOKEN_LENGTH = 4096
    }

    /** True when Keystore recovery failed and we fell back to non-persistent storage. */
    @Volatile
    private var usingInsecureFallback = false

    /**
     * Mutable so that tryMigrateToEncrypted() can swap back from the in-memory
     * fallback to the Keystore-backed store after a recovery.
     */
    @Volatile
    private var store: SecureStore = openWithRecovery().also(::purgeWireGuardKey)

    /** A1-041: a session key at rest with no reader is a secret kept for nothing. */
    private fun purgeWireGuardKey(store: SecureStore) {
        try {
            if (store.contains(LEGACY_KEY_WG_PRIVATE_KEY)) store.remove(LEGACY_KEY_WG_PRIVATE_KEY, commit = true)
        } catch (e: Exception) {
            Log.w(TAG, "could not purge the legacy WireGuard key — retried on the next start", e)
        }
    }

    /** Test seam: whether a WireGuard private key is at rest. */
    @VisibleForTesting
    internal fun holdsWireGuardKey(): Boolean = store.contains(LEGACY_KEY_WG_PRIVATE_KEY)

    private fun openWithRecovery(): SecureStore {
        discardLegacyStore()
        val opened = try {
            backend.open()
        } catch (e: Exception) {
            Log.e(TAG, "secure store failed to open — recovering from Keystore corruption", e)
            backend.reset()
            try {
                backend.open()
            } catch (e2: Exception) {
                Log.e(TAG, "Recovery failed — using empty in-memory store (user must re-login)", e2)
                usingInsecureFallback = true
                // F-15: never fall back to plaintext SharedPreferences. A
                // WireGuard private key in plaintext XML is unacceptable; an
                // empty in-memory store that forces a re-login is not.
                return InMemorySecureStore()
            }
        }
        return opened
    }

    /**
     * MR-958: the pre-1.4.28 EncryptedSharedPreferences file cannot be read
     * since androidx.security:security-crypto left the build. An install that
     * skipped every release carrying the one-shot migration (1.4.28 to 1.4.34)
     * still has it: delete it and its master key unread, whatever state the
     * Keystore is in. The v2 store is never touched, so a session that already
     * migrated is kept. Must never take the app down with it.
     */
    private fun discardLegacyStore() {
        try {
            if (backend.legacy.present()) {
                Log.i(TAG, "pre-1.4.28 secure prefs found — deleting them unread (the user signs in again)")
                backend.legacy.discard()
            }
        } catch (e: Exception) {
            Log.w(TAG, "could not delete the pre-1.4.28 secure prefs — retried on the next start", e)
        }
    }

    // ── Access Token ─────────────────────────────────────────────

    fun getAccessToken(): String? = store.get(KEY_ACCESS_TOKEN)

    fun setAccessToken(token: String) {
        require(token.length <= MAX_TOKEN_LENGTH) { "Access token exceeds max length" }
        store.put(KEY_ACCESS_TOKEN, token)
    }

    // ── Refresh Token ────────────────────────────────────────────

    fun getRefreshToken(): String? = store.get(KEY_REFRESH_TOKEN)

    fun setRefreshToken(token: String) {
        require(token.length <= MAX_TOKEN_LENGTH) { "Refresh token exceeds max length" }
        // commit: a refresh token is single-use server-side — losing this write
        // to a process kill replays the consumed token and trips theft detection.
        store.put(KEY_REFRESH_TOKEN, token, commit = true)
    }

    // ── Token Pair ───────────────────────────────────────────────

    fun setTokens(accessToken: String, refreshToken: String) {
        require(accessToken.length <= MAX_TOKEN_LENGTH) { "Access token exceeds max length" }
        require(refreshToken.length <= MAX_TOKEN_LENGTH) { "Refresh token exceeds max length" }
        // If we were on the insecure fallback, try to migrate back to encrypted storage
        if (usingInsecureFallback) {
            tryMigrateToEncrypted()
        }
        // commit (synchronous) instead of apply — the caller reads tokens
        // immediately after this call (e.g. fetchProfileAfterLogin), so the
        // write must be visible before we return.
        //
        // ONE write (MR-3126): a process kill between two would leave the new
        // access token beside the old refresh token, which the server has
        // consumed. Presenting that one later reads as theft.
        store.putAll(mapOf(KEY_ACCESS_TOKEN to accessToken, KEY_REFRESH_TOKEN to refreshToken), commit = true)
    }

    // ── WireGuard Key ────────────────────────────────────────────
    //
    // Not stored (A1-041). Each connect mints a fresh X25519 pair in
    // BirdoRepository.connectVpn and hands the private half to the service in
    // memory; it was also written here on every connect and never read.

    // NOTE: the "last server" concept lives in AppPreferences.lastServerId
    // (key "last_server_id") — the getLastServer/setLastServer pair that used
    // to sit here was a second, never-read store of the same idea (multi-hop
    // connects never wrote it), removed as a single-source-of-truth trap.

    // ── Last Key ID (for disconnect) ─────────────────────────────

    fun getLastKeyId(): String? = store.get(KEY_LAST_KEY_ID)

    fun setLastKeyId(keyId: String) {
        store.put(KEY_LAST_KEY_ID, keyId)
    }

    /** Clear after disconnect so heartbeats stop carrying a stale key id. */
    fun clearLastKeyId() {
        store.remove(KEY_LAST_KEY_ID)
    }

    // ── Pending anonymous ID (created, not yet acknowledged) ─────
    //
    // A freshly minted anonymous account's 24-digit ID is the account's ONLY
    // credential — there is no email and no reset path — and the server returns
    // it exactly once, in the POST /auth/anonymous/register response. The
    // register call also stores tokens, so a process death between "account
    // created" and "user has written the ID down" used to leave the app silently
    // logged in to an account whose ID nobody had ever seen: the next token
    // clear (reinstall, storage wipe, Keystore corruption) destroyed the account
    // permanently.
    //
    // Parking the ID here — the same sealed store as the tokens it was issued
    // alongside, mirroring the iOS Keychain — means a config change or a
    // process kill mid-dialog re-surfaces the "save your ID" step on next launch
    // instead of swallowing it. It is deliberately NOT plaintext prefs: this
    // string authenticates the account, exactly like the refresh token.

    /** The minted ID the user has not yet confirmed saving, or null. */
    fun getPendingAnonymousId(): String? = store.get(KEY_PENDING_ANON_ID)

    /**
     * Park a freshly minted ID until the user acknowledges it. commit rather
     * than apply: the very next thing that happens is the ID being shown to a
     * user who may kill the app a moment later, so the write has to already be
     * on disk — an async apply could still be in flight.
     */
    fun setPendingAnonymousId(anonymousId: String) {
        store.put(KEY_PENDING_ANON_ID, anonymousId, commit = true)
    }

    /** Called once the user has confirmed they saved the ID. */
    fun clearPendingAnonymousId() {
        store.remove(KEY_PENDING_ANON_ID, commit = true)
    }

    // ── The deletion hold this session filed (MR-179, review of #616) ──
    //
    // The server voids a held deletion when the session that FILED it ends,
    // and only then: a hold filed on the website (no session) or by another
    // device survives a sign-out here. So "signing out cancels it" is true
    // only for the hold whose id is kept here. It lives beside the tokens
    // because it belongs to them: [clearAll] (sign-out, a dead refresh, an
    // erasure) drops it with the session it describes.

    /** The pending-change id of the deletion hold this session filed, or null. */
    fun getDeletionHoldFiledHere(): String? = store.get(KEY_HOLD_FILED_HERE)

    fun setDeletionHoldFiledHere(pendingChangeId: String) {
        store.put(KEY_HOLD_FILED_HERE, pendingChangeId, commit = true)
    }

    fun clearDeletionHoldFiledHere() {
        store.remove(KEY_HOLD_FILED_HERE, commit = true)
    }

    // ── Clear All ────────────────────────────────────────────────

    fun clearAll() {
        // MR-953 F5: NOT DohResolver's remembered answers. A dead session
        // also ends here, and on a 401 a Stealth tunnel stays up: wiping them
        // then left the sign-in that follows with no address on a network
        // that blocks DoH (review of #622). An address is not account data;
        // BirdoRepository forgets them on an explicit logout and an erasure.
        store.clear()
    }

    fun isLoggedIn(): Boolean {
        val accessToken = getAccessToken()
        if (accessToken != null && !isTokenExpired(accessToken)) return true

        val refreshToken = getRefreshToken()
        return refreshToken != null && !isTokenExpired(refreshToken)
    }

    /**
     * MR-2532: whether the stored access token can still be presented: there
     * is one, and its `exp` is more than [skewSeconds] away. A sign-out sends
     * the refresh token instead when it cannot (BirdoRepository.logout).
     */
    fun hasUsableAccessToken(skewSeconds: Long = ACCESS_TOKEN_SKEW_SECONDS): Boolean {
        val token = getAccessToken() ?: return false
        return !isTokenExpired(token, skewSeconds)
    }

    /**
     * Check whether a JWT has expired by decoding the payload and comparing
     * the `exp` claim against the current system time, less [skewSeconds].
     * Returns true if expired or unparseable (fail-safe).
     */
    private fun isTokenExpired(jwt: String, skewSeconds: Long = 0L): Boolean {
        return try {
            val parts = jwt.split(".")
            if (parts.size != 3) return true
            val payload = String(Base64.decode(parts[1], Base64.URL_SAFE or Base64.NO_WRAP))
            val exp = JSONObject(payload).optLong("exp", 0L)
            if (exp == 0L) return true
            System.currentTimeMillis() / 1000 + skewSeconds >= exp
        } catch (e: Exception) {
            // Fail-safe: treat unparseable tokens as expired. Log for observability
            // so a server returning malformed tokens (or repeated forced refreshes)
            // is visible rather than silently swallowed.
            Log.w(TAG, "Token expiry check failed; treating as expired: ${e.message}")
            true
        }
    }

    // ── Recovery ─────────────────────────────────────────────────

    /**
     * Attempt to move back from the in-memory fallback to the Keystore-backed
     * store. Called automatically on the next setTokens() after a fallback.
     */
    private fun tryMigrateToEncrypted() {
        try {
            val persistent = backend.open()
            // Swap the backing store so subsequent reads/writes are persisted
            store = persistent
            usingInsecureFallback = false
            Log.i(TAG, "Keystore-backed store recovered — tokens will be persisted")
        } catch (e: Exception) {
            Log.w(TAG, "Migration back to persistent storage failed — staying on fallback", e)
        }
    }
}

/**
 * The production [TokenManager.Backend]: a Keystore AES-256-GCM key under
 * [TokenManager.KEY_ALIAS_V2] sealing values into the plain prefs file
 * [TokenManager.PREFS_NAME_V2], with the pre-v2 EncryptedSharedPreferences
 * file as the leftover to delete.
 */
private class AndroidBackend(private val context: Context) : TokenManager.Backend {

    override val legacy: LegacyLeftover =
        LegacyEncryptedPrefsLeftover(context, TokenManager.LEGACY_PREFS_NAME, TokenManager.LEGACY_MASTER_KEY_ALIAS)

    override fun open(): SecureStore {
        val keys = AndroidKeystoreKeySource(TokenManager.KEY_ALIAS_V2)
        val sealer = AesGcmSealer(keys)
        // Probe: force key generation and one seal/open round trip NOW, so a
        // Keystore that cannot be used fails here — where the caller can
        // recover — rather than on the first read after launch.
        val aad = "probe".toByteArray()
        val probe = sealer.open(sealer.seal(PROBE, aad), aad)
        check(probe.contentEquals(PROBE)) { "Keystore AES-GCM round trip did not reproduce the plaintext" }
        return KeystoreSecureStore(context.getSharedPreferences(TokenManager.PREFS_NAME_V2, Context.MODE_PRIVATE), sealer)
    }

    override fun reset() {
        try {
            AndroidKeystoreKeySource(TokenManager.KEY_ALIAS_V2).destroy()
            Log.i(TAG, "Deleted Keystore entry ${TokenManager.KEY_ALIAS_V2}")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to delete Keystore entry", e)
        }
        try {
            // Cannot go through SharedPreferences.edit().clear() — the goal is
            // to also discard whatever cached, possibly-corrupt state the
            // framework holds for the file, so remove the file itself.
            if (context.deleteSharedPreferences(TokenManager.PREFS_NAME_V2)) {
                Log.i(TAG, "Deleted prefs file ${TokenManager.PREFS_NAME_V2}")
            } else {
                val file = File(context.filesDir.parent, "shared_prefs/${TokenManager.PREFS_NAME_V2}.xml")
                if (file.exists() && file.delete()) Log.i(TAG, "Deleted prefs file ${file.absolutePath}")
            }
        } catch (e: Exception) {
            Log.e(TAG, "Failed to delete prefs file", e)
        }
    }

    private companion object {
        const val TAG = "TokenManager"
        val PROBE = "birdo-secure-store-probe".toByteArray()
    }
}
