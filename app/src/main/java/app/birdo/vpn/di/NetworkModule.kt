package app.birdo.vpn.di

import android.content.Context
import app.birdo.vpn.BuildConfig
import app.birdo.vpn.data.api.AuthInterceptor
import app.birdo.vpn.data.api.BirdoApi
import app.birdo.vpn.data.network.DohResolver
import app.birdo.vpn.data.network.ProtectingSocketFactory
import app.birdo.vpn.data.network.RoutingCallFactory
import app.birdo.vpn.data.repository.ApiErrorMapper
import app.birdo.vpn.data.repository.StringLookup
import app.birdo.vpn.service.ApiRoutePolicy
import com.jakewharton.retrofit2.converter.kotlinx.serialization.asConverterFactory
import dagger.Module
import dagger.Provides
import dagger.hilt.InstallIn
import dagger.hilt.android.qualifiers.ApplicationContext
import dagger.hilt.components.SingletonComponent
import kotlinx.serialization.json.Json
import okhttp3.CertificatePinner
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.logging.HttpLoggingInterceptor
import retrofit2.Retrofit
import java.util.concurrent.TimeUnit
import javax.inject.Named
import javax.inject.Singleton

@Module
@InstallIn(SingletonComponent::class)
object NetworkModule {

    /**
     * THE wire serializer: every Retrofit request body and response goes through
     * this instance. `internal` (not private) so ConnectContractTest validates
     * the bytes THIS configuration produces against the vendored backend
     * schema — a test with its own `Json {}` would pass while the real encoder
     * (explicitNulls, encodeDefaults, ...) drifted underneath it.
     */
    internal val json = Json {
        ignoreUnknownKeys = true
        coerceInputValues = true
        isLenient = false // Strict JSON parsing — reject malformed responses
    }

    /** Qualifier of the client whose sockets go around any tunnel of ours (D-6). */
    const val BYPASS_CLIENT = "api-bypass"

    /** Qualifier of the client that rides the tunnel while one is up (D-6). */
    const val TUNNEL_CLIENT = "api-tunnel"

    /**
     * D-6: the API client for when the app's traffic must NOT ride a tunnel —
     * no tunnel yet, the kill-switch block, the reconnect path, Stealth (see
     * ApiRoutePolicy). Its sockets are protect()ed around any tunnel of ours,
     * and only this client resolves over DoH: inside a working tunnel the
     * system resolver already IS the tunnel's DNS.
     */
    @Provides
    @Singleton
    @Named(BYPASS_CLIENT)
    fun provideBypassClient(authInterceptor: AuthInterceptor): OkHttpClient =
        baseClient(authInterceptor)
            .dns(DohResolver.dns)
            .socketFactory(ProtectingSocketFactory())
            .connectTimeout(30, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .writeTimeout(30, TimeUnit.SECONDS)
            // The three phase timeouts above bound the connect, read and write
            // PHASES individually — they do not bound the call. DNS resolution
            // runs before the connect phase, and .dns() is a DoH lookup
            // (Cloudflare, three bootstrap addresses) that falls back to the
            // system resolver. P6-CLI-A-06 caps that attempt at ~5s, so the walk
            // to the system resolver is no longer the ~15s a three-provider
            // chain cost — but it is still time spent inside a Dns.lookup that
            // the phase timeouts do not bound, and withAutoRefresh can then run
            // call → token refresh → retry on top of that. callTimeout is the
            // only setting that covers the whole thing, including redirects and
            // retries.
            .callTimeout(45, TimeUnit.SECONDS)
            .build()

    /**
     * D-6: the API client for a verified, live tunnel — the heartbeat and every
     * other call while Connected. Ordinary sockets and the system resolver,
     * both of which are the tunnel's now that the app is inside it.
     *
     * Short timeouts, deliberately: a tunnel can die between two handshakes,
     * and a call into a half-dead tunnel must fail fast as a transport error
     * (which never tears anything down) instead of holding a heartbeat or a
     * live rebuild for the bypass client's 45 s.
     *
     * Happy Eyeballs, stated (MR-949): on a node without IPv6 the tunnel has
     * no IPv6 address while `::/0` is routed into it (the leak blackhole in
     * BirdoVpnService.buildVpnInterface), so an AAAA answer leads nowhere. Tried
     * one address after another, the first call after Connected would sit out
     * this 10 s connect timeout on IPv6 before trying IPv4. Fast fallback races
     * the families instead (IPv4 starts 250 ms after IPv6) and takes the first
     * connection that succeeds. It is OkHttp 5's default; it is set here so a
     * default change, or a builder that drops it, fails TunnelClientFallbackTest
     * rather than reintroducing the stall.
     */
    @Provides
    @Singleton
    @Named(TUNNEL_CLIENT)
    fun provideTunnelClient(authInterceptor: AuthInterceptor): OkHttpClient =
        baseClient(authInterceptor)
            .fastFallback(true)
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .callTimeout(25, TimeUnit.SECONDS)
            .build()

    /**
     * What both clients share: auth, certificate pinning, debug logging. A
     * fresh Builder each time, never `newBuilder()` of one client, so the two
     * never share a connection pool (see RoutingCallFactory).
     */
    private fun baseClient(authInterceptor: AuthInterceptor): OkHttpClient.Builder {
        val builder = OkHttpClient.Builder()
            .addInterceptor(authInterceptor)

        // ── Certificate Pinning ──────────────────────────────────────
        // Prevents MITM attacks via compromised CAs or rogue proxies.
        // Chain: birdo.app → WE1 (Google Trust Services) → GTS Root R4 (see the
        // measured chain below; GlobalSign ECC Root CA - R4 is a dormant pin).
        // Pins regenerated 2026-02-22 from live birdo.app certificate chain.
        // Kept in sync with network_security_config.xml (pin-set expiration 2027-06-01).
        // OkHttp validates SPKI pins against ALL certs in the chain (including trust anchor).
        // If birdo.app changes TLS provider, update these pins AND the XML config.
        // SEC: At least one pin from a different CA family ensures a provider
        // migration (e.g. Google → Let's Encrypt) doesn't brick the app.
        if (!BuildConfig.DEBUG) {
            builder.certificatePinner(apiCertificatePinner())
        }

        if (BuildConfig.DEBUG) {
            val logging = HttpLoggingInterceptor().apply {
                // HEADERS only — NEVER use BODY: it would log WireGuard private keys,
                // passwords, and auth tokens to Logcat.
                level = HttpLoggingInterceptor.Level.HEADERS
                // SEC: redact every credential-bearing header so even debug logs
                // never expose Bearer tokens, session cookies, CSRF tokens, or
                // backend service-auth secrets in logcat / bug reports.
                redactHeader("Authorization")
                redactHeader("Cookie")
                redactHeader("Set-Cookie")
                redactHeader("X-CSRF-Token")
                redactHeader("X-Service-Auth")
                redactHeader("X-Refresh-Token")
            }
            builder.addInterceptor(logging)
        }

        return builder
    }

    /**
     * The birdo.app pinner of every release build. A function of its own, and
     * `internal`, so ApiCertificatePinnerTest can check real CA chains against
     * the pins the app ships; a debug build sets no pinner (see [baseClient]).
     */
    internal fun apiCertificatePinner(): CertificatePinner {
        val pins = arrayOf(
            // SOURCE OF TRUTH: third_party/cert-pins.json (vendored from
            // birdo-shared/cert-pins.json). This array must equal the
            // birdo.app pin set declared there, and so must the copies in
            // network_security_config.xml, iosApp/.../APIClient.swift and
            // the desktop client's src-tauri/src/api/cert_pin.rs.
            // scripts/check-cert-pins.sh enforces that in CI on every PR.
            //
            // Accepted if ANY cert in the VERIFIED chain (leaf, intermediates,
            // trust anchor) matches ANY pin. A dormant pin is one never seen in
            // this host's chain: insurance for a change of CA.
            // Measured 2026-08-22: leaf CN=birdo.app -> WE1 -> GTS Root R4.

            // --- live in the presented chain ---
            // WE1 - Google Trust Services intermediate
            "sha256/kIdp6NNEd8wsugYyyIYFsi1ylMCED3hZbSR8ZFsa/A4=",
            // GTS Root R4 - the actual trust anchor api.birdo.app chains to.
            // ADDED 2026-08-22. Until now WE1 was the ONLY pin here that
            // could ever match: the other two are anchors this chain does
            // not present, so if the leaf had moved off WE1 the app would
            // have lost the API outright with no remote recovery.
            "sha256/mEflZT5enoR1FuXLgYYGqnVEoZvmf9c2bVBpiOjYQ0c=",
            // GTS Root R1 (root of the second chain Cloudflare serves, to clients that accept only RSA)
            "sha256/hxqRlPTu1bMS/0DITB1SSu0vd4u/8l8TjPgfaAp63Gc=",
            // WR1 (Google Trust Services RSA intermediate, in that same second chain)
            "sha256/yDu9og255NN5GEf+Bwa9rTrqFQ0EydZ0r1FCh9TdAW4=",

            // --- dormant: cross-CA insurance, not in today's chain ---
            // GlobalSign ECC Root CA - R4 (alternate Google cross-sign anchor)
            "sha256/CLOmM1/OXvSPjw5UOYbAf9GKOxImEp9hhku9W90fHMk=",
            // ISRG Root X1 - Let's Encrypt root. The check runs on the
            // verified chain, so this pin covers every chain that ends at
            // this root, whether or not the server sends it. It does not
            // cover YE1 to YE3 below: their chain can end at ISRG Root X2,
            // which is not pinned.
            "sha256/C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M=",
            // Let's Encrypt R10 (RSA issuing intermediate)
            "sha256/K7rZOrXHknnsEhUH8nLL4MZkejquUuIvOIr6tCa0rbo=",
            // Let's Encrypt R11 (RSA issuing intermediate)
            "sha256/bdrBhpj38ffhxpubzkINl0rG+UyossdhcBYj+Zx2fcc=",
            // Let's Encrypt E5 (ECDSA issuing intermediate)
            "sha256/NYbU7PBwV4y9J67c4guWTki8FJ+uudrXL0a4V4aRcrg=",
            // Let's Encrypt E6 (ECDSA issuing intermediate)
            "sha256/0Bbh/jEZSKymTy3kTOhsmlHKBB32EDu1KojrP3YfV9c=",
            // Let's Encrypt YE1 (ECDSA issuing intermediate)
            "sha256/brzvtCELCIZUo4sD/qPX0ccRtPsd3DY6RfmxpOU9oB4=",
            // Let's Encrypt YE2 (ECDSA issuing intermediate; it issued Cloudflare's last backup certificate)
            "sha256/s/tdAOmUzd8syaTuqfgGvFcn6DzA5Cmb+Vby1ST+U3Y=",
            // Let's Encrypt YE3 (ECDSA issuing intermediate, held in reserve)
            "sha256/ppiiCCS+BOR6GjPE+kiHMb6SAR8jox6QDiyibJwqz84=",
            // ISRG Root YE (root of YE1, YE2 and YE3)
            "sha256/sCkq5UWXjg+7mKu9lMhhYF5bGLsy7VI/UNW3tccdR7w=",
        )
        return CertificatePinner.Builder()
            // Pin exact domain + all subdomains (matches network_security_config.xml
            // which has includeSubdomains="true"). Without the wildcard, requests to
            // e.g. api.birdo.app would bypass OkHttp cert pinning while still being
            // covered by the Android XML config — defense-in-depth requires both.
            .add("birdo.app", *pins)
            .add("*.birdo.app", *pins)
            .build()
    }

    /**
     * Every API call picks its client when it is created, from the session's
     * state at that moment (ApiRoutePolicy.currentPath).
     */
    @Provides
    @Singleton
    fun provideRetrofit(
        @Named(TUNNEL_CLIENT) tunnelClient: OkHttpClient,
        @Named(BYPASS_CLIENT) bypassClient: OkHttpClient,
    ): Retrofit {
        return Retrofit.Builder()
            .baseUrl(BuildConfig.API_BASE_URL + "/")
            .callFactory(
                RoutingCallFactory(tunnelClient, bypassClient, alsoAroundTunnel = listOf(DohResolver.connectionPool)) {
                    ApiRoutePolicy.currentPath() == ApiRoutePolicy.Path.BYPASS
                },
            )
            .addConverterFactory(json.asConverterFactory("application/json".toMediaType()))
            .build()
    }

    @Provides
    @Singleton
    fun provideBirdoApi(retrofit: Retrofit): BirdoApi {
        return retrofit.create(BirdoApi::class.java)
    }

    /**
     * strings.xml, through the application context, for everything that writes
     * copy outside Compose. Its consumers only see a [StringLookup], so their
     * rules stay plain JVM classes under unit test.
     */
    @Provides
    @Singleton
    fun provideStringLookup(@ApplicationContext context: Context): StringLookup = object : StringLookup {
        // No arguments: the text as written. getString(id, *emptyArray()) would
        // still run it through String.format, and "Save up to 20%" is not a
        // valid format string.
        override fun get(id: Int, vararg args: Any): String =
            if (args.isEmpty()) context.getString(id) else context.getString(id, *args)

        override fun plural(id: Int, count: Int, vararg args: Any): String =
            context.resources.getQuantityString(id, count, *args)
    }

    @Provides
    @Singleton
    fun provideApiErrorMapper(strings: StringLookup): ApiErrorMapper = ApiErrorMapper(strings)
}
