package app.birdo.vpn.ui.screen

import android.app.KeyguardManager
import androidx.activity.ComponentActivity
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.lifecycle.Lifecycle
import app.birdo.vpn.testing.StringsXml
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * Hide App Contents asks for the phone's screen lock. On a phone without one
 * there is nothing to ask for, and the setting says so.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class HideAppContentsRowTest {

    @get:Rule
    val rule = createAndroidComposeRule<ComponentActivity>()

    private val keyguard = shadowOf(RuntimeEnvironment.getApplication().getSystemService(KeyguardManager::class.java))
    private val title = StringsXml.text("settings_hide_app_contents")
    private val note = StringsXml.text("settings_hide_app_contents_no_lock")
    private val changes = mutableListOf<Boolean>()

    private fun show() = rule.setContent {
        MaterialTheme { HideAppContentsRow(checked = false, onCheckedChange = { changes += it }) }
    }

    private fun comeBack(hasScreenLock: Boolean) {
        rule.activityRule.scenario.moveToState(Lifecycle.State.STARTED)
        keyguard.setIsDeviceSecure(hasScreenLock)
        rule.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
    }

    @Test
    fun `without a screen lock the row says that the app opens without asking`() {
        keyguard.setIsDeviceSecure(false)
        show()
        rule.onNodeWithText(title).assertIsDisplayed()
        rule.onNodeWithText(note).assertIsDisplayed()

        // A state, not a lock: the switch still works.
        rule.onNodeWithText(title).performClick()
        assertEquals(listOf(true), changes)
    }

    @Test
    fun `the note follows the phone's settings when the user comes back`() {
        keyguard.setIsDeviceSecure(true)
        show()
        rule.onAllNodesWithText(note).assertCountEquals(0)

        comeBack(hasScreenLock = false)
        rule.onNodeWithText(note).assertIsDisplayed()

        comeBack(hasScreenLock = true)
        rule.onAllNodesWithText(note).assertCountEquals(0)
    }
}
