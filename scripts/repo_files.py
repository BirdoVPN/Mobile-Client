#!/usr/bin/env python3
"""The files of this repository: the ones git tracks, and new ones that it does not ignore.

The checks that read the whole repository take their list from here, so that
they agree on what it is. A new file counts before it is staged, because that
is exactly when a wrong line is easiest to land. A file that git ignores, such
as build output, never reaches a pull request, so it is not read.

ROOT decides, not the folder around it. If ROOT has a .git, the list comes from
git, and a list that git cannot give is an error, never an empty answer. If it
has none, it is an unpacked source archive, which holds tracked files only, and
every file below it counts.

Usage: repo_files.py ROOT [--skip NAME]...
       Prints the paths from ROOT, each followed by a NUL byte.
       --skip: leave out everything below a folder with this name.
Exit:  0 listed, 2 not listed (the reason is on stderr).
Self-test: python3 scripts/tests/repo_files_test.py
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys

# A git hook sets these for the repository it runs in; ROOT is asked about itself.
_GIT_VARIABLES = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_PREFIX")


class NotListed(Exception):
    """The files of a checkout could not be listed."""


def _from_git(root: str) -> list[str]:
    env = {k: v for k, v in os.environ.items() if k not in _GIT_VARIABLES}
    env["GIT_CEILING_DIRECTORIES"] = os.path.dirname(os.path.realpath(root))  # never a repository around ROOT
    # git refuses a folder of another owner, such as one that is mounted into a container. The caller runs code from
    # this repository anyway, so the owner does not matter here.
    command = ["git", "-c", "safe.directory=*", "-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard"]
    try:
        done = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, env=env)
    except OSError as error:
        raise NotListed(f"git did not start: {error.strerror}") from None
    if done.returncode != 0:
        raise NotListed(f"git ls-files failed with exit code {done.returncode}")
    names = {os.fsdecode(name) for name in done.stdout.split(b"\0") if name}
    if not names:
        raise NotListed("git lists no file")
    return sorted(names)


def _from_folder(root: str, skip: frozenset[str]) -> list[str]:
    names = []
    for folder, folders, files in os.walk(root):
        folders[:] = [name for name in folders if name not in skip]
        names += (os.path.relpath(os.path.join(folder, name), root).replace(os.sep, "/") for name in files)
    return sorted(names)


def repo_files(root: str, skip=()) -> list[str]:
    """Paths from `root`, with "/" on every system, without what lies below a folder named in `skip`."""
    skip = frozenset(skip) | {".git"}
    if not os.path.isdir(root):
        raise NotListed("the root is no folder")
    names = _from_git(root) if os.path.lexists(os.path.join(root, ".git")) else _from_folder(root, skip)
    # A tracked file may be deleted in the working tree, and a link may point outside the repository.
    return [name for name in names
            if skip.isdisjoint(name.split("/")[:-1])
            and os.path.isfile(os.path.join(root, name)) and not os.path.islink(os.path.join(root, name))]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="List the files of a repository, NUL-separated.")
    parser.add_argument("root")
    parser.add_argument("--skip", action="append", default=[], metavar="NAME")
    args = parser.parse_args(argv)
    try:
        names = repo_files(args.root, args.skip)
    except NotListed as error:
        print(f"repo_files: the files of the repository could not be listed: {error}", file=sys.stderr)
        return 2
    sys.stdout.buffer.write(b"".join(os.fsencode(name) + b"\0" for name in names))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
