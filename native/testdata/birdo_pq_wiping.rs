// Is the shared secret of a post-quantum connect wiped? (MR-3353) `include!`d
// after birdo_pq_acvp.rs by the `acvp` test module of native/rosenpass-jni,
// native/birdo-pq-ios and native/birdo-pq-server; it uses that file's helpers.
// The including module also defines:
//
//   WIPING_SOURCE          include_str! of the crate's own production file
//   WIPING_SHARED_SECRET   (function, text) for each place that gets a shared secret `ss`
//   WIPING_PRK             each function that extracts an HKDF PRK
//   WIPING_CANNOT_FAIL     the text of each `?` that may stand before a wipe,
//                          because its error cannot happen
//
// Two checks, because no single one can do it:
//
// 1. The heap, at run time. Each production function makes one heap copy of
//    `ss`. A test allocator notes every small byte buffer at the moment it is
//    given back; none may still hold the secret. The secret is known, because
//    NIST's own secret key opens the ciphertext. This holds in any build,
//    release included. It says nothing about which statement did the wiping:
//    the copy is `Zeroizing` and also filled by hand, and either is enough.
// 2. The stack, in the source. `ss` itself and the PRK are plain arrays on the
//    stack, with no Drop. Rust has no defined way to read a stack slot after
//    its function has returned, so no test can see them; what can be checked is
//    that the wipe is written before every way out of the function: each
//    `return`, each `?` and the end. A panic is not one of them, because the
//    programs that ship abort on it. That the write then reaches memory is the
//    `zeroize` crate's promise.
//
// Neither sees a copy that the compiler keeps in a register or a spill slot,
// or what the libraries do inside.

const WIPING_SLOT: usize = 64;
const WIPING_SLOTS: usize = 128;

// The small byte buffers given back on one thread while `on`, padded with zeros.
struct WipingBlocks {
    on: bool,
    count: usize,
    bytes: [[u8; WIPING_SLOT]; WIPING_SLOTS],
}

impl WipingBlocks {
    fn note(&mut self, block: &[u8]) {
        if !self.on {
            return;
        }
        if let Some(slot) = self.bytes.get_mut(self.count) {
            *slot = [0; WIPING_SLOT];
            slot[..block.len()].copy_from_slice(block);
        }
        self.count += 1;
    }
}

thread_local! {
    static WIPING_BLOCKS: std::cell::RefCell<WipingBlocks> = const {
        std::cell::RefCell::new(WipingBlocks {
            on: false,
            count: 0,
            bytes: [[0; WIPING_SLOT]; WIPING_SLOTS],
        })
    };
}

// The system allocator, except that new memory is zeroed (so a block can be
// read whole) and byte buffers of 32 to 64 bytes are noted when given back.
struct WipingAllocator;

unsafe impl std::alloc::GlobalAlloc for WipingAllocator {
    unsafe fn alloc(&self, layout: std::alloc::Layout) -> *mut u8 {
        // SAFETY: the caller's layout, passed on.
        unsafe { std::alloc::System.alloc_zeroed(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: std::alloc::Layout) {
        if layout.align() == 1 && (ACVP_B32_LEN..=WIPING_SLOT).contains(&layout.size()) {
            // SAFETY: the block is still allocated, `size` bytes long, and was
            // zeroed when it was handed out.
            let block = unsafe { std::slice::from_raw_parts(ptr, layout.size()) };
            // On a thread that is ending there is no log, and nothing to note.
            let _ = WIPING_BLOCKS.try_with(|blocks| {
                if let Ok(mut blocks) = blocks.try_borrow_mut() {
                    blocks.note(block);
                }
            });
        }
        // SAFETY: `ptr` came from `System` with this layout.
        unsafe { std::alloc::System.dealloc(ptr, layout) }
    }
}

#[global_allocator]
static WIPING_ALLOCATOR: WipingAllocator = WipingAllocator;

// `run`, and the buffers it gave back on this thread, as they were then.
fn wiping_given_back<T>(run: impl FnOnce() -> T) -> (T, Vec<[u8; WIPING_SLOT]>) {
    WIPING_BLOCKS.with(|blocks| {
        let mut blocks = blocks.borrow_mut();
        blocks.count = 0;
        blocks.on = true;
    });
    let result = run();
    let given_back = WIPING_BLOCKS.with(|blocks| {
        let mut blocks = blocks.borrow_mut();
        blocks.on = false;
        assert!(blocks.count <= WIPING_SLOTS, "the log is too small");
        blocks.bytes[..blocks.count].to_vec()
    });
    (result, given_back)
}

fn wiping_holds(blocks: &[[u8; WIPING_SLOT]], secret: &[u8]) -> bool {
    blocks
        .iter()
        .any(|block| block.windows(secret.len()).any(|part| part == secret))
}

// None of `blocks` holds `secret`, and one was wiped: with none, the function
// would have made no heap copy and this check would be empty.
fn wiping_assert_wiped(blocks: &[[u8; WIPING_SLOT]], secret: &[u8], what: &str) {
    assert!(
        blocks.contains(&[0; WIPING_SLOT]),
        "{what}: no wiped buffer was given back, so nothing was checked"
    );
    assert!(
        !wiping_holds(blocks, secret),
        "{what}: a buffer was given back with the shared secret in it"
    );
}

// The log itself: it sees a secret that is not wiped, and not one that is.
#[test]
fn wiping_log_sees_only_what_is_not_wiped() {
    let secret = [0xa5u8; ACVP_B32_LEN];
    let ((), plain) = wiping_given_back(|| drop(std::hint::black_box(secret.to_vec())));
    assert!(wiping_holds(&plain, &secret), "an unwiped buffer is missed");
    let ((), wiped) = wiping_given_back(|| {
        drop(std::hint::black_box(::zeroize::Zeroizing::new(
            secret.to_vec(),
        )));
    });
    wiping_assert_wiped(&wiped, &secret, "a Zeroizing buffer");
}

// The crate's server role, on NIST's 25 public keys.
#[test]
fn wiping_server_role_gives_back_no_shared_secret() {
    for t in acvp_group("keyGen") {
        let ek = t.bytes("ek", ACVP_EK_LEN);
        let (sent, blocks) = wiping_given_back(|| acvp_server_encaps(&ek));
        let (ct, _, _) =
            sent.unwrap_or_else(|| panic!("keyGen tcId {}: NIST's ek is refused", t.id()));
        let key = acvp_decaps(&t.bytes("dk", ACVP_DK_LEN), &ct).expect("NIST's dk");
        wiping_assert_wiped(&blocks, &key, "the server role");
    }
}

// The production half of the source, without its comment lines.
fn wiping_production() -> String {
    let mut code = String::new();
    for line in WIPING_SOURCE
        .split("#[cfg(test)]")
        .next()
        .expect("production half")
        .lines()
        .filter(|line| !line.trim_start().starts_with("//"))
    {
        code.push_str(line);
        code.push('\n');
    }
    code
}

// Function `name` of `code`, from the text `start` to the function's end.
fn wiping_part<'a>(code: &'a str, name: &str, start: &str) -> &'a str {
    let at = code
        .find(name)
        .unwrap_or_else(|| panic!("{name} is gone: name the function that replaced it"));
    let body = &code[at..];
    let body = &body[..body.find("\n}\n").expect("the function ends")];
    let from = body
        .find(start)
        .unwrap_or_else(|| panic!("{name}: `{start}` is gone"));
    &body[from..]
}

// Every way out of each function that holds `ss` or a PRK wipes it first, and
// no such function is missing from the lists.
#[test]
fn wiping_is_written_on_every_way_out() {
    let mut code = wiping_production();
    for text in WIPING_CANNOT_FAIL {
        assert_eq!(code.matches(*text).count(), 1, "`{text}` is not there once");
        code = code.replace(*text, "");
    }
    assert_eq!(
        code.matches("mut ss = ").count() + code.matches("mut ss) = ").count(),
        WIPING_SHARED_SECRET.len(),
        "a place that gets a shared secret is not in WIPING_SHARED_SECRET"
    );
    assert_eq!(
        code.matches("::extract(").count(),
        WIPING_PRK.len(),
        "a place that extracts a PRK is not in WIPING_PRK"
    );
    let secrets = WIPING_SHARED_SECRET
        .iter()
        .map(|(name, start)| (*name, *start, "ss.zeroize();"));
    let prks = WIPING_PRK
        .iter()
        .map(|name| (*name, "(mut prk, ", "prk.as_mut_slice().zeroize();"));
    for (name, start, wipe) in secrets.chain(prks) {
        // Up to each `return`, and from the last one to the end. Where a `?`
        // stands in between, the wipe must stand before the first one.
        for (i, way) in wiping_part(&code, name, start).split("return ").enumerate() {
            let way = way
                .split('?')
                .next()
                .expect("the text before the first `?`");
            assert!(
                way.contains(wipe),
                "{name}: way out {} does not run `{wipe}`",
                i + 1
            );
        }
    }
}
