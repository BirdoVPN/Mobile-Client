#!/usr/bin/env bash
#
# Self-test for scripts/check-action-pins.sh (MR-2882), run by Lint Check's
# "Action pin comments match their SHAs" before the real check. Each case is a
# throwaway repository holding one workflow. A stub gh, first on PATH, answers
# the tags and commits API from the table below, so nothing touches the
# network. The cases are the ways a step can name an action: a block
# `uses:`, a flow mapping `{uses: ...}`, a quoted key or value, an action in
# a sub-directory of its repository.
#
# shellcheck disable=SC2016 # each check is a single-quoted string that check() evals
set -uo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/check-action-pins.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0

check() { # <description> <command...>
  local what="$1"; shift
  if "$@"; then echo "ok    $what"; else echo "FAIL  $what"; fails=$((fails + 1)); fi
}

GO=d8cbb8045d7f43706b9177cceb36c1f91a6644d5        # actions/setup-go v7.1.0
CHECKOUT=3d3c42e5aac5ba805825da76410c181273ba90b1  # actions/checkout v7.0.1
CODEQL=915412ff23e8b7659517e607487dbeae018f2934    # github/codeql-action v4.39.5

# <owner/repo> <sha> <tag>: what the stub's tags API knows.
cat >"$work/tags.txt" <<EOF
actions/setup-go $GO v7.1.0
actions/checkout $CHECKOUT v7.0.1
github/codeql-action $CODEQL v4.39.5
EOF

mkdir -p "$work/bin"
cat >"$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
# gh api repos/<owner>/<repo>/tags --paginate --jq '...select(.commit.sha=="<sha>")...'
# gh api repos/<owner>/<repo>/commits/<sha> --jq .sha
[ "${1:-}" = api ] || exit 2
path=$2; shift 2
case "$path" in
  repos/*/tags)
    repo=${path#repos/}; repo=${repo%/tags}
    jq=""; while [ "$#" -gt 0 ]; do [ "$1" = --jq ] && jq=${2:-}; shift; done
    sha=$(printf '%s' "$jq" | grep -oE '[0-9a-f]{40}')
    awk -v r="$repo" -v s="$sha" '$1 == r && $2 == s { print $3 }' "$TAGS" ;;
  repos/*/commits/*)
    sha=${path##*/}; repo=${path#repos/}; repo=${repo%/commits/*}
    awk -v r="$repo" -v s="$sha" '$1 == r && $2 == s { found = 1 } END { exit !found }' "$TAGS" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$work/bin/gh"

# run <steps...>: one workflow whose steps are the given lines; sets rc and out.
run() {
  local dir="$work/case"
  rm -rf "$dir"; mkdir -p "$dir/.github/workflows"
  { printf 'on: pull_request\njobs:\n  build:\n    runs-on: ubuntu-24.04\n    steps:\n'
    printf '      %s\n' "$@"; } >"$dir/.github/workflows/ci.yml"
  out=$(cd "$dir" && PATH="$work/bin:$PATH" TAGS="$work/tags.txt" bash "$script" 2>&1)
  rc=$?
}

TRUE_PIN="- uses: actions/checkout@$CHECKOUT # v7.0.1"

run "$TRUE_PIN"
check "a block uses: with a true comment passes" \
  eval '[ "$rc" -eq 0 ] && grep -q "ok    actions/checkout # v7.0.1" <<<"$out"'

run "$TRUE_PIN" "- uses: actions/setup-go@$GO # v7.0.0"
check "a block uses: with a false comment fails" \
  eval '[ "$rc" -eq 1 ] && grep -q "FAIL  actions/setup-go says .# v7.0.0." <<<"$out"'

# MR-2882: the forms the old grep did not read.
run "$TRUE_PIN" "- {name: Go, uses: actions/setup-go@$GO} # v7.0.0"
check "a flow-style step with a false comment fails" \
  eval '[ "$rc" -eq 1 ] && grep -q "FAIL  actions/setup-go says .# v7.0.0." <<<"$out"'

run "$TRUE_PIN" "- \"uses\": actions/setup-go@$GO # v7.0.0"
check "a quoted uses key with a false comment fails" \
  eval '[ "$rc" -eq 1 ] && grep -q "FAIL  actions/setup-go says .# v7.0.0." <<<"$out"'

run "$TRUE_PIN" "- uses: \"actions/setup-go@$GO\" # v7.0.0"
check "a quoted reference with a false comment fails" \
  eval '[ "$rc" -eq 1 ] && grep -q "FAIL  actions/setup-go says .# v7.0.0." <<<"$out"'

run "$TRUE_PIN" "- uses: github/codeql-action/init@$CODEQL # v4.0.0"
check "an action in a sub-directory (codeql-action/init) with a false comment fails" \
  eval '[ "$rc" -eq 1 ] && grep -q "FAIL  github/codeql-action says .# v4.0.0." <<<"$out"'

run "$TRUE_PIN" "- {uses: github/codeql-action/analyze@$CODEQL} # v4.39.5"
check "a flow-style sub-directory action with a true comment passes" \
  eval '[ "$rc" -eq 0 ] && grep -q "ok    github/codeql-action # v4.39.5" <<<"$out"'

run "$TRUE_PIN" "# - {uses: actions/setup-go@$GO} # v7.0.0" \
  "- run: echo \"{uses: actions/setup-go@$GO} # v7.0.0\""
check "uses in a comment or a string is not a step" eval '[ "$rc" -eq 0 ]'

run "- run: echo nothing pinned"
check "no pinned action at all fails" \
  eval '[ "$rc" -eq 1 ] && grep -q "found no SHA-pinned actions at all" <<<"$out"'

if [ "$fails" -ne 0 ]; then
  echo "::error::check-action-pins-test: $fails check(s) failed"
  exit 1
fi
echo "check-action-pins-test: all checks passed"
