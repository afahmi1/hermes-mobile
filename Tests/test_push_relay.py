import base64
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import MagicMock, patch

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_push_relay as relay


class RelayClientTests(unittest.TestCase):
    def test_send_contains_envelope_and_device_bound_credential(self):
        public = X25519PrivateKey.generate().public_key().public_bytes_raw()
        registration = {"id": "route", "send": "credential", "publicKey": base64.b64encode(public).decode()}
        payload = {"aps": {"alert": {"body": "private chat text"}}}
        response = MagicMock()
        response.__enter__.return_value.status = 202
        with patch.object(relay.urllib.request, "build_opener") as opener:
            opener.return_value.open.return_value = response
            self.assertEqual(relay.send("https://relay.example", registration, payload, urgent=True), 202)
            request = opener.return_value.open.call_args.args[0]
        self.assertEqual(request.full_url, "https://relay.example/send")
        self.assertEqual(request.get_header("Authorization"), "Bearer credential")
        self.assertNotIn(b"private chat text", request.data)
        self.assertNotIn(b"publicKey", request.data)
        envelope = json.loads(request.data)
        self.assertTrue(envelope["urgent"])
        self.assertGreater(len(base64.b64decode(envelope["sealed"], validate=True)), 60)
        with self.assertRaises(ValueError):
            relay.send("http://relay.example", registration, payload)


if __name__ == "__main__":
    unittest.main()
