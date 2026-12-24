#!/usr/bin/env python3
"""Self-test for scripts/check_no_internal_ids.py (MR-2959).

On a pull request that adds no internal handle the guard has nothing to find,
so a guard that could never fail would look the same. Each fixture puts a
handle into a tracked text file and must fail; the fixture checkout it starts
from (text that comes close without being one, and a binary file) must pass.
Outside a checkout the guard must stop without opening a file. The handles are
put together here at run time from made-up hex digits, so this file never
holds one itself.
Run: python3 scripts/tests/check_no_internal_ids_test.py
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import os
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
    "check_no_internal_ids", os.path.join(ROOT, "scripts", "check_no_internal_ids.py"))
guard = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(guard)

PREFIX = "vpn" + "-"
HANDLE = PREFIX + "0f"       # a made-up handle: the prefix and two hex digits
OTHER = PREFIX + "a7"

CLEAN = {
    "app/src/main/java/app/birdo/vpn/Fixture.kt":
        b"package app.birdo.vpn\n\n// Review round 2 (#687): nothing here names anyone.\nclass Fixture\n",
    "iosApp/iosApp/Fixture.swift": b"import Foundation\n\n/// MR-2524 review F1 (2026-11-25).\nstruct Fixture {}\n",
    # Close, but not a handle: no word boundary before or after it, a digit
    # that is not hex, upper case, three hex digits, or the prefix alone.
    "docs/near-misses.md": ("open" + HANDLE + " " + HANDLE + "x " + PREFIX + "0g " + HANDLE.upper() + " "
                            + PREFIX + "0fa " + PREFIX + " app.birdo.vpn birdo-vpn\n").encode(),
    # Binary, as git counts it (a NUL in the first 8000 bytes): skipped.
    "store-assets/fixture.png": b"\x89PNG\r\n\x1a\n\0\0\0" + HANDLE.encode() + b"\0",
}


def git(folder: str, *args: str) -> str:
    """git in a fixture, with the cleaned environment of the top of this file and no personal git settings."""
    env = {**os.environ, "GIT_CONFIG_GLOBAL": "/dev/null"}
    return subprocess.run(["git", "-C", folder, *args], check=True, capture_output=True, encoding="utf-8",
                          env=env).stdout


def write(folder: str, files: dict[str, bytes]) -> None:
    for path, content in files.items():
        full = os.path.join(folder, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "wb") as f:
            f.write(content)


class GuardTest(unittest.TestCase):
    def make_checkout(self, folder: str) -> None:
        git(folder, "init", "-q")
        top = git(folder, "rev-parse", "--show-toplevel").strip()
        self.assertTrue(os.path.samefile(top, folder), f"git works on {top}, not on the fixture: stopped before git add")

    def run_guard(self, changes: dict[str, bytes]) -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as tmp:
            self.make_checkout(tmp)
            write(tmp, {**CLEAN, **changes})
            git(tmp, "add", "--all", "--force")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = guard.main(["--root", tmp])
            return rc, out.getvalue()

    def assert_fails(self, changes: dict[str, bytes], *needles: str) -> str:
        rc, out = self.run_guard(changes)
        self.assertEqual(rc, 1, out)
        for needle in needles:
            self.assertIn(needle, out)
        for handle in (HANDLE, OTHER):
            self.assertNotIn(handle, out, "the log must not repeat the handle")
        return out

    def test_clean_tree_passes(self):
        rc, out = self.run_guard({})
        self.assertEqual(rc, 0, out)
        self.assertIn("ok: no internal handle in 3 tracked text files (1 binary files skipped)", out)
        self.assertNotIn("::error", out)

    def test_a_handle_in_a_kotlin_comment_fails(self):
        self.assert_fails({"app/src/test/java/app/birdo/vpn/FixtureTest.kt":
                           f"package app.birdo.vpn\n\n// ── {HANDLE} review M1: a fixture ──\nclass FixtureTest\n".encode()},
                          "::error file=app/src/test/java/app/birdo/vpn/FixtureTest.kt,line=3::")

    def test_a_handle_in_a_swift_doc_comment_fails(self):
        self.assert_fails({"iosApp/iosApp/Fixture.swift":
                           f"import Foundation\n\n/// configuration and report it ({HANDLE} review).\n".encode()},
                          "::error file=iosApp/iosApp/Fixture.swift,line=3::")

    def test_a_possessive_or_hyphenated_handle_fails(self):
        out = self.assert_fails({"docs/a.md": f"{HANDLE}'s decision\n".encode(),
                                 "docs/b.md": f"see {HANDLE}-review\n".encode()})
        self.assertEqual(out.count("::error"), 2, out)

    def test_a_handle_in_a_shell_comment_or_a_workflow_fails(self):
        out = self.assert_fails({".github/scripts/fixture.sh": f"#!/usr/bin/env bash\n# Review fold ({HANDLE} on #1)\n".encode(),
                                 ".github/workflows/fixture.yml": f"name: x\n# {OTHER}\n".encode()},
                                "::error file=.github/scripts/fixture.sh,line=2::",
                                "::error file=.github/workflows/fixture.yml,line=2::")
        self.assertEqual(out.count("::error"), 2, out)

    def test_a_handle_on_the_first_or_last_line_without_a_newline_fails(self):
        self.assert_fails({"docs/first.md": f"{HANDLE} first".encode()}, "::error file=docs/first.md,line=1::")
        self.assert_fails({"docs/last.md": f"one\ntwo\n({OTHER})".encode()}, "::error file=docs/last.md,line=3::")

    def test_every_handle_is_reported(self):
        out = self.assert_fails({"docs/many.md": f"{HANDLE} and {OTHER}\n\n{HANDLE}\n".encode()})
        self.assertEqual(out.count("::error"), 3, out)
        self.assertIn("3 internal handle(s)", out)

    def test_the_git_index_is_read_not_the_working_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.make_checkout(tmp)
            write(tmp, {"staged.md": f"({HANDLE})\n".encode()})
            git(tmp, "add", "staged.md")
            write(tmp, {"staged.md": b"clean in the working tree only\n", "untracked.md": f"({OTHER})\n".encode()})
            errors, read, _skipped = guard.check(tmp)
            self.assertEqual(read, 1)
            self.assertEqual(len(errors), 1, errors)
            self.assertIn("file=staged.md,line=1", errors[0])

    def test_outside_a_checkout_it_stops_and_opens_no_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = os.path.join(tmp, "plain")
            write(folder, {"notes.md": f"({HANDLE})\n".encode()})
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

    def test_from_a_folder_inside_the_checkout_the_whole_checkout_is_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.make_checkout(tmp)
            write(tmp, {"top.md": f"({HANDLE})\n".encode(), "docs/clean.md": b"nothing here\n"})
            git(tmp, "add", "--all", "--force")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = guard.main(["--root", os.path.join(tmp, "docs")])
            self.assertEqual(rc, 1, out.getvalue())
            self.assertIn("::error file=top.md,line=1::", out.getvalue())

    def test_this_repository_passes(self):
        # The real tree, read from git's index the way CI reads it.
        if not os.path.exists(os.path.join(ROOT, ".git")):
            self.skipTest("not a git checkout")
        errors, read, _skipped = guard.check(ROOT)
        self.assertEqual(errors, [], "\n".join(errors))
        self.assertGreater(read, 400)


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False, verbosity=1).result.wasSuccessful() else 1)
