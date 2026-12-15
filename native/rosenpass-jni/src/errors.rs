//! Error helpers for the JNI surface.
//!
//! Rust panics MUST NOT cross the JNI boundary — that's UB. We `panic = "abort"`
//! in release builds, and convert all recoverable failures to Java exceptions
//! via `throw_runtime`.

use jni::JNIEnv;
use std::fmt;

/// `BirdoPQ` v1 is a single ML-KEM exchange (see lib.rs), so the failures the
/// JNI surface can report are KEM ones, and since MR-2597 the two checks made
/// on the server's answer before any PSK exists. The `NotImplemented` (M2-gated
/// entry points) and `Protocol` (Rosenpass frame errors) variants that used to
/// sit here were never constructed by anything and are gone; add a variant
/// back together with the code path that produces it.
#[derive(Debug)]
pub enum JniErr {
    /// PQ KEM failure (encapsulation/decapsulation rejected). Possibly an
    /// active attacker; caller should drop the session.
    Crypto(String),
    /// MR-2597 (MR-2417 review L1): the per-connect nonce is not the 32 bytes
    /// birdo-web mints. Carries its length, nothing else.
    BadNonce(usize),
    /// MR-2597: the server's key-confirmation tag (`pqKeyConfirmTag`) is not
    /// the one this client derives from its own shared secret, so the two
    /// sides disagree on the key. No PSK was derived. Carries nothing: no key
    /// material, no tag.
    KeyMismatch,
}

impl fmt::Display for JniErr {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Crypto(s) => write!(f, "post-quantum crypto error: {s}"),
            Self::BadNonce(len) => write!(
                f,
                "post-quantum nonce is {len} bytes, not the {} the server mints",
                crate::handshake::NONCE_LEN
            ),
            Self::KeyMismatch => write!(
                f,
                "post-quantum key confirmation failed: the server's tag does not match this client's key"
            ),
        }
    }
}

impl std::error::Error for JniErr {}

/// Throw `java.lang.RuntimeException(msg)` on the JVM side.
///
/// After calling this, the caller MUST return immediately — any further JNI
/// call before the exception is consumed will assert in the JVM.
pub fn throw_runtime(env: &mut JNIEnv<'_>, msg: &str) {
    let _ = env.throw_new("java/lang/RuntimeException", msg);
}
