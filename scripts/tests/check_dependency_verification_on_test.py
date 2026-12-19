#!/usr/bin/env python3
"""Self-test for scripts/check_dependency_verification_on.py (MR-2434).

On a pull request that leaves verification alone the guard has nothing to
find, so a guard that could never fail would look the same. Each fixture turns
verification off one way Gradle accepts and must fail; the tree it starts from
(this repository's shapes: the baseline-profile line, the writer workflow,
#646's retry properties, comments that name the flags) must pass. The fixtures
are small git checkouts; outside a checkout the guard must stop without opening
a file.
Run: python3 scripts/tests/check_dependency_verification_on_test.py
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
    "check_dependency_verification_on", os.path.join(ROOT, "scripts", "check_dependency_verification_on.py"))
guard = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(guard)

BASELINE_LINE = "./gradlew :app:generateReleaseBaselineProfile --no-daemon --dependency-verification lenient \\"

CLEAN = {
    "gradle/verification-metadata.xml": "<verification-metadata/>\n",
    "gradle.properties": (
        "# Never org.gradle.dependency.verification=off here.\n"
        "org.gradle.jvmargs=-Xmx4g -Dfile.encoding=UTF-8\n"
        "org.gradle.dependency.verification.console=verbose\n"),
    ".github/workflows/android-ci.yml": (
        "jobs:\n  lint:\n    steps:\n"
        "      # Do not answer a failure with --dependency-verification off.\n"
        "      - run: ./gradlew lintDebug\n"
        "      - run: ./gradlew help | grep -F BUILD\n"
        "      - run: grep -F -- '-F' notes.txt\n"),
    ".github/workflows/baseline-profile.yml": (
        "jobs:\n  record:\n    steps:\n"
        "      # --dependency-verification lenient (MR-1794): see the step.\n"
        "      - run: |\n"
        f"          {BASELINE_LINE}\n"
        "            -Dorg.gradle.internal.repository.max.tentatives=8 \\\n"
        "            -Dorg.gradle.internal.repository.initial.backoff=2000\n"),
    ".github/workflows/gradle-verification-metadata.yml": (
        "jobs:\n  linux:\n    steps:\n"
        "      - run: ./gradlew --write-verification-metadata sha256 help lintDebug\n"),
    "app/build.gradle.kts": "// Never disableDependencyVerification() here.\nplugins { id(\"com.android.application\") }\n",
    "BUILD-INSTRUCTIONS.md": "Run with `--dependency-verification lenient` on a managed device; never `-F off`.\n",
}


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

    def run_guard(self, changes: dict[str, str | None]) -> tuple[int, str]:
        files = dict(CLEAN)
        files.update(changes)
        with tempfile.TemporaryDirectory() as tmp:
            self.make_checkout(tmp)
            for path, content in files.items():
                if content is None:
                    continue
                full = os.path.join(tmp, path)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                with open(full, "w", encoding="utf-8", newline="\n") as f:
                    f.write(content)
            git(tmp, "-c", "core.autocrlf=false", "add", "--all", "--force")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = guard.main(["--root", tmp])
            return rc, out.getvalue()

    def assert_fails(self, changes: dict[str, str | None], *needles: str) -> str:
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

    def test_retry_properties_from_646_pass(self):
        # Mobile #646 adds these to gradle.properties: other Gradle properties,
        # system properties included, are not this guard's business.
        rc, out = self.run_guard({"gradle.properties": CLEAN["gradle.properties"] + (
            "systemProp.org.gradle.internal.repository.max.tentatives=8\n"
            "systemProp.org.gradle.internal.repository.initial.backoff=2000\n")})
        self.assertEqual(rc, 0, out)

    def test_missing_metadata_fails(self):
        self.assert_fails({"gradle/verification-metadata.xml": None},
                          "::error file=gradle/verification-metadata.xml::gradle/verification-metadata.xml is missing")

    def test_property_in_gradle_properties_fails(self):
        for line in ("org.gradle.dependency.verification=lenient",
                     "org.gradle.dependency.verification = off",
                     "org.gradle.dependency.verification:off",
                     "systemProp.org.gradle.dependency.verification=off",
                     "  org.gradle.dependency\\.verification=off",
                     "org.gradle.dependency.verificatio\\u006e=off",
                     "org.gradle.dependency.verifi\\\n    cation=off",
                     "org.gradle.jvmargs=-Xmx2g \\\n#-Dorg.gradle.dependency.verification=off"):
            with self.subTest(line=line):
                self.assert_fails({"gradle.properties": CLEAN["gradle.properties"] + line + "\n"},
                                  "gradle.properties:4 sets org.gradle.dependency.verification")

    def test_property_in_any_gradle_properties_fails(self):
        self.assert_fails({"app/gradle.properties": "org.gradle.dependency.verification=off\n"},
                          "app/gradle.properties:1 sets org.gradle.dependency.verification")

    def test_property_value_is_never_printed(self):
        out = self.assert_fails({"gradle.properties": "org.gradle.dependency.verification=lenient-VALUE-MARKER\n"})
        self.assertNotIn("VALUE-MARKER", out)

    def test_commented_property_passes(self):
        rc, out = self.run_guard({"gradle.properties": "! org.gradle.dependency.verification=off\n"})
        self.assertEqual(rc, 0, out)

    def test_system_property_on_a_command_line_fails(self):
        self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                           + "    env:\n      GRADLE_OPTS: -Dorg.gradle.dependency.verification=off\n"},
                          "android-ci.yml:9 sets org.gradle.dependency.verification")

    def test_mode_flag_in_a_workflow_fails(self):
        for run in ("./gradlew lintDebug --dependency-verification off",
                    "./gradlew --dependency-verification=lenient testDebugUnitTest",
                    './gradlew --dependency-verification "$MODE" assembleDebug'):
            with self.subTest(run=run):
                self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                                   + f"      - run: {run}\n"},
                                  "android-ci.yml:8 passes --dependency-verification")

    def test_mode_flag_in_a_script_fails(self):
        self.assert_fails({"scripts/build.sh": "#!/bin/bash\nset -e\n./gradlew assembleRelease --dependency-verification off\n"},
                          "scripts/build.sh:3 passes --dependency-verification")

    def test_short_flags_on_a_gradle_command_fail(self):
        for run in ("./gradlew -F off lintDebug",
                    "./gradlew -Foff lintDebug",
                    "./gradlew lintDebug \\\n          -F lenient",
                    "gradle -M sha256 help",
                    "./gradlew.bat -F=off help",
                    "bash .github/scripts/gradlew-offline-first.sh -F off lintDebug",
                    "bash .github/scripts/gradlew-retry-transient.sh -M sha256 help"):
            with self.subTest(run=run):
                self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                                   + f"      - run: |\n          {run}\n"},
                                  "passes -F (--dependency-verification) or -M")

    def test_short_flag_through_a_variable_fails(self):
        # MR-2879: the flag is held by a variable and only the variable's name
        # is on the Gradle command.
        ci = CLEAN[".github/workflows/android-ci.yml"]
        with_env = ci.replace("jobs:\n", "env:\n  VERIFY: -F off\njobs:\n", 1)
        cases = {
            "workflow env": {".github/workflows/android-ci.yml": with_env + "      - run: ./gradlew $VERIFY lintDebug\n"},
            "expression": {".github/workflows/android-ci.yml": with_env
                           + "      - run: ./gradlew ${{ env.VERIFY }} lintDebug\n"},
            "expression with a default": {".github/workflows/android-ci.yml": with_env
                                          + "      - run: ./gradlew ${{ env.VERIFY || 'help' }} lintDebug\n"},
            "step env, quoted": {".github/workflows/android-ci.yml": ci
                                 + "      - env:\n          VERIFY: \"-Foff\"\n        run: ./gradlew $VERIFY help\n"},
            "block scalar (RELEASE_FLAGS' shape)": {".github/workflows/android-ci.yml": ci.replace(
                "jobs:\n", "env:\n  VERIFY: >-\n    -PbirdoSigningCertFingerprint=00:00\n    -F off\njobs:\n", 1)
                + "      - run: ./gradlew assembleRelease $VERIFY\n"},
            "shell variable": {"scripts/build.sh": "#!/bin/bash\nVERIFY=\"lintDebug -F off\"\n./gradlew $VERIFY\n"},
            "exported elsewhere": {
                "scripts/env.sh": "export VERIFY='-M sha256'\n",
                ".github/workflows/android-ci.yml": ci
                + "      - run: bash .github/scripts/gradlew-offline-first.sh ${VERIFY} help\n"},
            "GITHUB_ENV": {".github/workflows/android-ci.yml": ci
                           + "      - run: echo \"VERIFY=lintDebug -F off\" >> \"$GITHUB_ENV\"\n"
                           + "      - run: ./gradlew ${{ env.VERIFY }}\n"},
            "copied into another variable": {
                "scripts/build.sh": "#!/bin/bash\nA=\"-F off\"\nVERIFY=\"$A help\"\n./gradlew $VERIFY\n"},
        }
        for name, changes in cases.items():
            with self.subTest(case=name):
                self.assert_fails(changes, "expands $VERIFY on a Gradle command")
        out = self.assert_fails(cases["workflow env"], "set at .github/workflows/android-ci.yml:2")
        self.assertIn("android-ci.yml:10 expands $VERIFY", out)
        out = self.assert_fails({"scripts/build.sh": "#!/bin/bash\nVERIFY='-F VALUE-MARKER'\n./gradlew $VERIFY\n"})
        self.assertNotIn("VALUE-MARKER", out)

    def test_short_flag_through_a_bash_array_fails(self):
        # MR-2879: the flag is an element of a bash array expanded on the
        # Gradle command.
        scripts = {
            "one line": "ARGS=(-F off); ./gradlew \"${ARGS[@]}\" lintDebug\n",
            "over several lines": "ARGS=(\n  lintDebug\n  -F off\n)\n./gradlew \"${ARGS[@]}\"\n",
            "appended": "ARGS=(help)\nARGS+=(-M sha256)\n./gradlew \"${ARGS[@]}\"\n",
            "local, quoted elements": "f() {\n  local -a args=(\"-F\" \"off\")\n  ./gradlew \"${args[*]}\" help\n}\n",
            "one element": "ARGS[1]=-F\n./gradlew \"${ARGS[@]}\" off help\n",
            "through the retry wrapper": "ARGS=(-F off)\nbash .github/scripts/gradlew-retry-transient.sh \"${ARGS[@]}\" help\n",
        }
        for name, body in scripts.items():
            with self.subTest(case=name):
                self.assert_fails({"scripts/build.sh": "#!/bin/bash\nset -e\n" + body}, "on a Gradle command")
        self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                           + "      - run: |\n          ARGS=(\n            -F off\n          )\n"
                           + "          ./gradlew \"${ARGS[@]}\" lintDebug\n"},
                          "android-ci.yml:12 expands $ARGS on a Gradle command", "set at .github/workflows/android-ci.yml:9")

    def test_shell_quoting_inside_a_property_or_flag_fails(self):
        # MR-2879: the shell removes quotes and backslashes before Gradle sees
        # the word, so -Dorg.gradle.dependency."verification"=off is the
        # property.
        ci = CLEAN[".github/workflows/android-ci.yml"]
        for run, needle in (
                ('./gradlew -Dorg.gradle.dependency."verification"=off lintDebug', "sets org.gradle.dependency.verification"),
                ("./gradlew \"-Dorg.gradle.dependency.verifi\"cation=off lintDebug", "sets org.gradle.dependency.verification"),
                ("./gradlew -Dorg.gradle.dependency.\\verification=off lintDebug", "sets org.gradle.dependency.verification"),
                ("./gradlew --dependency-\"verification\" off lintDebug", "passes --dependency-verification"),
                ("./gradlew --write-verification-'metadata' sha256 help", "passes --write-verification-metadata outside"),
                ('./gradlew -"F" off lintDebug', "passes -F (--dependency-verification) or -M"),
                ("./gradlew \\-M sha256 help", "passes -F (--dependency-verification) or -M")):
            with self.subTest(run=run):
                self.assert_fails({".github/workflows/android-ci.yml": ci + f"      - run: {run}\n"},
                                  f"android-ci.yml:8 {needle}")
        self.assert_fails({".github/workflows/android-ci.yml": ci
                           + "    env:\n      GRADLE_OPTS: -Dorg.gradle.dependency.\"verification\"=off\n"},
                          "android-ci.yml:9 sets org.gradle.dependency.verification")
        self.assert_fails({"scripts/env.sh": "export JAVA_OPTS='-Dorg.gradle.'dependency.verification=off\n"},
                          "scripts/env.sh:1 sets org.gradle.dependency.verification")

    def test_variables_without_the_flags_pass(self):
        # What the repository does today: RELEASE_FLAGS (a block scalar of -P
        # flags), a task array, a path variable; and -F kept for grep.
        ci = CLEAN[".github/workflows/android-ci.yml"].replace(
            "jobs:\n", "env:\n  RELEASE_FLAGS: >-\n    -PbirdoSigningCertFingerprint=00:00\n    -PplayBuild=true\n"
            "  GREP_ARGS: -F -x\njobs:\n", 1)
        rc, out = self.run_guard({
            ".github/workflows/android-ci.yml": ci
            + "      - run: ./gradlew assembleRelease $RELEASE_FLAGS ${{ env.RELEASE_FLAGS }}\n"
            + "      - run: grep $GREP_ARGS BUILD out.log\n"
            + "      - run: |\n          init=\"$RUNNER_TEMP/init.gradle\"\n"
            + "          TASKS=(lintDebug testDebugUnitTest)\n"
            + "          ./gradlew --init-script \"$init\" \"${TASKS[@]}\" 'help'\n",
            "scripts/find.sh": "#!/bin/bash\nPATTERN=(-F -e 'BUILD')\ngrep \"${PATTERN[@]}\" out.log\n"})
        self.assertEqual(rc, 0, out)

    def test_a_variable_is_read_where_it_is_seen(self):
        # Shapes the real tree has: a variable holding what grep -F printed, a
        # script's own variable (here an array of grep flags) and a same-named
        # one in another script, a job name: (not an environment variable),
        # and $name in a Kotlin string.
        rc, out = self.run_guard({
            "scripts/pins.sh": "#!/bin/bash\nentry=$(grep -F '@' pins.txt)\nref=${entry%% *}\n"
            "repo=(-F \"${ref%@*}\")\ngrep \"${repo[@]}\" log.txt\n",
            "scripts/cache-test.sh": "#!/bin/bash\nrepo=\"$case_dir/repo\"\n./gradlew -p \"$repo\" help\n",
            ".github/workflows/release.yml": "jobs:\n  create:\n    name: Create -M ${{ inputs.version }}\n"
            "    steps:\n      - run: ./gradlew help\n",
            "app/src/test/kotlin/A.kt": "val ok = listOf(\"a\").all { name -> \"./gradlew\" !in \"$name\" }\n"})
        self.assertEqual(rc, 0, out)

    def test_short_flag_as_a_variable_default_fails(self):
        # ${NAME:-WORD} yields WORD when NAME is unset or empty.
        for body, needle in (("./gradlew ${VERIFY:--F off} lintDebug\n", "build.sh:2 passes -F"),
                             ("./gradlew ${VERIFY:=-M} sha256 help\n", "build.sh:2 passes -F"),
                             ("ARGS=${MODE:--F}\n./gradlew $ARGS off lintDebug\n", "build.sh:3 expands $ARGS")):
            with self.subTest(body=body):
                self.assert_fails({"scripts/build.sh": "#!/bin/bash\n" + body}, needle)

    def test_short_flag_through_a_matrix_or_an_input_fails(self):
        ci = CLEAN[".github/workflows/android-ci.yml"].replace(
            "  lint:\n", "  lint:\n    strategy:\n      matrix:\n        verify: [\"-F off\", \"\"]\n", 1)
        self.assert_fails({".github/workflows/android-ci.yml": ci
                           + "      - run: ./gradlew ${{ matrix.verify }} lintDebug\n"},
                          "android-ci.yml:11 expands $verify on a Gradle command",
                          "set at .github/workflows/android-ci.yml:5")
        self.assert_fails({
            ".github/actions/build/action.yml": "runs:\n  using: composite\n  steps:\n"
            "    - run: ./gradlew ${{ inputs.gradle-args }} assembleDebug\n      shell: bash\n",
            ".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
            + "      - uses: ./.github/actions/build\n        with: {gradle-args: -M sha256}\n"},
            "action.yml:4 expands $gradle-args on a Gradle command", "set at .github/workflows/android-ci.yml:9")

    def test_the_baseline_profile_line_passes_once_only(self):
        twice = CLEAN[".github/workflows/baseline-profile.yml"] + f"          {BASELINE_LINE}\n            help\n"
        self.assert_fails({".github/workflows/baseline-profile.yml": twice},
                          "baseline-profile.yml:9 passes --dependency-verification")

    def test_the_baseline_profile_line_with_another_mode_fails(self):
        off = CLEAN[".github/workflows/baseline-profile.yml"].replace("verification lenient", "verification off")
        self.assert_fails({".github/workflows/baseline-profile.yml": off},
                          "baseline-profile.yml:6 passes --dependency-verification")

    def test_the_baseline_profile_line_elsewhere_fails(self):
        self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                           + f"      - run: |\n          {BASELINE_LINE}\n            help\n"},
                          "android-ci.yml:9 passes --dependency-verification")

    def test_disable_in_a_build_script_fails(self):
        self.assert_fails({"app/build.gradle.kts": CLEAN["app/build.gradle.kts"]
                           + "configurations.all { resolutionStrategy.disableDependencyVerification() }\n"},
                          "app/build.gradle.kts:3 turns dependency verification off from a script")

    def test_start_parameter_in_an_init_script_fails(self):
        init = ("      - run: |\n          cat > init.gradle <<'GRADLE'\n"
                "          gradle.startParameter.dependencyVerificationMode = "
                "org.gradle.api.artifacts.verification.DependencyVerificationMode.OFF\n          GRADLE\n")
        self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"] + init},
                          "android-ci.yml:10 turns dependency verification off from a script")

    def test_write_flag_outside_the_writer_fails(self):
        self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                           + "      - run: ./gradlew --write-verification-metadata sha256 lintDebug\n"},
                          "android-ci.yml:8 passes --write-verification-metadata outside")

    def test_markdown_is_prose(self):
        rc, out = self.run_guard({"docs/notes.md": "./gradlew -F off --dependency-verification off\n"})
        self.assertEqual(rc, 0, out)

    def test_every_finding_is_reported(self):
        out = self.assert_fails({
            "gradle/verification-metadata.xml": None,
            "gradle.properties": "org.gradle.dependency.verification=off\n",
            "app/build.gradle.kts": "configurations.all { resolutionStrategy.disableDependencyVerification() }\n",
        })
        self.assertEqual(out.count("::error"), 3, out)

    def test_outside_a_checkout_it_stops_and_opens_no_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = os.path.join(tmp, "plain")
            os.makedirs(folder)
            with open(os.path.join(folder, "gradle.properties"), "wb") as f:
                f.write(b"org.gradle.dependency.verification=off\n")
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
            for path, content in (("gradle/verification-metadata.xml", "<verification-metadata/>\n"),
                                  ("gradle.properties", "org.gradle.dependency.verification=off\n"),
                                  ("docs/notes.txt", "nothing here\n")):
                os.makedirs(os.path.dirname(os.path.join(tmp, path)), exist_ok=True)
                with open(os.path.join(tmp, path), "w", encoding="utf-8", newline="\n") as f:
                    f.write(content)
            git(tmp, "-c", "core.autocrlf=false", "add", "--all", "--force")
            with open(os.path.join(tmp, "docs", "gradle.properties"), "wb") as f:
                f.write(b"org.gradle.dependency.verification=off\n")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = guard.main(["--root", os.path.join(tmp, "docs")])
            self.assertEqual(rc, 1, out.getvalue())
            self.assertEqual(out.getvalue().count("::error"), 1, out.getvalue())
            self.assertIn("gradle.properties:1 sets org.gradle.dependency.verification", out.getvalue())

    def test_this_repository_passes(self):
        # The real tree, read the way CI reads it.
        if not os.path.exists(os.path.join(ROOT, ".git")):
            self.skipTest("not a git checkout")
        errors, read = guard.check(ROOT)
        self.assertEqual(errors, [])
        self.assertGreater(read, 100)


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False, verbosity=1).result.wasSuccessful() else 1)
