#!/usr/bin/env python3
"""Test for scripts/play_release.py against a stub Play session: no network, no credentials.

The same file is the read-only probe behind latest-follows-play.sh and the emergency halt. When Play's
track list cannot be read, the probe must FAIL (an empty probe read as "nothing to do"), and the halt must
still stop the rollout (MR-2941).

Run: python3 -B .github/scripts/play-release-test.py   (exit 0 = all passed)
PLAY_RELEASE_SCRIPT=<path> runs the same cases against another version (used to show fail-before).
"""
import contextlib
import importlib.util
import io
import json
import os
import sys
import types

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.environ.get("PLAY_RELEASE_SCRIPT") or os.path.join(HERE, "..", "..", "scripts", "play_release.py")


def load():
    """Import the script with google-auth stubbed out; it is not installed where this test runs."""
    for name in ("google", "google.oauth2", "google.oauth2.service_account",
                 "google.auth", "google.auth.transport", "google.auth.transport.requests"):
        sys.modules[name] = types.ModuleType(name)
    sys.modules["google.oauth2"].service_account = sys.modules["google.oauth2.service_account"]
    sys.modules["google.auth.transport.requests"].AuthorizedSession = object
    spec = importlib.util.spec_from_file_location("play_release", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Response:
    def __init__(self, status=200, body=None):
        self.status_code = status
        self.text = body if isinstance(body, str) else json.dumps(body or {})

    def json(self):
        return json.loads(self.text)


PRODUCTION = {"track": "production", "releases": [
    {"status": "inProgress", "versionCodes": ["10441"], "userFraction": 0.1},
    {"status": "completed", "versionCodes": ["10440"]},
]}


def timeout():
    raise TimeoutError("read timed out")


# What GET .../edits/<id>/tracks does. Every key but "readable" is a list that cannot be read.
LISTS = {
    "readable": lambda: Response(body={"tracks": [PRODUCTION]}),
    "HTTP 503": lambda: Response(503, "backend error"),
    "a timeout": timeout,
    "a body that is not JSON": lambda: Response(body="<html>bad gateway</html>"),
}


class Session:
    """Play, as far as the script uses it. Records every write."""

    def __init__(self, track_list, track_status=200):
        self.track_list, self.track_status = track_list, track_status
        self.opened, self.discarded, self.puts, self.commits = [], [], [], []

    def post(self, url, **_):
        if url.endswith("/edits"):
            self.opened.append(f"e{len(self.opened) + 1}")
            return Response(body={"id": self.opened[-1]})
        assert ":commit" in url, url
        self.commits.append(url)
        return Response()

    def get(self, url, **_):
        if url.endswith("/tracks"):
            return self.track_list()
        assert url.endswith("/tracks/production"), url
        return Response(self.track_status, json.loads(json.dumps(PRODUCTION)))

    def put(self, url, json=None, **_):
        self.puts.append((url.rsplit("/", 1)[1], json))
        return Response()

    def delete(self, url, **_):
        self.discarded.append(url.rsplit("/", 1)[1])
        return Response()


def run(module, mode, track_list, **kw):
    s = Session(LISTS[track_list], **kw)
    module.MODE, module.TRACK = mode, "production"
    module.session = lambda: s
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        try:
            rc = module.main()
        except SystemExit as e:
            rc = e.code
        except Exception as e:  # a traceback: python would exit 1
            print(f"Traceback: {type(e).__name__}: {e}")
            rc = 1
    return rc, s, out.getvalue()


passed = failed = 0


def check(name, ok, out):
    global passed, failed
    if ok:
        passed += 1
        print(f"ok:   {name}")
    else:
        failed += 1
        print(f"FAIL: {name}")
        print("".join(f"    out: {line}\n" for line in out.splitlines()), end="")


def main():
    module = load()
    unreadable = [k for k in LISTS if k != "readable"]

    # The probe: green only when the tracks were read.
    rc, s, out = run(module, "probe", "readable")
    check("probe, readable list: exit 0", rc == 0, out)
    check("probe, readable list: prints the 100% build and its end marker",
          "production   completed    versionCodes=['10440']" in out and "probe only" in out, out)
    check("probe, readable list: edit discarded, nothing written",
          s.discarded == ["e1"] and not s.puts and not s.commits, out)
    for why in unreadable:
        rc, s, out = run(module, "probe", why)
        check(f"probe, {why}: exit 1", rc == 1, out)
        check(f"probe, {why}: says the tracks could not be read, no end marker",
              "could not read tracks" in out and "ERROR: " in out and "probe only" not in out, out)
        check(f"probe, {why}: edit discarded, nothing written",
              s.discarded == ["e1"] and not s.puts and not s.commits, out)

    # The emergency halt: stops the rollout whether or not the list can be read.
    for why in LISTS:
        rc, s, out = run(module, "halt", why)
        check(f"halt, {why}: exit 0", rc == 0, out)
        check(f"halt, {why}: the 10% rollout is halted, its fraction kept, the 100% build untouched",
              s.puts == [("production", {"track": "production", "releases": [
                  {"status": "halted", "versionCodes": ["10441"], "userFraction": 0.1},
                  {"status": "completed", "versionCodes": ["10440"]}]})], out)
        check(f"halt, {why}: committed once", len(s.commits) == 1 and "/edits/e1:commit" in s.commits[0], out)

    # The halt still fails when the track it must change cannot be read: there is nothing to write back.
    rc, s, out = run(module, "halt", "readable", track_status=503)
    check("halt, production track unreadable: exit 1", rc == 1, out)
    check("halt, production track unreadable: nothing written, edit discarded",
          not s.puts and not s.commits and s.discarded == ["e1"], out)

    print(f"passed {passed}, failed {failed}")
    if not failed:
        print("all passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
