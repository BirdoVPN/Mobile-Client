package app.birdo.vpn.service

import android.content.Context
import android.content.Intent
import android.net.VpnService
import app.birdo.vpn.R
import app.birdo.vpn.data.model.ConnectResponse
import app.birdo.vpn.data.model.MultiHopConnectResponse
import app.birdo.vpn.data.model.ServerNodeInfo
import app.birdo.vpn.shared.model.MultiHopInfo
import app.birdo.vpn.shared.model.MultiHopNodeInfo
import app.birdo.vpn.shared.model.PlanFeature
import app.birdo.vpn.shared.model.TransportFallbackReason
import app.birdo.vpn.data.model.VpnServer
import app.birdo.vpn.data.network.NetworkMonitor
import app.birdo.vpn.data.preferences.AppPreferences
import app.birdo.vpn.data.repository.ApiResult
import app.birdo.vpn.data.repository.BirdoRepository
import app.birdo.vpn.utils.PlayIntegrityManager
import io.mockk.*
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.coroutines.test.*
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test

/**
 * Unit tests for VpnManager.
 *
 * Covers:
 *  - connect() — API call, state transitions, service intent, error handling
 *  - quickConnect() — server selection, preference for free+lowest-load
 *  - disconnect() — service intent, backend notification
 *  - toggle() — connect/disconnect based on current state
 *  - applyStateWithGuards() — transition guard logic, timeout, error propagation
 *  - isVpnPermissionGranted / getVpnPermissionIntent
 *  - kill switch active state
 */
@OptIn(ExperimentalCoroutinesApi::class)
class VpnManagerTest {

    private lateinit var context: Context
    private lateinit var repository: BirdoRepository
    private lateinit var prefs: AppPreferences
    private lateinit var networkMonitor: NetworkMonitor
    private lateinit var vpnManager: VpnManager
    private val testDispatcher = UnconfinedTestDispatcher()

    // Captured state flow for BirdoVpnService static mock
    private val serviceStateFlow = MutableStateFlow<VpnState>(VpnState.Disconnected)

    /** What NetworkMonitor reports; tests flip it to model going offline. */
    private val onlineFlow = MutableStateFlow(true)

    /** Every physical network behind a captive portal (A1-026); wins over [onlineFlow]. */
    private val captiveFlow = MutableStateFlow(false)

    /**
     * The action of every Intent VpnManager builds, in order. android.jar's
     * Intent is a stub here, so the actions are recorded on construction.
     */
    private val dispatchedActions = mutableListOf<String>()

    /**
     * The service's transport-blocked signal, per test. The real one is a
     * static flow: every VpnManager an earlier test left behind still
     * collects it, and (Dispatchers.Main being whatever the CURRENT test set)
     * would run its own fallback and supervisor on this test's scheduler.
     */
    private val transportBlocked = MutableSharedFlow<Unit>(extraBufferCapacity = 4)

    /** The service's count of finished stops, per test for the same reason. */
    private val stopsCompleted = MutableStateFlow(0L)

    /** The repository's count of confirmed account erasures (MR-2338). */
    private val accountErasures = MutableStateFlow(0L)

    /** Home-screen widget re-renders VpnManager asked for (REVIEW-AND-012). */
    private var widgetRefreshes = 0
    private val stringExtras = mutableMapOf<String, String?>()

    /** Every boolean extra put on an Intent, in order (MR-2595: the forced block). */
    private val booleanExtras = mutableListOf<Pair<String, Boolean>>()

    /** Alerts for a refused widget tap VpnManager posted, and withdrew (MR-938). */
    private val tapRefusedAlerts = mutableListOf<VpnNotificationManager.AlertModel>()
    private var tapRefusedWithdrawals = 0

    @Before
    fun setup() {
        Dispatchers.setMain(testDispatcher)

        context = mockk(relaxed = true)
        repository = mockk(relaxed = true)
        prefs = mockk(relaxed = true)
        networkMonitor = mockk(relaxed = true)

        every { networkMonitor.isOnline } returns onlineFlow
        every { networkMonitor.status } returns combine(onlineFlow, captiveFlow) { online, captive ->
            when {
                captive -> NetworkMonitor.Connectivity.CAPTIVE_PORTAL
                online -> NetworkMonitor.Connectivity.ONLINE
                else -> NetworkMonitor.Connectivity.OFFLINE
            }
        }

        mockkConstructor(Intent::class)
        every { anyConstructed<Intent>().setAction(any()) } answers {
            dispatchedActions += firstArg<String>()
            self as Intent
        }
        every { anyConstructed<Intent>().putExtra(any<String>(), any<String>()) } answers {
            stringExtras[firstArg()] = secondArg()
            self as Intent
        }
        every { anyConstructed<Intent>().putExtra(any<String>(), any<Boolean>()) } answers {
            booleanExtras += firstArg<String>() to secondArg<Boolean>()
            self as Intent
        }

        every { prefs.killSwitchEnabled } returns true
        every { prefs.splitTunnelingEnabled } returns false
        every { prefs.splitTunnelApps } returns emptySet()
        every { prefs.lastServerId } returns null
        every { prefs.stealthModeEnabled } returns false
        every { prefs.quantumProtectionEnabled } returns false
        // Every Connected session beats at once (WEB-HB); a healthy reply by default.
        coEvery { repository.sendHeartbeat(any()) } returns
            ApiResult.Success(app.birdo.vpn.data.model.HeartbeatResponse())
        // …and so does the one probe around a dead tunnel (REVIEW-AND2-001):
        // the key is still live, so the drop is re-dialled as before.
        coEvery { repository.sendHeartbeat(any(), true) } returns
            ApiResult.Success(app.birdo.vpn.data.model.HeartbeatResponse())
        every { repository.accountErasures } returns accountErasures

        // Mock BirdoVpnService static companion members
        mockkObject(BirdoVpnService.Companion)
        every { BirdoVpnService.stateFlow } returns serviceStateFlow
        every { BirdoVpnService.currentState } returns VpnState.Disconnected
        every { BirdoVpnService.connectedServer } returns null
        every { BirdoVpnService.connectedSince } returns 0L
        every { BirdoVpnService.killSwitchActive } returns false
        every { BirdoVpnService.setConfig(any()) } just Runs
        every { BirdoVpnService.transportBlockedFlow } returns transportBlocked
        every { BirdoVpnService.stopsCompleted } returns stopsCompleted

        // Mock VpnService.prepare() - returns null when permission is granted
        mockkStatic(VpnService::class)
        every { VpnService.prepare(any()) } returns null

        vpnManager = VpnManager(context, repository, prefs, networkMonitor)
        vpnManager.jitter = { 0.0 }
        vpnManager.refreshWidget = { widgetRefreshes++ }
        vpnManager.postTapRefusedAlert = { tapRefusedAlerts += it }
        vpnManager.withdrawTapRefusedAlert = { tapRefusedWithdrawals++ }
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
        unmockkAll()
    }

    // ── Helpers ──────────────────────────────────────────────────

    private fun makeConnectResponse(
        success: Boolean = true,
        message: String? = null,
    ) = ConnectResponse(
        success = success,
        message = message,
        config = "[Interface]\nPrivateKey = ...",
        keyId = "key-123",
        privateKey = "priv-key-base64=",
        publicKey = "pub-key-base64=",
        presharedKey = "psk-base64=",
        assignedIp = "10.100.0.2",
        serverPublicKey = "srv-pub-base64=",
        endpoint = "lon-01.birdo.app:51820",
        dns = listOf("1.1.1.1", "1.0.0.1"),
        allowedIps = listOf("0.0.0.0/0", "::/0"),
        mtu = 1420,
        persistentKeepalive = 25,
        serverNode = ServerNodeInfo(
            id = "srv-1",
            name = "London-01",
            region = "Europe",
            country = "United Kingdom",
            hostname = "lon-01.birdo.app",
        ),
    )

    private fun makeServer(
        id: String = "srv-1",
        name: String = "London-01",
        load: Int = 30,
        isPremium: Boolean = false,
        isOnline: Boolean = true,
        /**
         * Server-computed: does this user's plan reach the node's minPlan?
         * Defaults to a RECON (free) user's view — a premium node is locked —
         * which is what these quickConnect cases model. Pass explicitly to
         * model a paid user.
         */
        accessible: Boolean = !isPremium,
    ) = VpnServer(
        id = id,
        name = name,
        country = "United Kingdom",
        countryCode = "GB",
        city = "London",
        hostname = "lon-01.birdo.app",
        ipAddress = "185.199.108.153",
        port = 51820,
        load = load,
        minPlan = if (isPremium) "OPERATIVE" else "RECON",
        accessible = accessible,
        isPremium = isPremium,
        isHighSpeed = false,
        isPortForwarding = false,
        isOnline = isOnline,
    )

    // ── connect() ───────────────────────────────────────────────

    @Test
    fun `connect sets state to Connecting then starts service on success`() = runTest {
        val response = makeConnectResponse()
        coEvery { repository.connectVpn("srv-1", any()) } returns ApiResult.Success(response)

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Success)
        // State should be Connecting (waiting for service to confirm Connected)
        assertEquals(VpnState.Connecting, vpnManager.state.value)
        // Config should be passed to BirdoVpnService
        verify { BirdoVpnService.setConfig(response) }
        // Service should be started
        verify { context.startForegroundService(any()) }
        // Connected server name should be set
        assertEquals("London-01", vpnManager.connectedServer.value)
        // Last server preference saved
        verify { prefs.rememberLastServer("srv-1", autoPicked = false) }
    }

    @Test
    fun `connect passes kill switch and split tunnel extras to intent`() = runTest {
        every { prefs.killSwitchEnabled } returns true
        every { prefs.splitTunnelingEnabled } returns true
        every { prefs.splitTunnelApps } returns setOf("com.example.app")

        val response = makeConnectResponse()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(response)

        vpnManager.connect("srv-1")

        verify { context.startForegroundService(any()) }
        verify { prefs.killSwitchEnabled }
        verify { prefs.splitTunnelingEnabled }
        verify { prefs.splitTunnelApps }
    }

    @Test
    fun `connect sets Error state when API returns error`() = runTest {
        coEvery { repository.connectVpn(any(), any()) } returns
            ApiResult.Error("No active subscription")

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Error)
        assertEquals("No active subscription", (result as ApiResult.Error).message)
        assertTrue(vpnManager.state.value is VpnState.Error)
        assertEquals("No active subscription", (vpnManager.state.value as VpnState.Error).message)
    }

    @Test
    fun `connect sets Error state when server response has success=false`() = runTest {
        val badResponse = makeConnectResponse(success = false, message = "Device limit reached")
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(badResponse)

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Error)
        assertTrue(vpnManager.state.value is VpnState.Error)
    }

    @Test
    fun `connect sets Error state when privateKey is null`() = runTest {
        val noPrivKey = makeConnectResponse().copy(privateKey = null)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(noPrivKey)

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Error)
        assertTrue(vpnManager.state.value is VpnState.Error)
    }

    @Test
    fun `connect sets Error state when serverPublicKey is null`() = runTest {
        val noSrvPk = makeConnectResponse().copy(serverPublicKey = null)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(noSrvPk)

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Error)
    }

    @Test
    fun `connect sets Error state when endpoint is null`() = runTest {
        val noEndpoint = makeConnectResponse().copy(endpoint = null)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(noEndpoint)

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Error)
    }

    @Test
    fun `connect falls back to Unknown Server when serverNode is null`() = runTest {
        val noNode = makeConnectResponse().copy(serverNode = null)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(noNode)

        vpnManager.connect("srv-1")

        assertEquals("Unknown Server", vpnManager.connectedServer.value)
    }

    @Test
    fun `connect forwards stealth quantum and PQ public key when enabled`() = runTest {
        every { prefs.stealthModeEnabled } returns true
        every { prefs.quantumProtectionEnabled } returns true
        mockkObject(BirdoPqManager)
        coEvery { BirdoPqManager.getClientPublicKeyB64(context) } returns "pq-public-key"
        val response = makeConnectResponse()
        coEvery {
            repository.connectVpn(
                serverNodeId = "srv-1",
                deviceName = any(),
                stealthMode = true,
                quantumProtection = true,
                pqClientPublicKey = "pq-public-key",
            )
        } returns ApiResult.Success(response)

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Success)
        coVerify {
            repository.connectVpn(
                serverNodeId = "srv-1",
                deviceName = any(),
                stealthMode = true,
                quantumProtection = true,
                pqClientPublicKey = "pq-public-key",
            )
        }
    }

    // ── BirdoShield (D18): pref → dial-time flag ───────────────────────────
    //
    // The review of #403 removed both `dnsFiltering = prefs.dnsFilteringEnabled`
    // lines and the suite stayed green: the repository and serializer tests see
    // the flag once it is a parameter, but nothing proved the PREF reaches the
    // parameter. These are that proof, per dial path, per pref state and per
    // fleet-gate state.

    @Test
    fun `connect sends dnsFiltering when the BirdoShield pref is on`() = runTest {
        every { prefs.dnsFilteringEnabled } returns true
        // The last config fetch reported the fleet gate on.
        every { prefs.dnsFilteringGateOn } returns true
        coEvery {
            repository.connectVpn(
                serverNodeId = "srv-1", deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = true,
            )
        } returns ApiResult.Success(makeConnectResponse())

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Success)
        coVerify(exactly = 1) {
            repository.connectVpn(
                serverNodeId = "srv-1", deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = true,
            )
        }
    }

    @Test
    fun `connect leaves dnsFiltering off when the BirdoShield pref is off`() = runTest {
        every { prefs.dnsFilteringEnabled } returns false
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Success)
        coVerify(exactly = 1) {
            repository.connectVpn(
                serverNodeId = "srv-1", deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = false,
            )
        }
        coVerify(exactly = 0) {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = true,
            )
        }
    }

    /**
     * The fleet gate (owner 2026-11-13): a pref set while BirdoShield was on is
     * not sent while the last-known gate is off, or not known yet (a fresh
     * install, a fetch that never answered: the stored default is false).
     */
    @Test
    fun `connect does not send dnsFiltering while the fleet gate is off`() = runTest {
        every { prefs.dnsFilteringEnabled } returns true
        every { prefs.dnsFilteringGateOn } returns false
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Success)
        coVerify(exactly = 1) {
            repository.connectVpn(
                serverNodeId = "srv-1", deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = false,
            )
        }
        coVerify(exactly = 0) {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = true,
            )
        }
    }

    @Test
    fun `connect refuses quantum downgrade when PQ public key is unavailable`() = runTest {
        every { prefs.quantumProtectionEnabled } returns true
        mockkObject(BirdoPqManager)
        coEvery { BirdoPqManager.getClientPublicKeyB64(context) } returns null

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Error)
        assertEquals(SessionCopy.QUANTUM_FAILED, (result as ApiResult.Error).message)
        assertEquals(FailureKind.QUANTUM_FAILED, (vpnManager.state.value as VpnState.Error).kind)
        coVerify(exactly = 0) { repository.connectVpn(any(), any(), any(), any(), any()) }
    }

    // ── connectMultiHop() ───────────────────────────────────────

    /**
     * A multi-hop response the client will accept. The `multiHop` block is
     * REQUIRED, not decoration: `connectMultiHop` refuses any response whose
     * route block is missing or names a different pair, because a single hop
     * believed to be two is a silent, indefinite jurisdiction leak. Build mock
     * responses through here so a future field addition fails in one place.
     */
    private fun makeMultiHopResponse(
        multiHop: MultiHopInfo? = makeRoute(),
    ) = MultiHopConnectResponse(
        success = true,
        keyId = "mh-key",
        privateKey = "priv-key-base64=",
        serverPublicKey = "srv-pub-base64=",
        endpoint = "de-1.birdo.app:51820",
        assignedIp = "10.100.0.3",
        multiHop = multiHop,
    )

    private fun makeRoute(entryId: String = "de-1", exitId: String = "nl-1") = MultiHopInfo(
        entryNode = MultiHopNodeInfo(id = entryId, name = "Frankfurt", country = "DE"),
        exitNode = MultiHopNodeInfo(id = exitId, name = "Amsterdam", country = "NL"),
        route = "DE -> NL",
    )

    @Test
    fun `connectMultiHop forwards stealth quantum and PQ public key when enabled`() = runTest {
        every { prefs.stealthModeEnabled } returns true
        every { prefs.quantumProtectionEnabled } returns true
        mockkObject(BirdoPqManager)
        coEvery { BirdoPqManager.getClientPublicKeyB64(context) } returns "pq-public-key"
        val response = makeMultiHopResponse()
        coEvery {
            repository.connectMultiHop(
                entryNodeId = "de-1",
                exitNodeId = "nl-1",
                deviceName = any(),
                stealthMode = true,
                quantumProtection = true,
                pqClientPublicKey = "pq-public-key",
            )
        } returns ApiResult.Success(response)

        val result = vpnManager.connectMultiHop("de-1", "nl-1")

        assertTrue(result is ApiResult.Success)
        coVerify {
            repository.connectMultiHop(
                entryNodeId = "de-1",
                exitNodeId = "nl-1",
                deviceName = any(),
                stealthMode = true,
                quantumProtection = true,
                pqClientPublicKey = "pq-public-key",
            )
        }
    }

    @Test
    fun `connectMultiHop refuses a response with no route block`() = runTest {
        // `success: true` only means the request was handled. Without the route
        // block we cannot tell a real two-hop install from a single hop, and the
        // user cannot observe their own egress country — so refuse.
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse(multiHop = null))

        val result = vpnManager.connectMultiHop("de-1", "nl-1")

        assertTrue(result is ApiResult.Error)
        assertTrue(vpnManager.state.value is VpnState.Error)
    }

    @Test
    fun `connectMultiHop refuses a route naming a different pair`() = runTest {
        // The backend confirmed a DIFFERENT exit. Connecting anyway would render
        // the user's chosen route while egressing somewhere else indefinitely.
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(
            makeMultiHopResponse(multiHop = makeRoute(entryId = "de-1", exitId = "us-9")),
        )

        val result = vpnManager.connectMultiHop("de-1", "nl-1")

        assertTrue(result is ApiResult.Error)
        assertTrue(vpnManager.state.value is VpnState.Error)
    }

    @Test
    fun `connectMultiHop sends dnsFiltering when the BirdoShield pref is on`() = runTest {
        every { prefs.dnsFilteringEnabled } returns true
        every { prefs.dnsFilteringGateOn } returns true
        coEvery {
            repository.connectMultiHop(
                entryNodeId = "de-1", exitNodeId = "nl-1", deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = true,
            )
        } returns ApiResult.Success(makeMultiHopResponse())

        val result = vpnManager.connectMultiHop("de-1", "nl-1")

        assertTrue(result is ApiResult.Success)
        coVerify(exactly = 1) {
            repository.connectMultiHop(
                entryNodeId = "de-1", exitNodeId = "nl-1", deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = true,
            )
        }
    }

    @Test
    fun `connectMultiHop leaves dnsFiltering off when the BirdoShield pref is off`() = runTest {
        every { prefs.dnsFilteringEnabled } returns false
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse())

        val result = vpnManager.connectMultiHop("de-1", "nl-1")

        assertTrue(result is ApiResult.Success)
        coVerify(exactly = 1) {
            repository.connectMultiHop(
                entryNodeId = "de-1", exitNodeId = "nl-1", deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = false,
            )
        }
        coVerify(exactly = 0) {
            repository.connectMultiHop(
                entryNodeId = any(), exitNodeId = any(), deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = true,
            )
        }
    }

    @Test
    fun `connectMultiHop does not send dnsFiltering while the fleet gate is off`() = runTest {
        every { prefs.dnsFilteringEnabled } returns true
        every { prefs.dnsFilteringGateOn } returns false
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse())

        val result = vpnManager.connectMultiHop("de-1", "nl-1")

        assertTrue(result is ApiResult.Success)
        coVerify(exactly = 1) {
            repository.connectMultiHop(
                entryNodeId = "de-1", exitNodeId = "nl-1", deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = false,
            )
        }
        coVerify(exactly = 0) {
            repository.connectMultiHop(
                entryNodeId = any(), exitNodeId = any(), deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = true,
            )
        }
    }

    @Test
    fun `connectMultiHop refuses quantum downgrade when PQ public key is unavailable`() = runTest {
        every { prefs.quantumProtectionEnabled } returns true
        mockkObject(BirdoPqManager)
        coEvery { BirdoPqManager.getClientPublicKeyB64(context) } returns null

        val result = vpnManager.connectMultiHop("de-1", "nl-1")

        assertTrue(result is ApiResult.Error)
        assertEquals(SessionCopy.QUANTUM_FAILED, (result as ApiResult.Error).message)
        assertEquals(FailureKind.QUANTUM_FAILED, (vpnManager.state.value as VpnState.Error).kind)
        coVerify(exactly = 0) { repository.connectMultiHop(any(), any(), any(), any(), any(), any()) }
    }

    // ── MR-997: the attestation has worked once our server answered it ──

    /**
     * An install whose check is due, on a Play build (the unit-test build is
     * not one), and Google hands out a token for the server's nonce.
     */
    private fun attestationIsDue() {
        mockkObject(PlayIntegrityManager)
        every { PlayIntegrityManager.isAttestationDue(any()) } returns true
        coEvery { PlayIntegrityManager.requestToken(any(), "nonce-1") } returns "token-1"
        every { PlayIntegrityManager.markWorked(any()) } just Runs
        coEvery { repository.getAttestationNonce() } returns "nonce-1"
    }

    /** What the server answers the single-hop connect that carries the token. */
    private fun tokenConnectAnswers(answer: ApiResult<ConnectResponse>) {
        coEvery {
            repository.connectVpn(serverNodeId = any(), deviceName = any(), integrityToken = "token-1")
        } returns answer
    }

    @Test
    fun `MR-997 a connect the server accepts with the token marks the check as worked`() = runTest {
        attestationIsDue()
        tokenConnectAnswers(ApiResult.Success(makeConnectResponse()))

        assertTrue(vpnManager.connect("srv-1") is ApiResult.Success)

        verify(exactly = 1) { PlayIntegrityManager.markWorked(any()) }
    }

    @Test
    fun `MR-997 a connect the server refuses for another reason marks the check as worked too`() = runTest {
        attestationIsDue()
        tokenConnectAnswers(ApiResult.Success(makeConnectResponse(success = false, message = "Device limit reached")))

        assertTrue(vpnManager.connect("srv-1") is ApiResult.Error)

        // Otherwise a phone over its device limit would ask Google every day.
        verify(exactly = 1) { PlayIntegrityManager.markWorked(any()) }
    }

    @Test
    fun `MR-997 a token sent in a connect that failed has not worked`() = runTest {
        attestationIsDue()
        tokenConnectAnswers(ApiResult.Error("timeout"))
        assertTrue(vpnManager.connect("srv-1") is ApiResult.Error)

        tokenConnectAnswers(ApiResult.Error("This VPN requires an official, unmodified BirdoVPN client.", 403))
        assertTrue(vpnManager.connect("srv-1") is ApiResult.Error)

        // Both dials did carry it.
        coVerify(exactly = 2) {
            repository.connectVpn(serverNodeId = any(), deviceName = any(), integrityToken = "token-1")
        }
        verify(exactly = 0) { PlayIntegrityManager.markWorked(any()) }
    }

    @Test
    fun `MR-997 the answer to a dial that a newer one replaced still counts`() = runTest {
        attestationIsDue()
        coEvery { PlayIntegrityManager.requestToken(any(), any()) } returnsMany listOf("token-1", null)
        coEvery {
            repository.connectVpn(serverNodeId = "srv-1", deviceName = any(), integrityToken = "token-1")
        } coAnswers {
            delay(4_000)
            ApiResult.Success(makeConnectResponse())
        }
        coEvery { repository.connectVpn("srv-2", any()) } returns
            ApiResult.Success(makeConnectResponse().copy(keyId = "key-2"))
        try {
            val first = async { vpnManager.connect("srv-1") }
            advanceTimeBy(1_000) // the token is on its way; the answer is not back yet
            val second = async { vpnManager.connect("srv-2") }
            advanceTimeBy(30_000)
            runCurrent()

            val replaced = first.await()
            assertTrue(replaced is ApiResult.Error && replaced.message == VpnManager.SUPERSEDED)
            assertTrue(second.await() is ApiResult.Success)
            verify(exactly = 1) { PlayIntegrityManager.markWorked(any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-997 a connect without a token never marks the check as worked`() = runTest {
        attestationIsDue()
        coEvery { PlayIntegrityManager.requestToken(any(), any()) } returns null
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())

        assertTrue(vpnManager.connect("srv-1") is ApiResult.Success)

        verify(exactly = 0) { PlayIntegrityManager.markWorked(any()) }
    }

    @Test
    fun `MR-997 a Multi-Hop connect marks the check as worked too, once the server has answered`() = runTest {
        attestationIsDue()
        fun answers(answer: ApiResult<MultiHopConnectResponse>) = coEvery {
            repository.connectMultiHop(
                entryNodeId = any(), exitNodeId = any(), deviceName = any(), integrityToken = "token-1",
            )
        } returns answer

        answers(ApiResult.Error("timeout"))
        assertTrue(vpnManager.connectMultiHop("de-1", "nl-1") is ApiResult.Error)
        verify(exactly = 0) { PlayIntegrityManager.markWorked(any()) }

        answers(ApiResult.Success(makeMultiHopResponse().copy(success = false)))
        assertTrue(vpnManager.connectMultiHop("de-1", "nl-1") is ApiResult.Error)
        verify(exactly = 1) { PlayIntegrityManager.markWorked(any()) }

        answers(ApiResult.Success(makeMultiHopResponse()))
        assertTrue(vpnManager.connectMultiHop("de-1", "nl-1") is ApiResult.Success)
        verify(exactly = 2) { PlayIntegrityManager.markWorked(any()) }
    }

    // ── quickConnect() ──────────────────────────────────────────

    @Test
    fun `quickConnect selects lowest-load free online server`() = runTest {
        val servers = listOf(
            makeServer(id = "srv-high", load = 80),
            makeServer(id = "srv-low", load = 10),
            makeServer(id = "srv-premium", load = 5, isPremium = true),
            makeServer(id = "srv-offline", load = 0, isOnline = false),
        )
        coEvery { repository.getServers() } returns ApiResult.Success(servers)

        val response = makeConnectResponse()
        coEvery { repository.connectVpn("srv-low", any()) } returns ApiResult.Success(response)

        val result = vpnManager.quickConnect()

        assertTrue(result is ApiResult.Success)
        coVerify { repository.connectVpn("srv-low", any()) }
    }

    @Test
    fun `quickConnect errors rather than picking an out-of-plan server`() = runTest {
        // A RECON user, fleet of premium-only online nodes. The old code fell
        // back to "any online server" and connected to a node the backend was
        // always going to refuse. Refusing locally is the honest answer.
        val servers = listOf(
            makeServer(id = "srv-prem", load = 10, isPremium = true),
            makeServer(id = "srv-offline", load = 5, isOnline = false),
        )
        coEvery { repository.getServers() } returns ApiResult.Success(servers)

        val result = vpnManager.quickConnect()

        assertTrue(result is ApiResult.Error)
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
    }

    @Test
    fun `quickConnect uses a premium node when the plan reaches it`() = runTest {
        // Same fleet, but the user's plan clears the node's minPlan, so the
        // backend marks it accessible.
        val servers = listOf(
            makeServer(id = "srv-prem", load = 10, isPremium = true, accessible = true),
            makeServer(id = "srv-offline", load = 5, isOnline = false),
        )
        coEvery { repository.getServers() } returns ApiResult.Success(servers)

        val response = makeConnectResponse()
        coEvery { repository.connectVpn("srv-prem", any()) } returns ApiResult.Success(response)

        val result = vpnManager.quickConnect()

        assertTrue(result is ApiResult.Success)
        coVerify { repository.connectVpn("srv-prem", any()) }
    }

    @Test
    fun `quickConnect returns error when no servers available`() = runTest {
        coEvery { repository.getServers() } returns ApiResult.Success(emptyList())

        val result = vpnManager.quickConnect()

        assertTrue(result is ApiResult.Error)
        assertEquals(SessionCopy.NO_SERVERS, (result as ApiResult.Error).message)
        assertTrue(vpnManager.state.value is VpnState.Error)
    }

    @Test
    fun `quickConnect returns error when getServers API fails`() = runTest {
        coEvery { repository.getServers() } returns ApiResult.Error("Network error")

        val result = vpnManager.quickConnect()

        assertTrue(result is ApiResult.Error)
        assertTrue(vpnManager.state.value is VpnState.Error)
    }

    @Test
    fun `quickConnect returns error when all servers are offline`() = runTest {
        val servers = listOf(
            makeServer(id = "srv-1", isOnline = false),
            makeServer(id = "srv-2", isOnline = false),
        )
        coEvery { repository.getServers() } returns ApiResult.Success(servers)

        val result = vpnManager.quickConnect()

        assertTrue(result is ApiResult.Error)
        assertEquals(SessionCopy.NO_SERVERS, (result as ApiResult.Error).message)
    }

    // ── disconnect() ────────────────────────────────────────────

    @Test
    fun `disconnect sets Disconnecting state and starts stop service`() = runTest {
        vpnManager.disconnect()

        assertEquals(VpnState.Disconnecting, vpnManager.state.value)
        verify { context.startForegroundService(any()) }
        coVerify { repository.disconnectVpn() }
    }

    @Test
    fun `disconnect notifies backend even if service call fails`() = runTest {
        // Backend notification is best-effort
        coEvery { repository.disconnectVpn() } returns ApiResult.Error("Network")

        vpnManager.disconnect()

        // Should not throw, disconnect is resilient
        assertEquals(VpnState.Disconnecting, vpnManager.state.value)
    }

    // ── State guard logic ───────────────────────────────────────

    @Test
    fun `Error state from service always propagates immediately`() = runTest {
        val response = makeConnectResponse()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(response)

        vpnManager.connect("srv-1")
        // Now simulate an Error from the service
        serviceStateFlow.value = VpnState.Error("Tunnel failed")
        advanceUntilIdle()

        assertTrue(vpnManager.state.value is VpnState.Error)
        assertEquals("Tunnel failed", (vpnManager.state.value as VpnState.Error).message)
    }

    @Test
    fun `Connected state propagates from service after Connecting`() = runTest {
        // Simulate service transitioning to Connected
        val response = makeConnectResponse()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(response)

        vpnManager.connect("srv-1")
        // Now service confirms Connected
        every { BirdoVpnService.currentState } returns VpnState.Connected
        every { BirdoVpnService.connectedServer } returns "London-01"
        every { BirdoVpnService.connectedSince } returns System.currentTimeMillis()
        serviceStateFlow.value = VpnState.Connected
        advanceUntilIdle()

        assertEquals(VpnState.Connected, vpnManager.state.value)
    }

    @Test
    fun `Disconnected state propagates from service after Disconnecting`() = runTest {
        // First get to Connected state
        serviceStateFlow.value = VpnState.Connected
        advanceUntilIdle()

        // Now disconnect
        vpnManager.disconnect()
        // Service confirms disconnected
        serviceStateFlow.value = VpnState.Disconnected
        advanceUntilIdle()

        assertEquals(VpnState.Disconnected, vpnManager.state.value)
    }

    // ── VPN Permission ──────────────────────────────────────────

    @Test
    fun `isVpnPermissionGranted returns true when prepare returns null`() {
        every { VpnService.prepare(any()) } returns null

        assertTrue(vpnManager.isVpnPermissionGranted())
    }

    @Test
    fun `isVpnPermissionGranted returns false when prepare returns intent`() {
        every { VpnService.prepare(any()) } returns mockk<Intent>()

        assertFalse(vpnManager.isVpnPermissionGranted())
    }

    @Test
    fun `getVpnPermissionIntent returns intent from VpnService prepare`() {
        val permIntent = mockk<Intent>()
        every { VpnService.prepare(any()) } returns permIntent

        assertEquals(permIntent, vpnManager.getVpnPermissionIntent())
    }

    // ── Kill switch ─────────────────────────────────────────────

    @Test
    fun `isKillSwitchActive delegates to BirdoVpnService`() {
        every { BirdoVpnService.killSwitchActive } returns true
        assertTrue(vpnManager.isKillSwitchActive)

        every { BirdoVpnService.killSwitchActive } returns false
        assertFalse(vpnManager.isKillSwitchActive)
    }

    // ── The session supervisor (A1-001, -003, -004, -005..-011, -014, -017..-022, -035) ──

    private fun serviceEmits(state: VpnState) {
        every { BirdoVpnService.currentState } returns state
        serviceStateFlow.value = state
    }

    /**
     * End a test whose session still wants to be up. The supervisor never
     * stops on its own for such a session (that is the point: backoff, then
     * the cooldown, forever), and runTest drains the shared scheduler before
     * returning — so without a Disconnect it would advance forever.
     */
    private suspend fun quiesce() {
        vpnManager.disconnect()
    }

    /** [runTest] that [quiesce]s also when a check fails: a red test would otherwise run until the memory is gone. */
    private fun sessionTest(body: suspend TestScope.() -> Unit) = runTest {
        try {
            body()
        } finally {
            quiesce()
        }
    }

    /** Connect to srv-1 and let the service report a real handshake. */
    private suspend fun TestScope.connectAndEstablish() {
        every { prefs.lastServerId } returns "srv-1"
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        vpnManager.connect("srv-1")
        serviceEmits(VpnState.Connected)
        runCurrent()
        assertEquals(VpnState.Connected, vpnManager.state.value)
    }

    @Test
    fun `a drop after a real connect retries past the old five attempts, then gives up in a clear state`() = runTest {
        connectAndEstablish()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("timeout")

        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        // The old loop spent five attempts in ~62 s and stopped for good.
        advanceTimeBy(20 * 60_000L)

        // 1 original + ReconnectPolicy.maxAttempts(DIED_AFTER_HANDSHAKE) = 8 re-dials.
        coVerify(exactly = 9) { repository.connectVpn(any(), any()) }
        val error = vpnManager.state.value as VpnState.Error
        assertTrue(
            "the give-up says what stopped: ${error.message}",
            error.message.startsWith("BirdoVPN stopped reconnecting after 8 attempts"),
        )
        // Never a silent block: the supervisor releases the app's own block.
        assertTrue(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)

        // …and tries exactly ONCE more on its own after the cooldown
        // (REVIEW-AND-011: it used to restart the full eight-attempt budget,
        // re-arming the block for ~8.5 min every 15 min).
        // The give-up landed at ~8.5 min; its cooldown re-dial at ~23.5 min.
        advanceTimeBy(ReconnectPolicy.TRIP_COOLDOWN_MS)
        coVerify(exactly = 10) { repository.connectVpn(any(), any()) }
        advanceTimeBy(2 * 60_000L)
        coVerify(exactly = 10) { repository.connectVpn(any(), any()) }
        // The next cooldown (~38.5 min) allows the next single attempt, and
        // only that one.
        advanceTimeBy(ReconnectPolicy.TRIP_COOLDOWN_MS - 2 * 60_000L)
        coVerify(exactly = 11) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `an offline drop waits for the network and re-dials the moment it returns`() = runTest {
        connectAndEstablish()
        onlineFlow.value = false
        runCurrent()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("timeout")

        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        runCurrent()
        val waiting = vpnManager.state.value
        assertTrue("shows Reconnecting while offline: $waiting", waiting is VpnState.Reconnecting && waiting.waitingForNetwork)

        // Offline for ten minutes spends no budget and makes no request.
        advanceTimeBy(10 * 60_000L)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }

        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        onlineFlow.value = true
        advanceTimeBy(10_000)
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    /**
     * Live, 2026-09-30 (emulator, airplane mode, kill switch on): the
     * notification counted "Attempt 4, 5, 6" through the whole outage and
     * never said "Waiting for a network connection…", because the app's own
     * block-all interface kept NetworkMonitor "online". With NOT_VPN tracking
     * the offline edge arrives, and a re-dial already scheduled turns into a
     * wait that spends nothing.
     */
    @Test
    fun `going offline during a backoff stops counting attempts and waits for the network`() = runTest {
        connectAndEstablish()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("timeout")
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        runCurrent()
        val backoff = vpnManager.state.value
        assertTrue("a backoff first: $backoff", backoff is VpnState.Reconnecting && !backoff.waitingForNetwork)

        onlineFlow.value = false
        runCurrent()
        val waiting = vpnManager.state.value
        assertTrue("waits once offline: $waiting", waiting is VpnState.Reconnecting && waiting.waitingForNetwork)
        advanceTimeBy(10 * 60_000L)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }

        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        onlineFlow.value = true
        advanceTimeBy(10_000)
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `behind a captive portal the session waits, says so, and re-dials once the portal is passed`() = runTest {
        connectAndEstablish()
        captiveFlow.value = true
        runCurrent()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("timeout")

        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        runCurrent()
        val waiting = vpnManager.state.value
        assertTrue(
            "a captive portal is a wait with its own reason (A1-026): $waiting",
            waiting is VpnState.Reconnecting && waiting.waitingForNetwork && waiting.captivePortal,
        )
        // A dial behind the portal only burns the budget: none is made.
        advanceTimeBy(10 * 60_000L)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }

        // Signing in to the Wi-Fi validates it: that edge re-dials.
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        captiveFlow.value = false
        advanceTimeBy(10_000)
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `a dial that cannot get past a captive portal says to sign in to the Wi-Fi`() = runTest {
        captiveFlow.value = true
        runCurrent()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("Couldn't reach BirdoVPN.", 0)

        vpnManager.connect("srv-1")

        assertEquals(SessionCopy.CAPTIVE_PORTAL, (vpnManager.state.value as VpnState.Error).message)
    }

    @Test
    fun `a 426 on a fresh dial is shown once and never retried`() = runTest {
        every { prefs.lastServerId } returns "srv-1"
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("Upgrade required", 426)

        vpnManager.connect("srv-1")
        advanceTimeBy(30 * 60_000L)

        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        val error = vpnManager.state.value as VpnState.Error
        assertEquals(FailureKind.UPDATE_REQUIRED, error.kind)
        assertEquals(SessionCopy.UPDATE_REQUIRED, error.message)
        // A dial from idle tears nothing down and starts nothing.
        assertFalse(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        assertFalse(BirdoVpnService.ACTION_START in dispatchedActions)
    }

    @Test
    fun `a user dial that never connected is not retried, even for a transient failure`() = runTest {
        every { prefs.lastServerId } returns "srv-1"
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("timeout")

        vpnManager.connect("srv-1")
        advanceTimeBy(10 * 60_000L)

        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        assertTrue(vpnManager.state.value is VpnState.Error)
        verify { prefs.sessionShouldBeUp = false }
    }

    @Test
    fun `a fresh dial that fails takes down the block it put up`() = runTest {
        every { prefs.lastServerId } returns "srv-1"
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        vpnManager.connect("srv-1")
        // The service arms the block on every setup failure.
        every { BirdoVpnService.killSwitchActive } returns true

        serviceEmits(VpnState.Error(SessionCopy.STEALTH_FAILED, FailureKind.STEALTH_FAILED))
        runCurrent()

        // The kill switch is for drops of a session that was up (A1-003).
        assertTrue(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        assertEquals(SessionCopy.STEALTH_FAILED, (vpnManager.state.value as VpnState.Error).message)
    }

    @Test
    fun `a refusal after a session was up keeps the block and never fails open silently`() = runTest {
        connectAndEstablish()
        every { BirdoVpnService.killSwitchActive } returns true
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("Upgrade required", 426)

        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        advanceTimeBy(30_000)

        assertFalse(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        assertEquals(FailureKind.UPDATE_REQUIRED, (vpnManager.state.value as VpnState.Error).kind)
    }

    @Test
    fun `a refusal while reconnecting stops recovery at once`() = runTest {
        connectAndEstablish()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("Forbidden", 403)

        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        advanceTimeBy(30 * 60_000L)

        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
        assertEquals(FailureKind.REFUSED, (vpnManager.state.value as VpnState.Error).kind)
    }

    @Test
    fun `heartbeat valid=false while beats were flowing tears down, releases the block and never re-dials`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        coEvery { repository.sendHeartbeat(any()) } returns
            ApiResult.Success(app.birdo.vpn.data.model.HeartbeatResponse(valid = false))

        advanceTimeBy(61_000)

        // Owner decision 2026-09-30 (iOS parity): a full STOP — which releases
        // the kill-switch block — carrying the revoke copy, not a held block.
        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        assertEquals(SessionCopy.REVOKED, stringExtras[BirdoVpnService.EXTRA_STOP_REASON])
        assertEquals(FailureKind.REVOKED.name, stringExtras[BirdoVpnService.EXTRA_STOP_KIND])
        verify { prefs.sessionShouldBeUp = false }

        serviceEmits(VpnState.Error(SessionCopy.REVOKED, FailureKind.REVOKED))
        advanceTimeBy(30 * 60_000L)
        // No eviction ping-pong: the other device keeps the slot.
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
    }

    // ── REVIEW-AND-012: the widget follows the manager's own states ─────

    @Test
    fun `a refusal before the service ever starts re-renders the widget`() = runTest {
        // A widget tap: no service running, so its render loop cannot refresh
        // anything. The widget used to stay on "Connecting… Tap to cancel".
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("Please update BirdoVPN.", 426)

        vpnManager.connect("srv-1")
        advanceUntilIdle()

        assertTrue(vpnManager.state.value is VpnState.Error)
        assertFalse(BirdoVpnService.ACTION_START in dispatchedActions)
        // At least the Error's model reached the widget (Connecting may be
        // conflated away under the test scheduler).
        assertTrue("refreshes=$widgetRefreshes", widgetRefreshes >= 1)
    }

    @Test
    fun `a widget redraw Settings asks for runs on the manager's own scope`() = runTest {
        // MR-2129: Settings launched it in viewModelScope, which its screen
        // cancels; the manager lives as long as the process.
        val before = widgetRefreshes

        vpnManager.requestWidgetRefresh()
        advanceUntilIdle()

        assertEquals(before + 1, widgetRefreshes)
    }

    // ── MR-938 (REVIEW-AND-012): a refused widget tap is alerted ─────────

    /** A widget tap from idle: nothing runs, and the app is not on screen. */
    private fun widgetTapFromIdle() {
        every { BirdoVpnService.running } returns false
        every { BirdoVpnService.uiForeground } returns false
        every { prefs.lastServerId } returns "srv-1"
    }

    @Test
    fun `a widget tap refused before any service runs posts the alert`() = runTest {
        widgetTapFromIdle()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("Please update BirdoVPN.", 426)

        vpnManager.requestConnectPreferred(alertIfRefused = true)
        runCurrent()

        assertFalse(BirdoVpnService.ACTION_START in dispatchedActions)
        val alert = tapRefusedAlerts.single()
        assertEquals(R.string.notif_alert_update, alert.title)
        assertEquals((vpnManager.state.value as VpnState.Error).message, alert.body)
    }

    @Test
    fun `a widget tap whose foreground-service start Android refuses posts the alert`() = runTest {
        widgetTapFromIdle()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        // ForegroundServiceStartNotAllowedException is an IllegalStateException.
        every { context.startForegroundService(any()) } throws IllegalStateException("startForegroundService() not allowed")

        vpnManager.requestConnectPreferred(alertIfRefused = true)
        runCurrent()

        assertEquals(SessionCopy.ENGINE_FAILED, tapRefusedAlerts.single().body)
        quiesce()
    }

    @Test
    fun `a refused tap leaves the alert to a running service, and to Home while the app is on screen`() = runTest {
        widgetTapFromIdle()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("Please update BirdoVPN.", 426)

        // The service's render loop alerts for itself: two would sound twice.
        every { BirdoVpnService.running } returns true
        vpnManager.requestConnectPreferred(alertIfRefused = true)
        runCurrent()
        // In the app the same words are already on Home.
        every { BirdoVpnService.running } returns false
        every { BirdoVpnService.uiForeground } returns true
        vpnManager.requestConnectPreferred(alertIfRefused = true)
        runCurrent()
        // Every other caller, the notification's Reconnect among them, has a
        // service running that alerts.
        every { BirdoVpnService.uiForeground } returns false
        vpnManager.requestConnectPreferred()
        runCurrent()

        assertTrue(vpnManager.state.value is VpnState.Error)
        assertTrue("alerts=$tapRefusedAlerts", tapRefusedAlerts.isEmpty())
    }

    @Test
    fun `a refused tap's alert is withdrawn once a session is up`() = runTest {
        widgetTapFromIdle()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("Please update BirdoVPN.", 426)
        vpnManager.requestConnectPreferred(alertIfRefused = true)
        runCurrent()
        assertEquals(1, tapRefusedAlerts.size)
        assertEquals(0, tapRefusedWithdrawals)

        connectAndEstablish()

        assertEquals(1, tapRefusedWithdrawals)
        quiesce()
    }

    /**
     * The alert outlives the process that posted it (a crash, a force-stop,
     * the system reclaiming memory). A new process has no memory of posting
     * it, and its first session must still take it down.
     */
    @Test
    fun `a session that comes up withdraws a refused tap's alert this process never posted`() = runTest {
        assertTrue(tapRefusedAlerts.isEmpty())

        connectAndEstablish()
        assertEquals(1, tapRefusedWithdrawals)

        // And on every later arrival at Connected, not only the first.
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        runCurrent()
        serviceEmits(VpnState.Connected)
        runCurrent()
        assertEquals(2, tapRefusedWithdrawals)
        quiesce()
    }

    // ── REVIEW-AND-023 (iOS #354): a switch that cannot be undone fails closed ──

    @Test
    fun `a switch over the teardown path that never connects keeps the block it held, and stops`() = runTest {
        connectAndEstablish()
        // Stealth is never rebuilt in place, so this switch tears down first.
        every { BirdoVpnService.stealthActive } returns true
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())
        vpnManager.connect("srv-2")
        every { BirdoVpnService.killSwitchActive } returns true

        serviceEmits(VpnState.Error(SessionCopy.NO_TUNNEL, FailureKind.NEVER_ESTABLISHED))
        advanceTimeBy(10 * 60_000L)

        // The previous session is gone and cannot be swapped back, as on the
        // live path (SessionCopy.switchFailedClosed): the kill switch's block
        // holds, and nothing re-dials behind it.
        assertFalse(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        coVerify(exactly = 1) { repository.connectVpn("srv-2", any()) }
        verify { prefs.sessionShouldBeUp = false }
        quiesce()
    }

    // ── Free-plan allowance at check-in (birdo-web PR #590) ─────────────

    @Test
    fun `a heartbeat inside the quota grace window says so and keeps the session`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        coEvery { repository.sendHeartbeat(any()) } returns ApiResult.Success(
            app.birdo.vpn.data.model.HeartbeatResponse(
                valid = true, quotaExceeded = true, quotaGraceSecondsRemaining = 840L,
            ),
        )

        advanceTimeBy(61_000)

        assertEquals(QuotaGrace(14), vpnManager.quotaGrace.value)
        assertEquals(VpnState.Connected, vpnManager.state.value)
        assertFalse(BirdoVpnService.ACTION_STOP in dispatchedActions)
        quiesce()
        serviceEmits(VpnState.Disconnected)
        assertNull("the notice goes with the session", vpnManager.quotaGrace.value)
    }

    @Test
    fun `quota_exceeded ends the session as a plan decision, releases the block and never re-dials`() = runTest {
        every { context.getString(R.string.session_quota_exceeded) } returns
            app.birdo.vpn.testing.StringsXml.text("session_quota_exceeded")
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        coEvery { repository.sendHeartbeat(any()) } returns ApiResult.Success(
            app.birdo.vpn.data.model.HeartbeatResponse(valid = false, quotaExceeded = true, reason = "quota_exceeded"),
        )

        advanceTimeBy(61_000)

        // A full STOP (the block released), with the shipped copy and the
        // plan kind that offers View plans.
        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        assertEquals(
            app.birdo.vpn.testing.StringsXml.text("session_quota_exceeded"),
            stringExtras[BirdoVpnService.EXTRA_STOP_REASON],
        )
        assertEquals(FailureKind.QUOTA_EXCEEDED.name, stringExtras[BirdoVpnService.EXTRA_STOP_KIND])
        verify { prefs.sessionShouldBeUp = false }
        // The peer is already gone server-side: nothing to release.
        coVerify(exactly = 0) { repository.disconnectVpn(any()) }

        serviceEmits(VpnState.Error(app.birdo.vpn.testing.StringsXml.text("session_quota_exceeded"), FailureKind.QUOTA_EXCEEDED))
        advanceTimeBy(30 * 60_000L)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
    }

    @Test
    fun `a re-dial refused with retryAfterSeconds waits that long before the next one`() = runTest {
        connectAndEstablish()
        coEvery { repository.connectVpn(any(), any()) } returns
            ApiResult.Error("Try again shortly", 503, retryAfterMs = 30_000L)

        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        // First re-dial ~2 s + the 5 s teardown wait; its 503 asks for 30 s.
        // Without the hint the second would follow ~4 s (+5 s) later.
        advanceTimeBy(20_000)
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
        val reconnecting = vpnManager.state.value
        assertTrue("TRANSIENT: still recovering, $reconnecting", reconnecting is VpnState.Reconnecting)

        advanceTimeBy(25_000)
        coVerify(exactly = 3) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `a psk_delivery_unavailable re-dial waits the server's 30 s and never asks without Quantum Protection`() = runTest {
        // MR-1639: the server would not hand this session's pre-shared key to
        // the relay over SSH, so it rolled the peer back. The supervisor
        // retries after the server's wait, and every retry asks for exactly
        // what the first dial did: Quantum Protection on, the ML-KEM key
        // attached. A classical connect here would be the very downgrade the
        // server refused to make.
        every { prefs.quantumProtectionEnabled } returns true
        mockkObject(BirdoPqManager)
        coEvery { BirdoPqManager.getClientPublicKeyB64(context) } returns "pq-public-key"
        every { prefs.lastServerId } returns "srv-1"
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = any(),
            )
        } returns ApiResult.Success(makeConnectResponse())
        vpnManager.connect("srv-1")
        serviceEmits(VpnState.Connected)
        runCurrent()
        assertEquals(VpnState.Connected, vpnManager.state.value)

        // What BirdoRepository returns for the 503 (ConnectErrorContractTest pins the mapping).
        val refusal = ApiResult.Error(
            app.birdo.vpn.testing.StringsXml.text("error_secure_setup_unavailable"),
            503,
            app.birdo.vpn.data.repository.FailureReason.SERVER_UNAVAILABLE,
            retryAfterMs = 30_000L,
            serverCode = app.birdo.vpn.data.repository.ConnectErrorCode.PSK_DELIVERY_UNAVAILABLE,
        )
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = any(),
            )
        } returns refusal

        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        // First re-dial ~2 s + the 5 s teardown wait; its 503 asks for 30 s.
        advanceTimeBy(20_000)
        coVerify(exactly = 2) {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = any(),
            )
        }
        val reconnecting = vpnManager.state.value
        assertTrue("TRANSIENT, not a refusal: still recovering, $reconnecting", reconnecting is VpnState.Reconnecting)

        advanceTimeBy(25_000)
        // All three dials, the two refused re-dials included, asked for PQ with the key; none without.
        coVerify(exactly = 3) {
            repository.connectVpn(
                serverNodeId = "srv-1", deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = true, pqClientPublicKey = "pq-public-key", integrityToken = any(),
                dnsFiltering = any(), rebuildOf = any(),
            )
        }
        coVerify(exactly = 0) {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = false, pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = any(),
            )
        }
        coVerify(exactly = 0) {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = isNull(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = any(),
            )
        }
        quiesce()
    }

    @Test
    fun `a tunnel_address_unavailable re-dial waits the server's 15 s, then dials again`() = runTest {
        // MR-2058 (birdo-web #711): the allocator could not prove a tunnel
        // address free and failed closed. The refusal is built from the
        // server's own body by the mapper BirdoRepository uses, so this is the
        // path from the wire to the supervisor.
        connectAndEstablish()
        val body = """{"statusCode":503,"message":"We could not assign your connection an address on this """ +
            """server just now. Please try again in a moment.","error":"tunnel_address_unavailable",""" +
            """"path":"/vpn/connect","details":{"retryable":true,"retryAfterSeconds":15}}"""
        val mapped = app.birdo.vpn.data.repository.ApiErrorMapper(app.birdo.vpn.testing.StringsXml).fromResponse(
            503, body, app.birdo.vpn.data.repository.ErrorContext.GENERAL, R.string.error_connect_failed,
        )
        val refusal = mapped.copy(
            retryAfterMs = app.birdo.vpn.data.repository.RetryAfter.forFailure(body, null, mapped.serverCode),
        )
        assertTrue("decoded as the contract's retryable code", refusal.serverCode.retryable)
        assertEquals(15_000L, refusal.retryAfterMs)
        coEvery { repository.connectVpn(any(), any()) } returns refusal

        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        // First re-dial ~2 s + the 5 s teardown wait; its 503 asks for 15 s.
        // Without the wait the second would follow ~4 s (+5 s) later.
        advanceTimeBy(19_000)
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
        val reconnecting = vpnManager.state.value
        assertTrue("TRANSIENT, not a refusal: still recovering, $reconnecting", reconnecting is VpnState.Reconnecting)

        advanceTimeBy(16_000)
        coVerify(exactly = 3) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `heartbeat valid=false after an idle gap past the reap window re-dials once behind the block`() = runTest {
        var now = 0L
        vpnManager.elapsedRealtime = { now }
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        every { BirdoVpnService.killSwitchActive } returns true
        coEvery { repository.sendHeartbeat(any()) } returns
            ApiResult.Success(app.birdo.vpn.data.model.HeartbeatResponse(valid = false))

        // The phone slept past the backend's 5-minute reap before this beat.
        now = VpnManager.REAP_WINDOW_MS + 60_000L
        advanceTimeBy(61_000)
        assertTrue(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)

        advanceTimeBy(30_000)
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `heartbeat 401 keeps the working tunnel, and the next drop asks for sign-in instead of retrying`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        coEvery { repository.sendHeartbeat(any()) } returns ApiResult.Error("Session expired", 401)

        advanceTimeBy(61_000)

        assertTrue(vpnManager.sessionExpired.value)
        assertEquals(VpnState.Connected, vpnManager.state.value)
        assertFalse(BirdoVpnService.ACTION_STOP in dispatchedActions)
        assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)

        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        advanceTimeBy(30 * 60_000L)
        assertEquals(FailureKind.SIGN_IN_REQUIRED, (vpnManager.state.value as VpnState.Error).kind)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
    }

    @Test
    fun `the first beat goes out as the tunnel comes up, then every 60 s, and a wake nudge beats once`() = runTest {
        var now = 0L
        vpnManager.elapsedRealtime = { now }
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        runCurrent()
        // WEB-HB: the backend keeps only keys that checked in.
        coVerify(exactly = 1) { repository.sendHeartbeat("key-123") }

        advanceTimeBy(59_000)
        coVerify(exactly = 1) { repository.sendHeartbeat(any()) }
        now = 61_000
        advanceTimeBy(2_000)
        coVerify(exactly = 2) { repository.sendHeartbeat("key-123") }

        // Screen on right after a beat: dropped.
        vpnManager.heartbeatNow()
        runCurrent()
        coVerify(exactly = 2) { repository.sendHeartbeat(any()) }

        now += 30_000
        vpnManager.heartbeatNow()
        runCurrent()
        coVerify(exactly = 3) { repository.sendHeartbeat(any()) }

        // The loop ends with the session (and must, or the test scheduler
        // would advance it forever).
        serviceEmits(VpnState.Disconnected)
        advanceTimeBy(5 * 60_000L)
        coVerify(exactly = 3) { repository.sendHeartbeat(any()) }
    }

    // ── WEB-HB: the heartbeat's reason ──────────────────────────────────

    private fun beatsAnswer(valid: Boolean, reason: String?) {
        coEvery { repository.sendHeartbeat(any()) } returns
            ApiResult.Success(app.birdo.vpn.data.model.HeartbeatResponse(valid = valid, reason = reason))
    }

    @Test
    fun `evicted stops the session with the canonical sentence and never re-dials`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        beatsAnswer(valid = false, reason = "evicted")

        advanceTimeBy(61_000)

        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        assertEquals(SessionCopy.EVICTED, stringExtras[BirdoVpnService.EXTRA_STOP_REASON])
        assertEquals(FailureKind.EVICTED.name, stringExtras[BirdoVpnService.EXTRA_STOP_KIND])
        verify { prefs.sessionShouldBeUp = false }
        serviceEmits(VpnState.Error(SessionCopy.EVICTED, FailureKind.EVICTED))
        advanceTimeBy(30 * 60_000L)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
    }

    @Test
    fun `reaped rebuilds once behind the block, even while beats were flowing`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        every { BirdoVpnService.killSwitchActive } returns true
        beatsAnswer(valid = false, reason = "reaped")

        advanceTimeBy(61_000)
        assertTrue(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        assertFalse(BirdoVpnService.ACTION_STOP in dispatchedActions)
        advanceTimeBy(30_000)
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `a server that went offline for good is replaced by another one, behind the block`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        every { BirdoVpnService.killSwitchActive } returns true
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(makeServer(id = "srv-1", load = 1), makeServer(id = "srv-2", load = 50)),
        )
        beatsAnswer(valid = false, reason = "server_offline")

        advanceTimeBy(61_000)
        assertTrue(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        advanceTimeBy(30_000)
        // srv-1 is the lowest load, and the one that went away: never re-dialled.
        coVerify(exactly = 1) { repository.connectVpn("srv-1", any()) }
        coVerify(exactly = 1) { repository.connectVpn("srv-2", any()) }
        quiesce()
    }

    // ── MR-2492: the retry rule (MR-2212, the same on every client) ────────
    //
    // Owner 2026-11-19: a server the client chose may move to another country,
    // once; a location the user picked never leaves its country without a tap.
    // The move off a server the heartbeat says went offline used to be a quick
    // connect that skipped it: the best relay in ANY country, whoever chose.

    /** A relay in [countryCode]/[city]; makeServer's are all in London. */
    private fun relay(id: String, countryCode: String, city: String, load: Int, isOnline: Boolean = true) =
        makeServer(id = id, load = load, isOnline = isOnline, accessible = true)
            .copy(country = "country-of-$countryCode", countryCode = countryCode, city = city)

    /** The last server and who chose it, as AppPreferences keeps them: what a dial writes, the next re-dial reads. */
    private var lastServer: String? = null
    private var lastAutoPicked = false

    private fun keepLastServer(id: String? = null, autoPicked: Boolean = false) {
        lastServer = id
        lastAutoPicked = autoPicked
        every { prefs.lastServerId } answers { lastServer }
        every { prefs.lastServerId = any() } answers { lastServer = firstArg() }
        every { prefs.lastServerAutoPicked } answers { lastAutoPicked }
        every { prefs.lastServerAutoPicked = any() } answers { lastAutoPicked = firstArg() }
        // Round 3 (review L1): both in one write.
        every { prefs.rememberLastServer(any(), any()) } answers {
            lastServer = firstArg()
            lastAutoPicked = secondArg()
        }
    }

    private fun serversAre(vararg lists: List<VpnServer>) {
        coEvery { repository.getServers(any()) } returnsMany lists.map { ApiResult.Success(it) }
    }

    /**
     * The session is up; then the heartbeat says its server went offline for
     * good, and the supervisor acts. With [killSwitch] the teardown puts the
     * block up first; without it there is no block at all.
     */
    private fun TestScope.upThenServerGoesOffline(killSwitch: Boolean = true) {
        serviceEmits(VpnState.Connected)
        runCurrent()
        every { BirdoVpnService.killSwitchActive } returns killSwitch
        beatsAnswer(valid = false, reason = "server_offline")
        advanceTimeBy(61_000)
        assertEquals(killSwitch, BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        advanceTimeBy(30_000)
    }

    @Test
    fun `MR-2492 a quick connect's server is the client's pick, and moves once to another country when it goes offline`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(
            listOf(
                relay("fra", "DE", "Frankfurt", 10),
                relay("sto", "SE", "Stockholm", 20),
                relay("ams", "NL", "Amsterdam", 30),
            ),
        )
        try {
            vpnManager.quickConnect()
            assertEquals("fra", lastServer)
            assertTrue("a quick connect's server is the client's pick", lastAutoPicked)

            upThenServerGoesOffline()

            coVerify(exactly = 1) { repository.connectVpn("fra", any()) }
            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
            coVerify(exactly = 0) { repository.connectVpn("ams", any()) }
            assertEquals("sto", lastServer)
            assertTrue("the move keeps the rule of the pick it replaces", lastAutoPicked)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 a location the user picked never leaves its country when its server goes offline`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        // No other server in Germany; Amsterdam and London are empty.
        serversAre(
            listOf(
                relay("fra", "DE", "Frankfurt", 10),
                relay("ams", "NL", "Amsterdam", 0),
                relay("lon", "GB", "London", 0),
            ),
        )
        try {
            vpnManager.connect("fra")
            assertEquals("fra", lastServer)
            assertFalse("a tapped location is the user's", lastAutoPicked)

            upThenServerGoesOffline()
            advanceTimeBy(30 * 60_000L)

            // Nothing moves, and the app says so in iOS's words.
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
            val error = vpnManager.state.value as? VpnState.Error
            assertEquals(SessionCopy.SERVER_UNREACHABLE, error?.message)
            assertEquals(FailureKind.REFUSED, error?.kind)
            verify { prefs.sessionShouldBeUp = false }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 a location the user picked may move to another server in its own country`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(
            listOf(
                relay("nyc", "US", "New York", 10),
                relay("lax", "US", "Los Angeles", 70),
                relay("yyz", "CA", "Toronto", 0),
            ),
        )
        try {
            vpnManager.connect("nyc")

            upThenServerGoesOffline()

            coVerify(exactly = 1) { repository.connectVpn("lax", any()) }
            coVerify(exactly = 0) { repository.connectVpn("yyz", any()) }
            assertEquals("lax", lastServer)
            assertFalse("still the user's location", lastAutoPicked)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 the one automatic move is never followed by a second`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        // The move's own /connect does not get through...
        coEvery { repository.connectVpn("sto", any()) } returns ApiResult.Error("timeout")
        coEvery { repository.connectVpn("ams", any()) } returns ApiResult.Success(makeConnectResponse())
        val first = listOf(
            relay("fra", "DE", "Frankfurt", 10),
            relay("sto", "SE", "Stockholm", 20),
            relay("ams", "NL", "Amsterdam", 30),
        )
        // ...and by the next re-dial Stockholm is listed offline too.
        val later = listOf(
            relay("fra", "DE", "Frankfurt", 10, isOnline = false),
            relay("sto", "SE", "Stockholm", 20, isOnline = false),
            relay("ams", "NL", "Amsterdam", 30),
        )
        serversAre(first, first, later)
        try {
            vpnManager.quickConnect()

            upThenServerGoesOffline()
            advanceTimeBy(5 * 60_000L)

            // The supervisor retries the move, never a second relay.
            coVerify(atLeast = 2) { repository.connectVpn("sto", any()) }
            coVerify(exactly = 0) { repository.connectVpn("ams", any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 the tile's dial of a last server the user picked keeps it in its country`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer("fra", autoPicked = false)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(listOf(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 0)))
        try {
            vpnManager.connectPreferred()
            assertFalse(lastAutoPicked)

            upThenServerGoesOffline()

            coVerify(exactly = 0) { repository.connectVpn("sto", any()) }
            assertEquals(SessionCopy.SERVER_UNREACHABLE, (vpnManager.state.value as? VpnState.Error)?.message)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 the tile's dial of a last server the client picked lets it move country`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer("fra", autoPicked = true)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(listOf(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 0)))
        try {
            vpnManager.connectPreferred()
            assertTrue("re-dialling the last server keeps who chose it", lastAutoPicked)

            upThenServerGoesOffline()

            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
            assertTrue(lastAutoPicked)
        } finally {
            quiesce()
        }
    }

    // ── MR-2492 round 2: what the user is told ────────────────────────────

    /**
     * Every Error the manager publishes, in order, as its one funnel trails it
     * ("manager state=Error(KIND): message"). The supervisor answers the
     * server-offline Error with Reconnecting at once, so the state alone
     * never shows it.
     */
    private fun recordPublishedErrors(): MutableList<String> {
        val trails = mutableListOf<String>()
        mockkObject(app.birdo.vpn.utils.FaultReporter)
        every { app.birdo.vpn.utils.FaultReporter.trail(any(), any()) } answers { trails += secondArg<String>() }
        return trails
    }

    private fun relayOutOfPlan(id: String, countryCode: String, city: String) =
        relay(id, countryCode, city, load = 0).copy(accessible = false)

    @Test
    fun `MR-2492 a location the user picked is never told it is moving to another location`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        val published = recordPublishedErrors()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(listOf(relay("nyc", "US", "New York", 10), relay("lax", "US", "Los Angeles", 70)))
        try {
            vpnManager.connect("nyc")

            upThenServerGoesOffline()

            // As iOS says while it finds out: neutral, no promise of a move.
            assertTrue(published.toString(), published.any { it.endsWith("DIED_AFTER_HANDSHAKE): Checking the connection…") })
            assertFalse(published.toString(), published.any { "another location" in it })
            // It still moves, inside its own country.
            coVerify(exactly = 1) { repository.connectVpn("lax", any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 a picked location with nothing reachable in its country stops on the sentence that offers another server`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        val published = recordPublishedErrors()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(listOf(relay("fra", "DE", "Frankfurt", 10), relay("ams", "NL", "Amsterdam", 0)))
        try {
            vpnManager.connect("fra")

            upThenServerGoesOffline()

            assertFalse(published.toString(), published.any { "another location" in it })
            val error = vpnManager.state.value as? VpnState.Error
            assertEquals("This server isn't reachable right now. Choose a server to connect.", error?.message)
            assertEquals(FailureKind.REFUSED, error?.kind)
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 a user's pick with nothing the plan can use left says so as a plan matter`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        // In its country or out of it, nothing else is online and open to this plan.
        serversAre(
            listOf(
                relay("fra", "DE", "Frankfurt", 10),
                relay("ber", "DE", "Berlin", 0, isOnline = false),
                relayOutOfPlan("muc", "DE", "Munich"),
                relay("ams", "NL", "Amsterdam", 0, isOnline = false),
                relayOutOfPlan("lon", "GB", "London"),
            ),
        )
        try {
            vpnManager.connect("fra")

            upThenServerGoesOffline()

            val error = vpnManager.state.value as? VpnState.Error
            assertEquals(SessionCopy.NO_SERVERS, error?.message)
            assertEquals(FailureKind.REFUSED, error?.kind)
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 an automatic pick with nothing the plan can use left says so as a plan matter`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(
            listOf(
                relay("fra", "DE", "Frankfurt", 10),
                relay("ams", "NL", "Amsterdam", 0, isOnline = false),
                relayOutOfPlan("lon", "GB", "London"),
            ),
        )
        try {
            vpnManager.quickConnect()
            assertTrue(lastAutoPicked)

            upThenServerGoesOffline()

            val error = vpnManager.state.value as? VpnState.Error
            assertEquals(SessionCopy.NO_SERVERS, error?.message)
            assertEquals(FailureKind.REFUSED, error?.kind)
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 a server the client chose is told it is moving to another location, and moves`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        val published = recordPublishedErrors()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(listOf(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20)))
        try {
            vpnManager.quickConnect()

            upThenServerGoesOffline()

            assertTrue(published.toString(), published.any { it.endsWith("DIED_AFTER_HANDSHAKE): ${SessionCopy.SERVER_OFFLINE}") })
            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
        } finally {
            quiesce()
        }
    }

    // ── MR-2492 round 3: the kill switch on the stop path (review of #652, M1) ──
    //
    // A server that went offline with nothing to replace it ends the session.
    // Kill switch on: fail-closed, the block the teardown put up stays held.
    // Kill switch off: the user chose fail-open, and a dead tunnel carries
    // nothing, so it must come down, as a revoke's does.

    private suspend fun multiHopDialled() {
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse())
        vpnManager.connectMultiHop("de-1", "nl-1")
    }

    @Test
    fun `MR-2492 with the kill switch off, a picked location that stops takes the dead tunnel down`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(listOf(relay("fra", "DE", "Frankfurt", 10), relay("ams", "NL", "Amsterdam", 0)))
        try {
            vpnManager.connect("fra")

            upThenServerGoesOffline(killSwitch = false)
            advanceTimeBy(30 * 60_000L)

            assertTrue(dispatchedActions.toString(), BirdoVpnService.ACTION_STOP in dispatchedActions)
            assertEquals(SessionCopy.SERVER_UNREACHABLE, stringExtras[BirdoVpnService.EXTRA_STOP_REASON])
            assertEquals(FailureKind.REFUSED.name, stringExtras[BirdoVpnService.EXTRA_STOP_KIND])
            assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
            assertNotEquals(VpnState.Connected, vpnManager.state.value)
            verify { prefs.sessionShouldBeUp = false }
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 with the kill switch on, a picked location that stops keeps the block held`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(listOf(relay("fra", "DE", "Frankfurt", 10), relay("ams", "NL", "Amsterdam", 0)))
        try {
            vpnManager.connect("fra")

            upThenServerGoesOffline(killSwitch = true)
            advanceTimeBy(30 * 60_000L)

            assertFalse("fail-closed: no STOP", BirdoVpnService.ACTION_STOP in dispatchedActions)
            assertFalse(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
            assertEquals(SessionCopy.SERVER_UNREACHABLE, (vpnManager.state.value as? VpnState.Error)?.message)
            verify { prefs.sessionShouldBeUp = false }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 with the kill switch off, a Multi-Hop route that went offline takes the dead tunnel down`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        try {
            multiHopDialled()

            upThenServerGoesOffline(killSwitch = false)

            assertTrue(dispatchedActions.toString(), BirdoVpnService.ACTION_STOP in dispatchedActions)
            assertEquals(SessionCopy.MULTI_HOP_ROUTE_OFFLINE, stringExtras[BirdoVpnService.EXTRA_STOP_REASON])
            assertEquals(FailureKind.REFUSED.name, stringExtras[BirdoVpnService.EXTRA_STOP_KIND])
            assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
            verify { prefs.sessionShouldBeUp = false }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 with the kill switch on, a Multi-Hop route that went offline keeps the block held`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        try {
            multiHopDialled()

            upThenServerGoesOffline(killSwitch = true)

            assertFalse("fail-closed: no STOP", BirdoVpnService.ACTION_STOP in dispatchedActions)
            assertFalse(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
            assertEquals(SessionCopy.MULTI_HOP_ROUTE_OFFLINE, (vpnManager.state.value as? VpnState.Error)?.message)
        } finally {
            quiesce()
        }
    }

    // ── MR-2492 round 3: a server deleted from the fleet (owner decision) ──
    //
    // server_offline also covers a delete, and a deleted node is gone from the
    // next /vpn/servers. A server the client chose moves to the best eligible
    // server anywhere; a location the user picked moves only inside the
    // country the list cached before the refresh had it in, else it stops.

    @Test
    fun `MR-2492 an automatic pick whose server was deleted moves to the best server anywhere`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(
            listOf(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20), relay("ams", "NL", "Amsterdam", 30)),
            // Frankfurt was deleted: not in the fresh list at all.
            listOf(relay("sto", "SE", "Stockholm", 20), relay("ams", "NL", "Amsterdam", 30)),
        )
        try {
            vpnManager.quickConnect()
            assertEquals("fra", lastServer)

            upThenServerGoesOffline()

            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
            coVerify(exactly = 0) { repository.connectVpn("ams", any()) }
            assertTrue(lastAutoPicked)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 a location the user picked whose server was deleted moves inside the country it was last listed in`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        every { repository.lastKnownServer("fra") } returns relay("fra", "DE", "Frankfurt", 10)
        serversAre(listOf(relay("ber", "DE", "Berlin", 50), relay("ams", "NL", "Amsterdam", 0)))
        try {
            vpnManager.connect("fra")

            upThenServerGoesOffline()

            coVerify(exactly = 1) { repository.connectVpn("ber", any()) }
            coVerify(exactly = 0) { repository.connectVpn("ams", any()) }
            assertFalse("still the user's location", lastAutoPicked)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 a location the user picked whose server was deleted, with nothing left in its country, stops and offers another server`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        every { repository.lastKnownServer("fra") } returns relay("fra", "DE", "Frankfurt", 10)
        serversAre(listOf(relay("ams", "NL", "Amsterdam", 0)))
        try {
            vpnManager.connect("fra")

            upThenServerGoesOffline()

            val error = vpnManager.state.value as? VpnState.Error
            assertEquals(SessionCopy.SERVER_UNREACHABLE, error?.message)
            assertEquals(
                app.birdo.vpn.ui.screen.Remedy.CHOOSE_SERVER,
                app.birdo.vpn.ui.screen.homeRemedy(app.birdo.vpn.ui.viewmodel.VpnUiState(vpnState = error!!)),
            )
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2492 a location the user picked whose deleted server's country is unknown stops`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        every { repository.lastKnownServer(any()) } returns null
        serversAre(listOf(relay("ber", "DE", "Berlin", 50), relay("ams", "NL", "Amsterdam", 0)))
        try {
            vpnManager.connect("fra")

            upThenServerGoesOffline()

            assertEquals(SessionCopy.SERVER_UNREACHABLE, (vpnManager.state.value as? VpnState.Error)?.message)
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        } finally {
            quiesce()
        }
    }

    // ── MR-2595: ONE retry on another relay after no first handshake ───────
    //
    // Owner (2026-11-19 Q2; 2026-11-20 "Same country, like iPhone"): a server
    // the client chose gets ONE retry, the same city first, then the best
    // server anywhere; a location the user picked gets ONE retry inside its
    // country, else its own error stands, never abroad; only relays a fresh
    // /vpn/servers lists online and open to the plan; Multi-Hop never moves;
    // only a TRUE no-answer spends it; the log says counts only. Desktop #470
    // (MR-2514, MR-2569), iOS #549/#645/#648. Android had none (review of
    // web #965): a connect whose server never answered stopped on its error.

    /**
     * The service's verdict that the server never answered this setup's first
     * handshake: the transport probe's, on the last transport it had.
     */
    private fun noAnswer() = VpnState.Error(SessionCopy.NO_TUNNEL, FailureKind.NEVER_ESTABLISHED, unanswered = true)

    /**
     * The setup the service is running gets no answer. Then the time a retry's
     * teardown waits for the service runs out (no fake service answers it).
     */
    private fun TestScope.serverNeverAnswers() {
        serviceEmits(VpnState.Connecting)
        serviceEmits(noAnswer())
        advanceTimeBy(6_000)
    }

    /** The setup the service is running handshakes. */
    private fun TestScope.serverAnswers() {
        serviceEmits(VpnState.Connecting)
        serviceEmits(VpnState.Connected)
        runCurrent()
    }

    /** /vpn/servers, as the dial (if it reads it) and then the retry read it. */
    private fun listed(vararg servers: VpnServer) = serversAre(servers.toList(), servers.toList())

    /** Every RelayRetryLanding VpnManager announces, from now on. */
    private fun TestScope.recordLandings(): MutableList<RelayRetryLanding> {
        val landed = mutableListOf<RelayRetryLanding>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
            vpnManager.relayRetryLanded.collect { landed += it }
        }
        return landed
    }

    @Test
    fun `MR-2595 a server the client chose that never answers is retried once, in its own city first`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(
            relay("fra", "DE", "Frankfurt", 10),
            relay("sto", "SE", "Stockholm", 20),
            relay("fra-2", "DE", "Frankfurt", 60),
        )
        try {
            vpnManager.quickConnect()
            assertEquals("fra", lastServer)
            assertTrue("a quick connect's server is the client's pick", lastAutoPicked)

            serverNeverAnswers()

            // From a fresh list: the same city before a less loaded server abroad.
            coVerify(exactly = 1) { repository.getServers(true) }
            coVerify(exactly = 1) { repository.connectVpn("fra-2", any()) }
            coVerify(exactly = 0) { repository.connectVpn("sto", any()) }
            assertTrue(vpnManager.state.value.toString(), vpnManager.state.value.isConnectingPhase)
            assertEquals(SessionCopy.RELAY_RETRY_SAME_COUNTRY, vpnManager.relayRetryNotice.value)

            // The retry gets no answer either: its error ends the connect.
            serverNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
            coVerify(exactly = 1) { repository.getServers(true) }
            val error = vpnManager.state.value as? VpnState.Error
            assertEquals(SessionCopy.NO_TUNNEL, error?.message)
            assertEquals(FailureKind.NEVER_ESTABLISHED, error?.kind)
            verify { prefs.sessionShouldBeUp = false }
            assertNull(vpnManager.relayRetryNotice.value)
            // A server that never answered is never saved as the last server.
            assertEquals("fra", lastServer)
            assertTrue(lastAutoPicked)
        } finally {
            quiesce()
        }
    }

    /**
     * The connect is not over while its retry decides: no surface (Home, the
     * widget, the notification's alert, all of which follow this state) may
     * hear that it failed, only to see it connect a moment later. With nothing
     * that qualifies, the original Error is published, once.
     */
    @Test
    fun `MR-2595 no surface hears the connect failed while its retry decides`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(
            listOf(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20)),
            listOf(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20)),
            // The second connect's fresh list has nothing else open to the plan.
            listOf(relay("fra", "DE", "Frankfurt", 10), relayOutOfPlan("sto", "SE", "Stockholm")),
        )
        val errors = mutableListOf<VpnState.Error>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
            vpnManager.state.collect { if (it is VpnState.Error) errors += it }
        }
        try {
            vpnManager.quickConnect()
            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
            assertEquals(emptyList<VpnState.Error>(), errors)

            // A new connect, whose fresh list has nothing left to retry on.
            vpnManager.quickConnect()
            serverNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            assertEquals(listOf(SessionCopy.NO_TUNNEL), errors.map { it.message })
            assertFalse("the error the user sees spends nothing more", errors.single().unanswered)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a server the client chose with nothing else in its city is retried on the best server anywhere`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(
            relay("fra", "DE", "Frankfurt", 10),
            relay("sto", "SE", "Stockholm", 20),
            relay("ams", "NL", "Amsterdam", 30),
        )
        try {
            vpnManager.quickConnect()

            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
            coVerify(exactly = 0) { repository.connectVpn("ams", any()) }
            assertEquals(SessionCopy.RELAY_RETRY_ANYWHERE, vpnManager.relayRetryNotice.value)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a location the user picked that never answers is retried once, inside its country only`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(
            relay("nyc", "US", "New York", 10),
            relay("yyz", "CA", "Toronto", 0),
            relay("lax", "US", "Los Angeles", 70),
        )
        try {
            vpnManager.connect("nyc")
            assertFalse("a tapped location is the user's", lastAutoPicked)

            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("lax", any()) }
            coVerify(exactly = 0) { repository.connectVpn("yyz", any()) }
            assertEquals(SessionCopy.RELAY_RETRY_SAME_COUNTRY, vpnManager.relayRetryNotice.value)

            serverNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
            coVerify(exactly = 0) { repository.connectVpn("yyz", any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a location the user picked with no other server in its country keeps its own error, never abroad`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(
            relay("fra", "DE", "Frankfurt", 10),
            relay("ams", "NL", "Amsterdam", 0),
            relay("lon", "GB", "London", 0),
        )
        try {
            vpnManager.connect("fra")

            serverNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            // It looked, in a fresh list, and found nothing at home.
            coVerify(exactly = 1) { repository.getServers(true) }
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
            val error = vpnManager.state.value as? VpnState.Error
            assertEquals(SessionCopy.NO_TUNNEL, error?.message)
            assertEquals(FailureKind.NEVER_ESTABLISHED, error?.kind)
            assertEquals(
                app.birdo.vpn.ui.screen.Remedy.CHOOSE_SERVER,
                app.birdo.vpn.ui.screen.homeRemedy(app.birdo.vpn.ui.viewmodel.VpnUiState(vpnState = error!!)),
            )
            assertNull(vpnManager.relayRetryNotice.value)
            verify { prefs.sessionShouldBeUp = false }
            assertFalse(
                "nothing is torn down for a retry that never runs",
                BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions,
            )
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a Multi-Hop route that never answers never moves`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        listed(relay("de-1", "DE", "Frankfurt", 10), relay("de-2", "DE", "Frankfurt", 0))
        try {
            multiHopDialled()

            serverNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            coVerify(exactly = 0) { repository.getServers(any()) }
            coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
            coVerify(exactly = 1) {
                repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
            }
            assertEquals(SessionCopy.NO_TUNNEL, (vpnManager.state.value as? VpnState.Error)?.message)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a failure of this device's own spends no retry and moves nothing`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("fra-2", "DE", "Frankfurt", 0))
        val local = listOf(
            // the Stealth helper (Xray), and a Stealth the server refused
            VpnState.Error(SessionCopy.STEALTH_FAILED, FailureKind.STEALTH_FAILED),
            // the adapter and the engine
            VpnState.Error(SessionCopy.VPN_PERMISSION, FailureKind.VPN_PERMISSION_REQUIRED),
            VpnState.Error(SessionCopy.ENGINE_FAILED, FailureKind.TRANSIENT),
            // the kill switch could not be armed (the no-answer path's own Error is replaced by this one)
            VpnState.Error(SessionCopy.KILL_SWITCH_NOT_ARMED, FailureKind.NEVER_ESTABLISHED),
            // a rate limit
            VpnState.Error(SessionCopy.RATE_LIMITED, FailureKind.TRANSIENT),
            VpnState.Error(SessionCopy.QUANTUM_FAILED, FailureKind.QUANTUM_FAILED),
            // a watchdog that ran out: a timer, not the probe's verdict
            VpnState.Error(SessionCopy.NO_TUNNEL, FailureKind.NEVER_ESTABLISHED),
        )
        try {
            for (error in local) {
                vpnManager.connect("fra")
                serviceEmits(VpnState.Connecting)
                serviceEmits(error)
                advanceTimeBy(6_000)
                assertEquals(error.message, (vpnManager.state.value as? VpnState.Error)?.message)
            }

            coVerify(exactly = 0) { repository.getServers(any()) }
            coVerify(exactly = 0) { repository.connectVpn("fra-2", any()) }
            assertNull(vpnManager.relayRetryNotice.value)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a local failure first leaves the retry for the no-answer that follows`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer("fra", autoPicked = false)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("fra-2", "DE", "Frankfurt", 40))
        try {
            // Always-on: a system start heals what fails on its own.
            assertTrue(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
            runCurrent()
            serviceEmits(VpnState.Connecting)
            serviceEmits(VpnState.Error(SessionCopy.ENGINE_FAILED, FailureKind.TRANSIENT))
            // The backoff, then the re-dial's teardown wait.
            advanceTimeBy(10_000)
            coVerify(exactly = 2) { repository.connectVpn("fra", any()) }
            coVerify(exactly = 0) { repository.getServers(any()) }

            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("fra-2", any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a session that was up is not moved by a re-dial that gets no answer`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("fra-2", "DE", "Frankfurt", 0))
        try {
            vpnManager.connect("fra")
            serverAnswers()
            // A drop: the supervisor re-dials the same server (and #652 moves a server that went away).
            serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
            advanceTimeBy(10_000)

            serverNeverAnswers()
            advanceTimeBy(60_000)

            coVerify(exactly = 0) { repository.connectVpn("fra-2", any()) }
            coVerify(exactly = 0) { repository.getServers(true) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a retried user pick lands as the user's, saved only once it answers`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("nyc", "US", "New York", 10), relay("lax", "US", "Los Angeles", 70))
        val landed = recordLandings()
        try {
            vpnManager.connect("nyc")

            serverNeverAnswers()
            coVerify(exactly = 1) { repository.connectVpn("lax", any()) }
            // Not yet: a server that has not answered is never saved (Desktop #470, L1).
            assertEquals("nyc", lastServer)
            assertTrue(landed.isEmpty())

            serverAnswers()

            assertEquals(VpnState.Connected, vpnManager.state.value)
            assertEquals("lax", lastServer)
            assertFalse("the move keeps who chose: still the user's location", lastAutoPicked)
            assertEquals(listOf("lax" to SelectionOrigin.USER), landed.map { it.server.id to it.origin })
            assertNull(vpnManager.relayRetryNotice.value)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a retried client's pick lands as the client's`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20))
        val landed = recordLandings()
        try {
            vpnManager.quickConnect()

            serverNeverAnswers()
            serverAnswers()

            assertEquals("sto", lastServer)
            assertTrue("the move keeps who chose: still the client's pick", lastAutoPicked)
            assertEquals(listOf("sto" to SelectionOrigin.AUTOMATIC), landed.map { it.server.id to it.origin })
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 the retry never goes to a server listed offline or closed to the plan`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(
            relay("fra", "DE", "Frankfurt", 10),
            // A node held for its jurisdiction fails its health check: listed offline.
            relay("fra-held", "DE", "Frankfurt", 0, isOnline = false),
            relayOutOfPlan("sto", "SE", "Stockholm"),
            relay("ams", "NL", "Amsterdam", 40),
        )
        try {
            vpnManager.quickConnect()

            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("ams", any()) }
            coVerify(exactly = 0) { repository.connectVpn("fra-held", any()) }
            coVerify(exactly = 0) { repository.connectVpn("sto", any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 the retry chooses from a fresh list, never the one the dial read`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        serversAre(
            listOf(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20), relay("ams", "NL", "Amsterdam", 30)),
            // Stockholm went offline since.
            listOf(
                relay("fra", "DE", "Frankfurt", 10),
                relay("sto", "SE", "Stockholm", 20, isOnline = false),
                relay("ams", "NL", "Amsterdam", 30),
            ),
        )
        try {
            vpnManager.quickConnect()

            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("ams", any()) }
            coVerify(exactly = 0) { repository.connectVpn("sto", any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 with no fresh list in time there is no retry, and the original error stands`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        coEvery { repository.getServers(false) } returns
            ApiResult.Success(listOf(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20)))
        coEvery { repository.getServers(true) } coAnswers { awaitCancellation() }
        try {
            vpnManager.quickConnect()

            serverNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
            assertEquals(SessionCopy.NO_TUNNEL, (vpnManager.state.value as? VpnState.Error)?.message)
            assertNull(vpnManager.relayRetryNotice.value)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a Disconnect while the retry looks for a server ends it`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        val servers = listOf(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20))
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        coEvery { repository.getServers(false) } returns ApiResult.Success(servers)
        val fresh = CompletableDeferred<ApiResult<List<VpnServer>>>()
        coEvery { repository.getServers(true) } coAnswers { fresh.await() }
        vpnManager.quickConnect()
        serviceEmits(VpnState.Connecting)
        serviceEmits(noAnswer())
        runCurrent()

        vpnManager.disconnect()
        fresh.complete(ApiResult.Success(servers))
        advanceTimeBy(30 * 60_000L)

        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        assertNull(vpnManager.relayRetryNotice.value)
    }

    // ── MR-2595 review of #675, M1: the block and the retry ───────────────
    //
    // Kill switch ON: the service arms the block before it publishes the
    // verdict, and the retry's fail-closed teardown keeps it to the next
    // tunnel. Kill switch OFF: the service has already taken the tunnel down
    // (the user chose fail-open), so a block forced at the retry's teardown
    // protects nothing, and a retry refused before its START used to leave it
    // up with no tunnel (a switch, a system start). The retry forces nothing,
    // as on Desktop (#470, cover_the_gap only for a live session) and iOS.

    @Test
    fun `MR-2595 with the kill switch on, the block is held from the no-answer to the next tunnel`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20))
        try {
            vpnManager.quickConnect()
            val firstStart = dispatchedActions.indexOf(BirdoVpnService.ACTION_START)
            assertTrue(firstStart >= 0)

            serverNeverAnswers()

            // Between the two tunnels: one fail-closed teardown that keeps the
            // kill switch's block; no STOP, no release.
            assertEquals(
                listOf(BirdoVpnService.ACTION_SWITCH_TEARDOWN, BirdoVpnService.ACTION_START),
                dispatchedActions.drop(firstStart + 1),
            )
            assertTrue(booleanExtras.toString(), teardownExtras(killSwitch = true, forceBlock = false))
            // The server that did not answer gives its peer back before the next is asked for.
            coVerify(exactly = 1) { repository.disconnectVpn("key-123") }
            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 with the kill switch off, the retry forces no block, there being no tunnel left to protect`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20))
        try {
            vpnManager.quickConnect()

            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
            assertFalse(booleanExtras.toString(), (BirdoVpnService.EXTRA_FORCE_BLOCK to true) in booleanExtras)
            assertTrue(booleanExtras.toString(), (BirdoVpnService.EXTRA_FORCE_BLOCK to false) in booleanExtras)
            assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 with the kill switch off, a system start whose retry is refused leaves nothing blocked`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        keepLastServer("fra", autoPicked = false)
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        // The retry's /connect is refused inside its 200: a terminal REFUSED.
        coEvery { repository.connectVpn("fra-2", any()) } returns ApiResult.Success(makeConnectResponse(success = false))
        listed(relay("fra", "DE", "Frankfurt", 10), relay("fra-2", "DE", "Frankfurt", 40))
        try {
            assertTrue(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
            runCurrent()

            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("fra-2", any()) }
            assertEquals(FailureKind.REFUSED, (vpnManager.state.value as? VpnState.Error)?.kind)
            // Nothing armed a block the refused system start would have kept
            // (a HEADLESS start never releases one: A1-003).
            assertFalse(booleanExtras.toString(), (BirdoVpnService.EXTRA_FORCE_BLOCK to true) in booleanExtras)
            assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 with the kill switch off, a switch from a live Stealth session whose retry is refused leaves nothing blocked`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        keepLastServer()
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        coEvery { repository.connectVpn("ber", any()) } returns ApiResult.Success(makeConnectResponse())
        coEvery { repository.connectVpn("muc", any()) } returns ApiResult.Success(makeConnectResponse(success = false))
        // Only the retry reads the list.
        listed(relay("ber", "DE", "Berlin", 10), relay("muc", "DE", "Munich", 30), relay("ams", "NL", "Amsterdam", 0))
        try {
            vpnManager.connect("fra")
            serverAnswers()
            // A Stealth session is never rebuilt in place: the switch takes the teardown path.
            every { BirdoVpnService.stealthActive } returns true

            vpnManager.connect("ber")
            coVerify(exactly = 1) { repository.connectVpn("ber", any()) }

            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("muc", any()) }
            coVerify(exactly = 0) { repository.connectVpn("ams", any()) }
            assertEquals(FailureKind.REFUSED, (vpnManager.state.value as? VpnState.Error)?.kind)
            // A switch keeps a block it finds (A1-003): none may have been forced up for it.
            assertFalse(booleanExtras.toString(), (BirdoVpnService.EXTRA_FORCE_BLOCK to true) in booleanExtras)
            assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 with the kill switch on, a connect from idle whose retry fails too releases the block it put up`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20))
        try {
            vpnManager.quickConnect()
            // The service armed the block before it published the no-answer.
            every { BirdoVpnService.killSwitchActive } returns true

            serverNeverAnswers()
            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
            assertFalse("held through the retry", BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)

            serverNeverAnswers()

            // A1-003: a dial from an unprotected state takes down the block it put up.
            assertTrue(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
            assertEquals(SessionCopy.NO_TUNNEL, (vpnManager.state.value as? VpnState.Error)?.message)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 with the kill switch on, a system start whose retry fails keeps the block`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer("fra", autoPicked = false)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("fra-2", "DE", "Frankfurt", 40))
        try {
            assertTrue(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
            runCurrent()
            every { BirdoVpnService.killSwitchActive } returns true

            serverNeverAnswers()
            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("fra-2", any()) }
            // A1-003: a system start keeps the block, and its wish, while it heals.
            assertFalse(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
            verify(exactly = 0) { prefs.sessionShouldBeUp = false }
        } finally {
            quiesce()
        }
    }

    // ── MR-2625: the Stealth fallback follows the kill-switch setting ──────
    //
    // Review of #675 (INFO): the Stealth fallback still forced its own block
    // at its teardown (fallbackInFlight in teardownLiveSession), with the kill
    // switch off too. A fallback refused before its START then left that block
    // up with no tunnel in the two cases #675 M1 fixed for the relay retry: a
    // system start (a HEADLESS start never releases a block, A1-003) and a
    // switch from a live session (a switch keeps a block it finds). Owner: with
    // the kill switch off nothing may force a block that can be left stranded;
    // with it on the block holds with no leak window. Like the relay retry, the
    // fallback forces nothing: with the kill switch on, the kill switch's own
    // block holds it from the blocked probe to the Stealth tunnel.

    /** The Stealth fallback's own /connect to [serverId]: the dial that names the blocked handshake. */
    private fun stealthFallbackDials(serverId: String, times: Int) = coVerify(exactly = times) {
        repository.connectVpn(
            serverId, any(), any(), TransportFallbackReason.HANDSHAKE_TIMEOUT, any(), any(), any(), any(), any(),
        )
    }

    /** The server refuses the Stealth fallback's /connect to [serverId] inside its 200: a terminal REFUSED. */
    private fun stealthFallbackRefusedBy(serverId: String) {
        coEvery {
            repository.connectVpn(
                serverId, any(), any(), TransportFallbackReason.HANDSHAKE_TIMEOUT, any(), any(), any(), any(), any(),
            )
        } returns ApiResult.Success(makeConnectResponse(success = false))
    }

    /** The tunnel came up and the probe found no handshake on plain WireGuard; the fallback's teardown wait runs out. */
    private fun TestScope.probeFindsTransportBlocked() {
        serviceEmits(VpnState.Connecting)
        emitTransportBlocked()
        advanceTimeBy(6_000)
    }

    @Test
    fun `MR-2625 with the kill switch on, the Stealth fallback holds the block by the kill switch to the Stealth tunnel`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeConnectResponse())
        try {
            vpnManager.connect("fra")
            val firstStart = dispatchedActions.indexOf(BirdoVpnService.ACTION_START)
            assertTrue(firstStart >= 0)

            probeFindsTransportBlocked()

            stealthFallbackDials("fra", times = 1)
            // Between the two tunnels: one fail-closed teardown that keeps the
            // kill switch's block; no STOP, no release.
            assertEquals(
                listOf(BirdoVpnService.ACTION_SWITCH_TEARDOWN, BirdoVpnService.ACTION_START),
                dispatchedActions.drop(firstStart + 1),
            )
            // Held by the kill switch the user turned on, not by a force.
            assertTrue(booleanExtras.toString(), teardownExtras(killSwitch = true, forceBlock = false))
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2625 with the kill switch off, the Stealth fallback forces no block`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        keepLastServer()
        coEvery { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeConnectResponse())
        try {
            vpnManager.connect("fra")

            probeFindsTransportBlocked()

            stealthFallbackDials("fra", times = 1)
            assertTrue(booleanExtras.toString(), teardownExtras(killSwitch = false, forceBlock = false))
            assertFalse(booleanExtras.toString(), (BirdoVpnService.EXTRA_FORCE_BLOCK to true) in booleanExtras)
            assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2625 with the kill switch off, a system start whose Stealth fallback is refused leaves nothing blocked`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        keepLastServer("fra", autoPicked = false)
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        stealthFallbackRefusedBy("fra")
        try {
            assertTrue(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
            runCurrent()

            probeFindsTransportBlocked()

            stealthFallbackDials("fra", times = 1)
            assertEquals(FailureKind.REFUSED, (vpnManager.state.value as? VpnState.Error)?.kind)
            // Nothing armed a block the refused system start would have kept
            // (a HEADLESS start never releases one: A1-003).
            assertFalse(booleanExtras.toString(), (BirdoVpnService.EXTRA_FORCE_BLOCK to true) in booleanExtras)
            assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2625 with the kill switch off, a switch from a live Stealth session whose Stealth fallback is refused leaves nothing blocked`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        keepLastServer()
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        coEvery { repository.connectVpn("ber", any()) } returns ApiResult.Success(makeConnectResponse())
        stealthFallbackRefusedBy("ber")
        try {
            vpnManager.connect("fra")
            serverAnswers()
            // A Stealth session is never rebuilt in place: the switch takes the teardown path.
            every { BirdoVpnService.stealthActive } returns true

            vpnManager.connect("ber")
            coVerify(exactly = 1) { repository.connectVpn("ber", any()) }

            probeFindsTransportBlocked()

            stealthFallbackDials("ber", times = 1)
            assertEquals(FailureKind.REFUSED, (vpnManager.state.value as? VpnState.Error)?.kind)
            // A switch keeps a block it finds (A1-003): none may have been forced up for it.
            assertFalse(booleanExtras.toString(), (BirdoVpnService.EXTRA_FORCE_BLOCK to true) in booleanExtras)
            assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2625 with the kill switch off, a Multi-Hop session's Stealth fallback forces no block either`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse())
        try {
            vpnManager.connectMultiHop("de-1", "nl-1")

            probeFindsTransportBlocked()

            coVerify(exactly = 1) {
                repository.connectMultiHop(
                    "de-1", "nl-1", any(), any(), TransportFallbackReason.HANDSHAKE_TIMEOUT, any(), any(), any(), any(), any(),
                )
            }
            assertTrue(booleanExtras.toString(), teardownExtras(killSwitch = false, forceBlock = false))
            assertFalse(booleanExtras.toString(), (BirdoVpnService.EXTRA_FORCE_BLOCK to true) in booleanExtras)
            assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    // Pins: what MR-2625 does not change (they hold before and after it).

    @Test
    fun `MR-2625 the Stealth fallback still re-dials the same server over Stealth, once, after a teardown that gives its peer back`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        keepLastServer()
        coEvery { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeConnectResponse())
        try {
            vpnManager.connect("fra")
            val firstStart = dispatchedActions.indexOf(BirdoVpnService.ACTION_START)
            assertTrue(firstStart >= 0)

            probeFindsTransportBlocked()

            stealthFallbackDials("fra", times = 1)
            coVerify(exactly = 2) { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) }
            coVerify(exactly = 1) { repository.disconnectVpn("key-123") }
            // A teardown and the Stealth tunnel's START: never a STOP that ends the session.
            assertEquals(
                listOf(BirdoVpnService.ACTION_SWITCH_TEARDOWN, BirdoVpnService.ACTION_START),
                dispatchedActions.drop(firstStart + 1),
            )
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2625 with the kill switch on, a system start whose Stealth fallback is refused keeps the block`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer("fra", autoPicked = false)
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        stealthFallbackRefusedBy("fra")
        try {
            assertTrue(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
            runCurrent()
            // The kill switch's block, armed at the fallback's teardown.
            every { BirdoVpnService.killSwitchActive } returns true

            probeFindsTransportBlocked()

            stealthFallbackDials("fra", times = 1)
            assertEquals(FailureKind.REFUSED, (vpnManager.state.value as? VpnState.Error)?.kind)
            // A1-003: a system start keeps the block the user's kill switch holds.
            assertFalse(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2625 with the kill switch on, a connect from idle whose Stealth fallback is refused releases the block it put up`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        stealthFallbackRefusedBy("fra")
        try {
            vpnManager.connect("fra")
            // The kill switch's block, armed at the fallback's teardown.
            every { BirdoVpnService.killSwitchActive } returns true

            probeFindsTransportBlocked()

            stealthFallbackDials("fra", times = 1)
            assertEquals(FailureKind.REFUSED, (vpnManager.state.value as? VpnState.Error)?.kind)
            // A1-003: a dial from an unprotected state takes down the block it put up.
            assertTrue(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2625 a settings reapply on the teardown path still forces its block with the kill switch off`() = runTest {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        every { prefs.killSwitchEnabled } returns false
        connectAndEstablish()
        // A Stealth session is never rebuilt in place: the reapply takes the teardown path.
        every { BirdoVpnService.stealthActive } returns true

        vpnManager.requestSettingsReapply()
        advanceTimeBy(10_000)

        // The reapply's blip is fail-closed whatever the kill switch, and it
        // releases its own block when the rebuild does not come up (reapplySettingsNow).
        assertTrue(booleanExtras.toString(), teardownExtras(killSwitch = false, forceBlock = true))
        quiesce()
    }

    // ── MR-2595 review of #675, L1: the one move is spent on a server chosen ──

    @Test
    fun `MR-2595 the one move is not spent when no list comes, so the next no-answer still gets it`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer("fra", autoPicked = false)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        coEvery { repository.getServers(true) } returnsMany listOf(
            ApiResult.Error("Service unavailable", 503),
            ApiResult.Success(listOf(relay("fra", "DE", "Frankfurt", 10), relay("fra-2", "DE", "Frankfurt", 40))),
        )
        try {
            assertTrue(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
            runCurrent()

            // No list: the original error stands, and the system start heals by re-dialling.
            serverNeverAnswers()
            coVerify(exactly = 0) { repository.connectVpn("fra-2", any()) }
            advanceTimeBy(10_000)
            coVerify(exactly = 2) { repository.connectVpn("fra", any()) }

            // The re-dial gets no answer either: the move is still there for it (iOS: taken only with a choice).
            serverNeverAnswers()

            coVerify(exactly = 2) { repository.getServers(true) }
            coVerify(exactly = 1) { repository.connectVpn("fra-2", any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 offline, a no-answer fetches nothing and moves nothing`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20))
        try {
            vpnManager.quickConnect()
            onlineFlow.value = false

            serverNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            coVerify(exactly = 0) { repository.getServers(true) }
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
            assertEquals(SessionCopy.NO_TUNNEL, (vpnManager.state.value as? VpnState.Error)?.message)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 behind a sign-in page a no-answer spends nothing, and the re-dial once through gets the retry`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer("fra", autoPicked = false)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("fra-2", "DE", "Frankfurt", 40))
        try {
            assertTrue(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
            runCurrent()
            captiveFlow.value = true

            serverNeverAnswers()

            coVerify(exactly = 0) { repository.getServers(true) }
            assertTrue(vpnManager.state.value.toString(), vpnManager.state.value is VpnState.Reconnecting)

            // Signed in to the Wi-Fi: the system start re-dials, and its no-answer gets the one retry.
            captiveFlow.value = false
            advanceTimeBy(10_000)
            serverNeverAnswers()

            coVerify(exactly = 1) { repository.getServers(true) }
            coVerify(exactly = 1) { repository.connectVpn("fra-2", any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a fresh list that answers with an error means no retry, and the original error stands`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        coEvery { repository.getServers(false) } returns
            ApiResult.Success(listOf(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20)))
        coEvery { repository.getServers(true) } returns ApiResult.Error("Service unavailable", 503)
        try {
            vpnManager.quickConnect()

            serverNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            coVerify(exactly = 1) { repository.getServers(true) }
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
            val error = vpnManager.state.value as? VpnState.Error
            assertEquals(SessionCopy.NO_TUNNEL, error?.message)
            assertEquals(FailureKind.NEVER_ESTABLISHED, error?.kind)
        } finally {
            quiesce()
        }
    }

    // ── MR-2595 review of #675, L4: a cancelled retry is not counted ──────

    @Test
    fun `MR-2595 a retry a Disconnect cancels during its dial is neither counted nor saved`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        val logs = mutableListOf<String>()
        mockkStatic(android.util.Log::class)
        every { android.util.Log.i(any(), any()) } answers { logs += secondArg<String>(); 0 }
        keepLastServer()
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        // The first retry's /connect is still out when the user disconnects.
        val held = CompletableDeferred<ApiResult<ConnectResponse>>()
        var stoCalls = 0
        coEvery { repository.connectVpn("sto", any()) } coAnswers {
            if (stoCalls++ == 0) held.await() else ApiResult.Success(makeConnectResponse())
        }
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20))
        val landed = recordLandings()
        try {
            vpnManager.quickConnect()
            serverNeverAnswers()
            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
            assertEquals(SessionCopy.RELAY_RETRY_ANYWHERE, vpnManager.relayRetryNotice.value)

            vpnManager.disconnect()
            assertNull(vpnManager.relayRetryNotice.value)

            // A new connect, whose retry connects.
            vpnManager.quickConnect()
            serverNeverAnswers()
            serverAnswers()

            assertEquals(
                listOf("[RelayRetry] the retry after no handshake connected (this run: 1 attempted, 1 connected)"),
                logs.filter { it.startsWith("[RelayRetry] the retry") },
            )
            assertEquals(listOf("sto" to SelectionOrigin.AUTOMATIC), landed.map { it.server.id to it.origin })
        } finally {
            held.complete(ApiResult.Error("late"))
            quiesce()
        }
    }

    // ── MR-2595 review of #675, L3: the counts of the retry ───────────────

    @Test
    fun `MR-2595 the retry's counts also reach the trail, never a server`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        // The trail is a debug build's log line; release builds strip it.
        val trails = recordPublishedErrors()
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        val home = relay("id-marker-home", "QX", "Homecityx", 10)
            .copy(name = "Name-marker-home", country = "Countrymarkerx", hostname = "host-marker-home", ipAddress = "198.51.100.7")
        val next = relay("id-marker-next", "QX", "Nextcityx", 70)
            .copy(name = "Name-marker-next", country = "Countrymarkerx", hostname = "host-marker-next", ipAddress = "198.51.100.8")
        listed(home, next)
        try {
            vpnManager.connect(home.id)
            serverNeverAnswers()
            serverAnswers()

            assertEquals(
                listOf(
                    "[RelayRetry] no handshake: automatic retry 1 of 1 on another server (user pick, same-country)",
                    "[RelayRetry] the retry after no handshake connected (this run: 1 attempted, 1 connected)",
                ),
                trails.filter { it.startsWith("[RelayRetry]") },
            )
            for (line in trails) {
                for (s in listOf(home, next)) {
                    for (field in listOf(s.id, s.name, s.city, s.country, s.countryCode, s.hostname, s.ipAddress)) {
                        assertFalse("$line names $field", line.lowercase().contains(field.lowercase()))
                    }
                }
            }
        } finally {
            quiesce()
        }
    }

    // ── MR-2595 review of #675: the cases its tests did not reach ─────────

    @Test
    fun `MR-2595 a #652 move whose relay never answers is not retried again`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(
            relay("nyc", "US", "New York", 10),
            relay("lax", "US", "Los Angeles", 20),
            relay("chi", "US", "Chicago", 30),
        )
        try {
            vpnManager.connect("nyc")
            // The session is up, then its server goes offline: #652 moves it once.
            upThenServerGoesOffline()
            coVerify(exactly = 1) { repository.connectVpn("lax", any()) }

            // The move's relay never answers: the one move is spent, and the session was up.
            serverNeverAnswers()
            advanceTimeBy(5 * 60_000L)

            coVerify(exactly = 0) { repository.connectVpn("chi", any()) }
            coVerify(exactly = 1) { repository.getServers(true) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a retry that landed gives the move back for a server that later goes offline`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        val first = listOf(
            relay("fra", "DE", "Frankfurt", 10),
            relay("sto", "SE", "Stockholm", 20),
            relay("ams", "NL", "Amsterdam", 30),
        )
        val later = listOf(
            relay("fra", "DE", "Frankfurt", 10, isOnline = false),
            relay("sto", "SE", "Stockholm", 20),
            relay("ams", "NL", "Amsterdam", 30),
        )
        serversAre(first, first, later)
        try {
            vpnManager.quickConnect()
            serverNeverAnswers()
            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }

            // The retry lands; later its server goes offline: #652 moves it, once.
            upThenServerGoesOffline()

            coVerify(exactly = 1) { repository.connectVpn("ams", any()) }
            assertTrue("still the client's pick", lastAutoPicked)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a system start whose retry fails re-dials its own server, never another`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer("fra", autoPicked = false)
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(
            relay("fra", "DE", "Frankfurt", 10),
            relay("fra-2", "DE", "Frankfurt", 20),
            relay("ber", "DE", "Berlin", 30),
        )
        try {
            assertTrue(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
            runCurrent()

            serverNeverAnswers()
            coVerify(exactly = 1) { repository.connectVpn("fra-2", any()) }
            // The retry gets no answer either: the supervisor heals, on the server it started with.
            serverNeverAnswers()
            advanceTimeBy(10_000)
            coVerify(exactly = 2) { repository.connectVpn("fra", any()) }
            serverNeverAnswers()
            advanceTimeBy(30_000)

            coVerify(exactly = 1) { repository.connectVpn("fra-2", any()) }
            coVerify(exactly = 0) { repository.connectVpn("ber", any()) }
            coVerify(exactly = 1) { repository.getServers(true) }
            assertEquals("fra", lastServer)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a user's pick deleted meanwhile is retried inside the country its cached entry gave`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        every { repository.lastKnownServer("fra") } returns relay("fra", "DE", "Frankfurt", 10)
        // Frankfurt is gone from the fresh list.
        listed(relay("ber", "DE", "Berlin", 50), relay("ams", "NL", "Amsterdam", 0))
        try {
            vpnManager.connect("fra")

            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("ber", any()) }
            coVerify(exactly = 0) { repository.connectVpn("ams", any()) }
            // Where it was is read before the refresh replaces the cache.
            coVerifyOrder {
                repository.lastKnownServer("fra")
                repository.getServers(true)
            }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a newer dial during the retry ends it, and lands as its own`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        coEvery { repository.connectVpn("ams", any()) } returns ApiResult.Success(makeConnectResponse())
        val held = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery { repository.connectVpn("sto", any()) } coAnswers { held.await() }
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20), relay("ams", "NL", "Amsterdam", 30))
        val landed = recordLandings()
        try {
            vpnManager.quickConnect()
            serverNeverAnswers()
            assertNotNull(vpnManager.relayRetryNotice.value)

            // The user taps Amsterdam while the retry's /connect is out.
            vpnManager.connect("ams")
            assertNull(vpnManager.relayRetryNotice.value)
            serverAnswers()

            assertTrue("the retry never lands", landed.isEmpty())
            assertEquals("ams", lastServer)
            assertFalse("Amsterdam is the user's", lastAutoPicked)
        } finally {
            held.complete(ApiResult.Error("late"))
            quiesce()
        }
    }

    @Test
    fun `MR-2595 a sign-out or an account deletion during the retry ends it`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        val held = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery { repository.connectVpn("sto", any()) } coAnswers { held.await() }
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20))
        val landed = recordLandings()
        try {
            vpnManager.quickConnect()
            serverNeverAnswers()
            assertNotNull(vpnManager.relayRetryNotice.value)
            vpnManager.disconnectForSignOut()
            assertNull(vpnManager.relayRetryNotice.value)

            vpnManager.quickConnect()
            serverNeverAnswers()
            assertNotNull(vpnManager.relayRetryNotice.value)
            vpnManager.onAccountDeleted()
            assertNull(vpnManager.relayRetryNotice.value)

            // Whatever answers late, nothing lands and nothing is saved.
            held.complete(ApiResult.Success(makeConnectResponse()))
            advanceTimeBy(70_000)
            assertTrue(landed.isEmpty())
            assertEquals("fra", lastServer)
        } finally {
            if (!held.isCompleted) held.complete(ApiResult.Error("late"))
            quiesce()
        }
    }

    @Test
    fun `MR-2595 the retry is one attempt, with no Stealth fallback of its own`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20))
        try {
            vpnManager.quickConnect()
            serverNeverAnswers()
            coVerify(exactly = 1) { repository.connectVpn("sto", any(), any(), any(), any(), any(), any(), any(), any()) }

            // The retry's own direct attempt is blocked too.
            emitTransportBlocked()
            advanceTimeBy(70_000)

            coVerify(exactly = 0) {
                repository.connectVpn(
                    any(), any(), any(), TransportFallbackReason.HANDSHAKE_TIMEOUT, any(), any(), any(), any(), any(),
                )
            }
            coVerify(exactly = 2) { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 the retry's own refusal ends the connect in its own words`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn("fra", any()) } returns ApiResult.Success(makeConnectResponse())
        coEvery { repository.connectVpn("sto", any()) } returns ApiResult.Error("Too many requests", 429)
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20), relay("ams", "NL", "Amsterdam", 30))
        try {
            vpnManager.quickConnect()

            serverNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
            coVerify(exactly = 0) { repository.connectVpn("ams", any()) }
            assertEquals(SessionCopy.RATE_LIMITED, (vpnManager.state.value as? VpnState.Error)?.message)
            assertEquals("fra", lastServer)
            assertNull(vpnManager.relayRetryNotice.value)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 the retry's log lines say counts, never a server`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        val logs = mutableListOf<String>()
        mockkStatic(android.util.Log::class)
        every { android.util.Log.i(any(), any()) } answers { logs += secondArg<String>(); 0 }
        every { android.util.Log.w(any(), any<String>()) } answers { logs += secondArg<String>(); 0 }
        every { android.util.Log.d(any(), any()) } answers { logs += secondArg<String>(); 0 }
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        val home = relay("id-marker-home", "QX", "Homecityx", 10)
            .copy(name = "Name-marker-home", country = "Countrymarkerx", hostname = "host-marker-home", ipAddress = "198.51.100.7")
        val next = relay("id-marker-next", "QX", "Nextcityx", 70)
            .copy(name = "Name-marker-next", country = "Countrymarkerx", hostname = "host-marker-next", ipAddress = "198.51.100.8")
        listed(home, next)
        try {
            vpnManager.connect(home.id)
            serverNeverAnswers()
            serverAnswers()

            assertEquals(
                listOf(
                    "[RelayRetry] no handshake: automatic retry 1 of 1 on another server (user pick, same-country)",
                    "[RelayRetry] the retry after no handshake connected (this run: 1 attempted, 1 connected)",
                ),
                logs.filter { it.startsWith("[RelayRetry]") },
            )
            for (line in logs) {
                for (s in listOf(home, next)) {
                    for (field in listOf(s.id, s.name, s.city, s.country, s.countryCode, s.hostname, s.ipAddress)) {
                        assertFalse("$line names $field", line.lowercase().contains(field.lowercase()))
                    }
                }
            }
        } finally {
            quiesce()
        }
    }

    // ── MR-2595 review of #675, N2: the retry never attests ───────────────

    /** Every verdict AttestationPolicy gives a dial, in order (A1-033). */
    private fun recordAttestationVerdicts(): MutableList<Boolean> {
        val verdicts = mutableListOf<Boolean>()
        mockkObject(AttestationPolicy)
        every { AttestationPolicy.mayAttest(any(), any(), any()) } answers { callOriginal().also { verdicts += it } }
        return verdicts
    }

    @Test
    fun `MR-2595 the retry's dial never asks for Play Integrity attestation`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("fra", "DE", "Frankfurt", 10), relay("sto", "SE", "Stockholm", 20))
        val attest = recordAttestationVerdicts()
        try {
            // A connect from idle with no block up: the user's own dial may attest.
            vpnManager.quickConnect()

            serverNeverAnswers()

            coVerify(exactly = 1) { repository.connectVpn("sto", any()) }
            // The retry is the app's own dial, from Connecting with no block up:
            // only its being automatic keeps attestation out, and it must.
            assertEquals(listOf(true, false), attest)
            verify { AttestationPolicy.mayAttest(priorWasLive = false, blockActive = false, automatic = true) }
        } finally {
            quiesce()
        }
    }

    // ── MR-2595 L2 (owner 2026-12-02, "Retry once, same country") ─────────
    //
    // A live in-place switch (A1-034) whose NEW server never answered its
    // first handshake after the swap failed closed and stopped there
    // (SessionCopy.switchFailedClosed): Android cannot swap the previous
    // session back. Desktop's switch retried. Now it gets the ONE retry of a
    // connect that never came up, on the same path and under its rules,
    // inside the country of the server the user switched TO, never abroad.
    // With nothing there, the switch's own no-answer stands, as before.

    /** Up on [from], the user's pick; then the user switches to [to], in place on the live tunnel. */
    private suspend fun TestScope.switchInPlace(
        from: String,
        to: String,
    ): kotlinx.coroutines.Deferred<ApiResult<ConnectResponse>> {
        vpnManager.connect(from)
        serverAnswers()
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))
        val switch = async { vpnManager.connect(to) }
        runCurrent()
        assertTrue("the switch is made in place", BirdoVpnService.ACTION_LIVE_REBUILD in dispatchedActions)
        return switch
    }

    /**
     * The switch's new server never answers after the swap: the service fails
     * closed (with the kill switch on, the block first), publishes its Error
     * marked unanswered, and only then answers the rebuild, both on its one
     * executor thread. Then the time a retry's teardown waits runs out.
     */
    private fun TestScope.switchedServerNeverAnswers(killSwitch: Boolean = true, rebuild: Long = 1L) {
        serviceEmits(VpnState.Connecting)
        serviceEmits(
            VpnState.Error(SessionCopy.switchFailedClosed(killSwitch), FailureKind.NEVER_ESTABLISHED, unanswered = true),
        )
        BirdoVpnService.completeLiveRebuild(rebuild, LiveRebuildPolicy.Event.FAILED_AFTER_SWAP)
        advanceTimeBy(6_000)
    }

    /** Every Error this class publishes, from now on. */
    private fun TestScope.recordErrors(): MutableList<VpnState.Error> {
        val errors = mutableListOf<VpnState.Error>()
        backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
            vpnManager.state.collect { if (it is VpnState.Error) errors += it }
        }
        return errors
    }

    /** Whether the one move ([RelayRetryBudget], shared with #652) is spent: private, read for this check only. */
    private fun relayRetrySpent(): Boolean {
        val field = VpnManager::class.java.getDeclaredField("relayRetryBudget").apply { isAccessible = true }
        return (field.get(vpnManager) as RelayRetryBudget).spent
    }

    /** A SWITCH_TEARDOWN's own extras: the only intent that puts EXTRA_FORCE_BLOCK, right after EXTRA_KILL_SWITCH. */
    private fun teardownExtras(killSwitch: Boolean, forceBlock: Boolean): Boolean =
        java.util.Collections.indexOfSubList(
            booleanExtras,
            listOf(BirdoVpnService.EXTRA_KILL_SWITCH to killSwitch, BirdoVpnService.EXTRA_FORCE_BLOCK to forceBlock),
        ) >= 0

    @Test
    fun `MR-2595 L2 a live switch whose new server never answers is retried once, inside that server's country`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(
            relay("lon", "GB", "London", 0),
            relay("nyc", "US", "New York", 10),
            relay("yyz", "CA", "Toronto", 0),
            relay("lax", "US", "Los Angeles", 70),
        )
        val errors = recordErrors()
        val landed = recordLandings()
        val attest = recordAttestationVerdicts()
        try {
            val switch = switchInPlace(from = "lon", to = "nyc")

            switchedServerNeverAnswers()

            // From a fresh list, in the country of the server switched to:
            // never the less loaded server next door, never back to London.
            coVerify(exactly = 1) { repository.getServers(true) }
            coVerify(exactly = 1) { repository.connectVpn("lax", any()) }
            coVerify(exactly = 0) { repository.connectVpn("yyz", any()) }
            assertEquals(SessionCopy.RELAY_RETRY_SAME_COUNTRY, vpnManager.relayRetryNotice.value)
            assertTrue(vpnManager.state.value.toString(), vpnManager.state.value.isConnectingPhase)
            // No surface heard the switch failed while its retry decided.
            assertEquals(emptyList<VpnState.Error>(), errors)
            // London's dial may attest; the retry's never does (N2).
            assertEquals(listOf(true, false), attest)

            serverAnswers()

            assertTrue(switch.await() is ApiResult.Success)
            assertEquals(VpnState.Connected, vpnManager.state.value)
            assertEquals(listOf("lax" to SelectionOrigin.USER), landed.map { it.server.id to it.origin })
            // Saved only now that it answered, as the user's pick.
            assertEquals("lax", lastServer)
            assertFalse(lastAutoPicked)
            assertNull(vpnManager.relayRetryNotice.value)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 L2 a live switch with nothing else in that country keeps its own no-answer, never abroad`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(
            relay("lon", "GB", "London", 0),
            relay("fra", "DE", "Frankfurt", 10),
            relay("ams", "NL", "Amsterdam", 0),
            relayOutOfPlan("ber", "DE", "Berlin"),
            relay("muc", "DE", "Munich", 0, isOnline = false),
        )
        val errors = recordErrors()
        try {
            val switch = switchInPlace(from = "lon", to = "fra")
            // The service armed the block before its verdict.
            every { BirdoVpnService.killSwitchActive } returns true

            switchedServerNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            // It looked, in a fresh list, and found nothing in Germany this plan may use.
            coVerify(exactly = 1) { repository.getServers(true) }
            // London's connect, before the switch, and nothing since.
            coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
            // The switch's own no-answer, as before: published once, spending
            // nothing more; the block held; nothing torn down for a retry.
            assertEquals(SessionCopy.switchFailedClosed(true), (switch.await() as? ApiResult.Error)?.message)
            assertEquals(listOf(SessionCopy.switchFailedClosed(true)), errors.map { it.message })
            assertFalse("the error the user sees spends nothing more", errors.single().unanswered)
            assertEquals(FailureKind.NEVER_ESTABLISHED, errors.single().kind)
            assertNull(vpnManager.relayRetryNotice.value)
            verify { prefs.sessionShouldBeUp = false }
            assertFalse(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
            assertFalse(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 L2 a switch's retry that gets no answer either ends the switch, with no second retry`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(
            relay("lon", "GB", "London", 0),
            relay("nyc", "US", "New York", 10),
            relay("lax", "US", "Los Angeles", 20),
            relay("chi", "US", "Chicago", 30),
        )
        try {
            switchInPlace(from = "lon", to = "nyc")
            every { BirdoVpnService.killSwitchActive } returns true
            switchedServerNeverAnswers()
            coVerify(exactly = 1) { repository.connectVpn("lax", any()) }

            // The retry's own setup gets no answer either.
            serverNeverAnswers()
            advanceTimeBy(30 * 60_000L)

            coVerify(exactly = 1) { repository.connectVpn("lax", any()) }
            coVerify(exactly = 0) { repository.connectVpn("chi", any()) }
            coVerify(exactly = 1) { repository.getServers(true) }
            assertEquals(SessionCopy.NO_TUNNEL, (vpnManager.state.value as? VpnState.Error)?.message)
            verify { prefs.sessionShouldBeUp = false }
            // A switch away from a protected session keeps the block (A1-003).
            assertFalse(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
            assertNull(vpnManager.relayRetryNotice.value)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 L2 with the kill switch on, the block is held from the switch's no-answer to the next tunnel`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("lon", "GB", "London", 0), relay("nyc", "US", "New York", 10), relay("lax", "US", "Los Angeles", 20))
        try {
            switchInPlace(from = "lon", to = "nyc")
            val rebuildAt = dispatchedActions.indexOf(BirdoVpnService.ACTION_LIVE_REBUILD)
            // The service armed the block before it published the no-answer.
            every { BirdoVpnService.killSwitchActive } returns true

            switchedServerNeverAnswers(killSwitch = true)

            // Between the two tunnels: one fail-closed teardown that keeps the
            // kill switch's block; no STOP, no release.
            assertEquals(
                listOf(BirdoVpnService.ACTION_SWITCH_TEARDOWN, BirdoVpnService.ACTION_START),
                dispatchedActions.drop(rebuildAt + 1),
            )
            assertTrue(booleanExtras.toString(), teardownExtras(killSwitch = true, forceBlock = false))
            // Both keys the switch held are given back before the next is asked for.
            coVerifyOrder {
                repository.disconnectVpn("key-456")
                repository.disconnectVpn("key-123")
                repository.connectVpn("lax", any())
            }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 L2 with the kill switch off, a switch's retry forces no block`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns false
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        listed(relay("lon", "GB", "London", 0), relay("nyc", "US", "New York", 10), relay("lax", "US", "Los Angeles", 20))
        try {
            switchInPlace(from = "lon", to = "nyc")

            // The service took the tunnel down for the user's fail-open choice.
            switchedServerNeverAnswers(killSwitch = false)

            coVerify(exactly = 1) { repository.connectVpn("lax", any()) }
            assertTrue(booleanExtras.toString(), teardownExtras(killSwitch = false, forceBlock = false))
            assertFalse(booleanExtras.toString(), (BirdoVpnService.EXTRA_FORCE_BLOCK to true) in booleanExtras)
            assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 L2 a newer dial during a switch's retry ends it, and lands as its own`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        val held = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery { repository.connectVpn("lax", any()) } coAnswers { held.await() }
        listed(
            relay("lon", "GB", "London", 0),
            relay("nyc", "US", "New York", 10),
            relay("lax", "US", "Los Angeles", 20),
            relay("ams", "NL", "Amsterdam", 30),
        )
        val landed = recordLandings()
        try {
            val switch = switchInPlace(from = "lon", to = "nyc")
            switchedServerNeverAnswers()
            assertNotNull(vpnManager.relayRetryNotice.value)

            // The user taps Amsterdam while the retry's /connect is out.
            vpnManager.connect("ams")
            assertNull(vpnManager.relayRetryNotice.value)
            serverAnswers()

            assertEquals(VpnManager.SUPERSEDED, (switch.await() as? ApiResult.Error)?.message)
            assertTrue("the retry never lands", landed.isEmpty())
            assertEquals("ams", lastServer)
            assertFalse("Amsterdam is the user's", lastAutoPicked)
        } finally {
            held.complete(ApiResult.Error("late"))
            quiesce()
        }
    }

    @Test
    fun `MR-2595 L2 a sign-out or an account deletion during a switch's retry ends it`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        val held = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery { repository.connectVpn("lax", any()) } coAnswers { held.await() }
        listed(relay("lon", "GB", "London", 0), relay("nyc", "US", "New York", 10), relay("lax", "US", "Los Angeles", 20))
        val landed = recordLandings()
        try {
            switchInPlace(from = "lon", to = "nyc")
            switchedServerNeverAnswers()
            assertNotNull(vpnManager.relayRetryNotice.value)
            vpnManager.disconnectForSignOut()
            assertNull(vpnManager.relayRetryNotice.value)

            switchInPlace(from = "lon", to = "nyc")
            switchedServerNeverAnswers(rebuild = 2L)
            assertNotNull(vpnManager.relayRetryNotice.value)
            vpnManager.onAccountDeleted()
            assertNull(vpnManager.relayRetryNotice.value)

            // Whatever answers late, nothing lands and nothing is saved.
            held.complete(ApiResult.Success(makeConnectResponse()))
            advanceTimeBy(70_000)
            assertTrue(landed.isEmpty())
            assertEquals("lon", lastServer)
        } finally {
            if (!held.isCompleted) held.complete(ApiResult.Error("late"))
            quiesce()
        }
    }

    @Test
    fun `MR-2595 L2 a switch's retry takes the one move only once it has a server`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        coEvery { repository.getServers(true) } returnsMany listOf(
            ApiResult.Error("Service unavailable", 503),
            ApiResult.Success(
                listOf(relay("lon", "GB", "London", 0), relay("fra", "DE", "Frankfurt", 10), relay("ams", "NL", "Amsterdam", 0)),
            ),
        )
        try {
            // No list: no server is chosen, so the move is not taken, and the switch's own no-answer stands.
            switchInPlace(from = "lon", to = "fra")
            switchedServerNeverAnswers()
            coVerify(exactly = 1) { repository.getServers(true) }
            assertFalse("no server chosen, so the move is not taken", relayRetrySpent())
            assertEquals(SessionCopy.switchFailedClosed(true), (vpnManager.state.value as? VpnState.Error)?.message)

            // A list with nothing in the country this plan may use: not taken either.
            switchInPlace(from = "lon", to = "fra")
            switchedServerNeverAnswers(rebuild = 2L)
            coVerify(exactly = 2) { repository.getServers(true) }
            assertFalse("no server chosen, so the move is not taken", relayRetrySpent())
            coVerify(exactly = 0) { repository.connectVpn("ams", any()) }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2595 L2 a switch's retry that landed gives the move back for a server that later goes offline`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        keepLastServer()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        val first = listOf(
            relay("lon", "GB", "London", 0),
            relay("nyc", "US", "New York", 10),
            relay("lax", "US", "Los Angeles", 20),
            relay("chi", "US", "Chicago", 30),
        )
        val later = listOf(
            relay("lon", "GB", "London", 0),
            relay("nyc", "US", "New York", 10, isOnline = false),
            relay("lax", "US", "Los Angeles", 20, isOnline = false),
            relay("chi", "US", "Chicago", 30),
        )
        serversAre(first, later)
        try {
            switchInPlace(from = "lon", to = "nyc")
            switchedServerNeverAnswers()
            coVerify(exactly = 1) { repository.connectVpn("lax", any()) }

            // The retry lands (the one move shared with #652 comes back);
            // later its server goes offline: #652 moves it, once, in the country.
            upThenServerGoesOffline()

            coVerify(exactly = 1) { repository.connectVpn("chi", any()) }
            assertFalse("still the user's pick", lastAutoPicked)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `not_found is a reap after a long silence and a revoke while beats were flowing`() = runTest {
        var now = 0L
        vpnManager.elapsedRealtime = { now }
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        runCurrent()
        beatsAnswer(valid = false, reason = "not_found")

        now = 60_000L
        advanceTimeBy(61_000)
        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        assertEquals(FailureKind.REVOKED.name, stringExtras[BirdoVpnService.EXTRA_STOP_KIND])
    }

    @Test
    fun `a reply for a key this device already left is ignored`() = runTest {
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        runCurrent()
        val gate = CompletableDeferred<ApiResult<app.birdo.vpn.data.model.HeartbeatResponse>>()
        coEvery { repository.sendHeartbeat(any()) } coAnswers { gate.await() }
        advanceTimeBy(61_000)

        // The user disconnects while that beat is in flight; the DELETE wins,
        // and the server answers the beat for the key it just removed.
        vpnManager.disconnect()
        gate.complete(
            ApiResult.Success(app.birdo.vpn.data.model.HeartbeatResponse(valid = false, reason = "revoked")),
        )
        runCurrent()

        // REVIEW-AND-013: no revoke teardown over the user's own Disconnect.
        assertEquals(null, stringExtras[BirdoVpnService.EXTRA_STOP_REASON])
    }

    // ── REVIEW-AND2-001: the server's reason, heard around a dead tunnel ──

    private fun probeAnswers(reply: ApiResult<app.birdo.vpn.data.model.HeartbeatResponse>) {
        coEvery { repository.sendHeartbeat(any(), true) } returns reply
    }

    private fun probeSays(valid: Boolean, reason: String?, serverOnline: Boolean = valid, quota: Boolean = false) =
        probeAnswers(
            ApiResult.Success(
                app.birdo.vpn.data.model.HeartbeatResponse(
                    valid = valid,
                    serverOnline = serverOnline,
                    reason = reason,
                    quotaExceeded = quota,
                ),
            ),
        )

    private fun tunnelDies() =
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))

    /**
     * A1-004's ping-pong, back since D-6. Two devices on a one-device plan:
     * B connects, the server evicts A's key — taking A's peer off the node
     * BEFORE it can tell A — and A's tunnel goes quiet. A's re-dial would evict
     * B, whose own dead tunnel would evict A, forever. Asked around the tunnel,
     * the server says "evicted", and A stops.
     */
    @Test
    fun `an evicted key's dead tunnel stops there instead of re-dialling into the other device`() = runTest {
        connectAndEstablish()
        every { BirdoVpnService.killSwitchActive } returns true
        // Live beats ride the tunnel; none has gone around it.
        coVerify(exactly = 0) { repository.sendHeartbeat(any(), true) }
        probeSays(valid = false, reason = "evicted", serverOnline = false)

        tunnelDies()
        advanceTimeBy(10_000)

        coVerify(exactly = 1) { repository.sendHeartbeat("key-123", true) }
        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        assertEquals(SessionCopy.EVICTED, stringExtras[BirdoVpnService.EXTRA_STOP_REASON])
        assertEquals(FailureKind.EVICTED.name, stringExtras[BirdoVpnService.EXTRA_STOP_KIND])
        verify { prefs.sessionShouldBeUp = false }
        serviceEmits(VpnState.Error(SessionCopy.EVICTED, FailureKind.EVICTED))
        advanceTimeBy(30 * 60_000L)
        // B keeps the slot: A never dialled again.
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
    }

    @Test
    fun `a remote Disconnect is not undone by the re-dial, on today's backend too`() = runTest {
        connectAndEstablish()
        // birdo-web main before WEB-HB: no reason, just a key that is gone
        // while beats were flowing — the live path's inference, a revoke.
        probeSays(valid = false, reason = null, serverOnline = false)

        tunnelDies()
        advanceTimeBy(10_000)

        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        assertEquals(FailureKind.REVOKED.name, stringExtras[BirdoVpnService.EXTRA_STOP_KIND])
        serviceEmits(VpnState.Error(SessionCopy.REVOKED, FailureKind.REVOKED))
        advanceTimeBy(30 * 60_000L)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
    }

    @Test
    fun `the Free allowance's end is heard around the dead tunnel and releases the block`() = runTest {
        connectAndEstablish()
        every { BirdoVpnService.killSwitchActive } returns true
        probeSays(valid = false, reason = "quota_exceeded", serverOnline = true, quota = true)

        tunnelDies()
        advanceTimeBy(10_000)

        // A full STOP (it releases the block), as a plan decision: View plans.
        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        assertEquals(FailureKind.QUOTA_EXCEEDED.name, stringExtras[BirdoVpnService.EXTRA_STOP_KIND])
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
    }

    /**
     * The second line of defence: the probe's answer was lost too, so the
     * re-dial meets the connect gate's quota refusal. It used to be a generic
     * REFUSED that kept an established session's block: a Free user fully
     * blocked behind "can't connect", with no View plans.
     */
    @Test
    fun `a re-dial refused for the Free allowance ends as QUOTA_EXCEEDED and releases the block`() = runTest {
        connectAndEstablish()
        every { BirdoVpnService.killSwitchActive } returns true
        probeAnswers(ApiResult.Error("Couldn't reach BirdoVPN.", 0))
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(
            ConnectResponse(success = false, quotaExceeded = true, message = "You've used your free data for this month."),
        )

        tunnelDies()
        advanceTimeBy(30 * 60_000L)

        val error = vpnManager.state.value as VpnState.Error
        assertEquals(FailureKind.QUOTA_EXCEEDED, error.kind)
        assertEquals("You've used your free data for this month.", error.message)
        assertTrue(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        verify { prefs.sessionShouldBeUp = false }
        // One re-dial, never another.
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
    }

    /** MR-2221: the 454-character sentence, as the server writes it (past the usual 200-character limit). */
    private val restrictedText = "New free-plan connections on this account are paused until the time below. " +
        "Devices on it kept taking the connection from each other. If this wasn't you, set or change your password. " +
        "If this is a mistake, ask for a review on the Devices page, and we will look at it as soon as we can. " +
        "Connections you already have stay up until you disconnect them yourself, and nothing else changes."

    private fun restrictedRefusal(until: String) = ApiResult.Success(
        ConnectResponse(
            success = false,
            refusalReason = "account_restricted",
            message = restrictedText,
            accountRestriction = app.birdo.vpn.data.model.AccountRestriction(until, "/dashboard/devices"),
        ),
    )

    @Test
    fun `a restricted account is told why, with the end, and a manual connect still reaches the server`() = runTest {
        every { context.getString(R.string.error_account_restricted_until, *anyVararg()) } returns
            "New connections resume tomorrow."
        val until = java.time.Instant.now().plusSeconds(3_600).toString()
        coEvery { repository.connectVpn(any(), any()) } returns restrictedRefusal(until)

        vpnManager.connect("srv-1")
        advanceUntilIdle()

        val error = vpnManager.state.value as VpnState.Error
        assertEquals(FailureKind.ACCOUNT_RESTRICTED, error.kind)
        assertTrue(error.message, error.message.startsWith(restrictedText))
        assertTrue(error.message, error.message.endsWith("New connections resume tomorrow."))
        assertEquals("/dashboard/devices", vpnManager.accountRestriction.value?.appealPath)

        // The pause may have ended on the website, or the user may have changed
        // account or plan: a tap is always sent, and the server answers afresh.
        vpnManager.connect("srv-1")
        advanceUntilIdle()
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
    }

    @Test
    fun `a restricted refusal with no usable message says what it is, never blames the server config`() = runTest {
        every { context.getString(R.string.error_account_restricted) } returns
            app.birdo.vpn.testing.StringsXml.text("error_account_restricted")
        for (message in listOf(null, "<html>blocked</html>")) {
            coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(
                ConnectResponse(success = false, refusalReason = "account_restricted", message = message),
            )
            vpnManager.connect("srv-1")
            advanceUntilIdle()
            val error = vpnManager.state.value as VpnState.Error
            assertEquals(FailureKind.ACCOUNT_RESTRICTED, error.kind)
            assertEquals(app.birdo.vpn.testing.StringsXml.text("error_account_restricted"), error.message)
        }
    }

    @Test
    fun `a re-dial refused as account_restricted releases the kill switch block and never re-dials`() = runTest {
        every { context.getString(R.string.error_account_restricted_until, *anyVararg()) } returns "x"
        connectAndEstablish()
        every { BirdoVpnService.killSwitchActive } returns true
        probeAnswers(ApiResult.Error("Couldn't reach BirdoVPN.", 0))
        coEvery { repository.connectVpn(any(), any()) } returns
            restrictedRefusal(java.time.Instant.now().plusSeconds(3_600).toString())

        tunnelDies()
        advanceTimeBy(30 * 60_000L)

        assertEquals(FailureKind.ACCOUNT_RESTRICTED, (vpnManager.state.value as VpnState.Error).kind)
        assertTrue(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        verify { prefs.sessionShouldBeUp = false }
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
    }

    /** A refused connect that leaves the restriction notice set, as Home reads it. */
    private suspend fun TestScope.refusedAsRestricted() {
        every { context.getString(R.string.error_account_restricted_until, *anyVararg()) } returns "x"
        coEvery { repository.connectVpn(any(), any()) } returns
            restrictedRefusal(java.time.Instant.now().plusSeconds(3_600).toString())
        vpnManager.connect("srv-1")
        advanceUntilIdle()
        assertEquals(FailureKind.ACCOUNT_RESTRICTED, (vpnManager.state.value as VpnState.Error).kind)
        assertEquals("/dashboard/devices", vpnManager.accountRestriction.value?.appealPath)
    }

    /**
     * MR-2380: the notice names one account's restriction and its review
     * link. A sign-out clears it with the session's other notices, so the next
     * account signed in on this device does not inherit it.
     */
    @Test
    fun `sign-out clears the account-restriction notice`() = runTest {
        refusedAsRestricted()

        vpnManager.disconnectForSignOut()
        runCurrent()

        assertNull(vpnManager.accountRestriction.value)
    }

    /** MR-2380: an account deletion clears it too. */
    @Test
    fun `an account deletion clears the account-restriction notice`() = runTest {
        refusedAsRestricted()

        vpnManager.onAccountDeleted()
        runCurrent()

        assertNull(vpnManager.accountRestriction.value)
    }

    /**
     * MR-2380 (review, L1): the account ends while its restricted /connect is
     * still in flight. The refusal then belongs to a superseded dial, and must
     * not put the old account's restriction (and review link) back.
     */
    private suspend fun TestScope.restrictedRefusalLandsAfter(accountEnds: suspend () -> Unit) {
        every { context.getString(R.string.error_account_restricted_until, *anyVararg()) } returns "x"
        val gate = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery { repository.connectVpn(any(), any()) } coAnswers { gate.await() }
        launch { vpnManager.connect("srv-1") }
        runCurrent()

        accountEnds()
        gate.complete(restrictedRefusal(java.time.Instant.now().plusSeconds(3_600).toString()))
        runCurrent()

        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        assertNull(vpnManager.accountRestriction.value)
    }

    @Test
    fun `a restricted refusal that lands after sign-out leaves no restriction notice`() = runTest {
        restrictedRefusalLandsAfter { vpnManager.disconnectForSignOut() }
    }

    @Test
    fun `a restricted refusal that lands after an account deletion leaves no restriction notice`() = runTest {
        restrictedRefusalLandsAfter { vpnManager.onAccountDeleted() }
    }

    @Test
    fun `a device notice on a successful connect is kept for Home and cleared by Disconnect`() = runTest {
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(
            makeConnectResponse().copy(
                deviceNotice = app.birdo.vpn.data.model.DeviceNotice(
                    "device_limit_conflict", "Other devices kept taking this connection.", "/dashboard/devices",
                ),
            ),
        )

        vpnManager.connect("srv-1")
        advanceUntilIdle()

        assertEquals("Other devices kept taking this connection.", vpnManager.deviceNotice.value?.message)
        assertNull(vpnManager.accountRestriction.value)
        vpnManager.dismissDeviceNotice()
        assertNull(vpnManager.deviceNotice.value)
    }

    @Test
    fun `a drained server is left for another one instead of re-dialled into a refusal`() = runTest {
        connectAndEstablish()
        coEvery { repository.getServers(any()) } returns ApiResult.Success(
            listOf(makeServer(id = "srv-1", load = 1), makeServer(id = "srv-2", load = 50)),
        )
        probeSays(valid = false, reason = "server_offline", serverOnline = false)

        tunnelDies()
        advanceTimeBy(30_000)

        // srv-1 has the lowest load, and is the node that went away.
        coVerify(exactly = 1) { repository.connectVpn("srv-1", any()) }
        coVerify(exactly = 1) { repository.connectVpn("srv-2", any()) }
        quiesce()
    }

    @Test
    fun `a dead tunnel whose key is still live re-dials after one probe, and a silent probe holds it at most 5 s`() = runTest {
        connectAndEstablish()
        probeAnswers(ApiResult.Success(app.birdo.vpn.data.model.HeartbeatResponse()))
        tunnelDies()
        advanceTimeBy(30_000)
        coVerify(exactly = 1) { repository.sendHeartbeat("key-123", true) }
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }

        // The re-dial connected; its tunnel dies too, and this time the probe
        // never answers: the re-dial waits out the cap, no longer.
        serviceEmits(VpnState.Connected)
        runCurrent()
        coEvery { repository.sendHeartbeat(any(), true) } coAnswers { kotlinx.coroutines.awaitCancellation() }
        tunnelDies()
        // The first re-dial is due ~2 s after the drop; the probe holds it.
        advanceTimeBy(2_000 + VpnManager.DEAD_SESSION_PROBE_TIMEOUT_MS - 500)
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
        advanceTimeBy(15_000)
        coVerify(exactly = 3) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `a Disconnect during a multi-hop dial's API call wins, and the minted peer is released`() = runTest {
        val gate = CompletableDeferred<ApiResult<MultiHopConnectResponse>>()
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        } coAnswers { gate.await() }

        val dial = launch { vpnManager.connectMultiHop("de-1", "nl-1") }
        runCurrent()
        vpnManager.disconnect()
        gate.complete(ApiResult.Success(makeMultiHopResponse()))
        runCurrent()

        assertTrue(dial.isCompleted)
        assertFalse(BirdoVpnService.ACTION_START in dispatchedActions)
        coVerify { repository.disconnectVpn("mh-key") }
    }

    // ── MR-703: a dial's PQ pair is the service's only once START carries it ──

    private fun uploadsPqKey(key: String) {
        every { prefs.quantumProtectionEnabled } returns true
        mockkObject(BirdoPqManager)
        coEvery { BirdoPqManager.getClientPublicKeyB64(context) } returns key
    }

    /** The service never got this dial (no START), so nothing else would wipe its pair. */
    @Test
    fun `a Disconnect while connecting wipes the pair the dial uploaded`() = runTest {
        uploadsPqKey("pq-key-A")
        val gate = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(),
            )
        } coAnswers { gate.await() }

        launch { vpnManager.connect("srv-1") }
        runCurrent()
        verify(exactly = 0) { BirdoPqManager.discardPending(any()) }
        vpnManager.disconnect()
        gate.complete(ApiResult.Success(makeConnectResponse()))
        runCurrent()

        assertFalse(BirdoVpnService.ACTION_START in dispatchedActions)
        verify(exactly = 1) { BirdoPqManager.discardPending("pq-key-A") }
    }

    @Test
    fun `a multi-hop dial the server refuses wipes the pair it uploaded`() = runTest {
        uploadsPqKey("pq-key-M")
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        } returns ApiResult.Error("Server unavailable", 503)

        vpnManager.connectMultiHop("de-1", "nl-1")

        assertFalse(BirdoVpnService.ACTION_START in dispatchedActions)
        verify(exactly = 1) { BirdoPqManager.discardPending("pq-key-M") }
        quiesce()
    }

    /** The START names the pair; from there the service decapsulates or wipes it, not the dial. */
    @Test
    fun `a dial that hands its pair to the service names it in START and does not wipe it`() = runTest {
        uploadsPqKey("pq-key-A")
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(),
            )
        } returns ApiResult.Success(makeConnectResponse())

        vpnManager.connect("srv-1")

        assertTrue(BirdoVpnService.ACTION_START in dispatchedActions)
        assertEquals("pq-key-A", stringExtras[BirdoVpnService.EXTRA_PQ_UPLOADED_KEY])
        verify(exactly = 0) { BirdoPqManager.discardPending(any()) }
    }

    @Test
    fun `the notification's Disconnect supersedes a single-hop dial in flight`() = runTest {
        val gate = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery { repository.connectVpn(any(), any()) } coAnswers { gate.await() }

        launch { vpnManager.connect("srv-1") }
        runCurrent()
        // ACTION_USER_DISCONNECT → VpnManager.requestDisconnect()
        vpnManager.requestDisconnect()
        runCurrent()
        // The service's own Disconnected lands before the API answers.
        serviceEmits(VpnState.Disconnected)
        gate.complete(ApiResult.Success(makeConnectResponse()))
        runCurrent()

        assertFalse(BirdoVpnService.ACTION_START in dispatchedActions)
        coVerify { repository.disconnectVpn("key-123") }
    }

    @Test
    fun `a dial outlives its caller, and a stuck API phase times out instead of Connecting forever`() = runTest {
        coEvery { repository.connectVpn(any(), any()) } coAnswers { awaitCancellation() }

        val caller = launch { vpnManager.connect("srv-1") }
        runCurrent()
        caller.cancel()
        assertEquals(VpnState.Connecting, vpnManager.state.value)

        advanceTimeBy(46_000)
        assertEquals(FailureKind.NEVER_ESTABLISHED, (vpnManager.state.value as VpnState.Error).kind)
    }

    @Test
    fun `a user connect during Reconnecting cancels the pending re-dial`() = runTest {
        connectAndEstablish()
        coEvery { repository.connectVpn("srv-1", any()) } returns ApiResult.Error("timeout")
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        runCurrent()
        assertTrue(vpnManager.state.value is VpnState.Reconnecting)

        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())
        vpnManager.connect("srv-2")
        advanceTimeBy(30_000)

        coVerify(exactly = 1) { repository.connectVpn("srv-1", any()) }
        coVerify(exactly = 1) { repository.connectVpn("srv-2", any()) }
    }

    @Test
    fun `quick connect from idle runs no switch teardown`() = runTest {
        coEvery { repository.getServers() } returns ApiResult.Success(listOf(makeServer(id = "srv-1")))
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())

        vpnManager.quickConnect()

        assertFalse(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        coVerify(exactly = 0) { repository.disconnectVpn(any()) }
        assertTrue(BirdoVpnService.ACTION_START in dispatchedActions)
    }

    @Test
    fun `a multi-hop session names its route for the notification, tile and widget`() = runTest {
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse())
        val config = slot<ConnectResponse>()
        every { BirdoVpnService.setConfig(capture(config)) } just Runs

        vpnManager.connectMultiHop("de-1", "nl-1")

        assertEquals("Frankfurt → Amsterdam", config.captured.serverNode?.name)
        // The node this device handshakes with: the entry.
        assertEquals("de-1", config.captured.serverNode?.id)
    }

    @Test
    fun `a headless start dials the last server, once, never the best one`() = runTest {
        every { prefs.lastServerId } returns "srv-1"
        val gate = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery { repository.connectVpn(any(), any()) } coAnswers { gate.await() }

        assertTrue(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
        runCurrent()
        // Always-on and our own MY_PACKAGE_REPLACED can both start us.
        assertFalse(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
        gate.complete(ApiResult.Success(makeConnectResponse()))
        runCurrent()

        coVerify(exactly = 1) { repository.connectVpn("srv-1", any()) }
        coVerify(exactly = 0) { repository.getServers(any()) }
        quiesce()
    }

    @Test
    fun `a headless session heals a transient failure even before it ever connected`() = runTest {
        every { prefs.lastServerId } returns "srv-1"
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("timeout")

        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
        advanceTimeBy(60_000)

        // The phone may have booted before its network: a user dial would stop
        // here, a system start keeps going.
        coVerify(atLeast = 2) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `a headless start with Multi-Hop armed dials the pair`() = runTest {
        every { prefs.multiHopEnabled } returns true
        every { prefs.multiHopEntryNodeId } returns "de-1"
        every { prefs.multiHopExitNodeId } returns "nl-1"
        every { prefs.lastKnownPlan } returns "SOVEREIGN"
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse())

        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
        runCurrent()

        coVerify { repository.connectMultiHop("de-1", "nl-1", any(), any(), any(), any(), any(), any(), any()) }
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    // ── MR-3460: the re-dials of a start keep its Multi-Hop pair ───────

    /** A phone that Android started with Multi-Hop on, whose tries end as [answers] say. */
    private fun multiHopStart(vararg answers: ApiResult<MultiHopConnectResponse>) {
        armMultiHopPrefs()
        keepLastServer("srv-1")
        every { prefs.lastKnownPlan } returns "SOVEREIGN"
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        } returnsMany answers.toList()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
    }

    private fun multiHopDials(times: Int) = coVerify(exactly = times) {
        repository.connectMultiHop("de-1", "nl-1", any(), any(), any(), any(), any(), any(), any())
    }

    private val noNetwork = ApiResult.Error("Unable to resolve host", 0)
    private val unavailable = ApiResult.Error("Service unavailable", 503)

    @Test
    fun `MR-3460 a Multi-Hop start without a network dials the pair again when it comes`() = sessionTest {
        onlineFlow.value = false
        runCurrent()
        multiHopStart(noNetwork, ApiResult.Success(makeMultiHopResponse()))
        runCurrent()
        assertTrue((vpnManager.state.value as VpnState.Reconnecting).waitingForNetwork)

        onlineFlow.value = true
        advanceTimeBy(10_000)

        multiHopDials(2)
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
        assertEquals("de-1" to "nl-1", vpnManager.activeMultiHopRoute)
    }

    @Test
    fun `MR-3460 a Multi-Hop start the server cannot answer yet dials the pair again`() = sessionTest {
        multiHopStart(unavailable, unavailable, ApiResult.Success(makeMultiHopResponse()))
        // 2 s and 4 s of backoff, and each re-dial's own teardown wait.
        advanceTimeBy(20_000)

        multiHopDials(3)
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
    }

    @Test
    fun `MR-3460 a start's re-dial is a single hop once the user turned Multi-Hop off`() = sessionTest {
        multiHopStart(unavailable, ApiResult.Success(makeMultiHopResponse()))
        runCurrent()
        every { prefs.multiHopEnabled } returns false
        advanceTimeBy(10_000)

        multiHopDials(1)
        coVerify(exactly = 1) { repository.connectVpn("srv-1", any()) }
    }

    @Test
    fun `MR-3460 a server the user picks while a start waits for the network ends the start's route`() = sessionTest {
        onlineFlow.value = false
        runCurrent()
        multiHopStart(noNetwork)
        runCurrent()

        vpnManager.connect("srv-2")
        onlineFlow.value = true
        serviceEmits(VpnState.Connected)
        advanceTimeBy(10_000)
        multiHopDials(1)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }

        // Its re-dial after a drop is the picked server's as well.
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        advanceTimeBy(10_000)
        multiHopDials(1)
        coVerify(exactly = 2) { repository.connectVpn("srv-2", any()) }
        coVerify(exactly = 0) { repository.connectVpn("srv-1", any()) }
    }

    @Test
    fun `MR-3460 a start refused for good after a 503 dials nothing else and keeps the block`() = sessionTest {
        multiHopStart(
            unavailable,
            ApiResult.Success(
                MultiHopConnectResponse(success = false, refusalReason = "plan", message = "Multi-Hop needs another plan."),
            ),
        )
        every { BirdoVpnService.killSwitchActive } returns true
        advanceTimeBy(30 * 60_000L)

        multiHopDials(2)
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
        assertEquals(FailureKind.PLAN_REQUIRED, (vpnManager.state.value as VpnState.Error).kind)
        assertFalse(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        assertFalse(BirdoVpnService.ACTION_STOP in dispatchedActions)
    }

    /** The server's yes to a pair with this exit. A yes that names another exit is refused, and no route is kept. */
    private fun routeTo(exit: String) = ApiResult.Success(makeMultiHopResponse(makeRoute(exitId = exit)))

    private fun dialsTo(exit: String, times: Int) = coVerify(exactly = times) {
        repository.connectMultiHop("de-1", exit, any(), any(), any(), any(), any(), any(), any())
    }

    /** The server cards are open while a start waits, and a choice there is saved at once. */
    @Test
    fun `MR-3460 an exit the user picks while a start waits for the network is the one that is dialled`() = sessionTest {
        onlineFlow.value = false
        runCurrent()
        multiHopStart(noNetwork, routeTo("se-1"))
        runCurrent()

        every { prefs.multiHopExitNodeId } returns "se-1"
        onlineFlow.value = true
        advanceTimeBy(10_000)

        dialsTo("se-1", 1)
        dialsTo("nl-1", 1)
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
        assertEquals("de-1" to "se-1", vpnManager.activeMultiHopRoute)
    }

    @Test
    fun `MR-3460 an exit the user picks counts for a start whose first route never came up`() = sessionTest {
        multiHopStart(routeTo("nl-1"), routeTo("se-1"))
        runCurrent()
        serviceEmits(VpnState.Connecting)
        serviceEmits(VpnState.Error(SessionCopy.NO_TUNNEL, FailureKind.NEVER_ESTABLISHED))
        runCurrent()

        every { prefs.multiHopExitNodeId } returns "se-1"
        advanceTimeBy(10_000)

        dialsTo("se-1", 1)
        dialsTo("nl-1", 1)
        assertEquals("de-1" to "se-1", vpnManager.activeMultiHopRoute)
    }

    @Test
    fun `MR-3460 a pair with one server missing is refused at a start's re-dial, never a single hop`() = sessionTest {
        onlineFlow.value = false
        runCurrent()
        multiHopStart(noNetwork)
        every { BirdoVpnService.killSwitchActive } returns true
        runCurrent()

        every { prefs.multiHopExitNodeId } returns null
        onlineFlow.value = true
        advanceTimeBy(30 * 60_000L)

        multiHopDials(1)
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
        assertEquals(VpnState.Error(SessionCopy.INCOMPLETE_MULTI_HOP, FailureKind.REFUSED), vpnManager.state.value)
        assertFalse(BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
    }

    /** With the kill switch off the service leaves a dead tunnel up for the next dial, and a refusal is not one. */
    @Test
    fun `MR-3460 a refused re-dial takes down the tunnel of a start that never came up`() = sessionTest {
        every { prefs.killSwitchEnabled } returns false
        multiHopStart(routeTo("nl-1"))
        runCurrent()
        serviceEmits(VpnState.Connecting)
        serviceEmits(VpnState.Error(SessionCopy.NO_TUNNEL, FailureKind.NEVER_ESTABLISHED))
        runCurrent()
        dispatchedActions.clear()

        every { prefs.multiHopExitNodeId } returns null
        advanceTimeBy(10_000)

        assertEquals(listOf(BirdoVpnService.ACTION_SWITCH_TEARDOWN), dispatchedActions)
        coVerify(exactly = 1) { repository.disconnectVpn("mh-key") }
        multiHopDials(1)
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
        assertEquals(VpnState.Error(SessionCopy.INCOMPLETE_MULTI_HOP, FailureKind.REFUSED), vpnManager.state.value)
    }

    @Test
    fun `MR-3460 Multi-Hop turned on while a start waits counts for its re-dial`() = sessionTest {
        onlineFlow.value = false
        runCurrent()
        keepLastServer("srv-1")
        every { prefs.lastKnownPlan } returns "SOVEREIGN"
        coEvery { repository.connectVpn(any(), any()) } returns noNetwork
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse())
        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
        runCurrent()

        armMultiHopPrefs()
        onlineFlow.value = true
        advanceTimeBy(10_000)

        multiHopDials(1)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
    }

    /** The saved switch outlives a plan that ended (REVIEW-AND-007): the first dial knows that, and so must the re-dial. */
    @Test
    fun `MR-3460 a start on a plan without Multi-Hop stays a single hop at its re-dial`() = sessionTest {
        armMultiHopPrefs()
        keepLastServer("srv-1")
        every { prefs.lastKnownPlan } returns "RECON"
        coEvery { repository.connectVpn(any(), any()) } returnsMany listOf(unavailable, ApiResult.Success(makeConnectResponse()))
        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
        advanceTimeBy(10_000)

        coVerify(exactly = 2) { repository.connectVpn("srv-1", any()) }
        coVerify(exactly = 0) {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        }
    }

    @Test
    fun `MR-3460 a start that has been up rebuilds the route it was on`() = sessionTest {
        multiHopStart(ApiResult.Success(makeMultiHopResponse()))
        runCurrent()
        serviceEmits(VpnState.Connected)
        runCurrent()

        every { prefs.multiHopExitNodeId } returns "se-1"
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        advanceTimeBy(10_000)

        dialsTo("nl-1", 2)
        dialsTo("se-1", 0)
    }

    /**
     * REVIEW-AND-007: an ex-Sovereign user with Always-on booted into a
     * refused Multi-Hop dial and a held block on every reboot, because the
     * headless dial read the raw pref, which a lapsed plan never clears.
     */
    private fun armMultiHopPrefs() {
        every { prefs.multiHopEnabled } returns true
        every { prefs.multiHopEntryNodeId } returns "de-1"
        every { prefs.multiHopExitNodeId } returns "nl-1"
        every { prefs.lastServerId } returns "srv-1"
    }

    @Test
    fun `a headless start dials a single hop for a lapsed plan`() = runTest {
        armMultiHopPrefs()
        every { prefs.lastKnownPlan } returns "OPERATIVE"
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())

        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
        runCurrent()

        coVerify(exactly = 1) { repository.connectVpn("srv-1", any()) }
        coVerify(exactly = 0) { repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any()) }
        quiesce()
    }

    /** MR-1517: the headless dial follows the plan table this process fetched, not the plan's name. */
    @Test
    fun `a headless start follows the server's Multi-Hop flag over the plan name`() = runTest {
        armMultiHopPrefs()
        every { prefs.lastKnownPlan } returns "SOVEREIGN"
        every { repository.cachedPlanGates() } returns mapOf("SOVEREIGN" to mapOf(PlanFeature.MULTI_HOP to false))
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())

        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
        runCurrent()

        coVerify(exactly = 1) { repository.connectVpn("srv-1", any()) }
        coVerify(exactly = 0) { repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any()) }
        quiesce()
    }

    @Test
    fun `a headless start dials the pair when the server's table gives the plan Multi-Hop`() = runTest {
        armMultiHopPrefs()
        every { prefs.lastKnownPlan } returns "OPERATIVE"
        every { repository.cachedPlanGates() } returns mapOf("OPERATIVE" to mapOf(PlanFeature.MULTI_HOP to true))
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse())

        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
        runCurrent()

        coVerify { repository.connectMultiHop("de-1", "nl-1", any(), any(), any(), any(), any(), any(), any()) }
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `a headless start refuses to guess an unknown plan for an armed Multi-Hop pref`() = runTest {
        armMultiHopPrefs()
        every { prefs.lastKnownPlan } returns null

        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
        runCurrent()

        val error = vpnManager.state.value as VpnState.Error
        assertEquals(FailureKind.SETUP_REQUIRED, error.kind)
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
        coVerify(exactly = 0) { repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any()) }
    }

    @Test
    fun `a remembered Multi-Hop route is not rebuilt once the user disarmed Multi-Hop`() = runTest {
        // A live multi-hop session...
        every { prefs.lastKnownPlan } returns "SOVEREIGN"
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse())
        vpnManager.connectMultiHop("de-1", "nl-1")
        serviceEmits(VpnState.Connected)
        runCurrent()
        // ...the user turns Multi-Hop off, and later taps Reconnect (REVIEW-AND-019).
        every { prefs.multiHopEnabled } returns false
        every { prefs.lastServerId } returns "srv-1"
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        vpnManager.connectPreferred()
        coVerify(exactly = 1) { repository.connectVpn("srv-1", any()) }
        coVerify(exactly = 1) { repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any()) }
        quiesce()
    }

    // ── MR-2373: the session keeps the fleet gate its own dial read ────────
    //
    // Owner 2026-11-20: a BirdoShield gate the server flips while connected does
    // NOT re-dial. The session keeps what it was dialled under, and the row
    // compares that with the current gate to say "Applies when you next
    // connect" (BirdoShieldAvailabilityTest pins the row).

    @Test
    fun `MR-2373 a connect keeps the fleet gate its dial read, a flip does not re-dial, a teardown clears it`() = runTest {
        every { prefs.dnsFilteringGateOn } returns false
        connectAndEstablish()
        assertEquals(false, vpnManager.sessionShieldGate.value)

        // The server turns BirdoShield on mid-session (VpnViewModel writes the pref).
        every { prefs.dnsFilteringGateOn } returns true
        runCurrent()
        assertEquals("the live session is still the one dialled with the gate off", false, vpnManager.sessionShieldGate.value)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }

        vpnManager.disconnect()
        assertEquals(null, vpnManager.sessionShieldGate.value)
    }

    @Test
    fun `MR-2373 a connect under the gate on keeps it on`() = runTest {
        every { prefs.dnsFilteringGateOn } returns true
        connectAndEstablish()
        assertEquals(true, vpnManager.sessionShieldGate.value)
        vpnManager.disconnect()
    }

    @Test
    fun `MR-2373 a Multi-Hop connect keeps the fleet gate its dial read`() = runTest {
        every { prefs.dnsFilteringGateOn } returns false
        every { prefs.lastKnownPlan } returns "SOVEREIGN"
        coEvery {
            repository.connectMultiHop(any(), any(), any(), any(), any(), any(), any(), any(), any())
        } returns ApiResult.Success(makeMultiHopResponse())

        assertTrue(vpnManager.connectMultiHop("de-1", "nl-1") is ApiResult.Success)

        assertEquals(false, vpnManager.sessionShieldGate.value)
        vpnManager.disconnect()
        assertEquals(null, vpnManager.sessionShieldGate.value)
    }

    @Test
    fun `MR-2373 a live rebuild commits the gate its own request read`() = runTest {
        every { prefs.dnsFilteringGateOn } returns false
        connectAndEstablish()
        // The gate came on; the user's switch re-dials under it.
        every { prefs.dnsFilteringGateOn } returns true
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        assertEquals("not before the new peer is committed", false, vpnManager.sessionShieldGate.value)
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED)
        runCurrent()

        assertTrue(switch.await() is ApiResult.Success)
        assertEquals(true, vpnManager.sessionShieldGate.value)
        quiesce()
    }

    // Review of #674 (2026-12-02), missing tests 2, 3 and 4.

    /**
     * Missing test 2: the body and the session use ONE read of the gate. A
     * fetch that lands while /connect is in flight must not split them, or the
     * session would claim a gate its body was never sent under.
     */
    @Test
    fun `MR-2373 the body and the session use one read of the gate`() = runTest {
        try {
            every { prefs.dnsFilteringEnabled } returns true
            every { prefs.customDnsEnabled } returns false
            var gate = false
            every { prefs.dnsFilteringGateOn } answers { gate }
            val sent = slot<Boolean>()
            coEvery {
                repository.connectVpn(
                    serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                    quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                    dnsFiltering = capture(sent), rebuildOf = any(),
                )
            } answers {
                // The server's config fetch turns the gate on while the request is out.
                gate = true
                ApiResult.Success(makeConnectResponse())
            }

            assertTrue(vpnManager.connect("srv-1") is ApiResult.Success)

            assertFalse("the body went out under the gate read before the request", sent.captured)
            assertEquals("and the session records that same read", sent.captured, vpnManager.sessionShieldGate.value)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `MR-2373 a Multi-Hop dial's body and session use one read of the gate`() = runTest {
        try {
            every { prefs.dnsFilteringEnabled } returns true
            every { prefs.customDnsEnabled } returns false
            every { prefs.lastKnownPlan } returns "SOVEREIGN"
            var gate = true
            every { prefs.dnsFilteringGateOn } answers { gate }
            val sent = slot<Boolean>()
            coEvery {
                repository.connectMultiHop(
                    entryNodeId = any(), exitNodeId = any(), deviceName = any(), stealthMode = any(),
                    fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                    integrityToken = any(), dnsFiltering = capture(sent), rebuildOf = any(),
                )
            } answers {
                // Turned OFF while the request is out.
                gate = false
                ApiResult.Success(makeMultiHopResponse())
            }

            assertTrue(vpnManager.connectMultiHop("de-1", "nl-1") is ApiResult.Success)

            assertTrue(sent.captured)
            assertEquals(sent.captured, vpnManager.sessionShieldGate.value)
        } finally {
            quiesce()
        }
    }

    /** Missing test 3: the Multi-Hop live rebuild's COMMIT_NEW, which only a source count pinned. */
    @Test
    fun `MR-2373 a Multi-Hop live rebuild commits the gate its own request read`() = runTest {
        try {
            mockkStatic(android.widget.Toast::class)
            every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
            every { prefs.lastKnownPlan } returns "SOVEREIGN"
            every { prefs.dnsFilteringGateOn } returns false
            coEvery {
                repository.connectMultiHop(
                    entryNodeId = any(), exitNodeId = any(), deviceName = any(), stealthMode = any(),
                    fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                    integrityToken = any(), dnsFiltering = any(), rebuildOf = null,
                )
            } returns ApiResult.Success(makeMultiHopResponse())
            assertTrue(vpnManager.connectMultiHop("de-1", "nl-1") is ApiResult.Success)
            serviceEmits(VpnState.Connected)
            runCurrent()
            assertEquals(false, vpnManager.sessionShieldGate.value)

            // The gate came on; a settings change rebuilds the pair in place, under it.
            every { prefs.dnsFilteringGateOn } returns true
            coEvery {
                repository.connectMultiHop(
                    entryNodeId = "de-1", exitNodeId = "nl-1", deviceName = any(), stealthMode = any(),
                    fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                    integrityToken = any(), dnsFiltering = any(), rebuildOf = "mh-key",
                )
            } returns ApiResult.Success(makeMultiHopResponse().copy(keyId = "mh-key-2", deferredKeyId = "mh-key"))
            vpnManager.requestSettingsReapply()
            advanceTimeBy(2_000)
            runCurrent()
            assertTrue("rebuilt in place", BirdoVpnService.ACTION_LIVE_REBUILD in dispatchedActions)
            assertEquals("not before the new pair is committed", false, vpnManager.sessionShieldGate.value)

            BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED)
            runCurrent()

            assertEquals(true, vpnManager.sessionShieldGate.value)
        } finally {
            quiesce()
        }
    }

    /** Missing test 4: an ending that keeps the old session keeps its gate (no write). */
    @Test
    fun `MR-2373 a live rebuild that keeps the old session keeps the old session's gate`() = runTest {
        try {
            every { prefs.dnsFilteringGateOn } returns false
            connectAndEstablish()
            every { prefs.dnsFilteringGateOn } returns true
            rebuildAnswers(ApiResult.Success(rebuiltConfig()))

            val switch = async { vpnManager.connect("srv-2") }
            runCurrent()
            BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.FAILED_BEFORE_SWAP)
            runCurrent()

            assertEquals(SessionCopy.SWITCH_KEPT_PREVIOUS, (switch.await() as ApiResult.Error).message)
            assertEquals("still the session dialled with the gate off", false, vpnManager.sessionShieldGate.value)

            // A rebuild request that fails keeps it too.
            rebuildAnswers(ApiResult.Error("The server is busy.", 502))
            assertTrue(vpnManager.connect("srv-2") is ApiResult.Error)
            assertEquals(VpnState.Connected, vpnManager.state.value)
            assertEquals(false, vpnManager.sessionShieldGate.value)
        } finally {
            quiesce()
        }
    }

    /** Missing test 4: FAILED_CLOSED commits nothing, so it writes no gate either. */
    @Test
    fun `MR-2373 a live rebuild that fails closed writes no gate`() = runTest {
        try {
            every { prefs.dnsFilteringGateOn } returns false
            connectAndEstablish()
            every { prefs.dnsFilteringGateOn } returns true
            rebuildAnswers(ApiResult.Success(rebuiltConfig()))

            val switch = async { vpnManager.connect("srv-2") }
            runCurrent()
            BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.FAILED_AFTER_SWAP)
            runCurrent()

            assertTrue(switch.await() is ApiResult.Error)
            assertEquals("the new peer never became the session", false, vpnManager.sessionShieldGate.value)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `the dialled node, not the selection, is what the Servers list marks connected`() = runTest {
        connectAndEstablish()
        assertEquals("srv-1", vpnManager.connectedServerId.value)
        vpnManager.disconnect()
        assertEquals(null, vpnManager.connectedServerId.value)
    }

    // ── REVIEW-AND-001: the block must not erase the session's verdict ──

    @Test
    fun `a signed-out system start keeps its reason under the block, and signing in dials`() = runTest {
        every { prefs.sessionShouldBeUp } returns true
        every { prefs.lastServerId } returns "srv-1"
        vpnManager.reportHeadlessBlocked(FailureKind.SIGN_IN_REQUIRED)
        // The block, armed on the service's executor, lands a hop later.
        every { BirdoVpnService.killSwitchActive } returns true
        serviceEmits(VpnState.KillSwitchActive)
        runCurrent()
        assertEquals(FailureKind.SIGN_IN_REQUIRED, (vpnManager.state.value as VpnState.Error).kind)

        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        vpnManager.onSignedIn()
        runCurrent()
        coVerify(exactly = 1) { repository.connectVpn("srv-1", any()) }
        quiesce()
    }

    @Test
    fun `an offline boot keeps waiting for the network under the block, and dials when it returns`() = runTest {
        every { prefs.lastServerId } returns "srv-1"
        onlineFlow.value = false
        runCurrent()
        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Error("Unable to resolve host", 0)
        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
        runCurrent()
        val waiting = vpnManager.state.value
        assertTrue("$waiting", waiting is VpnState.Reconnecting && waiting.waitingForNetwork)

        // The block's establish() finishes after the dial failed.
        every { BirdoVpnService.killSwitchActive } returns true
        serviceEmits(VpnState.KillSwitchActive)
        runCurrent()
        assertTrue(vpnManager.state.value is VpnState.Reconnecting)

        coEvery { repository.connectVpn(any(), any()) } returns ApiResult.Success(makeConnectResponse())
        onlineFlow.value = true
        advanceTimeBy(10_000)
        coVerify(exactly = 2) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `a session in progress makes a second system start a no-op`() = runTest {
        assertFalse(vpnManager.sessionInProgress())
        connectAndEstablish()
        assertTrue(vpnManager.sessionInProgress())
        assertFalse(vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON))
        quiesce()
    }

    // ── REVIEW-AND2-004: the tap that started the process joins its resume ──

    private fun gatedDial(): CompletableDeferred<ApiResult<ConnectResponse>> {
        every { prefs.lastServerId } returns "srv-1"
        val gate = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery { repository.connectVpn(any(), any()) } coAnswers { gate.await() }
        return gate
    }

    /**
     * After a crash, the tile tap is what starts the process, and BirdoApp's
     * resume dials before SystemUI delivers the click. Decided on the resume's
     * Connecting, the tap was a DISCONNECT of the session it had just brought
     * back.
     */
    @Test
    fun `the tile tap that started the process joins its resume instead of disconnecting it`() = runTest {
        var now = 0L
        vpnManager.elapsedRealtime = { now }
        val gate = gatedDial()

        assertTrue(vpnManager.connectHeadless(SystemStartKind.PROCESS_RESTART))
        runCurrent()
        now = 600L
        val action = QuickToggle.decide(
            vpnManager.state.value, false, true, true, true,
            joinsResume = vpnManager.claimTapForResume(),
        )
        assertEquals(QuickToggle.Action.NONE, action)
        // One tap per resume: the next one is the user's own decision.
        assertFalse(vpnManager.claimTapForResume())

        gate.complete(ApiResult.Success(makeConnectResponse()))
        runCurrent()
        assertTrue(BirdoVpnService.ACTION_START in dispatchedActions)
        assertFalse(BirdoVpnService.ACTION_STOP in dispatchedActions)
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    /**
     * The widget's callback read Disconnected and chose CONNECT, and the
     * resume began dialling before that CONNECT ran: it used to supersede the
     * resume only after the resume's /connect had minted a peer.
     */
    @Test
    fun `a widget tap decided before the resume began joins it and mints nothing more`() = runTest {
        val gate = gatedDial()
        assertEquals(
            QuickToggle.Action.CONNECT,
            QuickToggle.decide(VpnState.Disconnected, false, true, true, true, vpnManager.claimTapForResume()),
        )

        vpnManager.connectHeadless(SystemStartKind.PROCESS_RESTART)
        runCurrent()
        vpnManager.requestConnectPreferred()
        runCurrent()
        gate.complete(ApiResult.Success(makeConnectResponse()))
        runCurrent()

        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        // The resume's own peer is the session's: nothing released as superseded.
        coVerify(exactly = 0) { repository.disconnectVpn(any()) }
        assertTrue(BirdoVpnService.ACTION_START in dispatchedActions)
        quiesce()
    }

    @Test
    fun `a tap whose own dial got there first makes the resume a no-op`() = runTest {
        val gate = gatedDial()

        launch { vpnManager.connectPreferred() }
        runCurrent()
        assertFalse(vpnManager.connectHeadless(SystemStartKind.PROCESS_RESTART))
        gate.complete(ApiResult.Success(makeConnectResponse()))
        runCurrent()

        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        quiesce()
    }

    @Test
    fun `a tap past the window acts on the state it sees`() = runTest {
        var now = 0L
        vpnManager.elapsedRealtime = { now }
        val gate = gatedDial()

        vpnManager.connectHeadless(SystemStartKind.PROCESS_RESTART)
        runCurrent()
        now = QuickToggle.RESUME_TAP_WINDOW_MS + 1

        assertFalse(vpnManager.claimTapForResume())
        gate.complete(ApiResult.Success(makeConnectResponse()))
        runCurrent()
        quiesce()
    }

    @Test
    fun `no other system start claims a tap`() = runTest {
        val gate = gatedDial()

        vpnManager.connectHeadless(SystemStartKind.ALWAYS_ON)
        runCurrent()

        // Always-on starts at boot, unlock or a setting change, never because
        // of a tap: a tap during it is the user's own.
        assertFalse(vpnManager.claimTapForResume())
        gate.complete(ApiResult.Success(makeConnectResponse()))
        runCurrent()
        quiesce()
    }

    /**
     * REVIEW-AND-002: heartbeats stop at a 401, so the backend may reap the
     * peer while the user is signed out. Signing back in restarted the
     * "last good beat" clock, and the reap read as a revoke: block released,
     * no re-dial.
     */
    @Test
    fun `signing in after a 401 judges the next beat against the real gap`() = runTest {
        var now = 0L
        vpnManager.elapsedRealtime = { now }
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        connectAndEstablish()
        every { BirdoVpnService.killSwitchActive } returns true
        coEvery { repository.sendHeartbeat(any()) } returns ApiResult.Error("Session expired", 401)
        now = 60_000L
        advanceTimeBy(61_000)
        assertTrue(vpnManager.sessionExpired.value)

        // Signed back in seven minutes later; the server reaped the peer meanwhile.
        now = 7 * 60_000L
        coEvery { repository.sendHeartbeat(any()) } returns
            ApiResult.Success(app.birdo.vpn.data.model.HeartbeatResponse(valid = false))
        vpnManager.onSignedIn()
        advanceTimeBy(61_000)

        assertTrue("rebuilt behind the block", BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        assertFalse("never the revoke teardown", BirdoVpnService.ACTION_STOP in dispatchedActions)
        quiesce()
    }

    // ── A1-034: the in-place live rebuild ───────────────────────────────

    private fun rebuildAnswers(result: ApiResult<ConnectResponse>) {
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-123",
            )
        } returns result
    }

    private fun rebuiltConfig(deferredKeyId: String? = "key-123") =
        makeConnectResponse().copy(keyId = "key-456", deferredKeyId = deferredKeyId)

    @Test
    fun `a switch rides the live tunnel, swaps in place, and releases the old key only after the new peer answers`() = runTest {
        connectAndEstablish()
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        // Nothing torn down, nothing released, the swap handed to the service.
        assertFalse(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        assertTrue(BirdoVpnService.ACTION_LIVE_REBUILD in dispatchedActions)
        coVerify(exactly = 0) { repository.disconnectVpn(any()) }
        assertEquals(VpnState.Connected, vpnManager.state.value)

        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED)
        runCurrent()

        assertTrue(switch.await() is ApiResult.Success)
        coVerify(exactly = 1) { repository.disconnectVpn("key-123") }
        verify { prefs.rememberLastServer("srv-2", autoPicked = false) }
        assertEquals("srv-2", vpnManager.connectedServerId.value)
        quiesce()
    }

    /**
     * MR-2374 (the LIVE_REBUILD extra): a rebuild uploads a NEW pair and its
     * LIVE_REBUILD names that one, never the live session's, so the service
     * decapsulates the rebuild with the pair the server encapsulated to. Once
     * handed over, the pair is the service's: the rebuild does not wipe it.
     */
    @Test
    fun `a live rebuild names its own new PQ pair in LIVE_REBUILD, not the live session's`() = runTest {
        every { prefs.quantumProtectionEnabled } returns true
        mockkObject(BirdoPqManager)
        coEvery { BirdoPqManager.getClientPublicKeyB64(context) } returnsMany listOf("pq-key-A", "pq-key-B")
        every { prefs.lastServerId } returns "srv-1"
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = any(),
            )
        } returns ApiResult.Success(makeConnectResponse())
        vpnManager.connect("srv-1")
        serviceEmits(VpnState.Connected)
        runCurrent()
        assertEquals("pq-key-A", stringExtras[BirdoVpnService.EXTRA_PQ_UPLOADED_KEY])
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()

        assertTrue(BirdoVpnService.ACTION_LIVE_REBUILD in dispatchedActions)
        assertEquals("pq-key-B", stringExtras[BirdoVpnService.EXTRA_PQ_UPLOADED_KEY])
        coVerify {
            repository.connectVpn(
                serverNodeId = "srv-2", deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = true, pqClientPublicKey = "pq-key-B", integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-123",
            )
        }
        verify(exactly = 0) { BirdoPqManager.discardPending(any()) }

        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED)
        runCurrent()
        assertTrue(switch.await() is ApiResult.Success)
        quiesce()
    }

    @Test
    fun `a switch whose request fails keeps the live session untouched and says so`() = runTest {
        connectAndEstablish()
        rebuildAnswers(ApiResult.Error("Couldn't reach BirdoVPN.", 0))

        val result = vpnManager.connect("srv-2")

        assertTrue(result is ApiResult.Error)
        assertTrue((result as ApiResult.Error).message.endsWith(SessionCopy.STILL_ON_PREVIOUS))
        assertEquals(VpnState.Connected, vpnManager.state.value)
        assertFalse(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        assertFalse(BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        coVerify(exactly = 0) { repository.disconnectVpn(any()) }
        quiesce()
    }

    /**
     * REVIEW-AND2-003: a tunnel that handshakes but carries no TLS (an MTU
     * black hole) answers nothing through itself, so a rebuild there used to
     * keep the broken session forever — the switch, and the MTU change that
     * would fix it, impossible. No answer now takes today's path: teardown
     * behind the block, then a fresh dial around the tunnel.
     */
    @Test
    fun `a switch the live tunnel cannot carry falls back to the teardown path`() = runTest {
        connectAndEstablish()
        rebuildAnswers(
            ApiResult.Error("Couldn't reach BirdoVPN.", 0, app.birdo.vpn.data.repository.FailureReason.UNREACHABLE),
        )
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())

        vpnManager.connect("srv-2")

        assertTrue(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        assertFalse(BirdoVpnService.ACTION_LIVE_REBUILD in dispatchedActions)
        // The old key is released by the teardown, and the switch is dialled fresh.
        coVerify(exactly = 1) { repository.disconnectVpn("key-123") }
        coVerify(exactly = 1) { repository.connectVpn("srv-2", any()) }
        quiesce()
    }

    @Test
    fun `a settings change the live tunnel cannot carry is applied through the teardown path`() = runTest {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        connectAndEstablish()
        rebuildAnswers(
            ApiResult.Error("Couldn't reach BirdoVPN.", 0, app.birdo.vpn.data.repository.FailureReason.UNREACHABLE),
        )
        coEvery { repository.connectVpn("srv-1", any()) } returns ApiResult.Success(makeConnectResponse())

        vpnManager.requestSettingsReapply()
        advanceTimeBy(10_000)

        assertTrue(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        // The original dial and the rebuild's fresh one.
        coVerify(exactly = 2) { repository.connectVpn("srv-1", any()) }
        quiesce()
    }

    @Test
    fun `a swap the service refuses before touching the tunnel keeps the session and gives the new key back`() = runTest {
        connectAndEstablish()
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.FAILED_BEFORE_SWAP)
        runCurrent()

        assertEquals(SessionCopy.SWITCH_KEPT_PREVIOUS, (switch.await() as ApiResult.Error).message)
        coVerify(exactly = 1) { repository.disconnectVpn("key-456") }
        coVerify(exactly = 0) { repository.disconnectVpn("key-123") }
        verify { repository.rememberKeyId("key-123") }
        quiesce()
    }

    @Test
    fun `a rebuild the service finds no session for takes today's path and gives both keys back`() = runTest {
        connectAndEstablish()
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        // The server minted key-456 and held key-123 back; the device has no
        // live session left to move.
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NO_LIVE_SESSION)
        runCurrent()
        switch.await()

        assertTrue(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        coVerify(exactly = 1) { repository.disconnectVpn("key-456") }
        // The teardown releases the session key, put back to the old one: as
        // CANNOT_REBUILD_HERE it released key-456 a second time and left
        // key-123 out until the stale sweep (second-pass review, NEW-2).
        coVerify(exactly = 1) { repository.disconnectVpn("key-123") }
        quiesce()
    }

    // ── NEW-1: one recovery when the old tunnel dies under a live rebuild ──

    @Test
    fun `a switch whose old tunnel dies during the rebuild recovers once, and stays wanted`() = runTest {
        connectAndEstablish()
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        // The dead-tunnel handler's Error lands while the swap is with the
        // service, which then finds no session to move.
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        runCurrent()
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NO_LIVE_SESSION)
        runCurrent()
        switch.await()
        advanceTimeBy(30_000)

        // The supervisor used to take the Error first: a user switch had not
        // connected yet, so it gave up as NEVER_CONNECTED and cleared the
        // intent; the legacy dial then ran on a session nobody wanted.
        verify(exactly = 0) { prefs.sessionShouldBeUp = false }
        coVerify(exactly = 1) { repository.connectVpn("srv-2", any()) }
        quiesce()
    }

    @Test
    fun `a settings rebuild whose old tunnel dies does not race a second recovery dial`() = runTest {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        connectAndEstablish()
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))
        coEvery { repository.connectVpn("srv-1", any()) } returns ApiResult.Success(makeConnectResponse())

        vpnManager.requestSettingsReapply()
        advanceTimeBy(1_500)
        assertTrue(BirdoVpnService.ACTION_LIVE_REBUILD in dispatchedActions)
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        runCurrent()
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NO_LIVE_SESSION)
        advanceTimeBy(30_000)

        // The first dial and today's path — not a supervisor re-dial ~2 s
        // later racing it (two STARTs, two peers).
        coVerify(exactly = 2) { repository.connectVpn("srv-1", any()) }
        quiesce()
    }

    /** Connected, and a settings change's request, which gets [answer], is out. */
    private suspend fun TestScope.settingsChangeIsOut(
        killSwitch: Boolean = true,
        answer: CompletableDeferred<ApiResult<ConnectResponse>> = CompletableDeferred(),
    ) {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        every { prefs.killSwitchEnabled } returns killSwitch
        every { BirdoVpnService.killSwitchActive } answers { BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions }
        connectAndEstablish()
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-123",
            )
        } coAnswers { answer.await() }
        advanceTimeBy(50_000)
        vpnManager.requestSettingsReapply()
        advanceTimeBy(1_500)
        assertTrue("the change's request is out", vpnManager.dialInFlight())
    }

    /** The next check-in says it. That is no Disconnect: the re-dial goes on, with the kill switch behind its block. */
    private suspend fun TestScope.droppedDuringASettingsChange(killSwitch: Boolean) {
        settingsChangeIsOut(killSwitch)
        beatsAnswer(valid = false, reason = "reaped")
        advanceTimeBy(30_000)

        assertEquals("$dispatchedActions", killSwitch, BirdoVpnService.ACTION_KILL_SWITCH_BLOCK in dispatchedActions)
        assertFalse("$dispatchedActions", BirdoVpnService.ACTION_STOP in dispatchedActions)
        assertFalse("$dispatchedActions", BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        verify(exactly = 0) { prefs.sessionShouldBeUp = false }
        coVerify(exactly = 2) { repository.connectVpn("srv-1", any()) }
    }

    @Test
    fun `a session the server drops during a settings change is re-dialled behind the block`() = sessionTest {
        droppedDuringASettingsChange(killSwitch = true)
    }

    @Test
    fun `a session the server drops during a settings change is re-dialled without the kill switch too`() = sessionTest {
        droppedDuringASettingsChange(killSwitch = false)
    }

    /** Nothing may re-dial that route, so nobody wants the session up any more. That is no Disconnect either. */
    @Test
    fun `a Multi-Hop route that goes offline during a settings change keeps the block held`() = sessionTest {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        vpnManager.ioDispatcher = StandardTestDispatcher(testScheduler)
        multiHopDialled()
        serviceEmits(VpnState.Connected)
        runCurrent()
        coEvery {
            repository.connectMultiHop(
                entryNodeId = any(), exitNodeId = any(), deviceName = any(), stealthMode = any(),
                fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(),
                integrityToken = any(), dnsFiltering = any(), rebuildOf = "mh-key",
            )
        } coAnswers { awaitCancellation() }
        advanceTimeBy(50_000)
        vpnManager.requestSettingsReapply()
        advanceTimeBy(1_500)
        assertTrue("the change's request is out", vpnManager.dialInFlight())

        upThenServerGoesOffline(killSwitch = true)

        assertFalse("$dispatchedActions", BirdoVpnService.ACTION_STOP in dispatchedActions)
        assertFalse("$dispatchedActions", BirdoVpnService.ACTION_RELEASE_BLOCK in dispatchedActions)
        assertEquals(SessionCopy.MULTI_HOP_ROUTE_OFFLINE, (vpnManager.state.value as? VpnState.Error)?.message)
    }

    @Test
    fun `a Disconnect during a settings change undoes what its request still brings`() = runTest {
        val answer = CompletableDeferred<ApiResult<ConnectResponse>>()
        settingsChangeIsOut(answer = answer)

        vpnManager.disconnect()
        val sent = dispatchedActions.size
        answer.complete(ApiResult.Success(rebuiltConfig()))
        advanceTimeBy(60_000)

        assertEquals(listOf(BirdoVpnService.ACTION_STOP), dispatchedActions.drop(sent))
    }

    @Test
    fun `overlapping rebuilds keep the hold with the newer one`() = runTest {
        connectAndEstablish()
        val firstRequest = CompletableDeferred<ApiResult<ConnectResponse>>()
        val secondRequest = CompletableDeferred<ApiResult<ConnectResponse>>()
        var requests = 0
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-123",
            )
        } coAnswers { if (requests++ == 0) firstRequest.await() else secondRequest.await() }
        coEvery { repository.connectVpn("srv-3", any()) } returns ApiResult.Success(makeConnectResponse())

        // Tap A, then B while A's /connect is still out.
        val a = async { vpnManager.connect("srv-2") }
        runCurrent()
        val b = async { vpnManager.connect("srv-3") }
        runCurrent()
        // A comes back (superseded by B) and finishes first.
        firstRequest.complete(ApiResult.Success(rebuiltConfig()))
        runCurrent()
        a.await()
        // The old tunnel dies in B's window, and B's swap finds no session.
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        runCurrent()
        secondRequest.complete(ApiResult.Success(rebuiltConfig().copy(keyId = "key-789")))
        runCurrent()
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NO_LIVE_SESSION)
        runCurrent()
        b.await()

        // A's finally used to clear the shared flag: B's Error reached the
        // supervisor (NEVER_CONNECTED, the intent cleared), and B's legacy
        // dial then ran on a session nobody wanted (final review, #1).
        verify(exactly = 0) { prefs.sessionShouldBeUp = false }
        coVerify(exactly = 1) { repository.connectVpn("srv-3", any()) }
        quiesce()
    }

    @Test
    fun `a takeover held during a rebuild goes to the supervisor, and today's path does not run`() = runTest {
        connectAndEstablish()
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        // Another VPN app takes over while the swap is with the service,
        // which then finds no session to move.
        serviceEmits(VpnState.Error(SessionCopy.VPN_TAKEN_OVER, FailureKind.VPN_TAKEN_OVER))
        runCurrent()
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NO_LIVE_SESSION)
        runCurrent()
        switch.await()

        // No re-dial fixes a takeover. Today's path ran anyway and replaced
        // the takeover's message with a not-armed alert (final review, #2).
        coVerify(exactly = 0) { repository.connectVpn("srv-2", any()) }
        assertEquals(SessionCopy.VPN_TAKEN_OVER, (vpnManager.state.value as VpnState.Error).message)
        // The supervisor took it: a terminal give-up, the session no longer wanted.
        verify { prefs.sessionShouldBeUp = false }
    }

    @Test
    fun `a failure held by a rebuild that throws still reaches the supervisor`() = runTest {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        connectAndEstablish()
        coEvery { repository.connectVpn("srv-1", any()) } returns ApiResult.Error("timeout")
        // The settings rebuild's PQ key read fails — after the old tunnel died.
        every { prefs.quantumProtectionEnabled } returns true
        mockkObject(BirdoPqManager)
        val keyRead = CompletableDeferred<Unit>()
        coEvery { BirdoPqManager.getClientPublicKeyB64(context) } coAnswers {
            keyRead.await()
            throw IllegalStateException("keystore")
        }

        vpnManager.requestSettingsReapply()
        advanceTimeBy(1_500)
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        runCurrent()
        keyRead.complete(Unit)
        runCurrent()

        // The throw skipped the settle and the held Error was never seen: the
        // session sat dead in Error. Now the supervisor schedules its re-dial.
        assertTrue(vpnManager.state.value is VpnState.Reconnecting)
        quiesce()
    }

    @Test
    fun `a rebuild whose old tunnel dies during its connect takes today's path at once`() = runTest {
        connectAndEstablish()
        // The rebuild's /connect rides the tunnel that is about to die: no
        // answer is ever coming (the API's 45 s callTimeout in production).
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-123",
            )
        } coAnswers { awaitCancellation() }
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        // Today's teardown waits up to 5 s for the service's Disconnected
        // (nothing emits it here); far inside the 45 s the request would hold.
        advanceTimeBy(6_000)

        // No waiting out the timeout: the request is cut short and today's
        // path recovers now (final review, #4).
        assertTrue(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        coVerify(exactly = 1) { repository.connectVpn("srv-2", any()) }
        switch.await()
        quiesce()
    }

    @Test
    fun `a rebuild cut short while offline waits for the network, then re-dials`() = runTest {
        connectAndEstablish()
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-123",
            )
        } coAnswers { awaitCancellation() }
        // Offline, today's dial fails at once.
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Error("Couldn't reach BirdoVPN.", 0)

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        // The network drops under the switch; the old tunnel dies with it.
        onlineFlow.value = false
        runCurrent()
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        advanceTimeBy(6_000)
        switch.await()

        // Today's dial ran as a fresh user dial that "never connected": the
        // supervisor gave up and cleared the intent (round 6, P3-1). Now it
        // waits for the network instead.
        verify(exactly = 0) { prefs.sessionShouldBeUp = false }
        val waiting = vpnManager.state.value as VpnState.Reconnecting
        assertTrue(waiting.waitingForNetwork)

        // …and re-dials the session when the network returns.
        onlineFlow.value = true
        advanceTimeBy(6_000)
        coVerify(atLeast = 2) { repository.connectVpn("srv-1", any()) }
        quiesce()
    }

    /**
     * Round 7, item 4. When the offline branch skips today's dial, the switch
     * is over: what follows is the OLD session's wait and re-dial. [switching]
     * stayed true, so Home said "Switching server…" with a Cancel over it.
     * The caller gets an error (what puts the screen's selection back), and
     * the server it tapped never became the last server, which is what the
     * re-dial uses.
     */
    @Test
    fun `a switch cut short while offline stops showing as a switch`() = runTest {
        connectAndEstablish()
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-123",
            )
        } coAnswers { awaitCancellation() }
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Error("Couldn't reach BirdoVPN.", 0)

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        assertTrue("the switch shows as one while it runs", vpnManager.switching.value)
        onlineFlow.value = false
        runCurrent()
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        advanceTimeBy(6_000)
        val result = switch.await()

        assertTrue((vpnManager.state.value as VpnState.Reconnecting).waitingForNetwork)
        assertFalse("the re-dial is the old session's, not a switch", vpnManager.switching.value)
        assertTrue(result is ApiResult.Error)
        verify(exactly = 0) { prefs.rememberLastServer("srv-2", any()) }
        quiesce()
    }

    /**
     * Review of #463: the switch's /connect itself finds no network (no Error
     * held, the tunnel still shows Connected). Today's dial ran, failed at once
     * offline, and as a fresh user dial "never connected": the supervisor
     * gave the session up, the block kept and nothing re-dialling.
     */
    @Test
    fun `a switch whose request finds no network waits for it instead of giving the session up`() = runTest {
        connectAndEstablish()
        onlineFlow.value = false
        runCurrent()
        val offline = ApiResult.Error("No internet connection.", 0, app.birdo.vpn.data.repository.FailureReason.OFFLINE)
        rebuildAnswers(offline)
        coEvery { repository.connectVpn("srv-2", any()) } returns offline

        val result = vpnManager.connect("srv-2")
        advanceTimeBy(6_000)

        verify(exactly = 0) { prefs.sessionShouldBeUp = false }
        assertTrue((vpnManager.state.value as VpnState.Reconnecting).waitingForNetwork)
        assertFalse("the re-dial is the old session's, not a switch", vpnManager.switching.value)
        assertTrue(result is ApiResult.Error)
        // No doomed dial and no teardown while there is no network.
        coVerify(exactly = 0) { repository.connectVpn("srv-2", any()) }
        assertFalse(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)

        // …and the session is re-dialled when the network returns.
        onlineFlow.value = true
        advanceTimeBy(6_000)
        coVerify(exactly = 2) { repository.connectVpn("srv-1", any()) }
        quiesce()
    }

    @Test
    fun `a switch whose request finds no network while online still takes today's path`() = runTest {
        connectAndEstablish()
        rebuildAnswers(
            ApiResult.Error("No internet connection.", 0, app.birdo.vpn.data.repository.FailureReason.OFFLINE),
        )
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())

        vpnManager.connect("srv-2")

        // REVIEW-AND2-003 unchanged: online, no answer is the tunnel's fault.
        assertTrue(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        coVerify(exactly = 1) { repository.connectVpn("srv-2", any()) }
        quiesce()
    }

    /**
     * Review of #463: REAPPLY does not bump the intent generation, so a
     * settings change landing while a user's switch rode the live tunnel ran
     * a SECOND rebuild under the switch's generation — of the old server, on
     * the same old key — and took the rebuild hold from the first.
     */
    @Test
    fun `a settings change during a switch's live rebuild waits for the switch, then applies`() = runTest {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        connectAndEstablish()
        val switchRequest = CompletableDeferred<ApiResult<ConnectResponse>>()
        var rebuildsOfOldKey = 0
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-123",
            )
        } coAnswers {
            rebuildsOfOldKey++
            switchRequest.await()
        }
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-456",
            )
        } returns ApiResult.Error("The server is busy.", 502)

        // Tap a server; a settings change lands while its /connect is out.
        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        vpnManager.requestSettingsReapply()
        advanceTimeBy(5_000)
        assertEquals("one rebuild at a time", 1, rebuildsOfOldKey)

        switchRequest.complete(ApiResult.Success(rebuiltConfig()))
        runCurrent()
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED)
        runCurrent()
        assertTrue(switch.await() is ApiResult.Success)
        every { prefs.lastServerId } returns "srv-2"

        // Re-queued, not dropped: it applies to the session the switch left.
        advanceTimeBy(5_000)
        assertEquals(1, rebuildsOfOldKey)
        coVerify(exactly = 1) {
            repository.connectVpn(
                serverNodeId = "srv-2", deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-456",
            )
        }
        quiesce()
    }

    /**
     * Review of #472: the deferred reapply re-queued itself after whatever
     * dial was in flight when its wait ended. A newer switch during the wait
     * reads the new settings itself, and was rebuilt a second time once it
     * landed.
     */
    @Test
    fun `a deferred reapply is dropped when a newer switch supersedes the dial it waited for`() = runTest {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        // Any dial past the two below (a live rebuild or a fresh re-dial).
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = any(),
            )
        } returns ApiResult.Error("The server is busy.", 502)
        val firstRequest = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery { repository.connectVpn("srv-1", any()) } coAnswers { firstRequest.await() }
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())
        every { prefs.lastServerId } returns "srv-1"

        // A connect is out, and a settings change lands: it waits for the dial.
        val first = async { vpnManager.connect("srv-1") }
        runCurrent()
        vpnManager.requestSettingsReapply()
        advanceTimeBy(5_000)

        // The user taps another server: a newer intent, dialled with the new settings.
        every { prefs.lastServerId } returns "srv-2"
        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        firstRequest.complete(ApiResult.Success(makeConnectResponse()))
        first.await()
        // The switch first tears the half-built session down (a bounded wait), then dials.
        assertTrue(switch.await() is ApiResult.Success)
        serviceEmits(VpnState.Connected)
        runCurrent()
        assertEquals(VpnState.Connected, vpnManager.state.value)

        advanceTimeBy(10_000)
        // srv-2 was dialled once: no rebuild of the session the switch left.
        coVerify(exactly = 1) {
            repository.connectVpn(
                serverNodeId = "srv-2", deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = any(),
            )
        }
        quiesce()
    }

    /**
     * Second review of #474: a newer intent is not enough to drop the
     * deferred reapply. A switch the server refuses keeps the OLD session
     * (KEEP_OLD_SESSION), built before the change: dropping the reapply left
     * Quantum protection, or split tunnelling, shown ON over a tunnel
     * without it.
     */
    @Test
    fun `a deferred reapply survives a newer switch that kept the old session`() = runTest {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        connectAndEstablish()
        val firstSwitch = CompletableDeferred<ApiResult<ConnectResponse>>()
        var reapplyRebuilds = 0
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-123",
            )
        } coAnswers {
            when (firstArg<String>()) {
                "srv-2" -> firstSwitch.await()
                // Refused through the live tunnel: the old session is kept.
                "srv-3" -> ApiResult.Error("Couldn't reach BirdoVPN.", 0)
                // The settings reapply rebuilding the kept session.
                else -> {
                    reapplyRebuilds++
                    ApiResult.Error("The server is busy.", 502)
                }
            }
        }

        // A switch rides the live tunnel, and a settings change lands: it waits.
        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        vpnManager.requestSettingsReapply()
        advanceTimeBy(5_000)

        // A newer switch supersedes it, and is refused: the srv-1 session stays.
        val newer = vpnManager.connect("srv-3")
        assertTrue(newer is ApiResult.Error)
        firstSwitch.complete(ApiResult.Error("Couldn't reach BirdoVPN.", 0))
        switch.await()
        assertEquals(VpnState.Connected, vpnManager.state.value)
        assertEquals(0, reapplyRebuilds)

        advanceTimeBy(10_000)
        // Re-queued, not dropped: the kept session is rebuilt with the change.
        assertEquals(1, reapplyRebuilds)
        quiesce()
    }

    /** The other side: a newer switch whose live rebuild commits built a session with the change. */
    @Test
    fun `a deferred reapply is dropped when a newer switch commits a live rebuild`() = runTest {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        connectAndEstablish()
        val firstSwitch = CompletableDeferred<ApiResult<ConnectResponse>>()
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-123",
            )
        } coAnswers { if (firstArg<String>() == "srv-2") firstSwitch.await() else ApiResult.Success(rebuiltConfig()) }
        var rebuildsOfNewSession = 0
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = "key-456",
            )
        } coAnswers {
            rebuildsOfNewSession++
            ApiResult.Error("The server is busy.", 502)
        }

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        vpnManager.requestSettingsReapply()
        advanceTimeBy(5_000)

        // A newer switch rides the live tunnel and its new peer answers. The
        // cancelled first switch's /connect is still out, so the takeover waits
        // the bounded inline release window for its answer (A-M79).
        val newer = async { vpnManager.connect("srv-3") }
        advanceTimeBy(6_000)
        runCurrent()
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED)
        runCurrent()
        assertTrue(newer.await() is ApiResult.Success)
        every { prefs.lastServerId } returns "srv-3"
        firstSwitch.complete(ApiResult.Error("Couldn't reach BirdoVPN.", 0))
        switch.await()

        advanceTimeBy(10_000)
        // The committed session was built with the change: no second rebuild.
        assertEquals(0, rebuildsOfNewSession)
        quiesce()
    }

    @Test
    fun `a failure held during a rebuild that keeps the session is recovered after all`() = runTest {
        connectAndEstablish()
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))
        coEvery { repository.connectVpn("srv-1", any()) } returns ApiResult.Success(makeConnectResponse())

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()
        serviceEmits(VpnState.Error("Connection lost. Reconnecting…", FailureKind.DIED_AFTER_HANDSHAKE))
        runCurrent()
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.FAILED_BEFORE_SWAP)
        runCurrent()
        switch.await()
        advanceTimeBy(30_000)

        // Kept, but dead: the supervisor re-dials it.
        coVerify(atLeast = 2) { repository.connectVpn("srv-1", any()) }
        quiesce()
    }

    @Test
    fun `a server that cannot defer the live key takes today's teardown path`() = runTest {
        connectAndEstablish()
        rebuildAnswers(ApiResult.Success(makeConnectResponse(success = false).copy(rebuildRefused = "unknown-current-key")))
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())

        vpnManager.connect("srv-2")

        assertTrue(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        coVerify(exactly = 1) { repository.connectVpn("srv-2", any()) }
        quiesce()
    }

    @Test
    fun `a deferral that was not honoured gives the new key back before today's path`() = runTest {
        connectAndEstablish()
        rebuildAnswers(ApiResult.Success(rebuiltConfig(deferredKeyId = null)))
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())

        vpnManager.connect("srv-2")

        coVerify { repository.disconnectVpn("key-456") }
        assertTrue(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        quiesce()
    }

    @Test
    fun `Stealth is never rebuilt in place`() = runTest {
        connectAndEstablish()
        every { BirdoVpnService.stealthActive } returns true
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())

        vpnManager.connect("srv-2")

        assertFalse(BirdoVpnService.ACTION_LIVE_REBUILD in dispatchedActions)
        assertTrue(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        quiesce()
    }

    // ── A1-024: BirdoShield is never claimed for a tunnel that does not use it ──

    @Test
    fun `with Custom DNS on, the server is not told BirdoShield is on`() = runTest {
        every { prefs.dnsFilteringEnabled } returns true
        // The gate is on, so Custom DNS alone is what withholds the flag.
        every { prefs.dnsFilteringGateOn } returns true
        every { prefs.customDnsEnabled } returns true
        coEvery { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeConnectResponse())

        vpnManager.connect("srv-1")

        coVerify {
            repository.connectVpn(
                serverNodeId = "srv-1", deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = false, rebuildOf = any(),
            )
        }
    }

    // ── A1-031: "prefer Stealth" only after Stealth actually worked ─────────

    private fun emitTransportBlocked() {
        assertTrue(transportBlocked.tryEmit(Unit))
    }

    private suspend fun TestScope.dialThenFallBack() {
        every { prefs.lastServerId } returns "srv-1"
        coEvery { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeConnectResponse().copy(stealthEnabled = true))
        vpnManager.connect("srv-1")
        // The probe found no handshake on plain WireGuard.
        emitTransportBlocked()
        advanceTimeBy(6_000)
    }

    @Test
    fun `a stealth fallback that never connects does not steer the next 24 h onto Stealth`() = runTest {
        try {
            dialThenFallBack()
            // The server granted stealth, and then nothing handshaked.
            serviceEmits(VpnState.Error(SessionCopy.NO_TUNNEL, FailureKind.NEVER_ESTABLISHED))
            advanceTimeBy(70_000)

            verify(exactly = 0) { prefs.stealthPreferredSince = any() }
        } finally {
            quiesce()
        }
    }

    @Test
    fun `a stealth fallback that connects over Stealth is remembered`() = runTest {
        try {
            dialThenFallBack()
            every { BirdoVpnService.stealthActive } returns true
            serviceEmits(VpnState.Connected)
            advanceTimeBy(1_000)

            verify(exactly = 1) { prefs.stealthPreferredSince = any() }
        } finally {
            // A failed check must not leave a live session re-dialling forever
            // under runTest's final drain.
            quiesce()
        }
    }

    // ── REVIEW-AND-018 ──────────────────────────────────────────────────

    @Test
    fun `a settings change that ends a kill-switch-off session ends its intent too`() = runTest {
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } returns mockk(relaxed = true)
        every { prefs.killSwitchEnabled } returns false
        connectAndEstablish()
        // The server cannot rebuild in place, and the rebuild's fresh dial fails.
        rebuildAnswers(ApiResult.Success(makeConnectResponse(success = false).copy(rebuildRefused = "unknown-current-key")))
        coEvery { repository.connectVpn("srv-1", any()) } returns ApiResult.Error("timeout", 0)

        vpnManager.requestSettingsReapply()
        advanceTimeBy(60_000)

        // "Couldn't apply settings - disconnected." is the end of the session:
        // nothing (an app update, a reboot) may bring it back.
        assertTrue(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        verify { prefs.sessionShouldBeUp = false }
        quiesce()
    }

    /**
     * REVIEW-AND2-012: Quantum turned on while connected, and the server
     * answered the in-place rebuild with an error: the session is kept, and
     * nobody asked to switch — "Couldn't switch… previous location" misread it.
     */
    @Test
    fun `a settings change that keeps the session says so, not that a switch failed`() = runTest {
        val toasts = mutableListOf<String>()
        mockkStatic(android.widget.Toast::class)
        every { android.widget.Toast.makeText(any(), any<CharSequence>(), any()) } answers {
            toasts += secondArg<CharSequence>().toString()
            mockk(relaxed = true)
        }
        connectAndEstablish()
        rebuildAnswers(ApiResult.Error("The server is busy.", 502))

        vpnManager.requestSettingsReapply()
        advanceTimeBy(5_000)

        assertTrue("toasts: $toasts", "The server is busy. ${SessionCopy.CONNECTION_UNCHANGED}" in toasts)
        assertTrue(toasts.none { it.contains("switch") || it.contains("location") })
        assertEquals(VpnState.Connected, vpnManager.state.value)
        quiesce()
    }

    @Test
    fun `a headless start that needs the user publishes why and dials nothing`() = runTest {
        vpnManager.reportHeadlessBlocked(FailureKind.SIGN_IN_REQUIRED)
        advanceTimeBy(30 * 60_000L)

        val error = vpnManager.state.value as VpnState.Error
        assertEquals(FailureKind.SIGN_IN_REQUIRED, error.kind)
        assertEquals(SessionCopy.SESSION_EXPIRED, error.message)
        coVerify(exactly = 0) { repository.connectVpn(any(), any()) }
    }

    /**
     * REVIEW-AND2-002: the deletion's success now arrives while connected, and
     * the server has already revoked this device's peer. The tunnel comes down
     * on that success (A2-005), with no DELETE for a key the server removed and
     * no re-dial when the dead tunnel's own error lands afterwards.
     */
    @Test
    fun `a confirmed account deletion tears the session down without releasing or re-dialling`() = runTest {
        connectAndEstablish()

        vpnManager.onAccountDeleted()
        runCurrent()
        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        verify { prefs.sessionShouldBeUp = false }

        tunnelDies()
        advanceTimeBy(30 * 60_000L)
        coVerify(exactly = 0) { repository.disconnectVpn(any()) }
        coVerify(exactly = 0) { repository.sendHeartbeat(any(), true) }
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
    }

    @Test
    fun `sign-out waits for the server to release the slot`() = runTest {
        val gate = CompletableDeferred<Unit>()
        coEvery { repository.releasePeerForSignOut(any()) } coAnswers { gate.await() }

        val signOut = launch { vpnManager.disconnectForSignOut() }
        runCurrent()
        assertTrue(BirdoVpnService.ACTION_STOP in dispatchedActions)
        assertFalse("sign-out must not finish before the DELETE", signOut.isCompleted)

        gate.complete(Unit)
        runCurrent()
        assertTrue(signOut.isCompleted)
    }

    /**
     * MR-2532, owner decision 2026-11-24 ("never refresh at sign-out"): with
     * the tunnel up, the sign-out releases the session's peer through
     * releasePeerForSignOut (one DELETE, no refresh, skipped with an unusable
     * access token), never through disconnectVpn's refresh-and-retry. A plain
     * Disconnect keeps disconnectVpn.
     */
    @Test
    fun `a sign-out with the tunnel up releases the peer without the refreshing path`() = runTest {
        connectAndEstablish()

        vpnManager.disconnectForSignOut()
        runCurrent()

        coVerify(exactly = 1) { repository.releasePeerForSignOut("key-123") }
        coVerify(exactly = 0) { repository.disconnectVpn(any()) }
    }

    /**
     * MR-2613 (D-2, review of #475 / #666): the sign-out latches the
     * repository at its first step, before the teardown and the peer release,
     * so a dial or a heartbeat still out refreshes nothing during the
     * release's 10 s (BirdoRepository.beginSignOut).
     */
    @Test
    fun `a sign-out latches the repository before it releases the peer`() = runTest {
        connectAndEstablish()

        vpnManager.disconnectForSignOut()
        runCurrent()

        coVerifyOrder {
            repository.beginSignOut()
            repository.releasePeerForSignOut("key-123")
        }
    }

    @Test
    fun `a plain Disconnect still releases through disconnectVpn`() = runTest {
        connectAndEstablish()

        vpnManager.disconnect()
        runCurrent()

        coVerify(exactly = 1) { repository.disconnectVpn("key-123") }
        coVerify(exactly = 0) { repository.releasePeerForSignOut(any()) }
    }

    // ── A Disconnecting with nothing left to stop (1.4.40 on an S25) ─────
    //
    // Disconnect, sign out, sign in: Home said "Disconnecting…" with Connect
    // disabled until a force-stop. The sign-out's STOP reached a service with
    // nothing up, whose state went Disconnected → Disconnecting → Disconnected
    // on the tunnel executor. The collector (on Main) resumes after that round
    // trip, StateFlow hands it an unchanged value, and it sees nothing — which
    // is what serviceStateFlow staying put models here.

    /** Repro step 1: a session, ended by a Disconnect the service confirmed. */
    private suspend fun TestScope.connectThenDisconnect() {
        connectAndEstablish()
        vpnManager.disconnect()
        serviceEmits(VpnState.Disconnected)
        runCurrent()
        assertEquals(VpnState.Disconnected, vpnManager.state.value)
    }

    @Test
    fun `sign-out after a Disconnect ends Disconnected, not stuck on Disconnecting with Connect disabled`() = runTest {
        connectThenDisconnect()

        vpnManager.disconnectForSignOut()
        // The service ran the STOP; its state never changed, its stop count did.
        stopsCompleted.value++
        runCurrent()

        assertEquals(VpnState.Disconnected, vpnManager.state.value)
        // The tile acts on this state too: on Disconnecting every tap was ignored.
        assertEquals(
            QuickToggle.Action.CONNECT,
            QuickToggle.decide(
                state = vpnManager.state.value,
                killSwitchActive = false,
                signedIn = true,
                vpnPermissionGranted = true,
                consentAccepted = true,
                joinsResume = false,
            ),
        )
    }

    @Test
    fun `deleting the account with nothing up ends Disconnected, and Login shows no still-connected strip`() = runTest {
        // The second 1.4.40 repro: never connected, Profile → Delete Account.
        assertEquals(VpnState.Disconnected, vpnManager.state.value)

        vpnManager.onAccountDeleted()
        runCurrent()
        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        // The service ran the STOP; its state never changed, its stop count did.
        stopsCompleted.value++
        runCurrent()

        assertEquals(VpnState.Disconnected, vpnManager.state.value)
        // Disconnecting read "Your VPN is still connected." on the sign-in screen.
        assertNull(app.birdo.vpn.ui.navigation.loginVpnStripText(vpnManager.state.value, blocking = false))
        // The server removed the peer with the account: nothing to release.
        coVerify(exactly = 0) { repository.disconnectVpn(any()) }
    }

    // ── MR-2338: after a deletion the app showed the VPN as connected ────

    /**
     * MR-2338: the teardown follows the server's CONFIRMED erasure itself,
     * not a screen. It used to run from a nav-graph effect, which waits for
     * the activity to be started and composed: a deletion answered while the
     * app was in the background, or whose activity was gone, left the tunnel
     * up behind a signed-out app ("Your VPN is still connected." on Login).
     */
    @Test
    fun `a confirmed erasure ends the session with no screen involved`() = runTest {
        connectAndEstablish()

        accountErasures.value++
        runCurrent()

        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        assertEquals(VpnState.Disconnecting, vpnManager.state.value)
        verify { prefs.sessionShouldBeUp = false }
        serviceEmits(VpnState.Disconnected)
        stopsCompleted.value++
        runCurrent()
        advanceTimeBy(30 * 60_000L)

        assertEquals(VpnState.Disconnected, vpnManager.state.value)
        coVerify(exactly = 0) { repository.disconnectVpn(any()) }
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
    }

    /** The count a manager starts with is no erasure: only a new one ends a session. */
    @Test
    fun `a manager built after an erasure does not stop anything for it`() = runTest {
        accountErasures.value = 1
        dispatchedActions.clear()

        val later = VpnManager(context, repository, prefs, networkMonitor)
        runCurrent()

        assertFalse(BirdoVpnService.ACTION_STOP in dispatchedActions)
        assertEquals(VpnState.Disconnected, later.state.value)
    }

    /**
     * MR-2338, the connected case end to end: the service runs the STOP
     * (Connected → Disconnecting → Disconnected), and the app ends where a
     * sign-out ends: Disconnected, no "still connected" strip on Login, no
     * release for a peer the server already removed, no re-dial.
     */
    @Test
    fun `deleting the account while connected ends Disconnected, and Login shows no still-connected strip`() = runTest {
        connectAndEstablish()
        val extras = recordBooleanExtras()

        vpnManager.onAccountDeleted()
        runCurrent()
        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        // The same user-initiated STOP as a sign-out: it releases the kill switch.
        assertEquals(true, extras[BirdoVpnService.EXTRA_USER_INITIATED])
        assertEquals(VpnState.Disconnecting, vpnManager.state.value)

        serviceEmits(VpnState.Disconnecting)
        serviceEmits(VpnState.Disconnected)
        stopsCompleted.value++
        runCurrent()
        advanceTimeBy(30 * 60_000L)

        assertEquals(VpnState.Disconnected, vpnManager.state.value)
        assertNull(app.birdo.vpn.ui.navigation.loginVpnStripText(vpnManager.state.value, blocking = false))
        coVerify(exactly = 0) { repository.disconnectVpn(any()) }
        coVerify(exactly = 1) { repository.connectVpn(any(), any()) }
        verify { prefs.sessionShouldBeUp = false }
    }

    /**
     * MR-2338: a device that was only blocking (kill switch up, no tunnel)
     * gets the sign-out's STOP too, which takes the block down: the account
     * that owned the session is gone.
     */
    @Test
    fun `deleting the account while the kill switch blocks takes the block down like a sign-out`() = runTest {
        every { BirdoVpnService.killSwitchActive } returns true
        serviceEmits(VpnState.KillSwitchActive)
        runCurrent()
        val extras = recordBooleanExtras()

        vpnManager.onAccountDeleted()
        runCurrent()
        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        assertEquals(true, extras[BirdoVpnService.EXTRA_USER_INITIATED])

        // stopTunnel → deactivateKillSwitch, then Disconnected.
        every { BirdoVpnService.killSwitchActive } returns false
        serviceEmits(VpnState.Disconnected)
        stopsCompleted.value++
        runCurrent()

        assertEquals(VpnState.Disconnected, vpnManager.state.value)
        assertNull(app.birdo.vpn.ui.navigation.loginVpnStripText(vpnManager.state.value, vpnManager.isKillSwitchActive))
    }

    /**
     * MR-2338: a deletion clears what a Disconnect clears. The deleted
     * account's Home notices (a device conflict, Stealth not in the plan) and
     * the kill-switch warning outlived it into the next account on this
     * device, and a kept Stealth notice also changes how that account's
     * first switch is rebuilt (liveRebuildEligible).
     */
    @Test
    fun `a deletion clears the session's notices and the kill-switch warning, like a Disconnect`() = runTest {
        every { prefs.stealthModeEnabled } returns true
        coEvery { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(
                makeConnectResponse().copy(
                    stealthEnabled = false,
                    stealthUnavailableReason = "entitlement",
                    deviceNotice = app.birdo.vpn.data.model.DeviceNotice(
                        "device_limit_conflict", "Other devices kept taking this connection.", "/dashboard/devices",
                    ),
                ),
            )
        vpnManager.connect("srv-1")
        serviceEmits(VpnState.Connected)
        runCurrent()
        assertEquals(SessionCopy.STEALTH_NOT_IN_PLAN, vpnManager.stealthNotice.value)
        assertNotNull(vpnManager.deviceNotice.value)
        val field = BirdoVpnService::class.java.getDeclaredField("_killSwitchNotArmedFlow")
        field.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        val notArmed = field.get(null) as MutableStateFlow<String?>
        notArmed.value = SessionCopy.KILL_SWITCH_NOT_ARMED
        try {
            vpnManager.onAccountDeleted()
            runCurrent()

            assertNull(vpnManager.stealthNotice.value)
            assertNull(vpnManager.deviceNotice.value)
            assertNull(BirdoVpnService.killSwitchNotArmedFlow.value)
        } finally {
            notArmed.value = null
        }
        serviceEmits(VpnState.Disconnected)
        stopsCompleted.value++
        runCurrent()
    }

    @Test
    fun `a Disconnecting whose STOP never reaches the service ends within the watchdog bound`() = runTest {
        connectThenDisconnect()
        // Android refuses the start (a background start): no service runs, so
        // nothing is published and no stop is counted.
        every { BirdoVpnService.running } returns false
        every { context.startForegroundService(any()) } throws IllegalStateException("startForegroundService() not allowed")

        vpnManager.disconnectForSignOut()
        assertEquals(VpnState.Disconnecting, vpnManager.state.value)

        advanceTimeBy(15_001) // DISCONNECT_STUCK_TIMEOUT_MS
        assertEquals(VpnState.Disconnected, vpnManager.state.value)
        assertNull(vpnManager.connectedServer.value)
    }

    @Test
    fun `a Disconnect of a live tunnel still waits for the service, and nothing cuts its teardown short`() = runTest {
        connectAndEstablish()

        vpnManager.disconnect()
        assertEquals(BirdoVpnService.ACTION_STOP, dispatchedActions.last())
        assertEquals(VpnState.Disconnecting, vpnManager.state.value)

        // A count from some earlier stop: the service still reports the live
        // tunnel, so Disconnecting holds.
        stopsCompleted.value++
        runCurrent()
        assertEquals(VpnState.Disconnecting, vpnManager.state.value)
        // The tunnel is still coming down: no verdict inside the bound.
        advanceTimeBy(14_000)
        assertEquals(VpnState.Disconnecting, vpnManager.state.value)

        serviceEmits(VpnState.Disconnected)
        stopsCompleted.value++
        runCurrent()
        assertEquals(VpnState.Disconnected, vpnManager.state.value)
        // The watchdog, when its time comes, finds nothing to end.
        advanceTimeBy(2_000)
        assertEquals(VpnState.Disconnected, vpnManager.state.value)
    }

    // ── P2-2: the not-armed warning ends with the user's Disconnect ──────

    @Test
    fun `a user Disconnect clears the kill-switch warning at once`() = runTest {
        val field = BirdoVpnService::class.java.getDeclaredField("_killSwitchNotArmedFlow")
        field.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        val notArmed = field.get(null) as MutableStateFlow<String?>
        notArmed.value = SessionCopy.KILL_SWITCH_NOT_ARMED
        try {
            vpnManager.disconnect()

            // Not only when the service's stop lands: Home must not keep
            // saying it over the user's own Disconnect.
            assertNull(BirdoVpnService.killSwitchNotArmedFlow.value)
        } finally {
            notArmed.value = null
        }
    }

    // ── Stealth on a plan without it (review of #463, P1 on main) ────────

    /** The boolean extras of every Intent VpnManager builds. */
    private fun recordBooleanExtras(): MutableMap<String, Boolean> {
        val extras = mutableMapOf<String, Boolean>()
        every { anyConstructed<Intent>().putExtra(any<String>(), any<Boolean>()) } answers {
            extras[firstArg()] = secondArg()
            self as Intent
        }
        return extras
    }

    @Test
    fun `the stored Stealth setting is asked for, whatever a stale plan says`() = runTest {
        // Re-upgraded on the web while the app slept: lastKnownPlan still says
        // RECON. The server is the one fresh authority on the plan.
        every { prefs.stealthModeEnabled } returns true
        every { prefs.lastKnownPlan } returns "RECON"
        val extras = recordBooleanExtras()
        coEvery { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeConnectResponse().copy(stealthEnabled = true, xrayEndpoint = "203.0.113.7:443"))

        vpnManager.connect("srv-1")

        // A plan gate here dialled direct, with no notice, a user who had
        // just paid for Stealth (second review of #463, N4).
        coVerify { repository.connectVpn(serverNodeId = "srv-1", deviceName = any(), stealthMode = true, fallbackReason = any(), quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(), dnsFiltering = any(), rebuildOf = any()) }
        assertEquals(true, extras[BirdoVpnService.EXTRA_STEALTH_REQUESTED])
        assertNull(vpnManager.stealthNotice.value)
    }

    @Test
    fun `a Stealth request the server turns down for the plan connects, and Home is told`() = runTest {
        // A downgraded user: the stored setting is still on (nothing clears
        // it), the dial asks, and the backend connects it WITHOUT Stealth
        // (birdo-web vpn.service.ts).
        every { prefs.stealthModeEnabled } returns true
        every { prefs.lastKnownPlan } returns "RECON"
        val extras = recordBooleanExtras()
        coEvery { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeConnectResponse().copy(stealthEnabled = false, stealthUnavailableReason = "entitlement"))

        val result = vpnManager.connect("srv-1")

        assertTrue(result is ApiResult.Success)
        assertEquals(true, extras[BirdoVpnService.EXTRA_STEALTH_REQUESTED])
        assertEquals(SessionCopy.STEALTH_NOT_IN_PLAN, vpnManager.stealthNotice.value)

        vpnManager.disconnect()
        assertNull(vpnManager.stealthNotice.value)
    }

    @Test
    fun `a Multi-Hop dial carries the server's Stealth downgrade to the service and to Home`() = runTest {
        every { prefs.stealthModeEnabled } returns true
        coEvery { repository.connectMultiHop(any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeMultiHopResponse().copy(stealthEnabled = false, stealthUnavailableReason = "entitlement"))

        val result = vpnManager.connectMultiHop("de-1", "nl-1")

        assertTrue(result is ApiResult.Success)
        // toConnectResponse() dropped the reason: the service then read the
        // downgrade as "not granted" and refused (second review of #463, N8).
        verify { BirdoVpnService.setConfig(match { it.stealthUnavailableReason == "entitlement" }) }
        assertEquals(SessionCopy.STEALTH_NOT_IN_PLAN, vpnManager.stealthNotice.value)
    }

    /**
     * MR-2597: the Multi-Hop reply is the entry connect's, tag included.
     * Dropped in toConnectResponse(), the service would take the no-tag path
     * and skip the key confirmation on every Multi-Hop dial.
     */
    @Test
    fun `a Multi-Hop dial carries the server's key-confirmation tag to the service`() = runTest {
        val tag = JsonPrimitive("nJf8o9y9n4F0AKjeSKygLe/85pgTims9W+1jwQ3y+Tk=")
        coEvery { repository.connectMultiHop(any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeMultiHopResponse().copy(pqKeyConfirmTag = tag))

        val result = vpnManager.connectMultiHop("de-1", "nl-1")

        assertTrue(result is ApiResult.Success)
        verify { BirdoVpnService.setConfig(match { it.pqKeyConfirmTag == tag }) }
    }

    // ── NEW-5: a downgraded user's way out ───────────────────────────────

    /** Connected on a dial the server answered "Stealth is not in your plan". */
    private suspend fun TestScope.connectDowngraded() {
        every { prefs.stealthModeEnabled } returns true
        every { prefs.lastServerId } returns "srv-1"
        coEvery { repository.connectVpn(any(), any(), any(), any(), any(), any(), any(), any(), any()) } returns
            ApiResult.Success(makeConnectResponse().copy(stealthEnabled = false, stealthUnavailableReason = "entitlement"))
        vpnManager.connect("srv-1")
        serviceEmits(VpnState.Connected)
        runCurrent()
        assertEquals(SessionCopy.STEALTH_NOT_IN_PLAN, vpnManager.stealthNotice.value)
    }

    @Test
    fun `a downgraded session's switch still rides the live rebuild`() = runTest {
        connectDowngraded()
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))

        val switch = async { vpnManager.connect("srv-2") }
        runCurrent()

        // Its stored Stealth setting made it "Stealth-wanted", so every switch
        // went through the legacy teardown: a blackout each time.
        assertTrue(BirdoVpnService.ACTION_LIVE_REBUILD in dispatchedActions)
        assertFalse(BirdoVpnService.ACTION_SWITCH_TEARDOWN in dispatchedActions)
        BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED)
        runCurrent()
        switch.await()
        quiesce()
    }

    @Test
    fun `a change of the stored Stealth setting ends the notice and its hold on rebuilds`() = runTest {
        connectDowngraded()

        // The user turns Stealth back on in Settings (re-upgraded, say).
        every { prefs.stealthModeEnabled } returns true
        vpnManager.onStealthSettingChanged()

        // The notice described the old request; kept, it decided rebuild
        // eligibility for the rest of the session (final review, #5).
        assertNull(vpnManager.stealthNotice.value)
        rebuildAnswers(ApiResult.Success(rebuiltConfig()))
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse())
        vpnManager.connect("srv-2")
        // Stealth wanted again: today's path, as for any Stealth session.
        assertFalse(BirdoVpnService.ACTION_LIVE_REBUILD in dispatchedActions)
        quiesce()
    }

    // ── A-M79: two dials never overlap ───────────────────────────────

    @Test
    fun `a second connect cancels and outwaits the first, so two dials are never alive at once`() = runTest {
        // The /connect itself is not aborted by the cancel (its answer is still
        // wanted, to release the session it minted), so what must never overlap
        // is the DIALS: the first dial has ended before the second one's request.
        lateinit var first: kotlinx.coroutines.Deferred<ApiResult<ConnectResponse>>
        var firstEndedBeforeSecondRequest: Boolean? = null
        coEvery { repository.connectVpn(any(), any()) } coAnswers {
            if (firstArg<String>() == "srv-2") {
                firstEndedBeforeSecondRequest = first.isCompleted
                ApiResult.Success(makeConnectResponse().copy(keyId = "key-2"))
            } else {
                delay(20_000)
                ApiResult.Success(makeConnectResponse())
            }
        }

        try {
            first = async { vpnManager.connect("srv-1") }
            advanceTimeBy(2_500)
            val second = async { vpnManager.connect("srv-2") }
            advanceTimeBy(40_000)
            runCurrent()

            assertEquals("the second dial's request went out while the first dial was alive", true, firstEndedBeforeSecondRequest)
            val firstResult = first.await()
            assertTrue(firstResult is ApiResult.Error && firstResult.message == VpnManager.SUPERSEDED)
            assertTrue(second.await() is ApiResult.Success)
        } finally {
            quiesce()
        }
    }

    // ── A-M79: a dial cancelled after its /connect succeeded releases that session ──

    /** A backend for a 1-device plan: a second concurrent session is refused until the first is released. */
    private class OneDeviceBackend {
        val active = mutableSetOf<String>()
        val released = mutableListOf<String?>()
        var minted = 0
    }

    private fun oneDeviceBackend(latencyMs: Long): OneDeviceBackend {
        val backend = OneDeviceBackend()
        coEvery { repository.connectVpn(any(), any()) } coAnswers {
            if (backend.active.isNotEmpty()) {
                ApiResult.Error("Device limit reached", 403)
            } else {
                val key = "key-${++backend.minted}"
                backend.active += key // the server has the session the moment it accepts
                delay(latencyMs) // ...and the answer takes this long to reach the phone
                ApiResult.Success(makeConnectResponse().copy(keyId = key))
            }
        }
        coEvery { repository.disconnectVpn(any()) } coAnswers {
            backend.released += firstArg<String?>()
            backend.active.removeAll(listOfNotNull(firstArg<String?>()).toSet())
            ApiResult.Success(Unit)
        }
        return backend
    }

    @Test
    fun `free plan - a dial cancelled after its connect succeeded releases that session before the next connect`() = runTest {
        val backend = oneDeviceBackend(latencyMs = 4_000)
        try {
            val first = async { vpnManager.connect("srv-1") }
            advanceTimeBy(1_000) // the server has minted key-1; the answer is still on its way
            val second = async { vpnManager.connect("srv-2") }
            advanceTimeBy(60_000)
            runCurrent()

            val firstResult = first.await()
            assertTrue(firstResult is ApiResult.Error && firstResult.message == VpnManager.SUPERSEDED)
            val secondResult = second.await()
            assertTrue("the next /connect was refused: $secondResult", secondResult is ApiResult.Success)
            // Released exactly once, with ITS id, and never the new dial's.
            // (A keyless teardown call is the session's own and is not the point.)
            assertEquals(listOf("key-1"), backend.released.filterNotNull())
            assertEquals(setOf("key-2"), backend.active)
        } finally {
            quiesce()
        }
    }

    @Test
    fun `a dial cancelled while its connect never answers releases nothing`() = runTest {
        coEvery { repository.connectVpn("srv-1", any()) } coAnswers { awaitCancellation() }
        coEvery { repository.connectVpn("srv-2", any()) } returns ApiResult.Success(makeConnectResponse().copy(keyId = "key-2"))
        try {
            val first = async { vpnManager.connect("srv-1") }
            advanceTimeBy(1_000)
            val second = async { vpnManager.connect("srv-2") }
            advanceTimeBy(30_000)
            runCurrent()

            assertTrue(second.await() is ApiResult.Success)
            first.await()
            // No session id exists for the first dial, so none is released (a
            // keyless teardown call is the session's own and is not the point).
            coVerify(exactly = 0) { repository.disconnectVpn(match { it != null }) }
        } finally {
            quiesce()
        }
    }

    // ── A-M79: a live rebuild mints a NEW key; a cancelled dial must not orphan it ──

    /** A 1-device plan that lets a rebuild hold the old and the new key (2 at most), nothing more. */
    private class RebuildBackend(val oldKey: String) {
        val active = mutableSetOf(oldKey)
        val released = mutableListOf<String?>()
        var nextKey = 456
        val minted = mutableListOf<String>()
    }

    private fun rebuildBackend(latencyMs: Long): RebuildBackend {
        val backend = RebuildBackend("key-123")
        coEvery {
            repository.connectVpn(
                serverNodeId = any(), deviceName = any(), stealthMode = any(), fallbackReason = any(),
                quantumProtection = any(), pqClientPublicKey = any(), integrityToken = any(),
                dnsFiltering = any(), rebuildOf = any(),
            )
        } coAnswers {
            val rebuildOf = arg<String?>(8)
            if (backend.active.size >= 2) {
                ApiResult.Error("Device limit reached", 403)
            } else {
                val key = "key-${backend.nextKey++}"
                backend.active += key // the server has the new session the moment it accepts
                backend.minted += key
                delay(latencyMs) // ...and the answer takes this long to reach the phone
                ApiResult.Success(makeConnectResponse().copy(keyId = key, deferredKeyId = rebuildOf))
            }
        }
        coEvery { repository.disconnectVpn(any()) } coAnswers {
            backend.released += firstArg<String?>()
            backend.active.removeAll(listOfNotNull(firstArg<String?>()).toSet())
            ApiResult.Success(Unit)
        }
        return backend
    }

    @Test
    fun `a switch cancelled during its rebuild connect releases the NEW key once, never the old, and the next dial succeeds`() = runTest {
        connectAndEstablish()
        val backend = rebuildBackend(latencyMs = 4_000)
        try {
            val first = async { vpnManager.connect("srv-2") }
            advanceTimeBy(1_000) // the server has minted key-456; its answer is still on its way
            val second = async { vpnManager.connect("srv-3") }
            advanceTimeBy(30_000) // second's own rebuild answers, and its swap goes to the service
            runCurrent()

            // Before anything settles the second swap: only the orphan was released.
            assertEquals(listOf("key-456"), backend.released.filterNotNull())
            assertFalse("the old key was released by the cancel", "key-123" in backend.released)
            BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED)
            runCurrent()

            val firstResult = first.await()
            assertTrue(firstResult is ApiResult.Error && firstResult.message == VpnManager.SUPERSEDED)
            val secondResult = second.await()
            assertTrue("the next rebuild was refused: $secondResult", secondResult is ApiResult.Success)
            // Exactly once with the orphan's id; the old key goes only by the usual post-swap release.
            assertEquals(1, backend.released.count { it == "key-456" })
            assertEquals(listOf("key-456", "key-123"), backend.released.filterNotNull())
        } finally {
            quiesce()
        }
    }

    @Test
    fun `a switch cancelled after its swap went to the service releases no key until the swap settles`() = runTest {
        connectAndEstablish()
        val backend = rebuildBackend(latencyMs = 0)
        try {
            val first = async { vpnManager.connect("srv-2") }
            runCurrent() // answered; the swap is with the service, which has not answered
            assertTrue(BirdoVpnService.ACTION_LIVE_REBUILD in dispatchedActions)
            val second = async { vpnManager.connect("srv-3") }
            advanceTimeBy(10_000)
            runCurrent()

            // The cancel waits out the shielded swap and touches no key meanwhile.
            assertTrue(backend.released.filterNotNull().isEmpty())
            BirdoVpnService.completeLiveRebuild(1L, LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED)
            // The second dial's own swap is never answered here: it times out.
            advanceTimeBy(120_000)
            runCurrent()
            first.await()
            second.await()
        } finally {
            quiesce()
        }
    }
}
