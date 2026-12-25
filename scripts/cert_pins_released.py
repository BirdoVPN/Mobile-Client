#!/usr/bin/env python3
"""cert_pins_released.py - the live certificate chains against the pin lists of
every released app version that is still in use.

scripts/check-cert-pins.sh holds the live chains against the pins in this tree.
Released apps carry the lists of their own tag. third_party/released-cert-pins.json
keeps those lists, one entry per app version, each with the tag, the commit and
the files it was read from. "Still in use" is said there too, per app, with the
reason (`in_use`).

    python3 scripts/cert_pins_released.py           the daily check (cert-pins.yml, job `liveness`)
    python3 scripts/cert_pins_released.py --write   read the tags that origin has again and write the file

The daily check does three things:

  TAGS  Every recorded list is read again from its tag and must be the same. A
        release tag that is not recorded yet is read and checked as well, with a
        note to run --write, so a new release is covered from its first day.
        A version that was not built from its tag's commit is named in
        `built_from` (app, version, commit, why) and is read from that commit.
  LIVE  Every address the apps dial is asked for its chain. Each pin file of a
        version must accept it: one certificate in the chain, as presented, has
        a pinned public key. A file that names several hosts (a DNS provider
        list) lists alternatives that the app tries in turn: one of them must
        be accepted, at every address that answered.

  CT    Every certificate that Certificate Transparency logs for a name the
        apps dial, and that has not expired, must be one the versions in use
        would accept if a server presented it: its issuer's key is pinned, or
        today's live chains show that issuer under a pinned certificate, or
        the file's `parents` table says a pinned certificate signed that
        issuer (directly or further up). A logged certificate nobody serves
        yet is how a move off the pins shows BEFORE it happens: a CA issues
        first, the edges switch days later. The issuers above are also
        learned from one RSA-only handshake per address: an edge can hold a
        second lineage that it serves only to clients that offer no ECDSA
        key. That look is never graded.

PARENTS A lineage no edge serves yet (a CDN's backup certificate) shows in no
        live chain. `parents` in the file names, for such an issuer, the key
        that signed it (key, name, parent, parent_name, source, review_by),
        read from the CA's own certificates. A pin on a parent helps only if
        that parent is in the chain the app checks. The table therefore
        counts only for a list whose every version checks its pins over the
        verified path, trust anchor included: `verified_path_from` in the
        file names, per app, the first such version. An app it does not name
        gets nothing from the table. An entry past its review_by is not
        used, and the run says so; a half entry stops the run.

KNOWN Some misses are known and accepted for a while: a released app keeps its
      list, and only users updating ends the miss. `known` in the file names
      them (app, versions, file, host, "live" or a CT issuer key, since,
      review_by, why). A known miss prints KNOWN and does not fail the run
      until its review_by; from the day after, it is a FAIL again. Any miss
      that no entry names fails the run, which opens the scheduled-run issue.

What did not run is never a pass: no tags, a file that cannot be read, no
answer from any host of a file, or no answer from the CT log is a FAIL that
says so.

It compares keys. It does not check the end date, the signatures or the roots
(check 3s does, for this tree), and it sees the one edge that answers here.
Both client repositories carry this file and its test byte for byte; each has
its own released-cert-pins.json.

Exit 0 = every version in use accepts the live chains, 1 = FAIL, 2 = usage.
"""
import base64
import concurrent.futures
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LISTS = os.path.join(ROOT, "third_party", "released-cert-pins.json")

# Pinned host -> the name sent in the handshake, and the addresses the apps dial.
# The DNS providers are dialled by address, as the apps do: the local resolver
# can point their names anywhere. Under birdo.app the apps call two names with
# the same pins, and either could get a certificate of its own: api.birdo.app,
# and birdo.app for the client settings. The test holds this list against the
# names in the app's code.
DIAL = {
    "birdo.app": ("api.birdo.app", ["api.birdo.app", "birdo.app"]),
    "cloudflare-dns.com": ("cloudflare-dns.com", ["1.1.1.1", "1.0.0.1", "104.16.248.249", "104.16.249.249"]),
    "dns.google": ("dns.google", ["8.8.8.8", "8.8.4.4"]),
    "dns.quad9.net": ("dns.quad9.net", ["9.9.9.9", "149.112.112.112"]),
}

PIN = r"[A-Za-z0-9+/]{43}="


def sent(host, address):
    """The name sent in the handshake with `address`: an address that is a name is called by that name."""
    return address if re.search("[a-z]", address) else DIAL[host][0]


def names_dialled(host, addresses=None):
    """Every name the apps call for `host`, each once."""
    return list(dict.fromkeys(sent(host, address) for address in addresses or DIAL[host][1]))


# ------------------------------------------------------- reading a tag's files
def block(text, start, end):
    """The declaration between two line patterns, without its comments. A `//`
    inside a string stays: a base64 hash can contain one."""
    found = re.search(start + r"(.*?)" + end, text, re.M | re.S)
    if not found:
        return ""
    return re.sub(r'("[^"\n]*")|//[^\n]*', lambda m: m.group(1) or "", found.group(1))


def api_pins(start, end):
    return lambda text: {"birdo.app": re.findall(r'"(?:sha256/)?(%s)"' % PIN, block(text, start, end))}


def rust_doh(text):
    declared = block(text, r"^const DOH_PROVIDERS: &\[DoHProvider\] = &\[", r"^\}?\];")
    return {host: re.findall(PIN, pins) for host, pins in
            re.findall(r'\bhost: "([^"]+)".*?\bpins: &\[(.*?)\]', declared, re.S)}


def kotlin_doh(text):
    found = {}
    for host, pin in re.findall(r'\.add\(\s*"([^"]+)",\s*"sha256/(%s)"' % PIN,
                                block(text, r"CertificatePinner\.Builder\(\)", r"\.build\(\)")):
        found.setdefault(host, []).append(pin)
    return found


def android_xml(text):
    found = {}
    for config in re.findall(r"<domain-config>(.*?)</domain-config>", re.sub(r"<!--.*?-->", "", text, flags=re.S), re.S):
        for host in re.findall(r"<domain[^>]*>([^<]+)</domain>", config):
            found.setdefault(host.strip(), []).extend(re.findall(r"<pin [^>]*>\s*(%s)\s*</pin>" % PIN, config))
    return found


SWIFT = api_pins(r"^ *private static let pins: Set<String> = \[", r"^ *\]")
APPS = {  # app -> the start of its release tags, and its pin files
    "desktop": ("v", {
        "src-tauri/src/api/cert_pin.rs": api_pins(r"^const PINNED_SPKI_SHA256: &\[&str\] = &\[", r"^\];"),
        "src-tauri/src/vpn/doh.rs": rust_doh,
    }),
    "android": ("android-v", {
        "app/src/main/java/app/birdo/vpn/di/NetworkModule.kt": api_pins(r"^ *val pins = arrayOf\(", r"^ *\)"),
        "app/src/main/res/xml/network_security_config.xml": android_xml,
        "app/src/main/java/app/birdo/vpn/data/network/DohResolver.kt": kotlin_doh,
    }),
    "ios": ("android-v", {
        "iosApp/iosApp/Services/APIClient.swift": SWIFT,
        "iosApp/PacketTunnel/PacketTunnelProvider.swift": SWIFT,
    }),
}


class Stop(Exception):
    """Something the check needs could not be read."""


def git(repo, *args):
    done = subprocess.run(["git", "-C", repo, *args], capture_output=True, timeout=120)
    if done.returncode:
        raise Stop("git %s: %s" % (" ".join(args), done.stderr.decode("utf-8", "replace").strip()[:200]))
    return done.stdout.decode("utf-8")


def number(version):
    return tuple(int(part) for part in version.split("."))


def read_tag(repo, app, version, built=None):
    """One released version as released-cert-pins.json records it.
    `built`: the commit it was built from, when that is not its tag's."""
    prefix, files = APPS[app]
    tag = prefix + version
    source = built or tag
    pins = {}
    for path, reader in files.items():
        pins[path] = {host: sorted(found) for host, found in reader(git(repo, "show", source + ":" + path)).items()}
        if not pins[path] or not all(pins[path].values()):
            raise Stop("%s: no pins could be read from %s; teach scripts/cert_pins_released.py its new form" % (source, path))
        unknown = set(pins[path]) - set(DIAL)
        if unknown:
            raise Stop("%s: %s pins %s, and DIAL has no address for it" % (source, path, ", ".join(sorted(unknown))))
    return {"app": app, "version": version, "tag": tag,
            "commit": git(repo, "rev-parse", source + "^{commit}").strip(), "pins": pins}


def origin_tags(repo):
    """{tag: commit} of every tag on origin. A clone can keep tags that origin
    does not have, e.g. of a draft that was never published: no user has that
    version, and the daily check's checkout has no such tag."""
    found = {}
    for sha, tag, peeled in re.findall(r"^([0-9a-f]{40})\trefs/tags/(.+?)(\^\{\})?$", git(repo, "ls-remote", "--tags", "origin"), re.M):
        if peeled or tag not in found:  # an annotated tag also has a line with the commit it names
            found[tag] = sha
    return found


def read_tags(repo, in_use, origin=None, built_from=()):
    """Every released version from the first one in use, read from its tag, or
    from the commit that `built_from` names for it.
    `origin`: what origin_tags() returns; then only the tags it names, and each
    must name the same commit in this checkout."""
    found, built = [], {(entry["app"], entry["version"]): entry["commit"] for entry in built_from}
    tags = git(repo, "tag", "--list") if origin is None else "\n".join(origin)
    for app, use in in_use.items():
        versions = re.findall(r"^%s(\d+\.\d+\.\d+)$" % re.escape(APPS[app][0]), tags, re.M)
        versions = sorted((v for v in versions if number(v) >= number(use["from"])), key=number)
        if not versions:
            raise Stop("no release tag of %s from %s on is in this checkout; it needs the tags (fetch-depth: 0)" % (app, use["from"]))
        found += [read_tag(repo, app, version, built.pop((app, version), None)) for version in versions]
    if built:
        raise Stop("`built_from` names %s, and no release tag in use has that version"
                   % ", ".join("%s %s" % which for which in sorted(built)))
    for v in found:
        if origin is not None and git(repo, "rev-parse", v["tag"] + "^{commit}").strip() != origin[v["tag"]]:
            raise Stop("tag %s names another commit in this checkout than on origin; look at both before you write the file" % v["tag"])
    return found


# ------------------------------------------------------------ the recorded file
def load(path):
    """The file's content, with each version's list names replaced by the lists."""
    with open(path, encoding="utf-8") as f:
        doc = json.load(f)
    doc["versions"] = [dict(v, pins={file: {doc["lists"][name]["host"]: doc["lists"][name]["pins"] for name in names}
                                     for file, names in v["pins"].items()}) for v in doc["versions"]]
    for entry in doc.get("known", []):
        check_known(entry)
    for entry in doc.get("parents", []):
        check_parent(entry)
    check_built_from(doc.get("built_from", []))
    check_path_from(doc.get("verified_path_from", {}))
    return doc


KNOWN_KEYS = ("app", "from", "to", "file", "host", "what", "since", "review_by", "why")


def check_known(entry):
    """A `known` entry must say all of it; a half entry would silence too much."""
    if sorted(entry) != sorted(KNOWN_KEYS) or not all(isinstance(entry[k], str) and entry[k].strip() for k in KNOWN_KEYS):
        raise Stop("a `known` entry needs exactly %s, each a non-empty string: %s" % (", ".join(KNOWN_KEYS), json.dumps(entry)))
    if entry["app"] not in APPS or entry["host"] not in DIAL:
        raise Stop("a `known` entry names an unknown app or host: %s" % json.dumps(entry))
    if not (entry["what"] == "live" or re.fullmatch("ct:" + PIN, entry["what"])):
        raise Stop('a `known` entry\'s "what" is "live" or "ct:<issuer key>": %s' % json.dumps(entry))
    try:
        datetime.date.fromisoformat(entry["since"]), datetime.date.fromisoformat(entry["review_by"])
        number(entry["from"]), number(entry["to"])
    except ValueError:
        raise Stop("a `known` entry has a bad date or version: %s" % json.dumps(entry)) from None


PARENT_KEYS = ("key", "name", "parent", "parent_name", "source", "review_by")


def check_parent(entry):
    """A `parents` entry must say all of it: a wrong one would cover a CA nobody pinned."""
    if sorted(entry) != sorted(PARENT_KEYS) or not all(isinstance(entry[k], str) and entry[k].strip() for k in PARENT_KEYS):
        raise Stop("a `parents` entry needs exactly %s, each a non-empty string: %s" % (", ".join(PARENT_KEYS), json.dumps(entry)))
    if not (re.fullmatch(PIN, entry["key"]) and re.fullmatch(PIN, entry["parent"])) or entry["key"] == entry["parent"]:
        raise Stop("a `parents` entry needs two different keys: %s" % json.dumps(entry))
    try:
        datetime.date.fromisoformat(entry["review_by"])
    except ValueError:
        raise Stop("a `parents` entry has a bad review_by: %s" % json.dumps(entry)) from None


BUILT_KEYS = ("app", "version", "commit", "why")


def check_built_from(entries):
    """A `built_from` entry replaces what the tag says, so it must say all of it, once per version."""
    for entry in entries:
        if sorted(entry) != sorted(BUILT_KEYS) or not all(isinstance(entry[k], str) and entry[k].strip() for k in BUILT_KEYS):
            raise Stop("a `built_from` entry needs exactly %s, each a non-empty string: %s" % (", ".join(BUILT_KEYS), json.dumps(entry)))
        if (entry["app"] not in APPS or not re.fullmatch(r"\d+\.\d+\.\d+", entry["version"])
                or not re.fullmatch("[0-9a-f]{40}", entry["commit"])):
            raise Stop("a `built_from` entry names an unknown app, a bad version or no full commit id: %s" % json.dumps(entry))
    if len({(entry["app"], entry["version"]) for entry in entries}) != len(entries):
        raise Stop("`built_from` names one version twice")


def check_path_from(path_from):
    """`verified_path_from`: {app: the first version that checks pins over the verified path}."""
    try:
        good = isinstance(path_from, dict) and all(app in APPS and isinstance(first, str) and number(first)
                                                   for app, first in path_from.items())
    except ValueError:
        good = False
    if not good:
        raise Stop("`verified_path_from` names an unknown app or a bad version: %s" % json.dumps(path_from))


def table_counts(group, path_from):
    """True when every version of the group checks its pins over the verified path."""
    return all(v["app"] in path_from and number(v["version"]) >= number(path_from[v["app"]]) for v in group)


def in_date(parents, today):
    """The entries whose review_by has not passed."""
    return [entry for entry in parents if today <= datetime.date.fromisoformat(entry["review_by"])]


def ancestors(parents):
    """{key: every key above it} from the `parents` table, followed up to the top."""
    up = {}
    for entry in parents:
        up.setdefault(entry["key"], set()).add(entry["parent"])
    grown = True
    while grown:
        grown = False
        for keys in up.values():
            more = set().union(*(up.get(k, set()) for k in keys)) - keys
            if more:
                keys |= more
                grown = True
    return up


def known_for(known, group, path, host, what):
    """The entry that names this miss for EVERY version of the group, or None."""
    for entry in known:
        if (entry["file"], entry["host"], entry["what"]) != (path, host, what):
            continue
        if all(v["app"] == entry["app"] and number(entry["from"]) <= number(v["version"]) <= number(entry["to"])
               for v in group):
            return entry
    return None


def judged(entry, today):
    """'known' while the entry's review_by has not passed, else 'miss'."""
    return "known" if entry and today <= datetime.date.fromisoformat(entry["review_by"]) else "miss"


def about(entry, today):
    if not entry:
        return ""
    if judged(entry, today) == "known":
        return " (KNOWN since %s, review by %s: %s)" % (entry["since"], entry["review_by"], entry["why"])
    return " (known since %s, but its review_by %s has passed: review the entry)" % (entry["since"], entry["review_by"])


def dump(doc):
    """The file's text: each distinct list once, then one line per version."""
    names, lists, lines = {}, [], []
    for v in doc["versions"]:
        for hosts in v["pins"].values():
            for host, pins in hosts.items():
                if (host, *pins) not in names:
                    names[(host, *pins)] = "%s #%d" % (host, 1 + sum(h == host for h, *_ in names))
                    lists.append("    %s: %s" % (json.dumps(names[(host, *pins)]),
                                                json.dumps({"host": host, "pins": pins}, indent=2).replace("\n", "\n    ")))
        lines.append("    " + json.dumps(dict(v, pins={file: [names[(host, *pins)] for host, pins in hosts.items()]
                                                       for file, hosts in v["pins"].items()})))
    head = json.dumps({key: doc[key] for key in ("_comment", "in_use", "built_from", "known", "parents", "verified_path_from") if key in doc}, indent=2,
                      ensure_ascii=False)[:-2]
    return '%s,\n  "lists": {\n%s\n  },\n  "versions": [\n%s\n  ]\n}\n' % (head, ",\n".join(lists), ",\n".join(lines))


def check_tags(recorded, tagged):
    """(failed, lines, the versions to hold against the live chains)."""
    failed, lines = False, []
    by_tag = {(v["app"], v["tag"]): v for v in tagged}
    for v in recorded:
        if (v["app"], v["tag"]) not in by_tag:
            failed = True
            lines.append("FAIL  %s %s: third_party/released-cert-pins.json records it, but this checkout has no tag %s"
                         % (v["app"], v["version"], v["tag"]))
        elif by_tag[(v["app"], v["tag"])] != v:
            failed = True
            lines.append("FAIL  %s %s: what third_party/released-cert-pins.json records is not what tag %s carries"
                         " (or the commit that `built_from` names for it)" % (v["app"], v["version"], v["tag"]))
    known = {(v["app"], v["tag"]) for v in recorded}
    new = [v for v in tagged if (v["app"], v["tag"]) not in known]
    for v in new:
        lines.append("note  %s %s is not recorded yet; its lists were read from tag %s and are checked below. "
                     "Record it: python3 scripts/cert_pins_released.py --write" % (v["app"], v["version"], v["tag"]))
    if not failed:
        lines.append("ok    %d recorded versions carry the lists of their tags" % len(recorded))
    return failed, lines, recorded + new


# -------------------------------------------------------------- the live chains
def keys_of(text):
    """base64 SHA-256 of the public key of every certificate in `text`, in order."""
    found = []
    for pem in re.findall(rb"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", text, re.S):
        key = subprocess.run(["openssl", "x509", "-pubkey", "-noout"], input=pem, capture_output=True, timeout=30).stdout
        body = re.search(rb"-----BEGIN PUBLIC KEY-----(.*?)-----END PUBLIC KEY-----", key, re.S)
        if not body:
            raise Stop("openssl read no public key from a certificate that was presented")
        found.append(base64.b64encode(hashlib.sha256(base64.b64decode(body.group(1))).digest()).decode())
    return found


def presented(name, address, offer=()):
    """The keys of the chain `address` presents for `name`; [] without an answer.
    `offer`: more s_client options, e.g. RSA_ONLY."""
    for pause in (2, 4, 0):  # one lost handshake is not a result
        try:
            text = subprocess.run(["openssl", "s_client", "-connect", address + ":443", "-servername", name, "-showcerts", *offer],
                                  input=b"", capture_output=True, timeout=10).stdout
        except subprocess.TimeoutExpired:
            text = b""
        if b"-----BEGIN CERTIFICATE-----" in text:
            return keys_of(text)
        time.sleep(pause)
    return []


# A ClientHello that offers only RSA signatures: the edge answers with its RSA
# lineage, if it has one. Used only to learn issuers' parents (check_ct).
RSA_ONLY = ("-sigalgs", "RSA-PSS+SHA256:RSA-PSS+SHA384:RSA-PSS+SHA512:RSA+SHA256:RSA+SHA384:RSA+SHA512")


def ask(hosts, offer=()):
    """{host: {address: the keys it presents}}"""
    places = [(host, address) for host in hosts for address in DIAL[host][1]]
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        chains = list(pool.map(lambda place: presented(sent(*place), place[1], offer), places))
    live = {}
    for (host, address), keys in zip(places, chains):
        live.setdefault(host, {})[address] = keys
    return live


def names(versions):
    """'android 1.4.40, 1.4.41; ios 1.4.41'"""
    found = {}
    for v in versions:
        found.setdefault(v["app"], []).append(v["version"])
    return "; ".join("%s %s" % (app, ", ".join(some)) for app, some in found.items())


def groups_of(versions):
    """Versions whose file carries the same lists share one line: {(path, hosts as JSON): [versions]}."""
    groups = {}
    for v in versions:
        for path, hosts in v["pins"].items():
            groups.setdefault((path, json.dumps(hosts)), []).append(v)
    return groups


def verdict_of(states):
    """One file's line from its hosts' states. A file with several hosts (a DNS
    provider list) works while one of them is clean; it is KNOWN while every
    host is clean or known."""
    if any(state == "ok" for state in states):
        return "ok  ", False
    if all(state in ("ok", "known") for state in states):
        return "KNOWN", False
    return "FAIL", True


def today_utc():
    return datetime.datetime.now(datetime.timezone.utc).date()


def check_live(versions, live, known=(), today=None):
    """(failed, lines). `live` is what ask() returns."""
    today = today or today_utc()
    failed, lines = False, []
    for host, chains in live.items():
        for address, keys in chains.items():
            lines.append("      %s at %s: %s" % (host, address, " ".join(keys) or "NO ANSWER"))
    for (path, hosts), group in groups_of(versions).items():
        verdicts, states = [], []
        for host, pins in json.loads(hosts).items():
            answered = {address: keys for address, keys in live[host].items() if keys}
            misses = [address for address, keys in answered.items() if not set(keys) & set(pins)]
            silent = set(names_dialled(host, live[host])) - set(names_dialled(host, answered) if answered else ())
            if not answered:
                verdicts.append((host, "no answer"))
                states.append("miss")
            elif silent:  # one name's chain says nothing about the other's
                verdicts.append((host, "no answer for %s%s" % (
                    ", ".join(sorted(silent)), "; NO PIN MATCHES at " + ", ".join(misses) if misses else "")))
                states.append("miss")
            elif misses:
                entry = known_for(known, group, path, host, "live")
                verdicts.append((host, "NO PIN MATCHES at " + ", ".join(misses) + about(entry, today)))
                states.append(judged(entry, today))
            else:
                verdicts.append((host, "ok"))
                states.append("ok")
        status, bad = verdict_of(states)
        failed |= bad
        lines.append("%s  %s: %s: %s" % (status, names(group), path.rsplit("/", 1)[-1],
                                         "; ".join("%s %s" % v for v in verdicts)))
    return failed, lines


# ----------------------------------------------- certificates logged in CT
# Cert Spotter (SSLMate), no account: the unexpired certificates for a name,
# wildcards included, with each issuer's key. Public data about public names.
CT_URL = "https://api.certspotter.com/v1/issuances?domain=%s&match_wildcards=true&expand=issuer"
CT_PAGES = 10
HEX = r"[0-9a-f]{64}"


def ct_get(url):
    """One page of the CT answer, or Stop. One retry after 30 s."""
    why = None
    for pause in (30, 0):
        try:
            request = urllib.request.Request(url, headers={"User-Agent": "cert-pins-check (read-only)",
                                                           "Accept": "application/json"})
            with urllib.request.urlopen(request, timeout=30) as answer:
                return json.loads(answer.read().decode("utf-8"))
        except Exception as error:  # noqa: BLE001 - every kind of no-answer is the same FAIL
            why = error
        time.sleep(pause)
    raise Stop("the CT log did not answer %s (%s)" % (url, why))


def b64(hexed):
    return base64.b64encode(bytes.fromhex(hexed)).decode()


def logged(host, get=ct_get, now=None):
    """The unexpired certificates CT logs for the names the apps dial for `host`, each once."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    found = {}
    for name in names_dialled(host):
        found.update((cert["id"], cert) for cert in logged_for(name, get, now))
    return list(found.values())


def logged_for(name, get, now):
    """The unexpired certificates CT logs for one name, wildcards included."""
    found, after = [], None
    for _ in range(CT_PAGES):
        page = get(CT_URL % name + ("&after=%s" % after if after else ""))
        if not isinstance(page, list):
            raise Stop("the CT log answered something that is not a list for %s" % name)
        if not page:
            return found
        for item in page:
            issuer = item.get("issuer") if isinstance(item.get("issuer"), dict) else {}
            issuer_key, own_key = str(issuer.get("pubkey_sha256", "")), str(item.get("pubkey_sha256", ""))
            if not re.fullmatch(HEX, issuer_key) or not re.fullmatch(HEX, own_key):
                raise Stop("CT entry %s for %s: its key or its issuer's key cannot be read" % (item.get("id"), name))
            end = datetime.datetime.fromisoformat(item["not_after"].replace("Z", "+00:00"))
            if end > now:
                cn = re.search(r"CN=([^,]+)", issuer.get("name", ""))
                found.append({"id": str(item["id"]), "issuer": cn.group(1) if cn else "?", "issuer_key": b64(issuer_key),
                              "key": b64(own_key), "not_before": item["not_before"], "not_after": item["not_after"]})
        after = page[-1]["id"]
    raise Stop("the CT log has more than %d pages for %s; raise CT_PAGES" % (CT_PAGES, name))


def check_ct(versions, live, issued, known=(), today=None, more=None, parents=(), path_from=None):
    """(failed, lines). `issued` is {host: what logged() returns}; `live` as for check_live;
    `more`: the RSA-only chains, in the same form, for issuers' parents and what is served;
    `parents` and `path_from`: the file's table and verified_path_from, for issuers no live chain shows."""
    path_from = path_from or {}
    today = today or today_utc()
    used = in_date(parents, today)
    above, served, table = {}, set(), ancestors(used)
    for chains in list(live.values()) + list((more or {}).values()):
        for keys in chains.values():
            served.update(keys[:1])
            for i, k in enumerate(keys):
                above.setdefault(k, set()).update(keys[i + 1:])
    lines = ["      %s: %d unexpired certificates logged" % (" and ".join(names_dialled(host)), len(certs)) for host, certs in issued.items()]
    lines += ["      RSA-only, %s at %s: %s" % (host, address, " ".join(keys) or "no answer")
              for host, chains in (more or {}).items() for address, keys in chains.items()]
    if parents:
        lines.append("      parents table: %d entries, for %s%s" % (
            len(parents), ", ".join("%s from %s" % item for item in sorted(path_from.items())) or "no app",
            "" if len(used) == len(parents) else ", %d past review_by and not used: review them" % (len(parents) - len(used))))
    failed = False
    for (path, hosts), group in groups_of(versions).items():
        texts, states, counts = [], [], table_counts(group, path_from)
        for host, pins in json.loads(hosts).items():
            pins, misses, through = set(pins), {}, 0
            for cert in issued[host]:
                if cert["issuer_key"] in pins or pins & above.get(cert["issuer_key"], set()):
                    continue
                if counts and pins & table.get(cert["issuer_key"], set()):
                    through += 1
                    continue
                misses.setdefault(cert["issuer_key"], []).append(cert)
            if not misses:
                texts.append("%s ok%s" % (host, " (%d through the parents table)" % through if through else ""))
                states.append("ok")
                continue
            worst = "known"
            for issuer_key, certs in sorted(misses.items()):
                entry = known_for(known, group, path, host, "ct:" + issuer_key)
                if judged(entry, today) == "miss":
                    worst = "miss"
                texts.append("%s: %d logged certificate%s from %s [%s] that no pin covers, newest from %s, %s%s" % (
                    host, len(certs), "" if len(certs) == 1 else "s", certs[0]["issuer"], issuer_key,
                    max(c["not_before"] for c in certs)[:10],
                    "one is served now" if any(c["key"] in served for c in certs) else "none is served yet",
                    about(entry, today)))
            states.append(worst)
        status, bad = verdict_of(states)
        failed |= bad
        lines.append("%s  %s: %s: %s" % (status, names(group), path.rsplit("/", 1)[-1], "; ".join(texts)))
    return failed, lines


def main(argv):
    if argv not in ([], ["--write"]):
        print("usage: cert_pins_released.py [--write]", file=sys.stderr)
        return 2
    try:
        doc = load(LISTS)
        tagged = read_tags(ROOT, doc["in_use"], origin_tags(ROOT) if argv else None, doc.get("built_from", []))
        if argv:
            with open(LISTS, "w", encoding="utf-8", newline="\n") as f:
                f.write(dump(dict(doc, versions=tagged)))
            print("wrote %d versions to %s" % (len(tagged), LISTS))
            return 0
        print("=== the recorded lists against the release tags ===")
        tags_failed, lines, versions = check_tags(doc["versions"], tagged)
        print("\n".join(lines))
        print("\n=== the live chains against every version in use ===")
        hosts = sorted({host for v in versions for found in v["pins"].values() for host in found})
        known = doc.get("known", [])
        chains = ask(hosts)
        live_failed, lines = check_live(versions, chains, known)
        print("\n".join(lines))
        print("\n=== the certificates logged (CT) for the names the apps dial, against every version in use ===")
        ct_failed, lines = check_ct(versions, chains, {host: logged(host) for host in hosts}, known,
                                    more=ask(hosts, RSA_ONLY), parents=doc.get("parents", []),
                                    path_from=doc.get("verified_path_from", {}))
        print("\n".join(lines))
    except Stop as why:
        print("FAIL  %s" % why)
        tags_failed = live_failed = ct_failed = True
    failed = tags_failed or live_failed or ct_failed
    print("\nRELEASED PIN LISTS: %s" % ("FAILED" if failed else
                                         "every version in use accepts the live chains and every logged certificate"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
