package app.birdo.vpn.data.network

import app.birdo.vpn.BuildConfig
import okhttp3.CertificatePinner
import okhttp3.ConnectionPool
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.dnsoverhttps.DnsOverHttps
import java.net.InetAddress
import java.net.UnknownHostException
import app.birdo.vpn.utils.FaultReporter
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
 * The system resolver remains the final, unconditional fallback so DNS trouble
 * degrades the app rather than bricking it.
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
        .build()

    /**
     * Resolves using Cloudflare DoH, then system DNS as a fail-open fallback.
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
    fun resolve(hostname: String): List<InetAddress> {
        if (hostname.isBlank()) {
            throw UnknownHostException("hostname is blank")
        }
        return try {
            cloudflare.lookup(hostname)
        } catch (e: Exception) {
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
            //  * A PINNER failure, or a certificate that does not name the host:
            //    OkHttp throws SSLPeerUnverifiedException for both. A stale pin
            //    set hits every user of this build until a release ships new pins.
            //    Only a release build has the pinner (bootstrapClient) and
            //    FaultReporter logs only in a debug build: a pin cliff on a
            //    released build shows only from outside the app.
            //  * Anything else is usually DoH blocked or unreachable on this
            //    network — expected, exactly what the system fallback is for, and
            //    it would fire on every lookup behind a captive portal. Reporting
            //    that as loudly would train everyone to ignore the one that counts.
            if (e is javax.net.ssl.SSLPeerUnverifiedException) {
                FaultReporter.report(
                    FaultReporter.PATH_DNS,
                    "doh_pin_rejected",
                    "DoH certificate pinning rejected cloudflare-dns.com — DNS-leak " +
                        "protection has fallen back to the system resolver for every lookup",
                    e,
                )
            } else {
                FaultReporter.trail(
                    FaultReporter.PATH_DNS,
                    "DoH lookup failed (${e.javaClass.simpleName}) — using the system resolver",
                )
            }
            okhttp3.Dns.SYSTEM.lookup(hostname)
        }
    }

    /**
     * Returns a Dns implementation for use with OkHttpClient.Builder().dns().
     */
    val dns: okhttp3.Dns = object : okhttp3.Dns {
        override fun lookup(hostname: String): List<InetAddress> = resolve(hostname)
    }
}
