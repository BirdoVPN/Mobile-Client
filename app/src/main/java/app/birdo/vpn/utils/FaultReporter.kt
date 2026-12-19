package app.birdo.vpn.utils

import android.util.Log

/**
 * The one place that failures on the VPN data plane go through.
 *
 * Nothing leaves the device. In a debug build [report] and [trail] write to
 * logcat. In a release build they do nothing: `app/proguard-rules.pro` strips
 * every `android.util.Log` call, and that stays, because nothing about a
 * user's traffic belongs in logcat. The app sends no crash or error reports.
 *
 * The call sites stay. Those paths swallow their exceptions on purpose (a
 * failing `wgTurnOn` must surface as a `VpnState.Error`, not as a crash), so
 * the call is the only place that says WHICH failure it was, by a fixed code.
 * The files on the connect, kill-switch, stealth, PQ and native-integrity
 * paths carry no bare `Log.e`/`Log.wtf`; DataplaneFaultReportingTest keeps it
 * so, and keeps the codes unique.
 *
 * Call sites pass short structural messages, never a UAPI config string, an
 * endpoint or a key.
 */
internal object FaultReporter {

    private const val TAG = "BirdoFault"

    /** Tunnel bring-up: engine load, interface establish, wgTurnOn. */
    const val PATH_CONNECT = "connect"

    /** The kill switch — a failure here means traffic is NOT blocked. */
    const val PATH_KILL_SWITCH = "kill-switch"

    /** Native-library / package-signature integrity verification. */
    const val PATH_INTEGRITY = "integrity"

    /** A live tunnel's socket protection, stats and teardown. */
    const val PATH_TUNNEL = "tunnel"

    /** The Xray Reality stealth transport: parameter validation, start, stop. */
    const val PATH_DNS = "dns"

    const val PATH_STEALTH = "stealth"

    /** BirdoPQ (ML-KEM) key exchange and the rosenpass JNI bridge. */
    const val PATH_QUANTUM = "quantum"

    /**
     * The timed clear of a copied account number (MR-2129), which is off
     * the data plane.
     */
    const val PATH_CLIPBOARD = "clipboard"

    /**
     * A data-plane failure.
     *
     * @param path    one of the `PATH_*` constants, the coarse area.
     * @param code    a stable literal for THIS failure, e.g. `wg_turn_on_failed`,
     *                unique across the app. Never interpolate a device- or
     *                session-specific value into it.
     * @param message a short structural description, without an endpoint, an
     *                address or key material.
     * @param error   the throwable, when there is one.
     */
    fun report(path: String, code: String, message: String, error: Throwable? = null) {
        Log.e(TAG, "[$path/$code] $message", error)
    }

    /**
     * A step that is unremarkable alone (a connection timing out, a network
     * refusing the handshake) but explains the failure that follows it.
     */
    fun trail(path: String, message: String) {
        Log.w(TAG, "[$path] $message")
    }
}
