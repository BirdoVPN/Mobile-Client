// The client half of the NIST ACVP ML-KEM-1024 tests (MR-1432), for the two
// crates that ship in an app: native/rosenpass-jni (Android) and
// native/birdo-pq-ios (iOS). `include!`d next to birdo_pq_acvp.rs, whose
// helpers it uses. The including module also defines:
//
//   ACVP_NONCE                   a 32-byte per-connect nonce (NIST's vectors carry none)
//   acvp_psk(dk, c, nonce, tag)  the crate's own BirdoPQ v1 client derivation, as the app
//                                calls it: Some(PSK), or None if it refuses (a key it cannot
//                                load, or a key-confirmation tag that does not match)
//
// NIST's decapsulation vectors then run through the whole connect-time path:
// load the stored key (FIPS 203 7.3), decapsulate, check the server's tag in
// constant time, derive the PSK. A PSK equal to the HKDF of NIST's K shows
// that the path decapsulated to NIST's K, for valid and for modified
// ciphertexts alike.

// The server's key-confirmation tag for K: HKDF-SHA-256(IKM = K, salt
// "BirdoPQ-v1-PSK", info = "BirdoPQ-v1-KeyConfirm" || nonce, L = 32), from the
// hkdf crate directly, not from the crate's production helper.
fn acvp_expected_tag(key: &[u8], nonce: &[u8]) -> [u8; 32] {
    let mut tag = [0u8; 32];
    ::hkdf::Hkdf::<::sha2::Sha256>::new(Some(b"BirdoPQ-v1-PSK".as_slice()), key)
        .expand_multi_info(&[b"BirdoPQ-v1-KeyConfirm".as_slice(), nonce], &mut tag)
        .expect("32 bytes is a valid HKDF-SHA-256 length");
    tag
}

// Each of NIST's decapsulation vectors through the client derivation: with the
// server's tag for NIST's K, without a tag (an older server), and with a tag
// for another key, which must derive nothing.
#[test]
fn acvp_client_derives_the_psk_of_nist_k() {
    for t in acvp_group("decapsulation") {
        let dk = t.bytes("dk", ACVP_DK_LEN);
        let ct = t.bytes("c", ACVP_CT_LEN);
        let key = t.bytes("k", ACVP_B32_LEN);
        let psk = acvp_expected_psk(&key, ACVP_NONCE);
        let tag = acvp_expected_tag(&key, ACVP_NONCE);
        assert!(
            acvp_psk(&dk, &ct, ACVP_NONCE, Some(tag.as_slice())).as_deref() == Some(psk.as_slice()),
            "decapsulation tcId {} ({}): with the server's tag",
            t.id(),
            t.text("reason")
        );
        assert!(
            acvp_psk(&dk, &ct, ACVP_NONCE, None).as_deref() == Some(psk.as_slice()),
            "decapsulation tcId {} ({}): without a tag",
            t.id(),
            t.text("reason")
        );
        let mut other = tag;
        other[0] ^= 1;
        assert!(
            acvp_psk(&dk, &ct, ACVP_NONCE, Some(other.as_slice())).is_none(),
            "decapsulation tcId {}: a tag for another key derived a PSK",
            t.id()
        );
    }
}

// A stored key that NIST's 7.3 check refuses derives nothing. One it takes
// derives the PSK of what it decapsulates.
#[test]
fn acvp_client_refuses_what_nist_refuses() {
    let ct = [0u8; ACVP_CT_LEN];
    for t in acvp_group("decapsulationKeyCheck") {
        let dk = t.bytes("dk", ACVP_DK_LEN);
        let derived = acvp_psk(&dk, &ct, ACVP_NONCE, None);
        assert_eq!(
            derived.is_some(),
            t.passed(),
            "decapsulationKeyCheck tcId {} ({}): derived is not testPassed",
            t.id(),
            t.text("reason")
        );
        if let Some(psk) = derived {
            let key = acvp_decaps(&dk, &ct).expect("a key the derivation took");
            assert!(
                psk == acvp_expected_psk(&key, ACVP_NONCE),
                "decapsulationKeyCheck tcId {}: PSK",
                t.id()
            );
        }
    }
}

// The crate's own server role and its own client role on NIST's 25 key pairs:
// what the one sends, the other opens to the same PSK, with and without the
// server's tag.
#[test]
fn acvp_client_opens_its_server_role_on_nist_keys() {
    for t in acvp_group("keyGen") {
        let dk = t.bytes("dk", ACVP_DK_LEN);
        let (ct, nonce, psk) = acvp_server_encaps(&t.bytes("ek", ACVP_EK_LEN))
            .unwrap_or_else(|| panic!("keyGen tcId {}: NIST's ek is refused", t.id()));
        assert!(
            acvp_psk(&dk, &ct, &nonce, None).as_deref() == Some(psk.as_slice()),
            "keyGen tcId {}: without a tag",
            t.id()
        );
        let key = acvp_decaps(&dk, &ct).expect("NIST's dk");
        let tag = acvp_expected_tag(&key, &nonce);
        assert!(
            acvp_psk(&dk, &ct, &nonce, Some(tag.as_slice())).as_deref() == Some(psk.as_slice()),
            "keyGen tcId {}: with the server's tag",
            t.id()
        );
    }
}
