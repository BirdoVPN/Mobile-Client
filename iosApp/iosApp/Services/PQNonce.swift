import Foundation

/// MR-745: the per-connect BirdoPQ nonce, decoded and BOUNDED before it reaches
/// the native HKDF.
///
/// The server mints 32 random bytes per connect and sends them Base64 in
/// `rosenpassEndpoint` (the re-used field name). They become the HKDF `info`
/// for the PSK. iOS took any length, so a misconfigured or tampered server
/// could hand the native library an empty or arbitrarily long `info`.
///
/// MR-2597 (MR-2417 review L1) narrowed MR-745's 1...64 bytes to EXACTLY the
/// 32 the server mints, on all three clients: with the key-confirmation tag
/// stripped, a nonce rewritten to "BirdoPQ-v1-KeyConfirm" || nonce (53 bytes)
/// would make this client's PSK the tag the honest answer published. The text
/// is read as Desktop-Client reads it (`server_nonce` in `birdo_pq.rs`):
/// canonical, padded standard Base64, checked before it is decoded. Refusing
/// fails the PQ derivation closed, exactly like an absent nonce (PFA-M5).
///
/// Foundation-only, so `PQNonceTests` can pin it: `BirdoPQManager.swift`, its
/// only caller, imports `BirdoPQNative` and cannot be compiled into the test
/// bundle.
enum BirdoPQNonce {
    /// Exactly what the server mints (birdo-web `PQ_NONCE_BYTES`), as on
    /// Android (`BirdoPqWire.NONCE_BYTES`) and desktop (`NONCE_BYTES`).
    static let bytes = 32

    /// The Base64 text of `bytes` bytes, padded: 44 characters. Checked before
    /// decoding, so an oversized value is never decoded at all.
    static let base64Length = BirdoPQBase64.paddedLength(of: bytes)

    /// The nonce bytes, or nil when the value is absent, or anything but the
    /// canonical Base64 of exactly 32 bytes.
    static func decode(_ base64: String?) -> Data? {
        guard let base64 else { return nil }
        return BirdoPQBase64.decodeExactly(bytes, from: base64)
    }
}

/// MR-2597: the server's key-confirmation tag (`pqKeyConfirmTag`, contract
/// 1.1.0, birdo-web #968), read as Desktop-Client reads it
/// (`server_confirm_tag` in `birdo_pq.rs`, #476):
///
/// - absent or JSON `null`: no tag, an older server. The PSK is derived
///   without the check, as before;
/// - the canonical, padded standard Base64 of exactly 32 bytes: the tag;
/// - anything else (an empty or malformed string, another length, a value
///   that is not a string): NOT a tag, which is a mismatch and never the
///   no-tag path.
///
/// The native derivation compares the tag in constant time before the PSK
/// exists (`birdo_pq_derive_psk`). Foundation-only, pinned by PQFailureTests.
enum BirdoPQKeyConfirmTag {
    /// One SHA-256 output (birdo-web `PQ_CONFIRM_TAG_BYTES`).
    static let bytes = 32

    enum Decoded: Equatable, Sendable {
        case absent
        case tag(Data)
        case notATag
    }

    static func decode(_ field: PQKeyConfirmTagField) -> Decoded {
        switch field {
        case .absent:
            return .absent
        case .notAString:
            return .notATag
        case .text(let text):
            guard let tag = BirdoPQBase64.decodeExactly(bytes, from: text) else { return .notATag }
            return .tag(tag)
        }
    }

    /// MR-2682 (review of #686, I3): the tag as `birdo_pq_derive_psk` may
    /// take it. Only nil (no tag: an older server) becomes the native
    /// (NULL, 0), the unchecked derivation. A tag is exactly `bytes`
    /// (`BIRDO_PQ_CONFIRM_TAG_LEN`) long, or it is a mismatch before the
    /// native call: an empty one's bytes can have no address, which the
    /// native entry would read as "no tag". `decode` already guarantees the
    /// length, so this fails closed only if that ever changes.
    static func forDerivation(_ tag: Data?) throws -> Data? {
        guard let tag else { return nil }
        guard tag.count == bytes else { throw PQFailure.keyMismatch }
        return tag
    }
}

/// The Base64 rule the nonce and the tag share: what Rust's `base64` STANDARD
/// engine takes on Desktop. Foundation's decoder also takes non-zero padding
/// bits (and, with options, line breaks); only the text that re-encodes to
/// itself is accepted here, so the clients cannot differ.
enum BirdoPQBase64 {
    static func paddedLength(of bytes: Int) -> Int { 4 * ((bytes + 2) / 3) }

    static func decodeExactly(_ bytes: Int, from text: String) -> Data? {
        guard text.utf8.count == paddedLength(of: bytes),
              let data = Data(base64Encoded: text),
              data.count == bytes,
              data.base64EncodedString() == text else {
            return nil
        }
        return data
    }
}
