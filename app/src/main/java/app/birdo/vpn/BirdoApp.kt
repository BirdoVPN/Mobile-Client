package app.birdo.vpn

import android.app.Application
import android.content.Intent
import androidx.core.content.ContextCompat
import app.birdo.vpn.billing.PlayBillingManager
import app.birdo.vpn.data.auth.TokenManager
import app.birdo.vpn.data.preferences.AppPreferences
import app.birdo.vpn.service.BirdoVpnService
import app.birdo.vpn.service.SystemStartPolicy
import app.birdo.vpn.service.VpnNotificationManager
import app.birdo.vpn.utils.CrashReportLeftovers
import app.birdo.vpn.utils.FaultReporter
import dagger.hilt.android.HiltAndroidApp
import javax.inject.Inject

@HiltAndroidApp
class BirdoApp : Application() {

    /**
     * The Google Play purchase rail.
     *
     * Started HERE, at application scope, and not from the subscription screen.
     * Its PurchasesUpdatedListener has to be live before any purchase so that a
     * deferred payment clearing, an Ask-to-Buy approval or a purchase made on
     * another device is still linked to the account — all three arrive long
     * after the purchase sheet closed, and a screen-scoped listener would miss
     * every one of them. The same call reconciles anything Play already
     * considers current, which is how a purchase that completed while the app
     * was dead reaches the server at all.
     *
     * Cheap in a non-Play build: the rail is gated on BuildConfig.IS_PLAY_BUILD
     * and the BillingClient is created lazily, so nothing binds to the Play
     * Store service in the sideload or F-Droid builds.
     */
    @Inject lateinit var playBilling: dagger.Lazy<PlayBillingManager>

    @Inject lateinit var appPreferences: AppPreferences

    /** Opened in the startup warm-up below, off the main thread. */
    @Inject lateinit var tokenManager: dagger.Lazy<TokenManager>

    override fun onCreate() {
        super.onCreate()
        resumeSessionAfterProcessDeath()
        // STARTUP WARM-UP, OFF THE MAIN THREAD (A2-021). Opening the token
        // store is Keystore work (key generation on a first run, a seal/open
        // probe, deleting a pre-1.4.28 store, and a delete-and-regenerate recovery
        // when the Keystore misbehaves), and the Play rail's construction
        // builds the whole Retrofit/OkHttp/TokenManager graph. Both used to
        // run right here, on the cold-start critical path of the store build.
        // Started now, they are usually finished by the time the first screen
        // asks for the TokenManager; if not, that caller waits on Hilt's
        // singleton lock, which is no worse than doing the work itself.
        //
        // dagger.Lazy for the rail, and the flag checked HERE rather than only
        // inside start(): in a non-Play build (debug, sideload APK, F-Droid)
        // the rail can never work — Play Billing does not sell to an app the
        // Play Store did not install — so nothing about it is built at all.
        Thread({
            // The app sends no crash reports any more: what the reporter of an
            // earlier version left (reports not yet sent, its install id, the
            // user's choice) is deleted unread.
            CrashReportLeftovers.delete(cacheDir, filesDir)
            appPreferences.forgetCrashReportChoice()
            try {
                tokenManager.get()
            } catch (e: Exception) {
                android.util.Log.w("BirdoApp", "Token store warm-up failed", e)
            }
            // MR-703 / MR-1742: BirdoPQ keys are per connect and never stored.
            // Delete the keypair and Keystore keys an older build left, once.
            app.birdo.vpn.service.BirdoPqManager.purgeLegacyKeypair(this)
            // Nothing reaches the backend before the CURRENT consent (audit
            // D-12, A2-028's residual): the rail's start reconciles Play
            // purchases with the server. MainActivity starts it the moment
            // consent is given.
            if (BuildConfig.IS_PLAY_BUILD && appPreferences.hasAcceptedCurrentConsent) {
                try {
                    playBilling.get().start()
                } catch (e: Exception) {
                    // A wedged Play Store must never take down the whole app.
                    android.util.Log.e("BirdoApp", "Play Billing init failed", e)
                }
            }
            // The tile and the widget read the state anew at each app start.
            // Last in here: the tile's bind takes the token store opened
            // above, and Android has answered the resume by now.
            BirdoVpnService.refreshTileAndWidget(this)
        }, "birdo-startup").start()
    }

    /**
     * A session the user wanted, and no service in this new process to hold
     * it: the previous process died (a crash, a low-memory kill) and Android
     * did not restart the service. Live on API 35 (2026-09-30) it never did,
     * and reopening the app showed "Not connected" with the user's intent
     * forgotten, while a lockdown user stayed offline. Every process start —
     * the user opening the app, the widget, the tile — now asks the service to
     * resume through the same system-start path as Always-on: the block first
     * when the kill switch or lockdown asks for it, then a headless connect,
     * "Reconnecting…" from the first frame.
     *
     * Not only after a crash (REVIEW-AND2-005): the intent survives a reboot
     * and a Force stop, and nothing here can tell those apart from a crash on
     * every supported API level, so the first process start after either —
     * a launcher's widget refresh at boot, the user reopening the app —
     * restores the connection too. Kept, and documented in README.md, rather
     * than gated: a wrong "this was not a crash" verdict would bring back the
     * live P1 (a device left unprotected with its intent forgotten), and a
     * connection the user left on and did not turn off coming back is the
     * honest reading of that intent. A tap that started the process joins this
     * resume (VpnManager.claimTapForResume).
     *
     * When Android refuses the start (a background start it does not exempt:
     * a widget refresh is a broadcast, not a user interaction; whether a
     * consented VPN app is exempt varies by version), the dead service's
     * notification is retracted and the user is told, once (MR-948), instead
     * of a stale "Protected".
     */
    private fun resumeSessionAfterProcessDeath() {
        if (!SystemStartPolicy.resumeOnProcessStart(appPreferences.sessionShouldBeUp, BirdoVpnService.running)) return
        try {
            ContextCompat.startForegroundService(
                this,
                Intent(this, BirdoVpnService::class.java).setAction(BirdoVpnService.ACTION_RESUME_SESSION),
            )
        } catch (e: Exception) {
            FaultReporter.report(
                FaultReporter.PATH_CONNECT,
                "process_start_resume_refused",
                "A new process found the session down and could not restart the VPN service",
                e,
            )
            VpnNotificationManager(this).apply {
                createChannels()
                retractStaleStatus()
                postStartRefused(appPreferences)
            }
        }
    }
}
