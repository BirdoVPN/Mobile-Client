package app.birdo.vpn.utils

import android.util.Log
import java.io.File

/**
 * Removes what the crash reporter of earlier versions left on the device.
 *
 * The app sends no crash or error reports any more, and the SDK is out of it.
 * An install that updates from a version with the reporter can still hold
 * reports that were waiting to be sent, and the SDK's own install id. Both are
 * deleted unread at every process start; on a device without them this is two
 * look-ups. The stored choice goes with them (AppPreferences.forgetCrashReportChoice).
 */
internal object CrashReportLeftovers {

    private const val TAG = "CrashReportLeftovers"

    /** The SDK's queue, under the cache folder. */
    internal const val QUEUE_DIR = "sentry"

    /** The SDK's random id for this install, under the files folder. */
    internal const val INSTALL_ID_FILE = "INSTALLATION"

    /** Never throws: a file that cannot be deleted must not take the app down. */
    fun delete(cacheDir: File, filesDir: File) {
        for (left in listOf(File(cacheDir, QUEUE_DIR), File(filesDir, INSTALL_ID_FILE))) {
            if (left.exists() && !left.deleteRecursively()) Log.w(TAG, "could not delete what the old crash reporter left")
        }
    }
}
