#!/usr/bin/env bash
# MR-3060: a self-test that makes throwaway git repositories never writes into
# the repository of its caller, also when GIT_DIR and its relatives are set (as
# in a git hook). Before, such a run could commit into the caller's branch,
# change its config, or push to its origin.
#
# Every shell self-test that calls `git init` is found by that call and run
# with the variables pointing at a stand-in repository made here. It must pass
# and leave every file of the stand-in and of its origin as it was.
# Run: bash scripts/tests/self_tests_keep_to_their_own_repo_test.sh
set -euo pipefail

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/own-repo-selftest.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail=0
bad() { echo "::error::own-repo self-test: $*"; fail=1; }

# The stand-in: a commit on `work`, no branch `main`, and an origin of its own.
git init -q --bare "$work/origin.git"
git init -q "$work/caller"
[ "$(git -C "$work/caller" rev-parse --absolute-git-dir)" -ef "$work/caller/.git" ] \
  || { echo "::error::git does not work in $work/caller: stopped before the first write"; exit 1; }
git -C "$work/caller" checkout -q -b work
echo "the caller's file" >"$work/caller/file.txt"
git -C "$work/caller" add -A
git -C "$work/caller" -c user.name=selftest -c user.email=selftest@example.invalid \
  -c commit.gpgsign=false commit -q -m "the caller's commit"
git -C "$work/caller" remote add origin "$work/origin.git"

state() { # every file of both repositories, with its checksum
  (cd "$work" && find caller origin.git -type f -print0 | sort -z | xargs -0 cksum)
}
state >"$work/before"

found=0
for t in "$root"/.github/scripts/*-test.sh "$root"/scripts/tests/*.sh; do
  [ "$t" -ef "${BASH_SOURCE[0]}" ] && continue
  grep -qE '^[^#]*git_?( -C [^ ]+)? init ' "$t" || continue
  found=$((found + 1))
  name="${t#"$root"/}"
  rc=0
  # Started inside the stand-in, as a hook would: a script that drops the
  # variables but forgets its own folder is caught too.
  (cd "$work/caller" && GIT_DIR="$work/caller/.git" GIT_WORK_TREE="$work/caller" \
    GIT_INDEX_FILE="$work/caller/.git/index" GIT_COMMON_DIR="$work/caller/.git" \
    GIT_OBJECT_DIRECTORY="$work/caller/.git/objects" bash "$t") >"$work/out" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    bad "$name fails when the variables are set (exit $rc)"
    tail -n 15 "$work/out" | sed 's/^/    /'
  fi
  state >"$work/after"
  if cmp -s "$work/before" "$work/after"; then
    [ "$rc" -ne 0 ] || echo "ok    $name"
  else
    bad "$name changed the caller's repository:"
    diff "$work/before" "$work/after" | head -n 10 | sed 's/^/    /' || true
    cp "$work/after" "$work/before"
  fi
done
[ "$found" -ge 4 ] || bad "only $found self-tests that call git init were found; there were 4"

[ "$fail" -eq 0 ] && echo "own-repo self-test: all $found leave the caller's repository alone"
exit "$fail"
