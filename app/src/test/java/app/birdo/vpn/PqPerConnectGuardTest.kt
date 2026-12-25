package app.birdo.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * MR-703 / MR-1742: BirdoPQ keys are per connect and held in memory only, on
 * Android AND iOS. The Swift half cannot compile into the un-hosted iOS test
 * bundle (it imports BirdoPQNative), and Apple CI runs on dispatch and tags,
 * so this reads the sources on every PR the way ReleaseLogGuardTest does.
 *
 * It does not prove the behaviour (BirdoPqManagerTest does, on Android); it
 * pins that nothing writes a PQ secret key at rest again, and that iOS makes a
 * new pair for every connect request ([IosPairPerConnect]).
 */
class PqPerConnectGuardTest {

    private val repoRoot: File by lazy {
        var dir = File("").absoluteFile
        while (!File(dir, "settings.gradle.kts").isFile) {
            dir = dir.parentFile ?: error("settings.gradle.kts not found")
        }
        dir
    }

    private fun source(path: String): String {
        val f = File(repoRoot, path)
        assertTrue("scan target is missing: $path", f.isFile)
        return f.readText().replace("\r\n", "\n")
    }

    /** The file minus `//` and `*` comment lines, so prose that names a removed API does not trip a guard. */
    private fun code(path: String) =
        source(path).lines().filterNot { it.trimStart().let { l -> l.startsWith("//") || l.startsWith("*") || l.startsWith("/*") } }
            .joinToString("\n")

    @Test
    fun `Android no longer persists a PQ keypair or seals one in the Keystore`() {
        assertFalse(
            "BirdoPqKeyStore.kt is back",
            File(repoRoot, "app/src/main/java/app/birdo/vpn/service/BirdoPqKeyStore.kt").exists(),
        )
        val manager = code("app/src/main/java/app/birdo/vpn/service/BirdoPqManager.kt")
        for (gone in listOf("BirdoPqKeyStore", "store.save(", "AesGcmSealer", "loadOrGenerateKeypair", "storedKeyUsable", "uploadedPublicKey")) {
            assertFalse("BirdoPqManager mentions $gone again", gone in manager)
        }
        assertTrue("a keypair must be generated per getClientPublicKeyB64 call", "RosenpassNative.generateKeypair()" in manager)
        // The one purge entry points the callers use.
        assertTrue("fun discardKeypair(" in manager && "fun purgeLegacyKeypair(" in manager)
        val app = code("app/src/main/java/app/birdo/vpn/BirdoApp.kt")
        assertTrue("the app start must purge the legacy key", "BirdoPqManager.purgeLegacyKeypair(this)" in app)
        val device = code("app/src/main/java/app/birdo/vpn/data/auth/DeviceInfoProvider.kt")
        assertTrue("sign-out must purge", "BirdoPqManager.discardKeypair(context)" in device)
    }

    @Test
    fun `iOS no longer writes the PQ keypair to the Keychain`() {
        val manager = code("iosApp/iosApp/Services/BirdoPQManager.swift")
        for (gone in listOf("setHostData", "writeKeypairToKeychain", "readStoredBlob", "loadOrGenerateKeypair", "StoredPQKeyTriage", "uploadedPublicKey", "hostData(")) {
            assertFalse("BirdoPQManager mentions $gone again", gone in manager)
        }
        assertTrue("generateKeypair()" in manager)
        // The only Keychain call left is the delete of the legacy item.
        val keychainCalls = Regex("""KeychainService\.shared\.(\w+)""").findAll(manager).map { it.groupValues[1] }.toSet()
        assertTrue("only deleteHostData may touch the Keychain, got $keychainCalls", keychainCalls == setOf("deleteHostData"))
        assertFalse(
            "StoredPQKeyTriage.swift is back",
            File(repoRoot, "iosApp/iosApp/Services/StoredPQKeyTriage.swift").exists(),
        )
        // A secret key read from the Keychain by anything else would resurrect it.
        val keychain = code("iosApp/iosApp/Services/KeychainService.swift")
        assertFalse("something else stores .pqKeypair", Regex("""setHostData\([^)]*\.pqKeypair""").containsMatchIn(keychain))
    }

    private val iosManager by lazy { code("iosApp/iosApp/Services/BirdoPQManager.swift") }
    private val iosApi by lazy { code("iosApp/iosApp/Services/APIClient.swift") }

    /**
     * MR-1742: two connects never share a key. Desktop and Android run their
     * code to prove it (`two_connects_give_different_public_keys` in
     * birdo_pq.rs, `every connect uploads a different public key` in
     * BirdoPqManagerTest). BirdoPQManager.swift runs in no test, so its path is
     * read here; the last step, the native generator, is run by
     * `two_calls_give_two_different_pairs` in native/birdo-pq-ios.
     */
    @Test
    fun `iOS makes a new pair for every connect request`() {
        assertEquals(emptyList<String>(), IosPairPerConnect.violations(iosManager, iosApi))
    }

    /** Replace the first [old] in [text], failing if it is not there: a mutant that changes nothing proves nothing. */
    private fun mutate(text: String, old: String, new: String): String {
        assertTrue("mutation anchor missing: $old", old in text)
        return text.replaceFirst(old, new)
    }

    @Test
    fun `a change that lets two connects share a pair is caught`() {
        val make = IosPairPerConnect.MAKE
        val answer = "return kp.pk.base64EncodedString()\n"
        val generator = "private func generateKeypair() -> Keypair? {\n"
        val native = "let rc = birdo_pq_generate_keypair(&pk, pk.count, &sk, sk.count)\n"
        val managers = mapOf(
            "the pair that still waits goes out again" to
                mutate(iosManager, make, "if let held = handOff { return held.pk.base64EncodedString() }\n            $make"),
            "a pair is made only when none waits" to
                mutate(iosManager, make, "guard let kp = handOff ?? generateKeypair() else { return nil }\n"),
            "the key of an earlier pair is the answer" to
                mutate(iosManager, answer, "return earlierKey ?? kp.pk.base64EncodedString()\n"),
            "an earlier pair takes the place of the new one" to
                mutate(iosManager, make, "$make            let kp = earlier ?? kp\n"),
            "the pair that went out is not the one that is kept" to
                mutate(iosManager, "            handOff = kp\n", ""),
            "the generator keeps one pair for the whole run of the app" to
                mutate(iosManager, generator, "$generator        if let onePair { return onePair }\n"),
            "the generator does not ask the native side" to
                mutate(iosManager, native, "let rc = BIRDO_PQ_OK\n"),
            "the generator puts the first public key over the new one" to
                mutate(iosManager, native, "$native        pk = Self.first ?? pk\n"),
        )
        for ((what, manager) in managers) {
            assertTrue("not caught: $what", IosPairPerConnect.violations(manager, iosApi).isNotEmpty())
        }

        val kept = "let pqPk = quantumEnabled ? (keptKey ?? BirdoPQManager.shared.clientPublicKeyBase64()) : nil\n"
        val firstHop = mutate(iosApi, IosPairPerConnect.UPLOAD, kept)
        val at = iosApi.lastIndexOf(IosPairPerConnect.UPLOAD)
        val multiHop = iosApi.replaceRange(at, at + IosPairPerConnect.UPLOAD.length, kept)
        assertTrue("the two requests are one and the same", firstHop != multiHop)
        val apis = mapOf(
            "a connect sends a key it kept" to firstHop,
            "a Multi-Hop connect sends a key it kept" to multiHop,
            "a connect asks for its own key and sends another" to
                mutate(iosApi, IosPairPerConnect.SEND, "pqClientPublicKey: keptKey ?? pqPk,\n"),
            "the key is asked for outside the two requests" to "$iosApi\nlet keptKey = BirdoPQManager.shared.clientPublicKeyBase64()\n",
        )
        for ((what, api) in apis) {
            assertTrue("not caught: $what", IosPairPerConnect.violations(iosManager, api).isNotEmpty())
        }
    }

    /**
     * MR-2374: on iOS a connect that ended early (refused, failed, an
     * unconfirmed route, a rebuild that did not swap) left its pair in the
     * hand-off until the next upload or sign-out. The dial that uploaded a
     * pair now ends it, by its key, so a newer dial's pair is never touched.
     */
    @Test
    fun `iOS wipes a pair when the connect that uploaded it ends early`() {
        val manager = code("iosApp/iosApp/Services/BirdoPQManager.swift")
        val discard = Regex("""func discardHandOff\(publicKey: String\?\) \{(.*?)\n    \}""", RegexOption.DOT_MATCHES_ALL)
            .find(manager)?.groupValues?.get(1)
        assertTrue("BirdoPQManager.discardHandOff(publicKey:) is missing", discard != null)
        assertTrue("it must wipe only the pair uploaded under that key", "base64EncodedString() == publicKey" in discard!!)
        assertTrue("it must wipe the secret, not just drop it", ".sk.wipe()" in discard && "handOff = nil" in discard)
        // The decapsulation takes only the pair its own config's request uploaded (review, INFO).
        assertTrue(
            "tryDecapsulate must take only the pair uploaded under the config's key",
            "guard let kp = handOff, let publicKey, kp.pk.base64EncodedString() == publicKey else { return nil }" in manager,
        )
        assertTrue(
            "VPNManager must hand tryDecapsulate the key the config's request uploaded",
            "publicKey: config.pqUploadedKey" in code("iosApp/iosApp/Services/VPNManager.swift"),
        )

        // The key rides the config, injected after decode like the private key, never from the wire.
        val wire = code("iosApp/iosApp/Services/ConnectWire.swift")
        assertTrue("var pqUploadedKey: String? = nil" in wire)
        val codingKeys = Regex("""enum CodingKeys: String, CodingKey \{(.*?)\}""", RegexOption.DOT_MATCHES_ALL)
            .find(wire)!!.groupValues[1]
        assertFalse("pqUploadedKey must not be decoded from the server's answer", "pqUploadedKey" in codingKeys)

        // Both /connect requests: the pair dies with a request that throws, else the config carries its key.
        val api = code("iosApp/iosApp/Services/APIClient.swift")
        for (fn in listOf("func getConnectConfig(", "func getMultiHopConfig(")) {
            val body = api.substringAfter(fn).substringBefore("\n    }\n")
            assertTrue("$fn: no discard on an early end",
                "defer { if !pairHandedToConfig { BirdoPQManager.shared.discardHandOff(publicKey: pqPk) } }" in body)
            assertTrue("$fn: the config must carry the uploaded key",
                "config.pqUploadedKey = pqPk\n        pairHandedToConfig = true\n        return config" in body)
        }

        // Every dial that fetches a config ends that config's pair, however it ends.
        val vm = code("iosApp/iosApp/ViewModels/VpnViewModel.swift")
        val end = "defer { BirdoPQManager.shared.discardHandOff(publicKey: config.pqUploadedKey) }"
        val fetches = Regex("""api\.get(Connect|MultiHop)Config\(""").findAll(vm).toList()
        assertTrue("found only ${fetches.size} config fetches in VpnViewModel", fetches.size >= 3)
        for (fetch in fetches) {
            // From the fetch to the end of the function it is in (functions close at four spaces).
            val rest = vm.substring(fetch.range.first).substringBefore("\n    }\n")
            assertTrue("the config fetch at offset ${fetch.range.first} never ends its PQ pair", end in rest)
        }
    }
}

/**
 * What the iOS sources must keep so that every /connect request uploads a key
 * of its own (MR-1742), as functions of source text with the comment lines
 * dropped: [PqPerConnectGuardTest] also shows which changes the rules catch.
 * Every function returns what it found wrong.
 *
 * The two short functions that make the pair are compared line by line with
 * the text below. A change there that is right needs the same change here, and
 * a second look at whether two connects can now share a pair.
 */
internal object IosPairPerConnect {

    /** The one way a /connect request gets its key ... */
    const val UPLOAD = "let pqPk = quantumEnabled ? BirdoPQManager.shared.clientPublicKeyBase64() : nil\n"

    /** ... and the one way it sends it. */
    const val SEND = "pqClientPublicKey: pqPk,\n"

    /** The line of clientPublicKeyBase64() that makes the pair. */
    const val MAKE = "guard let kp = generateKeypair() else { return nil }\n"

    /** A new pair at every call, kept for the answer of this request, and only its key goes out. */
    private const val PUBLIC_KEY = """
        return queue.sync { () -> String? in
            purgeLegacyKeypairOnQueue()
            guard let kp = generateKeypair() else { return nil }
            handOff?.sk.wipe()
            handOff = kp
            return kp.pk.base64EncodedString()
        }
    """

    /** One call of the native generator, and only what that call wrote as the answer. */
    private const val GENERATOR = """
        var pk = [UInt8](repeating: 0, count: Int(BIRDO_PQ_PUBLIC_KEY_LEN))
        var sk = [UInt8](repeating: 0, count: Int(BIRDO_PQ_SECRET_KEY_LEN))
        defer { sk.withUnsafeMutableBufferPointer { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        let rc = birdo_pq_generate_keypair(&pk, pk.count, &sk, sk.count)
        if rc != BIRDO_PQ_OK {
            debugLog("BirdoPQ: generate_keypair failed rc=\(rc)")
            return nil
        }
        return (pk: Data(pk), sk: PQSecretKey(copying: sk))
    """

    fun violations(manager: String, api: String): List<String> =
        requestViolations(api) +
            changed(manager, "func clientPublicKeyBase64() -> String? {\n", PUBLIC_KEY) +
            changed(manager, "private func generateKeypair() -> Keypair? {\n", GENERATOR)

    /** Both /connect requests ask for their own key and send that one, and nothing else in APIClient asks for one. */
    private fun requestViolations(api: String): List<String> {
        val out = mutableListOf<String>()
        for (fn in listOf("func getConnectConfig(", "func getMultiHopConfig(")) {
            val request = body(api, fn)
            if (count(request, UPLOAD) != 1) out += "$fn does not ask for a key of its own"
            if (count(request, SEND) != 1) out += "$fn does not send the key it asked for"
        }
        if (count(api, "clientPublicKeyBase64()") != 2) {
            out += "APIClient asks for a key outside its two /connect requests"
        }
        return out
    }

    /** The function that starts with [head] is not, line by line, the [wanted] text. */
    private fun changed(manager: String, head: String, wanted: String): List<String> {
        val found = lines(body(manager, head))
        return if (found == lines(wanted)) emptyList() else listOf("changed: ${head.trim()} is now $found")
    }

    private fun lines(text: String): List<String> = text.lines().map { it.trim() }.filter { it.isNotEmpty() }

    private fun count(text: String, part: String): Int = text.split(part).size - 1

    /** The function that starts with [head], up to the line that closes it at four spaces; empty if it is gone. */
    private fun body(src: String, head: String): String = src.substringAfter(head, "").substringBefore("\n    }\n")
}
