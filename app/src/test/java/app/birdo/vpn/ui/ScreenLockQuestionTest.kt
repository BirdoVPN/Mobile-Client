package app.birdo.vpn.ui

import android.app.Activity
import android.app.KeyguardManager
import android.content.ActivityNotFoundException
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ActivityController
import org.robolectric.annotation.Config

/**
 * Android 10's question before the Hide App Contents cover comes off, through
 * real activity starts, stops and results. The phone's own screen is an
 * activity over ours, so every step of it goes through our lifecycle.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ScreenLockQuestionTest {

    /** Calls the question where MainActivity does, with the feature on. */
    internal class Host : ComponentActivity() {
        var covered = true
        val question = ScreenLockQuestion(this) { covered = false }

        override fun onCreate(savedInstanceState: Bundle?) {
            super.onCreate(savedInstanceState)
            covered = AppCoverPolicy.coveredAtCreate(
                enabled = true,
                savedCovered = savedInstanceState?.getBoolean("covered"),
            )
            question.onCreate(savedInstanceState)
        }

        override fun onSaveInstanceState(outState: Bundle) {
            super.onSaveInstanceState(outState)
            outState.putBoolean("covered", covered)
            question.save(outState)
        }

        override fun onResume() {
            super.onResume()
            question.onResume()
            if (AppCoverPolicy.asksOnResume(covered, question.askedSinceCovered)) question.ask()
        }

        override fun onStop() {
            super.onStop()
            if (AppCoverPolicy.coverOnStop(enabled = true, authenticating = question.isUp, changingConfigurations = isChangingConfigurations)) {
                covered = true
                question.onCovered()
            }
        }

        @Deprecated("How a launcher starts an activity")
        override fun startActivityForResult(intent: Intent, requestCode: Int, options: Bundle?) {
            refusal?.let { throw it }
            @Suppress("DEPRECATION")
            super.startActivityForResult(intent, requestCode, options)
        }

        companion object {
            /** What a phone without the screen, or with a closed one, answers to its start. */
            var refusal: RuntimeException? = null
        }
    }

    private val keyguard = shadowOf(RuntimeEnvironment.getApplication().getSystemService(KeyguardManager::class.java))

    @Before
    fun setUp() {
        keyguard.setIsDeviceSecure(true)
        Host.refusal = null
    }

    /** The request code of the screen that was started last, or null if none was since the last look. */
    private fun Host.askedNow(): Int? = shadowOf(this).nextStartedActivityForResult?.requestCode

    private fun start(): ActivityController<Host> = Robolectric.buildActivity(Host::class.java).create().start().resume()

    /** The phone's screen covers ours. */
    private fun ActivityController<Host>.goesUnder() = pause().stop()

    private fun ActivityController<Host>.answered(request: Int, result: Int) = apply {
        restart()
        get().activityResultRegistry.dispatchResult(request, result, null)
        resume()
    }

    @Test
    fun `the right answer takes the cover off, and the app does not ask again until it was left`() {
        val app = start()
        val request = app.get().askedNow()
        assertNotNull("the start did not ask", request)
        assertTrue(app.goesUnder().get().covered)

        app.answered(request!!, Activity.RESULT_OK)
        assertFalse(app.get().covered)
        assertNull(app.get().askedNow())

        // Home, and back.
        app.goesUnder()
        assertTrue(app.get().covered)
        app.restart().resume()
        assertNotNull(app.get().askedNow())
    }

    @Test
    fun `backing out leaves the cover up with its button, and does not bring the screen straight back`() {
        val app = start()
        app.goesUnder().answered(app.get().askedNow()!!, Activity.RESULT_CANCELED)
        assertTrue(app.get().covered)
        assertNull("asked again by itself", app.get().askedNow())

        // The Unlock button.
        app.get().question.ask()
        val again = app.get().askedNow()
        assertNotNull(again)
        app.goesUnder().answered(again!!, Activity.RESULT_OK)
        assertFalse(app.get().covered)
    }

    /** With an enrolled biometric the phone's screen is see-through: ours is paused, and never stops. */
    @Test
    fun `an answer that comes without a stop counts the same`() {
        for ((result, covered) in listOf(Activity.RESULT_OK to false, Activity.RESULT_CANCELED to true)) {
            val app = start().pause()
            app.get().activityResultRegistry.dispatchResult(app.get().askedNow()!!, result, null)
            app.resume()
            assertEquals("result $result", covered, app.get().covered)
            assertNull("result $result: asked again by itself", app.get().askedNow())
        }
    }

    @Test
    fun `left after backing out, the app asks when the user comes back`() {
        val app = start()
        app.goesUnder().answered(app.get().askedNow()!!, Activity.RESULT_CANCELED)
        app.goesUnder().restart().resume()
        assertTrue(app.get().covered)
        assertNotNull(app.get().askedNow())
    }

    @Test
    fun `a second tap opens no second screen`() {
        val app = start()
        assertNotNull(app.get().askedNow())
        app.get().question.ask()
        assertNull(app.get().askedNow())
    }

    /** The app's process ends while the phone's screen is up; Android makes the activity anew for the answer. */
    @Test
    fun `an ended process still takes the answer, and asks no second time`() {
        for ((result, covered) in listOf(Activity.RESULT_OK to false, Activity.RESULT_CANCELED to true)) {
            val before = start()
            val request = before.get().askedNow()!!
            val saved = Bundle()
            before.goesUnder().saveInstanceState(saved).destroy()

            val after = Robolectric.buildActivity(Host::class.java).create(saved).start()
            assertTrue("open before the answer", after.get().covered)
            after.get().activityResultRegistry.dispatchResult(request, result, null)
            after.resume()
            assertEquals("result $result", covered, after.get().covered)
            assertNull("result $result: asked a second time", after.get().askedNow())
        }
    }

    /** A process that ended after the user had left is a new visit. */
    @Test
    fun `an ended process asks when the user had left the app`() {
        val before = start()
        before.goesUnder().answered(before.get().askedNow()!!, Activity.RESULT_OK)
        val saved = Bundle()
        before.goesUnder().saveInstanceState(saved).destroy()

        val after = Robolectric.buildActivity(Host::class.java).create(saved).start().resume()
        assertTrue(after.get().covered)
        assertNotNull(after.get().askedNow())
    }

    @Test
    fun `a phone without that screen, or with a closed one, opens the app each time`() {
        for (refusal in listOf(ActivityNotFoundException(), SecurityException())) {
            Host.refusal = refusal
            val app = start()
            assertFalse("$refusal at the start", app.get().covered)
            assertFalse(app.get().question.isUp)
            assertTrue("$refusal: not covered when the user leaves", app.goesUnder().get().covered)
            app.restart().resume()
            assertFalse("$refusal when the user comes back", app.get().covered)
        }
    }

    @Test
    fun `without a screen lock no screen is started`() {
        keyguard.setIsDeviceSecure(false)
        val app = start()
        assertNull(app.get().askedNow())
        assertFalse(app.get().question.isUp)
        assertFalse(app.get().question.askedSinceCovered)
    }
}
