#!/usr/bin/env bash
#
# check-cert-pins.sh — the mechanism behind the "kept in sync" contract.
#
# Certificate pins are duplicated across several source files in this repo, in
# three different languages. Until now the only thing keeping them equal was a
# doc comment asserting that they were. This script is the enforcement.
#
# It runs THREE independent checks:
#
#   1. VENDOR    third_party/cert-pins.json is byte-identical to the SSOT in
#                birdo-shared/cert-pins.json (skipped when birdo-shared is not
#                checked out alongside, e.g. on CI runners).
#   2. DIVERGENCE  every pin file in this repo declares EXACTLY the pin set the
#                SSOT lists for the host it pins. Extra pin, missing pin, or
#                typo => failure, naming the file and the offending hash.
#   3. LIVENESS  for every pinned host, the LIVE certificate chain is fetched
#                and must contain at least one pinned SPKI. This is per-host:
#                a host whose pins have all gone stale fails even if other
#                hosts are fine.
#
# Check 3 is the one the old cert-pin-watchdog.yml got wrong. It read only
# cert_pin.rs, ignored the DoH hosts entirely, and failed only when NONE of the
# pins across the whole file matched — so a DoH provider that had migrated CA
# (as cloudflare-dns.com actually had, silently, for months) passed cleanly.
#
# Exit 0 = all checks pass. Exit 1 = a real divergence or a dead pin set.
#
# Usage:
#   scripts/check-cert-pins.sh              # all checks
#   scripts/check-cert-pins.sh --offline    # skip check 3 (no network)

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SSOT="$REPO_ROOT/third_party/cert-pins.json"
UPSTREAM="$REPO_ROOT/../birdo-shared/cert-pins.json"

OFFLINE=0
[ "${1:-}" = "--offline" ] && OFFLINE=1

FAILED=0
fail() { echo "FAIL  $*" >&2; FAILED=1; }
ok()   { echo "ok    $*"; }
info() { echo "      $*"; }

command -v python3 >/dev/null 2>&1 && PY=python3 || PY=python

if [ ! -f "$SSOT" ]; then
  echo "FAIL  vendored SSOT missing: $SSOT" >&2
  exit 1
fi

echo "=== 1. vendored SSOT vs birdo-shared ==="
if [ -f "$UPSTREAM" ]; then
  if "$PY" - "$SSOT" "$UPSTREAM" <<'PYEOF'
import json, sys
a = json.load(open(sys.argv[1])); b = json.load(open(sys.argv[2]))
sys.exit(0 if a == b else 1)
PYEOF
  then ok "third_party/cert-pins.json matches birdo-shared/cert-pins.json"
  else fail "third_party/cert-pins.json has DRIFTED from birdo-shared/cert-pins.json — re-vendor it"
  fi
else
  info "skipped — birdo-shared not checked out alongside this repo"
fi

echo
echo "=== 2. pin files vs SSOT (divergence) ==="
"$PY" - "$SSOT" "$REPO_ROOT" <<'PYEOF'
import json, re, sys, os

ssot_path, root = sys.argv[1], sys.argv[2]
ssot = json.load(open(ssot_path))

B64 = r'[A-Za-z0-9+/]{42,44}='

def strip_line_comments(text, markers=('//',)):
    """Drop comment tails so a retired pin left in a comment cannot satisfy
    the check — the exact hole that lets a 'fixed' pin quietly stay dead."""
    out = []
    for line in text.splitlines():
        for m in markers:
            i = line.find(m)
            if i != -1:
                line = line[:i]
        out.append(line)
    return "\n".join(out)

def strip_xml_comments(text):
    return re.sub(r'<!--.*?-->', '', text, flags=re.S)

def section(text, start_re, end_re):
    m = re.search(start_re, text, re.M)
    if not m:
        return None
    rest = text[m.end():]
    e = re.search(end_re, rest, re.M)
    return rest[:e.start()] if e else None

# Each extractor returns {host: set(pins)} from one file, or None if the file's
# structure could not be parsed (which is itself a failure — a parser that has
# silently stopped matching is indistinguishable from a file with no pins).
def rust_api(text):
    s = section(strip_line_comments(text),
                r'PINNED_SPKI_SHA256\s*:\s*&\[&str\]\s*=\s*&\[', r'^\];')
    return None if s is None else {"birdo.app": set(re.findall(B64, s))}

def rust_doh(text):
    s = section(strip_line_comments(text),
                r'DOH_PROVIDERS\s*:\s*&\[DoHProvider\]\s*=\s*&\[', r'^\];')
    if s is None:
        return None
    out = {}
    for host, body in re.findall(r'host:\s*"([^"]+)".*?pins:\s*&\[(.*?)\]', s, re.S):
        out[host] = set(re.findall(B64, body))
    return out or None

def kotlin_api(text):
    # Kotlin writes OkHttp pins as "sha256/<hash>". Match that prefix explicitly:
    # a bare B64 findall would swallow the '/' of 'sha256/' into the hash.
    s = section(strip_line_comments(text), r'val pins\s*=\s*arrayOf\(', r'^\s*\)')
    if s is None:
        return None
    return {"birdo.app": set(re.findall(r'"sha256/(' + B64 + r')"', s))}

def kotlin_doh(text):
    s = section(strip_line_comments(text),
                r'CertificatePinner\.Builder\(\)', r'\.build\(\)')
    if s is None:
        return None
    out = {}
    for host, pin in re.findall(r'\.add\(\s*"([^"]+)"\s*,\s*"sha256/(' + B64 + r')"', s):
        out.setdefault(host, set()).add(pin)
    return out or None

def swift_api(text):
    s = section(strip_line_comments(text),
                r'static let pins\s*:\s*Set<String>\s*=\s*\[', r'^\s*\]')
    return None if s is None else {"birdo.app": set(re.findall(B64, s))}

def android_xml(text):
    t = strip_xml_comments(text)
    out = {}
    for block in re.findall(r'<domain-config>(.*?)</domain-config>', t, re.S):
        hosts = re.findall(r'<domain[^>]*>([^<]+)</domain>', block)
        pins = set(re.findall(r'<pin[^>]*>\s*(' + B64 + r')\s*</pin>', block))
        for h in hosts:
            out.setdefault(h.strip(), set()).update(pins)
    return out or None

EXTRACTORS = [
    ("src-tauri/src/api/cert_pin.rs",                                       rust_api),
    ("src-tauri/src/vpn/doh.rs",                                            rust_doh),
    ("app/src/main/java/app/birdo/vpn/di/NetworkModule.kt",                 kotlin_api),
    ("app/src/main/java/app/birdo/vpn/data/network/DohResolver.kt",         kotlin_doh),
    ("app/src/main/res/xml/network_security_config.xml",                    android_xml),
    ("iosApp/iosApp/Services/APIClient.swift",                              swift_api),
    ("iosApp/PacketTunnel/PacketTunnelProvider.swift",                      swift_api),
]

expected = {h: {p["hash"] for p in v["pins"]} for h, v in ssot["hosts"].items()}
retired  = {r["hash"] for r in ssot.get("_removed", [])}

seen_any = False
failed = False
for rel, fn in EXTRACTORS:
    path = os.path.join(root, rel)
    if not os.path.exists(path):
        continue
    seen_any = True
    got = fn(open(path, encoding="utf-8").read())
    if got is None:
        print(f"FAIL  {rel}: could not parse the pin declaration - "
              f"the extractor in check-cert-pins.sh needs updating "
              f"(a silently-unparsed file must never pass)")
        failed = True
        continue
    for host, pins in got.items():
        want = expected.get(host)
        if want is None:
            print(f"FAIL  {rel}: pins host '{host}' which the SSOT does not declare")
            failed = True
            continue
        missing, extra = want - pins, pins - want
        if not missing and not extra:
            print(f"ok    {rel} [{host}] {len(pins)} pins match SSOT")
            continue
        failed = True
        for p in sorted(missing):
            print(f"FAIL  {rel} [{host}] MISSING pin {p}")
        for p in sorted(extra):
            note = " (retired in SSOT._removed — delete it here)" if p in retired else ""
            print(f"FAIL  {rel} [{host}] UNKNOWN pin {p}{note}")

if not seen_any:
    print("FAIL  no known pin files found in this repo — is the extractor list stale?")
    failed = True

# ---------------------------------------------------------------------------
# SWEEP: find pin files nobody registered above.
#
# The extractor list is hand-maintained, which is the same weakness that
# produced the drift in the first place: a new file carrying pins is simply
# never looked at, and the check reports green. This sweep reads every file of
# the repo (scripts/repo_files.py) and fails on any that holds a hash the SSOT
# knows about and that no extractor reads. A pin site the checker cannot see is
# a pin site that rots.
#
# It is how iosApp/PacketTunnel/PacketTunnelProvider.swift was found: a second,
# FAIL-CLOSED pinning delegate carrying its own stale copy of the pin set.
# ---------------------------------------------------------------------------
known_hashes = set()
for _pins in expected.values():
    known_hashes |= _pins
known_hashes |= retired

covered = {os.path.normpath(rel) for rel, _ in EXTRACTORS}
covered.add(os.path.normpath("third_party/cert-pins.json"))
covered.add(os.path.normpath("scripts/check-cert-pins.sh"))

SKIP_DIRS = {".git", "build", "target", "node_modules", "dist", ".gradle",
             "DerivedData", "Pods", ".idea", "vendor", "third_party"}
TEXT_EXT = {".rs", ".kt", ".kts", ".java", ".swift", ".xml", ".json", ".m",
            ".mm", ".h", ".c", ".cpp", ".ts", ".js", ".py", ".sh", ".yml",
            ".yaml", ".toml", ".md", ".plist", ".gradle", ".properties"}

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(root, "scripts"))
from repo_files import repo_files

unregistered = []
for name in repo_files(root, SKIP_DIRS):
    if os.path.splitext(name)[1].lower() not in TEXT_EXT:
        continue
    rel = os.path.normpath(name)
    if rel in covered:
        continue
    try:
        body = open(os.path.join(root, rel), encoding="utf-8", errors="ignore").read()
    except OSError:
        continue
    hits = sorted(h for h in known_hashes if h in body)
    if hits:
        unregistered.append((rel, hits))

for rel, hits in unregistered:
    print("FAIL  " + rel + ": contains " + str(len(hits)) + " known certificate "
          "pin(s), but no extractor in check-cert-pins.sh reads this file, so "
          "its pins are never checked against the SSOT. Add an extractor.")
    for h in hits[:3]:
        print("        " + h)
    failed = True

if not unregistered:
    print("ok    sweep: no unregistered pin-bearing files (" +
          str(len(covered) - 2) + " pin files known to the checker)")

sys.exit(1 if failed else 0)
PYEOF
[ $? -ne 0 ] && FAILED=1

if [ "$OFFLINE" -eq 1 ]; then
  echo
  echo "=== 3. live chain liveness — SKIPPED (--offline) ==="
  exit $FAILED
fi

echo
echo "=== 3. live chain liveness (per host) ==="

# Hosts to dial, and the SNI/connect address to reach them by. The DoH hosts
# are dialled by a pinned IP because a hostile or captive local resolver can
# point the name anywhere — exactly what happened on the machine this script
# was written on, where cloudflare-dns.com resolved to an ISP landing page.
connect_addr() {
  case "$1" in
    cloudflare-dns.com) echo "1.1.1.1:443" ;;
    *)                  echo "$1:443" ;;
  esac
}
# The names to dial for a pinned host. The apps call two names under birdo.app
# with the same pins, and either could get a certificate of its own:
# api.birdo.app, and birdo.app for the client settings.
names_for() {
  case "$1" in
    birdo.app) echo "api.birdo.app birdo.app" ;;
    *)         echo "$1" ;;
  esac
}

# WHICH HOSTS TO DIAL. Not every host in the SSOT -- only the ones THIS repo
# actually pins.
#
# The SSOT is shared, so it can carry hosts this app does not pin. Until
# 2026-10-01 it carried four: this app enforces birdo.app and cloudflare-dns.com,
# while dns.google and dns.quad9.net rode along in the vendored copy purely so
# the file stayed byte-identical to the SSOT for the vendor check. Older Android
# releases did pin and dial both, with hashes of their own rather than the
# SSOT's: android-v1.4.20's DohResolver.kt pins dns.quad9.net to DigiCert TLS
# RSA4096 Root G5 (fwza0LRM..., line 33) and resolves through it (lines 60-62),
# and does the same for dns.google. P6-CLI-A-06 removed both (android-v1.4.24
# is the first tag without them; the Android floor is 1.4.30). Both were then retired from
# the SSOT (birdo-shared #20), so today every host in it is one this app pins;
# the derivation below stays because the next shared-only host would bring the
# same problem back.
#
# Dialling all four made this check fail on any runner that could not reach those
# two -- a daily red for hosts this app does not pin and cannot be harmed by. A
# check that cries wolf every day is worse than no check: it is how a real failure
# gets scrolled past. (This estate has already lost two alert channels to exactly
# that.)
#
# The list is DERIVED, not hand-maintained: a host counts as pinned here if any of
# its SSOT pins appears in a source file of this repo. Add a provider to the app
# and it starts being dialled automatically; drop one and it stops. A hardcoded
# list would drift the moment someone did either.
HOSTS=$("$PY" - "$SSOT" "$REPO_ROOT" <<'PYEOF'
import io, json, os, sys

ssot = json.load(open(sys.argv[1]))
root = sys.argv[2]

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(root, "scripts"))
from repo_files import repo_files

# The files that can carry a pin. Same surface check 2 reads.
SRC_EXT = (".kt", ".swift", ".xml", ".java")
SKIP_DIRS = {".git", "build", ".gradle", "node_modules", "third_party", "scripts"}

blob = []
for name in repo_files(root, SKIP_DIRS):
    if name.endswith(SRC_EXT):
        try:
            blob.append(io.open(os.path.join(root, name), encoding="utf-8",
                                errors="replace").read())
        except Exception:
            pass
text = "\n".join(blob)

# A hash can belong to MORE THAN ONE host: GTS Root R4 was pinned for birdo.app
# AND for dns.google until the latter's retirement. Counting any matching pin
# would mark such a host as pinned
# here purely because a birdo.app file carries R4 -- the same host-scoping trap
# that makes a _removed lookup by hash alone a false positive. So only pins that
# are EXCLUSIVE to a host count as evidence that this repo pins that host.
owners = {}
for host, entry in (ssot.get("hosts") or {}).items():
    for p in (entry.get("pins") or []):
        h = p.get("hash")
        if h:
            owners.setdefault(h, set()).add(host)

pinned = []
for host, entry in (ssot.get("hosts") or {}).items():
    exclusive = [p.get("hash") for p in (entry.get("pins") or [])
                 if p.get("hash") and len(owners.get(p["hash"], ())) == 1]
    # A host whose every pin is shared cannot be told apart this way; fall back to
    # all of its pins rather than silently dropping it from the dialled set.
    candidates = exclusive or [p.get("hash") for p in (entry.get("pins") or []) if p.get("hash")]
    if any(h in text for h in candidates):
        pinned.append(host)

if not pinned:
    sys.stderr.write("no pinned host found in any source file -- the extractor is broken\n")
    sys.exit(1)

print(" ".join(sorted(pinned)))
PYEOF
) || { fail "could not determine which hosts this repo pins"; echo; }

# Say out loud what is NOT being dialled, so a silently narrowed check can never
# read as full coverage.
ALL_HOSTS=$("$PY" -c "import json,sys;print(' '.join(sorted(json.load(open(sys.argv[1]))['hosts'])))" "$SSOT")
for _h in $ALL_HOSTS; do
  case " $HOSTS " in
    *" $_h "*) ;;
    *) info "$_h: not pinned by this repo — not dialled (it is carried in the vendored copy only so the file matches the SSOT)" ;;
  esac
done

PLACES=$(for host in $HOSTS; do for name in $(names_for "$host"); do echo "$host/$name"; done; done)
for place in $PLACES; do
  host=${place%%/*}; sni=${place#*/}; addr=$(connect_addr "$sni")
  chain=$(echo | openssl s_client -connect "$addr" -servername "$sni" -showcerts 2>/dev/null)
  if ! echo "$chain" | grep -q "BEGIN CERTIFICATE"; then
    fail "$host: could not retrieve a certificate chain from $addr"
    continue
  fi

  tmp=$(mktemp -d)
  echo "$chain" | awk -v d="$tmp" '/-----BEGIN CERTIFICATE-----/{n++} n{print > (d "/c" n ".pem")}'
  live=""
  for f in "$tmp"/c*.pem; do
    [ -f "$f" ] || continue
    h=$(openssl x509 -in "$f" -pubkey -noout 2>/dev/null \
          | openssl pkey -pubin -outform DER 2>/dev/null \
          | openssl dgst -sha256 -binary 2>/dev/null | openssl base64)
    [ -n "$h" ] && live="$live$h"$'\n'
  done
  rm -rf "$tmp"

  pinned=$("$PY" -c "
import json,sys
d=json.load(open(sys.argv[1]))
print('\n'.join(p['hash'] for p in d['hosts'][sys.argv[2]]['pins']))" "$SSOT" "$host")

  match=""
  while IFS= read -r h; do
    [ -z "$h" ] && continue
    if printf '%s\n' "$pinned" | grep -qxF "$h"; then match="$h"; break; fi
  done <<< "$live"

  if [ -n "$match" ]; then
    ok "$host at $sni: live chain satisfies pin $match"
  else
    fail "$host at $sni: NO pinned SPKI is present in the live chain — clients pinning this host CANNOT CONNECT."
    info "  live chain:  $(echo "$live" | tr '\n' ' ')"
    info "  pinned:      $(echo "$pinned" | tr '\n' ' ')"
    info "  Fix by ADDING the new chain pin to birdo-shared/cert-pins.json and every"
    info "  pin file, shipping it, and only then removing the old one."
  fi

  # Leaf expiry is informational: chain-SPKI pins survive a leaf renewal.
  if [ "$host" = "birdo.app" ]; then
    na=$(echo "$chain" | openssl x509 -noout -enddate 2>/dev/null | sed 's/notAfter=//')
    if [ -n "$na" ]; then
      days=$(( ( $(date -u -d "$na" +%s) - $(date -u +%s) ) / 86400 ))
      info "  leaf expires $na ($days days) — FYI only, pins are on the CA chain"
      declared=$("$PY" -c "
import json,sys;print(json.load(open(sys.argv[1]))['hosts']['birdo.app'].get('leaf_expires',''))" "$SSOT")
      actual=$(date -u -d "$na" +%Y-%m-%d)
      # A LEAF RENEWAL IS NOT A FAILURE.
      #
      # This used to fail on any mismatch, which made it fail by itself roughly
      # every 90 days: the leaf auto-renews, `actual` moves forward, and the
      # declared field goes stale through nobody's fault. It held the scheduled
      # run RED for 7+ consecutive days across BOTH client repos while every pin
      # was healthy and every live chain satisfied it — training whoever reads
      # this job to ignore a red cert-pin check, which is the one job where that
      # habit is expensive.
      #
      # The pins are on the CA chain and survive a leaf renewal; this block's own
      # comment says so. So the direction of the change is what carries meaning:
      #
      #   forward  -> a normal renewal. Say the field needs refreshing, pass.
      #   backward -> the live leaf expires SOONER than we recorded. That is not
      #               a renewal; it means the certificate was replaced with a
      #               shorter-lived one. Worth a human. FAIL.
      if [ -n "$declared" ]; then
        d_epoch=$(date -u -d "$declared" +%s 2>/dev/null || echo "")
        a_epoch=$(date -u -d "$actual" +%s 2>/dev/null || echo "")
        if [ -z "$d_epoch" ] || [ -z "$a_epoch" ]; then
          # Never silently skip: an unparseable date means this control did not
          # run, and a check that cannot run must not report green.
          fail "birdo.app: cannot compare leaf expiry (declared='$declared' actual='$actual')"
        elif [ "$a_epoch" -lt "$d_epoch" ]; then
          fail "birdo.app: live leaf expires $actual, EARLIER than the declared $declared — the certificate was replaced with a shorter-lived one, not renewed"
        elif [ "$actual" != "$declared" ]; then
          info "  leaf renewed forward: SSOT says $declared, live is $actual — refresh leaf_expires/leaf_expires_measured in birdo-shared (cosmetic, pins unaffected)"
        fi
      fi
      # Renewal-window warning: the pins survive a renewal, but a leaf that is
      # about to lapse with nobody watching is a real outage in waiting.
      if [ "$days" -lt 21 ]; then
        fail "birdo.app: leaf expires in $days days — inside the renewal window, confirm auto-renewal is working"
      fi
    fi
  fi
done

echo
if [ "$FAILED" -eq 0 ]; then echo "ALL CERT-PIN CHECKS PASSED"; else echo "CERT-PIN CHECKS FAILED" >&2; fi
exit $FAILED
