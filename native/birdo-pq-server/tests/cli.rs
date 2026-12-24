//! MR-3353: the program as a shell starts it: its exit codes, and what it prints
//! where. The encapsulation itself is tested in src/main.rs.

use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use std::process::{Command, Output};

/// The server's test vector.
#[allow(dead_code)]
mod vectors {
    include!("../../testdata/birdo_pq_kat_vectors.rs");
}

fn run(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_birdo-pq-server"))
        .args(args)
        .output()
        .expect("the program starts")
}

#[test]
fn a_wrong_call_ends_with_2_and_the_usage() {
    let calls: [&[&str]; 3] = [&[], &["decap"], &["encap"]];
    for args in calls {
        let output = run(args);
        assert_eq!(output.status.code(), Some(2), "{args:?}");
        assert!(output.stdout.is_empty(), "{args:?}");
        assert!(output.stderr.starts_with(b"usage:"), "{args:?}");
    }
}

#[test]
fn a_key_that_is_refused_ends_with_1() {
    for key in ["", "not base64!", "AAAA"] {
        let output = run(&["encap", key]);
        assert_eq!(output.status.code(), Some(1), "{key}");
        assert!(output.stdout.is_empty(), "{key}");
        assert!(output.stderr.starts_with(b"error: "), "{key}");
    }
}

#[test]
fn a_right_call_ends_with_0() {
    let version = run(&["version"]);
    assert_eq!(version.status.code(), Some(0));
    assert!(version.stdout.starts_with(b"birdo-pq-server "));

    let key = B64.encode(hex::decode(vectors::NOBLE_EK_HEX).expect("fixture hex"));
    let encap = run(&["encap", &key]);
    assert_eq!(encap.status.code(), Some(0));
    assert!(encap.stdout.starts_with(b"{\"ciphertext_b64\":\""));
    assert!(encap.stdout.ends_with(b"\"}\n"));
    assert!(encap.stderr.is_empty());
}
