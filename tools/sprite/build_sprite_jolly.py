#!/usr/bin/env python3
"""Build the Jolly avatar sprite for muse.nvim from the SDK's jollybot.gif.

Jolly is Muse's default avatar (esp32/avatar/jollybot.gif, 320x320, 75 frames
at 40ms). The GIF is pixel art on a 5-pixel grid; this samples it the same
way the SDK's tools/gen_happy_anim.py does (crop 4,0, 56x59 art pixels) and
emits lua/muse/sprite.lua with:

  M.width = 56, M.height = 59, M.palette (23 colours, [1] = black/transparent)
  M.frames = named single frames, encoded one base36 char per art pixel
  M.states = per-mode animation loops (frame-name lists)

The GIF itself is one happy loop, so the states are built from its frame
ranges plus small procedural overlays (thought dots, Zzz, X eyes):

  idle      frames 0-12 + 52-74: arms down, eyes open, bounce + blink
  listening frames 54-64: arms slightly out, eyes open, attentive
  thinking  frame 60 + purple dots appearing one by one above the head
  speaking  happy mouth-open frames (20,24,28,32) alternating with idle (0)
  happy     frames 13-52: arms up, happy closed eyes, pink hearts
  sleeping  blink frames 68-71 + Zzz appearing above the head
  error     frame 60 with X eyes and a flat mouth

Geometry in the 56x59 art grid (measured from frame 0): hood top y=8,
eyes y=24-27 at x=21-24 and 31-34, mouth y=30-31 at x=26-29, feet y=55-58.
The terminal renderer samples even rows only, so features at least 3-4 art
pixels tall survive the 2x downscale to 28x15 cells.

The old Koneho v2 sprite is kept as lua/muse/sprite_koneho.lua.
"""
import os
import sys
from PIL import Image, ImageDraw, ImageFont

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
GIF = os.path.expanduser("~/workspace/gadgets/muse-gadget-sdk/esp32/avatar/jollybot.gif")
GRID, CX, CY, W, H = 5, 4, 0, 56, 59
B36 = "0123456789abcdefghijklmnopqrstuvwxyz"
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"

PURPLE = (164, 125, 255)   # sparkle purple, for dots / Zzz
DARK = (16, 12, 8)         # eye black
FACE = (246, 222, 189)     # face beige, for erasing the smile


def sample_frames():
    gif = Image.open(GIF)
    assert gif.n_frames == 75, gif.n_frames
    frames, palette = [], {}
    for i in range(gif.n_frames):
        gif.seek(i)
        px = gif.convert("RGB").load()
        grid = []
        for y in range(H):
            row = []
            for x in range(W):
                c = px[(CX + x) * GRID, (CY + y) * GRID]
                if c not in palette:
                    palette[c] = len(palette)
                row.append(palette[c])
            grid.append(row)
        frames.append(grid)
    return frames, list(palette.keys())


def idx(palette, colour):
    return palette.index(colour)


def clone(grid):
    return [row[:] for row in grid]


def draw_dot(grid, palette, x, y):
    p = idx(palette, PURPLE)
    for dy in (0, 1):
        for dx in (0, 1):
            grid[y + dy][x + dx] = p


def draw_z(grid, palette, x, y):
    p = idx(palette, PURPLE)
    # 3x3 "z": top bar, diagonal, bottom bar
    for dx in range(3):
        grid[y][x + dx] = p
        grid[y + 2][x + dx] = p
    grid[y + 1][x + 1] = p
    grid[y + 1][x + 2] = p


def draw_x_eye(grid, palette, x0, y0):
    p = idx(palette, DARK)
    for d in range(4):
        grid[y0 + d][x0 + d] = p
        grid[y0 + d][x0 + 3 - d] = p


def build(frames, palette):
    named = {}  # name -> grid

    def use(src, name=None):
        name = name or f"f{src}"
        if name not in named:
            named[name] = frames[src]
        return name

    states = {
        "idle": [use(i) for i in (0, 4, 8, 54, 58, 62, 66, 68, 70, 72)],
        "listening": [use(i) for i in (54, 56, 58, 60, 62, 64)],
        "speaking": [use(i) for i in (20, 0, 24, 0, 28, 0, 32, 0)],
        "happy": [use(i) for i in (13, 18, 24, 30, 36, 42, 48, 52)],
    }

    # thinking: frame 60, purple dots appearing above the head (top-right
    # is empty in idle frames; clear it first so no stray sparkle shows).
    think = []
    for n_dots in range(4):
        g = clone(frames[60])
        for y in range(0, 10):
            for x in range(44, 56):
                g[y][x] = 0
        for k, (dx, dy) in enumerate(((46, 6), (49, 3), (52, 1))):
            if k < n_dots:
                draw_dot(g, palette, dx, dy)
        name = f"think{n_dots}"
        named[name] = g
        think.append(name)
    states["thinking"] = [think[0], think[1], think[2], think[3], think[2], think[1]]

    # sleeping: blink frame 68, Zzz appearing above the head.
    sleep = []
    for n_z in range(4):
        g = clone(frames[68])
        for y in range(0, 12):
            for x in range(44, 56):
                g[y][x] = 0
        for k, (dx, dy) in enumerate(((46, 8), (49, 5), (52, 2))):
            if k < n_z:
                draw_z(g, palette, dx, dy)
        name = f"sleep{n_z}"
        named[name] = g
        sleep.append(name)
    states["sleeping"] = [sleep[0], sleep[1], sleep[2], sleep[3], sleep[2], sleep[1]]

    # error: frame 60 with X eyes and a flat mouth. The eyes are solid
    # dark blocks, so clear them to face colour first or the X is invisible.
    g = clone(frames[60])
    face_idx = idx(palette, FACE)
    for y in range(24, 28):
        for x in list(range(21, 25)) + list(range(31, 35)):
            g[y][x] = face_idx
    draw_x_eye(g, palette, 21, 24)
    draw_x_eye(g, palette, 31, 24)
    for y in (29, 30, 31):
        for x in range(25, 31):
            g[y][x] = face_idx
    dark = idx(palette, DARK)
    for x in range(25, 31):
        g[31][x] = dark
    named["error"] = g
    states["error"] = ["error"]

    return named, states


def encode(grid):
    return ["".join(B36[v] for v in row) for row in grid]


def write_lua(named, states, palette, repo):
    def pal_lua(c):
        if c == (0, 0, 0):
            return "null"
        return '"#%02x%02x%02x"' % c

    lines = [
        "-- Jolly avatar for muse.nvim, generated by tools/sprite/build_sprite_jolly.py",
        "-- Source: muse-gadget-sdk esp32/avatar/jollybot.gif (Meta, default Muse avatar).",
        "-- 56x59 art pixels, 23 colours, one base36 char per pixel. Palette [1] is",
        "-- black/transparent. States are animation loops of frame names.",
        "local M = {}",
        "",
        "M.width = 56",
        "M.height = 59",
        "",
        "M.palette = { " + ", ".join(pal_lua(c) for c in palette) + " }",
        "",
        "M.frames = {",
    ]
    for name in sorted(named):
        lines.append(f"  {name} = {{")
        for row in encode(named[name]):
            lines.append(f'    "{row}",')
        lines.append("  },")
    lines.append("}")
    lines.append("")
    lines.append("M.states = {")
    for state in ("idle", "listening", "thinking", "speaking", "happy", "sleeping", "error"):
        seq = ", ".join(f'"{f}"' for f in states[state])
        lines.append(f"  {state} = {{ {seq} }},")
    lines.append("}")
    lines.append("")
    lines.append("return M")
    path = os.path.join(repo, "lua", "muse", "sprite.lua")
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")
    print("wrote", path, f"({len(named)} frames, {len(palette)} colours)")


def render_png(named, states, palette, repo):
    # Contact sheet: first frame of each state, full art-pixel scale.
    out = os.path.join(repo, "design", "sprite-jolly-states.png")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    cols, scale = len(states), 4
    img = Image.new("RGB", (cols * W * scale + (cols - 1) * 12, H * scale + 22), (17, 17, 17))
    d = ImageDraw.Draw(img)
    font = ImageFont.truetype(FONT, 13)
    for i, state in enumerate(("idle", "listening", "thinking", "speaking", "happy", "sleeping", "error")):
        ox = i * (W * scale + 12)
        d.text((ox + 2, 2), state, fill="#ffffff", font=font)
        grid = named[states[state][0]]
        for y in range(H):
            for x in range(W):
                c = palette[grid[y][x]]
                if c != (0, 0, 0):
                    d.rectangle([ox + x * scale, 22 + y * scale,
                                 ox + (x + 1) * scale - 1, 22 + (y + 1) * scale - 1], fill=c)
    img.save(out)
    print("wrote", out)

    # Terminal preview: exact 28x15 half-block render of each state's first frame.
    pw, ph = 28, 15
    img = Image.new("RGB", (cols * pw * 10 + (cols - 1) * 12, ph * 20 + 22), (17, 17, 17))
    d = ImageDraw.Draw(img)
    font = ImageFont.truetype(FONT, 13)
    for i, state in enumerate(("idle", "listening", "thinking", "speaking", "happy", "sleeping", "error")):
        ox = i * (pw * 10 + 12)
        d.text((ox + 2, 2), state, fill="#ffffff", font=font)
        grid = named[states[state][0]]
        for cy in range(ph):
            for cx in range(pw):
                top = palette[grid[cy * 4][cx * 2]] if cy * 4 < H else (0, 0, 0)
                bot = palette[grid[cy * 4 + 2][cx * 2]] if cy * 4 + 2 < H else (0, 0, 0)
                px0, py0 = ox + cx * 10, 22 + cy * 20
                if top != (0, 0, 0):
                    d.rectangle([px0, py0, px0 + 9, py0 + 9], fill=top)
                if bot != (0, 0, 0):
                    d.rectangle([px0, py0 + 10, px0 + 9, py0 + 19], fill=bot)
    out2 = os.path.join(repo, "design", "sprite-jolly-terminal-preview.png")
    img.save(out2)
    print("wrote", out2)


def main():
    frames, palette = sample_frames()
    print(f"sampled {len(frames)} frames, {len(palette)} colours")
    named, states = build(frames, palette)
    # Keep the Koneho v2 sprite as a fallback before overwriting.
    old = os.path.join(REPO, "lua", "muse", "sprite.lua")
    keep = os.path.join(REPO, "lua", "muse", "sprite_koneho.lua")
    if not os.path.exists(keep):
        os.rename(old, keep)
        print("moved Koneho v2 sprite to", keep)
    write_lua(named, states, palette, REPO)
    render_png(named, states, palette, REPO)


if __name__ == "__main__":
    main()
