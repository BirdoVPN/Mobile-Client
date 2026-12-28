#!/usr/bin/env python3
"""Self-test for scripts/check_r8_nowhere.py (MR-3281).

The R8 job runs the script on the real minified DEX, where every class is
accounted for, so a check that could never fail would look the same. Here it
runs on a made-up app/build: DEX files, mapping.txt, configuration.txt and an
android.jar with a few classes. No Android tooling needed.
Run: python3 scripts/tests/check_r8_nowhere_test.py
"""
from __future__ import annotations

import contextlib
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


def load(name: str, *path: str):
    spec = importlib.util.spec_from_file_location(name, os.path.join(ROOT, *path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


check = load("check_r8_nowhere", "scripts", "check_r8_nowhere.py")
build_dex = load("check_r8_keeps_test", "scripts", "tests", "check_r8_keeps_test.py").build_dex

MAPPING = """\
# compiler: R8
app.Main -> a.a:
    void run() -> a
lib.Kept -> lib.Kept:
lib.Gone -> R8$$REMOVED$$CLASS$$7:
"""


OBJECT = "Ljava/lang/Object;"


def class_file(name: str, parents: tuple[str, ...] = ("java/lang/Object",), fields=(), methods=()) -> bytes:
    """A class file as in android.jar: fields and methods are (name, descriptor)."""
    pool = [b"\x05" + bytes(8), None]  # a long first: it takes two places
    index = {}

    def text(value: str) -> int:
        if value not in index:
            pool.append(b"\x01" + struct.pack(">H", len(value)) + value.encode())
            index[value] = len(pool)
        return index[value]

    def of_class(value: str) -> int:
        pool.append(b"\x07" + struct.pack(">H", text(value)))
        return len(pool)

    def members(listed) -> bytes:
        # Each with two attributes, to be passed over.
        attributes = struct.pack(">HI", text("Code"), 3) + b"abc" + struct.pack(">HI", text("Deprecated"), 0)
        return struct.pack(">H", len(listed)) + b"".join(
            struct.pack(">HHHH", 1, text(member), text(kind), 2) + attributes for member, kind in listed
        )

    superclass = of_class(parents[0]) if parents else 0
    interfaces = [of_class(parent) for parent in parents[1:]]
    body = struct.pack(f">HHHH{len(interfaces)}H", 1, of_class(name), superclass, len(interfaces), *interfaces)
    body += members(fields) + members(methods)
    return b"\xca\xfe\xba\xbe" + struct.pack(">HHH", 0, 52, len(pool) + 1) + b"".join(filter(None, pool)) + body


ANDROID = {
    "java/lang/Object": class_file("java/lang/Object", (), methods=[("hashCode", "()V")]),
    "java/lang/invoke/MethodHandle": class_file("java/lang/invoke/MethodHandle"),
    "android/Shape": class_file(
        "android/Shape", ("java/lang/Object", "android/Named"), [("size", "I")], [("draw", "(I)V")]
    ),
    "android/Circle": class_file("android/Circle", ("android/Shape",)),
    "android/Named": class_file("android/Named", methods=[("name", "()V")]),
}


class NowhereTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = folder.name
        self.dex_dir = os.path.join(self.root, "build", *check.DEX_DIR.split("/"))
        self.reports = os.path.join(self.root, "build", *check.REPORTS_DIR.split("/"))
        os.makedirs(self.dex_dir)
        os.makedirs(self.reports)
        self.jar = os.path.join(self.root, "android.jar")
        with zipfile.ZipFile(self.jar, "w") as jar:
            for name, data in ANDROID.items():
                jar.writestr(f"{name}.class", data)
            jar.writestr("resources.arsc", b"")
        self.write("mapping.txt", MAPPING)

    def write(self, name: str, text: str) -> None:
        with open(os.path.join(self.reports, name), "w", encoding="utf-8", newline="\n") as handle:
            handle.write(text)

    def run_check(self, *named: str, rules="", args: tuple[str, ...] = (), calls=(), reads=(), **second) -> int:
        """The check on an app whose class a.a names the descriptors `named`,
        and the methods and fields `calls` and `reads`. Its second DEX file
        holds lib.Kept, or what `second` says."""
        first = build_dex({"La/a;": [("a", (OBJECT, "I", *named), 1)]}, {"La/a;": (OBJECT,)}, calls=calls, reads=reads)
        second = build_dex(**{"classes": {"Llib/Kept;": [("b", ("La/a;",), 1)]}, **second})
        for name, data in (("classes.dex", first), ("classes2.dex", second)):
            with open(os.path.join(self.dex_dir, name), "wb") as handle:
                handle.write(data)
        self.write("configuration.txt", "-keep class lib.Kept\n" + rules + "\n-keepattributes *\n")
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = check.main(["--build-dir", os.path.join(self.root, "build"), "--android-jar", self.jar, *args])
        self.out = out.getvalue()
        with open(os.path.join(self.reports, "nowhere.txt"), encoding="utf-8") as handle:
            self.report = handle.read()
        return code

    def assert_found(self, name: str) -> None:
        self.assertIn(f"no rule: {name}\n", self.report)
        self.assertIn(f"no rule: {name}\n", self.out)

    # -- a class that is somewhere ------------------------------------------

    def test_classes_of_both_dex_files_and_of_android_are_fine(self):
        self.assertEqual(0, self.run_check("Llib/Kept;", "[Llib/Kept;", "[[I", "Ldalvik/annotation/Signature;"), self.report)
        self.assertEqual("", self.report)

    # -- a class that is nowhere --------------------------------------------

    def test_a_class_that_is_nowhere_fails_by_name(self):
        self.assertEqual(1, self.run_check("Lfault/Gone;"))
        self.assertEqual("no rule: fault.Gone\n", self.report)
        self.assert_found("fault.Gone")
        self.assertIn("ERROR: 1 class(es) named by the release DEX", self.out)

    def test_so_does_one_that_is_only_named_as_an_array(self):
        self.assertEqual(1, self.run_check("[[Lfault/Gone;"))
        self.assert_found("fault.Gone")

    def test_so_does_a_class_that_r8_removed(self):
        self.assertEqual(1, self.run_check("Llib/Gone;"))
        self.assert_found("lib.Gone")

    def test_a_long_list_is_cut_in_the_log_and_whole_in_the_report(self):
        self.assertEqual(1, self.run_check(*(f"Lfault/G{i:02};" for i in range(45))))
        self.assertEqual(45, self.report.count("no rule: "))
        self.assertEqual(40, self.out.count("no rule: "))
        self.assertIn("... and 5 more", self.out)

    # -- a method or a field that no class declares -------------------------

    # lib.Kept extends lib.Old, which is an android.Shape and a lib.Can.
    FAMILY = {
        "classes": {
            "Llib/Kept;": [("b", ("La/a;",), 1)],
            "Llib/Old;": [(f"m{i}", (), 9) for i in range(200)],
            "Llib/Can;": [("can", (), 1)],
        },
        "parents": {
            "Llib/Kept;": ("Llib/Old;",),
            "Llib/Old;": ("Landroid/Shape;", "Llib/Can;"),
            "Llib/Can;": (OBJECT,),
        },
        "fields": {"Llib/Kept;": [("x", "I"), ("y", "La/a;")], "Llib/Old;": [("z", "J")]},
    }

    def test_what_the_class_or_a_parent_declares_is_fine(self):
        calls = [("Llib/Kept;", name, ()) for name in ("m0", "m199", "can", "name", "hashCode")]
        calls += [("Llib/Kept;", "b", ("La/a;",)), ("Llib/Kept;", "draw", ("I",)), ("Llib/Can;", "hashCode", ())]
        calls += [("Landroid/Circle;", "draw", ("I",)), ("Landroid/Circle;", "name", ())]
        reads = [("Llib/Kept;", *field) for field in (("x", "I"), ("y", "La/a;"), ("z", "J"), ("size", "I"))]
        self.assertEqual(0, self.run_check(calls=calls, reads=reads, **self.FAMILY), self.out)
        self.assertEqual("", self.report)
        self.assertIn("Every method and field it names is declared", self.out)

    def test_a_missing_method_or_field_fails_by_name(self):
        for call, line in (
            (("Llib/Kept;", "gone", ()), "lib.Kept.gone()V"),
            (("Llib/Kept;", "b", ("I",)), "lib.Kept.b(I)V"),  # it has b(La/a;)V
            (("La/a;", "gone", ("Llib/Old;",)), "app.Main.gone(Llib/Old;)V"),
            (("Landroid/Shape;", "erase", ()), "android.Shape.erase()V"),
        ):
            with self.subTest(line):
                self.assertEqual(1, self.run_check(calls=[call], **self.FAMILY))
                self.assertEqual(f"no member: {line}\n", self.report)
                self.assertIn(f"    no member: {line}\n", self.out)
                self.assertIn("ERROR: 1 method(s) or field(s) named by the release DEX", self.out)
        for read, line in (
            (("Llib/Kept;", "gone", "I"), "lib.Kept.gone I"),
            (("Llib/Kept;", "x", "J"), "lib.Kept.x J"),  # it has x I
            (("Landroid/Shape;", "colour", "I"), "android.Shape.colour I"),
        ):
            with self.subTest(line):
                self.assertEqual(1, self.run_check(reads=[read], **self.FAMILY))
                self.assertEqual(f"no member: {line}\n", self.report)

    def test_no_rule_excuses_a_missing_member(self):
        rules = "-dontwarn lib.Kept"
        self.assertEqual(1, self.run_check(calls=[("Llib/Kept;", "gone", ())], rules=rules, **self.FAMILY))

    def test_the_class_of_android_counts_and_not_its_stand_in(self):
        stand_in = {
            "classes": {"Landroid/Shape;": [("<clinit>", (), 1), ("extra", (), 1)]},
            "parents": {"Landroid/Shape;": (OBJECT,)},
        }
        self.assertEqual(1, self.run_check(calls=[("Landroid/Shape;", "draw", ("I",))], **stand_in))
        self.assertEqual("no member: android.Shape.extra()V\n", self.report)

    def test_arrays_and_method_handles_take_what_they_are_asked(self):
        calls = [("[Llib/Kept;", "clone", ()), ("Ljava/lang/invoke/MethodHandle;", "invokeExact", ("I",))]
        self.assertEqual(0, self.run_check(calls=calls, **self.FAMILY), self.out)

    def test_a_member_of_a_class_that_is_nowhere_is_the_class_s_affair(self):
        self.assertEqual(1, self.run_check(calls=[("Lfault/Gone;", "touch", ())]))
        self.assertEqual("no rule: fault.Gone\n", self.report)
        # So is one that a parent may have which is nowhere.
        second = {"classes": {"Llib/Kept;": []}, "parents": {"Llib/Kept;": ("Lfault/Gone;",)}}
        self.assertEqual(1, self.run_check(calls=[("Llib/Kept;", "touch", ())], **second))
        self.assertEqual("no rule: fault.Gone\n", self.report)

    # -- the -dontwarn rules ------------------------------------------------

    def test_a_rule_that_names_the_class_is_enough(self):
        for rule in (
            "-dontwarn fault.Gone",
            "-dontwarn other.One, fault.Gone",
            "-dontwarn other.One,\n    fault.Gone",
            "  -dontwarn fault.Gone # an extra",
        ):
            with self.subTest(rule):
                self.assertEqual(0, self.run_check("Lfault/Gone;", rules=rule), self.out)
                self.assertEqual("rule: fault.Gone\n", self.report)

    def test_a_dash_in_a_class_name_does_not_end_the_rule(self):
        self.assertEqual(0, self.run_check("Lfault/-Gone;", rules="-dontwarn fault.-Gone"), self.out)

    def test_a_wildcard_that_fits_no_class_of_the_app_is_enough(self):
        for rule in ("-dontwarn lib.sub.**", "-dontwarn lib.s?b.*", "-dontwarn other.One,lib.sub.N*"):
            with self.subTest(rule):
                self.assertEqual(0, self.run_check("Llib/sub/New;", rules=rule), self.out)

    def test_a_wildcard_that_also_fits_a_class_of_the_app_does_not_count(self):
        # lib.Kept is in the app.
        for rule in ("-dontwarn lib.**", "-dontwarn lib.*", "-dontwarn l?b.**"):
            with self.subTest(rule):
                self.assertEqual(1, self.run_check("Llib/New;", rules=rule))
                self.assert_found("lib.New")
        # Without it only lib.Gone is left, which R8 removed: not in the app.
        self.write("mapping.txt", MAPPING.replace("lib.Kept -> lib.Kept:\n", ""))
        self.assertEqual(0, self.run_check("Llib/New;", rules="-dontwarn lib.**"), self.out)

    def test_a_rule_that_does_not_fit_is_not_enough(self):
        for rule in (
            "-dontwarn fault.Gone2",
            "-dontwarn fault",
            "-dontwarn fault.sub.*",
            "-dontwarn !fault.Gone,fault.**",
            "# -dontwarn fault.Gone",
            "-dontwarn other.One # not for fault.**",
            "-dontnote fault.Gone",
            "-keep class fault.Gone",
        ):
            with self.subTest(rule):
                self.assertEqual(1, self.run_check("Lfault/Gone;", rules=rule))
                self.assert_found("fault.Gone")

    def test_a_rule_for_every_class_fails_also_when_nothing_is_missing(self):
        for rule in ("-dontwarn", "-dontwarn **", "-dontwarn a.B,**", "-ignorewarnings"):
            with self.subTest(rule):
                self.assertEqual(1, self.run_check(rules=rule))
                self.assertIn("R8 reports no missing class at all", self.out)

    def test_what_the_phone_ships_is_expected(self):
        self.assertEqual(0, self.run_check("Landroidx/window/extensions/WindowExtensions;"), self.out)
        self.assertEqual("phone: androidx.window.extensions.WindowExtensions\n", self.report)
        self.assertEqual(1, self.run_check("Landroidx/window/other/WindowExtensions;"))

    # -- nothing to read is never a pass ------------------------------------

    def assert_stops(self, words: str, *args: str, calls=()) -> None:
        with self.assertRaises(SystemExit) as stopped:
            self.run_check(args=args, calls=calls)
        self.assertIn(words, str(stopped.exception))
        self.assertNotIn(stopped.exception.code, (0, None))

    def test_without_its_inputs_it_stops(self):
        with self.subTest("no class in mapping.txt"):
            self.write("mapping.txt", "# compiler: R8\n")
            self.assert_stops("no class read from mapping.txt")
        with self.subTest("no mapping.txt"):
            os.remove(os.path.join(self.reports, "mapping.txt"))
            self.assert_stops("mapping.txt is not there")
        with self.subTest("an android.jar without classes"):
            self.write("mapping.txt", MAPPING)
            with zipfile.ZipFile(self.jar, "w") as jar:
                jar.writestr("resources.arsc", b"")
            self.assert_stops("so this would prove nothing")
        with self.subTest("a class of Android that is not a class file"):
            with zipfile.ZipFile(self.jar, "w") as jar:
                jar.writestr("java/lang/Object.class", b"")
            self.assert_stops("not a class file", calls=[("La/a;", "gone", ())])
        with self.subTest("no method and no field"):
            empty = build_dex({"La/a;": []})
            with mock.patch(__name__ + ".build_dex", lambda *_, **__: empty):
                self.assert_stops("no method and no field read")
        with self.subTest("no DEX file"):
            self.assert_stops("no DEX file under", "--build-dir", os.path.join(self.root, "elsewhere"))

    # -- the platform the app is compiled with ------------------------------

    def platform(self, gradle: str, folder: str) -> str:
        path = os.path.join(self.root, "build.gradle.kts")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(gradle)
        os.makedirs(os.path.join(self.root, "sdk", "platforms", folder), exist_ok=True)
        with open(os.path.join(self.root, "sdk", "platforms", folder, "android.jar"), "wb"):
            pass
        return os.path.basename(os.path.dirname(check.android_jar(path, os.path.join(self.root, "sdk"))))

    def test_the_platform_follows_compile_sdk(self):
        self.assertEqual("android-37.0", self.platform("    compileSdk = 37\n    compileSdkMinor = 0\n", "android-37.0"))
        self.assertEqual("android-36", self.platform("    compileSdk = 36\n", "android-36"))
        for gradle in ("    compileSdk = 38\n", "    // compileSdk 37\n"):
            with self.subTest(gradle), self.assertRaises(SystemExit):
                self.platform(gradle, "android-37.0")
        with self.assertRaises(SystemExit) as stopped:
            check.android_jar(os.path.join(ROOT, check.APP_GRADLE), "")
        self.assertIn("ANDROID_HOME", str(stopped.exception))

    # -- the wiring ---------------------------------------------------------

    def test_the_r8_job_runs_the_check_on_what_r8_wrote(self):
        with open(os.path.join(ROOT, ".github", "workflows", "android-ci.yml"), encoding="utf-8") as handle:
            workflow = handle.read()
        job = re.search(r"^  r8:\n(.*?)(?=^  \w|\Z)", workflow, re.M | re.S).group(1)
        minify = job.index(":app:minifyReleaseWithR8")
        step = re.search(r"^ +run: python3 scripts/check_r8_nowhere\.py$", job, re.M)
        self.assertIsNotNone(step, "the R8 job does not run scripts/check_r8_nowhere.py")
        self.assertLess(minify, step.start())
        self.assertLess(step.start(), job.index("name: r8-reports-pr"))


if __name__ == "__main__":
    unittest.main(verbosity=2)
