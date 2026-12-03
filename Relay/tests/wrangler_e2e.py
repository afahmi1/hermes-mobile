"""Exercise the local Worker, Durable Object and queue against an APNs service binding."""
import base64
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec, utils, x25519
from cryptography.hazmat.primitives.serialization import Encoding, PrivateFormat, NoEncryption, PublicFormat

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root.parent / "Bridge"))
from bridge_push_relay import seal

with tempfile.TemporaryDirectory() as folder:
    tmp = Path(folder)
    config = json.loads((root/"wrangler.jsonc").read_text())
    config["main"] = str(root/"worker.mjs")
    config["services"] = [{"binding": "APNS_STUB", "service": "apns-stub"}]
    (tmp/"worker.json").write_text(json.dumps(config))
    (tmp/"stub.json").write_text(json.dumps({"name":"apns-stub","main":"stub.mjs",
        "compatibility_date":config["compatibility_date"]}))
    (tmp/"stub.mjs").write_text("""
export default {async fetch(request) {
 const body = await request.json();
 if (!request.headers.get('authorization')?.startsWith('bearer ')) return new Response(null,{status:403});
 if (body.relayChallenge) console.log('TEST_PROOF '+body.relayChallenge);
 if (body.sealed && body.aps['mutable-content'] === 1) console.log('TEST_DELIVERY '+body.sealed);
 return new Response(null,{status:200});
}};
""")
    key = ec.generate_private_key(ec.SECP256R1()).private_bytes(Encoding.PEM,PrivateFormat.PKCS8,NoEncryption()).decode()
    (tmp/".dev.vars").write_text('AUTH_KEY='+base64.b64encode(os.urandom(32)).decode()+'\nROUTING_KEY='+base64.b64encode(os.urandom(32)).decode()+'\nAPNS_KEY_ID=test\nAPNS_KEY="'+key+'"\n')
    with socket.socket() as sock:
        sock.bind(("127.0.0.1",0))
        port = sock.getsockname()[1]
    base = f"http://127.0.0.1:{port}"
    def post(path, body, token=""):
        req = urllib.request.Request(base+path, json.dumps(body).encode(),
            headers={"Content-Type":"application/json","Authorization":"Bearer "+token})
        with urllib.request.urlopen(req,timeout=5) as response:
            return json.load(response)
    def wait(fn):
        deadline = time.monotonic()+45
        while time.monotonic() < deadline:
            try:
                value = fn()
                if value: return value
            except (OSError, IndexError):
                pass
            if proc.poll() is not None: break
            time.sleep(.2)
        raise RuntimeError("Wrangler check failed: "+(tmp/"log").read_text()[-3500:])
    with (tmp/"log").open("w") as log:
        proc = subprocess.Popen(["wrangler","dev","--local","--ip","127.0.0.1","--port",str(port),
            "-c","worker.json","-c","stub.json"],cwd=tmp,stdout=log,stderr=subprocess.STDOUT,
            start_new_session=True,env={**os.environ,"WRANGLER_SEND_METRICS":"false"})
        try:
            wait(lambda: urllib.request.urlopen(base+"/health",timeout=2).read())
            nonce = "b"*64
            signer = ec.generate_private_key(ec.SECP256R1())
            public = signer.public_key().public_bytes(Encoding.X962,PublicFormat.UncompressedPoint)
            route = post("/register",{"token":"a"*64,"environment":"sandbox","scope":"d"*64,"nonce":nonce,"signingKey":base64.b64encode(public).decode()})
            proof = wait(lambda:(tmp/"log").read_text().split("TEST_PROOF ")[1].split()[0])
            der = signer.sign("/".join([route["id"],nonce,proof]).encode(),ec.ECDSA(hashes.SHA256()))
            signature = base64.b64encode(b"".join(n.to_bytes(32,"big") for n in utils.decode_dss_signature(der))).decode()
            credentials = post("/confirm",{**route,"nonce":nonce,"proof":proof,"signature":signature})
            device = x25519.X25519PrivateKey.generate()
            public = base64.b64encode(device.public_key().public_bytes_raw()).decode()
            blob = seal(json.loads((root/"tests/preview.json").read_text()), public)
            post("/send",{**route,"message":"a"*64,"sealed":blob,"urgent":True},credentials["send"])
            delivered = wait(lambda:(tmp/"log").read_text().split("TEST_DELIVERY ")[1].split()[0])
            assert delivered == blob
            assert wait(lambda:post("/send",{**route,"message":"a"*64,"sealed":blob},credentials["send"]).get("apns")) == 200
            fixture = tmp / "fixture"
            subprocess.run(["swiftc",root.parent/"App/PushShared/RelayEnvelope.swift",root.parent/"App/PushShared/RelayDeviceKey.swift",root.parent/"App/PushShared/NotificationActions.swift",
                            root.parent/"App/NotificationService/NotificationService.swift",root/"tests/DecryptFixture.swift",
                            "-o",fixture],check=True)
            subprocess.run([fixture,base64.b64encode(device.private_bytes_raw()).decode(),delivered],check=True)
            post("/revoke",route,credentials["revoke"])
            try: post("/send",{**route,"sealed":"A"*120},credentials["send"])
            except urllib.error.HTTPError as error: assert error.code == 403
            else: raise AssertionError("revoked credential accepted")
            print("Local registration, queued APNs delivery and revocation passed")
        except Exception:
            print((tmp/"log").read_text()[-4500:])
            raise
        finally:
            if proc.poll() is None: os.killpg(proc.pid,signal.SIGTERM)
            proc.wait(timeout=10)
