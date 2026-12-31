package app.birdo.vpn.ui

import androidx.biometric.BiometricPrompt
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LaunchPolicyTest {

    // ── Hide App Contents cover (A2-009, A2-046) ────────────────────────

    @Test
    fun `a cold start with the feature on is covered, and off is never covered`() {
        assertTrue(AppCoverPolicy.coveredAtCreate(enabled = true, savedCovered = null))
        assertFalse(AppCoverPolicy.coveredAtCreate(enabled = false, savedCovered = null))
        assertFalse(AppCoverPolicy.coveredAtCreate(enabled = false, savedCovered = true))
    }

    /** Folding, rotating or a system theme switch recreates the activity mid-use. */
    @Test
    fun `a recreation keeps the cover as it was`() {
        assertFalse(AppCoverPolicy.coveredAtCreate(enabled = true, savedCovered = false))
        assertTrue(AppCoverPolicy.coveredAtCreate(enabled = true, savedCovered = true))
    }

    @Test
    fun `leaving the app raises the cover, a prompt or a recreation does not`() {
        assertTrue(AppCoverPolicy.coverOnStop(enabled = true, authenticating = false, changingConfigurations = false))
        assertFalse(AppCoverPolicy.coverOnStop(enabled = true, authenticating = true, changingConfigurations = false))
        assertFalse(AppCoverPolicy.coverOnStop(enabled = true, authenticating = false, changingConfigurations = true))
        assertFalse(AppCoverPolicy.coverOnStop(enabled = false, authenticating = false, changingConfigurations = false))
    }

    @Test
    fun `Android 10 asks on the phone's own screen, later versions with the prompt`() {
        assertFalse(AppCoverPolicy.usesPrompt(sdkInt = 29))
        (30..37).forEach { assertTrue("API $it", AppCoverPolicy.usesPrompt(sdkInt = it)) }
    }

    @Test
    fun `the cover comes off unasked only on a phone with no screen lock`() {
        assertTrue(AppCoverPolicy.opensUnasked(hasScreenLock = false))
        assertFalse(AppCoverPolicy.opensUnasked(hasScreenLock = true))
    }

    /** Every error the library defines, read from the library, so a new one is here too. */
    @Test
    fun `no error of the prompt takes the cover off a phone with a screen lock`() {
        val codes = BiometricPrompt::class.java.fields
            .filter { it.name.startsWith("ERROR_") && it.type == Int::class.javaPrimitiveType }
            .associate { it.name to it.getInt(null) }
        assertTrue("the library's error codes were not found: $codes", codes.values.containsAll((1..5) + (7..15)))

        codes.forEach { (name, code) ->
            assertFalse("$name took the cover off", AppCoverPolicy.opensAfterError(code, hasScreenLock = true))
            // Without one there is nothing to ask for, and the phone says so with this code.
            assertEquals(
                name,
                code == BiometricPrompt.ERROR_NO_DEVICE_CREDENTIAL,
                AppCoverPolicy.opensAfterError(code, hasScreenLock = false),
            )
        }
        // A phone maker's own codes, and none at all.
        listOf(-1, 0, 6, 16, 1000, 1001).forEach {
            assertFalse("code $it", AppCoverPolicy.opensAfterError(it, hasScreenLock = true))
            assertFalse("code $it", AppCoverPolicy.opensAfterError(it, hasScreenLock = false))
        }
    }

    @Test
    fun `coming back asks once each time the cover goes up, and never without a cover`() {
        assertTrue(AppCoverPolicy.asksOnResume(covered = true, askedSinceCovered = false))
        // The phone's own screen closed, which resumes the activity: the Unlock button is next.
        assertFalse(AppCoverPolicy.asksOnResume(covered = true, askedSinceCovered = true))
        assertFalse(AppCoverPolicy.asksOnResume(covered = false, askedSinceCovered = false))
        assertFalse(AppCoverPolicy.asksOnResume(covered = false, askedSinceCovered = true))
    }

    /** MR-937: the cover is in the app's own window, which still gets the keyboard. */
    @Test
    fun `a hardware key never reaches the app under the cover, but Back and volume still work`() {
        // Tab, an arrow or a letter: dropped, so focus cannot move onto a hidden control.
        assertEquals(
            AppCoverPolicy.CoverKey.DROP,
            AppCoverPolicy.keyWhileCovered(covered = true, systemKey = false, confirmReleased = false),
        )
        // Enter released asks to unlock, as the cover's button does.
        assertEquals(
            AppCoverPolicy.CoverKey.UNLOCK,
            AppCoverPolicy.keyWhileCovered(covered = true, systemKey = false, confirmReleased = true),
        )
        // Back (the cover turns it into "leave the app"), volume, media.
        assertEquals(
            AppCoverPolicy.CoverKey.PASS,
            AppCoverPolicy.keyWhileCovered(covered = true, systemKey = true, confirmReleased = false),
        )
        assertEquals(
            AppCoverPolicy.CoverKey.PASS,
            AppCoverPolicy.keyWhileCovered(covered = false, systemKey = false, confirmReleased = true),
        )
    }

    // ── Notification permission in context (A2-026) ────────────────────

    @Test
    fun `notifications are explained once, when a tunnel starts, on Android 13 and later`() {
        assertTrue(shouldExplainNotifications(sdkInt = 33, granted = false, alreadyExplained = false, tunnelStarting = true))
        // Not at launch: nothing is connecting yet (this used to prompt over Consent).
        assertFalse(shouldExplainNotifications(sdkInt = 33, granted = false, alreadyExplained = false, tunnelStarting = false))
        assertFalse(shouldExplainNotifications(sdkInt = 35, granted = false, alreadyExplained = true, tunnelStarting = true))
        assertFalse(shouldExplainNotifications(sdkInt = 35, granted = true, alreadyExplained = false, tunnelStarting = true))
        assertFalse(shouldExplainNotifications(sdkInt = 32, granted = false, alreadyExplained = false, tunnelStarting = true))
    }
}
