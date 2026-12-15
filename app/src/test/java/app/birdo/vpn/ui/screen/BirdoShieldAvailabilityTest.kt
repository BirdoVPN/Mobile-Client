package app.birdo.vpn.ui.screen

import app.birdo.vpn.data.model.ClientConfigResponse
import app.birdo.vpn.data.repository.ApiResult
import app.birdo.vpn.di.NetworkModule
import app.birdo.vpn.service.VpnState
import app.birdo.vpn.ui.viewmodel.VpnUiState
import app.birdo.vpn.ui.viewmodel.nextDnsFilteringAvailable
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * BirdoShield (D18) FLEET GATE — the honesty rule for the VPN Settings toggle.
 *
 * birdo-web#465 added `dnsFilteringAvailable` to `GET /api/client-config`: it
 * is the backend's `DNS_FILTERING_ENABLED`, i.e. whether the fleet this account
 * dials does DNS filtering at all. While it is off the backend IGNORES the
 * per-device `dnsFiltering` connect flag and hands out the normal resolver, so
 * a toggle the user can switch ON is a lie about what the server will do — the
 * estate's "never render reassurance from missing data" rule.
 *
 * Three layers are covered here, all of them the REAL production code paths:
 *
 *  1. [birdoShieldRowState] — everything the row renders (switch position,
 *     interactivity, which subtitle). The composable derives all three from
 *     this one function, so testing it is testing the row.
 *  2. [nextDnsFilteringAvailable] — the ViewModel's defaulting rule: an error
 *     or an absent field must never produce `false`.
 *  3. The wire shape — `false` and "key absent" must stay distinguishable
 *     through the app's own Json instance.
 *  4. The WIRING — source guards that the composable actually feeds (1) into
 *     the switch, its enabled state and its subtitle, AND that the two wiring
 *     points OUTSIDE the composable exist: the nav graph passing the gate down,
 *     and something actually fetching it. Layers 1-3 all pass on a row left
 *     hard-coded `enabled = true`, which is the whole bug; layers 1-4a all pass
 *     with the nav-graph argument or the fetch deleted, which kills the feature
 *     just as dead (the screen then always sees the `null` default = always
 *     available). Both were proved by mutation, see [the wiring tests].
 *
 * Not an instrumented Compose test: this module has no Robolectric and
 * androidTest does not run in PR CI, so layer 4 reads the source the way
 * ReleaseLogGuardTest reads Swift.
 */
class BirdoShieldAvailabilityTest {

    // ── 1. The row ───────────────────────────────────────────────

    @Test
    fun `gate off hides the row, and it reads OFF and cannot be switched`() {
        // Persisted preference is ON — the user turned BirdoShield on while the
        // gate was up. It must still read OFF now.
        val row = birdoShieldRowState(dnsFilteringEnabled = true, dnsFilteringAvailable = false)

        assertFalse("row must not read ON while the server ignores the flag", row.checked)
        assertFalse("row must not be switchable", row.enabled)
        assertTrue("the fleet gate is off", row.unavailable)
        // Owner 2026-11-13: hidden outright, not shown with a reason.
        assertFalse("row must not be shown while the fleet gate is off", row.visible)
    }

    @Test
    fun `the row is visible only when the gate is known to be on`() {
        assertTrue(birdoShieldRowState(dnsFilteringEnabled = false, dnsFilteringAvailable = true).visible)
        // Owner 2026-11-13: unknown (cold start, offline, an older deploy) hides it too.
        assertFalse(birdoShieldRowState(dnsFilteringEnabled = false, dnsFilteringAvailable = null).visible)
        assertFalse(birdoShieldRowState(dnsFilteringEnabled = true, dnsFilteringAvailable = null).enabled)
        // Custom DNS overrides the row but does not hide it.
        assertTrue(birdoShieldRowState(true, true, customDnsEnabled = true).visible)
    }

    @Test
    fun `gate off does not clear the stored preference`() {
        // The function is pure — it cannot write — and that is the guarantee:
        // the preference it was handed comes back unchanged the moment the gate
        // does, without the user having to remember to re-enable anything.
        val stored = true
        birdoShieldRowState(dnsFilteringEnabled = stored, dnsFilteringAvailable = false)
        assertTrue(stored)

        val restored = birdoShieldRowState(dnsFilteringEnabled = stored, dnsFilteringAvailable = true)
        assertTrue("the user's own choice returns with the gate", restored.checked)
        assertTrue(restored.enabled)
    }

    @Test
    fun `gate on leaves the row enabled and following the preference`() {
        val on = birdoShieldRowState(dnsFilteringEnabled = true, dnsFilteringAvailable = true)
        assertTrue(on.checked)
        assertTrue(on.enabled)
        assertFalse(on.unavailable)

        val off = birdoShieldRowState(dnsFilteringEnabled = false, dnsFilteringAvailable = true)
        assertFalse("an OFF preference stays off", off.checked)
        assertTrue("but the row is still switchable", off.enabled)
        assertFalse(off.unavailable)
    }

    /**
     * `null` is a cold start before the fetch lands, a failed fetch, or a web
     * deploy older than #465. Owner 2026-11-13: unknown HIDES the row (and it
     * reads OFF, unswitchable), the same as an explicit off. The gate is not
     * persisted for the UI, so the row appears when the config fetch lands.
     */
    @Test
    fun `unknown gate hides the row and reads off`() {
        val row = birdoShieldRowState(dnsFilteringEnabled = true, dnsFilteringAvailable = null)
        assertFalse("unknown must not read as on", row.checked)
        assertFalse(row.enabled)
        assertFalse("and the row is not shown", row.visible)
    }

    @Test
    fun `the ui state starts unknown, so the row starts hidden`() {
        assertNull(VpnUiState().dnsFilteringAvailable)
        assertFalse(birdoShieldRowState(true, VpnUiState().dnsFilteringAvailable).visible)
    }

    // ── 2. The ViewModel's defaulting rule ───────────────────────

    @Test
    fun `a failed fetch keeps the current value and never yields false`() {
        assertNull(nextDnsFilteringAvailable(null, ApiResult.Error("Network error")))
        assertEquals(true, nextDnsFilteringAvailable(true, ApiResult.Error("timeout", 0)))
        // Even a 5xx from the web app must not flip a known-good gate off.
        assertEquals(true, nextDnsFilteringAvailable(true, ApiResult.Error("server error", 500)))
    }

    @Test
    fun `an absent field keeps the current value`() {
        val older = ApiResult.Success(ClientConfigResponse(dnsFilteringAvailable = null))
        assertNull(nextDnsFilteringAvailable(null, older))
        assertEquals(true, nextDnsFilteringAvailable(true, older))
    }

    @Test
    fun `an explicit value wins`() {
        assertEquals(
            false,
            nextDnsFilteringAvailable(null, ApiResult.Success(ClientConfigResponse(false))),
        )
        assertEquals(
            true,
            nextDnsFilteringAvailable(false, ApiResult.Success(ClientConfigResponse(true))),
        )
    }

    // ── 3. The wire shape ────────────────────────────────────────

    /**
     * Decoded through the app's OWN Json instance (the Retrofit converter's),
     * not a private `Json {}` here — a private one would keep passing while
     * `ignoreUnknownKeys` or `coerceInputValues` changed underneath it.
     */
    private val json: Json = NetworkModule.json

    @Test
    fun `false and absent stay distinguishable on the wire`() {
        assertEquals(
            true,
            json.decodeFromString<ClientConfigResponse>(
                """{"dnsFilteringAvailable":true}""",
            ).dnsFilteringAvailable,
        )
        assertEquals(
            false,
            json.decodeFromString<ClientConfigResponse>(
                """{"dnsFilteringAvailable":false}""",
            ).dnsFilteringAvailable,
        )
        assertNull(
            "a pre-#465 payload omits the key entirely — that is unknown, not off",
            json.decodeFromString<ClientConfigResponse>("""{"version":1}""").dnsFilteringAvailable,
        )
    }

    /**
     * The live payload carries cert pins, per-plan feature maps and consent copy
     * this client does not model. They must be ignored, not rejected: a strict
     * decode would turn every future web-side addition into a decode failure,
     * which the ViewModel treats exactly like a network error.
     */
    @Test
    fun `the unmodelled half of the real payload is ignored`() {
        val payload = """
            {
              "version": 1,
              "certPins": { "hosts": { "birdo.app": { "pins": [] } } },
              "dnsFilteringAvailable": false,
              "features": { "RECON": { "dnsFiltering": true, "stealthMode": false } },
              "consent": { "vpnDisclaimer": "...", "dataCollection": "..." },
              "minimumVersions": { "android": "1.0.0", "windows": "1.0.0" }
            }
        """.trimIndent()
        val cfg = json.decodeFromString<ClientConfigResponse>(payload)
        assertEquals(false, cfg.dnsFilteringAvailable)
        assertFalse(
            "and the decoded gate must drive the row",
            birdoShieldRowState(true, cfg.dnsFilteringAvailable).enabled,
        )
    }

    // -- A1-024: Custom DNS overrides the filtering resolver -----

    @Test
    fun `with Custom DNS on the row reads off, cannot be switched, says why, and keeps the preference`() {
        val row = birdoShieldRowState(dnsFilteringEnabled = true, dnsFilteringAvailable = true, customDnsEnabled = true)
        assertFalse(row.checked)
        assertFalse(row.enabled)
        assertTrue(row.overriddenByCustomDns)
        // Custom DNS off again: the stored choice is back.
        assertTrue(birdoShieldRowState(true, true, customDnsEnabled = false).checked)
        // An unavailable fleet says so first.
        assertFalse(birdoShieldRowState(true, false, customDnsEnabled = true).overriddenByCustomDns)
    }

    // -- MR-2373: a gate flipped while connected (owner 2026-11-20) --

    @Test
    fun `MR-2373 a row reading ON over a session dialled with the gate off says it applies when you next connect`() {
        val row = birdoShieldRowState(
            dnsFilteringEnabled = true, dnsFilteringAvailable = true, sessionShieldGate = false,
        )
        assertTrue(row.visible)
        assertTrue("the switch still shows the user's choice", row.checked)
        assertTrue("and can still be switched (a user's flip re-dials, as before)", row.enabled)
        assertTrue(row.appliesWhenNextConnected)
    }

    @Test
    fun `MR-2373 no note when there is nothing for the next connect to apply`() {
        // Dialled under the gate on: the session already filters.
        assertFalse(birdoShieldRowState(true, true, sessionShieldGate = true).appliesWhenNextConnected)
        // No connected session.
        assertFalse(birdoShieldRowState(true, true, sessionShieldGate = null).appliesWhenNextConnected)
        // The preference is off: the gate changes nothing for this session.
        assertFalse(birdoShieldRowState(false, true, sessionShieldGate = false).appliesWhenNextConnected)
        // Custom DNS overrides it: that note is shown instead.
        val overridden = birdoShieldRowState(true, true, customDnsEnabled = true, sessionShieldGate = false)
        assertFalse(overridden.appliesWhenNextConnected)
        assertTrue(overridden.overriddenByCustomDns)
        // Gate off and the session dialled with it off: nothing filters, the row stays hidden (11-13).
        assertFalse(birdoShieldRowState(true, false, sessionShieldGate = false).visible)
        // Gate off and no connected session: hidden (11-13).
        assertFalse(birdoShieldRowState(true, false, sessionShieldGate = null).visible)
        // Gate UNKNOWN (no fetch has answered) is not a flip: hidden, no note.
        assertFalse(birdoShieldRowState(true, null, sessionShieldGate = true).visible)
    }

    /**
     * Owner 2026-11-25: the session was dialled under the gate and still
     * filters, so the row stays with the note until that session ends. Owner
     * L1 (2026-12-02): the switch reads OFF, greyed, so it always shows what
     * the NEXT connect gets and the note says when; the running session is not
     * reconfigured.
     */
    @Test
    fun `MR-2373 a gate turned OFF while connected shows the row OFF and greyed, with the note, until that session ends`() {
        val row = birdoShieldRowState(dnsFilteringEnabled = true, dnsFilteringAvailable = false, sessionShieldGate = true)
        assertTrue("shown while that session still filters", row.visible)
        assertFalse("reads OFF: what the next connect gets (owner L1, 2026-12-02)", row.checked)
        assertFalse("greyed: the fleet does not offer it now", row.enabled)
        assertTrue(row.appliesWhenNextConnected)
        assertFalse(row.overriddenByCustomDns)
        // The session never filtered (preference off, or Custom DNS replaced the resolver): hidden.
        assertFalse(birdoShieldRowState(false, false, sessionShieldGate = true).visible)
        assertFalse(birdoShieldRowState(true, false, customDnsEnabled = true, sessionShieldGate = true).visible)
        // After the next connect (dialled with the gate off), or once disconnected: hidden, as 11-13 says.
        assertFalse(birdoShieldRowState(true, false, sessionShieldGate = false).visible)
        assertFalse(
            birdoShieldRowState(true, false, sessionShieldGate = liveSessionShieldGate(VpnState.Disconnected, true)).visible,
        )
    }

    @Test
    fun `MR-2373 only a connected session's gate counts`() {
        assertEquals(false, liveSessionShieldGate(VpnState.Connected, false))
        assertNull(liveSessionShieldGate(VpnState.Connecting, false))
        assertNull(liveSessionShieldGate(VpnState.Disconnected, false))
        assertNull(liveSessionShieldGate(VpnState.Reconnecting(), false))
    }

    @Test
    fun `MR-2373 the note is the owner's words`() {
        assertEquals(
            "Applies when you next connect",
            app.birdo.vpn.testing.StringsXml.text("vpn_settings_birdoshield_next_connect"),
        )
    }

    // -- 4. The wiring ------------------------------------------

    /**
     * Source guard: the composable must actually FEED [birdoShieldRowState] into
     * all three of the row's inputs.
     *
     * The pure function above cannot see a wiring mistake -- a row left
     * `enabled = true` or `checked = state.dnsFilteringEnabled` compiles, passes
     * every test above, and ships the exact lie this change exists to remove.
     * A Compose UI test would catch it, but this module has no Robolectric and
     * androidTest does not run in PR CI, so this reads the source instead, the
     * same way ReleaseLogGuardTest and BaselineProfileIntegrityTest pin things a
     * compiler cannot.
     */
    @Test
    fun `the BirdoShield row is driven by birdoShieldRowState, not by raw state`() {
        val src = File(repoRoot, "app/src/main/java/app/birdo/vpn/ui/screen/VpnSettingsScreen.kt")
        assertTrue("VpnSettingsScreen.kt not found at ${src.absolutePath}", src.isFile)
        val text = src.readText()

        val start = text.indexOf("birdoShieldRowState(state.dnsFilteringEnabled")
        assertTrue("the row must derive its state from birdoShieldRowState", start > 0)
        // The VpnToggle call that follows, ending at the row's own testTag.
        val end = text.indexOf(ROW_TEST_TAG, start)
        assertTrue("the BirdoShield VpnToggle call was not found after the derivation", end > start)
        val block = text.substring(start, end)

        assertTrue("checked must come from the derived state", "checked = shield.checked" in block)
        assertTrue("enabled must come from the derived state", "enabled = shield.enabled" in block)
        assertTrue(
            "the row must be composed only while the derived state says it is visible",
            "if (shield.visible)" in block,
        )
        assertFalse(
            "the removed 'not available' string must not come back",
            "R.string.vpn_settings_birdoshield_unavailable" in block,
        )
        assertFalse(
            "the switch must not read the raw preference, which ignores the gate",
            "checked = state.dnsFilteringEnabled" in block,
        )
    }

    /**
     * The gate must actually REACH the screen.
     *
     * The guard above pins three lines of one composable and nothing else.
     * Deleting `dnsFilteringAvailable = vpnState.dnsFilteringAvailable` from the
     * nav graph leaves the screen on its `null` default — "unknown", which this
     * change deliberately reads as AVAILABLE, so the row is permanently
     * ungated, the feature is entirely dead, and `compileDebugKotlin` plus
     * every test above stays green. Verified by deleting exactly that line.
     */
    @Test
    fun `the nav graph passes the gate from VpnUiState down to the screen`() {
        val text = source("app/src/main/java/app/birdo/vpn/ui/navigation/BirdoNavGraph.kt")
        assertTrue(
            "BirdoNavGraph no longer passes dnsFilteringAvailable = vpnState.dnsFilteringAvailable " +
                "to VpnSettingsScreen — the screen falls back to its null default, which means " +
                "AVAILABLE, so the gate never disables anything",
            "dnsFilteringAvailable = vpnState.dnsFilteringAvailable" in text,
        )
        assertTrue(
            "the VPN Settings destination no longer refreshes the gate on open " +
                "(vpnViewModel.fetchClientConfig()); a cold-start fetch that failed would " +
                "then leave the row ungated for the whole process lifetime. iOS refreshes " +
                "in `.task` on every appear — keep the surfaces twinned",
            "fetchClientConfig()" in text,
        )
    }

    /**
     * Something must actually FETCH the gate.
     *
     * Deleting the `fetchClientConfig()` call from `VpnViewModel.init` leaves
     * `dnsFilteringAvailable` at `null` forever — same dead feature, same green
     * build, same green tests. Verified by deleting exactly that call. The
     * assertion is scoped to the `init` block on purpose: the declaration of
     * `fun fetchClientConfig()` lower in the file is not a caller.
     */
    @Test
    fun `the ViewModel fetches the gate in init`() {
        val text = source("app/src/main/java/app/birdo/vpn/ui/viewmodel/VpnViewModel.kt")
        // Anchored at column 4 so this is the class's own init block, not
        // an `init {` nested in some object declaration further down.
        val initAt = text.indexOf("\n    init {")
        assertTrue("VpnViewModel no longer has a top-level `init {` block", initAt >= 0)
        val open = text.indexOf('{', initAt)
        val body = braceBlock(text, open)
        assertTrue(
            "VpnViewModel.init no longer calls fetchClientConfig() — nothing fetches the " +
                "BirdoShield gate, so dnsFilteringAvailable stays null (= available) forever " +
                "and the row is never gated",
            "fetchClientConfig()" in body,
        )
    }

    /**
     * Owner 2026-11-13: the apps must not SEND `dnsFiltering` while the fleet
     * gate is off or unknown, even with the preference on. Android carries the
     * last-known gate in preferences into `shieldInEffect`; iOS ANDs the
     * UserDefaults gate flag in APIClient. Both are written only by a fetch
     * that said so.
     */
    @Test
    fun `the connect flag is sent only while the fleet gate is known to be on`() {
        val vpnManager = source("app/src/main/java/app/birdo/vpn/service/VpnManager.kt")
        assertTrue("prefs.dnsFilteringGateOn" in vpnManager)
        val vm = source("app/src/main/java/app/birdo/vpn/ui/viewmodel/VpnViewModel.kt")
        assertTrue("prefs.dnsFilteringGateOn = next" in vm)
        val api = source("iosApp/iosApp/Services/APIClient.swift")
        assertTrue("ConnectWire.dnsFilteringGateDefaultsKey" in api)
        val settings = source("iosApp/iosApp/ViewModels/SettingsViewModel.swift")
        assertTrue("forKey: ConnectWire.dnsFilteringGateDefaultsKey" in settings)
    }

    /**
     * MR-2373 wiring, both apps: the dial records the gate it read, the session
     * carries it to the row, and the row shows the note. Every piece is needed:
     * without one the row never says it, and the pure tests above stay green.
     */
    @Test
    fun `MR-2373 the session's gate reaches the BirdoShield row on both apps`() {
        val manager = source("app/src/main/java/app/birdo/vpn/service/VpnManager.kt")
        assertEquals(
            "every dial and rebuild sends under the gate it keeps",
            4, Regex("""dnsFiltering = shieldInEffect\(dialGate\)""").findAll(manager).count(),
        )
        assertEquals(
            "and keeps it with the session it commits",
            4, Regex("""_sessionShieldGate\.value = dialGate""").findAll(manager).count(),
        )
        assertTrue("a teardown forgets it", "_sessionShieldGate.value = null" in manager)
        val vm = source("app/src/main/java/app/birdo/vpn/ui/viewmodel/VpnViewModel.kt")
        assertTrue("vpnManager.sessionShieldGate.collect" in vm)
        assertTrue(
            "a fetched gate must never ask for a reapply (no re-dial on a flip)",
            "requestSettingsReapply" !in braceBlock(vm, vm.indexOf('{', vm.indexOf("fun fetchClientConfig()"))),
        )
        val nav = source("app/src/main/java/app/birdo/vpn/ui/navigation/BirdoNavGraph.kt")
        assertTrue("sessionShieldGate = liveSessionShieldGate(vpnState.vpnState, vpnState.sessionShieldGate)" in nav)
        val screen = source("app/src/main/java/app/birdo/vpn/ui/screen/VpnSettingsScreen.kt")
        assertTrue(
            "birdoShieldRowState(state.dnsFilteringEnabled, dnsFilteringAvailable, state.customDnsEnabled, sessionShieldGate)" in screen,
        )
        assertTrue("shield.appliesWhenNextConnected -> stringResource(R.string.vpn_settings_birdoshield_next_connect)" in screen)

        val api = source("iosApp/iosApp/Services/APIClient.swift")
        assertEquals(2, Regex("""config\.dialedShieldGate = shieldGateOn""").findAll(api).count())
        assertEquals(2, Regex("""Self\.dnsFilteringEnabled\(gateOn: shieldGateOn\)""").findAll(api).count())
        val iosVm = source("iosApp/iosApp/ViewModels/VpnViewModel.swift")
        // Connect, Multi-Hop, and the heartbeat's in-place re-dial (commitRedial, #662; review N1).
        assertEquals(3, Regex("""setSessionShieldGate\(config\.dialedShieldGate, keyId: config\.keyId\)""").findAll(iosVm).count())
        // Review L2: every rebuild ending whose session is the NEW peer, derived from the tested table.
        assertTrue("if followUp.sessionIsNewPeer {" in iosVm)
        assertTrue("setSessionShieldGate(ctx.newConfig?.dialedShieldGate, keyId: ctx.newConfig?.keyId)" in iosVm)
        assertTrue("setSessionShieldGate(nil, keyId: nil)" in iosVm)
        // Review M1: the session's gate is persisted with its key and restored at launch.
        assertTrue("BirdoShieldGate.SessionGateRecord.save(gate: gate, keyId: keyId)" in iosVm)
        assertTrue("sessionShieldGate = BirdoShieldGate.SessionGateRecord.restore(keyId: activeKeyId)" in iosVm)
        val iosView = source("iosApp/iosApp/Views/VpnSettingsView.swift")
        // Review L3: the iOS row knows Custom DNS, as Android's does.
        assertTrue("customDns: settingsVM.customDnsEnabled," in iosView)
        assertTrue("sessionGate: vpnVM.isConnected ? vpnVM.sessionShieldGate : nil" in iosView)
        assertTrue("? BirdoShieldGate.nextConnectNotice : nil" in iosView)
        val gate = source("iosApp/iosApp/Services/BirdoShieldGate.swift")
        assertTrue(
            "the iOS copy is the Android string, word for word",
            "static let nextConnectNotice = \"" +
                app.birdo.vpn.testing.StringsXml.text("vpn_settings_birdoshield_next_connect") + "\"" in gate,
        )
    }

    /**
     * Review of #674, M1: the iOS session's gate is persisted because the
     * tunnel extension outlives the app. Android keeps it in memory, in the
     * singleton VpnManager, which is enough only because BirdoVpnService runs
     * in the app's own process: the tunnel cannot outlive the process, and a
     * system or sticky start re-dials through VpnManager, which records the
     * gate it dials under. A service moved to its own process would need M1's
     * persisted record on Android too; this fails first.
     */
    @Test
    fun `MR-2373 Android's session gate may live in memory because the tunnel runs in the app's process`() {
        val manifest = source("app/src/main/AndroidManifest.xml")
        val service = Regex("""<service\s[^>]*android:name="\.service\.BirdoVpnService"[^>]*>""").find(manifest)
        assertTrue("BirdoVpnService is not declared where this test looks", service != null)
        assertFalse("BirdoVpnService must run in the app's process", "android:process" in service!!.value)
    }

    private fun source(path: String): String {
        val file = File(repoRoot, path)
        assertTrue("scan target is missing: $path — this test would be vacuous", file.isFile)
        val text = file.readText()
        assertTrue("scan target $path is suspiciously small", text.length > 500)
        return text
    }

    /** Text between `openIndex`'s brace and its match, braces excluded. */
    private fun braceBlock(text: String, openIndex: Int): String {
        var depth = 0
        for (i in openIndex until text.length) {
            when (text[i]) {
                '{' -> depth++
                '}' -> {
                    depth--
                    if (depth == 0) return text.substring(openIndex + 1, i)
                }
            }
        }
        error("unbalanced braces from offset $openIndex")
    }

    private companion object {
        /** The row's own test tag, used as the end anchor for the block above. */
        const val ROW_TEST_TAG = "\"vpn_settings_birdoshield\""
    }

    private val repoRoot: File by lazy {
        var dir = File("").absoluteFile
        while (!File(dir, "settings.gradle.kts").isFile) {
            dir = dir.parentFile
                ?: error("settings.gradle.kts not found above ${File("").absolutePath}")
        }
        dir
    }
}
