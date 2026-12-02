#!/usr/bin/env bash
#
# Self-test for .github/scripts/gradlew-offline-first.sh, run by Lint Check's
# "CI gate self-tests". A stub ./gradlew records each call and answers as the
# case says; nothing touches the network or a real Gradle.
set -uo pipefail

script="$(cd "$(dirname "$0")" && pwd)/gradlew-offline-first.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0

check() { # <description> <command...>
  local what="$1"; shift
  if "$@"; then echo "ok    $what"; else echo "FAIL  $what"; fails=$((fails + 1)); fi
}

# The stub: --offline answers with $OFFLINE_OUT / $OFFLINE_RC, a run without
# it with $ONLINE_RC. Each call's arguments go to calls.log, one line each.
cat >"$work/gradlew" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
if [ "${1:-}" = --offline ]; then
  printf '%s\n' "$OFFLINE_OUT"
  exit "$OFFLINE_RC"
fi
echo "online build"
exit "$ONLINE_RC"
STUB
chmod +x "$work/gradlew"

run_case() { # <cache: yes|no> <offline rc> <offline output> <online rc>
  rm -rf "$work/home" "$work/calls.log"
  mkdir -p "$work/home"
  [ "$1" = yes ] && mkdir -p "$work/home/caches/modules-2"
  : >"$work/calls.log"
  (
    cd "$work" &&
      GRADLE_USER_HOME="$work/home" RUNNER_TEMP="$work" CALLS="$work/calls.log" \
        OFFLINE_RC="$2" OFFLINE_OUT="$3" ONLINE_RC="$4" \
        bash "$script" testDebugUnitTest --no-daemon >"$work/out.log" 2>&1
  )
  rc=$?
  calls=$(cat "$work/calls.log")
}

failure() { # <what went wrong text>
  printf 'FAILURE: Build failed with an exception.\n\n* What went wrong:\n%s\n\n* Try:\n> Run with --stacktrace option to get the stack trace.\n' "$1"
}

run_case yes 0 "BUILD SUCCESSFUL" 0
check "warm, everything cached: one offline call, exit 0" \
  eval '[ "$rc" -eq 0 ] && [ "$calls" = "--offline testDebugUnitTest --no-daemon" ]'

run_case no 0 "" 0
check "no restored cache: one online call, no --offline" \
  eval '[ "$rc" -eq 0 ] && [ "$calls" = "testDebugUnitTest --no-daemon" ]'

run_case no 0 "" 3
check "no restored cache: the online exit status is returned" eval '[ "$rc" -eq 3 ]'

run_case yes 1 "$(failure "Execution failed for task ':app:syncRobolectricAndroidAll'.
> Could not resolve all files for configuration ':app:robolectricAndroidAll'.
   > No cached version of org.robolectric:android-all-instrumented:14-robolectric-10818077-i7 available for offline mode.")" 0
check "a dependency missing from the cache: offline, then the same command online" \
  eval '[ "$rc" -eq 0 ] && [ "$calls" = "$(printf "%s\n%s" "--offline testDebugUnitTest --no-daemon" "testDebugUnitTest --no-daemon")" ]'

run_case yes 1 "$(failure "Plugin [id: 'org.jetbrains.kotlin.multiplatform', version: '2.4.10', apply: false] was not found in any of the following sources:
- Plugin Repositories (could not resolve plugin artifact 'org.jetbrains.kotlin.multiplatform:org.jetbrains.kotlin.multiplatform.gradle.plugin:2.4.10')")" 0
check "a plugin marker missing from the cache: goes online" \
  eval '[ "$rc" -eq 0 ] && [ "$(wc -l <"$work/calls.log")" -eq 2 ]'

run_case yes 1 "$(failure "Could not resolve all dependencies for configuration ':app:debugRuntimeClasspath'.
> No cached version listing for com.example:lib:1.+ available for offline mode.")" 7
check "online after offline: the online exit status is returned" eval '[ "$rc" -eq 7 ]'

run_case yes 1 "$(failure "Execution failed for task ':app:testDebugUnitTest'.
> There were failing tests. See the report at: file:///w/app/build/reports/tests/testDebugUnitTest/index.html")" 0
check "a failing test: no online run, the offline exit status is returned" \
  eval '[ "$rc" -eq 1 ] && [ "$(wc -l <"$work/calls.log")" -eq 1 ]'

# A test NAME with "offline" in it is printed above the failure section, not
# in it: it must not buy the build a second run.
run_case yes 1 "VpnManagerTest > MR-2595 offline, a no-answer fetches nothing FAILED
$(failure "Execution failed for task ':app:testDebugUnitTest'.
> There were failing tests. See the report at: file:///w/index.html")" 0
check "\"offline\" in a test name outside the failure section: no online run" \
  eval '[ "$rc" -eq 1 ] && [ "$(wc -l <"$work/calls.log")" -eq 1 ]'

run_case yes 1 "$(failure "Execution failed for task ':app:compileDebugKotlin'.
> Compilation error. See log for more details")" 0
check "a compile error: no online run" \
  eval '[ "$rc" -eq 1 ] && [ "$(wc -l <"$work/calls.log")" -eq 1 ]'

run_case yes 1 "$(failure "Execution failed for task ':app:compileDebugKotlin'.")" 0
check "the offline build's output still reaches the log" \
  eval 'grep -q "Execution failed for task" "$work/out.log"'

if [ "$fails" -ne 0 ]; then
  echo "::error::gradlew-offline-first-test: $fails check(s) failed"
  exit 1
fi
echo "gradlew-offline-first-test: all checks passed"
