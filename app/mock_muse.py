#!/usr/bin/env python3
"""Mock Muse daemon for muse.nvim — emulation only, no SDK / Link yet.

Serves the same HTTP surface the real gadget daemon will serve, so the
Neovim plugin does not need to change when the SDK is linked later:

  GET  /healthz            {ok, mode:"mock", nvim_attached}
  POST /say                {message, context, context_json} -> {ok, reply, actions}
  POST /nvim/<command>     the emulated gadget command surface:
                           list_buffers, read_buffer, write_buffer,
                           open_file, get_cursor, set_cursor, exec,
                           diagnostics, get_context

The "agent" here is a small rule-based emulator, not Muse. It reads the
context the plugin sends, and — when the message asks for it — drives the
editor over msgpack-RPC (pynvim) exactly the way the real daemon's
NvimExecutor will: list/read/write buffers, open files, move the cursor,
run Ex commands. Replies are composed from the real editor state, so you
can see the whole loop (prompt -> context -> editor action -> reply in
the panel) before any pairing or SDK token exists.

Run:  python3 app/mock_muse.py --port 8322 --nvim $NVIM_LISTEN_ADDRESS
      (or :MuseMockStart from inside Neovim — it passes the address)
"""
from __future__ import annotations

import argparse
import json
import re
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    import pynvim
except ImportError:  # pragma: no cover
    pynvim = None
    import sys
    print("mock_muse: WARNING pynvim is not installed for this python — "
          "nvim RPC commands will fail; use the repo .venv/bin/python",
          file=sys.stderr, flush=True)


class Nvim:
    """Thin RPC wrapper. Reconnects lazily; every method returns None on failure."""

    def __init__(self, address: str):
        self.address = address
        self._nvim = None
        self._lock = threading.Lock()

    def attached(self) -> bool:
        return self._connect() is not None

    def _connect(self):
        if self._nvim is not None:
            try:
                self._nvim.api.get_mode()
                return self._nvim
            except Exception:
                self._nvim = None
        if not self.address or pynvim is None:
            return None
        try:
            self._nvim = pynvim.attach("socket", path=self.address)
            return self._nvim
        except Exception:
            return None

    def list_buffers(self):
        nvim = self._connect()
        if nvim is None:
            return []
        try:
            editor_buf = nvim.exec_lua("return require('muse.context').editor_buf()")
        except Exception:
            editor_buf = nvim.api.get_current_buf().number
        out = []
        for buf in nvim.api.list_bufs():
            try:
                if not nvim.api.buf_is_loaded(buf):
                    continue
                name = nvim.api.buf_get_name(buf)
                if name.startswith("muse://"):
                    continue  # panel buffers are UI, not user files
                out.append({
                    "id": buf.number,
                    "name": name,
                    "listed": bool(nvim.api.buf_get_option(buf, "buflisted")),
                    "modified": bool(nvim.api.buf_get_option(buf, "modified")),
                    "lines": nvim.api.buf_line_count(buf),
                    "current": buf.number == editor_buf,
                })
            except Exception:
                continue
        return out

    def _editor(self):
        """(buf_id, win_id) of the buffer the user was editing — NOT the
        panel's prompt window, which is the focused window while chatting."""
        nvim = self._connect()
        if nvim is None:
            return None, None
        try:
            buf, win = nvim.exec_lua(
                "local b, w = require('muse.context').editor_buf() return {b, w}")
            return buf, win
        except Exception:
            return nvim.api.get_current_buf().number, nvim.api.get_current_win().number

    def read_buffer(self, buf_id=None, start=0, end=-1):
        nvim = self._connect()
        if nvim is None:
            return None
        if buf_id is None:
            buf_id, _ = self._editor()
        buf = nvim.buffers[buf_id]
        lines = nvim.api.buf_get_lines(buf, start, end, False)
        return {"id": buf.number, "name": nvim.api.buf_get_name(buf), "lines": lines}

    def write_buffer(self, lines, buf_id=None, start=None, end=None):
        """Replace (start/end given) or append (no range) lines. Buffer only — never :w."""
        nvim = self._connect()
        if nvim is None:
            return None
        if buf_id is None:
            buf_id, _ = self._editor()
        buf = nvim.buffers[buf_id]
        if start is None:
            start = nvim.api.buf_line_count(buf)
            end = start
        nvim.api.buf_set_lines(buf, start, end if end is not None else start, False, lines)
        return {"id": buf.number, "lines_written": len(lines)}

    def open_file(self, path, line=None):
        nvim = self._connect()
        if nvim is None:
            return None
        # Open in the editor window, never in a panel window.
        nvim.exec_lua(
            "local _, w = require('muse.context').editor_buf() "
            "vim.api.nvim_set_current_win(w) vim.cmd.edit(...)",
            [path])
        if line:
            _, win = self._editor()
            nvim.api.win_set_cursor(win, (int(line), 0))
        return {"name": path}

    def get_cursor(self):
        nvim = self._connect()
        if nvim is None:
            return None
        buf_id, win = self._editor()
        line, col = nvim.api.win_get_cursor(win)
        return {"line": line, "col": col, "file": nvim.api.buf_get_name(buf_id)}

    def set_cursor(self, line, col=0):
        nvim = self._connect()
        if nvim is None:
            return None
        _, win = self._editor()
        nvim.api.win_set_cursor(win, (int(line), int(col)))
        return {"line": int(line), "col": int(col)}

    def exec_command(self, command):
        nvim = self._connect()
        if nvim is None:
            return None
        # Emulation guardrail: no shelling out from the mock agent.
        if command.strip().startswith(("!", "terminal", "shell")):
            raise ValueError("shell commands are blocked in the mock agent")
        # Run in the EDITOR window, not the panel: nvim.command acts on
        # the current window, and the panel has focus during a turn.
        _, win = self._editor()
        nvim.exec_lua(
            "local win, cmd = ... "
            "vim.api.nvim_win_call(win, function() vim.cmd(cmd) end)",
            [win, command],
        )
        return {"command": command}

    def diagnostics(self, buf_id=None):
        nvim = self._connect()
        if nvim is None:
            return {"counts": {}, "items": []}
        # Ask Neovim itself (Lua) for diagnostics — pynvim has no direct API.
        lua = (
            "local bufnr = select(1, ...) or vim.api.nvim_get_current_buf() "
            "local items = {} "
            "for _, d in ipairs(vim.diagnostic.get(bufnr)) do "
            "  items[#items+1] = {line=d.lnum+1, col=d.col+1, severity=d.severity, message=d.message} "
            "end return items"
        )
        try:
            items = nvim.exec_lua(lua, [buf_id] if buf_id is not None else [])
        except Exception:
            items = []
        counts = {"error": 0, "warn": 0, "info": 0, "hint": 0}
        for d in items or []:
            counts[{1: "error", 2: "warn", 3: "info", 4: "hint"}.get(d.get("severity"), "hint")] += 1
        return {"counts": counts, "items": (items or [])[:10]}

    def get_context(self):
        nvim = self._connect()
        if nvim is None:
            return {}
        ctx = nvim.exec_lua("return require('muse').get_context()")
        return ctx or {}


# ---------------------------------------------------------------- agent (mock)

def handle_message(message: str, ctx: dict, nvim: Nvim):
    """Rule-based stand-in for Muse. Returns (reply, actions)."""
    msg = message.strip()
    low = msg.lower()
    actions = []

    if re.search(r"\blist\b.*\bbuffers?\b|\bwhat.*open\b", low):
        bufs = nvim.list_buffers()
        if not bufs:
            return ("I can't see any buffers — is the mock daemon attached to Neovim? "
                    "(:MuseMockStart passes the address; check /healthz.)", actions)
        lines = [f"Open buffers ({len(bufs)}):"]
        for b in bufs:
            name = b["name"].split("/")[-1] or "(no name)"
            lines.append(f"  {'*' if b['current'] else ' '} [{b['id']}] {name}"
                         f" — {b['lines']} lines" + (" (modified)" if b["modified"] else ""))
        actions.append("listed buffers")
        return ("\n".join(lines), actions)

    if m := re.search(r"\bread\b.*\bbuffer\s+(\d+)", low):
        data = nvim.read_buffer(buf_id=int(m.group(1)))
        if data is None:
            return ("Couldn't read that buffer — daemon not attached?", actions)
        actions.append(f"read buffer {data['id']}")
        preview = "\n".join(data["lines"][:30])
        return (f"Buffer {data['id']} ({data['name'] or 'no name'}):\n{preview}", actions)

    if re.search(r"\bread\b|show me (the|this|current)", low):
        data = nvim.read_buffer()
        if data is None:
            return ("Couldn't read the current buffer — daemon not attached?", actions)
        actions.append("read current buffer")
        preview = "\n".join(data["lines"][:30])
        return (f"Current buffer ({data['name'] or 'no name'}):\n{preview}", actions)

    if m := re.search(r"\bappend\b\s+(.+?)\s+to (the )?(current )?buffer", low, re.S):
        text = m.group(1).strip()
        res = nvim.write_buffer([text])
        if res is None:
            return ("Couldn't write — daemon not attached?", actions)
        actions.append(f"appended a line to buffer {res['id']}")
        return (f"Done — appended to buffer {res['id']} (buffer only, not saved to disk).", actions)

    if m := re.search(r"\bgo to line\s+(\d+)", low):
        res = nvim.set_cursor(int(m.group(1)))
        if res is None:
            return ("Couldn't move the cursor — daemon not attached?", actions)
        actions.append(f"moved cursor to line {res['line']}")
        return (f"Cursor is now on line {res['line']}.", actions)

    if "diagnostic" in low:
        d = nvim.diagnostics()
        c = d["counts"]
        actions.append("checked diagnostics")
        return (f"Diagnostics: {c.get('error', 0)} errors, {c.get('warn', 0)} warnings, "
                f"{c.get('info', 0)} info, {c.get('hint', 0)} hints.", actions)

    if m := re.search(r"\bopen\s+(\S+)", low):
        res = nvim.open_file(m.group(1))
        if res is None:
            return ("Couldn't open that — daemon not attached?", actions)
        actions.append(f"opened {m.group(1)}")
        return (f"Opened {m.group(1)}.", actions)

    # Default: prove the context arrived, and teach the commands.
    cur = (ctx or {}).get("file") or "(no file)"
    bufs = (ctx or {}).get("buffers") or []
    cur_line = ((ctx or {}).get("cursor") or {}).get("line", "?")
    return (
        f"[mock reply] You said: {msg}\n\n"
        f"From your context I can see you're on {cur} at line {cur_line}, "
        f"with {len(bufs)} buffer(s) open. This is the mock agent — the real "
        f"Muse will answer here once the SDK daemon is linked.\n\n"
        f"Try: “list buffers”, “read the current buffer”, “append hello to "
        f"the current buffer”, “go to line 5”, “diagnostics”, or “open <path>”.",
        actions,
    )


# ---------------------------------------------------------------- HTTP

def make_handler(nvim: Nvim):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def _json(self, obj, status=200):
            body = json.dumps(obj).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _read_json(self):
            length = int(self.headers.get("Content-Length") or 0)
            if not length:
                return {}
            try:
                return json.loads(self.rfile.read(length) or b"{}")
            except Exception:
                return {}

        def do_GET(self):
            if self.path == "/healthz":
                self._json({"ok": True, "mode": "mock", "nvim_attached": nvim.attached()})
            else:
                self._json({"ok": True, "mode": "mock",
                            "endpoints": ["GET /healthz", "POST /say", "POST /nvim/<command>"]})

        def do_POST(self):
            body = self._read_json()
            if self.path == "/say":
                reply, actions = handle_message(
                    body.get("message", ""), body.get("context_json") or {}, nvim)
                self._json({"ok": True, "reply": reply, "actions": actions})
                return
            if self.path.startswith("/nvim/"):
                cmd = self.path.split("/", 2)[2]
                try:
                    result = self._run_nvim_command(cmd, body)
                except Exception as exc:  # noqa: BLE001 - mock surface
                    self._json({"ok": False, "error": str(exc)}, status=400)
                    return
                if result is None:
                    self._json({"ok": False, "error": "Neovim not attached"}, status=503)
                else:
                    self._json({"ok": True, "result": result})
                return
            self._json({"ok": False, "error": "unknown endpoint"}, status=404)

        def _run_nvim_command(self, cmd, body):
            if cmd == "list_buffers":
                return nvim.list_buffers()
            if cmd == "read_buffer":
                return nvim.read_buffer(body.get("buffer"), body.get("start", 0), body.get("end", -1))
            if cmd == "write_buffer":
                return nvim.write_buffer(body.get("lines", []), body.get("buffer"),
                                         body.get("start"), body.get("end"))
            if cmd == "open_file":
                return nvim.open_file(body["path"], body.get("line"))
            if cmd == "get_cursor":
                return nvim.get_cursor()
            if cmd == "set_cursor":
                return nvim.set_cursor(body["line"], body.get("col", 0))
            if cmd == "exec":
                return nvim.exec_command(body["command"])
            if cmd == "diagnostics":
                return nvim.diagnostics(body.get("buffer"))
            if cmd == "get_context":
                return nvim.get_context()
            raise ValueError(f"unknown nvim command: {cmd}")

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8322)
    ap.add_argument("--nvim", default="")
    args = ap.parse_args()
    nvim = Nvim(args.nvim)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(nvim))
    print(f"mock Muse daemon on http://127.0.0.1:{args.port} "
          f"(nvim: {args.nvim or 'none — context only'})", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
