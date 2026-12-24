"""Tests for scripts/play_listing.py: one listing language, and what its text says (MR-3008).

Run: python3 scripts/tests/play_listing_test.py   (Android CI "CI gate self-tests")

Play kept an en-GB listing that the script never wrote, so it stayed on an old
text. And both store texts said the kill switch blocks traffic "until it
reconnects", while the app releases its block once the reconnect attempts are
used up. A fake Play stands in for the API; no credential is read and nothing
leaves the process.
"""
import contextlib
import importlib.util
import io
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]

# The Google client libraries are on the publishing runner only. Nothing here signs in.
_stubs = {name: types.ModuleType(name) for name in (
    "google", "google.oauth2", "google.auth", "google.auth.transport", "google.auth.transport.requests")}
_stubs["google.oauth2"].service_account = None
_stubs["google.auth.transport.requests"].AuthorizedSession = object
_spec = importlib.util.spec_from_file_location("play_listing", ROOT / "scripts" / "play_listing.py")
m = importlib.util.module_from_spec(_spec)
with mock.patch.dict(sys.modules, _stubs):
    _spec.loader.exec_module(m)


class Response:
    def __init__(self, status=200, body=None):
        self.status_code = status
        self.body = body
        self.content = b"{}" if body is not None else b""
        self.text = str(body)

    def json(self):
        return self.body


class FakePlay:
    """One edit of the app's listings. Like Play, it keeps the default language's listing."""

    def __init__(self, listings, default="en-US", refuse_delete=False):
        self.listings = dict.fromkeys(listings, "BirdoVPN")
        self.default = default
        self.refuse_delete = refuse_delete
        self.calls = []

    def call(self, method, url, body=None):
        path = url.split("/applications/app.birdo.vpn", 1)[1]
        self.calls.append((method, path))
        if (method, path) == ("POST", "/edits"):
            return Response(body={"id": "E1"})
        if path.endswith("/tracks"):
            return Response(body={"tracks": []})
        if (method, path) == ("GET", "/edits/E1/listings"):
            return Response(body={"listings": [{"language": k, "title": v} for k, v in self.listings.items()]})
        if path == "/edits/E1/details":
            self.default = body["defaultLanguage"]
        lang = path.removeprefix("/edits/E1/listings/")
        if method == "GET" and lang != path:
            return Response(body={"title": self.listings[lang]}) if lang in self.listings else Response(404, {})
        if method == "PUT":
            self.listings[lang] = body["title"]
        if method == "DELETE" and lang in self.listings:
            if self.refuse_delete or lang == self.default:
                return Response(403, {"error": {"message": "refused"}})
            del self.listings[lang]
        return Response(body={})

    def get(self, url):
        return self.call("GET", url)

    def post(self, url, json=None, data=None, headers=None):
        return self.call("POST", url, json)

    def put(self, url, json=None):
        return self.call("PUT", url, json)

    def patch(self, url, json=None):
        return self.call("PATCH", url, json)

    def delete(self, url):
        return self.call("DELETE", url)

    @property
    def committed(self):
        return any(":commit" in path for _, path in self.calls)


def run(play, mode):
    """(exit status, output) of `play_listing.py <mode>` against the fake."""
    out = io.StringIO()
    with mock.patch.object(m, "session", lambda: play), mock.patch.object(sys, "argv", ["play_listing.py", mode]), \
            contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        try:
            m.main()
        except SystemExit as stop:
            return stop.code, out.getvalue()
    return 0, out.getvalue()


class OneLanguage(unittest.TestCase):
    def test_apply_removes_the_en_gb_listing(self):
        for default in ("en-US", "en-GB"):
            with self.subTest(default_language_before=default):
                play = FakePlay(["en-GB", "en-US"], default=default)
                rc, out = run(play, "--apply")
                self.assertEqual(rc, 0, out)
                self.assertEqual(sorted(play.listings), ["en-US"])
                self.assertEqual(play.default, "en-US")
                self.assertTrue(play.committed)
                self.assertLess(play.calls.index(("DELETE", "/edits/E1/listings/en-GB")), len(play.calls) - 1)

    def test_a_dry_run_stages_the_removal_and_commits_nothing(self):
        play = FakePlay(["en-GB", "en-US"])
        rc, out = run(play, "--dry-run")
        self.assertEqual(rc, 0, out)
        self.assertIn("en-GB listing: removal staged", out)
        self.assertFalse(play.committed)
        self.assertEqual(play.calls[-1], ("DELETE", "/edits/E1"))

    def test_no_en_gb_listing_is_nothing_to_remove(self):
        play = FakePlay(["en-US"])
        rc, out = run(play, "--apply")
        self.assertEqual(rc, 0, out)
        self.assertNotIn(("DELETE", "/edits/E1/listings/en-GB"), play.calls)
        self.assertTrue(play.committed)

    def test_another_language_is_reported_and_left(self):
        play = FakePlay(["de-DE", "en-US"])
        rc, out = run(play, "--apply")
        self.assertEqual(rc, 0, out)
        self.assertIn("::warning::Play has a de-DE listing", out)
        self.assertIn("de-DE", play.listings)

    def test_a_refused_removal_commits_nothing(self):
        play = FakePlay(["en-GB", "en-US"], refuse_delete=True)
        rc, out = run(play, "--apply")
        self.assertNotEqual(rc, 0)
        self.assertIn("remove the en-GB listing failed: HTTP 403", out)
        self.assertFalse(play.committed)
        self.assertEqual(play.calls[-1], ("DELETE", "/edits/E1"))

    def test_probe_names_every_language_and_changes_nothing(self):
        play = FakePlay(["en-GB", "en-US"])
        rc, out = run(play, "--probe")
        self.assertEqual(rc, 0, out)
        self.assertIn("en-GB listing: present (title='BirdoVPN'); apply removes it", out)
        self.assertIn("en-US listing: present", out)
        self.assertEqual([c for c in play.calls if c[0] != "GET"], [("POST", "/edits"), ("DELETE", "/edits/E1")])


class KillSwitchText(unittest.TestCase):
    """VpnManager.giveUp() releases the app's own block when the reconnect budget is spent."""

    SENTENCES = ("if the tunnel drops unexpectedly, the app blocks traffic until it reconnects. "
                 "If reconnecting keeps failing, the app stops blocking. "
                 "Protection applies while BirdoVPN's VPN service is running.")

    def test_play_and_fdroid_say_when_the_block_ends(self):
        fdroid = (ROOT / "fdroid" / "metadata" / "app.birdo.vpn.yml").read_text(encoding="utf-8")
        for store, text in (("Play", m.read_listing_files()["fullDescription"]), ("F-Droid", fdroid)):
            with self.subTest(store=store):
                self.assertEqual(" ".join(text.split()).count(self.SENTENCES), 1)

    def test_the_app_still_releases_the_block(self):
        manager = (ROOT / "app/src/main/java/app/birdo/vpn/service/VpnManager.kt").read_text(encoding="utf-8")
        spent = manager.split("ReconnectPolicy.GiveUpReason.BUDGET_EXHAUSTED -> {", 1)[1].split("\n            }\n", 1)[0]
        self.assertIn("releaseBlock()", spent)


if __name__ == "__main__":
    unittest.main()
