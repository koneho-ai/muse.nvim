"""Generate test vectors for the Lua Noise XX crypto layer.

Run with the scratch venv (system python lacks cryptography):
    ~/workspace/muse-gadget-nvim/.verify-venv/bin/python tests/link/gen_vectors.py

Emits tests/link/vectors.json next to this script. All values come from the
Python SDK's own primitives (musegadget.noise.noise_xx) and the
`cryptography` library, so the Lua port must match them byte-for-byte.
"""

import hashlib
import hmac as stdlib_hmac
import json
import os
import sys

sys.path.insert(0, os.path.expanduser("~/workspace/gadgets/muse-gadget-sdk/linux/src"))

from cryptography.hazmat.primitives.asymmetric import x25519
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives import serialization

from musegadget.noise.noise_xx import (
    X25519_LOW_ORDER_POINTS,
    _hkdf,
)

HERE = os.path.dirname(os.path.abspath(__file__))


def hx(b: bytes) -> str:
    return b.hex()


def main() -> None:
    vectors = {}

    # SHA-256
    vectors["sha256"] = {
        "abc": hx(hashlib.sha256(b"abc").digest()),
        "empty": hx(hashlib.sha256(b"").digest()),
        "long": hx(hashlib.sha256(b"a" * 1000000).digest()),
    }

    # HMAC-SHA-256 (RFC 4231 test cases 1 and 2)
    vectors["hmac_sha256"] = [
        {
            "key": hx(b"\x0b" * 20),
            "msg": hx(b"Hi There"),
            "out": hx(stdlib_hmac.new(b"\x0b" * 20, b"Hi There", hashlib.sha256).digest()),
        },
        {
            "key": hx(b"Jefe"),
            "msg": hx(b"what do ya want for nothing?"),
            "out": hx(stdlib_hmac.new(b"Jefe", b"what do ya want for nothing?", hashlib.sha256).digest()),
        },
        {
            "key": hx(b"key"),
            "msg": hx(b"The quick brown fox jumps over the lazy dog"),
            "out": hx(stdlib_hmac.new(b"key", b"The quick brown fox jumps over the lazy dog", hashlib.sha256).digest()),
        },
    ]

    # Noise HKDF variant (NOT RFC 5869) for a fixed ck/ikm
    ck = bytes(range(32))
    ikm = bytes(range(32, 64))
    hkdf2 = _hkdf(ck, ikm, 2)
    hkdf3 = _hkdf(ck, ikm, 3)
    vectors["hkdf"] = {
        "ck": hx(ck),
        "ikm": hx(ikm),
        "n2": [hx(o) for o in hkdf2],
        "n3": [hx(o) for o in hkdf3],
    }

    # AES-256-GCM (cryptography AESGCM layout: ciphertext || 16-byte tag)
    key = bytes(range(32))
    nonce = bytes(range(12))
    vectors["aesgcm"] = [
        {
            "key": hx(key),
            "nonce": hx(nonce),
            "plaintext": hx(b"hello noise"),
            "ad": hx(b"associated-data"),
            "ciphertext": hx(AESGCM(key).encrypt(nonce, b"hello noise", b"associated-data")),
        },
        {
            "key": hx(key),
            "nonce": hx(nonce),
            "plaintext": hx(b""),
            "ad": hx(b""),
            "ciphertext": hx(AESGCM(key).encrypt(nonce, b"", b"")),
        },
        {
            "key": hx(bytes(range(32, 64))),
            "nonce": hx(bytes(range(12, 24))),
            "plaintext": hx(b"A" * 100),
            "ad": hx(b""),
            "ciphertext": hx(AESGCM(bytes(range(32, 64))).encrypt(bytes(range(12, 24)), b"A" * 100, b"")),
        },
    ]

    # X25519 DH of two FIXED keypairs
    priv_a = bytes(range(1, 33))
    priv_b = bytes(range(33, 65))
    pub_a = x25519.X25519PrivateKey.from_private_bytes(priv_a).public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    pub_b = x25519.X25519PrivateKey.from_private_bytes(priv_b).public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    shared_ab = x25519.X25519PrivateKey.from_private_bytes(priv_a).exchange(
        x25519.X25519PublicKey.from_public_bytes(pub_b))
    shared_ba = x25519.X25519PrivateKey.from_private_bytes(priv_b).exchange(
        x25519.X25519PublicKey.from_public_bytes(pub_a))
    assert shared_ab == shared_ba
    vectors["x25519"] = {
        "priv_a": hx(priv_a),
        "pub_a": hx(pub_a),
        "priv_b": hx(priv_b),
        "pub_b": hx(pub_b),
        "shared": hx(shared_ab),
    }

    # Low-order points (all 7, exact bytes from the SDK)
    vectors["low_order_points"] = [hx(p) for p in X25519_LOW_ORDER_POINTS]

    out_path = os.path.join(HERE, "vectors.json")
    with open(out_path, "w") as f:
        json.dump(vectors, f, indent=2)
        f.write("\n")
    print(f"wrote {out_path}")


if __name__ == "__main__":
    main()
