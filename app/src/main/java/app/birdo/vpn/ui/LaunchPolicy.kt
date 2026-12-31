package app.birdo.vpn.ui

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.biometric.BiometricManager.Authenticators
import androidx.biometric.BiometricPrompt
import app.birdo.vpn.R

/**
 * When the Hide App Contents cover goes up, and what takes it off. The rules
 * are pure, so unit tests pin them; MainActivity only feeds them facts.
 */
internal object AppCoverPolicy {

    /**
     * On create: covered when the feature is on, unless this is a RECREATION of
     * an activity that was uncovered. Folding or unfolding a foldable, or the
     * system switching dark mode, recreates the activity, and each one used to
     * raise the cover and a fresh biometric prompt in the middle of use (A2-046).
     * [savedCovered] is null on a real cold start.
     */
    fun coveredAtCreate(enabled: Boolean, savedCovered: Boolean?): Boolean =
        enabled && (savedCovered ?: true)

    /**
     * On stop: raise the cover so returning to the app asks again, except
     * while a prompt is up (the device-credential fallback backgrounds us, and
     * covering there loops the prompt) and during a configuration-change
     * recreation, which is not the user leaving.
     */
    fun coverOnStop(enabled: Boolean, authenticating: Boolean, changingConfigurations: Boolean): Boolean =
        enabled && !authenticating && !changingConfigurations

    /**
     * Whether the biometric library's prompt asks. On Android 10 the phone's
     * own screen does instead ([screenLockScreen]): there the prompt takes a
     * strong biometric or the screen lock only one at a time, and on a phone
     * without a biometric reader it ends before it shows the PIN.
     */
    fun usesPrompt(sdkInt: Int): Boolean = sdkInt >= Build.VERSION_CODES.R

    /** The prompt that takes the cover off, from Android 11: a biometric or the screen lock. */
    fun promptInfo(context: Context): BiometricPrompt.PromptInfo =
        BiometricPrompt.PromptInfo.Builder()
            .setTitle(context.getString(R.string.app_cover_prompt_title))
            .setSubtitle(context.getString(R.string.app_cover_prompt_subtitle))
            .setAllowedAuthenticators(Authenticators.BIOMETRIC_STRONG or Authenticators.DEVICE_CREDENTIAL)
            .build()

    /**
     * The phone's own screen for its lock, or null if it has none. Deprecated
     * in favour of the prompt, which is no choice on Android 10.
     */
    @Suppress("DEPRECATION")
    fun screenLockScreen(context: Context): Intent? =
        context.getSystemService(KeyguardManager::class.java).createConfirmDeviceCredentialIntent(
            context.getString(R.string.app_cover_prompt_title),
            context.getString(R.string.app_cover_prompt_subtitle),
        )

    /** Whether the phone has a PIN, a pattern or a password. No biometric can be enrolled without one. */
    fun hasScreenLock(context: Context): Boolean =
        context.getSystemService(KeyguardManager::class.java).isDeviceSecure

    /**
     * Whether the cover comes off with no prompt. Only on a phone with no
     * screen lock: there is nothing to ask for, and nobody may be locked out
     * of their own VPN.
     */
    fun opensUnasked(hasScreenLock: Boolean): Boolean = !hasScreenLock

    /**
     * Whether an error of the prompt takes the cover off. With a screen lock
     * none does: the cover stays up, and its Unlock button asks again. The one
     * that can is the [opensUnasked] case, met when the screen lock was
     * removed while the prompt was up.
     */
    fun opensAfterError(errorCode: Int, hasScreenLock: Boolean): Boolean =
        errorCode == BiometricPrompt.ERROR_NO_DEVICE_CREDENTIAL && opensUnasked(hasScreenLock)

    /**
     * Whether coming to the foreground asks. Backing out of the phone's own
     * screen ([ScreenLockQuestion]) resumes us; asking there again would bring
     * it straight back, and nobody would reach the Unlock button.
     */
    fun asksOnResume(covered: Boolean, askedSinceCovered: Boolean): Boolean = covered && !askedSinceCovered

    /** What a hardware key does while the cover is up. */
    enum class CoverKey { PASS, UNLOCK, DROP }

    /**
     * A hardware key while covered (MR-937). The cover is drawn in the app's
     * own window now, not a Dialog window of its own that took the keyboard,
     * so the app underneath would still get Tab, the arrows and Enter: focus
     * moved onto a control nobody can see, and Enter pressed it. Every key is
     * dropped except the system ones (Back, which the cover turns into "leave
     * the app"; volume; media), and Enter, Space or the D-pad centre, released,
     * asks to unlock like the cover's button.
     */
    fun keyWhileCovered(covered: Boolean, systemKey: Boolean, confirmReleased: Boolean): CoverKey = when {
        !covered || systemKey -> CoverKey.PASS
        confirmReleased -> CoverKey.UNLOCK
        else -> CoverKey.DROP
    }
}

/**
 * Whether to explain, and then ask for, the notification permission now.
 *
 * Asked ONCE per install, in context: when the first tunnel starts coming up,
 * the moment the connection notification becomes relevant. It used to be a
 * bare system prompt fired from onCreate, over the consent screen on first
 * launch and again on the next launch after a denial (A2-026). Only Android 13+
 * has a runtime notification permission.
 */
internal fun shouldExplainNotifications(
    sdkInt: Int,
    granted: Boolean,
    alreadyExplained: Boolean,
    tunnelStarting: Boolean,
): Boolean = sdkInt >= Build.VERSION_CODES.TIRAMISU && !granted && !alreadyExplained && tunnelStarting
