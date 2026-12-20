"""Shared cross-language voice wire fixture."""
import _isolation  # noqa: F401
import json
import struct
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "Bridge"))
import bridge_voice as voice


class VoiceFrames(unittest.TestCase):
    def test_fixture_relay_matches_bytes_and_parsed_reference_at_every_split(self):
        fixture = ROOT / "docs" / "voice" / "fixtures"
        wire = (fixture / "stream.bin").read_bytes()
        expected = json.loads((fixture / "stream.expected.json").read_text())
        for step in (1, 7, len(wire)):
            with self.subTest(step=step):
                reader = voice.FrameReader()
                relay, frames, pcm_bytes = bytearray(), [], 0
                for i in range(0, len(wire), step):
                    for kind, payload in reader.feed(wire[i:i + step]):
                        relay.extend(voice.frame(kind, payload))
                        if kind == 1:
                            frames.append({"frame": "event", "json": json.loads(payload)})
                        elif kind == 2:
                            pcm_bytes += len(payload)
                            frames.append({"frame": "pcm", "bytes": len(payload),
                                           "first": payload[0], "last": payload[-1]})
                self.assertFalse(reader.pending)
                self.assertEqual(relay, wire)
                self.assertEqual({"total_bytes": len(relay), "frames": frames, "pcm_bytes": pcm_bytes}, expected)

    def test_unknown_frame_does_not_desync_and_large_frame_is_rejected(self):
        reader = voice.FrameReader()
        self.assertEqual(reader.feed(voice.frame(99, b"skip") + voice.frame(2, b"\x01\x00")),
                         [(99, b"skip"), (2, b"\x01\x00")])
        with self.assertRaisesRegex(ValueError, "Oversized"):
            reader.feed(struct.pack(">BI", 1, voice.MAX_FRAME + 1))
