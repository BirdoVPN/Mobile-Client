package app.birdo.vpn.service

import android.annotation.SuppressLint
import android.content.Context
import android.util.Log
import app.birdo.vpn.utils.CpuFeatures
import app.birdo.vpn.utils.FaultReporter
import app.birdo.vpn.utils.NativeLibraryVerifier

/**
 * JNI bridge to `librosenpass_jni.so` — BirdoPQ v1 (ML-KEM-1024).
 *
 * This is the **only** Kotlin call site that talks to the native PQ KEM
 * code. [BirdoPqManager] uses it via reflection so the app keeps loading
 * even on devices/builds where the .so is absent (e.g. local debug builds
 * without the Rust toolchain installed).
 *
 * ## ABI contract
 *
 * The native signatures live in `native/rosenpass-jni/src/lib.rs`. They are
 * stable across patch versions and verified at runtime by [getNativeVersion].
 * If you change a signature here, you MUST update the matching Rust function
 * AND bump the crate version in `native/rosenpass-jni/Cargo.toml`.
 *
 * ## Threading
 *
 * `nativeGenerateKeypair` is the only CPU-heavy call (~10–50 ms on a phone
 * for ML-KEM-1024). All native methods MUST be called off the main thread —
 * [BirdoPqManager] dispatches them on `Dispatchers.IO`.
 *
 * ## Why not upstream Rosenpass?
 *
 * See `native/rosenpass-jni/src/lib.rs` module docs. tl;dr libsodium can't
 * be cross-compiled to Android without weeks of build infra work, and we
 * get the same HNDL guarantee from a much simpler ML-KEM-only construction.
 */
object RosenpassNative {

    private const val TAG = "RosenpassNative"
    private const val LIB_NAME = "rosenpass_jni"

    /** ML-KEM-1024 public key length (FIPS 203). */
    const val PUBLIC_KEY_BYTES = 1568

    /** ML-KEM-1024 secret key length (FIPS 203). */
    const val SECRET_KEY_BYTES = 3168

    /** ML-KEM-1024 ciphertext length (FIPS 203). */
    const val CIPHERTEXT_BYTES = 1568

    /** WireGuard PresharedKey length. */
    const val PSK_BYTES = 32

    /**
     * What [nativeDeriveSharedPsk] returns (MR-2597): the numbers
     * `native/rosenpass-jni/src/lib.rs` defines as `DERIVE_*`, and the iOS
     * crate's `BirdoPqStatus` uses for the same outcomes.
     */
    const val DERIVE_OK = 0

    /** Any other refusal: an unreadable input, a key or ciphertext the KEM refused. */
    const val DERIVE_FAILED = -1

    /** The nonce is not the 32 bytes the server mints. */
    const val DERIVE_BAD_NONCE = -5

    /** The server's key-confirmation tag does not match: no PSK was derived. */
    const val DERIVE_KEY_MISMATCH = -6

    @Volatile
    var isLoaded: Boolean = false
        private set

    /**
     * AUDIT-E1 latch. `true` once [verifyIntegrity] has confirmed the loaded
     * `librosenpass_jni.so` matches the SHA-256 baked into BuildConfig at
     * build time. Callers MUST gate every PQ operation on this AND
     * [isLoaded]; otherwise an attacker who swapped just the JNI .so could
     * silently downgrade the BirdoPQ PSK to attacker-known bytes.
     */
    @Volatile
    var isVerified: Boolean = false
        private set

    /**
     * PFA-H7: hash-then-load. We deliberately do NOT load the .so in an
     * `init {}` block, because `System.loadLibrary` runs JNI_OnLoad which
     * would let a swapped-binary attacker execute code BEFORE we ever ran
     * the SHA-256 integrity check. Instead, [verifyIntegrity] runs the
     * hash check against the absolute path under nativeLibraryDir, and
     * only on success does it call `System.load(absolutePath)`.
     *
     * Callers (only [BirdoPqManager]) MUST call [verifyIntegrity] first
     * and then check [isLoaded] before invoking any `native*` method.
     */
    @Synchronized
    @SuppressLint("UnsafeDynamicallyLoadedCode") // see the System.load comment below
    fun verifyIntegrity(context: Context): Boolean {
        if (isVerified && isLoaded) return true
        // Hash first — if the file is missing/tampered/unregistered, do not
        // touch System.load and leave isLoaded=false so PQ stays disabled.
        val ok = NativeLibraryVerifier.verifyLibrary(context, LIB_NAME)
        if (!ok) {
            // The verifier reports WHY; this is the consequence — BirdoPQ
            // silently off — and the twin of the service's
            // connect_refused_integrity. Reported here at the root rather than
            // at the callers (there are three).
            FaultReporter.report(
                FaultReporter.PATH_INTEGRITY,
                "pq_disabled_integrity",
                "librosenpass_jni integrity check failed — BirdoPQ disabled",
            )
            return false
        }
        if (!isLoaded) {
            try {
                val nativeLibDir = context.applicationInfo.nativeLibraryDir
                val libFile = java.io.File(nativeLibDir, "lib$LIB_NAME.so")
                if (libFile.exists()) {
                    // load(path), not loadLibrary(name), on purpose: the verifier
                    // above hashed THIS file. loadLibrary resolves the name through
                    // the library search path and could bind a different file from
                    // the one whose bytes were just checked.
                    System.load(libFile.absolutePath)
                } else {
                    // Debug builds may have the .so on the standard search
                    // path even when nativeLibraryDir lookup fails.
                    System.loadLibrary(LIB_NAME)
                }
                isLoaded = true
                Log.i(TAG, "loaded $LIB_NAME (verified) — version=${runCatching { nativeVersion() }.getOrDefault("<error>")}")
                // Attribution for the next native crash, BEFORE the first KEM
                // call: which optional ISA extensions the kernel reports
                // (getauxval AT_HWCAP/AT_HWCAP2 -- not reachable from Java)
                // and which ML-KEM implementation this .so was built with.
                // The 1.3.25..1.4.25 SIGILL (FEAT_SHA3 opcodes in a library
                // with no runtime dispatch) took three investigations to
                // attribute because no report carried this. Read-only, no
                // self-test: a SIGILL here would only move the crash to
                // library load. Failure to read is logged, never thrown --
                // this is a load path.
                runCatching {
                    CpuFeatures.reportNativeLoad(
                        hwcapWords = nativeCpuFeatures(),
                        pqImpl = nativeImplName(),
                    )
                }.onFailure { Log.w(TAG, "cpu-feature attribution unavailable: ${it.javaClass.simpleName}") }
            } catch (e: UnsatisfiedLinkError) {
                isLoaded = false
                // The structural twin of WgNative.init and its
                // wg_loadlibrary_failed: a JNI bridge converting failure into a
                // silent capability downgrade (BirdoPQ off).
                // scripts/check_r8_keeps.py names this exact outcome as reason
                // #2 it exists. Reported, and every catch in this file must
                // report — the scan DataplaneFaultReportingTest runs over
                // WgNative runs here too.
                FaultReporter.report(
                    FaultReporter.PATH_QUANTUM,
                    "pq_native_load_failed",
                    "librosenpass_jni failed to load — BirdoPQ downgraded to the server-provided PSK path",
                    e,
                )
                return false
            } catch (t: Throwable) {
                isLoaded = false
                FaultReporter.report(
                    FaultReporter.PATH_QUANTUM,
                    "pq_native_load_threw",
                    "Unexpected failure loading librosenpass_jni — BirdoPQ disabled",
                    t,
                )
                return false
            }
        }
        isVerified = true
        Log.i(TAG, "$LIB_NAME integrity verified — BirdoPQ enabled")
        return true
    }

    /** Returns the native lib version string, e.g. `"rosenpass-jni 0.3.0 (BirdoPQ v1, ML-KEM-1024, aarch64, release)"`. */
    @JvmStatic
    external fun nativeVersion(): String

    /**
     * The ML-KEM implementation compiled into this library: the literal
     * `"mlkem1024-rustcrypto"` (RustCrypto's pure-Rust `ml-kem`, exact-pinned
     * -- see the decision record in `native/rosenpass-jni/Cargo.toml`). It was
     * `"mlkem1024-clean"` (PQClean's portable CLEAN C) up to 1.4.28, which is
     * how a native crash report is attributed to one implementation or the
     * other. Tagged on Sentry as `birdo.pq.impl`. A build-time fact, not a
     * probe.
     */
    @JvmStatic
    external fun nativeImplName(): String

    /**
     * `[getauxval(AT_HWCAP), getauxval(AT_HWCAP2)]` -- the kernel's statement
     * of this CPU's optional ISA extensions -- or `[0, 0]` off Android/Linux,
     * or null if the JVM could not allocate the result. Decoded by
     * [CpuFeatures]; on arm64 bit 17 of the first word is `sha3`, the one
     * every device in the 1.4.25 crash cluster lacked. Read-only and cheap.
     */
    @JvmStatic
    external fun nativeCpuFeatures(): LongArray?

    /**
     * Generates an ML-KEM-1024 keypair (one per connect).
     *
     * @return 2-element array `[publicKey (~1568 B), secretKey (~3168 B)]`.
     *         The caller keeps the secret key in memory only, for one connect
     *         (MR-703), and zeroizes it after the decapsulation.
     * @throws RuntimeException if the underlying KEM call fails.
     */
    @JvmStatic
    external fun nativeGenerateKeypair(): Array<ByteArray>

    /**
     * UNUSED by the app since MR-703 (no key is persisted); the export stays
     * until the native crate cleanup. Is a persisted ML-KEM secret key still
     * loadable by the native KEM?
     *
     * `ml-kem` enforces FIPS 203 §7.3 (the 3168-byte expanded decapsulation
     * key embeds `H(ek)`, which is recomputed on load and compared) where the
     * previous implementation checked only the length. A stored key that fails
     * this is not recoverable: the only correct reaction is to delete it and
     * generate a fresh keypair, which the server re-pins on the next handshake.
     * Without that branch an install with a damaged key would retry the same
     * unusable key on every connect, forever.
     */
    @JvmStatic
    external fun nativeStoredKeyUsable(clientSecretKey: ByteArray): Boolean

    /**
     * Decapsulates the server-supplied ML-KEM ciphertext and derives the
     * 32-byte WireGuard PSK via HKDF-SHA-256 mixed with the per-connect nonce,
     * after checking the server's key-confirmation tag (MR-2597).
     *
     * @param clientSecretKey this connect's ML-KEM-1024 sk (3168 B).
     * @param serverCiphertext the bytes from `ConnectResponse.rosenpassPublicKey`
     *                         (semantically repurposed — see Rust module doc).
     * @param serverNonce      the bytes from `ConnectResponse.rosenpassEndpoint`
     *                         (also repurposed): exactly 32 bytes.
     * @param serverConfirmTag the bytes of `ConnectResponse.pqKeyConfirmTag`, or
     *                         null when the server sent none (an older server:
     *                         derived unchecked, as before). Compared in
     *                         constant time before the PSK exists.
     * @param outPsk           a 32-byte array, written only on [DERIVE_OK].
     * @return [DERIVE_OK], [DERIVE_KEY_MISMATCH], [DERIVE_BAD_NONCE] or
     *         [DERIVE_FAILED].
     */
    @JvmStatic
    external fun nativeDeriveSharedPsk(
        clientSecretKey: ByteArray,
        serverCiphertext: ByteArray,
        serverNonce: ByteArray,
        serverConfirmTag: ByteArray?,
        outPsk: ByteArray,
    ): Int

    /**
     * Server-side encapsulation, exposed via JNI ONLY for unit-test use that
     * exercises the full client↔server roundtrip in-process.
     *
     * Production server-side encapsulation runs IN-PROCESS in the web backend
     * as pure JS (`@noble/post-quantum`, `birdo-web/.../birdo-pq.service.ts`)
     * and never touches this surface. `native/birdo-pq-server/` is a reference
     * implementation, not the production path — see its README.
     *
     * @return 2-element array `[ciphertext (~1568 B), psk (32 B)]`.
     */
    @JvmStatic
    external fun nativeEncapsulateForServer(
        clientPublicKey: ByteArray,
        serverNonce: ByteArray,
    ): Array<ByteArray>

    /** Returns the canonical PSK length the native lib will produce. */
    @JvmStatic
    external fun nativePskLength(): Int

    fun getNativeVersion(): String =
        if (isLoaded) runCatching { nativeVersion() }.getOrDefault("<error>") else "<not loaded>"

    // ── Idiomatic Kotlin wrappers ──────────────────────────────────────────

    /**
     * ML-KEM-1024 keypair for ONE connect. The secret key half is sensitive
     * material: it is never persisted (MR-703), and callers zeroize it as soon
     * as it has been handed to the native derive call.
     */
    data class StaticKeypair(val publicKey: ByteArray, val secretKey: ByteArray) {
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is StaticKeypair) return false
            return publicKey.contentEquals(other.publicKey) &&
                    secretKey.contentEquals(other.secretKey)
        }
        override fun hashCode(): Int =
            31 * publicKey.contentHashCode() + secretKey.contentHashCode()
    }

    /**
     * Typed wrapper around [nativeGenerateKeypair].
     *
     * @throws IllegalStateException if the native lib is not loaded.
     * @throws RuntimeException if the underlying KEM call fails.
     */
    fun generateKeypair(): StaticKeypair {
        check(isLoaded) { "rosenpass-jni not loaded" }
        val raw = nativeGenerateKeypair()
        require(raw.size == 2) { "nativeGenerateKeypair returned ${raw.size} elements, expected 2" }
        require(raw[0].size == PUBLIC_KEY_BYTES) {
            "ML-KEM-1024 pk must be $PUBLIC_KEY_BYTES B, got ${raw[0].size}"
        }
        require(raw[1].size == SECRET_KEY_BYTES) {
            "ML-KEM-1024 sk must be $SECRET_KEY_BYTES B, got ${raw[1].size}"
        }
        return StaticKeypair(publicKey = raw[0], secretKey = raw[1])
    }

    /**
     * UNUSED since MR-703 (nothing is persisted). Safe wrapper around [nativeStoredKeyUsable]. Returns false when the
     * native library is not loaded or the call throws, because the caller's
     * reaction either way is to discard the stored key and re-key — which is
     * always safe, just occasionally wasteful.
     */
    fun storedKeyUsable(clientSecretKey: ByteArray): Boolean {
        if (!isLoaded) return false
        return runCatching { nativeStoredKeyUsable(clientSecretKey) }.getOrDefault(false)
    }

    /** What one [deriveSharedPsk] came to. */
    sealed class Derivation {
        /** The 32-byte PSK. Never printed. */
        class Derived(val psk: ByteArray) : Derivation() {
            override fun toString(): String = "Derived([REDACTED])"
        }

        /**
         * MR-2597: the server's key-confirmation tag is not the one this
         * client derives, so the two sides disagree on the key. No PSK was
         * derived. A hard refusal: never a reason to take a classical PSK.
         */
        data object KeyMismatch : Derivation()

        /** Refused for any other reason; [status] is the native code. */
        data class Failed(val status: Int) : Derivation()
    }

    /**
     * Decapsulate, check the key-confirmation tag when there is one
     * ([serverConfirmTag] null: an older server), derive the PSK. [Derivation.Failed]
     * when the lib isn't loaded or the call threw; the output buffer is wiped
     * on every outcome but [Derivation.Derived].
     */
    fun deriveSharedPsk(
        clientSecretKey: ByteArray,
        serverCiphertext: ByteArray,
        serverNonce: ByteArray,
        serverConfirmTag: ByteArray?,
    ): Derivation {
        if (!isLoaded) return Derivation.Failed(DERIVE_FAILED)
        val out = ByteArray(PSK_BYTES)
        val status = runCatching {
            nativeDeriveSharedPsk(clientSecretKey, serverCiphertext, serverNonce, serverConfirmTag, out)
        }.getOrDefault(DERIVE_FAILED)
        return when (status) {
            DERIVE_OK -> Derivation.Derived(out)
            DERIVE_KEY_MISMATCH -> {
                out.fill(0)
                Derivation.KeyMismatch
            }
            else -> {
                out.fill(0)
                Derivation.Failed(status)
            }
        }
    }
}
