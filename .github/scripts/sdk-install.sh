#!/usr/bin/env bash
#
# Installs Android SDK packages with sdkmanager. If that fails, it removes
# what sdkmanager left behind, waits 20 seconds and tries ONCE more. A second
# failure ends the step red, with sdkmanager's last error in the message.
# Used by android-ci.yml's "Instrumented tests (emulator)" (MR-3142).
#
# WHY. Run 49628754365: the download of the system image came out broken,
#   Warning: An error occurred while preparing SDK package Google APIs Intel
#   x86_64 Atom System Image: Error on ZipFile unknown archive.
# and the job was red 27 seconds into this step, before any test had started.
#
# WHY THE CLEAN-UP. After a failure sdkmanager keeps its files on purpose, so
# that a later call can continue from them (AbstractPackageOperation.prepare
# in Google's repository library): the download in <sdk>/.temp, and
# <package>/.installer/.installData, which points to it. A second try that
# found them would continue from the broken download. <sdk>/
# .downloadIntermediates holds downloads that stopped half way. A package
# that did finish has a package.xml and is kept.
#
# IT NEVER REPEATS A TEST. It only downloads and unpacks packages, and it runs
# before the emulator does. Nothing here looks at why sdkmanager failed: a
# wrong package name fails twice, at the cost of 20 seconds and one call.
#
# Usage: bash .github/scripts/sdk-install.sh <package>...
#   ANDROID_HOME  the SDK
#   RUNNER_TEMP   sdkmanager.log goes here, with the output of both tries
# Self-test: .github/scripts/sdk-install-test.sh
set -uo pipefail

tries=2
wait_s=20

sdk="${ANDROID_HOME:-}"
[ -n "$sdk" ] && [ -d "$sdk" ] || { echo "::error::sdk-install: ANDROID_HOME is not a folder: '$sdk'"; exit 2; }
sm="$sdk/cmdline-tools/latest/bin/sdkmanager"
[ -x "$sm" ] || { echo "::error::sdk-install: no sdkmanager at $sm"; exit 2; }
[ "$#" -gt 0 ] || { echo "::error::sdk-install: no package named"; exit 2; }
# The names become paths that are deleted, so only plain ones are taken.
for p in "$@"; do
  if ! [[ "$p" =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]*(\;[A-Za-z0-9_-][A-Za-z0-9._-]*)*$ ]]; then
    echo "::error::sdk-install: not an SDK package name: '$p'"
    exit 2
  fi
done
log="${RUNNER_TEMP:?}/sdkmanager.log"
out="$log.try"
: >"$log" || exit 2

remove_partial() {
  local p dir
  rm -rf -- "${sdk:?}/.temp" "${sdk:?}/.downloadIntermediates" || return 1
  for p in "$@"; do
    dir="${p//;//}"
    if [ -f "$sdk/$dir/package.xml" ]; then
      rm -rf -- "${sdk:?}/${dir:?}/.installer" || return 1
    else
      rm -rf -- "${sdk:?}/${dir:?}" || return 1
    fi
  done
}

try=1
while :; do
  # `yes` answers the licence prompts; `|| true` keeps its SIGPIPE out of the
  # pipeline's status, which is then sdkmanager's own.
  { yes || true; } 2>/dev/null | "$sm" --install "$@" >"$out" 2>&1
  status=$?
  { echo "== try $try of $tries: exit $status"; cat "$out"; } >>"$log"
  if [ "$status" -eq 0 ]; then
    rm -f "$out"
    echo "sdk-install: installed in try $try of $tries: $*"
    exit 0
  fi
  # sdkmanager redraws its progress line with carriage returns.
  why=$(tr '\r' '\n' <"$out" | grep -E '^ *(Warning|Error|Exception|Failed)' | tail -n 1)
  [ -n "$why" ] || why=$(tr '\r' '\n' <"$out" | grep -v '^ *$' | tail -n 1)
  if [ "$try" -ge "$tries" ]; then
    tr '\r' '\n' <"$out" | tail -n 40
    rm -f "$out"
    echo "::error::sdk-install: sdkmanager could not install $* in $tries tries (exit $status). Its last error: ${why:-it printed nothing}"
    exit 1
  fi
  if ! remove_partial "$@"; then
    echo "::error::sdk-install: sdkmanager failed (exit $status: ${why:-it printed nothing}), and its partial files cannot be removed; not trying again"
    exit 1
  fi
  try=$((try + 1))
  echo "::warning::sdk-install: sdkmanager failed (exit $status: ${why:-it printed nothing}). Its partial files are removed; waiting ${wait_s}s, then try $try of $tries"
  sleep "$wait_s"
done
