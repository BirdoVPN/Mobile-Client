#!/usr/bin/env bash
# Release gate (MR-3159): a release tag must name the version it builds.
#
# Usage: require-tag-matches-version.sh <prefix> [version file]
#   <prefix> is android-v or mac-v; the file defaults to version.properties.
#   GITHUB_REF   a ref refs/tags/<prefix>... is checked (a pushed tag, or a run
#                started by hand on one)
#   RELEASE_TAG  the release_tag input of a run started by hand, if it has one
#
# The builds take their version from version.properties of the checked-out
# commit, whatever the tag is called. Without this check a tag android-v1.4.42
# on a commit that still says 1.4.41 builds 1.4.41 and publishes it as 1.4.42.
#
# Runs in the FIRST job of a release workflow, before anything is built, signed
# or uploaded. Every tag it is given must be exactly <prefix><version>. Any
# doubt (no tag, a file it cannot read) fails: a gate that cannot tell must not
# pass. To add a build to an older release, start the run on that release's tag.
set -euo pipefail

prefix="${1:-}"
file="${2:-version.properties}"
case "$prefix" in
  android-v | mac-v) ;;
  *) echo "::error::require-tag-matches-version: the prefix must be android-v or mac-v; refusing."; exit 1 ;;
esac

if [ ! -r "$file" ]; then
  echo "::error::require-tag-matches-version: cannot read $file; refusing."
  exit 1
fi
version=""
for part in MAJOR MINOR PATCH; do
  # Exactly one line per part, 0 to 99 as app/build.gradle.kts asks, nothing after
  # it but a Windows line end, which every build reads past too.
  found=()
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*VERSION_${part}([[:space:]=:]|$) ]]; then found+=("$line"); fi
  done <"$file"
  if [ "${#found[@]}" -ne 1 ] || ! [[ "${found[0]}" =~ ^VERSION_${part}=(0|[1-9][0-9]?)$ ]]; then
    echo "::error::require-tag-matches-version: $file does not have exactly one line VERSION_${part}=<0 to 99>; refusing."
    exit 1
  fi
  version="${version:+$version.}${BASH_REMATCH[1]}"
done

checked=0
check() { # where the tag comes from, the tag
  if [ "$2" != "$prefix$version" ]; then
    # The tag can be typed in by hand: print only harmless characters of it.
    local shown="${2//[^A-Za-z0-9._-]/?}"
    echo "::error::$1 is '${shown:0:64}', but $file of this commit says $version, so it must be $prefix$version. Nothing was built, signed or uploaded."
    exit 1
  fi
  checked=1
}
case "${GITHUB_REF:-}" in
  "refs/tags/$prefix"*) check "The tag of this run" "${GITHUB_REF#refs/tags/}" ;;
esac
if [ -n "${RELEASE_TAG:-}" ]; then check "release_tag" "$RELEASE_TAG"; fi
if [ "$checked" -ne 1 ]; then
  echo "::error::require-tag-matches-version: no $prefix tag to check; refusing."
  exit 1
fi
echo "$prefix$version is the version of this commit; release may proceed."
