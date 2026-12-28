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
  * -F or -M held by a variable that a Gradle command expands (MR-2879);
  * a command that deletes, moves or rewrites gradle/verification-metadata.xml
    outside the workflow that writes it (MR-2918): rm, mv, unlink, truncate,
    tee, find -delete, git rm/mv/checkout/restore, sed -i, perl -i or
    xmlstarlet -L, PowerShell's Remove-Item and its kind (with their aliases:
    ri, mi, rni, clc, sc, ac, ni); a >, >> or >| redirection onto it; an
    output option onto it (curl -o, wget -O, Invoke-WebRequest -OutFile); cp,
    install, ln, rsync, scp or Copy-Item onto it (its last word once options,
    redirections and a trailing comment are dropped, every word after the
    copy's own -- a name, or the directory after cp's, install's or ln's -t,
    or the word after -Destination; only the words after the copy command
    count, never a wrapper's before it) or into gradle/ under its name; or a
    pipeline that names it and then hands what it prints to xargs rm or the
    like, or to a PowerShell cmdlet such as Remove-Item. Named outright, in
    any case or quoting, or through a variable assigned a value that names
    it (NAME=..., an env: key).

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
under with: (${{ inputs.NAME }}) or under matrix: (${{ matrix.NAME }}), or
an input's default: (a composite action's, workflow_call's or
workflow_dispatch's; MR-2918).

A command is read as the shell gets it (MR-2918): lines continued with \\ (in
PowerShell with ` after a space, in cmd with ^ after one), or ending in |, |&,
|| or && (or followed by a line that starts with |, as PowerShell 7 allows; a
trailing # comment, a \\ or ` at its end included, and blank or comment
lines between do not end it), are one command, reported at its first line;
YAML's folded lines (a > block, or a plain or quoted value continued on
more-indented lines) are one line; and a ;, &, |, && or || ends a command
only outside quotes, never the & of a redirection (2>&1, &>) nor the | of
>|. A \\ escapes the next character, but not in PowerShell, where ` does, nor in
cmd: there "C:\\x\\" ends at its second quote. A .sh or .bash file is read as the
shell reads it, a .ps1 or .psm1 as PowerShell does, a .bat or .cmd as cmd does,
and every other file (YAML: a step's shell may be any) in all three ways
(MR-2979). The wrapper counts as Gradle however it is started: ./gradlew, gradle,
.\\gradlew.bat, .\\gradlew, or a path ending in either (/ or \\). Only after a
command that lists or searches (ls, dir, grep, Get-ChildItem, Get-Item,
Test-Path, Select-String) the bare word gradle is the directory: grep -F x
gradle passes no flag to Gradle (MR-2979).

Not seen (a reviewer still reads these): a flag put together while the job
runs (from pieces, a file, a command's output, eval, read or mapfile); one
held by a repository or organisation variable, a step output or a YAML list
written one item per line; one passed through a shell function, an alias,
"$@" or set --, or to Gradle started through a variable; a Gradle command
built by a program (a Python or Kotlin argument list); escapes other than
shell quoting (YAML's or Kotlin's "\\u0061"); and, for the metadata file,
any command or action not listed above that deletes or writes it (gzip,
sponge, awk -i inplace, ruby -pi, yq -i, [IO.File]::WriteAllText or Delete,
(Get-Item ...).Delete(), Start-BitsTransfer, a Python or Kotlin program, a
script fed to sed -f, git sparse-checkout leaving it out, a find-and-replace
action given it under with:), a command named by its path (/bin/rm,
/usr/bin/cp, xcopy.exe by its full path), a variable that gets its name some
other way (a for or while read loop, F=$(git ls-files ...)), a heredoc that
feeds its name to a pipe (cat <<EOF | xargs rm), a # inside an unquoted
${...} (${X:- #}), which is read as a comment, a path put together from
pieces or matched by a glob (gradle/*.xml), a copy or download into the
gradle directory not named as such (after cd gradle; curl -O, wget -P),
the gradle directory removed or replaced as a whole, and a command that
changes files without naming this one (patch, git apply, git reset, switch
or stash, an archive unpacked, actions/download-artifact with path:
gradle).

Only the file's name is matched, not its path, so a command that deletes or
writes a copy of it elsewhere ($RUNNER_TEMP/verification-metadata.xml), or
that has the name in a comment, a message or a step name on the same line,
is reported too. That errs on the safe side: give the copy another name.

ONE exception, matched to the exact line: baseline-profile.yml records the
monthly profile with --dependency-verification lenient, because it runs a
Gradle Managed Device that the writer workflow cannot run (see that file and
BUILD-INSTRUCTIONS.md). Its cache is read-only and nothing it builds ships.
And one for the metadata file, also once only: gradle-cache-write-test.sh
renames it inside the throwaway repository the self-test builds, never in
the checkout.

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
# (path, the line with surrounding whitespace removed): the only places outside
# the writer workflow that may delete, move or rewrite the metadata file, each
# at most once.
ALLOWED_METADATA_EDIT_LINES = {
    (".github/scripts/gradle-cache-write-test.sh",
     'git_ -C "$repo" mv gradle/verification-metadata.xml docs/verification-metadata.xml'),
}

PROPERTY = re.compile(r"org\.gradle\.dependency\.verification(?![\w.])")
MODE_FLAG = re.compile(r"--dependency-verification\b")
WRITE_FLAG = re.compile(r"--write-verification-metadata\b")
API = re.compile(r"disableDependencyVerification|[Dd]ependencyVerificationMode")
# .github/scripts/gradlew-offline-first.sh and gradlew-retry-transient.sh
# (MR-2856) pass their arguments to ./gradlew unchanged, so a flag given to
# either is a flag given to Gradle. PowerShell and cmd start the wrapper as
# .\gradlew.bat or .\gradlew (MR-2918).
GRADLE_COMMAND = re.compile(
    r"(?:^|[\s(`\"'])(?:\S*[/\\])?(?:gradlew?(?:\.bat)?|gradlew-offline-first\.sh|gradlew-retry-transient\.sh)[\"']?(?=\s|$)")
# MR-2979: a command that lists or searches starts no other program, so a bare
# gradle after it is the directory. Every other command may start one (sudo,
# env, bash -c, xargs, find -exec), and so may a (, `, {, ;, & or | still inside
# the segment: there a bare gradle counts as before.
LISTS_OR_SEARCHES = re.compile(
    r"^\s*(?:-\s+)?(?:[\w.-]+:\s+)?(?:(?:if|elif|while|until|then|else|do|!)\s+)*"
    r"(?:grep|egrep|fgrep|ls|dir|Get-ChildItem|gci|Get-Item|gi|Test-Path|Select-String|sls)\s[^(`{;&|]*$", re.IGNORECASE)
GRADLE_DIRECTORY = re.compile(r"(?<!\S)[\"']?(?:[^\s\"']*[/\\])?gradle[\"']?(?=\s|$)")
SHORT_FLAG = re.compile(r"(?<![^\s\"'])-[FM]")
# How a kind of shell reads a command (MR-2979): the character that escapes the
# next one (cmd: none that a quote depends on), and what continues a line, tested
# on the line without its trailing # comment. Only the shell's own mark counts:
# after a mark of another shell the next line is a command of its own.
SHELL = ("\\", re.compile(r"(?<!\\)(?:\\\\)*\\$"))
POWERSHELL = ("`", re.compile(r"(?<=\s)`$"))
CMD = ("", re.compile(r"(?<=\s)\^$"))
READINGS = {".sh": (SHELL,), ".bash": (SHELL,), ".ps1": (POWERSHELL,), ".psm1": (POWERSHELL,), ".bat": (CMD,), ".cmd": (CMD,)}
# MR-2918: a line ending in |, || or && goes on too, and a line starting with |
# goes on from the one before; a YAML block scalar's "key: |" or "- |" is not
# a pipe.
LEADING_PIPE = re.compile(r"^\s*\|(?!\|)")
YAML_BLOCK_START = re.compile(r"""^\s*(?:-\s+)?(?:[\w.-]+|"[^"]*"|'[^']*')[ \t]*:\s*\|$|^\s*-\s*\|$""")

# MR-2918: what deletes, moves or rewrites the metadata file. EDIT_COMMAND
# changes every file it names; COPY_COMMAND only its destination (_copy_targets);
# a redirection (or dd's of=) and an output option the file they point at. The
# name is matched in any case: a Windows runner finds the file so.
METADATA_NAME = re.compile(r"verification-metadata\.xml", re.IGNORECASE)
EDIT_COMMAND = re.compile(
    r"(?:^|[\s(`])(?:rm|unlink|truncate|shred|mv|tee|del|erase|move|ren|rename|Remove-Item|ri|Move-Item|mi|"
    r"Rename-Item|rni|Clear-Content|clc|Set-Content|sc|Add-Content|ac|New-Item|ni|Out-File|Tee-Object)(?=\s|$)"
    r"|(?:^|[\s(`])git\s(?:.*\s)?(?:rm|mv|checkout|restore|update-index)(?=\s|$)"
    r"|(?:^|[\s(`])(?:sed|perl)\s(?:.*\s)?(?:-[A-Za-z]*i\S*|--in-place\S*)(?=\s|$)"
    r"|(?:^|[\s(`])xmlstarlet\s(?:.*\s)?(?:-L|--inplace)(?=\s|$)"
    r"|(?:^|[\s(`])find\s(?:.*\s)?-delete(?=\s|$)", re.IGNORECASE)
COPY_COMMAND = re.compile(r"(?:^|[\s(`])(cp|cpi|install|ln|Copy-Item|copy|xcopy|robocopy|rsync|scp)(?=\s|$)",
                          re.IGNORECASE)
# >| before > and >>: it writes even under set -C (noclobber).
REDIRECT_TARGET = re.compile(r"(?:>\||>>?|\bof=)\s*(\S+)")
# curl -o FILE (or -sSLo FILE, -oFILE, --output FILE), wget -O FILE
# (--output-document=FILE), Invoke-WebRequest -OutFile FILE (or -OutFile:FILE).
OUTPUT_TARGET = re.compile(r"(?:^|\s)(?:(?:-[A-Za-z]*o|--output(?:-document)?|-OutFile)(?:[=:]|\s+)|-o)(\S+)",
                           re.IGNORECASE)
# A command after a | that takes the names it is handed: xargs or a
# ForEach-Object block running one that deletes or moves, or a PowerShell cmdlet
# (or alias) that binds the piped item's path.
PIPE_RUNNER = re.compile(r"^\s*(?:xargs|%|ForEach-Object|foreach)(?=[\s{]|$)", re.IGNORECASE)
PIPE_CMDLET = re.compile(r"^\s*(?:Remove-Item|ri|rm|del|erase|rd|rmdir|Move-Item|mi|mv|move|Rename-Item|rni|ren|"
                         r"Clear-Content|clc|Set-Content|sc|Add-Content|ac)(?=\s|$)", re.IGNORECASE)
# A redirection with its target (2>/dev/null, > log, >&2, &>log, < in), and
# words that are never a copy's destination (find -exec's \; and +).
REDIRECTION = re.compile(r"(?:\d+|&)?(?:>\||>>?|<<?<?)(?:&\S*|\s*\S+)")
NOT_A_DESTINATION = {"\\;", ";", "+"}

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
YAML_BLOCK_KEY = re.compile(r"^\s*(?:-\s+)?([A-Za-z_][\w.-]*)[ \t]*:(?=\s|$)")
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


def _starts_gradle(segment: str) -> bool:
    """segment starts Gradle, or may: it names the wrapper, or a bare gradle
    that is not the directory given to a command that lists or searches."""
    if LISTS_OR_SEARCHES.match(segment):
        segment = GRADLE_DIRECTORY.sub(" ", segment)
    return bool(GRADLE_COMMAND.search(segment))


def _readings(path: str) -> tuple[tuple[str, re.Pattern[str]], ...]:
    """The ways to read the commands of path: its own shell's if its name tells
    which one, else all three (MR-2979)."""
    return READINGS.get(os.path.splitext(path)[1].lower(), (SHELL, POWERSHELL, CMD))


def _ends_in_operator(stripped: str, escape: str) -> bool:
    """stripped, without a trailing comment, ends in |, |&, || or && outside
    quotes, so the command goes on on the next line (MR-2918, MR-2979). Not a
    YAML block scalar's own "key: |" or "- |" line, nor the | of >|."""
    code = _without_comment(stripped, escape).rstrip()
    if not code.endswith(("|", "|&", "&&")) or YAML_BLOCK_START.match(code):
        return False
    return not _pipelines(code, escape)[-1][-1].strip()


def _logical_commands(lines: list[tuple[int, str]], reading: tuple[str, re.Pattern[str]]) -> list[tuple[int, str]]:
    """Continued lines joined into one command line, numbered by its first:
    a line ending in the reading's own mark (\\, or ` or ^ after a space), or in
    |, |&, || or && outside quotes, goes on on the next (past blank lines and
    lines that are only a # comment); either is read with the line's trailing #
    comment dropped, so a \\ or ` at the end of the comment is part of it. A line
    starting with | (PowerShell 7) goes on from the last one before it that is
    not blank or only a comment."""
    escape, continuation = reading
    joined: list[tuple[int, str]] = []
    pending: tuple[int, str, bool] | None = None  # (number, text, continued after an operator)
    for number, line in lines:
        if pending is not None:
            if pending[2] and line.lstrip().startswith("#"):
                continue
            number, line = pending[0], pending[1] + " " + line.strip()
        elif LEADING_PIPE.match(line) and joined:
            k = len(joined) - 1
            while k and (not joined[k][1].strip() or joined[k][1].lstrip().startswith("#")):
                k -= 1
            number, before = joined.pop(k)
            line = _without_comment(before, escape).rstrip() + " " + line.strip()
        stripped = line.rstrip()
        code = _without_comment(stripped, escape).rstrip()
        if continuation.search(code):
            pending = (number, code[:-1], False)
        elif _ends_in_operator(stripped, escape):
            pending = (number, code, True)
        else:
            pending = None
            joined.append((number, line))
    if pending is not None:
        joined.append((pending[0], pending[1]))
    return joined


def _pipelines(command: str, escape: str) -> list[list[str]]:
    """command cut at ;, &, && and || into pipelines, and each pipeline at |
    (or |&) into its commands; outside quotes only (MR-2918). The & of a
    redirection (2>&1, >&2, &>, &>>) and the | of >| cut nothing."""
    if not re.search(r"[;&|]", command):  # most lines: nothing to cut
        return [[command]]
    pipelines: list[list[str]] = []
    pipeline: list[str] = []
    quote, start, i = "", 0, 0
    while i < len(command):
        c, after = command[i], command[i + 1:i + 2]
        if quote:
            if c == quote:
                quote = ""
            elif c == escape and quote == '"':
                i += 1
        elif c in "\"'":
            quote = c
        elif c == escape:
            i += 1
        elif c == "|" and not (i and command[i - 1] == ">"):
            pipeline.append(command[start:i])
            if after == "|":
                pipelines.append(pipeline)
                pipeline = []
            i += 1 if after in ("|", "&") else 0
            start = i + 1
        elif c in ";&" and not (c == "&" and ((i and command[i - 1] in "<>") or after == ">")):
            pipeline.append(command[start:i])
            pipelines.append(pipeline)
            pipeline = []
            i += 1 if c == "&" and after == "&" else 0
            start = i + 1
        i += 1
    pipeline.append(command[start:])
    pipelines.append(pipeline)
    return pipelines


def _segments(command: str, escape: str) -> list[str]:
    """command cut at ;, &, |, && and || outside quotes: its simple commands."""
    return [segment for pipeline in _pipelines(command, escape) for segment in pipeline]


def _without_comment(text: str, escape: str) -> str:
    """text up to a # that starts a word outside quotes (a shell or
    PowerShell comment)."""
    if "#" not in text:
        return text
    quote, i = "", 0
    while i < len(text):
        c = text[i]
        if quote:
            if c == quote:
                quote = ""
            elif c == escape and quote == '"':
                i += 1
        elif c in "\"'":
            quote = c
        elif c == escape:
            i += 1
        elif c == "#" and (i == 0 or text[i - 1].isspace()):
            return text[:i]
        i += 1
    return text


def _copy_targets(segment: str, escape: str) -> list[str]:
    """The words a copy command may write to: for cp, install and ln, the
    directory given by -t DIR, -tDIR or --target-directory (or a prefix of it,
    from --t) if any, case kept (-T says the last word is the file itself);
    else its last word once a trailing comment, redirections and options are
    dropped; and the word after PowerShell's -Destination (or a prefix of it,
    from -Des). rsync's -t and scp's -T name no directory. Only the words
    after the copy command are its own: the words before it (a wrapper such
    as sudo, env, xargs, ionice or timeout, its options and its own --)
    name nothing. After a -- among the copy's own words, every word is a
    name, never an option. A word that reads like a copy command may be
    something else (sudo -u install cp ...), so each one is read as the
    command in turn (MR-2979)."""
    text = REDIRECTION.sub(" ", _without_comment(segment, escape))
    commands = [(m.group(1) in ("cp", "install", "ln"), m.end()) for m in COPY_COMMAND.finditer(text)] or [(False, 0)]
    return [target for gnu, start in commands for target in _targets_after(text[start:].split(), gnu)]


def _targets_after(after: list[str], gnu: bool) -> list[str]:
    """_copy_targets for the words after one copy command; gnu: it is cp,
    install or ln, whose -t names a directory."""
    end = after.index("--") if "--" in after else len(after)
    own, names = after[:end], after[end + 1:]
    targets: list[str] = []
    directories: list[str] = []
    for k, word in enumerate(own):
        name, sep, value = word.partition("=" if word.startswith("--") else ":")
        given = value if sep else (own[k + 1] if k + 1 < len(own) else "")
        if gnu and word == "-t":
            directories.append(given)
        elif gnu and word.startswith("-t") and not word.startswith("--"):
            directories.append(word[2:])
        elif gnu and name.startswith("--t") and "--target-directory".startswith(name):
            directories.append(given)
        elif len(name) >= 4 and "-destination".startswith(name.lower()):
            targets.append(given)
    plain = [w for w in own if not w.startswith("-") and w not in NOT_A_DESTINATION]
    plain += [w for w in names if w not in NOT_A_DESTINATION]
    if directories:
        targets += directories
    elif plain:
        targets.append(plain[-1])
    return [t for t in targets if t]


def _is_gradle_directory(word: str) -> bool:
    """word (quotes removed) is a directory named gradle: gradle, gradle/,
    ./gradle, .\\gradle, $GITHUB_WORKSPACE/gradle."""
    path = word.replace('"', "").replace("'", "").rstrip("/\\")
    return re.split(r"[/\\]", path)[-1].lower() == "gradle"


def _unquoted(text: str) -> str:
    return SHELL_QUOTING.sub("", text)


def _defaults_apart(text: str) -> str:
    return EXPANSION_DEFAULT.sub(lambda m: m.group(1) + " ", text)


def _shell_word(text: str, escape: str) -> tuple[str, bool]:
    """The shell word text starts with (quotes kept; a (...) array literal or
    $(...) taken whole), and whether it ends within text."""
    depth, quote, i = 0, "", 0
    while i < len(text):
        c = text[i]
        if quote:
            if c == quote:
                quote = ""
            elif c == escape and quote == '"':
                i += 1
        elif c in "\"'":
            quote = c
        elif c == escape:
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


def _shell_values(path: str, lines: list[tuple[int, str]],
                  reading: tuple[str, re.Pattern[str]]) -> list[tuple[int, Variable, str]]:
    """(line number, variable, value) per shell assignment. An array literal or
    a quoted value may run on over the following lines."""
    escape = reading[0]
    commands = _logical_commands(lines, reading)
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
            value, ended = _shell_word(rest, escape)
            following = k + 1
            while not ended and following < min(len(commands), k + 200):
                rest += "\n" + commands[following][1]
                following += 1
                value, ended = _shell_word(rest, escape)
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
            name = key
            if line[m.start()] in "{,":
                parent = block_key or (parents[-1][1] if parents else None)
                value = FLOW_VALUE.match(line, m.end()).group(0)
            else:
                block_key = key
                while parents and parents[-1][0] >= column:
                    parents.pop()
                parent = parents[-1][1] if parents else None
                if key == "default" and len(parents) >= 2 and parents[-2][1] == "inputs":
                    # MR-2918: inputs: NAME: default: VALUE is ${{ inputs.NAME }}
                    # whenever the caller passes none.
                    parent, name = "with", parents[-1][1]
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
                found.append((number, ((scope, path) if scope == "matrix" else (scope,), name), value))
    return found


def _yaml_folded(text: str) -> list[tuple[int, str]]:
    """(line number, text) for the lines YAML folds into one (MR-2918): each
    paragraph of a > block, and a plain or quoted value continued on
    more-indented lines."""
    lines = text.splitlines()
    found = []
    i = 0
    while i < len(lines):
        line, number, i = lines[i], i + 1, i + 1
        m = YAML_BLOCK_KEY.match(line)
        if not m or line.lstrip().startswith("#"):
            continue
        column, rest = m.start(1), line[m.end():].strip()
        start, body = i, []
        while i < len(lines) and (not lines[i].strip() or len(lines[i]) - len(lines[i].lstrip()) > column):
            body.append((i + 1, lines[i].strip()))
            i += 1
        if rest.startswith(">"):
            paragraph: list[tuple[int, str]] = []
            for n, b in body + [(0, "")]:
                if b:
                    paragraph.append((n, b))
                elif paragraph:
                    found.append((paragraph[0][0], " ".join(t for _, t in paragraph)))
                    paragraph = []
        elif rest and not rest.startswith(("|", "#")) and any(b for _, b in body):
            found.append((number, " ".join([rest] + [b for _, b in body if b])))
        elif not rest.startswith("|"):
            i = start  # a mapping or a sequence: its own lines are read in turn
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


def _holds_short_flag(value: str) -> bool:
    return bool(VALUE_SHORT_FLAG.search(_unquoted(_defaults_apart(_without_substitutions(value)))))


def _holds_metadata_name(value: str) -> bool:
    return bool(METADATA_NAME.search(_unquoted(_without_substitutions(value))))


def _flag_variables(values: list[tuple[str, int, Variable, str]],
                    holds=_holds_short_flag) -> dict[Variable, tuple[str, int]]:
    """{variable: (path, line number)} for each variable whose value holds(),
    itself or by reading another such variable: by default -F or -M."""
    read = [(path, number, variable, holds(value), _references(path, value))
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
        line = (f"::error file={path},line={number}::{path}:{number} {message}. Dependency verification "
                "(MR-1794) stays on in every build; see scripts/check_dependency_verification_on.py.")
        if line not in errors:  # a folded line is read on its own and folded
            errors.append(line)

    if not os.path.isfile(os.path.join(root, METADATA)):
        errors.append(f"::error file={METADATA}::{METADATA} is missing. Without it Gradle verifies nothing; "
                      "restore it (gradle-verification-metadata.yml writes it).")

    files: list[tuple[str, list[tuple[int, str]], list[tuple[int, str]]]] = []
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
        folded = _yaml_folded(text) if path.endswith((".yml", ".yaml")) else []
        files.append((path, lines, folded))
        if not path.endswith(".properties"):
            values += [(path, *found) for reading in _readings(path) for found in _shell_values(path, lines, reading)]
        if path.endswith((".yml", ".yaml")):
            values += [(path, *found) for found in _yaml_values(path, text)]
    flagged = _flag_variables(values)
    metadata_names = _flag_variables(values, _holds_metadata_name)

    def names_metadata(path: str, text: str) -> tuple[bool, str]:
        """Whether text names the metadata file, and ' (through $NAME, set at
        path:line)' when a variable does."""
        if METADATA_NAME.search(text) or METADATA_NAME.search(_unquoted(text)):
            return True, ""
        for variable in sorted(_references(path, text) & metadata_names.keys(), key=lambda v: (v[1], v[0])):
            return True, " (through $%s, set at %s:%d)" % (variable[1], *metadata_names[variable])
        return False, ""

    def edits_metadata(path: str, pipeline: list[str], escape: str) -> tuple[bool, str]:
        """Whether a command of the pipeline deletes, moves or writes the
        metadata file, and how it names it (names_metadata)."""
        named = (False, "")  # whether an earlier command of the pipeline names it
        for segment in pipeline:
            forms = (segment, _unquoted(segment))
            if named[0] and any(PIPE_CMDLET.match(form) or (PIPE_RUNNER.match(form) and EDIT_COMMAND.search(form))
                                for form in forms):
                return named  # xargs rm, | Remove-Item: it deletes what it is handed
            if any(EDIT_COMMAND.search(form) for form in forms):
                hit = names_metadata(path, segment)
                if hit[0]:
                    return hit
            for target in REDIRECT_TARGET.findall(segment) + OUTPUT_TARGET.findall(segment):
                hit = names_metadata(path, target)
                if hit[0]:
                    return hit
            if any(COPY_COMMAND.search(form) for form in forms):
                targets = _copy_targets(segment, escape)
                for target in targets:
                    hit = names_metadata(path, target)
                    if hit[0]:
                        return hit
                if any(_is_gradle_directory(target) for target in targets):
                    hit = names_metadata(path, segment)  # cp "$T/verification-metadata.xml" gradle/
                    if hit[0]:
                        return hit
            if not named[0]:
                named = names_metadata(path, segment)
        return False, ""

    allowed_seen: set[tuple[str, str]] = set()
    allowed_edits_seen: set[tuple[str, str]] = set()
    for path, lines, folded in files:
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
        for escape, number, command in [(r[0], *c) for r in _readings(path) for c in _logical_commands(lines, r) + folded]:
            entry = (path, command.strip())
            if entry in ALLOWED_METADATA_EDIT_LINES and entry not in allowed_edits_seen:
                allowed_edits_seen.add(entry)
            elif path != WRITER:
                for pipeline in _pipelines(EXPRESSION.sub(lambda m: re.sub(r"[|&;]", " ", m.group(0)), command), escape):
                    edits, through = edits_metadata(path, pipeline, escape)
                    if edits:
                        error(path, number, f"deletes, moves or edits {METADATA}{through}: the builds after it "
                              f"verify against something else or nothing (only {WRITER}, which writes it, may)")
                        break
            # A ${{ }} expression may hold || (a default): keep it in one segment.
            command = EXPRESSION.sub(lambda m: re.sub(r"[|&;]", " ", m.group(0)), command)
            for segment in _segments(command, escape):
                if not properties:
                    segment = _defaults_apart(segment)
                forms = (segment,) if properties else (segment, _unquoted(segment))
                if not any(_starts_gradle(form) for form in forms):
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
