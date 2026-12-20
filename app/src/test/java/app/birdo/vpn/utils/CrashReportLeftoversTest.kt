package app.birdo.vpn.utils

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** What the crash reporter of 1.4.41 and earlier left on the device goes, and nothing else does. */
class CrashReportLeftoversTest {

    @get:Rule
    val folder = TemporaryFolder()

    private fun file(path: String): File = File(folder.root, path).apply {
        parentFile!!.mkdirs()
        writeText("x")
    }

    @Test
    fun `unsent reports and the install id are deleted, everything else stays`() {
        file("cache/sentry/abcdef/outbox/queued.envelope")
        file("cache/sentry/abcdef/session.json")
        val installId = file("files/INSTALLATION")
        val stay = listOf("cache/image_cache/tile.png", "cache/sentry-notes.txt", "files/datastore/settings.pb", "files/INSTALLATION.txt")
            .map { file(it) }

        CrashReportLeftovers.delete(cache(), files())

        assertFalse("unsent reports are still there", File(folder.root, "cache/sentry").exists())
        assertFalse("the install id is still there", installId.exists())
        assertEquals("other files went too", emptyList<String>(), stay.filterNot { it.exists() }.map { it.name })
    }

    @Test
    fun `nothing left over means nothing happens`() {
        val stay = file("files/datastore/settings.pb")
        CrashReportLeftovers.delete(cache(), files())
        CrashReportLeftovers.delete(File(folder.root, "no-such-cache"), File(folder.root, "no-such-files"))
        assertTrue(stay.exists())
        assertFalse(File(folder.root, "no-such-cache").exists())
    }

    private fun cache() = File(folder.root, "cache").apply { mkdirs() }
    private fun files() = File(folder.root, "files").apply { mkdirs() }
}
