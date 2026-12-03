package app.birdo.vpn.ui.screen

import app.birdo.vpn.R
import app.birdo.vpn.data.model.VpnServer
import app.birdo.vpn.service.FailureKind
import app.birdo.vpn.service.SessionCopy
import app.birdo.vpn.service.VpnState
import app.birdo.vpn.ui.components.BadgeTone
import app.birdo.vpn.ui.viewmodel.VpnUiState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Connect screen's status pill, main button and message banner, in the
 * canonical vocabulary (P1-parity) — as pure functions, so each row is a test.
 */
class HomeConnectionModelTest {

    private fun pill(state: VpnUiState) = pillModel(state)

    private fun cta(state: VpnUiState, armed: Boolean = false, ready: Boolean = false) =
        ctaModel(homeConnection(state), multiHopArmed = armed, multiHopReady = ready)

    @Test
    fun `Reconnecting is its own state, with Disconnect as the way out (A1-008, P1-parity-001)`() {
        val state = VpnUiState(vpnState = VpnState.Reconnecting(2))
        assertEquals(R.string.status_reconnecting, pill(state).text)
        assertEquals(BadgeTone.Warning, pill(state).tone)
        val button = cta(state)
        assertEquals(R.string.disconnect, button.label)
        assertEquals(CtaAction.DISCONNECT, button.action)
        assertFalse(button.busy)
    }

    @Test
    fun `a connect in flight keeps its label and offers Cancel (A1-010)`() {
        listOf(VpnState.Connecting, VpnState.StealthConnecting).forEach { s ->
            val button = cta(VpnUiState(vpnState = s))
            assertEquals(R.string.connecting, button.label)
            assertTrue(button.busy)
            assertTrue("Cancel for $s", button.showCancel)
        }
        assertFalse(cta(VpnUiState(vpnState = VpnState.Disconnecting)).showCancel)
    }

    @Test
    fun `a server switch says so on the pill and the button (P1-parity-016)`() {
        for (s in listOf(VpnState.Disconnecting, VpnState.Disconnected, VpnState.Connecting)) {
            val state = VpnUiState(vpnState = s, switching = true)
            assertEquals("pill for $s", R.string.status_switching, pill(state).text)
            assertEquals("button for $s", R.string.cta_switching, cta(state).label)
            assertTrue(cta(state).showCancel)
        }
    }

    @Test
    fun `Multi-Hop reads Protected · Multi-Hop (P1-parity-017)`() {
        assertEquals(R.string.status_protected, pill(VpnUiState(vpnState = VpnState.Connected)).text)
        assertEquals(
            R.string.status_protected_multihop,
            pill(VpnUiState(vpnState = VpnState.Connected, liveMultiHopEntryId = "de-1")).text,
        )
        assertTrue(pill(VpnUiState(vpnState = VpnState.Connected)).pulse)
    }

    @Test
    fun `a held block offers Disconnect, not a connect nobody can complete`() {
        val state = VpnUiState(vpnState = VpnState.Error("x", FailureKind.UPDATE_REQUIRED), killSwitchActive = true)
        assertTrue(homeConnection(state).isBlocking)
        assertEquals(CtaAction.DISCONNECT, cta(state).action)
        assertEquals(R.string.status_error, pill(state).text)
        // Once the block is released, Connect again.
        assertEquals(CtaAction.CONNECT, cta(state.copy(killSwitchActive = false)).action)
    }

    @Test
    fun `idle, Multi-Hop armed and ready are unchanged`() {
        assertEquals(R.string.status_not_connected, pill(VpnUiState()).text)
        assertEquals(CtaAction.CONNECT, cta(VpnUiState()).action)
        assertEquals(CtaAction.NONE, cta(VpnUiState(), armed = true).action)
        assertEquals(CtaAction.CONNECT_MULTI_HOP, cta(VpnUiState(), armed = true, ready = true).action)
    }

    @Test
    fun `a restricted account is offered the appeal page only when the server gave a link of this site`() {
        val error = VpnState.Error("paused", FailureKind.ACCOUNT_RESTRICTED)
        val withLink = VpnUiState(
            vpnState = error,
            accountRestriction = app.birdo.vpn.data.model.AccountRestriction("2026-11-06T09:30:00Z", "/dashboard/devices"),
        )
        assertEquals(Remedy.ASK_REVIEW, homeRemedy(withLink))
        assertNull(homeRemedy(VpnUiState(vpnState = error)))
        assertNull(homeRemedy(withLink.copy(accountRestriction = withLink.accountRestriction?.copy(appealPath = "https://x.example/y"))))
    }

    @Test
    fun `one message banner, never two (A2-011)`() {
        val both = VpnUiState(vpnState = VpnState.Error("from the session"), connectError = "from the screen")
        assertEquals("from the screen", homeMessage(both))
        assertEquals("from the session", homeMessage(both.copy(connectError = null)))
        assertNull(homeMessage(VpnUiState()))
    }

    @Test
    fun `failures offer the action that fixes them (P1-parity-040)`() {
        assertEquals(Remedy.OPEN_SETTINGS, remedyFor(FailureKind.QUANTUM_FAILED))
        assertEquals(Remedy.VIEW_PLANS, remedyFor(FailureKind.PLAN_REQUIRED))
        assertEquals(Remedy.VIEW_PLANS, remedyFor(FailureKind.QUOTA_EXCEEDED))
        assertEquals(Remedy.UPDATE, remedyFor(FailureKind.UPDATE_REQUIRED))
        assertEquals(Remedy.ASK_REVIEW, remedyFor(FailureKind.ACCOUNT_RESTRICTED))
        assertEquals(Remedy.CHOOSE_SERVER, remedyFor(FailureKind.NEVER_ESTABLISHED))
        // Fail-closed like Quantum, so the same way out (review of #463, P3-7).
        // …on the VPN Settings screen, where the toggle is (second review, N6).
        assertEquals(Remedy.OPEN_VPN_SETTINGS, remedyFor(FailureKind.STEALTH_FAILED))
        assertTrue(SessionCopy.STEALTH_FAILED.contains("turn off Stealth Mode in Settings"))
        // MR-2597 review L1: a key mismatch offers the update, never Settings.
        assertEquals(Remedy.UPDATE, remedyFor(FailureKind.PQ_KEY_MISMATCH))
    }

    /**
     * MR-2597 review L1: a key-confirmation mismatch says what Desktop-Client
     * #476 ships, word for word (src/lib/errors.ts PQ_KEY_MISMATCH_COPY,
     * action update), and never nudges the user to turn Quantum Protection
     * off: a mismatch is a regression or tampering, the wrong moment to
     * downgrade. iOS shows the same sentence (IosFailureDiagnosticsGuardTest).
     */
    @Test
    fun `a key mismatch says Desktop's sentence and offers the update`() {
        assertEquals(
            "Security handshake mismatch: BirdoVPN and the server didn't agree on the quantum-protected " +
                "key, so BirdoVPN didn't connect. Update BirdoVPN to the latest version. If that doesn't " +
                "help, contact support.",
            SessionCopy.PQ_KEY_MISMATCH,
        )
        for (downgrade in listOf("turn off", "Quantum Protection", "Settings")) {
            assertFalse(downgrade, SessionCopy.PQ_KEY_MISMATCH.contains(downgrade))
        }
        assertTrue(FailureKind.PQ_KEY_MISMATCH.terminal)
        assertEquals(Remedy.UPDATE, remedyFor(FailureKind.PQ_KEY_MISMATCH))
        // The other PQ failures keep their own sentence and way out.
        assertEquals(Remedy.OPEN_SETTINGS, remedyFor(FailureKind.QUANTUM_FAILED))
    }

    /**
     * A1-027: the alerts that say the VPN stopped or needs the user are
     * notifications, so with notifications off Home must say so, with the way
     * to turn them on. A source pin: the check needs a Context.
     */
    @Test
    fun `Home warns when notifications are off and links to the setting`() {
        var dir = java.io.File("").absoluteFile
        while (!java.io.File(dir, "settings.gradle.kts").isFile) dir = checkNotNull(dir.parentFile) { "repo root not found" }
        val home = java.io.File(dir, "app/src/main/java/app/birdo/vpn/ui/screen/HomeScreen.kt").readText()
        assertTrue(home.contains("NotificationManagerCompat.from(context).areNotificationsEnabled()"))
        assertTrue(home.contains("R.string.home_notifications_off"))
        assertTrue(home.contains("Settings.ACTION_APP_NOTIFICATION_SETTINGS"))
    }

    // ── P2-2 / P3-4: a kill switch that could not be armed ───────────────

    @Test
    fun `a kill switch that could not be armed is said over Reconnecting and the re-dial`() {
        val notArmed = SessionCopy.KILL_SWITCH_NOT_ARMED
        // The supervisor answers a retryable failure with Reconnecting at once,
        // and the alert is held back while the app is on screen: Home was the
        // only place left to say it, and it said nothing.
        listOf(VpnState.Reconnecting(1), VpnState.Connecting, VpnState.Disconnected).forEach { s ->
            assertEquals(s.toString(), notArmed, homeMessage(VpnUiState(vpnState = s, killSwitchNotArmed = notArmed)))
        }
        // Connected ends it; an Error says its own thing; the screen's own
        // message still comes first.
        assertNull(homeMessage(VpnUiState(vpnState = VpnState.Connected, killSwitchNotArmed = notArmed)))
        assertEquals(
            "plan refused",
            homeMessage(VpnUiState(vpnState = VpnState.Error("plan refused"), killSwitchNotArmed = notArmed)),
        )
        assertEquals(
            "from the screen",
            homeMessage(VpnUiState(vpnState = VpnState.Reconnecting(1), killSwitchNotArmed = notArmed, connectError = "from the screen")),
        )
    }

    @Test
    fun `the not-armed banner offers no remedy, not Choose server`() {
        listOf(SessionCopy.KILL_SWITCH_NOT_ARMED, SessionCopy.KILL_SWITCH_NOT_ARMED_LOCKDOWN).forEach { message ->
            // NEVER_ESTABLISHED's remedy is "Choose server"; no server fixes a
            // block Android refused.
            assertNull(homeRemedy(VpnUiState(vpnState = VpnState.Error(message, FailureKind.NEVER_ESTABLISHED))))
        }
        assertNull(homeRemedy(VpnUiState(vpnState = VpnState.Reconnecting(1), killSwitchNotArmed = SessionCopy.KILL_SWITCH_NOT_ARMED)))
        // Every other failure keeps its remedy.
        assertEquals(
            Remedy.CHOOSE_SERVER,
            homeRemedy(VpnUiState(vpnState = VpnState.Error(SessionCopy.NO_TUNNEL, FailureKind.NEVER_ESTABLISHED))),
        )
        assertNull(homeRemedy(VpnUiState(vpnState = VpnState.Error("x", FailureKind.PLAN_REQUIRED), connectError = "screen")))
    }

    /**
     * MR-2492 round 2 (lead vpn-c6, as Desktop #464): a location the user
     * picked whose server went offline, with nothing reachable left in its
     * country, stops and offers the server list. Only that sentence: other
     * refusals keep no remedy, and a plan with nothing it can use is no
     * server choice.
     */
    @Test
    fun `MR-2492 a location with nothing reachable left offers Choose server`() {
        assertEquals("This server isn't reachable right now. Choose a server to connect.", SessionCopy.SERVER_UNREACHABLE)
        assertEquals(
            Remedy.CHOOSE_SERVER,
            homeRemedy(VpnUiState(vpnState = VpnState.Error(SessionCopy.SERVER_UNREACHABLE, FailureKind.REFUSED))),
        )
        assertNull(homeRemedy(VpnUiState(vpnState = VpnState.Error(SessionCopy.NO_SERVERS, FailureKind.REFUSED))))
        assertNull(homeRemedy(VpnUiState(vpnState = VpnState.Error("x", FailureKind.REFUSED))))
        assertNull(homeRemedy(VpnUiState(vpnState = VpnState.Error(SessionCopy.MULTI_HOP_ROUTE_OFFLINE, FailureKind.REFUSED))))
    }

    /**
     * MR-2595: while the one retry on another server runs, Home says so, as
     * information, through its teardown and its dial; never over the session
     * it led to, nor over the error that ended it.
     */
    @Test
    fun `MR-2595 the retry's notice shows while it runs, and never over its outcome`() {
        val notice = SessionCopy.RELAY_RETRY_SAME_COUNTRY
        for (s in listOf(VpnState.Connecting, VpnState.StealthConnecting, VpnState.Disconnecting, VpnState.Disconnected)) {
            assertEquals(s.toString(), notice, relayRetryBanner(VpnUiState(vpnState = s, relayRetryNotice = notice)))
        }
        assertNull(relayRetryBanner(VpnUiState(vpnState = VpnState.Connected, relayRetryNotice = notice)))
        assertNull(
            relayRetryBanner(
                VpnUiState(vpnState = VpnState.Error(SessionCopy.NO_TUNNEL, FailureKind.NEVER_ESTABLISHED), relayRetryNotice = notice),
            ),
        )
        assertNull(relayRetryBanner(VpnUiState(vpnState = VpnState.Connecting)))
    }

    // ── MR-945: the server pickers' row markers follow Home ──────────────

    private val amsterdam = VpnServer(id = "nl-1", name = "Amsterdam 1", country = "Netherlands", countryCode = "NL")

    @Test
    fun `while Home says Switching server, the list marks the target as switching and the node being left as nothing`() {
        // Moving de-1 -> nl-1: selectServer selects the target before it dials,
        // and Home's card names it under "Switching server…".
        for (s in listOf(VpnState.Disconnecting, VpnState.Disconnected, VpnState.Connecting)) {
            val state = VpnUiState(vpnState = s, switching = true, selectedServer = amsterdam, connectedServerId = "de-1")
            assertEquals("Home for $s", R.string.status_switching, pill(state).text)
            assertEquals("for $s", ServerRowMarkers(connectedServerId = null, switchingServerId = "nl-1"), serverRowMarkers(state, false))
        }
    }

    @Test
    fun `otherwise the list marks only the node the tunnel was dialled to, while it is up`() {
        // Connected: the DIALLED node, not the selection (REVIEW-AND-008).
        val connected = VpnUiState(vpnState = VpnState.Connected, selectedServer = amsterdam, connectedServerId = "de-1")
        assertEquals(ServerRowMarkers(connectedServerId = "de-1", switchingServerId = null), serverRowMarkers(connected, false))
        // A first connect is not a switch: Home says Connecting, the list marks nothing yet.
        val connecting = VpnUiState(vpnState = VpnState.Connecting, selectedServer = amsterdam, connectedServerId = "nl-1")
        assertEquals(ServerRowMarkers(null, null), serverRowMarkers(connecting, false))
        // Multi-Hop armed: one row cannot stand for an entry -> exit route.
        val switchingMultiHop = VpnUiState(vpnState = VpnState.Connecting, switching = true, selectedServer = amsterdam)
        assertEquals(ServerRowMarkers(null, null), serverRowMarkers(switchingMultiHop, true))
        assertEquals(ServerRowMarkers(null, null), serverRowMarkers(connected, true))
    }

    // ── A-M79: the picker, and what the server card says ─────────────────

    @Test
    fun `the server picker is held while a dial is in flight, even over a Connected tunnel (A-M79)`() {
        val connected = VpnUiState(vpnState = VpnState.Connected, selectedServer = amsterdam)
        assertTrue(serverPickerEnabled(connected))
        // A live switch rides the old tunnel: still Connected, isSwitching false, dial running.
        val liveSwitch = connected.copy(dialInFlight = true)
        assertFalse(homeConnection(liveSwitch).isSwitching)
        assertFalse(serverPickerEnabled(liveSwitch))
        // The existing holds are unchanged.
        assertFalse(serverPickerEnabled(VpnUiState(vpnState = VpnState.Connecting)))
        assertFalse(serverPickerEnabled(VpnUiState(vpnState = VpnState.Disconnecting)))
    }

    @Test
    fun `an unapplied pick reads Switching, never as the protected server (A-M79)`() {
        val pending = VpnUiState(
            vpnState = VpnState.Connected, selectedServer = amsterdam, pendingSwitchServerId = "nl-1",
            connectedServer = "Frankfurt-01", connectedServerId = "de-1",
        )
        assertEquals(ServerCardModel(name = amsterdam.name, switching = true), serverCardModel(pending))
        // Applied: the pending marker is gone and the card still names it.
        val applied = pending.copy(pendingSwitchServerId = null, connectedServer = amsterdam.name, connectedServerId = "nl-1")
        assertEquals(ServerCardModel(name = amsterdam.name, switching = false), serverCardModel(applied))
        // A-L52: the card is the selection, also while a pick is pending after a switch.
        assertEquals(amsterdam.name, serverCardModel(pending).name)
    }
}
