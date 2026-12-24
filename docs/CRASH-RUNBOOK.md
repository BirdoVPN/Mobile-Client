# Crashes of the Android app

The app sends no crash or error reports of its own. Two sources are left:

- **Play Console, Android vitals.** Android itself reports crashes to Google for
  users who share usage data with Google. It names the version, the device
  models and, for a native crash, the library and the signal. The bundle carries
  the mapping file, so names are readable there.
- **A device in hand.** A debug build logs each failure on the VPN path with a
  fixed code (`FaultReporter`, tag `BirdoFault`). A release build logs nothing.
  For a stack trace from a release APK, `retrace` reads the `mapping.txt` that the
  release job keeps as an artifact.

## A native crash in `librosenpass_jni.so`

The one incident this project has had of this class: every build from 1.3.25
to 1.4.25 died with `SIGILL` in `keccakx2_squeezeblocks` on any arm64 device
whose cores lack FEAT_SHA3 (Snapdragon 6xx/7xx/888, Helio G8x/G9x — most of the
mid-range), because `pqcrypto-mlkem`'s default `neon` feature compiled a
PQClean AArch64 path with 64 SHA3-extension opcodes and no runtime CPU check.
Fixed in #353 (android-v1.4.27 and 1.4.28 shipped PQClean's portable CLEAN C).
From 1.4.29 the KEM is RustCrypto `ml-kem` (the `android-v1.4.29` tag is the
swap commit; 1.4.30 is the first of those builds that starts), built with
`--cfg keccak_backend="soft"`, so the shipped library still disassembles to
zero optional-extension opcodes — but for a different reason. `pq.impl` in a debug
build's log names which of the two a build has.

If a `SIGILL` (or "illegal instruction", or a Play crash cluster in
`librosenpass_jni.so`) shows up:

1. **Which version?** Play's `versionCode`
   (`vMajor*10000 + vMinor*100 + vPatch`, so 10425 = 1.4.25).
   **< 1.4.27** → it is the known crash; the fix is the update. Do not
   re-investigate the binary — set the `/updates/android` floor and move on.
   **≥ 1.4.27** → something new got in. Continue.
2. **Which feature?** Play names the device models of a cluster, and the model
   gives the chip. A chip without FEAT_SHA3 with a SHA3 opcode at the faulting
   PC is the 1.4.25 shape; a chip without `atomics` (an ARMv8.0 core such as
   Kryo 260) points at an LSE atomic; `asimddp`, `fphp` and `sha512` likewise.
   With such a device in hand, a debug build logs one `CpuFeatures` line after
   the library has loaded: `abi=... hwcap=0x... features=... pq.impl=...`.
   `pq.impl` must read `mlkem1024-rustcrypto` on 1.4.29+ and `mlkem1024-clean`
   on 1.4.27–1.4.28; anything else means the build did not go through the
   feature guard.
3. **Which opcode?** Take the arm64 `librosenpass_jni.so` out of the release
   APK (`unzip app-release.apk 'lib/*'`) and run the gate on it:
   `scripts/check_no_sha3_ext.sh <dir-with-abi-subdirs>`. It names the
   instruction class, mnemonic, function and address. The gate ran green on
   that exact artifact in CI, so a hit here means the gate's rule table has a
   gap — extend `arm64_classify` in the script, add a fixture under
   `scripts/testdata/isa-gate/`, and make `scripts/tests/check_no_sha3_ext_test.sh`
   prove it bites.
4. **How did it get in?** `scripts/check_pq_features.sh` shows the
   resolved `ml-kem` version, features and Keccak backend cfg;
   `git log -- native/` and
   `native/rosenpass-jni/Cargo.lock` show the crate bump. The decision record
   in `native/rosenpass-jni/Cargo.toml` says what is and is not allowed to
   change.

Negative control when reading Play: the same query for versionCode
10425 still shows the SIGILL cluster. If it does not, the query is wrong, not
the fleet.

## Post-quantum fault codes in reports of 1.4.41 and earlier

Versions up to 1.4.41 could send crash and error reports to Sentry, for users who
had switched them on. Later versions send none, and the codes below exist only
in the log of a debug build. Read this before you trust a Sentry chart or saved
search that splits on the `birdo.fault` tag across those versions. #686 (MR-2597, the key-confirm
tag) changed what two existing codes mean and added new ones. #692 (MR-2674
prep) added one more. Both merged after android-v1.4.40, so 1.4.40 and earlier
report the old meanings, and every later build reports the new ones (MR-2675).

**Changed meaning** (path `quantum`; the nonce is the per-connect value
birdo-web mints, 32 bytes):

| Code | 1.4.40 and earlier | Builds with #686 |
|---|---|---|
| `pq_nonce_out_of_bounds` | the nonce decoded to 0 bytes or to more than 64 bytes | the nonce text is not 44 characters long (the canonical Base64 of 32 bytes). Checked before decoding, so the text is never decoded. |
| `pq_nonce_malformed` | the nonce was not Base64 at all | the nonce is 44 characters but not the canonical Base64 of exactly 32 bytes |

So the two counts move between each other across the upgrade:
- a nonce that is not Base64 and not 44 characters long was `pq_nonce_malformed` and is now `pq_nonce_out_of_bounds`;
- a Base64 nonce of 1 to 64 bytes other than 32 passed this check in 1.4.40, and is now `pq_nonce_out_of_bounds`.

A step in either count at the version boundary is not, by itself, a server
change. Split the chart by `release` before reading a trend across it.
`pq_nonce_missing` is unchanged.

**New codes** (no earlier build sends them; all on path `quantum`):

| Code | Since | Meaning |
|---|---|---|
| `pq_key_mismatch` | #686 | the server's key-confirmation tag does not match this client's key. No PSK was derived and the connect is aborted. It is never a reason to fall back to the classical PSK. |
| `pq_key_confirm_not_a_tag` | #686 | `pqKeyConfirmTag` is present but is not the canonical Base64 of a 32-byte tag. Treated as a mismatch. |
| `connect_refused_pq_key_mismatch` | #686 | the service's refusal for either of the two above, one per refused connect. The state is terminal, so nothing re-dials it. |
| `pq_key_confirm_missing` | #692 | a post-quantum answer with no tag (absent or `null`). NOT a failure today: the PSK is derived without the check, as before. It was counted for the soak that comes before the key-confirm floor (MR-2674, held); Android versions without reports can no longer count it. |

Two places also name the mismatch outside `birdo.fault`, and neither is a
dashboard:
- The connect line reads `manager state=Error(PQ_KEY_MISMATCH)` (`VpnManager.publishError`, the new `FailureKind.PQ_KEY_MISMATCH`). Earlier builds have no such kind.
- The in-app alert deduplicates on the kind's name (`VpnNotificationManager`, `AlertModel.key`), on the device only.

**Other platforms use the same name for a mismatch.** Desktop-Client's IPC
error code is `pq_key_mismatch`. iOS has no Sentry. Its on-device failure
counts (`iosApp/iosApp/Services/FailureCounts.swift`, `DialFailure`) keep
`pq_key_mismatch` under its own key, mapped one for one from
`PQFailure.keyMismatch` and pinned by `FailureCountsTests`. iOS does not split
the nonce the way Android does: every nonce refusal is `pq_nonce_invalid`.
So an iOS count is not a twin of either Android nonce code.
