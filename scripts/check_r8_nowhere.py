#!/usr/bin/env python3
"""Assert, against the REAL minified DEX, that every class it names exists.

Why this exists (MR-3281)
-------------------------
R8 stops the build when the app uses a class that is nowhere ("Missing class
..."), but it does not see every such class. The Android plugin also hands R8
the libraries that are on the release COMPILE list and not in the app, as
"provided by somebody else". It compares name AND version, so an older version
of a library that the app ships in a newer one counts as provided too: on
2026-12-16 that was 35 libraries (Compose UI 1.10.5 beside 1.11.2, coroutines
1.9.0 beside 1.11.0). Code that calls a class which only the older version has
then compiles, passes R8 without a word, and dies on the user's phone with
NoClassDefFoundError.

So this reads the result. Each class that a release DEX file names must be

  * in one of the DEX files, or
  * in Android itself: the android.jar of the platform the app is compiled
    with (compileSdk and compileSdkMinor in app/build.gradle.kts), or
  * named by a -dontwarn rule of the build (R8's merged configuration.txt), or
  * one of the androidx.window classes that the phone's maker ships (see
    FROM_THE_PHONE).

A -dontwarn rule with a wildcard counts only while no class in the app fits it.
Such rules are written for optional extras the app does not ship, but some are
far wider: the Android plugin's own file silences all of androidx, ours all of
okhttp3, and with them R8 would never report a missing class of those.
A rule that silences R8 for every class is an error by itself.

Usage
-----
    python3 scripts/check_r8_nowhere.py [--build-dir app/build]
                                        [--android-jar PATH] [--report PATH]

Run it after :app:minifyReleaseWithR8. Without --android-jar the platform is
looked up in $ANDROID_HOME. The report lists every class that is nowhere, each
as "rule", "phone" (see FROM_THE_PHONE) or "no rule"; it lands beside
mapping.txt, so CI uploads it with the other R8 reports.

When it is red
--------------
"no rule: some.Class" means one of two things:

  * the app or a library calls a class of a library version that is not in the
    app. Compare releaseCompileClasspath with releaseRuntimeClasspath and move
    the versions together;
  * a library looks for an optional class and copes without it. Then add a
    -dontwarn for exactly that class to app/proguard-rules.pro, and say why.

Exit status is 0 only when every class was found, named by a rule, or shipped
by the phone's maker.
Self-test: scripts/tests/check_r8_nowhere_test.py.
"""

from __future__ import annotations

import argparse
import glob
import os
import re
import struct
import sys
import zipfile

DEX_DIR = "intermediates/dex/release/minifyReleaseWithR8"
REPORTS_DIR = "outputs/mapping/release"
APP_GRADLE = "app/build.gradle.kts"

# androidx.window looks for these when it runs; the maker of the phone ships
# them, never the app and never android.jar.
FROM_THE_PHONE = ("androidx.window.extensions.", "androidx.window.sidecar.")

# Names Android reads out of a DEX file (generic signatures, inner classes). No
# class stands behind them.
DEX_ANNOTATIONS = "dalvik.annotation."


def stop(message: str) -> None:
    raise SystemExit(f"ERROR: {message}")


def read(path: str) -> bytes:
    if not os.path.isfile(path):
        stop(f"{path} is not there. Run ':app:minifyReleaseWithR8' first.")
    with open(path, "rb") as handle:
        return handle.read()


def classes_of_dex(data: bytes) -> tuple[set[str], set[str]]:
    """(the classes a DEX file holds, every class it names), as a.b.C."""
    if len(data) < 0x70 or data[:3] != b"dex":
        stop("not a DEX file")

    def u32(offset: int) -> int:
        return struct.unpack_from("<I", data, offset)[0]

    def string(index: int) -> str:
        offset = u32(u32(0x3C) + 4 * index)
        while data[offset] & 0x80:  # the length, a uleb128
            offset += 1
        return data[offset + 1 : data.index(b"\x00", offset + 1)].decode("utf-8", "replace")

    # type_ids: a class is "La/b/C;", an array of it "[La/b/C;", an int "I".
    types = [string(u32(u32(0x44) + 4 * i)).lstrip("[") for i in range(u32(0x40))]
    held = {types[u32(u32(0x64) + 32 * i)] for i in range(u32(0x60))}

    def dotted(descriptors) -> set[str]:
        return {d[1:-1].replace("/", ".") for d in descriptors if d.startswith("L")}

    return dotted(held), dotted(types)


def classes_of_jar(path: str) -> set[str]:
    with zipfile.ZipFile(path) as jar:
        return {name[: -len(".class")].replace("/", ".") for name in jar.namelist() if name.endswith(".class")}


def classes_in_app(mapping: str) -> set[str]:
    """The original name of every class R8 left in the app, from mapping.txt."""
    return {
        original
        for original, shipped in re.findall(r"^(\S+) -> (\S+):$", mapping, re.M)
        if "$$REMOVED$$" not in shipped
    }


def dontwarn_rules(configuration: str, in_app=()) -> list[list[tuple[bool, re.Pattern]]]:
    """Each -dontwarn rule as a list of (starts with "!", pattern).

    A rule without a name is for every class. A wildcard that fits a class in
    `in_app` is left out: see the head of this file.
    """
    wildcards = {"**": ".*", "*": "[^.]*", "?": "[^.]"}
    rules = []
    # The names of a rule end where the next option starts, on this line or a later one.
    without_comments = re.sub(r"#.*", "", configuration)
    for names in re.findall(r"^\s*-dontwarn\b((?:(?!\s+-).)*)", without_comments, re.M | re.S):
        rule = []
        for name in re.split(r"[,\s]+", names.strip(" \t\r\n,") or "**"):
            negated, name = name.startswith("!"), name.lstrip("!")
            parts = re.findall(r"\*\*|\*|\?|[^*?]+", name)
            pattern = re.compile("".join(wildcards.get(part) or re.escape(part) for part in parts))
            if negated or not re.search(r"[*?]", name) or not any(map(pattern.fullmatch, in_app)):
                rule.append((negated, pattern))
        rules.append(rule)
    return rules


def named_by_a_rule(name: str, rules) -> bool:
    """In a rule the first pattern that fits decides, as in ProGuard."""
    return any(next((not negated for negated, pattern in rule if pattern.fullmatch(name)), False) for rule in rules)


def android_jar(app_gradle: str, android_home: str) -> str:
    """The android.jar the app is compiled with: compileSdk 37 with
    compileSdkMinor 0 is platforms/android-37.0, compileSdk 36 android-36."""
    text = read(app_gradle).decode("utf-8")
    sdk = re.findall(r"^\s*compileSdk = (\d+)\s*$", text, re.M)
    minor = re.findall(r"^\s*compileSdkMinor = (\d+)\s*$", text, re.M)
    if len(sdk) != 1 or len(minor) > 1:
        stop(f"cannot read compileSdk from {app_gradle}: found {sdk} and minor {minor}")
    if not android_home:
        stop("ANDROID_HOME is not set, and no --android-jar was given")
    path = os.path.join(android_home, "platforms", "android-" + ".".join(sdk + minor), "android.jar")
    if not os.path.isfile(path):
        stop(f"{path} is not there. It is the platform {app_gradle} compiles with; this check needs it.")
    return path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--build-dir", default="app/build")
    parser.add_argument("--android-jar", help="default: the platform in $ANDROID_HOME that the app is compiled with")
    parser.add_argument("--report", help="default: nowhere.txt beside mapping.txt")
    args = parser.parse_args(argv)

    reports = os.path.join(args.build_dir, REPORTS_DIR)
    dex_files = sorted(glob.glob(os.path.join(args.build_dir, DEX_DIR, "**", "*.dex"), recursive=True))
    if not dex_files:
        stop(f"no DEX file under {args.build_dir}/{DEX_DIR}. Run ':app:minifyReleaseWithR8' first.")
    held: set[str] = set()
    named: set[str] = set()
    for path in dex_files:
        in_file, by_file = classes_of_dex(read(path))
        held |= in_file
        named |= by_file
    configuration = read(os.path.join(reports, "configuration.txt")).decode("utf-8")
    in_app = classes_in_app(read(os.path.join(reports, "mapping.txt")).decode("utf-8"))
    jar = args.android_jar or android_jar(APP_GRADLE, os.environ.get("ANDROID_HOME", ""))
    android = classes_of_jar(jar)
    # Each of these empty means a changed layout, and then nothing was checked.
    for what, found in (("the DEX files", held), ("mapping.txt", in_app), (jar, android)):
        if not found:
            stop(f"no class read from {what}, so this would prove nothing")

    rules = dontwarn_rules(configuration, in_app)
    nowhere = sorted(name for name in named - held - android if not name.startswith(DEX_ANNOTATIONS))
    kinds = {
        name: "phone" if name.startswith(FROM_THE_PHONE) else "rule" if named_by_a_rule(name, rules) else "no rule"
        for name in nowhere
    }
    unexplained = [name for name in nowhere if kinds[name] == "no rule"]

    report = args.report or os.path.join(reports, "nowhere.txt")
    with open(report, "w", encoding="utf-8", newline="\n") as handle:
        handle.writelines(f"{kinds[name]}: {name}\n" for name in nowhere)
    print(f"Reading minified classes from: {args.build_dir}/{DEX_DIR}")
    print(f"  {len(dex_files)} DEX files hold {len(held)} classes and name {len(named)}; {len(android)} are in {jar}")
    print(f"  {len(nowhere)} are nowhere, {len(nowhere) - len(unexplained)} of them expected: see {report}")

    failures = []
    if re.search(r"^\s*-ignorewarnings\b", configuration, re.M):
        failures.append("-ignorewarnings is on: R8 reports no missing class at all. Remove it.")
    if named_by_a_rule("any.Class", dontwarn_rules(configuration)):
        failures.append("a -dontwarn rule is for every class: R8 reports no missing class at all. Name the classes.")
    if unexplained:
        failures.append(
            f"{len(unexplained)} class(es) named by the release DEX are neither in it nor in Android, and no "
            "-dontwarn rule names them. The app throws NoClassDefFoundError when it reaches one. "
            "What to do: the head of scripts/check_r8_nowhere.py.\n"
            + "\n".join(f"    no rule: {name}" for name in unexplained[:40])
            + (f"\n    ... and {len(unexplained) - 40} more" if len(unexplained) > 40 else "")
        )
    for failure in failures:
        print(f"ERROR: {failure}", file=sys.stderr)
    if failures:
        return 1
    print("Every class the release DEX names exists, a rule names it, or the phone's maker ships it")
    return 0


if __name__ == "__main__":
    sys.exit(main())
