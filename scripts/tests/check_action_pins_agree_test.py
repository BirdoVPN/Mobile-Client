#!/usr/bin/env python3
"""Self-test for scripts/check_action_pins_agree.py (MR-2857).

On this repository's own tree every check passes, so a check that could never
fail would look the same. These fixtures prove each failure the guard exists to
catch, the first one being the drift it was written for: a composite action
left on an older setup-go than the workflows.
Run: python3 scripts/tests/check_action_pins_agree_test.py
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import shutil
import tempfile
import textwrap
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
_spec = importlib.util.spec_from_file_location(
    "check_action_pins_agree", os.path.join(ROOT, "scripts", "check_action_pins_agree.py"))
guard = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(guard)

GO_OLD = "b7ad1dad31e06c5925ef5d2fc7ad053ef454303e"   # actions/setup-go v7.0.0
GO_NEW = "d8cbb8045d7f43706b9177cceb36c1f91a6644d5"   # actions/setup-go v7.1.0
CHECKOUT = "3d3c42e5aac5ba805825da76410c181273ba90b1"  # actions/checkout v7.0.1
CODEQL_A = "915412ff23e8" + "0" * 28
CODEQL_B = "33d7b85da1a0" + "0" * 28


class Repo:
    def __init__(self) -> None:
        self.root = tempfile.mkdtemp(prefix="pins-agree-")

    def write(self, rel: str, text: str) -> None:
        path = os.path.join(self.root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(textwrap.dedent(text))

    def run(self) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = guard.main(["--root", self.root])
        return rc, out.getvalue()

    def close(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)


def workflow(go_sha: str = GO_NEW, go_comment: str = "v7.1.0") -> str:
    return f"""\
        name: ci
        on: pull_request
        jobs:
          build:
            runs-on: ubuntu-24.04
            steps:
              - uses: actions/checkout@{CHECKOUT} # v7.0.1
              - name: Go
                uses: actions/setup-go@{go_sha} # {go_comment}
              - uses: ./.github/actions/native-libs
        """


def composite(go_sha: str, go_comment: str) -> str:
    return f"""\
        name: native-libs
        runs:
          using: composite
          steps:
            - uses: ./.github/actions/setup-ndk
            - name: Go
              uses: actions/setup-go@{go_sha} # {go_comment}
        """


class PinsAgreeTest(unittest.TestCase):
    def setUp(self) -> None:
        self.repo = Repo()

    def tearDown(self) -> None:
        self.repo.close()

    def test_one_pin_everywhere_passes(self) -> None:
        self.repo.write(".github/workflows/ci.yml", workflow())
        self.repo.write(".github/actions/native-libs/action.yml", composite(GO_NEW, "v7.1.0"))
        rc, out = self.repo.run()
        self.assertEqual(rc, 0, out)
        self.assertIn("ok: 3 action reference(s) to 2 action repositories", out)

    def test_composite_action_left_behind_fails(self) -> None:
        # MR-2857 itself: #704 moved the workflows to setup-go v7.1.0 and left
        # .github/actions/android-native-libs on v7.0.0.
        self.repo.write(".github/workflows/ci.yml", workflow())
        self.repo.write(".github/actions/native-libs/action.yml", composite(GO_OLD, "v7.0.0"))
        rc, out = self.repo.run()
        self.assertEqual(rc, 1, out)
        self.assertIn("actions/setup-go is pinned to 2 different SHAs", out)
        self.assertIn(f"{GO_OLD[:12]} # v7.0.0  .github/actions/native-libs/action.yml:7", out)
        self.assertIn(f"{GO_NEW[:12]} # v7.1.0  .github/workflows/ci.yml:9", out)

    def test_two_workflows_disagreeing_fails(self) -> None:
        self.repo.write(".github/workflows/a.yml", workflow())
        self.repo.write(".github/workflows/b.yaml", workflow(GO_OLD, "v7.0.0"))
        rc, out = self.repo.run()
        self.assertEqual(rc, 1, out)
        self.assertIn("actions/setup-go is pinned to 2 different SHAs", out)
        self.assertIn(".github/workflows/b.yaml:9", out)

    def test_sub_actions_of_one_repository_count_as_one(self) -> None:
        # codeql-action/analyze refuses a config written by a different init.
        self.repo.write(".github/workflows/codeql.yml", f"""\
            jobs:
              analyze:
                steps:
                  - uses: github/codeql-action/init@{CODEQL_A} # v4.39.5
                  - uses: github/codeql-action/analyze@{CODEQL_B} # v4.39.3
            """)
        rc, out = self.repo.run()
        self.assertEqual(rc, 1, out)
        self.assertIn("github/codeql-action is pinned to 2 different SHAs", out)

    def test_floating_tag_fails(self) -> None:
        self.repo.write(".github/workflows/ci.yml", workflow())
        self.repo.write(".github/actions/native-libs/action.yml", composite("v7", "floating"))
        rc, out = self.repo.run()
        self.assertEqual(rc, 1, out)
        self.assertIn("actions/setup-go@v7 is not pinned to a 40-hex commit SHA", out)

    def test_missing_version_comment_fails(self) -> None:
        self.repo.write(".github/workflows/ci.yml", f"""\
            jobs:
              build:
                steps:
                  - uses: actions/checkout@{CHECKOUT}
            """)
        rc, out = self.repo.run()
        self.assertEqual(rc, 1, out)
        self.assertIn("has no '# <version>' comment", out)

    def test_one_sha_with_two_comments_fails(self) -> None:
        self.repo.write(".github/workflows/ci.yml", workflow())
        self.repo.write(".github/actions/native-libs/action.yml", composite(GO_NEW, "v7.0.0"))
        rc, out = self.repo.run()
        self.assertEqual(rc, 1, out)
        self.assertIn("carries 2 different version comments (v7.0.0, v7.1.0)", out)

    def test_quoted_reference_is_read(self) -> None:
        self.repo.write(".github/workflows/ci.yml", workflow())
        self.repo.write(".github/actions/native-libs/action.yml", f"""\
            runs:
              using: composite
              steps:
                - uses: "actions/setup-go@{GO_OLD}" # v7.0.0
            """)
        rc, out = self.repo.run()
        self.assertEqual(rc, 1, out)
        self.assertIn("actions/setup-go is pinned to 2 different SHAs", out)

    def test_flow_style_reference_is_read(self) -> None:
        # MR-2882: a step written as a YAML flow mapping is a step like any other.
        for step in (f"- {{name: Go, uses: actions/setup-go@{GO_OLD}}} # v7.0.0",
                     f"- {{uses: actions/setup-go@{GO_OLD}, with: {{go-version: '1.25'}}}}  # v7.0.0",
                     f"- {{ uses: \"actions/setup-go@{GO_OLD}\" }} # v7.0.0"):
            with self.subTest(step=step):
                self.repo.write(".github/workflows/ci.yml", workflow())
                self.repo.write(".github/actions/native-libs/action.yml",
                                "runs:\n  using: composite\n  steps:\n    " + step + "\n")
                rc, out = self.repo.run()
                self.assertEqual(rc, 1, out)
                self.assertIn("actions/setup-go is pinned to 2 different SHAs", out)
                self.assertIn(f"{GO_OLD[:12]} # v7.0.0  .github/actions/native-libs/action.yml:4", out)

    def test_quoted_key_is_read(self) -> None:
        # MR-2882: "uses": and 'uses': are the key uses:, and so is uses :.
        for key in ('"uses":', "'uses':", "uses :"):
            with self.subTest(key=key):
                self.repo.write(".github/workflows/ci.yml", workflow())
                self.repo.write(".github/actions/native-libs/action.yml",
                                f"runs:\n  using: composite\n  steps:\n    - {key} actions/setup-go@{GO_OLD} # v7.0.0\n")
                rc, out = self.repo.run()
                self.assertEqual(rc, 1, out)
                self.assertIn("actions/setup-go is pinned to 2 different SHAs", out)

    def test_flow_style_floating_tag_and_missing_comment_fail(self) -> None:
        self.repo.write(".github/workflows/ci.yml", workflow().replace(
            "      - uses: ./.github/actions/native-libs\n",
            "      - {uses: actions/cache@v5}\n"
            f"              - {{\"uses\": actions/checkout@{CHECKOUT}}}\n"))
        rc, out = self.repo.run()
        self.assertEqual(rc, 1, out)
        self.assertIn("actions/cache@v5 is not pinned to a 40-hex commit SHA", out)
        self.assertIn(f".github/workflows/ci.yml:11: actions/checkout@{CHECKOUT[:12]} has no '# <version>' comment", out)

    def test_uses_in_a_comment_or_a_string_is_not_a_step(self) -> None:
        self.repo.write(".github/workflows/ci.yml", workflow() + (
            "              # a flow step looks like - {uses: actions/cache@v5}\n"
            "              - run: echo \"{uses: actions/cache@v5}\"  # {uses: actions/cache@v4}\n"))
        rc, out = self.repo.run()
        self.assertEqual(rc, 0, out)

    def test_local_and_docker_references_are_skipped(self) -> None:
        self.repo.write(".github/workflows/ci.yml", workflow())
        self.repo.write(".github/actions/native-libs/action.yml", """\
            runs:
              using: composite
              steps:
                - uses: ./.github/actions/setup-ndk
                - uses: docker://alpine:3.20
            """)
        rc, out = self.repo.run()
        self.assertEqual(rc, 0, out)

    def test_no_references_at_all_fails(self) -> None:
        self.repo.write(".github/workflows/ci.yml", "jobs: {}\n")
        rc, out = self.repo.run()
        self.assertEqual(rc, 1, out)
        self.assertIn("found no action references at all", out)

    def test_lint_check_runs_the_base_copy_and_the_shell_self_test(self) -> None:
        # MR-2881: as with the dependency-verification guard, Lint Check runs
        # this guard as the pull request's BASE commit has it, as well as the
        # pull request's own copy, so a pull request cannot loosen it.
        # MR-2882: check-action-pins.sh's self-test runs before the live check.
        with open(os.path.join(ROOT, ".github", "workflows", "android-ci.yml"), encoding="utf-8") as fh:
            steps = fh.read().split("\n      - name: ")
        named = {step.split("\n", 1)[0]: step for step in steps[1:]}
        agree = named.get("Every action has one pin, in workflows and composite actions", "")
        for needle in ("BASE_SHA: ${{ github.event.pull_request.base.sha }}",
                       'git fetch --quiet --depth=1 origin "$BASE_SHA"',
                       'git show "$BASE_SHA:$guard" > "$RUNNER_TEMP/base-pins-agree.py"',
                       'python3 -I "$RUNNER_TEMP/base-pins-agree.py" --root . || rc=1',
                       "python3 scripts/tests/check_action_pins_agree_test.py",
                       'python3 -I "$guard" --root . || rc=1',
                       'exit "$rc"'):
            self.assertTrue(needle in agree, f"the one-pin step lacks: {needle}")
        live = named.get("Action pin comments match their SHAs", "")
        self.assertTrue("bash scripts/tests/check-action-pins-test.sh" in live,
                        "the pin-comment step does not run scripts/tests/check-action-pins-test.sh")

    def test_this_repository_passes(self) -> None:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = guard.main(["--root", ROOT])
        self.assertEqual(rc, 0, out.getvalue())


if __name__ == "__main__":
    unittest.main(verbosity=2)
