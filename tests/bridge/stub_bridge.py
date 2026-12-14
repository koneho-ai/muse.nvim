#!/usr/bin/env python3
"""Stub bridge daemon for the muse.nvim bridge-mode tests.

Implements the fixed bridge HTTP contract against a scratch editor:
  GET  /healthz       -> {"ok": true, "mode": "bridge", ...}
  POST /say           -> {"ok": true, "reply": "stub reply", "actions": []}
  GET  /invoke-queue  -> one canned invoke on the FIRST poll, then empty
  POST /invoke-result -> records the posted body, returns {"ok": true}

State (poll count + recorded invoke results) is written as JSON to the
--state file after every request, so the Lua test can assert on it.
Only request shapes are logged to stdout, never request content.

Usage: stub_bridge.py --port <port> --state <path>
Prints the bound port on the first line of stdout.
"""
import argparse
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CANNED_INVOKE = {
    "id": "inv-1",
    "command": "nvim.list_buffers",
    "params": {},
    "timeout_ms": 30000,
}


class State:
    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.data = {"polls": 0, "results": [], "says": 0, "healthz": 0}
        self._write()

    def _write(self):
        tmp = self.path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(self.data, f)
        os.replace(tmp, self.path)

    def bump(self, key):
        with self.lock:
            self.data[key] += 1
            self._write()

    def record_result(self, body):
        with self.lock:
            self.data["results"].append(body)
            self._write()


STATE = None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        # Shape only, never content.
        print(f"stub: {self.command} {self.path.split('?')[0]}", flush=True)

    def _send_json(self, obj, status=200):
        raw = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        try:
            return json.loads(raw) if raw else {}
        except json.JSONDecodeError:
            return {}

    def do_GET(self):
        if self.path == "/healthz":
            STATE.bump("healthz")
            self._send_json({
                "ok": True,
                "mode": "bridge",
                "nvim_attached": STATE.data["polls"] > 0,
                "registered": False,
            })
        elif self.path == "/invoke-queue":
            STATE.bump("polls")
            if STATE.data["polls"] == 1:
                self._send_json({"invokes": [CANNED_INVOKE]})
            else:
                self._send_json({"invokes": []})
        else:
            self._send_json({"ok": False, "error": "not found"}, status=404)

    def do_POST(self):
        if self.path == "/say":
            self._read_json()
            STATE.bump("says")
            self._send_json({"ok": True, "reply": "stub reply", "actions": []})
        elif self.path == "/invoke-result":
            body = self._read_json()
            STATE.record_result(body)
            self._send_json({"ok": True})
        else:
            self._send_json({"ok": False, "error": "not found"}, status=404)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--state", required=True)
    args = parser.parse_args()

    global STATE
    STATE = State(args.state)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
