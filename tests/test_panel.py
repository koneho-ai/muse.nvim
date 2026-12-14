"""Headless end-to-end test: nvim + panel + mock daemon (no SDK).

Run:  python3 tests/test_panel.py
Spawns `nvim --headless --listen <sock>` with this repo on runtimepath,
opens a scratch file, opens the Muse panel, starts the mock daemon, sends
a prompt via the plugin's HTTP path (curl, like the plugin does), and
asserts the avatar, chat and buffer commands all work.
"""
import json
import os
import subprocess
import sys
import time
import urllib.request

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
NVIM = os.environ.get("NVIM", "nvim")
SOCK = "/tmp/muse-nvim-test.sock"


def free_port():
    """An ephemeral port, so a stray mock daemon from an earlier run can't
    hijack this test's /say and /nvim calls (that bit us twice)."""
    import socket
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


PORT = free_port()

sys.path.insert(0, os.path.join(REPO, ".venv", "lib", "python3.12", "site-packages")) \
    if os.path.exists(os.path.join(REPO, ".venv")) else None


def curl_json(url, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, method="POST" if data else "GET",
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.loads(r.read())


def main():
    for p in (SOCK,):
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    test_file = os.path.join(REPO, "tests", "fixture.txt")
    os.makedirs(os.path.dirname(test_file), exist_ok=True)
    with open(test_file, "w") as f:
        f.write("hello from the fixture\nsecond line\nthird line\n")

    nvim = subprocess.Popen([
        NVIM, "--headless", "--listen", SOCK, "--clean",
        "-c", f"set runtimepath+={REPO}",
        "-c", f"edit {test_file}",
    ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        import pynvim
        for _ in range(50):
            if os.path.exists(SOCK):
                break
            time.sleep(0.1)
        api = pynvim.attach("socket", path=SOCK)

        # 1. Panel opens: 3 windows, avatar renders 15 rows.
        api.exec_lua(f"require('muse').setup({{daemon_url='http://127.0.0.1:{PORT}'}})")
        api.exec_lua("require('muse.panel').open()")
        wins = api.api.list_wins()
        assert len(wins) == 4, f"expected 4 windows (1 editor + 3 panel), got {len(wins)}"
        avatar_lines = api.exec_lua(
            "return vim.api.nvim_buf_get_lines(vim.fn.bufnr('muse://avatar'), 0, -1, false)")
        assert len(avatar_lines) == 16, f"avatar buf lines: {len(avatar_lines)}"
        assert "Jolly" in avatar_lines[0], avatar_lines[0]
        assert any("▄" in l or "▀" in l for l in avatar_lines), "no half-block avatar pixels"
        print("ok: panel opens, Jolly renders (16 lines, half-blocks present)")

        # 1b. Every avatar state has a non-empty frame loop.
        states = api.exec_lua("return require('muse.avatar').states()")
        assert states == ["error", "happy", "idle", "listening", "sleeping", "speaking", "thinking"], states
        for st in states:
            n = api.exec_lua(f"return #require('muse.avatar').frames_for('{st}')")
            assert n >= 1, (st, n)
        print("ok: avatar states:", ", ".join(states))

        # 2. Context snapshot is real editor state.
        ctx = api.exec_lua("return require('muse').get_context()")
        assert ctx["file"].endswith("fixture.txt"), ctx["file"]
        assert ctx["cursor"]["line"] == 1
        assert "hello from the fixture" in "\n".join(ctx["current_file_lines"])
        print("ok: context snapshot sees the fixture file")

        # 3. Mock daemon, attached via the same socket.
        mock = subprocess.Popen([
            sys.executable, os.path.join(REPO, "app", "mock_muse.py"),
            "--port", str(PORT), "--nvim", SOCK,
        ], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        try:
            for _ in range(50):
                try:
                    h = curl_json(f"http://127.0.0.1:{PORT}/healthz")
                    break
                except Exception:
                    time.sleep(0.1)
            assert h["nvim_attached"], h
            print("ok: mock daemon healthy, attached to nvim")

            # 4. /say "list buffers" -> real buffer list, via the daemon.
            r = curl_json(f"http://127.0.0.1:{PORT}/say",
                          {"message": "list buffers", "context_json": ctx})
            assert r["ok"] and "fixture.txt" in r["reply"], r
            print("ok: /say list buffers ->", r["reply"].splitlines()[0])

            # 5. /nvim/write_buffer appends, buffer-only (file on disk unchanged).
            r = curl_json(f"http://127.0.0.1:{PORT}/nvim/write_buffer",
                          {"lines": ["appended by mock Muse"]})
            assert r["ok"], r
            lines = api.exec_lua(
                "return vim.api.nvim_buf_get_lines(vim.fn.bufnr('fixture.txt'), 0, -1, false)")
            assert lines[-1] == "appended by mock Muse", lines
            assert open(test_file).read().count("appended") == 0, "write leaked to disk"
            print("ok: write_buffer appends to buffer, does not save to disk")

            # 6. Full plugin path: :MuseAsk via Lua (curl inside nvim) -> chat shows reply.
            api.exec_lua("require('muse').ask('list buffers')")
            for _ in range(100):
                chat = api.exec_lua(
                    "return vim.api.nvim_buf_get_lines(vim.fn.bufnr('muse://chat'), 0, -1, false)")
                if any("fixture.txt" in l for l in chat):
                    break
                time.sleep(0.1)
            assert any("fixture.txt" in l for l in chat), "\n".join(chat)
            assert any("You" in l for l in chat) and any("Koneho" in l for l in chat)
            print("ok: :MuseAsk round-trip lands in the chat window")
            print("\n--- chat buffer ---")
            print("\n".join(chat))
        finally:
            mock.terminate()
        print("\nALL TESTS PASSED")
    finally:
        nvim.terminate()


if __name__ == "__main__":
    main()
