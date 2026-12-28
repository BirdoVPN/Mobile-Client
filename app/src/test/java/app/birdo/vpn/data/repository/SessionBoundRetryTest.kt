package app.birdo.vpn.data.repository

import app.birdo.vpn.billing.GooglePlayLinkResponse
import app.birdo.vpn.billing.StoreLinkOrigin
import app.birdo.vpn.billing.StoreLinkOutcome
import app.birdo.vpn.billing.StoreLinkRefusal
import app.birdo.vpn.data.api.BirdoApi
import app.birdo.vpn.data.auth.ClientDeviceInfo
import app.birdo.vpn.data.auth.DeviceInfoProvider
import app.birdo.vpn.data.auth.TokenManager
import app.birdo.vpn.data.model.*
import app.birdo.vpn.di.NetworkModule
import app.birdo.vpn.testing.StringsXml
import io.mockk.coEvery
import io.mockk.coVerify
import io.mockk.every
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.serializer
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import retrofit2.Response

/**
 * MR-3373: a request that belongs to one session is sent again after a 401
 * only while that session is still the stored one, and its late answer
 * changes nothing that a later sign-in stored. The bearer is read when a
 * request is SENT (AuthInterceptor), so the token store here is a live
 * stand-in and each send records the token it would really carry.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class SessionBoundRetryTest {

    /** One app: a token store, and a server whose FIRST answer waits for [firstAnswer] and is a 401 unless [accepted]. */
    private class World(scope: TestScope) {
        var access: String? = "first_access"
        var refresh: String? = "first_refresh"
        val sentWith = mutableListOf<String?>()
        val firstAnswer = CompletableDeferred<Unit>()

        /** The first answer is not the 401 but the real one, only late. */
        var accepted = false
        val api = mockk<BirdoApi>(relaxed = true)
        val device = mockk<DeviceInfoProvider>(relaxed = true)
        val repository: BirdoRepository

        init {
            val tokens = mockk<TokenManager>(relaxed = true)
            every { tokens.getAccessToken() } answers { access }
            every { tokens.getRefreshToken() } answers { refresh }
            every { tokens.clearAll() } answers { access = null; refresh = null }
            every { tokens.setTokens(any(), any()) } answers { access = firstArg(); refresh = secondArg() }
            every { device.current() } returns ClientDeviceInfo("dev", "Test", platformVersion = "15", appVersion = "1.0.0")
            coEvery { api.logout() } returns Response.success(Unit)
            coEvery { api.login(any()) } returns Response.success(
                LoginResponse(ok = true, tokens = TokenPair("second_access", "second_refresh")),
            )
            coEvery { api.refreshToken(any()) } returns Response.success(
                RefreshResponse(accessToken = "renewed_access", refreshToken = "renewed_refresh", expiresIn = 3600),
            )
            repository = BirdoRepository(api, tokens, device, ApiErrorMapper(StringsXml))
            repository.refreshScope = CoroutineScope(SupervisorJob() + StandardTestDispatcher(scope.testScheduler))
        }

        suspend fun <T> reply(retried: Response<T>): Response<T> {
            sentWith += access
            if (sentWith.size > 1) return retried
            firstAnswer.await()
            if (accepted) return retried
            return Response.error(401, """{"statusCode":401,"message":"Unauthorized"}""".toResponseBody("application/json".toMediaType()))
        }
    }

    /** One request the rule covers: its route, how the app sends it, and what "not sent again" reads as. */
    private class Bound(
        val name: String,
        val route: World.() -> Unit,
        val send: suspend BirdoRepository.() -> Any?,
        val temporary: (Any?) -> Boolean,
    )

    private val deletionRoute: World.() -> Unit = {
        coEvery { api.deleteAccount(any(), any()) } coAnswers { reply(Response.success(DeleteAccountResponse(success = true))) }
    }
    private val is503: (Any?) -> Boolean = { it is ApiResult.Error && it.code == 503 }
    private val isNetwork: (Any?) -> Boolean = { it is RotationResult.Refused && it.failure == RotationFailure.NETWORK }

    private val requests = listOf(
        Bound("deletion", deletionRoute, { deleteAccount(null) }, is503),
        Bound("deletion hold", deletionRoute, { requestDeletionHold(null) }, is503),
        Bound(
            "number change, prepare",
            { coEvery { api.rotateNumberPrepare(any()) } coAnswers { reply(Response.success(RotatePrepareResponse(ok = true))) } },
            { rotateNumberPrepare("1".repeat(24), null, null) },
            isNetwork,
        ),
        Bound(
            "number change, confirm",
            { coEvery { api.rotateNumberConfirm(any()) } coAnswers { reply(Response.success(RotateConfirmResponse(ok = true))) } },
            { rotateNumberConfirm("2".repeat(24)) },
            isNetwork,
        ),
        Bound(
            "purchase link",
            { coEvery { api.linkGooglePurchase(any()) } coAnswers { reply(Response.success(GooglePlayLinkResponse())) } },
            { linkGooglePurchase("purchase", StoreLinkOrigin.AUTO) },
            { it is StoreLinkOutcome.Refused && it.refusal == StoreLinkRefusal.TRANSIENT },
        ),
        Bound(
            "voucher",
            { coEvery { api.redeemVoucher(any()) } coAnswers { reply(Response.success(RedeemVoucherResponse(ok = true))) } },
            { redeemVoucher("CODE") },
            is503,
        ),
    )

    /**
     * Sends each request, runs [meanwhile] while its first answer is on the
     * way, lets the 401 arrive, and hands the world and the result to [check].
     */
    private fun eachRequest(meanwhile: suspend World.() -> Unit, check: World.(Bound, Any?) -> Unit) {
        for (request in requests) {
            runTest {
                val world = World(this)
                request.route(world)
                val result = async { request.send(world.repository) }
                runCurrent()
                assertEquals("${request.name}: first send", listOf<String?>("first_access"), world.sentWith)
                world.meanwhile()
                world.firstAnswer.complete(Unit)
                val answered = result.await()
                world.check(request, answered)
            }
        }
    }

    private fun World.assertNotSentAgain(request: Bound, result: Any?) {
        assertEquals("${request.name}: sent again", listOf<String?>("first_access"), sentWith)
        assertTrue("${request.name}: $result", request.temporary(result))
        assertEquals(request.name, "second_access", access)
        assertEquals(request.name, "second_refresh", refresh)
        assertEquals(request.name, 0L, repository.accountErasures.value)
        coVerify(exactly = 0) { api.refreshToken(any()) }
    }

    @Test
    fun `after a sign-out and another sign-in nothing is sent again`() = eachRequest(
        meanwhile = {
            repository.logout()
            repository.login("next@example.com", "pass123")
        },
    ) { request, result -> assertNotSentAgain(request, result) }

    @Test
    fun `another sign-in without a sign-out counts as well`() = eachRequest(
        meanwhile = { repository.login("next@example.com", "pass123") },
    ) { request, result -> assertNotSentAgain(request, result) }

    /** The control: an ordinary expiry still recovers. */
    @Test
    fun `in its own session it is sent again once with the renewed token`() = eachRequest(
        meanwhile = {},
    ) { request, _ ->
        assertEquals(request.name, listOf<String?>("first_access", "renewed_access"), sentWith)
        coVerify(exactly = 1) { api.refreshToken(any()) }
    }

    /** The control for the single flight (A2-007): a refresh by another request is the same session. */
    @Test
    fun `a refresh that another request made meanwhile is not another session`() = eachRequest(
        meanwhile = { assertEquals(RefreshOutcome.SUCCESS, repository.refreshToken("first_access")) },
    ) { request, _ ->
        assertEquals(request.name, listOf<String?>("first_access", "renewed_access"), sentWith)
        coVerify(exactly = 1) { api.refreshToken(any()) }
    }

    // The late answer

    /** Sends [request], runs [meanwhile] while the server works on it, lets its real answer arrive. */
    private fun late(
        route: World.() -> Unit,
        request: suspend BirdoRepository.() -> Any?,
        meanwhile: suspend World.() -> Unit,
        check: World.(Any?) -> Unit,
    ) = runTest {
        val world = World(this)
        world.accepted = true
        world.route()
        val result = async { world.repository.request() }
        runCurrent()
        world.meanwhile()
        world.firstAnswer.complete(Unit)
        val answered = result.await()
        world.check(answered)
        assertEquals(listOf<String?>("first_access"), world.sentWith)
    }

    private val signOutAndIn: suspend World.() -> Unit = {
        repository.logout()
        repository.login("next@example.com", "pass123")
    }

    private fun World.assertSecondSessionUntouched() {
        assertEquals("second_access", access)
        assertEquals("second_refresh", refresh)
        assertEquals(0L, repository.accountErasures.value)
        verify(exactly = 0) { device.resetDeviceIdentity() }
    }

    @Test
    fun `a deletion confirmed after another sign-in clears nothing of that session`() =
        late(deletionRoute, { deleteAccount(null) }, signOutAndIn) { result ->
            assertTrue("$result", is503(result))
            assertSecondSessionUntouched()
        }

    /** The control: after a sign-out alone the confirmed deletion still cleans up the device. */
    @Test
    fun `a deletion confirmed after a sign-out alone still clears the device`() =
        late(deletionRoute, { deleteAccount(null) }, { repository.logout() }) { result ->
            assertTrue("$result", result is ApiResult.Success<*>)
            assertEquals(1L, repository.accountErasures.value)
            verify(exactly = 1) { device.resetDeviceIdentity() }
        }

    @Test
    fun `a hold answered after another sign-in is not shown in that session`() =
        late(
            {
                val held = """{"success":true,"pending":true,"code":"change_pending","message":"","stepUp":{"methods":["hold"],"pendingChangeId":"p1","applyAfter":"2026-11-14T12:00:00.000Z"}}"""
                val answer = NetworkModule.json.decodeFromString(serializer<DeleteAccountResponse>(), held)
                coEvery { api.deleteAccount(any(), any()) } coAnswers { reply(Response.success(202, answer)) }
            },
            { requestDeletionHold(null) },
            signOutAndIn,
        ) { result ->
            assertTrue("$result", is503(result))
            assertSecondSessionUntouched()
        }

    private val numberChanged: World.() -> Unit = {
        val answer = RotateConfirmResponse(ok = true, tokens = TokenPair("changed_access", "changed_refresh"))
        coEvery { api.rotateNumberConfirm(any()) } coAnswers { reply(Response.success(answer)) }
    }

    @Test
    fun `a number change confirmed after another sign-in does not replace that session`() =
        late(numberChanged, { rotateNumberConfirm("2".repeat(24)) }, signOutAndIn) { result ->
            assertTrue("$result", result is RotationResult.Ok<*>)
            assertSecondSessionUntouched()
        }

    @Test
    fun `a number change confirmed after a sign-out does not sign in again`() =
        late(numberChanged, { rotateNumberConfirm("2".repeat(24)) }, { repository.logout() }) { _ ->
            assertNull(access)
            assertNull(refresh)
        }

    /** The control: in its own session the change renews it. */
    @Test
    fun `a number change confirmed in its own session stores the new tokens`() =
        late(numberChanged, { rotateNumberConfirm("2".repeat(24)) }, {}) { result ->
            assertTrue("$result", result is RotationResult.Ok<*>)
            assertEquals("changed_access", access)
            assertEquals("changed_refresh", refresh)
        }
}
