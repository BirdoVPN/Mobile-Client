#!/usr/bin/env python3
"""Self-test for scripts/pad_mac_screenshots.py, run by the "Lint Check" job.

That script makes the Mac App Store pictures in macos.yml's screenshots-macos
job, which runs only on a manual dispatch. A wrong size, an alpha channel or a
damaged picture would first be noticed at the store, so the cases run here on
every pull request. The pictures are made up below.

Usage: pad_mac_screenshots_test.py [path/to/pad_mac_screenshots.py]
"""
import contextlib
import importlib.util
import io
import os
import struct
import sys
import tempfile
import unittest
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.abspath(sys.argv.pop(1)) if len(sys.argv) > 1 and sys.argv[1].endswith(".py") \
    else os.path.join(HERE, "..", "pad_mac_screenshots.py")
spec = importlib.util.spec_from_file_location("pad_mac_screenshots", SCRIPT)
pad = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pad)

GREEN = (0x06, 0x4E, 0x3B)


def chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


def png(width, height, pixel, alpha=True, depth=8, filters=(0,), extra=(), interlace=0):
    """A PNG of pixel(x, y) -> (r, g, b, a) in 8-bit values, its rows filtered
    in turn with `filters`, as another program would write it."""
    size, samples = depth // 8, 4 if alpha else 3
    step = samples * size
    raw, above = bytearray(), bytes(width * step)
    for y in range(height):
        line = b"".join(bytes([v] * size) for x in range(width) for v in pixel(x, y)[:samples])
        kind = filters[y % len(filters)]
        raw.append(kind)
        for i, value in enumerate(line):
            left = line[i - step] if i >= step else 0
            up, corner = above[i], above[i - step] if i >= step else 0
            near = sorted((left, up, corner), key=lambda v: abs(left + up - corner - v))[0]
            raw.append((value - (0, left, up, (left + up) // 2, near)[kind]) & 255)
        above = line
    header = struct.pack(">IIBBBBB", width, height, depth, 6 if alpha else 2, 0, 0, interlace)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + b"".join(chunk(*e) for e in extra)
            + chunk(b"IDAT", zlib.compress(bytes(raw))) + chunk(b"IEND", b""))


def read(path):
    """(width, height, depth, colour type, pixel(x, y), chunk names) of a result."""
    with open(path, "rb") as f:
        data = f.read()
    at, chunks = 8, []
    while at < len(data):
        n = struct.unpack(">I", data[at:at + 4])[0]
        chunks.append((data[at + 4:at + 8], data[at + 8:at + 8 + n]))
        at += 12 + n
    width, height, depth, colour = struct.unpack(">IIBB", chunks[0][1][:10])
    raw = zlib.decompress(b"".join(b for k, b in chunks if k == b"IDAT"))
    line = 1 + 3 * width
    assert len(raw) == height * line and not any(raw[::line]), "rows of plain RGB expected"
    return (width, height, depth, colour,
            lambda x, y: tuple(raw[y * line + 1 + 3 * x:y * line + 4 + 3 * x]), [k for k, _ in chunks])


def colours(x, y):
    return (x * 7 & 255, y * 11 & 255, (x + y) * 5 & 255, 255)


def rough(x, y):
    """Neighbours far apart in every direction, so that each filter's choices all come up."""
    return ((x * 37 ^ y * 91) & 255, (x * y * 53 + x * 29) & 255, (x * x * 71 ^ y * y * 43) & 255, 255)


class PadTest(unittest.TestCase):

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.source = os.path.join(folder.name, "in")
        self.out = os.path.join(folder.name, "out")
        os.mkdir(self.source)

    def run_on(self, *pictures):
        for name, data in zip(("mac-01-connect.png", "mac-02-servers.png", "mac-03-settings.png"), pictures):
            with open(os.path.join(self.source, name), "wb") as f:
                f.write(data)
        said = io.StringIO()
        with contextlib.redirect_stdout(said):
            status = pad.main(["pad", self.source, self.out])
        return status, said.getvalue()

    def refused(self, words, *pictures):
        status, said = self.run_on(*pictures)
        self.assertEqual(1, status, said)
        self.assertIn(words, said)
        self.assertFalse(os.path.exists(self.out), "a refused set must leave no store picture")

    def test_the_window_is_centred_unchanged_on_an_accepted_size(self):
        small = png(40, 30, colours)
        # The launch capture lies beside them and is no store picture.
        with open(os.path.join(self.source, "mac-00-launch.png"), "wb") as f:
            f.write(small)
        status, said = self.run_on(small, small, small)
        self.assertEqual(0, status, said)
        self.assertEqual(["mac-01-connect.png", "mac-02-servers.png", "mac-03-settings.png"],
                         sorted(os.listdir(self.out)))
        width, height, depth, colour, at, _ = read(os.path.join(self.out, "mac-01-connect.png"))
        self.assertEqual((1280, 800, 8, 2), (width, height, depth, colour))
        for x in range(40):
            for y in range(30):
                if min(x, 39 - x) >= 2 or min(y, 29 - y) >= 2:  # all but the corners
                    self.assertEqual(colours(x, y)[:3], at(620 + x, 385 + y))
        for x, y in ((0, 0), (1279, 799), (619, 385), (660, 385), (620, 384), (620, 415)):
            self.assertEqual(GREEN, at(x, y), (x, y))

    def test_every_row_filter_and_depth_gives_the_same_picture(self):
        want = None
        for alpha in (True, False):
            for depth in (8, 16):
                for filters in ((0,), (1,), (2,), (3,), (4,), (4, 3, 2, 1, 0)):
                    data = png(19, 17, rough, alpha, depth, filters)
                    got = pad.decode(data)[:3]
                    want = want or got
                    self.assertEqual(want, got, (alpha, depth, filters))
        self.assertEqual([bytes(v for x in range(19) for v in rough(x, y)[:3]) for y in range(17)], want[2])

    def test_a_see_through_corner_shows_the_background_and_leaves_no_alpha(self):
        clear = {(5, 0): 0, (6, 0): 128}
        data = png(20, 20, lambda x, y: (200, 100, 50, clear.get((x, y), 255)))
        self.assertEqual(0, self.run_on(data, data, data)[0])
        *_, colour, at, _ = read(os.path.join(self.out, "mac-03-settings.png"))
        self.assertEqual(2, colour)
        self.assertEqual(GREEN, at(635, 390))
        self.assertEqual((103, 89, 54), at(636, 390))
        self.assertEqual((200, 100, 50), at(637, 390))

    def test_the_corners_are_cut_round(self):
        # The desktop behind a window's round corners, in a colour of its own.
        def window(x, y):
            across, down = min(x, 479 - x), min(y, 99 - y)
            desktop = across + down < 8
            return (255, 0, 255, 255) if desktop else (9, 9, 9, 255)
        data = png(480, 100, window)
        self.assertEqual(0, self.run_on(data, data, data)[0])
        *_, at, _ = read(os.path.join(self.out, "mac-01-connect.png"))
        for x0, y0, dx, dy in ((400, 350, 1, 1), (879, 350, -1, 1), (400, 449, 1, -1), (879, 449, -1, -1)):
            corner = {(x, y): at(x0 + dx * x, y0 + dy * y) for x in range(30) for y in range(30)}
            self.assertNotIn((255, 0, 255), corner.values())
            self.assertEqual(GREEN, corner[6, 6])
            self.assertEqual((9, 9, 9), corner[8, 8])
            self.assertEqual((9, 9, 9), corner[26, 0])
            self.assertEqual((9, 9, 9), corner[0, 26])

    def test_all_three_get_the_smallest_size_that_holds_the_largest_window(self):
        def plain(w, h):
            return png(w, h, lambda x, y: (1, 2, 3, 255))
        for tall, want in ((800, (1280, 800)), (801, (1440, 900)), (900, (1440, 900)),
                           (901, (2560, 1600)), (1601, (2880, 1800)), (1800, (2880, 1800))):
            status, said = self.run_on(plain(2, 5), plain(2, tall), plain(2, 5))
            self.assertEqual(0, status, said)
            for name in os.listdir(self.out):
                self.assertEqual(want, read(os.path.join(self.out, name))[:2], (tall, name))

    def test_the_colour_profile_is_kept_and_texts_are_not(self):
        extra = ((b"sRGB", b"\0"), (b"tEXt", b"Comment\0made up"), (b"gAMA", struct.pack(">I", 45455)))
        data = png(4, 4, colours, extra=extra)
        self.assertEqual(0, self.run_on(data, data, data)[0])
        self.assertEqual([b"IHDR", b"sRGB", b"gAMA", b"IDAT", b"IEND"],
                         read(os.path.join(self.out, "mac-02-servers.png"))[5])

    def test_refusals(self):
        good = png(4, 4, colours)
        cut = zlib.compress(b"\0" * 10)
        short = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 4, 8, 6, 0, 0, 0))
                 + chunk(b"IDAT", cut) + chunk(b"IEND", b""))
        for words, bad in (
            ("larger than the largest Mac size 2880x1800", png(1, 1801, colours)),
            ("not a PNG", b"\xff\xd8\xff\xe0 a JPEG"),
            ("a damaged PNG", good[:60] + bytes([good[60] ^ 1]) + good[61:]),
            ("a damaged PNG", good[:-12]),
            ("a damaged PNG", good[:8]),
            ("the wrong length", short),
            ("not read here", png(4, 4, colours, interlace=1)),
            ("a transparent colour", png(4, 4, colours, alpha=False, extra=((b"tRNS", bytes(6)),))),
        ):
            with self.subTest(words):
                self.refused(words, good, bad, good)
        os.remove(os.path.join(self.source, "mac-03-settings.png"))
        self.refused("mac-03-settings.png is missing", good, good)

    def test_usage(self):
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(2, pad.main(["pad"]))


if __name__ == "__main__":
    unittest.main()
