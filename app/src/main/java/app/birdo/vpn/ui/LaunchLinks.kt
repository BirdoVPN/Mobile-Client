package app.birdo.vpn.ui

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.birdo.vpn.ui.navigation.Screen

/**
 * The link that opened the app, until the app has acted on it: once, and not
 * again (MR-1014).
 *
 * Android makes the activity anew when the theme changes, a foldable folds or
 * the process was ended, and hands it the intent it was first started with.
 * Reading the link there a second time opened its screen again in the middle
 * of use, and ran a used sign-in link through the sign-in again: the user saw
 * a sign-in error, and a sign-in waiting in the browser lost its stored state.
 *
 * So what is still open is saved with the activity, and only that is taken up
 * again.
 */
internal class LaunchLinks {

    /** The screen to open, until [onRouteOpened]. It can wait for a sign-in. */
    var route by mutableStateOf<String?>(null)
        private set

    /** Native-SSO redirect payload (code, state) from birdo://auth, until [onSignInTaken]. */
    var signIn by mutableStateOf<Pair<String, String>?>(null)
        private set

    fun onCreate(intent: Intent?, saved: Bundle?) {
        if (saved != null) {
            route = saved.getString(STATE_ROUTE)
            if (saved.getBoolean(STATE_SIGN_IN_OPEN)) signIn = parseSignIn(intent)
            return
        }
        // Reopened from Recents after Back had ended the activity, or after a
        // restart of the phone: the same old intent, with nothing saved.
        if (intent != null && intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        route = parseRoute(intent)
        signIn = parseSignIn(intent)
    }

    /** A link while the app runs. Any other intent leaves a waiting one alone. */
    fun onNewIntent(intent: Intent) {
        parseRoute(intent)?.let { route = it }
        parseSignIn(intent)?.let { signIn = it }
    }

    fun onRouteOpened() {
        route = null
    }

    fun onSignInTaken() {
        signIn = null
    }

    /** Never the sign-in code itself: it is read from the intent again if it is still open. */
    fun save(outState: Bundle) {
        outState.putString(STATE_ROUTE, route)
        outState.putBoolean(STATE_SIGN_IN_OPEN, signIn != null)
    }

    /**
     * Navigation only, none auto-connects the VPN:
     * - birdo://connect  → Home screen
     * - birdo://servers  → Server list
     * - birdo://settings → Settings
     * - https://birdo.app/connect   → Home screen
     * - https://birdo.app/dashboard → Home screen
     */
    private fun parseRoute(intent: Intent?): String? {
        val data: Uri = intent?.data ?: return null
        return when {
            data.scheme == "birdo" -> when (data.host) {
                "connect" -> Screen.Home.route
                "servers" -> Screen.ServerList.route
                "settings" -> Screen.Settings.route
                else -> null
            }
            data.host == "birdo.app" -> when {
                data.path?.startsWith("/connect") == true -> Screen.Home.route
                data.path?.startsWith("/dashboard") == true -> Screen.Home.route
                else -> null
            }
            else -> null
        }
    }

    /**
     * Native-SSO redirect: `birdo://auth?code=<handoff>&state=<state>`. Returns
     * the (code, state) pair for the ViewModel to exchange, or null for any other
     * intent. Kept separate from [parseRoute] (which returns a nav route): the
     * SSO callback carries data, not a destination.
     */
    private fun parseSignIn(intent: Intent?): Pair<String, String>? {
        val data: Uri = intent?.data ?: return null
        if (data.scheme != "birdo" || data.host != "auth") return null
        val code = data.getQueryParameter("code") ?: return null
        val state = data.getQueryParameter("state") ?: return null
        return code to state
    }

    private companion object {
        const val STATE_ROUTE = "birdo.link.route"
        const val STATE_SIGN_IN_OPEN = "birdo.link.sign_in_open"
    }
}
