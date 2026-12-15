package app.birdo.vpn.ui

import android.content.Intent
import android.os.Bundle
import androidx.core.net.toUri
import app.birdo.vpn.ui.navigation.Screen
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * MR-1014: a link that opened the app is acted on once.
 *
 * Android hands a rebuilt activity the intent it was FIRST started with, so
 * [again] always gets that one together with what the old activity saved.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class LaunchLinksTest {

    private fun link(uri: String) = Intent(Intent.ACTION_VIEW, uri.toUri())
    private val launcher = Intent(Intent.ACTION_MAIN)
    private val signIn = link("birdo://auth?code=c1&state=s1")
    private val settings = link("birdo://settings")

    private fun firstStart(intent: Intent?) = LaunchLinks().apply { onCreate(intent, saved = null) }

    private fun LaunchLinks.again(intent: Intent?): LaunchLinks {
        val saved = Bundle().also { save(it) }
        return LaunchLinks().apply { onCreate(intent, saved) }
    }

    @Test
    fun `the first start reads the link`() {
        assertEquals("c1" to "s1", firstStart(signIn).signIn)
        assertNull(firstStart(signIn).route)
        assertEquals(Screen.Settings.route, firstStart(settings).route)
        assertEquals(Screen.ServerList.route, firstStart(link("birdo://servers")).route)
        assertEquals(Screen.Home.route, firstStart(link("birdo://connect")).route)
        assertEquals(Screen.Home.route, firstStart(link("https://birdo.app/connect")).route)
        assertEquals(Screen.Home.route, firstStart(link("https://birdo.app/dashboard")).route)
    }

    @Test
    fun `anything else is no link`() {
        for (intent in listOf(
            null,
            launcher,
            link("birdo://auth?code=c1"),
            link("birdo://auth?state=s1"),
            link("birdo://unknown"),
            link("https://birdo.app/pricing"),
            link("https://example.com/connect"),
        )) {
            val links = firstStart(intent)
            assertNull("$intent", links.route)
            assertNull("$intent", links.signIn)
        }
    }

    @Test
    fun `a used sign-in link is not used again when the activity is made anew`() {
        val links = firstStart(signIn)
        links.onSignInTaken()
        assertNull(links.again(signIn).signIn)
        assertNull("nor the time after that", links.again(signIn).again(signIn).signIn)
    }

    @Test
    fun `a used screen link does not open its screen again`() {
        val links = firstStart(settings)
        links.onRouteOpened()
        assertNull(links.again(settings).route)
    }

    /** The app was started with the sign-in link; a newer link came while it ran; then the process ended. */
    @Test
    fun `an ended process does not bring back the link the app was first started with`() {
        val links = firstStart(signIn)
        links.onSignInTaken()
        links.onNewIntent(settings)
        val rebuilt = links.again(signIn)
        assertNull(rebuilt.signIn)
        assertEquals("the newer link still waits", Screen.Settings.route, rebuilt.route)
    }

    /** A screen link waits while nobody is signed in. */
    @Test
    fun `a link that was not used yet is kept`() {
        assertEquals(Screen.Settings.route, firstStart(settings).again(settings).route)
        assertEquals("c1" to "s1", firstStart(signIn).again(signIn).signIn)

        val links = firstStart(settings)
        links.onNewIntent(launcher)
        assertEquals("the launcher icon is no link", Screen.Settings.route, links.again(launcher).route)
    }

    /** Back ended the activity, or the phone was restarted: no saved state, and the old intent with this flag. */
    @Test
    fun `a start from Recents does not read the old link`() {
        val old = Intent(signIn).addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)
        assertNull(firstStart(old).signIn)
        assertNull(firstStart(Intent(settings).addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)).route)
    }

    @Test
    fun `the same link opened a second time by the user works again`() {
        val links = firstStart(settings)
        links.onRouteOpened()
        links.onNewIntent(settings)
        assertEquals(Screen.Settings.route, links.route)
    }

    @Test
    fun `the sign-in code is not written into the saved state`() {
        val saved = Bundle().also { firstStart(signIn).save(it) }
        for (key in saved.keySet()) {
            @Suppress("DEPRECATION")
            val text = saved.get(key).toString()
            assertFalse("$key holds the code or the state", "c1" in text || "s1" in text)
        }
    }
}
