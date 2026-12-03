import XCTest

/// MR-745 / MR-2597 — pins `BirdoPQNonce`, compiled directly into this
/// un-hosted bundle.
///
/// The server-minted per-connect nonce becomes the HKDF `info` of the BirdoPQ
/// PSK. iOS used to accept any length, including an empty one; MR-745 bounded
/// it to 1...64 bytes, and MR-2597 (MR-2417 review L1) to EXACTLY the 32 the
/// server mints, read as Desktop reads it: canonical, padded standard Base64.
/// These pin that bound, and that anything else is refused (nil, so the
/// derivation fails closed) rather than truncated or padded into something
/// usable.
final class PQNonceTests: XCTestCase {

    private func base64(count: Int) -> String {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0) }).base64EncodedString()
    }

    /// The server mints 32 bytes: the everyday case decodes unchanged.
    func testTheServersThirtyTwoByteNonceDecodes() {
        let expected = Data((0..<32).map { UInt8(truncatingIfNeeded: $0) })
        XCTAssertEqual(BirdoPQNonce.decode(expected.base64EncodedString()), expected)
    }

    /// THE regression of MR-2597: 31 and 33 bytes (and MR-745's old ends, 1
    /// and 64) were accepted. With the key-confirmation tag stripped, a nonce
    /// of "BirdoPQ-v1-KeyConfirm" || nonce (53 bytes) would make the PSK the
    /// tag the honest answer published.
    func testEveryLengthButThirtyTwoIsRefused() {
        for count in [1, 16, 31, 33, 53, 64, 65] {
            XCTAssertNil(BirdoPQNonce.decode(base64(count: count)), "\(count) bytes")
        }
        let labelAndNonce = Data("BirdoPQ-v1-KeyConfirm".utf8) + Data(repeating: 0x2a, count: 32)
        XCTAssertEqual(labelAndNonce.count, 53)
        XCTAssertNil(BirdoPQNonce.decode(labelAndNonce.base64EncodedString()))
        XCTAssertNil(BirdoPQNonce.decode(base64(count: 64 * 1024)),
                     "an unbounded nonce must be refused before it is even decoded")
    }

    /// Read as Desktop's Rust `base64` STANDARD engine reads it: 44 characters
    /// of canonical, padded standard Base64, nothing else.
    func testOnlyTheCanonicalTextOfThirtyTwoBytesIsTaken() {
        let canonical = base64(count: 32)
        XCTAssertEqual(canonical.count, 44)
        XCTAssertNil(BirdoPQNonce.decode(String(canonical.dropLast())), "unpadded")
        XCTAssertNil(BirdoPQNonce.decode(canonical + "\n"), "a trailing newline")
        XCTAssertNil(BirdoPQNonce.decode(" " + String(canonical.dropFirst())), "a space")
        let urlSafe = Data(repeating: 0xfb, count: 32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        XCTAssertNil(BirdoPQNonce.decode(urlSafe), "URL-safe alphabet")
        XCTAssertNil(BirdoPQNonce.decode(PQBase64Fixtures.spareBitsSet(canonical)), "non-zero padding bits")
    }

    func testAnAbsentEmptyOrMalformedNonceIsRefused() {
        XCTAssertNil(BirdoPQNonce.decode(nil))
        XCTAssertNil(BirdoPQNonce.decode(""))
        XCTAssertNil(BirdoPQNonce.decode("not base64!"))
        // Valid Base64 of zero bytes is still no nonce.
        XCTAssertNil(BirdoPQNonce.decode(Data().base64EncodedString()))
    }

    func testTheBoundMatchesAndroid() {
        // Android: BirdoPqWire.NONCE_BYTES = 32; desktop NONCE_BYTES = 32.
        XCTAssertEqual(BirdoPQNonce.bytes, 32)
        XCTAssertEqual(BirdoPQNonce.base64Length, base64(count: 32).count)
    }
}

/// Shared by the PQ tests: Base64 texts Foundation decodes and Desktop refuses.
enum PQBase64Fixtures {
    static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

    /// `canonical` (padded Base64 of 32 bytes) with a spare bit of its last
    /// character before `=` set: the same 32 bytes to a lenient decoder, not
    /// the canonical text.
    static func spareBitsSet(_ canonical: String) -> String {
        var chars = Array(canonical)
        let index = alphabet.firstIndex(of: chars[42])!
        chars[42] = alphabet[index | 1]
        return String(chars)
    }
}
