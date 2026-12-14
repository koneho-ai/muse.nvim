#!/usr/bin/env python3
"""Koneho avatar v2 — same character, redrawn for the terminal.

v1 was a standing bunny on six long thin legs (44% of its height).
Downscaled to 24x15 terminal cells those legs became dotted 1-pixel
lines and the body read as a mushroom. v2 is a SITTING bunny:

- ears wider (6-7px) and taller, orange inner kept
- body a big round blob, no legs at all — two solid oval feet at the
  bottom form a stable base that survives downscaling
- face bigger: 3x3 eyes with a white sparkle, a larger pink nose,
  a clear smile, a wider white muzzle
- same 48x58 grid and palette as v1, so lua/muse/avatar.lua and the
  panel need no changes; only lua/muse/sprite.lua is regenerated.

Outputs: lua/muse/sprite.lua, design/sprite-v2-contact-sheet.png,
design/sprite-v2-terminal-preview.png (the exact 24x15 half-block
render the panel will show).
"""
import json
import os
import re
import sys

from PIL import Image, ImageDraw

W, H = 48, 58
TOP = 2
GROUND = H - 1

PALETTE = {
    ".": None,
    "o": "#57504a",
    "e": "#8d857a",
    "L": "#f4f1ec",
    "F": "#e4dfd7",
    "S": "#c9c2b8",
    "D": "#a79e90",
    "W": "#fdfbf7",
    "r": "#f26d21",
    "R": "#cf4e12",
    "p": "#f6aebe",
    "P": "#e5839a",
    "k": "#2a2521",
    "m": "#7a7268",
    "M": "#4a4038",
    "z": "#93a7bd",
}
ORDER = [".", "o", "e", "L", "F", "S", "D", "W", "r", "R", "p", "P", "k", "m", "M", "z"]
PALETTE_LIST = [PALETTE[c] for c in ORDER]

BODY_CX, BODY_CY, BODY_RX, BODY_RY = 23.5, 33, 14, 13
EAR_L, EAR_R = 17, 30
EYE_L, EYE_R, EYE_Y = 18, 27, 28


def new_grid():
    return [["."] * W for _ in range(H)]


def px(g, x, y, c):
    if 0 <= x < W and 0 <= y < H:
        g[y][x] = c


def ellipse(g, cx, cy, rx, ry, fill_fn):
    for y in range(H):
        for x in range(W):
            dx, dy = (x - cx) / rx, (y - cy) / ry
            d2 = dx * dx + dy * dy
            if d2 <= 1.0:
                px(g, x, y, fill_fn(x, y, dx, dy, d2))


def is_filled(g, x, y):
    return 0 <= x < W and 0 <= y < H and g[y][x] != "."


def clone(g):
    return [row[:] for row in g]


def draw_ear(g, cx):
    """Wider ear than v1: 6-7px across, rounded tip, orange inner."""
    # 21 rows: TOP..TOP+20, so the ear bottoms overlap the body top (y=20)
    profile = [3, 4, 5, 6, 7, 7, 7, 7, 7, 7, 7, 7, 7, 6, 6, 5, 5, 5, 5, 5, 4]
    for j, wdt in enumerate(profile):
        y = TOP + j
        x0 = cx - wdt // 2
        for i in range(wdt):
            edge = i == 0 or i == wdt - 1
            px(g, x0 + i, y, "e" if edge else "F")
        if j >= 4:
            iw = wdt - 2
            ix0 = cx - iw // 2
            for i in range(iw):
                px(g, ix0 + i, y, "R" if j >= 14 else "r")


def body_fill(x, y, dx, dy, d2):
    if d2 < 0.30 and dx < -0.05 and dy < -0.05:
        return "L"
    if dy > 0.88:
        return "D"
    if d2 > 0.62 and (dy > 0.55 or dx > 0.66):
        return "S"
    return "F"


def draw_body(g):
    ellipse(g, BODY_CX, BODY_CY, BODY_RX, BODY_RY, body_fill)
    snap = [row[:] for row in g]
    for y in range(H):
        for x in range(W):
            if snap[y][x] == ".":
                continue
            if 20 <= y <= 48 and 8 <= x <= 40:
                for nx, ny in ((x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)):
                    if not is_filled(snap, nx, ny):
                        px(g, x, y, "o" if (ny > y or nx > x) else "e")
                        break


def draw_feet(g):
    """Two solid oval feet — the base. No thin legs."""
    def foot_fill(x, y, dx, dy, d2):
        if dy > 0.6:
            return "D"
        if d2 > 0.7 and dy > 0.3:
            return "S"
        return "F"
    ellipse(g, 15, 50, 7, 5, foot_fill)
    ellipse(g, 32, 50, 7, 5, foot_fill)
    # toe lines
    for cx in (15, 32):
        for dx in (-2, 1):
            for dy in range(3):
                px(g, cx + dx, 50 + dy, "m")


def draw_tail(g):
    ellipse(g, 38, 40, 3.5, 3.5, lambda x, y, dx, dy, d2: "L" if d2 < 0.4 else "F")


def draw_muzzle(g):
    def fill(x, y, dx, dy, d2):
        if d2 > 0.82:
            return "F"
        return "W"
    ellipse(g, BODY_CX, 37, 7.5, 6.5, fill)


def draw_eyes_open(g, dy=0):
    # 3 wide x 4 tall, starting on an even row (the renderer only samples
    # even sprite rows), so the eyes survive the 2x downscale as dots,
    # not as a horizontal bar.
    for ex in (EYE_L, EYE_R):
        for j in range(4):
            for i in range(3):
                if j == 3 and i in (0, 2):
                    continue
                px(g, ex + i, EYE_Y + dy + j, "k")
        px(g, ex, EYE_Y + dy, "W")  # sparkle


def draw_eyes_closed(g):
    for ex in (EYE_L, EYE_R):
        for i in range(3):
            px(g, ex + i, EYE_Y + 1, "m")


def draw_nose(g):
    heart = [
        "pp..pp",
        "pppppp",
        "pppppp",
        ".pppp.",
        "..pp..",
    ]
    for j, row in enumerate(heart):
        for i, c in enumerate(row):
            if c != ".":
                px(g, 21 + i, 38 + j, "P" if (j == 0 and i in (0, 5)) else "p")


def draw_smile(g):
    pts = [(19, 44), (20, 45), (21, 46), (22, 46), (23, 46), (24, 46),
           (25, 46), (26, 46), (27, 45), (28, 44)]
    for x, y in pts:
        px(g, x, y, "m")
    px(g, 23, 47, "m")
    px(g, 24, 47, "m")


def build_base():
    g = new_grid()
    draw_tail(g)
    draw_ear(g, EAR_L)
    draw_ear(g, EAR_R)
    draw_body(g)
    draw_feet(g)
    draw_muzzle(g)
    draw_eyes_open(g)
    draw_nose(g)
    draw_smile(g)
    return g


def clear_mouth(g):
    for y in range(43, 48):
        for x in range(18, 30):
            if g[y][x] == "m":
                g[y][x] = "W"


def frame_blink(base):
    g = clone(base)
    # erase open eyes, draw closed lines
    for ex in (EYE_L, EYE_R):
        for j in range(4):
            for i in range(3):
                if g[EYE_Y + j][ex + i] == "k":
                    g[EYE_Y + j][ex + i] = "W"
    draw_eyes_closed(g)
    return g


def frame_talk(base, size):
    g = clone(base)
    clear_mouth(g)
    if size == 1:
        patch = [".MM.", "MMMM", ".MM."]
        ox, oy = 22, 44
    else:
        patch = [".MMM.", "MMMMM", "MMMMM", ".MMM."]
        ox, oy = 21, 43
    for j, row in enumerate(patch):
        for i, c in enumerate(row):
            if c != ".":
                px(g, ox + i, oy + j, c)
    return g


def frame_think(base, dots):
    g = clone(base)
    for ex in (EYE_L, EYE_R):
        for j in range(4):
            for i in range(3):
                if g[EYE_Y + j][ex + i] == "k":
                    g[EYE_Y + j][ex + i] = "W"
        px(g, ex, EYE_Y - 1, "k"); px(g, ex + 1, EYE_Y - 1, "k")
        px(g, ex + 2, EYE_Y - 1, "W")
    spots = [(36, 6), (39, 4), (42, 2)]
    for i in range(dots):
        x, y = spots[i]
        r = 1 if i < 2 else 2
        for dy in range(-r, r + 1):
            for dx in range(-r, r + 1):
                if dx * dx + dy * dy <= r * r:
                    px(g, x + dx, y + dy, "S" if i < 2 else "F")
    return g


def frame_breathe(base):
    g = clone(base)
    for y in range(40, 48):
        for x in range(W):
            if g[y][x] == "D":
                g[y][x] = "S"
    return g


def frame_listen(base):
    g = clone(base)
    for cx in (EAR_L, EAR_R):
        px(g, cx - 1, TOP - 1, "e"); px(g, cx, TOP - 1, "F"); px(g, cx + 1, TOP - 1, "e")
    return g


FRAMES_WANT = ["base", "breathe", "blink", "talk1", "talk2", "think1", "think2", "listen", "sleep0"]


def build_frames():
    base = build_base()
    frames = {
        "base": base,
        "breathe": frame_breathe(base),
        "blink": frame_blink(base),
        "talk1": frame_talk(base, 1),
        "talk2": frame_talk(base, 2),
        "think1": frame_think(base, 1),
        "think2": frame_think(base, 2),
        "listen": frame_listen(base),
        "sleep0": frame_blink(base),
    }
    return frames


def grid_to_rows(g):
    # rows are palette-index digits in hex, like pixels.js
    rows = []
    for row in g:
        rows.append("".join(f"{ORDER.index(c):x}" for c in row))
    return rows


def write_lua(frames, repo):
    out = []
    out.append("-- Koneho avatar v2 — sitting bunny, redrawn for the terminal.")
    out.append("-- Generated by tools/sprite/build_sprite_v2.py from the v1 sprite.")
    out.append("-- 48x58 grid, palette indices 0-15 (0 = transparent). Do not edit by hand.")
    out.append("local M = {}")
    out.append(f"M.width = {W}")
    out.append(f"M.height = {H}")
    out.append("M.palette = {")
    for c in PALETTE_LIST:
        out.append(f"  {json.dumps(c)},")
    out.append("}")
    out.append("M.frames = {}")
    for name in FRAMES_WANT:
        out.append(f"M.frames.{name} = {{")
        for row in grid_to_rows(frames[name]):
            out.append(f'  "{row}",')
        out.append("}")
    out.append("return M")
    path = os.path.join(repo, "lua", "muse", "sprite.lua")
    with open(path, "w") as f:
        f.write("\n".join(out) + "\n")
    print("wrote", path)


def render_png(frames, repo):
    """Contact sheet (full sprite) + terminal preview (24x15 half-block)."""
    scale = 8
    names = list(frames)
    sheet = Image.new("RGB", (W * scale * 4, H * scale * 3), (30, 30, 30))
    d = ImageDraw.Draw(sheet)
    for i, name in enumerate(names):
        ox, oy = (i % 4) * W * scale, (i // 4) * H * scale
        for y, row in enumerate(frames[name]):
            for x, c in enumerate(row):
                col = PALETTE[c]
                if col:
                    d.rectangle([ox + x * scale, oy + y * scale,
                                 ox + (x + 1) * scale - 1, oy + (y + 1) * scale - 1],
                                fill=col)
        d.text((ox + 4, oy + 4), name, fill="#ffffff")
    design = os.path.join(repo, "design")
    os.makedirs(design, exist_ok=True)
    sheet.save(os.path.join(design, "sprite-v2-contact-sheet.png"))
    print("wrote design/sprite-v2-contact-sheet.png")

    # Terminal preview: downscale 2x, half-block pairs, like avatar.lua.
    cell = 24
    pw, ph = 24, 15
    prev = Image.new("RGB", (pw * cell, ph * cell), (17, 17, 17))
    d = ImageDraw.Draw(prev)
    frame = frames["base"]
    for cy in range(ph):
        for cx in range(pw):
            top = frame[cy * 4][cx * 2] if cy * 4 < H else "."
            bot = frame[cy * 4 + 2][cx * 2] if cy * 4 + 2 < H else "."
            top_c, bot_c = PALETTE[top], PALETTE[bot]
            x0, y0 = cx * cell, cy * cell
            if top_c:
                d.rectangle([x0, y0, x0 + cell - 1, y0 + cell // 2 - 1], fill=top_c)
            if bot_c:
                d.rectangle([x0, y0 + cell // 2, x0 + cell - 1, y0 + cell - 1], fill=bot_c)
    prev.save(os.path.join(design, "sprite-v2-terminal-preview.png"))
    print("wrote design/sprite-v2-terminal-preview.png")


if __name__ == "__main__":
    repo = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    frames = build_frames()
    write_lua(frames, repo)
    render_png(frames, repo)
