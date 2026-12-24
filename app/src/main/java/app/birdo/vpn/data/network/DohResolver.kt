package app.birdo.vpn.data.network

import android.os.SystemClock
import app.birdo.vpn.BuildConfig
import okhttp3.CertificatePinner
import okhttp3.ConnectionPool
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.dnsoverhttps.DnsOverHttps
import java.net.InetAddress
import java.net.UnknownHostException
import app.birdo.vpn.service.BirdoVpnService
import app.birdo.vpn.utils.FaultReporter
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

/**
 * DNS-over-HTTPS resolver for the Birdo API host, falling back to the system
 * resolver. Keeps the lookup off the local network in cleartext, so the network
 * operator does not get "this device is about to reach api.birdo.app" for free.
 *
 * ## P6-CLI-A-06 — Google and Quad9 removed
 *
 * This was a three-provider chain: Cloudflare, then Google, then Quad9, then the
 * system resolver. Google and Quad9 have no other visibility into this app, so
 * every lookup handed each of them a brand-new datapoint — this IP address is
 * about to use a VPN, right now — that they could not otherwise have had. Two
 * third parties learning a user's VPN habits is not a price a VPN client gets to
 * pay on the user's behalf, and the redundancy bought almost nothing: the system
 * resolver below already covers "DoH is blocked on this network".
 *
 * Cloudflare stays, deliberately, and this is the part worth reading before
 * "finishing the job" by deleting it too:
 *
 *  * **api.birdo.app is served THROUGH Cloudflare.** It resolves to Cloudflare
 *    anycast (172.67.x / 104.21.x and 2606:4700::/32), so Cloudflare terminates
 *    TLS for every single API request this app makes. They already see the
 *    client IP, the timing and the hostname. The DoH lookup discloses nothing to
 *    them that the request one millisecond later does not. Removing it buys the
 *    user zero privacy.
 *  * **Deleting it is a real downgrade for the users who need this most.** With
 *    no DoH the lookup goes out in cleartext to whatever resolver the network
 *    hands us — i.e. straight to the network operator. That is precisely the
 *    adversary Adaptive Transport exists to defeat: the networks that DPI-block
 *    WireGuard are the networks watching DNS.
 *  * **Pinned IPs are NOT a safe substitute here.** Cloudflare anycast addresses
 *    are not owned by a zone and get reassigned. A stale pin would connect to an
 *    unrelated Cloudflare tenant, which fails hostname/pin verification — and
 *    OkHttp does not fail over to another address on a certificate error, only
 *    on a routing one. A rotated address would therefore brick the app for every
 *    installed build until an update shipped, which is the exact opposite of the
 *    fail-open requirement.
 *  * A first-party resolver would be the real fix, and there is nothing to point
 *    at: `dns.birdo.app` does not exist (NXDOMAIN as of 2026-08-20), and a DoH
 *    endpoint on api.birdo.app cannot bootstrap the lookup of api.birdo.app.
 *
 * The system resolver remains the final fallback so DNS trouble degrades the
 * app rather than bricking it, except while Stealth runs (MR-953 F5, see
 * [resolveWith]).
 */
object DohResolver {

    /** Per-phase budget for the DoH attempt (see [bootstrapClient]). */
    private const val BOOTSTRAP_TIMEOUT_SEC = 3L

    /**
     * Whole-call budget for the DoH attempt. Caps the worst case before the
     * system resolver takes over, which fits inside the API client's 45s
     * callTimeout with room for the request itself. With Google and Quad9 gone
     * this is now the whole DoH budget rather than a third of it, so the walk to
     * the system resolver is ~5s instead of ~15s.
     */
    private const val BOOTSTRAP_CALL_TIMEOUT_SEC = 5L

    // Bootstrap client is used for the first DoH connection (before DoH is ready).
    // Cert-pin the DoH provider to prevent MITM during bootstrap.
    //
    // D-6: DoH serves only the API's BYPASS client — the paths where the app's
    // traffic must not ride a tunnel (before one exists, behind the kill-switch
    // block, on the reconnect path, during Stealth). Its sockets are protected
    // the same way, so a lookup made while a dead tunnel is still up goes
    // around it with the request it resolves for.
    private val bootstrapClient: OkHttpClient = run {
        val builder = OkHttpClient.Builder()
            .socketFactory(ProtectingSocketFactory())
            // Short and explicit, not OkHttp's 10s defaults. Every second spent
            // here is spent inside a Dns.lookup that the API client's phase
            // timeouts do not bound, before the resolver can degrade to the
            // system one. A DoH provider that has not answered in ~3s on a
            // network that is eating our packets is not going to.
            .connectTimeout(BOOTSTRAP_TIMEOUT_SEC, TimeUnit.SECONDS)
            .readTimeout(BOOTSTRAP_TIMEOUT_SEC, TimeUnit.SECONDS)
            .callTimeout(BOOTSTRAP_CALL_TIMEOUT_SEC, TimeUnit.SECONDS)
        if (!BuildConfig.DEBUG) {
            // SPKI pins for Cloudflare DoH. SOURCE OF TRUTH:
            // third_party/cert-pins.json (vendored from birdo-shared);
            // scripts/check-cert-pins.sh enforces the match in CI.
            //
            // Re-measured 2026-12-19 against 1.1.1.1, 1.0.0.1, 104.16.248.249 and
            // 104.16.249.249 with SNI cloudflare-dns.com (sent since 2026-12-18):
            //     leaf -> SSL.com TLS Issuing ECC CA R2
            //          -> SSL.com TLS ECC Root CA 2022 (sent as a cross-certificate
            //             from SecureTrust CA; the self-signed root has the same key)
            // Sent until 2026-12-17 (measured 2026-08-22 against 1.1.1.1):
            //     leaf -> SSL.com SSL Intermediate CA ECC R2
            //          -> SSL.com Root Certification Authority ECC
            //
            // BOTH previous pins here were dead, and had been for months:
            //   * "WoiWRyIO...PB18=" is genuinely DigiCert High Assurance EV
            //     Root CA (NOT "DigiCert ECC Secure Global Root G3" as labelled)
            //     and Cloudflare has since migrated off DigiCert entirely.
            //   * "hxqRlPTu...63Vg=" was not a certificate hash at all. It is a
            //     corrupted transcription of GTS Root R1 (...63Gc=), differing
            //     only in the last two base64 characters, and appears in no root
            //     store. The real Baltimore CyberTrust Root is
            //     Y9mvm0exBk1JoQ57f9Vm28jKo5lFm/woKcVxrYxu80o=.
            //
            // With no pin able to match, every release-build handshake failed
            // the pinner, resolve() caught it, and DNS fell through to the
            // SYSTEM resolver — silently defeating the DNS-leak protection this
            // class exists to provide. Nothing broke visibly, so nobody noticed.
            //
            // P6-CLI-A-06: the dns.google and dns.quad9.net pins were removed
            // with those providers. Do not re-add a provider without re-adding
            // its pins — an unpinned DoH provider is a resolver a hostile
            // network can impersonate.
            val pinner = CertificatePinner.Builder()
                // --- live: in the cleaned chain CertificatePinner checks ---
                // SSL.com TLS Issuing ECC CA R2 (presented since 2026-12-18)
                .add("cloudflare-dns.com", "sha256/NPRrBk96t64vay83a8Kf7kLV8Vmdi/17Qgpes328/Pk=")
                // SSL.com TLS ECC Root CA 2022: presented as a cross-certificate
                // from SecureTrust CA, and the self-signed root has the same key,
                // so it matches whichever of the two ends the cleaned chain. It is
                // the same lineage as the intermediate above, not a second one.
                .add("cloudflare-dns.com", "sha256/G/ANXI8TwJTdF+AFBM8IiIUPEv0Gf6H5LA/b9guG4yE=")
                // --- presented until 2026-12-17, kept: a pin is not removed
                // while a server may still present its chain ---
                // SSL.com SSL Intermediate CA ECC R2
                .add("cloudflare-dns.com", "sha256/zGgA4OU4DjJdvpRYUqbi5Vh2g9W5Oc/PgKihy9mkLsE=")
                // SSL.com Root Certification Authority ECC: not sent; it was the
                // trust anchor that ended the cleaned chain of that hierarchy,
                // the same lineage as the intermediate above.
                .add("cloudflare-dns.com", "sha256/oyD01TTXvpfBro3QSZc1vIlcMjrdLTiL/M9mLCPX+Zo=")
                // --- not in today's chain ---
                // DigiCert High Assurance EV Root CA — Cloudflare's legacy
                // anchor, kept as migration overlap (correctly labelled now).
                .add("cloudflare-dns.com", "sha256/WoiWRyIOVNa9ihaBciRSC7XHjliYS9VwUGOIud4PB18=")
                // --- CT-logged issuers for this name (2026-12-11), not in today's chain ---
                // Certificate Transparency shows Cloudflare holding
                // cloudflare-dns.com certificates from these CAs; none has been
                // seen presented for this name, so none is a second live
                // lineage. Pinned ahead of a CA switch: the one recorded
                // exception to the SSOT's _selection_rule.
                // GTS WE1 — Google Trust Services ECDSA issuing intermediate
                // (same key as the live birdo.app pin in NetworkModule.kt)
                .add("cloudflare-dns.com", "sha256/kIdp6NNEd8wsugYyyIYFsi1ylMCED3hZbSR8ZFsa/A4=")
                // GTS Root R4 — anchor of the WE1 chain. A root pin: it matches any
                // chain that ends at this root, through any intermediate
                .add("cloudflare-dns.com", "sha256/mEflZT5enoR1FuXLgYYGqnVEoZvmf9c2bVBpiOjYQ0c=")
                // GTS WR1 — Google Trust Services RSA issuing intermediate
                // (its root, GTS Root R1, is retired and not pinned)
                .add("cloudflare-dns.com", "sha256/yDu9og255NN5GEf+Bwa9rTrqFQ0EydZ0r1FCh9TdAW4=")
                // SSL.com RSA SSL subCA
                .add("cloudflare-dns.com", "sha256/7LcB5Z8ATVz4rcQtIY5xJir8/+F3e/HPi8IDdCnjCaE=")
                // SSL.com Root Certification Authority RSA — anchor of the subCA.
                // A root pin: it matches any chain that ends at this root
                .add("cloudflare-dns.com", "sha256/0cRTd+vc1hjNFlHcLgLCHXUeWqn80bNDH/bs9qMTSPo=")
                .build()
            builder.certificatePinner(pinner)
        }
        builder.build()
    }

    /**
     * The pool of the connections DoH keeps open to its provider, outside any
     * tunnel. The API's call factory drops its idle ones when the app's
     * traffic moves into the tunnel (RoutingCallFactory, F3).
     */
    val connectionPool: ConnectionPool get() = bootstrapClient.connectionPool

    private val cloudflare: DnsOverHttps = DnsOverHttps.Builder()
        .client(bootstrapClient)
        .url("https://cloudflare-dns.com/dns-query".toHttpUrl())
        .bootstrapDnsHosts(
            InetAddress.getByName("1.1.1.1"),
            InetAddress.getByName("1.0.0.1"),
            InetAddress.getByName("2606:4700:4700::1111"),
        )
        .systemDns(stealthGuardedSystemDns({ BirdoVpnService.stealthActive }, okhttp3.Dns.SYSTEM))
        .build()

    /**
     * OkHttp's DnsOverHttps sends a name with no public suffix (a single
     * label, a private TLD) to its `systemDns` rather than to Cloudflare, and
     * that is Dns.SYSTEM unless set: a query to the network's resolver. This
     * one IS [system] outside Stealth, exactly as on main; while Stealth is
     * active it refuses (MR-953 F5, review of #622 item 8). The app's own
     * hosts all have a public suffix, so this is hardening, not a path they
     * take.
     */
    internal fun stealthGuardedSystemDns(stealthActive: () -> Boolean, system: okhttp3.Dns): okhttp3.Dns =
        object : okhttp3.Dns {
            override fun lookup(hostname: String): List<InetAddress> {
                if (stealthActive()) {
                    throw UnknownHostException(
                        "a name with no public suffix is not sent to the network's resolver while Stealth is active",
                    )
                }
                return system.lookup(hostname)
            }
        }

    /**
     * An answer kept for Stealth, when it was obtained (monotonic clock), and
     * whether the network's own resolver gave it ([fromSystem]) rather than DoH.
     */
    internal class Remembered(val addresses: List<InetAddress>, val atMs: Long, val fromSystem: Boolean = false)

    /**
     * How long a remembered answer may be reused while Stealth runs. Long
     * enough for a day-long session on a network that blocks DoH; a stale
     * address fails the API's own certificate pinning, it cannot reach
     * anything else.
     */
    internal const val REMEMBER_TTL_MS = 24 * 60 * 60 * 1000L

    /**
     * The only hosts whose answers are remembered, and reused during Stealth:
     * the API's and the web app's, from BuildConfig (review of #622, item 6).
     * Any other name the bypass client resolves is answered exactly as before
     * and never kept.
     */
    internal val REMEMBERED_HOSTS: Set<String> = listOfNotNull(
        BuildConfig.API_BASE_URL.toHttpUrlOrNull()?.host,
        BuildConfig.WEB_BASE_URL.toHttpUrlOrNull()?.host,
    ).map { it.lowercase(Locale.ROOT) }.toSet()

    /**
     * The last answer for each hostname, in this process: from DoH, or from the
     * system resolver while Stealth was NOT active (the connect-time lookup).
     * Read only while Stealth is active and DoH has just failed
     * ([resolveWith]). Reusing an answer the device already has asks nobody
     * anything, where a new system-resolver query would name the API host to
     * the network. In memory only, bounded by [REMEMBER_TTL_MS], dropped on
     * sign-out ([forgetRememberedAnswers]), and a system answer is also dropped
     * when the user ends a session ([forgetSystemAnswers]).
     */
    private val remembered = ConcurrentHashMap<String, Remembered>()

    /**
     * An explicit sign-out or an account erasure (BirdoRepository.logout,
     * clearAfterErasure). NOT a dead session: on a 401 a Stealth tunnel stays
     * up, and the sign-in that follows needs the address on a network that
     * blocks DoH (review of #622). An address is not account data.
     */
    fun forgetRememberedAnswers() {
        remembered.clear()
    }

    /**
     * The user ended a session (BirdoVpnService.stopTunnel). The answers the
     * network's resolver gave were obtained for that session, before Stealth
     * began, and are not reused beyond it. A server switch, a re-dial or an
     * error stop is NOT an end: the re-dial's /connect usually reuses a
     * pooled connection and makes no lookup of its own, so forgetting there
     * left the next Stealth session with nothing to reuse (review of #622,
     * item 2). DoH answers stay (bounded by [REMEMBER_TTL_MS]): they
     * disclosed nothing.
     */
    fun forgetSystemAnswers() {
        remembered.entries.removeAll { it.value.fromSystem }
    }

    /**
     * Resolves using Cloudflare DoH, then system DNS as a fail-open fallback —
     * except while Stealth is active (MR-953 F5, see [resolveWith]).
     *
     * Catches ALL exceptions (not just UnknownHostException) so transient DoH
     * failures — TLS handshake errors, timeouts, ISP-level blocking of DoH
     * providers on mobile networks — fall through to the system resolver instead
     * of bubbling up a bare-hostname UnknownHostException to the UI.
     *
     * System DNS is the last resort: if the user's network blocks DoH entirely
     * (some carrier/captive-portal networks do), the app should still work
     * rather than show an unhelpful "Login failed: api.birdo.app" message.
     * Blank hostnames are caller bugs and must not fall through to system DNS.
     */
    fun resolve(hostname: String): List<InetAddress> = resolveWith(
        hostname = hostname,
        doh = cloudflare::lookup,
        system = okhttp3.Dns.SYSTEM::lookup,
        stealthActive = { BirdoVpnService.stealthActive },
        remembered = remembered,
        nowMs = { SystemClock.elapsedRealtime() },
        rememberedHosts = REMEMBERED_HOSTS,
    )

    /**
     * [resolve] with its collaborators passed in, so the rules are unit tests
     * rather than a device session (DohResolverStealthTest).
     *
     * MR-953 F5 — NO NEW SYSTEM-RESOLVER QUERY WHILE STEALTH RUNS. While a
     * Stealth session runs, the app's own UID is outside its tunnel (Xray is a
     * child process whose socket cannot be protect()ed, TunnelAppRules), so a
     * system-resolver lookup goes to the network operator in cleartext — on
     * exactly the networks Stealth exists to hide from, and it names
     * api.birdo.app, i.e. "this device runs Birdo". With Stealth active and
     * DoH failing, the answer [remembered] for this host is reused if it is
     * younger than [ttlMs]; otherwise the lookup FAILS. The caller then sees
     * an [UnknownHostException], as for any unresolvable name: an API call
     * fails as a transport error, and a heartbeat transport error never tears
     * a tunnel down.
     *
     * What is remembered: every DoH answer, and every system-resolver answer —
     * which by construction was obtained while Stealth was NOT active. That
     * second kind is what keeps a Stealth session alive on a network that
     * blocks DoH: the lookup made to connect is reused for the heartbeat, so
     * the server does not reap the key after five minutes of silence and the
     * session does not cycle. A poisoned answer is covered by the API's
     * certificate pinning. A system answer lasts until the user ends a
     * session ([forgetSystemAnswers]; a switch or a re-dial keeps it), the
     * user signs out, or [ttlMs] passes. Only the hosts in [rememberedHosts]
     * (the API's and the web app's) are remembered or reused at all.
     *
     * WHAT THIS DOES NOT COVER: Stealth is only "active" once Xray is up
     * (BirdoVpnService), and stops being so the moment a session is torn
     * down. The lookups made to connect, and to re-dial after a drop, happen
     * outside that window, and on a network that blocks DoH they still go to
     * the network's resolver. And when the first connect after a user stop
     * made no lookup at all (OkHttp reused a pooled connection), that session
     * has no system answer to reuse: on a network that blocks DoH its lookups
     * fail once the pooled connection is gone, until a re-dial looks the host
     * up again.
     *
     * [stealthActive] is read only after DoH has failed.
     */
    internal fun resolveWith(
        hostname: String,
        doh: (String) -> List<InetAddress>,
        system: (String) -> List<InetAddress>,
        stealthActive: () -> Boolean,
        remembered: MutableMap<String, Remembered>,
        nowMs: () -> Long,
        ttlMs: Long = REMEMBER_TTL_MS,
        rememberedHosts: Set<String> = REMEMBERED_HOSTS,
    ): List<InetAddress> {
        if (hostname.isBlank()) {
            throw UnknownHostException("hostname is blank")
        }
        val key = hostname.lowercase(Locale.ROOT)
        val keep = key in rememberedHosts
        val dohFailure = try {
            return doh(hostname).also { if (keep && it.isNotEmpty()) remembered[key] = Remembered(it, nowMs()) }
        } catch (e: Exception) {
            e
        }
        val stealth = stealthActive()
        // A PINNER failure, or a certificate that does not name the host:
        // OkHttp throws SSLPeerUnverifiedException for both. A stale pin set
        // hits every user of this build until a release ships new pins.
        // Outside Stealth the lookup then goes to the system resolver (below);
        // in Stealth it does not (a remembered answer, or no answer).
        // Reported in either mode, from one call site (a fault code belongs to
        // one place), but only a release build has the pinner
        // (bootstrapClient) and FaultReporter logs only in a debug build: a
        // pin cliff on a released build shows only from outside the app.
        val pinRejected = dohFailure is javax.net.ssl.SSLPeerUnverifiedException
        if (pinRejected) {
            FaultReporter.report(
                FaultReporter.PATH_DNS,
                "doh_pin_rejected",
                if (stealth) {
                    "DoH certificate pinning rejected cloudflare-dns.com — Stealth lookups " +
                        "fail closed instead of using the system resolver"
                } else {
                    "DoH certificate pinning rejected cloudflare-dns.com — DNS-leak " +
                        "protection has fallen back to the system resolver for every lookup"
                },
                dohFailure,
            )
        }
        if (stealth) {
            val earlier = if (keep) remembered[key] else null
            // `in 0..ttlMs`: an answer from a clock that has since gone
            // backwards is as unusable as one that is too old.
            if (earlier != null && nowMs() - earlier.atMs in 0..ttlMs) {
                FaultReporter.trail(
                    FaultReporter.PATH_DNS,
                    "DoH lookup failed during Stealth (${dohFailure.javaClass.simpleName}) — " +
                        "reusing the remembered answer, no new system-resolver query",
                )
                return earlier.addresses
            }
            // Only if it is still the one read: a fresh answer another lookup
            // stored meanwhile must survive (review of #622, item 7).
            if (earlier != null) remembered.remove(key, earlier)
            FaultReporter.trail(
                FaultReporter.PATH_DNS,
                "DoH lookup failed during Stealth (${dohFailure.javaClass.simpleName}) — " +
                    "lookup refused rather than sent to the network's resolver",
            )
            throw UnknownHostException(
                "DoH lookup failed while Stealth is active; the network's resolver is not used",
            ).apply { initCause(dohFailure) }
        }
        // Fail open: system resolver. Cert pinning on the actual API
        // connection still protects against DNS-spoofing MITM.
        //
        // But failing open SILENTLY is the defect. When this path is taken the
        // lookup leaves the device in cleartext to whatever resolver the
        // network hands us — precisely the leak this class exists to prevent —
        // and nothing visible changes, so nobody notices. That shape has
        // already bitten once: a dead pin set meant every release-build
        // handshake failed the pinner, resolve() caught it, and DNS fell
        // through for everyone, quietly.
        //
        // The two causes are NOT equally interesting and must not be reported
        // at the same weight:
        //
        //  * A PINNER failure: reported above, as an error.
        //  * Anything else is usually DoH blocked or unreachable on this
        //    network — expected, exactly what the system fallback is for, and
        //    it would fire on every lookup behind a captive portal. Reporting
        //    that as loudly would train everyone to ignore the one that counts.
        if (!pinRejected) {
            FaultReporter.trail(
                FaultReporter.PATH_DNS,
                "DoH lookup failed (${dohFailure.javaClass.simpleName}) — using the system resolver",
            )
        }
        // Reached only with Stealth NOT active, so this answer may be reused
        // by the Stealth session that starts next (see [remembered]).
        return system(hostname).also {
            if (keep && it.isNotEmpty()) remembered[key] = Remembered(it, nowMs(), fromSystem = true)
        }
    }

    /**
     * Returns a Dns implementation for use with OkHttpClient.Builder().dns().
     */
    val dns: okhttp3.Dns = object : okhttp3.Dns {
        override fun lookup(hostname: String): List<InetAddress> = resolve(hostname)
    }
}
