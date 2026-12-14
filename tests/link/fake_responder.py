"""Fake Noise XX responder for testing the Lua initiator end to end.

Run with the scratch venv:
    PYTHONPATH=~/workspace/gadgets/muse-gadget-sdk/linux/src \
        ~/workspace/muse-gadget-nvim/.verify-venv/bin/python tests/link/fake_responder.py

Listens on 127.0.0.1 on an ephemeral port, prints the port as
"PORT <n>" to stdout, accepts one TCP connection, runs the Python SDK's
NoiseXXResponder handshake, then verifies the transport keys:
  - reads one Lua-encrypted frame (len("hello-from-lua") + 16 tag bytes)
    and decrypts it with the responder's receive cipher,
  - encrypts "hello-from-python" with the responder's send cipher and
    sends it back raw.
Prints HANDSHAKE OK or HANDSHAKE FAIL and exits 0 / 1.
"""

import socket
import sys
import os

sys.path.insert(0, os.path.expanduser("~/workspace/gadgets/muse-gadget-sdk/linux/src"))

from musegadget.noise.noise_xx import NoiseXXResponder

LUA_MSG = b"hello-from-lua"
PY_MSG = b"hello-from-python"


def recv_exact(conn, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError(f"connection closed after {len(buf)}/{n} bytes")
        buf += chunk
    return bytes(buf)


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(1)
    port = srv.getsockname()[1]
    print(f"PORT {port}", flush=True)
    try:
        conn, _addr = srv.accept()
    except KeyboardInterrupt:
        srv.close()
        return 1
    conn.settimeout(10)
    try:
        responder = NoiseXXResponder()
        responder.initialize()

        msg1 = recv_exact(conn, 32)
        msg2 = responder.read_message1_and_write_message2(msg1)
        conn.sendall(msg2)

        msg3 = recv_exact(conn, 64)
        responder.read_message3(msg3)
        send_cipher, recv_cipher = responder.split()

        frame = recv_exact(conn, len(LUA_MSG) + 16)
        plaintext = recv_cipher.decrypt_with_ad(b"", frame)
        if plaintext != LUA_MSG:
            print(f"HANDSHAKE FAIL: lua frame decrypted to {plaintext!r}", flush=True)
            return 1

        reply = send_cipher.encrypt_with_ad(b"", PY_MSG)
        conn.sendall(reply)
        print("HANDSHAKE OK", flush=True)
        return 0
    except Exception as exc:  # noqa: BLE001 - report any failure plainly
        print(f"HANDSHAKE FAIL: {type(exc).__name__}: {exc}", flush=True)
        return 1
    finally:
        conn.close()
        srv.close()


if __name__ == "__main__":
    sys.exit(main())
