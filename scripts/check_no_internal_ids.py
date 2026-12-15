#!/usr/bin/env python3
"""No internal handles in tracked files (MR-2959).

This repository is public. Some review notes in comments said where they came
from with an internal handle: `vpn-` followed by two lowercase hex digits.
Such a handle means nothing to a reader here, so the notes cite the pull
request, the row or the review round instead. This check fails if any
tracked text file contains one (HANDLE below, at word boundaries on both
sides).

Git's index is read, not the working tree, so a local checkout gives the same
answer as CI, and only tracked files are read. From a folder inside a checkout
the whole checkout is read. Anywhere else the check stops with exit code 2 and
opens no file. A file with a NUL byte in its first 8000 bytes is binary, as git
counts it, and is skipped.

The pattern is deliberately broad. If a real name ever matches it (a host or
a file named after a country code, say), add that exact string to an
allow-list here rather than narrowing the pattern.

A failure names the file and the line, never the text, so the CI log does not
repeat the handle.

Usage: check_no_internal_ids.py [--root DIR]   (DIR: the repository; default .)
Exit code: 0 no handle, 1 a handle was found, 2 DIR is not in a git checkout
Self-test: python3 scripts/tests/check_no_internal_ids_test.py
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys

HANDLE = re.compile(rb"\bvpn-[0-9a-f]{2}\b")
BINARY_PROBE = 8000


def _git(root: str, *args: str, data: bytes | None = None) -> bytes:
    return subprocess.run(["git", "-C", root, *args], input=data, check=True, capture_output=True).stdout


def checkout_of(folder: str) -> str | None:
    """The top folder of the git checkout that holds `folder`; None if there is none (or no git to ask)."""
    try:
        top = _git(folder, "rev-parse", "--show-toplevel")
    except (OSError, subprocess.CalledProcessError):
        return None
    return os.fsdecode(top).rstrip("\r\n") or None


def tracked_files(root: str):
    """(repository-relative path, bytes) for every tracked file of the checkout at `root`, from git's index."""
    entries = []
    for record in _git(root, "ls-files", "-s", "-z").split(b"\0"):
        if not record:
            continue
        meta, path = record.split(b"\t", 1)
        mode, oid, _stage = meta.split(b" ")
        if mode != b"160000":
            entries.append((path.decode("utf-8", "surrogateescape"), oid))
    if not entries:
        return
    out = _git(root, "cat-file", "--batch", data=b"".join(oid + b"\n" for _, oid in entries))
    pos = 0
    for name, _oid in entries:
        header_end = out.index(b"\n", pos)
        size = int(out[pos:header_end].split(b" ")[2])
        yield name, out[header_end + 1:header_end + 1 + size]
        pos = header_end + 1 + size + 1


def check(root: str) -> tuple[list[str], int, int]:
    """(::error:: lines, text files read, binary files skipped)."""
    errors: list[str] = []
    read = skipped = 0
    for path, data in tracked_files(root):
        if b"\0" in data[:BINARY_PROBE]:
            skipped += 1
            continue
        read += 1
        for match in HANDLE.finditer(data):
            line = data.count(b"\n", 0, match.start()) + 1
            errors.append(f"::error file={path},line={line}::{path}:{line}: an internal handle (vpn- and two hex "
                          "digits). This repository is public: cite the pull request, the row or the review round "
                          "instead. See scripts/check_no_internal_ids.py.")
    return errors, read, skipped


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=".", help="the repository to check (default: .)")
    args = parser.parse_args(argv)
    root = checkout_of(args.root)
    if root is None:
        print(f"check_no_internal_ids.py: '{args.root}' is not in a git checkout, so no file was read.", file=sys.stderr)
        return 2
    errors, read, skipped = check(root)
    for line in errors:
        print(line)
    if errors:
        print(f"{len(errors)} internal handle(s) in {read} tracked text files.")
        return 1
    print(f"ok: no internal handle in {read} tracked text files ({skipped} binary files skipped).")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
