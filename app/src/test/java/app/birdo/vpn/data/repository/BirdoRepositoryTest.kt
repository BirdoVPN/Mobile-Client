package app.birdo.vpn.data.repository

import app.birdo.vpn.data.api.BirdoApi
import app.birdo.vpn.data.auth.ClientDeviceInfo
import app.birdo.vpn.data.auth.DeviceInfoProvider
import app.birdo.vpn.data.auth.TokenManager
import app.birdo.vpn.data.model.*
import app.birdo.vpn.data.network.AroundTunnel
import app.birdo.vpn.di.NetworkModule
import app.birdo.vpn.shared.model.LoginResult
import app.birdo.vpn.shared.model.PlanFeature
import app.birdo.vpn.testing.StringsXml
import io.mockk.*
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestCoroutineScheduler
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import retrofit2.Response
import java.io.IOException

@OptIn(ExperimentalCoroutinesApi::class)
class BirdoRepositoryTest {

    private lateinit var api: BirdoApi
    private lateinit var tokenManager: TokenManager
    private lateinit var deviceInfoProvider: DeviceInfoProvider
    private lateinit var repository: BirdoRepository

    @Before
    fun setup() {
        api = mockk(relaxed = true)
        tokenManager = mockk(relaxed = true)
        deviceInfoProvider = mockk(relaxed = true)
        every { deviceInfoProvider.current() } returns ClientDeviceInfo(
            deviceId = "android_test_device",
            deviceName = "Test Android",
            platformVersion = "15",
            appVersion = "1.0.0",
        )
        // MR-2532: a usable access token unless a test says otherwise (the
        // relaxed mock would answer false, and every sign-out would take the
        // refresh-token path).
        every { tokenManager.hasUsableAccessToken(any()) } returns true
        repository = BirdoRepository(api, tokenManager, deviceInfoProvider, ApiErrorMapper(StringsXml))
        // The refresh runs in the repository's own scope (round 7). Put that
        // scope on runTest's scheduler — runTest adopts a test Main's — or the
        // virtual clock races a real IO thread: a withTimeout would fire
        // before the refresh ever got a turn.
        val scheduler = TestCoroutineScheduler()
        Dispatchers.setMain(StandardTestDispatcher(scheduler))
        repository.refreshScope = CoroutineScope(SupervisorJob() + StandardTestDispatcher(scheduler))
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    // ── Login ────────────────────────────────────────────────────

    @Test
    fun `login success stores tokens and returns result`() = runTest {
        val loginResponse = LoginResponse(
            ok = true,
            tokens = TokenPair("access_tok", "refresh_tok"),
        )
        coEvery { api.login(any()) } returns Response.success(loginResponse)

        val result = repository.login("user@test.com", "pass123")

        assertTrue(result is ApiResult.Success)
        val loginResult = (result as ApiResult.Success).data
        assertTrue(loginResult is LoginResult.Success)
        assertEquals(true, (loginResult as LoginResult.Success).ok)
        verify { tokenManager.setTokens("access_tok", "refresh_tok") }
    }

    @Test
    fun `login failure returns error with sanitized message`() = runTest {
        val errorBody = "Invalid credentials".toResponseBody("text/plain".toMediaType())
        coEvery { api.login(any()) } returns Response.error(401, errorBody)

        val result = repository.login("user@test.com", "wrong")

        assertTrue(result is ApiResult.Error)
        assertEquals(401, (result as ApiResult.Error).code)
        verify(exactly = 0) { tokenManager.setTokens(any(), any()) }
    }

    /**
     * The seam end to end: the real Nest bodies (auth.controller
     * validateLoginAttempt, lockout.service isLockedOut, auth.service
     * validateUser), read off the wire by login(), come out as the right
     * reason and the right sentence. ApiErrorMapperTest pins the mapping
     * itself; this pins that login() actually hands it the body.
     */
    @Test
    fun `real server lockout and ban bodies reach the user as the right sentence`() = runTest {
        val bodies = mapOf(
            """{"message":"Too many failed login attempts","error":"Unauthorized","statusCode":401}"""
                to FailureReason.ACCOUNT_LOCKED,
            """{"message":"Account locked due to multiple failed login attempts","error":"Unauthorized","statusCode":401}"""
                to FailureReason.ACCOUNT_LOCKED,
            """{"message":"Account locked. Try again in 12 minutes.","error":"Forbidden","statusCode":403}"""
                to FailureReason.ACCOUNT_LOCKED,
            """{"message":"Account is locked","error":"Forbidden","statusCode":403}"""
                to FailureReason.ACCOUNT_LOCKED,
            """{"message":"Unable to sign in. Please contact support.","error":"Unauthorized","statusCode":401}"""
                to FailureReason.ACCOUNT_BLOCKED,
        )

        for ((body, reason) in bodies) {
            clearMocks(api, answers = false)
            coEvery { api.login(any()) } returns Response.error(
                401, body.toResponseBody("application/json".toMediaType()),
            )

            val error = repository.login("user@birdo.app", "password") as ApiResult.Error

            assertEquals(body, reason, error.reason)
            assertFalse("raw body reached the user: ${error.message}", "statusCode" in error.message)
        }
    }

    @Test
    fun `login network exception is mapped, never shown as exception text`() = runTest {
        coEvery { api.login(any()) } throws java.net.SocketTimeoutException("Connection timed out")

        val result = repository.login("user@test.com", "pass")

        val error = result as ApiResult.Error
        assertEquals(FailureReason.UNREACHABLE, error.reason)
        assertEquals(StringsXml.text("error_unreachable"), error.message)
    }

    @Test
    fun `login with no network says so instead of the resolver's text`() = runTest {
        coEvery { api.login(any()) } throws java.net.UnknownHostException("Unable to resolve host \"api.birdo.app\"")

        val error = repository.login("user@test.com", "pass") as ApiResult.Error

        assertEquals(FailureReason.OFFLINE, error.reason)
        assertEquals(StringsXml.text("error_offline"), error.message)
    }

    @Test
    fun `a 5xx JSON body never reaches the user as JSON`() = runTest {
        coEvery { api.getServers() } returns Response.error(
            500, """{"statusCode":500,"message":"Internal server error"}""".toResponseBody("application/json".toMediaType()),
        )

        val error = repository.getServers(forceRefresh = true) as ApiResult.Error

        assertEquals(500, error.code)
        assertFalse(error.message.startsWith("{"))
        assertEquals(StringsXml.text("error_server_unavailable"), error.message)
    }

    @Test
    fun `a 503 that says when to come back carries the wait`() = runTest {
        // birdo-web PR #590: a free connect while the quota check is down.
        coEvery { api.getServers() } returns Response.error(
            503,
            """{"statusCode":503,"error":"quota_check_unavailable","message":"Try again shortly","details":{"retryable":true,"retryAfterSeconds":30}}"""
                .toResponseBody("application/json".toMediaType()),
        )

        val error = repository.getServers(forceRefresh = true) as ApiResult.Error

        assertEquals(503, error.code)
        assertEquals(30_000L, error.retryAfterMs)
        assertFalse(error.message.startsWith("{"))
    }

    @Test
    fun `a cancelled call is rethrown, not reported as a failure`() = runTest {
        coEvery { api.getProfile() } throws kotlinx.coroutines.CancellationException("left the screen")

        val thrown = runCatching { repository.getProfile() }.exceptionOrNull()

        assertTrue("got $thrown", thrown is kotlinx.coroutines.CancellationException)
    }

    // ── Single-flight refresh (A2-007) ──────────────────────────

    /**
     * Four requests fired together with an expired access token — the cold
     * start after the one-hour lifetime: profile, plan, servers, update check.
     * The server 401s every request carrying the old token. Exactly ONE
     * rotation may happen; the other three callers must find the token already
     * replaced and retry on it.
     */
    @Test
    fun `concurrent 401s share one refresh`() = runTest {
        var access = "old_access"
        var refresh = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.setTokens(any(), any()) } answers {
            access = firstArg()
            refresh = secondArg()
        }
        fun <T> unauthorized(): Response<T> =
            Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))
        coEvery { api.getProfile() } coAnswers {
            if (access == "old_access") unauthorized() else Response.success(UserProfile(id = "1", email = "a@b.c"))
        }
        coEvery { api.getSubscription() } coAnswers {
            if (access == "old_access") unauthorized() else Response.success(SubscriptionStatus())
        }
        coEvery { api.getServers() } coAnswers {
            if (access == "old_access") unauthorized() else Response.success(emptyList())
        }
        coEvery { api.checkAppUpdate(any()) } coAnswers {
            if (access == "old_access") unauthorized() else Response.success(AppUpdateInfo())
        }
        coEvery { api.refreshToken(any()) } coAnswers {
            delay(100) // the others pile up on the lock meanwhile
            Response.success(RefreshResponse(accessToken = "new_access", refreshToken = "new_refresh", expiresIn = 3600))
        }

        val results = listOf(
            async { repository.getProfile() },
            async { repository.getSubscription(forceRefresh = true) },
            async { repository.getServers(forceRefresh = true) },
            async { repository.checkAppUpdate() },
        ).awaitAll()

        coVerify(exactly = 1) { api.refreshToken(any()) }
        assertTrue("every caller must succeed on the retry: $results", results.all { it is ApiResult.Success })
    }

    @Test
    fun `a refresh for a token that is still current does rotate`() = runTest {
        coEvery { tokenManager.getAccessToken() } returns "stale"
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { api.refreshToken(any()) } returns Response.success(
            RefreshResponse(accessToken = "new_access", expiresIn = 3600)
        )

        assertEquals(RefreshOutcome.SUCCESS, repository.refreshToken(staleAccessToken = "stale"))
        coVerify(exactly = 1) { api.refreshToken(any()) }
    }

    // ── Refresh Token ───────────────────────────────────────────

    @Test
    fun `refreshToken success stores new token`() = runTest {
        coEvery { tokenManager.getRefreshToken() } returns "old_refresh"
        coEvery { api.refreshToken(any()) } returns Response.success(
            RefreshResponse(accessToken = "new_access", expiresIn = 3600)
        )

        val result = repository.refreshToken()

        assertEquals(RefreshOutcome.SUCCESS, result)
        verify { tokenManager.setAccessToken("new_access") }
    }

    /**
     * Round 6 P3-3, then round 7. The server has consumed the presented
     * refresh token by the time it answers. A caller cancelled mid-flight (a
     * live rebuild's /connect cut short) used to drop the rotated pair, and
     * the next refresh replayed the used token: the server's theft detection,
     * an account-wide revoke. Round 6 kept the rotation by running it
     * NonCancellable in the caller, which made the caller wait it out: its
     * withTimeout or cancel() stopped nothing until OkHttp's callTimeout.
     * Both halves: the caller is gone the moment it is cancelled, and the
     * rotation still lands.
     */
    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun `a caller cancelled mid-refresh stops waiting at once and the rotated tokens are still stored`() = runTest {
        coEvery { tokenManager.getRefreshToken() } returns "old_refresh"
        val answer = CompletableDeferred<Unit>()
        coEvery { api.refreshToken(any()) } coAnswers {
            answer.await()
            Response.success(RefreshResponse(accessToken = "new_access", refreshToken = "new_refresh", expiresIn = 3600))
        }

        val caller = launch { repository.refreshToken() }
        runCurrent()
        coVerify(exactly = 1) { api.refreshToken(any()) }
        caller.cancel()
        runCurrent()
        val stoppedWaiting = caller.isCompleted
        // Answered before asserting: a caller that waits the refresh out would
        // otherwise hang the test instead of failing it.
        answer.complete(Unit)
        runCurrent()

        assertTrue("a cancelled caller must stop waiting for the refresh", stoppedWaiting)
        verify(exactly = 1) { tokenManager.setTokens("new_access", "new_refresh") }
    }

    /**
     * Round 7. A caller that gives up while still queued behind another
     * refresh has put nothing on the wire, so nothing needs finishing: it must
     * not spend a rotation of its own once the lock frees.
     */
    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun `a caller cancelled while queued behind a refresh sends no refresh of its own`() = runTest {
        coEvery { tokenManager.getRefreshToken() } returns "old_refresh"
        val answer = CompletableDeferred<Unit>()
        coEvery { api.refreshToken(any()) } coAnswers {
            answer.await()
            Response.success(RefreshResponse(accessToken = "new_access", refreshToken = "new_refresh", expiresIn = 3600))
        }

        launch { repository.refreshToken() }
        val queued = launch { repository.refreshToken() }
        runCurrent()
        queued.cancel()
        answer.complete(Unit)
        runCurrent()

        coVerify(exactly = 1) { api.refreshToken(any()) }
    }

    /**
     * Round 7, the case the finding named: logout()'s 15 s budget used to
     * stretch to the refresh's own callTimeout when a refresh stalled. Since
     * MR-2532 logout starts no refresh, but it waits for one already on the
     * wire (its token is consumed). Logout must return at its budget, send
     * nothing with the consumed token, and the refresh that outlives it must
     * not write its rotated pair back over the sign-out.
     */
    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun `logout returns at its budget while a refresh is stalled and the late rotation does not resurrect the session`() = runTest {
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { access = null; refresh = null }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        val answer = CompletableDeferred<Unit>()
        coEvery { api.refreshToken(any()) } coAnswers {
            answer.await()
            Response.success(RefreshResponse(accessToken = "new_access", refreshToken = "new_refresh", expiresIn = 3600))
        }
        // Bounds the old behaviour: without this a caller that waits the
        // refresh out would hang the test instead of failing it.
        backgroundScope.launch {
            delay(60_000)
            answer.complete(Unit)
        }
        // A refresh on the wire whose caller has gone.
        val caller = launch { repository.refreshToken() }
        runCurrent()
        caller.cancel()

        val startedAt = currentTime
        repository.logout()

        assertEquals(
            "logout must stop waiting for a stalled refresh at its own budget",
            BirdoRepository.LOGOUT_SERVER_CALL_TIMEOUT_MS,
            currentTime - startedAt,
        )
        coVerify(exactly = 0) { api.logout() }
        coVerify(exactly = 0) { api.logoutWithRefreshToken(any()) }
        answer.complete(Unit)
        runCurrent()
        assertNull("the late rotation must not write a signed-out session back", refresh)
        verify(exactly = 0) { tokenManager.setTokens(any(), any()) }
        coVerify(exactly = 1) { api.refreshToken(any()) }
        // MR-2532: the session that late rotation renewed is revoked with the
        // token it was handed; the consumed one goes nowhere.
        coVerify(exactly = 1) { api.logoutWithRefreshToken(RefreshRequest("new_refresh")) }
        coVerify(exactly = 0) { api.logoutWithRefreshToken(RefreshRequest("old_refresh")) }
    }

    /**
     * Review of #463. Sign-out runs disconnectForSignOut, bounded at 10 s, and
     * then logout(). The disconnect's DELETE got a 401, and its refresh is
     * still on the wire when the bound gives up on it: the server has already
     * consumed the refresh token it presented. logout() used to bump the
     * session generation before its own server call, so that refresh's fence
     * dropped the rotated pair, the consumed token stayed on disk, and
     * logout's own 401 → refresh presented it AGAIN (a reuse: a soft 401 in
     * the server's rotation grace, an account-wide revoke past it).
     */
    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun `logout after a sign-out disconnect timed out mid-refresh never replays the consumed refresh token`() = runTest {
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.getLastKeyId() } returns "key-1"
        every { tokenManager.clearAll() } answers { access = null; refresh = null }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        val unauthorized = "Unauthorized".toResponseBody("text/plain".toMediaType())
        // The server 401s anything carrying the expired access token.
        coEvery { api.disconnect(any()) } coAnswers {
            if (access == "old_access") Response.error(401, unauthorized) else Response.success(Unit)
        }
        coEvery { api.logout() } coAnswers {
            if (access == "old_access") Response.error(401, unauthorized) else Response.success(Unit)
        }
        val presented = mutableListOf<String>()
        val answer = CompletableDeferred<Unit>()
        coEvery { api.refreshToken(any()) } coAnswers {
            presented += firstArg<RefreshRequest>().refreshToken
            answer.await()
            Response.success(RefreshResponse(accessToken = "new_access", refreshToken = "new_refresh", expiresIn = 3600))
        }

        // VpnManager.disconnectForSignOut's bound gives up on the DELETE while
        // its refresh is on the wire.
        val signOutDisconnect = launch { kotlinx.coroutines.withTimeoutOrNull(10_000) { repository.disconnectVpn("key-1") } }
        runCurrent()
        assertEquals(listOf("old_refresh"), presented)
        advanceTimeBy(10_001)
        assertTrue(signOutDisconnect.isCompleted)

        // The orphaned refresh is answered while logout is under way.
        backgroundScope.launch {
            delay(2_000)
            answer.complete(Unit)
        }
        repository.logout()

        assertEquals("the consumed refresh token must not be presented twice", listOf("old_refresh"), presented)
        // MR-2532: logout waited for that refresh and reached the server once,
        // on the pair it landed; the consumed token went nowhere.
        coVerify(exactly = 1) { api.logout() }
        coVerify(exactly = 0) { api.logoutWithRefreshToken(RefreshRequest("old_refresh")) }
        assertNull(refresh)
    }

    /** Review of #463: every sign-in writes its pair under the refresh fence's lock. */
    @Test
    fun `every sign-in stores its tokens under the session lock`() = runTest {
        val lockField = BirdoRepository::class.java.getDeclaredField("sessionLock").apply { isAccessible = true }
        val sessionLock = lockField.get(repository)
        val heldWhileWriting = mutableListOf<Boolean>()
        every { tokenManager.setTokens(any(), any()) } answers { heldWhileWriting += Thread.holdsLock(sessionLock) }
        val pair = TokenPair("access_tok", "refresh_tok")
        coEvery { api.login(any()) } returns Response.success(LoginResponse(ok = true, tokens = pair))
        coEvery { api.exchangeNativeOAuth(any()) } returns Response.success(LoginResponse(ok = true, tokens = pair))
        coEvery { api.verifyTwoFactor(any()) } returns
            Response.success(TwoFactorVerifyResponse(ok = true, tokens = pair))
        coEvery { api.loginAnonymous(any()) } returns
            Response.success(AnonymousLoginResponse(ok = true, tokens = pair))
        coEvery { api.registerAnonymous(any()) } returns
            Response.success(AnonymousLoginResponse(ok = true, tokens = pair))

        repository.login("user@test.com", "pass123")
        repository.exchangeNativeOAuth("code", "verifier")
        repository.verifyTwoFactor("challenge", "123456")
        repository.loginAnonymous("123456789012345678901234")
        repository.registerAnonymous()

        assertEquals(listOf(true, true, true, true, true), heldWhileWriting)
    }

    @Test
    fun `refreshToken with no refresh token is unauthorized`() = runTest {
        coEvery { tokenManager.getRefreshToken() } returns null

        val result = repository.refreshToken()

        assertEquals(RefreshOutcome.UNAUTHORIZED, result)
    }

    @Test
    fun `refreshToken 401 is a definitive unauthorized`() = runTest {
        coEvery { tokenManager.getRefreshToken() } returns "old_refresh"
        val errorBody = "Invalid token".toResponseBody("text/plain".toMediaType())
        coEvery { api.refreshToken(any()) } returns Response.error(401, errorBody)

        val result = repository.refreshToken()

        assertEquals(RefreshOutcome.UNAUTHORIZED, result)
    }

    /** A refresh's 401 as birdo-web writes it (auth.controller.ts, refresh). */
    private fun refreshRefusal(error: String, message: String) = Response.error<RefreshResponse>(
        401,
        """{"statusCode":401,"error":"$error","message":"$message"}""".toResponseBody("application/json".toMediaType()),
    )

    /**
     * MR-3300: the server says why it ended a session (`error` of the
     * refresh's 401) and the app threw it away, so the sign-in screen could
     * only say "expired". The two codes birdo-web sends are kept by code,
     * whatever the wording; any other 401 names no reason. Each one still
     * ends the session exactly as before.
     */
    @Test
    fun `a refresh 401 keeps the reason the server names, by its code`() = runTest {
        val limit = "You were signed out because your account signed in on another app."
        val answers = listOf(
            refreshRefusal("signed_out_session_limit", limit) to SignedOutReason.SESSION_LIMIT,
            refreshRefusal("signed_out_device_conflict", "any wording") to SignedOutReason.DEVICE_CONFLICT,
            // An unknown code, the wording without the code, no code, no JSON.
            refreshRefusal("signed_out_by_moon_phase", limit) to null,
            refreshRefusal("UNAUTHORIZED", limit) to null,
            Response.error<RefreshResponse>(401, """{"statusCode":401,"message":"Invalid refresh token"}""".toResponseBody("application/json".toMediaType())) to null,
            Response.error<RefreshResponse>(401, "<html>signed_out_session_limit</html>".toResponseBody("text/html".toMediaType())) to null,
        )
        for ((i, case) in answers.withIndex()) {
            val (answer, reason) = case
            every { tokenManager.getRefreshToken() } returns "old_refresh"
            coEvery { api.refreshToken(any()) } returns answer

            assertEquals("case $i", RefreshOutcome.UNAUTHORIZED, repository.refreshToken())

            assertEquals("case $i", reason, repository.signedOutReason)
            verify(exactly = i + 1) { tokenManager.clearAll() }
        }
    }

    /** MR-3300: the reason is the ended session's: the next sign-in, or a sign-out, forgets it. */
    @Test
    fun `the reason a session was ended for does not outlive the next sign-in or a sign-out`() = runTest {
        coEvery { api.login(any()) } returns Response.success(LoginResponse(ok = true, tokens = TokenPair("new_access", "new_refresh")))
        coEvery { api.logout() } returns Response.success(Unit)
        val ends = listOf<suspend () -> Unit>({ repository.login("next@test.com", "pass123") }, { repository.logout() })
        for (end in ends) {
            every { tokenManager.getRefreshToken() } returns "old_refresh"
            coEvery { api.refreshToken(any()) } returns refreshRefusal("signed_out_session_limit", "x")
            // A sign-out's latch ends at the next sign-in; the first round leaves none.
            assertEquals(RefreshOutcome.UNAUTHORIZED, repository.refreshToken())
            assertEquals(SignedOutReason.SESSION_LIMIT, repository.signedOutReason)

            end()

            assertNull(repository.signedOutReason)
        }
    }

    /**
     * Round 7, item 2: the 401 branch is fenced like the success branch. A
     * refresh outlives its cancelled caller; the user signs out and straight
     * back in; THEN the old refresh is rejected. The token it presented is the
     * old account's and already gone — clearing on that 401 wiped the new
     * account's pair and signed the user out of the session they just opened.
     */
    @Test
    fun `a 401 for a refresh that outlived a sign-out and sign-in leaves the new account's tokens alone`() = runTest {
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { access = null; refresh = null }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        coEvery { api.logout() } returns Response.success(Unit)
        coEvery { api.login(any()) } returns Response.success(
            LoginResponse(ok = true, tokens = TokenPair("new_account_access", "new_account_refresh")),
        )
        val answer = CompletableDeferred<Unit>()
        coEvery { api.refreshToken(any()) } coAnswers {
            answer.await()
            refreshRefusal("signed_out_session_limit", "x")
        }

        val caller = launch { repository.refreshToken() }
        runCurrent()
        caller.cancel()
        repository.logout()
        repository.login("next@test.com", "pass123")
        answer.complete(Unit)
        runCurrent()

        assertEquals("new_account_access", access)
        assertEquals("new_account_refresh", refresh)
        assertNull("the old session's reason is not the new one's", repository.signedOutReason)
        verify(exactly = 1) { tokenManager.clearAll() } // logout's own, nothing more
    }

    @Test
    fun `refreshToken 5xx is transient (keeps the session)`() = runTest {
        coEvery { tokenManager.getRefreshToken() } returns "old_refresh"
        val errorBody = "boom".toResponseBody("text/plain".toMediaType())
        coEvery { api.refreshToken(any()) } returns Response.error(503, errorBody)

        val result = repository.refreshToken()

        // Not UNAUTHORIZED — a definitive 401/403 would force re-login, a 5xx
        // must not (finding #7). The stored tokens are left untouched.
        assertEquals(RefreshOutcome.TRANSIENT, result)
        verify(exactly = 0) { tokenManager.setAccessToken(any()) }
    }

    // ── MR-1771: a refresh 429 is a rate limit, never a verdict on the token ──

    /**
     * A non-2xx /auth/refresh answer, with a Retry-After header when
     * [retryAfter] is set, and [body] (by default one with no `details`).
     */
    private fun refreshAnswer(
        status: Int,
        retryAfter: String? = null,
        body: String = """{"statusCode":$status,"message":"Too many requests"}""",
    ): Response<RefreshResponse> {
        val raw = okhttp3.Response.Builder()
            .code(status)
            .message("refused")
            .protocol(okhttp3.Protocol.HTTP_1_1)
            .request(okhttp3.Request.Builder().url("https://api.birdo.app/auth/refresh").build())
            .apply { if (retryAfter != null) header("Retry-After", retryAfter) }
            .build()
        return Response.error(body.toResponseBody("application/json".toMediaType()), raw)
    }

    /** web #912's refresh 429 body: refusal()'s `details` with `code` and `retryAfter` seconds. */
    private fun rateLimitedBody(retryAfterSeconds: Int): String =
        """{"statusCode":429,"message":"Too many refresh attempts","error":"Too Many Requests","details":""" +
            """{"code":"rate_limited","retryAfter":$retryAfterSeconds}}"""

    /**
     * birdo-web #739 answers every /auth/refresh rate limit with 429 and
     * Retry-After (it was a 401, which every client read as "token dead").
     * The 429 comes before the token is read, so the stored pair must stay
     * exactly as it is, the caller must get a non-401 failure that says how
     * long to wait (checkSession signs out only on a 401), and no refresh may
     * be re-sent before the wait is over — the heartbeat's next 401 used to
     * ask again 30 s later and earn another 429. Once it is over, the next
     * 401 refreshes again.
     */
    @Test
    fun `a refresh 429 keeps the stored session and is not re-sent before its Retry-After`() = runTest {
        var now = 1_000_000L
        repository.clock = { now }
        var access: String? = "expired_access"
        var refresh: String? = "live_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { access = null; refresh = null }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        every { tokenManager.setAccessToken(any()) } answers { access = firstArg() }
        val profile = UserProfile(id = "1", email = "user@test.com")
        coEvery { api.getProfile() } coAnswers {
            if (access == "expired_access") {
                Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))
            } else {
                Response.success(profile)
            }
        }
        coEvery { api.refreshToken(any()) } returns refreshAnswer(429, retryAfter = "60")

        val first = repository.getProfile() as ApiResult.Error

        assertNotEquals("a 401 here is what signs the user out", 401, first.code)
        assertEquals(FailureReason.SERVER_UNAVAILABLE, first.reason)
        assertEquals(60_000L, first.retryAfterMs)
        assertEquals("expired_access", access)
        assertEquals("live_refresh", refresh)
        verify(exactly = 0) { tokenManager.clearAll() }
        verify(exactly = 0) { tokenManager.setTokens(any(), any()) }
        verify(exactly = 0) { tokenManager.setAccessToken(any()) }

        // 59 s later: still held. The session is kept and no refresh is sent.
        now += 59_000L
        val held = repository.getProfile() as ApiResult.Error
        assertNotEquals(401, held.code)
        assertEquals(1_000L, held.retryAfterMs)
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = 1) { api.refreshToken(any()) }
        assertEquals("live_refresh", refresh)

        // The wait is over: the next 401 refreshes, and the session goes on.
        now += 1_000L
        coEvery { api.refreshToken(any()) } returns Response.success(
            RefreshResponse(accessToken = "new_access", refreshToken = "new_refresh", expiresIn = 3600),
        )
        val after = repository.getProfile()
        assertTrue("$after", after is ApiResult.Success)
        coVerify(exactly = 2) { api.refreshToken(any()) }
        assertEquals("new_refresh", refresh)
    }

    /**
     * One timing table with Desktop #467 (lead decision L2, 2026-11-19): a
     * wait the server names is clamped to 1 s .. 60 s (it was 1 s .. 10 min),
     * and a named 0 is 1 s (it was read as absent: 60 s). A wait that is no
     * whole number of seconds (junk, a negative, an HTTP date) still falls
     * back to 60 s.
     */
    @Test
    fun `a refresh 429 waits 60 s when it names no wait, 1 s when it names 0, and a minute at most`() = runTest {
        var now = 5_000L
        repository.clock = { now }
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { tokenManager.getAccessToken() } returns "expired_access"
        coEvery { api.getProfile() } returns Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))

        // No header, an HTTP date (the device clock is not the server's), a
        // negative or junk, and no details.retryAfter: the 60 s default (MR-1771).
        val headers = listOf(null, "Wed, 21 Oct 2026 07:28:00 GMT", "-5", "soon")
        for (header in headers) {
            coEvery { api.refreshToken(any()) } returns refreshAnswer(429, retryAfter = header)
            val e = repository.getProfile() as ApiResult.Error
            assertEquals("Retry-After: $header", RefreshRetry.RATE_LIMITED_DEFAULT_MS, e.retryAfterMs)
            assertEquals(60_000L, e.retryAfterMs)
            now += RefreshRetry.RATE_LIMITED_DEFAULT_MS
        }
        // A named 0 is 1 s, in the header (which wins over the body) or in the body.
        coEvery { api.refreshToken(any()) } returns refreshAnswer(429, retryAfter = "0", body = rateLimitedBody(42))
        assertEquals(1_000L, (repository.getProfile() as ApiResult.Error).retryAfterMs)
        now += 999L
        assertEquals("held for the 1 s", RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = headers.size + 1) { api.refreshToken(any()) }
        now += 1L
        coEvery { api.refreshToken(any()) } returns refreshAnswer(429, body = rateLimitedBody(0))
        assertEquals(1_000L, (repository.getProfile() as ApiResult.Error).retryAfterMs)
        now += 1_000L
        // A day, in the header or the body: clamped at a minute, so a wrong
        // value cannot park the session's refresh.
        coEvery { api.refreshToken(any()) } returns refreshAnswer(429, retryAfter = "86400")
        assertEquals(RefreshRetry.SERVER_WAIT_MAX_MS, (repository.getProfile() as ApiResult.Error).retryAfterMs)
        assertEquals(60_000L, RefreshRetry.SERVER_WAIT_MAX_MS)
        now += 60_000L
        coEvery { api.refreshToken(any()) } returns refreshAnswer(429, body = rateLimitedBody(86_400))
        assertEquals(60_000L, (repository.getProfile() as ApiResult.Error).retryAfterMs)
        // A clock set back before the hold began ends it rather than stretching it.
        now -= 1_000L
        repository.getProfile()
        coVerify(exactly = headers.size + 5) { api.refreshToken(any()) }
        verify(exactly = 0) { tokenManager.clearAll() }
    }

    /**
     * MR-1771, web #912: a refresh 429 names its wait twice, in the
     * Retry-After header and in `details.retryAfter`. The header comes first;
     * a 429 that lost it on the way (a proxy) is still waited out by the body.
     * Before, the body was never read: a header-less 429 waited 30 s.
     */
    @Test
    fun `a refresh 429 with no Retry-After waits details retryAfter, and the header wins when both are sent`() = runTest {
        var now = 0L
        repository.clock = { now }
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { tokenManager.getAccessToken() } returns "expired_access"
        coEvery { api.getProfile() } returns Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))

        coEvery { api.refreshToken(any()) } returns refreshAnswer(429, body = rateLimitedBody(42))
        assertEquals(42_000L, (repository.getProfile() as ApiResult.Error).retryAfterMs)
        now += 41_999L
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = 1) { api.refreshToken(any()) }

        now += 1L
        coEvery { api.refreshToken(any()) } returns refreshAnswer(429, retryAfter = "30", body = rateLimitedBody(42))
        assertEquals(30_000L, (repository.getProfile() as ApiResult.Error).retryAfterMs)
        coVerify(exactly = 2) { api.refreshToken(any()) }
        verify(exactly = 0) { tokenManager.clearAll() }
    }

    /**
     * MR-2500: a 503 (a session-store outage; once the server half of MR-2500
     * lands, also a rotation that failed and restored the token) and every
     * other 5xx keep the token, and the next refresh waits a capped
     * exponential backoff with jitter, never less than the server's
     * Retry-After. Before, a 5xx without Retry-After held nothing, so every
     * request's 401 sent the same token again at once. The steps are
     * Desktop #467's (lead decision L2): 1 s doubled, capped at 30 s.
     */
    @Test
    fun `a refresh 503 keeps the session and backs off, never sooner than its Retry-After`() = runTest {
        var now = 0L
        repository.clock = { now }
        repository.jitter = { 0.0 } // the lower edge: half of each ceiling
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { tokenManager.getAccessToken() } returns "expired_access"
        coEvery { api.getProfile() } returns Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))

        // The server's 10 s outweighs the first backoff (0.5 s at this jitter).
        coEvery { api.refreshToken(any()) } returns refreshAnswer(503, retryAfter = "10")
        val first = repository.getProfile() as ApiResult.Error
        assertNotEquals("a 401 here is what signs the user out", 401, first.code)
        assertEquals(10_000L, first.retryAfterMs)
        now += 9_999L
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = 1) { api.refreshToken(any()) }
        now += 1L

        // No Retry-After: the 2nd to 6th failure in a row wait 1, 2, 4, 8 and
        // 15 s, and the 7th 15 s again: half of the 30 s cap.
        coEvery { api.refreshToken(any()) } returns refreshAnswer(503)
        val steps = listOf(2 to 1_000L, 3 to 2_000L, 4 to 4_000L, 5 to 8_000L, 6 to 15_000L, 7 to 15_000L)
        for ((sent, wait) in steps) {
            val e = repository.getProfile() as ApiResult.Error
            assertEquals("failure $sent", wait, e.retryAfterMs)
            now += wait - 1
            assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
            coVerify(exactly = sent) { api.refreshToken(any()) }
            now += 1L
        }
        verify(exactly = 0) { tokenManager.clearAll() }
        verify(exactly = 0) { tokenManager.setTokens(any(), any()) }
        verify(exactly = 0) { tokenManager.setAccessToken(any()) }

        // A rotated pair starts the backoff over: the next failure waits the first step.
        coEvery { api.refreshToken(any()) } returns Response.success(
            RefreshResponse(accessToken = "new_access", refreshToken = "new_refresh", expiresIn = 3600),
        )
        assertEquals(RefreshOutcome.SUCCESS, repository.refreshToken())
        coEvery { api.refreshToken(any()) } returns refreshAnswer(503)
        assertEquals(500L, (repository.getProfile() as ApiResult.Error).retryAfterMs)
    }

    /**
     * L2: a 5xx's Retry-After is the backoff's floor, clamped like a 429's: a
     * 0 is 1 s (longer than the first step's 0.5 s here), and a day is a
     * minute (it was ten).
     */
    @Test
    fun `a refresh 5xx's Retry-After floor is 1 s for a 0 and a minute at most`() = runTest {
        var now = 0L
        repository.clock = { now }
        repository.jitter = { 0.0 }
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { tokenManager.getAccessToken() } returns "expired_access"
        coEvery { api.getProfile() } returns Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))

        coEvery { api.refreshToken(any()) } returns refreshAnswer(503, retryAfter = "0")
        assertEquals(1_000L, (repository.getProfile() as ApiResult.Error).retryAfterMs)
        now += 1_000L
        coEvery { api.refreshToken(any()) } returns refreshAnswer(503, retryAfter = "86400")
        assertEquals(60_000L, (repository.getProfile() as ApiResult.Error).retryAfterMs)
        now += 59_999L
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = 2) { api.refreshToken(any()) }
        now += 1L
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = 3) { api.refreshToken(any()) }
        verify(exactly = 0) { tokenManager.clearAll() }
    }

    /**
     * MR-1771: a refresh 403 keeps the session. It used to end it: the caller
     * got "Session expired" (a 401) and checkSession signed the user out,
     * leaving the tokens on disk. A 403 here is not a verdict on the token —
     * an infrastructure block answers it too — so the tokens stay, the caller
     * gets a transient failure (lead, 2026-11-19: never a 403, which reads as
     * a server refusing the relay), and the refresh backs off.
     */
    @Test
    fun `a refresh 403 keeps the session and the tokens, surfaces as transient and backs off`() = runTest {
        var now = 0L
        repository.clock = { now }
        repository.jitter = { 0.0 }
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { tokenManager.getAccessToken() } returns "expired_access"
        coEvery { api.getProfile() } returns Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))
        coEvery { api.refreshToken(any()) } returns refreshAnswer(403)

        val e = repository.getProfile() as ApiResult.Error
        assertEquals(503, e.code)
        assertEquals(FailureReason.SERVER_UNAVAILABLE, e.reason)
        assertEquals(500L, e.retryAfterMs)
        verify(exactly = 0) { tokenManager.clearAll() }

        now += 499L
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = 1) { api.refreshToken(any()) }
        now += 1L
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = 2) { api.refreshToken(any()) }
        verify(exactly = 0) { tokenManager.clearAll() }
    }

    /**
     * Lead decision 2026-11-19 (MR-1771): a token refresh that failed —
     * refused (403), rate limited (429), unavailable (503) or unanswered — must
     * never make Auto-Connect dial another server. The best-server fallback
     * (VpnViewModel.fallsBackToQuickConnect) is for a relay that is gone or
     * out of the plan's reach (a 403/404 from /vpn/connect itself), not for
     * auth. Before, a refused refresh came back as a 401 (a sign-out); a 403
     * would have tripped the fallback.
     */
    @Test
    fun `a connect whose refresh failed never triggers the Auto-Connect best-server fallback`() = runTest {
        var now = 0L
        repository.clock = { now }
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { tokenManager.getAccessToken() } returns "expired_access"
        coEvery { api.connect(any()) } returns
            Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))
        val failures: List<() -> Response<RefreshResponse>> = listOf(
            { refreshAnswer(403) },
            { refreshAnswer(429, retryAfter = "60") },
            { refreshAnswer(503) },
            { throw IOException("timeout") },
        )

        for ((i, failure) in failures.withIndex()) {
            coEvery { api.refreshToken(any()) } coAnswers { failure() }
            val e = repository.connectVpn("server_1") as ApiResult.Error
            assertFalse("failure $i: code ${e.code}", app.birdo.vpn.ui.viewmodel.VpnViewModel.fallsBackToQuickConnect(e))
            assertNotEquals("failure $i signs out", 401, e.code)
            // ...nor while its wait runs and the refresh is held.
            val held = repository.connectVpn("server_1") as ApiResult.Error
            assertFalse("held $i: code ${held.code}", app.birdo.vpn.ui.viewmodel.VpnViewModel.fallsBackToQuickConnect(held))
            now += RefreshRetry.SERVER_WAIT_MAX_MS // past the hold, for the next kind
        }
        coVerify(exactly = failures.size) { api.refreshToken(any()) }
        verify(exactly = 0) { tokenManager.clearAll() }
    }

    /**
     * Lead decision 2026-11-19 (MR-1771 / MR-2500): no background timer. A
     * held or backing-off refresh is retried when the app comes to the
     * foreground (AuthViewModel.onAppForeground), through the same
     * single-flight path, with the same token, and only once its wait is over.
     * With no retry owed, the foreground sends nothing.
     */
    @Test
    fun `the foreground retries a held refresh once its wait is over, and only then`() = runTest {
        var now = 0L
        repository.clock = { now }
        repository.jitter = { 0.0 }
        var refresh: String? = "live_refresh"
        every { tokenManager.getAccessToken() } returns "expired_access"
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.setTokens(any(), any()) } answers { refresh = secondArg() }
        val presented = mutableListOf<String>()
        coEvery { api.refreshToken(any()) } coAnswers {
            presented += firstArg<RefreshRequest>().refreshToken
            refreshAnswer(503, retryAfter = "10")
        }

        // Nothing owed: the foreground sends nothing.
        assertNull(repository.retryHeldRefresh())
        coVerify(exactly = 0) { api.refreshToken(any()) }

        // A 503 with Retry-After 10: owed, but held for 10 s.
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        now += 9_999L
        assertNull("still held: the foreground must not send early", repository.retryHeldRefresh())
        coVerify(exactly = 1) { api.refreshToken(any()) }

        // The wait is over: the foreground retries with the same token.
        now += 1L
        coEvery { api.refreshToken(any()) } coAnswers {
            presented += firstArg<RefreshRequest>().refreshToken
            Response.success(RefreshResponse(accessToken = "new_access", refreshToken = "new_refresh", expiresIn = 3600))
        }
        assertEquals(RefreshOutcome.SUCCESS, repository.retryHeldRefresh())
        assertEquals(listOf("live_refresh", "live_refresh"), presented)
        assertEquals("new_refresh", refresh)

        // Rotated: nothing owed any more.
        now += RefreshRetry.SERVER_WAIT_MAX_MS
        assertNull(repository.retryHeldRefresh())
        coVerify(exactly = 2) { api.refreshToken(any()) }
    }

    /** MR-1771 / MR-2500: of everything /auth/refresh can answer, only a 401 ends the session. */
    @Test
    fun `only a refresh 401 clears the tokens or reaches the caller as a 401`() = runTest {
        var now = 0L
        repository.clock = { now }
        var refresh: String? = "live_refresh"
        every { tokenManager.getAccessToken() } returns "expired_access"
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { refresh = null }
        coEvery { api.getProfile() } returns Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))

        for (status in listOf(400, 403, 404, 408, 409, 418, 429, 500, 502, 503, 504)) {
            coEvery { api.refreshToken(any()) } returns refreshAnswer(status)
            val e = repository.getProfile() as ApiResult.Error
            assertNotEquals("refresh $status reached the caller as a 401", 401, e.code)
            assertEquals("refresh $status cleared the token", "live_refresh", refresh)
            now += RefreshRetry.SERVER_WAIT_MAX_MS // past any hold
        }
        coEvery { api.refreshToken(any()) } throws IOException("timeout")
        assertNotEquals(401, (repository.getProfile() as ApiResult.Error).code)
        verify(exactly = 0) { tokenManager.clearAll() }

        now += RefreshRetry.SERVER_WAIT_MAX_MS
        coEvery { api.refreshToken(any()) } returns refreshAnswer(401)
        assertEquals(401, (repository.getProfile() as ApiResult.Error).code)
        assertNull(refresh)
        verify(exactly = 1) { tokenManager.clearAll() }
    }

    /**
     * Single-flight holds for a refresh that FAILED too (MR-1771, MR-2500).
     * The cold start's four requests all get a 401; the first refresh is on
     * the wire while the others queue behind it. Whatever it got (a 429, a
     * 503, no answer), the queued callers share its outcome: one refresh on
     * the wire, and the session kept for all of them. Before, a 503 without
     * Retry-After or a timeout held nothing, so each queued caller sent the
     * same token again.
     */
    @Test
    fun `callers queued behind a refresh that failed share its outcome and send nothing`() = runTest {
        var now = 0L
        repository.clock = { now }
        repository.jitter = { 0.0 }
        every { tokenManager.getAccessToken() } returns "expired_access"
        every { tokenManager.getRefreshToken() } returns "live_refresh"
        fun <T> unauthorized(): Response<T> =
            Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))
        coEvery { api.getProfile() } coAnswers { unauthorized() }
        coEvery { api.getSubscription() } coAnswers { unauthorized() }
        coEvery { api.getServers() } coAnswers { unauthorized() }
        coEvery { api.checkAppUpdate(any()) } coAnswers { unauthorized() }
        val failures: List<() -> Response<RefreshResponse>> = listOf(
            { refreshAnswer(429, retryAfter = "60") },
            { refreshAnswer(503) },
            { throw IOException("timeout") },
        )

        for ((i, failure) in failures.withIndex()) {
            coEvery { api.refreshToken(any()) } coAnswers {
                delay(100) // the others pile up on the lock meanwhile
                failure()
            }
            val results = listOf(
                async { repository.getProfile() },
                async { repository.getSubscription(forceRefresh = true) },
                async { repository.getServers(forceRefresh = true) },
                async { repository.checkAppUpdate() },
            ).awaitAll()

            coVerify(exactly = i + 1) { api.refreshToken(any()) }
            assertTrue("failure $i: $results", results.all { it is ApiResult.Error && it.code != 401 })
            now += RefreshRetry.SERVER_WAIT_MAX_MS // past the hold, for the next kind
        }
        verify(exactly = 0) { tokenManager.clearAll() }
    }

    /**
     * MR-2500 / MR-1771: whatever kept the session, the retry presents the
     * SAME refresh token. A 503, then a 429, then no answer, then the server
     * rotates: four refreshes, each presenting the stored token, nothing
     * cleared or rewritten until the pair arrives, and then the pair stored.
     */
    @Test
    fun `refreshes retried after a 503, a 429 and a timeout present the same token and store the pair`() = runTest {
        var now = 0L
        repository.clock = { now }
        var access: String? = "expired_access"
        var refresh: String? = "live_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { access = null; refresh = null }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        every { tokenManager.setAccessToken(any()) } answers { access = firstArg() }
        val presented = mutableListOf<String>()
        val script = ArrayDeque<() -> Response<RefreshResponse>>(
            listOf(
                { refreshAnswer(503) },
                { refreshAnswer(429, body = rateLimitedBody(30)) },
                { throw IOException("timeout") },
                { Response.success(RefreshResponse(accessToken = "new_access", refreshToken = "new_refresh", expiresIn = 3600)) },
            ),
        )
        coEvery { api.refreshToken(any()) } coAnswers {
            presented += firstArg<RefreshRequest>().refreshToken
            script.removeFirst().invoke()
        }

        repeat(3) {
            assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
            assertEquals("live_refresh", refresh)
            assertEquals("expired_access", access)
            now += RefreshRetry.SERVER_WAIT_MAX_MS // past the hold
        }
        assertEquals(RefreshOutcome.SUCCESS, repository.refreshToken())

        assertEquals(List(4) { "live_refresh" }, presented)
        assertEquals("new_access", access)
        assertEquals("new_refresh", refresh)
        verify(exactly = 0) { tokenManager.clearAll() }
        verify(exactly = 1) { tokenManager.setTokens("new_access", "new_refresh") }
    }

    /**
     * Lead decision L2 (2026-11-19): a 426 (below the version floor), a
     * TLS-pin failure and a 2xx that cannot be read keep the session and HOLD.
     * The caller is told (a transient failure with its wait, never a 401), the
     * tokens stay, and nothing sends the token again until the hold is over:
     * not the requests behind it, not the foreground. No retry loop, and no
     * timer.
     */
    @Test
    fun `a refresh 426, a pin failure and an unreadable 2xx keep the session and hold, with no retry loop`() = runTest {
        var now = 0L
        repository.clock = { now }
        repository.jitter = { 0.0 }
        var refresh: String? = "live_refresh"
        every { tokenManager.getAccessToken() } returns "expired_access"
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { refresh = null }
        coEvery { api.getProfile() } returns Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))
        val answers: List<Pair<String, () -> Response<RefreshResponse>>> = listOf(
            "426" to { refreshAnswer(426, body = """{"statusCode":426,"message":"Update required"}""") },
            "pin failure" to { throw javax.net.ssl.SSLPeerUnverifiedException("Certificate pinning failure") },
            "2xx with no body" to { Response.success<RefreshResponse>(null) },
            "2xx that would not parse" to { throw kotlinx.serialization.SerializationException("Unexpected JSON token") },
        )

        for ((i, kindAndAnswer) in answers.withIndex()) {
            val (kind, answer) = kindAndAnswer
            coEvery { api.refreshToken(any()) } coAnswers { answer() }
            val e = repository.getProfile() as ApiResult.Error
            assertNotEquals("$kind reached the caller as a 401", 401, e.code)
            assertNotNull("$kind: the caller is not told the hold", e.retryAfterMs)
            // Held: the requests behind it and the foreground send nothing.
            repeat(3) { assertEquals("$kind", RefreshOutcome.TRANSIENT, repository.refreshToken()) }
            assertNull("$kind: the foreground retried inside the hold", repository.retryHeldRefresh())
            coVerify(exactly = i + 1) { api.refreshToken(any()) }
            assertEquals("$kind cleared the token", "live_refresh", refresh)
            now += RefreshRetry.SERVER_WAIT_MAX_MS // past the hold, for the next kind
        }
        verify(exactly = 0) { tokenManager.clearAll() }
        verify(exactly = 0) { tokenManager.setTokens(any(), any()) }
        verify(exactly = 0) { tokenManager.setAccessToken(any()) }
    }

    /**
     * Builds a held refresh on the session in [refresh]: three 503s in a row
     * (the backoff three steps deep), then a 429 that holds it for a minute
     * and leaves a retry owed. The clock ([advance]) stays inside that minute.
     */
    private suspend fun holdTheRefresh(advance: (Long) -> Unit) {
        coEvery { api.refreshToken(any()) } returns refreshAnswer(503)
        repeat(3) {
            assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
            advance(RefreshRetry.BACKOFF_CAP_MS)
        }
        coEvery { api.refreshToken(any()) } returns refreshAnswer(429, retryAfter = "60")
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        advance(1_000L)
        assertEquals("the old session's refresh is held", RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = 4) { api.refreshToken(any()) }
    }

    /**
     * The new session after [holdTheRefresh], still inside the old hold: its
     * foreground owes nothing (nothing sent), its first refresh is sent with
     * its own token, and that refresh's failure waits the first backoff step
     * (0.5 s at this jitter), not the old session's fourth (4 s).
     */
    private suspend fun assertTheNewSessionIsNotHeld() {
        assertNull("the old session's retry is still owed", repository.retryHeldRefresh())
        coVerify(exactly = 4) { api.refreshToken(any()) }
        val presented = mutableListOf<String>()
        coEvery { api.refreshToken(any()) } coAnswers {
            presented += firstArg<RefreshRequest>().refreshToken
            refreshAnswer(503)
        }
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = 5) { api.refreshToken(any()) }
        assertEquals(listOf("new_refresh"), presented)
        assertEquals(500L, (repository.getProfile() as ApiResult.Error).retryAfterMs)
        coVerify(exactly = 5) { api.refreshToken(any()) }
    }

    /**
     * L1 (review of #653): the hold, the backoff count and the retry owed are
     * the session's, and a sign-out forgets them, as Desktop's
     * `forget_session` does. Before, a sign-out inside a hold left the next
     * sign-in's refreshes held, its foreground spent a rotation of the new
     * pair, and its first failure waited the old session's next step.
     */
    @Test
    fun `a held refresh does not survive a sign-out and the next sign-in`() = runTest {
        var now = 0L
        repository.clock = { now }
        repository.jitter = { 0.0 }
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { access = null; refresh = null }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        coEvery { api.getProfile() } returns Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))
        coEvery { api.logout() } returns Response.success(Unit)
        coEvery { api.login(any()) } returns Response.success(
            LoginResponse(ok = true, tokens = TokenPair("new_access", "new_refresh")),
        )
        holdTheRefresh { now += it }

        repository.logout()
        assertNull("signed out", refresh)
        repository.login("next@test.com", "pass123")

        assertTheNewSessionIsNotHeld()
        verify(exactly = 1) { tokenManager.clearAll() } // logout's own
    }

    /** L1: the same for a sign-in with no sign-out before it (another account, or the same one again). */
    @Test
    fun `a held refresh does not survive a sign-in without a sign-out`() = runTest {
        var now = 0L
        repository.clock = { now }
        repository.jitter = { 0.0 }
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        coEvery { api.getProfile() } returns Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))
        coEvery { api.login(any()) } returns Response.success(
            LoginResponse(ok = true, tokens = TokenPair("new_access", "new_refresh")),
        )
        holdTheRefresh { now += it }

        repository.login("next@test.com", "pass123")

        assertTheNewSessionIsNotHeld()
        verify(exactly = 0) { tokenManager.clearAll() }
    }

    /**
     * L1: a refresh outlives its caller, so a sign-out and a sign-in can land
     * while it is on the wire. Its 503 then answers for the OLD session and
     * must not hold the new one, nor leave a retry owed for it.
     */
    @Test
    fun `a refresh that outlived a sign-out and sign-in leaves no hold on the new session`() = runTest {
        var now = 0L
        repository.clock = { now }
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { access = null; refresh = null }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        coEvery { api.logout() } returns Response.success(Unit)
        coEvery { api.login(any()) } returns Response.success(
            LoginResponse(ok = true, tokens = TokenPair("new_access", "new_refresh")),
        )
        val answer = CompletableDeferred<Unit>()
        coEvery { api.refreshToken(any()) } coAnswers {
            answer.await()
            refreshAnswer(503, retryAfter = "30")
        }

        val caller = launch { repository.refreshToken() }
        runCurrent()
        caller.cancel()
        repository.logout()
        repository.login("next@test.com", "pass123")
        answer.complete(Unit)
        runCurrent()

        now += 1_000L
        assertNull("the old session's 503 left a retry owed", repository.retryHeldRefresh())
        coEvery { api.refreshToken(any()) } returns Response.success(
            RefreshResponse(accessToken = "rotated_access", refreshToken = "rotated_refresh", expiresIn = 3600),
        )
        assertEquals("the old session's 503 held the new one", RefreshOutcome.SUCCESS, repository.refreshToken())
        coVerify(exactly = 2) { api.refreshToken(any()) }
        assertEquals("rotated_refresh", refresh)
    }

    // ── Logout ──────────────────────────────────────────────────

    @Test
    fun `logout clears all tokens`() = runTest {
        coEvery { api.logout() } returns Response.success(Unit)

        repository.logout()

        verify { tokenManager.clearAll() }
    }

    @Test
    fun `logout still clears tokens even if API call fails`() = runTest {
        coEvery { api.logout() } throws Exception("Network error")

        repository.logout()

        verify { tokenManager.clearAll() }
    }

    /**
     * The one that mattered: an expired access token (the normal case: access
     * tokens live 1h, refresh tokens 30 days) made /auth/logout answer 401, and
     * the user saw a clean sign-out while the refresh lineage stayed alive
     * server-side for up to another 30 days. MR-2532 (option a): the sign-out
     * sends the REFRESH token itself and the server revokes that session. It
     * never refreshes first: a held refresh could not, and a refresh only to
     * log out risks the reuse response.
     */
    @Test
    fun `logout with an expired access token sends the refresh token and never refreshes`() = runTest {
        every { tokenManager.hasUsableAccessToken(any()) } returns false
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { api.logoutWithRefreshToken(any()) } returns Response.success(Unit)

        repository.logout()

        coVerify(exactly = 1) { api.logoutWithRefreshToken(RefreshRequest("live_refresh")) }
        coVerify(exactly = 0) { api.logout() }
        coVerify(exactly = 0) { api.refreshToken(any()) }
        verify { tokenManager.clearAll() }
    }

    /**
     * MR-2532: a refresh held (a 429's Retry-After) is exactly when the access
     * token cannot be renewed. The sign-out sends the refresh token at once,
     * even with an access token that still reads as usable, and asks for no
     * refresh while the hold stands.
     */
    @Test
    fun `logout during a refresh hold sends the refresh token without waiting for the hold`() = runTest {
        repository.clock = { 1_000_000L }
        coEvery { tokenManager.getRefreshToken() } returns "held_refresh"
        coEvery { tokenManager.getAccessToken() } returns "old_access"
        coEvery { api.refreshToken(any()) } returns refreshAnswer(429, retryAfter = "60")
        coEvery { api.logoutWithRefreshToken(any()) } returns Response.success(Unit)
        assertEquals(RefreshOutcome.TRANSIENT, repository.refreshToken())
        coVerify(exactly = 1) { api.refreshToken(any()) }

        repository.logout()

        coVerify(exactly = 1) { api.logoutWithRefreshToken(RefreshRequest("held_refresh")) }
        coVerify(exactly = 0) { api.logout() }
        coVerify(exactly = 1) { api.refreshToken(any()) } // the 429'd one; none at sign-out
    }

    /**
     * A logout that succeeds first time must NOT spend a refresh — rotating the
     * refresh token for no reason is exactly the kind of extra replay that made
     * reuse detection fire in production.
     */
    @Test
    fun `logout on a live access token does not burn a refresh`() = runTest {
        coEvery { api.logout() } returns Response.success(Unit)

        repository.logout()

        coVerify(exactly = 1) { api.logout() }
        coVerify(exactly = 0) { api.refreshToken(any()) }
        verify { tokenManager.clearAll() }
    }

    /**
     * MR-2532, owner decision 2026-11-24 ("never refresh at sign-out"), the
     * WHOLE sign-out as VpnManager.disconnectForSignOut and
     * AuthViewModel.logout run it, with the tunnel up and the access token
     * expired: the peer release sends nothing (the slot is freed by the
     * server's sweep), the session ends with the refresh token, and nothing
     * anywhere goes to /auth/refresh. Before, the release went through
     * withAutoRefresh and refreshed on its 401.
     */
    @Test
    fun `a whole sign-out with an expired access token never refreshes`() = runTest {
        every { tokenManager.hasUsableAccessToken(any()) } returns false
        every { tokenManager.getLastKeyId() } returns "key-1"
        every { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { api.logoutWithRefreshToken(any()) } returns Response.success(Unit)

        repository.releasePeerForSignOut("key-1")
        repository.logout()

        coVerify(exactly = 0) { api.refreshToken(any()) }
        coVerify(exactly = 0) { api.disconnect(any()) }
        coVerify(exactly = 0) { api.logout() }
        coVerify(exactly = 1) { api.logoutWithRefreshToken(RefreshRequest("live_refresh")) }
        verify { tokenManager.clearLastKeyId() }
    }

    /** ...and with a usable one: the release goes ONCE, and its 401 refreshes nothing. */
    @Test
    fun `the sign-out's peer release goes once and its 401 refreshes nothing`() = runTest {
        every { tokenManager.getLastKeyId() } returns "key-1"
        coEvery { api.disconnect(any()) } returns
            Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))

        repository.releasePeerForSignOut("key-1")

        coVerify(exactly = 1) { api.disconnect("key-1") }
        coVerify(exactly = 0) { api.refreshToken(any()) }
    }

    /**
     * Review of #666 (M1, L3): a refresh that outlived a sign-out lands after
     * the user signed in again. Its session is NOT revoked then: the server
     * would end that session, its sign-in's successor and the device's older
     * sign-ins, never a later sign-in (web #960); nothing is revoked while a
     * session is stored anyway.
     */
    @Test
    fun `a late rotation after a re-sign-in revokes nothing`() = runTest {
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { access = null; refresh = null }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        coEvery { api.logout() } returns Response.success(Unit)
        coEvery { api.login(any()) } returns Response.success(
            LoginResponse(ok = true, tokens = TokenPair("new_account_access", "new_account_refresh")),
        )
        val answer = CompletableDeferred<Unit>()
        coEvery { api.refreshToken(any()) } coAnswers {
            answer.await()
            Response.success(RefreshResponse(accessToken = "late_access", refreshToken = "late_refresh", expiresIn = 3600))
        }

        val caller = launch { repository.refreshToken() }
        runCurrent()
        caller.cancel()
        repository.logout()
        repository.login("next@test.com", "pass123")
        answer.complete(Unit)
        runCurrent()

        coVerify(exactly = 0) { api.logoutWithRefreshToken(any()) }
        assertEquals("new_account_refresh", refresh)
    }

    /**
     * MR-2613 (D-2, review of #475 / #666): a dial's /vpn/connect, a heartbeat
     * or a superseded release still out when the user signs out got a 401 and
     * refreshed, for up to the release's 10 s and the server half's 15 s.
     * Once the sign-out has begun, a 401 refreshes nothing. It is answered
     * "temporarily unavailable" (503): never a sign-out of its own, which
     * would clear the tokens before the server half read them. The session
     * is the sign-out's to end, and the next sign-in ends the latch.
     */
    @Test
    fun `a 401 during a sign-out refreshes nothing and ends nothing until the next sign-in`() = runTest {
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.getLastKeyId() } returns "key-1"
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        coEvery { api.disconnect(any()) } coAnswers {
            Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType()))
        }
        coEvery { api.refreshToken(any()) } returns Response.success(
            RefreshResponse(accessToken = "rotated_access", refreshToken = "rotated_refresh", expiresIn = 3600),
        )
        coEvery { api.login(any()) } returns Response.success(
            LoginResponse(ok = true, tokens = TokenPair("new_access", "new_refresh")),
        )

        repository.beginSignOut()
        val released = repository.disconnectVpn("key-1")
        val retried = repository.refreshToken()

        assertEquals(503, (released as ApiResult.Error).code)
        assertEquals(RefreshOutcome.TRANSIENT, retried)
        coVerify(exactly = 0) { api.refreshToken(any()) }
        verify(exactly = 0) { tokenManager.clearAll() }
        assertEquals("the session is the sign-out's to end", "old_refresh", refresh)

        repository.login("next@test.com", "pass123")
        repository.disconnectVpn("key-1")

        coVerify(exactly = 1) { api.refreshToken(any()) }
    }

    /**
     * MR-2613 (D-2): the latch is read again under the refresh lock, so a
     * refresh asked for before the sign-out began, queued behind one already
     * on the wire, sends nothing. The one on the wire still lands its pair:
     * the server has consumed the token it presented, and the sign-out waits
     * for it and ends the session with what it landed (MR-2532).
     */
    @Test
    fun `a refresh queued when a sign-out begins sends nothing and the one on the wire still lands`() = runTest {
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        val answer = CompletableDeferred<Unit>()
        coEvery { api.refreshToken(any()) } coAnswers {
            answer.await()
            Response.success(RefreshResponse(accessToken = "rotated_access", refreshToken = "rotated_refresh", expiresIn = 3600))
        }

        val onTheWire = async { repository.refreshToken("old_access") }
        runCurrent()
        // No access token to compare: it would rotate whatever is stored.
        val queued = async { repository.refreshToken() }
        runCurrent()
        repository.beginSignOut()
        answer.complete(Unit)

        assertEquals(RefreshOutcome.SUCCESS, onTheWire.await())
        assertEquals(RefreshOutcome.TRANSIENT, queued.await())
        coVerify(exactly = 1) { api.refreshToken(any()) }
        assertEquals("rotated_refresh", refresh)
    }

    /**
     * MR-2613 (D-2): logout() latches the sign-out first, before it waits for
     * a refresh already on the wire (MR-2532), so a 401 meanwhile does not
     * queue a refresh of its own behind that one.
     */
    @Test
    fun `logout latches the sign-out before it waits for a refresh on the wire`() = runTest {
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { access = null; refresh = null }
        every { tokenManager.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
        coEvery { api.logout() } returns Response.success(Unit)
        val answer = CompletableDeferred<Unit>()
        coEvery { api.refreshToken(any()) } coAnswers {
            answer.await()
            Response.success(RefreshResponse(accessToken = "rotated_access", refreshToken = "rotated_refresh", expiresIn = 3600))
        }

        val onTheWire = async { repository.refreshToken("old_access") }
        runCurrent()
        val signOut = launch { repository.logout() }
        runCurrent()
        val meanwhile = async { repository.refreshToken() }
        runCurrent()

        assertTrue("a refresh asked for during the sign-out queued behind the one on the wire", meanwhile.isCompleted)
        assertEquals(RefreshOutcome.TRANSIENT, meanwhile.await())
        answer.complete(Unit)
        assertEquals(RefreshOutcome.SUCCESS, onTheWire.await())
        signOut.join()
        coVerify(exactly = 1) { api.refreshToken(any()) }
        coVerify(exactly = 1) { api.logout() }
        assertNull(refresh)
    }

    /**
     * If the refresh token is dead too, there is nothing left to revoke. What
     * this pins is that logout does NOT then replay the dead token: exactly one
     * refresh, and no retry of api.logout afterwards.
     *
     * That restraint is the whole of finding #243. A rejected refresh token
     * replayed against the server re-runs reuse detection, and every replay
     * revoked the account's sessions AND every WireGuard peer — four
     * revocations in one minute in production on 2026-07-28. Routing logout
     * through withAutoRefresh added a NEW caller of refreshToken(), so it needs
     * its own guard against becoming another replay source.
     *
     * NOTE: this test deliberately does NOT assert `clearAll`, even though
     * clearAll does happen here. On a 401 refresh, refreshToken() clears the
     * tokens ITSELF, so a `verify { clearAll() }` here passes whether or not
     * logout's own unconditional clear exists — verified by deleting that line
     * and watching this test still go green. The unconditional clear is pinned
     * by `logout still signs out locally when the device is offline` below,
     * where refreshToken() provably never clears.
     */
    @Test
    fun `logout does not replay a dead refresh token`() = runTest {
        coEvery { tokenManager.getRefreshToken() } returns "dead_refresh"
        val unauthorized = "Unauthorized".toResponseBody("text/plain".toMediaType())
        coEvery { api.logout() } returns Response.error(401, unauthorized)
        coEvery { api.logoutWithRefreshToken(any()) } returns Response.error(401, unauthorized)

        repository.logout()

        // MR-2532: the bearer's 401 sends the refresh token ONCE to /auth/logout,
        // which refuses an unknown token without any reuse response; nothing
        // goes to /auth/refresh, and nothing is sent again.
        coVerify(exactly = 1) { api.logout() }
        coVerify(exactly = 1) { api.logoutWithRefreshToken(RefreshRequest("dead_refresh")) }
        coVerify(exactly = 0) { api.refreshToken(any()) }
    }

    /**
     * The unconditional local sign-out, pinned where nothing else can supply it.
     *
     * Offline is the case that matters: "Log out" must never leave the user
     * signed in on the handset because the network happened to be down. Both
     * calls throw the way OkHttp throws with no route to the host, so
     * refreshToken() returns TRANSIENT — the one refresh outcome that
     * deliberately leaves the stored tokens alone (a 5xx or a dead Wi-Fi must
     * not destroy a valid session). Nothing in the refresh path can call
     * clearAll here, so the only possible source is logout's own trailing
     * clear. Delete that line and this test fails; that is the point of it.
     */
    @Test
    fun `logout still signs out locally when the device is offline`() = runTest {
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { api.logout() } throws IOException("Unable to resolve host api.birdo.app")
        coEvery { api.refreshToken(any()) } throws IOException("Unable to resolve host api.birdo.app")

        repository.logout()

        verify(exactly = 1) { tokenManager.clearAll() }
    }

    /**
     * ...and it must not HANG on the way, which is the other half of "logout
     * must never fail because the network is down".
     *
     * A server that accepts the connection and then never answers does not
     * throw — it just sits there. NetworkModule's `callTimeout` bounds each
     * round trip at 45 s, and routing logout through the refresh path turns
     * one stalled round trip into up to three, so
     * [BirdoRepository.LOGOUT_SERVER_CALL_TIMEOUT_MS] is what bounds the whole.
     *
     * runTest's virtual clock makes the wait free but still real to the code
     * under test, so asserting `currentTime` pins the actual budget rather than
     * just "it eventually returned". Remove the withTimeout and this test hangs
     * until the suite times out instead of passing.
     */
    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun `logout gives up on a server that never answers and still signs out`() = runTest {
        coEvery { api.logout() } coAnswers {
            delay(Long.MAX_VALUE)
            Response.success(Unit)
        }

        val startedAt = currentTime
        repository.logout()

        assertEquals(
            "logout must abandon the server call at the declared budget",
            BirdoRepository.LOGOUT_SERVER_CALL_TIMEOUT_MS,
            currentTime - startedAt,
        )
        verify(exactly = 1) { tokenManager.clearAll() }
    }

    /**
     * SIGNOUT-NONCANCELLABLE-MUST-STAY (review of #702): the caller of
     * logout() can be cancelled during the server half, which waits up to
     * [BirdoRepository.LOGOUT_SERVER_CALL_TIMEOUT_MS]. AuthViewModel.logout()
     * runs it in its viewModelScope, cleared when the activity finishes. The
     * local sign-out must still run: logout() latched the repository first
     * (MR-2613), and only a sign-in clears that latch. A sign-out that stopped
     * here left the tokens stored and every refresh answering "temporarily
     * unavailable" until the next sign-in. Until this row the local sign-out
     * ran only because the catch around the server half also swallowed the
     * CancellationException; narrow that catch and it was gone.
     */
    @Test
    fun `a sign-out cancelled during its server half still signs out locally`() = runTest {
        var access: String? = "old_access"
        var refresh: String? = "old_refresh"
        every { tokenManager.getAccessToken() } answers { access }
        every { tokenManager.getRefreshToken() } answers { refresh }
        every { tokenManager.clearAll() } answers { access = null; refresh = null }
        val onTheWire = CompletableDeferred<Unit>()
        coEvery { api.logout() } coAnswers {
            onTheWire.complete(Unit)
            awaitCancellation()
        }

        val signOut = launch { repository.logout() }
        onTheWire.await()
        signOut.cancel()
        signOut.join()

        assertEquals("the caller's cancel, not the time box", 0L, currentTime)
        verify(exactly = 1) { tokenManager.clearAll() }
        verify(exactly = 1) { deviceInfoProvider.forgetPostQuantumKeypair() }
        assertNull(refresh)
    }

    /**
     * ...and the caller's cancellation still reaches it. The local sign-out
     * no longer depends on the catch around the server half swallowing the
     * CancellationException, which also broke structured concurrency: the
     * caller's next step ran in a coroutine that was already cancelled.
     */
    @Test
    fun `a sign-out cancelled during its server half passes the cancellation on`() = runTest {
        val onTheWire = CompletableDeferred<Unit>()
        coEvery { api.logout() } coAnswers {
            onTheWire.complete(Unit)
            awaitCancellation()
        }
        var nextStepRan = false

        val signOut = launch {
            repository.logout()
            nextStepRan = true
        }
        onTheWire.await()
        signOut.cancel()
        signOut.join()

        assertFalse("the caller's cancellation is not swallowed", nextStepRan)
    }

    // ── Delete Account ──────────────────────────────────────────

    @Test
    fun `deleteAccount success resets the device identity`() = runTest {
        coEvery { api.deleteAccount(any(), any()) } returns Response.success(
            DeleteAccountResponse(success = true)
        )

        val result = repository.deleteAccount("pass123")

        assertTrue(result is ApiResult.Success)
        verify { tokenManager.clearAll() }
        // The SSAID-derived deviceId must not outlive the account it
        // identified — kept, it joins the erased account to the next one
        // registered on this handset.
        verify(exactly = 1) { deviceInfoProvider.resetDeviceIdentity() }
    }

    // ── MR-953 F5 (review of #622): the API answers DohResolver keeps for Stealth ──
    //
    // Forgotten on an explicit logout and an erasure, NOT on a dead session:
    // on a 401 a Stealth tunnel stays up, and the sign-in that follows needs
    // the address on a network that blocks DoH. (TokenManagerTest pins that
    // the real clearAll leaves them too.)

    @Suppress("UNCHECKED_CAST")
    private fun liveDohAnswers(): MutableMap<String, app.birdo.vpn.data.network.DohResolver.Remembered> {
        val field = app.birdo.vpn.data.network.DohResolver::class.java.getDeclaredField("remembered")
        field.isAccessible = true
        return field.get(app.birdo.vpn.data.network.DohResolver)
            as MutableMap<String, app.birdo.vpn.data.network.DohResolver.Remembered>
    }

    private val keptAnswer = app.birdo.vpn.data.network.DohResolver.Remembered(
        listOf(java.net.InetAddress.getByAddress("api.birdo.app", byteArrayOf(198.toByte(), 51, 100, 7))),
        1_000L,
        fromSystem = true,
    )

    @Test
    fun `logout forgets the API answers kept for Stealth`() = runTest {
        val live = liveDohAnswers()
        live["api.birdo.app"] = keptAnswer
        try {
            coEvery { api.logout() } returns Response.success(Unit)

            repository.logout()

            assertTrue("logout kept an API answer: ${live.keys}", live.isEmpty())
        } finally {
            live.clear()
        }
    }

    @Test
    fun `an erasure forgets the API answers kept for Stealth`() = runTest {
        val live = liveDohAnswers()
        live["api.birdo.app"] = keptAnswer
        try {
            coEvery { api.deleteAccount(any(), any()) } returns Response.success(DeleteAccountResponse(success = true))

            assertTrue(repository.deleteAccount("pass123") is ApiResult.Success)

            assertTrue("an erasure kept an API answer: ${live.keys}", live.isEmpty())
        } finally {
            live.clear()
        }
    }

    /**
     * Refresh of #622 onto main: the sign-out's call sits in logout()'s
     * NonCancellable finally (MR-2761), with the token clear. A sign-out whose
     * caller is cancelled during the server half still forgets the answers,
     * as it still clears the tokens. (The erasure's call runs in
     * clearAfterErasure(), synchronously after a confirmed deletion; the test
     * above pins it.)
     */
    @Test
    fun `a sign-out cancelled during its server half still forgets the API answers kept for Stealth`() = runTest {
        val live = liveDohAnswers()
        live["api.birdo.app"] = keptAnswer
        try {
            val onTheWire = CompletableDeferred<Unit>()
            coEvery { api.logout() } coAnswers {
                onTheWire.complete(Unit)
                awaitCancellation()
            }

            val signOut = launch { repository.logout() }
            onTheWire.await()
            signOut.cancel()
            signOut.join()

            verify(exactly = 1) { tokenManager.clearAll() }
            assertTrue("a cancelled sign-out kept an API answer: ${live.keys}", live.isEmpty())
        } finally {
            live.clear()
        }
    }

    @Test
    fun `a dead session keeps the API answers kept for Stealth`() = runTest {
        val live = liveDohAnswers()
        live["api.birdo.app"] = keptAnswer
        try {
            coEvery { tokenManager.getRefreshToken() } returns "old_refresh"
            coEvery { api.refreshToken(any()) } returns
                Response.error(401, "Invalid token".toResponseBody("text/plain".toMediaType()))

            assertEquals(RefreshOutcome.UNAUTHORIZED, repository.refreshToken())

            // The dead-session clear did run…
            verify(exactly = 1) { tokenManager.clearAll() }
            // …and the address the Stealth tunnel's next sign-in needs is still there.
            assertSame(keptAnswer, live["api.birdo.app"])
        } finally {
            live.clear()
        }
    }

    /** ACCOUNT-API-2026-10-01, item 85: the code rides the same body, and only when there is one. */
    @Test
    fun `deleteAccount sends the 2FA code with the password`() = runTest {
        coEvery { api.deleteAccount(any(), any()) } returns Response.success(DeleteAccountResponse(success = true))

        repository.deleteAccount("pass123", "123456")
        repository.deleteAccount("pass123")

        coVerify(exactly = 1) { api.deleteAccount(DeleteAccountRequest("pass123", "123456"), AroundTunnel) }
        coVerify(exactly = 1) { api.deleteAccount(DeleteAccountRequest("pass123", null), AroundTunnel) }
    }

    @Test
    fun `failed deleteAccount keeps the device identity`() = runTest {
        val err = "nope".toResponseBody("text/plain".toMediaType())
        coEvery { api.deleteAccount(any(), any()) } returns Response.error(400, err)

        repository.deleteAccount("wrong-pass")

        // The account still exists — its slot reclamation depends on the id
        // staying stable, so a refused deletion must not rotate it.
        verify(exactly = 0) { deviceInfoProvider.resetDeviceIdentity() }
        verify(exactly = 0) { deviceInfoProvider.forgetPostQuantumKeypair() }
    }

    // ── ML-KEM keypair rotation (audit 2026-09-29, D-15) ────────

    @Test
    fun `deleteAccount success forgets the ML-KEM keypair`() = runTest {
        coEvery { api.deleteAccount(any(), any()) } returns Response.success(
            DeleteAccountResponse(success = true)
        )

        repository.deleteAccount("pass123")

        // The per-install PQ public key rides every /connect body; kept, it
        // joins the erased account to the next one on this handset.
        verify(exactly = 1) { deviceInfoProvider.forgetPostQuantumKeypair() }
    }

    @Test
    fun `logout forgets the ML-KEM keypair`() = runTest {
        coEvery { api.logout() } returns Response.success(Unit)

        repository.logout()

        verify(exactly = 1) { deviceInfoProvider.forgetPostQuantumKeypair() }
        // …but not the deviceId: a live account's slot reclamation keys on it.
        verify(exactly = 0) { deviceInfoProvider.resetDeviceIdentity() }
    }

    @Test
    fun `logout still completes when the keypair cannot be deleted`() = runTest {
        coEvery { api.logout() } returns Response.success(Unit)
        every { deviceInfoProvider.forgetPostQuantumKeypair() } throws IllegalStateException("keystore")

        repository.logout()

        verify(exactly = 1) { tokenManager.clearAll() }
    }

    // ── Get Profile ─────────────────────────────────────────────

    @Test
    fun `getProfile success returns user`() = runTest {
        val profile = UserProfile(id = "1", email = "user@test.com")
        coEvery { api.getProfile() } returns Response.success(profile)

        val result = repository.getProfile()

        assertTrue(result is ApiResult.Success)
        assertEquals("user@test.com", (result as ApiResult.Success).data.email)
    }

    @Test
    fun `getProfile 401 triggers refresh and retries`() = runTest {
        val profile = UserProfile(id = "1", email = "user@test.com")
        val errorBody = "Unauthorized".toResponseBody("text/plain".toMediaType())
        // First call returns 401, retry succeeds
        coEvery { api.getProfile() } returnsMany listOf(
            Response.error(401, errorBody),
            Response.success(profile),
        )
        coEvery { tokenManager.getRefreshToken() } returns "refresh"
        coEvery { api.refreshToken(any()) } returns Response.success(
            RefreshResponse(accessToken = "new_access", expiresIn = 3600)
        )

        val result = repository.getProfile()

        assertTrue(result is ApiResult.Success)
        assertEquals("user@test.com", (result as ApiResult.Success).data.email)
    }

    // ── Get Servers ─────────────────────────────────────────────

    @Test
    fun `getServers returns server list`() = runTest {
        val servers = listOf(
            VpnServer(id = "1", name = "Utah 1", country = "US", countryCode = "US"),
            VpnServer(id = "2", name = "London 1", country = "UK", countryCode = "GB"),
        )
        coEvery { api.getServers() } returns Response.success(servers)

        val result = repository.getServers()

        assertTrue(result is ApiResult.Success)
        assertEquals(2, (result as ApiResult.Success).data.size)
    }

    // ── Connect VPN ─────────────────────────────────────────────

    @Test
    fun `connectVpn success stores key and server info`() = runTest {
        val response = ConnectResponse(
            success = true,
            keyId = "key123",
            config = "wireguard_config",
        )
        coEvery { api.connect(any()) } returns Response.success(response)

        val result = repository.connectVpn("server_1")

        assertTrue(result is ApiResult.Success)
        verify { tokenManager.setLastKeyId("key123") }
        // The private key is generated locally and handed back for this session
        // only: it is never written to the token store (A1-041).
        assertNotNull((result as ApiResult.Success).data.privateKey)
    }

    @Test
    fun `connectVpn forwards stealth quantum and PQ public key`() = runTest {
        val request = slot<ConnectRequest>()
        coEvery { api.connect(capture(request)) } returns Response.success(
            ConnectResponse(success = true, keyId = "key123")
        )

        val result = repository.connectVpn(
            serverNodeId = "server_1",
            deviceName = "Pixel 9",
            stealthMode = true,
            quantumProtection = true,
            pqClientPublicKey = "pq-public-key",
        )

        assertTrue(result is ApiResult.Success)
        assertEquals("server_1", request.captured.serverNodeId)
        assertEquals("Pixel 9", request.captured.deviceName)
        assertNotNull(request.captured.clientPublicKey)
        assertEquals(true, request.captured.stealthMode)
        assertEquals(true, request.captured.quantumProtection)
        assertEquals("pq-public-key", request.captured.pqClientPublicKey)
        // A client that uploaded an ML-KEM key MUST assert it can decapsulate,
        // or the server ships the PSK over TLS and the HNDL property is lost.
        assertEquals(true, request.captured.pqClientCanDecapsulate)
    }

    @Test
    fun `connectVpn forwards the BirdoShield flag and leaves it off by default`() = runTest {
        // D18: the per-device opt-in only exists on the connect body, so the
        // repository must pass it through verbatim on the single-hop path.
        val request = slot<ConnectRequest>()
        coEvery { api.connect(capture(request)) } returns Response.success(
            ConnectResponse(success = true, keyId = "key123")
        )

        repository.connectVpn(serverNodeId = "server_1", dnsFiltering = true)
        assertEquals(true, request.captured.dnsFiltering)

        repository.connectVpn(serverNodeId = "server_1")
        assertEquals(false, request.captured.dnsFiltering)
    }

    @Test
    fun `connectVpn does not claim decapsulation without an ML-KEM key`() = runTest {
        val request = slot<ConnectRequest>()
        coEvery { api.connect(capture(request)) } returns Response.success(
            ConnectResponse(success = true, keyId = "key123")
        )

        repository.connectVpn(serverNodeId = "server_1")

        assertEquals(false, request.captured.pqClientCanDecapsulate)
    }

    @Test
    fun `both connect routes turn a 503 psk_delivery_unavailable into a retryable error with the server's wait`() = runTest {
        // MR-1639: vpn.controller.ts rethrowPskDeliveryRefusal, on /vpn/connect
        // and /vpn/multi-hop/connect alike. No Retry-After header: the wait is
        // only in details.
        fun <T> refusal(): Response<T> = Response.error(
            503,
            ("""{"statusCode":503,"message":"We could not set up a secure connection to this server just now. """ +
                """Please try again in a moment.","error":"psk_delivery_unavailable","timestamp":"2026-10-13T09:00:00.000Z",""" +
                """"path":"/vpn/connect","details":{"retryable":true,"retryAfterSeconds":30}}""")
                .toResponseBody("application/json".toMediaType()),
        )
        coEvery { api.connect(any()) } returns refusal()
        coEvery { api.connectMultiHop(any()) } returns refusal()

        val single = repository.connectVpn(serverNodeId = "server_1", quantumProtection = true, pqClientPublicKey = "pq")
            as ApiResult.Error
        val multi = repository.connectMultiHop("de-1", "nl-1", quantumProtection = true, pqClientPublicKey = "pq")
            as ApiResult.Error

        for (error in listOf(single, multi)) {
            assertEquals(503, error.code)
            assertEquals(ConnectErrorCode.PSK_DELIVERY_UNAVAILABLE, error.serverCode)
            assertEquals(FailureReason.SERVER_UNAVAILABLE, error.reason)
            assertEquals(30_000L, error.retryAfterMs)
            assertEquals(StringsXml.text("error_secure_setup_unavailable"), error.message)
        }
        // A refusal mints nothing: no key id is recorded for a peer the server rolled back.
        verify(exactly = 0) { tokenManager.setLastKeyId(any()) }
    }

    @Test
    fun `both connect routes turn a 503 tunnel_address_unavailable into a retryable error with the server's 15 s`() = runTest {
        // MR-2058: vpn.controller.ts rethrowRetryableConnectRefusal for
        // TunnelAddressUnavailableError (birdo-web #711), on /vpn/connect and
        // /vpn/multi-hop/connect alike. It used to decode as UNKNOWN.
        fun <T> refusal(): Response<T> = Response.error(
            503,
            ("""{"statusCode":503,"message":"We could not assign your connection an address on this server """ +
                """just now. Please try again in a moment.","error":"tunnel_address_unavailable",""" +
                """"timestamp":"2026-10-15T09:00:00.000Z","path":"/vpn/connect",""" +
                """"details":{"retryable":true,"retryAfterSeconds":15}}""")
                .toResponseBody("application/json".toMediaType()),
        )
        coEvery { api.connect(any()) } returns refusal()
        coEvery { api.connectMultiHop(any()) } returns refusal()

        val single = repository.connectVpn(serverNodeId = "server_1") as ApiResult.Error
        val multi = repository.connectMultiHop("de-1", "nl-1") as ApiResult.Error

        for (error in listOf(single, multi)) {
            assertEquals(503, error.code)
            assertEquals("tunnel_address_unavailable", error.serverCode.wire)
            assertTrue(error.serverCode.retryable)
            assertEquals(FailureReason.SERVER_UNAVAILABLE, error.reason)
            assertEquals(15_000L, error.retryAfterMs)
            assertEquals(StringsXml.text("error_server_unavailable"), error.message)
        }
        verify(exactly = 0) { tokenManager.setLastKeyId(any()) }
    }

    // ── Disconnect VPN ──────────────────────────────────────────

    @Test
    fun `disconnectVpn calls API with stored key ID`() = runTest {
        coEvery { tokenManager.getLastKeyId() } returns "key123"
        coEvery { api.disconnect("key123") } returns Response.success(Unit)

        val result = repository.disconnectVpn()

        assertTrue(result is ApiResult.Success)
        coVerify { api.disconnect("key123") }
    }

    @Test
    fun `disconnectVpn without key ID skips API call`() = runTest {
        coEvery { tokenManager.getLastKeyId() } returns null

        val result = repository.disconnectVpn()

        assertTrue(result is ApiResult.Success)
        coVerify(exactly = 0) { api.disconnect(any()) }
    }

    /**
     * A1-005: Disconnect then a quick Connect. The Disconnect's DELETE was
     * still in flight when the new connect stored its key id — and on return
     * the old DELETE cleared it unconditionally: the new session stopped
     * heartbeating and its live peer was reaped five minutes later.
     */
    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun `a late DELETE never clears the next session's key id`() = runTest {
        var storedKey: String? = "key-1"
        every { tokenManager.getLastKeyId() } answers { storedKey }
        every { tokenManager.setLastKeyId(any()) } answers { storedKey = firstArg() }
        every { tokenManager.clearLastKeyId() } answers { storedKey = null }
        val gate = kotlinx.coroutines.CompletableDeferred<Response<Unit>>()
        coEvery { api.disconnect("key-1") } coAnswers { gate.await() }
        coEvery { api.connect(any()) } returns Response.success(ConnectResponse(success = true, keyId = "key-2"))

        val late = async { repository.disconnectVpn() }
        runCurrent()
        repository.connectVpn("server_1")
        gate.complete(Response.success(Unit))
        late.await()

        assertEquals("key-2", storedKey)
    }

    @Test
    fun `disconnectVpn releases the key it is named, and clears the stored id only when it matches`() = runTest {
        coEvery { tokenManager.getLastKeyId() } returns "key-other"
        coEvery { api.disconnect("key-explicit") } returns Response.success(Unit)

        repository.disconnectVpn("key-explicit")

        coVerify { api.disconnect("key-explicit") }
        verify(exactly = 0) { tokenManager.clearLastKeyId() }
    }

    @Test
    fun `a heartbeat with no key id says so with its own code`() = runTest {
        coEvery { tokenManager.getLastKeyId() } returns null

        val result = repository.sendHeartbeat()

        assertEquals(BirdoRepository.CODE_NO_ACTIVE_KEY, (result as ApiResult.Error).code)
        coVerify(exactly = 0) { api.heartbeat(any(), any()) }
    }

    @Test
    fun `a heartbeat names the session's own key when given one`() = runTest {
        coEvery { tokenManager.getLastKeyId() } returns "stored"
        coEvery { api.heartbeat("session-key", any()) } returns Response.success(HeartbeatResponse())

        repository.sendHeartbeat("session-key")

        coVerify { api.heartbeat("session-key", null) }
        coVerify(exactly = 0) { api.heartbeat("stored", any()) }
    }

    /** REVIEW-AND2-001: the dead-tunnel probe carries the tag that sends it around the tunnel. */
    @Test
    fun `only the dead-tunnel probe is tagged to go around the tunnel`() = runTest {
        coEvery { api.heartbeat(any(), any()) } returns Response.success(HeartbeatResponse())

        repository.sendHeartbeat("session-key", aroundTunnel = true)
        repository.sendHeartbeat("session-key")

        coVerify(exactly = 1) { api.heartbeat("session-key", AroundTunnel) }
        coVerify(exactly = 1) { api.heartbeat("session-key", null) }
    }

    // ── Anonymous Login ─────────────────────────────────────────

    @Test
    fun `loginAnonymous success stores tokens`() = runTest {
        val response = AnonymousLoginResponse(
            ok = true,
            anonymousId = "anon_123",
            tokens = TokenPair("access_anon", "refresh_anon"),
        )
        coEvery { api.loginAnonymous(any()) } returns Response.success(response)

        val result = repository.loginAnonymous("device_abc")

        assertTrue(result is ApiResult.Success)
        assertTrue((result as ApiResult.Success).data.ok)
        verify { tokenManager.setTokens("access_anon", "refresh_anon") }
    }

    @Test
    fun `loginAnonymous failure returns error`() = runTest {
        val errorBody = "Rate limited".toResponseBody("text/plain".toMediaType())
        coEvery { api.loginAnonymous(any()) } returns Response.error(429, errorBody)

        val result = repository.loginAnonymous("device_abc")

        assertTrue(result is ApiResult.Error)
        assertEquals(429, (result as ApiResult.Error).code)
    }

    // ── Multi-Hop ───────────────────────────────────────────────

    @Test
    fun `connectMultiHop forwards stealth quantum and PQ public key`() = runTest {
        val request = slot<MultiHopConnectRequest>()
        coEvery { api.connectMultiHop(capture(request)) } returns Response.success(
            MultiHopConnectResponse(success = true, keyId = "mh-key")
        )

        val result = repository.connectMultiHop(
            entryNodeId = "de-1",
            exitNodeId = "nl-1",
            deviceName = "Pixel 9",
            stealthMode = true,
            quantumProtection = true,
            pqClientPublicKey = "pq-public-key",
        )

        assertTrue(result is ApiResult.Success)
        assertEquals("de-1", request.captured.entryNodeId)
        assertEquals("nl-1", request.captured.exitNodeId)
        assertEquals("Pixel 9", request.captured.deviceName)
        assertNotNull(request.captured.clientPublicKey)
        assertEquals(true, request.captured.stealthMode)
        assertEquals(true, request.captured.quantumProtection)
        assertEquals("pq-public-key", request.captured.pqClientPublicKey)
        // The multi-hop twin must carry the HNDL opt-in exactly like single-hop.
        assertEquals(true, request.captured.pqClientCanDecapsulate)
    }

    @Test
    fun `connectMultiHop forwards the BirdoShield flag and leaves it off by default`() = runTest {
        // D18 twin of the single-hop case: a double-hop user must be able to
        // opt into the filtering resolver exactly like a single-hop one.
        val request = slot<MultiHopConnectRequest>()
        coEvery { api.connectMultiHop(capture(request)) } returns Response.success(
            MultiHopConnectResponse(success = true, keyId = "mh-key")
        )

        repository.connectMultiHop(entryNodeId = "de-1", exitNodeId = "nl-1", dnsFiltering = true)
        assertEquals(true, request.captured.dnsFiltering)

        repository.connectMultiHop(entryNodeId = "de-1", exitNodeId = "nl-1")
        assertEquals(false, request.captured.dnsFiltering)
    }

    @Test
    fun `connectMultiHop forwards the adaptive-transport fallback reason`() = runTest {
        // Without this field on the wire, a multi-hop user on a DPI-filtered
        // network can never obtain the stealth rebuild single-hop already gets.
        val request = slot<MultiHopConnectRequest>()
        coEvery { api.connectMultiHop(capture(request)) } returns Response.success(
            MultiHopConnectResponse(success = true, keyId = "mh-key")
        )

        repository.connectMultiHop(
            entryNodeId = "de-1",
            exitNodeId = "nl-1",
            fallbackReason = app.birdo.vpn.shared.model.TransportFallbackReason.HANDSHAKE_TIMEOUT,
        )

        assertEquals(
            app.birdo.vpn.shared.model.TransportFallbackReason.HANDSHAKE_TIMEOUT,
            request.captured.fallbackReason,
        )
    }

    @Test
    fun `connectMultiHop omits fallbackReason on a normal first attempt`() = runTest {
        val request = slot<MultiHopConnectRequest>()
        coEvery { api.connectMultiHop(capture(request)) } returns Response.success(
            MultiHopConnectResponse(success = true, keyId = "mh-key")
        )

        repository.connectMultiHop(entryNodeId = "de-1", exitNodeId = "nl-1")

        assertNull(request.captured.fallbackReason)
    }

    // ── Port Forwarding ─────────────────────────────────────────

    @Test
    fun `getPortForwards returns list`() = runTest {
        val forwards = listOf(
            PortForward(id = "pf-1", externalPort = 8080, internalPort = 8080, protocol = "tcp"),
        )
        coEvery { api.getPortForwards() } returns Response.success(forwards)

        val result = repository.getPortForwards()

        assertTrue(result is ApiResult.Success)
        assertEquals(1, (result as ApiResult.Success).data.size)
    }

    @Test
    fun `deletePortForward calls API`() = runTest {
        coEvery { api.deletePortForward("pf-1") } returns Response.success(Unit)

        val result = repository.deletePortForward("pf-1")

        assertTrue(result is ApiResult.Success)
        coVerify { api.deletePortForward("pf-1") }
    }

    /**
     * A2-038: the hand-rolled copy of the refresh policy reported a failed
     * retry after a SUCCESSFUL refresh as "Session expired" 401, which signs a
     * user out of a session that was just proven good.
     */
    @Test
    fun `deletePortForward reports the retry's real status after a good refresh`() = runTest {
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { api.refreshToken(any()) } returns Response.success(
            RefreshResponse(accessToken = "new_access", expiresIn = 3600)
        )
        coEvery { api.deletePortForward("pf-1") } returnsMany listOf(
            Response.error(401, "Unauthorized".toResponseBody("text/plain".toMediaType())),
            Response.error(503, "down".toResponseBody("text/plain".toMediaType())),
        )

        val error = repository.deletePortForward("pf-1") as ApiResult.Error

        assertEquals(503, error.code)
        assertEquals(FailureReason.SERVER_UNAVAILABLE, error.reason)
    }

    @Test
    fun `a 204 from a no-body route is a success`() = runTest {
        coEvery { tokenManager.getLastKeyId() } returns "key123"
        coEvery { api.disconnect("key123") } returns Response.success(204, null as Unit?)
        coEvery { api.deletePortForward("pf-1") } returns Response.success(204, null as Unit?)

        assertTrue(repository.disconnectVpn() is ApiResult.Success)
        assertTrue(repository.deletePortForward("pf-1") is ApiResult.Success)
    }

    // ── Vouchers (A2-027) ───────────────────────────────────────

    @Test
    fun `a voucher redeemed with an expired access token refreshes and succeeds`() = runTest {
        coEvery { tokenManager.getRefreshToken() } returns "live_refresh"
        coEvery { api.refreshToken(any()) } returns Response.success(
            RefreshResponse(accessToken = "new_access", expiresIn = 3600)
        )
        coEvery { api.redeemVoucher(any()) } returnsMany listOf(
            Response.error(401, """{"statusCode":401,"message":"Unauthorized"}""".toResponseBody("application/json".toMediaType())),
            Response.success(RedeemVoucherResponse(ok = true, plan = "OPERATIVE", durationDays = 30)),
        )

        val result = repository.redeemVoucher("BIRD-AAAA-BBBB-CCCC")

        assertTrue(result is ApiResult.Success)
        assertTrue((result as ApiResult.Success).data.ok)
    }

    @Test
    fun `a voucher refusal keeps its slug, and an outage is not reported as the code`() = runTest {
        coEvery { api.redeemVoucher(any()) } returns Response.error(
            409, """{"error":"already_redeemed"}""".toResponseBody("application/json".toMediaType()),
        )
        val refused = repository.redeemVoucher("BIRD-AAAA-BBBB-CCCC") as ApiResult.Success
        assertEquals("already_redeemed", refused.data.error)
        assertFalse(refused.data.ok)

        coEvery { api.redeemVoucher(any()) } returns Response.error(
            503, "<html>down</html>".toResponseBody("text/html".toMediaType()),
        )
        val outage = repository.redeemVoucher("BIRD-AAAA-BBBB-CCCC") as ApiResult.Error
        assertEquals(StringsXml.text("error_server_unavailable"), outage.message)
    }

    // ── A connect refused inside a 200 (A2-030) ─────────────────

    @Test
    fun `a device-limit refusal carries the canonical sentence and stores no key`() = runTest {
        coEvery { api.connect(any()) } returns Response.success(
            ConnectResponse(success = false, message = "Device limit reached (5 devices for OPERATIVE plan)")
        )

        val result = repository.connectVpn("server_1") as ApiResult.Success

        assertFalse(result.data.success)
        assertEquals(StringsXml.text("error_device_limit"), result.data.message)
        verify(exactly = 0) { tokenManager.setLastKeyId(any()) }
    }

    /**
     * MR-139: birdo-web #739 types the refusal (`refusalReason`), so the
     * device cap is known by its code on both connect routes, however the
     * server words it; another reason keeps the server's sentence even when
     * the words look like the cap's.
     */
    @Test
    fun `both connect routes tell the device cap by refusalReason, not by the wording`() = runTest {
        val reworded = "Your plan allows 5 devices and all of them are connected."
        coEvery { api.connect(any()) } returns Response.success(
            ConnectResponse(success = false, message = reworded, refusalReason = "device_limit"),
        )
        coEvery { api.connectMultiHop(any()) } returns Response.success(
            MultiHopConnectResponse(success = false, message = reworded, refusalReason = "device_limit"),
        )

        val single = repository.connectVpn("server_1") as ApiResult.Success
        val multi = repository.connectMultiHop("entry_1", "exit_1") as ApiResult.Success

        assertEquals(StringsXml.text("error_device_limit"), single.data.message)
        assertEquals(StringsXml.text("error_device_limit"), multi.data.message)
        verify(exactly = 0) { tokenManager.setLastKeyId(any()) }

        val full = "Device limit reached on this server's pool. Pick another server."
        coEvery { api.connect(any()) } returns Response.success(
            ConnectResponse(success = false, message = full, refusalReason = "server_capacity"),
        )
        assertEquals(full, (repository.connectVpn("server_1") as ApiResult.Success).data.message)
    }

    // ── MR-1517: the plan-gating table every gate reads ──────────

    @Test
    fun `the client config's plan table is kept for every gate, and only a newer table replaces it`() = runTest {
        fun config(body: String) = NetworkModule.json.decodeFromString<ClientConfigResponse>(body)
        assertNull("nothing fetched yet: the built-in table", repository.cachedPlanGates())

        coEvery { api.getClientConfig(any()) } returns Response.success(
            config("""{"features":{"SOVEREIGN":{"multiHop":false,"portForwarding":true}}}"""),
        )
        repository.getClientConfig()
        val table = mapOf("SOVEREIGN" to mapOf(PlanFeature.MULTI_HOP to false, PlanFeature.PORT_FORWARDING to true))
        assertEquals(table, repository.cachedPlanGates())

        // An older deploy without `features`, an HTTP error and no network all keep it.
        coEvery { api.getClientConfig(any()) } returns Response.success(config("""{"dnsFilteringAvailable":true}"""))
        assertTrue(repository.getClientConfig() is ApiResult.Success)
        assertEquals(table, repository.cachedPlanGates())
        coEvery { api.getClientConfig(any()) } returns Response.error(503, "down".toResponseBody("text/plain".toMediaType()))
        assertTrue(repository.getClientConfig() is ApiResult.Error)
        coEvery { api.getClientConfig(any()) } throws IOException("offline")
        assertTrue(repository.getClientConfig() is ApiResult.Error)
        assertEquals(table, repository.cachedPlanGates())

        coEvery { api.getClientConfig(any()) } returns Response.success(
            config("""{"features":{"OPERATIVE":{"multiHop":true}}}"""),
        )
        repository.getClientConfig()
        assertEquals(mapOf("OPERATIVE" to mapOf(PlanFeature.MULTI_HOP to true)), repository.cachedPlanGates())
    }
}
