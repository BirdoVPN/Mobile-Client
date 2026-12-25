package app.birdo.vpn.service

import android.app.NotificationManager
import android.content.Context
import app.birdo.vpn.data.preferences.AppPreferences
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * MR-948: Android refuses the VPN's own restart from the background, and every
 * new process (the home-screen widget alone can start one every 30 minutes) is
 * refused again. The user is told once, not each time. Over the real preference
 * file and the notifications that are really showing.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class StartRefusedAlertTest {

    private val app: Context = RuntimeEnvironment.getApplication()
    private val shade = app.getSystemService(NotificationManager::class.java)

    @Before
    fun setup() = VpnNotificationManager(app).createChannels()

    /** A new process that Android refuses: nothing but the preference file is left of the last one. */
    private fun refusedInANewProcess() = VpnNotificationManager(app).postStartRefused(AppPreferences(app))

    private fun alerts() = shade.activeNotifications.count { it.id == VpnNotificationManager.ALERT_NOTIFICATION_ID }

    private fun swipeAway() = shade.cancel(VpnNotificationManager.ALERT_NOTIFICATION_ID)

    @Test
    fun `the first refusal alerts, and the ones after it do not`() {
        refusedInANewProcess()
        assertEquals("the first refusal", 1, alerts())

        swipeAway()
        repeat(3) { refusedInANewProcess() }
        assertEquals("refused again after the user swiped the alert away", 0, alerts())
    }

    @Test
    fun `after the service has run, a refusal alerts again`() {
        refusedInANewProcess()
        swipeAway()
        // What the service does when Android lets it run (BirdoVpnServiceLifecycleTest).
        AppPreferences(app).startRefusalTold = false

        refusedInANewProcess()
        assertEquals(1, alerts())
    }

    @Test
    fun `a refusal nobody could see does not count as told`() {
        shadowOf(shade).setNotificationsEnabled(false)
        refusedInANewProcess()
        swipeAway()

        shadowOf(shade).setNotificationsEnabled(true)
        refusedInANewProcess()
        assertEquals(1, alerts())
    }
}
