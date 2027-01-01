#!/usr/bin/env python3
"""Compare the Mac App Store page with this repository's files, and fill it.

  store-assets/mac-app-store/en-US/description.txt        4000 characters at most
  store-assets/mac-app-store/en-US/keywords.txt           100 bytes
  store-assets/mac-app-store/en-US/promotional-text.txt   170 characters
  store-assets/mac-app-store/en-US/review-notes.txt       4000 bytes, for App Review
  store-assets/mac-app-store/en-US/name.txt, subtitle.txt 30 characters, compared only
  store-assets/mac-app-store/en-US/screenshots/*.png      the pictures, in the order of their names

Modes:
  plan       Reads the page and says what differs. Changes nothing. Exit 0.
  apply      Writes what differs, then reads the page again. Exit 1 if anything
             it had to write is not there. All files must be in place, the
             version must stand on the page and be editable, and its build must
             be processed: otherwise it stops before the first write.
  read-back  As plan, but exit 1 unless the whole page is as in the files. For
             the last look before somebody hands the version in.

IT NEVER SUBMITS AND NEVER RELEASES. Handing a version to App Review and
releasing it are done by hand in App Store Connect. That does not rest on this
file having no code for it: every request goes through permit(), which knows the
few writes this script needs (WRITES) and refuses any other before it leaves,
and any write to something that was not read as a part of the Mac page before.
The release type can only be set to MANUAL, so an approval releases nothing.

THE LOG IS PUBLIC. The page's own text is never printed, because it may not be
published yet: the log holds lengths, states and lines of our own files. About
the review notes it says SAME or DIFFERENT and nothing else. The contact and the
sign-in data beside them are not even asked for. Of an error only Apple's code
and the field are printed, never its text, and no upload address.

The review notes are written only with --replace-notes, and only over empty notes
or notes that came from this file (see NOTES_SINCE). Notes that a person wrote
stay; a line that he added to ours goes with ours. The name, the subtitle and the
privacy link belong to the iPhone's page too; only the link is ever written, and
only to PRIVACY_LINK.

Uses the three secrets altool uses: APPSTORE_API_KEY_BASE64, APPSTORE_API_KEY_ID,
APPSTORE_API_ISSUER_ID. Standard library and openssl only. The pictures go
through Apple's App Asset Library (its screenshot sets are deprecated).

Usage: asc_store_page.py --mode plan|apply|read-back --version 1.4.42 [--replace-notes]
Test:  python3 scripts/tests/asc_store_page_test.py (Android CI "CI gate self-tests")
"""
import argparse
import base64
import difflib
import hashlib
import json
import os
import re
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from asc_create_version import make_token  # noqa: E402

API = "https://api.appstoreconnect.apple.com/v1/"
BUNDLE_ID = "app.birdo.vpn"
PLATFORM = "MAC_OS"
LOCALE = "en-US"
FILES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "store-assets", "mac-app-store", LOCALE)
PRIVACY_LINK = "https://birdo.app/privacy"
PICTURE_TYPE, PICTURE_GROUP, PICTURE_CATEGORY = "APP_SCREENSHOT", "MAC_PROFILE", "APP_SCREENSHOTS_AND_PREVIEWS"
OLD_PICTURE_LIST = "APP_DESKTOP"

# file: (what the page calls it, limit, counted in)
TEXTS = {
    "description.txt": ("description", 4000, "characters"),
    "keywords.txt": ("keywords", 100, "bytes"),
    "promotional-text.txt": ("promotionalText", 170, "characters"),
    "review-notes.txt": ("notes", 4000, "bytes"),
    "name.txt": ("name", 30, "characters"),
    "subtitle.txt": ("subtitle", 30, "characters"),
}
ON_THE_VERSION = ("description.txt", "keywords.txt", "promotional-text.txt")
# What apply leaves to a person when it differs.
BY_HAND = ("review-notes.txt", "name.txt", "subtitle.txt")
# The first version whose notes come from review-notes.txt. They name their
# version, as in "1.4.42 (10442)". Notes that name none, or only older ones,
# were written by hand and are replaced by hand.
NOTES_SINCE = (1, 4, 42)

# A version that App Review holds, or that somebody has begun to hand in
# (READY_FOR_REVIEW), is left alone.
EDITABLE = {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY"}
# A picture in Apple's library that can be shown on the page.
PICTURE_READY = {"COMPLETE", "PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "ACCEPTED", "APPROVED"}
# The same for its place on the page. Apple's documentation has the five PARENT_ words, ASSET_PROCESSING and FAILED. Its
# server gives others, too, and Apple does not say what they mean: https://developer.apple.com/forums/thread/856375. That
# ACTIVE is a finished one, and PENDING one to wait for, is how we read them. Any other word, or none, is neither.
PLACE_READY = {"ACTIVE", "PARENT_PREPARE_FOR_SUBMISSION", "PARENT_READY_FOR_REVIEW", "PARENT_WAITING_FOR_REVIEW", "PARENT_IN_REVIEW", "PARENT_APPROVED"}
PLACE_WAITS = {"ASSET_PROCESSING", "PENDING"}

ANY = object()
# Every write there is. Method and path (ID is an id that this run has read or
# made): the type of the data, the attributes with the only value they may have,
# and the types behind the relationships. permit() refuses everything else.
WRITES = {
    ("PATCH", "appStoreVersionLocalizations/ID"):
        ("appStoreVersionLocalizations", {"description": ANY, "keywords": ANY, "promotionalText": ANY}, {}),
    ("PATCH", "appStoreVersions/ID"):
        ("appStoreVersions", {"releaseType": "MANUAL", "earliestReleaseDate": None}, {}),
    ("PATCH", "appStoreVersions/ID/relationships/build"): ("builds", {}, {}),
    ("PATCH", "appStoreReviewDetails/ID"): ("appStoreReviewDetails", {"notes": ANY}, {}),
    ("PATCH", "appInfoLocalizations/ID"): ("appInfoLocalizations", {"privacyPolicyUrl": PRIVACY_LINK}, {}),
    ("POST", "appAssetLibraryImages"):
        ("appAssetLibraryImages",
         {"fileName": ANY, "fileSize": ANY, "referenceName": ANY, "category": PICTURE_CATEGORY},
         {"assetLibrary": "appAssetLibraries"}),
    ("PATCH", "appAssetLibraryImages/ID"): ("appAssetLibraryImages", {"uploaded": True}, {}),
    ("POST", "appAssetLibraryPlacements"):
        ("appAssetLibraryPlacements", {"placementType": PICTURE_TYPE, "placementGroup": PICTURE_GROUP},
         {"image": "appAssetLibraryImages", "appStoreVersionLocalization": "appStoreVersionLocalizations"}),
    ("POST", "appAssetLibraryPlacementOrderingRequests"):
        ("appAssetLibraryPlacementOrderingRequests", {"placementGroup": PICTURE_GROUP},
         {"orderedPlacements": "appAssetLibraryPlacements", "appStoreVersionLocalization": "appStoreVersionLocalizations"}),
    ("DELETE", "appAssetLibraryPlacements/ID"): (None, {}, {}),
}
READS = {
    "apps", "apps/ID/appStoreVersions", "apps/ID/appInfos", "apps/ID/assetLibrary", "builds",
    "appStoreVersions/ID/appStoreVersionLocalizations", "appStoreVersions/ID/build",
    "appStoreVersions/ID/appStoreReviewDetail", "appInfos/ID/appInfoLocalizations",
    "appStoreVersionLocalizations/ID/placements", "appStoreVersionLocalizations/ID/appScreenshotSets",
    "appAssetLibraryRefData", "appAssetLibraries/ID/images", "appAssetLibraryImages/ID",
}


class Refused(Exception):
    """This script does not send such a request."""


class Stop(Exception):
    """Ends the run with a message that may stand in a public log."""


class AppleError(Exception):
    def __init__(self, status, codes=()):
        super().__init__("App Store Connect answered HTTP %s%s" % (status, "".join(" " + c for c in codes)))
        self.status = status


def permit(method, path, params, payload, own):
    """Raises Refused unless this is one of READS or WRITES, on things in `own`.

    `own` maps a type to the ids of it that belong to the Mac page. They are put
    there where they are read or made, so another id, such as the iPhone
    version's, is refused like an unknown request.
    """
    parts = path.split("/")
    shape = "/".join([parts[0]] + ["ID"] * (len(parts) > 1) + parts[2:])

    def refuse(why):
        raise Refused("refused, nothing was sent: %s %s, %s" % (method, shape, why))

    if len(parts) > 1 and parts[1] not in own.get(parts[0], ()):
        refuse("not a part of the Mac page")
    if method == "GET":
        if shape not in READS or payload is not None:
            refuse("this script does not read that")
        if shape.endswith("/appStoreReviewDetail") and params != {"fields[appStoreReviewDetails]": "notes"}:
            refuse("only the notes are asked for, never the contact or the sign-in data")
        return
    if (method, shape) not in WRITES:
        refuse("this script never does that. Submitting and releasing are done by hand in App Store Connect")
    kind, attributes, relationships = WRITES[method, shape]
    if params:
        refuse("a write takes no parameters")
    if method == "DELETE":
        if payload is not None:
            refuse("a deletion takes no data")
        return
    data = payload["data"]
    if shape.endswith("/relationships/build"):
        if payload != {"data": {"type": kind, "id": data["id"]}} or data["id"] not in own.get(kind, ()):
            refuse("not a processed Mac build of this version")
        return
    named = {"type", "id"} if method == "PATCH" else {"type"}
    if set(payload) != {"data"} or set(data) - {"attributes", "relationships"} != named or data["type"] != kind:
        refuse("unexpected data")
    if method == "PATCH" and data["id"] != parts[1]:
        refuse("the data name another id")
    sent = data.get("attributes") or {}
    if not sent:
        refuse("nothing to write")
    for name, value in sent.items():
        only = attributes.get(name, Refused)
        if only is not ANY and (type(value) is not type(only) or value != only):
            refuse("the attribute %s is never written, or not with this value" % name)
    links = data.get("relationships") or {}
    if set(links) != set(relationships):
        refuse("unexpected relationships")
    for name, link in links.items():
        for target in link["data"] if isinstance(link["data"], list) else [link["data"]]:
            if target["type"] != relationships[name] or target["id"] not in own.get(target["type"], ()):
                refuse("%s is not a part of the Mac page" % name)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """The token must not follow a redirect to another address."""

    def redirect_request(self, *args, **kwargs):
        return None


def send(method, url, headers, body):
    """(status, body) of one request. The test puts a made-up Apple here."""
    request = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.build_opener(NoRedirect).open(request, timeout=120) as answer:
            return answer.status, answer.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def error_codes(raw):
    """Apple's codes and field names out of an error, never its sentences: those can repeat what was sent."""
    try:
        errors = json.loads(raw)["errors"]
        found = [part for e in errors for part in (e.get("code") or "", (e.get("source") or {}).get("pointer") or "")]
    except (ValueError, KeyError, TypeError, AttributeError):
        return []
    return [part for part in found if re.fullmatch(r"[A-Z][A-Z_.]{0,120}|/data(/[A-Za-z]{1,40}){1,3}", part)]


class Apple:
    def __init__(self, token):
        self.token = token  # a function: a token lasts 15 minutes, a run with pictures may take longer
        self.own = {}

    def mine(self, item):
        self.own.setdefault(item["type"], set()).add(item["id"])
        return item

    def call(self, method, path, params=None, payload=None):
        permit(method, path, params or {}, payload, self.own)
        headers = {"Authorization": "Bearer " + self.token()}
        body = None
        if payload is not None:
            headers["Content-Type"], body = "application/json", json.dumps(payload).encode()
        status, raw = send(method, API + path + ("?" + urllib.parse.urlencode(params) if params else ""), headers, body)
        if status // 100 != 2:
            raise AppleError(status, error_codes(raw))
        return json.loads(raw) if raw else {}

    def get(self, path, params=None):
        return self.call("GET", path, params)

    def listed(self, path, params):
        """All entries of a list, and what was included with them, over all pages of the answer."""
        params, rows, included = {"limit": 200, **params}, [], []
        while True:
            answer = self.get(path, params)
            rows += answer.get("data") or []
            included += answer.get("included") or []
            more = (answer.get("links") or {}).get("next")
            if not more:
                return rows, included
            params["cursor"] = urllib.parse.parse_qs(urllib.parse.urlsplit(more).query)["cursor"][0]

    def write(self, method, path, attributes, relationships=None):
        parts = path.split("/")
        data = {"type": parts[0], "attributes": attributes}
        if method == "PATCH":
            data["id"] = parts[1]
        if relationships:
            data["relationships"] = {
                name: {"data": [{"type": kind, "id": i} for i in ids] if isinstance(ids, list) else {"type": kind, "id": ids}}
                for name, (kind, ids) in relationships.items()}
        return self.call(method, path, None, {"data": data}).get("data")


def state_of(item):
    a = item["attributes"]
    state = a.get("appVersionState") or a.get("appStoreState") or a.get("state") or ""
    return state if re.fullmatch(r"[A-Z_]{3,60}", state) else "UNKNOWN"


# ── Our files ────────────────────────────────────────────────────────────────

def png_size(data):
    """(width, height, whether it has an alpha channel or a transparent colour)."""
    if data[:8] != b"\x89PNG\r\n\x1a\n" or data[12:16] != b"IHDR":
        raise ValueError("not a PNG")
    width, height, _, colour = struct.unpack(">IIBB", data[16:26])
    return width, height, colour in (4, 6) or b"tRNS" in data[:data.find(b"IDAT")]


class Ours:
    """The files, checked before anything is asked of Apple."""

    def __init__(self, folder, version):
        self.texts, self.pictures, self.missing, faults = {}, [], [], []
        major, minor, patch = map(int, version.split("."))
        self.build = str(major * 10000 + minor * 100 + patch)
        for file, (_, limit, unit) in TEXTS.items():
            try:
                with open(os.path.join(folder, file), "rb") as f:
                    text = f.read().decode("utf-8")
            except FileNotFoundError:
                self.missing.append(file)
                continue
            text = text[:-1] if text.endswith("\n") else text  # the last line's end belongs to the file, not to the text
            length = len(text) if unit == "characters" else len(text.encode())
            if length > limit:
                faults.append("%s has %d of %d %s" % (file, length, limit, unit))
            if not text or text != text.strip() or "\r" in text or "\ufeff" in text or "@@" in text:
                faults.append("%s is empty, or has a space around it, a CR, a BOM or an open place @@" % file)
            self.texts[file] = text
        if "review-notes.txt" in self.texts and "%s (%s)" % (version, self.build) not in self.texts["review-notes.txt"]:
            faults.append("review-notes.txt does not name %s (%s)" % (version, self.build))
        shots = os.path.join(folder, "screenshots")
        for file in sorted(os.listdir(shots)) if os.path.isdir(shots) else []:
            with open(os.path.join(shots, file), "rb") as f:
                data = f.read()
            try:
                width, height, clear = png_size(data)
            except (ValueError, struct.error):
                faults.append("screenshots/%s is not a PNG" % file)
                continue
            if clear:
                faults.append("screenshots/%s has an alpha channel, which Apple refuses" % file)
            # Apple keeps no checksum of a picture, so its name in Apple's library carries ours.
            name = "mac-%s %s" % (file.rsplit(".", 1)[0], hashlib.sha256(data).hexdigest()[:20])
            self.pictures.append({"file": file, "data": data, "size": (width, height), "reference": name})
        if not self.pictures:
            self.missing.append("screenshots/*.png")
        if faults:
            raise Stop("our files are not in order: " + "; ".join(faults))


# ── The page ─────────────────────────────────────────────────────────────────

class Page:
    """What App Store Connect holds for the Mac, read once."""

    def __init__(self, apple, version):
        self.apple = apple
        apps, _ = apple.listed("apps", {"filter[bundleId]": BUNDLE_ID, "fields[apps]": "bundleId"})
        apps = [a for a in apps if a["attributes"].get("bundleId") == BUNDLE_ID]
        if len(apps) != 1:
            raise Stop("found %d apps with the bundle id %s" % (len(apps), BUNDLE_ID))
        self.app = apple.mine(apps[0])["id"]

        versions, _ = apple.listed("apps/%s/appStoreVersions" % self.app, {
            "filter[platform]": PLATFORM,
            "fields[appStoreVersions]": "platform,versionString,appStoreState,appVersionState,releaseType,earliestReleaseDate"})
        versions = [v for v in versions if v["attributes"].get("platform") == PLATFORM]
        wanted = [v for v in versions if v["attributes"].get("versionString") == version]
        chosen = wanted + [v for v in versions if state_of(v) in EDITABLE]
        if not chosen:
            raise Stop("the Mac has no version %s and none that can be changed" % version)
        self.is_wanted = bool(wanted)
        self.version = apple.mine(chosen[0])["id"]
        self.attributes = chosen[0]["attributes"]
        self.state = state_of(chosen[0])
        self.editable = self.state in EDITABLE

        rows, _ = apple.listed("appStoreVersions/%s/appStoreVersionLocalizations" % self.version, {
            "fields[appStoreVersionLocalizations]": "locale,description,keywords,promotionalText,supportUrl"})
        self.other_languages = sum(1 for r in rows if r["attributes"].get("locale") != LOCALE)
        rows = [r for r in rows if r["attributes"].get("locale") == LOCALE]
        if len(rows) != 1:
            raise Stop("the version has no %s texts yet. Add the language once in App Store Connect" % LOCALE)
        self.texts_id, self.texts = apple.mine(rows[0])["id"], rows[0]["attributes"]

        build = apple.get("appStoreVersions/%s/build" % self.version, {"fields[builds]": "version"}).get("data") or {}
        self.build = (build.get("attributes") or {}).get("version")

        try:
            detail = apple.get("appStoreVersions/%s/appStoreReviewDetail" % self.version,
                               {"fields[appStoreReviewDetails]": "notes"}).get("data")
        except AppleError as e:
            if e.status != 404:
                raise
            detail = None
        self.notes_id = apple.mine(detail)["id"] if detail else None
        self.notes = (detail or {}).get("attributes", {}).get("notes")

        # The name, the subtitle and the privacy link: one record for the iPhone and the Mac.
        infos, _ = apple.listed("apps/%s/appInfos" % self.app, {"fields[appInfos]": "state"})
        infos.sort(key=lambda i: state_of(i) not in EDITABLE)
        self.info, self.info_id, self.info_editable = {}, None, False
        if infos:
            self.info_editable = state_of(infos[0]) in EDITABLE
            rows, _ = apple.listed("appInfos/%s/appInfoLocalizations" % apple.mine(infos[0])["id"], {
                "fields[appInfoLocalizations]": "locale,name,subtitle,privacyPolicyUrl"})
            for row in rows:
                if row["attributes"].get("locale") == LOCALE:
                    self.info_id, self.info = apple.mine(row)["id"], row["attributes"]

        self.pictures = self.placed()

    def placed(self):
        """The pictures of the page, in its order, with Apple's words for them in its library (state) and here (place)."""
        rows, included = self.apple.listed("appStoreVersionLocalizations/%s/placements" % self.texts_id, {
            "filter[placementType]": PICTURE_TYPE, "filter[placementGroup]": PICTURE_GROUP, "sort": "placementGroupPosition",
            "include": "image", "fields[appAssetLibraryPlacements]": "state,image",
            "fields[appAssetLibraryImages]": "referenceName,fileSize,state"})
        images = {i["id"]: i["attributes"] for i in included if i["type"] == "appAssetLibraryImages"}
        pictures = []
        for row in rows:
            image = ((row.get("relationships") or {}).get("image") or {}).get("data") or {}
            pictures.append({**images.get(image.get("id"), {}), "placement": self.apple.mine(row)["id"], "image": image.get("id"),
                             "place": row["attributes"].get("state")})
        return pictures

    def old_picture_list(self):
        """Whether Apple's deprecated picture list for the Mac is still there. A note, no more."""
        try:
            sets, _ = self.apple.listed("appStoreVersionLocalizations/%s/appScreenshotSets" % self.texts_id,
                                        {"fields[appScreenshotSets]": "screenshotDisplayType"})
        except AppleError as e:
            return "could not be read (%s)" % e
        return "exists" if any(s["attributes"].get("screenshotDisplayType") == OLD_PICTURE_LIST for s in sets) else "does not exist"


def finished(picture):
    """Processed at Apple, in the library and at its place on the page."""
    return picture.get("state") in PICTURE_READY and picture["place"] in PLACE_READY


def states_of(pictures):
    """Apple's words for these pictures, each pair once, for the log."""
    def word(text):
        return text if re.fullmatch(r"[A-Z_]{3,60}", text or "") else "UNKNOWN" if text else "NO STATE"
    return ", ".join(sorted({"library %s, place %s" % (word(p.get("state")), word(p["place"])) for p in pictures}))


def flat(text):
    """Line ends and the very end of a text may come back changed; nothing else may."""
    return (text or "").replace("\r\n", "\n").replace("\r", "\n").rstrip()


def compare(page, ours):
    """{part: (same, what may be printed)}, `same` is None for a file we do not have. Never a word of the page's own text."""
    found = {}
    for file, (name, _, _) in TEXTS.items():
        if file not in ours.texts:
            found[file] = (None, "")
            continue
        mine, theirs = flat(ours.texts[file]), flat({**page.texts, **page.info, "notes": page.notes}.get(name))
        if file == "review-notes.txt":
            # A paragraph that was put in front by hand does not make them different.
            found[file] = (mine in (theirs, theirs.partition("\n\n")[2]), "")
            continue
        detail = ["the page has %d characters, our file %d" % (len(theirs), len(mine))]
        if theirs != mine and "\n" in mine:
            steps = difflib.SequenceMatcher(None, theirs.split("\n"), mine.split("\n"), autojunk=False).get_opcodes()
            new = [line for op, _, _, a, b in steps if op != "equal" for line in mine.split("\n")[a:b] if line]
            gone = [line for op, a, b, _, _ in steps if op != "equal" for line in theirs.split("\n")[a:b] if line]
            detail[0] += "; %d lines of ours are not there, %d lines there are not ours" % (len(new), len(gone))
            detail += ["    ours: " + line[:200] for line in new[:20]]
        found[file] = (theirs == mine, "\n".join(detail))
    manual = page.attributes.get("releaseType") == "MANUAL"
    found["release type"] = (manual, "" if manual else "the page would release it without a person")
    found["build"] = (page.build == ours.build, "the page has %s, wanted is %s" % (
        page.build if re.fullmatch(r"[0-9.]{1,20}", page.build or "") else "none", ours.build))
    found["pictures"] = (None, "")
    if ours.pictures:
        there = [(p.get("referenceName"), p.get("fileSize")) for p in page.pictures]
        found["pictures"] = (there == [(p["reference"], len(p["data"])) for p in ours.pictures] and all(map(finished, page.pictures)),
                             "the page has %d (%s), ours are %s" % (len(there), states_of(page.pictures) or "none", ", ".join(
                                 "%s %dx%d" % ((p["file"],) + p["size"]) for p in ours.pictures)))
    found["privacy link"] = (page.info.get("privacyPolicyUrl") == PRIVACY_LINK, "")
    return found


def show(page, found):
    print("Mac page: version %s, %s, %s" % (page.attributes.get("versionString"), page.state,
                                           "can be changed" if page.editable else "cannot be changed now"))
    for part, (same, detail) in found.items():
        print("%s  %s%s" % ({True: "SAME     ", False: "DIFFERENT", None: "NO FILE  "}[same], part, ": " + detail if detail else ""))
    if page.other_languages:
        print("NOTE  the page has %d other language(s), which this script does not look at" % page.other_languages)
    print("NOTE  support link: %s. Apple's older picture list for the Mac: %s." % (
        "set" if page.texts.get("supportUrl") else "NOT SET", page.old_picture_list()))
    print("NOTE  not looked at: What's New, the App Privacy answers, the age rating and the subscriptions of this version.")


# ── Writing ──────────────────────────────────────────────────────────────────

def find_build(apple, app, number):
    """The id of the processed Mac build with this number. iPhone and Mac share build numbers (MR-2691)."""
    rows, included = apple.listed("builds", {
        "filter[app]": app, "filter[version]": number, "filter[preReleaseVersion.platform]": PLATFORM,
        "include": "preReleaseVersion", "fields[builds]": "version,processingState,preReleaseVersion",
        "fields[preReleaseVersions]": "platform"})
    macs = {i["id"] for i in included if i["type"] == "preReleaseVersions" and i["attributes"].get("platform") == PLATFORM}
    for row in rows:
        release = ((row.get("relationships") or {}).get("preReleaseVersion") or {}).get("data") or {}
        if release.get("id") in macs and row["attributes"].get("version") == number \
                and row["attributes"].get("processingState") == "VALID":
            return apple.mine(row)["id"]
    return None


def picture_rules(apple):
    """(ids of the picture kinds the Mac takes, their sizes, the most pictures), from Apple's own table."""
    table = apple.get("appAssetLibraryRefData", {"filter[features]": "APP_STORE_VERSIONS"})["data"][0]["attributes"]
    kinds = {spec for kind in table["placementTypes"] if kind["placementTypeId"] == PICTURE_TYPE
             for group in kind["specMappings"] if group["placementGroupId"] == PICTURE_GROUP for spec in group["specs"]}
    sizes = {(s["dimensions"]["maxWidth"], s["dimensions"]["maxHeight"]) for s in table["imageSpecs"] if s["specId"] in kinds}
    most = [limit["maxCount"] for feature in table["features"] if feature["featureId"] == "APP_STORE_VERSIONS"
            for policy in feature["placementPolicies"] if policy["placementType"] == PICTURE_TYPE
            for limit in policy["groupLimits"] if PICTURE_GROUP in limit["groupIds"]]
    if not sizes or not most:
        raise Stop("Apple's table of picture sizes says nothing about the Mac")
    return kinds, sizes, min(most)


def upload(apple, library, picture):
    """Puts one picture into Apple's library and returns its id."""
    data = picture["data"]
    image = apple.mine(apple.write("POST", "appAssetLibraryImages", {
        "fileName": "mac-" + picture["file"], "fileSize": len(data),
        "category": PICTURE_CATEGORY, "referenceName": picture["reference"],
    }, {"assetLibrary": ("appAssetLibraries", library)}))
    parts = image["attributes"]["uploadOperations"]
    if sum(part["length"] for part in parts) != len(data):
        raise Stop("Apple asks for more or fewer bytes than %s has" % picture["file"])
    for part in parts:
        address = urllib.parse.urlsplit(part["url"])
        if address.scheme != "https" or not (address.hostname or "").endswith(".apple.com") or part["method"] != "PUT":
            raise Refused("refused, nothing was sent: an upload to somewhere else than Apple")
        # These addresses work without our token, so they do not get it.
        status, _ = send("PUT", part["url"], {h["name"]: h["value"] for h in part.get("requestHeaders") or []},
                         data[part["offset"]:part["offset"] + part["length"]])
        if status // 100 != 2:
            raise Stop("the upload of %s ended with HTTP %d" % (picture["file"], status))
    apple.write("PATCH", "appAssetLibraryImages/" + image["id"], {"uploaded": True})
    return image["id"]


def wait_until_ready(apple, image, file, kinds):
    for _ in range(60):
        found = apple.get("appAssetLibraryImages/" + image, {"fields[appAssetLibraryImages]": "state,specId"})["data"]
        state = state_of(found)
        if state in PICTURE_READY:
            if found["attributes"].get("specId") not in kinds:
                raise Stop("Apple does not take %s as a picture of a Mac app" % file)
            return
        if state not in ("AWAITING_UPLOAD", "UPLOAD_COMPLETE"):
            raise Stop("Apple could not use %s: %s" % (file, state))
        time.sleep(5)
    raise Stop("Apple has not finished %s after 5 minutes. Run apply again later: nothing is uploaded twice" % file)


def wait_for_places(rows, what, left):
    """Until all of them are finished at their places. A word that says neither that nor "wait" ends it at once."""
    for _ in range(60):
        there = rows()
        open_ones = [p for p in there if not finished(p)]
        if there and not open_ones:
            return
        if any(p.get("state") not in PICTURE_READY | {"UPLOAD_COMPLETE"} or p["place"] not in PLACE_READY | PLACE_WAITS for p in open_ones):
            raise Stop('Apple says neither "finished" nor "wait" of %s, and %s: %s' % (what, left, states_of(open_ones)))
        time.sleep(5)
    raise Stop("Apple has not finished %s after 5 minutes, and %s: %s" % (what, left, states_of(open_ones) or "there is none"))


def put_pictures(page, ours, kinds, library):
    """New pictures first, all of them finished on the page, before an old one leaves it."""
    apple, wanted = page.apple, {(p["reference"], len(p["data"])) for p in ours.pictures}

    def taken_over():  # after a run that stopped some of ours can stand there, too. They count here only if no others are left
        there = page.placed()
        return [p for p in there if (p.get("referenceName"), p.get("fileSize")) not in wanted] or there
    # They are finished pictures in a draft. If what Apple says of them is not clear to us, it would not be of a new one.
    if page.pictures:
        wait_for_places(taken_over, "the pictures that stand on the page", "no picture was touched")
    stored, _ = apple.listed("appAssetLibraries/%s/images" % library, {
        "filter[category]": PICTURE_CATEGORY, "fields[appAssetLibraryImages]": "referenceName,fileSize,state"})
    known = {(i["attributes"].get("referenceName"), i["attributes"].get("fileSize")): i for i in stored
             if state_of(i) in PICTURE_READY | {"UPLOAD_COMPLETE"}}
    # One of ours that stands on the page is the one to go on with. No second one is laid beside it.
    known.update({(p.get("referenceName"), p.get("fileSize")): {"type": "appAssetLibraryImages", "id": p["image"]} for p in page.pictures})
    images = []
    for picture in ours.pictures:
        there = known.get((picture["reference"], len(picture["data"])))
        images.append(apple.mine(there)["id"] if there else upload(apple, library, picture))
        print("  %s: %s" % (picture["file"], "is in Apple's library already" if there else "uploaded"))
    for image, picture in zip(images, ours.pictures):
        wait_until_ready(apple, image, picture["file"], kinds)

    here = ("appStoreVersionLocalizations", page.texts_id)
    placed = {p["image"]: p["placement"] for p in page.pictures}
    for image, picture in zip(images, ours.pictures):
        if image not in placed:
            placed[image] = apple.mine(apple.write(
                "POST", "appAssetLibraryPlacements", {"placementType": PICTURE_TYPE, "placementGroup": PICTURE_GROUP},
                {"image": ("appAssetLibraryImages", image), "appStoreVersionLocalization": here}))["id"]
        # Before the next one is laid. So if Apple's word for a new picture is not clear to us, the first one shows it.
        wait_for_places(lambda id=placed[image]: [p for p in page.placed() if p["placement"] == id],
                        "the new picture " + picture["file"], "no old one was removed. It may stand beside the old ones now")
    order = [placed[image] for image in images]
    if not set(order) <= {p["placement"] for p in page.placed() if finished(p)}:
        raise Stop("not all new pictures stand on the page and are finished, so no old one was removed")
    for old in page.pictures:
        if old["placement"] not in order:
            apple.call("DELETE", "appAssetLibraryPlacements/" + old["placement"])  # it stays in Apple's library
    apple.write("POST", "appAssetLibraryPlacementOrderingRequests", {"placementGroup": PICTURE_GROUP},
                {"orderedPlacements": ("appAssetLibraryPlacements", order), "appStoreVersionLocalization": here})


def notes_are_ours(notes):
    """Whether these notes came from review-notes.txt of some version: see NOTES_SINCE."""
    named = re.findall(r"\b(\d+)\.(\d+)\.(\d+) \(\d+\)", notes or "")
    return any(tuple(map(int, version)) >= NOTES_SINCE for version in named)


def fill(page, ours, found, version, replace_notes):
    """Writes what differs. Everything that can stop it is looked at before the first write."""
    apple, reasons = page.apple, []
    if ours.missing:
        reasons.append("files are missing: " + ", ".join(ours.missing))
    if not page.is_wanted:
        reasons.append('the page is at another version. Run the workflow "ASC — create version" for %s first' % version)
    if not page.editable:
        reasons.append("the version is %s. Nothing is changed while App Review has it or it is being handed in" % page.state)
    build = find_build(apple, page.app, ours.build)
    if not build:
        reasons.append("there is no processed Mac build %s" % ours.build)
    kinds, sizes, most = picture_rules(apple)
    for picture in ours.pictures:
        if picture["size"] not in sizes:
            reasons.append("Apple takes no Mac picture of %dx%d: %s" % (picture["size"] + (picture["file"],)))
    if not found["pictures"][0] and len(ours.pictures) + len(page.pictures) > most:
        reasons.append("old and new pictures together are more than %d. Remove old ones by hand" % most)
    if reasons:
        raise Stop("nothing was changed: " + "; ".join(reasons))

    texts = {TEXTS[file][0]: ours.texts[file] for file in ON_THE_VERSION if not found[file][0]}
    if texts:
        apple.write("PATCH", "appStoreVersionLocalizations/" + page.texts_id, texts)
        print("WROTE  " + ", ".join(texts))
    if not found["release type"][0]:
        by_hand = {"releaseType": "MANUAL"}
        if page.attributes.get("earliestReleaseDate"):
            by_hand["earliestReleaseDate"] = None
        apple.write("PATCH", "appStoreVersions/" + page.version, by_hand)
        print("WROTE  release type")
    if not found["build"][0]:
        apple.call("PATCH", "appStoreVersions/%s/relationships/build" % page.version, None, {"data": {"type": "builds", "id": build}})
        print("WROTE  build")
    if not found["privacy link"][0] and page.info_id and page.info_editable:
        apple.write("PATCH", "appInfoLocalizations/" + page.info_id, {"privacyPolicyUrl": PRIVACY_LINK})
        print("WROTE  privacy link")
    if replace_notes and not found["review-notes.txt"][0] and page.notes_id and (not page.notes or notes_are_ours(page.notes)):
        apple.write("PATCH", "appStoreReviewDetails/" + page.notes_id, {"notes": ours.texts["review-notes.txt"]})
        print("WROTE  review-notes.txt")
    if not found["pictures"][0]:
        library = apple.mine(apple.get("apps/%s/assetLibrary" % page.app)["data"])["id"]
        put_pictures(page, ours, kinds, library)
        print("WROTE  pictures")


def token_source():
    names = ("APPSTORE_API_KEY_BASE64", "APPSTORE_API_KEY_ID", "APPSTORE_API_ISSUER_ID")
    unset = [n for n in names if not os.environ.get(n)]
    if unset:
        raise Stop("not set: " + ", ".join(unset))
    try:
        key = base64.b64decode(os.environ[names[0]]).decode()
    except ValueError:
        key = ""
    if "PRIVATE KEY" not in key:
        raise Stop("%s is not a PEM private key in base64" % names[0])
    kept = {}

    def token():
        if not kept or time.monotonic() > kept["until"]:
            kept.update(token=make_token(key, os.environ[names[1]], os.environ[names[2]]), until=time.monotonic() + 600)
        return kept["token"]
    return token


def run(args):
    if not re.fullmatch(r"\d{1,3}\.\d{1,2}\.\d{1,2}", args.version):
        raise Stop("--version must look like 1.4.42")
    ours = Ours(args.files, args.version)
    apple = Apple(token_source())
    page = Page(apple, args.version)
    found = compare(page, ours)
    show(page, found)
    if args.mode == "apply":
        fill(page, ours, found, args.version, args.replace_notes)
        print("\nThe page, read again:")
        page = Page(apple, args.version)
        found = compare(page, ours)
        show(page, found)
    open_parts = ([] if page.is_wanted else ["version"]) + [part for part, (same, _) in found.items() if not same]
    print("\n" + ("The whole page is as in our files." if not open_parts else "Not as in our files: %s." % ", ".join(open_parts)))
    print("Nothing was submitted or released. A person does that in App Store Connect.")
    if args.mode == "plan":
        return 0
    if args.mode == "apply":
        by_hand = [part for part in open_parts if part in BY_HAND]
        if by_hand:
            print("Left for a person: " + ", ".join(by_hand))
        open_parts = [part for part in open_parts if part not in BY_HAND]
    return 1 if open_parts else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description="Compares and fills the Mac App Store page. Never submits, never releases.")
    parser.add_argument("--mode", required=True, choices=["plan", "apply", "read-back"])
    parser.add_argument("--version", required=True)
    parser.add_argument("--replace-notes", action="store_true", help="with apply: write the review notes, too")
    parser.add_argument("--files", default=FILES, help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    try:
        return run(args)
    except (Stop, Refused, AppleError) as e:
        print("::error::%s" % e)
    except Exception as e:  # a traceback could carry a line of the page into the public log
        at = e.__traceback__
        while at.tb_next:
            at = at.tb_next
        print("::error::%s in line %d of %s" % (type(e).__name__, at.tb_lineno, os.path.basename(at.tb_frame.f_code.co_filename)))
    return 1


if __name__ == "__main__":
    sys.exit(main())
