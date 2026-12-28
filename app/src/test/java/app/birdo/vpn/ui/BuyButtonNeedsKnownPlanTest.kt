package app.birdo.vpn.ui

import androidx.activity.ComponentActivity
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import app.birdo.vpn.data.model.SubscriptionStatus
import app.birdo.vpn.ui.screen.SubscriptionScreen
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The Google Play build offers a plan only to an account whose plan it knows.
 * While `/vpn/stats` was loading, or had failed, both paid plans had a
 * "Subscribe" button, also for an account that already pays on the website or
 * in the other app store.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BuyButtonNeedsKnownPlanTest {

    @get:Rule
    val rule = createAndroidComposeRule<ComponentActivity>()

    private var subscription by mutableStateOf<SubscriptionStatus?>(null)

    private fun buttons(subscribe: Int, changePlan: Int) {
        rule.waitForIdle()
        // Google Play's offers are there in every state; only the buttons differ.
        rule.onAllNodesWithText("GBP 9.99").assertCountEquals(2)
        rule.onAllNodesWithText("Subscribe").assertCountEquals(subscribe)
        rule.onAllNodesWithText("Change plan").assertCountEquals(changePlan)
    }

    @Test
    fun `an unknown plan gets no buy button, a known one gets the buttons it should have`() {
        rule.setContent {
            MaterialTheme {
                SubscriptionScreen(
                    currentSubscription = subscription,
                    onNavigateBack = {},
                    onSelectPlan = { _, _ -> },
                    onManageOnWeb = {},
                    isPlayBuild = true,
                    playPriceFor = { plan, _ -> "GBP 9.99".takeIf { plan != "RECON" } },
                )
            }
        }
        buttons(subscribe = 0, changePlan = 0)

        subscription = SubscriptionStatus(plan = "RECON", status = "ACTIVE")
        buttons(subscribe = 2, changePlan = 0)

        subscription = SubscriptionStatus(plan = "OPERATIVE", status = "ACTIVE", source = "GOOGLE_PLAY")
        buttons(subscribe = 0, changePlan = 1)
    }
}
