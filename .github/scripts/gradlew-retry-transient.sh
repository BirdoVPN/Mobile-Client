#!/usr/bin/env bash
#
# Runs ./gradlew <args>, and runs it again after a wait when it failed only
# because a repository refused it for a while: HTTP 429 (Too Many Requests),
# 408 or 5xx. Used by gradle-verification-metadata.yml's writes (MR-2856),
# and by gradlew-offline-first.sh for a build with no restored cache in a job
# that sets GRADLE_RETRY_WAITS (android.yml's release, MR-2925).
#
# WHY. Those writes download every dependency from Maven Central with no
# Gradle cache, on purpose: each checksum is computed from a fresh download.
# That is a lot of requests from one runner, and Maven Central's rate limit
# refused one: run 47579960345 (attempt 1, #704 @2c63451f), Write (Linux),
#   :app:syncRobolectricAndroidAll FAILED
#   > Could not GET 'https://repo.maven.apache.org/maven2/org/robolectric/
#     android-all-instrumented/14-robolectric-10818077-i7/...-i7.jar'.
#      > Received status code 429 from server: Too Many Requests
# Gradle had already retried it: gradle.properties gives every request 8
# tries over up to 254 s, and Gradle counts 408, 429 and 5xx as transient.
# A refusal that outlives that is a runner held off for minutes, so this
# waits minutes (GRADLE_RETRY_WAITS, default 300 then 600 seconds) and runs
# the whole command again. Attempt 2 of the same run, minutes later, passed.
#
# WHY A RE-RUN IS SAFE FOR --write-verification-metadata. Gradle writes the
# file even when the build fails: Gradle 9.9.3 calls
# WriteDependencyVerificationFile.buildFinished from
# BuildModelLifecycleListener.beforeModelDiscarded(model, buildFailed)
# without looking at buildFailed (DependencyManagementBuildScopeServices.
# registerBuildFinishedHooks), and buildFinished catches each configuration
# that fails to resolve (resolveAllConfigurationsAndForceDownload) before it
# merges into the existing file (maybeReadExistingFile) and writes it. So
# the failed try's entries are in the file, and the next try, in the same
# Gradle user home, adds what it then downloads. "The committed file is what
# the build resolves" still compares the finished file byte for byte, so a
# write that came out different would fail there, not pass quietly.
# Run, not only read (MR-2880): this repository's wrapper (9.9.3) against a
# local repository that answered one module with HTTP 429. The build failed
# on the 429 and still wrote the file, with the configuration that had
# resolved. The same command again, in the same Gradle user home, downloaded
# only the refused module and added it. A build that failed in a task wrote
# the file too.
#
# WHEN IT RUNS AGAIN. Only when the build failed AND one of its "* What went
# wrong:" sections says "Received status code 408|429|5xx from server",
# which is how Gradle reports an HTTP refusal it gave up on. Any other
# failure (a compile error, a 404 "Could not find", a verification failure,
# a test) is returned as it is, with no second run. A 429 that Gradle logged
# and then got past is outside those sections and buys nothing.
#
# THE PLUGIN RESOLVER (MR-2925). Gradle's plugin resolver reports ANY failure
# to fetch a plugin marker as "could not resolve plugin artifact", never with
# the status code (see gradle.properties). android.yml's release, which
# restores no Gradle cache, failed that way in 5 of 40 main pushes (runs
# 47457375633, 47467227312, 47583878049, 48457066168, 48460960739), each
# "BUILD FAILED in 4m 27s" to "4m 30s": gradle.properties' 8 tries and 254 s
# of back-off ran out, so Maven Central refused the runner the whole time. A
# definite answer, such as a plugin version that does not exist, fails within
# seconds, since Gradle never retries it. So this message buys another run
# only when the failed try took GRADLE_RETRY_PLUGIN_MIN_SECONDS or more: long
# enough to have used up Gradle's own retries. The self-test checks that this
# gate stays at most half of the back-off budget gradle.properties sets.
#
# NEVER A VERIFICATION FAILURE. A failure section that says "Dependency
# verification failed" or names verification-metadata gets no second run,
# even beside a refusal: the same files fail the same check on every try.
#
# Dependency verification is untouched: this only repeats the command.
#
# Usage: bash .github/scripts/gradlew-retry-transient.sh <gradle arguments>
#        (from the repository root, where ./gradlew is)
#   GRADLE_RETRY_WAITS  seconds to wait before each further try, in order
#                       (default "300 600": 3 tries; "" means 1 try)
#   GRADLE_RETRY_PLUGIN_MIN_SECONDS  how long a try that ended in "could not
#                       resolve plugin artifact" must have run to be tried
#                       again (default 120)
# The wait is sleep. No variable names the command to run (MR-2880: an
# environment that did would run its own command); the self-test puts a stub
# sleep first on PATH instead.
# Self-test: .github/scripts/gradlew-retry-transient-test.sh
set -uo pipefail

read -r -a waits <<<"${GRADLE_RETRY_WAITS-300 600}"
for w in ${waits[@]+"${waits[@]}"}; do
  case "$w" in
    ''|*[!0-9]*) echo "::error::gradlew-retry-transient: GRADLE_RETRY_WAITS must be whole seconds, got '$w'"; exit 2 ;;
  esac
done
tries=$(( ${#waits[@]} + 1 ))
plugin_min="${GRADLE_RETRY_PLUGIN_MIN_SECONDS-120}"
case "$plugin_min" in
  ''|*[!0-9]*) echo "::error::gradlew-retry-transient: GRADLE_RETRY_PLUGIN_MIN_SECONDS must be whole seconds, got '$plugin_min'"; exit 2 ;;
esac

log=$(mktemp "${TMPDIR:-/tmp}/gradlew-retry.XXXXXX") || {
  echo "gradlew-retry-transient: cannot create a log file: running once, without retries"
  exec ./gradlew "$@"
}
trap 'rm -f "$log"' EXIT

try=1
while :; do
  started=$SECONDS
  ./gradlew "$@" 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  took=$((SECONDS - started))
  if [ "$status" -eq 0 ]; then
    exit 0
  fi

  # Every "* What went wrong:" section, up to its "* Try:".
  wrong=$(awk '/^\* What went wrong:/ { on = 1 } /^\* Try:/ { on = 0 } on' "$log")
  if grep -qE 'Dependency verification failed|verification-metadata' <<<"$wrong"; then
    echo "gradlew-retry-transient: dependency verification failed (exit $status, ${took}s); not running it again"
    exit "$status"
  fi
  code=$(grep -oE 'Received status code (408|429|5[0-9][0-9]) from server' <<<"$wrong" | head -n 1 | grep -oE '[0-9]{3}')
  plugin=""
  if [ -z "$code" ] && [ "$took" -ge "$plugin_min" ] && grep -q 'could not resolve plugin artifact' <<<"$wrong"; then
    plugin="after ${took}s"
  fi
  if [ -z "$code" ] && [ -z "$plugin" ]; then
    echo "gradlew-retry-transient: the build failed for a reason other than an HTTP refusal, or a plugin artifact refused past Gradle's own retries (exit $status, ${took}s); not running it again"
    exit "$status"
  fi
  if [ "$try" -ge "$tries" ]; then
    if [ -n "$code" ]; then
      echo "::error::gradlew-retry-transient: a repository still answered HTTP $code after $tries tries; giving up (exit $status)"
    else
      echo "::error::gradlew-retry-transient: the plugin resolver still could not resolve a plugin artifact after $tries tries; giving up (exit $status)"
    fi
    exit "$status"
  fi
  wait_s="${waits[$((try - 1))]}"
  try=$((try + 1))
  if [ -n "$code" ]; then
    echo "::warning::gradlew-retry-transient: a repository answered HTTP $code after Gradle's own retries; waiting ${wait_s}s, then try $try of $tries"
  else
    echo "::warning::gradlew-retry-transient: the plugin resolver could not resolve a plugin artifact $plugin, past Gradle's own retries; waiting ${wait_s}s, then try $try of $tries"
  fi
  sleep "$wait_s"
done
