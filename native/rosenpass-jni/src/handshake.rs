//! `BirdoPQ` v1 — ML-KEM-1024 KEM-only PSK derivation.
//!
//! This module is the only place that touches the PQ KEM. Every secret is
//! returned via `Zeroizing<Vec<u8>>` so it's wiped from native memory on drop.
//!
//! ## Why ML-KEM-1024 specifically
//!
//! - **NIST FIPS 203** standardised in August 2024. Algorithm name "ML-KEM"
//!   (formerly Kyber).
//! - **Security category 5** — the strongest of the three parameter sets,
//!   matching AES-256 against quantum attackers.
//! - Public key 1568 B, secret key 3168 B, ciphertext 1568 B — small enough
//!   to ship over the existing `/connect` API with negligible overhead.
//! - Shared secret 32 B — exactly the size `WireGuard`'s `PresharedKey` wants.
//!
//! ## Construction
//!
//! `psk = HKDF-SHA-256(IKM = ss, salt = "BirdoPQ-v1-PSK", info = nonce)[..32]`
//!
//! ## Key confirmation (MR-2597)
//!
//! Since contract 1.1.0 (birdo-web #968) the server also sends
//! `pqKeyConfirmTag`:
//!
//! `tag = HKDF-SHA-256(IKM = ss, salt = "BirdoPQ-v1-PSK", info = "BirdoPQ-v1-KeyConfirm" || nonce)[..32]`
//!
//! The same PRK as the PSK, expanded under an info string the PSK's (the bare
//! nonce) never equals, so the tag says nothing about the PSK. [`derive_psk`]
//! derives it from its own shared secret and compares it with the server's
//! in constant time BEFORE the PSK exists; a tag that does not match is
//! [`JniErr::KeyMismatch`] and no PSK is derived. ML-KEM never fails on a
//! wrong key (implicit rejection), so before the tag a disagreement showed up
//! only as a `WireGuard` handshake that never completed. No tag (an older
//! server) derives the PSK unchecked, as before. This is the client half
//! Desktop-Client #476 (`src-tauri/src/vpn/birdo_pq.rs`) already runs, and
//! the two pinned vectors below are the ones birdo-web and Desktop pin.
//!
//! The nonce is exactly the 32 bytes the server mints (MR-2417 review L1):
//! with the tag stripped, a nonce rewritten to `"BirdoPQ-v1-KeyConfirm" ||
//! nonce` (53 bytes) would make this client's PSK the tag the honest answer
//! published.
//!
//! ## Implementation: `RustCrypto` `ml-kem`, not `PQClean`
//!
//! The KEM is `ml-kem` (RustCrypto/KEMs), pinned to an exact version. It
//! replaced `pqcrypto-mlkem` (`PQClean` CLEAN C) in 2026-09. What that changed
//! and what it did NOT change:
//!
//! - **Not changed:** every byte. The 1568-byte encapsulation key, the
//!   3168-byte expanded decapsulation key (the on-disk encoding), the
//!   1568-byte ciphertext, the 32-byte shared secret and the HKDF PSK are
//!   identical to `PQClean`'s and to `@noble/post-quantum`'s — the
//!   implementation the production server encapsulates with. `kat_vs_noble`
//!   and `stored_pqclean_dk_loads_and_derives_same_psk` below are the proof,
//!   and they run on committed vectors from both implementations.
//! - **Changed:** the stored key now goes through FIPS 203 §7.3 validation
//!   (`from_expanded_bytes` recomputes `H(ek)` and rejects a mismatch), where
//!   `PQClean`'s `from_bytes` was a length check only. A corrupted stored key
//!   that used to decapsulate to garbage — and fail as a `WireGuard` handshake
//!   that never completes — is now a clean error, which the Kotlin caller
//!   turns into "discard the stored key and re-key" via
//!   [`stored_secret_key_is_usable`].
//! - **Changed:** the expanded (3168-byte) key encoding is reachable only
//!   through `ml-kem`'s `#[deprecated]` `ExpandedKeyEncoding` trait. We use it
//!   deliberately: the seed form is NOT recoverable from an expanded key, so
//!   switching to it would brick every key already sealed on a device. The
//!   server (`@noble/post-quantum` 0.7.1) still uses 3168 bytes too.
//!
//! The ISA story is in `native/README.md` § ISA baseline. Short version:
//! `ml-kem`'s Keccak dependency *does* carry the same four ARMv8.2 `FEAT_SHA3`
//! mnemonics `PQClean`'s `feat.S` did, behind a `getauxval(AT_HWCAP)` runtime
//! check — and the Android build additionally pins the soft Keccak backend in
//! `.cargo/config.toml` so the opcodes are dropped at link time. Nothing here
//! is "structurally impossible" (PQ-DOCS-OK: quoted to refute); it is gated, and
//! the gate is asserted.

use crate::errors::JniErr;
use hkdf::hmac::digest::{CtOutput, Output};
use hkdf::Hkdf;
use ml_kem::array::Array;
use ml_kem::kem::{Decapsulate, Encapsulate, Generate, KeyExport};
use ml_kem::ml_kem_1024::{DecapsulationKey, EncapsulationKey};
use ml_kem::{ExpandedDecapsulationKey, MlKem1024};
// The 3168-byte expanded encoding is what is already sealed on every device.
// `ml-kem` 0.3 deprecated it in favour of the 64-byte seed form, but a seed
// cannot be recovered from an expanded key, so adopting the seed form would
// make every existing install unreadable. Deliberate, reviewed, pinned: see
// the module docs and native/README.md.
#[allow(deprecated)]
use ml_kem::ExpandedKeyEncoding;
use sha2::Sha256;
use zeroize::{Zeroize, Zeroizing};

const PSK_LEN: usize = 32;
const HKDF_SALT: &[u8] = b"BirdoPQ-v1-PSK";

/// The server's per-connect nonce: exactly 32 bytes, what birdo-web has always
/// minted (`PQ_NONCE_BYTES`). MR-2597 (MR-2417 review L1); Desktop's
/// `NONCE_BYTES`, iOS's `BIRDO_PQ_NONCE_LEN`.
pub const NONCE_LEN: usize = 32;

/// MR-2597: the HKDF `info` prefix of the key-confirmation tag; the nonce
/// follows it. Byte-identical to birdo-web's `CONFIRM_INFO_LABEL`
/// (`backend/src/vpn/birdo-pq.service.ts`) and Desktop's `CONFIRM_LABEL`.
/// Changing it refuses every connect to a server that sends the tag.
const CONFIRM_LABEL: &[u8] = b"BirdoPQ-v1-KeyConfirm";

/// MR-2597: the key-confirmation tag's length, one SHA-256 output.
pub const CONFIRM_TAG_LEN: usize = 32;

/// FIPS 203 ML-KEM-1024 encapsulation-key (public key) length.
pub const EK_LEN: usize = 1568;
/// FIPS 203 ML-KEM-1024 expanded decapsulation-key (secret key) length — the
/// on-disk encoding. `ml-kem`'s `KeyExport::to_bytes()` returns a 64-byte
/// *seed* instead and panics for keys loaded from the expanded form, so every
/// store path asserts this length rather than trusting the type.
pub const DK_LEN: usize = 3168;
/// FIPS 203 ML-KEM-1024 ciphertext length.
pub const CT_LEN: usize = 1568;

/// The expanded (legacy, on-disk) decapsulation-key array type.
type StoredDk = ExpandedDecapsulationKey<MlKem1024>;

pub struct StaticKeypair {
    pub public_key: Vec<u8>,
    pub secret_key: Zeroizing<Vec<u8>>,
}

pub fn generate_keypair() -> Result<StaticKeypair, JniErr> {
    // `try_generate()`, NOT `generate()`. `Generate::generate()` is
    // `generate_from_rng(&mut UnwrapErr(SysRng))` (crypto-common
    // `src/generate.rs`), documented "will panic in the event the system's
    // ambient RNG experiences an internal failure" -- and this crate sets
    // panic = "abort", so that panic is a process abort with no Kotlin-visible
    // error. `pqcrypto-internals` had the identical defect
    // (`getrandom::fill(buf).expect("RNG Failed")`); migrating to ml-kem moved
    // that panic, it did not remove it. `try_generate()` returns the error
    // instead, which `nativeGenerateKeypair` turns into a thrown
    // RuntimeException the caller already handles.
    let dk = DecapsulationKey::try_generate()
        .map_err(|_| JniErr::Crypto("ML-KEM keygen aborted: the system RNG failed".to_owned()))?;
    let public_key = dk.encapsulation_key().to_bytes().to_vec();
    // NOT `KeyExport::to_bytes()`: that returns the 64-byte seed and panics
    // for expanded-loaded keys. The stored encoding is the 3168-byte expanded
    // form, and the assertion below is what makes a wrong call loud.
    // MR-2122: `to_expanded_bytes()` returns a plain `Array` with no Drop of
    // its own, so the temporary is held in `Zeroizing` and wiped when it goes
    // out of scope (iOS lib.rs and desktop birdo_pq.rs do the same).
    #[allow(deprecated)]
    let expanded = Zeroizing::new(dk.to_expanded_bytes());
    let secret_key = Zeroizing::new(expanded.to_vec());

    if public_key.len() != EK_LEN || secret_key.len() != DK_LEN {
        return Err(JniErr::Crypto(format!(
            "generated keypair has the wrong encoding ({} B pk, {} B sk; expected {EK_LEN}/{DK_LEN})",
            public_key.len(),
            secret_key.len()
        )));
    }

    Ok(StaticKeypair {
        public_key,
        secret_key,
    })
}

/// Can this stored secret key still be loaded by the current KEM?
///
/// `ml-kem` enforces FIPS 203 §7.3 (the expanded key carries `H(ek)`, which is
/// recomputed and compared), where `PQClean`'s binding checked only the length.
/// So a stored key that is intact decodes, and one that has been corrupted —
/// or was never a valid ML-KEM-1024 key — does not.
///
/// The Kotlin side calls this when `derive_psk` fails, and on `false` deletes
/// the sealed keypair and generates a fresh one. Without that branch an
/// install with a damaged key would retry the same unusable key on every
/// connect, forever.
#[must_use]
pub fn stored_secret_key_is_usable(secret_key: &[u8]) -> bool {
    load_secret_key(secret_key).is_ok()
}

fn load_secret_key(secret_key: &[u8]) -> Result<DecapsulationKey, JniErr> {
    // MR-2122: `Array` has no Drop of its own, so this stack copy of the
    // expanded secret key is wiped by hand on both outcomes. It is taken on
    // every derive AND every usable-check, i.e. twice per connect (desktop
    // `load_decapsulation_key` does the same).
    let mut enc = StoredDk::try_from(secret_key).map_err(|_| {
        JniErr::Crypto(format!(
            "malformed client secret key: {} B, expected {DK_LEN}",
            secret_key.len()
        ))
    })?;
    #[allow(deprecated)]
    let dk = DecapsulationKey::from_expanded_bytes(&enc).map_err(|_| {
        JniErr::Crypto(
            "malformed client secret key: failed FIPS 203 validation (H(ek) mismatch or non-canonical encapsulation key) — the stored key must be discarded and re-keyed"
                .to_owned(),
        )
    });
    enc.zeroize();
    dk
}

/// Client side: decap server ciphertext, derive PSK.
///
/// ML-KEM is implicit-rejection — a malformed ciphertext won't error, it'll
/// return a deterministically-derived random shared secret. The resulting
/// PSK then won't match the server's. This is the desired behaviour: it
/// prevents an attacker from learning whether decapsulation succeeded by
/// observing client behaviour.
///
/// MR-2597: with `server_confirm_tag` (the server's `pqKeyConfirmTag`,
/// decoded) the shared secret is checked against it first, in constant time,
/// and a tag that does not match, or is not 32 bytes, is
/// [`JniErr::KeyMismatch`]: no PSK is derived at all. `None` (an older server)
/// derives the PSK unchecked, exactly as before; the `WireGuard` handshake is
/// then the only check, as it always was. A nonce that is not exactly
/// [`NONCE_LEN`] bytes is [`JniErr::BadNonce`], before anything is
/// decapsulated.
pub fn derive_psk(
    client_secret_key: &Zeroizing<Vec<u8>>,
    server_ciphertext: &[u8],
    server_nonce: &[u8],
    server_confirm_tag: Option<&[u8]>,
) -> Result<Zeroizing<Vec<u8>>, JniErr> {
    if server_nonce.len() != NONCE_LEN {
        return Err(JniErr::BadNonce(server_nonce.len()));
    }
    decapsulate_to_psk(
        client_secret_key,
        server_ciphertext,
        server_nonce,
        server_confirm_tag,
    )
}

/// [`derive_psk`] after its nonce rule: decapsulate, check the tag when there
/// is one, derive. Any nonce length is taken here, so the install-base vector
/// (a 33-byte nonce minted before the rule) can still be replayed; every
/// production caller goes through [`derive_psk`].
fn decapsulate_to_psk(
    client_secret_key: &Zeroizing<Vec<u8>>,
    server_ciphertext: &[u8],
    server_nonce: &[u8],
    server_confirm_tag: Option<&[u8]>,
) -> Result<Zeroizing<Vec<u8>>, JniErr> {
    let dk = load_secret_key(client_secret_key.as_slice())?;
    let ct = Array::try_from(server_ciphertext).map_err(|_| {
        JniErr::Crypto(format!(
            "malformed server ciphertext: {} B, expected {CT_LEN}",
            server_ciphertext.len()
        ))
    })?;

    // Infallible by construction (FIPS 203 implicit rejection); see above. Do
    // NOT turn it into a Result: the key-confirmation check below tells a
    // mismatch apart once per key and after the fact, which is not the
    // decapsulation oracle the construction exists to deny.
    let mut ss = dk.decapsulate(&ct);
    // `SharedKey` is a plain `Array<u8, U32>` with no Drop impl of its own, so
    // BOTH copies have to be wiped by hand: the `Vec` we take here (via
    // `Zeroizing`) and `ss` itself, which would otherwise be left on the stack
    // holding the raw shared secret. `hybrid-array`'s `zeroize` feature is
    // enabled in the resolved graph (pulled in by `ml-kem/zeroize`), which is
    // what makes `Array: Zeroize` available.
    let mut ss_bytes = Zeroizing::new(ss.to_vec());

    // MR-2597: confirm the key BEFORE the PSK exists. A tag that does not
    // match ends the derivation here, so there is no PSK to use or to leak.
    let confirmed = match server_confirm_tag {
        // An older server sends no tag: derived unchecked, as before.
        None => true,
        Some(theirs) => confirm_tag_matches(&ss_bytes, server_nonce, theirs),
    };
    let psk = if confirmed {
        Ok(hkdf_to_psk(&ss_bytes, server_nonce))
    } else {
        Err(JniErr::KeyMismatch)
    };
    ss_bytes.fill(0);
    ss.zeroize();
    psk
}

/// Server side: encap against `client_pk`, return `(ciphertext, psk)`.
pub fn encapsulate(
    client_public_key: &[u8],
    server_nonce: &[u8],
) -> Result<(Vec<u8>, Zeroizing<Vec<u8>>), JniErr> {
    let ek_arr = Array::try_from(client_public_key).map_err(|_| {
        JniErr::Crypto(format!(
            "malformed client public key: {} B, expected {EK_LEN}",
            client_public_key.len()
        ))
    })?;
    // FIPS 203 §7.2: rejects non-canonical coefficients, which PQClean's
    // length-only `from_bytes` accepted.
    let ek = EncapsulationKey::new(&ek_arr).map_err(|_| {
        JniErr::Crypto("malformed client public key: failed FIPS 203 validation".to_owned())
    })?;

    // `encapsulate()` DOES still use the ambient-RNG unwrap: `kem` 0.3.0
    // declares no `TryEncapsulate`, and the only fallible door is
    // `encapsulate_deterministic`, which lives behind the `hazmat` feature
    // this crate deliberately keeps out of its non-dev dependencies. This
    // function is server-side and is reachable only from
    // `nativeEncapsulateForServer`, a test-only JNI export -- no shipped
    // client path calls it. Said out loud so the next reader does not take
    // "the RNG panic is gone" to mean "from everywhere".
    let (ct, mut ss) = ek.encapsulate();
    let mut ss_bytes = Zeroizing::new(ss.to_vec());
    let ct_bytes = ct.to_vec();

    let psk = hkdf_to_psk(&ss_bytes, server_nonce);
    ss_bytes.fill(0);
    ss.zeroize();
    Ok((ct_bytes, psk))
}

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
fn hkdf_to_psk(shared_secret: &[u8], nonce: &[u8]) -> Zeroizing<Vec<u8>> {
    let (mut prk, hk) = Hkdf::<Sha256>::extract(Some(HKDF_SALT), shared_secret);
    let mut psk = Zeroizing::new(vec![0u8; PSK_LEN]);
    hk.expand(nonce, psk.as_mut_slice())
        .expect("HKDF length OK (RFC 5869)");
    prk.as_mut_slice().zeroize();
    psk
}

/// MR-2597: the key-confirmation tag for a shared secret and nonce,
/// HKDF-SHA-256(IKM = ss, salt = `HKDF_SALT`, info = `CONFIRM_LABEL` || nonce,
/// L = 32): the value the server sends as `pqKeyConfirmTag`. `expand_multi_info`
/// concatenates the two parts, with no length prefix, exactly as birdo-web
/// builds `info`. The PRK is extracted by hand and wiped, as in
/// [`hkdf_to_psk`] (MR-2112), before the expand's result is looked at.
fn hkdf_confirm_tag(
    shared_secret: &[u8],
    nonce: &[u8],
) -> Result<Zeroizing<[u8; CONFIRM_TAG_LEN]>, JniErr> {
    let (mut prk, hk) = Hkdf::<Sha256>::extract(Some(HKDF_SALT), shared_secret);
    let mut tag = Zeroizing::new([0u8; CONFIRM_TAG_LEN]);
    let expanded = hk.expand_multi_info(&[CONFIRM_LABEL, nonce], tag.as_mut_slice());
    prk.as_mut_slice().zeroize();
    expanded.map_err(|e| JniErr::Crypto(format!("HKDF expand failed: {e}")))?;
    Ok(tag)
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
    let Ok(ours) = hkdf_confirm_tag(shared_secret, nonce) else {
        return false;
    };
    CtOutput::<Sha256>::new(Output::<Sha256>::from(*ours)) == CtOutput::<Sha256>::new(theirs)
}

#[cfg(test)]
mod acvp {
    // MR-1432: NIST's ACVP ML-KEM-1024 vectors through this file's own key loading
    // (`load_secret_key`), PSK derivation (`derive_psk`, which `nativeDerivePsk`
    // calls), stored-key check (`stored_secret_key_is_usable`) and server role
    // (`encapsulate`). The vectors and the tests are shared with the iOS and the
    // server crate: native/testdata/birdo_pq_acvp.rs and birdo_pq_acvp_client.rs.
    use super::*;

    const ACVP_JSON: &str = include_str!("../../testdata/acvp-ml-kem-1024.json");
    const ACVP_NONCE: &[u8; NONCE_LEN] = b"MR-1432 ACVP decapsulation nonce";

    // KeyGen_internal(d, z), through the library: the app makes its key from
    // the system RNG, so no production function takes a seed.
    fn acvp_keygen(seed: &[u8]) -> (Vec<u8>, Vec<u8>) {
        let dk = DecapsulationKey::from_seed(Array::try_from(seed).expect("a 64-byte d || z"));
        #[allow(deprecated)]
        let expanded = dk.to_expanded_bytes();
        let ek = dk.encapsulation_key().to_bytes().to_vec();
        (ek, expanded.to_vec())
    }

    // Encaps_internal(ek, m), through the library: `encapsulate` draws its own m.
    fn acvp_encaps(ek: &[u8], m: &[u8]) -> Option<(Vec<u8>, Vec<u8>)> {
        let ek = EncapsulationKey::new(&Array::try_from(ek).ok()?).ok()?;
        let (ct, key) = ek.encapsulate_deterministic(&Array::try_from(m).expect("a 32-byte m"));
        Some((ct.to_vec(), key.to_vec()))
    }

    fn acvp_decaps(dk: &[u8], ct: &[u8]) -> Option<Vec<u8>> {
        let dk = load_secret_key(dk).ok()?;
        let ct = Array::try_from(ct).expect("a 1568-byte c");
        Some(dk.decapsulate(&ct).to_vec())
    }

    fn acvp_server_encaps(ek: &[u8]) -> Option<(Vec<u8>, Vec<u8>, Vec<u8>)> {
        let (ct, psk) = encapsulate(ek, ACVP_NONCE).ok()?;
        Some((ct, ACVP_NONCE.to_vec(), psk.to_vec()))
    }

    fn acvp_dk_accepted(dk: &[u8]) -> bool {
        stored_secret_key_is_usable(dk)
    }

    fn acvp_psk(dk: &[u8], ct: &[u8], nonce: &[u8], tag: Option<&[u8]>) -> Option<Vec<u8>> {
        let psk = derive_psk(&Zeroizing::new(dk.to_vec()), ct, nonce, tag).ok()?;
        Some(psk.to_vec())
    }

    include!("../../testdata/birdo_pq_acvp.rs");
    include!("../../testdata/birdo_pq_acvp_client.rs");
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
        let psk: Vec<u8> = { hkdf_to_psk(&ss, &nonce).to_vec() };
        assert_eq!(
            hex::encode(psk),
            "7b7fad70ecc0971d17b32a8409159faf20014e168e816c02b7739572a1fab11c"
        );
    }

    #[test]
    fn client_server_roundtrip_derives_identical_psk() {
        let kp = generate_keypair().expect("generate_keypair");
        // MR-2597: the 32 bytes the server mints; any other length is refused.
        let nonce = &[0x5au8; NONCE_LEN];

        let (ct, server_psk) = encapsulate(&kp.public_key, nonce).expect("encapsulate");
        assert_eq!(server_psk.len(), PSK_LEN);

        let client_psk = derive_psk(&kp.secret_key, &ct, nonce, None).expect("derive_psk");
        assert_eq!(client_psk.len(), PSK_LEN);

        assert_eq!(
            client_psk.as_slice(),
            server_psk.as_slice(),
            "client and server MUST derive identical PSK from the same (sk, ct, nonce)"
        );
    }

    #[test]
    fn different_nonces_produce_different_psks() {
        let kp = generate_keypair().expect("kp");
        let (ct, psk_a) = encapsulate(&kp.public_key, &[0xa0; NONCE_LEN]).expect("enc A");
        let (_, psk_b) = encapsulate(&kp.public_key, &[0xb0; NONCE_LEN]).expect("enc B");
        assert_ne!(psk_a.as_slice(), psk_b.as_slice());
        let client_a = derive_psk(&kp.secret_key, &ct, &[0xa0; NONCE_LEN], None).unwrap();
        assert_eq!(client_a.as_slice(), psk_a.as_slice());
    }

    #[test]
    fn fresh_encap_each_call() {
        let kp = generate_keypair().expect("kp");
        let (ct1, _) = encapsulate(&kp.public_key, b"n").expect("enc 1");
        let (ct2, _) = encapsulate(&kp.public_key, b"n").expect("enc 2");
        assert_ne!(ct1, ct2, "encap MUST use fresh randomness per call");
    }

    /// MR-1742: two connects never share a key. Kotlin calls this generator once
    /// for every connect (`BirdoPqManagerTest` runs that with a stand-in), so two
    /// calls have to give two different pairs.
    #[test]
    fn fresh_keypair_each_call() {
        let first = generate_keypair().expect("kp 1");
        let second = generate_keypair().expect("kp 2");
        // `assert!`, not `assert_ne!`, which would print the keys.
        assert!(
            first.public_key != second.public_key,
            "two calls gave one public key"
        );
        assert!(
            first.secret_key.as_slice() != second.secret_key.as_slice(),
            "two calls gave one secret key"
        );
    }

    #[test]
    fn malformed_inputs_error_cleanly() {
        let _kp = generate_keypair().expect("kp");
        let r1 = derive_psk(
            &Zeroizing::new(vec![0u8; 16]),
            b"x",
            &[0u8; NONCE_LEN],
            None,
        );
        assert!(matches!(r1, Err(JniErr::Crypto(_))));
        let r2 = encapsulate(&[0u8; 16], b"n");
        assert!(matches!(r2, Err(JniErr::Crypto(_))));
    }

    #[test]
    fn kem_sizes_match_fips_203() {
        let kp = generate_keypair().expect("kp");
        assert_eq!(
            kp.public_key.len(),
            1568,
            "ML-KEM-1024 pk size per FIPS 203"
        );
        assert_eq!(
            kp.secret_key.len(),
            3168,
            "ML-KEM-1024 sk size per FIPS 203"
        );
    }

    /// The only test in this repo that can detect byte-incompatibility with the
    /// PRODUCTION server.
    ///
    /// The server does not run Rust: `birdo-web backend/src/vpn/birdo-pq.service.ts`
    /// encapsulates with `@noble/post-quantum`. Every other test here is a
    /// self-consistent round trip, and a KEM that is internally correct but
    /// byte-incompatible with the server passes all of them — FIPS 203 implicit
    /// rejection means the only field symptom would be a `WireGuard` handshake
    /// that silently never completes.
    ///
    /// The vectors are `native/testdata/birdo-pq-ml-kem-1024.kat.json`, a
    /// byte-for-byte copy of the fixture the backend's own tests use.
    #[test]
    fn kat_vs_noble() {
        let seed = unhex(NOBLE_KEYGEN_SEED_HEX);
        let seed_arr = Array::try_from(&seed[..]).expect("64-byte seed");
        let dk = DecapsulationKey::from_seed(seed_arr);

        // (1) FIPS 203 keygen is deterministic in (d, z): the same 64-byte seed
        //     must give the server's exact encapsulation key ...
        assert_eq!(
            dk.encapsulation_key().to_bytes().as_slice(),
            &unhex(NOBLE_EK_HEX)[..],
            "ek from the KAT seed must equal the server fixture's publicKeyB64"
        );
        // (2) ... and the server's exact 3168-byte stored encoding.
        #[allow(deprecated)]
        let dk_bytes = dk.to_expanded_bytes();
        assert_eq!(
            dk_bytes.as_slice(),
            &unhex(NOBLE_DK_HEX)[..],
            "expanded dk must equal the server fixture's secretKeyB64"
        );

        // (3) Deterministic encapsulation with the fixture's randomness must
        //     reproduce the server's ciphertext and shared secret.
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

        // (4) The production path: load the SERVER-produced 3168-byte key from
        //     its serialized form and decapsulate the SERVER's ciphertext.
        let stored = Zeroizing::new(unhex(NOBLE_DK_HEX));
        let loaded = load_secret_key(&stored).expect("server-produced dk must load");
        let ct_arr = Array::try_from(&unhex(NOBLE_CT_HEX)[..]).expect("ct");
        assert_eq!(
            loaded.decapsulate(&ct_arr).as_slice(),
            &unhex(NOBLE_SS_HEX)[..],
            "decapsulate(ct, dk) must equal sharedSecretB64"
        );

        // (5) And the whole BirdoPQ v1 construction end to end.
        let psk = derive_psk(&stored, &unhex(NOBLE_CT_HEX), &unhex(NOBLE_NONCE_HEX), None)
            .expect("derive_psk");
        assert_eq!(
            psk.as_slice(),
            &unhex(NOBLE_PSK_HEX)[..],
            "hkdf_to_psk(ss, nonce) must equal presharedKeyB64"
        );
    }

    /// The install-base guard.
    ///
    /// `PQCLEAN_DK_HEX` is a real 3168-byte expanded decapsulation key produced
    /// by `pqcrypto-mlkem` 0.1.1 (`PQClean` `MLKEM1024_CLEAN`) — bit-for-bit what
    /// is sealed in `RosenpassKeyStore` on every device that installed 1.4.28
    /// or earlier. If a future KEM change stops reading this, every existing
    /// install loses its key silently. Never delete this test.
    #[test]
    fn stored_pqclean_dk_loads_and_derives_same_psk() {
        let stored = Zeroizing::new(unhex(PQCLEAN_DK_HEX));
        assert_eq!(stored.len(), DK_LEN);

        let loaded = load_secret_key(&stored).expect("PQClean-produced dk must still load");
        assert_eq!(
            loaded.encapsulation_key().to_bytes().as_slice(),
            &unhex(PQCLEAN_EK_HEX)[..],
            "the ek recovered from the stored PQClean dk must match the stored PQClean ek"
        );

        // The fixture's nonce is 33 bytes, minted before MR-2597's 32-byte
        // rule, so it is replayed through the derivation behind that rule.
        let nonce = unhex(PQCLEAN_NONCE_HEX);
        let psk = decapsulate_to_psk(&stored, &unhex(PQCLEAN_CT_HEX), &nonce, None)
            .expect("derive_psk on a PQClean-stored key");
        assert_eq!(
            psk.as_slice(),
            &unhex(PQCLEAN_PSK_HEX)[..],
            "the PSK from a PQClean-stored key must be unchanged"
        );
        // A live answer with that nonce is refused before anything else.
        assert!(matches!(
            derive_psk(&stored, &unhex(PQCLEAN_CT_HEX), &nonce, None),
            Err(JniErr::BadNonce(33))
        ));
    }

    /// `KeyExport::to_bytes()` returns a 64-byte Seed and panics for keys loaded
    /// from the expanded form. Nothing in the Android or iOS test suite would
    /// have caught either before this assertion existed.
    #[test]
    fn stored_key_length_is_3168() {
        let kp = generate_keypair().expect("kp");
        assert_eq!(
            kp.secret_key.len(),
            3168,
            "the stored secret-key encoding must be the 3168-byte expanded form, not a 64-byte seed"
        );
        assert_eq!(kp.public_key.len(), 1568);
    }

    /// FIPS 203 §7.3 is a NEW hard error on an existing install base. It must
    /// lead to a re-key, not to a connect-failure loop.
    #[test]
    fn corrupt_dk_returns_invalid_key_and_rekeys() {
        let mut corrupt = unhex(PQCLEAN_DK_HEX);
        // Byte 3100 sits inside the encapsulation key embedded at dk[1536..3104],
        // so the FIPS 203 §7.3 comparison against the stored H(ek) at
        // dk[3104..3136] must reject it.
        corrupt[3100] ^= 0xff;
        assert_eq!(
            corrupt.len(),
            DK_LEN,
            "still the right LENGTH — only the content is wrong"
        );

        assert!(
            !stored_secret_key_is_usable(&corrupt),
            "a corrupted stored key must be reported unusable so the caller re-keys"
        );
        let nonce = [0x6eu8; NONCE_LEN];
        let err = derive_psk(
            &Zeroizing::new(corrupt),
            &unhex(PQCLEAN_CT_HEX),
            &nonce,
            None,
        );
        assert!(matches!(err, Err(JniErr::Crypto(_))));

        // The re-key branch: the caller discards and regenerates, and the fresh
        // key works immediately.
        let fresh = generate_keypair().expect("re-key");
        assert!(stored_secret_key_is_usable(&fresh.secret_key));
        let (ct, server_psk) = encapsulate(&fresh.public_key, &nonce).expect("encap");
        let client_psk = derive_psk(&fresh.secret_key, &ct, &nonce, None).expect("derive");
        assert_eq!(client_psk.as_slice(), server_psk.as_slice());
    }

    /// Implicit rejection is protocol behaviour, not a bug: a wrong-but-valid
    /// decapsulation key yields a stable, different shared secret with no error
    /// and no panic. Locked in so nobody "fixes" it into a `Result`.
    #[test]
    fn implicit_rejection_is_deterministic_and_silent() {
        let real = Zeroizing::new(unhex(PQCLEAN_DK_HEX));
        let wrong = generate_keypair().expect("kp").secret_key;
        let ct = unhex(PQCLEAN_CT_HEX);
        let nonce = [0x6eu8; NONCE_LEN];

        let a = derive_psk(&wrong, &ct, &nonce, None).expect("no error on a wrong key");
        let b = derive_psk(&wrong, &ct, &nonce, None).expect("no error on a wrong key");
        assert_eq!(
            a.as_slice(),
            b.as_slice(),
            "implicit rejection must be deterministic"
        );

        let good = derive_psk(&real, &ct, &nonce, None).expect("real key");
        assert_ne!(
            a.as_slice(),
            good.as_slice(),
            "and must differ from the true PSK"
        );
    }

    /// MR-2121: `BirdoPqManager.storedPublicKeyMatchesSecretKey` compares the
    /// stored public key with `sk[1536..3104]` instead of asking the KEM. That
    /// is only right if the FIPS 203 expanded decapsulation key really is
    /// `dk_pke (1536) || ek (1568) || H(ek) (32) || z (32)`, so pin the layout
    /// here, on a fresh key AND on the `PQClean` key already sealed on devices.
    #[test]
    fn embedded_ek_sits_at_1536_in_the_expanded_dk() {
        let fresh = generate_keypair().expect("kp");
        assert_eq!(&fresh.secret_key[1536..3104], fresh.public_key.as_slice());

        let stored = unhex(PQCLEAN_DK_HEX);
        assert_eq!(&stored[1536..3104], &unhex(PQCLEAN_EK_HEX)[..]);
        assert_eq!(
            DK_LEN - EK_LEN - 64,
            1536,
            "the offset the Kotlin check uses"
        );
    }

    /// MR-2122 / MR-2112. No behavioural test can see a stack or heap residue,
    /// so this one reads the source, as desktop's
    /// `the_windows_keypair_lives_in_the_admin_only_directory` does: every
    /// `StoredDk` copy of the secret key is bound `mut` and zeroized, the
    /// keygen temporary is `Zeroizing`, and the HKDF PRK is extracted by hand
    /// and wiped rather than dropped inside `Hkdf::new`.
    #[test]
    fn secret_copies_are_wiped_by_hand() {
        let source = include_str!("handshake.rs");
        let production = source
            .split("#[cfg(test)]")
            .next()
            .expect("production half");

        let copies = production.matches("StoredDk::try_from(").count();
        assert!(
            copies >= 1,
            "the scan found no StoredDk copy: it is vacuous"
        );
        assert_eq!(
            production
                .matches("let mut enc = StoredDk::try_from(")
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
            production.contains("Zeroizing::new(dk.to_expanded_bytes())"),
            "the keygen's expanded-key temporary must be Zeroizing"
        );
        assert!(
            !production.contains("Hkdf::<Sha256>::new("),
            "Hkdf::new drops the PRK unwiped; extract it and wipe it"
        );
        assert!(production.contains("prk.as_mut_slice().zeroize();"));
    }

    /// The generated constants must not drift from the JSON fixtures they came
    /// from. This is the only crate that re-parses them (it already has base64);
    /// the iOS and server crates consume the constants.
    #[test]
    fn kat_hex_constants_match_the_committed_fixtures() {
        use base64::engine::general_purpose::STANDARD as B64;
        use base64::Engine;

        // Deliberately dependency-free: pull the quoted value that follows a
        // `"key":` in the fixture rather than adding a JSON parser to a crate
        // that ships in the APK.
        fn field<'a>(json: &'a str, key: &str) -> &'a str {
            let needle = format!("\"{key}\":");
            let rest = &json[json.find(&needle).expect("fixture key present") + needle.len()..];
            let start = rest.find('"').expect("value opens") + 1;
            let end = start + rest[start..].find('"').expect("value closes");
            &rest[start..end]
        }

        let noble = include_str!("../../testdata/birdo-pq-ml-kem-1024.kat.json");
        let pqclean = include_str!("../../testdata/birdo-pq-pqclean-stored-key.json");

        for (key, expected) in [
            ("keygenSeedB64", NOBLE_KEYGEN_SEED_HEX),
            ("encapsRandomnessB64", NOBLE_ENCAPS_RANDOMNESS_HEX),
            ("publicKeyB64", NOBLE_EK_HEX),
            ("secretKeyB64", NOBLE_DK_HEX),
            ("cipherTextB64", NOBLE_CT_HEX),
            ("sharedSecretB64", NOBLE_SS_HEX),
            ("nonceB64", NOBLE_NONCE_HEX),
            ("presharedKeyB64", NOBLE_PSK_HEX),
        ] {
            let raw = B64.decode(field(noble, key)).expect("fixture base64");
            assert_eq!(
                hex::encode(raw),
                expected,
                "{key} drifted from the @noble fixture"
            );
        }

        for (key, expected) in [
            ("encapsulationKeyHex", PQCLEAN_EK_HEX),
            ("expandedDecapsulationKeyHex", PQCLEAN_DK_HEX),
            ("cipherTextHex", PQCLEAN_CT_HEX),
            ("sharedSecretHex", PQCLEAN_SS_HEX),
            ("nonceHex", PQCLEAN_NONCE_HEX),
            ("presharedKeyHex", PQCLEAN_PSK_HEX),
        ] {
            assert_eq!(
                field(pqclean, key),
                expected,
                "{key} drifted from the PQClean fixture"
            );
        }
    }

    // ── MR-2597: key confirmation and the 32-byte nonce ─────────────────

    /// The server KAT fixture's answer: its stored key, ciphertext, nonce and
    /// shared secret (`birdo-pq-ml-kem-1024.kat.json`).
    fn kat() -> (Zeroizing<Vec<u8>>, Vec<u8>, Vec<u8>, Vec<u8>) {
        (
            Zeroizing::new(unhex(NOBLE_DK_HEX)),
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
    /// birdo-web `backend/src/vpn/birdo-pq.service.spec.ts` (#968) and in
    /// Desktop-Client `src-tauri/src/vpn/birdo_pq.rs` (#476), and the MR-2417
    /// review recomputed both from an independent RFC 5869 HKDF.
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
        assert_ne!(tag.as_slice(), hkdf_to_psk(&ss, &nonce).as_slice());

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

    /// The server's own tag: the PSK is derived, and it is the server's.
    #[test]
    fn a_matching_tag_derives_the_servers_psk() {
        let (dk, ct, nonce, ss) = kat();
        let tag = unhex("f7fb270c59761f41242c1bd5ea3d6dd04fa14e9d7b3f287202407962fdc5243d");
        assert_eq!(&tag[..], &server_tag(&ss, &nonce)[..]);
        let psk = derive_psk(&dk, &ct, &nonce, Some(&tag)).expect("the server's own tag");
        assert_eq!(psk.as_slice(), &unhex(NOBLE_PSK_HEX)[..]);
    }

    /// The field symptom MR-2597 is about: the server's tag is for another key
    /// than the one this client derives, or is no tag at all. The derivation
    /// stops with `KeyMismatch` and no PSK comes back.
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
            ("empty", Vec::new()),
        ];
        for (what, tag) in cases {
            assert!(
                matches!(
                    derive_psk(&dk, &ct, &nonce, Some(&tag)),
                    Err(JniErr::KeyMismatch)
                ),
                "{what}"
            );
        }

        // Implicit rejection, the case the tag exists for: a stranger's key
        // decapsulates to a secret of its own with no error. With the tag that
        // is a refusal; without it, a PSK the server does not have.
        let stranger = generate_keypair().expect("kp").secret_key;
        assert!(matches!(
            derive_psk(&stranger, &ct, &nonce, Some(&right)),
            Err(JniErr::KeyMismatch)
        ));
        let silent = derive_psk(&stranger, &ct, &nonce, None).expect("no tag, no check");
        assert_ne!(silent.as_slice(), &unhex(NOBLE_PSK_HEX)[..]);
    }

    /// An older server sends no tag: the derivation is exactly what it was
    /// before MR-2597, so the server and the app can deploy in either order.
    #[test]
    fn no_tag_is_the_legacy_path() {
        let (dk, ct, nonce, _) = kat();
        let psk = derive_psk(&dk, &ct, &nonce, None).expect("no tag is not an error");
        assert_eq!(psk.as_slice(), &unhex(NOBLE_PSK_HEX)[..]);
    }

    /// MR-2417 review L1: exactly the 32 bytes birdo-web mints. Every other
    /// length is refused before anything is decapsulated, with or without a
    /// tag (even one computed for that very nonce).
    #[test]
    fn the_nonce_is_exactly_the_32_bytes_the_server_mints() {
        let (dk, ct, nonce, ss) = kat();
        assert_eq!(nonce.len(), NONCE_LEN, "the server's own nonce");
        for len in [0usize, 1, 16, 31, 33, 53, 64, 65] {
            let n = vec![0x24u8; len];
            let tag = server_tag(&ss, &n);
            assert!(
                matches!(derive_psk(&dk, &ct, &n, None), Err(JniErr::BadNonce(l)) if l == len),
                "{len} bytes, no tag"
            );
            assert!(
                matches!(derive_psk(&dk, &ct, &n, Some(&tag)), Err(JniErr::BadNonce(l)) if l == len),
                "{len} bytes, with its own tag"
            );
        }
    }

    /// MR-2417 review L1, the attack itself: a rewriter strips the tag and
    /// sends `"BirdoPQ-v1-KeyConfirm" || N0` (53 bytes) as the nonce. Without
    /// the 32-byte rule the PSK would be HKDF(ss, label || N0), the very tag
    /// the honest answer published. With it nothing is derived.
    #[test]
    fn a_nonce_rewritten_to_label_and_nonce_derives_nothing() {
        let (dk, ct, n0, ss) = kat();
        let published = server_tag(&ss, &n0);
        let mut rewritten = b"BirdoPQ-v1-KeyConfirm".to_vec();
        rewritten.extend_from_slice(&n0);
        assert_eq!(rewritten.len(), 53);
        let unguarded = decapsulate_to_psk(&dk, &ct, &rewritten, None).expect("derives");
        assert_eq!(
            unguarded.as_slice(),
            &published[..],
            "the rule-free PSK is the published tag"
        );
        assert!(matches!(
            derive_psk(&dk, &ct, &rewritten, None),
            Err(JniErr::BadNonce(53))
        ));
    }

    /// The production half of this file, line endings normalised.
    fn production_source() -> String {
        let source = include_str!("handshake.rs").replace('\r', "");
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
    /// `secret_copies_are_wiped_by_hand` pins the wipes (Desktop pins its own
    /// the same way).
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
    /// `confirm_tag_matches`, and the entry point refuses a bad nonce first and
    /// has no derivation of its own.
    #[test]
    fn the_tag_is_checked_before_the_psk_is_derived() {
        let production = production_source();
        let body = body_of(&production, "fn decapsulate_to_psk(");
        let check = body
            .find("confirm_tag_matches(")
            .expect("the tag is checked");
        let gate = body
            .find("let psk = if confirmed {")
            .expect("the PSK is derived only when confirmed");
        let derive = body.find("hkdf_to_psk(").expect("the PSK is derived");
        assert_eq!(body.matches("hkdf_to_psk(").count(), 1, "{body}");
        assert!(check < gate && gate < derive, "{body}");
        assert!(body.contains("Err(JniErr::KeyMismatch)"), "{body}");

        let entry = body_of(&production, "pub fn derive_psk(");
        assert!(!entry.contains("hkdf_to_psk("), "{entry}");
        let nonce_rule = entry
            .find("if server_nonce.len() != NONCE_LEN {")
            .expect("the nonce rule");
        let decap = entry.find("decapsulate_to_psk(").expect("the derivation");
        assert!(nonce_rule < decap, "{entry}");
    }
}
