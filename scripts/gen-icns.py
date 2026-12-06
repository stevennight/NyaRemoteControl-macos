#!/usr/bin/env python3
"""Generate macOS AppIcon.icns matching common/scripts/gen-icons.py
(pink -> orange diagonal gradient rounded square + white cat-ear monitor & cursor)
with standard macOS Dock icon safe-area margin (~9%).
"""

import os
import shutil
import struct
import subprocess
import tempfile
import zlib

RED = ((0xE8, 0x57, 0x7A), (0xF5, 0x9E, 0x6B))
VIEW0, VIEW1 = 20.0, 88.0

EARS = [[(36, 38), (41, 27), (47, 38)], [(61, 38), (67, 27), (72, 38)]]
STAND = [(48, 68), (60, 68), (62, 76), (46, 76)]
CURSOR = [(50, 44), (50, 58), (53.5, 54.5), (56, 60), (58.5, 59), (56, 53.5), (61, 53.5)]

ICONSET_SPECS = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]


def inside_rounded(x, y, size, r):
    cx = min(max(x, r), size - r)
    cy = min(max(y, r), size - r)
    return (x - cx) ** 2 + (y - cy) ** 2 <= r * r


def inside_poly(x, y, pts):
    n = len(pts)
    c = False
    j = n - 1
    for i in range(n):
        xi, yi = pts[i]
        xj, yj = pts[j]
        if (yi > y) != (yj > y) and x < (xj - xi) * (y - yi) / (yj - yi) + xi:
            c = not c
        j = i
    return c


def in_round_rect(x, y, x0, y0, x1, y1, r):
    if not (x0 <= x <= x1 and y0 <= y <= y1):
        return False
    cx = min(max(x, x0 + r), x1 - r)
    cy = min(max(y, y0 + r), y1 - r)
    return (x - cx) ** 2 + (y - cy) ** 2 <= r * r


def is_mark(u, v):
    if inside_poly(u, v, CURSOR):
        return True
    if 34 <= u <= 74 and 40 <= v <= 62:
        return False
    return (
        in_round_rect(u, v, 28, 36, 80, 68, 4)
        or any(inside_poly(u, v, e) for e in EARS)
        or inside_poly(u, v, STAND)
        or (42 <= u <= 66 and 76 <= v <= 79)
    )


def render_png(size, c0, c1):
    # Use 2x supersampling for >=512px (fast & crisp) and 4x for smaller sizes.
    ss_factor = 2 if size >= 512 else 4
    ss = size * ss_factor
    # Standard macOS icon inset (~9% per side -> 82% icon body)
    inset = 0.09 * ss
    body = ss - 2.0 * inset
    radius = 0.225 * body
    scale = (VIEW1 - VIEW0) / body
    n = ss_factor * ss_factor

    raw_rows = bytearray()
    for py in range(size):
        raw_rows.append(0)
        for px in range(size):
            r_acc = g_acc = b_acc = a_acc = 0.0
            for sy in range(ss_factor):
                y = py * ss_factor + sy + 0.5 - inset
                if y < 0 or y > body:
                    continue
                for sx in range(ss_factor):
                    x = px * ss_factor + sx + 0.5 - inset
                    if x < 0 or x > body:
                        continue
                    if not inside_rounded(x, y, body, radius):
                        continue
                    if is_mark(VIEW0 + x * scale, VIEW0 + y * scale):
                        r_acc += 255.0
                        g_acc += 255.0
                        b_acc += 255.0
                    else:
                        t = (x + y) / (2.0 * body)
                        r_acc += c0[0] + (c1[0] - c0[0]) * t
                        g_acc += c0[1] + (c1[1] - c0[1]) * t
                        b_acc += c0[2] + (c1[2] - c0[2]) * t
                    a_acc += 1.0
            if a_acc > 0:
                raw_rows.append(round(r_acc / a_acc))
                raw_rows.append(round(g_acc / a_acc))
                raw_rows.append(round(b_acc / a_acc))
                raw_rows.append(round(255.0 * a_acc / n))
            else:
                raw_rows.extend((0, 0, 0, 0))

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw_rows), 9)) + chunk(b"IEND", b"")


def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out_dir = os.path.join(root, "macos", "Resources")
    os.makedirs(out_dir, exist_ok=True)
    out_icns = os.path.join(out_dir, "AppIcon.icns")

    tmp = tempfile.mkdtemp(prefix="nya-iconset-")
    iconset = os.path.join(tmp, "AppIcon.iconset")
    os.makedirs(iconset)
    try:
        cache = {}
        for fname, sz in ICONSET_SPECS:
            if sz not in cache:
                print(f"Rendering {sz}x{sz}...")
                cache[sz] = render_png(sz, RED[0], RED[1])
            with open(os.path.join(iconset, fname), "wb") as f:
                f.write(cache[sz])
        subprocess.run(["iconutil", "-c", "icns", iconset, "-o", out_icns], check=True)
        print("Wrote", out_icns)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
