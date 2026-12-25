#!/usr/bin/env python3
"""Self-test for scripts/check_r8_keeps.py's worker check (MR-2129) and its
WireGuard methods (MR-980).

The R8 job runs the script against the real minified DEX, where today every
check passes, so a check that could never fail would look the same. These
fixtures prove each failure the two checks exist to catch: a synthetic DEX
built here, no Android tooling needed. Run: python3 scripts/tests/check_r8_keeps_test.py
"""
from __future__ import annotations

import importlib.util
import os
import re
import struct
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
_spec = importlib.util.spec_from_file_location("check_r8_keeps", os.path.join(ROOT, "scripts", "check_r8_keeps.py"))
r8 = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(r8)

WORKER = "app.birdo.vpn.utils.ClearClipboardWorker"
WORKER_DESC = "Lapp/birdo/vpn/utils/ClearClipboardWorker;"
CONTEXT = "Landroid/content/Context;"
PARAMS = "Landroidx/work/WorkerParameters;"
PUBLIC = 0x0001
PRIVATE = 0x0002
CONSTRUCTOR = 0x10000


def _uleb(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def build_dex(
    classes: dict[str, list[tuple[str, tuple[str, ...], int]]],
    parents: dict[str, tuple[str, ...]] | None = None,
    fields: dict[str, list[tuple[str, str]]] | None = None,
    calls: tuple[tuple[str, str, tuple[str, ...]], ...] = (),
    reads: tuple[tuple[str, str, str], ...] = (),
) -> bytes:
    """A DEX holding `classes`: descriptor -> [(method name, parameter descriptors, access)].

    parents: class -> (its superclass, then its interfaces). fields: class ->
    [(field name, type)]. calls and reads: a method or a field of any class
    that is only named here: (class, name, parameters) and (class, name, type).

    Only what check_r8_keeps.Dex and check_r8_nowhere.Dex read: the string,
    type, proto, field and method ids, class defs and class data. No code, no
    checksum.
    """
    parents, fields = parents or {}, fields or {}
    methods = [(cls, name, params) for cls, ms in classes.items() for name, params, _ in ms] + list(calls)
    all_fields = [(cls, name, kind) for cls in classes for name, kind in fields.get(cls, ())] + list(reads)
    protos = sorted({params for _, _, params in methods})
    types = sorted(
        {"V"} | set(classes) | {t for p in protos for t in p} | {t for ps in parents.values() for t in ps}
        | {cls for cls, _, _ in methods + all_fields} | {kind for _, _, kind in all_fields}
    )
    strings = sorted(
        set(types) | {name for _, name, _ in methods + all_fields} | {"V" + "L" * len(p) for p in protos}
    )
    s_idx = {value: i for i, value in enumerate(strings)}
    t_idx = {value: i for i, value in enumerate(types)}
    p_idx = {value: i for i, value in enumerate(protos)}

    header = 0x70
    string_ids = header
    type_ids = string_ids + 4 * len(strings)
    proto_ids = type_ids + 4 * len(types)
    field_ids = proto_ids + 12 * len(protos)
    method_ids = field_ids + 8 * len(all_fields)
    class_defs = method_ids + 8 * len(methods)
    data_start = class_defs + 32 * len(classes)

    data = bytearray()

    def place(blob: bytes, align: int = 1) -> int:
        while (data_start + len(data)) % align:
            data.append(0)
        offset = data_start + len(data)
        data.extend(blob)
        return offset

    string_offs = [place(_uleb(len(v)) + v.encode() + b"\x00") for v in strings]
    def type_list(listed: tuple[str, ...]) -> int:
        if not listed:
            return 0
        return place(struct.pack("<I", len(listed)) + b"".join(struct.pack("<H", t_idx[t]) for t in listed), 4)

    params_offs = [type_list(p) for p in protos]
    interfaces_offs = [type_list(parents.get(cls, ())[1:]) for cls in classes]
    # class_data_item: every field in the static list, every method in the
    # direct list (the readers treat both lists alike). A class's fields and
    # its methods have consecutive ids, so the first difference is the id and
    # each later one is 1.
    class_data_offs = []
    field_index = method_index = 0
    for cls, ms in classes.items():
        own = fields.get(cls, ())
        blob = bytearray(_uleb(len(own)) + _uleb(0) + _uleb(len(ms)) + _uleb(0))
        for i in range(len(own)):
            blob += _uleb(field_index if i == 0 else 1) + _uleb(PUBLIC)
            field_index += 1
        for i, (_, _, access) in enumerate(ms):
            blob += _uleb(method_index if i == 0 else 1) + _uleb(access) + _uleb(0)
            method_index += 1
        class_data_offs.append(place(bytes(blob)))

    out = bytearray(data_start)
    out[0:8] = b"dex\n035\x00"
    struct.pack_into("<II", out, 0x38, len(strings), string_ids)
    struct.pack_into("<II", out, 0x40, len(types), type_ids)
    struct.pack_into("<II", out, 0x48, len(protos), proto_ids)
    struct.pack_into("<II", out, 0x50, len(all_fields), field_ids)
    struct.pack_into("<II", out, 0x58, len(methods), method_ids)
    struct.pack_into("<II", out, 0x60, len(classes), class_defs)
    for i, off in enumerate(string_offs):
        struct.pack_into("<I", out, string_ids + 4 * i, off)
    for i, t in enumerate(types):
        struct.pack_into("<I", out, type_ids + 4 * i, s_idx[t])
    for i, p in enumerate(protos):
        struct.pack_into("<III", out, proto_ids + 12 * i, s_idx["V" + "L" * len(p)], t_idx["V"], params_offs[i])
    for i, (cls, name, kind) in enumerate(all_fields):
        struct.pack_into("<HHI", out, field_ids + 8 * i, t_idx[cls], t_idx[kind], s_idx[name])
    for i, (cls, name, params) in enumerate(methods):
        struct.pack_into("<HHI", out, method_ids + 8 * i, t_idx[cls], p_idx[params], s_idx[name])
    for i, cls in enumerate(classes):
        superclass = parents.get(cls, ())[:1]
        struct.pack_into("<I", out, class_defs + 32 * i, t_idx[cls])
        struct.pack_into("<I", out, class_defs + 32 * i + 8, t_idx[superclass[0]] if superclass else 0xFFFFFFFF)
        struct.pack_into("<I", out, class_defs + 32 * i + 12, interfaces_offs[i])
        struct.pack_into("<I", out, class_defs + 32 * i + 24, class_data_offs[i])
    return bytes(out) + bytes(data)


def classes_of(spec: dict[str, list[tuple[str, tuple[str, ...], int]]]) -> dict[str, dict]:
    return r8.Dex(build_dex(spec)).classes()


GOOD_CTOR = ("<init>", (CONTEXT, PARAMS), PUBLIC | CONSTRUCTOR)
IDENTITY = {WORKER: WORKER, "androidx.work.WorkerParameters": "androidx.work.WorkerParameters"}


class WorkerCheckTest(unittest.TestCase):
    def failures_for(self, spec, renames=IDENTITY) -> list[str]:
        failures: list[str] = []
        r8.check_worker_constructors(classes_of(spec), dict(renames), [WORKER], failures)
        return failures

    def test_the_reader_records_each_constructor_with_its_parameters(self):
        entry = classes_of({WORKER_DESC: [("<init>", (), PRIVATE | CONSTRUCTOR), GOOD_CTOR, ("doWork", (), PUBLIC)]})[WORKER_DESC]
        self.assertEqual({(): PRIVATE | CONSTRUCTOR, (CONTEXT, PARAMS): PUBLIC | CONSTRUCTOR}, entry["ctors"])
        self.assertIn("doWork", entry["methods"])

    def test_a_worker_that_keeps_its_public_constructor_passes(self):
        self.assertEqual([], self.failures_for({WORKER_DESC: [GOOD_CTOR, ("doWork", (), PUBLIC)]}))

    def test_a_worker_without_the_context_and_parameters_constructor_fails(self):
        failures = self.failures_for({WORKER_DESC: [("<init>", (), PUBLIC | CONSTRUCTOR)]})
        self.assertEqual(1, len(failures))
        self.assertIn("no <init>(Context, WorkerParameters)", failures[0])

    def test_a_constructor_that_is_no_longer_public_fails(self):
        failures = self.failures_for({WORKER_DESC: [("<init>", (CONTEXT, PARAMS), PRIVATE | CONSTRUCTOR)]})
        self.assertEqual(1, len(failures))
        self.assertIn("not public", failures[0])

    def test_a_renamed_worker_fails(self):
        renamed = dict(IDENTITY, **{WORKER: "a.b"})
        failures = self.failures_for({"La/b;": [GOOD_CTOR]}, renamed)
        self.assertEqual(1, len(failures))
        self.assertIn("RENAMED", failures[0])

    def test_a_removed_worker_fails(self):
        failures = self.failures_for({"La/b;": []}, {"androidx.work.WorkerParameters": "androidx.work.WorkerParameters"})
        self.assertEqual(1, len(failures))
        self.assertIn("removed the worker", failures[0])

    def test_a_renamed_worker_parameters_is_followed_through_the_mapping(self):
        renamed = dict(IDENTITY, **{"androidx.work.WorkerParameters": "b.c"})
        spec = {WORKER_DESC: [("<init>", (CONTEXT, "Lb/c;"), PUBLIC | CONSTRUCTOR)]}
        self.assertEqual([], self.failures_for(spec, renamed))

    def test_the_source_scan_finds_the_clipboard_worker(self):
        # Otherwise the check above would pass vacuously on the real build.
        roots = [os.path.join(ROOT, root) for root in r8.DEFAULT_SOURCE_ROOTS]
        self.assertIn(WORKER, r8.find_worker_classes(roots))


class WireGuardCheckTest(unittest.TestCase):
    # Written out, not read from the script: a method dropped there must fail here.
    METHODS = ("wgTurnOn", "wgTurnOff", "wgGetSocketV4", "wgGetSocketV6", "wgGetConfig")

    def failures_without(self, missing: str | None) -> list[str]:
        spec = {r8.WIREGUARD_CLASS: [(name, ("I",), PRIVATE) for name in self.METHODS if name != missing]}
        failures: list[str] = []
        r8.check_wireguard_methods(classes_of(spec)[r8.WIREGUARD_CLASS], failures)
        return failures

    def test_a_build_with_every_method_passes(self):
        self.assertEqual([], self.failures_without(None))

    def test_each_missing_method_fails_by_name(self):
        for method in self.METHODS:
            with self.subTest(method):
                failures = self.failures_without(method)
                self.assertEqual(1, len(failures))
                self.assertIn(f"no method named '{method}'", failures[0])

    def test_the_app_looks_up_exactly_these_methods(self):
        path = os.path.join(ROOT, "app/src/main/java/app/birdo/vpn/service/WgNative.kt")
        with open(path, encoding="utf-8") as handle:
            looked_up = re.findall(r'getDeclaredMethod\(\s*"(wg\w+)"', handle.read())
        self.assertEqual(sorted(self.METHODS), sorted(looked_up))


if __name__ == "__main__":
    result = unittest.main(exit=False, verbosity=2).result
    sys.exit(0 if result.wasSuccessful() else 1)
