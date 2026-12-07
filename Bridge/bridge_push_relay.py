"""Seal an APNs payload for the phone before it leaves the paired bridge."""
import base64
import hashlib
import json
import re
from dataclasses import dataclass
import os
import hmac
import urllib.request
from urllib.parse import urlsplit


DEFAULT_URL = "https://push.zayd.wtf"
USER_AGENT = "PrometheusBridge/1.1"
SETTING = "HERMES_MOBILE_PUSH_RELAY"


@dataclass(frozen=True)
class RelayConfig:
    url: str


def configured(env):
    url = env.get(SETTING, DEFAULT_URL).strip().rstrip("/")
    if not re.fullmatch(r"https://[A-Za-z0-9.-]+(:[0-9]{1,5})?", url):
        return None
    try:
        if urlsplit(url).port == 0:
            return None
    except ValueError:
        return None
    try:
        from cryptography.hazmat.primitives.asymmetric import x25519
    except ImportError:
        return None
    return RelayConfig(url)


def valid_registration(value, token, environment):
    if not isinstance(value, dict) or set(value) != {"id", "send", "publicKey"}:
        return False
    expected = hashlib.sha256((environment + "/" + token).encode()).hexdigest()
    if (value["id"] != expected or not isinstance(value["send"], str)
            or not re.fullmatch(r"[0-9a-f]{72}", value["send"])
            or not isinstance(value["publicKey"], str) or len(value["publicKey"]) != 44):
        return False
    try:
        from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
        public = X25519PublicKey.from_public_bytes(base64.b64decode(value["publicKey"], validate=True))
        X25519PrivateKey.generate().exchange(public)
        return True
    except (TypeError, ValueError, ImportError):
        return False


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
    clear = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8", errors="replace")
    ciphertext = AESGCM(symmetric).encrypt(nonce, clear, None)
    header = private.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    return base64.b64encode(header + nonce + ciphertext).decode("ascii")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def send(url, registration, payload, urgent=False, event_id=None, ttl=None):
    """The URL is operator configuration. Never take a relay URL from a registration."""
    if not url.startswith("https://"):
        raise ValueError("Push relay requires HTTPS")
    body = {"id": registration["id"], "sealed": seal(payload, registration["publicKey"]), "urgent": urgent}
    if ttl is not None:
        body["ttl"] = ttl
    # An opaque stable ID lets a bridge retry or read the APNs result without duplicating a queued alert.
    message = event_id.encode() if event_id else os.urandom(32)
    body["message"] = hmac.digest(registration["send"].encode(), message, "sha256").hex()
    req = urllib.request.Request(url.rstrip("/") + "/send", data=json.dumps(body).encode(),
                                 headers={"User-Agent": USER_AGENT, "Authorization": "Bearer " + registration["send"],
                                          "Content-Type": "application/json"})
    with urllib.request.build_opener(NoRedirect()).open(req, timeout=10) as response:
        if response.status == 200:
            receipt = json.loads(response.read(1024))
            if not isinstance(receipt, dict) or receipt.get("apns") != 200:
                raise OSError("Missing APNs acceptance receipt")
        return response.status
