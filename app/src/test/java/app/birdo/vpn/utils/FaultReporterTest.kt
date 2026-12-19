package app.birdo.vpn.utils

import android.util.Log
import io.mockk.every
import io.mockk.mockkStatic
import io.mockk.unmockkStatic
import io.mockk.verify
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.DataInputStream

/**
 * Every failure on the VPN data plane goes through [FaultReporter], so it is
 * the one class that must not be able to send or store any of it.
 *
 * The first test reads the COMPILED class. Java code can only call a class
 * that its constant pool names, so a class that names nothing but the log and
 * the language's own basics can open no connection and write no file, however
 * the source is spelled.
 */
class FaultReporterTest {

    @After
    fun tearDown() = unmockkStatic(Log::class)

    /** The classes that the compiled [type] names (JVM specification, 4.4). */
    private fun classesNamedBy(type: Class<*>): Set<String> {
        val bytes = type.getResourceAsStream("${type.name.substringAfterLast('.')}.class")!!.readBytes()
        return DataInputStream(bytes.inputStream()).use { pool ->
            assertEquals("not a class file", 0xCAFEBABE.toInt(), pool.readInt())
            pool.readInt() // the format's version
            val count = pool.readUnsignedShort()
            val words = arrayOfNulls<String>(count)
            val classes = mutableListOf<Int>()
            var i = 1
            while (i < count) {
                when (val tag = pool.readUnsignedByte()) {
                    1 -> words[i] = pool.readUTF()
                    3, 4, 9, 10, 11, 12, 17, 18 -> pool.readInt()
                    5, 6 -> {
                        pool.readLong()
                        i++ // a long or a double takes two places
                    }
                    7 -> classes += pool.readUnsignedShort()
                    8, 16, 19, 20 -> pool.readUnsignedShort()
                    15 -> {
                        pool.readUnsignedByte()
                        pool.readUnsignedShort()
                    }
                    else -> error("unknown entry $tag in the constant pool")
                }
                i++
            }
            classes.map { words[it]!! }.toSet()
        }
    }

    @Test
    fun `the compiled reporter can reach the log and nothing else`() {
        val allowed = setOf(
            "app/birdo/vpn/utils/FaultReporter",
            "android/util/Log",
            "java/lang/Object",
            "java/lang/String",
            "java/lang/StringBuilder",
            "java/lang/Throwable",
            "kotlin/jvm/internal/Intrinsics",
            // How the compiler joins strings.
            "java/lang/invoke/StringConcatFactory",
            "java/lang/invoke/MethodHandles",
            "java/lang/invoke/MethodHandles\$Lookup",
        )
        val named = classesNamedBy(FaultReporter::class.java)
        assertTrue("the reporter does not even name the log, so this reads the wrong class: $named", "android/util/Log" in named)
        assertEquals(
            "FaultReporter can reach more than the log. It runs on every failure of the VPN data plane: " +
                "no network, no file, no other class of the app.",
            emptySet<String>(),
            named - allowed,
        )
        // The same reading does see a class that works with files.
        assertTrue("java/io/File" in classesNamedBy(CrashReportLeftovers::class.java))
    }

    @Test
    fun `a report and a trail are one log line each`() {
        mockkStatic(Log::class)
        every { Log.e(any(), any(), any()) } returns 0
        every { Log.w(any(), any<String>()) } returns 0
        val boom = IllegalStateException("boom")

        FaultReporter.report(FaultReporter.PATH_CONNECT, "test_code", "engine failed", boom)
        FaultReporter.report(FaultReporter.PATH_KILL_SWITCH, "test_code_bare", "not armed")
        FaultReporter.trail(FaultReporter.PATH_TUNNEL, "step")

        verify(exactly = 1) { Log.e("BirdoFault", "[connect/test_code] engine failed", boom) }
        verify(exactly = 1) { Log.e("BirdoFault", "[kill-switch/test_code_bare] not armed", null) }
        verify(exactly = 1) { Log.w("BirdoFault", "[tunnel] step") }
        verify(exactly = 2) { Log.e(any(), any(), any()) }
        verify(exactly = 1) { Log.w(any(), any<String>()) }
    }
}
