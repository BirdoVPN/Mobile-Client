package app.birdo.vpn.data.auth

import android.content.Context
import android.content.SharedPreferences
import androidx.core.content.edit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * MR-1013: the secret of an abandoned sign-in does not stay on the phone, and
 * the one of a sign-in under way is not taken from it.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OAuthStateStoreTest {

    private lateinit var file: SharedPreferences
    private lateinit var store: OAuthStateStore

    @Before
    fun setup() {
        val context = RuntimeEnvironment.getApplication()
        file = context.getSharedPreferences("birdo_oauth_prefs", Context.MODE_PRIVATE)
        file.edit(commit = true) { clear() }
        store = OAuthStateStore(context)
        store.save("the verifier", "the state")
    }

    private fun startedAgo(minutes: Long) =
        file.edit(commit = true) { putLong("pkce_saved_at", System.currentTimeMillis() - minutes * 60_000) }

    @Test
    fun `an attempt older than ten minutes is deleted from the file`() {
        startedAgo(minutes = 11)
        store.dropExpired()
        assertTrue("left in the file: ${file.all.keys}", file.all.isEmpty())
    }

    @Test
    fun `an attempt from the future is deleted as well`() {
        startedAgo(minutes = -5)
        store.dropExpired()
        assertTrue("left in the file: ${file.all.keys}", file.all.isEmpty())
    }

    @Test
    fun `a sign-in that is still under way is kept`() {
        startedAgo(minutes = 9)
        store.dropExpired()
        assertEquals("the verifier" to "the state", store.load())
    }

    @Test
    fun `nothing to drop is fine`() {
        store.clear()
        store.dropExpired()
        assertNull(store.load())
    }
}
