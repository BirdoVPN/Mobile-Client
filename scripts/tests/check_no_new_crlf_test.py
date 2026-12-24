#!/usr/bin/env python3
"""Self-test for scripts/check_no_new_crlf.py (MR-2812).

On a pull request that adds no CRLF the guard has nothing to find, so a guard
that could never fail would look the same. Each fixture puts a carriage return
into a Swift or Kotlin file (*.swift, *.kt, or a Kotlin script such as
build.gradle.kts) that is not on the allow-list and must fail; the fixture tree
it starts from (LF Swift and Kotlin, CRLF in file types the guard does not
cover, CRLF in allow-listed files) must pass. The fixtures are written
here at run time, as small git checkouts, so no CRLF file is ever committed for
them. Outside a checkout the guard must stop without opening a file.
Run: python3 scripts/tests/check_no_new_crlf_test.py
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

# Git tells its hooks which repository they run in with these variables. With
# one of them set, the `git init` and `git add` below write into that repository
# instead of the fixture. So they go before anything here, or the guard itself,
# runs git.
for _name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"):
    os.environ.pop(_name, None)

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
_spec = importlib.util.spec_from_file_location(
    "check_no_new_crlf", os.path.join(ROOT, "scripts", "check_no_new_crlf.py"))
guard = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(guard)

SWIFT_LF = b"import Foundation\n\nstruct Fixture {\n    let value = 1\n}\n"
KOTLIN_LF = b"package app.birdo.vpn\n\nclass Fixture {\n    val value = 1\n}\n"
KTS_LF = b"plugins {\n    id(\"com.android.application\")\n}\n"
# Files the open pull requests still touch stay CRLF until they land.
ALLOWED_SWIFT = "iosApp/iosApp/Services/VPNManager.swift"
ALLOWED_KOTLIN = "app/src/main/java/app/birdo/vpn/BirdoApp.kt"
# Normalised to LF by MR-2812 itself, so they must never be allow-listed again.
NORMALISED = (
    "iosApp/iosApp/Services/BirdoPQManager.swift",
    "iosApp/iosApp/Services/ConnectRefusal.swift",
    "iosApp/iosApp/Services/AppleSignInService.swift",
)

CLEAN = {
    "iosApp/iosApp/Fixture.swift": SWIFT_LF,
    "app/src/main/java/app/birdo/vpn/Fixture.kt": KOTLIN_LF,
    # Kotlin scripts (the Gradle build files) are Kotlin too.
    "settings.gradle.kts": KTS_LF,
    "app/build.gradle.kts": KTS_LF,
    # Not Swift or Kotlin: not this guard's business, whatever the line endings.
    "gradlew.bat": b"@rem fixture\r\n@echo off\r\n",
    "docs/notes.md": b"CRLF prose\r\n",
    # On the allow-list: CRLF is tolerated until its pull requests land.
    ALLOWED_SWIFT: SWIFT_LF.replace(b"\n", b"\r\n"),
    ALLOWED_KOTLIN: KOTLIN_LF.replace(b"\n", b"\r\n"),
}


def crlf(data: bytes) -> bytes:
    return data.replace(b"\n", b"\r\n")


def git(folder: str, *args: str) -> str:
    """git in a fixture, with the cleaned environment of the top of this file and no personal git settings."""
    env = {**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null"}
    return subprocess.run(["git", "-C", folder, *args], check=True, capture_output=True, encoding="utf-8",
                          env=env).stdout


class GuardTest(unittest.TestCase):
    def make_checkout(self, folder: str) -> None:
        git(folder, "init", "-q")
        top = git(folder, "rev-parse", "--show-toplevel").strip()
        self.assertTrue(os.path.samefile(top, folder), f"git works on {top}, not on the fixture: stopped before git add")

    def run_guard(self, changes: dict[str, bytes | None]) -> tuple[int, str]:
        files = dict(CLEAN)
        files.update(changes)
        with tempfile.TemporaryDirectory() as tmp:
            self.make_checkout(tmp)
            for path, content in files.items():
                if content is None:
                    continue
                full = os.path.join(tmp, path)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                with open(full, "wb") as f:
                    f.write(content)
            git(tmp, "-c", "core.autocrlf=false", "add", "--all", "--force")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = guard.main(["--root", tmp])
            return rc, out.getvalue()

    def assert_fails(self, changes: dict[str, bytes | None], *needles: str) -> str:
        rc, out = self.run_guard(changes)
        self.assertEqual(rc, 1, out)
        for needle in needles:
            self.assertIn(needle, out)
        return out

    def test_clean_tree_passes(self):
        rc, out = self.run_guard({})
        self.assertEqual(rc, 0, out)
        self.assertIn("ok:", out)
        self.assertNotIn("::error", out)

    def test_a_crlf_swift_file_not_on_the_allow_list_fails(self):
        self.assert_fails({"iosApp/iosApp/NewView.swift": crlf(SWIFT_LF)},
                          "::error file=iosApp/iosApp/NewView.swift",
                          "5 of 5 lines end in CRLF")

    def test_a_crlf_kotlin_file_not_on_the_allow_list_fails(self):
        self.assert_fails({"shared/src/commonMain/kotlin/Fixture.kt": crlf(KOTLIN_LF)},
                          "::error file=shared/src/commonMain/kotlin/Fixture.kt")

    def test_a_crlf_kotlin_script_fails(self):
        # build.gradle.kts and the other Gradle scripts are Kotlin: CRLF there
        # gives the same whole-file diffs as in a .kt file.
        self.assert_fails({"app/build.gradle.kts": crlf(KTS_LF)},
                          "::error file=app/build.gradle.kts", "3 of 3 lines end in CRLF")
        self.assert_fails({"settings.gradle.kts": crlf(KTS_LF)}, "::error file=settings.gradle.kts")

    def test_crlf_brought_back_into_a_normalised_file_fails(self):
        self.assert_fails({NORMALISED[0]: crlf(SWIFT_LF)}, f"::error file={NORMALISED[0]}")

    def test_one_crlf_line_in_an_lf_file_fails(self):
        mixed = SWIFT_LF.replace(b"let value = 1\n", b"let value = 1\r\n")
        self.assert_fails({"iosApp/iosApp/Fixture.swift": mixed}, "1 of 5 lines end in CRLF", "line=4")

    def test_a_lone_carriage_return_fails(self):
        self.assert_fails({"app/src/main/java/app/birdo/vpn/Fixture.kt": KOTLIN_LF.replace(b"val", b"\rval")},
                          "::error file=app/src/main/java/app/birdo/vpn/Fixture.kt", "carriage return")

    def test_every_finding_is_reported(self):
        out = self.assert_fails({
            "iosApp/iosApp/A.swift": crlf(SWIFT_LF),
            "iosApp/iosApp/B.swift": crlf(SWIFT_LF),
            "app/src/main/java/app/birdo/vpn/C.kt": crlf(KOTLIN_LF),
        })
        self.assertEqual(out.count("::error"), 3, out)

    def test_an_allow_listed_file_that_is_already_lf_only_warns(self):
        # Once a pull request normalises an allow-listed file the entry is stale.
        # That is a warning, not a failure: Lint Check also runs the BASE commit's
        # copy of this guard, whose allow-list may still name the file.
        rc, out = self.run_guard({ALLOWED_SWIFT: SWIFT_LF})
        self.assertEqual(rc, 0, out)
        self.assertIn(f"::warning file={ALLOWED_SWIFT}", out)

    def test_the_allow_list_shape(self):
        self.assertTrue(guard.ALLOWED_UNTIL_PRS_LAND, "ALLOWED_UNTIL_PRS_LAND is empty: drop it from the guard")
        for path, note in guard.ALLOWED_UNTIL_PRS_LAND.items():
            self.assertTrue(path.endswith((".swift", ".kt", ".kts")), path)
            self.assertRegex(note, r"#\d+", f"{path}: name the open pull request(s) that touch it")
        # MOBILE-KT-CRLF normalised the 43 pre-existing CRLF Kotlin files and
        # deleted their allow-list section. Every entry left waits on the open
        # pull requests its note names.
        self.assertFalse(hasattr(guard, "ALLOWED_PRE_EXISTING_KOTLIN"),
                         "ALLOWED_PRE_EXISTING_KOTLIN was emptied by MOBILE-KT-CRLF: delete it")
        self.assertEqual(guard.allowed(), set(guard.ALLOWED_UNTIL_PRS_LAND))
        for path in NORMALISED:
            self.assertNotIn(path, guard.allowed(), f"{path} was normalised by MR-2812 and must stay LF")

    def test_outside_a_checkout_it_stops_and_opens_no_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = os.path.join(tmp, "plain")
            os.makedirs(folder)
            with open(os.path.join(folder, "Plain.swift"), "wb") as f:
                f.write(crlf(SWIFT_LF))
            out, err = io.StringIO(), io.StringIO()
            # The ceiling: a checkout that happens to hold the temp folder does not count.
            with mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": os.path.realpath(tmp)}), \
                    mock.patch.object(guard, "open", create=True) as opened, \
                    mock.patch.object(guard, "check") as checked, \
                    contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                rc = guard.main(["--root", folder])
            self.assertEqual(rc, 2, out.getvalue())
            self.assertEqual(out.getvalue(), "")
            self.assertEqual(err.getvalue().count("\n"), 1, err.getvalue())
            self.assertIn("is not in a git checkout, so no file was read", err.getvalue())
            opened.assert_not_called()
            checked.assert_not_called()

    def test_from_a_folder_inside_the_checkout_only_its_tracked_files_are_read_and_all_of_them(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.make_checkout(tmp)
            os.makedirs(os.path.join(tmp, "docs"))
            for path, content in (("Top.swift", crlf(SWIFT_LF)), ("docs/notes.md", b"nothing here\n")):
                with open(os.path.join(tmp, path), "wb") as f:
                    f.write(content)
            git(tmp, "-c", "core.autocrlf=false", "add", "--all", "--force")
            with open(os.path.join(tmp, "docs", "Untracked.swift"), "wb") as f:
                f.write(crlf(SWIFT_LF))
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = guard.main(["--root", os.path.join(tmp, "docs")])
            self.assertEqual(rc, 1, out.getvalue())
            self.assertEqual(out.getvalue().count("::error"), 1, out.getvalue())
            self.assertIn("file=Top.swift,line=1", out.getvalue())

    def test_this_repository_passes(self):
        # The real tree, read from git's index the way CI reads it.
        if not os.path.exists(os.path.join(ROOT, ".git")):
            self.skipTest("not a git checkout")
        errors, warnings, read = guard.check(ROOT)
        self.assertEqual(errors, [])
        self.assertGreater(read, 400)
        self.assertTrue(all(re.match(r"::warning file=", w) for w in warnings), warnings)


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False, verbosity=1).result.wasSuccessful() else 1)
