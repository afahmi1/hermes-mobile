"""Measure a recent photo in a disposable Hermes chat. Run with Hermes Python.

Use --bridge /path/to/Bridge to compare revisions. Includes storage, authorization
of the file reference, image processing and in-memory HTTP framing. Excludes the
network, device authentication and client decode.
"""
import argparse
from contextlib import closing
from pathlib import Path
import statistics
import sys
import time
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bridge", type=Path, default=ROOT / "Bridge")
    args = parser.parse_args()
    sys.path[:0] = [str(args.bridge.resolve()), str(ROOT / "Tests")]
    import _isolation  # noqa: F401
    import hermes_mobile_bridge as bridge
    from hermes_state import SessionDB
    from test_chat_tiles import ChatTileTests

    fixture = ChatTileTests()
    fixture.setUp()
    try:
        fixture.photo_fixture()
        with closing(SessionDB(fixture.root / "state.db")) as db:
            db.create_session("demo", source="cli")
            for i in range(1000):
                db.append_message("demo", "assistant", "earlier message %d " % i + "x" * 512)
            db.append_message("demo", "assistant", f"MEDIA:{fixture.photo}")
        url = "/m/chat/default/demo/media/" + bridge.transcript._digest(fixture.photo)
        from test_compression import Reply

        def request(headers):
            reply = Reply(None, path=url)
            reply.headers.update(headers)
            start = time.perf_counter()
            reply.chat_route(url, {})
            elapsed = 1000 * (time.perf_counter() - start)
            status = int(reply.wfile.getvalue().split()[1])
            response, data = reply.parts()
            return elapsed, status, response, data

        with patch.object(bridge, "profile_home", return_value=fixture.root):
            original = fixture.photo.read_bytes()
            assert request({})[3] == original
            hint = {"X-Hermes-Preview": "tile-v1"}
            cold, status, response, data = request(hint)
            assert status == 200 and data
            print(f"first preview {cold:.2f} ms, {len(data)} bytes")
            conditional = dict(hint)
            if "etag" in response:
                conditional["If-None-Match"] = response["etag"]
            timings = {"original": [], "preview": [], "reopen": []}
            for _ in range(15):
                for name, headers in zip(timings, ({}, hint, conditional)):
                    elapsed, status, _, body = request(headers)
                    unchanged = name == "reopen" and "etag" in response
                    assert status == (304 if unchanged else 200)
                    assert body == (b"" if unchanged else original if name == "original" else data)
                    timings[name].append(elapsed)
            for name, times in timings.items():
                print(f"{name} median {statistics.median(times):.2f} ms")
            print(f"original {len(original)} bytes, reopen {len(body)} bytes")
    finally:
        fixture.doCleanups()


if __name__ == "__main__":
    main()
