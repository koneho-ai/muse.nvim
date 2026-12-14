#!/usr/bin/env python3
"""Render a `tmux capture-pane -p -e` ANSI capture to a PNG screenshot.

Usage: tmux capture-pane -p -e > /tmp/cap.txt
       python3 tools/capture_to_png.py /tmp/cap.txt out.png
Parses SGR (incl. 24-bit fg/bg, bold, reverse) and draws the grid with
DejaVu Sans Mono via PIL. No X server needed.
"""
import re
import sys

from PIL import Image, ImageDraw, ImageFont

SGR_RE = re.compile(r"\x1b\[([0-9;]*)m")
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"
FONT_BOLD = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf"


def parse_ansi(line):
    """Yield (char, fg, bg, bold) cells for one captured line."""
    fg, bg, bold = (204, 204, 204), None, False
    cells = []
    pos = 0
    for m in SGR_RE.finditer(line):
        text = line[pos:m.start()]
        for ch in text:
            cells.append((ch, fg, bg, bold))
        pos = m.end()
        params = [int(p) if p else 0 for p in m.group(1).split(";") if p != ""]
        if not params:
            params = [0]
        i = 0
        while i < len(params):
            p = params[i]
            if p == 0:
                fg, bg, bold = (204, 204, 204), None, False
            elif p == 1:
                bold = True
            elif p == 7:  # reverse video
                fg, bg = bg or (17, 17, 17), fg
            elif p == 38 and i + 2 < len(params) and params[i + 1] == 2:
                fg = tuple(params[i + 2:i + 5]); i += 4; continue
            elif p == 48 and i + 2 < len(params) and params[i + 1] == 2:
                bg = tuple(params[i + 2:i + 5]); i += 4; continue
            elif p == 39:
                fg = (204, 204, 204)
            elif p == 49:
                bg = None
            i += 1
    for ch in line[pos:]:
        cells.append((ch, fg, bg, bold))
    return cells


def main():
    src, dst = sys.argv[1], sys.argv[2]
    with open(src, encoding="utf-8", errors="replace") as f:
        raw_lines = f.read().splitlines()
    grid = [parse_ansi(l) for l in raw_lines]
    cols = max((len(r) for r in grid), default=0)
    rows = len(grid)
    size = 16
    cw, ch = 10, 20
    img = Image.new("RGB", (cols * cw + 16, rows * ch + 16), (17, 17, 17))
    draw = ImageDraw.Draw(img)
    font = ImageFont.truetype(FONT, size)
    font_b = ImageFont.truetype(FONT_BOLD, size)
    for y, row in enumerate(grid):
        for x, (c, fg, bg, bold) in enumerate(row):
            px, py = 8 + x * cw, 8 + y * ch
            if bg:
                draw.rectangle([px, py, px + cw, py + ch], fill=bg)
            if c != " ":
                draw.text((px, py + 1), c, font=font_b if bold else font, fill=fg)
    img.save(dst)
    print(f"wrote {dst}: {cols}x{rows} cells, {img.size[0]}x{img.size[1]}px")


if __name__ == "__main__":
    main()
