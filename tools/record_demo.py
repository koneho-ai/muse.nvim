#!/usr/bin/env python3
"""Record a ~1 minute demo of the Muse panel driving Neovim, save as MP4.

Drives a real tmux + Neovim session the way a user drives it: opens the
panel, types three prompts char-by-char, and captures the pane (with ANSI
colours) while Muse answers. The prompts show the arc that makes the
panel worth it:

  1. "what does this function do?" — Muse reads the open file on demand.
  2. "add a docstring and make it return 0 for an empty list" — Muse
     edits the buffer (buffer-only, never :w).
  3. "rename total to average everywhere in this file" — Muse runs an
     arbitrary editor command (:%s) in the editor window.

Usage: python3 tools/record_demo.py [output.mp4]
  --demo-file PATH   file to open (default: a fresh /tmp/muse-demo/average.py)
  --live             use the real Muse link (default when a link is
                     available). Without it, starts the mock daemon and
                     the demo uses mock replies.
Requires: tmux, nvim (0.13, plugin installed), PIL, ffmpeg.
A turn is settled when the panel title is back to "link connected" and
the screen stops changing; each turn gives up after 75 s and the video
keeps what happened.
"""
import argparse
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "tools"))
from capture_to_png import parse_ansi  # noqa: E402
from PIL import Image, ImageDraw, ImageFont  # noqa: E402

def _find_font(bold=False):
    """A monospace TTF on this machine. DejaVu lives in different places
    on Debian vs Fedora, and Fedora may only have Noto — ask fontconfig."""
    stem = "DejaVuSansMono-Bold" if bold else "DejaVuSansMono"
    for path in (
        f"/usr/share/fonts/truetype/dejavu/{stem}.ttf",
        f"/usr/share/fonts/dejavu-sans-mono-fonts/{stem}.ttf",
        f"/usr/share/fonts/dejavu/{stem}.ttf",
    ):
        if os.path.exists(path):
            return path
    spec = "monospace:bold" if bold else "monospace"
    r = subprocess.run(["fc-match", "--format", "%{file}", spec],
                       capture_output=True, text=True)
    if r.returncode == 0 and r.stdout.strip():
        return r.stdout.strip()
    return None


FONT = _find_font()
FONT_BOLD = _find_font(bold=True) or FONT
TMUX = ["tmux", "-L", "muse-demo"]
SESSION = "demo"

DEMO_FILE_DEFAULT = "/tmp/muse-demo/cart.py"
DEMO_SOURCE = '''def total_above(prices, threshold):
    total = 0
    for i in range(len(prices) - 1):
        if prices[i] > threshold:
            total += prices[i]
    return total


print(total_above([5, 15, 25], 10))
'''

PROMPTS = [
    "it prints 15 but should print 40. find the bug",
    "fix it and add a test at the bottom that proves it",
    "rename total_above to sum_above everywhere in this file",
    "add a test case for an empty list at the bottom",
    "add a count_above function that returns how many prices are above the threshold, with a test",
    "what's the time complexity of sum_above?",
]

TARGET_SECONDS = 60
TURN_TIMEOUT_S = 75


def sh(*args, check=False):
    return subprocess.run(args, capture_output=True, text=True, check=check)


def tmux(*args):
    return sh(*TMUX, *args)


def capture():
    return tmux("capture-pane", "-t", SESSION, "-p", "-e").stdout


def render_frame(ansi_text):
    raw_lines = ansi_text.splitlines()
    grid = [parse_ansi(l) for l in raw_lines]
    cols = max((len(r) for r in grid), default=0)
    rows = len(grid)
    size, cw, ch = 16, 10, 20
    img = Image.new("RGB", (cols * cw + 16, rows * ch + 16), (17, 17, 17))
    draw = ImageDraw.Draw(img)
    font = ImageFont.truetype(FONT, size) if FONT else ImageFont.load_default()
    font_b = (ImageFont.truetype(FONT_BOLD, size) if FONT_BOLD
              else ImageFont.load_default())
    for y, row in enumerate(grid):
        for x, (c, fg, bg, bold) in enumerate(row):
            px, py = 8 + x * cw, 8 + y * ch
            if bg:
                draw.rectangle([px, py, px + cw, py + ch], fill=bg)
            if c != " ":
                draw.text((px, py + 1), c, font=font_b if bold else font, fill=fg)
    # Downscale for chat: 1616 -> 960 wide.
    return img.resize((960, 645))


LOCK_FILE = "/tmp/muse-demo-record.pid"


def main():
    ap = argparse.ArgumentParser(description="Record a ~1 min Muse panel demo.")
    ap.add_argument("out", nargs="?",
                    default=os.path.join(REPO, "docs", "demo.mp4"))
    ap.add_argument("--demo-file", default=DEMO_FILE_DEFAULT)
    ap.add_argument("--live", action="store_true",
                    help="use the real Muse link instead of the mock daemon")
    args = ap.parse_args()

    # One recorder at a time: two of them drive the same tmux session and
    # type into the same prompt, which garbles the video (seen live).
    if os.path.exists(LOCK_FILE):
        try:
            pid = int(open(LOCK_FILE, encoding="utf-8").read().strip())
            os.kill(pid, 0)
            print(f"already recording (pid {pid}); refusing to start",
                  file=sys.stderr)
            return 2
        except (ValueError, ProcessLookupError, PermissionError, OSError):
            pass
    with open(LOCK_FILE, "w", encoding="utf-8") as f:
        f.write(str(os.getpid()))

    demo_file = args.demo_file
    os.makedirs(os.path.dirname(demo_file), exist_ok=True)
    # Fresh file every run, and no stale swap file: killing a tmux session
    # with nvim running leaves .swp/.swo files in the swap dir (NOT next
    # to the file), and the next nvim shows E325 ATTENTION, which eats
    # the :MuseOpen keystrokes and types the prompt into the buffer.
    swap_dir = os.path.expanduser("~/.local/state/nvim/swap")
    marker = demo_file.replace("/", "%")
    for name in os.listdir(swap_dir) if os.path.isdir(swap_dir) else []:
        if marker in name:
            os.unlink(os.path.join(swap_dir, name))
    with open(demo_file, "w", encoding="utf-8") as f:
        f.write(DEMO_SOURCE)

    tmux("kill-server")
    frames_dir = "/tmp/muse-demo-frames"
    shutil.rmtree(frames_dir, ignore_errors=True)
    os.makedirs(frames_dir)
    raw_dir = "/tmp/muse-demo-raw"
    shutil.rmtree(raw_dir, ignore_errors=True)
    os.makedirs(raw_dir)

    env = dict(os.environ, TERM="xterm-256color")
    subprocess.Popen([
        "tmux", "-L", "muse-demo", "new-session", "-d", "-s", SESSION,
        "-x", "160", "-y", "50",
        f"TERM=xterm-256color nvim {demo_file}",
    ], env=env)
    time.sleep(5)

    frames = []

    def keep(ansi):
        # Raw frames go to disk as they arrive, so a crash during the
        # render step cannot lose the recording.
        frames.append(ansi)
        with open(os.path.join(raw_dir, f"f{len(frames) - 1:04d}.txt"),
                  "w", encoding="utf-8") as f:
            f.write(ansi)

    def grab(n=1, delay=0.2):
        for _ in range(n):
            keep(capture())
            time.sleep(delay)

    def type_text(text):
        # Paste the whole prompt at once: char-by-char typing eats most
        # of the video watching characters appear one by one.
        tmux("send-keys", "-t", SESSION, "--", text)
        keep(capture())
        time.sleep(0.3)

    def wait_settled(timeout=TURN_TIMEOUT_S, min_wait=5):
        """Wait until the turn is done: the panel title is back to its idle
        state and the chat region stops changing (or the timeout hits).
        The avatar animates constantly, so the signature ignores the
        avatar rows and only compares the chat window (rows 16-45)."""
        start = time.time()
        last_sig = None
        still_since = None
        while time.time() - start < timeout:
            cur = capture()
            keep(cur)
            lines = cur.splitlines()
            chat = "\n".join(lines[16:46]) if len(lines) > 16 else cur
            idle = ("link connected" in cur) or ("mock connected" in cur)
            sig = (idle, chat)
            now = time.time()
            if sig == last_sig and idle:
                if still_since is None:
                    still_since = now
                elif now - still_since >= 2 and now - start >= min_wait:
                    return True
            else:
                still_since = None
            last_sig = sig
            time.sleep(0.5)
        print("turn did not settle in time; continuing anyway")
        return False

    # Open the panel and wait for the real link (or the mock).
    grab(3)  # the file, before the panel opens
    tmux("send-keys", "-t", SESSION, ":MuseOpen", "Enter")
    time.sleep(2)
    # Verify the panel actually opened before typing anything: if the
    # :MuseOpen keystrokes were eaten (e.g. a swap prompt), the prompt
    # text would land in the editor buffer instead of the chat.
    if "Jolly" not in capture():
        tmux("send-keys", "-t", SESSION, "Escape")
        time.sleep(0.5)
        tmux("send-keys", "-t", SESSION, ":MuseOpen", "Enter")
        time.sleep(2)
    if "Jolly" not in capture():
        print("panel did not open; aborting (check for a swap prompt)",
              file=sys.stderr)
        tmux("kill-server")
        sys.exit(1)
    if not args.live:
        tmux("send-keys", "-t", SESSION, "Escape")
        time.sleep(0.5)
        tmux("send-keys", "-t", SESSION, ":MuseMockStart", "Enter")
        time.sleep(3)
        tmux("send-keys", "-t", SESSION, ":MuseOpen", "Enter")
        time.sleep(2)
    if not wait_settled(timeout=45, min_wait=3):
        print("link never connected; recording anyway", file=sys.stderr)

    for prompt in PROMPTS:
        type_text(prompt)
        tmux("send-keys", "-t", SESSION, "Enter")
        wait_settled()
        grab(2)  # hold the finished state a beat

    grab(4)  # hold the final state
    print(f"{len(frames)} frames captured")

    # Render from the raw frames on disk, not the in-memory list, so a
    # crash here can be retried without re-recording.
    raw_files = sorted(Path(raw_dir).glob("f*.txt"))
    for i, path in enumerate(raw_files):
        render_frame(path.read_text(encoding="utf-8")).save(
            os.path.join(frames_dir, f"f{i:04d}.png"))
    frames = raw_files
    fps = max(3.0, min(12.0, len(frames) / TARGET_SECONDS))
    subprocess.run(["ffmpeg", "-y", "-v", "error",
                    "-framerate", f"{fps:.2f}",
                    "-i", os.path.join(frames_dir, "f%04d.png"),
                    "-vf", "scale=960:-2", "-pix_fmt", "yuv420p",
                    "-movflags", "+faststart", args.out], check=True)
    r = subprocess.run(["ffprobe", "-v", "error", "-show_entries",
                        "format=duration", "-of", "csv=p=0", args.out],
                       capture_output=True, text=True)
    print(f"saved {args.out} {os.path.getsize(args.out) // 1024} KiB, "
          f"duration {r.stdout.strip()}s at {fps:.1f} fps")
    shutil.rmtree(frames_dir, ignore_errors=True)
    tmux("kill-server")
    try:
        os.unlink(LOCK_FILE)
    except FileNotFoundError:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
