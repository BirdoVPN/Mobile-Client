#!/usr/bin/env python3
"""Self-test for scripts/unsigned_payload_sums.py (MR-2359).

A checksum list that silently lists the wrong bytes reads as a pass, so each
rule is shown on synthetic archives:

  - an APK Signing Block spliced in the way apksigner does (before the central
    directory, EOCD offset moved) is cut out again to the exact unsigned bytes;
    an unsigned APK is listed as is; a block whose two sizes disagree fails
  - every APK entry is listed; the AAB's jarsigner files are not, its other
    META-INF entries are
  - NAME=PATH names a file; lines are sorted and verify with sha256sum's format
  - a bad label, a missing file, two inputs with one name, an absolute name and
    no inputs all fail; buildinfo writes its header
  - buildinfo names the published lines a rebuild is NOT expected to match yet
    (the APK, its entries, the AAB entries, the stripped copies of the source-built
    libxray.so), and leaves the rebuild targets (the jniLibs .so files,
    librosenpass_jni.so and libxray.so) unflagged
  - buildinfo takes the build-tools and platform it records from
    app/build.gradle.kts (buildToolsVersion, compileSdk, compileSdkMinor), the
    one source of truth, never from a copy in the script
  - `both` writes BUILDINFO.txt and then the sums, and leaves neither file when
    either fails, so the sums never ship without BUILDINFO's labels (MR-2922)
  - a properties or Gradle file that is not UTF-8 costs a field, never the file
  - BUILDINFO keeps only the JVM's version banner: what `java -version` prints
    for JAVA_TOOL_OPTIONS and the like is never published (MR-2922)
  - the release job runs `both`, after its keystore is removed (MR-2922), and
    removes it whether or not the steps before it passed (MR-2952)
  - a line break never starts a new line in either file: a name or a label that
    holds one is refused, a BUILDINFO value keeps its text on one line (MR-2952)
Run: python3 scripts/tests/unsigned_payload_sums_test.py
"""
from __future__ import annotations

import contextlib
import fnmatch
import hashlib
import importlib.util
import io
import os
import re
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
_spec = importlib.util.spec_from_file_location("ups", os.path.join(ROOT, "scripts", "unsigned_payload_sums.py"))
ups = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ups)


def make_zip(path: str, entries: dict[str, bytes]) -> bytes:
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data in entries.items():
            z.writestr(zipfile.ZipInfo(name, date_time=(1981, 1, 1, 1, 1, 2)), data)
    with open(path, "rb") as f:
        return f.read()


def read_text(path: str) -> str:
    with open(path, encoding="utf-8") as f:
        return f.read()


def write_text(path: str, text: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


def splice_signing_block(unsigned: bytes, payload: bytes = b"\x01" * 100) -> bytes:
    """What apksigner does: block before the central directory, EOCD offset moved."""
    eocd = unsigned.rfind(struct.pack("<I", ups.EOCD_SIG))
    cd_size, cd_offset = struct.unpack_from("<II", unsigned, eocd + 12)
    pairs = struct.pack("<Q", len(payload) + 4) + struct.pack("<I", 0x7109871A) + payload
    size = len(pairs) + 8 + 16  # pairs + footer size field + magic
    block = struct.pack("<Q", size) + pairs + struct.pack("<Q", size) + ups.APK_SIG_BLOCK_MAGIC
    new_cd_offset = cd_offset + len(block)
    eocd_rec = bytearray(unsigned[eocd:])
    struct.pack_into("<I", eocd_rec, 16, new_cd_offset)
    return unsigned[:cd_offset] + block + unsigned[cd_offset:eocd] + bytes(eocd_rec)


class Test(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def p(self, name: str) -> str:
        return os.path.join(self.d, name)

    def sums(self, *args: str) -> tuple[int, str]:
        out = self.p("out.txt")
        err = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
            rc = ups.main(["x", "sums", *args[:1], out, *args[1:]])
        text = read_text(out) if rc == 0 else err.getvalue()
        return rc, text

    def test_signing_block_cut_out_to_the_unsigned_bytes(self):
        unsigned = make_zip(self.p("u.apk"), {"AndroidManifest.xml": b"m", "classes.dex": b"dex", "lib/arm64-v8a/librosenpass_jni.so": b"so"})
        signed = splice_signing_block(unsigned)
        self.assertNotEqual(signed, unsigned)
        with zipfile.ZipFile(io.BytesIO(signed)) as z:  # still a valid zip
            self.assertEqual(z.read("classes.dex"), b"dex")
        self.assertEqual(ups.strip_apk_signing_block(signed), unsigned)
        self.assertEqual(ups.strip_apk_signing_block(unsigned), unsigned)

    def test_apk_lines(self):
        unsigned = make_zip(self.p("u.apk"), {"classes.dex": b"dex", "lib/x86/libxray.so": b"xr"})
        with open(self.p("app-release.apk"), "wb") as f:
            f.write(splice_signing_block(unsigned))
        rc, text = self.sums("android", self.p("app-release.apk"))
        self.assertEqual(rc, 0, text)
        want = sorted([
            f"{hashlib.sha256(unsigned).hexdigest()}  android/app-release.apk",
            f"{hashlib.sha256(b'dex').hexdigest()}  android/apk/classes.dex",
            f"{hashlib.sha256(b'xr').hexdigest()}  android/apk/lib/x86/libxray.so",
        ], key=lambda l: l[66:].encode())
        self.assertEqual(text.splitlines(), want)

    def test_bad_block_sizes_fail(self):
        unsigned = make_zip(self.p("u.apk"), {"classes.dex": b"dex"})
        signed = bytearray(splice_signing_block(unsigned))
        eocd = bytes(signed).rfind(struct.pack("<I", ups.EOCD_SIG))
        cd_offset = struct.unpack_from("<I", signed, eocd + 16)[0]
        struct.pack_into("<Q", signed, cd_offset - 24, 99999)  # footer size no longer matches the header
        with open(self.p("bad.apk"), "wb") as f:
            f.write(signed)
        rc, err = self.sums("android", self.p("bad.apk"))
        self.assertEqual(rc, 1)
        self.assertIn("sizes disagree", err)

    def test_aab_skips_jarsigner_files_only(self):
        make_zip(self.p("app-release.aab"), {
            "base/dex/classes.dex": b"d", "META-INF/MANIFEST.MF": b"mf", "META-INF/UPLOAD.SF": b"sf",
            "META-INF/UPLOAD.RSA": b"rsa", "META-INF/com/android/build/gradle/app-metadata.properties": b"meta",
        })
        rc, text = self.sums("android", self.p("app-release.aab"))
        self.assertEqual(rc, 0, text)
        names = [l[66:] for l in text.splitlines()]
        self.assertEqual(names, ["android/aab/META-INF/com/android/build/gradle/app-metadata.properties",
                                 "android/aab/base/dex/classes.dex"])

    def test_name_equals_path(self):
        so = self.p("librosenpass_jni.so")
        with open(so, "wb") as f:
            f.write(b"elf")
        rc, text = self.sums("reference-android", f"jniLibs/arm64-v8a/librosenpass_jni.so={so}")
        self.assertEqual(rc, 0, text)
        self.assertEqual(text, f"{hashlib.sha256(b'elf').hexdigest()}  reference-android/jniLibs/arm64-v8a/librosenpass_jni.so\n")

    def test_refusals(self):
        so = self.p("a.so")
        with open(so, "wb") as f:
            f.write(b"x")
        cases = {
            "bad label": ("a b", so),
            "missing file": ("android", self.p("nope.so")),
            "same name twice": ("android", f"n.so={so}", f"n.so={so}"),
            "absolute name": ("android", f"/etc/n.so={so}"),
            "climbs out": ("android", f"../n.so={so}"),
            "a line feed in a name": ("android", f"a\nb.so={so}"),
            "a carriage return in a name": ("android", f"a\rb.so={so}"),
            "a line feed after the label": ("android\n", so),
            "no inputs": ("android",),
        }
        for why, args in cases.items():
            with self.subTest(why):
                rc, _ = self.sums(*args)
                self.assertEqual(rc, 1, why)

    def test_buildinfo_header(self):
        out = self.p("bi.txt")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ups.main(["x", "buildinfo", "android", out]), 0)
        lines = read_text(out).splitlines()
        self.assertEqual(lines[0], "[android]")
        self.assertTrue(any(l.startswith("source_date_epoch=") for l in lines))
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ups.main(["x", "buildinfo", "a b", out]), 1)

    def buildinfo_in(self, root: str, env: dict[str, str], label: str = "android") -> list[str]:
        """buildinfo run from root (CI runs it from the repository root)."""
        out = self.p("bi.txt")
        cwd = os.getcwd()
        os.chdir(root)
        try:
            with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(ups.main(["x", "buildinfo", label, out]), 0)
        finally:
            os.chdir(cwd)
        return read_text(out).splitlines()

    def test_buildinfo_names_lines_not_expected_to_match_yet(self):
        for label in ("android", "reference-android"):
            with self.subTest(label):
                fields = dict(l.split("=", 1) for l in self.buildinfo_in(self.d, {}, label) if "=" in l)
                patterns = fields["not_expected_to_match_yet"].split()
                self.assertTrue(fields.get("not_expected_to_match_yet_why"))

                def flagged(name: str) -> bool:
                    return any(fnmatch.fnmatchcase(f"{label}/{name}", p) for p in patterns)

                for name in ("app-release.apk", "apk/classes.dex", "apk/lib/x86/libxray.so",
                             "aab/base/dex/classes.dex", "stripped/armeabi-v7a/libxray.so",
                             "stripped/x86/libxray.so"):
                    self.assertTrue(flagged(name), name)
                for name in ("jniLibs/arm64-v8a/librosenpass_jni.so", "jniLibs/x86_64/librosenpass_jni.so",
                             "stripped/arm64-v8a/librosenpass_jni.so", "jniLibs/arm64-v8a/libxray.so",
                             "jniLibs/x86_64/libxray.so", "jniLibs/armeabi-v7a/libxray.so",
                             "jniLibs/x86/libxray.so"):
                    self.assertFalse(flagged(name), name)

    def test_sdk_pins_come_from_app_build_gradle(self):
        root, sdk = self.p("repo"), self.p("sdk")
        write_text(os.path.join(sdk, "build-tools", "35.0.1", "source.properties"), "Pkg.Revision=35.0.1\n")
        write_text(os.path.join(sdk, "platforms", "android-36", "source.properties"), "Pkg.Revision=3\n")
        gradle = os.path.join(root, "app", "build.gradle.kts")
        write_text(gradle, "android {\n    // buildToolsVersion = \"1.0.0\" and compileSdk = 99 in a comment\n"
                           "    buildToolsVersion = \"35.0.1\"\n    compileSdk = 36\n}\n")
        lines = self.buildinfo_in(root, {"ANDROID_HOME": sdk})
        self.assertIn("build_tools=35.0.1 Pkg.Revision=35.0.1", lines)
        self.assertIn("platform=android-36 Pkg.Revision=3", lines)
        self.assertFalse([l for l in lines if re.match(r"(build_tools|platform)_", l)], "no key holds a copied version")

        write_text(gradle, "    buildToolsVersion = \"35.0.1\"\n    compileSdk = 37\n    compileSdkMinor = 2\n")
        self.assertEqual(ups.gradle_sdk_pins(gradle), ("35.0.1", "android-37.2"))
        write_text(gradle, "    buildToolsVersion = \"35.0.1\"\n    buildToolsVersion = \"36.0.0\"\n")
        self.assertEqual(ups.gradle_sdk_pins(gradle), ("unknown", "unknown"))  # two answers: neither
        self.assertEqual(ups.gradle_sdk_pins(self.p("missing.kts")), ("unknown", "unknown"))

        build_tools, platform = ups.gradle_sdk_pins(os.path.join(ROOT, "app", "build.gradle.kts"))
        self.assertRegex(build_tools, r"^\d+\.\d+\.\d+$")
        self.assertRegex(platform, r"^android-\d+(\.\d+)?$")

    # -- MR-2922 ----------------------------------------------------------

    def both(self, *files: str, label: str = "android") -> int:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return ups.main(["x", "both", label, self.p("UNSIGNED-SHA256SUMS.txt"), self.p("BUILDINFO.txt"), *files])

    def test_both_writes_buildinfo_and_the_sums(self):
        so = self.p("librosenpass_jni.so")
        with open(so, "wb") as f:
            f.write(b"elf")
        self.assertEqual(self.both(f"jniLibs/arm64-v8a/librosenpass_jni.so={so}"), 0)
        self.assertEqual(read_text(self.p("UNSIGNED-SHA256SUMS.txt")),
                         f"{hashlib.sha256(b'elf').hexdigest()}  android/jniLibs/arm64-v8a/librosenpass_jni.so\n")
        info = read_text(self.p("BUILDINFO.txt")).splitlines()
        self.assertEqual(info[0], "[android]")
        self.assertTrue(any(l.startswith("not_expected_to_match_yet=android/*.apk ") for l in info), info)

    def test_both_leaves_neither_file_when_either_fails(self):
        # Before MR-2922 the release ran sums, then buildinfo: a buildinfo
        # failure shipped UNSIGNED-SHA256SUMS.txt without the labels that say
        # which of its lines a rebuild is not expected to match yet.
        so = self.p("a.so")
        with open(so, "wb") as f:
            f.write(b"x")
        sums, info = self.p("UNSIGNED-SHA256SUMS.txt"), self.p("BUILDINFO.txt")
        cases = {
            "buildinfo raises": (mock.patch.object(ups, "gradle_sdk_pins", side_effect=RuntimeError("boom")),
                                 [f"n.so={so}"]),
            "sums refused after buildinfo": (contextlib.nullcontext(), [self.p("missing.so")]),
            "no file to sum": (contextlib.nullcontext(), []),
        }
        for why, (patch, files) in cases.items():
            with self.subTest(why):
                write_text(sums, "stale sums from an earlier step\n")
                write_text(info, "stale build info\n")
                with patch:
                    self.assertEqual(self.both(*files), 1)
                self.assertFalse(os.path.exists(sums), "the sums file is left")
                self.assertFalse(os.path.exists(info), "BUILDINFO.txt is left")
        with self.subTest("BUILDINFO.txt cannot be written"):
            write_text(sums, "stale sums from an earlier step\n")
            if os.path.isfile(info):
                os.remove(info)
            os.mkdir(info)
            self.assertEqual(self.both(f"n.so={so}"), 1)
            self.assertFalse(os.path.exists(sums), "the sums file is left")

    def test_a_file_that_is_not_utf8_costs_a_field_not_the_file(self):
        # prop() caught only OSError: a stray byte in source.properties raised
        # UnicodeDecodeError and took BUILDINFO.txt down with it.
        ndk, root = self.p("27.3.13750724"), self.p("repo")
        os.makedirs(ndk)
        with open(os.path.join(ndk, "source.properties"), "wb") as f:
            f.write(b"Pkg.Desc = Android NDK \xff\xfe\nPkg.Revision = 27.3.13750724\n")
        gradle = os.path.join(root, "app", "build.gradle.kts")
        os.makedirs(os.path.dirname(gradle))
        with open(gradle, "wb") as f:
            f.write(b"// \xff\n    buildToolsVersion = \"36.0.0\"\n    compileSdk = 37\n")
        self.assertEqual(ups.gradle_sdk_pins(gradle), ("36.0.0", "android-37"))
        lines = self.buildinfo_in(root, {"ANDROID_NDK_HOME": ndk})
        self.assertIn("ndk=27.3.13750724 Pkg.Revision=27.3.13750724", lines)

    JAVA_OUTPUT = (
        "Picked up JAVA_TOOL_OPTIONS: -Dexample.value=MUST_NOT_BE_PUBLISHED\n"
        "Picked up _JAVA_OPTIONS: -Dother.value=MUST_NOT_BE_PUBLISHED\n"
        "NOTE: Picked up JDK_JAVA_OPTIONS: --add-opens=MUST_NOT_BE_PUBLISHED\n"
        'openjdk version "17.0.13" 2024-10-15\n'
        "OpenJDK Runtime Environment Temurin-17.0.13+11 (build 17.0.13+11)\n"
        "OpenJDK 64-Bit Server VM warning: Ignoring option MUST_NOT_BE_PUBLISHED (build 1)\n"
        "OpenJDK 64-Bit Server VM Temurin-17.0.13+11 (build 17.0.13+11, mixed mode, sharing)\n"
    )
    JAVA_BANNER = ('openjdk version "17.0.13" 2024-10-15 '
                   "OpenJDK Runtime Environment Temurin-17.0.13+11 (build 17.0.13+11) "
                   "OpenJDK 64-Bit Server VM Temurin-17.0.13+11 (build 17.0.13+11, mixed mode, sharing)")

    def test_jvm_banner_drops_what_the_jvm_picked_up(self):
        self.assertEqual(ups.jvm_banner(self.JAVA_OUTPUT), self.JAVA_BANNER)
        self.assertEqual(ups.jvm_banner("Picked up JAVA_TOOL_OPTIONS: -Dx=y\n"), "unknown")
        self.assertEqual(ups.jvm_banner(""), "unknown")

    def test_buildinfo_publishes_no_jvm_option(self):
        # BUILDINFO.txt is a release asset: log masking never reaches it, so a
        # JAVA_TOOL_OPTIONS value (a secret one included) must not be copied in.
        def fake_run(cmd, **kwargs):
            if cmd[0] == "java":
                return subprocess.CompletedProcess(cmd, 0, "", self.JAVA_OUTPUT)
            return subprocess.CompletedProcess(cmd, 0, "tool 1.0\n", "")

        with mock.patch.object(ups.subprocess, "run", fake_run):
            lines = self.buildinfo_in(self.d, {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main"})
        text = "\n".join(lines)
        self.assertNotIn("MUST_NOT_BE_PUBLISHED", text)
        self.assertNotIn("Picked up", text)
        self.assertIn(f"java={self.JAVA_BANNER}", lines)
        # MR-2922 (d): BUILDINFO says which run made it; only a push to main or
        # a release tag makes a reference a third party may compare with.
        self.assertIn("ci_ref=push refs/heads/main", lines)

    # -- MR-2952 ----------------------------------------------------------

    def test_a_line_feed_in_an_archive_entry_name_is_refused(self):
        make_zip(self.p("app-release.aab"), {"base/a\n0  android/aab/forged": b"x"})
        rc, err = self.sums("android", self.p("app-release.aab"))
        self.assertEqual(rc, 1)
        self.assertIn("holds a newline", err)

    def test_every_buildinfo_field_is_one_line(self):
        # Each break would start a line of its own; "forged=1" is what it would say.
        for end in ("\n", "\r\n", "\r", "\x85", "\u2028"):
            with self.subTest(repr(end)):
                env = {name: f"a{end}forged=1" for name in (
                    "ImageOS", "ImageVersion", "GITHUB_EVENT_NAME", "GITHUB_REF", "SOURCE_DATE_EPOCH")}
                lines = self.buildinfo_in(self.d, {**env, "ANDROID_NDK_HOME": f"/ndk/a{end}forged=1"})
                self.assertEqual([l for l in lines if l.startswith("forged")], [])
                self.assertIn("source_date_epoch=a forged=1", lines)
                self.assertIn("ci_ref=a forged=1 a forged=1", lines)
                self.assertIn("runner_image=a forged=1 a forged=1", lines)

    def test_a_label_that_ends_in_a_line_feed_is_refused(self):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ups.main(["x", "buildinfo", "android\n", self.p("bi.txt")]), 1)
        self.assertFalse(os.path.exists(self.p("bi.txt")))

    def test_the_keystore_is_removed_even_when_a_step_before_it_fails(self):
        with open(os.path.join(ROOT, ".github", "workflows", "android.yml"), encoding="utf-8") as fh:
            release = fh.read().split("\n  release:\n", 1)[1].split("\n  draft-release:\n", 1)[0]
        found = [s for s in release.split("\n      - ")[1:] if s.startswith("name: Clean up keystore\n")]
        self.assertEqual(len(found), 1)
        step = [l.strip() for l in found[0].split("\n") if not l.strip().startswith("#")]
        self.assertIn("if: ${{ always() }}", step)
        # It may remove more than the keystore (MR-2951), never less.
        runs = [l for l in step if l.startswith("run: ")]
        self.assertEqual(len(runs), 1)
        self.assertRegex(runs[0], r'^run: rm -f "\$RUNNER_TEMP/birdo-release\.jks"( |$)')

    def test_the_release_job_runs_both_after_the_keystore_is_gone(self):
        with open(os.path.join(ROOT, ".github", "workflows", "android.yml"), encoding="utf-8") as fh:
            release = fh.read().split("\n  release:\n", 1)[1].split("\n  draft-release:\n", 1)[0]
        steps = release.split("\n      - name: ")[1:]
        names = [s.split("\n", 1)[0] for s in steps]
        step = "Unsigned-payload checksums and build info"
        self.assertLess(names.index("Clean up keystore"), names.index(step),
                        "the checksums step runs while the keystore is on disk")
        run = steps[names.index(step)]
        self.assertIn("python3 scripts/unsigned_payload_sums.py both android "
                      "app/build/release-artifacts/UNSIGNED-SHA256SUMS.txt "
                      "app/build/release-artifacts/BUILDINFO.txt", run)
        self.assertNotRegex(run, r"unsigned_payload_sums\.py (sums|buildinfo) ")
        with open(os.path.join(ROOT, ".github", "workflows", "android-ci.yml"), encoding="utf-8") as fh:
            ci = fh.read()
        self.assertIn('python3 scripts/unsigned_payload_sums.py both reference-android '
                      '"$out/UNSIGNED-SHA256SUMS-reference-android.txt" "$out/BUILDINFO-reference-android.txt"', ci)
        self.assertNotRegex(ci, r"unsigned_payload_sums\.py (sums|buildinfo) ")


if __name__ == "__main__":
    unittest.main(verbosity=2)
