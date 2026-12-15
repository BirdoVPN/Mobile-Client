package app.birdo.vpn.ui.viewmodel

import androidx.lifecycle.viewModelScope
import app.birdo.vpn.data.auth.TokenManager
import app.birdo.vpn.data.model.ClientConfigResponse
import app.birdo.vpn.data.model.SubscriptionStatus
import app.birdo.vpn.data.model.VpnServer
import app.birdo.vpn.data.preferences.AppPreferences
import app.birdo.vpn.data.repository.ApiResult
import app.birdo.vpn.data.repository.BirdoRepository
import app.birdo.vpn.service.BirdoVpnService
import app.birdo.vpn.service.RelayRetryLanding
import app.birdo.vpn.service.SelectionOrigin
import app.birdo.vpn.service.SessionCopy
import app.birdo.vpn.service.VpnManager
import app.birdo.vpn.service.VpnState
import app.birdo.vpn.shared.model.PlanFeature
import app.birdo.vpn.shared.model.PlanGates
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.every
import io.mockk.mockk
import io.mockk.unmockkAll
import io.mockk.verify
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class VpnViewModelTest {

    private val state = MutableStateFlow<VpnState>(VpnState.Disconnected)
    private val switching = MutableStateFlow(false)
    private val sessionExpired = MutableStateFlow(false)
    private val connectedId = MutableStateFlow<String?>(null)
    private val sessionGate = MutableStateFlow<Boolean?>(null)

    /** MR-2595: the retry's notice and where it landed, as VpnManager publishes them. */
    private val relayRetryNotice = MutableStateFlow<String?>(null)
    private val relayRetryLanded = MutableSharedFlow<RelayRetryLanding>(extraBufferCapacity = 1)

    private lateinit var vpnManager: VpnManager
    private lateinit var repository: BirdoRepository
    private lateinit var prefs: AppPreferences
    private lateinit var tokenManager: TokenManager

    /** The VM reads its copy through the application context: the shipped strings.xml here. */
    private val appContext: android.content.Context = mockk(relaxed = true) {
        every { getString(any()) } answers { app.birdo.vpn.testing.StringsXml.get(firstArg()) }
    }

    @Before
    fun setup() {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        vpnManager = mockk(relaxed = true)
        repository = mockk(relaxed = true)
        prefs = mockk(relaxed = true)
        tokenManager = mockk(relaxed = true)
        every { vpnManager.state } returns state
        every { vpnManager.switching } returns switching
        every { vpnManager.sessionExpired } returns sessionExpired
        every { vpnManager.connectedServer } returns MutableStateFlow(null)
        every { vpnManager.connectedServerId } returns connectedId
        every { vpnManager.sessionShieldGate } returns sessionGate
        every { vpnManager.dialActive } returns MutableStateFlow(false)
        every { vpnManager.quotaGrace } returns MutableStateFlow(null)
        every { vpnManager.stealthNotice } returns MutableStateFlow(null)
        every { vpnManager.relayRetryNotice } returns relayRetryNotice
        every { vpnManager.relayRetryLanded } returns relayRetryLanded
        every { vpnManager.accountRestriction } returns MutableStateFlow(null)
        every { vpnManager.deviceNotice } returns MutableStateFlow(null)
        every { vpnManager.connectedSince } returns MutableStateFlow(0L)
        every { vpnManager.activeMultiHopRoute } returns null
        every { vpnManager.isVpnPermissionGranted() } returns true
        every { repository.cachedSubscriptionOrNull() } returns null
        every { tokenManager.isLoggedIn() } returns false
        every { prefs.autoConnect } returns false
        every { prefs.hasAcceptedCurrentConsent } returns false
        every { prefs.multiHopEnabled } returns false
        every { prefs.favoriteServers } returns emptySet()
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
        unmockkAll()
        setKillSwitchFlow(false)
        setNotArmedFlow(null)
    }

    private fun setNotArmedFlow(value: String?) {
        val field = BirdoVpnService::class.java.getDeclaredField("_killSwitchNotArmedFlow")
        field.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        (field.get(null) as MutableStateFlow<String?>).value = value
    }

    private fun setKillSwitchFlow(value: Boolean) {
        val field = BirdoVpnService::class.java.getDeclaredField("_killSwitchActiveFlow")
        field.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        (field.get(null) as MutableStateFlow<Boolean>).value = value
    }

    private fun viewModel() = VpnViewModel(vpnManager, repository, prefs, tokenManager, appContext)

    private fun server(id: String, country: String, load: Int, accessible: Boolean = true) = VpnServer(
        id = id, name = id, country = country, countryCode = "XX", city = country,
        hostname = "$id.birdo.app", ipAddress = "1.2.3.4", port = 51820, load = load,
        minPlan = "RECON", accessible = accessible, isPremium = false, isHighSpeed = false,
        isPortForwarding = false, isOnline = true,
    )

    // ── MR-1517: the server's plan table reaches the dial guard ──────────

    private fun armMultiHop(plan: String, gates: PlanGates) {
        every { prefs.multiHopEnabled } returns true
        every { prefs.multiHopEntryNodeId } returns "de-1"
        every { prefs.multiHopExitNodeId } returns "nl-1"
        every { repository.cachedSubscriptionOrNull() } returns SubscriptionStatus(plan = plan)
        coEvery { repository.getClientConfig() } returns ApiResult.Success(ClientConfigResponse())
        every { repository.cachedPlanGates() } returns gates
    }

    @Test
    fun `Connect builds Multi-Hop for a plan the server's table gives it to`() = runTest {
        val gates = mapOf("OPERATIVE" to mapOf(PlanFeature.MULTI_HOP to true))
        armMultiHop("OPERATIVE", gates)
        val vm = viewModel()
        vm.fetchClientConfig()
        assertEquals(gates, vm.uiState.value.planGates)

        vm.connect()

        coVerify(exactly = 1) { vpnManager.connectMultiHop("de-1", "nl-1") }
        coVerify(exactly = 0) { vpnManager.connect(any()) }
    }

    @Test
    fun `Connect never builds Multi-Hop for a plan the server's table takes it from`() = runTest {
        armMultiHop("SOVEREIGN", mapOf("SOVEREIGN" to mapOf(PlanFeature.MULTI_HOP to false)))
        val vm = viewModel()
        vm.fetchClientConfig()

        vm.connect()

        coVerify(exactly = 0) { vpnManager.connectMultiHop(any(), any()) }
    }

    // ── MR-2373: a BirdoShield gate flipped while connected ───────────────

    /**
     * Owner 2026-11-20: when the server turns the gate on during a CONNECTED
     * session the app does not reconnect; the next dial reads the new gate, and
     * the BirdoShield row says "Applies when you next connect".
     */
    @Test
    fun `MR-2373 a gate the server turns on while connected never re-dials, and the row says it applies next time`() = runTest {
        state.value = VpnState.Connected
        sessionGate.value = false
        coEvery { repository.getClientConfig() } returns ApiResult.Success(ClientConfigResponse(dnsFilteringAvailable = true))
        val vm = viewModel()
        try {
            vm.fetchClientConfig()

            val ui = vm.uiState.value
            assertEquals(true, ui.dnsFilteringAvailable)
            assertEquals("the session's own gate reaches the UI", false, ui.sessionShieldGate)
            verify { prefs.dnsFilteringGateOn = true }
            verify(exactly = 0) { vpnManager.requestSettingsReapply() }
            coVerify(exactly = 0) { vpnManager.connect(any()) }
            coVerify(exactly = 0) { vpnManager.connectMultiHop(any(), any()) }
            coVerify(exactly = 0) { vpnManager.disconnect() }
            val row = app.birdo.vpn.ui.screen.birdoShieldRowState(
                dnsFilteringEnabled = true,
                dnsFilteringAvailable = ui.dnsFilteringAvailable,
                sessionShieldGate = app.birdo.vpn.ui.screen.liveSessionShieldGate(ui.vpnState, ui.sessionShieldGate),
            )
            assertTrue(row.appliesWhenNextConnected)

            // A dial under the new gate (the user's next connect): nothing left to apply.
            sessionGate.value = true
            assertFalse(
                app.birdo.vpn.ui.screen.birdoShieldRowState(
                    true, vm.uiState.value.dnsFilteringAvailable, false,
                    app.birdo.vpn.ui.screen.liveSessionShieldGate(vm.uiState.value.vpnState, vm.uiState.value.sessionShieldGate),
                ).appliesWhenNextConnected,
            )
        } finally {
            endSession()
        }
    }

    /**
     * Owner 2026-11-25: the other direction, while connected. Owner L1
     * (2026-12-02): the row reads OFF and greyed, the next connect's state,
     * and the session keeps filtering until it ends.
     */
    @Test
    fun `MR-2373 a gate the server turns off while connected never re-dials, and the row stays OFF and greyed with the note until the session ends`() = runTest {
        state.value = VpnState.Connected
        sessionGate.value = true
        every { prefs.dnsFilteringGateOn } returns true
        coEvery { repository.getClientConfig() } returns ApiResult.Success(ClientConfigResponse(dnsFilteringAvailable = false))
        val vm = viewModel()
        try {
            vm.fetchClientConfig()

            val ui = vm.uiState.value
            assertEquals(false, ui.dnsFilteringAvailable)
            verify { prefs.dnsFilteringGateOn = false }
            verify(exactly = 0) { vpnManager.requestSettingsReapply() }
            coVerify(exactly = 0) { vpnManager.connect(any()) }
            coVerify(exactly = 0) { vpnManager.connectMultiHop(any(), any()) }
            coVerify(exactly = 0) { vpnManager.disconnect() }
            val row = app.birdo.vpn.ui.screen.birdoShieldRowState(
                dnsFilteringEnabled = true,
                dnsFilteringAvailable = ui.dnsFilteringAvailable,
                sessionShieldGate = app.birdo.vpn.ui.screen.liveSessionShieldGate(ui.vpnState, ui.sessionShieldGate),
            )
            assertTrue(row.visible)
            assertFalse("reads OFF: what the next connect gets (owner L1)", row.checked)
            assertFalse("greyed", row.enabled)
            assertTrue(row.appliesWhenNextConnected)

            // The session ends: the row goes, as the 2026-11-13 rule says.
            endSession()
            assertFalse(
                app.birdo.vpn.ui.screen.birdoShieldRowState(
                    true, vm.uiState.value.dnsFilteringAvailable, false,
                    app.birdo.vpn.ui.screen.liveSessionShieldGate(vm.uiState.value.vpnState, vm.uiState.value.sessionShieldGate),
                ).visible,
            )
        } finally {
            endSession()
        }
    }

    // ── A1-007: the permission grant replays the exact dial ───────────────

    @Test
    fun `granting VPN permission after a Multi-Hop dial connects Multi-Hop, never a single hop`() = runTest {
        every { vpnManager.isVpnPermissionGranted() } returns false
        val vm = viewModel()
        vm.connectMultiHop("de-1", "nl-1")
        assertTrue(vm.uiState.value.needsVpnPermission)

        every { vpnManager.isVpnPermissionGranted() } returns true
        vm.onVpnPermissionGranted()

        coVerify(exactly = 1) { vpnManager.connectMultiHop("de-1", "nl-1") }
        coVerify(exactly = 0) { vpnManager.connect(any()) }
        assertFalse(vm.uiState.value.needsVpnPermission)
    }

    @Test
    fun `a denied permission forgets the dial and says why`() = runTest {
        every { vpnManager.isVpnPermissionGranted() } returns false
        val vm = viewModel()
        vm.connectMultiHop("de-1", "nl-1")

        vm.onVpnPermissionDenied()
        vm.onVpnPermissionGranted()

        coVerify(exactly = 0) { vpnManager.connectMultiHop(any(), any()) }
        assertEquals(SessionCopy.VPN_PERMISSION, vm.uiState.value.connectError)
    }

    // ── A1-008 / P1-parity-001: no second dial beside a recovery ──────────

    @Test
    fun `Connect is a no-op while the supervisor is reconnecting`() = runTest {
        val vm = viewModel()
        state.value = VpnState.Reconnecting(2)

        vm.connect()
        vm.quickConnect()
        vm.connectMultiHop("de-1", "nl-1")

        coVerify(exactly = 0) { vpnManager.connect(any()) }
        coVerify(exactly = 0) { vpnManager.quickConnect() }
        coVerify(exactly = 0) { vpnManager.connectMultiHop(any(), any()) }
    }

    // ── A2-011 / A2-012: one banner, per-surface errors ───────────────────

    @Test
    fun `a connect failure is not copied into a second banner`() = runTest {
        coEvery { repository.getServers(any()) } returns ApiResult.Success(listOf(server("s1", "DE", 10)))
        coEvery { vpnManager.connect(any(), any(), any()) } returns ApiResult.Error("Upgrade required", 426)
        val vm = viewModel()
        vm.loadServers()

        vm.connect()

        // Whoever chose it (MR-2492's tests below pin that).
        coVerify(exactly = 1) { vpnManager.connect("s1", any(), any()) }
        // VpnManager publishes the failure as the session's Error; the screen
        // draws that one banner.
        assertNull(vm.uiState.value.connectError)
    }

    @Test
    fun `each screen keeps its own error`() = runTest {
        coEvery { repository.getPortForwards() } returns ApiResult.Error("Port forwarding unavailable")
        coEvery { repository.deletePortForward(any()) } returns ApiResult.Error("Could not delete")
        coEvery { repository.getServers(any()) } returns ApiResult.Error("Servers unavailable")
        val vm = viewModel()

        vm.loadPortForwards()
        vm.loadServers()
        assertEquals("Port forwarding unavailable", vm.uiState.value.portForwardError)
        assertEquals("Servers unavailable", vm.uiState.value.serversError)
        assertNull(vm.uiState.value.connectError)

        vm.deletePortForward("pf-1")
        assertEquals("Could not delete", vm.uiState.value.portForwardError)

        vm.dismissConnectError()
        assertEquals("Could not delete", vm.uiState.value.portForwardError)
    }

    // ── A1-023: K10 on Android ────────────────────────────────────────────

    @Test
    fun `the pre-selected server is the lowest-load usable one, not the first alphabetically`() = runTest {
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(server("a", "Austria", load = 90), server("z", "Zambia", load = 5), server("b", "Belgium", 1, accessible = false)),
        )
        val vm = viewModel()

        vm.loadServers()

        assertEquals("z", vm.uiState.value.selectedServer?.id)
    }

    // ── A1-044, P1-parity-003/-016/-017: the state stream ────────────────

    @Test
    fun `the kill-switch banner follows the block, not only connection changes`() = runTest {
        val vm = viewModel()
        setKillSwitchFlow(true)
        assertTrue(vm.uiState.value.killSwitchActive)
        setKillSwitchFlow(false)
        assertFalse(vm.uiState.value.killSwitchActive)
    }

    @Test
    fun `a switch and a Multi-Hop route reach the screen`() = runTest {
        every { vpnManager.activeMultiHopRoute } returns ("de-1" to "nl-1")
        val vm = viewModel()

        switching.value = true
        state.value = VpnState.Connecting
        assertTrue(vm.uiState.value.switching)
        assertEquals("de-1", vm.uiState.value.liveMultiHopEntryId)

        switching.value = false
        state.value = VpnState.Connected
        assertTrue(vm.uiState.value.multiHopActive)

        state.value = VpnState.Disconnected
        assertNull(vm.uiState.value.liveMultiHopEntryId)
    }

    // ── REVIEW-AND-003: Auto-Connect's fallback ───────────────────────────

    private fun autoConnectReady() {
        every { prefs.autoConnect } returns true
        every { prefs.hasAcceptedCurrentConsent } returns true
        every { tokenManager.isLoggedIn() } returns true
        every { prefs.lastServerId } returns "srv-1"
        every { prefs.lastKnownPlan } returns null
    }

    @Test
    fun `a Cancel during Auto-Connect is not undone by a fallback quick connect`() = runTest {
        autoConnectReady()
        coEvery { vpnManager.connect("srv-1") } returns ApiResult.Error(VpnManager.SUPERSEDED)
        viewModel()
        testScheduler.advanceTimeBy(2_000)
        testScheduler.runCurrent()
        coVerify(exactly = 1) { vpnManager.connect("srv-1") }
        coVerify(exactly = 0) { vpnManager.quickConnect() }
    }

    @Test
    fun `Auto-Connect falls back only when the saved server is gone or locked`() {
        assertTrue(VpnViewModel.fallsBackToQuickConnect(ApiResult.Error("Server not found", 404)))
        assertTrue(VpnViewModel.fallsBackToQuickConnect(ApiResult.Error("Requires a higher plan", 403)))
        assertFalse(VpnViewModel.fallsBackToQuickConnect(ApiResult.Error(VpnManager.SUPERSEDED)))
        assertFalse("the watchdog", VpnViewModel.fallsBackToQuickConnect(ApiResult.Error(SessionCopy.NO_TUNNEL)))
        assertFalse(VpnViewModel.fallsBackToQuickConnect(ApiResult.Error(SessionCopy.UPDATE_REQUIRED, 426)))
        assertFalse(VpnViewModel.fallsBackToQuickConnect(ApiResult.Error(SessionCopy.SESSION_EXPIRED, 401)))
        assertFalse(VpnViewModel.fallsBackToQuickConnect(ApiResult.Error("timeout", 0)))
    }

    // ── The selection a fresh process starts with ─────────────────────────

    @Test
    fun `a fresh process selects the user's last server, not the best one`() = runTest {
        every { prefs.lastServerId } returns "br-1"
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(server("ca-1", "Canada", load = 5), server("br-1", "Brazil", load = 60)),
        )
        val vm = viewModel()
        vm.loadServers()
        // The emulator, 2026-09-30: São Paulo became Toronto after a crash,
        // and the next Always-on boot dialled Toronto as "the last server".
        assertEquals("br-1", vm.uiState.value.selectedServer?.id)
    }

    @Test
    fun `a last server this plan can no longer use falls back to the best one`() = runTest {
        every { prefs.lastServerId } returns "br-1"
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(server("ca-1", "Canada", load = 5), server("br-1", "Brazil", load = 60, accessible = false)),
        )
        val vm = viewModel()
        vm.loadServers()
        assertEquals("ca-1", vm.uiState.value.selectedServer?.id)
    }

    // ── MR-2492: who chose the server Connect dials ───────────────────────
    //
    // A server the client chose may move to another country once if it goes
    // offline; a location the user picked never leaves its country. VpnManager
    // keeps the rule; the ViewModel says which kind of pick Connect dials.

    private fun twoServers() {
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(server("a", "Austria", load = 90), server("z", "Zambia", load = 5)),
        )
    }

    @Test
    fun `MR-2492 Connect dials the pre-selected best server as the client's pick`() = runTest {
        twoServers()
        val vm = viewModel()
        vm.loadServers()

        vm.connect()

        coVerify(exactly = 1) { vpnManager.connect("z", null, SelectionOrigin.AUTOMATIC) }
    }

    @Test
    fun `MR-2492 a location the user tapped is dialled as the user's, the pre-selected one included`() = runTest {
        twoServers()
        val vm = viewModel()
        vm.loadServers()

        vm.pick("a")
        vm.connect()
        coVerify(exactly = 1) { vpnManager.connect("a", null, SelectionOrigin.USER) }

        // Tapping the server the client had pre-selected makes it the user's too.
        vm.pick("z")
        vm.connect()
        coVerify(exactly = 1) { vpnManager.connect("z", null, SelectionOrigin.USER) }
        coVerify(exactly = 0) { vpnManager.connect(any(), any(), SelectionOrigin.AUTOMATIC) }
    }

    @Test
    fun `MR-2492 a fresh process dials the last server as the client's pick when the client chose it`() = runTest {
        every { prefs.lastServerId } returns "br-1"
        every { prefs.lastServerAutoPicked } returns true
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(server("ca-1", "Canada", load = 5), server("br-1", "Brazil", load = 60)),
        )
        val vm = viewModel()
        vm.loadServers()

        vm.connect()

        coVerify(exactly = 1) { vpnManager.connect("br-1", null, SelectionOrigin.AUTOMATIC) }
    }

    @Test
    fun `MR-2492 a fresh process dials the last server as the user's when the user picked it`() = runTest {
        every { prefs.lastServerId } returns "br-1"
        every { prefs.lastServerAutoPicked } returns false
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(server("ca-1", "Canada", load = 5), server("br-1", "Brazil", load = 60)),
        )
        val vm = viewModel()
        vm.loadServers()

        vm.connect()

        coVerify(exactly = 1) { vpnManager.connect("br-1", null, SelectionOrigin.USER) }
    }

    @Test
    fun `MR-2492 Auto-Connect dials the last server as whoever chose it`() = runTest {
        autoConnectReady()
        every { prefs.lastServerAutoPicked } returns true
        coEvery { vpnManager.connect(any(), any(), any()) } returns
            ApiResult.Success(app.birdo.vpn.data.model.ConnectResponse(success = true))
        viewModel()
        testScheduler.advanceTimeBy(2_000)
        testScheduler.runCurrent()

        coVerify(exactly = 1) { vpnManager.connect("srv-1", null, SelectionOrigin.AUTOMATIC) }
    }

    // ── MR-2595: Home follows the one retry after no first handshake ──────
    //
    // The card names the server the tunnel landed on, and the next Connect
    // dials it as whoever chose the location it replaced: Desktop #470's M1
    // was a moved user pick relabelled as automatic, which then left its
    // country on the next retry.

    @Test
    fun `MR-2595 the retry's notice reaches Home while it runs`() = runTest {
        val vm = viewModel()

        relayRetryNotice.value = SessionCopy.RELAY_RETRY_SAME_COUNTRY
        assertEquals(SessionCopy.RELAY_RETRY_SAME_COUNTRY, vm.uiState.value.relayRetryNotice)

        relayRetryNotice.value = null
        assertNull(vm.uiState.value.relayRetryNotice)
    }

    @Test
    fun `MR-2595 the card follows the retry of the client's pick, and Connect dials it as the client's`() = runTest {
        twoServers()
        val vm = viewModel()
        vm.loadServers()
        // The pre-selected best server (z) did not answer; the retry landed on a.
        assertEquals("z", vm.uiState.value.selectedServer?.id)

        relayRetryLanded.tryEmit(RelayRetryLanding(server("a", "Austria", load = 90), SelectionOrigin.AUTOMATIC))
        runCurrent()

        assertEquals("a", vm.uiState.value.selectedServer?.id)
        vm.connect()
        coVerify(exactly = 1) { vpnManager.connect("a", null, SelectionOrigin.AUTOMATIC) }
    }

    @Test
    fun `MR-2595 a user's pick the retry moved stays the user's`() = runTest {
        twoServers()
        val vm = viewModel()
        vm.loadServers()
        // The user tapped z (the pre-selected one too), which did not answer.
        vm.pick("z")

        relayRetryLanded.tryEmit(RelayRetryLanding(server("a", "Austria", load = 90), SelectionOrigin.USER))
        runCurrent()

        assertEquals("a", vm.uiState.value.selectedServer?.id)
        vm.connect()
        coVerify(exactly = 1) { vpnManager.connect("a", null, SelectionOrigin.USER) }
        coVerify(exactly = 0) { vpnManager.connect(any(), any(), SelectionOrigin.AUTOMATIC) }
    }

    @Test
    fun `MR-2595 the card follows a retry that landed on a server the screen's list does not have yet`() = runTest {
        twoServers()
        val vm = viewModel()
        vm.loadServers()

        relayRetryLanded.tryEmit(RelayRetryLanding(server("new-1", "Norway", load = 1), SelectionOrigin.USER))
        runCurrent()

        assertEquals("new-1", vm.uiState.value.selectedServer?.id)
    }

    // ── Round 7, item 4: a switch the network cut short ───────────────────

    /**
     * VpnManager's offline branch hands the session the switch was moving back
     * to the supervisor: it waits for the network and re-dials
     * prefs.lastServerId. The selection stayed on the tapped server. It must
     * follow the re-dial — here deliberately not the previous LABEL, which a
     * tap while disconnected had moved off the session's server.
     */
    // ── A-M79: the screen names the server the tunnel is on ──────────────

    /** Connected on [live], three nodes listed, the selection on [live]. */
    private fun TestScope.connectedOn(live: String): VpnViewModel {
        every { prefs.lastServerId } returns live
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(server("a-1", "Austria", load = 5), server("b-1", "Belgium", load = 10), server("c-1", "Chile", load = 20)),
        )
        val vm = viewModel()
        vm.loadServers()
        state.value = VpnState.Connected
        connectedId.value = live
        assertEquals(live, vm.uiState.value.selectedServer?.id)
        return vm
    }

    /** A Connected session polls its counters forever, and runTest would wait out that loop. */
    private fun endSession() {
        state.value = VpnState.Disconnected
    }

    private fun VpnViewModel.pick(id: String) = selectServer(uiState.value.servers.first { it.id == id })

    @Test
    fun `a second pick seconds after the first, never applied by the tunnel, ends on the live server`() = runTest {
        val vm = connectedOn("c-1")
        try {
            // A applies at once, as a live rebuild does: the tunnel is on A.
            coEvery { vpnManager.connect("a-1", any()) } coAnswers {
                connectedId.value = "a-1"
                ApiResult.Success(app.birdo.vpn.data.model.ConnectResponse(success = true))
            }
            // B arrives 2.5 s later and is dropped by the manager: the tunnel stays on A.
            coEvery { vpnManager.connect("b-1", any()) } coAnswers {
                delay(2_500)
                ApiResult.Error(VpnManager.SUPERSEDED)
            }

            vm.pick("a-1")
            assertEquals("a-1", vm.uiState.value.selectedServer?.id)
            delay(2_500)
            vm.pick("b-1")
            // Not advanceUntilIdle: a Connected session polls its counters forever.
            advanceTimeBy(3_000)
            runCurrent()

            val applied = connectedId.value
            assertEquals("a-1", applied)
            assertEquals(applied, vm.uiState.value.selectedServer?.id)
            assertEquals(applied, vm.uiState.value.servers.first { it.name == vm.uiState.value.selectedServer?.name }.id)
        } finally {
            endSession()
        }
    }

    @Test
    fun `a superseded switch with no newer pick puts the selection back on the live server`() = runTest {
        val vm = connectedOn("a-1")
        try {
            coEvery { vpnManager.connect("b-1", any()) } returns ApiResult.Error(VpnManager.SUPERSEDED)

            vm.pick("b-1")

            assertEquals("a-1", vm.uiState.value.selectedServer?.id)
            assertNull(vm.uiState.value.connectError)
        } finally {
            endSession()
        }
    }

    @Test
    fun `a newer pick that owns the selection keeps it when an older dial ends superseded`() = runTest {
        val vm = connectedOn("a-1")
        try {
            val older = CompletableDeferred<ApiResult<app.birdo.vpn.data.model.ConnectResponse>>()
            coEvery { vpnManager.connect("b-1", any()) } coAnswers { older.await() }
            coEvery { vpnManager.connect("c-1", any()) } coAnswers {
                connectedId.value = "c-1"
                ApiResult.Success(app.birdo.vpn.data.model.ConnectResponse(success = true))
            }

            vm.pick("b-1")
            vm.pick("c-1")
            older.complete(ApiResult.Error(VpnManager.SUPERSEDED))

            // The newest pick wins and was applied.
            assertEquals("c-1", vm.uiState.value.selectedServer?.id)
            assertEquals("c-1", connectedId.value)
        } finally {
            endSession()
        }
    }

    @Test
    fun `a switch cut short while offline puts the selection on the server being re-dialled`() = runTest {
        every { prefs.lastServerId } returns "br-1"
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(server("br-1", "Brazil", load = 60), server("ca-1", "Canada", load = 5), server("de-1", "Germany", load = 30)),
        )
        val vm = viewModel()
        vm.loadServers()
        vm.selectServer(vm.uiState.value.servers.first { it.id == "de-1" }) // a relabel: nothing connected
        state.value = VpnState.Connected // e.g. an Always-on boot dialled br-1
        coEvery { vpnManager.connect("ca-1", any()) } coAnswers {
            state.value = VpnState.Reconnecting(attempt = 1, waitingForNetwork = true)
            ApiResult.Error("Connection lost. Reconnecting…")
        }

        vm.selectServer(vm.uiState.value.servers.first { it.id == "ca-1" })

        assertEquals("br-1", vm.uiState.value.selectedServer?.id)
        assertNull("waiting for the network is not a switch error", vm.uiState.value.connectError)
    }

    @Test
    fun `sign-out forgets the account's last server and plan`() {
        viewModel().resetForSignOut()
        io.mockk.verify { prefs.lastServerId = null }
        io.mockk.verify { prefs.lastKnownPlan = null }
    }

    /**
     * MR-2492 round 3 (review of #652, L2): the next account starts from the
     * safe default, the user's: no stored "the client chose it", and no
     * pre-select of the last account marked as the client's pick.
     */
    @Test
    fun `MR-2492 sign-out forgets who chose the last server`() = runTest {
        twoServers()
        val vm = viewModel()
        vm.loadServers()
        assertEquals("z", vm.uiState.value.selectedServer?.id)

        vm.resetForSignOut()

        io.mockk.verify { prefs.lastServerAutoPicked = false }
        // The next account loads a list in which "z" is no longer the best:
        // its own pre-select is the client's pick, the old one is not.
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(server("a", "Austria", load = 1), server("z", "Zambia", load = 5)),
        )
        vm.loadServers()
        vm.connect()
        coVerify(exactly = 1) { vpnManager.connect("a", null, SelectionOrigin.AUTOMATIC) }
    }

    // ── A1-045 / A2-005: sign-out ordering ────────────────────────────────

    @Test
    fun `sign-out wipes the tokens only after the slot is released`() = runTest {
        val released = CompletableDeferred<Unit>()
        coEvery { vpnManager.disconnectForSignOut() } coAnswers { released.await() }
        val vm = viewModel()
        var signedOut = false

        vm.disconnectForSignOut { signedOut = true }
        assertFalse(signedOut)

        released.complete(Unit)
        assertTrue(signedOut)
    }

    /**
     * MR-2613 (review of #702, LOW): the sign-out latches the repository at
     * its first step (VpnManager.disconnectForSignOut), and only a sign-in
     * clears the latch. If the activity finishes during the release (up to
     * 10 s), this view model's scope is cancelled, and with it AuthViewModel's:
     * both are the same activity's. The logout must still follow, or the
     * tokens stay stored behind a latch that answers every refresh "temporarily
     * unavailable" until the next sign-in. The callback cannot do it then (it
     * launches in AuthViewModel's cleared scope), so the view model signs out
     * itself, once.
     */
    @Test
    fun `a sign-out cancelled during the release still signs out`() = runTest {
        val released = CompletableDeferred<Unit>()
        coEvery { vpnManager.disconnectForSignOut() } coAnswers { released.await() }
        val vm = viewModel()
        var callbackRan = false

        vm.disconnectForSignOut { callbackRan = true }
        coVerify(exactly = 0) { repository.logout() }

        // The activity finishes mid-release: its view models are cleared.
        vm.viewModelScope.cancel()
        runCurrent()

        coVerify(exactly = 1) { repository.logout() }
        assertFalse("the callback's own scope is gone with this one", callbackRan)
    }

    @Test
    fun `a sign-out that finishes its release leaves the logout to the callback`() = runTest {
        val vm = viewModel()
        var callbacks = 0

        vm.disconnectForSignOut { callbacks++ }

        assertEquals(1, callbacks)
        coVerify(exactly = 0) { repository.logout() }
    }

    // ── P2-2: a kill switch that could not be armed stays on Home ────────

    @Test
    fun `Home keeps saying the kill switch could not be armed while the supervisor reconnects`() = runTest {
        val vm = viewModel()
        state.value = VpnState.Error(SessionCopy.KILL_SWITCH_NOT_ARMED, app.birdo.vpn.service.FailureKind.DIED_AFTER_HANDSHAKE)
        setNotArmedFlow(SessionCopy.KILL_SWITCH_NOT_ARMED)
        // VpnManager answers the retryable failure at once.
        state.value = VpnState.Reconnecting(1)

        assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED, vm.uiState.value.killSwitchNotArmed)
        assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED, app.birdo.vpn.ui.screen.homeMessage(vm.uiState.value))

        // A block that comes up (or a Connected, or a stop) clears it.
        setNotArmedFlow(null)
        assertNull(app.birdo.vpn.ui.screen.homeMessage(vm.uiState.value))
    }
}
