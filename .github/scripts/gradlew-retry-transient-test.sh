#!/usr/bin/env bash
#
# Self-test for .github/scripts/gradlew-retry-transient.sh, run by Lint
# Check's "CI gate self-tests". A stub ./gradlew answers each call from the
# case's script of answers, and a stub sleep, first on PATH, records the
# waits; nothing touches the network, a real Gradle or the clock. Last, each
# writer job's timeout in gradle-verification-metadata.yml is checked against
# the longest the retries can make it run.
#
# shellcheck disable=SC2016,SC2034 # each check is a single-quoted string that
# check() evals; rc, calls and waits are set by run() and read there
set -uo pipefail

script="$(cd "$(dirname "$0")" && pwd)/gradlew-retry-transient.sh"
workflow="$(cd "$(dirname "$0")/../workflows" && pwd)/gradle-verification-metadata.yml"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
unset GRADLE_RETRY_SLEEP GRADLE_RETRY_PLUGIN_MIN_SECONDS

check() { # <description> <command...>
  local what="$1"; shift
  if "$@"; then echo "ok    $what"; else echo "FAIL  $what"; fails=$((fails + 1)); fi
}

# The stub: call N prints $work/ans/N.out on stdout and $work/ans/N.err on
# stderr (real Gradle prints its "FAILURE: ... * What went wrong:" block on
# stderr) and exits with the number in $work/ans/N.rc. Each call's arguments
# go to calls.log, every argument bracketed, so a lost quote shows.
cat >"$work/gradlew" <<'STUB'
#!/usr/bin/env bash
line=""; for a in "$@"; do line="$line[$a]"; done
echo "$line" >>"$WORK/calls.log"
n=$(wc -l <"$WORK/calls.log" | tr -d ' ')
[ -f "$WORK/ans/$n.out" ] && cat "$WORK/ans/$n.out"
[ -f "$WORK/ans/$n.err" ] && cat "$WORK/ans/$n.err" >&2
exit "$(cat "$WORK/ans/$n.rc" 2>/dev/null || echo 0)"
STUB
chmod +x "$work/gradlew"
mkdir -p "$work/bin"
cat >"$work/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$WORK/waits.log"
STUB
chmod +x "$work/bin/sleep"

failure() { # <what went wrong text>
  printf 'FAILURE: Build failed with an exception.\n\n* What went wrong:\n%s\n\n* Try:\n> Run with --stacktrace option to get the stack trace.\n\nBUILD FAILED in 5m 54s\n' "$1"
}

# Run 47579960345, attempt 1, Write (Linux): the refusal this guards against,
# as Gradle 9.9.0 printed it.
refused_429=$(failure "Execution failed for task ':app:syncRobolectricAndroidAll' (registered in build file 'app/build.gradle.kts').
> Could not resolve all files for configuration ':app:robolectricAndroidAll'.
   > Could not download android-all-instrumented-14-robolectric-10818077-i7.jar (org.robolectric:android-all-instrumented:14-robolectric-10818077-i7)
      > Could not get resource 'https://repo.maven.apache.org/maven2/org/robolectric/android-all-instrumented/14-robolectric-10818077-i7/android-all-instrumented-14-robolectric-10818077-i7.jar'.
         > Could not GET 'https://repo.maven.apache.org/maven2/org/robolectric/android-all-instrumented/14-robolectric-10818077-i7/android-all-instrumented-14-robolectric-10818077-i7.jar'.
            > Received status code 429 from server: Too Many Requests")
refused_503=$(failure "Could not resolve all files for configuration ':app:debugRuntimeClasspath'.
> Could not resolve com.example:lib:1.0.
   > Could not get resource 'https://repo.maven.apache.org/maven2/com/example/lib/1.0/lib-1.0.pom'.
      > Could not GET 'https://repo.maven.apache.org/maven2/com/example/lib/1.0/lib-1.0.pom'.
         > Received status code 503 from server: Service Unavailable")
compile_error=$(failure "Execution failed for task ':app:compileDebugKotlin'.
> Compilation error. See log for more details")
not_found=$(failure "Could not resolve all files for configuration ':app:debugRuntimeClasspath'.
> Could not find com.example:lib:1.0.
  Searched in the following locations:
    - https://repo.maven.apache.org/maven2/com/example/lib/1.0/lib-1.0.pom")
forbidden=$(failure "Could not resolve all files for configuration ':app:debugRuntimeClasspath'.
> Could not resolve com.example:lib:1.0.
   > Could not GET 'https://repo.maven.apache.org/maven2/com/example/lib/1.0/lib-1.0.pom'.
      > Received status code 403 from server: Forbidden")

# answer <call> <rc> [stdout] [stderr]
answer() {
  printf '%s\n' "$2" >"$work/ans/$1.rc"
  [ -n "${3:-}" ] && printf '%s\n' "$3" >"$work/ans/$1.out"
  [ -n "${4:-}" ] && printf '%s\n' "$4" >"$work/ans/$1.err"
  return 0
}
new_case() {
  rm -rf "$work/ans" "$work/calls.log" "$work/waits.log" "$work/out.log"
  mkdir -p "$work/ans"
  : >"$work/calls.log"
  : >"$work/waits.log"
}
run() { # [GRADLE_RETRY_WAITS value; unset when absent]
  (
    cd "$work" || exit 99
    export WORK="$work" PATH="$work/bin:$PATH" TMPDIR="$work"
    if [ "$#" -gt 0 ]; then export GRADLE_RETRY_WAITS="$1"; else unset GRADLE_RETRY_WAITS; fi
    bash "$script" "${ARGS[@]}" >"$work/out.log" 2>&1
  )
  rc=$?
  calls=$(wc -l <"$work/calls.log" | tr -d ' ')
  waits=$(tr '\n' ' ' <"$work/waits.log" | sed 's/ $//')
}
# The stub ignores its arguments; only the quoting case at the end checks
# them. Not the writing flag: scripts/check_dependency_verification_on.py
# allows that in gradle-verification-metadata.yml alone.
ARGS=(--console=plain help testDebugUnitTest)

new_case; answer 1 0 "BUILD SUCCESSFUL"
run
check "success on the first try: one call, exit 0, no wait" \
  eval '[ "$rc" -eq 0 ] && [ "$calls" -eq 1 ] && [ -z "$waits" ]'

# MR-2856: the 429 of run 47579960345 no longer fails the job.
new_case; answer 1 1 "> Task :app:syncRobolectricAndroidAll FAILED" "$refused_429"; answer 2 0 "BUILD SUCCESSFUL"
run
check "HTTP 429 (run 47579960345's failure) then success: exit 0 after two tries" \
  eval '[ "$rc" -eq 0 ] && [ "$calls" -eq 2 ]'
check "HTTP 429: it waited the default 300 s before the second try" eval '[ "$waits" = 300 ]'
check "HTTP 429: the retry is announced as a warning annotation" \
  eval 'grep -q "^::warning::gradlew-retry-transient: a repository answered HTTP 429" "$work/out.log"'

new_case; answer 1 1 "" "$refused_503"; answer 2 0 "BUILD SUCCESSFUL"
run
check "HTTP 503 then success: exit 0 after two tries" eval '[ "$rc" -eq 0 ] && [ "$calls" -eq 2 ]'

new_case; answer 1 1 "" "$refused_429"; answer 2 1 "" "$refused_429"; answer 3 1 "" "$refused_429"
run
check "HTTP 429 on every try: gives up after 3 tries with Gradle's exit status" \
  eval '[ "$rc" -eq 1 ] && [ "$calls" -eq 3 ]'
check "HTTP 429 on every try: waited 300 s, then 600 s" eval '[ "$waits" = "300 600" ]'
check "HTTP 429 on every try: the give-up is an error annotation" \
  eval 'grep -q "^::error::gradlew-retry-transient: a repository still answered HTTP 429 after 3 tries" "$work/out.log"'

new_case; answer 1 1 "" "$refused_429"; answer 2 3 "" "$compile_error"
run
check "a 429, then a compile error: the second try's exit status is returned, no third try" \
  eval '[ "$rc" -eq 3 ] && [ "$calls" -eq 2 ] && [ "$waits" = 300 ]'

new_case; answer 1 1 "" "$compile_error"
run
check "a compile error: no second try" eval '[ "$rc" -eq 1 ] && [ "$calls" -eq 1 ] && [ -z "$waits" ]'

new_case; answer 1 1 "" "$not_found"
run
check "a 404 (Could not find): no second try" eval '[ "$rc" -eq 1 ] && [ "$calls" -eq 1 ]'

new_case; answer 1 1 "" "$forbidden"
run
check "HTTP 403: no second try" eval '[ "$rc" -eq 1 ] && [ "$calls" -eq 1 ]'

# MR-2925: Gradle's plugin resolver reports ANY failure as "could not resolve
# plugin artifact", never with the status code. android.yml's release (no
# Gradle cache) failed that way in 5 of 40 main pushes (runs 47457375633,
# 47467227312, 47583878049, 48457066168, 48460960739), each "BUILD FAILED in
# 4m 27s" to "4m 30s": gradle.properties' 8 tries ran out, so Maven Central
# refused the runner the whole time. A definite answer (a version that does
# not exist) fails in seconds and is never tried again. So the plugin failure
# buys another run only when the try took GRADLE_RETRY_PLUGIN_MIN_SECONDS
# (default 120) or more. The stub answers at once, so the cases that stand
# for a try that used up Gradle's retries set it to 0.
plugin_refused=$(failure "Plugin [id: 'org.jetbrains.kotlin.multiplatform', version: '2.4.10', apply: false] was not found in any of the following sources:

- Gradle Core Plugins (plugin is not in 'org.gradle' namespace)
- Included Builds (No included builds contain this plugin)
- Plugin Repositories (could not resolve plugin artifact 'org.jetbrains.kotlin.multiplatform:org.jetbrains.kotlin.multiplatform.gradle.plugin:2.4.10')
  Searched in the following repositories:
    Google
    MavenRepo")

export GRADLE_RETRY_PLUGIN_MIN_SECONDS=0
new_case; answer 1 1 "" "$plugin_refused"; answer 2 0 "BUILD SUCCESSFUL"
run
check "plugin marker refused past Gradle's retries, then success: exit 0 after two tries, one 300 s wait" \
  eval '[ "$rc" -eq 0 ] && [ "$calls" -eq 2 ] && [ "$waits" = 300 ]'
check "plugin marker: the retry is announced as a warning annotation" \
  eval 'grep -q "^::warning::gradlew-retry-transient: the plugin resolver could not resolve a plugin artifact" "$work/out.log"'

new_case; answer 1 1 "" "$plugin_refused"; answer 2 1 "" "$plugin_refused"; answer 3 1 "" "$plugin_refused"
run
check "plugin marker refused on every try: gives up after 3 tries, having waited 300 s, then 600 s" \
  eval '[ "$rc" -eq 1 ] && [ "$calls" -eq 3 ] && [ "$waits" = "300 600" ]'
check "plugin marker on every try: the give-up is an error annotation" \
  eval 'grep -q "^::error::gradlew-retry-transient: the plugin resolver still could not resolve a plugin artifact after 3 tries" "$work/out.log"'
unset GRADLE_RETRY_PLUGIN_MIN_SECONDS

new_case; answer 1 1 "" "$plugin_refused"
run
check "a plugin failure that comes at once (under the default 120 s): no second try" \
  eval '[ "$rc" -eq 1 ] && [ "$calls" -eq 1 ] && [ -z "$waits" ]'

# A dependency verification failure is never run again, even beside a
# refusal: the same files fail the same check on every try.
verification_failed=$(failure "Dependency verification failed for configuration ':app:debugRuntimeClasspath'
One artifact failed verification: lib-1.0.jar (com.example:lib:1.0) from repository MavenRepo
If the artifacts are trustworthy, you will need to update the gradle/verification-metadata.xml file.")
verification_unreadable=$(failure "Unable to read dependency verification metadata from /w/gradle/verification-metadata.xml")
new_case; answer 1 1 "" "$refused_429
$verification_failed"; answer 2 0 "BUILD SUCCESSFUL"
run
check "a 429 beside a dependency verification failure: no second try" \
  eval '[ "$rc" -eq 1 ] && [ "$calls" -eq 1 ] && [ -z "$waits" ]'

export GRADLE_RETRY_PLUGIN_MIN_SECONDS=0
new_case; answer 1 1 "" "$plugin_refused
$verification_unreadable"; answer 2 0 "BUILD SUCCESSFUL"
run
unset GRADLE_RETRY_PLUGIN_MIN_SECONDS
check "a refused plugin marker beside a failure that names verification-metadata: no second try" \
  eval '[ "$rc" -eq 1 ] && [ "$calls" -eq 1 ] && [ -z "$waits" ]'

export GRADLE_RETRY_PLUGIN_MIN_SECONDS=2m
new_case
run
unset GRADLE_RETRY_PLUGIN_MIN_SECONDS
check "GRADLE_RETRY_PLUGIN_MIN_SECONDS not whole seconds: exit 2, Gradle never runs" \
  eval '[ "$rc" -eq 2 ] && [ "$calls" -eq 0 ]'

# The default gate sits well inside what Gradle's own retries take before a
# file fails: gradle.properties' tries and first back-off, doubling each time.
props="$(cd "$(dirname "$0")/../.." && pwd)/gradle.properties"
tentatives=$(sed -n 's/^systemProp\.org\.gradle\.internal\.repository\.max\.tentatives=\([0-9][0-9]*\).*/\1/p' "$props")
backoff_ms=$(sed -n 's/^systemProp\.org\.gradle\.internal\.repository\.initial\.backoff=\([0-9][0-9]*\).*/\1/p' "$props")
gate=$(sed -n 's/.*GRADLE_RETRY_PLUGIN_MIN_SECONDS-\([0-9][0-9]*\)}.*/\1/p' "$script" | head -n 1)
budget_s=$(( ${backoff_ms:-0} * ((1 << (${tentatives:-1} - 1)) - 1) / 1000 ))
check "the plugin gate (${gate:-?} s) is at most half of Gradle's back-off budget ($budget_s s: ${tentatives:-?} tries, ${backoff_ms:-?} ms first)" \
  eval '[ -n "$gate" ] && [ "$gate" -gt 0 ] && [ $((gate * 2)) -le "$budget_s" ]'

# A 429 that Gradle logged and then got past is printed above the failure
# section, not in it: it must not buy a compile error a second run.
new_case; answer 1 1 "Could not GET 'https://repo.maven.apache.org/x.pom'. Received status code 429 from server: Too Many Requests
> Task :app:compileDebugKotlin FAILED" "$compile_error"
run
check "a 429 outside the failure section: no second try" eval '[ "$rc" -eq 1 ] && [ "$calls" -eq 1 ]'

new_case; answer 1 1 "$refused_429"; answer 2 0 "BUILD SUCCESSFUL"
run
check "the failure section on stdout is read as well" eval '[ "$rc" -eq 0 ] && [ "$calls" -eq 2 ]'

new_case; answer 1 1 "" "$refused_429"; answer 2 0
run 5
check "GRADLE_RETRY_WAITS=5: one wait of 5 s" eval '[ "$rc" -eq 0 ] && [ "$waits" = 5 ]'

new_case; answer 1 1 "" "$refused_429"
run ""
check "GRADLE_RETRY_WAITS empty: one try, the 429 fails" eval '[ "$rc" -eq 1 ] && [ "$calls" -eq 1 ] && [ -z "$waits" ]'

new_case
run "300 soon"
check "GRADLE_RETRY_WAITS not whole seconds: exit 2, Gradle never runs" eval '[ "$rc" -eq 2 ] && [ "$calls" -eq 0 ]'

new_case; answer 1 1 "> Task :app:syncRobolectricAndroidAll FAILED" "$refused_429"; answer 2 0 "BUILD SUCCESSFUL"
run
check "every try's output reaches the log" \
  eval 'grep -q "syncRobolectricAndroidAll FAILED" "$work/out.log" && grep -q "BUILD SUCCESSFUL" "$work/out.log"'

ARGS=(':app:x' '-Pa=b c' '-Pglob=*')
new_case; answer 1 1 "" "$refused_429"; answer 2 0
run
check "arguments with a space and a glob reach every try unchanged" \
  eval '[ "$(cat "$work/calls.log")" = "$(printf "%s\n%s" "[:app:x][-Pa=b c][-Pglob=*]" "[:app:x][-Pa=b c][-Pglob=*]")" ]'

# MR-2880: the wait is sleep, found on PATH like every other command. A
# command named in the environment (GRADLE_RETRY_SLEEP was the self-test's
# hook) never runs.
cat >"$work/planted" <<'STUB'
#!/usr/bin/env bash
: >"$WORK/planted.ran"
STUB
chmod +x "$work/planted"
new_case; rm -f "$work/planted.ran"; answer 1 1 "" "$refused_429"; answer 2 0
export GRADLE_RETRY_SLEEP="$work/planted"
run
unset GRADLE_RETRY_SLEEP
check "GRADLE_RETRY_SLEEP names a command: it never runs, and sleep waits the 300 s" \
  eval '[ ! -e "$work/planted.ran" ] && [ "$rc" -eq 0 ] && [ "$calls" -eq 2 ] && [ "$waits" = 300 ]'

# MR-2880: each writer job's timeout-minutes covers the longest the retries
# can make it run: its setup, every write tried the full number of times at
# the longest the job's writes have taken together, and every wait. Longest
# seen (runs 47583905682, 47586141027 and 47736198549): Linux, 4 min before
# the write step and 21 min for its three writes; Windows, 1 min and 3 min.
# MR-2919: a try that fails on a refusal has first let Gradle retry that
# request: gradle.properties gives each request max.tentatives tries, waiting
# initial.backoff ms before the second and twice as long before each next one
# (8 tries from 2 s: 2 + 4 + ... + 128 = 254 s, rounded up to whole seconds).
# Every write in every try is counted with that backoff. A request that times
# out, rather than being refused at once, also waits out Gradle's HTTP
# timeouts on each of its tries: this sum does not count that time. The sum
# reads gradle.properties only, so the workflow and the retry script may not
# set these properties themselves (-D, GRADLE_OPTS); checked below.
read -r -a default_waits <<<"$(sed -n 's/.*GRADLE_RETRY_WAITS-\([0-9 ]*\)}.*/\1/p' "$script" | head -n 1)"
check "the script's default waits are read" eval '[ "${#default_waits[@]}" -gt 0 ]'
wait_s=0
for w in ${default_waits[@]+"${default_waits[@]}"}; do wait_s=$((wait_s + w)); done
tries=$(( ${#default_waits[@]} + 1 ))
properties="$(cd "$(dirname "$0")/../.." && pwd)/gradle.properties"
tentatives=$(sed -n 's/^systemProp\.org\.gradle\.internal\.repository\.max\.tentatives=\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$properties")
backoff_ms=$(sed -n 's/^systemProp\.org\.gradle\.internal\.repository\.initial\.backoff=\([0-9][0-9]*\)[[:space:]]*$/\1/p' "$properties")
check "gradle.properties' request retries are read (max.tentatives, initial.backoff)" \
  eval '[ -n "$tentatives" ] && [ -n "$backoff_ms" ] && [ "$tentatives" -ge 1 ]'
backoff_s=$(( (${backoff_ms:-0} * ((1 << (${tentatives:-1} - 1)) - 1) + 999) / 1000 ))
check "the workflow and the retry script set no request retries of their own (org.gradle.internal.repository.*)" \
  eval '! grep -hvE "^[[:space:]]*#" "$workflow" "$script" | grep -q "org\.gradle\.internal\.repository\."'
job_lines() { # <job id>: that job's lines of the workflow
  awk -v job="$1" '$0 ~ "^  " job ":" { on = 1; next } on && /^  [A-Za-z0-9_-]+:/ { on = 0 } on' "$workflow"
}
timeout_covers() { # <job id> <setup minutes> <minutes of all its writes together>
  local timeout writes need_s need
  timeout=$(job_lines "$1" | sed -n 's/^    timeout-minutes: *\([0-9][0-9]*\).*/\1/p')
  writes=$(job_lines "$1" | grep -cE '^[[:space:]]*(run: )?bash \.github/scripts/gradlew-retry-transient\.sh ')
  need_s=$(( $2 * 60 + tries * ($3 * 60 + writes * backoff_s) + writes * wait_s ))
  need=$(( (need_s + 59) / 60 ))
  check "$1: timeout-minutes ${timeout:-?} covers $2 min of setup + $tries tries x ($3 min of writes + $writes x ${backoff_s} s of Gradle's own retries) + $writes x $((wait_s / 60)) min of waits = $need min" \
    eval '[ -n "$timeout" ] && [ "$writes" -gt 0 ] && [ "$timeout" -ge "$need" ]'
}
timeout_covers linux 4 21
timeout_covers windows 1 3

# MR-2925: the Linux job's android-native-libs step runs Gradle through
# gradlew-offline-first.sh with no cache, which waits and runs it again only
# when GRADLE_RETRY_WAITS is set (gradlew-offline-first-test.sh checks that).
# The sums above give that step one try, inside its setup minutes, so this
# workflow must not set it.
check "gradle-verification-metadata.yml sets no GRADLE_RETRY_WAITS: android-native-libs runs Gradle there once, as the sums above count it" \
  eval '! grep -qE "^[^#]*GRADLE_RETRY_WAITS[:=]" "$workflow"'

if [ "$fails" -ne 0 ]; then
  echo "::error::gradlew-retry-transient-test: $fails check(s) failed"
  exit 1
fi
echo "gradlew-retry-transient-test: all checks passed"
