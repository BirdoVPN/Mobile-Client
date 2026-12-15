import XCTest

/// MR-2287 (A-M37) — pins `PQFailure` and `PQDecapsulationPlan`, compiled
/// directly into this un-hosted bundle.
///
/// `BirdoPQManager.tryDecapsulate` returned the same nil for a classical
/// session and for every way a post-quantum one could fail, and the reason
/// reached only a Debug-build log. These pin that each failure is now told
/// apart, in the order the manager always checked, that a classical session
/// is still not a failure, and that the codes stay fixed literals safe to
/// show and to count.
final class PQFailureTests: XCTestCase {

    /// ML-KEM-1024's ciphertext length (`BIRDO_PQ_CIPHERTEXT_LEN`).
    private let ctLen = 1568

    private func bytes(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0) })
    }

    private func plan(quantumEnabled: Bool = true,
                      ciphertext: String?,
                      nonce: Data?,
                      hasKeypair: Bool = true,
                      confirmTag: PQKeyConfirmTagField = .absent) throws -> PQDecapsulationPlan {
        try PQDecapsulationPlan.make(quantumEnabled: quantumEnabled,
                                     ciphertextBase64: ciphertext,
                                     nonce: nonce,
                                     confirmTag: confirmTag,
                                     ciphertextLength: ctLen,
                                     hasKeypair: hasKeypair)
    }

    private func assertFails(_ expected: PQFailure,
                             _ body: () throws -> PQDecapsulationPlan,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual(error as? PQFailure, expected, file: file, line: line)
        }
    }

    // MARK: - The plan

    func testAWellFormedPostQuantumAnswerIsDerived() throws {
        let ct = bytes(ctLen)
        let nonce = bytes(32)
        // No tag (an older server): derived without the check, as before.
        XCTAssertEqual(try plan(ciphertext: ct.base64EncodedString(), nonce: nonce),
                       .derive(ciphertext: ct, nonce: nonce, confirmTag: nil))
    }

    /// The one nil `tryDecapsulate` may still return: the server did not make
    /// the session post-quantum. Whatever else the answer holds is ignored.
    func testAClassicalSessionIsNotAFailure() throws {
        XCTAssertEqual(try plan(quantumEnabled: false, ciphertext: nil, nonce: nil, hasKeypair: false),
                       .classical)
        XCTAssertEqual(try plan(quantumEnabled: false, ciphertext: "junk", nonce: nil), .classical)
    }

    /// THE regression: each of these was the same nil as a classical session.
    func testEachPostQuantumFailureHasItsOwnReason() {
        let goodCt = bytes(ctLen).base64EncodedString()
        let goodNonce = bytes(32)
        assertFails(.ciphertextMissing) { try plan(ciphertext: nil, nonce: goodNonce) }
        assertFails(.ciphertextMalformed) { try plan(ciphertext: "not base64!", nonce: goodNonce) }
        assertFails(.ciphertextWrongSize) {
            try plan(ciphertext: bytes(ctLen - 1).base64EncodedString(), nonce: goodNonce)
        }
        assertFails(.ciphertextWrongSize) { try plan(ciphertext: "", nonce: goodNonce) }
        assertFails(.nonceInvalid) { try plan(ciphertext: goodCt, nonce: nil) }
        assertFails(.keypairUnavailable) { try plan(ciphertext: goodCt, nonce: goodNonce, hasKeypair: false) }
    }

    /// The manager's order: ciphertext, then nonce, then keypair. The first
    /// thing wrong is the reason, so an answer with everything wrong reports
    /// its ciphertext.
    func testTheFirstFailingCheckIsTheReason() {
        assertFails(.ciphertextMissing) { try plan(ciphertext: nil, nonce: nil, hasKeypair: false) }
        assertFails(.ciphertextMalformed) { try plan(ciphertext: "%%%", nonce: nil, hasKeypair: false) }
        assertFails(.nonceInvalid) {
            try plan(ciphertext: bytes(ctLen).base64EncodedString(), nonce: nil, hasKeypair: false)
        }
    }

    /// The nonce reaching the plan is `BirdoPQNonce.decode`'s answer, so a
    /// nonce that is not 32 bytes (MR-745, MR-2597) is `nonceInvalid`, not a
    /// derivation.
    func testAnOutOfBoundsNonceIsInvalid() {
        for count in [31, 33, 65] {
            let wrong = BirdoPQNonce.decode(bytes(count).base64EncodedString())
            assertFails(.nonceInvalid) {
                try plan(ciphertext: bytes(ctLen).base64EncodedString(), nonce: wrong)
            }
        }
    }

    // MARK: - The codes

    /// Shown in the message and counted: fixed, lower snake case, `pq_`
    /// prefixed, unique, and short. A digit run or a dot would be the first
    /// sign of something interpolated into one.
    func testTheCodesAreFixedSafeLiterals() {
        let codes = PQFailure.allCases.map(\.code)
        XCTAssertEqual(Set(codes).count, codes.count, "two failures share a code")
        for code in codes {
            XCTAssertTrue(code.hasPrefix("pq_"), code)
            XCTAssertNotNil(code.range(of: "^[a-z_]{4,40}$", options: .regularExpression),
                            "\(code) is not a short lower_snake literal")
        }
        // Pinned: a rename changes what support reads and what was counted.
        XCTAssertEqual(codes, [
            "pq_server_not_pq",
            "pq_ciphertext_missing",
            "pq_ciphertext_malformed",
            "pq_ciphertext_wrong_size",
            "pq_nonce_invalid",
            "pq_keypair_unavailable",
            "pq_derive_failed",
            "pq_key_mismatch",
        ])
    }

    /// MR-2597 review L1: a key mismatch says Desktop-Client #476's shipped
    /// sentence, word for word (src/lib/errors.ts PQ_KEY_MISMATCH_COPY, action
    /// update), as Android's SessionCopy.PQ_KEY_MISMATCH does, and never
    /// nudges the user to turn Quantum Protection off.
    func testAKeyMismatchSaysDesktopsSentence() {
        XCTAssertEqual(PQFailure.keyMismatchCopy,
                       "Security handshake mismatch: BirdoVPN and the server didn't agree on the "
                       + "quantum-protected key, so BirdoVPN didn't connect. Update BirdoVPN to the "
                       + "latest version. If that doesn't help, contact support.")
        for downgrade in ["turn off", "Quantum Protection", "Settings"] {
            XCTAssertFalse(PQFailure.keyMismatchCopy.contains(downgrade), downgrade)
        }
    }

    /// Every PQ failure is counted under the same code it shows.
    func testEveryFailureIsCountedUnderItsOwnCode() {
        for failure in PQFailure.allCases {
            XCTAssertEqual(DialFailure(failure).rawValue, failure.code)
        }
    }

    // MARK: - MR-2597: key confirmation

    /// The tag the server sends: canonical Base64 of 32 bytes.
    private let tagBytes = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })

    /// A post-quantum answer as the API delivers it, through the real decoder.
    private func config(tagJSON: String?, presharedKey: String? = nil) throws -> VPNConnectionConfig {
        var json = #"{"endpoint": "203.0.113.7:51820", "serverPublicKey": "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=", "#
            + #""assignedIp": "10.100.0.2", "quantumEnabled": true, "#
            + #""rosenpassPublicKey": "\#(bytes(ctLen).base64EncodedString())", "#
            + #""rosenpassEndpoint": "\#(bytes(32).base64EncodedString())""#
        if let presharedKey { json += #", "presharedKey": "\#(presharedKey)""# }
        if let tagJSON { json += #", "pqKeyConfirmTag": \#(tagJSON)"# }
        json += "}"
        return try JSONDecoder().decode(VPNConnectionConfig.self, from: Data(json.utf8))
    }

    /// The server's own tag reaches the native derivation, which compares it
    /// before the PSK exists.
    func testAWellFormedTagIsHandedToTheDerivation() throws {
        let ct = bytes(ctLen)
        let nonce = bytes(32)
        XCTAssertEqual(try plan(ciphertext: ct.base64EncodedString(), nonce: nonce,
                                confirmTag: .text(tagBytes.base64EncodedString())),
                       .derive(ciphertext: ct, nonce: nonce, confirmTag: tagBytes))
    }

    /// Review L2 of Desktop #476: absent or JSON `null` is no tag (an older
    /// server, derived without the check, as before); any value that is not a
    /// string is a mismatch. Neither fails the decode of the whole config.
    func testANullTagIsNoTagAndANonStringIsAMismatchNotAFailedDecode() throws {
        XCTAssertEqual(try config(tagJSON: nil).pqKeyConfirmTag, .absent)
        XCTAssertEqual(try config(tagJSON: "null").pqKeyConfirmTag, .absent)
        let tag = tagBytes.base64EncodedString()
        XCTAssertEqual(try config(tagJSON: "\"\(tag)\"").pqKeyConfirmTag, .text(tag))
        for value in ["42", "true", "{}", "[]", #"{"tag": "x"}"#] {
            let decoded = try config(tagJSON: value)
            XCTAssertEqual(decoded.pqKeyConfirmTag, .notAString, value)
            XCTAssertEqual(BirdoPQKeyConfirmTag.decode(decoded.pqKeyConfirmTag), .notATag, value)
        }
    }

    /// THE row: a tag that is not one is a HARD refusal, `.keyMismatch`, never
    /// the classical PSK sitting in the same answer and never the no-tag path.
    /// (A well-formed tag for another key is refused by the native compare:
    /// birdo-pq-ios `a_tag_that_does_not_match_derives_no_psk`.)
    func testATagThatCannotBeATagIsAMismatchEvenWithAClassicalPSKOnOffer() throws {
        let answer = try config(tagJSON: "42", presharedKey: "wg-preshared-key-789")
        XCTAssertEqual(answer.presharedKey, "wg-preshared-key-789")
        assertFails(.keyMismatch) {
            try PQDecapsulationPlan.make(quantumEnabled: answer.quantumEnabled ?? false,
                                         ciphertextBase64: answer.rosenpassPublicKey,
                                         nonce: BirdoPQNonce.decode(answer.rosenpassEndpoint),
                                         confirmTag: answer.pqKeyConfirmTag,
                                         ciphertextLength: ctLen,
                                         hasKeypair: true)
        }
    }

    /// The tag is read as Desktop reads it: canonical, padded standard Base64
    /// of exactly 32 bytes (44 characters). Anything else is a mismatch.
    func testTheTagDecoderTakesExactlyWhatDesktopTakes() {
        let canonical = tagBytes.base64EncodedString()
        XCTAssertEqual(canonical.count, 44)
        XCTAssertEqual(BirdoPQKeyConfirmTag.decode(.text(canonical)), .tag(tagBytes))
        XCTAssertEqual(BirdoPQKeyConfirmTag.decode(.absent), .absent)
        XCTAssertEqual(BirdoPQKeyConfirmTag.decode(.notAString), .notATag)

        let urlSafe = Data(repeating: 0xfb, count: 32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let refused: [(String, String)] = [
            ("unpadded (43 characters)", String(canonical.dropLast())),
            ("non-zero padding bits", PQBase64Fixtures.spareBitsSet(canonical)),
            ("URL-safe alphabet", urlSafe),
            ("a trailing newline", canonical + "\n"),
            ("31 bytes", bytes(31).base64EncodedString()),
            ("33 bytes", bytes(33).base64EncodedString()),
            ("64 bytes", bytes(64).base64EncodedString()),
            ("hex", tagBytes.map { String(format: "%02x", $0) }.joined()),
            ("empty", ""),
        ]
        for (what, text) in refused {
            XCTAssertEqual(BirdoPQKeyConfirmTag.decode(.text(text)), .notATag, what)
            assertFails(.keyMismatch) {
                try plan(ciphertext: bytes(ctLen).base64EncodedString(), nonce: bytes(32),
                         confirmTag: .text(text))
            }
        }
        XCTAssertNotEqual(PQBase64Fixtures.spareBitsSet(canonical), canonical)
    }

    /// The tag is checked last, as Desktop reads it after the nonce: an answer
    /// with no pair from this connect reports that first.
    func testTheTagIsTheLastCheck() {
        assertFails(.keypairUnavailable) {
            try plan(ciphertext: bytes(ctLen).base64EncodedString(), nonce: bytes(32),
                     hasKeypair: false, confirmTag: .notAString)
        }
        assertFails(.nonceInvalid) {
            try plan(ciphertext: bytes(ctLen).base64EncodedString(), nonce: nil, confirmTag: .notAString)
        }
    }

    /// The tag never prints, as the rest of the config's key material.
    func testTheTagFieldNeverPrintsItsText() {
        let field = PQKeyConfirmTagField.text("pq-confirm-tag-000")
        var dumped = ""
        dump(field, to: &dumped)
        for printed in [String(describing: field), "\(field)", String(reflecting: field), dumped] {
            XCTAssertFalse(printed.contains("pq-confirm-tag-000"))
        }
    }

    // MARK: - MR-2682 (review of #686, I3): both defaults fail closed

    private enum TagKey: String, CodingKey {
        case pqKeyConfirmTag
    }

    /// A keyed container that holds the key (or not) and cannot read it:
    /// every read throws, `decodeNil` included.
    private struct UnreadableContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
        struct Unreadable: Error {}
        let present: Bool

        var codingPath: [CodingKey] { [] }
        var allKeys: [Key] { [] }
        func contains(_ key: Key) -> Bool { present }
        func decodeNil(forKey key: Key) throws -> Bool { throw Unreadable() }
        func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { throw Unreadable() }
        func decode(_ type: String.Type, forKey key: Key) throws -> String { throw Unreadable() }
        func decode(_ type: Double.Type, forKey key: Key) throws -> Double { throw Unreadable() }
        func decode(_ type: Float.Type, forKey key: Key) throws -> Float { throw Unreadable() }
        func decode(_ type: Int.Type, forKey key: Key) throws -> Int { throw Unreadable() }
        func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { throw Unreadable() }
        func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { throw Unreadable() }
        func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { throw Unreadable() }
        func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { throw Unreadable() }
        func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { throw Unreadable() }
        func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { throw Unreadable() }
        func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { throw Unreadable() }
        func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { throw Unreadable() }
        func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { throw Unreadable() }
        func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { throw Unreadable() }
        func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type,
                                                   forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
            throw Unreadable()
        }
        func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer { throw Unreadable() }
        func superDecoder() throws -> Decoder { throw Unreadable() }
        func superDecoder(forKey key: Key) throws -> Decoder { throw Unreadable() }
    }

    /// A tag the decoder holds but cannot even null-check (`decodeNil`
    /// throws) took the no-tag path (`.absent`), which derives without the
    /// check. JSONDecoder does not throw there, but the field's own rule is
    /// "never fails", and it failed toward no tag. Now it is `.notAString`: a
    /// mismatch, the hard refusal. A key that is not there is still no tag.
    func testATagTheDecoderCannotReadIsAMismatchNotNoTag() {
        let unreadable = PQKeyConfirmTagField(in: KeyedDecodingContainer(UnreadableContainer<TagKey>(present: true)),
                                              forKey: .pqKeyConfirmTag)
        XCTAssertEqual(unreadable, .notAString, "a tag that could not be read took the no-tag path")
        XCTAssertEqual(BirdoPQKeyConfirmTag.decode(unreadable), .notATag)
        assertFails(.keyMismatch) {
            try plan(ciphertext: bytes(ctLen).base64EncodedString(), nonce: bytes(32), confirmTag: unreadable)
        }
        let missing = PQKeyConfirmTagField(in: KeyedDecodingContainer(UnreadableContainer<TagKey>(present: false)),
                                           forKey: .pqKeyConfirmTag)
        XCTAssertEqual(missing, .absent)
    }

    /// Only nil (no tag: an older server) reaches `birdo_pq_derive_psk` as
    /// (NULL, 0), the unchecked derivation. A tag of any other length than
    /// `BIRDO_PQ_CONFIRM_TAG_LEN`, an empty one included (its bytes can have
    /// no address, which reads as NULL), is a mismatch before the native call.
    func testOnlyNoTagReachesTheNativeDerivationAsNoTag() throws {
        XCTAssertNil(try BirdoPQKeyConfirmTag.forDerivation(nil))
        XCTAssertEqual(try BirdoPQKeyConfirmTag.forDerivation(tagBytes), tagBytes)
        let wrong: [(String, Data)] = [("empty", Data()), ("1 byte", bytes(1)), ("31 bytes", bytes(31)),
                                       ("33 bytes", bytes(33)), ("64 bytes", bytes(64))]
        for (what, tag) in wrong {
            XCTAssertThrowsError(try BirdoPQKeyConfirmTag.forDerivation(tag), what) { error in
                XCTAssertEqual(error as? PQFailure, .keyMismatch, what)
            }
        }
        XCTAssertEqual(BirdoPQKeyConfirmTag.bytes, 32, "BIRDO_PQ_CONFIRM_TAG_LEN (birdo_pq_ios.h)")
    }

    /// Where it is wired (BirdoPQManager imports BirdoPQNative and cannot be
    /// compiled into this bundle): the manager hands the native call only a
    /// checked tag, and `withTagBytes` never turns a tag into (NULL, count).
    func testTheManagerHandsTheNativeCallOnlyACheckedTag() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("iosApp/Services/BirdoPQManager.swift")
        let manager = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
        guard let checked = manager.range(of: "checkedTag = try BirdoPQKeyConfirmTag.forDerivation(confirmTag)"),
              let handed = manager.range(of: "Self.withTagBytes(checkedTag)") else {
            return XCTFail("the native derivation is handed a tag that was not checked")
        }
        XCTAssertLessThan(checked.lowerBound, handed.lowerBound)
        // #697 review N2: its refusal is logged as the plan's are.
        XCTAssertTrue(manager[checked.upperBound..<handed.lowerBound].prefix(260)
                        .contains("debugLog(\"BirdoPQ: bilateral PQ aborted (%@)\""),
                      "a tag refused before the native call leaves no trace in DEBUG builds")
        XCTAssertFalse(manager.contains("Self.withTagBytes(confirmTag)"))
        guard let start = manager.range(of: "private static func withTagBytes<R>("),
              let end = manager.range(of: "\n    }\n", range: start.upperBound..<manager.endIndex) else {
            return XCTFail("withTagBytes not found")
        }
        let helper = manager[start.lowerBound..<end.upperBound]
        XCTAssertTrue(helper.contains("precondition(tag.count == Int(BIRDO_PQ_CONFIRM_TAG_LEN)"))
        XCTAssertFalse(helper.contains("$0.baseAddress?"), "a tag whose bytes have no address is passed as NULL again")
    }

    // MARK: - MR-2674 (prep): the no-tag count

    /// The floor (refuse a post-quantum answer with no key-confirmation tag)
    /// is HELD until a live /connect is seen returning the tag and a 14-day
    /// soak shows no `pq_key_mismatch`. Until then an answer with no tag,
    /// absent or JSON `null`, is derived without the check exactly as before,
    /// and is counted once, under Android's code for it.
    func testAnAnswerWithNoTagIsDerivedAsBeforeAndCountedOnce() throws {
        for tagJSON in [nil, "null"] {
            let answer = try config(tagJSON: tagJSON)
            let planned = try PQDecapsulationPlan.make(quantumEnabled: answer.quantumEnabled ?? false,
                                                       ciphertextBase64: answer.rosenpassPublicKey,
                                                       nonce: BirdoPQNonce.decode(answer.rosenpassEndpoint),
                                                       confirmTag: answer.pqKeyConfirmTag,
                                                       ciphertextLength: ctLen,
                                                       hasKeypair: true)
            XCTAssertEqual(planned, .derive(ciphertext: bytes(ctLen), nonce: bytes(32), confirmTag: nil),
                           tagJSON ?? "absent")
            XCTAssertEqual(DialFailure(plan: planned), .pqKeyConfirmMissing, tagJSON ?? "absent")
        }
        XCTAssertEqual(DialFailure.pqKeyConfirmMissing.rawValue, "pq_key_confirm_missing")
    }

    /// Only an answer that is derived with no tag is counted: not one with
    /// its tag, and not a classical session.
    func testATaggedAnswerOrAClassicalSessionIsNotCounted() throws {
        let tagged = try plan(ciphertext: bytes(ctLen).base64EncodedString(), nonce: bytes(32),
                              confirmTag: .text(tagBytes.base64EncodedString()))
        XCTAssertNil(DialFailure(plan: tagged))
        XCTAssertNil(DialFailure(plan: try plan(quantumEnabled: false, ciphertext: nil, nonce: nil)))
    }

    /// A tag that cannot be one is still the hard mismatch, counted as
    /// `pq_key_mismatch` as before, never as a missing tag.
    func testAMismatchIsStillCountedAsAMismatchNotAsMissing() {
        XCTAssertThrowsError(try plan(ciphertext: bytes(ctLen).base64EncodedString(), nonce: bytes(32),
                                      confirmTag: .notAString)) { error in
            XCTAssertEqual(error as? PQFailure, .keyMismatch)
            if let failure = error as? PQFailure {
                XCTAssertEqual(DialFailure(failure), .pqKeyMismatch)
            }
        }
    }
}
