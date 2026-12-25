# Rebuilding Birdo VPN Mobile (Android, iOS, macOS App Store)

This page tells a third party how to rebuild the Mobile client from a release tag
and compare the result with what we ship. Every pin is copied from a file in this
repository, named next to it; the files win if this page drifts. No secret is needed.

To check a download against our published checksums and Sigstore bundles, see
[`docs/VERIFICATION.md`](docs/VERIFICATION.md). This page is the other direction.

## What "reproducible" means here, honestly

We do **not** claim bit-for-bit reproducible release artefacts today. What you can do:

- Rebuild with the same toolchains and locked dependencies CI uses (pinned below).
- Compare the **unsigned payloads** (Android: everything except the signature block;
  iOS/macOS: the unsigned build products). Each Android release publishes their
  SHA-256 in `UNSIGNED-SHA256SUMS.txt`, next to `BUILDINFO.txt` (the runner image and
  toolchain); see [Expected outputs](#expected-outputs).
- Rebuild the native engines (`librosenpass_jni.so` and `libxray.so`) and compare them bit
  for bit with the published lines:
  [Rebuild the native engines and compare](#rebuild-the-native-engines-and-compare).
- Check the native engines against the hashes in the repository.

The reasons a byte-for-byte match is not expected are in
[Known non-determinism](#known-non-determinism). The Android native-library
hashes are compiled into the app and checked by CI (see
[Where CI already records hashes](#where-ci-already-records-hashes)).

## Pinned inputs

| Input | Pin | Source of truth |
|---|---|---|
| Rust | `1.96.0`, components `rustfmt` + `clippy`; Android targets `aarch64-linux-android`, `armv7-linux-androideabi`, `x86_64-linux-android`, `i686-linux-android` | `rust-toolchain.toml` |
| Rust crates | exactly each crate's `Cargo.lock`, built `--locked` | `native/rosenpass-jni/Cargo.lock`, `native/birdo-pq-ios/Cargo.lock`, `native/birdo-pq-server/Cargo.lock` |
| cargo-ndk | `4.1.2`, binary SHA-256 `dc148bebbfcd7d5355e9858530d5a69c20ce69cf3268c54b9f63c60cb4c9a966` | `.github/actions/install-cargo-ndk/action.yml` |
| JDK | 17, Temurin | `JAVA_VERSION` / `JAVA_DISTRIBUTION` in `.github/workflows/android.yml`; `JavaVersion.VERSION_17` in `app/build.gradle.kts` |
| Gradle | 9.9.3, distribution SHA-256 `4f2135b741f272acc88c168a52202a0a63fceee0cd61ee753da79694cd2b1e4b` | `gradle/wrapper/gradle-wrapper.properties` (use `./gradlew`, never a system Gradle) |
| Android Gradle Plugin | 9.4.1 (`com.android.application`, `com.android.library`); `com.android.kotlin.multiplatform.library` 9.5.3 | `build.gradle.kts` |
| Kotlin | 2.4.10 (multiplatform, compose, serialization plugins); KSP 2.3.14; Hilt 2.60.1; baselineprofile 1.5.0 | `build.gradle.kts` |
| Gradle dependencies | locked, `LockMode.STRICT`, `lockAllConfigurations()` | `app/gradle.lockfile`, `dependencyLocking {}` in `app/build.gradle.kts` |
| Gradle dependency bytes | SHA-256 of every artifact, POM and Gradle module file that Gradle resolves for the CI and release tasks, checked strictly by those builds; the exceptions are listed under "Where CI already records hashes" below | `gradle/verification-metadata.xml`, written by `.github/workflows/gradle-verification-metadata.yml` |
| SDK levels | `compileSdk 37` (minor 0), `targetSdk 36`, `minSdk 29` | `app/build.gradle.kts` |
| ABIs | `arm64-v8a`, `armeabi-v7a`, `x86_64`, `x86` | `abiFilters` in `app/build.gradle.kts` |
| Android NDK | `27.3.13750724` (MR-1793): CI installs exactly this revision with `sdkmanager`, and Gradle's `ndkVersion` reads the same file | `native/ndk-version.txt`, `.github/actions/setup-android-ndk/action.yml` |
| Android SDK build-tools | `36.0.0` (`buildToolsVersion`). This is AGP's default for the AGP in use; it is pinned so that an AGP bump cannot change it silently | `app/build.gradle.kts` |
| Build environment | `SOURCE_DATE_EPOCH` is the committer time of the built commit (`git log -1 --format=%ct HEAD`). The release build and Android CI's R8 job set it. `native/build.sh` remaps the paths rustc embeds: the checkout → `/birdo`, `CARGO_HOME` → `/cargo` (`--remap-path-prefix`). These are passed as cargo `--config` so that the per-target flags in `.cargo/config.toml` still apply. The Go engines already build with `-trimpath -buildid=` | `.github/workflows/android.yml`, `.github/workflows/android-ci.yml`, `native/build.sh`, `scripts/provision_xray_engines.sh` |
| Go (Android Xray engines) | `go1.25.14` (official source SHA-256 `9e83f44f5fc297378861b4e16cc6aa114be8add7993fb3ceb2c512380aa4d582`) | `go-version` in `.github/actions/android-native-libs/action.yml`; `XRAY_GO_VERSION*` in `scripts/provision_xray_engines.sh` |
| Xray-core (Android) | `v26.2.6`, commit `12ee51e4bb1d02ece4ef4b7114efa2bcdc130995`, tree `d64b24307450e1cbfadf8c7a2d0e7f840c83b5c6`; arm64-v8a zip SHA-256 `952ccbb2275eace52e644a349358de293278eefc32b139d795b067edcb6a2f07`, x86_64 zip SHA-256 `f11f5bb71ebb2fe4127670404fbd0c21d93f62e453870fda65ad6effe7a6131e`; the two 32-bit ABIs are built from the pinned commit | `scripts/provision_xray_engines.sh` |
| Go (iOS/macOS WireGuard) | `1.27.2` | `iosApp/.go-version` |
| Xcode | `26.6` (iOS 26 SDK required) | `.github/actions/apple-toolchain/action.yml` |
| XcodeGen | `2.46.0`, SHA-256 `4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806` | `.github/actions/apple-toolchain/action.yml` |
| Apple deployment target | iOS 17.0 (`IPHONEOS_DEPLOYMENT_TARGET` in `ios.yml`) | `.github/workflows/ios.yml`, `iosApp/project.yml` |
| wireguard-apple | vendored in-tree | `iosApp/Vendor/wireguard-apple` |
| Runners | Android: `ubuntu-24.04`; iOS and macOS: `macos-26` | `runs-on` in the workflows |
| Third-party GitHub Actions | each pinned by commit SHA (`scripts/check-action-pins.sh` enforces comments match) | `uses:` lines |

No container images are used by the Mobile build workflows, so there is no image
digest to pin. The runner image and the SDK platform package (`platforms;android-37.0`)
cannot be pinned to an exact build here. Every release records them, with the NDK and
build-tools revisions, in `BUILDINFO.txt` (see gaps).

The version number comes from `version.properties` (`major*10000 + minor*100 + patch`
is the Android `versionCode` and the iOS build number).

## Android

### Prerequisites

You need:

- Linux x86-64 (CI uses Ubuntu 24.04);
- JDK 17 (Temurin);
- the Android SDK with platform 37 and build-tools 36.0.0;
- the Android NDK 27.3.13750724
  (`sdkmanager --install "ndk;27.3.13750724" "build-tools;36.0.0"`);
- Python 3;
- Rust via rustup (inside the checkout, `rustup toolchain install` installs 1.96.0
  from `rust-toolchain.toml`);
- Go 1.25.14, for the Xray engines.

### Steps

```bash
git clone https://github.com/BirdoVPN/Mobile-Client.git && cd Mobile-Client
git checkout android-vX.Y.Z

# 1. Native payload, all four ABIs. Same steps as .github/actions/android-native-libs:
rustup toolchain install
cargo install --locked --version 4.1.2 cargo-ndk       # CI installs the checked upstream binary instead
export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/$(cat native/ndk-version.txt)"
export SOURCE_DATE_EPOCH="$(git log -1 --format=%ct HEAD)"   # as the release build sets it
ROSENPASS_ISA_GATE_REQUIRED=1 ./gradlew :app:buildRustLibs   # librosenpass_jni.so (runs native/build.sh release)
bash scripts/provision_xray_engines.sh                        # libxray.so (needs Go go1.25.14)

# 2. Pre-build assertions the release runs:
bash scripts/check_pq_features.sh && bash scripts/check_pq_docs.sh \
  && bash scripts/check_pq_rng_panics.sh && bash scripts/check_pq_ios_wiring.sh

# 3. The two artefacts.
./gradlew assembleRelease                      # APK  -> GitHub release, F-Droid repo
./gradlew bundleRelease -PplayBuild=true       # AAB  -> Google Play
```

Outputs: `app/build/outputs/apk/release/` and `app/build/outputs/bundle/release/`.
Without the `RELEASE_STORE_*` variables the `release` signing config stays empty, so
Gradle produces an **unsigned** release APK (`app-release-unsigned.apk`) and an
unsigned AAB, which is what you compare.

The two artefacts differ on purpose: `-PplayBuild=true` flips
`BuildConfig.IS_PLAY_BUILD`, so the AAB is a second, different R8 run (different
constant folding and reachability). The APK is never the AAB's bytes.

One APK serves three channels, built once by `android.yml`: the GitHub release, and the
self-hosted F-Droid repository, which `fdroid.yml` assembles from the **same release
APKs**. There is no separate F-Droid-server build, so there is no F-Droid recipe to
rebuild. Google Play receives the AAB and re-signs what it serves with the Play
App Signing key.

### Build inputs you cannot match

- In releases up to `android-v1.4.41`: the address of the crash reporter, which our CI
  read from a secret. For such a tag set `BIRDO_ALLOW_MISSING_SENTRY_DSN=1` and expect
  that string to differ. Later versions send no crash reports and need no such value.
- The release signing key (Azure Key Vault in CI, `docs/CODE_SIGNING.md`). Never needed
  to rebuild.

### Comparing with the shipped APK

1. Download the release APK, `SHA256SUMS.txt`, `UNSIGNED-SHA256SUMS.txt` and the
   `.sigstore` bundle (`docs/VERIFICATION.md`).
   - `SHA256SUMS.txt` hashes the **signed** files. It also lists
     `UNSIGNED-SHA256SUMS.txt`, so the bundle covers both.
   - `UNSIGNED-SHA256SUMS.txt` (label `android`) lists:
     - the APK with its signing block cut out;
     - every APK entry (`android/apk/<entry>`);
     - every AAB entry except the jarsigner files (`android/aab/<entry>`);
     - the `.so` files the native build wrote (`android/jniLibs/<abi>/<lib>`).

   List your build the same way and compare:

   ```bash
   python3 scripts/unsigned_payload_sums.py sums android mine.txt app/build/outputs/apk/release/app-release-unsigned.apk
   diff <(grep '  android/apk/' UNSIGNED-SHA256SUMS.txt) <(grep '  android/apk/' mine.txt)
   ```

   Expect `classes*.dex` to differ in releases up to `android-v1.4.41`, because R8 folded
   the crash reporter's address into them. For later releases nobody has compared them
   yet. Anything derived from the dex differs with it: the binary baseline profile under
   `assets/dexopt/` carries the dex checksums. Compare the `lib/*/*.so`, the other
   `assets/` and `resources.arsc` entries.
2. APKs are zip files plus a v2/v3 signature block. Compare content, not the
   signature: `apksigner verify --print-certs` on ours, then diff the two
   archives file by file, for example
   `diffoscope ours.apk yours.apk` (it ignores nothing, so expect the signing
   metadata entries `META-INF/*` to differ) or, with the signature stripped,
   `unzip -q` both and `diff -r`. The deterministic parts are `classes*.dex`,
   `lib/*/*.so`, `assets/` (including the committed baseline profile) and
   `resources.arsc`.
3. For the AAB, unpack both (`bundletool`, or `unzip`) and compare `base/` the same way.
   Google Play's re-signed, split APKs are not comparable to your build at all; compare
   the AAB.

### Rebuild the native engines and compare

`librosenpass_jni.so` and `libxray.so` hold no secret, so they are the Android bit-for-bit
targets. Their release lines are the eight `android/jniLibs/<abi>/...` lines in the release's
`UNSIGNED-SHA256SUMS.txt`. For a commit pushed to `main`, the same lines are in the
artifact `unsigned-sums-reference-android` of Android CI's R8 job. That artifact uses
the label `reference-android` and also lists AGP's stripped copies under `stripped/`.

Compare only against a release's files or an artifact from a push to `main`. The R8
job also runs on pull requests, but there it builds a temporary merge commit, made by
GitHub from the pull request's own code. That commit is never in the repository's
history, so its artifact is evidence of nothing a user installs. `BUILDINFO.txt`
names the run that wrote it in `ci_ref` (event and ref). Use a CI artifact only when
its `ci_ref` is `push refs/heads/main`.

```bash
git clone https://github.com/BirdoVPN/Mobile-Client.git && cd Mobile-Client
git checkout android-vX.Y.Z                         # or the commit CI built
rustup toolchain install                            # 1.96.0
cargo install --locked --version 4.1.2 cargo-ndk
sdkmanager --install "ndk;$(cat native/ndk-version.txt)"
export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/$(cat native/ndk-version.txt)"
export SOURCE_DATE_EPOCH="$(git log -1 --format=%ct HEAD)"
ROSENPASS_ISA_GATE_REQUIRED=1 bash native/build.sh release
bash scripts/provision_xray_engines.sh              # needs Go 1.25.14 on PATH
args=()
for so in app/src/main/jniLibs/*/*.so; do
  args+=("jniLibs/${so#app/src/main/jniLibs/}=$so")
done
python3 scripts/unsigned_payload_sums.py sums android mine.txt "${args[@]}"
grep '  android/jniLibs/' UNSIGNED-SHA256SUMS.txt | diff - mine.txt && echo MATCH
```

To compare against the CI artifact, use the label `reference-android` in the last two
commands and its `UNSIGNED-SHA256SUMS-reference-android.txt`. The checkout and
`CARGO_HOME` can be anywhere, because `native/build.sh` remaps both. Build on Linux
x86-64: `native/build.ps1` (Windows) does not remap paths.

### Where CI already records hashes

- `scripts/check_native_hashes.py` (run by `android.yml`): the `NATIVE_HASH_*`
  constants compiled into the app must equal the SHA-256 of the shipped `.so` files.
- `scripts/verify_android_release_apk.py`: ABI and engine set of the release APK.
- `scripts/provision_xray_engines.sh`: SHA-256 of the downloaded Xray zips; commit-SHA
  assertion for the Xray source.
- `scripts/xray_corresponding_source.py`: builds the Xray corresponding-source asset
  (every Go module, the Go toolchain source, the exact `go build` command per engine).
  The asset is in each release's `SHA256SUMS.txt`.
- `app/gradle.lockfile`: dependency versions only.
- `gradle/verification-metadata.xml` (MR-1794): the SHA-256 of every artifact, POM
  and Gradle module file Gradle resolves for the CI and release tasks. Gradle refuses
  one it does not list, in CI and on your machine. Each coordinate comes from exactly
  one repository (Google's Maven or Maven Central; `settings.gradle.kts` says why the
  Gradle Plugin Portal is not listed). `.github/workflows/gradle-verification-metadata.yml`
  writes it from fresh downloads on a cold cache (Linux with every CI and release
  task, then Windows for its own `aapt2`; no workflow
  builds the Android app on macOS, so a Gradle build on a Mac first adds those osx
  entries, see the workflow header). On a pull request it fails when the committed
  file differs from that fresh write, when a checksum changed for a version the base
  branch already lists, and when `<configuration>` changed at all. After a dependency
  change, take that run's `verification-metadata` artifact, review the diff (new
  entries only for the versions that changed) and commit it; or run
  `gh workflow run gradle-verification-metadata.yml --ref <branch>`. Locally,
  `./gradlew --write-verification-metadata sha256 help <the tasks you run>` adds
  what is missing. Never `--dependency-verification off`.

  Android CI's Lint Check (required) fails if the file is missing or if anything
  committed turns verification lenient or off: `org.gradle.dependency.verification`
  in a `.properties` file or a `-D`, `--dependency-verification`/`-F`,
  `disableDependencyVerification()`, or `--write-verification-metadata`/`-M` outside
  the writer workflow (`scripts/check_dependency_verification_on.py`, MR-2434; the one
  exception is `baseline-profile.yml`'s recording line, below). On a pull request both
  guards run as the BASE commit has them (MR-2437), so a change to a guard takes
  effect from the next pull request; the metadata workflow starts on every pull
  request and skips its jobs when nothing Gradle resolves changed.

  **Not covered** by the file:
  - `baseline-profile.yml`, which records on a Gradle Managed Device with
    `--dependency-verification lenient` (it reports a checksum it cannot find instead
    of failing) and a read-only Gradle cache. Its local equivalent,
    `scripts/generate-baseline-profile.sh`, runs Gradle with the default strict
    verification and is expected to stop on the managed-device and test-platform
    artifacts the file does not list; run its Gradle command with
    `--dependency-verification lenient` there too. Only the recorded profile text
    comes out of either, and a pull request reviews it.
  - sources and javadoc jars: trusted by rule (an IDE fetches them; no build ships
    them).
  - anything downloaded outside Gradle's dependency resolution: Android SDK and NDK
    packages (`sdkmanager`) and managed-device system images. Robolectric's
    `android-all-instrumented` jar is covered (MR-2490): it is the `robolectricAndroidAll`
    dependency in `app/build.gradle.kts`, and the unit tests run with Robolectric offline
    on the verified copy instead of letting it download one.

## iOS

CI: `.github/workflows/ios.yml`. The release workflow produces a signed TestFlight/App
Store IPA. Some GitHub releases also have an **unsigned `.ipa`** with `SHA256SUMS-ios.txt`
(Sigstore-signed). The unsigned build is what you can reproduce. Since 1.4.42 a release
has one only if the run that sent the app to Apple built it, from the same commit. That
commit is in the certificate inside the `.sigstore` file (Source Repository Digest).

Prerequisites: macOS with Xcode 26.6, XcodeGen 2.46.0 (SHA in the table), Go 1.27.2,
Rust 1.96.0 with the Apple targets (the script adds them).

```bash
git clone https://github.com/BirdoVPN/Mobile-Client.git && cd Mobile-Client
git checkout <commit>                # of the .ipa, see above; up to 1.4.41 the tag android-vX.Y.Z
rustup toolchain install
bash scripts/build-birdo-pq-xcframework.sh        # BirdoPQNative.xcframework (cargo --locked, 5 Apple targets)

# libwg-go.a for the device (Go 1.27.2):
WG_LIB_DIR="$PWD/iosApp/.build-wg/iphoneos"; mkdir -p "$WG_LIB_DIR"
( cd iosApp/Vendor/wireguard-apple/Sources/WireGuardKitGo && \
  make ARCHS=arm64 PLATFORM_NAME=iphoneos \
    DEPLOYMENT_TARGET_CLANG_FLAG_NAME=mios-version-min \
    DEPLOYMENT_TARGET_CLANG_ENV_NAME=IPHONEOS_DEPLOYMENT_TARGET \
    IPHONEOS_DEPLOYMENT_TARGET=17.0 \
    SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)" \
    CONFIGURATION_BUILD_DIR="$WG_LIB_DIR" CONFIGURATION_TEMP_DIR="$(mktemp -d)" )

# version.properties -> BIRDO_MARKETING_VERSION / BIRDO_PROJECT_VERSION (see ios.yml "Derive iOS version")
cd iosApp && xcodegen generate
xcodebuild build -project BirdoVPN.xcodeproj -scheme BirdoVPN \
  -destination 'generic/platform=iOS' -configuration Release SYMROOT="$PWD/build" \
  MARKETING_VERSION="$BIRDO_MARKETING_VERSION" CURRENT_PROJECT_VERSION="$BIRDO_PROJECT_VERSION" \
  ARCHS=arm64 LIBRARY_SEARCH_PATHS="$WG_LIB_DIR" \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=NO
```

The App Store IPA is the same sources archived (`xcodebuild archive`, manual signing)
and exported with an Apple Distribution certificate and provisioning profiles, then
re-signed and processed by Apple. Its bytes are Apple's, not ours.

## macOS (Mac App Store)

CI: `.github/workflows/macos.yml`. The macOS app is the same SwiftUI source as iOS
(this is the Mac App Store artefact; the Tauri Desktop client is not allowed in the
sandbox). The steps are the iOS ones with these changes (copy the exact lines from
`macos.yml`):

- `libwg-go.a`: `make ARCHS="arm64 x86_64" PLATFORM_NAME=macosx`, with
  `DEPLOYMENT_TARGET_CLANG_FLAG_NAME=mmacosx-version-min` and
  `DEPLOYMENT_TARGET_CLANG_ENV_NAME=MACOSX_DEPLOYMENT_TARGET`, into
  `iosApp/.build-wg/macosx`.
- `xcodebuild build ... -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO`
  (the unsigned build `macos.yml` makes to verify the source compiles).
- The upload build (`mac-v*` tag) is `xcodebuild archive` with manual signing and
  App Store export.

## What is and is not reproducible

| Part | Reproducible by a third party | Why not |
|---|---|---|
| `librosenpass_jni.so` (Android) | Yes, bit for bit: [rebuilt and matched](#android-native-engines) (MR-2359) | Only a toolchain that differs from the pins |
| `BirdoPQNative` (iOS, macOS) | Expected; see the Mac measurement below | Embedded paths (the Apple build does not remap them), linker versions |
| `libxray.so` arm64-v8a, x86_64 | Yes at the input level: the upstream zip hash is pinned | Upstream's own build |
| `libxray.so` armeabi-v7a, x86 | Yes, bit for bit: [rebuilt and matched](#android-native-engines) (MR-2359). Built from the pinned commit with the pinned NDK clang and Go 1.25.14, `-trimpath -buildid=` | Only a toolchain that differs from the pins |
| Android APK, AAB | Content after removing the signature, modulo the sources of non-determinism below | R8, resource ordering, signature |
| Play-served APKs | No | Play App Signing |
| iOS / macOS App Store binary | No | Apple signs and re-processes it |
| Unsigned iOS `.ipa`, where a GitHub release has one | Closest. Needs the same Xcode and runner image | Embedded paths, Xcode and SDK build number |

## Known non-determinism

- **Signatures.** Play App Signing, Apple signing and our release key all change
  the bytes. Compare unsigned payloads.
- **Embedded paths and timestamps.** Rust and Go embed build paths unless told not to.
  The Android Rust build remaps them (`native/build.sh`), and the Go engines build
  with `-trimpath`. The Apple Rust and Go builds do neither. We have not checked zip
  entry ordering and timestamps in an APK/AAB for the release pipeline.
- **R8.** Output depends on exact inputs, including `-PplayBuild`, and the Android SDK
  `android.jar` on the runner.
- **Toolchain drift we do not pin.** The runner images, the SDK platform package's
  revision, and the macOS runner image's build number and SDK build. Android releases
  record theirs in `BUILDINFO.txt`.
- **Apple.** Xcode embeds UUIDs (Mach-O `LC_UUID`) and DWARF paths, and App Store
  processing re-encrypts and re-signs; there is no bitcode (removed in Xcode 14).
- **Vendored xray.** Android arm64/x86_64 engines are the upstream release binary, so
  they are as reproducible as upstream's own build.

## Expected outputs

- Android: `SHA256SUMS.txt` (+ `.sigstore`) on each `android-v*` GitHub release,
  covering the APK, the AAB and the Xray corresponding-source asset. These are
  hashes of the **signed** files. It also lists the two files below, so the
  `.sigstore` bundle covers them.
- Android (MR-2359): `UNSIGNED-SHA256SUMS.txt`, in `sha256sum` format, label `android`:

  | Line | What | A rebuild is expected to match it |
  |---|---|---|
  | `android/app-release.apk` | the APK with its APK Signing Block cut out and the central-directory offset put back | **Not yet**: never compared with an unsigned build of the same commit |
  | `android/apk/<entry>` | every APK entry, uncompressed | **Not yet** (R8) |
  | `android/aab/<entry>` | every AAB entry except the jarsigner files (`META-INF/MANIFEST.MF`, `*.SF`, `*.RSA`, `*.DSA`, `*.EC`) | **Not yet** (R8) |
  | `android/jniLibs/<abi>/librosenpass_jni.so` | the Rust engine as `native/build.sh` wrote it, before AGP strips it | Yes, bit for bit |
  | `android/jniLibs/{arm64-v8a,x86_64}/libxray.so` | the upstream release binary, pinned by its zip hash | Yes (upstream's bytes) |
  | `android/jniLibs/{armeabi-v7a,x86}/libxray.so` | built from the pinned commit with cgo | Yes, bit for bit |

  Next to it, `BUILDINFO.txt` records:
  - the runner image, the commit, the run that built it (`ci_ref`: event and ref) and
    `SOURCE_DATE_EPOCH`;
  - the JDK (its version banner only) and the Gradle wrapper;
  - the NDK revision; the build-tools and platform that `app/build.gradle.kts` names
    (`buildToolsVersion`, `compileSdk`, `compileSdkMinor`), with their revisions;
  - rustc, cargo-ndk and Go;
  - `not_expected_to_match_yet`: the lines marked "Not yet" above and two
    `stripped/` lines that only Android CI's list has, as `fnmatch` patterns over the names
    in the sums file, and `not_expected_to_match_yet_why`.
    A line no pattern matches is a rebuild target. A pattern comes out only with a
    recorded rebuild that matched it. The `BUILDINFO.txt` of `android-v1.4.41`, and of any
    later release built before the rebuild below was recorded, still names the two
    `libxray.so` that are built from source.

  Both are written by one call of `scripts/unsigned_payload_sums.py both`: `BUILDINFO.txt`
  first, then the sums. That step is best-effort. If it fails, the release has neither
  of the two files, never one without the other, and its `SHA256SUMS.txt` is unaffected.
- Android CI's R8 job: the artifact `unsigned-sums-reference-android`. It uses the label
  `reference-android` and holds the `jniLibs/` lines, AGP's `stripped/` copies, and
  build info. Only an artifact from a push to `main` is a reference. On a pull request
  the job builds a temporary merge commit with the pull request's own code: see
  [Rebuild the native engines and compare](#rebuild-the-native-engines-and-compare).
- iOS: `SHA256SUMS-ios.txt` (+ `.sigstore`) beside the unsigned `.ipa`, where a release has one.

## Verification of this page

The Android native engines and one Rust crate for Apple were rebuilt outside CI; see the results.

### Android native engines

`android-v1.4.41` (commit `b09486e0dfd446dcc5cb703398abde3c188f3048`), rebuilt on 24 December 2026 on Ubuntu 24.04
x86-64, a machine of our own, outside CI, by the steps in
[Rebuild the native engines and compare](#rebuild-the-native-engines-and-compare), in a checkout and with a
`CARGO_HOME` at other paths than CI's. The NDK, Rust 1.96.0, cargo-ndk 4.1.2 and Go 1.25.14 came from
their publishers and were checked against pinned hashes. Every line equals the release's published
`UNSIGNED-SHA256SUMS.txt`:

| File | SHA-256, published and rebuilt |
|---|---|
| `arm64-v8a/librosenpass_jni.so` | `2340fab8bd23d1d8260e18573746d986557c41723239316a7463d48ba4ac29a9` |
| `armeabi-v7a/librosenpass_jni.so` | `52539dc4aa6901e291f893b76bb952967dae5f039ce82e52010088171116bde9` |
| `x86/librosenpass_jni.so` | `def168b9154da58c22950b066e6f2445fa3fc079dd7814045227d71eca147c69` |
| `x86_64/librosenpass_jni.so` | `cb5be4207e0e898ef683a42f63afa06c6d457e89383eb420ab790af0939486ff` |
| `arm64-v8a/libxray.so` | `d3dab5cf776d8619cea6f5317027c2a59004602cffb195dd9acb067038171287` |
| `armeabi-v7a/libxray.so` | `a25cf0f79f3fd4880faa7ee8f5487b190f4e69669f818896d24799dc5d03d69f` |
| `x86/libxray.so` | `8af9a8e6f882fe60b541558719cc19bda5aff7d98961261564703a9d0f7e87e9` |
| `x86_64/libxray.so` | `9f65dfead7efe30cd3e0cc69a892caff2195c1cc01d767be6c8ed3457f67b31a` |

All 8 are identical. The two 64-bit `libxray.so` are the upstream release binaries; the other six
were compiled.

### Apple post-quantum crate

Rust crate `native/birdo-pq-ios` (the iOS and macOS post-quantum engine) built on macOS 26.5.2 (arm64,
Apple M3, Xcode 26.6) with rustc 1.96.0, `cargo build --locked --release --lib` for the host target
`aarch64-apple-darwin`, `target/` removed before each build. Static library `libbirdo_pq_ios.a`:

| Build | Directory | SHA-256 |
|---|---|---|
| 1 | A | `56f9cacb4efa6a85bccdeb6e83b1098f021eee6394a8ddf0a663e4acadd2f452` |
| 2 | A | `56f9cacb4efa6a85bccdeb6e83b1098f021eee6394a8ddf0a663e4acadd2f452` |
| 3 | B (a different path, copied tree) | `56f9cacb4efa6a85bccdeb6e83b1098f021eee6394a8ddf0a663e4acadd2f452` |

All identical. This is one crate for one host target on one machine. The other Apple targets
(iOS device, simulator, x86_64), the Go `libwg-go.a`, any Xcode or Gradle output were **not**
rebuilt for this page.

## Gaps we know about

- The recorded rebuild of the native engines ([android-v1.4.41](#android-native-engines)) is
  our own, on another machine. Nobody outside has reported one yet.
  If you rebuild a release, please tell us the result, whether your files match or not:
  [open an issue](https://github.com/BirdoVPN/Mobile-Client/issues/new) with the release, your
  SHA-256 lines and the system you built on. Issues are public.
- The APK and AAB lines are published, but a rebuild is not expected to match them yet
  (R8, and the unsigned APK was never measured); `BUILDINFO.txt` names them in
  `not_expected_to_match_yet`.
- Runner images and the SDK platform package revision are never pinned, only
  recorded in `BUILDINFO.txt`.
- There is no path remapping in the Apple Rust and Go builds, or in `native/build.ps1`
  (Windows developer builds).
- No Gradle build was run for this page: Gradle is not run on the machine that
  produced it, so the Android APK/AAB paths are documented from `android.yml`, not
  re-executed.
- The iOS and macOS steps were not rebuilt end to end here; only the Rust
  `BirdoPQNative` crate was.
