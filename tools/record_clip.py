#!/usr/bin/env python3
"""Record a clip of the Muse panel in action and save it as a GIF.

Drives a real tmux + Neovim 0.13 session: opens the panel with the mock
daemon, types two prompts char-by-char, sends them, and captures the
pane (with ANSI colours) every ~180ms while the avatar animates and
replies stream in. Frames are rendered with tools/capture_to_png.py's
ANSI parser and assembled into a GIF with PIL.

Usage: python3 tools/record_clip.py [output.gif]
Requires: tmux, nvim, a venv with pynvim at .venv (for :MuseAsk calls
are avoided here — typing goes through tmux send-keys, like a user).
"""
import os
import subprocess
import sys
import time
import urllib.request
import json

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "tools"))
from capture_to_png import parse_ansi  # noqa: E402
from PIL import Image, ImageDraw, ImageFont  # noqa: E402

SOCK = "/tmp/muse-clip.sock"
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"
FONT_BOLD = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf"


def sh(*args, check=False):
    return subprocess.run(args, capture_output=True, text=True, check=check)


def tmux(*args):
    return sh("tmux", "-L", "muse-clip", *args)


def capture():
    r = tmux("capture-pane", "-t", "clip", "-p", "-e")
    return r.stdout


def render_frame(ansi_text):
    raw_lines = ansi_text.splitlines()
    grid = [parse_ansi(l) for l in raw_lines]
    cols = max((len(r) for r in grid), default=0)
    rows = len(grid)
    size, cw, ch = 16, 10, 20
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
    return img


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(REPO, "docs", "clip.gif")  # -> clip.mp4
    # Clean slate: no swap prompt, no orphan mock on 8322.
    sh("tmux", "-L", "muse-clip", "kill-server")
    for f in (SOCK,):
        try:
            os.unlink(f)
        except FileNotFoundError:
            pass
    for p in os.listdir(os.path.expanduser("~/.local/state/nvim/swap")):
        if p.endswith(".swp"):
            os.unlink(os.path.join(os.path.expanduser("~/.local/state/nvim/swap"), p))
    env = dict(os.environ, TERM="xterm-256color")
    subprocess.Popen([
        "tmux", "-L", "muse-clip", "new-session", "-d", "-s", "clip", "-x", "120", "-y", "40",
        "TERM=xterm-256color nvim -n --listen " + SOCK + " --clean "
        "--cmd 'set runtimepath+=" + REPO + "' "
        "-c 'edit " + os.path.join(REPO, "tests", "fixture.txt") + "' "
        "-c 'MuseOpen' -c 'MuseMockStart'",
    ], env=env)
    # Wait for the mock daemon.
    for _ in range(40):
        try:
            with urllib.request.urlopen("http://127.0.0.1:8322/healthz", timeout=1) as r:
                if json.loads(r.read())["nvim_attached"]:
                    break
        except Exception:
            pass
        time.sleep(0.5)
    else:
        print("mock daemon never came up", file=sys.stderr)
        sys.exit(1)
    print("mock up, recording…")

    frames = []

    def grab(n=1, delay=0.18):
        for _ in range(n):
            frames.append(render_frame(capture()))
            time.sleep(delay)

    def type_text(text):
        for ch in text:
            tmux("send-keys", "-t", "clip", ch)
            frames.append(render_frame(capture()))
            time.sleep(0.06)

    grab(8)  # idle avatar, breathing/blinking
    type_text("list buffers")
    tmux("send-keys", "-t", "clip", "Enter")
    grab(12)  # thinking -> reply
    type_text("append hello from Muse to the current buffer")
    tmux("send-keys", "-t", "clip", "Enter")
    grab(12)
    grab(6)  # hold the final state

    # State tour: cycle the avatar through its modes so the clip shows
    # each animation, not just idle.
    import pynvim
    api = pynvim.attach("socket", path=SOCK)
    for state in ("happy", "sleeping", "error", "thinking", "idle"):
        api.exec_lua(f"require('muse.panel').set_mode('{state}', '{state}')")
        grab(6)

    print(f"{len(frames)} frames, saving {out}")
    # Downscale a touch for chat: 1216 -> 960 wide.
    small = [f.resize((960, 645)) for f in frames]
    small[0].save(out, save_all=True, append_images=small[1:],
                  duration=180, loop=0, optimize=True)
    print("saved", out, os.path.getsize(out) // 1024, "KiB")
    # GIFs balloon (this one was ~3.7MB); an MP4 of the same frames is ~100KB.
    mp4 = out.rsplit(".", 1)[0] + ".mp4"
    subprocess.run(["ffmpeg", "-y", "-v", "error", "-i", out,
                    "-vf", "scale=720:-1", "-pix_fmt", "yuv420p",
                    "-movflags", "+faststart", mp4], check=True)
    os.unlink(out)
    print("saved", mp4, os.path.getsize(mp4) // 1024, "KiB")
    tmux("kill-server")


if __name__ == "__main__":
    main()
