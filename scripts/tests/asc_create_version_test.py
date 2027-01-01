"""Tests for scripts/asc_create_version.py: which build a version gets, dry runs (MR-2691),
and a red end when the text or the build did not get onto the version.

Run: python3 scripts/tests/asc_create_version_test.py   (Android CI "CI gate self-tests")

iOS and macOS share marketing AND build numbers (1.4.40 is build 10440 on both),
and the build lookup filtered by app and build number only, so creating the
MAC_OS 1.4.40 version could attach the iOS build 10440. A fake App Store Connect
stands in for the API; no token is signed and nothing leaves the process.
"""
import base64
import contextlib
import importlib.util
import io
import os
import sys
import unittest
from pathlib import Path
from unittest import mock
from urllib.parse import parse_qs, urlsplit

_path = Path(__file__).resolve().parents[1] / "asc_create_version.py"
_spec = importlib.util.spec_from_file_location("asc_create_version", _path)
m = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(m)

# Not a key: main() only checks that the decoded value names one. Built at run
# time, so no encoded literal sits in the file for a secret scanner to flag.
_STUB = base64.b64encode(b"stub PRIVATE KEY for tests").decode()
_ENV = {
    "APPSTORE_API_KEY_BASE64": _STUB,
    "APPSTORE_API_KEY_ID": "KEYID",
    "APPSTORE_API_ISSUER_ID": "ISSUER",
}


def build(bid, platform, state="VALID", number="10440"):
    return {"id": bid, "type": "builds", "platform": platform,
            "attributes": {"version": number, "processingState": state}}


class FakeASC:
    """Answers the calls the script makes; records every write."""

    def __init__(self, versions=(), builds=(), honour_platform_filter=True, languages=("en-US",), refuse=()):
        self.versions = list(versions)
        self.builds = list(builds)
        self.honour_platform_filter = honour_platform_filter
        self.languages = list(languages)
        self.refuse = list(refuse)  # (method, part of the path): answered with an error
        self.calls = []

    @property
    def writes(self):
        return [(meth, path) for meth, path, _ in self.calls if meth != "GET"]

    @property
    def build_queries(self):
        return [path for meth, path, _ in self.calls if meth == "GET" and path.startswith("builds?")]

    def attached(self):
        return [p["data"]["id"] for meth, path, p in self.calls
                if meth == "PATCH" and path.endswith("/relationships/build")]

    def texts(self):
        return {path.split("/")[1]: p["data"]["attributes"]["whatsNew"] for meth, path, p in self.calls
                if meth == "PATCH" and path.startswith("appStoreVersionLocalizations/")}

    def __call__(self, tok, path, method="GET", payload=None):
        self.calls.append((method, path, payload))
        if any(method == meth and part in path for meth, part in self.refuse):
            return {"_http": 409, "_err": {"errors": [{"title": "Refused", "detail": "not in this state"}]}}
        if method == "GET" and path.startswith("apps?filter[bundleId]="):
            return {"data": [{"id": "app-1", "attributes": {"name": "Birdo VPN"}}]}
        if method == "GET" and "/appStoreVersions?" in path:
            plat = parse_qs(urlsplit(path).query).get("filter[platform]", [""])[0]
            return {"data": [v for v in self.versions if v["platform"] == plat]}
        if method == "POST" and path == "appStoreVersions":
            return {"data": {"id": "ver-new", "attributes": {"appStoreState": "PREPARE_FOR_SUBMISSION"}}}
        if method == "PATCH" and path.startswith("appStoreVersions/") and "/relationships/" not in path:
            return {"data": {"id": path.split("/")[1], "attributes": {"appStoreState": "PREPARE_FOR_SUBMISSION"}}}
        if method == "GET" and path.endswith("/appStoreVersionLocalizations"):
            return {"data": [{"id": "loc-" + x, "attributes": {"locale": x}} for x in self.languages]}
        if method == "PATCH" and path.startswith("appStoreVersionLocalizations/"):
            return {}
        if method == "GET" and path.startswith("builds?"):
            q = parse_qs(urlsplit(path).query)
            number = q.get("filter[version]", [""])[0]
            plat = q.get("filter[preReleaseVersion.platform]", [None])[0]
            rows = [b for b in self.builds if b["attributes"]["version"] == number]
            if plat and self.honour_platform_filter:
                rows = [b for b in rows if b["platform"] == plat]
            data, included = [], []
            for b in rows:
                prv = "prv-" + b["id"]
                data.append({"id": b["id"], "type": "builds", "attributes": dict(b["attributes"]),
                             "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": prv}}}})
                included.append({"type": "preReleaseVersions", "id": prv,
                                 "attributes": {"platform": b["platform"], "version": "1.4.40"}})
            out = {"data": data}
            if "preReleaseVersion" in q.get("include", [""])[0]:
                out["included"] = included
            return out
        if method == "PATCH" and path.endswith("/relationships/build"):
            return {}
        raise AssertionError(f"unexpected call: {method} {path}")


def run(fake, *argv, exits=0):
    out = io.StringIO()
    code = 0
    with mock.patch.dict(os.environ, _ENV), \
            mock.patch.object(m, "api", fake), \
            mock.patch.object(m, "make_token", lambda *a: "tok"), \
            mock.patch.object(m, "audit_account", lambda *a: None), \
            mock.patch.object(sys, "argv", ["asc_create_version.py", *argv]), \
            contextlib.redirect_stdout(out):
        try:
            m.main()
        except SystemExit as e:
            code = e.code or 0
    if code != exits:
        raise AssertionError(f"exit {code}, not {exits}:\n{out.getvalue()}")
    return out.getvalue()


# The App Store Connect order that bit: the iOS build of the same number first.
BOTH = (build("b-ios", "IOS"), build("b-mac", "MAC_OS"))
MAC_EXISTS = ({"id": "ver-mac", "platform": "MAC_OS",
               "attributes": {"versionString": "1.4.40", "appStoreState": "PREPARE_FOR_SUBMISSION"}},)


class BuildLookup(unittest.TestCase):
    def test_a_mac_version_gets_the_mac_build_not_the_ios_one(self):
        fake = FakeASC(builds=BOTH)
        run(fake, "--platform", "MAC_OS", "--version", "1.4.40", "--build", "10440")
        self.assertEqual(fake.attached(), ["b-mac"])

    def test_an_ios_version_gets_the_ios_build(self):
        fake = FakeASC(builds=(build("b-mac", "MAC_OS"), build("b-ios", "IOS")))
        run(fake, "--platform", "IOS", "--version", "1.4.40", "--build", "10440")
        self.assertEqual(fake.attached(), ["b-ios"])

    def test_the_build_query_names_the_platform(self):
        fake = FakeASC(builds=BOTH)
        run(fake, "--platform", "MAC_OS", "--version", "1.4.40", "--build", "10440")
        self.assertEqual(len(fake.build_queries), 1)
        q = parse_qs(urlsplit(fake.build_queries[0]).query)
        self.assertEqual(q["filter[app]"], ["app-1"])
        self.assertEqual(q["filter[version]"], ["10440"])
        self.assertEqual(q["filter[preReleaseVersion.platform]"], ["MAC_OS"])

    def test_only_the_other_platforms_build_exists_nothing_is_attached(self):
        fake = FakeASC(builds=(build("b-ios", "IOS"),))
        out = run(fake, "--platform", "MAC_OS", "--version", "1.4.40", "--build", "10440")
        self.assertEqual(fake.attached(), [])
        self.assertIn("::warning::", out)

    def test_a_filter_the_api_ignored_still_cannot_attach_the_other_platform(self):
        fake = FakeASC(builds=BOTH, honour_platform_filter=False)
        run(fake, "--platform", "MAC_OS", "--version", "1.4.40", "--build", "10440")
        self.assertEqual(fake.attached(), ["b-mac"])

    def test_a_build_still_processing_is_not_attached(self):
        fake = FakeASC(builds=(build("b-mac", "MAC_OS", state="PROCESSING"),))
        out = run(fake, "--platform", "MAC_OS", "--version", "1.4.40", "--build", "10440")
        self.assertEqual(fake.attached(), [])
        self.assertIn("PROCESSING", out)


class DryRun(unittest.TestCase):
    def test_an_existing_version_is_left_untouched(self):
        fake = FakeASC(versions=MAC_EXISTS, builds=BOTH)
        out = run(fake, "--platform", "MAC_OS", "--version", "1.4.40", "--build", "10440",
                  "--whats-new", "Fixes.", "--dry-run")
        self.assertEqual(fake.writes, [])
        self.assertIn("DRY RUN", out)
        self.assertIn("b-mac", out)
        self.assertNotIn("b-ios", out)

    def test_a_new_version_reports_the_build_it_would_attach(self):
        fake = FakeASC(builds=BOTH)
        out = run(fake, "--platform", "MAC_OS", "--version", "1.4.40", "--build", "10440", "--dry-run")
        self.assertEqual(fake.writes, [])
        self.assertIn("would create MAC_OS version 1.4.40", out)
        self.assertIn("b-mac", out)

    def test_without_dry_run_the_version_is_created_and_the_build_attached(self):
        fake = FakeASC(builds=BOTH)
        run(fake, "--platform", "MAC_OS", "--version", "1.4.40", "--build", "10440")
        self.assertIn(("POST", "appStoreVersions"), fake.writes)
        self.assertEqual(fake.attached(), ["b-mac"])


class WhatDidNotGetThere(unittest.TestCase):
    """The version is there, the text or the build is not: the job is red, and the rest is still done."""

    ARGS = ("--platform", "MAC_OS", "--version", "1.4.40", "--build", "10440", "--whats-new", "Fixes.")

    def test_with_text_and_build_in_place_it_is_green(self):
        fake = FakeASC(versions=MAC_EXISTS, builds=BOTH, languages=("en-US", "de-DE"))
        out = run(fake, *self.ARGS)
        self.assertEqual(fake.texts(), {"loc-en-US": "Fixes.", "loc-de-DE": "Fixes."})
        self.assertEqual(fake.attached(), ["b-mac"])
        self.assertNotIn("::error::", out)

    def test_the_languages_cannot_be_listed(self):
        fake = FakeASC(versions=MAC_EXISTS, builds=BOTH, refuse=[("GET", "/appStoreVersionLocalizations")])
        out = run(fake, *self.ARGS, exits=1)
        self.assertIn("::error::What's New is not set: could not list the languages (HTTP 409)", out)
        self.assertEqual(fake.attached(), ["b-mac"])

    def test_the_version_has_no_language(self):
        fake = FakeASC(versions=MAC_EXISTS, builds=BOTH, languages=())
        out = run(fake, *self.ARGS, exits=1)
        self.assertIn("::error::What's New is not set: the version has no language", out)

    def test_the_text_is_refused_in_one_language(self):
        fake = FakeASC(versions=MAC_EXISTS, builds=BOTH, languages=("en-US", "de-DE"),
                       refuse=[("PATCH", "appStoreVersionLocalizations/loc-en-US")])
        out = run(fake, *self.ARGS, exits=1)
        self.assertIn("::error::What's New is not set for en-US (HTTP 409)", out)
        self.assertIn("not in this state", out)
        self.assertNotIn("not set for de-DE", out)
        self.assertIn("loc-de-DE", fake.texts())
        self.assertEqual(fake.attached(), ["b-mac"])

    def test_the_build_cannot_be_looked_up(self):
        fake = FakeASC(versions=MAC_EXISTS, builds=BOTH, refuse=[("GET", "builds?")])
        out = run(fake, *self.ARGS, exits=1)
        self.assertIn("::error::could not look up build 10440 (HTTP 409)", out)
        self.assertEqual(fake.texts(), {"loc-en-US": "Fixes."})

    def test_the_build_is_refused(self):
        fake = FakeASC(versions=MAC_EXISTS, builds=BOTH, refuse=[("PATCH", "/relationships/build")])
        out = run(fake, *self.ARGS, exits=1)
        self.assertIn("::error::could not attach build 10440 (HTTP 409)", out)
        self.assertNotIn("attached build", out)

    def test_two_things_are_missing_and_both_are_named(self):
        fake = FakeASC(versions=MAC_EXISTS, builds=BOTH, languages=(), refuse=[("GET", "builds?")])
        out = run(fake, *self.ARGS, exits=1)
        self.assertEqual(out.count("::error::"), 2)

    def test_a_dry_run_that_got_no_answer_about_the_build_is_red_too(self):
        fake = FakeASC(versions=MAC_EXISTS, builds=BOTH, refuse=[("GET", "builds?")])
        run(fake, *self.ARGS, "--dry-run", exits=1)
        self.assertEqual(fake.writes, [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
