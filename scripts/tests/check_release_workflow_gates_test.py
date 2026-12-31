#!/usr/bin/env python3
"""Self-test for scripts/check_release_workflow_gates.py: the release signing values (MR-2951),
the two uploads to Apple (MR-3152), the version in the tag (MR-3159), the iOS file on a
GitHub release (MR-3553), the Python packages beside a store's key (MR-3605) and the jobs
that wait for the check of the tag (MR-3310).

android.yml runs only on main and on tags, so a step that hands the signing
passwords to every later step again would look fine on a pull request. Each case
changes this repository's own android.yml in one way and expects the guard to
refuse it. The last cases run the Key Vault step and the clean-up step themselves,
with `az` and `keytool` replaced by shell functions, and read what they wrote,
printed and removed. The upload jobs' conditions are changed the same way, and their
upload steps run with `xcrun` replaced. Who uploads is worked out for every start of both
workflows: an android-v* tag uploads no iPhone build by itself (MR-3152).
Run: python3 scripts/tests/check_release_workflow_gates_test.py
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
GUARD = os.path.join(ROOT, "scripts", "check_release_workflow_gates.py")
ANDROID = ".github/workflows/android.yml"
# (workflow, the pushed tag's line of the upload job's `if:`)
UPLOADS = (
    (".github/workflows/ios.yml", "      (github.event_name == 'push' && startsWith(github.ref, "
     "'refs/tags/android-v') && vars.TESTFLIGHT_ON_TAG == 'true') ||\n"),
    (".github/workflows/macos.yml", "      (github.event_name == 'push' && startsWith(github.ref, "
     "'refs/tags/mac-v')) ||\n"),
)
# (workflow that holds a store's key and installs Python packages, the key, the list it installs from)
PLAY_KEY, PLAY_LIST = "PLAY_SERVICE_ACCOUNT_JSON", ".github/scripts/play-requirements.txt"
HASHED = (("asc-metadata.yml", "APPSTORE_API_KEY_BASE64", ".github/scripts/asc-requirements.txt"),
          ("github-latest-from-play.yml", PLAY_KEY, PLAY_LIST), ("play-crashes.yml", PLAY_KEY, PLAY_LIST),
          ("play-listing.yml", PLAY_KEY, PLAY_LIST), ("play-release.yml", PLAY_KEY, PLAY_LIST))
VAULT_STEP = "      - name: Retrieve Android keystore from Azure Key Vault\n"
SIGN_STEP = "      - name: Build Release APK and AAB\n"
CLEAN_STEP = "      - name: Clean up keystore\n        if: ${{ always() }}\n"
LOOK_STEP = "      - name: Is there already a release for this tag?\n"
CLEAN_UP = ('        run: rm -f "$RUNNER_TEMP/birdo-release.jks" '
            '"$(dirname "$GITHUB_OUTPUT")"/set_output_*\n')
KEY_OUTPUT = '          echo "key_password=$KEY_PASS" >> "$GITHUB_OUTPUT"\n'
# The same file, by every name a step can use for it.
ENV_FILES = ("$GITHUB_ENV", "${GITHUB_ENV}", "${{ github.env }}", "${{ github . env }}", "${{ GitHub.Env }}",
             "${{ github['env'] }}", "${{ github[ 'ENV' ] }}")
KEY_ENV = "          RELEASE_KEY_PASSWORD: ${{ steps.keystore.outputs.key_password }}\n"


def read(path: str) -> str:
    with open(path, encoding="utf-8", newline="") as fh:
        return fh.read()


class GuardTest(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="release-gates-")
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        shutil.copytree(os.path.join(ROOT, ".github"), os.path.join(self.root, ".github"))
        shutil.copytree(os.path.join(ROOT, "scripts"), os.path.join(self.root, "scripts"),
                        ignore=shutil.ignore_patterns("testdata", "tests", "__pycache__"))
        os.makedirs(os.path.join(self.root, "iosApp"))
        shutil.copy(os.path.join(ROOT, "iosApp", ".go-version"), os.path.join(self.root, "iosApp"))

    def write(self, rel: str, text: str) -> None:
        path = os.path.join(self.root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)

    def change(self, old: str, new: str) -> None:
        """Replace `old` in android.yml; it must be there exactly once."""
        text = read(os.path.join(self.root, ANDROID))
        self.assertEqual(text.count(old), 1, f"android.yml no longer has exactly one {old!r}")
        self.write(ANDROID, text.replace(old, new))

    def guard(self) -> tuple[int, str]:
        done = subprocess.run([sys.executable, "-I", GUARD, self.root], capture_output=True, text=True, check=False)
        return done.returncode, done.stdout + done.stderr

    def refused(self, message: str) -> None:
        rc, out = self.guard()
        self.assertEqual(rc, 1, out)
        self.assertIn(message, out)
        self.assertNotIn("Traceback", out)

    def test_this_repository_passes(self) -> None:
        rc, out = self.guard()
        self.assertEqual(rc, 0, out)

    def test_a_comment_that_names_a_value_passes(self) -> None:
        self.change(CLEAN_UP, CLEAN_UP + "      # RELEASE_KEY_PASSWORD is never in $GITHUB_ENV; see steps.keystore.\n")
        rc, out = self.guard()
        self.assertEqual(rc, 0, out)

    def test_a_password_written_to_github_env_again(self) -> None:
        self.change(KEY_OUTPUT, '          echo "RELEASE_KEY_PASSWORD=$KEY_PASS" >> "$GITHUB_ENV"\n')
        self.refused("names a RELEASE_* signing value and writes to GITHUB_ENV")

    def test_a_password_written_to_github_env_as_well(self) -> None:
        self.change(KEY_OUTPUT, KEY_OUTPUT + '          echo "RELEASE_KEY_PASSWORD=$KEY_PASS" >> "$GITHUB_ENV"\n')
        self.refused("names a RELEASE_* signing value and writes to GITHUB_ENV")

    def test_a_password_written_to_github_env_under_another_name(self) -> None:
        text = read(os.path.join(ROOT, ANDROID))
        self.assertEqual(text.count(KEY_OUTPUT), 1)
        for env_file in ENV_FILES:
            with self.subTest(env_file):
                line = f'          echo "SIGNING_PW=$KEY_PASS" | tee -a "{env_file}"\n'
                self.write(ANDROID, text.replace(KEY_OUTPUT, KEY_OUTPUT + line))
                self.refused("may write only the certificate fingerprint to GITHUB_ENV")

    def test_a_password_in_the_job_env(self) -> None:
        self.change('      GRADLE_RETRY_WAITS: "300 600"\n',
                    '      GRADLE_RETRY_WAITS: "300 600"\n'
                    "      RELEASE_KEY_PASSWORD: ${{ secrets.RELEASE_KEY_PASSWORD }}\n")
        self.refused("but another line names one: `RELEASE_KEY_PASSWORD: ${{ secrets.RELEASE_KEY_PASSWORD }}`")

    def test_a_second_step_that_takes_the_password(self) -> None:
        self.change(CLEAN_UP, "        env:\n" + KEY_ENV + CLEAN_UP)
        self.refused("but another line names one: `RELEASE_KEY_PASSWORD: ${{ steps.keystore.outputs.key_password }}`")

    def test_a_second_step_that_takes_the_password_under_another_name(self) -> None:
        self.change(CLEAN_UP, "        env:\n          PW: ${{ steps.keystore.outputs.key_password }}\n" + CLEAN_UP)
        self.refused("but another line names one: `PW: ${{ steps.keystore.outputs.key_password }}`")

    def test_every_spelling_that_reaches_the_step_outputs(self) -> None:
        text = read(os.path.join(ROOT, ANDROID))
        self.assertEqual(text.count(CLEAN_UP), 1)
        for expression in ("steps['keystore'].outputs.key_password", "steps[ 'KeyStore' ].outputs['key_password']",
                           "Steps.KeyStore.Outputs.Key_Password", "steps . keystore . outputs . key_password",
                           "toJSON(steps)", "ToJson( steps )", "toJSON(steps.keystore)", "join(steps.*.outputs.key_password)"):
            with self.subTest(expression):
                line = f"PW: ${{{{ {expression} }}}}"
                self.write(ANDROID, text.replace(CLEAN_UP, f"        env:\n          {line}\n{CLEAN_UP}"))
                self.refused(f"but another line names one: `{line}`")

    def test_the_outputs_of_another_step_pass(self) -> None:
        self.change(CLEAN_UP, "        env:\n          V: ${{ steps.version.outputs.keystore }}\n" + CLEAN_UP)
        rc, out = self.guard()
        self.assertEqual(rc, 0, out)

    def test_a_second_step_that_reads_the_key_vault(self) -> None:
        text = read(os.path.join(ROOT, ANDROID))
        self.assertEqual(text.count(CLEAN_UP), 1)
        for name in ("android-key-password", "Android-Key-Password"):
            with self.subTest(name):
                step = f"      - run: az keyvault secret show --vault-name v --name {name}\n"
                self.write(ANDROID, text.replace(CLEAN_UP, CLEAN_UP + step))
                self.refused("may read the signing secrets from Key Vault")

    def test_the_clean_up_step_removed_or_weakened(self) -> None:
        text = read(os.path.join(ROOT, ANDROID))
        self.assertEqual((text.count(CLEAN_STEP), text.count(CLEAN_UP)), (1, 1))
        name, condition = CLEAN_STEP.splitlines(True)
        for why, old, new in (
                ("removed", CLEAN_STEP, "      - name: Something else\n"),
                ("without its condition", condition, ""),
                ("only after a success", condition, "        if: ${{ success() }}\n"),
                ("keeps the output files", CLEAN_UP, '        run: rm -f "$RUNNER_TEMP/birdo-release.jks"\n')):
            with self.subTest(why):
                start = text.index(name)
                self.write(ANDROID, text[:start] + text[start:].replace(old, new, 1))
                self.refused("the release job needs exactly one step 'Clean up keystore' with")

    def test_the_clean_up_step_moved(self) -> None:
        text = read(os.path.join(ROOT, ANDROID))
        start = text.index(CLEAN_STEP)
        end = text.index(CLEAN_UP, start) + len(CLEAN_UP)
        step, rest = text[start:end], text[:start] + text[end:]
        self.assertEqual(text.count(step), 1)
        for before in ("      - name: Sign release APK and AAB with Sigstore\n", "      - name: Collect release artifacts\n",
                       "      - name: Upload Mapping and R8 reports\n", SIGN_STEP, VAULT_STEP):
            with self.subTest(before=before.strip()):
                self.assertEqual(rest.count(before), 1)
                self.write(ANDROID, rest.replace(before, step + before))
                self.refused("must come after 'Build Release APK and AAB' and before the first `uses:`")
        with self.subTest("an action put before it"):
            self.write(ANDROID, rest[:start] + "      - uses: actions/checkout@v0\n" + step + rest[start:])
            self.refused("must come after 'Build Release APK and AAB' and before the first `uses:`")

    def test_the_clean_up_step_may_move_where_no_action_runs_before_it(self) -> None:
        text = read(os.path.join(ROOT, ANDROID))
        start = text.index(CLEAN_STEP)
        end = text.index(CLEAN_UP, start) + len(CLEAN_UP)
        rest, before = text[:start] + text[end:], "      - name: Verify release APK payload\n"
        self.assertEqual(rest.count(before), 1)
        self.write(ANDROID, rest.replace(before, text[start:end] + before))
        rc, out = self.guard()
        self.assertEqual(rc, 0, out)

    def test_the_signing_step_without_one_value(self) -> None:
        self.change(KEY_ENV, "")
        self.refused("must set `RELEASE_KEY_PASSWORD: ${{ steps.keystore.outputs.key_password }}` in its own env:")

    def test_the_signing_step_passing_the_values_on(self) -> None:
        text, build = read(os.path.join(ROOT, ANDROID)), "          ./gradlew assembleRelease\n"
        self.assertEqual(text.count(build), 1)
        for file in (*ENV_FILES, "$GITHUB_OUTPUT", "${{ github.output }}", "${{ github['output'] }}"):
            with self.subTest(file):
                self.write(ANDROID, text.replace(build, f'{build}          env >> "{file}"\n'))
                self.refused("must not write to GITHUB_ENV or GITHUB_OUTPUT")

    def test_the_key_vault_step_without_its_id(self) -> None:
        self.change("        id: keystore\n", "")
        self.refused("must have id: keystore")

    def test_a_renamed_step_is_not_a_pass(self) -> None:
        for step in (VAULT_STEP, SIGN_STEP):
            with self.subTest(step=step.strip()):
                text = read(os.path.join(ROOT, ANDROID))
                self.assertEqual(text.count(step), 1)
                self.write(ANDROID, text.replace(step, "      - name: Something else\n"))
                self.refused("the release job needs exactly one step")

    def test_an_upload_to_apple_that_nobody_chose(self) -> None:
        for rel, tag_arm in UPLOADS:
            text = read(os.path.join(ROOT, rel))
            self.assertEqual(text.count(tag_arm), 1)
            for why, new in (("a dispatch on a tag", tag_arm.replace("github.event_name == 'push' && ", "")),
                             ("the variable not asked", tag_arm.replace(" && vars.TESTFLIGHT_ON_TAG == 'true'", "")),
                             ("unset counts as yes", tag_arm.replace("== 'true'", "!= 'false'")),
                             ("one more way in", tag_arm + "      github.ref == 'refs/heads/main' ||\n"),
                             ("the old line commented out", "      true ||\n      # " + tag_arm.lstrip())):
                if new == tag_arm:
                    continue  # this workflow asks for no variable
                with self.subTest(rel=rel, why=why):
                    self.write(rel, text.replace(tag_arm, new))
                    self.refused("must run only if `(github.event_name == 'push' && startsWith(github.ref, ")
            self.write(rel, text)

    def test_a_tag_that_need_not_name_its_version(self) -> None:
        for name, prefix, other in (("android.yml", "android-v", "mac-v"), ("ios.yml", "android-v", "mac-v"),
                                    ("macos.yml", "mac-v", "android-v")):
            rel = f".github/workflows/{name}"
            text = read(os.path.join(ROOT, rel))
            found = re.search(r"^      - name: Require the tag to name the version of this commit\n(?:        .*\n)+", text, re.M)
            self.assertIsNotNone(found, rel)
            step = found.group(0)
            call = f"        run: bash .github/scripts/require-tag-matches-version.sh {prefix}\n"
            by_hand = " || (github.event_name == 'workflow_dispatch' && inputs.release_tag != '')"
            for why, new in (("no step", ""),
                             ("the step commented out", re.sub(r"^", "#", step.rstrip("\n"), flags=re.M) + "\n"),
                             ("a step that may fail", step + "        continue-on-error: true\n"),
                             ("the call cannot fail", step.replace(call, call.rstrip("\n") + " || true\n")),
                             ("another program's prefix", step.replace(call, call.replace(prefix, other))),
                             ("another program's tags", step.replace(f"refs/tags/{prefix}", f"refs/tags/{other}")),
                             ("a run by hand is not checked", step.replace(by_hand, "")),
                             ("the typed-in tag is not passed on", step.replace("          RELEASE_TAG: ", "          TAG: "))):
                if new == step:
                    self.assertEqual(name, "macos.yml", why)  # it has no release_tag input
                    continue
                with self.subTest(rel=rel, why=why):
                    self.write(rel, text.replace(step, new))
                    self.refused(f"{name}: job tag-on-main must have this step, unchanged:")
            with self.subTest(rel=rel, why="the step in another job"):
                head = "\n  tag-on-main:\n"
                self.assertEqual(text.count(head), 1)
                self.write(rel, text.replace(head, "\n  another-job:\n"))
                self.refused(f"{name}: job tag-on-main must have this step, unchanged:")
            for line in ("    if: github.event_name == 'push'\n", "    continue-on-error: true\n"):
                with self.subTest(rel=rel, why=line.strip()):
                    self.write(rel, text.replace("    name: Release commit must be on main\n",
                                                 "    name: Release commit must be on main\n" + line))
                    self.refused(f"{name}: job tag-on-main must always run")
            self.write(rel, text)

    def test_an_ios_file_that_did_not_go_to_apple(self) -> None:
        rel, asked = ".github/workflows/ios.yml", "github.event_name == 'workflow_dispatch' && inputs.release_tag != ''"
        text = read(os.path.join(ROOT, rel))
        line, needs = f"    if: >-\n      {asked}\n", "    needs: [build-ios, test-ios, release-ios]\n"
        self.assertEqual((text.count(line), text.count(needs)), (1, 1))
        only_if, must_need = f"ios.yml: publish-ios must run only if `{asked}`", "ios.yml: publish-ios must need release-ios"
        for why, old, new, message in (
                ("a tag as well", line, f"    if: >-\n      startsWith(github.ref, 'refs/tags/android-v') ||\n      ({asked})\n", only_if),
                ("every manual run", line, "    if: >-\n      github.event_name == 'workflow_dispatch'\n", only_if),
                ("no condition", line, "", only_if),
                ("a run that uploads nothing", needs, "    needs: [build-ios, test-ios]\n", must_need)):
            with self.subTest(why):
                self.write(rel, text.replace(old, new))
                self.refused(message)

    def install_of(self, name: str) -> tuple[str, str, str]:
        """A workflow's path, its text and its one pip command, continued line included."""
        rel = f".github/workflows/{name}"
        text = read(os.path.join(ROOT, rel))
        found = re.findall(r"^ +(python3? -m pip install [^\n]*\\\n[^\n]*)$", text, re.M)
        self.assertEqual(len(found), 1, f"{name} no longer has exactly one pip install over two lines")
        self.assertEqual(text.count(found[0]), 1)
        return rel, text, found[0]

    def test_packages_that_float_beside_a_stores_key(self) -> None:
        for name, key, _ in HASHED:
            rel, text, install = self.install_of(name)
            flat = re.sub(r"\\\n\s*", "", install)
            for why, new in (("two exact versions, the rest open", "python3 -m pip install --user 'google-auth==2.63.7' 'requests==2.34.2'"),
                             ("no hashes asked for", flat.replace(" --require-hashes", "")),
                             ("source packages allowed", flat.replace(" --only-binary=:all:", "")),
                             ("one more install behind the good one", f"{flat} && pip install pyjwt"),
                             ("one more install after a semicolon", f"{flat}; python3 -m pip install pyjwt"),
                             ("an option before the word install", "python3 -m pip --quiet install pyjwt"),
                             ("fetched now, installed later", "python3 -m pip download -d wheels pyjwt")):
                with self.subTest(name=name, why=why):
                    self.assertNotEqual(new, flat)
                    self.write(rel, text.replace(install, new))
                    self.refused(f"{name}: holds {key} but runs `")
            for other in ("pipx run zizmor", "uvx zizmor", "uv pip install zizmor", "easy_install zizmor"):
                with self.subTest(name=name, other=other):
                    self.write(rel, text.replace(install, other))
                    self.refused(f"{name}: holds {key}, so only pip with hashes may fetch Python packages, but it runs `{other}`")
            self.write(rel, text)

    def test_a_key_spelled_another_way_is_still_a_key(self) -> None:
        for expression in ("secrets['PLAY_SERVICE_ACCOUNT_JSON']", "Secrets.Play_Service_Account_Json", "secrets.APPSTORE_API_KEY_BASE64"):
            with self.subTest(expression):
                self.write(".github/workflows/zz.yml", "jobs:\n  a:\n    runs-on: ubuntu-24.04\n    steps:\n"
                           f"      - run: pip install requests\n        env:\n          K: ${{{{ {expression} }}}}\n")
                self.refused("but runs `- run: pip install requests` without --require-hashes")

    def test_a_list_with_an_entry_that_floats(self) -> None:
        for rel in sorted({lst for _, _, lst in HASHED}):
            text = read(os.path.join(ROOT, rel))
            entry = re.search(r"^requests==\S+ \\\n    --hash=sha256:[0-9a-f]{64}\n", text, re.M).group(0)
            for why, new in (("no hash", "requests==2.34.2\n"), ("no version", "requests\n"), ("a range", "requests>=2.34\n"),
                             ("another index", entry + "--extra-index-url https://example.com/simple\n"),
                             ("another list", entry + "-r more.txt\n")):
                with self.subTest(rel=rel, why=why):
                    self.write(rel, text.replace(entry, new))
                    self.refused(f"{rel}: every entry needs name==version and --hash=sha256:")
            self.write(rel, text)

    def test_a_list_that_is_not_there(self) -> None:
        os.remove(os.path.join(self.root, PLAY_LIST))
        self.refused("cannot read ")

    def test_installs_that_pass(self) -> None:
        head = "jobs:\n  a:\n    runs-on: ubuntu-24.04\n    steps:\n"
        for why, step in (("no store's key in the workflow", "      - run: pip install requests\n"),
                          ("a comment beside a key", f"      # pip install requests would float\n      - run: echo ${{{{ secrets.{PLAY_KEY} }}}}\n")):
            with self.subTest(why):
                self.write(".github/workflows/zz.yml", head + step)
                rc, out = self.guard()
                self.assertEqual(rc, 0, out)

    def test_a_second_run_that_undoes_the_edited_notes(self) -> None:
        text = read(os.path.join(ROOT, ANDROID))
        create, again = "      - name: Create draft GitHub Release\n", "      - name: Replace the files of the existing draft\n"
        when = [f"        if: steps.existing.outputs.draft == '{there}'\n" for there in ("false", "true")]
        self.assertEqual([text.count(s) for s in (LOOK_STEP, "        id: existing\n", create, when[0], again, when[1])], [1] * 6)
        uses = re.search(r"^        uses: softprops/action-gh-release@.*\n", text, re.M).group(0)
        steps, first = "draft-release must end with the steps", "'Create draft GitHub Release' must set `"
        exact, same = "'Replace the files of the existing draft' must set exactly", "must name the same files"
        env, tag = "the tag of the two steps after it", "${{ steps.tag.outputs.tag }}"
        draft, source, play = "  draft-release:\n", "  xray-source-release:\n", "  play-upload:\n"
        free = "must have no continue-on-error: and no always(), cancelled(), failure() or success() of its own"
        cases = [
            ("no look", LOOK_STEP, LOOK_STEP, "      - name: Something else\n", steps),
            ("no second step", again, uses, "        run: 'true'\n", steps),
            ("another step uses the action", LOOK_STEP, LOOK_STEP, "      - name: One more\n" + uses + LOOK_STEP, steps),
            ("another step edits the notes", LOOK_STEP, LOOK_STEP,
             "      - name: One more\n        run: gh release edit \"$T\" --notes x\n" + LOOK_STEP, steps),
            ("a step after the look", create, create, "      - name: One more\n        run: 'true'\n" + create, steps),
            ("the look may fail", LOOK_STEP, LOOK_STEP, LOOK_STEP + "        continue-on-error: true\n", "and no if: or"),
            ("the look only sometimes", LOOK_STEP, LOOK_STEP, LOOK_STEP + "        if: github.run_attempt > 1\n", "and no if: or"),
            ("the look without its id", LOOK_STEP, "        id: existing\n", "", "must have id: existing"),
            ("the look for another tag", LOOK_STEP, f"          TAG: {tag}\n", "          TAG: ${{ github.ref_name }}\n", env),
            ("the first step always", create, when[0], "", "must run only if steps.existing.outputs.draft == 'false'"),
            ("the second step always", again, when[1], "", "must run only if steps.existing.outputs.draft == 'true'"),
            ("a file only the first time", again, "            release-apk/BUILDINFO.txt\n", "", same),
            ("a file only the second time", create, "            release-apk/*.aab\n", "", same),
            ("the source does not wait", source, ", draft-release]\n", "]\n", "xray-source-release must wait for draft-release"),
            ("the Play upload does not wait", play, ", xray-source-release]\n", "]\n", "play-upload must wait for xray-source-release"),
            ("the look's job may fail", draft, "    steps:\n", "    continue-on-error: true\n    steps:\n", f"draft-release {free}"),
            ("the source all the same", source, "    if: ${{ ", "    if: ${{ always() && ", f"xray-source-release {free}"),
            ("the source also on a tag", source, "    if: ${{ ", "    if: ${{ success() || github.event_name == 'push' && ", f"xray-source-release {free}"),
            ("the Play upload all the same", play, "    if: ${{ ", "    if: ${{ !Cancelled() && ", f"play-upload {free}")]
        for key, value, other in (("tag_name", tag, "${{ github.ref_name }}"), ("target_commitish", "${{ github.sha }}", "main"),
                                  ("draft", "true", "false"), ("prerelease", "true", "false")):
            line = f"          {key}: {value}\n"
            for why, new in (("gone", ""), ("another", f"          {key}: {other}\n")):
                cases += [(f"the first step, {key} {why}", create, line, new, first + line.strip()),
                          (f"the second step, {key} {why}", again, line, new, exact)]
        pre = "          prerelease: true\n"
        for more in ("body: made up", "Body: made up", '"body": made up', "body_path: made-up.md", "name: made up",
                     "generate_release_notes: true", "append_body: true"):
            cases.append((f"the second step with {more}", again, pre, f"{pre}          {more}\n", exact))
        token = "          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}\n"
        cases.append(("the notes as the action's own variable", again, token, token + "          INPUT_BODY: made up\n", exact))
        for why, at, old, new, message in cases:
            with self.subTest(why):
                start = text.index(at)
                self.assertIn(old, text[start:])
                self.write(ANDROID, text[:start] + text[start:].replace(old, new, 1))
                self.refused(message)

    def test_a_job_that_does_not_wait_for_the_tag_check(self) -> None:
        for name, waiting in (("android.yml", 5), ("ios.yml", 2), ("macos.yml", 3)):
            rel = f".github/workflows/{name}"
            text = read(os.path.join(ROOT, rel))
            needs = "    needs: tag-on-main\n"
            jobs = re.findall(rf"^  ([a-z-]+):\n(?:(?!  [a-z-]+:\n).*\n)*?{needs}", text, re.M)
            self.assertEqual((len(jobs), text.count(needs)), (waiting, waiting), jobs)
            parts = text.split(needs)
            for i, job in enumerate(jobs):
                start = needs.join(parts[:i + 1])
                rest = needs.join(parts[i + 1:])
                with self.subTest(rel=rel, job=job, why="no needs:"):
                    self.write(rel, start + rest)
                    self.refused(f"{name}: job {job} must need tag-on-main, directly or through a job it needs")
                with self.subTest(rel=rel, job=job, why="needs: commented out"):
                    self.write(rel, start + "    #" + needs.lstrip() + rest)
                    self.refused(f"{name}: job {job} must need tag-on-main")
            with self.subTest(rel=rel, why="none waits"):
                self.write(rel, text.replace(needs, ""))
                self.refused(f"{name}: job {jobs[0]} must need tag-on-main")
            for key in ("extra:", "extra:  # only on Mondays", "'extra':", '"extra": &extra', "extra: {}"):
                with self.subTest(rel=rel, why="a new job", key=key):
                    self.write(rel, text.rstrip("\n") + f"\n\n  {key}\n    runs-on: ubuntu-24.04\n    steps:\n      - run: true\n")
                    self.refused(f"{name}: job extra must need tag-on-main")
            with self.subTest(rel=rel, why="a new job in the last line, without a line end"):
                self.write(rel, text.rstrip("\n") + "\n\n  extra: {}")
                self.refused(f"{name}: job extra must need tag-on-main")
            for condition in ("if: always()", "'if': always()", '"if": always()', "if : always()",
                              "if: >-\n     always()", "if: ${{ !cancelled() }}", "if: success() || github.ref == 'x'", "if: >-\n      github.ref == 'x' ||\n      Always ()",
                              "if: >-\n      github.ref == 'x' ||\n\n      failure()", "# why\n  # at two spaces\n    if: always()"):
                extra = f"\n\n  extra:\n    needs: tag-on-main\n    {condition}\n    runs-on: ubuntu-24.04\n    steps:\n      - run: true\n"
                with self.subTest(rel=rel, why=condition):
                    self.write(rel, text.rstrip("\n") + extra)
                    self.refused(f"{name}: job extra must not run after a failed tag-on-main")
            with self.subTest(rel=rel, why="the condition is the last line, without a line end"):
                self.write(rel, text.rstrip("\n") + "\n\n  extra:\n    needs: tag-on-main\n    steps:\n      - run: true\n    if: always()")
                self.refused(f"{name}: job extra must not run after a failed tag-on-main")
            with self.subTest(rel=rel, why="a new job that waits is fine, also with a step that always runs"):
                self.write(rel, text.rstrip("\n") + "\n\n  extra:\n    needs: [tag-on-main]\n    if: github.ref == 'x'\n    steps:\n      - run: true\n        if: always()\n")
                self.assertEqual(self.guard()[0], 0)
            self.write(rel, text)

    def in_other_files(self, step: str):
        """Put one step into a new workflow, then into a new composite action; yields the file's path."""
        step = textwrap.indent(textwrap.dedent(step), "      ")
        for rel, head in ((".github/workflows/zz.yml", "jobs:\n  a:\n    runs-on: ubuntu-24.04\n    steps:\n"),
                          (".github/actions/zz/action.yml", "runs:\n  using: composite\n  steps:\n")):
            self.write(rel, head + step)
            yield rel
            os.remove(os.path.join(self.root, rel))

    def test_another_workflow_and_a_composite_action(self) -> None:
        for env_file in ENV_FILES:
            for rel in self.in_other_files(f"""\
                    - name: Export
                      shell: bash
                      run: |
                        {{
                          echo "RELEASE_STORE_PASSWORD=$PW"
                        }} >> "{env_file}"
                    """):
                with self.subTest(rel=rel, env_file=env_file):
                    self.refused(f"{rel}: step 'Export' names a RELEASE_* signing value and writes to GITHUB_ENV")

    def test_another_file_that_reads_the_key_vault(self) -> None:
        for name in ("android-keystore-base64", "android-store-password", "android-key-alias", "Android-Key-Password"):
            for rel in self.in_other_files(f"""\
                    - name: Read
                      shell: bash
                      run: az keyvault secret show --vault-name v --name {name}
                    """):
                with self.subTest(rel=rel, name=name):
                    self.refused(f"{rel}: only android.yml's step 'Retrieve Android keystore from Azure Key Vault' may read")

    def test_other_files_that_pass(self) -> None:
        for why, command in (("the github context's event", 'echo "RELEASE_STORE_FILE ${{ github.event_name }}"'),
                             ("the fingerprint", "az keyvault secret show --vault-name v --name android-signing-cert-fingerprint"),
                             ("a comment", "true\n      # android-key-password is in android.yml only")):
            for rel in self.in_other_files(f"- name: Fine\n  shell: bash\n  run: {command}\n"):
                with self.subTest(why, rel=rel):
                    rc, out = self.guard()
                    self.assertEqual(rc, 0, out)


# `az` and `keytool` as functions: a function wins over any program on PATH, so
# the real ones can never run here. Every value is made up.
STUBS = """\
az() {
  local name=""
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "--name" ]; then name="$2"; fi
    shift
  done
  case "$name" in
    android-keystore-base64) echo "ZmFrZQ==" ;;
    android-store-password) echo "made-up-store" ;;
    android-key-alias) echo "made-up-alias" ;;
    android-key-password) echo "made-up-key" ;;
    android-signing-cert-fingerprint) [ -n "$VAULT_FP" ] && echo "$VAULT_FP" ;;
    *) return 9 ;;
  esac
}
keytool() { echo "  SHA256: CC:DD"; }
"""


class StepTest(unittest.TestCase):
    """What the steps write, print and remove, not how they are spelled."""

    def setUp(self) -> None:
        self.tmp = tempfile.mkdtemp(prefix="release-steps-").replace(os.sep, "/")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.commands = f"{self.tmp}/_runner_file_commands"
        os.mkdir(self.commands)

    def run_step(self, head: str, vault_fp: str = "AA:BB", printed: str = "printed") -> None:
        """Run one step's own script; `printed` names the file that gets what it prints."""
        step = read(os.path.join(ROOT, ANDROID)).split(head, 1)[1]
        body = re.search(r"^        run: (?:\|\n((?:          [^\n]*\n|[ \t]*\n)+)|([^\n]+\n))", step, re.M)
        self.assertIsNotNone(body, "the step has no run:")
        script = f"{self.tmp}/step.sh"
        with open(script, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(f'exec >> "{self.commands}/{printed}"\n' + STUBS + textwrap.dedent(body.group(1) or body.group(2)))
        bash = shutil.which("bash")
        self.assertIsNotNone(bash, "this test needs bash")
        env = {**os.environ, "RUNNER_TEMP": self.tmp, "VAULT_NAME": "made-up-vault", "VAULT_FP": vault_fp,
               "GITHUB_ENV": f"{self.commands}/set_env_1", "GITHUB_OUTPUT": f"{self.commands}/set_output_1",
               "SIGNING_CERT_FINGERPRINT_VAR": "", "SIGNING_CERT_FINGERPRINT_SECRET": ""}
        done = subprocess.run([bash, "--noprofile", "--norc", "-eo", "pipefail", script],
                              env=env, capture_output=True, text=True, check=False)
        self.assertEqual(done.returncode, 0, done.stderr)

    def written(self, name: str) -> dict[str, str]:
        return dict(ln.split("=", 1) for ln in read(f"{self.commands}/{name}").splitlines())

    def test_only_the_fingerprint_reaches_github_env(self) -> None:
        for vault_fp, expected in (("AA:BB", "AA:BB"), ("", "CC:DD")):
            with self.subTest(fingerprint="from Key Vault" if vault_fp else "from keytool"):
                for name in ("set_env_1", "set_output_1"):
                    open(f"{self.commands}/{name}", "w", encoding="utf-8").close()
                self.run_step(VAULT_STEP, vault_fp)
                self.assertEqual(self.written("set_env_1"), {"BIRDO_SIGNING_CERT_FINGERPRINT": expected})
                output = self.written("set_output_1")
                self.assertEqual(sorted(output), ["key_alias", "key_password", "store_file", "store_password"])
                self.assertTrue(output["store_file"].endswith("/birdo-release.jks"))
                self.assertEqual((output["store_password"], output["key_alias"], output["key_password"]),
                                 ("made-up-store", "made-up-alias", "made-up-key"))

    def test_each_value_is_masked_before_it_is_written(self) -> None:
        # The step prints into its own output file here, so the file keeps the order.
        self.run_step(VAULT_STEP, printed="set_output_1")
        lines = read(f"{self.commands}/set_output_1").splitlines()
        for value in ("made-up-store", "made-up-alias", "made-up-key"):
            with self.subTest(value):
                found = [ln for ln in lines if value in ln]
                self.assertEqual(found[0], f"::add-mask::{value}")
                self.assertEqual(len(found), 2, found)

    def test_the_clean_up_removes_the_keystore_and_the_output_files(self) -> None:
        keystore = f"{self.tmp}/birdo-release.jks"
        for path in (keystore, *(f"{self.commands}/{n}" for n in ("set_output_1", "set_output_2", "set_env_1"))):
            open(path, "w", encoding="utf-8").close()
        for run in ("first", "again, with nothing left to remove"):
            with self.subTest(run):
                self.run_step(CLEAN_STEP)
                self.assertFalse(os.path.exists(keystore))
                self.assertEqual(sorted(os.listdir(self.commands)), ["printed", "set_env_1"])


# (workflow, its upload step, the file that step looks for)
UPLOAD_STEPS = ((".github/workflows/ios.yml", "      - name: Upload to TestFlight\n", "app.ipa"),
                (".github/workflows/macos.yml", "      - name: Upload to App Store Connect\n", "app.pkg"))
TAKEN = "ENTITY_ERROR.ATTRIBUTE.INVALID.DUPLICATE previousBundleVersion : "


class UploadTest(unittest.TestCase):
    """The upload steps' own scripts, with `xcrun` replaced by a function: nothing is uploaded."""

    def run_step(self, rel: str, head: str, file: str, event: str, attempt: int, answer: str, rc: int) -> tuple[int, str]:
        step = read(os.path.join(ROOT, rel)).split(head, 1)[1]
        body = re.search(r"^        run: \|\n((?:          [^\n]*\n|[ \t]*\n)+)", step, re.M)
        self.assertIsNotNone(body, "the step has no run:")
        with tempfile.TemporaryDirectory(prefix="release-upload-") as tmp:
            tmp = tmp.replace(os.sep, "/")
            os.mkdir(f"{tmp}/export")
            open(f"{tmp}/export/{file}", "w", encoding="utf-8").close()
            with open(f"{tmp}/step.sh", "w", encoding="utf-8", newline="\n") as fh:
                fh.write(f"xcrun() {{ echo '{answer}'; return {rc}; }}\n" + textwrap.dedent(body.group(1)))
            env = {**os.environ, "RUNNER_TEMP": tmp, "BIRDO_PROJECT_VERSION": "10442", "API_KEY_ID": "made-up",
                   "API_ISSUER_ID": "made-up", "GITHUB_EVENT_NAME": event, "GITHUB_RUN_ATTEMPT": str(attempt)}
            bash = shutil.which("bash")
            self.assertIsNotNone(bash, "this test needs bash")
            done = subprocess.run([bash, "--noprofile", "--norc", "-eo", "pipefail", f"{tmp}/step.sh"],
                                  env=env, capture_output=True, text=True, encoding="utf-8", check=False)
            return done.returncode, done.stdout + done.stderr

    def test_a_build_number_that_apple_already_has(self) -> None:
        nothing, done = "so this run uploaded nothing", "Nothing to do."
        for rel, head, file in UPLOAD_STEPS:
            for why, event, attempt, answer, rc, wanted, words in (
                    ("a manual run", "workflow_dispatch", 1, TAKEN + "10442", 1, 1, nothing),
                    ("a manual run, repeated", "workflow_dispatch", 2, TAKEN + "10442", 1, 1, nothing),
                    ("a tag's first run", "push", 1, TAKEN + "10442", 1, 1, nothing),
                    ("a tag's repeated run", "push", 2, TAKEN + "10442", 1, 0, done),
                    ("a repeated run against a higher number", "push", 2, TAKEN + "10443", 1, 1, "altool upload failed"),
                    ("another failure", "push", 2, "no network", 1, 1, "altool upload failed"),
                    ("a manual run that uploads", "workflow_dispatch", 1, "UPLOAD SUCCEEDED", 0, 0, "UPLOAD SUCCEEDED")):
                with self.subTest(rel=rel, why=why):
                    got, out = self.run_step(rel, head, file, event, attempt, answer, rc)
                    self.assertEqual(got, wanted, out)
                    self.assertIn(words, out)


class DraftTest(unittest.TestCase):
    """The look for an existing release: the step's own script, with `gh` and `sleep` replaced by functions."""

    TAG = "android-v9.9.9"
    LACKS = "notes lack this commit"
    # None of these is TAG's own release. The first one is what TAG's first run publishes beside the draft.
    OTHERS = ("xray-source-android-v9.9.9 draft=false", "android-v9.9.8 draft=false", "android-v9.9.99 draft=false",
              "android-v9x9.9 draft=false", "android-v9.9.9-rc1 draft=true", "old-android-v9.9.9 draft=true",
              f"old-android-v9.9.9 {LACKS}", f"android-v9.9x9 {LACKS}")
    # What the filter in it prints is checked in test_what_the_filter_prints.
    CALL = (r'api --paginate repos/made/up/releases?per_page=100 --jq .[] | "\(.tag_name) draft=\(.draft)", '
            r'(select(.draft and ((.body // "") | contains("c0ffee12") | not)) | "\(.tag_name) notes lack this commit")')
    # `gh` answers this call only. A try that fails has printed a part of the list already.
    STUBS = """\
sleep() { :; }
gh() {
  echo x >> "$GITHUB_OUTPUT.tries"
  if [ "$*" != "$CALL" ]; then echo "not the wanted call: gh $*" >&2; return 9; fi
  if [ "$(grep -c x "$GITHUB_OUTPUT.tries")" -le "$FAILURES" ]; then echo "android-v9.9.8 draft=false"; return 1; fi
  printf '%s' "$RELEASES"
}
"""

    def look(self, releases: tuple[str, ...], failures: int = 0) -> tuple[int, str, str, int]:
        """Exit code, what it prints, its outputs and the calls of `gh`, of which the first `failures` fail."""
        step = read(os.path.join(ROOT, ANDROID)).split(LOOK_STEP, 1)[1]
        body = re.search(r"^        run: \|\n((?:          [^\n]*\n|[ \t]*\n)+)", step, re.M)
        self.assertIsNotNone(body, "the step has no run:")
        with tempfile.TemporaryDirectory(prefix="release-look-") as tmp:
            tmp = tmp.replace(os.sep, "/")
            with open(f"{tmp}/step.sh", "w", encoding="utf-8", newline="\n") as fh:
                fh.write(self.STUBS + textwrap.dedent(body.group(1)))
            for name in ("output", "output.tries"):
                open(f"{tmp}/{name}", "w", encoding="utf-8").close()
            env = {**os.environ, "GITHUB_OUTPUT": f"{tmp}/output", "GITHUB_REPOSITORY": "made/up", "GITHUB_SHA": "c0ffee12",
                   "TAG": self.TAG, "CALL": self.CALL, "FAILURES": str(failures), "RELEASES": "".join(f"{r}\n" for r in releases)}
            bash = shutil.which("bash")
            self.assertIsNotNone(bash, "this test needs bash")
            done = subprocess.run([bash, "--noprofile", "--norc", "-eo", "pipefail", f"{tmp}/step.sh"],
                                  env=env, capture_output=True, text=True, encoding="utf-8", check=False)
            return done.returncode, done.stdout + done.stderr, read(f"{tmp}/output"), len(read(f"{tmp}/output.tries").splitlines())

    def test_a_draft_may_be_written(self) -> None:
        draft, lacks = f"{self.TAG} draft=true", f"{self.TAG} {self.LACKS}"
        for why, releases, says in (("no release at all", (), []), ("only others", self.OTHERS, []),
                                    ("a draft", (*self.OTHERS, draft), ["notice"]), ("a draft, first", (draft, *self.OTHERS), ["notice"]),
                                    ("a draft with the notes of another commit", (*self.OTHERS, draft, lacks), ["warning"])):
            for failures in (0, 2):
                with self.subTest(why, failures=failures):
                    rc, out, output, tries = self.look(releases, failures)
                    self.assertEqual((rc, output, tries), (0, f"draft={'true' if says else 'false'}\n", failures + 1), out)
                    self.assertEqual(re.findall(rf"(?m)^::(\w+)::{re.escape(self.TAG)} already has a draft release.* c0ffee12", out), says, out)
                    self.assertNotIn("::error::", out)

    def test_it_stops(self) -> None:
        draft, published = f"{self.TAG} draft=true", f"{self.TAG} draft=false"
        done, unread = f"::error::{self.TAG} is already published", "::error::could not list the releases"
        for why, releases, failures, message in (
                ("published", (*self.OTHERS, published), 0, done), ("published, seen at the third try", (published,), 2, done),
                ("published, and a draft before it", (draft, published), 0, done),
                ("published, and a draft after it", (published, draft), 0, done),
                ("the list cannot be read", self.OTHERS, 3, unread)):
            with self.subTest(why):
                rc, out, output, tries = self.look(releases, failures)
                self.assertEqual((rc, output, tries), (1, "", min(failures + 1, 3)), out)
                self.assertIn(message, out)

    def test_what_the_filter_prints(self) -> None:
        jq = shutil.which("jq")
        if jq is None and not os.environ.get("CI"):
            self.skipTest("this test needs jq")
        self.assertIsNotNone(jq, "this test needs jq")
        releases = [{"tag_name": tag, "draft": draft, "body": body} for tag, draft, body in (
            ("published", False, "**Commit:** `beef3456`"), ("this-commit", True, "Edited.\n**Commit:** `c0ffee12`\n"),
            ("another-commit", True, "Edited.\n**Commit:** `beef3456`\n"), ("no-notes", True, None))]
        done = subprocess.run([jq, "-r", self.CALL.split(" --jq ", 1)[1]], input=json.dumps(releases),
                              capture_output=True, text=True, encoding="utf-8", check=False)
        self.assertEqual(done.stdout.splitlines(), [
            "published draft=false", "this-commit draft=true", "another-commit draft=true", f"another-commit {self.LACKS}",
            "no-notes draft=true", f"no-notes {self.LACKS}"], done.stderr)


class StartTest(unittest.TestCase):
    """The `if:` of both upload jobs, worked out for every start that can occur."""

    def uploads(self, rel: str, job: str, event: str, ref: str, variable: str, box: bool) -> bool:
        text = read(os.path.join(ROOT, rel)).split(f"\n  {job}:\n", 1)[1]
        found = re.search(r"^    if: >-\n((?:      [^\n]*\n)+)", text, re.M)
        self.assertIsNotNone(found, f"{rel}: {job} has no if:")
        parts = {  # any other part is a KeyError: add it here together with its starts below
            "github.event_name == 'push'": event == "push",
            "github.event_name == 'workflow_dispatch'": event == "workflow_dispatch",
            "startsWith(github.ref, 'refs/tags/android-v')": ref.startswith("refs/tags/android-v"),
            "startsWith(github.ref, 'refs/tags/mac-v')": ref.startswith("refs/tags/mac-v"),
            "vars.TESTFLIGHT_ON_TAG == 'true'": variable.lower() == "true",  # GitHub ignores case
            "inputs.upload_testflight": box,
            "inputs.upload_appstore": box,
        }
        ways = " ".join(found.group(1).split()).split(" || ")
        return any([all([parts[part] for part in way[1:-1].split(" && ")]) for way in ways])

    def test_who_uploads_to_apple(self) -> None:
        for rel, job, tag, by_variable in ((".github/workflows/ios.yml", "release-ios", "refs/tags/android-v1.4.42", True),
                                           (".github/workflows/macos.yml", "release-macos", "refs/tags/mac-v1.4.42", False)):
            for variable in ("", "false", "1", "true", "TRUE"):
                with self.subTest(rel=rel, start="a pushed release tag", variable=variable):
                    wanted = variable.lower() == "true" if by_variable else True
                    self.assertEqual(self.uploads(rel, job, "push", tag, variable, False), wanted)
                for ref in (tag, "refs/heads/main"):
                    for box in (False, True):
                        with self.subTest(rel=rel, start="a manual run", ref=ref, variable=variable, box=box):
                            self.assertEqual(self.uploads(rel, job, "workflow_dispatch", ref, variable, box), box)


if __name__ == "__main__":
    unittest.main()
