package app.birdo.vpn.ui

import android.app.Activity
import android.content.ActivityNotFoundException
import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts

/**
 * How Android 10 asks before the Hide App Contents cover comes off: on the
 * phone's own screen, which takes a biometric if one is enrolled and else the
 * PIN, the pattern or the password. Later versions ask with the biometric
 * library's prompt, see [AppCoverPolicy.usesPrompt].
 *
 * That screen is an activity over ours. It pauses or stops ours, closing it
 * resumes ours, and ours can be made anew, or its process end, while it is
 * up. So the question is asked once each time the cover goes up; after that
 * the cover's Unlock button asks. The answer arrives before the activity
 * resumes.
 *
 * Made with the activity: an answer is only handed to a launcher that was
 * registered before the activity starts.
 */
internal class ScreenLockQuestion(private val activity: ComponentActivity, private val takeOff: () -> Unit) {

    /** While it is, a stop of our activity is not the user leaving the app. */
    var isUp = false
        private set

    /** Asked since the cover last went up, see [AppCoverPolicy.asksOnResume]. */
    var askedSinceCovered = false
        private set

    private val screen = activity.registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { answer ->
        isUp = false
        if (answer.resultCode == Activity.RESULT_OK) takeOff()
    }

    fun onCreate(saved: Bundle?) {
        askedSinceCovered = saved?.getBoolean(STATE_ASKED) ?: false
    }

    fun save(outState: Bundle) {
        outState.putBoolean(STATE_ASKED, askedSinceCovered)
    }

    /** Our activity is in front, so that screen is not. */
    fun onResume() {
        isUp = false
    }

    /** The cover went up: the next resume asks again. */
    fun onCovered() {
        askedSinceCovered = false
    }

    /** Shows it, once at a time. Without a screen lock there is nothing to show, and then the cover comes off unasked. */
    fun ask() {
        if (isUp) return
        val question = AppCoverPolicy.screenLockScreen(activity) ?: return
        askedSinceCovered = true
        isUp = true
        try {
            screen.launch(question)
        } catch (e: ActivityNotFoundException) {
            nothingToAskWith(e)
        } catch (e: SecurityException) {
            nothingToAskWith(e)
        }
    }

    /**
     * A phone without that screen, or whose maker keeps it closed to apps. We
     * know of none. The app would end at every start there, so it opens as it
     * does on a phone with no screen lock.
     */
    private fun nothingToAskWith(why: RuntimeException) {
        Log.w("BirdoSecurity", "This phone has no screen that asks for its screen lock", why)
        isUp = false
        takeOff()
    }

    private companion object {
        const val STATE_ASKED = "birdo.app_cover.asked"
    }
}
