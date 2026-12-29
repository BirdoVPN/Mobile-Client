package app.birdo.vpn.service

import android.content.Context
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.updateAll
import app.birdo.vpn.R
import app.birdo.vpn.data.preferences.AppPreferences
import app.birdo.vpn.widget.BirdoWidget
import io.mockk.Runs
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.every
import io.mockk.just
import io.mockk.mockk
import io.mockk.mockkStatic
import io.mockk.spyk
import io.mockk.unmockkAll
import io.mockk.verify
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test

/**
 * The Quick Settings tile and the home-screen widget read the state anew when
 * a process starts, also in a process in which the VPN service never runs.
 * That BirdoApp asks, when and how often is pinned in SessionRecoveryContractTest.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class TileAndWidgetAtAppStartTest {

    private val app = mockk<Context>(relaxed = true)

    @Before
    fun aNewProcess() {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        every { app.applicationContext } returns app
        setAppContext(null)
        mockkStatic(TileService::class)
        every { TileService.requestListeningState(any(), any()) } just Runs
        // The file of Glance's updateAll().
        mockkStatic("androidx.glance.appwidget.GlanceAppWidgetKt")
        coEvery { any<GlanceAppWidget>().updateAll(any()) } just Runs
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
        unmockkAll()
        setAppContext(null)
    }

    /** The context BirdoVpnService knows; null as in a process where its onCreate never ran. */
    private fun setAppContext(value: Context?) {
        BirdoVpnService::class.java.getDeclaredField("appContext").apply { isAccessible = true }.set(null, value)
    }

    @Test
    fun `an app start asks the tile and the widget once each, from the application's context`() {
        val caller = mockk<Context> { every { applicationContext } returns app }

        BirdoVpnService.refreshTileAndWidget(caller)

        verify(exactly = 1) { TileService.requestListeningState(any(), any()) }
        verify(exactly = 1) { TileService.requestListeningState(app, any()) }
        coVerify(timeout = 3_000, exactly = 1) { any<GlanceAppWidget>().updateAll(app) }
    }

    @Test
    fun `a state change reaches the tile in a process where the service never ran`() {
        BirdoVpnService.refreshTileAndWidget(app)

        // What VpnManager.onStateChanged and the service's updateState call.
        BirdoVpnService.requestTileRefresh()

        verify(exactly = 2) { TileService.requestListeningState(app, any()) }
        // The widget was asked at the start only; its refresh ends before the mocks do.
        coVerify(timeout = 3_000, exactly = 1) { any<GlanceAppWidget>().updateAll(app) }
    }

    @Test
    fun `a refused tile request does not reach the app's start, and the widget is still asked`() {
        every { TileService.requestListeningState(any(), any()) } throws SecurityException("refused")

        BirdoVpnService.refreshTileAndWidget(app)

        coVerify(timeout = 3_000, exactly = 1) { any<GlanceAppWidget>().updateAll(app) }
    }

    @Test
    fun `with nothing running both say Not connected, and the tile's drawing starts nothing`() {
        // The app start has asked: from here a request would go through.
        setAppContext(app)
        // Strict mocks: a call that is not a read of the state fails the test.
        val manager = mockk<VpnManager> {
            every { state } returns MutableStateFlow<VpnState>(VpnState.Disconnected)
            every { connectedServer } returns MutableStateFlow<String?>(null)
        }
        val picture = mockk<Tile>(relaxed = true)
        val tile = spyk(BirdoTileService())
        every { tile.qsTile } returns picture
        // Android's texts are not there in a plain unit test; any other text stops this one.
        every { tile.getString(R.string.status_not_connected) } returns "Not connected"
        tile.vpnManager = manager
        tile.appPreferences = mockk<AppPreferences> { every { showLocationInNotification } returns true }

        tile.onStartListening()

        // Drawn at once, and by the collector that follows the state while bound.
        verify(timeout = 3_000, atLeast = 2) { picture.updateTile() }
        tile.onStopListening()
        verify(atLeast = 2) { picture.state = Tile.STATE_INACTIVE }
        verify(exactly = 0) { picture.state = Tile.STATE_ACTIVE }
        verify(atLeast = 2) { tile.getString(R.string.status_not_connected) }
        // No request of its own: a picture never leads to the next one.
        verify(exactly = 0) { TileService.requestListeningState(any(), any()) }

        assertEquals(R.string.status_not_connected, BirdoWidget.widgetModel(VpnState.Disconnected, false).status)
    }
}
