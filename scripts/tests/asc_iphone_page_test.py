#!/usr/bin/env python3
"""Self-test for scripts/asc_iphone_page.py, run by Android CI's "CI gate self-tests".

That script reads the iPhone app's App Store page, in a workflow whose log everybody can read. So the cases hold
what it must say and, more of them, what it must not do: write anything, ask about anything else, take one thing
for another, stay silent about what it could not read, and print a word of the page. A made-up App Store Connect
stands in for Apple's; no token is signed and nothing leaves the process. It answers as unhelpfully as it may: it
ignores every filter, tells more than it was asked for, and gives every list one entry at a time.

Usage: asc_iphone_page_test.py
"""
import base64
import contextlib
import hashlib
import io
import json
import os
import re
import sys
import tempfile
import unittest
from unittest import mock
from urllib.parse import parse_qsl, urlsplit

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
import asc_iphone_page as m  # noqa: E402
import asc_store_page  # noqa: E402

# Everything that Apple's side knows and the log must not show carries this word.
HIDDEN = "HIDDEN"
# Not a key: the script only checks that the decoded value names one. Built at run time, so no encoded literal sits
# in the file for a secret scanner to flag.
ENV = {
    "APPSTORE_API_KEY_BASE64": base64.b64encode(b"stub PRIVATE KEY for tests").decode(),
    "APPSTORE_API_KEY_ID": HIDDEN + "-key-id",
    "APPSTORE_API_ISSUER_ID": HIDDEN + "-issuer",
}
TEXTS = {name: "%s %s\n\nof ours" % (HIDDEN, name) for name in ("whatsNew", "promotionalText", "description", "keywords", "name", "subtitle")}
NOTE = HIDDEN + " note of ours"
OLD_NOTE = HIDDEN + " note. We keep no request\nlogs."
SHOTS = {"iphone-6.9": ["01-connect.png", "02-locations.png"], "ipad-13": ["01-connect.png"]}
PHONE, PAD = "GROUP_PHONE", "GROUP_PAD"


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


PAGE = {
    "version": "1.4.42", "build": "10443", "language": "en-GB",
    "texts": [{"field": name, "sha256": sha(text + "\n")} for name, text in TEXTS.items()], "reviewNote": sha(NOTE + "\n"),
    "pictures": {screen: [{"file": f, "bytes": 1000 + i, "sha256": sha(screen + f)} for i, f in enumerate(files)] for screen, files in SHOTS.items()},
}


def item(kind, id, attributes, **links):
    links = {name: {"data": [{"type": t, "id": i} for i in ids] if isinstance(ids, list) else {"type": t, "id": ids}}
             for name, (t, ids) in links.items()}
    return {"type": kind, "id": id, "attributes": attributes, "relationships": links}


class FakeApple:
    """The iPhone's version 1.4.42 as wanted, not handed in, beside 1.4.40 on sale and a Mac version."""

    def __init__(self):
        def version(platform, text, state, kind="MANUAL"):
            return {"platform": platform, "versionString": text, "appVersionState": state, "releaseType": kind, "earliestReleaseDate": None,
                    "copyright": HIDDEN}
        self.bundle = "app.birdo.vpn"
        self.versions = {"v-42": version("IOS", "1.4.42", "PREPARE_FOR_SUBMISSION"), "v-mac": version("MAC_OS", "1.4.42", "REJECTED"),
                         "v-40": version("IOS", "1.4.40", "READY_FOR_DISTRIBUTION"), "v-9": version("IOS", "1.4.9", "REPLACED_WITH_NEW_VERSION")}
        self.texts = {"v-42": [{"locale": "en-GB", "supportUrl": HIDDEN, **{n: TEXTS[n] for n in ("whatsNew", "promotionalText", "description", "keywords")}}],
                      "v-40": [{"locale": "en-GB", "supportUrl": HIDDEN, "whatsNew": HIDDEN, "promotionalText": None, "description": HIDDEN, "keywords": HIDDEN}]}
        contact = {"contactFirstName": HIDDEN, "contactLastName": HIDDEN, "contactPhone": HIDDEN, "contactEmail": "admin@birdo.app",
                   "demoAccountRequired": True, "demoAccountName": HIDDEN, "demoAccountPassword": HIDDEN}
        self.details = {"v-42": {**contact, "notes": NOTE}, "v-40": {**contact, "notes": OLD_NOTE}}
        self.version_build, self.phased = {"v-42": "10443", "v-40": "10401"}, {"v-42": "INACTIVE", "v-40": "COMPLETE"}
        self.infos = {"n-live": "READY_FOR_DISTRIBUTION", "n-next": "PREPARE_FOR_SUBMISSION"}
        self.names = {"n-live": [{"locale": "en-GB", "name": HIDDEN, "subtitle": HIDDEN}],
                      "n-next": [{"locale": "en-GB", "name": TEXTS["name"], "subtitle": TEXTS["subtitle"], "privacyPolicyUrl": "https://birdo.app/privacy"}]}
        self.builds = [["IOS", "1.4.42", "10443", {"processingState": "VALID", "expired": False, "usesNonExemptEncryption": False}],
                       ["MAC_OS", "1.4.42", "10443", {"processingState": "FAILED", "expired": True, "usesNonExemptEncryption": True}],
                       ["IOS", "1.4.42", "10442", {"processingState": "INVALID", "expired": True, "usesNonExemptEncryption": None}]]
        self.pictures = [["APP_SCREENSHOT", group, {"referenceName": HIDDEN, "fileName": p["file"], "fileSize": p["bytes"]}]
                         for screen, group in (("iphone-6.9", PHONE), ("ipad-13", PAD)) for p in PAGE["pictures"][screen]]
        self.groups = [("IPHONE_APP_STORE", "IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", PHONE), ("IPHONE_MESSAGES", "IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", "X"),
                       ("IPHONE_APP_STORE", "IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", "ONLY_FOR_FILMS"), ("IPAD_APP_STORE", "IPAD_13_DISPLAY", PAD)]
        self.old_list = {"APP_IPHONE_67": [1000, 1001], "APP_IPAD_PRO_3GEN_129": [1000], "APP_IPHONE_55": []}  # their sizes
        self.old_videos = {"IPHONE_67": []}
        self.submissions = [["IOS", "COMPLETE", ["v-40"]]]
        self.countries = {code: [True, ["AVAILABLE"]] for code in m.SOLD_IN}
        self.countries.update({code: [False, ["CANNOT_SELL"]] for code in ("FRA", "JPN", "BRA")})
        self.subscriptions = {"app.birdo.vpn.%s.%s" % (plan, time): [{"name": HIDDEN + " " + plan.title(), "description": "%s on %d devices" % (HIDDEN, n)}]
                              for plan, n in (("operative", 3), ("sovereign", 5)) for time in ("monthly", "yearly")}
        self.beside = {}  # (product, what): how many
        self.fail, self.cut, self.requests = {}, "", []

    def __call__(self, method, url, headers, body):
        address = urlsplit(url)
        assert (address.scheme, address.netloc) == ("https", "api.appstoreconnect.apple.com") and headers == {"Authorization": "Bearer %s-token" % HIDDEN}
        self.requests.append((method, url, body))
        _, api, path = address.path.split("/", 2)
        assert (api == "v2") == path.startswith("appAvailabilities/"), "only that address is one of v2"
        for part, answer in self.fail.items():
            if part in path:
                if isinstance(answer, Exception):
                    raise answer
                return answer
        answer = self.answer(path.split("/"), dict(parse_qsl(address.query)))
        return (200, json.dumps(answer).encode()) if answer else (404, b'{"errors": [{"code": "NOT_FOUND"}]}')

    def listing(self, params, rows, included=()):
        at = int(params.get("cursor", "0"))
        answer = {"data": rows[at:at + 1], "links": {}, "meta": {"paging": {"total": len(rows), "limit": 1}}, "included": list(included)[at:at + 1]}
        if answer["included"] and isinstance(answer["included"][0], list):
            answer["included"] = answer["included"][0]
        if at + 1 < len(rows) and not (rows[0]["type"] == self.cut):
            answer["links"]["next"] = "https://api.example/%s?limit=1&cursor=%d" % (HIDDEN, at + 1)
        return answer

    def answer(self, parts, params):
        last, id = parts[-1], parts[1] if len(parts) > 1 else None

        def rows(some, kind=last):
            return self.listing(params, [item(kind, i, a) for i, a in some])
        if len(parts) == 2:
            return {"data": item("apps", id, {"bundleId": self.bundle, "name": HIDDEN})}
        if last == "appStoreVersions":
            return rows(self.versions.items())
        if last == "appStoreVersionLocalizations":
            return rows([("t-%d%s" % (i, id), t) for i, t in enumerate(self.texts[id])])
        if last == "build":
            return {"data": item("builds", "b", {"version": self.version_build[id]}) if self.version_build[id] else None}
        if last == "appStoreVersionPhasedRelease":
            return {"data": item(last + "s", "p", {"phasedReleaseState": self.phased[id]})} if self.phased[id] else None
        if last == "appStoreReviewDetail":
            return {"data": item(last + "s", "d", self.details[id])} if self.details[id] else None
        if last == "appInfos":
            return rows([(i, {"state": s}) for i, s in self.infos.items()])
        if last == "appInfoLocalizations":
            return rows([("l-%d" % i, t) for i, t in enumerate(self.names[id])])
        if last == "appAssetLibraryRefData":
            return {"data": [item(last, "1", {
                "placementProfileGroups": [{"platform": p, "displayClassId": d, "placementProfileGroupId": g} for p, d, g in self.groups],
                "placementTypes": [{"placementTypeId": "APP_PREVIEW", "specMappings": [{"placementGroupId": "ONLY_FOR_FILMS"}]},
                                   {"placementTypeId": "APP_SCREENSHOT", "specMappings": [{"placementGroupId": g} for g in (PHONE, PAD, "X")]}]})]}
        if last == "placements":
            assert id == "t-0v-42" or "v-42" not in self.versions, "these are the pictures of another version"
            return self.listing(params, [item("appAssetLibraryPlacements", "p-%d" % i, {"placementType": t, "placementGroup": g}, image=("appAssetLibraryImages", "i-%d" % i))
                                         for i, (t, g, _) in enumerate(self.pictures)],
                                [item("appAssetLibraryImages", "i-%d" % i, a) for i, (_, _, a) in enumerate(self.pictures)])
        if last in ("appScreenshotSets", "appPreviewSets"):
            kind, parts, sets = {"appScreenshotSets": ("screenshotDisplayType", "appScreenshots", self.old_list),
                                 "appPreviewSets": ("previewType", "appPreviews", self.old_videos)}[last]
            return self.listing(params, [item(last, "s-" + t, {kind: t}, **{parts: (parts, ["%s-%d" % (t, i) for i in range(len(n))])}) for t, n in sets.items()],
                                [[item(parts, "%s-%d" % (t, i), {"fileSize": size, "fileName": HIDDEN}) for i, size in enumerate(n)] for t, n in sets.items()])
        if last == "builds":
            return self.listing(params, [item(last, "b-%d" % i, {"version": n, **a}, preReleaseVersion=("preReleaseVersions", "r-%d" % i))
                                         for i, (_, _, n, a) in enumerate(self.builds)],
                                [item("preReleaseVersions", "r-%d" % i, {"platform": p, "version": v}) for i, (p, v, _, _) in enumerate(self.builds)])
        if last == "reviewSubmissions":
            return rows([("s-%d" % i, {"platform": p, "state": s}) for i, (p, s, _) in enumerate(self.submissions)])
        if last == "items":
            return self.listing(params, [item("reviewSubmissionItems", "x", {}, **({"appStoreVersion": ("appStoreVersions", v)} if v else {}))
                                         for v in self.submissions[int(id[2:])][2]])
        if last == "appAvailabilityV2":
            return {"data": item("appAvailabilities", "a-1", {})}
        if last == "territoryAvailabilities":
            return self.listing(params, [item(last, "c-" + c, {"available": on, "contentStatuses": s}, territory=("territories", c))
                                         for c, (on, s) in self.countries.items()])
        if last == "subscriptionGroups":
            return rows([("g-1", {"referenceName": HIDDEN})])
        if last == "subscriptions":
            return rows([("q-" + p, {"productId": p, "name": HIDDEN, "state": "APPROVED"}) for p in self.subscriptions])
        if last == "subscriptionLocalizations":
            return rows([("z-%d" % i, t) for i, t in enumerate(self.subscriptions[id[2:]])])
        there = self.beside.get((id[2:], last), 0)
        if last == "promotedPurchase":
            return {"data": item("promotedPurchases", "o", {})} if there else {"data": None}
        assert last in ("offerCodes", "winBackOffers", "images"), last
        return rows([("w-%d" % i, {"name": HIDDEN}) for i in range(there)])


class Case(unittest.TestCase):
    def setUp(self):
        self.apple, self.env = FakeApple(), dict(ENV)
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.file = os.path.join(folder.name, "page.json")
        self.write(PAGE)

    def write(self, page):
        with open(self.file, "w", encoding="utf-8", newline="\n") as f:
            f.write(page if isinstance(page, str) else json.dumps(page))

    def run_it(self, mode="plan", version="1.4.42", build="10443", send=None):
        out = io.StringIO()
        with mock.patch.object(m, "send", send or self.apple), mock.patch.object(m, "WANTED", self.file), \
                mock.patch.object(asc_store_page, "make_token", lambda *a: HIDDEN + "-token"), \
                mock.patch.dict(os.environ, self.env, clear=True), contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = m.main(["--mode", mode, "--version", version, "--build", build])
        out = out.getvalue()
        self.assertNotIn(HIDDEN, out)
        self.assertNotIn("@", out)
        self.assertFalse([r for r in self.apple.requests if (r[0], r[2]) != ("GET", None)], "it wrote something")
        self.assertFalse([r for r in self.apple.requests if "password" in r[1].lower()], "it asked for the password")
        return code, out

    def lines(self, out):
        """{the point: the word for it}"""
        return {what.split(":")[0]: found for found, what in re.findall(r"^  (\S.*?) {2,}(\S.*)$", out, re.M)}

    def held_up(self, out):
        """{the step: what holds it up}, both without details."""
        found = dict(re.findall(r"^What holds up (.+?) now: (.*)$", out, re.M))
        self.assertEqual(set(found), {"a filling", "a hand-in", "a release"})
        return {step: [] if text == "nothing that was read here" else text.split("; ") for step, text in found.items()}

    def to_fill_in(self, out):
        return re.search(r"^To fill in: (.*)$", out, re.M)[1].split(", ")


class WhatPlanSays(Case):
    def test_a_page_as_wanted(self):
        code, out = self.run_it()
        self.assertEqual(code, 0, out)
        self.assertEqual(self.lines(out), {
            "version 1.4.42": "PREPARE_FOR_SUBMISSION", "one language": "SAME",
            **{name: "SAME" for name in TEXTS}, "support link": "THERE", "copyright line": "THERE", "privacy link": "SAME", "languages of the name": "SAME",
            "pictures iphone-6.9": "SAME", "pictures ipad-13": "SAME", "older list, APP_IPHONE_67": "SAME", "older list, APP_IPAD_PRO_3GEN_129": "SAME",
            "pictures for other screens": "NONE", "preview videos and other media": "NONE",
            "build of the version": "SAME", "release by hand": "SAME", "release over 7 days": "SAME", "build 10443": "THERE",
            "its answer about encryption": "SAME", "note": "SAME", "note of 1.4.40, on sale": "THERE", '"request logs" in it': "THERE", "contact e-mail": "SAME",
            "contact name and phone": "THERE", "sign-in required": "YES", "sign-in name": "THERE", "open submission": "NONE",
            "countries": "SAME", "wanted, but switched off": "NONE", "switched on, but not wanted": "NONE",
            "switched on, but not on sale by Apple's own state": "NONE", "switched off, but still on sale by Apple's own state": "NONE",
            "off sale in FRA": "YES", "off sale in JPN": "YES", **{product: "SAME" for product in self.apple.subscriptions}})
        self.assertEqual(self.to_fill_in(out), ["nothing"])
        self.assertEqual(self.held_up(out), {"a filling": [], "a hand-in": [], "a release": ["version 1.4.42: PREPARE_FOR_SUBMISSION"]})
        self.assertIn("switched on in 34, wanted are 34", out)
        self.assertIn("\npassword: not asked.", out)
        self.assertTrue(out.endswith("plan: everything else was read, nothing was changed.\n"))
        self.assertIn("sha256 %s\n" % sha(json.dumps(PAGE)), out)

    def test_a_version_that_is_not_there_yet(self):
        del self.apple.versions["v-42"]
        self.apple.pictures, self.apple.old_list = [["APP_SCREENSHOT", PHONE, {"fileName": HIDDEN, "fileSize": 1}]], {}
        code, out = self.run_it()
        self.assertEqual(code, 0, out)
        self.assertIn("  MISSING            version 1.4.42: what follows is 1.4.40, READY_FOR_DISTRIBUTION, the newest there is", out)
        self.assertEqual(self.to_fill_in(out), [
            "version 1.4.42", "whatsNew", "promotionalText", "description", "keywords", "pictures iphone-6.9", "pictures ipad-13", "build of the version",
            "release by hand", "release over 7 days", "note"])
        lines = self.lines(out)
        self.assertEqual((lines["whatsNew"], lines["promotionalText"], lines["build of the version"], lines["release over 7 days"]),
                         ("DIFFERENT", "MISSING", "MISSING", "MISSING"))
        self.assertIn('  THERE              note of 1.4.40, on sale\n  THERE              "request logs" in it\n', out)
        held_up = self.held_up(out)
        self.assertEqual(held_up["a filling"], [])
        self.assertIn("version 1.4.42: MISSING", held_up["a hand-in"])
        self.assertIn("version 1.4.42: MISSING", held_up["a release"])

    def check(self, change, what, found, filling, hand_in, release, fill_in=False):
        """One change of the page: the word for it, which of the steps it holds up, and whether it is to be filled in."""
        self.apple = FakeApple()
        change(self.apple)
        code, out = self.run_it()
        with self.subTest(what=what, found=found):
            self.assertEqual(code, 0, out)
            self.assertEqual(self.lines(out).get(what), found, out)
            held_up = {step: "%s: %s" % (what, found) in reasons for step, reasons in self.held_up(out).items()}
            self.assertEqual(held_up, {"a filling": filling, "a hand-in": hand_in, "a release": release}, out)
            self.assertEqual(what in self.to_fill_in(out), fill_in)
        return out

    def test_each_text(self):
        for name in ("whatsNew", "promotionalText", "description", "keywords"):
            self.check(lambda a: a.texts["v-42"][0].update({name: TEXTS[name] + "."}), name, "DIFFERENT", False, True, True, True)
            self.check(lambda a: a.texts["v-42"][0].update({name: None}), name, "MISSING", False, True, True, True)
        # The end of a text and its line ends may come back changed.
        self.check(lambda a: a.texts["v-42"][0].update(whatsNew=TEXTS["whatsNew"].replace("\n", "\r\n") + "\n\n"), "whatsNew", "SAME", False, False, False)
        self.check(lambda a: a.texts["v-42"][0].update(supportUrl=""), "support link", "MISSING", False, True, True)
        self.check(lambda a: a.versions["v-42"].update(copyright=None), "copyright line", "MISSING", False, True, True)

    def test_the_name_is_only_compared(self):
        for name in ("name", "subtitle"):
            self.check(lambda a: a.names["n-next"][0].update({name: "Another"}), name, "DIFFERENT", True, True, True)
        self.check(lambda a: a.names["n-next"][0].update(locale="fr-FR"), "name", "MISSING", True, True, True)
        self.check(lambda a: a.names["n-next"][0].update(privacyPolicyUrl=None), "privacy link", "MISSING", False, True, True)
        self.check(lambda a: a.names["n-next"][0].update(privacyPolicyUrl="https://birdo.app/terms"), "privacy link", "DIFFERENT", False, True, True)
        out = self.check(lambda a: a.names["n-next"].insert(0, {"locale": "de-DE", "name": HIDDEN}), "languages of the name", "DIFFERENT", False, False, False)
        self.assertIn("languages of the name: de-DE, en-GB\n", out)
        self.assertEqual(self.lines(out)["name"], "SAME")

    def test_the_language(self):
        out = self.check(lambda a: a.texts["v-42"].append({"locale": "fr-FR"}), "one language", "SECOND LANGUAGE", True, True, True)
        self.assertIn("there: en-GB, fr-FR", out)
        self.assertEqual((self.lines(out)["texts"], self.lines(out)["pictures"]), ("NOT COMPARED", "NOT COMPARED"))
        self.check(lambda a: a.texts["v-42"].clear(), "one language", "MISSING", True, True, True)
        self.check(lambda a: a.texts["v-42"][0].update(locale="en-US"), "one language", "DIFFERENT", True, True, True)

    def test_the_state_of_the_version(self):
        for state, *held_up in (("PREPARE_FOR_SUBMISSION", False, False, True), ("DEVELOPER_REJECTED", False, False, True),
                                ("READY_FOR_REVIEW", True, False, True), ("WAITING_FOR_REVIEW", True, True, True), ("IN_REVIEW", True, True, True),
                                ("PENDING_DEVELOPER_RELEASE", True, True, False), ("PENDING_APPLE_RELEASE", True, True, True),
                                ("READY_FOR_DISTRIBUTION", True, True, True), ("REJECTED", True, True, True), ("METADATA_REJECTED", True, True, True),
                                ("INVALID_BINARY", True, True, True), ("a state of " + HIDDEN, True, True, True)):
            self.check(lambda a: a.versions["v-42"].update(appVersionState=state), "version 1.4.42", state if HIDDEN not in state else "UNKNOWN", *held_up)

    def test_another_version_in_progress(self):
        def change(a):
            del a.versions["v-42"]
            a.versions["v-41"] = {**a.versions["v-40"], "versionString": "1.4.41", "appVersionState": "PENDING_DEVELOPER_RELEASE"}
            a.texts["v-41"], a.details["v-41"] = a.texts["v-40"], a.details["v-40"]
        out = self.check(change, "another iPhone version", "PENDING_DEVELOPER_RELEASE", True, True, False)
        self.assertIn("another iPhone version: 1.4.41\n", out)

    def test_the_pictures(self):
        phone, pad = "pictures iphone-6.9", "pictures ipad-13"
        self.check(lambda a: a.pictures.pop(), pad, "MISSING", False, True, True, True)
        self.check(lambda a: a.pictures.pop(0), phone, "DIFFERENT", False, True, True, True)
        self.check(lambda a: a.pictures.append(a.pictures[0]), phone, "DIFFERENT", False, True, True, True)
        self.check(lambda a: a.pictures.reverse(), phone, "DIFFERENT", False, True, True, True)
        self.check(lambda a: a.pictures[0][2].update(fileSize=999), phone, "DIFFERENT", False, True, True, True)
        self.check(lambda a: a.pictures[0][2].update(fileName="IMG.PNG"), phone, "DIFFERENT", False, True, True, True)
        in_library = "1.4.42 " + PAGE["pictures"]["iphone-6.9"][0]["sha256"][:20]
        self.check(lambda a: a.pictures[0][2].update(fileName="IMG.PNG", referenceName=in_library), phone, "SAME", False, False, False)

    def test_pictures_for_other_screens(self):
        other = "pictures for other screens"
        out = self.check(lambda a: a.pictures.extend([["APP_SCREENSHOT", "GROUP_OLD_PHONE", {}]] * 3), other, "THERE, NOT WANTED", False, True, True)
        self.assertIn(other + ": APP_SCREENSHOT GROUP_OLD_PHONE 3\n", out)
        self.check(lambda a: a.pictures.append(["IMESSAGE_APP_SCREENSHOT", PHONE, {}]), other, "THERE, NOT WANTED", False, True, True)
        out = self.check(lambda a: a.old_list.update(APP_IPHONE_55=[7, 8], APP_IPHONE_65=[9]), other, "THERE, NOT WANTED", False, True, True)
        self.assertIn(other + ": older list APP_IPHONE_55 2, older list APP_IPHONE_65 1\n", out)

    def test_a_preview_video(self):
        media = "preview videos and other media"
        out = self.check(lambda a: a.pictures.append(["APP_PREVIEW", PHONE, {}]), media, "THERE, NOT WANTED", True, True, True)
        self.assertIn(media + ": APP_PREVIEW GROUP_PHONE 1\n", out)
        self.assertEqual(self.lines(out)["pictures iphone-6.9"], "SAME")
        self.check(lambda a: a.pictures.append(["PRODUCT_PAGE_HEADER_ASSET", PHONE, {}]), media, "THERE, NOT WANTED", True, True, True)
        out = self.check(lambda a: a.old_videos.update(IPHONE_67=[7]), media, "THERE, NOT WANTED", True, True, True)
        self.assertIn(media + ": older list IPHONE_67 1\n", out)

    def test_apples_older_list_of_pictures(self):
        older = "older list, APP_IPHONE_67"
        out = self.check(lambda a: a.old_list.update(APP_IPHONE_67=[1000, 5, 6]), older, "DIFFERENT", False, True, True)
        self.assertIn(older + ": 3 there, 2 wanted, and not those of the library\n", out)
        self.check(lambda a: a.old_list.update(APP_IPHONE_67=[1001, 1000]), older, "DIFFERENT", False, True, True)

        def both(a):  # old pictures in both lists
            a.old_list["APP_IPHONE_67"] = [1000, 5]
            a.pictures[1][2]["fileSize"] = 5
        self.assertIn(older + ": 2 there, 2 wanted\n", self.check(both, older, "DIFFERENT", False, True, True))
        out = self.check(lambda a: a.old_list.clear(), older, "NONE", False, False, False)
        self.assertIn(older + ": 0 there, 2 wanted\n", out)
        self.check(lambda a: a.fail.update(appScreenshotSets=(410, b""), appPreviewSets=(404, b"")), older, "NONE", False, False, False)

    def test_how_it_is_released(self):
        self.check(lambda a: a.version_build.update({"v-42": None}), "build of the version", "MISSING", False, True, True, True)
        out = self.check(lambda a: a.version_build.update({"v-42": "10442"}), "build of the version", "DIFFERENT", False, True, True, True)
        self.assertIn("build of the version: 10442\n", out)
        self.check(lambda a: a.versions["v-42"].update(releaseType="AFTER_APPROVAL"), "release by hand", "DIFFERENT", False, True, True, True)
        self.check(lambda a: a.versions["v-42"].update(earliestReleaseDate="2027-01-01"), "release by hand", "DIFFERENT", False, True, True, True)
        self.check(lambda a: a.phased.update({"v-42": None}), "release over 7 days", "MISSING", False, True, True, True)
        self.check(lambda a: a.phased.update({"v-42": "ACTIVE"}), "release over 7 days", "DIFFERENT", False, True, True, True)

    def test_the_build(self):
        build, answer = "build 10443", "its answer about encryption"
        self.check(lambda a: a.builds.pop(0), build, "MISSING", True, True, True)  # the Mac's and another number stay
        self.check(lambda a: a.builds[0].__setitem__(1, "1.4.41"), build, "MISSING", True, True, True)
        self.check(lambda a: a.builds[0][3].update(processingState="PROCESSING"), build, "PROCESSING", True, True, True)
        self.check(lambda a: a.builds[0][3].update(expired=True), build, "EXPIRED", True, True, True)
        self.check(lambda a: a.builds[0][3].update(usesNonExemptEncryption=None), answer, "OPEN", True, True, True)
        self.check(lambda a: a.builds[0][3].update(usesNonExemptEncryption=True), answer, "DIFFERENT", True, True, True)

    def test_what_app_review_gets(self):
        def detail(**change):
            return lambda a: a.details["v-42"].update(change)
        self.check(detail(notes=HIDDEN), "note", "DIFFERENT", False, True, False, True)
        self.check(detail(notes=" "), "note", "MISSING", False, True, False, True)
        self.check(lambda a: a.details.update({"v-42": None}), "note", "MISSING", False, True, False, True)
        self.check(detail(contactEmail="someone@" + HIDDEN), "contact e-mail", "DIFFERENT", False, True, False, True)
        self.check(detail(contactEmail=None), "contact e-mail", "MISSING", False, True, False, True)
        for name in ("contactFirstName", "contactLastName", "contactPhone"):
            self.check(detail(**{name: ""}), "contact name and phone", "MISSING", False, True, False)
        self.check(detail(demoAccountName=" "), "sign-in name", "MISSING", False, True, False)
        self.check(detail(demoAccountRequired=False), "sign-in required", "NO", False, True, False)
        self.check(detail(demoAccountRequired=None), "sign-in required", "NO", False, True, False)

    def test_the_note_of_the_version_on_sale(self):
        older, words = "note of 1.4.40, on sale", '"request logs" in it'

        def notes(ours, before):
            return lambda a: (a.details["v-42"].update(notes=ours), a.details["v-40"].update(notes=before))
        # Ours holds the words, too, so it is always the one of the version on sale that counts.
        for ours in (None, HIDDEN, OLD_NOTE):
            self.check(notes(ours, HIDDEN), words, "MISSING", True, False, False)
            self.check(notes(ours, OLD_NOTE), words, "THERE", False, False, False)
            self.check(notes(ours, None), older, "MISSING", True, False, False)
            self.check(notes(ours, NOTE), older, "OURS ALREADY", True, False, False)
        self.assertIn(older + ": the note above is the same\n", self.check(notes(OLD_NOTE, OLD_NOTE), older, "THERE", False, False, False))
        self.assertIn(older + ": the note above is another\n", self.check(notes(HIDDEN, OLD_NOTE), older, "THERE", False, False, False))
        self.check(notes(NOTE, HIDDEN), words, "MISSING", False, False, False)  # ours is filled in already
        self.check(lambda a: (a.versions.pop("v-40"), a.details["v-42"].update(notes=None)), "note of the version on sale", "MISSING", True, False, False)

    def test_open_submissions(self):
        def opened(*some):
            return lambda a: a.submissions.extend(some)
        for state, inside, waits in (("READY_FOR_REVIEW", [], False), ("READY_FOR_REVIEW", ["v-42"], False), ("READY_FOR_REVIEW", ["v-40"], True),
                                     ("READY_FOR_REVIEW", ["v-42", None], True), ("READY_FOR_REVIEW", [None], True), ("WAITING_FOR_REVIEW", ["v-42"], True),
                                     ("UNRESOLVED_ISSUES", ["v-42"], True)):
            out = self.check(opened(["IOS", state, inside]), "open submission", state, False, waits, False)
            self.assertIn("IOS, holding " + ("nothing" if not inside else "this version alone" if inside == ["v-42"] else "something else"), out)
        # Apple takes each platform by itself. The Mac app's is named and holds up nothing, not even beside our draft.
        for state in ("READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "UNRESOLVED_ISSUES"):
            out = self.check(opened(["MAC_OS", state, ["v-mac"]]), "open submission", state, False, False, False)
            self.assertIn("open submission: MAC_OS, holding something else\n", out)
        self.check(opened(["IOS", "READY_FOR_REVIEW", ["v-42"]], ["MAC_OS", "READY_FOR_REVIEW", ["v-mac"]]), "open submission", "READY_FOR_REVIEW", False, False, False)
        self.check(opened(["IOS", "IN_REVIEW", ["v-42"]], ["MAC_OS", "IN_REVIEW", ["v-mac"]]), "open submission", "IN_REVIEW", False, True, False)
        self.check(opened([HIDDEN, "IN_REVIEW", ["v-42"]]), "open submission", "IN_REVIEW", False, True, False)
        self.check(opened(["IOS", "READY_FOR_REVIEW", []], ["IOS", "READY_FOR_REVIEW", ["v-42"]]), "open submission", "READY_FOR_REVIEW", False, True, False)

    def test_the_countries(self):
        for code in ("FRA", "JPN"):
            self.check(lambda a: a.countries.update({code: [True, ["AVAILABLE"]]}), "off sale in " + code, "NO", False, True, True)
            self.check(lambda a: a.countries.update({code: [None, []]}), "off sale in " + code, "NO", False, True, True)
            out = self.check(lambda a: a.countries.update({code: [False, ["PROCESSING_TO_NOT_AVAILABLE"]]}), "off sale in " + code, "NOT YET", False, True, True)
            self.assertIn("switched off, but still on sale by Apple's own state: %s\n" % code, out)
            self.check(lambda a: a.countries.pop(code), "off sale in " + code, "YES", False, False, False)

        def change(a):
            a.countries.update(LTU=[False, ["CANNOT_SELL"]], USA=[True, ["TRADER_STATUS_NOT_PROVIDED"]], BRA=[True, ["AVAILABLE"]])
            del a.countries["KOR"]
        out = self.check(change, "countries", "DIFFERENT", False, False, False)
        for line in ("switched on in 33, wanted are 34", "wanted, but switched off: KOR LTU\n", "switched on, but not wanted: BRA\n",
                     "switched on, but not on sale by Apple's own state: USA\n"):
            self.assertIn(line, out)
        self.assertNotIn("TRADER", out)

    def test_the_subscriptions(self):
        product = "app.birdo.vpn.operative.yearly"
        self.check(lambda a: a.subscriptions[product][0].update(description="5 devices"), product, "DIFFERENT", False, False, False)
        self.check(lambda a: a.subscriptions[product][0].update(description="3 devices or 5 devices"), product, "DIFFERENT", False, False, False)
        self.check(lambda a: a.subscriptions[product][0].update(name="Sovereign"), product, "DIFFERENT", False, False, False)
        self.check(lambda a: a.subscriptions[product].clear(), product, "DIFFERENT", False, False, False)
        self.check(lambda a: a.subscriptions.update({"app.birdo.vpn.other": [{"name": "x", "description": "3 devices"}]}), "app.birdo.vpn.other", "DIFFERENT",
                   False, False, False)
        self.check(lambda a: a.subscriptions.clear(), "subscriptions", "MISSING", False, False, False)
        out = self.check(lambda a: a.beside.update({(product, w): 1 for w in ("offerCodes", "winBackOffers", "images", "promotedPurchase")}), product, "SAME",
                         False, False, False)
        self.assertIn("beside it: offer codes, win-back offers, App Store image, promoted\n", out)
        self.assertEqual(out.count("beside it: nothing\n"), 3)


class WhatItRefuses(Case):
    def test_it_never_writes(self):
        apple = m.Apple(lambda: "token")
        for kind, id in (("appStoreVersions", "v-42"), ("appStoreVersionLocalizations", "t"), ("reviewSubmissions", "s"), ("subscriptions", "q"), ("builds", "b")):
            apple.part({"type": kind, "id": id})
        with mock.patch.object(m, "send", self.apple):
            for method, path in (
                    ("POST", "appStoreVersions"), ("PATCH", "appStoreVersions/v-42"), ("DELETE", "appStoreVersions/v-42"),
                    ("PATCH", "appStoreVersions/v-42/relationships/build"), ("PATCH", "appStoreVersionLocalizations/t"),
                    ("POST", "reviewSubmissions"), ("POST", "reviewSubmissionItems"), ("PATCH", "reviewSubmissions/s"), ("POST", "appStoreVersionSubmissions"),
                    ("POST", "appStoreVersionReleaseRequests"), ("POST", "appStoreVersionPhasedReleases"), ("PATCH", "appStoreVersionPhasedReleases/p"),
                    ("PATCH", "appStoreReviewDetails/d"), ("POST", "appAssetLibraryImages"), ("POST", "appAssetLibraryPlacements"),
                    ("DELETE", "appAssetLibraryPlacements/p"), ("DELETE", "appScreenshots/x"), ("PATCH", "territoryAvailabilities/c"),
                    ("POST", "v2/appAvailabilities"), ("POST", "appPriceSchedules"), ("POST", "subscriptionPrices"), ("PATCH", "subscriptions/q"),
                    ("POST", "inAppPurchases"), ("PATCH", "ageRatingDeclarations/a"), ("POST", "appEncryptionDeclarations"), ("PATCH", "builds/b"),
                    ("PATCH", "appInfoLocalizations/l"), ("PATCH", "apps/" + m.APP_ID), ("DELETE", "apps/" + m.APP_ID), ("POST", "userInvitations"),
                    ("DELETE", "users/u"), ("POST", "customerReviewResponses"), ("PUT", "apps/" + m.APP_ID), ("HEAD", "apps/" + m.APP_ID)):
                with self.subTest(method=method, path=path), self.assertRaises(m.Refused):
                    apple.call(method, path, None, {"data": {}} if method in ("POST", "PATCH", "PUT") else None)
            for method in ("POST", "PATCH", "DELETE"):  # not even where it may read, and not without data
                with self.subTest(method=method), self.assertRaises(m.Refused):
                    apple.call(method, "apps/%s/appStoreVersions" % m.APP_ID)
            with self.assertRaises(m.Refused):
                apple.call("GET", "apps/" + m.APP_ID, None, {"data": {}})
        self.assertEqual(self.apple.requests, [])

    def test_it_reads_nothing_else(self):
        apple = m.Apple(lambda: "token")
        with mock.patch.object(m, "send", self.apple):
            for path, added in (("users", None), ("apps", None), ("apps/1", None), ("apps/1/appStoreVersions", None), ("appStoreVersions/v-42/build", None),
                                ("apps/%s/appPriceSchedule" % m.APP_ID, None), ("apps/%s/customerReviews" % m.APP_ID, None),
                                ("appInfos/n/ageRatingDeclaration", None), ("apps/" + m.APP_ID, {"include": "prices"}),
                                ("builds", {"filter[app]": "1"}), ("builds", {"fields[builds]": "version"}), ("apps/%s/../../users" % m.APP_ID, None)):
                with self.subTest(path=path), self.assertRaises(m.Refused):
                    apple.call("GET", path, added)
        self.assertEqual(self.apple.requests, [])
        for id in ("v/../x", "v?x=1", "v x", "", "v\n"):
            with self.subTest(id=id), self.assertRaises(m.Stop):
                apple.part({"type": "appStoreVersions", "id": id})

    def test_what_was_named_has_to_be_what_is_wanted(self):
        for version, build in (("1.4.42", "10442"), ("1.4.41", "10443"), ("1.4.42", ""), ("1.4.42\n", "10443"), ("1.4", "10443"), ("$(x)", "10443"), ("1.4.42", "010443")):
            for mode in ("plan", "checksum"):
                with self.subTest(version=version, build=build, mode=mode):
                    code, out = self.run_it(mode, version, build)
                    self.assertEqual(code, 1)
                    self.assertTrue(out.startswith("::error::") and out.endswith("Nothing was changed\n"), out)
        self.assertEqual(self.apple.requests, [])

    def test_the_password_is_never_asked_for(self):
        self.assertNotIn("password", json.dumps(m.READS).lower())
        apple = m.Apple(lambda: "token")
        apple.part({"type": "appStoreVersions", "id": "v-42"})
        with mock.patch.object(m, "send", self.apple), self.assertRaises(m.Refused):
            apple.call("GET", "appStoreVersions/v-42/appStoreReviewDetail", {"fields[appStoreReviewDetails]": "demoAccountPassword"})
        self.assertEqual(self.apple.requests, [])
        # And should somebody add it to the table one day: the request does not leave.
        shape = "appStoreVersions/ID/appStoreReviewDetail"
        with mock.patch.dict(m.READS, {shape: {"fields[appStoreReviewDetails]": "notes,demoAccountPassword"}}):
            code, out = self.run_it()
        self.assertEqual(code, 1)
        self.assertIn("For App Review: refused, nothing was sent: the password is never asked for\n", out)
        self.assertFalse([url for _, url, _ in self.apple.requests if "appStoreReviewDetail" in url])

    def test_there_is_no_other_mode(self):
        for mode in ("password", "fill", "send", "release", "pause", "go-on", "apply", ""):
            with self.subTest(mode=mode), self.assertRaises(SystemExit):
                self.run_it(mode)
        self.assertEqual(self.apple.requests, [])

    def test_page_json_has_to_be_whole(self):
        def without(name):
            return {k: v for k, v in PAGE.items() if k != name}
        shots, texts = PAGE["pictures"], PAGE["texts"]
        for page in ("", "[]", "{", {}, *(without(name) for name in PAGE), {**PAGE, "more": 1}, {**PAGE, "texts": texts + [{"field": "more", "sha256": sha("x")}]},
                     {**PAGE, "texts": texts[1:]}, {**PAGE, "texts": texts + texts[:1]}, {**PAGE, "texts": [{**texts[0], "sha256": sha("x")[:63]}] + texts[1:]},
                     {**PAGE, "texts": [{**texts[0], "text": HIDDEN}] + texts[1:]}, {**PAGE, "pictures": {**shots, "ipad-13": [{**shots["ipad-13"][0], "more": 1}]}},
                     {**PAGE, "reviewNote": HIDDEN}, {**PAGE, "pictures": {"ipad-13": shots["ipad-13"]}}, {**PAGE, "pictures": {**shots, "ipad-13": []}},
                     {**PAGE, "pictures": {**shots, "ipad-13": [{**shots["ipad-13"][0], "bytes": "7"}]}},
                     {**PAGE, "pictures": {**shots, "ipad-13": [{**shots["ipad-13"][0], "file": "../" + HIDDEN}]}},
                     {**PAGE, "pictures": {**shots, "ipad-13": [{**shots["ipad-13"][0], "sha256": "x"}]}}):
            self.write(page)
            code, out = self.run_it()
            with self.subTest(page=str(page)[:80]):
                self.assertEqual((code, out), (1, "::error::page.json is not whole, or not in its form. Nothing was changed\n"))
        self.assertEqual(self.apple.requests, [])

    def test_the_key(self):
        for name in ENV:
            self.env = {**ENV, name: ""}
            code, out = self.run_it()
            self.assertEqual(code, 1)
            self.assertIn("not set: " + name, out)
        self.env = {**ENV, "APPSTORE_API_KEY_BASE64": base64.b64encode(HIDDEN.encode()).decode()}
        self.assertEqual(self.run_it()[0], 1)
        self.assertEqual(self.apple.requests, [])
        self.env = {}
        self.assertEqual(self.run_it("checksum")[0], 0)

    def test_another_app(self):
        self.apple.bundle = "app.birdo.vpn." + HIDDEN
        code, out = self.run_it()
        self.assertEqual((code, len(self.apple.requests)), (1, 1))
        self.assertIn("::error::this is not our app. Nothing was changed", out)

    def test_no_iphone_version_or_two_of_one_number(self):
        self.apple.versions["v-x"] = dict(self.apple.versions["v-42"])
        self.assertIn("Apple lists 4 iPhone versions, and 2 of them are 1.4.42", self.run_it()[1])
        self.apple.versions = {"v-mac": self.apple.versions["v-mac"]}
        code, out = self.run_it()
        self.assertEqual(code, 1)
        self.assertIn("Apple lists 0 iPhone versions", out)


class WhatCouldNotBeRead(Case):
    PARTS = {"placements": "Pictures", "appInfos": "Name", "appStoreReviewDetail": "For App Review", "build": "How it is released", "builds": "Build",
             "reviewSubmissions": "Submissions to App Review", "territoryAvailabilities": "Countries", "subscriptionGroups": "Subscriptions"}

    def test_one_part_does_not_hide_the_others(self):
        for path, title in self.PARTS.items():
            self.apple = FakeApple()
            self.apple.fail = {"/" + path if path == "build" else path: (500, json.dumps({"errors": [{
                "code": "UNEXPECTED_ERROR", "title": HIDDEN, "detail": HIDDEN, "source": {"pointer": HIDDEN}, "meta": {"associatedErrors": {HIDDEN: HIDDEN}}}]}).encode())}
            code, out = self.run_it()
            with self.subTest(path=path):
                self.assertEqual(code, 1)
                self.assertRegex(out, r"(?m)^  COULD NOT BE READ  %s: App Store Connect answered HTTP 500 UNEXPECTED_ERROR for " % title)
                self.assertGreater(len(self.lines(out)), 25, out)
                for step, reasons in self.held_up(out).items():
                    self.assertIn(title + ": COULD NOT BE READ", reasons, step)
                self.assertTrue(re.search(r"^::error::could not be read: .*\b%s\b.*\. Nothing was changed\n\Z" % title, out, re.M), out)
                self.assertNotIn("everything else was read", out)

    def test_what_apple_says_in_an_error(self):
        for status, code, said in (
                (403, "FORBIDDEN.REQUIRED_AGREEMENTS_MISSING_OR_EXPIRED", "Only the account's owner can accept one"),
                (403, "FORBIDDEN_ERROR", "it is not given more rights for it"), (401, "NOT_AUTHORIZED", "HTTP 401 NOT_AUTHORIZED for %s. The key was not accepted"),
                (409, "STATE_ERROR." + HIDDEN, "HTTP 409 UNKNOWN_CODE for"), (400, HIDDEN, "HTTP 400 UNKNOWN_CODE for"), (302, "", "HTTP 302 for")):
            for path in ("apps/" + m.APP_ID, "builds"):  # what ends the run, and what does not
                self.apple = FakeApple()
                self.apple.fail = {path: (status, json.dumps({"errors": [{"code": code, "detail": HIDDEN}]}).encode())}
                result, out = self.run_it()
                with self.subTest(status=status, path=path):
                    self.assertEqual(result, 1)
                    self.assertIn(said.replace("%s", path.split("/")[-1]), out)
        self.apple = FakeApple()
        self.apple.fail = {"builds": (400, json.dumps({"errors": [{"code": "PARAMETER_ERROR.INVALID", "source": {"parameter": p}} for p in ("filter[app]", HIDDEN)]}).encode())}
        self.assertIn("HTTP 400 PARAMETER_ERROR.INVALID PARAMETER_ERROR.INVALID filter[app] UNKNOWN_CODE for builds", self.run_it()[1])

    def test_answers_that_make_no_sense(self):
        for path in ("apps/" + m.APP_ID, "builds"):
            for answer in ((200, HIDDEN.encode()), (200, b"[]"), (500, HIDDEN.encode()), (500, b'{"errors": 7}'), OSError(HIDDEN)):
                self.apple = FakeApple()
                self.apple.fail = {path: answer}
                with self.subTest(path=path, answer=answer):
                    self.assertEqual(self.run_it()[0], 1)
        self.assertRegex(self.run_it()[1], r"Build: OSError in line \d+ of asc_iphone_page_test\.py")

    def test_no_answer_is_ever_repeated(self):
        """Whatever Apple says, at any address, none of its words but the known ones reach the log: run_it looks for them."""
        odd = [json.dumps(answer).encode() for answer in (
            {"errors": [{"code": HIDDEN, "title": HIDDEN, "detail": HIDDEN, "source": {"parameter": HIDDEN, "pointer": HIDDEN}, "meta": {HIDDEN: HIDDEN}}]},
            {"errors": HIDDEN}, {"data": HIDDEN}, {"data": {"type": HIDDEN, "id": HIDDEN, "attributes": HIDDEN}},
            {"data": [{"type": HIDDEN, "id": HIDDEN + "/", "attributes": {HIDDEN: HIDDEN}}], "links": {"next": HIDDEN}})] + [HIDDEN.encode(), b"\xff" + HIDDEN.encode()]
        places = {shape.replace("ID", ".+") for shape in m.READS}
        for place in places:
            for status in (200, 403):
                for body in odd:
                    self.apple = FakeApple()
                    self.apple.submissions.append(["IOS", "READY_FOR_REVIEW", []])
                    answer, seen = self.apple.__call__, []

                    def send(method, url, headers, data, place=place, status=status, body=body, answer=answer, seen=seen):
                        if re.fullmatch("/v[12]/" + place, urlsplit(url).path):
                            seen.append(url)
                            return status, body
                        return answer(method, url, headers, data)
                    with self.subTest(place=place, status=status, body=body):
                        code, out = self.run_it(send=send)
                        self.assertTrue(seen, "nothing asked for this")
                        # Of a promoted purchase it only counts that there is one.
                        self.assertEqual(code, 0 if (status, body) == (200, odd[3]) and place.endswith("/promotedPurchase") else 1, out)

    def test_half_a_list(self):
        for kind, title in (("appStoreVersions", None), ("territoryAvailabilities", "Countries"), ("reviewSubmissions", "Submissions to App Review")):
            self.apple = FakeApple()
            self.apple.cut = kind
            self.apple.submissions.append(["IOS", "WAITING_FOR_REVIEW", []])
            code, out = self.run_it()
            with self.subTest(kind=kind):
                self.assertEqual(code, 1)
                self.assertIn("Apple's list %s is not whole" % kind, out)
                self.assertTrue(title is None or title + ": COULD NOT BE READ" in out)

    def test_tables_that_are_not_as_expected(self):
        def unknown_country(a):
            a.countries[HIDDEN] = [True, []]
        for change, said in ((unknown_country, "not of one entry for each code"), (lambda a: a.countries.clear(), "Apple's list of countries is empty"),
                             (lambda a: a.fail.update(appAvailabilityV2=(404, b"")), "Apple names no countries"), (lambda a: a.groups.pop(0), "names 0 groups for iphone-6.9"),
                             (lambda a: a.groups.append(("IPAD_APP_STORE", "IPAD_13_DISPLAY", "X")), "names 2 groups for ipad-13")):
            self.apple = FakeApple()
            change(self.apple)
            code, out = self.run_it()
            with self.subTest(said=said):
                self.assertEqual(code, 1)
                self.assertIn(said, out)


class TheRepository(unittest.TestCase):
    ROOT = os.path.join(HERE, "..", "..")

    def read(self, *path):
        with open(os.path.join(self.ROOT, *path), encoding="utf-8") as f:
            return f.read()

    def test_page_json(self):
        page = json.loads(self.read("store-assets", "iphone-app-store", "page.json"))
        m.Wanted(m.WANTED, page["version"], page["build"])
        self.assertEqual({screen: len(some) for screen, some in page["pictures"].items()}, {"iphone-6.9": 3, "ipad-13": 2})
        self.assertEqual((len(m.SOLD_IN), m.NOT_SOLD_IN), (34, ("FRA", "JPN")))
        self.assertFalse(m.SOLD_IN & set(m.NOT_SOLD_IN))

    def test_the_workflow(self):
        text = self.read(".github", "workflows", "asc-iphone-page.yml")
        code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
        self.assertEqual(re.findall(r"options: (.*)", code), ["[plan]"])
        self.assertEqual(re.findall(r"^on:\n((?:  .*\n)+?)    inputs:", code, re.M), ["  workflow_dispatch:\n"])
        self.assertIn("if: github.ref == 'refs/heads/main' && github.run_attempt == 1\n", code)
        self.assertEqual(re.findall(r"^permissions: (.*)$", code, re.M), ["{}"])
        self.assertEqual(re.findall(r"permissions:\n +(.*)\n", code), ["contents: read"])
        self.assertIn("persist-credentials: false", code)
        self.assertEqual(sorted(re.findall(r"secrets\.(\w+)", code)), sorted(ENV))
        steps = code.split("    steps:\n")[1].split("      - ")[1:]
        self.assertEqual([("secrets." in step, "asc_iphone_page.py" in step) for step in steps], [(False, False), (True, True)])
        self.assertNotIn("${{", code.split("        run: ")[1], "an input would reach the shell as script text")
        self.assertRegex(code, r"uses: actions/checkout@[0-9a-f]{40} ")
        self.assertNotRegex(code, "pip|npm|curl")

    def test_android_ci_runs_this(self):
        self.assertIn("          python3 scripts/tests/asc_iphone_page_test.py\n", self.read(".github", "workflows", "android-ci.yml"))


if __name__ == "__main__":
    unittest.main()
