#!/usr/bin/env python3
"""Gradle dependency verification stays ON (MR-2434).

gradle/verification-metadata.xml (MR-1794) makes every Gradle build refuse an
artifact, POM or module file whose SHA-256 it does not list. One line turns
that off, and before this check none of the required checks would notice:

  * gradle/verification-metadata.xml deleted (nothing to verify against);
  * org.gradle.dependency.verification set (lenient or off) in any
    .properties file, -Dorg.gradle.dependency.verification on a command line
    or in GRADLE_OPTS;
  * --dependency-verification (or its short form -F) on a Gradle command;
  * disableDependencyVerification() on a configuration, or the start
    parameter's dependencyVerificationMode set by a build or init script;
  * --write-verification-metadata (or -M) outside the workflow that writes
    the file: a writing build records what it downloads instead of checking;
  * -F or -M held by a variable that a Gradle command expands (MR-2879).

Every tracked file is read except Markdown (prose; nothing runs it) and this
check's own two files. Whole-line comments are skipped ('#' in YAML, shell,
Python, TOML and extension-less files; '//' in Kotlin, Groovy and Java), so
the workflows can say which flags they avoid. A .properties file is read as
java.util.Properties reads it: continuation lines joined, escapes decoded.
Other Gradle properties, such as #646's systemProp.org.gradle.internal.
repository.* retry settings, are not touched.

Any other line is also read with its shell quoting removed, as Gradle gets
the words: -Dorg.gradle.dependency."verification"=off is the property and
-"F" the flag. A variable holds -F or -M if its value has either as a word,
or reads a variable that does. It counts on any Gradle command that expands
it: a shell variable or bash array in its own file (one exported or written
to $GITHUB_ENV everywhere), a YAML key under env: ($NAME, ${{ env.NAME }}),
under with: (${{ inputs.NAME }}) or under matrix: (${{ matrix.NAME }}).

Not seen (a reviewer still reads these): a flag put together while the job
runs (from pieces, a file, a command's output, eval, read or mapfile); one
held by a repository or organisation variable, a workflow_dispatch input's
default, a step output or a YAML list written one item per line; one passed
through a shell function, an alias, "$@" or set --, or to Gradle started
through a variable; a Gradle command built by a program (a Python or Kotlin
argument list); and escapes other than shell quoting (YAML's or Kotlin's
"\\u0061").

ONE exception, matched to the exact line: baseline-profile.yml records the
monthly profile with --dependency-verification lenient, because it runs a
Gradle Managed Device that the writer workflow cannot run (see that file and
BUILD-INSTRUCTIONS.md). Its cache is read-only and nothing it builds ships.

Android CI's Lint Check (a required check) runs this file as the pull
request's BASE commit has it, as well as the pull request's own copy (MR-2437's
reasoning): a pull request cannot loosen the check it is judged by, and one
that tightens it is held to the tighter rule at once. A change to the allowed
line therefore lands in a pull request of its own first.

Only files that git tracks are read, and from a folder inside a checkout the
whole checkout. Anywhere else the check stops with exit code 2 and opens no file.

Usage: check_dependency_verification_on.py [--root DIR]   (DIR: the repository; default .)
Exit code: 0 verification stays on, 1 a finding, 2 DIR is not in a git checkout
Self-test: python3 scripts/tests/check_dependency_verification_on_test.py
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys

METADATA = "gradle/verification-metadata.xml"
WRITER = ".github/workflows/gradle-verification-metadata.yml"
OWN_FILES = {
    "scripts/check_dependency_verification_on.py",
    "scripts/tests/check_dependency_verification_on_test.py",
}

# (path, the line with surrounding whitespace removed): the only places
# --dependency-verification may appear, each at most once.
ALLOWED_MODE_LINES = {
    (".github/workflows/baseline-profile.yml",
     "./gradlew :app:generateReleaseBaselineProfile --no-daemon --dependency-verification lenient \\"),
}

PROPERTY = re.compile(r"org\.gradle\.dependency\.verification(?![\w.])")
MODE_FLAG = re.compile(r"--dependency-verification\b")
WRITE_FLAG = re.compile(r"--write-verification-metadata\b")
API = re.compile(r"disableDependencyVerification|[Dd]ependencyVerificationMode")
# .github/scripts/gradlew-offline-first.sh and gradlew-retry-transient.sh
# (MR-2856) pass their arguments to ./gradlew unchanged, so a flag given to
# either is a flag given to Gradle.
GRADLE_COMMAND = re.compile(
    r"(?:^|[\s(\"'])(?:\S*/)?(?:gradlew?(?:\.bat)?|gradlew-offline-first\.sh|gradlew-retry-transient\.sh)[\"']?(?=\s|$)")
SHORT_FLAG = re.compile(r"(?<![^\s\"'])-[FM]")
SEGMENT_SPLIT = re.compile(r"\|\||&&|[|;&]")

# MR-2879. The shell removes quotes and backslashes before Gradle sees a word,
# so -Dorg.gradle.dependency."verification"=off is the property: every check
# also reads the line with them removed (not in .properties files, where a
# quote is part of the key).
SHELL_QUOTING = re.compile(r"[\"'\\]")
# -F or -M can also reach Gradle in a variable. Where one is set, and who sees
# it: a shell assignment (NAME=, NAME+=, NAME[i]=; after local or declare too)
# is seen in its own file, an exported one or one written to $GITHUB_ENV
# everywhere; a YAML key under env: everywhere, under with: as inputs.NAME,
# under matrix: (or its include:) as matrix.NAME in its own file.
ASSIGNMENT = re.compile(r"(?:^|(?<=[\s;&|(\"']))([A-Za-z_]\w*)(?:\[[^\]]*\])?\+?=")
EXPORTED = re.compile(r"(?:^|[\s;&|(])(?:export|(?:declare|typeset)\s+-\w*x\w*)\s")
YAML_KEY = re.compile(r"(?:^\s*(?:-\s+)?|[{,]\s*)([A-Za-z_][\w-]*)[ \t]*:(?=\s|$)")
FLOW_VALUE = re.compile(r"(?:\"[^\"]*\"|'[^']*'|[^,}])*")
YAML_SCOPES = {"env": "env", "with": "inputs", "matrix": "matrix", "include": "matrix"}
# -F or -M as a word of a value (read with quotes and $(...) removed: what a
# command substitution prints is not its text), or of an array.
VALUE_SHORT_FLAG = re.compile(r"(?<![^\s(\[,])-[FM]")
# Where one is read: $NAME, ${NAME}, ${NAME[@]}; ${{ env.NAME }},
# ${{ inputs.NAME }}, ${{ matrix.NAME }}.
SHELL_EXPANSION = re.compile(r"\$\{?([A-Za-z_]\w*)")
EXPRESSION = re.compile(r"\$\{\{.*?\}\}")
EXPRESSION_NAME = re.compile(r"(?<![\w.])(env|inputs|matrix)\.([A-Za-z_][\w-]*)")
# ${NAME:-WORD} (or -, =, :=, :+, ?) can yield WORD: it is read as a word of
# its own.
EXPANSION_DEFAULT = re.compile(r"(\$\{[A-Za-z_]\w*(?:\[[^\]]*\])?:?[-=+?])")

HASH_COMMENTS = {".yml", ".yaml", ".sh", ".bash", ".py", ".toml", ".cfg", ".ini", ".conf", ""}
SLASH_COMMENTS = {".kts", ".gradle", ".kt", ".java", ".groovy"}


def _git(root: str, *args: str) -> bytes:
    return subprocess.run(["git", "-C", root, *args], check=True, capture_output=True).stdout


def checkout_of(folder: str) -> str | None:
    """The top folder of the git checkout that holds `folder`; None if there is none (or no git to ask)."""
    try:
        top = _git(folder, "rev-parse", "--show-toplevel")
    except (OSError, subprocess.CalledProcessError):
        return None
    return os.fsdecode(top).rstrip("\r\n") or None


def tracked_files(root: str) -> list[str]:
    """Repository-relative paths of the checkout at `root`, from git's index."""
    return [p for p in _git(root, "ls-files", "-z").decode("utf-8", "surrogateescape").split("\0") if p]


def _properties_unescape(text: str) -> str:
    out, i = [], 0
    while i < len(text):
        c = text[i]
        if c == "\\" and i + 1 < len(text):
            nxt = text[i + 1]
            if nxt == "u" and re.fullmatch(r"[0-9a-fA-F]{4}", text[i + 2:i + 6]):
                out.append(chr(int(text[i + 2:i + 6], 16)))
                i += 6
                continue
            out.append({"t": "\t", "n": "\n", "r": "\r", "f": "\f"}.get(nxt, nxt))
            i += 2
            continue
        out.append(c)
        i += 1
    return "".join(out)


def properties_entries(text: str) -> list[tuple[int, str]]:
    """(first line number, decoded 'key=value' text) per entry, as
    java.util.Properties.load reads them."""
    lines = re.split(r"\r\n|\r|\n", text)
    entries, i = [], 0
    while i < len(lines):
        number, line = i + 1, lines[i].lstrip(" \t\f")
        i += 1
        if not line or line[0] in "#!":
            continue
        # An odd number of trailing backslashes continues the entry; the next
        # line's leading whitespace is dropped, and it is never a comment.
        while (len(line) - len(line.rstrip("\\"))) % 2 == 1:
            line = line[:-1]
            if i >= len(lines):
                break
            line += lines[i].lstrip(" \t\f")
            i += 1
        entries.append((number, _properties_unescape(line)))
    return entries


def _code_lines(path: str, text: str) -> list[tuple[int, str]]:
    """(line number, line) for every line that is not a whole-line comment."""
    if path.endswith(".properties"):
        return properties_entries(text)
    suffix = os.path.splitext(os.path.basename(path))[1].lower()
    marker = "#" if suffix in HASH_COMMENTS else "//" if suffix in SLASH_COMMENTS else None
    return [(n, line) for n, line in enumerate(text.splitlines(), 1)
            if marker is None or not line.lstrip().startswith(marker)]


def _logical_commands(lines: list[tuple[int, str]]) -> list[tuple[int, str]]:
    """Backslash-continued shell lines joined into one command line."""
    joined: list[tuple[int, str]] = []
    pending: tuple[int, str] | None = None
    for number, line in lines:
        if pending is not None:
            number, line = pending[0], pending[1] + " " + line.strip()
        stripped = line.rstrip()
        if stripped.endswith("\\"):
            pending = (number, stripped[:-1])
        else:
            pending = None
            joined.append((number, line))
    if pending is not None:
        joined.append(pending)
    return joined


def _unquoted(text: str) -> str:
    return SHELL_QUOTING.sub("", text)


def _defaults_apart(text: str) -> str:
    return EXPANSION_DEFAULT.sub(lambda m: m.group(1) + " ", text)


def _shell_word(text: str) -> tuple[str, bool]:
    """The shell word text starts with (quotes kept; a (...) array literal or
    $(...) taken whole), and whether it ends within text."""
    depth, quote, i = 0, "", 0
    while i < len(text):
        c = text[i]
        if quote:
            if c == quote:
                quote = ""
            elif c == "\\" and quote == '"':
                i += 1
        elif c in "\"'":
            quote = c
        elif c == "\\":
            i += 1
        elif c == "(":
            depth += 1
        elif c == ")" and depth:
            depth -= 1
        elif not depth and (c.isspace() or c in ";&|<>)"):
            return text[:i], True
        i += 1
    return text, not depth and not quote


def _without_substitutions(text: str) -> str:
    """text without its $(...) and `...` parts."""
    out, depth, backtick, i = [], 0, False, 0
    while i < len(text):
        c = text[i]
        if c == "`" and not depth:
            backtick = not backtick
        elif depth and c in "()":
            depth += 1 if c == "(" else -1
        elif text.startswith("$(", i) and not backtick:
            depth, i = depth + 1, i + 1
        elif not depth and not backtick:
            out.append(c)
        i += 1
    return "".join(out)


# A variable: (scope, name). Scopes: ("env",) and ("inputs",) are seen
# everywhere; ("local", path) and ("matrix", path) in one file.
Variable = tuple[tuple[str, ...], str]


def _shell_values(path: str, lines: list[tuple[int, str]]) -> list[tuple[int, Variable, str]]:
    """(line number, variable, value) per shell assignment. An array literal or
    a quoted value may run on over the following lines."""
    commands = _logical_commands(lines)
    found = []
    for k, (number, command) in enumerate(commands):
        for m in ASSIGNMENT.finditer(command):
            exported = EXPORTED.search(command[:m.start()]) or "GITHUB_ENV" in command
            variable = (("env",) if exported else ("local", path), m.group(1))
            rest = command[m.end():]
            before = command[m.start() - 1] if m.start() else ""
            if before and before in "\"'":
                # echo "NAME=value" >> "$GITHUB_ENV": the value ends with the quote.
                end = rest.find(before)
                found.append((number, variable, rest if end < 0 else rest[:end]))
                continue
            value, ended = _shell_word(rest)
            following = k + 1
            while not ended and following < min(len(commands), k + 200):
                rest += "\n" + commands[following][1]
                following += 1
                value, ended = _shell_word(rest)
            found.append((number, variable, value))
    return found


def _yaml_values(path: str, text: str) -> list[tuple[int, Variable, str]]:
    """(line number, variable, value) per YAML key under env:, with:, matrix:
    or include: (block or flow style). A value is the rest of the key's line
    with any more-indented lines that continue it, or a | or > block."""
    lines = text.splitlines()
    found = []
    parents: list[tuple[int, str]] = []  # (column, key) of the open block mappings
    i = 0
    while i < len(lines):
        line, number, i = lines[i], i + 1, i + 1
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        block_key = None
        for m in YAML_KEY.finditer(line):
            column, key = m.start(1), m.group(1)
            if line[m.start()] in "{,":
                parent = block_key or (parents[-1][1] if parents else None)
                value = FLOW_VALUE.match(line, m.end()).group(0)
            else:
                block_key = key
                while parents and parents[-1][0] >= column:
                    parents.pop()
                parent = parents[-1][1] if parents else None
                rest = line[m.end():].strip()
                if rest[:1] not in ("\"", "'"):
                    rest = re.sub(r"(?:^|\s)#.*", "", rest)
                if not rest:
                    parents.append((column, key))
                    continue
                body = []
                while i < len(lines) and (not lines[i].strip()
                                          or len(lines[i]) - len(lines[i].lstrip()) > column):
                    body.append(lines[i].strip())
                    i += 1
                value = " ".join(body if rest[0] in "|>" else [rest] + body)
            scope = YAML_SCOPES.get(parent or "")
            if scope:
                found.append((number, ((scope, path) if scope == "matrix" else (scope,), key), value))
    return found


def _references(path: str, text: str) -> set[Variable]:
    """The variables text reads: $NAME (its file's own, or the environment's),
    ${{ env.NAME }}, ${{ inputs.NAME }}, ${{ matrix.NAME }}."""
    found: set[Variable] = set()
    for name in SHELL_EXPANSION.findall(text):
        found |= {(("local", path), name), (("env",), name)}
    for expression in EXPRESSION.findall(text):
        for context, name in EXPRESSION_NAME.findall(expression):
            found.add(((context, path) if context == "matrix" else (context,), name))
    return found


def _flag_variables(values: list[tuple[str, int, Variable, str]]) -> dict[Variable, tuple[str, int]]:
    """{variable: (path, line number)} for each variable that holds -F or -M,
    itself or by reading another such variable."""
    read = [(path, number, variable,
             bool(VALUE_SHORT_FLAG.search(_unquoted(_defaults_apart(_without_substitutions(value))))),
             _references(path, value))
            for path, number, variable, value in values]
    flagged: dict[Variable, tuple[str, int]] = {}
    changed = True
    while changed:
        changed = False
        for path, number, variable, holds_flag, reads in read:
            if variable not in flagged and (holds_flag or reads & flagged.keys()):
                flagged[variable] = (path, number)
                changed = True
    return flagged


def check(root: str) -> tuple[list[str], int]:
    """(::error:: lines, number of files read)."""
    errors: list[str] = []

    def error(path: str, number: int, message: str) -> None:
        errors.append(f"::error file={path},line={number}::{path}:{number} {message}. Dependency verification "
                      "(MR-1794) stays on in every build; see scripts/check_dependency_verification_on.py.")

    if not os.path.isfile(os.path.join(root, METADATA)):
        errors.append(f"::error file={METADATA}::{METADATA} is missing. Without it Gradle verifies nothing; "
                      "restore it (gradle-verification-metadata.yml writes it).")

    files: list[tuple[str, list[tuple[int, str]]]] = []
    values: list[tuple[str, int, Variable, str]] = []
    for path in tracked_files(root):
        if path in OWN_FILES or path.lower().endswith(".md"):
            continue
        full = os.path.join(root, path)
        if not os.path.isfile(full):
            continue
        with open(full, "rb") as f:
            data = f.read()
        if b"\0" in data[:8192]:
            continue
        text = data.decode("latin-1" if path.endswith(".properties") else "utf-8", "replace")
        lines = _code_lines(path, text)
        files.append((path, lines))
        if not path.endswith(".properties"):
            values += [(path, *found) for found in _shell_values(path, lines)]
        if path.endswith((".yml", ".yaml")):
            values += [(path, *found) for found in _yaml_values(path, text)]
    flagged = _flag_variables(values)

    allowed_seen: set[tuple[str, str]] = set()
    for path, lines in files:
        properties = path.endswith(".properties")
        for number, line in lines:
            forms = (line,) if properties else (line, _unquoted(line))
            if any(PROPERTY.search(form) for form in forms):
                error(path, number, "sets org.gradle.dependency.verification")
            if any(API.search(form) for form in forms):
                error(path, number, "turns dependency verification off from a script "
                      "(disableDependencyVerification / dependencyVerificationMode)")
            if any(WRITE_FLAG.search(form) for form in forms) and path != WRITER:
                error(path, number, f"passes --write-verification-metadata outside {WRITER}: a writing build "
                      "records what it downloads instead of checking it")
            if any(MODE_FLAG.search(form) for form in forms):
                entry = (path, line.strip())
                if entry in ALLOWED_MODE_LINES and entry not in allowed_seen:
                    allowed_seen.add(entry)
                else:
                    error(path, number, "passes --dependency-verification (only baseline-profile.yml's "
                          "recording line may, and only once)")
        for number, command in _logical_commands(lines):
            # A ${{ }} expression may hold || (a default): keep it in one segment.
            command = EXPRESSION.sub(lambda m: re.sub(r"[|&;]", " ", m.group(0)), command)
            for segment in SEGMENT_SPLIT.split(command):
                if not properties:
                    segment = _defaults_apart(segment)
                forms = (segment,) if properties else (segment, _unquoted(segment))
                if not any(GRADLE_COMMAND.search(form) for form in forms):
                    continue
                if any(SHORT_FLAG.search(form) for form in forms):
                    error(path, number, "passes -F (--dependency-verification) or -M "
                          "(--write-verification-metadata) to Gradle")
                reported: set[str] = set()
                for variable in sorted(_references(path, segment) & flagged.keys(), key=lambda v: (v[1], v[0])):
                    name = variable[1]
                    if name not in reported:
                        reported.add(name)
                        where = "%s:%d" % flagged[variable]
                        error(path, number, f"expands ${name} on a Gradle command, and {name} holds -F "
                              f"(--dependency-verification) or -M (--write-verification-metadata), set at {where}")
    return errors, len(files)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=".", help="the repository to check (default: .)")
    args = parser.parse_args(argv)
    root = checkout_of(args.root)
    if root is None:
        print(f"check_dependency_verification_on.py: '{args.root}' is not in a git checkout, so no file was read.",
              file=sys.stderr)
        return 2
    errors, read = check(root)
    for line in errors:
        print(line)
    if errors:
        return 1
    print(f"ok: {METADATA} is present and none of {read} tracked files turns dependency verification off "
          "(baseline-profile.yml's recording line excepted).")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
