#!/usr/bin/env python3
"""Assert the release and Apple-CI gates are wired (MR-2102, MR-2060, MR-1802).

The release workflows run only on tags and dispatches, so a gate dropped from
one of them would first be noticed on release day, by its absence. This reads
the workflow files on every pull request (the required "Lint Check" job) and
fails if any of these stops holding:

  * every actions/setup-go step in the Apple workflows reads iosApp/.go-version,
    and that file holds one exact Go version (no `stable`, no `1.x`);
  * macos.yml's upload needs a unit-test job, as ios.yml's TestFlight upload
    needs test-ios, and both test jobs run the XCTest bundle and assert with
    scripts/check_xctest_suites_ran.sh that every suite in its sources ran;
  * ios.yml uploads to TestFlight on a pushed android-v* tag only while the
    repository variable TESTFLIGHT_ON_TAG is 'true', or on a dispatch that asks;
    macos.yml uploads only on a pushed mac-v* tag or on a dispatch that asks;
  * ios.yml puts an iOS file on a GitHub release only on a dispatch that names
    the release, never on a tag, and only after that run's upload to TestFlight
    (MR-3553);
  * the three release workflows stop, in their first job, a tag that does not
    name the version of its commit (MR-3159), and every other job waits for that
    job and does not run when it failed (MR-3310);
  * a workflow that can read the App Store Connect key or the Google Play key
    installs Python packages only with pip, --require-hashes and
    --only-binary=:all:, from a requirements file with a hash for each package;
  * fdroid.yml collects the same releases its guard admits: no drafts and no
    prereleases;
  * android.yml's draft release targets the built commit and is a prerelease
    on purpose (`prerelease: true`, not an expression); a second run for the same
    tag replaces a draft's files only, and at a published release it stops, with all that comes after it;
  * android.yml hands the release signing values to the one step that signs and
    to no other, and no workflow or composite action writes them to $GITHUB_ENV
    (MR-2951: that would put them in every later step's environment) or reads
    them from Key Vault itself; its clean-up step always runs, removes the
    keystore and the step output files, and comes before the next action;
  * apple-ci.yml and codeql-swift.yml have no workflow-level `paths:` filter (a
    required check that never starts blocks the merge); each job but `changes`
    needs `changes` and skips only when it positively said 'false';
  * the certificate pin expiry is checked by scripts/check_pin_expiry.sh, in
    both android-ci.yml (pull requests) and android.yml (the Play release), and
    no workflow parses the pin-set expiration itself or says the app will "fail
    to connect" (MR-1669: past the date Android stops enforcing the pin-set).

Plain text, standard library only: the files are this repo's own, and a
formatting change that breaks a pattern fails here loudly, not silently.

Usage: scripts/check_release_workflow_gates.py [repo-root]
Test:  python3 scripts/tests/check_release_workflow_gates_test.py (the signing values, the uploads to Apple,
       the version in the tag, the Python packages beside a store's key)
"""
import os
import re
import sys

ROOT = sys.argv[1] if len(sys.argv) > 1 else "."
WF = os.path.join(ROOT, ".github", "workflows")
APPLE_WORKFLOWS = ["ios.yml", "macos.yml", "apple-ci.yml", "codeql-swift.yml", "codeql-swift-macos.yml"]
GO_PIN = "iosApp/.go-version"
# The keys that can publish in a store, by name: an expression can spell the
# context in more than one way, and ignores letter case.
STORE_KEY = re.compile(r"\b(?:APPSTORE_API_KEY_BASE64|PLAY_SERVICE_ACCOUNT_JSON)\b", re.I)
# Every way a run script may fetch Python packages; only pip, with hashes, is allowed beside such a key.
PIP = re.compile(r"\bpip3?(?:\.\d+)?\s(?:.*\s)?(?:install|download|wheel)\b")
OTHER_INSTALLER = re.compile(r"\b(?:pipx|uvx|easy_install|pipenv|poetry|conda|mamba)\b|\buv\s+(?:pip|run|tool|add|sync)\b")
# The whole `if:` of a job that uploads to Apple or puts an iOS file on a release:
# a second way in would show here.
UPLOAD_IF = {
    ("ios.yml", "release-ios"):
        "(github.event_name == 'push' && startsWith(github.ref, 'refs/tags/android-v')"
        " && vars.TESTFLIGHT_ON_TAG == 'true')"
        " || (github.event_name == 'workflow_dispatch' && inputs.upload_testflight)",
    ("ios.yml", "publish-ios"):
        "github.event_name == 'workflow_dispatch' && inputs.release_tag != ''",
    ("macos.yml", "release-macos"):
        "(github.event_name == 'push' && startsWith(github.ref, 'refs/tags/mac-v'))"
        " || (github.event_name == 'workflow_dispatch' && inputs.upload_appstore)",
}
# The whole step of job `tag-on-main` that compares the tag with version.properties.
TAG_STEP = """\
      - name: Require the tag to name the version of this commit
        if: startsWith(github.ref, 'refs/tags/%s')%s
        run: bash .github/scripts/require-tag-matches-version.sh %s
"""
BY_HAND = """ || (github.event_name == 'workflow_dispatch' && inputs.release_tag != '')
        env:
          RELEASE_TAG: ${{ inputs.release_tag }}"""
TAG_STEPS = {
    "android.yml": TAG_STEP % ("android-v", BY_HAND, "android-v"),
    "ios.yml": TAG_STEP % ("android-v", BY_HAND, "android-v"),
    "macos.yml": TAG_STEP % ("mac-v", "", "mac-v"),  # it has no release_tag input
}
PIN_SCRIPT = "scripts/check_pin_expiry.sh"
PIN_RUN = f"run: bash {PIN_SCRIPT} app/src/main/res/xml/network_security_config.xml"

failures = []


def fail(msg):
    failures.append(msg)


def read(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read()
    except OSError as exc:
        fail(f"cannot read {path}: {exc}")
        return ""


def top_level(text, key):
    """The lines of a top-level YAML key's block (`key:` up to the next column-0 key)."""
    m = re.search(rf"^{re.escape(key)}:.*?(?=^[A-Za-z_]|\Z)", text, re.M | re.S)
    return m.group(0) if m else ""


def jobs_of(text):
    """{job id: block text} for the jobs: map, without the comment lines. Whatever starts at two spaces is a job."""
    out = {}
    for m in re.finditer(r"^  ([^\s:][^:\n]*):([^\n]*(?:\n.*?)?)(?=^  \S|\Z)", top_level(code(text), "jobs"), re.M | re.S):
        out[m.group(1).strip("'\"")] = m.group(2)
    return out


def needs_of(block):
    m = re.search(r"^    needs:\s*(\[[^\]]*\]|\S+)", block, re.M)
    if not m:
        return []
    return [n.strip() for n in m.group(1).strip("[]").split(",") if n.strip()]


def code(text):
    """The text without its comment-only lines (YAML's and the run scripts')."""
    return "".join(ln for ln in text.splitlines(True) if not ln.lstrip().startswith("#"))


def steps_of(text):
    """[(name, block)] for every step (any `- ` list item), comments dropped; "" when it has no name."""
    out = []
    for m in re.finditer(r"^( *)- [^\n]*\n(?:\1  [^\n]*\n|[ \t]*\n)*", code(text), re.M):
        name = re.search(rf"^{m.group(1)}(?:- |  )name: *([^\n]*)$", m.group(0), re.M)
        out.append((name.group(1).strip() if name else "", m.group(0)))
    return out


# -- Go pinned to one exact version --------------------------------------------
pin = read(os.path.join(ROOT, GO_PIN)).strip()
if not re.fullmatch(r"\d+\.\d+\.\d+", pin):
    fail(f"{GO_PIN} must hold one exact Go version (e.g. 1.27.2), found {pin!r}")
for name in APPLE_WORKFLOWS:
    text = read(os.path.join(WF, name))
    steps = re.findall(r"uses: actions/setup-go@[^\n]*\n((?:[ \t]+[^\n]*\n)*)", text)
    if not steps:
        fail(f"{name}: no actions/setup-go step found (the libwg-go build needs Go)")
    for i, step in enumerate(steps, 1):
        with_block = step.split("- ")[0]
        if f"go-version-file: {GO_PIN}" not in with_block or re.search(r"\bgo-version:", with_block):
            fail(f"{name}: setup-go step {i} must read go-version-file: {GO_PIN} and nothing else")

# -- The Mac App Store upload needs the tests ----------------------------------
for name, upload, test in [("macos.yml", "release-macos", "unit-tests"), ("ios.yml", "release-ios", "test-ios")]:
    jobs = jobs_of(read(os.path.join(WF, name)))
    if upload not in jobs:
        fail(f"{name}: no {upload} job")
        continue
    if test not in needs_of(jobs[upload]):
        fail(f"{name}: {upload} must need {test}; it needs {needs_of(jobs[upload])}")
    block = jobs.get(test, "")
    if "xcodebuild test" not in block or "-only-testing:BirdoVPNTests" not in block:
        fail(f"{name}: {test} must run `xcodebuild test -only-testing:BirdoVPNTests`")
    if "continue-on-error" in block:
        fail(f"{name}: {test} must not be continue-on-error")
    if "scripts/check_xctest_suites_ran.sh" not in block:
        fail(f"{name}: {test} must assert the suites ran (scripts/check_xctest_suites_ran.sh)")

# -- Somebody chose the upload to Apple -----------------------------------------
for (name, upload), wanted in UPLOAD_IF.items():
    block = code(jobs_of(read(os.path.join(WF, name))).get(upload, ""))
    m = re.search(r"^    if: >-\n((?:      [^\n]*\n)+)", block, re.M)
    found = " ".join(m.group(1).split()) if m else ""
    if found != wanted:
        fail(f"{name}: {upload} must run only if `{wanted}`; found `{found}`")
if "release-ios" not in needs_of(jobs_of(read(os.path.join(WF, "ios.yml"))).get("publish-ios", "")):
    fail("ios.yml: publish-ios must need release-ios, so the file is built from the commit that went to Apple (MR-3553)")

# -- A release tag names the version that is built ------------------------------
for name, wanted in TAG_STEPS.items():
    gate = jobs_of(read(os.path.join(WF, name))).get("tag-on-main", "")
    if wanted not in [block.rstrip() + "\n" for _, block in steps_of(gate)]:
        fail(f"{name}: job tag-on-main must have this step, unchanged:\n{wanted}")
    if re.search(r"^    (?:if|continue-on-error):", code(gate), re.M):
        fail(f"{name}: job tag-on-main must always run and must fail the run (no job-level if: or continue-on-error:)")
    # The stop holds only for jobs that wait for it, directly or through a job they need. GitHub skips
    # them when it failed, unless their own if: calls a status function (always() and the others).
    jobs = jobs_of(read(os.path.join(WF, name)))
    waiting = {"tag-on-main"}
    while more := {job for job in jobs if job not in waiting and waiting & set(needs_of(jobs[job]))}:
        waiting |= more
    for job in sorted(set(jobs) - waiting):
        fail(f"{name}: job {job} must need tag-on-main, directly or through a job it needs")
    for job in jobs:
        condition = re.search(r"""^    ["']?if["']?\s*:[^\n]*(?:\n {5,}[^\n]*|\n[ \t]*(?=\n))*""", jobs[job], re.M)
        if condition and re.search(r"\b(?:always|cancelled|failure|success)\s*\(", condition.group(0), re.I):
            fail(f"{name}: job {job} must not run after a failed tag-on-main (a status function in its if:)")

# -- No floating Python packages where a store's key is --------------------------
# App Store Connect: MR-2102. Google Play: MR-3605.
for name in sorted(os.listdir(WF)):
    if not name.endswith((".yml", ".yaml")):
        continue
    text = read(os.path.join(WF, name))
    held = " and ".join(sorted({m.group(0).upper() for m in STORE_KEY.finditer(text)}))
    if not held:
        continue
    # One command each: continued lines joined, `a && b` and the like taken apart.
    for cmd in re.split(r"\n|&&|\|\|?|;", re.sub(r"\\\n\s*", " ", code(text))):
        cmd = cmd.strip()
        if OTHER_INSTALLER.search(cmd):
            fail(f"{name}: holds {held}, so only pip with hashes may fetch Python packages, but it runs `{cmd}`")
        if not PIP.search(cmd):
            continue
        lists = re.findall(r"(?:\s-r\s*|\s--requirement[ =])(\S+)", cmd)
        if "--require-hashes" not in cmd or "--only-binary=:all:" not in cmd or not lists:
            fail(f"{name}: holds {held} but runs `{cmd}` without --require-hashes --only-binary=:all: -r <file>")
        for path in lists:
            for entry in re.split(r"(?<!\\)\n", read(os.path.join(ROOT, path))):
                entry = entry.strip()
                if not entry or entry.startswith("#"):
                    continue
                if not re.match(r"[A-Za-z0-9._-]+==[^\s\\]+", entry) or "--hash=sha256:" not in entry:
                    fail(f"{path}: every entry needs name==version and --hash=sha256:, got {entry.splitlines()[0]!r}")

# -- F-Droid indexes what its guard admits -------------------------------------
fd = read(os.path.join(WF, "fdroid.yml"))
if "github.event.release.prerelease == false" not in fd:
    fail("fdroid.yml: the build job's guard must skip prereleases")
if not re.search(r"select\(\.isDraft==false and \.isPrerelease==false\)", fd):
    fail("fdroid.yml: 'Collect release APKs' must select isDraft==false and isPrerelease==false, like the guard")

# -- The Android draft release ---------------------------------------------------
# Its last three steps, in this order: the look, the first run for a tag, and a second
# run for it, which must leave the notes and a published release alone.
LOOK_STEP = "Is there already a release for this tag?"
DRAFT_STEPS = {"Create draft GitHub Release": "false", "Replace the files of the existing draft": "true"}
LOOK_LINES = ["GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}", "TAG: ${{ steps.tag.outputs.tag }}"]
# Without `draft: true` the action publishes the draft; `prerelease: true` is the owner's decision of 2026-10-01.
FIRST_LINES = ["tag_name: ${{ steps.tag.outputs.tag }}", "target_commitish: ${{ github.sha }}", "draft: true", "prerelease: true"]
SECOND_LINES = [*FIRST_LINES, "fail_on_unmatched_files: false", "files: |", "GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}"]
release_jobs = jobs_of(read(os.path.join(WF, "android.yml")))
draft_steps = steps_of(release_jobs.get("draft-release", ""))
releasing = [step for step, block in draft_steps if re.search(r"action-gh-release@|\bgh\s+(?:release|api)\b", block)]
if not releasing == [step for step, _ in draft_steps][-3:] == [LOOK_STEP, *DRAFT_STEPS]:
    fail(f"android.yml: draft-release must end with the steps {[LOOK_STEP, *DRAFT_STEPS]}, and no other step of it "
         f"may read or write a release; these do: {releasing}")
else:
    blocks = [block for _, block in draft_steps[-3:]]
    look, first, second = [re.findall(r"^          (\S[^\n]*)$", block, re.M) for block in blocks]
    if not re.search(r"^        id: existing$", blocks[0], re.M) or re.search(r"^        (?:if|continue-on-error):", blocks[0], re.M):
        fail(f"android.yml: step '{LOOK_STEP}' must have id: existing, and no if: or continue-on-error:")
    if look[:2] != LOOK_LINES:
        fail(f"android.yml: step '{LOOK_STEP}' must have the env {LOOK_LINES}, the tag of the two steps after it")
    for (step, there), block in zip(DRAFT_STEPS.items(), blocks[1:]):
        if f"\n        if: steps.existing.outputs.draft == '{there}'\n" not in block:
            fail(f"android.yml: step '{step}' must run only if steps.existing.outputs.draft == '{there}'")
    for line in FIRST_LINES:
        if line not in first:
            fail(f"android.yml: step '{list(DRAFT_STEPS)[0]}' must set `{line}`")
    if second != SECOND_LINES:
        fail(f"android.yml: step '{list(DRAFT_STEPS)[1]}' must set exactly {SECOND_LINES}, so that edited notes and the title "
             f"stay and the draft stays a draft; it sets {second}")
    files = [re.findall(r"^          files: \|\n((?:            [^\n]*\n)+)", block, re.M) for block in blocks[1:]]
    if len(files[0]) != 1 or files[0] != files[1]:
        fail("android.yml: both steps of draft-release that write the release must name the same files")
# When the look stops, nothing public may follow: the source release waits for this job, and the Play upload for that one.
for job, before in (("draft-release", ""), ("xray-source-release", "draft-release"), ("play-upload", "xray-source-release")):
    head = re.sub(r"^    steps:\n(?:      [^\n]*\n|[ \t]*\n)*", "", code(release_jobs.get(job, "")), flags=re.M)
    if before and before not in needs_of(head):
        fail(f"android.yml: {job} must wait for {before} (`needs:`), which stops when the release is published already")
    if re.search(r"^    continue-on-error:|\b(?:always|cancelled|failure|success)\s*\(", head, re.M | re.I):
        fail(f"android.yml: {job} must have no continue-on-error: and no always(), cancelled(), failure() or success() of its own: "
             "a published release stops all three jobs")

# -- The release signing values reach one step (MR-2951) -------------------------
# They were written to $GITHUB_ENV, so cosign's installer, upload-artifact and
# every check after the build had the keystore passwords in their environment.
SIGNING = {"RELEASE_STORE_FILE": "store_file", "RELEASE_STORE_PASSWORD": "store_password",
           "RELEASE_KEY_ALIAS": "key_alias", "RELEASE_KEY_PASSWORD": "key_password"}
SIGNING_NAME = re.compile(r"\b(?:" + "|".join(SIGNING) + r")\b")
VAULT_NAME = re.compile(r"\bandroid-(?:keystore-base64|store-password|key-alias|key-password)\b", re.I)
# Every way an expression can reach the Key Vault step's outputs: contexts ignore
# letter case, steps['x'] is steps.x, and steps.* and toJSON(steps) are all of them.
KEYSTORE_OUTPUTS = re.compile(r"\bsteps\s*(?:\.\s*(?:keystore\b|\*)|\[)|\btojson\s*\(\s*steps\s*\)", re.I)
# The file every later step's environment comes from: $GITHUB_ENV, the same path in
# the github context, and the toolkit call that writes it.
ENV_FILE = re.compile(r"GITHUB_ENV\b|\bgithub\s*(?:\.\s*env\b|\[\s*['\"]env['\"]\s*\])|\bexportVariable\b", re.I)
OUTPUT_FILE = re.compile(r"GITHUB_OUTPUT\b|\bgithub\s*(?:\.\s*output\b|\[\s*['\"]output['\"]\s*\])|\bsetOutput\b", re.I)
SIGN_STEP = "Build Release APK and AAB"
VAULT_STEP = "Retrieve Android keystore from Azure Key Vault"
CLEAN_STEP = "Clean up keystore"
CLEAN_LINES = ("if: ${{ always() }}",
               'run: rm -f "$RUNNER_TEMP/birdo-release.jks" "$(dirname "$GITHUB_OUTPUT")"/set_output_*')
FINGERPRINT_LINE = 'echo "BIRDO_SIGNING_CERT_FINGERPRINT=$SIGNING_FP" >> "$GITHUB_ENV"'

action_files = []
for base, _, names in os.walk(os.path.join(ROOT, ".github", "actions")):
    action_files += [os.path.join(base, n) for n in names if n in ("action.yml", "action.yaml")]
for path in sorted(action_files) + [os.path.join(WF, n) for n in sorted(os.listdir(WF)) if n.endswith((".yml", ".yaml"))]:
    rel = os.path.relpath(path, ROOT).replace(os.sep, "/")
    text = read(path)
    for step, block in steps_of(text):
        if SIGNING_NAME.search(block) and ENV_FILE.search(block):
            fail(f"{rel}: step '{step}' names a RELEASE_* signing value and writes to GITHUB_ENV; "
                 "use step outputs and a step-level env: (MR-2951)")
    # android.yml's own Key Vault step is checked below.
    if rel != ".github/workflows/android.yml" and VAULT_NAME.search(code(text)):
        fail(f"{rel}: only android.yml's step '{VAULT_STEP}' may read the signing secrets from Key Vault (MR-2951)")

android = read(os.path.join(WF, "android.yml"))
release_steps = steps_of(jobs_of(android).get("release", ""))
by_name = {}
for step, block in release_steps:
    by_name.setdefault(step, []).append(block)
clean = by_name.get(CLEAN_STEP, [])
if len(clean) != 1 or not all(want in [ln.strip() for ln in clean[0].splitlines()] for want in CLEAN_LINES):
    fail(f"android.yml: the release job needs exactly one step '{CLEAN_STEP}' with `{'` and `'.join(CLEAN_LINES)}` (MR-2951)")
if len(by_name.get(SIGN_STEP, [])) != 1 or len(by_name.get(VAULT_STEP, [])) != 1:
    fail(f"android.yml: the release job needs exactly one step '{VAULT_STEP}' and one step '{SIGN_STEP}' (MR-2951)")
else:
    vault, sign = by_name[VAULT_STEP][0], by_name[SIGN_STEP][0]
    if not re.search(r"^ +id: keystore\s*$", vault, re.M):
        fail(f"android.yml: step '{VAULT_STEP}' must have id: keystore (MR-2951)")
    for ln in vault.splitlines():
        if ENV_FILE.search(ln) and ln.strip() != FINGERPRINT_LINE:
            fail(f"android.yml: step '{VAULT_STEP}' may write only the certificate fingerprint to GITHUB_ENV (MR-2951)")
    if ENV_FILE.search(sign) or OUTPUT_FILE.search(sign):
        fail(f"android.yml: step '{SIGN_STEP}' holds the signing values, so it must not write to GITHUB_ENV or GITHUB_OUTPUT (MR-2951)")
    # Until the clean-up the keystore and the output file are on the disk, so it must
    # come before any action runs again; the signing step still needs the keystore.
    order = [step for step, _ in release_steps]
    start = order.index(VAULT_STEP)
    action = next((i for i, (_, block) in enumerate(release_steps)
                   if i > start and re.search(r"^ *(?:- )?uses:", block, re.M)), len(order))
    if len(clean) == 1 and not start < order.index(SIGN_STEP) < order.index(CLEAN_STEP) < action:
        fail(f"android.yml: step '{CLEAN_STEP}' must come after '{SIGN_STEP}' and before the first `uses:` "
             f"after '{VAULT_STEP}' (MR-2951)")
    env = re.search(r"^( +)env:\s*\n((?:\1 +\S[^\n]*\n)+)", sign, re.M)
    rest = code(android)
    for name, output in SIGNING.items():
        line = f"{name}: ${{{{ steps.keystore.outputs.{output} }}}}"
        if not env or line not in [ln.strip() for ln in env.group(2).splitlines()]:
            fail(f"android.yml: step '{SIGN_STEP}' must set `{line}` in its own env: (MR-2951)")
        rest = rest.replace(line, "", 1)
    # With those four lines gone, nothing else may name the values, the step
    # outputs they come from or, outside the Key Vault step, the vault secrets.
    for hit in [*SIGNING_NAME.finditer(rest), *KEYSTORE_OUTPUTS.finditer(rest)]:
        ln = rest[rest.rfind("\n", 0, hit.start()) + 1:].split("\n", 1)[0]
        fail(f"android.yml: the signing values are for step '{SIGN_STEP}' only, but another line names one: "
             f"`{ln.strip()[:120]}` (MR-2951)")
    if VAULT_NAME.search(rest.replace(vault, "", 1)):
        fail(f"android.yml: only step '{VAULT_STEP}' may read the signing secrets from Key Vault (MR-2951)")

# -- One certificate pin expiry gate (MR-1669) -----------------------------------
# Two copies once drifted: android-ci.yml's moved to the script while the release
# pipeline's inline step kept failing only after expiry, saying the app "will
# fail to connect".
pin_gates = {}
for name in sorted(os.listdir(WF)):
    if not name.endswith((".yml", ".yaml")):
        continue
    text = read(os.path.join(WF, name))
    if re.search(r"fails? to connect", text, re.I):
        fail(f"{name}: says the app will fail to connect at pin expiry; past it Android stops enforcing the pin-set (MR-1669)")
    if "expiration=" in text:
        fail(f"{name}: parses the pin-set expiration itself; only {PIN_SCRIPT} may (MR-1669)")
    # A step is its `- name:` line plus every following line indented past
    # the dash (blank lines included).
    for m in re.finditer(r"^( *)- name: ([^\n]*pin expir[^\n]*)\n((?:\1  [^\n]*\n|[ \t]*\n)*)", text, re.I | re.M):
        if not re.search(rf"^\s+{re.escape(PIN_RUN)}\s*$", m.group(3), re.M):
            fail(f"{name}: step '{m.group(2).strip()}' must be exactly `{PIN_RUN}`")
        pin_gates[name] = pin_gates.get(name, 0) + 1
for name in ("android-ci.yml", "android.yml"):
    if not pin_gates.get(name):
        fail(f"{name}: no 'Check certificate pin expiry' step running {PIN_SCRIPT}")

# -- Apple CI and CodeQL Swift can be required checks ----------------------------
for name, output in [("apple-ci.yml", "apple"), ("codeql-swift.yml", "swift")]:
    text = read(os.path.join(WF, name))
    on_block = top_level(text, "on")
    if re.search(r"^\s+paths(-ignore)?:", on_block, re.M):
        fail(f"{name}: workflow-level paths filter under `on:`; move it into the `changes` job")
    jobs = jobs_of(text)
    gated, twins = {}, {}
    if "changes" not in jobs or f"outputs.{output}" not in jobs["changes"]:
        fail(f"{name}: needs a `changes` job with output `{output}`")
    for job, block in jobs.items():
        if job == "changes":
            continue
        if "changes" not in needs_of(block):
            fail(f"{name}: job {job} must need `changes`")
        if "!cancelled()" not in block:
            fail(f"{name}: job {job} must say !cancelled()")
        if f"needs.changes.outputs.{output} == 'false'" in block:
            twins[job] = block  # same-name no-op, checked below
        elif f"needs.changes.outputs.{output} != 'false'" in block:
            gated[job] = block
        else:
            fail(f"{name}: job {job} must run unless changes said '{output}' is 'false' (fail open)")

    # Every gated job has exactly one no-op twin with the IDENTICAL name that
    # runs only when it is skipped, so a check of that name always reports and
    # can be required without blocking pull requests that skip it.
    def job_name(block):
        m = re.search(r"^    name: (.+?)\s*$", block, re.M)
        return m.group(1) if m else None
    gated_names = sorted(job_name(b) for b in gated.values())
    twin_names = sorted(job_name(b) for b in twins.values())
    if gated_names != twin_names or None in gated_names:
        fail(f"{name}: every job gated on '{output}' needs a same-name no-op twin that runs when it is 'false' (gated {gated_names}, twins {twin_names})")

if failures:
    for f in failures:
        print(f"::error::check_release_workflow_gates: {f}")
    sys.exit(1)
print("check_release_workflow_gates: Go pinned to", pin, "in", ", ".join(APPLE_WORKFLOWS) + ";",
      "uploads gated on tests; hashed pip where a store's key is; F-Droid and draft-release consistent;",
      "the signing values in one step of android.yml; every release tag names its version;",
      "one pin expiry gate in", ", ".join(sorted(pin_gates)) + ";",
      "Apple CI and CodeQL Swift start on every pull request")
