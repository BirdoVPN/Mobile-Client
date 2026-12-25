#!/bin/bash
# TEMPORARY, never merged, and only for a hosted runner (it writes to /etc/hosts there). Which TLS key-exchange groups do the
# Apple app's own network clients offer to api.birdo.app? Section 8 of birdo-web's docs/PQ-THREAT-MODEL.md asks for it.
#   1. /etc/hosts leads api.birdo.app to this machine, so nothing reaches our servers.
#   2. cut.py takes the lines that set up the clients out of the app's sources, as they are.
#   3. main.swift starts these clients and a listener in one process. The listener reads the first TLS message (the ClientHello),
#      answers nothing and closes. Printed: group numbers, key-share numbers, TLS versions. No key bytes, no random.
#   4. It runs once in a simulator of every iOS version on this image, and once on macOS itself.
# The end is red if one of them could not be measured. Whether the hybrid group is offered is the answer, not a condition.
set -euo pipefail
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "only for a hosted runner"; exit 2; }
cd "$(git rev-parse --show-toplevel)"
here=scripts/measure-tls-offer
w=$(mktemp -d)
[ -z "${XCODE:-}" ] || sudo xcode-select -s "/Applications/Xcode_$XCODE.app/Contents/Developer"
xcodebuild -version
printf '127.0.0.1 api.birdo.app\n::1 api.birdo.app\n' | sudo tee -a /etc/hosts > /dev/null
found=$(dscacheutil -q host -a name api.birdo.app | sed -nE 's/^ip(v6)?_address: //p' | sort -u | paste -sd' ' -)
echo "api.birdo.app leads to: $found"
for a in $found; do case "$a" in 127.0.0.1 | ::1) ;; *) echo "the name still leads outside"; exit 2 ;; esac; done
[ -n "$found" ] || { echo "the name leads nowhere"; exit 2; }

python3 $here/cut.py iosApp "$w/clients.swift"
cp $here/main.swift iosApp/iosApp/Services/ClientIdentity.swift "$w/"
build() { # <sdk> <target> <out>
  xcrun --sdk "$1" swiftc -swift-version 5 -suppress-warnings -target "$2" "$w/main.swift" "$w/clients.swift" "$w/ClientIdentity.swift" -o "$3"
  echo "built for $2 with the $1 SDK $(xcrun --sdk "$1" --show-sdk-version)"
}
build macosx arm64-apple-macos14.0 "$w/probe-mac"
build iphonesimulator arm64-apple-ios17.0-simulator "$w/probe-sim"

bad=0
probe() { # <answers wanted> <command ...>: runs it; red if it fails, and red if it ends well but says too little
  local want=$1 got
  shift
  "$@" < /dev/null > "$w/one.txt" || bad=1  # a file, no pipe: what simctl starts lives on outside its group and would hold a pipe open
  cat "$w/one.txt"
  cat "$w/one.txt" >> "$w/all.txt"
  got=$(grep -c '^ANSWER ' "$w/one.txt") || true
  [ "$got" -ge "$want" ] || { echo "only $got of $want answers"; bad=1; }
}
sim() { # <seconds> <simctl arguments>: simctl with a time limit. On 25 December one call hung for 39 minutes and took the whole leg with it.
  perl -e '$s = shift; $p = fork // exit 126; if (!$p) { setpgrp(0, 0); exec @ARGV; exit 127 }
    $SIG{ALRM} = sub { print STDERR "stopped after $s s\n"; kill "KILL", -$p; waitpid $p, 0; exit 124 };
    alarm $s; waitpid $p, 0; exit($? & 127 ? 125 : $? >> 8)' "$1" xcrun simctl "${@:2}"
}
fresh() { # ends the simulator service; the next simctl call starts it anew
  killall -9 com.apple.CoreSimulator.CoreSimulatorService 2> /dev/null || true
  sleep 5
}
start() { # <simulator>: two tries. The first simulator of a leg needs up to 5.5 minutes, the later ones about 2
  local s
  for s in 600 360; do
    sim "$s" bootstatus "$1" -b > "$w/boot.log" 2>&1 < /dev/null && return 0
    echo "the simulator did not start (limit $s s)"
    tail -n 3 "$w/boot.log"
    fresh
  done
  return 1
}
mac=$(sw_vers -productVersion)
echo "== macOS $mac =="
probe $((${mac%%.*} >= 15 ? 3 : 2)) "$w/probe-mac"  # the heartbeat's client can be measured from macOS 15 and iOS 18 on
if [ -n "${ALSO_IOS:-}" ]; then
  xcodebuild -downloadPlatform iOS -buildVersion "$ALSO_IOS" > "$w/download.log" 2>&1 || { echo "iOS $ALSO_IOS could not be installed"; tail -n 3 "$w/download.log"; bad=1; }
fi
sim 300 list runtimes available --json > "$w/runtimes.json" || { echo "simctl does not answer"; exit 2; }
python3 - "$w/runtimes.json" > "$w/runtimes.txt" <<'PY'
import json, sys
for r in json.load(open(sys.argv[1]))["runtimes"]:
    phones = [d["identifier"] for d in r.get("supportedDeviceTypes", []) if d["name"].startswith("iPhone")]
    if r.get("platform", "iOS") == "iOS" and "iOS" in r["name"] and phones:
        print(r["identifier"], phones[-1], r["version"], r["buildversion"])
PY
[ -s "$w/runtimes.txt" ] || { echo "no iOS runtime on this image"; exit 2; }
while read -r runtime phone version build; do
  echo "== iOS $version ($build) =="
  sim 120 create "tls-$version" "$phone" "$runtime" > "$w/udid.txt" < /dev/null || { echo "no simulator for iOS $version"; bad=1; fresh; continue; }
  udid=$(cat "$w/udid.txt")
  if start "$udid"; then
    probe $((${version%%.*} >= 18 ? 3 : 2)) sim 240 spawn "$udid" "$w/probe-sim"
  else
    bad=1  # not measured; the other versions go on
  fi
  sim 60 shutdown "$udid" < /dev/null || true
  sim 60 delete "$udid" < /dev/null || true
done < "$w/runtimes.txt"
echo "== answers =="
grep '^ANSWER ' "$w/all.txt" || bad=1
exit $bad
