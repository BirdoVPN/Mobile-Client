package app.birdo.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * The app sends no crash or error reports (owner decision, December 2026).
 *
 * Up to 1.4.41 it could send them to Sentry, for users who switched them on.
 * The reporter is out of the code, no build knows an address for it, and the
 * library is out of the build.
 *
 * `FaultReporterTest` holds the other half: the class that the failure paths
 * call cannot reach the network or a file.
 */
class CrashReporterOffTest {

    private val repoRoot: File by lazy {
        var dir = File("").absoluteFile
        while (!File(dir, "settings.gradle.kts").isFile) {
            dir = dir.parentFile
                ?: error("settings.gradle.kts not found above ${File("").absolutePath}")
        }
        dir
    }

    private fun text(path: String): String {
        val file = File(repoRoot, path)
        assertTrue("scan target is missing: $path", file.isFile)
        return file.readText()
    }

    private fun relative(file: File) = file.relativeTo(repoRoot).path.replace('\\', '/')

    private fun filesUnder(vararg roots: String, extensions: Set<String>): List<File> =
        roots.flatMap { root ->
            File(repoRoot, root).walkTopDown().filter { it.isFile && it.extension in extensions }.toList()
        }

    /** Every place a file names one of [words], as "path:line: the line". */
    private fun mentions(files: List<File>, words: Regex): List<String> = files.flatMap { file ->
        file.readLines().mapIndexedNotNull { i, line ->
            if (words.containsMatchIn(line)) "${relative(file)}:${i + 1}: ${line.trim().take(120)}" else null
        }
    }

    @Test
    fun `no shipped source uses the crash reporter's library`() {
        val sources = filesUnder("app/src/main", "shared/src", extensions = setOf("kt", "java"))
        assertTrue("found only ${sources.size} sources, the walk is broken", sources.size >= 50)
        assertEquals(
            "shipped code names the Sentry library again. The app sends no crash reports.",
            emptyList<String>(),
            mentions(sources, Regex("""io\.sentry|\bSentry(Android)?\s*\.""")),
        )
    }

    @Test
    fun `no build knows an address to report to`() {
        val files = filesUnder(
            "app/src/main", "shared/src", ".github", "scripts", "gradle",
            extensions = setOf("kt", "java", "xml", "kts", "toml", "properties", "yml", "yaml", "sh", "py"),
        ) + listOf("app/build.gradle.kts", "shared/build.gradle.kts", "build.gradle.kts", "settings.gradle.kts", "gradle.properties")
            .map { File(repoRoot, it) }
        assertTrue("the release workflow is not among the files", files.any { relative(it) == ".github/workflows/android.yml" })
        assertTrue("the build file is not among the files", files.any { relative(it) == "app/build.gradle.kts" })
        assertEquals(
            "the address of a crash reporter, or the name of its key, is back",
            emptyList<String>(),
            mentions(files, Regex("""sentry\.io|sentry_?dsn""", RegexOption.IGNORE_CASE)),
        )
        val fields = BuildConfig::class.java.declaredFields.map { it.name }
        assertTrue("BuildConfig has no API address, so this reads the wrong class: $fields", "API_BASE_URL" in fields)
        assertEquals(emptyList<String>(), fields.filter { it.contains("sentry", ignoreCase = true) || it.contains("dsn", ignoreCase = true) })
    }

    /**
     * The lock file names every library of every classpath, also the ones that
     * only come along with another one. So a second library that brings the
     * crash reporter back shows here, not only a line in our own build file.
     * `com.abovevacant` is a small library that only the reporter needed.
     */
    @Test
    fun `the library is in no classpath, no build file, no manifest, no shrinker rule and no notice`() {
        val lock = text("app/gradle.lockfile")
        assertTrue("the lock file does not look like one", lock.lines().count { "releaseRuntimeClasspath" in it } >= 100)
        val modules = listOf(repoRoot) + listOf("app", "shared", "baselineprofile").map { File(repoRoot, it) }
        val files = modules.flatMap { module ->
            module.listFiles { f -> f.extension in setOf("kts", "lockfile", "pro", "properties") && f.name != "local.properties" }!!.toList()
        } + filesUnder("app/src", "shared/src", "baselineprofile/src", "gradle", extensions = setOf("xml", "toml", "properties")) +
            File(repoRoot, "app/src/main/assets/third_party_notices.txt")
        val mustBeRead = listOf(
            "app/build.gradle.kts", "app/gradle.lockfile", "app/proguard-rules.pro", "app/src/main/AndroidManifest.xml",
            "app/src/main/assets/third_party_notices.txt", "build.gradle.kts", "settings.gradle.kts", "shared/build.gradle.kts",
            "gradle/verification-metadata.xml",
        )
        assertEquals("files that this test no longer reads", emptyList<String>(), mustBeRead - files.map { relative(it) }.toSet())
        assertEquals(emptyList<String>(), mentions(files, Regex("sentry|abovevacant", RegexOption.IGNORE_CASE)))
    }

    /** The tests run with the libraries of the debug app. Under whatever name it came in, its classes would be there. */
    @Test
    fun `the library cannot be loaded`() {
        fun there(name: String) = runCatching { Class.forName(name, false, javaClass.classLoader) }.isSuccess
        assertTrue("no library class can be loaded, so this proves nothing", there("okhttp3.OkHttpClient"))
        val reporter = listOf("io.sentry.Sentry", "io.sentry.android.core.SentryAndroid", "io.sentry.android.core.SentryInitProvider")
        assertEquals(emptyList<String>(), reporter.filter { there(it) })
    }

    /** The names of the two old settings stay in the code for one reason: to delete what an update finds. */
    @Test
    fun `the stored choice of an earlier version is deleted and never read`() {
        val sources = filesUnder("app/src/main", "shared/src", extensions = setOf("kt", "java"))
        assertEquals(
            listOf(
                "if (!prefs.contains(KEY_CRASH_REPORTS) && !prefs.contains(KEY_CRASH_REPORTS_SINCE)) return",
                "prefs.edit { remove(KEY_CRASH_REPORTS).remove(KEY_CRASH_REPORTS_SINCE) }",
                "private const val KEY_CRASH_REPORTS = \"crash_reports_enabled\"",
                "private const val KEY_CRASH_REPORTS_SINCE = \"crash_reports_enabled_since\"",
            ),
            mentions(sources, Regex("KEY_CRASH_REPORTS|crash_reports_enabled")).map { it.substringAfter(": ") },
        )
    }

    @Test
    fun `what the reporter of an earlier version left is deleted at every start, off the main thread`() {
        val app = text("app/src/main/java/app/birdo/vpn/BirdoApp.kt")
        val onCreate = app.substringAfter("override fun onCreate()", "").substringBefore("private fun resumeSessionAfterProcessDeath()", "")
        val worker = onCreate.substringAfter("Thread({", "").substringBefore("\"birdo-startup\").start()", "")
        assertTrue("no startup worker in onCreate", worker.isNotEmpty())
        assertTrue("the unsent reports stay on the device", worker.contains("CrashReportLeftovers.delete(cacheDir, filesDir)"))
        assertTrue("the stored choice stays on the device", worker.contains("appPreferences.forgetCrashReportChoice()"))
    }
}
