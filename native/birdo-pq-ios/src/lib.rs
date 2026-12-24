//! BirdoPQ v1 — ML-KEM-1024 PSK derivation (C ABI for iOS / Swift).
//!
//! This crate is a thin, stateless C-ABI wrapper around the same
//! ML-KEM-1024 + HKDF-SHA-256 construction used by:
//!   - `birdo-client-mobile/native/rosenpass-jni/src/handshake.rs` (Android)
//!   - `birdo-client-desktop/src-tauri/src/vpn/birdo_pq.rs`        (Desktop)
//!   - `birdo-web/backend/src/vpn/birdo-pq.service.ts`             (Server)
//!
//! Algorithm (canonical):
//!
//! ```text
//! ss  = ML-KEM-1024.Decap(sk_client, ct_server)        (32 B)
//! psk = HKDF-SHA-256(IKM = ss, salt = "BirdoPQ-v1-PSK", info = nonce)[..32]
//! ```
//!
//! ## Key confirmation (MR-2597)
//!
//! Since contract 1.1.0 (birdo-web #968) the server also sends
//! `pqKeyConfirmTag`:
//!
//! ```text
//! tag = HKDF-SHA-256(IKM = ss, salt = "BirdoPQ-v1-PSK",
//!                    info = "BirdoPQ-v1-KeyConfirm" || nonce)[..32]
//! ```
//!
//! The same PRK as the PSK, expanded under an info string the PSK's (the bare
//! nonce) never equals, so the tag says nothing about the PSK.
//! `birdo_pq_derive_psk` derives it from its own shared secret and compares
//! it with the server's in constant time BEFORE the PSK exists; a tag that
//! does not match is `BIRDO_PQ_ERR_KEY_MISMATCH` and no PSK is written. ML-KEM
//! never fails on a wrong key (implicit rejection), so before the tag a
//! disagreement showed up only as a WireGuard handshake that never completed.
//! No tag (an older server) derives the PSK unchecked, as before. The same
//! check as Desktop-Client #476 (`src-tauri/src/vpn/birdo_pq.rs`) and
//! Android's `rosenpass-jni`, with the same two pinned vectors.
//!
//! The nonce is exactly the 32 bytes the server mints (MR-2417 review L1):
//! with the tag stripped, a nonce rewritten to "BirdoPQ-v1-KeyConfirm" ||
//! nonce (53 bytes) would make this client's PSK the tag the honest answer
//! published.
//!
//! Sizes (FIPS 203 ML-KEM-1024):
//!   pk  = 1568 B    sk = 3168 B    ct = 1568 B    psk = 32 B
//!
//! ## C ABI contract
//!
//! All entry points are stateless. Caller owns every buffer; this library
//! never allocates memory the caller has to free. Return code:
//!   0 = success
//!  <0 = failure (see `BirdoPqStatus`)
//!
//! Persistent storage of the secret key is the Swift caller's job
//! (Keychain item with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
//! That keeps every bit of long-lived secret material under iOS's hardware-
//! backed key protection — better than what we can do from Rust.

#![deny(unsafe_op_in_unsafe_fn)]
#![allow(clippy::missing_safety_doc)]

use hkdf::hmac::digest::{CtOutput, Output};
use hkdf::Hkdf;
use ml_kem::array::Array;
use ml_kem::kem::{Decapsulate, Encapsulate, Generate, KeyExport};
use ml_kem::ml_kem_1024::{DecapsulationKey, EncapsulationKey};
use ml_kem::{ExpandedDecapsulationKey, MlKem1024};
// The 3168-byte expanded encoding is what is already in every device's
// Keychain (service "app.birdo.vpn.pq", 1568 + 3168 = 4736 B). ml-kem 0.3
// deprecated it in favour of a 64-byte seed, but the seed cannot be recovered
// from an expanded key, so adopting the seed form would make every existing
// install unreadable. Deliberate, reviewed, pinned.
#[allow(deprecated)]
use ml_kem::ExpandedKeyEncoding;
use sha2::Sha256;
use zeroize::{Zeroize, Zeroizing};

/// The expanded (legacy, on-Keychain) decapsulation-key array type.
type StoredDk = ExpandedDecapsulationKey<MlKem1024>;

/// FIPS 203 ML-KEM-1024 sizes — must match every other BirdoPQ impl.
pub const BIRDO_PQ_PUBLIC_KEY_LEN: usize = 1568;
pub const BIRDO_PQ_SECRET_KEY_LEN: usize = 3168;
pub const BIRDO_PQ_CIPHERTEXT_LEN: usize = 1568;
pub const BIRDO_PQ_PSK_LEN: usize = 32;
/// The server-minted per-connect nonce (the HKDF `info`): exactly the 32 bytes
/// birdo-web mints (`PQ_NONCE_BYTES`). MR-2597 (MR-2417 review L1) narrowed it
/// from MR-745's 1..=64, as Desktop's `NONCE_BYTES` and Android's
/// `BirdoPqWire.NONCE_BYTES` and `handshake::NONCE_LEN`.
pub const BIRDO_PQ_NONCE_LEN: usize = 32;
/// MR-2597: the key-confirmation tag's length, one SHA-256 output.
pub const BIRDO_PQ_CONFIRM_TAG_LEN: usize = 32;

const HKDF_SALT: &[u8] = b"BirdoPQ-v1-PSK";
/// MR-2597: the HKDF `info` prefix of the key-confirmation tag; the nonce
/// follows it. Byte-identical to birdo-web's `CONFIRM_INFO_LABEL` and
/// Desktop's `CONFIRM_LABEL`. Changing it refuses every connect to a server
/// that sends the tag.
const CONFIRM_LABEL: &[u8] = b"BirdoPQ-v1-KeyConfirm";

/// Status codes returned by every C entry point.
#[repr(i32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BirdoPqStatus {
    Ok = 0,
    NullPointer = -1,
    BufferSizeMismatch = -2,
    /// ML-KEM rejected the secret key as malformed.
    BadSecretKey = -3,
    /// ML-KEM rejected the ciphertext as malformed (wrong length, etc.).
    BadCiphertext = -4,
    /// The per-connect nonce is not exactly `BIRDO_PQ_NONCE_LEN` bytes.
    BadNonce = -5,
    /// MR-2597: the server's key-confirmation tag does not match the key this
    /// client derived (or is not 32 bytes). No PSK was derived. A hard
    /// refusal: never a reason to take a classical PSK.
    KeyMismatch = -6,
    /// Internal error (HKDF expand failed, etc.). Should not happen.
    Internal = -99,
}

// ── Size accessors so Swift can sanity-check buffer sizes at runtime ──────

#[no_mangle]
pub extern "C" fn birdo_pq_public_key_len() -> usize {
    BIRDO_PQ_PUBLIC_KEY_LEN
}
#[no_mangle]
pub extern "C" fn birdo_pq_secret_key_len() -> usize {
    BIRDO_PQ_SECRET_KEY_LEN
}
#[no_mangle]
pub extern "C" fn birdo_pq_ciphertext_len() -> usize {
    BIRDO_PQ_CIPHERTEXT_LEN
}
#[no_mangle]
pub extern "C" fn birdo_pq_psk_len() -> usize {
    BIRDO_PQ_PSK_LEN
}

// ── Keypair generation ────────────────────────────────────────────────────

/// Generate a fresh ML-KEM-1024 keypair.
///
/// `out_pk` MUST point to at least `BIRDO_PQ_PUBLIC_KEY_LEN` bytes.
/// `out_sk` MUST point to at least `BIRDO_PQ_SECRET_KEY_LEN` bytes.
///
/// On `Ok`, both buffers are fully written. On any error, the buffers are
/// zeroed before return so partial / undefined material can't leak.
#[no_mangle]
pub unsafe extern "C" fn birdo_pq_generate_keypair(
    out_pk: *mut u8,
    out_pk_len: usize,
    out_sk: *mut u8,
    out_sk_len: usize,
) -> i32 {
    if out_pk.is_null() || out_sk.is_null() {
        return BirdoPqStatus::NullPointer as i32;
    }
    if out_pk_len < BIRDO_PQ_PUBLIC_KEY_LEN || out_sk_len < BIRDO_PQ_SECRET_KEY_LEN {
        return BirdoPqStatus::BufferSizeMismatch as i32;
    }

    // `try_generate()`, NOT `generate()`. `Generate::generate()` is
    // `generate_from_rng(&mut UnwrapErr(SysRng))` (crypto-common
    // `src/generate.rs`), documented "will panic in the event the system's
    // ambient RNG experiences an internal failure" -- and this crate sets
    // panic = "abort", so on iOS that panic is an abort inside a Swift call
    // with no status code to return. `pqcrypto-internals` had the identical
    // defect (`getrandom::fill(buf).expect("RNG Failed")`); migrating to
    // ml-kem moved that panic, it did not remove it. BIRDO_PQ_ERR_INTERNAL is
    // a status Swift already handles.
    let Ok(dk) = DecapsulationKey::try_generate() else {
        return BirdoPqStatus::Internal as i32;
    };
    let pk_bytes = dk.encapsulation_key().to_bytes();
    // NOT `KeyExport::to_bytes()`: that returns the 64-byte seed and PANICS for
    // keys loaded from the expanded form. The Keychain blob is the 3168-byte
    // expanded encoding, and the assertion below is what makes a wrong call
    // loud instead of silently changing every stored key.
    #[allow(deprecated)]
    let sk_bytes = Zeroizing::new(dk.to_expanded_bytes());
    if pk_bytes.len() != BIRDO_PQ_PUBLIC_KEY_LEN || sk_bytes.len() != BIRDO_PQ_SECRET_KEY_LEN {
        return BirdoPqStatus::Internal as i32;
    }

    // Wrap caller buffers as slices for the copy.
    // SAFETY: caller asserts `out_pk` / `out_sk` are valid for the declared
    // lengths and writable. We only write `BIRDO_PQ_*_LEN` bytes.
    unsafe {
        std::ptr::copy_nonoverlapping(pk_bytes.as_ptr(), out_pk, BIRDO_PQ_PUBLIC_KEY_LEN);
        std::ptr::copy_nonoverlapping(sk_bytes.as_ptr(), out_sk, BIRDO_PQ_SECRET_KEY_LEN);
    }
    BirdoPqStatus::Ok as i32
}

// ── PSK derivation (client side) ──────────────────────────────────────────

/// Decapsulate `ct` with `sk`, then HKDF-SHA-256 it through `nonce` into a
/// 32-byte WireGuard PSK.
///
/// ML-KEM is implicit-rejection: a malformed ciphertext won't error here,
/// it'll yield a deterministic random shared secret, whose PSK won't match
/// the server's. This is the desired behaviour — it prevents an attacker from
/// probing decap success by observing client behaviour.
///
/// MR-2597: `confirm_tag` is the server's `pqKeyConfirmTag`, decoded. When it
/// is given, the shared secret is checked against it first, in constant time,
/// and a tag that does not match, or is not `BIRDO_PQ_CONFIRM_TAG_LEN` bytes,
/// returns `KeyMismatch` with nothing written to `out_psk`. NULL with length 0
/// means the server sent none (an older server): the PSK is derived
/// unchecked, as before. `nonce` must be exactly `BIRDO_PQ_NONCE_LEN` bytes.
///
/// `out_psk` MUST point to at least `BIRDO_PQ_PSK_LEN` bytes. It is written
/// only on `Ok`.
#[no_mangle]
pub unsafe extern "C" fn birdo_pq_derive_psk(
    sk: *const u8,
    sk_len: usize,
    ct: *const u8,
    ct_len: usize,
    nonce: *const u8,
    nonce_len: usize,
    confirm_tag: *const u8,
    confirm_tag_len: usize,
    out_psk: *mut u8,
    out_psk_len: usize,
) -> i32 {
    if sk.is_null() || ct.is_null() || out_psk.is_null() {
        return BirdoPqStatus::NullPointer as i32;
    }
    if sk_len != BIRDO_PQ_SECRET_KEY_LEN {
        return BirdoPqStatus::BadSecretKey as i32;
    }
    if ct_len != BIRDO_PQ_CIPHERTEXT_LEN {
        return BirdoPqStatus::BadCiphertext as i32;
    }
    if out_psk_len < BIRDO_PQ_PSK_LEN {
        return BirdoPqStatus::BufferSizeMismatch as i32;
    }
    // A null pointer with a non-zero length is an API misuse.
    if nonce.is_null() && nonce_len != 0 {
        return BirdoPqStatus::NullPointer as i32;
    }
    if confirm_tag.is_null() && confirm_tag_len != 0 {
        return BirdoPqStatus::NullPointer as i32;
    }
    // MR-2597 (MR-2417 review L1): exactly the 32 bytes the server mints. MR-745
    // bounded it to 1..=64; an empty one used to be accepted, which derived the
    // PSK with no per-connect separation.
    if nonce_len != BIRDO_PQ_NONCE_LEN {
        return BirdoPqStatus::BadNonce as i32;
    }

    // SAFETY: caller asserted lengths and validity above.
    let sk_slice = unsafe { std::slice::from_raw_parts(sk, sk_len) };
    let ct_slice = unsafe { std::slice::from_raw_parts(ct, ct_len) };
    let nonce_slice = unsafe { std::slice::from_raw_parts(nonce, nonce_len) };
    // MR-2597: NULL is "no tag" (an older server). A non-NULL pointer with
    // length 0 is a tag of 0 bytes, which never matches.
    let tag_slice = if confirm_tag.is_null() {
        None
    } else if confirm_tag_len == 0 {
        Some(&[][..])
    } else {
        // SAFETY: caller asserts `confirm_tag` is valid for `confirm_tag_len`.
        Some(unsafe { std::slice::from_raw_parts(confirm_tag, confirm_tag_len) })
    };

    let mut psk = Zeroizing::new([0u8; BIRDO_PQ_PSK_LEN]);
    let status = derive_psk_into(sk_slice, ct_slice, nonce_slice, tag_slice, &mut psk);
    if status == BirdoPqStatus::Ok {
        // SAFETY: out_psk validated above.
        unsafe {
            std::ptr::copy_nonoverlapping(psk.as_ptr(), out_psk, BIRDO_PQ_PSK_LEN);
        }
    }
    status as i32
}

/// `birdo_pq_derive_psk` after its pointer, length and nonce checks:
/// decapsulate, check the tag when there is one, derive. Any nonce length is
/// taken here, so the install-base vector (a 33-byte nonce minted before the
/// rule) can still be replayed; every Swift call goes through the C entry.
fn derive_psk_into(
    sk: &[u8],
    ct: &[u8],
    nonce: &[u8],
    confirm_tag: Option<&[u8]>,
    psk: &mut [u8; BIRDO_PQ_PSK_LEN],
) -> BirdoPqStatus {
    // ml-kem enforces FIPS 203 §7.3 here (the expanded key embeds H(ek), which
    // is recomputed and compared) where pqcrypto's from_bytes was a length
    // check only. A stored key that fails this is not recoverable, so Swift
    // MUST treat BAD_SECRET_KEY as "discard the Keychain item and re-key"
    // rather than retrying it on every connect. See birdo_pq_stored_key_usable.
    // MR-2122: `Array` has no Drop of its own, so this stack copy of the
    // expanded secret key is wiped by hand before either outcome returns.
    let Ok(mut enc) = StoredDk::try_from(sk) else {
        return BirdoPqStatus::BadSecretKey;
    };
    #[allow(deprecated)]
    let loaded = DecapsulationKey::from_expanded_bytes(&enc);
    enc.zeroize();
    let Ok(sk_obj) = loaded else {
        return BirdoPqStatus::BadSecretKey;
    };
    let ct_obj = match Array::try_from(ct) {
        Ok(c) => c,
        Err(_) => return BirdoPqStatus::BadCiphertext,
    };

    // Infallible by design (implicit rejection). Do NOT turn it into a
    // Result: the key-confirmation check below tells a mismatch apart once
    // per key and after the fact, which is not the decapsulation oracle the
    // construction exists to deny.
    let mut ss = sk_obj.decapsulate(&ct_obj);
    // `SharedKey` is a plain `Array<u8, U32>` with no Drop impl of its own, so
    // BOTH copies have to be wiped by hand: the `Vec` below (via `Zeroizing`)
    // and `ss` itself, which would otherwise be left on the stack holding the
    // raw shared secret. `hybrid-array`'s `zeroize` feature is enabled in the
    // resolved graph (pulled in by `ml-kem/zeroize`), which is what makes
    // `Array: Zeroize` available.
    let mut ss_bytes = Zeroizing::new(ss.to_vec());

    // MR-2597: confirm the key BEFORE the PSK exists. A tag that does not
    // match ends the derivation here, so there is no PSK to use or to leak.
    let confirmed = match confirm_tag {
        // An older server sends no tag: derived unchecked, as before.
        None => true,
        Some(theirs) => confirm_tag_matches(&ss_bytes, nonce, theirs),
    };
    let status = if confirmed {
        if hkdf_to_psk(&ss_bytes, nonce, psk.as_mut_slice()) {
            BirdoPqStatus::Ok
        } else {
            BirdoPqStatus::Internal
        }
    } else {
        BirdoPqStatus::KeyMismatch
    };
    ss_bytes.fill(0);
    ss.zeroize();
    status
}

/// `psk = HKDF-SHA-256(IKM = ss, salt = HKDF_SALT, info = nonce)`, written
/// into `psk`. False only if HKDF refuses the output length.
///
/// MR-2112: `Hkdf::new` drops the 32-byte PRK = HMAC(salt, ss) unwiped: it is
/// a plain `Array`, with no Drop. Extracting by hand keeps the PRK so it can
/// be wiped. The PRK-keyed HMAC state inside `Hkdf` IS now wiped on drop: the
/// `sha2` `zeroize` feature (sha2 0.11.1 `Cargo.toml:52`, `zeroize =
/// ["digest/zeroize"]`) gives `Sha256VarCore` a zeroizing `Drop` and
/// `ZeroizeOnDrop` (`src/block_api.rs:94-104`), and `hmac` 0.13 `HmacCore`
/// holds exactly two such cores, `digest` and `opad_digest`
/// (`src/block_api.rs:14-17`); `digest/zeroize` also enables
/// `block-buffer/zeroize` (digest 0.11.3 `Cargo.toml` features), which wipes the
/// buffered input on drop (block-buffer 0.12.1 `src/lib.rs:424-437`). hkdf
/// 0.13 still drops the PRK unwiped (`Hkdf::new` is `let (_, hkdf) =
/// Self::extract(..)`, `src/lib.rs:94-97`), so the by-hand extract stays.
fn hkdf_to_psk(shared_secret: &[u8], nonce: &[u8], psk: &mut [u8]) -> bool {
    let (mut prk, hk) = Hkdf::<Sha256>::extract(Some(HKDF_SALT), shared_secret);
    let ok = hk.expand(nonce, psk).is_ok();
    prk.as_mut_slice().zeroize();
    ok
}

/// MR-2597: the key-confirmation tag for a shared secret and nonce,
/// HKDF-SHA-256(IKM = ss, salt = `HKDF_SALT`, info = `CONFIRM_LABEL` || nonce,
/// L = 32): the value the server sends as `pqKeyConfirmTag`. `expand_multi_info`
/// concatenates the two parts, with no length prefix, exactly as birdo-web
/// builds `info`. The PRK is extracted by hand and wiped, as in `hkdf_to_psk`
/// (MR-2112), before the expand's result is looked at. None only if HKDF
/// refuses the length, which 32 never is.
fn hkdf_confirm_tag(
    shared_secret: &[u8],
    nonce: &[u8],
) -> Option<Zeroizing<[u8; BIRDO_PQ_CONFIRM_TAG_LEN]>> {
    let (mut prk, hk) = Hkdf::<Sha256>::extract(Some(HKDF_SALT), shared_secret);
    let mut tag = Zeroizing::new([0u8; BIRDO_PQ_CONFIRM_TAG_LEN]);
    let expanded = hk.expand_multi_info(&[CONFIRM_LABEL, nonce], tag.as_mut_slice());
    prk.as_mut_slice().zeroize();
    expanded.ok()?;
    Some(tag)
}

/// MR-2597: whether `theirs` is the key-confirmation tag for `shared_secret`
/// and `nonce`. The comparison is constant-time: `CtOutput`'s `PartialEq`
/// (digest's type for MAC tags, `ctutils::CtEq` over every byte), never `==`
/// on byte slices, which returns at the first byte that differs. The length
/// is public and is checked first: a tag of any other length does not match.
/// The same comparison as Desktop's `confirm_tag_matches`.
fn confirm_tag_matches(shared_secret: &[u8], nonce: &[u8], theirs: &[u8]) -> bool {
    let Ok(theirs) = Output::<Sha256>::try_from(theirs) else {
        return false;
    };
    let Some(ours) = hkdf_confirm_tag(shared_secret, nonce) else {
        return false;
    };
    CtOutput::<Sha256>::new(Output::<Sha256>::from(*ours)) == CtOutput::<Sha256>::new(theirs)
}

// -- Implementation identity + stored-key triage --------------------------

/// Which ML-KEM implementation this library was built with, as a NUL-terminated
/// C string with static lifetime. Never null, never freed by the caller.
///
/// Android has had `nativeImplName` since the 1.4.25 SIGILL post-mortem and it
/// is the only field signal that attributes a native crash to an
/// implementation. iOS had no equivalent, so an Apple-side crash in the same
/// class was invisible in crash reports. It is `"mlkem1024-rustcrypto"` for
/// `RustCrypto` `ml-kem`; it was `"mlkem1024-clean"` when this crate linked
/// `PQClean`'s portable CLEAN C. Swift should attach it to crash metadata.
#[no_mangle]
pub extern "C" fn birdo_pq_impl_name() -> *const core::ffi::c_char {
    PQ_IMPL_NAME.as_ptr().cast::<core::ffi::c_char>()
}

/// Build-time implementation name, NUL-terminated for the C ABI.
const PQ_IMPL_NAME: &str = "mlkem1024-rustcrypto\0";

/// Is this Keychain-persisted secret key still loadable by the linked KEM?
///
/// Returns 1 for yes, 0 for no. `ml-kem` enforces FIPS 203 §7.3, where
/// `pqcrypto-mlkem` checked only the length, so a stored key that is corrupted
/// in a way that survives the length check is now a hard rejection rather than
/// a decapsulation to garbage. On 0 the Swift caller MUST delete the Keychain
/// item and generate a fresh keypair; otherwise the same unusable key is
/// retried on every connect forever.
#[no_mangle]
pub unsafe extern "C" fn birdo_pq_stored_key_usable(sk: *const u8, sk_len: usize) -> i32 {
    if sk.is_null() || sk_len != BIRDO_PQ_SECRET_KEY_LEN {
        return 0;
    }
    // SAFETY: caller asserts `sk` is valid for `sk_len` bytes; length checked.
    let sk_slice = unsafe { std::slice::from_raw_parts(sk, sk_len) };
    // MR-2122: the stack copy of the expanded secret key is wiped by hand, as
    // in `birdo_pq_derive_psk`.
    let Ok(mut enc) = StoredDk::try_from(sk_slice) else {
        return 0;
    };
    #[allow(deprecated)]
    let ok = DecapsulationKey::from_expanded_bytes(&enc).is_ok();
    enc.zeroize();
    i32::from(ok)
}

// ── Test-only export, PRESENT in release builds ───────────────────────────
//
// MR-2119: this heading used to say the export below was "compiled out" of
// release builds. It is not: it is an unconditional `#[no_mangle] pub extern
// "C"` function, declared in include/birdo_pq_ios.h and listed in
// scripts/build-birdo-pq-xcframework.sh, so it ships in the release
// XCFramework. No Swift code calls it (scripts/check_pq_ios_wiring.sh lists it
// as TEST_ONLY and fails the build on any other export without a call site).

/// Server-side encapsulation. ONLY exposed so this crate's `cargo test` can
/// do a self-contained round trip without the backend. Not part of the
/// production API surface: no Swift call site exists, and it bounds the nonce
/// less strictly than `birdo_pq_derive_psk` (an empty nonce is accepted). The
/// test-named symbol is what makes a release that ever called it easy to grep
/// for.
#[no_mangle]
pub unsafe extern "C" fn birdo_pq_test_encapsulate(
    pk: *const u8,
    pk_len: usize,
    out_ct: *mut u8,
    out_ct_len: usize,
    out_psk: *mut u8,
    out_psk_len: usize,
    nonce: *const u8,
    nonce_len: usize,
) -> i32 {
    if pk.is_null() || out_ct.is_null() || out_psk.is_null() {
        return BirdoPqStatus::NullPointer as i32;
    }
    if pk_len != BIRDO_PQ_PUBLIC_KEY_LEN {
        return BirdoPqStatus::BufferSizeMismatch as i32;
    }
    if out_ct_len < BIRDO_PQ_CIPHERTEXT_LEN || out_psk_len < BIRDO_PQ_PSK_LEN {
        return BirdoPqStatus::BufferSizeMismatch as i32;
    }
    if nonce.is_null() && nonce_len != 0 {
        return BirdoPqStatus::NullPointer as i32;
    }

    // SAFETY: validated above.
    let pk_slice = unsafe { std::slice::from_raw_parts(pk, pk_len) };
    let nonce_slice: &[u8] = if nonce_len == 0 {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(nonce, nonce_len) }
    };

    let pk_obj = match Array::try_from(pk_slice) {
        Ok(enc) => match EncapsulationKey::new(&enc) {
            Ok(ek) => ek,
            // FIPS 203 §7.2: non-canonical coefficients are rejected, which
            // pqcrypto's length-only from_bytes accepted.
            Err(_) => return BirdoPqStatus::BadCiphertext as i32,
        },
        Err(_) => return BirdoPqStatus::BadCiphertext as i32,
    };
    // `encapsulate()` DOES still use the ambient-RNG unwrap: `kem` 0.3.0
    // declares no `TryEncapsulate`, and the only fallible door is
    // `encapsulate_deterministic`, behind the `hazmat` feature this crate
    // keeps out of its non-dev dependencies. This export is test-only (see the
    // doc comment above) and no shipped Swift path reaches it.
    let (ct, mut ss) = pk_obj.encapsulate();
    let mut ss_bytes = Zeroizing::new(ss.to_vec());
    let ct_bytes = ct;

    let mut psk = Zeroizing::new([0u8; BIRDO_PQ_PSK_LEN]);
    if !hkdf_to_psk(&ss_bytes, nonce_slice, psk.as_mut_slice()) {
        ss_bytes.fill(0);
        ss.zeroize();
        return BirdoPqStatus::Internal as i32;
    }
    ss_bytes.fill(0);
    ss.zeroize();

    // SAFETY: caller buffers validated above.
    unsafe {
        std::ptr::copy_nonoverlapping(ct_bytes.as_ptr(), out_ct, BIRDO_PQ_CIPHERTEXT_LEN);
        std::ptr::copy_nonoverlapping(psk.as_ptr(), out_psk, BIRDO_PQ_PSK_LEN);
    }
    BirdoPqStatus::Ok as i32
}

#[cfg(test)]
mod acvp {
    // MR-1432: NIST's ACVP ML-KEM-1024 vectors through this file's C ABI, the
    // functions the Swift client calls: `birdo_pq_derive_psk`,
    // `birdo_pq_stored_key_usable` and `birdo_pq_test_encapsulate`. The vectors and
    // the tests are shared with the Android and the server crate:
    // native/testdata/birdo_pq_acvp.rs and birdo_pq_acvp_client.rs.
    use super::*;

    const ACVP_JSON: &str = include_str!("../../testdata/acvp-ml-kem-1024.json");
    const ACVP_NONCE: &[u8; BIRDO_PQ_NONCE_LEN] = b"MR-1432 ACVP decapsulation nonce";

    // KeyGen_internal(d, z), through the library: `birdo_pq_generate_keypair`
    // makes its key from the system RNG.
    fn acvp_keygen(seed: &[u8]) -> (Vec<u8>, Vec<u8>) {
        let dk = DecapsulationKey::from_seed(Array::try_from(seed).expect("a 64-byte d || z"));
        #[allow(deprecated)]
        let expanded = dk.to_expanded_bytes();
        let ek = dk.encapsulation_key().to_bytes().to_vec();
        (ek, expanded.to_vec())
    }

    // Encaps_internal(ek, m), through the library: the C ABI draws its own m.
    fn acvp_encaps(ek: &[u8], m: &[u8]) -> Option<(Vec<u8>, Vec<u8>)> {
        let ek = EncapsulationKey::new(&Array::try_from(ek).ok()?).ok()?;
        let (ct, key) = ek.encapsulate_deterministic(&Array::try_from(m).expect("a 32-byte m"));
        Some((ct.to_vec(), key.to_vec()))
    }

    // The C ABI returns no K, so K is read with the loading `derive_psk_into`
    // does: the stored encoding, then the FIPS 203 7.3 check. `acvp_psk` runs
    // the C entry itself.
    fn acvp_decaps(dk: &[u8], ct: &[u8]) -> Option<Vec<u8>> {
        let enc = StoredDk::try_from(dk).ok()?;
        #[allow(deprecated)]
        let dk = DecapsulationKey::from_expanded_bytes(&enc).ok()?;
        let ct = Array::try_from(ct).expect("a 1568-byte c");
        Some(dk.decapsulate(&ct).to_vec())
    }

    fn acvp_server_encaps(ek: &[u8]) -> Option<(Vec<u8>, Vec<u8>, Vec<u8>)> {
        let mut ct = vec![0u8; BIRDO_PQ_CIPHERTEXT_LEN];
        let mut psk = vec![0u8; BIRDO_PQ_PSK_LEN];
        let status = unsafe {
            birdo_pq_test_encapsulate(
                ek.as_ptr(),
                ek.len(),
                ct.as_mut_ptr(),
                ct.len(),
                psk.as_mut_ptr(),
                psk.len(),
                ACVP_NONCE.as_ptr(),
                ACVP_NONCE.len(),
            )
        };
        (status == BirdoPqStatus::Ok as i32).then(|| (ct, ACVP_NONCE.to_vec(), psk))
    }

    fn acvp_dk_accepted(dk: &[u8]) -> bool {
        unsafe { birdo_pq_stored_key_usable(dk.as_ptr(), dk.len()) == 1 }
    }

    fn acvp_psk(dk: &[u8], ct: &[u8], nonce: &[u8], tag: Option<&[u8]>) -> Option<Vec<u8>> {
        let mut psk = vec![0u8; BIRDO_PQ_PSK_LEN];
        let (tag_ptr, tag_len) = tag.map_or((std::ptr::null(), 0), |t| (t.as_ptr(), t.len()));
        let status = unsafe {
            birdo_pq_derive_psk(
                dk.as_ptr(),
                dk.len(),
                ct.as_ptr(),
                ct.len(),
                nonce.as_ptr(),
                nonce.len(),
                tag_ptr,
                tag_len,
                psk.as_mut_ptr(),
                psk.len(),
            )
        };
        (status == BirdoPqStatus::Ok as i32).then_some(psk)
    }

    // MR-3353: what birdo_pq_wiping.rs reads and checks.
    const WIPING_SOURCE: &str = include_str!("lib.rs");
    const WIPING_SHARED_SECRET: &[(&str, &str)] = &[
        ("fn derive_psk_into(", "mut ss = "),
        ("fn birdo_pq_test_encapsulate(", "mut ss) = "),
    ];
    const WIPING_PRK: &[&str] = &["fn hkdf_to_psk(", "fn hkdf_confirm_tag("];
    const WIPING_CANNOT_FAIL: &[&str] = &[];

    include!("../../testdata/birdo_pq_acvp.rs");
    include!("../../testdata/birdo_pq_acvp_client.rs");
    include!("../../testdata/birdo_pq_wiping.rs");
    include!("../../testdata/birdo_pq_wiping_client.rs");
}

#[cfg(test)]
mod tests {
    use super::*;

    include!("../../testdata/birdo_pq_kat_vectors.rs");

    fn unhex(s: &str) -> Vec<u8> {
        hex::decode(s).expect("fixture hex")
    }

    /// A-M76: pins the exact SHA-256 / HKDF-SHA-256 outputs. The expected hex
    /// was captured from the sha2 0.10 / hkdf 0.12 build and must not change
    /// across the sha2 0.11 / hkdf 0.13 / digest 0.11 move. The same constants
    /// are asserted in all three native crates (cross-implementation check).
    #[test]
    fn hash_stack_outputs_are_pinned() {
        // SHA-256("abc"), FIPS 180-2 appendix B.1.
        let digest = <Sha256 as sha2::Digest>::digest(b"abc");
        assert_eq!(
            hex::encode(digest),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );

        // RFC 5869 appendix A.1 (HKDF-SHA-256 test case 1).
        let ikm = [0x0bu8; 22];
        let salt: Vec<u8> = (0x00u8..=0x0c).collect();
        let info: Vec<u8> = (0xf0u8..=0xf9).collect();
        let mut okm = [0u8; 42];
        Hkdf::<Sha256>::new(Some(&salt), &ikm)
            .expand(&info, &mut okm)
            .expect("length OK");
        assert_eq!(
            hex::encode(okm),
            "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"
        );

        // The crate's own derivation (BirdoPQ salt) on a fixed input.
        let ss = [0x42u8; 32];
        let nonce = [0x24u8; 32];
        let psk: Vec<u8> = {
            let mut p = vec![0u8; BIRDO_PQ_PSK_LEN];
            assert!(hkdf_to_psk(&ss, &nonce, &mut p));
            p
        };
        assert_eq!(
            hex::encode(psk),
            "7b7fad70ecc0971d17b32a8409159faf20014e168e816c02b7739572a1fab11c"
        );
    }

    fn psk_via_c_abi(sk: &[u8], ct: &[u8], nonce: &[u8]) -> Result<Vec<u8>, i32> {
        tagged_psk_via_c_abi(sk, ct, nonce, None)
    }

    /// The C entry with the server's key-confirmation tag (None: NULL, 0, the
    /// older server's answer). On an error the output buffer must come back
    /// untouched: it is pre-filled with 0xAA and checked.
    fn tagged_psk_via_c_abi(
        sk: &[u8],
        ct: &[u8],
        nonce: &[u8],
        tag: Option<&[u8]>,
    ) -> Result<Vec<u8>, i32> {
        let mut psk = vec![0xaau8; BIRDO_PQ_PSK_LEN];
        let (tag_ptr, tag_len) = match tag {
            Some(t) => (t.as_ptr(), t.len()),
            None => (std::ptr::null(), 0),
        };
        let r = unsafe {
            birdo_pq_derive_psk(
                sk.as_ptr(),
                sk.len(),
                ct.as_ptr(),
                ct.len(),
                nonce.as_ptr(),
                nonce.len(),
                tag_ptr,
                tag_len,
                psk.as_mut_ptr(),
                psk.len(),
            )
        };
        if r == 0 {
            Ok(psk)
        } else {
            assert_eq!(
                psk,
                vec![0xaau8; BIRDO_PQ_PSK_LEN],
                "status {r} wrote a PSK"
            );
            Err(r)
        }
    }

    /// The only test in this crate that can detect byte-incompatibility with
    /// the PRODUCTION server, which encapsulates with `@noble/post-quantum` and
    /// not with Rust. Vectors: `native/testdata/birdo-pq-ml-kem-1024.kat.json`,
    /// a byte-for-byte copy of the backend's own fixture.
    #[test]
    fn kat_vs_noble() {
        let seed = Array::try_from(&unhex(NOBLE_KEYGEN_SEED_HEX)[..]).expect("64-byte seed");
        let dk = DecapsulationKey::from_seed(seed);

        assert_eq!(
            dk.encapsulation_key().to_bytes().as_slice(),
            &unhex(NOBLE_EK_HEX)[..],
            "ek from the KAT seed must equal publicKeyB64"
        );
        #[allow(deprecated)]
        let dk_bytes = dk.to_expanded_bytes();
        assert_eq!(
            dk_bytes.as_slice(),
            &unhex(NOBLE_DK_HEX)[..],
            "expanded dk must equal secretKeyB64"
        );

        let m = Array::try_from(&unhex(NOBLE_ENCAPS_RANDOMNESS_HEX)[..]).expect("32-byte m");
        let (ct, ss) = dk.encapsulation_key().encapsulate_deterministic(&m);
        assert_eq!(
            ct.as_slice(),
            &unhex(NOBLE_CT_HEX)[..],
            "ct must equal cipherTextB64"
        );
        assert_eq!(
            ss.as_slice(),
            &unhex(NOBLE_SS_HEX)[..],
            "ss must equal sharedSecretB64"
        );

        // The production C-ABI path, on the server's own stored key.
        let psk = psk_via_c_abi(
            &unhex(NOBLE_DK_HEX),
            &unhex(NOBLE_CT_HEX),
            &unhex(NOBLE_NONCE_HEX),
        )
        .expect("derive_psk on the server fixture");
        assert_eq!(psk, unhex(NOBLE_PSK_HEX), "psk must equal presharedKeyB64");
    }

    /// The install-base guard: a real `PQClean`-produced 3168-byte key, which is
    /// what sits in the Keychain of every device that installed 1.4.29 or
    /// earlier. Never delete this test.
    #[test]
    fn stored_pqclean_dk_loads_and_derives_same_psk() {
        let sk = unhex(PQCLEAN_DK_HEX);
        assert_eq!(sk.len(), BIRDO_PQ_SECRET_KEY_LEN);
        assert_eq!(
            unsafe { birdo_pq_stored_key_usable(sk.as_ptr(), sk.len()) },
            1,
            "a PQClean-produced stored key must still be usable"
        );
        // The fixture's nonce is 33 bytes, minted before MR-2597's 32-byte
        // rule, so it is replayed through the derivation behind the C entry.
        let nonce = unhex(PQCLEAN_NONCE_HEX);
        let mut psk = [0u8; BIRDO_PQ_PSK_LEN];
        assert_eq!(
            derive_psk_into(&sk, &unhex(PQCLEAN_CT_HEX), &nonce, None, &mut psk),
            BirdoPqStatus::Ok,
            "derive_psk on a PQClean-stored key"
        );
        assert_eq!(
            psk.to_vec(),
            unhex(PQCLEAN_PSK_HEX),
            "the PSK must be unchanged"
        );
        // A live answer with that nonce is refused at the C entry.
        assert_eq!(
            psk_via_c_abi(&sk, &unhex(PQCLEAN_CT_HEX), &nonce),
            Err(BirdoPqStatus::BadNonce as i32)
        );
    }

    /// `KeyExport::to_bytes()` returns a 64-byte Seed and panics for
    /// expanded-loaded keys. This is the assertion that makes either loud.
    #[test]
    fn stored_key_length_is_3168() {
        let mut pk = vec![0u8; BIRDO_PQ_PUBLIC_KEY_LEN];
        let mut sk = vec![0u8; BIRDO_PQ_SECRET_KEY_LEN];
        let r = unsafe {
            birdo_pq_generate_keypair(pk.as_mut_ptr(), pk.len(), sk.as_mut_ptr(), sk.len())
        };
        assert_eq!(r, 0);
        assert_eq!(sk.len(), 3168);
        // A 64-byte seed written into a 3168-byte buffer would leave the tail
        // zeroed; a real expanded key never is.
        assert_ne!(
            &sk[64..128],
            &[0u8; 64][..],
            "the store path wrote a seed, not an expanded key"
        );
        assert_eq!(
            unsafe { birdo_pq_stored_key_usable(sk.as_ptr(), sk.len()) },
            1
        );
    }

    /// FIPS 203 §7.3 is a NEW hard error on an existing install base, so it has
    /// to lead to a re-key rather than a connect-failure loop.
    #[test]
    fn corrupt_dk_returns_invalid_key_and_rekeys() {
        let mut corrupt = unhex(PQCLEAN_DK_HEX);
        corrupt[3100] ^= 0xff;
        assert_eq!(
            corrupt.len(),
            BIRDO_PQ_SECRET_KEY_LEN,
            "right length, wrong content"
        );
        assert_eq!(
            unsafe { birdo_pq_stored_key_usable(corrupt.as_ptr(), corrupt.len()) },
            0
        );
        assert_eq!(
            psk_via_c_abi(
                &corrupt,
                &unhex(PQCLEAN_CT_HEX),
                &[0x6e; BIRDO_PQ_NONCE_LEN]
            ),
            Err(BirdoPqStatus::BadSecretKey as i32)
        );

        // Re-key: the caller discards and regenerates, and the fresh key works.
        let mut pk = vec![0u8; BIRDO_PQ_PUBLIC_KEY_LEN];
        let mut sk = vec![0u8; BIRDO_PQ_SECRET_KEY_LEN];
        assert_eq!(
            unsafe {
                birdo_pq_generate_keypair(pk.as_mut_ptr(), pk.len(), sk.as_mut_ptr(), sk.len())
            },
            0
        );
        assert_eq!(
            unsafe { birdo_pq_stored_key_usable(sk.as_ptr(), sk.len()) },
            1
        );
    }

    /// Implicit rejection is protocol behaviour: a wrong-but-valid key yields a
    /// stable, different PSK with no error and no panic.
    #[test]
    fn implicit_rejection_is_deterministic_and_silent() {
        let mut pk = vec![0u8; BIRDO_PQ_PUBLIC_KEY_LEN];
        let mut wrong = vec![0u8; BIRDO_PQ_SECRET_KEY_LEN];
        unsafe {
            birdo_pq_generate_keypair(pk.as_mut_ptr(), pk.len(), wrong.as_mut_ptr(), wrong.len())
        };
        let ct = unhex(PQCLEAN_CT_HEX);
        let nonce = [0x6eu8; BIRDO_PQ_NONCE_LEN];

        let a = psk_via_c_abi(&wrong, &ct, &nonce).expect("no error on a wrong key");
        let b = psk_via_c_abi(&wrong, &ct, &nonce).expect("no error on a wrong key");
        assert_eq!(a, b, "implicit rejection must be deterministic");

        let good = psk_via_c_abi(&unhex(PQCLEAN_DK_HEX), &ct, &nonce).expect("real key");
        assert_ne!(a, good, "and must differ from the true PSK");
    }

    /// iOS had no equivalent of Android's `nativeImplName`, so an Apple-side
    /// crash in the `FEAT_SHA3` class could not name the implementation. It does
    /// now, and this asserts the name tracks the crate actually linked.
    #[test]
    fn pq_impl_name_matches_linked_crate() {
        let ptr = birdo_pq_impl_name();
        assert!(!ptr.is_null());
        let name = unsafe { std::ffi::CStr::from_ptr(ptr) }
            .to_str()
            .expect("impl name is UTF-8");
        assert_eq!(name, "mlkem1024-rustcrypto");
        assert_ne!(
            name, "mlkem1024-clean",
            "\"mlkem1024-clean\" means PQClean CLEAN C; this build links RustCrypto ml-kem"
        );

        // Exercised, not just named: only the linked KEM produces these.
        let mut pk = vec![0u8; BIRDO_PQ_PUBLIC_KEY_LEN];
        let mut sk = vec![0u8; BIRDO_PQ_SECRET_KEY_LEN];
        assert_eq!(
            unsafe {
                birdo_pq_generate_keypair(pk.as_mut_ptr(), pk.len(), sk.as_mut_ptr(), sk.len())
            },
            0
        );
    }

    /// `include/birdo_pq_ios.h` claimed to be "auto-checked against the Rust
    /// definitions by `cargo test`". It was not -- nothing read the header.
    /// Now something does: every `#[no_mangle] extern "C"` symbol in this file
    /// must be declared in the header the XCFramework ships, or Swift cannot
    /// call it and nobody finds out until link time on a Mac.
    #[test]
    fn c_header_declares_every_export() {
        let source = include_str!("lib.rs");
        let header = include_str!("../include/birdo_pq_ios.h");

        let mut exports: Vec<&str> = Vec::new();
        for line in source.lines() {
            let line = line.trim_start();
            let Some(rest) = line.strip_prefix("pub ") else {
                continue;
            };
            let rest = rest.strip_prefix("unsafe ").unwrap_or(rest);
            let Some(rest) = rest.strip_prefix("extern \"C\" fn ") else {
                continue;
            };
            let name = rest.split('(').next().expect("fn name");
            exports.push(name);
        }

        assert!(
            exports.len() >= 8,
            "expected the full C ABI surface, found {exports:?}"
        );
        for name in &exports {
            assert!(
                header.contains(name),
                "{name} is exported from lib.rs but not declared in birdo_pq_ios.h"
            );
        }
        assert!(exports.contains(&"birdo_pq_impl_name"));
        assert!(exports.contains(&"birdo_pq_stored_key_usable"));
    }

    /// MR-2121: `StoredPQKeyTriage` compares the stored public key with the
    /// encapsulation key embedded in the secret key at `sk[1536..3104]`
    /// (`skLen - pkLen - 64`), without asking the KEM. Pin that FIPS 203 layout,
    /// `dk_pke (1536) || ek (1568) || H(ek) (32) || z (32)`, on a fresh key and
    /// on the `PQClean` key already in the Keychain of older installs.
    #[test]
    fn embedded_ek_sits_at_1536_in_the_expanded_dk() {
        let mut pk = vec![0u8; BIRDO_PQ_PUBLIC_KEY_LEN];
        let mut sk = vec![0u8; BIRDO_PQ_SECRET_KEY_LEN];
        let r = unsafe {
            birdo_pq_generate_keypair(pk.as_mut_ptr(), pk.len(), sk.as_mut_ptr(), sk.len())
        };
        assert_eq!(r, 0);
        assert_eq!(&sk[1536..3104], pk.as_slice());

        let stored = unhex(PQCLEAN_DK_HEX);
        assert_eq!(&stored[1536..3104], &unhex(PQCLEAN_EK_HEX)[..]);
        assert_eq!(
            BIRDO_PQ_SECRET_KEY_LEN - BIRDO_PQ_PUBLIC_KEY_LEN - 64,
            1536,
            "the offset StoredPQKeyTriage derives"
        );
    }

    /// MR-2122 / MR-2112 / MR-2119. No behavioural test can see a stack
    /// residue, so this one reads the source: every `StoredDk` copy of the
    /// secret key is bound `mut` and zeroized, the HKDF PRK is extracted by
    /// hand and wiped rather than dropped inside `Hkdf::new`, and the
    /// test-only export is not described as absent from release builds.
    #[test]
    fn secret_copies_are_wiped_by_hand() {
        let source = include_str!("lib.rs");
        let production = source
            .split("#[cfg(test)]")
            .next()
            .expect("production half");

        let copies = production.matches("StoredDk::try_from(").count();
        assert!(
            copies >= 2,
            "expected the derive and the usable-check copies"
        );
        assert_eq!(
            production
                .matches("let Ok(mut enc) = StoredDk::try_from(")
                .count(),
            copies,
            "every StoredDk copy of the secret key must be bound `mut` so it can be wiped"
        );
        assert_eq!(
            production.matches("enc.zeroize();").count(),
            copies,
            "every StoredDk copy of the secret key must be zeroized"
        );
        assert!(
            !production.contains("Hkdf::<Sha256>::new("),
            "Hkdf::new drops the PRK unwiped; extract it and wipe it"
        );
        assert!(production.contains("prk.as_mut_slice().zeroize();"));
        assert!(
            !production.contains("compiled out of release"),
            "birdo_pq_test_encapsulate ships in the release XCFramework"
        );
    }

    #[test]
    fn sizes_match_fips_203() {
        assert_eq!(birdo_pq_public_key_len(), 1568);
        assert_eq!(birdo_pq_secret_key_len(), 3168);
        assert_eq!(birdo_pq_ciphertext_len(), 1568);
        assert_eq!(birdo_pq_psk_len(), 32);
    }

    #[test]
    fn round_trip_via_c_abi_yields_identical_psk() {
        let mut pk = vec![0u8; BIRDO_PQ_PUBLIC_KEY_LEN];
        let mut sk = vec![0u8; BIRDO_PQ_SECRET_KEY_LEN];
        let r = unsafe {
            birdo_pq_generate_keypair(pk.as_mut_ptr(), pk.len(), sk.as_mut_ptr(), sk.len())
        };
        assert_eq!(r, 0);

        // MR-2597: the 32 bytes the server mints; any other length is refused.
        let nonce = &[0x5au8; BIRDO_PQ_NONCE_LEN];
        let mut ct = vec![0u8; BIRDO_PQ_CIPHERTEXT_LEN];
        let mut server_psk = vec![0u8; BIRDO_PQ_PSK_LEN];
        let r = unsafe {
            birdo_pq_test_encapsulate(
                pk.as_ptr(),
                pk.len(),
                ct.as_mut_ptr(),
                ct.len(),
                server_psk.as_mut_ptr(),
                server_psk.len(),
                nonce.as_ptr(),
                nonce.len(),
            )
        };
        assert_eq!(r, 0);

        let mut client_psk = vec![0u8; BIRDO_PQ_PSK_LEN];
        let r = unsafe {
            birdo_pq_derive_psk(
                sk.as_ptr(),
                sk.len(),
                ct.as_ptr(),
                ct.len(),
                nonce.as_ptr(),
                nonce.len(),
                std::ptr::null(),
                0,
                client_psk.as_mut_ptr(),
                client_psk.len(),
            )
        };
        assert_eq!(r, 0);

        assert_eq!(client_psk, server_psk);
    }

    #[test]
    fn rejects_wrong_sk_size() {
        let bad_sk = [0u8; 32];
        let ct = vec![0u8; BIRDO_PQ_CIPHERTEXT_LEN];
        let mut psk = vec![0u8; BIRDO_PQ_PSK_LEN];
        let r = unsafe {
            birdo_pq_derive_psk(
                bad_sk.as_ptr(),
                bad_sk.len(),
                ct.as_ptr(),
                ct.len(),
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                psk.as_mut_ptr(),
                psk.len(),
            )
        };
        assert_eq!(r, BirdoPqStatus::BadSecretKey as i32);
    }

    #[test]
    fn rejects_wrong_ct_size() {
        let mut pk = vec![0u8; BIRDO_PQ_PUBLIC_KEY_LEN];
        let mut sk = vec![0u8; BIRDO_PQ_SECRET_KEY_LEN];
        unsafe { birdo_pq_generate_keypair(pk.as_mut_ptr(), pk.len(), sk.as_mut_ptr(), sk.len()) };
        let bad_ct = [0u8; 16];
        let mut psk = vec![0u8; BIRDO_PQ_PSK_LEN];
        let r = unsafe {
            birdo_pq_derive_psk(
                sk.as_ptr(),
                sk.len(),
                bad_ct.as_ptr(),
                bad_ct.len(),
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                psk.as_mut_ptr(),
                psk.len(),
            )
        };
        assert_eq!(r, BirdoPqStatus::BadCiphertext as i32);
    }

    /// MR-2597 (MR-2417 review L1): exactly the 32 bytes birdo-web mints,
    /// where MR-745 allowed 1..=64. Every other length is refused before
    /// anything is decapsulated, with or without a tag (even one computed for
    /// that very nonce), and an empty nonce still is.
    #[test]
    fn the_nonce_is_exactly_the_32_bytes_the_server_mints() {
        let (dk, ct, nonce, ss) = kat();
        assert_eq!(nonce.len(), BIRDO_PQ_NONCE_LEN, "the server's own nonce");
        assert!(psk_via_c_abi(&dk, &ct, &nonce).is_ok(), "32 bytes");

        let empty = unsafe {
            let mut psk = vec![0u8; BIRDO_PQ_PSK_LEN];
            birdo_pq_derive_psk(
                dk.as_ptr(),
                dk.len(),
                ct.as_ptr(),
                ct.len(),
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
                psk.as_mut_ptr(),
                psk.len(),
            )
        };
        assert_eq!(empty, BirdoPqStatus::BadNonce as i32, "an empty nonce");

        for len in [1usize, 16, 31, 33, 53, 64, 65] {
            let n = vec![0x24u8; len];
            let tag = server_tag(&ss, &n);
            assert_eq!(
                psk_via_c_abi(&dk, &ct, &n),
                Err(BirdoPqStatus::BadNonce as i32),
                "{len} bytes, no tag"
            );
            assert_eq!(
                tagged_psk_via_c_abi(&dk, &ct, &n, Some(&tag)),
                Err(BirdoPqStatus::BadNonce as i32),
                "{len} bytes, with its own tag"
            );
        }
    }

    // -- MR-2597: key confirmation -----------------------------------------

    /// The server KAT fixture's answer: its stored key, ciphertext, nonce and
    /// shared secret (`birdo-pq-ml-kem-1024.kat.json`).
    fn kat() -> (Vec<u8>, Vec<u8>, Vec<u8>, Vec<u8>) {
        (
            unhex(NOBLE_DK_HEX),
            unhex(NOBLE_CT_HEX),
            unhex(NOBLE_NONCE_HEX),
            unhex(NOBLE_SS_HEX),
        )
    }

    /// The tag as the SERVER computes it (birdo-web `pqKeyConfirmTag`):
    /// HKDF-SHA-256(ss, salt `BirdoPQ-v1-PSK`, info `BirdoPQ-v1-KeyConfirm` ||
    /// nonce, 32). Built from the hkdf crate here, not from the production
    /// helper, so the production check is graded against an independent
    /// derivation.
    fn server_tag(ss: &[u8], nonce: &[u8]) -> [u8; 32] {
        let mut tag = [0u8; 32];
        Hkdf::<Sha256>::new(Some(b"BirdoPQ-v1-PSK".as_slice()), ss)
            .expand_multi_info(&[b"BirdoPQ-v1-KeyConfirm".as_slice(), nonce], &mut tag)
            .expect("32 bytes is a valid HKDF-SHA-256 length");
        tag
    }

    /// The two tag vectors, pinned. The SAME two hex strings are pinned in
    /// birdo-web `backend/src/vpn/birdo-pq.service.spec.ts` (#968), in
    /// Desktop-Client `src-tauri/src/vpn/birdo_pq.rs` (#476) and in
    /// `rosenpass-jni`, and the MR-2417 review recomputed both from an
    /// independent RFC 5869 HKDF.
    #[test]
    fn key_confirmation_tag_vectors_are_pinned() {
        // The inputs of the PSK vector in `hash_stack_outputs_are_pinned`.
        let ss = [0x42u8; 32];
        let nonce = [0x24u8; 32];
        let tag = hkdf_confirm_tag(&ss, &nonce).expect("derive");
        assert_eq!(
            hex::encode(tag.as_slice()),
            "9c97fca3dcbd9f817400a8de48aca02deffce698138a6b3d5bed63c10df2f939"
        );
        assert_eq!(tag.as_slice(), &server_tag(&ss, &nonce)[..]);
        // Domain separation: the same ss, salt and nonce give another value
        // than the PSK (7b7fad70..., pinned above).
        let mut psk = [0u8; BIRDO_PQ_PSK_LEN];
        assert!(hkdf_to_psk(&ss, &nonce, &mut psk));
        assert_ne!(tag.as_slice(), &psk[..]);

        // The server KAT fixture's shared secret and nonce.
        let (_, _, nonce, ss) = kat();
        let tag = hkdf_confirm_tag(&ss, &nonce).expect("derive");
        assert_eq!(
            hex::encode(tag.as_slice()),
            "f7fb270c59761f41242c1bd5ea3d6dd04fa14e9d7b3f287202407962fdc5243d"
        );
        assert_eq!(tag.as_slice(), &server_tag(&ss, &nonce)[..]);
        assert_ne!(tag.as_slice(), &unhex(NOBLE_PSK_HEX)[..]);
    }

    /// The server's own tag, through the C entry: the PSK is the server's.
    #[test]
    fn a_matching_tag_derives_the_servers_psk() {
        let (dk, ct, nonce, ss) = kat();
        let tag = unhex("f7fb270c59761f41242c1bd5ea3d6dd04fa14e9d7b3f287202407962fdc5243d");
        assert_eq!(&tag[..], &server_tag(&ss, &nonce)[..]);
        let psk = tagged_psk_via_c_abi(&dk, &ct, &nonce, Some(&tag)).expect("the server's own tag");
        assert_eq!(psk, unhex(NOBLE_PSK_HEX));
    }

    /// The field symptom MR-2597 is about: the server's tag is for another key
    /// than the one this client derives, or is no tag at all. The C entry
    /// returns `KeyMismatch` and writes no PSK (`tagged_psk_via_c_abi` checks
    /// the buffer is untouched).
    #[test]
    fn a_tag_that_does_not_match_derives_no_psk() {
        let (dk, ct, nonce, ss) = kat();
        let right = server_tag(&ss, &nonce);
        let mut other_ss = ss.clone();
        other_ss[0] ^= 1;
        let mut flipped = right;
        flipped[31] ^= 0x80;
        let mut other_nonce = nonce.clone();
        other_nonce[0] ^= 1;
        let mut long = right.to_vec();
        long.push(0);
        let cases = [
            (
                "a tag for another shared secret",
                server_tag(&other_ss, &nonce).to_vec(),
            ),
            ("the right tag with its last bit flipped", flipped.to_vec()),
            (
                "the right secret's tag for another nonce",
                server_tag(&ss, &other_nonce).to_vec(),
            ),
            ("the PSK in place of the tag", unhex(NOBLE_PSK_HEX)),
            ("31 bytes, a prefix of the right tag", right[..31].to_vec()),
            ("33 bytes, the right tag and one more", long),
            ("64 bytes", vec![7u8; 64]),
            ("empty, through a non-NULL pointer", Vec::new()),
        ];
        for (what, tag) in cases {
            assert_eq!(
                tagged_psk_via_c_abi(&dk, &ct, &nonce, Some(&tag)),
                Err(BirdoPqStatus::KeyMismatch as i32),
                "{what}"
            );
        }

        // Implicit rejection, the case the tag exists for: a stranger's key
        // decapsulates to a secret of its own with no error. With the tag that
        // is a refusal; without it, a PSK the server does not have.
        let mut pk = vec![0u8; BIRDO_PQ_PUBLIC_KEY_LEN];
        let mut stranger = vec![0u8; BIRDO_PQ_SECRET_KEY_LEN];
        assert_eq!(
            unsafe {
                birdo_pq_generate_keypair(
                    pk.as_mut_ptr(),
                    pk.len(),
                    stranger.as_mut_ptr(),
                    stranger.len(),
                )
            },
            0
        );
        assert_eq!(
            tagged_psk_via_c_abi(&stranger, &ct, &nonce, Some(&right)),
            Err(BirdoPqStatus::KeyMismatch as i32)
        );
        let silent = psk_via_c_abi(&stranger, &ct, &nonce).expect("no tag, no check");
        assert_ne!(silent, unhex(NOBLE_PSK_HEX));
    }

    /// An older server sends no tag (NULL, 0): the derivation is exactly what
    /// it was before MR-2597. A NULL tag with a length is an API misuse.
    #[test]
    fn no_tag_is_the_legacy_path() {
        let (dk, ct, nonce, _) = kat();
        assert_eq!(
            psk_via_c_abi(&dk, &ct, &nonce).expect("no tag is not an error"),
            unhex(NOBLE_PSK_HEX)
        );
        let mut psk = vec![0u8; BIRDO_PQ_PSK_LEN];
        let r = unsafe {
            birdo_pq_derive_psk(
                dk.as_ptr(),
                dk.len(),
                ct.as_ptr(),
                ct.len(),
                nonce.as_ptr(),
                nonce.len(),
                std::ptr::null(),
                BIRDO_PQ_CONFIRM_TAG_LEN,
                psk.as_mut_ptr(),
                psk.len(),
            )
        };
        assert_eq!(r, BirdoPqStatus::NullPointer as i32);
    }

    /// MR-2417 review L1, the attack itself: a rewriter strips the tag and
    /// sends "BirdoPQ-v1-KeyConfirm" || N0 (53 bytes) as the nonce. Without
    /// the 32-byte rule the PSK would be HKDF(ss, label || N0), the very tag
    /// the honest answer published. With it nothing is derived.
    #[test]
    fn a_nonce_rewritten_to_label_and_nonce_derives_nothing() {
        let (dk, ct, n0, ss) = kat();
        let published = server_tag(&ss, &n0);
        let mut rewritten = b"BirdoPQ-v1-KeyConfirm".to_vec();
        rewritten.extend_from_slice(&n0);
        assert_eq!(rewritten.len(), 53);
        let mut unguarded = [0u8; BIRDO_PQ_PSK_LEN];
        assert_eq!(
            derive_psk_into(&dk, &ct, &rewritten, None, &mut unguarded),
            BirdoPqStatus::Ok
        );
        assert_eq!(
            unguarded, published,
            "the rule-free PSK is the published tag"
        );
        assert_eq!(
            psk_via_c_abi(&dk, &ct, &rewritten),
            Err(BirdoPqStatus::BadNonce as i32)
        );
    }

    /// The production half of this file.
    fn production_source() -> String {
        let source = include_str!("lib.rs").replace('\r', "");
        source
            .split("#[cfg(test)]")
            .next()
            .expect("production half")
            .to_owned()
    }

    /// The body of production fn `name`, up to its closing brace.
    fn body_of(production: &str, name: &str) -> String {
        let start = production
            .find(name)
            .unwrap_or_else(|| panic!("{name} is gone"));
        let body = &production[start..];
        body[..body.find("\n}\n").expect("the fn ends")].to_owned()
    }

    /// The tag comparison is constant-time: `CtOutput`, never `==` on bytes.
    /// No test can time it, so the shape is pinned at the source, the way
    /// `secret_copies_are_wiped_by_hand` pins the wipes.
    #[test]
    fn the_tag_is_compared_in_constant_time() {
        let production = production_source();
        let body = body_of(&production, "fn confirm_tag_matches(");
        let compares: Vec<&str> = body.lines().filter(|l| l.contains("==")).collect();
        assert_eq!(compares.len(), 1, "{body}");
        assert_eq!(
            compares[0].matches("CtOutput::<Sha256>::new(").count(),
            2,
            "the one comparison must be CtOutput == CtOutput: {}",
            compares[0]
        );
        for leak in ["iter().eq(", ".as_slice() ==", "as_ref() ==", "!="] {
            assert!(!body.contains(leak), "{leak} in {body}");
        }
        // The tag's HKDF wipes its PRK before any return (MR-2112).
        let derive = body_of(&production, "fn hkdf_confirm_tag(");
        assert!(!derive.contains("Hkdf::<Sha256>::new("), "{derive}");
        let extract = derive
            .find("let (mut prk, hk) = Hkdf::<Sha256>::extract(")
            .expect("the PRK is kept to be wiped");
        let wipe = derive
            .find("prk.as_mut_slice().zeroize();")
            .expect("the PRK is wiped");
        let first_return = derive.find("?;").expect("the expand error is returned");
        assert!(extract < wipe && wipe < first_return, "{derive}");
    }

    /// The tag is checked BEFORE the PSK is derived, and a mismatch derives
    /// none: the only `hkdf_to_psk` call is on the confirmed branch, after
    /// `confirm_tag_matches`; the C entry refuses a bad nonce before it calls
    /// the derivation and copies the PSK out only on `Ok`.
    #[test]
    fn the_tag_is_checked_before_the_psk_is_derived() {
        let production = production_source();
        let body = body_of(&production, "fn derive_psk_into(");
        let check = body
            .find("confirm_tag_matches(")
            .expect("the tag is checked");
        let gate = body
            .find("let status = if confirmed {")
            .expect("the PSK is derived only when confirmed");
        let derive = body.find("hkdf_to_psk(").expect("the PSK is derived");
        assert_eq!(body.matches("hkdf_to_psk(").count(), 1, "{body}");
        assert!(check < gate && gate < derive, "{body}");
        assert!(body.contains("BirdoPqStatus::KeyMismatch"), "{body}");

        let entry = body_of(
            &production,
            "pub unsafe extern \"C\" fn birdo_pq_derive_psk(",
        );
        assert!(!entry.contains("hkdf_to_psk("), "{entry}");
        let nonce_rule = entry
            .find("if nonce_len != BIRDO_PQ_NONCE_LEN {")
            .expect("the nonce rule");
        let decap = entry.find("derive_psk_into(").expect("the derivation");
        let copy_out = entry
            .find("if status == BirdoPqStatus::Ok {")
            .expect("the PSK is copied out only on Ok");
        assert!(nonce_rule < decap && decap < copy_out, "{entry}");
    }

    #[test]
    fn null_pointer_rejected() {
        let r = unsafe {
            birdo_pq_generate_keypair(
                std::ptr::null_mut(),
                BIRDO_PQ_PUBLIC_KEY_LEN,
                std::ptr::null_mut(),
                BIRDO_PQ_SECRET_KEY_LEN,
            )
        };
        assert_eq!(r, BirdoPqStatus::NullPointer as i32);
    }

    #[test]
    fn small_output_buffer_rejected() {
        let mut pk = vec![0u8; BIRDO_PQ_PUBLIC_KEY_LEN];
        let mut sk = vec![0u8; 100]; // too small
        let r = unsafe {
            birdo_pq_generate_keypair(pk.as_mut_ptr(), pk.len(), sk.as_mut_ptr(), sk.len())
        };
        assert_eq!(r, BirdoPqStatus::BufferSizeMismatch as i32);
    }

    // -- MR-3353: every argument check of the C entry points, on its own ------

    type Arg = (*const u8, usize);
    type Out = (*mut u8, usize);
    const NULL: Arg = (std::ptr::null(), 0);
    const NULL_OUT: Out = (std::ptr::null_mut(), 0);

    fn arg(bytes: &[u8]) -> Arg {
        (bytes.as_ptr(), bytes.len())
    }

    fn out(bytes: &mut [u8]) -> Out {
        (bytes.as_mut_ptr(), bytes.len())
    }

    fn derive_status(sk: Arg, ct: Arg, nonce: Arg, psk: Out) -> i32 {
        unsafe {
            birdo_pq_derive_psk(
                sk.0, sk.1, ct.0, ct.1, nonce.0, nonce.1, NULL.0, NULL.1, psk.0, psk.1,
            )
        }
    }

    fn encapsulate_status(pk: Arg, ct: Out, psk: Out, nonce: Arg) -> i32 {
        unsafe { birdo_pq_test_encapsulate(pk.0, pk.1, ct.0, ct.1, psk.0, psk.1, nonce.0, nonce.1) }
    }

    /// Each null pointer is refused as one, whichever it is. The null arguments
    /// have length 0, so a check that is gone gives another status and not a
    /// read through a null pointer.
    #[test]
    fn derive_psk_names_each_null_pointer() {
        let (sk, ct, nonce, _) = kat();
        let mut psk = [0u8; BIRDO_PQ_PSK_LEN];
        let null = BirdoPqStatus::NullPointer as i32;
        let (sk, ct, nonce) = (arg(&sk), arg(&ct), arg(&nonce));

        assert_eq!(derive_status(sk, ct, nonce, out(&mut psk)), 0);
        assert_eq!(derive_status(NULL, ct, nonce, out(&mut psk)), null, "sk");
        assert_eq!(derive_status(sk, NULL, nonce, out(&mut psk)), null, "ct");
        assert_eq!(derive_status(sk, ct, nonce, NULL_OUT), null, "out_psk");
        // A null nonce that claims a length is a null pointer; one that claims
        // none is a nonce of the wrong length.
        let claimed = (std::ptr::null(), 5);
        assert_eq!(derive_status(sk, ct, claimed, out(&mut psk)), null, "nonce");
        assert_eq!(
            derive_status(sk, ct, NULL, out(&mut psk)),
            BirdoPqStatus::BadNonce as i32,
            "no nonce"
        );
    }

    /// A buffer that is one byte short is refused and not written to.
    #[test]
    fn derive_psk_refuses_a_short_output_buffer() {
        let (sk, ct, nonce, _) = kat();
        let mut psk = [0xa5u8; BIRDO_PQ_PSK_LEN];
        let short = (psk.as_mut_ptr(), BIRDO_PQ_PSK_LEN - 1);
        assert_eq!(
            derive_status(arg(&sk), arg(&ct), arg(&nonce), short),
            BirdoPqStatus::BufferSizeMismatch as i32
        );
        assert_eq!(psk, [0xa5u8; BIRDO_PQ_PSK_LEN]);
    }

    /// 0 tells Swift to delete the stored key and make a new one.
    #[test]
    fn stored_key_usable_says_no_to_null_and_to_other_lengths() {
        let (sk, ..) = kat();
        let usable = |ptr: *const u8, len| unsafe { birdo_pq_stored_key_usable(ptr, len) };
        assert_eq!(usable(sk.as_ptr(), sk.len()), 1);
        assert_eq!(usable(sk.as_ptr(), sk.len() - 1), 0, "one byte short");
        assert_eq!(usable(sk.as_ptr(), 0), 0, "empty");
        assert_eq!(usable(std::ptr::null(), 0), 0, "null, no length");
        assert_eq!(
            usable(std::ptr::null(), BIRDO_PQ_SECRET_KEY_LEN),
            0,
            "null, the right length"
        );
    }

    /// The test-only export ships too: each null pointer and each short length,
    /// on its own.
    #[test]
    fn test_encapsulate_checks_each_argument() {
        let ek = unhex(NOBLE_DK_HEX)[1536..1536 + BIRDO_PQ_PUBLIC_KEY_LEN].to_vec();
        let nonce = [0x5au8; BIRDO_PQ_NONCE_LEN];
        let mut ct = vec![0xa5u8; BIRDO_PQ_CIPHERTEXT_LEN];
        let mut psk = [0xa5u8; BIRDO_PQ_PSK_LEN];
        let (pk, ct, psk, nonce) = (arg(&ek), out(&mut ct), out(&mut psk), arg(&nonce));
        let null = BirdoPqStatus::NullPointer as i32;
        let size = BirdoPqStatus::BufferSizeMismatch as i32;

        assert_eq!(encapsulate_status(NULL, ct, psk, nonce), null, "pk");
        assert_eq!(encapsulate_status(pk, NULL_OUT, psk, nonce), null, "out_ct");
        assert_eq!(encapsulate_status(pk, ct, NULL_OUT, nonce), null, "out_psk");
        let short = (pk.0, pk.1 - 1);
        assert_eq!(encapsulate_status(short, ct, psk, nonce), size, "short pk");
        let short = (ct.0, ct.1 - 1);
        assert_eq!(encapsulate_status(pk, short, psk, nonce), size, "short ct");
        let short = (psk.0, psk.1 - 1);
        assert_eq!(encapsulate_status(pk, ct, short, nonce), size, "short psk");
        // SAFETY: both point into live buffers of these lengths.
        unsafe {
            assert_eq!(*ct.0, 0xa5, "a refusal wrote the ciphertext");
            assert_eq!(*psk.0, 0xa5, "a refusal wrote the PSK");
        }
        assert_eq!(encapsulate_status(pk, ct, psk, nonce), 0);
    }

    /// The test-only export takes any nonce, the empty one too, and the PSK is
    /// derived over exactly the bytes it was given.
    #[test]
    fn test_encapsulate_derives_over_the_nonce_it_was_given() {
        let sk = unhex(NOBLE_DK_HEX);
        let ek = sk[1536..1536 + BIRDO_PQ_PUBLIC_KEY_LEN].to_vec();
        let one = [7u8];
        for (nonce, bytes, what) in [
            (NULL, &[][..], "null, no length"),
            (arg(&one), &one[..], "one byte"),
        ] {
            let mut ct = vec![0u8; BIRDO_PQ_CIPHERTEXT_LEN];
            let mut psk = [0u8; BIRDO_PQ_PSK_LEN];
            let status = encapsulate_status(arg(&ek), out(&mut ct), out(&mut psk), nonce);
            assert_eq!(status, 0, "{what}");
            let mut opened = [0u8; BIRDO_PQ_PSK_LEN];
            let status = derive_psk_into(&sk, &ct, bytes, None, &mut opened);
            assert_eq!(status, BirdoPqStatus::Ok, "{what}");
            assert!(opened == psk, "{what}: the two sides derive different PSKs");
        }
        // A null nonce that claims a length is refused. Last: with the check
        // gone this reads through the null pointer and ends the test program.
        let mut ct = vec![0u8; BIRDO_PQ_CIPHERTEXT_LEN];
        let mut psk = [0u8; BIRDO_PQ_PSK_LEN];
        let claimed = (std::ptr::null(), 5);
        assert_eq!(
            encapsulate_status(arg(&ek), out(&mut ct), out(&mut psk), claimed),
            BirdoPqStatus::NullPointer as i32
        );
    }

    /// Swift compares the status with the header's numbers, so the two must be
    /// the same.
    #[test]
    fn status_numbers_are_the_headers() {
        let header = include_str!("../include/birdo_pq_ios.h");
        for (name, status) in [
            ("BIRDO_PQ_OK", BirdoPqStatus::Ok),
            ("BIRDO_PQ_ERR_NULL", BirdoPqStatus::NullPointer),
            ("BIRDO_PQ_ERR_BUF_SIZE", BirdoPqStatus::BufferSizeMismatch),
            ("BIRDO_PQ_ERR_BAD_SECRET_KEY", BirdoPqStatus::BadSecretKey),
            ("BIRDO_PQ_ERR_BAD_CIPHERTEXT", BirdoPqStatus::BadCiphertext),
            ("BIRDO_PQ_ERR_BAD_NONCE", BirdoPqStatus::BadNonce),
            ("BIRDO_PQ_ERR_KEY_MISMATCH", BirdoPqStatus::KeyMismatch),
            ("BIRDO_PQ_ERR_INTERNAL", BirdoPqStatus::Internal),
        ] {
            let defined = header.lines().find_map(|line| {
                let mut words = line.split_whitespace();
                (words.next() == Some("#define") && words.next() == Some(name))
                    .then(|| words.next()?.parse::<i32>().ok())?
            });
            assert_eq!(defined, Some(status as i32), "{name}");
        }
    }
}
