package app.birdo.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * The app sends no crash or error reports (owner decision, December 2026).
 *
 * Up to 1.4.41 it could send them to Sentry, for users who switched them on.
 * The reporter is out of the code, and no build knows an address for it. The
 * library itself is still in the APK until the next pull request, and that is
 * the one exception written down here: one line in the build file, and the three
 * manifest entries that keep it from starting on its own.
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
     * The library brings three ContentProviders, and Android runs them BEFORE
     * Application.onCreate: one starts it, one measures the start, one can load
     * its native half. Once the library is gone, both halves of this test change
     * together: no line in the build file, no line in the manifest.
     */
    @Test
    fun `while the library is in the build, the manifest keeps it from starting on its own`() {
        val inBuild = text("app/build.gradle.kts").lines().map { it.trim() }.filter { "io.sentry" in it }
        assertEquals("the build file names the library in more than its one line: $inBuild", 1, inBuild.size)
        assertTrue(inBuild[0], Regex("""^implementation\("io\.sentry:sentry-android:[\d.]+"\)$""").matches(inBuild[0]))

        val manifest = text("app/src/main/AndroidManifest.xml")
        for (provider in listOf("android.core.SentryInitProvider", "android.core.SentryPerformanceProvider", "ndk.SentryNdkPreloadProvider")) {
            assertTrue(
                "$provider is no longer removed from the merged manifest",
                Regex("""android:name="io\.sentry\.${Regex.escape(provider)}"[^>]*tools:node="remove"""").containsMatchIn(manifest),
            )
        }
        assertEquals(
            "the manifest says more about the library than the three removals",
            3,
            Regex("""android:name="io\.sentry""").findAll(manifest).count(),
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
