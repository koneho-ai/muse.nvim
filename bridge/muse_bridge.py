#!/usr/bin/env python3
"""Bridge daemon: a Muse gadget that drives the Neovim plugin.

Runs the Muse SDK Service with a custom executor that registers ONLY the
nine ``nvim.*`` commands the plugin speaks (specs copied from
``lua/muse/link/executor.lua``). When Muse invokes one, the executor queues
it and blocks until the Neovim plugin — which polls this daemon's HTTP shim
— posts the result back.

HTTP shim (stdlib only) on 0.0.0.0:8323:

  GET  /healthz       {"ok", "mode": "bridge", "nvim_attached", "registered"}
  POST /say          {"message", "context", "context_json"} -> the Muse
                      answers through the link; {"ok", "reply", "actions"}
  GET  /invoke-queue long-poll (<=25 s) for pending nvim invokes
  POST /invoke-result {"id", "ok", "payload"} / {"id", "ok": false, "error"}

Fake-VM testing (never touches the real pairing):

  MUSE_BRIDGE_FAKEVM_PORT=<port>  connect a LinkSession straight to
                                  ws://127.0.0.1:<port>/v1/noise?vm_id=fake-vm
                                  as node homelink-abcdef with a fake token.
  MUSE_BRIDGE_STATE_DIR=<dir>     use <dir> as MUSEGADGET_STATE_DIR.

Logging follows the SDK rule: command names only, never parameters,
output or errors.
"""

from __future__ import annotations

import argparse
import asyncio
import concurrent.futures
import json
import logging
import os
import signal
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import musegadget.service as service_module
from musegadget import __version__ as _sdk_version
from musegadget import config, identity
from musegadget.link_client import DeviceDescription, LinkSession
from musegadget.muse_turn import MuseTurn
from musegadget.service import Service

log = logging.getLogger("muse_bridge")

PORT = 8323
# How long the plugin has to answer one invoke before the executor gives up.
DEFAULT_INVOKE_TIMEOUT_MS = 120_000
MAX_INVOKE_TIMEOUT_MS = 600_000
# /say must answer within 120 s; the turn wait caps below that.
SAY_TURN_CAP_S = 115.0
SAY_FUTURE_TIMEOUT_S = 118.0
# /healthz counts the plugin attached if it polled this recently.
ATTACHED_WINDOW_S = 60.0
INVOKE_QUEUE_POLL_S = 25.0
MAX_BODY_BYTES = 1024 * 1024

def load_chat_session_id() -> str | None:
    """The dedicated side chat panel chats go to, if configured.

    Env MUSE_BRIDGE_SESSION_ID wins; else session.json next to this file
    (``{"session_id": "<chat id>"}`` or a bare id string). Empty or absent
    means None: chats go to the main chat, as before. The id is a chat
    identifier, not a credential; the daemon never logs its value.
    """
    env = os.environ.get("MUSE_BRIDGE_SESSION_ID")
    if env and env.strip():
        return env.strip()
    path = os.environ.get("MUSE_BRIDGE_SESSION_FILE") or str(
        Path(__file__).resolve().parent / "session.json")
    try:
        raw = Path(path).read_text(encoding="utf-8").strip()
    except OSError:
        return None
    if not raw:
        return None
    try:
        data = json.loads(raw)
    except ValueError:
        data = raw
    value = data.get("session_id") if isinstance(data, dict) else data
    return value.strip() if isinstance(value, str) and value.strip() else None


# The nine nvim.* commands, copied from lua/muse/link/executor.lua
# COMMAND_SPECS (SDK COMMAND_SPECS dict shape). system.run, file.read,
# file.write and device.health are deliberately NOT registered here.
NVIM_COMMAND_SPECS = {
    "nvim.list_buffers": {
        "description": (
            "List the open editor buffers with their id, name, listed/modified "
            "state, line count and which is current."
        ),
        "required": {},
        "optional": {},
    },
    "nvim.read_buffer": {
        "description": "Read lines from an editor buffer (default: the buffer being edited).",
        "required": {},
        "optional": {
            "buffer": {"type": "integer", "description": "Buffer id. Default: the buffer being edited."},
            "start": {"type": "integer", "description": "First line (0-based). Default 0."},
            "end": {"type": "integer", "description": "Last line (exclusive, -1 = end). Default -1."},
        },
    },
    "nvim.write_buffer": {
        "description": (
            "Write lines into an editor buffer (default: the buffer being edited). "
            "No range appends at the end. BUFFER ONLY — never writes the file to disk."
        ),
        "required": {
            "lines": {"type": "array", "description": "Lines to write."},
        },
        "optional": {
            "buffer": {"type": "integer", "description": "Buffer id. Default: the buffer being edited."},
            "start": {"type": "integer", "description": "First line to replace (0-based). Default: append at end."},
            "end": {"type": "integer", "description": "Last line to replace (exclusive). Default: same as start."},
        },
    },
    "nvim.open_file": {
        "description": "Open a file in the editor window (never in a panel window), optionally at a line.",
        "required": {
            "path": {"type": "string", "description": "Path to open."},
        },
        "optional": {
            "line": {"type": "integer", "description": "Line to move the cursor to (1-based)."},
        },
    },
    "nvim.get_cursor": {
        "description": "Cursor position (line, col) and file of the buffer being edited.",
        "required": {},
        "optional": {},
    },
    "nvim.set_cursor": {
        "description": "Move the cursor in the buffer being edited.",
        "required": {
            "line": {"type": "integer", "description": "Line (1-based)."},
        },
        "optional": {
            "col": {"type": "integer", "description": "Column (0-based). Default 0."},
        },
    },
    "nvim.exec": {
        "description": "Run one editor command (e.g. :%s/.../.../). Shell-like commands are blocked.",
        "required": {
            "command": {"type": "string", "description": "Editor command to run."},
        },
        "optional": {},
    },
    "nvim.diagnostics": {
        "description": "Diagnostics (counts and up to 10 items) for a buffer, default the one being edited.",
        "required": {},
        "optional": {
            "buffer": {"type": "integer", "description": "Buffer id. Default: the buffer being edited."},
        },
    },
    "nvim.get_context": {
        "description": "Full editor context: cwd, current file + cursor, open buffers, current file content, diagnostics.",
        "required": {},
        "optional": {},
    },
}


class PendingInvoke:
    """One queued nvim invoke, waiting on the plugin's /invoke-result."""

    def __init__(self, command: str, params: dict, timeout_ms: int) -> None:
        self.id = uuid.uuid4().hex
        self.command = command
        self.params = params
        self.timeout_ms = timeout_ms
        self.event = threading.Event()
        self.result: dict | None = None


class Bridge:
    """Shared state between the link session, the executor and the HTTP shim."""

    def __init__(self) -> None:
        self.executor = NvimBridgeExecutor(self)
        self.service: Service | None = None
        self.fake_session: LinkSession | None = None
        self.loop: asyncio.AbstractEventLoop | None = None
        self.stop_event: asyncio.Event | None = None
        self._lock = threading.Lock()
        self._queue_cond = threading.Condition(self._lock)
        self._pending: dict[str, PendingInvoke] = {}
        # (monotonic time, command) per invoke that finished, for /say actions.
        self._completions: list[tuple[float, str]] = []
        self._last_poll = 0.0
        # Dedicated side chat for /say (None = main chat). Read once at
        # startup from env or session.json; restart the daemon to change it.
        self.chat_session_id = load_chat_session_id()

    # -- invokes ----------------------------------------------------------

    def queue_invoke(self, command: str, params: dict, timeout_ms: int) -> PendingInvoke:
        invoke = PendingInvoke(command, params, timeout_ms)
        with self._queue_cond:
            self._pending[invoke.id] = invoke
            self._queue_cond.notify_all()
        return invoke

    def wait_invoke_queue(self, timeout_s: float) -> list[PendingInvoke]:
        """Pending invokes, waiting up to timeout_s for the first one."""
        deadline = time.monotonic() + timeout_s
        with self._queue_cond:
            while not self._pending:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                self._queue_cond.wait(timeout=remaining)
            return list(self._pending.values())

    def complete_invoke(self, invoke_id: str, result: dict) -> PendingInvoke | None:
        with self._queue_cond:
            invoke = self._pending.pop(invoke_id, None)
        if invoke is None:
            return None
        invoke.result = result
        self._record_completion(invoke.command)
        invoke.event.set()
        return invoke

    def drop_invoke(self, invoke: PendingInvoke) -> None:
        with self._queue_cond:
            self._pending.pop(invoke.id, None)

    def _record_completion(self, command: str) -> None:
        with self._lock:
            self._completions.append((time.monotonic(), command))
            # Keep the list bounded; /say only reads the recent tail.
            del self._completions[:-256]

    def completions_since(self, since: float) -> list[str]:
        with self._lock:
            return [cmd for (when, cmd) in self._completions if when >= since]

    # -- plugin presence ----------------------------------------------------

    def record_poll(self) -> None:
        with self._lock:
            self._last_poll = time.monotonic()

    def nvim_attached(self) -> bool:
        with self._lock:
            return time.monotonic() - self._last_poll <= ATTACHED_WINDOW_S

    # -- link session ---------------------------------------------------------

    def current_session(self) -> LinkSession | None:
        if self.service is not None:
            return self.service._current
        return self.fake_session

    def registered(self) -> bool:
        session = self.current_session()
        return session is not None and session.registered_at is not None

    # -- /say -----------------------------------------------------------------

    def do_say_sync(self, message: str, context, context_json) -> dict:
        """Run a turn from an HTTP thread; returns the /say response dict."""
        loop = self.loop
        if loop is None or loop.is_closed():
            return {"ok": False, "error": "not connected"}
        try:
            future = asyncio.run_coroutine_threadsafe(
                self._do_say(message, context, context_json), loop)
        except RuntimeError:
            return {"ok": False, "error": "not connected"}
        try:
            return future.result(timeout=SAY_FUTURE_TIMEOUT_S)
        except concurrent.futures.TimeoutError:
            future.cancel()
            return {"ok": False, "error": "timed out"}
        except Exception as exc:  # noqa: BLE001 - turn failure -> /say error
            return {"ok": False, "error": f"{type(exc).__name__}"}

    async def _do_say(self, message: str, context, context_json) -> dict:
        # Wait briefly for a registered session: the service reconnects
        # after a dropped session, and a /say landing in that gap should
        # ride the next session instead of failing outright.
        session = None
        for _ in range(60):
            session = self.current_session()
            if session is not None and session.registered_at is not None:
                break
            session = None
            await asyncio.sleep(0.25)
        if session is None:
            return {"ok": False, "error": "not connected"}
        text = message
        if isinstance(context_json, dict) and context_json:
            text += "\n\nEditor context:\n" + json.dumps(context_json, ensure_ascii=False)[:8000]
        elif isinstance(context, str) and context.strip():
            text += "\n\n" + context.strip()[:8000]
        # No preset session on the turn: the acknowledgement carries the
        # chat's canonical session id (the server may assign its own when
        # the requested id starts a new chat), and the turn adopts it.
        # Presetting ours made feed() drop every reply event when the two
        # differed (seen live in the web gadget's VoiceBridge).
        turn = MuseTurn()
        started = time.monotonic()
        # Subscribe BEFORE sending, so no reply event is missed.
        sub_task = asyncio.ensure_future(self._feed_turn(session, turn))
        try:
            ack = await session.send_chat(text, session_id=self.chat_session_id)
            if not ack.get("ok"):
                return {"ok": False, "error": f"send failed: HTTP {ack.get('status')}"}
            response = ack.get("response")
            if not isinstance(response, dict):
                return {"ok": False, "error": "bad chat acknowledgement"}
            try:
                turn.acknowledge(response)
            except ValueError:
                result = response.get("result", response)
                log.warning(
                    "chat ack rejected the turn: requested session %s, "
                    "acknowledged session %s, is_thread %s",
                    bool(self.chat_session_id),
                    isinstance(result.get("session_id"), str),
                    result.get("is_thread"),
                )
                return {"ok": False, "error": "bad chat acknowledgement"}
            log.info("chat turn bound: requested session %s, canonical %s",
                     bool(self.chat_session_id), bool(turn.session_id))
            deadline = started + SAY_TURN_CAP_S
            while not turn.settled(time.monotonic()):
                if time.monotonic() >= deadline:
                    break
                await asyncio.sleep(0.25)
        finally:
            sub_task.cancel()
            try:
                await sub_task
            except (asyncio.CancelledError, Exception):
                pass
        reply = "\n".join(r.text for r in turn.replies.values() if r.text)
        return {"ok": True, "reply": reply, "actions": self.completions_since(started)}

    async def _feed_turn(self, session: LinkSession, turn: MuseTurn) -> None:
        try:
            # Scoped to the panel's chat: an unfiltered subscription streams
            # the main chat and never delivers the side chat's events.
            async for event in session.subscribe_chat(self.chat_session_id):
                try:
                    turn.feed(event)
                except ValueError:
                    log.warning("turn feed rejected an event")
                    return
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # noqa: BLE001 - subscribe ended; turn may still settle
            log.warning("chat subscribe ended: %s", type(exc).__name__)


class NvimBridgeExecutor:
    """Executor for the SDK: queues nvim.* invokes for the plugin.

    Blocking is safe here: link_client runs run_command in a thread pool.
    Only the command name is ever logged.
    """

    def __init__(self, bridge: Bridge) -> None:
        self.bridge = bridge

    def run(self, command: str, params: dict, timeout_ms: int | None = None) -> dict:
        if command not in NVIM_COMMAND_SPECS:
            return {"ok": False, "error": f"unsupported command: {command}"}
        if not isinstance(params, dict):
            params = {}
        if timeout_ms is None:
            timeout_ms = DEFAULT_INVOKE_TIMEOUT_MS
        timeout_ms = max(1, min(int(timeout_ms), MAX_INVOKE_TIMEOUT_MS))
        log.info("invoke %s", command)
        started = time.monotonic()
        invoke = self.bridge.queue_invoke(command, params, timeout_ms)
        answered = invoke.event.wait(timeout=timeout_ms / 1000.0)
        if not answered or invoke.result is None:
            self.bridge.drop_invoke(invoke)
            self.bridge._record_completion(command)
            log.info("%s failed in %d ms", command, (time.monotonic() - started) * 1000)
            return {"ok": False, "error": "nvim unreachable"}
        result = invoke.result
        log.info("%s %s in %d ms", command, "ok" if result.get("ok") else "failed",
                 (time.monotonic() - started) * 1000)
        return result


# ---------------------------------------------------------------- HTTP shim

def make_handler(bridge: Bridge):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def _json(self, obj: dict, status: int = 200) -> None:
            body = json.dumps(obj).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _read_json(self) -> dict:
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                return {}
            if length <= 0 or length > MAX_BODY_BYTES:
                return {}
            try:
                data = json.loads(self.rfile.read(length) or b"{}")
            except (ValueError, OSError):
                return {}
            return data if isinstance(data, dict) else {}

        def do_GET(self):
            if self.path == "/healthz":
                self._json({
                    "ok": True,
                    "mode": "bridge",
                    "nvim_attached": bridge.nvim_attached(),
                    "registered": bridge.registered(),
                    "side_chat": bridge.chat_session_id is not None,
                })
            elif self.path == "/invoke-queue":
                bridge.record_poll()
                invokes = bridge.wait_invoke_queue(INVOKE_QUEUE_POLL_S)
                self._json({"invokes": [
                    {"id": inv.id, "command": inv.command, "params": inv.params,
                     "timeout_ms": inv.timeout_ms} for inv in invokes
                ]})
            else:
                self._json({"ok": False, "error": "unknown endpoint"}, status=404)

        def do_POST(self):
            body = self._read_json()
            if self.path == "/say":
                message = body.get("message")
                if not isinstance(message, str) or not message.strip():
                    self._json({"ok": False, "error": "message is required"}, status=400)
                    return
                result = bridge.do_say_sync(
                    message, body.get("context"), body.get("context_json"))
                self._json(result)
                return
            if self.path == "/invoke-result":
                invoke_id = body.get("id")
                if not isinstance(invoke_id, str) or not invoke_id:
                    self._json({"ok": False, "error": "id is required"}, status=400)
                    return
                if body.get("ok") is True:
                    result = {"ok": True, "payload": body.get("payload", {})}
                else:
                    error = body.get("error")
                    result = {"ok": False,
                              "error": error if isinstance(error, str) else "nvim command failed"}
                if bridge.complete_invoke(invoke_id, result) is None:
                    self._json({"ok": False, "error": "unknown invoke id"}, status=404)
                    return
                self._json({"ok": True})
                return
            self._json({"ok": False, "error": "unknown endpoint"}, status=404)

    return Handler


# ------------------------------------------------------------------ running

async def _run_real(bridge: Bridge) -> None:
    try:
        sdk_token = config.sdk_token()
    except ValueError as exc:
        log.warning("running without an SDK token: %s", exc)
        sdk_token = None
    service = Service(
        identity=identity.load_or_create(),
        executor=bridge.executor,
        sdk_token=sdk_token,
    )
    bridge.service = service
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(signum, service.stop)
    log.info("musegadget %s: bridge commands only", _sdk_version)
    await service.run()


async def _run_fake(bridge: Bridge, port: int) -> None:
    device = DeviceDescription(
        node_id="homelink-abcdef",
        display_name="bridge-test",
        version="0.1.0",
        commands=NVIM_COMMAND_SPECS,
    )

    async def _connect(url, headers):
        from websockets.asyncio.client import connect
        return await connect(
            f"ws://127.0.0.1:{port}/v1/noise?vm_id=fake-vm",
            additional_headers=headers,
            open_timeout=20, ping_interval=20, ping_timeout=20, max_size=None,
        )

    session = LinkSession(
        noise_host="127.0.0.1",
        vm_id="fake-vm",
        vm_auth_token="fake-token",
        device=device,
        run_command=bridge.executor.run,
        connect=_connect,
    )
    bridge.fake_session = session
    stop = bridge.stop_event
    assert stop is not None
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(signum, stop.set)
    log.info("fake-VM mode: connecting to ws://127.0.0.1:%d", port)
    while not stop.is_set():
        outcome = await session.run(stop)
        log.info("fake session ended: %s", outcome.value)
        if stop.is_set():
            break
        await asyncio.sleep(2)


async def _main_async(bridge: Bridge, fake_port: int | None) -> None:
    bridge.loop = asyncio.get_running_loop()
    bridge.stop_event = asyncio.Event()
    server = ThreadingHTTPServer(("0.0.0.0", PORT), make_handler(bridge))
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, name="bridge-http", daemon=True)
    thread.start()
    log.info("bridge HTTP shim on 0.0.0.0:%d", PORT)
    try:
        if fake_port is not None:
            await _run_fake(bridge, fake_port)
        else:
            await _run_real(bridge)
    finally:
        server.shutdown()
        server.server_close()


def main() -> int:
    global PORT
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=PORT)
    args = parser.parse_args()
    PORT = args.port
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    state_dir = os.environ.get("MUSE_BRIDGE_STATE_DIR")
    if state_dir:
        os.environ[config.STATE_DIR_ENV] = state_dir
    # service._session reads the module-global COMMAND_SPECS: restrict the
    # device to the nvim.* commands only.
    service_module.COMMAND_SPECS = NVIM_COMMAND_SPECS
    fake_port = os.environ.get("MUSE_BRIDGE_FAKEVM_PORT")
    bridge = Bridge()
    log.info("side chat configured: %s", bridge.chat_session_id is not None)
    try:
        asyncio.run(_main_async(bridge, int(fake_port) if fake_port else None))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
