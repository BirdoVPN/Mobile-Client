package app.birdo.vpn.service

import app.birdo.vpn.data.model.HeartbeatResponse
import app.birdo.vpn.data.repository.ConnectErrorCode
import app.birdo.vpn.data.repository.ConnectRefusalReason
import app.birdo.vpn.shared.model.PlanFeature
import app.birdo.vpn.shared.model.PlanGates
import app.birdo.vpn.shared.model.planHasFeature

/**
 * The session supervisor's decisions, as pure functions.
 *
 * WHY THIS FILE EXISTS. Android's recovery behaviour used to be a handful of
 * flags scattered over VpnManager — a fixed five-attempt loop that gave up
 * for good after ~62 s (A1-001), fired for every Error including a 426 or a
 * plan refusal and for sessions that had never connected (A1-003), retried a
 * server-side revoke into eviction ping-pong (A1-004), and never resumed when
 * the network came back. Each flag was right in isolation; together they had
 * no model anyone could test. iOS solved the same problem with a small pure
 * decision type (TunnelCircuitBreaker) that its host and extension both
 * consult. This is the Android twin: every rule about WHETHER and WHEN to
 * re-dial lives here, with no Android, no coroutines and no I/O, so each row
 * of the table below is a unit test rather than a device session.
 *
 * | Failure                                   | Handling                              |
 * |-------------------------------------------|---------------------------------------|
 * | terminal ([FailureKind.terminal])         | stop now, typed user-facing error     |
 * | a user dial that never reached Connected  | stop, show the error (no auto-retry)  |
 * | offline                                   | wait for the network, then retry now  |
 * | retryable, online                         | capped exponential backoff + jitter   |
 * | retryable budget spent                    | stop in a clear failed state; resume  |
 * |                                           | once after [ReconnectPolicy.TRIP_COOLDOWN_MS] |
 *
 * VpnManager owns the side effects (jobs, intents, the block); this file
 * owns the verdicts.
 */

/**
 * WHY a connection attempt or a live session stopped carrying traffic, as far
 * as recovery is concerned. Carried on [VpnState.Error] so every surface —
 * Home, notification, tile, widget, the supervisor — reads the same verdict
 * instead of re-deriving it from message text.
 */
enum class FailureKind(val terminal: Boolean) {
    /** Offline, timeout, 5xx, rate limit, or an engine hiccup: try again later. */
    TRANSIENT(false),

    /**
     * The tunnel came up and never completed a handshake (probe verdict,
     * connect watchdog, or the stealth transport also failing). A re-dial to
     * the same place rarely helps, so the budget is small.
     */
    NEVER_ESTABLISHED(false),

    /** A handshake happened and later went stale: NAT rebind, node restart, roam. */
    DIED_AFTER_HANDSHAKE(false),

    /**
     * The heartbeat said `valid = false` after the device went longer than the
     * backend's reap window without one (see VpnManager.REAP_WINDOW_MS). The
     * server reaped an idle peer; nothing ended the session on purpose. One
     * automatic re-dial.
     */
    REAPED(false),

    /** `valid = false` while heartbeats were flowing: revoked, or another device took the slot. */
    REVOKED(true),

    /**
     * The heartbeat said "evicted" (WEB-HB): another device of this account
     * connected and took the slot. Never re-dialled on its own — that would
     * evict the other device in turn, the ping-pong of A1-004.
     */
    EVICTED(true),

    /** 401 after the refresh token was rejected. */
    SIGN_IN_REQUIRED(true),

    /** 426: below the backend's support floor. */
    UPDATE_REQUIRED(true),

    /** 402: the plan does not cover this. */
    PLAN_REQUIRED(true),

    /**
     * The heartbeat said the Free plan's monthly data allowance is used and
     * the grace window is over (birdo-web PR #590): the peer is already gone.
     * A plan decision like [PLAN_REQUIRED]: never re-dialled on its own, the
     * block released, "View plans" offered.
     */
    QUOTA_EXCEEDED(true),

    /** Quantum Protection was requested and could not be completed. Fail-closed by design. */
    QUANTUM_FAILED(true),

    /**
     * MR-2597: the server's post-quantum key-confirmation tag does not match
     * this client's key: a regression or tampering between the app and the
     * API, not something turning Quantum Protection off should fix. Never
     * re-dialled, never a classical fallback; the way out is an update
     * ([SessionCopy.PQ_KEY_MISMATCH], Remedy.UPDATE), as on Desktop.
     */
    PQ_KEY_MISMATCH(true),

    /** Stealth Mode was requested and could not start. Fail-closed by design. */
    STEALTH_FAILED(true),

    /**
     * MR-2221: `account_restricted`, new free-plan connections paused until a
     * stated time. Never re-dialled; the block is released like a plan
     * decision, and the banner offers the appeal page.
     */
    ACCOUNT_RESTRICTED(true),

    /** Any other refusal: another 4xx, a local engine or integrity refusal, an incomplete Multi-Hop pair. */
    REFUSED(true),

    /** establish() refused, or VpnService.prepare() says consent is missing. */
    VPN_PERMISSION_REQUIRED(true),

    /** The privacy consent screen has not been accepted, so the app must not contact the backend. */
    SETUP_REQUIRED(true),

    /** onRevoke(): another VPN app took over, or the VPN permission was removed. */
    VPN_TAKEN_OVER(true),
    ;

    companion object {
        /**
         * Classify an API failure by HTTP status. 0 is a transport failure
         * (no response at all) and 503 is what BirdoRepository returns for a
         * refresh that failed transiently — both are worth another try. A 4xx
         * other than 408/429 is the server saying no, and asking again will
         * get the same answer.
         */
        fun fromHttpStatus(code: Int): FailureKind = when (code) {
            401 -> SIGN_IN_REQUIRED
            402 -> PLAN_REQUIRED
            426 -> UPDATE_REQUIRED
            408, 429 -> TRANSIENT
            in 400..499 -> REFUSED
            else -> TRANSIENT
        }

        /**
         * Classify a failed connect: a code the contract marks retryable (the
         * 503s quota_check_unavailable, psk_delivery_unavailable and
         * tunnel_address_unavailable) is [TRANSIENT] whatever status it rode
         * in on, so the supervisor re-dials after the server's wait instead of
         * stopping on a refusal. Anything else, including a code this build
         * does not know, by [status].
         */
        fun forApiError(status: Int, serverCode: ConnectErrorCode): FailureKind =
            if (serverCode.retryable) TRANSIENT else fromHttpStatus(status)

        /**
         * Classify a connect the server refused inside its 200
         * (`success: false`). MR-139: by its typed `refusalReason` — `plan`
         * offers View plans like a 402, `quota_exceeded` is the Free
         * allowance's end — and `quotaExceeded` still ends it whatever the
         * reason says. Any other reason, none, or one newer than this build is
         * [REFUSED], as every refusal without `quotaExceeded` was before.
         */
        fun forRefusal(quotaExceeded: Boolean, refusalReason: String?): FailureKind {
            val reason = ConnectRefusalReason.fromWire(refusalReason)
            return when {
                quotaExceeded || reason == ConnectRefusalReason.QUOTA_EXCEEDED -> QUOTA_EXCEEDED
                reason == ConnectRefusalReason.PLAN -> PLAN_REQUIRED
                reason == ConnectRefusalReason.ACCOUNT_RESTRICTED -> ACCOUNT_RESTRICTED
                else -> REFUSED
            }
        }
    }
}

internal object ReconnectPolicy {

    /**
     * Failures further apart than this do not add up to a streak, so a node
     * that drops once an hour can never accumulate its way to a give-up
     * (iOS TunnelCircuitBreaker.failureWindow).
     */
    const val FAILURE_WINDOW_MS = 10 * 60_000L

    /**
     * How long a spent budget holds before the supervisor tries once more on
     * its own. The last-resort reset: an unattended phone (Always-on, screen
     * off) returns to normal without anyone opening the app, so a wrong trip
     * costs a delay, never a VPN that stays off (iOS tripCooldown).
     */
    const val TRIP_COOLDOWN_MS = 15 * 60_000L

    const val INITIAL_DELAY_MS = 2_000L

    /** Backoff cap. Five minutes keeps a long outage from hammering the API. */
    const val MAX_DELAY_MS = 5 * 60_000L

    /** ±10 %, so a fleet that lost the same node does not re-dial in lockstep. */
    const val JITTER_FRACTION = 0.10

    /**
     * Automatic re-dials allowed for a streak whose latest failure is [kind].
     *
     * A drop after a real handshake or a transport error is what a NAT rebind
     * or a node restart looks like, so it gets the largest budget: with the
     * backoff below, eight attempts span roughly eight and a half minutes.
     * A tunnel that never handshook will not start handshaking because we
     * asked again, so two. A reap gets exactly one fresh /vpn/connect.
     * Offline failures are not counted at all (see [onFailure]).
     */
    fun maxAttempts(kind: FailureKind): Int = when (kind) {
        FailureKind.TRANSIENT, FailureKind.DIED_AFTER_HANDSHAKE -> 8
        FailureKind.NEVER_ESTABLISHED -> 2
        FailureKind.REAPED -> 1
        else -> 0
    }

    /** Who asked for the session, which decides whether it may heal itself. */
    enum class Owner {
        NONE,
        /** A tap in the app, the tile, the widget or a notification action. */
        USER,
        /** A system start: Always-on, a sticky restart, or an app update. */
        HEADLESS,
    }

    data class Session(
        /** Somebody wants the tunnel up. Cleared by a Disconnect, a terminal failure or a user dial that failed. */
        val wantUp: Boolean = false,
        val owner: Owner = Owner.NONE,
        /** This session reached Connected at least once. */
        val established: Boolean = false,
        /** Consecutive counted failures in the current streak. */
        val failures: Int = 0,
        val lastFailureAt: Long = 0L,
        /** When the budget ran out, or null while it has not. */
        val trippedAt: Long? = null,
        /**
         * This streak began with a reap: its one rebuild is the whole budget,
         * so a rebuild that fails gives up instead of retrying under the
         * failure's own (larger) budget (WEB-HB's client table).
         */
        val reapStreak: Boolean = false,
        /**
         * The one re-dial the cooldown allows (REVIEW-AND-011): a failure now
         * gives up again at once instead of starting a fresh eight-attempt
         * streak, which re-armed the block for ~8.5 min every 15 min.
         */
        val lastChance: Boolean = false,
    ) {
        /**
         * A user dial that never connected does NOT heal itself: the user is
         * looking at the error, and a retry loop would overwrite it (A1-003).
         * A session that was up, or one the system owns, does.
         */
        val mayAutoRetry: Boolean
            get() = wantUp && (established || owner == Owner.HEADLESS)

        fun connected(): Session = copy(
            established = true,
            failures = 0,
            lastFailureAt = 0L,
            trippedAt = null,
            lastChance = false,
            reapStreak = false,
        )

        companion object {
            val IDLE = Session()
            fun userDial(): Session = Session(wantUp = true, owner = Owner.USER)
            fun headless(): Session = Session(wantUp = true, owner = Owner.HEADLESS)
        }
    }

    enum class GiveUpReason {
        /** Nobody wants the session (a Disconnect already landed). Nothing to do. */
        NOT_WANTED,
        /** [FailureKind.terminal]: asking again gets the same answer. */
        TERMINAL,
        /** A user dial that never reached Connected. */
        NEVER_CONNECTED,
        /** The retryable budget for this streak is spent. */
        BUDGET_EXHAUSTED,
    }

    sealed interface Decision {
        /** Re-dial after [delayMs]. [attempt] is 1-based within the streak. */
        data class Retry(val attempt: Int, val delayMs: Long) : Decision

        /** Offline: do not spend budget; re-dial the moment the network returns. */
        data object WaitForNetwork : Decision

        data class GiveUp(val reason: GiveUpReason, val kind: FailureKind, val attempts: Int) : Decision
    }

    data class Outcome(val session: Session, val decision: Decision)

    /**
     * Fold one failure into [session] and decide what happens next.
     *
     * @param online what the network monitor says right now. An offline
     *   failure is not evidence against the server, so it neither counts nor
     *   backs off: the supervisor waits and re-dials on the online edge.
     * @param jitter a value in [-1, 1]; injected so tests are deterministic.
     */
    fun onFailure(
        session: Session,
        kind: FailureKind,
        online: Boolean,
        nowMs: Long,
        jitter: Double,
    ): Outcome {
        if (!session.wantUp) {
            return Outcome(session, Decision.GiveUp(GiveUpReason.NOT_WANTED, kind, session.failures))
        }
        if (kind.terminal) {
            return Outcome(
                session.copy(wantUp = false),
                Decision.GiveUp(GiveUpReason.TERMINAL, kind, session.failures),
            )
        }
        if (!session.mayAutoRetry) {
            return Outcome(
                session.copy(wantUp = false),
                Decision.GiveUp(GiveUpReason.NEVER_CONNECTED, kind, session.failures),
            )
        }
        if (!online) return Outcome(session, Decision.WaitForNetwork)
        if (session.lastChance) {
            return Outcome(
                session.copy(failures = 1, lastFailureAt = nowMs, trippedAt = nowMs, lastChance = false),
                Decision.GiveUp(GiveUpReason.BUDGET_EXHAUSTED, kind, 1),
            )
        }

        val continues = session.failures > 0 && nowMs - session.lastFailureAt <= FAILURE_WINDOW_MS
        val failures = if (continues) session.failures + 1 else 1
        val reapStreak = kind == FailureKind.REAPED || (continues && session.reapStreak)
        // Judged by the budget of the MOST RECENT kind, as on iOS: a streak
        // that degrades into never-handshaking stops at that kind's smaller
        // budget instead of riding the larger one it started with. A streak a
        // reap began keeps the reap's budget whatever its rebuild fails with.
        val budget = if (reapStreak) maxAttempts(FailureKind.REAPED) else maxAttempts(kind)
        if (failures > budget) {
            return Outcome(
                session.copy(failures = failures, lastFailureAt = nowMs, trippedAt = nowMs, reapStreak = reapStreak),
                Decision.GiveUp(GiveUpReason.BUDGET_EXHAUSTED, kind, failures - 1),
            )
        }
        return Outcome(
            session.copy(failures = failures, lastFailureAt = nowMs, reapStreak = reapStreak),
            Decision.Retry(attempt = failures, delayMs = backoffMs(failures, jitter)),
        )
    }

    /** 2 s, 4 s, 8 s … capped at [MAX_DELAY_MS], ±[JITTER_FRACTION]. */
    fun backoffMs(attempt: Int, jitter: Double): Long {
        val exponent = (attempt - 1).coerceIn(0, 20)
        return jittered((INITIAL_DELAY_MS shl exponent).coerceAtMost(MAX_DELAY_MS), jitter)
    }

    /** [baseMs] ±[JITTER_FRACTION]; [jitter] in [-1, 1]. */
    fun jittered(baseMs: Long, jitter: Double): Long =
        (baseMs * (1.0 + JITTER_FRACTION * jitter.coerceIn(-1.0, 1.0))).toLong()

    /**
     * After the [TRIP_COOLDOWN_MS] cooldown: ONE more re-dial, keeping who
     * owns the session. If it fails the supervisor gives up again and waits
     * another cooldown; if it connects, [Session.connected] starts over.
     */
    fun afterCooldown(session: Session): Session =
        session.copy(failures = 0, lastFailureAt = 0L, trippedAt = null, lastChance = true)
}

/**
 * A1-033: when the client may ask Play Integrity for a token.
 *
 * Only on a user-initiated FRESH dial with nothing blocked. A re-dial, a
 * switch, a settings reapply or a fallback runs behind the kill-switch block
 * (or over a session that is up): Play services run in their own process and
 * cannot pass the block, so the dial used to wait out Play's own timeout with
 * the device fully blocked. Attestation is a property of the install, checked
 * until it has worked once (PlayIntegrityManager), so skipping it here costs
 * nothing.
 */
internal object AttestationPolicy {
    fun mayAttest(priorWasLive: Boolean, blockActive: Boolean, automatic: Boolean): Boolean =
        !priorWasLive && !blockActive && !automatic
}

/**
 * Stealth: what a dial ASKS for, and what the service does with the answer.
 *
 * Pre-existing on main since 2026-07-28 (review of #463, P1): a user whose
 * plan lost Stealth kept the stored setting (nothing clears it), so every
 * dial asked for it; the backend connects such a request WITHOUT Stealth
 * (stealthEnabled = false, stealthUnavailableReason = "entitlement") rather
 * than refusing; and the service's requested-vs-granted guard, reading the
 * raw setting, then refused EVERY connect with a terminal STEALTH_FAILED —
 * while Settings showed the toggle OFF and locked, so there was nothing to
 * turn off.
 *
 * What a dial asks for is the stored setting, as it always was; what
 * changed is that the SERVER decides entitlement and the client acts on its
 * answer. A plan-gated request (the first fix) was dropped on review: the
 * client's view of the plan (lastKnownPlan, written only when the app loads
 * the subscription) can be stale, and stale in the upgrade direction it
 * withheld a feature the user had just paid for — direct, with no notice —
 * while an unknown plan name could only be guessed at. The server is the one
 * fresh authority, and its "entitlement" answer is no longer fatal here
 * ([Transport.DIRECT_NOT_IN_PLAN]: connect direct, say so on Home), so
 * asking costs a downgraded user nothing but the notice. Clearing the setting
 * on a downgrade was rejected too: the choice would not come back on a
 * re-upgrade, and it needs an HMAC-signed write from a background dial.
 */
internal object StealthPolicy {
    /** The backend's stealthUnavailableReason for a plan without Stealth. */
    const val UNAVAILABLE_ENTITLEMENT = "entitlement"

    /**
     * Whether the Settings toggle is offered: Stealth as the plan table gives
     * it (MR-1517) — the server's `features.<PLAN>.stealthMode` from [gates]
     * when it said, else OPERATIVE and above. While the plan is not loaded it
     * is: showing OFF-and-locked then told every paying user, on every cold
     * start, that they had lost Stealth. A toggle a plan does not cover costs
     * nothing to show now — the server answers a request it does not cover
     * with a direct connection and a notice.
     */
    fun toggleUnlocked(plan: String?, gates: PlanGates?): Boolean {
        val known = plan?.takeIf { it.isNotBlank() } ?: return true
        return planHasFeature(known, gates, PlanFeature.STEALTH_MODE) == true
    }

    /** How the Settings row draws: what it shows, and whether a tap goes to the upgrade flow instead. */
    data class ToggleRow(val checked: Boolean, val locked: Boolean)

    /**
     * Lock only the ON direction. A downgrade leaves the stored setting on,
     * and the row used to draw it OFF and locked: the setting could not be
     * cleared, so Home's "not in your plan" notice came back on every connect
     * and every switch took the legacy teardown. Shown as it is stored, the
     * user can turn it off; only turning it on needs the plan.
     */
    fun toggleRow(stored: Boolean, unlocked: Boolean): ToggleRow = when {
        unlocked -> ToggleRow(checked = stored, locked = false)
        stored -> ToggleRow(checked = true, locked = false)
        else -> ToggleRow(checked = false, locked = true)
    }

    enum class Transport {
        /** Granted with an endpoint: run Xray. */
        STEALTH,
        /** Not asked for (a fallback grant without an endpoint included): plain WireGuard. */
        DIRECT,
        /** Asked for, refused for the plan: plain WireGuard, and the user is told. */
        DIRECT_NOT_IN_PLAN,
        /** Asked for and not granted for any other reason: refuse, fail-closed. */
        REFUSE_NOT_GRANTED,
        /** Granted with nowhere to run it: refuse, fail-closed. */
        REFUSE_NO_ENDPOINT,
    }

    /** The service's verdict, against what THIS dial [requested] — never the raw setting. */
    fun transport(requested: Boolean, granted: Boolean, xrayEndpoint: String?, unavailableReason: String?): Transport =
        when {
            granted && xrayEndpoint != null -> Transport.STEALTH
            !requested -> Transport.DIRECT
            !granted && unavailableReason == UNAVAILABLE_ENTITLEMENT -> Transport.DIRECT_NOT_IN_PLAN
            !granted -> Transport.REFUSE_NOT_GRANTED
            else -> Transport.REFUSE_NO_ENDPOINT
        }
}

/**
 * A1-031: what proves "Stealth works on this network": a session that reached
 * Connected over the stealth transport — not a /connect reply that granted it.
 */
internal object StealthPreference {
    fun provenBy(state: VpnState, stealthActive: Boolean): Boolean = state is VpnState.Connected && stealthActive
}

/**
 * What a heartbeat reply means for the session (WEB-HB's client table).
 *
 * birdo-web now says WHY a key is no longer valid, in `reason`. Absent (an
 * older backend) or unknown, the answer is exactly today's: phase A's
 * inference from the gap since the last good beat. Present, it decides:
 *
 * | reason | the client |
 * |---|---|
 * | ok | nothing |
 * | server_offline, valid | today (the node is draining; the session lives) |
 * | server_offline, invalid | re-dial a DIFFERENT server, fail-closed meanwhile |
 * | revoked | stop, no retry (the owner rule) |
 * | evicted | stop, never re-dial, say another device took the slot |
 * | reaped | one quiet rebuild behind the block (the reap budget) |
 * | not_found | last good beat >= 5 min ago: reaped; else revoked |
 */
internal object HeartbeatPolicy {

    enum class Verdict { ALIVE, REAPED, REVOKED, EVICTED, SERVER_GONE, QUOTA_EXCEEDED }

    /** birdo-web's stale-key reap (cleanup.service.ts); the heartbeat runs on awake time only. */
    const val REAP_WINDOW_MS = 5 * 60_000L

    fun verdict(
        valid: Boolean,
        reason: String?,
        sinceLastOkMs: Long,
        quotaExceeded: Boolean = false,
    ): Verdict = when {
        // birdo-web PR #590: past the grace window the peer is removed. Read
        // from either field, so a reply that carries only one of them still
        // ends the session as a plan decision rather than as a revoke.
        !valid && (reason == "quota_exceeded" || quotaExceeded) -> Verdict.QUOTA_EXCEEDED
        else -> byReason(valid, reason, sinceLastOkMs)
    }

    private fun byReason(valid: Boolean, reason: String?, sinceLastOkMs: Long): Verdict = when (reason) {
        "ok" -> Verdict.ALIVE
        "server_offline" -> if (valid) Verdict.ALIVE else Verdict.SERVER_GONE
        "revoked" -> Verdict.REVOKED
        "evicted" -> Verdict.EVICTED
        "reaped" -> Verdict.REAPED
        "not_found" -> inferred(sinceLastOkMs)
        // Absent or a reason this build does not know: today's handling.
        else -> if (valid) Verdict.ALIVE else inferred(sinceLastOkMs)
    }

    /**
     * Phase A's inference, and WEB-HB's not_found rule: a key gone after the
     * device went longer than the reap window without a good beat was reaped
     * while it slept; one gone while beats were flowing was ended on purpose.
     */
    private fun inferred(sinceLastOkMs: Long): Verdict =
        if (sinceLastOkMs >= REAP_WINDOW_MS) Verdict.REAPED else Verdict.REVOKED

    /**
     * REVIEW-AND2-001: the answer to the ONE heartbeat VpnManager sends around
     * the tunnel, before it re-dials, for the key of an established session
     * the dead-tunnel check declared dead.
     *
     * Since D-6 the beats ride the tunnel, and every server-side end of a key —
     * an eviction, a revoke, a drain, the Free allowance's end — takes the
     * WireGuard peer off its node before it answers. So none of those replies
     * ever came back on the live path: the tunnel only went quiet, and the
     * re-dial that followed evicted the other device in turn (A1-004's
     * ping-pong), undid a remote Disconnect, or walked into the quota refusal
     * fully blocked. Asked off the tunnel, the server can say why. Where a dead
     * tunnel changes the meaning, this differs from [verdict]:
     *
     * | reply | verdict |
     * |---|---|
     * | none: transport failure, timeout, an HTTP error | ALIVE (re-dial, as before) |
     * | quota_exceeded | QUOTA_EXCEEDED |
     * | evicted, revoked | EVICTED, REVOKED |
     * | reaped, not_found | REAPED (re-dial: a key ended on purpose says so; here not_found is a lost record) |
     * | server_offline, or a live key on a node that is not online | SERVER_GONE (another server: the connect gate refuses a node that is not online) |
     * | ok, or a live key | ALIVE (re-dial) |
     * | no reason (a backend before WEB-HB), not valid | [verdict]'s inference from the last good beat |
     */
    fun forDeadTunnel(reply: HeartbeatResponse?, sinceLastOkMs: Long): Verdict = when {
        reply == null -> Verdict.ALIVE
        !reply.valid && (reply.reason == "quota_exceeded" || reply.quotaExceeded) -> Verdict.QUOTA_EXCEEDED
        reply.reason == "evicted" -> Verdict.EVICTED
        reply.reason == "revoked" -> Verdict.REVOKED
        reply.reason == "reaped" || reply.reason == "not_found" -> Verdict.REAPED
        reply.reason == "server_offline" -> Verdict.SERVER_GONE
        reply.valid -> if (reply.serverOnline) Verdict.ALIVE else Verdict.SERVER_GONE
        else -> verdict(valid = false, reason = reply.reason, sinceLastOkMs = sinceLastOkMs)
    }
}

/**
 * The Free plan's grace window (birdo-web PR #590): the allowance is used and
 * the session ends in [minutesLeft] minutes, or soon when the server did not
 * say when. Shown as a notice; the session is untouched until it ends.
 */
data class QuotaGrace(val minutesLeft: Int?)

internal object QuotaPolicy {

    /**
     * The grace notice a heartbeat reply asks for, or null. The server's
     * seconds-remaining wins (its clock, not ours); the end instant is the
     * fallback; minutes are rounded up so "ends in 0 min" is never said.
     */
    fun grace(
        valid: Boolean,
        quotaExceeded: Boolean,
        secondsRemaining: Long?,
        endsAtIso: String?,
        nowEpochMs: Long,
    ): QuotaGrace? {
        if (!valid || !quotaExceeded) return null
        val seconds = secondsRemaining
            ?: endsAtIso?.let { iso ->
                runCatching { (java.time.Instant.parse(iso).toEpochMilli() - nowEpochMs) / 1000 }.getOrNull()
            }
            ?: return QuotaGrace(minutesLeft = null)
        return QuotaGrace(minutesLeft = ((seconds.coerceAtLeast(1) + 59) / 60).toInt())
    }
}

/**
 * What a system start (not a tap) of BirdoVpnService should do.
 *
 * Three starts reach the service without an app request behind them:
 *  - [STICKY_RESTART]: `intent == null`, the platform re-creating a
 *    START_STICKY service after the process was killed;
 *  - [ALWAYS_ON]: `VpnService.SERVICE_INTERFACE`, sent by the platform for
 *    Always-on VPN at boot, on user unlock and when the setting changes
 *    (AOSP Vpn.startAlwaysOnVpn: startService after a 60 s power allowlist);
 *  - [PACKAGE_REPLACED]: BirdoVpnService.ACTION_HEADLESS_CONNECT from
 *    PackageReplacedReceiver after an app update killed the process;
 *  - [PROCESS_RESTART]: BirdoVpnService.ACTION_RESUME_SESSION from BirdoApp
 *    when its process starts and finds the session down.
 */
enum class SystemStartKind {
    STICKY_RESTART,
    ALWAYS_ON,
    PACKAGE_REPLACED,

    /**
     * BirdoApp found, when its process started (the user opened the app, the
     * widget or the tile woke it), a session the user wanted and no service:
     * the previous process died — a crash, a low-memory kill — and Android
     * did not restart the service. Seen live on API 35 (2026-09-30): no
     * restart after `am crash` or `kill -9`, the device unprotected, and the
     * dead service's "Protected" notification still showing. The same start
     * follows a reboot or a Force stop, whose intent survives too: a restore
     * at the next process start, documented as such (REVIEW-AND2-005).
     */
    PROCESS_RESTART,
}

internal object SystemStartPolicy {

    data class Plan(
        /** Arm the blocking interface before anything else. */
        val armBlock: Boolean,
        /** Hand VpnManager a headless connect. */
        val connect: Boolean,
        /** Why the session cannot come up without the user, or null. */
        val actionNeeded: FailureKind?,
    ) {
        /** Nothing to hold and nothing to do: stop without a trace. */
        val idle: Boolean get() = !armBlock && !connect && actionNeeded == null
    }

    /**
     * @param sessionShouldBeUp the persisted user intent (AppPreferences).
     * @param alwaysOn `VpnService.isAlwaysOn()`: the user chose Always-on VPN
     *   for this app, which is itself an intent to be up.
     * @param lockdown `VpnService.isLockdownEnabled()`: Android blocks every
     *   packet without a VPN anyway, so arming our own block costs nothing and
     *   keeps the notification honest.
     */
    fun plan(
        kind: SystemStartKind,
        sessionShouldBeUp: Boolean,
        alwaysOn: Boolean,
        lockdown: Boolean,
        killSwitchPref: Boolean,
        signedIn: Boolean,
        consentAccepted: Boolean,
        vpnPermissionGranted: Boolean,
    ): Plan {
        val wantUp = sessionShouldBeUp || alwaysOn || kind == SystemStartKind.ALWAYS_ON
        // Without VPN consent neither a block nor a tunnel can be established
        // (establish() returns null), so the only honest move is to say so.
        if (!vpnPermissionGranted) {
            return Plan(
                armBlock = false,
                connect = false,
                actionNeeded = if (wantUp) FailureKind.VPN_PERMISSION_REQUIRED else null,
            )
        }
        // Block only for a session somebody actually wants. A sticky restart
        // used to arm whenever the kill switch was on, and a service left
        // foreground after a failed user dial then came back after a process
        // kill as a full block nobody asked for, with no alert
        // (REVIEW-AND-004).
        val armBlock = (killSwitchPref || lockdown) && wantUp
        val actionNeeded = when {
            !wantUp -> null
            // Audit D-12: no request to the backend before the privacy
            // consent screen has been accepted, even a headless one.
            !consentAccepted -> FailureKind.SETUP_REQUIRED
            !signedIn -> FailureKind.SIGN_IN_REQUIRED
            else -> null
        }
        return Plan(
            armBlock = armBlock,
            connect = wantUp && actionNeeded == null,
            actionNeeded = actionNeeded,
        )
    }

    /**
     * Whether a starting app process must bring the session back itself
     * ([SystemStartKind.PROCESS_RESTART]): the user wanted it up and no
     * service is running in this process to hold it — after a crash, and
     * equally after a reboot or a Force stop (README.md, Always-on VPN).
     */
    fun resumeOnProcessStart(sessionShouldBeUp: Boolean, serviceRunning: Boolean): Boolean =
        sessionShouldBeUp && !serviceRunning
}

/**
 * The user-facing sentences the supervisor publishes, in one place so the
 * notification, Home and the tests quote the same text. Wording follows the
 * canonical vocabulary in the 2026-09-30 parity audit (P1-parity.md).
 */
internal object SessionCopy {
    const val SESSION_EXPIRED = "Your session has expired. Sign in again."
    const val UPDATE_REQUIRED = "This version of BirdoVPN is no longer supported. Update to keep connecting."
    const val RATE_LIMITED = "Too many attempts. Please wait a moment."
    const val REVOKED = "Connection has been revoked. Please reconnect."
    /** The heartbeat said "evicted" (WEB-HB's canonical sentence). */
    const val EVICTED =
        "Another device on your account connected, so this one was disconnected. Tap Connect to take it back."
    /**
     * The heartbeat said the server went away for good ("server_offline",
     * valid = false), and the client chose it: it moves (MR-2492). Never for
     * a location the user picked, see [serverOffline].
     */
    const val SERVER_OFFLINE = "This server went offline. Reconnecting to another location…"
    const val MULTI_HOP_ROUTE_OFFLINE =
        "A server on your Multi-Hop route went offline. Choose another entry or exit."

    /**
     * MR-2492 round 2: what a location the user picked hears while the app
     * finds out whether another server in its country can take over. It may
     * not move at all, so nothing here promises a move. iOS's words for the
     * same wait (RelayRecovery.checkingNetwork, Mobile #645).
     */
    const val CHECKING_CONNECTION = "Checking the connection…"

    /**
     * MR-2492 round 2: what the server-offline teardown says, by who chose
     * the server. "Another location" only for the client's own pick, which
     * may move anywhere; a location the user picked hears [CHECKING_CONNECTION].
     */
    fun serverOffline(pickedBy: SelectionOrigin): String =
        if (pickedBy == SelectionOrigin.AUTOMATIC) SERVER_OFFLINE else CHECKING_CONNECTION

    /**
     * MR-2492: the server went offline and nothing reachable is left to move
     * to: a location the user picked has no other server in its country (it
     * never leaves its country without a tap), or the server is no longer
     * listed at all. Home offers Choose server beside it (homeRemedy). The
     * call to action is Desktop #464's. When nothing the plan can use is left
     * anywhere, it is [NO_SERVERS] instead (review round 2).
     * Owner wording sign-off pending; this is the one place the sentence lives.
     */
    const val SERVER_UNREACHABLE = "This server isn't reachable right now. Choose a server to connect."

    /**
     * MR-2595: the one retry after a server never answered its first
     * handshake stays in the country: always so for a location the user
     * picked, and for a server the client chose whose retry found one there.
     * Desktop #470's sentence, word for word.
     */
    const val RELAY_RETRY_SAME_COUNTRY =
        "That server didn't answer, so BirdoVPN is trying another server in the same country."

    /** MR-2595: the same, for a server the client chose whose retry goes abroad (Desktop #470). */
    const val RELAY_RETRY_ANYWHERE =
        "That server didn't answer, so BirdoVPN is trying the best other server, which may be in another country."

    /**
     * MR-2595: Home's notice while the one retry runs, from who chose the
     * server that did not answer and how far the retry goes (classes, never a
     * server). A location the user picked only ever moves inside its country,
     * and so does a retry that stays in its city or country; only the client's
     * pick that goes abroad hears that it MAY be another country. Desktop's
     * relayRetryCopy, decision for decision.
     */
    fun relayRetry(origin: SelectionOrigin, reach: RelayRetry.Reach): String =
        if (origin == SelectionOrigin.USER || reach != RelayRetry.Reach.OTHER_COUNTRY) {
            RELAY_RETRY_SAME_COUNTRY
        } else {
            RELAY_RETRY_ANYWHERE
        }
    const val REAPED = "The server dropped this connection while the device was idle. Reconnecting…"
    const val NO_TUNNEL = "Couldn't establish a secure tunnel to this server. Try another location."
    const val QUANTUM_FAILED =
        "Quantum-protected handshake failed. Not connecting, because continuing would fall back to " +
            "weaker encryption. Try again, or turn off Quantum Protection in Settings to connect without it."
    /**
     * MR-2597 review L1: a key-confirmation mismatch. Desktop-Client #476's
     * shipped sentence, verbatim (`src/lib/errors.ts` PQ_KEY_MISMATCH_COPY,
     * action `update`). Unlike [QUANTUM_FAILED] it never suggests turning
     * Quantum Protection off: a mismatch is the wrong moment to downgrade.
     * iOS shows the same sentence (PQFailure.keyMismatchCopy).
     */
    const val PQ_KEY_MISMATCH =
        "Security handshake mismatch: BirdoVPN and the server didn't agree on the quantum-protected " +
            "key, so BirdoVPN didn't connect. Update BirdoVPN to the latest version. If that doesn't " +
            "help, contact support."
    /**
     * Fail-closed, so it has to name the way out, as [QUANTUM_FAILED] does: a
     * node that cannot run Stealth refuses every connect until the user
     * changes location or turns the feature off.
     */
    const val STEALTH_FAILED =
        "Stealth Mode couldn't start. Not connecting, so your traffic isn't sent unprotected. " +
            "Try again, choose another location, or turn off Stealth Mode in Settings to connect without it."
    const val VPN_PERMISSION = "BirdoVPN needs VPN permission to connect."

    /** Asked for Stealth, connected without it because the plan does not include it (StealthPolicy). */
    const val STEALTH_NOT_IN_PLAN = "Stealth Mode isn't included in your plan, so this connection isn't disguised."
    const val SETUP_REQUIRED = "Open BirdoVPN to finish setting up before it can connect."
    const val VPN_TAKEN_OVER =
        "Android turned BirdoVPN off: another VPN app took over, or VPN permission was removed."
    const val INCOMPLETE_MULTI_HOP =
        "Multi-Hop is on but no entry/exit pair is selected. Choose both, or turn Multi-Hop off."
    const val STILL_BLOCKED = "The kill switch is blocking traffic until you reconnect or disconnect."

    /**
     * The kill switch is on and its block could not be armed
     * (P1-dk-killswitch-establish-failure-silent). Published in place of the
     * failure path's own Error, which would otherwise claim the usual story.
     * Use [killSwitchNotArmed], which picks this or the lockdown variant.
     */
    const val KILL_SWITCH_NOT_ARMED = "Kill switch could not be armed — traffic is NOT protected"

    /** What a give-up says about the traffic: the app's own block is released... */
    const val TRAFFIC_RELEASED = "Traffic is no longer being blocked."

    /** ...but Android's lockdown, when it is on, still blocks (the app cannot release it). */
    const val LOCKDOWN_STILL_BLOCKING = "Android's Block connections without VPN setting is still blocking traffic."

    /**
     * The same failure under Android's "Block connections without VPN": the
     * OS is still blocking, so "traffic is NOT protected" would be false
     * (REVIEW-AND-005's rule, as for the give-up copy).
     */
    const val KILL_SWITCH_NOT_ARMED_LOCKDOWN = "Kill switch could not be armed. $LOCKDOWN_STILL_BLOCKING"

    /** What to say when the block could not be armed, [lockdown] being Android's own block. */
    fun killSwitchNotArmed(lockdown: Boolean): String =
        if (lockdown) KILL_SWITCH_NOT_ARMED_LOCKDOWN else KILL_SWITCH_NOT_ARMED

    /** Whether [message] is the not-armed sentence, either variant. */
    fun isKillSwitchNotArmed(message: String): Boolean =
        message == KILL_SWITCH_NOT_ARMED || message == KILL_SWITCH_NOT_ARMED_LOCKDOWN

    /** Whether [message] already says whether traffic is blocked, so nothing may append a second claim. */
    fun speaksForTraffic(message: String): Boolean =
        message.contains(TRAFFIC_RELEASED) || message.contains(LOCKDOWN_STILL_BLOCKING) ||
            message.contains(KILL_SWITCH_NOT_ARMED)
    const val STOPPED_UNEXPECTEDLY = "BirdoVPN could not restart its connection. Open BirdoVPN to reconnect."

    /**
     * The local tunnel engine failed (the service would not start, wg-go
     * crashed, its sockets could not be protected). Never the exception's own
     * text: that is a stack-trace fragment, not something a user can act on
     * (A2-001's rule, applied to the engine).
     */
    const val ENGINE_FAILED = "BirdoVPN couldn't start its secure tunnel. Please try again."

    /** A1-034: a live switch that did not happen; the session did not move. */
    const val SWITCH_KEPT_PREVIOUS = "Couldn't switch. You're still connected to your previous location."
    const val STILL_ON_PREVIOUS = "You're still connected to your previous location."

    /**
     * REVIEW-AND2-012: a settings change (MTU, DNS, split tunnelling, Quantum)
     * that could not be applied in place. No switch was asked for, so the
     * switch sentence ("your previous location") misread it.
     */
    const val SETTINGS_KEPT_PREVIOUS = "Couldn't apply the change. Your connection is unchanged."
    const val CONNECTION_UNCHANGED = "Your connection is unchanged."

    /**
     * What a rebuild that kept the live session says: [why] when there is a
     * reason worth giving, and which kind of change did not happen.
     */
    fun keptSession(why: String?, settingsChange: Boolean): String = when {
        why != null -> "$why ${if (settingsChange) CONNECTION_UNCHANGED else STILL_ON_PREVIOUS}"
        settingsChange -> SETTINGS_KEPT_PREVIOUS
        else -> SWITCH_KEPT_PREVIOUS
    }

    /**
     * A1-034: the new peer never answered AFTER the swap, and Android cannot
     * swap the previous session back (its key is gone from memory by design).
     * Failed closed, and said so — iOS #354's rule.
     */
    fun switchFailedClosed(killSwitch: Boolean): String = if (killSwitch) {
        "That server didn't answer, and the switch couldn't be undone. Traffic stays blocked until you " +
            "reconnect or disconnect."
    } else {
        "That server didn't answer, and the switch couldn't be undone. You're not connected. Tap Connect to try again."
    }

    /** A release build refuses to connect while a debugger is attached (it could read the keys). */
    const val DEBUGGER_ATTACHED = "BirdoVPN won't connect while a debugger is attached to it."

    /** A native library failed its integrity check (a repackaged APK). */
    const val INTEGRITY_FAILED =
        "This copy of BirdoVPN failed its integrity check. Reinstall BirdoVPN from the store you got it from."

    /** The server sent a connection setup that does not validate (REVIEW-AND-006). */
    const val BAD_SERVER_CONFIG = "The server sent a connection setup BirdoVPN can't use. Try another location."

    /** Quick connect found no server this plan can use. */
    const val NO_SERVERS = "No server is available for your plan right now. Try again in a moment."

    /** A settings reapply that threw before it could rebuild. */
    const val SETTINGS_NOT_APPLIED = "Couldn't apply your settings. Please try again."

    /**
     * A tunnel setup that threw: a configuration the server sent that does not
     * validate is a refusal (asking again gets the same answer); anything
     * else is the engine, worth another try. The exception's own text is
     * never the message: it quotes endpoints and stack fragments
     * (REVIEW-AND-006).
     */
    fun forSetupFailure(e: Throwable): Pair<String, FailureKind> = when (e) {
        is IllegalArgumentException, is IllegalStateException, is com.wireguard.config.BadConfigException ->
            BAD_SERVER_CONFIG to FailureKind.REFUSED
        else -> ENGINE_FAILED to FailureKind.TRANSIENT
    }

    /** Every network is held behind a sign-in page (hotel, airport Wi-Fi): A1-026. */
    const val CAPTIVE_PORTAL = "This Wi-Fi network needs you to sign in first. Sign in, then connect."

    /** Why a system start cannot bring the session up without the user. */
    fun actionNeeded(kind: FailureKind): String = when (kind) {
        FailureKind.SIGN_IN_REQUIRED -> SESSION_EXPIRED
        FailureKind.SETUP_REQUIRED -> SETUP_REQUIRED
        FailureKind.VPN_PERMISSION_REQUIRED -> VPN_PERMISSION
        else -> NO_TUNNEL
    }

    /**
     * The give-up explanation, iOS TunnelCircuitBreaker.userMessage by
     * failure kind (P1-parity-020). It says what stopped and what the user can
     * do. The middle sentence is the Android truth: the app's own block is
     * released when the supervisor gives up, but Android's "Block connections
     * without VPN" keeps blocking, and saying otherwise would be a false claim
     * about the user's traffic.
     */
    fun giveUp(kind: FailureKind, attempts: Int, lockdown: Boolean): String {
        val plural = if (attempts == 1) "attempt" else "attempts"
        val traffic = if (lockdown) LOCKDOWN_STILL_BLOCKING else TRAFFIC_RELEASED
        return when (kind) {
            FailureKind.NEVER_ESTABLISHED ->
                "BirdoVPN stopped reconnecting after $attempts $plural: the tunnel came up but never " +
                    "reached this server, so no traffic could pass. $traffic Try a different location, " +
                    "or a different network."
            FailureKind.REAPED, FailureKind.REVOKED ->
                "BirdoVPN stopped reconnecting: the server ended this connection (it may have been " +
                    "revoked, or claimed by another device). $traffic Tap Connect to start a new session."
            else ->
                "BirdoVPN stopped reconnecting after $attempts $plural: the connection to this server " +
                    "keeps dropping. $traffic Tap Connect to retry, or pick another location."
        }
    }

    /** The message for an API refusal, by status; falls back to the server's own (sanitised) text. */
    fun forApiError(code: Int, serverMessage: String): String = when (code) {
        401 -> SESSION_EXPIRED
        426 -> UPDATE_REQUIRED
        429 -> RATE_LIMITED
        else -> serverMessage
    }
}

/**
 * What a one-tap surface — the Quick Settings tile, the home-screen widget —
 * does when tapped. Both used to decide on the SERVICE's state, which stays
 * Disconnected for the whole API phase of a dial, so a second tap started a
 * second dial (A1-021); and the widget only ever opened the app while saying
 * "Tap to connect" (A2-014). One decision, on VpnManager's state, for both.
 */
internal object QuickToggle {

    enum class Action {
        CONNECT,
        /** Disconnect, cancel a dial, or release the kill-switch block. */
        DISCONNECT,
        /** Needs the app: signed out, or the VPN permission prompt. */
        OPEN_APP,
        /** Nothing to do: mid-disconnect, or the tap's own connect is already under way ([joinsResume]). */
        NONE,
    }

    /**
     * @param consentAccepted the CURRENT privacy consent. Without it nothing may
     *   reach the backend (audit D-12), and a widget or tile tap after a
     *   consent-version bump used to send /vpn/connect before the user had seen
     *   the new text (REVIEW-AND-010). Stopping is always allowed.
     * @param joinsResume this tap started the process whose resume is still
     *   connecting (VpnManager.claimTapForResume, REVIEW-AND2-004): it meant
     *   "connect", and that is happening. Read as anything else, the tile's
     *   tap disconnected the very session it had just brought back.
     */
    fun decide(
        state: VpnState,
        killSwitchActive: Boolean,
        signedIn: Boolean,
        vpnPermissionGranted: Boolean,
        consentAccepted: Boolean,
        joinsResume: Boolean,
    ): Action = when {
        joinsResume -> Action.NONE
        state is VpnState.Disconnecting -> Action.NONE
        state is VpnState.Connected || state.isConnectingPhase || state is VpnState.Reconnecting ->
            Action.DISCONNECT
        // Blocked with nothing connecting: the tap is the way out of the block.
        killSwitchActive -> Action.DISCONNECT
        !signedIn || !vpnPermissionGranted || !consentAccepted -> Action.OPEN_APP
        else -> Action.CONNECT
    }

    /**
     * How long after a process-start resume began its dial a tap may still be
     * the one that started the process. The tap's delivery and the resume both
     * follow the same process start (Application.onCreate, then the service's
     * start and the tile's bind or the widget's broadcast), so in practice the
     * gap is well under a second; the bound is what keeps a later, deliberate
     * tap from being swallowed.
     */
    const val RESUME_TAP_WINDOW_MS = 5_000L

    /**
     * REVIEW-AND2-004: a tap joins a process-start resume when it is the
     * resume's own dial that is still connecting ([sameDial]: nothing newer
     * took over), and it began at most [RESUME_TAP_WINDOW_MS] ago. Once the
     * session is up, or it failed, the tap acts on what the user sees.
     */
    fun joinsResume(resumeAgeMs: Long, sameDial: Boolean, state: VpnState): Boolean =
        sameDial && resumeAgeMs in 0..RESUME_TAP_WINDOW_MS &&
            (state.isConnectingPhase || state is VpnState.Reconnecting)

    /** What CONNECT dials, given the Multi-Hop decision and the cached plan. */
    sealed interface ConnectPlan {
        data class MultiHop(val entryNodeId: String, val exitNodeId: String) : ConnectPlan
        /** VpnManager.connectPreferred: the last server, else the best one. */
        data class Preferred(val multiHopEntitled: Boolean) : ConnectPlan
        /** Refuse to guess; the app has a live subscription and somewhere to show an error. */
        data class OpenApp(val reason: String) : ConnectPlan
    }

    /**
     * @param decision [MultiHopPolicy.forNewConnection] on the arming prefs.
     * @param plan the cached plan, or null when unknown (cold process, cache
     *   aged out).
     * @param gates the server's plan-gating table this process last fetched,
     *   or null for the built-in one (MR-1517).
     *
     * The pref alone is NOT the armed state: Home renders
     * `multiHop.enabled && multiHopEntitled`, and nothing clears the pref when
     * a plan lapses — so an ex-SOVEREIGN account keeps multiHopEnabled == true
     * forever. A single hop is both what they are entitled to and what the app
     * draws for them, so there is no downgrade being hidden. With the plan
     * unknown, guessing single-hop could silently downgrade a paying user and
     * guessing multi-hop could dead-end a lapsed one, so hand off to the app.
     */
    fun connectPlan(decision: MultiHopPolicy.NewConnection, plan: String?, gates: PlanGates?): ConnectPlan {
        if (decision == MultiHopPolicy.NewConnection.SingleHop) return ConnectPlan.Preferred(multiHopEntitled = false)
        val entitled = MultiHopPolicy.entitledByPlan(plan, gates)
            ?: return ConnectPlan.OpenApp("Multi-hop armed but entitlement unknown")
        if (!entitled) return ConnectPlan.Preferred(multiHopEntitled = false)
        return when (decision) {
            is MultiHopPolicy.NewConnection.MultiHop -> ConnectPlan.MultiHop(decision.entryNodeId, decision.exitNodeId)
            // Armed but incomplete (a node was retired, or prefs are
            // half-written). Quietly substituting a single hop is the failure
            // the policy exists to prevent.
            MultiHopPolicy.NewConnection.RefuseIncompletePair ->
                ConnectPlan.OpenApp("Multi-hop armed but entry/exit incomplete")
            MultiHopPolicy.NewConnection.SingleHop -> ConnectPlan.Preferred(multiHopEntitled = false)
        }
    }
}
