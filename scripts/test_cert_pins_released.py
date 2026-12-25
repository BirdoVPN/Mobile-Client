#!/usr/bin/env python3
"""test_cert_pins_released.py - cert_pins_released.py against known-bad input.

No network and no git: every case hands the checker's own functions text or a
measured chain, and says what it must answer. Both client repositories carry
this file byte for byte, like the script.

    python3 scripts/test_cert_pins_released.py

Exit 0 = every case answered as expected, 1 = a case did not.
"""
import base64
import contextlib
import copy
import datetime
import hashlib
import importlib.util
import io
import json
import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("released", os.path.join(HERE, "cert_pins_released.py"))
released = importlib.util.module_from_spec(spec)
spec.loader.exec_module(released)


def key(name):
    """A stand-in public-key hash, one per certificate name. Not the real keys:
    check-cert-pins.sh's sweep fails any file outside the pin files that
    carries a real pin, and these cases do not depend on the values."""
    return base64.b64encode(hashlib.sha256(b"test_cert_pins_released:" + name.encode()).digest()).decode()


LEAF_2026_12_19 = key("leaf served from 2026-12-18")
TLS_ISSUING_ECC_R2 = key("SSL.com TLS Issuing ECC CA R2")
TLS_ECC_ROOT_2022 = key("SSL.com TLS ECC Root CA 2022")
LEAF_2026_12_11 = key("leaf served until 2026-12-17")
SSL_ECC_R2 = key("SSL.com SSL Intermediate CA ECC R2")
SSL_ROOT_ECC = key("SSL.com Root Certification Authority ECC")
GTS_WE1 = key("GTS WE1")
GTS_R4 = key("GTS Root R4")
GTS_WR1 = key("GTS WR1")
GTS_R1 = key("GTS Root R1")
OTHER = key("a CA nothing pins")
LE_YE2 = key("Let's Encrypt YE2")
ROOT_YE = key("ISRG Root YE")
ROOT_X2 = key("ISRG Root X2")

CF = "cloudflare-dns.com"
CF_ADDRESSES = released.DIAL[CF][1]

# The shape of what Cloudflare presented on 2026-12-19 and on 2026-12-11.
CHAIN_NOW = [LEAF_2026_12_19, TLS_ISSUING_ECC_R2, TLS_ECC_ROOT_2022]
CHAIN_BEFORE = [LEAF_2026_12_11, SSL_ECC_R2]

# The cloudflare-dns.com list of the last release before the switch, and the
# list with the new lineage at its head.
LIST_BEFORE = sorted([SSL_ECC_R2, SSL_ROOT_ECC, GTS_WE1, GTS_R4])
LIST_AFTER = sorted([TLS_ISSUING_ECC_R2, TLS_ECC_ROOT_2022] + LIST_BEFORE)


def version(app, number, pins):
    return {"app": app, "version": number, "tag": "v" + number, "commit": "0" * 40, "pins": pins}


def everywhere(keys):
    return {address: list(keys) for address in CF_ADDRESSES}


def live_cf(keys):
    return {CF: everywhere(keys)}


RESULTS = []


def case(name, got_failed, want_failed, text, must=(), must_not=()):
    problems = []
    if got_failed != want_failed:
        problems.append("failed=%r, expected %r" % (got_failed, want_failed))
    problems += ["output lacks %r" % n for n in must if n not in text]
    problems += ["output unexpectedly contains %r" % n for n in must_not if n in text]
    RESULTS.append((name, problems))
    print("%s  %s" % ("ok  " if not problems else "FAIL", name))
    for p in problems:
        print("        " + p)
    if problems:
        print("        --- output ---")
        for line in text.splitlines():
            print("        | " + line)


def live(versions, chains):
    failed, lines = released.check_live(versions, chains)
    return failed, "\n".join(lines)


# ------------------------------------------------------------- the live check
def live_cases():
    doh = "src-tauri/src/vpn/doh.rs"
    before = version("desktop", "1.4.56", {doh: {CF: LIST_BEFORE}})
    after = version("desktop", "1.4.57", {doh: {CF: LIST_AFTER}})

    f, t = live([before], live_cf(CHAIN_BEFORE))
    case("the 2026-12-11 chain against the 1.4.56 list -> ok", f, False, t,
         ["ok    desktop 1.4.56: doh.rs: cloudflare-dns.com ok"], ["FAIL"])

    f, t = live([before], live_cf(CHAIN_NOW))
    case("THE 2026-12-18 SWITCH: today's chain against the 1.4.56 list -> FAIL, every address named",
         f, True, t, ["FAIL  desktop 1.4.56: doh.rs: cloudflare-dns.com NO PIN MATCHES at " + ", ".join(CF_ADDRESSES)])

    f, t = live([before, after], live_cf(CHAIN_NOW))
    case("main's pins are fine, a release in use is not -> FAIL (what checking main alone hid)",
         f, True, t, ["ok    desktop 1.4.57", "FAIL  desktop 1.4.56"])

    f, t = live([after], live_cf(CHAIN_NOW))
    case("today's chain against the list with the new lineage -> ok", f, False, t,
         ["ok    desktop 1.4.57: doh.rs: cloudflare-dns.com ok"], ["FAIL"])

    f, t = live([after], live_cf([LEAF_2026_12_19]))
    case("a chain whose only match would be its leaf, which nobody pins -> FAIL", f, True, t,
         ["NO PIN MATCHES"])

    split = {CF: dict(everywhere(CHAIN_NOW), **{CF_ADDRESSES[0]: CHAIN_BEFORE})}
    f, t = live([before], split)
    case("one address on the old chain, the others on the new -> FAIL naming only the others",
         f, True, t, ["NO PIN MATCHES at " + ", ".join(CF_ADDRESSES[1:])],
         ["NO PIN MATCHES at " + CF_ADDRESSES[0] + ","])

    f, t = live([before], {CF: {address: [] for address in CF_ADDRESSES}})
    case("no address answered -> FAIL 'no answer', never a pass", f, True, t,
         ["FAIL  desktop 1.4.56: doh.rs: cloudflare-dns.com no answer"])

    partial = {CF: dict(everywhere(CHAIN_BEFORE), **{CF_ADDRESSES[0]: []})}
    f, t = live([before], partial)
    case("one address silent, the others accepted -> ok, and the silence is shown", f, False, t,
         ["%s at %s: NO ANSWER" % (CF, CF_ADDRESSES[0]), "ok    desktop 1.4.56"])

    # A file that names several providers lists alternatives the app tries in
    # turn: one accepted provider keeps that version working.
    google = released.DIAL["dns.google"][1]
    three = version("desktop", "1.4.45", {doh: {CF: LIST_BEFORE, "dns.google": [GTS_WE1]}})
    chains = dict(live_cf(CHAIN_NOW), **{"dns.google": {a: ["x", GTS_WE1] for a in google}})
    f, t = live([three], chains)
    case("a provider list with one provider still accepted -> ok, the miss still shown", f, False, t,
         ["ok    desktop 1.4.45", "cloudflare-dns.com NO PIN MATCHES", "dns.google ok"])

    chains = dict(live_cf(CHAIN_NOW), **{"dns.google": {a: [OTHER] for a in google}})
    f, t = live([three], chains)
    case("a provider list with every provider missing -> FAIL", f, True, t, ["FAIL  desktop 1.4.45"])

    api = "src-tauri/src/api/cert_pin.rs"
    twins = [version("desktop", n, {api: {"birdo.app": [GTS_WE1]}}) for n in ("1.4.50", "1.4.51")]
    f, t = live(twins, {"birdo.app": {"api.birdo.app": [OTHER, GTS_WE1, GTS_R4]}})
    case("versions with the same list share one line", f, False, t,
         ["ok    desktop 1.4.50, 1.4.51: cert_pin.rs: birdo.app ok"])

    # The apps call two names under birdo.app; each must be asked and answer for itself.
    api_ok = {"api.birdo.app": [OTHER, GTS_WE1, GTS_R4]}
    f, t = live(twins, {"birdo.app": dict(api_ok, **{"birdo.app": [key("another leaf"), OTHER]})})
    case("birdo.app itself gets a certificate that nothing pins, api.birdo.app does not -> FAIL", f, True, t,
         ["FAIL  desktop 1.4.50, 1.4.51", "birdo.app NO PIN MATCHES at birdo.app"])

    f, t = live(twins, {"birdo.app": dict(api_ok, **{"birdo.app": []})})
    case("birdo.app itself gives no answer, api.birdo.app does -> FAIL", f, True, t,
         ["FAIL  desktop 1.4.50, 1.4.51", "birdo.app no answer for birdo.app"])

    known = [entry(**{"file": api, "host": "birdo.app", "from": "1.4.50", "to": "1.4.51"})]
    f, lines = released.check_live(twins, {"birdo.app": {"api.birdo.app": [OTHER], "birdo.app": []}}, known, DAY)
    case("a known miss at one name does not cover the other name's silence -> FAIL", f, True, "\n".join(lines),
         ["no answer for birdo.app; NO PIN MATCHES at api.birdo.app"], ["KNOWN"])

    f, t = live([version("desktop", "1.4.57", {doh: {CF: LIST_AFTER}})], {CF: dict(everywhere(CHAIN_NOW), **{CF_ADDRESSES[0]: []})})
    case("one silent address of a DNS provider: the others carry the same name -> ok", f, False, t, ["ok    desktop 1.4.57"])

    asked, real = [], released.presented
    released.presented = lambda name, address, offer=(): asked.append((name, address)) or [GTS_WE1]
    try:
        got = released.ask(["birdo.app", CF])
    finally:
        released.presented = real
    want = [("api.birdo.app", "api.birdo.app"), ("birdo.app", "birdo.app")] + [(CF, address) for address in CF_ADDRESSES]
    case("ask(): each name is called by its own name, a DNS provider's address by the provider's",
         sorted(asked) != sorted(want) or sorted(got["birdo.app"]) != ["api.birdo.app", "birdo.app"], False, repr(asked))


# ------------------------------------------------------------- known misses
DOH = "src-tauri/src/vpn/doh.rs"
DAY = released.datetime.date(2026, 12, 22)


def entry(**changes):
    found = {"app": "desktop", "from": "1.4.46", "to": "1.4.56", "file": DOH, "host": CF, "what": "live",
             "since": "2026-12-21", "review_by": "2027-01-22", "why": "installed apps keep their list"}
    found.update(changes)
    return found


def known_cases():
    old = [version("desktop", n, {DOH: {CF: LIST_BEFORE}}) for n in ("1.4.55", "1.4.56")]

    f, t = released.check_live(old, live_cf(CHAIN_NOW), [entry()], DAY)
    t = "\n".join(t)
    case("a live miss a known entry names -> KNOWN, the run stays green", f, False, t,
         ["KNOWN  desktop 1.4.55, 1.4.56: doh.rs: cloudflare-dns.com NO PIN MATCHES", "review by 2027-01-22"], ["FAIL"])

    f, t = released.check_live(old, live_cf(CHAIN_NOW), [entry()], released.datetime.date(2027, 1, 23))
    case("the day after review_by -> FAIL again, and it says why", f, True, "\n".join(t),
         ["FAIL  desktop 1.4.55, 1.4.56", "review_by 2027-01-22 has passed"])

    f, t = released.check_live(old, live_cf(CHAIN_NOW), [entry(to="1.4.55")], DAY)
    case("an entry that does not cover every version of the line -> FAIL", f, True, "\n".join(t), ["FAIL  desktop"])

    f, t = released.check_live(old, live_cf(CHAIN_NOW), [entry(file="src-tauri/src/api/cert_pin.rs")], DAY)
    case("an entry for another file -> FAIL", f, True, "\n".join(t), ["FAIL  desktop"])

    f, t = released.check_live(old, live_cf(CHAIN_NOW), [entry(what="ct:" + TLS_ISSUING_ECC_R2)], DAY)
    case("a CT entry does not silence a live miss -> FAIL", f, True, "\n".join(t), ["FAIL  desktop"])

    f, t = released.check_live(old, {CF: {a: [] for a in CF_ADDRESSES}}, [entry()], DAY)
    case("no answer is never KNOWN -> FAIL", f, True, "\n".join(t), ["FAIL  desktop 1.4.55, 1.4.56: doh.rs: cloudflare-dns.com no answer"])

    for name, bad in (("a missing field", {k: v for k, v in entry().items() if k != "why"}),
                      ("an empty why", entry(why=" ")),
                      ("a 'what' that is neither live nor ct:<key>", entry(what="ct:nonsense")),
                      ("a bad date", entry(review_by="2027-13-01")),
                      ("an unknown host", entry(host="example.com"))):
        try:
            released.check_known(bad)
            stopped = False
        except released.Stop:
            stopped = True
        case("a known entry with %s stops the run" % name, not stopped, False, json.dumps(bad))


# ---------------------------------------------------------- logged in CT
def cert(issuer_key, key_of, not_before="2026-12-16T18:19:12Z", issuer="new CA"):
    return {"id": "1", "issuer": issuer, "issuer_key": issuer_key, "key": key_of, "not_before": not_before,
            "not_after": "2027-07-02T18:19:12Z"}


def ct_cases():
    before = version("desktop", "1.4.56", {DOH: {CF: LIST_BEFORE}})
    after = version("desktop", "1.4.57", {DOH: {CF: LIST_AFTER}})
    logged_new = {CF: [cert(TLS_ISSUING_ECC_R2, LEAF_2026_12_19)]}

    f, t = released.check_ct([before], live_cf(CHAIN_BEFORE), logged_new, [], DAY)
    case("THE 2026-12-16 WARNING: a logged certificate from an issuer the 1.4.56 list lacks, not served yet -> FAIL",
         f, True, "\n".join(t), ["FAIL  desktop 1.4.56: doh.rs: cloudflare-dns.com: 1 logged certificate from new CA",
                                 "none is served yet"])

    f, t = released.check_ct([before], live_cf(CHAIN_NOW), logged_new, [], DAY)
    case("the same certificate once it is served -> FAIL, 'served now'", f, True, "\n".join(t), ["one is served now"])

    f, t = released.check_ct([after], live_cf(CHAIN_BEFORE), logged_new, [], DAY)
    case("the issuer is pinned in the 1.4.57 list -> ok", f, False, "\n".join(t),
         ["ok    desktop 1.4.57: doh.rs: cloudflare-dns.com ok"], ["FAIL"])

    root_only = version("desktop", "1.4.60", {DOH: {CF: [TLS_ECC_ROOT_2022]}})
    f, t = released.check_ct([root_only], live_cf(CHAIN_NOW), logged_new, [], DAY)
    case("an issuer seen live under a pinned root -> ok", f, False, "\n".join(t), ["ok    desktop 1.4.60"], ["FAIL"])

    f, t = released.check_ct([root_only], live_cf(CHAIN_BEFORE), logged_new, [], DAY)
    case("the same issuer, never seen live under the pinned root -> FAIL (the root may not be presented)",
         f, True, "\n".join(t), ["FAIL  desktop 1.4.60"])

    # An edge with a second lineage that it serves only to RSA-only clients (birdo.app, 2026-12-22).
    r1_pinned = version("desktop", "1.4.58", {DOH: {CF: LIST_BEFORE + [GTS_R1]}})
    logged_wr1 = {CF: [cert(GTS_WR1, key("rsa leaf"), issuer="WR1")]}
    rsa_only = {CF: everywhere([key("rsa leaf"), GTS_WR1, GTS_R1])}
    f, t = released.check_ct([r1_pinned], live_cf(CHAIN_BEFORE), logged_wr1, [], DAY, more=rsa_only)
    case("an issuer seen under a pinned root only in the RSA-only look -> ok", f, False, "\n".join(t),
         ["ok    desktop 1.4.58", "RSA-only, cloudflare-dns.com at 1.1.1.1: "], ["FAIL"])

    f, t = released.check_ct([r1_pinned], live_cf(CHAIN_BEFORE), logged_wr1, [], DAY)
    case("the same without the RSA-only look -> FAIL", f, True, "\n".join(t), ["FAIL  desktop 1.4.58"])

    f, t = released.check_ct([before], live_cf(CHAIN_BEFORE), logged_wr1, [], DAY, more=rsa_only)
    case("a list without that root: the RSA-only leaf counts as served -> FAIL, 'served now'", f, True, "\n".join(t),
         ["FAIL  desktop 1.4.56", "WR1", "one is served now"])

    f, t = released.check_live([before], dict(live_cf(CHAIN_BEFORE)), [], DAY)
    g, u = released.check_ct([before], live_cf(CHAIN_BEFORE), {CF: []}, [], DAY,
                             more={CF: everywhere([key("rsa leaf"), OTHER])})
    case("the RSA-only look is never graded: an unpinned RSA-only chain alone -> ok", f or g, False,
         "\n".join(t + u), ["ok    desktop 1.4.56"], ["FAIL"])

    known = [entry(what="ct:" + TLS_ISSUING_ECC_R2)]
    f, t = released.check_ct([before], live_cf(CHAIN_NOW), logged_new, known, DAY)
    case("a CT miss a known entry names -> KNOWN", f, False, "\n".join(t), ["KNOWN  desktop 1.4.56"], ["FAIL"])

    f, t = released.check_ct([before], live_cf(CHAIN_NOW), {CF: logged_new[CF] + [cert(OTHER, key("another leaf"), issuer="other CA")]},
                             known, DAY)
    case("a known CT miss and a NEW issuer beside it -> FAIL for the new one", f, True, "\n".join(t),
         ["FAIL  desktop 1.4.56", "other CA", "KNOWN since"])

    google = released.DIAL["dns.google"][1]
    three = version("desktop", "1.4.45", {DOH: {CF: LIST_BEFORE, "dns.google": [GTS_WE1]}})
    f, t = released.check_ct([three], dict(live_cf(CHAIN_NOW), **{"dns.google": {a: ["x", GTS_WE1] for a in google}}),
                             dict(logged_new, **{"dns.google": [cert(GTS_WE1, key("google leaf"), issuer="WE1")]}), [], DAY)
    case("a provider list with one provider clean in CT -> ok, the other's miss still shown", f, False, "\n".join(t),
         ["ok    desktop 1.4.45", "cloudflare-dns.com: 1 logged certificate", "dns.google ok"])

    f, t = released.check_ct([after], live_cf(CHAIN_NOW), {CF: []}, [], DAY)
    case("nothing logged -> ok (the live check covers what is served)", f, False, "\n".join(t), ["ok    desktop 1.4.57"])

    # logged(): paging, the end date, and answers that cannot be read
    hexed = lambda name: hashlib.sha256(name.encode()).hexdigest()   # noqa: E731
    def item(i, end, issuer_hex=hexed("issuer"), own_hex=hexed("own")):
        return {"id": str(i), "tbs_sha256": hexed("tbs%d" % i), "cert_sha256": hexed("cert%d" % i), "pubkey_sha256": own_hex,
                "issuer": {"name": "C=US, O=Test, CN=Test CA", "pubkey_sha256": issuer_hex, "friendly_name": "Test"},
                "not_before": "2026-12-16T00:00:00Z", "not_after": end}
    pages = {None: [item(1, "2027-01-01T00:00:00Z"), item(2, "2026-12-01T00:00:00Z")], "2": [item(3, "2027-02-01T00:00:00Z")], "3": []}
    asked = []
    def get(url):
        asked.append(url)
        after_id = url.split("&after=")[1] if "&after=" in url else None
        return pages[after_id]
    now = released.datetime.datetime(2026, 12, 22, tzinfo=released.datetime.timezone.utc)
    got = released.logged(CF, get, now)
    case("logged(): every page read until an empty one, expired entries left out, keys as base64",
         [g["id"] for g in got] != ["1", "3"] or len(asked) != 3 or got[0]["issuer_key"] != released.b64(hexed("issuer"))
         or got[0]["issuer"] != "Test CA" or "match_wildcards=true" not in asked[0], False, json.dumps(got) + "\n" + "\n".join(asked))
    both, asked = {"api.birdo.app": [item(7, "2027-01-01T00:00:00Z")],
                   "birdo.app": [item(7, "2027-01-01T00:00:00Z"), item(8, "2027-01-01T00:00:00Z")]}, []
    def get_both(url):
        name = url.split("domain=")[1].split("&")[0]
        asked.append(name)
        return [] if "&after=" in url else both.get(name, [])
    got = released.logged("birdo.app", get_both, now)
    case("logged(): both names under birdo.app are asked; a certificate for both counts once, one for birdo.app alone counts",
         [g["id"] for g in got] != ["7", "8"] or set(asked) != set(both), False, json.dumps(got) + "\n" + "\n".join(asked))

    for name, page, why in (("an entry without its issuer's key", [item(1, "2027-01-01T00:00:00Z", issuer_hex="")],
                             "cannot be read"),
                            ("an answer that is not a list", {"code": "rate_limited"}, "not a list")):
        try:
            released.logged(CF, lambda url, page=page: page, now)
            said = "no Stop"
        except released.Stop as stop:
            said = str(stop)
        case("logged(): %s stops the run, saying so (never a pass)" % name, why not in said, False, said)


# ------------------------------------------------------------ the parents table
def parent(child, child_name, above, above_name, review_by="2027-06-22"):
    return {"key": child, "name": child_name, "parent": above, "parent_name": above_name, "source": "test",
            "review_by": review_by}


# A backup lineage no edge serves: YE2 under Root YE, Root YE cross-signed by X2.
PARENTS_LE = [parent(LE_YE2, "YE2", ROOT_YE, "Root YE"), parent(ROOT_YE, "Root YE", ROOT_X2, "ISRG Root X2")]
# Desktop checks its pins over the verified path, trust anchor included, from 1.4.56 on.
FROM = {"desktop": "1.4.56"}


def parents_cases():
    logged_ye2 = {CF: [cert(LE_YE2, key("backup leaf"), issuer="YE2")]}
    ye_pinned = version("desktop", "1.4.58", {DOH: {CF: LIST_BEFORE + [ROOT_YE]}})
    f, t = released.check_ct([ye_pinned], live_cf(CHAIN_BEFORE), logged_ye2, [], DAY, parents=PARENTS_LE, path_from=FROM)
    case("a logged certificate from a backup issuer under a pinned root, per the parents table -> ok", f, False,
         "\n".join(t), ["ok    desktop 1.4.58: doh.rs: cloudflare-dns.com ok (1 through the parents table)",
                        "parents table: 2 entries, for desktop from 1.4.56"], ["FAIL"])

    f, t = released.check_ct([ye_pinned], live_cf(CHAIN_BEFORE), logged_ye2, [], DAY)
    case("the same without the table -> FAIL (the table is what covers it)", f, True, "\n".join(t),
         ["FAIL  desktop 1.4.58", "YE2", "none is served yet"])

    x2_pinned = version("desktop", "1.4.59", {DOH: {CF: LIST_BEFORE + [ROOT_X2]}})
    f, t = released.check_ct([x2_pinned], live_cf(CHAIN_BEFORE), logged_ye2, [], DAY, parents=PARENTS_LE, path_from=FROM)
    case("two steps up the table (YE2 -> Root YE -> X2), X2 pinned -> ok", f, False, "\n".join(t),
         ["ok    desktop 1.4.59", "(1 through the parents table)"], ["FAIL"])

    before = version("desktop", "1.4.56", {DOH: {CF: LIST_BEFORE}})
    f, t = released.check_ct([before], live_cf(CHAIN_BEFORE), logged_ye2, [], DAY, parents=PARENTS_LE, path_from=FROM)
    case("a list that pins nothing of that lineage -> FAIL, the table or not", f, True, "\n".join(t),
         ["FAIL  desktop 1.4.56", "YE2", "none is served yet"], ["through the parents table"])

    older = version("desktop", "1.4.55", {DOH: {CF: LIST_BEFORE + [ROOT_YE]}})
    f, t = released.check_ct([older, ye_pinned], live_cf(CHAIN_BEFORE), logged_ye2, [], DAY, parents=PARENTS_LE, path_from=FROM)
    case("one list for 1.4.55 (presented chain) and 1.4.58 (verified path): the table does not count -> FAIL", f, True,
         "\n".join(t), ["FAIL  desktop 1.4.55, 1.4.58", "YE2"], ["through the parents table"])

    android = version("android", "1.4.42", {DOH: {CF: LIST_BEFORE + [ROOT_YE]}})
    f, t = released.check_ct([android], live_cf(CHAIN_BEFORE), logged_ye2, [], DAY, parents=PARENTS_LE, path_from=FROM)
    case("an app verified_path_from does not name gets nothing from the table -> FAIL", f, True, "\n".join(t),
         ["FAIL  android 1.4.42", "YE2"], ["through the parents table"])

    stale = [parent(LE_YE2, "YE2", ROOT_YE, "Root YE", review_by="2026-12-21"), PARENTS_LE[1]]
    f, t = released.check_ct([ye_pinned], live_cf(CHAIN_BEFORE), logged_ye2, [], DAY, parents=stale, path_from=FROM)
    case("a parents entry past its review_by is not used -> FAIL, and the run says so", f, True, "\n".join(t),
         ["FAIL  desktop 1.4.58",
          "parents table: 2 entries, for desktop from 1.4.56, 1 past review_by and not used: review them"],
         ["through the parents table"])

    ye2_only = version("desktop", "1.4.61", {DOH: {CF: LIST_BEFORE + [LE_YE2]}})
    f, t = released.check_ct([ye2_only], live_cf(CHAIN_BEFORE), {CF: [cert(ROOT_YE, key("leaf under Root YE"), issuer="Root YE")]},
                             [], DAY, parents=PARENTS_LE, path_from=FROM)
    case("a pin on a CHILD does not cover what its parent issues -> FAIL", f, True, "\n".join(t),
         ["FAIL  desktop 1.4.61", "Root YE"], ["through the parents table"])

    try:
        for entry in PARENTS_LE:
            released.check_parent(entry)
        good = True
    except Exception:  # noqa: BLE001 - the case reports it
        good = False
    case("a whole parents entry passes", not good, False, json.dumps(PARENTS_LE))
    whole = parent(LE_YE2, "YE2", ROOT_YE, "Root YE")
    for name, bad, why in (("no source", {k: v for k, v in whole.items() if k != "source"}, "needs exactly"),
                           ("an empty name", dict(whole, name=" "), "needs exactly"),
                           ("an extra field", dict(whole, why="x"), "needs exactly"),
                           ("a key that is not a key", dict(whole, key="not-a-key"), "two different keys"),
                           ("the same key twice", dict(whole, parent=LE_YE2), "two different keys"),
                           ("a bad review_by", dict(whole, review_by="soon"), "bad review_by")):
        try:
            released.check_parent(bad)
            said = "no Stop"
        except released.Stop as stop:
            said = str(stop)
        except Exception as other:  # noqa: BLE001 - anything but Stop is wrong: the run must say why
            said = "not a Stop: %r" % other
        case("a parents entry with %s stops the run, saying so" % name, why not in said, False, said)


# ------------------------------------------------- main(), the whole daily run
def main_cases():
    """main() with its network and git parts replaced: what it grades and what it only reads."""
    v = version("desktop", "1.4.57", {DOH: {CF: LIST_AFTER}})
    doc = {"_comment": "test", "in_use": {"desktop": {"from": "1.4.57", "why": "test"}}, "known": [], "parents": [],
           "versions": [v]}
    unpinned = everywhere([key("rsa leaf"), OTHER])
    for name, default, rsa_only, want in (
            ("main(): RSA-only chains are never graded (default chains pinned, RSA-only ones not) -> exit 0",
             everywhere(CHAIN_NOW), unpinned, 0),
            ("main(): the default chains ARE graded (unpinned) -> exit 1", unpinned, everywhere(CHAIN_NOW), 1)):
        saved = {n: getattr(released, n) for n in ("LISTS", "read_tags", "ask", "logged")}
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "released-cert-pins.json")
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(released.dump(doc))
            try:
                released.LISTS = path
                released.read_tags = lambda root, in_use, origin=None, built_from=(): [copy.deepcopy(v)]
                released.ask = lambda hosts, offer=(), d=default, r=rsa_only: {h: (r if offer else d) for h in hosts}
                released.logged = lambda host, get=None, now=None: []
                with contextlib.redirect_stdout(out):
                    code = released.main([])
            finally:
                for n, value in saved.items():
                    setattr(released, n, value)
        case(name, code != want, False, out.getvalue(), ["RSA-only, cloudflare-dns.com at "])


# ------------------------------------------------------- recorded against tags
def tag_cases():
    a = version("desktop", "1.4.55", {"f": {CF: LIST_BEFORE}})
    b = version("desktop", "1.4.56", {"f": {CF: LIST_BEFORE}})

    failed, lines, versions = released.check_tags([a, b], [a, b])
    case("recorded lists equal the tags -> ok", failed, False, "\n".join(lines),
         ["ok    2 recorded versions carry the lists of their tags"], ["FAIL", "note"])

    edited = copy.deepcopy(b)
    edited["pins"]["f"][CF] = LIST_AFTER
    failed, lines, versions = released.check_tags([a, edited], [a, b])
    case("a recorded list that differs from its tag -> FAIL (a hand-edit, or a moved tag)",
         failed, True, "\n".join(lines),
         ["FAIL  desktop 1.4.56: what third_party/released-cert-pins.json records is not what tag v1.4.56 carries"])

    failed, lines, versions = released.check_tags([a, b], [a])
    case("a recorded version whose tag is not in the checkout -> FAIL, saying that the tag is missing",
         failed, True, "\n".join(lines),
         ["FAIL  desktop 1.4.56: third_party/released-cert-pins.json records it, but this checkout has no tag v1.4.56"],
         ["is not what tag"])

    new = version("desktop", "1.4.57", {"f": {CF: LIST_AFTER}})
    failed, lines, versions = released.check_tags([a, b], [a, b, new])
    case("a release tag not recorded yet -> checked anyway, with a note to record it",
         failed or [v["version"] for v in versions] != ["1.4.55", "1.4.56", "1.4.57"], False,
         "\n".join(lines), ["note  desktop 1.4.57 is not recorded yet", "--write"])


BUILT = "9" * 40


def built(**changes):
    return dict({"app": "desktop", "version": "1.4.53", "commit": BUILT, "why": "test"}, **changes)


def write_cases():
    """--write records the tags origin has, not those only this clone has.
    git() is a stand-in: 1.4.51 is a tag of this clone only."""
    commit = {"v1.4.45": "a" * 40, "v1.4.50": "b" * 40, "v1.4.51": "c" * 40, "v1.4.53": "d" * 40}
    tag_object = {tag: sha[::-1].replace(sha[0], "e") for tag, sha in commit.items()}
    on_origin = ["v1.4.45", "v1.4.50", "v1.4.53"]

    def stand_in(moved=()):
        def git(repo, *args):
            if args == ("tag", "--list"):
                return "".join(tag + "\n" for tag in commit)
            if args == ("ls-remote", "--tags", "origin"):
                lines = ["%s\trefs/tags/v1.4.45\n" % commit["v1.4.45"]]  # a tag without its own object: one line
                for tag in on_origin[1:]:
                    lines += ["%s\trefs/tags/%s\n" % (tag_object[tag], tag),
                              "%s\trefs/tags/%s^{}\n" % ("f" * 40 if tag in moved else commit[tag], tag)]
                return "".join(lines)
            if args[0] == "rev-parse":
                named = args[1].replace("^{commit}", "")
                return commit.get(named, named) + "\n"
            if args[0] == "show":
                if args[1].startswith(BUILT):  # the commit a version was built from carries one pin less
                    return (RUST_DOH if args[1].endswith("doh.rs") else RUST_API).replace(TLS_ECC_ROOT_2022, OTHER)
                return RUST_DOH if args[1].endswith("doh.rs") else RUST_API
            raise AssertionError("git %s" % " ".join(args))
        return git

    def run(argv, moved=(), built_from=()):
        doc = {"_comment": "test", "in_use": {"desktop": {"from": "1.4.50", "why": "test"}}, "built_from": list(built_from),
               "known": [], "versions": []}
        saved, out = {n: getattr(released, n) for n in ("LISTS", "git", "ask", "logged")}, io.StringIO()
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "released-cert-pins.json")
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(released.dump(doc))
            before = open(path, encoding="utf-8").read()
            try:
                released.LISTS, released.git = path, stand_in(moved)
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                    code = released.main(argv)
            finally:
                for n, value in saved.items():
                    setattr(released, n, value)
            after = open(path, encoding="utf-8").read()
        return code, out.getvalue(), json.loads(after), after == before

    code, said, written, _ = run(["--write"])
    got = [(v["version"], v["commit"][0]) for v in written["versions"]]
    case("--write records every tag origin has from `from` on, with its commit, and no tag that only this clone has",
         code != 0 or got != [("1.4.50", "b"), ("1.4.53", "d")], False, "%s\nwritten: %s" % (said, got), ["wrote 2 versions"])

    code, said, _, same = run(["--write"], moved=("v1.4.53",))
    case("--write stops, and leaves the file alone, when a tag names another commit on origin",
         code != 1 or not same, False, said, ["tag v1.4.53 names another commit in this checkout than on origin"])

    code, said, written, _ = run(["--write"], built_from=[built()])
    got = {v["version"]: (v["commit"], sorted(p for name in v["pins"]["src-tauri/src/vpn/doh.rs"] for p in written["lists"][name]["pins"]))
           for v in written["versions"]}
    case("built_from: that version is read from the commit it names, the others from their tags, and the entry stays in the file",
         code != 0 or got != {"1.4.50": ("b" * 40, sorted([TLS_ISSUING_ECC_R2, TLS_ECC_ROOT_2022])),
                              "1.4.53": (BUILT, sorted([TLS_ISSUING_ECC_R2, OTHER]))}
         or written.get("built_from") != [built()], False, "%s\nwritten: %s" % (said, got), ["wrote 2 versions"])

    code, said, _, same = run(["--write"], moved=("v1.4.53",), built_from=[built()])
    case("built_from does not hide a tag that names another commit on origin",
         code != 1 or not same, False, said, ["tag v1.4.53 names another commit in this checkout than on origin"])

    code, said, _, same = run(["--write"], built_from=[built(version="1.4.54")])
    case("built_from with a version that has no release tag stops the run, naming it",
         code != 1 or not same, False, said, ["`built_from` names desktop 1.4.54, and no release tag in use has that version"])


# ------------------------------------------------------------ reading the files
RUST_DOH = '''
const DOH_PROVIDERS: &[DoHProvider] = &[
    DoHProvider {
        host: "cloudflare-dns.com",
        pins: &[
            // "%s" retired, a comment only
            "%s",
            "%s", // the root
        ],
    },
];
''' % (OTHER, TLS_ISSUING_ECC_R2, TLS_ECC_ROOT_2022)

KOTLIN_DOH = '''
            val pinner = CertificatePinner.Builder()
                .add("cloudflare-dns.com", "sha256/%s")
                // .add("cloudflare-dns.com", "sha256/%s")
                .add("cloudflare-dns.com", "sha256/%s")
                .build()
''' % (TLS_ISSUING_ECC_R2, OTHER, TLS_ECC_ROOT_2022)

ANDROID_XML = '''<network-security-config>
  <domain-config>
    <domain includeSubdomains="true">birdo.app</domain>
    <pin-set>
      <pin digest="SHA-256">%s</pin>
      <!-- <pin digest="SHA-256">%s</pin> -->
    </pin-set>
  </domain-config>
</network-security-config>
''' % (GTS_WE1, OTHER)

RUST_API = '''
const PINNED_SPKI_SHA256: &[&str] = &[
    "%s",
    // "%s",
    "%s",
];
''' % (GTS_WE1, OTHER, GTS_R4)


def reader_cases():
    def got(name, found, want):
        case(name, found != want, False, "read: %s\nwant: %s" % (json.dumps(found), json.dumps(want)))

    got("doh.rs: pins read, a commented-out hash is not", released.rust_doh(RUST_DOH),
        {CF: [TLS_ISSUING_ECC_R2, TLS_ECC_ROOT_2022]})
    got("DohResolver.kt: pins read, a commented-out .add is not", released.kotlin_doh(KOTLIN_DOH),
        {CF: [TLS_ISSUING_ECC_R2, TLS_ECC_ROOT_2022]})
    got("network_security_config.xml: pins read, an XML comment is not", released.android_xml(ANDROID_XML),
        {"birdo.app": [GTS_WE1]})
    reader = released.APPS["desktop"][1]["src-tauri/src/api/cert_pin.rs"]
    got("cert_pin.rs: pins read, a commented-out hash is not", reader(RUST_API), {"birdo.app": [GTS_WE1, GTS_R4]})
    got("a file in a form the reader does not know reads as nothing (read_tag then stops)",
        released.rust_doh("const DOH_PROVIDERS: Vec<DoHProvider> = vec![];"), {})


# ------------------------------------------------------- the names the app calls
# The files that hold them; each client repository has its own.
NAMES = {
    "src-tauri/src/api/client.rs": r'^const \w+_BASE_URL: &str = "https://([^"/]+)"',
    "app/build.gradle.kts": r'^ *buildConfigField\("String", "\w+_BASE_URL", "\\"https://([^"/\\]+)',
    "iosApp/iosApp/Services/APIClient.swift": r'^ *\w*[bB]aseURL: URL = URL\(string: "https://([^"/]+)"\)',
}


def name_cases():
    want, read = sorted(released.names_dialled("birdo.app")), {}
    for path, pattern in NAMES.items():
        if os.path.exists(os.path.join(released.ROOT, path)):
            with open(os.path.join(released.ROOT, path), encoding="utf-8") as f:
                read[path] = sorted(set(re.findall(pattern, f.read(), re.M)))
    case("every name the app's code calls is checked, and no other", not read or any(found != want for found in read.values()),
         False, "checked: %s\nin the code: %s" % (want, json.dumps(read)))

    with open(os.path.join(HERE, "check-cert-pins.sh"), encoding="utf-8") as f:
        found = re.findall(r'^ *birdo\.app\) +echo "([^"]+)" ;;', f.read(), re.M)
    case("check-cert-pins.sh dials the same names", [sorted(line.split()) for line in found] != [want], False, repr(found))


# -------------------------------------------------------------- the file itself
def file_cases():
    doc = {
        "_comment": "test",
        "in_use": {"desktop": {"from": "1.4.55", "why": "test"}},
        "built_from": [built(version="1.4.57")],
        "known": [entry()],
        "parents": PARENTS_LE,
        "verified_path_from": FROM,
        "versions": [
            version("desktop", "1.4.55", {"f": {CF: LIST_BEFORE}}),
            version("desktop", "1.4.56", {"f": {CF: LIST_BEFORE}}),
            version("desktop", "1.4.57", {"f": {CF: LIST_AFTER}}),
        ],
    }
    text = released.dump(doc)
    with tempfile.TemporaryDirectory() as d:
        path = os.path.join(d, "released-cert-pins.json")
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        back = released.load(path)
    stored = json.loads(text)
    case("dump then load gives the versions, built_from, the known entries, the parents and verified_path_from back, each list once",
         back["versions"] != doc["versions"] or back.get("known") != doc["known"] or back.get("parents") != doc["parents"]
         or back.get("verified_path_from") != doc["verified_path_from"] or back.get("built_from") != doc["built_from"]
         or sorted(stored["lists"]) != [CF + " #1", CF + " #2"], False, text)

    for name, bad, why in (("a bad parents entry", dict(doc, parents=[dict(PARENTS_LE[0], parent=PARENTS_LE[0]["key"])]),
                            "two different keys"),
                           ("a bad verified_path_from", dict(doc, verified_path_from={"desktop": "soon"}), "verified_path_from"),
                           ("an unknown app in verified_path_from", dict(doc, verified_path_from={"web": "1.0.0"}),
                            "verified_path_from"),
                           ("a built_from entry without a reason", dict(doc, built_from=[built(why=" ")]), "needs exactly"),
                           ("a short commit id in built_from", dict(doc, built_from=[built(commit="9" * 8)]), "no full commit id"),
                           ("one version twice in built_from", dict(doc, built_from=[built(), built(commit="8" * 40)]),
                            "names one version twice")):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "released-cert-pins.json")
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(released.dump(bad))
            try:
                released.load(path)
                said = "no Stop"
            except released.Stop as stop:
                said = str(stop)
        case("a file with %s stops the run when it is loaded, saying so" % name, why not in said, False, said)

    for path in (released.LISTS,):
        try:
            committed = released.load(path)
            ok = bool(committed["versions"]) and all(v["pins"] for v in committed["versions"])
            text = "%d versions" % len(committed["versions"])
        except Exception as why:  # noqa: BLE001 - the case reports it
            ok, text = False, repr(why)
        case("the committed released-cert-pins.json loads, every version with its lists", not ok, False, text)
        # Google replaces WE1 by WE6 (since December 2026) and WR1 by WR6 (from January 2027), and the log shows a certificate
        # before any server does. It must not turn the run red: neither for a recorded version, nor for a next one with
        # the pins of this tree. The two keys come from `parents`: a real pin in this file would fail the sweep.
        if not ok:
            continue
        with open(os.path.join(os.path.dirname(path), "cert-pins.json"), encoding="utf-8") as f:
            now = sorted(pin["hash"] for pin in json.load(f)["hosts"]["birdo.app"]["pins"])
        dialled = [dict(v, pins={file: hosts for file, hosts in v["pins"].items() if "birdo.app" in hosts})
                   for v in committed["versions"]]
        newest = {v["app"]: v for v in dialled}
        dialled += [dict(v, version="99.0.0", pins={file: {"birdo.app": now} for file in v["pins"]}) for v in newest.values()]
        keys = {entry["name"]: entry["key"] for entry in committed.get("parents", [])}
        for name in ("WE6", "WR6"):
            new = {"id": "1", "issuer": name, "issuer_key": keys.get("Google Trust Services " + name, key(name)),
                   "key": key("a new leaf"), "not_before": "2026-12-26T00:00:00Z", "not_after": "2027-03-26T00:00:00Z"}
            failed, lines = released.check_ct(dialled, {}, {"birdo.app": [new]}, committed.get("known", []),
                                              datetime.date(2026, 12, 28), parents=committed.get("parents", []),
                                              path_from=committed.get("verified_path_from", {}))
            case("the committed file: a logged birdo.app certificate from Google's %s is no surprise for any version" % name,
                 failed, False, "\n".join(lines))

    said = io.StringIO()
    with contextlib.redirect_stderr(said):
        code = released.main(["--bogus"])
    case("usage: an unknown argument -> exit 2, and the usage line", code != 2, False, said.getvalue(),
         ["usage: cert_pins_released.py [--write]"])


def main():
    print("== the live chains against the recorded lists ==")
    live_cases()
    print("\n== known misses ==")
    known_cases()
    print("\n== certificates logged in CT ==")
    ct_cases()
    print("\n== the parents table ==")
    parents_cases()
    print("\n== main(), the whole daily run ==")
    main_cases()
    print("\n== the recorded lists against the tags ==")
    tag_cases()
    print("\n== --write ==")
    write_cases()
    print("\n== reading the pin files ==")
    reader_cases()
    print("\n== the names the app calls ==")
    name_cases()
    print("\n== the file ==")
    file_cases()
    failed = [name for name, problems in RESULTS if problems]
    print("\ntest_cert_pins_released: %d passed, %d failed" % (len(RESULTS) - len(failed), len(failed)))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
