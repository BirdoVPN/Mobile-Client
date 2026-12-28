package app.birdo.vpn.billing

import app.birdo.vpn.data.api.BirdoApi
import app.birdo.vpn.data.auth.TokenManager
import app.birdo.vpn.data.repository.ApiErrorMapper
import app.birdo.vpn.data.repository.BirdoRepository
import app.birdo.vpn.testing.StringsXml
import com.android.billingclient.api.BillingClient
import io.mockk.coEvery
import io.mockk.every
import io.mockk.mockk
import io.mockk.verify
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import retrofit2.Response

/**
 * The server refuses a purchase token while a subscription bought somewhere
 * else still renews (`mintPurchaseIntent` in birdo-web's
 * store-entitlement.writer.ts; the bodies are its answers as
 * GlobalExceptionFilter sends them). The app never opened Google Play then,
 * but it told the user to check the connection.
 */
class PurchaseRefusedByServerTest {

    private val webSubscription = """{"statusCode":409,"message":"You already have a OPERATIVE subscription billed on """ +
        """birdo.app, so buying here as well would charge you twice. To switch, cancel it on birdo.app (Dashboard > """ +
        """Subscription) — you keep it until the end of the period you have paid for — then subscribe here.",""" +
        """"error":"CONFLICT","details":{"code":"WEB_SUBSCRIPTION_ACTIVE","webPlan":"OPERATIVE"}}"""

    private val otherStoreSubscription = """{"statusCode":409,"message":"You already have a SOVEREIGN subscription in """ +
        """another app store, and it is set to renew. Buying here as well would charge you twice. To switch, cancel it in """ +
        """that store's subscription settings first. You keep it until the end of the period you have paid for.",""" +
        """"error":"CONFLICT","details":{"code":"STORE_SUBSCRIPTION_ACTIVE","otherSource":"APPLE_APP_STORE","otherPlan":"SOVEREIGN"}}"""

    /** What the user reads after a tap on Subscribe that the server answers with a 409 and [body]. */
    private fun TestScope.noticeAfter(body: String): String? {
        val api = mockk<BirdoApi> {
            coEvery { mintGooglePurchaseIntent() } returns
                Response.error(409, body.toResponseBody("application/json".toMediaType()))
        }
        val tokens = mockk<TokenManager>(relaxed = true) { every { isLoggedIn() } returns true }
        val client = mockk<BillingClient>(relaxed = true)
        val manager = PlayBillingManager(
            repository = BirdoRepository(api, tokens, mockk(relaxed = true), ApiErrorMapper(StringsXml)),
            tokenManager = tokens,
            strings = StringsXml,
            billingClientFactory = { client },
            dispatcher = StandardTestDispatcher(testScheduler),
            railEnabled = true,
        )
        val offer = PurchasableOffer(BirdoPlayProduct.SOVEREIGN, BirdoBillingPeriod.YEARLY, "GBP 99.00", mockk(), "offer")
        manager.purchase(mockk(), offer) { error("the account is signed in") }
        advanceUntilIdle()
        verify(exactly = 0) { client.launchBillingFlow(any(), any()) }
        assertNull("the button must work again", manager.state.value.purchasingProductId)
        return manager.state.value.notice?.text
    }

    @Test
    fun `a subscription bought somewhere else is named as the reason, and Google Play does not open`() = runTest {
        assertEquals(StringsXml.text("subscription_managed_elsewhere"), noticeAfter(webSubscription))
        assertEquals(StringsXml.text("subscription_managed_elsewhere"), noticeAfter(otherStoreSubscription))
        // Only the code says so: another 409 keeps the general sentence.
        assertEquals(
            StringsXml.text("billing_launch_failed_offline"),
            noticeAfter("""{"statusCode":409,"message":"Conflict","error":"CONFLICT"}"""),
        )
    }
}
