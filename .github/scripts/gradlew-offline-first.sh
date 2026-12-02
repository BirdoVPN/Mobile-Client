#!/usr/bin/env bash
#
# Runs ./gradlew <args> with --offline first, against the Gradle cache that
# setup-gradle restored, and online only when the offline build failed for
# want of something that is not in that cache.
#
# WHY. A warm job still asked Maven Central for things it had cached, and
# Maven Central's rate limit failed it (429 Too Many Requests, or the
# kotlin.multiplatform plugin marker "was not found", which is how Gradle's
# plugin resolver reports any failure; see gradle.properties). Gradle keeps a
# cached "missing" for an optional artifact, such as the jar it probes for
# beside every pom-packaged plugin marker, for 24 hours only, and main's cache
# is often older than that. With --offline, Gradle 9.9.0 uses every cached
# result whatever its age (DefaultCacheExpirationControl.applyOfflineRule:
# useCachedResult() for modules, artifacts and version listings), and answers
# anything not cached with "No cached version ... available for offline mode"
# (StartParameterResolutionOverride.OfflineModuleComponentRepository). So a
# warm build that has everything makes no request at all.
#
# WHEN IT GOES ONLINE. Only when the offline build failed AND its "What went
# wrong" section says so: it mentions offline mode, or it is the plugin
# resolver's catch-all "could not resolve plugin artifact" (a marker missing
# from the cache, reported that way under --offline too). Then the same
# command runs again online, as before this script, with gradle.properties'
# 8 tries. Any other failure (a compile error, a failing test, lint) is
# returned as it is, from the offline build: no second run, so a flaky test
# gets no second chance and a red build costs no extra minutes. A pull request
# that adds or bumps a dependency, or a run whose restored cache lacks
# something, goes online once.
#
# NO CACHE, NO OFFLINE. When $GRADLE_USER_HOME/caches/modules-2 does not exist
# (setup-gradle restored nothing: a new month's first run, or android.yml's
# release, which uses no caches) it runs online at once.
#
# Dependency verification is untouched: an offline build checks the cached
# files against gradle/verification-metadata.xml as an online one does.
#
# Usage: bash .github/scripts/gradlew-offline-first.sh <gradle arguments>
#        (from the repository root, where ./gradlew is)
# Self-test: .github/scripts/gradlew-offline-first-test.sh
set -uo pipefail

modules="${GRADLE_USER_HOME:-$HOME/.gradle}/caches/modules-2"
if [ ! -d "$modules" ]; then
  echo "gradlew-offline-first: no restored Gradle dependency cache ($modules): running online"
  exec ./gradlew "$@"
fi

log=$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/gradlew-offline.XXXXXX") || {
  echo "gradlew-offline-first: cannot create a log file: running online"
  exec ./gradlew "$@"
}
echo "gradlew-offline-first: running with --offline against the restored cache"
./gradlew --offline "$@" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
if [ "$status" -eq 0 ]; then
  rm -f "$log"
  exit 0
fi

# Every "* What went wrong:" section, up to its "* Try:".
wrong=$(awk '/^\* What went wrong:/ { on = 1 } /^\* Try:/ { on = 0 } on' "$log")
rm -f "$log"
if grep -qiE 'offline|could not resolve plugin artifact' <<<"$wrong"; then
  echo "::notice::gradlew-offline-first: the offline build lacked something the restored cache does not hold; running the same command online"
  exec ./gradlew "$@"
fi
echo "gradlew-offline-first: the offline build failed for another reason (exit $status); not running it again"
exit "$status"
