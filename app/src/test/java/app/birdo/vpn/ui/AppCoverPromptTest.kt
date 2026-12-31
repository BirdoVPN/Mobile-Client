package app.birdo.vpn.ui

import android.app.KeyguardManager
import android.content.Context
import android.os.Build
import androidx.biometric.BiometricManager.Authenticators
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.File

/**
 * The Hide App Contents prompt as the biometric library sees it. The library
 * decides by Build.VERSION.SDK_INT which pairs of authenticators it takes, so
 * these set it: one SDK jar is enough for every version we support.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AppCoverPromptTest {

    private val context: Context = RuntimeEnvironment.getApplication()
    private val realSdk = Build.VERSION.SDK_INT

    /** Not final in Robolectric's jar. */
    private fun setSdk(sdkInt: Int) = Build.VERSION::class.java.getField("SDK_INT").setInt(null, sdkInt)

    @After
    fun tearDown() = setSdk(realSdk)

    @Test
    fun `the prompt can be built on every Android version that asks with it`() {
        (29..37).filter { AppCoverPolicy.usesPrompt(it) }.forEach { sdk ->
            setSdk(sdk)
            assertEquals("API $sdk", sdk, Build.VERSION.SDK_INT)

            val prompt = AppCoverPolicy.promptInfo(context)

            // Both ways to answer it, on every version.
            assertTrue("API $sdk", prompt.allowedAuthenticators and Authenticators.DEVICE_CREDENTIAL != 0)
            assertTrue("API $sdk", prompt.allowedAuthenticators and Authenticators.BIOMETRIC_WEAK != 0)
        }
    }

    /** One reason why Android 10 asks another way: without this rule in the library the test above proves nothing. */
    @Test
    fun `the library refuses to build the prompt on Android 10`() {
        setSdk(29)
        assertThrows(IllegalArgumentException::class.java) { AppCoverPolicy.promptInfo(context) }
    }

    @Test
    fun `the phone's own screen is asked for by the keyguard, and there is none without a screen lock`() {
        val keyguard = shadowOf(context.getSystemService(KeyguardManager::class.java))
        keyguard.setIsDeviceSecure(true)
        val screen = AppCoverPolicy.screenLockScreen(context)
        assertEquals("android.app.action.CONFIRM_DEVICE_CREDENTIAL", screen?.action)
        // Never open to another app: the answer takes the cover off.
        assertEquals("com.android.settings", screen?.`package`)
        keyguard.setIsDeviceSecure(false)
        assertNull(AppCoverPolicy.screenLockScreen(context))
    }

    @Test
    fun `a screen lock is what the phone's keyguard says`() {
        val keyguard = shadowOf(context.getSystemService(KeyguardManager::class.java))
        keyguard.setIsDeviceSecure(true)
        assertTrue(AppCoverPolicy.hasScreenLock(context))
        keyguard.setIsDeviceSecure(false)
        assertFalse(AppCoverPolicy.hasScreenLock(context))
    }

    /** MainActivity has no way of its own past the cover: the two rules of [AppCoverPolicy], and a passed question. */
    @Test
    fun `MainActivity takes the cover off in four places only`() {
        var dir = File("").absoluteFile
        while (!File(dir, "settings.gradle.kts").isFile) dir = dir.parentFile ?: error("no repo root above $dir")
        val activity = File(dir, "app/src/main/java/app/birdo/vpn/MainActivity.kt").readText().replace("\r\n", "\n")
        val opens = Regex("""isLocked\.value = false""").findAll(activity).map { it.range.first }.toList()
        assertEquals(4, opens.size)
        val (confirmed, unasked, passed, afterError) = opens
        assertTrue(activity.lastIndexOf("private val screenLock = ScreenLockQuestion(this) {", confirmed) > 0)
        assertTrue(activity.lastIndexOf("if (AppCoverPolicy.opensUnasked(AppCoverPolicy.hasScreenLock(this)))", unasked) > confirmed)
        assertTrue(activity.lastIndexOf("onAuthenticationSucceeded(result", passed) > unasked)
        assertTrue(activity.lastIndexOf("if (AppCoverPolicy.opensAfterError(errorCode, ", afterError) > passed)
        assertTrue("the prompt is built somewhere else", activity.contains(".authenticate(AppCoverPolicy.promptInfo(this))"))
        // Android 10 turns off before the prompt, and to the phone's own screen.
        val turn = Regex("""if \(!AppCoverPolicy\.usesPrompt\(Build\.VERSION\.SDK_INT\)\) \{\s+screenLock\.ask\(\)\s+return\s+}""")
        assertTrue(turn.find(activity)!!.range.first in unasked..passed)
    }
}
