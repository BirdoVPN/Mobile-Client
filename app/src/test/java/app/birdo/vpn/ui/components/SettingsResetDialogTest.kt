package app.birdo.vpn.ui.components

import androidx.activity.ComponentActivity
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import app.birdo.vpn.testing.StringsXml
import app.birdo.vpn.utils.SettingsHmac
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * MR-1007: what the app says after it put the protected settings back.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SettingsResetDialogTest {

    @get:Rule
    val rule = createAndroidComposeRule<ComponentActivity>()

    @Test
    fun `it says what happened and goes away with OK`() {
        var acknowledged = 0
        rule.setContent { MaterialTheme { SettingsResetDialog(onAcknowledge = { acknowledged++ }) } }
        rule.onNodeWithText(StringsXml.text("settings_reset_title")).assertIsDisplayed()
        rule.onNodeWithText(StringsXml.text("settings_reset_notice")).assertIsDisplayed()
        rule.onNodeWithText(StringsXml.text("settings_reset_ack")).performClick()
        assertEquals(1, acknowledged)
    }

    /** A setting added to the reset has to be added to the sentence, under the name its row has. */
    @Test
    fun `it names every protected setting by the name the user knows`() {
        val named = mapOf(
            "kill_switch_enabled" to StringsXml.text("settings_kill_switch"),
            "stealth_mode_enabled" to StringsXml.text("vpn_settings_stealth_title"),
            "quantum_protection_enabled" to StringsXml.text("vpn_settings_quantum_title"),
            "split_tunneling_enabled" to StringsXml.text("settings_split_tunnel"),
            "split_tunnel_apps" to StringsXml.text("settings_split_tunnel"),
            "custom_dns_enabled" to StringsXml.text("vpn_settings_custom_dns"),
            "custom_dns_primary" to StringsXml.text("vpn_settings_custom_dns"),
            "custom_dns_secondary" to StringsXml.text("vpn_settings_custom_dns"),
            "wireguard_mtu" to StringsXml.text("vpn_settings_mtu"),
            "biometric_lock_enabled" to StringsXml.text("settings_hide_app_contents"),
            "multi_hop_enabled" to StringsXml.text("cd_multihop"),
            "multi_hop_entry_node" to StringsXml.text("cd_multihop"),
            "multi_hop_exit_node" to StringsXml.text("cd_multihop"),
            "local_network_sharing" to StringsXml.text("vpn_settings_local_network"),
        )
        // The port is no longer a setting (LIVE-PORT53), so nobody misses it.
        assertEquals(SettingsHmac.PROTECTED_KEYS.toSet() - "wireguard_port", named.keys)
        val text = StringsXml.text("settings_reset_notice")
        for ((key, name) in named) assertTrue("$key: \"$name\" is not in the text", name in text)

        val (on, off) = text.substringAfter("defaults. ").split(" are on. ")
        assertEquals("Kill Switch and Quantum Protection", on)
        assertTrue(off, off.indexOf(" are off") > off.indexOf("Hide App Contents"))
    }
}
