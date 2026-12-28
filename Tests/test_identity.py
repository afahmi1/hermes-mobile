"""Identity service tests; every profile and byte of content here is synthetic."""
import _isolation  # noqa: F401
import hashlib
import sys
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Bridge"))
import bridge_identity as identity


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


class IdentityTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="identity-")))
        self.state = self.root / "state"
        self.a, self.b = self.root / "a", self.root / "b"
        for home in (self.a, self.b):
            (home / "memories").mkdir(parents=True)
            (home / "memories/USER.md").write_text(f"Owner of {home.name}")
            (home / "memories/MEMORY.md").write_text(f"Fact for {home.name}")
            (home / "SOUL.md").write_text(f"Voice of {home.name}\n")

    def service(self, home=None):
        home = home or self.a
        return identity.Identity(home.name, home, self.state)

    def error(self, code, callback, *args, **kwargs):
        with self.assertRaises(identity.IdentityError) as raised:
            callback(*args, **kwargs)
        self.assertEqual(raised.exception.code, code)
        return raised.exception

    def test_entry_crud_returns_whole_document(self):
        api = self.service()
        doc = api.read()
        self.assertEqual(set(doc), {"bot", "user", "memory", "personality", "undo"})
        self.assertEqual(doc["bot"], "a")
        self.assertEqual(doc["memory"]["revision"], digest("Fact for a"))
        self.assertEqual(doc["memory"]["entries"], [{"id": digest("Fact for a"), "text": "Fact for a"}])
        self.assertEqual(doc["memory"]["used"], len("Fact for a"))
        doc = api.entry("user", "add", text="New fact")
        self.assertTrue(doc["undo"]["user"])
        doc = api.entry("user", "replace", digest("New fact"), "Edited fact")
        self.assertEqual([e["text"] for e in doc["user"]["entries"]], ["Owner of a", "Edited fact"])
        doc = api.entry("user", "remove", digest("Edited fact"))
        self.assertEqual(doc["user"]["revision"], digest("Owner of a"))
        self.assertEqual((self.b / "memories/USER.md").read_text(), "Owner of b")

    def test_personality_and_undo_are_revision_bound(self):
        api = self.service()
        original = api.read()["personality"]
        doc = api.personality("New voice\n", original["revision"])
        self.assertEqual(doc["personality"]["text"], "New voice\n")
        err = self.error("conflict", api.personality, "Stale edit", original["revision"])
        self.assertEqual(err.details["identity"], doc)
        self.assertEqual(api.undo("personality")["personality"], original)
        self.error("nothing_to_undo", api.undo, "personality")

    def test_two_homes_override_concurrently_and_reset(self):
        # Both threads enter the Hermes-dependent operation before either can proceed.
        from hermes_constants import get_hermes_home

        barrier = threading.Barrier(2, timeout=10)
        original = identity.Identity._store

        def synchronized(api):
            barrier.wait()
            self.assertEqual(get_hermes_home(), api.home)
            return original(api)

        def write(home):
            starting_home = get_hermes_home()
            result = self.service(home).entry("memory", "add", text=f"Owned by {home.name}")
            self.assertEqual(get_hermes_home(), starting_home)
            return result

        with patch.object(identity.Identity, "_store", synchronized), ThreadPoolExecutor(2) as pool:
            docs = tuple(pool.map(write, (self.a, self.b)))
        for home, doc in zip((self.a, self.b), docs):
            expected = [f"Fact for {home.name}", f"Owned by {home.name}"]
            self.assertEqual([e["text"] for e in doc["memory"]["entries"]], expected)
            self.assertEqual((home / "memories/MEMORY.md").read_text(), "\n§\n".join(expected))
