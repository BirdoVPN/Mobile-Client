#!/usr/bin/env bash
#
# Self-test for .github/scripts/sdk-install.sh, run by Lint Check's "CI gate
# self-tests". A stand-in sdkmanager in a made-up SDK fails or succeeds as
# each case says and leaves the files behind that the real one leaves; a
# stand-in sleep, first on PATH, records the waits. No network, no real SDK.
# Last, android-ci.yml's step is checked to call the script.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/sdk-install.sh"
workflow="$(cd "$here/../workflows" && pwd)/android-ci.yml"
work=$(mktemp -d) || exit 2
trap 'rm -rf "${work:?}"' EXIT
fails=0
image='system-images;android-34;google_apis;x86_64'
broken='Warning: An error occurred while preparing SDK package Google APIs Intel x86_64 Atom System Image: Error on ZipFile unknown archive.'
reset='Warning: An error occurred while preparing SDK package Google APIs Intel x86_64 Atom System Image: Connection reset.'

check() { # <description> <command...>
  local what="$1"; shift
  if "$@"; then echo "ok    $what"; else echo "FAIL  $what"; fails=$((fails + 1)); fi
}
has() { grep -qF -- "$1" "$2"; }
hasnt() { ! grep -qF -- "$1" "$2"; }
lines() { [ "$(wc -l <"$2" | tr -d ' ')" = "$1" ]; }

mkdir -p "$work/bin"
cat >"$work/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$WORK/waits.log"
STUB
chmod +x "$work/bin/sleep"

# new_case: a made-up SDK. Call N of its sdkmanager notes its arguments, the
# first answer it reads and the partial files it finds. It then installs the
# packages, or, when ans/N exists, prints that text, leaves a partial last
# package behind and exits with 1.
new_case() {
  root=$(mktemp -d "$work/case.XXXXXX") || exit 2
  mkdir -p "$root/sdk/cmdline-tools/latest/bin" "$root/tmp" "$root/ans"
  : >"$root/calls.log"; : >"$root/waits.log"; : >"$root/found.log"
  cat >"$root/sdk/cmdline-tools/latest/bin/sdkmanager" <<'STUB'
#!/usr/bin/env bash
sdk="$WORK/sdk"
line=""; for a in "$@"; do line="$line[$a]"; done
read -r answer
echo "$line answer=$answer" >>"$WORK/calls.log"
n=$(wc -l <"$WORK/calls.log" | tr -d ' ')
find "$sdk" \( -path '*/.temp/*' -o -path '*/.downloadIntermediates/*' -o -name .installData \) -type f | sed "s#^$sdk/#$n #" >>"$WORK/found.log"
shift
for p in "$@"; do
  dir="$sdk/$(printf '%s' "$p" | tr ';' '/')"
  mkdir -p "$dir"
  if [ -f "$WORK/ans/$n" ] && [ "$p" = "${!#}" ]; then
    mkdir -p "$sdk/.temp/PackageOperation01" "$sdk/.downloadIntermediates" "$dir/.installer"
    echo broken >"$sdk/.temp/PackageOperation01/image.zip"
    echo half >"$sdk/.downloadIntermediates/image.zip"
    echo "path=$sdk/.temp/PackageOperation01" >"$dir/.installer/.installData"
    printf '[=====     ] 50%% Downloading\r[========= ] 90%% Unzipping\r\n%s\n' "$(cat "$WORK/ans/$n")"
    exit 1
  fi
  echo "call $n" >"$dir/package.xml"
done
echo done
STUB
  chmod +x "$root/sdk/cmdline-tools/latest/bin/sdkmanager"
}
run() { # <package...>: sets rc; the output is in $root/out
  WORK="$root" PATH="$work/bin:$PATH" ANDROID_HOME="$root/sdk" RUNNER_TEMP="$root/tmp" bash "$script" "$@" >"$root/out" 2>&1
  rc=$?
}

echo "== the first try works"
new_case
run emulator platform-tools "$image"
check "exit 0" [ "$rc" = 0 ]
check "one call, with the three packages and an answer to the licences" [ "$(cat "$root/calls.log")" = "[--install][emulator][platform-tools][$image] answer=y" ]
check "no wait" lines 0 "$root/waits.log"
check "no warning, no error" hasnt "::" "$root/out"

echo "== the first try fails, the second works (run 49628754365's error)"
new_case
echo "$broken" >"$root/ans/1"
run emulator platform-tools "$image"
check "exit 0" [ "$rc" = 0 ]
check "two calls" lines 2 "$root/calls.log"
check "the second call is the first one again" [ "$(sort -u "$root/calls.log" | wc -l | tr -d ' ')" = 1 ]
check "one wait, of 20 seconds" [ "$(cat "$root/waits.log")" = 20 ]
check "the second call found no partial file" lines 0 "$root/found.log"
check "the image is installed, by the second call" has "call 2" "$root/sdk/${image//;//}/package.xml"
check "a warning says why" has "::warning::sdk-install: sdkmanager failed (exit 1: $broken)" "$root/out"
check "no error" hasnt "::error::" "$root/out"
check "the log has both tries" [ "$(grep -c '^== try ' "$root/tmp/sdkmanager.log")" = 2 ]

echo "== a finished package is kept, an unfinished one goes"
new_case
echo "$broken" >"$root/ans/1"
mkdir -p "$root/sdk/platform-tools/.installer" "$root/sdk/build-tools/36.0.0"
echo keep >"$root/sdk/build-tools/36.0.0/package.xml"
echo keep >"$root/sdk/platform-tools/adb"
echo old >"$root/sdk/platform-tools/.installer/.installData"
run emulator platform-tools "$image"
check "exit 0" [ "$rc" = 0 ]
check "platform-tools, which had finished, still has its files" has keep "$root/sdk/platform-tools/adb"
check "a package that this call does not name is untouched" has keep "$root/sdk/build-tools/36.0.0/package.xml"
check "only the first call saw the old note in platform-tools" [ "$(cat "$root/found.log")" = "1 platform-tools/.installer/.installData" ]

echo "== both tries fail"
new_case
echo "$broken" >"$root/ans/1"
echo "$reset" >"$root/ans/2"
echo "never asked for" >"$root/ans/3"
run emulator platform-tools "$image"
check "exit 1" [ "$rc" = 1 ]
check "two calls, not three" lines 2 "$root/calls.log"
check "one wait" lines 1 "$root/waits.log"
check "the last line is the error, with the second try's reason" [ "$(tail -n 1 "$root/out")" = "::error::sdk-install: sdkmanager could not install emulator platform-tools $image in 2 tries (exit 1). Its last error: $reset" ]
check "the log has the first reason too" has "$broken" "$root/tmp/sdkmanager.log"

echo "== sdkmanager fails without a word"
new_case
: >"$root/ans/1"; : >"$root/ans/2"
run "$image"
check "exit 1" [ "$rc" = 1 ]
check "the error gives its last line" has "Its last error: [========= ] 90% Unzipping" "$root/out"

echo "== refused before any call"
for bad in "../x" "a;..;b" "/etc" "a b" "" "a;" ".temp"; do
  new_case
  run emulator "$bad"
  check "package name '$bad': exit 2, no call" [ "$rc $(wc -l <"$root/calls.log" | tr -d ' ')" = "2 0" ]
done
new_case
run
check "no package: exit 2, no call" [ "$rc $(wc -l <"$root/calls.log" | tr -d ' ')" = "2 0" ]
mv "$root/sdk/cmdline-tools/latest/bin/sdkmanager" "$root/sdkmanager.away"
run emulator
check "no sdkmanager: exit 2" [ "$rc" = 2 ]
mv "$root/sdk" "$root/sdk.away"
run emulator
check "no SDK: exit 2" [ "$rc" = 2 ]

echo "== android-ci.yml"
check "the emulator step calls the script once" [ "$(grep -cE '^ +bash \.github/scripts/sdk-install\.sh emulator platform-tools "\$SYSTEM_IMAGE"$' "$workflow")" = 1 ]
check "no other line of the workflow installs with sdkmanager" hasnt 'sdkmanager" --install' "$workflow"

if [ "$fails" -ne 0 ]; then
  echo "::error::sdk-install-test: $fails check(s) failed"
  exit 1
fi
echo "sdk-install-test: all checks passed"
