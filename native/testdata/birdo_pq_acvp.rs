// NIST ACVP vectors for ML-KEM-1024 (FIPS 203), run by every native BirdoPQ
// crate in this repo (MR-1432, PQ-CRYPTO-REVIEW-RFP section 2.10: "no NIST
// ACVP / FIPS 203 vector runs against the pinned libraries").
//
// `kat_vs_noble` shows that a crate and the production server agree on ONE
// vector. It cannot show that both are right: two libraries that share a
// mistake agree on it. These are NIST's own vectors, the ones a FIPS 140-3
// module is validated with. Desktop-Client runs the same ones against its
// ml-kem (src-tauri/src/vpn/birdo_pq_acvp.rs), and birdo-web runs the
// encapsulation half against noble (backend/src/vpn/birdo-pq.acvp.spec.ts).
//
// `include!`d by the `acvp` test module of native/rosenpass-jni,
// native/birdo-pq-ios and native/birdo-pq-server, so all three run the SAME
// vectors, each through its own code. The two client crates also include
// birdo_pq_acvp_client.rs. The including module defines:
//
//   ACVP_JSON                  include_str! of native/testdata/acvp-ml-kem-1024.json
//   acvp_keygen(seed)          (ek, expanded dk) of ML-KEM.KeyGen_internal(d, z), seed = d || z
//   acvp_encaps(ek, m)         Some((c, K)) of ML-KEM.Encaps_internal(ek, m); None if ek is refused
//   acvp_decaps(dk, c)         Some(K) of ML-KEM.Decaps_internal(dk, c) through the crate's key
//                              loading; None if dk is refused
//   acvp_server_encaps(ek)     the crate's own server-role encapsulation: Some((c, nonce, PSK)),
//                              or None if it refuses ek (its FIPS 203 7.2 check)
//   acvp_dk_accepted(dk)       whether the crate's own stored-key check takes dk (FIPS 203 7.3)
//
// | group                     | tests                         | through                                   |
// |---------------------------|-------------------------------|-------------------------------------------|
// | keyGen AFT                | 25                            | acvp_keygen; NIST's keys pass both checks |
// | encapsulation AFT         | 25                            | acvp_encaps                               |
// | decapsulation VAL         | 10 (5 valid, 5 modified c)    | acvp_decaps: implicit rejection gives     |
// |                           |                               | NIST's K-bar, never an error              |
// | encapsulationKeyCheck VAL | 10 (5 valid, 5 invalid)       | acvp_server_encaps                        |
// | decapsulationKeyCheck VAL | 10 (5 valid, 5 invalid)       | acvp_dk_accepted                          |
//
// And the crate's server-role encapsulation against each of NIST's 25 key
// pairs: NIST's dk must decapsulate what it sends, to the PSK it derived.
//
// The fixture is a byte copy of Desktop-Client's
// src-tauri/src/vpn/fixtures/acvp-ml-kem-1024.json: the ML-KEM-1024 groups of
// NIST ACVP-Server's internalProjection.json files at ACVP_COMMIT, cut by
// Desktop-Client's scripts/extract-acvp-ml-kem-1024.py. Its sha256 (of its LF
// bytes), every group's size and every valid/invalid split are pinned here,
// so an edited or emptied fixture fails instead of passing with nothing run.
// The parser is dependency-free on purpose: these crates have no JSON parser,
// and the pin fixes the fixture's format. Copy the fixture again from
// Desktop-Client to move it; never edit it by hand. The keys in it are NIST's
// published test keys, not anyone's.

// The ACVP-Server commit the fixture was cut from (tag v1.1.0.44).
const ACVP_COMMIT: &str = "c719d09ba78c58c8a2083f0967c23fafb2e088bc";
// sha256 of the fixture's LF bytes: CRs are dropped first, so a CRLF checkout
// hashes as the blob git stores. The same pin as Desktop-Client's ACVP_SHA256.
const ACVP_SHA256: &str = "3aa6401e63eb2f56023fe7ddb0f3e865b3259274f21e01841d957fb7570769a0";
// FIPS 203 ML-KEM-1024 sizes.
const ACVP_EK_LEN: usize = 1568;
const ACVP_DK_LEN: usize = 3168;
const ACVP_CT_LEN: usize = 1568;
// d, z, m and K.
const ACVP_B32_LEN: usize = 32;

// One test of the fixture: its group's function and the fields of its line.
struct AcvpTest {
    function: String,
    fields: Vec<(String, String)>,
}

impl AcvpTest {
    fn field(&self, key: &str) -> Option<&str> {
        self.fields
            .iter()
            .find(|(name, _)| name == key)
            .map(|(_, value)| value.as_str())
    }

    fn id(&self) -> &str {
        self.field("tcId").unwrap_or("?")
    }

    fn text(&self, key: &str) -> &str {
        self.field(key)
            .unwrap_or_else(|| panic!("ACVP tcId {}: no {key}", self.id()))
    }

    fn bytes(&self, key: &str, len: usize) -> Vec<u8> {
        let bytes = acvp_unhex(self.text(key))
            .unwrap_or_else(|| panic!("ACVP tcId {}: {key} is not hex", self.id()));
        assert_eq!(
            bytes.len(),
            len,
            "ACVP tcId {}: {key} is not {len} bytes",
            self.id()
        );
        bytes
    }

    fn passed(&self) -> bool {
        match self.text("testPassed") {
            "true" => true,
            "false" => false,
            other => panic!("ACVP tcId {}: testPassed is {other}", self.id()),
        }
    }
}

// Hex as NIST publishes it to bytes; None for anything that is not hex.
fn acvp_unhex(text: &str) -> Option<Vec<u8>> {
    if !text.len().is_multiple_of(2) || !text.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    (0..text.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&text[i..i + 2], 16).ok())
        .collect()
}

// The `"key": value` pairs of one line of the fixture, in order. A string is
// taken up to the next quote (the pinned fixture has no escapes), any other
// value up to the next comma or brace.
fn acvp_fields(line: &str) -> Vec<(String, String)> {
    let mut fields = Vec::new();
    let mut rest = line;
    while let Some(open) = rest.find('"') {
        let after_open = &rest[open + 1..];
        let Some(close) = after_open.find("\": ") else {
            break;
        };
        let key = &after_open[..close];
        let value = &after_open[close + 3..];
        let (text, remainder) = if let Some(quoted) = value.strip_prefix('"') {
            let end = quoted
                .find('"')
                .expect("a closed string in the ACVP fixture");
            (&quoted[..end], &quoted[end + 1..])
        } else {
            let end = value.find([',', '}']).unwrap_or(value.len());
            (&value[..end], &value[end..])
        };
        fields.push((key.to_owned(), text.to_owned()));
        rest = remainder;
    }
    fields
}

// The fixture's groups, in order: each group's function and its tests.
fn acvp_groups() -> Vec<(String, Vec<AcvpTest>)> {
    let mut groups: Vec<(String, Vec<AcvpTest>)> = Vec::new();
    for line in ACVP_JSON.lines() {
        let line = line.trim();
        if line.starts_with("{\"mode\": ") {
            let function = acvp_fields(line)
                .into_iter()
                .find(|(name, _)| name == "function")
                .map(|(_, value)| value)
                .expect("every ACVP group names its function");
            groups.push((function, Vec::new()));
        } else if line.starts_with("{\"tcId\": ") {
            let (function, tests) = groups.last_mut().expect("an ACVP test before its group");
            tests.push(AcvpTest {
                function: function.clone(),
                fields: acvp_fields(line),
            });
        }
    }
    groups
}

// The tests of the one group for `function`.
fn acvp_group(function: &str) -> Vec<AcvpTest> {
    let mut found: Vec<Vec<AcvpTest>> = acvp_groups()
        .into_iter()
        .filter(|(name, _)| name == function)
        .map(|(_, tests)| tests)
        .collect();
    assert_eq!(found.len(), 1, "one ML-KEM-1024 {function} group");
    let tests = found.remove(0);
    assert!(
        tests.iter().all(|t| t.function == function),
        "{function}: a test of another group"
    );
    tests
}

// The PSK a server derives from K: HKDF-SHA-256(IKM = K, salt
// "BirdoPQ-v1-PSK", info = nonce, L = 32). From the hkdf crate directly, not
// from a crate's production helper, so the production path is graded against
// an independent derivation.
fn acvp_expected_psk(key: &[u8], nonce: &[u8]) -> Vec<u8> {
    let mut psk = vec![0u8; 32];
    ::hkdf::Hkdf::<::sha2::Sha256>::new(Some(b"BirdoPQ-v1-PSK".as_slice()), key)
        .expand(nonce, &mut psk)
        .expect("32 bytes is a valid HKDF-SHA-256 length");
    psk
}

#[test]
fn acvp_fixture_is_the_pinned_one() {
    let lf: Vec<u8> = ACVP_JSON.bytes().filter(|b| *b != b'\r').collect();
    let digest = <::sha2::Sha256 as ::sha2::Digest>::digest(&lf);
    assert_eq!(
        acvp_unhex(ACVP_SHA256).as_deref(),
        Some(digest.as_slice()),
        "native/testdata/acvp-ml-kem-1024.json is not the pinned cut of NIST's vectors: \
         copy Desktop-Client's again, never edit it by hand"
    );
    assert!(
        ACVP_JSON.contains(ACVP_COMMIT),
        "the fixture names the ACVP-Server commit it was cut from"
    );
    let order: Vec<String> = acvp_groups().into_iter().map(|(name, _)| name).collect();
    assert_eq!(
        order,
        [
            "keyGen",
            "encapsulation",
            "decapsulation",
            "decapsulationKeyCheck",
            "encapsulationKeyCheck"
        ],
        "the fixture's groups"
    );
    for (function, count, valid) in [
        ("keyGen", 25, None),
        ("encapsulation", 25, None),
        ("decapsulation", 10, None),
        ("decapsulationKeyCheck", 10, Some(5)),
        ("encapsulationKeyCheck", 10, Some(5)),
    ] {
        let tests = acvp_group(function);
        assert_eq!(tests.len(), count, "{function}: test count");
        if let Some(valid) = valid {
            let passed = tests.iter().filter(|t| t.passed()).count();
            assert_eq!(passed, valid, "{function}: valid cases");
        }
    }
    let decapsulation = acvp_group("decapsulation");
    for reason in ["valid decapsulation", "modified ciphertext"] {
        let n = decapsulation
            .iter()
            .filter(|t| t.text("reason") == reason)
            .count();
        assert_eq!(n, 5, "decapsulation: {reason} cases");
    }
}

// ML-KEM.KeyGen_internal(d, z): the 64-byte seed is d || z, and the keys must
// be NIST's ek and expanded dk. NIST's keys then pass this crate's own key
// checks: its server-role encapsulation takes ek, and its stored-key check
// takes dk.
#[test]
fn acvp_key_generation() {
    for t in acvp_group("keyGen") {
        let mut seed = t.bytes("d", ACVP_B32_LEN);
        seed.extend_from_slice(&t.bytes("z", ACVP_B32_LEN));
        let (ek, dk) = acvp_keygen(&seed);
        let nist_public = t.bytes("ek", ACVP_EK_LEN);
        let nist_secret = t.bytes("dk", ACVP_DK_LEN);
        assert!(ek == nist_public, "keyGen tcId {}: ek", t.id());
        assert!(dk == nist_secret, "keyGen tcId {}: dk", t.id());
        assert!(
            acvp_server_encaps(&nist_public).is_some(),
            "keyGen tcId {}: NIST's ek is refused",
            t.id()
        );
        assert!(
            acvp_dk_accepted(&nist_secret),
            "keyGen tcId {}: NIST's dk is refused",
            t.id()
        );
    }
}

// ML-KEM.Encaps_internal(ek, m), what a server does with the client's key.
#[test]
fn acvp_encapsulation() {
    for t in acvp_group("encapsulation") {
        let m = t.bytes("m", ACVP_B32_LEN);
        let (ct, key) = acvp_encaps(&t.bytes("ek", ACVP_EK_LEN), &m)
            .unwrap_or_else(|| panic!("encapsulation tcId {}: ek refused", t.id()));
        assert!(
            ct == t.bytes("c", ACVP_CT_LEN),
            "encapsulation tcId {}: c",
            t.id()
        );
        assert!(
            key == t.bytes("k", ACVP_B32_LEN),
            "encapsulation tcId {}: K",
            t.id()
        );
    }
}

// ML-KEM.Decaps_internal(dk, c), the client's side of every connect. NIST's
// "modified ciphertext" cases expect the implicit-rejection key K-bar: no
// error, and not the encapsulated key.
#[test]
fn acvp_decapsulation() {
    for t in acvp_group("decapsulation") {
        let key = acvp_decaps(&t.bytes("dk", ACVP_DK_LEN), &t.bytes("c", ACVP_CT_LEN))
            .unwrap_or_else(|| panic!("decapsulation tcId {}: dk refused", t.id()));
        assert!(
            key == t.bytes("k", ACVP_B32_LEN),
            "decapsulation tcId {} ({}): K",
            t.id(),
            t.text("reason")
        );
    }
}

// FIPS 203 7.2 (modulus check), where a client's key reaches the server role.
#[test]
fn acvp_encapsulation_key_check() {
    for t in acvp_group("encapsulationKeyCheck") {
        let ek = t.bytes("ek", ACVP_EK_LEN);
        assert_eq!(
            acvp_server_encaps(&ek).is_some(),
            t.passed(),
            "encapsulationKeyCheck tcId {} ({}): taken is not testPassed",
            t.id(),
            t.text("reason")
        );
        assert_eq!(
            acvp_encaps(&ek, &[0u8; ACVP_B32_LEN]).is_some(),
            t.passed(),
            "encapsulationKeyCheck tcId {}: the library disagrees",
            t.id()
        );
    }
}

// FIPS 203 7.3 (the H(ek) embedded in an expanded dk), the check a stored key
// must pass before it is used, and the one that tells a damaged key apart.
#[test]
fn acvp_decapsulation_key_check() {
    for t in acvp_group("decapsulationKeyCheck") {
        let dk = t.bytes("dk", ACVP_DK_LEN);
        assert_eq!(
            acvp_dk_accepted(&dk),
            t.passed(),
            "decapsulationKeyCheck tcId {} ({}): taken is not testPassed",
            t.id(),
            t.text("reason")
        );
        assert_eq!(
            acvp_decaps(&dk, &[0u8; ACVP_CT_LEN]).is_some(),
            t.passed(),
            "decapsulationKeyCheck tcId {}: the loader disagrees",
            t.id()
        );
    }
}

// The crate's own server-role encapsulation against NIST's 25 key pairs: NIST's
// dk must decapsulate the ciphertext it sends to a K whose HKDF is the PSK it
// derived.
#[test]
fn acvp_server_encapsulation_opens_with_nist_dk() {
    for t in acvp_group("keyGen") {
        let (ct, nonce, psk) = acvp_server_encaps(&t.bytes("ek", ACVP_EK_LEN))
            .unwrap_or_else(|| panic!("keyGen tcId {}: NIST's ek is refused", t.id()));
        assert_eq!(ct.len(), ACVP_CT_LEN, "keyGen tcId {}: c", t.id());
        let key = acvp_decaps(&t.bytes("dk", ACVP_DK_LEN), &ct)
            .unwrap_or_else(|| panic!("keyGen tcId {}: NIST's dk is refused", t.id()));
        assert!(
            psk == acvp_expected_psk(&key, &nonce),
            "keyGen tcId {}: the server's PSK is not the HKDF of what NIST's dk decapsulates",
            t.id()
        );
    }
}
