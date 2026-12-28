package app.birdo.vpn.service

import android.app.KeyguardManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.ParcelFileDescriptor
import app.birdo.vpn.data.auth.TokenManager
import app.birdo.vpn.data.model.ConnectResponse
import app.birdo.vpn.data.preferences.AppPreferences
import app.birdo.vpn.utils.FaultReporter
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.every
import io.mockk.just
import io.mockk.mockk
import io.mockk.mockkConstructor
import io.mockk.mockkObject
import io.mockk.mockkStatic
import io.mockk.Runs
import io.mockk.spyk
import io.mockk.unmockkAll
import io.mockk.verify
import io.mockk.verifyOrder
import kotlinx.coroutines.launch
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * BirdoVpnService's lifecycle, driven on a bare instance (android.jar stubs
 * are non-throwing here, as in KillSwitchOrderingTest) with the framework
 * seams mocked: the notification manager, the preferences, VpnManager behind
 * the Hilt entry point, and VpnService.Builder.
 */
class BirdoVpnServiceLifecycleTest {

    private companion object {
        const val OWN_PACKAGE = "app.birdo.vpn"
        // Fixture keys: 32 bytes of 0x01 / 0x02. Valid WireGuard key shapes
        // with no entropy, so no secret scanner mistakes them for real keys.
        const val PRIVATE_KEY = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="
        const val SERVER_KEY = "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI="
    }

    private lateinit var service: BirdoVpnService
    private lateinit var prefs: AppPreferences
    private lateinit var notifications: VpnNotificationManager
    private lateinit var manager: VpnManager
    private lateinit var tokens: TokenManager

    @Before
    fun setup() {
        mockkConstructor(VpnService.Builder::class)
        val builder = { self: Any -> self as VpnService.Builder }
        every { anyConstructed<VpnService.Builder>().setSession(any()) } answers { builder(self) }
        every { anyConstructed<VpnService.Builder>().setMtu(any()) } answers { builder(self) }
        every { anyConstructed<VpnService.Builder>().setMetered(any()) } answers { builder(self) }
        every { anyConstructed<VpnService.Builder>().setUnderlyingNetworks(any()) } answers { builder(self) }
        every { anyConstructed<VpnService.Builder>().addAddress(any<String>(), any()) } answers { builder(self) }
        every { anyConstructed<VpnService.Builder>().addRoute(any<String>(), any()) } answers { builder(self) }
        every { anyConstructed<VpnService.Builder>().addDnsServer(any<String>()) } answers { builder(self) }
        every { anyConstructed<VpnService.Builder>().addDnsServer(any<java.net.InetAddress>()) } answers { builder(self) }
        every { anyConstructed<VpnService.Builder>().setBlocking(any()) } answers { builder(self) }
        every { anyConstructed<VpnService.Builder>().addDisallowedApplication(any()) } answers { builder(self) }
        every { anyConstructed<VpnService.Builder>().establish() } returns mockk<ParcelFileDescriptor>(relaxed = true)

        mockkObject(WgNative)
        every { WgNative.turnOff(any()) } just Runs

        mockkStatic(VpnService::class)
        every { VpnService.prepare(any()) } returns null

        prefs = mockk(relaxed = true)
        notifications = mockk(relaxed = true)
        manager = mockk(relaxed = true)
        tokens = mockk(relaxed = true)
        every { manager.connectHeadless(any()) } returns true
        every { manager.state } returns kotlinx.coroutines.flow.MutableStateFlow(VpnState.Disconnected)
        every { manager.switching } returns kotlinx.coroutines.flow.MutableStateFlow(false)
        every { manager.sessionExpired } returns kotlinx.coroutines.flow.MutableStateFlow(false)
        every { manager.activeMultiHopRoute } returns null

        // A spy, so the stub's null getApplicationContext() can be answered.
        service = spyk(BirdoVpnService())
        every { service.applicationContext } returns mockk(relaxed = true)
        every { service.packageName } returns OWN_PACKAGE
        setLazy("notifManager", notifications)
        setLazy("appPrefs", prefs)
        val entryPoint = mockk<VpnManagerEntryPoint> {
            every { vpnManager() } returns manager
            every { tokenManager() } returns tokens
        }
        service.entryPointProvider = { entryPoint }
        // The spy copied the original's lazy, which would ask the original's provider.
        setLazy("entryPoint", entryPoint)
        // No main looper here: alert writes run where they are handed over.
        service.onMain = { block -> block() }
    }

    @After
    fun tearDown() {
        unmockkAll()
        setKillSwitchEnabled(true)
        val updateState = BirdoVpnService.Companion::class.java
            .getDeclaredMethod("updateState", VpnState::class.java)
        updateState.isAccessible = true
        updateState.invoke(BirdoVpnService.Companion, VpnState.Disconnected)
        // Companion flows are compiled onto the outer class; a tunnel this
        // class brought up must not leak into the next test class.
        mapOf(
            "_killSwitchActiveFlow" to false,
            "_connectedServerFlow" to null,
            "_connectedSinceFlow" to 0L,
            "_publicIpFlow" to null,
            "_rxBytesFlow" to 0L,
            "_txBytesFlow" to 0L,
            "_stealthActiveFlow" to false,
            "_quantumActiveFlow" to false,
            "_killSwitchNotArmedFlow" to null,
        ).forEach { (name, initial) ->
            val flowField = BirdoVpnService::class.java.getDeclaredField(name)
            flowField.isAccessible = true
            @Suppress("UNCHECKED_CAST")
            (flowField.get(null) as kotlinx.coroutines.flow.MutableStateFlow<Any?>).value = initial
        }
    }

    /** Kotlin compiles `by lazy` to a `<name>$delegate` field holding the Lazy. */
    private fun setLazy(name: String, value: Any) {
        val field = BirdoVpnService::class.java.getDeclaredField("$name\$delegate")
        field.isAccessible = true
        field.set(service, lazyOf(value))
    }

    private fun field(name: String): Any? {
        val f = BirdoVpnService::class.java.getDeclaredField(name)
        f.isAccessible = true
        return f.get(service)
    }

    private fun setField(name: String, value: Any) {
        val f = BirdoVpnService::class.java.getDeclaredField(name)
        f.isAccessible = true
        f.set(service, value)
    }

    private fun waitFor(what: String, condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 3_000
        while (!condition()) {
            assertTrue("timed out waiting for $what", System.currentTimeMillis() < deadline)
            Thread.sleep(10)
        }
    }

    private fun intentWith(action: String?): Intent = mockk(relaxed = true) {
        every { this@mockk.action } returns action
    }

    // ── A1-014: Always-on ────────────────────────────────────────────────

    @Test
    fun `an Always-on start arms the block first, then connects headlessly, once`() {
        every { prefs.killSwitchEnabled } returns true
        every { prefs.sessionShouldBeUp } returns false
        every { prefs.hasAcceptedCurrentConsent } returns true
        every { tokens.isLoggedIn() } returns true

        val result = service.onStartCommand(intentWith(VpnService.SERVICE_INTERFACE), 0, 1)

        // Not sticky any more: see the next section.
        assertEquals(Service.START_NOT_STICKY, result)
        verify(exactly = 1) { manager.connectHeadless(SystemStartKind.ALWAYS_ON) }
        waitFor("the block") { BirdoVpnService.killSwitchActive }
        // The foreground notification of a start that connects says Connecting
        // because it IS connecting — never for a start that connects nothing.
        verify { notifications.buildForegroundNotification(state = VpnState.Connecting, body = any(), killSwitchActive = true) }
    }

    @Test
    fun `a signed-out Always-on start keeps the block and says why instead of connecting`() {
        every { prefs.killSwitchEnabled } returns true
        every { prefs.hasAcceptedCurrentConsent } returns true
        every { tokens.isLoggedIn() } returns false

        service.onStartCommand(intentWith(VpnService.SERVICE_INTERFACE), 0, 1)

        verify(exactly = 0) { manager.connectHeadless(any()) }
        verify(exactly = 1) { manager.reportHeadlessBlocked(FailureKind.SIGN_IN_REQUIRED) }
        waitFor("the block") { BirdoVpnService.killSwitchActive }
    }

    // ── MR-948: a start that Android refuses is told once ────────────────

    /** A session that was wanted, and an earlier refusal the user was told about. */
    private fun toldOfARefusal() {
        every { prefs.sessionShouldBeUp } returns true
        every { prefs.hasAcceptedCurrentConsent } returns true
        every { tokens.isLoggedIn() } returns true
        every { prefs.startRefusalTold } returns true
    }

    @Test
    fun `MR-948 a system start that Android refuses goes through the once-only alert`() {
        toldOfARefusal()
        // Android 12+ to an app in the background: ForegroundServiceStartNotAllowedException, an IllegalStateException.
        every { service.startForeground(any(), any()) } throws IllegalStateException("startForeground not allowed")

        service.onStartCommand(intentWith(BirdoVpnService.ACTION_RESUME_SESSION), 0, 1)

        verify(exactly = 1) { notifications.postStartRefused(prefs) }
        verify(exactly = 0) { notifications.postAlert(any(), any()) }
        // Nothing ran, so nothing makes the next refusal news.
        verify(exactly = 0) { prefs.startRefusalTold = any() }
    }

    @Test
    fun `MR-948 a start that runs makes the next refusal news again`() {
        toldOfARefusal()

        service.onStartCommand(intentWith(BirdoVpnService.ACTION_RESUME_SESSION), 0, 1)

        verify { prefs.startRefusalTold = false }
        verify(exactly = 0) { notifications.postStartRefused(any()) }
    }

    @Test
    fun `a sticky restart with nothing wanted and the kill switch off stops without a trace`() {
        every { prefs.killSwitchEnabled } returns false
        every { prefs.sessionShouldBeUp } returns false

        val result = service.onStartCommand(null, 0, 1)

        assertEquals(Service.START_NOT_STICKY, result)
        verify(exactly = 0) { manager.connectHeadless(any()) }
        verify(exactly = 0) { anyConstructed<VpnService.Builder>().establish() }
    }

    @Test
    fun `an app update restores a session the user wanted`() {
        every { prefs.killSwitchEnabled } returns false
        every { prefs.sessionShouldBeUp } returns true
        every { prefs.hasAcceptedCurrentConsent } returns true
        every { tokens.isLoggedIn() } returns true

        service.onStartCommand(intentWith(BirdoVpnService.ACTION_HEADLESS_CONNECT), 0, 1)

        verify(exactly = 1) { manager.connectHeadless(SystemStartKind.PACKAGE_REPLACED) }
    }

    // ── Process death (live, API 35, 2026-09-30) ────────────────────────

    @Test
    fun `a new process that finds the session dead resumes it, block first, saying Reconnecting`() {
        every { prefs.killSwitchEnabled } returns true
        every { prefs.sessionShouldBeUp } returns true
        every { prefs.hasAcceptedCurrentConsent } returns true
        every { tokens.isLoggedIn() } returns true

        val result = service.onStartCommand(intentWith(BirdoVpnService.ACTION_RESUME_SESSION), 0, 1)

        assertEquals(Service.START_NOT_STICKY, result)
        verify(exactly = 1) { manager.connectHeadless(SystemStartKind.PROCESS_RESTART) }
        waitFor("the block") { BirdoVpnService.killSwitchActive }
        // The dead process's "Protected" is replaced from the first frame.
        verify {
            notifications.buildForegroundNotification(
                state = VpnState.Reconnecting(1),
                body = any(),
                killSwitchActive = true,
            )
        }
    }

    @Test
    fun `no command asks Android to restart a dead service with a stale notification`() {
        // START_STICKY bought no restart on API 35 and kept the dead service's
        // "Protected" notification on screen; BirdoApp resumes instead.
        listOf(
            BirdoVpnService.ACTION_UPDATE_SETTINGS,
            BirdoVpnService.ACTION_USER_RECONNECT,
            BirdoVpnService.ACTION_RELEASE_BLOCK,
        ).forEach { action ->
            assertEquals(action, Service.START_NOT_STICKY, service.onStartCommand(intentWith(action), 0, 1))
        }
    }

    @Test
    fun `a second system start while the first one's session is in flight changes nothing`() {
        every { prefs.killSwitchEnabled } returns true
        every { prefs.sessionShouldBeUp } returns true
        every { prefs.hasAcceptedCurrentConsent } returns true
        every { tokens.isLoggedIn() } returns true
        every { manager.sessionInProgress() } returns true
        val generation = field("transitionGen") as AtomicLong
        val before = generation.get()

        service.onStartCommand(intentWith(VpnService.SERVICE_INTERFACE), 0, 1)

        // REVIEW-AND-022: no second block arm to supersede the first dial.
        assertEquals(before, generation.get())
        verify(exactly = 0) { manager.connectHeadless(any()) }
        verify(exactly = 0) { anyConstructed<VpnService.Builder>().establish() }
    }

    @Test
    fun `releasing the block of a session nobody wants any more stops the service`() {
        every { prefs.sessionShouldBeUp } returns false
        BirdoVpnService::class.java.getDeclaredMethod("handleReleaseBlock").apply { isAccessible = true }.invoke(service)
        // REVIEW-AND-004: it used to stay foreground, and come back after a
        // process kill as a block nobody asked for.
        verify(exactly = 1) { service.stopSelfResult(any()) }

        every { prefs.sessionShouldBeUp } returns true
        BirdoVpnService::class.java.getDeclaredMethod("handleReleaseBlock").apply { isAccessible = true }.invoke(service)
        // A spent budget keeps the process for the cooldown's re-dial.
        verify(exactly = 1) { service.stopSelfResult(any()) }
    }

    @Test
    fun `Android's lockdown is read on every command, not only at a system start`() {
        every { service.isLockdownEnabled } returns true
        service.onStartCommand(intentWith(BirdoVpnService.ACTION_UPDATE_SETTINGS), 0, 1)
        assertTrue(BirdoVpnService.lockdownActive)

        // The user turned "Block connections without VPN" off; no system start follows.
        every { service.isLockdownEnabled } returns false
        service.onStartCommand(intentWith(BirdoVpnService.ACTION_RELEASE_BLOCK), 0, 1)
        // REVIEW-AND-005: a give-up must not claim Android still blocks.
        assertFalse(BirdoVpnService.lockdownActive)
    }

    // ── A1-009: the notification's Disconnect goes through VpnManager ────

    @Test
    fun `the notification's Disconnect asks VpnManager, it does not stop the tunnel itself`() {
        service.onStartCommand(intentWith(BirdoVpnService.ACTION_USER_DISCONNECT), 0, 1)
        verify(exactly = 1) { manager.requestDisconnect() }
    }

    // ── MR-1725: no Disconnect / Stop blocking from a locked Android 10/11 ──

    @Test
    fun `on Android 10 and 11 a Disconnect tap from a locked device changes nothing until it is unlocked`() {
        // setAuthenticationRequired is a no-op below API 31, so the tap really
        // does arrive from the lock screen there. Build.VERSION.SDK_INT is 0 on
        // these android.jar stubs: an old release, as far as the code can tell.
        val keyguard = mockk<KeyguardManager>()
        every { service.getSystemService(Context.KEYGUARD_SERVICE) } returns keyguard

        every { keyguard.isDeviceLocked } returns true
        service.onStartCommand(intentWith(BirdoVpnService.ACTION_USER_DISCONNECT), 0, 1)
        verify(exactly = 0) { manager.requestDisconnect() }

        every { keyguard.isDeviceLocked } returns false
        service.onStartCommand(intentWith(BirdoVpnService.ACTION_USER_DISCONNECT), 0, 1)
        verify(exactly = 1) { manager.requestDisconnect() }
    }

    // ── A1-012: serialised transitions ───────────────────────────────────

    @Test
    fun `a Disconnect that lands during stealth setup abandons it without a block or an Error`() {
        every { prefs.stealthModeEnabled } returns true
        every { prefs.quantumProtectionEnabled } returns false
        mockkObject(XrayManager)
        every { XrayManager.isAvailable(any()) } returns true
        every { XrayManager.getLocalPort() } returns 10808
        every { XrayManager.stop() } just Runs
        val generation = field("transitionGen") as AtomicLong
        // The STOP arrives on the main thread while Xray is starting.
        coEvery { XrayManager.start(any(), any(), any(), any()) } answers { generation.incrementAndGet(); true }
        BirdoVpnService.setConfig(
            ConnectResponse(
                success = true,
                privateKey = PRIVATE_KEY,
                serverPublicKey = "c2VydmVyLWtleS0zMi1ieXRlcy0tLS0tLS0tLS0tLS0=",
                endpoint = "1.2.3.4:51820",
                assignedIp = "10.100.0.2",
                stealthEnabled = true,
                xrayEndpoint = "1.2.3.4:443",
            ),
        )
        every { anyConstructed<VpnService.Builder>().establish() } returns null

        val startTunnel = BirdoVpnService::class.java.getDeclaredMethod("startTunnel", Long::class.javaPrimitiveType)
        startTunnel.isAccessible = true
        startTunnel.invoke(service, generation.get())

        verify(exactly = 0) { anyConstructed<VpnService.Builder>().establish() }
        assertFalse(BirdoVpnService.currentState is VpnState.Error)
        verify { XrayManager.stop() }
    }

    @Test
    fun `nothing establishes a block on a destroyed service`() {
        setField("destroyed", true)
        val activate = BirdoVpnService::class.java.getDeclaredMethod("activateKillSwitch")
        activate.isAccessible = true

        activate.invoke(service)

        verify(exactly = 0) { anyConstructed<VpnService.Builder>().establish() }
        assertFalse(BirdoVpnService.killSwitchActive)
    }

    // ── A1-029: another VPN took over ────────────────────────────────────

    @Test
    fun `a revoke ends in a typed reason and an alert, not an ordinary disconnect`() {
        service.onRevoke()

        waitFor("the revoke") { BirdoVpnService.currentState is VpnState.Error }
        val error = BirdoVpnService.currentState as VpnState.Error
        assertEquals(FailureKind.VPN_TAKEN_OVER, error.kind)
        assertEquals(SessionCopy.VPN_TAKEN_OVER, error.message)
        verify(timeout = 3_000) { notifications.postAlert(any()) }
        verify(exactly = 0) { notifications.postDisconnectedNotification() }
    }

    // ── A1-013: meteredness ──────────────────────────────────────────────

    private fun buildVpnInterface(config: ConnectResponse, stealth: Boolean) {
        val build = BirdoVpnService::class.java.getDeclaredMethod(
            "buildVpnInterface",
            ConnectResponse::class.java,
            Boolean::class.javaPrimitiveType,
        )
        build.isAccessible = true
        build.invoke(service, config, stealth)
    }

    private val plainConfig = ConnectResponse(
        success = true,
        assignedIp = "10.100.0.2",
        dns = listOf("1.1.1.1"),
        allowedIps = listOf("0.0.0.0/0", "::/0"),
    )

    @Test
    fun `the tunnel inherits the meteredness of the network under it`() {
        buildVpnInterface(plainConfig, stealth = false)

        verify(exactly = 1) { anyConstructed<VpnService.Builder>().setMetered(false) }
        // No underlying network is declared: the system default network is
        // the one wg-go's protected socket uses. Naming the app's "active"
        // network would name the VPN itself now that the app is inside it.
        verify(exactly = 0) { anyConstructed<VpnService.Builder>().setUnderlyingNetworks(any()) }
    }

    // ── D-6 (A1-016): the app's own traffic ─────────────────────────────

    @Test
    fun `the app is inside its own tunnel but outside the kill-switch block`() {
        buildVpnInterface(plainConfig, stealth = false)
        verify(exactly = 0) { anyConstructed<VpnService.Builder>().addDisallowedApplication(OWN_PACKAGE) }

        val activate = BirdoVpnService::class.java.getDeclaredMethod("activateKillSwitch")
        activate.isAccessible = true
        activate.invoke(service)
        verify(exactly = 1) { anyConstructed<VpnService.Builder>().addDisallowedApplication(OWN_PACKAGE) }
    }

    @Test
    fun `Stealth keeps the app out of the tunnel and carves Xray's server out of the routes`() {
        buildVpnInterface(
            plainConfig.copy(endpoint = "127.0.0.1:51821", stealthEnabled = true, xrayEndpoint = "203.0.113.7:8443"),
            stealth = true,
        )

        verify(exactly = 1) { anyConstructed<VpnService.Builder>().addDisallowedApplication(OWN_PACKAGE) }
        // API 29-32 (the unit-test SDK level is 0): the default route is split
        // around the server, so it is never added whole.
        verify(exactly = 0) { anyConstructed<VpnService.Builder>().addRoute("0.0.0.0", 0) }
        verify(exactly = 32) {
            anyConstructed<VpnService.Builder>().addRoute(match<String> { !it.contains(':') }, any())
        }
        verify(exactly = 1) { anyConstructed<VpnService.Builder>().addRoute("203.0.113.6", 32) }
        verify(exactly = 0) { anyConstructed<VpnService.Builder>().addRoute("203.0.113.7", 32) }
        verify(exactly = 1) { anyConstructed<VpnService.Builder>().addRoute("::", 0) }
    }

    /** The service-wide kill-switch flag, normally captured from the START intent. */
    private fun setKillSwitchEnabled(enabled: Boolean) {
        val field = BirdoVpnService::class.java.getDeclaredField("isKillSwitchEnabled")
        field.isAccessible = true
        field.setBoolean(null, enabled)
    }

    private fun handshakeNow() = "last_handshake_time_sec=${System.currentTimeMillis() / 1_000}\n"

    /** Arrange a plain WireGuard setup that reaches wgTurnOn; returns the call order. */
    private fun arrangeTunnelStart(protectSucceeds: Boolean): MutableList<String> {
        val order = mutableListOf<String>()
        setKillSwitchEnabled(true)
        every { prefs.stealthModeEnabled } returns false
        every { prefs.quantumProtectionEnabled } returns false
        every { prefs.killSwitchEnabled } returns true
        every { WgNative.init() } returns true
        every { WgNative.turnOn(any(), any(), any()) } answers { order += "turnOn"; 7 }
        every { WgNative.getSocketV4(7) } returns 41
        every { WgNative.getSocketV6(7) } returns 42
        // The first probe read finds a handshake, unless a test says otherwise.
        every { WgNative.canReadConfig() } returns true
        every { WgNative.getConfig(any()) } answers { handshakeNow() }
        every { service.protect(any<Int>()) } answers { order += "protect:${firstArg<Int>()}"; protectSucceeds }
        mockkObject(WireGuardConfigBuilder)
        every { WireGuardConfigBuilder.build(any(), any()) } returns mockk(relaxed = true)
        BirdoVpnService.setConfig(
            ConnectResponse(
                success = true,
                privateKey = PRIVATE_KEY,
                serverPublicKey = SERVER_KEY,
                endpoint = "203.0.113.7:51820",
                assignedIp = "10.100.0.2",
                allowedIps = listOf("0.0.0.0/0", "::/0"),
            ),
        )
        return order
    }

    private fun startTunnel() {
        val generation = field("transitionGen") as AtomicLong
        val startTunnel = BirdoVpnService::class.java.getDeclaredMethod("startTunnel", Long::class.javaPrimitiveType)
        startTunnel.isAccessible = true
        startTunnel.invoke(service, generation.get())
    }

    @Test
    fun `wg-go's sockets are protected once, synchronously, right after wgTurnOn`() {
        val order = arrangeTunnelStart(protectSucceeds = true)

        startTunnel()

        // Done before startTunnel returned — nothing left to a poller (A1-037).
        assertEquals(listOf("turnOn", "protect:41", "protect:42"), order)
        verify(exactly = 1) { service.protect(41) }
        verify(exactly = 1) { service.protect(42) }
        // Let the probe's verdict land before tearDown resets the companion.
        waitFor("the probe verdict") { BirdoVpnService.currentState == VpnState.Connected }
    }

    // ── MR-975: Protected only once a handshake is observed ──────────────

    @Test
    fun `Protected is published only after the transport probe sees a WireGuard handshake`() {
        arrangeTunnelStart(protectSucceeds = true)
        every { WgNative.canReadConfig() } returns true
        val handshook = AtomicBoolean(false)
        val reads = AtomicInteger(0)
        every { WgNative.getConfig(7) } answers {
            reads.incrementAndGet()
            if (handshook.get()) "last_handshake_time_sec=1760000000\n" else "last_handshake_time_sec=0\n"
        }

        startTunnel()

        // The interface is up and wg-go holds the config, but nothing has
        // proved a packet can flow: the honest state is still Connecting.
        assertEquals(VpnState.Connecting, BirdoVpnService.currentState)
        assertEquals("no connected-since before a handshake", 0L, BirdoVpnService.connectedSince)
        // Through two probe reads of a zero handshake time it stays there.
        waitFor("two probe reads with no handshake") { reads.get() >= 2 }
        assertEquals(VpnState.Connecting, BirdoVpnService.currentState)

        // The first handshake is what publishes Protected.
        handshook.set(true)
        waitFor("Protected after the handshake") { BirdoVpnService.currentState == VpnState.Connected }
        assertTrue(BirdoVpnService.connectedSince > 0L)
    }

    // ── MR-980: a probe that cannot look is not a handshake ──────────────

    /** How often [block] asked VpnManager to try the Stealth transport. */
    private fun stealthFallbacksDuring(block: () -> Unit): Int {
        val asked = AtomicInteger(0)
        val scope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.Unconfined)
        val watching = scope.launch { BirdoVpnService.transportBlockedFlow.collect { asked.incrementAndGet() } }
        try { block() } finally { watching.cancel() }
        return asked.get()
    }

    /** Starts the tunnel and waits for the Error its probe ends in; the order says what came down after what. */
    private fun failsUnverified(order: MutableList<String>): VpnState.Error {
        every { WgNative.turnOff(any()) } answers { order += "turnOff:${firstArg<Int>()}" }
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            order += "establish"
            mockk<ParcelFileDescriptor>(relaxed = true)
        }
        startTunnel()
        waitFor("the probe's verdict") { BirdoVpnService.currentState is VpnState.Error }
        assertEquals("nothing was ever Protected", 0L, BirdoVpnService.connectedSince)
        return BirdoVpnService.currentState as VpnState.Error
    }

    /** wgTurnOn refusing the config ends in the same Error, so nothing on screen tells the two apart. */
    private val failedSetup = VpnState.Error(SessionCopy.ENGINE_FAILED, FailureKind.NEVER_ESTABLISHED)

    @Test
    fun `a build that cannot read wg-go's config fails the connect, block first, and does not try Stealth`() {
        val order = arrangeTunnelStart(protectSucceeds = true)
        every { WgNative.canReadConfig() } returns false

        val asked = stealthFallbacksDuring { assertEquals(failedSetup, failsUnverified(order)) }

        assertEquals("a probe that cannot look says nothing about the network", 0, asked)
        assertTrue(BirdoVpnService.killSwitchActive)
        assertEquals(listOf("establish", "turnOn", "protect:41", "protect:42", "establish", "turnOff:7"), order)
    }

    @Test
    fun `with the kill switch off the same failure takes the tunnel down and blocks nothing`() {
        val order = arrangeTunnelStart(protectSucceeds = true)
        setKillSwitchEnabled(false)
        every { WgNative.canReadConfig() } returns false

        assertEquals(failedSetup, failsUnverified(order))

        assertFalse(BirdoVpnService.killSwitchActive)
        assertEquals(listOf("establish", "turnOn", "protect:41", "protect:42", "turnOff:7"), order)
    }

    @Test
    fun `a probe that throws once is tried again, and the second look decides`() {
        arrangeTunnelStart(protectSucceeds = true)
        val handshook = AtomicBoolean(false)
        val reads = AtomicInteger(0)
        every { WgNative.getConfig(7) } answers {
            check(reads.incrementAndGet() > 1) { "the first read fails" }
            if (handshook.get()) handshakeNow() else "last_handshake_time_sec=0\n"
        }

        startTunnel()

        // The failed look alone decides nothing, either way.
        waitFor("two reads after the failed one") { reads.get() >= 3 }
        assertEquals(VpnState.Connecting, BirdoVpnService.currentState)

        handshook.set(true)
        waitFor("Protected after the handshake") { BirdoVpnService.currentState == VpnState.Connected }
    }

    @Test
    fun `a probe that throws twice fails the connect and does not try Stealth`() {
        val order = arrangeTunnelStart(protectSucceeds = true)
        val reads = AtomicInteger(0)
        every { WgNative.getConfig(7) } answers { reads.incrementAndGet(); error("wg-go read failed") }

        val asked = stealthFallbacksDuring { assertEquals(failedSetup, failsUnverified(order)) }

        assertEquals(0, asked)
        assertEquals("one more try, not a loop", 2, reads.get())
        assertTrue(BirdoVpnService.killSwitchActive)
    }

    /** Without this, a fallback that nobody can see would make the two zeros above worthless. */
    @Test
    fun `a transport without a handshake does ask for Stealth`() {
        setField("tunnelHandle", 7)
        assertEquals(1, stealthFallbacksDuring { probeVerdict(TransportProbe.Result.BLOCKED, onStealthTransport = false) })
    }

    @Test
    fun `a live rebuild whose probe cannot look fails closed after the swap, not before`() {
        val order = mutableListOf<String>()
        val gen = arrangeLiveSession(order)
        every { WgNative.getConfig(8) } answers { error("wg-go read failed") }
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            order += "establish"
            mockk<ParcelFileDescriptor>(relaxed = true)
        }
        val outcome = BirdoVpnService.expectLiveRebuild(43L)

        val asked = stealthFallbacksDuring {
            liveRebuild(gen, 43L)
            waitFor("the rebuild verdict") { outcome.isCompleted }
        }

        assertEquals(LiveRebuildPolicy.Event.FAILED_AFTER_SWAP, kotlinx.coroutines.runBlocking { outcome.await() })
        // The old tunnel goes only once the new one is up, the new one only once the block is.
        assertEquals(listOf("establish", "turnOff:7", "turnOn", "protect:51", "establish", "turnOff:8"), order)
        // As the swap's own failures: closed, and not "the server did not answer".
        assertEquals(
            VpnState.Error(SessionCopy.switchFailedClosed(true), FailureKind.NEVER_ESTABLISHED),
            BirdoVpnService.currentState,
        )
        assertTrue(BirdoVpnService.killSwitchActive)
        assertEquals(0, asked)
    }

    // ── A1-034: the live rebuild, on the running service ─────────────────

    /** A live, verified session on wg-go handle 7, and a rebuild config waiting. */
    private fun arrangeLiveSession(order: MutableList<String>): Long {
        arrangeTunnelStart(protectSucceeds = true)
        every { WgNative.turnOff(any()) } answers { order += "turnOff:${firstArg<Int>()}" }
        every { WgNative.turnOn(any(), any(), any()) } answers { order += "turnOn"; 8 }
        every { WgNative.getSocketV4(8) } returns 51
        every { WgNative.getSocketV6(8) } returns -1
        every { service.protect(any<Int>()) } answers { order += "protect:${firstArg<Int>()}"; true }
        setField("tunnelHandle", 7)
        val update = BirdoVpnService.Companion::class.java.getDeclaredMethod("updateState", VpnState::class.java)
        update.isAccessible = true
        update.invoke(BirdoVpnService.Companion, VpnState.Connected)
        BirdoVpnService.setRebuildConfig(
            ConnectResponse(
                success = true,
                keyId = "key-456",
                privateKey = PRIVATE_KEY,
                serverPublicKey = SERVER_KEY,
                endpoint = "198.51.100.9:51820",
                assignedIp = "10.100.0.9",
                allowedIps = listOf("0.0.0.0/0", "::/0"),
            ),
        )
        return (field("transitionGen") as AtomicLong).get()
    }

    private fun liveRebuild(gen: Long, id: Long, pqKey: String? = null) {
        val intent = mockk<Intent>(relaxed = true) {
            every { getLongExtra(BirdoVpnService.EXTRA_REBUILD_ID, any()) } returns id
            every { getBooleanExtra(BirdoVpnService.EXTRA_KILL_SWITCH, any()) } returns true
            every { getStringArrayExtra(any()) } returns null
            if (pqKey != null) every { getStringExtra(BirdoVpnService.EXTRA_PQ_UPLOADED_KEY) } returns pqKey
        }
        val handle = BirdoVpnService::class.java.getDeclaredMethod("handleLiveRebuild", Intent::class.java, Long::class.javaPrimitiveType)
        handle.isAccessible = true
        handle.invoke(service, intent, gen)
    }

    // ── N1: a live rebuild must not silence a handler mid-arm ────────────

    @Test
    fun `a live rebuild arriving while the dead-tunnel handler arms neither silences it nor keeps the dead session`() {
        arrangeTunnelStart(protectSucceeds = true)
        BirdoVpnService.uiForeground = false
        startTunnel()
        waitFor("Connected") { BirdoVpnService.currentState == VpnState.Connected }
        val monitor = field("tunnelMonitor") as TunnelMonitor
        val exit = TunnelMonitor::class.java.getDeclaredField("onUnexpectedExit")
            .apply { isAccessible = true }.get(monitor)
        @Suppress("UNCHECKED_CAST")
        val onUnexpectedExit = exit as (Boolean) -> Unit
        val outcome = BirdoVpnService.expectLiveRebuild(77L)
        BirdoVpnService.setRebuildConfig(
            ConnectResponse(
                success = true,
                keyId = "key-777",
                privateKey = PRIVATE_KEY,
                serverPublicKey = SERVER_KEY,
                endpoint = "198.51.100.9:51820",
                assignedIp = "10.100.0.9",
                allowedIps = listOf("0.0.0.0/0", "::/0"),
            ),
        )
        val rebuild = mockk<Intent>(relaxed = true) {
            every { action } returns BirdoVpnService.ACTION_LIVE_REBUILD
            every { getLongExtra(BirdoVpnService.EXTRA_REBUILD_ID, any()) } returns 77L
        }
        var arms = 0
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            // The user's server switch lands while the block is being armed,
            // and the block is refused.
            if (arms++ == 0) service.onStartCommand(rebuild, 0, 1)
            null
        }

        onUnexpectedExit(false)

        // The handler's verdict stands. It used to be swallowed (the rebuild
        // bumped the generation on arrival), leaving Connected over a device
        // with no tunnel and no block: a silent fail-open.
        waitFor("the handler's verdict") { BirdoVpnService.currentState is VpnState.Error }
        assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED, (BirdoVpnService.currentState as VpnState.Error).message)
        // …and the rebuild, finding no session to move, sends VpnManager down
        // today's path rather than keeping (and re-marking connected) a dead one.
        waitFor("the rebuild's answer") { outcome.isCompleted }
        assertEquals(LiveRebuildPolicy.Event.NO_LIVE_SESSION, kotlinx.coroutines.runBlocking { outcome.await() })
    }

    @Test
    fun `a transition that lands between the rebuild's check and its claim still supersedes it`() {
        val order = mutableListOf<String>()
        val gen = arrangeLiveSession(order)
        val generation = field("transitionGen") as AtomicLong
        var checks = 0
        // A STOP arrives on the main thread just after the rebuild's
        // "still current?" check passed.
        every { service["isCurrent"](any<Long>()) } answers {
            if (checks++ == 0) {
                generation.incrementAndGet()
                true
            } else {
                callOriginal()
            }
        }
        val outcome = BirdoVpnService.expectLiveRebuild(43L)

        liveRebuild(gen, 43L)

        // incrementAndGet claimed the tunnel over it and swapped anyway
        // (second-pass review, NEW-4); the claim is a compare-and-set now.
        assertTrue(outcome.isCompleted)
        assertEquals(LiveRebuildPolicy.Event.SUPERSEDED, kotlinx.coroutines.runBlocking { outcome.await() })
        assertFalse(order.any { it == "turnOn" || it.startsWith("turnOff") })
    }

    @Test
    fun `a rebuild establish() refuses keeps the old session untouched`() {
        val order = mutableListOf<String>()
        val gen = arrangeLiveSession(order)
        every { anyConstructed<VpnService.Builder>().establish() } returns null
        val outcome = BirdoVpnService.expectLiveRebuild(41L)

        liveRebuild(gen, 41L)

        assertTrue(outcome.isCompleted)
        assertEquals(LiveRebuildPolicy.Event.FAILED_BEFORE_SWAP, kotlinx.coroutines.runBlocking { outcome.await() })
        // The old wg-go instance was never touched, and nothing was published.
        assertFalse(order.any { it.startsWith("turnOff") || it == "turnOn" })
        assertEquals(VpnState.Connected, BirdoVpnService.currentState)
        assertEquals(7, field("tunnelHandle"))
    }

    @Test
    fun `a rebuild swaps on the running service - new interface first, then the old engine out, then the new one in`() {
        val order = mutableListOf<String>()
        val gen = arrangeLiveSession(order)
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            order += "establish"
            mockk<ParcelFileDescriptor>(relaxed = true)
        }
        val outcome = BirdoVpnService.expectLiveRebuild(42L)

        liveRebuild(gen, 42L)

        assertEquals(listOf("establish", "turnOff:7", "turnOn", "protect:51"), order)
        assertEquals(8, field("tunnelHandle"))
        // The probe sees the new peer's handshake, and that commits it.
        waitFor("the rebuild verdict") { outcome.isCompleted }
        assertEquals(LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED, kotlinx.coroutines.runBlocking { outcome.await() })
        waitFor("Connected") { BirdoVpnService.currentState == VpnState.Connected }
    }

    // ── MR-2374: the service half of one ML-KEM pair per connect ─────────
    //
    // VpnManager names the pair a dial uploaded in the START or LIVE_REBUILD
    // extra (EXTRA_PQ_UPLOADED_KEY). The service decapsulates with exactly
    // that pair, and the teardown of the session it set up names the same key
    // (sessionPqKey), so a stale teardown never wipes a newer dial's pair.

    /** BirdoPqManager as the service sees it; the decapsulation itself is BirdoPqManagerTest's. */
    private fun recordPq() {
        mockkObject(BirdoPqManager)
        // 32 bytes of 0x03: a valid PSK shape with no entropy.
        coEvery { BirdoPqManager.performKeyExchange(any(), any(), any()) } returns
            PqExchange.Derived("AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM=")
        every { BirdoPqManager.stop(any()) } just Runs
        every { BirdoPqManager.discardPending(any()) } just Runs
    }

    /** A quantum grant: the ciphertext and nonce only need to be present here. */
    private fun quantumGrant(endpoint: String, keyId: String? = null) = ConnectResponse(
        success = true,
        keyId = keyId,
        privateKey = PRIVATE_KEY,
        serverPublicKey = SERVER_KEY,
        endpoint = endpoint,
        assignedIp = "10.100.0.9",
        allowedIps = listOf("0.0.0.0/0", "::/0"),
        quantumEnabled = true,
        rosenpassPublicKey = "ciphertext",
        rosenpassEndpoint = "nonce",
    )

    private fun cleanupStealthAndQuantum() {
        val cleanup = BirdoVpnService::class.java.getDeclaredMethod("cleanupStealthAndQuantum")
        cleanup.isAccessible = true
        cleanup.invoke(service)
    }

    @Test
    fun `a START's PQ key is the pair the service decapsulates with, and the one its teardown wipes`() {
        arrangeTunnelStart(protectSucceeds = true)
        every { prefs.quantumProtectionEnabled } returns true
        recordPq()
        BirdoVpnService.setConfig(quantumGrant("203.0.113.7:51820"))
        val start = mockk<Intent>(relaxed = true) {
            every { getStringExtra(BirdoVpnService.EXTRA_PQ_UPLOADED_KEY) } returns "pq-key-A"
            every { getBooleanExtra(BirdoVpnService.EXTRA_KILL_SWITCH, any()) } returns true
            every { getBooleanExtra(BirdoVpnService.EXTRA_STEALTH_REQUESTED, any()) } returns false
            every { getStringArrayExtra(any()) } returns null
        }
        val handleStart = BirdoVpnService::class.java
            .getDeclaredMethod("handleStart", Intent::class.java, Long::class.javaPrimitiveType)
        handleStart.isAccessible = true

        handleStart.invoke(service, start, (field("transitionGen") as AtomicLong).get())

        coVerify(exactly = 1) { BirdoPqManager.performKeyExchange(any(), any(), "pq-key-A") }
        assertEquals("pq-key-A", field("sessionPqKey"))
        waitFor("Connected") { BirdoVpnService.currentState == VpnState.Connected }

        cleanupStealthAndQuantum()
        verify(exactly = 1) { BirdoPqManager.stop("pq-key-A") }
    }

    /**
     * MR-2597: the server's key-confirmation tag does not match this client's
     * key. The START is refused hard: QUANTUM_FAILED (terminal, so nothing
     * re-dials it), no tunnel, and the server's classical presharedKey in the
     * same reply is never taken in place of the PSK. The refusal is reported
     * under its own code.
     */
    @Test
    fun `a key mismatch refuses the START hard, with no tunnel and no classical fallback`() {
        val order = arrangeTunnelStart(protectSucceeds = true)
        every { prefs.quantumProtectionEnabled } returns true
        recordPq()
        coEvery { BirdoPqManager.performKeyExchange(any(), any(), any()) } returns PqExchange.KeyMismatch
        mockkObject(FaultReporter)
        every { FaultReporter.report(any(), any(), any(), any()) } just Runs
        BirdoVpnService.setConfig(
            quantumGrant("203.0.113.7:51820").copy(presharedKey = "BQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQU="),
        )
        val start = mockk<Intent>(relaxed = true) {
            every { getStringExtra(BirdoVpnService.EXTRA_PQ_UPLOADED_KEY) } returns "pq-key-A"
            every { getBooleanExtra(BirdoVpnService.EXTRA_KILL_SWITCH, any()) } returns true
            every { getBooleanExtra(BirdoVpnService.EXTRA_STEALTH_REQUESTED, any()) } returns false
            every { getStringArrayExtra(any()) } returns null
        }
        val handleStart = BirdoVpnService::class.java
            .getDeclaredMethod("handleStart", Intent::class.java, Long::class.javaPrimitiveType)
        handleStart.isAccessible = true

        handleStart.invoke(service, start, (field("transitionGen") as AtomicLong).get())

        waitFor("the refusal") { BirdoVpnService.currentState is VpnState.Error }
        val error = BirdoVpnService.currentState as VpnState.Error
        assertEquals(FailureKind.PQ_KEY_MISMATCH, error.kind)
        assertTrue("a key mismatch must not be re-dialled", error.kind.terminal)
        // Review L1: Desktop's sentence, never "turn off Quantum Protection".
        assertEquals(SessionCopy.PQ_KEY_MISMATCH, error.message)
        assertFalse("no tunnel may come up on a key mismatch", "turnOn" in order)
        verify(exactly = 0) { WgNative.turnOn(any(), any(), any()) }
        verify(exactly = 0) { WireGuardConfigBuilder.build(any(), any()) }
        assertFalse("quantum protection must not read as active", BirdoVpnService.quantumActive)
        verify(exactly = 1) {
            FaultReporter.report(FaultReporter.PATH_QUANTUM, "connect_refused_pq_key_mismatch", any(), any())
        }
        verify(exactly = 0) {
            FaultReporter.report(FaultReporter.PATH_QUANTUM, "connect_refused_pq_exchange_failed", any(), any())
        }
    }

    @Test
    fun `a live rebuild decapsulates with its LIVE_REBUILD key, and the swapped-in session's teardown names it`() {
        val gen = arrangeLiveSession(mutableListOf())
        every { prefs.quantumProtectionEnabled } returns true
        recordPq()
        BirdoVpnService.setRebuildConfig(quantumGrant("198.51.100.9:51820", keyId = "key-456"))
        // The live session's pair, consumed when it connected; the rebuild uploaded B.
        setField("sessionPqKey", "pq-key-A")
        val outcome = BirdoVpnService.expectLiveRebuild(45L)

        liveRebuild(gen, 45L, pqKey = "pq-key-B")

        coVerify(exactly = 1) { BirdoPqManager.performKeyExchange(any(), any(), "pq-key-B") }
        coVerify(exactly = 0) { BirdoPqManager.performKeyExchange(any(), any(), "pq-key-A") }
        assertEquals("pq-key-B", field("sessionPqKey"))
        waitFor("the rebuild verdict") { outcome.isCompleted }
        assertEquals(LiveRebuildPolicy.Event.NEW_PEER_HANDSHAKED, kotlinx.coroutines.runBlocking { outcome.await() })
        waitFor("Connected") { BirdoVpnService.currentState == VpnState.Connected }

        cleanupStealthAndQuantum()
        verify(exactly = 1) { BirdoPqManager.stop("pq-key-B") }
        verify(exactly = 0) { BirdoPqManager.discardPending(any()) }
    }

    @Test
    fun `a rebuild refused before the swap drops only its own pair, and the session keeps its key`() {
        val gen = arrangeLiveSession(mutableListOf())
        every { prefs.quantumProtectionEnabled } returns true
        recordPq()
        BirdoVpnService.setRebuildConfig(quantumGrant("198.51.100.9:51820", keyId = "key-456"))
        setField("sessionPqKey", "pq-key-A")
        every { anyConstructed<VpnService.Builder>().establish() } returns null
        val outcome = BirdoVpnService.expectLiveRebuild(46L)

        liveRebuild(gen, 46L, pqKey = "pq-key-B")

        assertTrue(outcome.isCompleted)
        assertEquals(LiveRebuildPolicy.Event.FAILED_BEFORE_SWAP, kotlinx.coroutines.runBlocking { outcome.await() })
        verify(exactly = 1) { BirdoPqManager.discardPending("pq-key-B") }
        verify(exactly = 0) { BirdoPqManager.discardPending("pq-key-A") }
        assertEquals("pq-key-A", field("sessionPqKey"))
    }

    @Test
    fun `a socket that cannot be protected fails the connect, block first`() {
        val order = arrangeTunnelStart(protectSucceeds = false)

        startTunnel()

        assertEquals("turnOn", order.first())
        val error = BirdoVpnService.currentState as VpnState.Error
        assertEquals(SessionCopy.ENGINE_FAILED, error.message)
        // The block went up (kill switch on) and wg-go came down after it.
        assertTrue(BirdoVpnService.killSwitchActive)
        verify { WgNative.turnOff(7) }
    }

    // ── P1-dk-killswitch-establish-failure-silent ────────────────────────

    /** The probe's verdict for wg-go handle 7, as the current transition. */
    private fun probeVerdict(verdict: TransportProbe.Result, onStealthTransport: Boolean) {
        val m = BirdoVpnService::class.java.getDeclaredMethod(
            "onProbeVerdict",
            TransportProbe.Result::class.java,
            Int::class.javaPrimitiveType,
            Long::class.javaPrimitiveType,
            Boolean::class.javaPrimitiveType,
        )
        m.isAccessible = true
        m.invoke(service, verdict, 7, (field("transitionGen") as AtomicLong).get(), onStealthTransport)
    }

    @Test
    fun `a Disconnect that lands while the block is retried leaves no stale failure`() {
        arrangeTunnelStart(protectSucceeds = false)
        BirdoVpnService.uiForeground = false
        val generation = field("transitionGen") as AtomicLong
        var establishes = 0
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            establishes++
            when (establishes) {
                1 -> mockk<ParcelFileDescriptor>(relaxed = true)
                // The block is refused, and the user's Disconnect arrives (on
                // the main thread, bumping the generation) during the retry.
                2 -> { generation.incrementAndGet(); null }
                else -> null
            }
        }

        startTunnel()

        // The queued stop owns the state now. The failure used to be published
        // anyway, and its alert outlived the Disconnect.
        assertFalse(
            "a superseded setup published its failure",
            BirdoVpnService.currentState is VpnState.Error,
        )
        verify(exactly = 0) { notifications.postAlert(any()) }
    }

    @Test
    fun `a user stop withdraws the alert`() {
        val stop = BirdoVpnService::class.java.getDeclaredMethod(
            "stopTunnel",
            VpnState.Error::class.java,
            Boolean::class.javaPrimitiveType,
        )
        stop.isAccessible = true

        stop.invoke(service, null, true)

        verify(exactly = 1) { notifications.cancelAlert() }
    }

    @Test
    fun `a stop with nothing up is still counted, once the status notification is gone`() {
        // Disconnected before and after: stateFlow has nothing to tell
        // VpnManager, so the count is how it learns the stop is done (1.4.40).
        assertEquals(VpnState.Disconnected, BirdoVpnService.currentState)
        val before = BirdoVpnService.stopsCompleted.value
        var countAtStopForeground = -1L
        every { service.stopForeground(any<Int>()) } answers {
            countAtStopForeground = BirdoVpnService.stopsCompleted.value
        }
        val stop = BirdoVpnService::class.java.getDeclaredMethod(
            "stopTunnel",
            VpnState.Error::class.java,
            Boolean::class.javaPrimitiveType,
        )
        stop.isAccessible = true

        stop.invoke(service, null, true)

        assertEquals(VpnState.Disconnected, BirdoVpnService.currentState)
        assertEquals(before + 1, BirdoVpnService.stopsCompleted.value)
        // Counted after stopForeground: a render the count triggers cannot
        // post the status notification again (A-L51).
        assertEquals(before, countAtStopForeground)
        verify(exactly = 0) { notifications.postDisconnectedNotification() }
    }

    // ── A-L51: no orphan status notification after a stop ────────────────

    private fun renderStatusNotification() {
        val render = BirdoVpnService::class.java.getDeclaredMethod("updateNotification", String::class.java)
        render.isAccessible = true
        render.invoke(service, null)
    }

    @Test
    fun `a late state render after a user Disconnect does not re-post the status notification`() {
        every { prefs.notificationsEnabled } returns true
        every { prefs.killSwitchEnabled } returns false
        every { prefs.hasAcceptedCurrentConsent } returns true
        every { prefs.sessionShouldBeUp } returns true
        every { tokens.isLoggedIn() } returns true
        service.onStartCommand(intentWith(VpnService.SERVICE_INTERFACE), 0, 1)

        val stop = BirdoVpnService::class.java.getDeclaredMethod(
            "stopTunnel",
            VpnState.Error::class.java,
            Boolean::class.javaPrimitiveType,
        )
        stop.isAccessible = true
        stop.invoke(service, null, true)
        // The render collector (Main.immediate) sees the final Disconnected
        // only after stopTunnel has called stopForeground.
        io.mockk.clearMocks(notifications, answers = false, recordedCalls = true)
        renderStatusNotification()

        verify(exactly = 0) { notifications.update(any()) }
        // A user Disconnect leaves no "Not connected" notice either.
        verify(exactly = 0) { notifications.postDisconnectedNotification() }
    }

    @Test
    fun `a stop that lands while the status is being posted waits for the post, so nothing is posted after it`() {
        every { prefs.killSwitchEnabled } returns false
        every { prefs.hasAcceptedCurrentConsent } returns true
        every { prefs.sessionShouldBeUp } returns true
        every { tokens.isLoggedIn() } returns true
        service.onStartCommand(intentWith(VpnService.SERVICE_INTERFACE), 0, 1)

        val events = java.util.Collections.synchronizedList(mutableListOf<String>())
        val inPost = java.util.concurrent.CountDownLatch(1)
        val releasePost = java.util.concurrent.CountDownLatch(1)
        io.mockk.clearMocks(notifications, answers = false, recordedCalls = true)
        every { notifications.update(any()) } answers {
            events.add("post-start")
            inPost.countDown()
            releasePost.await(5, java.util.concurrent.TimeUnit.SECONDS)
            events.add("post-end")
        }
        every { service.stopForeground(any<Int>()) } answers { events.add("stop") }

        val poster = Thread { renderStatusNotification() }
        poster.start()
        assertTrue("the post never started", inPost.await(3, java.util.concurrent.TimeUnit.SECONDS))

        val leave = BirdoVpnService::class.java.getDeclaredMethod("leaveForeground")
        leave.isAccessible = true
        val leaver = Thread { leave.invoke(service) }
        leaver.start()
        // The stop must be parked behind the in-flight post.
        leaver.join(300)
        assertTrue("the stop did not wait for the post", leaver.isAlive)
        assertFalse(events.contains("stop"))

        releasePost.countDown()
        poster.join(3_000)
        leaver.join(3_000)
        assertEquals(listOf("post-start", "post-end", "stop"), events.toList())

        // And a render after the stop posts nothing.
        renderStatusNotification()
        assertEquals(1, events.count { it == "post-start" })
    }

    @Test
    fun `the status notification is still refreshed while the service is foreground`() {
        every { prefs.killSwitchEnabled } returns false
        every { prefs.hasAcceptedCurrentConsent } returns true
        every { prefs.sessionShouldBeUp } returns true
        every { tokens.isLoggedIn() } returns true
        service.onStartCommand(intentWith(VpnService.SERVICE_INTERFACE), 0, 1)

        renderStatusNotification()

        verify(atLeast = 1) { notifications.update(any()) }
    }

    @Test
    fun `the kill-switch alert and its key go out before the state the collector renders`() {
        arrangeTunnelStart(protectSucceeds = false)
        BirdoVpnService.uiForeground = false
        var establishes = 0
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            establishes++
            if (establishes == 1) mockk<ParcelFileDescriptor>(relaxed = true) else null
        }
        var stateWhenAlerted: VpnState? = null
        every { notifications.postAlert(any()) } answers { stateWhenAlerted = BirdoVpnService.currentState }

        startTunnel()

        // The main-thread collector reacts to the state; a key set after it
        // was a race that could post the same alert twice.
        assertTrue(BirdoVpnService.currentState is VpnState.Error)
        assertFalse("the state was published before the alert", stateWhenAlerted is VpnState.Error)
    }

    @Test
    fun `a setup failure whose block cannot be armed says traffic is NOT protected, not its own reason`() {
        arrangeTunnelStart(protectSucceeds = false)
        BirdoVpnService.uiForeground = false
        var establishes = 0
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            establishes++
            // The tunnel's own interface comes up; the block after it is refused.
            if (establishes == 1) mockk<ParcelFileDescriptor>(relaxed = true) else null
        }

        startTunnel()

        // It used to publish ENGINE_FAILED here, whose story is "try again" —
        // over a device whose kill switch had just failed to block anything.
        val error = BirdoVpnService.currentState as VpnState.Error
        assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED, error.message)
        // The failure's own kind, so the supervisor recovers exactly as before.
        assertEquals(FailureKind.TRANSIENT, error.kind)
        assertFalse(BirdoVpnService.killSwitchActive)
        assertEquals("the tunnel, then the block and its one retry", 3, establishes)
        // Alerted by the service itself, not only through VpnManager's state.
        verify(exactly = 1) {
            notifications.postAlert(match { it.body == SessionCopy.KILL_SWITCH_NOT_ARMED })
        }
    }

    @Test
    fun `the not-armed warning stays until a block comes up, and a stop ends it`() {
        arrangeTunnelStart(protectSucceeds = false)
        var establishes = 0
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            establishes++
            if (establishes == 1) mockk<ParcelFileDescriptor>(relaxed = true) else null
        }

        startTunnel()

        // Sticky: the Error that said it is replaced by Reconnecting at once.
        assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED, BirdoVpnService.killSwitchNotArmedFlow.value)

        // The re-dial's block comes up.
        every { anyConstructed<VpnService.Builder>().establish() } returns mockk(relaxed = true)
        val activate = BirdoVpnService::class.java.getDeclaredMethod("activateKillSwitch")
        activate.isAccessible = true
        activate.invoke(service)
        assertNull(BirdoVpnService.killSwitchNotArmedFlow.value)

        // …and a stop ends a warning that is still up.
        val notArmed = BirdoVpnService::class.java.getDeclaredField("_killSwitchNotArmedFlow")
        notArmed.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        (notArmed.get(null) as kotlinx.coroutines.flow.MutableStateFlow<String?>).value = SessionCopy.KILL_SWITCH_NOT_ARMED
        val stop = BirdoVpnService::class.java.getDeclaredMethod("stopTunnel", VpnState.Error::class.java, Boolean::class.javaPrimitiveType)
        stop.isAccessible = true
        stop.invoke(service, null, true)
        assertNull(BirdoVpnService.killSwitchNotArmedFlow.value)
    }

    private fun setNotArmed(value: String?) {
        val f = BirdoVpnService::class.java.getDeclaredField("_killSwitchNotArmedFlow")
        f.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        (f.get(null) as kotlinx.coroutines.flow.MutableStateFlow<String?>).value = value
    }

    @Test
    fun `the not-armed warning ends when the re-dial's tunnel takes the traffic`() {
        setNotArmed(SessionCopy.KILL_SWITCH_NOT_ARMED)

        // The tunnel is up and the probe is still waiting for its handshake.
        startTunnelWithPollingProbe()
        try {
            assertEquals(VpnState.Connecting, BirdoVpnService.currentState)
            // It used to clear only at Connected: up to the whole probe window
            // of "traffic is NOT protected" over a tunnel carrying it.
            assertNull(BirdoVpnService.killSwitchNotArmedFlow.value)
        } finally {
            BirdoVpnService::class.java.getDeclaredMethod("cleanupTunnel").apply { isAccessible = true }.invoke(service)
        }
    }

    @Test
    fun `turning the kill switch off ends the not-armed warning, unless Android's lockdown is on`() {
        val update = BirdoVpnService::class.java.getDeclaredMethod("handleUpdateSettings", Intent::class.java)
        update.isAccessible = true
        val off = mockk<Intent>(relaxed = true) {
            every { getBooleanExtra(BirdoVpnService.EXTRA_KILL_SWITCH, any()) } returns false
        }
        val lockdown = BirdoVpnService::class.java.getDeclaredField("lockdownActive").apply { isAccessible = true }

        lockdown.setBoolean(null, true)
        try {
            setNotArmed(SessionCopy.KILL_SWITCH_NOT_ARMED_LOCKDOWN)
            update.invoke(service, off)
            // The OS is still blocking; the warning about it stands.
            assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED_LOCKDOWN, BirdoVpnService.killSwitchNotArmedFlow.value)
        } finally {
            lockdown.setBoolean(null, false)
        }

        setNotArmed(SessionCopy.KILL_SWITCH_NOT_ARMED)
        update.invoke(service, off)
        assertNull(BirdoVpnService.killSwitchNotArmedFlow.value)
    }

    @Test
    fun `turning the kill switch off also withdraws the could-not-be-armed alert`() {
        val update = BirdoVpnService::class.java.getDeclaredMethod("handleUpdateSettings", Intent::class.java)
        update.isAccessible = true
        val off = mockk<Intent>(relaxed = true) {
            every { getBooleanExtra(BirdoVpnService.EXTRA_KILL_SWITCH, any()) } returns false
        }
        setNotArmed(SessionCopy.KILL_SWITCH_NOT_ARMED)
        setField("postedAlertKey", "DIED_AFTER_HANDSHAKE:${SessionCopy.KILL_SWITCH_NOT_ARMED}:false")

        update.invoke(service, off)

        // The warning went (N5); its alert stayed in the shade.
        verify(exactly = 1) { notifications.cancelAlert() }
        assertNull(field("postedAlertKey"))
    }

    @Test
    fun `a block that comes up withdraws the could-not-be-armed alert with the warning`() {
        setNotArmed(SessionCopy.KILL_SWITCH_NOT_ARMED)
        setField("postedAlertKey", "DIED_AFTER_HANDSHAKE:${SessionCopy.KILL_SWITCH_NOT_ARMED}:false")
        val activate = BirdoVpnService::class.java.getDeclaredMethod("activateKillSwitch").apply { isAccessible = true }

        activate.invoke(service)

        // The arm cleared the warning and left its alert in the shade (#7).
        assertNull(BirdoVpnService.killSwitchNotArmedFlow.value)
        verify(exactly = 1) { notifications.cancelAlert() }
    }

    @Test
    fun `turning the kill switch off withdraws a not-armed alert even when the warning is already gone`() {
        val update = BirdoVpnService::class.java.getDeclaredMethod("handleUpdateSettings", Intent::class.java)
        update.isAccessible = true
        val off = mockk<Intent>(relaxed = true) {
            every { getBooleanExtra(BirdoVpnService.EXTRA_KILL_SWITCH, any()) } returns false
        }
        setNotArmed(null)
        setField("postedAlertKey", "DIED_AFTER_HANDSHAKE:${SessionCopy.KILL_SWITCH_NOT_ARMED}:false")

        update.invoke(service, off)

        // Keyed on the alert, not on the warning (#7).
        verify(exactly = 1) { notifications.cancelAlert() }
    }

    @Test
    fun `the not-armed withdraw runs on the main thread, and spares an alert posted before it runs`() {
        val main = mutableListOf<() -> Unit>()
        service.onMain = { block -> main += block }
        setNotArmed(SessionCopy.KILL_SWITCH_NOT_ARMED)
        setField("postedAlertKey", "DIED_AFTER_HANDSHAKE:${SessionCopy.KILL_SWITCH_NOT_ARMED}:false")
        val activate = BirdoVpnService::class.java.getDeclaredMethod("activateKillSwitch").apply { isAccessible = true }

        // The block comes up on the executor: the warning ends there.
        activate.invoke(service)

        // The alert is not touched from the executor (round 6, P3-4).
        verify(exactly = 0) { notifications.cancelAlert() }
        assertEquals(1, main.size)
        // The render collector posts a newer alert before the withdraw runs.
        setField("postedAlertKey", "TRANSIENT:Couldn't reach BirdoVPN.:false")
        main.forEach { it() }

        // A stale key read on the executor used to remove that newer alert.
        verify(exactly = 0) { notifications.cancelAlert() }
        assertEquals("TRANSIENT:Couldn't reach BirdoVPN.:false", field("postedAlertKey"))
    }

    @Test
    fun `the alert is not withdrawn over a stale Connected while the kill switch could not be armed`() {
        val inputClass = Class.forName("app.birdo.vpn.service.BirdoVpnService\$RenderInput")
        val ctor = inputClass.declaredConstructors.single().apply { isAccessible = true }
        val render = BirdoVpnService::class.java.getDeclaredMethod("renderAlert", inputClass).apply { isAccessible = true }
        BirdoVpnService.uiForeground = false
        setField("postedAlertKey", "posted")

        // The warning is up; VpnManager has not seen the Error yet and still
        // says Connected. Withdrawing here, and re-posting for the Error a
        // moment later, fired the alert twice.
        render.invoke(service, ctor.newInstance(VpnState.Connected, false, false, false, SessionCopy.KILL_SWITCH_NOT_ARMED))
        verify(exactly = 0) { notifications.cancelAlert() }

        // A real Connected comes with the warning cleared: withdrawn then.
        render.invoke(service, ctor.newInstance(VpnState.Connected, false, false, false, null))
        verify(exactly = 1) { notifications.cancelAlert() }
    }

    /**
     * MR-938 follow-up: a refused widget tap's alert offers Reconnect, which
     * starts this service. Its render loop posting the same failure as well
     * was two heads-ups for one fault; it replaces the widget's instead.
     */
    @Test
    fun `the service's alert replaces a refused widget tap's, never sounding beside it`() {
        val inputClass = Class.forName("app.birdo.vpn.service.BirdoVpnService\$RenderInput")
        val ctor = inputClass.declaredConstructors.single().apply { isAccessible = true }
        val render = BirdoVpnService::class.java.getDeclaredMethod("renderAlert", inputClass).apply { isAccessible = true }
        BirdoVpnService.uiForeground = false

        render.invoke(
            service,
            ctor.newInstance(VpnState.Error(SessionCopy.ENGINE_FAILED, FailureKind.TRANSIENT), false, false, false, null),
        )

        verifyOrder {
            notifications.cancelAlert(VpnNotificationManager.TAP_REFUSED_NOTIFICATION_ID)
            notifications.postAlert(any())
        }
    }

    @Test
    fun `under Android's lockdown the failure does not claim traffic is unprotected`() {
        arrangeTunnelStart(protectSucceeds = false)
        var establishes = 0
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            establishes++
            if (establishes == 1) mockk<ParcelFileDescriptor>(relaxed = true) else null
        }
        val lockdown = BirdoVpnService::class.java.getDeclaredField("lockdownActive")
        lockdown.isAccessible = true
        lockdown.setBoolean(null, true)
        try {
            startTunnel()
        } finally {
            lockdown.setBoolean(null, false)
        }

        // REVIEW-AND-005: the OS is still blocking.
        val error = BirdoVpnService.currentState as VpnState.Error
        assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED_LOCKDOWN, error.message)
        assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED_LOCKDOWN, BirdoVpnService.killSwitchNotArmedFlow.value)
    }

    @Test
    fun `a dead stealth tunnel whose block cannot be armed says so instead of the tunnel error`() {
        setKillSwitchEnabled(true)
        every { anyConstructed<VpnService.Builder>().establish() } returns null
        setField("tunnelHandle", 7)
        // No handshake over the last transport there is: the path that used
        // to arm the block and publish NO_TUNNEL whatever the arm did.
        probeVerdict(TransportProbe.Result.BLOCKED, onStealthTransport = true)

        val error = BirdoVpnService.currentState as VpnState.Error
        assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED, error.message)
        assertEquals(FailureKind.NEVER_ESTABLISHED, error.kind)
        // Still torn down: the tunnel that never handshook is gone either way.
        verify { WgNative.turnOff(7) }
    }

    // ── NEW-3: an interrupted arm on a live transition is not silent ─────

    @Test
    fun `an interrupted arm on a live, current transition is a failure to arm, said out loud`() {
        setKillSwitchEnabled(true)
        BirdoVpnService.uiForeground = false
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            Thread.currentThread().interrupt()
            null
        }
        setField("tunnelHandle", 7)
        try {
            probeVerdict(TransportProbe.Result.BLOCKED, onStealthTransport = true)

            // ABANDONED used to publish nothing here: the handler's tunnel was
            // gone, no block, and the state stayed what it was.
            val error = BirdoVpnService.currentState as VpnState.Error
            assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED, error.message)
        } finally {
            Thread.interrupted()
        }
    }

    @Test
    fun `an interrupted re-arm for an invalidated session says the block is not up`() {
        BirdoVpnService.uiForeground = false
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            Thread.currentThread().interrupt()
            null
        }
        val block = BirdoVpnService::class.java.getDeclaredMethod("handleKillSwitchBlock").apply { isAccessible = true }
        try {
            block.invoke(service)

            val error = BirdoVpnService.currentState as VpnState.Error
            assertEquals(SessionCopy.KILL_SWITCH_NOT_ARMED, error.message)
            assertEquals(FailureKind.VPN_PERMISSION_REQUIRED, error.kind)
        } finally {
            Thread.interrupted()
        }
    }

    // ── P2-1: a teardown is not a failure of the control ─────────────────

    @Test
    fun `a service destroyed while it arms publishes no kill-switch failure`() {
        setKillSwitchEnabled(true)
        BirdoVpnService.uiForeground = false
        every { anyConstructed<VpnService.Builder>().establish() } answers {
            // onDestroy lands while the retry waits.
            Thread {
                Thread.sleep(80)
                setField("destroyed", true)
            }.start()
            null
        }
        setField("tunnelHandle", 7)

        probeVerdict(TransportProbe.Result.BLOCKED, onStealthTransport = true)

        // "Traffic is NOT protected" over a teardown was an alarm about nothing.
        assertFalse(
            "a teardown published the kill-switch failure",
            (BirdoVpnService.currentState as? VpnState.Error)?.message?.startsWith("Kill switch could not be armed") == true,
        )
        verify(exactly = 0) { notifications.postAlert(any()) }
    }

    @Test
    fun `the block flag is cleared when onDestroy closes a held block`() {
        setField("vpnInterface", mockk<ParcelFileDescriptor>(relaxed = true))
        val flag = BirdoVpnService::class.java.getDeclaredField("_killSwitchActiveFlow")
        flag.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        (flag.get(null) as kotlinx.coroutines.flow.MutableStateFlow<Boolean>).value = true

        service.onDestroy()

        // Process-wide, it outlived the instance: VpnManager went on believing
        // in a block that onDestroy's cleanup had closed.
        assertFalse(BirdoVpnService.killSwitchActive)
    }

    // ── P1-dk-orphan-daemon-threads ──────────────────────────────────────

    private fun probeThreads(): Set<Thread> =
        Thread.getAllStackTraces().keys.filter { it.name == "birdo-transport-probe" && it.isAlive }.toSet()

    /** A tunnel up on handle 7 whose probe is mid-window: wg-go readable, no handshake yet. */
    private fun startTunnelWithPollingProbe(): Thread {
        arrangeTunnelStart(protectSucceeds = true)
        every { WgNative.canReadConfig() } returns true
        every { WgNative.getConfig(7) } returns "last_handshake_time_sec=0\n"
        val before = probeThreads()
        startTunnel()
        return (probeThreads() - before).single()
    }

    @Test
    fun `tearing the data plane down stops the transport probe instead of leaving it to run out`() {
        val probe = startTunnelWithPollingProbe()

        val cleanup = BirdoVpnService::class.java.getDeclaredMethod("cleanupTunnel")
        cleanup.isAccessible = true
        cleanup.invoke(service)

        // Interrupted and joined before cleanup returned. Untracked, it slept
        // on to its next poll (and up to the whole window), holding the service.
        assertFalse("the transport probe outlived the data plane it was probing", probe.isAlive)
    }

    @Test
    fun `a wedged wg-go read holds a teardown for a tenth of a second, not half of one`() {
        arrangeTunnelStart(protectSucceeds = true)
        every { WgNative.canReadConfig() } returns true
        val inRead = java.util.concurrent.CountDownLatch(1)
        val released = java.util.concurrent.atomic.AtomicBoolean(false)
        every { WgNative.getConfig(7) } answers {
            inRead.countDown()
            // A JNI read that does not answer an interrupt.
            val giveUpAt = System.currentTimeMillis() + 3_000
            while (!released.get() && System.currentTimeMillis() < giveUpAt) {
                try { Thread.sleep(5) } catch (_: InterruptedException) { /* wedged: ignores it */ }
            }
            "last_handshake_time_sec=0\n"
        }
        startTunnel()
        assertTrue("the probe never reached wg-go", inRead.await(2, java.util.concurrent.TimeUnit.SECONDS))

        val cleanup = BirdoVpnService::class.java.getDeclaredMethod("cleanupTunnel")
        cleanup.isAccessible = true
        val started = System.nanoTime()
        try {
            cleanup.invoke(service)
        } finally {
            released.set(true)
        }
        val waitedMs = (System.nanoTime() - started) / 1_000_000

        // The join runs on the tunnel executor or the main thread; every
        // transition waited out its 500 ms cap behind a wedged read.
        assertTrue("the teardown waited $waitedMs ms on a wedged probe", waitedMs < 350)
    }

    @Test
    fun `onDestroy leaves no transport probe running`() {
        val probe = startTunnelWithPollingProbe()

        service.onDestroy()

        assertFalse("the transport probe outlived the service", probe.isAlive)
    }

    // ── MR-1003: a setup step that hangs does not hold the tunnel thread ─

    /** A mocked step that ends at [release], or after 5 s: waiting for it fails a test, it does not hang the suite. */
    private class HungStep {
        private val gate = java.util.concurrent.CountDownLatch(1)
        @Volatile var reached = false
        fun hang() { reached = true; gate.await(5, java.util.concurrent.TimeUnit.SECONDS) }
        fun release() = gate.countDown()
    }

    /** Runs [block] on this thread, as the tunnel executor would, and fails when it waited for the [HungStep]. */
    private fun withoutWaitingForTheStep(block: () -> Unit) {
        val started = System.nanoTime()
        block()
        val waitedMs = (System.nanoTime() - started) / 1_000_000
        assertTrue("the tunnel thread waited $waitedMs ms for a hung step", waitedMs < 3_000)
    }

    /** A Stealth config whose Xray start is [hung]. Gives the number of times Xray was stopped so far. */
    private fun arrangeHungStealth(hung: HungStep): AtomicInteger {
        arrangeTunnelStart(protectSucceeds = true)
        setField("stealthRequested", true)
        service.setupStepLimitMs = 100
        mockkObject(XrayManager)
        val stops = AtomicInteger(0)
        every { XrayManager.isAvailable(any()) } returns true
        every { XrayManager.stop() } answers { stops.incrementAndGet(); Unit }
        coEvery { XrayManager.start(any(), any(), any(), any()) } answers { hung.hang(); true }
        BirdoVpnService.setConfig(stealthGrantWithoutEndpoint().copy(xrayEndpoint = "203.0.113.7:443"))
        return stops
    }

    /** [arrangeHungStealth], and the START that runs into it. */
    private fun startTunnelWithHungStealth(hung: HungStep): AtomicInteger {
        val stops = arrangeHungStealth(hung)
        withoutWaitingForTheStep { startTunnel() }
        return stops
    }

    /** A START as the app sends it: through onStartCommand, onto the service's one tunnel thread. */
    private fun sendStart(stealth: Boolean) {
        val start = mockk<Intent>(relaxed = true) {
            every { this@mockk.action } returns BirdoVpnService.ACTION_START
            every { getStringExtra(any()) } returns null
            every { getStringArrayExtra(any()) } returns null
            every { getBooleanExtra(BirdoVpnService.EXTRA_KILL_SWITCH, any()) } returns true
            every { getBooleanExtra(BirdoVpnService.EXTRA_STEALTH_REQUESTED, any()) } returns stealth
        }
        service.onStartCommand(start, 0, 1)
    }

    @Test
    fun `the next connect, without Stealth, comes up while the Stealth start before it still hangs`() {
        val hung = HungStep()
        val stops = arrangeHungStealth(hung)
        sendStart(stealth = true)
        waitFor("the Stealth start to hang") { hung.reached }

        BirdoVpnService.setConfig(stealthGrantWithoutEndpoint().copy(stealthEnabled = false))
        sendStart(stealth = false)

        // waitFor gives up after 3 s, the hung step after 5: this cannot pass by waiting for it.
        waitFor("the next connect to come up") { BirdoVpnService.currentState == VpnState.Connected }
        verify(exactly = 1) { WgNative.turnOn(any(), any(), any()) }
        assertFalse(BirdoVpnService.stealthActive)

        // The first one's late end takes its own Xray down, and nothing of the session that runs now.
        val before = stops.get()
        hung.release()
        waitFor("the late Xray to be stopped") { stops.get() > before }
        assertEquals(VpnState.Connected, BirdoVpnService.currentState)
        assertEquals(7, field("tunnelHandle"))
    }

    @Test
    fun `a Stealth start that hangs fails the setup with the block up, and is stopped when it ends after all`() {
        mockkObject(FaultReporter)
        every { FaultReporter.report(any(), any(), any(), any()) } just Runs
        val hung = HungStep()

        val stops = startTunnelWithHungStealth(hung)

        // The same end as any other Stealth that does not start.
        val error = BirdoVpnService.currentState as VpnState.Error
        assertEquals(SessionCopy.STEALTH_FAILED, error.message)
        assertEquals(FailureKind.STEALTH_FAILED, error.kind)
        assertTrue(BirdoVpnService.killSwitchActive)
        assertFalse(BirdoVpnService.stealthActive)
        verify(exactly = 0) { WgNative.turnOn(any(), any(), any()) }
        verify(exactly = 1) {
            FaultReporter.report(FaultReporter.PATH_CONNECT, "setup_step_timed_out", any(), any())
        }

        // It ends late: an Xray nobody uses any more must not stay up.
        val before = stops.get()
        hung.release()
        waitFor("the late Xray to be stopped") { stops.get() > before }
    }

    @Test
    fun `a Stealth start that ends after the service is gone is stopped as well`() {
        val hung = HungStep()
        val stops = startTunnelWithHungStealth(hung)
        service.onDestroy()

        val before = stops.get()
        hung.release()

        // The tunnel executor takes nothing any more by now.
        waitFor("the late Xray to be stopped") { stops.get() > before }
    }

    @Test
    fun `a Stealth start that ends late does not stop the Stealth of a newer session`() {
        val hung = HungStep()
        val stops = startTunnelWithHungStealth(hung)
        @Suppress("UNCHECKED_CAST")
        (field("_stealthActiveFlow") as kotlinx.coroutines.flow.MutableStateFlow<Boolean>).value = true

        val before = stops.get()
        hung.release()

        // The end is acted on at once, so this is long enough to see it.
        Thread.sleep(300)
        assertEquals("the late end stopped the newer session's Xray", before, stops.get())
    }

    /** Every key exchange is [hung]; when it ends, it has derived a PSK. Gives whether a PSK was taken back. */
    private fun arrangeHungKeyExchange(hung: HungStep): AtomicBoolean {
        every { prefs.quantumProtectionEnabled } returns true
        recordPq()
        service.setupStepLimitMs = 100
        coEvery { BirdoPqManager.performKeyExchange(any(), any(), any()) } answers {
            hung.hang()
            PqExchange.Derived("AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM=")
        }
        // Without a key: every other stop names the pair of its session.
        val takenBack = AtomicBoolean(false)
        every { BirdoPqManager.stop(null) } answers { takenBack.set(true) }
        return takenBack
    }

    @Test
    fun `a key exchange that hangs fails the setup with no tunnel, and leaves no PSK when it ends after all`() {
        arrangeTunnelStart(protectSucceeds = true)
        val hung = HungStep()
        val takenBack = arrangeHungKeyExchange(hung)
        setField("sessionPqKey", "pq-key-A")
        BirdoVpnService.setConfig(quantumGrant("203.0.113.7:51820"))

        withoutWaitingForTheStep { startTunnel() }

        val error = BirdoVpnService.currentState as VpnState.Error
        assertEquals(SessionCopy.QUANTUM_FAILED, error.message)
        assertEquals(FailureKind.QUANTUM_FAILED, error.kind)
        assertTrue(BirdoVpnService.killSwitchActive)
        assertFalse(BirdoVpnService.quantumActive)
        verify(exactly = 0) { WgNative.turnOn(any(), any(), any()) }

        assertFalse(takenBack.get())
        hung.release()
        waitFor("the late PSK to be wiped") { takenBack.get() }
    }

    @Test
    fun `a live rebuild whose key exchange hangs keeps the old session`() {
        val order = mutableListOf<String>()
        val gen = arrangeLiveSession(order)
        val hung = HungStep()
        arrangeHungKeyExchange(hung)
        setField("sessionPqKey", "pq-key-A")
        BirdoVpnService.setRebuildConfig(quantumGrant("198.51.100.9:51820", keyId = "key-456"))
        val outcome = BirdoVpnService.expectLiveRebuild(47L)

        withoutWaitingForTheStep { liveRebuild(gen, 47L, pqKey = "pq-key-B") }
        hung.release()

        assertTrue(outcome.isCompleted)
        assertEquals(LiveRebuildPolicy.Event.FAILED_BEFORE_SWAP, kotlinx.coroutines.runBlocking { outcome.await() })
        assertFalse(order.any { it.startsWith("turnOff") || it == "turnOn" })
        assertEquals(VpnState.Connected, BirdoVpnService.currentState)
        assertEquals(7, field("tunnelHandle"))
        assertEquals("pq-key-A", field("sessionPqKey"))
    }

    // ── P1-dk-probe-skip-on-unstarted-stealth ────────────────────────────

    private fun stealthGrantWithoutEndpoint() = ConnectResponse(
        success = true,
        privateKey = PRIVATE_KEY,
        serverPublicKey = SERVER_KEY,
        endpoint = "203.0.113.7:51820",
        assignedIp = "10.100.0.2",
        allowedIps = listOf("0.0.0.0/0", "::/0"),
        stealthEnabled = true,
        xrayEndpoint = null,
    )

    @Test
    fun `a Stealth grant with no endpoint is refused, never dialled as plain WireGuard`() {
        arrangeTunnelStart(protectSucceeds = true)
        setField("stealthRequested", true)
        mockkObject(XrayManager)
        every { XrayManager.stop() } just Runs
        BirdoVpnService.setConfig(stealthGrantWithoutEndpoint())

        startTunnel()

        val error = BirdoVpnService.currentState as VpnState.Error
        assertEquals(SessionCopy.STEALTH_FAILED, error.message)
        assertEquals(FailureKind.STEALTH_FAILED, error.kind)
        // Nothing went out unwrapped: no Xray, no wg-go, and the block is up.
        io.mockk.coVerify(exactly = 0) { XrayManager.start(any(), any(), any(), any()) }
        verify(exactly = 0) { WgNative.turnOn(any(), any(), any()) }
        assertTrue(BirdoVpnService.killSwitchActive)
        assertFalse(BirdoVpnService.stealthActive)
    }

    // ── Stealth on a plan without it (review of #463, P1 on main) ────────

    @Test
    fun `a START's Stealth request is what the service judges by`() {
        val order = arrangeTunnelStart(protectSucceeds = true)
        // The stored setting is OFF; the dial asked for Stealth anyway (it was
        // on when VpnManager dialled), and the server did not grant it.
        every { prefs.stealthModeEnabled } returns false
        BirdoVpnService.setConfig(
            ConnectResponse(
                success = true,
                privateKey = PRIVATE_KEY,
                serverPublicKey = SERVER_KEY,
                endpoint = "203.0.113.7:51820",
                assignedIp = "10.100.0.2",
                allowedIps = listOf("0.0.0.0/0", "::/0"),
                stealthEnabled = false,
            ),
        )
        val start = mockk<Intent>(relaxed = true) {
            every { getBooleanExtra(BirdoVpnService.EXTRA_STEALTH_REQUESTED, any()) } returns true
            every { getBooleanExtra(BirdoVpnService.EXTRA_KILL_SWITCH, any()) } returns true
            every { getStringArrayExtra(any()) } returns null
        }
        val handleStart = BirdoVpnService::class.java.getDeclaredMethod("handleStart", Intent::class.java, Long::class.javaPrimitiveType)
        handleStart.isAccessible = true

        handleStart.invoke(service, start, (field("transitionGen") as AtomicLong).get())

        // Read from the intent, not the setting: refused, never dialled direct.
        assertTrue(order.isEmpty())
        assertEquals(FailureKind.STEALTH_FAILED, (BirdoVpnService.currentState as VpnState.Error).kind)
    }

    @Test
    fun `a stored Stealth setting this dial did not ask for is no refusal`() {
        val order = arrangeTunnelStart(protectSucceeds = true)
        // The downgraded user's stored setting; VpnManager did not ask for it.
        every { prefs.stealthModeEnabled } returns true
        setField("stealthRequested", false)

        startTunnel()

        // The service used to re-read the setting and refuse every connect
        // with a terminal STEALTH_FAILED the user could not turn off.
        assertEquals("turnOn", order.first())
        waitFor("the probe verdict") { BirdoVpnService.currentState == VpnState.Connected }
    }

    @Test
    fun `a Stealth request refused for the plan connects direct instead of failing`() {
        val order = arrangeTunnelStart(protectSucceeds = true)
        setField("stealthRequested", true)
        BirdoVpnService.setConfig(
            ConnectResponse(
                success = true,
                privateKey = PRIVATE_KEY,
                serverPublicKey = SERVER_KEY,
                endpoint = "203.0.113.7:51820",
                assignedIp = "10.100.0.2",
                allowedIps = listOf("0.0.0.0/0", "::/0"),
                stealthEnabled = false,
                stealthUnavailableReason = "entitlement",
            ),
        )

        startTunnel()

        assertEquals("turnOn", order.first())
        assertFalse(BirdoVpnService.stealthActive)
        waitFor("the probe verdict") { BirdoVpnService.currentState == VpnState.Connected }
    }

    @Test
    fun `a Stealth request not granted for any other reason still fails closed`() {
        val order = arrangeTunnelStart(protectSucceeds = true)
        setField("stealthRequested", true)
        BirdoVpnService.setConfig(
            ConnectResponse(
                success = true,
                privateKey = PRIVATE_KEY,
                serverPublicKey = SERVER_KEY,
                endpoint = "203.0.113.7:51820",
                assignedIp = "10.100.0.2",
                allowedIps = listOf("0.0.0.0/0", "::/0"),
                stealthEnabled = false,
                stealthUnavailableReason = "unconfigured",
            ),
        )

        startTunnel()

        assertTrue(order.isEmpty())
        assertEquals(FailureKind.STEALTH_FAILED, (BirdoVpnService.currentState as VpnState.Error).kind)
    }

    @Test
    fun `a stealth grant the user did not ask for still dials direct, and is probed as direct`() {
        val order = arrangeTunnelStart(protectSucceeds = true)
        BirdoVpnService.setConfig(stealthGrantWithoutEndpoint())

        startTunnel()

        // An Adaptive Transport fallback, say: nothing on screen claims
        // Stealth, and the probe's verdict decides.
        assertEquals("turnOn", order.first())
        assertFalse(BirdoVpnService.stealthActive)
        waitFor("the probe verdict") { BirdoVpnService.currentState == VpnState.Connected }
    }

    // ── MR-953 F5 (review of #622): every way out of Stealth ends it ─────
    //
    // The Stealth flag outlived failed and abandoned setups: only stopTunnel
    // and switchTeardown reset it. A Stealth connect that timed out on a
    // network blocking DoH left it true with no Xray running, and DohResolver
    // then failed closed for the life of the process, sign-in included. Each
    // test below starts from a running Stealth session and takes one exit.

    private fun stealthFlag(): kotlinx.coroutines.flow.MutableStateFlow<Boolean> {
        val f = BirdoVpnService::class.java.getDeclaredField("_stealthActiveFlow")
        f.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        return f.get(null) as kotlinx.coroutines.flow.MutableStateFlow<Boolean>
    }

    private fun invokePrivate(name: String, types: Array<Class<*>>, vararg args: Any?): Any? =
        BirdoVpnService::class.java.getDeclaredMethod(name, *types).apply { isAccessible = true }.invoke(service, *args)

    private fun publish(state: VpnState) {
        BirdoVpnService.Companion::class.java.getDeclaredMethod("updateState", VpnState::class.java)
            .apply { isAccessible = true }
            .invoke(BirdoVpnService.Companion, state)
    }

    private fun currentGen(): Long = (field("transitionGen") as AtomicLong).get()

    /** Xray is up and Stealth is on when [exit] runs; Stealth must be over after it. */
    private fun assertExitEndsStealth(exit: String, run: () -> Unit) {
        mockkObject(XrayManager)
        every { XrayManager.stop() } just Runs
        stealthFlag().value = true
        run()
        waitFor("$exit to end Stealth") { !BirdoVpnService.stealthActive }
        verify(atLeast = 1) { XrayManager.stop() }
    }

    @Test
    fun `a stealth connect that times out ends stealth`() {
        assertExitEndsStealth("the connect timeout") {
            publish(VpnState.StealthConnecting)
            invokePrivate("onConnectTimeout", emptyArray())
        }
    }

    @Test
    fun `a failed stealth setup ends stealth`() {
        assertExitEndsStealth("failSetup") {
            invokePrivate(
                "failSetup",
                arrayOf(Long::class.javaPrimitiveType!!, String::class.java, FailureKind::class.java),
                currentGen(),
                SessionCopy.STEALTH_FAILED,
                FailureKind.STEALTH_FAILED,
            )
        }
    }

    @Test
    fun `a stealth setup a newer transition superseded ends stealth`() {
        assertExitEndsStealth("supersededAt") {
            val stale = currentGen()
            (field("transitionGen") as AtomicLong).incrementAndGet()
            val abandoned = invokePrivate(
                "supersededAt",
                arrayOf(Long::class.javaPrimitiveType!!, String::class.java),
                stale,
                "test",
            )
            assertEquals(true, abandoned)
        }
    }

    @Test
    fun `xray exiting on its own ends stealth`() {
        assertExitEndsStealth("onXrayExited") {
            setField("tunnelHandle", 7)
            invokePrivate("onXrayExited", arrayOf(Long::class.javaPrimitiveType!!), currentGen())
        }
    }

    @Test
    fun `releasing a give-up's block ends stealth`() {
        assertExitEndsStealth("handleReleaseBlock") {
            invokePrivate("handleReleaseBlock", emptyArray())
        }
    }

    @Test
    fun `onDestroy ends stealth`() {
        assertExitEndsStealth("onDestroy") { service.onDestroy() }
    }

    @Test
    fun `a stop ends stealth`() {
        assertExitEndsStealth("stopTunnel") {
            invokePrivate(
                "stopTunnel",
                arrayOf(VpnState.Error::class.java, Boolean::class.javaPrimitiveType!!),
                null,
                false,
            )
        }
    }

    @Test
    fun `a switch teardown ends stealth`() {
        assertExitEndsStealth("switchTeardown") {
            invokePrivate("switchTeardown", arrayOf(Intent::class.java), intentWith(BirdoVpnService.ACTION_SWITCH_TEARDOWN))
        }
    }

    /**
     * Review of #622, item 2. A server switch or a re-dial is the same
     * Stealth session the user started, and the re-dial's /connect usually
     * reuses the bypass client's pooled connection, so it makes no lookup of
     * its own. The system answer from before Stealth must survive it, or the
     * next network change leaves every heartbeat without an address: reaped
     * after five minutes, then a cycle. An error stop keeps it too. Only a
     * stop the user asked for forgets it.
     */
    @Test
    fun `a switch, a re-dial and an error stop keep the pre-stealth answer, a user stop forgets it`() {
        val cacheField = app.birdo.vpn.data.network.DohResolver::class.java.getDeclaredField("remembered")
        cacheField.isAccessible = true
        @Suppress("UNCHECKED_CAST")
        val live = cacheField.get(app.birdo.vpn.data.network.DohResolver)
            as MutableMap<String, app.birdo.vpn.data.network.DohResolver.Remembered>
        val answer = listOf(java.net.InetAddress.getByAddress("api.birdo.app", byteArrayOf(198.toByte(), 51, 100, 7)))
        var systemCalls = 0
        // The heartbeat's lookup once the pooled connection is gone: DoH blocked.
        val beat = {
            app.birdo.vpn.data.network.DohResolver.resolveWith(
                "api.birdo.app",
                { throw java.io.IOException("DoH blocked") },
                { systemCalls++; answer },
                { BirdoVpnService.stealthActive },
                live,
                { 2_000L },
            )
        }
        val stop = { userInitiated: Boolean ->
            invokePrivate(
                "stopTunnel",
                arrayOf(VpnState.Error::class.java, Boolean::class.javaPrimitiveType!!),
                null,
                userInitiated,
            )
        }
        mockkObject(XrayManager)
        every { XrayManager.stop() } just Runs
        try {
            // The connect-time lookup, before Stealth began.
            live["api.birdo.app"] = app.birdo.vpn.data.network.DohResolver.Remembered(answer, 1_000L, fromSystem = true)

            stealthFlag().value = true
            invokePrivate("switchTeardown", arrayOf(Intent::class.java), intentWith(BirdoVpnService.ACTION_SWITCH_TEARDOWN))
            assertFalse(BirdoVpnService.stealthActive)
            // The re-dial is Stealth again and made no lookup.
            stealthFlag().value = true
            assertEquals(answer, beat())

            stop(false)
            stealthFlag().value = true
            assertEquals("an error stop forgot the answer", answer, beat())

            stop(true)
            stealthFlag().value = true
            try {
                beat()
                org.junit.Assert.fail("a user stop must forget the system answer")
            } catch (_: java.net.UnknownHostException) {
            }
            assertEquals("a NEW system-resolver query was made during Stealth", 0, systemCalls)
        } finally {
            live.clear()
        }
    }

    /**
     * Review of #622: the Stealth flag is written only by setStealthActive, so
     * one place says when a Stealth session starts and ends. Every use of `_stealthActiveFlow` is accounted for by name: its
     * declaration, the public getter, and the function each other use is in.
     */
    @Test
    fun `the stealth flag is written only inside setStealthActive`() {
        var dir = java.io.File("").absoluteFile
        while (!java.io.File(dir, "settings.gradle.kts").isFile) dir = dir.parentFile ?: error("repo root not found")
        // Code only: KDoc and comment lines are dropped, so a comment naming
        // the flow is not taken for a use.
        val code = java.io.File(dir, "app/src/main/java/app/birdo/vpn/service/BirdoVpnService.kt").readText()
            .replace("\r\n", "\n")
            .lines()
            .filterNot { line -> line.trimStart().let { it.startsWith("//") || it.startsWith("/*") || it.startsWith("*") } }
            .joinToString("\n")
        val uses = Regex("""\b_stealthActiveFlow\b""").findAll(code).map { m ->
            val lineStart = code.lastIndexOf('\n', m.range.first) + 1
            val lineEnd = code.indexOf('\n', m.range.first).let { if (it < 0) code.length else it }
            when (code.substring(lineStart, lineEnd).trim()) {
                "private val _stealthActiveFlow = MutableStateFlow(false)" -> "declaration"
                "val stealthActive: Boolean get() = _stealthActiveFlow.value" -> "getter"
                else -> "inside " + (
                    Regex("""\bfun\s+(\w+)\s*\(""").findAll(code.substring(0, m.range.first)).lastOrNull()
                        ?.groupValues?.get(1) ?: "?"
                    )
            }
        }.toList()
        assertEquals(listOf("declaration", "getter", "inside setStealthActive"), uses)
    }

    /**
     * The rest of the exits (the transport probe's no-handshake failure, an
     * interrupted setup) reach the reset the same way. A stop of Xray that is
     * not on the list below would be a way out that skips the reset.
     */
    @Test
    fun `stopping xray ends stealth, and only the two callers on the list stop it`() {
        assertExitEndsStealth("cleanupStealthAndQuantum") {
            invokePrivate("cleanupStealthAndQuantum", emptyArray())
        }
        var dir = java.io.File("").absoluteFile
        while (!java.io.File(dir, "settings.gradle.kts").isFile) dir = dir.parentFile ?: error("repo root not found")
        val main = java.io.File(dir, "app/src/main/java")
        val stops = main.walkTopDown().filter { it.isFile && it.extension == "kt" }.flatMap { file ->
            val text = file.readText().replace("\r\n", "\n")
            Regex("""XrayManager\.stop\(""").findAll(text).map { m ->
                val fn = text.substring(0, m.range.first).substringAfterLast("private fun ").substringBefore("(")
                "${file.name}:$fn"
            }
        }.toList()
        // Who may stop Xray, and why that leaves no Stealth session without Xray.
        val allowed = mapOf(
            "BirdoVpnService.kt:startTunnel" to
                "takes back a start of Xray that hung and came up after its setup had failed (MR-1003). It runs " +
                "only while Stealth is off, so it stops no running session and there is no flag to reset.",
            "BirdoVpnService.kt:cleanupStealthAndQuantum" to
                "the end of every session and of every failed or abandoned setup. It ends Stealth itself, as shown above.",
        )
        assertEquals("the callers that stop Xray are not the ones on the list: $allowed", allowed.keys.toList(), stops)
        val service = java.io.File(main, "app/birdo/vpn/service/BirdoVpnService.kt").readText()
        assertTrue(
            "the first caller must ask whether Stealth is off, or a late start could stop the Xray of a newer session",
            "undo = { if (!stealthActive) XrayManager.stop() }" in service,
        )
    }
}
