"""Seal an APNs payload for the phone before it leaves the paired bridge."""
import base64
import json
import os
import urllib.request


def seal(payload, public_key):
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    from cryptography.hazmat.primitives.kdf.hkdf import HKDF
    from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

    private = X25519PrivateKey.generate()
    peer = X25519PublicKey.from_public_bytes(base64.b64decode(public_key, validate=True))
    symmetric = HKDF(algorithm=hashes.SHA256(), length=32, salt=None,
                     info=b"Prometheus push v1").derive(private.exchange(peer))
    nonce = os.urandom(12)
    clear = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode()
    ciphertext = AESGCM(symmetric).encrypt(nonce, clear, None)
    header = private.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    return base64.b64encode(header + nonce + ciphertext).decode("ascii")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def send(url, registration, payload, urgent=False):
    """The URL is operator configuration. Never take a relay URL from a registration."""
    if not url.startswith("https://"):
        raise ValueError("Push relay requires HTTPS")
    body = {"id": registration["id"], "sealed": seal(payload, registration["publicKey"]), "urgent": urgent}
    req = urllib.request.Request(url.rstrip("/") + "/send", data=json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + registration["send"],
                                          "Content-Type": "application/json"})
    with urllib.request.build_opener(NoRedirect()).open(req, timeout=10) as response:
        return response.status
