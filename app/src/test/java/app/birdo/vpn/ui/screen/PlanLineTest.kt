package app.birdo.vpn.ui.screen

import app.birdo.vpn.billing.StorePurchaseGate
import app.birdo.vpn.data.model.SubscriptionStatus
import app.birdo.vpn.data.model.UserProfile
import app.birdo.vpn.di.NetworkModule
import org.junit.Assert.assertEquals
import org.junit.Test
import java.time.LocalDate

/**
 * MR-3030: the plan card shows a website subscription's dates as the website
 * does. MR-3088, MR-3089: a plan that just ends is not called renewing. Twin of
 * iOS PlanDatesTests.
 */
class PlanLineTest {

    private val today = LocalDate.of(2030, 1, 10)

    /** The end of access, credit included: the one date `/vpn/stats` has. */
    private val endOfAccess = "2030-02-10T12:00:00.000Z"

    private fun stats(
        plan: String = "OPERATIVE",
        status: String = "ACTIVE",
        source: String? = StorePurchaseGate.SOURCE_WEB,
        endsAt: String? = endOfAccess,
    ) = SubscriptionStatus(plan = plan, status = status, source = source, subscriptionEndsAt = endsAt)

    /** What `/auth/me` sends, through the app's own serializer. */
    private fun me(dates: String): UserProfile =
        NetworkModule.json.decodeFromString("""{"id":"u1","email":"user@example.com"$dates}""")

    private val withCredit = me(
        ""","nextBillingDate":"2030-01-31T12:00:00.000Z","cancelAtPeriodEnd":false,"creditDays":10,"accessUntil":"$endOfAccess"""",
    )
    private val noCredit = me(
        ""","nextBillingDate":"2030-02-10T12:00:00.000Z","cancelAtPeriodEnd":false,"creditDays":null,"accessUntil":null""",
    )
    private val setToEnd = me(
        ""","nextBillingDate":"2030-02-10T12:00:00.000Z","cancelAtPeriodEnd":true,"creditDays":null,"accessUntil":null""",
    )

    private val voucher = me(
        ""","nextBillingDate":"2030-02-10T12:00:00.000Z","cancelAtPeriodEnd":false,"renews":false,"creditDays":null,"accessUntil":null""",
    )

    private fun line(stats: SubscriptionStatus?, me: UserProfile?) = planLine(stats, me, today)

    @Test
    fun `a renewing plan with credit shows the charge date and the credit`() {
        assertEquals(PlanLine.Renews("Jan 31, 2030", creditDays = 10), line(stats(), withCredit))
        assertEquals(PlanLine.Renews("Jan 31, 2030", creditDays = 10), line(stats(status = "trialing"), withCredit))
    }

    @Test
    fun `a renewing plan without credit shows the charge date alone`() {
        assertEquals(PlanLine.Renews("Feb 10, 2030"), line(stats(), noCredit))
    }

    @Test
    fun `a plan set to end shows when access ends`() {
        assertEquals(PlanLine.AccessUntil("Feb 10, 2030"), line(stats(), setToEnd))
    }

    @Test
    fun `a plan that neither renews nor is set to end expires`() {
        assertEquals(PlanLine.Expires("Feb 10, 2030"), line(stats(status = "PAST_DUE"), noCredit))
    }

    @Test
    fun `when the charge date has gone, the credit still gives access`() {
        val later = LocalDate.of(2030, 2, 2)
        assertEquals(PlanLine.AccessUntil("Feb 10, 2030"), planLine(stats(), withCredit, later))
        // And with the credit gone as well, no date at all (MR-2260).
        assertEquals(PlanLine.Active, planLine(stats(), withCredit, LocalDate.of(2030, 3, 1)))
    }

    /** An account can have an old website subscription beside its store plan, and `/auth/me` knows only that one. */
    @Test
    fun `a plan from a store never gets the website's dates`() {
        for (source in listOf(StorePurchaseGate.SOURCE_GOOGLE_PLAY, StorePurchaseGate.SOURCE_APP_STORE, null)) {
            val stats = stats(source = source, endsAt = "2030-05-05")
            assertEquals("$source", PlanLine.Renews("May 5, 2030"), line(stats, withCredit))
            assertEquals("$source", PlanLine.Renews("May 5, 2030"), line(stats, setToEnd))
        }
    }

    /** What `/vpn/stats` sends, through the app's own serializer. */
    private fun statsSent(source: String, fields: String): SubscriptionStatus = NetworkModule.json.decodeFromString(
        """{"plan":"OPERATIVE","status":"ACTIVE","subscriptionEndsAt":"$endOfAccess","source":"$source"$fields}""",
    )

    /** MR-3088: auto-renew is off, so nothing is charged at the date. */
    @Test
    fun `a store plan with auto-renew off shows when access ends`() {
        for (source in listOf(StorePurchaseGate.SOURCE_GOOGLE_PLAY, StorePurchaseGate.SOURCE_APP_STORE)) {
            val off = statsSent(source, ""","cancelAtPeriodEnd":true,"renews":false""")
            assertEquals(source, PlanLine.AccessUntil("Feb 10, 2030"), line(off, null))
            // Each of the two fields is enough, and the website's dates change nothing.
            assertEquals(source, PlanLine.AccessUntil("Feb 10, 2030"), line(off.copy(renews = null), withCredit))
            assertEquals(source, PlanLine.AccessUntil("Feb 10, 2030"), line(off.copy(cancelAtPeriodEnd = false), withCredit))
        }
    }

    @Test
    fun `a store plan that renews still says so`() {
        val on = statsSent(StorePurchaseGate.SOURCE_GOOGLE_PLAY, ""","cancelAtPeriodEnd":false,"renews":true""")
        assertEquals(PlanLine.Renews("Feb 10, 2030"), line(on, null))
        // The website's own answer is about another subscription.
        assertEquals(PlanLine.Renews("Feb 10, 2030"), line(on, voucher))
    }

    /** MR-3089: active like any other plan, and nobody is charged when it ends. */
    @Test
    fun `a plan from a voucher shows when access ends`() {
        assertEquals(PlanLine.AccessUntil("Feb 10, 2030"), line(stats(), voucher))
        assertEquals(PlanLine.AccessUntil("Feb 10, 2030"), line(stats(status = "trialing"), voucher))
        // The same when only `/vpn/stats` could be read.
        val sent = statsSent(StorePurchaseGate.SOURCE_WEB, ""","cancelAtPeriodEnd":false,"renews":false""")
        assertEquals(PlanLine.AccessUntil("Feb 10, 2030"), line(sent, null))
    }

    @Test
    fun `a card plan that renews keeps its credit`() {
        val renewing = me(
            ""","nextBillingDate":"2030-01-31T12:00:00.000Z","cancelAtPeriodEnd":false,"renews":true,"creditDays":10,"accessUntil":"$endOfAccess"""",
        )
        assertEquals(PlanLine.Renews("Jan 31, 2030", creditDays = 10), line(stats(), renewing))
    }

    /** The server leaves `renews` out when it could not read it: neither word is known to be true. */
    @Test
    fun `when the server cannot tell, the line names no date`() {
        val unknown = statsSent(StorePurchaseGate.SOURCE_WEB, ""","cancelAtPeriodEnd":false""")
        assertEquals(PlanLine.Active, line(unknown, null))
    }

    @Test
    fun `an older server leaves the line as it was`() {
        val older = me("")
        assertEquals(PlanLine.Renews("Feb 10, 2030"), line(stats(), older))
        assertEquals(PlanLine.Renews("Feb 10, 2030"), line(stats(), null))
        assertEquals(PlanLine.AccessUntil("Feb 10, 2030"), line(stats(status = "CANCELED"), older))
        assertEquals(PlanLine.Active, line(stats(endsAt = null), older))
        assertEquals(PlanLine.Free, line(stats(status = "INACTIVE", endsAt = null), older))
        assertEquals(PlanLine.Free, line(null, null))
    }

    @Test
    fun `the free plan shows no date, whatever the server sends`() {
        assertEquals(PlanLine.Free, line(stats(plan = "RECON"), withCredit))
        assertEquals(PlanLine.Free, line(stats(plan = "recon", source = null), noCredit))
    }
}
