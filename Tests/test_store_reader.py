"""Hermes v0.27.0 removes hermes_state.SessionDB. The bridge's state.db reads (native inbox, transcript pages,
session_bodies for media/file links/search/titles) must keep working through the storage interface, with the
same rows the SessionDB shim returned."""
import _isolation  # noqa: F401  (must precede any bridge import; see Tests/_isolation.py)
import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

BRIDGE = Path(__file__).resolve().parents[1] / "Bridge"
sys.path.insert(0, str(BRIDGE))
import hermes_mobile_bridge as bridge


def _hermes():
    try:
        from hermes_state import SessionDB
        from gateway.platforms.api_server import APIServerAdapter  # noqa: F401
        import persistence_assembly  # noqa: F401
    except ImportError:
        return None
    return SessionDB


class StoreReaderTest(unittest.TestCase):
    def setUp(self):
        self.SessionDB = _hermes()
        if self.SessionDB is None or not bridge._store_reader_supported():
            self.skipTest("installed Hermes with the storage interface required")
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name)
        with closing(self.SessionDB(self.home / "state.db")) as db:
            db.create_session("chat", source="cli")
            db.append_message("chat", "user", "hello MEDIA:/tmp/x.png")
            db.append_message("chat", "assistant", "diagnostic text", display_kind="hidden",
                              display_metadata={"notification_category": "diagnostic"})
            for n in range(4):
                db.append_message("chat", "assistant", "answer %d" % n)
            db.create_session("other", source="cli")
            db.append_message("other", "user", "second chat")

    def tearDown(self):
        self.tmp.cleanup()

    def both(self, call):
        """(result through SessionDB, result through the storage interface with SessionDB gone)."""
        with patch.object(bridge, "profile_home", return_value=self.home):
            legacy = call()
            with patch.object(bridge, "SessionDB", None):
                store = call()
        return legacy, store

    def test_reads_match_the_sessiondb_shim(self):
        for page in ((100, 0, True), (2, 0, True), (2, 2, True), (3, 0, False)):
            legacy, store = self.both(lambda: bridge.native_timeline_page("default", "chat", *page))
            self.assertIsNotNone(store, page)
            self.assertEqual(json.loads(store), json.loads(legacy), page)
        legacy, store = self.both(lambda: bridge.session_bodies("default", "chat"))
        self.assertTrue(store)
        self.assertEqual(store, legacy)
        legacy, store = self.both(lambda: bridge.native_inbox_window("default", 0, 1, (), True))
        self.assertEqual(store, legacy)
        self.assertEqual(len(store[0]), 1)
        self.assertTrue(store[2])  # one more chat waits on the next page
        missing = self.both(lambda: bridge.native_timeline_page("default", "missing", 100, 0, True))
        self.assertEqual(missing, (None, None))

    def test_generated_reply_survives_scratch_removal_and_long_history(self):
        source = self.home / "cache/scratch/clip.mp4"
        saved = self.home / "cache/generated/turn/clip.mp4"
        for path in (source, saved):
            path.parent.mkdir(parents=True)
            path.write_bytes(b"fixture")
        with closing(self.SessionDB(self.home / "state.db")) as db:
            db.append_message("chat", "assistant", f"MEDIA:{saved}")
            for n in range(1001):
                db.append_message("chat", "assistant", f"later {n}")
        source.unlink()
        digest = bridge.transcript._digest(saved.resolve())

        def find(sid):
            rows = bridge._session_body_rows("default", sid, all_pages=True)
            with closing(rows):
                return bridge.transcript.file_for_digest(rows, digest, [self.home])

        self.assertEqual(self.both(lambda: find("chat")), (saved.resolve(), saved.resolve()))
        self.assertEqual(self.both(lambda: find("other")), (None, None))

    def test_recent_media_starts_with_the_newest_row_and_a_small_page(self):
        media = self.home.resolve() / "latest.png"
        media.write_bytes(b"image")
        with closing(self.SessionDB(self.home / "state.db")) as db:
            for n in range(123):
                db.append_message("chat", "assistant", f"prior {n}")
            db.append_message("chat", "assistant", f"MEDIA:{media}")
        reads = []
        original = bridge.StoreReader.get_messages

        def count(reader, *args, **kwargs):
            rows = original(reader, *args, **kwargs)
            reads.append(len(rows))
            return rows

        with patch.object(bridge, "profile_home", return_value=self.home), patch.object(bridge, "SessionDB", None), \
                patch.object(bridge.StoreReader, "get_messages", count):
            with closing(bridge._session_body_rows("default", "chat", all_pages=True)) as rows:
                self.assertEqual(next(rows), ("assistant", f"MEDIA:{media}"))
                self.assertEqual(reads, [100])
                remaining = list(rows)
            self.assertEqual([text for _, text in remaining if text.startswith("prior ")],
                             [f"prior {n}" for n in reversed(range(123))])
            self.assertEqual(bridge.session_bodies("default", "chat")[-1][1], f"MEDIA:{media}")

    def test_reader_is_closed_after_each_read(self):
        closed = []
        real = bridge.StoreReader.close

        def close(self):
            closed.append(True)
            real(self)

        with patch.object(bridge, "profile_home", return_value=self.home), patch.object(bridge, "SessionDB", None), \
                patch.object(bridge.StoreReader, "close", close):
            bridge.native_timeline_page("default", "chat", 10, 0, True)
            bridge.session_bodies("default", "chat")
        self.assertEqual(len(closed), 2)

    def test_bridge_without_hermes_state_keeps_the_native_reader(self):
        """Import the bridge with hermes_state unavailable (what v0.27.0 ships): native reads stay on."""
        code = ("import sys; sys.modules['hermes_state'] = None; sys.path.insert(0, %r); "
                "import hermes_mobile_bridge as b; print(b.NATIVE_INBOX, b.SessionDB is None, b.INBOX_FALLBACK)"
                % str(BRIDGE))
        env = dict(os.environ)
        out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=120,
                             cwd=str(Path.home() / ".hermes" / "hermes-agent"), env=env)
        self.assertEqual(out.returncode, 0, out.stderr[-2000:])
        self.assertEqual(out.stdout.strip().splitlines()[-1], "True True None")


if __name__ == "__main__":
    unittest.main()
