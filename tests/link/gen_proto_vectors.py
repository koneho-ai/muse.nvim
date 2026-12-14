#!/usr/bin/env python3
"""Generate byte-exact test vectors for the Lua Noise proto/framing/envelope
port, from the reference Python implementation.

Run with the scratch venv (which has cryptography):
    PYTHONPATH=~/workspace/gadgets/muse-gadget-sdk/linux/src \
        ~/workspace/muse-gadget-nvim/.verify-venv/bin/python \
        tests/link/gen_proto_vectors.py

Emits tests/link/proto_vectors.json. All byte strings are hex-encoded.
No credentials are read or used.
"""

import json
import os
import sys

sys.path.insert(
    0, os.path.expanduser("~/workspace/gadgets/muse-gadget-sdk/linux/src")
)

from musegadget.noise._proto import (
    encode_varint,
    int32_field,
    signed_int64_value,
)
from musegadget.noise.envelope import (
    ApplicationRequest,
    ApplicationResponse,
    BodyChunk,
    Header,
    Reset,
    ResetCode,
    ServiceFrame,
    ServiceRequest,
    ServiceResponse,
    ServiceType,
    encode_application_request,
    encode_application_response,
    encode_service_frame,
    encode_service_request,
    encode_service_response,
)
from musegadget.noise.framing import (
    NoiseTransportFrame,
    encode_noise_frame,
    encode_noise_frames,
)

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "proto_vectors.json")


def hx(b: bytes) -> str:
    return b.hex()


def main() -> None:
    vectors = {}

    # --- varints: unsigned values, as decimal strings (some exceed 2^53) ---
    vectors["varints"] = [
        {"value": str(v), "hex": hx(encode_varint(v))}
        for v in (0, 1, 127, 128, 300, 2**32, 2**63 - 1, 2**64 - 1)
    ]

    # --- negative int64 values, encoded as their two's-complement varint ---
    vectors["int64"] = [
        {"value": str(v), "hex": hx(encode_varint(signed_int64_value(v)))}
        for v in (-1, -(2**63))
    ]

    # --- int32 -1: sign-extended to 64 bits, so a 10-byte varint ---
    vectors["int32_neg1_field"] = {
        "field": 1,
        "value": -1,
        "hex": hx(int32_field(1, -1)),
    }

    # --- NoiseTransportFrame with a negative chunk_id ---
    frame = NoiseTransportFrame(
        chunk_id=-1234567890123456789,
        chunk_index=3,
        total_chunks=5,
        payload=b"\x00\xff\x10hello",
    )
    vectors["frame_neg_chunk_id"] = {
        "chunk_id": str(frame.chunk_id),
        "chunk_index": frame.chunk_index,
        "total_chunks": frame.total_chunks,
        "payload_hex": hx(frame.payload),
        "hex": hx(encode_noise_frame(frame)),
    }

    # --- 200,000-byte payload split (deterministic payload + chunk id) ---
    payload = bytes(i % 256 for i in range(200000))
    split = encode_noise_frames(payload, chunk_id=424242)
    vectors["split_200k"] = {
        "payload_len": len(payload),
        "payload_pattern": "bytes(i % 256 for i in range(200000))",
        "chunk_id": 424242,
        "chunk_count": len(split),
        "first_frame_hex": hx(split[0]),
        "last_frame_hex": hx(split[-1]),
    }

    # --- empty payload split (exactly one frame, empty payload) ---
    empty_split = encode_noise_frames(b"", chunk_id=99)
    vectors["split_empty"] = {
        "chunk_id": 99,
        "chunk_count": len(empty_split),
        "hex": hx(empty_split[0]),
    }

    # --- ApplicationRequest: POST /chat/stream, 2 headers, body, end_body ---
    app_req = ApplicationRequest(
        verb="POST",
        path="/chat/stream",
        headers=[
            Header(key="content-type", value="application/json"),
            Header(key="x-device-id", value="homelink-abc123"),
        ],
        body=b'{"message":"hello"}',
        end_body=True,
    )
    vectors["app_request"] = {
        "verb": app_req.verb,
        "path": app_req.path,
        "headers": [{"key": h.key, "value": h.value} for h in app_req.headers],
        "body_hex": hx(app_req.body),
        "end_body": app_req.end_body,
        "hex": hx(encode_application_request(app_req)),
    }

    # --- ApplicationResponse: status 200 with body ---
    app_resp = ApplicationResponse(
        status=200,
        headers=[Header(key="content-type", value="application/json")],
        body=b'{"ok":true}',
        end_body=True,
    )
    vectors["app_response"] = {
        "status": app_resp.status,
        "headers": [{"key": h.key, "value": h.value} for h in app_resp.headers],
        "body_hex": hx(app_resp.body),
        "end_body": app_resp.end_body,
        "hex": hx(encode_application_response(app_resp)),
    }

    # --- ServiceFrames, one per kind, all on stream 7 ---
    req_frame = ServiceFrame.request(7, app_req)
    resp_frame = ServiceFrame.response(7, app_resp)
    chunk_frame = ServiceFrame.body_chunk(
        7, BodyChunk(data=b"chunk-data", end_body=True)
    )
    reset_frame = ServiceFrame.reset(
        7, Reset(code=ResetCode.TIMEOUT, reason="deadline exceeded")
    )
    vectors["service_frames"] = {
        "request": {"stream_id": 7, "kind": "request", "hex": hx(encode_service_frame(req_frame))},
        "response": {"stream_id": 7, "kind": "response", "hex": hx(encode_service_frame(resp_frame))},
        "body_chunk": {"stream_id": 7, "kind": "body_chunk", "hex": hx(encode_service_frame(chunk_frame))},
        "reset": {"stream_id": 7, "kind": "reset", "hex": hx(encode_service_frame(reset_frame))},
    }
    vectors["body_chunk"] = {
        "data_hex": hx(b"chunk-data"),
        "end_body": True,
    }
    vectors["reset"] = {"code": int(ResetCode.TIMEOUT), "reason": "deadline exceeded"}

    # --- ServiceRequest with service=vault, wrapping the request frame ---
    svc_req_vault = ServiceRequest(
        service=ServiceType.SERVICE_VAULT, payload=encode_service_frame(req_frame)
    )
    vectors["service_request_vault"] = {
        "service": "vault",
        "payload_hex": hx(svc_req_vault.payload),
        "hex": hx(encode_service_request(svc_req_vault)),
    }

    # --- ServiceRequest with service=daemon (omitted on the wire) ---
    svc_req_daemon = ServiceRequest(
        service=ServiceType.SERVICE_DAEMON, payload=b"abc"
    )
    vectors["service_request_daemon"] = {
        "service": "daemon",
        "payload_hex": hx(svc_req_daemon.payload),
        "hex": hx(encode_service_request(svc_req_daemon)),
    }

    # --- ServiceResponse wrapping the response frame ---
    svc_resp = ServiceResponse(payload=encode_service_frame(resp_frame))
    vectors["service_response"] = {
        "payload_hex": hx(svc_resp.payload),
        "hex": hx(encode_service_response(svc_resp)),
    }
    vectors["service_response_empty_hex"] = hx(encode_service_response(ServiceResponse(payload=b"")))

    with open(OUT, "w") as f:
        json.dump(vectors, f, indent=2)
        f.write("\n")
    print(f"wrote {OUT}")


if __name__ == "__main__":
    main()
