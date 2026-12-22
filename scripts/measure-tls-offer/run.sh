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
  "$@" < /dev/null | tee "$w/one.txt" || bad=1
  cat "$w/one.txt" >> "$w/all.txt"
  got=$(grep -c '^ANSWER ' "$w/one.txt") || true
  [ "$got" -ge "$want" ] || { echo "only $got of $want answers"; bad=1; }
}
mac=$(sw_vers -productVersion)
echo "== macOS $mac =="
probe $((${mac%%.*} >= 15 ? 3 : 2)) "$w/probe-mac"  # the heartbeat's client can be measured from macOS 15 and iOS 18 on
if [ -n "${ALSO_IOS:-}" ]; then
  xcodebuild -downloadPlatform iOS -buildVersion "$ALSO_IOS" > "$w/download.log" 2>&1 || { echo "iOS $ALSO_IOS could not be installed"; tail -n 3 "$w/download.log"; bad=1; }
fi
xcrun simctl list runtimes available --json > "$w/runtimes.json"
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
  udid=$(xcrun simctl create "tls-$version" "$phone" "$runtime" < /dev/null)
  xcrun simctl bootstatus "$udid" -b > "$w/boot.log" 2>&1 < /dev/null || { tail -n 3 "$w/boot.log"; bad=1; }
  probe $((${version%%.*} >= 18 ? 3 : 2)) xcrun simctl spawn "$udid" "$w/probe-sim"
  xcrun simctl shutdown "$udid" < /dev/null || true
  xcrun simctl delete "$udid" < /dev/null || true
done < "$w/runtimes.txt"
echo "== answers =="
grep '^ANSWER ' "$w/all.txt" || bad=1
exit $bad
