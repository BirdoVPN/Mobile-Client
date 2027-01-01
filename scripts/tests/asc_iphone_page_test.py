#!/usr/bin/env python3
"""Self-test for scripts/asc_iphone_page.py, run by Android CI's "CI gate self-tests".

That script reads, fills in, hands in and releases the iPhone app's App Store page, in a workflow whose log everybody can read.
So the cases hold what it must do and, more of them, what it must not: write anything else or for another version,
write a second time, take one thing for another, stay silent about what it could not read, and print a word of the
page. A made-up App Store Connect stands in for Apple's; no token is signed and nothing leaves the process. It answers
as unhelpfully as it may: it ignores every filter, tells more than it was asked for, gives every list one entry at a
time, and on demand says "error" after it has done what it was told, or does nothing and says that it did.

Usage: asc_iphone_page_test.py
"""
import base64
import contextlib
import copy
import datetime
import hashlib
import io
import json
import os
import re
import struct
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
WRITTEN = ("whatsNew", "promotionalText", "description", "keywords")
TEXTS = {name: "%s %s\n\nof ours" % (HIDDEN, name) for name in (*WRITTEN, "name", "subtitle")}
NOTE = HIDDEN + " note\n\nof ours\n"  # with the last line end, which a secret that is set from a file loses
OLD_NOTE = HIDDEN + " note. We keep no request\nlogs."
SHOTS = {"iphone-6.9": ["01-connect.png", "02-locations.png"], "ipad-13": ["01-connect.png"]}
PHONE, PAD, OLD_PHONE = "GROUP_PHONE", "GROUP_PAD", "GROUP_OLD_PHONE"
WRITING = ("fill", "send", "release", "pause", "go-on")  # the modes that write
AGAIN = ". Start pause again, it reads first what is there. If that is red, too, pause by hand in App Store Connect"  # how a red pause ends


def sha(text):
    return hashlib.sha256(text if isinstance(text, bytes) else text.encode()).hexdigest()


def in_library(screen, file, data):
    """The name that fill gives a picture in Apple's library."""
    return "1.4.42 %s %s %s" % (screen, file[:-4], sha(data)[:20])


def png(width, height, more=b"", colour=2):
    return b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR" + struct.pack(">IIBB", width, height, 8, colour) + b"\0" * 7 + b"IDAT" + more


def id_of(kind, thing):
    return "%s-%x" % (kind, id(thing))


SIZES = {"iphone-6.9": (12, 26), "ipad-13": (20, 27)}
SHOT = {(screen, f): png(*SIZES[screen], HIDDEN.encode() * (i + 3)) for screen, files in SHOTS.items() for i, f in enumerate(files)}


PAGE = {
    "version": "1.4.42", "build": "10443", "language": "en-GB",
    "texts": [{"field": name, "sha256": sha(text + "\n")} for name, text in TEXTS.items()], "reviewNote": sha(NOTE),
    "pictures": {screen: [{"file": f, "bytes": len(SHOT[screen, f]), "sha256": sha(SHOT[screen, f])} for f in files] for screen, files in SHOTS.items()},
}
BYTES = {screen: [p["bytes"] for p in some] for screen, some in PAGE["pictures"].items()}


def run(number, title, hours=1.0, conclusion="success", status="completed", branch="main", event="workflow_dispatch", attempt=1):
    """One entry of GitHub's list of this workflow's runs."""
    at = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=hours)
    return {"run_number": number, "display_title": title, "status": status, "conclusion": conclusion, "head_branch": branch, "event": event, "run_attempt": attempt,
            "updated_at": at.strftime("%Y-%m-%dT%H:%M:%SZ"), "actor": {"login": HIDDEN}}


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
        self.texts = {"v-42": [{"locale": "en-GB", "supportUrl": HIDDEN, **{n: TEXTS[n] for n in WRITTEN}}],
                      "v-40": [{"locale": "en-GB", "supportUrl": HIDDEN, "whatsNew": HIDDEN, "promotionalText": None, "description": HIDDEN, "keywords": HIDDEN}]}
        contact = {"contactFirstName": HIDDEN, "contactLastName": HIDDEN, "contactPhone": HIDDEN, "contactEmail": "admin@birdo.app",
                   "demoAccountRequired": True, "demoAccountName": HIDDEN, "demoAccountPassword": HIDDEN}
        self.details = {"v-42": {**contact, "notes": NOTE}, "v-40": {**contact, "notes": OLD_NOTE}}
        self.version_build, self.phased = {"v-42": "10443", "v-40": "10401"}, {"v-42": "INACTIVE", "v-40": "COMPLETE"}
        self.days = {}  # {a version: the day of its slow release, and how long it was paused}
        # What a release brings, one step for each time that the versions are listed after it: a state, a function, or None for no change yet.
        self.coming, self.steps, self.slow = [], ["PROCESSING_FOR_DISTRIBUTION", "READY_FOR_DISTRIBUTION"], "ACTIVE"
        self.infos = {"n-live": "READY_FOR_DISTRIBUTION", "n-next": "PREPARE_FOR_SUBMISSION"}
        self.names = {"n-live": [{"locale": "en-GB", "name": TEXTS["name"], "subtitle": HIDDEN, "privacyPolicyUrl": "https://birdo.app/privacy"}],
                      "n-next": [{"locale": "en-GB", "name": TEXTS["name"], "subtitle": TEXTS["subtitle"], "privacyPolicyUrl": "https://birdo.app/privacy"}]}
        self.builds = [["IOS", "1.4.42", "10443", {"processingState": "VALID", "expired": False, "usesNonExemptEncryption": False}],
                       ["MAC_OS", "1.4.42", "10443", {"processingState": "FAILED", "expired": True, "usesNonExemptEncryption": True}],
                       ["IOS", "1.4.42", "10442", {"processingState": "INVALID", "expired": True, "usesNonExemptEncryption": None}]]
        # A picture on a page: its kind, its group, the image in the library, which several pages can show, and, if it is new there,
        # after how many answers Apple has finished it at this place.
        self.shown = {"v-42": [["APP_SCREENSHOT", group, {"referenceName": in_library(screen, p["file"], SHOT[screen, p["file"]]), "fileName": p["file"], "fileSize": p["bytes"],
                                                          "specId": "spec " + group}]
                               for screen, group in (("iphone-6.9", PHONE), ("ipad-13", PAD)) for p in PAGE["pictures"][screen]],
                      "v-40": [["APP_SCREENSHOT", g, {"referenceName": HIDDEN, "fileName": "%d.png" % i, "fileSize": 5 + i}] for i, g in enumerate((PHONE, PHONE, OLD_PHONE, PAD))]}
        self.library, self.finished_after, self.reads_of = [], 2, {}  # how often an image is asked for before it is finished
        self.placed_after = 9
        # {(a version, whether the picture is one of ours): what Apple says of its place, or a function that gives it}, and the reasons for it.
        self.words, self.reasons = {}, None
        self.groups = [("IPHONE_APP_STORE", "IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", PHONE), ("IPHONE_MESSAGES", "IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", "X"),
                       ("IPHONE_APP_STORE", "IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY", "ONLY_FOR_FILMS"), ("IPAD_APP_STORE", "IPAD_13_DISPLAY", PAD),
                       ("IPHONE_APP_STORE", "IPHONE_8_PLUS_DISPLAY", OLD_PHONE), ("WATCH_APP_STORE", "WATCH_DISPLAY", "GROUP_WATCH")]
        self.sizes, self.most = {"spec " + PHONE: SIZES["iphone-6.9"], "spec " + PAD: SIZES["ipad-13"], "spec " + OLD_PHONE: (3, 4)}, 10
        self.old_list = {}  # {screen: the size, or more, of each picture}
        self.mirror()
        self.old_videos = {"IPHONE_67": []}
        self.submissions = [["IOS", "COMPLETE", ["v-40"]]]
        self.new_countries = False
        self.countries = {code: [True, ["AVAILABLE"]] for code in m.SOLD_IN}
        self.countries.update({code: [False, ["CANNOT_SELL"]] for code in ("FRA", "JPN", "BRA")})
        self.subscriptions = {"app.birdo.vpn.%s.%s" % (plan, time): [{"locale": "en-GB", "name": HIDDEN + " " + plan.title(), "description": "%s on %d devices" % (HIDDEN, n)}]
                              for plan, n in (("operative", 3), ("sovereign", 5)) for time in ("monthly", "yearly")}
        self.beside = {}  # (product, what): how many
        self.runs = [run(7, "plan 1.4.42 (10443)")]
        self.fail, self.cut, self.requests = {}, "", []
        self.bare = {}  # {the last word of an address: what to leave out of the answer}
        # What was written: (method, address, what it held). trouble: {(method, address with ID): (whether it is done all the same,
        # the answer)} for the next such write. wrong: the rules that a write broke. ask: other steps for an upload.
        self.written, self.bodies, self.trouble, self.wrong, self.uploads, self.ask, self.after = [], [], {}, [], {}, None, {}

    @property
    def pictures(self):
        return self.shown["v-42" if "v-42" in self.versions else "v-40"]

    @pictures.setter
    def pictures(self, some):
        self.shown["v-42" if "v-42" in self.versions else "v-40"] = some

    def __call__(self, method, url, headers, body):
        address = urlsplit(url)
        if address.netloc == "api.github.com":
            assert (method, body, headers["Authorization"], address.path, address.query) == (
                "GET", None, "Bearer %s-github" % HIDDEN, "/repos/BirdoVPN/Mobile-Client/actions/workflows/asc-iphone-page.yml/runs", "per_page=100")
            return self.fail.get("github") or (200, json.dumps({"total_count": len(self.runs), "workflow_runs": self.runs}).encode())
        self.requests.append((method, url, body))
        if address.netloc == "store-1.blobstore.apple.com":
            assert method == "PUT" and "Authorization" not in headers and headers["Content-Type"] == "image/png", "the token goes nowhere else"
            return self.do("PUT", ["upload", address.path.split("/")[-1]], body)
        headers = dict(headers)
        assert (address.scheme, address.netloc) == ("https", "api.appstoreconnect.apple.com") and headers.pop("Authorization") == "Bearer %s-token" % HIDDEN
        assert headers == ({"Content-Type": "application/json"} if body else {})
        _, api, path = address.path.split("/", 2)
        assert (api == "v2") == path.startswith("appAvailabilities/"), "only that address is one of v2"
        if method != "GET":
            assert not address.query
            return self.do(method, path.split("/"), json.loads(body) if body else None)
        for part, answer in self.fail.items():
            if part in path:
                if isinstance(answer, Exception):
                    raise answer
                return answer
        answer = self.answer(path.split("/"), dict(parse_qsl(address.query)))
        return (200, json.dumps(answer).encode()) if answer else (404, b'{"errors": [{"code": "NOT_FOUND"}]}')

    # ── writing ──

    def do(self, method, parts, body):
        shape = method, "/".join([parts[0]] + ["ID"] * (len(parts) > 1) + parts[2:])
        data = (body or {}).get("data", {}) if method != "PUT" else {}
        self.written.append((method, "/".join(parts), data.get("attributes") or data.get("id")))
        self.bodies.append((method, "/".join(parts), body))
        if "assword" in json.dumps(data):
            self.wrong.append("a password")
        happens, answer = self.trouble.pop(shape, (True, None))
        done = None
        if happens:
            try:
                done = {"PUT": self.put, "POST": self.post, "PATCH": self.patch, "DELETE": self.delete}[method](parts, body if method == "PUT" else data)
            except Exception as e:  # the script would take it for a failed write
                self.wrong.append("%s %s: %r" % (method, "/".join(parts), e))
            self.after.get(shape, lambda a: None)(self)
        if isinstance(answer, Exception):
            raise answer
        return answer or ((201, json.dumps({"data": done}).encode()) if done else (204, b""))

    def image(self, id):
        return next((i for i in [*self.library, *(p[2] for some in self.shown.values() for p in some)] if id_of("i", i) == id), None)

    def post(self, parts, data):
        kind, a = parts[0], data.get("attributes") or {}
        links = {n: v["data"] for n, v in (data.get("relationships") or {}).items()}
        assert (len(parts), data["type"]) == (1, kind)

        def of(name, kind, id):
            assert links.pop(name) == {"type": kind, "id": id}, "it belongs to something else"
        if kind == "appStoreVersions":
            of("app", "apps", m.APP_ID)
            assert "v-42" not in self.versions and a == {"platform": "IOS", "versionString": "1.4.42", "releaseType": "MANUAL"}, a
            self.versions["v-42"] = {**self.versions["v-40"], **a, "appVersionState": "PREPARE_FOR_SUBMISSION"}
            self.texts["v-42"], self.details["v-42"] = copy.deepcopy(self.texts["v-40"]), copy.deepcopy(self.details["v-40"])
            self.shown["v-42"], self.version_build["v-42"], self.phased["v-42"] = [list(p) for p in self.shown["v-40"]], None, None
            self.infos["n-next"], self.names["n-next"] = "PREPARE_FOR_SUBMISSION", copy.deepcopy(self.names["n-live"])
            self.mirror()
            return item(kind, "v-42", {**self.versions["v-42"], "more": HIDDEN})
        if kind == "appStoreVersionPhasedReleases":
            of("appStoreVersion", "appStoreVersions", "v-42")
            assert not self.phased["v-42"] and a == {"phasedReleaseState": "INACTIVE"}, a
            self.phased["v-42"] = "INACTIVE"
        elif kind == "appStoreReviewDetails":
            of("appStoreVersion", "appStoreVersions", "v-42")
            assert not self.details["v-42"] and set(a) == {"notes", "contactEmail"}
            self.details["v-42"] = a
        elif kind == "appAssetLibraryImages":
            of("assetLibrary", "appAssetLibraries", "lib")
            assert set(a) == {"fileName", "fileSize", "referenceName", "category"}
            image = {**a, "state": "AWAITING_UPLOAD", "specId": None}
            self.library.append(image)
            id, half = id_of("i", image), a["fileSize"] // 2
            self.uploads[id] = b""
            steps = [{"method": "PUT", "url": "https://store-1.blobstore.apple.com/%s/%s.%d" % (HIDDEN, id, n), "offset": at, "length": length,
                      "requestHeaders": [{"name": "Content-Type", "value": "image/png"}]} for n, at, length in ((1, half, a["fileSize"] - half), (0, 0, half))]
            for step in steps:
                step.update(self.ask or {})
            return item(kind, id, {**image, "uploadOperations": steps})
        elif kind == "appAssetLibraryPlacements":
            of("appStoreVersionLocalization", "appStoreVersionLocalizations", "t-0v-42")
            image = self.image(links.pop("image")["id"])
            assert image.get("state", "COMPLETE") in ("COMPLETE", "PREPARE_FOR_SUBMISSION"), "the picture is not finished"
            self.shown["v-42"].append([a["placementType"], a["placementGroup"], image, self.placed_after])
            self.mirror()
        elif kind == "appAssetLibraryPlacementOrderingRequests":
            of("appStoreVersionLocalization", "appStoreVersionLocalizations", "t-0v-42")
            ids, some = [p["id"] for p in links.pop("orderedPlacements")], self.shown["v-42"]
            group = [p for p in some if p[:2] == ["APP_SCREENSHOT", a["placementGroup"]]]
            assert sorted(ids) == sorted(id_of("p", p) for p in group), "not all of that screen"
            self.shown["v-42"] = [p for p in some if p not in group] + sorted(group, key=lambda p: ids.index(id_of("p", p)))
            self.mirror()
        elif kind == "reviewSubmissions":
            of("app", "apps", m.APP_ID)
            assert a == {"platform": "IOS"}, a
            self.submissions.append(["IOS", "READY_FOR_REVIEW", []])
        elif kind == "reviewSubmissionItems":
            of("appStoreVersion", "appStoreVersions", "v-42")
            assert not a
            self.submissions[int(links.pop("reviewSubmission")["id"][2:])][2].append("v-42")
            self.versions["v-42"]["appVersionState"] = "READY_FOR_REVIEW"
        elif kind == "appStoreVersionReleaseRequests":
            of("appStoreVersion", "appStoreVersions", "v-42")
            assert "attributes" not in data and (self.versions["v-42"]["appVersionState"], self.phased["v-42"]) == ("PENDING_DEVELOPER_RELEASE", "INACTIVE")
            self.coming = list(self.steps)
        else:
            raise AssertionError("nothing of this kind is made")
        assert not links, "more relationships"
        return item(kind, "made", {**a, "more": HIDDEN})

    def patch(self, parts, data):
        kind, id, a = parts[0], parts[1], data.get("attributes") or {}
        if parts[2:] == ["relationships", "build"]:
            assert (id, data) == ("v-42", {"type": "builds", "id": "b-0"}), "another build"
            self.version_build["v-42"] = self.builds[0][2]
            return None
        assert len(parts) == 2 and (data["type"], data["id"]) == (kind, id) and a and "relationships" not in data
        if kind == "appStoreVersions":
            assert id == "v-42" and a.items() <= {"releaseType": "MANUAL", "earliestReleaseDate": None}.items(), a
            self.versions[id].update(a)
        elif kind == "appStoreVersionLocalizations":
            assert id == "t-0v-42" and set(a) <= set(WRITTEN)
            self.texts["v-42"][0].update(a)
        elif kind == "appInfoLocalizations":
            row = self.names["n-next"][int(id[2])]
            assert id[3:] == "n-next" and row["locale"] == "en-GB" and set(a) == {"subtitle"}, "not the subtitle in preparation"
            row.update(a)
        elif kind == "appStoreReviewDetails":
            assert id == "d-v-42" and set(a) <= {"notes", "contactEmail"}
            self.details["v-42"].update(a)
        elif kind == "appAssetLibraryImages":
            image = self.image(id)
            assert a == {"uploaded": True}
            if self.uploads[id] in SHOT.values():
                size = struct.unpack(">II", self.uploads[id][16:24])
                image.update(state="UPLOAD_COMPLETE", specId=next((spec for spec, wanted in self.sizes.items() if size == wanted), None))
            else:  # bytes are missing, or in the wrong order
                image.update(state="FAILED", stateDetails=[{"code": "BYTES_MISSING", "description": HIDDEN}])
        elif kind == "reviewSubmissions":
            assert a == {"submitted": True} and self.submissions[int(id[2:])] == ["IOS", "READY_FOR_REVIEW", ["v-42"]], "not this version alone"
            self.submissions[int(id[2:])][1] = self.versions["v-42"]["appVersionState"] = "WAITING_FOR_REVIEW"
        elif kind == "appStoreVersionPhasedReleases":
            assert id == "f-v-42" and a in ({"phasedReleaseState": "PAUSED"}, {"phasedReleaseState": "ACTIVE"}), a
            assert (self.versions["v-42"]["appVersionState"], {self.phased["v-42"], *a.values()}) == ("READY_FOR_DISTRIBUTION", {"ACTIVE", "PAUSED"})
            self.phased["v-42"] = a["phasedReleaseState"]
        else:
            raise AssertionError("nothing of this kind is changed")
        return item(kind, id, {**a, "more": HIDDEN})

    def put(self, parts, body):
        id, n = parts[1].rsplit(".", 1)
        self.uploads[id] = body + self.uploads[id] if n == "0" else self.uploads[id] + body

    def delete(self, parts, data):
        assert parts[0] == "appAssetLibraryPlacements" and len(parts) == 2 and not data, "only pictures leave a page"
        some = self.shown["v-42"]
        gone = next(p for p in some if id_of("p", p) == parts[1])
        assert gone[0] == "APP_SCREENSHOT" and gone[1] in (PHONE, PAD, OLD_PHONE), "not a picture of an iPhone or iPad"
        left = [p for p in some if p is not gone]
        assert all(any(m.is_ours(p[2], w) and p[1] == group for p in left)
                   for screen, group in (("iphone-6.9", PHONE), ("ipad-13", PAD)) for w in PAGE["pictures"][screen]), "an old picture leaves before the new ones are there"
        self.shown["v-42"] = left
        self.mirror()

    def mirror(self):
        self.old_list = {kind: [{"fileSize": p[2].get("fileSize"), "fileName": p[2].get("fileName"), "sourceFileChecksum": None, "assetDeliveryState": {"state": "COMPLETE"}}
                                for p in self.shown["v-42"] if p[:2] == ["APP_SCREENSHOT", group]]
                         for kind, group in (("APP_IPHONE_67", PHONE), ("APP_IPAD_PRO_3GEN_129", PAD), ("APP_IPHONE_55", OLD_PHONE))}

    def on_sale(self, slow="ACTIVE", day=(1, 0)):
        """1.4.42 is on sale now, in its slow release, and no longer 1.4.40."""
        self.versions["v-42"]["appVersionState"], self.versions["v-40"]["appVersionState"] = "READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_VERSION"
        self.phased["v-42"], self.days["v-42"] = slow, day

    # ── reading ──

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
        if parts[0] == "appAssetLibraryImages":
            image = self.image(id)
            self.reads_of[id] = self.reads_of.get(id, 0) + 1
            if image.get("state") == "UPLOAD_COMPLETE" and self.reads_of[id] > self.finished_after:
                image["state"] = "PREPARE_FOR_SUBMISSION"
            return {"data": item(parts[0], id, {"state": "PREPARE_FOR_SUBMISSION", **image})}
        if len(parts) == 2:
            return {"data": item("apps", id, {"bundleId": self.bundle, "name": HIDDEN})}
        if last == "assetLibrary":
            return {"data": item("appAssetLibraries", "lib", {})}
        if parts[0] == "appAssetLibraries":
            return rows([(id_of("i", i), {**i, "state": None} if self.bare.get("images") else i) for i in self.library], "appAssetLibraryImages")
        if last == "appStoreVersions":
            step = self.coming.pop(0) if self.coming and "cursor" not in params else None
            if callable(step):
                step(self)
            elif step == "READY_FOR_DISTRIBUTION":
                self.on_sale(self.slow)
            elif step:
                self.versions["v-42"]["appVersionState"] = step
            return rows((id, v) for id, v in self.versions.items() if v["appVersionState"] != "GONE")
        if last == "appStoreVersionLocalizations":
            return rows([("t-%d%s" % (i, id), t) for i, t in enumerate(self.texts[id])])
        if last == "build":
            return {"data": item("builds", "b", {"version": self.version_build[id]}) if self.version_build[id] else None}
        if last == "appStoreVersionPhasedRelease":
            day, paused = self.days.get(id, (None, None))
            return {"data": item(last + "s", "f-" + id, {"phasedReleaseState": self.phased[id], "startDate": HIDDEN, "currentDayNumber": day,
                                                         "totalPauseDuration": paused})} if self.phased[id] else None
        if last == "appStoreReviewDetail":
            return {"data": item(last + "s", "d-" + id, self.details[id])} if self.details[id] else None
        if last == "appInfos":
            return rows([(i, {"state": s}) for i, s in self.infos.items()])
        if last == "appInfoLocalizations":
            return rows([("l-%d%s" % (i, id), t) for i, t in enumerate(self.names[id])])
        if last == "appAssetLibraryRefData":
            return {"data": [item(last, "1", {
                "placementProfileGroups": [{"platform": p, "displayClassId": d, "placementProfileGroupId": g} for p, d, g in self.groups],
                "placementTypes": [{"placementTypeId": "APP_PREVIEW", "specMappings": [{"placementGroupId": "ONLY_FOR_FILMS"}]},
                                   {"placementTypeId": "APP_SCREENSHOT", "specMappings": [
                                       {"placementGroupId": g, "specs": ["spec " + g, HIDDEN]} for g in (PHONE, PAD, "X", OLD_PHONE, "GROUP_WATCH")]}],
                "imageSpecs": [{"specId": s, "dimensions": {"minWidth": w, "maxWidth": w, "minHeight": h, "maxHeight": h}} for s, (w, h) in self.sizes.items()],
                "features": [{"featureId": "APP_EVENTS", "placementPolicies": []}, {"featureId": "APP_STORE_VERSIONS", "placementPolicies": [
                    {"placementType": "APP_PREVIEW", "groupLimits": [{"groupIds": [PHONE], "maxCount": 3}]},
                    {"placementType": "APP_SCREENSHOT", "groupLimits": [{"groupIds": [PHONE, PAD], "maxCount": self.most}]}]}]})]}
        if last == "placements":
            some = self.shown[id[3:]]
            for p in some:
                p[3:] = [p[3] - 1] if p[3:] and p[3] else []

            def said(p):
                word = self.words.get((id[3:], p[2].get("referenceName") != HIDDEN), "ACTIVE" if id == "t-0v-40" else "PARENT_PREPARE_FOR_SUBMISSION")
                return word(p) if callable(word) else word
            return self.listing(params, [item("appAssetLibraryPlacements", id_of("p", p), {
                "placementType": p[0], "placementGroup": p[1], "state": "ASSET_PROCESSING" if p[3:] else said(p), "stateDetails": self.reasons},
                image=("appAssetLibraryImages", id_of("i", p[2]))) for p in some],
                [item("appAssetLibraryImages", id_of("i", p[2]), {"state": "APPROVED", **p[2]}) for p in some])
        if last in ("appScreenshotSets", "appPreviewSets"):
            kind, parts, sets = {"appScreenshotSets": ("screenshotDisplayType", "appScreenshots", self.old_list),
                                 "appPreviewSets": ("previewType", "appPreviews", self.old_videos)}[last]
            links = {} if self.bare.get(last) else None
            return self.listing(params, [item(last, "s-" + t, {kind: t}, **({parts: (parts, ["%s-%d" % (t, i) for i in range(len(n))])} if links is None else links)) for t, n in sets.items()],
                                [[item(parts, "%s-%d" % (t, i), some if isinstance(some, dict) else {"fileSize": some, "fileName": HIDDEN, "assetDeliveryState": {"state": "COMPLETE"}})
                                  for i, some in enumerate(n)] for t, n in sets.items()])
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
            return {"data": item("appAvailabilities", "a-1", {"availableInNewTerritories": self.new_countries})}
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
        self.apple, self.env = FakeApple(), {**ENV, "GITHUB_RUN_NUMBER": "8", "GITHUB_TOKEN": HIDDEN + "-github", "ASC_REVIEW_NOTE": NOTE[:-1]}
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder, self.file, self.slept, self.new = folder.name, os.path.join(folder.name, "page.json"), [], []
        self.write(PAGE)
        for name, text in TEXTS.items():
            self.put(name + ".txt", (text + "\n").encode())
        for (screen, file), data in SHOT.items():
            self.put(screen + "/" + file, data)

    def put(self, path, data):
        path = os.path.join(self.folder, "en-GB", *path.split("/"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)

    def write(self, page):
        self.page = page if isinstance(page, str) else json.dumps(page)
        with open(self.file, "w", encoding="utf-8", newline="\n") as f:
            f.write(self.page)

    def others(self):
        """All that no mode may change. That 1.4.42 takes the place of 1.4.40 when it goes on sale is Apple's doing."""
        a = copy.copy(self.apple)
        if a.versions.get("v-42", {}).get("appVersionState") == "READY_FOR_DISTRIBUTION":
            a.versions = {**a.versions, "v-40": {**a.versions["v-40"], "appVersionState": "READY_FOR_DISTRIBUTION"}}
        return copy.deepcopy([{id: x for id, x in some.items() if id != "v-42"} for some in (a.versions, a.texts, a.details, a.version_build, a.phased, a.shown)]
                             + [a.names["n-live"], a.infos["n-live"], a.countries, a.subscriptions, a.builds])

    def run_it(self, mode="plan", version="1.4.42", build="10443", send=None, page=None):
        out, before, kept = io.StringIO(), len(self.apple.written), self.others()
        if page is None and mode in WRITING and mode != "pause":  # pause is told no sum
            page = sha(self.page)[:12]
        more = [] if page is None else ["--page=" + page]
        with mock.patch.object(m, "send", send or self.apple), mock.patch.object(m, "WANTED", self.file), mock.patch.object(m.time, "sleep", self.slept.append), \
                mock.patch.object(asc_store_page, "make_token", lambda *a: HIDDEN + "-token"), \
                mock.patch.dict(os.environ, self.env, clear=True), contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            code = m.main(["--mode", mode, "--version", version, "--build", build, *more])
        out, self.new, bodies = out.getvalue(), self.apple.written[before:], self.apple.bodies[before:]
        self.assertNotIn(HIDDEN, out)
        self.assertNotIn("@", out)
        self.assertEqual(self.apple.wrong, [], out)
        self.assertEqual(self.others(), kept, "it changed something else than 1.4.42")
        self.assertFalse(self.new and mode not in WRITING, "it wrote something")
        self.assertFalse([r for r in self.apple.requests if "password" in r[1].lower()], "it asked for the password")
        self.assertEqual(len({repr(body) for body in bodies}), len(bodies), "a write went out twice")
        if code:
            after = "Writes sent before this: %d%s" % (len(self.new), ", the request to release" if mode == "release" else "") if self.new else "Nothing was changed"
            after += AGAIN if mode == "pause" else ". Start plan next, nothing else" if self.new else ""
            self.assertTrue(out.endswith(". %s\n" % after), out)
        return code, out

    def shapes(self):
        """What the last run wrote, without ids and values."""
        return ["%s %s" % (method, "/".join(p for i, p in enumerate(path.split("/")) if i != 1)) for method, path, _ in self.new]

    def lines(self, out):
        """{the point: the word for it}, from the last time that the page was looked at."""
        return {what.split(":")[0]: found for found, what in re.findall(r"^  (\S.*?) {2,}(\S.*)$", out, re.M) if found != "WRITTEN"}

    def held_up(self, out):
        """{the step: what holds it up}, both without details."""
        found = dict(re.findall(r"^What holds up (.+?) now: (.*)$", out, re.M))
        self.assertEqual(set(found), {"a filling", "a hand-in", "a release"})
        return {step: [] if text == "nothing that was read here" else text.split("; ") for step, text in found.items()}

    def to_fill_in(self, out):
        return re.findall(r"^To fill in: (.*)$", out, re.M)[-1].split(", ")


class WhatPlanSays(Case):
    def test_a_page_as_wanted(self):
        code, out = self.run_it()
        self.assertEqual(code, 0, out)
        self.assertEqual(self.lines(out), {
            "version 1.4.42": "PREPARE_FOR_SUBMISSION", "one language": "SAME",
            **{name: "SAME" for name in TEXTS}, "support link": "THERE", "copyright line": "THERE", "privacy link": "SAME", "languages of the name": "SAME",
            "pictures iphone-6.9": "SAME", "pictures ipad-13": "SAME", "older list, APP_IPHONE_67": "SAME", "older list, APP_IPAD_PRO_3GEN_129": "SAME",
            "pictures for other iPhones and iPads": "NONE", "pictures that fill leaves": "NONE", "preview videos and other media": "NONE",
            "build of the version": "SAME", "release by hand": "SAME", "release over 7 days": "SAME", "slow release of 1.4.40, on sale": "COMPLETE", "build 10443": "THERE",
            "its answer about encryption": "SAME", "note": "SAME", "note of 1.4.40, on sale": "THERE", '"request logs" in it': "THERE", "contact e-mail": "SAME",
            "contact name and phone": "THERE", "sign-in required": "YES", "sign-in name": "THERE", "kind of the sign-in name": "OTHER", "open submission": "NONE",
            "countries": "SAME", "new countries by themselves": "NO", "wanted, but switched off": "NONE", "switched on, but not wanted": "NONE",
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
        self.apple.infos.pop("n-next")
        self.apple.pictures, self.apple.old_list = [["APP_SCREENSHOT", PHONE, {"fileName": HIDDEN, "fileSize": 1}]], {}
        code, out = self.run_it()
        self.assertEqual(code, 0, out)
        self.assertIn("  MISSING            version 1.4.42: what follows is 1.4.40, READY_FOR_DISTRIBUTION, the newest there is", out)
        self.assertEqual(self.to_fill_in(out), [
            "version 1.4.42", "whatsNew", "promotionalText", "description", "keywords", "subtitle", "pictures iphone-6.9", "pictures ipad-13", "build of the version",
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
        self.check(lambda a: a.names["n-next"][0].update(name="Another"), "name", "DIFFERENT", True, True, True)
        out = self.check(lambda a: a.names["n-next"][0].update(subtitle="Another"), "subtitle", "DIFFERENT", False, True, True, True)
        self.assertIn("subtitle: in App Information that is PREPARE_FOR_SUBMISSION\n", out)
        self.assertIn("subtitle: in App Information that is READY_FOR_DISTRIBUTION\n", self.check(lambda a: a.infos.pop("n-next"), "subtitle", "DIFFERENT", False, True, True, True))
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
            a.texts["v-41"], a.details["v-41"], a.shown["v-41"] = a.texts["v-40"], a.details["v-40"], a.shown["v-40"]
        out = self.check(change, "another iPhone version", "PENDING_DEVELOPER_RELEASE", True, True, False)
        self.assertIn("another iPhone version: 1.4.41\n", out)

    def test_the_pictures(self):
        phone, pad = "pictures iphone-6.9", "pictures ipad-13"
        self.check(lambda a: a.pictures.pop(), pad, "MISSING", False, True, True, True)
        self.check(lambda a: a.pictures.pop(0), phone, "DIFFERENT", False, True, True, True)
        self.check(lambda a: a.pictures.append(a.pictures[0]), phone, "DIFFERENT", False, True, True, True)
        self.check(lambda a: a.pictures.reverse(), phone, "DIFFERENT", False, True, True, True)
        for name, more in (("size", {"fileSize": 999}), ("file name", {"fileName": "IMG.PNG"}), ("sum", {"referenceName": HIDDEN}), ("sum", {"referenceName": None}),
                           *(("finished at Apple", {"state": state}) for state in ("AWAITING_UPLOAD", "UPLOAD_COMPLETE", "FAILED", "REJECTED", "ARCHIVED", None))):
            out = self.check(lambda a: a.pictures[0][2].update(more), phone, "DIFFERENT", False, True, True, True)
            self.assertIn(phone + ": 2 there, 2 wanted; not as wanted: " + ("size, sum" if name == "size" else "file name, sum" if name == "file name" else name) + "; library ", out)
        self.check(lambda a: a.pictures[0].append(10 ** 9), phone, "DIFFERENT", False, True, True, True)
        for state in ("COMPLETE", "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "APPROVED"):
            self.check(lambda a: a.pictures[0][2].update(state=state), phone, "SAME", False, False, False)

    def test_pictures_for_other_screens(self):
        old, others = "pictures for other iPhones and iPads", "pictures that fill leaves"
        out = self.check(lambda a: a.pictures.extend(["APP_SCREENSHOT", OLD_PHONE, {}] for _ in range(3)), old, "THERE, NOT WANTED", False, True, True, True)
        self.assertIn(old + ": APP_SCREENSHOT GROUP_OLD_PHONE 3\n", out)
        self.assertEqual(self.lines(out)[others], "NONE")
        for one in (["IMESSAGE_APP_SCREENSHOT", PHONE, {}], ["APP_SCREENSHOT", "GROUP_WATCH", {}], ["APP_SCREENSHOT", "X", {}]):
            out = self.check(lambda a: a.pictures.append(one), others, "THERE, NOT WANTED", False, True, True)
            self.assertEqual(self.lines(out)[old], "NONE")
        out = self.check(lambda a: a.old_list.update(APP_IPHONE_55=[7, 8], APP_IPHONE_65=[9]), others, "THERE, NOT WANTED", False, True, True)
        self.assertIn(others + ": older list APP_IPHONE_55 2, older list APP_IPHONE_65 1\n", out)

    def test_older_lists_without_their_links(self):
        """Apple gives the pictures and videos, and the sets that hold them do not name them."""
        self.check(lambda a: a.bare.update(appScreenshotSets=True), "pictures that fill leaves", "THERE, NOT WANTED", False, True, True)
        self.check(lambda a: (a.bare.update(appPreviewSets=True), a.old_videos.update(IPHONE_67=[7])), "preview videos and other media", "THERE, NOT WANTED", True, True, True)
        self.check(lambda a: a.bare.update(appPreviewSets=True), "preview videos and other media", "NONE", False, False, False)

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
        out = self.check(lambda a: a.old_list["APP_IPHONE_67"].append(6), older, "DIFFERENT", False, True, True)
        self.assertIn(older + ": 3 there, 2 wanted; not as wanted: number; other sizes than in the library; state COMPLETE 3\n", out)
        self.check(lambda a: a.old_list["APP_IPHONE_67"].reverse(), older, "DIFFERENT", False, True, True)

        def both(a):  # old pictures in both lists
            a.old_list["APP_IPHONE_67"][1]["fileSize"] = a.pictures[1][2]["fileSize"] = 5
        self.assertIn(older + ": 2 there, 2 wanted; not as wanted: size; state COMPLETE 2\n", self.check(both, older, "DIFFERENT", False, True, True))
        out = self.check(lambda a: a.old_list.clear(), older, "MISSING", False, True, True)
        self.assertIn(older + ": 0 there, 2 wanted; other sizes than in the library\n", out)
        md5 = hashlib.md5(SHOT["iphone-6.9", "02-locations.png"], usedforsecurity=False).hexdigest()
        for name, more, states in (("sum", {"sourceFileChecksum": "0" * 32}, "COMPLETE 2"), ("sum", {"sourceFileChecksum": md5.upper()}, "COMPLETE 2"),
                                   *(("finished at Apple", {"assetDeliveryState": state}, states) for state, states in (
                                       ({"state": "UPLOAD_COMPLETE"}, "COMPLETE 1, UPLOAD_COMPLETE 1"), ({"state": "FAILED"}, "COMPLETE 1, FAILED 1"), ({}, "COMPLETE 1, NO STATE 1"),
                                       (None, "COMPLETE 1, NO STATE 1")))):
            out = self.check(lambda a: a.old_list["APP_IPHONE_67"][1].update(more), older, "DIFFERENT", False, True, True)
            self.assertIn(older + ": 2 there, 2 wanted; not as wanted: %s; state %s\n" % (name, states), out)
        self.check(lambda a: a.old_list["APP_IPHONE_67"][1].update(sourceFileChecksum=md5), older, "SAME", False, False, False)
        # Another file name is told and holds up nothing. Everything else about that picture still does.
        told = "; another file name, which holds up nothing"
        for name in ("IMG.PNG", "01-connect.png", HIDDEN, "", None):
            out = self.check(lambda a: a.old_list["APP_IPHONE_67"][1].update(fileName=name), older, "SAME", False, False, False)
            self.assertIn(older + ": 2 there, 2 wanted" + told + "; state COMPLETE 2\n", out)
        for name, more in (("size", {"fileSize": 5}), ("sum", {"sourceFileChecksum": "0" * 32}), ("finished at Apple", {"assetDeliveryState": None})):
            out = self.check(lambda a: a.old_list["APP_IPHONE_67"][1].update(fileName="IMG.PNG", **more), older, "DIFFERENT", False, True, True)
            self.assertIn(older + ": 2 there, 2 wanted; not as wanted: " + name + told, out)
        # Apple may give this list up.
        out = self.check(lambda a: a.fail.update(appScreenshotSets=(410, b""), appPreviewSets=(404, b"")), "older list of pictures", "NONE", False, False, False)
        self.assertNotIn(older, out)

    def test_how_it_is_released(self):
        self.check(lambda a: a.version_build.update({"v-42": None}), "build of the version", "MISSING", False, True, True, True)
        out = self.check(lambda a: a.version_build.update({"v-42": "10442"}), "build of the version", "DIFFERENT", False, True, True, True)
        self.assertIn("build of the version: 10442\n", out)
        self.check(lambda a: a.versions["v-42"].update(releaseType="AFTER_APPROVAL"), "release by hand", "DIFFERENT", False, True, True, True)
        self.check(lambda a: a.versions["v-42"].update(earliestReleaseDate="2027-01-01"), "release by hand", "DIFFERENT", False, True, True, True)
        self.check(lambda a: a.phased.update({"v-42": None}), "release over 7 days", "MISSING", False, True, True, True)
        self.check(lambda a: a.phased.update({"v-42": "ACTIVE"}), "release over 7 days", "DIFFERENT", True, True, True)  # fill cannot put that right

    def test_how_far_the_slow_release_has_come(self):
        """The line about the version on sale, which holds up nothing. Apple does not say what its two numbers count, so they are told by Apple's names."""
        what = "slow release of 1.4.40, on sale"
        for state, day, found, said in (("ACTIVE", (3, 0), "ACTIVE", "currentDayNumber 3, totalPauseDuration 0"), ("PAUSED", (5, 12), "PAUSED", "currentDayNumber 5, totalPauseDuration 12"),
                                        ("COMPLETE", (None, None), "COMPLETE", "no day named"), (None, (None, None), "NONE", "no day named"),
                                        (HIDDEN + "@", (HIDDEN, 3.5), "UNKNOWN", "currentDayNumber UNKNOWN, totalPauseDuration 3.5")):
            out = self.check(lambda a: (a.phased.update({"v-40": state}), a.days.update({"v-40": day})), what, found, False, False, False)
            self.assertIn("%s: %s\n" % (what, said), out)
            asked = [url for _, url, _ in self.apple.requests if "/appStoreVersionPhasedRelease?" in url]
            self.assertTrue(asked and all("=phasedReleaseState%2CcurrentDayNumber%2CtotalPauseDuration" in url for url in asked), asked)
        self.apple = FakeApple()  # with 1.4.42 on sale it is the one of 1.4.42
        self.apple.on_sale(day=(3, 0))
        code, out = self.run_it()
        self.assertEqual((code, self.lines(out)["slow release of 1.4.42, on sale"]), (0, "ACTIVE"), out)
        self.assertNotIn("slow release of 1.4.40", out)
        self.apple.versions["v-42"]["appVersionState"] = "PREPARE_FOR_SUBMISSION"  # none is on sale
        code, out = self.run_it()
        self.assertEqual((code, "slow release of" in out), (0, False), out)

    def test_a_slow_release_on_sale_that_cannot_be_read(self):
        """It holds up nothing, so no other mode depends on it. plan says that it was not read, and does not say that all was."""
        for answer, said in (((403, b"{}"), "App Store Connect answered HTTP 403 for appStoreVersionPhasedRelease. The key may not do this"), (OSError(HIDDEN), "OSError in line ")):
            self.setUp()
            self.apple.fail["v-40/appStoreVersionPhasedRelease"] = answer
            code, out = self.run_it()
            self.assertEqual((code, self.held_up(out)), (0, {"a filling": [], "a hand-in": [], "a release": ["version 1.4.42: PREPARE_FOR_SUBMISSION"]}), out)
            self.assertIn("\n  NOT READ           slow release of 1.4.40, on sale: " + said, out)
            self.assertTrue(out.endswith("\nplan: everything else was read, but not the slow release of 1.4.40, nothing was changed.\n"), out)
            for mode, title in (("fill", "plan"), ("send", "fill")):
                self.setUp()
                self.apple.fail["v-40/appStoreVersionPhasedRelease"] = answer
                self.apple.runs = [run(7, "%s 1.4.42 (10443) %s" % (title, sha(self.page)[:12]))]
                code, out = self.run_it(mode)
                self.assertEqual((code, self.shapes()), (0, [] if mode == "fill" else HANDED_IN), out)
            self.setUp()  # that of our own version still counts
            self.apple.fail["v-42/appStoreVersionPhasedRelease"] = answer
            code, out = self.run_it()
            self.assertEqual((code, "How it is released: COULD NOT BE READ" in self.held_up(out)["a hand-in"]), (1, True), out)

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

    def test_the_kind_of_the_sign_in_name(self):
        """One of three words, never the name. run_it() looks for @ in the log, and here for the digits."""
        for name, kind in (("271828182845904523536028", "NUMBER"), (" 27182818 ", "NUMBER"), ("0", "NUMBER"), ("a.b+c@example.com", "ADDRESS"), ("2718@28.ab", "ADDRESS"),
                           ("2718 2818", "OTHER"), ("2718a", "OTHER"), ("x2718", "OTHER"), ("a b@example.com", "OTHER"), ("a@b", "OTHER"), ("a@b@c.de", "OTHER"),
                           ("\u0662\u0667", "OTHER"), ("2718\n2818", "OTHER"), ("NUMBER", "OTHER"), (None, "OTHER")):
            out = self.check(lambda a: a.details["v-42"].update(demoAccountName=name), "kind of the sign-in name", kind, False, False, False)
            self.assertNotIn("2718", out)
            self.assertRegex(out, r"(?m)^  %-17s  kind of the sign-in name$" % kind)

    def test_the_note_of_the_version_on_sale(self):
        """Only said. It holds up nothing, whatever stands in it."""
        older, words = "note of 1.4.40, on sale", '"request logs" in it'

        def notes(ours, before):
            return lambda a: (a.details["v-42"].update(notes=ours), a.details["v-40"].update(notes=before))
        # Ours holds the words, too, so it is always the one of the version on sale that is told.
        for ours in (None, HIDDEN, OLD_NOTE, NOTE):
            self.check(notes(ours, HIDDEN), words, "MISSING", False, False, False)
            self.check(notes(ours, OLD_NOTE), words, "THERE", False, False, False)
            self.check(notes(ours, None), older, "MISSING", False, False, False)
            self.check(notes(ours, NOTE), older, "OURS ALREADY", False, False, False)
        self.assertIn(older + ": the note above is the same\n", self.check(notes(OLD_NOTE, OLD_NOTE), older, "THERE", False, False, False))
        self.assertIn(older + ": the note above is another\n", self.check(notes(HIDDEN, OLD_NOTE), older, "THERE", False, False, False))
        self.check(lambda a: a.versions.pop("v-40"), "note of the version on sale", "MISSING", False, False, False)
        self.apple.details["v-42"]["notes"], self.apple.details["v-40"]["notes"] = None, HIDDEN
        code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (0, ["PATCH appStoreReviewDetails"]), out)

    def test_open_submissions(self):
        def opened(*some):
            return lambda a: a.submissions.extend(some)
        for state, inside, waits in (("READY_FOR_REVIEW", [], False), ("READY_FOR_REVIEW", ["v-42"], False), ("READY_FOR_REVIEW", ["v-40"], True),
                                     ("READY_FOR_REVIEW", ["v-42", None], True), ("READY_FOR_REVIEW", [None], True), ("WAITING_FOR_REVIEW", ["v-42"], True),
                                     ("UNRESOLVED_ISSUES", ["v-42"], True)):
            out = self.check(opened(["IOS", state, inside]), "open submission", state, False, waits, False)
            self.assertIn("IOS, holding " + ("nothing" if not inside else "this version alone" if inside == ["v-42"] else "something else"), out)
        # The Mac app's is named. It holds up 1.4.42, and nothing from 1.4.43 on, for Apple takes each platform by itself.
        for state in ("READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "UNRESOLVED_ISSUES"):
            out = self.check(opened(["MAC_OS", state, ["v-mac"]]), "open submission", state, False, True, False)
            self.assertIn("open submission: MAC_OS, holding something else\n", out)
        with mock.patch.object(m, "MAC_APART_FROM", (1, 4, 42)):
            self.check(opened(["MAC_OS", "IN_REVIEW", ["v-mac"]]), "open submission", "IN_REVIEW", False, False, False)
            self.check(opened(["IOS", "READY_FOR_REVIEW", ["v-42"]], ["MAC_OS", "READY_FOR_REVIEW", ["v-mac"]]), "open submission", "READY_FOR_REVIEW", False, False, False)
            self.check(opened(["IOS", "IN_REVIEW", ["v-42"]], ["MAC_OS", "IN_REVIEW", ["v-mac"]]), "open submission", "IN_REVIEW", False, True, False)
        self.assertEqual(m.MAC_APART_FROM, (1, 4, 43))
        self.check(opened([HIDDEN, "IN_REVIEW", ["v-42"]]), "open submission", "IN_REVIEW", False, True, False)
        self.check(opened(["IOS", "READY_FOR_REVIEW", []], ["IOS", "READY_FOR_REVIEW", ["v-42"]]), "open submission", "READY_FOR_REVIEW", False, True, False)

    def test_the_countries(self):
        for code in ("FRA", "JPN"):
            self.check(lambda a: a.countries.update({code: [True, ["AVAILABLE"]]}), "off sale in " + code, "NO", False, True, True)
            self.check(lambda a: a.countries.update({code: [None, []]}), "off sale in " + code, "NO", False, True, True)
            out = self.check(lambda a: a.countries.update({code: [False, ["PROCESSING_TO_NOT_AVAILABLE"]]}), "off sale in " + code, "NOT YET", False, True, True)
            self.assertIn("switched off, but still on sale by Apple's own state: %s\n" % code, out)
            # Switched off, but Apple does not say what state the country is in: that is no "yes".
            for some in ([False, []], [False, None]):
                self.check(lambda a: a.countries.update({code: some}), "off sale in " + code, "NOT KNOWN", False, True, True)
            self.check(lambda a: a.countries.pop(code), "off sale in " + code, "NOT KNOWN", False, True, True)
        self.check(lambda a: setattr(a, "new_countries", True), "new countries by themselves", "YES", False, True, False)
        self.check(lambda a: setattr(a, "new_countries", None), "new countries by themselves", "UNKNOWN", False, True, False)

        def change(a):
            a.countries.update(LTU=[False, ["CANNOT_SELL"]], USA=[True, ["TRADER_STATUS_NOT_PROVIDED"]], BRA=[True, ["AVAILABLE"]])
            del a.countries["KOR"]
        out = self.check(change, "countries", "DIFFERENT", False, False, False)
        for line in ("switched on in 33, wanted are 34", "wanted, but switched off: KOR LTU\n", "switched on, but not wanted: BRA\n",
                     "switched on, but not on sale by Apple's own state: USA\n"):
            self.assertIn(line, out)
        self.assertNotIn("TRADER", out)

    def test_the_subscriptions(self):
        """For each language the same, no number, or the other number. It holds up nothing."""
        product, other = "app.birdo.vpn.operative.yearly", "app.birdo.vpn.sovereign.yearly"
        for which, text, told in (
                (product, "3 devices", "SAME"), (product, "Three devices", "SAME"), (product, "On THREE DEVICES, or on 3 devices.", "SAME"), (product, "3 separate devices", "SAME"),
                (product, "3\u00a0devices", "SAME"), (product, "A 3-device plan", "SAME"), (product, "5 devices", "OTHER NUMBER 5"), (product, "Five Devices", "OTHER NUMBER 5"),
                (product, "3 devices or 5 devices", "OTHER NUMBER 3+5"), (product, "13 devices", "OTHER NUMBER 13"), (product, "All locations", "NO NUMBER"),
                (product, "3 months on your devices", "NO NUMBER"), (product, None, "NO NUMBER"), (other, "10 devices", "OTHER NUMBER 10"), (other, "five devices", "SAME"),
                (other, "3 devices", "OTHER NUMBER 3")):
            out = self.check(lambda a: a.subscriptions[which][0].update(description=text), which, " ".join(told.split()[:2]), False, False, False)
            self.assertIn("%s: APPROVED; %d devices in its description: en-GB %s; the plan in its name: SAME; beside it: nothing\n" % (which, 3 if which == product else 5, told), out)
        # Right in one language does not hide another.
        more = {"locale": "en-AU", "name": "Operative", "description": HIDDEN}, {"locale": "en-US", "name": "Operative", "description": "4 devices"}
        self.check(lambda a: a.subscriptions[product].append(more[0]), product, "NO NUMBER", False, False, False)
        out = self.check(lambda a: a.subscriptions[product].extend(more), product, "OTHER NUMBER", False, False, False)
        self.assertIn(product + ": APPROVED; 3 devices in its description: en-AU NO NUMBER, en-GB SAME, en-US OTHER NUMBER 4; the plan in its name: SAME; ", out)
        self.check(lambda a: a.subscriptions[product][0].update(name="Sovereign"), product, "DIFFERENT", False, False, False)
        self.check(lambda a: a.subscriptions[product].clear(), product, "DIFFERENT", False, False, False)
        self.check(lambda a: a.subscriptions.update({"app.birdo.vpn.other": [{"locale": "en-GB", "name": "x", "description": "3 devices"}]}), "app.birdo.vpn.other", "OTHER NUMBER",
                   False, False, False)
        self.check(lambda a: a.subscriptions.clear(), "subscriptions", "MISSING", False, False, False)
        out = self.check(lambda a: a.beside.update({(product, w): 1 for w in ("offerCodes", "winBackOffers", "images", "promotedPurchase")}), product, "SAME",
                         False, False, False)
        self.assertIn("beside it: offer codes, win-back offers, App Store image, promoted\n", out)
        self.assertEqual(out.count("beside it: nothing\n"), 3)


class WhatItRefuses(Case):
    FORBIDDEN = (
        ("DELETE", "appStoreVersions/v-42"), ("PATCH", "appStoreVersions/v-40"), ("PATCH", "appStoreVersionLocalizations/t-0v-40"), ("POST", "appStoreVersionSubmissions"),
        ("POST", "appStoreVersionReleaseRequests"), ("PATCH", "appStoreVersionPhasedReleases/f-v-42"), ("PATCH", "appStoreVersionPhasedReleases/f-v-40"),
        ("DELETE", "appStoreVersionPhasedReleases/f-v-42"),
        ("DELETE", "appAssetLibraryPlacements/p"), ("DELETE", "appAssetLibraryImages/i"), ("DELETE", "appScreenshots/x"), ("DELETE", "appScreenshotSets/x"),
        ("PATCH", "territoryAvailabilities/c"), ("POST", "v2/appAvailabilities"), ("POST", "appPriceSchedules"), ("POST", "subscriptionPrices"), ("PATCH", "subscriptions/q"),
        ("POST", "inAppPurchases"), ("PATCH", "ageRatingDeclarations/a"), ("POST", "appEncryptionDeclarations"), ("PATCH", "builds/b-0"), ("PATCH", "appInfos/n-next"),
        ("PATCH", "apps/" + m.APP_ID), ("DELETE", "apps/" + m.APP_ID), ("POST", "userInvitations"), ("DELETE", "users/u"), ("POST", "customerReviewResponses"),
        ("DELETE", "reviewSubmissions/s"), ("DELETE", "reviewSubmissionItems/x"), ("PATCH", "reviewSubmissionItems/x"), ("POST", "endUserLicenseAgreements"),
        ("PUT", "apps/" + m.APP_ID), ("HEAD", "apps/" + m.APP_ID))

    def opened(self, mode):
        """An Apple whose mode has opened its writes and knows every part of 1.4.42, as in the middle of a run."""
        apple = m.Apple(lambda: HIDDEN + "-token")
        with mock.patch.object(m, "WANTED", self.file):
            wanted = m.Wanted(self.file)
            files = m.Files(wanted, NOTE)
        for kind, id in (("appStoreVersions", "v-42"), ("appStoreVersionLocalizations", "t-0v-42"), ("appInfoLocalizations", "l-0n-next"), ("appStoreReviewDetails", "d-v-42"),
                         ("builds", "b-0"), ("appAssetLibraries", "lib"), ("appAssetLibraryImages", "i"), ("appAssetLibraryPlacements", "p"), ("reviewSubmissions", "s"),
                         ("appStoreVersionPhasedReleases", "f-v-42")):
            apple.mine({"type": kind, "id": id})
        for kind, id in (("appStoreVersions", "v-40"), ("appStoreVersionLocalizations", "t-0v-40"), ("appInfoLocalizations", "l-0n-live"), ("appStoreReviewDetails", "d-v-40"),
                         ("builds", "b-2"), ("appAssetLibraryImages", "other"), ("appAssetLibraryPlacements", "on-sale"), ("reviewSubmissions", "mac"), ("subscriptions", "q"),
                         ("appStoreVersionPhasedReleases", "f-v-40")):
            apple.part({"type": kind, "id": id})
        apple.writes = m.writes_of(mode, wanted, files, (PAD, PHONE))
        return apple

    def test_a_request_that_is_refused_here_is_not_told_as_sent(self):
        apple, out = self.opened("release"), io.StringIO()
        with mock.patch.object(m, "send", self.apple), contextlib.redirect_stdout(out), self.assertRaises(m.Refused):
            apple.write("release", lambda: True, "POST", "appStoreVersionReleaseRequests", None, {"appStoreVersion": ("appStoreVersions", "v-40")}, tell=True)
        self.assertEqual((out.getvalue(), self.apple.requests), ("", []))

    def test_what_each_mode_writes(self):
        self.assertEqual([m.writes_of(mode) for mode in ("plan", "checksum", "complete", "")], [{}] * 4)
        self.assertEqual({shape for shape in m.writes_of("release")}, {("POST", "appStoreVersionReleaseRequests")})
        self.assertEqual([{shape for shape in m.writes_of(mode)} for mode in ("pause", "go-on")], [{("PATCH", "appStoreVersionPhasedReleases/ID")}] * 2)
        self.assertEqual({shape for shape in m.writes_of("send")}, {("POST", "reviewSubmissions"), ("POST", "reviewSubmissionItems"), ("PATCH", "reviewSubmissions/ID")})
        apple = self.opened("fill")
        fill, apple.writes = apple.writes, {}
        self.assertEqual(len(fill), 13)
        for method, shape in [*fill, *(shape for mode in WRITING[1:] for shape in m.writes_of(mode))]:
            with mock.patch.object(m, "send", self.apple), self.assertRaisesRegex(m.Refused, "this run does not write that"):
                apple.call(method, shape.replace("ID", "v-42"), None, {"data": {}} if method != "DELETE" else None)
        self.assertEqual((self.apple.requests, apple.sent), ([], []))

    def test_what_no_mode_writes(self):
        for mode in (*WRITING, "plan"):
            apple = self.opened(mode)
            with mock.patch.object(m, "send", self.apple):
                for method, path in self.FORBIDDEN:
                    kind, id = path.split("/")[0], path.split("/")[-1]
                    with self.subTest(mode=mode, method=method, path=path), self.assertRaises(m.Refused):
                        apple.call(method, path, None, {"data": {"type": kind, "id": id, "attributes": {"releaseType": "MANUAL"}}} if method in ("POST", "PATCH", "PUT") else None)
                for method in ("POST", "PATCH", "DELETE"):  # not even where it may read, and not without data
                    with self.subTest(method=method), self.assertRaises(m.Refused):
                        apple.call(method, "apps/%s/appStoreVersions" % m.APP_ID)
                with self.assertRaises(m.Refused):
                    apple.call("GET", "apps/" + m.APP_ID, None, {"data": {}})
            self.assertEqual((self.apple.requests, apple.sent), ([], []))

    def test_what_fill_may_write_it_writes_with_our_values_only(self):
        """Each write that fill needs, and what is one step beside it."""
        def body(method, path, values, **links):
            return m.body_of(method, path, values, links)
        version, texts = ("appStoreVersions", "v-42"), ("appStoreVersionLocalizations", "t-0v-42")
        made = {"platform": "IOS", "versionString": "1.4.42", "releaseType": "MANUAL"}
        picture = {"fileName": "01-connect.png", "fileSize": len(SHOT["ipad-13", "01-connect.png"]), "category": "APP_SCREENSHOTS_AND_PREVIEWS",
                   "referenceName": in_library("ipad-13", "01-connect.png", SHOT["ipad-13", "01-connect.png"])}
        spot, review = {"placementType": "APP_SCREENSHOT", "placementGroup": PHONE}, {"notes": NOTE, "contactEmail": "admin@birdo.app"}
        build = {"data": {"type": "builds", "id": "b-0"}}
        right = {
            ("POST", "appStoreVersions"): body("POST", "appStoreVersions", made, app=("apps", m.APP_ID)),
            ("PATCH", "appStoreVersions/v-42"): body("PATCH", "appStoreVersions/v-42", {"releaseType": "MANUAL"}),
            ("PATCH", "appStoreVersions/v-42/relationships/build"): build,
            ("PATCH", "appStoreVersionLocalizations/t-0v-42"): body("PATCH", "appStoreVersionLocalizations/t-0v-42", {"whatsNew": TEXTS["whatsNew"], "keywords": TEXTS["keywords"]}),
            ("PATCH", "appInfoLocalizations/l-0n-next"): body("PATCH", "appInfoLocalizations/l-0n-next", {"subtitle": TEXTS["subtitle"]}),
            ("POST", "appStoreVersionPhasedReleases"): body("POST", "appStoreVersionPhasedReleases", {"phasedReleaseState": "INACTIVE"}, appStoreVersion=version),
            ("PATCH", "appStoreReviewDetails/d-v-42"): body("PATCH", "appStoreReviewDetails/d-v-42", {"notes": NOTE}),
            ("POST", "appStoreReviewDetails"): body("POST", "appStoreReviewDetails", review, appStoreVersion=version),
            ("POST", "appAssetLibraryImages"): body("POST", "appAssetLibraryImages", picture, assetLibrary=("appAssetLibraries", "lib")),
            ("PATCH", "appAssetLibraryImages/i"): body("PATCH", "appAssetLibraryImages/i", {"uploaded": True}),
            ("POST", "appAssetLibraryPlacements"): body("POST", "appAssetLibraryPlacements", spot, image=("appAssetLibraryImages", "i"), appStoreVersionLocalization=texts),
            ("POST", "appAssetLibraryPlacementOrderingRequests"): body(
                "POST", "appAssetLibraryPlacementOrderingRequests", {"placementGroup": PHONE}, orderedPlacements=("appAssetLibraryPlacements", ["p"]), appStoreVersionLocalization=texts),
        }

        def beside(path, values=None, links=None, more=None):
            """The body with other values, other relationships, or something more."""
            data = copy.deepcopy(next(b for (_, p), b in right.items() if p == path))["data"]
            data.update({"attributes": values} if values is not None else {}, **({"relationships": m.body_of("POST", "", None, links)["data"]["relationships"]} if links else {}))
            return {"data": data, **(more or {})}
        info, texts_at, detail = "appInfoLocalizations/l-0n-next", "appStoreVersionLocalizations/t-0v-42", "appStoreReviewDetails/d-v-42"
        wrong = [
            ("POST", "appStoreVersions", beside("appStoreVersions", {"platform": "IOS", "versionString": "1.4.42"})),  # without "release by hand"
            *(("POST", "appStoreVersions", beside("appStoreVersions", {**made, k: v})) for k, v in (
                ("platform", "MAC_OS"), ("versionString", "1.4.43"), ("releaseType", "AFTER_APPROVAL"), ("copyright", "x"), ("earliestReleaseDate", None))),
            ("POST", "appStoreVersions", beside("appStoreVersions", None, {"app": ("apps", "1")})),
            *(("PATCH", "appStoreVersions/v-42", beside("appStoreVersions/v-42", v)) for v in (
                {"releaseType": "AFTER_APPROVAL"}, {"releaseType": "SCHEDULED"}, {"earliestReleaseDate": "2026-12-28"}, {"versionString": "1.4.42"}, {"downloadable": False}, {})),
            ("PATCH", "appStoreVersions/v-42", {"data": {"type": "appStoreVersions", "id": "v-40", "attributes": {"releaseType": "MANUAL"}}}),
            ("PATCH", "appStoreVersions/v-42/relationships/build", {"data": {"type": "builds", "id": "b-2"}}),  # 10442
            ("PATCH", "appStoreVersions/v-42/relationships/build", {"data": None and {} or {"type": "builds", "id": "b-0", "more": 1}}),
            ("PATCH", "appStoreVersions/v-40/relationships/build", build),
            *(("PATCH", texts_at, beside(texts_at, v)) for v in (
                {"whatsNew": "x"}, {"whatsNew": TEXTS["keywords"]}, {"supportUrl": "x"}, {"whatsNew": TEXTS["whatsNew"], "marketingUrl": "x"}, {"whatsNew": None}, {"subtitle": TEXTS["subtitle"]})),
            ("PATCH", "appStoreVersionLocalizations/t-0v-40", {"data": {**beside(texts_at)["data"], "id": "t-0v-40"}}),
            # The subtitle: another attribute, the name beside it, another text, another language, and the record on sale.
            *(("PATCH", info, beside(info, v)) for v in (
                {"name": TEXTS["name"]}, {"subtitle": TEXTS["subtitle"], "name": TEXTS["name"]}, {"subtitle": "x"}, {"privacyPolicyUrl": "https://birdo.app/privacy"})),
            ("PATCH", "appInfoLocalizations/l-1n-next", {"data": {**beside(info)["data"], "id": "l-1n-next"}}),
            ("PATCH", "appInfoLocalizations/l-0n-live", {"data": {**beside(info)["data"], "id": "l-0n-live"}}),
            *(("POST", "appStoreVersionPhasedReleases", beside("appStoreVersionPhasedReleases", v)) for v in ({"phasedReleaseState": "ACTIVE"}, {"phasedReleaseState": "COMPLETE"}, {})),
            ("POST", "appStoreVersionPhasedReleases", beside("appStoreVersionPhasedReleases", None, {"appStoreVersion": ("appStoreVersions", "v-40")})),
            *(("PATCH", detail, beside(detail, v)) for v in (
                {"notes": OLD_NOTE}, {"contactEmail": "x@example.com"}, {"contactPhone": "1"}, {"notes": NOTE, "contactLastName": "x"}, {"demoAccountName": "x"},
                {"demoAccountPassword": "x"}, {"demoAccountRequired": False})),
            ("PATCH", "appStoreReviewDetails/d-v-40", {"data": {**beside(detail)["data"], "id": "d-v-40"}}),
            ("POST", "appStoreReviewDetails", beside("appStoreReviewDetails", {"notes": NOTE})),
            *(("POST", "appAssetLibraryImages", beside("appAssetLibraryImages", {**picture, k: v})) for k, v in (("fileName", "x.png"), ("fileSize", 1), ("category", "CREATIVE_ASSETS"))),
            *(("PATCH", "appAssetLibraryImages/i", beside("appAssetLibraryImages/i", v)) for v in ({"uploaded": 1}, {"uploaded": False}, {"archived": True}, {"uploaded": True, "archived": True})),
            ("PATCH", "appAssetLibraryImages/other", {"data": {**beside("appAssetLibraryImages/i")["data"], "id": "other"}}),
            *(("POST", "appAssetLibraryPlacements", beside("appAssetLibraryPlacements", v)) for v in ({**spot, "placementType": "APP_PREVIEW"}, {**spot, "placementGroup": OLD_PHONE})),
            *(("POST", "appAssetLibraryPlacements", beside("appAssetLibraryPlacements", None, {"image": ("appAssetLibraryImages", i), "appStoreVersionLocalization": (k, t)})) for i, k, t in (
                ("other", *texts), ("i", "appStoreVersionLocalizations", "t-0v-40"), ("i", "appCustomProductPageLocalizations", "t-0v-42"))),
            ("POST", "appAssetLibraryPlacements", beside("appAssetLibraryPlacements", None, {"image": ("appAssetLibraryPlacements", "p"), "appStoreVersionLocalization": texts})),
            ("POST", "appAssetLibraryPlacementOrderingRequests", beside("appAssetLibraryPlacementOrderingRequests", None, {
                "orderedPlacements": ("appAssetLibraryPlacements", ["p", "on-sale"]), "appStoreVersionLocalization": texts})),
            *((method, path, {**b, "included": []}) for (method, path), b in right.items()),
            *((method, path, {"data": {**b["data"], "type": "apps"}}) for (method, path), b in right.items()),
            *((method, path, {"data": {**b["data"], "relationships": {"app": {"data": {"type": "apps", "id": m.APP_ID}}}}}) for (method, path), b in right.items() if path != "appStoreVersions"),
            ("DELETE", "appAssetLibraryPlacements/p", None),  # one of ours, but nobody has named it as an old one
            ("DELETE", "appAssetLibraryPlacements/on-sale", None),
        ]
        apple = self.opened("fill")
        for (method, path), data in right.items():
            with self.subTest(method=method, path=path):
                m.permit(method, path, {}, data, apple.seen, apple.own, apple.writes)
                with self.assertRaises(m.Refused):  # a write takes no parameters
                    m.permit(method, path, {"limit": 1}, data, apple.seen, apple.own, apple.writes)
        with mock.patch.object(m, "send", self.apple):
            for method, path, data in wrong:
                with self.subTest(method=method, path=path, data=data), self.assertRaises(m.Refused):
                    apple.call(method, path, None, data)
            self.assertEqual((self.apple.requests, apple.sent), ([], []))
            apple.own["old pictures"] = {"p"}
            m.permit("DELETE", "appAssetLibraryPlacements/p", {}, None, apple.seen, apple.own, apple.writes)
            with self.assertRaises(m.Refused):
                apple.call("DELETE", "appAssetLibraryPlacements/p", None, {"data": {}})

    def test_what_send_may_write(self):
        apple = self.opened("send")
        made, held = m.body_of("POST", "reviewSubmissions", {"platform": "IOS"}, {"app": ("apps", m.APP_ID)}), ("reviewSubmissions", "s")
        inside = m.body_of("POST", "reviewSubmissionItems", None, {"reviewSubmission": held, "appStoreVersion": ("appStoreVersions", "v-42")})
        for method, path, data in (("POST", "reviewSubmissions", made), ("POST", "reviewSubmissionItems", inside),
                                   ("PATCH", "reviewSubmissions/s", m.body_of("PATCH", "reviewSubmissions/s", {"submitted": True}, None))):
            m.permit(method, path, {}, data, apple.seen, apple.own, apple.writes)
        with mock.patch.object(m, "send", self.apple):
            for method, path, values, links in (
                    ("POST", "reviewSubmissions", {"platform": "MAC_OS"}, {"app": ("apps", m.APP_ID)}), ("POST", "reviewSubmissions", None, {"app": ("apps", m.APP_ID)}),
                    ("POST", "reviewSubmissionItems", None, {"reviewSubmission": held, "appStoreVersion": ("appStoreVersions", "v-40")}),
                    ("POST", "reviewSubmissionItems", None, {"reviewSubmission": held, "subscriptionVersion": ("subscriptions", "q")}),
                    ("POST", "reviewSubmissionItems", None, {"reviewSubmission": ("reviewSubmissions", "mac"), "appStoreVersion": ("appStoreVersions", "v-42")}),
                    ("PATCH", "reviewSubmissions/s", {"canceled": True}, None), ("PATCH", "reviewSubmissions/s", {"submitted": False}, None),
                    ("PATCH", "reviewSubmissions/s", {"submitted": True, "canceled": False}, None), ("PATCH", "reviewSubmissions/mac", {"submitted": True}, None),
                    ("PATCH", "appStoreVersions/v-42", {"releaseType": "MANUAL"}, None)):
                with self.subTest(method=method, path=path, values=values), self.assertRaises(m.Refused):
                    apple.call(method, path, None, m.body_of(method, path, values, links))
        self.assertEqual((self.apple.requests, apple.sent), ([], []))

    def test_what_release_pause_and_go_on_may_write(self):
        """One request each: to release this one version, and for its slow release one word, which is never the one that ends it early."""
        ours, slow = ("appStoreVersions", "v-42"), "appStoreVersionPhasedReleases/f-v-42"
        right = {"release": ("POST", "appStoreVersionReleaseRequests", None, {"appStoreVersion": ours}), "pause": ("PATCH", slow, {"phasedReleaseState": "PAUSED"}, None),
                 "go-on": ("PATCH", slow, {"phasedReleaseState": "ACTIVE"}, None)}
        wrong = [("POST", "appStoreVersionReleaseRequests", None, {"appStoreVersion": ("appStoreVersions", "v-40")}), ("POST", "appStoreVersionReleaseRequests", None, None),
                 ("POST", "appStoreVersionReleaseRequests", {"releaseType": "MANUAL"}, {"appStoreVersion": ours}), ("POST", "appStoreVersionReleaseRequests", None, {"app": ("apps", m.APP_ID)}),
                 *(("PATCH", slow, {"phasedReleaseState": state}, None) for state in ("COMPLETE", "INACTIVE", None)), ("PATCH", slow, None, None),
                 ("PATCH", slow, {"phasedReleaseState": "PAUSED", "totalPauseDuration": 0}, None), ("PATCH", slow, {"phasedReleaseState": "PAUSED"}, {"appStoreVersion": ours}),
                 *(("PATCH", "appStoreVersionPhasedReleases/f-v-40", {"phasedReleaseState": state}, None) for state in ("PAUSED", "ACTIVE")),
                 ("DELETE", slow, None, None), ("POST", "appStoreVersionPhasedReleases", {"phasedReleaseState": "INACTIVE"}, {"appStoreVersion": ours})]
        for mode, one in right.items():
            apple = self.opened(mode)
            m.permit(*one[:2], {}, m.body_of(*one), apple.seen, apple.own, apple.writes)
            with mock.patch.object(m, "send", self.apple):
                for method, path, values, links in wrong + [other for name, other in right.items() if name != mode]:
                    with self.subTest(mode=mode, method=method, path=path, values=values), self.assertRaises(m.Refused):
                        apple.call(method, path, None, m.body_of(method, path, values, links) if method != "DELETE" else None)
            self.assertEqual((self.apple.requests, apple.sent), ([], []))

    def test_the_same_write_a_second_time(self):
        apple = self.opened("fill")
        data = m.body_of("PATCH", "appStoreVersions/v-42", {"releaseType": "MANUAL"}, None)
        for answer in ((200, b""), (500, b"{}"), OSError()):
            apple.sent.clear()
            with mock.patch.object(m, "send", mock.Mock(side_effect=[answer])) as sender:
                with contextlib.suppress(m.AppleError, OSError):
                    apple.call("PATCH", "appStoreVersions/v-42", None, data)
                with self.assertRaisesRegex(m.Refused, "the same write of appStoreVersions a second time"):
                    apple.call("PATCH", "appStoreVersions/v-42", None, data)
            self.assertEqual((sender.call_count, len(apple.sent)), (1, 1))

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
        for id in ("v/../x", "v?x=1", "v x", "", "v\n", ".", "..", "..."):
            with self.subTest(id=id), self.assertRaises(m.Stop):
                apple.part({"type": "appStoreVersions", "id": id})

    def test_what_was_named_has_to_be_what_is_wanted(self):
        for version, build in (("1.4.42", "10442"), ("1.4.41", "10443"), ("1.4.42", ""), ("1.4.42\n", "10443"), ("1.4", "10443"), ("$(x)", "10443"), ("1.4.42", "010443")):
            # pause and go-on are for the version on sale, so there it is Apple that knows the right one: WhatPauseAndGoOnDo.
            for mode in ("plan", "checksum", "fill", "send", "release", *(() if (version, build) in (("1.4.42", "10442"), ("1.4.41", "10443")) else ("pause", "go-on"))):
                with self.subTest(version=version, build=build, mode=mode):
                    code, out = self.run_it(mode, version, build)
                    self.assertEqual(code, 1)
                    self.assertTrue(out.startswith("::error::") and out.endswith("Nothing was changed%s\n" % (AGAIN if mode == "pause" else "")), out)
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
        for mode in ("password", "complete", "release-to-all", "resume", "remove", "apply", "submit", ""):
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
                     {**PAGE, "reviewNote": HIDDEN}, {**PAGE, "afterRefusalOf": True}, {**PAGE, "afterRefusalOf": "4f7e"}, {**PAGE, "language": "../en"}, {**PAGE, "pictures": {"ipad-13": shots["ipad-13"]}}, {**PAGE, "pictures": {**shots, "ipad-13": []}},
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
                self.assertRegex(out, r"(?m)^  COULD NOT BE READ  %s: App Store Connect answered HTTP 500 UNEXPECTED_ERROR UNKNOWN_CODE for " % title)
                self.assertGreater(len(self.lines(out)), 25, out)
                for step, reasons in self.held_up(out).items():
                    self.assertIn(title + ": COULD NOT BE READ", reasons, step)
                self.assertTrue(re.search(r"^::error::could not be read: .*\b%s\b.*\. Nothing was changed\n\Z" % title, out, re.M), out)
                self.assertNotIn("everything else was read", out)

    def test_what_apple_says_in_an_error(self):
        for status, code, said in (
                (403, "FORBIDDEN.REQUIRED_AGREEMENTS_MISSING_OR_EXPIRED", "Only the account's owner can accept one"),
                (403, "FORBIDDEN_ERROR", "The key may not do this, and it is not given more rights for it"), (401, "NOT_AUTHORIZED", "HTTP 401 NOT_AUTHORIZED for %s. The key was not accepted"),
                *((409, code, "HTTP 409 %s for" % code) for code in ("STATE_ERROR.ENTITY_STATE_INVALID", "ENTITY_ERROR.ATTRIBUTE.INVALID.TOO_LONG", "NOT_FOUND",
                                                                    "STATE_ERROR.SOMETHING_NEW.APP_IPAD_PRO_3GEN_129", "FORBIDDEN")),
                *((409, code, "HTTP 409 UNKNOWN_CODE for") for code in (
                    "STATE_ERROR. " + HIDDEN, "STATE_ERROR.a_word", "A_WORD.with@example", "STATE_ERROR.", "_STATE", "A_CODE\n", "A_CODE\nA_CODE", "PIN_1234", "A1_CODE", "A_" + 119 * "B")),
                (409, "A_" + 118 * "B", "HTTP 409 A_BBB"), (400, HIDDEN, "HTTP 400 UNKNOWN_CODE for"), (302, "", "HTTP 302 for"),
                (400, {HIDDEN: 1}, "HTTP 400 UNKNOWN_CODE for"), (400, [HIDDEN], "HTTP 400 UNKNOWN_CODE for"), (400, 7, "HTTP 400 UNKNOWN_CODE for")):
            for path in ("apps/" + m.APP_ID, "builds"):  # what ends the run, and what does not
                self.apple = FakeApple()
                self.apple.fail = {path: (status, json.dumps({"errors": [{"code": code, "detail": HIDDEN}]}).encode())}
                result, out = self.run_it()
                with self.subTest(status=status, path=path):
                    self.assertEqual(result, 1)
                    self.assertIn(said.replace("%s", path.split("/")[-1]), out)
        self.apple = FakeApple()
        self.apple.fail = {"builds": (400, json.dumps({"errors": [{"code": "PARAMETER_ERROR.INVALID", "source": {"parameter": p}} for p in ("filter[app]", HIDDEN)]}).encode())}
        self.assertIn("HTTP 400 PARAMETER_ERROR.INVALID filter[app] PARAMETER_ERROR.INVALID UNKNOWN_CODE for builds", self.run_it()[1])

    def test_the_reason_that_hangs_in_an_error(self):
        """Apple's own words for a refused submission are "check associated errors". Those stand below the address of the thing they
        are about. Of them, too, only the code and the field are told, each pair once."""
        def error(code, **more):
            return {"id": HIDDEN, "status": "409", "code": code, "title": HIDDEN, "detail": HIDDEN, **more}
        text = error("ENTITY_ERROR.ATTRIBUTE.REQUIRED", source={"pointer": "/data/attributes/whatsNew"})
        first = "STATE_ERROR.ENTITY_STATE_INVALID"
        for hanging, said in (
                ({"/v1/appStoreVersions/" + HIDDEN: [error("STATE_ERROR.NOT_READY"), text], "/v1/apps/" + HIDDEN: [text, error(HIDDEN, source={"pointer": "/data/" + HIDDEN})]},
                 " STATE_ERROR.NOT_READY ENTITY_ERROR.ATTRIBUTE.REQUIRED whatsNew UNKNOWN_CODE UNKNOWN_CODE"),
                ({HIDDEN: [error("A_B", meta={"associatedErrors": {HIDDEN: [error("C_D")]}})]}, " A_B C_D"),
                ({HIDDEN: [error("A_B"), HIDDEN, error("C_D")]}, " A_B"), ({HIDDEN: HIDDEN}, ""), ({HIDDEN: None}, ""), ([HIDDEN], ""), (HIDDEN, ""), (None, ""),
                ({HIDDEN: [error("A_B%d" % n) for n in range(20)]}, "".join(" A_B%d" % n for n in range(9)))):
            self.apple = FakeApple()
            self.apple.runs = [run(7, "fill 1.4.42 (10443) " + sha(self.page)[:12])]
            self.apple.trouble[with_id(HANDED_IN[-1])] = False, (409, json.dumps({"errors": [error(first, meta={"associatedErrors": hanging})]}).encode())
            with self.subTest(hanging=hanging):
                code, out = self.run_it("send")
                self.assertEqual((code, self.shapes()), (1, HANDED_IN), out)
                self.assertIn("::error::handed in: App Store Connect answered HTTP 409 %s%s for reviewSubmissions, and it does not show when read again. " % (first, said), out)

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
        only_fill = {"apps/ID/assetLibrary", "appAssetLibraries/ID/images", "appAssetLibraryImages/ID"}
        for shape in m.READS:
            place, mode = shape.replace("ID", "[^/]+"), "fill" if shape in only_fill else "plan"
            for status in (200, 403):
                for body in odd:
                    self.apple = FakeApple()
                    self.apple.submissions.append(["IOS", "READY_FOR_REVIEW", []])
                    if mode == "fill":
                        self.apple.pictures.pop()
                    answer, seen = self.apple.__call__, []

                    def send(method, url, headers, data, place=place, status=status, body=body, answer=answer, seen=seen):
                        if method == "GET" and re.fullmatch("/v[12]/" + place, urlsplit(url).path):
                            seen.append(url)
                            return status, body
                        return answer(method, url, headers, data)
                    with self.subTest(place=place, status=status, body=body):
                        code, out = self.run_it(mode, send=send)
                        self.assertTrue(seen, "nothing asked for this")
                        # Of a promoted purchase it only counts that there is one.
                        self.assertEqual(code, 0 if (status, body) == (200, odd[3]) and place.endswith("/promotedPurchase") else 1, out)

    def test_an_answer_that_says_not_now(self):
        """A read is asked up to three times, and no write is."""
        for status, tries in ((429, 3), (500, 3), (502, 3), (503, 3), (504, 3), (403, 1), (409, 1), (501, 1)):
            for answers in ([(status, b"{}")] * tries, [(status, b"{}"), (200, b'{"data": {}}')]):
                self.slept.clear()
                with mock.patch.object(m, "send", mock.Mock(side_effect=answers)) as sender, mock.patch.object(m.time, "sleep", self.slept.append):
                    with self.subTest(status=status, answers=len(answers)), contextlib.suppress(m.AppleError):
                        m.Apple(lambda: "t").call("GET", "apps/" + m.APP_ID)
                    self.assertEqual((sender.call_count, self.slept), (min(tries, len(answers)), [5, 20][:min(tries, len(answers)) - 1]))
        for answers, right in (([ConnectionResetError(), TimeoutError(), (200, b'{"data": {}}')], True), ([OSError()] * 3, False)):
            with mock.patch.object(m, "send", mock.Mock(side_effect=answers)) as sender, mock.patch.object(m.time, "sleep", lambda s: None):
                with contextlib.nullcontext() if right else self.assertRaises(OSError):
                    m.Apple(lambda: "t").call("GET", "apps/" + m.APP_ID)
                self.assertEqual(sender.call_count, 3)

    def test_half_a_list(self):
        for kind, title in (("appStoreVersions", None), ("territoryAvailabilities", "Countries"), ("reviewSubmissions", "Submissions to App Review")):
            self.apple = FakeApple()
            self.apple.cut = kind
            self.apple.submissions.append(["IOS", "WAITING_FOR_REVIEW", []])
            code, out = self.run_it()
            with self.subTest(kind=kind):
                self.assertEqual(code, 1)
                self.assertIn("Apple's list %s is not whole, or does not say so" % kind, out)
                self.assertTrue(title is None or title + ": COULD NOT BE READ" in out)

    def test_whether_a_list_is_whole(self):
        """Without a next page and without the number of all, a list counts only if its last page has room left."""
        row, path = {"type": "reviewSubmissions", "id": "s", "attributes": {}}, "apps/%s/reviewSubmissions" % m.APP_ID
        for paging, right in (({"total": 1, "limit": 1}, True), ({"total": 2, "limit": 200}, False), ({"total": 0, "limit": 200}, False), ({"limit": 200}, True), ({"limit": 2}, True),
                              ({"limit": 1}, False), ({}, False), (None, False), ({"limit": "200"}, False), ({"limit": 200, "nextCursor": "x"}, False)):
            answer = {"data": [row], "links": {}, **({} if paging is None else {"meta": {"paging": paging}})}
            with self.subTest(paging=paging), mock.patch.object(m, "send", lambda *a: (200, json.dumps(answer).encode())):
                with contextlib.nullcontext() if right else self.assertRaisesRegex(m.Stop, "is not whole, or does not say so"):
                    self.assertEqual(m.Apple(lambda: "t").listed(path)[0], [row])

    def test_the_same_next_page_again(self):
        def pages(*cursors):
            return [(200, json.dumps({"data": [], "links": {"next": "https://x/?cursor=" + c}}).encode()) for c in cursors]
        for cursors, asked in ((("a", "a"), 2), (("a", "b", "a"), 3)):
            with mock.patch.object(m, "send", mock.Mock(side_effect=pages(*cursors, *"cdefgh"))) as sender, self.assertRaisesRegex(m.Stop, "names the same next page again"):
                m.Apple(lambda: "t").listed("apps/%s/reviewSubmissions" % m.APP_ID)
            self.assertEqual(sender.call_count, asked)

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


NEW_VERSION = ["POST appStoreVersions", "PATCH appStoreVersionLocalizations", "PATCH appInfoLocalizations", "PATCH appStoreReviewDetails",
               "PATCH appStoreVersions/relationships/build", "POST appStoreVersionPhasedReleases"]
ONE_PICTURE = ["POST appAssetLibraryImages", "PUT upload", "PUT upload", "PATCH appAssetLibraryImages"]
FILLED = NEW_VERSION + 3 * ONE_PICTURE + 3 * ["POST appAssetLibraryPlacements"] + 4 * ["DELETE appAssetLibraryPlacements"]
HANDED_IN = ["POST reviewSubmissions", "POST reviewSubmissionItems", "PATCH reviewSubmissions"]
# What Apple can answer to a write, and what the log says of it.
TROUBLE = (((409, b'{"errors": [{"code": "STATE_ERROR", "detail": "HIDDEN"}]}'), "HTTP 409 STATE_ERROR"), ((429, b""), "HTTP 429"),
           ((500, b"<HIDDEN>"), "HTTP 500"), (ConnectionResetError(HIDDEN), "ConnectionResetError in line "))


def with_id(shape):
    """'PATCH a/b' as the made-up Apple names it: ('PATCH', 'a/ID/b')."""
    method, path = shape.split(" ")
    first, *more = path.split("/")
    return method, "/".join([first] + ["ID"] * (method != "POST") + more)


class WritingCase(Case):
    def nothing_yet(self):
        """1.4.42 is not there. 1.4.40 is on sale, with an older page and four older pictures."""
        a = self.apple = FakeApple()
        for some in (a.versions, a.texts, a.details, a.version_build, a.phased, a.shown):
            some.pop("v-42")
        a.infos.pop("n-next"), a.names.pop("n-next")
        a.old_list = {"APP_IPHONE_67": [5, 6], "APP_IPHONE_55": [7], "APP_IPAD_PRO_3GEN_129": [8]}
        return a

    def as_wanted(self):
        """The whole page of 1.4.42, looked at without the script."""
        a = self.apple
        version, detail = a.versions["v-42"], a.details["v-42"]
        self.assertEqual((version["releaseType"], version["earliestReleaseDate"], a.version_build["v-42"], a.phased["v-42"]), ("MANUAL", None, "10443", "INACTIVE"))
        self.assertEqual([{name: text[name] for name in WRITTEN} for text in a.texts["v-42"]], [{name: TEXTS[name] for name in WRITTEN}])
        self.assertEqual((a.names["n-next"][0]["subtitle"], detail["notes"], detail["contactEmail"]), (TEXTS["subtitle"], NOTE, "admin@birdo.app"))
        self.assertEqual([(p[0], p[1], p[2]["fileName"], p[2]["fileSize"]) for p in sorted(a.shown["v-42"], key=lambda p: p[1] != PHONE)],
                         [("APP_SCREENSHOT", group, f, len(SHOT[screen, f])) for screen, group in (("iphone-6.9", PHONE), ("ipad-13", PAD)) for f in SHOTS[screen]])

    def stops(self, saying, mode="fill", **how):
        """A run that has to end red without one write."""
        code, out = self.run_it(mode, **how)
        self.assertEqual((code, self.new), (1, []), out)
        self.assertIn(saying, out)
        return out

    def next_run(self, before, conclusion="success"):
        """The run that has ended stands in GitHub's list now, and the next one is a new run."""
        number = int(self.env["GITHUB_RUN_NUMBER"])
        self.apple.runs.append(run(number, before + " 1.4.42 (10443) " + ("" if before == "plan" else sha(self.page)[:12]), conclusion=conclusion))
        self.env["GITHUB_RUN_NUMBER"] = str(number + 1)

    def held(self, changes, mode, ending):
        """Each change by itself holds up the mode: red, and not one write."""
        for change in changes:
            self.setUp()
            change(self.apple)
            with self.subTest(change=changes.index(change)):
                out = self.stops("::error::%s: " % ending, mode)
                self.assertNotEqual(self.held_up(out)[{"fill": "a filling", "send": "a hand-in", "release": "a release"}[mode]], [])


class WhatFillDoes(WritingCase):
    def test_everything_from_nothing(self):
        a, made, real = self.nothing_yet(), [], m.Apple
        with mock.patch.object(m, "Apple", lambda *args: made.append(real(*args)) or made[0]):
            code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (0, FILLED), out)
        self.as_wanted()
        # What it may write to never held anything of the version on sale, and in the end it may write nothing.
        on_sale = {"v-40", "t-0v-40", *(id_of("p", p) for p in a.shown["v-40"])}
        self.assertTrue(on_sale <= {id for ids in made[0].seen.values() for id in ids})
        self.assertFalse(on_sale & {id for ids in made[0].own.values() for id in ids})
        self.assertEqual((len(made), made[0].writes), (1, {}))
        self.assertEqual(self.to_fill_in(out), ["nothing"])
        self.assertEqual(self.held_up(out)["a hand-in"], [])
        self.assertTrue(out.endswith("fill: everything that it fills in is there, read back. Writes sent: %d.\n" % len(FILLED)), out)
        self.assertEqual(len(re.findall("(?m)^  WRITTEN  ", out)), len(FILLED) - 3 * 3)  # a picture in the library is one line for four writes
        self.assertIn("  WRITTEN  whatsNew, promotionalText, description, keywords\n", out)
        self.assertIn("  WRITTEN  an old picture off the page, GROUP_OLD_PHONE\n", out)
        # Once more: it is all there, so nothing is written.
        self.assertEqual((self.run_it("fill")[0], self.new), (0, []))

    def test_each_difference_is_one_write(self):
        """Only what differs is written, with nothing beside it."""
        texts, extra = {name: TEXTS[name] for name in WRITTEN}, {"fileName": "x.png", "fileSize": 9}

        def text(**some):
            return lambda a: a.texts["v-42"][0].update(some)

        def detail(**some):
            return lambda a: a.details["v-42"].update(some)
        for change, *writes in (
                (lambda a: None,),
                (lambda a: a.versions["v-42"].update(releaseType="AFTER_APPROVAL"), "PATCH appStoreVersions", {"releaseType": "MANUAL"}),
                (lambda a: a.versions["v-42"].update(earliestReleaseDate="2026-12-31"), "PATCH appStoreVersions", {"releaseType": "MANUAL", "earliestReleaseDate": None}),
                *((text(**{name: None}), "PATCH appStoreVersionLocalizations", {name: texts[name]}) for name in WRITTEN),
                (text(whatsNew="x", keywords="x"), "PATCH appStoreVersionLocalizations", {"whatsNew": texts["whatsNew"], "keywords": texts["keywords"]}),
                (lambda a: a.names["n-next"][0].update(subtitle=None), "PATCH appInfoLocalizations", {"subtitle": TEXTS["subtitle"]}),
                (detail(notes=OLD_NOTE), "PATCH appStoreReviewDetails", {"notes": NOTE}),
                (detail(contactEmail="x@example.com"), "PATCH appStoreReviewDetails", {"contactEmail": "admin@birdo.app"}),
                (detail(notes=None, contactEmail=None), "PATCH appStoreReviewDetails", {"notes": NOTE, "contactEmail": "admin@birdo.app"}),
                (lambda a: a.details.update({"v-42": None}), "POST appStoreReviewDetails", {"notes": NOTE, "contactEmail": "admin@birdo.app"}),
                (lambda a: a.version_build.update({"v-42": None}), "PATCH appStoreVersions/relationships/build", "b-0"),
                (lambda a: a.version_build.update({"v-42": "10442"}), "PATCH appStoreVersions/relationships/build", "b-0"),
                (lambda a: a.phased.update({"v-42": None}), "POST appStoreVersionPhasedReleases", {"phasedReleaseState": "INACTIVE"}),
                (lambda a: a.pictures.insert(0, a.pictures.pop(1)), "POST appAssetLibraryPlacementOrderingRequests", {"placementGroup": PHONE}),
                (lambda a: a.pictures.append(["APP_SCREENSHOT", PHONE, extra]), "DELETE appAssetLibraryPlacements", None),
                (lambda a: a.pictures.append(["APP_SCREENSHOT", OLD_PHONE, extra]), "DELETE appAssetLibraryPlacements", None),
                (lambda a: a.pictures.append(list(a.pictures[2])), "DELETE appAssetLibraryPlacements", None)):  # ours, but twice
            self.setUp()
            change(self.apple)
            self.apple.mirror()
            with self.subTest(writes=writes):
                code, out = self.run_it("fill")
                self.assertEqual((code, self.shapes(), [what for _, _, what in self.new]), (0, writes[:1], writes[1:]), out)
                self.as_wanted()

    def test_a_missing_picture(self):
        """It is uploaded, or taken from the library if it is there and finished. The other pictures stay."""
        self.apple.pictures.pop(1)
        code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (0, ONE_PICTURE + ["POST appAssetLibraryPlacements"]), out)
        _, _, made = self.new[0]
        self.assertEqual(made, {"fileName": "02-locations.png", "fileSize": len(SHOT["iphone-6.9", "02-locations.png"]), "category": "APP_SCREENSHOTS_AND_PREVIEWS",
                                "referenceName": in_library("iphone-6.9", "02-locations.png", SHOT["iphone-6.9", "02-locations.png"])})
        self.as_wanted()
        for state, writes in (("PREPARE_FOR_SUBMISSION", []), ("COMPLETE", []), ("UPLOAD_COMPLETE", []), *((state, ONE_PICTURE) for state in ("AWAITING_UPLOAD", "FAILED", "REJECTED", "ARCHIVED"))):
            self.setUp()
            self.apple.pictures.pop(1)
            self.apple.library = [{**made, "fileSize": 1, "state": "COMPLETE"}, {**made, "referenceName": HIDDEN, "state": "COMPLETE"},
                                  {**made, "state": state, "specId": "spec " + PHONE}]
            with self.subTest(state=state):
                code, out = self.run_it("fill")
                self.assertEqual((code, self.shapes()), (0, writes + ["POST appAssetLibraryPlacements"]), out)
                self.assertEqual(self.apple.pictures[2][2] is self.apple.library[2], not writes)
                self.as_wanted()

    def test_what_holds_it_up(self):
        self.held([
            *(lambda a, state=state: a.versions["v-42"].update(appVersionState=state) for state in (
                "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "PENDING_DEVELOPER_RELEASE", "PENDING_APPLE_RELEASE", "REPLACED_WITH_NEW_VERSION",
                "PROCESSING_FOR_DISTRIBUTION", "INVALID_BINARY", "WAITING_FOR_EXPORT_COMPLIANCE", "REJECTED", "METADATA_REJECTED", None)),
            lambda a: a.versions["v-9"].update(appVersionState="PREPARE_FOR_SUBMISSION"),
            lambda a: a.texts["v-42"].append({"locale": "fr-FR"}),
            lambda a: a.texts["v-42"][0].update(locale="fr-FR"),
            lambda a: a.texts["v-42"].clear(),
            lambda a: a.names["n-next"][0].update(name="Another"),
            lambda a: a.old_videos.update(IPHONE_67=[7]),
            lambda a: a.pictures.append(["APP_PREVIEW", PHONE, {}]),
            lambda a: a.phased.update({"v-42": "ACTIVE"}),
            lambda a: a.phased.update({"v-42": "PAUSED"}),
            lambda a: a.builds[0][3].update(processingState="PROCESSING"),
            lambda a: a.builds[0][3].update(expired=True),
            lambda a: a.builds[0][3].update(usesNonExemptEncryption=None),
            lambda a: a.builds.pop(0)], "fill", "not filled in")
        for part, answer in (("subscriptionGroups", (500, b"{}")), ("appAvailabilityV2", (403, b"{}")), ("appInfos", OSError(HIDDEN)), ("reviewSubmissions", (200, b"[]"))):
            self.setUp()
            self.apple.details["v-42"]["notes"] = OLD_NOTE
            self.apple.fail[part] = answer
            self.stops("COULD NOT BE READ")
        # The same looks again when the version was made, for Apple fills it with what the one before had.
        self.nothing_yet().after["POST", "appStoreVersions"] = lambda a: a.texts["v-42"].append({"locale": "fr-FR"})
        code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (1, NEW_VERSION[:1]), out)
        self.assertIn("::error::the version was made, but it is not filled in: one language: SECOND LANGUAGE", out)

    def test_what_it_leaves(self):
        """Pictures for iMessage and the watch are not what it knows. It says so, and they hold up the hand-in."""
        self.apple.pictures += [["IMESSAGE_APP_SCREENSHOT", PHONE, {}], ["APP_SCREENSHOT", "GROUP_WATCH", {}]]
        code, out = self.run_it("fill")
        self.assertEqual((code, self.new, len(self.apple.pictures)), (0, [], 5), out)
        self.assertEqual(self.held_up(out)["a hand-in"], ["pictures that fill leaves: THERE, NOT WANTED"])

    def test_the_subtitle_is_written_in_one_place_only(self):
        """In the record in preparation, looked up again after the version was made. Never in the one that is on sale."""
        a = self.nothing_yet()
        a.names["n-live"][0]["subtitle"] = "x"
        self.assertEqual(self.run_it("fill")[0], 0)
        self.assertEqual([path for _, path, _ in self.new if path.startswith("appInfo")], ["appInfoLocalizations/l-0n-next"])
        self.assertEqual((a.names["n-live"][0]["subtitle"], a.names["n-next"][0]["subtitle"]), ("x", TEXTS["subtitle"]))
        # Each language has its own. Ours is neither the first nor the only one here.
        self.setUp()
        self.apple.names["n-next"][0]["subtitle"] = "x"
        self.apple.names["n-next"].insert(0, {"locale": "de-DE", "name": HIDDEN, "subtitle": "x"})
        self.assertEqual(self.run_it("fill")[0], 0)
        self.assertEqual(self.new, [("PATCH", "appInfoLocalizations/l-1n-next", {"subtitle": TEXTS["subtitle"]})])
        # While our version is not there, nothing at all is noted as ours, not even a record that the Mac's version has in preparation.
        self.setUp()
        del self.apple.versions["v-42"]
        with mock.patch.object(m, "send", self.apple), contextlib.redirect_stdout(io.StringIO()):
            apple = m.Apple(lambda: HIDDEN + "-token")
            page, lines = m.look(apple, m.Wanted(self.file))
        self.assertEqual((page.subtitle_id, apple.own, len(lines) > 40), (None, {"apps": {m.APP_ID}}, True))
        # Without exactly one record in preparation all else is written, and the run ends red.
        for change in (lambda a: a.infos.pop("n-next"), lambda a: a.infos.update({"n-next": "WAITING_FOR_REVIEW"}), lambda a: a.infos.update({"n-next": "REJECTED"}),
                       lambda a: (a.infos.update({"n-0": "PREPARE_FOR_SUBMISSION"}), a.names.update({"n-0": copy.deepcopy(a.names["n-live"])}))):
            self.setUp()
            self.apple.names["n-next"][0]["subtitle"] = "x"
            self.apple.texts["v-42"][0]["keywords"] = "x"
            change(self.apple)
            code, out = self.run_it("fill")
            self.assertEqual((code, self.shapes()), (1, ["PATCH appStoreVersionLocalizations"]), out)
            self.assertIn("  NOT WRITTEN  subtitle: there is no App Information of ours in preparation, and that of the version on sale is not changed\n", out)
            self.assertIn("::error::not as wanted after the filling: subtitle. ", out)

    def test_after_a_refusal(self):
        """Only with a new page.json that names the refused one."""
        for state in ("REJECTED", "METADATA_REJECTED"):
            self.setUp()
            self.apple.versions["v-42"]["appVersionState"] = state
            self.apple.texts["v-42"][0]["whatsNew"] = "x"
            self.stops("::error::not filled in: version 1.4.42: " + state)
            self.write({**PAGE, "afterRefusalOf": sha(json.dumps(PAGE))})
            sent = run(5, "send 1.4.42 (10443) " + sha(json.dumps(PAGE))[:12], 30)
            self.apple.runs.append({**sent, "display_title": "send 1.4.42 (10443) " + sha(self.page)[:12]})
            self.stops("::error::this page.json was handed in before, and Apple refused the version. It takes a new one")
            self.apple.runs[-1] = {**self.apple.runs[-1], "run_attempt": 2}  # it was in a send all the same
            self.stops("::error::this page.json was handed in before, and Apple refused the version. It takes a new one")
            self.apple.runs[-1:] = [sent, {**self.apple.runs[-1], "head_branch": "other"}]  # that one was no send
            code, out = self.run_it("fill")
            self.assertEqual((code, self.shapes()), (0, ["PATCH appStoreVersionLocalizations"]), out)
            self.as_wanted()
        # For any other state it opens nothing.
        self.apple.versions["v-42"]["appVersionState"] = "IN_REVIEW"
        self.stops("::error::not filled in: version 1.4.42: IN_REVIEW")


class WhatFillIsGiven(WritingCase):
    """Looked at before Apple is asked anything."""

    def stops(self, saying, mode="fill", **how):
        out = super().stops(saying, mode, **how)
        self.assertEqual(self.apple.requests, [])
        return out

    def test_the_note(self):
        """With or without its last line end, which gh cuts off. What is written always has the sum in page.json."""
        self.apple.details["v-42"]["notes"] = OLD_NOTE
        self.env["ASC_REVIEW_NOTE"] = NOTE
        self.assertEqual((self.run_it("fill")[0], self.apple.details["v-42"]["notes"]), (0, NOTE))
        for note in (NOTE + "\n", NOTE[:-2], NOTE.replace("\n", "\r\n"), " " + NOTE, NOTE[:-1] + "\r", OLD_NOTE, TEXTS["whatsNew"], "\ud800"):
            self.setUp()
            with self.subTest(note=note):
                self.env["ASC_REVIEW_NOTE"] = "x"
                with mock.patch.object(m.os.environ, "pop", lambda *a, note=note: note):
                    self.stops("::error::ASC_REVIEW_NOTE is not the note that page.json names")
        for missing in ({"ASC_REVIEW_NOTE": ""}, None):
            self.setUp()
            self.env.update(missing) if missing else self.env.pop("ASC_REVIEW_NOTE")
            self.stops("::error::ASC_REVIEW_NOTE is not set")

    def test_the_note_leaves_the_environment(self):
        left = []
        with mock.patch.object(m, "run_before", lambda *a: left.append(os.environ.get("ASC_REVIEW_NOTE"))):
            self.run_it("fill")
        self.assertEqual(left, [None])

    def test_the_sum_of_page_json(self):
        for mode in ("fill", "send"):
            for page in ("", sha(self.page)[:11], sha(self.page), sha(self.page)[:12].upper() + " ", "0" * 12, sha(self.page)[1:13]):
                self.stops("::error::--page has to be the first 12 characters of the sha256 of page.json", mode, page=page)

    def test_the_texts_and_the_pictures(self):
        for name in m.LIMITS:
            self.setUp()
            self.put(name + ".txt", (TEXTS[name] + ".\n").encode())
            self.stops("::error::%s.txt is not the text that page.json names" % name)
            os.remove(os.path.join(self.folder, "en-GB", name + ".txt"))
            self.stops("::error::FileNotFoundError in line ")
        for (screen, file), data in SHOT.items():
            self.setUp()
            for other in (data[:-1] + b"x", data + b"x"):
                self.put(screen + "/" + file, other)
                self.stops("::error::%s/%s is not the picture that page.json names" % (screen, file))

    def test_texts_that_are_too_long(self):
        for name, limit in (("whatsNew", 4000), ("promotionalText", 170), ("description", 4000), ("keywords", 100), ("subtitle", 30)):
            for text, right in (("\u00e9" * limit, True), ("x" * (limit + 1), False)):
                self.setUp()
                page = copy.deepcopy(PAGE)
                next(t for t in page["texts"] if t["field"] == name)["sha256"] = sha(text + "\n")
                self.write(page)
                self.put(name + ".txt", (text + "\n").encode())
                if not right:
                    self.stops("::error::%s.txt has more than %d characters" % (name, limit))
                    continue
                self.assertEqual(self.run_it("fill")[0], 0)
                self.assertEqual((self.apple.texts["v-42"][0].get(name) or self.apple.names["n-next"][0][name]), text)

    def other_picture(self, data):
        page = copy.deepcopy(PAGE)
        page["pictures"]["iphone-6.9"][0].update(bytes=len(data), sha256=sha(data))
        self.write(page)
        self.put("iphone-6.9/01-connect.png", data)

    def test_pictures_that_apple_does_not_take(self):
        self.other_picture(png(*SIZES["iphone-6.9"], colour=6))
        self.stops("::error::iphone-6.9/01-connect.png can be seen through, which Apple refuses")
        for size in ((26, 12), (12, 25), SIZES["ipad-13"]):  # another screen's size is not this one's
            self.setUp()
            self.other_picture(png(*size))
            WritingCase.stops(self, "::error::Apple's table takes no picture of %dx%d for iphone-6.9" % size)

    def test_more_pictures_than_there_is_room_for(self):
        """Old and new stand side by side for a while, so both have to fit."""
        self.nothing_yet().most = 4
        self.assertEqual(self.run_it("fill")[0], 0)
        for made in (False, True):
            a = self.nothing_yet()
            a.most = 3
            if made:  # already too many before the version is made
                WritingCase.stops(self, "::error::old and new pictures for iphone-6.9 together are more than the 3 that Apple takes")
        self.setUp()
        self.apple.most = 2  # ours are there and need no more room
        self.assertEqual((self.run_it("fill")[0], self.new), (0, []))

    def test_what_ran_before(self):
        """What writes starts right after a green plan, send also right after a green fill, and only on a green fill of this page.json."""
        page = " " + sha(self.page)[:12]
        this = "1.4.42 (10443)"
        plan, fill, sent = "plan %s" % this, "fill %s%s" % (this, page), "send %s%s" % (this, page)
        plans, fills = "::error::the run before this one was not a green plan of the last 24 hours", "::error::the run before this one was not a green plan or fill of the last 24 hours"
        no_fill, late = "::error::there was no green fill of this page.json in the last 24 hours", "::error::GitHub's list does not name the run before this one. Start plan first. "
        for mode, runs, saying in (
                ("fill", [run(7, plan)], None), ("fill", [run(7, plan + page)], None), ("fill", [run(6, fill, conclusion="failure"), run(7, plan)], None),
                ("fill", [run(7, plan, 23.9)], None), ("fill", [run(7, plan), run(8, fill, conclusion=None, status="in_progress"), run(9, fill, conclusion=None, status="queued")], None),
                ("fill", [run(7, plan), run(9, "fill", branch="other")], None),
                *((mode, [run(7, plan)], None) for mode in ("release", "go-on")),
                *((mode, [before], plans) for mode in ("release", "go-on") for before in (
                    run(7, plan, 24.1), run(7, plan, conclusion="failure"), run(7, fill), run(7, sent), run(7, plan.replace("plan", mode) + page), run(7, plan, attempt=2))),
                *((mode, runs, late) for mode in ("fill", "send", "release", "go-on") for runs in ([], [run(6, plan)], [run(6, plan), run(8, plan)], [run(5, fill), run(6, plan), run(9, plan)])),
                *(("fill", [run(7, plan, conclusion=conclusion)], plans) for conclusion in ("skipped", "timed_out", "neutral", "action_required", "stale", "startup_failure", None)),
                ("fill", [run(7, plan, attempt=2)], plans), ("send", [run(5, fill, 5, attempt=2), run(7, plan)], no_fill),
                ("fill", [run(6, plan), run(7, "fill", branch="other", conclusion="skipped")], plans),  # that was no run of ours, but nobody has looked since
                ("fill", [run(7, plan, 24.1)], plans), ("fill", [run(7, plan, conclusion="failure")], plans),
                ("fill", [run(7, plan, conclusion="cancelled")], plans), ("fill", [run(7, plan, conclusion=None, status="in_progress")], plans),
                ("fill", [run(6, plan), run(7, fill, conclusion="failure")], plans), ("fill", [run(6, plan), run(7, fill)], plans), ("fill", [run(6, plan), run(7, sent)], plans),
                ("fill", [run(6, plan), run(7, "plan 1.4.41 (10443)")], plans), ("fill", [run(7, "plan 1.4.42 (10442)")], plans), ("fill", [run(7, "explan " + this)], plans),
                ("fill", [run(7, plan, branch="other")], plans), ("fill", [run(7, plan, event="push")], plans), ("fill", [run(8, plan)], late), ("fill", [run(9, plan)], late),
                ("send", [run(7, fill)], None), ("send", [run(5, fill, 5), run(7, plan)], None), ("send", [run(7, plan), run(5, fill, 5)], None),
                ("send", [run(4, fill, 20), run(5, fill, 5, "failure"), run(7, plan)], None),
                ("send", [run(7, plan)], no_fill), ("send", [run(5, fill, 24.1), run(7, plan)], no_fill), ("send", [run(5, fill, 1, "failure"), run(7, plan)], no_fill),
                ("send", [run(5, "fill %s %s" % (this, "0" * 12)), run(7, plan)], no_fill), ("send", [run(5, "fill " + this), run(7, plan)], no_fill),
                ("send", [run(6, fill), run(7, fill, conclusion="failure")], fills), ("send", [run(6, fill), run(7, sent, conclusion="failure")], fills),
                ("send", [run(6, fill), run(7, sent)], fills), ("send", [run(7, "fill %s %s" % (this, "0" * 12))], fills), ("send", [run(7, fill, 24.1)], fills)):
            self.apple = FakeApple()
            if mode == "release":
                self.apple.versions["v-42"]["appVersionState"] = "PENDING_DEVELOPER_RELEASE"
            elif mode == "go-on":
                self.apple.on_sale("PAUSED")
            self.apple.runs = runs
            with self.subTest(mode=mode, runs=[(r["run_number"], r["display_title"], r["conclusion"]) for r in runs]):
                if saying:
                    self.stops(saying, mode)
                else:
                    code, out = self.run_it(mode)
                    self.assertEqual(code, 0, out)

    def test_the_fill_of_another_commit_counts(self):
        """A repair of the script between fill and send does not cost a second fill: what counts is the sum of page.json in the title."""
        self.env["GITHUB_SHA"] = "c" * 40
        title = "1.4.42 (10443) " + sha(self.page)[:12]
        for runs in ([run(7, "fill " + title)], [run(5, "fill " + title, 5), run(7, "plan 1.4.42 (10443)")]):
            self.apple = FakeApple()
            self.apple.runs = [{**one, "head_sha": sign * 40} for one, sign in zip(runs, "ab")]
            code, out = self.run_it("send")
            self.assertEqual((code, self.shapes()), (0, HANDED_IN), out)

    def test_without_githubs_list(self):
        modes = [mode for mode in WRITING if mode != "pause"]
        for change in ({"GITHUB_RUN_NUMBER": ""}, {"GITHUB_TOKEN": ""}, {"GITHUB_RUN_NUMBER": "x8"}):
            for mode in modes:
                self.setUp()
                self.env.update(change)
                self.stops("::error::%s is only started as a run of the workflow" % mode, mode)
        self.setUp()
        for answer, saying in (((403, b"{}"), "GitHub's list of the runs before this one could not be read: HTTP 403"), ((200, b"{}"), "KeyError in line "),
                               ((200, HIDDEN.encode()), "JSONDecodeError in line ")):
            for mode in modes:
                self.apple.fail["github"] = answer
                self.stops("::error::" + saying, mode)


class WhatIsDoneByHalf(WritingCase):
    def test_trouble_at_every_write_of_fill(self):
        """Apple's error does not say whether the write was done, so fill looks. If it was, fill goes on. If not, it stops and never writes
        it again. After a plan the next fill makes the page whole, from whatever was left."""
        for shape in dict.fromkeys(FILLED + ["POST appStoreReviewDetails", "PATCH appStoreVersions", "POST appAssetLibraryPlacementOrderingRequests"]):
            for happens in (True, False):
                # Or Apple says yes and has done nothing. For the bytes of a picture that is a case of its own, below.
                nothing = (200, b'{"data": {}}'), "KeyError in line " if shape == "POST appAssetLibraryImages" else "Apple took it"
                for answer, saying in TROUBLE + (() if happens or shape == "PUT upload" else (nothing,)):
                    a = self.nothing_yet()
                    if shape == "POST appStoreReviewDetails":
                        a.after["POST", "appStoreVersions"] = lambda a: a.details.update({"v-42": None})
                    if shape == "PATCH appStoreVersions":
                        a.after["POST", "appStoreVersions"] = lambda a: a.versions["v-42"].update(releaseType="SCHEDULED")
                    if shape == "POST appAssetLibraryPlacementOrderingRequests":
                        a.after["DELETE", "appAssetLibraryPlacements/ID"] = lambda a: a.shown["v-42"].sort(key=lambda p: str(p[2]["fileName"]), reverse=True)
                    a.trouble[with_id(shape)] = happens, answer
                    with self.subTest(shape=shape, happens=happens, answer=answer):
                        code, out = self.run_it("fill")
                        self.assertEqual(a.trouble, {}, "this write was not reached")
                        # The address for the bytes stands only in the answer. A lost answer is no reason to begin again.
                        upload = shape in ("POST appAssetLibraryImages", "PUT upload")
                        if happens and not upload:
                            self.assertEqual(code, 0, out)
                            self.assertRegex(out, r"  WRITTEN  .*\. The answer was an error \(.*%s.*\), but read again it is there\n" % re.escape(saying))
                            continue
                        self.assertEqual((code, self.shapes()[-1]), (1, shape), out)
                        if not upload:
                            self.assertRegex(out, r"::error::.*: .*%s.*, and it does not show when read again\. It is not sent a second time" % re.escape(saying))
                        else:
                            self.assertIn(saying.replace(" STATE_ERROR", "") if shape == "PUT upload" else saying, out)
                        there = [(p[1], p[2]["fileSize"] < 9) for p in a.shown.get("v-42", ())]  # the group, and whether it is an old one
                        if "DELETE appAssetLibraryPlacements" not in self.shapes() and there:
                            self.assertEqual(len([old for _, old in there if old]), 4, "an old picture is gone")
                        # Between the first new picture and the last old one it says what stands there now.
                        now = "THE SET OF PICTURES IS NOT WHOLE. On the page now: iphone-6.9: %d new, %d old; ipad-13: %d new, %d old; other sizes: %d. " % tuple(
                            there.count(one) for one in ((PHONE, False), (PHONE, True), (PAD, False), (PAD, True), (OLD_PHONE, True)))
                        between = shape in ("POST appAssetLibraryPlacements", "DELETE appAssetLibraryPlacements", "POST appAssetLibraryPlacementOrderingRequests")
                        self.assertEqual((now in out, "NOT WHOLE" in out), (between, between), out)
                        a.after.clear()
                        # Whatever was left: it cannot be handed in, not even if somebody took this fill for a green one.
                        a.runs = [run(7, "fill 1.4.42 (10443) " + sha(self.page)[:12])]
                        self.stops("::error::not handed in: ", "send")
                        a.runs = FakeApple().runs
                        self.assertEqual(self.run_it()[0], 0)
                        code, out = self.run_it("fill")
                        self.assertEqual(code, 0, out)
                        self.as_wanted()

    def test_an_upload_that_lost_bytes(self):
        """Apple said yes to bytes it does not have, and later says that the picture cannot be used."""
        a = self.nothing_yet()
        a.trouble["PUT", "upload/ID"] = False, (200, b"")
        code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (1, NEW_VERSION + 3 * ONE_PICTURE), out)
        self.assertIn("::error::Apple could not use iphone-6.9/01-connect.png: FAILED (BYTES_MISSING). ", out)
        self.assertEqual(len(a.shown["v-42"]), 4)
        code, out = self.run_it("fill")  # the other two are in the library
        self.assertEqual((code, self.shapes()), (0, ONE_PICTURE + FILLED[-7:]), out)
        self.as_wanted()

    def test_pictures_that_are_not_finished(self):
        """No new picture is put on the page and no old one leaves it before Apple has finished all new ones, for their own screen."""
        for change, saying in ((lambda a: setattr(a, "finished_after", 10 ** 9), "::error::Apple has not finished the uploaded pictures after 5 minutes, and none was put on the page: "
                                "iphone-6.9/01-connect.png; iphone-6.9/02-locations.png; ipad-13/01-connect.png. "),
                               (lambda a: a.after.update({("PATCH", "appAssetLibraryImages/ID"): lambda a: a.library[-1].update(specId="spec " + OLD_PHONE)}),
                                "::error::Apple does not take iphone-6.9/01-connect.png for this screen. ")):
            self.slept.clear()
            change(self.nothing_yet())
            code, out = self.run_it("fill")
            self.assertEqual((code, self.shapes()), (1, NEW_VERSION + 3 * ONE_PICTURE), out)
            self.assertIn(saying, out)
            self.assertEqual(len(self.apple.shown["v-42"]), 4)
        self.setUp()
        self.nothing_yet().finished_after = 10 ** 9
        self.run_it("fill")
        self.assertEqual(self.slept, [5] * 60)
        # The same at their place on the page, before an old one leaves it.
        self.nothing_yet().placed_after = 10 ** 9
        code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (1, FILLED[:-6]), out)
        self.assertIn("::error::after 5 minutes Apple has not finished the new picture iphone-6.9/01-connect.png, and no old one was removed: "
                      "library PREPARE_FOR_SUBMISSION 1, place ASSET_PROCESSING 1. THE SET OF PICTURES IS NOT WHOLE. "
                      "On the page now: iphone-6.9: 1 new, 2 old; ipad-13: 0 new, 1 old; other sizes: 1. Writes sent before this: %d. " % (len(FILLED) - 6), out)

    def test_where_the_bytes_go(self):
        half = len(SHOT["iphone-6.9", "01-connect.png"]) // 2
        for ask, saying in (({"url": "https://store-1.blobstore.apple.com.example.com/x"}, "to somewhere else than Apple"), ({"url": "https://notapple.com/x"}, "to somewhere else than Apple"),
                            ({"url": "http://store-1.blobstore.apple.com/x"}, "to somewhere else than Apple"), ({"url": "https://apple.com@example.com/x"}, "to somewhere else than Apple"),
                            ({"method": "POST"}, "to somewhere else than Apple"), ({"offset": 0}, "once and whole"), ({"length": half}, "once and whole"), ({"length": 0}, "once and whole"),
                            ({"offset": 1}, "once and whole"), ({"length": -1}, "once and whole"), ({"length": 10 ** 6}, "once and whole")):
            a = self.nothing_yet()
            a.ask = ask
            with self.subTest(ask=ask):
                code, out = self.run_it("fill")
                self.assertEqual((code, self.shapes()), (1, NEW_VERSION + ONE_PICTURE[:1]), out)
                self.assertIn(saying, out)
        right = [{"method": "PUT", "url": "https://a.apple.com/x", "offset": 0, "length": 4}, {"method": "PUT", "url": "https://a.apple.com/x", "offset": 4, "length": 3}]
        m.permit_upload(right, 7)
        for steps, size in ((right, 6), (right, 8), (right[:1], 7), (right[1:], 7), (right + right[1:], 7), ([], 7), (right + right[1:], 10)):
            with self.subTest(steps=steps, size=size), self.assertRaises(m.Stop):
                m.permit_upload(steps, size)

    def test_an_old_picture_of_the_version_on_sale(self):
        """Should Apple show the same entry on both pages, nothing is laid beside it, and nothing is removed."""
        def as_page_of_1_4_40(a, answer=None):
            a.fail["v-40/appStoreVersionLocalizations"] = answer or (200, json.dumps(a.listing({}, [item("appStoreVersionLocalizations", "t-0v-42", {"locale": "en-GB"})])).encode())
        for change, saying in ((lambda a: a.shown["v-42"].__setitem__(0, a.shown["v-40"][0]), "a picture of this version belongs to the version on sale, too, so no picture was touched"),
                               (as_page_of_1_4_40, "a picture of this version belongs to the version on sale, too, so no picture was touched"),
                               (lambda a: as_page_of_1_4_40(a, (500, b"")), "HTTP 500")):
            a = self.nothing_yet()
            a.after["POST", "appStoreVersions"] = change
            code, out = self.run_it("fill")
            self.assertEqual((code, self.shapes()), (1, NEW_VERSION), out)
            self.assertIn(saying, out.split("::error::")[1])
            self.assertNotIn("NOT WHOLE", out)
        # Asked once more before the first old one is removed.
        a = self.nothing_yet()
        a.after["POST", "appAssetLibraryPlacements"] = as_page_of_1_4_40
        code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (1, FILLED[:-4]), out)
        self.assertIn("::error::an old picture belongs to the version on sale, too, so none is removed", out)

    def test_a_new_picture_that_vanishes(self):
        """What was seen on the page a moment ago is looked at once more, and all of it before an old picture leaves."""
        real = m.placements
        for times, saying in ((1, "::error::after 5 minutes Apple has not finished the new picture ipad-13/01-connect.png, and no old one was removed: there is none"),
                              (2, "::error::not all new pictures stand on the page and are finished, so no old one is removed")):
            for gone in (True, False):
                a, seen = self.nothing_yet(), []

                def without_the_last(apple, texts_id):
                    rows = real(apple, texts_id)
                    seen.append(len(rows))
                    if seen.count(7) <= times or len(rows) != 7:
                        return rows
                    return rows[:-1] if gone else rows[:-1] + [rows[-1]._replace(state="PENDING")]
                with mock.patch.object(m, "placements", without_the_last):
                    code, out = self.run_it("fill")
                self.assertEqual((code, self.shapes()), (1, FILLED[:-4]), out)
                self.assertIn(saying if gone or times == 2 else "::error::after 5 minutes Apple has not finished the new picture ipad-13/01-connect.png", out)
                self.assertEqual(len(a.shown["v-42"]), 7)

    def test_a_page_that_changes_while_it_is_filled(self):
        """The last look decides, not the writes that went well."""
        a = self.nothing_yet()
        a.after["DELETE", "appAssetLibraryPlacements/ID"] = lambda a: a.texts["v-42"][0].update(whatsNew="x")
        code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (1, FILLED), out)
        self.assertIn("::error::not as wanted after the filling: whatsNew. ", out)
        a = self.nothing_yet()
        a.after["DELETE", "appAssetLibraryPlacements/ID"] = lambda a: a.fail.update(appAvailabilityV2=(500, b""))
        code, out = self.run_it("fill")
        self.assertEqual(code, 1, out)
        self.assertIn("::error::not as wanted after the filling: Countries. ", out)


FINISHED = ("ACTIVE", "PARENT_PREPARE_FOR_SUBMISSION", "PARENT_READY_FOR_REVIEW", "PARENT_WAITING_FOR_REVIEW", "PARENT_IN_REVIEW", "PARENT_APPROVED")
# What the log says of a word that is none of these. The first two mean "wait".
ODD = {"ASSET_PROCESSING": "ASSET_PROCESSING", "PENDING": "PENDING", "INACTIVE": "INACTIVE", "INVALID": "INVALID", "FAILED": "FAILED", "PARENT_REMOVED": "PARENT_REMOVED",
       "PARENT_": "PARENT_", "SOMETHING_NEW": "SOMETHING_NEW", "active": "UNKNOWN", HIDDEN + " text": "UNKNOWN", "": "NO STATE", None: "NO STATE"}


class WhatAppleSaysOfAPicture(WritingCase):
    """Its place on the page has a word of its own, and Apple gives some that its documentation does not have."""

    def test_the_version_on_sale_in_plan(self):
        for word, shown in {**{w: w for w in FINISHED}, **ODD}.items():
            self.nothing_yet().words["v-40", False] = word
            with self.subTest(word=word):
                code, out = self.run_it()
                self.assertEqual(code, 0, out)
                self.assertIn("  DIFFERENT          pictures iphone-6.9: 2 there, 2 wanted; not as wanted: size, file name, sum%s; library APPROVED 2, place %s 2\n" % (
                    "" if word in FINISHED else ", finished at Apple", shown), out)

    def test_the_reasons_that_it_gives(self):
        """Its codes, never its sentence."""
        a = self.apple
        a.reasons = [{"code": "IMAGE_TOO_DARK", "description": HIDDEN}, {"code": "A_SECOND_ONE"}, {"code": HIDDEN + " x"}, {"description": HIDDEN}, {"code": "A_SECOND_ONE"}]
        a.pictures[0][2].update(state="FAILED", stateDetails=[{"code": "NOT_READABLE", "description": HIDDEN}])
        _, out = self.run_it()
        self.assertIn("; library APPROVED 1, FAILED (NOT_READABLE) 1, place PARENT_PREPARE_FOR_SUBMISSION (A_SECOND_ONE, IMAGE_TOO_DARK, UNKNOWN) 2\n", out)
        # Apple tells them only if it is asked.
        for path, kind in (("appStoreVersionLocalizations/ID/placements", "Placements"), ("appStoreVersionLocalizations/ID/placements", "Images"), ("appAssetLibraryImages/ID", "Images")):
            self.assertIn("stateDetails", m.READS[path]["fields[appAssetLibrary%s]" % kind].split(","))

    def test_fill_with_the_words_that_mean_finished(self):
        """They need not be the same for the pictures that Apple took over and for the new ones."""
        for old in FINISHED:
            for new in ("ACTIVE", "PARENT_PREPARE_FOR_SUBMISSION"):
                self.nothing_yet().words.update({("v-42", False): old, ("v-42", True): new})
                with self.subTest(old=old, new=new):
                    code, out = self.run_it("fill")
                    self.assertEqual((code, self.shapes()), (0, FILLED), out)
                    self.as_wanted()

    def untouched(self, change, saying, waited):
        """fill writes everything else, and stops before the first picture. The next one goes on from there."""
        a = self.nothing_yet()
        a.after["POST", "appStoreVersions"] = change
        self.slept.clear()
        code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (1, NEW_VERSION), out)
        self.assertIn(saying + ". Writes sent before this: ", out)
        self.assertNotIn("NOT WHOLE", out)
        self.assertEqual(self.slept, [5] * 60 if waited else [])
        return a

    def test_the_pictures_that_apple_took_over(self):
        what = "the pictures that it took over from the version before, and no picture was touched: "
        for word, shown in ODD.items():
            waited = word in ("ASSET_PROCESSING", "PENDING")
            begin = "::error::after 5 minutes Apple has not finished " if waited else '::error::Apple says neither "finished" nor "wait" of '
            for some in ("all", "one"):
                def change(a):
                    a.words["v-42", False] = word if some == "all" else lambda p: word if p is a.shown["v-42"][2] else "ACTIVE"
                with self.subTest(word=word, some=some):
                    n = 4 if some == "all" else 1
                    a = self.untouched(change, begin + what + "library APPROVED %d, place %s %d" % (n, shown, n), waited)
                    self.assertEqual(len(a.shown["v-42"]), 4)
                    a.words.clear()
                    code, out = self.run_it("fill")
                    self.assertEqual((code, self.shapes()), (0, FILLED[len(NEW_VERSION):]), out)
                    self.as_wanted()
        self.untouched(lambda a: a.shown["v-42"].clear(), "::error::after 5 minutes Apple has not finished " + what + "there is none", True)
        for state, waited in (("REJECTED", False), ("ARCHIVED", False), (None, False), ("SOMETHING_NEW", False), ("UPLOAD_COMPLETE", True)):
            with self.subTest(library=state):
                self.untouched(lambda a: a.shown["v-42"][0].__setitem__(2, {**a.shown["v-42"][0][2], "state": state}), "library %s 1, place PARENT_PREPARE_FOR_SUBMISSION 1" % (
                    state or "NO STATE"), waited)

    def test_one_new_picture_at_most_beside_the_old_ones(self):
        """If the first new one does not get finished, no second one is laid, by this fill or a later one, and no old one goes."""
        for word, shown in ODD.items():
            waited = word in ("ASSET_PROCESSING", "PENDING")
            begin = "::error::after 5 minutes Apple has not finished " if waited else '::error::Apple says neither "finished" nor "wait" of '
            saying = begin + ("the new picture iphone-6.9/01-connect.png, and no old one was removed: library PREPARE_FOR_SUBMISSION 1, place %s 1. THE SET OF PICTURES IS NOT WHOLE. "
                              "On the page now: iphone-6.9: 1 new, 2 old; ipad-13: 0 new, 1 old; other sizes: 1. " % shown)
            a = self.nothing_yet()
            a.words["v-42", True] = word
            for writes in (FILLED[:-6], [], []):
                self.slept.clear()
                with self.subTest(word=word, writes=len(writes)):
                    code, out = self.run_it("fill")
                    self.assertEqual((code, self.shapes()), (1, writes), out)
                    self.assertIn(saying, out)
                    self.assertEqual(len(self.slept) >= 60, waited)
                    self.assertEqual(len(a.shown["v-42"]), 5)
                    a.runs = [run(7, "fill 1.4.42 (10443) " + sha(self.page)[:12])]  # as if it had been green
                    self.stops("::error::not handed in: ", "send")
                    a.runs = FakeApple().runs
            a.words.clear()
            code, out = self.run_it("fill")
            self.assertEqual((code, self.shapes()), (0, FILLED[-6:]), out)
            self.as_wanted()

    def test_a_new_picture_on_the_page_that_apple_takes_for_useless(self):
        """Then, too, no second one is laid."""
        a = self.nothing_yet()
        a.after["POST", "appAssetLibraryPlacements"] = lambda a: a.library[0].update(state="FAILED")
        for writes, saying in ((FILLED[:-6], "no old one was removed: library FAILED 1, place PARENT_PREPARE_FOR_SUBMISSION 1. "), ([], "Apple could not use iphone-6.9/01-connect.png: FAILED. ")):
            code, out = self.run_it("fill")
            self.assertEqual((code, self.shapes()), (1, writes), out)
            self.assertIn(saying, out)
            self.assertEqual(len(a.shown["v-42"]), 5)

    def test_a_later_new_picture(self):
        """Each one is looked at before the next is laid."""
        a = self.nothing_yet()
        a.words["v-42", True] = lambda p: "INVALID" if p[2]["fileName"] == "02-locations.png" else "ACTIVE"
        code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (1, FILLED[:-5]), out)
        self.assertIn("of the new picture iphone-6.9/02-locations.png, and no old one was removed: library PREPARE_FOR_SUBMISSION 1, place INVALID 1. ", out)

    def test_a_word_that_changes_in_time(self):
        for which in (False, True):
            a, asked = self.nothing_yet(), []

            def soon(p):
                asked.append(p)
                return "PENDING" if len(asked) < 60 else "ACTIVE"
            a.words["v-42", which] = soon
            self.slept.clear()
            with self.subTest(ours=which):
                code, out = self.run_it("fill")
                self.assertEqual((code, self.shapes()), (0, FILLED), out)
                self.assertTrue(0 < len(self.slept) < 60)
                self.as_wanted()

    def test_only_ours_are_left(self):
        """Then they are the ones to go by."""
        for word in ("INACTIVE", "ACTIVE"):
            self.setUp()
            a = self.apple
            a.pictures.pop()
            a.words["v-42", True] = lambda p: word if p is a.pictures[0] else "ACTIVE"
            code, out = self.run_it("fill")
            self.assertEqual((code, self.shapes()), (1, []) if word == "INACTIVE" else (0, ONE_PICTURE + ["POST appAssetLibraryPlacements"]), out)
            if word == "INACTIVE":
                self.assertIn("no picture was touched: library APPROVED 1, place INACTIVE 1. Nothing was changed", out)

    def test_a_picture_in_the_library_without_a_clear_state(self):
        """It is ours by its name and its size, so it is not uploaded a second time, whatever Apple says of its state."""
        p = PAGE["pictures"]["iphone-6.9"][1]
        for state, shown in (("SOMETHING_NEW", "SOMETHING_NEW"), (None, "NO STATE"), ("in review", "UNKNOWN")):
            self.setUp()
            self.apple.pictures.pop(1)
            self.apple.library = [{"referenceName": in_library("iphone-6.9", p["file"], SHOT["iphone-6.9", p["file"]]), "fileName": p["file"], "fileSize": p["bytes"],
                                   "state": state, "specId": "spec " + PHONE}]
            with self.subTest(state=state):
                self.stops("::error::Apple could not use iphone-6.9/02-locations.png: %s. " % shown)
                # The same if the list is silent, and the picture by itself is not.
                self.apple.library[0]["state"], self.apple.bare["images"] = "PREPARE_FOR_SUBMISSION", True
                code, out = self.run_it("fill")
                self.assertEqual((code, self.shapes()), (0, ["POST appAssetLibraryPlacements"]), out)
                self.as_wanted()

    def test_a_picture_of_ours_on_the_page_that_the_library_does_not_list(self):
        self.nothing_yet().words["v-42", True] = "INACTIVE"
        self.run_it("fill")
        self.apple.fail["lib/images"] = 200, json.dumps(self.apple.listing({}, [])).encode()
        code, out = self.run_it("fill")
        self.assertEqual((code, self.shapes()), (1, 2 * ONE_PICTURE), out)  # the first one stands on the page, the others are uploaded
        self.assertIn("On the page now: iphone-6.9: 1 new, 2 old; ", out)


class WhatSendDoes(WritingCase):
    def setUp(self):
        super().setUp()
        self.apple.runs = [run(7, "fill 1.4.42 (10443) " + sha(self.page)[:12])]

    def test_handing_in(self):
        code, out = self.run_it("send")
        self.assertEqual((code, self.shapes()), (0, HANDED_IN), out)
        self.assertEqual(self.apple.submissions[-1], ["IOS", "WAITING_FOR_REVIEW", ["v-42"]])
        self.assertEqual(self.new[2][2], {"submitted": True})
        self.assertTrue(out.endswith("\nApple's state now: version 1.4.42 (10443) is WAITING_FOR_REVIEW, its submission is WAITING_FOR_REVIEW.\n"
                                     "send: handed in to App Review.\n"), out)
        # A second start finds it handed in, and leaves it.
        self.stops("::error::not handed in: version 1.4.42: WAITING_FOR_REVIEW; ", "send")

    def test_apples_words_for_the_place_of_a_picture(self):
        for word, shown in {**{w: w for w in FINISHED}, **ODD}.items():
            self.setUp()
            self.apple.words["v-42", True] = lambda p: word if p is self.apple.pictures[0] else "ACTIVE"
            with self.subTest(word=word):
                code, out = self.run_it("send")
                self.assertEqual((code, self.shapes()), (0, HANDED_IN) if word in FINISHED else (1, []), out)
                states = ", ".join(sorted(["ACTIVE 1", shown + " 1"])) if word != "ACTIVE" else "ACTIVE 2"
                self.assertIn("pictures iphone-6.9: 2 there, 2 wanted%s; library APPROVED 2, place %s\n" % (
                    "" if word in FINISHED else "; not as wanted: finished at Apple", states), out)

    def test_other_words_once_the_version_is_in_the_submission(self):
        """The version is in the submission by then, so its pictures can have other states than in the first look."""
        for place, library, right in (("PARENT_READY_FOR_REVIEW", "READY_FOR_REVIEW", True), ("PENDING", "READY_FOR_REVIEW", False), ("PARENT_READY_FOR_REVIEW", "REJECTED", False)):
            self.setUp()

            def change(a):
                a.words["v-42", True] = place
                for p in a.pictures:
                    p[2]["state"] = library
            self.apple.after["POST", "reviewSubmissionItems"] = change
            with self.subTest(place=place, library=library):
                code, out = self.run_it("send")
                self.assertEqual((code, self.shapes()), (0, HANDED_IN) if right else (1, HANDED_IN[:2]), out)
                self.assertEqual("::error::not handed in: pictures iphone-6.9: DIFFERENT; pictures ipad-13: DIFFERENT. " in out, not right, out)

    def test_a_draft_that_is_there(self):
        for inside, writes in (([], HANDED_IN[1:]), (["v-42"], HANDED_IN[2:])):
            self.setUp()
            self.apple.submissions.append(["IOS", "READY_FOR_REVIEW", inside])
            code, out = self.run_it("send")
            self.assertEqual((code, self.shapes()), (0, writes), out)
        self.setUp()
        self.apple.submissions.append(["IOS", "READY_FOR_REVIEW", ["v-42"]])
        self.apple.versions["v-42"]["appVersionState"] = "READY_FOR_REVIEW"
        code, out = self.run_it("send")
        self.assertEqual((code, self.shapes()), (0, HANDED_IN[2:]), out)

    def holding_up(self):
        """Each of these by itself holds up a hand-in."""
        def of(what, **some):
            return lambda a: getattr(a, what)["v-42"].update(some)

        def text(**some):
            return lambda a: a.texts["v-42"][0].update(some)

        def name(**some):
            return lambda a: a.names["n-next"][0].update(some)

        def opened(*one):
            return lambda a: a.submissions.append(list(one))
        return [
            *(of("versions", appVersionState=state) for state in ("WAITING_FOR_REVIEW", "REJECTED", "METADATA_REJECTED", "PENDING_DEVELOPER_RELEASE", "READY_FOR_DISTRIBUTION")),
            of("versions", releaseType="AFTER_APPROVAL"), of("versions", releaseType="SCHEDULED"), of("versions", earliestReleaseDate="2026-12-31"), of("versions", copyright=None),
            lambda a: a.versions["v-9"].update(appVersionState="PREPARE_FOR_SUBMISSION"),
            *(text(**{n: "x"}) for n in WRITTEN), text(supportUrl=None), lambda a: a.texts["v-42"].append({"locale": "fr-FR"}),
            name(name="x"), name(subtitle="x"), name(privacyPolicyUrl=None),
            lambda a: a.pictures.pop(), lambda a: a.pictures.insert(0, a.pictures.pop(1)), lambda a: a.pictures.append(["APP_SCREENSHOT", OLD_PHONE, {}]),
            lambda a: a.pictures.append(["APP_SCREENSHOT", "GROUP_WATCH", {}]), lambda a: a.old_list.update(APP_IPHONE_55=[7]), lambda a: a.old_videos.update(IPHONE_67=[7]),
            lambda a: a.version_build.update({"v-42": "10442"}), lambda a: a.version_build.update({"v-42": None}),
            lambda a: a.phased.update({"v-42": None}), lambda a: a.phased.update({"v-42": "ACTIVE"}),
            lambda a: a.builds[0][3].update(processingState="PROCESSING"), lambda a: a.builds[0][3].update(usesNonExemptEncryption=None), lambda a: a.builds[0][3].update(expired=True),
            of("details", notes=OLD_NOTE), of("details", notes=None), of("details", contactEmail="x@example.com"), of("details", contactPhone=None), of("details", demoAccountRequired=False),
            of("details", demoAccountName=None),
            opened("IOS", "READY_FOR_REVIEW", ["v-40"]), opened("IOS", "READY_FOR_REVIEW", ["v-42", None]), opened("IOS", "IN_REVIEW", ["v-42"]),
            opened("MAC_OS", "READY_FOR_REVIEW", []), opened("MAC_OS", "IN_REVIEW", ["v-mac"]), opened("TV_OS", "READY_FOR_REVIEW", []), opened(HIDDEN, "READY_FOR_REVIEW", ["v-42"]),
            lambda a: a.submissions.extend([["IOS", "READY_FOR_REVIEW", []], ["IOS", "READY_FOR_REVIEW", []]]),
            lambda a: setattr(a, "new_countries", True), lambda a: setattr(a, "new_countries", None),
            lambda a: a.countries.update(FRA=[True, ["AVAILABLE"]]), lambda a: a.countries.update(JPN=[False, ["AVAILABLE"]]), lambda a: a.countries.pop("FRA"),
            lambda a: a.countries.update(JPN=[False, []]), lambda a: a.fail.update(appInfos=OSError(HIDDEN)),
        ]

    def test_what_holds_it_up(self):
        self.held(self.holding_up() + [lambda a: a.fail.update(subscriptionGroups=(403, b"{}"))], "send", "not handed in")
        self.setUp()
        del self.apple.versions["v-42"]
        self.stops("::error::not handed in: version 1.4.42: MISSING", "send")

    def test_the_same_when_the_version_is_in_the_submission_already(self):
        """What changes after the first look is seen in the last one, right before the version is submitted."""
        self.others = lambda: None  # here the test changes these things, during the run
        for number, change in enumerate(self.holding_up()):
            self.setUp()
            self.apple.after["POST", "reviewSubmissionItems"] = change
            with self.subTest(change=number):
                code, out = self.run_it("send")
                self.assertEqual((code, self.shapes()), (1, HANDED_IN[:2]), out)
                self.assertRegex(out, r"::error::(not handed in: \w|version 1\.4\.42 in it: Apple took it, and it does not show|OSError in line )")
        # What Apple changes by itself when the version is put in does not hold it up.
        self.setUp()
        self.apple.after["POST", "reviewSubmissionItems"] = lambda a: (a.versions["v-42"].update(appVersionState="READY_FOR_REVIEW"), a.infos.update({"n-next": "READY_FOR_REVIEW"}))
        code, out = self.run_it("send")
        self.assertEqual((code, self.shapes()), (0, HANDED_IN), out)

    def test_a_half_replaced_set_of_pictures_is_never_handed_in(self):
        """Both sets, in the library's list and in Apple's older one: the number, and place by place the size, the name, the sum and
        whether Apple has finished it. Nothing else in a set, and no other set. Looked at in the beginning and once more right before submitting.
        In the older list the name does not count, so there the cases are also run with other names than ours."""
        old = {"referenceName": HIDDEN, "fileName": "1.png", "fileSize": 5}

        def twin(some, i):  # our name and our size, but another picture
            some[i] = [*some[i][:2], {**some[i][2], "referenceName": in_library("iphone-6.9", "01-connect.png", b"another")}]

        def older(change, kind="APP_IPHONE_67"):
            return lambda a: change(a.old_list[kind])
        library = {
            "an old one left, iPhone": lambda a: a.pictures.append(["APP_SCREENSHOT", PHONE, old]),
            "an old one left, iPad": lambda a: a.pictures.append(["APP_SCREENSHOT", PAD, old]),
            "an old one left, first": lambda a: a.pictures.insert(0, ["APP_SCREENSHOT", PHONE, old]),
            "a new one missing, iPhone": lambda a: a.pictures.pop(1),
            "a new one missing, iPad": lambda a: a.pictures.pop(2),
            "an old one instead of a new one": lambda a: a.pictures.__setitem__(1, ["APP_SCREENSHOT", PHONE, old]),
            "one more of ours": lambda a: a.pictures.append(list(a.pictures[0])),
            "another order": lambda a: a.pictures.insert(0, a.pictures.pop(1)),
            "another picture of the same name and size": lambda a: twin(a.pictures, 0),
            **{"one that is " + state: lambda a, state=state: a.pictures[1][2].update(state=state) for state in ("AWAITING_UPLOAD", "UPLOAD_COMPLETE", "FAILED")},
            "one that is processed at its place": lambda a: a.pictures[1].append(10 ** 9),
            "another set": lambda a: a.pictures.append(["APP_SCREENSHOT", OLD_PHONE, old]),
        }
        in_older_list = {
            "an old one left": older(lambda some: some.append(5)),
            "an old one left, iPad": older(lambda some: some.append(5), "APP_IPAD_PRO_3GEN_129"),
            "a new one missing": older(lambda some: some.pop()),
            "none": older(lambda some: some.clear()),
            "another order": older(lambda some: some.reverse()),
            "another sum": older(lambda some: some[0].update(sourceFileChecksum="0" * 32)),
            **{"one that is " + state: older(lambda some, state=state: some[1].update(assetDeliveryState={"state": state})) for state in ("AWAITING_UPLOAD", "UPLOAD_COMPLETE", "FAILED")},
            "another set": lambda a: a.old_list.update(APP_IPHONE_65=[5]),
        }
        def renamed(change):
            def both(a):
                change(a)
                for some in a.old_list.values():
                    some[:] = [{**(p if isinstance(p, dict) else {"fileSize": p}), "fileName": "IMG.PNG"} for p in some]
            return both
        in_older_list.update({what + ", with other names": renamed(change) for what, change in in_older_list.items()})
        for where, some, line in (("library", library, "pictures"), ("older list", in_older_list, "(older list|pictures that fill leaves)")):
            for what, change in some.items():
                with self.subTest(where=where, what=what):
                    self.setUp()
                    change(self.apple)
                    if where == "library":  # both lists alike, so that this one decides
                        self.apple.mirror()
                    self.assertRegex(self.stops("::error::not handed in: ", "send"), "::error::not handed in: " + line)
                    # The same, if it changes when the version is in the submission already.
                    self.setUp()
                    self.apple.after["POST", "reviewSubmissionItems"] = change
                    code, out = self.run_it("send")
                    self.assertEqual((code, self.shapes()), (1, HANDED_IN[:2]), out)
                    self.assertRegex(out, "::error::not handed in: " + line)

    def test_an_older_list_that_is_gone(self):
        """Not there from the beginning is fine. There in the first look and gone in the last is not."""
        for name in ("appScreenshotSets", "appPreviewSets"):
            for status in (404, 410):
                self.setUp()
                self.apple.fail[name] = status, b""
                code, out = self.run_it("send")
                self.assertEqual((code, self.shapes()), (0, HANDED_IN), out)
                self.setUp()
                self.apple.after["POST", "reviewSubmissionItems"] = lambda a: a.fail.update({name: (status, b"")})
                code, out = self.run_it("send")
                self.assertEqual((code, self.shapes()), (1, HANDED_IN[:2]), out)
                self.assertIn("::error::Apple's list %s was there in this run, and now it is not. " % name, out)

    def test_other_file_names_in_the_older_list(self):
        for some in self.apple.old_list.values():
            for p in some:
                p["fileName"] = "IMG.PNG"
        code, out = self.run_it("send")
        self.assertEqual((code, self.shapes()), (0, HANDED_IN), out)

    def test_the_mac_app_from_1_4_43_on(self):
        self.apple.submissions.append(["MAC_OS", "IN_REVIEW", ["v-mac"]])
        self.stops("::error::not handed in: open submission: IN_REVIEW", "send")
        with mock.patch.object(m, "MAC_APART_FROM", (1, 4, 42)):
            code, out = self.run_it("send")
        self.assertEqual((code, self.shapes(), self.apple.submissions[1]), (0, HANDED_IN, ["MAC_OS", "IN_REVIEW", ["v-mac"]]), out)
        # And its submission is not taken for ours when ours was not handed in.
        for answer in ((409, b"{}"), (200, b'{"data": {}}')):
            self.setUp()
            self.apple.submissions.append(["MAC_OS", "IN_REVIEW", ["v-mac"]])
            self.apple.trouble["PATCH", "reviewSubmissions/ID"] = False, answer
            with mock.patch.object(m, "MAC_APART_FROM", (1, 4, 42)):
                code, out = self.run_it("send")
            self.assertEqual((code, self.shapes()), (1, HANDED_IN), out)
            self.assertRegex(out, r"::error::handed in: .*, and it does not show when read again\. ")

    def test_what_slips_in_before_the_last_step(self):
        """The version, its release and the submission are looked at once more after the version was put in, and before it is submitted."""
        for change, saying in (
                (lambda a: a.submissions[-1][2].append(None), "it does not show when read again"),
                (lambda a: a.submissions.append(["IOS", "READY_FOR_REVIEW", ["v-40"]]), "it does not show when read again"),
                (lambda a: a.submissions.append(["MAC_OS", "READY_FOR_REVIEW", ["v-mac"]]), "::error::not handed in: open submission: READY_FOR_REVIEW. "),
                (lambda a: a.version_build.update({"v-42": "10442"}), "::error::not handed in: build of the version: DIFFERENT. "),
                (lambda a: a.versions["v-42"].update(releaseType="AFTER_APPROVAL"), "::error::not handed in: release by hand: DIFFERENT. "),
                (lambda a: a.phased.update({"v-42": None}), "::error::not handed in: release over 7 days: MISSING. "),
                (lambda a: a.versions["v-42"].update(appVersionState="IN_REVIEW"), "::error::not handed in: version 1.4.42: IN_REVIEW. ")):
            self.setUp()
            self.apple.after["POST", "reviewSubmissionItems"] = change
            code, out = self.run_it("send")
            self.assertEqual((code, self.shapes()), (1, HANDED_IN[:2]), out)
            self.assertIn(saying, out)
        # The same, if something is put in between the last look at the version and the last look at the submission.
        self.setUp()
        real = m.look_at_submissions

        def then_more(apple, wanted, page):
            found = real(apple, wanted, page)
            if apple.sent:
                self.apple.submissions[-1][2].append(None)
            return found
        with mock.patch.object(m, "look_at_submissions", then_more):
            code, out = self.run_it("send")
        self.assertEqual((code, self.shapes()), (1, HANDED_IN[:2]), out)
        self.assertIn("::error::not handed in: the submission does not hold this version alone. ", out)

    def test_trouble_at_every_write_of_send(self):
        for shape in HANDED_IN:
            for happens in (True, False):
                for answer, saying in TROUBLE + (() if happens else (((200, b'{"data": {}}'), "Apple took it"),)):
                    self.setUp()
                    self.apple.trouble[with_id(shape)] = happens, answer
                    with self.subTest(shape=shape, happens=happens, answer=answer):
                        code, out = self.run_it("send")
                        self.assertEqual((code, self.shapes()), (0, HANDED_IN) if happens else (1, HANDED_IN[:HANDED_IN.index(shape) + 1]), out)
                        if happens:
                            self.assertIn("), but read again it is there\n", out)
                            continue
                        self.assertRegex(out, r"::error::.*: .*%s.*, and it does not show when read again\. It is not sent a second time" % re.escape(saying))
                        self.apple.runs += [run(8, "send 1.4.42 (10443) " + sha(self.page)[:12], conclusion="failure")]
                        self.env["GITHUB_RUN_NUMBER"] = "9"
                        self.stops("::error::the run before this one was not a green plan or fill", "send")
                        self.apple.runs += [run(9, "plan 1.4.42 (10443)")]
                        self.env["GITHUB_RUN_NUMBER"] = "10"
                        code, out = self.run_it("send")
                        self.assertEqual((code, self.shapes()), (0, HANDED_IN[HANDED_IN.index(shape):]), out)

    def test_what_apple_says_in_the_end(self):
        def back(a):
            a.versions["v-42"]["appVersionState"] = "READY_FOR_REVIEW"
        self.apple.after["PATCH", "reviewSubmissions/ID"] = back
        code, out = self.run_it("send")
        self.assertEqual((code, self.shapes()), (1, HANDED_IN), out)
        self.assertIn("Apple's state now: version 1.4.42 (10443) is READY_FOR_REVIEW, its submission is WAITING_FOR_REVIEW.\n", out)
        self.assertIn("::error::the submission is with Apple, but the version does not say so. ", out)
        self.setUp()
        self.apple.after["PATCH", "reviewSubmissions/ID"] = lambda a: (a.versions["v-42"].update(appVersionState="IN_REVIEW"), a.submissions[-1].__setitem__(1, "IN_REVIEW"))
        code, out = self.run_it("send")
        self.assertEqual(code, 0, out)
        self.assertIn("is IN_REVIEW, its submission is IN_REVIEW.\n", out)
        self.setUp()
        self.apple.after["PATCH", "reviewSubmissions/ID"] = lambda a: a.submissions[-1].__setitem__(1, "UNRESOLVED_ISSUES")
        code, out = self.run_it("send")
        self.assertEqual(code, 1, out)
        self.assertIn("::error::handed in: Apple took it, and it does not show when read again. It is not sent a second time", out)

    def test_it_needs_no_note(self):
        self.env.pop("ASC_REVIEW_NOTE")
        self.assertEqual(self.run_it("send")[0], 0)


RELEASE = ["POST appStoreVersionReleaseRequests"]
SLOW = ["PATCH appStoreVersionPhasedReleases"]


class WhatReleaseDoes(WritingCase):
    def setUp(self):
        super().setUp()
        a = self.apple
        a.versions["v-42"]["appVersionState"], a.infos["n-next"] = "PENDING_DEVELOPER_RELEASE", "PENDING_RELEASE"
        a.submissions.append(["IOS", "COMPLETE", ["v-42"]])
        a.words["v-42", True] = "PARENT_APPROVED"

    def test_releasing(self):
        code, out = self.run_it()
        self.assertEqual((code, self.held_up(out)["a release"]), (0, []), out)
        code, out = self.run_it("release")
        self.assertEqual((code, self.shapes()), (0, RELEASE), out)
        self.assertEqual(self.apple.bodies[-1][2], {"data": {"type": "appStoreVersionReleaseRequests", "relationships": {"appStoreVersion": {"data": {"type": "appStoreVersions", "id": "v-42"}}}}})
        self.assertTrue(out.endswith(
            "\nReleasing\n  SENT     release of 1.4.42. Apple took it\n  WRITTEN  release of 1.4.42\n\nApple's state now: version 1.4.42 (10443) is READY_FOR_DISTRIBUTION, its slow release is ACTIVE, currentDayNumber 1, "
            "totalPauseDuration 0.\nrelease: released. It is on sale, and its 7 days have begun.\n"), out)
        # A second start needs a plan, and then finds it released.
        self.next_run("release")
        self.stops("::error::the run before this one was not a green plan", "release")
        self.next_run("plan")
        self.stops("::error::not released: version 1.4.42: READY_FOR_DISTRIBUTION; release over 7 days: DIFFERENT. ", "release")

    def test_when_it_takes_apple_longer(self):
        for steps, slow, asleep, last in (
                ([None] * 30 + ["PROCESSING_FOR_DISTRIBUTION"] * 5 + ["READY_FOR_DISTRIBUTION"], "INACTIVE", 175, "It is on sale, and its 7 days have begun."),
                (["READY_FOR_DISTRIBUTION"], "INACTIVE", 0, "It is on sale, and its 7 days have begun."),
                ([lambda a: a.on_sale("INACTIVE")] + [None] * 7 + [lambda a: a.on_sale()], "INACTIVE", 40, "It is on sale, and its 7 days have begun."),
                (["PROCESSING_FOR_DISTRIBUTION"], "INACTIVE", 300, "It is not on sale yet, Apple is still at work. A plan later says when it is."),
                (["PROCESSING_FOR_DISTRIBUTION"], "ACTIVE", 300, "It is not on sale yet, Apple is still at work. A plan later says when it is.")):
            self.setUp()
            self.apple.steps = steps
            self.apple.after["POST", "appStoreVersionReleaseRequests"] = lambda a: a.phased.update({"v-42": slow})
            with self.subTest(steps=len(steps), slow=slow, last=last):
                code, out = self.run_it("release")
                self.assertEqual((code, self.shapes(), sum(self.slept)), (0, RELEASE, asleep), out)
                self.assertTrue(out.endswith("\nrelease: released. %s\n" % last), out)

    def test_released_but_not_as_wanted(self):
        """On sale without its 7 days, or in another state than on the way there: the log says what Apple says, and the run is red."""
        for steps, slow, said in (
                (["READY_FOR_DISTRIBUTION"], "INACTIVE", "READY_FOR_DISTRIBUTION, its slow release is INACTIVE"), (["READY_FOR_DISTRIBUTION"], "COMPLETE", "READY_FOR_DISTRIBUTION, its slow release is COMPLETE"),
                (["READY_FOR_DISTRIBUTION"], None, "READY_FOR_DISTRIBUTION, its slow release is NONE"), (["READY_FOR_DISTRIBUTION"], "PAUSED", "READY_FOR_DISTRIBUTION, its slow release is PAUSED"),
                (["PROCESSING_FOR_DISTRIBUTION"], "COMPLETE", "PROCESSING_FOR_DISTRIBUTION, its slow release is COMPLETE"), (["PROCESSING_FOR_DISTRIBUTION"], None, "PROCESSING_FOR_DISTRIBUTION, its slow release is NONE"),
                (["PROCESSING_FOR_DISTRIBUTION", "REJECTED"], "INACTIVE", "REJECTED, its slow release is INACTIVE"), (["PROCESSING_FOR_DISTRIBUTION", "GONE"], "ACTIVE", "MISSING, its slow release is ACTIVE")):
            self.setUp()
            self.apple.steps, self.apple.slow = steps, slow
            self.apple.after["POST", "appStoreVersionReleaseRequests"] = lambda a: a.phased.update({"v-42": slow})
            with self.subTest(steps=steps, slow=slow):
                code, out = self.run_it("release")
                self.assertEqual((code, self.shapes()), (1, RELEASE), out)
                self.assertIn("\nApple's state now: version 1.4.42 (10443) is %s, " % said, out)
                self.assertTrue(out.endswith("::error::the version is released, but not in its 7 days as wanted. Writes sent before this: 1, the request to release. Start plan next, nothing else\n"), out)

    def test_a_state_that_does_not_show_the_release(self):
        """The version is gone, and 1.4.40, which is on sale, is not taken for it. Or it has a state that is not the way to being on sale."""
        for state in ("GONE", "PENDING_APPLE_RELEASE", "ACCEPTED", "REJECTED", HIDDEN + "@"):
            self.setUp()
            self.apple.steps = [state]
            with self.subTest(state=state):
                self.does_not_show()

    def does_not_show(self):
        code, out = self.run_it("release")
        self.assertEqual((code, self.shapes(), sum(self.slept)), (1, RELEASE, 300), out)
        self.assertIn("::error::release of 1.4.42: Apple took it, and it does not show when read again. It is not sent a second time. ", out)

    def test_when_nothing_can_be_read_after_the_request(self):
        """The run ends red, and the log says first what went out and what Apple answered to it."""
        for part in ("/appStoreVersions", "v-42/appStoreVersionPhasedRelease"):
            for happens, answer, said in ((True, None, "Apple took it"), (True, (500, b"<HIDDEN>"), "App Store Connect answered HTTP 500 for appStoreVersionReleaseRequests"),
                                          (True, OSError(HIDDEN), "OSError in line ")):
                for trouble, ends in (((500, b""), "::error::App Store Connect answered HTTP 500 for appStoreVersion"), (OSError(HIDDEN), "::error::OSError in line ")):
                    self.setUp()
                    self.apple.trouble["POST", "appStoreVersionReleaseRequests"] = happens, answer
                    self.apple.after["POST", "appStoreVersionReleaseRequests"] = lambda a: a.fail.update({part: trouble})
                    with self.subTest(part=part, answer=answer, trouble=trouble):
                        code, out = self.run_it("release")
                        self.assertEqual((code, self.shapes()), (1, RELEASE), out)
                        self.assertIn("\nReleasing\n  SENT     release of 1.4.42. " + said, out)
                        self.assertIn(ends, out)

    def test_the_countries(self):
        """Only the two that it is not sold in hold up a release. Of the others the page says that they changed, and that they hold up nothing."""
        for change, on in ((lambda a: a.countries.update(BRA=[True, ["AVAILABLE"]]), 35), (lambda a: a.countries.update(USA=[False, ["CANNOT_SELL"]]), 33)):
            self.setUp()
            change(self.apple)
            code, out = self.run_it()
            self.assertEqual((code, self.held_up(out)["a release"], self.held_up(out)["a filling"][1:]), (0, [], []), out)
            self.assertIn("\n  DIFFERENT          countries: switched on in %d, wanted are 34. Only FRA and JPN can hold up a hand-in or a release, the others do not\n" % on, out)
            self.others = lambda: None  # here the test changes them, during the run
            for early in (True, False):
                self.setUp()
                if early:
                    change(self.apple)
                code, out = self.between(lambda a: early or change(a))
                self.assertEqual((code, self.shapes()), (0, RELEASE), out)
        self.setUp()
        code, out = self.run_it()
        self.assertIn("\n  SAME               countries: switched on in 34, wanted are 34\n", out)

    def holding_up(self):
        """Each of these by itself holds up a release."""
        def of(what, **some):
            return lambda a: getattr(a, what)["v-42"].update(some)
        return [
            *(of("versions", appVersionState=state) for state in (
                "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "PENDING_APPLE_RELEASE", "PROCESSING_FOR_DISTRIBUTION", "REJECTED", "METADATA_REJECTED",
                "DEVELOPER_REJECTED", "INVALID_BINARY", "WAITING_FOR_EXPORT_COMPLIANCE", "REPLACED_WITH_NEW_VERSION", HIDDEN + "@")),
            of("versions", releaseType="AFTER_APPROVAL"), of("versions", releaseType="SCHEDULED"), of("versions", earliestReleaseDate="2026-12-31"),
            lambda a: a.version_build.update({"v-42": "10442"}), lambda a: a.version_build.update({"v-42": None}),
            *(lambda a, slow=slow: a.phased.update({"v-42": slow}) for slow in (None, "ACTIVE", "PAUSED", "COMPLETE")),
            lambda a: a.texts["v-42"][0].update(whatsNew="x"), lambda a: a.names["n-next"][0].update(subtitle="x"), lambda a: a.pictures.pop(),
            lambda a: a.pictures.append(["APP_SCREENSHOT", OLD_PHONE, {}]), lambda a: a.words.update({("v-42", True): "PENDING"}),
            lambda a: a.builds[0][3].update(processingState="INVALID"),
            lambda a: a.countries.update(FRA=[True, ["AVAILABLE"]]), lambda a: a.countries.update(JPN=[False, ["AVAILABLE"]]), lambda a: a.countries.pop("FRA"),
            lambda a: a.fail.update(territoryAvailabilities=OSError(HIDDEN)),
        ]

    def test_what_holds_it_up(self):
        self.held(self.holding_up() + [lambda a: a.fail.update(subscriptionGroups=(403, b"{}"))], "release", "not released")
        self.setUp()
        del self.apple.versions["v-42"]
        self.stops("::error::not released: version 1.4.42: MISSING", "release")

    def between(self, change):
        """A release for which something changes after its first look."""
        real = m.look_again

        def look_again(apple, *known):
            self.assertEqual(apple.writes, {}, "it may write before it has looked again")
            change(self.apple)
            return real(apple, *known)
        with mock.patch.object(m, "look_again", look_again):
            return self.run_it("release")

    def test_the_same_in_the_last_look(self):
        self.others = lambda: None  # here the test changes these things, during the run
        for number, change in enumerate(self.holding_up()):
            self.setUp()
            with self.subTest(change=number):
                code, out = self.between(change)
                self.assertEqual((code, self.new), (1, []), out)
                self.assertRegex(out, r"::error::(not released: \w|OSError in line )")
        self.setUp()
        code, out = self.between(lambda a: [some.update({"v-x": some.pop("v-42")}) for some in (a.versions, a.texts, a.details, a.version_build, a.phased, a.shown)])
        self.assertEqual((code, self.new), (1, []), out)
        self.assertIn("Apple has another version of this number now. Nothing was changed", out)

    def test_trouble_at_the_request(self):
        for happens in (True, False):
            for answer, saying in TROUBLE + (() if happens else (((201, b'{"data": {}}'), "Apple took it"),)):
                self.setUp()
                self.apple.trouble[with_id(RELEASE[0])] = happens, answer
                with self.subTest(happens=happens, answer=answer):
                    code, out = self.run_it("release")
                    self.assertEqual((code, self.shapes()), (1 - happens, RELEASE), out)
                    if happens:
                        self.assertRegex(out, r"\n  SENT     release of 1\.4\.42\. .*%s" % re.escape(saying))
                        self.assertIn("  WRITTEN  release of 1.4.42. The answer was an error (", out)
                        self.assertIn("), but read again it is there\n", out)
                        continue
                    self.assertRegex(out, r"::error::release of 1\.4\.42: .*%s.*, and it does not show when read again\. It is not sent a second time" % re.escape(saying))
                    self.next_run("release", "failure")
                    self.stops("::error::the run before this one was not a green plan", "release")
                    self.next_run("plan")
                    code, out = self.run_it("release")
                    self.assertEqual((code, self.shapes()), (0, RELEASE), out)

    def test_the_sum_of_page_json(self):
        for page in ("", "0" * 12, sha(self.page)[:11]):
            self.stops("::error::--page has to be the first 12 characters of the sha256 of page.json. Nothing was changed", "release", page=page)
        self.assertEqual(self.apple.requests, [])


class WhatPauseAndGoOnDo(WritingCase):
    def setUp(self):
        super().setUp()
        self.apple.on_sale(day=(3, 0))

    def test_pausing(self):
        """The brake: it asks for no run before it and no sum, and reads only what it needs."""
        self.apple.runs, self.apple.fail["github"] = [run(7, "pause 1.4.42 (10443)", conclusion="failure")], (500, b"")
        del self.env["GITHUB_TOKEN"]
        code, out = self.run_it("pause")
        self.assertEqual((code, self.shapes(), self.new[0][2], self.apple.phased["v-42"]), (0, SLOW, {"phasedReleaseState": "PAUSED"}, "PAUSED"), out)
        self.assertEqual(out, "Slow release of 1.4.42 (10443): ACTIVE, currentDayNumber 3, totalPauseDuration 0\n"
                              "  SENT     slow release PAUSED. Apple took it\n  WRITTEN  slow release PAUSED\nSlow release of 1.4.42 (10443) now: PAUSED, currentDayNumber 3, totalPauseDuration 0\n"
                              "pause: the automatic updates are paused. Everybody can still load this version in the App Store.\n")
        self.assertEqual({urlsplit(url).path.split("/")[-1] for method, url, _ in self.apple.requests if method == "GET"}, {m.APP_ID, "appStoreVersions", "build", "appStoreVersionPhasedRelease"})
        # A second start finds it paused and sends nothing.
        code, out = self.run_it("pause")
        self.assertEqual((code, self.new), (0, []), out)
        self.assertTrue(out.endswith("): PAUSED, currentDayNumber 3, totalPauseDuration 0\npause: it is PAUSED already. Nothing was sent.\n"), out)

    def test_going_on(self):
        self.apple.on_sale("PAUSED", (3, 2))
        code, out = self.run_it("go-on")
        self.assertEqual((code, self.shapes(), self.new[0][2], self.apple.phased["v-42"]), (0, SLOW, {"phasedReleaseState": "ACTIVE"}, "ACTIVE"), out)
        self.assertTrue(out.endswith("Slow release of 1.4.42 (10443): PAUSED, currentDayNumber 3, totalPauseDuration 2\n"
                                     "  SENT     slow release ACTIVE. Apple took it\n  WRITTEN  slow release ACTIVE\n"
                                     "Slow release of 1.4.42 (10443) now: ACTIVE, currentDayNumber 3, totalPauseDuration 2\ngo-on: the automatic updates go on.\n"), out)
        code, out = self.run_it("go-on")
        self.assertEqual((code, self.new), (0, []), out)
        self.assertTrue(out.endswith("\ngo-on: it is ACTIVE already. Nothing was sent.\n"), out)

    def test_only_in_its_7_days(self):
        for state, said in (("INACTIVE", "INACTIVE"), ("COMPLETE", "COMPLETE"), (None, "NONE"), ("SOMETHING_NEW", "SOMETHING_NEW"), (HIDDEN + "@", "UNKNOWN")):
            for mode in ("pause", "go-on"):
                self.apple.on_sale(state, (None, None))
                with self.subTest(state=state, mode=mode):
                    out = self.stops("::error::only a slow release that has begun and is not over can be paused or go on, and this one is %s. Nothing was changed" % said, mode)
                    self.assertIn("Slow release of 1.4.42 (10443): %s, no day named\n" % said, out)

    def test_only_the_version_on_sale(self):
        """The version and the build are compared with what Apple has on sale. 1.4.40 has a slow release, too, and it is never touched."""
        def state(name, id="v-42"):
            return lambda a: a.versions[id].update(appVersionState=name)
        for change, version, build, saying in (
                *((state(name), "1.4.42", "10443", "version 1.4.42 is not the one on sale: " + name) for name in (
                    "PENDING_DEVELOPER_RELEASE", "PROCESSING_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_VERSION", "PREPARE_FOR_SUBMISSION")),
                (lambda a: None, "1.4.40", "10401", "version 1.4.40 is not the one on sale: REPLACED_WITH_NEW_VERSION"), (lambda a: None, "1.4.41", "10443", "version 1.4.41 is not the one on sale: MISSING"),
                (lambda a: a.versions.pop("v-42"), "1.4.42", "10443", "version 1.4.42 is not the one on sale: MISSING"),
                (lambda a: a.versions.update({"v-x": a.versions["v-42"]}), "1.4.42", "10443", "version 1.4.42 is not the one on sale: READY_FOR_DISTRIBUTION, READY_FOR_DISTRIBUTION"),
                (lambda a: None, "1.4.42", "10442", "version 1.4.42 is on sale with another build than 10442"),
                (lambda a: a.version_build.update({"v-42": "10442"}), "1.4.42", "10443", "version 1.4.42 is on sale with another build than 10443"),
                (lambda a: a.version_build.update({"v-42": None}), "1.4.42", "10443", "version 1.4.42 is on sale with another build than 10443"),
                (lambda a: setattr(a, "bundle", HIDDEN), "1.4.42", "10443", "this is not our app")):
            for mode in ("pause", "go-on"):
                self.setUp()
                self.apple.on_sale("ACTIVE" if mode == "pause" else "PAUSED")
                self.apple.phased["v-40"] = self.apple.phased["v-42"]
                change(self.apple)
                with self.subTest(saying=saying, mode=mode):
                    self.stops("::error::%s. Nothing was changed" % saying, mode, version=version, build=build)

    def test_when_page_json_is_for_the_next_version(self):
        """Then the version on sale can still be paused. For go-on the sum is that of the page.json which is there, and so is the plan before it."""
        self.write({**PAGE, "version": "1.4.43", "build": "10444"})
        code, out = self.run_it("pause")
        self.assertEqual((code, self.shapes()), (0, SLOW), out)
        self.stops("::error::the run before this one was not a green plan", "go-on")
        self.apple.runs = [run(7, "plan 1.4.43 (10444)")]
        code, out = self.run_it("go-on")
        self.assertEqual((code, self.shapes()), (0, SLOW), out)
        self.assertTrue(out.startswith("page.json: 1.4.43 (10444), sha256 "), out)
        for mode in ("fill", "send", "release"):
            self.stops("::error::page.json is for 1.4.43 (10444), not for the version and the build that were named", mode)

    def test_the_sum_of_page_json(self):
        """go-on wants it, as every mode that writes. pause does not look at it, whatever stands there."""
        for page in ("", "0" * 12, sha(self.page)[:11]):
            self.stops("::error::--page has to be the first 12 characters of the sha256 of page.json. Nothing was changed", "go-on", page=page)
        self.assertEqual(self.apple.requests, [])
        for page in ("", "0" * 12, sha(self.page)[:12], "x y; echo", "-1", "--mode"):
            self.setUp()
            code, out = self.run_it("pause", page=page)
            self.assertEqual((code, self.shapes(), self.apple.phased["v-42"]), (0, SLOW, "PAUSED"), out)

    def test_pause_does_not_open_page_json(self):
        for change in (lambda: self.write("{"), lambda: self.write({**PAGE, "form": 2}), lambda: os.remove(self.file)):
            self.setUp()
            change()
            self.assertEqual(self.run_it("go-on", page="0" * 12)[0], 1)
            self.assertEqual(self.apple.requests, [])
            code, out = self.run_it("pause")
            self.assertEqual((code, self.shapes()), (0, SLOW), out)

    def test_trouble_at_the_request(self):
        for mode, before in (("pause", "ACTIVE"), ("go-on", "PAUSED")):
            for happens in (True, False):
                for answer, saying in TROUBLE + (() if happens else (((200, b'{"data": {}}'), "Apple took it"),)):
                    self.setUp()
                    self.apple.on_sale(before)
                    self.apple.trouble[with_id(SLOW[0])] = happens, answer
                    with self.subTest(mode=mode, happens=happens, answer=answer):
                        code, out = self.run_it(mode)
                        self.assertEqual((code, self.shapes()), (1 - happens, SLOW), out)
                        self.assertRegex(out, r"\n  SENT     slow release %s\. .*%s" % (m.SLOW[mode], re.escape(saying)))
                        if happens:
                            self.assertIn("), but read again it is there\n", out)
                            continue
                        self.assertRegex(out, r"::error::slow release %s: .*%s.*, and it does not show when read again\. It is not sent a second time" % (m.SLOW[mode], re.escape(saying)))
                        if mode == "go-on":
                            self.next_run(mode, "failure")
                            self.stops("::error::the run before this one was not a green plan", mode)
                            self.next_run("plan")
                        code, out = self.run_it(mode)
                        self.assertEqual((code, self.shapes()), (0, SLOW), out)

    def test_a_version_that_leaves_the_sale_in_between(self):
        self.others = lambda: None  # here the test changes that, during the run
        self.apple.after["PATCH", "appStoreVersionPhasedReleases/ID"] = lambda a: a.versions["v-42"].update(appVersionState="REPLACED_WITH_NEW_VERSION")
        code, out = self.run_it("pause")
        self.assertEqual((code, self.shapes()), (1, SLOW), out)
        self.assertIn("  SENT     slow release PAUSED. Apple took it\n::error::version 1.4.42 is not the one on sale: REPLACED_WITH_NEW_VERSION. Writes sent before this: 1" + AGAIN, out)


class TheRepository(unittest.TestCase):
    ROOT = os.path.join(HERE, "..", "..")

    def read(self, *path):
        with open(os.path.join(self.ROOT, *path), encoding="utf-8") as f:
            return f.read()

    def test_page_json(self):
        page = json.loads(self.read("store-assets", "iphone-app-store", "page.json"))
        wanted = m.Wanted(m.WANTED)
        self.assertEqual((wanted.version, wanted.build), (page["version"], page["build"]))
        self.assertEqual({screen: len(some) for screen, some in page["pictures"].items()}, {"iphone-6.9": 3, "ipad-13": 2})
        self.assertEqual((len(m.SOLD_IN), m.NOT_SOLD_IN), (34, ("FRA", "JPN")))
        self.assertFalse(m.SOLD_IN & set(m.NOT_SOLD_IN))

    def test_the_texts_and_pictures(self):
        """Those in the repository are those of page.json, and in Apple's limits. The note lies nowhere here."""
        page = json.loads(self.read("store-assets", "iphone-app-store", "page.json"))
        wanted = m.Wanted(m.WANTED)
        wanted.note = sha("x")
        files = m.Files(wanted, "x")
        self.assertEqual({(p.screen, p.size) for p in files.pictures}, {("iphone-6.9", (1320, 2868)), ("ipad-13", (2064, 2752))})
        folder = os.path.join(os.path.dirname(m.WANTED), page["language"])
        there = {os.path.relpath(os.path.join(at, name), folder).replace(os.sep, "/") for at, _, names in os.walk(folder) for name in names}
        self.assertEqual(there, {name + ".txt" for name in m.LIMITS} | {p.screen + "/" + p.wanted["file"] for p in files.pictures})

    def test_the_workflow(self):
        text = self.read(".github", "workflows", "asc-iphone-page.yml")
        code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
        self.assertEqual(re.findall(r"options: (.*)", code), ["[plan, fill, send, release, pause, go-on]"])
        self.assertEqual(re.findall(r"^on:\n((?:  .*\n)+?)    inputs:", code, re.M), ["  workflow_dispatch:\n"])
        self.assertIn("    if: github.ref == 'refs/heads/main' && github.run_attempt == 1\n", code)
        self.assertIn("\nrun-name: ${{ inputs.mode }} ${{ inputs.version }} (${{ inputs.build }}) ${{ inputs.page }}\n", code)  # run_before() reads it
        self.assertEqual(os.path.basename(urlsplit(m.RUNS).path[:-len("/runs")]), "asc-iphone-page.yml")
        self.assertEqual(re.findall(r"^permissions: (.*)$", code, re.M), ["{}"])
        self.assertEqual(re.findall(r"^    permissions:\n((?:      .*\n)+)", code, re.M), ["      actions: read # the list of this workflow's own runs\n      contents: read\n"])
        self.assertIn("persist-credentials: false", code)
        # A go-on that hangs must not hold up a pause for an hour.
        self.assertEqual(re.findall("timeout-minutes: (.*)", code), ["${{ contains(fromJSON('[\"pause\", \"go-on\"]'), inputs.mode) && 10 || 60 }}"])
        self.assertNotIn("continue-on-error", code)  # red has to look red
        # pause waits for no fill and no release, only for go-on, which could undo it.
        self.assertEqual(re.findall(r"^concurrency:\n((?:  .*\n)+)", code, re.M), [
            "  group: asc-iphone-page${{ contains(fromJSON('[\"pause\", \"go-on\"]'), inputs.mode) && '-slow-release' || '' }}\n  cancel-in-progress: false\n"])
        self.assertIn('\n      PYTHONUNBUFFERED: "1"\n', code.split("    steps:\n")[0])
        self.assertNotIn("GITHUB_ENV", code)
        steps = code.split("    steps:\n")[1].split("      - ")[1:]
        self.assertNotIn("secrets.", code.split("    steps:\n")[0] + steps[0])
        given = {}
        for step in steps[1:]:
            mode = re.search(r"if: inputs.mode == '([\w-]+)'\n", step)[1]
            given[mode] = set(re.findall(r"\$\{\{ (?:secrets|github)\.(\w+) \}\}", step))
            page = "" if mode in ("plan", "pause") else ' --page "$PAGE"'
            self.assertTrue(step.rstrip().endswith('        run: python3 scripts/asc_iphone_page.py --mode %s --version "$VERSION" --build "$BUILD"%s' % (mode, page)), step)
        self.assertEqual(given, {"plan": set(ENV), "fill": {*ENV, "ASC_REVIEW_NOTE", "token"}, "send": {*ENV, "token"},
                                 "release": {*ENV, "token"}, "pause": set(ENV), "go-on": {*ENV, "token"}})  # each step only what it needs
        for script in code.split("        run: ")[1:]:
            self.assertNotIn("${{", script.split("\n")[0], "an input would reach the shell as script text")
        self.assertRegex(code, r"uses: actions/checkout@[0-9a-f]{40} ")
        self.assertNotRegex(code, "pip|npm|curl")

    def test_android_ci_runs_this(self):
        self.assertIn("          python3 scripts/tests/asc_iphone_page_test.py\n", self.read(".github", "workflows", "android-ci.yml"))


if __name__ == "__main__":
    unittest.main()
