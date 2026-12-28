#!/usr/bin/env python3
"""Read the iPhone app's App Store page and say what is not as wanted. It changes nothing.

store-assets/iphone-app-store/page.json holds what is wanted: the version, the build, the language, the sha256
of each text and of the note for App Review, and the name, size and sha256 of each picture. The texts are not
in it. A sum is that of the text as a file: line ends LF, one at the end.

Modes:
  plan      Reads the page. Says for each point what it found, what is to be filled in, and what would hold up
            a filling, a hand-in and a release now. Exit 1 only if something could not be read.
  checksum  Prints the sha256 of page.json and asks nobody anything.

IT CANNOT WRITE. Every request goes through permit(), which lets only GET through, only to the addresses in the
table READS, with the fields that stand there, and only for the one app and things this run has read as its
parts. Handing in and releasing are done by hand in App Store Connect. The password for App Review is never asked for.

THE LOG IS PUBLIC. It says SAME, DIFFERENT, THERE, MISSING or NONE, and names states, versions, builds, languages,
our products, Apple's names for screens and the codes of countries that are not as expected. Never a text, a note,
a contact, a sign-in or a price: these become one of those words where they are read. Of an error it shows Apple's
code, never the sentence.

Uses the three secrets altool uses, and helpers of asc_store_page.py (the Mac's page), which it does not change.
Written after Apple's App Store Connect API 4.6.1, https://developer.apple.com/documentation/appstoreconnectapi

Usage: asc_iphone_page.py --mode plan --version 1.4.42 --build 10443
Test:  python3 scripts/tests/asc_iphone_page_test.py (Android CI "CI gate self-tests")
"""
import argparse
import collections
import hashlib
import json
import os
import re
import sys
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from asc_store_page import AppleError, Refused, Stop, flat, send, state_of, token_source  # noqa: E402

ROOT = "https://api.appstoreconnect.apple.com/"
APP_ID, BUNDLE_ID, PLATFORM = "6762492199", "app.birdo.vpn", "IOS"
WANTED = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "store-assets", "iphone-app-store", "page.json")
CONTACT_EMAIL = "admin@birdo.app"  # it stands in this repository's README, too
PRIVACY_LINK = "https://birdo.app/privacy"
OLD_NOTE_PHRASE = "request logs"  # what the note of the version on sale is known by
DEVICES = {"operative": 3, "sovereign": 5}  # what the description of each plan's subscriptions has to say

# Where the app is meant to be available. A hand-in and a release wait while it can be bought in one of NOT_SOLD_IN.
SOLD_IN = set("AUS AUT BEL BGR CAN CYP CZE DEU DNK ESP EST FIN GBR GRC HRV HUN IRL ISL ITA KOR LTU LUX LVA MLT NLD NOR NZL POL "
              "PRT ROU SVK SVN SWE USA".split())
NOT_SOLD_IN = ("FRA", "JPN")

VERSION_TEXTS, APP_TEXTS = ("whatsNew", "promotionalText", "description", "keywords"), ("name", "subtitle")
# Apple's fixed names for the store and the screen. The group a picture belongs to is looked up with them, as Apple
# asks: https://developer.apple.com/documentation/appstoreconnectapi/discovering-asset-specifications
SCREENS = {
    "iphone-6.9": ("IPHONE_APP_STORE", "IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY"),
    "ipad-13": ("IPAD_APP_STORE", "IPAD_13_DISPLAY"),
}
OLD_LIST = {"APP_IPHONE_67": "iphone-6.9", "APP_IPAD_PRO_3GEN_129": "ipad-13"}  # the same two in Apple's deprecated list
PICTURE = "APP_SCREENSHOT"

FILLING, HAND_IN, RELEASE = "a filling", "a hand-in", "a release"
ALL = (FILLING, HAND_IN, RELEASE)
# DEVELOPER_REJECTED: taken back by us. After a refusal by Apple (REJECTED and the like) a person looks first.
CAN_BE_FILLED = {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED"}
RIGHT_STATE = {FILLING: CAN_BE_FILLED, HAND_IN: CAN_BE_FILLED | {"READY_FOR_REVIEW"}, RELEASE: {"PENDING_DEVELOPER_RELEASE"}}
FINISHED = {"READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_VERSION"}

# Every request there is: the address (ID: an id that this run has read) and what is asked for.
READS = {
    "apps/ID": {"fields[apps]": "bundleId"},
    "apps/ID/appStoreVersions": {
        "filter[platform]": PLATFORM,
        "fields[appStoreVersions]": "platform,versionString,appVersionState,releaseType,earliestReleaseDate,copyright"},
    "appStoreVersions/ID/appStoreVersionLocalizations": {
        "fields[appStoreVersionLocalizations]": "locale,whatsNew,promotionalText,description,keywords,supportUrl"},
    "appStoreVersions/ID/build": {"fields[builds]": "version"},
    "appStoreVersions/ID/appStoreVersionPhasedRelease": {"fields[appStoreVersionPhasedReleases]": "phasedReleaseState"},
    "appStoreVersions/ID/appStoreReviewDetail": {
        "fields[appStoreReviewDetails]":
            "contactFirstName,contactLastName,contactPhone,contactEmail,demoAccountRequired,demoAccountName,notes"},
    "apps/ID/appInfos": {"fields[appInfos]": "state"},
    "appInfos/ID/appInfoLocalizations": {"fields[appInfoLocalizations]": "locale,name,subtitle,privacyPolicyUrl"},
    "appAssetLibraryRefData": {
        "filter[features]": "APP_STORE_VERSIONS", "fields[appAssetLibraryRefData]": "placementProfileGroups,placementTypes"},
    "appStoreVersionLocalizations/ID/placements": {
        "sort": "placementGroupPosition", "include": "image",
        "fields[appAssetLibraryPlacements]": "placementType,placementGroup,image",
        "fields[appAssetLibraryImages]": "referenceName,fileName,fileSize"},
    "appStoreVersionLocalizations/ID/appScreenshotSets": {
        "include": "appScreenshots", "limit[appScreenshots]": 50, "fields[appScreenshots]": "fileSize",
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


def permit(method, path, added, body, seen):
    """The full list of what to ask for at this address. Raises Refused if this run may not ask."""
    parts = path.split("/")
    shape = "/".join([parts[0]] + ["ID"] * (len(parts) > 1) + parts[2:])
    if method != "GET" or body is not None:
        raise Refused("refused, nothing was sent: %s %s. This script only reads" % (method, shape))
    if shape not in READS or set(added) - ADDED:
        raise Refused("refused, nothing was sent: this script does not read %s, or not in this way" % shape)
    if len(parts) > 1 and parts[1] not in seen.get(parts[0], ()):
        raise Refused("refused, nothing was sent: %s, not a part of the iPhone page" % shape)
    asked = {**READS[shape], **added}
    if "password" in str(asked).lower():  # should a later change ever name it above
        raise Refused("refused, nothing was sent: the password is never asked for")
    return asked


# ── Talking to Apple ─────────────────────────────────────────────────────────

# An error can repeat what the page holds, so only words from these lists are printed.
CODES = r"(STATE_ERROR|ENTITY_ERROR|ENTITY_INVALID|ENTITY_UNPROCESSABLE|PARAMETER_ERROR|PATH_ERROR|NOT_FOUND|NOT_AUTHORIZED|" \
        r"FORBIDDEN|FORBIDDEN_ERROR|METHOD_NOT_ALLOWED|RATE_LIMIT_EXCEEDED|UNEXPECTED_ERROR)" \
        r"(\.(ATTRIBUTE|RELATIONSHIP|INVALID|REQUIRED|ILLEGAL|UNKNOWN|NOT_ALLOWED|REQUIRED_AGREEMENTS_MISSING_OR_EXPIRED))*"
MEANINGS = (  # the first that fits
    ("AGREEMENTS", "Apple asks for an agreement. Only the account's owner can accept one"),
    ("HTTP 401", "The key was not accepted"),
    ("HTTP 403", "The key may not read this, and it is not given more rights for it"),
)


def error_words(raw):
    try:
        errors = json.loads(raw)["errors"]
        words = [e.get("code") for e in errors] + [(e.get("source") or {}).get("parameter") for e in errors]
    except (ValueError, KeyError, TypeError, AttributeError):
        return []
    asked = {name for fields in READS.values() for name in fields}
    return [w if w in asked or re.fullmatch(CODES, str(w)) else "UNKNOWN_CODE" for w in words if w][:10]


def why(e):
    """What may be said in public about a failure. Any but our own could carry a line of the page."""
    if not isinstance(e, (AppleError, Refused, Stop)):
        at = e.__traceback__
        while at.tb_next:
            at = at.tb_next
        return "%s in line %d of %s" % (type(e).__name__, at.tb_lineno, os.path.basename(at.tb_frame.f_code.co_filename))
    return ". ".join([str(e)] + [meaning for sign, meaning in MEANINGS if isinstance(e, AppleError) and sign in str(e)][:1])


class Apple:
    def __init__(self, token):
        self.token, self.seen = token, {"apps": {APP_ID}}

    def part(self, item):
        """Notes that this thing belongs to our page, so that this run may ask about it."""
        if not re.fullmatch(r"[\w.~=-]{1,300}", item["id"], re.ASCII):
            raise Stop("Apple gave an id that cannot stand in an address")
        self.seen.setdefault(item["type"], set()).add(item["id"])
        return item

    def call(self, method, path, added=None, body=None, form=dict):
        params = permit(method, path, added or {}, body, self.seen)
        url = ROOT + ("v2/" if path.startswith("appAvailabilities/") else "v1/") + path + "?" + urllib.parse.urlencode(params)
        status, raw = send(method, url, {"Authorization": "Bearer " + self.token()}, None)
        if status // 100 != 2:
            raise AppleError(status, error_words(raw) + ["for " + path.split("/")[-1]])
        answer = json.loads(raw)
        if not isinstance(answer, dict) or not isinstance(answer.get("data", Ellipsis), form):  # that is not "there is none"
            raise Stop("Apple's answer for %s is not in its form" % path.split("/")[-1])
        return answer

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
        added, rows, included = {"limit": 200, **more}, [], []
        while True:
            answer = self.call("GET", path, added, form=list)
            rows += answer["data"]
            included += answer.get("included") or []
            following = (answer.get("links") or {}).get("next")
            if not following:
                break
            added["cursor"] = urllib.parse.parse_qs(urllib.parse.urlsplit(following).query)["cursor"][0]
        total = ((answer.get("meta") or {}).get("paging") or {}).get("total")
        if total not in (None, len(rows)):
            raise Stop("Apple's list %s is not whole" % path.split("/")[-1])
        return rows, included

    def older_list(self, path, kind, parts):
        """{Apple's name for a screen: the sizes in bytes}, of the lists from before the picture library. Apple is giving them up."""
        try:
            sets, included = self.listed(path)
        except AppleError as e:
            if e.status not in (404, 410):
                raise
            return {}
        size = {i["id"]: i["attributes"].get("fileSize") for i in included if i["type"] == parts}
        held = {word(s["attributes"].get(kind)): [size.get(p["id"]) for p in linked(s, parts) or ()] for s in sets}
        return {name: sizes for name, sizes in held.items() if sizes}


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

class Wanted:
    """page.json, checked before anything is asked of Apple."""

    def __init__(self, file, version, build):
        with open(file, "rb") as f:
            data = f.read()
        self.sum = hashlib.sha256(data).hexdigest()
        try:
            page = json.loads(data)
            self.version, self.build, self.language = page["version"], page["build"], page["language"]
            self.texts, self.note, self.pictures = {t["field"]: t["sha256"] for t in page["texts"]}, page["reviewNote"], page["pictures"]
            pictures = [p for some in self.pictures.values() for p in some]
            whole = (set(page) == {"version", "build", "language", "texts", "reviewNote", "pictures"}
                     and [t["field"] for t in page["texts"]] == [*VERSION_TEXTS, *APP_TEXTS] and all(set(t) == {"field", "sha256"} for t in page["texts"])
                     and set(self.pictures) == set(SCREENS) and all(self.pictures.values()) and all(set(p) == {"file", "bytes", "sha256"} for p in pictures)
                     and all(type(p["bytes"]) is int and re.fullmatch(r"[a-z0-9-]+\.png", p["file"]) for p in pictures)
                     and all(re.fullmatch("[0-9a-f]{64}", s) for s in [*self.texts.values(), self.note, *(p["sha256"] for p in pictures)]))
        except (ValueError, KeyError, TypeError, AttributeError):
            whole = False
        if not whole:
            raise Stop("page.json is not whole, or not in its form")
        if (self.version, self.build) != (version, build):
            raise Stop("page.json is for %s (%s), not for the version and the build that were named" % (number(self.version), number(self.build)))


# ── What is there. Each look_at_... reads one part of the page and returns its lines ─────────────────────────

# what: the point. found: one word for it. waits: what must not be done while the word is not in GOOD.
Line = collections.namedtuple("Line", "what found detail waits filled_in", defaults=("", (), False))
GOOD = {"SAME", "THERE", "NONE", "YES"}


def match(theirs, wanted):
    """SAME, DIFFERENT or MISSING, for a text of the page and the sum it has to have."""
    if not flat(theirs):
        return "MISSING"
    return "SAME" if hashlib.sha256((flat(theirs) + "\n").encode()).hexdigest() == wanted else "DIFFERENT"


def there(*values):
    return "THERE" if all(flat(value).strip() for value in values) else "MISSING"


def same(yes):
    return "SAME" if yes else "DIFFERENT"


class Page:
    """The iPhone version that is looked at, and its one language."""

    def __init__(self, apple, wanted):
        app = apple.call("GET", "apps/" + APP_ID)["data"]
        if (app["id"], app["attributes"].get("bundleId")) != (APP_ID, BUNDLE_ID):
            raise Stop("this is not our app")
        rows, _ = apple.listed("apps/%s/appStoreVersions" % APP_ID)
        rows = [v for v in rows if v["attributes"].get("platform") == PLATFORM]
        rows.sort(key=lambda v: [int(n) for n in re.findall(r"\d+", v["attributes"].get("versionString") or "")])
        ours = [v for v in rows if v["attributes"].get("versionString") == wanted.version]
        self.versions, self.others = rows, [v for v in rows if v not in ours]
        if len(ours) > 1 or not rows:
            raise Stop("Apple lists %d iPhone versions, and %d of them are %s" % (len(rows), len(ours), wanted.version))
        self.is_there = bool(ours)
        shown = (ours or self.others)[-1]  # without ours, the newest there is
        self.id, self.attributes, self.state = apple.part(shown)["id"], shown["attributes"], state_of(shown)
        self.number = number(self.attributes.get("versionString"))
        rows, _ = apple.listed("appStoreVersions/%s/appStoreVersionLocalizations" % self.id)
        self.languages = sorted(language(row) for row in rows)
        # With two languages nothing here can say which of them counts.
        self.texts_id, self.texts = (apple.part(rows[0])["id"], rows[0]["attributes"]) if len(rows) == 1 else (None, {})


def look_at_version(_, wanted, page):
    if page.is_there:
        waits = [step for step in ALL if page.state not in RIGHT_STATE[step]]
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
    infos.sort(key=lambda i: (state_of(i) not in CAN_BE_FILLED, state_of(i) in ("READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_INFO")))
    rows, _ = apple.listed("appInfos/%s/appInfoLocalizations" % apple.part(infos[0])["id"])
    held = next((row["attributes"] for row in rows if language(row) == wanted.language), {})
    lines = [Line(name, match(held.get(name), wanted.texts[name]), "", ALL) for name in APP_TEXTS]
    link, languages = flat(held.get("privacyPolicyUrl")).strip(), sorted(language(row) for row in rows)
    return lines + [Line("privacy link", same(link == PRIVACY_LINK) if link else "MISSING", "", (HAND_IN, RELEASE)),
                    Line("languages of the name", same(languages == [wanted.language]), ", ".join(languages) or "none")]


def look_at_pictures(apple, wanted, page):
    if not page.texts_id:
        return [Line("pictures", "NOT COMPARED", "there is not one language", ALL)]
    table = apple.call("GET", "appAssetLibraryRefData", form=list)["data"][0]["attributes"]
    known = {m["placementGroupId"] for t in table["placementTypes"] if t["placementTypeId"] == PICTURE for m in t["specMappings"]}
    screens = {}
    for screen, names in SCREENS.items():
        groups = [g["placementProfileGroupId"] for g in table["placementProfileGroups"]
                  if (g.get("platform"), g.get("displayClassId")) == names and g["placementProfileGroupId"] in known]
        if len(groups) != 1:
            raise Stop("Apple's table of pictures names %d groups for %s" % (len(groups), screen))
        screens[PICTURE, groups[0]] = screen
    rows, included = apple.listed("appStoreVersionLocalizations/%s/placements" % page.texts_id)
    images = {i["id"]: i["attributes"] for i in included if i["type"] == "appAssetLibraryImages"}
    held = {screen: [] for screen in SCREENS}  # in the order of the page
    others, media = collections.Counter(), collections.Counter()
    for row in rows:
        kind = row["attributes"].get("placementType"), row["attributes"].get("placementGroup")
        if kind in screens:
            held[screens[kind]].append(images.get(linked(row, "image").get("id")) or {})
        else:
            (others if str(kind[0]).endswith(PICTURE) else media)["%s %s" % (word(kind[0]), word(kind[1]))] += 1
    # Apple keeps no checksum. A picture has our size in bytes and our file's name, or our sum in its name in the library.
    lines = []
    for screen, ours in wanted.pictures.items():
        alike = len(held[screen]) == len(ours) and all(
            t.get("fileSize") == p["bytes"] and (t.get("fileName") == p["file"] or p["sha256"][:20] in (t.get("referenceName") or ""))
            for t, p in zip(held[screen], ours))
        lines.append(Line("pictures " + screen, same(alike) if held[screen] else "MISSING",
                          "%d there, %d wanted" % (len(held[screen]), len(ours)), (HAND_IN, RELEASE), True))
    # Apple does not say that its older list and the library hold the same.
    old = apple.older_list("appStoreVersionLocalizations/%s/appScreenshotSets" % page.texts_id, "screenshotDisplayType", "appScreenshots")
    for kind, screen in OLD_LIST.items():
        sizes, ours = old.pop(kind, []), wanted.pictures[screen]
        apart = sizes and sizes != [t.get("fileSize") for t in held[screen]]
        lines.append(Line("older list, " + kind, same(sizes == [p["bytes"] for p in ours]) if sizes else "NONE",
                          "%d there, %d wanted%s" % (len(sizes), len(ours), ", and not those of the library" if apart else ""), (HAND_IN, RELEASE)))
    others.update({"older list " + kind: len(sizes) for kind, sizes in old.items()})
    videos = apple.older_list("appStoreVersionLocalizations/%s/appPreviewSets" % page.texts_id, "previewType", "appPreviews")
    media.update({"older list " + kind: len(sizes) for kind, sizes in videos.items()})
    for what, some, waits in (("pictures for other screens", others, (HAND_IN, RELEASE)), ("preview videos and other media", media, ALL)):
        lines.append(Line(what, "THERE, NOT WANTED" if some else "NONE", ", ".join("%s %d" % one for one in sorted(some.items())), waits))
    return lines


def look_at_release(apple, wanted, page):
    build = apple.one("appStoreVersions/%s/build" % page.id) if page.is_there else None
    phased = apple.one("appStoreVersions/%s/appStoreVersionPhasedRelease" % page.id) if page.is_there else None
    built = number(build["attributes"].get("version")) if build else ""
    kind, slow = page.attributes.get("releaseType") if page.is_there else None, word(phased["attributes"].get("phasedReleaseState")) if phased else ""
    by_hand = kind == "MANUAL" and not page.attributes.get("earliestReleaseDate")
    return [Line("build of the version", same(built == wanted.build) if built else "MISSING", built, (HAND_IN, RELEASE), True),
            Line("release by hand", same(by_hand) if kind else "MISSING", word(kind) if kind else "", (HAND_IN, RELEASE), True),
            Line("release over 7 days", same(slow == "INACTIVE") if slow else "MISSING", slow, (HAND_IN, RELEASE), True)]


def look_at_build(apple, wanted, _):
    """iPhone and Mac share build numbers, and Apple's filter is not trusted, so the platform is looked at here."""
    rows, included = apple.listed("builds", **{"filter[version]": wanted.build})
    phones = {i["id"] for i in included if i["type"] == "preReleaseVersions"
              and (i["attributes"].get("platform"), i["attributes"].get("version")) == (PLATFORM, wanted.version)}
    found = [r["attributes"] for r in rows if linked(r, "preReleaseVersion").get("id") in phones and r["attributes"].get("version") == wanted.build]
    if not found:
        return [Line("build " + wanted.build, "MISSING", "Apple has no such iPhone build of this version", ALL)]
    state = "EXPIRED" if found[0].get("expired") is not False else word(found[0].get("processingState"))
    answer = {False: "SAME", True: "DIFFERENT"}.get(found[0].get("usesNonExemptEncryption"), "OPEN")
    return [Line("build " + wanted.build, "THERE" if state == "VALID" else state, "", ALL),
            Line("its answer about encryption", answer, "" if answer == "SAME" else "a person answers that", ALL)]


def look_at_note(apple, wanted, page):
    """What App Review gets. The contact, the sign-in name and the notes become words of the log here, and go no further."""
    def held(version):
        return (apple.one("appStoreVersions/%s/appStoreReviewDetail" % version) or {}).get("attributes") or {}

    detail = held(page.id)
    email, note = flat(detail.get("contactEmail")).strip(), match(detail.get("notes"), wanted.note)
    lines = [Line("note", note, "", (HAND_IN,), True)]
    # The note of the version on sale has to be the one we know. If it is not, a person looks before ours is filled in.
    on_sale = [v for v in page.versions if state_of(v) == "READY_FOR_DISTRIBUTION"][-1:]
    for version in on_sale:
        older = held(apple.part(version)["id"]).get("notes")
        what = "note of %s, on sale" % number(version["attributes"].get("versionString"))
        found = "MISSING" if not flat(older) else "OURS ALREADY" if match(older, wanted.note) == "SAME" else "THERE"
        copied = "" if version["id"] == page.id else "the note above is the same" if flat(older) == flat(detail.get("notes")) else "the note above is another"
        phrase = OLD_NOTE_PHRASE in " ".join(flat(older).split())
        lines += [Line(what, found, copied, () if note == "SAME" else (FILLING,)),
                  Line('"%s" in it' % OLD_NOTE_PHRASE, "THERE" if phrase else "MISSING", "", () if note == "SAME" else (FILLING,))]
    return lines + ([] if on_sale else [Line("note of the version on sale", "MISSING", "no version is on sale", () if note == "SAME" else (FILLING,))]) + [
        Line("contact e-mail", same(email == CONTACT_EMAIL) if email else "MISSING", "", (HAND_IN,), True),
        Line("contact name and phone", there(*(detail.get("contact" + n) for n in ("FirstName", "LastName", "Phone"))), "", (HAND_IN,)),
        Line("sign-in required", "YES" if detail.get("demoAccountRequired") is True else "NO", "", (HAND_IN,)),
        Line("sign-in name", there(detail.get("demoAccountName")), "", (HAND_IN,))]


def look_at_submissions(apple, _, page):
    """What is open at App Review. A draft with this version alone does not hold up a hand-in, nor does the Mac app: Apple
    takes each platform by itself, https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/overview-of-submitting-for-review
    """
    lines = []
    for row in apple.listed("apps/%s/reviewSubmissions" % APP_ID)[0]:
        if state_of(row) == "COMPLETE":
            continue
        items, _ = apple.listed("reviewSubmissions/%s/items" % apple.part(row)["id"])
        inside, platform = [linked(i, "appStoreVersion").get("id") for i in items], word(row["attributes"].get("platform"), "IOS|MAC_OS|TV_OS|VISION_OS")
        holding = "nothing" if not inside else "this version alone" if page.is_there and inside == [page.id] else "something else"
        lines.append((platform, state_of(row), holding))
    counted = [line for line in lines if line[0] != "MAC_OS"]
    draft = len(counted) == 1 and counted[0][:2] == (PLATFORM, "READY_FOR_REVIEW") and counted[0][2] != "something else"
    return [Line("open submission", state, "%s, holding %s" % (platform, holding), () if draft or platform == "MAC_OS" else (HAND_IN,))
            for platform, state, holding in sorted(lines)] or [Line("open submission", "NONE")]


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
    lines = [Line("countries", same(on == SOLD_IN), "switched on in %d, wanted are %d" % (len(on), len(SOLD_IN)))]
    for what, some in (("wanted, but switched off", SOLD_IN - on), ("switched on, but not wanted", on - SOLD_IN),
                       ("switched on, but not on sale by Apple's own state", on - selling),
                       ("switched off, but still on sale by Apple's own state", selling - on)):
        lines.append(Line(what, str(len(some)) if some else "NONE", " ".join(sorted(some))))
    return lines + [Line("off sale in " + code, "NO" if code in on else "NOT YET" if code in selling else "YES", "", (HAND_IN, RELEASE))
                    for code in NOT_SOLD_IN]


def look_at_subscriptions(apple, *_):
    lines = []
    for group in apple.listed("apps/%s/subscriptionGroups" % APP_ID)[0]:
        for row in apple.listed("subscriptionGroups/%s/subscriptions" % apple.part(group)["id"])[0]:
            product, at = row["attributes"].get("productId") or "", "subscriptions/%s/" % apple.part(row)["id"]
            plan = next((p for p in DEVICES if ".%s." % p in product), None)
            texts = [r["attributes"] for r in apple.listed(at + "subscriptionLocalizations")[0]]
            devices = [set(re.findall(r"\b(\d+)[ \u00a0-]devices?\b", t.get("description") or "")) for t in texts]
            right = plan and texts and all(d == {str(DEVICES[plan])} for d in devices)
            named = plan and texts and all(plan in (t.get("name") or "").lower() for t in texts)
            beside = [what for what, path in (("offer codes", "offerCodes"), ("win-back offers", "winBackOffers"), ("App Store image", "images"))
                      if apple.listed(at + path)[0]] + (["promoted"] if apple.one(at + "promotedPurchase") else [])
            lines.append(Line(word(product, r"[a-z0-9.]{1,80}"), same(right and named), "%s; %s devices in its description: %s; the plan in its name: %s; "
                              "languages: %d; beside it: %s" % (state_of(row), DEVICES.get(plan, "?"), same(right), same(named), len(texts),
                                                                ", ".join(beside) or "nothing")))
    return sorted(lines) or [Line("subscriptions", "MISSING")]


LOOKS = (("Version", look_at_version), ("Texts", look_at_texts), ("Name", look_at_name), ("Pictures", look_at_pictures),
         ("How it is released", look_at_release), ("Build", look_at_build), ("For App Review", look_at_note),
         ("Submissions to App Review", look_at_submissions), ("Countries", look_at_countries), ("Subscriptions", look_at_subscriptions))


def plan(apple, wanted):
    page, lines, unread = Page(apple, wanted), [], []
    for title, look in LOOKS:
        print("\n" + title)
        try:
            found = look(apple, wanted, page)
        except Exception as e:  # the other questions are still worth an answer
            found = [Line(title, "COULD NOT BE READ", why(e), ALL)]
            unread.append(title)
        for line in found:
            print("  %-17s  %s%s" % (line.found, line.what, ": " + line.detail if line.detail else ""))
        lines += found
    wrong = [line for line in lines if line.found not in GOOD]
    print("\nTo fill in: " + (", ".join(line.what for line in wrong if line.filled_in) or "nothing"))
    for step in ALL:
        reasons = ["%s: %s" % (line.what, line.found) for line in wrong if step in line.waits]
        print("What holds up %s now: %s" % (step, "; ".join(reasons) or "nothing that was read here"))
    print("password: not asked. A person has to look whether it is filled in.")
    print("Not read: the privacy answers, the age rating, the rating by customers, prices, agreements, messages of App Review.")
    if unread:
        raise Stop("could not be read: " + ", ".join(unread))
    print("plan: everything else was read, nothing was changed.")


def run(args):
    if not re.fullmatch(r"\d{1,3}\.\d{1,2}\.\d{1,2}", args.version) or not re.fullmatch(r"[1-9]\d{3,6}", args.build):
        raise Stop("--version must look like 1.4.42 and --build like 10443")
    wanted = Wanted(WANTED, args.version, args.build)
    print("page.json: %s (%s), sha256 %s" % (wanted.version, wanted.build, wanted.sum))
    if args.mode == "plan":
        plan(Apple(token_source()), wanted)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Reads the iPhone app's App Store page and says what is not as wanted. It cannot write.")
    parser.add_argument("--mode", required=True, choices=["plan", "checksum"])
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    try:
        run(parser.parse_args(argv))
        return 0
    except Exception as e:  # a traceback could carry a line of the page into the public log
        print("::error::%s. Nothing was changed" % why(e))
        return 1


if __name__ == "__main__":
    sys.exit(main())
