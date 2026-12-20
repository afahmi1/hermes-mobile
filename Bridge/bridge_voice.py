"""Prometheus voice mode: speech transport, per-device sessions and live-turn policy."""

import json
import struct


_HEADER = struct.Struct(">BI")
MAX_FRAME = 1024 * 1024


def frame(kind, payload):
    return _HEADER.pack(kind, len(payload)) + payload


def event(kind, **fields):
    return frame(1, json.dumps({"type": kind, **fields}, ensure_ascii=False, separators=(",", ":")).encode())


class FrameReader:
    """Decode arbitrary HTTP read boundaries without changing the frame payloads."""

    def __init__(self):
        self.pending = bytearray()

    def feed(self, chunk):
        self.pending.extend(chunk)
        offset = 0
        frames = []
        while len(self.pending) - offset >= _HEADER.size:
            kind, length = _HEADER.unpack_from(self.pending, offset)
            if length > MAX_FRAME:
                raise ValueError("Oversized speech frame")
            start = offset + _HEADER.size
            if len(self.pending) < start + length:
                break
            offset = start + length
            frames.append((kind, bytes(self.pending[start:offset])))
        del self.pending[:offset]
        return frames
