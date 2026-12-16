package app.birdo.vpn.utils

import android.content.Context
import android.content.SharedPreferences
import androidx.core.content.edit
import app.birdo.vpn.data.preferences.AppPreferences
import app.birdo.vpn.testing.FakeAndroidKeyStore
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * MR-1007: a setting whose signature fails must not cost the user all their
 * protected settings at the next start.
 *
 * The real signing and checking, over a key store in memory that can be told
 * to fail. A second [AppPreferences] over the same store is the next start of
 * the app: it knows only what is in the file.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SettingsSignatureTest {

    @get:Rule
    val keyStore = FakeAndroidKeyStore()

    private lateinit var context: Context
    private lateinit var file: SharedPreferences
    private lateinit var app: AppPreferences

    private fun nextStart() = AppPreferences(context)

    @Before
    fun setup() {
        context = RuntimeEnvironment.getApplication()
        file = context.getSharedPreferences("birdo_vpn_prefs", Context.MODE_PRIVATE)
        file.edit(commit = true) { clear() }
        app = AppPreferences(context)
        // A user with settings of their own, signed.
        app.customDnsEnabled = true
        app.customDnsPrimary = "9.9.9.9"
        app.multiHopEnabled = true
        assertTrue(nextStart().verifyIntegrity())
    }

    /** Without this, a fake key store that accepts anything would make every test below pass. */
    @Test
    fun `a value changed outside the app does not pass the check`() {
        file.edit(commit = true) { putString("custom_dns_primary", "203.0.113.7") }
        assertFalse(nextStart().verifyIntegrity())
    }

    @Test
    fun `signing tells its caller whether it worked`() {
        assertTrue(SettingsHmac.sign(file))
        keyStore.broken = true
        assertFalse(SettingsHmac.sign(file))
    }

    @Test
    fun `a change whose signature failed is signed when the app leaves the screen`() {
        keyStore.broken = true
        app.killSwitchEnabled = false
        keyStore.broken = false
        assertFalse("the next start would take the change for tampering", nextStart().verifyIntegrity())

        app.signSettingsAgainIfNeeded()

        val next = nextStart()
        assertTrue(next.verifyIntegrity())
        assertFalse(next.killSwitchEnabled)
        assertEquals("9.9.9.9", next.customDnsPrimary)
        assertTrue(next.multiHopEnabled)
    }

    @Test
    fun `a try that fails as well is not the last one`() {
        keyStore.broken = true
        app.killSwitchEnabled = false
        app.signSettingsAgainIfNeeded()
        keyStore.broken = false
        assertFalse(nextStart().verifyIntegrity())

        app.signSettingsAgainIfNeeded()
        assertTrue(nextStart().verifyIntegrity())
    }

    /** A theme change makes the activity anew, and onCreate runs the check in the same process. */
    @Test
    fun `the process that made the change keeps it, also while the key store still fails`() {
        keyStore.broken = true
        app.killSwitchEnabled = false
        assertTrue(app.verifyIntegrity())
        assertFalse(nextStart().verifyIntegrity())

        keyStore.broken = false
        assertTrue(app.verifyIntegrity())
        assertTrue("the check itself caught the signature up", nextStart().verifyIntegrity())
    }

    /** The second try must never turn into a way to have foreign values signed. */
    @Test
    fun `values from outside are not signed by the second try`() {
        file.edit(commit = true) { putString("custom_dns_primary", "203.0.113.7") }
        val next = nextStart()
        next.signSettingsAgainIfNeeded()
        assertFalse(next.verifyIntegrity())
        assertFalse(nextStart().verifyIntegrity())
    }

    /**
     * Up to 1.4.41 the choice "crash reports on" stood in the same file, and the
     * app now deletes it. If the signature covered it, the update would look like
     * tampering and cost everyone who had it on their own settings.
     */
    @Test
    fun `deleting the crash-report choice of an earlier version costs no setting`() {
        file.edit(commit = true) {
            putBoolean("crash_reports_enabled", true)
            putLong("crash_reports_enabled_since", 1_764_547_200_000)
        }
        app.killSwitchEnabled = false // signed the way 1.4.41 does it, with the choice in the file

        nextStart().forgetCrashReportChoice()

        val next = nextStart()
        assertTrue("the next start would take the update for tampering", next.verifyIntegrity())
        assertFalse(next.killSwitchEnabled)
        assertEquals("9.9.9.9", next.customDnsPrimary)
        assertTrue(next.multiHopEnabled)
        assertFalse(file.contains("crash_reports_enabled"))
        assertFalse(file.contains("crash_reports_enabled_since"))
    }

    @Test
    fun `a reset turns the kill switch on and the user's own routes off, signed`() {
        app.killSwitchEnabled = false
        app.splitTunnelingEnabled = true
        app.biometricLockEnabled = true
        file.edit(commit = true) { putString("multi_hop_exit_node", "someone-else") }
        val next = nextStart()
        assertFalse(next.verifyIntegrity())

        next.resetProtectedSettingsToSafeDefaults()

        assertTrue("a reset never takes the kill switch away", next.killSwitchEnabled)
        assertTrue(next.quantumProtectionEnabled)
        assertFalse(next.stealthModeEnabled)
        assertFalse(next.multiHopEnabled)
        assertNull(next.multiHopExitNodeId)
        assertFalse(next.customDnsEnabled)
        assertEquals("", next.customDnsPrimary)
        assertFalse(next.splitTunnelingEnabled)
        assertFalse(next.localNetworkSharing)
        assertFalse(next.biometricLockEnabled)
        assertEquals(0, next.wireGuardMtu)
        assertTrue(nextStart().verifyIntegrity())
    }

    @Test
    fun `a reset whose signature failed is signed later, as any other change`() {
        file.edit(commit = true) { putString("multi_hop_exit_node", "someone-else") }
        val next = nextStart()
        keyStore.broken = true
        next.resetProtectedSettingsToSafeDefaults()
        keyStore.broken = false
        next.signSettingsAgainIfNeeded()
        assertTrue(nextStart().verifyIntegrity())
    }
}
