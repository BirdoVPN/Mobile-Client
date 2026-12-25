#!/usr/bin/env python3
"""Assert, against the REAL minified DEX, that every class, method and field it names exists.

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

A class can be there and lack the member the code was compiled against; that
dies with NoSuchMethodError or NoSuchFieldError. So each method and field that
the DEX files name must be declared by its class or by a parent of it, in the
app or in android.jar.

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
as "rule", "phone" (see FROM_THE_PHONE) or "no rule", and then each missing
method or field as "no member"; it lands beside mapping.txt, so CI uploads it
with the other R8 reports.

When it is red
--------------
"no rule: some.Class" means one of two things:

  * the app or a library calls a class of a library version that is not in the
    app. Compare releaseCompileClasspath with releaseRuntimeClasspath and move
    the versions together;
  * a library looks for an optional class and copes without it. Then add a
    -dontwarn for exactly that class to app/proguard-rules.pro, and say why.

"no member: some.Class.name(Lits/Parameters;)V" is the first of the two: the app
holds that class in another version than the caller was compiled with. The class
has its name from the source; the member and its types are written as in the DEX
file, and mapping.txt translates them. No rule excuses a member.

Exit status is 0 only when every class was found, named by a rule, or shipped
by the phone's maker, and no member is missing.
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
from typing import NamedTuple

DEX_DIR = "intermediates/dex/release/minifyReleaseWithR8"
REPORTS_DIR = "outputs/mapping/release"
APP_GRADLE = "app/build.gradle.kts"

# androidx.window looks for these when it runs; the maker of the phone ships
# them, never the app and never android.jar.
FROM_THE_PHONE = ("androidx.window.extensions.", "androidx.window.sidecar.")

# Names Android reads out of a DEX file (generic signatures, inner classes). No
# class stands behind them.
DEX_ANNOTATIONS = "dalvik.annotation."

# Their methods take any arguments: the DEX file names the types of each call,
# and no class declares them.
ANY_ARGUMENTS = ("Ljava/lang/invoke/MethodHandle;", "Ljava/lang/invoke/VarHandle;")


def stop(message: str) -> None:
    raise SystemExit(f"ERROR: {message}")


def read(path: str) -> bytes:
    if not os.path.isfile(path):
        stop(f"{path} is not there. Run ':app:minifyReleaseWithR8' first.")
    with open(path, "rb") as handle:
        return handle.read()


class Declared(NamedTuple):
    """One class. Types are written as in the files: a class is "La/b/C;", an
    array of it "[La/b/C;", an int "I"."""

    parents: list[str]  # the superclass and the interfaces
    members: set[tuple[str, str]]  # its own: ("name", "(I)V") or ("name", "I")


class Dex:
    """What one DEX file holds and names, and nothing else of it.
    The layout: https://source.android.com/docs/core/runtime/dex-format"""

    def __init__(self, data: bytes) -> None:
        if len(data) < 0x70 or data[:3] != b"dex":
            stop("not a DEX file")
        self.data = data
        # Each table: its length and where it starts, from the header.
        self.types = [self.string(self.u32(at)) for at in self.table(0x40, 4)]
        protos = [self.proto(at) for at in self.table(0x48, 12)]
        self.fields = [self.member(at, self.types) for at in self.table(0x50, 8)]
        self.methods = [self.member(at, protos) for at in self.table(0x58, 8)]
        self.classes = {self.types[self.u32(at)]: self.declared(at) for at in self.table(0x60, 32)}

    def u16(self, at: int) -> int:
        return struct.unpack_from("<H", self.data, at)[0]

    def u32(self, at: int) -> int:
        return struct.unpack_from("<I", self.data, at)[0]

    def table(self, header: int, size: int) -> range:
        start = self.u32(header + 4)
        return range(start, start + size * self.u32(header), size)

    def uleb128(self, at: int) -> tuple[int, int]:
        value = shift = 0
        while True:
            byte = self.data[at]
            value |= (byte & 0x7F) << shift
            at, shift = at + 1, shift + 7
            if byte < 0x80:
                return value, at

    def string(self, index: int) -> str:
        _, at = self.uleb128(self.u32(self.u32(0x3C) + 4 * index))
        return self.data[at : self.data.index(b"\x00", at)].decode("utf-8", "replace")

    def type_list(self, at: int) -> list[str]:
        return [self.types[self.u16(at + 4 + 2 * i)] for i in range(self.u32(at))] if at else []

    def proto(self, at: int) -> str:
        return f"({''.join(self.type_list(self.u32(at + 8)))}){self.types[self.u32(at + 4)]}"

    def member(self, at: int, kinds: list[str]) -> tuple[str, str, str]:
        """(the class it is asked of, its name, its type or parameters)."""
        return self.types[self.u16(at)], self.string(self.u32(at + 4)), kinds[self.u16(at + 2)]

    def declared(self, at: int) -> Declared:
        superclass, interfaces, data = self.u32(at + 8), self.u32(at + 12), self.u32(at + 24)
        parents = ([self.types[superclass]] if superclass != 0xFFFFFFFF else []) + self.type_list(interfaces)
        members = set()
        if data:
            counts = []
            for _ in range(4):
                count, data = self.uleb128(data)
                counts.append(count)
            # Static fields, instance fields, direct methods, virtual methods.
            # An entry: how far its index is from the last one, its access
            # flags and, for a method, where its code is.
            for count, kind in zip(counts, (self.fields, self.fields, self.methods, self.methods)):
                numbers, index = 1 if kind is self.fields else 2, 0
                for _ in range(count):
                    step, data = self.uleb128(data)
                    index += step
                    members.add(kind[index][1:])
                    for _ in range(numbers):
                        _, data = self.uleb128(data)
        return Declared(parents, members)


def dotted(types) -> set[str]:
    """The classes among `types`, as a.b.C; of an array, its class."""
    return {name[1:-1].replace("/", ".") for name in (t.lstrip("[") for t in types) if name.startswith("L")}


def declared_in_class_file(data: bytes) -> Declared:
    """The layout: https://docs.oracle.com/javase/specs/jvms/se17/html/jvms-4.html"""
    if data[:4] != b"\xca\xfe\xba\xbe":
        stop("not a class file")
    # How long an entry of the constant pool is, after its tag; a text (1) says it itself.
    sizes = {3: 4, 4: 4, 5: 8, 6: 8, 7: 2, 8: 2, 9: 4, 10: 4, 11: 4, 12: 4, 15: 3, 16: 2, 17: 4, 18: 4, 19: 2, 20: 2}
    texts, classes = {}, {}
    at, index, end = 10, 1, struct.unpack_from(">H", data, 8)[0]
    while index < end:
        tag, at = data[at], at + 1
        if tag == 1:
            length = struct.unpack_from(">H", data, at)[0]
            texts[index] = data[at + 2 : at + 2 + length].decode("utf-8", "replace")
            at += 2 + length
        else:
            if tag == 7:
                classes[index] = struct.unpack_from(">H", data, at)[0]
            at += sizes[tag]
        index += 2 if tag in (5, 6) else 1  # a long and a double take two places
    superclass, interfaces = struct.unpack_from(">HH", data, at + 4)
    parents = struct.unpack_from(f">{interfaces}H", data, at + 8)
    at += 8 + 2 * interfaces
    members = set()
    for _ in ("fields", "methods"):
        count, at = struct.unpack_from(">H", data, at)[0], at + 2
        for _ in range(count):
            name, kind, attributes = struct.unpack_from(">HHH", data, at + 2)
            members.add((texts[name], texts[kind]))
            at += 8
            for _ in range(attributes):
                at += 6 + struct.unpack_from(">I", data, at + 2)[0]
    # java.lang.Object has no superclass: 0.
    return Declared([f"L{texts[classes[c]]};" for c in (superclass, *parents) if c], members)


def missing_members(app: dict[str, Declared], named: set[tuple[str, str, str]], jar: str) -> list[tuple[str, str, str]]:
    """Each of `named` that its class and all parents of it lack.

    Android's own class counts where the app has one of the same name, as on
    the phone: for Android classes newer than minSdk R8 puts empty stand-ins
    into the app. A class or a parent that is nowhere is the other check's; an
    array, which has clone() and the methods of Object, is no class here either.
    No code can call a <clinit>: it is only named where it is declared.
    """
    with zipfile.ZipFile(jar) as android:
        names = set(android.namelist())
        known: dict[str, Declared | None] = {}

        def declared(name: str) -> Declared | None:
            if name not in known:
                path = f"{name[1:-1]}.class"
                known[name] = declared_in_class_file(android.read(path)) if path in names else app.get(name)
            return known[name]

        def lacks(name: str, member: tuple[str, str]) -> bool:
            here = declared(name)
            return here is not None and member not in here.members and all(lacks(p, member) for p in here.parents)

        return sorted(
            (name, *member)
            for name, *member in named
            if name not in ANY_ARGUMENTS and member[0] != "<clinit>" and lacks(name, tuple(member))
        )


def classes_of_jar(path: str) -> set[str]:
    with zipfile.ZipFile(path) as jar:
        return {name[: -len(".class")].replace("/", ".") for name in jar.namelist() if name.endswith(".class")}


def classes_in_app(mapping: str) -> dict[str, str]:
    """Every class R8 left in the app, from mapping.txt: its original name by
    the name it has in the DEX files."""
    return {
        shipped: original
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
    app: dict[str, Declared] = {}
    types: set[str] = set()
    members: set[tuple[str, str, str]] = set()
    for path in dex_files:
        dex = Dex(read(path))
        app.update(dex.classes)
        types.update(dex.types)
        members.update(dex.fields, dex.methods)
    held, named = dotted(app), dotted(types)
    configuration = read(os.path.join(reports, "configuration.txt")).decode("utf-8")
    originals = classes_in_app(read(os.path.join(reports, "mapping.txt")).decode("utf-8"))
    jar = args.android_jar or android_jar(APP_GRADLE, os.environ.get("ANDROID_HOME", ""))
    android = classes_of_jar(jar)
    # Each of these empty means a changed layout, and then nothing was checked.
    for what, found in (("the DEX files", held), ("mapping.txt", originals), (jar, android)):
        if not found:
            stop(f"no class read from {what}, so this would prove nothing")
    if not members:
        stop("no method and no field read from the DEX files, so this would prove nothing")

    rules = dontwarn_rules(configuration, originals.values())
    nowhere = sorted(name for name in named - held - android if not name.startswith(DEX_ANNOTATIONS))
    kinds = {
        name: "phone" if name.startswith(FROM_THE_PHONE) else "rule" if named_by_a_rule(name, rules) else "no rule"
        for name in nowhere
    }
    unexplained = [name for name in nowhere if kinds[name] == "no rule"]
    missing = []
    for owner, name, kind in missing_members(app, members, jar):
        shipped = owner[1:-1].replace("/", ".")
        missing.append(f"{originals.get(shipped, shipped)}.{name}{kind if kind.startswith('(') else ' ' + kind}")

    report = args.report or os.path.join(reports, "nowhere.txt")
    with open(report, "w", encoding="utf-8", newline="\n") as handle:
        handle.writelines(f"{kinds[name]}: {name}\n" for name in nowhere)
        handle.writelines(f"no member: {member}\n" for member in missing)
    print(f"Reading minified classes from: {args.build_dir}/{DEX_DIR}")
    print(f"  {len(dex_files)} DEX files hold {len(held)} classes and name {len(named)}; {len(android)} are in {jar}")
    print(f"  {len(nowhere)} are nowhere, {len(nowhere) - len(unexplained)} of them expected: see {report}")
    print(f"  they name {len(members)} methods and fields; {len(missing)} of them no class declares")

    def listed(kind: str, found: list[str]) -> str:
        more = f"\n    ... and {len(found) - 40} more" if len(found) > 40 else ""
        return "\n".join(f"    {kind}: {name}" for name in found[:40]) + more

    failures = []
    if re.search(r"^\s*-ignorewarnings\b", configuration, re.M):
        failures.append("-ignorewarnings is on: R8 reports no missing class at all. Remove it.")
    if named_by_a_rule("any.Class", dontwarn_rules(configuration)):
        failures.append("a -dontwarn rule is for every class: R8 reports no missing class at all. Name the classes.")
    if unexplained:
        failures.append(
            f"{len(unexplained)} class(es) named by the release DEX are neither in it nor in Android, and no "
            "-dontwarn rule names them. The app throws NoClassDefFoundError when it reaches one. "
            "What to do: the head of scripts/check_r8_nowhere.py.\n" + listed("no rule", unexplained)
        )
    if missing:
        failures.append(
            f"{len(missing)} method(s) or field(s) named by the release DEX are declared by no class. The app throws "
            "NoSuchMethodError or NoSuchFieldError when it reaches one. "
            "What to do: the head of scripts/check_r8_nowhere.py.\n" + listed("no member", missing)
        )
    for failure in failures:
        print(f"ERROR: {failure}", file=sys.stderr)
    if failures:
        return 1
    print("Every class the release DEX names exists, a rule names it, or the phone's maker ships it")
    print("Every method and field it names is declared")
    return 0


if __name__ == "__main__":
    sys.exit(main())
