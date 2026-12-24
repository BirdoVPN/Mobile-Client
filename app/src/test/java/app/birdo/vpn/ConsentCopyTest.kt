package app.birdo.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * The consent screens are the pre-use data declaration (Apple 5.4, Play's
 * prominent disclosure) and the point where every in-app account accepts the
 * Terms. Audit 2026-09-29 (P0-1 / B-1 / D-1 / B-3 / B-13) found them telling
 * every new user the VPN ran on "RAM-only volatile infrastructure" with no
 * connection timestamps or IP addresses logged, calling a reversible IP hash
 * "non-reversible", promising iOS crash reports that do not exist, and asking
 * for the privacy policy only.
 *
 * The approved wording is REMEDIATION-DECISIONS §1.5. These pin it on Android
 * (strings.xml) and iOS/macOS (ConsentView.swift). Why a JVM test reads Swift:
 * iOS never builds in PR CI — same reason as IosPurchaseResumeTest.
 */
class ConsentCopyTest {

    private val repoRoot: File by lazy {
        var dir = File("").absoluteFile
        while (!File(dir, "settings.gradle.kts").isFile) {
            dir = dir.parentFile
                ?: error("settings.gradle.kts not found above ${File("").absolutePath}")
        }
        dir
    }

    private fun source(path: String): String {
        val file = File(repoRoot, path)
        assertTrue("scan target is missing: $path — this test would be vacuous", file.isFile)
        return file.readText()
    }

    /** name -> user-visible value, unescaped the way aapt2 would. */
    private val androidStrings: Map<String, String> by lazy {
        val xml = source("app/src/main/res/values/strings.xml")
        Regex("""<string name="([^"]+)"[^>]*>(.*?)</string>""", RegexOption.DOT_MATCHES_ALL)
            .findAll(xml)
            .associate { m ->
                m.groupValues[1] to m.groupValues[2]
                    .replace("\\'", "'")
                    .replace("\\\"", "\"")
                    .replace("&amp;", "&")
            }
            .also { assertTrue("strings.xml parse found only ${it.size} strings", it.size > 100) }
    }

    /** Every string literal on a non-comment line of a Swift file. */
    private fun swiftLiterals(path: String): List<String> =
        source(path).lines()
            .filterNot { it.trimStart().startsWith("//") }
            .flatMap { line -> Regex(""""((?:[^"\\]|\\.)*)"""").findAll(line).map { it.groupValues[1].replace("\\\"", "\"") } }

    private val consentView = "iosApp/iosApp/Views/ConsentView.swift"

    private val noActivityLogs =
        "Our VPN servers don't record the sites you visit, your DNS queries or your traffic. " +
            "While you're connected, our account system keeps a live record of your session " +
            "(server, device, connect time). It is deleted when you disconnect and is left out " +
            "of our nightly backups. For accounts on the free plan we also count data use per billing period."

    private val accountHolds =
        "Your email (or anonymous account number), plan, the devices you add, and, on the free " +
            "plan, your usage totals. Full list: birdo.app/privacy."

    /** MR-3424: the Terms are agreed to; the Privacy Policy informs. */
    private val termsNotice =
        "By tapping \"I Agree & Continue\" you agree to the Terms of Service and acknowledge that " +
            "you have read the Privacy Policy."

    @Test
    fun `android consent items use the approved wording`() {
        assertEquals(noActivityLogs, androidStrings["consent_no_logs_desc"])
        assertEquals(accountHolds, androidStrings["consent_minimal_data_desc"])
    }

    /**
     * The app sends no crash reports since the reporter was removed, so no
     * screen offers or describes them. Nobody is asked to consent again: the
     * statements of the consent screen did not change otherwise.
     */
    @Test
    fun `no Android screen offers or describes crash reports`() {
        val offers = androidStrings.filter { (name, value) ->
            name.contains("crash", ignoreCase = true) || value.contains("crash", ignoreCase = true) ||
                value.contains("sentry", ignoreCase = true) || value.contains("error report", ignoreCase = true)
        }
        assertEquals(emptyMap<String, String>(), offers)
        val prefs = source("app/src/main/java/app/birdo/vpn/data/preferences/AppPreferences.kt")
        assertTrue("the consent version moved: every user would be asked again", prefs.contains("CURRENT_CONSENT_VERSION = 2"))
    }

    @Test
    fun `ios consent items use the approved wording and offer no crash reports`() {
        val literals = swiftLiterals(consentView)
        assertTrue("iOS 'No Activity Logs' text drifted", noActivityLogs in literals)
        assertTrue("iOS 'What Your Account Holds' text drifted", accountHolds in literals)
        assertFalse(
            "the iOS/macOS app has no crash-reporting SDK; its consent screen must not " +
                "describe crash reports",
            literals.any { it.contains("crash", ignoreCase = true) },
        )
    }

    @Test
    fun `both consent screens link the Terms and the Privacy Policy and state the age`() {
        val android = source("app/src/main/java/app/birdo/vpn/ui/screen/ConsentScreen.kt")
        assertTrue(android.contains("https://birdo.app/terms"))
        assertTrue(android.contains("https://birdo.app/privacy"))
        assertEquals("You must be 18 or over to use BirdoVPN.", androidStrings["consent_age_notice"])
        assertEquals(termsNotice, androidStrings["consent_terms_notice"])
        assertEquals(
            "To use BirdoVPN, you must agree to the Terms of Service and acknowledge that you " +
                "have read the Privacy Policy.",
            androidStrings["consent_required_notice"],
        )

        val ios = swiftLiterals(consentView)
        assertTrue(ios.contains("https://birdo.app/terms"))
        assertTrue(ios.contains("https://birdo.app/privacy"))
        assertTrue(ios.contains("You must be 18 or over to use BirdoVPN."))
        assertTrue(termsNotice in ios)
    }

    /** MR-2185: data use is counted for the free plan's limit. Said as on birdo.app/privacy, in the apps and in both stores. */
    @Test
    fun `only the free plan's data use is counted, in both apps and both store texts`() {
        val texts = mapOf(
            "Android" to androidStrings.filterKeys { it.startsWith("consent_") }.values.joinToString(" "),
            "iOS" to swiftLiterals(consentView).joinToString(" "),
            "Google Play" to source("store-assets/listing/en-US/full-description.txt"),
            "F-Droid" to source("fdroid/metadata/app.birdo.vpn.yml").replace(Regex("""\s+"""), " "),
        )
        val sentence = "For accounts on the free plan we also count data use per billing period."
        assertEquals("texts without the sentence", emptySet<String>(), texts.filterValues { sentence !in it }.keys)
        val everybody = texts.filterValues { it.contains("count your data use", ignoreCase = true) }.keys
        assertEquals("texts that say it of every account", emptySet<String>(), everybody)
    }

    @Test
    fun `no consent text asks anybody to accept the Privacy Policy`() {
        val accepts = Regex("""\b(accept|agree to)\b[^.]*Privacy Policy""", RegexOption.IGNORE_CASE)
        assertTrue(accepts.containsMatchIn("you accept the Terms of Service and the Privacy Policy."))
        val android = androidStrings.filterKeys { it.startsWith("consent_") }.values
        val texts = (android + swiftLiterals(consentView))
            .map { it.replace("and acknowledge that you have read the Privacy Policy", "") }
        assertEquals(emptyList<String>(), texts.filter { accepts.containsMatchIn(it) })
        // The iPhone's locations before the tap say what they wait for.
        val locations = swiftLiterals("iosApp/iosApp/Views/ServerListView.swift")
        assertTrue("Locations load after you agree to the Terms of Service" in locations)
        assertTrue("Review the terms and privacy policy" in locations)
        assertFalse(locations.any { it.contains("privacy notice") })
    }

    @Test
    fun `no retired claim survives in any user-visible consent text`() {
        val forbidden = listOf(
            "RAM-only", "RAM only", "volatile", "diskless", "zero-log", "zero log",
            "non-reversible", "No personal data", "IP addresses are logged",
            "connection timestamps", "never included in backups", "not in any backup",
        )
        val android = androidStrings.filterKeys { it.startsWith("consent_") }.values
        val ios = swiftLiterals(consentView)
        val hits = (android + ios).flatMap { text ->
            forbidden.filter { text.contains(it, ignoreCase = true) }.map { "'$it' in: $text" }
        }
        assertEquals(emptyList<String>(), hits)
    }

    @Test
    fun `accepting an older consent screen does not count as accepting this one`() {
        val prefs = source("app/src/main/java/app/birdo/vpn/data/preferences/AppPreferences.kt")
        val version = Regex("""const val CURRENT_CONSENT_VERSION = (\d+)""").find(prefs)
        assertTrue("CURRENT_CONSENT_VERSION is gone", version != null)
        assertTrue(
            "the 2026-09-29 rewrite must be shown again to users who accepted version 1",
            version!!.groupValues[1].toInt() >= 2,
        )
        val graph = source("app/src/main/java/app/birdo/vpn/ui/navigation/BirdoNavGraph.kt")
        assertTrue(graph.contains("mutableStateOf(appPreferences.hasAcceptedCurrentConsent)"))
        assertTrue(graph.contains("appPreferences.acceptedConsentVersion = AppPreferences.CURRENT_CONSENT_VERSION"))
    }
}
