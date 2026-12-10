#!/usr/bin/env python3
"""Every GitHub Action this repo runs has ONE pin, in the workflows and in the
composite actions alike (MR-2857).

WHY. The composite actions under .github/actions/ pin their own actions:
android-native-libs runs actions/setup-go. Dependabot covers them (its
github-actions entry lists "/.github/actions/*"), but it raises their bumps as
separate pull requests, one per directory: the actions group for "/" came as
#690 on 2026-12-03, and the same setup-go bump for
/.github/actions/android-native-libs only as #714 on 2026-12-06. The batch that
folded #690 (#704) moved every workflow to setup-go v7.1.0 and left the
composite action on v7.0.0, so the Android native libraries were built with a
different setup-go than everything else, and nothing failed.

WHAT IT CHECKS, offline, in .github/workflows/*.yml|yaml and
.github/actions/**/action.yml|yaml:
  1. every `uses:` of an action from another repository is pinned to a 40-hex
     commit SHA and carries a `# <version>` comment
     (scripts/check-action-pins.sh checks that the comment is TRUE, but it only
     reads lines that already have both);
  2. each action repository (owner/repo, so codeql-action/init and
     codeql-action/analyze count as one) is pinned to ONE SHA everywhere;
  3. one SHA has one version comment everywhere.
Local actions (./...) and docker:// references are not GitHub Action pins and
are skipped.

A bump that misses a file fails here with every pin and where it is, so a
batch has to fold the composite-action pull request too.

Usage:     python3 -I scripts/check_action_pins_agree.py --root .
Self-test: python3 scripts/tests/check_action_pins_agree_test.py
"""
from __future__ import annotations

import argparse
import glob
import os
import re
import sys
from collections import defaultdict

USES = re.compile(r"""^\s*(?:-\s+)?uses:\s*(?P<q>['"]?)(?P<ref>[^\s'"#]+)(?P=q)\s*(?:#\s*(?P<comment>\S+))?""")
SHA = re.compile(r"^[0-9a-f]{40}$")


def files_to_scan(root: str) -> list[str]:
    found = []
    for pattern in (".github/workflows/*.yml", ".github/workflows/*.yaml",
                    ".github/actions/**/action.yml", ".github/actions/**/action.yaml"):
        found += glob.glob(os.path.join(root, pattern), recursive=True)
    return sorted(set(found))


def scan(root: str):
    """Returns (problems, pins, references): pins[repo][sha] -> [(comment, where)]."""
    problems: list[str] = []
    pins: dict[str, dict[str, list[tuple[str, str]]]] = defaultdict(lambda: defaultdict(list))
    references = 0
    for path in files_to_scan(root):
        rel = os.path.relpath(path, root).replace(os.sep, "/")
        with open(path, encoding="utf-8") as fh:
            for number, line in enumerate(fh, start=1):
                m = USES.match(line)
                if not m:
                    continue
                ref = m.group("ref")
                if ref.startswith("./") or ref.startswith("docker://"):
                    continue
                where = f"{rel}:{number}"
                references += 1
                if "@" not in ref:
                    problems.append(f"{where}: {ref} has no @<ref> at all")
                    continue
                action, at = ref.rsplit("@", 1)
                parts = action.split("/")
                if len(parts) < 2 or not all(parts[:2]):
                    problems.append(f"{where}: {ref} is not owner/repo[/path]@<sha>")
                    continue
                repo = "/".join(parts[:2])
                if not SHA.match(at):
                    problems.append(f"{where}: {action}@{at} is not pinned to a 40-hex commit SHA")
                    continue
                comment = m.group("comment") or ""
                if not comment:
                    problems.append(f"{where}: {action}@{at[:12]} has no '# <version>' comment")
                pins[repo][at].append((comment, where))
    for repo in sorted(pins):
        shas = pins[repo]
        if len(shas) > 1:
            lines = [f"{repo} is pinned to {len(shas)} different SHAs; every file must use the same one:"]
            for sha in sorted(shas, key=lambda s: sorted(w for _, w in shas[s])):
                for comment, where in shas[sha]:
                    lines.append(f"    {sha[:12]} # {comment or '(none)'}  {where}")
            problems.append("\n".join(lines))
        for sha, uses in sorted(shas.items()):
            comments = sorted({c for c, _ in uses if c})
            if len(comments) > 1:
                lines = [f"{repo}@{sha[:12]} carries {len(comments)} different version comments ({', '.join(comments)}):"]
                lines += [f"    # {c or '(none)'}  {w}" for c, w in uses]
                problems.append("\n".join(lines))
    return problems, pins, references


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=".", help="repository root")
    args = parser.parse_args(argv)
    problems, pins, references = scan(args.root)
    if references == 0:
        print("::error::check_action_pins_agree: found no action references at all; has the layout changed?")
        return 1
    if problems:
        for p in problems:
            print(p)
        print(f"::error::check_action_pins_agree: {len(problems)} problem(s) in {references} action reference(s); "
              "bump every workflow and composite action to the same pin")
        return 1
    print(f"ok: {references} action reference(s) to {len(pins)} action repositories, each SHA-pinned with a version "
          "comment, one pin per repository across .github/workflows and .github/actions")
    return 0


if __name__ == "__main__":
    sys.exit(main())
