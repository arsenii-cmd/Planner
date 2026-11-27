"""AES-256-GCM helper for the cloud sync channel (plannerd <-> planner.example.com).

Wire format, shared byte-for-byte with app/lib/crypto.dart:
    base64( nonce[12 bytes] || ciphertext || tag[16 bytes] )
No AAD: the only two parties that ever hold the key are the owner's own devices.
The server this blob passes through never sees the key or the plaintext.
"""

import base64
import json
import os

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

KEY_BYTES = 32
NONCE_BYTES = 12


def new_key() -> bytes:
    return os.urandom(KEY_BYTES)


class CloudCrypto:
    def __init__(self, key: bytes):
        if len(key) != KEY_BYTES:
            raise ValueError("cloud key must be %d bytes" % KEY_BYTES)
        self.aesgcm = AESGCM(key)

    def encrypt_bytes(self, data: bytes) -> bytes:
        nonce = os.urandom(NONCE_BYTES)
        return nonce + self.aesgcm.encrypt(nonce, data, None)

    def decrypt_bytes(self, data: bytes) -> bytes:
        nonce, ciphertext = data[:NONCE_BYTES], data[NONCE_BYTES:]
        return self.aesgcm.decrypt(nonce, ciphertext, None)

    def encrypt(self, obj) -> str:
        raw = self.encrypt_bytes(json.dumps(obj, ensure_ascii=False).encode())
        return base64.b64encode(raw).decode()

    def decrypt(self, blob_b64: str):
        return json.loads(self.decrypt_bytes(base64.b64decode(blob_b64)))
