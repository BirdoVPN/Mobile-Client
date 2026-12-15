package app.birdo.vpn.ui.screen

import androidx.annotation.StringRes
import app.birdo.vpn.R
import app.birdo.vpn.service.ConnectNotices
import app.birdo.vpn.service.FailureKind
import app.birdo.vpn.service.SessionCopy
import app.birdo.vpn.service.VpnState
import app.birdo.vpn.service.isConnectingPhase
import app.birdo.vpn.ui.components.BadgeTone
import app.birdo.vpn.ui.viewmodel.VpnUiState
import app.birdo.vpn.ui.viewmodel.multiHopActive

/**
 * What the Connect screen says and offers for a session state, as pure
 * functions so the vocabulary and the controls are unit-tested rather than
 * checked by eye. The words are the canonical ones of the 2026-09-30 parity
 * audit (P1-parity.md, "Connection states").
 */
internal data class HomeConnection(
    val isConnected: Boolean,
    /** A setup is in flight — including a server switch (P1-parity-016). */
    val isConnecting: Boolean,
    val isSwitching: Boolean,
    val isDisconnecting: Boolean,
    /** The supervisor is recovering a dropped session (A1-008). */
    val isReconnecting: Boolean,
    /** The kill switch is blocking and nothing is connecting. */
    val isBlocking: Boolean,
)

internal fun homeConnection(state: VpnUiState): HomeConnection {
    val s = state.vpnState
    val isConnected = s is VpnState.Connected
    val isReconnecting = s is VpnState.Reconnecting
    // A switch keeps its own words for the whole teardown-and-dial window,
    // including the moment the old tunnel is down and the new dial not yet up.
    val isSwitching = state.switching &&
        (s.isConnectingPhase || s is VpnState.Disconnecting || s is VpnState.Disconnected)
    val isConnecting = s.isConnectingPhase || isSwitching
    val isDisconnecting = s is VpnState.Disconnecting && !isSwitching
    return HomeConnection(
        isConnected = isConnected,
        isConnecting = isConnecting,
        isSwitching = isSwitching,
        isDisconnecting = isDisconnecting,
        isReconnecting = isReconnecting,
        isBlocking = state.killSwitchActive && !isConnected && !isConnecting &&
            !isReconnecting && !isDisconnecting,
    )
}

/**
 * MR-945: the session markers a server picker (the Servers tab and Home's
 * sheet) draws on its rows, read from the same state as Home so the two
 * cannot disagree.
 *
 * [connectedServerId] is the node the live tunnel was DIALLED to
 * (VpnManager.connectedServerId), only while Home says Protected. Not the
 * selection, which Auto-Connect, the tile, the widget and a headless start
 * never set (REVIEW-AND-008).
 *
 * [switchingServerId] is, while Home says "Switching server…", the node the
 * switch is moving to: the selection, which a live switch sets before it
 * dials and which Home's server card names. The node being left is marked
 * as nothing, as on Home: it is not the one the session is on any more.
 *
 * Neither while Multi-Hop is armed: one row cannot stand for an entry → exit
 * route.
 */
internal data class ServerRowMarkers(val connectedServerId: String?, val switchingServerId: String?)

internal fun serverRowMarkers(state: VpnUiState, multiHopArmed: Boolean): ServerRowMarkers {
    if (multiHopArmed) return ServerRowMarkers(connectedServerId = null, switchingServerId = null)
    val c = homeConnection(state)
    return ServerRowMarkers(
        connectedServerId = state.connectedServerId?.takeIf { c.isConnected },
        switchingServerId = state.selectedServer?.id?.takeIf { c.isSwitching },
    )
}

/**
 * A-M79: whether Home's server picker can be opened. Held for a connect, a
 * disconnect AND any dial still running: a live switch rides the old tunnel
 * and shows Connected while its dial is out, so the connection state alone let
 * a second pick land on top of the first.
 */
internal fun serverPickerEnabled(state: VpnUiState): Boolean {
    val c = homeConnection(state)
    return !c.isConnecting && !c.isDisconnecting && !state.dialInFlight
}

/**
 * A-M79: what Home's server card says. [name] is the selection; [switching]
 * is true while that selection is a target the tunnel has not applied (the
 * card says "Switching…", never presents it as the protected server). The
 * card is the single statement of the server; there is no second "tunnel on"
 * line (A-L52: it lagged one switch behind the card).
 */
internal data class ServerCardModel(val name: String?, val switching: Boolean)

internal fun serverCardModel(state: VpnUiState): ServerCardModel {
    val server = state.selectedServer
    return ServerCardModel(
        name = server?.name,
        switching = server != null && state.pendingSwitchServerId == server.id,
    )
}

internal enum class PillIcon { NONE, SYNC, ERROR, OFFLINE }

internal data class PillModel(
    @param:StringRes val text: Int,
    val tone: BadgeTone,
    val icon: PillIcon,
    val pulse: Boolean,
)

/** The status pill. Reconnecting used to fall through to "Not Connected" (A1-008, P1-parity-001). */
internal fun pillModel(state: VpnUiState): PillModel {
    val c = homeConnection(state)
    val s = state.vpnState
    return when {
        c.isConnected -> PillModel(
            if (state.multiHopActive) R.string.status_protected_multihop else R.string.status_protected,
            BadgeTone.Success,
            PillIcon.NONE,
            pulse = true,
        )
        c.isSwitching -> PillModel(R.string.status_switching, BadgeTone.Warning, PillIcon.SYNC, pulse = false)
        c.isReconnecting -> PillModel(R.string.status_reconnecting, BadgeTone.Warning, PillIcon.SYNC, pulse = false)
        c.isConnecting -> PillModel(R.string.connecting, BadgeTone.Warning, PillIcon.SYNC, pulse = false)
        c.isDisconnecting -> PillModel(R.string.disconnecting, BadgeTone.Warning, PillIcon.SYNC, pulse = false)
        s is VpnState.Error -> PillModel(R.string.status_error, BadgeTone.Danger, PillIcon.ERROR, pulse = false)
        else -> PillModel(R.string.status_not_connected, BadgeTone.Neutral, PillIcon.OFFLINE, pulse = false)
    }
}

internal enum class CtaAction { CONNECT, CONNECT_MULTI_HOP, DISCONNECT, NONE }

internal data class CtaModel(
    @param:StringRes val label: Int,
    val action: CtaAction,
    /** Spinner, and the button is not tappable. */
    val busy: Boolean,
    /** Offer the separate Cancel control (A1-010). */
    val showCancel: Boolean,
)

/**
 * The main button. Reconnecting and a held block both offer Disconnect — the
 * way out of a recovery loop and out of the block (canonical CTA table). A
 * connect or a switch keeps its canonical, disabled "Connecting…" /
 * "Switching…" label and gets a separate Cancel beside it, because a connect
 * on a filtering network can take 40 s+ with the device's traffic stuck in a
 * tunnel that never handshakes, and there was no way out of it in the app.
 */
internal fun ctaModel(c: HomeConnection, multiHopArmed: Boolean, multiHopReady: Boolean): CtaModel = when {
    c.isConnected || c.isReconnecting || c.isBlocking ->
        CtaModel(R.string.disconnect, CtaAction.DISCONNECT, busy = false, showCancel = false)
    c.isSwitching -> CtaModel(R.string.cta_switching, CtaAction.NONE, busy = true, showCancel = true)
    c.isConnecting -> CtaModel(R.string.connecting, CtaAction.NONE, busy = true, showCancel = true)
    c.isDisconnecting -> CtaModel(R.string.disconnecting, CtaAction.NONE, busy = true, showCancel = false)
    multiHopReady -> CtaModel(R.string.home_connect_multihop, CtaAction.CONNECT_MULTI_HOP, busy = false, showCancel = false)
    // Disabled until both ends are chosen.
    multiHopArmed -> CtaModel(R.string.home_choose_entry_exit, CtaAction.NONE, busy = false, showCancel = false)
    else -> CtaModel(R.string.connect, CtaAction.CONNECT, busy = false, showCancel = false)
}

/**
 * MR-2595: Home's info notice while the one retry on another server runs,
 * through its teardown and its dial (VpnManager clears it when the retry
 * ends). Never over the session it led to, nor over the error that ended it:
 * that Error is Home's one message banner then.
 */
internal fun relayRetryBanner(state: VpnUiState): String? {
    val s = state.vpnState
    if (s is VpnState.Connected || s is VpnState.Error) return null
    return state.relayRetryNotice
}

/** What fixes a session Error, offered on its banner (P1-parity-040). */
internal enum class Remedy(@param:StringRes val label: Int) {
    OPEN_SETTINGS(R.string.banner_action_open_settings),
    /** The VPN Settings screen, where the Stealth toggle is (root Settings has Quantum). */
    OPEN_VPN_SETTINGS(R.string.banner_action_open_settings),
    VIEW_PLANS(R.string.banner_action_view_plans),
    UPDATE(R.string.update_action),
    CHOOSE_SERVER(R.string.banner_action_choose_server),
    /** MR-2221: the website's review page for a restricted account (the server's `appealPath`). */
    ASK_REVIEW(R.string.banner_action_ask_review),
}

/**
 * The action that fixes a failure, or null when the Connect button already is
 * the fix (try again) or the app handles it on its own (sign-in).
 */
internal fun remedyFor(kind: FailureKind): Remedy? = when (kind) {
    // "…turn off Quantum Protection in Settings to connect without it."
    FailureKind.QUANTUM_FAILED -> Remedy.OPEN_SETTINGS
    // MR-2597: "…Update BirdoVPN to the latest version." Never Settings: a
    // key mismatch is no reason to turn Quantum Protection off (Desktop: update).
    FailureKind.PQ_KEY_MISMATCH -> Remedy.UPDATE
    // "…or turn off Stealth Mode in Settings": straight to the toggle.
    FailureKind.STEALTH_FAILED -> Remedy.OPEN_VPN_SETTINGS
    FailureKind.PLAN_REQUIRED, FailureKind.QUOTA_EXCEEDED -> Remedy.VIEW_PLANS
    FailureKind.ACCOUNT_RESTRICTED -> Remedy.ASK_REVIEW
    FailureKind.UPDATE_REQUIRED -> Remedy.UPDATE
    // "…Try another location."
    FailureKind.NEVER_ESTABLISHED -> Remedy.CHOOSE_SERVER
    else -> null
}

/**
 * The Connect screen's one message banner (A2-011): its own message first
 * (dismissible), else a kill switch that could not be armed, else the
 * session's Error. Never two.
 */
internal fun homeMessage(state: VpnUiState): String? =
    state.connectError ?: killSwitchWarning(state) ?: (state.vpnState as? VpnState.Error)?.message

/**
 * P2-2: the kill switch could not be armed, said over the states that carry
 * no message of their own: Reconnecting, the re-dial, a switch. Its Error said
 * it first, but the supervisor answers a retryable failure with Reconnecting
 * at once, and the alert is held back while the app is on screen, so a user
 * watching Home never saw it. An Error speaks for itself; Connected ends it.
 */
internal fun killSwitchWarning(state: VpnUiState): String? =
    state.killSwitchNotArmed?.takeIf { state.vpnState !is VpnState.Connected && state.vpnState !is VpnState.Error }

/**
 * The banner's action, or null. None for the kill-switch failure (P3-4):
 * NEVER_ESTABLISHED's "Choose server" is no remedy for a block Android
 * refused, and nothing on Home is.
 */
internal fun homeRemedy(state: VpnUiState): Remedy? {
    if (state.connectError != null || killSwitchWarning(state) != null) return null
    val error = state.vpnState as? VpnState.Error ?: return null
    if (SessionCopy.isKillSwitchNotArmed(error.message)) return null
    // MR-2492: a location the user picked went offline with nothing reachable
    // left in its country. A refusal like any other to the supervisor, but
    // this one is fixed by choosing a server (its sentence says so).
    if (error.message == SessionCopy.SERVER_UNREACHABLE) return Remedy.CHOOSE_SERVER
    val remedy = remedyFor(error.kind)
    // No review button without a link of this site to open.
    if (remedy == Remedy.ASK_REVIEW && ConnectNotices.siteUrl(state.accountRestriction?.appealPath) == null) return null
    return remedy
}
