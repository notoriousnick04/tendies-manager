#!/usr/bin/env python3
"""Generate the Tendies app icon as PNGs without any third-party libraries."""
import math
import os
import struct
import zlib

SIZE = 1024


def lerp(a, b, t):
    return tuple(int(round(a[i] + (b[i] - a[i]) * t)) for i in range(3))


def clamp01(v):
    return 0.0 if v < 0.0 else 1.0 if v > 1.0 else v


def smoothstep(e0, e1, x):
    t = clamp01((x - e0) / (e1 - e0))
    return t * t * (3 - 2 * t)


def rounded_rect_coverage(x, y, cx, cy, w, h, r):
    """Signed-distance coverage for an anti-aliased rounded rectangle."""
    dx = abs(x - cx) - (w / 2 - r)
    dy = abs(y - cy) - (h / 2 - r)
    outside = math.hypot(max(dx, 0.0), max(dy, 0.0))
    inside = min(max(dx, dy), 0.0)
    dist = outside + inside - r
    return clamp01(0.5 - dist)


def circle_coverage(x, y, cx, cy, radius):
    dist = math.hypot(x - cx, y - cy) - radius
    return clamp01(0.5 - dist)


def blend(dst, src, alpha):
    return tuple(int(round(dst[i] * (1 - alpha) + src[i] * alpha)) for i in range(3))


def build_icon():
    # Precompute the full-resolution icon as RGB rows.
    bg_top = (22, 24, 34)
    bg_bottom = (9, 10, 15)
    amber = (255, 176, 78)
    coral = (255, 105, 92)
    magenta = (168, 66, 148)
    violet = (62, 44, 128)
    deep = (20, 16, 48)

    rows = []
    for py in range(SIZE):
        y = py + 0.5
        row = bytearray()
        for px in range(SIZE):
            x = px + 0.5
            # Diagonal dark background gradient.
            t = clamp01((x / SIZE * 0.35 + y / SIZE * 0.65))
            col = lerp(bg_top, bg_bottom, t)

            # Soft glow behind the cards.
            glow = clamp01(1.0 - math.hypot(x - SIZE * 0.5, y - SIZE * 0.48) / (SIZE * 0.62))
            col = blend(col, (64, 40, 80), glow * glow * 0.55)

            # Back card (tilted corner peeking out to the upper right).
            cov = rounded_rect_coverage(x, y, SIZE * 0.585, SIZE * 0.43, SIZE * 0.46, SIZE * 0.68, SIZE * 0.11)
            if cov > 0:
                col = blend(col, (255, 214, 138), cov * 0.92)

            # Middle card (slightly offset, deeper amber).
            cov = rounded_rect_coverage(x, y, SIZE * 0.545, SIZE * 0.455, SIZE * 0.48, SIZE * 0.70, SIZE * 0.115)
            if cov > 0:
                col = blend(col, (243, 146, 84), cov * 0.96)

            # Front wallpaper card.
            card_cx, card_cy = SIZE * 0.50, SIZE * 0.50
            card_w, card_h, card_r = SIZE * 0.50, SIZE * 0.72, SIZE * 0.115
            cov = rounded_rect_coverage(x, y, card_cx, card_cy, card_w, card_h, card_r)
            if cov > 0:
                # Card interior: a sunset gradient clipped to the card.
                card_top = card_cy - card_h / 2
                card_bottom = card_cy + card_h / 2
                ct = clamp01((y - card_top) / (card_bottom - card_top))
                if ct < 0.35:
                    inner = lerp(amber, coral, ct / 0.35)
                elif ct < 0.68:
                    inner = lerp(coral, magenta, (ct - 0.35) / 0.33)
                elif ct < 0.86:
                    inner = lerp(magenta, violet, (ct - 0.68) / 0.18)
                else:
                    inner = lerp(violet, deep, (ct - 0.86) / 0.14)

                # Sun.
                sun = circle_coverage(x, y, card_cx, card_cy - SIZE * 0.035, SIZE * 0.105)
                if sun > 0:
                    inner = blend(inner, (255, 242, 196), sun * 0.97)

                # Horizon stripes (retro sunset cutouts).
                for i, (off, hgt) in enumerate([(0.045, 0.012), (0.075, 0.020), (0.112, 0.030)]):
                    y0 = card_cy + SIZE * off
                    if y0 < y < y0 + SIZE * hgt:
                        inner = blend(inner, lerp(magenta, violet, ct), 0.92)

                # Ground silhouette.
                if y > card_cy + SIZE * 0.185:
                    gt = clamp01((y - (card_cy + SIZE * 0.185)) / (SIZE * 0.18))
                    inner = blend(inner, lerp((30, 18, 58), (12, 8, 26), gt), 0.94)

                # Subtle top highlight on the card.
                edge = rounded_rect_coverage(x, y, card_cx, card_cy - 2, card_w, card_h, card_r)
                highlight = clamp01((edge - cov) * 6.0) if edge > cov else 0.0
                inner = blend(inner, (255, 255, 255), min(highlight, 0.35))

                col = blend(col, inner, cov)

            row += bytes(col)
        rows.append(bytes(row))
    return rows


def write_png(path, width, height, rows):
    raw = b"".join(b"\x00" + bytes(r) for r in rows)

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def downscale(rows, out_size):
    """Area-average downscale RGB rows to out_size x out_size."""
    src = len(rows)
    out = []
    scale = src / out_size
    for oy in range(out_size):
        sy0 = int(oy * scale)
        sy1 = max(sy0 + 1, int((oy + 1) * scale))
        sy1 = min(sy1, src)
        row = bytearray()
        for ox in range(out_size):
            sx0 = int(ox * scale)
            sx1 = max(sx0 + 1, int((ox + 1) * scale))
            sx1 = min(sx1, src)
            r = g = b = n = 0
            for yy in range(sy0, sy1):
                line = rows[yy]
                for xx in range(sx0, sx1):
                    r += line[xx * 3]
                    g += line[xx * 3 + 1]
                    b += line[xx * 3 + 2]
                    n += 1
            row += bytes((r // n, g // n, b // n))
        out.append(bytes(row))
    return out


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    res = os.path.join(os.path.dirname(here), "Resources")
    os.makedirs(res, exist_ok=True)

    full = build_icon()
    write_png(os.path.join(res, "AppIcon1024.png"), SIZE, SIZE, full)
    for name, size in (("AppIcon60x60@2x.png", 120), ("AppIcon60x60@3x.png", 180)):
        write_png(os.path.join(res, name), size, size, downscale(full, size))
    print("icons written to", res)


if __name__ == "__main__":
    main()
