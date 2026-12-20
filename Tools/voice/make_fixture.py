#!/usr/bin/env python3
"""Writes docs/voice/fixtures/stream.bin and stream.expected.json: one framed voice stream that
both halves must parse the same way. Deterministic. Planner-owned."""
import json, struct, pathlib
out = pathlib.Path(__file__).resolve().parents[2] / "docs/voice/fixtures"
def ev(d): b = json.dumps(d, separators=(",", ":"), ensure_ascii=False).encode(); return bytes([1]) + struct.pack(">I", len(b)) + b
def pcm(n, seed): b = bytes(((i * 7 + seed) % 251) for i in range(n)); return bytes([2]) + struct.pack(">I", n) + b
frames = [
 ("event", {"type": "sentence_start", "index": 0, "utterance_id": "u_ack1", "turn_id": "turn_a", "kind": "ack", "spoken": "Checking that now."}),
 ("pcm", 4800, 1), ("pcm", 9600, 2),
 ("event", {"type": "keepalive"}),
 ("event", {"type": "sentence_start", "index": 1, "utterance_id": "u_r1", "turn_id": "turn_a", "kind": "reply", "spoken": "I found it. It’s in the scroll handler — café test."}),
 ("pcm", 15360, 3), ("pcm", 2, 4), ("pcm", 15360, 5),
 ("event", {"type": "turn_end", "turn_id": "turn_a"}),
 ("event", {"type": "sentence_start", "index": 2, "utterance_id": "u_r2", "turn_id": "turn_b", "kind": "reply", "spoken": "This one gets cut off."}),
 ("pcm", 7680, 6),
 ("event", {"type": "flushed"}),
 ("event", {"type": "future_event_clients_must_ignore", "x": 1}),
 ("event", {"type": "end"}),
]
blob = b""; exp = []
for f in frames:
    if f[0] == "event": blob += ev(f[1]); exp.append({"frame": "event", "json": f[1]})
    else: blob += pcm(f[1], f[2]); exp.append({"frame": "pcm", "bytes": f[1], "first": (f[2]) % 251, "last": ((f[1] - 1) * 7 + f[2]) % 251})
(out / "stream.bin").write_bytes(blob)
(out / "stream.expected.json").write_text(json.dumps({"total_bytes": len(blob), "pcm_bytes": sum(e["bytes"] for e in exp if e["frame"] == "pcm"), "frames": exp}, indent=1, ensure_ascii=False) + "\n")
print(len(blob), len(exp))
