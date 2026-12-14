#!/usr/bin/env python3
"""HTTP stub for the muse.nvim link API tests (stdlib only).

Endpoints:
  GET  /fetch_vms            -> canned vm_list (two valid VMs, one entry
                                 without a token that clients must skip)
  POST /device_token/refresh -> new tokens wrapped in a "payload" envelope,
                                 unless the refresh token is "revoked-token",
                                 which answers 401.

Listens on 127.0.0.1 on an ephemeral port and prints the port on stdout.

After each request it rewrites the report file at $MUSE_API_REPORT (or
--report PATH) with JSON recording ONLY shapes, never token values:
  {"fetch_vms": {"auth_prefix": "Bearer"},
   "refresh": {"auth_prefix": "Bearer hatch_refresh:",
               "double_prefix": false,
               "has_sdk_token": true, "has_device_id": true}}
"""

import argparse
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class State:
    def __init__(self, report_path):
        self.report_path = report_path
        self.lock = threading.Lock()
        self.report = {}

    def record(self, endpoint, entry):
        with self.lock:
            self.report[endpoint] = entry
            with open(self.report_path, "w", encoding="utf-8") as f:
                json.dump(self.report, f)


def make_handler(state):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def _send_json(self, status, payload):
            body = json.dumps(payload).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path == "/fetch_vms":
                auth = self.headers.get("Authorization", "")
                state.record("fetch_vms", {
                    "auth_prefix": "Bearer" if auth.startswith("Bearer ") else "other",
                })
                self._send_json(200, {"vm_list": [
                    {"vm_ws_url": "wss://vm1.example.invalid/v1/noise",
                     "vm_auth_token": "fake-vm-token-1",
                     "vm_name": "VM One", "vm_id": "vm-1", "default": True},
                    {"vm_url": "wss://vm2.example.invalid/v1/noise",
                     "vm_auth_token": "fake-vm-token-2",
                     "vm_name": "VM Two", "vm_id": "vm-2", "default": False},
                    # No token: a client must skip this entry.
                    {"vm_ws_url": "wss://vm3.example.invalid/v1/noise",
                     "vm_name": "VM Three", "vm_id": "vm-3"},
                ]})
            else:
                self._send_json(404, {"error": "not found"})

        def do_POST(self):
            if self.path == "/device_token/refresh":
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length) if length else b""
                try:
                    body = json.loads(raw or b"{}")
                except ValueError:
                    body = {}
                auth = self.headers.get("Authorization", "")
                # The raw refresh value is never recorded; only its shape.
                state.record("refresh", {
                    "auth_prefix": (
                        "Bearer hatch_refresh:"
                        if auth.startswith("Bearer hatch_refresh:") else "other"
                    ),
                    "double_prefix": "hatch_refresh:hatch_refresh:" in auth,
                    "has_sdk_token": "sdk_token" in body,
                    "has_device_id": "device_id" in body,
                })
                if auth == "Bearer hatch_refresh:revoked-token":
                    self._send_json(401, {"error": "pairing revoked"})
                    return
                self._send_json(200, {"payload": {
                    "access_token": "fake-new-access-token",
                    "refresh_token": "fake-new-refresh-token",
                    "token_type": "Bearer",
                }})
            else:
                self._send_json(404, {"error": "not found"})

    return Handler


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--report", default=None)
    args = parser.parse_args()
    report_path = args.report or os.environ.get("MUSE_API_REPORT") or "/tmp/muse_api_report.json"
    state = State(report_path)
    server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
    port = server.server_address[1]
    print(port, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
