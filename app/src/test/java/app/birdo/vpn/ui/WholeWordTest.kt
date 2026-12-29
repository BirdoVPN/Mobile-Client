package app.birdo.vpn.ui

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.birdo.vpn.data.model.SubscriptionStatus
import app.birdo.vpn.ui.screen.LimitScreen
import app.birdo.vpn.ui.screen.ProfileScreen
import app.birdo.vpn.ui.screen.SubscriptionScreen
import app.birdo.vpn.ui.theme.BirdoTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * MR-3121: on the three plan screens no line ends inside a word, and no two
 * texts stand so close that they read as one ("Unlimit" "um"), up to a font
 * size of 200 % on a screen of 320 dp.
 *
 * NATIVE graphics: the legacy mode has no real text widths. SDK 34:
 * Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w320dp-h640dp-xhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class WholeWordTest {

    @get:Rule
    val rule = createAndroidComposeRule<ComponentActivity>()

    private var fontScale by mutableStateOf(1f)
    private var subscription by mutableStateOf(SubscriptionStatus())

    private val accounts = listOf("RECON", "OPERATIVE", "SOVEREIGN").flatMap { plan ->
        val limitGb = if (plan == "RECON") 50L else 0L
        listOf("ACTIVE", "CANCELED").map { status ->
            SubscriptionStatus(plan = plan, status = status, maxConnections = 3, bandwidthLimitGb = limitGb)
        }
    }

    /** One text on the screen: its words, its line ends, and where its lines start and end in pixels. */
    private class Shown(node: SemanticsNode, layout: TextLayoutResult) {
        val text = layout.layoutInput.text.text
        private val lines = 0 until layout.lineCount
        val start = node.positionInRoot.x + lines.minOf { layout.getLineLeft(it) }
        val end = node.positionInRoot.x + lines.maxOf { layout.getLineRight(it) }
        val top = node.positionInRoot.y
        val bottom = top + layout.size.height

        /** The text with its line ends, if one of them stands inside a word; else null. */
        val broken: String? = run {
            val ends = lines.map { layout.getLineEnd(it) }.filter { it in 1 until text.length }
            if (ends.none { text[it - 1].isLetterOrDigit() && text[it].isLetterOrDigit() }) return@run null
            lines.joinToString("|") { text.substring(layout.getLineStart(it), layout.getLineEnd(it)) }
        }
    }

    private fun texts(): List<Shown> {
        rule.waitForIdle()
        return rule.onAllNodes(SemanticsMatcher.keyIsDefined(SemanticsActions.GetTextLayoutResult), useUnmergedTree = true)
            .fetchSemanticsNodes().mapNotNull { node ->
                val found = mutableListOf<TextLayoutResult>()
                rule.runOnUiThread { node.config.getOrNull(SemanticsActions.GetTextLayoutResult)?.action?.invoke(found) }
                found.singleOrNull()?.takeIf { it.layoutInput.text.isNotBlank() }?.let { Shown(node, it) }
            }
    }

    /** Broken words, and pairs of texts side by side with less than 4 dp between them. */
    private fun faults(): Set<String> {
        val texts = texts()
        val least = 4 * rule.density.density
        val touching = texts.flatMap { a ->
            texts.filter { b -> b !== a && a.start <= b.start && a.top < b.bottom && b.top < a.bottom && b.start - a.end < least - 0.5f }
                .map { b -> "${a.text} + ${b.text}" }
        }
        return texts.mapNotNull { it.broken }.toSet() + touching
    }

    private fun setContent(content: @Composable () -> Unit) = rule.setContent {
        val density = LocalDensity.current.density
        CompositionLocalProvider(LocalDensity provides Density(density, fontScale)) { BirdoTheme { content() } }
    }

    /** The faults for every account and font size, each with where it was seen first. */
    private fun faultsOf(content: @Composable () -> Unit): Map<String, String> {
        setContent(content)
        val seen = mutableMapOf<String, String>()
        for (account in accounts) {
            for (scale in listOf(1f, 1.3f, 2f)) {
                subscription = account
                fontScale = scale
                val words = texts().size
                assertTrue("only $words texts on the screen", words >= 5)
                faults().forEach { seen.putIfAbsent(it, "${account.plan} ${account.status} at $scale") }
            }
        }
        return seen
    }

    @Test
    fun `the Limit tab breaks no word and keeps its texts apart`() {
        assertEquals(
            emptyMap<String, String>(),
            faultsOf { LimitScreen(subscription, onRefresh = {}, onUpgrade = {}, onOpenUrl = {}) },
        )
    }

    @Test
    fun `the Profile tab breaks no word and keeps its texts apart`() {
        assertEquals(
            emptyMap<String, String>(),
            faultsOf {
                ProfileScreen(
                    user = null,
                    subscription = subscription,
                    isConnected = false,
                    publicIp = null,
                    onSubscription = {},
                    onManageOnWeb = {},
                    onLogout = {},
                    onOpenUrl = {},
                )
            },
        )
    }

    @Test
    fun `the Subscription screen breaks no word and keeps its texts apart`() {
        assertEquals(
            emptyMap<String, String>(),
            faultsOf {
                SubscriptionScreen(
                    currentSubscription = subscription,
                    onNavigateBack = {},
                    onSelectPlan = { _, _ -> },
                    onManageOnWeb = {},
                    onOpenUrl = {},
                )
            },
        )
    }

    /** At the normal font size the second form is not used: the pill and the three figures stand beside each other. */
    @Test
    fun `at the normal font size everything stands on one line as before`() {
        setContent { LimitScreen(subscription, onRefresh = {}, onUpgrade = {}, onOpenUrl = {}) }
        fun shown(text: String) = texts().single { it.text == text }
        fun onOneLine(vararg words: String) = words.map { shown(it) }.zipWithNext().forEach { (a, b) ->
            assertTrue("${a.text} and ${b.text}", a.end < b.start && a.top < b.bottom && b.top < a.bottom)
        }
        subscription = accounts.first { it.plan == "SOVEREIGN" }
        onOneLine("Sovereign plan", "Unlimited")
        subscription = accounts.first { it.plan == "RECON" }
        onOneLine("USED", "LEFT", "RESETS")
    }

    /** The check itself: it finds a broken word and two texts that touch, and lets a text wrap between words. */
    @Test
    fun `the check finds what it looks for`() {
        setContent {
            Column {
                Text("Subscription", Modifier.width(40.dp), fontSize = 16.sp)
                Text("Active until the end of the month", Modifier.width(90.dp), fontSize = 16.sp)
                Row(horizontalArrangement = Arrangement.spacedBy(1.dp)) {
                    Text("left", fontSize = 16.sp)
                    Text("right", fontSize = 16.sp)
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("far", fontSize = 16.sp)
                    Text("apart", fontSize = 16.sp)
                }
            }
        }
        val faults = faults()
        assertEquals("$faults", 2, faults.size)
        assertTrue("$faults", "left + right" in faults)
        assertEquals("$faults", "Subscription", faults.single { it != "left + right" }.replace("|", ""))
        assertTrue("wraps between words", texts().single { it.text.startsWith("Active") }.let { it.broken == null && it.bottom - it.top > 30 })
    }
}
