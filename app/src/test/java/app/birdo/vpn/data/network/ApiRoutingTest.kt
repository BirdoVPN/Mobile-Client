package app.birdo.vpn.data.network

import app.birdo.vpn.di.NetworkModule
import app.birdo.vpn.service.ApiRoutePolicy
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkObject
import io.mockk.unmockkObject
import io.mockk.verify
import okhttp3.Call
import okhttp3.Callback
import okhttp3.ConnectionPool
import okhttp3.Dispatcher
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/**
 * D-6: the plumbing under ApiRoutePolicy — which client a call goes to, and
 * that a bypass socket really is protected before it connects.
 */
class ApiRoutingTest {

    private val request = Request.Builder().url("https://api.birdo.app/vpn/heartbeat/k").build()

    @After
    fun tearDown() {
        // Never leave a protector installed for other tests.
        BypassSockets.uninstall(installed ?: return)
    }

    private var installed: ((Socket) -> Boolean)? = null

    private fun client(call: Call, pool: ConnectionPool): OkHttpClient = mockk {
        every { newCall(any()) } returns call
        every { connectionPool } returns pool
        every { dispatcher } returns Dispatcher()
    }

    @Test
    fun `each call goes to the client its path names`() {
        val tunnelCall = mockk<Call>()
        val bypassCall = mockk<Call>()
        var bypass = true
        val factory = RoutingCallFactory(client(tunnelCall, mockk(relaxed = true)), client(bypassCall, mockk(relaxed = true))) { bypass }

        assertSame(bypassCall, factory.newCall(request))
        bypass = false
        assertSame(tunnelCall, factory.newCall(request))
    }

    @Test
    fun `changing path drops the idle connections of the client no longer used`() {
        val tunnelPool = mockk<ConnectionPool>(relaxed = true)
        val bypassPool = mockk<ConnectionPool>(relaxed = true)
        var bypass = true
        val factory = RoutingCallFactory(client(mockk(), tunnelPool), client(mockk(), bypassPool)) { bypass }

        factory.newCall(request)
        factory.newCall(request)
        verify(exactly = 0) { bypassPool.evictAll() }

        // The tunnel came up: nothing may stay open around it.
        bypass = false
        factory.newCall(request)
        verify(exactly = 1) { bypassPool.evictAll() }

        // The tunnel died: its pooled connections are dead with it.
        bypass = true
        factory.newCall(request)
        verify(exactly = 1) { tunnelPool.evictAll() }
    }

    /**
     * REVIEW-AND2-001/-002: an account deletion and the dead-tunnel probe are
     * answered only off the peer the server removes, so they go around a LIVE
     * tunnel too — without moving the calls after them off it, and without
     * leaving what they opened around it open for long.
     */
    @Test
    fun `a call tagged AroundTunnel goes around a live tunnel, and the next tunnel call drops what it opened`() {
        val tunnelCall = mockk<Call>()
        val bypassCall = mockk<Call>()
        val tunnelPool = mockk<ConnectionPool>(relaxed = true)
        val bypassPool = mockk<ConnectionPool>(relaxed = true)
        val dohPool = mockk<ConnectionPool>(relaxed = true)
        val factory = RoutingCallFactory(
            client(tunnelCall, tunnelPool),
            client(bypassCall, bypassPool),
            alsoAroundTunnel = listOf(dohPool),
        ) { false }
        val aroundTunnel = request.newBuilder().tag(AroundTunnel::class.java, AroundTunnel).build()

        assertSame(tunnelCall, factory.newCall(request))
        assertSame(bypassCall, factory.newCall(aroundTunnel))
        // The live tunnel's own connections are untouched by it.
        verify(exactly = 0) { tunnelPool.evictAll() }

        assertSame(tunnelCall, factory.newCall(request))
        verify(exactly = 1) { bypassPool.evictAll() }
        verify(exactly = 1) { dohPool.evictAll() }
        verify(exactly = 0) { tunnelPool.evictAll() }
    }

    /**
     * F3, live on the emulator (2026-10-01): one idle DoH connection,
     * `wlan0 -> 1.1.1.1:443`, stayed ESTABLISHED outside the tunnel for the
     * whole session. DoH's pool now goes with the bypass client's.
     */
    @Test
    fun `the tunnel coming up drops the DoH connections too, and the tunnel going down leaves them`() {
        val dohPool = mockk<ConnectionPool>(relaxed = true)
        var bypass = true
        val factory = RoutingCallFactory(
            client(mockk(), mockk(relaxed = true)),
            client(mockk(), mockk(relaxed = true)),
            alsoAroundTunnel = listOf(dohPool),
        ) { bypass }

        factory.newCall(request)
        verify(exactly = 0) { dohPool.evictAll() }

        bypass = false
        factory.newCall(request)
        verify(exactly = 1) { dohPool.evictAll() }

        // Back around a dead tunnel: DoH is what resolves now, so it stays.
        bypass = true
        factory.newCall(request)
        verify(exactly = 1) { dohPool.evictAll() }
    }

    /** The same, through the factory the app actually builds (NetworkModule). */
    @Test
    fun `the app's call factory is wired to drop the DoH connections`() {
        val dohPool = mockk<ConnectionPool>(relaxed = true)
        mockkObject(DohResolver, ApiRoutePolicy)
        try {
            every { DohResolver.connectionPool } returns dohPool
            var path = ApiRoutePolicy.Path.BYPASS
            every { ApiRoutePolicy.currentPath() } answers { path }
            val factory = NetworkModule.provideRetrofit(
                client(mockk(), mockk(relaxed = true)),
                client(mockk(), mockk(relaxed = true)),
            ).callFactory()

            factory.newCall(request)
            path = ApiRoutePolicy.Path.TUNNEL
            factory.newCall(request)

            verify(exactly = 1) { dohPool.evictAll() }
        } finally {
            unmockkObject(DohResolver, ApiRoutePolicy)
        }
    }

    /** Answers one request, only when told to, and leaves the connection open: closing it is the client's part. */
    private class HeldServer : AutoCloseable {
        private val server = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))
        private val released = CountDownLatch(1)
        private val asked = CountDownLatch(1)
        val request: Request = Request.Builder().url("http://127.0.0.1:${server.localPort}/").build()

        init {
            thread(isDaemon = true) {
                runCatching {
                    server.accept().use { socket ->
                        val input = socket.getInputStream().bufferedReader()
                        while (input.readLine()?.isNotEmpty() == true) { /* request head */ }
                        asked.countDown()
                        released.await()
                        socket.getOutputStream().write("HTTP/1.1 204 No Content\r\n\r\n".toByteArray())
                        socket.getOutputStream().flush()
                        input.readLine()
                    }
                }
            }
        }

        fun awaitRequest() = assertTrue("the request never arrived", asked.await(10, TimeUnit.SECONDS))

        fun answer() = released.countDown()

        override fun close() {
            released.countDown()
            server.close()
        }
    }

    /**
     * Sends one call through a real bypass client, runs [whileUnderWay] before
     * the server answers, and returns how many of the client's connections are
     * still open once the call is over and the client has nothing left to do.
     */
    private fun openAfterOneCall(
        dohPool: ConnectionPool,
        useBypass: () -> Boolean,
        tagged: Boolean = false,
        whileUnderWay: (RoutingCallFactory) -> Unit = {},
    ): Int = HeldServer().use { server ->
        val bypass = OkHttpClient()
        try {
            val factory = RoutingCallFactory(
                client(mockk(), mockk(relaxed = true)),
                bypass,
                alsoAroundTunnel = listOf(dohPool),
                useBypass = useBypass,
            )
            // The factory's own callback, then the end of the wait: no guessing when it has run.
            val own = bypass.dispatcher.idleCallback
            val idle = CountDownLatch(1)
            bypass.dispatcher.idleCallback = Runnable {
                own?.run()
                idle.countDown()
            }
            var failure: IOException? = null
            val request = server.request.newBuilder()
                .apply { if (tagged) tag(AroundTunnel::class.java, AroundTunnel) }
                .build()
            factory.newCall(request).enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    failure = e
                }

                override fun onResponse(call: Call, response: Response) = response.close()
            })
            server.awaitRequest()
            whileUnderWay(factory)
            assertEquals("the call under way keeps its connection", 1, bypass.connectionPool.connectionCount())
            server.answer()
            assertTrue("the call never ended", idle.await(10, TimeUnit.SECONDS))
            assertEquals("the call itself is not cut off", null, failure)
            bypass.connectionPool.connectionCount()
        } finally {
            bypass.dispatcher.executorService.shutdown()
            bypass.connectionPool.evictAll()
        }
    }

    @Test
    fun `a call under way when the path changes takes its connection with it when it ends`() {
        val dohPool = mockk<ConnectionPool>(relaxed = true)
        val bypass = AtomicBoolean(true)
        val open = openAfterOneCall(dohPool, bypass::get) { factory ->
            // The first call through the tunnel: the change of path, which finds a busy connection.
            bypass.set(false)
            factory.newCall(request)
            verify(exactly = 1) { dohPool.evictAll() }
        }
        assertEquals("a connection stayed open after its call", 0, open)
        verify(exactly = 2) { dohPool.evictAll() }
    }

    @Test
    fun `a call tagged AroundTunnel takes its connection with it when it ends`() {
        assertEquals(0, openAfterOneCall(mockk(relaxed = true), { false }, tagged = true))
    }

    /** Sign-in, the server list and /connect follow each other: they keep sharing one connection. */
    @Test
    fun `while calls go around the tunnel, a finished one leaves its connection for the next`() {
        val dohPool = mockk<ConnectionPool>(relaxed = true)
        assertEquals(1, openAfterOneCall(dohPool, { true }))
        verify(exactly = 0) { dohPool.evictAll() }
    }

    @Test
    fun `a bypass socket is protected before anything connects it`() {
        val protectedSockets = mutableListOf<Socket>()
        val socket = ProtectingSocketFactory { protectedSockets += it; true }.createSocket()
        assertSame(socket, protectedSockets.single())
        assertFalse("handed out unconnected, for OkHttp to connect", socket.isConnected)
        socket.close()
    }

    @Test
    fun `with no service there is nothing to go around, and a refused protect is reported as false`() {
        Socket().use { assertTrue("no tunnel of ours: the default route is already physical", BypassSockets.protect(it)) }

        val refuse: (Socket) -> Boolean = { false }
        installed = refuse
        BypassSockets.install(refuse)
        Socket().use { assertFalse(BypassSockets.protect(it)) }

        BypassSockets.uninstall(refuse)
        Socket().use { assertTrue(BypassSockets.protect(it)) }
    }

    @Test
    fun `a stale service cannot remove its successor's protector`() {
        val old: (Socket) -> Boolean = { true }
        val current: (Socket) -> Boolean = { false }
        BypassSockets.install(old)
        BypassSockets.install(current)
        installed = current
        BypassSockets.uninstall(old)
        Socket().use { assertFalse("the current service's protect is still the one used", BypassSockets.protect(it)) }
    }
}
