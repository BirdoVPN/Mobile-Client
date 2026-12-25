#!/usr/bin/env python3
"""Put the Mac window captures onto a canvas of a size App Store Connect takes.

Usage: pad_mac_screenshots.py SCREENSHOTS_DIR OUT_DIR

The macOS UI test captures the app's own window, not the display, and a Mac
store screenshot must be 1280x800, 1440x900, 2560x1600 or 2880x1800 pixels
without an alpha channel. So the window is centred, at its own size, on one
plain colour. Nothing is scaled. Its corners are cut round, because an opaque
capture shows the desktop behind the window's own round corners.

SCREENSHOTS_DIR is where scripts/extract_mac_screenshots.py wrote
mac-<name>.png. The three pictures of the store page (STORE) go to OUT_DIR
under the same names; 00-launch is evidence that the app started, not a store
picture. All three get the same canvas, the smallest that holds the largest
window. Exits 1 when a picture is missing, is not a PNG this can read, or does
not fit the largest canvas.

Standard library only: nothing is installed on the runner for it.
scripts/tests/pad_mac_screenshots_test.py runs this on made-up pictures in the
Android CI "Lint Check" job.
"""
import math
import os
import struct
import sys
import zlib

STORE = ("mac-01-connect.png", "mac-02-servers.png", "mac-03-settings.png")

# Apple's four Mac sizes, smallest first.
SIZES = ((1280, 800), (1440, 900), (2560, 1600), (2880, 1800))

# The app's own deep emerald (Gradients.connectIdle), so that the near-black
# window stands out from it.
BACKGROUND = (0x06, 0x4E, 0x3B)

# Corner radius as a part of the window's width: 26 of its 480 points
# (BirdoVPNApp's default size), meant to be at least what macOS draws. Taken
# from the width, it is right on a Retina display too.
CORNER = 26 / 480

SIGNATURE = b"\x89PNG\r\n\x1a\n"

# What says how the colours are meant. Everything else (texts, dates) goes.
COLOUR_CHUNKS = (b"cICP", b"iCCP", b"sRGB", b"gAMA", b"cHRM")


def read_chunks(data):
    if data[:8] != SIGNATURE:
        raise ValueError("not a PNG")
    at = 8
    while at + 12 <= len(data):
        length = struct.unpack(">I", data[at:at + 4])[0]
        kind, body = data[at + 4:at + 8], data[at + 8:at + 8 + length]
        check = data[at + 8 + length:at + 12 + length]
        if len(check) != 4 or struct.unpack(">I", check)[0] != zlib.crc32(kind + body):
            raise ValueError("a damaged PNG")
        yield kind, body
        at += 12 + length


def unfilter(kind, line, above, step):
    """Undoes one row's PNG filter. `step` is the number of bytes in a pixel."""
    if kind == 0:
        return line
    if kind == 1:
        for i in range(step, len(line)):
            line[i] = (line[i] + line[i - step]) & 255
    elif kind == 2:
        for i, up in enumerate(above):
            line[i] = (line[i] + up) & 255
    elif kind == 3:
        for i, up in enumerate(above):
            left = line[i - step] if i >= step else 0
            line[i] = (line[i] + (left + up) // 2) & 255
    elif kind == 4:
        for i, up in enumerate(above):
            left, corner = (line[i - step], above[i - step]) if i >= step else (0, 0)
            guess = left + up - corner
            a, b, c = abs(guess - left), abs(guess - up), abs(guess - corner)
            line[i] = (line[i] + (left if a <= b and a <= c else up if b <= c else corner)) & 255
    else:
        raise ValueError("an unknown PNG filter")
    return line


def blend(row, x, alpha):
    """Lets BACKGROUND through pixel `x` of an RGB row; 255 leaves it as it is."""
    for s, ground in enumerate(BACKGROUND, 3 * x):
        row[s] = (row[s] * alpha + ground * (255 - alpha) + 127) // 255


def round_corners(width, height, rows):
    radius = round(width * CORNER)
    for y in range(min(radius, height)):
        for x in range(min(radius, width)):
            # How much of this pixel lies inside the quarter circle.
            inside = radius + 0.5 - math.hypot(radius - x - 0.5, radius - y - 0.5)
            if inside < 1:
                for row in (rows[y], rows[height - 1 - y]):
                    blend(row, x, round(255 * max(inside, 0)))
                    blend(row, width - 1 - x, round(255 * max(inside, 0)))


def decode(data):
    """(width, height, rows of 8-bit RGB on BACKGROUND, the colour chunks)."""
    chunks = list(read_chunks(data))
    if not chunks or chunks[0][0] != b"IHDR" or chunks[-1][0] != b"IEND":
        raise ValueError("a damaged PNG")
    width, height, depth, colour, _, _, interlace = struct.unpack(">IIBBBBB", chunks[0][1])
    if depth not in (8, 16) or colour not in (2, 6) or interlace:
        raise ValueError("a PNG of a kind not read here (depth %d, colour type %d, interlace %d)"
                         % (depth, colour, interlace))
    if any(kind == b"tRNS" for kind, _ in chunks):
        raise ValueError("a PNG with a transparent colour, which is not read here")
    samples, size = (4 if colour == 6 else 3), depth // 8
    step = samples * size
    raw = zlib.decompress(b"".join(body for kind, body in chunks if kind == b"IDAT"))
    if len(raw) != height * (1 + width * step):
        raise ValueError("a PNG whose picture data has the wrong length")

    rows, above = [], bytearray(width * step)
    for y in range(height):
        start = y * (1 + width * step)
        above = unfilter(raw[start], bytearray(raw[start + 1:start + 1 + width * step]), above, step)
        # The first byte of a 16-bit sample is its 8-bit value.
        row = bytearray(width * 3)
        for s in range(3):
            row[s::3] = above[s * size::step]
        if samples == 4:
            alpha = above[3 * size::step]
            if alpha.count(255) != width:
                for x, a in enumerate(alpha):
                    if a != 255:
                        blend(row, x, a)
        rows.append(row)
    return width, height, rows, [c for c in chunks if c[0] in COLOUR_CHUNKS]


def canvas_for(windows):
    """The smallest of SIZES that holds every (width, height)."""
    for width, height in SIZES:
        if all(w <= width and h <= height for w, h in windows):
            return width, height
    raise ValueError("a window of %s pixels, larger than the largest Mac size %dx%d"
                     % (" and ".join("%dx%d" % w for w in sorted(set(windows))), *SIZES[-1]))


def encode(canvas, picture):
    """The picture in the middle of the canvas, as an 8-bit RGB PNG."""
    (width, height), (w, h, rows, colours) = canvas, picture
    left, top = (width - w) // 2, (height - h) // 2
    plain = bytes(BACKGROUND)
    empty = b"\0" + plain * width
    before, after = b"\0" + plain * left, plain * (width - w - left)
    raw = empty * top + b"".join(before + row + after for row in rows) + empty * (height - h - top)

    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))

    return (SIGNATURE + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + b"".join(chunk(kind, body) for kind, body in colours)
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


def main(argv):
    if len(argv) != 3:
        print("usage: pad_mac_screenshots.py SCREENSHOTS_DIR OUT_DIR", file=sys.stderr)
        return 2
    source, out = argv[1], argv[2]
    pictures = {}
    for name in STORE:
        try:
            with open(os.path.join(source, name), "rb") as f:
                pictures[name] = decode(f.read())
        except FileNotFoundError:
            print("::error::%s is missing, so the store pictures are not complete" % name)
            return 1
        except (ValueError, struct.error, zlib.error) as e:
            print("::error::%s: %s" % (name, e))
            return 1
    try:
        canvas = canvas_for([picture[:2] for picture in pictures.values()])
    except ValueError as e:
        print("::error::%s" % e)
        return 1
    os.makedirs(out, exist_ok=True)
    for name, picture in pictures.items():
        round_corners(*picture[:3])
        with open(os.path.join(out, name), "wb") as f:
            f.write(encode(canvas, picture))
        print("%s: window %dx%d on %dx%d, no alpha" % ((name,) + picture[:2] + canvas))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
