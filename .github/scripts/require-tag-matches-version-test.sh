#!/usr/bin/env bash
# Test for require-tag-matches-version.sh, with made-up version files.
# Run: bash .github/scripts/require-tag-matches-version-test.sh   (exit 0 = all passed)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/require-tag-matches-version.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
fail=0
# The runner sets GITHUB_REF for this test too; each case sets its own.
unset GITHUB_REF RELEASE_TAG

expect() { # name want(0|1) words cmd...
  local name="$1" want="$2" words="$3" rc=0
  shift 3
  "$@" >"$work/out" 2>&1 || rc=$?
  if [ "$rc" -ne "$want" ] || ! grep -qF -- "$words" "$work/out"; then
    echo "FAIL: $name (exit $rc, wanted $want and '$words')"; sed 's/^/    /' "$work/out"; fail=1
  else
    echo "ok:   $name"
  fi
}
versions() { printf '# a comment\nVERSION_MAJOR=%s\nVERSION_MINOR=%s\nVERSION_PATCH=%s\n# VERSION_PATCH=7\n' "$@" >version.properties; }

versions 1 4 42
yes="android-v1.4.42 is the version of this commit"
no="so it must be android-v1.4.42. Nothing was built"
expect "pushed tag, equal" 0 "$yes" env GITHUB_REF=refs/tags/android-v1.4.42 bash "$script" android-v
expect "pushed tag, one version ahead" 1 "$no" env GITHUB_REF=refs/tags/android-v1.4.43 bash "$script" android-v
expect "pushed tag, one version behind" 1 "$no" env GITHUB_REF=refs/tags/android-v1.4.41 bash "$script" android-v
expect "pushed tag, only its start is equal" 1 "$no" env GITHUB_REF=refs/tags/android-v1.4.4 bash "$script" android-v
for tag in android-v android-v1.4 android-v1.4.42-rc1 android-v1.4.42.1 android-v1.4.420 android-v01.4.42 'android-v1?4?42'; do
  expect "pushed tag, malformed: $tag" 1 "$no" env GITHUB_REF="refs/tags/$tag" bash "$script" android-v
done
expect "by hand from main, release_tag equal" 0 "$yes" env GITHUB_REF=refs/heads/main RELEASE_TAG=android-v1.4.42 bash "$script" android-v
expect "by hand from main, an older release_tag" 1 "$no" env GITHUB_REF=refs/heads/main RELEASE_TAG=android-v1.4.41 bash "$script" android-v
expect "by hand from main, release_tag without the prefix" 1 "$no" env GITHUB_REF=refs/heads/main RELEASE_TAG=1.4.42 bash "$script" android-v
expect "by hand on a wrong tag, release_tag equal" 1 "$no" env GITHUB_REF=refs/tags/android-v1.4.41 RELEASE_TAG=android-v1.4.42 bash "$script" android-v
expect "by hand on the right tag, an older release_tag" 1 "$no" env GITHUB_REF=refs/tags/android-v1.4.42 RELEASE_TAG=android-v1.4.41 bash "$script" android-v
expect "the Mac's tag, equal" 0 "mac-v1.4.42 is the version" env GITHUB_REF=refs/tags/mac-v1.4.42 bash "$script" mac-v
expect "the Mac's tag, different" 1 "so it must be mac-v1.4.42" env GITHUB_REF=refs/tags/mac-v1.4.41 bash "$script" mac-v

expect "no tag at all" 1 "no android-v tag to check" bash "$script" android-v
expect "a branch that is called like a tag" 1 "no android-v tag to check" env GITHUB_REF=refs/heads/android-v1.4.42 bash "$script" android-v
expect "another program's tag" 1 "no mac-v tag to check" env GITHUB_REF=refs/tags/android-v1.4.42 bash "$script" mac-v
expect "no prefix" 1 "the prefix must be" env GITHUB_REF=refs/tags/android-v1.4.42 bash "$script"
expect "unknown prefix" 1 "the prefix must be" env GITHUB_REF=refs/tags/android-v1.4.42 bash "$script" android-

# A typed-in tag cannot start a line of its own, and with it a command to the runner.
RELEASE_TAG=$'android-v1.4.42\n::warning::made up' expect "release_tag with a second line" 1 "android-v1.4.42???warning??made?up" bash "$script" android-v
if grep -q '^::warning' out; then echo "FAIL: release_tag reached the start of a line"; fail=1; fi

# A version file that cannot be read for certain never passes, not even with the tag it seems to say.
run=(env GITHUB_REF=refs/tags/android-v1.4.42 bash "$script" android-v)
versions 1 4 ""; expect "a part without a value" 1 "VERSION_PATCH=<0 to 99>; refusing" "${run[@]}"
versions 1 4 042; expect "a leading zero" 1 "VERSION_PATCH=<0 to 99>; refusing" "${run[@]}"
versions 1 4 142; expect "a part over 99" 1 "VERSION_PATCH=<0 to 99>; refusing" "${run[@]}"
versions 1 4 "42 # next"; expect "words after the value" 1 "VERSION_PATCH=<0 to 99>; refusing" "${run[@]}"
versions $'1\r' $'4\r' $'42\r'; expect "Windows line ends" 0 "$yes" "${run[@]}"
versions 1 4 $'42\nVERSION_PATCH=41'; expect "a part twice" 1 "VERSION_PATCH=<0 to 99>; refusing" "${run[@]}"
versions 1 4 $'42\n VERSION_PATCH : 41'; expect "a part twice, spelled another way" 1 "VERSION_PATCH=<0 to 99>; refusing" "${run[@]}"
versions 1 4 $'42\nVERSION_PATCH 41'; expect "a part twice, without a sign" 1 "VERSION_PATCH=<0 to 99>; refusing" "${run[@]}"
printf 'VERSION_MAJOR=1\nVERSION_PATCH=42\n' >version.properties; expect "a part is missing" 1 "VERSION_MINOR=<0 to 99>; refusing" "${run[@]}"
printf 'VERSION_MAJOR=1\nVERSION_MINOR=4\nVERSION_PATCH=42' >version.properties; expect "no line end after the last part" 0 "$yes" "${run[@]}"
rm version.properties; expect "no version file" 1 "cannot read version.properties; refusing" "${run[@]}"

# This repository's own file is one that the gate can read.
own="$here/../../version.properties"
tag="android-v$(sed -n 's/^VERSION_[A-Z]*=//p' "$own" | paste -sd. -)"
expect "this repository's version.properties" 0 "$tag is the version" env GITHUB_REF="refs/tags/$tag" bash "$script" android-v "$own"

[ "$fail" -eq 0 ] && echo "all passed"
exit "$fail"
