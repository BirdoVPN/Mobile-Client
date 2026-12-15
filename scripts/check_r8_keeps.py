#!/usr/bin/env python3
"""Assert, against the REAL minified DEX, that R8 did not break anything whose
failure would only show up at runtime on a user's device.

Why this exists
---------------
Three of this app's load-bearing contracts are invisible to R8 and invisible to
CI, and all three fail silently in production:

1. ``WgNative`` resolves the entire WireGuard data path by string —
   ``Class.forName("com.wireguard.android.backend.GoBackend")`` then
   ``getDeclaredMethod("wgTurnOn", ...)`` — and ``libwg-go.so`` binds those
   methods by static JNI name mangling. Nothing references them statically, and
   the tunnel AAR ships no consumer ProGuard rules, so one wrong keep removes
   them. When that happens ``init()`` swallows the exception, ``turnOn()``
   returns -1, the kill switch engages, and NOBODY CAN CONNECT — with no
   logcat line, because ``-assumenosideeffects`` strips every ``Log.*`` call
   from release builds.

2. ``RosenpassNative``'s seven ``external fun`` are bound the same way. Losing
   them silently downgrades BirdoPQ to the server-provided PSK path.

3. kotlinx.serialization resolves serializers reflectively for every Retrofit
   response body (``getDeclaredField("Companion")`` ->
   ``getDeclaredMethod("serializer", ...)``). A missing keep compiles, passes
   the unit tests — which run on UNMINIFIED classes — and throws only when a
   real API response is parsed on a real device.

Everything here is checked against the shipped bytes, not against the build
configuration, so it stays true regardless of how the rules are written.

It also checks the baseline profiles against what survived R8: a HAND-WRITTEN
``app/src/main/baseline-prof.txt`` rule by rule (every rule must still match a
shipped class), and the RECORDED profile that actually ships,
``app/src/release/generated/baselineProfiles/baseline-prof.txt``, by the share
of its rules that still match (a recording legitimately names classes R8
removes, so it is held to a floor rather than to every rule).

For an ``.aab`` it additionally pins the Play-facing R8 facts -- the metadata
Google reads off the upload to decide whether to show the "Improve your app's
memory and performance with R8 optimisation" recommendation (see
``check_play_r8_metadata``).

Usage
-----
    python scripts/check_r8_keeps.py [ARTIFACT] [--mapping PATH]
                                     [--baseline-profile PATH]
                                     [--recorded-baseline-profile PATH]
                                     [--source-root DIR ...]
                                     [--no-baseline-profile]

ARTIFACT may be an .apk, an .aab, a directory containing ``*.dex``, or a single
``.dex``. When omitted it is auto-discovered from the usual AGP output
locations, preferring the packaged APK/AAB over intermediates.

Exit status is 0 only when every check passes.
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import struct
import sys
import zipfile

ACC_PUBLIC = 0x0001
ACC_NATIVE = 0x0100

# --- The contracts ---------------------------------------------------------

# GoBackend: resolved reflectively by WgNative, bound by JNI name mangling.
# wgGetConfig is required like the rest (MR-980): the app reads the first
# handshake through it and does not say "Connected" without one, so a build
# that lost it could not connect anybody.
WIREGUARD_CLASS = "Lcom/wireguard/android/backend/GoBackend;"
WIREGUARD_METHODS = ("wgTurnOn", "wgTurnOff", "wgGetSocketV4", "wgGetSocketV6", "wgGetConfig")

# RosenpassNative: seven @JvmStatic external fun, bound by JNI name mangling.
# nativeImplName / nativeCpuFeatures are the crash-attribution exports (Sentry
# tags birdo.pq.impl and cpu.*); losing them is silent -- the load path
# catches the UnsatisfiedLinkError and logs one warning.
ROSENPASS_CLASS = "Lapp/birdo/vpn/service/RosenpassNative;"
ROSENPASS_NATIVE_METHODS = (
    "nativeVersion",
    "nativeGenerateKeypair",
    "nativeDeriveSharedPsk",
    "nativeEncapsulateForServer",
    "nativePskLength",
    "nativeImplName",
    "nativeCpuFeatures",
)

# scripts/verify_android_release_apk.py scans the DEX string pool for
# SIGNING_CERT_FINGERPRINT; NativeLibraryVerifier reads NATIVE_HASH_*.
BUILDCONFIG_CLASS = "Lapp/birdo/vpn/BuildConfig;"

DEFAULT_SOURCE_ROOTS = ("app/src/main", "shared/src")

# WorkManager builds a worker by reflection: Class.forName on the class name it
# stored in its database, then getDeclaredConstructor(Context, WorkerParameters)
# and newInstance(). R8 keeping the class but dropping, narrowing or renaming
# any of that compiles, passes every unit test (they run unminified) and fails
# only on a device, where WorkManager logs "Could not create Worker" (stripped
# from release builds) and the work never runs. For ClearClipboardWorker that
# means a copied account number is never cleared (MR-2129).
WORKER_SUPERCLASSES = ("Worker", "CoroutineWorker", "ListenableWorker", "RxWorker")
WORKER_RE = re.compile(
    r"\bclass\s+(?P<name>[A-Za-z_]\w*)\s*\([^)]*\)\s*:\s*(?:androidx\.work\.)?"
    r"(?:" + "|".join(WORKER_SUPERCLASSES) + r")\s*\(",
    re.S,
)
WORKER_CONTEXT = "Landroid/content/Context;"
WORKER_PARAMETERS = "androidx.work.WorkerParameters"

DEFAULT_ARTIFACT_GLOBS = (
    "app/build/outputs/apk/release/*.apk",
    "app/build/outputs/bundle/release/*.aab",
    "app/build/intermediates/dex/release/minifyReleaseWithR8",
    "app/build/intermediates/dex/release",
)

DEFAULT_MAPPING = "app/build/outputs/mapping/release/mapping.txt"
# NOT where the shipped profile lives, and deliberately so.
#
# The profile that ships is RECORDED, by :app:generateReleaseBaselineProfile, to
# app/src/release/generated/baselineProfiles/baseline-prof.txt. The per-rule
# check below -- every rule must match a class that survived R8 -- is the right
# check for a HAND-WRITTEN profile and the wrong one for a recorded profile: a
# recording is taken against the nonMinifiedRelease build, so it legitimately
# names classes R8 later removes or inlines, and AGP drops those when it rewrites
# the profile through mapping.txt. Measured on the profile committed with #358:
# 16,547 of 22,696 entries still match a surviving class. Pointing this default
# at it would fail the build on 6,149 entries that are working exactly as
# designed.
#
# So this path stays as it is, and it is still load-bearing: app/src/main/
# baseline-prof.txt is precisely where a future hand-written guess would be
# dropped, and if one ever appears there this gate will hold it to the standard
# a hand-written profile deserves.
#
# What guards the RECORDED profile instead:
#   * app/src/test/.../BaselineProfileIntegrityTest.kt -- shape and scale, so a
#     hand-written file cannot masquerade as a recording;
#   * scripts/verify_android_release_apk.py -- that the compiled profile is
#     actually inside the shipped APK and AAB;
#   * .github/workflows/baseline-profile.yml -- that a fresh recording still
#     matches the committed one, monthly.
DEFAULT_BASELINE_PROFILE = "app/src/main/baseline-prof.txt"

# The profile that SHIPS (see above). Until 2026-10-01 nothing here read it, so
# the "freshness" gate validated a file that does not exist (AND-VPN-B). It is
# held to a share of matching rules, not to every rule: measured 16,547 of
# 22,696 (72.9 %) on the #358 recording. A recording that has gone stale in the
# way that matters -- a package renamed, a startup path rewritten, a recording
# of another app -- falls far below this floor, while the entries R8 legitimately
# removes do not trip it.
RECORDED_BASELINE_PROFILE = "app/src/release/generated/baselineProfiles/baseline-prof.txt"
RECORDED_PROFILE_MIN_MATCH = 0.60
# Those that are THIS app's own classes must mostly survive too: a recording
# whose app classes no longer exist is a recording of an older app.
RECORDED_PROFILE_APP_PREFIX = "app.birdo.vpn."
RECORDED_PROFILE_MIN_APP_MATCH = 0.50


# --- Minimal DEX reader ----------------------------------------------------


def _uleb128(data: bytes, offset: int) -> tuple[int, int]:
    result = 0
    shift = 0
    while True:
        byte = data[offset]
        offset += 1
        result |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return result, offset
        shift += 7


class Dex:
    """Just enough of the DEX format to answer 'did this survive R8?'."""

    def __init__(self, data: bytes) -> None:
        if len(data) < 0x70 or data[:3] != b"dex":
            raise ValueError("not a DEX file")
        self.data = data
        self._strings: dict[int, str] = {}
        self.string_ids_off = struct.unpack_from("<I", data, 0x3C)[0]
        self.type_ids_off = struct.unpack_from("<I", data, 0x44)[0]
        self.proto_ids_off = struct.unpack_from("<I", data, 0x4C)[0]
        self.field_ids_off = struct.unpack_from("<I", data, 0x54)[0]
        self.method_ids_off = struct.unpack_from("<I", data, 0x5C)[0]
        self.class_defs_size = struct.unpack_from("<I", data, 0x60)[0]
        self.class_defs_off = struct.unpack_from("<I", data, 0x64)[0]

    def string(self, index: int) -> str:
        cached = self._strings.get(index)
        if cached is not None:
            return cached
        offset = struct.unpack_from("<I", self.data, self.string_ids_off + index * 4)[0]
        _, offset = _uleb128(self.data, offset)
        end = self.data.find(b"\x00", offset)
        # MUTF-8; surrogate handling is irrelevant for identifiers.
        value = self.data[offset:end].decode("utf-8", errors="replace")
        self._strings[index] = value
        return value

    def type_name(self, index: int) -> str:
        return self.string(struct.unpack_from("<I", self.data, self.type_ids_off + index * 4)[0])

    def method_name(self, index: int) -> str:
        return self.string(struct.unpack_from("<I", self.data, self.method_ids_off + index * 8 + 4)[0])

    def method_params(self, index: int) -> tuple[str, ...]:
        """The parameter type descriptors of method_ids[index], from its proto."""
        proto_idx = struct.unpack_from("<H", self.data, self.method_ids_off + index * 8 + 2)[0]
        params_off = struct.unpack_from("<I", self.data, self.proto_ids_off + proto_idx * 12 + 8)[0]
        if not params_off:
            return ()
        size = struct.unpack_from("<I", self.data, params_off)[0]
        return tuple(
            self.type_name(struct.unpack_from("<H", self.data, params_off + 4 + i * 2)[0])
            for i in range(size)
        )

    def field_name(self, index: int) -> str:
        return self.string(struct.unpack_from("<I", self.data, self.field_ids_off + index * 8 + 4)[0])

    def field_type(self, index: int) -> str:
        return self.type_name(struct.unpack_from("<H", self.data, self.field_ids_off + index * 8 + 2)[0])

    def classes(self) -> dict[str, dict]:
        """descriptor -> {'methods': {name: access}, 'fields': {name: (access, type)},
        'ctors': {parameter descriptors: access}}."""
        out: dict[str, dict] = {}
        for i in range(self.class_defs_size):
            base = self.class_defs_off + i * 32
            class_idx = struct.unpack_from("<I", self.data, base)[0]
            class_data_off = struct.unpack_from("<I", self.data, base + 24)[0]
            descriptor = self.type_name(class_idx)
            entry = out.setdefault(descriptor, {"methods": {}, "fields": {}, "ctors": {}})
            if not class_data_off:
                continue
            offset = class_data_off
            static_fields, offset = _uleb128(self.data, offset)
            instance_fields, offset = _uleb128(self.data, offset)
            direct_methods, offset = _uleb128(self.data, offset)
            virtual_methods, offset = _uleb128(self.data, offset)
            # field_idx_diff / method_idx_diff each restart from 0 at the head
            # of their own list, which is why index is reset per list.
            for count in (static_fields, instance_fields):
                index = 0
                for _ in range(count):
                    diff, offset = _uleb128(self.data, offset)
                    access, offset = _uleb128(self.data, offset)
                    index += diff
                    entry["fields"][self.field_name(index)] = (access, self.field_type(index))
            for count in (direct_methods, virtual_methods):
                index = 0
                for _ in range(count):
                    diff, offset = _uleb128(self.data, offset)
                    access, offset = _uleb128(self.data, offset)
                    _code_off, offset = _uleb128(self.data, offset)
                    index += diff
                    name = self.method_name(index)
                    entry["methods"][name] = entry["methods"].get(name, 0) | access
                    if name == "<init>":
                        # By name alone every constructor is "<init>": the
                        # worker check needs to know WHICH ones survived.
                        entry["ctors"][self.method_params(index)] = access
        return out


def load_classes(artifact: str) -> dict[str, dict]:
    blobs: list[bytes] = []
    if os.path.isdir(artifact):
        for path in sorted(glob.glob(os.path.join(artifact, "**", "*.dex"), recursive=True)):
            with open(path, "rb") as handle:
                blobs.append(handle.read())
    elif artifact.endswith(".dex"):
        with open(artifact, "rb") as handle:
            blobs.append(handle.read())
    elif artifact.endswith((".apk", ".aab", ".zip")):
        with zipfile.ZipFile(artifact) as archive:
            for name in archive.namelist():
                # APK: classes*.dex at the root. AAB: base/dex/classes*.dex.
                if name.endswith(".dex") and os.path.basename(name).startswith("classes"):
                    blobs.append(archive.read(name))
    else:
        raise SystemExit(f"ERROR: don't know how to read '{artifact}'")

    if not blobs:
        raise SystemExit(f"ERROR: no DEX found in '{artifact}'")

    merged: dict[str, dict] = {}
    for blob in blobs:
        for descriptor, entry in Dex(blob).classes().items():
            target = merged.setdefault(descriptor, {"methods": {}, "fields": {}, "ctors": {}})
            target["methods"].update(entry["methods"])
            target["fields"].update(entry["fields"])
            target["ctors"].update(entry["ctors"])
    return merged


def discover_artifact() -> str:
    for pattern in DEFAULT_ARTIFACT_GLOBS:
        if os.path.isdir(pattern):
            if glob.glob(os.path.join(pattern, "**", "*.dex"), recursive=True):
                return pattern
            continue
        matches = sorted(glob.glob(pattern))
        if matches:
            return matches[0]
    raise SystemExit(
        "ERROR: no release artifact found. Run ':app:minifyReleaseWithR8' (or "
        "'assembleRelease'/'bundleRelease') first, or pass the path explicitly."
    )


def check_wireguard_methods(entry: dict, failures: list[str]) -> None:
    """Every GoBackend method the app looks up by name is still there under it."""
    for method in WIREGUARD_METHODS:
        if method not in entry["methods"]:
            failures.append(
                f"{WIREGUARD_CLASS} has no method named '{method}' in the shipped DEX. "
                "WgNative resolves it via getDeclaredMethod and libwg-go.so exports "
                f"Java_com_wireguard_android_backend_GoBackend_{method}; the VPN "
                "cannot connect. Restore the hard keep in app/proguard-rules.pro."
            )


# --- Play-facing R8 metadata ----------------------------------------------
#
# The Play Console's "Improve your app's memory and performance with R8
# optimisation" recommendation is computed from two files inside the uploaded
# AAB, not from anything in this repo: R8 writes
# BUNDLE-METADATA/com.android.tools/r8.json (what it was configured to do,
# and how much of the app its keep rules froze) and AGP writes
# BUNDLE-METADATA/com.android.tools.build.gradle/app-metadata.properties
# (androidGradlePluginVersion). Read out of the two shipped bundles, not
# assumed: android-v1.4.27 (AGP 8.11.2) carries
# resourceOptimization.isOptimizedShrinkingEnabled=false and drew the
# recommendation; android-v1.4.28 (AGP 9.4.0) carries true and 9.4.0.
#
# Nothing else in CI reads either file, so a regression -- an
# `android.r8.optimizedResourceShrinking=false` line, `isShrinkResources` or
# `isMinifyEnabled` flipped, an AGP downgrade -- would upload clean and be
# reported by Google days later, on the release. This pins the facts the
# recommendation names, on the artifact that gets uploaded.
PLAY_R8_JSON = "BUNDLE-METADATA/com.android.tools/r8.json"
PLAY_AGP_METADATA = "BUNDLE-METADATA/com.android.tools.build.gradle/app-metadata.properties"
# "Upgrade your Android Gradle plug-in to version 9.0 or higher" -- the version
# from which AGP turns optimised resource shrinking on by default.
PLAY_R8_MIN_AGP = (9, 0)


def check_play_r8_metadata(artifact: str, failures: list[str]) -> None:
    """Assert the AAB carries the R8/AGP facts Play's R8 recommendation checks."""
    if not artifact.endswith(".aab"):
        return
    with zipfile.ZipFile(artifact) as archive:
        names = set(archive.namelist())
        if PLAY_R8_JSON not in names or PLAY_AGP_METADATA not in names:
            failures.append(
                f"{artifact} has no {PLAY_R8_JSON} or no {PLAY_AGP_METADATA}. Every AAB "
                "R8 has processed carries both; without them Play cannot tell this "
                "bundle was optimised at all."
            )
            return
        metadata = json.loads(archive.read(PLAY_R8_JSON))
        properties = archive.read(PLAY_AGP_METADATA).decode("utf-8")

    options = metadata.get("options", {})
    for key in ("isShrinkingEnabled", "isOptimizationsEnabled", "isObfuscationEnabled"):
        if options.get(key) is not True:
            failures.append(
                f"{PLAY_R8_JSON}: options.{key} is {options.get(key)!r}, not true. Play "
                "reports this as \"Optimisation isn't enabled\"; check isMinifyEnabled "
                "and the proguard files on the release build type."
            )
    if options.get("isProGuardCompatibilityModeEnabled") is not False:
        failures.append(
            f"{PLAY_R8_JSON}: options.isProGuardCompatibilityModeEnabled is "
            f"{options.get('isProGuardCompatibilityModeEnabled')!r}. R8 full mode is the "
            "AGP default and app/proguard-rules.pro is written for it; something set "
            "android.enableR8.fullMode=false."
        )
    optimized = metadata.get("resourceOptimization", {}).get("isOptimizedShrinkingEnabled")
    if optimized is not True:
        failures.append(
            f"{PLAY_R8_JSON}: resourceOptimization.isOptimizedShrinkingEnabled is "
            f"{optimized!r}, not true. Play reports this as \"Optimised resource shrinking "
            "isn't enabled\"; it is on by default from AGP 9.0 whenever isShrinkResources "
            "= true, so either that flag or android.r8.optimizedResourceShrinking was "
            "turned off."
        )

    agp_match = re.search(r"^androidGradlePluginVersion=(\S+)", properties, re.MULTILINE)
    agp_version = agp_match.group(1) if agp_match else ""
    agp_tuple = tuple(int(part) for part in re.findall(r"\d+", agp_version)[:2])
    if len(agp_tuple) < 2 or agp_tuple < PLAY_R8_MIN_AGP:
        failures.append(
            f"{PLAY_AGP_METADATA}: androidGradlePluginVersion is {agp_version or 'missing'}; "
            f"Play asks for {'.'.join(map(str, PLAY_R8_MIN_AGP))} or higher."
        )

    stats = metadata.get("stats", {})
    print(
        f"  Play R8 metadata: R8 {metadata.get('version', '?')}, AGP {agp_version or '?'}, "
        f"optimised resource shrinking {'on' if optimized is True else 'OFF'}, "
        f"{'full' if options.get('isProGuardCompatibilityModeEnabled') is False else 'COMPAT'} mode, "
        f"unobfuscated {stats.get('noObfuscationPercentage', '?')}% / "
        f"unoptimised {stats.get('noOptimizationPercentage', '?')}% / "
        f"unshrunk {stats.get('noShrinkingPercentage', '?')}%"
    )


# --- @Serializable discovery ----------------------------------------------

PACKAGE_RE = re.compile(r"^\s*package\s+([\w.]+)", re.MULTILINE)
# Matches "@Serializable ... <modifiers> class|object Name". The annotation and
# the declaration may be separated by other annotations (@SerialName etc).
SERIALIZABLE_RE = re.compile(
    r"@Serializable\b(?P<between>(?:\s*@[\w.]+(?:\([^)]*\))?)*)\s*"
    r"(?P<modifiers>(?:(?:public|internal|private|data|value|sealed|abstract|open|inner|enum)\s+)*)"
    r"(?P<kind>class|object)\s+(?P<name>[A-Za-z_]\w*)"
)


def find_serializable_classes(roots: list[str]) -> list[tuple[str, str, str]]:
    """Return (fqcn, kind, modifiers) for every @Serializable declaration."""
    found: list[tuple[str, str, str]] = []
    for root in roots:
        if not os.path.isdir(root):
            continue
        for dirpath, _dirnames, filenames in os.walk(root):
            for filename in filenames:
                if not filename.endswith(".kt"):
                    continue
                path = os.path.join(dirpath, filename)
                with open(path, "r", encoding="utf-8") as handle:
                    text = handle.read()
                package_match = PACKAGE_RE.search(text)
                if not package_match:
                    continue
                package = package_match.group(1)
                for match in SERIALIZABLE_RE.finditer(text):
                    found.append(
                        (
                            f"{package}.{match.group('name')}",
                            match.group("kind"),
                            match.group("modifiers"),
                        )
                    )
    return found


def find_worker_classes(roots: list[str]) -> list[str]:
    """Every WorkManager worker declared in the Kotlin sources, as a fqcn."""
    found: list[str] = []
    for root in roots:
        if not os.path.isdir(root):
            continue
        for dirpath, _dirnames, filenames in os.walk(root):
            for filename in filenames:
                if not filename.endswith(".kt"):
                    continue
                with open(os.path.join(dirpath, filename), "r", encoding="utf-8") as handle:
                    text = handle.read()
                package_match = PACKAGE_RE.search(text)
                if not package_match:
                    continue
                for match in WORKER_RE.finditer(text):
                    found.append(f"{package_match.group(1)}.{match.group('name')}")
    return sorted(found)


def descriptor_of(fqcn: str) -> str:
    return "L" + fqcn.replace(".", "/") + ";"


# --- Baseline-profile freshness -------------------------------------------


def mapping_original_classes(mapping_path: str) -> set[str]:
    """Original (pre-obfuscation) names of every class R8 kept."""
    names: set[str] = set()
    with open(mapping_path, "r", encoding="utf-8") as handle:
        for line in handle:
            if not line or line[0] in " \t#":
                continue
            if " -> " in line and line.rstrip().endswith(":"):
                names.add(line.split(" -> ", 1)[0].strip())
    return names


def mapping_class_map(mapping_path: str) -> dict[str, str]:
    """Original fully-qualified name -> the name R8 gave it in the shipped DEX."""
    renames: dict[str, str] = {}
    with open(mapping_path, "r", encoding="utf-8") as handle:
        for line in handle:
            if not line or line[0] in " 	#":
                continue
            if " -> " in line and line.rstrip().endswith(":"):
                original, minified = line.rstrip()[:-1].split(" -> ", 1)
                renames[original.strip()] = minified.strip()
    return renames


def profile_rule_patterns(profile_path: str) -> list[tuple[int, str, str]]:
    """(line number, raw rule, class pattern in dotted form) for each rule."""
    rules: list[tuple[int, str, str]] = []
    with open(profile_path, "r", encoding="utf-8") as handle:
        for number, raw in enumerate(handle, start=1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            body = line.split("->", 1)[0]
            # Strip the leading HSP flags, then the leading 'L'.
            body = body.lstrip("HSP")
            if not body.startswith("L"):
                continue
            body = body[1:]
            if body.endswith(";"):
                body = body[:-1]
            rules.append((number, line, body.replace("/", ".")))
    return rules


def pattern_to_regex(pattern: str) -> re.Pattern:
    out = []
    index = 0
    while index < len(pattern):
        if pattern.startswith("**", index):
            out.append(".*")
            index += 2
        elif pattern[index] == "*":
            out.append("[^.]*")
            index += 1
        else:
            out.append(re.escape(pattern[index]))
            index += 1
    return re.compile("^" + "".join(out) + "([.$].*)?$")


# --- Checks ----------------------------------------------------------------


def check_room_database_constructors(classes: dict[str, dict], failures: list[str]) -> None:
    """Room's generated `<Database>_Impl` must keep its no-arg constructor.

    This is the 1.4.28 / 1.4.29 launch crash. Room locates the generated class
    with Class.forName and then calls getDeclaredConstructor().newInstance().
    room-runtime 2.2.5 (transitive - nothing here asks for Room) ships only
    `-keep class * extends androidx.room.RoomDatabase`, with no member spec, so
    under R8 full mode the class survives and the constructor does not. Room
    reports the resulting InstantiationException as "Failed to create an
    instance of ...", and because WorkManager initialises via androidx.startup
    it happens inside handleBindApplication - before any of our code runs.

    Identified WITHOUT needing superclass info, by Room's codegen contract: the
    generated class is the abstract database's descriptor with `_Impl` appended,
    and both are in the DEX. That pairing is what makes this check exact rather
    than a guess at every `*_Impl` in the app.
    """
    pairs = [
        (impl, impl[:-len("_Impl;")] + ";")
        for impl in classes
        if impl.endswith("_Impl;")
    ]
    room_impls = [(impl, base) for impl, base in pairs if base in classes]

    if not room_impls:
        # Not a failure: the app may legitimately have no Room database. Said
        # out loud so a vacuous pass can never be mistaken for a verified one.
        print("  room: no generated *_Impl/base pairs in the DEX - nothing to check")
        return

    for impl, base in sorted(room_impls):
        methods = classes[impl].get("methods", {})
        if "<init>" not in methods:
            failures.append(
                f"{impl} has NO <init> in the shipped DEX. Room instantiates it "
                f"reflectively, so this is a guaranteed launch crash: "
                f'"Failed to create an instance of {base[1:-1].replace("/", ".")}". '
                f"Fix: -keep class * extends androidx.room.RoomDatabase {{ <init>(); }}"
            )
        else:
            print(f"  room: {impl} keeps <init>")


def check_worker_constructors(
    classes: dict[str, dict], renames: dict[str, str], workers: list[str], failures: list[str]
) -> None:
    """Every worker must ship under its own name with a public (Context, WorkerParameters) <init>.

    See WORKER_RE for why. Like the Room check above, an empty list is said out
    loud rather than passed in silence. Resolved through mapping.txt, so a
    renamed class is told apart from a removed one.
    """
    if not workers:
        print("  workers: no WorkManager worker declared in the sources - nothing to check")
        return
    if not renames:
        # Step 4 has already failed the run for the missing mapping.txt.
        print("  workers: no mapping.txt - not checked")
        return
    wanted = (WORKER_CONTEXT, descriptor_of(renames.get(WORKER_PARAMETERS, WORKER_PARAMETERS)))
    fix = (
        "Fix: -keep class {0} {{ public <init>(android.content.Context, "
        "androidx.work.WorkerParameters); }}"
    )
    for fqcn in workers:
        minified = renames.get(fqcn)
        if minified is None:
            failures.append(
                f"{fqcn} is not in mapping.txt: R8 removed the worker, so WorkManager "
                "cannot load it and its work never runs. " + fix.format(fqcn)
            )
            continue
        if minified != fqcn:
            failures.append(
                f"{fqcn} was RENAMED to {minified}. WorkManager stores a worker's class "
                "name in its database and loads it with Class.forName, so work enqueued "
                "by one release names a class the next one may not have. " + fix.format(fqcn)
            )
            continue
        entry = classes.get(descriptor_of(fqcn))
        if entry is None:
            failures.append(
                f"{fqcn} is in mapping.txt but not in the shipped DEX. The artifact and "
                "the mapping are not from the same R8 run - pass --mapping for THIS artifact."
            )
            continue
        access = entry.get("ctors", {}).get(wanted)
        if access is None:
            failures.append(
                f"{fqcn} has no <init>(Context, WorkerParameters) in the shipped DEX. "
                "WorkManager builds workers with exactly that constructor, so the work "
                "fails on every device. " + fix.format(fqcn)
            )
        elif not access & ACC_PUBLIC:
            failures.append(
                f"{fqcn}.<init>(Context, WorkerParameters) survived but is not public; "
                "WorkManager's newInstance() is refused. " + fix.format(fqcn)
            )
        else:
            print(f"  workers: {fqcn} keeps a public <init>(Context, WorkerParameters)")


def check_recorded_profile(profile_path: str, mapping_path: str, failures: list[str]) -> None:
    """The shipped (recorded) profile still describes the app that ships."""
    kept = mapping_original_classes(mapping_path)
    rules = profile_rule_patterns(profile_path)
    if not rules:
        failures.append(f"{profile_path} contains no usable rules")
        return
    # Thousands of rules against thousands of classes: match exact names by set
    # lookup, and fall back to the regex only for wildcard rules.
    def matches(pattern: str) -> bool:
        if "*" not in pattern:
            outer = pattern.split("$", 1)[0]
            return pattern in kept or outer in kept
        regex = pattern_to_regex(pattern)
        return any(regex.match(name) for name in kept)

    cache: dict[str, bool] = {}
    matched = 0
    app_total = 0
    app_matched = 0
    for _number, _raw, pattern in rules:
        hit = cache.get(pattern)
        if hit is None:
            hit = cache[pattern] = matches(pattern)
        matched += hit
        if pattern.startswith(RECORDED_PROFILE_APP_PREFIX):
            app_total += 1
            app_matched += hit
    share = matched / len(rules)
    app_share = app_matched / app_total if app_total else 0.0
    print(
        f"  recorded baseline profile: {matched}/{len(rules)} rules match a shipped class "
        f"({share:.1%}; floor {RECORDED_PROFILE_MIN_MATCH:.0%}), "
        f"app classes {app_matched}/{app_total} ({app_share:.1%}; floor {RECORDED_PROFILE_MIN_APP_MATCH:.0%})"
    )
    if share < RECORDED_PROFILE_MIN_MATCH:
        failures.append(
            f"{profile_path}: only {share:.1%} of its rules match a class that shipped "
            f"(floor {RECORDED_PROFILE_MIN_MATCH:.0%}). The recording is stale: re-run "
            ":app:generateReleaseBaselineProfile (.github/workflows/baseline-profile.yml)."
        )
    if app_total == 0 or app_share < RECORDED_PROFILE_MIN_APP_MATCH:
        failures.append(
            f"{profile_path}: {app_matched}/{app_total} of its app.birdo.vpn rules match a "
            f"shipped class (floor {RECORDED_PROFILE_MIN_APP_MATCH:.0%}). It records an older "
            "app; re-record it."
        )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("artifact", nargs="?", help="APK, AAB, .dex, or a directory of .dex")
    parser.add_argument("--mapping", default=DEFAULT_MAPPING)
    parser.add_argument("--baseline-profile", default=DEFAULT_BASELINE_PROFILE)
    parser.add_argument("--recorded-baseline-profile", default=RECORDED_BASELINE_PROFILE)
    parser.add_argument("--source-root", action="append", default=None)
    parser.add_argument(
        "--no-baseline-profile",
        action="store_true",
        help="skip the baseline-profile freshness check (needs mapping.txt)",
    )
    args = parser.parse_args()

    artifact = args.artifact or discover_artifact()
    print(f"Reading minified classes from: {artifact}")
    classes = load_classes(artifact)
    print(f"  {len(classes)} classes survived R8")

    failures: list[str] = []

    def require_class(descriptor: str, why: str) -> dict | None:
        entry = classes.get(descriptor)
        if entry is None:
            failures.append(f"{descriptor} was REMOVED by R8 — {why}")
            return None
        return entry

    # 1. WireGuard JNI ------------------------------------------------------
    entry = require_class(
        WIREGUARD_CLASS,
        "WgNative resolves it with Class.forName; without it the VPN cannot connect",
    )
    if entry is not None:
        check_wireguard_methods(entry, failures)

    # 2. Rosenpass JNI ------------------------------------------------------
    entry = require_class(
        ROSENPASS_CLASS, "librosenpass_jni.so binds to it by JNI name mangling"
    )
    if entry is not None:
        for method in ROSENPASS_NATIVE_METHODS:
            access = entry["methods"].get(method)
            if access is None:
                failures.append(
                    f"{ROSENPASS_CLASS} has no method named '{method}' in the shipped DEX; "
                    "BirdoPQ would silently downgrade to the server-provided PSK."
                )
            elif not access & ACC_NATIVE:
                failures.append(
                    f"{ROSENPASS_CLASS}.{method} survived but is no longer ACC_NATIVE "
                    "— the JNI binding is broken."
                )

    # 3. BuildConfig --------------------------------------------------------
    require_class(
        BUILDCONFIG_CLASS,
        "verify_android_release_apk.py scans the DEX for SIGNING_CERT_FINGERPRINT "
        "and NativeLibraryVerifier reads NATIVE_HASH_*",
    )

    # 4. kotlinx.serialization ---------------------------------------------
    #
    # Every name is resolved through mapping.txt. Looking the ORIGINAL descriptor
    # up in the minified DEX only works while some rule happens to pin the name;
    # today that is the blanket $$serializer keep, whose includedescriptorclasses
    # makes every model class a seed (see seeds.txt). Remove that keep -- which
    # the comment in app/proguard-rules.pro explicitly invites -- and every model
    # is renamed, every name lookup misses, and a name-based check reports
    # "All R8 keep and baseline-profile checks passed" having verified NOTHING.
    # A renamed class and a deleted class are not the same thing; this check has
    # to be able to tell them apart, and it must refuse to pass vacuously.
    roots = args.source_root or list(DEFAULT_SOURCE_ROOTS)
    serializable = find_serializable_classes(roots)
    if not serializable:
        failures.append(
            "found no @Serializable declarations under " + ", ".join(roots) +
            " — the scanner is broken, so this check would pass vacuously"
        )

    renames: dict[str, str] = {}
    if not os.path.exists(args.mapping):
        failures.append(
            f"mapping.txt not found at {args.mapping}; without it a class R8 renamed is "
            "indistinguishable from one R8 deleted, and this check cannot run at all"
        )
    else:
        renames = mapping_class_map(args.mapping)

    checked = 0
    shipped = 0
    for fqcn, kind, modifiers in serializable:
        minified = renames.get(fqcn)
        if minified is None:
            # Genuinely absent from the build: R8 removed a model nothing
            # references. Only classes that shipped are worth asserting on.
            continue
        shipped += 1
        entry = classes.get(descriptor_of(minified))
        if entry is None:
            failures.append(
                f"{fqcn} is listed in mapping.txt as '{minified}' but no such class is in "
                "the shipped DEX. The artifact and the mapping are not from the same R8 "
                "run — pass --mapping for THIS artifact."
            )
            continue
        checked += 1
        is_enum = "enum" in modifiers
        is_object = kind == "object"
        if not is_enum and not is_object:
            serializer_minified = renames.get(fqcn + "$$serializer")
            if serializer_minified is None or descriptor_of(serializer_minified) not in classes:
                failures.append(
                    f"{fqcn} is @Serializable and shipped, but its generated "
                    f"{fqcn}$$serializer was removed by R8. Decoding it would throw "
                    "SerializationException at runtime."
                )
        if not is_object:
            companion = entry["fields"].get("Companion")
            if companion is None:
                failures.append(
                    f"{fqcn} is @Serializable but has no field named 'Companion' in the "
                    "shipped DEX. kotlinx.serialization reaches the serializer via "
                    "getDeclaredField(\"Companion\"), which Retrofit's converter does for "
                    "every response body — this throws at runtime."
                )
            else:
                # The second half of the lookup, previously unasserted. Having
                # found the Companion FIELD, kotlinx calls
                # getDeclaredMethod("serializer", ...) on the companion's CLASS.
                # Keeping the field but losing the method is a perfectly
                # buildable state that throws on the first response body.
                companion_entry = classes.get(companion[1])
                if companion_entry is None or "serializer" not in companion_entry["methods"]:
                    failures.append(
                        f"{fqcn}.Companion ({companion[1]}) has no method named 'serializer' "
                        "in the shipped DEX; kotlinx.serialization resolves it with "
                        "getDeclaredMethod(\"serializer\", ...) and would throw at runtime."
                    )

    if serializable and not checked:
        failures.append(
            f"0 of {len(serializable)} declared @Serializable classes were verified against "
            f"{artifact}. This check just passed vacuously, which is not evidence of "
            "anything — confirm the artifact and --mapping come from the same build."
        )
    print(
        f"  checked {checked} shipped @Serializable classes "
        f"({shipped} in mapping.txt, {len(serializable)} declared)"
    )

    # 5. Baseline-profile freshness ----------------------------------------
    #
    # The profile check runs when there is a profile to check. A repo that has
    # not adopted one yet must not fail this gate, but a profile that exists and
    # has gone stale must, and an EXPLICITLY named profile that is missing must
    # too -- otherwise a typo'd --baseline-profile path would pass silently.
    profile_named = args.baseline_profile != DEFAULT_BASELINE_PROFILE
    if not args.no_baseline_profile and not os.path.exists(args.baseline_profile) and not profile_named:
        print(f"  baseline profile: none at {args.baseline_profile} - skipped")
    elif not args.no_baseline_profile:
        if not os.path.exists(args.baseline_profile):
            failures.append(f"baseline profile not found at {args.baseline_profile}")
        elif not os.path.exists(args.mapping):
            failures.append(
                f"mapping.txt not found at {args.mapping}; pass --no-baseline-profile "
                "if the profile check is not wanted here"
            )
        else:
            kept = mapping_original_classes(args.mapping)
            rules = profile_rule_patterns(args.baseline_profile)
            if not rules:
                failures.append(f"{args.baseline_profile} contains no usable rules")
            unmatched = []
            for number, raw, pattern in rules:
                regex = pattern_to_regex(pattern)
                if not any(regex.match(name) for name in kept):
                    unmatched.append((number, raw))
            if unmatched:
                for number, raw in unmatched:
                    failures.append(
                        f"{args.baseline_profile}:{number} matches NOTHING that shipped: "
                        f"{raw}\n    A baseline-profile rule that matches nothing is dead "
                        "weight and decays silently. Fix the package name or delete it."
                    )
            print(f"  baseline profile: {len(rules) - len(unmatched)}/{len(rules)} rules still match")

    # 5b. The RECORDED profile, the one that ships -------------------------
    recorded_named = args.recorded_baseline_profile != RECORDED_BASELINE_PROFILE
    if args.no_baseline_profile:
        pass
    elif not os.path.exists(args.recorded_baseline_profile):
        if recorded_named:
            failures.append(f"recorded baseline profile not found at {args.recorded_baseline_profile}")
        else:
            print(f"  recorded baseline profile: none at {args.recorded_baseline_profile} - skipped")
    elif not os.path.exists(args.mapping):
        failures.append(
            f"mapping.txt not found at {args.mapping}; pass --no-baseline-profile "
            "if the profile check is not wanted here"
        )
    else:
        check_recorded_profile(args.recorded_baseline_profile, args.mapping, failures)

    # 6. Play-facing R8 metadata (AAB only) --------------------------------
    check_play_r8_metadata(artifact, failures)

    check_room_database_constructors(classes, failures)
    check_worker_constructors(classes, renames, find_worker_classes(roots), failures)
    if failures:
        print("", file=sys.stderr)
        for failure in failures:
            print(f"ERROR: {failure}", file=sys.stderr)
        print(f"\n{len(failures)} R8 keep/profile check(s) FAILED", file=sys.stderr)
        return 1

    print("All R8 keep and baseline-profile checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
