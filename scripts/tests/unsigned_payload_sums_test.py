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
    (the APK, its entries, the AAB entries, the source-built libxray.so), and
    leaves the rebuild targets (librosenpass_jni.so) unflagged
  - buildinfo takes the build-tools and platform it records from
    app/build.gradle.kts (buildToolsVersion, compileSdk, compileSdkMinor), the
    one source of truth, never from a copy in the script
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
                             "aab/base/dex/classes.dex", "jniLibs/armeabi-v7a/libxray.so",
                             "jniLibs/x86/libxray.so", "stripped/armeabi-v7a/libxray.so",
                             "stripped/x86/libxray.so"):
                    self.assertTrue(flagged(name), name)
                for name in ("jniLibs/arm64-v8a/librosenpass_jni.so", "jniLibs/x86_64/librosenpass_jni.so",
                             "stripped/arm64-v8a/librosenpass_jni.so", "jniLibs/arm64-v8a/libxray.so",
                             "jniLibs/x86_64/libxray.so"):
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


if __name__ == "__main__":
    unittest.main(verbosity=2)
