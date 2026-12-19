package app.birdo.vpn.utils

import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.util.Log
import androidx.core.content.edit
import java.security.KeyStore
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey

/**
 * HMAC-SHA256 integrity verification for critical settings.
 *
 * Mirrors the Windows client's settings HMAC via Win Credential Manager.
 * Uses Android Keystore for the HMAC key — hardware-backed on supported devices.
 *
 * Protects against tampering of security-critical preferences
 * (kill switch, stealth mode, quantum protection, split tunneling).
 */
object SettingsHmac {

    private const val TAG = "SettingsHmac"
    private const val KEYSTORE_ALIAS = "birdo_settings_hmac_key"
    private const val HMAC_PREF_KEY = "settings_hmac_sha256"
    private const val ANDROID_KEYSTORE = "AndroidKeyStore"

    /** Settings keys that are covered by HMAC integrity protection. */
    internal val PROTECTED_KEYS = listOf(
        "kill_switch_enabled",
        "stealth_mode_enabled",
        "quantum_protection_enabled",
        "split_tunneling_enabled",
        "split_tunnel_apps",
        "custom_dns_enabled",
        "custom_dns_primary",
        "custom_dns_secondary",
        "wireguard_port",
        "wireguard_mtu",
        "biometric_lock_enabled",
        // Multi-Hop route. Unsigned until now, which made the pair the ONE
        // security-critical setting an attacker on a rooted device could rewrite
        // freely — and rewriting the exit node redirects where the user's traffic
        // leaves the network, the exact property they bought Multi-Hop for. They
        // cannot observe their own egress country, so the change is invisible.
        "multi_hop_enabled",
        "multi_hop_entry_node",
        "multi_hop_exit_node",
        // Routes every private-range destination OUTSIDE the tunnel
        // (BirdoVpnService route table). Same exposure class as
        // split_tunnel_apps, which was already protected: an unsigned rewrite
        // was undetectable and survived the tamper reset.
        "local_network_sharing",
    )

    /**
     * Key sets this app has previously signed with, newest first.
     *
     * Adding a key to [PROTECTED_KEYS] changes the canonical string, so every
     * already-installed app would fail [verify] exactly once and be put back to
     * the safe defaults by [resetToSafeDefaults] — kill switch on, Multi-Hop,
     * custom DNS and split tunnel off, on upgrade, for every user, looking
     * exactly like the tamper response it is not.
     *
     * So a mismatch is re-checked against each historical set before being
     * called tampering. A match means "signed by an older version of us", which
     * is an upgrade, not an attack: we re-sign under the current set and carry
     * on. Only a payload that matches NO set we have ever used is tampering.
     *
     * This is not a weakening. Every candidate is still verified with the same
     * Keystore-backed HMAC, so an attacker must still forge a signature; the
     * legacy sets only widen WHICH honest payloads we recognise.
     */
    internal val LEGACY_PROTECTED_KEY_SETS: List<List<String>> = listOf(
        // v2 — before local_network_sharing was covered.
        listOf(
            "kill_switch_enabled",
            "stealth_mode_enabled",
            "quantum_protection_enabled",
            "split_tunneling_enabled",
            "split_tunnel_apps",
            "custom_dns_enabled",
            "custom_dns_primary",
            "custom_dns_secondary",
            "wireguard_port",
            "wireguard_mtu",
            "biometric_lock_enabled",
            "multi_hop_enabled",
            "multi_hop_entry_node",
            "multi_hop_exit_node",
        ),
        // v1 — before the Multi-Hop route was covered.
        listOf(
            "kill_switch_enabled",
            "stealth_mode_enabled",
            "quantum_protection_enabled",
            "split_tunneling_enabled",
            "split_tunnel_apps",
            "custom_dns_enabled",
            "custom_dns_primary",
            "custom_dns_secondary",
            "wireguard_port",
            "wireguard_mtu",
            "biometric_lock_enabled",
        ),
    )

    /**
     * Reset EVERY protected setting to a hardened, safe default. The caller
     * signs them when this returns true, and must not when it returns false:
     * then the untrusted values are still there.
     *
     * Called when [verify] fails (tamper detected). Resetting only a SUBSET of
     * the protected keys — as the old call site did (kill switch / stealth /
     * quantum / split-tunnel-enabled only) — leaves attacker-controlled values in
     * place for the rest, and the [sign] that follows blesses them with a valid
     * HMAC. The dangerous survivors are `custom_dns_*` (redirect all DNS to a
     * hostile resolver) and `split_tunnel_apps` (add apps that bypass the VPN).
     *
     * Strategy: remove ALL protected keys first (so any key later added to
     * [PROTECTED_KEYS] reverts to its safe AppPreferences code default
     * automatically), then explicitly pin the security-critical values for
     * defense-in-depth and clarity.
     */
    fun resetToSafeDefaults(prefs: SharedPreferences): Boolean {
        return try {
            prefs.edit(commit = true) {
                PROTECTED_KEYS.forEach { remove(it) }
                putBoolean("kill_switch_enabled", true)
                // false MATCHES THE SHIPPED DEFAULT (AppPreferences KEY_STEALTH_MODE
                // defaults to false). Pinning true here silently moved reset users
                // onto the slower Xray transport they never selected, and showed
                // unentitled users an upgrade prompt triggered by an integrity
                // reset rather than anything they did.
                putBoolean("stealth_mode_enabled", false)
                putBoolean("quantum_protection_enabled", true)
                putBoolean("split_tunneling_enabled", false)
                putStringSet("split_tunnel_apps", emptySet())
                putBoolean("custom_dns_enabled", false)
                putString("custom_dns_primary", "")
                putString("custom_dns_secondary", "")
                putString("wireguard_port", "auto")
                putInt("wireguard_mtu", 0)
                putBoolean("biometric_lock_enabled", false)
                // Multi-Hop disarms to an EMPTY route rather than keeping a pair
                // we can no longer vouch for. A tampered exit node silently
                // relocates the user's egress; making them re-pick is the safe
                // default, and the removal loop above already cleared the ids.
                putBoolean("multi_hop_enabled", false)
                // LAN bypass OFF: a tampered value here routes all private-range
                // traffic outside the tunnel. The removal loop already cleared the
                // key; pin it for defense-in-depth like the others.
                putBoolean("local_network_sharing", false)
            }
            true
        } catch (e: Exception) {
            // FAIL-OPEN: the tamper response did NOT run, so the settings that
            // were just judged untrustworthy are still live — kill switch,
            // split tunnel and the Multi-Hop route among them.
            FaultReporter.report(
                FaultReporter.PATH_KILL_SWITCH,
                "settings_reset_failed",
                "Tampered settings could not be reset to safe defaults — they are still in force",
                e,
            )
            false
        }
    }

    /**
     * Compute and store HMAC of current protected settings.
     * Call after any protected setting changes.
     *
     * @return false when it failed and the settings are left without a valid
     *   signature. The caller has to try again before the process ends (MR-1007).
     */
    fun sign(prefs: SharedPreferences): Boolean {
        return try {
            val key = getOrCreateHmacKey()
            val hmac = computeHmac(key, buildCanonicalData(prefs, PROTECTED_KEYS))
            // commit(), NOT apply(): every protected VALUE is written with
            // commit() before this runs, so an async apply() here opened a
            // window where a process kill persisted the value but not its
            // signature — next launch then failed verify() and wiped every
            // protected setting, indistinguishable from tampering.
            prefs.edit(commit = true) { putString(HMAC_PREF_KEY, hmac) }
            true
        } catch (e: Exception) {
            // The settings are now unsigned. If they stay so, the NEXT launch
            // reads that as tampering and puts every protected setting back to
            // its safe default: the kill switch is ON, and the user's Multi-Hop
            // route, custom DNS, split tunnel and app cover are gone.
            FaultReporter.report(
                FaultReporter.PATH_KILL_SWITCH,
                "settings_sign_failed",
                "Protected settings could not be signed — the next launch will read them as tampered",
                e,
            )
            false
        }
    }

    /**
     * Verify HMAC of current protected settings.
     *
     * Returns true if HMAC matches (settings untampered), or if no HMAC AND no protected
     * settings exist yet (genuine first run).
     *
     * SEC: Returning true when storedHmac == null regardless of settings state would allow
     * an attacker on a rooted device to delete the HMAC file, bypassing tamper detection.
     * We only skip verification on a true first run (no protected settings written yet).
     */
    fun verify(prefs: SharedPreferences): Boolean {
        val storedHmac = prefs.getString(HMAC_PREF_KEY, null)
        if (storedHmac == null) {
            // Only a genuine first run has no protected settings AND no HMAC.
            // If settings are already present without an HMAC, the HMAC was likely deleted.
            val hasProtectedSettings = PROTECTED_KEYS.any { key -> prefs.contains(key) }
            if (hasProtectedSettings) {
                FaultReporter.report(
                    FaultReporter.PATH_KILL_SWITCH,
                    "settings_hmac_missing",
                    "Protected settings exist with no HMAC — treating as tampered",
                )
                return false
            }
            return true // Genuine first run
        }

        return try {
            val key = getOrCreateHmacKey()
            if (storedHmac == computeHmac(key, buildCanonicalData(prefs, PROTECTED_KEYS))) {
                return true
            }

            // Not a match under the CURRENT key set. Before calling this
            // tampering — which puts every protected setting back to its safe
            // default — check whether it was signed by an older version of us.
            // Adding a protected key changes the canonical string, so every
            // existing install lands here exactly once on upgrade.
            for ((index, legacy) in LEGACY_PROTECTED_KEY_SETS.withIndex()) {
                if (storedHmac == computeHmac(key, buildCanonicalData(prefs, legacy))) {
                    Log.i(TAG, "Settings signed under legacy key set v${LEGACY_PROTECTED_KEY_SETS.size - index} — re-signing")
                    sign(prefs)
                    return true
                }
            }

            FaultReporter.report(
                FaultReporter.PATH_KILL_SWITCH,
                "settings_hmac_mismatch",
                "Protected settings HMAC did not match under the current or any legacy key set",
            )
            false
        } catch (e: Exception) {
            // Keystore unavailable / key evicted. Indistinguishable from
            // tampering to the caller, and it wipes the same settings.
            FaultReporter.report(
                FaultReporter.PATH_KILL_SWITCH,
                "settings_hmac_verify_threw",
                "Protected settings HMAC verification threw — treated as tampered",
                e,
            )
            false
        }
    }

    private fun computeHmac(key: SecretKey, data: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(key)
        return Base64.encodeToString(mac.doFinal(data.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP)
    }

    private fun buildCanonicalData(
        prefs: SharedPreferences,
        keys: List<String> = PROTECTED_KEYS,
    ): String {
        // Build deterministic string of all protected settings.
        return keys.joinToString("|") { key ->
            val value = when (val raw = prefs.all[key]) {
                null -> "null"
                // StringSets (e.g. split_tunnel_apps) have UNSTABLE iteration
                // order, so the identical content would otherwise hash differently
                // between sign and verify — a false tamper mismatch. Sort them for
                // a deterministic canonical form.
                is Set<*> -> raw.map { it.toString() }.sorted().joinToString(",", "[", "]")
                else -> raw.toString()
            }
            "$key=$value"
        }
    }

    private fun getOrCreateHmacKey(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }

        if (keyStore.containsAlias(KEYSTORE_ALIAS)) {
            return (keyStore.getEntry(KEYSTORE_ALIAS, null) as KeyStore.SecretKeyEntry).secretKey
        }

        val keyGen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, ANDROID_KEYSTORE)
        keyGen.init(
            KeyGenParameterSpec.Builder(KEYSTORE_ALIAS, KeyProperties.PURPOSE_SIGN)
                .build()
        )
        return keyGen.generateKey()
    }
}
