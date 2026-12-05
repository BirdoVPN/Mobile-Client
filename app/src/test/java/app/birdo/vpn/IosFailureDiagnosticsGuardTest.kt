package app.birdo.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * MR-2287 (A-M37): iOS had no failure diagnostics, and `BirdoPQManager`
 * swallowed the reason a post-quantum connect failed (every cause returned
 * the nil a classical session returns; the reason reached only a Debug log).
 *
 * The decisions themselves are pinned on the Apple side (PQFailureTests,
 * FailureCountsTests). What those cannot see is the wiring, because
 * BirdoPQManager, VPNManager and VpnViewModel do not compile into the
 * un-hosted iOS test bundle, so this reads them, as the other Ios*GuardTests
 * do. It also pins the privacy claim of the change, as the owner decided it
 * on 2026-11-19: the counts are switched only by the Settings toggle, read
 * only by Settings' Copy Diagnostics (to the clipboard, clearing them), and
 * never sent anywhere.
 *
 * The rules live in [FailureDiagnosticsRules] as pure functions of source
 * text, so the second half of this class can prove each one CATCHES the
 * bypass it exists for (review of #644, L1/L4): every mutant below passed the
 * first version of this guard.
 */
class IosFailureDiagnosticsGuardTest {

    private val repoRoot: File by lazy {
        var dir = File("").absoluteFile
        while (!File(dir, "settings.gradle.kts").isFile) {
            dir = dir.parentFile
                ?: error("settings.gradle.kts not found above ${File("").absolutePath}")
        }
        dir
    }

    /** Line endings normalised: BirdoPQManager.swift and VPNManager.swift are stored CRLF. */
    private fun source(path: String): String {
        val file = File(repoRoot, path)
        assertTrue("scan target is missing: $path — this test would be vacuous", file.isFile)
        return file.readText().replace("\r\n", "\n")
    }

    private val ios = "iosApp/iosApp"
    private val storePath = "$ios/Services/FailureCounts.swift"
    private val store by lazy { source(storePath) }
    private val manager by lazy { source("$ios/Services/VPNManager.swift") }

    /**
     * Every Swift file under iosApp/ (the app, the PacketTunnel extension, the
     * UI tests and the vendored WireGuardKit) except the unit tests, which
     * build their own stores on throwaway suites. Paths repo-relative.
     */
    private val appSources: Map<String, String> by lazy {
        val root = File(repoRoot, "iosApp")
        root.walkTopDown()
            .filter { it.isFile && it.extension == "swift" }
            .map { it.relativeTo(repoRoot).invariantSeparatorsPath }
            .filterNot { it.startsWith("iosApp/BirdoVPNTests/") || "/build/" in it || "/.build/" in it }
            .associateWith { source(it) }
            .also { assertTrue("the iosApp walk found only ${it.size} files", it.size >= 100) }
    }

    @Test
    fun `BirdoPQManager throws the reason instead of returning nil`() {
        val pq = source("$ios/Services/BirdoPQManager.swift")
        val decap = pq.substringAfter("func tryDecapsulate(").substringBefore("\n    }\n")
        assertTrue("tryDecapsulate must throw", ") throws -> String? {" in decap)
        assertTrue("the checks must go through PQDecapsulationPlan", "try PQDecapsulationPlan.make(" in decap)
        assertTrue("a native derivation failure must throw its reason", "throw PQFailure.deriveFailed" in decap)
        assertTrue("a derive plan with no pair must throw, not return the classical nil", "throw PQFailure.keypairUnavailable" in decap)
        assertEquals(
            "tryDecapsulate may return nil in exactly two places: the hand-off match and the classical plan",
            2,
            Regex("""return nil""").findAll(decap).count(),
        )
        assertFalse(
            "a failure path logs and returns nil again — the reason would be lost in Release",
            Regex("""debugLog\([^\n]*\)\s*\n\s*return nil""").containsMatchIn(decap),
        )
    }

    /**
     * MR-2597: the key-confirmation tag reaches the native derivation, and a
     * mismatch is its own hard refusal. The native compare itself is pinned
     * by birdo-pq-ios's cargo tests; the plan's reading of the tag by
     * PQFailureTests. This pins the wiring between them, which neither sees.
     */
    @Test
    fun `iOS hands the tag to the native derivation and refuses a mismatch as keyMismatch`() {
        val pq = source("$ios/Services/BirdoPQManager.swift")
        val decap = pq.substringAfter("func tryDecapsulate(").substringBefore("\n    }\n")
        assertTrue("tryDecapsulate must take the config's tag", "pqKeyConfirmTag: PQKeyConfirmTagField," in decap)
        assertTrue("the plan must read the tag", "confirmTag: pqKeyConfirmTag," in decap)
        assertTrue("the plan's tag must reach the native call", "guard case let .derive(ct, nonce, confirmTag) = plan" in decap)
        assertTrue("the C call must carry the tag", "tagPtr,\n                            tagCount," in decap)
        val mismatch = decap.indexOf("if rc == BIRDO_PQ_ERR_KEY_MISMATCH {")
        assertTrue("a mismatch status must be told apart", mismatch >= 0)
        assertTrue("and thrown as keyMismatch", "throw PQFailure.keyMismatch" in decap.substring(mismatch))
        assertTrue("before the generic failure", mismatch < decap.indexOf("if rc != BIRDO_PQ_OK {"))
        assertTrue(
            "VPNManager must hand tryDecapsulate the config's tag",
            "pqKeyConfirmTag: config.pqKeyConfirmTag," in manager,
        )
        // The thrown reason is a quantum failure, raised BEFORE the classical
        // presharedKey is read: never a fallback to it.
        val resolve = manager.substringAfter("private func resolveEffectivePsk(").substringBefore("\n    }\n")
        val thrown = resolve.indexOf("throw VPNManagerError.quantumHandshakeFailed(error as? PQFailure ?? .deriveFailed)")
        assertTrue(thrown >= 0)
        assertTrue("the classical PSK must come after the PQ refusal", thrown < resolve.indexOf("if let serverPsk = config.presharedKey"))
        assertTrue("the counts keep the code", "case pqKeyMismatch = \"pq_key_mismatch\"" in store)
        val header = source("native/birdo-pq-ios/include/birdo_pq_ios.h")
        assertTrue("#define BIRDO_PQ_ERR_KEY_MISMATCH   -6" in header)
        assertTrue("const uint8_t* confirm_tag, size_t confirm_tag_len," in header)
    }

    /**
     * MR-2674 (prep for the key-confirm floor, which is HELD): a post-quantum
     * answer with no key-confirmation tag is counted, and ONLY counted. The
     * decision (`DialFailure(plan:)`) is pinned by PQFailureTests and
     * FailureCountsTests; this pins the wiring they cannot see: the count is
     * taken once the plan says derive and the pair is in hand, before the
     * native call, and the block does nothing but count, so the answer is
     * derived unchecked exactly as before. Android counts the same answer
     * under the same code (BirdoPqManagerTest).
     */
    @Test
    fun `iOS counts a post-quantum answer with no key-confirmation tag, and only counts it`() {
        val pq = source("$ios/Services/BirdoPQManager.swift")
        val decap = pq.substringAfter("func tryDecapsulate(").substringBefore("\n    }\n")
        val count = "        if let noTag = DialFailure(plan: plan) {\n" +
            "            FailureCounts.shared.record(noTag)\n" +
            "        }\n"
        val counted = decap.indexOf(count)
        assertTrue("tryDecapsulate does not count an answer with no tag", counted >= 0)
        assertEquals("counted more than once per answer", 1, Regex(Regex.escape(count)).findAll(decap).count())
        val inHand = decap.indexOf("guard let kp = handedOff else {")
        assertTrue("after the plan said derive and the pair is in hand", inHand in 0 until counted)
        assertTrue("before the native derivation", counted < decap.indexOf("birdo_pq_derive_psk("))
        assertTrue("the counts keep the code", "case pqKeyConfirmMissing = \"pq_key_confirm_missing\"" in store)
        val android = source("app/src/main/java/app/birdo/vpn/service/BirdoPqManager.kt")
        assertTrue("Android counts it under the same code", "\"pq_key_confirm_missing\"" in android)
    }

    /**
     * MR-2597 review L1: iOS says the same sentence as Android
     * (SessionCopy.PQ_KEY_MISMATCH) and Desktop for a key mismatch, with the
     * code, and never the "turn off Quantum Protection" of the other PQ
     * failures. The sentence lives in PQFailure.swift (pinned by
     * PQFailureTests too); this pins that VPNManager shows it.
     */
    @Test
    fun `a key mismatch shows Desktop's sentence on iOS, the same as Android`() {
        val failure = source("$ios/Services/PQFailure.swift")
        val block = failure.substringAfter("static let keyMismatchCopy =").substringBefore("\n}")
        val swiftCopy = Regex("\"((?:[^\"\\\\]|\\\\.)*)\"").findAll(block).joinToString("") { it.groupValues[1] }
        assertEquals(app.birdo.vpn.service.SessionCopy.PQ_KEY_MISMATCH, swiftCopy)
        val mismatchCase = manager.substringAfter("case .quantumHandshakeFailed(.keyMismatch):")
            .substringBefore("case .quantumHandshakeFailed(let reason):")
        assertTrue(
            "VPNManager must show PQFailure.keyMismatchCopy with the code for a key mismatch",
            "return PQFailure.keyMismatchCopy + \" (\\(PQFailure.keyMismatch.code))\"" in mismatchCase,
        )
        assertTrue(
            "the key-mismatch case must come before the generic one",
            manager.indexOf("case .quantumHandshakeFailed(.keyMismatch):") <
                manager.indexOf("case .quantumHandshakeFailed(let reason):"),
        )
    }

    @Test
    fun `every quantum failure carries its reason to the message`() {
        val bare = Regex("""quantumHandshakeFailed\b(?!\()""").findAll(manager).count()
        assertEquals("VPNManager throws or declares quantumHandshakeFailed without a reason", 0, bare)
        assertTrue("case quantumHandshakeFailed(PQFailure)" in manager)
        assertTrue(
            "the message must show the reason's code",
            "\"Quantum-protected handshake failed (\\(reason.code))." in manager,
        )
    }

    /** L4: the block this PR rewrote still fails closed, both ways out. */
    @Test
    fun `resolveEffectivePsk fails closed before any classical key is read`() {
        assertEquals(emptyList<String>(), FailureDiagnosticsRules.pskViolations(manager))
    }

    @Test
    fun `every failed dial and the never-handshook verdict reach the counts`() {
        val vm = source("$ios/ViewModels/VpnViewModel.swift")
        val refusalNotes = Regex(Regex.escape("noteRefusal(after: error)")).findAll(vm).toList()
        assertTrue("found only ${refusalNotes.size} dial catch blocks", refusalNotes.size >= 3)
        for (note in refusalNotes) {
            val rest = vm.substring(note.range.last + 1).substringBefore("self.error = error.localizedDescription")
            assertTrue(
                "the catch at offset ${note.range.first} records the refusal but not the dial failure",
                "noteDialFailure(after: error)" in rest,
            )
        }
        assertTrue("the rebuild's swap failure is not counted", "noteDialFailure(after: swapError)" in vm)

        // Up to the automatic retry, whatever it is called (#645 renamed it).
        val verdict = vm.substringAfter("case .tearDownFailOpen:")
        assertTrue("no automatic retry in .tearDownFailOpen — this check would be vacuous", "if retryOn" in verdict)
        assertTrue(
            "a tunnel that never handshook is not counted (before the automatic retry)",
            "FailureCounts.shared.record(.tunnelNeverHandshook)" in verdict.substringBefore("if retryOn"),
        )
    }

    /**
     * Owner decisions 2026-11-19 (MR-2287): a Settings toggle, off by default;
     * the counts stay on the device; Copy Diagnostics is the one reader; no
     * send path of any kind. Whoever changes that updates this test, the
     * Settings copy, /privacy and the App Store privacy answers together.
     */
    @Test
    fun `the store is off by default and has no way out of the device`() {
        assertEquals(emptyList<String>(), FailureDiagnosticsRules.storeViolations(store))
    }

    @Test
    fun `only the Settings toggle switches the counts and only Copy Diagnostics reads them`() {
        assertTrue("the store itself was not found by the walk", storePath in appSources)
        assertTrue("the walk misses the PacketTunnel extension", appSources.keys.any { it.startsWith("iosApp/PacketTunnel/") })
        assertEquals(emptyList<String>(), FailureDiagnosticsRules.appViolations(appSources - storePath))
        // Recording: one helper, the never-handshook verdict and (MR-2674) the
        // no-tag count in BirdoPQManager. Reading: Copy Diagnostics only.
        val others = (appSources - storePath).values
        assertEquals("FailureCounts.shared.record( call sites", 3, others.sumOf { Regex("""FailureCounts\.shared\.record\(""").findAll(it).count() })
        assertEquals("FailureCounts.shared.takeReport() call sites", 1, others.sumOf { Regex("""FailureCounts\.shared\.takeReport\(\)""").findAll(it).count() })
    }

    // ── The rules catch what they exist for (mutants of the real files) ──────

    /** Replace [old] in [text], failing if it is not there: a mutant that changes nothing proves nothing. */
    private fun mutate(text: String, old: String, new: String): String {
        assertTrue("mutation anchor missing: $old", old in text)
        return text.replace(old, new)
    }

    @Test
    fun `a store that opts itself in is caught`() {
        val selfEnabling = mutate(
            store,
            "static let shared = FailureCounts(defaults: .standard)",
            "static let shared: FailureCounts = { let f = FailureCounts(defaults: .standard); f.setEnabled(true); return f }()",
        )
        assertTrue(FailureDiagnosticsRules.storeViolations(selfEnabling).isNotEmpty())
        val defaultOn = mutate(store, "return defaults.bool(forKey: Self.enabledKey)", "return defaults.object(forKey: Self.enabledKey) as? Bool ?? true")
        assertTrue(FailureDiagnosticsRules.storeViolations(defaultOn).isNotEmpty())
        val registered = mutate(store, "init(defaults: UserDefaults,", "init(defaults: UserDefaults = { UserDefaults.standard.register(defaults: [\"failure_counts_enabled\": true]); return .standard }(),")
        assertTrue(FailureDiagnosticsRules.storeViolations(registered).isNotEmpty())
        val secondSet = mutate(store, "    func record(_ failure: DialFailure) {\n", "    func record(_ failure: DialFailure) {\n        defaults.set(true, forKey: Self.enabledKey)\n")
        assertTrue(FailureDiagnosticsRules.storeViolations(secondSet).isNotEmpty())
    }

    @Test
    fun `a store that sends is caught`() {
        for (call in listOf(
            "URLSession.shared.dataTask(with: URL(string: \"https://example.invalid\")!).resume()",
            "_ = NWConnection(host: \"example.invalid\", port: 443, using: .tls)",
            "_ = socket(AF_INET, SOCK_STREAM, 0)",
            "APIClient.shared.send(held)",
        )) {
            val sending = mutate(store, "        let held = heldCounts()\n", "        let held = heldCounts()\n        $call\n")
            assertTrue("not caught: $call", FailureDiagnosticsRules.storeViolations(sending).isNotEmpty())
        }
        val network = mutate(store, "import Foundation\n", "import Foundation\nimport Network\n")
        assertTrue(FailureDiagnosticsRules.storeViolations(network).isNotEmpty())
    }

    @Test
    fun `an app file that reads, enables or sends the counts is caught`() {
        val api = source("$ios/Services/APIClient.swift")
        val mutants = listOf(
            // M1 of the review: a sender reading `.counts` and posting it.
            "let held = FailureCounts.shared.counts\n        _ = URLSession.shared",
            "let fc = FailureCounts.shared\n        _ = fc.counts",
            "FailureCounts.shared.setEnabled(true)",
            "_ = FailureCounts.shared.takeReport()",
            "_ = FailureCounts(defaults: .standard).takeReport()",
            "UserDefaults.standard.register(defaults: [\"failure_counts_enabled\": true])",
            "_ = UserDefaults.standard.dictionary(forKey: FailureCounts.countsKey)",
        )
        for (line in mutants) {
            val text = mutate(api, "import Foundation\n", "import Foundation\nfunc leak() {\n        $line\n}\n")
            assertTrue("not caught: $line", FailureDiagnosticsRules.appViolations(mapOf("$ios/Services/APIClient.swift" to text)).isNotEmpty())
        }
        // The extension is in scope too (a store moved to the app group would be readable there).
        val tunnel = "iosApp/PacketTunnel/PacketTunnelProvider.swift"
        val inTunnel = mutate(source(tunnel), "import NetworkExtension\n", "import NetworkExtension\nlet leaked = UserDefaults(suiteName: \"group.app.birdo.vpn\")?.dictionary(forKey: \"failure_counts\")\n")
        assertTrue(FailureDiagnosticsRules.appViolations(mapOf(tunnel to inTunnel)).isNotEmpty())
    }

    @Test
    fun `a Settings screen that reads more, switches it on or sends is caught`() {
        val path = FailureDiagnosticsRules.SETTINGS
        val settings = source(path)
        assertEquals("the real Settings screen", emptyList<String>(), FailureDiagnosticsRules.appViolations(mapOf(path to settings)))
        val mutants = listOf(
            settings + "\nfunc peek() { _ = FailureCounts.shared.takeReport() }\n",
            settings + "\nfunc on() { FailureCounts.shared.setEnabled(true) }\n",
            settings + "\nfunc held() -> Int { FailureCounts.shared.counts.count }\n",
            mutate(
                settings,
                "        Clipboard.copy(report.text)\n",
                "        Clipboard.copy(report.text)\n        URLSession.shared.dataTask(with: URL(string: \"https://example.invalid\")!).resume()\n",
            ),
            mutate(settings, "Clipboard.copy(report.text)", "Clipboard.copy(\"\\(report)\")"),
            mutate(settings, "FailureCounts.shared.setEnabled(on)", "FailureCounts.shared.setEnabled(true)"),
        )
        mutants.forEachIndexed { i, text ->
            assertTrue("Settings mutant #$i not caught", FailureDiagnosticsRules.appViolations(mapOf(path to text)).isNotEmpty())
        }
    }

    @Test
    fun `a resolveEffectivePsk that falls back to the classical key is caught`() {
        val catchBody = "            BirdoPQManager.shared.recordDisabled()\n" +
            "            throw VPNManagerError.quantumHandshakeFailed(error as? PQFailure ?? .deriveFailed)\n"
        val swallowed = mutate(manager, catchBody, "            pqPsk = nil\n")
        assertTrue(FailureDiagnosticsRules.pskViolations(swallowed).isNotEmpty())
        val optional = mutate(manager, "pqPsk = try BirdoPQManager.shared.tryDecapsulate(", "pqPsk = try? BirdoPQManager.shared.tryDecapsulate(")
        assertTrue(FailureDiagnosticsRules.pskViolations(optional).isNotEmpty())
        val noBackup = mutate(
            manager,
            "            BirdoPQManager.shared.recordDisabled()\n            throw VPNManagerError.quantumHandshakeFailed(.deriveFailed)\n",
            "            BirdoPQManager.shared.recordDisabled()\n",
        )
        assertTrue(FailureDiagnosticsRules.pskViolations(noBackup).isNotEmpty())
        val earlyRead = mutate(
            manager,
            "        let pqPsk: String?\n",
            "        let pqPsk: String?\n        if let early = config.presharedKey, config.quantumEnabled != true { return early }\n",
        )
        assertTrue(FailureDiagnosticsRules.pskViolations(earlyRead).isNotEmpty())
    }
}

/**
 * The rules of [IosFailureDiagnosticsGuardTest], as functions of source text.
 * Each returns what it found wrong; empty means the source keeps the rule.
 * `//` comments are dropped first, so prose can name what code may not do.
 */
internal object FailureDiagnosticsRules {

    private fun code(src: String): String = src.lines().joinToString("\n") { it.substringBefore("//") }

    /** Anything in FailureCounts.swift that could take a count off the device. */
    private val networkTokens = listOf(
        "URLSession", "URLRequest", "NSURLConnection", "NWConnection", "NWEndpoint", "NWPathMonitor",
        "CFSocket", "CFStream", "Stream(", "socket(", "getaddrinfo", "APIClient", "URL(", "http",
    )

    /** FailureCounts.swift: off by default, opted in only by `setEnabled`, Foundation only, no network. */
    fun storeViolations(store: String): List<String> {
        val src = code(store)
        val out = mutableListOf<String>()
        if (Regex("""static (let|var) shared\b""").findAll(src).count() != 1 ||
            "static let shared = FailureCounts(defaults: .standard)\n" !in src
        ) {
            out += "the shared store is no longer `static let shared = FailureCounts(defaults: .standard)`"
        }
        val isEnabled = src.substringAfter("var isEnabled: Bool {", "").substringBefore("\n    }\n")
        if (isEnabled.trim() != "lock.lock(); defer { lock.unlock() }\n        return defaults.bool(forKey: Self.enabledKey)") {
            out += "isEnabled is no longer exactly `return defaults.bool(forKey: Self.enabledKey)` (absent = off)"
        }
        val setters = Regex("""defaults\.set\(true""").findAll(src).toList()
        val setEnabled = src.substringAfter("func setEnabled(_ enabled: Bool) {", "").substringBefore("\n    }\n")
        if (setters.size != 1 || "defaults.set(true, forKey: Self.enabledKey)" !in setEnabled) {
            out += "the choice is written true somewhere other than setEnabled"
        }
        for (needle in listOf("setEnabled(true", "register(")) if (needle in src) out += "FailureCounts.swift calls $needle"
        for (needle in networkTokens) if (needle in src) out += "FailureCounts.swift uses $needle"
        val imports = Regex("""(?m)^\s*(?:@\w+\s+)?import\s+(\w+)""").findAll(src).map { it.groupValues[1] }.toList()
        if (imports != listOf("Foundation")) out += "FailureCounts.swift imports $imports, not Foundation only"
        return out
    }

    /** The one file that may switch or read the counts (owner decisions 1-2, 2026-11-19). */
    const val SETTINGS = "iosApp/iosApp/Views/SettingsView.swift"

    /**
     * Every other Swift file. Anywhere, the store's only use is
     * `FailureCounts.shared.record(`. In [SETTINGS] also `.isEnabled`, the
     * toggle's `.setEnabled(on)` and Copy Diagnostics' `.takeReport()`, once
     * each where it counts ([settingsViolations]). Never a second instance,
     * the store's keys, `.counts` or `setEnabled(true`.
     */
    fun appViolations(files: Map<String, String>): List<String> = files.flatMap { (path, text) ->
        val src = code(text)
        val settings = path == SETTINGS
        val names = src.contains("FailureCounts")
        val handle = if (settings) {
            Regex("""FailureCounts\.shared(?!\.record\(|\.isEnabled\b|\.setEnabled\(on\)|\.takeReport\(\))""")
        } else {
            Regex("""FailureCounts\.shared(?!\.record\()""")
        }
        val found = listOfNotNull(
            "a handle on the shared store this file may not use".takeIf { handle.containsMatchIn(src) },
            "a second store".takeIf { Regex("""\bFailureCounts\s*\(""").containsMatchIn(src) },
            "takeReport(".takeIf { !settings && "takeReport(" in src },
            "its keys".takeIf { "\"failure_counts" in src || Regex("""FailureCounts\.(enabledKey|countsKey|versionKey)""").containsMatchIn(src) },
            "setEnabled(".takeIf { names && !settings && "setEnabled(" in src },
            "setEnabled(true".takeIf { names && "setEnabled(true" in src },
            ".counts".takeIf { names && Regex("""\.counts\b""").containsMatchIn(src) },
        ) + (if (settings) settingsViolations(src) else emptyList())
        found.map { "$path: $it" }
    }

    /** [SETTINGS]: one writer (the toggle), one reader (Copy Diagnostics, to the clipboard only). */
    private fun settingsViolations(src: String): List<String> {
        val out = mutableListOf<String>()
        if (Regex("""takeReport\(""").findAll(src).count() != 1) out += "takeReport( is called other than once"
        if (Regex("""setEnabled\(""").findAll(src).count() != 1 || "FailureCounts.shared.setEnabled(on)" !in src) {
            out += "the toggle's setEnabled(on) is not the one writer"
        }
        val copy = src.substringAfter("private func copyDiagnostics() {", "").substringBefore("\n    }\n")
        if ("FailureCounts.shared.takeReport()" !in copy || "Clipboard.copy(report.text)" !in copy) {
            out += "Copy Diagnostics does not take the report and copy only its text"
        }
        for (needle in networkTokens) if (needle in copy) out += "Copy Diagnostics uses $needle"
        return out
    }

    /**
     * VPNManager.resolveEffectivePsk (review of #644, L4): the throwing
     * decapsulation, a catch that records Disabled and rethrows the reason,
     * the backup branch for a nil from a post-quantum session, and no read of
     * the classical `presharedKey` before both.
     */
    fun pskViolations(manager: String): List<String> {
        val fn = code(manager).substringAfter("private func resolveEffectivePsk(", "").substringBefore("\n    }\n")
        if (fn.isEmpty()) return listOf("resolveEffectivePsk not found")
        val out = mutableListOf<String>()
        if ("pqPsk = try BirdoPQManager.shared.tryDecapsulate(" !in fn) out += "tryDecapsulate is not called with a plain try"
        val catchAt = fn.indexOf("} catch {")
        val catchBody = if (catchAt < 0) "" else fn.substring(catchAt).substringBefore("\n        }\n")
        if ("BirdoPQManager.shared.recordDisabled()" !in catchBody ||
            "throw VPNManagerError.quantumHandshakeFailed(" !in catchBody ||
            "pqPsk =" in catchBody || "return" in catchBody
        ) {
            out += "the catch does not record Disabled and rethrow quantumHandshakeFailed"
        }
        val backupAt = fn.indexOf("if config.quantumEnabled == true {")
        val backup = if (backupAt < 0) "" else fn.substring(backupAt).substringBefore("\n        }\n")
        if ("throw VPNManagerError.quantumHandshakeFailed(" !in backup) out += "the post-quantum backup branch does not throw"
        val classical = fn.indexOf("config.presharedKey")
        val lastThrow = maxOf(catchAt, backupAt)
        if (classical < 0 || catchAt < 0 || backupAt < 0 || classical < lastThrow) {
            out += "config.presharedKey is read before both fail-closed exits"
        }
        return out
    }
}
