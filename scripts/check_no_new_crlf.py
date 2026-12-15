#!/usr/bin/env python3
"""No new CRLF in Swift or Kotlin (MR-2812).

The repository has no .gitattributes, so a file committed from a Windows
checkout with core.autocrlf off keeps its CRLF line endings. When MR-2812
counted on 2026-12-05, 54 tracked Swift/Kotlin files were fully CRLF (5 Swift,
49 Kotlin; no Kotlin script), and every edit to one of them risked a
whole-file diff. This check fails if any tracked *.swift, *.kt or *.kts (Kotlin
script, such as build.gradle.kts) file contains a carriage return, unless the
file is on the allow-list below. A CRLF line anywhere, a whole CRLF file and a
lone carriage return all count.

The allow-list only shrinks. ALLOWED_UNTIL_PRS_LAND holds the files that open
pull requests still touch: normalising them now would make those pull requests
conflict on every line. Once the pull requests named against a file have landed
(or closed), normalise it to LF and delete its entry. When the list is empty,
delete it. (Its second section, the 43 Kotlin files that were CRLF on 2026-12-05
and that no open pull request touched, went when MOBILE-KT-CRLF normalised them.)

There is deliberately no repo-wide `* text=auto` in .gitattributes while
ALLOWED_UNTIL_PRS_LAND is not empty: renormalising files that open pull requests edit
would conflict with every one of them.

Git's index is read, not the working tree, so a local core.autocrlf=true
checkout gives the same answer as CI. Outside a git checkout (the self-test's
fixtures) the files are read directly. An allow-listed file that is already LF
is reported as a warning, not a failure: Android CI's Lint Check (a required
check) also runs this file as the pull request's BASE commit has it, and that
copy's allow-list may still name a file the pull request has just normalised.
A pull request cannot widen the allow-list either, because the base copy would
still fail it.

Usage: check_no_new_crlf.py [--root DIR]   (DIR: the repository; default .)
Self-test: python3 scripts/tests/check_no_new_crlf_test.py
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys

EXTENSIONS = (".swift", ".kt", ".kts")

# Open pull requests touch these (2026-12-05). Normalise each one to LF and
# delete its entry once the pull requests named here have landed or closed.
ALLOWED_UNTIL_PRS_LAND: dict[str, str] = {
    "app/src/main/java/app/birdo/vpn/BirdoApp.kt": "#622",
    "app/src/main/java/app/birdo/vpn/data/network/DohResolver.kt": "#622",
    "app/src/main/java/app/birdo/vpn/service/BirdoVpnService.kt": "#622",
    "app/src/main/java/app/birdo/vpn/ui/navigation/BirdoNavGraph.kt": "#623, #660",
    "app/src/main/java/app/birdo/vpn/ui/screen/HomeScreen.kt": "#623, #660",
    "app/src/test/java/app/birdo/vpn/ui/viewmodel/AuthViewModelTest.kt": "#623",
    "iosApp/PacketTunnel/PacketTunnelProvider.swift": "#605, #621",
    "iosApp/iosApp/Services/VPNManager.swift": "#621, #658, #664",
}



def allowed() -> set[str]:
    return set(ALLOWED_UNTIL_PRS_LAND)


def _git(root: str, *args: str, data: bytes | None = None) -> bytes:
    return subprocess.run(["git", "-C", root, *args], input=data, check=True, capture_output=True).stdout


def checked_files(root: str):
    """(repository-relative path, bytes) for every Swift/Kotlin file: git's index in a checkout, a walk otherwise."""
    if os.path.exists(os.path.join(root, ".git")):
        entries = []
        for record in _git(root, "ls-files", "-s", "-z").split(b"\0"):
            if not record:
                continue
            meta, path = record.split(b"\t", 1)
            mode, oid, _stage = meta.split(b" ")
            name = path.decode("utf-8", "surrogateescape")
            if name.endswith(EXTENSIONS) and mode != b"160000":
                entries.append((name, oid))
        if not entries:
            return
        out = _git(root, "cat-file", "--batch", data=b"".join(oid + b"\n" for _, oid in entries))
        pos = 0
        for name, _oid in entries:
            header_end = out.index(b"\n", pos)
            size = int(out[pos:header_end].split(b" ")[2])
            yield name, out[header_end + 1:header_end + 1 + size]
            pos = header_end + 1 + size + 1
        return
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d != ".git")
        for filename in sorted(filenames):
            if filename.endswith(EXTENSIONS):
                full = os.path.join(dirpath, filename)
                with open(full, "rb") as f:
                    yield os.path.relpath(full, root).replace(os.sep, "/"), f.read()


def _first_line_with_cr(data: bytes) -> int:
    return data[:data.index(b"\r")].count(b"\n") + 1


def check(root: str) -> tuple[list[str], list[str], int]:
    """(::error:: lines, ::warning:: lines, number of files read)."""
    errors: list[str] = []
    warnings: list[str] = []
    allow = allowed()
    read = 0
    for path, data in checked_files(root):
        read += 1
        crs = data.count(b"\r")
        if not crs:
            if path in allow:
                warnings.append(f"::warning file={path}::{path} is LF now; delete its entry from the allow-list in "
                                "scripts/check_no_new_crlf.py (it only shrinks).")
            continue
        if path in allow:
            continue
        crlf = data.count(b"\r\n")
        lines = data.count(b"\n") + (0 if data.endswith(b"\n") else 1)
        parts = []
        if crlf:
            parts.append(f"{crlf} of {lines} lines end in CRLF")
        if crs > crlf:
            parts.append(f"{crs - crlf} lone carriage return(s)")
        line = _first_line_with_cr(data)
        errors.append(f"::error file={path},line={line}::{path}: {'; '.join(parts)} (first at line {line}). "
                      "Swift and Kotlin files are LF (MR-2812): convert it (for example `sed -i 's/\\r$//' FILE`, "
                      "or set core.autocrlf=input) and commit again. See scripts/check_no_new_crlf.py.")
    return errors, warnings, read


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=".", help="the repository to check (default: .)")
    args = parser.parse_args(argv)
    errors, warnings, read = check(args.root)
    for line in warnings + errors:
        print(line)
    if errors:
        return 1
    print(f"ok: none of {read} tracked Swift/Kotlin files has a carriage return outside the allow-list "
          f"({len(ALLOWED_UNTIL_PRS_LAND)} waiting on open pull requests).")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
