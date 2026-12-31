#!/usr/bin/env python3
"""Self-test for scripts/asc_store_page.py, run by Android CI's "CI gate self-tests".

That script writes the Mac's App Store page, from a workflow whose log everybody
can read. So the cases hold what it must do and, more of them, what it must
refuse: submitting, releasing, touching the iPhone's version, writing while App
Review has the version, and printing a word of the page. A made-up App Store
Connect stands in for Apple's; no token is signed and nothing leaves the process.
It answers as unhelpfully as it may: it ignores every filter, and gives every
list one entry at a time.

Usage: asc_store_page_test.py [path/to/asc_store_page.py]
"""
import base64
import contextlib
import importlib.util
import io
import json
import os
import re
import struct
import sys
import tempfile
import unittest
import zlib
from unittest import mock
from urllib.parse import parse_qsl, urlsplit

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.abspath(sys.argv.pop(1)) if len(sys.argv) > 1 and sys.argv[1].endswith(".py") \
    else os.path.join(HERE, "..", "asc_store_page.py")
sys.path.insert(0, os.path.join(HERE, ".."))
spec = importlib.util.spec_from_file_location("asc_store_page", SCRIPT)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

# Everything that Apple's side knows and the log must not show carries this word.
HIDDEN = "HIDDEN"
# Not a key: the script only checks that the decoded value names one. Built at
# run time, so no encoded literal sits in the file for a secret scanner to flag.
ENV = {
    "APPSTORE_API_KEY_BASE64": base64.b64encode(b"stub PRIVATE KEY for tests").decode(),
    "APPSTORE_API_KEY_ID": HIDDEN + "-key-id",
    "APPSTORE_API_ISSUER_ID": HIDDEN + "-issuer",
}
NOTES = "HOW TO TEST\n\nBirdo 1.4.42 (10442). Open the app, OUR-NOTES."
TEXTS = {
    "description.txt": "First line.\n\nSecond line of ours.\nLast line.",
    "keywords.txt": "vpn,privacy",
    "promotional-text.txt": "Short and new.",
    "review-notes.txt": NOTES,
    "name.txt": "Birdo VPN",
    "subtitle.txt": "Private internet",
}
SHOTS = ("01-connect.png", "02-servers.png", "03-settings.png")


def png(width=2880, height=1800, colour=2, extra=b"", salt=b""):
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, colour, 0, 0, 0)) + extra
            + chunk(b"IDAT", zlib.compress(salt)) + chunk(b"IEND", b""))


def item(kind, id, attributes, **links):
    links = {name: {"data": {"type": t, "id": i} if i else None} for name, (t, i) in links.items()}
    return {"type": kind, "id": id, "attributes": attributes, "relationships": links}


class FakeApple:
    """The Mac's version 1.4.42 beside an iPhone version, both with old texts."""

    def __init__(self, state="PREPARE_FOR_SUBMISSION", version="1.4.42"):
        def number(platform, text, state):
            return {"platform": platform, "versionString": text, "appVersionState": state, "releaseType": "AFTER_APPROVAL",
                    "earliestReleaseDate": None}
        self.versions = {"v-ios": number("IOS", "1.4.42", "PREPARE_FOR_SUBMISSION"),
                         "v-old": number("MAC_OS", "1.4.30", "READY_FOR_DISTRIBUTION"), "v-mac": number("MAC_OS", version, state)}
        self.version_build = {"v-ios": "b-ios", "v-old": None, "v-mac": None}
        old = {"description": HIDDEN + " old\n\nLast line.", "keywords": HIDDEN, "promotionalText": HIDDEN, "supportUrl": "https://" + HIDDEN}
        self.texts = {"t-" + v[2:]: {"locale": "en-US", **old} for v in self.versions}
        self.details = {"d-mac": {"notes": HIDDEN + " notes of 1.4.40", "contactPhone": HIDDEN, "demoAccountPassword": HIDDEN}}
        self.info_state = "PREPARE_FOR_SUBMISSION"
        self.info = {"locale": "en-US", "name": "Birdo VPN", "subtitle": HIDDEN, "privacyPolicyUrl": "https://birdo.app/" + HIDDEN}
        self.builds = {"b-ios": ("IOS", "10442", "VALID"), "b-mac": ("MAC_OS", "10442", "VALID"), "b-later": ("MAC_OS", "10443", "VALID")}
        self.images = {"i-old": {"referenceName": HIDDEN + "-old", "fileSize": 7, "state": "APPROVED", "specId": "mac"}}
        self.placements = [["p-old", "i-old", "t-mac"]]
        # Apple's words for a place, one for each look; the last one stays. New places get after_placing.
        self.places, self.after_placing = {"p-old": ["ACTIVE"]}, ["ASSET_PROCESSING", "ACTIVE"]
        self.bytes, self.requests, self.fail = {}, [], {}
        self.after_upload = "PREPARE_FOR_SUBMISSION"
        self.forgets_a_part = False
        self.upload_host = "https://northamerica-1.object-storage.apple.com"

    @property
    def writes(self):
        return [(method, path) for method, path, _, _ in self.requests if method != "GET"]

    def __call__(self, method, url, headers, body):
        address = urlsplit(url)
        if url.startswith(m.API):
            path, params = url[len(m.API):].split("?")[0], dict(parse_qsl(address.query))
            data = json.loads(body) if body else None
            self.requests.append((method, path, params, data))
            assert headers["Authorization"] == "Bearer %s-token" % HIDDEN
            assert set(headers) == {"Authorization"} | ({"Content-Type"} if body else set())
        else:
            path, params, data = "upload", {}, body
            self.requests.append((method, url, {}, None))
            assert HIDDEN + "-token" not in json.dumps(headers), "an upload address must not get the token"
        for (verb, part), answer in self.fail.items():
            if verb == method and part in path:
                if isinstance(answer, Exception):
                    raise answer
                return answer
        if path == "upload":
            assert headers == {"x-part": "1"}
            image = address.path.split("/")[1]
            self.bytes[image] = self.bytes.get(image, b"") + body
            return 200, b""
        answer = getattr(self, "on_" + method)(path.split("/"), params, data)
        return (200, json.dumps(answer).encode()) if answer else (204, b"")

    def listing(self, params, rows, included=()):
        """One entry at a time, with the thing that belongs to it."""
        at = int(params.get("cursor", "0"))
        answer = {"data": rows[at:at + 1], "links": {}}
        if at + 1 < len(rows):
            answer["links"]["next"] = "https://api.example/next?" + "limit=1&cursor=%d" % (at + 1)
        linked = {link["data"]["id"] for row in answer["data"] for link in row["relationships"].values() if link["data"]}
        return {**answer, "included": [i for i in included if i["id"] in linked]}

    def on_GET(self, parts, params, _):
        last = parts[-1]
        if parts == ["apps"]:
            return self.listing(params, [item("apps", "app-2", {"bundleId": "app.birdo.vpn.other"}), item("apps", "app-1", {"bundleId": "app.birdo.vpn"})])
        if last == "appStoreVersions":
            return self.listing(params, [item("appStoreVersions", i, a) for i, a in self.versions.items()])
        if last == "appStoreVersionLocalizations":
            return self.listing(params, [item(last, "t-" + parts[1][2:], self.texts["t-" + parts[1][2:]])])
        if last == "build":
            build = self.version_build[parts[1]]
            return {"data": item("builds", build, {"version": self.builds[build][1]}) if build else None}
        if last == "appStoreReviewDetail":
            # Apple gives all of it unless the request names the fields.
            wanted = params.get("fields[appStoreReviewDetails]", "notes,contactPhone,demoAccountPassword").split(",")
            return {"data": item("appStoreReviewDetails", "d-mac", {k: v for k, v in self.details["d-mac"].items() if k in wanted})}
        if last == "appInfos":
            return self.listing(params, [item("appInfos", "n-live", {"state": "READY_FOR_DISTRIBUTION"}), item("appInfos", "n-1", {"state": self.info_state})])
        if last == "appInfoLocalizations":
            assert parts[1] == "n-1" or self.info_state != "PREPARE_FOR_SUBMISSION", "the record that can be edited is the one to look at"
            return self.listing(params, [item(last, "l-1", self.info)])
        if last == "builds":
            rows = [item("builds", i, {"version": n, "processingState": s}, preReleaseVersion=("preReleaseVersions", "pre-" + i))
                    for i, (_, n, s) in self.builds.items()]
            return self.listing(params, rows, [item("preReleaseVersions", "pre-" + i, {"platform": p}) for i, (p, _, _) in self.builds.items()])
        if last == "appScreenshotSets":
            return self.listing(params, [item(last, "s-1", {"screenshotDisplayType": "APP_DESKTOP"})])
        if last == "assetLibrary":
            return {"data": item("appAssetLibraries", "library-1", {})}
        if last == "images":
            return self.listing(params, [item("appAssetLibraryImages", i, a) for i, a in self.images.items()])
        if parts[0] == "appAssetLibraryImages":
            image = self.images[parts[1]]
            answer = {"data": item(parts[0], parts[1], dict(image))}
            if image["state"] == "UPLOAD_COMPLETE":  # ready at the next look
                image["state"], image["specId"] = self.after_upload, "mac" if image["size"] == (2880, 1800) else "phone"
            return answer
        if last == "placements":
            if not params.get("cursor"):  # a new look, not the next entry of the same list
                self.now = {p: words.pop(0) if len(words) > 1 else words[0] for p, words in self.places.items()}
            rows = [item("appAssetLibraryPlacements", p, {"state": self.now.get(p, "ACTIVE")} if self.now.get(p, "ACTIVE") else {}, image=("appAssetLibraryImages", i))
                    for p, i, t in self.placements if t == parts[1]]
            return self.listing(params, rows, [item("appAssetLibraryImages", i, a) for i, a in self.images.items()])
        if last == "appAssetLibraryRefData":
            def size(id, w, h):
                return {"specId": id, "dimensions": {"minWidth": w, "maxWidth": w, "minHeight": h, "maxHeight": h}, "alphaAllowed": False}
            limits = [{"groupIds": ["IPHONE_PROFILE"], "maxCount": 99}, {"groupIds": ["X", "MAC_PROFILE"], "maxCount": 10}]
            return {"data": [item(last, "1", {
                "features": [{"featureId": "APP_STORE_VERSIONS", "placementPolicies": [{"placementType": "APP_SCREENSHOT", "groupLimits": limits}]}],
                "imageSpecs": [size("mac", 2880, 1800), size("mac-small", 1280, 800), size("phone", 1290, 2796)],
                "placementTypes": [{"placementTypeId": "APP_SCREENSHOT", "specMappings": [
                    {"placementGroupId": "IPHONE_PROFILE", "specs": ["phone"]},
                    {"placementGroupId": "MAC_PROFILE", "specs": ["mac", "mac-small"]}]}]})]}
        raise AssertionError("the made-up Apple has no GET " + "/".join(parts))

    def on_PATCH(self, parts, _, payload):
        data = payload["data"]
        if parts[-1] == "build":
            self.version_build[parts[1]] = data["id"]
            return None
        if parts[0] == "appAssetLibraryImages":
            image = self.images[parts[1]]
            sent = self.bytes[parts[1]]
            assert len(sent) == image["fileSize"]
            image["size"] = m.png_size(sent)[:2]
            image["state"] = "UPLOAD_COMPLETE"
            return {"data": item(parts[0], parts[1], image)}
        where = {"appStoreVersionLocalizations": self.texts, "appStoreVersions": self.versions, "appStoreReviewDetails": self.details,
                 "appInfoLocalizations": {"l-1": self.info}}[parts[0]][parts[1]]
        where.update(data["attributes"])
        if where.get("description"):  # Apple's side may change line ends
            where["description"] = where["description"].replace("\n", "\r\n")
        return {"data": item(parts[0], parts[1], where)}

    def on_POST(self, parts, _, payload):
        data = payload["data"]
        links = {name: link["data"] for name, link in data["relationships"].items()}
        if parts == ["appAssetLibraryImages"]:
            id, size = "i-%d" % len(self.images), data["attributes"]["fileSize"]
            self.images[id] = {**data["attributes"], "state": "AWAITING_UPLOAD"}
            cut = size // 2
            operations = [{"method": "PUT", "url": "%s/%s?key=%s" % (self.upload_host, id, HIDDEN), "offset": o, "length": n,
                           "requestHeaders": [{"name": "x-part", "value": "1"}]} for o, n in ((0, cut), (cut, size - cut))][self.forgets_a_part:]
            return {"data": item(parts[0], id, {**self.images[id], "uploadOperations": operations})}
        if parts == ["appAssetLibraryPlacements"]:
            assert self.images[links["image"]["id"]]["state"] == "PREPARE_FOR_SUBMISSION", "only a picture that is ready is shown"
            id = "p-%d" % len(self.requests)
            self.placements.insert(0, [id, links["image"]["id"], links["appStoreVersionLocalization"]["id"]])
            self.places[id] = list(self.after_placing)
            return {"data": item(parts[0], id, {})}
        if parts == ["appAssetLibraryPlacementOrderingRequests"]:
            order = [p["id"] for p in links["orderedPlacements"]]
            assert sorted(order) == sorted(p[0] for p in self.placements), "Apple wants all of them"
            self.placements.sort(key=lambda p: order.index(p[0]))
            return {"data": item(parts[0], "o-1", {})}
        return {"data": item(parts[0], "made", {})}

    def on_DELETE(self, parts, *_):
        self.placements = [p for p in self.placements if p[0] != parts[1]]


class Case(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = folder.name
        for file, text in TEXTS.items():
            self.put(file, text + "\n")
        os.mkdir(os.path.join(self.folder, "screenshots"))
        for file in SHOTS:
            self.put("screenshots/" + file, png(salt=file.encode()))
        self.apple = FakeApple()

    def put(self, file, content):
        with open(os.path.join(self.folder, file), "wb") as f:
            f.write(content if isinstance(content, bytes) else content.encode())

    def drop(self, file):
        os.remove(os.path.join(self.folder, file))

    def run_script(self, *args, version="1.4.42"):
        """(exit code, log). In every run of this file the log is checked for what must not be in it."""
        log = io.StringIO()
        phone = (dict(self.apple.versions["v-ios"]), dict(self.apple.texts["t-ios"]), self.apple.version_build["v-ios"])
        with mock.patch.object(m, "send", self.apple), mock.patch.object(m, "make_token", lambda *a: HIDDEN + "-token"), \
                mock.patch.object(m.time, "sleep"), mock.patch.dict(os.environ, ENV), \
                contextlib.redirect_stdout(log), contextlib.redirect_stderr(log):
            code = m.main(["--version", version, "--files", self.folder, "--mode", *args])
        log = log.getvalue()
        self.assertNotIn(HIDDEN, log, "something of Apple's side is in the public log")
        self.assertNotIn("OUR-NOTES", log, "the review notes are in the public log")
        self.assertNotIn("Traceback", log)
        self.assertEqual(phone, (self.apple.versions["v-ios"], self.apple.texts["t-ios"], self.apple.version_build["v-ios"]))
        return code, log

    def nothing_written(self, why, *args, **kwargs):
        code, log = self.run_script(*args, **kwargs)
        self.assertEqual((code, self.apple.writes), (1, []), log)
        self.assertRegex(log, why)
        return log


class TheGoodWay(Case):
    def test_plan_shows_the_difference_and_writes_nothing(self):
        code, log = self.run_script("plan")
        self.assertEqual((code, self.apple.writes), (0, []))
        for line in (r"version 1\.4\.42, PREPARE_FOR_SUBMISSION, can be changed", r"DIFFERENT  description\.txt: .*\n    ours: First line\.\n    ours: Second",
                     "2 lines of ours are not there, 1 lines there are not ours", r"DIFFERENT  review-notes\.txt\n", r"SAME       name\.txt",
                     r"DIFFERENT  build: the page has none, wanted is 10442", r"DIFFERENT  pictures: the page has 1 \(library APPROVED, place ACTIVE\), ours are 01-connect\.png 2880x1800",
                     "DIFFERENT  release type", "DIFFERENT  privacy link", "support link: set", "older picture list for the Mac: exists",
                     "App Privacy answers, the age rating and the subscriptions", "Nothing was submitted or released"):
            self.assertRegex(log, line)
        self.assertNotIn("ours: Last line.", log)

    def test_apply_fills_the_page_and_a_second_apply_has_nothing_to_do(self):
        code, log = self.run_script("apply")
        self.assertEqual(code, 0, log)
        mac = self.apple.texts["t-mac"]
        self.assertEqual(mac["description"].replace("\r\n", "\n"), TEXTS["description.txt"])
        self.assertEqual((mac["keywords"], mac["promotionalText"]), ("vpn,privacy", "Short and new."))
        self.assertEqual((self.apple.versions["v-mac"]["releaseType"], self.apple.version_build["v-mac"]), ("MANUAL", "b-mac"))
        self.assertEqual(self.apple.info["privacyPolicyUrl"], "https://birdo.app/privacy")
        self.assertEqual([self.apple.images[i]["fileName"] for _, i, _ in self.apple.placements], ["mac-" + s for s in SHOTS])
        for file, (image, sent) in zip(SHOTS, sorted(self.apple.bytes.items())):
            self.assertEqual(sent, png(salt=file.encode()))
        self.assertRegex(log, r"Not as in our files: review-notes\.txt, subtitle\.txt\.")
        self.assertIn("Left for a person: review-notes.txt, subtitle.txt", log)
        self.apple.requests.clear()
        self.assertEqual((self.run_script("apply")[0], self.apple.writes), (0, []))

    def test_the_old_picture_leaves_only_when_the_new_ones_are_ready(self):
        for state, why in (("FAILED", r"Apple could not use 01-connect\.png: FAILED"), ("UPLOAD_COMPLETE", "Apple has not finished 01-connect")):
            self.apple = FakeApple()
            self.apple.after_upload = state
            code, log = self.run_script("apply")
            self.assertEqual((code, self.apple.placements), (1, [["p-old", "i-old", "t-mac"]]))
            self.assertRegex(log, why)

    def placed(self):
        return [self.apple.images[i]["fileName"][4:] if "fileName" in self.apple.images[i] else "old" for _, i, _ in self.apple.placements]

    def test_every_word_for_a_finished_place_is_taken(self):
        for word in ("ACTIVE", "PARENT_PREPARE_FOR_SUBMISSION", "PARENT_READY_FOR_REVIEW", "PARENT_WAITING_FOR_REVIEW", "PARENT_IN_REVIEW", "PARENT_APPROVED"):
            self.apple = FakeApple()
            self.apple.places["p-old"], self.apple.after_placing = [word], ["PENDING", "ASSET_PROCESSING", word]
            code, log = self.run_script("apply")
            self.assertEqual((code, self.placed()), (0, list(SHOTS)), log)

    def test_any_other_word_for_a_new_place_ends_it_and_leaves_one_picture_more(self):
        for word in ("FAILED", "INVALID", "INACTIVE", "PARENT_SOMETHING_NEW", "SOMETHING_NEW", None):
            self.apple = FakeApple()
            self.apple.after_placing = ["ASSET_PROCESSING", word]
            code, log = self.run_script("apply")
            self.assertEqual((code, sorted(self.placed())), (1, ["01-connect.png", "old"]), log)
            self.assertIn('Apple says neither "finished" nor "wait" of the new picture 01-connect.png, and no old one was removed. It may stand '
                          'beside the old ones now: library PREPARE_FOR_SUBMISSION, place %s\n' % (word or "NO STATE"), log)
            # The next run goes on with the one that stands there.
            for words in self.apple.places.values():
                words[:] = ["ACTIVE"]
            self.apple.after_placing = ["ACTIVE"]
            self.apple.requests.clear()
            code, log = self.run_script("apply")
            self.assertEqual((code, self.placed(), self.apple.writes.count(("POST", "appAssetLibraryPlacements"))), (0, list(SHOTS), 2), log)
            self.assertNotIn(("POST", "appAssetLibraryImages"), self.apple.writes)

    def test_a_word_for_the_old_pictures_that_is_not_clear_ends_it_before_the_first_picture(self):
        for word, why in (("INACTIVE", "neither \"finished\" nor \"wait\""), (None, "place NO STATE"), ("PENDING", "after 5 minutes, and no picture was touched")):
            self.apple = FakeApple()
            self.apple.places["p-old"] = [word]
            code, log = self.run_script("apply")
            self.assertEqual((code, self.placed(), self.apple.bytes), (1, ["old"], {}), log)
            self.assertIn(why, log)
            self.assertIn("no picture was touched", log)

    def test_the_second_new_picture_waits_for_the_first(self):
        seen, real = [], self.apple.on_POST

        def on_POST(parts, params, payload):
            if parts == ["appAssetLibraryPlacements"]:
                seen.append([self.apple.now.get(p) for p, i, _ in self.apple.placements if i != "i-old"])
            return real(parts, params, payload)
        self.apple.on_POST = on_POST
        self.assertEqual(self.run_script("apply")[0], 0)
        self.assertEqual(seen, [[], ["ACTIVE"], ["ACTIVE", "ACTIVE"]])

    def test_a_new_picture_that_fails_while_the_next_ones_are_waited_for_keeps_the_old_one(self):
        real = self.apple.on_POST
        self.apple.after_placing = ["ACTIVE"]

        def on_POST(parts, params, payload):
            answer = real(parts, params, payload)
            if parts == ["appAssetLibraryPlacements"] and len(self.apple.placements) == 2:
                self.apple.places[answer["data"]["id"]] = ["ACTIVE", "FAILED"]
            return answer
        self.apple.on_POST = on_POST
        code, log = self.run_script("apply")
        self.assertEqual((code, sorted(self.placed())), (1, sorted(SHOTS) + ["old"]), log)
        self.assertIn("not all new pictures stand on the page and are finished, so no old one was removed", log)

    def test_the_library_has_to_be_finished_too(self):
        self.apple.images["i-old"]["state"] = "FAILED"
        code, log = self.run_script("apply")
        self.assertEqual((code, self.placed(), self.apple.bytes), (1, ["old"], {}), log)
        self.assertIn("library FAILED, place ACTIVE", log)

    def test_no_second_one_is_laid_beside_a_new_picture_that_stands_there(self):
        self.apple.after_placing = ["FAILED"]
        self.run_script("apply")
        self.apple.images["i-1"]["state"] = "REJECTED"
        self.apple.requests.clear()
        code, log = self.run_script("apply")
        self.assertEqual((code, sorted(self.placed())), (1, ["01-connect.png", "old"]), log)
        self.assertIn("01-connect.png: is in Apple's library already", log)
        self.assertIn("Apple could not use 01-connect.png: REJECTED", log)

    def test_the_next_run_goes_on_beside_one_of_ours_that_is_not_finished(self):
        self.apple.after_placing = ["FAILED"]
        self.run_script("apply")
        code, log = self.run_script("apply")
        self.assertEqual((code, sorted(self.placed())), (1, ["01-connect.png", "old"]), log)
        self.assertIn("of the new picture 01-connect.png, and no old one was removed", log)

    def test_read_back_is_red_while_a_picture_is_not_finished(self):
        self.run_script("apply")
        place = self.apple.placements[1][0]
        for word in ("PENDING", "FAILED"):
            self.apple.places[place] = [word]
            log = self.run_script("read-back")[1]
            self.assertRegex(log, r"DIFFERENT  pictures: the page has 3 \(.*place %s" % word)

    def test_a_picture_that_apple_could_not_use_is_sent_again(self):
        self.apple.after_upload = "FAILED"
        self.run_script("apply")
        self.apple.after_upload = "PREPARE_FOR_SUBMISSION"
        code, log = self.run_script("apply")
        self.assertEqual((code, len(self.apple.placements)), (0, 3), log)

    def test_a_picture_that_apple_has_is_not_sent_again(self):
        self.run_script("apply")
        self.apple.placements = []
        self.apple.requests.clear()
        code, log = self.run_script("apply")
        self.assertEqual((code, len(self.apple.placements), [w for w in self.apple.writes if "Images" in w[1] or w[0] == "PUT"]), (0, 3, []))
        self.assertIn("01-connect.png: is in Apple's library already", log)

    def test_only_the_order_of_the_pictures_differs(self):
        self.run_script("apply")
        self.apple.placements.reverse()
        self.apple.requests.clear()
        self.assertEqual((self.run_script("apply")[0], self.apple.writes), (0, [("POST", "appAssetLibraryPlacementOrderingRequests")]))

    def test_a_planned_release_day_is_taken_away(self):
        self.apple.versions["v-mac"].update(releaseType="SCHEDULED", earliestReleaseDate="2027-01-07T00:00:00Z")
        self.assertEqual(self.run_script("apply")[0], 0)
        self.assertEqual([self.apple.versions["v-mac"][k] for k in ("releaseType", "earliestReleaseDate")], ["MANUAL", None])

    def test_read_back_is_green_only_when_the_whole_page_is_as_in_the_files(self):
        self.run_script("apply")
        self.assertEqual(self.run_script("read-back")[0], 1)
        # What stays for a person. The line in front of the notes is one that only he wants to have there.
        self.apple.info["subtitle"] = TEXTS["subtitle.txt"]
        self.apple.details["d-mac"]["notes"] = HIDDEN + " first.\r\n\r\n" + NOTES.replace("\n", "\r\n")
        self.apple.requests.clear()
        code, log = self.run_script("read-back")
        self.assertEqual((code, self.apple.writes), (0, []), log)
        self.assertRegex(log, r"SAME       review-notes\.txt\n")
        self.assertIn("The whole page is as in our files.", log)
        for change in (lambda: self.apple.versions["v-mac"].update(releaseType="AFTER_APPROVAL"), lambda: self.apple.placements.pop(),
                       lambda: self.apple.details["d-mac"].update(notes=HIDDEN + "\n" + NOTES + " And more."), lambda: self.drop("name.txt")):
            kept = json.dumps([self.apple.versions, self.apple.placements, self.apple.details])
            change()
            self.assertEqual(self.run_script("read-back")[0], 1)
            self.apple.versions, self.apple.placements, self.apple.details = json.loads(kept)


class TheRefusals(Case):
    def test_there_is_no_mode_that_submits(self):
        for mode in ("submit", "release", "approve"):
            with self.assertRaises(SystemExit) as end:
                self.run_script(mode)
            self.assertEqual((end.exception.code, self.apple.requests), (2, []))

    def test_no_other_request_leaves(self):
        """As if somebody added a line to the script that asks for it."""
        apple = m.Apple(lambda: HIDDEN + "-token")
        for kind, id in (("apps", "app-1"), ("appStoreVersions", "v-mac"), ("appStoreVersionLocalizations", "t-mac"), ("appStoreReviewDetails", "d-mac"),
                         ("appInfoLocalizations", "l-1"), ("appAssetLibraries", "library-1"), ("appAssetLibraryImages", "i-1"),
                         ("appAssetLibraryPlacements", "p-1"), ("builds", "b-mac"), ("reviewSubmissions", "r-1")):
            apple.mine({"type": kind, "id": id})

        def data(kind, id=None, links=None, **attributes):
            entry = {"type": kind, "attributes": attributes}
            entry.update({"id": id} if id else {})
            entry.update({"relationships": {n: {"data": {"type": t, "id": i}} for n, (t, i) in links.items()}} if links else {})
            return {"data": entry}
        version = {"appStoreVersion": ("appStoreVersions", "v-mac")}
        place = {"placementType": "APP_SCREENSHOT", "placementGroup": "MAC_PROFILE"}
        refused = [
            # Submitting and releasing, in all the ways there are.
            ("POST", "reviewSubmissions", data("reviewSubmissions", platform="MAC_OS")),
            ("POST", "reviewSubmissionItems", data("reviewSubmissionItems", links=version)),
            ("PATCH", "reviewSubmissions/r-1", data("reviewSubmissions", "r-1", submitted=True)),
            ("POST", "appStoreVersionSubmissions", data("appStoreVersionSubmissions", links=version)),
            ("POST", "appStoreVersionReleaseRequests", data("appStoreVersionReleaseRequests", links=version)),
            ("POST", "appStoreVersionPhasedReleases", data("appStoreVersionPhasedReleases", links=version)),
            ("PATCH", "appStoreVersions/v-mac", data("appStoreVersions", "v-mac", releaseType="AFTER_APPROVAL")),
            ("PATCH", "appStoreVersions/v-mac", data("appStoreVersions", "v-mac", releaseType="SCHEDULED")),
            ("PATCH", "appStoreVersions/v-mac", data("appStoreVersions", "v-mac", releaseType="MANUAL", earliestReleaseDate="2027-01-07")),
            # Other things of the version, and other versions.
            ("PATCH", "appStoreVersions/v-mac", data("appStoreVersions", "v-mac", versionString="1.4.43")),
            ("PATCH", "appStoreVersions/v-mac", data("appStoreVersions", "v-mac")),
            ("POST", "appStoreVersions", data("appStoreVersions", versionString="1.4.43")),
            ("DELETE", "appStoreVersions/v-mac", None),
            ("PATCH", "appStoreVersions/v-ios", data("appStoreVersions", "v-ios", releaseType="MANUAL")),
            ("PATCH", "appStoreVersions/v-mac", data("appStoreVersions", "v-ios", releaseType="MANUAL")),
            ("PATCH", "appStoreVersionLocalizations/t-ios", data("appStoreVersionLocalizations", "t-ios", keywords="x")),
            ("PATCH", "appStoreVersionLocalizations/t-mac", data("appStoreVersionLocalizations", "t-mac", supportUrl="x")),
            ("PATCH", "appStoreVersions/v-mac/relationships/build", {"data": {"type": "builds", "id": "b-ios"}}),
            ("PATCH", "appStoreVersions/v-mac/relationships/build", {"data": {"type": "builds", "id": "b-mac", "attributes": {"expired": True}}}),
            # The people and the account beside the notes; the name; another link.
            ("PATCH", "appStoreReviewDetails/d-mac", data("appStoreReviewDetails", "d-mac", notes="x", contactPhone="x")),
            ("PATCH", "appInfoLocalizations/l-1", data("appInfoLocalizations", "l-1", name="x")),
            ("PATCH", "appInfoLocalizations/l-1", data("appInfoLocalizations", "l-1", privacyPolicyUrl="https://example.com")),
            # Pictures: only the Mac's, only of this page, and never out of Apple's library.
            ("POST", "appAssetLibraryPlacements", data("appAssetLibraryPlacements", links={
                "image": ("appAssetLibraryImages", "i-1"), "appStoreVersionLocalization": ("appStoreVersionLocalizations", "t-ios")}, **place)),
            ("POST", "appAssetLibraryPlacements", data("appAssetLibraryPlacements", links={
                "image": ("appAssetLibraryImages", "i-1"), "appStoreVersionLocalization": ("appStoreVersionLocalizations", "t-mac")},
                **{**place, "placementGroup": "IPHONE_PROFILE"})),
            ("POST", "appAssetLibraryPlacements", data("appAssetLibraryPlacements", links={"image": ("appAssetLibraryImages", "i-1")}, **place)),
            ("PATCH", "appAssetLibraryImages/i-1", data("appAssetLibraryImages", "i-1", uploaded=1)),
            ("DELETE", "appAssetLibraryPlacements/p-2", None),
            ("DELETE", "appAssetLibraryPlacements/p-1", data("appAssetLibraryPlacements", "p-1", x="x")),
            ("DELETE", "appAssetLibraryImages/i-1", None),
            ("DELETE", "appScreenshotSets/s-1", None),
            # Reading what nobody needs in a log: the contact, the users, the sales.
            ("GET", "appStoreVersions/v-mac/appStoreReviewDetail", None),
            ("GET", "appStoreVersions/v-ios/build", None),
            ("GET", "users", None),
            ("GET", "salesReports", None),
        ]
        with mock.patch.object(m, "send", self.apple):
            for method, path, payload in refused:
                with self.subTest(method=method, path=path, payload=payload), self.assertRaises(m.Refused):
                    apple.call(method, path, None, payload)
            with self.assertRaises(m.Refused):
                apple.call("PATCH", "appStoreVersions/v-mac", {"include": "app"}, data("appStoreVersions", "v-mac", releaseType="MANUAL"))
            self.assertEqual(self.apple.requests, [])
            # The same way in for what is allowed, so that the list above is not refused for something else.
            apple.call("PATCH", "appStoreVersions/v-mac", None, data("appStoreVersions", "v-mac", releaseType="MANUAL", earliestReleaseDate=None))
            apple.call("PATCH", "appStoreVersions/v-mac/relationships/build", None, {"data": {"type": "builds", "id": "b-mac"}})
            apple.call("PATCH", "appStoreReviewDetails/d-mac", None, data("appStoreReviewDetails", "d-mac", notes="x"))
            self.assertEqual(len(self.apple.writes), 3)

    def test_nothing_is_written_while_the_version_is_not_ours_to_change(self):
        for state in ("READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "PENDING_DEVELOPER_RELEASE", "READY_FOR_DISTRIBUTION", "ACCEPTED"):
            self.apple = FakeApple(state)
            self.nothing_written("the version is %s" % state, "apply")
            self.assertEqual(self.run_script("plan")[0], 0)

    def test_another_version_on_the_page_is_compared_and_not_written(self):
        self.apple = FakeApple("DEVELOPER_REJECTED", version="1.4.40")
        self.nothing_written("the page is at another version.*ASC — create version.*1\\.4\\.42", "apply")
        code, log = self.run_script("plan")
        self.assertEqual(code, 0)
        self.assertRegex(log, r"version 1\.4\.40, DEVELOPER_REJECTED(.|\n)*Not as in our files: version, ")
        self.apple = FakeApple("IN_REVIEW", version="1.4.40")
        self.nothing_written(r"the Mac has no version 1\.4\.42 and none that can be changed", "plan")

    def test_only_a_processed_mac_build_is_attached(self):
        for state in ("PROCESSING", "INVALID"):
            self.apple.builds["b-mac"] = ("MAC_OS", "10442", state)
            self.nothing_written("no processed Mac build 10442", "apply")
        del self.apple.builds["b-mac"]
        self.nothing_written("no processed Mac build 10442", "apply")

    def test_a_missing_file_stops_apply_before_the_first_write(self):
        self.drop("keywords.txt")
        for shot in SHOTS:
            self.drop("screenshots/" + shot)
        self.nothing_written(r"files are missing: keywords\.txt, screenshots/\*\.png", "apply")
        code, log = self.run_script("plan")
        self.assertEqual(code, 0)
        self.assertRegex(log, r"NO FILE    keywords\.txt\n(.|\n)*NO FILE    pictures\n")
        self.assertEqual(self.run_script("read-back")[0], 1)

    def test_files_that_apple_would_refuse_never_get_there(self):
        for file, content, why in (
                ("keywords.txt", "\u00e9" * 50 + "x\n", r"keywords\.txt has 101 of 100 bytes"),
                ("description.txt", "x" * 4001 + "\n", r"description\.txt has 4001 of 4000 characters"),
                ("promotional-text.txt", "x" * 171, r"promotional-text\.txt has 171 of 170 characters"),
                ("name.txt", "x" * 31, r"name\.txt has 31 of 30 characters"),
                ("review-notes.txt", NOTES + "\u00e9" * 2000, r"review-notes\.txt has \d+ of 4000 bytes"),
                ("review-notes.txt", NOTES.replace("10442", "10441"), r"does not name 1\.4\.42 \(10442\)"),
                ("description.txt", "a\r\nb\n", "a CR"), ("description.txt", "\ufeffa\n", "a BOM"), ("description.txt", "a @@DATE@@\n", "an open place"),
                ("description.txt", "a\n\n", "a space around it"), ("description.txt", "\n", "is empty"),
                ("screenshots/02-servers.png", png(colour=6), "has an alpha channel"),
                ("screenshots/02-servers.png", png(extra=b"\0\0\0\6tRNS\0\0\0\0\0\0\0\0\0\0"), "has an alpha channel"),
                ("screenshots/02-servers.png", b"\xff\xd8\xff\xe0 a jpeg", "is not a PNG")):
            with self.subTest(file=file, why=why):
                with open(os.path.join(self.folder, file), "rb") as f:
                    kept = f.read()
                self.put(file, content)
                self.nothing_written(why, "plan")
                self.assertEqual(self.apple.requests, [])
                self.put(file, kept)
        for file, limit in (("description.txt", 4000), ("promotional-text.txt", 170)):
            self.put(file, "\u00e9" * limit + "\n")
        self.assertEqual(self.run_script("plan")[0], 0)

    def test_pictures_must_have_a_size_for_the_mac_and_room_on_the_page(self):
        self.put("screenshots/02-servers.png", png(1290, 2796))
        self.nothing_written("no Mac picture of 1290x2796: 02-servers.png", "apply")
        self.put("screenshots/02-servers.png", png())
        self.apple.placements = [["p-%d" % n, "i-old", "t-mac"] for n in range(8)]
        self.nothing_written("more than 10", "apply")

    def test_apple_has_the_last_word_on_a_picture(self):
        self.put("screenshots/02-servers.png", png(1280, 800))  # the made-up Apple calls everything but 2880x1800 a phone's
        code, log = self.run_script("apply")
        self.assertEqual((code, self.apple.placements), (1, [["p-old", "i-old", "t-mac"]]))
        self.assertRegex(log, r"does not take 02-servers\.png as a picture of a Mac app")

    def test_the_notes_are_left_alone_unless_they_came_from_the_file(self):
        def notes_after(notes, *args):
            self.apple = FakeApple()
            self.apple.details["d-mac"]["notes"] = notes
            code, log = self.run_script("apply", *args)
            self.assertEqual(code, 0, log)
            self.assertEqual("Left for a person: review-notes.txt" in log, self.apple.details["d-mac"]["notes"] != NOTES)
            return self.apple.details["d-mac"]["notes"]
        by_hand, older = HIDDEN + " for 1.4.40 (10440)", HIDDEN + " and 1.4.42 (10442), an older wording"
        self.assertEqual([notes_after(n) for n in (by_hand, older, "")], [by_hand, older, ""])
        self.assertEqual([notes_after(n, "--replace-notes") for n in (by_hand, HIDDEN, older, "")], [by_hand, HIDDEN, NOTES, NOTES])
        self.assertEqual(self.apple.details["d-mac"]["contactPhone"], HIDDEN)

    def test_of_an_error_only_the_code_and_the_field_are_shown(self):
        body = {"errors": [{"code": "ENTITY_ERROR.ATTRIBUTE.INVALID", "title": HIDDEN, "detail": "'%s' is not valid" % HIDDEN,
                            "source": {"pointer": "/data/attributes/description"}},
                           {"code": HIDDEN + " words", "source": {"pointer": "/data/" + HIDDEN + "/1"}}]}
        self.apple.fail["PATCH", "appStoreVersionLocalizations"] = 409, json.dumps(body).encode()
        code, log = self.run_script("apply")
        self.assertEqual(code, 1)
        self.assertIn("::error::App Store Connect answered HTTP 409 ENTITY_ERROR.ATTRIBUTE.INVALID /data/attributes/description\n", log)
        for answer in ((500, HIDDEN.encode()), (401, b'{"errors": "%s"}' % HIDDEN.encode()), OSError("no way to https://%s" % HIDDEN),
                       (200, b"{%s" % HIDDEN.encode()), (302, b"")):
            for verb, part in (("GET", "apps"), ("GET", "appStoreReviewDetail"), ("PATCH", "appInfoLocalizations"), ("PUT", "upload")):
                self.apple = FakeApple()
                self.apple.fail[verb, part] = answer
                code, log = self.run_script("apply")
                self.assertEqual((code, log.count("::error::")), (1, 1), log)
                if verb == "PUT" and answer in ((500, HIDDEN.encode()), (302, b"")):
                    self.assertIn("the upload of 01-connect.png ended with HTTP %d" % answer[0], log)

    def test_the_privacy_link_is_left_alone_while_it_cannot_be_changed(self):
        self.apple.info_state = "IN_REVIEW"
        code, log = self.run_script("apply")
        self.assertEqual((code, [w for w in self.apple.writes if "appInfo" in w[1]]), (1, []))
        self.assertRegex(log, "Not as in our files: .*privacy link")

    def test_a_picture_is_sent_whole_or_not_at_all(self):
        self.apple.forgets_a_part = True
        code, log = self.run_script("apply")
        self.assertEqual((code, [w for w in self.apple.writes if w[0] == "PUT"]), (1, []))
        self.assertIn("more or fewer bytes than 01-connect.png has", log)

    def test_the_pictures_go_to_apple_only(self):
        for host in ("https://apple.com.example.org", "http://northamerica-1.object-storage.apple.com", "https://notapple.com"):
            self.apple = FakeApple()
            self.apple.upload_host = host
            code, log = self.run_script("apply")
            self.assertEqual((code, [w for w in self.apple.writes if w[0] == "PUT"]), (1, []))
            self.assertIn("an upload to somewhere else than Apple", log)

    def test_a_redirect_is_not_followed(self):
        self.assertIsNone(m.NoRedirect().redirect_request(None, None, 302, "", {}, "https://example.org"))

    def test_it_says_what_is_missing_before_it_asks_apple(self):
        for name in ENV:
            with mock.patch.dict(ENV, {name: ""}):
                self.nothing_written("not set: " + name, "plan")
        with mock.patch.dict(ENV, {"APPSTORE_API_KEY_BASE64": base64.b64encode(HIDDEN.encode()).decode()}):
            self.nothing_written("APPSTORE_API_KEY_BASE64 is not a PEM private key", "plan")
        for version in ("1.4", "1.4.42; x", "1.4.420", ""):
            self.nothing_written("must look like 1.4.42", "plan", version=version)
        self.assertEqual(self.apple.requests, [])


class TheWorkflow(unittest.TestCase):
    """The workflow that runs it, read as text."""

    def test_it_can_ask_for_nothing_but_the_three_modes(self):
        with open(os.path.join(HERE, "..", "..", ".github", "workflows", "asc-store-page.yml"), encoding="utf-8") as f:
            text = f.read()
        self.assertRegex(text, r"\n        options: \[plan, apply, read-back\]\n        default: plan\n")
        self.assertNotIn("${{ inputs.", re.sub(r"\n +[A-Z_]+: \$\{\{ inputs\.\w+ \}\}|\n +group: .*|\n +name: .*", "", text), "inputs reach the shell as data")
        self.assertEqual(sorted(re.findall(r"secrets\.(\w+)", text)), sorted(ENV))
        self.assertIn("\n    if: github.ref == 'refs/heads/main'\n", text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
