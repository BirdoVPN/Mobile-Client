#!/usr/bin/env bash
#
# Self-test for .github/scripts/gradlew-offline-first.sh, run by Lint Check's
# "CI gate self-tests". A stub ./gradlew records each call and answers as the
# case says; nothing touches the network or a real Gradle.
set -uo pipefail

script="$(cd "$(dirname "$0")" && pwd)/gradlew-offline-first.sh"
workflows="$(cd "$(dirname "$0")/../workflows" && pwd)"
actions="$(cd "$(dirname "$0")/../actions" && pwd)"
release_workflow="$workflows/android.yml"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
unset GRADLE_RETRY_WAITS GRADLE_RETRY_PLUGIN_MIN_SECONDS

check() { # <description> <command...>
  local what="$1"; shift
  if "$@"; then echo "ok    $what"; else echo "FAIL  $what"; fails=$((fails + 1)); fi
}

# The stub: --offline prints $OFFLINE_OUT on stdout and $OFFLINE_ERR on
# stderr (real Gradle prints its "FAILURE: ... * What went wrong:" block on
# stderr) and exits $OFFLINE_RC; a run without it exits $ONLINE_RC, except
# that the FIRST online run prints $ONLINE_ERR_FIRST on stderr and exits 1
# when that is set. Each call's arguments go to calls.log, one line each, and
# to calls.log.args with every argument bracketed, so a lost quote shows. A
# stub sleep, first on PATH, records the retry wrapper's waits in waits.log.
cat >"$work/gradlew" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$CALLS"
line=""; for a in "$@"; do line="$line[$a]"; done
echo "$line" >>"$CALLS.args"
if [ "${1:-}" = --offline ]; then
  printf '%s\n' "$OFFLINE_OUT"
  [ -n "${OFFLINE_ERR:-}" ] && printf '%s\n' "$OFFLINE_ERR" >&2
  exit "$OFFLINE_RC"
fi
if [ -n "${ONLINE_ERR_FIRST:-}" ] && [ "$(grep -vc -e '^--offline' "$CALLS")" -eq 1 ]; then
  printf '%s\n' "$ONLINE_ERR_FIRST" >&2
  exit 1
fi
echo "online build"
exit "$ONLINE_RC"
STUB
chmod +x "$work/gradlew"
mkdir -p "$work/bin"
cat >"$work/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$WORK/waits.log"
STUB
chmod +x "$work/bin/sleep"

run_case() { # <cache: yes|no> <offline rc> <offline stdout> <online rc> [offline stderr] [first online stderr]
  rm -rf "$work/home" "$work/calls.log" "$work/calls.log.args"
  mkdir -p "$work/home"
  [ "$1" = yes ] && mkdir -p "$work/home/caches/modules-2"
  : >"$work/calls.log"
  : >"$work/waits.log"
  (
    cd "$work" &&
      GRADLE_USER_HOME="$work/home" RUNNER_TEMP="$work" CALLS="$work/calls.log" WORK="$work" \
        PATH="$work/bin:$PATH" OFFLINE_RC="$2" OFFLINE_OUT="$3" ONLINE_RC="$4" OFFLINE_ERR="${5:-}" \
        ONLINE_ERR_FIRST="${6:-}" bash "$script" "${ARGS[@]}" >"$work/out.log" 2>&1
  )
  rc=$?
  calls=$(cat "$work/calls.log")
  waits=$(tr '\n' ' ' <"$work/waits.log" | sed 's/ $//')
}
ARGS=(testDebugUnitTest --no-daemon)
went_online() { [ "$(wc -l <"$work/calls.log")" -eq 2 ]; }
stayed_offline() { [ "$(wc -l <"$work/calls.log")" -eq 1 ] && [ "$rc" -ne 0 ]; }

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

# Review fold (vpn-9d on #687: M1, L1, L2). Each case below fails against the
# version it guards: the old bare-word trigger, a dropped 2>&1, an unquoted
# "$@".

# M1: AGP 9.4.1 does not install SDK packages under --offline, and its errors
# never say "offline". Online, AGP installs the package, so these go online.
run_case yes 1 "$(failure "A problem occurred configuring project ':app'.
> Failed to find Platform SDK with path: platforms;android-38")" 0
check "AGP: compileSdk platform missing from the runner: goes online" went_online

run_case yes 1 "$(failure "A problem occurred configuring project ':app'.
> Failed to find target with hash string 'android-38' in: /usr/local/lib/android/sdk")" 0
check "AGP: target hash string missing: goes online" went_online

run_case yes 1 "$(failure "A problem occurred configuring project ':app'.
> Failed to find Build Tools revision 36.1.0")" 0
check "AGP: build-tools revision missing: goes online" went_online

# L1: lint (warningsAsErrors) puts its first failure, source line included,
# inside the section, and this app has offline_banner, server_offline, ...
run_case yes 1 "$(failure "Execution failed for task ':app:lintDebug'.
> Lint found errors in the project; aborting build.

  Lint found 1 error. First failure:

  /w/app/src/main/res/values/strings.xml:212: Error: The resource R.string.offline_banner appears to be unused [UnusedResources]
      <string name=\"offline_banner\">You are offline</string>")" 0
check "lint error quoting offline_banner inside the section: no online run" stayed_offline

# L2: real Gradle prints the failure block on STDERR. Without the script's
# 2>&1 the section never reaches the parsed log and no fallback ever fires.
run_case yes 1 "> Task :app:syncRobolectricAndroidAll FAILED" 0 "$(failure "Execution failed for task ':app:syncRobolectricAndroidAll'.
> Could not resolve all files for configuration ':app:robolectricAndroidAll'.
   > Could not download x.jar (g:a:1): No cached version available for offline mode")"
check "failure section on stderr, as Gradle prints it: still goes online" went_online

# L2: arguments with a space and a glob character reach Gradle unchanged, on
# the offline call and on the online one.
ARGS=(':app:x' '-Pa=b c' '-Pglob=*')
run_case yes 1 "$(failure "> No cached version of a:b:1 available for offline mode.")" 0
ARGS=(testDebugUnitTest --no-daemon)
check "quoting kept on the offline and the online call" \
  eval '[ "$(cat "$work/calls.log.args")" = "$(printf "%s\n%s" "[--offline][:app:x][-Pa=b c][-Pglob=*]" "[:app:x][-Pa=b c][-Pglob=*]")" ]'

# MR-2925: android.yml's release restores no Gradle cache, so its first Gradle
# call (android-native-libs' :app:buildRustLibs) runs online at once, and in 5
# of 40 main pushes (runs 47457375633, 47467227312, 47583878049, 48457066168,
# 48460960739) Maven Central refused the runner past gradle.properties' 8
# tries: the kotlin.multiplatform marker "was not found", 4m 27s to 4m 30s in.
# With no cache, a job that sets GRADLE_RETRY_WAITS gets the command run
# through gradlew-retry-transient.sh, which waits and runs it again; a job
# that does not runs it once, as before. Only the release job sets it, and its
# timeout-minutes is checked below to cover the waits. Android CI's jobs (20
# to 40 min) would not cover them, nor would gradle-verification-metadata.yml's
# Linux writer, whose 120 min its writes' own retries use (MR-2880).
# GRADLE_RETRY_PLUGIN_MIN_SECONDS=0 stands for a try that used up Gradle's
# retries, as the stub answers at once.
plugin_refused=$(failure "Plugin [id: 'org.jetbrains.kotlin.multiplatform', version: '2.4.10', apply: false] was not found in any of the following sources:
- Plugin Repositories (could not resolve plugin artifact 'org.jetbrains.kotlin.multiplatform:org.jetbrains.kotlin.multiplatform.gradle.plugin:2.4.10')")
export GRADLE_RETRY_PLUGIN_MIN_SECONDS=0
run_case no 0 "" 0 "" "$plugin_refused"
check "no restored cache, no GRADLE_RETRY_WAITS: the refused plugin marker fails the one online run, no wait" \
  eval '[ "$rc" -eq 1 ] && [ "$calls" = "testDebugUnitTest --no-daemon" ] && [ -z "$waits" ]'

export GRADLE_RETRY_WAITS="300 600"
run_case no 0 "" 0 "" "$plugin_refused"
unset GRADLE_RETRY_PLUGIN_MIN_SECONDS
check "no restored cache, GRADLE_RETRY_WAITS set, the plugin marker refused past Gradle's retries: waits 300 s, runs online again, exit 0" \
  eval '[ "$rc" -eq 0 ] && [ "$calls" = "$(printf "%s\n%s" "testDebugUnitTest --no-daemon" "testDebugUnitTest --no-daemon")" ] && [ "$waits" = 300 ]'

run_case no 0 "" 0 "" "$plugin_refused"
unset GRADLE_RETRY_WAITS
check "no restored cache, GRADLE_RETRY_WAITS set, a plugin failure that comes at once (a version that does not exist): no second run" \
  eval '[ "$rc" -eq 1 ] && [ "$(wc -l <"$work/calls.log")" -eq 1 ] && [ -z "$waits" ]'

# The release job sets GRADLE_RETRY_WAITS, android-native-libs is its only
# Gradle run through these scripts, and its timeout-minutes covers the
# retries: its longest green run (21 min, run 48458180384), plus 5 min for
# each refused try run again (the five failures ended 4m 27s to 4m 30s in,
# when Gradle's back-off ran out) and every wait.
check "android-native-libs runs :app:buildRustLibs through gradlew-offline-first.sh" \
  grep -q 'bash .github/scripts/gradlew-offline-first.sh :app:buildRustLibs' "$actions/android-native-libs/action.yml"
release_lines=$(awk '/^  release:/ { on = 1; next } on && /^  [A-Za-z0-9_-]+:/ { on = 0 } on' "$release_workflow")
read -r -a release_waits <<<"$(sed -n 's/^ *GRADLE_RETRY_WAITS: *"\([0-9 ]*\)".*/\1/p' <<<"$release_lines" | head -n 1)"
wait_s=0
for w in ${release_waits[@]+"${release_waits[@]}"}; do wait_s=$((wait_s + w)); done
release_timeout=$(sed -n 's/^    timeout-minutes: *\([0-9][0-9]*\).*/\1/p' <<<"$release_lines")
release_runs=$(grep -vE '^[[:space:]]*#' <<<"$release_lines" |
  grep -cE 'actions/android-native-libs|gradlew-offline-first\.sh|gradlew-retry-transient\.sh')
need=$(( 21 + ${#release_waits[@]} * 5 + (wait_s + 59) / 60 ))
check "android.yml release sets GRADLE_RETRY_WAITS for its one run ($release_runs), and timeout-minutes ${release_timeout:-?} covers 21 min + ${#release_waits[@]} tries again x 5 min + $(((wait_s + 59) / 60)) min of waits = $need min" \
  eval '[ "${#release_waits[@]}" -gt 0 ] && [ "$release_runs" -eq 1 ] && [ -n "$release_timeout" ] && [ "$release_timeout" -ge "$need" ]'

# No other job, and no composite action, sets it: with no cache, Android CI's
# jobs and the verification-metadata writers run Gradle once.
setters=$(cat "$workflows"/*.yml "$actions"/*/action.yml | grep -cE '^[^#]*GRADLE_RETRY_WAITS[:=]')
release_setters=$(grep -cE '^[^#]*GRADLE_RETRY_WAITS[:=]' <<<"$release_lines")
check "only android.yml's release job sets GRADLE_RETRY_WAITS (workflows and composite actions: $setters, release: $release_setters)" \
  eval '[ "$setters" -eq 1 ] && [ "$release_setters" -eq 1 ]'

# gradle-verification-metadata.yml's Linux writer runs this script through
# android-native-libs, so a change to it runs the writers on a pull request.
check "gradle-verification-metadata.yml's changes filter names gradlew-offline-first.sh" \
  eval 'grep -E "^[[:space:]]*pattern\+=" "$workflows/gradle-verification-metadata.yml" | grep -qF "gradlew-offline-first\.sh"'

if [ "$fails" -ne 0 ]; then
  echo "::error::gradlew-offline-first-test: $fails check(s) failed"
  exit 1
fi
echo "gradlew-offline-first-test: all checks passed"
