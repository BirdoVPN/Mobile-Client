#!/usr/bin/env python3
"""Compare the iPhone app's App Store page with our files, fill it in, hand the version in to App Review, and release it.

store-assets/iphone-app-store/page.json holds what is wanted: the version, the build, the language, the sha256
of each text and of the note for App Review, and the name, size and sha256 of each picture. The texts and the
pictures lie beside it. The note is not public: fill gets it as the secret ASC_REVIEW_NOTE. A text's sum is that
of its file: line ends LF, one at the end.

Modes, one for each start:
  plan      Reads the page. Says for each point what it found, what is to be filled in, and what would hold up
            a filling, a hand-in and a release now. Exit 1 only if something could not be read.
  fill      Looks at everything as plan does and stops if something holds up a filling. Then makes the version if
            it is not there, writes what differs, and reads everything again. Exit 1 unless all of that is there.
  send      Looks at everything as plan does and stops if anything is not as wanted, be it one old picture that is
            still there. Then hands this one version in and says what state Apple gives it.
  release   Looks at everything, twice, and stops if anything holds up a release. Then tells Apple to put this one
            version on sale, in the 7 days that fill has set. Nobody can take that back.
  pause     Pauses the slow release of the version on sale: the automatic updates to it, and nothing else.
  go-on     Lets it go on.
  checksum  Prints the sha256 of page.json and asks nobody anything.
The modes that write are told the first 12 characters of that sum, so they do what was read and agreed, or nothing. They
start only if the run before was green (see run_before): after a red run comes plan. pause, the brake, asks for neither
and does not open page.json. For pause and go-on the version and the build are those on sale, whatever page.json is for.

WHAT IT MAY WRITE. Every request goes through permit(). Reads go only to the addresses in the table READS, with the
fields that stand there. Writes are refused until everything has been looked at. Then the mode opens its own list,
writes_of(), with our values and no others, and only for parts of this one version of the iPhone app. Each write is
sent once and then looked for by reading, also after an error, which does not say that nothing happened. Of a version
on sale it can only pause its slow release and let it go on, never end it early. It never answers App Review, and has no
way to prices, countries, agreements, declarations, purchases, users, the Mac app, the name, or the sign-in for App
Review, whose password it never asks for.

THE LOG IS PUBLIC. It says SAME, DIFFERENT, THERE, MISSING or NONE, and names states, versions, builds, languages,
our products and the number of devices each tells, Apple's names for screens and the codes of countries that are not
as expected. Never a text, a note, a contact, a sign-in or a price: these become one of those words where they are
read. Of an error it shows Apple's code and the name of the field, never the sentence.

Uses the three secrets altool uses, and helpers of asc_store_page.py (the Mac's page), which it does not change.
Written after Apple's App Store Connect API 4.6.1, https://developer.apple.com/documentation/appstoreconnectapi

Usage: asc_iphone_page.py --mode plan --version 1.4.42 --build 10443
       asc_iphone_page.py --mode fill|send|release|go-on --version 1.4.42 --build 10443 --page <12 characters>
       asc_iphone_page.py --mode pause --version 1.4.42 --build 10443
Test:  python3 scripts/tests/asc_iphone_page_test.py (Android CI "CI gate self-tests")
"""
import argparse
import collections
import datetime
import hashlib
import json
import os
import re
import sys
import time
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from asc_store_page import PICTURE_READY, AppleError, Refused, Stop, flat, png_size, send, state_of, token_source  # noqa: E402

ROOT = "https://api.appstoreconnect.apple.com/"
APP_ID, BUNDLE_ID, PLATFORM = "6762492199", "app.birdo.vpn", "IOS"
WANTED = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "store-assets", "iphone-app-store", "page.json")
RUNS = "https://api.github.com/repos/BirdoVPN/Mobile-Client/actions/workflows/asc-iphone-page.yml/runs?per_page=100"
CONTACT_EMAIL = "admin@birdo.app"  # it stands in this repository's README, too
PRIVACY_LINK = "https://birdo.app/privacy"
OLD_NOTE_PHRASE = "request logs"  # asked of the note of the version on sale, only to say it
DEVICES = {"operative": 3, "sovereign": 5}  # what the description of each plan's subscriptions has to say
NUMBERS = {word: n for n, word in enumerate("one two three four five six seven eight nine ten".split(), 1)}

# Where the app is meant to be available. A hand-in and a release wait while it can be bought in one of NOT_SOLD_IN.
SOLD_IN = set("AUS AUT BEL BGR CAN CYP CZE DEU DNK ESP EST FIN GBR GRC HRV HUN IRL ISL ITA KOR LTU LUX LVA MLT NLD NOR NZL POL "
              "PRT ROU SVK SVN SWE USA".split())
NOT_SOLD_IN = ("FRA", "JPN")

# Apple's limits, in characters. The subtitle stands in App Information; the name there is only compared.
VERSION_TEXTS, APP_TEXTS = ("whatsNew", "promotionalText", "description", "keywords"), ("name", "subtitle")
LIMITS = {"whatsNew": 4000, "promotionalText": 170, "description": 4000, "keywords": 100, "subtitle": 30}
# Apple's fixed names for the store and the screen. The group a picture belongs to is looked up with them, as Apple
# asks: https://developer.apple.com/documentation/appstoreconnectapi/discovering-asset-specifications
SCREENS = {
    "iphone-6.9": ("IPHONE_APP_STORE", "IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY"),
    "ipad-13": ("IPAD_APP_STORE", "IPAD_13_DISPLAY"),
}
OLD_LIST = {"APP_IPHONE_67": "iphone-6.9", "APP_IPAD_PRO_3GEN_129": "ipad-13"}  # the same two in Apple's deprecated list
PICTURE, CATEGORY = "APP_SCREENSHOT", "APP_SCREENSHOTS_AND_PREVIEWS"
# Apple's words for the place of a picture on a page. Its documentation has the five PARENT_ ones, ASSET_PROCESSING and FAILED.
# Its server gives others, too, and Apple does not say what they mean: https://developer.apple.com/forums/thread/856375. That
# ACTIVE is a finished one, and PENDING one to wait for, is how we read them. Any other word, or none, is neither.
PLACE_READY = {"ACTIVE", "PARENT_PREPARE_FOR_SUBMISSION", "PARENT_READY_FOR_REVIEW", "PARENT_WAITING_FOR_REVIEW", "PARENT_IN_REVIEW", "PARENT_APPROVED"}
PLACE_WAITS = {"ASSET_PROCESSING", "PENDING"}
USELESS = {"AWAITING_UPLOAD", "FAILED", "REJECTED", "ARCHIVED"}  # in the library. Such a picture is left alone, and its file uploaded anew

FILLING, HAND_IN, RELEASE = "a filling", "a hand-in", "a release"
ALL = (FILLING, HAND_IN, RELEASE)
# DEVELOPER_REJECTED: taken back by us. After a refusal by Apple a person looks first, and fill goes on only with a
# new page.json that names the refused one (afterRefusalOf).
CAN_BE_FILLED, REFUSED = {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED"}, {"REJECTED", "METADATA_REJECTED"}
RIGHT_STATE = {FILLING: CAN_BE_FILLED, HAND_IN: CAN_BE_FILLED | {"READY_FOR_REVIEW"}, RELEASE: {"PENDING_DEVELOPER_RELEASE"}}
FINISHED = {"READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_VERSION"}
WITH_APPLE = {"WAITING_FOR_REVIEW", "IN_REVIEW"}
ON_SALE = "READY_FOR_DISTRIBUTION"
RELEASED = {"PROCESSING_FOR_DISTRIBUTION", ON_SALE}  # what a version can be right after we have released it
# What pause and go-on make of a slow release that has begun. The third word, COMPLETE, would give the update to everybody at once.
SLOW = {"pause": "PAUSED", "go-on": "ACTIVE"}
MAC_APART_FROM = (1, 4, 43)  # from this version on, an open submission of the Mac app does not hold up the iPhone's hand-in
# Seconds before a READ is tried again: after no answer or one that says "not now", or if a write does not show yet.
PAUSES, NOT_NOW = (5, 20, None), {429, 500, 502, 503, 504}
FIVE_MINUTES = (5,) * 60 + (None,)

# Every read there is: the address (ID: an id that this run has read) and what is asked for.
READS = {
    "apps/ID": {"fields[apps]": "bundleId"},
    "apps/ID/appStoreVersions": {
        "filter[platform]": PLATFORM,
        "fields[appStoreVersions]": "platform,versionString,appVersionState,releaseType,earliestReleaseDate,copyright"},
    "appStoreVersions/ID/appStoreVersionLocalizations": {
        "fields[appStoreVersionLocalizations]": "locale,whatsNew,promotionalText,description,keywords,supportUrl"},
    "appStoreVersions/ID/build": {"fields[builds]": "version"},
    "appStoreVersions/ID/appStoreVersionPhasedRelease": {"fields[appStoreVersionPhasedReleases]": "phasedReleaseState,currentDayNumber,totalPauseDuration"},
    "appStoreVersions/ID/appStoreReviewDetail": {
        "fields[appStoreReviewDetails]":
            "contactFirstName,contactLastName,contactPhone,contactEmail,demoAccountRequired,demoAccountName,notes"},
    "apps/ID/appInfos": {"fields[appInfos]": "state"},
    "appInfos/ID/appInfoLocalizations": {"fields[appInfoLocalizations]": "locale,name,subtitle,privacyPolicyUrl"},
    "appAssetLibraryRefData": {
        "filter[features]": "APP_STORE_VERSIONS",
        "fields[appAssetLibraryRefData]": "placementProfileGroups,placementTypes,imageSpecs,features"},
    "apps/ID/assetLibrary": {"fields[appAssetLibraries]": "images"},
    "appAssetLibraries/ID/images": {"filter[category]": CATEGORY, "fields[appAssetLibraryImages]": "referenceName,fileSize,state"},
    "appAssetLibraryImages/ID": {"fields[appAssetLibraryImages]": "state,stateDetails,specId"},
    "appStoreVersionLocalizations/ID/placements": {
        "sort": "placementGroupPosition", "include": "image",
        "fields[appAssetLibraryPlacements]": "placementType,placementGroup,state,stateDetails,image",
        "fields[appAssetLibraryImages]": "referenceName,fileName,fileSize,state,stateDetails"},
    "appStoreVersionLocalizations/ID/appScreenshotSets": {
        "include": "appScreenshots", "limit[appScreenshots]": 50, "fields[appScreenshots]": "fileSize,fileName,sourceFileChecksum,assetDeliveryState",
        "fields[appScreenshotSets]": "screenshotDisplayType,appScreenshots"},
    "appStoreVersionLocalizations/ID/appPreviewSets": {
        "include": "appPreviews", "limit[appPreviews]": 50, "fields[appPreviews]": "fileSize", "fields[appPreviewSets]": "previewType,appPreviews"},
    "builds": {
        "filter[app]": APP_ID, "filter[preReleaseVersion.platform]": PLATFORM, "include": "preReleaseVersion",
        "fields[builds]": "version,processingState,expired,usesNonExemptEncryption,preReleaseVersion",
        "fields[preReleaseVersions]": "platform,version"},
    "apps/ID/reviewSubmissions": {"fields[reviewSubmissions]": "platform,state"},
    "reviewSubmissions/ID/items": {"include": "appStoreVersion", "fields[reviewSubmissionItems]": "state,appStoreVersion"},
    "apps/ID/appAvailabilityV2": {"fields[appAvailabilities]": "availableInNewTerritories"},
    "appAvailabilities/ID/territoryAvailabilities": {
        "include": "territory", "fields[territoryAvailabilities]": "available,contentStatuses,territory"},
    "apps/ID/subscriptionGroups": {"fields[subscriptionGroups]": "referenceName"},
    "subscriptionGroups/ID/subscriptions": {"fields[subscriptions]": "productId,state"},
    "subscriptions/ID/subscriptionLocalizations": {"fields[subscriptionLocalizations]": "locale,name,description"},
    "subscriptions/ID/offerCodes": {"fields[subscriptionOfferCodes]": "active"},
    "subscriptions/ID/winBackOffers": {"fields[winBackOffers]": "startDate"},
    "subscriptions/ID/images": {"fields[subscriptionImages]": "state"},
    "subscriptions/ID/promotedPurchase": {"fields[promotedPurchases]": "state"},
}
# All that may be added to them: the length of a page of the list, the next page, and the build's number.
ADDED = {"limit", "cursor", "filter[version]"}


def writes_of(mode, wanted=None, files=None, groups=()):
    """Every write there is: {(method, address): (type, the values it may have, {relationship: type})}. A new thing
    gets one of these sets of values whole, a change some of one set. All else is refused before it is sent."""
    version, texts = {"appStoreVersion": "appStoreVersions"}, {"appStoreVersionLocalization": "appStoreVersionLocalizations"}
    if mode == "fill":
        by_hand, review = {"releaseType": "MANUAL"}, {"notes": files.note, "contactEmail": CONTACT_EMAIL}
        return {
            ("POST", "appStoreVersions"): ("appStoreVersions", [{"platform": PLATFORM, "versionString": wanted.version, **by_hand}], {"app": "apps"}),
            ("PATCH", "appStoreVersions/ID"): ("appStoreVersions", [{**by_hand, "earliestReleaseDate": None}], {}),
            ("PATCH", "appStoreVersions/ID/relationships/build"): ("builds", None, {}),
            ("PATCH", "appStoreVersionLocalizations/ID"): ("appStoreVersionLocalizations", [{name: files.texts[name] for name in VERSION_TEXTS}], {}),
            ("PATCH", "appInfoLocalizations/ID"): ("appInfoLocalizations", [{"subtitle": files.texts["subtitle"]}], {}),
            ("POST", "appStoreVersionPhasedReleases"): ("appStoreVersionPhasedReleases", [{"phasedReleaseState": "INACTIVE"}], version),
            ("PATCH", "appStoreReviewDetails/ID"): ("appStoreReviewDetails", [review], {}),
            ("POST", "appStoreReviewDetails"): ("appStoreReviewDetails", [review], version),
            ("POST", "appAssetLibraryImages"): ("appAssetLibraryImages", [p.values for p in files.pictures], {"assetLibrary": "appAssetLibraries"}),
            ("PATCH", "appAssetLibraryImages/ID"): ("appAssetLibraryImages", [{"uploaded": True}], {}),
            ("POST", "appAssetLibraryPlacements"): (
                "appAssetLibraryPlacements", [{"placementType": PICTURE, "placementGroup": group} for group in groups], {"image": "appAssetLibraryImages", **texts}),
            ("POST", "appAssetLibraryPlacementOrderingRequests"): (
                "appAssetLibraryPlacementOrderingRequests", [{"placementGroup": group} for group in groups],
                {"orderedPlacements": "appAssetLibraryPlacements", **texts}),
            # Only what put_pictures() has named as an old picture of this version, once the new ones stand beside it.
            ("DELETE", "appAssetLibraryPlacements/ID"): (None, None, {}),
        }
    if mode == "send":
        return {
            ("POST", "reviewSubmissions"): ("reviewSubmissions", [{"platform": PLATFORM}], {"app": "apps"}),
            ("POST", "reviewSubmissionItems"): ("reviewSubmissionItems", [{}], {"reviewSubmission": "reviewSubmissions", **version}),
            ("PATCH", "reviewSubmissions/ID"): ("reviewSubmissions", [{"submitted": True}], {}),
        }
    if mode == "release":
        return {("POST", "appStoreVersionReleaseRequests"): ("appStoreVersionReleaseRequests", [{}], version)}
    if mode in SLOW:
        return {("PATCH", "appStoreVersionPhasedReleases/ID"): ("appStoreVersionPhasedReleases", [{"phasedReleaseState": SLOW[mode]}], {})}
    return {}


def permit(method, path, added, body, seen, own=None, writes=None):
    """The full list of what to ask for at this address, {} for a write. Raises Refused if this run may not do it.

    `seen` holds what this run has read as a part of our app, `own` what belongs to the one version that was named and
    may be written to, and `writes` is the list of the mode, empty until the mode has opened it.
    """
    parts = path.split("/")
    shape = "/".join([parts[0]] + ["ID"] * (len(parts) > 1) + parts[2:])
    if method != "GET":
        permit_write(method, shape, parts, added, body, own or {}, writes or {})
        return {}
    if body is not None:
        raise Refused("refused, nothing was sent: a read of %s with data" % shape)
    if shape not in READS or set(added) - ADDED:
        raise Refused("refused, nothing was sent: this script does not read %s, or not in this way" % shape)
    if len(parts) > 1 and parts[1] not in seen.get(parts[0], ()):
        raise Refused("refused, nothing was sent: %s, not a part of the iPhone page" % shape)
    asked = {**READS[shape], **added}
    if "password" in str(asked).lower():  # should a later change ever name it above
        raise Refused("refused, nothing was sent: the password is never asked for")
    return asked


def permit_write(method, shape, parts, added, body, own, writes):
    def refuse(why):
        raise Refused("refused, nothing was sent: %s %s, %s" % (method, shape, why))

    def exact(value):  # True is not 1
        return json.dumps(value, sort_keys=True)

    if (method, shape) not in writes or added:
        refuse("this run does not write that")
    if len(parts) > 1 and parts[1] not in own.get("old pictures" if method == "DELETE" else parts[0], ()):
        refuse("not a part of the version that was named")
    kind, values, links = writes[method, shape]
    if method == "DELETE":
        if body is not None:
            refuse("a deletion takes no data")
        return
    data = body["data"]
    if values is None:  # a relationship by itself
        if exact(body) != exact({"data": {"type": kind, "id": data["id"]}}) or data["id"] not in own.get(kind, ()):
            refuse("not the build that was named")
        return
    if set(body) != {"data"} or set(data) - {"attributes", "relationships"} != ({"type", "id"} if method == "PATCH" else {"type"}) or data["type"] != kind:
        refuse("unexpected data")
    if method == "PATCH" and data["id"] != parts[1]:
        refuse("the data name another id")
    sent, named = data.get("attributes") or {}, data.get("relationships") or {}
    if method == "POST":
        right = exact(sent) in map(exact, values)
    else:
        right = sent and any(set(sent) <= set(ours) and exact(sent) == exact({name: ours[name] for name in sent}) for ours in values)
    if not right:
        refuse("not one of our values")
    if set(named) != set(links):
        refuse("unexpected relationships")
    for name, link in named.items():
        for target in link["data"] if isinstance(link["data"], list) else [link["data"]]:
            if target["type"] != links[name] or target["id"] not in own.get(target["type"], ()):
                refuse("%s is not a part of the version that was named" % name)


def permit_upload(parts, size):
    """The addresses for the bytes of a picture come from Apple and are not in the lists above, so they are looked at
    here: they have to be Apple's, and together take the file once, whole."""
    for part in parts:
        address = urllib.parse.urlsplit(part["url"])
        if (part["method"], address.scheme) != ("PUT", "https") or not (address.hostname or "").endswith(".apple.com"):
            raise Refused("refused, nothing was sent: an upload to somewhere else than Apple")
    at, whole = 0, True
    for part in sorted(parts, key=lambda part: part["offset"]):
        whole, at = whole and part["offset"] == at and part["length"] > 0, at + part["length"]
    if not whole or at != size:
        raise Stop("Apple does not ask for the bytes of the picture once and whole")


# ── Talking to Apple ─────────────────────────────────────────────────────────

# An error can repeat what the page holds, so only this is printed of it: fields by name, and what has the form of Apple's
# codes, which is words in capitals that "_" and "." join, such as STATE_ERROR.ENTITY_STATE_INVALID.
FIELDS = {*LIMITS, "platform", "versionString", "releaseType", "earliestReleaseDate", "phasedReleaseState", "notes", "contactEmail", "fileName", "fileSize",
          "referenceName", "category", "uploaded", "placementType", "placementGroup", "submitted", "app", "appStoreVersion", "appStoreVersionLocalization",
          "assetLibrary", "image", "orderedPlacements", "reviewSubmission", *(name for fields in READS.values() for name in fields)}
CODE = r"FORBIDDEN|(?!.{121})(?!.*[0-9]{4})[A-Z]+([_.][A-Z0-9]+)+"
MEANINGS = (  # the first that fits
    ("AGREEMENTS", "Apple asks for an agreement. Only the account's owner can accept one"),
    ("HTTP 401", "The key was not accepted"),
    ("HTTP 403", "The key may not do this, and it is not given more rights for it"),
)


def error_words(raw):
    """Of each error its code and the field it names, and the same of the errors that hang in it, where Apple gives the reason."""
    said = []

    def add(errors):
        for e in errors:
            code, source = str(e.get("code") or ""), e.get("source") or {}
            fields = [re.sub("^/data/(attributes|relationships)/", "", str(source[at])) for at in ("parameter", "pointer") if source.get(at)]
            said.append(" ".join(([code if re.fullmatch(CODE, code) else "UNKNOWN_CODE"] if code else []) + [f if f in FIELDS else "UNKNOWN_CODE" for f in fields]))
            for inside in ((e.get("meta") or {}).get("associatedErrors") or {}).values():
                add(inside)
    try:
        add(json.loads(raw)["errors"])
    except (ValueError, KeyError, TypeError, AttributeError):
        pass  # what was read until there still counts
    return list(dict.fromkeys(filter(None, said)))[:10]


def why(e):
    """What may be said in public about a failure. Any but our own could carry a line of the page."""
    if not isinstance(e, (AppleError, Refused, Stop)):
        at = e.__traceback__
        while at.tb_next:
            at = at.tb_next
        return "%s in line %d of %s" % (type(e).__name__, at.tb_lineno, os.path.basename(at.tb_frame.f_code.co_filename))
    return ". ".join([str(e)] + [meaning for sign, meaning in MEANINGS if isinstance(e, AppleError) and sign in str(e)][:1])


class Apple:
    def __init__(self, token, sent=None):
        self.token, self.seen = token, {"apps": {APP_ID}}
        self.own, self.writes, self.older = {"apps": {APP_ID}}, {}, set()
        self.sent = [] if sent is None else sent  # what went out and was no read; main() needs it after an error, too

    def part(self, item):
        """Notes that this thing belongs to our app, so that this run may ask about it."""
        if not re.fullmatch(r"[\w.~=-]{1,300}", item["id"], re.ASCII) or not item["id"].strip("."):
            raise Stop("Apple gave an id that cannot stand in an address")
        self.seen.setdefault(item["type"], set()).add(item["id"])
        return item

    def mine(self, item):
        """Notes that this thing belongs to the version that was named, so that the mode may write to it."""
        self.own.setdefault(item["type"], set()).add(self.part(item)["id"])
        return item

    def call(self, method, path, added=None, body=None, form=dict):
        params = permit(method, path, added or {}, body, self.seen, self.own, self.writes)
        url = ROOT + ("v2/" if path.startswith("appAvailabilities/") else "v1/") + path + ("?" + urllib.parse.urlencode(params) if params else "")
        about, headers, data = path.split("/")[-1 if method == "GET" else 0], {}, None
        if method != "GET":
            if body is not None:
                headers, data = {"Content-Type": "application/json"}, json.dumps(body).encode()
            once = method, path, hashlib.sha256(data or b"").hexdigest()
            if once in self.sent:
                raise Refused("refused, nothing was sent: the same write of %s a second time" % about)
            self.sent.append(once)
        for pause in PAUSES if method == "GET" else (None,):  # only a read is asked again
            try:
                status, raw = send(method, url, {"Authorization": "Bearer " + self.token(), **headers}, data)
                if status not in NOT_NOW or pause is None:
                    break
            except OSError:  # no answer at all
                if pause is None:
                    raise
            time.sleep(pause)
        if status // 100 != 2:
            raise AppleError(status, error_words(raw) + ["for " + about])
        answer = {"data": {}} if method != "GET" and not raw else json.loads(raw)
        if not isinstance(answer, dict) or not isinstance(answer.get("data", Ellipsis), form):  # that is not "there is none"
            raise Stop("Apple's answer for %s is not in its form" % about)
        return answer

    def write(self, what, there, method, path, values=None, links=None, whole=None, pauses=PAUSES, tell=False):
        """Sends one write, once, and returns what there() then reads. An error does not say that nothing happened, so
        after one there() decides, too. What does not show ends the run: a write is never sent a second time."""
        trouble = ""
        try:
            self.call(method, path, None, None if method == "DELETE" else whole or body_of(method, path, values, links))
        except Refused:
            raise
        except Exception as e:
            trouble = why(e)
        if tell:  # before anything is read again: if that fails, too, the log still says what went out
            print("  SENT     %s. %s" % (what, trouble or "Apple took it"))
        for pause in pauses:
            found = there()
            if found or pause is None:
                break
            time.sleep(pause)
        if not found:
            raise Stop("%s: %s, and it does not show when read again. It is not sent a second time" % (what, trouble or "Apple took it"))
        print("  WRITTEN  " + what + (". The answer was an error (%s), but read again it is there" % trouble if trouble else ""))
        return found

    def one(self, path):
        """The one thing behind an address, or None if there is none."""
        try:
            return self.call("GET", path, form=(dict, type(None)))["data"]
        except AppleError as e:
            if e.status != 404:
                raise
            return None

    def listed(self, path, **more):
        """All entries of a list and what was included with them, over all pages of the answer."""
        added, rows, included, about, cursors = {"limit": 200, **more}, [], [], path.split("/")[-1], set()
        while True:
            answer = self.call("GET", path, added, form=list)
            rows += answer["data"]
            included += answer.get("included") or []
            following = (answer.get("links") or {}).get("next")
            if not following:
                break
            added["cursor"] = urllib.parse.parse_qs(urllib.parse.urlsplit(following).query)["cursor"][0]
            if added["cursor"] in cursors:
                raise Stop("Apple's list %s names the same next page again" % about)
            cursors.add(added["cursor"])
        # That there is no next page is not enough: the number of all has to fit, or the last page has to have room left.
        paging = (answer.get("meta") or {}).get("paging") or {}
        total, limit = paging.get("total"), paging.get("limit")
        if total != len(rows) if total is not None else not isinstance(limit, int) or len(answer["data"]) >= limit or paging.get("nextCursor"):
            raise Stop("Apple's list %s is not whole, or does not say so" % about)
        return rows, included

    def older_list(self, path, kind, parts):
        """{Apple's name for a screen: what it says of each picture}, of the lists from before the picture library. Apple is
        giving them up, so there may be no such list any more: None. But not if this run has read it before."""
        try:
            sets, included = self.listed(path)
        except AppleError as e:
            if e.status not in (404, 410):
                raise
            if path in self.older:
                raise Stop("Apple's list %s was there in this run, and now it is not" % path.split("/")[-1])
            return None
        self.older.add(path)
        about, held = {i["id"]: i["attributes"] for i in included if i["type"] == parts}, {}
        for s in sets:
            ids = [p["id"] for p in linked(s, parts) or ()]
            held.setdefault(word(s["attributes"].get(kind)), []).extend(about.pop(id, {}) for id in ids)
        held.setdefault("UNKNOWN", []).extend(about.values())  # what no set names
        return {name: some for name, some in held.items() if some}


def body_of(method, path, values, links):
    def to(kind, ids):
        return [{"type": kind, "id": id} for id in ids] if isinstance(ids, list) else {"type": kind, "id": ids}
    data = {"type": path.split("/")[0]}
    if method == "PATCH":
        data["id"] = path.split("/")[1]
    if values:
        data["attributes"] = values
    if links:
        data["relationships"] = {name: {"data": to(*target)} for name, target in links.items()}
    return {"data": data}


def linked(item, name):
    return ((item.get("relationships") or {}).get(name) or {}).get("data") or {}


def word(text, pattern=r"[A-Z][A-Z0-9_]{0,60}"):
    """A name of Apple's for the log, or UNKNOWN if it does not look like one."""
    return text if re.fullmatch(pattern, str(text or "")) else "UNKNOWN"


def number(text):
    return word(text, r"\d{1,8}(\.\d{1,4}){0,3}")


def language(row):
    return word(row["attributes"].get("locale"), r"[A-Za-z]{2,3}(-[A-Za-z]{2,4})?")


# ── What is wanted ───────────────────────────────────────────────────────────

def sha(data):
    return hashlib.sha256(data).hexdigest()


class Wanted:
    """page.json, checked before anything is asked of Apple."""

    def __init__(self, file):
        with open(file, "rb") as f:
            data = f.read()
        self.sum = sha(data)
        try:
            page = json.loads(data)
            self.after_refusal = page.pop("afterRefusalOf", None)  # the sum of the page.json that Apple refused
            self.version, self.build, self.language = page["version"], page["build"], page["language"]
            self.texts, self.note, self.pictures = {t["field"]: t["sha256"] for t in page["texts"]}, page["reviewNote"], page["pictures"]
            pictures = [p for some in self.pictures.values() for p in some]
            whole = (set(page) == {"version", "build", "language", "texts", "reviewNote", "pictures"} and re.fullmatch("[a-z]{2}(-[A-Z]{2})?", self.language)
                     and [t["field"] for t in page["texts"]] == [*VERSION_TEXTS, *APP_TEXTS] and all(set(t) == {"field", "sha256"} for t in page["texts"])
                     and set(self.pictures) == set(SCREENS) and all(self.pictures.values()) and all(set(p) == {"file", "bytes", "sha256"} for p in pictures)
                     and all(type(p["bytes"]) is int and re.fullmatch(r"[a-z0-9-]+\.png", p["file"]) for p in pictures)
                     and all(re.fullmatch("[0-9a-f]{64}", s) for s in [*self.texts.values(), self.note, *(p["sha256"] for p in pictures), self.after_refusal or self.note]))
        except (ValueError, KeyError, TypeError, AttributeError):
            whole = False
        if not whole:
            raise Stop("page.json is not whole, or not in its form")
        self.folder = os.path.join(os.path.dirname(file), self.language)

    def md5(self, screen, p):
        """Apple's older list has this sum of a file, page.json the other one."""
        with open(os.path.join(self.folder, screen, p["file"]), "rb") as f:
            return hashlib.md5(f.read(), usedforsecurity=False).hexdigest()


Picture = collections.namedtuple("Picture", "screen wanted data size values")


class Files:
    """What fill writes: the texts, the pictures and the note themselves. Each has to have the sum that page.json names."""

    def __init__(self, wanted, note):
        def read(*path):
            with open(os.path.join(wanted.folder, *path), "rb") as f:
                return f.read()
        # A secret that is set from a file loses its last line end. So it counts with and without one, and what is
        # written is the text that has the wanted sum itself.
        self.note = next((text for text in (note, note + "\n") if sha(text.encode("utf-8", "replace")) == wanted.note), None)
        if self.note is None:
            raise Stop("ASC_REVIEW_NOTE is %s" % ("not the note that page.json names" if note else "not set"))
        self.texts, self.pictures = {}, []
        for name, limit in LIMITS.items():
            data = read(name + ".txt")
            if sha(data) != wanted.texts[name]:
                raise Stop("%s.txt is not the text that page.json names" % name)
            self.texts[name] = flat(data.decode())
            if len(self.texts[name]) > limit:
                raise Stop("%s.txt has more than %d characters" % (name, limit))
        for screen, some in wanted.pictures.items():
            for p in some:
                data = read(screen, p["file"])
                if (len(data), sha(data)) != (p["bytes"], p["sha256"]):
                    raise Stop("%s/%s is not the picture that page.json names" % (screen, p["file"]))
                *size, clear = png_size(data)
                if clear:
                    raise Stop("%s/%s can be seen through, which Apple refuses" % (screen, p["file"]))
                # Apple keeps no checksum, so the name in its library carries ours.
                name = "%s %s %s %s" % (wanted.version, screen, p["file"][:-4], p["sha256"][:20])
                self.pictures.append(Picture(screen, p, data, tuple(size), {
                    "fileName": p["file"], "fileSize": p["bytes"], "referenceName": name, "category": CATEGORY}))


def run_before(mode, wanted):
    """No mode that writes is a second try. Each starts only right after a green plan, send also right after a green fill,
    and only if fill was green for this page.json in the last 24 hours. So after a red run comes plan. What ran and how it
    ended stands in GitHub's list of this workflow's runs. Returns whether this page.json was in a send."""
    number, token = os.environ.get("GITHUB_RUN_NUMBER", ""), os.environ.get("GITHUB_TOKEN", "")
    if not number.isdigit() or not token:
        raise Stop("%s is only started as a run of the workflow" % mode)
    status, raw = send("GET", RUNS, {"Authorization": "Bearer " + token, "Accept": "application/vnd.github+json"}, None)
    if status != 200:
        raise Stop("GitHub's list of the runs before this one could not be read: HTTP %d" % status)
    runs = sorted((r for r in json.loads(raw)["workflow_runs"] if r["run_number"] < int(number)), key=lambda r: -r["run_number"])
    if not runs or runs[0]["run_number"] != int(number) - 1:  # GitHub's list can be late, and the missing one can be a red one
        raise Stop("GitHub's list does not name the run before this one. Start plan first")
    this = " %s (%s)" % (wanted.version, wanted.build)
    whole, now = "%s %s" % (this, wanted.sum[:12]), datetime.datetime.now(datetime.timezone.utc)

    def ours(run, title):
        return (run["head_branch"], run["event"]) == ("main", "workflow_dispatch") and run["display_title"].startswith(title)

    def green(run, title):
        age = now - datetime.datetime.fromisoformat(run["updated_at"].replace("Z", "+00:00"))
        return ours(run, title) and (run["status"], run["conclusion"], run["run_attempt"]) == ("completed", "success", 1) and age < datetime.timedelta(hours=24)
    before = ["plan" + this] + (["fill" + whole] if mode == "send" else [])
    if not any(green(run, title) for run in runs[:1] for title in before):
        raise Stop("the run before this one was not a green %s of the last 24 hours. Start plan first" % " or ".join(title.split()[0] for title in before))
    if mode == "send" and not any(green(run, "fill" + whole) for run in runs):
        raise Stop("there was no green fill of this page.json in the last 24 hours")
    return any(ours(run, "send" + whole) for run in runs)


# ── What is there. Each look_at_... reads one part of the page and returns its lines ─────────────────────────

# what: the point. found: one word for it. waits: what must not be done while the word is not one of the good ones.
GOOD, UNREAD, NOT_READ = ("SAME", "THERE", "NONE", "YES"), "COULD NOT BE READ", "NOT READ"  # the last one holds up nothing
Line = collections.namedtuple("Line", "what found detail waits filled_in good", defaults=("", (), False, GOOD))


def match(theirs, wanted):
    """SAME, DIFFERENT or MISSING, for a text of the page and the sum it has to have."""
    if not flat(theirs):
        return "MISSING"
    return "SAME" if hashlib.sha256((flat(theirs) + "\n").encode()).hexdigest() == wanted else "DIFFERENT"


def there(*values):
    return "THERE" if all(flat(value).strip() for value in values) else "MISSING"


def kind_of(name):
    """What a sign-in name looks like, in one of three words. Never the name, nor how long it is."""
    kinds = (("NUMBER", r"[0-9]+"), ("ADDRESS", r"[^@\s]+@[^@\s]+\.[^@\s]+"))
    return next((kind for kind, pattern in kinds if re.fullmatch(pattern, flat(name).strip())), "OTHER")


def same(yes):
    return "SAME" if yes else "DIFFERENT"


def iphone_versions(apple):
    """All versions of the iPhone app, the newest last."""
    app = apple.call("GET", "apps/" + APP_ID)["data"]
    if (app["id"], app["attributes"].get("bundleId")) != (APP_ID, BUNDLE_ID):
        raise Stop("this is not our app")
    rows = [v for v in apple.listed("apps/%s/appStoreVersions" % APP_ID)[0] if v["attributes"].get("platform") == PLATFORM]
    return sorted(rows, key=lambda v: [int(n) for n in re.findall(r"\d+", v["attributes"].get("versionString") or "")])


def slow_release(apple, id):
    """The slow release of a version, the word for its state, and Apple's two numbers for it, by Apple's names."""
    phased = apple.one("appStoreVersions/%s/appStoreVersionPhasedRelease" % id)
    said = phased["attributes"] if phased else {}
    numbers = ["%s %s" % (name, number(str(said[name]))) for name in ("currentDayNumber", "totalPauseDuration") if said.get(name) is not None]
    return phased, word(said.get("phasedReleaseState")) if phased else "NONE", ", ".join(numbers) or "no day named"


class Page:
    """The iPhone version that is looked at, and its one language."""

    def __init__(self, apple, wanted):
        rows = iphone_versions(apple)
        ours = [v for v in rows if v["attributes"].get("versionString") == wanted.version]
        self.versions, self.others = rows, [v for v in rows if v not in ours]
        if len(ours) > 1 or not rows:
            raise Stop("Apple lists %d iPhone versions, and %d of them are %s" % (len(rows), len(ours), wanted.version))
        self.is_there = bool(ours)
        shown = (ours or self.others)[-1]  # without ours, the newest there is
        # Only the version that was named and its texts may be written to, never the one that is shown in its place.
        note = apple.mine if ours else apple.part
        self.id, self.attributes, self.state = note(shown)["id"], shown["attributes"], state_of(shown)
        self.number = number(self.attributes.get("versionString"))
        rows, _ = apple.listed("appStoreVersions/%s/appStoreVersionLocalizations" % self.id)
        self.languages = sorted(language(row) for row in rows)
        # With two languages nothing here can say which of them counts.
        self.texts_id, self.texts = (note(rows[0])["id"], rows[0]["attributes"]) if len(rows) == 1 else (None, {})
        self.subtitle_id = None  # look_at_name() finds it

    def on_sale(self):
        return [v for v in self.versions if state_of(v) == ON_SALE]


def look_at_version(_, wanted, page):
    if page.is_there:
        right = {**RIGHT_STATE, FILLING: CAN_BE_FILLED | (REFUSED if wanted.after_refusal else set())}
        waits = [step for step in ALL if page.state not in right[step]]
        lines = [Line("version " + wanted.version, page.state, waits=waits)]
    else:
        lines = [Line("version " + wanted.version, "MISSING", "what follows is %s, %s, the newest there is" % (page.number, page.state),
                      (HAND_IN, RELEASE), True)]
    lines += [Line("another iPhone version", state_of(v), number(v["attributes"].get("versionString")), (FILLING, HAND_IN))
              for v in page.others if state_of(v) not in FINISHED]
    found = "SECOND LANGUAGE" if len(page.languages) > 1 else same(page.languages == [wanted.language]) if page.languages else "MISSING"
    return lines + [Line("one language", found, "there: " + (", ".join(page.languages) or "none"), ALL)]


def look_at_texts(_, wanted, page):
    if not page.texts_id:
        return [Line("texts", "NOT COMPARED", "there is not one language", ALL)]
    lines = [Line(name, match(page.texts.get(name), wanted.texts[name]), "", (HAND_IN, RELEASE), True) for name in VERSION_TEXTS]
    return lines + [Line("support link", there(page.texts.get("supportUrl")), "", (HAND_IN, RELEASE)),
                    Line("copyright line", there(page.attributes.get("copyright")), "", (HAND_IN, RELEASE))]


def look_at_name(apple, wanted, page):
    """One record for the iPhone and the Mac. The one that is being prepared comes first, the one on sale last."""
    infos, _ = apple.listed("apps/%s/appInfos" % APP_ID)
    prepared = [i for i in infos if state_of(i) in CAN_BE_FILLED]
    infos.sort(key=lambda i: (i not in prepared, state_of(i) in ("READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_INFO")))
    rows, _ = apple.listed("appInfos/%s/appInfoLocalizations" % apple.part(infos[0])["id"])
    row = next((row for row in rows if language(row) == wanted.language), None)
    # fill may write the subtitle here and nowhere else: our version is there, and this is the one record in preparation.
    if row and page.is_there and prepared == infos[:1]:
        page.subtitle_id = apple.mine(row)["id"]
    held = row["attributes"] if row else {}
    link, languages = flat(held.get("privacyPolicyUrl")).strip(), sorted(language(row) for row in rows)
    return [Line("name", match(held.get("name"), wanted.texts["name"]), "", ALL),
            Line("subtitle", match(held.get("subtitle"), wanted.texts["subtitle"]), "in App Information that is " + state_of(infos[0]), (HAND_IN, RELEASE), True),
            Line("privacy link", same(link == PRIVACY_LINK) if link else "MISSING", "", (HAND_IN, RELEASE)),
            Line("languages of the name", same(languages == [wanted.language]), ", ".join(languages) or "none")]


# groups: {our screen: Apple's group}. specs: {group: the kinds of picture it takes}. sizes: {kind: (width, height)}.
# devices: the groups of iPhones and iPads. most: {group: how many pictures it holds}.
Table = collections.namedtuple("Table", "groups specs sizes devices most")
Placed = collections.namedtuple("Placed", "id kind group image held state details")


def picture_table(apple):
    table = apple.call("GET", "appAssetLibraryRefData", form=list)["data"][0]["attributes"]
    specs = {m["placementGroupId"]: set(m.get("specs") or ()) for t in table["placementTypes"] if t["placementTypeId"] == PICTURE for m in t["specMappings"]}
    profiles, groups = table["placementProfileGroups"], {}
    for screen, names in SCREENS.items():
        fitting = [g["placementProfileGroupId"] for g in profiles if (g.get("platform"), g.get("displayClassId")) == names and g["placementProfileGroupId"] in specs]
        if len(fitting) != 1:
            raise Stop("Apple's table of pictures names %d groups for %s" % (len(fitting), screen))
        groups[screen] = fitting[0]
    sizes = {i["specId"]: (i["dimensions"]["maxWidth"], i["dimensions"]["maxHeight"]) for i in table.get("imageSpecs") or ()}
    devices = {g["placementProfileGroupId"] for g in profiles if g.get("platform") in [platform for platform, _ in SCREENS.values()]}
    most = {group: limit["maxCount"] for feature in table.get("features") or () if feature["featureId"] == "APP_STORE_VERSIONS"
            for policy in feature["placementPolicies"] if policy["placementType"] == PICTURE for limit in policy["groupLimits"] for group in limit["groupIds"]}
    return Table(groups, specs, sizes, devices, most)


def placements(apple, texts_id):
    """The pictures and videos of one language of a version, in the order of the page."""
    rows, included = apple.listed("appStoreVersionLocalizations/%s/placements" % texts_id)
    images = {i["id"]: i["attributes"] for i in included if i["type"] == "appAssetLibraryImages"}
    for row in rows:
        (apple.mine if texts_id in apple.own.get("appStoreVersionLocalizations", ()) else apple.part)(row)
    return [Placed(row["id"], row["attributes"].get("placementType"), row["attributes"].get("placementGroup"), linked(row, "image").get("id"),
                   images.get(linked(row, "image").get("id")) or {}, str(row["attributes"].get("state") or ""), row["attributes"].get("stateDetails"))
            for row in rows]


def is_ours(held, p):
    """Apple's library keeps no checksum, so the name that fill gives a picture there carries ours."""
    return (held.get("fileSize"), held.get("fileName")) == (p["bytes"], p["file"]) and p["sha256"][:20] in (held.get("referenceName") or "")


def finished(r):
    """Processed at Apple, in the library and at its place on the page."""
    return r.held.get("state") in PICTURE_READY and r.state in PLACE_READY


def told(state, details=None):
    """A state of a picture for the log, with the codes that Apple gives as its reasons."""
    codes = sorted({word(d.get("code")) for d in details or ()})
    return (word(state) if state else "NO STATE") + (" (%s)" % ", ".join(codes) if codes else "")


def counted(states):
    return ", ".join("%s %d" % one for one in sorted(collections.Counter(states).items()))


def states_of(rows):
    """What Apple says of these pictures, in the library and at their places, and of how many."""
    return "library %s, place %s" % (counted(told(r.held.get("state"), r.held.get("stateDetails")) for r in rows), counted(told(r.state, r.details) for r in rows))


Shown = collections.namedtuple("Shown", "held has_sum finished")  # one picture of a set, for picture_line()


def picture_line(what, some, ours, filled_in=False, more="", only_told=()):
    """Compares a set of pictures with ours: how many, and place by place the size, the file name, the sum and whether Apple has finished it.
    What is in only_told holds up nothing."""
    apart = {"number": len(some) != len(ours)}
    for shown, p in zip(some, ours):
        for name, right in (("size", shown.held.get("fileSize") == p["bytes"]), ("file name", shown.held.get("fileName") == p["file"]), ("sum", shown.has_sum(p)),
                            ("finished at Apple", shown.finished)):
            apart[name] = apart.get(name) or not right
    names = ", ".join(name for name, wrong in apart.items() if wrong and name not in only_told)
    more = "".join("; another %s, which holds up nothing" % name for name in only_told if apart.get(name)) + more
    detail = "%d there, %d wanted%s%s" % (len(some), len(ours), "; not as wanted: " + names if some and names else "", more)
    return Line(what, same(not names) if some else "MISSING", detail, (HAND_IN, RELEASE), filled_in)


def look_at_pictures(apple, wanted, page):
    if not page.texts_id:
        return [Line("pictures", "NOT COMPARED", "there is not one language", ALL)]
    table, rows = picture_table(apple), placements(apple, page.texts_id)
    held = {screen: [r for r in rows if (r.kind, r.group) == (PICTURE, group)] for screen, group in table.groups.items()}
    old, others, media = collections.Counter(), collections.Counter(), collections.Counter()
    for r in rows:
        if r.kind != PICTURE or r.group not in table.groups.values():
            kind = old if r.kind == PICTURE and r.group in table.devices else others if str(r.kind).endswith(PICTURE) else media
            kind["%s %s" % (word(r.kind), word(r.group))] += 1
    lines = []
    for screen, ours in wanted.pictures.items():
        lines.append(picture_line("pictures " + screen, [Shown(r.held, lambda p, held=r.held: is_ours(held, p), finished(r)) for r in held[screen]], ours, True,
                                  "; " + states_of(held[screen]) if held[screen] else ""))
    # Apple does not say that its older list and the library hold the same, so both have to be as wanted.
    older = apple.older_list("appStoreVersionLocalizations/%s/appScreenshotSets" % page.texts_id, "screenshotDisplayType", "appScreenshots")
    for kind, screen in OLD_LIST.items() if older is not None else ():
        some, ours = older.pop(kind, []), wanted.pictures[screen]
        more = "" if [s.get("fileSize") for s in some] == [r.held.get("fileSize") for r in held[screen]] else "; other sizes than in the library"
        if some:
            more += "; state " + counted(told((s.get("assetDeliveryState") or {}).get("state")) for s in some)
        # This list has a checksum of its own, but only for a picture that was once uploaded with one. The library's have none.
        # Whether it shows the file names of the library, Apple does not say. So another one is only told.
        lines.append(picture_line("older list, " + kind, [
            Shown(s, lambda p, md5=s.get("sourceFileChecksum"), screen=screen: md5 in (None, "", wanted.md5(screen, p)),
                  (s.get("assetDeliveryState") or {}).get("state") == "COMPLETE") for s in some], ours, only_told=("file name",), more=more))
    if older is None:
        lines.append(Line("older list of pictures", "NONE", "Apple does not have it any more"))
    others.update({"older list " + kind: len(some) for kind, some in (older or {}).items()})
    videos = apple.older_list("appStoreVersionLocalizations/%s/appPreviewSets" % page.texts_id, "previewType", "appPreviews") or {}
    media.update({"older list " + kind: len(some) for kind, some in videos.items()})
    for what, some, waits, goes in (("pictures for other iPhones and iPads", old, (HAND_IN, RELEASE), True), ("pictures that fill leaves", others, (HAND_IN, RELEASE), False),
                                    ("preview videos and other media", media, ALL, False)):
        lines.append(Line(what, "THERE, NOT WANTED" if some else "NONE", ", ".join("%s %d" % one for one in sorted(some.items())), waits, goes))
    return lines


def look_at_release(apple, wanted, page):
    build = apple.one("appStoreVersions/%s/build" % page.id) if page.is_there else None
    phased = apple.one("appStoreVersions/%s/appStoreVersionPhasedRelease" % page.id) if page.is_there else None
    built = number(build["attributes"].get("version")) if build else ""
    kind, slow = page.attributes.get("releaseType") if page.is_there else None, word(phased["attributes"].get("phasedReleaseState")) if phased else ""
    by_hand = kind == "MANUAL" and not page.attributes.get("earliestReleaseDate")
    return [Line("build of the version", same(built == wanted.build) if built else "MISSING", built, (HAND_IN, RELEASE), True),
            Line("release by hand", same(by_hand) if kind else "MISSING", word(kind) if kind else "", (HAND_IN, RELEASE), True),
            # One that has begun is nothing that fill could put right.
            Line("release over 7 days", same(slow == "INACTIVE") if slow else "MISSING", slow, ALL if slow else (HAND_IN, RELEASE), not slow)]


def look_at_slow_release(apple, _, page):
    """How far the version on sale has come in its 7 days. This line holds up nothing, not even if it cannot be read."""
    def line(version):
        try:
            found = slow_release(apple, apple.part(version)["id"])[1:]
        except Exception as e:
            found = NOT_READ, why(e)
        return Line("slow release of %s, on sale" % number(version["attributes"].get("versionString")), *found)
    return [line(version) for version in page.on_sale()[-1:]]


def our_build(apple, wanted):
    """iPhone and Mac share build numbers, and Apple's filter is not trusted, so the platform is looked at here."""
    rows, included = apple.listed("builds", **{"filter[version]": wanted.build})
    phones = {i["id"] for i in included if i["type"] == "preReleaseVersions"
              and (i["attributes"].get("platform"), i["attributes"].get("version")) == (PLATFORM, wanted.version)}
    return next((r for r in rows if linked(r, "preReleaseVersion").get("id") in phones and r["attributes"].get("version") == wanted.build), None)


def look_at_build(apple, wanted, _):
    build = our_build(apple, wanted)
    if not build:
        return [Line("build " + wanted.build, "MISSING", "Apple has no such iPhone build of this version", ALL)]
    found = build["attributes"]
    state = "EXPIRED" if found.get("expired") is not False else word(found.get("processingState"))
    answer = {False: "SAME", True: "DIFFERENT"}.get(found.get("usesNonExemptEncryption"), "OPEN")
    return [Line("build " + wanted.build, "THERE" if state == "VALID" else state, "", ALL),
            Line("its answer about encryption", answer, "" if answer == "SAME" else "a person answers that", ALL)]


def look_at_note(apple, wanted, page):
    """What App Review gets. The contact, the sign-in name and the notes become words of the log here, and go no further."""
    def held(version):
        return (apple.one("appStoreVersions/%s/appStoreReviewDetail" % version) or {}).get("attributes") or {}

    detail = held(page.id)
    email, note = flat(detail.get("contactEmail")).strip(), match(detail.get("notes"), wanted.note)
    lines = [Line("note", note, "", (HAND_IN,), True)]
    # What stands in the note of the version on sale. These lines hold up nothing.
    on_sale = page.on_sale()[-1:]
    for version in on_sale:
        older = held(apple.part(version)["id"]).get("notes")
        what = "note of %s, on sale" % number(version["attributes"].get("versionString"))
        found = "MISSING" if not flat(older) else "OURS ALREADY" if match(older, wanted.note) == "SAME" else "THERE"
        copied = "" if version["id"] == page.id else "the note above is the same" if flat(older) == flat(detail.get("notes")) else "the note above is another"
        phrase = OLD_NOTE_PHRASE in " ".join(flat(older).split())
        lines += [Line(what, found, copied), Line('"%s" in it' % OLD_NOTE_PHRASE, "THERE" if phrase else "MISSING")]
    return lines + ([] if on_sale else [Line("note of the version on sale", "MISSING", "no version is on sale")]) + [
        Line("contact e-mail", same(email == CONTACT_EMAIL) if email else "MISSING", "", (HAND_IN,), True),
        Line("contact name and phone", there(*(detail.get("contact" + n) for n in ("FirstName", "LastName", "Phone"))), "", (HAND_IN,)),
        Line("sign-in required", "YES" if detail.get("demoAccountRequired") is True else "NO", "", (HAND_IN,)),
        Line("sign-in name", there(detail.get("demoAccountName")), "", (HAND_IN,)),
        Line("kind of the sign-in name", kind_of(detail.get("demoAccountName")))]


Submission = collections.namedtuple("Submission", "id platform state inside")  # inside: the ids of versions, None for anything else


def open_submissions(apple):
    found = []
    for row in apple.listed("apps/%s/reviewSubmissions" % APP_ID)[0]:
        if state_of(row) != "COMPLETE":
            items, _ = apple.listed("reviewSubmissions/%s/items" % apple.part(row)["id"])
            found.append(Submission(row["id"], word(row["attributes"].get("platform"), "IOS|MAC_OS|TV_OS|VISION_OS"), state_of(row),
                                    [linked(i, "appStoreVersion").get("id") for i in items]))
    return found


def our_draft(some, page):
    """The one open submission that is not the Mac's, if it is the iPhone's, not handed in, and holds this version alone or nothing."""
    counted = [one for one in some if one.platform != "MAC_OS"]
    right = len(counted) == 1 and counted[0][1:3] == (PLATFORM, "READY_FOR_REVIEW") and counted[0].inside in ([], [page.id] if page.is_there else [])
    return counted[0] if right else None


def look_at_submissions(apple, wanted, page):
    """What is open at App Review. A draft with this version alone does not hold up a hand-in, nor, from 1.4.43 on, does the
    Mac app: Apple takes each platform by itself,
    https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/overview-of-submitting-for-review
    """
    some, lines = open_submissions(apple), []
    apart = tuple(map(int, wanted.version.split("."))) >= MAC_APART_FROM
    for one in some:
        holding = "nothing" if not one.inside else "this version alone" if page.is_there and one.inside == [page.id] else "something else"
        fine = apart if one.platform == "MAC_OS" else one == our_draft(some, page)
        lines.append(Line("open submission", one.state, "%s, holding %s" % (one.platform, holding), () if fine else (HAND_IN,)))
    return sorted(lines) or [Line("open submission", "NONE")]


def look_at_countries(apple, *_):
    availability = apple.one("apps/%s/appAvailabilityV2" % APP_ID)
    if not availability:
        raise Stop("Apple names no countries for the app")
    rows, _ = apple.listed("appAvailabilities/%s/territoryAvailabilities" % apple.part(availability)["id"])
    codes = {word(linked(row, "territory").get("id"), "[A-Z]{3}"): row["attributes"] for row in rows}
    if not codes or "UNKNOWN" in codes or len(codes) != len(rows):
        raise Stop("Apple's list of countries is empty, or not of one entry for each code")
    # Without a clear "no" a country counts as switched on.
    on = {code for code, a in codes.items() if a.get("available") is not False}
    selling = {code for code, a in codes.items() if {"AVAILABLE", "PROCESSING_TO_NOT_AVAILABLE"} & set(a.get("contentStatuses") or [])}
    more = "" if on == SOLD_IN else ". Only %s can hold up a hand-in or a release, the others do not" % " and ".join(NOT_SOLD_IN)
    lines = [Line("countries", same(on == SOLD_IN), "switched on in %d, wanted are %d%s" % (len(on), len(SOLD_IN), more))]
    for what, some in (("wanted, but switched off", SOLD_IN - on), ("switched on, but not wanted", on - SOLD_IN),
                       ("switched on, but not on sale by Apple's own state", on - selling),
                       ("switched off, but still on sale by Apple's own state", selling - on)):
        lines.append(Line(what, str(len(some)) if some else "NONE", " ".join(sorted(some))))
    # Whether the app goes on sale in countries that Apple adds later.
    new = {True: "YES", False: "NO"}.get(availability["attributes"].get("availableInNewTerritories"), "UNKNOWN")
    lines.append(Line("new countries by themselves", new, "", (HAND_IN,), good=("NO",)))
    for code in NOT_SOLD_IN:
        # "Switched off" alone is not enough: Apple has to say of the country what state it is in.
        known = (codes.get(code) or {}).get("contentStatuses")
        lines.append(Line("off sale in " + code, "NO" if code in on else "NOT KNOWN" if not known else "NOT YET" if code in selling else "YES", "", (HAND_IN, RELEASE)))
    return lines


def devices_told(text, wanted):
    """SAME, NO NUMBER, or OTHER NUMBER with the digits: what a text says of the number of devices, in digits or in a word."""
    found = {NUMBERS.get(n) or int(n) for n in re.findall(r"\b([0-9]{1,3}|%s)(?:[ \u00a0-][a-z]+)?[ \u00a0-]devices?\b" % "|".join(NUMBERS), flat(text).lower())}
    return "NO NUMBER" if not found else "SAME" if found == {wanted} else "OTHER NUMBER " + "+".join(map(str, sorted(found)))


def look_at_subscriptions(apple, *_):
    """What each says of its plan and the number of devices. These lines hold up nothing."""
    lines = []
    for group in apple.listed("apps/%s/subscriptionGroups" % APP_ID)[0]:
        for row in apple.listed("subscriptionGroups/%s/subscriptions" % apple.part(group)["id"])[0]:
            product, at = row["attributes"].get("productId") or "", "subscriptions/%s/" % apple.part(row)["id"]
            plan = next((p for p in DEVICES if ".%s." % p in product), None)
            rows = sorted(apple.listed(at + "subscriptionLocalizations")[0], key=language)
            told = [devices_told(row["attributes"].get("description"), DEVICES.get(plan)) for row in rows]
            named = plan and rows and all(plan in flat(row["attributes"].get("name")).lower() for row in rows)
            found = next((word for word in ("OTHER NUMBER", "NO NUMBER") for t in told if t.startswith(word)), same(named))
            beside = [what for what, path in (("offer codes", "offerCodes"), ("win-back offers", "winBackOffers"), ("App Store image", "images"))
                      if apple.listed(at + path)[0]] + (["promoted"] if apple.one(at + "promotedPurchase") else [])
            lines.append(Line(word(product, r"[a-z0-9.]{1,80}"), found, "%s; %s devices in its description: %s; the plan in its name: %s; beside it: %s" % (
                state_of(row), DEVICES.get(plan, "?"), ", ".join("%s %s" % (language(r), t) for r, t in zip(rows, told)) or "no language", same(named),
                ", ".join(beside) or "nothing")))
    return sorted(lines) or [Line("subscriptions", "MISSING")]


LOOKS = (("Version", look_at_version), ("Texts", look_at_texts), ("Name", look_at_name), ("Pictures", look_at_pictures),
         ("How it is released", look_at_release), ("The slow release now", look_at_slow_release), ("Build", look_at_build), ("For App Review", look_at_note),
         ("Submissions to App Review", look_at_submissions), ("Countries", look_at_countries), ("Subscriptions", look_at_subscriptions))


def look(apple, wanted):
    """Reads the whole page and prints it. A part that could not be read holds up everything."""
    page, lines = Page(apple, wanted), []
    for title, look_at in LOOKS:
        print("\n" + title)
        try:
            found = look_at(apple, wanted, page)
        except Exception as e:  # the other questions are still worth an answer
            found = [Line(title, UNREAD, why(e), ALL)]
        for line in found:
            print("  %-17s  %s%s" % (line.found, line.what, ": " + line.detail if line.detail else ""))
        lines += found
    print("\nTo fill in: " + (", ".join(to_fill_in(lines)) or "nothing"))
    for step in ALL:
        print("What holds up %s now: %s" % (step, "; ".join(held_up(lines, step)) or "nothing that was read here"))
    print("password: not asked. A person has to look whether it is filled in.")
    print("Not read: the privacy answers, the age rating, the rating by customers, prices, agreements, messages of App Review.")
    return page, lines


def held_up(lines, step):
    return ["%s: %s" % (line.what, line.found) for line in lines if step in line.waits and line.found not in line.good]


def to_fill_in(lines):
    return [line.what for line in lines if line.filled_in and line.found not in line.good]


def look_again(apple, wanted, page, step):
    """Once more, right before the write that counts: everything that can hold up this step, now."""
    now = Page(apple, wanted)
    lines = [line for look_at in (look_at_version, look_at_texts, look_at_name, look_at_build, look_at_note, look_at_countries, look_at_pictures,
                                  look_at_release, look_at_submissions) for line in look_at(apple, wanted, now)]
    return held_up(lines, step) + ([] if now.id == page.id else ["Apple has another version of this number now"])


def stop_if(reasons, what):
    if reasons:
        raise Stop("%s: %s" % (what, "; ".join(reasons)))


def plan(apple, wanted):
    _, lines = look(apple, wanted)
    stop_if([line.what for line in lines if line.found == UNREAD], "could not be read")
    print("plan: everything else was read%s, nothing was changed." % "".join(", but not the " + line.what.split(",")[0] for line in lines if line.found == NOT_READ))


# ── Filling in ───────────────────────────────────────────────────────────────

def fill(apple, wanted, files, sent_before):
    page, lines = look(apple, wanted)
    stop_if(held_up(lines, FILLING), "not filled in")
    if page.is_there and page.state in REFUSED and sent_before:
        raise Stop("this page.json was handed in before, and Apple refused the version. It takes a new one")
    table = picture_table(apple)
    check_pictures(apple, page, files, table)
    apple.writes = writes_of("fill", wanted, files, sorted(table.groups.values()))
    print("\nFilling in")
    if not page.is_there:
        def made():
            now = Page(apple, wanted)
            return now.is_there and now.languages
        apple.write("version " + wanted.version, made, "POST", "appStoreVersions",
                    {"platform": PLATFORM, "versionString": wanted.version, "releaseType": "MANUAL"}, {"app": ("apps", APP_ID)})
        # Apple fills a new version with what the one before had, so all of it is looked at again.
        page, lines = look(apple, wanted)
        stop_if(held_up(lines, FILLING), "the version was made, but it is not filled in")
        check_pictures(apple, page, files, table)
        print("\nFilling in")
    todo = to_fill_in(lines)

    def put(look_at, names, method, path, *values, **whole):
        """Writes, and then lets the same comparison as above say whether the page is as wanted."""
        def there():
            found = {line.what: line.found for line in look_at(apple, wanted, Page(apple, wanted))}
            return all(found.get(name) in GOOD for name in names)
        if names:
            apple.write(", ".join(names), there, method, path, *values, **whole)

    version, of_version = "appStoreVersions/" + page.id, {"appStoreVersion": ("appStoreVersions", page.id)}
    if "release by hand" in todo:
        day = {"earliestReleaseDate": None} if page.attributes.get("earliestReleaseDate") else {}
        put(look_at_release, ["release by hand"], "PATCH", version, {"releaseType": "MANUAL", **day})
    names = [name for name in VERSION_TEXTS if name in todo]
    put(look_at_texts, names, "PATCH", "appStoreVersionLocalizations/" + page.texts_id, {name: files.texts[name] for name in names})
    if "subtitle" in todo and not page.subtitle_id:  # the rest does not wait for it, and the run ends red
        print("  NOT WRITTEN  subtitle: there is no App Information of ours in preparation, and that of the version on sale is not changed")
    elif "subtitle" in todo:
        put(look_at_name, ["subtitle"], "PATCH", "appInfoLocalizations/" + page.subtitle_id, {"subtitle": files.texts["subtitle"]})
    names = [name for name in ("note", "contact e-mail") if name in todo]
    if names:
        ours = {"note": {"notes": files.note}, "contact e-mail": {"contactEmail": CONTACT_EMAIL}}
        values, detail = {k: v for name in names for k, v in ours[name].items()}, apple.one(version + "/appStoreReviewDetail")
        if detail:
            put(look_at_note, names, "PATCH", "appStoreReviewDetails/" + apple.mine(detail)["id"], values)
        else:
            put(look_at_note, names, "POST", "appStoreReviewDetails", values, of_version)
    if "build of the version" in todo:
        build = apple.mine(our_build(apple, wanted))["id"]
        put(look_at_release, ["build of the version"], "PATCH", version + "/relationships/build", whole={"data": {"type": "builds", "id": build}})
    if "release over 7 days" in todo:
        put(look_at_release, ["release over 7 days"], "POST", "appStoreVersionPhasedReleases", {"phasedReleaseState": "INACTIVE"}, of_version)
    if any(name.startswith("pictures") for name in todo):
        put_pictures(apple, page, files, table)
    apple.writes = {}
    print("\nThe page, read again")
    _, lines = look(apple, wanted)
    stop_if([line.what for line in lines if line.found == UNREAD] + to_fill_in(lines), "not as wanted after the filling")
    print("fill: everything that it fills in is there, read back. Writes sent: %d." % len(apple.sent))


def check_pictures(apple, page, files, table):
    """What would end putting in the pictures half way, looked at before the first write."""
    rows = placements(apple, page.texts_id)
    for screen, group in table.groups.items():
        there, ours = [r.held for r in rows if (r.kind, r.group) == (PICTURE, group)], [p for p in files.pictures if p.screen == screen]
        for p in ours:
            if p.size not in [table.sizes.get(spec) for spec in table.specs[group]]:
                raise Stop("Apple's table takes no picture of %dx%d for %s" % (*p.size, screen))
        more = [p for p in ours if not any(is_ours(held, p.wanted) for held in there)]
        if more and len(there) + len(more) > table.most.get(group, 0):
            raise Stop("old and new pictures for %s together are more than the %d that Apple takes" % (screen, table.most.get(group, 0)))


def put_pictures(apple, page, files, table):
    """The new pictures first. An old one leaves the page only when all new ones are finished at Apple and stand on it."""
    def here():
        return [r for r in placements(apple, page.texts_id) if r.kind == PICTURE and r.group in table.devices]

    def taken_over():  # after a fill that stopped some of ours can stand there, too. They count here only if no others are left
        rows = here()
        return [r for r in rows if not any(r.group == table.groups[p.screen] and is_ours(r.held, p.wanted) for p in files.pictures)] or rows
    # They are finished pictures in a draft. If what Apple says of them is not clear to us, it would not be of a new one.
    wait_for_places(taken_over, "the pictures that it took over from the version before", "no picture was touched")
    rows, images = here(), []
    if shown_on_sale(apple, page) & {r.id for r in rows}:
        raise Stop("a picture of this version belongs to the version on sale, too, so no picture was touched")
    library = apple.mine(apple.call("GET", "apps/%s/assetLibrary" % APP_ID)["data"])["id"]
    stored, _ = apple.listed("appAssetLibraries/%s/images" % library)
    for p in files.pictures:
        # One of ours that stands on the page is the one to go on with, whatever Apple says of it. No second one is laid beside it.
        known = [r.image for r in rows if r.group == table.groups[p.screen] and is_ours(r.held, p.wanted)]
        known += [i["id"] for i in stored if (i["attributes"].get("referenceName"), i["attributes"].get("fileSize")) == (p.values["referenceName"], len(p.data))
                  and i["attributes"].get("state") not in USELESS]
        images.append(apple.mine({"type": "appAssetLibraryImages", "id": known[0]})["id"] if known else upload(apple, library, p))
    wait_until_finished(apple, [(p, image, table.specs[table.groups[p.screen]]) for p, image in zip(files.pictures, images)])
    print("  The new pictures go onto the page now, beside the old ones. The set is whole only when the old ones are off it")
    try:
        replace_pictures(apple, page, files, table, images)
    except Exception as e:
        raise Stop("%s. THE SET OF PICTURES IS NOT WHOLE. On the page now: %s" % (why(e), what_stands_there(apple, page, files, table)))


def what_stands_there(apple, page, files, table):
    """For the last line of a fill that stopped between the first new picture and the last old one."""
    try:
        rows, told = placements(apple, page.texts_id), []
    except Exception as e:
        return "could not be read, " + why(e)
    for screen, group in table.groups.items():
        there = [r.held for r in rows if (r.kind, r.group) == (PICTURE, group)]
        new = sum(any(is_ours(held, p.wanted) for p in files.pictures if p.screen == screen) for held in there)
        told.append("%s: %d new, %d old" % (screen, new, len(there) - new))
    return "; ".join(told) + "; other sizes: %d" % sum(r.kind == PICTURE and r.group in table.devices - set(table.groups.values()) for r in rows)


def replace_pictures(apple, page, files, table, images):
    def here():
        return placements(apple, page.texts_id)

    new = {screen: [] for screen in table.groups}
    for p, image in zip(files.pictures, images):
        name = "%s/%s" % (p.screen, p.wanted["file"])

        def there(spot=(PICTURE, table.groups[p.screen], image)):
            return next((r.id for r in here() if (r.kind, r.group, r.image) == spot), None)
        new[p.screen].append(there() or apple.write(
            "picture %s on the page" % name, there, "POST", "appAssetLibraryPlacements",
            {"placementType": PICTURE, "placementGroup": table.groups[p.screen]},
            {"image": ("appAssetLibraryImages", image), "appStoreVersionLocalization": ("appStoreVersionLocalizations", page.texts_id)}))
        # Before the next one is laid. So if Apple's word for a new picture is not clear to us, the first one shows it.
        wait_for_places(lambda id=new[p.screen][-1]: [r for r in here() if r.id == id], "the new picture " + name, "no old one was removed")
    rows, ours = here(), {id for ids in new.values() for id in ids}
    old = [r for r in rows if r.kind == PICTURE and r.group in table.devices and r.id not in ours]
    if old:
        if len(ours) != len(files.pictures) or not ours <= {r.id for r in rows if finished(r)}:
            raise Stop("not all new pictures stand on the page and are finished, so no old one is removed")
        if shown_on_sale(apple, page) & {r.id for r in old}:
            raise Stop("an old picture belongs to the version on sale, too, so none is removed")
        apple.own["old pictures"] = {r.id for r in old}
        for r in old:
            apple.write("an old picture off the page, %s" % word(r.group), lambda id=r.id: id not in [r.id for r in here()],
                        "DELETE", "appAssetLibraryPlacements/" + r.id)
    for screen, group in table.groups.items():
        def in_order(spot=(PICTURE, group), ids=new[screen]):
            return [r.id for r in here() if (r.kind, r.group) == spot] == ids
        if not in_order():
            apple.write("order of the pictures " + screen, in_order, "POST", "appAssetLibraryPlacementOrderingRequests", {"placementGroup": group},
                        {"orderedPlacements": ("appAssetLibraryPlacements", new[screen]),
                         "appStoreVersionLocalization": ("appStoreVersionLocalizations", page.texts_id)})


def shown_on_sale(apple, page):
    """The ids of all pictures on the page of the iPhone version on sale."""
    ids = set()
    for version in page.on_sale():
        for row in apple.listed("appStoreVersions/%s/appStoreVersionLocalizations" % apple.part(version)["id"])[0]:
            ids |= {r.id for r in placements(apple, apple.part(row)["id"])}
    return ids


def upload(apple, library, p):
    """Puts one picture into Apple's library, https://developer.apple.com/documentation/appstoreconnectapi/uploading-and-managing-image-assets
    If a step fails, what is left there shows nowhere, and the next fill begins anew.
    """
    name, body = "%s/%s" % (p.screen, p.wanted["file"]), body_of("POST", "appAssetLibraryImages", p.values, {"assetLibrary": ("appAssetLibraries", library)})
    image = apple.mine(apple.call("POST", "appAssetLibraryImages", None, body)["data"])
    steps = image["attributes"]["uploadOperations"]
    permit_upload(steps, len(p.data))
    for step in steps:
        apple.sent.append(("PUT", name, step["offset"]))
        # These addresses work without our token, so they do not get it.
        status, _ = send("PUT", step["url"], {h["name"]: h["value"] for h in step.get("requestHeaders") or ()}, p.data[step["offset"]:step["offset"] + step["length"]])
        if status // 100 != 2:
            raise Stop("the upload of %s ended with HTTP %d" % (name, status))
    path = "appAssetLibraryImages/" + image["id"]
    apple.write("picture %s in Apple's library" % name, lambda: state_of(apple.call("GET", path)["data"]) != "AWAITING_UPLOAD", "PATCH", path, {"uploaded": True})
    return image["id"]


def wait_for(open_ones, what):
    """Asks again for up to 5 minutes, until open_ones() gives none any more."""
    for pause in FIVE_MINUTES:
        some = open_ones()
        if not some or pause is None:
            break
        time.sleep(pause)
    stop_if(some, what)


def wait_for_places(rows, what, left):
    """Until all of them are finished at their places. A word that says neither that nor "wait" ends it at once."""
    def open_ones():
        there = rows()
        some = [r for r in there if not finished(r)]
        if any(r.held.get("state") not in PICTURE_READY | {"UPLOAD_COMPLETE"} or r.state not in PLACE_READY | PLACE_WAITS for r in some):
            raise Stop('Apple says neither "finished" nor "wait" of %s, and %s: %s' % (what, left, states_of(some)))
        return [states_of(some)] if some else [] if there else ["there is none"]
    wait_for(open_ones, "after 5 minutes Apple has not finished %s, and %s" % (what, left))


def wait_until_finished(apple, images):
    def open_ones():
        some = []
        for p, image, specs in images:
            name, found = "%s/%s" % (p.screen, p.wanted["file"]), apple.call("GET", "appAssetLibraryImages/" + image)["data"]
            if state_of(found) in PICTURE_READY:
                if found["attributes"].get("specId") not in specs:
                    raise Stop("Apple does not take %s for this screen" % name)
            elif state_of(found) == "UPLOAD_COMPLETE":
                some.append(name)
            else:
                raise Stop("Apple could not use %s: %s" % (name, told(found["attributes"].get("state"), found["attributes"].get("stateDetails"))))
        return some
    wait_for(open_ones, "Apple has not finished the uploaded pictures after 5 minutes, and none was put on the page")


# ── Handing in ───────────────────────────────────────────────────────────────

def hand_in(apple, wanted):
    page, lines = look(apple, wanted)
    stop_if(held_up(lines, HAND_IN), "not handed in")
    apple.writes = writes_of("send")
    print("\nHanding in")

    def draft():
        found = our_draft(open_submissions(apple), page)
        return found and apple.mine({"type": "reviewSubmissions", "id": found.id}) and found

    def holds_it():
        found = draft()
        return found and found.inside == [page.id] and found
    ours = draft() or apple.write("a submission for the iPhone", draft, "POST", "reviewSubmissions", {"platform": PLATFORM}, {"app": ("apps", APP_ID)})
    if not ours.inside:
        ours = apple.write("version %s in it" % wanted.version, holds_it, "POST", "reviewSubmissionItems", None,
                           {"reviewSubmission": ("reviewSubmissions", ours.id), "appStoreVersion": ("appStoreVersions", page.id)})
    stop_if(look_again(apple, wanted, page, HAND_IN) + ([] if holds_it() else ["the submission does not hold this version alone"]), "not handed in")

    def handed_in():
        return next((one.state for one in open_submissions(apple) if one.id == ours.id and one.state in WITH_APPLE), None)
    state = apple.write("handed in", handed_in, "PATCH", "reviewSubmissions/" + ours.id, {"submitted": True})
    for pause in PAUSES:
        now = Page(apple, wanted)
        if now.state in WITH_APPLE or pause is None:
            break
        time.sleep(pause)
    print("\nApple's state now: version %s (%s) is %s, its submission is %s." % (now.number, wanted.build, now.state, state))
    if now.state not in WITH_APPLE:
        raise Stop("the submission is with Apple, but the version does not say so")
    print("send: handed in to App Review.")


# ── Releasing, and the 7 days after it ───────────────────────────────────────

def release(apple, wanted):
    page, lines = look(apple, wanted)
    stop_if(held_up(lines, RELEASE), "not released")
    stop_if(look_again(apple, wanted, page, RELEASE), "not released")
    apple.writes = writes_of("release")
    print("\nReleasing")

    def state():
        return next((state_of(v) for v in iphone_versions(apple) if v["id"] == page.id), "MISSING")

    def released():
        now = state()
        return now in RELEASED and now
    # Apple keeps no list of these requests, so the state of the version has to show it, and that may take a while.
    now = apple.write("release of %s" % wanted.version, released, "POST", "appStoreVersionReleaseRequests", None,
                      {"appStoreVersion": ("appStoreVersions", page.id)}, pauses=FIVE_MINUTES, tell=True)
    for pause in FIVE_MINUTES:
        _, slow, day = slow_release(apple, page.id)
        if (now, slow) == (ON_SALE, "ACTIVE") or pause is None:
            break
        time.sleep(pause)
        now = state()
    print("\nApple's state now: version %s (%s) is %s, its slow release is %s, %s." % (wanted.version, wanted.build, now, slow, day))
    if slow not in {ON_SALE: ("ACTIVE",), "PROCESSING_FOR_DISTRIBUTION": ("INACTIVE", "ACTIVE")}.get(now, ()):
        raise Stop("the version is released, but not in its 7 days as wanted")
    print("release: released. " + ("It is on sale, and its 7 days have begun." if now == ON_SALE else "It is not on sale yet, Apple is still at work. A plan later says when it is."))


def change_slow_release(apple, mode, version, build):
    """Pauses the slow release of the version on sale, or lets it go on. It has to be the version and the build that were named."""
    def now():
        rows = [v for v in iphone_versions(apple) if v["attributes"].get("versionString") == version]
        if [state_of(v) for v in rows] != [ON_SALE]:
            raise Stop("version %s is not the one on sale: %s" % (version, ", ".join(map(state_of, rows)) or "MISSING"))
        built = apple.one("appStoreVersions/%s/build" % apple.part(rows[0])["id"])
        if not built or built["attributes"].get("version") != build:
            raise Stop("version %s is on sale with another build than %s" % (version, build))
        return slow_release(apple, rows[0]["id"])

    phased, state, day = now()
    print("Slow release of %s (%s): %s, %s" % (version, build, state, day))
    if state not in SLOW.values():
        raise Stop("only a slow release that has begun and is not over can be paused or go on, and this one is %s" % state)
    if state == SLOW[mode]:
        print("%s: it is %s already. Nothing was sent." % (mode, state))
        return
    apple.writes = writes_of(mode)

    def changed():
        _, state, day = now()
        return state == SLOW[mode] and day
    day = apple.write("slow release " + SLOW[mode], changed, "PATCH", "appStoreVersionPhasedReleases/" + apple.mine(phased)["id"],
                      {"phasedReleaseState": SLOW[mode]}, tell=True)
    print("Slow release of %s (%s) now: %s, %s" % (version, build, SLOW[mode], day))
    print("pause: the automatic updates are paused. Everybody can still load this version in the App Store." if mode == "pause" else "go-on: the automatic updates go on.")


def run(args, sent):
    if not re.fullmatch(r"\d{1,3}\.\d{1,2}\.\d{1,2}", args.version) or not re.fullmatch(r"[1-9]\d{3,6}", args.build):
        raise Stop("--version must look like 1.4.42 and --build like 10443")
    if args.mode == "pause":  # the brake: neither a file of this repository nor a run before it may hold it up
        return change_slow_release(Apple(token_source(), sent), args.mode, args.version, args.build)
    wanted = Wanted(WANTED)
    # The version on sale can still be in its 7 days when page.json is for the next one already.
    if args.mode != "go-on" and (wanted.version, wanted.build) != (args.version, args.build):
        raise Stop("page.json is for %s (%s), not for the version and the build that were named" % (number(wanted.version), number(wanted.build)))
    print("page.json: %s (%s), sha256 %s" % (number(wanted.version), number(wanted.build), wanted.sum))
    note = os.environ.pop("ASC_REVIEW_NOTE", "")  # out of the environment, which other programs would inherit
    if args.mode in ("fill", "send", "release", "go-on"):
        if args.page != wanted.sum[:12]:
            raise Stop("--page has to be the first 12 characters of the sha256 of page.json")
        files = Files(wanted, note) if args.mode == "fill" else None
        sent_before = run_before(args.mode, wanted)
        apple = Apple(token_source(), sent)
        if args.mode == "fill":
            fill(apple, wanted, files, sent_before)
        elif args.mode == "send":
            hand_in(apple, wanted)
        elif args.mode == "release":
            release(apple, wanted)
        else:
            change_slow_release(apple, args.mode, args.version, args.build)
    if args.mode == "plan":
        plan(Apple(token_source(), sent), wanted)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Compares the iPhone app's App Store page with our files, fills it in, hands the version in, and releases it.")
    parser.add_argument("--mode", required=True, choices=["plan", "fill", "send", "release", "pause", "go-on", "checksum"])
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--page", default="", help="for all that write but pause: the first 12 characters of the sha256 of page.json")
    args, sent = parser.parse_args(argv), []
    try:
        run(args, sent)
        return 0
    except Exception as e:  # a traceback could carry a line of the page into the public log
        after = "Writes sent before this: %d%s" % (len(sent), ", the request to release" if args.mode == "release" else "") if sent else "Nothing was changed"
        if args.mode == "pause":
            after += ". Start pause again, it reads first what is there. If that is red, too, pause by hand in App Store Connect"
        elif sent:
            after += ". Start plan next, nothing else"
        print("::error::%s. %s" % (why(e), after))
        return 1


if __name__ == "__main__":
    sys.exit(main())
