#!/usr/bin/env bash
# Test for latest-follows-play.sh against a stub `gh` that keeps release state in files.
# Run: bash .github/scripts/latest-follows-play-test.sh   (exit 0 = all passed)
# LFP_SCRIPT=<path> runs the same cases against another implementation (used to show fail-before).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="${LFP_SCRIPT:-$here/latest-follows-play.sh}"
workflow="$here/../workflows/github-latest-from-play.yml"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail=0
pass=0

# --- stub gh ---------------------------------------------------------------------------------------
# State: $GH_STUB_STATE/releases has one line per release, "<tag> <draft 0|1> <prerelease 0|1>";
# latest holds the Latest tag (empty = none); calls logs every call; dispatched one line per workflow
# run; a file named fail_list, fail_view, fail_latest, fail_make_latest or fail_dispatch makes `gh release list`,
# `gh release view`, the read of Latest, the make_latest PATCH or `gh workflow run` fail with the text in it, or
# like an API error if it is empty.
mkdir -p "$work/bin"
cat >"$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -u
S="$GH_STUB_STATE"
echo "gh $*" >>"$S/calls"
code() { printf '%s\n' "$1" | sed -nE 's/^android-v([0-9]+)\.([0-9]+)\.([0-9]+)$/\1 \2 \3/p' | awk '{ print $1*10000+$2*100+$3 }'; }
set_field() { # tag field value
  awk -v t="$1" -v f="$2" -v v="$3" '$1 == t { $f = v } 1' "$S/releases" >"$S/releases.new" && mv "$S/releases.new" "$S/releases"
}
auto_latest() { # what GitHub does when Latest stops being a full release: the newest full release
  best=""; bc=0
  while read -r t d p; do
    [ "$d" = 0 ] && [ "$p" = 0 ] || continue
    c=$(code "$t"); [ -n "$c" ] || continue
    if [ "$c" -gt "$bc" ]; then best="$t"; bc="$c"; fi
  done <"$S/releases"
  printf '%s\n' "$best" >"$S/latest"
}
api_error() { [ -e "$S/$1" ] || return 1; { [ -s "$S/$1" ] && cat "$S/$1" || echo "HTTP 502: Bad Gateway"; } >&2; }
if [ "$1" = release ] && [ "$2" = list ]; then
  [ -e "$S/fail_list" ] && { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
  awk '$2 == 0 && $3 == 0 { print $1 }' "$S/releases"; exit 0
fi
if [ "$1" = release ] && [ "$2" = view ]; then
  api_error fail_view && exit 1
  grep -q "^$3 " "$S/releases" || { echo "release not found" >&2; exit 1; } # gh 2.90's own words
  echo "$3"; exit 0
fi
if [ "$1" = release ] && [ "$2" = edit ]; then
  t="$3"; shift 3
  grep -q "^$t " "$S/releases" || { echo "release not found" >&2; exit 1; }
  for a in "$@"; do
    case "$a" in
      --draft=false) set_field "$t" 2 0 ;;
      --prerelease=false) set_field "$t" 3 0 ;;
      --prerelease=true) set_field "$t" 3 1; [ "$(cat "$S/latest")" = "$t" ] && auto_latest ;;
    esac
  done
  exit 0
fi
if [ "$1" = workflow ] && [ "$2" = run ]; then
  [ -e "$S/fail_dispatch" ] && { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
  echo "$3" >>"$S/dispatched"; exit 0
fi
if [ "$1" = api ] && [ "$2" = -X ]; then # api -X PATCH repos/R/releases/<id> -f make_latest=true --jq ...
  [ -e "$S/fail_make_latest" ] && { echo "HTTP 502: Bad Gateway" >&2; exit 1; }
  id="${4##*/}"; t="${id#id-}"; printf '%s\n' "$t" >"$S/latest"; echo "marked $t Latest"; exit 0
fi
if [ "$1" = api ]; then
  case "$2" in
    */releases/latest) api_error fail_latest && exit 1; l=$(cat "$S/latest"); [ -n "$l" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }; echo "$l"; exit 0 ;;
    */releases/tags/*) echo "id-${2##*/}"; exit 0 ;;
  esac
fi
echo "stub gh: unhandled call: $*" >&2
exit 2
STUB
chmod +x "$work/bin/gh"

# --- harness ---------------------------------------------------------------------------------------
n=0
setup() { # releases(one per line) latest probe
  n=$((n + 1))
  S="$work/case$n"; mkdir -p "$S"
  printf '%s\n' "$1" | sed '/^$/d' >"$S/releases"
  printf '%s\n' "$2" >"$S/latest"
  printf '%s\n' "$3" >"$S/probe"
  : >"$S/calls"; : >"$S/dispatched"
}
run() { # [event name]
  rc=0
  PATH="$work/bin:$PATH" GH_STUB_STATE="$S" GITHUB_REPOSITORY=o/r GITHUB_EVENT_NAME="${1:-schedule}" bash "$script" "$S/probe" >"$S/out" 2>&1 || rc=$?
}
check() { # name condition-command...
  local name="$1"; shift
  if "$@"; then pass=$((pass + 1)); echo "ok:   $name"
  else fail=$((fail + 1)); echo "FAIL: $name"; sed 's/^/    out: /' "$S/out"; sed 's/^/    state: /' "$S/releases"; echo "    latest: $(cat "$S/latest")"
  fi
}
full_tags() { awk '$2 == 0 && $3 == 0 && $1 ~ /^android-v/ { print $1 }' "$S/releases" | sort | tr '\n' ' ' | sed 's/ $//'; }
latest_is() { [ "$(cat "$S/latest")" = "$1" ]; }
full_is() { [ "$(full_tags)" = "$1" ]; }
rc_is() { [ "$rc" -eq "$1" ]; }
rc_nonzero() { [ "$rc" -ne 0 ]; }
dispatched() { [ "$(wc -l <"$S/dispatched" | tr -d ' ')" -eq "$1" ]; }
error_says() { grep -q "^::error::.*$1" "$S/out"; }
says_not() { ! grep -qF "$1" "$S/out"; }
no_edits() { ! grep -qE '^gh (release edit|api -X)' "$S/calls"; }

P_40="production   completed    versionCodes=['10440'] userFraction=-"
P_39="production   completed    versionCodes=['10439'] userFraction=-"
P_40_41="$P_40
production   inProgress   versionCodes=['10441'] userFraction=0.1"

# 1. Play has no completed production release: nothing is changed.
setup "android-v1.4.40 0 1" "" "production   inProgress   versionCodes=['10440'] userFraction=0.1"
run
check "no completed Play release: exit 0" rc_is 0
check "no completed Play release: no edits" no_edits
check "no completed Play release: no dispatch" dispatched 0

# 2. The normal path: Play reaches 100% on a prerelease; it becomes full and Latest.
setup "android-v1.4.39 0 0
android-v1.4.40 0 1" "android-v1.4.39" "$P_40"
run
check "Play 100% build is marked Latest" latest_is android-v1.4.40
check "Play 100% build is a full release" full_is "android-v1.4.39 android-v1.4.40"
check "forward move: exit 0" rc_is 0
check "forward move: F-Droid dispatched once" dispatched 1

# 3. Already in step: nothing to do.
setup "android-v1.4.39 0 0
android-v1.4.40 0 0
android-v1.4.41 0 1" "android-v1.4.40" "$P_40_41"
run
check "in step: exit 0" rc_is 0
check "in step: no edits" no_edits
check "in step: no dispatch" dispatched 0
check "in step: the 10% prerelease stays a prerelease" full_is "android-v1.4.39 android-v1.4.40"

# 4. The incident's shape: 1.4.40 published by hand as full + Latest while Play's 100% build is older
#    (here 1.4.39; in the real 2026-11-11..16 incident it was 1.4.37, see docs/RELEASE-LOG.md).
setup "android-v1.4.38 0 0
android-v1.4.39 0 0
android-v1.4.40 0 0" "android-v1.4.40" "$P_39
production   inProgress   versionCodes=['10440'] userFraction=0.1"
run
check "incident: 1.4.40 set back to prerelease" full_is "android-v1.4.38 android-v1.4.39"
check "incident: Latest back on Play's 100% build" latest_is android-v1.4.39
check "incident: run fails so the deviation is seen" rc_is 1
check "incident: F-Droid re-indexed" dispatched 1
check "incident: the error names the demoted tag" grep -q '::error::.*android-v1.4.40' "$S/out"

# 5. Published full but with "Set as latest" unticked: not Latest, still served by F-Droid and the banner.
setup "android-v1.4.40 0 0
android-v1.4.41 0 0" "android-v1.4.40" "$P_40_41"
run
check "full-not-Latest ahead of Play: set back to prerelease" full_is "android-v1.4.40"
check "full-not-Latest ahead of Play: Latest unchanged" latest_is android-v1.4.40
check "full-not-Latest ahead of Play: run fails" rc_is 1
check "full-not-Latest ahead of Play: F-Droid re-indexed" dispatched 1

# 6. Play's 100% build has no GitHub release, and a newer one was published full: still demoted.
setup "android-v1.4.39 0 0
android-v1.4.41 0 0" "android-v1.4.41" "$P_40_41"
run
check "no release for Play's build: the newer full release is demoted" full_is "android-v1.4.39"
check "no release for Play's build: run fails" rc_is 1
check "no release for Play's build: warning names it" grep -q '::warning::android-v1.4.40 has no GitHub release' "$S/out"

# 7. Only android-vX.Y.Z tags are judged; other releases are left alone.
setup "android-v1.4.40 0 0
ios-v9.9.9 0 0
xray-source-android-v1.4.41 0 1
android-v1.4.41-rc1 0 0" "android-v1.4.40" "$P_40"
run
check "other tags: exit 0" rc_is 0
check "other tags: no edits" no_edits
check "other tags: ios and suffixed tags still full" grep -q '^ios-v9.9.9 0 0$' "$S/releases"

# 8. A Latest that is OLDER than Play still moves forward (unchanged behaviour).
setup "android-v1.4.30 0 0
android-v1.4.40 0 1" "android-v1.4.30" "$P_40"
run
check "older Latest moves forward" latest_is android-v1.4.40

# 9. The release list cannot be read: the run fails, never "nothing to do".
setup "android-v1.4.40 0 0
android-v1.4.41 0 0" "android-v1.4.41" "$P_40"
: >"$S/fail_list"
run
check "release list error: run fails" rc_nonzero

# 10. The Play track list could not be read: the run fails with the reason. It used to pass as "nothing to do",
#     here with a full release ahead of Play (MR-2941 L1).
for probe in "  (could not read tracks: 503 backend error)" "edit 1 opened  (mode=probe, track=production)
  probe only - edit discarded, nothing changed" "beta         completed    versionCodes=['10441'] userFraction=-"; do
  setup "android-v1.4.40 0 0
android-v1.4.41 0 0" "android-v1.4.41" "$probe"
  run
  what=$(printf '%s\n' "$probe" | head -1 | tr -s ' ')
  check "unreadable Play track [$what]: run fails" rc_is 1
  check "unreadable Play track [$what]: the error gives the reason" error_says "Play production track could not be read"
  check "unreadable Play track [$what]: no edits" no_edits
  check "unreadable Play track [$what]: no dispatch" dispatched 0
done

# 11. A person makes Play's build a full release and Latest by hand: nothing is left to change, and F-Droid is
#     still re-indexed, because that edit does not start fdroid.yml (MR-2941 L3).
setup "android-v1.4.39 0 0
android-v1.4.40 0 0" "android-v1.4.40" "$P_40"
run release
check "hand promotion: exit 0" rc_is 0
check "hand promotion: no edits" no_edits
check "hand promotion: F-Droid re-indexed once" dispatched 1

# 12. Step 2 fails after step 1 set a release back: the run fails, and F-Droid is still re-indexed, so it does
#     not go on listing the release that was set back (MR-2941 L4).
setup "android-v1.4.39 0 0
android-v1.4.40 0 1
android-v1.4.41 0 0" "android-v1.4.41" "$P_40_41"
: >"$S/fail_make_latest"
run
check "step 2 fails after a demotion: run fails" rc_nonzero
check "step 2 fails after a demotion: 1.4.41 was set back" full_is "android-v1.4.39 android-v1.4.40"
check "step 2 fails after a demotion: F-Droid re-indexed once" dispatched 1

# 13. The F-Droid dispatch itself fails: the run fails and says how to start it by hand (MR-2941 L4).
setup "android-v1.4.39 0 0
android-v1.4.40 0 1" "android-v1.4.39" "$P_40"
: >"$S/fail_dispatch"
run
check "F-Droid dispatch fails: run fails" rc_nonzero
check "F-Droid dispatch fails: the error names the command" error_says "gh workflow run fdroid.yml"

# 14. GitHub cannot say whether Play's build has a release: the run fails with the reason. It used to pass as "has no
#     GitHub release" (MR-3032). An error that is not "release not found" is never taken for it, whatever it says.
for why in "" "error connecting to api.github.com" "HTTP 403: API rate limit exceeded" "HTTP 404: Not Found"; do
  setup "android-v1.4.39 0 0
android-v1.4.40 0 1" "android-v1.4.39" "$P_40"
  printf '%s' "$why" >"$S/fail_view"
  run
  what="${why:-HTTP 502: Bad Gateway}"
  check "release cannot be read [$what]: run fails" rc_nonzero
  check "release cannot be read [$what]: the error gives the reason" error_says "android-v1.4.40 could not be read from GitHub: $what"
  check "release cannot be read [$what]: it is not called missing" says_not "has no GitHub release"
  check "release cannot be read [$what]: no edits" no_edits
done

# 15. The same after step 1 set a release back: F-Droid is still re-indexed (MR-2941 L4).
setup "android-v1.4.39 0 0
android-v1.4.40 0 0
android-v1.4.41 0 0" "android-v1.4.41" "$P_40_41"
: >"$S/fail_view"
run
check "release cannot be read after a demotion: run fails" rc_nonzero
check "release cannot be read after a demotion: 1.4.41 was set back" full_is "android-v1.4.39 android-v1.4.40"
check "release cannot be read after a demotion: F-Droid re-indexed once" dispatched 1

# 16. GitHub cannot say which release is Latest: the run fails, nothing is moved. It used to count as "none", so
#     Latest was set again (MR-3032).
setup "android-v1.4.39 0 0
android-v1.4.40 0 0" "android-v1.4.40" "$P_40"
: >"$S/fail_latest"
run
check "Latest cannot be read: run fails" rc_nonzero
check "Latest cannot be read: the error gives the reason" error_says "Latest could not be read from GitHub: HTTP 502"
check "Latest cannot be read: no edits" no_edits
check "Latest cannot be read: no dispatch" dispatched 0

# 17. There is no Latest at all (GitHub answers 404): Play's build becomes Latest.
setup "android-v1.4.40 0 1" "" "$P_40"
run
check "no Latest yet: exit 0" rc_is 0
check "no Latest yet: Play's build becomes Latest" latest_is android-v1.4.40

# 18. The workflow runs this script, also on a hand-published release, and the old branch is gone.
S="$work/wiring"; mkdir -p "$S"; : >"$S/out"; : >"$S/releases"; : >"$S/latest"
check "workflow calls latest-follows-play.sh" grep -q 'bash .github/scripts/latest-follows-play.sh "$RUNNER_TEMP/out.txt"' "$workflow"
check "workflow also runs on a published/edited release" grep -qE '^ +types: \[published, released, edited\]' "$workflow"
check "workflow no longer leaves a Latest that is ahead of Play" bash -c '! grep -qF "newer than \$tag; leaving it" "$1"' _ "$workflow"
# How to hold the rule off is written down, with the workflow's real file name (MR-2941 L2).
for doc in "$workflow" "$here/../../docs/RELEASE-LOG.md"; do
  check "${doc##*/} says how to hold the rule off" grep -qF "gh workflow disable ${workflow##*/}" "$doc"
done

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ] && echo "all passed"
[ "$fail" -eq 0 ]
