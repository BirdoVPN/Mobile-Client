#!/usr/bin/env python3
"""Self-test for scripts/repo_files.py, and for the two checks that take their list from it.

check_pq_docs.sh and check-cert-pins.sh find nothing on a clean tree, so a list
that misses a file would look the same as a clean one. Every case makes its own
small repository in a temporary folder.

Run: python3 scripts/tests/repo_files_test.py
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
from repo_files import NotListed, repo_files  # noqa: E402

HELPER = os.path.join(ROOT, "scripts", "repo_files.py")
BASH = shutil.which("bash") or "bash"
CLEAN_ENV = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
# Joined here, so that check_pq_docs.sh does not find it in this file.
WRONG_CLAIM = "The build is CLEAN" + "-only."


class SmallRepository(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.outer = os.path.realpath(self.temp.name)
        self.root = os.path.join(self.outer, "repo")
        os.mkdir(self.root)

    def write(self, name: str, text: str = "text\n", root: str | None = None) -> None:
        path = os.path.join(root or self.root, *name.split("/"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)

    def copy(self, *names: str) -> None:
        for name in names:
            target = os.path.join(self.root, *name.split("/"))
            os.makedirs(os.path.dirname(target), exist_ok=True)
            shutil.copyfile(os.path.join(ROOT, *name.split("/")), target)

    def git(self, *args: str, root: str | None = None) -> None:
        subprocess.run(["git", "-C", root or self.root, "-c", "core.autocrlf=false", *args],
                       check=True, capture_output=True, env=CLEAN_ENV)

    def checkout(self) -> None:
        """Every file that is there now becomes tracked; names with ".local." and out/ become ignored."""
        self.write(".gitignore", "*.local.*\n/out/\n")
        self.git("init", "-q")
        self.git("add", "-A")

    def bash(self, script: str, *args: str) -> tuple[int, str]:
        done = subprocess.run([BASH, script, *args], cwd=self.root, env=CLEAN_ENV, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        return done.returncode, done.stdout.decode("utf-8", "replace")


class TheList(SmallRepository):
    def test_tracked_and_new_files_but_no_ignored_deleted_or_linked_one(self):
        self.write("a.txt")
        self.write("sub/b c.txt")
        self.write("gone.txt")
        self.checkout()
        self.write("new/file.md")
        self.write("settings.local.json")
        self.write("out/built.json")
        os.remove(os.path.join(self.root, "gone.txt"))
        try:
            os.symlink(os.path.join(self.root, "a.txt"), os.path.join(self.root, "link.txt"))
        except OSError:
            pass  # Windows without the right to make links
        self.assertEqual(repo_files(self.root), [".gitignore", "a.txt", "new/file.md", "sub/b c.txt"])

    def test_a_folder_named_in_skip_is_left_out_at_every_depth_and_a_file_of_that_name_is_not(self):
        for name in ("build/x.txt", "sub/build/y.txt", "sub/build.txt", "docs/build"):
            self.write(name)
        self.assertEqual(repo_files(self.root, ["build"]), ["docs/build", "sub/build.txt"])
        self.checkout()
        self.assertEqual(repo_files(self.root, ["build"]), [".gitignore", "docs/build", "sub/build.txt"])

    def test_an_unpacked_archive_is_read_whole_also_inside_another_repository(self):
        self.write("a.txt")
        self.write("sub/b.local.txt")
        self.write(".gitignore", "repo/\n", root=self.outer)
        self.git("init", "-q", root=self.outer)
        self.assertEqual(repo_files(self.root), ["a.txt", "sub/b.local.txt"])

    def test_a_checkout_that_git_cannot_list_is_an_error_and_no_empty_list(self):
        self.write("a.txt")
        self.git("init", "-q", root=self.outer)
        self.write(".git", "gitdir: nowhere\n")
        with self.assertRaises(NotListed):
            repo_files(self.root)
        os.remove(os.path.join(self.root, ".git"))
        os.mkdir(os.path.join(self.root, ".git"))  # git would look further up from here
        with self.assertRaises(NotListed):
            repo_files(self.root)
        done = subprocess.run([sys.executable, "-B", HELPER, self.root], capture_output=True, env=CLEAN_ENV)
        self.assertEqual((done.returncode, done.stdout), (2, b""))
        self.assertIn(b"could not be listed", done.stderr)

    def test_a_checkout_of_another_owner_is_listed_too(self):
        self.write("a.txt")
        self.checkout()
        env = dict(CLEAN_ENV, GIT_TEST_ASSUME_DIFFERENT_OWNER="1")  # git's own switch for this case
        done = subprocess.run([sys.executable, "-B", HELPER, self.root], capture_output=True, env=env)
        self.assertEqual((done.returncode, done.stdout), (0, b".gitignore\0a.txt\0"))

    def test_the_variables_of_a_git_hook_do_not_change_the_answer(self):
        self.write("a.txt")
        self.checkout()
        other = os.path.join(self.outer, "other")
        self.write("wrong.txt", root=other)
        self.git("init", "-q", root=other)
        env = dict(CLEAN_ENV, GIT_DIR=os.path.join(other, ".git"), GIT_WORK_TREE=other)
        done = subprocess.run([sys.executable, "-B", HELPER, self.root], capture_output=True, env=env)
        self.assertEqual((done.returncode, done.stdout), (0, b".gitignore\0a.txt\0"))


class PqDocs(SmallRepository):
    def setUp(self):
        super().setUp()
        self.copy("scripts/check_pq_docs.sh", "scripts/repo_files.py")
        self.checkout()

    def test_an_ignored_file_is_not_read(self):
        self.write("notes.local.md", WRONG_CLAIM)
        code, out = self.bash("scripts/check_pq_docs.sh")
        self.assertEqual(code, 0, out)
        self.assertNotIn("notes.local.md", out)

    def test_a_new_file_that_is_not_staged_is_found(self):
        self.write("docs/new page.md", WRONG_CLAIM)
        code, out = self.bash("scripts/check_pq_docs.sh")
        self.assertEqual(code, 1, out)
        self.assertIn("docs/new page.md:1:", out)

    def test_no_list_means_no_pass(self):
        shutil.move(os.path.join(self.root, ".git"), os.path.join(self.outer, "moved"))
        self.write(".git", "gitdir: nowhere\n")
        code, out = self.bash("scripts/check_pq_docs.sh")
        self.assertEqual(code, 1, out)
        self.assertIn("nothing was checked", out)


class CertPins(SmallRepository):
    """The sweep for files that hold a pin and that no extractor reads (check-cert-pins.sh --offline, check 2)."""

    def setUp(self):
        super().setUp()
        with open(os.path.join(ROOT, "third_party", "cert-pins.json"), encoding="utf-8") as f:
            hosts = json.load(f)["hosts"]
        self.pins = [pin["hash"] for host in hosts.values() for pin in host["pins"]]
        holders = []
        for name in repo_files(ROOT, ["third_party", "scripts"]):
            with open(os.path.join(ROOT, name), encoding="utf-8", errors="ignore") as f:
                text = f.read()
            if any(pin in text for pin in self.pins):
                holders.append(name)
        self.assertTrue(holders, "no file of this repository holds a pin")
        self.copy("scripts/check-cert-pins.sh", "scripts/repo_files.py", "third_party/cert-pins.json", *holders)
        self.checkout()

    def sweep(self) -> tuple[int, str]:
        return self.bash("scripts/check-cert-pins.sh", "--offline")

    def test_an_ignored_file_is_not_read(self):
        self.write("settings.local.json", self.pins[0])
        _, out = self.sweep()
        self.assertIn("ok    sweep:", out)
        self.assertNotIn("settings.local.json", out)

    def test_a_new_file_that_is_not_staged_is_found(self):
        self.write("notes/new.md", self.pins[0])
        code, out = self.sweep()
        self.assertEqual(code, 1, out)
        self.assertRegex(out, r"FAIL  notes[/\\]new\.md: contains 1 known")


if __name__ == "__main__":
    unittest.main()
