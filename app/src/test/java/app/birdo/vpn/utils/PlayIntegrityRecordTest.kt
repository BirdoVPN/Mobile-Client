package app.birdo.vpn.utils

import android.content.Context
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * MR-997: what an install remembers of its Play Integrity check, over the real
 * preference file. The rule itself is [PlayIntegrityScheduleTest]'s, and who
 * calls [PlayIntegrityManager.markWorked] is VpnManagerTest's.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PlayIntegrityRecordTest {

    private val context: Context = RuntimeEnvironment.getApplication()
    private val now = 1_800_000_000_000L
    private val day = 24L * 60 * 60 * 1000

    private fun due(at: Long) = PlayIntegrityManager.isDueByRecord(context, at)

    @Test
    fun `an attempt alone has not worked, and is due again a day later`() {
        assertTrue("a new install", due(now))

        PlayIntegrityManager.recordAttempt(context, now)

        assertFalse("the same day", due(now + day - 1))
        assertTrue("the next day: nobody said that it worked", due(now + day))
    }

    @Test
    fun `once it has worked it is never due again, whatever the clock says`() {
        PlayIntegrityManager.recordAttempt(context, now)
        PlayIntegrityManager.markWorked(context)

        for (at in listOf(now + day, now + 31 * day, now + 3650 * day, now - day)) {
            assertFalse("due at $at", due(at))
        }
    }

    @Test
    fun `an install checked by an earlier version is not asked again`() {
        // The file, as versions up to 1.4.42 wrote it after a token from Google.
        context.getSharedPreferences("birdo_attestation", Context.MODE_PRIVATE).edit()
            .putLong("last_attempt_ms", now).putBoolean("last_ok", true).commit()

        assertFalse(due(now + 31 * day))
    }
}
