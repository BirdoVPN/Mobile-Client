package app.birdo.vpn

import android.content.ComponentName
import android.content.Context
import android.service.quicksettings.TileService
import androidx.core.content.ContextCompat
import app.birdo.vpn.service.BirdoTileService
import app.birdo.vpn.service.BirdoVpnService
import io.mockk.every
import io.mockk.mockkStatic
import io.mockk.unmockkAll
import io.mockk.verify
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import java.util.concurrent.CopyOnWriteArrayList

/** Android's side of the tile: keeps each request to bind it for a new picture. */
@Implements(TileService::class)
class TileRequests {
    companion object {
        val made = CopyOnWriteArrayList<ComponentName>()

        @JvmStatic
        @Implementation
        fun requestListeningState(@Suppress("UNUSED_PARAMETER") context: Context, component: ComponentName) {
            made += component
        }
    }
}

/**
 * The tile request of a real BirdoApp start, in a process in which the VPN
 * service has not run: made once, whatever Android answers to the resume, and
 * starting nothing itself.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [TileRequests::class])
class ProcessStartTileRequestTest {

    private val app = RuntimeEnvironment.getApplication() as BirdoApp
    private val ourTile = ComponentName(app, BirdoTileService::class.java)

    @After
    fun tearDown() = unmockkAll()

    /** BirdoApp's startup worker has ended, so whatever a start asks for has been asked. */
    private fun startupIsDone() =
        Thread.getAllStackTraces().keys.filter { it.name == "birdo-startup" }.forEach { it.join(10_000) }

    /** The tile requests of one app start; the start Robolectric made itself is not counted. */
    private fun tileRequestsOfAStart(): List<ComponentName> {
        startupIsDone()
        TileRequests.made.clear()
        app.onCreate()
        startupIsDone()
        return TileRequests.made.toList()
    }

    @Test
    fun `an app start asks once for a new picture of the tile, and starts no service for it`() {
        app.appPreferences.sessionShouldBeUp = false

        assertEquals(listOf(ourTile), tileRequestsOfAStart())
        assertNull(shadowOf(app).nextStartedService)
    }

    @Test
    fun `an app start whose service Android refuses still asks for a new picture of the tile`() {
        app.appPreferences.sessionShouldBeUp = true
        mockkStatic(ContextCompat::class)
        every { ContextCompat.startForegroundService(any(), any()) } throws IllegalStateException("not allowed from the background")

        assertEquals(listOf(ourTile), tileRequestsOfAStart())
        verify(exactly = 1) { ContextCompat.startForegroundService(any(), any()) }
    }

    @Test
    fun `an app start resumes a session the user wanted, as before`() {
        app.appPreferences.sessionShouldBeUp = true

        tileRequestsOfAStart()

        val started = shadowOf(app)
        assertEquals(BirdoVpnService.ACTION_RESUME_SESSION, started.nextStartedService?.action)
        assertNull("one start of the service, no more", started.nextStartedService)
    }
}
