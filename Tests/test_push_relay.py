import base64
import hashlib
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import MagicMock, patch

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PublicKey
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_push_relay as relay


class RelayClientTests(unittest.TestCase):
    def test_registration_checks_exact_credential_and_x25519_public_key(self):
        token = "ab" * 32
        public = X25519PrivateKey.generate().public_key().public_bytes_raw()
        row = {"id": hashlib.sha256(("sandbox/" + token).encode()).hexdigest(), "send": "a" * 72,
               "publicKey": base64.b64encode(public).decode()}
        self.assertTrue(relay.valid_registration(row, token, "sandbox"))
        self.assertFalse(relay.valid_registration(dict(row, send="-" * 72), token, "sandbox"))
        self.assertFalse(relay.valid_registration(dict(row, publicKey="A" * 8000), token, "sandbox"))
        self.assertFalse(relay.valid_registration(dict(row, publicKey=base64.b64encode(bytes(32)).decode()), token, "sandbox"))

    def test_seal_round_trips_utf8_and_uses_fresh_keys_and_nonces(self):
        key = X25519PrivateKey.generate()
        public = base64.b64encode(key.public_key().public_bytes_raw()).decode()
        first = base64.b64decode(relay.seal({"text": "通知 🚀 \ud800"}, public))
        second = base64.b64decode(relay.seal({"text": "通知 🚀 \ud800"}, public))
        self.assertNotEqual(first[:32], second[:32])
        self.assertNotEqual(first[32:44], second[32:44])
        shared = key.exchange(X25519PublicKey.from_public_bytes(first[:32]))
        secret = HKDF(algorithm=hashes.SHA256(), length=32, salt=None, info=b"Prometheus push v1").derive(shared)
        clear = AESGCM(secret).decrypt(first[32:44], first[44:], None)
        self.assertEqual(json.loads(clear), {"text": "通知 🚀 ?"})

    def test_config_rejects_unusable_port(self):
        for port in (0, 65536):
            self.assertIsNone(relay.configured({relay.SETTING: f"https://relay.example:{port}"}))
        self.assertIsNotNone(relay.configured({relay.SETTING: "https://relay.example:444"}))

    def test_send_contains_envelope_and_device_bound_credential(self):
        public = X25519PrivateKey.generate().public_key().public_bytes_raw()
        registration = {"id": "route", "send": "credential", "publicKey": base64.b64encode(public).decode()}
        payload = {"aps": {"alert": {"body": "private chat text"}}}
        response = MagicMock()
        response.__enter__.return_value.status = 202
        with patch.object(relay.urllib.request, "build_opener") as opener:
            opener.return_value.open.return_value = response
            self.assertEqual(relay.send("https://relay.example", registration, payload, urgent=True, ttl=60), 202)
            request = opener.return_value.open.call_args.args[0]
            response.__enter__.return_value.status = 200
            response.__enter__.return_value.read.return_value = b"[]"
            with self.assertRaisesRegex(OSError, "Missing APNs acceptance receipt"):
                relay.send("https://relay.example", registration, payload)
        self.assertEqual(request.full_url, "https://relay.example/send")
        self.assertEqual(request.get_header("Authorization"), "Bearer credential")
        self.assertNotIn(b"private chat text", request.data)
        self.assertNotIn(b"publicKey", request.data)
        envelope = json.loads(request.data)
        self.assertTrue(envelope["urgent"])
        self.assertEqual(envelope["ttl"], 60)
        self.assertGreater(len(base64.b64decode(envelope["sealed"], validate=True)), 60)
        with self.assertRaises(ValueError):
            relay.send("http://relay.example", registration, payload)


if __name__ == "__main__":
    unittest.main()
