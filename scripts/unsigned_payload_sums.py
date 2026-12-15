#!/usr/bin/env python3
"""Unsigned-payload checksums and build info for the Android release (MR-2359).

SHA256SUMS.txt lists the SIGNED APK and AAB, which no rebuild can hit: the
signature is ours. This writes the SHA-256 of what a rebuild CAN produce, in
`sha256sum` format, one line per file, named <label>/<name>:

  .apk   <label>/<apk name>          the APK with its APK Signing Block (v2/v3
                                     signatures, AGP's dependency-info block)
                                     cut out and the central-directory offset
                                     put back, which should be the bytes the
                                     same build writes without a signing
                                     config (not yet measured, so BUILDINFO
                                     lists it as not expected to match yet;
                                     an unsigned APK is listed as is)
         <label>/apk/<entry>          every entry, uncompressed
  .aab   <label>/aab/<entry>          every entry except the jarsigner files
                                     (META-INF/MANIFEST.MF, *.SF, *.RSA, *.DSA,
                                     *.EC)
  NAME=PATH, or any other file       <label>/NAME, or <label>/<file name>

The jniLibs .so files (cargo-ndk's librosenpass_jni.so, libxray.so) are passed
as NAME=PATH, so a rebuild of native/build.sh alone can be compared without
Gradle. A name may not repeat, hold a newline, or start with '/'.

  unsigned_payload_sums.py sums <label> <out-file> <file|NAME=PATH>...
  unsigned_payload_sums.py buildinfo <label> <out-file>
  unsigned_payload_sums.py both <label> <sums-out> <buildinfo-out> <file|NAME=PATH>...

buildinfo records the runner image, the run that built it (ci_ref: the event
and the ref), and the toolchain (JDK, Gradle wrapper, NDK, SDK build-tools and
platform revisions, rustc, cargo-ndk, Go) for BUILDINFO.txt: what a
GitHub-hosted runner cannot pin. The build-tools and
platform are the ones app/build.gradle.kts names (buildToolsVersion,
compileSdk, compileSdkMinor), read from it, never copied here. A field it
cannot read is written as "unknown"; it never fails the build over one.
The JDK field is the JVM's version banner and nothing else `java -version`
prints, so a JAVA_TOOL_OPTIONS value is never published. Every field is one
line: a line break in a value becomes a space.
It also writes not_expected_to_match_yet: fnmatch patterns over the names in
the sums file for the lines a rebuild is NOT expected to match yet, and why.
A line no pattern matches is a rebuild target.

both (MR-2922) writes BUILDINFO.txt first, then the sums, and leaves neither
file when either fails: the sums never go out without the labels BUILDINFO
gives their lines. CI runs both; sums alone is for comparing a rebuild.

Self-test: python3 scripts/tests/unsigned_payload_sums_test.py
"""
from __future__ import annotations

import hashlib
import os
import re
import struct
import subprocess
import sys
import zipfile
from collections.abc import Callable

EOCD_SIG = 0x06054B50
ZIP64_LOCATOR_SIG = 0x07064B50
APK_SIG_BLOCK_MAGIC = b"APK Sig Block 42"
JAR_SIGNATURE_FILE = re.compile(r"^META-INF/(MANIFEST\.MF|[^/]+\.(SF|RSA|DSA|EC))$", re.IGNORECASE)
LABEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
GRADLE_APP = os.path.join("app", "build.gradle.kts")

# Published lines a rebuild is NOT expected to match yet: fnmatch patterns over the
# names after "<label>/". BUILDINFO.txt lists them so no reader takes them for
# rebuild targets. Take a pattern out only with a recorded rebuild that matched.
NOT_EXPECTED_TO_MATCH_YET = (
    "*.apk", "apk/*", "aab/*",
    "jniLibs/armeabi-v7a/libxray.so", "jniLibs/x86/libxray.so",
    "stripped/armeabi-v7a/libxray.so", "stripped/x86/libxray.so",
)
NOT_EXPECTED_WHY = (
    "APK and AAB: never compared with an unsigned build of the same commit, and "
    "SENTRY_DSN (a CI secret) and R8 change classes.dex; libxray.so armeabi-v7a and "
    "x86: built from source with the NDK clang (cgo), no rebuild has matched them yet"
)


class Refused(Exception):
    pass


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def strip_apk_signing_block(data: bytes) -> bytes:
    """The APK without its APK Signing Block; the input itself if it has none."""
    # End of central directory: 22 bytes plus a comment of up to 65535.
    start = max(0, len(data) - 22 - 0xFFFF)
    eocd = data.rfind(struct.pack("<I", EOCD_SIG), start)
    if eocd < 0 or eocd + 22 > len(data):
        raise Refused("no end-of-central-directory record: not a zip")
    if eocd >= 20 and struct.unpack_from("<I", data, eocd - 20)[0] == ZIP64_LOCATOR_SIG:
        raise Refused("zip64 archive: not handled")
    cd_size, cd_offset = struct.unpack_from("<II", data, eocd + 12)
    if cd_offset + cd_size != eocd:
        raise Refused("central directory does not end at the EOCD record")
    if cd_offset < 32 or data[cd_offset - 16:cd_offset] != APK_SIG_BLOCK_MAGIC:
        return data  # unsigned (or v1-only): nothing between the entries and the central directory
    size_in_footer = struct.unpack_from("<Q", data, cd_offset - 24)[0]
    block_start = cd_offset - (size_in_footer + 8)
    if block_start < 0 or struct.unpack_from("<Q", data, block_start)[0] != size_in_footer:
        raise Refused("APK Signing Block sizes disagree")
    eocd_patched = bytearray(data[eocd:])
    struct.pack_into("<I", eocd_patched, 16, block_start)
    return data[:block_start] + data[cd_offset:eocd] + bytes(eocd_patched)


def entry_lines(label: str, kind: str, path: str) -> list[tuple[str, str]]:
    out = []
    with zipfile.ZipFile(path) as z:
        seen = set()
        for info in z.infolist():
            if info.is_dir():
                continue
            if kind == "aab" and JAR_SIGNATURE_FILE.match(info.filename):
                continue
            if info.filename in seen:
                raise Refused(f"{path}: entry {info.filename!r} appears twice")
            seen.add(info.filename)
            out.append((sha256(z.read(info)), f"{label}/{kind}/{info.filename}"))
    return out


def file_lines(label: str, arg: str) -> list[tuple[str, str]]:
    if "=" in arg:
        name, path = arg.split("=", 1)
    else:
        name, path = os.path.basename(arg), arg
    if not os.path.isfile(path) or os.path.islink(path):
        raise Refused(f"not a regular file: {path}")
    lower = path.lower()
    if lower.endswith(".apk") and "=" not in arg:
        with open(path, "rb") as f:
            data = f.read()
        lines = [(sha256(strip_apk_signing_block(data)), f"{label}/{name}")]
        return lines + entry_lines(label, "apk", path)
    if lower.endswith(".aab") and "=" not in arg:
        return entry_lines(label, "aab", path)
    return [(sha256_file(path), f"{label}/{name}")]


def cmd_sums(label: str, out: str, args: list[str]) -> int:
    if not LABEL.fullmatch(label):
        raise Refused(f"label {label!r} must be letters, digits, '.', '_' or '-'")
    if not args:
        raise Refused("no file listed")
    lines: list[tuple[str, str]] = []
    for a in args:
        lines.extend(file_lines(label, a))
    names = [n for _, n in lines]
    for n in names:
        if "\n" in n or "\r" in n:
            raise Refused(f"a name holds a newline: {n!r}")
        if n[len(label) + 1:].startswith("/") or "/../" in f"/{n}/":
            raise Refused(f"name {n!r} is absolute or climbs out")
    dupes = sorted({n for n in names if names.count(n) > 1})
    if dupes:
        raise Refused(f"two inputs give the same name: {dupes[:3]}")
    lines.sort(key=lambda t: t[1].encode())
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        for digest, name in lines:
            f.write(f"{digest}  {name}\n")
    print(f"unsigned_payload_sums: {len(lines)} unsigned-payload checksum(s) for {label} -> {out}")
    return 0


def run(*cmd: str, keep: Callable[[str], str] | None = None) -> str:
    """The command's output on one line, or "unknown"; keep, when given,
    chooses what of the output is recorded."""
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=60)
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    text = f"{r.stdout}\n{r.stderr}".strip() if r.returncode == 0 else ""
    if keep is not None:
        text = keep(text)
    return " ".join(text.split()) or "unknown"


# The banner of `java -version`: `<name> version "<v>" ...`, then two lines
# ending in `(build ...)`. Nothing else the JVM prints is one of these: "Picked
# up JAVA_TOOL_OPTIONS: <value>" and "... VM warning: ..." each hold a colon.
JVM_BANNER_LINE = re.compile(r'^[^:]* version "[^":]*"[^:]*$|^[^:]*\(build [^():]*\)$')


def jvm_banner(text: str) -> str:
    """The version banner in `java -version` output, and nothing else.

    The JVM also prints "Picked up JAVA_TOOL_OPTIONS: <value>" (and
    _JAVA_OPTIONS, NOTE: ... JDK_JAVA_OPTIONS). BUILDINFO.txt is a release
    asset, which log masking never reaches, so such a value, a secret one
    included, must not be copied into it (MR-2922). Only banner lines are kept.
    """
    kept = [line.strip() for line in text.splitlines() if JVM_BANNER_LINE.match(line.strip())]
    return " ".join(" ".join(kept).split()) or "unknown"


def prop(path: str, key: str) -> str:
    """The key's value in a .properties file, or "unknown". A byte that is not
    UTF-8 costs only itself: it used to raise UnicodeDecodeError, which only an
    OSError handler stood in front of, and take BUILDINFO.txt down (MR-2922)."""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                k, _, v = line.partition("=")
                if k.strip() == key:
                    return v.strip()
    except (OSError, ValueError):
        pass
    return "unknown"


def _one(pattern: str, text: str) -> str | None:
    found = re.findall(pattern, text, re.MULTILINE)
    return found[0] if len(found) == 1 else None


def gradle_sdk_pins(path: str = GRADLE_APP) -> tuple[str, str]:
    """(build-tools version, platform directory) that app/build.gradle.kts names.

    Each pin must be an uncommented `name = value` line that appears exactly once;
    otherwise that half is "unknown". The platform is android-<compileSdk>, plus
    .<compileSdkMinor> when the file sets one (platforms;android-37.0).
    """
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()
    except (OSError, ValueError):
        return "unknown", "unknown"
    build_tools = _one(r'^[ \t]*buildToolsVersion[ \t]*=[ \t]*"([0-9][0-9.]*)"[ \t]*$', text)
    sdk = _one(r"^[ \t]*compileSdk[ \t]*=[ \t]*([0-9]+)[ \t]*$", text)
    minor = _one(r"^[ \t]*compileSdkMinor[ \t]*=[ \t]*([0-9]+)[ \t]*$", text)
    platform = "unknown"
    if sdk is not None:
        platform = f"android-{sdk}" + (f".{minor}" if minor is not None else "")
    return build_tools or "unknown", platform


def cmd_buildinfo(label: str, out: str) -> int:
    if not LABEL.fullmatch(label):
        raise Refused(f"label {label!r} must be letters, digits, '.', '_' or '-'")
    env = os.environ
    sdk = env.get("ANDROID_HOME") or env.get("ANDROID_SDK_ROOT") or ""
    ndk = env.get("ANDROID_NDK_HOME") or env.get("ANDROID_NDK_LATEST_HOME") or ""
    build_tools, platform = gradle_sdk_pins()
    fields = [
        ("runner_image", f"{env.get('ImageOS', 'unknown')} {env.get('ImageVersion', 'unknown')}"),
        ("os", run("uname", "-srm")),
        ("commit", run("git", "rev-parse", "HEAD")),
        ("ci_ref", f"{env.get('GITHUB_EVENT_NAME', 'unknown')} {env.get('GITHUB_REF', 'unknown')}"),
        ("source_date_epoch", env.get("SOURCE_DATE_EPOCH", "unset")),
        ("java", run("java", "-version", keep=jvm_banner)),
        ("gradle_wrapper", prop("gradle/wrapper/gradle-wrapper.properties", "distributionUrl").replace("\\:", ":")),
        ("ndk", f"{os.path.basename(ndk.rstrip('/')) or 'unknown'} "
                f"Pkg.Revision={prop(os.path.join(ndk, 'source.properties'), 'Pkg.Revision')}"),
        ("build_tools", f"{build_tools} Pkg.Revision="
                        f"{prop(os.path.join(sdk, 'build-tools', build_tools, 'source.properties'), 'Pkg.Revision')}"),
        ("platform", f"{platform} Pkg.Revision="
                     f"{prop(os.path.join(sdk, 'platforms', platform, 'source.properties'), 'Pkg.Revision')}"),
        ("rustc", run("rustc", "-V")),
        ("cargo_ndk", run("cargo", "ndk", "--version")),
        ("go", run("go", "version")),
        ("not_expected_to_match_yet", " ".join(f"{label}/{p}" for p in NOT_EXPECTED_TO_MATCH_YET)),
        ("not_expected_to_match_yet_why", NOT_EXPECTED_WHY),
    ]
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        f.write(f"[{label}]\n")
        for k, v in fields:
            # One line each: several values come from the environment, and a line
            # break in one would write a line of its own (MR-2952).
            f.write(f"{k}={' '.join(v.split())}\n")
        f.write("\n")
    print(f"unsigned_payload_sums: build info for {label} -> {out}")
    return 0


def cmd_both(label: str, sums_out: str, info_out: str, args: list[str]) -> int:
    """BUILDINFO.txt first, then the sums. When either fails, neither file is
    left, so the sums never go out without BUILDINFO's not_expected_to_match_yet
    labels (MR-2922: the release ran sums first, and a buildinfo failure after
    it shipped the sums alone)."""
    try:
        cmd_buildinfo(label, info_out)
        cmd_sums(label, sums_out, args)
    except Exception as e:
        for path in (sums_out, info_out):
            if os.path.isfile(path):
                os.remove(path)
        why = str(e) if isinstance(e, (Refused, OSError)) else repr(e)
        raise Refused(f"{why}; neither {sums_out} nor {info_out} is left") from e
    return 0


def main(argv: list[str]) -> int:
    try:
        if len(argv) >= 4 and argv[1] == "sums":
            return cmd_sums(argv[2], argv[3], argv[4:])
        if len(argv) == 4 and argv[1] == "buildinfo":
            return cmd_buildinfo(argv[2], argv[3])
        if len(argv) >= 5 and argv[1] == "both":
            return cmd_both(argv[2], argv[3], argv[4], argv[5:])
        raise Refused("usage: sums <label> <out-file> <file|NAME=PATH>... | buildinfo <label> <out-file> | "
                      "both <label> <sums-out> <buildinfo-out> <file|NAME=PATH>...")
    except (Refused, zipfile.BadZipFile, OSError) as e:
        print(f"unsigned_payload_sums: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
