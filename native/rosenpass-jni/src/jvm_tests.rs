//! MR-3353: the functions the app calls, run on a stand-in for the Java VM.
//!
//! `cargo test` has no Java VM, so nothing ran the code in lib.rs that sits
//! between the app and handshake.rs. A `JNIEnv` is a pointer to a table of
//! functions. This file fills in those that lib.rs needs, over a list of objects
//! that it keeps itself. An entry that is not filled in is `None`: the jni crate
//! reports an error for it and calls nothing. While an exception is pending, JNI
//! allows few calls, and a real VM may end the app at any other. The stand-in
//! lets such a call through and notes it, and a test that does not expect it fails.
//!
//! What these tests show: each function hands over the right bytes, status or
//! exception, and looks at what it is given. What they do not show: how a real
//! Java VM behaves, or that the Kotlin declarations fit these signatures.

use crate::handshake::{self, CT_LEN, DK_LEN, EK_LEN, NONCE_LEN};
use crate::{
    hwcap_words, max_log_level, DERIVE_BAD_NONCE, DERIVE_FAILED, DERIVE_KEY_MISMATCH, DERIVE_OK,
    PQ_IMPL_NAME,
};
use crate::{
    Java_app_birdo_vpn_service_RosenpassNative_nativeCpuFeatures as native_cpu_features,
    Java_app_birdo_vpn_service_RosenpassNative_nativeDeriveSharedPsk as native_derive_shared_psk,
    Java_app_birdo_vpn_service_RosenpassNative_nativeEncapsulateForServer as native_encapsulate,
    Java_app_birdo_vpn_service_RosenpassNative_nativeGenerateKeypair as native_generate_keypair,
    Java_app_birdo_vpn_service_RosenpassNative_nativeImplName as native_impl_name,
    Java_app_birdo_vpn_service_RosenpassNative_nativePskLength as native_psk_length,
    Java_app_birdo_vpn_service_RosenpassNative_nativeStoredKeyUsable as native_stored_key_usable,
    Java_app_birdo_vpn_service_RosenpassNative_nativeVersion as native_version,
};
use jni::objects::{JByteArray, JClass};
use jni::sys::{
    self, jarray, jboolean, jbyte, jbyteArray, jclass, jint, jlong, jlongArray, jobject,
    jobjectArray, jsize, jstring, JNINativeInterface_,
};
use jni::JNIEnv;
use log::LevelFilter;
use std::cell::RefCell;
use std::ffi::{c_char, CStr};
use zeroize::Zeroizing;

/// The server's test vector: stored key, ciphertext, nonce and PSK.
#[allow(dead_code)]
mod vectors {
    include!("../../testdata/birdo_pq_kat_vectors.rs");
}

/// The server's tag for that vector, pinned in handshake.rs too.
const TAG_HEX: &str = "f7fb270c59761f41242c1bd5ea3d6dd04fa14e9d7b3f287202407962fdc5243d";

const OUT_OF_MEMORY: &str = "java/lang/OutOfMemoryError";
const OUT_OF_BOUNDS: &str = "java/lang/ArrayIndexOutOfBoundsException";
const RUNTIME_EXCEPTION: &str = "java/lang/RuntimeException";

// The stand-in.

enum Object {
    Class(String),
    Text(String),
    Bytes(Vec<jbyte>),
    Longs(Vec<jlong>),
    /// The class of the elements, and the elements.
    Objects(String, Vec<jobject>),
}

/// A call that fails: its name, which call of that name it is (counted from 1),
/// and whether it leaves an exception behind.
type Refusal = (&'static str, usize, bool);

#[derive(Default)]
struct Vm {
    objects: Vec<Object>,
    /// The pending exception: class and message.
    exception: Option<(String, String)>,
    refusals: Vec<Refusal>,
    calls: Vec<&'static str>,
    /// The calls made while an exception was pending, `ExceptionCheck` left out:
    /// of the functions here, JNI allows only that one then.
    late: Vec<&'static str>,
}

thread_local! {
    static VM: RefCell<Vm> = RefCell::default();
}

impl Vm {
    fn throw(&mut self, class: &str, message: &str) {
        self.exception = Some((class.to_owned(), message.to_owned()));
    }

    fn note(&mut self, call: &'static str) {
        self.calls.push(call);
        if self.exception.is_some() {
            self.late.push(call);
        }
    }

    fn refuses(&mut self, call: &'static str) -> bool {
        self.note(call);
        let nth = self.calls.iter().filter(|c| **c == call).count();
        let refusal = self
            .refusals
            .iter()
            .find(|r| r.0 == call && r.1 == nth)
            .copied();
        if let Some((_, _, true)) = refusal {
            self.throw(OUT_OF_MEMORY, call);
        }
        refusal.is_some()
    }

    /// A reference is the object's place in the list, counted from 1. Nothing
    /// ever reads through it as a pointer.
    fn add(&mut self, object: Object) -> jobject {
        self.objects.push(object);
        std::ptr::without_provenance_mut(self.objects.len())
    }

    fn object(&mut self, reference: jobject) -> Option<&mut Object> {
        self.objects.get_mut(reference.addr().checked_sub(1)?)
    }
}

fn create(call: &'static str, object: Object) -> jobject {
    VM.with_borrow_mut(|vm| {
        if vm.refuses(call) {
            std::ptr::null_mut()
        } else {
            vm.add(object)
        }
    })
}

/// `array[start..start + len]`, if the array has that many elements.
fn part<T>(array: &mut [T], start: jsize, len: jsize) -> Option<&mut [T]> {
    let start = usize::try_from(start).ok()?;
    let len = usize::try_from(len).ok()?;
    array.get_mut(start..start.checked_add(len)?)
}

fn zeros<T: Clone + Default>(len: jsize) -> Vec<T> {
    vec![T::default(); usize::try_from(len).unwrap_or_default()]
}

unsafe fn text_at(text: *const c_char) -> String {
    // SAFETY: the jni crate hands over a string that ends in a zero byte.
    unsafe { CStr::from_ptr(text) }
        .to_string_lossy()
        .into_owned()
}

unsafe extern "system" fn find_class(_: *mut sys::JNIEnv, name: *const c_char) -> jclass {
    // SAFETY: as `text_at` says.
    create("FindClass", Object::Class(unsafe { text_at(name) }))
}

unsafe extern "system" fn throw_new(
    _: *mut sys::JNIEnv,
    class: jclass,
    message: *const c_char,
) -> jint {
    // SAFETY: as `text_at` says.
    let message = unsafe { text_at(message) };
    VM.with_borrow_mut(|vm| {
        vm.note("ThrowNew");
        let Some(Object::Class(class)) = vm.object(class) else {
            return -1;
        };
        let class = class.clone();
        vm.throw(&class, &message);
        0
    })
}

unsafe extern "system" fn exception_check(_: *mut sys::JNIEnv) -> jboolean {
    VM.with_borrow(|vm| jboolean::from(vm.exception.is_some()))
}

unsafe extern "system" fn new_string_utf(_: *mut sys::JNIEnv, text: *const c_char) -> jstring {
    // SAFETY: as `text_at` says.
    create("NewStringUTF", Object::Text(unsafe { text_at(text) }))
}

unsafe extern "system" fn new_byte_array(_: *mut sys::JNIEnv, len: jsize) -> jbyteArray {
    create("NewByteArray", Object::Bytes(zeros(len)))
}

unsafe extern "system" fn new_long_array(_: *mut sys::JNIEnv, len: jsize) -> jlongArray {
    create("NewLongArray", Object::Longs(zeros(len)))
}

unsafe extern "system" fn new_object_array(
    _: *mut sys::JNIEnv,
    len: jsize,
    class: jclass,
    initial: jobject,
) -> jobjectArray {
    let class = VM.with_borrow_mut(|vm| match vm.object(class) {
        Some(Object::Class(class)) => class.clone(),
        _ => String::new(),
    });
    let elements = vec![initial; usize::try_from(len).unwrap_or_default()];
    create("NewObjectArray", Object::Objects(class, elements))
}

unsafe extern "system" fn set_object_array_element(
    _: *mut sys::JNIEnv,
    array: jobjectArray,
    index: jsize,
    value: jobject,
) {
    VM.with_borrow_mut(|vm| {
        if vm.refuses("SetObjectArrayElement") {
            return;
        }
        let place = match vm.object(array) {
            Some(Object::Objects(_, elements)) => part(elements, index, 1),
            _ => None,
        };
        match place {
            Some(place) => place[0] = value,
            None => vm.throw(OUT_OF_BOUNDS, "SetObjectArrayElement"),
        }
    });
}

unsafe extern "system" fn get_array_length(_: *mut sys::JNIEnv, array: jarray) -> jsize {
    VM.with_borrow_mut(|vm| {
        if vm.refuses("GetArrayLength") {
            return 0;
        }
        let len = match vm.object(array) {
            Some(Object::Bytes(bytes)) => bytes.len(),
            Some(Object::Longs(longs)) => longs.len(),
            Some(Object::Objects(_, elements)) => elements.len(),
            _ => 0,
        };
        jsize::try_from(len).unwrap_or_default()
    })
}

unsafe extern "system" fn get_byte_array_region(
    _: *mut sys::JNIEnv,
    array: jbyteArray,
    start: jsize,
    len: jsize,
    to: *mut jbyte,
) {
    VM.with_borrow_mut(|vm| {
        vm.note("GetByteArrayRegion");
        let from = match vm.object(array) {
            Some(Object::Bytes(bytes)) => part(bytes, start, len),
            _ => None,
        };
        match from {
            // SAFETY: `to` has room for `len` elements, that is JNI's rule.
            Some(from) => unsafe { to.copy_from_nonoverlapping(from.as_ptr(), from.len()) },
            None => vm.throw(OUT_OF_BOUNDS, "GetByteArrayRegion"),
        }
    });
}

unsafe extern "system" fn set_byte_array_region(
    _: *mut sys::JNIEnv,
    array: jbyteArray,
    start: jsize,
    len: jsize,
    from: *const jbyte,
) {
    VM.with_borrow_mut(|vm| {
        if vm.refuses("SetByteArrayRegion") {
            return;
        }
        let to = match vm.object(array) {
            Some(Object::Bytes(bytes)) => part(bytes, start, len),
            _ => None,
        };
        match to {
            // SAFETY: `from` holds `len` elements, that is JNI's rule.
            Some(to) => unsafe { from.copy_to_nonoverlapping(to.as_mut_ptr(), to.len()) },
            None => vm.throw(OUT_OF_BOUNDS, "SetByteArrayRegion"),
        }
    });
}

unsafe extern "system" fn set_long_array_region(
    _: *mut sys::JNIEnv,
    array: jlongArray,
    start: jsize,
    len: jsize,
    from: *const jlong,
) {
    VM.with_borrow_mut(|vm| {
        if vm.refuses("SetLongArrayRegion") {
            return;
        }
        let to = match vm.object(array) {
            Some(Object::Longs(longs)) => part(longs, start, len),
            _ => None,
        };
        match to {
            // SAFETY: `from` holds `len` elements, that is JNI's rule.
            Some(to) => unsafe { from.copy_to_nonoverlapping(to.as_mut_ptr(), to.len()) },
            None => vm.throw(OUT_OF_BOUNDS, "SetLongArrayRegion"),
        }
    });
}

/// Starts this test's Java VM anew: no objects, no exception, these refusals.
fn start(refusals: &[Refusal]) {
    VM.set(Vm {
        refusals: refusals.to_vec(),
        ..Vm::default()
    });
}

/// The stand-in as lib.rs gets it. The table is never freed: a test makes a few.
fn env() -> JNIEnv<'static> {
    let table = JNINativeInterface_ {
        FindClass: Some(find_class),
        ThrowNew: Some(throw_new),
        ExceptionCheck: Some(exception_check),
        NewStringUTF: Some(new_string_utf),
        NewByteArray: Some(new_byte_array),
        NewLongArray: Some(new_long_array),
        NewObjectArray: Some(new_object_array),
        SetObjectArrayElement: Some(set_object_array_element),
        GetArrayLength: Some(get_array_length),
        GetByteArrayRegion: Some(get_byte_array_region),
        SetByteArrayRegion: Some(set_byte_array_region),
        SetLongArrayRegion: Some(set_long_array_region),
        // SAFETY: all entries are an `Option` of a function or a raw pointer,
        // and all zeroes is `None` or null for them.
        ..unsafe { std::mem::zeroed() }
    };
    let table: sys::JNIEnv = Box::into_raw(Box::new(table));
    // SAFETY: a pointer to a table that lives until the process ends.
    unsafe { JNIEnv::from_raw(Box::into_raw(Box::new(table))) }.expect("not null")
}

fn bytes(data: &[u8]) -> JByteArray<'static> {
    let data = data.iter().map(|b| b.cast_signed()).collect();
    let reference = VM.with_borrow_mut(|vm| vm.add(Object::Bytes(data)));
    // SAFETY: a reference to a byte array of the stand-in.
    unsafe { JByteArray::from_raw(reference) }
}

/// `None` is Kotlin's null.
fn bytes_or_null(data: Option<&[u8]>) -> JByteArray<'static> {
    data.map_or_else(JByteArray::default, bytes)
}

fn bytes_of(array: jbyteArray) -> Vec<u8> {
    VM.with_borrow_mut(|vm| match vm.object(array) {
        Some(Object::Bytes(bytes)) => bytes.iter().map(|b| b.cast_unsigned()).collect(),
        _ => panic!("not a byte[]"),
    })
}

/// The two arrays in a `byte[2][]`.
fn pair_of(array: jobjectArray) -> [Vec<u8>; 2] {
    let elements = VM.with_borrow_mut(|vm| match vm.object(array) {
        Some(Object::Objects(class, elements)) => {
            assert_eq!(class, "[B");
            elements.clone()
        }
        _ => panic!("not a byte[][]"),
    });
    assert_eq!(elements.len(), 2);
    [bytes_of(elements[0]), bytes_of(elements[1])]
}

fn text_of(string: jstring) -> Option<String> {
    VM.with_borrow_mut(|vm| match vm.object(string) {
        Some(Object::Text(text)) => Some(text.clone()),
        _ => None,
    })
}

/// The calls that JNI does not allow because an exception was pending, for a test
/// that expects some.
fn late_calls() -> Vec<&'static str> {
    VM.with_borrow_mut(|vm| std::mem::take(&mut vm.late))
}

/// The pending exception, which is then no longer pending.
#[track_caller]
fn exception() -> Option<(String, String)> {
    let late = late_calls();
    assert!(late.is_empty(), "while an exception was pending: {late:?}");
    VM.with_borrow_mut(|vm| vm.exception.take())
}

#[track_caller]
fn assert_threw(class: &str, message: &str) {
    let (got, text) = exception().expect("an exception is pending");
    assert_eq!(got, class);
    assert!(text.starts_with(message), "{text}");
}

fn unhex(s: &str) -> Vec<u8> {
    hex::decode(s).expect("fixture hex")
}

// The tests.

#[test]
fn the_version_names_the_build_and_the_logger_keeps_its_level() {
    let build = if cfg!(debug_assertions) {
        "debug"
    } else {
        "release"
    };
    start(&[]);
    let version = native_version(env(), JClass::default());
    assert_eq!(
        text_of(version.as_raw()),
        Some(format!(
            "rosenpass-jni {} (BirdoPQ v1, ML-KEM-1024, {}, {build})",
            env!("CARGO_PKG_VERSION"),
            std::env::consts::ARCH,
        ))
    );
    assert_eq!(exception(), None);

    // The first call sets up the logger: Info in a debug build, else nothing.
    let level = if cfg!(debug_assertions) {
        LevelFilter::Info
    } else {
        LevelFilter::Off
    };
    assert_eq!(max_log_level(), level);
    assert_eq!(log::max_level(), level);
}

#[test]
fn a_string_the_vm_cannot_make_is_empty_or_null() {
    start(&[("NewStringUTF", 1, false)]);
    let version = native_version(env(), JClass::default());
    assert_eq!(text_of(version.as_raw()).as_deref(), Some(""));

    start(&[("NewStringUTF", 1, false), ("NewStringUTF", 2, false)]);
    assert!(native_version(env(), JClass::default()).as_raw().is_null());

    // An exception of the VM is pending, and lib.rs asks for the empty string all
    // the same (MR-3374).
    start(&[("NewStringUTF", 1, true)]);
    assert!(native_version(env(), JClass::default()).as_raw().is_null());
    assert_eq!(late_calls(), ["NewStringUTF"]);
    assert_threw(OUT_OF_MEMORY, "NewStringUTF");

    start(&[]);
    let name = native_impl_name(env(), JClass::default());
    assert_eq!(text_of(name.as_raw()).as_deref(), Some(PQ_IMPL_NAME));

    start(&[("NewStringUTF", 1, true)]);
    let name = native_impl_name(env(), JClass::default());
    assert!(name.as_raw().is_null());
    assert_threw(OUT_OF_MEMORY, "NewStringUTF");
}

#[test]
fn the_cpu_features_are_the_kernels_two_words() {
    start(&[]);
    let words = native_cpu_features(env(), JClass::default());
    let words = VM.with_borrow_mut(|vm| match vm.object(words) {
        Some(Object::Longs(longs)) => longs.clone(),
        _ => panic!("not a long[]"),
    });
    let (hwcap, hwcap2) = hwcap_words();
    assert_eq!(words, [hwcap.cast_signed(), hwcap2.cast_signed()]);
    assert_eq!(exception(), None);

    for call in ["NewLongArray", "SetLongArrayRegion"] {
        start(&[(call, 1, true)]);
        assert!(native_cpu_features(env(), JClass::default()).is_null());
        assert_threw(OUT_OF_MEMORY, call);
    }
}

#[test]
fn a_generated_pair_arrives_whole_and_works() {
    start(&[]);
    let pair = native_generate_keypair(env(), JClass::default());
    assert_eq!(exception(), None);
    let [public_key, secret_key] = pair_of(pair);
    assert_eq!((public_key.len(), secret_key.len()), (EK_LEN, DK_LEN));

    let nonce = [0x5au8; NONCE_LEN];
    let (ct, server_psk) = handshake::encapsulate(&public_key, &nonce).expect("encapsulate");
    let psk = handshake::derive_psk(&Zeroizing::new(secret_key), &ct, &nonce, None).expect("psk");
    assert_eq!(psk.as_slice(), server_psk.as_slice());
}

/// Never half a pair: if one of the objects cannot be made, the answer is null.
/// In the second list the VM has left an exception of its own, and the app gets
/// that one, not a text of ours. `throw_runtime` looks up its own class all the
/// same (MR-3374).
#[test]
fn a_pair_that_cannot_be_handed_over_is_null_with_an_exception() {
    for (nth, message) in [(1, "alloc pk bytes failed"), (2, "alloc sk bytes failed")] {
        start(&[("NewByteArray", nth, false)]);
        assert!(native_generate_keypair(env(), JClass::default()).is_null());
        assert_threw(RUNTIME_EXCEPTION, message);
    }
    for (call, nth) in [
        ("FindClass", 1),
        ("NewObjectArray", 1),
        ("NewByteArray", 1),
        ("NewByteArray", 2),
        ("SetObjectArrayElement", 1),
        ("SetObjectArrayElement", 2),
    ] {
        start(&[(call, nth, true)]);
        assert!(native_generate_keypair(env(), JClass::default()).is_null());
        assert_eq!(late_calls(), ["FindClass"], "{call} {nth}");
        assert_threw(OUT_OF_MEMORY, call);
    }
}

/// What the array for the PSK holds before the call.
const UNTOUCHED: u8 = 0xa5;

/// Calls `nativeDeriveSharedPsk` with the secret key, the ciphertext, the nonce
/// and the tag, and an array of `out_len` bytes for the PSK. Returns the status
/// and what that array then holds.
fn derive(given: [Option<&[u8]>; 4], out_len: Option<usize>) -> (jint, Vec<u8>) {
    let [secret_key, ct, nonce, tag] = given.map(bytes_or_null);
    let out = out_len.map(|len| vec![UNTOUCHED; len]);
    let out = bytes_or_null(out.as_deref());
    let array = out.as_raw();
    let class = JClass::default();
    let status = native_derive_shared_psk(env(), class, secret_key, ct, nonce, tag, out);
    let held = if array.is_null() {
        Vec::new()
    } else {
        bytes_of(array)
    };
    (status, held)
}

#[test]
fn the_psk_is_written_with_the_right_tag_and_without_one() {
    let (dk, ct) = (unhex(vectors::NOBLE_DK_HEX), unhex(vectors::NOBLE_CT_HEX));
    let (nonce, tag) = (unhex(vectors::NOBLE_NONCE_HEX), unhex(TAG_HEX));
    let psk = unhex(vectors::NOBLE_PSK_HEX);
    for tag in [Some(&tag[..]), None] {
        start(&[]);
        let given = [Some(&dk[..]), Some(&ct[..]), Some(&nonce[..]), tag];
        assert_eq!(derive(given, Some(32)), (DERIVE_OK, psk.clone()));
        assert_eq!(exception(), None);
    }
}

#[test]
fn a_refused_derivation_has_its_status_and_writes_nothing() {
    let (dk, ct) = (unhex(vectors::NOBLE_DK_HEX), unhex(vectors::NOBLE_CT_HEX));
    let (nonce, tag) = (unhex(vectors::NOBLE_NONCE_HEX), unhex(TAG_HEX));
    let mut other_tag = tag.clone();
    other_tag[31] ^= 1;
    let right = [
        Some(&dk[..]),
        Some(&ct[..]),
        Some(&nonce[..]),
        Some(&tag[..]),
    ];

    // One thing at a time is not right: which of the four, and what is there.
    for (place, given, status) in [
        (0, None, DERIVE_FAILED),
        (0, Some(&dk[1..]), DERIVE_FAILED),
        (1, None, DERIVE_FAILED),
        (1, Some(&ct[1..]), DERIVE_FAILED),
        (2, None, DERIVE_FAILED),
        (2, Some(&nonce[1..]), DERIVE_BAD_NONCE),
        (3, Some(&other_tag[..]), DERIVE_KEY_MISMATCH),
        (3, Some(&tag[1..]), DERIVE_KEY_MISMATCH),
        (3, Some(&b""[..]), DERIVE_KEY_MISMATCH),
    ] {
        let mut wrong = right;
        wrong[place] = given;
        start(&[]);
        let expected = (status, vec![UNTOUCHED; 32]);
        assert_eq!(derive(wrong, Some(32)), expected, "place {place}");
        assert_eq!(exception(), None);
    }

    // The array for the PSK is not 32 bytes long, or is null.
    for out_len in [Some(0), Some(31), Some(33), None] {
        start(&[]);
        let untouched = vec![UNTOUCHED; out_len.unwrap_or_default()];
        assert_eq!(derive(right, out_len), (DERIVE_FAILED, untouched));
        assert_eq!(exception(), None);
    }

    // A tag that is there and cannot be read is not "no tag". Its length is the
    // fourth one that is asked for.
    for refusal in [("GetArrayLength", 4, true), ("SetByteArrayRegion", 1, true)] {
        start(&[refusal]);
        let expected = (DERIVE_FAILED, vec![UNTOUCHED; 32]);
        assert_eq!(derive(right, Some(32)), expected, "{}", refusal.0);
        assert_threw(OUT_OF_MEMORY, refusal.0);
    }
}

fn encapsulate(public_key: Option<&[u8]>, nonce: Option<&[u8]>) -> jobjectArray {
    let (public_key, nonce) = (bytes_or_null(public_key), bytes_or_null(nonce));
    native_encapsulate(env(), JClass::default(), public_key, nonce)
}

#[test]
fn the_server_role_hands_over_ciphertext_and_psk() {
    let ek = unhex(vectors::NOBLE_EK_HEX);
    let dk = Zeroizing::new(unhex(vectors::NOBLE_DK_HEX));
    let nonce = unhex(vectors::NOBLE_NONCE_HEX);
    start(&[]);
    let pair = encapsulate(Some(&ek), Some(&nonce));
    assert_eq!(exception(), None);
    let [ct, server_psk] = pair_of(pair);
    assert_eq!(ct.len(), CT_LEN);
    let psk = handshake::derive_psk(&dk, &ct, &nonce, None).expect("the client's PSK");
    assert_eq!(psk.as_slice(), server_psk);
}

#[test]
fn the_server_role_refuses_with_an_exception() {
    let ek = unhex(vectors::NOBLE_EK_HEX);
    let nonce = [0x5au8; NONCE_LEN];
    for (public_key, nonce, message) in [
        (None, Some(&nonce[..]), "read client_public_key"),
        (Some(&ek[..]), None, "read server_nonce"),
        (Some(&ek[1..]), Some(&nonce[..]), "encapsulate: "),
    ] {
        start(&[]);
        assert!(encapsulate(public_key, nonce).is_null());
        assert_threw(RUNTIME_EXCEPTION, message);
    }
    // After an array that the VM could not make, it goes on to the next (MR-3374).
    let after_ct = ["NewByteArray", "SetObjectArrayElement"];
    let cases: [(&str, usize, &[&str]); 6] = [
        ("FindClass", 1, &[]),
        ("NewObjectArray", 1, &[]),
        ("NewByteArray", 1, &after_ct),
        ("NewByteArray", 2, &after_ct[1..]),
        ("SetObjectArrayElement", 1, &[]),
        ("SetObjectArrayElement", 2, &[]),
    ];
    for (call, nth, late) in cases {
        start(&[(call, nth, true)]);
        assert!(encapsulate(Some(&ek), Some(&nonce)).is_null());
        assert_eq!(late_calls(), late, "{call} {nth}");
        assert_threw(OUT_OF_MEMORY, call);
    }
}

#[test]
fn a_stored_key_is_usable_only_if_it_is_whole() {
    let dk = unhex(vectors::NOBLE_DK_HEX);
    let mut damaged = dk.clone();
    damaged[DK_LEN - 64] ^= 1;
    for (key, usable) in [
        (Some(&dk[..]), true),
        (Some(&damaged[..]), false),
        (Some(&dk[1..]), false),
        (None, false),
    ] {
        start(&[]);
        let key = bytes_or_null(key);
        let answer = native_stored_key_usable(env(), JClass::default(), key);
        assert_eq!(answer, jboolean::from(usable));
        assert_eq!(exception(), None);
    }
}

#[test]
fn the_psk_length_is_32() {
    assert_eq!(native_psk_length(env(), JClass::default()), 32);
}
