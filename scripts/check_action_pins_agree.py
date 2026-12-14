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

HOW A STEP IS READ (MR-2882, MR-2921). A `uses` key is found in block style
(`uses:`, `- uses:`) and in flow style (`- {name: Go, uses: ...}`), with or
without quotes around the key ("uses":, 'uses':) or the reference, and with
a space before the colon (`uses :`). A quote opens a string only where YAML
starts a quoted value, so the apostrophe in `{name: Bob's Go, uses: ...}` is
a character; a backslash escape stays inside a "..." string, and '' inside a
'...' one. The version comment is the line's YAML comment: the first `#`
outside strings, after whitespace. A `uses` inside a string or a comment is
not a step.

WHAT FAILS BY DESIGN. The guard reads one line at a time, and reads the
reference only when it is written on the uses: line, plain or quoted. A
reference written as a block scalar (`uses: |`), behind an anchor or a tag
(`uses: &go ...`, `uses: !!str ...`), as an alias (`uses: *go`), or on a later
line (`uses:` alone, or with only a comment) is not read, and FAILS rather
than pass unseen. Not read reliably: a flow mapping or a quoted value that
runs over several lines (each later line is read as if it began a line of
its own), and a key spelled with YAML escapes.

--list prints each SHA-pinned reference that carries a comment as
`<owner>/<repo> <sha> <comment>`, one per line, sorted and unique, and
exits 0 whatever else is wrong: scripts/check-action-pins.sh resolves those
against the upstream tags, so both checks read the same steps.

A bump that misses a file fails here with every pin and where it is, so a
batch has to fold the composite-action pull request too.

Usage:     python3 -I scripts/check_action_pins_agree.py --root . [--list]
Self-test: python3 scripts/tests/check_action_pins_agree_test.py
"""
from __future__ import annotations

import argparse
import glob
import os
import re
import sys
from collections import defaultdict

USES = re.compile(r"""(?:^\s*(?:-\s+)?|(?<=[{,])\s*)(?P<kq>['"]?)uses(?P=kq)\s*:\s*"""
                  r"""(?P<q>['"]?)(?P<ref>[^\s'"#,{}\[\]]*)(?P=q)""")
COMMENT = re.compile(r"#\s*(?P<comment>\S+)")
SHA = re.compile(r"^[0-9a-f]{40}$")
FLOW = ",[]{}"          # YAML flow indicators
NOT_READ = "|>&*!"      # a block scalar, an anchor, an alias or a tag


def files_to_scan(root: str) -> list[str]:
    found = []
    for pattern in (".github/workflows/*.yml", ".github/workflows/*.yaml",
                    ".github/actions/**/action.yml", ".github/actions/**/action.yaml"):
        found += glob.glob(os.path.join(root, pattern), recursive=True)
    return sorted(set(found))


def _string_end(line: str, start: int) -> int:
    """Just past the quoted string that opens at line[start], or -1 when it
    does not close on this line. In a double-quoted string a backslash escapes
    the next character; in a single-quoted one a doubled quote is a quote."""
    quote, i = line[start], start + 1
    while i < len(line):
        if quote == '"' and line[i] == "\\":
            i += 2
        elif line[i] != quote:
            i += 1
        elif quote == "'" and line[i + 1:i + 2] == "'":
            i += 2
        else:
            return i + 1
    return -1


def _quoted_spans_and_comment(line: str) -> tuple[list[tuple[int, int]], int]:
    """The [start, end) spans of the line's quoted strings, and where its YAML
    comment starts (len(line) when it has none).

    A quote opens a string where YAML starts a quoted value: where a node
    begins, that is at the start of the line, after "- ", "? " or "key: ",
    after "{", "[" or "," in a flow collection, and after an anchor or a tag.
    In a flow collection, a quote inside a plain value is a character (MR-2921:
    read as a quote, the apostrophe in `{name: Bob's Go, uses: ...}` ran to
    the next ' and hid the step). Outside one, nothing after a plain value has
    begun can be a step, so a quote there still opens a string unless it
    follows a letter or digit: a line of a run: block, which this line reader
    cannot tell from YAML, keeps the text of its "..." out of the steps.
    A string that does not close on its line adds no span, and the rest of
    the line has no comment.
    """
    spans: list[tuple[int, int]] = []
    depth = 0      # flow collections opened on this line and not yet closed
    node = True    # the next non-blank character begins a node
    plain = False  # inside a plain (unquoted) value
    i, n = 0, len(line)
    while i < n:
        c, after = line[i], line[i + 1:i + 2]
        if c in " \t":
            i += 1
        elif c == "#" and (i == 0 or line[i - 1] in " \t"):
            return spans, i
        elif c in "\"'" and (node or (not depth and not line[i - 1].isalnum())):
            end = _string_end(line, i)
            if end < 0:
                return spans, n
            spans.append((i, end))
            i, node, plain = end, False, False
        else:
            i += 1
            if node and c in "-?" and after in ("", " ", "\t"):
                pass  # a sequence entry or an explicit key: a node follows
            elif node and c in "&!":
                while i < n and line[i] not in " \t" and not (depth and line[i] in FLOW):
                    i += 1  # an anchor or a tag: the node follows it
            elif c in "{[" and (node or depth):
                depth, node, plain = depth + 1, True, False
            elif depth and c in "]}":
                depth, node, plain = depth - 1, False, False
            elif depth and c == ",":
                node, plain = True, False
            elif c == ":" and (after in ("", " ", "\t") or (depth and (after in FLOW or not plain))):
                node, plain = True, False  # a value follows
            elif node:
                node, plain = False, True  # a plain value begins
    return spans, n


def uses_in(line: str) -> list[tuple[str, str]]:
    """(reference, version comment) for each `uses` key on the line."""
    spans, comment_at = _quoted_spans_and_comment(line)
    code = line[:comment_at]
    m = COMMENT.match(line, comment_at)
    comment = m.group("comment") if m else ""
    found = []
    for m in USES.finditer(code):
        key = m.start("kq")
        if any(a <= key - 1 < b for a, b in spans if a != key):
            continue  # inside a quoted string
        found.append((m.group("ref"), comment))
    return found


def references_in(root: str):
    """(path:line, reference, version comment) for every action reference,
    local actions and docker:// excepted."""
    for path in files_to_scan(root):
        rel = os.path.relpath(path, root).replace(os.sep, "/")
        with open(path, encoding="utf-8") as fh:
            for number, line in enumerate(fh, start=1):
                for ref, comment in uses_in(line.rstrip("\r\n")):
                    if not (ref.startswith("./") or ref.startswith("docker://")):
                        yield f"{rel}:{number}", ref, comment


def scan(root: str):
    """Returns (problems, pins, references): pins[repo][sha] -> [(comment, where)]."""
    problems: list[str] = []
    pins: dict[str, dict[str, list[tuple[str, str]]]] = defaultdict(lambda: defaultdict(list))
    references = 0
    for where, ref, comment in references_in(root):
        references += 1
        if not ref or ref[0] in NOT_READ:
            shown = repr(ref) if ref else "nothing readable"
            problems.append(f"{where}: uses: is followed by {shown}, not owner/repo@<sha>; this guard reads a "
                            "reference only on the uses: line, plain or quoted, never a block scalar, anchor, "
                            "alias or tag, or a reference on the next line")
            continue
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
    parser.add_argument("--list", action="store_true",
                        help="print '<owner>/<repo> <sha> <comment>' per commented SHA pin (for check-action-pins.sh)")
    args = parser.parse_args(argv)
    if args.list:
        listed = set()
        for _, ref, comment in references_in(args.root):
            action, _, at = ref.rpartition("@")
            parts = action.split("/")
            if comment and SHA.match(at) and len(parts) >= 2 and all(parts[:2]):
                listed.add(f"{parts[0]}/{parts[1]} {at} {comment}")
        for entry in sorted(listed):
            print(entry)
        return 0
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
