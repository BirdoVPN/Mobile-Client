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

    def test_short_flag_on_a_folded_line_fails(self):
        # MR-2918: YAML folds a > or >- block, and a plain or quoted scalar
        # continued on more-indented lines, into ONE line, so a flag on the
        # next line is on the same Gradle command.
        ci = CLEAN[".github/workflows/android-ci.yml"]
        for run, line in ((">-\n          ./gradlew lintDebug\n          -F off", 9),
                          (">\n          ./gradlew lintDebug\n          -M sha256", 9),
                          (">+\n          bash .github/scripts/gradlew-retry-transient.sh help\n          -F off", 9),
                          ("./gradlew lintDebug\n          -F off", 8),
                          ("\"./gradlew lintDebug\n          -F off\"", 8)):
            with self.subTest(run=run):
                self.assert_fails({".github/workflows/android-ci.yml": ci + f"      - run: {run}\n"},
                                  f"android-ci.yml:{line} passes -F (--dependency-verification) or -M")

    def test_a_separator_inside_quotes_does_not_end_the_command(self):
        # MR-2918: a ; & or | inside quotes is part of a word, not the end of
        # the Gradle command; nor is the & of a 2>&1 or &> redirection.
        ci = CLEAN[".github/workflows/android-ci.yml"]
        for run in ('./gradlew "-Pnote=a;b" -F off lintDebug',
                    "./gradlew '-Pnote=a|b' -F off lintDebug",
                    "./gradlew -Pnote='a && b' -M sha256 help",
                    "./gradlew lintDebug 2>&1 -F off",
                    "./gradlew lintDebug &> gradle.log -F off"):
            with self.subTest(run=run):
                self.assert_fails({".github/workflows/android-ci.yml": ci + f"      - run: {run}\n"},
                                  "android-ci.yml:8 passes -F (--dependency-verification) or -M")

    def test_deleting_or_editing_the_metadata_fails(self):
        # MR-2918: a step that removes or rewrites the committed file leaves
        # the builds after it nothing, or something else, to verify against.
        ci = CLEAN[".github/workflows/android-ci.yml"]
        for run in ("rm -f gradle/verification-metadata.xml",
                    "mv gradle/verification-metadata.xml \"$RUNNER_TEMP/v.xml\"",
                    "git rm -q gradle/verification-metadata.xml",
                    "sed -i '/<component /d' gradle/verification-metadata.xml",
                    "echo '<verification-metadata/>' > gradle/verification-metadata.xml",
                    "cp \"$RUNNER_TEMP/other.xml\" gradle/verification-metadata.xml",
                    "cd gradle && rm verification-metadata.xml",
                    "truncate -s 0 gradle/verification-metadata.xml",
                    "Remove-Item gradle\\verification-metadata.xml"):
            with self.subTest(run=run):
                self.assert_fails({".github/workflows/android-ci.yml": ci + f"      - run: {run}\n"},
                                  "android-ci.yml:8 deletes, moves or edits gradle/verification-metadata.xml")
        self.assert_fails({"scripts/clean.sh": "#!/bin/bash\nf=gradle/verification-metadata.xml\nrm -f \"$f\"\n"},
                          "scripts/clean.sh:3 deletes, moves or edits gradle/verification-metadata.xml",
                          "set at scripts/clean.sh:2")

    def test_a_windows_launcher_fails(self):
        # MR-2918: PowerShell and cmd start the wrapper as .\gradlew.bat or
        # .\gradlew, and continue a line with ` or ^.
        ci = CLEAN[".github/workflows/android-ci.yml"]
        for run in (".\\gradlew.bat -F off help",
                    ".\\gradlew -M sha256 help",
                    "& .\\gradlew.bat lintDebug -F off",
                    "C:\\work\\repo\\gradlew.bat -F off help",
                    "|\n          .\\gradlew.bat lintDebug `\n            -F off",
                    "|\n          gradlew.bat lintDebug ^\n            -F off"):
            with self.subTest(run=run):
                self.assert_fails({".github/workflows/android-ci.yml": ci + f"      - run: {run}\n"},
                                  "passes -F (--dependency-verification) or -M")

    def test_short_flag_as_an_input_default_fails(self):
        # MR-2918: an input's default: is its value whenever the caller passes
        # none: a composite action's, a reusable workflow's, a dispatch's.
        action = ("inputs:\n  gradle-args:\n    description: more flags\n    default: -F off\n"
                  "runs:\n  using: composite\n  steps:\n"
                  "    - run: ./gradlew ${{ inputs.gradle-args }} assembleDebug\n      shell: bash\n")
        with self.subTest(trigger="composite action"):
            self.assert_fails({".github/actions/build/action.yml": action},
                              "action.yml:8 expands $gradle-args on a Gradle command",
                              "set at .github/actions/build/action.yml:4")
        for trigger in ("workflow_call", "workflow_dispatch"):
            with self.subTest(trigger=trigger):
                self.assert_fails({".github/workflows/build.yml": (
                    f"on:\n  {trigger}:\n    inputs:\n      verify:\n        type: string\n"
                    "        default: '-M sha256'\njobs:\n  b:\n    steps:\n"
                    "      - run: ./gradlew ${{ inputs.verify }} help\n")},
                    "build.yml:10 expands $verify on a Gradle command", "set at .github/workflows/build.yml:6")

    def test_mr2918_shapes_that_pass(self):
        # What the real tree does: a folded if: and description, a folded run
        # whose -F is grep's, 2>&1 piped into tee, reading the metadata file,
        # input defaults without the flags.
        ci = CLEAN[".github/workflows/android-ci.yml"]
        rc, out = self.run_guard({
            ".github/workflows/android-ci.yml": ci
            + "      - if: >-\n          github.event_name == 'push' ||\n          github.ref == 'refs/heads/main'\n"
            + "        run: >-\n          ./gradlew help 2>&1\n          | grep -F BUILD\n"
            + "      - run: |\n          ./gradlew \"$@\" 2>&1 | tee \"$log\"\n"
            + "          grep -c '<component ' gradle/verification-metadata.xml\n"
            + "          diff -u gradle/verification-metadata.xml \"$fresh\"\n"
            + "          cp gradle/verification-metadata.xml \"$RUNNER_TEMP/base.xml\"\n"
            + "          [ -f gradle/verification-metadata.xml ] && echo ok\n",
            ".github/actions/build/action.yml": "description: >-\n  Builds -F nothing.\ninputs:\n"
            "  xcode:\n    default: '26.6'\nruns:\n  using: composite\n  steps:\n"
            "    - run: ./gradlew ${{ inputs.xcode }} help\n      shell: bash\n"})
        self.assertEqual(rc, 0, out)

    def assert_edits(self, *runs: str, path: str = "scripts/fix.sh") -> None:
        # Each run alone on line 2 of path (line 1 is a comment) must fail.
        for run in runs:
            with self.subTest(run=run):
                self.assert_fails({path: "# fix\n" + run + "\n"},
                                  f"{path}:2 deletes, moves or edits gradle/verification-metadata.xml")

    def test_copying_onto_the_metadata_fails(self):
        # MR-2918 review: a copy's destination is its last word once a trailing
        # comment, its redirections and its options are dropped, or the word
        # after -t or -Destination; a copy into gradle/ under the file's own
        # name replaces it too.
        self.assert_edits("cp -f x gradle/verification-metadata.xml 2>/dev/null",
                          "cp x gradle/verification-metadata.xml  # restore",
                          "cp x gradle/verification-metadata.xml > cp.log",
                          "cp \"$T/verification-metadata.xml\" gradle/",
                          "cp -t gradle \"$T/verification-metadata.xml\"",
                          "rsync -a \"$T/v.xml\" gradle/verification-metadata.xml",
                          "scp ci:/tmp/verification-metadata.xml ./gradle")
        self.assert_edits("Copy-Item base.xml gradle\\verification-metadata.xml -Force",
                          "Copy-Item -Path a -Destination gradle\\verification-metadata.xml",
                          "Copy-Item -Destination gradle\\verification-metadata.xml -Path base.xml",
                          "Copy-Item -Path $env:TEMP\\verification-metadata.xml -Dest .\\gradle",
                          "cpi base.xml gradle\\verification-metadata.xml", path="scripts/fix.ps1")

    def test_a_noclobber_redirection_onto_the_metadata_fails(self):
        # MR-2918 review: >| is a redirection (it writes even under set -C),
        # not a pipe.
        self.assert_edits("echo '<verification-metadata/>' >| gradle/verification-metadata.xml",
                          "cat \"$T/v.xml\" >|gradle/verification-metadata.xml")

    def test_more_ways_to_delete_or_write_the_metadata_fail(self):
        # MR-2918 review: the name handed down a pipe to xargs or a PowerShell
        # cmdlet, find -delete, PowerShell's aliases and New-Item, a download
        # onto the file, xmlstarlet -L.
        self.assert_edits("git ls-files gradle | grep verification-metadata.xml | xargs rm -f",
                          "find gradle -name verification-metadata.xml -delete",
                          "curl -fsSLo gradle/verification-metadata.xml \"$URL\"",
                          "curl --output gradle/verification-metadata.xml \"$URL\"",
                          "wget -O gradle/verification-metadata.xml \"$URL\"",
                          "wget -q --output-document=gradle/verification-metadata.xml \"$URL\"",
                          "xmlstarlet ed -L -d '//component' gradle/verification-metadata.xml")
        self.assert_edits("Get-ChildItem gradle -Filter verification-metadata.xml | Remove-Item",
                          "Get-Item gradle\\verification-metadata.xml | ri",
                          "Get-Item gradle\\verification-metadata.xml | ForEach-Object { Remove-Item $_ }",
                          "ri gradle\\verification-metadata.xml",
                          "mi gradle\\verification-metadata.xml $env:TEMP",
                          "rni gradle\\verification-metadata.xml old.xml",
                          "clc gradle\\verification-metadata.xml",
                          "sc gradle\\verification-metadata.xml '<verification-metadata/>'",
                          "ac gradle\\verification-metadata.xml '<x/>'",
                          "New-Item -Force -ItemType File gradle\\verification-metadata.xml",
                          "Invoke-WebRequest $url -OutFile gradle\\verification-metadata.xml",
                          "iwr $url -OutFile:gradle\\verification-metadata.xml", path="scripts/fix.ps1")

    def test_the_metadata_name_in_any_case_or_quoting_fails(self):
        # MR-2918 review: a Windows runner finds the file in any case, and the
        # shell removes quotes before rm gets the name.
        self.assert_edits("rm -f gradle/verification-metadata\".xml\"",
                          "rm -f gradle/'verification'-metadata.xml",
                          "rm -f GRADLE/Verification-Metadata.XML")
        self.assert_edits("Remove-Item GRADLE\\VERIFICATION-METADATA.XML", path="scripts/fix.ps1")

    def test_the_metadata_allowance_passes_once_only(self):
        # The cache self-test renames the file inside its throwaway repository:
        # that one line, once, in that one file.
        allowed = 'git_ -C "$repo" mv gradle/verification-metadata.xml docs/verification-metadata.xml'
        test = ".github/scripts/gradle-cache-write-test.sh"
        rc, out = self.run_guard({test: f"#!/bin/bash\n  {allowed}\n"})
        self.assertEqual(rc, 0, out)
        with self.subTest(case="twice"):
            self.assert_fails({test: f"#!/bin/bash\n  {allowed}\n  {allowed}\n"},
                              f"{test}:3 deletes, moves or edits gradle/verification-metadata.xml")
        with self.subTest(case="in another file"):
            self.assert_fails({".github/scripts/other-test.sh": f"#!/bin/bash\n{allowed}\n"},
                              ".github/scripts/other-test.sh:2 deletes, moves or edits")
        with self.subTest(case="with more on the line"):
            self.assert_fails({test: f"#!/bin/bash\n{allowed} && rm -f gradle/verification-metadata.xml\n"},
                              f"{test}:2 deletes, moves or edits")

    def test_mr2918_review_shapes_that_pass(self):
        # Reading the file, copying it elsewhere, piping its contents on: the
        # copy rule reads past options and comments, and only xargs or a
        # cmdlet takes names from a pipe.
        rc, out = self.run_guard({
            "scripts/keep.sh": "#!/bin/bash\n"
            "cp gradle/verification-metadata.xml \"$RUNNER_TEMP/\" -v  # keep a copy\n"
            "cp -t \"$RUNNER_TEMP\" gradle/verification-metadata.xml\n"
            "grep -c '<component ' gradle/verification-metadata.xml | tee \"$RUNNER_TEMP/count.txt\"\n"
            "cat gradle/verification-metadata.xml >| \"$RUNNER_TEMP/copy.xml\"\n"
            "sha256sum gradle/verification-metadata.xml | cut -d' ' -f1 > \"$RUNNER_TEMP/sum\"\n"
            "curl -fsSo \"$RUNNER_TEMP/v.xml\" \"$URL\" && cmp \"$RUNNER_TEMP/v.xml\" gradle/verification-metadata.xml\n",
            "scripts/keep.ps1": "# keep\n"
            "Copy-Item gradle\\verification-metadata.xml -Destination $env:RUNNER_TEMP -Force\n"
            "Get-Content gradle\\verification-metadata.xml | Select-String component\n"})
        self.assertEqual(rc, 0, out)

    def test_a_copy_option_that_names_no_directory_fails(self):
        # MR-2918 review r3: only cp's, install's and ln's -t (and
        # --target-directory) name the directory copied into, and the letter's
        # case matters: GNU -T says the last word is the file itself; rsync's
        # -t keeps times and scp's -T skips a name check.
        self.assert_edits("cp -T x gradle/verification-metadata.xml",
                          "install -T x gradle/verification-metadata.xml",
                          "ln -s -f -T /dev/null gradle/verification-metadata.xml",
                          "rsync -t src gradle/verification-metadata.xml",
                          "scp -T ci:/tmp/v.xml gradle/verification-metadata.xml")

    def test_a_command_continued_on_the_next_line_fails(self):
        # MR-2918 review r3: a line that ends in |, || or && goes on on the
        # next line, and so does one before a line that starts with |
        # (PowerShell 7); the command is reported at its first line. A YAML
        # block scalar's own "run: |" is not a pipe.
        self.assert_edits("git ls-files gradle | grep verification-metadata.xml |\n  xargs rm -f",
                          "git ls-files gradle |\n  grep verification-metadata.xml |\n\n  xargs rm -f",
                          "cd gradle &&\n  rm verification-metadata.xml",
                          "test -s gradle/verification-metadata.xml ||\n  rm -f gradle/verification-metadata.xml")
        self.assert_edits("Get-ChildItem gradle -Filter verification-metadata.xml |\n  Remove-Item",
                          "Get-ChildItem gradle -Filter verification-metadata.xml\n  | Remove-Item", path="scripts/fix.ps1")
        with self.subTest(run="run: | block"):
            self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                               + "      - run: |\n          git ls-files gradle | grep verification-metadata.xml |\n"
                               "            xargs rm -f\n"},
                              "android-ci.yml:9 deletes, moves or edits gradle/verification-metadata.xml")

    def test_mr2918_r3_shapes_that_pass(self):
        # rsync's -t and scp's -T copying the file elsewhere; install's -t into
        # another directory; its contents piped on over two lines.
        rc, out = self.run_guard({
            "scripts/keep.sh": "#!/bin/bash\n"
            "rsync -t gradle/verification-metadata.xml \"$RUNNER_TEMP/\"\n"
            "scp -T gradle/verification-metadata.xml ci:/tmp/\n"
            "install -t \"$RUNNER_TEMP\" -m 644 gradle/verification-metadata.xml\n"
            "grep -c '<component ' gradle/verification-metadata.xml |\n  tee \"$RUNNER_TEMP/count.txt\"\n"})
        self.assertEqual(rc, 0, out)

    def test_a_comment_inside_a_continued_command_fails(self):
        # MR-2918 review r4: a trailing comment after the |, and a comment line
        # between the two halves (kept in a PowerShell script), do not end the
        # command; nor does a ": |" that is not a YAML key's own block.
        self.assert_edits("git ls-files gradle | grep verification-metadata.xml | # the file\n  xargs rm -f",
                          "ls gradle/verification-metadata.xml | tr -d : |\n  xargs rm -f")
        self.assert_edits("Get-ChildItem gradle -Filter verification-metadata.xml | # the file\n  Remove-Item",
                          "Get-ChildItem gradle -Filter verification-metadata.xml |\n  # the file\n  Remove-Item",
                          "Get-ChildItem gradle -Filter verification-metadata.xml\n  # the file\n  | Remove-Item",
                          path="scripts/fix.ps1")
        with self.subTest(run="run: | block"):
            self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                               + "      - run: |\n          git ls-files gradle | grep verification-metadata.xml |  # then\n"
                               "            xargs rm -f\n"},
                              "android-ci.yml:9 deletes, moves or edits gradle/verification-metadata.xml")

    def test_every_form_of_a_copy_target_directory_is_read(self):
        # MR-2918 review r4: -tDIR, --target-directory=DIR and a prefix of it
        # (--targ DIR) name the directory as -t DIR does.
        self.assert_edits("ln --targ gradle \"$T/verification-metadata.xml\"")
        rc, out = self.run_guard({
            "scripts/keep.sh": "#!/bin/bash\n"
            "cp -t\"$RUNNER_TEMP\" gradle/verification-metadata.xml\n"
            "install --target-directory=\"$RUNNER_TEMP\" -m 644 gradle/verification-metadata.xml\n"})
        self.assertEqual(rc, 0, out)

    def test_mr2918_r4_shapes_that_pass(self):
        # After --, words are names, not options: cp -- NAME -tgradle copies
        # NAME onto a file called -tgradle. YAML block scalars under a quoted
        # key or a list item are not pipes.
        rc, out = self.run_guard({
            "scripts/keep.sh": "#!/bin/bash\ncp -- verification-metadata.xml -tgradle\n",
            ".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
            + "      - \"run\": |\n          ./gradlew help\n      - |\n        ./gradlew help\n"})
        self.assertEqual(rc, 0, out)

    def test_a_copy_after_a_wrappers_own_double_dash_fails(self):
        # MR-2918 review r5: a -- before the copy command (sudo's, env's,
        # nice's or timeout's own) ends only that command's options; cp's -t
        # after it still names the directory.
        self.assert_edits("sudo -- cp -t gradle \"$T/verification-metadata.xml\" \"$T/other.xml\"",
                          "env -- cp -t gradle \"$T/verification-metadata.xml\" \"$T/other.xml\"",
                          "nice -- cp -t gradle \"$T/verification-metadata.xml\" \"$T/other.xml\"",
                          "timeout -- 60 cp -t gradle \"$T/verification-metadata.xml\" \"$T/other.xml\"")

    def test_a_comment_ending_in_a_continuation_mark_fails(self):
        # MR-2918 review r5: a \ (or a ` after a space) at the end of a
        # trailing comment is part of the comment, not a continuation; the |
        # before the comment still goes on to the next line.
        self.assert_edits("git ls-files gradle | grep verification-metadata.xml | # the file\\\n  xargs rm -f")
        self.assert_edits("Get-ChildItem gradle -Filter verification-metadata.xml | # note `\n  Remove-Item",
                          path="scripts/fix.ps1")

    def test_a_blank_line_before_a_line_starting_with_a_pipe_fails(self):
        # MR-2918 review r5: blank lines between a PowerShell command and a
        # line that starts with | do not end the command either.
        self.assert_edits("Get-ChildItem gradle -Filter verification-metadata.xml\n\n  | Remove-Item",
                          path="scripts/fix.ps1")

    def test_mr2918_r5_shapes_that_pass(self):
        # A wrapper's own -- does not hide cp's -t (here the file is copied
        # elsewhere), and cp's own -- still makes every word after it a name.
        rc, out = self.run_guard({
            "scripts/keep.sh": "#!/bin/bash\n"
            "sudo -- cp -t \"$RUNNER_TEMP\" gradle/verification-metadata.xml\n"
            "sudo -- cp -- verification-metadata.xml -tgradle\n"})
        self.assertEqual(rc, 0, out)

    def test_a_copy_after_a_wrappers_own_options_fails(self):
        # MR-2918 review r6: only the words after the copy command are its
        # own; a wrapper's -t before it (xargs's, ionice's, sudo's) is not
        # cp's, so the copy's last word is still its destination.
        self.assert_edits("xargs -t cp foo gradle/verification-metadata.xml",
                          "ionice -t cp foo gradle/verification-metadata.xml",
                          "sudo -t T cp foo gradle/verification-metadata.xml")

    def test_mr2918_r6_shapes_that_pass(self):
        # A wrapper's own -t before cp does not hide cp's own -t (here the
        # file is copied elsewhere).
        rc, out = self.run_guard({
            "scripts/keep.sh": "#!/bin/bash\n"
            "xargs -t cp -t \"$RUNNER_TEMP\" gradle/verification-metadata.xml\n"})
        self.assertEqual(rc, 0, out)

    def test_a_bare_gradle_that_is_the_directory_passes(self):
        # MR-2979: -F and -Filter are the listing or searching command's own.
        rc, out = self.run_guard({
            "scripts/list.sh": "#!/bin/bash\n"
            "grep -F x gradle\n"
            "ls -F ./gradle\n"
            "if ! grep -F -r x gradle; then echo none; fi\n"
            "./gradlew projects | grep -F gradle\n",
            "scripts/list.ps1": "# list\nGet-ChildItem gradle -Filter x\ngci .\\gradle -File\nTest-Path gradle -Filter x\n",
            ".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
            + "      - run: grep -F x gradle\n"})
        self.assertEqual(rc, 0, out)

    def test_a_bare_gradle_that_may_be_the_program_fails(self):
        # MR-2979: after anything but a listing or searching command, and
        # wherever another command can start inside one.
        for run in ("gradle -F off help",
                    "sudo gradle -F off help",
                    "env X=1 gradle -Foff help",
                    "JAVA_HOME=/jdk gradle -F off help",
                    "if gradle -F off help; then echo ok; fi",
                    "bash -c \"gradle -F off help\"",
                    "\"ls gradle; gradle -F off help\"",
                    "find . -name x -exec gradle -F off help +",
                    "ls gradle && gradle -F off help",
                    "ls $(X=1 gradle -F off help)",
                    "grep x <(gradle -F off help)",
                    "ls `gradle -F off help`",
                    "FILES=`./gradlew -F off -q files`",
                    "ls ./gradlew -F off"):
            with self.subTest(run=run):
                self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                                   + f"      - run: {run}\n"},
                                  "android-ci.yml:8 passes -F (--dependency-verification) or -M")
        # A quote that is none in cmd, and one opened on the line before: the
        # & and the ; end the listing, though the guard sees them inside quotes.
        for path, text in (("scripts/list.bat", "@echo off\ndir it's & gradle -F off help\n"),
                           ("scripts/list.sh", "echo \"a\nls x\" ; gradle -F off help\n")):
            with self.subTest(path=path):
                self.assert_fails({path: text}, f"{path}:2 passes -F (--dependency-verification) or -M")

    def test_a_line_goes_on_only_after_its_own_shells_mark(self):
        # MR-2979: \ continues a line in the shell, ` in PowerShell and ^ in
        # cmd. After another shell's mark, or an escaped one, the next line is
        # a command of its own, not more words for ls.
        flag = "passes -F (--dependency-verification) or -M"
        for path, listing in (("scripts/a.ps1", "Get-ChildItem C:\\x\\"),
                              ("scripts/a.ps1", "Get-ChildItem x ^"),
                              ("scripts/a.bat", "dir C:\\x\\"),
                              ("scripts/a.cmd", "dir x `"),
                              ("scripts/a.sh", "ls x ^"),
                              ("scripts/a.sh", "ls x \\\\")):
            with self.subTest(path=path, listing=listing):
                self.assert_fails({path: f"# list\n{listing}\ngradle -F off help\n"}, f"{path}:3 {flag}")
        for shell, listing in (("pwsh", "ls C:\\x\\"), ("cmd", "dir C:\\x\\"), ("bash", "ls x ^")):
            with self.subTest(shell=shell):
                self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                                   + f"      - shell: {shell}\n        run: |\n"
                                   + f"          {listing}\n          gradle -F off help\n"},
                                  f"android-ci.yml:11 {flag}")
        # After its own mark it does go on.
        for path, first in (("scripts/a.ps1", ".\\gradlew.bat help `"), ("scripts/a.bat", "gradlew.bat help ^"),
                            ("scripts/a.sh", "./gradlew help \\")):
            with self.subTest(path=path, first=first):
                self.assert_fails({path: f"# build\n{first}\n  -F off\n"}, f"{path}:2 {flag}")

    def test_a_backslash_escapes_nothing_in_cmd(self):
        # MR-2979: "C:\x\" ends at its second quote there too.
        self.assert_edits("copy x \"gradle\\verification-metadata.xml\" & echo \"C:\\x\\\" & echo done", path="scripts/a.bat")
        self.assert_edits("dir \"C:\\x\\\" & copy x gradle\\verification-metadata.xml & echo done", path="scripts/a.cmd")

    def test_a_backslash_escapes_nothing_in_powershell(self):
        # MR-2979: "C:\x\gradle\" ends at its second quote there, so the |
        # after it is a pipe; also before a trailing comment, and in a step
        # that runs under pwsh.
        listing = 'Get-ChildItem "C:\\x\\gradle\\" -Filter verification-metadata.xml |'
        self.assert_edits(listing + " Remove-Item",
                          listing + "\n  Remove-Item",
                          listing + " # the file\n  Remove-Item", path="scripts/fix.ps1")
        self.assert_edits(listing + "\n  Remove-Item", path="scripts/fix.psm1")
        with self.subTest(case="shell: pwsh"):
            self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                               + f"      - shell: pwsh\n        run: |\n          {listing}\n            Remove-Item\n"},
                              "android-ci.yml:10 deletes, moves or edits gradle/verification-metadata.xml")

    def test_an_escaped_quote_ends_no_word(self):
        # MR-2979: \" in the shell, `" in PowerShell. The ; after the word ends
        # the Gradle command, so the -F after it is grep's.
        rc, out = self.run_guard({
            "scripts/note.sh": "#!/bin/bash\n./gradlew \"-Pnote=\\\"a\" help; grep -F x notes.txt\n",
            "scripts/note.ps1": "# note\n.\\gradlew.bat \"-Pnote=`\"a\" help; grep -F x notes.txt\n"})
        self.assertEqual(rc, 0, out)
        # In YAML the shell's reading counts as well as the other two: here
        # only it sees that cp's last word is the metadata file.
        self.assert_fails({".github/workflows/android-ci.yml": CLEAN[".github/workflows/android-ci.yml"]
                           + "      - run: |\n          echo \"a \\\"b\"; cp x gradle/verification-metadata.xml; echo done\n"},
                          "android-ci.yml:9 deletes, moves or edits gradle/verification-metadata.xml")

    def test_a_value_in_powershell_ends_at_its_quote(self):
        # MR-2979: the -F of the next line is not part of DIR's value.
        rc, out = self.run_guard({
            "scripts/build.ps1": "# build\n$o = @{A=1;DIR=\"C:\\x\\\"}\ngrep -F x notes.txt\n.\\gradlew.bat $DIR help\n"})
        self.assertEqual(rc, 0, out)

    def test_a_line_ending_in_a_pipe_for_both_outputs_fails(self):
        # MR-2979: bash's |& goes on on the next line as | does.
        self.assert_edits("git ls-files gradle | grep verification-metadata.xml |&\n  xargs rm -f",
                          "git ls-files gradle | grep verification-metadata.xml |& # the file\n\n  xargs rm -f")

    def test_a_word_that_only_reads_like_a_copy_command_hides_no_copy(self):
        # MR-2979: install is a user's or a group's name, or a file's.
        self.assert_edits("sudo -u install rsync -t a gradle/verification-metadata.xml",
                          "sudo -g install cp -T a gradle/verification-metadata.xml",
                          "sudo -u install scp -T ci:/v.xml gradle/verification-metadata.xml",
                          "cp -t gradle \"$T/verification-metadata.xml\" install \"$T/x\"")
        rc, out = self.run_guard({
            "scripts/keep.sh": "#!/bin/bash\n"
            "sudo -u install cp -t \"$RUNNER_TEMP\" gradle/verification-metadata.xml extra\n"})
        self.assertEqual(rc, 0, out)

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
