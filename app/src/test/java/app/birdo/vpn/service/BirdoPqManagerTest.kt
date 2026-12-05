package app.birdo.vpn.service

import android.content.Context
import app.birdo.vpn.data.model.ConnectResponse
import app.birdo.vpn.utils.FaultReporter
import io.mockk.Runs
import io.mockk.every
import io.mockk.just
import io.mockk.mockk
import io.mockk.mockkObject
import io.mockk.mockkStatic
import io.mockk.unmockkAll
import io.mockk.verify
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest

/**
 * Pure-JVM unit tests for [BirdoPqManager] (BirdoPQ v1, one keypair per connect:
 * MR-703 / MR-1742). Every pair is held under the public key it uploaded, and
 * [BirdoPqManager.performKeyExchange] and [BirdoPqManager.stop] are given THEIR
 * generation's key.
 *
 * The native lib isn't loaded in the host JVM. The state tests below need
 * nothing else; the key-handling tests stand in a FAKE KEM for
 * [RosenpassNative] whose one property that matters is ML-KEM's: decapsulating
 * with a secret key gives the server's PSK only if the encapsulation key
 * embedded in that secret key (`sk[1536..3104]`) is the public key the server
 * encapsulated to. Anything else derives a different PSK, silently, which is
 * implicit rejection. The real ML-KEM-1024 roundtrip is covered by the Rust
 * `cargo test` suite in `native/rosenpass-jni/`.
 */
class BirdoPqManagerTest {

    private lateinit var filesDir: File
    private lateinit var context: Context
    private var keygens = 0
    private val generated = mutableListOf<RosenpassNative.StaticKeypair>()
    private var purges = 0
    private var clock = 0L

    @Before
    fun setup() {
        BirdoPqManager.stop()
    }

    @After
    fun tearDown() {
        if (::context.isInitialized) {
            BirdoPqManager.discardKeypair(context)
            filesDir.deleteRecursively()
        }
        BirdoPqManager.stop()
        unmockkAll()
    }

    // ── The fake KEM ─────────────────────────────────────────────────────

    /** A keypair laid out like ML-KEM-1024's: the pk is embedded in the sk at 1536. */
    private fun fakeKeypair(): RosenpassNative.StaticKeypair {
        val n = ++keygens
        val pk = ByteArray(RosenpassNative.PUBLIC_KEY_BYTES) { ((it * 7 + n * 31) and 0xff).toByte() }
        val sk = ByteArray(RosenpassNative.SECRET_KEY_BYTES) { ((it * 13 + n) and 0xff).toByte() }
        pk.copyInto(sk, destinationOffset = EK_OFFSET)
        return RosenpassNative.StaticKeypair(pk, sk).also { generated += it }
    }

    private fun sha256(vararg parts: ByteArray): ByteArray =
        MessageDigest.getInstance("SHA-256").run {
            parts.forEach { update(it) }
            digest()
        }

    /** The PSK the server derives for the public key it was sent. */
    private fun serverPsk(pk: ByteArray, ct: ByteArray, nonce: ByteArray) = sha256(pk, ct, nonce)

    /** The PSK the client derives: a function of the ek inside ITS secret key. */
    private fun clientPsk(sk: ByteArray, ct: ByteArray, nonce: ByteArray) =
        sha256(sk.copyOfRange(EK_OFFSET, EK_OFFSET + RosenpassNative.PUBLIC_KEY_BYTES), ct, nonce)

    private fun installFakeKem() {
        filesDir = Files.createTempDirectory("pq-manager").toFile()
        context = mockk()
        every { context.applicationContext } returns context
        every { context.filesDir } returns filesDir

        mockkObject(RosenpassNative)
        every { RosenpassNative.verifyIntegrity(any()) } returns true
        every { RosenpassNative.isLoaded } returns true
        every { RosenpassNative.generateKeypair() } answers { fakeKeypair() }
        // MR-2597: the fake checks the key-confirmation tag as the native
        // side does, before any PSK exists: only the uploaded pair's own
        // derivation reproduces the tag the server computed for its key.
        every { RosenpassNative.deriveSharedPsk(any(), any(), any(), any()) } answers {
            val sk = firstArg<ByteArray>()
            val ct = secondArg<ByteArray>()
            val n = thirdArg<ByteArray>()
            val tag = arg<ByteArray?>(3)
            if (tag != null && !tag.contentEquals(clientTag(sk, ct, n))) {
                RosenpassNative.Derivation.KeyMismatch
            } else {
                RosenpassNative.Derivation.Derived(clientPsk(sk, ct, n))
            }
        }

        // android.util.Base64 is a stub on the JVM (returns null).
        mockkStatic(android.util.Base64::class)
        every { android.util.Base64.encodeToString(any<ByteArray>(), any()) } answers {
            java.util.Base64.getEncoder().encodeToString(firstArg<ByteArray>())
        }
        every { android.util.Base64.decode(any<String>(), any()) } answers {
            java.util.Base64.getDecoder().decode(firstArg<String>())
        }

        // The Keystore does not exist on the JVM; count the purges instead. Every
        // test starts with the once-per-process latch open.
        BirdoPqManager.legacyPurgeFactory = {
            BirdoPqLegacyPurge(File(filesDir, BirdoPqLegacyPurge.DIR_NAME)) { purges++ }
        }
        BirdoPqManager.purgeExecutor = { it.run() }
        clock = 1_000L
        BirdoPqManager.elapsedMs = { clock }
        BirdoPqManager::class.java.getDeclaredField("legacyPurged").apply {
            isAccessible = true
            (get(BirdoPqManager) as java.util.concurrent.atomic.AtomicBoolean).set(false)
        }
    }

    private val ciphertext = ByteArray(RosenpassNative.CIPHERTEXT_BYTES) { (it and 0x7f).toByte() }
    private val nonce = ByteArray(32) { 0x2a }

    private fun b64(bytes: ByteArray) = java.util.Base64.getEncoder().encodeToString(bytes)
    private fun unb64(s: String?) = java.util.Base64.getDecoder().decode(s)

    private fun response() = ConnectResponse(
        success = true,
        quantumEnabled = true,
        rosenpassPublicKey = b64(ciphertext),
        rosenpassEndpoint = b64(nonce),
    )

    /** Upload one connect's key, as `VpnManager` does; returns the Base64 public key. */
    private suspend fun upload(): String = BirdoPqManager.getClientPublicKeyB64(context)!!

    // ── State ────────────────────────────────────────────────────────────

    @Test
    fun `initial state is DISABLED`() {
        assertEquals(BirdoPqManager.Mode.DISABLED, BirdoPqManager.modeFlow.value)
    }

    @Test
    fun `stop is idempotent and leaves DISABLED`() {
        repeat(3) { BirdoPqManager.stop() }
        repeat(3) { BirdoPqManager.stop("no-such-key") }
        assertEquals(BirdoPqManager.Mode.DISABLED, BirdoPqManager.modeFlow.value)
    }

    @Test
    fun `there is no partial PQ mode, only the bilateral one or none`() {
        // A1-039: SERVER_PROVIDED (a TLS-delivered classical PSK) was
        // unreachable and was never post-quantum.
        assertEquals(
            listOf(BirdoPqManager.Mode.DISABLED, BirdoPqManager.Mode.BILATERAL),
            BirdoPqManager.Mode.entries.toList(),
        )
    }

    @Test
    fun `RosenpassNative exposes correct ML-KEM-1024 constants`() {
        assertEquals(1568, RosenpassNative.PUBLIC_KEY_BYTES)
        assertEquals(3168, RosenpassNative.SECRET_KEY_BYTES)
        assertEquals(1568, RosenpassNative.CIPHERTEXT_BYTES)
        assertEquals(32, RosenpassNative.PSK_BYTES)
    }

    // ── One keypair per connect (MR-703 / MR-1742) ───────────────────────

    /** The decapsulation uses exactly the pair whose public key was uploaded (MR-2117). */
    @Test
    fun `the decapsulation uses the uploaded pair`() = runTest {
        installFakeKem()

        val pk = upload()
        val psk = BirdoPqManager.performKeyExchange(context, response(), pk).pskB64

        assertNotNull("a bilateral PSK must be derived", psk)
        assertArrayEquals(
            "the client must derive the PSK the server derived for the UPLOADED key",
            serverPsk(unb64(pk), ciphertext, nonce),
            unb64(psk),
        )
        assertEquals(BirdoPqManager.Mode.BILATERAL, BirdoPqManager.modeFlow.value)
        assertEquals("one keypair for one connect", 1, keygens)
    }

    /** Two connects never share a key: the property this change exists for. */
    @Test
    fun `every connect uploads a different public key`() = runTest {
        installFakeKem()

        val first = upload()
        assertNotNull(BirdoPqManager.performKeyExchange(context, response(), first).pskB64)
        val second = upload()
        val psk = BirdoPqManager.performKeyExchange(context, response(), second).pskB64

        assertNotEquals("a new connect must not reuse the last connect's key", first, second)
        assertEquals("one generation per connect", 2, keygens)
        assertArrayEquals(serverPsk(unb64(second), ciphertext, nonce), unb64(psk))
    }

    /** The secret was consumed by the first decapsulation; a second finds nothing and fails closed. */
    @Test
    fun `a pair decapsulates once`() = runTest {
        installFakeKem()

        val pk = upload()
        assertNotNull(BirdoPqManager.performKeyExchange(context, response(), pk).pskB64)

        assertNull(BirdoPqManager.performKeyExchange(context, response(), pk).pskB64)
        assertEquals(BirdoPqManager.Mode.DISABLED, BirdoPqManager.modeFlow.value)
        assertEquals("no key was minted behind the caller's back", 1, keygens)
    }

    @Test
    fun `a decapsulation with no uploaded key fails closed`() = runTest {
        installFakeKem()
        upload()

        assertNull(BirdoPqManager.performKeyExchange(context, response(), null).pskB64)
        assertEquals(1, keygens)
    }

    /** MR-2123: the handed-off secret key does not outlive the decapsulation. */
    @Test
    fun `the secret key is zeroed once the decapsulation is done`() = runTest {
        installFakeKem()

        val pk = upload()
        val secret = generated.first().secretKey
        assertFalse(secret.all { it == 0.toByte() })

        assertNotNull(BirdoPqManager.performKeyExchange(context, response(), pk).pskB64)
        assertTrue("the uploaded pair's secret key is still in memory", secret.all { it == 0.toByte() })
    }

    /** A decapsulation that fails (a bad ciphertext) still wipes the secret. */
    @Test
    fun `the secret key is zeroed when the decapsulation is refused`() = runTest {
        installFakeKem()

        val pk = upload()
        val secret = generated.first().secretKey

        val bad = response().copy(rosenpassPublicKey = b64(ByteArray(16)))
        assertNull(BirdoPqManager.performKeyExchange(context, bad, pk).pskB64)
        assertTrue(secret.all { it == 0.toByte() })
    }

    // ── STRICT binding: a generation touches only its own pair ───────────

    /**
     * THE review race: the new dial (B) uploads its pair, then the OLD
     * generation's teardown runs stop() with ITS key (A). B's pair must
     * survive and decapsulate.
     */
    @Test
    fun `a stale generation's stop does not wipe the newer pair`() = runTest {
        installFakeKem()

        val old = upload() // the previous generation's pair, never consumed
        val newer = upload() // the new dial, uploaded before the old teardown runs
        val newerSecret = generated.last().secretKey

        BirdoPqManager.stop(old) // the stale teardown, naming ITS key

        assertFalse("the newer pair was wiped by a stale stop()", newerSecret.all { it == 0.toByte() })
        val psk = BirdoPqManager.performKeyExchange(context, response(), newer).pskB64
        assertNotNull(psk)
        assertArrayEquals(serverPsk(unb64(newer), ciphertext, nonce), unb64(psk))
    }

    /** The task's wording: upload A, a stale stop(A_old), then exchange A succeeds. */
    @Test
    fun `upload A, stale stop of another key, then exchange A succeeds`() = runTest {
        installFakeKem()

        val a = upload()
        BirdoPqManager.stop("A_old-not-a-pending-key")

        assertNotNull(BirdoPqManager.performKeyExchange(context, response(), a).pskB64)
    }

    @Test
    fun `stop with a pair's own key wipes that pair`() = runTest {
        installFakeKem()

        val a = upload()
        val secret = generated.first().secretKey

        BirdoPqManager.stop(a)

        assertTrue(secret.all { it == 0.toByte() })
        assertNull(BirdoPqManager.performKeyExchange(context, response(), a).pskB64)
    }

    /**
     * The user disconnects while connecting: the service's teardown of the
     * CURRENT generation names its own key and wipes the pair at once (no
     * grace period), so the decapsulation still to run finds nothing and
     * fails closed.
     */
    @Test
    fun `a disconnect while connecting wipes the pair at once`() = runTest {
        installFakeKem()

        val a = upload()
        val secret = generated.first().secretKey

        BirdoPqManager.stop(a) // the current generation's own teardown, no clock advance

        assertTrue("the connecting generation's secret survived its disconnect", secret.all { it == 0.toByte() })
        assertNull(BirdoPqManager.performKeyExchange(context, response(), a).pskB64)
        assertEquals(BirdoPqManager.Mode.DISABLED, BirdoPqManager.modeFlow.value)
    }

    @Test
    fun `a mismatched key never wipes`() = runTest {
        installFakeKem()

        val a = upload()
        val secret = generated.first().secretKey

        BirdoPqManager.stop("not-the-key")
        BirdoPqManager.stop(null)
        BirdoPqManager.stop()
        BirdoPqManager.discardPending("not-the-key")
        BirdoPqManager.discardPending(null)

        assertFalse(secret.all { it == 0.toByte() })
        assertNotNull(BirdoPqManager.performKeyExchange(context, response(), a).pskB64)
    }

    /** A decapsulation under one generation's key cannot consume another's pair. */
    @Test
    fun `each generation decapsulates with its own pair`() = runTest {
        installFakeKem()

        val a = upload()
        val b = upload()
        val pskB = BirdoPqManager.performKeyExchange(context, response(), b).pskB64
        val pskA = BirdoPqManager.performKeyExchange(context, response(), a).pskB64

        assertArrayEquals(serverPsk(unb64(b), ciphertext, nonce), unb64(pskB))
        assertArrayEquals(serverPsk(unb64(a), ciphertext, nonce), unb64(pskA))
    }

    @Test
    fun `discardPending drops only the named pair`() = runTest {
        installFakeKem()

        val a = upload()
        val b = upload()
        BirdoPqManager.discardPending(a)

        assertNull(BirdoPqManager.performKeyExchange(context, response(), a).pskB64)
        assertNotNull(BirdoPqManager.performKeyExchange(context, response(), b).pskB64)
    }

    // ── The backstops: bounded in count and age ──────────────────────────

    @Test
    fun `no more than four pairs wait, the oldest is wiped first`() = runTest {
        installFakeKem()

        val keys = (1..5).map { upload() }
        assertTrue("the oldest pair's secret is still in memory", generated.first().secretKey.all { it == 0.toByte() })
        assertNull(BirdoPqManager.performKeyExchange(context, response(), keys.first()).pskB64)
        assertNotNull(BirdoPqManager.performKeyExchange(context, response(), keys.last()).pskB64)
    }

    /** The monotonic clock, not the wall clock: an abandoned pair does not wait for ever. */
    @Test
    fun `a pair nobody consumed is wiped by the backstop once it is old`() = runTest {
        installFakeKem()

        val abandoned = upload()
        val secret = generated.first().secretKey
        clock += 10 * 60_000L
        BirdoPqManager.stop("some-other-generation") // any entry point prunes

        assertTrue(secret.all { it == 0.toByte() })
        assertNull(BirdoPqManager.performKeyExchange(context, response(), abandoned).pskB64)
    }

    @Test
    fun `a fresh pair is not touched by the backstop`() = runTest {
        installFakeKem()

        val pk = upload()
        clock += 30_000L
        BirdoPqManager.stop("some-other-generation")

        assertNotNull(BirdoPqManager.performKeyExchange(context, response(), pk).pskB64)
    }

    @Test
    fun `a PQ engine that is not loaded supplies no key`() = runTest {
        installFakeKem()
        every { RosenpassNative.isLoaded } returns false
        assertNull(BirdoPqManager.getClientPublicKeyB64(context))
        verify(exactly = 0) { RosenpassNative.generateKeypair() }
    }

    // ── The legacy item is deleted, not adopted ──────────────────────────

    @Test
    fun `the first connect purges the legacy key once per process`() = runTest {
        installFakeKem()

        upload()
        val afterFirst = purges
        assertEquals("both Keystore keys", BirdoPqLegacyPurge.KEYSTORE_ALIASES.size, afterFirst)
        upload()
        assertEquals("the second connect does not purge again", afterFirst, purges)
    }

    @Test
    fun `a key file an older build left is deleted and never read`() = runTest {
        installFakeKem()
        val dir = File(filesDir, "rosenpass").apply { mkdirs() }
        val planted = File(dir, "static.sk.v2").apply { writeBytes(ByteArray(3200) { 7 }) }
        File(dir, "static.pk").writeBytes(ByteArray(1568) { 7 })

        val uploaded = unb64(upload())

        assertFalse("the legacy secret key is still on disk", planted.exists())
        assertFalse("the legacy directory is gone", dir.exists())
        assertNotEquals("the legacy public key was adopted", 7.toByte(), uploaded[0])
    }

    @Test
    fun `sign-out purges again and drops every pending pair`() = runTest {
        installFakeKem()
        upload()
        upload()
        val inFlight = generated.map { it.secretKey }
        val before = purges
        // A file written after the once-per-process purge (a downgrade).
        File(filesDir, "rosenpass").apply { mkdirs() }.let { File(it, "static.sk.v2").writeBytes(ByteArray(10)) }

        BirdoPqManager.discardKeypair(context)

        assertTrue("sign-out left a connect's secret key in memory", inFlight.all { s -> s.all { it == 0.toByte() } })
        assertTrue("sign-out left a legacy key file", !File(filesDir, "rosenpass/static.sk.v2").exists())
        assertEquals("the Keystore keys are deleted again too", before + BirdoPqLegacyPurge.KEYSTORE_ALIASES.size, purges)
    }


    // ── MR-2597: key confirmation and the 32-byte nonce ──────────────────

    /**
     * The tag the server sends for the key it encapsulated to. In the fake KEM,
     * as in ML-KEM, only the pair whose ek the server used derives the same one.
     */
    private fun serverTag(pk: ByteArray, ct: ByteArray, nonce: ByteArray) = sha256(TAG_DOMAIN, pk, ct, nonce)

    private fun clientTag(sk: ByteArray, ct: ByteArray, nonce: ByteArray) =
        sha256(TAG_DOMAIN, sk.copyOfRange(EK_OFFSET, EK_OFFSET + RosenpassNative.PUBLIC_KEY_BYTES), ct, nonce)

    private fun tagged(tag: String?) = response().copy(pqKeyConfirmTag = tag?.let { JsonPrimitive(it) })

    private fun recordReports() {
        mockkObject(FaultReporter)
        every { FaultReporter.report(any(), any(), any(), any()) } just Runs
    }

    @Test
    fun `a key-confirmation tag that matches connects with the bilateral PSK`() = runTest {
        installFakeKem()
        val pk = upload()
        val tag = serverTag(unb64(pk), ciphertext, nonce)

        val exchange = BirdoPqManager.performKeyExchange(context, tagged(b64(tag)), pk)

        assertTrue(exchange is PqExchange.Derived)
        assertArrayEquals(serverPsk(unb64(pk), ciphertext, nonce), unb64(exchange.pskB64))
        assertEquals(BirdoPqManager.Mode.BILATERAL, BirdoPqManager.modeFlow.value)
        verify(exactly = 1) { RosenpassNative.deriveSharedPsk(any(), any(), any(), match { it.contentEquals(tag) }) }
    }

    /**
     * THE row: the server's tag is for another key than the one this client
     * holds. A hard refusal with no PSK, even with a classical PSK on offer in
     * the same reply, and the specific code is reported.
     */
    @Test
    fun `a tag that does not match is a hard KeyMismatch, with no PSK and no classical fallback`() = runTest {
        installFakeKem()
        recordReports()
        val pk = upload()
        val someoneElse = fakeKeypair().publicKey
        val classical = response().copy(
            presharedKey = "c2VydmVyLXN1cHBsaWVkLWNsYXNzaWNhbC1wc2s=",
            pqKeyConfirmTag = JsonPrimitive(b64(serverTag(someoneElse, ciphertext, nonce))),
        )
        val secret = generated.last { b64(it.publicKey) == pk }.secretKey

        val exchange = BirdoPqManager.performKeyExchange(context, classical, pk)

        assertEquals(PqExchange.KeyMismatch, exchange)
        assertNull("no PSK, and never the server's classical one", exchange.pskB64)
        assertEquals(BirdoPqManager.Mode.DISABLED, BirdoPqManager.modeFlow.value)
        assertTrue("the secret key must be zeroed on a mismatch too", secret.all { it == 0.toByte() })
        verify(exactly = 1) {
            FaultReporter.report(FaultReporter.PATH_QUANTUM, "pq_key_mismatch", any(), any())
        }
        verify(exactly = 0) {
            FaultReporter.report(FaultReporter.PATH_QUANTUM, "pq_abort_no_bilateral_psk", any(), any())
        }
        // The service's verdict for it: terminal, so nothing re-dials it.
        assertTrue(FailureKind.PQ_KEY_MISMATCH.terminal)
    }

    /** An older server sends no tag: the derivation is what it was, with no check. */
    @Test
    fun `no tag is the legacy path, derived without the check`() = runTest {
        installFakeKem()
        val pk = upload()

        val exchange = BirdoPqManager.performKeyExchange(context, response(), pk)

        assertTrue(exchange is PqExchange.Derived)
        assertArrayEquals(serverPsk(unb64(pk), ciphertext, nonce), unb64(exchange.pskB64))
        verify(exactly = 1) { RosenpassNative.deriveSharedPsk(any(), any(), any(), isNull()) }
    }

    /**
     * Review L2 of Desktop #476: JSON `null` is no tag; a value that is not a
     * string is a mismatch, and neither fails the decode of the whole reply
     * (with a typed String field it would, as a server_error).
     */
    @Test
    fun `a null tag is no tag, and a tag that is not a string is a mismatch, not a failed decode`() = runTest {
        installFakeKem()
        fun reply(tag: String) = app.birdo.vpn.di.NetworkModule.json.decodeFromString(
            kotlinx.serialization.serializer<ConnectResponse>(),
            """{"success":true,"quantumEnabled":true,"rosenpassPublicKey":"${b64(ciphertext)}",""" +
                """"rosenpassEndpoint":"${b64(nonce)}","pqKeyConfirmTag":$tag}""",
        )

        val pk = upload()
        assertTrue("null is no tag", BirdoPqManager.performKeyExchange(context, reply("null"), pk) is PqExchange.Derived)

        for (value in listOf("42", "true", "{}", "[]", "{\"tag\":\"x\"}")) {
            val decoded = reply(value)
            assertTrue(BirdoPqWire.confirmTag(decoded.pqKeyConfirmTag) is BirdoPqWire.ConfirmTag.NotATag)
            assertEquals(value, PqExchange.KeyMismatch, BirdoPqManager.performKeyExchange(context, decoded, upload()))
        }
        // A field that is not a tag is refused before anything is decapsulated.
        verify(exactly = 1) { RosenpassNative.deriveSharedPsk(any(), any(), any(), any()) }
    }

    /**
     * The tag is read as Desktop reads it: canonical, padded standard Base64
     * of exactly 32 bytes (44 characters). Anything else present is a
     * mismatch, never the no-tag path.
     */
    @Test
    fun `the tag decoder takes exactly what Desktop takes`() = runTest {
        val bytes = ByteArray(32) { (it * 7 + 3).toByte() }
        val canonical = b64(bytes)
        assertEquals(44, canonical.length)
        val present = BirdoPqWire.confirmTag(JsonPrimitive(canonical))
        assertTrue(present is BirdoPqWire.ConfirmTag.Present)
        assertArrayEquals(bytes, (present as BirdoPqWire.ConfirmTag.Present).bytes)
        assertEquals(BirdoPqWire.ConfirmTag.Absent, BirdoPqWire.confirmTag(null))
        assertEquals(BirdoPqWire.ConfirmTag.Absent, BirdoPqWire.confirmTag(JsonNull))

        // The last character before `=` with a spare bit set: decodes to the
        // same 32 bytes in java.util.Base64, refused by Desktop's STANDARD engine.
        val spare = canonical.substring(0, 42) + ALPHABET[(ALPHABET.indexOf(canonical[42]) or 1)] + "="
        val refused = mapOf(
            "unpadded (43 characters)" to canonical.trimEnd('='),
            "non-zero padding bits" to spare,
            "URL-safe alphabet" to b64(ByteArray(32) { 0xfb.toByte() }).replace('+', '-').replace('/', '_'),
            "a trailing newline" to canonical + "\n",
            "a space inside" to canonical.substring(0, 20) + " " + canonical.substring(21),
            "31 bytes" to b64(ByteArray(31) { 7 }),
            "33 bytes" to b64(ByteArray(33) { 7 }),
            "64 bytes" to b64(ByteArray(64) { 7 }),
            "hex of 32 bytes" to bytes.joinToString("") { "%02x".format(it) },
            "empty" to "",
        )
        for ((what, text) in refused) {
            assertTrue(what, BirdoPqWire.confirmTag(JsonPrimitive(text)) is BirdoPqWire.ConfirmTag.NotATag)
            assertNull(what, BirdoPqWire.decode32(text))
        }
        assertNotEquals("the spare-bit text must really differ", canonical, spare)

        // And through the manager: refused before the native derivation.
        installFakeKem()
        assertEquals(PqExchange.KeyMismatch, BirdoPqManager.performKeyExchange(context, tagged(spare), upload()))
        assertEquals(PqExchange.KeyMismatch, BirdoPqManager.performKeyExchange(context, tagged(""), upload()))
        verify(exactly = 0) { RosenpassNative.deriveSharedPsk(any(), any(), any(), any()) }
    }

    /**
     * MR-2417 review L1: exactly the 32 bytes the server mints. A rewriter
     * that strips the tag and sends "BirdoPQ-v1-KeyConfirm" || N0 (53 bytes)
     * would otherwise make the PSK the tag it read off the honest reply.
     */
    @Test
    fun `the nonce is exactly the 32 bytes the server mints`() = runTest {
        installFakeKem()
        val labelAndNonce = "BirdoPQ-v1-KeyConfirm".toByteArray() + nonce
        assertEquals(53, labelAndNonce.size)
        val wrong = mapOf(
            "31 bytes" to b64(ByteArray(31) { 0x2a }),
            "33 bytes" to b64(ByteArray(33) { 0x2a }),
            "label || nonce (53 bytes)" to b64(labelAndNonce),
            "64 bytes" to b64(ByteArray(64) { 0x2a }),
            "1 byte" to b64(ByteArray(1) { 0x2a }),
            "32 bytes, unpadded" to b64(nonce).trimEnd('='),
            "32 bytes, URL-safe" to b64(ByteArray(32) { 0xfb.toByte() }).replace('+', '-').replace('/', '_'),
        )
        for ((what, text) in wrong) {
            val exchange = BirdoPqManager.performKeyExchange(context, response().copy(rosenpassEndpoint = text), upload())
            assertEquals(what, PqExchange.Failed, exchange)
        }
        verify(exactly = 0) { RosenpassNative.deriveSharedPsk(any(), any(), any(), any()) }
        assertEquals(32, BirdoPqWire.NONCE_BYTES)
        assertTrue(BirdoPqManager.performKeyExchange(context, response(), upload()) is PqExchange.Derived)
    }

    // ── MR-2674 (prep): the no-tag count, for the soak before the floor ──

    /**
     * The floor (refuse a post-quantum reply that carries no key-confirmation
     * tag) is HELD until a live /connect is seen returning the tag and a
     * 14-day soak shows no `pq_key_mismatch`. Until then such a reply connects
     * exactly as before, and is only counted, under the code iOS counts it
     * under too, so the soak has data.
     */
    @Test
    fun `a post-quantum reply with no tag is counted once and still connects as before`() = runTest {
        installFakeKem()
        recordReports()
        val pk = upload()

        val exchange = BirdoPqManager.performKeyExchange(context, response(), pk)

        assertTrue("no tag is still the legacy path, not a refusal", exchange is PqExchange.Derived)
        assertArrayEquals(serverPsk(unb64(pk), ciphertext, nonce), unb64(exchange.pskB64))
        assertEquals(BirdoPqManager.Mode.BILATERAL, BirdoPqManager.modeFlow.value)
        verify(exactly = 1) { RosenpassNative.deriveSharedPsk(any(), any(), any(), isNull()) }
        verify(exactly = 1) {
            FaultReporter.report(FaultReporter.PATH_QUANTUM, "pq_key_confirm_missing", any(), any())
        }
        verify(exactly = 0) { FaultReporter.report(any(), "pq_key_mismatch", any(), any()) }
        verify(exactly = 0) { FaultReporter.report(any(), "pq_abort_no_bilateral_psk", any(), any()) }
    }

    /** JSON `null` is no tag (review L2 of Desktop #476): counted the same, once per reply. */
    @Test
    fun `a null tag is counted as no tag, once per reply`() = runTest {
        installFakeKem()
        recordReports()
        val nullTag = response().copy(pqKeyConfirmTag = JsonNull)

        repeat(2) {
            assertTrue(BirdoPqManager.performKeyExchange(context, nullTag, upload()) is PqExchange.Derived)
        }

        verify(exactly = 2) {
            FaultReporter.report(FaultReporter.PATH_QUANTUM, "pq_key_confirm_missing", any(), any())
        }
    }

    /**
     * Only a reply that reaches the tag and has none is counted: a matching
     * tag is not, and neither is a reply refused before its tag is read
     * (that one is reported under its own refusal, as before).
     */
    @Test
    fun `a reply with a matching tag, or refused before its tag, is not counted`() = runTest {
        installFakeKem()
        recordReports()
        val pk = upload()

        val exchange = BirdoPqManager.performKeyExchange(context, tagged(b64(serverTag(unb64(pk), ciphertext, nonce))), pk)
        val refused = BirdoPqManager.performKeyExchange(
            context,
            response().copy(rosenpassEndpoint = b64(ByteArray(64) { 0x2a })),
            upload(),
        )

        assertTrue(exchange is PqExchange.Derived)
        assertEquals(PqExchange.Failed, refused)
        verify(exactly = 1) { FaultReporter.report(FaultReporter.PATH_QUANTUM, "pq_nonce_out_of_bounds", any(), any()) }
        verify(exactly = 0) { FaultReporter.report(any(), "pq_key_confirm_missing", any(), any()) }
    }

    /** A tag that does not match, or is not a tag, is the hard mismatch it was: never counted as missing. */
    @Test
    fun `a mismatch is still reported as a mismatch and never counted as missing`() = runTest {
        installFakeKem()
        recordReports()
        val pk = upload()
        val forAnotherKey = tagged(b64(serverTag(fakeKeypair().publicKey, ciphertext, nonce)))

        assertEquals(PqExchange.KeyMismatch, BirdoPqManager.performKeyExchange(context, forAnotherKey, pk))
        assertEquals(PqExchange.KeyMismatch, BirdoPqManager.performKeyExchange(context, tagged("not-a-tag"), upload()))

        verify(exactly = 1) { FaultReporter.report(FaultReporter.PATH_QUANTUM, "pq_key_mismatch", any(), any()) }
        verify(exactly = 1) { FaultReporter.report(FaultReporter.PATH_QUANTUM, "pq_key_confirm_not_a_tag", any(), any()) }
        verify(exactly = 0) { FaultReporter.report(any(), "pq_key_confirm_missing", any(), any()) }
    }

    /**
     * What the count puts in the diagnostics (the opt-in crash reports): the
     * code under the quantum path and one fixed sentence, the same for every
     * reply, with no throwable. Nothing from the reply (key, ciphertext,
     * nonce, PSK), no digit, nothing about a server or an account: what the
     * reports add up to is a number per code, and nothing else.
     */
    @Test
    fun `the no-tag count carries its code and a fixed sentence, nothing from the reply`() = runTest {
        installFakeKem()
        recordReports()
        val messages = mutableListOf<String>()
        every {
            FaultReporter.report(FaultReporter.PATH_QUANTUM, "pq_key_confirm_missing", capture(messages), isNull())
        } just Runs
        val seen = mutableListOf<String>()

        for (n in listOf(nonce, ByteArray(32) { 0x11 })) {
            val pk = upload()
            val exchange = BirdoPqManager.performKeyExchange(context, response().copy(rosenpassEndpoint = b64(n)), pk)
            assertTrue(exchange is PqExchange.Derived)
            seen += listOf(pk, b64(n), b64(ciphertext), exchange.pskB64!!)
        }

        assertEquals("one count per reply", 2, messages.size)
        assertEquals("the same sentence for every reply", 1, messages.toSet().size)
        val message = messages.first()
        assertTrue("a sentence, not an empty string", message.length > 20)
        assertFalse("no digit: nothing counted, timed or numbered rides in the text", message.any { it.isDigit() })
        for (value in seen) assertFalse("the reply leaked into the count", value in message)
        verify(exactly = 0) { FaultReporter.report(any(), "pq_key_confirm_missing", any(), isNull(inverse = true)) }
    }

    private companion object {
        /** FIPS 203 ML-KEM-1024: dk = dk_pke (1536) || ek (1568) || H(ek) (32) || z (32). */
        const val EK_OFFSET = 1536

        /** Keeps the fake's tag apart from its PSK, as the HKDF label does. */
        val TAG_DOMAIN = "BirdoPQ-v1-KeyConfirm".toByteArray()

        const val ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    }
}
