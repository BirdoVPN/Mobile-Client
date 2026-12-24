// The client half of birdo_pq_wiping.rs (MR-3353), for the two crates that ship
// in an app. `include!`d after it and after birdo_pq_acvp_client.rs.

// The derivation the app runs on every connect, on NIST's decapsulation
// vectors: with the server's tag, without one, and with a wrong one, where it
// stops before there is a PSK. No heap copy of the shared secret survives.
#[test]
fn wiping_client_role_gives_back_no_shared_secret() {
    for t in acvp_group("decapsulation") {
        let dk = t.bytes("dk", ACVP_DK_LEN);
        let ct = t.bytes("c", ACVP_CT_LEN);
        let key = t.bytes("k", ACVP_B32_LEN);
        let tag = acvp_expected_tag(&key, ACVP_NONCE);
        let mut other = tag;
        other[0] ^= 1;
        for (sent, derives, what) in [
            (Some(tag.as_slice()), true, "with the server's tag"),
            (None, true, "without a tag"),
            (Some(other.as_slice()), false, "with a wrong tag"),
        ] {
            let (psk, blocks) = wiping_given_back(|| acvp_psk(&dk, &ct, ACVP_NONCE, sent));
            assert_eq!(
                psk.is_some(),
                derives,
                "decapsulation tcId {}: {what}",
                t.id()
            );
            wiping_assert_wiped(&blocks, &key, what);
        }
    }
}
