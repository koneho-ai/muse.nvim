#!/usr/bin/env python3
"""Socket-based fake Muse VM for the muse.nvim link end-to-end test.

Listens on 127.0.0.1 on an ephemeral port (prints the port on stdout) and
implements just enough of the Muse VM: a Noise XX responder handshake, then
the control stream (POST /link-control), /chat/stream and /chat/subscribe.

Scenario (driven by the Lua client under test):
  1. Handshake, accept POST /link-control (200).
  2. Read link.register; assert node_id/platform/device_family and that
     nvim.list_buffers is in commands_v2; reply ok.
  3. Send link.invoke nvim.list_buffers; read link.result and verify the
     payload contains a buffers list.
  4. Handle POST /chat/stream; reply with a user-1 ack.
  5. Handle POST /chat/subscribe; send a scripted NDJSON sequence
     (agent.status thinking, delta.text_append "hello " + "world",
     delta.message_done "hello world", task.status completed).

After each milestone it rewrites the report file at --report with JSON
recording ONLY shapes/booleans, never token values:
  {"register_ok": bool, "invoke_ok": bool, "chat_ok": bool,
   "subscribe_ok": bool, "register": {"node_id": ..., "platform": ...,
   "device_family": ...}, "chat": {"message": ..., "device_id": ...}}

With FAKEVM_SESSION_ID set, the chat endpoints must also carry that side-
chat session id (report keys "chat_session_ok" / "subscribe_session_ok"),
the ack echoes it with is_thread true, and the events are stamped with it.

Usage:
  PYTHONPATH=<sdk src> .verify-venv/bin/python tests/link/fake_vm.py \
    --report /tmp/muse_fakevm_report.json
"""

import argparse
import asyncio
import json
import os
import sys

import websockets

from musegadget.link_client import MessageDecoder, encode_message
from musegadget.noise import (
    ApplicationResponse, BodyChunk, Header, NoiseFrameDecoder, NoiseXXResponder,
    ServiceFrame, encode_noise_frames,
)
from musegadget.noise.transport import decode_request_envelope, encode_response_envelope

NODE_ID = "homelink-abcdef"
# Optional expected side-chat session id (env FAKEVM_SESSION_ID). When set,
# /chat/stream must carry it, /chat/subscribe must carry it, the ack echoes
# it with is_thread true, and the events are stamped with it — mirroring
# the real server for a device-owned side chat. Unset: legacy behaviour.
EXPECTED_SESSION_ID = os.environ.get("FAKEVM_SESSION_ID") or None


class FakeVm:
    """Noise responder plus the control/chat streams, over a real socket."""

    def __init__(self, ws, report_path):
        self.ws = ws
        self.decoder = NoiseFrameDecoder()
        self.messages = MessageDecoder()
        self.report_path = report_path
        self.stream_id = 0
        self.report = {
            "register_ok": False, "invoke_ok": False,
            "chat_ok": False, "subscribe_ok": False,
            "chat_session_ok": False, "subscribe_session_ok": False,
        }

    def _write_report(self):
        with open(self.report_path, "w", encoding="utf-8") as f:
            json.dump(self.report, f)

    async def handshake(self):
        responder = NoiseXXResponder()
        responder.initialize()
        msg1 = await self.ws.recv()
        assert isinstance(msg1, bytes), "handshake message 1 must be binary"
        await self.ws.send(responder.read_message1_and_write_message2(msg1))
        msg3 = await self.ws.recv()
        assert isinstance(msg3, bytes), "handshake message 3 must be binary"
        responder.read_message3(msg3)
        self.send_cipher, self.recv_cipher = responder.split()

    async def next_frame(self):
        while True:
            raw = await self.ws.recv()
            assert isinstance(raw, bytes), "expected binary Noise frame"
            plain = self.recv_cipher.decrypt_with_ad(b"", raw)
            assembled = self.decoder.decode(plain)
            if assembled is not None:
                return decode_request_envelope(assembled)

    async def send_frame(self, frame):
        for chunk in encode_noise_frames(encode_response_envelope(frame)):
            await self.ws.send(self.send_cipher.encrypt_with_ad(b"", chunk))

    async def send_message(self, message):
        await self.send_frame(ServiceFrame.body_chunk(
            self.stream_id, BodyChunk(data=encode_message(message)),
        ))

    async def run(self):
        await self.handshake()
        # Dispatch loop: frames arrive for the control stream, /chat/stream
        # and /chat/subscribe in whatever order the client sends them.
        invoked = False
        while True:
            frame = await self.next_frame()
            if frame.kind == "request":
                req = frame.value
                if req.path == "/link-control":
                    assert req.verb == "POST" and req.end_body is False
                    self.stream_id = frame.stream_id
                    await self.send_frame(ServiceFrame.response(
                        self.stream_id, ApplicationResponse(status=200, end_body=False),
                    ))
                elif req.path == "/chat/stream":
                    assert req.verb == "POST"
                    body = json.loads(req.body)
                    # The plugin appends editor context after the
                    # message (separated by a blank line); accept that.
                    assert body["message"] == "hi" or body["message"].startswith("hi\n"), (
                        f"unexpected chat message: {body['message'][:80]!r}")
                    assert body["device_id"] == NODE_ID
                    assert body["output_modality"] == "text"
                    if EXPECTED_SESSION_ID:
                        assert body.get("session_id") == EXPECTED_SESSION_ID, (
                            f"chat missing side-chat session id: {body.get('session_id')!r}")
                        self.report["chat_session_ok"] = True
                    self.report["chat"] = {
                        "message": body["message"][:200], "device_id": body["device_id"],
                    }
                    self.report["chat_ok"] = True
                    self._write_report()
                    ack_result = {
                        "message_id": "user-1",
                        "reply_to_message_id": "user-1",
                    }
                    if EXPECTED_SESSION_ID:
                        ack_result["session_id"] = EXPECTED_SESSION_ID
                        ack_result["is_thread"] = True
                    await self.send_frame(ServiceFrame.response(
                        frame.stream_id, ApplicationResponse(
                            status=200,
                            body=json.dumps({"result": ack_result}).encode(),
                            end_body=True,
                        ),
                    ))
                elif req.path == "/chat/subscribe":
                    assert req.verb == "POST"
                    sub_body = json.loads(req.body)
                    if EXPECTED_SESSION_ID:
                        assert sub_body == {"session_id": EXPECTED_SESSION_ID}, (
                            f"subscribe body wrong: {sub_body!r}")
                        self.report["subscribe_session_ok"] = True
                    else:
                        assert sub_body == {}
                    await self.send_frame(ServiceFrame.response(
                        frame.stream_id, ApplicationResponse(
                            status=200,
                            headers=[Header("Content-Type", "application/x-ndjson")],
                            end_body=False,
                        ),
                    ))
                    self.report["subscribe_ok"] = True
                    self._write_report()
                    events = [
                        {"type": "event", "event": "agent.status",
                         "payload": {"activity_code": "thinking", "activity_text": "Thinking"}},
                        {"type": "event", "event": "delta.text_append",
                         "payload": {"message_id": "reply-1", "reply_to_message_id": "",
                                     "parent_message_id": "reply-1",
                                     "text": "hello "}},
                        {"type": "event", "event": "delta.text_append",
                         "payload": {"message_id": "reply-1", "reply_to_message_id": "",
                                     "parent_message_id": "reply-1",
                                     "text": "world"}},
                        {"type": "event", "event": "delta.message_done",
                         "payload": {"message_id": "reply-1", "reply_to_message_id": "",
                                     "parent_message_id": "reply-1",
                                     "display_text": "hello world"}},
                        {"type": "event", "event": "task.status",
                         "payload": {"status": "completed"}},
                    ]
                    if EXPECTED_SESSION_ID:
                        for event in events:
                            event["payload"]["session_id"] = EXPECTED_SESSION_ID
                    for index, event in enumerate(events):
                        last = index == len(events) - 1
                        await self.send_frame(ServiceFrame.body_chunk(
                            frame.stream_id,
                            BodyChunk(
                                data=(json.dumps(event) + "\n").encode(),
                                end_body=last,
                            ),
                        ))
                        await asyncio.sleep(0.05)
                else:
                    raise AssertionError(f"unexpected request path: {req.path}")
            elif frame.kind == "body_chunk" and frame.stream_id == self.stream_id:
                for message in self.messages.feed(frame.value.data):
                    if message.get("method") == "link.register":
                        params = message["params"]
                        assert params["node_id"] == NODE_ID, params
                        assert params["platform"] == "linux"
                        assert params["device_family"] == "homehub"
                        assert "nvim.list_buffers" in params["commands_v2"], (
                            "nvim.list_buffers missing from commands_v2")
                        self.report["register"] = {
                            "node_id": params["node_id"],
                            "platform": params["platform"],
                            "device_family": params["device_family"],
                        }
                        self.report["register_ok"] = True
                        self._write_report()
                        await self.send_message(
                            {"type": "res", "id": message["id"], "ok": True})
                        if not invoked:
                            invoked = True
                            await self.send_message({
                                "method": "link.invoke", "id": "inv-1",
                                "command": "nvim.list_buffers", "params": {},
                                "timeout_ms": 5000,
                            })
                    elif message.get("method") == "link.result":
                        assert message["id"] == "inv-1", message
                        assert message["ok"] is True, message
                        buffers = message["payload"]["buffers"]
                        assert isinstance(buffers, list), message["payload"]
                        assert len(buffers) >= 1, "expected at least one buffer"
                        self.report["invoke_ok"] = True
                        self._write_report()
                    else:
                        raise AssertionError(f"unexpected control message: {message}")
            elif frame.kind == "reset":
                # The client resetting a stream it no longer needs is fine.
                continue
            else:
                raise AssertionError(f"unexpected frame: {frame.kind} on {frame.stream_id}")


async def handler(websocket, report_path):
    vm = FakeVm(websocket, report_path)
    try:
        await vm.run()
    except websockets.exceptions.ConnectionClosed:
        pass


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--report", required=True)
    args = parser.parse_args()
    async with websockets.serve(
            lambda ws: handler(ws, args.report), "127.0.0.1", 0) as server:
        port = server.sockets[0].getsockname()[1]
        print(port, flush=True)
        await asyncio.Future()  # run forever; the runner kills us


if __name__ == "__main__":
    asyncio.run(main())
