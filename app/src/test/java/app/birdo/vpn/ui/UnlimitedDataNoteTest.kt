package app.birdo.vpn.ui

import androidx.activity.ComponentActivity
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertHeightIsAtLeast
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.unit.dp
import app.birdo.vpn.data.model.SubscriptionStatus
import app.birdo.vpn.testing.KotlinSource
import app.birdo.vpn.testing.StringsXml
import app.birdo.vpn.ui.screen.LimitScreen
import app.birdo.vpn.ui.screen.ProfileScreen
import app.birdo.vpn.ui.screen.SubscriptionScreen
import app.birdo.vpn.ui.screen.planCardDevices
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/**
 * MR-3029: "unlimited data" never stands without what it means (fair use, the
 * device limit, the blocked ports), as on the website. Either the text says it
 * itself, or it is on a short list below and the screen shows the note with it.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UnlimitedDataNoteTest {

    @get:Rule
    val rule = createAndroidComposeRule<ComponentActivity>()

    /** Texts that say it without the note, and why they may. */
    private val shownWithTheNote = mapOf(
        "unlimited_data" to "the title on the Limit tab and the chip on Profile; the note is under it",
        "subscription_unlimited" to "the pill on the Limit tab and the figure on the Subscription screen; " +
            "the note is in the same view",
        "limit_unlimited_body" to "the line under that title on the Limit tab; the note is under it",
    )

    private val claim = Regex("""unlimited|\bno (monthly )?(data )?(cap|limit)\b|as much (data )?as you""", RegexOption.IGNORE_CASE)
    private val note = Regex(
        """fair use; up to %(\d\$)?d devices?; some ports blocked(, see Terms\)| \(see Terms\))""",
        RegexOption.IGNORE_CASE,
    )

    @Test
    fun `every text that says unlimited carries the note or is on the list`() {
        val claims = StringsXml.all().filter { (_, text) -> claim.containsMatchIn(text) }
        assertEquals(shownWithTheNote.keys, claims.filterNot { (_, text) -> note.containsMatchIn(text) }.map { it.first }.toSet())
        // The plan cards and the Limit tab's offer, in both quantities.
        assertEquals(
            setOf("subscription_feature_unlimited_data", "limit_upsell_body"),
            claims.map { it.first }.toSet() - shownWithTheNote.keys,
        )
    }

    private val repoRoot: File by lazy {
        var dir = File("").absoluteFile
        while (!File(dir, "settings.gradle.kts").isFile) dir = dir.parentFile ?: error("settings.gradle.kts not found")
        dir
    }

    /** Every Kotlin and XML file that ships: each source set but the tests, and the shared module's Android part. */
    private fun shippedFiles(): List<File> {
        val sets = File(repoRoot, "app/src").listFiles { f -> f.isDirectory && f.name !in setOf("test", "androidTest") }!!.toList() +
            File(repoRoot, "shared/src/commonMain") + File(repoRoot, "shared/src/androidMain")
        val files = sets.flatMap { set -> set.walkTopDown().filter { it.isFile && it.extension in setOf("kt", "xml") } }
        // A walker that found nothing would pass vacuously.
        assertTrue("found only ${files.size} files", files.size > 100)
        // The tests below skip strings.xml, and StringsXml reads this one: a second would go unread.
        assertEquals(
            listOf("app/src/main/res/values/strings.xml"),
            files.filter { it.name == "strings.xml" }.map { it.relativeTo(repoRoot).invariantSeparatorsPath },
        )
        return files
    }

    /** XML without its comments, resource names and references: what is left is text, in quotes or not. */
    private fun xmlText(file: File): String = file.readText()
        .replace(Regex("""<!--.*?-->""", RegexOption.DOT_MATCHES_ALL), "")
        .replace(Regex("""\bname="[^"]*"|@string/\w+"""), "")

    @Test
    fun `nothing outside strings_xml says unlimited, and no entry in it escapes the scan`() {
        val hits = shippedFiles().filter { it.name != "strings.xml" }.flatMap { file ->
            val texts = if (file.extension == "kt") KotlinSource(file.readText()).literals.map { it.text } else listOf(xmlText(file))
            texts.flatMap { text -> claim.findAll(text).map { "${file.name}: ${it.value}" } }
        }
        assertEquals("move the text to strings.xml, with the note", emptyList<String>(), hits)
        // An array, or an entry the simple pattern in StringsXml does not know, would be missed above.
        assertEquals(
            StringsXml.all().sumOf { (_, text) -> claim.findAll(text).count() },
            claim.findAll(xmlText(File(repoRoot, "app/src/main/res/values/strings.xml"))).count(),
        )
    }

    /** A new use of a listed text needs the note beside it, and a test of that screen below. */
    @Test
    fun `the listed texts are used only on the screens that show the note`() {
        val uses = shippedFiles().filter { it.name != "strings.xml" }.map { file ->
            val code = if (file.extension == "kt") KotlinSource(file.readText()).expressions else file.readText()
            file.name to shownWithTheNote.keys.filter { Regex("""(\bR\.string\.|@string/)$it\b""").containsMatchIn(code) }.toSet()
        }.filter { (_, names) -> names.isNotEmpty() }.toMap()
        assertEquals(
            mapOf(
                "LimitScreen.kt" to shownWithTheNote.keys,
                "ProfileScreen.kt" to setOf("unlimited_data"),
                "SubscriptionScreen.kt" to setOf("subscription_unlimited"),
            ),
            uses,
        )
    }

    private enum class Shown { LIMIT, PROFILE, SUBSCRIPTION }

    private var shown by mutableStateOf(Shown.LIMIT)
    private var subscription by mutableStateOf(SubscriptionStatus())
    private val opened = mutableListOf<String>()

    private fun showScreens() = rule.setContent {
        MaterialTheme {
            when (shown) {
                Shown.LIMIT -> LimitScreen(subscription, onRefresh = {}, onUpgrade = {}, onOpenUrl = { opened += it })
                Shown.PROFILE -> ProfileScreen(
                    user = null,
                    subscription = subscription,
                    isConnected = false,
                    publicIp = null,
                    onSubscription = {},
                    onManageOnWeb = {},
                    onLogout = {},
                    onOpenUrl = { opened += it },
                )
                Shown.SUBSCRIPTION -> SubscriptionScreen(
                    currentSubscription = subscription,
                    onNavigateBack = {},
                    onSelectPlan = { _, _ -> },
                    onManageOnWeb = {},
                    onOpenUrl = { opened += it },
                )
            }
        }
    }

    private fun show(screen: Shown, status: SubscriptionStatus) {
        shown = screen
        subscription = status
        rule.waitForIdle()
    }

    @Test
    fun `every screen shows the note with the account's own device limit and opens the Terms`() {
        showScreens()
        val texts = mapOf(
            1 to "Fair use; up to 1 device; some ports blocked (see Terms)",
            3 to "Fair use; up to 3 devices; some ports blocked (see Terms)",
            5 to "Fair use; up to 5 devices; some ports blocked (see Terms)",
        )
        for (screen in Shown.entries) {
            for ((devices, text) in texts) {
                // 0 is "no cap" from the server: a paid plan, or a reward on the free one.
                show(screen, SubscriptionStatus(plan = "OPERATIVE", status = "ACTIVE", maxConnections = devices, bandwidthLimitGb = 0))
                opened.clear()
                rule.onAllNodesWithText("Fair use;", substring = true).assertCountEquals(1)
                rule.onNodeWithText(text).performScrollTo().assertHeightIsAtLeast(48.dp).performClick()
                assertEquals("$screen, $devices", listOf("https://birdo.app/terms#2-description-of-service"), opened)
            }
        }
    }

    @Test
    fun `an account with a data cap sees no note about unlimited data`() {
        showScreens()
        for (screen in Shown.entries) {
            show(screen, SubscriptionStatus(plan = "RECON", status = "ACTIVE", maxConnections = 1, bandwidthLimitGb = 50))
            rule.onAllNodesWithText("Fair use;", substring = true).assertCountEquals(0)
        }
    }

    @Test
    fun `the offer on the Limit tab and the plan cards say what the plan they sell includes`() {
        showScreens()
        show(Shown.LIMIT, SubscriptionStatus(plan = "RECON", status = "ACTIVE", maxConnections = 1, bandwidthLimitGb = 50))
        rule.onNodeWithText(
            "Free accounts include 50 GB per month. Upgrade to Operative for unlimited data on every server " +
                "(fair use; up to 3 devices; some ports blocked, see Terms).",
        ).performScrollTo()
        rule.onNodeWithText("View plans").performScrollTo()

        show(Shown.SUBSCRIPTION, subscription)
        rule.onNodeWithText("50 GB of data a month").performScrollTo()
        for ((plan, devices) in mapOf("OPERATIVE" to 3, "SOVEREIGN" to 5)) {
            assertEquals(plan, devices, planCardDevices(plan))
            rule.onNodeWithText("$devices device connections").performScrollTo()
            rule.onNodeWithText("Unlimited data (fair use; up to $devices devices; some ports blocked, see Terms)").performScrollTo()
        }
    }

    @Test
    fun `the scan sees the claims this replaced`() {
        for (old in listOf(
            "Unlimited bandwidth",
            "Upgrade for unlimited",
            "Upgrade to Operative for unlimited data on every server.",
            "Your plan has no data cap — use as much as you like.",
        )) {
            assertTrue(old, claim.containsMatchIn(old) && !note.containsMatchIn(old))
        }
    }
}
